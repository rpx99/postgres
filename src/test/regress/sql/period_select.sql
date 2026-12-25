--
-- Period clauses in FROM: FOR SYSTEM_TIME AS OF, FOR valid_time FROM ... TO,
-- and FOR PORTION OF
--
-- System times differ from run to run, so don't show them.
--

CREATE TABLE ps_t (
  id int PRIMARY KEY,
  a text,
  sys_start timestamptz GENERATED ALWAYS AS ROW START,
  sys_end timestamptz GENERATED ALWAYS AS ROW END,
  PERIOD FOR SYSTEM_TIME (sys_start, sys_end)
) WITH SYSTEM VERSIONING;

SELECT clock_timestamp() AS t0 \gset
INSERT INTO ps_t VALUES (1, 'one'), (2, 'two');
SELECT clock_timestamp() AS t1 \gset
UPDATE ps_t SET a = 'ONE' WHERE id = 1;
SELECT clock_timestamp() AS t2 \gset
DELETE FROM ps_t WHERE id = 2;
INSERT INTO ps_t VALUES (3, 'three');
SELECT clock_timestamp() AS t3 \gset
UPDATE ps_t SET a = 'uno' WHERE id = 1;

-- all forms
SELECT id, a FROM ps_t ORDER BY id;
SELECT id, a FROM ps_t FOR SYSTEM_TIME AS OF :'t0' ORDER BY id;
SELECT id, a FROM ps_t FOR SYSTEM_TIME AS OF :'t1' ORDER BY id;
SELECT id, a FROM ps_t FOR SYSTEM_TIME AS OF :'t2' ORDER BY id;
SELECT id, a FROM ps_t FOR SYSTEM_TIME AS OF :'t3' ORDER BY id;
SELECT id, a FROM ps_t FOR SYSTEM_TIME AS OF now() ORDER BY id;
SELECT id, a FROM ps_t FOR SYSTEM_TIME ALL ORDER BY id, sys_start;
SELECT id, a FROM ps_t FOR SYSTEM_TIME FROM :'t1' TO :'t2' ORDER BY id, sys_start;
SELECT id, a FROM ps_t FOR SYSTEM_TIME FROM :'t2' TO :'t1' ORDER BY id, sys_start;
SELECT id, a FROM ps_t FOR SYSTEM_TIME BETWEEN :'t2' AND :'t3' ORDER BY id, sys_start;
SELECT id, a FROM ps_t FOR SYSTEM_TIME BETWEEN ASYMMETRIC :'t3' AND :'t2' ORDER BY id, sys_start;
SELECT id, a FROM ps_t FOR SYSTEM_TIME BETWEEN SYMMETRIC :'t3' AND :'t2' ORDER BY id, sys_start;
SELECT id, a FROM ps_t FOR SYSTEM_TIME CONTAINED IN (:'t0', :'t2') ORDER BY id, sys_start;
SELECT id, a FROM ps_t FOR SYSTEM_TIME CONTAINED IN (:'t0', 'infinity') ORDER BY id, sys_start;
SELECT id, a FROM ps_t FOR SYSTEM_TIME CONTAINED IN (:'t2', :'t0') ORDER BY id, sys_start;

-- the start belongs to a version, its end doesn't
SELECT sys_start AS s, sys_end AS e FROM ps_t FOR SYSTEM_TIME ALL WHERE a = 'ONE' \gset
SELECT id, a FROM ps_t FOR SYSTEM_TIME AS OF :'s' WHERE id = 1;
SELECT id, a FROM ps_t FOR SYSTEM_TIME AS OF :'e' WHERE id = 1;
SELECT id, a FROM ps_t FOR SYSTEM_TIME FROM :'s' TO :'e' WHERE id = 1 ORDER BY sys_start;
SELECT id, a FROM ps_t FOR SYSTEM_TIME BETWEEN :'s' AND :'e' WHERE id = 1 ORDER BY sys_start;
SELECT id, a FROM ps_t FOR SYSTEM_TIME FROM :'s' TO :'s' WHERE id = 1;
SELECT id, a FROM ps_t FOR SYSTEM_TIME BETWEEN :'s' AND :'s' WHERE id = 1;
SELECT id, a FROM ps_t FOR SYSTEM_TIME CONTAINED IN (:'s', :'e') WHERE id = 1;

