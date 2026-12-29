--
-- Who has changed a row and how: GENERATED ALWAYS AS (SESSION_USER),
-- (CURRENT CLIENT_USERID) and (DATA CHANGE OPERATION), and
-- ON DELETE ADD EXTRA ROW
--

CREATE ROLE regress_hu_app LOGIN;
CREATE ROLE regress_hu_tech LOGIN;
CREATE SCHEMA hu;
GRANT USAGE, CREATE ON SCHEMA hu TO regress_hu_app, regress_hu_tech;
GRANT SET ON PARAMETER client_userid TO regress_hu_app;
SET search_path = hu;

CREATE TABLE ord (
    id int PRIMARY KEY,
    status text,
    acct text GENERATED ALWAYS AS (SESSION_USER),
    usr varchar(20) GENERATED ALWAYS AS (CURRENT CLIENT_USERID),
    op char(1) GENERATED ALWAYS AS (DATA CHANGE OPERATION)
) WITH SYSTEM VERSIONING (HISTORY TABLE ord_history, ON DELETE ADD EXTRA ROW);
CREATE TABLE pos (
    ord_id int REFERENCES ord ON DELETE CASCADE ON UPDATE CASCADE,
    no int,
    item text,
    usr text GENERATED ALWAYS AS (CURRENT CLIENT_USERID),
    op text GENERATED ALWAYS AS (DATA CHANGE OPERATION),
    PRIMARY KEY (ord_id, no)
) WITH SYSTEM VERSIONING (HISTORY TABLE pos_history, ON DELETE ADD EXTRA ROW);
GRANT ALL ON ord, pos TO regress_hu_app, regress_hu_tech;
GRANT SELECT HISTORY ON ord, pos TO regress_hu_app, regress_hu_tech;
\d ord
\d ord_history
SELECT attname, attgenerated FROM pg_attribute
  WHERE attrelid = 'ord'::regclass AND attnum > 0 ORDER BY attnum;
SELECT column_name, is_generated, generation_expression
  FROM information_schema.columns
  WHERE table_schema = 'hu' AND table_name = 'ord' ORDER BY ordinal_position;

-- all versions, without the times
CREATE VIEW ord_all AS
  SELECT id, status, acct, usr, op,
         CASE WHEN sys_end = 'infinity' THEN 'current'
              WHEN sys_start = sys_end THEN 'deleted' ELSE 'old' END AS version,
         sys_start, sys_end
  FROM ord FOR SYSTEM_TIME ALL;
CREATE VIEW pos_all AS
  SELECT ord_id, no, item, usr, op,
         CASE WHEN sys_end = 'infinity' THEN 'current'
              WHEN sys_start = sys_end THEN 'deleted' ELSE 'old' END AS version,
         sys_start, sys_end
  FROM pos FOR SYSTEM_TIME ALL;
GRANT SELECT ON ord_all, pos_all TO regress_hu_app, regress_hu_tech;

--
-- The application passes its user in each transaction
--
SET SESSION AUTHORIZATION regress_hu_app;
BEGIN;
SET LOCAL client_userid = 'anna';
INSERT INTO ord VALUES (1, 'new'), (2, 'new');
INSERT INTO pos VALUES (1, 1, 'nut'), (1, 2, 'bolt'), (2, 1, 'screw');
COMMIT;
BEGIN;
SELECT set_config('client_userid', 'bert', true);
UPDATE ord SET status = 'paid' WHERE id = 1 RETURNING id, status, acct, usr, op;
COMMIT;
-- nothing is left of it for the next one
SELECT current_setting('client_userid') = '' AS is_empty;
UPDATE ord SET status = 'sent' WHERE id = 1;
BEGIN;
SET LOCAL client_userid = 'carl';
DELETE FROM ord WHERE id = 1;
COMMIT;
-- others change the database directly
SET SESSION AUTHORIZATION regress_hu_tech;
UPDATE pos SET item = 'nail' WHERE ord_id = 2;
DELETE FROM pos WHERE ord_id = 2;
RESET SESSION AUTHORIZATION;
SELECT id, status, acct, usr, op, version FROM ord_all ORDER BY id, sys_end, sys_start;
SELECT ord_id, no, item, usr, op, version FROM pos_all ORDER BY ord_id, no, sys_end, sys_start;
-- the cascade has the same time
SELECT DISTINCT p.sys_end = o.sys_end AS same
  FROM pos_history p JOIN ord_history o ON o.id = p.ord_id
  WHERE p.op = 'D' AND o.op = 'D';
