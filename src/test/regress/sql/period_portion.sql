-- FOR PORTION OF and INSERT ... ON OVERLAP on a PERIOD

SET datestyle TO ISO, YMD;
SET timezone TO 'UTC';
CREATE SCHEMA period_portion;
SET search_path TO period_portion, public;

CREATE FUNCTION may(a int) RETURNS date LANGUAGE sql IMMUTABLE AS
$$ SELECT date '2026-05-01' + a - 1 $$;

--
-- A period must do the same as a range column, for all 13 relations of an
-- existing row to the portion [10,20)
--
CREATE TABLE pp_range (id int4range, valid_at daterange, rate int,
  PRIMARY KEY (id, valid_at WITHOUT OVERLAPS));
CREATE TABLE pp (id int4range, rate int, a date, b date,
  PERIOD FOR valid_at (a, b),
  PRIMARY KEY (id, valid_at WITHOUT OVERLAPS));
CREATE FUNCTION pp_show(k int DEFAULT 1) RETURNS text LANGUAGE sql AS
$$ SELECT coalesce(string_agg(format('%s:%s-%s', coalesce(rate::text, '?'),
                                     extract(day FROM a), extract(day FROM b)),
                              ' ' ORDER BY a), '-')
   FROM pp WHERE id @> k $$;
CREATE TABLE pp_results (n int, op text, period text, same bool);
DO $$
DECLARE
  rels int[] := ARRAY[[2,5],[5,10],[5,15],[5,20],[5,25],[10,25],[10,20],
                      [10,15],[12,18],[15,20],[15,25],[20,25],[22,25]];
  c text;
  r1 text;
  r2 text;
  consistent bool;
BEGIN
  FOR i IN 1..13 LOOP
    FOREACH c IN ARRAY ARRAY['update', 'delete', 'until', 'until del',
                             'replace', 'fill', 'error'] LOOP
      DELETE FROM pp_range;
      DELETE FROM pp;
      INSERT INTO pp_range
        VALUES ('[1,1]', daterange(may(rels[i][1]), may(rels[i][2])), 1);
      INSERT INTO pp VALUES ('[1,1]', 1, may(rels[i][1]), may(rels[i][2]));
      BEGIN
        CASE c
          WHEN 'update' THEN
            UPDATE pp_range FOR PORTION OF valid_at FROM '2026-05-10' TO '2026-05-20'
              SET rate = 2 WHERE id = '[1,1]';
          WHEN 'delete' THEN
            DELETE FROM pp_range FOR PORTION OF valid_at FROM '2026-05-10' TO '2026-05-20'
              WHERE id = '[1,1]';
          WHEN 'until' THEN
            UPDATE pp_range FOR PORTION OF valid_at FROM '2026-05-10' UNTIL CHANGED
              SET rate = 2 WHERE id = '[1,1]';
          WHEN 'until del' THEN
            DELETE FROM pp_range FOR PORTION OF valid_at FROM '2026-05-10' UNTIL CHANGED
              WHERE id = '[1,1]';
          WHEN 'replace' THEN
            INSERT INTO pp_range VALUES ('[1,1]', daterange(may(10), may(20)), 2) ON OVERLAP REPLACE;
          WHEN 'fill' THEN
            INSERT INTO pp_range VALUES ('[1,1]', daterange(may(10), may(20)), 2) ON OVERLAP FILL;
          WHEN 'error' THEN
            INSERT INTO pp_range VALUES ('[1,1]', daterange(may(10), may(20)), 2) ON OVERLAP ERROR;
        END CASE;
        SELECT coalesce(string_agg(format('%s:%s-%s', rate, extract(day FROM lower(valid_at)),
                                          extract(day FROM upper(valid_at))),
                                   ' ' ORDER BY valid_at), '-')
          INTO r1 FROM pp_range;
      EXCEPTION WHEN exclusion_violation THEN
        r1 := 'ERROR';
      END;
      BEGIN
        CASE c
          WHEN 'update' THEN
            UPDATE pp FOR PORTION OF valid_at FROM '2026-05-10' TO '2026-05-20'
              SET rate = 2 WHERE id = '[1,1]';
          WHEN 'delete' THEN
            DELETE FROM pp FOR PORTION OF valid_at FROM '2026-05-10' TO '2026-05-20'
              WHERE id = '[1,1]';
          WHEN 'until' THEN
            UPDATE pp FOR PORTION OF valid_at FROM '2026-05-10' UNTIL CHANGED
              SET rate = 2 WHERE id = '[1,1]';
          WHEN 'until del' THEN
            DELETE FROM pp FOR PORTION OF valid_at FROM '2026-05-10' UNTIL CHANGED
              WHERE id = '[1,1]';
          WHEN 'replace' THEN
            INSERT INTO pp VALUES ('[1,1]', 2, may(10), may(20)) ON OVERLAP REPLACE;
          WHEN 'fill' THEN
            INSERT INTO pp VALUES ('[1,1]', 2, may(10), may(20)) ON OVERLAP FILL;
          WHEN 'error' THEN
            INSERT INTO pp VALUES ('[1,1]', 2, may(10), may(20)) ON OVERLAP ERROR;
        END CASE;
        r2 := pp_show();
      EXCEPTION WHEN exclusion_violation THEN
        r2 := 'ERROR';
      END;
      SELECT coalesce(bool_and(valid_at = daterange(a, b)), true) INTO consistent FROM pp;
      INSERT INTO pp_results VALUES (i, c, r2, r1 = r2 AND consistent);
    END LOOP;
  END LOOP;
