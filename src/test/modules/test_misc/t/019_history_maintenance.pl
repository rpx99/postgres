
# Copyright (c) 2026, PostgreSQL Global Development Group

# Check that autovacuum maintains the history of system-versioned tables, and
# that nobody is kept from writing if it doesn't.

use strict;
use warnings FATAL => 'all';
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('main');
$node->init;
$node->append_conf(
	'postgresql.conf', q{
autovacuum = off
autovacuum_naptime = 1
log_autovacuum_min_duration = -1
});
$node->start;

# The partitions of this table are all in the past, as if autovacuum hadn't
# done anything for years.
$node->safe_psql(
	'postgres', q{
CREATE ROLE owner;
GRANT CREATE ON SCHEMA public TO owner;
CREATE TABLE old (id int, x text, sys_start timestamptz NOT NULL,
				  sys_end timestamptz NOT NULL) PARTITION BY RANGE (sys_end);
CREATE TABLE old_default PARTITION OF old DEFAULT;
CREATE TABLE old_2010 PARTITION OF old
  FOR VALUES FROM ('2010-01-01 UTC') TO ('2011-01-01 UTC');
INSERT INTO old VALUES (1, 'very old', '2009-01-01 UTC', '2010-06-01 UTC'),
					   (1, 'rather old', '2010-06-01 UTC', '2015-06-01 UTC');
CREATE TABLE t (id int PRIMARY KEY, x text);
INSERT INTO t SELECT g, 'a' FROM generate_series(1, 100) g;
ALTER TABLE t SET SYSTEM VERSIONING (HISTORY TABLE old,
  HISTORY FROM '2009-01-01', HISTORY PARTITION BY SYSTEM_TIME INTERVAL '1 month');
ALTER TABLE t OWNER TO owner;
CREATE TABLE expired (id int PRIMARY KEY, x text)
  WITH SYSTEM VERSIONING (HISTORY RETENTION MAXIMUM '2 years');
INSERT INTO expired (id, x, sys_start, sys_end) OVERRIDING SYSTEM VALUE
  VALUES (1, 'secret', '2009-01-01 UTC', '2015-06-01 UTC'),
		 (1, 'recent', '2015-06-01 UTC', now() - interval '1 year'),
		 (1, 'current', now() - interval '1 year', NULL);
});

# Without autovacuum
$node->safe_psql('postgres', q{UPDATE t SET x = 'b'});
$node->safe_psql('postgres', q{DELETE FROM t WHERE id > 50});
is($node->safe_psql('postgres', q{SELECT count(*) FROM old_default}),
	151, 'rows go to the default partition without maintenance');
is( $node->safe_psql(
		'postgres',
		q{SELECT count(*), count(DISTINCT id) FROM t FOR SYSTEM_TIME AS OF now()}
	),
	'50|50',
	'queries work without maintenance');

# With autovacuum, but it doesn't get the lock that it needs.  It must not wait
# for long, since others would have to wait for it.
my $log_offset = -s $node->logfile;
my $writer = $node->background_psql('postgres');
$writer->query_safe(q{BEGIN; UPDATE t SET x = 'c' WHERE id = 1});
$node->safe_psql(
	'postgres', q{
ALTER SYSTEM SET autovacuum = on;
SELECT pg_reload_conf();
});
$node->wait_for_log(
	qr/skipping automatic maintenance of the history of table .*lock not available/,
	$log_offset);
$node->safe_psql('postgres', q{UPDATE t SET x = 'd' WHERE id = 2});
$writer->query_safe(q{COMMIT});
$writer->quit;

# The next attempt succeeds.
ok( $node->poll_query_until(
		'postgres', q{SELECT NOT EXISTS (SELECT FROM old_default)}),
	'autovacuum moves rows from the default partition');
is( $node->safe_psql(
		'postgres', q{
SELECT count(*), count(DISTINCT id), count(DISTINCT tableoid) >= 3 FROM old}),
	'154|100|t',
	'no row is lost');
is( $node->safe_psql(
		'postgres', q{
SELECT count(*) FROM pg_class c JOIN pg_inherits i ON i.inhrelid = c.oid
WHERE i.inhparent = 'old'::regclass AND
  (c.relowner <> 'owner'::regrole OR c.relversioning <> 'h')}),
	0,
	'partitions belong to the owner of the table');
is($node->safe_psql('postgres', q{SELECT count(*) FROM pg_check_versioning('t')}),
	0, 'history is consistent');

ok( $node->poll_query_until(
		'postgres', q{SELECT count(*) = 1 FROM expired_history}),
	'autovacuum deletes expired versions');
is( $node->safe_psql(
		'postgres', q{
SELECT hehistory, hekind FROM pg_history_erasure
WHERE herelid = 'expired'::regclass}),
	'1|m',
	'there is a record of that');
is( $node->safe_psql(
		'postgres',
		q{SELECT count(*) FROM pg_stats WHERE tablename = 'expired_history'
		  AND most_common_vals::text || histogram_bounds::text ~ 'secret'}),
	0,
	'the values are not in the statistics');

# The next partition is there before it is needed.
is( $node->safe_psql(
		'postgres', q{
SELECT count(*) FROM pg_inherits i JOIN pg_class c ON c.oid = i.inhrelid
WHERE i.inhparent = 'old'::regclass AND
  substring(pg_get_expr(c.relpartbound, c.oid) FROM 'FROM \(''([^'']+)')::timestamptz > now()}),
	2,
	'partitions for the future exist');

# An error with one table doesn't keep others from maintenance.
$log_offset = -s $node->logfile;
$node->safe_psql(
	'postgres', q{
CREATE SCHEMA s;
GRANT USAGE ON SCHEMA s TO owner;
CREATE TABLE s.t (id int) WITH SYSTEM VERSIONING
  (HISTORY PARTITION BY SYSTEM_TIME INTERVAL '1 day');
ALTER TABLE s.t OWNER TO owner;
INSERT INTO s.t (id, sys_start, sys_end) OVERRIDING SYSTEM VALUE
  VALUES (1, '2001-01-01 UTC', '2001-06-01 UTC');
CREATE TABLE last (id int) WITH SYSTEM VERSIONING
  (HISTORY PARTITION BY SYSTEM_TIME INTERVAL '1 day');
INSERT INTO last (id, sys_start, sys_end) OVERRIDING SYSTEM VALUE
  VALUES (1, '2001-01-01 UTC', '2001-06-01 UTC');
});
ok( $node->poll_query_until(
		'postgres', q{SELECT NOT EXISTS (SELECT FROM last_history_default)}),
	'other tables are maintained despite an error');
$node->wait_for_log(qr/ERROR: .*permission denied for schema s/, $log_offset);
is($node->safe_psql('postgres', q{SELECT count(*) FROM s.t_history_default}),
	1, 'rows stay in the default partition if the owner may not create tables');

$node->stop;

done_testing();
