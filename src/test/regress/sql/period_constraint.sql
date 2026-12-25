--
-- Constraints on periods: checks at the end of the statement, referential
-- actions, and WITHOUT GAPS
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

--
-- Referential actions
--
CREATE TABLE pa (id int4range, d1 date, d2 date, note text, PERIOD FOR p (d1, d2),
  CONSTRAINT pa_pk PRIMARY KEY (id, p WITHOUT OVERLAPS));
CREATE TABLE ch (cid int4range, id int4range DEFAULT '[9,9]', note text, d1 date, d2 date, PERIOD FOR q (d1, d2),
  CONSTRAINT ch_pk PRIMARY KEY (cid, q WITHOUT OVERLAPS));
CREATE VIEW chv AS SELECT cid, id, note, d1, d2 FROM ch ORDER BY cid, d1;
CREATE PROCEDURE fill() LANGUAGE sql AS $$
  TRUNCATE pa, ch;
  INSERT INTO pa VALUES ('[1,1]', '2020-01-01', '2020-02-01', 'a'), ('[1,1]', '2020-02-01', '2020-03-01', 'b'),
    ('[2,2]', '2020-01-01', '2021-01-01', 'c'), ('[9,9]', '2000-01-01', 'infinity', 'default');
  INSERT INTO ch VALUES ('[1,1]', '[1,1]', 'x', '2020-01-10', '2020-02-20'), ('[2,2]', '[2,2]', 'y', '2020-01-10', '2020-02-20');
$$;

ALTER TABLE ch ADD CONSTRAINT ch_fk FOREIGN KEY (id, PERIOD q) REFERENCES pa (id, PERIOD p)
  ON DELETE SET NULL (id, q);  -- fail
ALTER TABLE ch ADD CONSTRAINT ch_fk FOREIGN KEY (id, PERIOD q) REFERENCES pa (id, PERIOD p)
  ON DELETE CASCADE ON UPDATE CASCADE;
SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conname = 'ch_fk';

-- ON DELETE CASCADE: only the part that is lost
CALL fill();
DELETE FROM pa WHERE note = 'a';
SELECT * FROM chv;
DELETE FROM pa FOR PORTION OF p FROM '2020-02-05' TO '2020-02-10' WHERE id = '[1,1]';
SELECT * FROM chv;
DELETE FROM pa FOR PORTION OF p FROM '2020-01-15' TO NULL;
SELECT * FROM chv;
DELETE FROM pa;
SELECT * FROM chv;
-- nothing is lost if another row takes over
CALL fill();
WITH d AS (DELETE FROM pa WHERE note = 'c' RETURNING *)
  INSERT INTO pa SELECT id, d1, d2, 'new' FROM d;
SELECT * FROM chv;

-- ON UPDATE CASCADE
CALL fill();
UPDATE pa SET id = '[3,3]' WHERE note = 'a';
SELECT * FROM chv;
UPDATE pa FOR PORTION OF p FROM '2020-02-05' TO '2020-02-10' SET id = '[4,4]' WHERE id = '[1,1]';
SELECT * FROM chv;
UPDATE pa SET note = 'new';
UPDATE pa SET d1 = '2019-01-01' WHERE id = '[2,2]';
UPDATE pa SET d1 = '2020-01-15' WHERE id = '[2,2]';  -- fail, part of the period is lost
UPDATE pa SET id = '[5,5]', d1 = '2020-01-15' WHERE id = '[2,2]';  -- fail, likewise
UPDATE pa SET id = '[5,5]', d1 = '2020-01-10' WHERE id = '[2,2]';
SELECT * FROM chv;
-- keys that change places
CALL fill();
UPDATE pa SET id = CASE WHEN note = 'c' THEN int4range '[1,1]' ELSE '[2,2]' END WHERE note <> 'default';  -- fail
UPDATE pa SET id = int4range(lower(id) + 1, upper(id) + 1) WHERE note <> 'default';  -- fail
DELETE FROM ch WHERE id = '[2,2]';
UPDATE pa SET id = int4range(lower(id) + 1, upper(id) + 1) WHERE note <> 'default';  -- fail, in doubt
DELETE FROM ch;
UPDATE pa SET id = int4range(lower(id) + 1, upper(id) + 1) WHERE note <> 'default';

