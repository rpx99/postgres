--
-- PERIOD FOR
--
-- A period consists of a start and an end column plus a hidden range column
-- that has the period's name.
--
SET datestyle TO ISO, YMD;

CREATE VIEW period_cat AS
  SELECT perrelid::regclass AS tab, pername, pertype,
         s.attname AS startcol, e.attname AS endcol,
         perrngtype::regtype AS rngtype, c.conname, c.coninhcount,
         c.conislocal, r.attinvisible, r.attinhcount, r.attislocal
  FROM pg_period p
    JOIN pg_attribute s ON s.attrelid = perrelid AND s.attnum = perstart
    JOIN pg_attribute e ON e.attrelid = perrelid AND e.attnum = perend
    JOIN pg_attribute r ON r.attrelid = perrelid AND r.attnum = perrange
                           AND r.attname = pername
    JOIN pg_constraint c ON c.oid = percheck AND conrelid = perrelid;

-- basic definition
CREATE TABLE per (
  id int,
  valid_from date,
  valid_to date,
  v text,
  PERIOD FOR valid (valid_from, valid_to)
);
SELECT * FROM period_cat WHERE tab = 'per'::regclass;
SELECT conname, contype, pg_get_constraintdef(oid) FROM pg_constraint
  WHERE conrelid = 'per'::regclass ORDER BY conname;
SELECT attname, attnotnull, attgenerated, attinvisible,
       pg_get_expr(adbin, adrelid)
  FROM pg_attribute LEFT JOIN pg_attrdef ON adrelid = attrelid AND adnum = attnum
  WHERE attrelid = 'per'::regclass AND attnum > 0 ORDER BY attnum;

INSERT INTO per VALUES (1, '2020-01-01', '2021-01-01', 'a');
INSERT INTO per VALUES (2, '-infinity', 'infinity', 'b') RETURNING *, valid;
INSERT INTO per VALUES (3, '2020-01-01', '2020-01-01', 'x');  -- fail
INSERT INTO per VALUES (3, '2020-01-02', '2020-01-01', 'x');  -- fail
INSERT INTO per VALUES (3, NULL, '2020-01-01', 'x');  -- fail
INSERT INTO per VALUES (3, '2020-01-02', NULL, 'x');  -- fail
INSERT INTO per (id, valid) VALUES (3, daterange('2020-01-01', '2021-01-01'));  -- fail
UPDATE per SET valid = daterange('2020-01-01', '2021-01-01');  -- fail
UPDATE per SET valid_to = '2019-01-01' WHERE id = 1;  -- fail
UPDATE per SET valid_to = '2022-01-01' WHERE id = 1 RETURNING *, valid;
SELECT * FROM per WHERE valid @> date '2021-06-01' ORDER BY id;
DROP TABLE per;

-- the other types
CREATE TABLE per_tz (a timestamptz, b timestamptz, PERIOD FOR p (a, b));
CREATE TABLE per_ts (PERIOD FOR p (a, b), a timestamp, b timestamp);
SELECT tab, rngtype FROM period_cat ORDER BY tab::text;
DROP TABLE per_tz, per_ts;

-- errors in definitions
CREATE TABLE per_bad (a date, b date, PERIOD FOR a (a, b));
CREATE TABLE per_bad (a date, b date, PERIOD FOR p (a, c));
CREATE TABLE per_bad (a date, b date, PERIOD FOR p (a, a));
CREATE TABLE per_bad (a date, b timestamptz, PERIOD FOR p (a, b));
CREATE TABLE per_bad (a int, b int, PERIOD FOR p (a, b));
CREATE TABLE per_bad (a timestamptz(3), b timestamptz, PERIOD FOR p (a, b));
CREATE TABLE per_bad (a date, b date, PERIOD FOR p (a, b), PERIOD FOR q (a, b));
CREATE TABLE per_bad (a date, b date, PERIOD FOR system_time (a, b));
CREATE TABLE per_bad (a date, b date, PERIOD FOR ctid (a, b));
CREATE TABLE per_bad (a date, b date GENERATED ALWAYS AS (a + 1) STORED, PERIOD FOR p (a, b));
CREATE TABLE per_bad (a date, b date, CONSTRAINT p_check CHECK (a > '2000-01-01'), PERIOD FOR p (a, b));

