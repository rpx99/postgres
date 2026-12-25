--
-- SYSTEM VERSIONING: columns that are left out
--
SET client_min_messages = warning;
CREATE FUNCTION svc_change(sql text) RETURNS text LANGUAGE plpgsql AS $$
-- does the statement create a version and change the start of system time?
DECLARE n bigint; s timestamptz; n2 bigint; s2 timestamptz;
BEGIN
  SELECT count(*) FROM svc_history INTO n;
  SELECT max(sys_start) FROM svc INTO s;
  EXECUTE sql;
  SELECT count(*) FROM svc_history INTO n2;
  SELECT max(sys_start) FROM svc INTO s2;
  RETURN format('%s versions, %s start', n2 - n, CASE WHEN s = s2 THEN 'same' ELSE 'new' END);
END $$;

CREATE TABLE svc (id int PRIMARY KEY, x text, hits int WITHOUT SYSTEM VERSIONING,
  note text DEFAULT 'n' WITHOUT SYSTEM VERSIONING NOT NULL,
  doubled int GENERATED ALWAYS AS (hits * 2) VIRTUAL) WITH SYSTEM VERSIONING;
\d svc
\d svc_history
SELECT attname FROM pg_attribute WHERE attrelid = 'svc'::regclass AND NOT attversioned;
INSERT INTO svc VALUES (1, 'a', 0);

SELECT svc_change('UPDATE svc SET hits = hits + 1');
SELECT svc_change('UPDATE svc SET hits = NULL, note = repeat(''long'', 100000)');
SELECT svc_change('UPDATE svc SET hits = 2, x = x');
SELECT svc_change('UPDATE svc SET hits = 3, x = ''b''');
-- nothing changes at all
SELECT svc_change('UPDATE svc SET hits = hits');
SELECT svc_change('UPDATE svc SET id = id');
SELECT svc_change('MERGE INTO svc USING (VALUES (1)) v(i) ON id = i WHEN MATCHED THEN UPDATE SET hits = 4');
SELECT svc_change('INSERT INTO svc VALUES (1) ON CONFLICT (id) DO UPDATE SET hits = 5');
SELECT svc_change('INSERT INTO svc VALUES (1) ON CONFLICT (id) DO UPDATE SET hits = 6, x = ''c''');
-- a trigger has the last word
CREATE FUNCTION svc_trigger() RETURNS trigger LANGUAGE plpgsql AS
  $$ BEGIN NEW.x := NEW.x || NEW.hits; RETURN NEW; END $$;
CREATE TRIGGER t BEFORE UPDATE OF hits ON svc FOR EACH ROW EXECUTE FUNCTION svc_trigger();
SELECT svc_change('UPDATE svc SET hits = 7');
DROP TRIGGER t ON svc;
-- the history has the values as of the end of the version
SELECT id, x, hits, length(note) AS note, doubled FROM svc_history ORDER BY sys_start;

-- a version that others can have seen isn't lost if both kinds of changes
-- happen in one transaction
BEGIN;
UPDATE svc SET hits = 8;
UPDATE svc SET hits = 9;
UPDATE svc SET x = 'later';
SELECT id, x, hits FROM svc_history ORDER BY sys_start DESC LIMIT 1;
-- but our own version is
UPDATE svc SET hits = 10;
UPDATE svc SET x = 'even later';
COMMIT;
SELECT count(*) FROM svc_history WHERE x = 'later';
SELECT x, hits, sys_start = (SELECT max(sys_end) FROM svc_history) AS seamless FROM svc;
BEGIN;
UPDATE svc SET hits = 11;
DELETE FROM svc;
COMMIT;
SELECT x, hits FROM svc_history ORDER BY sys_end DESC LIMIT 1;
SELECT count(*) AS bad FROM svc_history WHERE sys_start >= sys_end;
DROP TABLE svc;

-- foreign keys and unique keys
CREATE TABLE svc_p (id int PRIMARY KEY, x text) WITH SYSTEM VERSIONING;
CREATE TABLE svc (id int PRIMARY KEY, pid int REFERENCES svc_p,
  hits int WITHOUT SYSTEM VERSIONING, code int WITHOUT SYSTEM VERSIONING UNIQUE,
  lastp int WITHOUT SYSTEM VERSIONING REFERENCES svc_p) WITH SYSTEM VERSIONING;