-- as part of larger queries
SELECT o.id, o.a AS old, n.a AS new
  FROM ps_t FOR SYSTEM_TIME AS OF :'t1' AS o
  FULL JOIN ps_t n ON o.id = n.id
  ORDER BY 1;
SELECT o.id, x.a
  FROM ps_t FOR SYSTEM_TIME AS OF :'t1' o (id, b),
  LATERAL (SELECT a FROM ps_t FOR SYSTEM_TIME AS OF :'t2' WHERE id = o.id) x
  ORDER BY 1;
(SELECT id, a FROM ps_t FOR SYSTEM_TIME AS OF :'t1' EXCEPT SELECT id, a FROM ps_t)
  UNION ALL SELECT 0, count(*)::text FROM ps_t FOR SYSTEM_TIME ALL ORDER BY 1;
WITH w AS (SELECT * FROM ps_t FOR SYSTEM_TIME AS OF :'t2') SELECT id, a FROM w ORDER BY id;
CREATE TABLE ps_copy AS SELECT id, a FROM ps_t FOR SYSTEM_TIME AS OF :'t1';
SELECT * FROM ps_copy ORDER BY id;
UPDATE ps_copy c SET a = o.a || '!' FROM ps_t FOR SYSTEM_TIME AS OF :'t2' AS o WHERE c.id = o.id;
MERGE INTO ps_copy c USING ps_t FOR SYSTEM_TIME AS OF :'t3' AS o ON c.id = o.id
  WHEN MATCHED THEN UPDATE SET a = c.a || o.a
  WHEN NOT MATCHED THEN INSERT VALUES (o.id, o.a);
SELECT * FROM ps_copy ORDER BY id;
DELETE FROM ps_copy c USING ps_t FOR SYSTEM_TIME AS OF :'t1' AS o WHERE c.id = o.id;
SELECT * FROM ps_copy ORDER BY id;
DROP TABLE ps_copy;
-- grouping by the primary key works as long as there is one version
SELECT id, upper(a) FROM ps_t FOR SYSTEM_TIME AS OF :'t1' GROUP BY id ORDER BY id;
SELECT id, upper(a) FROM ps_t FOR SYSTEM_TIME ALL GROUP BY id ORDER BY id;
-- restoring an old state of a row
INSERT INTO ps_t SELECT id, a FROM ps_t FOR SYSTEM_TIME AS OF :'t1' WHERE id = 2;
SELECT id, a FROM ps_t ORDER BY id;

-- system columns and whole rows
SELECT tableoid::regclass, id, a, ctid IS NOT NULL AS ctid, xmin <> 0 AS xmin
  FROM ps_t FOR SYSTEM_TIME ALL ORDER BY id, sys_start;
SELECT (t).a, pg_typeof(t), (SELECT t.tableoid::regclass) FROM ps_t FOR SYSTEM_TIME AS OF :'t1' t ORDER BY 1;
SELECT to_jsonb(t) - 'sys_start' - 'sys_end' FROM ps_t FOR SYSTEM_TIME AS OF :'t1' t ORDER BY id;

SELECT t, t.tableoid::regclass, (SELECT t.id) AS sub
  FROM (VALUES (1), (9)) v (id) LEFT JOIN ps_t FOR SYSTEM_TIME FROM '2020-01-01' TO '2021-01-01' t USING (id) ORDER BY v.id;
