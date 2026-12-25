# Copyright (c) 2026, PostgreSQL Global Development Group

# pg_dump can't dump system-versioned tables yet.  Test that it says so,
# instead of silently losing the history.
use strict;
use warnings FATAL => 'all';
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('main');
$node->init;
$node->start;
$node->safe_psql(
	'postgres', q{
CREATE TABLE plain (id int);
CREATE TABLE sv (id int PRIMARY KEY) WITH SYSTEM VERSIONING;
CREATE TABLE stamped (id int, s timestamptz GENERATED ALWAYS AS ROW START,
  e timestamptz GENERATED ALWAYS AS ROW END, PERIOD FOR SYSTEM_TIME (s, e));
});

my $dump = $node->basedir . '/dump.sql';
my $error = qr/dumping tables with system versioning is not supported yet/;

$node->command_fails_like([ 'pg_dump', '--file' => $dump, 'postgres' ],
	$error, 'pg_dump fails');
foreach my $option ('--schema-only', '--data-only')
{
	$node->command_fails_like(
		[ 'pg_dump', $option, '--file' => $dump, 'postgres' ],
		$error, "pg_dump $option fails");
}
foreach my $table ('sv', 'sv_history', 'stamped')
{
	$node->command_fails_like(
		[ 'pg_dump', '--table' => $table, '--file' => $dump, 'postgres' ],
		$error, "pg_dump fails for table $table");
}
$node->command_ok(
	[ 'pg_dump', '--table' => 'plain', '--file' => $dump, 'postgres' ],
	'pg_dump of other table');
$node->command_ok(
	[
		'pg_dump',
		'--exclude-table' => 'sv*',
		'--exclude-table' => 'stamped',
		'--file' => $dump,
		'postgres'
	],
	'pg_dump with excluded tables');

done_testing();
