--
-- Combinations of system versioning and periods with other features, as
-- applications use them.  The old versions of a row must never overlap, and
-- there must be exactly one for each transaction that has changed it.
--
SET client_min_messages = warning;
CREATE SCHEMA temporal_workload;
SET search_path = temporal_workload, public;
SET datestyle = 'ISO, YMD';

-- all versions of a table with columns "id" and "x" in order, and whether
-- each one ends before the next one starts
CREATE FUNCTION versions(tab regclass)
  RETURNS TABLE (id int, x text, current boolean, ok boolean) LANGUAGE plpgsql AS $$
BEGIN
  RETURN QUERY EXECUTE format($q$
    SELECT id, x::text, sys_end = 'infinity',
           sys_start < sys_end AND
           sys_end <= lead(sys_start, 1, 'infinity') OVER (PARTITION BY id ORDER BY sys_start)
    FROM %s FOR SYSTEM_TIME ALL ORDER BY id, sys_start$q$, tab);
END $$;

--
-- Several changes in one transaction
--
CREATE TABLE stock (id int PRIMARY KEY DEFERRABLE, x int) WITH SYSTEM VERSIONING;
INSERT INTO stock SELECT g, 1 FROM generate_series(1, 5) g;
BEGIN;
UPDATE stock SET x = x + 1 WHERE id = 3;
UPDATE stock SET x = x + 1 WHERE id = 2;
UPDATE stock SET x = x + 1 WHERE id = 3;
UPDATE stock SET x = x + 1 WHERE id > 3;
UPDATE stock SET x = x + 1 WHERE id > 4;
COMMIT;
SELECT * FROM versions('stock');
-- keys change places
UPDATE stock SET id = 3 - id WHERE id < 3;
SELECT * FROM versions('stock') WHERE id < 3;
-- a row goes and comes back
BEGIN;
DELETE FROM stock WHERE id = 5;
INSERT INTO stock VALUES (5, 10);
SAVEPOINT s;
UPDATE stock SET x = 11 WHERE id = 5;
DELETE FROM stock WHERE id < 5;
ROLLBACK TO s;
DELETE FROM stock WHERE id = 5;
INSERT INTO stock VALUES (5, 12);
COMMIT;
SELECT * FROM versions('stock') WHERE id > 3;
DROP TABLE stock;

--
-- Referential actions
--
CREATE TABLE node (id int PRIMARY KEY, x int UNIQUE, up int REFERENCES node (x) ON DELETE SET NULL)
  WITH SYSTEM VERSIONING;
INSERT INTO node VALUES (1, 6, 6), (2, 7, 6), (3, 8, 7);
DELETE FROM node;
SELECT id, x, up FROM node_history ORDER BY id;
CREATE TABLE tree (id int PRIMARY KEY, x int REFERENCES tree ON DELETE CASCADE) WITH SYSTEM VERSIONING;
INSERT INTO tree VALUES (1, NULL), (2, 1), (3, 2), (4, 3);
DELETE FROM tree WHERE id = 1;
SELECT * FROM versions('tree');
-- through a versioned table to one that is not
CREATE TABLE top (id int PRIMARY KEY);
CREATE TABLE middle (id int PRIMARY KEY, x int UNIQUE REFERENCES top ON UPDATE CASCADE ON DELETE CASCADE)
  WITH SYSTEM VERSIONING;
CREATE TABLE bottom (x int REFERENCES middle (x) ON UPDATE CASCADE ON DELETE CASCADE);
INSERT INTO top VALUES (1);
INSERT INTO middle VALUES (1, 1);
INSERT INTO bottom VALUES (1);
UPDATE top SET id = 11;
SELECT * FROM bottom;
DELETE FROM top;
SELECT count(*) FROM bottom;
SELECT * FROM versions('middle');
-- a violation leaves nothing behind, and old versions don't keep the parent
INSERT INTO top VALUES (1);
INSERT INTO middle VALUES (2, 1);
UPDATE middle SET x = 5 WHERE id = 2;
SELECT * FROM versions('middle') WHERE id = 2;
DROP TABLE node, tree, bottom, middle, top;

