--
-- WITHOUT OVERLAPS keys on periods, which use B-tree indexes
--
SET datestyle TO ISO, YMD;

-- No extension is needed for scalar columns.
CREATE TABLE pk1 (id int, f date NOT NULL, t date NOT NULL, x int,
  PERIOD FOR p (f, t), PRIMARY KEY (id, p WITHOUT OVERLAPS));
\d pk1
SELECT pg_get_indexdef('pk1_pkey'::regclass);
SELECT conname, conexclop::regoper[] FROM pg_constraint
  WHERE conrelid = 'pk1'::regclass AND contype = 'p';
-- Range columns without a period use GiST, which lacks the operator class.
CREATE TABLE pk2 (id int, p daterange, PRIMARY KEY (id, p WITHOUT OVERLAPS));  -- fail
CREATE TABLE pk2 (id int4range, p daterange, PRIMARY KEY (id, p WITHOUT OVERLAPS));
SELECT pg_get_indexdef('pk2_pkey'::regclass);
DROP TABLE pk2;
-- The same goes for a type that can't be sorted.
CREATE TABLE pk2 (id xid, f date NOT NULL, t date NOT NULL,
  PERIOD FOR p (f, t), PRIMARY KEY (id, p WITHOUT OVERLAPS));  -- fail

-- All ways to overlap
INSERT INTO pk1 SELECT 1, date '2020-01-01' + 10 * i, date '2020-01-06' + 10 * i, i
  FROM generate_series(0, 9) i;
INSERT INTO pk1 VALUES (2, '-infinity', 'infinity', 0);
INSERT INTO pk1 VALUES (1, '2020-01-06', '2020-01-11', 10);
INSERT INTO pk1 VALUES (1, '2020-01-15', '2020-01-17', 0);  -- fail
INSERT INTO pk1 VALUES (1, '2020-01-20', '2020-01-22', 0);  -- fail
INSERT INTO pk1 VALUES (1, '2020-01-22', '2020-01-24', 0);  -- fail
INSERT INTO pk1 VALUES (1, '2020-01-20', '2020-01-28', 0);  -- fail
INSERT INTO pk1 VALUES (1, '2020-01-21', '2020-01-26', 0);  -- fail
INSERT INTO pk1 VALUES (1, '-infinity', '2020-01-02', 0);  -- fail
INSERT INTO pk1 VALUES (1, '2020-04-04', 'infinity', 0);  -- fail
INSERT INTO pk1 VALUES (1, '-infinity', 'infinity', 0);  -- fail
INSERT INTO pk1 VALUES (2, '2020-01-01', '2020-01-02', 0);  -- fail
INSERT INTO pk1 VALUES (1, '-infinity', '2020-01-01', 11), (1, '2020-04-05', 'infinity', 12);
SELECT count(*) FROM pk1;

-- Moving rows, with rows that violate the key in between
BEGIN;
UPDATE pk1 SET f = f + 5, t = t + 5 WHERE id = 1 AND x < 11;  -- fail
ROLLBACK;
BEGIN;
DELETE FROM pk1 WHERE id = 1 AND x IN (10, 12);
UPDATE pk1 SET f = f + 5, t = t + 5 WHERE id = 1 AND x < 11;
UPDATE pk1 SET f = f - 5, t = t - 5 WHERE id = 1 AND x < 11;
UPDATE pk1 SET f = f + 5, t = t + 5 WHERE id = 1 AND x = 1;
SAVEPOINT s;
UPDATE pk1 SET f = f + 1, t = t + 1 WHERE id = 1 AND x = 1;  -- fail
ROLLBACK TO s;
UPDATE pk1 SET f = date '2020-05-01' - (f - date '2020-01-01'),
  t = date '2020-05-06' - (f - date '2020-01-01') WHERE id = 1 AND x BETWEEN 1 AND 10;
SELECT x, f, t FROM pk1 WHERE id = 1 ORDER BY f;
ROLLBACK;

