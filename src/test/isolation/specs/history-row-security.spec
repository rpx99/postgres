# Row-level security for history tables that are read directly
#
# The policies are those of the versioned table.  Reading the history has to
# lock it, so that they can't change between planning and taking the snapshot.
# And a command that is started over must not use the old ones if they no longer
# apply.

setup
{
  CREATE ROLE regress_hrs_owner;
  CREATE ROLE regress_hrs_bypass BYPASSRLS;
  CREATE ROLE regress_hrs_user;
  CREATE TABLE target (id int, a date, b date, x int, PERIOD FOR p (a, b),
                       PRIMARY KEY (id, p WITHOUT OVERLAPS));
  INSERT INTO target VALUES (1, '2026-01-01', '2027-01-01', 10),
                            (2, '2026-01-01', '2027-01-01', 20);
  GRANT SELECT, UPDATE ON target TO regress_hrs_bypass, regress_hrs_user;
  CREATE TABLE secrets (id int PRIMARY KEY, secret int) WITH SYSTEM VERSIONING;
  INSERT INTO secrets VALUES (1, 100);
  ALTER TABLE secrets OWNER TO regress_hrs_owner;
  GRANT SELECT HISTORY ON secrets TO regress_hrs_bypass, regress_hrs_user;
  CREATE POLICY nobody ON secrets USING (false);
}

teardown
{
  DROP TABLE target, secrets;
  DROP ROLE regress_hrs_owner, regress_hrs_bypass, regress_hrs_user;
}

session s1
step s1rls	{ ALTER TABLE secrets ENABLE ROW LEVEL SECURITY; }
step s1b	{ BEGIN; }
step s1upd	{ UPDATE target FOR PORTION OF p FROM '2026-04-01' TO '2026-07-01' SET x = 25 WHERE id = 2; }
step s1role	{ ALTER ROLE regress_hrs_bypass NOBYPASSRLS; }
step s1secret	{ UPDATE secrets SET secret = 200; }
step s1c	{ COMMIT; }

session s2
setup		{ SET plan_cache_mode = force_generic_plan;
		  PREPARE q AS SELECT count(*) FROM secrets_history; }
step s2bypass	{ SET ROLE regress_hrs_bypass; }
step s2user	{ SET ROLE regress_hrs_user; }
step s2upd	{ UPDATE target SET x = COALESCE((SELECT max(secret) FROM secrets_history), -1) RETURNING id, x; }
step s2sel	{ SELECT count(*) FROM secrets_history; }
step s2exec	{ EXECUTE q; }
teardown	{ RESET ROLE; DEALLOCATE q; }

# The role loses BYPASSRLS while its command waits
permutation s1rls s1b s1upd s1role s1secret s2bypass s2upd s1c s2sel

# Row-level security is enabled in the meantime
permutation s1b s1upd s1rls s1secret s2user s2upd s1c s2sel

# Other ways to read the history
permutation s1b s1rls s1secret s2user s2sel s1c
permutation s2user s2exec s1b s1rls s1secret s2exec s1c
