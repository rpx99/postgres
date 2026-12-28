# Copyright (c) 2026, PostgreSQL Global Development Group

# Test dumping and restoring tables with system versioning.  Queries as of any
# time have to return the same afterwards.
use strict;
use warnings FATAL => 'all';
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('main');
$node->init;
$node->append_conf('postgresql.conf', "timezone = 'UTC'");
$node->start;

$node->safe_psql(
	'postgres', q{
-- The history is known from 2020 on.  Its table gets a lower OID.
CREATE TABLE cust_history (id int, name text, vip bool, f date, t date,
  v daterange INVISIBLE, sys_start timestamptz NOT NULL, sys_end timestamptz NOT NULL);
CREATE TABLE cust (id int PRIMARY KEY, name text, f date, t date, PERIOD FOR v (f, t));
INSERT INTO cust_history (id, name, vip, f, t, v, sys_start, sys_end)
  SELECT i, 'name ' || v, true, '2020-01-01', '2021-01-01', '[2020-01-01,2021-01-01)',
         make_timestamptz(2020 + v, 1, 1, 0, 0, 0), make_timestamptz(2021 + v, 1, 1, 0, 0, 0)
  FROM generate_series(1, 10) i, generate_series(0, 3) v;
ALTER TABLE cust SET SYSTEM VERSIONING (HISTORY TABLE cust_history, HISTORY FROM '2020-01-01');
INSERT INTO cust (id, name, f, t, sys_start) OVERRIDING SYSTEM VALUE
  SELECT i, 'name 4', '2020-01-01', '2021-01-01', '2024-01-01' FROM generate_series(1, 10) i;
UPDATE cust SET name = 'name 5' WHERE id = 1;

-- named columns and history table, a dropped column, a gap that is still open
CREATE TABLE ord (id int PRIMARY KEY, cust int REFERENCES cust, gone int,
  s timestamptz GENERATED ALWAYS AS ROW START, e timestamptz GENERATED ALWAYS AS ROW END,
  PERIOD FOR SYSTEM_TIME (s, e))
  WITH SYSTEM VERSIONING (HISTORY TABLE "Old orders", TIME CONFLICT ADJUST);
INSERT INTO ord VALUES (1, 1, 1), (2, 2, 2);
UPDATE ord SET cust = 3;
ALTER TABLE ord DROP COLUMN gone KEEP HISTORY;
CREATE INDEX "Old orders of cust" ON "Old orders" (cust) WHERE id > 1;
ALTER TABLE ord SET SYSTEM VERSIONING SUSPEND;
UPDATE ord SET cust = 4;

-- partitions, a gap that has ended, and records of deletions
CREATE TABLE part (id int PRIMARY KEY, u int, note text WITHOUT SYSTEM VERSIONING)
  PARTITION BY RANGE (id) WITH SYSTEM VERSIONING;
CREATE TABLE part1 PARTITION OF part FOR VALUES FROM (0) TO (10);
CREATE TABLE part2 PARTITION OF part FOR VALUES FROM (10) TO (20);
CREATE UNIQUE INDEX part2_u ON part2 (u);
INSERT INTO part SELECT i, i, 'x' FROM generate_series(1, 15) i;
UPDATE part SET u = u + 100;
DELETE FROM part WHERE id > 12;
ALTER TABLE part SET SYSTEM VERSIONING SUSPEND;
DELETE FROM part WHERE id = 1;
ALTER TABLE part SET SYSTEM VERSIONING RESUME;
DELETE HISTORY FROM part WHERE id = 13 WITH REASON 'it''s the law';

-- old versions that don't satisfy the current key
CREATE TABLE late (id int NOT NULL, x text) WITH SYSTEM VERSIONING;
INSERT INTO late VALUES (1, 'a'), (1, 'b');
UPDATE late SET id = 2 WHERE x = 'b';
ALTER TABLE late ADD PRIMARY KEY (id);

-- the same with a second key, and a foreign key to that table
CREATE TABLE misfit (id int PRIMARY KEY, x int) WITH SYSTEM VERSIONING;
INSERT INTO misfit VALUES (1, 1), (2, 1);
UPDATE misfit SET x = id;
ALTER TABLE misfit ADD UNIQUE (x);
CREATE TABLE child (id int PRIMARY KEY, x int REFERENCES misfit) WITH SYSTEM VERSIONING;
INSERT INTO child VALUES (1, 1);
DELETE FROM child;

-- a temporal key, a period without versioning, and a table that is gone
CREATE TABLE temporal (id int4range, x int, f date, t date, PERIOD FOR v (f, t),
  PRIMARY KEY (id, v WITHOUT OVERLAPS)) WITH SYSTEM VERSIONING;
INSERT INTO temporal VALUES ('[1,2)', 1, '2020-01-01', '2021-01-01');
UPDATE temporal FOR PORTION OF v FROM '2020-02-01' TO '2020-03-01' SET x = 2;
DELETE FROM temporal;
CREATE TABLE stamped (id int, s timestamptz GENERATED ALWAYS AS ROW START INVISIBLE,
  e timestamptz GENERATED ALWAYS AS ROW END INVISIBLE, PERIOD FOR SYSTEM_TIME (s, e));
INSERT INTO stamped VALUES (1);
CREATE TABLE gone (id int) WITH SYSTEM VERSIONING;
INSERT INTO gone VALUES (1);
ERASE FROM gone WHERE id = 1;
DROP TABLE gone;

-- views of the past, which are restored before the tables are versioned
CREATE VIEW past AS SELECT id, name FROM cust FOR SYSTEM_TIME AS OF '2021-06-01';
CREATE VIEW more_past AS SELECT * FROM (SELECT * FROM cust) c;
CREATE VIEW view_of_view AS SELECT * FROM more_past FOR SYSTEM_TIME AS OF '2022-06-01';
CREATE MATERIALIZED VIEW stored_past AS SELECT * FROM view_of_view;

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
CREATE TABLE audit (id int PRIMARY KEY, x text, usr text GENERATED ALWAYS AS (SESSION_USER),
  client varchar(20) GENERATED ALWAYS AS (CURRENT CLIENT_USERID),
  op char(1) GENERATED ALWAYS AS (DATA CHANGE OPERATION))
  WITH SYSTEM VERSIONING (ON DELETE ADD EXTRA ROW);
BEGIN;
SET LOCAL client_userid = 'alice';
INSERT INTO audit VALUES (1, 'a'), (2, 'a'), (3, 'a');
COMMIT;
BEGIN;
SET LOCAL client_userid = 'bob';
UPDATE audit SET x = 'b' WHERE id > 1;
COMMIT;
DELETE FROM audit WHERE id > 2;
CREATE TABLE part_audit (id int PRIMARY KEY, op text GENERATED ALWAYS AS (DATA CHANGE OPERATION))
  PARTITION BY RANGE (id) WITH SYSTEM VERSIONING (ON DELETE ADD EXTRA ROW);
CREATE TABLE part_audit1 PARTITION OF part_audit FOR VALUES FROM (0) TO (10);
INSERT INTO part_audit VALUES (1), (2);
DELETE FROM part_audit WHERE id = 1;

GRANT SELECT, SELECT HISTORY, SYSTEM VERSIONING ON cust TO pg_monitor;
COMMENT ON TABLE cust_history IS 'old customers';

-- ALL doesn't include the rights for the history, and can't be combined with them
CREATE TABLE rights1 (id int, x text) WITH SYSTEM VERSIONING;
CREATE TABLE rights2 (id int, x text) WITH SYSTEM VERSIONING;
CREATE TABLE rights3 (id int, x text) WITH SYSTEM VERSIONING;
GRANT ALL ON rights1, rights2 TO pg_monitor;
GRANT DELETE HISTORY, SYSTEM VERSIONING ON rights1 TO pg_monitor, CURRENT_USER;
GRANT ALL ON rights2 TO pg_read_all_stats WITH GRANT OPTION;
GRANT SELECT HISTORY, DELETE HISTORY ON rights2 TO pg_read_all_stats;
GRANT SELECT HISTORY ON rights2 TO pg_monitor WITH GRANT OPTION;
GRANT SELECT HISTORY (id), SELECT (id), UPDATE (x) ON rights3 TO pg_monitor;
ALTER DEFAULT PRIVILEGES GRANT ALL ON TABLES TO pg_read_all_stats;
ALTER DEFAULT PRIVILEGES GRANT SELECT HISTORY, DELETE HISTORY ON TABLES TO pg_read_all_stats;
});

