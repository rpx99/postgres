# Copyright (c) 2026, PostgreSQL Global Development Group

# Logical replication of system-versioned tables together with their history.
# Queries for any system time have to give the same result on both sides.
use strict;
use warnings FATAL => 'all';
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $publisher = PostgreSQL::Test::Cluster->new('publisher');
$publisher->init(allows_streaming => 'logical');
$publisher->start;

my $subscriber = PostgreSQL::Test::Cluster->new('subscriber');
$subscriber->init(allows_streaming => 'logical');
$subscriber->append_conf('postgresql.conf',
	'wal_retrieve_retry_interval = 100ms');
$subscriber->start;

# A table with a primary key, one without, one with an application-time period,
# a partitioned one, two with a partitioned history, and some with foreign keys.
# Many columns are in a different order on the subscriber, and the histories
# have other partitions.
$publisher->safe_psql(
	'postgres', q{
CREATE TABLE t_key (gone int, id int PRIMARY KEY, v text, big text,
  twice int GENERATED ALWAYS AS (id * 2) STORED) WITH SYSTEM VERSIONING;
ALTER TABLE t_key DROP COLUMN gone DROP HISTORY;
CREATE TABLE t_full (id int, v text) WITH SYSTEM VERSIONING;
ALTER TABLE t_full REPLICA IDENTITY FULL;
CREATE TABLE t_period (id int4range, f date, t date, v text, PERIOD FOR valid (f, t),
  PRIMARY KEY (id, valid WITHOUT OVERLAPS)) WITH SYSTEM VERSIONING;
CREATE TABLE t_part (id int PRIMARY KEY, v text) PARTITION BY RANGE (id) WITH SYSTEM VERSIONING;
CREATE TABLE t_part1 PARTITION OF t_part FOR VALUES FROM (0) TO (10);
CREATE TABLE t_part2 (v text, id int PRIMARY KEY) WITH SYSTEM VERSIONING;
ALTER TABLE t_part ATTACH PARTITION t_part2 FOR VALUES FROM (10) TO (20);
CREATE TABLE t_years (id int PRIMARY KEY, v text) WITH SYSTEM VERSIONING (
  HISTORY PARTITION BY SYSTEM_TIME INTERVAL '1 year');
CREATE TABLE t_days (id int, v text) WITH SYSTEM VERSIONING (
  HISTORY PARTITION BY SYSTEM_TIME INTERVAL '1 day');
ALTER TABLE t_days REPLICA IDENTITY FULL;
CREATE TABLE t_up (id int PRIMARY KEY, v text) WITH SYSTEM VERSIONING;
CREATE TABLE t_down (id int PRIMARY KEY,
  v int REFERENCES t_up ON UPDATE CASCADE ON DELETE CASCADE) WITH SYSTEM VERSIONING;
CREATE TABLE t_self (id int PRIMARY KEY,
  v int REFERENCES t_self ON DELETE SET NULL) WITH SYSTEM VERSIONING;
CREATE TABLE t_user (id int PRIMARY KEY, v text,
  usr text GENERATED ALWAYS AS (CURRENT CLIENT_USERID),
  op text GENERATED ALWAYS AS (DATA CHANGE OPERATION))
  WITH SYSTEM VERSIONING (ON DELETE ADD EXTRA ROW);
CREATE TABLE t_users (id int, v text, usr text GENERATED ALWAYS AS (CURRENT CLIENT_USERID),
  op text GENERATED ALWAYS AS (DATA CHANGE OPERATION),
  PRIMARY KEY (id, v)) PARTITION BY LIST (v) WITH SYSTEM VERSIONING (ON DELETE ADD EXTRA ROW);
CREATE TABLE t_users1 PARTITION OF t_users FOR VALUES IN ('a');
CREATE TABLE t_users2 PARTITION OF t_users FOR VALUES IN ('b');
INSERT INTO t_years (id, v, sys_start, sys_end) OVERRIDING SYSTEM VALUE
  VALUES (1, 'x', '2001-01-01', '2002-02-02'), (1, 'y', '2002-02-02', '2003-03-03'),
         (2, 'x', '2001-01-01', '2004-04-04'), (3, 'x', '2001-01-01', '2005-05-05');
});
$subscriber->safe_psql(
	'postgres', q{
CREATE TABLE t_key (id int PRIMARY KEY, big text, v text,
  twice int GENERATED ALWAYS AS (id * 2) STORED) WITH SYSTEM VERSIONING;
CREATE TABLE t_full (v text, id int) WITH SYSTEM VERSIONING;
CREATE TABLE t_period (f date, t date, id int4range, v text, PERIOD FOR valid (f, t),
  PRIMARY KEY (id, valid WITHOUT OVERLAPS)) WITH SYSTEM VERSIONING;
CREATE TABLE t_part (v text, id int PRIMARY KEY) PARTITION BY RANGE (id) WITH SYSTEM VERSIONING;
CREATE TABLE t_part1 PARTITION OF t_part FOR VALUES FROM (0) TO (10);
CREATE TABLE t_part2 PARTITION OF t_part FOR VALUES FROM (10) TO (20);
CREATE TABLE t_years (v text, id int PRIMARY KEY) WITH SYSTEM VERSIONING (
  HISTORY PARTITION BY SYSTEM_TIME INTERVAL '2 years');
CREATE TABLE t_days (v text, id int) WITH SYSTEM VERSIONING;
CREATE TABLE t_up (id int PRIMARY KEY, v text) WITH SYSTEM VERSIONING;
CREATE TABLE t_down (id int PRIMARY KEY,
  v int REFERENCES t_up ON UPDATE CASCADE ON DELETE CASCADE) WITH SYSTEM VERSIONING;
CREATE TABLE t_self (id int PRIMARY KEY,
  v int REFERENCES t_self ON DELETE SET NULL) WITH SYSTEM VERSIONING;
CREATE TABLE t_user (op text GENERATED ALWAYS AS (DATA CHANGE OPERATION), id int PRIMARY KEY,
  usr text GENERATED ALWAYS AS (CURRENT CLIENT_USERID), v text)
  WITH SYSTEM VERSIONING (ON DELETE ADD EXTRA ROW);
CREATE TABLE t_users (id int, v text, usr text GENERATED ALWAYS AS (CURRENT CLIENT_USERID),
  op text GENERATED ALWAYS AS (DATA CHANGE OPERATION),
  PRIMARY KEY (id, v)) PARTITION BY LIST (v) WITH SYSTEM VERSIONING (ON DELETE ADD EXTRA ROW);
CREATE TABLE t_users1 PARTITION OF t_users FOR VALUES IN ('a');
CREATE TABLE t_users2 PARTITION OF t_users FOR VALUES IN ('b');
});

