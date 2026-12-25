# Period clauses in FROM with concurrent changes
#
# A query for an old state reads the table and its history with a single
# snapshot, so it must see exactly one version of each row, no matter what
# is being moved to the history at the same time.  After a row lock, a period
# clause has to be checked again for the new version of the row.

setup
{
  CREATE TABLE ps (id int PRIMARY KEY, x int,
    sys_start timestamptz GENERATED ALWAYS AS ROW START,
    sys_end timestamptz GENERATED ALWAYS AS ROW END,
    PERIOD FOR SYSTEM_TIME (sys_start, sys_end)) WITH SYSTEM VERSIONING;
  CREATE TABLE pv (id int, valid_from date, valid_to date, x int,
    PERIOD FOR valid_time (valid_from, valid_to));
  CREATE TABLE target (id int, x int);
  CREATE TABLE times (t timestamptz);
  CREATE FUNCTION old() RETURNS timestamptz STABLE LANGUAGE sql AS 'SELECT t FROM times';
  INSERT INTO ps VALUES (1, 10), (2, 20);
  INSERT INTO pv VALUES (1, '2020-01-01', '2021-01-01', 1), (1, '2021-01-01', '2022-01-01', 2);
  INSERT INTO target VALUES (1, 0), (2, 0);
}
setup
{
  INSERT INTO times SELECT clock_timestamp();
}

teardown
{
  DROP TABLE ps, pv, target;
  DROP FUNCTION old;
  DROP TABLE times;
}

session s1
step rc1	{ BEGIN ISOLATION LEVEL READ COMMITTED; }
step rr1	{ BEGIN ISOLATION LEVEL REPEATABLE READ; }
step sr1	{ BEGIN ISOLATION LEVEL SERIALIZABLE; }
step now1	{ SELECT id, x FROM ps ORDER BY id; }
step old1	{ SELECT id, x FROM ps FOR SYSTEM_TIME AS OF old() ORDER BY id; }
step all1	{ SELECT id, x FROM ps FOR SYSTEM_TIME ALL ORDER BY id, x; }
step join1	{ UPDATE target t SET x = t.x + o.x FROM ps FOR SYSTEM_TIME AS OF old() o WHERE t.id = o.id; }
step target1	{ SELECT * FROM target ORDER BY id; }
step lock1	{ SELECT id, x, valid_from FROM pv FOR valid_time AS OF '2020-06-01' FOR UPDATE; }
step clip1	{ SELECT id, x, valid_from, valid_to FROM pv FOR PORTION OF valid_time FROM '2020-06-01' TO '2021-06-01' ORDER BY valid_from FOR UPDATE; }
step c1		{ COMMIT; }

session s2
step b2		{ BEGIN; }
step upd2	{ UPDATE ps SET x = x + 1; }
step del2	{ DELETE FROM ps WHERE id = 2; }
step tgt2	{ UPDATE target SET x = 100 WHERE id = 1; }
step move2	{ UPDATE pv SET valid_from = '2020-08-01' WHERE valid_from = '2020-01-01'; }
step other2	{ UPDATE pv SET x = 7 WHERE valid_from = '2020-01-01'; }
step c2		{ COMMIT; }

# the state at an old time is the same before, during and after the change
permutation rc1 old1 b2 upd2 old1 c2 old1 all1 c1
permutation rr1 old1 b2 upd2 old1 c2 old1 all1 c1 all1
permutation sr1 old1 b2 upd2 old1 c2 old1 all1 c1 all1
permutation rr1 now1 b2 upd2 del2 c2 old1 all1 c1 old1 all1
permutation b2 upd2 del2 rc1 old1 c2 old1 c1
permutation b2 upd2 del2 rr1 old1 c2 old1 c1
permutation b2 upd2 del2 sr1 old1 c2 old1 c1

# the other table of a join has to be rechecked after waiting for a lock
permutation rc1 b2 tgt2 join1 c2 target1 c1
permutation rc1 b2 tgt2 upd2 join1 c2 target1 c1
permutation rr1 b2 tgt2 join1 c2 c1
permutation sr1 b2 tgt2 join1 c2 c1
permutation rc1 join1 b2 tgt2 c1 c2 target1

# the changed row isn't valid at that time anymore, or it still is
permutation rc1 b2 move2 lock1 c2 c1
permutation rc1 b2 other2 lock1 c2 c1
permutation rr1 b2 move2 lock1 c2 c1
permutation sr1 b2 move2 lock1 c2 c1
permutation rc1 lock1 b2 move2 c1 c2
permutation rc1 b2 move2 clip1 c2 c1
permutation rc1 b2 other2 clip1 c2 c1
