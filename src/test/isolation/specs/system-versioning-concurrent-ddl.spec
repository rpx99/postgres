# System versioning: commands that change tables or the history while others
# write to them
#
# svvalid tells whether the history satisfies the keys of the table.  It must
# not claim that if it's wrong, no matter when the old versions were written.

setup
{
  CREATE TABLE t (id int PRIMARY KEY, code int, x text) WITH SYSTEM VERSIONING;
  INSERT INTO t VALUES (1, 10, 'a');

  CREATE TABLE pt (id int PRIMARY KEY, x text) PARTITION BY RANGE (id) WITH SYSTEM VERSIONING;
  CREATE TABLE pt1 PARTITION OF pt FOR VALUES FROM (1) TO (200) PARTITION BY RANGE (id);
  CREATE TABLE pt11 PARTITION OF pt1 FOR VALUES FROM (1) TO (100);
  CREATE TABLE pt12 PARTITION OF pt1 FOR VALUES FROM (100) TO (200);
  CREATE TABLE pt2 (id int PRIMARY KEY, x text) WITH SYSTEM VERSIONING;
  INSERT INTO pt VALUES (50, 'secret'), (150, 'other');
  INSERT INTO pt2 VALUES (1, 'old'), (250, 'new');
}
setup
{
  UPDATE pt SET x = 'changed';
}
teardown
{
  DROP TABLE IF EXISTS t, pt, pt11, pt2;
}

session s1
step b1			{ BEGIN; }
step lock1		{ LOCK TABLE t IN ROW EXCLUSIVE MODE; }
step erase1		{ ERASE FROM t WHERE id = 1; }
step analyze1	{ ANALYZE t; }
step pterase1	{ ERASE FROM pt WHERE id = 150; }
step ptins1		{ INSERT INTO pt VALUES (1, 'row'); }
step ptdel1		{ DELETE HISTORY FROM pt WHERE id = 50; }
step ptredact1	{ REDACT HISTORY pt (x) WHERE id = 50; }
step c1			{ COMMIT; }

session s2
step cic2		{ CREATE UNIQUE INDEX CONCURRENTLY t_code ON t (code); }
step erase2		{ ERASE FROM t WHERE x = 'a'; }
step ptold2		{ SELECT FROM pg_sleep(0.01); DELETE FROM pt2 WHERE id = 1; }
step attach2	{ ALTER TABLE pt ATTACH PARTITION pt2 FOR VALUES FROM (200) TO (300); }
step detach2	{ ALTER TABLE pt1 DETACH PARTITION pt11; }

session s3
step ins3		{ INSERT INTO t VALUES (2, 10, 'b'); }
step del3		{ SELECT FROM pg_sleep(0.01); DELETE FROM t WHERE id = 1; }
step valid3		{ SELECT svrelid::regclass, svvalid FROM pg_system_versioning WHERE svrelid::regclass::text IN ('t', 'pt') ORDER BY 1; }
step check3		{ SELECT problem FROM pg_check_versioning('t') UNION ALL SELECT problem FROM pg_check_versioning('pt'); }
step hist3		{ SELECT 'pt' AS t, id, x FROM pt_history UNION ALL SELECT 'pt11', id, x FROM pt11_history ORDER BY t, id; }
step stats3		{ SELECT count(*) FROM pg_stats WHERE tablename LIKE 't\_%' OR tablename = 't'; }

# The key is taken twice, and one of the rows goes away before the index is
# complete
permutation b1 lock1 cic2 ins3 del3 c1 valid3 check3
permutation b1 lock1 cic2 c1 ins3 del3 valid3 check3

# Neither waits for the other one forever
permutation b1 erase1 cic2 c1 valid3
permutation ptold2 b1 pterase1 attach2 c1 valid3

# The statistics must not have the value afterwards
permutation b1 analyze1 erase2 c1 stats3

# The new partition brings an old version whose key is just being inserted
permutation b1 ptins1 ptold2 attach2 c1 valid3 check3
permutation ptold2 b1 ptins1 c1 attach2 valid3 check3

# The partition takes only those old versions along that are left
permutation b1 ptdel1 detach2 c1 hist3
permutation b1 ptredact1 detach2 c1 hist3