SELECT * FROM pg_check_versioning('ord');
SELECT * FROM pg_check_versioning('pos');

-- the extra row is never current
SELECT count(*) FROM ord_history h, LATERAL (SELECT h.sys_end AS t) x
  WHERE h.op = 'D' AND EXISTS
    (SELECT FROM ord FOR SYSTEM_TIME ALL v
     WHERE v.id = h.id AND v.sys_start <= t AND t < v.sys_end);

--
-- Nobody else can pass a name, nor can one last longer than the transaction
--
SET SESSION AUTHORIZATION regress_hu_tech;
BEGIN;
SET LOCAL client_userid = 'anna';	-- error
ROLLBACK;
SELECT set_config('client_userid', 'anna', true);	-- error
INSERT INTO ord (id, usr) VALUES (3, 'anna');	-- error
INSERT INTO ord (id, usr) OVERRIDING SYSTEM VALUE VALUES (3, 'anna');	-- error
INSERT INTO ord (id, usr, sys_start) OVERRIDING SYSTEM VALUE VALUES (3, 'anna', '2020-01-01');	-- error
UPDATE ord SET usr = 'anna';	-- error
RESET SESSION AUTHORIZATION;
SET SESSION AUTHORIZATION regress_hu_app;
SET client_userid = 'anna';	-- error
SELECT set_config('client_userid', 'anna', false);	-- error
RESET client_userid;
SET client_userid TO DEFAULT;
RESET SESSION AUTHORIZATION;
ALTER ROLE regress_hu_app SET client_userid = 'anna';	-- error
ALTER SYSTEM SET client_userid = 'anna';	-- error
CREATE FUNCTION f() RETURNS void LANGUAGE sql SET client_userid = 'anna' AS '';	-- error
-- savepoints
BEGIN;
SET LOCAL client_userid = 'anna';
SAVEPOINT s;
SET LOCAL client_userid = 'bert';
ROLLBACK TO s;
SHOW client_userid;
-- the name must fit
SET LOCAL client_userid = 'a name with more than twenty characters';
INSERT INTO ord VALUES (3);	-- error
ROLLBACK;

-- a function with the rights of its owner doesn't hide who called it
CREATE FUNCTION add_ord(int) RETURNS void LANGUAGE sql SECURITY DEFINER
  AS 'INSERT INTO hu.ord VALUES ($1, ''func'')';
SET SESSION AUTHORIZATION regress_hu_tech;
SELECT add_ord(3);
RESET SESSION AUTHORIZATION;
SELECT id, acct, usr, op FROM ord WHERE id = 3;

--
-- Several changes in one transaction
--
TRUNCATE ord, pos;	-- error
DELETE FROM ord;
CREATE FUNCTION clear_history() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  DELETE FROM ord;
  EXECUTE 'DELETE HISTORY FROM ord';
  EXECUTE 'DELETE HISTORY FROM pos';
