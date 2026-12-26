--
-- Privileges for the history of system-versioned tables, row-level security
-- for old versions, and DELETE HISTORY, REDACT HISTORY and ERASE
--

SET datestyle = 'ISO, YMD';
CREATE ROLE regress_he_owner;
CREATE ROLE regress_he_user;
CREATE ROLE regress_he_auditor;
CREATE SCHEMA he AUTHORIZATION regress_he_owner;
GRANT USAGE ON SCHEMA he TO PUBLIC;
SET search_path = he, public;

-- what is in the log, without times
CREATE VIEW he.log AS
  SELECT hetable, hekind, herole, hecurrent, hehistory,
         hestart < heend AS range, heend <= hetime AS past, hereason
  FROM pg_history_erasure WHERE heschema = 'he' ORDER BY oid;

SET ROLE regress_he_owner;
CREATE TABLE cust (
  id int PRIMARY KEY,
  name text,
  email text UNIQUE,
  amount int,
  upname text GENERATED ALWAYS AS (upper(name)) STORED,
  lowmail text GENERATED ALWAYS AS (lower(email)) VIRTUAL
) WITH SYSTEM VERSIONING;
INSERT INTO cust (id, name, email, amount)
  SELECT g, 'Name ' || g, 'Mail' || g, g * 100 FROM generate_series(1, 9) g;
UPDATE cust SET amount = amount + 1;
UPDATE cust SET amount = amount + 1 WHERE id <= 5;
RESET ROLE;
SELECT id, count(*) FROM cust_history GROUP BY id ORDER BY id;

--
-- Privileges
--
-- GRANT ALL doesn't contain them, and the owner has only SELECT HISTORY
GRANT ALL ON cust TO regress_he_user;
SELECT r, p, has_table_privilege(r, 'he.cust', p)
FROM unnest(ARRAY['regress_he_user', 'regress_he_owner']) r,
     unnest(ARRAY['SELECT', 'SELECT HISTORY', 'DELETE HISTORY', 'SYSTEM VERSIONING']) WITH ORDINALITY u(p, n)
ORDER BY r, n;

-- every action fails without its privilege
SET ROLE regress_he_user;
SELECT count(*) FROM cust;
SELECT count(*) FROM cust FOR SYSTEM_TIME ALL;
SELECT count(*) FROM cust FOR SYSTEM_TIME AS OF now();
SELECT count(*) FROM cust_history;
SET default_system_time = '2020-01-01';
SELECT count(*) FROM cust;
RESET default_system_time;
SELECT pg_history_complete('cust', now());
DELETE HISTORY FROM cust;
DELETE HISTORY FROM cust WHERE id = 1;
DELETE HISTORY FROM cust BEFORE SYSTEM_TIME now();
REDACT HISTORY cust (name, upname) WHERE id = 1;
ERASE FROM cust WHERE id = 1;
EXPLAIN (COSTS OFF) ERASE FROM cust WHERE id = 1;
ALTER TABLE cust SET SYSTEM VERSIONING SUSPEND;
SELECT count(*) FROM pg_history_erasure;
-- these change the current rows as before
BEGIN;
UPDATE cust SET amount = 0 WHERE id = 9;
DELETE FROM cust WHERE id = 9;
ROLLBACK;
RESET ROLE;

SET ROLE regress_he_owner;
SELECT count(*) FROM cust FOR SYSTEM_TIME ALL;
DELETE HISTORY FROM cust WHERE id = 1;
REDACT HISTORY cust (amount) WHERE id = 1;
ERASE FROM cust WHERE id = 1;
ALTER TABLE cust SET SYSTEM VERSIONING SUSPEND;
ALTER TABLE cust SET SYSTEM VERSIONING RESUME;
ALTER TABLE cust DROP SYSTEM VERSIONING KEEP HISTORY;
ALTER TABLE cust DROP SYSTEM VERSIONING DROP HISTORY;
ALTER TABLE cust DROP COLUMN amount DROP HISTORY;
-- nor by the usual commands
DELETE FROM cust_history;
UPDATE cust_history SET name = 'x';
INSERT INTO cust_history SELECT * FROM cust_history;
TRUNCATE cust_history;
RESET ROLE;