-- Queries
ANALYZE pk1;
SET enable_seqscan = off;
SET enable_bitmapscan = off;
SET enable_indexonlyscan = off;
EXPLAIN (COSTS OFF) SELECT x FROM pk1 WHERE id = 1 AND p @> date '2020-01-23';
SELECT x FROM pk1 WHERE id = 1 AND p @> date '2020-01-23';
SELECT x FROM pk1 WHERE id = 1 AND p @> date '2020-01-26';
SELECT x FROM pk1 WHERE id = 1 AND p @> date '-infinity';
SELECT x FROM pk1 WHERE id = 1 AND p @> date 'infinity';
SELECT x FROM pk1 WHERE id = 1 AND date '2020-01-21' <@ p;
SELECT x FROM pk1 WHERE id = 1 AND p @> NULL::date;
SELECT x FROM pk1 WHERE id = 1 AND p && '[2020-01-15,2020-01-31]' ORDER BY f;
SELECT x FROM pk1 WHERE id = 1 AND '(2020-01-20,2020-01-31)' && p ORDER BY f;
SELECT x FROM pk1 WHERE id = 1 AND p @> '[2020-01-22,2020-01-24)' ORDER BY f;
SELECT x FROM pk1 WHERE id = 1 AND p <@ '[2020-01-15,2020-01-31]' ORDER BY f;
SELECT x FROM pk1 WHERE id = 1 AND p && '(,2020-01-12)' ORDER BY f;
SELECT x FROM pk1 WHERE id = 1 AND p && '[2020-03-25,)' ORDER BY f;
SELECT count(*) FROM pk1 WHERE id = 1 AND p && '(,)';
SELECT count(*) FROM pk1 WHERE id = 1 AND p && 'empty';
SELECT count(*) FROM pk1 WHERE id = 1 AND p @> 'empty';
-- with parameters, also from a join
SET plan_cache_mode = force_generic_plan;
PREPARE q1 (int, date) AS SELECT x FROM pk1 WHERE id = $1 AND p @> $2;
EXPLAIN (COSTS OFF) EXECUTE q1 (1, '2020-01-23');
EXECUTE q1 (1, '2020-01-23');
EXECUTE q1 (2, '2020-01-23');
EXECUTE q1 (1, NULL);
EXECUTE q1 (NULL, '2020-01-23');
RESET plan_cache_mode;
SET enable_hashjoin = off;
SET enable_mergejoin = off;
SET enable_material = off;
EXPLAIN (COSTS OFF)
SELECT d, x FROM (VALUES (date '2020-01-02'), ('2020-02-03'), ('2020-02-07')) v (d)
  LEFT JOIN pk1 ON id = 1 AND p @> d;
SELECT d, x FROM (VALUES (date '2020-01-02'), ('2020-02-03'), ('2020-02-07')) v (d)
  LEFT JOIN pk1 ON id = 1 AND p @> d;
RESET enable_hashjoin;
RESET enable_mergejoin;
RESET enable_material;
-- can't be used without conditions for the other columns
EXPLAIN (COSTS OFF) SELECT x FROM pk1 WHERE id > 1 AND p @> date '2020-01-23';
EXPLAIN (COSTS OFF) SELECT x FROM pk1 WHERE id IN (1, 2) AND p @> date '2020-01-23';
SELECT x FROM pk1 WHERE id IN (1, 2) AND p @> date '2020-01-23' ORDER BY x;
-- scrolling
BEGIN;
DECLARE c SCROLL CURSOR FOR
  SELECT x FROM pk1 WHERE id = 1 AND p && '[2020-01-15,2020-01-31]';
FETCH ALL FROM c;
FETCH BACKWARD ALL FROM c;
FETCH ALL FROM c;
COMMIT;

-- While a command is running, triggers can see rows that violate the key.
CREATE FUNCTION pk1_trigger() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  RAISE NOTICE 'before %: %', OLD.x,
    (SELECT x FROM pk1 WHERE id = 3 AND p @> date '2020-01-20');
  RETURN NEW;
END $$;
CREATE TRIGGER pk1_trigger BEFORE UPDATE ON pk1
  FOR EACH ROW EXECUTE FUNCTION pk1_trigger();
INSERT INTO pk1 VALUES (3, '2020-01-01', '2020-01-02', 101), (3, '2020-01-10', '2020-01-12', 102);
EXPLAIN (COSTS OFF) SELECT x FROM pk1 WHERE id = 3 AND p @> date '2020-01-20';
UPDATE pk1 SET f = CASE x WHEN 101 THEN date '2020-01-05' ELSE '2020-02-10' END,
  t = CASE x WHEN 101 THEN date '2020-01-30' ELSE '2020-02-12' END WHERE id = 3;
SELECT x, f, t FROM pk1 WHERE id = 3 ORDER BY f;
-- parallel workers have to know that, too
CREATE OR REPLACE FUNCTION pk1_trigger() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE r int;
BEGIN
  -- SELECT INTO would never use a worker
  EXECUTE 'SELECT x FROM pk1 WHERE id = 3 AND p @> date ''2020-01-20''' INTO r;
  RAISE NOTICE 'before %: %', OLD.x, r;
  RETURN NEW;
