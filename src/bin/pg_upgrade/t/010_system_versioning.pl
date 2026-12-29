# Copyright (c) 2026, PostgreSQL Global Development Group

# Test pg_upgrade of tables with system versioning.  The history has to be the
# same afterwards, without rewriting anything.
use strict;
use warnings FATAL => 'all';

use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

# Can be changed to test the other modes.
my $mode = $ENV{PG_TEST_PG_UPGRADE_MODE} || '--copy';

my $old = PostgreSQL::Test::Cluster->new('old');
$old->init;
$old->start;
my $new = PostgreSQL::Test::Cluster->new('new');
$new->init;

$old->safe_psql(
	'postgres', q{
-- a period, a foreign key, dropped and added columns
CREATE TABLE cust (gone int, id int PRIMARY KEY, name text, f date, t date,
  twice int GENERATED ALWAYS AS (id * 2) VIRTUAL, PERIOD FOR v (f, t)) WITH SYSTEM VERSIONING;
INSERT INTO cust SELECT i, i, repeat('x', i), '2020-01-01', '2021-01-01' FROM generate_series(1, 100) i;
UPDATE cust SET name = 'y' WHERE id > 50;
ALTER TABLE cust DROP COLUMN gone KEEP HISTORY, ADD added int DEFAULT 7;
UPDATE cust SET name = repeat('long ', 2000) WHERE id = 1;
UPDATE cust SET name = 'z' WHERE id < 10;
CREATE TABLE ord (id int, cust int REFERENCES cust, s timestamptz GENERATED ALWAYS AS ROW START,
  e timestamptz GENERATED ALWAYS AS ROW END, PERIOD FOR SYSTEM_TIME (s, e))
  WITH SYSTEM VERSIONING (HISTORY TABLE "Old orders", TIME CONFLICT ADJUST);
INSERT INTO ord VALUES (1, 1);
DELETE FROM ord;
ALTER TABLE ord SET SYSTEM VERSIONING SUSPEND;
-- a table that got versioning later on
CREATE TABLE late (id int NOT NULL, x text);
INSERT INTO late VALUES (1, 'a'), (1, 'b');
ALTER TABLE late SET SYSTEM VERSIONING;
UPDATE late SET id = 2 WHERE x = 'b';
ALTER TABLE late ADD PRIMARY KEY (id);
-- old versions that don't fit to a key that was added later, and a foreign key
CREATE TABLE misfit (id int PRIMARY KEY, x int) WITH SYSTEM VERSIONING;
INSERT INTO misfit VALUES (1, 1), (2, 1);
UPDATE misfit SET x = id;
ALTER TABLE misfit ADD UNIQUE (x);
CREATE TABLE child (id int PRIMARY KEY, x int REFERENCES misfit) WITH SYSTEM VERSIONING;
INSERT INTO child VALUES (1, 1);
DELETE FROM child;
-- partitions, one of which had a history of its own
CREATE TABLE part (id int PRIMARY KEY, u int) PARTITION BY RANGE (id) WITH SYSTEM VERSIONING;
CREATE TABLE part1 PARTITION OF part FOR VALUES FROM (0) TO (10);
CREATE TABLE part2 (u int, dropped int, id int PRIMARY KEY) WITH SYSTEM VERSIONING;
ALTER TABLE part2 DROP COLUMN dropped DROP HISTORY;
CREATE UNIQUE INDEX part2_u ON part2 (u);
INSERT INTO part2 VALUES (1, 11);
UPDATE part2 SET u = 2;
ALTER TABLE part ATTACH PARTITION part2 FOR VALUES FROM (10) TO (20);
INSERT INTO part SELECT i, i FROM generate_series(1, 9) i;
UPDATE part SET u = u + 100;
DELETE HISTORY FROM part WHERE id = 3 WITH REASON 'test';
-- a partitioned history, retention periods, a trigger, and an automatic deletion
CREATE TABLE part_hist (id int PRIMARY KEY, x text) WITH SYSTEM VERSIONING (
  HISTORY TABLE part_hist_old, HISTORY PARTITION BY SYSTEM_TIME INTERVAL '1 year',
  HISTORY RETENTION MINIMUM '1 year' ALIGN YEAR MAXIMUM '19 years 3 months',
  HISTORY TIME ZONE 'Europe/Berlin');
INSERT INTO part_hist (id, x, sys_start, sys_end) OVERRIDING SYSTEM VALUE
  VALUES (1, 'a', '1990-01-01', '2000-01-01'), (1, 'b', '2000-01-01', '2012-01-01'),
         (2, 'c', '2010-01-01', '2015-01-01');
INSERT INTO part_hist SELECT i, 'd' FROM generate_series(1, 10) i;
UPDATE part_hist SET x = 'e' WHERE id < 5;
SELECT pg_maintain_history('part_hist');
ALTER TABLE part_hist ADD y int, DROP COLUMN x KEEP HISTORY;
UPDATE part_hist SET y = id;
CREATE FUNCTION tell() RETURNS trigger LANGUAGE plpgsql AS 'BEGIN RETURN NULL; END';
CREATE TRIGGER part_hist_tell AFTER DELETE HISTORY ON part_hist EXECUTE FUNCTION tell();
CREATE TABLE short_hist (id int) WITH SYSTEM VERSIONING (HISTORY RETENTION MAXIMUM '6 hours');
-- the user and the kind of each change, and rows about deletions
CREATE TABLE audit (id int PRIMARY KEY, usr text GENERATED ALWAYS AS (SESSION_USER),
  client varchar(20) GENERATED ALWAYS AS (CURRENT CLIENT_USERID),
  op char(1) GENERATED ALWAYS AS (DATA CHANGE OPERATION), x text)
  WITH SYSTEM VERSIONING (ON DELETE ADD EXTRA ROW);
BEGIN;
SET LOCAL client_userid = 'alice';
INSERT INTO audit (id, x) VALUES (1, 'a'), (2, 'a'), (3, 'a');
COMMIT;
UPDATE audit SET x = 'b' WHERE id > 1;
DELETE FROM audit WHERE id > 2;
CREATE TABLE gone (id int) WITH SYSTEM VERSIONING;
DELETE HISTORY FROM gone;
DROP TABLE gone;
CREATE VIEW past AS SELECT * FROM cust FOR SYSTEM_TIME FROM '2020-01-01' TO '2999-01-01';
});

