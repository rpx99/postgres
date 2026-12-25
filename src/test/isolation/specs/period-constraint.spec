# Constraints on periods and concurrent changes: referential actions, keys that
# are checked at the end of the statement, and WITHOUT GAPS.

setup
{
  CREATE TABLE parent (id int4range, d1 date, d2 date, PERIOD FOR p (d1, d2),
    PRIMARY KEY (id, p WITHOUT OVERLAPS));
  CREATE TABLE child (id int4range, d1 date, d2 date, v text, PERIOD FOR p (d1, d2),
    FOREIGN KEY (id, PERIOD p) REFERENCES parent (id, PERIOD p) ON DELETE CASCADE ON UPDATE CASCADE);
  INSERT INTO parent VALUES ('[1,1]', '2020-01-01', '2020-07-01'), ('[1,1]', '2020-07-01', '2021-01-01');
  INSERT INTO child VALUES ('[1,1]', '2020-02-01', '2020-11-01', 'old');
  CREATE TABLE chain (id int4range, d1 date, d2 date, PERIOD FOR p (d1, d2),
    CONSTRAINT chain_pk PRIMARY KEY (id, p WITHOUT OVERLAPS WITHOUT GAPS));
  INSERT INTO chain VALUES ('[1,1]', '2020-01-01', '2020-02-01'), ('[1,1]', '2020-02-01', '2020-03-01');
}

teardown
{
  DROP TABLE child, parent, chain;
}

session s1
# In case of a deadlock, s1 is the second one to wait, so it always notices.
setup		{ SET deadlock_timeout = '10ms'; }
step rc1	{ BEGIN ISOLATION LEVEL READ COMMITTED; SELECT 1 AS x; }
step rr1	{ BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT 1 AS x; }
step sr1	{ BEGIN ISOLATION LEVEL SERIALIZABLE; SELECT 1 AS x; }
step del1	{ DELETE FROM parent FOR PORTION OF p FROM '2020-03-01' TO '2020-05-01'; }
step key1	{ UPDATE parent FOR PORTION OF p FROM '2020-03-01' TO '2020-05-01' SET id = '[2,2]'; }
step half1	{ DELETE FROM parent WHERE d1 = '2020-01-01'; }
step ov1	{ INSERT INTO parent VALUES ('[5,5]', '2020-01-01', '2020-07-01'); }
step gdel1	{ DELETE FROM chain WHERE d1 = '2020-02-01'; }
step gins1	{ INSERT INTO chain VALUES ('[2,2]', '2020-01-01', '2020-02-01'); }
step c1		{ COMMIT; }
step r1		{ ROLLBACK; }

session s2
setup		{ SET deadlock_timeout = '100s'; }
step rc2	{ BEGIN ISOLATION LEVEL READ COMMITTED; SELECT 1 AS x; }
step rr2	{ BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT 1 AS x; }
step sr2	{ BEGIN ISOLATION LEVEL SERIALIZABLE; SELECT 1 AS x; }
step ins2	{ INSERT INTO child VALUES ('[1,1]', '2020-04-01', '2020-06-01', 'new'); }
step upd2	{ UPDATE child SET v = 'changed'; }
step half2	{ DELETE FROM parent WHERE d1 = '2020-07-01'; }
step ov2	{ INSERT INTO parent VALUES ('[5,5]', '2020-06-01', '2020-08-01'); }
step gins2	{ INSERT INTO chain VALUES ('[1,1]', '2020-03-01', '2020-04-01'); }
step gnew2	{ INSERT INTO chain VALUES ('[2,2]', '2020-03-01', '2020-04-01'); }
step c2		{ COMMIT; }
step n2		{ }

session s3
step show	{ SELECT 'parent' AS t, id, p, NULL AS v FROM parent UNION ALL SELECT 'child', id, p, v FROM child
			  UNION ALL SELECT 'chain', id, p, NULL FROM chain ORDER BY t, id, p, v; }

# a referencing row is inserted while the referenced one is changed (del1)
permutation rc1 rc2 del1 ins2 c1 c2 show
permutation rc1 rc2 ins2 del1 c2 c1 show
permutation rc1 rc2 ins2 c2 del1 c1 show
permutation rc1 rc2 del1 ins2 r1 c2 show
permutation rr1 rr2 del1 ins2 c1 c2 show
permutation rr1 rr2 ins2 del1 c2 c1 show
permutation rr1 rr2 ins2 c2 del1 c1 show
permutation rr1 rr2 del1 ins2 r1 c2 show
permutation sr1 sr2 del1 ins2 c1 c2 show
permutation sr1 sr2 ins2 del1 c2 c1 show
permutation sr1 sr2 ins2 c2 del1 c1 show
permutation sr1 sr2 del1 ins2 r1 c2 show