INSERT INTO svc_p VALUES (1), (2);
INSERT INTO svc VALUES (1, 1, 0, 1, 1);
UPDATE svc_p SET x = 'later';
-- neither key is checked against the changes of system time
BEGIN;
UPDATE svc SET hits = 1;
UPDATE svc SET hits = 2;
COMMIT;
UPDATE svc SET lastp = 2;
UPDATE svc SET code = 2;
INSERT INTO svc VALUES (2, 1, 0, 1, 1);
UPDATE svc SET lastp = 3;
SELECT indexdef FROM pg_indexes WHERE tablename = 'svc_history' ORDER BY indexdef COLLATE "C";
DROP TABLE svc, svc_p;

-- application-time periods
CREATE TABLE svc (id int4range, x text, hits int WITHOUT SYSTEM VERSIONING,
  a date, b date, PERIOD FOR valid (a, b),
  PRIMARY KEY (id, valid WITHOUT OVERLAPS)) WITH SYSTEM VERSIONING;
INSERT INTO svc VALUES ('[1,2)', 'a', 0, '2020-01-01', '2021-01-01');
UPDATE svc FOR PORTION OF valid FROM '2020-01-01' TO '2021-01-01' SET hits = 1;
SELECT count(*) FROM svc_history;
UPDATE svc FOR PORTION OF valid FROM '2020-03-01' TO '2020-06-01' SET hits = 2;
SELECT id, x, hits, a, b FROM svc_history;
SELECT id, x, hits, a, b FROM svc ORDER BY a;
DROP TABLE svc;

-- later changes of the definition
CREATE TABLE svc (id int PRIMARY KEY, hits int WITHOUT SYSTEM VERSIONING);
\d svc
INSERT INTO svc VALUES (1, 0);
UPDATE svc SET hits = 1;
ALTER TABLE svc SET SYSTEM VERSIONING;
ALTER TABLE svc ADD COLUMN note text WITHOUT SYSTEM VERSIONING;
ALTER TABLE svc ALTER COLUMN hits TYPE bigint;
SELECT svc_change('UPDATE svc SET hits = 2, note = ''x''');
ALTER TABLE svc DROP COLUMN hits KEEP HISTORY;
SELECT attname FROM pg_attribute WHERE attrelid = 'svc'::regclass AND NOT attversioned;
SELECT svc_change('UPDATE svc SET note = ''y''');
ALTER TABLE svc DROP SYSTEM VERSIONING;
UPDATE svc SET note = 'z';
DROP TABLE svc, svc_history;

-- inheritance and partitions
CREATE TABLE svc (id int, hits int WITHOUT SYSTEM VERSIONING);
CREATE TABLE svc_c () INHERITS (svc);
CREATE TABLE svc_c2 (hits int);
ALTER TABLE svc_c2 ADD id int;
ALTER TABLE svc_c2 INHERIT svc;
CREATE TABLE svc_c3 (id int WITHOUT SYSTEM VERSIONING) INHERITS (svc);
SELECT attrelid::regclass, attname FROM pg_attribute
  WHERE attrelid::regclass::text LIKE 'svc%' AND NOT attversioned ORDER BY 1, attnum;
DROP TABLE svc, svc_c, svc_c2, svc_c3;
CREATE TABLE svc (id int, hits int WITHOUT SYSTEM VERSIONING) PARTITION BY LIST (id);
CREATE TABLE svc_1 PARTITION OF svc FOR VALUES IN (1);
CREATE TABLE svc_2 PARTITION OF svc (id WITHOUT SYSTEM VERSIONING) FOR VALUES IN (2);
CREATE TABLE svc_2 (id int WITHOUT SYSTEM VERSIONING, hits int WITHOUT SYSTEM VERSIONING);
ALTER TABLE svc ATTACH PARTITION svc_2 FOR VALUES IN (2);
\d svc_1
DROP TABLE svc, svc_2;

-- errors
CREATE TABLE svc (a int WITHOUT SYSTEM VERSIONING WITHOUT SYSTEM VERSIONING);
CREATE TABLE svc (a date WITHOUT SYSTEM VERSIONING, b date, PERIOD FOR valid (a, b));
CREATE TABLE svc (s timestamptz GENERATED ALWAYS AS ROW START WITHOUT SYSTEM VERSIONING,
  e timestamptz GENERATED ALWAYS AS ROW END, PERIOD FOR SYSTEM_TIME (s, e));
CREATE DOMAIN svc_dom AS int WITHOUT SYSTEM VERSIONING;
DROP FUNCTION svc_change, svc_trigger;
