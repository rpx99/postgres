# Starting a command over when its tables have got or lost partitions or
# children in the meantime
#
# ATTACH PARTITION, DETACH PARTITION CONCURRENTLY and INHERIT don't wait for the
# command, but its plan doesn't know about them.

setup
{
  CREATE TABLE pt (id int, a date, b date, x int, PERIOD FOR valid_at (a, b)) PARTITION BY RANGE (id);
  CREATE TABLE pt1 PARTITION OF pt FOR VALUES FROM (1) TO (10);
  CREATE TABLE pt2 PARTITION OF pt FOR VALUES FROM (10) TO (20);
  CREATE TABLE pt3 (LIKE pt INCLUDING ALL);
  INSERT INTO pt VALUES (1, '2020-01-01', '2030-01-01', 10), (15, '2020-01-01', '2030-01-01', 20);
  INSERT INTO pt3 VALUES (25, '2020-01-01', '2030-01-01', 30);
  CREATE TABLE lookup (f int);
  CREATE TABLE lookup1 (f int);
  INSERT INTO lookup VALUES (1);
  INSERT INTO lookup1 VALUES (100);
  CREATE TABLE empty (f int) PARTITION BY RANGE (f);
  CREATE TABLE empty1 (f int);
  INSERT INTO empty1 VALUES (1);
  CREATE FUNCTION wait_a_bit() RETURNS int STABLE LANGUAGE sql AS $$ SELECT 0 FROM pg_advisory_xact_lock_shared(4711) $$;
  CREATE FUNCTION add_one() RETURNS void LANGUAGE plpgsql AS $$ BEGIN UPDATE pt SET x = x + 1; END $$;
}
teardown
{
  DROP FUNCTION add_one, wait_a_bit;
  DROP TABLE IF EXISTS pt, pt2, pt3;
  DROP TABLE lookup, lookup1 CASCADE;
  DROP TABLE IF EXISTS empty, empty1;
}

session s1
step s1b	{ BEGIN; }
step s1upd	{ UPDATE pt SET x = 99 WHERE id = 1; }
step s1lock	{ SELECT id FROM pt WHERE id = 1 FOR UPDATE; }
step s1move	{ UPDATE pt SET id = 21, x = 99 WHERE id = 1; }
step s1c	{ COMMIT; }
step s1gate	{ SELECT FROM pg_advisory_lock(4711); }
step s1open	{ SELECT FROM pg_advisory_unlock(4711); }

session s2
step s2upd	{ UPDATE pt SET x = x + 1; }
step s2one	{ UPDATE pt SET x = x + 1 WHERE id = 1; }
step s2func	{ SELECT add_one(); }
step s2look	{ UPDATE pt SET x = x + (SELECT sum(f) FROM lookup) WHERE id = 1; }
step s2empty	{ UPDATE pt SET x = (SELECT count(*) FROM empty) WHERE id = 1; }
# The function is called when the command is planned, too
step s2plan	{ UPDATE pt SET x = x + 1 WHERE x >= wait_a_bit(); }
step s2prep	{ PREPARE p AS UPDATE pt SET x = x + 1; EXECUTE p; }
step s2exec	{ EXECUTE p; }

session s3
step s3attach	{ ALTER TABLE pt ATTACH PARTITION pt3 FOR VALUES FROM (20) TO (30); }
step s3detach	{ ALTER TABLE pt DETACH PARTITION pt2 CONCURRENTLY; }
step s3inherit	{ ALTER TABLE lookup1 INHERIT lookup; }
step s3move	{ UPDATE pt SET id = 22 WHERE id = 1; }
step s3empty	{ ALTER TABLE empty ATTACH PARTITION empty1 FOR VALUES FROM (1) TO (10); }
step show	{ SELECT 'pt' AS t, id, x FROM pt UNION ALL SELECT 'pt2', id, x FROM pt2 UNION ALL SELECT 'pt3', id, x FROM pt3 ORDER BY t, id; }

# Nothing has changed
permutation s1b s1upd s2upd s1c show

# A new partition, with a row in it, or with one that moves there
permutation s1b s1upd s2upd s3attach s1c show s2upd show
permutation s1b s1lock s2upd s3attach s1move s1c show
permutation s1b s1upd s2func s3attach s1c show
permutation s2prep s1b s1upd s2exec s3attach s1c show s2exec show

# That includes partitions that the command wouldn't look at
permutation s1b s1upd s2one s3attach s1c show

# A partition that is being detached
permutation s1b s1upd s2upd s3detach(s2upd) s1c show s2upd show

# A new child of a table that is only read
permutation s1b s1upd s2look s3inherit s1c show s2look show

# A partitioned table without any partitions gets its first one
permutation s1b s1upd s2empty s3empty s1c show s2empty show

# The partition is attached after the command was planned, but before it starts
permutation s1gate s2plan s3attach s3move s1open show s2plan show
