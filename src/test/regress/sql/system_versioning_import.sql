--
-- Rows with given system times, and existing tables as history tables
--

SET timezone = 'UTC';
SET datestyle = 'ISO, YMD';

--
-- INSERT ... OVERRIDING SYSTEM VALUE
--

CREATE TABLE svi (id int PRIMARY KEY, x text) WITH SYSTEM VERSIONING;
CREATE FUNCTION svi_trigger() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  RAISE NOTICE '% % %', TG_WHEN, TG_OP, NEW;
  RETURN NEW;
END $$;
CREATE TRIGGER svi_before BEFORE INSERT ON svi
  FOR EACH ROW EXECUTE FUNCTION svi_trigger();

-- not by accident
INSERT INTO svi (id, x, sys_start) VALUES (1, 'a', '2020-01-01');
INSERT INTO svi (id, x, sys_start) OVERRIDING USER VALUE VALUES (1, 'a', '2020-01-01');
-- a current row, and an old one, which doesn't fire triggers
INSERT INTO svi (id, x, sys_start) OVERRIDING SYSTEM VALUE VALUES (1, 'b', '2021-01-01');
INSERT INTO svi (id, x, sys_start, sys_end) OVERRIDING SYSTEM VALUE
  VALUES (1, 'a', '2020-01-01', '2021-01-01');
-- both, where the end tells which is which
INSERT INTO svi (id, x, sys_start, sys_end) OVERRIDING SYSTEM VALUE
  VALUES (2, 'a', '2020-01-01', '2021-01-01'),
         (2, 'b', '2021-01-01', 'infinity'),
         (3, 'a', '-infinity', '2021-01-01'),
         (3, 'b', '2022-01-01', NULL);
SELECT *, sys_start FROM svi ORDER BY id;
SELECT * FROM svi_history ORDER BY id;
SELECT id, x FROM svi FOR SYSTEM_TIME AS OF '2020-06-01' ORDER BY id;
-- INSERT ... SELECT, and DEFAULT for the current time
INSERT INTO svi (id, x, sys_start) OVERRIDING SYSTEM VALUE
  SELECT id + 10, x, sys_start FROM svi WHERE id = 1;
INSERT INTO svi (id, x, sys_start) OVERRIDING SYSTEM VALUE VALUES (12, 'x', DEFAULT);
SELECT id, x, sys_start < now() - interval '1 year' AS old FROM svi WHERE id > 10 ORDER BY id;
-- normal life goes on
UPDATE svi SET x = 'c' WHERE id = 1;
SELECT x, sys_start FROM svi_history WHERE id = 1 ORDER BY sys_start;

-- errors
INSERT INTO svi (id, x, sys_end) OVERRIDING SYSTEM VALUE VALUES (4, 'a', '2021-01-01');
INSERT INTO svi (id, x, sys_start, sys_end) OVERRIDING SYSTEM VALUE
  VALUES (4, 'a', '2021-01-01', '2021-01-01');
INSERT INTO svi (id, x, sys_start, sys_end) OVERRIDING SYSTEM VALUE
  VALUES (4, 'a', NULL, '2021-01-01');
INSERT INTO svi (id, x, sys_start) OVERRIDING SYSTEM VALUE VALUES (4, 'a', NULL);
INSERT INTO svi (id, x, sys_start) OVERRIDING SYSTEM VALUE VALUES (4, 'a', 'infinity');
INSERT INTO svi (id, x, sys_start, sys_end) OVERRIDING SYSTEM VALUE
  VALUES (4, 'a', '2021-01-01', '2999-01-01');
INSERT INTO svi (id, x, sys_start, sys_end) OVERRIDING SYSTEM VALUE
  VALUES (4, 'a', '2020-01-01', '2021-01-01') RETURNING id;
INSERT INTO svi (id, x, sys_start, sys_end) OVERRIDING SYSTEM VALUE
  VALUES (4, 'a', '2020-01-01', '2021-01-01') ON CONFLICT DO NOTHING;