END $$;
SELECT n, max(period) FILTER (WHERE op = 'update') AS update,
       max(period) FILTER (WHERE op = 'delete') AS delete,
       max(period) FILTER (WHERE op = 'until') AS until_changed,
       max(period) FILTER (WHERE op = 'replace') AS replace,
       max(period) FILTER (WHERE op = 'fill') AS fill,
       max(period) FILTER (WHERE op = 'error') AS error,
       bool_and(same) AS same
  FROM pp_results GROUP BY n ORDER BY n;
DROP TABLE pp_results, pp_range;

--
-- Details
--
TRUNCATE pp;
INSERT INTO pp VALUES ('[1,1]', 1, may(1), may(20)), ('[2,2]', 1, may(1), 'infinity');
-- RETURNING shows the new columns, and the period agrees with them
UPDATE pp FOR PORTION OF valid_at FROM '2026-05-05' TO '2026-05-08'
  SET rate = 2 WHERE id = '[1,1]'
  RETURNING OLD.a, OLD.b, OLD.valid_at, NEW.a, NEW.b, NEW.valid_at;
-- unbounded portions stay within the row
UPDATE pp FOR PORTION OF valid_at FROM '2026-05-15' TO NULL SET rate = 3;
UPDATE pp FOR PORTION OF valid_at FROM NULL TO '2026-05-03' SET rate = 4;
SELECT *, valid_at FROM pp ORDER BY id, a;
-- the other syntax, an empty portion, and one with the wrong bounds
UPDATE pp FOR PORTION OF valid_at ('[2026-05-16,2026-05-17]') SET rate = 5
  WHERE id = '[1,1]';