-- the word PERIOD is still available as a name
CREATE TABLE period (period int, "for" int);
ALTER TABLE period ADD period2 int, DROP period;
DROP TABLE period;

-- the expression doesn't depend on search_path
CREATE SCHEMA per_s;
CREATE FUNCTION per_s.lt(date, date) RETURNS bool LANGUAGE sql IMMUTABLE AS 'SELECT false';
CREATE OPERATOR per_s.< (LEFTARG = date, RIGHTARG = date, FUNCTION = per_s.lt);
SET search_path TO per_s, pg_catalog, public;
CREATE TABLE per_path (a date, b date, PERIOD FOR p (a, b));
INSERT INTO per_path VALUES ('2020-01-01', '2021-01-01') RETURNING p;
RESET search_path;
DROP SCHEMA per_s CASCADE;

--
-- ALTER TABLE ADD PERIOD, DROP PERIOD
--
CREATE TABLE per (id int, a date, b date);
INSERT INTO per VALUES (1, '2020-01-01', '2021-01-01'), (2, NULL, '2021-01-01');
ALTER TABLE per ADD PERIOD FOR p (a, b);  -- fail, null
UPDATE per SET a = '2022-01-01' WHERE id = 2;
ALTER TABLE per ADD PERIOD FOR p (a, b);  -- fail, not in order
DELETE FROM per WHERE id = 2;
ALTER TABLE per ADD PERIOD FOR p (a, nope);  -- fail
ALTER TABLE per ADD PERIOD FOR p (a, ctid);  -- fail
ALTER TABLE per ADD PERIOD FOR id (a, b);  -- fail
ALTER TABLE per ADD PERIOD FOR p (a, b);
SELECT *, p FROM per;
SELECT * FROM period_cat;
ALTER TABLE per ADD PERIOD FOR p2 (a, b);  -- fail
ALTER TABLE per ADD COLUMN p int;  -- fail

-- the columns and constraints of a period are protected
ALTER TABLE per DROP COLUMN p;
ALTER TABLE per DROP COLUMN a;
ALTER TABLE per DROP COLUMN b CASCADE;
ALTER TABLE per ALTER a TYPE timestamptz;
ALTER TABLE per ALTER p TYPE text;
ALTER TABLE per ALTER a DROP NOT NULL;
ALTER TABLE per ALTER p DROP NOT NULL;
ALTER TABLE per DROP CONSTRAINT per_a_not_null;
ALTER TABLE per DROP CONSTRAINT p_check;
ALTER TABLE per DROP CONSTRAINT p_check CASCADE;
ALTER TABLE per ALTER CONSTRAINT p_check NOT ENFORCED;
ALTER TABLE per RENAME CONSTRAINT p_check TO q_check;
ALTER TABLE per ALTER p SET VISIBLE;
ALTER TABLE per ALTER p DROP EXPRESSION;
ALTER TABLE per ALTER p SET EXPRESSION AS (daterange(b, a));
ALTER TABLE per ALTER p SET DEFAULT 'empty';
ALTER TABLE per ALTER a SET DEFAULT '2020-01-01';

-- renaming
ALTER TABLE per RENAME COLUMN a TO von;
ALTER TABLE per RENAME COLUMN p TO gueltig;
SELECT * FROM period_cat;
ALTER TABLE per ADD CONSTRAINT q_check CHECK (id > 0);
ALTER TABLE per RENAME COLUMN gueltig TO q;  -- fail
ALTER TABLE per DROP PERIOD FOR p;  -- fail
ALTER TABLE per DROP PERIOD FOR gueltig;
SELECT * FROM period_cat;
SELECT conname FROM pg_constraint WHERE conrelid = 'per'::regclass ORDER BY 1;
SELECT * FROM per;

-- several things in one command
ALTER TABLE per ADD PERIOD FOR p (von, x), ADD COLUMN x date DEFAULT 'infinity',
  ADD CONSTRAINT per_ex EXCLUDE USING gist (p WITH &&);
SELECT *, p FROM per;
ALTER TABLE per DROP PERIOD FOR p, DROP COLUMN von;
SELECT conname FROM pg_constraint WHERE conrelid = 'per'::regclass ORDER BY 1;
DROP TABLE per;

