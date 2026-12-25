--
-- Time travel with period clauses and the parameters default_system_time and
-- default_valid_time in combination with prepared statements, functions,
-- referential integrity, privileges, row-level security, partitions, and
-- incomplete history
--

CREATE TABLE tt_p (id int PRIMARY KEY, a text,
  sys_start timestamptz GENERATED ALWAYS AS ROW START,
  sys_end timestamptz GENERATED ALWAYS AS ROW END,
  PERIOD FOR SYSTEM_TIME (sys_start, sys_end)) WITH SYSTEM VERSIONING;
CREATE TABLE tt_f (id int PRIMARY KEY, p int REFERENCES tt_p);
CREATE TABLE tt_v (id int, valid_from timestamptz, valid_to timestamptz, x text,
  PERIOD FOR valid_time (valid_from, valid_to));
INSERT INTO tt_v VALUES (1, '2020-01-01', '2021-01-01', 'a'), (1, '2021-01-01', '2022-01-01', 'b');
CREATE VIEW tt_view AS SELECT id, a FROM tt_p;
CREATE MATERIALIZED VIEW tt_mat AS SELECT id, a FROM tt_p;
SELECT clock_timestamp() AS t0 \gset
INSERT INTO tt_p VALUES (1, 'one'), (2, 'two');
SELECT clock_timestamp() AS t1 \gset
UPDATE tt_p SET a = 'ONE' WHERE id = 1;
DELETE FROM tt_p WHERE id = 2;
INSERT INTO tt_p VALUES (3, 'three');

--
-- default_system_time
--
SHOW default_system_time;
SET default_system_time = 'nonsense';
SET default_system_time = 'infinity';
SET default_system_time = '2026-01-01 12:00+01';
SHOW default_system_time;
SET DateStyle = 'German';
SET default_system_time = '1.2.2026 12:00 Europe/Berlin';
SHOW default_system_time;
RESET DateStyle;
-- a relative time is fixed when it is set
SET default_system_time = 'now';
SELECT current_setting('default_system_time') <> 'now' AS fixed;
SET default_system_time = :'t1';
SELECT id, a FROM tt_p ORDER BY id;
SELECT id, a FROM tt_view ORDER BY id;
SELECT id, a FROM tt_view WHERE id IN (SELECT id FROM tt_p) ORDER BY id;
-- own clauses have precedence
SELECT id, a FROM tt_p FOR SYSTEM_TIME AS OF now() ORDER BY id;
SELECT id, a FROM tt_view FOR SYSTEM_TIME AS OF :'t0' ORDER BY id;
SELECT o.a, n.a FROM tt_p o JOIN tt_p FOR SYSTEM_TIME AS OF now() n USING (id);
-- the clock isn't affected, and neither are other tables
SELECT now() > current_setting('default_system_time')::timestamptz AS clock;
SELECT count(*) FROM tt_v;
SELECT count(*) FROM tt_mat;
-- no changes of versioned tables
INSERT INTO tt_p VALUES (4, 'four');
UPDATE tt_p SET a = 'x';
DELETE FROM tt_p;
MERGE INTO tt_p USING tt_v ON false WHEN NOT MATCHED THEN INSERT VALUES (9);
UPDATE tt_view SET a = 'x';
COPY tt_p (id, a) FROM stdin;
4	four
\.
SELECT id, a FROM tt_p FOR UPDATE;
SELECT * FROM tt_p TABLESAMPLE BERNOULLI (100);
-- other tables can be changed, and constraints see the present
INSERT INTO tt_f VALUES (1, 2);	-- was there at that time, but isn't anymore
INSERT INTO tt_f VALUES (3, 3);	-- wasn't there at that time
CREATE TABLE tt_f2 (p int);
INSERT INTO tt_f2 VALUES (3);
ALTER TABLE tt_f2 ADD FOREIGN KEY (p) REFERENCES tt_p;
INSERT INTO tt_f2 VALUES (2);
CREATE TABLE tt_copy AS SELECT id, a FROM tt_p;
SELECT * FROM tt_copy ORDER BY id;
-- COPY TO
COPY tt_p (id, a) TO stdout;
COPY (SELECT id, a FROM tt_p ORDER BY id) TO stdout;
-- maintenance uses the present
REFRESH MATERIALIZED VIEW tt_mat;
SELECT * FROM tt_mat ORDER BY id;
CREATE FUNCTION tt_max() RETURNS int IMMUTABLE LANGUAGE sql AS 'SELECT max(id) FROM public.tt_p';
CREATE TABLE tt_i (i int);
INSERT INTO tt_i VALUES (1);
CREATE INDEX tt_i_idx ON tt_i ((i + tt_max()));
SELECT tt_max();
RESET default_system_time;
SELECT tt_max();
SET enable_seqscan = off;
SELECT i FROM tt_i WHERE i + 0 = 1 AND i + tt_max() = 4;
RESET enable_seqscan;
SELECT id, a FROM tt_p ORDER BY id;
-- only for a transaction, or for a function
BEGIN;
SET LOCAL default_system_time = :'t1';
SELECT count(*) FILTER (WHERE id = 2) FROM tt_p;
COMMIT;
SELECT count(*) FILTER (WHERE id = 2) FROM tt_p;
SET default_system_time = '2999-01-01';
SELECT * FROM tt_p;
RESET default_system_time;

