--
-- SYSTEM VERSIONING
--
-- The actual times differ between runs, so the tests only compare them.
--

--
-- CREATE TABLE
--
CREATE TABLE sv_short (id int PRIMARY KEY, x text) WITH SYSTEM VERSIONING;
\d+ sv_short
\d+ sv_short_history
CREATE TABLE sv_full (
  id int PRIMARY KEY,
  x text,
  s timestamptz GENERATED ALWAYS AS ROW START,
  e timestamptz GENERATED ALWAYS AS ROW END,
  PERIOD FOR SYSTEM_TIME (s, e)
) WITH SYSTEM VERSIONING (HISTORY TABLE sv_full_old, TIME CONFLICT ADJUST);
\d+ sv_full
\d sv_full_old
-- storage parameters can be combined with it
CREATE TABLE sv_opts (id int) WITH (fillfactor = 70) WITH SYSTEM VERSIONING;
SELECT relname, relversioning, reloptions FROM pg_class
  WHERE relname ~ '^sv_' AND relkind = 'r' ORDER BY relname COLLATE "C";
SELECT svrelid::regclass, svhistrelid::regclass, svconflict, svsince <= clock_timestamp() AS since_ok
  FROM pg_system_versioning WHERE svrelid::regclass::text ~ '^sv_'
  ORDER BY svrelid::regclass::text COLLATE "C";
SELECT pername, pertype, perstart, perend, perrange, percheck FROM pg_period
  WHERE perrelid = 'sv_short'::regclass;
-- a system-time period without versioning just stamps the rows
CREATE TABLE sv_period (
  id int,
  s timestamptz GENERATED ALWAYS AS ROW START,
  e timestamptz GENERATED ALWAYS AS ROW END,
  PERIOD FOR SYSTEM_TIME (s, e));
INSERT INTO sv_period VALUES (1), (2);
SELECT s AS s1 FROM sv_period WHERE id = 1 \gset
UPDATE sv_period SET id = 3 WHERE id = 1;
SELECT id, s > :'s1' AS later, e FROM sv_period ORDER BY id;
DROP TABLE sv_period;

-- errors
CREATE TABLE sv_bad (id int, s timestamptz GENERATED ALWAYS AS ROW START);
CREATE TABLE sv_bad (id int, s timestamptz GENERATED ALWAYS AS ROW START, e timestamptz GENERATED ALWAYS AS ROW END);
CREATE TABLE sv_bad (id int, s timestamptz GENERATED ALWAYS AS ROW START, e timestamptz, PERIOD FOR SYSTEM_TIME (s, e));
CREATE TABLE sv_bad (id int, s timestamptz GENERATED ALWAYS AS ROW START, e timestamptz GENERATED ALWAYS AS ROW END, PERIOD FOR SYSTEM_TIME (e, s));
CREATE TABLE sv_bad (id int, s timestamp GENERATED ALWAYS AS ROW START, e timestamp GENERATED ALWAYS AS ROW END, PERIOD FOR SYSTEM_TIME (s, e));
CREATE TABLE sv_bad (id int, s timestamptz(3) GENERATED ALWAYS AS ROW START, e timestamptz(3) GENERATED ALWAYS AS ROW END, PERIOD FOR SYSTEM_TIME (s, e));
CREATE TABLE sv_bad (id int, s timestamptz GENERATED ALWAYS AS ROW START, e timestamptz GENERATED ALWAYS AS ROW END, PERIOD FOR SYSTEM_TIME (s, x));
CREATE TABLE sv_bad (id int, sys_start int) WITH SYSTEM VERSIONING;
CREATE TABLE sv_bad (id int) WITH SYSTEM VERSIONING (HISTORY TABLE sv_full);
CREATE TABLE sv_bad (id int) WITH SYSTEM VERSIONING (HISTORY TABLE a, HISTORY TABLE b);
CREATE TABLE sv_bad (id int) WITH SYSTEM VERSIONING (TIME CONFLICT foo);
CREATE TABLE sv_bad () INHERITS (sv_short) WITH SYSTEM VERSIONING;
CREATE TABLE sv_bad () INHERITS (sv_short);
CREATE TEMP TABLE sv_bad (id int) WITH SYSTEM VERSIONING ON COMMIT DELETE ROWS;
-- temporary and unlogged tables have a history of their kind
CREATE TEMP TABLE sv_temp (id int) WITH SYSTEM VERSIONING;
CREATE UNLOGGED TABLE sv_unlogged (id int) WITH SYSTEM VERSIONING;
SELECT relname, relpersistence FROM pg_class WHERE relname ~ '^sv_(temp|unl)' ORDER BY 1;
DROP TABLE sv_temp, sv_unlogged;
SELECT relname FROM pg_class WHERE relname ~ '^sv_(temp|unl)';

--
-- Changes
--
INSERT INTO sv_short VALUES (1, 'a'), (2, 'b');
SELECT * FROM sv_short ORDER BY id;
SELECT count(DISTINCT sys_start), min(sys_end) FROM sv_short;
UPDATE sv_short SET x = 'c' WHERE id = 1;
DELETE FROM sv_short WHERE id = 2;
SELECT id, h.x AS old, t.x AS new, h.sys_start < h.sys_end AS ok, h.sys_end = t.sys_start AS adjacent
  FROM sv_short_history h LEFT JOIN sv_short t USING (id) ORDER BY id;
