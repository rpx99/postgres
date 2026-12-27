# ON OVERLAP REPLACE and TIME CONFLICT ADJUST
#
# One command replaces several rows, and has to advance its system time for the
# last one.  All of the new rows must begin when the old versions end.  If that
# is too late for some of them, the command fails.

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

  CREATE TABLE u (id int4range, f date, t date, x int CONSTRAINT x_check CHECK (counted(x) AND x >= 0),
    days int GENERATED ALWAYS AS (t - f) STORED, PERIOD FOR v (f, t), PRIMARY KEY (id, v WITHOUT OVERLAPS))
    WITH SYSTEM VERSIONING (TIME CONFLICT ADJUST);
  INSERT INTO u VALUES ('[1,1]', '2020-01-01', '2020-06-01', 0);

  CREATE TABLE p (id int4range, f date, t date, x int,
    PERIOD FOR v (f, t), PRIMARY KEY (id, v WITHOUT OVERLAPS))
    PARTITION BY RANGE (id) WITH SYSTEM VERSIONING (TIME CONFLICT ADJUST);
  CREATE TABLE p1 PARTITION OF p FOR VALUES FROM (MINVALUE) TO ('[2,2]');
  CREATE TABLE p2 PARTITION OF p FOR VALUES FROM ('[2,2]') TO (MAXVALUE);
  INSERT INTO p VALUES ('[1,1]', '2020-01-01', '2020-06-01', 0);

  -- with a key that doesn't allow to split rows, not even in the history
  CREATE TABLE w (id int4range, f date, t date, code text UNIQUE,
    PERIOD FOR v (f, t), PRIMARY KEY (id, v WITHOUT OVERLAPS))
    WITH SYSTEM VERSIONING (TIME CONFLICT ADJUST);
  INSERT INTO w VALUES ('[1,1]', '2020-01-01', '2020-06-01', 'a'), ('[2,2]', '2020-01-01', '2020-06-01', 'b');
  -- one partition has a unique index of its own, and other column numbers
  CREATE TABLE q (id int, code text, x int CHECK (x >= 0))
    PARTITION BY RANGE (id) WITH SYSTEM VERSIONING (TIME CONFLICT ADJUST);
  CREATE TABLE q1 PARTITION OF q FOR VALUES FROM (MINVALUE) TO (5);
  CREATE TABLE q2 (x int CONSTRAINT q_x_check CHECK (x >= 0), code text, id int NOT NULL) WITH SYSTEM VERSIONING (TIME CONFLICT ADJUST);
  ALTER TABLE q ATTACH PARTITION q2 FOR VALUES FROM (5) TO (MAXVALUE);
  CREATE UNIQUE INDEX ON q2 (code);
  INSERT INTO q VALUES (1, 'a', 0), (5, 'b', 0);
  CREATE FUNCTION skip() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RETURN NULL; END $$;
  -- redirects what is left of row a
  CREATE FUNCTION redirect() RETURNS trigger LANGUAGE plpgsql AS
    $$ BEGIN IF NEW.code = 'a' THEN NEW.id = '[2,2]'; END IF; RETURN NEW; END $$;
}

