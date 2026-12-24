--
-- INVISIBLE columns
--
-- An invisible column is left out of "*" and of default column lists, but it
-- can be used by name like any other column.
--
CREATE TABLE inv (a int, b int INVISIBLE DEFAULT 7, c text);
SELECT attname, attinvisible FROM pg_attribute
  WHERE attrelid = 'inv'::regclass AND attnum > 0 ORDER BY attnum;

-- INSERT without a column list
INSERT INTO inv VALUES (1, 'one');
INSERT INTO inv VALUES (2, 3, 'two');  -- fail
INSERT INTO inv (a, b, c) VALUES (2, 3, 'two');
INSERT INTO inv SELECT 3, 'three';
INSERT INTO inv DEFAULT VALUES;

-- "*" in all its forms
SELECT * FROM inv ORDER BY a;
SELECT inv.* FROM inv ORDER BY a;
SELECT (inv).* FROM inv ORDER BY a;
SELECT (x).* FROM (SELECT inv AS x FROM inv OFFSET 0) s ORDER BY 1;
SELECT ROW(inv.*) FROM inv ORDER BY a;
SELECT a, b, c FROM inv WHERE b = 3;
SELECT * FROM (SELECT a, b FROM inv) s ORDER BY a;
SELECT i.*, i.b FROM inv i JOIN inv j ON i.a = j.a ORDER BY i.a;
INSERT INTO inv VALUES (5, 'five') RETURNING *;
UPDATE inv SET b = 8 WHERE a = 5 RETURNING *, b;
DELETE FROM inv WHERE a = 5 RETURNING old.*;
DELETE FROM inv WHERE a IS NULL;

-- the row as a whole still has all columns
SELECT inv FROM inv ORDER BY a;
SELECT to_json(inv) FROM inv ORDER BY a;

-- a list of column aliases counts all columns
SELECT * FROM inv AS i(x, y, z) ORDER BY x;
SELECT y FROM inv AS i(x, y, z) ORDER BY x;

-- functions returning the row type
CREATE FUNCTION inv_f() RETURNS SETOF inv LANGUAGE sql
  AS 'SELECT inv FROM inv ORDER BY a';
SELECT * FROM inv_f();
SELECT * FROM inv_f() WITH ORDINALITY;
SELECT b FROM inv_f();
DROP FUNCTION inv_f();

-- joins: NATURAL ignores invisible columns, USING can name them
CREATE TABLE inv2 (b int, c text, d int);
INSERT INTO inv2 VALUES (7, 'one', 10), (99, 'three', 30);
SELECT * FROM inv NATURAL JOIN inv2 ORDER BY a;
SELECT * FROM inv2 NATURAL JOIN inv ORDER BY a;
SELECT * FROM inv JOIN inv2 USING (b) ORDER BY a;
SELECT * FROM inv2 JOIN inv USING (b) ORDER BY a;
SELECT * FROM inv i JOIN inv j USING (b) ORDER BY i.a, j.a;
SELECT * FROM inv i FULL JOIN inv j USING (b) ORDER BY i.a, j.a;
DROP TABLE inv2;

-- views
CREATE VIEW inv_v AS SELECT * FROM inv;
CREATE VIEW inv_v2 AS SELECT *, b FROM inv;
SELECT pg_get_viewdef('inv_v'), pg_get_viewdef('inv_v2');
SELECT * FROM inv_v2 ORDER BY a;
DROP VIEW inv_v, inv_v2;

-- COPY
COPY inv TO stdout;
COPY inv (a, b, c) TO stdout;
COPY inv FROM stdin;
6	six
\.
SELECT a, b, c FROM inv WHERE a = 6;

-- MERGE
MERGE INTO inv USING (VALUES (8, 'eight')) v(a, c) ON inv.a = v.a
  WHEN NOT MATCHED THEN INSERT VALUES (v.a, v.c) RETURNING inv.*, inv.b;

-- ALTER TABLE
ALTER TABLE inv ALTER COLUMN b SET VISIBLE;
SELECT * FROM inv WHERE a = 1;
ALTER TABLE inv ALTER b SET INVISIBLE, ALTER c SET INVISIBLE;
SELECT * FROM inv WHERE a = 1;
ALTER TABLE inv ALTER c SET VISIBLE;
ALTER TABLE inv ADD COLUMN d int DEFAULT 4 INVISIBLE;
SELECT *, d FROM inv WHERE a = 1;
ALTER TABLE inv ALTER nope SET INVISIBLE;  -- fail
ALTER TABLE inv ALTER ctid SET INVISIBLE;  -- fail
CREATE TABLE inv_bad (a int INVISIBLE INVISIBLE);  -- fail
CREATE DOMAIN inv_dom AS int INVISIBLE;  -- fail
CREATE VIEW inv_v AS SELECT 1 AS a;
ALTER VIEW inv_v ALTER COLUMN a SET INVISIBLE;  -- fail
ALTER TABLE inv_v ALTER COLUMN a SET INVISIBLE;  -- fail
DROP VIEW inv_v;

-- cached plans notice the change
PREPARE inv_p AS SELECT a, c FROM inv WHERE a = 1;
EXECUTE inv_p;
ALTER TABLE inv ALTER a SET INVISIBLE;
EXECUTE inv_p;
ALTER TABLE inv ALTER a SET VISIBLE;
DEALLOCATE inv_p;

-- a table can consist of invisible columns only
CREATE TABLE inv_all (a int INVISIBLE);
INSERT INTO inv_all DEFAULT VALUES;
SELECT count(*) FROM (SELECT * FROM inv_all) s;
DROP TABLE inv_all;

-- LIKE, inheritance, partitions, typed tables
CREATE TABLE inv_like (LIKE inv);
CREATE TABLE inv_child (c text INVISIBLE, e int) INHERITS (inv);
CREATE TABLE inv_part (a int, b int INVISIBLE, c int) PARTITION BY LIST (a);
CREATE TABLE inv_part1 PARTITION OF inv_part (c INVISIBLE) FOR VALUES IN (1);
CREATE TYPE inv_type AS (a int, b int);
CREATE TABLE inv_typed OF inv_type (b INVISIBLE);
SELECT attrelid::regclass, string_agg(attname, ', ' ORDER BY attnum)
  FROM pg_attribute WHERE attinvisible AND attrelid::regclass::text LIKE 'inv%'
  GROUP BY 1 ORDER BY attrelid::regclass::text;
ALTER TABLE inv ALTER b SET VISIBLE;
ALTER TABLE ONLY inv ALTER d SET VISIBLE;
SELECT attrelid::regclass, string_agg(attname, ', ' ORDER BY attnum)
  FROM pg_attribute WHERE attinvisible AND attrelid::regclass::text LIKE 'inv%'
  GROUP BY 1 ORDER BY attrelid::regclass::text;

DROP TABLE inv_like, inv_child, inv_part, inv_typed;
DROP TYPE inv_type;
DROP TABLE inv;

-- the new key words are not reserved
SELECT 1 AS visible, 2 AS invisible, 3 visible;
CREATE TABLE visible (visible int, invisible int INVISIBLE);
DROP TABLE visible;

-- keep some tables, so that pg_dump and pg_upgrade are tested with them
CREATE TYPE inv_keep_type AS (a int, b int, c int);
CREATE TABLE inv_keep_typed OF inv_keep_type (b INVISIBLE, c WITH OPTIONS DEFAULT 5 INVISIBLE);
INSERT INTO inv_keep_typed (a, b) VALUES (1, 2);