-- nor are there statistics for others
ANALYZE cust, cust_history;
SET ROLE regress_he_user;
SELECT DISTINCT tablename FROM pg_stats WHERE tablename IN ('cust', 'cust_history');
RESET ROLE;

-- DELETE HISTORY without SELECT HISTORY is enough if nothing is read
GRANT DELETE HISTORY ON cust TO regress_he_user;
SET ROLE regress_he_user;
BEGIN;
DELETE HISTORY FROM cust WHERE id = 1;
ROLLBACK;
BEGIN;
DELETE HISTORY FROM cust RETURNING id;
ROLLBACK;
BEGIN;
REDACT HISTORY cust (amount) WHERE id = 1;
ROLLBACK;
BEGIN;
DELETE HISTORY FROM cust BEFORE SYSTEM_TIME '2020-01-01';
REDACT HISTORY cust (amount) WHERE true;
DELETE HISTORY FROM cust;
ROLLBACK;
RESET ROLE;
-- privileges for columns
GRANT SELECT HISTORY (id) ON cust TO regress_he_user;
SET ROLE regress_he_user;
BEGIN;
DELETE HISTORY FROM cust WHERE id = 1;
ROLLBACK;
BEGIN;
DELETE HISTORY FROM cust WHERE amount = 100;
ROLLBACK;
BEGIN;
ERASE FROM cust WHERE id = 1;
ROLLBACK;
RESET ROLE;
-- ERASE needs both
REVOKE DELETE ON cust FROM regress_he_user;
SET ROLE regress_he_user;
ERASE FROM cust WHERE id = 1;
RESET ROLE;

-- SYSTEM VERSIONING doesn't replace ownership
GRANT SYSTEM VERSIONING ON cust TO regress_he_user;
SET ROLE regress_he_user;
ALTER TABLE cust SET SYSTEM VERSIONING SUSPEND;
RESET ROLE;
-- the owner can grant it
SET ROLE regress_he_owner;
BEGIN;
GRANT SYSTEM VERSIONING ON cust TO regress_he_owner;
ALTER TABLE cust SET SYSTEM VERSIONING SUSPEND;
ALTER TABLE cust SET SYSTEM VERSIONING RESUME;
ALTER TABLE cust DROP SYSTEM VERSIONING DROP HISTORY;
ROLLBACK;
BEGIN;
GRANT DELETE HISTORY ON cust TO regress_he_owner;
ALTER TABLE cust DROP COLUMN amount DROP HISTORY;
ROLLBACK;
-- the history table doesn't have privileges of its own
GRANT SELECT ON cust_history TO regress_he_user;
REVOKE ALL ON cust_history FROM regress_he_user;
RESET ROLE;

-- REVOKE ALL contains them
SELECT relacl FROM pg_class WHERE oid = 'he.cust'::regclass;
REVOKE ALL ON cust FROM regress_he_user;
SELECT relacl FROM pg_class WHERE oid = 'he.cust'::regclass;
SELECT attname, attacl FROM pg_attribute WHERE attrelid = 'he.cust'::regclass AND attacl IS NOT NULL;

-- the owner can't lose SELECT HISTORY
SET ROLE regress_he_owner;
BEGIN;
REVOKE SELECT HISTORY ON cust FROM regress_he_owner;
REVOKE SELECT HISTORY (id), SELECT (name) ON cust FROM regress_he_user, regress_he_owner;
SELECT count(*) FROM cust_history;
-- no warning
REVOKE DELETE HISTORY ON cust FROM regress_he_owner;
REVOKE GRANT OPTION FOR SELECT HISTORY ON cust FROM regress_he_owner;
REVOKE SELECT HISTORY ON cust FROM regress_he_user;
REVOKE ALL ON cust FROM regress_he_owner;
ROLLBACK;
RESET ROLE;
-- they don't make sense for other objects
GRANT SELECT HISTORY ON SCHEMA he TO regress_he_user;
GRANT DELETE HISTORY (id) ON cust TO regress_he_user;

