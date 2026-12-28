# Finding overlapping rows with the B-tree index of a WITHOUT OVERLAPS key.
#
# The search for conflicts of a new row stops at the first row that ends before
# the new one begins, unless another transaction is just changing that.

setup
{
  CREATE TABLE pk (id int, d1 date, d2 date, x text, PERIOD FOR p (d1, d2),
    PRIMARY KEY (id, p WITHOUT OVERLAPS));
  CREATE TABLE pkd (id int, d1 date, d2 date, x text, PERIOD FOR p (d1, d2),
    PRIMARY KEY (id, p WITHOUT OVERLAPS) DEFERRABLE INITIALLY DEFERRED);
  INSERT INTO pk VALUES (1, '2020-02-01', '2020-03-01', 'old');
  INSERT INTO pkd VALUES (1, '2020-02-01', '2020-03-01', 'old');
}

teardown
{
  DROP TABLE pk, pkd;
}

session s1
setup		{ BEGIN; }
step del1	{ DELETE FROM pk WHERE x = 'old'; }
step ins1	{ INSERT INTO pk VALUES (1, '2020-01-01', '2020-12-01', 's1'); }
step gone1	{ DELETE FROM pk WHERE x = 's1'; }
step ddel1	{ DELETE FROM pkd WHERE x = 'old'; }
step dins1	{ INSERT INTO pkd VALUES (1, '2020-01-01', '2020-12-01', 's1'); }
step dgone1	{ DELETE FROM pkd WHERE x = 's1'; }
step c1		{ COMMIT; }
step r1		{ ROLLBACK; }

session s2
setup		{ BEGIN; }
step ins2	{ INSERT INTO pk VALUES (1, '2020-06-01', '2020-07-01', 's2'); }
step rep2	{ INSERT INTO pk VALUES (1, '2020-06-01', '2020-07-01', 's2') ON OVERLAP REPLACE; }
step dins2	{ INSERT INTO pkd VALUES (1, '2020-06-01', '2020-07-01', 's2'); }
step c2		{ COMMIT; }

session s3
step show	{ SELECT 'pk' AS t, x, d1, d2 FROM pk UNION ALL SELECT 'pkd', x, d1, d2 FROM pkd ORDER BY t, d1; }

# the row that hides s1's new one is being deleted
permutation del1 ins1 ins2 c1 c2 show
permutation del1 ins1 ins2 r1 c2 show
permutation del1 ins1 gone1 ins2 c1 c2 show
permutation del1 ins2 ins1 c2 c1 show
permutation del1 ins1 rep2 c1 c2 show
permutation del1 ins1 rep2 r1 c2 show

# With deferred checks, s1's new row violates the key for a while.
permutation dins1 dins2 ddel1 c2 c1 show
permutation dins1 dins2 ddel1 c1 c2 show
permutation dins1 dins2 c2 c1 show
permutation dins1 dins2 dgone1 c2 c1 show
permutation ddel1 dins1 dins2 c2 c1 show
permutation ddel1 dins1 dins2 c1 c2 show