-- syntax
SELECT id FROM ps_t FOR system_time AS OF :'t1' WHERE false;
SELECT id FROM ONLY ps_t FOR SYSTEM_TIME AS OF :'t1' WHERE id = 2;
SELECT id FROM ps_t * FOR SYSTEM_TIME AS OF :'t1' WHERE id = 2;
SELECT contained.id FROM ps_t FOR SYSTEM_TIME AS OF :'t1' AS contained WHERE id = 2;
SELECT 1 AS id FROM ps_t FOR SYSTEM_TIME AS OF now() contained;	-- needs AS
SELECT id FROM ps_t t FOR SYSTEM_TIME AS OF now();	-- alias comes last
SELECT id FROM ps_t FOR SYSTEM_TIME AS OF now() FOR SYSTEM_TIME ALL;
SELECT id FROM ps_t FOR SYSTEM_TIME;
SELECT id FROM ps_t FOR nosuch AS OF now();
SELECT id FROM ps_t FOR PORTION OF SYSTEM_TIME FROM now() TO now();
SELECT id FROM ps_t FOR SYSTEM_TIME AS OF now() TABLESAMPLE SYSTEM (50);
WITH w AS (SELECT 1) SELECT * FROM w FOR SYSTEM_TIME AS OF now();
SELECT relname FROM pg_class FOR SYSTEM_TIME AS OF now();
SELECT id FROM ps_t_history FOR SYSTEM_TIME AS OF now();
UPDATE ps_t FOR SYSTEM_TIME AS OF now() SET a = 'x';
-- locking clauses
SELECT id FROM ps_t WHERE id = 1 FOR UPDATE;
SELECT id FROM ps_t WHERE id = 1 FOR NO KEY UPDATE;
SELECT id FROM ps_t WHERE id = 1 FOR SHARE;
SELECT id FROM ps_t WHERE id = 1 FOR KEY SHARE;
SELECT id FROM ps_t WHERE id = 1 FOR READ ONLY;
SELECT id FROM ps_t FOR SYSTEM_TIME AS OF :'t1' WHERE id = 1 FOR UPDATE;
SELECT n.id FROM ps_t FOR SYSTEM_TIME AS OF :'t1' o JOIN ps_t n USING (id) WHERE id = 1 FOR UPDATE OF n;

-- times
SELECT id FROM ps_t FOR SYSTEM_TIME AS OF NULL;
SELECT id FROM ps_t FOR SYSTEM_TIME FROM now() TO NULL;
SELECT id FROM ps_t FOR SYSTEM_TIME BETWEEN SYMMETRIC NULL AND now();
\set VERBOSITY terse
SELECT id FROM ps_t FOR SYSTEM_TIME AS OF 'infinity';
SELECT id FROM ps_t FOR SYSTEM_TIME AS OF now() + interval '1 day';
\set VERBOSITY default
SELECT id FROM ps_t FOR SYSTEM_TIME AS OF 5;
SELECT id FROM ps_t FOR SYSTEM_TIME AS OF clock_timestamp();
SELECT id FROM ps_t FOR SYSTEM_TIME AS OF sys_start;
SELECT o.id FROM ps_t t, LATERAL (SELECT * FROM ps_t FOR SYSTEM_TIME AS OF t.sys_start) o;
SELECT id FROM ps_t FOR SYSTEM_TIME AS OF (SELECT now());
SELECT id FROM ps_t FOR SYSTEM_TIME AS OF max(now());
SELECT id FROM ps_t FOR SYSTEM_TIME AS OF max(now()) OVER ();
SELECT id FROM ps_t FOR SYSTEM_TIME AS OF generate_series(now(), now(), '1 day');
SELECT count(*) FROM ps_t FOR SYSTEM_TIME AS OF date '2020-01-01';
SELECT count(*) FROM ps_t FOR SYSTEM_TIME AS OF timestamp '2020-01-01' + interval '1' DAY;
SELECT count(*) FROM ps_t FOR SYSTEM_TIME FROM '2020-01-01' TO timestamptz '2020-01-01' + interval '1' DAY;

-- a function is called once, and not by EXPLAIN
CREATE FUNCTION ps_time(t timestamptz) RETURNS timestamptz STABLE LANGUAGE plpgsql
  AS $$BEGIN RAISE NOTICE 'ps_time called'; RETURN t; END$$;
SELECT id, a FROM ps_t FOR SYSTEM_TIME AS OF ps_time(:'t1') ORDER BY id;
SELECT id, a FROM ps_t FOR SYSTEM_TIME FROM ps_time(:'t1') TO 'infinity' ORDER BY id, sys_start;
EXPLAIN (COSTS OFF) SELECT id, a FROM ps_t FOR SYSTEM_TIME AS OF ps_time('2020-01-01');