-- predefined role; pg_read_all_data isn't enough
GRANT pg_read_all_data TO regress_he_auditor;
SET ROLE regress_he_auditor;
SELECT count(*) FROM cust;
SELECT count(*) FROM cust FOR SYSTEM_TIME ALL;
RESET ROLE;
GRANT pg_read_all_history TO regress_he_auditor;
SET ROLE regress_he_auditor;
SELECT count(*) FROM cust FOR SYSTEM_TIME ALL;
SELECT count(*) FROM pg_history_erasure WHERE heschema = 'he';
DELETE HISTORY FROM cust;
RESET ROLE;

-- a SECURITY DEFINER function doesn't show old versions to its caller
SET ROLE regress_he_owner;
CREATE FUNCTION amounts() RETURNS bigint LANGUAGE sql SECURITY DEFINER
  SET search_path = he
  AS 'SELECT sum(amount) FROM cust WHERE id = 1';
CREATE FUNCTION amounts2() RETURNS bigint LANGUAGE plpgsql SECURITY DEFINER
  AS 'BEGIN RETURN (SELECT sum(amount) FROM he.cust WHERE id = 1); END';
CREATE FUNCTION amounts3() RETURNS bigint LANGUAGE sql SECURITY DEFINER
  SET default_system_time = '2020-01-01' SET search_path = he
  AS 'SELECT count(*) FROM cust';
RESET ROLE;
SET ROLE regress_he_user;
SET default_system_time = '2020-01-01';
SELECT amounts(), amounts2(), amounts3();
SHOW default_system_time;
RESET default_system_time;
SELECT amounts(), amounts2(), amounts3();
RESET ROLE;

--
-- DELETE HISTORY
--
GRANT DELETE, DELETE HISTORY, SYSTEM VERSIONING ON cust TO regress_he_owner;
SET ROLE regress_he_owner;
EXPLAIN (COSTS OFF) DELETE HISTORY FROM cust WHERE amount = 1;
DELETE HISTORY FROM cust WHERE id = 1 WITH REASON 'case 1'
  RETURNING id, amount, sys_start < sys_end AS ok;
SELECT id, amount FROM cust FOR SYSTEM_TIME ALL WHERE id IN (1, 2) ORDER BY id, amount;
-- with an alias, and other tables
DELETE HISTORY FROM cust AS c USING generate_series(2, 2) g
  WHERE c.id = g AND cust.amount = 200;
DELETE HISTORY FROM cust AS c USING generate_series(2, 2) g
  WHERE c.id = g AND c.amount = 200 RETURNING c.id, c.amount, g;
WITH x AS (SELECT 2 AS i) DELETE HISTORY FROM cust c USING x WHERE id = i;
-- BEFORE
DELETE HISTORY FROM cust FOR SYSTEM_TIME BEFORE '2020-01-01';
DELETE HISTORY FROM cust c FOR SYSTEM_TIME BEFORE now() WHERE c.id = 3 AND c.amount = 300;
DELETE HISTORY FROM cust BEFORE SYSTEM_TIME
  (SELECT min(sys_end) FROM cust FOR SYSTEM_TIME ALL WHERE id = 3) WHERE id = 3;
DELETE HISTORY FROM cust BEFORE SYSTEM_TIME NULL;
DELETE HISTORY FROM cust BEFORE SYSTEM_TIME 5;
DELETE HISTORY FROM cust BEFORE SYSTEM_TIME clock_timestamp();
DELETE HISTORY FROM cust BEFORE valid_time '2020-01-01';
DELETE HISTORY FROM cust BEFORE SYSTEM_TIME sys_start;
-- current rows are still there
SELECT id, amount FROM cust FOR SYSTEM_TIME ALL WHERE id IN (1, 2, 3) ORDER BY id, amount;

--
-- REDACT HISTORY
--
REDACT HISTORY cust (id) WHERE id = 4;
REDACT HISTORY cust (sys_start) WHERE id = 4;
REDACT HISTORY cust (sys_end) WHERE id = 4;
REDACT HISTORY cust (nix) WHERE id = 4;
REDACT HISTORY cust (ctid) WHERE id = 4;
REDACT HISTORY cust (email[1]) WHERE id = 4;
REDACT HISTORY cust (email, email) WHERE id = 4;
REDACT HISTORY cust (lowmail) WHERE id = 4;
REDACT HISTORY cust (name) WHERE id = 4;	-- upname reveals it
REDACT HISTORY cust (name, upname);
REDACT HISTORY cust (name, upname, email) WHERE id = 4 WITH REASON 'case 2';
SELECT id, name, upname, email, lowmail, amount FROM cust FOR SYSTEM_TIME ALL
  WHERE id = 4 ORDER BY amount;