END $$;
GRANT DELETE HISTORY ON ord, pos TO CURRENT_USER;
SELECT clear_history();
-- a row that nobody else has seen
BEGIN;
INSERT INTO ord VALUES (1, 'a'), (2, 'a');
UPDATE ord SET status = 'b';
DELETE FROM ord WHERE id = 2;
COMMIT;
SELECT id, status, op, version FROM ord_all ORDER BY id, sys_end, sys_start;
-- update and delete
BEGIN;
UPDATE ord SET status = 'c';
UPDATE ord SET status = 'd';
DELETE FROM ord;
COMMIT;
SELECT id, status, op, version FROM ord_all ORDER BY id, sys_end, sys_start;
-- the key returns and goes again
BEGIN;
INSERT INTO ord VALUES (1, 'e'), (2, 'e');
COMMIT;
BEGIN;
DELETE FROM ord WHERE id = 1;
UPDATE ord SET id = 1 WHERE id = 2;
DELETE FROM ord WHERE id = 1;
INSERT INTO ord VALUES (1, 'f');
COMMIT;
SELECT id, status, op, version FROM ord_all ORDER BY id, sys_end, sys_start, status, op;
SELECT * FROM pg_check_versioning('ord');
-- rolled back
BEGIN;
DELETE FROM ord;
ROLLBACK;
SELECT count(*) FROM ord_history WHERE status = 'f';
-- other commands
SELECT clear_history();
INSERT INTO ord VALUES (1, 'a');
INSERT INTO ord VALUES (1, 'b'), (2, 'b')
  ON CONFLICT (id) DO UPDATE SET status = excluded.status RETURNING id, status, op;
MERGE INTO ord USING (VALUES (1), (2), (3)) v (id) ON ord.id = v.id
  WHEN MATCHED AND ord.id = 1 THEN DELETE
  WHEN MATCHED THEN UPDATE SET status = 'm'
  WHEN NOT MATCHED THEN INSERT VALUES (v.id, 'm')
  RETURNING merge_action(), ord.id, status, op;
SELECT id, status, op, version FROM ord_all ORDER BY id, sys_end, sys_start;
SELECT clear_history();

-- triggers see the values of the old row, and NULL for the new one until the
-- row is complete
CREATE FUNCTION show_ord() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  RAISE NOTICE '% %: old %, new %', TG_WHEN, TG_OP, OLD.op, NEW.op;
  RETURN COALESCE(NEW, OLD);
END $$;
CREATE TRIGGER t1 BEFORE INSERT OR UPDATE OR DELETE ON ord FOR EACH ROW EXECUTE FUNCTION show_ord();
CREATE TRIGGER t2 AFTER INSERT OR UPDATE OR DELETE ON ord FOR EACH ROW EXECUTE FUNCTION show_ord();
INSERT INTO ord VALUES (1, 'a');
UPDATE ord SET status = 'b';
DELETE FROM ord;
DROP TRIGGER t1 ON ord;
DROP TRIGGER t2 ON ord;

-- constraints and indexes can use the columns
CREATE INDEX ord_op ON ord (op);
ALTER TABLE ord ADD CONSTRAINT c CHECK (status IS DISTINCT FROM 'x' OR op = 'I');
INSERT INTO ord VALUES (1, 'x');
\set VERBOSITY terse
UPDATE ord SET status = 'x';	-- error
\set VERBOSITY default
UPDATE ord SET status = 'y';
SET enable_seqscan = off;
SELECT id, op FROM ord WHERE op = 'U';
RESET enable_seqscan;
DROP INDEX ord_op;
ALTER TABLE ord DROP CONSTRAINT c;

--
-- Erasure
--
SELECT clear_history();
INSERT INTO ord VALUES (1, 'a'), (2, 'a');
DELETE FROM ord WHERE id = 1;
ERASE FROM ord WHERE id = 2;
REDACT HISTORY ord (status, usr, op) WHERE id = 1;	-- error
REDACT HISTORY ord (status, usr) WHERE id = 1;
SELECT id, status, usr, op, version FROM ord_all ORDER BY id, sys_end, sys_start;
SELECT * FROM pg_check_versioning('ord');

