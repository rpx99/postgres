--
-- Compare the old states of a bitemporal table with independent copies
--
-- Random changes are applied to a table with both periods, and also to a
-- simple model that has one row per key and day.  After each step the model
-- is copied.  In the end, FOR SYSTEM_TIME AS OF has to return the same as
-- each of these copies.
--

CREATE TABLE fz_t (
  id int4range,
  valid_from date,
  valid_to date,
  x int,
  sys_start timestamptz GENERATED ALWAYS AS ROW START,
  sys_end timestamptz GENERATED ALWAYS AS ROW END,
  PERIOD FOR valid_time (valid_from, valid_to),
  PERIOD FOR SYSTEM_TIME (sys_start, sys_end),
  PRIMARY KEY (id, valid_time WITHOUT OVERLAPS)
);
CREATE TABLE fz_model (id int4range, d date, x int, PRIMARY KEY (id, d));
CREATE TABLE fz_steps (step int PRIMARY KEY, t timestamptz);
CREATE TABLE fz_copy (step int, id int4range, d date, x int);
ALTER TABLE fz_t SET SYSTEM VERSIONING;

-- the days of a state of the table
CREATE FUNCTION fz_days(t timestamptz) RETURNS TABLE (id int4range, d date, x int)
STABLE LANGUAGE sql AS $$
  SELECT id, g::date, x FROM fz_t FOR SYSTEM_TIME AS OF t,
    generate_series(valid_from, valid_to - 1, interval '1 day') g
$$;
-- the same with the parameter instead of a clause
CREATE FUNCTION fz_session_days(t timestamptz) RETURNS TABLE (id int4range, d date, x int)
LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('default_system_time', t::text, true);
  RETURN QUERY SELECT f.id, g::date, f.x FROM fz_t f,
    generate_series(valid_from, valid_to - 1, interval '1 day') g;
  PERFORM set_config('default_system_time', '', true);
END$$;

-- a single day, and a part of the time
CREATE FUNCTION fz_day(t timestamptz, day date) RETURNS TABLE (id int4range, x int)
STABLE LANGUAGE sql AS $$
  SELECT id, x FROM fz_t FOR SYSTEM_TIME AS OF t FOR valid_time AS OF day
$$;
CREATE FUNCTION fz_portion(t timestamptz, a date, b date) RETURNS TABLE (id int4range, n bigint, s bigint)
STABLE LANGUAGE sql AS $$
  SELECT id, sum(valid_to - valid_from), sum(x * (valid_to - valid_from))
    FROM fz_t FOR SYSTEM_TIME AS OF t FOR PORTION OF valid_time FROM a TO b GROUP BY id
$$;

CREATE PROCEDURE fz_run(steps int, seed float) LANGUAGE plpgsql AS $$
DECLARE
  base CONSTANT date := '2026-01-01';
  k int4range;
  a date;
  b date;
  v int;
  u date;
  n int;
BEGIN
  PERFORM setseed(seed);
  FOR i IN 1..steps LOOP
    -- one or more changes in a transaction
    FOR j IN 1..1 + floor(random() * 2)::int LOOP
      n := floor(random() * 3);
      k := int4range(n, n, '[]');
      a := base + floor(random() * 60)::int;
      b := a + 1 + floor(random() * 25)::int;
      v := floor(random() * 4);
      CASE floor(random() * 9)::int
        WHEN 0, 1 THEN
          UPDATE fz_t FOR PORTION OF valid_time FROM a TO b SET x = v WHERE id = k;
          UPDATE fz_model SET x = v WHERE id = k AND d >= a AND d < b;
        WHEN 2 THEN
          DELETE FROM fz_t FOR PORTION OF valid_time FROM a TO b WHERE id = k;
          DELETE FROM fz_model WHERE id = k AND d >= a AND d < b;
        WHEN 3 THEN
          INSERT INTO fz_t VALUES (k, a, b, v) ON OVERLAP REPLACE;
          DELETE FROM fz_model WHERE id = k AND d >= a AND d < b;
          INSERT INTO fz_model SELECT k, g, v FROM generate_series(a, b - 1, interval '1 day') g;
        WHEN 4, 5 THEN
          INSERT INTO fz_t VALUES (k, a, b, v) ON OVERLAP FILL;
          INSERT INTO fz_model SELECT k, g, v FROM generate_series(a, b - 1, interval '1 day') g
            ON CONFLICT DO NOTHING;
        WHEN 6 THEN
          -- from a day to the end of the row that is valid on it
          SELECT valid_to INTO u FROM fz_t FOR valid_time AS OF a WHERE id = k;
          IF FOUND THEN
            UPDATE fz_t FOR PORTION OF valid_time FROM a TO u SET x = v WHERE id = k;
            UPDATE fz_model SET x = v WHERE id = k AND d >= a AND d < u;
          END IF;
        WHEN 7 THEN
          -- a row as a whole
          SELECT valid_from, valid_to INTO a, b FROM fz_t FOR valid_time AS OF a WHERE id = k;
          IF FOUND THEN
            IF random() < 0.5 THEN
              DELETE FROM fz_t WHERE id = k AND valid_from = a;
              DELETE FROM fz_model WHERE id = k AND d >= a AND d < b;
            ELSE
              UPDATE fz_t SET x = v WHERE id = k AND valid_from = a;
              UPDATE fz_model SET x = v WHERE id = k AND d >= a AND d < b;
            END IF;
          END IF;
        ELSE
          -- the same row twice
          UPDATE fz_t FOR PORTION OF valid_time FROM a TO b SET x = v WHERE id = k;
          UPDATE fz_t FOR PORTION OF valid_time FROM a TO a + 3 SET x = v + 10 WHERE id = k;
          UPDATE fz_model SET x = v WHERE id = k AND d >= a AND d < b;
          UPDATE fz_model SET x = v + 10 WHERE id = k AND d >= a AND d < a + 3;
      END CASE;
    END LOOP;
    COMMIT;
    n := (SELECT coalesce(max(step), 0) + 1 FROM fz_steps);
    INSERT INTO fz_steps VALUES (n, clock_timestamp());
    INSERT INTO fz_copy SELECT n, * FROM fz_model;
    COMMIT;
  END LOOP;