UPDATE pp FOR PORTION OF valid_at ('empty') SET rate = 6;
SELECT pp_show();
CREATE TABLE pp_ts (a timestamptz, b timestamptz, x int, PERIOD FOR p (a, b));
INSERT INTO pp_ts VALUES ('2020-01-01', '2021-01-01', 1);
UPDATE pp_ts FOR PORTION OF p ('(2020-02-01,2020-03-01)') SET x = 2;  -- fail
UPDATE pp_ts FOR PORTION OF p ('[2020-02-01,2020-03-01]') SET x = 2;  -- fail
DELETE FROM pp_ts FOR PORTION OF p ('(,2020-03-01]');  -- fail
UPDATE pp_ts FOR PORTION OF p ('(,2020-03-01)') SET x = 2;
UPDATE pp_ts FOR PORTION OF p FROM '2020-06-01 12:00:00.000001+00' TO 'infinity' SET x = 3;
SELECT *, p FROM pp_ts ORDER BY a;
DROP TABLE pp_ts;
-- the columns of the period can't be set as well
UPDATE pp FOR PORTION OF valid_at FROM '2026-05-05' TO '2026-05-08' SET a = '2026-05-06';  -- fail
UPDATE pp FOR PORTION OF valid_at FROM '2026-05-05' TO '2026-05-08' SET rate = 1, b = b;  -- fail
UPDATE pp FOR PORTION OF valid_at FROM '2026-05-05' TO '2026-05-08' SET valid_at = DEFAULT;  -- fail
-- only the period works, not its columns or other generated columns
UPDATE pp FOR PORTION OF a FROM '2026-05-05' TO '2026-05-08' SET rate = 1;  -- fail
CREATE TABLE pp_gen (id int4range, a date, b date, x int, PERIOD FOR p (a, b),
  g daterange GENERATED ALWAYS AS (daterange(a, b)) STORED,
  UNIQUE (id, g WITHOUT OVERLAPS));
UPDATE pp_gen FOR PORTION OF g FROM '2026-05-05' TO '2026-05-08' SET x = 1;  -- fail
INSERT INTO pp_gen VALUES ('[1,1]', '2020-01-01', '2021-01-01') ON OVERLAP FILL;  -- fail
DROP TABLE pp_gen;
EXPLAIN (VERBOSE, COSTS OFF)
UPDATE pp FOR PORTION OF valid_at FROM '2026-05-05' TO '2026-05-08' SET rate = 1
  WHERE id = '[1,1]';
-- a prepared statement; below it has to notice that the period is dropped
PREPARE pp_upd(date, date, int) AS
  UPDATE pp FOR PORTION OF valid_at FROM $1 TO $2 SET rate = $3 WHERE id = '[1,1]';
EXECUTE pp_upd('2026-05-02', '2026-05-04', 7);
SELECT pp_show();

-- UPDATE of the columns directly
UPDATE pp SET b = '2026-05-14' WHERE id = '[1,1]' AND a = '2026-05-08';
UPDATE pp SET b = '2026-05-30' WHERE id = '[1,1]' AND a = '2026-05-04';  -- fail
UPDATE pp SET b = a WHERE id = '[1,1]' AND a = '2026-05-04';  -- fail
SELECT pp_show();

-- several rows with ON OVERLAP, and other generated columns
DELETE FROM pp WHERE id = '[2,2]';
ALTER TABLE pp ADD COLUMN days int GENERATED ALWAYS AS (b - a) STORED;
INSERT INTO pp (id, rate, a, b) VALUES ('[1,1]', 8, may(1), may(30))
  ON OVERLAP FILL RETURNING *, valid_at;
INSERT INTO pp (id, rate, a, b) VALUES ('[1,1]', 9, may(6), may(9)), ('[1,1]', 10, may(12), may(18))
  ON OVERLAP REPLACE RETURNING *, valid_at;
SELECT *, valid_at FROM pp ORDER BY a;
SELECT count(*) FROM pp WHERE valid_at IS DISTINCT FROM daterange(a, b) OR days <> b - a;
ALTER TABLE pp DROP COLUMN days;

DROP TABLE pp;
CREATE TABLE pp (id int4range, rate int, a date, b date, PERIOD FOR valid_at (a, b));
EXECUTE pp_upd('2026-05-02', '2026-05-04', 7);
ALTER TABLE pp DROP PERIOD FOR valid_at;
EXECUTE pp_upd('2026-05-02', '2026-05-04', 7);  -- fail
DEALLOCATE pp_upd;
DROP TABLE pp;