--
-- Import
--
SELECT clear_history();
\copy ord (id, status, acct, usr, op, sys_start, sys_end) from stdin
1	a	x	anna	I	2020-01-01 00:00:00+00	2020-02-01 00:00:00+00
1	b	x	bert	U	2020-02-01 00:00:00+00	2020-03-01 00:00:00+00
1	b	x	carl	D	2020-03-01 00:00:00+00	2020-03-01 00:00:00+00
1	c	x	anna	I	2020-04-01 00:00:00+00	infinity
2	c	x	\N	\N	2020-04-01 00:00:00+00	infinity
\.
SELECT id, status, acct, usr, op, version FROM ord_all ORDER BY id, sys_end, sys_start;
SELECT * FROM pg_check_versioning('ord');
INSERT INTO ord (id, status, usr, op, sys_start) OVERRIDING SYSTEM VALUE
  VALUES (3, 'd', 'dora', 'I', '2020-05-01 00:00:00+00');
INSERT INTO ord (id, status, sys_start) OVERRIDING SYSTEM VALUE
  VALUES (4, 'd', '2020-05-01 00:00:00+00');
SELECT id, status, acct, usr, op FROM ord WHERE id > 2 ORDER BY id;
\copy ord (id, usr) from stdin
\.
INSERT INTO ord (id, sys_start, sys_end) OVERRIDING SYSTEM VALUE
  VALUES (5, '2020-02-01 00:00:00+00', '2020-01-01 00:00:00+00');	-- error
INSERT INTO ord (id, sys_start, sys_end) OVERRIDING SYSTEM VALUE
  VALUES (1, '2020-02-10 00:00:00+00', '2020-02-11 00:00:00+00');	-- error
-- the operation has to fit the system time
INSERT INTO ord (id, op, sys_start, sys_end) OVERRIDING SYSTEM VALUE
  VALUES (5, 'I', '2020-01-01 00:00:00+00', '2020-01-01 00:00:00+00');	-- error
INSERT INTO ord (id, op, sys_start, sys_end) OVERRIDING SYSTEM VALUE
  VALUES (5, NULL, '2020-01-01 00:00:00+00', '2020-01-01 00:00:00+00');	-- error
INSERT INTO ord (id, op, sys_start, sys_end) OVERRIDING SYSTEM VALUE
  VALUES (5, 'D', '2020-01-01 00:00:00+00', '2020-02-01 00:00:00+00');	-- error
INSERT INTO ord (id, op, sys_start) OVERRIDING SYSTEM VALUE
  VALUES (5, 'D', '2020-01-01 00:00:00+00');	-- error
-- a row can't be deleted while a version of it goes on
INSERT INTO ord (id, op, sys_start, sys_end) OVERRIDING SYSTEM VALUE
  VALUES (1, 'D', '2020-02-10 00:00:00+00', '2020-02-10 00:00:00+00');	-- error
INSERT INTO ord (id, op, sys_start, sys_end) OVERRIDING SYSTEM VALUE VALUES
  (5, 'D', '2020-01-10 00:00:00+00', '2020-01-10 00:00:00+00'),
  (5, 'I', '2020-01-01 00:00:00+00', '2020-01-20 00:00:00+00');	-- error
INSERT INTO ord (id, op, sys_start, sys_end) OVERRIDING SYSTEM VALUE VALUES
  (5, 'D', '2020-01-10 00:00:00+00', '2020-01-10 00:00:00+00'),
  (5, 'I', '2020-01-01 00:00:00+00', '2020-01-10 00:00:00+00'),
  (5, 'I', '2020-01-10 00:00:00+00', '2020-01-20 00:00:00+00');
SELECT * FROM pg_check_versioning('ord');
-- without the import, only a check can find that
CREATE TABLE opchk (id int PRIMARY KEY, op text GENERATED ALWAYS AS (DATA CHANGE OPERATION))
  WITH SYSTEM VERSIONING (ON DELETE ADD EXTRA ROW);
ALTER TABLE opchk DROP SYSTEM VERSIONING KEEP HISTORY;
INSERT INTO opchk_history (id, op, sys_start, sys_end)
  VALUES (6, 'I', '2020-01-01 00:00:00+00', '2020-01-01 00:00:00+00');
