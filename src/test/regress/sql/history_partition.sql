--
-- Partitioned history tables
--
-- The names and bounds of the partitions for the present depend on the date,
-- so this only shows those of the past.
--

SET timezone = 'UTC';
SET datestyle = 'ISO, YMD';

CREATE VIEW hp_partitions AS
  SELECT i.inhparent::regclass::text COLLATE "C" AS parent,
         c.relname::text COLLATE "C" AS relname,
         pg_get_expr(c.relpartbound, c.oid) AS bound
  FROM pg_class c JOIN pg_inherits i ON i.inhrelid = c.oid
  WHERE c.relispartition AND c.relkind = 'r' AND c.relversioning = 'h' AND
        c.relname ~ '^hp' AND
        (pg_get_expr(c.relpartbound, c.oid) = 'DEFAULT' OR
         substring(pg_get_expr(c.relpartbound, c.oid) FROM 'TO \(''(\d+)')::int <= 2025);
-- how many are ready for the future?
CREATE FUNCTION hp_ready(hist regclass) RETURNS bigint LANGUAGE sql AS $$
  SELECT count(*) FROM pg_inherits i JOIN pg_class c ON c.oid = i.inhrelid
  WHERE i.inhparent = hist AND pg_get_expr(c.relpartbound, c.oid) <> 'DEFAULT' AND
        substring(pg_get_expr(c.relpartbound, c.oid) FROM 'TO \(''([^'']+)')::timestamptz > now();
$$;

--
-- options
--

CREATE TABLE hp (id int PRIMARY KEY, x text)
  WITH SYSTEM VERSIONING (HISTORY PARTITION BY SYSTEM_TIME INTERVAL '1 year');
SELECT hp_ready('hp_history');
SELECT * FROM hp_partitions ORDER BY parent, relname;
SELECT svpartition, svminimum, svmaximum, svtimezone FROM pg_system_versioning
  WHERE svrelid = 'hp'::regclass;
SELECT relkind, relversioning, pg_get_partkeydef(oid) FROM pg_class
  WHERE oid = 'hp_history'::regclass;
DROP TABLE hp;
SELECT count(*) FROM pg_class WHERE relname LIKE 'hp\_%history%';

-- other ways to write it
CREATE TABLE hp1 (id int) WITH SYSTEM VERSIONING PARTITION BY SYSTEM_TIME INTERVAL '1 month';
CREATE TABLE hp2 (id int) WITH SYSTEM VERSIONING HISTORY TABLE hp2_old;
CREATE TABLE hp3 (id int) WITH SYSTEM VERSIONING HISTORY TABLE hp3_old PARTITION BY SYSTEM_TIME INTERVAL '7 days';
CREATE TABLE hp4 (id int);
ALTER TABLE hp4 SET SYSTEM VERSIONING (HISTORY PARTITION BY SYSTEM_TIME INTERVAL '6 hours', HISTORY TIME ZONE 'Asia/Tokyo');
SELECT svrelid::regclass, svhistrelid::regclass, svpartition, svtimezone,
       hp_ready(svhistrelid)
  FROM pg_system_versioning WHERE svrelid::regclass::text ~ '^hp\d$'
  ORDER BY svrelid::regclass::text COLLATE "C";
DROP TABLE hp1, hp2, hp3, hp4;

-- errors
CREATE TABLE hpe (id int) WITH SYSTEM VERSIONING (HISTORY PARTITION BY SYSTEM_TIME INTERVAL '1 month 1 day');
CREATE TABLE hpe (id int) WITH SYSTEM VERSIONING (HISTORY PARTITION BY SYSTEM_TIME INTERVAL '-1 month');
CREATE TABLE hpe (id int) WITH SYSTEM VERSIONING (HISTORY PARTITION BY SYSTEM_TIME INTERVAL '0');
CREATE TABLE hpe (id int) WITH SYSTEM VERSIONING (HISTORY PARTITION BY SYSTEM_TIME INTERVAL '10 minutes');
CREATE TABLE hpe (id int) WITH SYSTEM VERSIONING (HISTORY PARTITION BY SYSTEM_TIME INTERVAL 'infinity');
CREATE TABLE hpe (id int) WITH SYSTEM VERSIONING (HISTORY PARTITION BY SYSTEM_TIME INTERVAL 'x');
CREATE TABLE hpe (id int) WITH SYSTEM VERSIONING (HISTORY PARTITION BY id INTERVAL '1 month');
CREATE TABLE hpe (id int) WITH SYSTEM VERSIONING (HISTORY TIME ZONE 'nowhere');
CREATE UNLOGGED TABLE hpe (id int) WITH SYSTEM VERSIONING PARTITION BY SYSTEM_TIME INTERVAL '1 month';

