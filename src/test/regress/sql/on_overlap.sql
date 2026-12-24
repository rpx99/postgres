-- Tests for INSERT ... ON OVERLAP and FOR PORTION OF ... UNTIL CHANGED

SET datestyle TO ISO, YMD;

-- Show the rows of a key as "value:from-to", using the day of the month
CREATE FUNCTION may(a int, b int) RETURNS daterange LANGUAGE sql IMMUTABLE AS
$$ SELECT daterange(date '2026-05-01' + a - 1, date '2026-05-01' + b - 1) $$;

CREATE TABLE ov (
  id int4range,
  valid_at daterange,
  rate int,
  CONSTRAINT ov_pk PRIMARY KEY (id, valid_at WITHOUT OVERLAPS)
);

CREATE FUNCTION ov_show(k int DEFAULT 1) RETURNS text LANGUAGE sql AS
$$ SELECT coalesce(string_agg(format('%s:%s-%s', coalesce(rate::text, '?'),
                                     extract(day FROM lower(valid_at)),
                                     extract(day FROM upper(valid_at))),
                              ' ' ORDER BY valid_at), '-')
   FROM ov WHERE id @> k $$;

CREATE FUNCTION ov_reset() RETURNS void LANGUAGE sql AS
$$ DELETE FROM ov;
   INSERT INTO ov VALUES ('[1,1]', may(2,8), 1),
                         ('[1,1]', may(8,12), 2),
                         ('[1,1]', may(15,25), 3) $$;

--
-- All 13 relations of an existing row to the portion [10,20)
--
CREATE TABLE ov_relations (n int, name text, a int, b int);
INSERT INTO ov_relations VALUES
  (1, 'before', 2, 5),
  (2, 'meets', 5, 10),
  (3, 'overlaps', 5, 15),
  (4, 'finished by', 5, 20),
  (5, 'contains', 5, 25),
  (6, 'started by', 10, 25),
  (7, 'equals', 10, 20),
  (8, 'starts', 10, 15),
  (9, 'during', 12, 18),
  (10, 'finishes', 15, 20),
  (11, 'overlapped by', 15, 25),
  (12, 'met by', 20, 25),
  (13, 'after', 22, 25);
CREATE TABLE ov_results (n int, op text, r text);
DO $$
DECLARE
  rel record;
  c text;
BEGIN
  FOR rel IN SELECT * FROM ov_relations LOOP
    FOREACH c IN ARRAY ARRAY['update', 'delete', 'until', 'until del',
                             'replace', 'fill', 'error', 'default'] LOOP
      DELETE FROM ov;
      INSERT INTO ov VALUES ('[1,1]', may(rel.a, rel.b), 1);
      BEGIN
        CASE c
          WHEN 'update' THEN
            UPDATE ov FOR PORTION OF valid_at FROM '2026-05-10' TO '2026-05-20'
              SET rate = 2 WHERE id = '[1,1]';
          WHEN 'delete' THEN
            DELETE FROM ov FOR PORTION OF valid_at FROM '2026-05-10' TO '2026-05-20'
              WHERE id = '[1,1]';
          WHEN 'until' THEN
            UPDATE ov FOR PORTION OF valid_at FROM '2026-05-10' UNTIL CHANGED
              SET rate = 2 WHERE id = '[1,1]';
          WHEN 'until del' THEN
            DELETE FROM ov FOR PORTION OF valid_at FROM '2026-05-10' UNTIL CHANGED
              WHERE id = '[1,1]';
          WHEN 'replace' THEN
            INSERT INTO ov VALUES ('[1,1]', may(10,20), 2) ON OVERLAP REPLACE;
          WHEN 'fill' THEN
            INSERT INTO ov VALUES ('[1,1]', may(10,20), 2) ON OVERLAP FILL;
          WHEN 'error' THEN
            INSERT INTO ov VALUES ('[1,1]', may(10,20), 2) ON OVERLAP ERROR;
          WHEN 'default' THEN
            INSERT INTO ov VALUES ('[1,1]', may(10,20), 2);
        END CASE;
        INSERT INTO ov_results VALUES (rel.n, c, ov_show());
      EXCEPTION WHEN exclusion_violation THEN
        INSERT INTO ov_results VALUES (rel.n, c, 'ERROR');
      END;
    END LOOP;
  END LOOP;
END $$;
SELECT l.n, l.name, l.a || '-' || l.b AS existing,
       max(r) FILTER (WHERE op = 'update') AS update,
       max(r) FILTER (WHERE op = 'delete') AS delete,
       max(r) FILTER (WHERE op = 'until') AS until_changed,
       max(r) FILTER (WHERE op = 'until del') AS delete_until_changed
  FROM ov_relations l JOIN ov_results USING (n) GROUP BY 1, 2, 3 ORDER BY 1;
