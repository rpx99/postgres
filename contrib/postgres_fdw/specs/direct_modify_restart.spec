# A command on a table with a period is started over after a concurrent change,
# but not if it has changed something on a foreign server.  With direct
# modification, that can be the case even if no changed row was reported.

setup
{
  DO $d$
    BEGIN
      EXECUTE $$CREATE SERVER loopback FOREIGN DATA WRAPPER postgres_fdw
        OPTIONS (dbname '$$||current_database()||$$',
                 port '$$||current_setting('port')||$$')$$;
    END;
  $d$;
  CREATE USER MAPPING FOR PUBLIC SERVER loopback;

  CREATE TABLE audit (id int);
  CREATE TABLE remote (id int NOT NULL, a date NOT NULL, b date NOT NULL, x int NOT NULL);
  INSERT INTO remote VALUES (1, '2026-01-01', '2027-01-01', 100);
  CREATE FUNCTION skip_row() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN INSERT INTO public.audit VALUES (OLD.id); RETURN NULL; END $$;
  CREATE TRIGGER t BEFORE UPDATE ON remote FOR EACH ROW EXECUTE FUNCTION skip_row();

  CREATE TABLE parent (id int NOT NULL, a date NOT NULL, b date NOT NULL, x int NOT NULL);
  CREATE FOREIGN TABLE child_foreign () INHERITS (parent)
    SERVER loopback OPTIONS (table_name 'remote');
  CREATE TABLE child_local (PERIOD FOR valid_at (a, b)) INHERITS (parent);
  INSERT INTO child_local (id, a, b, x) VALUES (11, '2026-01-01', '2027-01-01', 10);
}

teardown
{
  DROP TABLE parent, remote, audit CASCADE;
  DROP FUNCTION skip_row;
  DROP SERVER loopback CASCADE;
}

session s1
step s1b	{ BEGIN; }
step s1upd	{ UPDATE child_local FOR PORTION OF valid_at FROM '2026-04-01' TO '2026-07-01' SET x = 50; }
step s1c	{ COMMIT; }

session s2
step s2plan	{ EXPLAIN (COSTS OFF) UPDATE parent SET x = x + 10; }
step s2upd	{ UPDATE parent SET x = x + 10; }
step show	{ SELECT id, x, a, b FROM child_local ORDER BY id, a; }
step audit	{ SELECT * FROM audit; }

permutation s2plan s1b s1upd s2upd s1c show audit
permutation s2upd show audit