--
-- rows go to the right partition
--

CREATE TABLE hp (id int PRIMARY KEY, x text)
  WITH SYSTEM VERSIONING (HISTORY PARTITION BY SYSTEM_TIME INTERVAL '1 year');
INSERT INTO hp SELECT g, 'a' FROM generate_series(1, 5) g;
UPDATE hp SET x = 'b' WHERE id <= 3;
DELETE FROM hp WHERE id = 5;
SELECT id, x, tableoid = 'hp_history_default'::regclass AS isdefault
  FROM hp_history ORDER BY id;

-- there is no partition for these yet
INSERT INTO hp (id, x, sys_start, sys_end) OVERRIDING SYSTEM VALUE
  VALUES (1, 'old', '2010-01-01', '2010-06-01'),
         (1, 'old2', '2010-06-01', '2012-01-01'),
         (2, 'old', '2010-01-01', '2011-01-01'),
         (3, 'old', '2010-01-01', '2010-12-31 23:59:59.999999');
SELECT id, x, tableoid::regclass FROM hp_history WHERE x ~ 'old' ORDER BY id, sys_end;
SELECT id, x FROM hp FOR SYSTEM_TIME AS OF '2010-07-01' ORDER BY id;
-- the maintenance moves them
SELECT pg_maintain_history('hp');
SELECT * FROM hp_partitions ORDER BY parent, relname;
SELECT id, x, sys_start, sys_end, tableoid::regclass FROM hp_history
  WHERE x ~ 'old' ORDER BY id, sys_end;
SELECT id, x FROM hp FOR SYSTEM_TIME AS OF '2010-07-01' ORDER BY id;
SELECT hp_ready('hp_history');
-- nothing to do the next time
SELECT pg_maintain_history('hp');
SELECT * FROM hp_partitions ORDER BY parent, relname;
SELECT pg_check_versioning('hp');

-- overlaps are found no matter in which partition they are
INSERT INTO hp (id, x, sys_start, sys_end) OVERRIDING SYSTEM VALUE
  VALUES (1, 'bad', '2010-02-01', '2013-01-01');
INSERT INTO hp (id, x, sys_start, sys_end) OVERRIDING SYSTEM VALUE
  VALUES (1, 'bad', '2010-05-01', '2010-07-01');
INSERT INTO hp (id, x, sys_start, sys_end) OVERRIDING SYSTEM VALUE
  VALUES (1, 'bad', '2009-05-01', '2010-02-01');
\set VERBOSITY terse
INSERT INTO hp (id, x, sys_start) OVERRIDING SYSTEM VALUE VALUES (5, 'bad', '2010-05-01');
\set VERBOSITY default
INSERT INTO hp (id, x, sys_start, sys_end) OVERRIDING SYSTEM VALUE
  VALUES (1, 'older', '2009-05-01', '2010-01-01');
SELECT id, x, tableoid::regclass FROM hp_history WHERE x ~ 'old' ORDER BY id, sys_end;

-- queries for a time only read the partitions that can have rows for it
EXPLAIN (COSTS OFF)
  SELECT * FROM hp_history WHERE sys_end > '2011-06-01' AND sys_end < '2012-06-01';

-- changes of the table reach all partitions
ALTER TABLE hp ADD COLUMN y int DEFAULT 7, ALTER COLUMN x TYPE varchar(20);
ALTER TABLE hp RENAME COLUMN y TO z;
UPDATE hp SET z = 8 WHERE id = 1;
SELECT id, x, z FROM hp_history WHERE id = 1 ORDER BY sys_end;
SELECT format_type(atttypid, atttypmod), count(*) > 5 AS many FROM pg_attribute
  WHERE attrelid IN (SELECT inhrelid FROM pg_inherits WHERE inhparent = 'hp_history'::regclass)
    AND attname = 'x' GROUP BY 1;