ALTER TABLE ch DROP CONSTRAINT ch_fk;
ALTER TABLE ch ADD CONSTRAINT ch_fk FOREIGN KEY (id, PERIOD q) REFERENCES pa (id, PERIOD p)
  ON DELETE SET NULL ON UPDATE SET NULL;
CALL fill();
DELETE FROM pa FOR PORTION OF p FROM '2020-02-05' TO '2020-02-10' WHERE id = '[1,1]';
SELECT * FROM chv;
UPDATE pa FOR PORTION OF p FROM '2020-01-15' TO '2020-01-16' SET id = '[5,5]' WHERE id = '[2,2]';
SELECT * FROM chv;
UPDATE pa SET d1 = '2020-01-20' WHERE id = '[2,2]' AND d2 = '2021-01-01';
SELECT * FROM chv;
DELETE FROM pa WHERE id = '[1,1]';
SELECT * FROM chv;

ALTER TABLE ch DROP CONSTRAINT ch_fk;
ALTER TABLE ch ADD CONSTRAINT ch_fk FOREIGN KEY (id, PERIOD q) REFERENCES pa (id, PERIOD p)
  ON DELETE SET DEFAULT ON UPDATE SET DEFAULT;
CALL fill();
DELETE FROM pa FOR PORTION OF p FROM '2020-02-05' TO '2020-02-10' WHERE id = '[1,1]';
UPDATE pa SET id = '[5,5]' WHERE id = '[2,2]';
SELECT * FROM chv;
DELETE FROM pa FOR PORTION OF p FROM '2020-02-01' TO '2020-02-15' WHERE id = '[9,9]';  -- fail
DELETE FROM pa FOR PORTION OF p FROM '2020-05-01' TO '2020-06-15' WHERE id = '[9,9]';

-- RESTRICT fails if a referenced point in time is lost, even if deferred
ALTER TABLE ch DROP CONSTRAINT ch_fk;
ALTER TABLE ch ADD CONSTRAINT ch_fk FOREIGN KEY (id, PERIOD q) REFERENCES pa (id, PERIOD p)
  ON DELETE RESTRICT ON UPDATE RESTRICT DEFERRABLE INITIALLY DEFERRED;
CALL fill();
BEGIN;
DELETE FROM pa WHERE note = 'b';  -- fail
ROLLBACK;
BEGIN;
DELETE FROM pa FOR PORTION OF p FROM '2020-02-05' TO '2020-02-10' WHERE id = '[1,1]';  -- fail
ROLLBACK;
BEGIN;
UPDATE pa FOR PORTION OF p FROM '2020-02-05' TO '2020-02-10' SET id = '[7,7]' WHERE id = '[1,1]';  -- fail
ROLLBACK;
BEGIN;
UPDATE pa SET d2 = '2020-02-19' WHERE note = 'b';  -- fail
ROLLBACK;
UPDATE pa SET d2 = '2020-02-20' WHERE note = 'b';
UPDATE pa FOR PORTION OF p FROM '2020-02-05' TO '2020-02-10' SET note = 'new' WHERE id = '[1,1]';
DELETE FROM pa FOR PORTION OF p FROM NULL TO '2020-01-10' WHERE id = '[1,1]';
SELECT id, note, p FROM pa WHERE id = '[1,1]' ORDER BY p;

-- two columns, actions on one of them
CREATE TABLE pa2 (a int4range, b int4range, d1 date, d2 date, PERIOD FOR p (d1, d2),
  PRIMARY KEY (a, b, p WITHOUT OVERLAPS));
CREATE TABLE ch2 (a int4range, b int4range, d1 date, d2 date, PERIOD FOR p (d1, d2),
  FOREIGN KEY (a, b, PERIOD p) REFERENCES pa2 (a, b, PERIOD p) ON DELETE SET NULL (b) ON UPDATE CASCADE);
