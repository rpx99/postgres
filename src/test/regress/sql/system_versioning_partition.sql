--
-- SYSTEM VERSIONING: partitioned tables
--
SET client_min_messages = warning;
SET DateStyle = 'ISO';
CREATE VIEW svp_versioned AS
  SELECT c.oid::regclass AS tab, c.relversioning, h.svhistrelid::regclass AS history,
         h.svconflict, h.svsuspended
    FROM pg_class c LEFT JOIN pg_system_versioning h ON h.svrelid = c.oid
   WHERE c.relname ~ '^svp' AND c.relkind IN ('r', 'p') AND c.relversioning <> 'n'
   ORDER BY c.oid::regclass::text COLLATE "C";
CREATE FUNCTION svp_indexes(h regclass)
  RETURNS TABLE (index text, belongs_to text) LANGUAGE sql AS $$
  SELECT pg_get_indexdef(i.indexrelid) COLLATE "C",
         (SELECT pg_describe_object(refclassid, refobjid, 0) FROM pg_depend
           WHERE classid = 'pg_class'::regclass AND objid = i.indexrelid AND deptype = 'i')
    FROM pg_index i WHERE i.indrelid = h ORDER BY 1, 2;
$$;

CREATE TABLE svp (id int, k int, x text, PRIMARY KEY (id, k))
  PARTITION BY LIST (k) WITH SYSTEM VERSIONING;
CREATE TABLE svp1 PARTITION OF svp FOR VALUES IN (1);
CREATE TABLE svp2 (x text, k int NOT NULL, dropped int, id int NOT NULL,
  hist_only int) WITH SYSTEM VERSIONING;
-- one with other column numbers, and a partitioned one
ALTER TABLE svp2 DROP COLUMN dropped DROP HISTORY, DROP COLUMN hist_only DROP HISTORY;
CREATE TABLE svp3 PARTITION OF svp FOR VALUES IN (3, 4) PARTITION BY LIST (k);
CREATE TABLE svp33 PARTITION OF svp3 FOR VALUES IN (3);
CREATE TABLE svp34 PARTITION OF svp3 FOR VALUES IN (4);
\d+ svp
\d svp1
\d svp3
\d svp34
\d svp_history
SELECT * FROM svp_versioned;

-- ATTACH brings the history along
INSERT INTO svp2 (id, k, x) VALUES (1, 2, 'a'), (2, 2, 'b');
UPDATE svp2 SET x = 'a2', k = 7 WHERE id = 1;
UPDATE svp2 SET x = repeat('long', 10000), k = 2 WHERE id = 1;
UPDATE svp2 SET x = 'a3' WHERE id = 1;
CREATE TEMP TABLE svp2_before AS SELECT id, k, x, sys_start, sys_end FROM svp2_history;
ALTER TABLE svp ATTACH PARTITION svp2 FOR VALUES IN (2);
SELECT id, k, length(x) AS len, sys_start < sys_end AS ok FROM svp_history ORDER BY sys_start;
SELECT count(*) FROM (SELECT * FROM svp2_before EXCEPT SELECT id, k, x, sys_start, sys_end FROM svp_history);
SELECT * FROM svp_versioned;
SELECT * FROM svp_indexes('svp_history');

-- changes through the root and through a partition
INSERT INTO svp VALUES (10, 1, 'p1'), (10, 2, 'p2'), (10, 3, 'p3'), (10, 4, 'p4');
UPDATE svp SET x = x || '!' WHERE id = 10;
UPDATE svp34 SET x = 'direct' WHERE id = 10;
DELETE FROM svp3 WHERE k = 3;
SELECT id, k, x FROM svp_history WHERE id = 10 ORDER BY k, sys_start;
SELECT tableoid::regclass, id, k, left(x, 10) AS x FROM svp ORDER BY k, id;
-- a row that moves to another partition
UPDATE svp SET k = 3, x = 'moved' WHERE id = 10 AND k = 1;
SELECT h.k, h.x, h.sys_end = c.sys_start AS seamless, c.tableoid::regclass, c.k, c.x
  FROM svp c, svp_history h WHERE c.x = 'moved' AND h.id = 10 AND h.k = 1 AND h.x = 'p1!';