-- RETURNING gives the right times
UPDATE sv_short SET x = 'd' RETURNING old.sys_start < new.sys_start AS ok, old.sys_end, new.sys_end;
SELECT id, x, sys_end = lead(sys_start) OVER (PARTITION BY id ORDER BY sys_start) AS adjacent
  FROM (SELECT id, x, sys_start, sys_end FROM sv_short_history UNION ALL
        SELECT id, x, sys_start, sys_end FROM sv_short) s
  ORDER BY id, sys_start;
-- the system sets the times, nobody else
INSERT INTO sv_short (id, sys_start) VALUES (9, now());
INSERT INTO sv_short (id, sys_end) VALUES (9, now());
INSERT INTO sv_short (id, sys_start, sys_end) VALUES (9, DEFAULT, DEFAULT);
UPDATE sv_short SET sys_start = now();
UPDATE sv_short SET sys_end = now();
UPDATE sv_short SET sys_start = DEFAULT WHERE id = 9;
DELETE FROM sv_short WHERE id = 9;
-- COPY
COPY sv_short FROM stdin;
10	x
11	y
\.
COPY sv_short (id, sys_start) FROM stdin;
\.
COPY sv_short TO stdout;
SELECT id, sys_start = max(sys_start) OVER () AS ok FROM sv_short ORDER BY id;
BEGIN;
CREATE TABLE sv_freeze (id int) WITH SYSTEM VERSIONING;
COPY sv_freeze FROM stdin (FREEZE);
\.
ROLLBACK;
DELETE FROM sv_short;
TRUNCATE sv_short;

--
-- Several changes in one transaction leave one row, never an empty period
--
CREATE TABLE sv_tx (id int PRIMARY KEY, x text) WITH SYSTEM VERSIONING;
INSERT INTO sv_tx VALUES (1, 'a');
BEGIN;
UPDATE sv_tx SET x = 'b' WHERE id = 1;
UPDATE sv_tx SET x = 'c' WHERE id = 1;
INSERT INTO sv_tx VALUES (2, 'x');
UPDATE sv_tx SET x = 'y' WHERE id = 2;
DELETE FROM sv_tx WHERE id = 2;
INSERT INTO sv_tx VALUES (2, 'z');
SELECT id, x, sys_start = pg_system_time() AS ok FROM sv_tx ORDER BY id;
COMMIT;
SELECT id, x, sys_start < sys_end AS ok FROM sv_tx_history ORDER BY id;
-- delete and insert the same key again
BEGIN;
DELETE FROM sv_tx WHERE id = 1;
INSERT INTO sv_tx VALUES (1, 'again');
COMMIT;
SELECT id, x, sys_start < sys_end AS ok FROM sv_tx_history ORDER BY id, sys_start;
-- savepoints
BEGIN;
SAVEPOINT s1;
UPDATE sv_tx SET x = 's1' WHERE id = 1;
ROLLBACK TO s1;
UPDATE sv_tx SET x = 's2' WHERE id = 1;
SAVEPOINT s2;
UPDATE sv_tx SET x = 's3' WHERE id = 1;
RELEASE s2;
UPDATE sv_tx SET x = 's4' WHERE id = 1;
SAVEPOINT s3;
DELETE FROM sv_tx WHERE id = 2;
ROLLBACK TO s3;
COMMIT;
SELECT id, x FROM sv_tx ORDER BY id;
SELECT id, x, sys_start < sys_end AS ok FROM sv_tx_history ORDER BY id, sys_start;
-- rolled back, no history
BEGIN;
DELETE FROM sv_tx;
SELECT count(*) FROM sv_tx_history;
ROLLBACK;
SELECT count(*) FROM sv_tx_history;
-- several commands in one: a CTE
WITH d AS (DELETE FROM sv_tx WHERE id = 1 RETURNING *),
     u AS (UPDATE sv_tx SET x = 'cte' WHERE id = 2 RETURNING *)
  SELECT * FROM d UNION ALL SELECT * FROM u;
SELECT id, x FROM sv_tx_history ORDER BY id, sys_start;
-- many rows, more than are buffered
INSERT INTO sv_tx SELECT g, repeat('x', 100) FROM generate_series(1000, 3499) g;
UPDATE sv_tx SET x = 'many' WHERE id >= 1000;
SELECT count(*), count(DISTINCT id), bool_and(sys_start < sys_end) FROM sv_tx_history WHERE id >= 1000;
-- large values
INSERT INTO sv_tx SELECT 5000, string_agg(sha256(g::text::bytea)::text, '') FROM generate_series(1, 500) g;
SELECT md5(x) AS toasted FROM sv_tx WHERE id = 5000 \gset
UPDATE sv_tx SET x = 'small' WHERE id = 5000;
VACUUM sv_tx;
SELECT md5(x) = :'toasted' AS same, pg_column_size(x) > 10000 AS large FROM sv_tx_history WHERE id = 5000;
DROP TABLE sv_tx;

--
-- pg_system_time() and pg_system_time_horizon()
--
CREATE TABLE sv_time (id int) WITH SYSTEM VERSIONING;
SELECT pg_system_time();
BEGIN;
SELECT pg_system_time();
SELECT pg_system_time_horizon() > now() AS ok;
INSERT INTO sv_time VALUES (1);
SELECT pg_system_time() AS t \gset
SELECT :'t' > now() AS late, pg_system_time_horizon() < :'t' AS horizon;
UPDATE sv_time SET id = 2;
SELECT pg_system_time() = :'t' AS stable, sys_start = :'t' AS used FROM sv_time;
SAVEPOINT s;
UPDATE sv_time SET id = 2;
ROLLBACK TO s;
SELECT pg_system_time() = :'t' AS stable;
COMMIT;
SELECT pg_system_time();
SELECT pg_system_time_horizon() >= :'t' AS ok;
-- it can't be asked for by a parallel worker, and it isn't constant
EXPLAIN (COSTS OFF) SELECT * FROM sv_time WHERE sys_start = pg_system_time();
DROP TABLE sv_time;