SELECT l.n, l.name, l.a || '-' || l.b AS existing,
       max(r) FILTER (WHERE op = 'replace') AS replace,
       max(r) FILTER (WHERE op = 'fill') AS fill,
       max(r) FILTER (WHERE op = 'error') AS error,
       max(r) FILTER (WHERE op = 'default') AS default
  FROM ov_relations l JOIN ov_results USING (n) GROUP BY 1, 2, 3 ORDER BY 1;
DROP TABLE ov_relations, ov_results;

--
-- Several rows and a gap: 1:2-8 2:8-12 3:15-25, portion [5,18)
--
SELECT ov_reset();
UPDATE ov FOR PORTION OF valid_at FROM '2026-05-05' TO '2026-05-18' SET rate = 9;
SELECT ov_show();
SELECT ov_reset();
DELETE FROM ov FOR PORTION OF valid_at FROM '2026-05-05' TO '2026-05-18';
SELECT ov_show();
SELECT ov_reset();
INSERT INTO ov VALUES ('[1,1]', may(5,18), 9) ON OVERLAP REPLACE RETURNING *;
SELECT ov_show();
SELECT ov_reset();
INSERT INTO ov VALUES ('[1,1]', may(5,18), 9) ON OVERLAP FILL RETURNING *;
SELECT ov_show();
-- several gaps: one row for each, and each one counts
INSERT INTO ov VALUES ('[1,1]', may(1,30), 8) ON OVERLAP FILL;
SELECT ov_show();
-- nothing left to fill
INSERT INTO ov VALUES ('[1,1]', may(1,30), 7) ON OVERLAP FILL RETURNING *;
SELECT ov_show();
-- other keys are not affected
INSERT INTO ov VALUES ('[2,2]', may(1,30), 7) ON OVERLAP REPLACE;
SELECT ov_show(1), ov_show(2);

--
-- UNTIL CHANGED
--
SELECT ov_reset();
-- only the row containing the day changes, and only up to its end
UPDATE ov FOR PORTION OF valid_at FROM '2026-05-05' UNTIL CHANGED
  SET rate = 9 WHERE id = '[1,1]' RETURNING *;
SELECT ov_show();
-- the day is in the gap
UPDATE ov FOR PORTION OF valid_at FROM '2026-05-13' UNTIL CHANGED SET rate = 9;
-- with an alias
DELETE FROM ov FOR PORTION OF valid_at FROM '2026-05-20' UNTIL CHANGED AS t
  WHERE t.id = '[1,1]';
SELECT ov_show();
DELETE FROM ov FOR PORTION OF valid_at FROM '2026-05-17' UNTIL CHANGED t
  WHERE t.id = '[1,1]';
SELECT ov_show();
-- unbounded rows, and an unbounded start
INSERT INTO ov VALUES ('[3,3]', '(,)', 1);
UPDATE ov FOR PORTION OF valid_at FROM '2026-05-10' UNTIL CHANGED SET rate = 2
  WHERE id = '[3,3]';
UPDATE ov FOR PORTION OF valid_at FROM NULL UNTIL CHANGED SET rate = 3
  WHERE id = '[3,3]';
SELECT * FROM ov WHERE id = '[3,3]' ORDER BY valid_at;
-- parameters
PREPARE until_changed(date, int) AS
  UPDATE ov FOR PORTION OF valid_at FROM $1 UNTIL CHANGED SET rate = $2
  WHERE id = '[3,3]' RETURNING *;
EXECUTE until_changed('2026-06-01', 4);
DEALLOCATE until_changed;
EXPLAIN (COSTS OFF)
UPDATE ov FOR PORTION OF valid_at FROM '2026-05-10' UNTIL CHANGED SET rate = 2
  WHERE id = '[3,3]';
-- not for multiranges
CREATE TABLE ov_mr (id int4range, valid_at datemultirange, rate int,
                    PRIMARY KEY (id, valid_at WITHOUT OVERLAPS));
UPDATE ov_mr FOR PORTION OF valid_at FROM '2026-05-10' UNTIL CHANGED SET rate = 2;
-- the new words are not reserved
CREATE TEMP TABLE changed (changed int, fill int, overlap int, until int);
SELECT 1 changed, 2 fill, 3 overlap;
SELECT changed, fill, overlap, until FROM changed changed;
DROP TABLE changed;

--
-- Multiranges
--
INSERT INTO ov_mr VALUES ('[1,1]', datemultirange(may(2,8), may(12,20)), 1);
INSERT INTO ov_mr VALUES ('[1,1]', datemultirange(may(5,14), may(18,25)), 2)
  ON OVERLAP REPLACE;
