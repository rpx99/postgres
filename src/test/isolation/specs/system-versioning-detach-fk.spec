# Foreign keys that reference a partition of a system-versioned table
#
# The check for time conflicts looks at the history.  When the partition is
# detached, it gets a history table of its own, so a session that has checked
# the foreign key before must not go on with the old one.

setup
{
  CREATE TABLE pk (id int PRIMARY KEY, x text) PARTITION BY RANGE (id)
    WITH SYSTEM VERSIONING (TIME CONFLICT ADJUST);
  CREATE TABLE pk1 PARTITION OF pk FOR VALUES FROM (1) TO (100);
  CREATE TABLE pk2 PARTITION OF pk FOR VALUES FROM (100) TO (200);
  CREATE TABLE fk (id int PRIMARY KEY,
    pid int REFERENCES pk1 (id) DEFERRABLE INITIALLY DEFERRED) WITH SYSTEM VERSIONING;
  INSERT INTO pk VALUES (1), (2), (3);
  INSERT INTO fk VALUES (10, 1), (20, 2);
}
teardown
{
  DROP TABLE fk, pk, pk1;
}

session s1
setup			{ SET client_min_messages = error; }
step b1			{ BEGIN; }
step touch1		{ INSERT INTO pk1 VALUES (90); }
step upd1		{ UPDATE pk1 SET x = 's1' WHERE id = 3; }
step del1		{ DELETE FROM pk1 WHERE id = 1; }
step deltwo1	{ DELETE FROM pk1 WHERE id = 2; }
step c1			{ COMMIT; }

session s2
setup			{ SET client_min_messages = error; }
step fkdel2		{ DELETE FROM fk WHERE id = 10; }
step upd2		{ SELECT FROM pg_sleep(0.01); UPDATE pk1 SET x = 's2' WHERE id = 3; }
step detach2	{
  ALTER TABLE pk DETACH PARTITION pk1;
  CREATE TABLE pk1new PARTITION OF pk FOR VALUES FROM (1) TO (100);
}
step ins2		{ INSERT INTO pk VALUES (2, 'new'); }
step fkdeltwo2	{ SELECT FROM pg_sleep(0.01); DELETE FROM fk WHERE id = 20; }
step deltwo2	{ SELECT FROM pg_sleep(0.01); UPDATE pk1 SET x = 's2' WHERE id = 3; DELETE FROM pk WHERE id = 2; }
step orphans2	{
  SELECT count(*) FROM fk_history f JOIN pk1_history p ON f.pid = p.id
    WHERE f.sys_end > p.sys_end;
}

# The first transaction makes the plan.  The second one deletes a row that the
# other session has referenced for longer.
permutation fkdel2 b1 touch1 upd2 upd1 del1 c1 detach2 ins2 b1 deltwo1 fkdeltwo2 deltwo2 upd1 c1 orphans2