--
-- INSERT ... ON CONFLICT, MERGE
--
CREATE TABLE sv_m (id int PRIMARY KEY, x text) WITH SYSTEM VERSIONING;
INSERT INTO sv_m VALUES (1, 'a'), (2, 'b'), (3, 'c');
INSERT INTO sv_m VALUES (1, 'a2'), (4, 'd') ON CONFLICT (id) DO UPDATE SET x = excluded.x;
INSERT INTO sv_m VALUES (1, 'a3') ON CONFLICT DO NOTHING;
SELECT id, x FROM sv_m_history ORDER BY id, sys_start;
MERGE INTO sv_m USING (VALUES (1, 'm1'), (2, NULL), (7, 'm7')) v (id, x) ON sv_m.id = v.id
  WHEN MATCHED AND v.x IS NULL THEN DELETE
  WHEN MATCHED THEN UPDATE SET x = v.x
  WHEN NOT MATCHED THEN INSERT VALUES (v.id, v.x);
SELECT id, x FROM sv_m ORDER BY id;
SELECT id, x, sys_start < sys_end AS ok FROM sv_m_history ORDER BY id, sys_start;
DROP TABLE sv_m;

--
-- Triggers can't change the times, and don't fire for the history
--
CREATE TABLE sv_trig (id int PRIMARY KEY, x text, up text GENERATED ALWAYS AS (upper(x)) STORED,
  v text GENERATED ALWAYS AS (lower(x)) VIRTUAL) WITH SYSTEM VERSIONING;
CREATE FUNCTION sv_trig_fn() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  RAISE NOTICE '% % %: old % %, new % %', TG_WHEN, TG_LEVEL, TG_OP, OLD.x, OLD.sys_start IS NULL, NEW.x, NEW.sys_start IS NULL;
  IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
  IF TG_WHEN = 'BEFORE' THEN
    NEW.x := NEW.x || '!';
    NEW.sys_start := '2000-01-01';
    NEW.sys_end := '2000-01-01';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER t1 BEFORE INSERT OR UPDATE OR DELETE ON sv_trig FOR EACH ROW EXECUTE FUNCTION sv_trig_fn();
CREATE TRIGGER t2 AFTER INSERT OR UPDATE OR DELETE ON sv_trig FOR EACH ROW EXECUTE FUNCTION sv_trig_fn();
INSERT INTO sv_trig VALUES (1, 'a');
UPDATE sv_trig SET x = 'b';
SELECT *, sys_start > '2020-01-01' AS ok, sys_end FROM sv_trig;
DELETE FROM sv_trig;
SELECT id, x, up, v, sys_start < sys_end AS ok FROM sv_trig_history ORDER BY sys_start;
CREATE TRIGGER t1 BEFORE INSERT ON sv_trig_history FOR EACH ROW EXECUTE FUNCTION sv_trig_fn();
-- an AFTER trigger sees the history of the statement
CREATE FUNCTION sv_trig_fn2() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  RAISE NOTICE 'history: %', (SELECT count(*) FROM sv_trig_history);
  RETURN NULL;
END $$;
DROP TRIGGER t1 ON sv_trig;
DROP TRIGGER t2 ON sv_trig;
CREATE TRIGGER t3 AFTER DELETE ON sv_trig FOR EACH STATEMENT EXECUTE FUNCTION sv_trig_fn2();
INSERT INTO sv_trig VALUES (1, 'a'), (2, 'b');
DELETE FROM sv_trig;
DROP TABLE sv_trig;
DROP FUNCTION sv_trig_fn, sv_trig_fn2;
-- a BEFORE trigger sees the history of the rows before, and can delete it
CREATE TABLE sv_trig (id int, x text) WITH SYSTEM VERSIONING;
CREATE FUNCTION sv_trig_fn() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE old_ids int[]; deleted int := 0;
BEGIN
  SELECT array_agg(id ORDER BY id, sys_start) INTO old_ids FROM sv_trig_history;
  IF OLD.id = 3 THEN
    DELETE HISTORY FROM sv_trig WHERE id = 1;
    GET DIAGNOSTICS deleted = ROW_COUNT;
  END IF;
  RAISE NOTICE '% %: history of %, % deleted', TG_OP, OLD.id, old_ids, deleted;
  RETURN CASE TG_OP WHEN 'DELETE' THEN OLD ELSE NEW END;