ALTER TABLE hp DROP COLUMN z DROP HISTORY;
ALTER TABLE hp DROP COLUMN x KEEP HISTORY;
SELECT * FROM hp_history WHERE id = 3 AND sys_end < '2020-01-01';
SELECT pg_check_versioning('hp');
CREATE ROLE regress_hp_user;
ALTER TABLE hp OWNER TO regress_hp_user;
SELECT count(*) FROM pg_class WHERE relname ~ '^hp_history' AND relkind IN ('p', 'r')
  AND relowner <> 'regress_hp_user'::regrole;
ALTER TABLE hp OWNER TO CURRENT_USER;

-- the partitions belong to the system
INSERT INTO hp_history_p2010 VALUES (1);
DELETE FROM hp_history_default;
TRUNCATE hp_history_p2010;
DROP TABLE hp_history_p2010;
DROP TABLE hp_history;
ALTER TABLE hp_history DETACH PARTITION hp_history_p2010;
CREATE TABLE hp_part PARTITION OF hp_history FOR VALUES FROM ('1999-01-01') TO ('2000-01-01');
CREATE TABLE hp_part (LIKE hp_history);
ALTER TABLE hp_history ATTACH PARTITION hp_part FOR VALUES FROM ('1999-01-01') TO ('2000-01-01');
ALTER TABLE hp_part INHERIT hp_history_p2010;
DROP TABLE hp_part;
ALTER TABLE hp_history_p2010 ADD COLUMN foo int;

-- another interval applies to new partitions, and fills gaps
INSERT INTO hp (id, sys_start, sys_end) OVERRIDING SYSTEM VALUE
  VALUES (1, '2008-01-01', '2008-02-03');
ALTER TABLE hp SET SYSTEM VERSIONING (HISTORY PARTITION BY SYSTEM_TIME INTERVAL '5 years');
SELECT pg_maintain_history('hp');
SELECT * FROM hp_partitions ORDER BY parent, relname;
ALTER TABLE hp SET SYSTEM VERSIONING (HISTORY PARTITION BY SYSTEM_TIME INTERVAL '1 month');
INSERT INTO hp (id, sys_start, sys_end) OVERRIDING SYSTEM VALUE
  VALUES (1, '2003-01-01', '2003-02-03');
SELECT pg_maintain_history('hp');
SELECT * FROM hp_partitions ORDER BY parent, relname;

-- without the maintenance, everything goes to the default partition
BEGIN;
ALTER TABLE hp DROP SYSTEM VERSIONING KEEP HISTORY;
DO $$
DECLARE part regclass;
BEGIN
  FOR part IN SELECT i.inhrelid FROM pg_inherits i JOIN pg_class c ON c.oid = i.inhrelid
    WHERE inhparent = 'hp_history'::regclass AND
      substring(pg_get_expr(c.relpartbound, c.oid) FROM 'TO \(''([^'']+)')::timestamptz > now()
  LOOP
    EXECUTE format('DROP TABLE %s', part);
  END LOOP;
END $$;
ALTER TABLE hp SET SYSTEM VERSIONING (HISTORY TABLE hp_history, HISTORY FROM '2000-01-01');
COMMIT;
SELECT hp_ready('hp_history');
UPDATE hp SET id = id + 100;
SELECT tableoid::regclass, count(*) FROM hp_history WHERE sys_end > '2020-01-01' GROUP BY 1;
-- it needs to be told again
SELECT pg_maintain_history('hp');
SELECT hp_ready('hp_history');
ALTER TABLE hp SET SYSTEM VERSIONING (HISTORY PARTITION BY SYSTEM_TIME INTERVAL '1 year');
SELECT pg_maintain_history('hp');
SELECT hp_ready('hp_history');
SELECT count(*) FROM hp_history_default;
SELECT count(*) FROM hp_history WHERE sys_end > '2020-01-01';
SELECT pg_check_versioning('hp');

--
-- DELETE HISTORY
--