teardown
{
  DROP TABLE t, u, p, q, w, tick;
  DROP FUNCTION counted, redirect, skip;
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
step sp1			{ SAVEPOINT s; }
step rep1negative
{
  INSERT INTO u VALUES ('[1,1]', '2020-02-01', '2020-08-01', -1) ON OVERLAP REPLACE;
}
step ins1negative	{ INSERT INTO u VALUES ('[1,1]', '2020-06-01', '2020-08-01', -1); }
step upd1negative	{ UPDATE u SET t = '2020-08-01', x = -1 WHERE f = '2020-01-01'; }
step rb1			{ ROLLBACK TO s; }
step time1		{ SELECT pg_system_time() = max(sys_start) AS same_time FROM tick; }
step updq1		{ UPDATE q SET x = 1 WHERE id = 1; }
step moveq1		{ UPDATE q SET id = 6, code = 'b', x = 2 WHERE id = 1; }
step moveq1negative	{ UPDATE q SET id = 6, code = 'b', x = -1 WHERE id = 1; }
step skipq1		{ CREATE TRIGGER skip BEFORE INSERT ON q2 FOR EACH ROW EXECUTE FUNCTION skip(); }
step suspend1	{ ALTER TABLE u SET SYSTEM VERSIONING SUSPEND; }
step resume1	{ ALTER TABLE u SET SYSTEM VERSIONING RESUME; }
step upd1w		{ UPDATE w SET f = '2020-01-02' WHERE code = 'a'; }
step rep1w
{
  INSERT INTO w VALUES ('[1,1]', '2020-02-01', '2020-08-01', 'c') ON OVERLAP REPLACE;
}
step rep1wtwo
{
  INSERT INTO w VALUES ('[1,1]', '2020-02-01', '2020-03-01', 'c'), ('[2,2]', '2020-02-01', '2020-08-01', 'd'),
    ('[1,1]', '2020-04-01', '2020-05-01', 'e') ON OVERLAP REPLACE;
}
step trig1
{
  CREATE TRIGGER redirect BEFORE INSERT ON w FOR EACH ROW EXECUTE FUNCTION redirect();
}
step c1			{ COMMIT; }

session s2
step ins2		{ INSERT INTO t VALUES ('[2,2]', '2020-01-01', '2021-01-01', 0); }
step ins2u		{ INSERT INTO u VALUES ('[1,1]', '2020-06-01', '2021-01-01', 0); }
step del2u		{ DELETE FROM u WHERE f = '2020-06-01'; }
step other2		{ INSERT INTO p VALUES ('[2,2]', '2020-01-01', '2021-01-01', 0); }
step ins2w		{ INSERT INTO w VALUES ('[1,1]', '2020-06-01', '2021-01-01', 'f'); }
step upd2w		{ UPDATE w SET code = 'g' WHERE code = 'b'; }
step del2w		{ DELETE FROM w WHERE code = 'b'; }
step delq2		{ DELETE FROM q WHERE code = 'b'; }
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
step wrows		{ SELECT id, f, t, code, sys_end = 'infinity' AS current FROM w FOR SYSTEM_TIME ALL ORDER BY sys_start, id, f; }
step wcheck		{ SELECT problem FROM pg_check_versioning('w'); }
step qrows
{
  SELECT id, code, x, dense_rank() OVER (ORDER BY sys_start) AS s, sys_end = 'infinity' AS current,
         EXISTS (SELECT FROM q FOR SYSTEM_TIME ALL n WHERE n.sys_start = o.sys_end) AS goes_on
    FROM q FOR SYSTEM_TIME ALL o ORDER BY sys_start, id;
}
step qcheck		{ SELECT problem FROM pg_check_versioning('q'); }
step check		{ SELECT problem FROM pg_check_versioning('t'); }

permutation b1 tick1 ins2 rep1 c1 rows seamless check
permutation b1 tick1 ins2 rep1rev c1 rows seamless check
permutation ins2 rep1 rows seamless check

# at the end of old versions, the rows for January to May (152 days) or for
# the whole year (366 days) must go on.  The first one fails, because the row
# was already split at the earlier time.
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
# there, a unique index can have a conflict that the old partition doesn't know
permutation b1 tick1 delq2 moveq1 c1 qrows qcheck
permutation b1 updq1 delq2 moveq1 c1 qrows qcheck
permutation skipq1 b1 updq1 delq2 moveq1 c1 qrows qcheck

# constraints are checked only once
permutation b1 tick1 ins2u rep1counted c1 checks1
# if the row isn't valid, the system time stays the same
permutation b1 tick1 ins2u sp1 rep1negative rb1 time1 c1
permutation b1 tick1 ins2u del2u sp1 ins1negative rb1 upd1negative rb1 time1 c1
permutation b1 tick1 delq2 sp1 moveq1negative rb1 time1 c1

# without a history, it doesn't matter when the old row has ended
permutation b1 tick1 ins2u suspend1 rep1two resume1 c1 urows

# rows are never split for the history
permutation b1 upd1w ins2w rep1w c1 wrows wcheck
permutation b1 tick1 upd2w rep1wtwo c1 wrows wcheck
# a trigger gives a leftover a key with a later history
permutation trig1 b1 upd1w del2w rep1w c1 wrows wcheck