-- the current row, too: first UPDATE, then REDACT HISTORY
BEGIN;
UPDATE cust SET name = NULL, email = NULL WHERE id = 4;
REDACT HISTORY cust (name, upname, email) WHERE id = 4 WITH REASON 'case 2';
COMMIT;
SELECT count(*), count(name), count(upname), count(email) FROM cust FOR SYSTEM_TIME ALL
  WHERE id = 4;

--
-- ERASE
--
EXPLAIN (COSTS OFF) ERASE FROM cust WHERE id = 5;
ERASE FROM cust;
ERASE FROM cust WHERE id = 5 WITH REASON 'case 3';
SELECT count(*) FROM cust FOR SYSTEM_TIME ALL WHERE id = 5;
ERASE FROM cust AS c WHERE c.id = 5;	-- nothing left
-- a row that the same transaction has changed
BEGIN;
UPDATE cust SET amount = 0 WHERE id = 6;
UPDATE cust SET amount = 1 WHERE id = 6;
ERASE FROM cust WHERE id = 6;
COMMIT;
SELECT count(*) FROM cust FOR SYSTEM_TIME ALL WHERE id = 6;
-- it can come back
INSERT INTO cust (id, name) VALUES (5, 'new');
SELECT id, name FROM cust FOR SYSTEM_TIME ALL WHERE id = 5;
-- not with RETURNING, and not in WITH
ERASE FROM cust WHERE id = 7 RETURNING *;
WITH e AS (DELETE HISTORY FROM cust WHERE id = 7 RETURNING *) SELECT * FROM e;
-- prepared, and in functions
PREPARE er(int) AS ERASE FROM cust WHERE id = $1;
EXECUTE er(7);
DO $$
DECLARE
  n int;
  a int;
  reason text := 'erase';		-- not reserved
BEGIN
  DELETE HISTORY FROM cust WHERE id = 8 RETURNING amount INTO a;
  GET DIAGNOSTICS n = ROW_COUNT;
  RAISE NOTICE 'deleted %, amount %', n, a;
  ERASE FROM cust WHERE id = 8;
  GET DIAGNOSTICS n = ROW_COUNT;
  RAISE NOTICE 'erased %', n;
END
$$;
CREATE FUNCTION er2() RETURNS void BEGIN ATOMIC ERASE FROM cust WHERE id = 7; END;
-- no change of the past while looking at it
SET default_system_time = '2020-01-01';
DELETE HISTORY FROM cust WHERE id = 9;
REDACT HISTORY cust (amount) WHERE id = 9;
ERASE FROM cust WHERE id = 9;
RESET default_system_time;
BEGIN READ ONLY;
DELETE HISTORY FROM cust WHERE id = 9;
ROLLBACK;
BEGIN READ ONLY;
ERASE FROM cust WHERE id = 9;
ROLLBACK;
-- a rolled back command doesn't leave a record
BEGIN;
ERASE FROM cust WHERE id = 9 WITH REASON 'rolled back';
ROLLBACK;
-- wrong tables
DELETE HISTORY FROM cust_history;
ERASE FROM cust_history WHERE true;
DELETE HISTORY FROM pg_class;
REDACT HISTORY nix (a) WHERE true;
RESET ROLE;

--
-- Records
--
SELECT * FROM he.log;
SELECT count(*) FROM pg_history_erasure
  WHERE heschema = 'he' AND herelid <> 'he.cust'::regclass;