CREATE FUNCTION hp_trigger() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  RAISE NOTICE '% % % ON % %: % versions left', TG_NAME, TG_WHEN, TG_OP,
    TG_TABLE_NAME, TG_LEVEL, (SELECT count(*) FROM hp_history);
  RETURN NULL;
END $$;
CREATE TRIGGER hp_delete AFTER DELETE HISTORY ON hp
  FOR EACH STATEMENT EXECUTE FUNCTION hp_trigger();
CREATE TRIGGER hp_both AFTER TRUNCATE OR DELETE HISTORY OR INSERT ON hp
  EXECUTE FUNCTION hp_trigger();
SELECT pg_get_triggerdef(oid) FROM pg_trigger WHERE tgrelid = 'hp'::regclass ORDER BY tgname;
CREATE TRIGGER hp_bad BEFORE DELETE HISTORY ON hp EXECUTE FUNCTION hp_trigger();
CREATE TRIGGER hp_bad AFTER DELETE HISTORY ON hp FOR EACH ROW EXECUTE FUNCTION hp_trigger();
CREATE TRIGGER hp_bad AFTER DELETE HISTORY ON hp REFERENCING OLD TABLE AS o
  EXECUTE FUNCTION hp_trigger();
CREATE TRIGGER hp_bad AFTER DELETE HISTORY ON hp_partitions EXECUTE FUNCTION hp_trigger();
CREATE TRIGGER hp_bad AFTER DELETE HISTORY OR DELETE HISTORY ON hp EXECUTE FUNCTION hp_trigger();

DELETE HISTORY FROM hp WHERE id = 77;
ALTER TABLE hp DISABLE TRIGGER hp_both;
-- the partition for 2010 is empty then, the one for 2011 isn't deleted from
SELECT pg_relation_size('hp_history_p2010') > 0 AS used;
BEGIN;
DELETE HISTORY FROM hp BEFORE SYSTEM_TIME '2010-12-31 23:59:59.999999';
SELECT pg_relation_size('hp_history_p2010') > 0 AS used;
SELECT id, sys_end FROM hp_history WHERE sys_end < '2020-01-01' ORDER BY sys_end;
ROLLBACK;
SELECT id, sys_end FROM hp_history WHERE sys_end < '2020-01-01' ORDER BY sys_end;
-- not the whole partition
BEGIN;
DELETE HISTORY FROM hp BEFORE SYSTEM_TIME '2010-12-31 23:59:59.999998';
SELECT id, sys_end FROM hp_history WHERE sys_end < '2020-01-01' ORDER BY sys_end;
ROLLBACK;
-- a cursor uses it, so this takes the slow way
BEGIN;
DECLARE c CURSOR FOR SELECT id FROM hp_history_p2010 ORDER BY id;
DELETE HISTORY FROM hp BEFORE SYSTEM_TIME '2011-01-01';
FETCH ALL FROM c;
SELECT count(*) FROM hp_history_p2010;
ROLLBACK;
-- so does a transaction with a snapshot
BEGIN ISOLATION LEVEL REPEATABLE READ;
DELETE HISTORY FROM hp BEFORE SYSTEM_TIME '2011-01-01';
SELECT pg_relation_size('hp_history_p2010') > 0 AS used;
ROLLBACK;
-- EXPLAIN doesn't delete anything
EXPLAIN (COSTS OFF) DELETE HISTORY FROM hp BEFORE SYSTEM_TIME '2005-01-01';
SELECT count(*) FROM hp_history WHERE sys_end < '2020-01-01';
PREPARE hp_del(timestamptz) AS DELETE HISTORY FROM hp BEFORE SYSTEM_TIME $1;
EXECUTE hp_del('2005-01-01');
EXECUTE hp_del('2011-12-31');
DO $$
DECLARE t timestamptz := '2012-01-01'; n int;
BEGIN
  DELETE HISTORY FROM hp BEFORE SYSTEM_TIME t;
  GET DIAGNOSTICS n = ROW_COUNT;
  RAISE NOTICE '% rows', n;
END $$;
SELECT hekind, hecurrent, hehistory, hestart, heend FROM pg_history_erasure
  WHERE herelid = 'hp'::regclass ORDER BY hetime;