END $$;
BEGIN;
DELETE FROM pk1 WHERE id = 3;
INSERT INTO pk1 VALUES (3, '2020-01-01', '2020-01-02', 101), (3, '2020-01-10', '2020-01-12', 102);
SET LOCAL debug_parallel_query = on;
UPDATE pk1 SET f = CASE x WHEN 101 THEN date '2020-01-05' ELSE '2020-02-10' END,
  t = CASE x WHEN 101 THEN date '2020-01-30' ELSE '2020-02-12' END WHERE id = 3;
COMMIT;
DROP TRIGGER pk1_trigger ON pk1;

-- Such keys can't prove that there's a single row, either.
EXPLAIN (COSTS OFF) SELECT a.id FROM pk1 a LEFT JOIN pk1 b ON a.id = b.id AND a.p = b.p;
RESET enable_seqscan;
RESET enable_bitmapscan;
RESET enable_indexonlyscan;

-- Deferred checks, where one violation hides behind a row that is fine
CREATE TABLE pk3 (id int, f date NOT NULL, t date NOT NULL, x int,
  PERIOD FOR p (f, t),
  CONSTRAINT pk3_key PRIMARY KEY (id, p WITHOUT OVERLAPS) DEFERRABLE INITIALLY DEFERRED);
INSERT INTO pk3 VALUES (1, '2020-01-10', '2020-01-12', 1);
BEGIN;
INSERT INTO pk3 VALUES (1, '2020-01-01', '2020-01-31', 2);
INSERT INTO pk3 VALUES (1, '2020-01-20', '2020-01-22', 3);
DELETE FROM pk3 WHERE x = 1;
COMMIT;  -- fail
BEGIN;
INSERT INTO pk3 VALUES (1, '2020-01-01', '2020-01-31', 2);
INSERT INTO pk3 VALUES (1, '2020-01-20', '2020-01-22', 3);
DELETE FROM pk3 WHERE x = 2;
COMMIT;
SELECT x, f, t FROM pk3 ORDER BY f;
BEGIN;
INSERT INTO pk3 VALUES (1, '2020-01-01', '2020-01-31', 4);
INSERT INTO pk3 VALUES (1, '2020-01-15', '2020-01-16', 5) ON OVERLAP REPLACE;
DELETE FROM pk3 WHERE x IN (1, 3);
COMMIT;
SELECT x, f, t FROM pk3 ORDER BY f;
TRUNCATE pk3;
-- A check that succeeds in a subtransaction doesn't count after a rollback.
BEGIN;
INSERT INTO pk3 VALUES (1, '2020-01-01', '2020-01-10', 1), (1, '2020-01-05', '2020-01-06', 2);
SAVEPOINT s;
DELETE FROM pk3 WHERE x = 1;
SET CONSTRAINTS ALL IMMEDIATE;
ROLLBACK TO s;
SET CONSTRAINTS ALL DEFERRED;
INSERT INTO pk3 VALUES (1, '2020-01-08', '2020-01-09', 3);
DELETE FROM pk3 WHERE x = 2;
COMMIT;  -- fail
-- The order of the checks doesn't matter.
BEGIN;
INSERT INTO pk3 SELECT 1, date '2020-01-01' + i, date '2020-01-02' + i, i
  FROM generate_series(1, 200) i;
UPDATE pk3 SET f = f + 1, t = t + 1;
UPDATE pk3 SET f = f - 1, t = t - 1;
SET CONSTRAINTS ALL IMMEDIATE;
UPDATE pk3 SET f = date '2021-01-01' - x, t = date '2021-01-02' - x;
COMMIT;
SELECT count(*), min(f), max(t) FROM pk3;
DROP TABLE pk3;

-- Nulls
CREATE TABLE pk4 (a int, f timestamptz NOT NULL, t timestamptz NOT NULL,
  PERIOD FOR p (f, t), UNIQUE NULLS NOT DISTINCT (a, p WITHOUT OVERLAPS));
INSERT INTO pk4 VALUES (NULL, '2020-01-01 UTC', '2020-01-03 UTC'), (1, '2020-01-01 UTC', '2020-01-03 UTC');
SET timezone TO 'UTC';
INSERT INTO pk4 VALUES (NULL, '2020-01-02 UTC', '2020-01-04 UTC');  -- fail
INSERT INTO pk4 VALUES (NULL, '2020-01-03 UTC', '2020-01-04 UTC');
RESET timezone;
DROP TABLE pk4;

