--
-- SYSTEM_VERSIONING_PUBLICATION
-- publications of tables with system versioning, see also
-- src/test/subscription/t/040_system_versioning_history.pl
--

SET client_min_messages = warning;	-- wal_level can be too low
CREATE ROLE regress_svpub_user SUPERUSER;
SET SESSION AUTHORIZATION regress_svpub_user;
CREATE SCHEMA svpub;
CREATE SCHEMA svpub_other;
SET search_path = svpub;
CREATE TABLE cust (id int PRIMARY KEY, name text, secret text) WITH SYSTEM VERSIONING;
CREATE TABLE nokey (id int, name text) WITH SYSTEM VERSIONING;
CREATE TABLE price (id int4range, f date, t date, amount int, PERIOD FOR valid (f, t),
  PRIMARY KEY (id, valid WITHOUT OVERLAPS)) WITH SYSTEM VERSIONING;
CREATE TABLE svpub_other.away (id int PRIMARY KEY)
  WITH SYSTEM VERSIONING (HISTORY TABLE svpub.away_history);
CREATE TABLE part (id int PRIMARY KEY, x int) PARTITION BY RANGE (id) WITH SYSTEM VERSIONING;
CREATE TABLE part1 PARTITION OF part FOR VALUES FROM (0) TO (10);
CREATE TABLE plain (id int PRIMARY KEY);

CREATE VIEW published AS
  SELECT pubname, tablename, attnames, rowfilter FROM pg_publication_tables
    WHERE pubname LIKE 'svpub%' AND schemaname LIKE 'svpub%'
    ORDER BY pubname COLLATE "C", tablename COLLATE "C";

-- the history comes with the table
CREATE PUBLICATION svpub_table FOR TABLE cust, nokey, price, plain;
SELECT * FROM published;
ALTER PUBLICATION svpub_table SET (publish_history = false);
\dRp+ svpub_table
SELECT * FROM published;
ALTER PUBLICATION svpub_table SET (publish_history);
-- that makes sense only if everything is published
ALTER PUBLICATION svpub_table SET (publish = 'insert, update');
SELECT * FROM published;
ALTER PUBLICATION svpub_table SET (publish = 'insert, update, delete');
SELECT relid::regclass, attrs, qual
  FROM pg_get_publication_tables(ARRAY['svpub_table'], 'cust_history'::regclass);
\d cust_history
DROP PUBLICATION svpub_table;

-- column lists and row filters
CREATE PUBLICATION svpub_part_of FOR TABLE cust (id, name) WHERE (id > 5 AND name <> 'x'),
  price (id, f, t);
SELECT * FROM published;
-- the filter uses a column that isn't part of the replica identity
INSERT INTO cust VALUES (1, 'a', 'b');
UPDATE cust SET name = 'b';
DELETE HISTORY FROM cust;
ALTER PUBLICATION svpub_part_of SET TABLE cust (id, name) WHERE (id > 5), price (id, f, t);
UPDATE cust SET name = 'b';
DELETE HISTORY FROM cust;
-- the hidden column of the period isn't needed, but its two others are
INSERT INTO price VALUES ('[1,2)', '2020-01-01', '2021-01-01', 1);
UPDATE price SET amount = 2;
DELETE HISTORY FROM price;
ALTER PUBLICATION svpub_part_of SET TABLE price (id, f);
UPDATE price SET amount = 3;
-- full replica identity
ALTER PUBLICATION svpub_part_of SET TABLE price, nokey;
ALTER TABLE price REPLICA IDENTITY FULL;
UPDATE price SET amount = 4;
INSERT INTO nokey VALUES (1, 'a');
UPDATE nokey SET name = 'b';
ALTER TABLE nokey REPLICA IDENTITY FULL;
UPDATE nokey SET name = 'b';
DELETE HISTORY FROM nokey;
DROP PUBLICATION svpub_part_of;

-- not possible
CREATE PUBLICATION svpub_fail FOR TABLE cust_history;
CREATE PUBLICATION svpub_fail FOR ALL TABLES EXCEPT (TABLE cust_history);
CREATE PUBLICATION svpub_fail FOR TABLE cust (id, sys_start);
CREATE PUBLICATION svpub_fail FOR TABLE cust (id, sys_end);
CREATE PUBLICATION svpub_fail WITH (publish_history = maybe);
CREATE PUBLICATION svpub_fail WITH (publish_history, publish_history);
-- a table in a publication can't become a history table
CREATE TABLE published_history (id int, x int, sys_start timestamptz, sys_end timestamptz);
CREATE TABLE published_too (id int PRIMARY KEY, x int);
CREATE PUBLICATION svpub_h FOR TABLE published_history;
ALTER TABLE published_too SET SYSTEM VERSIONING (HISTORY TABLE published_history);
DROP PUBLICATION svpub_h;
DROP TABLE published_history, published_too;

