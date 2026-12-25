# Columns WITHOUT SYSTEM VERSIONING and concurrent transactions
#
# Step "t1" gives the first transaction an earlier system time than the second
# one has.

setup
{
    CREATE TABLE tick (id int) WITH SYSTEM VERSIONING;
    CREATE TABLE p (id int PRIMARY KEY, x text) WITH SYSTEM VERSIONING;
    INSERT INTO p VALUES (1, 'p');
    CREATE TABLE e (id int PRIMARY KEY, x text, pid int REFERENCES p,
      hits int WITHOUT SYSTEM VERSIONING) WITH SYSTEM VERSIONING;
    CREATE TABLE a (id int PRIMARY KEY, x text,
      hits int WITHOUT SYSTEM VERSIONING)
      WITH SYSTEM VERSIONING (TIME CONFLICT ADJUST);
    INSERT INTO e VALUES (1, 'old', 1, 0);
    INSERT INTO a VALUES (1, 'old', 0);
    CREATE VIEW v AS
      SELECT 'e' AS t, x, hits, sys_start, sys_end FROM e
      UNION ALL SELECT 'e', x, hits, sys_start, sys_end FROM e_history
      UNION ALL SELECT 'a', x, hits, sys_start, sys_end FROM a
      UNION ALL SELECT 'a', x, hits, sys_start, sys_end FROM a_history;
}

teardown
{
    DROP VIEW v;
    DROP TABLE e, a, p, tick;
}

session s1
setup		{ SET client_min_messages = error; }
step b1		{ BEGIN; }
step b1rr	{ BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT count(*) FROM tick; }
step t1		{ INSERT INTO tick VALUES (1); }
step hits1	{ UPDATE e SET hits = hits + 1; }
step x1		{ UPDATE e SET x = x || ' s1'; }
step ahits1	{ UPDATE a SET hits = hits + 1; }
step ax1	{ UPDATE a SET x = x || ' s1'; }
step c1		{ COMMIT; }

session s2
step b2		{ BEGIN; }
step hits2	{ UPDATE e SET hits = hits + 10; }
step x2		{ UPDATE e SET x = x || ' s2'; }
step px2	{ UPDATE p SET x = x || ' s2'; }
step ax2	{ UPDATE a SET x = x || ' s2'; }
step c2		{ COMMIT; }
step show	{ SELECT t, x, hits,
			  lead(sys_start, 1, 'infinity') OVER w = sys_end AS seamless,
			  sys_start < sys_end AS ok
			  FROM v WHERE x <> 'old' OR hits > 0 OR t = 'e'
			  WINDOW w AS (PARTITION BY t ORDER BY sys_start) ORDER BY t, sys_start; }

# such changes don't conflict with each other, whatever the system times are
permutation b1 t1 hits2 hits1 c1 show
permutation b1 hits1 b2 hits2 c1 c2 show
permutation b1rr t1 hits2 hits1 c1 show
# but with changes that create a version
permutation b1 t1 x2 hits1 c1 show
permutation b1 hits1 x2 c1 show
permutation b1 t1 hits2 x1 c1 show
# nobody loses the version of the second session, even if the first one
# changes the row twice
permutation b1 t1 ax2 ahits1 ax1 c1 show
permutation b1 t1 ahits1 ax2 ax1 c1 show
# the row that is referenced has changed later than the one that references
# it, but that was before
permutation px2 b1 hits1 hits1 c1 show
permutation b1 t1 px2 hits1 hits1 c1 show