-- objects that depend on a period
CREATE TABLE per (id int, a date, b date, PERIOD FOR p (a, b));
CREATE VIEW per_v AS SELECT id, p FROM per;
ALTER TABLE per DROP PERIOD FOR p;  -- fail
ALTER TABLE per DROP PERIOD FOR p CASCADE;
DROP TABLE per;

-- object addresses
CREATE TABLE per (id int, a date, b date, PERIOD FOR p (a, b));
SELECT pg_describe_object('pg_period'::regclass, oid, 0) FROM pg_period;
SELECT i.* FROM pg_period, pg_identify_object('pg_period'::regclass, oid, 0) i;
SELECT i.* FROM pg_period, pg_identify_object_as_address('pg_period'::regclass, oid, 0) i;
COMMENT ON COLUMN per.p IS 'comment on the period';
SELECT col_description('per'::regclass, attnum) FROM pg_attribute
  WHERE attrelid = 'per'::regclass AND attname = 'p';

-- LIKE
CREATE TABLE per_like1 (LIKE per);
CREATE TABLE per_like2 (LIKE per INCLUDING ALL);
CREATE TABLE per_like3 (LIKE per INCLUDING CONSTRAINTS);
CREATE TABLE per_like4 (LIKE per INCLUDING DEFAULTS INCLUDING COMMENTS, x int);
SELECT * FROM period_cat ORDER BY tab::text;
SELECT attrelid::regclass, attname, col_description(attrelid, attnum)
  FROM pg_attribute WHERE attrelid::regclass::text LIKE 'per_like%' AND attnum > 0
  ORDER BY attrelid::regclass::text, attnum;
SELECT conrelid::regclass, conname FROM pg_constraint
  WHERE conrelid::regclass::text LIKE 'per_like%' ORDER BY conrelid::regclass::text, conname;
DROP TABLE per_like1, per_like2, per_like3, per_like4;
DROP TABLE per;

--
-- Inheritance
--
CREATE TABLE per_p (id int, a date, b date, PERIOD FOR p (a, b));
CREATE TABLE per_c1 (x int) INHERITS (per_p);
CREATE TABLE per_c2 (id int, a date, b date, PERIOD FOR p (a, b)) INHERITS (per_p);
CREATE TABLE per_c3 () INHERITS (per_c1, per_c2);
SELECT * FROM period_cat ORDER BY tab::text;
INSERT INTO per_c3 VALUES (1, '2020-01-01', '2021-01-01') RETURNING *, p;
INSERT INTO per_c3 VALUES (1, '2020-01-01', '2020-01-01');  -- fail
CREATE TABLE per_bad (p daterange) INHERITS (per_p);  -- fail
CREATE TABLE per_bad (p daterange GENERATED ALWAYS AS (daterange(a, b)) STORED) INHERITS (per_p);  -- fail
CREATE TABLE per_bad (c date, PERIOD FOR p (a, c)) INHERITS (per_p);  -- fail
CREATE TABLE per_bad (PERIOD FOR q (a, b)) INHERITS (per_p);  -- fail
ALTER TABLE per_c1 DROP PERIOD FOR p;  -- fail
ALTER TABLE per_c1 RENAME p TO q;  -- fail
ALTER TABLE ONLY per_p RENAME p TO q;  -- fail
ALTER TABLE per_p RENAME p TO q;
SELECT tab, pername, conname FROM period_cat ORDER BY tab::text;
-- per_c2 has its own definition and keeps the period, and so does per_c3
ALTER TABLE per_p DROP PERIOD FOR q;
SELECT * FROM period_cat ORDER BY tab::text;
SELECT conrelid::regclass, conname, coninhcount, conislocal FROM pg_constraint
  WHERE conrelid::regclass::text LIKE 'per_c%' ORDER BY 1, 2;