SELECT pg_history_complete('hp', '2010-01-01'), pg_history_complete('hp', '2015-01-01');
-- the empty partitions go away; one whose rows were deleted one by one stays
-- as long as a concurrent transaction could see them, so empty all of them
DELETE HISTORY FROM hp;
SELECT count(*) FROM hp_history;
SELECT pg_maintain_history('hp');
SELECT * FROM hp_partitions ORDER BY parent, relname;
SELECT hp_ready('hp_history');

--
-- statistics
--

SELECT pg_stat_force_next_flush();
SELECT relid = 'hp'::regclass AS relid, schemaname, relname, histrelname,
       partitions > 1 AS partitions, n_live_tup, n_default_tup, total_size > 0 AS size,
       oldest_version, last_expiry
  FROM pg_stat_history WHERE relname = 'hp';
INSERT INTO hp (id, sys_start, sys_end) OVERRIDING SYSTEM VALUE
  VALUES (1, '2003-01-01', '2003-02-03'), (1, '2001-01-01', '2002-02-03'), (2, '2011-01-01', '2012-02-03');
ANALYZE hp_history;
SELECT oldest_version FROM pg_stat_history WHERE relname = 'hp';
SET ROLE regress_hp_user;
SELECT relname, oldest_version FROM pg_stat_history WHERE relname = 'hp';
SELECT pg_maintain_history('hp');
RESET ROLE;
GRANT MAINTAIN ON hp TO regress_hp_user;
SET ROLE regress_hp_user;
SELECT pg_maintain_history('hp');
RESET ROLE;
SELECT * FROM hp_partitions ORDER BY parent, relname;
DROP TABLE hp;
SELECT * FROM hp_partitions;

SELECT pg_maintain_history('pg_class');
SELECT pg_maintain_history(0);

--
-- time zones
--

CREATE TABLE hptz (id int) WITH SYSTEM VERSIONING
  (HISTORY PARTITION BY SYSTEM_TIME INTERVAL '1 day', HISTORY TIME ZONE 'Europe/Berlin');
INSERT INTO hptz (id, sys_start, sys_end) OVERRIDING SYSTEM VALUE VALUES
  (1, '2020-01-01', '2020-03-28 22:59:59'),
  (2, '2020-01-01', '2020-03-29 00:00'),
  (3, '2020-01-01', '2020-03-29 21:59:59'),
  (4, '2020-01-01', '2020-03-29 22:00');
SET timezone = 'America/New_York';
SELECT pg_maintain_history('hptz');
SET timezone = 'UTC';
SELECT * FROM hp_partitions ORDER BY parent, relname;
SELECT id, tableoid::regclass FROM hptz_history ORDER BY id;
ALTER TABLE hptz SET SYSTEM VERSIONING (HISTORY PARTITION BY SYSTEM_TIME INTERVAL '6 hours');
INSERT INTO hptz (id, sys_start, sys_end) OVERRIDING SYSTEM VALUE VALUES
  (1, '2010-01-01', '2010-03-28 05:59:59'),
  (2, '2010-01-01', '2010-03-28 06:00:00');
SELECT pg_maintain_history('hptz');
SELECT id, tableoid::regclass FROM hptz_history WHERE sys_end < '2020-01-01' ORDER BY id;
DROP TABLE hptz;

--
-- other kinds of tables
--

CREATE TEMP TABLE hptemp (id int PRIMARY KEY) WITH SYSTEM VERSIONING
  PARTITION BY SYSTEM_TIME INTERVAL '1 year';
INSERT INTO hptemp (id, sys_start, sys_end) OVERRIDING SYSTEM VALUE
  VALUES (1, '2003-01-01', '2003-02-03');
SELECT pg_maintain_history('hptemp');
SELECT tableoid::regclass, * FROM hptemp_history;
-- a partition whose rows were deleted one by one goes away, too; others can't
-- have a snapshot for a temporary table
DELETE HISTORY FROM hptemp WHERE id = 1;
SELECT pg_relation_size('hptemp_history_p2003') > 0 AS used;
SELECT pg_maintain_history('hptemp');
SELECT to_regclass('hptemp_history_p2003');
DROP TABLE hptemp;

