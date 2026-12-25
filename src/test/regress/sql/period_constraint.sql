--
-- Constraints on periods
--
CREATE SCHEMA period_constraint;
SET search_path = period_constraint, public;
SET datestyle TO ISO, YMD;

--
-- Keys on periods are checked at the end of each statement
--
CREATE VIEW keys AS
  SELECT indrelid::regclass AS tab, conname, indimmediate, indstmtend, condeferrable
  FROM pg_index JOIN pg_constraint ON conindid = indexrelid AND contype IN ('p', 'u')
  WHERE connamespace = 'period_constraint'::regnamespace;
CREATE TABLE se (id int4range, a int, b int, v int, d1 date, d2 date, PERIOD FOR p (d1, d2),
  CONSTRAINT se_pk PRIMARY KEY (id, p WITHOUT OVERLAPS));
CREATE TABLE se_range (id int4range, p daterange, CONSTRAINT se_range_pk PRIMARY KEY (id, p WITHOUT OVERLAPS));
CREATE TABLE se_def (id int4range, d1 date, d2 date, PERIOD FOR p (d1, d2),
  CONSTRAINT se_def_pk PRIMARY KEY (id, p WITHOUT OVERLAPS) DEFERRABLE);
CREATE TABLE se_uniq (id int4range, d1 date, d2 date, PERIOD FOR p (d1, d2),
  CONSTRAINT se_uniq_key UNIQUE (id, p WITHOUT OVERLAPS));
CREATE TABLE se_like (LIKE se INCLUDING ALL);
SELECT * FROM keys ORDER BY tab::text COLLATE "C";

-- move adjacent rows, in both directions
INSERT INTO se SELECT '[1,1]', 0, 0, i, date '2020-01-01' + i, date '2020-01-01' + i + 1 FROM generate_series(1, 5) i;
UPDATE se SET d1 = d1 + 1, d2 = d2 + 1;
UPDATE se SET d1 = d1 - 1, d2 = d2 - 1;
SELECT v, d1, d2 FROM se ORDER BY v;
-- swap two rows
UPDATE se SET d1 = CASE v WHEN 1 THEN date '2020-01-03' ELSE date '2020-01-02' END,
              d2 = CASE v WHEN 1 THEN date '2020-01-04' ELSE date '2020-01-03' END WHERE v IN (1, 2);
SELECT v, d1, d2 FROM se ORDER BY v;
-- a range column still fails
INSERT INTO se_range SELECT '[1,1]', daterange(date '2020-01-01' + i, date '2020-01-01' + i + 1) FROM generate_series(1, 5) i;
UPDATE se_range SET p = daterange(lower(p) + 1, upper(p) + 1);  -- fail

-- real conflicts
UPDATE se SET d2 = d2 + 1;  -- fail
INSERT INTO se VALUES ('[1,1]', 0, 0, 9, '2020-01-01', '2020-01-10');  -- fail
INSERT INTO se VALUES ('[2,2]', 0, 0, 1, '2020-01-01', '2020-01-10'), ('[2,2]', 0, 0, 2, '2020-01-02', '2020-01-03');  -- fail
INSERT INTO se_uniq VALUES ('[1,1]', '2020-01-01', '2020-01-05'), ('[1,1]', '2020-01-02', '2020-01-03');  -- fail
INSERT INTO se_uniq VALUES (NULL, '2020-01-01', '2020-01-05'), (NULL, '2020-01-02', '2020-01-03');
-- the end of the statement counts, not the end of the transaction
BEGIN;
INSERT INTO se VALUES ('[1,1]', 0, 0, 9, '2020-01-01', '2020-01-10');  -- fail
ROLLBACK;
-- the constraint isn't deferrable
SET CONSTRAINTS se_pk DEFERRED;  -- fail
BEGIN;
SET CONSTRAINTS ALL DEFERRED;
INSERT INTO se VALUES ('[1,1]', 0, 0, 9, '2020-01-01', '2020-01-10');  -- fail
ROLLBACK;
COPY se (id, v, d1, d2) FROM stdin;  -- fail
[3,3]	1	2020-01-01	2020-01-05
[3,3]	2	2020-01-02	2020-01-03
\.
-- a trigger sees the change of its own statement as finished
CREATE FUNCTION se_trg() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO se VALUES (NEW.id, 0, 0, 99, NEW.d1, NEW.d2);
  RETURN NULL;
