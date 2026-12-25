# Import of old versions into a system-versioned table
#
# An import compares each version with the others of the same row.  It must see
# all of them, whatever the isolation level is, and whoever comes first.

setup
{
  SET timezone = 'UTC';
  CREATE TABLE imp (id int PRIMARY KEY, v text) WITH SYSTEM VERSIONING;
  INSERT INTO imp (id, v, sys_start) OVERRIDING SYSTEM VALUE
    VALUES (1, 'a', '2020-01-01 UTC'), (2, 'a', '2020-01-01 UTC');
}

teardown
{
  DROP TABLE imp;
}

session s1
setup		{ SET timezone = 'UTC'; }
step rc1	{ BEGIN ISOLATION LEVEL READ COMMITTED; SELECT 1 AS x; }
step rr1	{ BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT count(*) FROM imp; }
step sr1	{ BEGIN ISOLATION LEVEL SERIALIZABLE; SELECT count(*) FROM imp; }
# doesn't overlap with anything
step old1	{ INSERT INTO imp (id, v, sys_start, sys_end) OVERRIDING SYSTEM VALUE
			  VALUES (1, 'o', '2010-01-01 UTC', '2015-01-01 UTC'); }
step over1	{ INSERT INTO imp (id, v, sys_start, sys_end) OVERRIDING SYSTEM VALUE
			  VALUES (3, 'o', '2010-01-01 UTC', '2021-01-01 UTC'); }
step c1		{ COMMIT; }

session s2
setup		{ SET timezone = 'UTC'; }
step rc2	{ BEGIN ISOLATION LEVEL READ COMMITTED; SELECT 1 AS x; }
step rr2	{ BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT count(*) FROM imp; }
step sr2	{ BEGIN ISOLATION LEVEL SERIALIZABLE; SELECT count(*) FROM imp; }
step upd2	{ UPDATE imp SET v = 'b' WHERE id = 1; }
step old2	{ INSERT INTO imp (id, v, sys_start, sys_end) OVERRIDING SYSTEM VALUE
			  VALUES (3, 'p', '2012-01-01 UTC', '2013-01-01 UTC'); }
step new2	{ INSERT INTO imp (id, v, sys_start) OVERRIDING SYSTEM VALUE
			  VALUES (3, 'p', '2012-01-01 UTC'); }
step c2		{ COMMIT; }

session s3
setup		{ SET timezone = 'UTC'; }
step check	{ SELECT * FROM pg_check_versioning('imp'); }
step show	{ SELECT id, v, sys_start < '2020-01-01 UTC' AS old, sys_end < 'infinity' AS ended
			  FROM imp FOR SYSTEM_TIME ALL ORDER BY id, sys_start; }

# import and ordinary change
permutation rc1 rc2 old1 upd2 c1 c2 check show
permutation rr1 rr2 old1 upd2 c1 c2 check show
permutation sr1 sr2 old1 upd2 c1 c2 check show
permutation rc1 rc2 upd2 old1 c2 c1 check show
permutation rr1 rr2 upd2 old1 c2 c1 check show
permutation sr1 sr2 upd2 old1 c2 c1 check show

# two imports of versions that overlap: the second one has to fail
permutation rc1 rc2 over1 old2 c1 c2 check show
permutation rr1 rr2 over1 old2 c1 c2 check show
permutation sr1 sr2 over1 old2 c1 c2 check show
permutation rc1 rc2 old2 over1 c2 c1 check show
permutation rr1 rr2 old2 over1 c2 c1 check show
permutation sr1 sr2 old2 over1 c2 c1 check show

# the same with a current version
permutation rc1 rc2 over1 new2 c1 c2 check show
permutation rr1 rr2 over1 new2 c1 c2 check show
permutation sr1 sr2 over1 new2 c1 c2 check show
permutation rc1 rc2 new2 over1 c2 c1 check show
permutation rr1 rr2 new2 over1 c2 c1 check show
permutation sr1 sr2 new2 over1 c2 c1 check show