-- a partitioned table with a partitioned history
CREATE TABLE hpp (id int, x text) PARTITION BY RANGE (id);
CREATE TABLE hpp1 PARTITION OF hpp FOR VALUES FROM (0) TO (10);
ALTER TABLE hpp SET SYSTEM VERSIONING PARTITION BY SYSTEM_TIME INTERVAL '1 year';
CREATE TABLE hpp2 (x text, id int) WITH SYSTEM VERSIONING
  (HISTORY PARTITION BY SYSTEM_TIME INTERVAL '1 month');
INSERT INTO hpp2 (x, id, sys_start, sys_end) OVERRIDING SYSTEM VALUE VALUES
  ('a', 11, '2015-01-01', '2015-02-03'), ('b', 11, '2015-02-03', '2016-04-05'),
  ('c', 11, '2016-04-05', NULL);
SELECT pg_maintain_history('hpp2');
SELECT * FROM hp_partitions ORDER BY parent, relname;
ALTER TABLE hpp ATTACH PARTITION hpp2 FOR VALUES FROM (10) TO (20);
SELECT * FROM hp_partitions ORDER BY parent, relname;
SELECT id, x, sys_end, tableoid::regclass FROM hpp_history ORDER BY sys_end;
UPDATE hpp SET x = 'd';
SELECT pg_maintain_history('hpp2');
SELECT pg_maintain_history('hpp');
SELECT id, x, tableoid::regclass FROM hpp_history WHERE x < 'c' ORDER BY sys_end;
SELECT pg_check_versioning('hpp');
ALTER TABLE hpp DETACH PARTITION hpp2;
SELECT svrelid::regclass, svpartition FROM pg_system_versioning
  WHERE svrelid::regclass::text ~ '^hpp' ORDER BY svrelid::regclass::text COLLATE "C";
SELECT id, x FROM hpp2 FOR SYSTEM_TIME AS OF '2015-06-01';
SELECT count(*) FROM hpp_history;
SELECT pg_check_versioning('hpp2');
DROP TABLE hpp, hpp2;

-- foreign keys to old versions
CREATE TABLE hpfk_p (id int PRIMARY KEY) WITH SYSTEM VERSIONING PARTITION BY SYSTEM_TIME INTERVAL '1 year';
CREATE TABLE hpfk_c (id int PRIMARY KEY, pid int REFERENCES hpfk_p ON DELETE CASCADE)
  WITH SYSTEM VERSIONING PARTITION BY SYSTEM_TIME INTERVAL '1 year';
INSERT INTO hpfk_p VALUES (1), (2);
INSERT INTO hpfk_c VALUES (1, 1), (2, 2);
DELETE FROM hpfk_p WHERE id = 1;
SELECT id, pid FROM hpfk_c_history;
SELECT pg_check_versioning('hpfk_p'), pg_check_versioning('hpfk_c');
DROP TABLE hpfk_p, hpfk_c;

--
-- existing tables
--

CREATE TABLE hpa_old (id int, sys_start timestamptz NOT NULL, sys_end timestamptz NOT NULL)
  PARTITION BY RANGE (sys_end);
CREATE TABLE hpa_old1 PARTITION OF hpa_old FOR VALUES FROM ('2010-01-01') TO ('2013-04-05');
INSERT INTO hpa_old VALUES (1, '2009-01-01', '2010-01-01'), (1, '2010-01-01', '2012-01-01');
CREATE TABLE hpa (id int PRIMARY KEY);
-- there must be a place for all rows
ALTER TABLE hpa SET SYSTEM VERSIONING (HISTORY TABLE hpa_old, HISTORY FROM '2009-01-01');
CREATE TABLE hpa_rest PARTITION OF hpa_old DEFAULT;
ALTER TABLE hpa SET SYSTEM VERSIONING (HISTORY TABLE hpa_old, HISTORY FROM '2009-01-01',
  HISTORY PARTITION BY SYSTEM_TIME INTERVAL '2 years');
SELECT * FROM hp_partitions ORDER BY parent, relname;
SELECT pg_maintain_history('hpa');
SELECT * FROM hp_partitions ORDER BY parent, relname;
ALTER TABLE hpa DROP SYSTEM VERSIONING KEEP HISTORY;
SELECT relversioning, count(*) > 3 AS many FROM pg_class
  WHERE relkind IN ('p', 'r') AND relname ~ '^hpa_' GROUP BY 1;