END$$;

-- compare all states, and return the number of differences
CREATE FUNCTION fz_check() RETURNS TABLE (steps bigint, enough bool, clause bigint, session bigint, valid bigint, portion bigint)
LANGUAGE sql AS $$
  SELECT
    (SELECT count(*) FROM fz_steps),
    (SELECT count(*) > 10 * (SELECT count(*) FROM fz_steps) FROM fz_copy),
    (SELECT count(*) FROM
      (SELECT step, id, d, x FROM fz_steps, fz_days(t)) a
      FULL JOIN fz_copy c USING (step, id, d) WHERE a.x IS DISTINCT FROM c.x),
    (SELECT count(*) FROM
      (SELECT step, id, d, x FROM fz_steps, fz_session_days(t)) a
      FULL JOIN fz_copy c USING (step, id, d) WHERE a.x IS DISTINCT FROM c.x),
    -- a single day in each state
    (SELECT count(*) FROM
      (SELECT step, r.* FROM fz_steps, fz_day(t, date '2026-01-01' + step % 70) r) a
      FULL JOIN (SELECT * FROM fz_copy WHERE d = date '2026-01-01' + step % 70) c
      USING (step, id) WHERE a.x IS DISTINCT FROM c.x),
    -- a part of the time in each state
    (SELECT count(*) FROM
      (SELECT step, r.* FROM fz_steps, fz_portion(t, date '2026-01-01' + step % 70, date '2026-01-10' + step % 70) r) a
      FULL JOIN (SELECT step, id, count(*) AS n, sum(x) AS s FROM fz_copy
                   WHERE d >= date '2026-01-01' + step % 70 AND d < date '2026-01-10' + step % 70
                   GROUP BY step, id) c
      USING (step, id) WHERE (a.n, a.s) IS DISTINCT FROM (c.n, c.s))
$$;

CALL fz_run(40, 0.11);
SELECT * FROM fz_check();
CALL fz_run(40, 0.22);
SELECT * FROM fz_check();

-- versions of the same key never overlap in both dimensions
CREATE FUNCTION fz_overlaps() RETURNS bigint LANGUAGE sql AS $$
  WITH v AS MATERIALIZED (
    SELECT *, row_number() OVER () AS n FROM fz_t FOR SYSTEM_TIME ALL)
  SELECT count(*) FROM v a JOIN v b ON a.id = b.id AND a.n < b.n
    AND a.valid_from < b.valid_to AND b.valid_from < a.valid_to
    AND a.sys_start < b.sys_end AND b.sys_start < a.sys_end
$$;
SELECT fz_overlaps();

-- the forms with two times, compared with their definition
CREATE FUNCTION fz_ranges(a timestamptz, b timestamptz) RETURNS TABLE (from_to bigint, between_and bigint, contained bigint)
LANGUAGE sql AS $$
  WITH v AS MATERIALIZED (SELECT fz_t.*, tableoid AS t, ctid AS c FROM fz_t FOR SYSTEM_TIME ALL)
  SELECT
    (SELECT count(*) FROM
      (SELECT tableoid AS t, ctid AS c, 1 AS f FROM fz_t FOR SYSTEM_TIME FROM a TO b) x
      FULL JOIN (SELECT t, c, 1 AS g FROM v WHERE a < b AND sys_start < b AND sys_end > a) y USING (t, c)
      WHERE f IS NULL OR g IS NULL),
    (SELECT count(*) FROM
      (SELECT tableoid AS t, ctid AS c, 1 AS f FROM fz_t FOR SYSTEM_TIME BETWEEN a AND b) x
      FULL JOIN (SELECT t, c, 1 AS g FROM v WHERE a <= b AND sys_start <= b AND sys_end > a) y USING (t, c)
      WHERE f IS NULL OR g IS NULL),
    (SELECT count(*) FROM
      (SELECT tableoid AS t, ctid AS c, 1 AS f FROM fz_t FOR SYSTEM_TIME CONTAINED IN (a, b)) x
      FULL JOIN (SELECT t, c, 1 AS g FROM v WHERE sys_start >= a AND sys_end <= b) y USING (t, c)
      WHERE f IS NULL OR g IS NULL)
$$;
SELECT DISTINCT r.* FROM fz_steps a JOIN fz_steps b ON b.step IN (a.step - 5, a.step, a.step + 7), fz_ranges(a.t, b.t) r;
-- with times that are the start or end of a version
SELECT DISTINCT r.* FROM (SELECT DISTINCT sys_start AS t FROM fz_t FOR SYSTEM_TIME ALL ORDER BY 1 LIMIT 30) a,
  LATERAL (SELECT a.t UNION SELECT max(sys_end) FROM fz_t FOR SYSTEM_TIME ALL WHERE sys_start = a.t) b (t), fz_ranges(a.t, b.t) r;

\set VERBOSITY terse
DROP TABLE fz_t, fz_model, fz_steps, fz_copy CASCADE;
DROP PROCEDURE fz_run;
DROP FUNCTION fz_days, fz_session_days, fz_day, fz_portion, fz_check, fz_overlaps, fz_ranges;