-- plans: a constant is used as is, anything else becomes an InitPlan
EXPLAIN (COSTS OFF) SELECT * FROM ps_t;
EXPLAIN (COSTS OFF) SELECT * FROM ps_t FOR SYSTEM_TIME ALL;
SET enable_seqscan = off;
SET enable_bitmapscan = off;
EXPLAIN (COSTS OFF) SELECT * FROM ps_t FOR SYSTEM_TIME AS OF '2020-01-01' WHERE id = 1;
EXPLAIN (COSTS OFF) SELECT * FROM ps_t FOR SYSTEM_TIME AS OF now() WHERE id = 1;
-- index scans on both tables in a nested loop
SET enable_hashjoin = off;
SET enable_mergejoin = off;
EXPLAIN (COSTS OFF) SELECT * FROM generate_series(1, 3) g JOIN ps_t FOR SYSTEM_TIME AS OF '2020-01-01' t ON t.id = g;
RESET enable_seqscan;
RESET enable_bitmapscan;
RESET enable_hashjoin;
RESET enable_mergejoin;

-- estimates
CREATE FUNCTION ps_estimate(query text) RETURNS TABLE (tab text, rows numeric) LANGUAGE plpgsql AS $$
DECLARE
  j json;
BEGIN
  EXECUTE 'EXPLAIN (FORMAT JSON) ' || query INTO j;
  RETURN QUERY
    WITH RECURSIVE p AS (
      SELECT j->0->'Plan' AS plan
      UNION ALL
      SELECT json_array_elements(plan->'Plans') FROM p)
    SELECT plan->>'Relation Name', (plan->>'Plan Rows')::numeric FROM p
      WHERE plan->>'Relation Name' IS NOT NULL ORDER BY 1;
END$$;
CREATE TABLE ps_est (id int PRIMARY KEY, n int,
  sys_start timestamptz GENERATED ALWAYS AS ROW START,
  sys_end timestamptz GENERATED ALWAYS AS ROW END,
  PERIOD FOR SYSTEM_TIME (sys_start, sys_end)) WITH SYSTEM VERSIONING (HISTORY TABLE ps_est_history);
ALTER TABLE ps_est SET (autovacuum_enabled = off);
INSERT INTO ps_est SELECT i, 0 FROM generate_series(1, 100) i;
DO $$BEGIN
  FOR i IN 1..50 LOOP
    UPDATE ps_est SET n = i;
    COMMIT;
  END LOOP;
END$$;
ANALYZE ps_est, ps_est_history;
SELECT sys_start AS mid FROM ps_est_history WHERE n = 25 LIMIT 1 \gset
SELECT tab, rows BETWEEN 50 AND 250 AS ok
  FROM ps_estimate(format('SELECT * FROM ps_est FOR SYSTEM_TIME AS OF %L', :'mid')) WHERE tab = 'ps_est_history';
SELECT tab, rows BETWEEN 50 AND 250 AS ok
  FROM ps_estimate(format('SELECT * FROM ps_est FOR SYSTEM_TIME AS OF timestamptz %L + interval %L', :'mid', '0')) WHERE tab = 'ps_est_history';
DROP TABLE ps_est;

--
-- Changes of the table
--
ALTER TABLE ps_t ADD COLUMN b int DEFAULT 7;
SELECT id, a, b FROM ps_t FOR SYSTEM_TIME AS OF :'t1' ORDER BY id;
ALTER TABLE ps_t RENAME COLUMN a TO aa;
SELECT id, aa, b FROM ps_t FOR SYSTEM_TIME AS OF :'t1' ORDER BY id;
ALTER TABLE ps_t DROP COLUMN aa KEEP HISTORY;
SELECT id, b FROM ps_t FOR SYSTEM_TIME AS OF :'t1' ORDER BY id;
SELECT t.id, to_jsonb(t) - 'sys_start' - 'sys_end' FROM ps_t FOR SYSTEM_TIME AS OF :'t1' t ORDER BY id;
SELECT t IS NULL, t.id, tableoid::regclass FROM ps_t FOR SYSTEM_TIME AS OF :'t1' t ORDER BY id;
ALTER TABLE ps_t ADD COLUMN c text, ADD COLUMN gen int GENERATED ALWAYS AS (id * 10) VIRTUAL,
  ADD COLUMN u text WITHOUT SYSTEM VERSIONING;
