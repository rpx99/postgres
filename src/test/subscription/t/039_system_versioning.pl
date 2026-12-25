# Copyright (c) 2026, PostgreSQL Global Development Group

# Logical replication from and into system-versioned tables without replicating
# the history.  The subscriber writes a history of its own then.
use strict;
use warnings FATAL => 'all';
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node_publisher = PostgreSQL::Test::Cluster->new('publisher');
$node_publisher->init(allows_streaming => 'logical');
$node_publisher->start;

my $node_subscriber = PostgreSQL::Test::Cluster->new('subscriber');
$node_subscriber->init;
$node_subscriber->append_conf('postgresql.conf',
	'wal_retrieve_retry_interval = 100ms');
$node_subscriber->start;

# tab_pk and tab_other are plain tables on the publisher, tab_full has neither
# a primary key nor versioning there, and tab_src is versioned on the publisher
# only.
$node_publisher->safe_psql(
	'postgres', q{
CREATE TABLE tab_pk (id int PRIMARY KEY, v text);
CREATE TABLE tab_other (id int PRIMARY KEY, v text);
CREATE TABLE tab_full (id int, v text);
ALTER TABLE tab_full REPLICA IDENTITY FULL;
CREATE TABLE tab_src (id int PRIMARY KEY, v text) WITH SYSTEM VERSIONING;
INSERT INTO tab_pk VALUES (1, 'a'), (2, 'a');
INSERT INTO tab_other VALUES (1, 'a');
INSERT INTO tab_full VALUES (1, 'a'), (2, 'a');
INSERT INTO tab_src VALUES (1, 'a');
CREATE PUBLICATION pub FOR TABLE tab_pk, tab_other, tab_full, tab_src
  WITH (publish_history = false);
});
$node_subscriber->safe_psql(
	'postgres', q{
CREATE TABLE tab_pk (id int PRIMARY KEY, v text) WITH SYSTEM VERSIONING;
CREATE TABLE tab_other (id int PRIMARY KEY, v text) WITH SYSTEM VERSIONING;
CREATE TABLE tab_full (id int, v text) WITH SYSTEM VERSIONING;
CREATE TABLE tab_src (id int PRIMARY KEY, v text);
});

my $connstr = $node_publisher->connstr . ' dbname=postgres';
$node_subscriber->safe_psql('postgres',
	"CREATE SUBSCRIPTION sub CONNECTION '$connstr' PUBLICATION pub");
$node_subscriber->wait_for_subscription_sync($node_publisher, 'sub');

my $result = $node_subscriber->safe_psql('postgres',
	'SELECT id, v, sys_start < now() FROM tab_pk ORDER BY id');
is($result, "1|a|t\n2|a|t", 'initial copy sets the system time');

# Changes on the publisher leave the old rows in the history.
$node_publisher->safe_psql(
	'postgres', q{
UPDATE tab_pk SET v = 'b' WHERE id = 1;
DELETE FROM tab_pk WHERE id = 2;
INSERT INTO tab_pk VALUES (3, 'a');
UPDATE tab_full SET v = 'b' WHERE id = 1;
DELETE FROM tab_full WHERE id = 2;
UPDATE tab_src SET v = 'b' WHERE id = 1;
});
$node_publisher->wait_for_catchup('sub');

is( $node_subscriber->safe_psql(
		'postgres', 'SELECT id, v FROM tab_pk ORDER BY id'),
	"1|b\n3|a",
	'current rows');
is( $node_subscriber->safe_psql(
		'postgres',
		'SELECT id, v, sys_start < sys_end FROM tab_pk_history ORDER BY id'),
	"1|a|t\n2|a|t",
	'history rows');
is( $node_subscriber->safe_psql(
		'postgres', q{
SELECT count(*) FROM tab_pk t JOIN tab_pk_history h USING (id)
  WHERE t.sys_start = h.sys_end}),
	'1',
	'history row ends where the current row starts');
is( $node_subscriber->safe_psql(
		'postgres',
		'SELECT id, v, sys_start < sys_end FROM tab_full_history ORDER BY id'
	),
	"1|a|t\n2|a|t",
	'history rows of a table without primary key');
is($node_subscriber->safe_psql('postgres', 'SELECT id, v FROM tab_src'),
	'1|b', 'versioned table as source');

# A change in one transaction on the publisher has one system time.
$node_publisher->safe_psql(
	'postgres', q{
BEGIN;
UPDATE tab_pk SET v = 'c' WHERE id = 1;
UPDATE tab_pk SET v = 'd' WHERE id = 1;
UPDATE tab_other SET v = 'c' WHERE id = 1;
COMMIT;
});
$node_publisher->wait_for_catchup('sub');
is( $node_subscriber->safe_psql(
		'postgres', q{
SELECT p.v, o.v, p.sys_start = o.sys_start,
       (SELECT string_agg(v, ',' ORDER BY sys_start) FROM tab_pk_history WHERE id = 1)
  FROM tab_pk p, tab_other o WHERE p.id = 1 AND o.id = 1}),
	'd|c|t|a,b',
	'one system time per transaction');

# The apply worker has a system time already when it runs into a row that a
# later transaction has changed.  It fails, and applies the transaction again
# with a new system time.
my $log_offset = -s $node_subscriber->logfile;
my $session = $node_subscriber->background_psql('postgres');
$session->query_safe(
	'BEGIN; SELECT id FROM tab_other WHERE id = 1 FOR UPDATE;');
$node_publisher->safe_psql(
	'postgres', q{
BEGIN;
UPDATE tab_pk SET v = 'e' WHERE id = 1;
UPDATE tab_other SET v = 'e' WHERE id = 1;
COMMIT;
});
$node_subscriber->poll_query_until(
	'postgres', q{
SELECT count(*) > 0 FROM pg_stat_activity
  WHERE backend_type = 'logical replication apply worker'
    AND wait_event_type = 'Lock'}) or die "apply worker does not wait";
$session->query_safe(
	q{UPDATE tab_other SET v = 'local' WHERE id = 1; COMMIT;});
$session->quit;
$node_publisher->wait_for_catchup('sub');

ok( $node_subscriber->log_contains(
		'could not serialize access due to a later change in system time',
		$log_offset),
	'time conflict in the apply worker');
is( $node_subscriber->safe_psql(
		'postgres', q{
SELECT string_agg(v, ',' ORDER BY sys_start) FROM
  (SELECT v, sys_start FROM tab_other WHERE id = 1
   UNION ALL SELECT v, sys_start FROM tab_other_history WHERE id = 1) s}),
	'a,c,local,e',
	'no change is lost');

# A history table is not a target if there is no system time for it.
$node_publisher->safe_psql(
	'postgres', q{
CREATE TABLE tab_pk_history (id int, v text);
ALTER PUBLICATION pub ADD TABLE tab_pk_history;
});
$log_offset = -s $node_subscriber->logfile;
$node_subscriber->safe_psql('postgres',
	'ALTER SUBSCRIPTION sub REFRESH PUBLICATION');
$node_subscriber->wait_for_log(
	qr/cannot use relation "public.tab_pk_history" as logical replication target/,
	$log_offset);

$node_subscriber->safe_psql('postgres', 'DROP SUBSCRIPTION sub');
$node_subscriber->stop('fast');
$node_publisher->stop('fast');

done_testing();
