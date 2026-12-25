# SYSTEM VERSIONING SUSPEND and RESUME with concurrent transactions
#
# Step "t1" gives the first transaction an earlier system time than the second
# one has.
#
# "seamless" is true for a version that ends when the next one starts, "bad"
# would be a version that overlaps with the next one.  No change of a row may
# come after the end of the gap without being in the history.

setup
{
    CREATE TABLE tick (id int) WITH SYSTEM VERSIONING;
    CREATE TABLE e (id int PRIMARY KEY, x text) WITH SYSTEM VERSIONING;
    INSERT INTO e VALUES (1, 'old');
    CREATE VIEW v AS
      SELECT x, sys_start, sys_end FROM e
      UNION ALL SELECT x, sys_start, sys_end FROM e_history;
}

teardown
{
    DROP VIEW v;
    DROP TABLE e, tick;
}

session s1
step b1			{ BEGIN; }
step t1			{ INSERT INTO tick VALUES (1); }
step x1			{ UPDATE e SET x = x || ' s1'; }
step resume1	{ ALTER TABLE e SET SYSTEM VERSIONING RESUME; }
step c1			{ COMMIT; }

session s2
step b2			{ BEGIN; }
step x2			{ UPDATE e SET x = x || ' s2'; }
step suspend2	{ ALTER TABLE e SET SYSTEM VERSIONING SUSPEND; }
step resume2	{ ALTER TABLE e SET SYSTEM VERSIONING RESUME; }
step c2			{ COMMIT; }
step show
{
    SELECT x, lead(sys_start, 1, 'infinity') OVER w = sys_end AS seamless,
        lead(sys_start, 1, 'infinity') OVER w < sys_end AS bad,
        (SELECT bool_or(sys_start < vgend) FROM pg_versioning_gap) AS started_in_gap
      FROM v WINDOW w AS (ORDER BY sys_start) ORDER BY sys_start;
}

# SUSPEND waits for changes that are to be recorded
permutation b1 x1 suspend2 c1 x2 resume2 show
# RESUME waits for changes that are not
permutation suspend2 b1 x1 resume2 c1 x2 show
# others wait until everything is done, and are recorded
permutation b2 suspend2 x2 x1 resume2 c2 show
permutation b1 t1 b2 suspend2 resume2 x1 c2 c1 show
# the end of the gap comes after the changes of others, even if the system time
# of the transaction doesn't
permutation suspend2 b1 t1 x2 resume1 c1 show
# time conflicts are detected in a gap, too
permutation b1 t1 x2 suspend2 x1 c1 resume2 show
permutation b1 t1 suspend2 x2 x1 c1 resume2 show
