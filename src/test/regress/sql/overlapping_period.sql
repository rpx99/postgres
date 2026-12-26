--
-- OVERLAPPING PERIOD: temporal joins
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
