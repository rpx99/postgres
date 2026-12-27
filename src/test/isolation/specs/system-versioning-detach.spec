# DETACH PARTITION and concurrent changes of other partitions
#
# If the partition had REPLICA IDENTITY FULL, the history of the others doesn't
# need that any more.  Changing it mustn't lead to a deadlock.

setup
{
  CREATE TABLE d (a int, b int, x text, PRIMARY KEY (a, b))
    PARTITION BY LIST (a) WITH SYSTEM VERSIONING;
  CREATE TABLE d1 PARTITION OF d FOR VALUES IN (1) PARTITION BY LIST (b);
  CREATE TABLE d11 PARTITION OF d1 FOR VALUES IN (1);
  CREATE TABLE d12 PARTITION OF d1 FOR VALUES IN (2);
  CREATE TABLE d2 PARTITION OF d FOR VALUES IN (2);
  ALTER TABLE d11 REPLICA IDENTITY FULL;
  INSERT INTO d VALUES (1, 1, 'a'), (1, 2, 'b'), (2, 1, 'c');
}

teardown
{
  DROP TABLE d, d11;
}

session s1
step b1			{ BEGIN; }
step upd1		{ UPDATE d2 SET x = 'd'; }
step sel1		{ SELECT count(*) FROM d; }
step c1			{ COMMIT; }

session s2
step detach2	{ ALTER TABLE d1 DETACH PARTITION d11; }
step identity	{ SELECT relname, relreplident FROM pg_class WHERE relname IN ('d_history', 'd11_history') ORDER BY relname; }

permutation b1 upd1 detach2 sel1 c1 identity
permutation b1 upd1 sel1 c1 detach2 identity