MERGE INTO svi USING (VALUES (4)) v(id) ON svi.id = v.id
  WHEN NOT MATCHED THEN INSERT (id, x, sys_start) OVERRIDING SYSTEM VALUE
    VALUES (4, 'a', '2021-01-01');
-- overlaps with an old version, with the current one, and with a new one
INSERT INTO svi (id, x, sys_start, sys_end) OVERRIDING SYSTEM VALUE
  VALUES (2, 'x', '2020-02-01', '2020-03-01');
INSERT INTO svi (id, x, sys_start, sys_end) OVERRIDING SYSTEM VALUE
  VALUES (2, 'x', '2021-02-01', '2021-03-01');
INSERT INTO svi (id, x, sys_start) OVERRIDING SYSTEM VALUE VALUES (3, 'x', '2023-01-01');
INSERT INTO svi (id, x, sys_start, sys_end) OVERRIDING SYSTEM VALUE
  VALUES (5, 'x', '2020-01-01', '2021-01-01'), (5, 'x', '2020-02-01', '2020-03-01');
INSERT INTO svi (id, x, sys_start, sys_end) OVERRIDING SYSTEM VALUE
  VALUES (5, 'x', '2020-01-01', '2021-01-01'), (5, 'x', '2020-02-01', NULL);
SELECT count(*) FROM svi_history WHERE id > 3;

-- with an application-time period
CREATE TABLE svi_bi (
  id int4range, x text, f date, t date,
  PERIOD FOR valid (f, t),
  PRIMARY KEY (id, valid WITHOUT OVERLAPS)
) WITH SYSTEM VERSIONING;
INSERT INTO svi_bi (id, x, f, t, sys_start, sys_end) OVERRIDING SYSTEM VALUE VALUES
  ('[1,2)', 'a', '2020-01-01', '2021-01-01', '2020-01-01', '2020-02-01'),
  ('[1,2)', 'b', '2021-01-01', '2022-01-01', '2020-01-01', '2020-02-01'),
  ('[1,2)', 'c', '2020-01-01', '2022-01-01', '2020-02-01', NULL);
SELECT * FROM svi_bi FOR SYSTEM_TIME AS OF '2020-01-15' ORDER BY f;
\d svi_bi_history
INSERT INTO svi_bi (id, x, f, t, sys_start, sys_end) OVERRIDING SYSTEM VALUE VALUES
  ('[1,2)', 'x', '2020-06-01', '2020-07-01', '2019-01-01', '2020-01-02');
INSERT INTO svi_bi (id, x, f, t, sys_start, sys_end) OVERRIDING SYSTEM VALUE VALUES
  ('[1,2)', 'x', '2021-01-01', '2020-01-01', '2019-01-01', '2019-01-02');
SELECT * FROM pg_check_versioning('svi_bi');

-- partitions
CREATE TABLE svi_part (id int PRIMARY KEY, x text) PARTITION BY RANGE (id) WITH SYSTEM VERSIONING;
CREATE TABLE svi_part1 PARTITION OF svi_part FOR VALUES FROM (0) TO (10);
INSERT INTO svi_part (id, x, sys_start, sys_end) OVERRIDING SYSTEM VALUE
  VALUES (1, 'a', '2020-01-01', '2021-01-01'), (1, 'b', '2021-01-01', NULL);
INSERT INTO svi_part1 (id, x, sys_start, sys_end) OVERRIDING SYSTEM VALUE
  VALUES (2, 'a', '2020-01-01', '2021-01-01'), (2, 'b', '2021-01-01', NULL);
INSERT INTO svi_part1 (id, x, sys_start, sys_end) OVERRIDING SYSTEM VALUE
  VALUES (11, 'a', '2020-01-01', '2021-01-01');
SELECT tableoid::regclass, * FROM svi_part FOR SYSTEM_TIME ALL ORDER BY id, sys_start;
SELECT * FROM pg_check_versioning('svi_part');
SELECT * FROM pg_check_versioning('svi_part1');