MERGE INTO svp USING (VALUES (10, 3)) v(i, j) ON id = i AND k = j
  WHEN MATCHED THEN UPDATE SET k = 1, x = 'back';
SELECT count(*) FROM svp_history WHERE x = 'moved';
-- a version of our own transaction
BEGIN;
INSERT INTO svp VALUES (11, 1, 'own');
UPDATE svp SET k = 4 WHERE id = 11;
UPDATE svp SET k = 1 WHERE id = 11;
DELETE FROM svp WHERE id = 11;
COMMIT;
SELECT count(*) FROM svp_history WHERE id = 11;
COPY svp (id, k, x) FROM stdin;
20	1	copy
20	4	copy
\.
INSERT INTO svp VALUES (20, 1, 'new') ON CONFLICT (id, k) DO UPDATE SET x = excluded.x;
SELECT id, k, x FROM svp_history WHERE id = 20;
SELECT count(*) AS bad FROM svp_history WHERE sys_start >= sys_end;
-- protected as usual
TRUNCATE svp1;
TRUNCATE svp;
DROP TABLE svp1;
DROP TABLE svp3;
BEGIN;
DROP TABLE svp1, svp;
ROLLBACK;

-- changes of the definition
ALTER TABLE svp ADD COLUMN y int DEFAULT 5;
ALTER TABLE svp DROP COLUMN y;
UPDATE svp SET y = 6 WHERE id = 20;
ALTER TABLE svp ALTER COLUMN y TYPE bigint USING y * 10;
SELECT DISTINCT y FROM svp_history ORDER BY 1;
ALTER TABLE svp DROP COLUMN y KEEP HISTORY;
ALTER TABLE svp RENAME COLUMN x TO x2;
ALTER TABLE svp RENAME COLUMN x2 TO x;
CREATE UNIQUE INDEX svp_key ON svp (x, k) WHERE false;
DROP INDEX svp_key;
ALTER TABLE svp1 ADD CONSTRAINT svp1_x_key UNIQUE (x);
ALTER TABLE svp ADD CONSTRAINT svp_uq UNIQUE (k, x);
SELECT * FROM svp_indexes('svp_history');
ALTER TABLE svp1 SET SYSTEM VERSIONING (TIME CONFLICT ADJUST);
ALTER TABLE svp1 SET SYSTEM VERSIONING SUSPEND;
ALTER TABLE svp1 DROP SYSTEM VERSIONING;
ALTER TABLE svp1 DROP PERIOD FOR system_time;
CREATE ROLE regress_svp_role;
ALTER TABLE svp1 OWNER TO regress_svp_role;
SELECT relname FROM pg_class WHERE relowner = 'regress_svp_role'::regrole AND relkind = 'r';
ALTER TABLE svp1 OWNER TO CURRENT_USER;
DROP ROLE regress_svp_role;

-- SUSPEND affects all partitions
ALTER TABLE svp SET SYSTEM VERSIONING SUSPEND;
SELECT count(*) AS before FROM svp_history \gset
UPDATE svp SET x = x || 's' WHERE id = 10;
UPDATE svp1 SET x = x || 't' WHERE id = 10;
SELECT count(*) - :before AS new FROM svp_history;

-- DETACH takes the history along, and what is known about it
ALTER TABLE svp DETACH PARTITION svp1 CONCURRENTLY;
SELECT count(*) AS total, count(*) FILTER (WHERE k = 1) AS part FROM svp_history;
ALTER TABLE svp DETACH PARTITION svp1;
SELECT count(*) FROM svp_history;
SELECT count(*), min(k), max(k), max(y) FROM svp1_history;
SELECT * FROM svp_versioned;
SELECT vgrelid::regclass, vgend FROM pg_versioning_gap
  WHERE vgrelid::regclass::text ~ '^svp' ORDER BY vgrelid::regclass::text COLLATE "C";