END $$;
CREATE TRIGGER t1 BEFORE UPDATE OR DELETE ON sv_trig FOR EACH ROW EXECUTE FUNCTION sv_trig_fn();
INSERT INTO sv_trig VALUES (1, 'a'), (2, 'a'), (3, 'a');
UPDATE sv_trig SET x = 'b';
SELECT id, x FROM sv_trig_history ORDER BY id, sys_start;
MERGE INTO sv_trig USING (VALUES (1), (2), (3)) v(i) ON id = i WHEN MATCHED THEN UPDATE SET x = 'c';
SELECT id, x FROM sv_trig_history ORDER BY id, sys_start;
DELETE FROM sv_trig;
SELECT id, x FROM sv_trig_history ORDER BY id, sys_start;
DROP TABLE sv_trig;
DROP FUNCTION sv_trig_fn;
-- so do volatile functions in RETURNING
CREATE TABLE sv_ret (id int, x text) WITH SYSTEM VERSIONING;
CREATE FUNCTION sv_ret_fn() RETURNS bigint LANGUAGE sql VOLATILE AS 'SELECT count(*) FROM sv_ret_history';
INSERT INTO sv_ret VALUES (1, 'a'), (2, 'a'), (3, 'a');
UPDATE sv_ret SET x = 'b' RETURNING id, sv_ret_fn();
DELETE FROM sv_ret RETURNING id, sv_ret_fn();
DROP FUNCTION sv_ret_fn;
DROP TABLE sv_ret;

--
-- Bitemporal tables
--
CREATE TABLE sv_bi (id int4range, x text, a date, b date, PERIOD FOR p (a, b),
  PRIMARY KEY (id, p WITHOUT OVERLAPS)) WITH SYSTEM VERSIONING;
\d+ sv_bi_history
INSERT INTO sv_bi VALUES ('[1,2)', 'one', '2020-01-01', '2021-01-01');
UPDATE sv_bi FOR PORTION OF p FROM '2020-03-01' TO '2020-06-01' SET x = 'two';
SELECT id, x, a, b, sys_start = max(sys_start) OVER () AS ok FROM sv_bi ORDER BY a;
SELECT id, x, a, b, p, sys_start < sys_end AS ok FROM sv_bi_history ORDER BY a;
DELETE FROM sv_bi FOR PORTION OF p FROM '2020-04-01' TO '2020-05-01';
SELECT id, x, a, b FROM sv_bi ORDER BY a;
SELECT id, x, a, b, sys_start < sys_end AS ok FROM sv_bi_history ORDER BY sys_start, a;
-- in one transaction, there is only one old version
BEGIN;
UPDATE sv_bi FOR PORTION OF p FROM '2020-01-10' TO '2020-01-20' SET x = 'three';
UPDATE sv_bi FOR PORTION OF p FROM '2020-01-12' TO '2020-01-14' SET x = 'four';
DELETE FROM sv_bi FOR PORTION OF p FROM '2020-01-13' TO '2020-01-18';
COMMIT;
SELECT id, x, a, b, sys_start = max(sys_start) OVER () AS newest FROM sv_bi ORDER BY a;
SELECT id, x, a, b, sys_start < sys_end AS ok FROM sv_bi_history ORDER BY sys_start, a, sys_end;
DROP TABLE sv_bi;

--
-- Foreign keys
--
CREATE TABLE sv_pk (id int PRIMARY KEY, x text) WITH SYSTEM VERSIONING;
CREATE TABLE sv_fk (id int PRIMARY KEY, pid int REFERENCES sv_pk ON DELETE CASCADE ON UPDATE CASCADE) WITH SYSTEM VERSIONING;
INSERT INTO sv_pk VALUES (1), (2);
INSERT INTO sv_fk VALUES (10, 1), (20, 2);
INSERT INTO sv_fk VALUES (30, 3);
BEGIN;
INSERT INTO sv_pk VALUES (3);
INSERT INTO sv_fk VALUES (30, 3);
COMMIT;
DELETE FROM sv_pk WHERE id = 1;
UPDATE sv_pk SET id = 5 WHERE id = 2;
SELECT id, pid FROM sv_fk ORDER BY id;
SELECT f.id, pid, f.sys_end = p.sys_end AS same FROM sv_fk_history f JOIN sv_pk_history p ON pid = p.id ORDER BY 1;
DROP TABLE sv_fk, sv_pk;

--
-- The history can't be changed directly
--
INSERT INTO sv_short_history VALUES (1);
UPDATE sv_short_history SET x = '';
DELETE FROM sv_short_history;
MERGE INTO sv_short_history USING (VALUES (1)) v(i) ON true WHEN MATCHED THEN DELETE;
COPY sv_short_history FROM stdin;
\.
TRUNCATE sv_short_history;
TRUNCATE sv_short CASCADE;
DROP TABLE sv_short_history;
DROP TABLE sv_short_history CASCADE;
DROP INDEX sv_short_history_id_sys_end_idx;
CREATE VIEW sv_view AS SELECT * FROM sv_short_history;
DELETE FROM sv_view;
DROP VIEW sv_view;
ALTER TABLE sv_short_history ADD COLUMN y int;
ALTER TABLE sv_short_history DROP COLUMN x;
ALTER TABLE sv_short_history ADD CHECK (id > 0);
ALTER TABLE sv_short_history SET SYSTEM VERSIONING;
ALTER TABLE sv_short_history DROP SYSTEM VERSIONING;
ALTER TABLE sv_short_history INHERIT sv_short;
CREATE UNIQUE INDEX ON sv_short_history (id);
-- but it can be read, indexed, analyzed and vacuumed
CREATE INDEX sv_hist_idx ON sv_short_history (x);
VACUUM ANALYZE sv_short_history;
CLUSTER sv_short_history USING sv_hist_idx;
REINDEX TABLE sv_short_history;
DROP INDEX sv_hist_idx;
SELECT count(*) FROM sv_short_history;