--
-- Triggers
--
CREATE TABLE pp (id int, rate int, a date, b date, PERIOD FOR p (a, b));
CREATE FUNCTION pp_trig() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF TG_LEVEL = 'STATEMENT' THEN
    RAISE NOTICE '% % %', TG_NAME, TG_WHEN, TG_OP;
  ELSE
    RAISE NOTICE '% % % old: % new: %', TG_NAME, TG_WHEN, TG_OP, OLD, NEW;
  END IF;
  RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
END $$;
CREATE TRIGGER t_row_before BEFORE INSERT OR UPDATE OR DELETE ON pp FOR EACH ROW EXECUTE FUNCTION pp_trig();
CREATE TRIGGER t_row_after AFTER INSERT OR UPDATE OR DELETE ON pp FOR EACH ROW EXECUTE FUNCTION pp_trig();
CREATE TRIGGER t_stmt AFTER INSERT OR UPDATE OR DELETE ON pp EXECUTE FUNCTION pp_trig();
CREATE TRIGGER t_upd_start BEFORE UPDATE OF a ON pp EXECUTE FUNCTION pp_trig();
CREATE TRIGGER t_upd_period BEFORE UPDATE OF p ON pp EXECUTE FUNCTION pp_trig();
CREATE TRIGGER t_upd_id BEFORE UPDATE OF id ON pp EXECUTE FUNCTION pp_trig();
INSERT INTO pp VALUES (1, 1, may(1), may(10));
UPDATE pp FOR PORTION OF p FROM '2026-05-03' TO '2026-05-06' SET rate = 2;
DELETE FROM pp FOR PORTION OF p FROM '2026-05-04' TO '2026-05-05';
UPDATE pp SET rate = 5 WHERE a = may(1);
SELECT *, p FROM pp ORDER BY a;
DROP TABLE pp;
DROP FUNCTION pp_trig();

--
-- Views
--
CREATE TABLE pp (id int4range, rate int, a date, b date, PERIOD FOR p (a, b),
  PRIMARY KEY (id, p WITHOUT OVERLAPS));
INSERT INTO pp VALUES ('[1,1]', 1, may(1), may(20));
CREATE VIEW pp_v AS SELECT p AS during, b AS till, a AS since, rate, id FROM pp;
CREATE VIEW pp_v2 AS SELECT * FROM pp_v WHERE rate < 100 WITH CHECK OPTION;
UPDATE pp_v FOR PORTION OF during FROM '2026-05-03' TO '2026-05-06' SET rate = 2;
UPDATE pp_v2 FOR PORTION OF during FROM '2026-05-10' TO '2026-05-12' SET rate = 3
  RETURNING *;
UPDATE pp_v2 FOR PORTION OF during FROM '2026-05-10' TO '2026-05-11' SET rate = 300;  -- fail
UPDATE pp_v2 FOR PORTION OF during FROM '2026-05-10' TO '2026-05-11' SET since = '2026-05-10';  -- fail
DELETE FROM pp_v2 FOR PORTION OF during FROM '2026-05-15' TO '2026-05-16';
INSERT INTO pp_v2 (id, rate, since, till) VALUES ('[1,1]', 4, may(18), may(25)) ON OVERLAP REPLACE;
SELECT *, p FROM pp ORDER BY a;
-- a function keeps the command as written
CREATE FUNCTION pp_f(date, date) RETURNS void
BEGIN ATOMIC
  UPDATE pp FOR PORTION OF p FROM $1 TO $2 SET rate = 6;
END;
SELECT pp_f(may(1), may(2));
SELECT pg_get_functiondef('pp_f'::regproc);
SELECT count(*) FROM pp WHERE rate = 6 AND p = daterange(may(1), may(2));
DROP FUNCTION pp_f;