INSERT INTO pa2 VALUES ('[1,1]', '[1,1]', '2020-01-01', '2021-01-01'), ('[1,1]', '[2,2]', '2020-01-01', '2021-01-01');
INSERT INTO ch2 VALUES ('[1,1]', '[1,1]', '2020-02-01', '2020-05-01'), ('[1,1]', '[2,2]', '2020-02-01', '2020-05-01');
DELETE FROM pa2 FOR PORTION OF p FROM '2020-03-01' TO '2020-04-01' WHERE b = '[1,1]';
UPDATE pa2 FOR PORTION OF p FROM '2020-03-01' TO '2020-04-01' SET a = '[3,3]' WHERE b = '[2,2]';
SELECT * FROM ch2 ORDER BY d1, a, b;

-- ordinary range and multirange columns, and a chain of tables
CREATE TABLE c1 (id int4range, p datemultirange, PRIMARY KEY (id, p WITHOUT OVERLAPS));
CREATE TABLE c2 (id int4range, p datemultirange, PRIMARY KEY (id, p WITHOUT OVERLAPS),
  FOREIGN KEY (id, PERIOD p) REFERENCES c1 (id, PERIOD p) ON DELETE CASCADE ON UPDATE CASCADE);
CREATE TABLE c3 (id int4range, x int, p datemultirange,
  FOREIGN KEY (id, PERIOD p) REFERENCES c2 (id, PERIOD p) ON DELETE SET NULL ON UPDATE CASCADE);
INSERT INTO c1 VALUES ('[1,1]', '{[2020-01-01,2020-02-01),[2020-03-01,2020-04-01)}'), ('[1,1]', '{[2020-02-01,2020-03-01)}');
INSERT INTO c2 VALUES ('[1,1]', '{[2020-01-10,2020-03-20)}');
INSERT INTO c3 VALUES ('[1,1]', 1, '{[2020-01-20,2020-02-10),[2020-02-20,2020-03-10)}');
UPDATE c1 FOR PORTION OF p ('{[2020-01-05,2020-01-25),[2020-03-05,2020-03-07)}') SET id = '[2,2]';
SELECT * FROM c2 ORDER BY id, p;
SELECT * FROM c3 ORDER BY id, p;
DELETE FROM c1 WHERE p @> date '2020-02-01' OR p @> date '2020-01-24';
SELECT * FROM c2 ORDER BY id, p;
SELECT * FROM c3 ORDER BY id, p;
CREATE TABLE r1 (id int4range, p daterange, PRIMARY KEY (id, p WITHOUT OVERLAPS));
CREATE TABLE r2 (id int4range, d1 date, d2 date, PERIOD FOR p (d1, d2),
  FOREIGN KEY (id, PERIOD p) REFERENCES r1 (id, PERIOD p) ON DELETE CASCADE ON UPDATE SET NULL);
INSERT INTO r1 VALUES ('[1,1]', '(,)');
INSERT INTO r2 VALUES ('[1,1]', '2020-01-01', 'infinity');
DELETE FROM r1 FOR PORTION OF p FROM '2020-05-01' TO '2020-06-01';
UPDATE r1 FOR PORTION OF p FROM '2020-08-01' TO NULL SET id = '[2,2]';
SELECT * FROM r2 ORDER BY d1;

-- a generated range column that isn't a period can't be changed
CREATE TABLE gen (id int4range, d1 date, d2 date, p daterange GENERATED ALWAYS AS (daterange(d1, d2)) STORED);
ALTER TABLE gen ADD FOREIGN KEY (id, PERIOD p) REFERENCES r1 (id, PERIOD p) ON DELETE CASCADE;  -- fail
ALTER TABLE gen ADD FOREIGN KEY (id, PERIOD p) REFERENCES r1 (id, PERIOD p) ON UPDATE CASCADE;  -- fail
ALTER TABLE gen ADD FOREIGN KEY (id, PERIOD p) REFERENCES r1 (id, PERIOD p) ON DELETE SET NULL;  -- fail
ALTER TABLE gen ADD FOREIGN KEY (id, PERIOD p) REFERENCES r1 (id, PERIOD p) ON DELETE RESTRICT;