SELECT * FROM ov_mr ORDER BY valid_at;
INSERT INTO ov_mr VALUES ('[1,1]', datemultirange(may(1,30)), 3) ON OVERLAP FILL
  RETURNING *;
SELECT * FROM ov_mr ORDER BY valid_at;
DROP TABLE ov_mr;

--
-- Several source rows
--
SELECT ov_reset();
-- both hit the same row
INSERT INTO ov VALUES ('[1,1]', may(17,19), 5), ('[1,1]', may(21,23), 6)
  ON OVERLAP REPLACE;
SELECT ov_show();
-- adjacent rows
INSERT INTO ov VALUES ('[1,1]', may(3,5), 5), ('[1,1]', may(5,9), 6),
                      ('[1,1]', may(1,3), 7)
  ON OVERLAP REPLACE;
SELECT ov_show();
-- the source rows overlap each other
INSERT INTO ov VALUES ('[1,1]', may(3,6), 5), ('[1,1]', may(5,9), 6)
  ON OVERLAP REPLACE;
INSERT INTO ov SELECT '[4,4]', may(g, g + 2), g FROM generate_series(1, 3) g
  ON OVERLAP REPLACE;
SELECT ov_show(), ov_show(4);
-- with FILL, the first one wins
INSERT INTO ov VALUES ('[4,4]', may(3,6), 5), ('[4,4]', may(5,9), 6)
  ON OVERLAP FILL;
SELECT ov_show(4);
-- INSERT ... SELECT from the table itself
SELECT ov_reset();
INSERT INTO ov SELECT id, daterange(lower(valid_at), upper(valid_at) - 2), rate + 10
  FROM ov ORDER BY valid_at ON OVERLAP REPLACE;
SELECT ov_show();
-- two commands in a transaction: the later one wins
BEGIN;
INSERT INTO ov VALUES ('[1,1]', may(4,20), 7) ON OVERLAP REPLACE;
INSERT INTO ov VALUES ('[1,1]', may(6,10), 8) ON OVERLAP REPLACE;
COMMIT;
SELECT ov_show();

--
-- UPDATE ... FROM must not hit a row twice
--
SELECT ov_reset();
UPDATE ov FOR PORTION OF valid_at FROM '2026-05-03' TO '2026-05-05'
  SET rate = s.r FROM (VALUES (5), (6)) s(r) WHERE id = '[1,1]';
UPDATE ov FOR PORTION OF valid_at FROM '2026-05-03' UNTIL CHANGED
  SET rate = s.r FROM (VALUES (5), (6)) s(r) WHERE id = '[1,1]';
-- one source row for each target row is fine
UPDATE ov FOR PORTION OF valid_at FROM '2026-05-03' TO '2026-05-20'
  SET rate = s.r FROM (VALUES (1, 5), (2, 6)) s(k, r) WHERE rate = k;
SELECT ov_show();
-- a plain UPDATE works as ever
BEGIN;
UPDATE ov SET rate = 7 FROM (VALUES (5), (6)) s(r) WHERE id = '[1,1]';
ROLLBACK;
-- DELETE does the same thing for each source row, so there is no ambiguity
BEGIN;
DELETE FROM ov FOR PORTION OF valid_at FROM '2026-05-03' TO '2026-05-05'
  USING (VALUES (5), (6)) s(r) WHERE id = '[1,1]';
SELECT ov_show();
ROLLBACK;
-- the same if WITH queries change other rows; a row they have changed is
-- ignored, though, like in a plain UPDATE
WITH w AS (DELETE FROM ov WHERE id = '[9,9]')
UPDATE ov FOR PORTION OF valid_at FROM '2026-05-03' TO '2026-05-05'
  SET rate = s.r FROM (VALUES (5), (6)) s(r) WHERE id = '[1,1]';
-- the same with a BEFORE trigger, which locks the row first
CREATE FUNCTION ov_noop() RETURNS trigger LANGUAGE plpgsql AS
$$ BEGIN RETURN NEW; END $$;
CREATE TRIGGER ov_noop BEFORE UPDATE ON ov FOR EACH ROW EXECUTE FUNCTION ov_noop();
UPDATE ov FOR PORTION OF valid_at FROM '2026-05-03' TO '2026-05-05'
  SET rate = s.r FROM (VALUES (5), (6)) s(r) WHERE id = '[1,1]';
DROP TRIGGER ov_noop ON ov;