-- schemas: that of the table counts
CREATE PUBLICATION svpub_schema FOR TABLES IN SCHEMA svpub;
SELECT * FROM published;
DROP PUBLICATION svpub_schema;
CREATE PUBLICATION svpub_schema FOR TABLES IN SCHEMA svpub_other;
SELECT * FROM published;
DROP PUBLICATION svpub_schema;

-- the history has the replica identity FULL if the table has it, so that a row
-- filter can use any column
CREATE VIEW identity AS
  SELECT relname, relreplident,
         (SELECT array_agg(indexrelid::regclass) FROM pg_index WHERE indrelid = c.oid AND indisreplident) AS index
    FROM pg_class c WHERE relname IN ('full_history', 'full_part_history', 'full_part3_history') ORDER BY relname COLLATE "C";
CREATE TABLE "full" (id int PRIMARY KEY, tag text, secret text)
  WITH SYSTEM VERSIONING (HISTORY RETENTION MAXIMUM '1 microsecond');
CREATE TABLE full_part (id int PRIMARY KEY, tag text) PARTITION BY LIST (id) WITH SYSTEM VERSIONING;
CREATE TABLE full_part1 PARTITION OF full_part FOR VALUES IN (1);
CREATE TABLE full_part2 PARTITION OF full_part FOR VALUES IN (2);
SELECT * FROM identity;
ALTER TABLE "full" REPLICA IDENTITY FULL;
ALTER TABLE full_part1 REPLICA IDENTITY FULL;
SELECT * FROM identity;
CREATE PUBLICATION svpub_full FOR TABLE "full" WHERE (tag = 'x');
INSERT INTO "full" VALUES (1, 'x', 'a'), (2, 'y', 'a');
UPDATE "full" SET secret = 'b';
UPDATE "full" SET secret = 'c';
REDACT HISTORY "full" (secret) WHERE id = 1;
DELETE HISTORY FROM "full" WHERE id = 1;
ERASE FROM "full" WHERE id = 1;
SELECT pg_sleep(0.01);
SELECT pg_maintain_history('full');
SELECT count(*) FROM full_history;
-- and back
ALTER TABLE "full" REPLICA IDENTITY DEFAULT;
ALTER TABLE full_part1 REPLICA IDENTITY DEFAULT;
SELECT * FROM identity;
UPDATE "full" SET secret = 'd';
DELETE HISTORY FROM "full";
-- a new key doesn't change that, nor does a new partition
ALTER TABLE "full" REPLICA IDENTITY FULL;
ALTER TABLE "full" DROP CONSTRAINT full_pkey;
ALTER TABLE "full" ADD PRIMARY KEY (id);
CREATE TABLE full_part3 (id int PRIMARY KEY, tag text) WITH SYSTEM VERSIONING;
ALTER TABLE full_part3 REPLICA IDENTITY FULL;
ALTER TABLE full_part ATTACH PARTITION full_part3 FOR VALUES IN (3);
SELECT * FROM identity;
-- unless it goes away again
ALTER TABLE full_part DETACH PARTITION full_part3;
SELECT * FROM identity;
DROP PUBLICATION svpub_full;
DROP VIEW identity;
DROP TABLE "full", full_part, full_part3;

-- all tables
CREATE PUBLICATION svpub_all FOR ALL TABLES EXCEPT (TABLE cust);
SELECT * FROM published;
UPDATE cust SET name = 'c';
DELETE HISTORY FROM cust;
INSERT INTO part SELECT 1, 1;
UPDATE part SET x = 2;
DELETE HISTORY FROM part;
DROP PUBLICATION svpub_all;

-- partitions
CREATE PUBLICATION svpub_root FOR TABLE part WITH (publish_via_partition_root);
SELECT * FROM published;
ALTER PUBLICATION svpub_root SET (publish_via_partition_root = false);
SELECT * FROM published;
-- no history if we can't tell which part of it to publish
ALTER PUBLICATION svpub_root ADD TABLE part1 (id);
SELECT * FROM published;
DELETE HISTORY FROM part;
ALTER PUBLICATION svpub_root SET TABLE part1;
SELECT * FROM published;
DELETE HISTORY FROM part;
DROP PUBLICATION svpub_root;

-- versioning that begins later
CREATE PUBLICATION svpub_later FOR TABLE plain;
SELECT * FROM published;
ALTER TABLE plain SET SYSTEM VERSIONING;
SELECT * FROM published;
INSERT INTO plain VALUES (1);
DELETE FROM plain;
DELETE HISTORY FROM plain;
ALTER PUBLICATION svpub_later SET (publish_history = false);
DELETE HISTORY FROM plain;
ERASE FROM plain WHERE id = 1;
ALTER TABLE plain DROP SYSTEM VERSIONING KEEP HISTORY;
SELECT * FROM published;
DROP PUBLICATION svpub_later;

DROP SCHEMA svpub, svpub_other CASCADE;
RESET search_path;
RESET SESSION AUTHORIZATION;
DROP ROLE regress_svpub_user;
RESET client_min_messages;