my @tables = qw(t_key t_full t_period t_part t_years t_days t_up t_down t_self t_user
  t_users);

# All versions of all rows
sub all_versions
{
	my ($node) = @_;

	return join "\n", map {
		my $columns =
			$_ eq 't_period' ? 'id, f, t, v'
		  : $_ eq 't_key' ? 'id, v, md5(big), twice'
		  : /^t_user/ ? 'id, v, usr, op'
		  : 'id, v';
		"$_:\n"
		  . $node->safe_psql('postgres',
			"SELECT $columns, sys_start, sys_end FROM $_ FOR SYSTEM_TIME ALL ORDER BY $columns, sys_start"
		  )
	} @tables;
}

sub check_same
{
	my ($name) = @_;

	$publisher->wait_for_catchup('sub');
	my $versions = all_versions($publisher);
	is(all_versions($subscriber), $versions, "same versions $name");
	is( $subscriber->safe_psql(
			'postgres',
			join('',
				map { "SELECT count(*) FROM pg_check_versioning('$_');" }
				  @tables)),
		join("\n", (0) x @tables),
		"nothing wrong $name");
	return $versions;
}

# Some history before the subscription
$publisher->safe_psql(
	'postgres', q{
INSERT INTO t_key SELECT i, 'a' || i, repeat('x', i) FROM generate_series(1, 20) i;
INSERT INTO t_full SELECT i / 2, 'a' FROM generate_series(1, 6) i;
INSERT INTO t_period VALUES ('[1,2)', '2020-01-01', '2021-01-01', 'a'), ('[1,2)', '2021-01-01', 'infinity', 'b'), ('[2,3)', '2020-01-01', 'infinity', 'c');
INSERT INTO t_part SELECT i, 'a' FROM generate_series(1, 15) i;
INSERT INTO t_years SELECT i, 'a' FROM generate_series(1, 15) i;
INSERT INTO t_days SELECT i, 'a' FROM generate_series(1, 5) i;
INSERT INTO t_up SELECT i, 'a' FROM generate_series(1, 5) i;
INSERT INTO t_down SELECT i, (i + 1) / 2 FROM generate_series(1, 10) i;
INSERT INTO t_self SELECT i, i / 2 FROM generate_series(1, 10) i WHERE i > 1
  UNION ALL SELECT 1, NULL;
BEGIN;
SET LOCAL client_userid = 'alice';
INSERT INTO t_user SELECT i, 'a' FROM generate_series(1, 9) i;
INSERT INTO t_users SELECT i, 'a' FROM generate_series(1, 9) i;
COMMIT;
});
$publisher->safe_psql(
	'postgres', q{
UPDATE t_key SET v = 'b' WHERE id < 10;
DELETE FROM t_key WHERE id < 3;
UPDATE t_full SET v = 'b' WHERE id = 1;
UPDATE t_period SET v = 'd' WHERE id = '[1,2)';
UPDATE t_part SET v = 'b';
UPDATE t_years SET v = 'b' WHERE id < 10;
UPDATE t_days SET v = 'b' WHERE id < 3;
BEGIN;
SET LOCAL client_userid = 'bob';
UPDATE t_user SET v = 'b' WHERE id < 5;
UPDATE t_users SET v = 'b' WHERE id < 5;
DELETE FROM t_user WHERE id IN (4, 5);
DELETE FROM t_users WHERE id IN (4, 5);
COMMIT;
BEGIN;
SET LOCAL client_userid = 'carol';
DELETE FROM t_user WHERE id = 3;
COMMIT;
});