SELECT * FROM svp_indexes('svp_history');
SELECT * FROM svp_indexes('svp1_history');
SELECT count(DISTINCT svsince) FROM pg_system_versioning WHERE svrelid IN ('svp'::regclass, 'svp1'::regclass);
ALTER TABLE svp ATTACH PARTITION svp1 FOR VALUES IN (1);
ALTER TABLE svp SET SYSTEM VERSIONING RESUME;
ALTER TABLE svp1 SET SYSTEM VERSIONING RESUME;
UPDATE svp1 SET x = 'alone' WHERE id = 10;
ALTER TABLE svp ATTACH PARTITION svp1 FOR VALUES IN (1);
SELECT count(*) FROM svp_history WHERE k = 1 AND x LIKE 'back%';
SELECT vgrelid::regclass, count(*) FROM pg_versioning_gap WHERE vgrelid::regclass::text ~ '^svp' GROUP BY 1;
SELECT to_regclass('svp1_history');
SELECT * FROM svp_indexes('svp_history');
-- a partitioned partition; the name of the history is taken
CREATE TABLE svp3_history ();
ALTER TABLE svp DETACH PARTITION svp3;
SELECT * FROM svp_versioned;
SELECT DISTINCT k FROM svp3_history1 ORDER BY 1;
SELECT DISTINCT k FROM svp_history ORDER BY 1;
UPDATE svp34 SET x = 'after' WHERE id = 10;
SELECT count(*) FROM svp3_history1 WHERE x LIKE 'direct%';
ALTER TABLE svp3 DETACH PARTITION svp34;
SELECT DISTINCT k FROM svp34_history;
ALTER TABLE svp3 ATTACH PARTITION svp34 FOR VALUES IN (4);
ALTER TABLE svp ATTACH PARTITION svp3 DEFAULT;
SELECT DISTINCT k FROM svp_history ORDER BY 1;
ALTER TABLE svp DETACH PARTITION svp3;
-- the row that had a key of another partition once
SELECT DISTINCT k FROM svp3_history1 ORDER BY 1;
DROP TABLE svp3, svp3_history;

-- since when is the history complete?
CREATE FUNCTION svp_since() RETURNS text LANGUAGE sql AS $$
  SELECT CASE WHEN svsince < current_setting('svp.since')::timestamptz THEN 'before' ELSE 'since attached' END
    FROM pg_system_versioning WHERE svrelid = 'svp'::regclass $$;
SELECT set_config('svp.since', clock_timestamp()::text, false) IS NULL;
CREATE TABLE svp5 (LIKE svp INCLUDING ALL);
INSERT INTO svp5 VALUES (1, 5);
ALTER TABLE svp ATTACH PARTITION svp5 FOR VALUES IN (5);
SELECT svp_since();
CREATE TABLE svp6 (LIKE svp);
ALTER TABLE svp6 DROP COLUMN sys_start, DROP COLUMN sys_end;
INSERT INTO svp6 VALUES (1, 6);
ALTER TABLE svp6 SET SYSTEM VERSIONING;
ALTER TABLE svp ATTACH PARTITION svp6 FOR VALUES IN (6);
SELECT svp_since();
UPDATE svp SET x = 'new' WHERE k = 6;
SELECT count(*) FROM svp_history WHERE k = 6;