--
-- default_valid_time
--
SET default_valid_time = 'nonsense';
SET default_valid_time = '2020-06-01';
SHOW default_valid_time;
SELECT id, x FROM tt_v;
SELECT id, x FROM tt_v FOR valid_time AS OF '2021-06-01';
SELECT id, x FROM tt_v FOR valid_time ALL ORDER BY x;
COPY tt_v (id, x) TO stdout;
-- changes aren't affected
UPDATE tt_v SET x = x || '+';
SELECT id, x FROM tt_v FOR valid_time ALL ORDER BY x;
UPDATE tt_v SET x = v.x FROM tt_v v WHERE tt_v.x = 'b+';
SELECT id, x FROM tt_v FOR valid_time ALL ORDER BY valid_from;
RESET default_valid_time;
-- the time zone counts for a period of timestamptz
SET default_valid_time = '2021-01-01 05:00';
SELECT id, valid_from FROM tt_v;
SET TimeZone = 'Asia/Tokyo';
SELECT id, valid_from FROM tt_v;
RESET TimeZone;
RESET default_valid_time;

--
-- Prepared statements and functions
--
PREPARE tt_q AS SELECT id, a FROM tt_p ORDER BY id;
PREPARE tt_t(timestamptz) AS SELECT id, a FROM tt_p FOR SYSTEM_TIME AS OF $1 ORDER BY id;
PREPARE tt_u AS SELECT count(*) FROM tt_v FOR valid_time FROM $1 TO $2;
SELECT parameter_types FROM pg_prepared_statements WHERE name = 'tt_u';
SET plan_cache_mode = force_generic_plan;
EXECUTE tt_q;
EXECUTE tt_t(:'t1');
EXECUTE tt_t(now());
EXECUTE tt_t(NULL);
EXECUTE tt_u('2020-06-01', '2021-06-01');
SET default_system_time = :'t1';
EXECUTE tt_q;
SET default_system_time = :'t0';
EXECUTE tt_q;
EXECUTE tt_t(:'t1');
RESET default_system_time;
EXECUTE tt_q;
SET plan_cache_mode = force_custom_plan;
EXECUTE tt_t(:'t1');
EXECUTE tt_t(NULL);
RESET plan_cache_mode;
DEALLOCATE ALL;

CREATE FUNCTION tt_sql(t timestamptz) RETURNS SETOF text STABLE LANGUAGE sql
  AS 'SELECT a FROM tt_p FOR SYSTEM_TIME AS OF t ORDER BY id';
CREATE FUNCTION tt_body(t timestamptz) RETURNS SETOF text STABLE LANGUAGE sql
  BEGIN ATOMIC SELECT a FROM tt_p FOR SYSTEM_TIME AS OF t - interval '0' ORDER BY id; END;
CREATE FUNCTION tt_plpgsql(t timestamptz) RETURNS text LANGUAGE plpgsql AS $$
DECLARE
  r text := '';
  v text;