--
-- Which constraint decides
--
CREATE TABLE ov_none (id int4range, valid_at daterange, rate int);
INSERT INTO ov_none VALUES ('[1,1]', may(1,5), 1) ON OVERLAP REPLACE;
INSERT INTO ov_none VALUES ('[1,1]', may(1,5), 1) ON OVERLAP FILL;
INSERT INTO ov_none VALUES ('[1,1]', may(1,5), 1) ON OVERLAP ERROR;
-- the only UNIQUE constraint; NULL keys never overlap
ALTER TABLE ov_none ADD CONSTRAINT ov_uq UNIQUE (id, valid_at WITHOUT OVERLAPS);
INSERT INTO ov_none VALUES ('[1,1]', may(1,5), 1), (NULL, may(1,5), 1), ('[1,1]', NULL, 1);
INSERT INTO ov_none VALUES ('[1,1]', may(3,7), 2), (NULL, may(3,7), 2), ('[1,1]', NULL, 2)
  ON OVERLAP REPLACE;
INSERT INTO ov_none VALUES ('[1,1]', may(1,9), 3), (NULL, may(1,9), 3), ('[1,1]', NULL, 3)
  ON OVERLAP FILL;
SELECT * FROM ov_none ORDER BY id, valid_at, rate;
-- empty ranges are still not allowed
INSERT INTO ov_none VALUES ('[1,1]', 'empty', 3) ON OVERLAP REPLACE;
INSERT INTO ov_none VALUES ('[1,1]', 'empty', 3) ON OVERLAP FILL;
-- two constraints are ambiguous, unless one is the primary key
ALTER TABLE ov_none ADD COLUMN id2 int4range;
ALTER TABLE ov_none ADD CONSTRAINT ov_uq2 UNIQUE (id2, valid_at WITHOUT OVERLAPS);
INSERT INTO ov_none VALUES ('[1,1]', may(1,5), 1) ON OVERLAP REPLACE;
DELETE FROM ov_none;
ALTER TABLE ov_none ADD PRIMARY KEY (id, valid_at WITHOUT OVERLAPS);
INSERT INTO ov_none VALUES ('[1,1]', may(1,9), 1, '[7,7]');
INSERT INTO ov_none VALUES ('[1,1]', may(3,5), 2, '[7,7]') ON OVERLAP REPLACE;
SELECT * FROM ov_none ORDER BY id, valid_at;
-- the other constraint is enforced as usual
INSERT INTO ov_none VALUES ('[2,2]', may(3,5), 2, '[7,7]') ON OVERLAP REPLACE;
INSERT INTO ov_none VALUES ('[2,2]', may(3,5), 2, '[7,7]') ON OVERLAP FILL;
DROP TABLE ov_none;
-- a deferrable constraint
CREATE TABLE ov_def (id int4range, valid_at daterange, rate int,
  PRIMARY KEY (id, valid_at WITHOUT OVERLAPS) DEFERRABLE INITIALLY DEFERRED);
BEGIN;
INSERT INTO ov_def VALUES ('[1,1]', may(1,9), 1);
INSERT INTO ov_def VALUES ('[1,1]', may(3,5), 2) ON OVERLAP REPLACE;
INSERT INTO ov_def VALUES ('[1,1]', may(1,12), 3) ON OVERLAP FILL;
COMMIT;
SELECT * FROM ov_def ORDER BY valid_at;
DROP TABLE ov_def;
-- a generated range column cannot be cut
CREATE TABLE ov_gen (id int4range, a date, b date,
  valid_at daterange GENERATED ALWAYS AS (daterange(a, b)) STORED,
  PRIMARY KEY (id, valid_at WITHOUT OVERLAPS));
INSERT INTO ov_gen VALUES ('[1,1]', '2026-05-01', '2026-05-05') ON OVERLAP ERROR;
INSERT INTO ov_gen VALUES ('[1,1]', '2026-05-01', '2026-05-05') ON OVERLAP REPLACE;
INSERT INTO ov_gen VALUES ('[1,1]', '2026-05-01', '2026-05-05') ON OVERLAP FILL;
DROP TABLE ov_gen;

--
-- Defaults, generated columns, CHECK constraints and domains apply to each row
--
CREATE DOMAIN ov_range AS daterange CHECK (upper(VALUE) - lower(VALUE) <> 3);
CREATE TABLE ov_misc (
  id int4range,
  valid_at ov_range,
  days int GENERATED ALWAYS AS (upper(valid_at) - lower(valid_at)) STORED,
  rate int DEFAULT 42 CHECK (rate <> 13),
  PRIMARY KEY (id, valid_at WITHOUT OVERLAPS)
);
INSERT INTO ov_misc VALUES ('[1,1]', may(5,10), DEFAULT, 1);
INSERT INTO ov_misc (id, valid_at) VALUES ('[1,1]', may(1,20)) ON OVERLAP FILL RETURNING *;
INSERT INTO ov_misc (id, valid_at) VALUES ('[1,1]', may(7,9)) ON OVERLAP REPLACE RETURNING *;
SELECT * FROM ov_misc ORDER BY valid_at;
-- a leftover, or a piece, that the domain does not allow
INSERT INTO ov_misc (id, valid_at) VALUES ('[1,1]', may(13,15)) ON OVERLAP REPLACE;
INSERT INTO ov_misc (id, valid_at) VALUES ('[1,1]', may(12,23)) ON OVERLAP FILL;
INSERT INTO ov_misc VALUES ('[1,1]', may(19,30), DEFAULT, 13) ON OVERLAP FILL;
DROP TABLE ov_misc;
DROP DOMAIN ov_range;