--
-- ALTER TABLE
--
-- structural changes aren't supported yet
ALTER TABLE sv_short DROP PERIOD FOR SYSTEM_TIME;
ALTER TABLE sv_short ALTER COLUMN sys_start DROP NOT NULL;
ALTER TABLE sv_short DROP CONSTRAINT sv_short_sys_start_not_null;
ALTER TABLE sv_short ALTER COLUMN sys_start SET DEFAULT now();
ALTER TABLE sv_short ALTER COLUMN sys_end DROP EXPRESSION;
ALTER TABLE sv_short ATTACH PARTITION sv_full DEFAULT;
-- other changes are
ALTER TABLE sv_short SET (fillfactor = 80);
ALTER TABLE sv_short ALTER COLUMN x SET DEFAULT 'def';
ALTER TABLE sv_short RENAME TO sv_short2;
ALTER TABLE sv_short2 RENAME TO sv_short;
CREATE INDEX ON sv_short (x);
-- the owner of the history follows
CREATE ROLE regress_sv_owner;
CREATE TABLE sv_owner (id int) WITH SYSTEM VERSIONING;
ALTER TABLE sv_owner_history OWNER TO regress_sv_owner;
ALTER TABLE sv_owner OWNER TO regress_sv_owner;
SELECT relname, relowner::regrole FROM pg_class WHERE relname ~ '^sv_owner' AND relkind = 'r' ORDER BY 1;
DROP TABLE sv_owner;
DROP ROLE regress_sv_owner;

-- time conflicts
ALTER TABLE sv_short SET SYSTEM VERSIONING (TIME CONFLICT ADJUST);
SELECT svconflict FROM pg_system_versioning WHERE svrelid = 'sv_short'::regclass;
ALTER TABLE sv_short SET SYSTEM VERSIONING (TIME CONFLICT ERROR);
SELECT svconflict FROM pg_system_versioning WHERE svrelid = 'sv_short'::regclass;
ALTER TABLE sv_short SET SYSTEM VERSIONING (HISTORY TABLE foo);
ALTER TABLE sv_short SET SYSTEM VERSIONING;

-- existing tables
CREATE TABLE sv_alter (id int PRIMARY KEY, x text);
INSERT INTO sv_alter VALUES (1, 'a'), (2, 'b');
ALTER TABLE sv_alter ADD COLUMN s timestamptz GENERATED ALWAYS AS ROW START;
ALTER TABLE sv_alter ADD PERIOD FOR SYSTEM_TIME (x, x);
ALTER TABLE sv_alter SET SYSTEM VERSIONING (HISTORY TABLE sv_alter_h);
\d+ sv_alter
SELECT count(DISTINCT sys_start), min(sys_start) = min(svsince) AS ok
  FROM sv_alter, pg_system_versioning WHERE svrelid = 'sv_alter'::regclass;
UPDATE sv_alter SET x = 'c' WHERE id = 1;
SELECT id, x, sys_start < sys_end AS ok FROM sv_alter_h;
-- without versioning, changes aren't recorded
ALTER TABLE sv_alter DROP SYSTEM VERSIONING;
UPDATE sv_alter SET x = 'd' WHERE id = 1;
SELECT id, x FROM sv_alter_h;
\d sv_alter
-- the history is a normal table now
DELETE FROM sv_alter_h;
ALTER TABLE sv_alter SET SYSTEM VERSIONING (HISTORY TABLE sv_alter_h);
ALTER TABLE sv_alter DROP SYSTEM VERSIONING KEEP HISTORY;
DROP TABLE sv_alter_h;
ALTER TABLE sv_alter SET SYSTEM VERSIONING;
ALTER TABLE sv_alter DROP SYSTEM VERSIONING DROP HISTORY;
SELECT to_regclass('sv_alter_history');
ALTER TABLE sv_alter DROP SYSTEM VERSIONING;
ALTER TABLE sv_alter DROP COLUMN sys_end;
ALTER TABLE sv_alter DROP PERIOD FOR SYSTEM_TIME;
\d+ sv_alter
-- set up and used in the same transaction
BEGIN;
ALTER TABLE sv_alter SET SYSTEM VERSIONING;
UPDATE sv_alter SET x = 'e' WHERE id = 1;
DELETE FROM sv_alter WHERE id = 2;
INSERT INTO sv_alter VALUES (3, 'f');
COMMIT;
SELECT id, x FROM sv_alter ORDER BY id;
SELECT count(*) FROM sv_alter_history;
DROP TABLE sv_alter;

-- versioning set up in a transaction that has a system time already
CREATE TABLE sv_late (id int, s timestamptz GENERATED ALWAYS AS ROW START,
  e timestamptz GENERATED ALWAYS AS ROW END, PERIOD FOR SYSTEM_TIME (s, e));
INSERT INTO sv_late VALUES (1);
BEGIN;
INSERT INTO sv_short VALUES (100, 'x');
ALTER TABLE sv_late SET SYSTEM VERSIONING;
UPDATE sv_late SET id = 2;
SELECT id, s <= svsince AS ok FROM sv_late, pg_system_versioning WHERE svrelid = 'sv_late'::regclass;
COMMIT;
UPDATE sv_late SET id = 3;
SELECT id, s < e AS ok FROM sv_late_history ORDER BY id;
DROP TABLE sv_late;