UPDATE ps_t SET c = 'c', u = 'u';
SELECT id, b, c, gen, u FROM ps_t FOR SYSTEM_TIME AS OF :'t1' ORDER BY id;
SELECT id, b, c, gen, u FROM ps_t FOR SYSTEM_TIME AS OF now() ORDER BY id;

--
-- Application time
--
CREATE TABLE ps_v (id int, valid_from date, valid_to date, x text,
  PERIOD FOR valid_time (valid_from, valid_to));
INSERT INTO ps_v VALUES
  (1, '2020-01-01', '2021-01-01', 'a'),
  (1, '2021-01-01', '2022-01-01', 'b'),
  (1, '2022-01-01', 'infinity', 'c'),
  (2, '2020-06-01', '2021-06-01', 'd');
SELECT * FROM ps_v FOR valid_time AS OF '2020-12-31' ORDER BY id;
SELECT * FROM ps_v FOR valid_time AS OF '2021-01-01' ORDER BY id;
SELECT * FROM ps_v FOR valid_time FROM '2020-12-31' TO '2021-01-01' ORDER BY id, valid_from;
SELECT * FROM ps_v FOR valid_time BETWEEN '2020-12-31' AND '2021-01-01' ORDER BY id, valid_from;
SELECT * FROM ps_v FOR valid_time BETWEEN '2021-01-01' AND '2020-12-31';
SELECT * FROM ps_v FOR valid_time BETWEEN SYMMETRIC '2021-01-01' AND '2020-12-31' ORDER BY id, valid_from;
SELECT * FROM ps_v FOR valid_time FROM '2021-01-01' TO '2020-12-31';
SELECT * FROM ps_v FOR valid_time FROM '2021-01-01' TO '2021-01-01';
SELECT * FROM ps_v FOR valid_time CONTAINED IN ('2020-01-01', '2021-06-01') ORDER BY id, valid_from;
SELECT * FROM ps_v FOR valid_time CONTAINED IN ('2022-01-01', '2020-01-01');
SELECT count(*) FROM ps_v FOR valid_time ALL;
-- FOR PORTION OF clips
SELECT *, valid_time FROM ps_v FOR PORTION OF valid_time FROM '2020-09-01' TO '2021-03-01' ORDER BY id, valid_from;
SELECT *, valid_time FROM ps_v FOR PORTION OF valid_time FROM '2021-03-01' TO NULL ORDER BY id, valid_from;
SELECT * FROM ps_v FOR PORTION OF valid_time FROM NULL TO '2020-03-01' ORDER BY id, valid_from;
SELECT * FROM ps_v FOR PORTION OF valid_time FROM '2021-03-01' TO '2020-03-01';
SELECT id, sum(valid_to - valid_from) FROM ps_v FOR PORTION OF valid_time FROM '2020-09-01' TO '2021-03-01' GROUP BY id ORDER BY id;
-- WHERE sees the clipped values
SELECT id, x FROM ps_v FOR PORTION OF valid_time FROM '2020-09-01' TO '2021-03-01' WHERE valid_from = '2020-09-01' ORDER BY id;
SELECT * FROM ps_v FOR valid_time AS OF NULL;
SELECT * FROM ps_v FOR valid_time FROM NULL TO '2021-01-01';
SELECT * FROM ps_v FOR valid_time AS OF timestamp '2021-01-01';
SELECT * FROM ps_v FOR valid_time AS OF (timestamp '2021-01-01')::date WHERE id = 2;
SELECT * FROM ps_v FOR SYSTEM_TIME AS OF now();
SELECT * FROM ps_v FOR valid_from AS OF '2021-01-01';
SELECT * FROM ps_v FOR valid_time AS OF '2021-01-01' WHERE id = 2 FOR UPDATE;
-- an index can be used
CREATE INDEX ps_v_idx ON ps_v USING gist (valid_time);
SET enable_seqscan = off;
SET enable_bitmapscan = off;
EXPLAIN (COSTS OFF) SELECT * FROM ps_v FOR valid_time AS OF '2021-01-01' WHERE id = 1;
EXPLAIN (COSTS OFF, VERBOSE) SELECT * FROM ps_v FOR PORTION OF valid_time FROM '2021-01-01' TO current_date WHERE id = 1;
RESET enable_seqscan;
RESET enable_bitmapscan;

