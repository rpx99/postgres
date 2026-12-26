--
-- OVERLAPPING PERIOD: temporal joins and temporal aggregation
--

CREATE SCHEMA overlapping_test;
SET search_path = overlapping_test, public;

--
-- Snapshot reducibility: on each day, the result must be the same as that of
-- the ordinary query on the rows that are valid on this day.
--
SELECT setseed(0.42);
CREATE TABLE ja (k int, v int, vt daterange);
CREATE TABLE jb (k int, v int, vt daterange);
CREATE FUNCTION rnd_period() RETURNS daterange LANGUAGE sql VOLATILE AS $$
  SELECT CASE WHEN r < 0.03 THEN daterange(d, NULL)
              WHEN r < 0.06 THEN daterange(NULL, d)
              WHEN r < 0.08 THEN 'empty'
              WHEN r < 0.10 THEN NULL
              ELSE daterange(d, d + 1 + floor(random() * 15)::int) END
  FROM (SELECT random() AS r, date '2026-01-01' + floor(random() * 60)::int AS d) s
$$;
-- both have overlapping rows, duplicates, null keys, and keys of their own
INSERT INTO ja SELECT nullif(floor(random() * 12)::int, 0), floor(random() * 3), rnd_period()
  FROM generate_series(1, 80);
INSERT INTO jb SELECT nullif(3 + floor(random() * 12)::int, 3), floor(random() * 3), rnd_period()
  FROM generate_series(1, 80);
INSERT INTO ja SELECT * FROM ja LIMIT 10;
INSERT INTO jb SELECT * FROM jb LIMIT 10;
CREATE TABLE days AS SELECT date '2025-12-20' + g AS d FROM generate_series(0, 100) g;