-- a primary key added later
CREATE TABLE sv_nopk (id int NOT NULL, x int) WITH SYSTEM VERSIONING;
INSERT INTO sv_nopk VALUES (1, 1), (1, 1), (2, 2);
UPDATE sv_nopk SET x = 2 WHERE id = 1;
DELETE FROM sv_nopk WHERE ctid = (SELECT min(ctid) FROM sv_nopk WHERE id = 1);
\d sv_nopk_history
-- unique indexes come with an index of the history table
CREATE VIEW sv_indexes AS
  SELECT c.oid::regclass AS history,
    replace(pg_get_indexdef(indexrelid), 'public.', '') COLLATE "C" AS indexdef,
    (SELECT string_agg(pg_describe_object(refclassid, refobjid, 0), ', ')
     FROM pg_depend WHERE classid = 'pg_class'::regclass
       AND objid = indexrelid AND deptype = 'i') AS belongs_to
  FROM pg_class c JOIN pg_index ON indrelid = c.oid
  WHERE relversioning = 'h' ORDER BY 1, 2, 3;
ALTER TABLE sv_nopk ADD PRIMARY KEY (id);
CREATE UNIQUE INDEX sv_nopk_idx ON sv_nopk (id) INCLUDE (x);
CREATE UNIQUE INDEX sv_nopk_idx2 ON sv_nopk (x DESC, id) NULLS NOT DISTINCT;
UPDATE sv_nopk SET x = id;
CREATE UNIQUE INDEX CONCURRENTLY sv_nopk_idx3 ON sv_nopk (x);
CREATE UNIQUE INDEX sv_nopk_idx4 ON sv_nopk (abs(x));
CREATE UNIQUE INDEX sv_nopk_idx5 ON sv_nopk (x) WHERE id > 0;
CREATE INDEX sv_nopk_idx6 ON sv_nopk (x);
SELECT * FROM sv_indexes WHERE history = 'sv_nopk_history'::regclass;
DROP INDEX sv_nopk_history_id_sys_end_idx;
DROP INDEX CONCURRENTLY sv_nopk_idx3;
DROP INDEX CONCURRENTLY sv_nopk_idx4;
REINDEX TABLE CONCURRENTLY sv_nopk;
REINDEX TABLE CONCURRENTLY sv_nopk_history;
INSERT INTO sv_nopk VALUES (3, 3);
UPDATE sv_nopk SET id = 4, x = 4 WHERE id = 3;
SELECT id, x FROM sv_nopk ORDER BY id;
SELECT id, x FROM sv_nopk_history WHERE id = 3;
SELECT * FROM sv_indexes WHERE history = 'sv_nopk_history'::regclass;
ALTER TABLE sv_nopk DROP CONSTRAINT sv_nopk_pkey;
DROP INDEX sv_nopk_idx, sv_nopk_idx3;
SELECT * FROM sv_indexes WHERE history = 'sv_nopk_history'::regclass;
CREATE UNIQUE INDEX sv_nopk_idx ON sv_nopk (id);
ALTER TABLE sv_nopk REPLICA IDENTITY USING INDEX sv_nopk_idx;
ALTER TABLE sv_nopk ADD PRIMARY KEY USING INDEX sv_nopk_idx;
INSERT INTO sv_nopk VALUES (3, 3);
SELECT * FROM sv_indexes WHERE history = 'sv_nopk_history'::regclass;
DROP TABLE sv_nopk;
-- the index uses the same operator class and collation
CREATE TABLE sv_opc (a text, b text COLLATE "C") WITH SYSTEM VERSIONING;
CREATE UNIQUE INDEX ON sv_opc (a text_pattern_ops, b COLLATE "POSIX");
SELECT * FROM sv_indexes WHERE history = 'sv_opc_history'::regclass;
INSERT INTO sv_opc VALUES ('a', 'b');
UPDATE sv_opc SET a = 'c';
ALTER TABLE sv_opc DROP SYSTEM VERSIONING KEEP HISTORY;
DROP INDEX sv_opc_a_b_idx;
\d sv_opc_history
DROP TABLE sv_opc, sv_opc_history;
-- so do foreign keys, if both tables have system versioning
CREATE TABLE sv_parent (id int, id2 text, PRIMARY KEY (id, id2));
CREATE TABLE sv_child (p2 text, p int, q int,
  FOREIGN KEY (p, p2) REFERENCES sv_parent) WITH SYSTEM VERSIONING;
SELECT * FROM sv_indexes WHERE history = 'sv_child_history'::regclass;
ALTER TABLE sv_parent SET SYSTEM VERSIONING;
ALTER TABLE sv_child ADD FOREIGN KEY (q, p2) REFERENCES sv_parent;
SELECT * FROM sv_indexes WHERE history = 'sv_child_history'::regclass;
ALTER TABLE sv_parent DROP SYSTEM VERSIONING DROP HISTORY;
ALTER TABLE sv_parent SET SYSTEM VERSIONING;
ALTER TABLE sv_child DROP CONSTRAINT sv_child_q_p2_fkey;
SELECT * FROM sv_indexes WHERE history = 'sv_child_history'::regclass;
ALTER TABLE sv_child DROP SYSTEM VERSIONING DROP HISTORY;
ALTER TABLE sv_child SET SYSTEM VERSIONING;
SELECT * FROM sv_indexes WHERE history = 'sv_child_history'::regclass;
INSERT INTO sv_parent VALUES (1, 'a'), (2, 'b');
INSERT INTO sv_child VALUES ('a', 1, 1);
UPDATE sv_child SET p2 = 'b', p = 2;
DELETE FROM sv_parent WHERE id = 1;
DELETE FROM sv_parent WHERE id = 2;
DROP TABLE sv_parent CASCADE;
SELECT * FROM sv_indexes WHERE history = 'sv_child_history'::regclass;
DROP TABLE sv_child;
DROP VIEW sv_indexes;

