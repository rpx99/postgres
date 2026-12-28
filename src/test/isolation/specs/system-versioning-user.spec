# User, kind of change, and extra rows for deletions with concurrent changes
#
# A command that waits for another transaction may start over after it.  Every
# deletion must add exactly one row, which tells who has really deleted the
# row, together with its last version.

setup
{
    CREATE TABLE tick (id int) WITH SYSTEM VERSIONING;
    CREATE TABLE u (id int PRIMARY KEY, v text,
      usr text GENERATED ALWAYS AS (CURRENT CLIENT_USERID),
      op text GENERATED ALWAYS AS (DATA CHANGE OPERATION))
      WITH SYSTEM VERSIONING (ON DELETE ADD EXTRA ROW);
    CREATE TABLE c (id int PRIMARY KEY, pid int REFERENCES u ON DELETE CASCADE,
      usr text GENERATED ALWAYS AS (CURRENT CLIENT_USERID),
      op text GENERATED ALWAYS AS (DATA CHANGE OPERATION))
      WITH SYSTEM VERSIONING (ON DELETE ADD EXTRA ROW);
    BEGIN;
    SET LOCAL client_userid = 'setup';
    INSERT INTO u VALUES (1, 'old'), (2, 'old');
    INSERT INTO c VALUES (1, 1), (2, 2);
    COMMIT;
}

teardown
{
    DROP TABLE c, u, tick;
}

session s1
step b1		{ BEGIN; SET LOCAL client_userid = 'one'; }
step t1		{ INSERT INTO tick VALUES (1); }
step u1		{ UPDATE u SET v = 'u1' WHERE id = 1; }
step d1		{ DELETE FROM u WHERE id = 1; }
step r1		{ ROLLBACK; }
step c1		{ COMMIT; }

session s2
step b2		{ BEGIN; SET LOCAL client_userid = 'two'; }
step rr2	{ BEGIN ISOLATION LEVEL REPEATABLE READ; SET LOCAL client_userid = 'two'; }
step u2		{ UPDATE u SET v = v || ' u2'; }
step d2		{ DELETE FROM u; }
step ic2	{ INSERT INTO c VALUES (3, 1); }
step c2		{ COMMIT; }

session s3
step show
{
    SELECT 'u' AS t, id, v, usr, op, sys_start = sys_end AS extra, sys_end = 'infinity' AS current,
        sys_end = lead(sys_start, 1, sys_end) OVER (PARTITION BY id ORDER BY sys_end, sys_start) AS seamless
      FROM u FOR SYSTEM_TIME ALL
    UNION ALL
    SELECT 'c', id, pid::text, usr, op, sys_start = sys_end, sys_end = 'infinity',
        sys_end = lead(sys_start, 1, sys_end) OVER (PARTITION BY id ORDER BY sys_end, sys_start)
      FROM c FOR SYSTEM_TIME ALL
    ORDER BY t, id, current, extra, op;
    SELECT * FROM pg_check_versioning('u') UNION ALL SELECT * FROM pg_check_versioning('c');
}

# the deletion starts over after an update
permutation b1 u1 b2 d2 c1 c2 show
permutation b1 u1 b2 d2 r1 c2 show
# two deletions of the same row
permutation b1 d1 b2 d2 c1 c2 show
permutation b1 d1 b2 d2 r1 c2 show
# an update after a deletion
permutation b1 d1 b2 u2 c1 c2 show
# time conflicts
permutation b1 t1 b2 u2 c2 d1 c1 show
permutation b1 t1 b2 ic2 c2 d1 c1 show
# no change by others is allowed
permutation rr2 ic2 b1 u1 c1 d2 c2 show
permutation b1 u1 rr2 d2 c1 c2 show