--
-- Values out of line survive in the history
--
CREATE TABLE toasted (id int PRIMARY KEY, x int, t text) WITH SYSTEM VERSIONING;
ALTER TABLE toasted ALTER t SET STORAGE EXTERNAL;
INSERT INTO toasted VALUES (1, 1, repeat('LONG', 2048));
UPDATE toasted SET x = 2;
UPDATE toasted SET t = 'SHORT';
UPDATE toasted SET x = 3;
VACUUM FULL toasted;
VACUUM FULL toasted_history;
SELECT x, left(t, 5), length(t) FROM toasted FOR SYSTEM_TIME ALL ORDER BY sys_start;
DROP TABLE toasted;

--
-- Plans made before versioning was added or dropped
--
CREATE TABLE plan (id int PRIMARY KEY, x int);
INSERT INTO plan VALUES (1, 1);
PREPARE inc AS UPDATE plan SET x = x + 1;
PREPARE sel AS SELECT * FROM plan;
CREATE FUNCTION inc() RETURNS void LANGUAGE plpgsql AS $$BEGIN UPDATE plan SET x = x + 1; END$$;
EXECUTE inc;
SELECT inc();
EXECUTE sel;
ALTER TABLE plan SET SYSTEM VERSIONING;
EXECUTE inc;
SELECT inc();
EXECUTE sel;
SELECT * FROM versions('plan');
ALTER TABLE plan DROP SYSTEM VERSIONING DROP HISTORY;
EXECUTE inc;
SELECT inc();
EXECUTE sel;
DROP TABLE plan;

--
-- Partitioned table, changed through a view and a cursor
--
CREATE TABLE part (id int PRIMARY KEY, x int) PARTITION BY RANGE (id) WITH SYSTEM VERSIONING;
CREATE TABLE part1 PARTITION OF part FOR VALUES FROM (0) TO (10);
CREATE TABLE part2 PARTITION OF part FOR VALUES FROM (10) TO (20);
INSERT INTO part SELECT g, g FROM generate_series(1, 4) g;
CREATE VIEW part_view AS SELECT * FROM part WHERE x > 1;
UPDATE part_view SET x = x + 1 WHERE id = 2;
UPDATE part_view SET id = id + 10;
DELETE FROM part_view WHERE id = 12;
BEGIN;
DECLARE c CURSOR FOR SELECT * FROM part ORDER BY id FOR UPDATE;
FETCH c;
UPDATE part SET x = 100 WHERE CURRENT OF c;
FETCH c;
DELETE FROM part WHERE CURRENT OF c;
COMMIT;
SELECT * FROM versions('part');

--
-- Periods: a constraint on the length, and an identity column, which leftover
-- rows keep
--
CREATE TABLE rent (id int GENERATED ALWAYS AS IDENTITY, x int, d1 date, d2 date, PERIOD FOR p (d1, d2),
  CHECK (d2 - d1 >= 2)) WITH SYSTEM VERSIONING;
INSERT INTO rent (x, d1, d2) VALUES (1000, '2018-01-01', '2020-01-01');
\set VERBOSITY terse
DELETE FROM rent FOR PORTION OF p FROM '2018-01-02' TO '2020-01-01';	-- fail
\set VERBOSITY default
UPDATE rent FOR PORTION OF p FROM '2019-01-01' TO '2019-12-01' SET x = 1100;
DELETE FROM rent FOR PORTION OF p FROM '2019-12-10' TO '2019-12-20';
SELECT id, x, d1, d2 FROM rent ORDER BY d1;
SELECT id, x, d1, d2 FROM rent_history ORDER BY sys_start, d1;

DROP SCHEMA temporal_workload CASCADE;