ALTER TABLE opchk SET SYSTEM VERSIONING (HISTORY TABLE opchk_history, ON DELETE ADD EXTRA ROW);	-- error
UPDATE opchk_history SET op = 'D';
INSERT INTO opchk_history (id, op, sys_start, sys_end)
  VALUES (6, 'D', '2020-01-01 00:00:00+00', '2020-02-01 00:00:00+00');
ALTER TABLE opchk SET SYSTEM VERSIONING (HISTORY TABLE opchk_history, ON DELETE ADD EXTRA ROW);	-- error
UPDATE opchk_history SET op = 'I', sys_start = '2019-12-01 00:00:00+00' WHERE sys_start < sys_end;
ALTER TABLE opchk SET SYSTEM VERSIONING (HISTORY TABLE opchk_history, ON DELETE ADD EXTRA ROW);	-- error
UPDATE opchk_history SET op = 'X' WHERE op = 'I';
ALTER TABLE opchk SET SYSTEM VERSIONING (HISTORY TABLE opchk_history, ON DELETE ADD EXTRA ROW);	-- error
UPDATE opchk_history SET op = 'I', sys_start = '2020-01-01 00:00:00+00' WHERE op = 'X';
ALTER TABLE opchk SET SYSTEM VERSIONING (HISTORY TABLE opchk_history, ON DELETE ADD EXTRA ROW);
SELECT * FROM pg_check_versioning('opchk');
DROP TABLE opchk;

--
-- Definition
--
CREATE TABLE bad (a text GENERATED ALWAYS AS (SESSION_USER));	-- error
CREATE TABLE bad (a text GENERATED ALWAYS AS (CURRENT CLIENT_USERID));	-- error
CREATE TABLE bad (a text GENERATED ALWAYS AS (DATA CHANGE OPERATION));	-- error
CREATE TABLE bad (a text GENERATED BY DEFAULT AS (DATA CHANGE OPERATION)) WITH SYSTEM VERSIONING;	-- error
CREATE TABLE bad (a int GENERATED ALWAYS AS (DATA CHANGE OPERATION)) WITH SYSTEM VERSIONING;	-- error
CREATE DOMAIN dom AS text;
CREATE TABLE bad (a dom GENERATED ALWAYS AS (SESSION_USER)) WITH SYSTEM VERSIONING;	-- error
CREATE TABLE bad (a text GENERATED ALWAYS AS (SESSION_USER) WITHOUT SYSTEM VERSIONING) WITH SYSTEM VERSIONING;	-- error
CREATE TABLE bad (a text GENERATED ALWAYS AS (CURRENT_USER)) WITH SYSTEM VERSIONING;	-- error
CREATE TABLE bad (a text) WITH SYSTEM VERSIONING (ON DELETE ADD EXTRA ROW);	-- error
CREATE TABLE bad (a text GENERATED ALWAYS AS (DATA CHANGE OPERATION),
  b text GENERATED ALWAYS AS (a || 'x') STORED) WITH SYSTEM VERSIONING;	-- error
-- the new keywords are still good for names
CREATE TABLE names (change int, operation int, extra int, client_userid int, data int, current int);
SELECT change, operation, extra, client_userid, data, current FROM names;
DROP TABLE names;

-- a table that has existed before
CREATE TABLE later (id int PRIMARY KEY, x text);
INSERT INTO later VALUES (1, 'a'), (2, 'a');
ALTER TABLE later ADD COLUMN op text GENERATED ALWAYS AS (DATA CHANGE OPERATION);	-- error
ALTER TABLE later SET SYSTEM VERSIONING (HISTORY TABLE later_history);
DELETE FROM later WHERE id = 2;
ALTER TABLE later SET SYSTEM VERSIONING (ON DELETE ADD EXTRA ROW);	-- error
ALTER TABLE later ADD COLUMN usr text GENERATED ALWAYS AS (SESSION_USER),
  ADD COLUMN op text GENERATED ALWAYS AS (DATA CHANGE OPERATION);
SELECT indexrelid::regclass, indisunique, indisreplident FROM pg_index
  WHERE indrelid = 'later_history'::regclass ORDER BY indexrelid::regclass::text COLLATE "C";