--
-- Triggers
--
CREATE FUNCTION ov_trig() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  RAISE NOTICE '% % %: old % new %', TG_WHEN, TG_LEVEL, TG_OP,
    CASE WHEN TG_OP <> 'INSERT' AND TG_LEVEL = 'ROW' THEN OLD::text END,
    CASE WHEN TG_OP <> 'DELETE' AND TG_LEVEL = 'ROW' THEN NEW::text END;
  RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
END $$;
CREATE FUNCTION ov_trig_tab() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    RAISE NOTICE 'old table: %', (SELECT string_agg(t::text, ' ' ORDER BY valid_at) FROM old_table t);
  ELSE
    RAISE NOTICE 'new table: %', (SELECT string_agg(t::text, ' ' ORDER BY valid_at) FROM new_table t);
  END IF;
  RETURN NULL;
END $$;
-- existing rows are processed in physical order, so make sure what that is
TRUNCATE ov;
SELECT ov_reset();
CREATE TRIGGER ov_brow BEFORE INSERT OR UPDATE OR DELETE ON ov FOR EACH ROW EXECUTE FUNCTION ov_trig();
CREATE TRIGGER ov_arow AFTER INSERT OR UPDATE OR DELETE ON ov FOR EACH ROW EXECUTE FUNCTION ov_trig();
CREATE TRIGGER ov_bstmt BEFORE INSERT OR UPDATE OR DELETE ON ov FOR EACH STATEMENT EXECUTE FUNCTION ov_trig();
CREATE TRIGGER ov_astmt AFTER INSERT OR UPDATE OR DELETE ON ov FOR EACH STATEMENT EXECUTE FUNCTION ov_trig();
CREATE TRIGGER ov_ins_tab AFTER INSERT ON ov REFERENCING NEW TABLE AS new_table
  FOR EACH STATEMENT EXECUTE FUNCTION ov_trig_tab();
CREATE TRIGGER ov_del_tab AFTER DELETE ON ov REFERENCING OLD TABLE AS old_table
  FOR EACH STATEMENT EXECUTE FUNCTION ov_trig_tab();
INSERT INTO ov VALUES ('[1,1]', may(5,18), 9) ON OVERLAP REPLACE;
INSERT INTO ov VALUES ('[1,1]', may(1,27), 8) ON OVERLAP FILL;
SELECT ov_show();
DROP TRIGGER ov_brow ON ov;
DROP TRIGGER ov_arow ON ov;
DROP TRIGGER ov_bstmt ON ov;
DROP TRIGGER ov_astmt ON ov;
DROP TRIGGER ov_ins_tab ON ov;
DROP TRIGGER ov_del_tab ON ov;
-- a trigger that suppresses the DELETE leaves the period occupied
CREATE FUNCTION ov_suppress() RETURNS trigger LANGUAGE plpgsql AS
$$ BEGIN RETURN NULL; END $$;
SELECT ov_reset();
CREATE TRIGGER ov_suppress BEFORE DELETE ON ov FOR EACH ROW EXECUTE FUNCTION ov_suppress();
INSERT INTO ov VALUES ('[1,1]', may(5,18), 9) ON OVERLAP REPLACE;
DROP TRIGGER ov_suppress ON ov;
-- a trigger that suppresses a leftover would lose data
CREATE TRIGGER ov_suppress BEFORE INSERT ON ov FOR EACH ROW WHEN (NEW.rate <> 9)
  EXECUTE FUNCTION ov_suppress();
INSERT INTO ov VALUES ('[1,1]', may(5,18), 9) ON OVERLAP REPLACE;
DROP TRIGGER ov_suppress ON ov;
SELECT ov_show();
-- a trigger that changes the new row, before we look for overlaps
CREATE FUNCTION ov_change() RETURNS trigger LANGUAGE plpgsql AS
$$ BEGIN NEW.valid_at := may(1,30); RETURN NEW; END $$;
CREATE TRIGGER ov_change BEFORE INSERT ON ov FOR EACH ROW WHEN (NEW.rate = 9)
  EXECUTE FUNCTION ov_change();