-- Changes to the table, copies of it, and partitions
ALTER TABLE pk1 ALTER id TYPE bigint;
SELECT pg_get_indexdef('pk1_pkey'::regclass);
REINDEX TABLE pk1;
INSERT INTO pk1 VALUES (1, '2020-01-20', '2020-01-21', 0);
INSERT INTO pk1 VALUES (1, '2020-01-19', '2020-01-21', 0);  -- fail
CREATE TABLE pk5 (LIKE pk1 INCLUDING ALL);
SELECT pg_get_indexdef(indexrelid) FROM pg_index WHERE indrelid = 'pk5'::regclass;
DROP TABLE pk5;
CREATE TABLE pk6 (id int, f date NOT NULL, t date NOT NULL,
  PERIOD FOR p (f, t), PRIMARY KEY (id, p WITHOUT OVERLAPS)) PARTITION BY LIST (id);
CREATE TABLE pk6_1 PARTITION OF pk6 FOR VALUES IN (1);
CREATE TABLE pk6_2 (id int NOT NULL, f date NOT NULL, t date NOT NULL,
  PERIOD FOR p (f, t));
INSERT INTO pk6_2 VALUES (2, '2020-01-01', '2020-01-10'), (2, '2020-01-09', '2020-01-12');
ALTER TABLE pk6 ATTACH PARTITION pk6_2 FOR VALUES IN (2);  -- fail
DELETE FROM pk6_2 WHERE f = '2020-01-09';
ALTER TABLE pk6 ATTACH PARTITION pk6_2 FOR VALUES IN (2);
SELECT pg_get_indexdef(indexrelid) FROM pg_index
  WHERE indrelid::regclass::text LIKE 'pk6%' ORDER BY indrelid::regclass::text COLLATE "C";
INSERT INTO pk6 VALUES (2, '2020-01-09', '2020-01-10');  -- fail

-- Foreign keys
CREATE TABLE fk1 (id int, pid int, f date NOT NULL, t date NOT NULL, PERIOD FOR p (f, t),
  FOREIGN KEY (pid, PERIOD p) REFERENCES pk6 (id, PERIOD p));
INSERT INTO pk6 VALUES (1, '2020-01-01', '2020-01-10'), (1, '2020-01-10', '2020-01-20'),
  (1, '2020-01-21', '2020-01-30');
INSERT INTO fk1 VALUES (1, 1, '2020-01-05', '2020-01-20');
INSERT INTO fk1 VALUES (2, 1, '2020-01-05', '2020-01-22');  -- fail
DELETE FROM pk6 FOR PORTION OF p FROM '2020-01-01' TO '2020-01-05' WHERE id = 1;
DELETE FROM pk6 FOR PORTION OF p FROM '2020-01-01' TO '2020-01-06' WHERE id = 1;  -- fail
-- An exclusion constraint with a B-tree index doesn't help.
CREATE TABLE pk7 (id int NOT NULL, p daterange NOT NULL,
  EXCLUDE USING btree (id WITH =, p WITH =));
CREATE TABLE fk2 (pid int, p daterange,
  FOREIGN KEY (pid, PERIOD p) REFERENCES pk7 (id, PERIOD p));  -- fail
DROP TABLE pk7, fk1, pk6;

-- Snapshots that show rows that overlap, although that isn't possible anymore.
-- A function in the query of a cursor looks at the table only later.
CREATE TABLE pk8 (id int NOT NULL, f date NOT NULL, t date NOT NULL, x int, PERIOD FOR p (f, t));
CREATE FUNCTION pk8_find(day date) RETURNS SETOF int LANGUAGE plpgsql STABLE AS
  $$ BEGIN RETURN QUERY SELECT x FROM pk8 WHERE id = 1 AND p @> day; END $$;