--
-- Privileges: the start and end columns are updated, the period is read
--
CREATE ROLE regress_pp_user;
GRANT USAGE ON SCHEMA period_portion TO regress_pp_user;
GRANT SELECT ON pp TO regress_pp_user;
GRANT UPDATE (rate, p) ON pp TO regress_pp_user;
SET ROLE regress_pp_user;
UPDATE pp FOR PORTION OF p FROM '2026-05-03' TO '2026-05-06' SET rate = 7;  -- fail
RESET ROLE;
REVOKE UPDATE (p) ON pp FROM regress_pp_user;
GRANT UPDATE (a, b) ON pp TO regress_pp_user;
SET ROLE regress_pp_user;
UPDATE pp FOR PORTION OF p FROM '2026-05-03' TO '2026-05-06' SET rate = 7;
RESET ROLE;
REVOKE UPDATE (b) ON pp FROM regress_pp_user;
SET ROLE regress_pp_user;
UPDATE pp FOR PORTION OF p FROM '2026-05-03' TO '2026-05-06' SET rate = 8;  -- fail
RESET ROLE;
GRANT UPDATE (b) ON pp TO regress_pp_user;
REVOKE SELECT ON pp FROM regress_pp_user;
GRANT SELECT (id, rate, a, b) ON pp TO regress_pp_user;
SET ROLE regress_pp_user;
UPDATE pp FOR PORTION OF p FROM '2026-05-03' TO '2026-05-06' SET rate = 8;  -- fail
RESET ROLE;
GRANT SELECT (p) ON pp TO regress_pp_user;
SET ROLE regress_pp_user;
UPDATE pp FOR PORTION OF p FROM '2026-05-03' TO '2026-05-06' SET rate = 8;
RESET ROLE;
DROP OWNED BY regress_pp_user;
DROP ROLE regress_pp_user;

--
-- Foreign keys
--
CREATE TABLE pp_fk (id int4range, ref int4range, von date, bis date,
  PERIOD FOR q (von, bis),
  PRIMARY KEY (id, q WITHOUT OVERLAPS),
  FOREIGN KEY (ref, PERIOD q) REFERENCES pp (id, PERIOD p));
DELETE FROM pp;
INSERT INTO pp VALUES ('[1,1]', 1, may(1), may(20));
INSERT INTO pp_fk VALUES ('[5,5]', '[1,1]', may(3), may(10));
INSERT INTO pp_fk VALUES ('[6,6]', '[1,1]', may(3), may(30));  -- fail
UPDATE pp FOR PORTION OF p FROM '2026-05-05' TO '2026-05-08' SET rate = 2;
DELETE FROM pp FOR PORTION OF p FROM '2026-05-05' TO '2026-05-08';  -- fail
DELETE FROM pp FOR PORTION OF p FROM '2026-05-10' TO '2026-05-12';
UPDATE pp SET b = may(4) WHERE a = may(1);  -- fail
UPDATE pp_fk FOR PORTION OF q FROM '2026-05-05' TO '2026-05-06' SET ref = '[2,2]';  -- fail
DELETE FROM pp_fk FOR PORTION OF q FROM '2026-05-05' TO '2026-05-08';
DELETE FROM pp FOR PORTION OF p FROM '2026-05-05' TO '2026-05-08';
SELECT *, p FROM pp ORDER BY a;
SELECT *, q FROM pp_fk ORDER BY von;
DROP TABLE pp_fk, pp CASCADE;

--
-- Partitions and inheritance children with other column numbers
--
CREATE TABLE pp (id int4range, rate int, a date, b date, PERIOD FOR p (a, b),
  PRIMARY KEY (id, p WITHOUT OVERLAPS)) PARTITION BY LIST (id);
