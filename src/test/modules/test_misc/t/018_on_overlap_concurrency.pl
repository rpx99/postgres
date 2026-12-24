
# Copyright (c) 2026, PostgreSQL Global Development Group

# Run random FOR PORTION OF and ON OVERLAP commands in several sessions, and
# check that the result is the one of some serial execution of those
# transactions that were successful.
#
# Each transaction runs one command, and records it together with its snapshot
# and the period that it has changed.  From that we derive which transaction
# must come before which other one.  Then we repeat them one by one in such an
# order, on another table, and compare the tables row by row.

use strict;
use warnings FATAL => 'all';
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('main');
$node->init;
$node->append_conf('postgresql.conf', 'fsync = off');
$node->append_conf('postgresql.conf', 'log_min_error_statement = panic');
$node->append_conf('postgresql.conf', 'log_min_messages = panic');
$node->start;

$node->safe_psql(
	'postgres', q{
CREATE TABLE fit (id int4range, valid_at int4range, val int,
				  PRIMARY KEY (id, valid_at WITHOUT OVERLAPS));
CREATE TABLE replay (LIKE fit INCLUDING ALL);
CREATE TABLE log (seq int GENERATED ALWAYS AS IDENTITY, op text, k int,
				  a int, b int, v int, xid xid8, snap pg_snapshot,
				  written int4multirange);

CREATE FUNCTION run(tab regclass, op text, k int, a int, b int, v int,
					logged bool) RETURNS void LANGUAGE plpgsql AS $$
DECLARE
  key int4range := int4range(k, k, '[]');
  cmd text;
BEGIN
  cmd := CASE op
	WHEN 'update' THEN
	  format('UPDATE %s FOR PORTION OF valid_at FROM %s TO %s SET val = %s WHERE id = %L',
			 tab, a, b, v, key)
	WHEN 'delete' THEN
	  format('DELETE FROM %s FOR PORTION OF valid_at FROM %s TO %s WHERE id = %L',
			 tab, a, b, key)
	WHEN 'until' THEN
	  format('UPDATE %s FOR PORTION OF valid_at FROM %s UNTIL CHANGED SET val = %s WHERE id = %L',
			 tab, a, v, key)
	ELSE
	  format('INSERT INTO %s VALUES (%L, int4range(%s, %s), %s) ON OVERLAP %s',
			 tab, key, a, b, v, op)
	END;
  IF logged THEN
	-- all in one command, so that there is only one snapshot
	EXECUTE format('WITH w AS (%s RETURNING valid_at)
					INSERT INTO log (op, k, a, b, v, xid, snap, written)
					SELECT $1, $2, $3, $4, $5, pg_current_xact_id(), pg_current_snapshot(),
						   coalesce(range_agg(valid_at), ''{}'')
					FROM w', cmd) USING op, k, a, b, v;
  ELSE
	EXECUTE cmd;
  END IF;
END $$;
});

# Is transaction $x included in the snapshot of transaction $y?
sub visible
{
	my ($x, $y) = @_;

	return 0 if $x->{xid} >= $y->{xmax};
	return !$y->{xip}->{ $x->{xid} };
}

# Do these two lists of [from, to) have any point in common?
sub overlap
{
	my ($x, $y) = @_;

	foreach my $p (@$x)
	{
		foreach my $q (@$y)
		{
			return 1 if $p->[0] < $q->[1] && $q->[0] < $p->[1];
		}
	}
	return 0;
}

# Must transaction $x come before transaction $y (of the same key)?
sub precedes
{
	my ($x, $y) = @_;

	return 1 if visible($x, $y);
	return 0 if visible($y, $x);

	# They ran concurrently.  If both have changed the same period, then one
	# has made room for the other one.
	if (overlap($x->{written}, $y->{written}))
	{
		return $x->{op} eq 'delete';
	}

	# If $y has changed something that $x would have been interested in, $x
	# must have come first.
	return overlap($x->{portion}, $y->{written});
}

sub run_test
{
	my ($isolation, @ops) = @_;

	$node->safe_psql(
		'postgres', q{
TRUNCATE fit, replay, log;
INSERT INTO fit SELECT int4range(k, k, '[]'), int4range(g, g + 10), 0
  FROM generate_series(1, 3) k, generate_series(1, 61, 20) g;
INSERT INTO replay TABLE fit;
});

	my $case = join(' ', map { "WHEN $_ THEN '$ops[$_]'" } 0 .. $#ops);
	$node->pgbench(
		'--no-vacuum --client=6 --jobs=2 --transactions=150 --continue-on-error',
		0,
		[qr{actually processed}],
		[],
		"$isolation: concurrent commands",
		{
			"overlap_$isolation" =>
			  "\\set op random(0, $#ops)
			   \\set k random(1, 3)
			   \\set a random(1, 80)
			   \\set len random(1, 15)
			   \\set v random(1, 1000000)
			   SELECT run('fit', CASE :op $case END, :k, :a, :a + :len, :v, true);"
		},
		'--protocol=simple');

	my @txns;
	foreach my $line (
		split /\n/,
		$node->safe_psql(
			'postgres', q{
SELECT seq, op, k, a, b, v, xid, pg_snapshot_xmin(snap), pg_snapshot_xmax(snap),
	   (SELECT string_agg(x::text, ',') FROM pg_snapshot_xip(snap) x),
	   (SELECT string_agg(lower(r) || '-' || upper(r), ',')
		FROM unnest(written * int4multirange(int4range(a, CASE WHEN op = 'until' THEN NULL ELSE b END))) r)
FROM log ORDER BY seq}))
	{
		my %t;
		my ($xip, $written);
		(   $t{seq}, $t{op}, $t{k}, $t{a}, $t{b}, $t{v}, $t{xid}, $t{xmin},
			$t{xmax}, $xip, $written) = split /\|/, $line, -1;
		$t{xip} = { map { $_ => 1 } split /,/, $xip };
		$t{written} = [ map { [ split /-/, $_ ] } split /,/, $written ];
		if ($t{op} eq 'until')
		{
			$t{portion} = [ [ $t{a}, $t{a} + 1 ], @{ $t{written} } ];
		}
		else
		{
			$t{portion} = [ [ $t{a}, $t{b} ] ];
		}
		push @txns, \%t;
	}

	# There must be conflicts, or else we don't test much, but not only.
	my $n = scalar(@txns);
	note "$isolation: $n of 900 transactions were successful";
	cmp_ok($n, '>', 100, "$isolation: enough transactions were successful");
	my $concurrent = 0;

	# Sort each key's transactions topologically.
	my @order;
	my $cycles = 0;
	foreach my $k (1 .. 3)
	{
		my @todo = grep { $_->{k} == $k } @txns;
		my (%pred, %succ);

		foreach my $i (0 .. $#todo)
		{
			$pred{$i} = 0;
			foreach my $j (0 .. $#todo)
			{
				next if $i == $j;
				$concurrent++
				  if $i < $j
				  && !visible($todo[$i], $todo[$j])
				  && !visible($todo[$j], $todo[$i]);
				next unless precedes($todo[$j], $todo[$i]);
				$pred{$i}++;
				push @{ $succ{$j} }, $i;
			}
		}
		my @ready = grep { $pred{$_} == 0 } 0 .. $#todo;
		my $done = 0;
		while (@ready)
		{
			my $i = shift @ready;
			push @order, $todo[$i];
			$done++;
			foreach my $j (@{ $succ{$i} })
			{
				push @ready, $j if --$pred{$j} == 0;
			}
		}
		$cycles++ if $done != @todo;
	}
	note "$isolation: $concurrent pairs of them were concurrent";
	is($cycles, 0, "$isolation: there is a serial order");

	# Repeat them in that order.
	my $script = join(
		"\n",
		map {
			"SELECT run('replay', '$_->{op}', $_->{k}, $_->{a}, $_->{b}, $_->{v}, false);"
		} @order);
	my ($ret, $stdout, $stderr) = $node->psql('postgres', $script);
	is($ret, 0, "$isolation: serial execution works") or diag $stderr;

	is( $node->safe_psql(
			'postgres', q{
SELECT 'fit', * FROM (TABLE fit EXCEPT TABLE replay)
UNION ALL
SELECT 'replay', * FROM (TABLE replay EXCEPT TABLE fit)
ORDER BY 2, 3, 1}),
		'',
		"$isolation: serial execution has the same result");

	# Don't rely on the constraint for this.
	is( $node->safe_psql(
			'postgres', q{
SET enable_indexscan = off;
SET enable_bitmapscan = off;
SELECT x, y FROM fit x JOIN fit y
  ON x.id = y.id AND x.valid_at && y.valid_at AND x.ctid < y.ctid}),
		'',
		"$isolation: nothing overlaps");
	return;
}

my @ops = ('update', 'delete', 'until', 'replace', 'error');

# FILL inserts nothing where it finds a row, but doesn't change or lock that
# row.  If another transaction deletes the row, and also would have deleted
# what FILL has inserted, but didn't see it, then no serial order explains the
# result.  As usual, only SERIALIZABLE prevents such an anomaly.
foreach my $isolation ('read committed', 'repeatable read', 'serializable')
{
	$node->append_conf('postgresql.conf',
		"default_transaction_isolation = '$isolation'");
	$node->reload;
	(my $name = $isolation) =~ s/ /_/;
	run_test($name, @ops, $isolation eq 'serializable' ? ('fill') : ());
}

$node->stop;
done_testing();