ALTER TABLE later SET SYSTEM VERSIONING (ON DELETE ADD EXTRA ROW);
ALTER TABLE later SET SYSTEM VERSIONING (ON DELETE ADD EXTRA ROW);
ALTER TABLE later SET SYSTEM VERSIONING (ON DELETE ADD EXTRA ROW, ON DELETE ADD EXTRA ROW);	-- error
SELECT indexrelid::regclass, indisunique, indisreplident FROM pg_index
  WHERE indrelid = 'later_history'::regclass ORDER BY indexrelid::regclass::text COLLATE "C";
SELECT relreplident FROM pg_class WHERE oid = 'later_history'::regclass;
SELECT id, x, usr IS NULL AS usr, op FROM later;
DELETE FROM later;
SELECT id, x, op, sys_start = sys_end AS extra FROM later_history ORDER BY id, sys_end, sys_start;
SELECT * FROM pg_check_versioning('later');
-- a new primary key
ALTER TABLE later DROP CONSTRAINT later_pkey;
ALTER TABLE later ADD PRIMARY KEY (id);
SELECT indexrelid::regclass, indisunique FROM pg_index
  WHERE indrelid = 'later_history'::regclass ORDER BY indexrelid::regclass::text COLLATE "C";
INSERT INTO later VALUES (1, 'b');
DELETE FROM later;
-- without the expression, it is an ordinary column
ALTER TABLE later ALTER COLUMN op DROP EXPRESSION;	-- error
ALTER TABLE later DROP COLUMN op KEEP HISTORY;	-- error
ALTER TABLE later DROP PERIOD FOR SYSTEM_TIME;	-- error
ALTER TABLE later ALTER COLUMN usr SET EXPRESSION AS (x);	-- error
ALTER TABLE later ALTER COLUMN usr SET DEFAULT 'x';	-- error
ALTER TABLE later ALTER COLUMN usr TYPE int USING 1;	-- error
ALTER TABLE later ALTER COLUMN usr TYPE int;	-- error
ALTER TABLE later ALTER COLUMN usr TYPE varchar(100);
ALTER TABLE later ALTER COLUMN usr DROP EXPRESSION;
INSERT INTO later (id, x, usr) VALUES (5, 'c', 'me');
SELECT id, x, usr, op FROM later;
-- with the history that it had
ALTER TABLE later DROP SYSTEM VERSIONING KEEP HISTORY;
ALTER TABLE later SET SYSTEM VERSIONING (HISTORY TABLE later_history);	-- error
ALTER TABLE later SET SYSTEM VERSIONING (HISTORY TABLE later_history, ON DELETE ADD EXTRA ROW);
ALTER TABLE later DROP SYSTEM VERSIONING DROP HISTORY;
ALTER TABLE later DROP PERIOD FOR SYSTEM_TIME;	-- error
UPDATE later SET x = 'd' RETURNING id, x, op;
ALTER TABLE later ALTER COLUMN op DROP EXPRESSION;
ALTER TABLE later DROP PERIOD FOR SYSTEM_TIME;
\d later

-- LIKE
CREATE TABLE like1 (LIKE ord INCLUDING ALL);
\d like1
CREATE TABLE like2 (LIKE ord INCLUDING GENERATED);
\d like2
CREATE TABLE like3 (LIKE ord);
\d like3

--
-- Columns WITHOUT SYSTEM VERSIONING don't make a new version, so the version
-- keeps what was recorded
--
CREATE TABLE unv (id int PRIMARY KEY, x text, hits int WITHOUT SYSTEM VERSIONING,
  op text GENERATED ALWAYS AS (DATA CHANGE OPERATION),
  usr text GENERATED ALWAYS AS (CURRENT CLIENT_USERID))
  WITH SYSTEM VERSIONING (HISTORY TABLE unv_history);