-- what can't be attached
CREATE TABLE svp7 (id int NOT NULL, k int NOT NULL, x text);
ALTER TABLE svp ATTACH PARTITION svp7 FOR VALUES IN (7);
ALTER TABLE svp7 SET SYSTEM VERSIONING;
ALTER TABLE svp7 ADD COLUMN extra int, DROP COLUMN x KEEP HISTORY;
ALTER TABLE svp7 ADD COLUMN x2 text, DROP COLUMN extra KEEP HISTORY;
ALTER TABLE svp7 RENAME COLUMN x2 TO xx;
ALTER TABLE svp7_history RENAME COLUMN x TO xold;
ALTER TABLE svp7 RENAME COLUMN xx TO x;
ALTER TABLE svp ATTACH PARTITION svp7 FOR VALUES IN (7);
DROP TABLE svp7;
CREATE TABLE svp7 (id int NOT NULL, k int NOT NULL, x text, s timestamptz GENERATED ALWAYS AS ROW START,
  e timestamptz GENERATED ALWAYS AS ROW END, PERIOD FOR SYSTEM_TIME (s, e)) WITH SYSTEM VERSIONING;
ALTER TABLE svp ATTACH PARTITION svp7 FOR VALUES IN (7);
DROP TABLE svp7;
CREATE TABLE svp7 PARTITION OF svp FOR VALUES IN (7) WITH SYSTEM VERSIONING;
CREATE TABLE svp_plain (LIKE svp INCLUDING ALL EXCLUDING VERSIONING) PARTITION BY LIST (k);
CREATE TABLE svp7 (LIKE svp INCLUDING ALL);
ALTER TABLE svp_plain ATTACH PARTITION svp7 FOR VALUES IN (7);
ALTER TABLE svp7 DROP SYSTEM VERSIONING;
ALTER TABLE svp_plain ATTACH PARTITION svp7 FOR VALUES IN (7);
INSERT INTO svp_plain VALUES (1, 7);
SELECT sys_start IS NOT NULL AS ok, sys_end FROM svp_plain;
ALTER TABLE svp_plain DROP PERIOD FOR system_time;
\d svp7
-- existing partitions
ALTER TABLE ONLY svp_plain SET SYSTEM VERSIONING;
ALTER TABLE svp7 ADD UNIQUE (x);
ALTER TABLE svp_plain SET SYSTEM VERSIONING (TIME CONFLICT ADJUST);
\d svp7
SELECT * FROM svp_indexes('svp_plain_history');
SELECT sys_start = svsince AS ok FROM svp_plain, pg_system_versioning WHERE svrelid = 'svp_plain'::regclass;
UPDATE svp_plain SET x = 'v';
SELECT id, k, x FROM svp_plain_history;
ALTER TABLE svp_plain DROP SYSTEM VERSIONING;
SELECT * FROM svp_versioned;
SELECT * FROM svp_indexes('svp_plain_history');
DROP TABLE svp_plain, svp_plain_history;
-- not supported
CREATE TEMP TABLE svp_temp (id int) PARTITION BY LIST (id) WITH SYSTEM VERSIONING;
CREATE TEMP TABLE svp_temp1 PARTITION OF svp_temp DEFAULT ON COMMIT DELETE ROWS;
DROP TABLE svp_temp;
CREATE FOREIGN DATA WRAPPER svp_dummy;
CREATE SERVER svp_server FOREIGN DATA WRAPPER svp_dummy;
CREATE FOREIGN TABLE svp_foreign PARTITION OF svp FOR VALUES IN (8) SERVER svp_server;
CREATE TABLE svp_mixed (id int) PARTITION BY LIST (id);
CREATE FOREIGN TABLE svp_foreign PARTITION OF svp_mixed DEFAULT SERVER svp_server;
ALTER TABLE svp_mixed SET SYSTEM VERSIONING;
DROP TABLE svp_mixed;
DROP FOREIGN DATA WRAPPER svp_dummy CASCADE;
CREATE TABLE svp_inh (id int) WITH SYSTEM VERSIONING;
CREATE TABLE svp_inh1 () INHERITS (svp_inh);
CREATE TABLE svp_inh1 (id int);
ALTER TABLE svp_inh1 INHERIT svp_inh;
ALTER TABLE svp_inh DROP SYSTEM VERSIONING, DROP PERIOD FOR system_time;
ALTER TABLE svp_inh1 INHERIT svp_inh;
ALTER TABLE svp_inh SET SYSTEM VERSIONING;
ALTER TABLE svp_inh1 SET SYSTEM VERSIONING;
DROP TABLE svp_inh, svp_inh1, svp_inh_history;

