--
-- SYSTEM VERSIONING: SUSPEND and RESUME
--
SET client_min_messages = warning;
CREATE ROLE regress_svs_role;
CREATE TABLE svs (id int PRIMARY KEY, x text) WITH SYSTEM VERSIONING;
CREATE VIEW svs_gaps AS
  SELECT vgrelid::regclass AS tab,
         CASE WHEN vgrole = session_user THEN 'session_user' ELSE vgrole END AS vgrole,
         vgstart < vgend AS ok, vgend = 'infinity' AS open
    FROM pg_versioning_gap WHERE vgrelid::regclass::text ~ '^svs'
    ORDER BY vgrelid::regclass::text COLLATE "C", vgstart, oid;
INSERT INTO svs VALUES (1, 'a'), (2, 'b'), (3, 'c');
UPDATE svs SET x = 'a2' WHERE id = 1;

ALTER TABLE svs OWNER TO regress_svs_role;
GRANT SYSTEM VERSIONING ON svs TO regress_svs_role;	-- the owner lacks it
SET ROLE regress_svs_role;
ALTER TABLE svs SET SYSTEM VERSIONING SUSPEND;
RESET ROLE;
\d svs
SELECT * FROM svs_gaps;
SELECT svsuspended FROM pg_system_versioning WHERE svrelid = 'svs'::regclass;
-- no old versions, but new system times
SELECT max(sys_start) AS before FROM svs \gset
UPDATE svs SET x = 'a3' WHERE id = 1;
DELETE FROM svs WHERE id = 2;
INSERT INTO svs VALUES (3, 'c2') ON CONFLICT (id) DO UPDATE SET x = excluded.x;
MERGE INTO svs USING (VALUES (1), (4)) v(i) ON id = i
  WHEN MATCHED THEN UPDATE SET x = 'a4' WHEN NOT MATCHED THEN INSERT VALUES (i, 'd');
SELECT id, x, sys_start > :'before' AS new FROM svs ORDER BY id;
SELECT id, x FROM svs_history;
-- the history is still protected
DELETE FROM svs_history;
TRUNCATE svs;
ALTER TABLE svs SET SYSTEM VERSIONING SUSPEND;
-- the definition can be changed as usual
ALTER TABLE svs ADD COLUMN y int DEFAULT 1;
ALTER TABLE svs SET SYSTEM VERSIONING (TIME CONFLICT ADJUST);
ALTER TABLE svs SET SYSTEM VERSIONING RESUME;
ALTER TABLE svs SET SYSTEM VERSIONING RESUME;
SELECT * FROM svs_gaps;
-- everything after the gap is complete
SELECT bool_and(sys_start < vgend) AS ok FROM svs, pg_versioning_gap WHERE vgrelid = 'svs'::regclass;
UPDATE svs SET x = 'a5' WHERE id = 1;
SELECT h.id, h.x, h.y, h.sys_end >= vgend AS after FROM svs_history h, pg_versioning_gap
  WHERE vgrelid = 'svs'::regclass ORDER BY h.sys_start;
\d svs

-- in a transaction
BEGIN;
UPDATE svs SET x = 'old' WHERE id = 1;
ALTER TABLE svs SET SYSTEM VERSIONING SUSPEND;
UPDATE svs SET x = 'bulk';
ALTER TABLE svs SET SYSTEM VERSIONING RESUME;
UPDATE svs SET x = 'after' WHERE id = 1;
COMMIT;
SELECT id, x FROM svs ORDER BY id;
SELECT id, x FROM svs_history ORDER BY id, sys_start;
BEGIN;
ALTER TABLE svs SET SYSTEM VERSIONING SUSPEND;
ROLLBACK;
SELECT * FROM svs_gaps;

-- the name of the role stays
CREATE TABLE svs2 (id int PRIMARY KEY) WITH SYSTEM VERSIONING;
ALTER TABLE svs2 SET SYSTEM VERSIONING SUSPEND, ADD COLUMN x int;
ALTER TABLE svs OWNER TO CURRENT_USER;
DROP ROLE regress_svs_role;
SELECT * FROM svs_gaps;

-- the gaps go away with the history
ALTER TABLE svs2 DROP SYSTEM VERSIONING DROP HISTORY;
SELECT tab, ok, open FROM svs_gaps;
ALTER TABLE svs2 SET SYSTEM VERSIONING;
SELECT svsuspended FROM pg_system_versioning WHERE svrelid = 'svs2'::regclass;
DROP TABLE svs;
SELECT count(*) FROM pg_versioning_gap
  WHERE vgrelid::regclass::text ~ '^svs' OR vgrelid NOT IN (SELECT oid FROM pg_class);

-- a parent that is removed in the gap
CREATE TABLE svs_p (id int PRIMARY KEY) WITH SYSTEM VERSIONING;
CREATE TABLE svs_c (id int PRIMARY KEY, pid int REFERENCES svs_p ON DELETE CASCADE) WITH SYSTEM VERSIONING;
INSERT INTO svs_p VALUES (1), (2);
INSERT INTO svs_c VALUES (1, 1), (2, 2);
ALTER TABLE svs_p SET SYSTEM VERSIONING SUSPEND;
DELETE FROM svs_p WHERE id = 1;
ALTER TABLE svs_p SET SYSTEM VERSIONING RESUME;
DELETE FROM svs_p WHERE id = 2;
SELECT id FROM svs_p_history;
SELECT id, pid FROM svs_c_history ORDER BY id;
DROP TABLE svs_p, svs_c;

-- errors
CREATE TABLE svs (id int);
ALTER TABLE svs SET SYSTEM VERSIONING SUSPEND;
ALTER TABLE svs SET SYSTEM VERSIONING RESUME;
ALTER TABLE svs SET SYSTEM VERSIONING stop;
ALTER TABLE svs2_history SET SYSTEM VERSIONING SUSPEND;
DROP TABLE svs, svs2;
DROP VIEW svs_gaps;