DROP TABLE hpa_old;
-- not partitioned the right way
CREATE TABLE hpa_old (id int, sys_start timestamptz NOT NULL, sys_end timestamptz NOT NULL)
  PARTITION BY RANGE (sys_start);
ALTER TABLE hpa SET SYSTEM VERSIONING (HISTORY TABLE hpa_old);
DROP TABLE hpa_old;
CREATE TABLE hpa_old (id int, sys_start timestamptz NOT NULL, sys_end timestamptz NOT NULL)
  PARTITION BY LIST (sys_end);
ALTER TABLE hpa SET SYSTEM VERSIONING (HISTORY TABLE hpa_old);
DROP TABLE hpa_old;
CREATE TABLE hpa_old (id int, sys_start timestamptz NOT NULL, sys_end timestamptz NOT NULL);
ALTER TABLE hpa SET SYSTEM VERSIONING (HISTORY TABLE hpa_old,
  HISTORY PARTITION BY SYSTEM_TIME INTERVAL '2 years');
ALTER TABLE hpa SET SYSTEM VERSIONING (HISTORY TABLE hpa_old);
ALTER TABLE hpa SET SYSTEM VERSIONING (HISTORY PARTITION BY SYSTEM_TIME INTERVAL '2 years');
DROP TABLE hpa;

--
-- LIKE, and what psql shows
--

CREATE TABLE hpl (id int PRIMARY KEY) WITH SYSTEM VERSIONING (
  HISTORY PARTITION BY SYSTEM_TIME INTERVAL '1 year',
  HISTORY RETENTION MINIMUM '1 year' ALIGN YEAR MAXIMUM '10 years',
  HISTORY TIME ZONE 'Europe/Berlin', TIME CONFLICT ADJUST);
SET intervalstyle = 'iso_8601';
CREATE TABLE hpl_copy (LIKE hpl INCLUDING VERSIONING);
CREATE TEMP TABLE hpl_temp (LIKE hpl INCLUDING ALL);
RESET intervalstyle;
\d hpl_copy
\d hpl_copy_history
\d hpl_copy_history_default
INSERT INTO hpl_temp VALUES (1);
UPDATE hpl_temp SET id = 2;
SELECT id FROM hpl_temp FOR SYSTEM_TIME ALL ORDER BY id;
ALTER TABLE hpl_copy SET SYSTEM VERSIONING (HISTORY RETENTION NONE);
\d hpl_copy
CREATE TABLE hpl_plain (LIKE hpl EXCLUDING VERSIONING);
\d hpl_plain
-- publications have the partitioned table only
BEGIN;
SET LOCAL client_min_messages = 'error';
CREATE SCHEMA hp_schema
  CREATE TABLE hp_pub (id int PRIMARY KEY) WITH SYSTEM VERSIONING (
    HISTORY PARTITION BY SYSTEM_TIME INTERVAL '1 year');
CREATE PUBLICATION hp_pub1 FOR ALL TABLES;
CREATE PUBLICATION hp_pub2 FOR ALL TABLES WITH (publish_via_partition_root = true);
CREATE PUBLICATION hp_pub3 FOR ALL TABLES WITH (publish_history = false);
CREATE PUBLICATION hp_pub4 FOR TABLES IN SCHEMA hp_schema;
CREATE PUBLICATION hp_pub5 FOR TABLES IN SCHEMA hp_schema WITH (publish_via_partition_root = true);
CREATE PUBLICATION hp_pub6 FOR TABLE hp_schema.hp_pub WITH (publish_via_partition_root = true);
SELECT pubname, tablename, attnames FROM pg_publication_tables
  WHERE schemaname = 'hp_schema' ORDER BY 1, 2;
SAVEPOINT s;
CREATE PUBLICATION hp_pub7 FOR TABLE hp_schema.hp_pub_history_default;
ROLLBACK;

DROP TABLE hpl, hpl_copy, hpl_temp, hpl_plain;

DROP VIEW hp_partitions;
DROP FUNCTION hp_ready, hp_trigger;
DROP ROLE regress_hp_user;