# Everything that has to be the same after restoring a dump.  Without the
# history, some of it is different.
sub state
{
	my ($db, $history, $catalogs) = @_;
	my $sql = '';

	$history //= 1;
	$catalogs //= $history;
	foreach my $table ([ 'cust', 'sys_start', 'sys_end' ],
		[ 'ord', 's', 'e' ],
		[ 'part', 'sys_start', 'sys_end' ],
		[ 'late', 'sys_start', 'sys_end' ],
		[ 'misfit', 'sys_start', 'sys_end' ],
		[ 'child', 'sys_start', 'sys_end' ],
		[ 'temporal', 'sys_start', 'sys_end' ],
		[ 'part_hist', 'sys_start', 'sys_end' ],
		[ 'audit', 'sys_start', 'sys_end' ],
		[ 'part_audit', 'sys_start', 'sys_end' ])
	{
		my ($name, $start, $end) = @$table;
		my $clause = $history ? 'FOR SYSTEM_TIME ALL' : '';

		$sql .= "SELECT '$name', *, $start, $end FROM $name $clause "
		  . "ORDER BY id, $start, ${name}::text COLLATE \"C\";\n";
		$sql .= "SELECT * FROM ${name} FOR SYSTEM_TIME AS OF '2022-06-01' "
		  . "ORDER BY id, ${name}::text COLLATE \"C\";\n"
		  if $history;
	}
	$sql .= "SELECT 'stamped', *, s FROM stamped;\n";
	$sql .= q{
SELECT * FROM past ORDER BY id;
SELECT * FROM view_of_view ORDER BY id;
SELECT * FROM stored_past ORDER BY id;
SELECT gone, vip FROM "Old orders", cust_history ORDER BY 1, 2;
SELECT *, tableoid::regclass FROM part_hist_old ORDER BY id, sys_end;
SELECT svrelid::regclass, problem, relation, row_id, other_relation, other_row_id
  FROM pg_system_versioning, pg_check_versioning(svrelid)
  ORDER BY svrelid::regclass::text COLLATE "C", 2, 3, 4;
}
	  if $history;
	$sql .= q{
SELECT relname, relversioning FROM pg_class
  WHERE relnamespace = 'public'::regnamespace AND relkind IN ('r', 'p')
    AND (NOT relispartition OR relversioning <> 'h')
  ORDER BY relname COLLATE "C";
SELECT svrelid::regclass, svhistrelid::regclass, svconflict, svextrarow FROM pg_system_versioning
  ORDER BY svrelid::regclass::text COLLATE "C";
SELECT svrelid::regclass, svpartition, svminimum, svminalign, svmaximum, svmaxalign,
       CASE WHEN COALESCE(svpartition, svminimum, svmaximum) IS NOT NULL THEN svtimezone END
  FROM pg_system_versioning ORDER BY svrelid::regclass::text COLLATE "C";
SELECT attrelid::regclass, attname, attgenerated FROM pg_attribute
  WHERE attgenerated <> '' ORDER BY attrelid::regclass::text COLLATE "C", attnum;
SELECT pg_get_triggerdef(oid) FROM pg_trigger WHERE NOT tgisinternal;
SELECT c.relname, a.* FROM pg_class c, aclexplode(c.relacl) a
  WHERE c.oid = 'cust'::regclass OR c.relname LIKE 'rights%'
  ORDER BY c.relname COLLATE "C", a.grantee, a.privilege_type COLLATE "C";
SELECT a.* FROM pg_default_acl, aclexplode(defaclacl) a
  ORDER BY a.grantee, a.privilege_type COLLATE "C";
SELECT attrelid::regclass, attname, a.* FROM pg_attribute, aclexplode(attacl) a
  WHERE attrelid::regclass::text LIKE 'rights%'
  ORDER BY 1, attnum, a.privilege_type COLLATE "C";
};
	$sql .= q{
SELECT svrelid::regclass, svsuspended, svvalid, svsince,
       pg_history_complete(svrelid, '2022-01-01'), pg_history_complete(svrelid, now())
  FROM pg_system_versioning ORDER BY svrelid::regclass::text COLLATE "C";
SELECT vgrelid::regclass, vgrole, vgstart, vgend, vgrestored FROM pg_versioning_gap ORDER BY vgstart;
SELECT relname, relversioning, pg_get_expr(relpartbound, oid) FROM pg_class
  WHERE relispartition AND relkind = 'r' ORDER BY relname COLLATE "C";
SELECT herelid::regclass, heschema, hetable, hekind, herole, hetime, hecurrent, hehistory,
       hestart, heend, hereason, herestored FROM pg_history_erasure WHERE hetable <> 'gone'
  UNION ALL
SELECT NULL, heschema, hetable, hekind, herole, hetime, hecurrent, hehistory,
       hestart, heend, hereason, herestored FROM pg_history_erasure WHERE hetable = 'gone'
  ORDER BY hetime;
SELECT i.indexrelid::regclass, pg_get_indexdef(i.indexrelid), i.indisreplident, c.relreplident,
       (SELECT d.refclassid::regclass || ' ' ||
          CASE WHEN d.refclassid = 'pg_class'::regclass THEN d.refobjid::regclass::text END
        FROM pg_depend d WHERE d.objid = i.indexrelid AND d.classid = 'pg_class'::regclass
          AND d.deptype = 'i')
  FROM pg_index i JOIN pg_class c ON c.oid = i.indrelid
  WHERE c.relversioning = 'h' ORDER BY i.indexrelid::regclass::text COLLATE "C";
SELECT obj_description('cust_history'::regclass, 'pg_class');
}
	  if $catalogs;

	return $node->safe_psql($db, $sql);
}