-- partitioned tables on both sides
CREATE TABLE pp (id int4range, d1 date, d2 date, PERIOD FOR p (d1, d2), PRIMARY KEY (id, p WITHOUT OVERLAPS))
  PARTITION BY LIST (id);
CREATE TABLE pp1 PARTITION OF pp FOR VALUES IN ('[1,1]', '[3,3]');
CREATE TABLE pp2 PARTITION OF pp FOR VALUES IN ('[2,2]');
CREATE TABLE cc (id int4range, d1 date, d2 date, PERIOD FOR p (d1, d2),
  FOREIGN KEY (id, PERIOD p) REFERENCES pp (id, PERIOD p) ON DELETE CASCADE ON UPDATE CASCADE) PARTITION BY LIST (id);
CREATE TABLE cc1 PARTITION OF cc FOR VALUES IN ('[1,1]');
CREATE TABLE cc2 (d2 date, id int4range, x int, d1 date, PERIOD FOR p (d1, d2));
ALTER TABLE cc2 DROP COLUMN x;
ALTER TABLE cc ATTACH PARTITION cc2 DEFAULT;
INSERT INTO pp VALUES ('[1,1]', '2020-01-01', '2021-01-01'), ('[2,2]', '2020-01-01', '2020-02-01');
INSERT INTO cc VALUES ('[1,1]', '2020-02-01', '2020-10-01'), ('[2,2]', '2020-01-01', '2020-02-01');
DELETE FROM pp FOR PORTION OF p FROM '2020-03-01' TO '2020-04-01';
UPDATE pp FOR PORTION OF p FROM '2020-05-01' TO '2020-06-01' SET id = '[2,2]';
UPDATE pp FOR PORTION OF p FROM '2020-07-01' TO '2020-08-01' SET id = '[3,3]' WHERE id = '[1,1]';
SELECT tableoid::regclass, id, p FROM cc ORDER BY p, id;

-- the action runs as the owner of the referencing table
CREATE ROLE regress_period_constraint;
GRANT USAGE ON SCHEMA period_constraint TO regress_period_constraint;
GRANT SELECT, UPDATE, DELETE, INSERT ON pp TO regress_period_constraint;
SET ROLE regress_period_constraint;
DELETE FROM pp FOR PORTION OF p FROM '2020-09-01' TO '2020-09-02';
RESET ROLE;
SELECT id, p FROM cc WHERE d1 >= '2020-08-01' ORDER BY p, id;
DROP OWNED BY regress_period_constraint;
DROP ROLE regress_period_constraint;

-- a table that refers to itself
CREATE TABLE self (id int4range, boss int4range, d1 date, d2 date, PERIOD FOR p (d1, d2),
  PRIMARY KEY (id, p WITHOUT OVERLAPS),
  FOREIGN KEY (boss, PERIOD p) REFERENCES self (id, PERIOD p) ON DELETE CASCADE ON UPDATE CASCADE);
INSERT INTO self VALUES ('[1,1]', NULL, '2020-01-01', '2021-01-01'), ('[2,2]', '[1,1]', '2020-01-01', '2021-01-01'),
  ('[3,3]', '[2,2]', '2020-01-01', '2021-01-01'), ('[4,4]', '[4,4]', '2020-01-01', '2021-01-01');
UPDATE self FOR PORTION OF p FROM '2020-05-01' TO '2020-06-01' SET id = '[8,8]' WHERE id = '[1,1]';
DELETE FROM self FOR PORTION OF p FROM '2020-03-01' TO '2020-04-01' WHERE id IN ('[1,1]', '[4,4]');
SELECT id, boss, p FROM self ORDER BY id, p;

--
-- WITHOUT GAPS
--
CREATE TABLE wg (id int4range, d1 date, d2 date, v int, PERIOD FOR p (d1, d2),
  CONSTRAINT wg_pk PRIMARY KEY (id, p WITHOUT OVERLAPS WITHOUT GAPS));