ALTER TABLE per_p ADD PERIOD FOR q (a, b);
SELECT * FROM period_cat ORDER BY tab::text;
ALTER TABLE ONLY per_p DROP PERIOD FOR q;
SELECT * FROM period_cat ORDER BY tab::text;
ALTER TABLE ONLY per_p ADD PERIOD FOR q (a, b);  -- fail
ALTER TABLE per_c3 NO INHERIT per_c2;
ALTER TABLE per_c3 NO INHERIT per_c1;
ALTER TABLE per_c3 INHERIT per_c1;
ALTER TABLE per_c3 DROP PERIOD FOR q;  -- fail
ALTER TABLE per_c3 NO INHERIT per_c1;
ALTER TABLE per_c3 DROP PERIOD FOR q;
ALTER TABLE per_c3 INHERIT per_c1;  -- fail
DROP TABLE per_p CASCADE;
DROP TABLE per_c3;
-- a period and a column of the same name don't go together
CREATE TABLE per_p (a date, b date);
CREATE TABLE per_c (p daterange) INHERITS (per_p);
ALTER TABLE per_p ADD PERIOD FOR p (a, b);  -- fail
CREATE TABLE per_c2 (PERIOD FOR p2 (a, b)) INHERITS (per_p);
ALTER TABLE per_p ADD COLUMN p2 daterange;  -- fail
CREATE TABLE per_c3 (a date, b date, p2 daterange);
ALTER TABLE per_c2 NO INHERIT per_p;
ALTER TABLE per_c2 INHERIT per_c3;  -- fail
DROP TABLE per_p, per_c, per_c2, per_c3;

--
-- Partitions
--
-- ADD PERIOD ... NOT VALID
--
CREATE TABLE per_nv (id int, a date, b date);
INSERT INTO per_nv VALUES (1, '2020-01-01', '2021-01-01'), (2, '2021-01-01', '2020-01-01'), (3, NULL, '2020-01-01');
ALTER TABLE per_nv ADD PERIOD FOR p (a, b);
ALTER TABLE per_nv ADD PERIOD FOR p (a, b) NOT VALID;
\d+ per_nv
SELECT *, p FROM per_nv ORDER BY id;
-- new rows are checked
INSERT INTO per_nv VALUES (4, '2021-01-01', '2020-01-01');
INSERT INTO per_nv VALUES (4, NULL, '2020-01-01');
UPDATE per_nv SET id = 2 WHERE id = 2;
-- invalid rows don't have any portion
UPDATE per_nv FOR PORTION OF p FROM '2020-02-01' TO '2020-03-01' SET id = 11;
SELECT *, p FROM per_nv ORDER BY id, a;
ALTER TABLE per_nv VALIDATE CONSTRAINT per_nv_a_not_null;
UPDATE per_nv SET a = '2018-01-01' WHERE id = 3;
ALTER TABLE per_nv VALIDATE CONSTRAINT per_nv_a_not_null;
ALTER TABLE per_nv VALIDATE CONSTRAINT per_nv_b_not_null;
ALTER TABLE per_nv VALIDATE CONSTRAINT p_check;
UPDATE per_nv SET b = '2022-01-01' WHERE id = 2;
UPDATE per_nv SET b = '2020-01-01' WHERE id = 3;
ALTER TABLE per_nv VALIDATE CONSTRAINT p_check;
SELECT *, p FROM per_nv WHERE id IN (2, 3) ORDER BY id;
\d+ per_nv
DROP TABLE per_nv;
-- existing not-null constraints stay valid; children get the period, too
CREATE TABLE per_nv (id int, a date NOT NULL, b date);
CREATE TABLE per_nv_child () INHERITS (per_nv);
INSERT INTO per_nv_child VALUES (1, '2021-01-01', '2020-01-01');
ALTER TABLE per_nv ADD PERIOD FOR p (a, b) NOT VALID;
\d+ per_nv
\d+ per_nv_child
DROP TABLE per_nv CASCADE;

--
CREATE TABLE per_part (id int4range, a date, b date, PERIOD FOR p (a, b),
  UNIQUE (id, p WITHOUT OVERLAPS)) PARTITION BY LIST (id);