--
-- LIKE
--
CREATE TABLE sv_like (LIKE sv_full INCLUDING ALL EXCLUDING VERSIONING);
\d sv_like
CREATE TABLE sv_like2 (LIKE sv_full);
\d sv_like2
CREATE TABLE sv_like3 (LIKE sv_full INCLUDING ALL);
\d sv_like3
\d sv_like3_history
SELECT count(*) FROM sv_like3_history;
CREATE TABLE sv_like4 (n int WITHOUT SYSTEM VERSIONING, LIKE sv_like3 INCLUDING VERSIONING, UNIQUE (n))
  WITH SYSTEM VERSIONING (HISTORY TABLE sv_like4_old);
\d sv_like4
CREATE TABLE sv_like5 (n int WITHOUT SYSTEM VERSIONING, x int) WITH SYSTEM VERSIONING (TIME CONFLICT ADJUST);
CREATE TABLE sv_like6 (LIKE sv_like5 INCLUDING VERSIONING);
\d sv_like6
CREATE TABLE sv_like7 (LIKE sv_like5 INCLUDING ALL EXCLUDING VERSIONING);
\d sv_like7
-- a history table is an ordinary source
CREATE TABLE sv_like8 (LIKE sv_like5_history INCLUDING ALL);
\d sv_like8
CREATE TABLE sv_like6 (LIKE sv_like5 INCLUDING ALL);
CREATE TABLE sv_like9 (LIKE sv_like5 INCLUDING VERSIONING, LIKE sv_like5 INCLUDING VERSIONING);
CREATE TEMP TABLE sv_like10 (LIKE sv_like5 INCLUDING VERSIONING) ON COMMIT DELETE ROWS;
DROP TABLE sv_like, sv_like2, sv_like3, sv_like4, sv_like5, sv_like6, sv_like7, sv_like8;

--
-- Functions that are called while the command is running see the old versions
-- of the rows it has changed so far
--
CREATE TABLE sv_nest (id int PRIMARY KEY, x text) WITH SYSTEM VERSIONING;
INSERT INTO sv_nest SELECT i, 'a' FROM generate_series(1, 4) i;
CREATE FUNCTION sv_nest_count() RETURNS bigint LANGUAGE sql VOLATILE AS
  $$ SELECT count(*) FROM sv_nest FOR SYSTEM_TIME ALL $$;
UPDATE sv_nest SET x = sv_nest_count();
SELECT id, x FROM sv_nest ORDER BY id;
UPDATE sv_nest SET x = 'b' WHERE sv_nest_count() % 2 = 0;
SELECT id, x FROM sv_nest ORDER BY id;
-- the history is written with the resources of the outer command
CREATE FUNCTION sv_nest_cursor() RETURNS int LANGUAGE plpgsql AS $$
DECLARE
  n int := 0;
  c CURSOR FOR SELECT * FROM sv_nest FOR SYSTEM_TIME ALL;
BEGIN
  FOR r IN c LOOP n := n + 1; END LOOP;
  RETURN n;
END $$;
UPDATE sv_nest SET x = sv_nest_cursor();
SELECT id, x FROM sv_nest ORDER BY id;
-- and it isn't rolled back with an inner block
CREATE FUNCTION sv_nest_block(fail boolean) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  UPDATE sv_nest SET x = x || '+' WHERE id = 4;
  IF fail THEN RAISE division_by_zero; END IF;
  RETURN 'done';
EXCEPTION WHEN division_by_zero THEN RETURN 'failed';
END $$;
SELECT sv_nest_count();
UPDATE sv_nest SET x = sv_nest_block(true) WHERE id < 4;
SELECT sv_nest_count();
UPDATE sv_nest SET x = sv_nest_block(false) WHERE id < 4;
SELECT sv_nest_count();
SELECT id, x FROM sv_nest ORDER BY id;
-- a command that fails takes along what it has collected
BEGIN;
SAVEPOINT s;
UPDATE sv_nest SET x = 1 / (id - 3);
ROLLBACK TO s;
UPDATE sv_nest SET x = 'c' WHERE id = 1;
COMMIT;
SELECT sv_nest_count();
-- erase a row that the command has just changed
CREATE FUNCTION sv_nest_erase(int) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  IF $1 = 2 THEN ERASE FROM sv_nest WHERE id = 1; END IF;
  RETURN 'd';
END $$;
UPDATE sv_nest SET x = sv_nest_erase(id) WHERE id < 3;
SELECT count(*) FROM sv_nest FOR SYSTEM_TIME ALL WHERE id = 1;
SELECT * FROM pg_check_versioning('sv_nest');
DROP FUNCTION sv_nest_count, sv_nest_cursor, sv_nest_block, sv_nest_erase;
DROP TABLE sv_nest;

--
-- A unique index that isn't valid doesn't say anything about the history
--
CREATE TABLE sv_inv (id int PRIMARY KEY, x int, y int) WITH SYSTEM VERSIONING;
INSERT INTO sv_inv VALUES (1, 1, 1), (2, 1, 2);
DELETE FROM sv_inv WHERE id = 1;
INSERT INTO sv_inv VALUES (3, 1, 3);
CREATE UNIQUE INDEX CONCURRENTLY sv_inv_x ON sv_inv (x);	-- error
SELECT svvalid FROM pg_system_versioning WHERE svrelid = 'sv_inv'::regclass;
SELECT * FROM pg_check_versioning('sv_inv');
UPDATE sv_inv SET x = 2 WHERE id = 3;
ALTER TABLE sv_inv ALTER y TYPE bigint;
SELECT indisvalid, svvalid FROM pg_index, pg_system_versioning
  WHERE indexrelid = 'sv_inv_x'::regclass AND svrelid = 'sv_inv'::regclass;