-- a view doesn't pass system times on
CREATE VIEW svi_view AS SELECT id, x, sys_start FROM svi;
INSERT INTO svi_view (id, x, sys_start) OVERRIDING SYSTEM VALUE VALUES (20, 'a', '2020-01-01');
DROP VIEW svi_view;

--
-- COPY
--

COPY svi (id, x, sys_start) FROM stdin;
30	a	2021-01-01 00:00
31	a	2021-01-01 00:00
\.
COPY svi (id, x, sys_start, sys_end) FROM stdin;
30	z	2020-01-01 00:00	2021-01-01 00:00
32	z	2020-01-01 00:00	infinity
\.
COPY svi (id, x, sys_start, sys_end) FROM stdin;
30	z	2020-02-01 00:00	2020-03-01 00:00
\.
COPY svi_history (id, x, sys_start, sys_end) FROM stdin;
31	z	2020-01-01 00:00	2020-02-01 00:00
\.
COPY svi_history (id, x, sys_start, sys_end) FROM stdin;
31	z	2020-02-01 00:00	2021-02-01 00:00
\.
COPY (SELECT id, x, sys_start FROM svi WHERE id >= 30) TO stdout;
COPY (SELECT * FROM svi_history WHERE id > 30) TO stdout;

--
-- Privileges
--

CREATE ROLE regress_svi_user;
CREATE ROLE regress_svi_owner;
GRANT SELECT, INSERT ON svi TO regress_svi_user;
SET ROLE regress_svi_user;
INSERT INTO svi (id, x, sys_start) OVERRIDING SYSTEM VALUE VALUES (40, 'a', '2020-01-01');
COPY svi (id, x, sys_start) FROM stdin;
40	a	2020-01-01
\.
COPY svi_history (id, x, sys_start, sys_end) FROM stdin;
40	a	2020-01-01	2020-01-02
\.
SELECT * FROM pg_check_versioning('svi');
RESET ROLE;
GRANT SYSTEM VERSIONING, MAINTAIN ON svi TO regress_svi_user;
SET ROLE regress_svi_user;
INSERT INTO svi (id, x, sys_start, sys_end) OVERRIDING SYSTEM VALUE
  VALUES (40, 'a', '2020-01-01', '2020-01-02');
COPY svi_history (id, x, sys_start, sys_end) FROM stdin;
40	a	2020-01-02	2020-01-03
\.
SELECT * FROM pg_check_versioning('svi');
RESET ROLE;
REVOKE INSERT ON svi FROM regress_svi_user;
SET ROLE regress_svi_user;
COPY svi_history (id, x, sys_start, sys_end) FROM stdin;
40	a	2020-01-03	2020-01-04
\.
RESET ROLE;
SELECT * FROM svi_history WHERE id = 40 ORDER BY sys_start;

--
-- Existing history tables
--

CREATE TABLE svi_old (id int PRIMARY KEY, x text);
INSERT INTO svi_old VALUES (1, 'now');
CREATE TABLE svi_old_history (sys_end timestamptz NOT NULL, x text, gone int, id int,
                              sys_start timestamptz NOT NULL);
INSERT INTO svi_old_history VALUES
  ('2020-02-01', 'first', 1, 1, '2020-01-01'),
  ('2020-03-01', 'second', 2, 1, '2020-02-01'),
  ('2020-02-15', 'conflict', 3, 1, '2020-01-15'),
  ('2020-02-01', 'backward', 4, 2, '2020-03-01'),
  ('2999-01-01', 'future', 5, 3, '2020-03-01');