CREATE TABLE per_part1 PARTITION OF per_part FOR VALUES IN ('[1,2)');
CREATE TABLE per_part2 (x int, b date, a date, id int4range, PERIOD FOR p (a, b));
ALTER TABLE per_part2 DROP COLUMN x;
ALTER TABLE per_part ATTACH PARTITION per_part2 FOR VALUES IN ('[2,3)');
CREATE TABLE per_part3 (id int4range, a date, b date);
ALTER TABLE per_part ATTACH PARTITION per_part3 FOR VALUES IN ('[3,4)');  -- fail
ALTER TABLE per_part3 ADD PERIOD FOR p (b, a);
ALTER TABLE per_part ATTACH PARTITION per_part3 FOR VALUES IN ('[3,4)');  -- fail
DROP TABLE per_part3;
CREATE TABLE per_part3 PARTITION OF per_part (p INVISIBLE) FOR VALUES IN ('[3,4)');  -- fail
SELECT * FROM period_cat ORDER BY tab::text;
INSERT INTO per_part VALUES ('[1,2)', '2020-01-01', '2021-01-01'), ('[2,3)', '2020-01-01', '2021-01-01');
INSERT INTO per_part VALUES ('[2,3)', '2020-06-01', '2022-01-01');  -- fail
INSERT INTO per_part VALUES ('[2,3)', '2020-06-01', '2020-01-01');  -- fail
SELECT tableoid::regclass, *, p FROM per_part ORDER BY id;
ALTER TABLE per_part1 DROP PERIOD FOR p;  -- fail
ALTER TABLE ONLY per_part DROP PERIOD FOR p;  -- fail
ALTER TABLE per_part DETACH PARTITION per_part2;
ALTER TABLE per_part DROP PERIOD FOR p;
SELECT * FROM period_cat ORDER BY tab::text;
ALTER TABLE per_part1 ADD PERIOD FOR p (a, b);  -- fail
ALTER TABLE per_part ADD PERIOD FOR p (a, b);
SELECT * FROM period_cat ORDER BY tab::text;
DROP TABLE per_part, per_part2;

-- typed tables, foreign tables, views
CREATE TYPE per_type AS (a date, b date);
CREATE TABLE per_typed OF per_type;
ALTER TABLE per_typed ADD PERIOD FOR p (a, b);  -- fail
DROP TABLE per_typed;
DROP TYPE per_type;
ALTER VIEW period_cat ADD PERIOD FOR p (a, b);  -- fail
ALTER TABLE period_cat ADD PERIOD FOR p (a, b);  -- fail
CREATE FOREIGN DATA WRAPPER per_fdw;
CREATE SERVER per_srv FOREIGN DATA WRAPPER per_fdw;
CREATE FOREIGN TABLE per_ft (a date, b date, PERIOD FOR p (a, b)) SERVER per_srv;  -- fail
CREATE FOREIGN TABLE per_ft (a date, b date) SERVER per_srv;
ALTER FOREIGN TABLE per_ft ADD PERIOD FOR p (a, b);  -- fail
DROP FOREIGN DATA WRAPPER per_fdw CASCADE;

-- the range column comes where the period was written
CREATE TABLE per_pos (x int, PERIOD FOR p (a, b), a date, y int, b date);
CREATE TABLE per_pos2 (z int, LIKE per_pos INCLUDING ALL, z2 int);
SELECT attrelid::regclass, string_agg(attname, ', ' ORDER BY attnum) FROM pg_attribute
  WHERE attrelid IN ('per_pos'::regclass, 'per_pos2'::regclass) AND attnum > 0 GROUP BY 1 ORDER BY 1::text;
DROP TABLE per_pos, per_pos2;

DROP VIEW period_cat;

-- keep some tables, so that pg_dump and pg_upgrade are tested with them
CREATE TABLE per_keep (id int4range, gone int, a date, "Valid At" text, b date,
  PERIOD FOR "The Period" (a, b), note text COLLATE "C" DEFAULT 'x' INVISIBLE, extra int,
  PRIMARY KEY (id, "The Period" WITHOUT OVERLAPS));
ALTER TABLE per_keep DROP COLUMN gone;
COMMENT ON COLUMN per_keep."The Period" IS 'comment of the period';
COMMENT ON CONSTRAINT "The Period_check" ON per_keep IS 'comment of the constraint';
INSERT INTO per_keep (id, a, b, note) VALUES ('[1,1]', '2020-01-01', '2021-01-01', 'hidden');
UPDATE per_keep FOR PORTION OF "The Period" FROM '2020-03-01' TO '2020-04-01' SET extra = 1;
CREATE TABLE per_keep_ref (r int4range, "from" date, "to" date, PERIOD FOR p ("from", "to"),
  FOREIGN KEY (r, PERIOD p) REFERENCES per_keep (id, PERIOD "The Period"));