BEGIN
  FOR v IN SELECT a FROM tt_p FOR SYSTEM_TIME AS OF t ORDER BY id LOOP
    r := r || v || ',';
  END LOOP;
  PERFORM set_config('default_system_time', t::text, true);
  RETURN r || (SELECT count(*) FROM tt_p);
END$$;
SELECT tt_sql(:'t1');
SELECT * FROM tt_sql(:'t1') WITH ORDINALITY;
SELECT tt_body(:'t1');
SELECT pg_get_functiondef('tt_body(timestamptz)'::regprocedure);
SELECT tt_plpgsql(:'t1');
SELECT tt_plpgsql(:'t0');
-- cursors
BEGIN;
DECLARE c SCROLL CURSOR FOR SELECT id, a FROM tt_p FOR SYSTEM_TIME AS OF :'t1' ORDER BY id;
UPDATE tt_p SET a = 'x';
FETCH ALL FROM c;
FETCH BACKWARD 1 FROM c;
ROLLBACK;
-- parallel query
BEGIN;
SET LOCAL debug_parallel_query = on;
SET LOCAL default_system_time = :'t1';
SELECT count(*), max(a COLLATE "C") FROM tt_p;
SELECT count(*), max(a COLLATE "C") FROM tt_p FOR SYSTEM_TIME AS OF now() - interval '0';
COMMIT;

--
-- Privileges: reading old versions takes SELECT HISTORY
--
CREATE ROLE regress_tt_user;
GRANT SELECT ON tt_p TO regress_tt_user;
SET ROLE regress_tt_user;
SELECT count(*) FROM tt_p;
SELECT count(*) FROM tt_p FOR SYSTEM_TIME AS OF now();
SET default_system_time = '2020-01-01';
SELECT count(*) FROM tt_p;
RESET default_system_time;
RESET ROLE;
GRANT SELECT HISTORY ON tt_p TO regress_tt_user;
SET ROLE regress_tt_user;
SELECT count(*) FROM tt_p FOR SYSTEM_TIME ALL;
RESET ROLE;
-- columns
REVOKE SELECT, SELECT HISTORY ON tt_p FROM regress_tt_user;
GRANT SELECT (id), SELECT HISTORY (id) ON tt_p TO regress_tt_user;
SET ROLE regress_tt_user;
SELECT count(id) FROM tt_p FOR SYSTEM_TIME ALL;
SELECT count(a) FROM tt_p FOR SYSTEM_TIME ALL;
SELECT count(id) FROM tt_p FOR SYSTEM_TIME AS OF now();	-- uses sys_start
RESET ROLE;
GRANT SELECT (sys_start, sys_end), SELECT HISTORY (sys_start, sys_end) ON tt_p TO regress_tt_user;
SET ROLE regress_tt_user;
SELECT count(id) FROM tt_p FOR SYSTEM_TIME AS OF :'t1';
SELECT count(a) FROM tt_p FOR SYSTEM_TIME AS OF :'t1';
RESET ROLE;
-- a view uses those of its owner
GRANT SELECT ON tt_view TO regress_tt_user;
SET ROLE regress_tt_user;
SELECT * FROM tt_view FOR SYSTEM_TIME AS OF :'t1' ORDER BY id;
SET default_system_time = :'t1';
SELECT * FROM tt_view ORDER BY id;
RESET default_system_time;
RESET ROLE;
GRANT SELECT HISTORY ON tt_view TO regress_tt_user;
SET ROLE regress_tt_user;
SELECT * FROM tt_view FOR SYSTEM_TIME AS OF :'t1' ORDER BY id;
RESET ROLE;

--
-- Row-level security applies to old versions as well
--
CREATE TABLE tt_r (id int, owner text, secret text, valid_from date, valid_to date,
  sys_start timestamptz GENERATED ALWAYS AS ROW START,
  sys_end timestamptz GENERATED ALWAYS AS ROW END,
  PERIOD FOR valid_time (valid_from, valid_to),
  PERIOD FOR SYSTEM_TIME (sys_start, sys_end)) WITH SYSTEM VERSIONING;