ALTER TABLE svi_old SET SYSTEM VERSIONING (HISTORY TABLE svi_old_history);
DELETE FROM svi_old_history WHERE x = 'backward';
ALTER TABLE svi_old SET SYSTEM VERSIONING (HISTORY TABLE svi_old_history);
DELETE FROM svi_old_history WHERE x = 'future';
ALTER TABLE svi_old SET SYSTEM VERSIONING (HISTORY TABLE svi_old_history);
-- without checking the keys; the problems remain visible
ALTER TABLE svi_old SET SYSTEM VERSIONING (HISTORY TABLE svi_old_history, HISTORY NOT VALID);
SELECT * FROM pg_check_versioning('svi_old');
\d svi_old_history
ALTER TABLE svi_old DROP SYSTEM VERSIONING KEEP HISTORY;
DELETE FROM svi_old_history WHERE x = 'conflict';
DROP INDEX svi_old_history_id_sys_end_idx;
ALTER TABLE svi_old SET SYSTEM VERSIONING (HISTORY TABLE svi_old_history, HISTORY FROM '2020-01-15');
\d svi_old_history
SELECT * FROM svi_old FOR SYSTEM_TIME AS OF '2020-02-15';
SELECT t, pg_history_complete('svi_old', t)
  FROM unnest(ARRAY['2020-01-10', '2020-01-20']::timestamptz[]) t;
UPDATE svi_old SET x = 'later';
SELECT id, x FROM svi_old_history ORDER BY sys_start;
-- the start can be corrected
ALTER TABLE svi_old SET SYSTEM VERSIONING (HISTORY FROM '-infinity');
SELECT pg_history_complete('svi_old', '2020-01-10');
ALTER TABLE svi_old SET SYSTEM VERSIONING (HISTORY FROM '2999-01-01');
ALTER TABLE svi_old SET SYSTEM VERSIONING (HISTORY NOT VALID);
ALTER TABLE svi_old DROP SYSTEM VERSIONING KEEP HISTORY;

-- what is there is used again
\d svi_old_history
ALTER TABLE svi_old SET SYSTEM VERSIONING (HISTORY TABLE svi_old_history);
\d svi_old_history
ALTER TABLE svi_old DROP SYSTEM VERSIONING KEEP HISTORY;

-- tables that don't fit
ALTER TABLE svi_old SET SYSTEM VERSIONING (HISTORY TABLE svi_old);
ALTER TABLE svi_old SET SYSTEM VERSIONING (HISTORY TABLE svi);
ALTER TABLE svi_old SET SYSTEM VERSIONING (HISTORY TABLE svi_part1);
ALTER TABLE svi_old SET SYSTEM VERSIONING (HISTORY TABLE svi_old_history, HISTORY TABLESPACE pg_default);
ALTER TABLE svi_old SET SYSTEM VERSIONING (HISTORY TABLE svi_no_history, HISTORY NOT VALID);
ALTER TABLE svi_old ADD y int DEFAULT random(1, 2),
  SET SYSTEM VERSIONING (HISTORY TABLE svi_old_history);
CREATE TABLE svi_new (id int, x text) WITH SYSTEM VERSIONING (HISTORY TABLE svi_old_history);
BEGIN;
ALTER TABLE svi_old_history OWNER TO regress_svi_owner;
ALTER TABLE svi_old SET SYSTEM VERSIONING (HISTORY TABLE svi_old_history);
ROLLBACK;
BEGIN;
ALTER TABLE svi_old_history SET UNLOGGED;
ALTER TABLE svi_old SET SYSTEM VERSIONING (HISTORY TABLE svi_old_history);
ROLLBACK;
BEGIN;
CREATE TRIGGER t BEFORE INSERT ON svi_old_history FOR EACH ROW EXECUTE FUNCTION svi_trigger();
ALTER TABLE svi_old SET SYSTEM VERSIONING (HISTORY TABLE svi_old_history);
ROLLBACK;
BEGIN;
ALTER TABLE svi_old_history ADD CHECK (id > 0);
ALTER TABLE svi_old SET SYSTEM VERSIONING (HISTORY TABLE svi_old_history);
ROLLBACK;
BEGIN;
ALTER TABLE svi_old_history ALTER x SET NOT NULL;
ALTER TABLE svi_old SET SYSTEM VERSIONING (HISTORY TABLE svi_old_history);
ROLLBACK;
BEGIN;
ALTER TABLE svi_old_history ALTER sys_start DROP NOT NULL;
ALTER TABLE svi_old SET SYSTEM VERSIONING (HISTORY TABLE svi_old_history);
ROLLBACK;
BEGIN;
ALTER TABLE svi_old_history ALTER x TYPE varchar(10);
ALTER TABLE svi_old SET SYSTEM VERSIONING (HISTORY TABLE svi_old_history);
ROLLBACK;
BEGIN;
ALTER TABLE svi_old_history DROP x;
ALTER TABLE svi_old SET SYSTEM VERSIONING (HISTORY TABLE svi_old_history);
ROLLBACK;
BEGIN;
CREATE UNIQUE INDEX svi_old_x ON svi_old_history (x, id);
ALTER TABLE svi_old SET SYSTEM VERSIONING (HISTORY TABLE svi_old_history);
ROLLBACK;