CREATE TABLE wg_uniq (id int4range, p datemultirange, CONSTRAINT wg_uniq_key UNIQUE (id, p WITHOUT OVERLAPS WITHOUT GAPS));
CREATE TABLE wg_ts (id int4range, p tstzrange, CONSTRAINT wg_ts_pk PRIMARY KEY (id, p WITHOUT OVERLAPS WITHOUT GAPS) DEFERRABLE);
CREATE TABLE wg_like (LIKE wg INCLUDING ALL);
CREATE TABLE wg_bad (id int4range, p daterange, PRIMARY KEY (id, p WITHOUT GAPS));  -- fail
SELECT indrelid::regclass AS tab, indstmtend, indwithoutgaps, condeferrable, pg_get_constraintdef(c.oid)
  FROM pg_index JOIN pg_constraint c ON conindid = indexrelid WHERE indrelid::regclass::text LIKE 'wg%' ORDER BY conname;
\d wg

INSERT INTO wg VALUES ('[1,1]', '2020-01-01', '2020-02-01', 1), ('[1,1]', '2020-02-01', '2020-03-01', 2),
  ('[2,2]', '2020-05-01', 'infinity', 1);
INSERT INTO wg VALUES ('[1,1]', '2020-04-01', '2020-05-01', 3);  -- fail
INSERT INTO wg VALUES ('[1,1]', '2020-04-01', '2020-05-01', 3), ('[1,1]', '2020-03-01', '2020-04-01', 4);
DELETE FROM wg WHERE v = 2;  -- fail
DELETE FROM wg WHERE v = 3;
DELETE FROM wg FOR PORTION OF p FROM '2020-01-10' TO '2020-01-20' WHERE id = '[1,1]';  -- fail
DELETE FROM wg FOR PORTION OF p FROM NULL TO '2020-01-20' WHERE id = '[1,1]';
UPDATE wg FOR PORTION OF p FROM '2020-02-10' TO '2020-02-20' SET v = 5 WHERE id = '[1,1]';
UPDATE wg FOR PORTION OF p FROM '2020-02-10' TO '2020-02-20' SET id = '[3,3]' WHERE id = '[1,1]';  -- fail, for the old key
UPDATE wg SET id = '[2,2]' WHERE id = '[1,1]';  -- fail, for the new key
UPDATE wg SET d1 = d1 + 1 WHERE id = '[1,1]' AND v = 5;  -- fail
UPDATE wg SET d1 = d1 + 1, d2 = d2 + 1 WHERE id = '[1,1]';
SELECT id, v, p FROM wg ORDER BY id, p;

-- a transaction can open a gap and close it again
BEGIN;
DELETE FROM wg WHERE v = 5;
INSERT INTO wg VALUES ('[1,1]', '2020-02-11', '2020-02-21', 6);
COMMIT;
BEGIN;
DELETE FROM wg WHERE v = 6;
COMMIT;  -- fail
BEGIN;
DELETE FROM wg WHERE v = 6;
SET CONSTRAINTS ALL IMMEDIATE;  -- fail
ROLLBACK;
BEGIN;
SAVEPOINT s;
DELETE FROM wg WHERE v = 6;
ROLLBACK TO s;
COMMIT;
INSERT INTO wg VALUES ('[1,1]', '2020-01-01', '2020-06-01', 7) ON OVERLAP REPLACE;
SELECT id, v, p FROM wg ORDER BY id, p;
DELETE FROM wg;

-- multiranges, nulls, bounds that don't belong to the range
INSERT INTO wg_uniq VALUES ('[1,1]', '{[2020-01-01,2020-02-01),[2020-03-01,2020-04-01)}');  -- fail
INSERT INTO wg_uniq VALUES ('[1,1]', '{[2020-01-01,2020-02-01),[2020-03-01,2020-04-01)}'), ('[1,1]', '{[2020-02-01,2020-03-01)}'),
  (NULL, '{[2020-01-01,2020-02-01)}'), (NULL, '{[2020-03-01,2020-04-01)}'), ('[1,1]', NULL);