SELECT problem FROM pg_check_versioning('sv_inv');
DROP TABLE sv_inv;
-- each way to make it valid leads to a check
CREATE TABLE sv_inv (id int PRIMARY KEY, x int) WITH SYSTEM VERSIONING;
INSERT INTO sv_inv VALUES (1, 1), (2, 1);
CREATE UNIQUE INDEX CONCURRENTLY sv_inv_x ON sv_inv (x);	-- error
DELETE FROM sv_inv WHERE id = 1;
REINDEX INDEX sv_inv_x;
SELECT svvalid FROM pg_system_versioning WHERE svrelid = 'sv_inv'::regclass;
DROP TABLE sv_inv;
CREATE TABLE sv_inv (id int PRIMARY KEY, x int) WITH SYSTEM VERSIONING;
INSERT INTO sv_inv VALUES (1, 1), (2, 1);
CREATE UNIQUE INDEX CONCURRENTLY sv_inv_x ON sv_inv (x);	-- error
DELETE FROM sv_inv WHERE id = 1;
REINDEX TABLE sv_inv;
SELECT svvalid FROM pg_system_versioning WHERE svrelid = 'sv_inv'::regclass;
DROP TABLE sv_inv;
CREATE TABLE sv_inv (id int PRIMARY KEY, x int) WITH SYSTEM VERSIONING;
INSERT INTO sv_inv VALUES (1, 1), (2, 1);
CREATE UNIQUE INDEX CONCURRENTLY sv_inv_x ON sv_inv (x);	-- error
DELETE FROM sv_inv WHERE id = 1;
REINDEX INDEX CONCURRENTLY sv_inv_x;
SELECT svvalid FROM pg_system_versioning WHERE svrelid = 'sv_inv'::regclass;
DROP TABLE sv_inv;
-- it's fine if the history fits
CREATE TABLE sv_inv (id int PRIMARY KEY, x int) WITH SYSTEM VERSIONING;
INSERT INTO sv_inv VALUES (1, 1), (2, 2);
UPDATE sv_inv SET x = x + 1;
CREATE UNIQUE INDEX CONCURRENTLY sv_inv_x ON sv_inv (x);
SELECT svvalid FROM pg_system_versioning WHERE svrelid = 'sv_inv'::regclass;
DELETE FROM sv_inv WHERE id = 1;
REINDEX INDEX CONCURRENTLY sv_inv_x;
REINDEX TABLE sv_inv;
SELECT svvalid FROM pg_system_versioning WHERE svrelid = 'sv_inv'::regclass;
DROP TABLE sv_inv;
-- the index of a partitioned table becomes valid with the last partition
CREATE TABLE sv_inv (id int, x int) PARTITION BY RANGE (id) WITH SYSTEM VERSIONING;
CREATE TABLE sv_inv1 PARTITION OF sv_inv FOR VALUES FROM (1) TO (10);
INSERT INTO sv_inv VALUES (1, 1);
CREATE UNIQUE INDEX sv_inv_id ON ONLY sv_inv (id);
INSERT INTO sv_inv VALUES (1, 2);
DELETE FROM sv_inv WHERE x = 1;
SELECT svvalid FROM pg_system_versioning WHERE svrelid = 'sv_inv'::regclass;
SELECT * FROM pg_check_versioning('sv_inv');
CREATE UNIQUE INDEX sv_inv1_id ON sv_inv1 (id);
SELECT problem FROM pg_check_versioning('sv_inv');
ALTER INDEX sv_inv_id ATTACH PARTITION sv_inv1_id;
SELECT indisvalid, svvalid FROM pg_index, pg_system_versioning
  WHERE indexrelid = 'sv_inv_id'::regclass AND svrelid = 'sv_inv'::regclass;
SELECT problem FROM pg_check_versioning('sv_inv');
DROP TABLE sv_inv;

--
-- A cursor that was opened before a row was changed sees the old version, even
-- if it is still waiting to be written to the history
--
CREATE TABLE sv_cur (id int PRIMARY KEY, x int) WITH SYSTEM VERSIONING;
INSERT INTO sv_cur VALUES (1, 10), (2, 20);
CREATE FUNCTION sv_cur_read(int, timestamptz) RETURNS int LANGUAGE plpgsql AS $$
DECLARE
  c refcursor := 'sv_cur_c';
  r record;
BEGIN
  IF $1 = 1 THEN
    OPEN c FOR SELECT id, x FROM sv_cur FOR SYSTEM_TIME AS OF $2 WHERE id = 1;
  ELSE
    FETCH c INTO r;
    CLOSE c;
    RAISE NOTICE 'old version: %', r;
  END IF;
  RETURN 100;
END $$;
DO $$
DECLARE t timestamptz := clock_timestamp();
BEGIN
  PERFORM pg_sleep(0.01);
  UPDATE sv_cur SET x = sv_cur_read(id, t);
END $$;
DROP TABLE sv_cur;
DROP FUNCTION sv_cur_read;

--
-- Dependent objects go away with the table
--
DROP TABLE sv_short, sv_full, sv_opts;
SELECT count(*) FROM pg_system_versioning
  WHERE svrelid::regclass::text ~ '^sv_' OR svrelid NOT IN (SELECT oid FROM pg_class);
SELECT relname FROM pg_class WHERE relname ~ '^sv_';