-- range and multirange columns
CREATE DOMAIN ps_dom AS int4range;
CREATE TABLE ps_r (id int, r int4range, m int4multirange, d ps_dom, "share" int4range);
INSERT INTO ps_r VALUES (1, '[1,10)', '{[1,3),[5,8)}', '[1,10)', '[1,10)'), (2, '[20,30)', '{[20,30)}', '[20,)', NULL), (3, 'empty', '{}', 'empty', 'empty');
SELECT * FROM ps_r FOR r AS OF 5;
SELECT * FROM ps_r FOR m AS OF 3;
SELECT * FROM ps_r FOR m AS OF 5 FOR r AS OF 9;
SELECT * FROM ps_r FOR r FROM 9 TO 21 ORDER BY id;
SELECT * FROM ps_r FOR r CONTAINED IN (0, 100) ORDER BY id;
SELECT * FROM ps_r FOR m CONTAINED IN (0, 10) ORDER BY id;
SELECT * FROM ps_r FOR PORTION OF r FROM 2 TO 25 ORDER BY id;
SELECT * FROM ps_r FOR PORTION OF m FROM 2 TO 6 ORDER BY id;
SELECT * FROM ps_r FOR PORTION OF d FROM 2 TO 25 ORDER BY id;
SELECT id FROM ps_r FOR "share" AS OF 5;
SELECT id FROM ps_r FOR share AS OF 5;
CREATE VIEW ps_r_view AS SELECT id FROM ps_r FOR "share" AS OF 5 FOR m BETWEEN SYMMETRIC 3 AND 1 + 1 AS "share";
SELECT pg_get_viewdef('ps_r_view');
ALTER TABLE ps_r RENAME m TO "no";
SELECT pg_get_viewdef('ps_r_view');
ALTER TABLE ps_r DROP COLUMN "no";
DROP TABLE ps_r CASCADE;
DROP DOMAIN ps_dom;

-- bitemporal
CREATE TABLE ps_b (id int, valid_from date, valid_to date, x text,
  sys_start timestamptz GENERATED ALWAYS AS ROW START,
  sys_end timestamptz GENERATED ALWAYS AS ROW END,
  PERIOD FOR valid_time (valid_from, valid_to),
  PERIOD FOR SYSTEM_TIME (sys_start, sys_end)) WITH SYSTEM VERSIONING;
INSERT INTO ps_b VALUES (1, '2020-01-01', '2022-01-01', 'a');
SELECT clock_timestamp() AS b1 \gset
UPDATE ps_b FOR PORTION OF valid_time FROM '2021-01-01' TO '2021-07-01' SET x = 'b';
SELECT id, valid_from, valid_to, x FROM ps_b FOR SYSTEM_TIME AS OF :'b1' FOR valid_time AS OF '2021-03-01';
SELECT id, valid_from, valid_to, x FROM ps_b FOR valid_time AS OF '2021-03-01' FOR SYSTEM_TIME AS OF :'b1';
SELECT id, valid_from, valid_to, x FROM ps_b FOR SYSTEM_TIME AS OF now() FOR valid_time AS OF '2021-03-01';
SELECT id, valid_from, valid_to, x FROM ps_b FOR SYSTEM_TIME ALL FOR PORTION OF valid_time FROM '2020-12-01' TO '2021-02-01' ORDER BY sys_start, valid_from;
SELECT id, x FROM ps_b FOR SYSTEM_TIME AS OF now() FOR valid_time AS OF '2021-03-01' FOR SHARE;