CREATE TABLE compl (id int PRIMARY KEY, a text) WITH SYSTEM VERSIONING;
INSERT INTO compl VALUES (1, 'a'), (2, 'a');
SELECT clock_timestamp() AS t1 \gset
UPDATE compl SET a = 'b';
SELECT clock_timestamp() AS t2 \gset
UPDATE compl SET a = 'c' WHERE id = 1;
SELECT clock_timestamp() AS t3 \gset
SELECT pg_history_complete('compl', '2020-01-01') AS t0,
       pg_history_complete('compl', :'t1') AS t1, pg_history_complete('compl', :'t2') AS t2,
       pg_history_complete('compl', :'t3') AS t3, pg_history_complete('compl', now());
REDACT HISTORY compl (a) WHERE id = 3;	-- no rows
SELECT pg_history_complete('compl', :'t1') AS t1;
REDACT HISTORY compl (a) WHERE a = 'a' AND id = 2;
SELECT pg_history_complete('compl', :'t1') AS t1, pg_history_complete('compl', :'t2') AS t2,
       pg_history_complete('compl', :'t3') AS t3;
DELETE HISTORY FROM compl WHERE a = 'b';
SELECT pg_history_complete('compl', :'t1') AS t1, pg_history_complete('compl', :'t2') AS t2,
       pg_history_complete('compl', :'t3') AS t3;
ERASE FROM compl WHERE id = 2;
SELECT pg_history_complete('compl', :'t3') AS t3, pg_history_complete('compl', clock_timestamp());
SELECT pg_history_complete('pg_class', now());
SELECT pg_history_complete(0::regclass, now());
-- the record outlives the table
DROP TABLE compl;
SELECT hetable, hekind, hecurrent, hehistory, range, past FROM he.log WHERE hetable = 'compl';

--
-- Statistics don't keep the values
--
CREATE TABLE st (id int PRIMARY KEY, name text, k int) WITH SYSTEM VERSIONING;
CREATE INDEX st_lower ON st (lower(name));
CREATE STATISTICS st_ext (mcv) ON name, k FROM st;
INSERT INTO st SELECT g, CASE WHEN g % 2 = 0 THEN 'Erika' ELSE 'Max' END, g % 2 FROM generate_series(1, 100) g;
UPDATE st SET k = k;
ANALYZE st, st_history;
CREATE VIEW he.known AS
  SELECT tablename, attname FROM pg_stats
  WHERE schemaname = 'he' AND tablename LIKE 'st%' AND most_common_vals::text ILIKE '%erika%'
  UNION ALL
  SELECT statistics_name, 'ext' FROM pg_stats_ext
  WHERE statistics_schemaname = 'he' AND most_common_vals::text ILIKE '%erika%'
  ORDER BY 1, 2;
SELECT * FROM he.known;
BEGIN;
UPDATE st SET name = 'x' WHERE name = 'Erika';
REDACT HISTORY st (name) WHERE name = 'Erika';
COMMIT;
SELECT * FROM he.known;
SELECT tablename, attname, null_frac FROM pg_stats
  WHERE schemaname = 'he' AND tablename LIKE 'st%' AND attname = 'name' ORDER BY 1;
UPDATE st SET name = 'Erika';
ANALYZE st;
ERASE FROM st WHERE true;
SELECT * FROM he.known;
DROP TABLE st;

