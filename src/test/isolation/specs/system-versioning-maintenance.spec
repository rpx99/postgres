# Partitioned history tables, their maintenance, and concurrent transactions
#
# The names of the partitions depend on the date, so this shows only whether a
# row is in the default partition.

setup
{
    -- nobody has taken care of this one for a long time
    CREATE TABLE p_old (id int, x text, sys_start timestamptz NOT NULL,
      sys_end timestamptz NOT NULL) PARTITION BY RANGE (sys_end);
    CREATE TABLE p_default PARTITION OF p_old DEFAULT;
    CREATE TABLE p_2010 PARTITION OF p_old
      FOR VALUES FROM ('2010-01-01 UTC') TO ('2011-01-01 UTC');
    INSERT INTO p_old VALUES (1, 'old', '2009-01-01', '2010-06-01');
    CREATE TABLE p (id int PRIMARY KEY, x text);
    INSERT INTO p VALUES (1, 'a'), (2, 'a');
}
setup
{
    ALTER TABLE p SET SYSTEM VERSIONING (HISTORY TABLE p_old,
      HISTORY FROM '2009-01-01',
      HISTORY PARTITION BY SYSTEM_TIME INTERVAL '1 year');
    CREATE VIEW v AS SELECT id, x, tableoid = 'p_default'::regclass AS in_default
      FROM p_old ORDER BY id, sys_end;
}

teardown
{
    DROP VIEW v;
    DROP TABLE p;
}

session s1
step b1		{ BEGIN; }
step b1rr	{ BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT 1; }
step b1ser	{ BEGIN ISOLATION LEVEL SERIALIZABLE; SELECT 1; }
step w1		{ UPDATE p SET x = x || ' s1' WHERE id = 1; }
step r1		{ SELECT x FROM p_old WHERE id = 1 ORDER BY sys_end; }
step d1		{ DELETE HISTORY FROM p BEFORE SYSTEM_TIME '2011-01-01 UTC'; }
step q1		{ SELECT x FROM p FOR SYSTEM_TIME AS OF '2010-03-01 UTC' WHERE id = 1; }
step alt1	{ ALTER TABLE p ADD COLUMN y int; }
step c1		{ COMMIT; }

session s2
step b2		{ BEGIN; }
step m2		{ SELECT pg_maintain_history('p'); }
step d2		{ DELETE HISTORY FROM p BEFORE SYSTEM_TIME '2011-01-01 UTC'; }
step dr2	{ DELETE HISTORY FROM p WHERE sys_end < '2011-01-01 UTC'; }
step p2		{ SELECT count(*) FROM pg_class WHERE relname = 'p_2010'; }
step s2		{ SELECT pg_relation_size('p_2010') > 0 AS used; }
step c2		{ COMMIT; }
step a2		{ ROLLBACK; }

session s3
step w3		{ UPDATE p SET x = x || ' s3' WHERE id = 2; }
step m3		{ SELECT pg_maintain_history('p'); }
step show	{ SELECT * FROM v; }
step ready	{ SELECT count(*) FROM pg_inherits WHERE inhparent = 'p_old'::regclass; }

# rows go to the default partition while there is no other
permutation w1 w3 show m2 show w1 show

# the maintenance waits for those who write, and moves their rows
permutation b1 w1 m2 c1 show
permutation b1rr w1 m2 c1 show
permutation b1ser w1 m2 c1 show

# and the other way round
permutation b2 m2 w3 c2 show
permutation b2 m2 w3 a2 show
permutation b1rr w3 b2 m2 w1 c2 c1 show
permutation b1ser w3 b2 m2 w1 c2 c1 show

# only one maintenance at a time
permutation b2 m2 m3 c2 ready
permutation b2 m2 m3 a2 ready

# a snapshot from before still finds the rows that were moved
permutation w1 b1rr m2 r1 c1 show

# DELETE HISTORY empties a whole partition, unless others use it
permutation b2 d2 s2 c2 show
permutation b1 r1 b2 d2 s2 c2 r1 c1
permutation b1rr r1 b2 d2 s2 c2 r1 c1
permutation b1ser d1 s2 c1 show
# both at the same time
permutation b1 d1 d2 c1 show
permutation b1 d1 m2 c1 show
permutation b2 m2 d1 c2 show

# an emptied partition stays as long as somebody can see its rows
permutation m2 b1rr dr2 m2 p2 q1 c1

# who has changed the table can still alter it while the maintenance waits
permutation b1 w1 m2 alt1 c1 show
