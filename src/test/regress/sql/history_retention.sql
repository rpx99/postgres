--
-- Retention periods of the history
--

SET timezone = 'UTC';
SET datestyle = 'ISO, YMD';
SET intervalstyle = 'postgres';
\set VERBOSITY terse

--
-- options
--

CREATE TABLE hr (id int PRIMARY KEY, x text) WITH SYSTEM VERSIONING (
  HISTORY RETENTION MINIMUM '8 years' ALIGN YEAR MAXIMUM '10 years');
CREATE VIEW hr_options AS
  SELECT svminimum, svminalign, svmaximum, svmaxalign, svtimezone
  FROM pg_system_versioning WHERE svrelid = 'hr'::regclass;
SELECT * FROM hr_options;
ALTER TABLE hr SET SYSTEM VERSIONING (HISTORY RETENTION MAXIMUM '7 years');
SELECT * FROM hr_options;
ALTER TABLE hr SET SYSTEM VERSIONING (HISTORY RETENTION MAXIMUM '7 years 3 months' ALIGN YEAR MINIMUM '1 day',
  HISTORY TIME ZONE 'Europe/Berlin');
SELECT * FROM hr_options;
ALTER TABLE hr SET SYSTEM VERSIONING (HISTORY RETENTION NONE);
SELECT * FROM hr_options;
ALTER TABLE hr SET SYSTEM VERSIONING (TIME CONFLICT ADJUST);
SELECT * FROM hr_options;

-- errors
ALTER TABLE hr SET SYSTEM VERSIONING (HISTORY RETENTION MINIMUM '2 years' MAXIMUM '1 year');
ALTER TABLE hr SET SYSTEM VERSIONING (HISTORY RETENTION MINIMUM '2 years' MINIMUM '1 year');
ALTER TABLE hr SET SYSTEM VERSIONING (HISTORY RETENTION MINIMUM '2 years', HISTORY RETENTION NONE);
ALTER TABLE hr SET SYSTEM VERSIONING (HISTORY RETENTION MINIMUM '-2 years');
ALTER TABLE hr SET SYSTEM VERSIONING (HISTORY RETENTION MINIMUM '1 year -1 day');
ALTER TABLE hr SET SYSTEM VERSIONING (HISTORY RETENTION MINIMUM '0');
ALTER TABLE hr SET SYSTEM VERSIONING (HISTORY RETENTION MAXIMUM 'infinity');
ALTER TABLE hr SET SYSTEM VERSIONING (HISTORY RETENTION);
SELECT * FROM hr_options;

-- the words are still names
CREATE TEMP TABLE retention (minimum int, maximum int, align int);
SELECT minimum, maximum AS align, align retention FROM retention;
DROP TABLE retention;

--
-- minimum
--

INSERT INTO hr SELECT g, 'a' FROM generate_series(1, 4) g;
UPDATE hr SET x = 'b' WHERE id = 1;
INSERT INTO hr (id, x, sys_start, sys_end) OVERRIDING SYSTEM VALUE VALUES
  (1, 'old', '2001-01-01', now() - interval '3 years 1 day'),
  (2, 'old', '2001-01-01', now() - interval '3 years' + interval '1 hour'),
  (3, 'old', '2001-01-01', now() - interval '3 years 1 day');
ALTER TABLE hr SET SYSTEM VERSIONING (HISTORY RETENTION MINIMUM '3 years');
CREATE VIEW hr_rows AS
  SELECT count(*) AS total, count(x) AS with_x FROM hr_history;

DELETE HISTORY FROM hr;
DELETE HISTORY FROM hr WHERE id = 2;
DELETE HISTORY FROM hr BEFORE SYSTEM_TIME now() - interval '3 years' + interval '2 hours';
REDACT HISTORY hr (x) WHERE id = 2;
REDACT HISTORY hr (x) WHERE x = 'nobody';
ERASE FROM hr WHERE id = 3;
ERASE FROM hr WHERE id = 77;
SELECT * FROM hr_rows;
-- the message tells more
\set VERBOSITY default
ERASE FROM hr WHERE id = 3;
\set VERBOSITY terse
-- these are old enough
BEGIN;
REDACT HISTORY hr (x) WHERE id = 3;
SELECT * FROM hr_rows;
DELETE HISTORY FROM hr WHERE id = 3;
DELETE HISTORY FROM hr BEFORE SYSTEM_TIME now() - interval '3 years';
SELECT * FROM hr_rows;
ROLLBACK;
-- a command fails as a whole, but not the transaction
BEGIN;
SAVEPOINT s;
DELETE HISTORY FROM hr WHERE id <= 2;
ROLLBACK TO s;
SELECT * FROM hr_rows;
COMMIT;