INSERT INTO ov VALUES ('[1,1]', may(6,7), 9) ON OVERLAP FILL;
SELECT ov_show();
DROP TRIGGER ov_change ON ov;

--
-- Partitioned tables
--
CREATE TABLE ov_part (id int4range, valid_at daterange, rate int,
  PRIMARY KEY (id, valid_at WITHOUT OVERLAPS)) PARTITION BY LIST (id);
CREATE TABLE ov_part1 PARTITION OF ov_part FOR VALUES IN ('[1,1]');
CREATE TABLE ov_part2 (rate int, junk int, valid_at daterange NOT NULL, id int4range NOT NULL);
ALTER TABLE ov_part2 DROP COLUMN junk;
ALTER TABLE ov_part ATTACH PARTITION ov_part2 FOR VALUES IN ('[2,2]');
CREATE TRIGGER ov_del_tab AFTER DELETE ON ov_part REFERENCING OLD TABLE AS old_table
  FOR EACH STATEMENT EXECUTE FUNCTION ov_trig_tab();
CREATE TRIGGER ov_ins_tab AFTER INSERT ON ov_part REFERENCING NEW TABLE AS new_table
  FOR EACH STATEMENT EXECUTE FUNCTION ov_trig_tab();
INSERT INTO ov_part VALUES ('[1,1]', may(5,20), 1), ('[2,2]', may(5,20), 1);
INSERT INTO ov_part VALUES ('[1,1]', may(8,12), 2), ('[2,2]', may(8,12), 2)
  ON OVERLAP REPLACE RETURNING tableoid::regclass, *;
INSERT INTO ov_part VALUES ('[1,1]', may(1,30), 3), ('[2,2]', may(1,30), 3)
  ON OVERLAP FILL RETURNING tableoid::regclass, *;
SELECT tableoid::regclass, * FROM ov_part ORDER BY id, valid_at;
-- directly into a partition
INSERT INTO ov_part2 (id, valid_at, rate) VALUES ('[2,2]', may(2,29), 4) ON OVERLAP REPLACE;
SELECT tableoid::regclass, * FROM ov_part WHERE id = '[2,2]' ORDER BY id, valid_at;
DELETE FROM ov_part WHERE id = '[2,2]';
-- an ambiguous UPDATE that moves the row to another partition
UPDATE ov_part FOR PORTION OF valid_at FROM '2026-05-03' TO '2026-05-04'
  SET id = s.k FROM (VALUES (int4range '[2,2]'), (int4range '[2,2]')) s(k)
  WHERE id = '[1,1]' AND rate = 3;
CREATE TRIGGER ov_noop BEFORE UPDATE ON ov_part FOR EACH ROW EXECUTE FUNCTION ov_noop();
UPDATE ov_part FOR PORTION OF valid_at FROM '2026-05-03' TO '2026-05-04'
  SET id = s.k FROM (VALUES (int4range '[2,2]'), (int4range '[2,2]')) s(k)
  WHERE id = '[1,1]' AND rate = 3;
DROP TABLE ov_part;

--
-- Foreign keys: no gap may remain under a referencing row
--
CREATE TABLE ov_fk (id int4range, valid_at daterange, ov_id int4range,
  FOREIGN KEY (ov_id, PERIOD valid_at) REFERENCES ov (id, PERIOD valid_at));
SELECT ov_reset();
INSERT INTO ov_fk VALUES ('[1,1]', may(3,11), '[1,1]');
INSERT INTO ov VALUES ('[1,1]', may(5,18), 9) ON OVERLAP REPLACE;
SELECT ov_show();
DROP TABLE ov_fk;