INSERT INTO tt_r VALUES (1, 'regress_tt_user', 'mine', '2020-01-01', '2021-01-01'), (2, 'other', 'not mine', '2020-01-01', '2021-01-01');
UPDATE tt_r SET secret = secret || ' changed';
UPDATE tt_r SET owner = 'other' WHERE id = 1;
ALTER TABLE tt_r ENABLE ROW LEVEL SECURITY;
CREATE POLICY tt_pol ON tt_r FOR SELECT TO regress_tt_user USING (owner = current_user);
GRANT SELECT, SELECT HISTORY ON tt_r TO regress_tt_user;
SET ROLE regress_tt_user;
SELECT id, secret FROM tt_r;
SELECT id, secret FROM tt_r FOR SYSTEM_TIME ALL ORDER BY sys_start;
CREATE FUNCTION tt_leak(text) RETURNS bool COST 0.0000001 LANGUAGE plpgsql
  AS $$BEGIN RAISE NOTICE 'sees %', $1; RETURN true; END$$;
SELECT id, secret FROM tt_r FOR SYSTEM_TIME ALL WHERE tt_leak(secret) ORDER BY sys_start;
EXPLAIN (COSTS OFF) SELECT id FROM tt_r FOR SYSTEM_TIME AS OF '2020-01-01' WHERE tt_leak(secret);
RESET ROLE;
-- a policy sees the original values, not the clipped ones
ALTER POLICY tt_pol ON tt_r USING (valid_from = '2020-01-01');
SET ROLE regress_tt_user;
SELECT id, valid_from, valid_to FROM tt_r FOR SYSTEM_TIME AS OF now() FOR PORTION OF valid_time FROM '2020-05-01' TO '2022-01-01' ORDER BY id;
SELECT id, valid_from, valid_to FROM tt_r FOR PORTION OF valid_time FROM '2020-05-01' TO '2022-01-01' ORDER BY id;
RESET ROLE;
-- whole-row references, system columns, and subqueries in a policy
CREATE FUNCTION tt_ok(r tt_r) RETURNS bool LANGUAGE sql AS 'SELECT r.id = 1';
ALTER POLICY tt_pol ON tt_r USING (tt_ok(tt_r) AND tt_r IS NOT NULL AND tt_r.tableoid <> 0
  AND EXISTS (SELECT 1 FROM tt_v v WHERE v.id = tt_r.id AND tt_r.ctid IS NOT NULL AND tt_ok(tt_r)));
GRANT SELECT ON tt_v TO regress_tt_user;
SET ROLE regress_tt_user;
SELECT id, secret FROM tt_r FOR SYSTEM_TIME ALL ORDER BY sys_start;
SELECT r, r.tableoid::regclass FROM (SELECT t.tableoid, to_jsonb(t) - 'sys_start' - 'sys_end' AS r FROM tt_r FOR SYSTEM_TIME ALL t ORDER BY sys_start) r;
RESET ROLE;
DROP TABLE tt_r CASCADE;
DROP FUNCTION tt_leak;

--
-- Partitions share one history
--
CREATE TABLE tt_part (id int, k text, a text,
  sys_start timestamptz GENERATED ALWAYS AS ROW START,
  sys_end timestamptz GENERATED ALWAYS AS ROW END,
  PERIOD FOR SYSTEM_TIME (sys_start, sys_end)) PARTITION BY LIST (k);
CREATE TABLE tt_part_a PARTITION OF tt_part FOR VALUES IN ('a');
CREATE TABLE tt_part_b PARTITION OF tt_part FOR VALUES IN ('b') PARTITION BY RANGE (id);
-- columns in a different order
CREATE TABLE tt_part_b1 (a text, junk int, sys_start timestamptz GENERATED ALWAYS AS ROW START,
  sys_end timestamptz GENERATED ALWAYS AS ROW END, k text, id int, PERIOD FOR SYSTEM_TIME (sys_start, sys_end));