END $$;
CREATE TRIGGER se_trg AFTER INSERT ON se FOR EACH ROW WHEN (NEW.v = 50) EXECUTE FUNCTION se_trg();
INSERT INTO se VALUES ('[4,4]', 0, 0, 50, '2020-01-01', '2020-01-05');  -- fail
DROP TRIGGER se_trg ON se;

-- never unchecked, not even if the trigger doesn't fire
ALTER TABLE se DISABLE TRIGGER ALL;
INSERT INTO se VALUES ('[1,1]', 0, 0, 9, '2020-01-01', '2020-01-10');  -- fail
ALTER TABLE se ENABLE TRIGGER ALL;
SET session_replication_role = replica;
INSERT INTO se VALUES ('[1,1]', 0, 0, 9, '2020-01-01', '2020-01-10');  -- fail
RESET session_replication_role;

-- ON CONFLICT and ON OVERLAP
INSERT INTO se VALUES ('[1,1]', 0, 0, 9, '2020-01-01', '2020-01-10') ON CONFLICT DO NOTHING;
INSERT INTO se VALUES ('[1,1]', 0, 0, 9, '2020-01-01', '2020-01-10') ON CONFLICT ON CONSTRAINT se_pk DO NOTHING;
INSERT INTO se VALUES ('[5,5]', 0, 0, 1, '2020-01-01', '2020-01-10'), ('[5,5]', 0, 0, 2, '2020-01-02', '2020-01-10')
  ON CONFLICT DO NOTHING;
SELECT v, d1, d2 FROM se WHERE id = '[5,5]';
INSERT INTO se VALUES ('[5,5]', 0, 0, 3, '2020-01-05', '2020-01-20') ON OVERLAP FILL;
INSERT INTO se VALUES ('[5,5]', 0, 0, 4, '2020-01-08', '2020-01-12') ON OVERLAP REPLACE;
SELECT v, d1, d2 FROM se WHERE id = '[5,5]' ORDER BY d1;
INSERT INTO se VALUES ('[5,5]', 0, 0, 5, '2020-01-05', '2020-01-20') ON OVERLAP ERROR;  -- fail

-- the default replica identity still works
CREATE PUBLICATION period_constraint_pub FOR TABLE se WITH (publish_generated_columns = stored);
SELECT relreplident FROM pg_class WHERE oid = 'se'::regclass;
UPDATE se SET v = v WHERE id = '[5,5]';
DROP PUBLICATION period_constraint_pub;

-- REINDEX and changing a column's type keep it
REINDEX TABLE se;
REINDEX TABLE CONCURRENTLY se;
ALTER TABLE se ALTER COLUMN v TYPE bigint, ALTER COLUMN id TYPE int4range USING id;
SELECT * FROM keys WHERE tab = 'se'::regclass;
UPDATE se SET d1 = d1 + 1, d2 = d2 + 1 WHERE id = '[1,1]';

-- partitions, also if attached
CREATE TABLE se_part (id int4range, v int, d1 date, d2 date, PERIOD FOR p (d1, d2),
  CONSTRAINT se_part_pk PRIMARY KEY (id, p WITHOUT OVERLAPS)) PARTITION BY LIST (id);
CREATE TABLE se_part1 PARTITION OF se_part FOR VALUES IN ('[1,1]');
CREATE TABLE se_part2 (v int, d2 date, PERIOD FOR p (d1, d2), d1 date, id int4range NOT NULL,
  CONSTRAINT se_part2_pk PRIMARY KEY (id, p WITHOUT OVERLAPS));
ALTER TABLE se_part ATTACH PARTITION se_part2 FOR VALUES IN ('[2,2]');
SELECT * FROM keys WHERE tab::text LIKE 'se_part%' ORDER BY tab::text COLLATE "C";
INSERT INTO se_part SELECT int4range(k, k + 1), i, date '2020-01-01' + i, date '2020-01-01' + i + 1
  FROM generate_series(1, 5) i, generate_series(1, 2) k;
UPDATE se_part SET d1 = d1 + 1, d2 = d2 + 1;
UPDATE se_part SET id = '[2,2]';  -- fail