$publisher->safe_psql('postgres',
	"CREATE PUBLICATION pub FOR TABLE t_key, t_full, t_period, t_part, t_years, t_days, t_up, t_down, t_self, t_user, t_users");
my $connstr = $publisher->connstr . ' dbname=postgres';
$subscriber->safe_psql('postgres',
	"CREATE SUBSCRIPTION sub CONNECTION '$connstr' PUBLICATION pub");
$subscriber->wait_for_subscription_sync($publisher, 'sub');

check_same('after the initial copy');

# Ordinary changes
$publisher->safe_psql(
	'postgres', q{
UPDATE t_key SET v = 'c' WHERE id BETWEEN 5 AND 7;
UPDATE t_key SET big = (SELECT string_agg(md5(i::text), '') FROM generate_series(1, 1000) i) WHERE id = 8;
UPDATE t_key SET v = 'd' WHERE id = 8;
UPDATE t_key SET id = 100 WHERE id = 9;
DELETE FROM t_key WHERE id = 10;
INSERT INTO t_key VALUES (1, 'again', 'x');
BEGIN;
UPDATE t_key SET v = 'e' WHERE id = 11;
UPDATE t_key SET v = 'f' WHERE id = 11;
INSERT INTO t_key VALUES (200, 'x', 'x');
DELETE FROM t_key WHERE id = 200;
COMMIT;
});
$publisher->safe_psql(
	'postgres', q{
UPDATE t_full SET v = 'c' WHERE id = 1;
INSERT INTO t_full VALUES (3, 'a');
UPDATE t_period FOR PORTION OF valid FROM '2020-03-01' TO '2020-06-01' SET v = 'e' WHERE id = '[1,2)';
DELETE FROM t_period FOR PORTION OF valid FROM '2022-01-01' TO NULL WHERE id = '[2,3)';
UPDATE t_period SET t = '2020-02-01' WHERE id = '[1,2)' AND f = '2020-01-01';
UPDATE t_part SET v = 'c' WHERE id IN (1, 11);
UPDATE t_part SET id = 19 WHERE id = 2;
DELETE FROM t_part WHERE id = 12;
UPDATE t_years SET v = 'c' WHERE id > 5;
UPDATE t_days SET v = 'c' WHERE id < 4;
});