CREATE TABLE pp1 PARTITION OF pp FOR VALUES IN ('[1,2)');
CREATE TABLE pp2 (x int, b date, id int4range NOT NULL, a date, PERIOD FOR p (a, b), rate int);
ALTER TABLE pp2 DROP COLUMN x;
ALTER TABLE pp ATTACH PARTITION pp2 FOR VALUES IN ('[2,3)');
INSERT INTO pp VALUES ('[1,1]', 1, may(1), may(20)), ('[2,2]', 1, may(1), may(20));
UPDATE pp FOR PORTION OF p FROM '2026-05-05' TO '2026-05-08' SET rate = 2;
DELETE FROM pp FOR PORTION OF p FROM '2026-05-10' TO '2026-05-12';
INSERT INTO pp VALUES ('[1,1]', 3, may(14), may(16)), ('[2,2]', 3, may(14), may(16)) ON OVERLAP REPLACE;
INSERT INTO pp VALUES ('[1,1]', 4, may(9), may(25)), ('[2,2]', 4, may(9), may(25)) ON OVERLAP FILL;
-- move a part to the other partition
UPDATE pp FOR PORTION OF p FROM '2026-05-21' TO '2026-05-22' SET id = '[2,2]' WHERE id = '[1,1]';  -- fail
DELETE FROM pp FOR PORTION OF p FROM '2026-05-21' TO '2026-05-22' WHERE id = '[2,2]';
UPDATE pp FOR PORTION OF p FROM '2026-05-21' TO '2026-05-22' SET id = '[2,2]' WHERE id = '[1,1]';
UPDATE pp2 FOR PORTION OF p FROM '2026-05-01' TO '2026-05-02' SET rate = 5;
SELECT tableoid::regclass, *, p FROM pp ORDER BY id, a;
SELECT count(*) FROM pp WHERE p IS DISTINCT FROM daterange(a, b);
DROP TABLE pp;

CREATE TABLE pp (id int, a date, b date, PERIOD FOR p (a, b));
CREATE TABLE pp1 (extra text, b date, a date, id int, PERIOD FOR p (a, b));
ALTER TABLE pp1 INHERIT pp;
INSERT INTO pp VALUES (1, may(1), may(20));
INSERT INTO pp1 VALUES ('child', may(20), may(1), 2);
UPDATE pp FOR PORTION OF p FROM '2026-05-05' TO '2026-05-08' SET id = id + 10;
DELETE FROM pp FOR PORTION OF p FROM '2026-05-10' TO '2026-05-12';
SELECT *, p FROM ONLY pp ORDER BY a;
SELECT *, p FROM pp1 ORDER BY a;
DROP TABLE pp, pp1;

DROP FUNCTION pp_show(int);
DROP FUNCTION may(int);
DROP SCHEMA period_portion;

--
-- A command on a table with a period can be started over after a concurrent
-- change.  Being prepared for that must not make a difference otherwise.
--
CREATE TABLE pp_restart (id int, x int, a date, b date, PERIOD FOR p (a, b));
CREATE TABLE pp_restart_plain (id int, x int);
INSERT INTO pp_restart SELECT i, 0, '2020-01-01', '2021-01-01' FROM generate_series(1, 4) i;
INSERT INTO pp_restart_plain SELECT i, 0 FROM generate_series(1, 4) i;
CREATE TABLE pp_counter (n int);
INSERT INTO pp_counter VALUES (0);
CREATE FUNCTION pp_count() RETURNS trigger LANGUAGE plpgsql AS $$
  BEGIN
    UPDATE pp_counter SET n = n + 1;
    PERFORM set_config('pp.n', (current_setting('pp.n')::int + 1)::text, false);
    RETURN NEW;
  END $$;
CREATE FUNCTION pp_get() RETURNS int LANGUAGE plpgsql VOLATILE AS
  $$ BEGIN RETURN (SELECT n FROM pp_counter); END $$;