--
-- Row-level security applies to old versions
--
CREATE TABLE doc (id int PRIMARY KEY, who text, a text) WITH SYSTEM VERSIONING;
INSERT INTO doc VALUES (1, 'regress_he_user', 'a'), (2, 'other', 'a'), (3, 'regress_he_user', 'a');
UPDATE doc SET a = 'b';
UPDATE doc SET who = 'other' WHERE id = 3;
ALTER TABLE doc ENABLE ROW LEVEL SECURITY;
CREATE POLICY own ON doc USING (who = current_user);
GRANT SELECT, DELETE, SELECT HISTORY, DELETE HISTORY ON doc TO regress_he_user;
SET ROLE regress_he_user;
SELECT id, a FROM doc FOR SYSTEM_TIME ALL ORDER BY id, a;
SELECT id, a FROM doc_history ORDER BY id, a;
EXPLAIN (COSTS OFF) DELETE HISTORY FROM doc WHERE id = 1;
BEGIN;
DELETE HISTORY FROM doc;
ROLLBACK;
BEGIN;
REDACT HISTORY doc (a) WHERE true;
ROLLBACK;
BEGIN;
ERASE FROM doc WHERE true;
ROLLBACK;
RESET ROLE;
-- statistics don't reveal what the policy hides
ANALYZE doc, doc_history;
SET ROLE regress_he_user;
SELECT count(*) FROM pg_stats WHERE tablename IN ('doc', 'doc_history');
RESET ROLE;
-- a policy FOR HISTORY replaces them
CREATE POLICY hist ON doc FOR HISTORY TO regress_he_user USING (id = 2);
CREATE POLICY bad ON doc FOR HISTORY USING (true) WITH CHECK (true);
SELECT policyname, cmd, qual, with_check FROM pg_policies WHERE schemaname = 'he' ORDER BY 1;
\d doc
SET ROLE regress_he_user;
SELECT id, a FROM doc ORDER BY id;
SELECT id, a FROM doc FOR SYSTEM_TIME ALL ORDER BY id, a;
SELECT id, a FROM doc_history ORDER BY id, a;
BEGIN;
DELETE HISTORY FROM doc RETURNING id;
ROLLBACK;
RESET ROLE;
-- for all others, there are no old versions now
GRANT SELECT, SELECT HISTORY ON doc TO regress_he_auditor;
SET ROLE regress_he_auditor;
SELECT count(*) FROM doc FOR SYSTEM_TIME ALL;
RESET ROLE;

--
-- Triggers, rules, foreign keys
--
CREATE TABLE trg (id int PRIMARY KEY, a int) WITH SYSTEM VERSIONING;
CREATE TABLE trgref (id int REFERENCES trg ON DELETE CASCADE);
INSERT INTO trg SELECT g, 0 FROM generate_series(1, 3) g;
INSERT INTO trgref VALUES (1), (2);
UPDATE trg SET a = 1;
ALTER TABLE trg DROP COLUMN a KEEP HISTORY, ADD COLUMN b int;
CREATE FUNCTION trgg() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  RAISE NOTICE '% %', TG_WHEN, OLD.id;
  IF OLD.id = 3 THEN RETURN NULL; END IF;
  RETURN OLD;
END
$$;
CREATE TRIGGER trg_b BEFORE DELETE ON trg FOR EACH ROW EXECUTE FUNCTION trgg();
CREATE TRIGGER trg_a AFTER DELETE ON trg FOR EACH ROW EXECUTE FUNCTION trgg();
-- a dropped column that lives on in the history
REDACT HISTORY trg (a) WHERE id = 2;
SELECT id, a FROM trg_history ORDER BY id;
ERASE FROM trg WHERE id = 1;
SELECT * FROM trgref;
ERASE FROM trg WHERE id = 3;	-- the trigger prevents it
SELECT count(*) FROM trg FOR SYSTEM_TIME ALL WHERE id = 3;
CREATE RULE trg_r AS ON DELETE TO trg DO INSTEAD NOTHING;
ERASE FROM trg WHERE id = 2;
DROP TABLE trg, trgref;

--
-- Partitions
--
CREATE TABLE part (id int, k int, a text, PRIMARY KEY (id, k)) PARTITION BY LIST (k) WITH SYSTEM VERSIONING;
CREATE TABLE part1 PARTITION OF part FOR VALUES IN (1);
CREATE TABLE part2 PARTITION OF part FOR VALUES IN (2);
INSERT INTO part VALUES (1, 1, 'a'), (1, 2, 'a'), (2, 2, 'a');
UPDATE part SET a = 'b';
ERASE FROM part1 WHERE id = 1;
DELETE HISTORY FROM part2;
REDACT HISTORY part (k) WHERE id = 1;
REDACT HISTORY part (a) WHERE id = 1 AND k = 1;
ERASE FROM part WHERE id = 1 AND k = 2;
SELECT * FROM part FOR SYSTEM_TIME ALL ORDER BY id, k, a;
-- a detached partition takes the records along
ALTER TABLE part DETACH PARTITION part2;
SELECT hetable, herelid::regclass, hekind, hecurrent, hehistory FROM pg_history_erasure
  WHERE heschema = 'he' AND hetable = 'part' ORDER BY herelid::regclass::text, hekind;