# The subscriber takes over who made a change and how.
$publisher->safe_psql(
	'postgres', q{
BEGIN;
SET LOCAL client_userid = 'dave';
UPDATE t_user SET v = 'c' WHERE id IN (1, 6);
UPDATE t_users SET v = CASE v WHEN 'a' THEN 'b' ELSE 'a' END WHERE id IN (1, 6);
DELETE FROM t_user WHERE id IN (2, 7);
DELETE FROM t_users WHERE id IN (2, 7);
INSERT INTO t_user VALUES (4, 'again');
INSERT INTO t_user VALUES (100, 'gone');
DELETE FROM t_user WHERE id = 100;
COMMIT;
});
$publisher->wait_for_catchup('sub');
is( $subscriber->safe_psql(
		'postgres',
		"SELECT id, v, usr, op FROM t_user_history WHERE sys_start = sys_end ORDER BY id"
	),
	"2|b|dave|D\n3|b|carol|D\n4|b|bob|D\n5|a|bob|D\n7|a|dave|D",
	'rows about deletions on the subscriber');
is( $subscriber->safe_psql(
		'postgres', "SELECT id, v, usr, op FROM t_user ORDER BY id"),
	"1|c|dave|U\n4|again|dave|I\n6|c|dave|U\n8|a|alice|I\n9|a|alice|I",
	'user and kind of change on the subscriber');

# Referential actions run on the publisher only
$publisher->safe_psql(
	'postgres', q{
UPDATE t_up SET id = id + 10 WHERE id < 4;
DELETE FROM t_up WHERE id IN (4, 11);
DELETE FROM t_self WHERE id IN (1, 2, 4);
BEGIN;
UPDATE t_up SET id = 20 WHERE id = 12;
DELETE FROM t_up WHERE id = 20;
COMMIT;
DELETE FROM t_self;
});