-- a period, a virtual column, and foreign keys
CREATE TABLE svi_ref (id int PRIMARY KEY) WITH SYSTEM VERSIONING;
CREATE TABLE svi_more (
  id int UNIQUE, r int REFERENCES svi_ref, twice int GENERATED ALWAYS AS (id * 2) VIRTUAL,
  f date, t date, PERIOD FOR p (f, t)
) WITH SYSTEM VERSIONING;
INSERT INTO svi_ref VALUES (1);
INSERT INTO svi_more VALUES (1, 1, DEFAULT, '2020-01-01', '2021-01-01');
UPDATE svi_more SET t = '2022-01-01';
ALTER TABLE svi_more DROP SYSTEM VERSIONING KEEP HISTORY;
UPDATE svi_more_history SET p = '[2020-01-01,2020-01-02)';
ALTER TABLE svi_more SET SYSTEM VERSIONING (HISTORY TABLE svi_more_history);
UPDATE svi_more_history SET p = daterange(f, t);
ALTER TABLE svi_more SET SYSTEM VERSIONING (HISTORY TABLE svi_more_history);
\d svi_more_history
SELECT * FROM svi_more FOR SYSTEM_TIME ALL ORDER BY sys_start;
ALTER TABLE svi_more DROP SYSTEM VERSIONING KEEP HISTORY;
ALTER TABLE svi_more_history DROP twice, ADD twice int GENERATED ALWAYS AS (id * 3) VIRTUAL;
ALTER TABLE svi_more SET SYSTEM VERSIONING (HISTORY TABLE svi_more_history);
DROP TABLE svi_more_history;
ALTER TABLE svi_more SET SYSTEM VERSIONING;
UPDATE svi_more SET r = NULL;

-- partitioned tables, with a unique index that only one partition has
CREATE UNIQUE INDEX svi_part1_x ON svi_part1 (x, id);
ALTER TABLE svi_part DROP SYSTEM VERSIONING KEEP HISTORY;
ALTER TABLE svi_part1 SET SYSTEM VERSIONING (HISTORY TABLE svi_part_history);
ALTER TABLE svi_part SET SYSTEM VERSIONING (HISTORY TABLE svi_part_history);
\d svi_part_history

--
-- Which keys does the history satisfy, and how are old versions identified?
--

CREATE VIEW svi_state AS
  SELECT svrelid::regclass AS "table", svvalid AS valid, h.relreplident AS identity,
         (SELECT pg_get_indexdef(indexrelid) FROM pg_index
          WHERE indrelid = h.oid AND indisreplident) AS index
  FROM pg_system_versioning JOIN pg_class h ON h.oid = svhistrelid;