DROP TABLE part, part2;

-- nobody sees old versions of other partitions, not even with a function that
-- is so cheap that it would be called first
CREATE TABLE sec (id int, a text) PARTITION BY LIST (id) WITH SYSTEM VERSIONING;
CREATE TABLE sec1 PARTITION OF sec FOR VALUES IN (1);
CREATE TABLE sec2 PARTITION OF sec FOR VALUES IN (2, 3) PARTITION BY LIST (id);
CREATE TABLE sec22 PARTITION OF sec2 FOR VALUES IN (2);
CREATE TABLE sec23 PARTITION OF sec2 FOR VALUES IN (3);
INSERT INTO sec VALUES (1, 'one'), (2, 'two'), (3, 'three');
UPDATE sec SET a = 'new';
GRANT SELECT, SELECT HISTORY ON sec1, sec2 TO regress_he_user;
CREATE FUNCTION leak(text) RETURNS bool LANGUAGE plpgsql COST 0.0000001 AS
  $$ BEGIN RAISE NOTICE 'leak: %', $1; RETURN true; END $$;
SET ROLE regress_he_user;
SELECT id, a FROM sec1 FOR SYSTEM_TIME ALL WHERE leak(a) ORDER BY a;
SELECT id FROM sec2 FOR SYSTEM_TIME ALL WHERE leak(a) AND a <> 'new' ORDER BY a;
EXPLAIN (COSTS OFF) SELECT id FROM sec1 FOR SYSTEM_TIME ALL WHERE leak(a);
RESET ROLE;
-- that goes for policies of the partition, too
CREATE POLICY sec1_policy ON sec1 USING (leak(a));
ALTER TABLE sec1 ENABLE ROW LEVEL SECURITY;
SET ROLE regress_he_user;
SELECT id, a FROM sec1 FOR SYSTEM_TIME ALL ORDER BY a;
RESET ROLE;
DROP TABLE sec;
DROP FUNCTION leak;

--
-- Application time: the whole row, whatever its valid time
--
CREATE TABLE bi (id int4range, vf date, vt date, a text, PERIOD FOR valid_time (vf, vt),
  PRIMARY KEY (id, valid_time WITHOUT OVERLAPS)) WITH SYSTEM VERSIONING;
INSERT INTO bi VALUES
  ('[1,2)', '2020-01-01', '2030-01-01', 'a'), ('[2,3)', '2020-01-01', '2030-01-01', 'a');
UPDATE bi FOR PORTION OF valid_time FROM '2024-01-01' TO '2025-01-01' SET a = 'b';
REDACT HISTORY bi (vf) WHERE id = '[1,2)';
REDACT HISTORY bi (a) WHERE id = '[1,2)';
ERASE FROM bi WHERE id = '[2,3)';
SELECT id, vf, vt, a FROM bi FOR SYSTEM_TIME ALL ORDER BY id, vf, vt;
DROP TABLE bi;

--
-- Triggers
--
CREATE TABLE trig (id int, a text) WITH SYSTEM VERSIONING;
CREATE FUNCTION trig_func() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  RAISE NOTICE '% % % ON %', TG_NAME, TG_WHEN, TG_OP, TG_TABLE_NAME;
  RETURN NULL;
END $$;
CREATE TRIGGER trig_history AFTER DELETE HISTORY ON trig EXECUTE FUNCTION trig_func();
CREATE TRIGGER trig_delete AFTER DELETE ON trig EXECUTE FUNCTION trig_func();
INSERT INTO trig VALUES (1, 'a'), (2, 'a');
UPDATE trig SET a = 'b';
DELETE FROM trig WHERE id = 1;
DELETE HISTORY FROM trig WHERE id = 3;
DELETE HISTORY FROM trig WHERE id = 1;
REDACT HISTORY trig (a) WHERE true;
ERASE FROM trig WHERE id = 2;
SELECT count(*) FROM trig FOR SYSTEM_TIME ALL;
DROP TABLE trig;
DROP FUNCTION trig_func;

-- clean up
DROP SCHEMA he CASCADE;
DROP ROLE regress_he_owner, regress_he_user, regress_he_auditor;