--
-- Views and rules
--
CREATE VIEW ov_view AS SELECT rate, valid_at AS during, id FROM ov WHERE rate < 100;
SELECT ov_reset();
INSERT INTO ov_view VALUES (9, may(5,18), '[1,1]') ON OVERLAP REPLACE RETURNING *;
INSERT INTO ov_view VALUES (8, may(1,30), '[1,1]') ON OVERLAP FILL RETURNING *;
SELECT ov_show();
-- a row that the view doesn't show must not be cut by REPLACE
UPDATE ov SET rate = 100 WHERE rate = 9;
INSERT INTO ov_view VALUES (9, may(6,7), '[1,1]') ON OVERLAP REPLACE;
SELECT ov_show();
DROP VIEW ov_view;
CREATE VIEW ov_view AS SELECT rate, valid_at, id FROM ov;
CREATE TRIGGER ov_view_trig INSTEAD OF INSERT ON ov_view FOR EACH ROW EXECUTE FUNCTION ov_noop();
INSERT INTO ov_view VALUES (9, may(6,7), '[1,1]') ON OVERLAP REPLACE;
DROP VIEW ov_view;
-- tables with rules
CREATE TABLE ov_log (what text);
CREATE RULE ov_rule AS ON DELETE TO ov DO ALSO INSERT INTO ov_log VALUES ('delete');
INSERT INTO ov VALUES ('[1,1]', may(5,18), 9) ON OVERLAP REPLACE;
INSERT INTO ov VALUES ('[1,1]', may(5,18), 9) ON OVERLAP FILL;
DROP RULE ov_rule ON ov;
CREATE RULE ov_rule AS ON INSERT TO ov DO ALSO INSERT INTO ov_log VALUES ('insert');
INSERT INTO ov VALUES ('[1,1]', may(5,18), 9) ON OVERLAP FILL;
DROP RULE ov_rule ON ov;
-- deparsing
CREATE RULE ov_rule AS ON INSERT TO ov_log DO ALSO (
  INSERT INTO ov VALUES ('[5,5]', '[2026-05-01,2026-05-10)', 1) ON OVERLAP REPLACE;
  INSERT INTO ov VALUES ('[5,5]', '[2026-05-01,2026-05-20)', 2) ON OVERLAP FILL;
  INSERT INTO ov VALUES ('[5,5]', '[2026-05-21,2026-05-25)', 3) ON OVERLAP ERROR;
  UPDATE ov FOR PORTION OF valid_at FROM '2026-05-05' UNTIL CHANGED SET rate = 4
    WHERE id = '[5,5]';
  DELETE FROM ov FOR PORTION OF valid_at FROM '2026-05-23' UNTIL CHANGED
    WHERE id = '[5,5]'
);
SELECT pg_get_ruledef(oid, true) FROM pg_rewrite WHERE rulename = 'ov_rule';
INSERT INTO ov_log VALUES ('x');
SELECT ov_show(5);
DROP TABLE ov_log;

--
-- EXPLAIN
--
EXPLAIN (COSTS OFF)
INSERT INTO ov VALUES ('[1,1]', may(5,18), 9) ON OVERLAP REPLACE;
EXPLAIN (COSTS OFF)
INSERT INTO ov VALUES ('[1,1]', may(5,18), 9) ON OVERLAP FILL;
EXPLAIN (COSTS OFF)
INSERT INTO ov VALUES ('[1,1]', may(5,18), 9) ON OVERLAP ERROR;

--
-- Within a CTE
--
SELECT ov_reset();
WITH n AS (
  INSERT INTO ov VALUES ('[1,1]', may(5,18), 9) ON OVERLAP FILL RETURNING valid_at
), r AS (
  INSERT INTO ov VALUES ('[6,6]', may(5,18), 9) ON OVERLAP REPLACE RETURNING valid_at
)
SELECT (SELECT count(*) FROM n), (SELECT count(*) FROM r);
SELECT ov_show();

--
-- Privileges and row-level security
--
SELECT ov_reset();
CREATE ROLE regress_overlap_user;
GRANT INSERT ON ov TO regress_overlap_user;
GRANT EXECUTE ON FUNCTION may TO regress_overlap_user;
SET ROLE regress_overlap_user;
INSERT INTO ov VALUES ('[1,1]', may(5,18), 9) ON OVERLAP REPLACE;	-- fail
INSERT INTO ov VALUES ('[1,1]', may(5,18), 9) ON OVERLAP FILL;
RESET ROLE;
GRANT DELETE ON ov TO regress_overlap_user;
SET ROLE regress_overlap_user;
INSERT INTO ov VALUES ('[1,1]', may(5,18), 9) ON OVERLAP REPLACE;
RESET ROLE;
SELECT ov_show();
-- only rows with small rates may be deleted, or inserted
ALTER TABLE ov ENABLE ROW LEVEL SECURITY;
CREATE POLICY ov_ins ON ov FOR INSERT TO regress_overlap_user WITH CHECK (rate <> 3);
CREATE POLICY ov_del ON ov FOR DELETE TO regress_overlap_user USING (rate <> 1);
SET ROLE regress_overlap_user;
INSERT INTO ov VALUES ('[1,1]', may(3,6), 8) ON OVERLAP REPLACE;	-- fail, old row
INSERT INTO ov VALUES ('[1,1]', may(16,20), 8) ON OVERLAP REPLACE;	-- fail, leftover
INSERT INTO ov VALUES ('[1,1]', may(26,29), 3) ON OVERLAP REPLACE;	-- fail, new row
INSERT INTO ov VALUES ('[1,1]', may(7,17), 8) ON OVERLAP REPLACE;
RESET ROLE;
SELECT ov_show();
DROP POLICY ov_ins ON ov;
DROP POLICY ov_del ON ov;
ALTER TABLE ov DISABLE ROW LEVEL SECURITY;
DROP OWNED BY regress_overlap_user;
DROP ROLE regress_overlap_user;