CREATE TABLE svi_key (a int NOT NULL, b int NOT NULL, x text) WITH SYSTEM VERSIONING;
SELECT * FROM svi_state WHERE "table" = 'svi_key'::regclass;
ALTER TABLE svi_key ADD PRIMARY KEY (a);
SELECT * FROM svi_state WHERE "table" = 'svi_key'::regclass;
INSERT INTO svi_key VALUES (1, 1), (2, 1);
UPDATE svi_key SET x = 'x';
-- with the new key, the old versions contradict each other
UPDATE svi_key SET b = a;
ALTER TABLE svi_key DROP CONSTRAINT svi_key_pkey;
SELECT * FROM svi_state WHERE "table" = 'svi_key'::regclass;
BEGIN;
ALTER TABLE svi_key ADD PRIMARY KEY (b);
SELECT * FROM svi_state WHERE "table" = 'svi_key'::regclass;
SELECT problem FROM pg_check_versioning('svi_key');
UPDATE svi_key SET x = 'y';
ROLLBACK;
BEGIN;
CREATE UNIQUE INDEX ON svi_key (b);
SELECT * FROM svi_state WHERE "table" = 'svi_key'::regclass;
ROLLBACK;
-- with the old one, they don't
CREATE UNIQUE INDEX svi_key_a ON svi_key (a);
SELECT * FROM svi_state WHERE "table" = 'svi_key'::regclass;
ALTER TABLE svi_key ADD PRIMARY KEY USING INDEX svi_key_a;
SELECT * FROM svi_state WHERE "table" = 'svi_key'::regclass;
-- rewriting the tables
ALTER TABLE svi_key ALTER a TYPE bigint;
SELECT * FROM svi_state WHERE "table" = 'svi_key'::regclass;
ALTER TABLE svi_key ADD UNIQUE (x), ALTER x TYPE varchar USING a::varchar;
SELECT * FROM svi_state WHERE "table" = 'svi_key'::regclass;
UPDATE svi_key SET x = 'z' || a;
ALTER TABLE svi_key DROP CONSTRAINT svi_key_x_key;
ALTER TABLE svi_key ALTER a TYPE int, ADD UNIQUE (b);
SELECT * FROM svi_state WHERE "table" = 'svi_key'::regclass;
UPDATE svi_key SET x = 'zz' || a;
-- the same goes for partitions
CREATE TABLE svi_attach (id int PRIMARY KEY, x text) WITH SYSTEM VERSIONING;
INSERT INTO svi_attach (id, x, sys_start, sys_end) OVERRIDING SYSTEM VALUE
  VALUES (11, 'a', '2020-01-01', '2020-02-01');
ALTER TABLE svi_part ATTACH PARTITION svi_attach FOR VALUES FROM (10) TO (20);
SELECT * FROM svi_state WHERE "table" = 'svi_part'::regclass;
ALTER TABLE svi_part DETACH PARTITION svi_attach;
SELECT * FROM svi_state WHERE "table" = 'svi_attach'::regclass;
INSERT INTO svi_attach (id, x, sys_start, sys_end) OVERRIDING SYSTEM VALUE
  VALUES (1, 'conflict', '2020-01-01', '2020-02-01');
ALTER TABLE svi_part ATTACH PARTITION svi_attach FOR VALUES FROM (10) TO (20);
SELECT * FROM svi_state WHERE "table" = 'svi_part'::regclass;
DROP VIEW svi_state;

--
-- What pg_dump uses to restore the state
--

CREATE TABLE svi_dump (id int PRIMARY KEY, sys_start timestamptz GENERATED ALWAYS AS ROW START,
                       sys_end timestamptz GENERATED ALWAYS AS ROW END,
                       PERIOD FOR SYSTEM_TIME (sys_start, sys_end));