--
-- Views
--
CREATE VIEW ps_bv AS SELECT id, valid_from, x FROM ps_b;
CREATE VIEW ps_bv2 AS SELECT v.id, v.x, t.b FROM ps_bv v LEFT JOIN ps_t t ON t.id = v.id;
SELECT * FROM ps_bv ORDER BY valid_from;
SELECT * FROM ps_bv FOR SYSTEM_TIME AS OF :'b1';
SELECT * FROM ps_bv FOR valid_time AS OF '2021-03-01';
SELECT * FROM ps_bv FOR PORTION OF valid_time FROM '2021-03-01' TO '2021-08-01' ORDER BY valid_from;
SELECT * FROM ps_bv2 FOR SYSTEM_TIME AS OF :'b1' FOR valid_time AS OF '2021-03-01';
SELECT * FROM ps_bv2 FOR SYSTEM_TIME AS OF :'t0';
SELECT * FROM ps_bv FOR nosuch AS OF now();
SELECT * FROM ps_bv FOR SYSTEM_TIME AS OF now() FOR UPDATE;
SELECT * FROM ps_bv FOR valid_time AS OF '2021-03-01' FOR UPDATE;
-- a view without such a table
CREATE VIEW ps_none AS SELECT 1 AS id;
SELECT * FROM ps_none FOR SYSTEM_TIME AS OF now();
-- subqueries, sublinks and WITH in the view
CREATE VIEW ps_deep AS
  WITH w AS (SELECT * FROM ps_b)
  SELECT (SELECT count(*) FROM ps_b) AS sublink, (SELECT count(*) FROM w) AS cte, count(*) AS sub
    FROM (SELECT * FROM ps_b UNION ALL SELECT * FROM ps_b) s;
SELECT * FROM ps_deep;
SELECT * FROM ps_deep FOR SYSTEM_TIME AS OF :'b1';
SELECT * FROM ps_deep FOR valid_time AS OF '2021-03-01';
-- a clause in the view has precedence
CREATE VIEW ps_own AS SELECT o.x AS fixed, n.x FROM ps_b FOR SYSTEM_TIME AS OF '2020-01-01' o RIGHT JOIN ps_b n ON o.id = n.id;
SELECT * FROM ps_own FOR SYSTEM_TIME AS OF :'b1';
-- grouping by the primary key
CREATE VIEW ps_group AS SELECT id, b, count(*) FROM ps_t GROUP BY id;
SELECT * FROM ps_group FOR SYSTEM_TIME AS OF :'t1' ORDER BY id;
SELECT * FROM ps_group FOR SYSTEM_TIME ALL;
-- different types
CREATE TABLE ps_v2 (id int, valid_from timestamp, valid_to timestamp, PERIOD FOR valid_time (valid_from, valid_to));
CREATE VIEW ps_types AS SELECT v.id FROM ps_v v, ps_v2 v2;
SELECT * FROM ps_types FOR valid_time AS OF '2020-01-01';
-- a range column of the view itself
CREATE VIEW ps_range AS SELECT id, int4range(id, id + 2) AS r FROM ps_v;
SELECT DISTINCT * FROM ps_range FOR r AS OF 2 ORDER BY id;
SELECT DISTINCT * FROM ps_range FOR PORTION OF r FROM 2 TO 3 ORDER BY id;
-- definition and dependencies
CREATE VIEW ps_def AS
  SELECT s.id, s.b, p.x
    FROM ps_t FOR SYSTEM_TIME AS OF now() - interval '1 hour' s
    JOIN ps_b FOR SYSTEM_TIME BETWEEN '2020-01-01' AND now() - interval '1 hour'
      FOR PORTION OF valid_time FROM '2020-01-01' TO NULL p USING (id)
    JOIN ps_b FOR SYSTEM_TIME CONTAINED IN ('2020-01-01', '2021-01-01') ON true
    JOIN ps_v FOR valid_time FROM '2020-01-01' TO '2021-01-01' AS "select" ON true
    JOIN ps_b FOR SYSTEM_TIME ALL FOR valid_time AS OF current_date AS o ON true;
SELECT pg_get_viewdef('ps_def');
CREATE VIEW ps_upd AS SELECT id, b FROM ps_t FOR SYSTEM_TIME AS OF now();
UPDATE ps_upd SET b = 1;
ALTER TABLE ps_v DROP PERIOD FOR valid_time;
DROP VIEW ps_def;

-- pg_dump can't handle system versioning yet, but it should see the rest
DROP TABLE ps_t, ps_b, ps_v2 CASCADE;
DROP VIEW ps_none, ps_range;
DROP FUNCTION ps_time, ps_estimate;
CREATE VIEW ps_dump AS
  SELECT v.*, w.x AS wx FROM ps_v FOR valid_time AS OF current_date AS v
    LEFT JOIN ps_v FOR PORTION OF valid_time FROM '2020-01-01' TO NULL AS w ON v.id = w.id;