# a referencing row is changed at the same time (del1)
permutation rc1 rc2 del1 upd2 c1 c2 show
permutation rc1 rc2 upd2 del1 c2 c1 show
permutation rc1 rc2 upd2 c2 del1 c1 show
permutation rr1 rr2 del1 upd2 c1 c2 show
permutation rr1 rr2 upd2 del1 c2 c1 show
permutation rr1 rr2 upd2 c2 del1 c1 show
permutation sr1 sr2 del1 upd2 c1 c2 show
permutation sr1 sr2 upd2 del1 c2 c1 show
permutation sr1 sr2 upd2 c2 del1 c1 show

# a referencing row is inserted while the referenced one is changed (key1)
permutation rc1 rc2 key1 ins2 c1 c2 show
permutation rc1 rc2 ins2 key1 c2 c1 show
permutation rc1 rc2 ins2 c2 key1 c1 show
permutation rc1 rc2 key1 ins2 r1 c2 show
permutation rr1 rr2 key1 ins2 c1 c2 show
permutation rr1 rr2 ins2 key1 c2 c1 show
permutation rr1 rr2 ins2 c2 key1 c1 show
permutation rr1 rr2 key1 ins2 r1 c2 show
permutation sr1 sr2 key1 ins2 c1 c2 show
permutation sr1 sr2 ins2 key1 c2 c1 show
permutation sr1 sr2 ins2 c2 key1 c1 show
permutation sr1 sr2 key1 ins2 r1 c2 show

# a referencing row is changed at the same time (key1)
permutation rc1 rc2 key1 upd2 c1 c2 show
permutation rc1 rc2 upd2 key1 c2 c1 show
permutation rc1 rc2 upd2 c2 key1 c1 show
permutation rr1 rr2 key1 upd2 c1 c2 show
permutation rr1 rr2 upd2 key1 c2 c1 show
permutation rr1 rr2 upd2 c2 key1 c1 show
permutation sr1 sr2 key1 upd2 c1 c2 show
permutation sr1 sr2 upd2 key1 c2 c1 show
permutation sr1 sr2 upd2 c2 key1 c1 show

# two actions change the same referencing row
permutation rc1 rc2 half1 half2 c1 c2 show
permutation rc1 rc2 half2 half1 c2 c1 show
permutation rc1 rc2 half1 half2 r1 c2 show
permutation rr1 rr2 half1 half2 c1 c2 show
permutation rr1 rr2 half2 half1 c2 c1 show
permutation rr1 rr2 half1 half2 r1 c2 show
permutation sr1 sr2 half1 half2 c1 c2 show
permutation sr1 sr2 half2 half1 c2 c1 show
permutation sr1 sr2 half1 half2 r1 c2 show

# overlapping rows
permutation rc1 rc2 ov1 ov2 c1 c2 show
permutation rc1 rc2 ov2 ov1 c2 c1 show
permutation rc1 rc2 ov1 ov2 r1 c2 show
permutation rr1 rr2 ov1 ov2 c1 c2 show
permutation rr1 rr2 ov2 ov1 c2 c1 show
permutation rr1 rr2 ov1 ov2 r1 c2 show
permutation sr1 sr2 ov1 ov2 c1 c2 show
permutation sr1 sr2 ov2 ov1 c2 c1 show
permutation sr1 sr2 ov1 ov2 r1 c2 show

# One transaction shortens a chain, the other one extends it.  If both commit,
# they wait for each other; the markers and the empty step n2 make sure that
# s1's error is always reported first.
permutation rc1 rc2 gdel1 gins2 c2(c1) c1(*) n2 show
permutation rc1 rc2 gins2 c2 gdel1 c1 show
permutation rc1 rc2 gdel1 gins2 c2 r1 show
permutation rr1 rr2 gdel1 gins2 c2(c1) c1(*) n2 show
permutation rr1 rr2 gins2 c2 gdel1 c1 show
permutation rr1 rr2 gdel1 gins2 c2 r1 show
permutation sr1 sr2 gdel1 gins2 c2(c1) c1(*) n2 show
permutation sr1 sr2 gins2 c2 gdel1 c1 show
permutation sr1 sr2 gdel1 gins2 c2 r1 show

# two rows for a new key, with a gap between them
permutation rc1 rc2 gins1 gnew2 c2(c1) c1(*) n2 show
permutation rc1 rc2 gnew2 gins1 c2(c1) c1(*) n2 show
permutation rc1 rc2 gins1 gnew2 c2 r1 show
permutation rr1 rr2 gins1 gnew2 c2(c1) c1(*) n2 show
permutation rr1 rr2 gnew2 gins1 c2(c1) c1(*) n2 show
permutation rr1 rr2 gins1 gnew2 c2 r1 show
permutation sr1 sr2 gins1 gnew2 c2(c1) c1(*) n2 show
permutation sr1 sr2 gnew2 gins1 c2(c1) c1(*) n2 show
permutation sr1 sr2 gins1 gnew2 c2 r1 show