INSERT INTO wg_ts VALUES ('[1,1]', '[2020-01-01,2020-02-01]'), ('[1,1]', '(2020-02-01,)');
INSERT INTO wg_ts VALUES ('[2,2]', '[2020-01-01,2020-02-01)'), ('[2,2]', '(2020-02-01,)');  -- fail
INSERT INTO wg_ts VALUES ('[1,1]', '[2020-03-01,2020-04-01)');  -- fail

-- existing rows
CREATE TABLE wg_add (id int4range, p daterange, v int);
INSERT INTO wg_add VALUES ('[1,1]', '[2020-01-01,2020-02-01)'), ('[1,1]', '[2020-03-01,2020-04-01)'), ('[2,2]', '[2020-05-01,2020-06-01)');
ALTER TABLE wg_add ADD CONSTRAINT wg_add_pk PRIMARY KEY (id, p WITHOUT OVERLAPS WITHOUT GAPS);  -- fail
INSERT INTO wg_add VALUES ('[1,1]', '[2020-02-01,2020-03-01)');
ALTER TABLE wg_add ADD CONSTRAINT wg_add_pk PRIMARY KEY (id, p WITHOUT OVERLAPS WITHOUT GAPS);
ALTER TABLE wg_add ALTER COLUMN v TYPE bigint;
REINDEX TABLE wg_add;
DELETE FROM wg_add WHERE p @> date '2020-02-01';  -- fail

-- partitions
CREATE TABLE wg_part (LIKE wg INCLUDING ALL) PARTITION BY LIST (id);
CREATE TABLE wg_part1 PARTITION OF wg_part FOR VALUES IN ('[1,1]');
CREATE TABLE wg_part2 (LIKE wg, PERIOD FOR p (d1, d2), CONSTRAINT wg_part2_pk PRIMARY KEY (id, p WITHOUT OVERLAPS));
ALTER TABLE wg_part ATTACH PARTITION wg_part2 FOR VALUES IN ('[2,2]');  -- fail
ALTER TABLE wg_part2 DROP CONSTRAINT wg_part2_pk;
ALTER TABLE wg_part ATTACH PARTITION wg_part2 FOR VALUES IN ('[2,2]');
INSERT INTO wg_part VALUES ('[1,1]', '2020-01-01', '2020-02-01', 1), ('[1,1]', '2020-02-01', '2020-03-01', 2), ('[1,1]', '2020-03-01', '2020-04-01', 3);
DELETE FROM wg_part WHERE v = 2;  -- fail
UPDATE wg_part SET id = '[2,2]' WHERE v = 2;  -- fail
UPDATE wg_part SET id = '[2,2]' WHERE v = 3;
UPDATE wg_part SET id = '[2,2]' WHERE v = 1;  -- fail
UPDATE wg_part SET id = '[2,2]' WHERE v <> 3;
SELECT tableoid::regclass, id, v, p FROM wg_part ORDER BY p;

-- keep some tables, so that pg_dump and pg_upgrade are tested with them
CREATE TABLE keep_parent (id int4range, d1 date, d2 date, PERIOD FOR p (d1, d2),
  PRIMARY KEY (id, p WITHOUT OVERLAPS WITHOUT GAPS));
CREATE TABLE keep_child (id int4range, d1 date, d2 date, PERIOD FOR p (d1, d2),
  FOREIGN KEY (id, PERIOD p) REFERENCES keep_parent (id, PERIOD p) ON DELETE SET NULL (id) ON UPDATE CASCADE);
CREATE TABLE keep_unique (id int4range, p daterange, UNIQUE NULLS NOT DISTINCT (id, p WITHOUT OVERLAPS WITHOUT GAPS));
INSERT INTO keep_unique VALUES (NULL, '[2020-01-01,2020-02-01)'), (NULL, '[2020-03-01,2020-04-01)');  -- fail