sub state
{
	my ($node) = @_;

	return $node->safe_psql(
		'postgres', q{
SELECT *, ctid, xmin, sys_start, sys_end FROM cust FOR SYSTEM_TIME ALL ORDER BY id, sys_start;
SELECT *, ctid, xmin FROM cust_history ORDER BY ctid;
SELECT *, ctid, xmin, sys_start, sys_end FROM audit FOR SYSTEM_TIME ALL ORDER BY id, sys_start;
SELECT attrelid::regclass, attname, attgenerated FROM pg_attribute
  WHERE attrelid >= 16384 AND attgenerated <> '' ORDER BY attrelid, attnum;
SELECT count(*) FROM past;
SELECT *, ctid, xmin, s, e FROM ord FOR SYSTEM_TIME ALL;
SELECT *, ctid, xmin, sys_start, sys_end FROM late FOR SYSTEM_TIME ALL ORDER BY sys_start, x;
SELECT *, tableoid::regclass, ctid, xmin, sys_start, sys_end FROM part FOR SYSTEM_TIME ALL
  ORDER BY id, sys_start;
SELECT * FROM pg_system_versioning ORDER BY svrelid;
SELECT *, tableoid::regclass, ctid, xmin FROM part_hist_old ORDER BY id, sys_end;
SELECT vgrelid, vgrole, vgstart, vgend, vgrestored FROM pg_versioning_gap;
SELECT nullif(herelid::regclass::text, herelid::text), heschema, hetable, hekind, herole, hetime,
       hecurrent, hehistory, hestart, heend, hereason, herestored FROM pg_history_erasure
  WHERE hetable <> 'gone';
SELECT hetable, hetime FROM pg_history_erasure WHERE hetable = 'gone';
SELECT oid, relname, relversioning, relreplident, relfilenode FROM pg_class
  WHERE oid >= 16384 AND relname !~ '^pg_toast' ORDER BY oid;
SELECT i.indexrelid::regclass, i.indisreplident, d.refclassid::regclass, d.refobjid
  FROM pg_index i JOIN pg_class c ON c.oid = i.indrelid
  LEFT JOIN pg_depend d ON d.objid = i.indexrelid AND d.classid = 'pg_class'::regclass
    AND d.deptype = 'i' AND d.refclassid = 'pg_class'::regclass
  WHERE c.relversioning = 'h' ORDER BY i.indexrelid;
SELECT *, sys_start, sys_end FROM misfit FOR SYSTEM_TIME ALL ORDER BY id, sys_start;
SELECT *, sys_start, sys_end FROM child FOR SYSTEM_TIME ALL ORDER BY id, sys_start;
SELECT svrelid::regclass, c.* FROM pg_system_versioning, pg_check_versioning(svrelid) c;
});
}

my $before = state($old);
$old->stop;

# pg_upgrade writes into the current directory
chdir ${PostgreSQL::Test::Utils::tmp_check};
command_ok(
	[
		'pg_upgrade', '--no-sync',
		'--old-datadir' => $old->data_dir,
		'--new-datadir' => $new->data_dir,
		'--old-bindir' => $old->config_data('--bindir'),
		'--new-bindir' => $new->config_data('--bindir'),
		'--socketdir' => $new->host,
		'--old-port' => $old->port,
		'--new-port' => $new->port,
		$mode,
	],
	'run of pg_upgrade');
$new->start;
is(state($new), $before, 'same contents and catalogs');

$new->safe_psql(
	'postgres', q{
UPDATE cust SET name = 'new';
ALTER TABLE ord SET SYSTEM VERSIONING RESUME;
INSERT INTO ord VALUES (2, 2);
DELETE FROM ord;
UPDATE part SET u = u + 1;
UPDATE part_hist SET y = 0;
SELECT pg_maintain_history('part_hist');
});
is( $new->safe_psql(
		'postgres', q{
SELECT count(*) FROM cust FOR SYSTEM_TIME ALL WHERE name <> 'new' AND id > 10;
SELECT count(*) FROM "Old orders";
SELECT count(*) FROM part_history;
SELECT count(*) FROM part_hist_old}),
	"140\n2\n20\n26",
	'history is continued');

done_testing();