INSERT INTO unv VALUES (1, 'a', 0);
BEGIN;
SET LOCAL client_userid = 'anna';
UPDATE unv SET hits = 1;
COMMIT;
SELECT id, x, hits, op, usr <> 'anna' AS unchanged FROM unv;
SELECT count(*) FROM unv_history;
BEGIN;
SET LOCAL client_userid = 'anna';
UPDATE unv SET x = 'b';
COMMIT;
SELECT id, x, hits, op, usr FROM unv;
-- no extra row without the option
DELETE FROM unv;
SELECT id, x, op FROM unv_history ORDER BY sys_end;

--
-- Suspended
--
SELECT clear_history();
INSERT INTO ord VALUES (1, 'a');
ALTER TABLE ord SET SYSTEM VERSIONING SUSPEND;
DELETE FROM ord;
ALTER TABLE ord SET SYSTEM VERSIONING RESUME;
SELECT count(*) FROM ord_history;

--
-- Application time
--
CREATE TABLE price (
    id int, vfrom date, vto date, amount int,
    op text GENERATED ALWAYS AS (DATA CHANGE OPERATION),
    usr text GENERATED ALWAYS AS (CURRENT CLIENT_USERID),
    PERIOD FOR valid (vfrom, vto),
    PRIMARY KEY (id, valid WITHOUT OVERLAPS)
) WITH SYSTEM VERSIONING (HISTORY TABLE price_history, ON DELETE ADD EXTRA ROW);
CREATE FUNCTION show_price() RETURNS TABLE (id int, vfrom date, vto date, amount int, op text, usr text, version text)
LANGUAGE sql AS $$
  SELECT id, vfrom, vto, amount, op, usr,
         CASE WHEN sys_end = 'infinity' THEN 'current'
              WHEN sys_start = sys_end THEN 'deleted' ELSE 'old' END
  FROM price FOR SYSTEM_TIME ALL
  ORDER BY sys_end, sys_start, id, vfrom, vto $$;
SET datestyle = ISO;
BEGIN;
SET LOCAL client_userid = 'anna';
INSERT INTO price VALUES (1, '2024-01-01', '2025-01-01', 10);
COMMIT;
BEGIN;
SET LOCAL client_userid = 'bert';
UPDATE price FOR PORTION OF valid FROM '2024-04-01' TO '2024-07-01' SET amount = 20;
COMMIT;
SELECT * FROM show_price();
BEGIN;
SET LOCAL client_userid = 'carl';
-- one part is shortened, one disappears
DELETE FROM price FOR PORTION OF valid FROM '2024-02-01' TO '2024-07-01';
COMMIT;
SELECT * FROM show_price();
BEGIN;
SET LOCAL client_userid = 'dora';
INSERT INTO price VALUES (1, '2024-08-01', '2024-09-01', 30) ON OVERLAP REPLACE;
COMMIT;
SELECT * FROM show_price();
SELECT * FROM pg_check_versioning('price');
-- all in one transaction
DELETE FROM price;
BEGIN;
INSERT INTO price VALUES (2, '2024-01-01', '2025-01-01', 10);
UPDATE price FOR PORTION OF valid FROM '2024-04-01' TO '2024-07-01' SET amount = 20;
COMMIT;
SELECT id, vfrom, vto, amount, op FROM price ORDER BY vfrom;

-- without versioning
CREATE TABLE plain (
    id int, vfrom date, vto date, amount int,
    op text GENERATED ALWAYS AS (DATA CHANGE OPERATION),
    s timestamptz GENERATED ALWAYS AS ROW START,
    e timestamptz GENERATED ALWAYS AS ROW END,
    PERIOD FOR SYSTEM_TIME (s, e),
    PERIOD FOR valid (vfrom, vto),
    PRIMARY KEY (id, valid WITHOUT OVERLAPS));
INSERT INTO plain VALUES (1, '2024-01-01', '2025-01-01', 10);
UPDATE plain FOR PORTION OF valid FROM '2024-04-01' TO '2024-07-01' SET amount = 20;
INSERT INTO plain VALUES (1, '2024-11-01', '2024-12-01', 30) ON OVERLAP REPLACE;
SELECT id, vfrom, vto, amount, op FROM plain ORDER BY vfrom;
DROP TABLE plain;