-- foreign keys between partitioned tables
CREATE TABLE svp_p (id int, k int, x text, PRIMARY KEY (id, k)) PARTITION BY LIST (k) WITH SYSTEM VERSIONING;
CREATE TABLE svp_p1 PARTITION OF svp_p FOR VALUES IN (1);
CREATE TABLE svp_p2 PARTITION OF svp_p FOR VALUES IN (2);
CREATE TABLE svp_c (id int, k int, pid int, FOREIGN KEY (pid, k) REFERENCES svp_p ON DELETE CASCADE ON UPDATE CASCADE)
  PARTITION BY LIST (k) WITH SYSTEM VERSIONING;
CREATE TABLE svp_c1 PARTITION OF svp_c FOR VALUES IN (1);
CREATE TABLE svp_c2 (LIKE svp_c INCLUDING ALL);
INSERT INTO svp_p VALUES (1, 1), (1, 2), (2, 2);
INSERT INTO svp_c2 VALUES (1, 2, 1);
ALTER TABLE svp_c ATTACH PARTITION svp_c2 FOR VALUES IN (2);
INSERT INTO svp_c VALUES (1, 1, 1), (2, 2, 2);
SELECT * FROM svp_indexes('svp_c_history');
UPDATE svp_p SET x = 'later';
DELETE FROM svp_p WHERE id = 2;
UPDATE svp_p SET id = 5 WHERE k = 1;
SELECT id, k, pid FROM svp_c ORDER BY k, id;
SELECT id, k, pid FROM svp_c_history ORDER BY k, id, sys_start;
-- as of any time, every row has its parent
SELECT count(*) AS orphans
  FROM (SELECT pid, k, sys_start AS s, sys_end AS e FROM svp_c UNION ALL SELECT pid, k, sys_start, sys_end FROM svp_c_history) c
 WHERE NOT tstzmultirange(tstzrange(c.s, c.e)) <@
   (SELECT range_agg(tstzrange(p.s, p.e)) FROM
     (SELECT id, k, sys_start AS s, sys_end AS e FROM svp_p UNION ALL SELECT id, k, sys_start, sys_end FROM svp_p_history) p
     WHERE p.id = c.pid AND p.k = c.k);
ALTER TABLE svp_c DETACH PARTITION svp_c2;
SELECT * FROM svp_indexes('svp_c2_history');
DROP TABLE svp_c, svp_c2, svp_p;

-- application-time period
CREATE TABLE svp_b (id int4range, x text, a date, b date, PERIOD FOR valid (a, b),
  PRIMARY KEY (id, valid WITHOUT OVERLAPS)) PARTITION BY LIST (id) WITH SYSTEM VERSIONING;
CREATE TABLE svp_b1 PARTITION OF svp_b FOR VALUES IN ('[1,2)');
CREATE TABLE svp_b2 PARTITION OF svp_b FOR VALUES IN ('[2,3)');
INSERT INTO svp_b VALUES ('[1,2)', 'one', '2020-01-01', '2021-01-01');
UPDATE svp_b FOR PORTION OF valid FROM '2020-04-01' TO '2020-05-01' SET id = '[2,3)', x = 'two';
SELECT tableoid::regclass, id, x, a, b, sys_start = (SELECT sys_end FROM svp_b_history) AS seamless FROM svp_b ORDER BY a;
SELECT id, x, a, b FROM svp_b_history;
ALTER TABLE svp_b DETACH PARTITION svp_b2;
SELECT count(*) FROM svp_b2_history;
DROP TABLE svp_b, svp_b2;

-- a change of the options doesn't make the rows look like our own
CREATE TABLE svp_own (id int);
INSERT INTO svp_own VALUES (1), (2);
ALTER TABLE svp_own SET SYSTEM VERSIONING;
BEGIN;
ALTER TABLE svp_own SET SYSTEM VERSIONING (TIME CONFLICT ADJUST);
UPDATE svp_own SET id = 3 WHERE id = 1;
COMMIT;
SELECT id FROM svp_own_history;