CREATE TABLE svi_plain (id int);
ALTER TABLE svi_dump OWNER TO regress_svi_owner;
GRANT CREATE ON SCHEMA public TO regress_svi_owner;
SET ROLE regress_svi_user;
SELECT pg_restore_versioning_gap('svi_dump', 'somebody', '2020-01-01', '2020-02-01', NULL);
SET ROLE regress_svi_owner;
INSERT INTO svi_dump (id, sys_start) OVERRIDING SYSTEM VALUE VALUES (1, '2020-01-01');
SELECT pg_restore_versioning_gap('svi_dump', 'somebody', '2020-01-01', '2020-02-01', NULL);
SELECT pg_restore_versioning_gap('svi_dump', 'somebody', '2020-05-01', '2020-04-01', NULL);
SELECT pg_restore_versioning_gap('svi_dump', 'somebody', '2021-01-01', 'infinity', NULL);
SELECT pg_restore_versioning_gap('svi_dump', 'somebody', '2022-01-01', 'infinity', NULL);
SELECT pg_restore_history_erasure('svi_dump', 'public', 'svi_dump', 'd', 'somebody', '2020-05-01',
                                  0, 3, '2020-04-01', '2020-04-10', 'why not', NULL);
-- the owner can't pretend to be somebody else, or talk about another table
SELECT pg_restore_history_erasure('svi_dump', 'pg_catalog', 'pg_class', 'e', 'somebody', '2020-06-01',
                                  0, 0, NULL, NULL, 'forged', 'somebody');
SELECT pg_restore_history_erasure('svi_dump', 'public', 'svi_dump', 'x', 'somebody', '2020-05-01',
                                  0, 3, '2020-04-01', '2020-04-10', 'why not', NULL);
SELECT pg_restore_history_erasure('svi_dump', 'public', NULL, 'd', 'somebody', '2020-05-01',
                                  0, 3, '2020-04-01', '2020-04-10', 'why not', NULL);
SELECT pg_restore_history_erasure(NULL, 'public', 'svi_gone', 'd', 'somebody', '2020-05-01',
                                  0, 3, '2020-04-01', '2020-04-10', 'why not', NULL);
ALTER TABLE svi_dump SET SYSTEM VERSIONING (HISTORY FROM '2020-01-01');
SELECT pg_restore_versioning_gap('svi_dump', 'somebody', '2020-01-01', '2020-02-01', NULL);
ALTER TABLE svi_dump SET SYSTEM VERSIONING (HISTORY FROM '2019-01-01');
INSERT INTO svi_dump (id, sys_start) OVERRIDING SYSTEM VALUE VALUES (2, '2020-01-01');
RESET ROLE;
SELECT pg_restore_versioning_gap('svi_dump', NULL, '2020-01-01', '2020-02-01', NULL);
SELECT pg_restore_versioning_gap('svi_plain', 'somebody', '2020-01-01', '2020-02-01', NULL);
SELECT pg_restore_history_erasure(NULL, 'public', 'svi_gone', 'd', 'somebody', '2020-05-01',
                                  0, 3, '2020-04-01', '2020-04-10', 'why not', NULL);
SELECT pg_restore_history_erasure(NULL, 'public', 'svi_gone', 'd', 'somebody', '2020-06-01',
                                  0, 3, '2020-04-01', '2020-04-10', 'why not', 'someone');
SELECT svsuspended, svsince FROM pg_system_versioning WHERE svrelid = 'svi_dump'::regclass;
SELECT vgrole, vgstart, vgend, vgrestored FROM pg_versioning_gap
  WHERE vgrelid = 'svi_dump'::regclass ORDER BY vgstart;
SELECT heschema, hetable, hekind, herole, hetime, hecurrent, hehistory, hestart, heend, hereason,
       herestored
  FROM pg_history_erasure
  WHERE herelid = 'svi_dump'::regclass OR hetable = 'svi_gone' ORDER BY hetable COLLATE "C", hetime;
DROP TABLE svi_dump;
SELECT count(*) FROM pg_versioning_gap WHERE vgrole = 'somebody';

REVOKE CREATE ON SCHEMA public FROM regress_svi_owner;
-- keep some tables, so that pg_dump and pg_upgrade are tested with them
DROP TABLE svi, svi_old, svi_old_history, svi_key, svi_plain;
DROP FUNCTION svi_trigger();
DROP ROLE regress_svi_user, regress_svi_owner;