SET enable_seqscan = off;
SET enable_bitmapscan = off;
INSERT INTO pk8 VALUES (1, '2020-01-01', '2020-01-10', 1), (1, '2020-01-05', '2020-01-07', 2);
BEGIN;
DECLARE c CURSOR FOR SELECT * FROM pk8_find('2020-01-08');
DELETE FROM pk8 WHERE x = 1;
ALTER TABLE pk8 ADD PRIMARY KEY (id, p WITHOUT OVERLAPS);
DECLARE c2 CURSOR FOR SELECT * FROM pk8_find('2020-01-06');
FETCH ALL FROM c;
FETCH ALL FROM c2;
COMMIT;
TRUNCATE pk8;
INSERT INTO pk8 VALUES (1, '2020-01-01', '2020-01-03', 1), (1, '2020-01-10', '2020-01-12', 2);
CREATE FUNCTION pk8_trigger() RETURNS trigger LANGUAGE plpgsql AS $$
  DECLARE c refcursor := 'c';
  BEGIN
    IF NEW.x = 1 THEN
      OPEN c FOR SELECT * FROM pk8_find('2020-01-20');
      UPDATE pk8 SET f = '2020-02-01', t = '2020-02-03' WHERE x = 2;
    END IF;
    RETURN NULL;
  END $$;
CREATE TRIGGER "A" AFTER UPDATE ON pk8 FOR EACH ROW EXECUTE FUNCTION pk8_trigger();
BEGIN;
-- The trigger moves the second row out of the way, before the key is checked
UPDATE pk8 SET t = '2020-01-30' WHERE x = 1;
FETCH ALL FROM c;
COMMIT;

-- Rows that were rolled back or deleted before they were checked don't make
-- queries slower
CREATE FUNCTION pk8_filtered() RETURNS SETOF text LANGUAGE plpgsql AS $$
  DECLARE line text;
  BEGIN
    FOR line IN EXPLAIN (ANALYZE, COSTS OFF, TIMING OFF, SUMMARY OFF, BUFFERS OFF)
      SELECT x FROM pk8 WHERE id = 5 AND p @> date '2021-05-15'
    LOOP
      IF line ~ '(Scan|Removed)' THEN RETURN NEXT line; END IF;
    END LOOP;
  END $$;
INSERT INTO pk8 SELECT 5, date '2020-01-01' + i, date '2020-01-02' + i, i FROM generate_series(0, 999) i;
ANALYZE pk8;
DROP TRIGGER "A" ON pk8;
BEGIN;
SAVEPOINT s;
UPDATE pk8 SET f = '2020-01-01', t = '2020-03-01' WHERE id = 1 AND x = 1;  -- fail
ROLLBACK TO s;
SELECT * FROM pk8_filtered();
INSERT INTO pk8 VALUES (1, '2020-01-10', '2020-01-12', 3) ON OVERLAP REPLACE;
SELECT * FROM pk8_filtered();
ROLLBACK;
CREATE TABLE pk9 (id int NOT NULL, f date NOT NULL, t date NOT NULL, x int, PERIOD FOR p (f, t),
  CONSTRAINT pk9_key UNIQUE (id, p WITHOUT OVERLAPS) DEFERRABLE);
INSERT INTO pk9 VALUES (1, '2020-01-01', '2020-01-10', 1);
BEGIN;
SET CONSTRAINTS pk9_key DEFERRED;
INSERT INTO pk9 VALUES (1, '2020-01-05', '2020-01-15', 2);
SAVEPOINT s;
DELETE FROM pk9 WHERE x = 2;
SET CONSTRAINTS pk9_key IMMEDIATE;
ROLLBACK TO s;
INSERT INTO pk9 VALUES (1, '2020-01-20', '2020-01-25', 3);
SET CONSTRAINTS pk9_key IMMEDIATE;  -- fail
ROLLBACK;
DROP TABLE pk9;

-- Of several conditions, search for the most selective one
EXPLAIN (COSTS OFF) SELECT x FROM pk8
  WHERE id = 5 AND p && daterange('2020-01-01', '2022-01-01') AND p @> date '2021-05-15';
-- one that needs the same row of the other table as the scalar key is as good
EXPLAIN (COSTS OFF) SELECT x FROM (VALUES (5, date '2021-05-15'), (6, '2021-05-16')) AS o (n, d)
  JOIN LATERAL (SELECT x FROM pk8 WHERE id = o.n AND p && daterange('2020-01-01', '2022-01-01')
    AND p @> o.d) s ON true;

-- No row overlaps a null
SELECT * FROM (VALUES (1, NULL::daterange), (2, '[2020-01-15,2020-01-16)'), (3, NULL)) AS o (n, r)
  LEFT JOIN LATERAL (SELECT x FROM pk8 WHERE id = 1 AND p && o.r OFFSET 0) s ON true;
RESET enable_seqscan;
RESET enable_bitmapscan;
DROP TABLE pk8;
DROP FUNCTION pk8_find, pk8_trigger, pk8_filtered;

DROP TABLE pk1;
DROP FUNCTION pk1_trigger();
RESET datestyle;
