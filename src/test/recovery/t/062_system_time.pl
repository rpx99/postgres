# Copyright (c) 2026, PostgreSQL Global Development Group

# Test the system time of prepared transactions, and what is left of it after
# a crash.
use strict;
use warnings FATAL => 'all';
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('main');
$node->init(allows_streaming => 1);
$node->append_conf('postgresql.conf', 'max_prepared_transactions = 5');
$node->start;

$node->safe_psql(
	'postgres', q{
CREATE TABLE t (id int PRIMARY KEY, v text) WITH SYSTEM VERSIONING;
INSERT INTO t VALUES (1, 'old'), (2, 'old');
CREATE TABLE times (what text, t timestamptz);
});

# A prepared transaction holds back the horizon.
$node->safe_psql(
	'postgres', q{
BEGIN;
UPDATE t SET v = 'prepared' WHERE id = 1;
INSERT INTO times VALUES ('prepared', pg_system_time());
PREPARE TRANSACTION 'p';
});
$node->safe_psql(
	'postgres', q{
BEGIN;
UPDATE t SET v = 'later' WHERE id = 2;
INSERT INTO times VALUES ('later', pg_system_time());
COMMIT;
});

# The horizon is a lower limit for later system times, so look at it and at
# the times of the prepared transaction in different transactions.
sub horizon
{
	return $node->safe_psql('postgres', 'SELECT pg_system_time_horizon()');
}

my $later = $node->safe_psql('postgres',
	"SELECT t FROM times WHERE what = 'later'");
my $before = horizon();
is($node->safe_psql('postgres', "SELECT '$before'::timestamptz < '$later'"),
	't', 'horizon is held back by prepared transaction');
is(horizon(), $before, 'horizon does not move');

# The same after a crash.
$node->stop('immediate');
$node->start;
is(horizon(), $before, 'horizon is still held back after a crash');

# And after a clean restart.
$node->restart;
is(horizon(), $before, 'horizon is still held back after a restart');

# The backend that has prepared a transaction can go on with another one.
is( $node->safe_psql(
		'postgres', q{
BEGIN;
INSERT INTO t VALUES (10, 'x');
PREPARE TRANSACTION 'q';
SELECT pg_system_time() IS NULL;
BEGIN;
INSERT INTO t VALUES (11, 'x');
SELECT pg_system_time() > t FROM times WHERE what = 'later';
ROLLBACK;
ROLLBACK PREPARED 'q';
}),
	"t\nt",
	'system time is reset by PREPARE TRANSACTION');

$node->safe_psql('postgres', "COMMIT PREPARED 'p'");
is( $node->safe_psql(
		'postgres', q{
SELECT v, sys_start = times.t FROM t, times WHERE id = 1 AND what = 'prepared'}
	),
	'prepared|t',
	'row has the system time of the prepared transaction');
is( $node->safe_psql(
		'postgres', q{
SELECT v, sys_end = times.t FROM t_history, times
  WHERE id = 1 AND what = 'prepared'}),
	'old|t',
	'history row, too');
is( $node->safe_psql(
		'postgres', "SELECT '$before'::timestamptz + '1 us' = t FROM times WHERE what = 'prepared'"),
	't', 'horizon was right before the prepared transaction');
is($node->safe_psql('postgres', "SELECT pg_system_time_horizon() > '$later'"),
	't', 'horizon moves on when the prepared transaction is finished');

# A transaction that doesn't survive a crash doesn't hold back the horizon.
my $session = $node->background_psql('postgres');
$session->query_safe('BEGIN');
$session->query_safe("UPDATE t SET v = 'lost' WHERE id = 1");
my $lost = $session->query_safe('SELECT pg_system_time()');
is($node->safe_psql('postgres', "SELECT pg_system_time_horizon() < '$lost'"),
	't', 'horizon is held back by running transaction');

# Neither does a transaction in another database see it.
$node->safe_psql('postgres', 'CREATE DATABASE other');
is($node->safe_psql('other', "SELECT pg_system_time_horizon() > '$lost'"),
	't', 'horizon is not held back by other databases');

$node->stop('immediate');
$session->{run}->finish;
$node->start;
is($node->safe_psql('postgres', "SELECT pg_system_time_horizon() > '$lost'"),
	't', 'horizon is not held back by a transaction lost in a crash');
is($node->safe_psql('postgres', 'SELECT count(*) FROM t_history'),
	'2', 'no history of the lost transaction');

# On a standby, the running transactions' system times aren't known.
$node->backup('b');
my $standby = PostgreSQL::Test::Cluster->new('standby');
$standby->init_from_backup($node, 'b', has_streaming => 1);
$standby->start;
$node->wait_for_catchup($standby);
is($standby->safe_psql('postgres', 'SELECT count(*) FROM t_history'),
	'2', 'history is there on standby');
my ($ret, $stdout, $stderr) =
  $standby->psql('postgres', 'SELECT pg_system_time_horizon()');
isnt($ret, 0, 'horizon is not available on standby');
like($stderr, qr/recovery is in progress/, 'error message on standby');

# After promotion, it is.
$standby->promote;
is($standby->safe_psql('postgres', "SELECT pg_system_time_horizon() > '$lost'"),
	't', 'horizon is available after promotion');
$standby->safe_psql('postgres', 'DELETE FROM t');
is($standby->safe_psql('postgres', 'SELECT bool_and(sys_start < sys_end), count(*) FROM t_history'),
	't|4', 'history is written after promotion');

done_testing();
