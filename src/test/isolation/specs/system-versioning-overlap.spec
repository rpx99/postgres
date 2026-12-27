# ON OVERLAP REPLACE and TIME CONFLICT ADJUST
#
# One command replaces several rows, and has to advance its system time for the
# last one.  All of the new rows must begin when the old versions end.

setup
{
  CREATE TABLE tick (id int) WITH SYSTEM VERSIONING;
  CREATE TABLE t (id int4range, f date, t date, x int,
    PERIOD FOR v (f, t), PRIMARY KEY (id, v WITHOUT OVERLAPS))
    WITH SYSTEM VERSIONING (TIME CONFLICT ADJUST);
  INSERT INTO t VALUES ('[1,1]', '2020-01-01', '2021-01-01', 0);
}

teardown
{
  DROP TABLE t, tick;
}

session s1
setup			{ SET client_min_messages = error; }
step b1			{ BEGIN; }
step tick1		{ INSERT INTO tick VALUES (1); }
step rep1
{
  INSERT INTO t VALUES ('[1,1]', '2020-02-01', '2020-03-01', 1), ('[2,2]', '2020-02-01', '2020-03-01', 2)
    ON OVERLAP REPLACE;
}
step rep1rev
{
  INSERT INTO t VALUES ('[2,2]', '2020-02-01', '2020-03-01', 2), ('[1,1]', '2020-02-01', '2020-03-01', 1)
    ON OVERLAP REPLACE;
}
step c1			{ COMMIT; }

session s2
step ins2		{ INSERT INTO t VALUES ('[2,2]', '2020-01-01', '2021-01-01', 0); }

session s3
step rows		{ SELECT id, f, t, x, sys_end = 'infinity' AS current FROM t FOR SYSTEM_TIME ALL ORDER BY id, sys_start, f; }
# at the end of every old version, there must be rows for the whole year
step seamless
{
  SELECT h.id, (SELECT sum(c.t - c.f) FROM t FOR SYSTEM_TIME ALL c
                 WHERE c.id = h.id AND c.sys_start <= h.sys_end AND c.sys_end > h.sys_end) AS days
    FROM t_history h ORDER BY id;
}
step check		{ SELECT problem FROM pg_check_versioning('t'); }

permutation b1 tick1 ins2 rep1 c1 rows seamless check
permutation b1 tick1 ins2 rep1rev c1 rows seamless check
permutation ins2 rep1 rows seamless check