-- other ways to get rid of old versions
DROP TABLE hr;
DROP TABLE hr CASCADE;
TRUNCATE hr;
ALTER TABLE hr DROP COLUMN x DROP HISTORY;
ALTER TABLE hr DROP SYSTEM VERSIONING DROP HISTORY;
CREATE SCHEMA hr_schema CREATE TABLE t (id int) WITH SYSTEM VERSIONING (HISTORY RETENTION MINIMUM '1 day');
INSERT INTO hr_schema.t VALUES (1);
DROP SCHEMA hr_schema CASCADE;
-- they become old versions
DELETE FROM hr_schema.t;
DROP SCHEMA hr_schema CASCADE;
ALTER TABLE hr_schema.t SET SYSTEM VERSIONING (HISTORY RETENTION NONE);
DROP SCHEMA hr_schema CASCADE;
-- an empty table has nothing to protect
CREATE TABLE hr0 (id int) WITH SYSTEM VERSIONING (HISTORY RETENTION MINIMUM '1 day');
DROP TABLE hr0;
-- temporary tables don't last
CREATE TEMP TABLE hrtemp (id int) WITH SYSTEM VERSIONING (HISTORY RETENTION MINIMUM '1 day');
INSERT INTO hrtemp VALUES (1);
DROP TABLE hrtemp;

-- privileges
CREATE ROLE regress_hr_owner;
CREATE ROLE regress_hr_user;
ALTER TABLE hr OWNER TO regress_hr_owner;
GRANT ALL ON hr TO regress_hr_user;
SET ROLE regress_hr_owner;
ALTER TABLE hr SET SYSTEM VERSIONING (HISTORY RETENTION NONE);
RESET ROLE;
SET ROLE regress_hr_user;
ALTER TABLE hr SET SYSTEM VERSIONING (HISTORY RETENTION NONE);
RESET ROLE;
-- the error message tells the end of an old version only to those who can read it
CREATE FUNCTION hr_detail() RETURNS text LANGUAGE plpgsql AS $$
DECLARE detail text;
BEGIN
  DELETE HISTORY FROM hr;
  RETURN NULL;
EXCEPTION WHEN OTHERS THEN
  GET STACKED DIAGNOSTICS detail = PG_EXCEPTION_DETAIL;
  RETURN regexp_replace(detail, '\d{4}-\S+ \S+[+-]\d\d', '(time)', 'g');
END $$;
GRANT DELETE HISTORY ON hr TO regress_hr_user;
SET ROLE regress_hr_user;
SELECT hr_detail();
RESET ROLE;
GRANT SELECT HISTORY ON hr TO regress_hr_user;
SET ROLE regress_hr_user;
SELECT hr_detail();
RESET ROLE;
DROP FUNCTION hr_detail;
GRANT SYSTEM VERSIONING ON hr TO regress_hr_owner;
SET ROLE regress_hr_owner;
ALTER TABLE hr SET SYSTEM VERSIONING (HISTORY RETENTION MINIMUM '4 years');
RESET ROLE;
DELETE HISTORY FROM hr WHERE id = 3;

-- aligned at the end of the year, so it's always more than the period
ALTER TABLE hr SET SYSTEM VERSIONING (HISTORY RETENTION MINIMUM '1 year' ALIGN YEAR,
  HISTORY TIME ZONE 'UTC');
INSERT INTO hr (id, x, sys_start, sys_end) OVERRIDING SYSTEM VALUE VALUES
  (11, 'x', '2001-01-01', date_trunc('year', now()) - interval '1 year'),
  (12, 'x', '2001-01-01', date_trunc('year', now()) - interval '1 year 1 microsecond');
DELETE HISTORY FROM hr WHERE id = 11;
DELETE HISTORY FROM hr WHERE id = 12;

--
-- maximum
--

SELECT id, sys_end > now() - interval '3 years' AS young FROM hr_history ORDER BY id, sys_end;
-- nothing is deleted without it
SELECT pg_maintain_history('hr');
SELECT * FROM hr_rows;
CREATE FUNCTION hr_trigger() RETURNS trigger LANGUAGE plpgsql AS
  $$ BEGIN RAISE NOTICE '%', TG_OP; RETURN NULL; END $$;
CREATE TRIGGER hr_trigger AFTER DELETE HISTORY ON hr EXECUTE FUNCTION hr_trigger();
ALTER TABLE hr ENABLE ROW LEVEL SECURITY, FORCE ROW LEVEL SECURITY;
DELETE FROM hr WHERE id = 4;
ALTER TABLE hr SET SYSTEM VERSIONING (HISTORY RETENTION MAXIMUM '3 years');
SELECT pg_maintain_history('hr');
SELECT id, sys_end > now() - interval '3 years' AS young FROM hr_history ORDER BY id, sys_end;
SELECT pg_maintain_history('hr');
SELECT hekind, herole, hecurrent, hehistory, hestart, heend < now() - interval '3 years' AS heend, hereason
  FROM pg_history_erasure WHERE herelid = 'hr'::regclass AND hekind = 'm';