-- Compare a query with a column vt to one with a column d
CREATE FUNCTION chk(temporal text, daily text)
RETURNS TABLE (has_rows bool, missing bigint, surplus bigint) LANGUAGE plpgsql AS $$
BEGIN
  temporal := format('SELECT (to_jsonb(t) - ''vt'') || jsonb_build_object(''d'', d) AS r
                      FROM (%s) t JOIN days ON t.vt @> d', temporal);
  daily := format('SELECT to_jsonb(t) AS r FROM (%s) t', daily);
  RETURN QUERY EXECUTE format('SELECT (SELECT count(*) > 0 FROM (%2$s) x),
     (SELECT count(*) FROM ((%2$s) EXCEPT ALL (%1$s)) x),
     (SELECT count(*) FROM ((%1$s) EXCEPT ALL (%2$s)) x)', temporal, daily);
END $$;

SELECT * FROM chk(
  'SELECT a.k, a.v AS av, b.v AS bv, p AS vt FROM ja a JOIN jb b ON a.k = b.k OVERLAPPING PERIOD (a.vt, b.vt) AS p',
  'SELECT a.k, a.v AS av, b.v AS bv, d FROM days JOIN ja a ON a.vt @> d JOIN jb b ON a.k = b.k AND b.vt @> d');
SELECT * FROM chk(
  'SELECT a.k, a.v AS av, b.k AS bk, b.v AS bv, p AS vt FROM ja a LEFT JOIN jb b ON a.k = b.k OVERLAPPING PERIOD (a.vt, b.vt) AS p',
  'SELECT a.k, a.v AS av, b.k AS bk, b.v AS bv, d FROM days JOIN ja a ON a.vt @> d LEFT JOIN jb b ON a.k = b.k AND b.vt @> d');
SELECT * FROM chk(
  'SELECT a.k, a.v AS av, b.k AS bk, b.v AS bv, p AS vt FROM ja a RIGHT JOIN jb b ON a.k = b.k OVERLAPPING PERIOD (a.vt, b.vt) AS p',
  'SELECT a.k, a.v AS av, b.k AS bk, b.v AS bv, d FROM days JOIN jb b ON b.vt @> d LEFT JOIN ja a ON a.k = b.k AND a.vt @> d');
SELECT * FROM chk(
  'SELECT a.k, a.v AS av, b.k AS bk, b.v AS bv, p AS vt FROM ja a FULL JOIN jb b ON a.k = b.k OVERLAPPING PERIOD (a.vt, b.vt) AS p',
  'SELECT x.*, d FROM days CROSS JOIN LATERAL (SELECT a.k, a.v AS av, b.k AS bk, b.v AS bv FROM
     (SELECT * FROM ja WHERE vt @> d) a FULL JOIN (SELECT * FROM jb WHERE vt @> d) b ON a.k = b.k) x');
SELECT * FROM chk(
  'SELECT a.k, a.v AS av, p AS vt FROM ja a LEFT SEMI JOIN jb b ON a.k = b.k OVERLAPPING PERIOD (a.vt, b.vt) AS p',
  'SELECT a.k, a.v AS av, d FROM days JOIN ja a ON a.vt @> d WHERE EXISTS (SELECT FROM jb b WHERE a.k = b.k AND b.vt @> d)');
SELECT * FROM chk(
  'SELECT a.k, a.v AS av, p AS vt FROM ja a LEFT ANTI JOIN jb b ON a.k = b.k OVERLAPPING PERIOD (a.vt, b.vt) AS p',
  'SELECT a.k, a.v AS av, d FROM days JOIN ja a ON a.vt @> d WHERE NOT EXISTS (SELECT FROM jb b WHERE a.k = b.k AND b.vt @> d)');

-- conditions that aren't equalities, or concern only one side
SELECT * FROM chk(
  'SELECT a.k, a.v AS av, b.k AS bk, b.v AS bv, p AS vt FROM ja a LEFT JOIN jb b ON a.k < b.k AND a.v = 1 AND b.v > 0 OVERLAPPING PERIOD (a.vt, b.vt) AS p',
  'SELECT a.k, a.v AS av, b.k AS bk, b.v AS bv, d FROM days JOIN ja a ON a.vt @> d LEFT JOIN jb b ON a.k < b.k AND a.v = 1 AND b.v > 0 AND b.vt @> d');
SELECT * FROM chk(
  'SELECT a.k, a.v AS av, b.k AS bk, b.v AS bv, p AS vt FROM ja a FULL JOIN jb b ON a.k = b.k AND a.v = 1 AND b.v > 0 OVERLAPPING PERIOD (a.vt, b.vt) AS p',
  'SELECT x.*, d FROM days CROSS JOIN LATERAL (SELECT a.k, a.v AS av, b.k AS bk, b.v AS bv FROM
     (SELECT * FROM ja WHERE vt @> d) a FULL JOIN (SELECT * FROM jb WHERE vt @> d) b ON a.k = b.k AND a.v = 1 AND b.v > 0) x');

-- USING
SELECT * FROM chk(
  'SELECT k, a.v AS av, b.v AS bv, p AS vt FROM ja a RIGHT JOIN jb b USING (k) OVERLAPPING PERIOD (a.vt, b.vt) AS p',
  'SELECT b.k, a.v AS av, b.v AS bv, d FROM days JOIN jb b ON b.vt @> d LEFT JOIN ja a ON a.k = b.k AND a.vt @> d');
SELECT * FROM chk(
  'SELECT k, a.v AS av, b.v AS bv, p AS vt FROM ja a FULL JOIN jb b USING (k) OVERLAPPING PERIOD (a.vt, b.vt) AS p',
  'SELECT x.*, d FROM days CROSS JOIN LATERAL (SELECT k, a.v AS av, b.v AS bv FROM
     (SELECT * FROM ja WHERE vt @> d) a FULL JOIN (SELECT * FROM jb WHERE vt @> d) b USING (k)) x');

-- more than one join
SELECT * FROM chk(
  'SELECT a.k, a.v AS av, b.v AS bv, c.v AS cv, p2 AS vt FROM ja a
     LEFT JOIN jb b ON a.k = b.k OVERLAPPING PERIOD (a.vt, b.vt) AS p1
     LEFT JOIN jb c ON a.k = c.k AND c.v <> b.v OVERLAPPING PERIOD (p1, c.vt) AS p2',
  'SELECT a.k, a.v AS av, b.v AS bv, c.v AS cv, d FROM days JOIN ja a ON a.vt @> d
     LEFT JOIN jb b ON a.k = b.k AND b.vt @> d LEFT JOIN jb c ON a.k = c.k AND c.v <> b.v AND c.vt @> d');
SELECT * FROM chk(
  'SELECT a.k, a.v AS av, b.v AS bv, c.v AS cv, p2 AS vt FROM ja a
     LEFT JOIN (jb b JOIN jb c ON b.k = c.k AND b.v < c.v OVERLAPPING PERIOD (b.vt, c.vt) AS p1)
       ON a.k = b.k OVERLAPPING PERIOD (p1, a.vt) AS p2',
  'SELECT a.k, a.v AS av, b.v AS bv, c.v AS cv, d FROM days JOIN ja a ON a.vt @> d
     LEFT JOIN (jb b JOIN jb c ON b.k = c.k AND b.v < c.v) ON a.k = b.k AND b.vt @> d AND c.vt @> d');
SELECT * FROM chk(
  'SELECT k, a.v AS av, b.v AS bv, c.v AS cv, p2 AS vt FROM ja a
     FULL JOIN jb b USING (k) OVERLAPPING PERIOD (a.vt, b.vt) AS p1
     FULL JOIN (SELECT k + 5 AS k, v, vt FROM ja) c USING (k) OVERLAPPING PERIOD (p1, c.vt) AS p2',
  'SELECT x.*, d FROM days CROSS JOIN LATERAL (SELECT k, a.v AS av, b.v AS bv, c.v AS cv FROM
     (SELECT * FROM ja WHERE vt @> d) a FULL JOIN (SELECT * FROM jb WHERE vt @> d) b USING (k)
      FULL JOIN (SELECT k + 5 AS k, v FROM ja WHERE vt @> d) c USING (k)) x');
SELECT * FROM chk(
  'SELECT a.k, a.v AS av, p2 AS vt FROM ja a
     LEFT SEMI JOIN jb b ON a.k = b.k OVERLAPPING PERIOD (a.vt, b.vt) AS p1
     LEFT ANTI JOIN jb b ON a.k = b.k AND b.v = 0 OVERLAPPING PERIOD (p1, b.vt) AS p2',
  'SELECT a.k, a.v AS av, d FROM days JOIN ja a ON a.vt @> d
     WHERE EXISTS (SELECT FROM jb b WHERE a.k = b.k AND b.vt @> d)
       AND NOT EXISTS (SELECT FROM jb b WHERE a.k = b.k AND b.v = 0 AND b.vt @> d)');

-- aggregation
SELECT * FROM chk(
  'SELECT k, p AS vt, count(*) AS n, sum(v) AS s FROM ja GROUP BY k, OVERLAPPING PERIOD vt AS p',
  'SELECT k, d, count(*) AS n, sum(v) AS s FROM days JOIN ja ON vt @> d GROUP BY k, d');
SELECT * FROM chk(
  'SELECT k, v % 2 AS m, p AS vt, count(DISTINCT v) AS n, count(*) FILTER (WHERE v = 0) AS f, array_agg(v ORDER BY v DESC) AS s
     FROM ja WHERE k > 2 GROUP BY k, v % 2, OVERLAPPING PERIOD vt AS p HAVING count(*) > 1',
  'SELECT k, v % 2 AS m, d, count(DISTINCT v) AS n, count(*) FILTER (WHERE v = 0) AS f, array_agg(v ORDER BY v DESC) AS s
     FROM days JOIN ja ON vt @> d WHERE k > 2 GROUP BY k, v % 2, d HAVING count(*) > 1');
-- without other grouping, there are sections without rows
SELECT * FROM chk(
  'SELECT p AS vt, count(*) AS n, count(*) FILTER (WHERE v = 0) AS f, sum(v) AS s FROM ja WHERE k = 7 GROUP BY OVERLAPPING PERIOD vt AS p',
  'SELECT d, count(a) AS n, count(a) FILTER (WHERE v = 0) AS f, sum(v) AS s
     FROM days LEFT JOIN (SELECT * FROM ja WHERE k = 7) a ON vt @> d
     WHERE d >= (SELECT min(lower(vt)) FROM ja WHERE k = 7 AND NOT isempty(vt))
       AND d < (SELECT max(upper(vt)) FROM ja WHERE k = 7 AND NOT isempty(vt)) GROUP BY d');
-- a join, then an aggregation
SELECT * FROM chk(
  'SELECT a.k, p2 AS vt, count(*) AS n, count(b.v) AS m FROM ja a LEFT JOIN jb b ON a.k = b.k OVERLAPPING PERIOD (a.vt, b.vt) AS p1
     GROUP BY a.k, OVERLAPPING PERIOD p1 AS p2',
  'SELECT a.k, d, count(*) AS n, count(b.v) AS m FROM days JOIN ja a ON a.vt @> d LEFT JOIN jb b ON a.k = b.k AND b.vt @> d GROUP BY a.k, d');
-- sections must be as long as possible: a new one begins only at a boundary
SELECT count(*) FROM (SELECT k, p FROM ja GROUP BY k, OVERLAPPING PERIOD vt AS p) s
  WHERE NOT lower_inf(p) AND NOT EXISTS (SELECT FROM ja WHERE ja.k IS NOT DISTINCT FROM s.k
                                         AND lower(p) IN (lower(vt), upper(vt)));

-- partitioned tables, and inputs that are too large to be duplicated
CREATE TABLE jp (LIKE ja) PARTITION BY LIST (k);
CREATE TABLE jp1 PARTITION OF jp FOR VALUES IN (1, 2, 3, 4, 5, 6);
CREATE TABLE jp2 PARTITION OF jp DEFAULT;
INSERT INTO jp SELECT * FROM ja;
SELECT * FROM chk(
  'SELECT k, a.v AS av, b.v AS bv, c.v AS cv, e.v AS ev, p3 AS vt FROM jp a
     FULL JOIN (SELECT * FROM jb WHERE v = 0) b USING (k) OVERLAPPING PERIOD (a.vt, b.vt) AS p1
     FULL JOIN (SELECT * FROM jp WHERE v = 1) c USING (k) OVERLAPPING PERIOD (p1, c.vt) AS p2
     FULL JOIN (SELECT * FROM jb WHERE v = 2) e USING (k) OVERLAPPING PERIOD (p2, e.vt) AS p3',
  'SELECT x.*, d FROM days CROSS JOIN LATERAL (SELECT k, a.v AS av, b.v AS bv, c.v AS cv, e.v AS ev
     FROM (SELECT * FROM jp WHERE vt @> d) a
     FULL JOIN (SELECT * FROM jb WHERE v = 0 AND vt @> d) b USING (k)
     FULL JOIN (SELECT * FROM jp WHERE v = 1 AND vt @> d) c USING (k)
     FULL JOIN (SELECT * FROM jb WHERE v = 2 AND vt @> d) e USING (k)) x');
SELECT * FROM chk(
  'SELECT k, p AS vt, count(*) AS n FROM jp GROUP BY k, OVERLAPPING PERIOD vt AS p',
  'SELECT k, d, count(*) AS n FROM days JOIN jp ON vt @> d GROUP BY k, d');

--
-- Small examples
--
CREATE TABLE contracts (
  id int PRIMARY KEY, customer_id int NOT NULL, rate int, valid_from date, valid_to date,
  PERIOD FOR valid_time (valid_from, valid_to));
CREATE TABLE ratings (
  customer_id int NOT NULL, rating text, valid_from date, valid_to date,
  PERIOD FOR valid_time (valid_from, valid_to));
INSERT INTO contracts VALUES
  (1, 1, 100, '2026-01-01', '2026-07-01'), (2, 1, 50, '2026-04-01', '2026-10-01'), (3, 2, 70, '2026-01-01', 'infinity');
INSERT INTO ratings VALUES
  (1, 'A', '2026-02-01', '2026-05-01'), (1, 'B', '2026-05-01', '2026-06-01'), (3, 'C', '2026-01-01', '2026-03-01');

SELECT c.id, r.rating, vt FROM contracts c JOIN ratings r ON r.customer_id = c.customer_id
  OVERLAPPING PERIOD (c.valid_time, r.valid_time) AS vt ORDER BY id, vt;
SELECT c.id, r.rating, vt FROM contracts c LEFT JOIN ratings r ON r.customer_id = c.customer_id
  OVERLAPPING PERIOD (c.valid_time, r.valid_time) AS vt ORDER BY id, vt;
-- the order of the periods doesn't matter, and "*" includes the result
SELECT * FROM contracts c FULL JOIN ratings r USING (customer_id)
  OVERLAPPING PERIOD (r.valid_time, c.valid_time) AS vt ORDER BY id, vt;
SELECT * FROM contracts c LEFT ANTI JOIN ratings r USING (customer_id)
  OVERLAPPING PERIOD (c.valid_time, r.valid_time) AS vt ORDER BY id, vt;
SELECT customer_id, vt, sum(rate) FROM contracts
  GROUP BY customer_id, OVERLAPPING PERIOD valid_time AS vt ORDER BY customer_id, vt;
SELECT vt, count(*), sum(rate), sum(rate) * (upper(vt) - lower(vt)) AS weighted FROM contracts WHERE id < 3
  GROUP BY OVERLAPPING PERIOD valid_time AS vt ORDER BY vt;

-- sections without rows
CREATE TABLE duty (person text, during daterange);
SELECT vt, count(*) FROM duty GROUP BY OVERLAPPING PERIOD during AS vt;
INSERT INTO duty VALUES ('Ann', '[2026-01-01,2026-01-05)'), ('Bob', '[2026-01-03,2026-01-06)'), ('Eve', '[2026-01-10,2026-01-12)');
SELECT vt, count(*), count(person), string_agg(person, ',' ORDER BY person), max(person) FILTER (WHERE person > 'B') FROM duty
  GROUP BY OVERLAPPING PERIOD during AS vt ORDER BY vt;
-- but only between the first and the last boundary, unless there's a row
INSERT INTO duty VALUES ('Joe', '[2026-02-01,)');
SELECT vt, count(*) FROM duty GROUP BY OVERLAPPING PERIOD during AS vt ORDER BY vt;
SELECT vt, count(*) FROM duty GROUP BY OVERLAPPING PERIOD during AS vt HAVING count(*) = 0 ORDER BY vt;
SELECT person, vt, count(*) FROM duty GROUP BY person, OVERLAPPING PERIOD during AS vt ORDER BY person;
-- no aggregate function, and one in a subquery
SELECT vt FROM duty GROUP BY OVERLAPPING PERIOD during AS vt ORDER BY vt LIMIT 2;
SELECT vt, (SELECT count(duty.person)) AS outer_agg, (SELECT count(*) FROM days WHERE d <@ vt) FROM duty
  GROUP BY OVERLAPPING PERIOD during AS vt ORDER BY vt LIMIT 4;
SELECT vt, count(*), sum(count(*)) OVER (ORDER BY vt) FROM duty GROUP BY OVERLAPPING PERIOD during AS vt ORDER BY vt;
-- columns that depend on the primary key
SELECT id, rate, vt FROM contracts GROUP BY id, OVERLAPPING PERIOD valid_time AS vt ORDER BY id;

-- other range types, with any kind of bounds
CREATE TABLE nr (k money, r numrange);
INSERT INTO nr VALUES (1, '[1,3]'), (1, '(2,3)'), (1, '[3,3]'), (1, '(3,5]'), (2, '(,)'), (NULL, '(1,2)'), (NULL, '[2,2]');
SELECT k::numeric, p, count(*) FROM nr GROUP BY k, OVERLAPPING PERIOD r AS p ORDER BY nr.k, p;
SELECT p, count(*) FROM nr WHERE k = 1::money GROUP BY OVERLAPPING PERIOD r AS p ORDER BY p;
SELECT x.r, y.r, p FROM nr x LEFT JOIN nr y ON x.k = y.k AND y.r <> x.r OVERLAPPING PERIOD (x.r, y.r) AS p
  WHERE x.k = 1::money ORDER BY x.r, p, y.r;
CREATE DOMAIN drange AS daterange CHECK (lower(VALUE) IS NOT NULL);
CREATE TABLE dom (k varchar(10) NOT NULL, r drange);
INSERT INTO dom VALUES ('a', '[2026-01-01,2026-01-10)'), ('b', '[2026-01-05,2026-01-20)');
SELECT d.k, u.person, p FROM dom d LEFT JOIN duty u ON true OVERLAPPING PERIOD (d.r, u.during) AS p ORDER BY 1, 3, 2;
SELECT k, p, count(*) FROM dom GROUP BY k, OVERLAPPING PERIOD r AS p ORDER BY k;

--
-- Names
--
-- none of these words is reserved
CREATE TABLE semi (overlapping int, anti daterange, semi daterange);
INSERT INTO semi VALUES (1, '[2026-01-01,2026-01-03)', '[2026-01-02,2026-01-05)');
SELECT overlapping, anti.semi FROM semi anti;
SELECT anti FROM semi semi JOIN semi overlapping USING (overlapping, anti);
SELECT overlapping FROM semi GROUP BY overlapping;
SELECT semi.overlapping, overlapping.overlapping, anti FROM semi LEFT SEMI JOIN semi overlapping
  ON semi.overlapping = overlapping.overlapping OVERLAPPING PERIOD (semi.anti, overlapping.semi) AS vt;	-- error
SELECT semi.overlapping, anti, semi FROM semi LEFT SEMI JOIN semi overlapping
  ON semi.overlapping = overlapping.overlapping OVERLAPPING PERIOD (semi.anti, overlapping.semi) AS semi;	-- error
SELECT semi.overlapping, overlapping, anti, vt FROM semi LEFT SEMI JOIN semi overlapping
  ON semi.overlapping = overlapping.overlapping OVERLAPPING PERIOD (semi.anti, overlapping.semi) AS vt;
DROP TABLE semi;
-- the result can hide or be hidden
SELECT vt FROM ja a JOIN jb b ON a.k = b.k OVERLAPPING PERIOD (a.vt, b.vt) AS vt;	-- error
SELECT vt, count(*) FROM ja GROUP BY OVERLAPPING PERIOD vt AS vt;	-- error
SELECT vt, count(*) FROM contracts WHERE vt IS NOT NULL GROUP BY OVERLAPPING PERIOD valid_time AS vt;	-- error
SELECT j.id, j.vt FROM (contracts c JOIN ratings r USING (customer_id) OVERLAPPING PERIOD (c.valid_time, r.valid_time) AS vt) j ORDER BY 1, 2;
SELECT c.id FROM (contracts c JOIN ratings r USING (customer_id) OVERLAPPING PERIOD (c.valid_time, r.valid_time) AS vt) j;	-- error
SELECT u.customer_id FROM contracts c JOIN ratings r USING (customer_id) AS u OVERLAPPING PERIOD (c.valid_time, r.valid_time) AS vt ORDER BY 1 LIMIT 1;
-- use the result as a join column
SELECT p, u.person FROM contracts c JOIN ratings r USING (customer_id) OVERLAPPING PERIOD (c.valid_time, r.valid_time) AS p
  JOIN (VALUES (daterange '[2026-04-01,2026-05-01)', 'x')) u(p, person) USING (p);

--
-- Errors
--
SELECT * FROM ja a LEFT SEMI JOIN jb b ON a.k = b.k;
SELECT * FROM ja a NATURAL LEFT ANTI JOIN jb b;
SELECT 1 FROM ja a JOIN jb b ON a.k = b.k OVERLAPPING PERIOD (a.vt, a.vt) AS p;
SELECT 1 FROM ja a JOIN jb b ON a.k = b.k OVERLAPPING PERIOD (a.vt, b.nope) AS p;
SELECT 1 FROM ja a JOIN jb b ON a.k = b.k OVERLAPPING PERIOD (a.vt, vt) AS p;
SELECT 1 FROM ja a JOIN jb b ON a.k = b.k OVERLAPPING PERIOD (a.vt, b.v) AS p;
SELECT 1 FROM ja a JOIN jb b ON a.k = b.k OVERLAPPING PERIOD (a.vt, b.system_time) AS p;
SELECT 1 FROM ja a JOIN nr b ON true OVERLAPPING PERIOD (a.vt, b.r) AS p;
SELECT 1 FROM ja a JOIN jb b ON a.k = b.k AND random() < 0.5 OVERLAPPING PERIOD (a.vt, b.vt) AS p;
SELECT (SELECT count(*) FROM jb JOIN jb b ON true OVERLAPPING PERIOD (ja.vt, b.vt) AS p) FROM ja;
SELECT 1 FROM (SELECT datemultirange(vt) AS m FROM ja) a JOIN jb b ON true OVERLAPPING PERIOD (a.m, b.vt) AS p;
SELECT b.v FROM ja a LEFT SEMI JOIN jb b ON a.k = b.k OVERLAPPING PERIOD (a.vt, b.vt) AS p;
SELECT count(*) FROM ja GROUP BY OVERLAPPING PERIOD v AS p;
SELECT count(*) FROM ja GROUP BY OVERLAPPING PERIOD vt AS p, OVERLAPPING PERIOD vt AS q;
SELECT count(*) FROM ja GROUP BY ROLLUP (k), OVERLAPPING PERIOD vt AS p;
SELECT count(*) FROM ja GROUP BY GROUPING SETS ((k, v), (k)), OVERLAPPING PERIOD vt AS p;
SELECT count(*) FROM ja GROUP BY GROUPING SETS ((OVERLAPPING PERIOD vt AS p));
SELECT k, vt, count(*) FROM ja GROUP BY k, OVERLAPPING PERIOD ja.vt AS p;
SELECT count(*) FROM (SELECT '1'::xid AS x, vt FROM ja) s GROUP BY x, OVERLAPPING PERIOD vt AS p;
WITH RECURSIVE x AS (SELECT 1 AS k, vt FROM ja UNION
  SELECT x.k, p FROM jb b LEFT JOIN x ON b.k = x.k OVERLAPPING PERIOD (b.vt, x.vt) AS p) SELECT * FROM x;
WITH RECURSIVE x AS (SELECT 1 AS k, vt FROM ja UNION
  SELECT x.k, p FROM x LEFT ANTI JOIN x y ON y.k = x.k OVERLAPPING PERIOD (x.vt, y.vt) AS p) SELECT * FROM x;
WITH RECURSIVE x AS (SELECT 1 AS k, vt FROM ja UNION
  SELECT k, p FROM x GROUP BY k, OVERLAPPING PERIOD vt AS p) SELECT * FROM x;
-- this works, since x is the side that is always kept
WITH RECURSIVE x AS (SELECT 1 AS k, daterange '[2026-01-01,2026-01-20)' AS vt UNION
  SELECT x.k + 1, p FROM x LEFT ANTI JOIN duty ON person < 'E' OVERLAPPING PERIOD (x.vt, during) AS p WHERE x.k < 3) SELECT * FROM x;

--
-- Volatile inputs are evaluated once
--
CREATE SEQUENCE s;
SELECT count(DISTINCT n), min(n), max(n) FROM
  (SELECT daterange '(,)' AS z) x LEFT JOIN (SELECT nextval('s') AS n, during FROM duty) y ON true
  OVERLAPPING PERIOD (z, y.during) AS p;
SELECT count(DISTINCT n), min(n), max(n) FROM
  (SELECT daterange '(,)' AS z) x FULL JOIN (SELECT nextval('s') AS n, during FROM duty) y ON true
  OVERLAPPING PERIOD (z, y.during) AS p;
SELECT count(*) FROM
  (SELECT daterange '(,)' AS z) x LEFT SEMI JOIN (SELECT nextval('s') AS n, during FROM duty) y ON true
  OVERLAPPING PERIOD (z, y.during) AS p;
SELECT n, count(*) FROM (SELECT nextval('s') AS n, during FROM duty) y GROUP BY n, OVERLAPPING PERIOD during AS p ORDER BY n;
SELECT currval('s');
WITH overlapping AS (SELECT 1 AS one)
SELECT count(*) = (SELECT one FROM overlapping) FROM (SELECT during FROM duty WHERE random() >= 0) y
  GROUP BY OVERLAPPING PERIOD during AS p ORDER BY p LIMIT 1;
SELECT count(*) FROM (SELECT * FROM duty TABLESAMPLE BERNOULLI (100)) x
  FULL JOIN duty y TABLESAMPLE SYSTEM (100) ON x.person = y.person OVERLAPPING PERIOD (x.during, y.during) AS p;

--
-- Views
--
CREATE VIEW v_join AS SELECT c.id, r.rating, vt FROM contracts c LEFT JOIN ratings r ON r.customer_id = c.customer_id
  OVERLAPPING PERIOD (c.valid_time, r.valid_time) AS vt;
CREATE VIEW v_all AS SELECT x, id, rating, person, vt, vt2 FROM (contracts c FULL JOIN ratings r USING (customer_id)
  OVERLAPPING PERIOD (c.valid_time, r.valid_time) AS vt) j (x) LEFT JOIN duty ON x = 1 OVERLAPPING PERIOD (vt, during) AS vt2;
CREATE VIEW v_anti AS SELECT * FROM (duty JOIN duty d USING (person) OVERLAPPING PERIOD (duty.during, d.during) AS vt) j (x, y, z)
  LEFT ANTI JOIN contracts USING (vt) OVERLAPPING PERIOD (vt, valid_time) AS vt2;	-- error
CREATE VIEW v_anti AS SELECT * FROM (duty JOIN duty d USING (person) OVERLAPPING PERIOD (duty.during, d.during) AS vt) j (x, y, z)
  LEFT ANTI JOIN contracts ON x < 'B' OVERLAPPING PERIOD (vt, valid_time) AS vt2;
CREATE VIEW v_semi AS SELECT customer_id, vt FROM contracts LEFT SEMI JOIN ratings r USING (customer_id) AS u
  OVERLAPPING PERIOD (contracts.valid_time, r.valid_time) AS vt RIGHT JOIN duty ON true OVERLAPPING PERIOD (vt, duty.during) AS p;
CREATE VIEW v_group AS SELECT customer_id + 1 AS c, vt, sum(rate), upper(vt) FROM contracts
  GROUP BY customer_id + 1, OVERLAPPING PERIOD valid_time AS vt HAVING upper(vt) > '2026-01-01' ORDER BY vt;
CREATE VIEW v_both AS SELECT vt, vt2, count(*), (SELECT min(d) FROM days WHERE d <@ vt2) AS first
  FROM contracts c JOIN ratings r ON true OVERLAPPING PERIOD (c.valid_time, r.valid_time) AS vt
  GROUP BY vt, OVERLAPPING PERIOD vt AS vt2;
CREATE FUNCTION f_atomic(int) RETURNS bigint BEGIN ATOMIC
  SELECT count(*) FROM contracts c LEFT JOIN ratings r USING (customer_id) OVERLAPPING PERIOD (c.valid_time, r.valid_time) AS vt WHERE c.id = $1;
END;
SELECT pg_get_viewdef('v_join');
SELECT pg_get_viewdef('v_join', true);
SELECT pg_get_viewdef('v_all');
SELECT pg_get_viewdef('v_anti');
SELECT pg_get_viewdef('v_semi');
SELECT pg_get_viewdef('v_group');
SELECT pg_get_viewdef('v_both', true);
SELECT pg_get_functiondef('f_atomic'::regproc);
SELECT * FROM v_join WHERE id = 1 ORDER BY vt;
SELECT f_atomic(1);

-- the definition remains valid, and the same, if columns are added or renamed
CREATE FUNCTION recreate(views text[]) RETURNS SETOF text LANGUAGE plpgsql AS $$
DECLARE v text; def text; before jsonb; after jsonb;
BEGIN
  FOREACH v IN ARRAY views LOOP
    def := pg_get_viewdef(v::regclass);
    EXECUTE format('SELECT jsonb_agg(to_jsonb(x) ORDER BY x) FROM %I x', v) INTO before;
    EXECUTE format('CREATE OR REPLACE VIEW %I AS %s', v, def);
    EXECUTE format('SELECT jsonb_agg(to_jsonb(x) ORDER BY x) FROM %I x', v) INTO after;
    RETURN NEXT format('%s: %s, %s', v, before = after, def = pg_get_viewdef(v::regclass));
  END LOOP;
END $$;
SELECT recreate('{v_join,v_all,v_anti,v_semi,v_group,v_both}');
ALTER TABLE ratings ADD COLUMN vt text DEFAULT 'x';
ALTER TABLE ratings RENAME COLUMN customer_id TO vt2;
ALTER TABLE contracts ADD COLUMN p int DEFAULT 1;
ALTER TABLE duty ADD COLUMN vt2 int DEFAULT 1;
ALTER TABLE days ADD COLUMN vt2 int DEFAULT 1;
SELECT recreate('{v_join,v_all,v_anti,v_semi,v_group}');
SELECT pg_get_viewdef('v_all');
ALTER TABLE days DROP COLUMN vt2;
ALTER TABLE ratings DROP COLUMN vt;
ALTER TABLE ratings RENAME COLUMN vt2 TO customer_id;
ALTER TABLE contracts DROP COLUMN p;
ALTER TABLE duty DROP COLUMN vt2;
SELECT recreate('{v_join,v_all,v_anti,v_semi,v_group,v_both}');
-- dependencies
ALTER TABLE ratings DROP COLUMN valid_from;	-- error
ALTER TABLE ratings DROP PERIOD FOR valid_time;	-- error
SELECT is_insertable_into FROM information_schema.tables WHERE table_schema = 'overlapping_test' AND table_name = 'v_join';

-- a view as input
SELECT a.id, a.vt * NULL IS NULL, b.c, p FROM v_join a LEFT JOIN v_group b ON a.id = b.c OVERLAPPING PERIOD (a.vt, b.vt) AS p ORDER BY 1, 4;

--
-- In other places
--
-- LATERAL, whole rows, system columns, parameters
SELECT c.id, r, (r).rating, c.tableoid::regclass, c.ctid IS NOT NULL AS ctid, vt FROM contracts c
  LEFT JOIN LATERAL (SELECT *, valid_time FROM ratings WHERE ratings.customer_id = c.customer_id) r ON true
  OVERLAPPING PERIOD (c.valid_time, r.valid_time) AS vt WHERE c.id = 1 ORDER BY vt;
SELECT c, r, r.tableoid::regclass, vt FROM contracts c FULL JOIN ratings r ON c.customer_id = r.customer_id
  OVERLAPPING PERIOD (c.valid_time, r.valid_time) AS vt ORDER BY vt, c.id;
SELECT d, s.* FROM days CROSS JOIN LATERAL (SELECT c.id, r.rating FROM contracts c FULL JOIN ratings r
  ON c.customer_id = r.customer_id AND r.valid_from < d OVERLAPPING PERIOD (c.valid_time, r.valid_time) AS vt WHERE vt @> d) s
  WHERE d IN ('2026-01-31', '2026-02-02') ORDER BY 1, 2, 3;
SELECT j FROM (contracts c JOIN ratings r USING (customer_id) OVERLAPPING PERIOD (c.valid_time, r.valid_time) AS vt) j ORDER BY j LIMIT 2;
SELECT d, (SELECT string_agg(vt || ':' || n, ' ' ORDER BY vt) FROM (SELECT vt, count(*) AS n FROM duty WHERE lower(during) < d
  GROUP BY OVERLAPPING PERIOD during AS vt) s) FROM days WHERE d IN ('2026-01-01', '2026-01-02', '2026-01-11') ORDER BY d;
PREPARE q (int) AS SELECT vt, count(*) FROM contracts c LEFT JOIN ratings r ON r.customer_id = c.customer_id AND c.id = $1
  OVERLAPPING PERIOD (c.valid_time, r.valid_time) AS p WHERE c.customer_id = $1 GROUP BY OVERLAPPING PERIOD p AS vt ORDER BY vt;
SET plan_cache_mode = force_generic_plan;
EXECUTE q(1);
EXECUTE q(1);
RESET plan_cache_mode;
-- outer joins around a temporal join
SELECT x.id, c.id, r.rating, vt FROM (VALUES (1), (9)) x(id) LEFT JOIN (contracts c LEFT JOIN ratings r
  ON r.customer_id = c.customer_id OVERLAPPING PERIOD (c.valid_time, r.valid_time) AS vt) ON x.id = c.id ORDER BY 1, vt;
SELECT x.id, c.id, r.rating, vt, vt IS NULL AS n FROM (contracts c RIGHT JOIN ratings r
  ON r.customer_id = c.customer_id OVERLAPPING PERIOD (c.valid_time, r.valid_time) AS vt) FULL JOIN (VALUES (1), (9)) x(id) ON x.id = c.id ORDER BY 1, 2, vt;
-- data-modifying statements
CREATE TABLE target (LIKE contracts INCLUDING DEFAULTS);
ALTER TABLE target ADD COLUMN rating text;
WITH ins AS (INSERT INTO target SELECT id, customer_id, rate, valid_from, valid_to FROM contracts RETURNING *)
  SELECT ins.id, person, p FROM (SELECT *, daterange(valid_from, valid_to) AS vt FROM ins) ins
    LEFT JOIN duty ON ins.id = 1 OVERLAPPING PERIOD (vt, during) AS p ORDER BY 1, 3, 2;
WITH u AS (UPDATE target t SET rating = r.rating, rate = -1 FROM contracts c LEFT JOIN ratings r ON r.customer_id = c.customer_id
  OVERLAPPING PERIOD (c.valid_time, r.valid_time) AS vt WHERE c.id = t.id AND vt @> date '2026-03-01' RETURNING t.id, t.rating, r.rating AS source, vt)
  SELECT * FROM u ORDER BY id;
WITH m AS (MERGE INTO target t USING (contracts c LEFT JOIN ratings r ON r.customer_id = c.customer_id
  OVERLAPPING PERIOD (c.valid_time, r.valid_time) AS vt) ON c.id = t.id AND vt @> date '2026-05-05'
  WHEN MATCHED THEN UPDATE SET rating = r.rating WHEN NOT MATCHED THEN DO NOTHING RETURNING t.id, t.rating, vt)
  SELECT * FROM m ORDER BY id;
DELETE FROM target t USING contracts c LEFT ANTI JOIN ratings r ON r.customer_id = c.customer_id
  OVERLAPPING PERIOD (c.valid_time, r.valid_time) AS vt WHERE c.id = t.id AND vt @> date '2026-05-05' RETURNING t.id, vt;
-- row locks
BEGIN;
SELECT c.id, vt FROM contracts c JOIN ratings r ON r.customer_id = c.customer_id
  OVERLAPPING PERIOD (c.valid_time, r.valid_time) AS vt ORDER BY 1, 2 LIMIT 1 FOR UPDATE;
SELECT c.id, vt FROM contracts c LEFT JOIN ratings r ON r.customer_id = c.customer_id
  OVERLAPPING PERIOD (c.valid_time, r.valid_time) AS vt ORDER BY 1, 2 LIMIT 1 FOR UPDATE OF c;
SELECT c.id, vt FROM contracts c LEFT ANTI JOIN ratings r ON r.customer_id = c.customer_id
  OVERLAPPING PERIOD (c.valid_time, r.valid_time) AS vt ORDER BY 1, 2 LIMIT 1 FOR UPDATE;
ROLLBACK;
SELECT c.id, vt FROM contracts c LEFT JOIN ratings r ON r.customer_id = c.customer_id
  OVERLAPPING PERIOD (c.valid_time, r.valid_time) AS vt FOR SHARE;	-- error
SELECT c.id, vt FROM contracts c LEFT ANTI JOIN ratings r ON r.customer_id = c.customer_id
  OVERLAPPING PERIOD (c.valid_time, r.valid_time) AS vt FOR UPDATE OF r;	-- error
SELECT vt FROM duty GROUP BY OVERLAPPING PERIOD during AS vt FOR UPDATE;	-- error

--
-- System time and time travel
--
CREATE TABLE vc (id int, rate int, valid_from date, valid_to date,
  sys_start timestamptz GENERATED ALWAYS AS ROW START, sys_end timestamptz GENERATED ALWAYS AS ROW END,
  PERIOD FOR SYSTEM_TIME (sys_start, sys_end), PERIOD FOR valid_time (valid_from, valid_to)) WITH SYSTEM VERSIONING;
CREATE TABLE vr (id int, rating text, valid_from date, valid_to date,
  sys_start timestamptz GENERATED ALWAYS AS ROW START, sys_end timestamptz GENERATED ALWAYS AS ROW END,
  PERIOD FOR SYSTEM_TIME (sys_start, sys_end), PERIOD FOR valid_time (valid_from, valid_to)) WITH SYSTEM VERSIONING;
INSERT INTO vc VALUES (1, 10, '2026-01-01', '2026-04-01');
INSERT INTO vr VALUES (1, 'A', '2026-02-01', '2026-05-01');
SELECT clock_timestamp() AS t0 \gset
UPDATE vc SET rate = 20;
UPDATE vr FOR PORTION OF valid_time FROM '2026-03-01' TO '2026-04-01' SET rating = 'B';
SELECT rate, rating, vt FROM vc LEFT JOIN vr USING (id) OVERLAPPING PERIOD (vc.valid_time, vr.valid_time) AS vt ORDER BY vt;
SELECT rate, rating, vt FROM vc FOR SYSTEM_TIME AS OF :'t0' LEFT JOIN vr FOR SYSTEM_TIME AS OF :'t0'
  USING (id) OVERLAPPING PERIOD (vc.valid_time, vr.valid_time) AS vt ORDER BY vt;
SELECT rate, rating, vt FROM vc FOR PORTION OF valid_time FROM '2026-02-15' TO '2026-03-15' FULL JOIN vr
  USING (id) OVERLAPPING PERIOD (vc.valid_time, vr.valid_time) AS vt ORDER BY vt;
SELECT vt, sum(rate) FROM vc FOR SYSTEM_TIME AS OF :'t0' GROUP BY OVERLAPPING PERIOD valid_time AS vt;
SET default_system_time = :'t0';
SELECT rate, rating, vt FROM vc LEFT JOIN vr USING (id) OVERLAPPING PERIOD (vc.valid_time, vr.valid_time) AS vt ORDER BY vt;
RESET default_system_time;
-- which versions were current at the same time?
CREATE VIEW v_sys AS SELECT rate, rating, w.valid_from, upper(st) = 'infinity' AS now FROM vc FOR SYSTEM_TIME ALL JOIN vr FOR SYSTEM_TIME ALL AS w
  USING (id) OVERLAPPING PERIOD (vc.system_time, w.system_time) AS st;
SELECT * FROM v_sys ORDER BY 1, 2, 3, 4;
SELECT pg_get_viewdef('v_sys');
CREATE VIEW v_sysg AS SELECT st, count(*) FROM vr FOR SYSTEM_TIME ALL GROUP BY OVERLAPPING PERIOD system_time AS st;
SELECT count, upper(st) = 'infinity' AS now FROM v_sysg ORDER BY st;
SELECT pg_get_viewdef('v_sysg');
SELECT recreate('{v_sys,v_sysg}');
SELECT count(*) FROM vc JOIN vr USING (id) OVERLAPPING PERIOD (system_time, vr.system_time) AS st;	-- error
SELECT count(*) FROM vc JOIN duty ON true OVERLAPPING PERIOD (system_time, during) AS st;	-- error

--
-- Privileges and row-level security
--
CREATE ROLE regress_overlapping;
GRANT USAGE ON SCHEMA overlapping_test TO regress_overlapping;
GRANT SELECT ON contracts, v_join TO regress_overlapping;
SET ROLE regress_overlapping;
SELECT count(*) FROM contracts c LEFT JOIN ratings r USING (customer_id) OVERLAPPING PERIOD (c.valid_time, r.valid_time) AS vt;	-- error
SELECT count(*) FROM contracts c LEFT ANTI JOIN ratings r USING (customer_id) OVERLAPPING PERIOD (c.valid_time, r.valid_time) AS vt;	-- error
SELECT count(*) FROM ratings GROUP BY OVERLAPPING PERIOD valid_time AS vt;	-- error
SELECT count(*) FROM v_join;
RESET ROLE;
GRANT SELECT (customer_id) ON ratings TO regress_overlapping;
SET ROLE regress_overlapping;
SELECT count(*) FROM contracts c LEFT ANTI JOIN ratings r USING (customer_id) OVERLAPPING PERIOD (c.valid_time, r.valid_time) AS vt;	-- error
RESET ROLE;
GRANT SELECT ON ratings TO regress_overlapping;
ALTER TABLE ratings ENABLE ROW LEVEL SECURITY;
CREATE POLICY p ON ratings USING (rating <> 'B' AND EXISTS (SELECT FROM contracts WHERE contracts.customer_id = ratings.customer_id));
SET ROLE regress_overlapping;
SELECT id, rating, vt FROM contracts c FULL JOIN ratings r USING (customer_id) OVERLAPPING PERIOD (c.valid_time, r.valid_time) AS vt ORDER BY 1, 3;
SELECT vt, count(*) FROM ratings GROUP BY OVERLAPPING PERIOD valid_time AS vt;
SELECT id, vt FROM contracts c LEFT SEMI JOIN ratings r USING (customer_id) OVERLAPPING PERIOD (c.valid_time, r.valid_time) AS vt ORDER BY 1, 2;
RESET ROLE;

--
-- Plans
--
-- the planner can use an index that matches the condition
CREATE TABLE ia (k int NOT NULL, v int, vt daterange);
CREATE TABLE ib (k int NOT NULL, v int, vt daterange);
INSERT INTO ia SELECT g, g, daterange(date '2026-01-01' + g % 100, date '2026-01-05' + g % 100) FROM generate_series(1, 5000) g;
INSERT INTO ib SELECT * FROM ia;
CREATE INDEX ia_k ON ia (k);
CREATE INDEX ib_k ON ib (k);
VACUUM ANALYZE ia, ib;
EXPLAIN (COSTS OFF) SELECT a.v, b.v, p FROM ia a JOIN ib b ON a.k = b.k OVERLAPPING PERIOD (a.vt, b.vt) AS p;
EXPLAIN (COSTS OFF) SELECT a.v, b.v, p FROM ia a LEFT JOIN ib b ON a.k = b.k OVERLAPPING PERIOD (a.vt, b.vt) AS p WHERE a.k = 5;
EXPLAIN (COSTS OFF) SELECT a.v, b.v, p FROM ia a FULL JOIN ib b USING (k) OVERLAPPING PERIOD (a.vt, b.vt) AS p WHERE k = 5;
EXPLAIN (COSTS OFF) SELECT k, p, sum(v) FROM ia GROUP BY k, OVERLAPPING PERIOD vt AS p;

DROP OWNED BY regress_overlapping;
DROP ROLE regress_overlapping;
SET client_min_messages = warning;
DROP SCHEMA overlapping_test CASCADE;