my $dir = $node->basedir;
my $full = state('postgres');
my $current = state('postgres', 0);
my $rows = state('postgres', 1, 0);

# Restore a dump into a new database, which has to work without any error.
my $ndb = 0;

sub restore
{
	my ($file, @options) = @_;
	my $db = 'restored' . ++$ndb;

	$node->safe_psql('postgres', "CREATE DATABASE $db");
	if ($file =~ /sql$/)
	{
		$node->command_ok(
			[
				'psql', '--no-psqlrc', '--quiet',
				'--set' => 'ON_ERROR_STOP=1',
				'--file' => $file,
				'--output' => '/dev/null',
				$db
			],
			"restore $file");
	}
	else
	{
		$node->command_ok(
			[
				'pg_restore', '--exit-on-error', @options,
				'--dbname' => $db,
				$file
			],
			"restore $file @options");
	}
	return $db;
}

# plain text, also with settings that would make pg_dump travel in time
$node->command_ok([ 'pg_dump', '--file' => "$dir/plain.sql", 'postgres' ],
	'dump as text');
my $db = restore("$dir/plain.sql");
is(state($db), $full, 'same contents from text');
$node->command_ok([ 'pg_dump', '--file' => "$dir/again.sql", $db ],
	'dump the restored database');
my ($first, $second) =
  map { my $t = slurp_file("$dir/$_.sql"); $t =~ s/^\\(un)?restrict.*$//mg; $t }
  ('plain', 'again');
is($second, $first, 'same dump from the restored database');
{
	local $ENV{PGOPTIONS} =
	  "-c default_system_time=2022-01-01 -c default_valid_time=2020-06-01";
	$node->command_ok([ 'pg_dump', '--file' => "$dir/travel.sql", 'postgres' ],
		'dump with default times');
	$second = slurp_file("$dir/travel.sql");
	$second =~ s/^\\(un)?restrict.*$//mg;
	is($second, $first, 'same dump with default times');
}
# life goes on
$node->safe_psql($db,
	"UPDATE cust SET name = 'new'; DELETE FROM part; UPDATE late SET x = 'c'");
is( $node->safe_psql(
		$db, "SELECT count(*) FROM cust_history WHERE name = 'name 4'"),
	10,
	'history is continued');
$node->safe_psql($db, "DELETE FROM audit");
is( $node->safe_psql(
		$db,
		"SELECT id, x, usr = session_user, client = session_user, op FROM audit_history WHERE sys_start = sys_end ORDER BY id"
	),
	"1|a|t|t|D\n2|b|t|t|D\n3|b|t|t|D",
	'deletions still add rows');

# other formats and options
$node->command_ok(
	[
		'pg_dump',
		'--format' => 'directory',
		'--jobs' => 2,
		'--file' => "$dir/dir",
		'postgres'
	],
	'dump as directory');
is(state(restore("$dir/dir", '--jobs' => 4)), $full, 'same contents in parallel');

# replace existing tables; this doesn't work for partitions in general
$node->command_ok(
	[
		'pg_dump',
		'--format' => 'custom',
		'--exclude-table' => 'part*',
		'--file' => "$dir/clean",
		'postgres'
	],
	'dump without partitions');
$db = restore("$dir/clean");
$node->safe_psql($db, "UPDATE cust SET name = 'new'");
$node->command_ok(
	[
		'pg_restore', '--exit-on-error', '--clean', '--if-exists',
		'--dbname' => $db,
		"$dir/clean"
	],
	'restore over the old objects');
my $history = "SELECT *, sys_start, sys_end FROM cust FOR SYSTEM_TIME ALL ORDER BY id, sys_start";
is( $node->safe_psql($db, $history),
	$node->safe_psql('postgres', $history),
	'same contents with --clean');

foreach my $option ('--inserts', '--column-inserts', '--rows-per-insert=3')
{
	$node->command_ok(
		[ 'pg_dump', $option, '--file' => "$dir/inserts.sql", 'postgres' ],
		"dump with $option");
	is(state(restore("$dir/inserts.sql")), $full, "same contents with $option");
}

# in sections
$node->command_ok(
	[ 'pg_dump', '--format' => 'custom', '--file' => "$dir/custom", 'postgres' ],
	'dump in custom format');
$db = restore("$dir/custom", '--section=pre-data');
foreach my $section ('data', 'post-data')
{
	$node->command_ok(
		[
			'pg_restore', '--exit-on-error',
			"--section=$section",
			'--dbname' => $db,
			"$dir/custom"
		],
		"restore section $section");
}
is(state($db), $full, 'same contents in sections');

# without the history
$node->command_ok(
	[
		'pg_dump', '--no-history', '--file' => "$dir/nohistory.sql", 'postgres'
	],
	'dump with --no-history');
$db = restore("$dir/nohistory.sql");
is(state($db, 0), $current, 'same current rows with --no-history');
is( $node->safe_psql(
		$db, q{
SELECT count(*) FROM cust_history; SELECT count(*) FROM "Old orders";
SELECT count(*) FROM pg_versioning_gap; SELECT count(*) FROM pg_history_erasure;
SELECT pg_history_complete('cust', '2024-06-01')}),
	"0\n0\n0\n0\nf",
	'history is empty and incomplete with --no-history');

# schema and data separately
$node->command_ok(
	[ 'pg_dump', '--schema-only', '--file' => "$dir/schema.sql", 'postgres' ],
	'dump with --schema-only');
$db = restore("$dir/schema.sql");
is($node->safe_psql($db, "SELECT count(*) FROM cust FOR SYSTEM_TIME ALL"),
	0, 'no rows with --schema-only');
$node->command_ok(
	[
		'pg_dump', '--data-only',
		'--exclude-table-data' => 'late*',
		'--file' => "$dir/data.sql",
		'postgres'
	],
	'dump with --data-only');
unlike(slurp_file("$dir/data.sql"),
	qr/COPY public\.late/, 'no old versions of table with excluded data');
$node->command_ok(
	[
		'psql', '--no-psqlrc', '--quiet',
		'--set' => 'ON_ERROR_STOP=1',
		'--file' => "$dir/data.sql",
		$db
	],
	'restore data into system-versioned tables');
is( $node->safe_psql($db, $history),
	$node->safe_psql('postgres', $history),
	'same contents from separate dumps');
$node->command_fails_like(
	[ 'pg_dump', '--data-only', '--inserts', 'postgres' ],
	qr/cannot dump the history of table "\w+" as INSERT commands without the schema/,
	'dump with --data-only --inserts');
$node->command_ok(
	[ 'pg_dump', '--data-only', '--inserts', '--no-history', 'postgres' ],
	'dump with --data-only --inserts --no-history');

# selected tables
$node->command_like(
	[ 'pg_dump', '--table' => 'cust', 'postgres' ],
	qr/^COPY public\.cust_history.*^ALTER TABLE public\.cust SET SYSTEM VERSIONING \(HISTORY TABLE public\.cust_history, HISTORY FROM '2020-01-01 00:00:00\+00'\);/ms,
	'history is dumped along with its table');
$node->command_like(
	[
		'pg_dump',
		'--table' => 'cust',
		'--exclude-table' => 'cust_history',
		'postgres'
	],
	qr/^ALTER TABLE public\.cust SET SYSTEM VERSIONING \(HISTORY TABLE public\.cust_history\);/m,
	'history can be excluded');
$node->command_checks_all(
	[ 'pg_dump', '--exclude-table' => 'cust', 'postgres' ],
	0,
	[qr/^(?!.*public\.cust_history).*$/s],
	[qr/^$/],
	'history is excluded along with its table');
$node->command_checks_all(
	[ 'pg_dump', '--table' => 'cust_history', 'postgres' ],
	0,
	[qr/^(?!.*SYSTEM VERSIONING).*CREATE TABLE public\.cust_history/s],
	[qr/^$/],
	'history alone is an ordinary table');
$node->command_checks_all(
	[ 'pg_dump', '--table' => 'part1', 'postgres' ],
	0,
	[qr/CREATE TABLE public\.part1/],
	[
		qr/old versions of rows of partition "part1" are not dumped, because its partitioned table "part" isn't/
	],
	'partition alone has no history');

# ordinary users can dump and restore their tables
$node->safe_psql(
	'postgres', q{
CREATE ROLE owner LOGIN;
CREATE DATABASE owned OWNER owner;
CREATE DATABASE owned2 OWNER owner;
});
$node->safe_psql(
	'owned', q{
CREATE TABLE t (id int PRIMARY KEY, x text) WITH SYSTEM VERSIONING;
INSERT INTO t VALUES (1, 'a');
UPDATE t SET x = 'b';
CREATE TABLE gaps (id int, s timestamptz GENERATED ALWAYS AS ROW START,
  e timestamptz GENERATED ALWAYS AS ROW END, PERIOD FOR SYSTEM_TIME (s, e));
}, extra_params => [ '--username' => 'owner' ]);
$node->command_checks_all(
	[
		'pg_dump', '--username' => 'owner', '--file' => "$dir/owned.sql", 'owned'
	],
	0,
	[qr/^$/],
	[qr/no permission to read "pg_catalog\.pg_history_erasure"/],
	'dump as owner');
$node->command_ok(
	[
		'psql', '--no-psqlrc', '--quiet',
		'--set' => 'ON_ERROR_STOP=1',
		'--username' => 'owner',
		'--file' => "$dir/owned.sql",
		'owned2'
	],
	'restore as owner');
my $query = "SELECT id, x, sys_start, sys_end FROM t FOR SYSTEM_TIME ALL ORDER BY sys_start";
is($node->safe_psql('owned2', $query), $node->safe_psql('owned', $query),
	'same contents for ordinary user');
$query = "SELECT vgrole, vgstart, vgend, vgrestored FROM pg_versioning_gap";
is( $node->safe_psql(
		'owned',
		"SELECT pg_restore_versioning_gap('gaps', 'postgres', '2020-01-01', '2020-02-01', 'postgres'); $query",
		extra_params => [ '--username' => 'owner' ]) =~ s/^\n//r,
	'postgres|2020-01-01 00:00:00+00|2020-02-01 00:00:00+00|owner',
	'ordinary users cannot hide that they have added a gap');
$node->safe_psql('owned', 'DROP TABLE gaps');
$node->safe_psql('owned',
	'CREATE ROLE reader LOGIN; GRANT SELECT ON t TO reader');
$node->command_fails_like(
	[ 'pg_dump', '--username' => 'reader', 'owned' ],
	qr/permission denied/,
	'dump without the right to read the history');
$node->command_ok(
	[ 'pg_dump', '--username' => 'reader', '--no-history', 'owned' ],
	'dump with --no-history without the right to read it');

$node->command_ok(
	[
		'pg_dumpall', '--no-history', '--exclude-database' => 'restored*',
		'--file' => "$dir/all.sql"
	],
	'pg_dumpall with --no-history');
unlike(slurp_file("$dir/all.sql"),
	qr/COPY public\.\w+_history/, 'no history from pg_dumpall');

# a history that was damaged isn't connected
my $broken = slurp_file("$dir/plain.sql");
$broken =~ s/^(1\tname 0\t.*2020-01-01 00:00:00\+00\t)2021-01/${1}2021-06/m
  or die "could not find the row";
append_to_file("$dir/broken.sql", $broken);
$node->safe_psql('postgres', 'CREATE DATABASE broken');
$node->command_fails_like(
	[
		'psql', '--no-psqlrc', '--quiet',
		'--set' => 'ON_ERROR_STOP=1',
		'--file' => "$dir/broken.sql",
		'broken'
	],
	qr/history table "cust_history" cannot be the history of table "cust"/,
	'contradictory history is rejected');

done_testing();
