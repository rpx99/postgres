# Side effects of a command that is undone and started over
#
# See statement-undo.spec for the basic cases.  Here, something that isn't part
# of the changed rows would survive the undo, or the second attempt would work
# with something that has changed since the first one.

setup
{
  CREATE ROLE regress_undo_owner;
  CREATE ROLE regress_undo_user BYPASSRLS;

  CREATE TABLE p (
    id int NOT NULL, a date NOT NULL, b date NOT NULL, x int NOT NULL,
    PERIOD FOR valid_at (a, b),
    PRIMARY KEY (id, valid_at WITHOUT OVERLAPS)
  );
  INSERT INTO p VALUES (1, '2026-01-01', '2027-01-01', 10),
                       (2, '2026-01-01', '2027-01-01', 20);
  ALTER TABLE p OWNER TO regress_undo_owner;
  CREATE POLICY none ON p USING (false);
  GRANT SELECT, UPDATE ON p TO regress_undo_user;

  CREATE TABLE flag (active bool);
  INSERT INTO flag VALUES (true);
  CREATE TABLE audit (msg text);
  GRANT ALL ON flag, audit TO PUBLIC;

  CREATE FUNCTION set_setting() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN PERFORM set_config('undo.val', '42', true); RETURN NULL; END $$;
  CREATE FUNCTION take_locks() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      IF OLD.id = 1 THEN
        PERFORM pg_advisory_xact_lock(77777);
        LOCK TABLE audit;
      END IF;
      RETURN NEW;
    END $$;
  CREATE FUNCTION write_audit() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN INSERT INTO audit VALUES (NEW.id || ': ' || NEW.x); RETURN NEW; END $$;
  CREATE FUNCTION check_audit(int) RETURNS bool LANGUAGE plpgsql VOLATILE AS $$
    BEGIN PERFORM count(*) FROM audit; RETURN $1 > 0; END $$;
  CREATE FUNCTION domain_audit(int) RETURNS bool LANGUAGE plpgsql VOLATILE AS $$
    BEGIN INSERT INTO audit VALUES ('domain ' || $1); RETURN true; END $$;
  CREATE DOMAIN audited AS int CHECK (domain_audit(VALUE));
  CREATE FUNCTION inlined(int) RETURNS int LANGUAGE sql IMMUTABLE AS 'SELECT $1 + 1';

  CREATE TABLE adj (LIKE p INCLUDING ALL) WITH SYSTEM VERSIONING (TIME CONFLICT ADJUST);
  INSERT INTO adj (id, a, b, x) SELECT id, a, b, x FROM p;
  CREATE TABLE other (id int PRIMARY KEY) WITH SYSTEM VERSIONING;

  CREATE TABLE parts (LIKE p INCLUDING ALL) PARTITION BY RANGE (id);
  CREATE TABLE parts1 PARTITION OF parts FOR VALUES FROM (1) TO (10);
  INSERT INTO parts VALUES (1, '2026-01-01', '2026-06-01', 10),
                           (1, '2026-06-01', '2026-12-01', 20);
}

teardown
{
  DROP TABLE p, flag, audit, adj, other, parts;
  DROP DOMAIN audited;
  DROP FUNCTION domain_audit, set_setting, take_locks, write_audit, check_audit, inlined;
  DROP ROLE regress_undo_owner, regress_undo_user;
}