ALTER TABLE tt_part_b1 DROP COLUMN junk;
ALTER TABLE tt_part_b ATTACH PARTITION tt_part_b1 FOR VALUES FROM (1) TO (10);
CREATE TABLE tt_part_b2 PARTITION OF tt_part_b FOR VALUES FROM (10) TO (20);
ALTER TABLE tt_part SET SYSTEM VERSIONING;
INSERT INTO tt_part VALUES (1, 'a', 'old'), (2, 'b', 'old'), (12, 'b', 'old');
SELECT clock_timestamp() AS p1 \gset
UPDATE tt_part SET a = 'new';
UPDATE tt_part SET k = 'a' WHERE id = 2;
SELECT id, k, a, tableoid::regclass FROM tt_part ORDER BY id;
SELECT id, k, a, tableoid::regclass FROM tt_part FOR SYSTEM_TIME AS OF :'p1' ORDER BY id;
SELECT id, k, a FROM tt_part_a FOR SYSTEM_TIME AS OF :'p1' ORDER BY id;
SELECT id, k, a FROM tt_part_b FOR SYSTEM_TIME AS OF :'p1' ORDER BY id;
SELECT id, k, a FROM tt_part_b1 FOR SYSTEM_TIME AS OF :'p1' ORDER BY id;
SELECT id, k, a FROM tt_part_b1 FOR SYSTEM_TIME ALL ORDER BY id, sys_start;
SELECT to_jsonb(t) - 'sys_start' - 'sys_end' FROM tt_part_b1 FOR SYSTEM_TIME AS OF :'p1' t;
SELECT id FROM ONLY tt_part FOR SYSTEM_TIME AS OF now();
SET default_system_time = :'p1';
SELECT id, k, a FROM tt_part ORDER BY id;
SELECT id, k, a FROM tt_part_b ORDER BY id;
SELECT id FROM ONLY tt_part;
RESET default_system_time;
-- pruning works for the current rows
EXPLAIN (COSTS OFF) SELECT * FROM tt_part FOR SYSTEM_TIME AS OF '2020-01-01' WHERE k = 'a';
DROP TABLE tt_part;

--
-- Incomplete history
--
SELECT clock_timestamp() AS g0 \gset
ALTER TABLE tt_p SET SYSTEM VERSIONING SUSPEND;
SELECT clock_timestamp() AS g1 \gset
UPDATE tt_p SET a = 'gap' WHERE id = 1;
\set VERBOSITY terse
SELECT id, a FROM tt_p FOR SYSTEM_TIME AS OF :'g1' ORDER BY id;
ALTER TABLE tt_p SET SYSTEM VERSIONING RESUME;
SELECT clock_timestamp() AS g2 \gset
SELECT id, a FROM tt_p FOR SYSTEM_TIME AS OF :'g0' ORDER BY id;
SELECT id, a FROM tt_p FOR SYSTEM_TIME AS OF :'g1' ORDER BY id;
SELECT id, a FROM tt_p FOR SYSTEM_TIME AS OF :'g2' ORDER BY id;
SELECT id, a FROM tt_p FOR SYSTEM_TIME FROM :'g0' TO :'g2' ORDER BY id, sys_start;
SELECT id, a FROM tt_view FOR SYSTEM_TIME AS OF :'g0' ORDER BY id;
SELECT o.id FROM tt_p FOR SYSTEM_TIME AS OF :'g0' o JOIN tt_p n USING (id) ORDER BY id;
EXPLAIN (COSTS OFF) SELECT id FROM tt_p FOR SYSTEM_TIME AS OF '2020-01-01';
SET default_system_time = :'g0';
SELECT id, a FROM tt_p ORDER BY id;
RESET default_system_time;
-- a plan from before the gap notices it
PREPARE tt_gap AS SELECT count(*) FROM tt_p FOR SYSTEM_TIME AS OF :'g2';
SET plan_cache_mode = force_generic_plan;
EXECUTE tt_gap;
ALTER TABLE tt_p SET SYSTEM VERSIONING SUSPEND;
EXECUTE tt_gap;
ALTER TABLE tt_p SET SYSTEM VERSIONING RESUME;
RESET plan_cache_mode;
\set VERBOSITY default

DROP OWNED BY regress_tt_user;
DROP ROLE regress_tt_user;

\set VERBOSITY terse
DROP TABLE tt_i;
DROP FUNCTION tt_max, tt_sql, tt_body, tt_plpgsql;
DROP TABLE tt_p, tt_v CASCADE;
DROP TABLE tt_f, tt_f2, tt_copy;