--
-- Partitions
--
CREATE TABLE part (id int, k int, x text,
    op text GENERATED ALWAYS AS (DATA CHANGE OPERATION),
    PRIMARY KEY (id, k)) PARTITION BY LIST (k)
  WITH SYSTEM VERSIONING (HISTORY TABLE part_history, ON DELETE ADD EXTRA ROW);
CREATE TABLE part1 PARTITION OF part FOR VALUES IN (1);
CREATE TABLE part2 PARTITION OF part FOR VALUES IN (2);
INSERT INTO part1 VALUES (9, 1, 'a');	-- without routing
DELETE FROM part WHERE id = 9;
CREATE TABLE part3 PARTITION OF part
  (op GENERATED ALWAYS AS (SESSION_USER)) FOR VALUES IN (3);	-- error
INSERT INTO part VALUES (1, 1, 'a'), (2, 1, 'a'), (3, 2, 'a');
UPDATE part SET k = 2 WHERE id = 1;	-- moves
SELECT tableoid::regclass, id, k, x, op FROM part ORDER BY id;
DELETE FROM part1;
DELETE FROM part WHERE id = 1;
SELECT id, k, x, op, sys_start = sys_end AS extra FROM part_history ORDER BY id, sys_end, sys_start;
BEGIN;
INSERT INTO part VALUES (4, 1, 'a');
UPDATE part SET k = 2 WHERE id = 4;
COMMIT;
SELECT id, k, x, op FROM part ORDER BY id;
ALTER TABLE part DETACH PARTITION part2;
DELETE FROM part2;
SELECT h.id, h.k, h.x, h.op FROM part2 FOR SYSTEM_TIME ALL h ORDER BY id, sys_end, sys_start;
ALTER TABLE part ATTACH PARTITION part2 FOR VALUES IN (2);
SELECT id, k, x, op, sys_start = sys_end AS extra FROM part_history ORDER BY id, sys_end, sys_start;
SELECT * FROM pg_check_versioning('part');
CREATE TABLE noextra (id int, k int, x text,
    op text GENERATED ALWAYS AS (DATA CHANGE OPERATION),
    PRIMARY KEY (id, k)) PARTITION BY LIST (k)
  WITH SYSTEM VERSIONING (HISTORY TABLE noextra_history);
ALTER TABLE part DETACH PARTITION part1;
ALTER TABLE noextra ATTACH PARTITION part1 FOR VALUES IN (1);	-- error
ALTER TABLE noextra SET SYSTEM VERSIONING (ON DELETE ADD EXTRA ROW);
ALTER TABLE noextra ATTACH PARTITION part1 FOR VALUES IN (1);
SELECT id, k, x, op, sys_start = sys_end AS extra FROM noextra_history ORDER BY id, sys_end, sys_start;

-- partitions of the history
CREATE TABLE hpart (id int PRIMARY KEY, op text GENERATED ALWAYS AS (DATA CHANGE OPERATION))
  WITH SYSTEM VERSIONING (HISTORY TABLE hpart_history, HISTORY PARTITION BY SYSTEM_TIME INTERVAL '1 year');
INSERT INTO hpart VALUES (1), (2);
DELETE FROM hpart WHERE id = 1;
ALTER TABLE hpart SET SYSTEM VERSIONING (ON DELETE ADD EXTRA ROW);
DELETE FROM hpart WHERE id = 2;
SELECT id, op, sys_start = sys_end AS extra FROM hpart_history ORDER BY id, sys_end, sys_start;

--
-- Clean up
--
RESET datestyle;
RESET search_path;
SET client_min_messages = warning;
DROP SCHEMA hu CASCADE;
REVOKE SET ON PARAMETER client_userid FROM regress_hu_app;
DROP ROLE regress_hu_app, regress_hu_tech;
