# ON OVERLAP REPLACE and TIME CONFLICT ADJUST
#
# One command replaces several rows, and has to advance its system time for the
# last one.  All of the new rows must begin when the old versions end.  If that
# is too late for some of them, the history needs a version for the time between.

setup
{
  CREATE SEQUENCE checks;
  CREATE FUNCTION counted(int) RETURNS bool LANGUAGE sql AS
    $$ SELECT CASE WHEN $1 = 10 THEN nextval('checks') > 0 ELSE true END $$;
  CREATE TABLE tick (id int) WITH SYSTEM VERSIONING;
  CREATE TABLE t (id int4range, f date, t date, x int,
    PERIOD FOR v (f, t), PRIMARY KEY (id, v WITHOUT OVERLAPS))
    WITH SYSTEM VERSIONING (TIME CONFLICT ADJUST);
  INSERT INTO t VALUES ('[1,1]', '2020-01-01', '2021-01-01', 0);

  CREATE TABLE u (id int4range, f date, t date, x int CONSTRAINT x_check CHECK (counted(x)),
    days int GENERATED ALWAYS AS (t - f) STORED, PERIOD FOR v (f, t), PRIMARY KEY (id, v WITHOUT OVERLAPS))
    WITH SYSTEM VERSIONING (TIME CONFLICT ADJUST);
  INSERT INTO u VALUES ('[1,1]', '2020-01-01', '2020-06-01', 0);

  CREATE TABLE p (id int4range, f date, t date, x int,
    PERIOD FOR v (f, t), PRIMARY KEY (id, v WITHOUT OVERLAPS))
    PARTITION BY RANGE (id) WITH SYSTEM VERSIONING (TIME CONFLICT ADJUST);
  CREATE TABLE p1 PARTITION OF p FOR VALUES FROM (MINVALUE) TO ('[2,2]');
  CREATE TABLE p2 PARTITION OF p FOR VALUES FROM ('[2,2]') TO (MAXVALUE);
  INSERT INTO p VALUES ('[1,1]', '2020-01-01', '2020-06-01', 0);
}

teardown
{
  DROP TABLE t, u, p, tick;
  DROP FUNCTION counted;
  DROP SEQUENCE checks;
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
# the second source row meets a later change, but the first one has already
# replaced a part of the same row
step rep1two
{
  INSERT INTO u VALUES ('[1,1]', '2020-02-01', '2020-03-01', 1), ('[1,1]', '2020-04-01', '2020-08-01', 2)
    ON OVERLAP REPLACE;
}
step rep1one
{
  INSERT INTO u VALUES ('[1,1]', '2020-02-01', '2020-08-01', 3) ON OVERLAP REPLACE;
}
step rep1counted
{
  INSERT INTO u VALUES ('[1,1]', '2020-02-01', '2020-08-01', 10) ON OVERLAP REPLACE;
}
step checks1	{ SELECT last_value, is_called FROM checks; }
step upd1		{ UPDATE u SET x = 1 WHERE f = '2020-01-01'; }
step upd1again	{ UPDATE u SET x = x + 1; }
step upd1longer	{ UPDATE u SET t = '2020-08-01' WHERE f = '2020-01-01'; }
step upd1portion
{
  UPDATE u FOR PORTION OF v FROM '2020-02-01' TO '2020-03-01' SET x = 5 WHERE f = '2020-01-01';
}
step del1		{ DELETE FROM u; }
step updp1		{ UPDATE p SET x = 1; }
step move1		{ UPDATE p SET id = '[2,2]' WHERE id = '[1,1]'; }
step move1portion
{
  UPDATE p FOR PORTION OF v FROM '2020-02-01' TO '2020-03-01' SET id = '[2,2]' WHERE id = '[1,1]';
}
step c1			{ COMMIT; }

session s2
step ins2		{ INSERT INTO t VALUES ('[2,2]', '2020-01-01', '2021-01-01', 0); }
step ins2u		{ INSERT INTO u VALUES ('[1,1]', '2020-06-01', '2021-01-01', 0); }
step del2u		{ DELETE FROM u WHERE f = '2020-06-01'; }
step other2		{ INSERT INTO p VALUES ('[2,2]', '2020-01-01', '2021-01-01', 0); }
step otherdel2	{ DELETE FROM p WHERE id = '[2,2]'; }

session s3
step rows		{ SELECT id, f, t, x, sys_end = 'infinity' AS current FROM t FOR SYSTEM_TIME ALL ORDER BY id, sys_start, f; }
# at the end of every old version, there must be rows for the whole year
step seamless
{
  SELECT h.id, (SELECT sum(c.t - c.f) FROM t FOR SYSTEM_TIME ALL c
                 WHERE c.id = h.id AND c.sys_start <= h.sys_end AND c.sys_end > h.sys_end) AS days
    FROM t_history h ORDER BY id;
}
step urows		{ SELECT f, t, days, x, sys_end = 'infinity' AS current FROM u FOR SYSTEM_TIME ALL ORDER BY sys_start, f; }
step useamless
{
  SELECT h.f, h.t, h.x, (SELECT sum(c.t - c.f) FROM u FOR SYSTEM_TIME ALL c
                 WHERE c.sys_start <= h.sys_end AND c.sys_end > h.sys_end) AS days
    FROM u_history h ORDER BY sys_end, f;
}
step ucheck		{ SELECT problem FROM pg_check_versioning('u'); }
step prows		{ SELECT id, f, t, x, sys_end = 'infinity' AS current FROM p FOR SYSTEM_TIME ALL ORDER BY sys_start, id, f; }
step pseamless
{
  SELECT h.id, h.f, h.t, h.x, (SELECT sum(c.t - c.f) FROM p FOR SYSTEM_TIME ALL c
                 WHERE c.sys_start <= h.sys_end AND c.sys_end > h.sys_end) AS days
    FROM p_history h ORDER BY sys_end, id, f;
}
step pcheck		{ SELECT problem FROM pg_check_versioning('p'); }
step check		{ SELECT problem FROM pg_check_versioning('t'); }

permutation b1 tick1 ins2 rep1 c1 rows seamless check
permutation b1 tick1 ins2 rep1rev c1 rows seamless check
permutation ins2 rep1 rows seamless check

# at the end of old versions, the rows for January to May (152 days) or for
# the whole year (366 days) must go on
permutation b1 tick1 ins2u rep1two c1 urows useamless ucheck
permutation b1 upd1 ins2u rep1one c1 urows useamless ucheck
permutation b1 upd1 ins2u upd1again c1 urows useamless ucheck
permutation b1 upd1 ins2u upd1again upd1portion c1 urows useamless ucheck
permutation b1 upd1 ins2u upd1again del1 c1 urows useamless ucheck
permutation b1 upd1 ins2u del2u upd1longer c1 urows useamless ucheck
# the same if the row moves to another partition
permutation b1 tick1 other2 otherdel2 move1 c1 prows pseamless pcheck
permutation b1 updp1 other2 otherdel2 move1 c1 prows pseamless pcheck
permutation b1 updp1 other2 otherdel2 move1portion c1 prows pseamless pcheck

# constraints are checked only once
permutation b1 tick1 ins2u rep1counted c1 checks1