session s1
step s1b	{ BEGIN; }
step s1upd	{ UPDATE p FOR PORTION OF valid_at FROM '2026-04-01' TO '2026-07-01' SET x = 99 WHERE id = 2; }
step s1off	{ UPDATE flag SET active = false; }
step s1role	{ ALTER ROLE regress_undo_user NOBYPASSRLS; INSERT INTO p VALUES (3, '2026-01-01', '2027-01-01', 999); }
step s1func	{ CREATE OR REPLACE FUNCTION inlined(int) RETURNS int LANGUAGE sql IMMUTABLE AS 'SELECT $1 + 100'; }
step s1adj1	{ UPDATE adj SET x = 11 WHERE id = 1; }
step s1adj2	{ UPDATE adj FOR PORTION OF valid_at FROM '2026-04-01' TO '2026-07-01' SET x = 99 WHERE id = 2; }
step s1part	{ UPDATE parts SET x = 99 WHERE id = 1 AND a = '2026-06-01'; }
step s1gap	{ INSERT INTO parts VALUES (2, '2026-05-01', '2026-07-01', 88); }
step s1c	{ COMMIT; }
step s1stmt	{ CREATE TRIGGER t BEFORE UPDATE ON p FOR EACH STATEMENT EXECUTE FUNCTION set_setting(); }
step s1locks	{ CREATE TRIGGER t BEFORE UPDATE ON p FOR EACH ROW EXECUTE FUNCTION take_locks(); }
step s1rls	{ ALTER TABLE p ENABLE ROW LEVEL SECURITY; }
step s1ptrig	{ CREATE TRIGGER t BEFORE INSERT ON parts1 FOR EACH ROW EXECUTE FUNCTION write_audit(); }
step s1check	{ ALTER TABLE parts ADD CHECK (check_audit(x)); }
step s1domain	{ ALTER TABLE parts ALTER x TYPE audited; TRUNCATE audit; }

session s2
step s2b	{ BEGIN; }
step s2sub	{ UPDATE p SET x = (SELECT COALESCE(NULLIF(current_setting('undo.val', true), '')::int, -1)); }
step s2flag	{ UPDATE p SET x = x + 10 WHERE (SELECT active FROM flag); }
step s2role	{ SET ROLE regress_undo_user; }
step s2upd	{ UPDATE p SET x = x + 1 RETURNING id, x; }
step s2reset	{ RESET ROLE; }
step s2func	{ UPDATE p SET x = inlined(x); }
step s2other1	{ INSERT INTO other VALUES (1); }
step s2adj	{ SET LOCAL client_min_messages = error; UPDATE adj SET x = x + 10 WHERE id IN (1, 2) AND (SELECT active FROM flag); }
step s2other2	{ INSERT INTO other VALUES (2); }
step s2times	{ SELECT count(DISTINCT sys_start) FROM other; }
step s2repl	{ INSERT INTO parts VALUES (1, '2026-03-01', '2026-09-01', 50) ON OVERLAP REPLACE; }
step s2fill	{ INSERT INTO parts VALUES (2, '2026-01-01', '2026-12-01', 77) ON OVERLAP FILL; }
step s2c	{ COMMIT; }

session s3
step show	{ SELECT id, x, a, b FROM p ORDER BY id, a; }
step locks	{ SELECT locktype, mode FROM pg_locks
		  WHERE (locktype = 'advisory' AND objid = 77777) OR relation = 'audit'::regclass; }
step parts	{ SELECT id, x, a, b FROM parts ORDER BY id, a; }
step audit	{ SELECT msg FROM audit ORDER BY msg; }

# The BEFORE STATEMENT trigger has to come before the subquery is evaluated
permutation s1stmt s2sub show
permutation s1stmt s1b s1upd s2sub s1c show

# Locks taken by a trigger are released if the command starts over
permutation s1locks s1b s1upd s1off s2b s2flag s1c locks s2c

# The old plan must not be used with other policies, and other functions
permutation s1rls s1b s1upd s1role s2role s2upd s1c s2reset show
permutation s1b s1upd s1role s2role s2upd s1c s2reset show
permutation s1b s1upd s1func s2func s1c show

# The second attempt doesn't change anything, so there's no need for a later
# system time
permutation s2b s2other1 s1adj1 s1b s1adj2 s1off s2adj s1c s2other2 s2times s2c

# BEFORE ROW triggers of a partition, and functions in constraints
permutation s1ptrig s1b s1part s2repl s1c parts audit
permutation s1ptrig s1b s1gap s2fill s1c parts audit
permutation s1check s1b s1part s2repl s1c parts
permutation s1check s1b s1gap s2fill s1c parts
permutation s1domain s1b s1part s2repl s1c parts audit