-- unlogged partitions would lose their rows after a crash, but not the history
CREATE TABLE svp_ul (id int) PARTITION BY LIST (id) WITH SYSTEM VERSIONING;
CREATE UNLOGGED TABLE svp_ul1 PARTITION OF svp_ul FOR VALUES IN (1);
CREATE TABLE svp_ul1 PARTITION OF svp_ul FOR VALUES IN (1);
ALTER TABLE svp_ul1 SET UNLOGGED;
CREATE UNLOGGED TABLE svp_ul2 (id int) WITH SYSTEM VERSIONING;
ALTER TABLE svp_ul ATTACH PARTITION svp_ul2 FOR VALUES IN (2);
ALTER TABLE svp_ul2 SET LOGGED;
ALTER TABLE svp_ul ATTACH PARTITION svp_ul2 FOR VALUES IN (2);
DROP TABLE svp_ul;
CREATE TABLE svp_ul (id int) PARTITION BY LIST (id);
CREATE UNLOGGED TABLE svp_ul1 PARTITION OF svp_ul FOR VALUES IN (1);
ALTER TABLE svp_ul SET SYSTEM VERSIONING;
DROP TABLE svp_ul;

-- unique indexes of single partitions
CREATE TABLE svp_l (id int, u int) PARTITION BY LIST (id) WITH SYSTEM VERSIONING;
CREATE TABLE svp_l1 PARTITION OF svp_l FOR VALUES IN (1);
CREATE TABLE svp_l2 PARTITION OF svp_l FOR VALUES IN (2);
INSERT INTO svp_l VALUES (2, 100), (2, 100);
UPDATE svp_l SET u = 5;
DELETE FROM svp_l;
SELECT svvalid FROM pg_system_versioning WHERE svrelid = 'svp_l'::regclass;
-- the old versions of the other partition don't matter
CREATE UNIQUE INDEX ON svp_l1 (u);
SELECT svvalid FROM pg_system_versioning WHERE svrelid = 'svp_l'::regclass;
SELECT problem FROM pg_check_versioning('svp_l');
CREATE UNIQUE INDEX ON svp_l2 (u);
SELECT svvalid FROM pg_system_versioning WHERE svrelid = 'svp_l'::regclass;
SELECT problem, relation, other_relation FROM pg_check_versioning('svp_l');
DROP TABLE svp_l;
-- the same with an existing history
CREATE TABLE svp_l (id int, u int, s timestamptz GENERATED ALWAYS AS ROW START,
  e timestamptz GENERATED ALWAYS AS ROW END, PERIOD FOR SYSTEM_TIME (s, e)) PARTITION BY LIST (id);
CREATE TABLE svp_l1 PARTITION OF svp_l FOR VALUES IN (1);
CREATE UNIQUE INDEX ON svp_l1 (u);
CREATE TABLE svp_lh (id int, u int, s timestamptz NOT NULL, e timestamptz NOT NULL);
INSERT INTO svp_lh VALUES (1, 100, '2020-01-01', '2021-01-01'), (1, 100, '2020-06-01', '2021-06-01');
ALTER TABLE svp_l SET SYSTEM VERSIONING (HISTORY TABLE svp_lh);
UPDATE svp_lh SET id = 2;
ALTER TABLE svp_l SET SYSTEM VERSIONING (HISTORY TABLE svp_lh);
SELECT problem FROM pg_check_versioning('svp_l');
DROP TABLE svp_l;

DROP TABLE svp;
DROP TABLE svp_own;
SELECT * FROM svp_versioned;
SELECT count(*) FROM pg_period WHERE NOT EXISTS (SELECT FROM pg_class WHERE oid = perrelid);
DROP VIEW svp_versioned;
DROP FUNCTION svp_indexes, svp_since;