SELECT last_expiry IS NOT NULL AS expired, partitions FROM pg_stat_history WHERE relname = 'hr';
SELECT pg_history_complete('hr', '2010-01-01');
-- short periods are exact
ALTER TABLE hr SET SYSTEM VERSIONING (HISTORY RETENTION MAXIMUM '1 microsecond');
SELECT pg_maintain_history('hr');
SELECT * FROM hr_rows;
SELECT count(*) FROM hr;
DROP TABLE hr CASCADE;

-- a function call doesn't round to whole days, as the background process does
CREATE TABLE hrd (id int) WITH SYSTEM VERSIONING (HISTORY RETENTION MAXIMUM '1 day');
INSERT INTO hrd (id, sys_start, sys_end) OVERRIDING SYSTEM VALUE VALUES
  (1, '2001-01-01', now() - interval '24 hours 1 second'),
  (2, '2001-01-01', now() - interval '23 hours');
SELECT pg_maintain_history('hrd');
SELECT id FROM hrd_history;
DROP TABLE hrd;

-- with partitions, and a minimum
CREATE TABLE hrp (id int PRIMARY KEY, x text) WITH SYSTEM VERSIONING (
  HISTORY PARTITION BY SYSTEM_TIME INTERVAL '1 year',
  HISTORY RETENTION MINIMUM '3 years' MAXIMUM '3 years' ALIGN YEAR);
INSERT INTO hrp (id, x, sys_start, sys_end) OVERRIDING SYSTEM VALUE VALUES
  (1, 'a', '2001-01-01', '2005-01-01'), (1, 'b', '2005-01-01', '2006-01-01'),
  (2, 'c', '2005-01-01', now() - interval '2 years');
INSERT INTO hrp VALUES (3, 'd');
UPDATE hrp SET x = 'e';
SELECT pg_maintain_history('hrp');
SELECT id, x FROM hrp_history ORDER BY id;
SELECT partitions >= 4 AS partitions FROM pg_stat_history WHERE relname = 'hrp';
DELETE HISTORY FROM hrp;
DELETE HISTORY FROM hrp BEFORE SYSTEM_TIME '2015-01-01';
DROP TABLE hrp;
ALTER TABLE hrp SET SYSTEM VERSIONING (HISTORY RETENTION NONE);
DELETE HISTORY FROM hrp;
DROP TABLE hrp;

-- partitions of the table itself
CREATE TABLE hrt (id int, x text) PARTITION BY RANGE (id);
CREATE TABLE hrt1 PARTITION OF hrt FOR VALUES FROM (0) TO (10);
ALTER TABLE hrt SET SYSTEM VERSIONING (HISTORY RETENTION MINIMUM '2 years');
CREATE TABLE hrt2 (id int, x text) WITH SYSTEM VERSIONING (HISTORY RETENTION MINIMUM '2 years' ALIGN YEAR);
CREATE TABLE hrt3 (id int, x text) WITH SYSTEM VERSIONING (HISTORY RETENTION MINIMUM '1 year');
INSERT INTO hrt2 VALUES (10, 'a');
UPDATE hrt2 SET x = 'b';
ALTER TABLE hrt ATTACH PARTITION hrt2 FOR VALUES FROM (10) TO (20);
ALTER TABLE hrt SET SYSTEM VERSIONING (HISTORY RETENTION MINIMUM '25 months' ALIGN YEAR);
ALTER TABLE hrt ATTACH PARTITION hrt2 FOR VALUES FROM (10) TO (20);
ALTER TABLE hrt ATTACH PARTITION hrt3 FOR VALUES FROM (20) TO (30);
ERASE FROM hrt WHERE id = 10;
DROP TABLE hrt;
-- it takes the retention period along
ALTER TABLE hrt DETACH PARTITION hrt2;
SELECT svrelid::regclass, svminimum, svminalign FROM pg_system_versioning
  WHERE svrelid IN ('hrt'::regclass, 'hrt2'::regclass)
  ORDER BY svrelid::regclass::text COLLATE "C";
DROP TABLE hrt2;
DROP TABLE hrt;
ALTER TABLE hrt2 SET SYSTEM VERSIONING (HISTORY RETENTION NONE);
DROP TABLE hrt2;

DROP FUNCTION hr_trigger;
DROP ROLE regress_hr_owner, regress_hr_user;