--
-- Random commands, compared with a model that stores each day by itself
--
CREATE TABLE ov_model (id int, d date, rate int, PRIMARY KEY (id, d));
CREATE FUNCTION ov_fuzz(steps int, seed float) RETURNS text LANGUAGE plpgsql AS $$
DECLARE
  base date := '2026-01-01';
  op int; k int; a date; b date; v int; e date; n bigint;
  key int4range;
  bad int := 0;
BEGIN
  PERFORM setseed(seed);
  DELETE FROM ov;
  DELETE FROM ov_model;
  FOR i IN 1..steps LOOP
    op := 1 + floor(random() * 8);
    k := 1 + floor(random() * 3);
    key := int4range(k, k, '[]');
    a := base + floor(random() * 60)::int;
    b := a + 1 + floor(random() * 25)::int;
    v := floor(random() * 4);
    CASE op
      WHEN 1 THEN
        UPDATE ov FOR PORTION OF valid_at FROM a TO b SET rate = v WHERE id = key;
        UPDATE ov_model SET rate = v WHERE id = k AND d >= a AND d < b;
      WHEN 2 THEN
        DELETE FROM ov FOR PORTION OF valid_at FROM a TO b WHERE id = key;
        DELETE FROM ov_model WHERE id = k AND d >= a AND d < b;
      WHEN 3 THEN
        INSERT INTO ov VALUES (key, daterange(a, b), v) ON OVERLAP REPLACE;
        DELETE FROM ov_model WHERE id = k AND d >= a AND d < b;
        INSERT INTO ov_model SELECT k, a + g, v FROM generate_series(0, b - a - 1) g;
      WHEN 4 THEN
        INSERT INTO ov VALUES (key, daterange(a, b), v) ON OVERLAP FILL;
        INSERT INTO ov_model SELECT k, a + g, v FROM generate_series(0, b - a - 1) g
          ON CONFLICT DO NOTHING;
      WHEN 5 THEN
        BEGIN
          INSERT INTO ov VALUES (key, daterange(a, b), v) ON OVERLAP ERROR;
          INSERT INTO ov_model SELECT k, a + g, v FROM generate_series(0, b - a - 1) g;
        EXCEPTION
          WHEN exclusion_violation THEN
            IF NOT EXISTS (SELECT FROM ov_model WHERE id = k AND d >= a AND d < b) THEN
              bad := bad + 1;
            END IF;
          WHEN unique_violation THEN
            bad := bad + 1;
        END;
      WHEN 6 THEN
        SELECT upper(valid_at) INTO e FROM ov WHERE id = key AND valid_at @> a;
        UPDATE ov FOR PORTION OF valid_at FROM a UNTIL CHANGED SET rate = v WHERE id = key;
        UPDATE ov_model SET rate = v WHERE id = k AND d >= a AND d < e;
      WHEN 7 THEN
        SELECT upper(valid_at) INTO e FROM ov WHERE id = key AND valid_at @> a;
        DELETE FROM ov FOR PORTION OF valid_at FROM a UNTIL CHANGED WHERE id = key;
        DELETE FROM ov_model WHERE id = k AND d >= a AND d < e;
      WHEN 8 THEN
        -- several source rows that can cut the same rows
        INSERT INTO ov VALUES (key, daterange(a, a + 3), v), (key, daterange(a + 5, a + 9), v + 10)
          ON OVERLAP REPLACE;
        DELETE FROM ov_model WHERE id = k AND (d >= a AND d < a + 3 OR d >= a + 5 AND d < a + 9);
        INSERT INTO ov_model SELECT k, a + g, v FROM generate_series(0, 2) g;
        INSERT INTO ov_model SELECT k, a + g, v + 10 FROM generate_series(5, 8) g;
    END CASE;
    SELECT count(*) INTO n FROM
      (SELECT lower(id) AS id, d::date, rate
         FROM ov, generate_series(lower(valid_at), upper(valid_at) - 1, interval '1 day') d) t
      FULL JOIN ov_model m USING (id, d)
      WHERE t.rate IS DISTINCT FROM m.rate;
    IF n > 0 THEN
      bad := bad + 1;
    END IF;
  END LOOP;
  RETURN format('%s steps, %s wrong', steps, bad);
END $$;
SELECT s, ov_fuzz(200, s) FROM unnest(ARRAY[0.11, 0.22, 0.33, 0.44, 0.55]) s;
DROP FUNCTION ov_fuzz;
DROP TABLE ov_model;

DROP TABLE ov;
DROP FUNCTION may, ov_show, ov_reset, ov_noop, ov_trig, ov_trig_tab, ov_suppress, ov_change;
RESET datestyle;