# Rows that differ in nothing but their system time
$publisher->safe_psql('postgres', q{
DELETE FROM t_full WHERE ctid = (SELECT max(ctid) FROM t_full WHERE id = 3 AND v = 'a')});
my $versions = check_same('after changes');
cmp_ok(($versions =~ tr/\n//), '>', 60, 'there is something to compare');

# Old versions are deleted on the subscriber, too
$publisher->safe_psql(
	'postgres', q{
DELETE HISTORY FROM t_key WHERE id = 5;
DELETE HISTORY FROM t_full WHERE v = 'a';
REDACT HISTORY t_key (v) WHERE id = 8;
ERASE FROM t_key WHERE id = 6;
ERASE FROM t_period WHERE id = '[1,2)';
DELETE HISTORY FROM t_part WHERE id = 11;
DELETE HISTORY FROM t_years WHERE sys_end < '2003-01-01';
REDACT HISTORY t_years (v) WHERE id = 7;
ERASE FROM t_years WHERE id = 8;
DELETE HISTORY FROM t_days WHERE id = 2;
});
$versions = check_same('after deleting old versions');
like($versions, qr/^8\|\|.*\|.*\|.*\|.*\d$/m, 'redacted version');
unlike($versions, qr/^6\|.*\|12\|/m, 'erased row');

# Each side sorts the old versions into its own partitions.  This doesn't
# change the history for the other side.
my $partitions = q{
SELECT tableoid::regclass, count(*) FROM t_years_history
  WHERE sys_end < '2010-01-01' GROUP BY tableoid ORDER BY tableoid::regclass::text COLLATE "C"};
is($publisher->safe_psql('postgres', $partitions),
	't_years_history_default|3', 'rows in the default partition of the publisher');
is($subscriber->safe_psql('postgres', $partitions),
	't_years_history_default|3', 'rows in the default partition of the subscriber');
$publisher->safe_psql('postgres', "SELECT pg_maintain_history('t_years')");
check_same('after maintenance on the publisher');
is($publisher->safe_psql('postgres', $partitions),
	"t_years_history_p2003|1\nt_years_history_p2004|1\nt_years_history_p2005|1",
	'partitions of the publisher');
is($subscriber->safe_psql('postgres', $partitions),
	't_years_history_default|3', 'the subscriber is not affected');
$subscriber->safe_psql('postgres', "SELECT pg_maintain_history('t_years')");
is($subscriber->safe_psql('postgres', $partitions),
	"t_years_history_p2002|1\nt_years_history_p2004|2",
	'partitions of the subscriber');
$publisher->safe_psql(
	'postgres', q{
UPDATE t_years SET v = 'd' WHERE id < 4;
DELETE HISTORY FROM t_years WHERE sys_end < '2004-01-01';
});
check_same('after maintenance on both sides');
is($publisher->safe_psql('postgres', $partitions),
	"t_years_history_p2004|1\nt_years_history_p2005|1",
	'deleted partition on the publisher');
is($subscriber->safe_psql('postgres', $partitions),
	't_years_history_p2004|2', 'deleted partition on the subscriber');

# Automatic deletion is a change like others.
$publisher->safe_psql('postgres', q{
ALTER TABLE t_years SET SYSTEM VERSIONING (HISTORY RETENTION MAXIMUM '21 years 6 months');
SELECT pg_maintain_history('t_years')});
check_same('after automatic deletion');

# There is a warning if copies can remain
$publisher->safe_psql('postgres',
	"CREATE PUBLICATION pub_without FOR ALL TABLES WITH (publish_history = false)"
);
my ($ret, $stdout, $stderr) =
  $publisher->psql('postgres', 'DELETE HISTORY FROM t_key WHERE id = 7');
is($ret, 0, 'deleted history');
like(
	$stderr,
	qr/WARNING:  publication "pub_without" does not publish this change of the history of table "t_key"/,
	'warning about copies');
$publisher->safe_psql('postgres', 'DROP PUBLICATION pub_without');
($ret, $stdout, $stderr) =
  $publisher->psql('postgres', 'DELETE HISTORY FROM t_key WHERE id = 11');
is($stderr, '', 'no warning');
check_same('at the end of the first part');

# The subscriber needs its owner to have the privilege for system time.
$subscriber->safe_psql(
	'postgres', q{
CREATE ROLE regress_sub_owner LOGIN SUPERUSER;
ALTER SUBSCRIPTION sub OWNER TO regress_sub_owner;
ALTER SUBSCRIPTION sub DISABLE;
});
$subscriber->poll_query_until('postgres',
	"SELECT count(*) = 0 FROM pg_stat_activity WHERE backend_type LIKE 'logical replication apply%'"
) or die 'apply worker does not stop';
$subscriber->safe_psql(
	'postgres', q{
ALTER ROLE regress_sub_owner NOSUPERUSER;
GRANT ALL ON ALL TABLES IN SCHEMA public TO regress_sub_owner;
GRANT CREATE ON DATABASE postgres TO regress_sub_owner;
ALTER SUBSCRIPTION sub SET (password_required = false, run_as_owner = true);
});
my $offset = -s $subscriber->logfile;
$subscriber->safe_psql('postgres', 'ALTER SUBSCRIPTION sub ENABLE');
$publisher->safe_psql('postgres', "UPDATE t_key SET v = 'g' WHERE id = 12");
$subscriber->wait_for_log(
	qr/permission denied to replicate system time into table "t_key"/,
	$offset);
$subscriber->safe_psql('postgres',
	'GRANT SYSTEM VERSIONING ON t_key, t_full, t_period, t_part TO regress_sub_owner'
);
check_same('with the privilege');
$subscriber->safe_psql(
	'postgres', q{
ALTER ROLE regress_sub_owner SUPERUSER;
ALTER SUBSCRIPTION sub DISABLE;
ALTER SUBSCRIPTION sub SET (slot_name = NONE);
DROP SUBSCRIPTION sub;
});
$publisher->poll_query_until('postgres',
	"SELECT NOT active FROM pg_replication_slots WHERE slot_name = 'sub'")
  or die 'slot remains active';
$publisher->safe_psql('postgres',
	"SELECT pg_drop_replication_slot('sub'); DROP PUBLICATION pub");

# Now with a column list, a row filter and the partitioned table as a whole.
# The history has the same restrictions, but always the replica identity.
$publisher->safe_psql(
	'postgres', q{
CREATE PUBLICATION pub FOR TABLE t_key (id, v) WHERE (id > 10),
  t_period (id, f, t), t_part WHERE (id > 10) WITH (publish_via_partition_root = true);
});
is( $publisher->safe_psql(
		'postgres', q{
SELECT tablename, attnames, rowfilter FROM pg_publication_tables
  WHERE pubname = 'pub' ORDER BY tablename COLLATE "C"}),
	q{t_key|{id,v,sys_start}|(id > 10)
t_key_history|{id,v,sys_start,sys_end}|(id > 10)
t_part|{id,v,sys_start}|(id > 10)
t_part_history|{id,v,sys_start,sys_end}|(id > 10)
t_period|{id,f,t,sys_start}|
t_period_history|{id,f,t,valid,sys_start,sys_end}|},
	'published tables and columns');
$subscriber->safe_psql(
	'postgres', q{
DELETE HISTORY FROM t_key;
DELETE HISTORY FROM t_period;
DELETE HISTORY FROM t_part;
ALTER TABLE t_key DROP SYSTEM VERSIONING DROP HISTORY;
ALTER TABLE t_period DROP SYSTEM VERSIONING DROP HISTORY;
ALTER TABLE t_part DROP SYSTEM VERSIONING DROP HISTORY;
TRUNCATE t_key, t_period, t_part;
ALTER TABLE t_key SET SYSTEM VERSIONING;
ALTER TABLE t_period SET SYSTEM VERSIONING;
ALTER TABLE t_part SET SYSTEM VERSIONING;
});
$subscriber->safe_psql('postgres',
	"CREATE SUBSCRIPTION sub CONNECTION '$connstr' PUBLICATION pub WITH (binary = true)"
);
$subscriber->wait_for_subscription_sync($publisher, 'sub');

my $filtered = q{
SELECT id, v, sys_start, sys_end FROM t_key FOR SYSTEM_TIME ALL WHERE id > 10 ORDER BY id, sys_start;
SELECT id, f, t, sys_start, sys_end FROM t_period FOR SYSTEM_TIME ALL ORDER BY id, f, sys_start;
SELECT id, v, sys_start, sys_end FROM t_part FOR SYSTEM_TIME ALL WHERE id > 10 ORDER BY id, sys_start;
};
my $everything = $filtered =~ s/WHERE id > 10//gr;
is( $subscriber->safe_psql('postgres', $everything),
	$publisher->safe_psql('postgres', $filtered),
	'filtered versions after the initial copy');
$publisher->safe_psql(
	'postgres', q{
UPDATE t_key SET v = v || '+' WHERE id IN (5, 15, 16);
UPDATE t_key SET id = 5000 WHERE id = 4;
UPDATE t_key SET id = 4 WHERE id = 17;
DELETE FROM t_key WHERE id = 18;
DELETE FROM t_period FOR PORTION OF valid FROM '2020-05-01' TO '2020-07-01';
UPDATE t_part SET v = v || '+';
DELETE HISTORY FROM t_key WHERE id IN (3, 16);
ERASE FROM t_part WHERE id IN (5, 15);
});
$publisher->wait_for_catchup('sub');
is( $subscriber->safe_psql('postgres', $everything),
	$publisher->safe_psql('postgres', $filtered),
	'filtered versions after changes');

$subscriber->safe_psql('postgres', 'DROP SUBSCRIPTION sub');

# It has to be clear whether the history is wanted.
$publisher->safe_psql(
	'postgres', q{
CREATE PUBLICATION pub_without FOR TABLE t_key (id, v) WHERE (id > 10) WITH (publish_history = false);
CREATE PUBLICATION pub_with FOR TABLE t_key (id, v) WHERE (id > 10);
});
($ret, $stdout, $stderr) = $subscriber->psql('postgres',
	"CREATE SUBSCRIPTION sub CONNECTION '$connstr' PUBLICATION pub_with, pub_without WITH (create_slot = false, connect = true)"
);
isnt($ret, 0, 'publications with and without history');
like(
	$stderr,
	qr/cannot use different column lists for table "public.t_key" in different publications/,
	'error message for publications with and without history');

$publisher->safe_psql('postgres',
	'DROP PUBLICATION pub, pub_with, pub_without');

# The publisher doesn't have to use system versioning itself, if it has the
# same columns.  This is also a way to simulate a clock that is ahead.
$publisher->safe_psql(
	'postgres', q{
CREATE TABLE t_own (id int PRIMARY KEY, v text, sys_start timestamptz);
CREATE TABLE t_own_history (id int, v text, sys_start timestamptz, sys_end timestamptz);
INSERT INTO t_own VALUES (1, 'b', '2020-01-01 UTC');
INSERT INTO t_own_history VALUES (1, 'a', '2010-01-01 UTC', '2020-01-01 UTC');
CREATE PUBLICATION pub FOR TABLE t_own, t_own_history;
});
$subscriber->safe_psql(
	'postgres', qq{
CREATE TABLE t_own (id int PRIMARY KEY, v text) WITH SYSTEM VERSIONING;
CREATE SUBSCRIPTION sub CONNECTION '$connstr' PUBLICATION pub WITH (streaming = parallel);
});
$subscriber->wait_for_subscription_sync($publisher, 'sub');
$publisher->safe_psql(
	'postgres', q{
BEGIN;
INSERT INTO t_own_history SELECT id, v, sys_start, '2024-01-01 UTC' FROM t_own;
UPDATE t_own SET v = 'c', sys_start = '2024-01-01 UTC';
COMMIT;
INSERT INTO t_own VALUES (2, 'x', clock_timestamp() + interval '1 second');
});
$publisher->wait_for_catchup('sub');
is( $subscriber->safe_psql(
		'postgres', q{
SET timezone = 'UTC';
SELECT id, v, sys_start, sys_end FROM t_own FOR SYSTEM_TIME ALL WHERE id = 1 ORDER BY sys_start;
SELECT id, v, sys_start < clock_timestamp() FROM t_own WHERE id = 2;
SELECT count(*) FROM pg_check_versioning('t_own')}),
	q{1|a|2010-01-01 00:00:00+00|2020-01-01 00:00:00+00
1|b|2020-01-01 00:00:00+00|2024-01-01 00:00:00+00
1|c|2024-01-01 00:00:00+00|infinity
2|x|t
0},
	'history written by the application');

$offset = -s $subscriber->logfile;
$publisher->safe_psql('postgres',
	"INSERT INTO t_own VALUES (3, 'x', clock_timestamp() + interval '1 hour')");
$subscriber->wait_for_log(qr/ERROR: .* system time .* is in the future/,
	$offset);

$subscriber->stop('fast');
$publisher->stop('fast');

done_testing();