CREATE TRIGGER t BEFORE UPDATE ON pp_restart FOR EACH ROW EXECUTE FUNCTION pp_count();
CREATE TRIGGER t BEFORE UPDATE ON pp_restart_plain FOR EACH ROW EXECUTE FUNCTION pp_count();
SET pp.n = 0;
-- each row is processed before the next one is computed
UPDATE pp_restart SET x = pp_get() RETURNING id, x;
UPDATE pp_counter SET n = 0;
UPDATE pp_restart_plain SET x = pp_get() RETURNING id, x;
SET pp.n = 0;
UPDATE pp_restart SET x = current_setting('pp.n')::int RETURNING id, x;
SET pp.n = 0;
UPDATE pp_restart_plain SET x = current_setting('pp.n')::int RETURNING id, x;
-- CHECK constraints can have side effects, too, also those of a domain
CREATE FUNCTION pp_check(int) RETURNS bool LANGUAGE plpgsql VOLATILE AS $$
  BEGIN
    PERFORM set_config('pp.n', (current_setting('pp.n')::int + 1)::text, false);
    RETURN true;
  END $$;
CREATE TABLE pp_restart_check (id int, x int CHECK (pp_check(x)), a date, b date, PERIOD FOR p (a, b));
SET pp.n = 0;
INSERT INTO pp_restart_check SELECT i, 0, '2020-01-01', '2021-01-01' FROM generate_series(1, 4) i;
SET pp.n = 0;
UPDATE pp_restart_check SET x = current_setting('pp.n')::int RETURNING id, x;
ALTER TABLE pp_restart_check DROP CONSTRAINT pp_restart_check_x_check;
CREATE DOMAIN pp_domain AS int CHECK (pp_check(VALUE));
ALTER TABLE pp_restart_check ADD y pp_domain;
SET pp.n = 0;
UPDATE pp_restart_check SET x = current_setting('pp.n')::int, y = id RETURNING id, x, y;
DROP TABLE pp_restart_check;
DROP DOMAIN pp_domain;
DROP FUNCTION pp_check;
-- a trigger of a partition that rows are moved to
CREATE TABLE pp_restart_part (id int, k int, x int, a date, b date, PERIOD FOR p (a, b)) PARTITION BY LIST (k);
CREATE TABLE pp_restart_part1 PARTITION OF pp_restart_part FOR VALUES IN (1);
CREATE TABLE pp_restart_part2 PARTITION OF pp_restart_part FOR VALUES IN (2);
INSERT INTO pp_restart_part SELECT i, 1, 0, '2020-01-01', '2021-01-01' FROM generate_series(1, 4) i;
CREATE TRIGGER t BEFORE INSERT ON pp_restart_part2 FOR EACH ROW EXECUTE FUNCTION pp_count();
SET pp.n = 0;
UPDATE pp_restart_part SET k = 2, x = current_setting('pp.n')::int WHERE k = 1 RETURNING id, x;
DROP TABLE pp_restart_part;
-- a wrong result type is noticed before anything is done
CREATE SEQUENCE pp_seq;
CREATE FUNCTION pp_wrong() RETURNS TABLE (t text) LANGUAGE plpgsql AS
  $$ BEGIN RETURN QUERY UPDATE pp_restart SET x = nextval('pp_seq') RETURNING id, x; END $$;
CREATE FUNCTION pp_wrong_plain() RETURNS TABLE (t text) LANGUAGE plpgsql AS
  $$ BEGIN RETURN QUERY UPDATE pp_restart_plain SET x = nextval('pp_seq') RETURNING id, x; END $$;
SELECT * FROM pp_wrong();
SELECT * FROM pp_wrong_plain();
SELECT is_called FROM pp_seq;
-- rows that have to be converted
ALTER TABLE pp_restart ADD COLUMN gone int;
CREATE FUNCTION pp_rows() RETURNS SETOF pp_restart LANGUAGE plpgsql AS
  $$ BEGIN RETURN QUERY UPDATE pp_restart SET x = id RETURNING id, x, a, b, p; END $$;
ALTER TABLE pp_restart DROP COLUMN gone;
SELECT id, x, a, b FROM pp_rows() ORDER BY id;
RESET pp.n;
DROP FUNCTION pp_rows, pp_wrong, pp_wrong_plain;
DROP TABLE pp_restart, pp_restart_plain, pp_counter;
DROP FUNCTION pp_count, pp_get;
DROP SEQUENCE pp_seq;