INSERT INTO per_keep_ref VALUES ('[1,1]', '2020-02-01', '2020-05-01');
-- whole rows depend on the order of the columns
CREATE TABLE per_keep_row (r per_keep);
INSERT INTO per_keep_row SELECT per_keep FROM per_keep;
CREATE TABLE per_keep_inh (a timestamptz, b timestamptz, h1 int INVISIBLE, h2 int INVISIBLE, h3 int,
  PERIOD FOR p (a, b));
CREATE TABLE per_keep_inh1 (own int, h2 int) INHERITS (per_keep_inh);
CREATE TABLE per_keep_inh2 (a timestamptz, b timestamptz, h1 int, h2 int, h3 int, PERIOD FOR p (a, b), own int);
ALTER TABLE per_keep_inh2 INHERIT per_keep_inh;
ALTER TABLE ONLY per_keep_inh1 ALTER COLUMN h1 SET VISIBLE, ALTER COLUMN h2 SET VISIBLE,
  ALTER COLUMN h3 SET INVISIBLE;
INSERT INTO per_keep_inh1 (a, b, own) VALUES ('2020-01-01', '2021-01-01', 1);
CREATE TABLE per_keep_part (id int, a timestamp, PERIOD FOR p (a, b), b timestamp, h int INVISIBLE)
  PARTITION BY LIST (id);
CREATE TABLE per_keep_part1 PARTITION OF per_keep_part FOR VALUES IN (1);
CREATE TABLE per_keep_part2 (h int, b timestamp, PERIOD FOR p (a, b), a timestamp, id int);
ALTER TABLE per_keep_part ATTACH PARTITION per_keep_part2 FOR VALUES IN (2);
\d per_keep
\d per_keep_inh2
\d per_keep_part
SELECT table_name, period_name, start_column_name, end_column_name
  FROM information_schema.periods WHERE table_name LIKE 'per\_keep%' ORDER BY 1;
SELECT constraint_name, table_name, period_name
  FROM information_schema.key_period_usage WHERE table_name LIKE 'per\_keep%' ORDER BY 1;
SELECT constraint_name, column_name, ordinal_position
  FROM information_schema.key_column_usage WHERE table_name LIKE 'per\_keep%' ORDER BY 1, 3;
SELECT column_name, ordinal_position, is_nullable, is_generated, is_invisible
  FROM information_schema.columns WHERE table_name = 'per_keep' ORDER BY 2;
SELECT column_name, dependent_column
  FROM information_schema.column_column_usage WHERE table_name = 'per_keep';
SELECT column_name, constraint_name
  FROM information_schema.constraint_column_usage WHERE table_name = 'per_keep' ORDER BY 1, 2;
INSERT INTO per_keep_part (id, a, b, h) VALUES (1, '2020-01-01', '2021-01-01', 1), (2, '2020-01-01', 'infinity', 2);

-- pg_dump has to add these periods after the data
CREATE TABLE per_keep_nv (id int, a date, b date);
CREATE TABLE per_keep_nv_child (c int) INHERITS (per_keep_nv);
INSERT INTO per_keep_nv VALUES (1, '2021-01-01', '2020-01-01'), (2, NULL, '2020-01-01');
INSERT INTO per_keep_nv_child VALUES (3, '2021-01-01', '2020-01-01', 1);
ALTER TABLE per_keep_nv ADD PERIOD FOR p (a, b) NOT VALID;
CREATE INDEX ON per_keep_nv USING gist (p);
CREATE TABLE per_keep_nv2 (id int, a date, b date);
INSERT INTO per_keep_nv2 VALUES (1, NULL, '2020-01-01');
ALTER TABLE per_keep_nv2 ADD PERIOD FOR p (a, b) NOT VALID;
ALTER TABLE per_keep_nv2 RENAME CONSTRAINT per_keep_nv2_a_not_null TO zzz;
ALTER TABLE per_keep_nv2 VALIDATE CONSTRAINT p_check;
