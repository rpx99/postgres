# When the system time of a transaction is fixed, and when it's adjusted
#
# The system time can be taken anew as long as nobody has made use of it.  With
# TIME CONFLICT ADJUST, it must not be adjusted for a command that changes
# nothing.

setup
{
  CREATE TABLE t (id int PRIMARY KEY, a date NOT NULL, b date NOT NULL, x text, PERIOD FOR p (a, b)) WITH SYSTEM VERSIONING;
  INSERT INTO t VALUES (1, '2020-01-01', '2030-01-01', ''), (2, '2020-01-01', '2030-01-01', '');
  CREATE TABLE adj (id int, a date, b date, x int, PERIOD FOR p (a, b), PRIMARY KEY (id, p WITHOUT OVERLAPS)) WITH SYSTEM VERSIONING (TIME CONFLICT ADJUST);
  INSERT INTO adj VALUES (1, '2020-01-01', '2030-01-01', 10), (2, '2020-01-01', '2030-01-01', 10);
  CREATE TABLE uniq (id int PRIMARY KEY, code text UNIQUE) WITH SYSTEM VERSIONING (TIME CONFLICT ADJUST);
  INSERT INTO uniq VALUES (1, 'A'), (2, 'B');
  CREATE TABLE part (id int, x int) PARTITION BY RANGE (id) WITH SYSTEM VERSIONING (TIME CONFLICT ADJUST);
  CREATE TABLE part1 PARTITION OF part FOR VALUES FROM (1) TO (10);
  INSERT INTO part VALUES (1, 10);
  CREATE TABLE rep (id int, a date, b date, x int, PERIOD FOR p (a, b), PRIMARY KEY (id, p WITHOUT OVERLAPS)) WITH SYSTEM VERSIONING (TIME CONFLICT ADJUST);
  INSERT INTO rep VALUES (1, '2020-01-01', '2021-01-01', 10);
  CREATE TABLE repsrc (id int, x int);
  INSERT INTO repsrc VALUES (1, 50);
  CREATE TABLE late (id int PRIMARY KEY, a date NOT NULL, b date NOT NULL, x int, PERIOD FOR p (a, b)) WITH SYSTEM VERSIONING;
  INSERT INTO late VALUES (1, '2020-01-01', '2021-01-01', 10), (2, '2020-01-01', '2021-01-01', 20);
  CREATE TABLE gate (id int);
  INSERT INTO gate VALUES (1);
  CREATE FUNCTION skip() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RETURN NULL; END $$;
}
teardown
{
  DROP TABLE t, adj, uniq, part, rep, repsrc, late, gate;
  DROP FUNCTION skip;
}

session s1
step s1b	{ BEGIN; }
step s1del	{ DELETE FROM t WHERE id = 2; }
step s1del1	{ DELETE FROM t WHERE id = 1; }
step s1lock	{ SELECT id FROM t WHERE id = 1 FOR UPDATE; }
step s1upd	{ UPDATE t SET x = 's1' WHERE id = 1; }
step s1adj	{ UPDATE adj SET x = 20 WHERE id = 1; }
step s1adjdel	{ DELETE FROM adj WHERE id = 1; }
step s1uniq	{ DELETE FROM uniq WHERE id = 2; }
step s1part	{ DELETE FROM part WHERE id = 1; }
step s1trig	{ CREATE TRIGGER t BEFORE DELETE ON part1 FOR EACH ROW EXECUTE FUNCTION skip(); }
step s1rep	{ UPDATE rep SET x = 20 WHERE id = 1; }
step s1repdel	{ DELETE FROM rep; DELETE FROM repsrc; }
step s1late2	{ DELETE FROM late WHERE id = 2; }
step s1late1	{ DELETE FROM late WHERE id = 1; }
step s1c	{ COMMIT; }

session s2
setup		{ SET client_min_messages = error; SELECT set_config('my.time', '', false); }
step s2b	{ BEGIN; }
# This waits for s1del, and then does nothing
step s2none	{ UPDATE t SET x = 's2' WHERE id = 2; }
# Look at the system time only in the first attempt
step s2time	{
  UPDATE t SET x = CASE WHEN current_setting('my.time') = ''
      THEN set_config('my.time', pg_system_time()::text, false) ELSE 'again' END
    WHERE id = 1;
}
step s2upd	{ UPDATE t SET x = x || '+s2' WHERE id = 1; }
step s2ins	{ INSERT INTO t VALUES (1, '2020-01-01', '2030-01-01', 's2'); }
step s2key	{ UPDATE t SET id = 1 WHERE id = 3; }
step s2ins3	{ INSERT INTO t VALUES (3, '2020-01-01', '2030-01-01', 's2'); }
step s2fix	{ INSERT INTO uniq VALUES (99, 'Z'); }
step s2adj	{ UPDATE adj SET x = x + 1 WHERE id = 1; }
step s2adjdel	{ DELETE FROM adj WHERE id = 1; }
step s2nothing	{ INSERT INTO uniq VALUES (1, 'B') ON CONFLICT (id) DO NOTHING; }
step s2conflict	{ INSERT INTO uniq VALUES (3, 'B') ON CONFLICT (id) DO NOTHING; }
step s2move	{ UPDATE part SET id = 99; }
step s2rep	{ INSERT INTO rep SELECT id, '2020-01-01', '2021-01-01', x FROM repsrc ON OVERLAP REPLACE; }
step s2gate	{
  DO $$
  BEGIN
    UPDATE late SET x = x + 1 WHERE id = 2;
    PERFORM FROM gate FOR UPDATE;
    INSERT INTO late VALUES (1, '2020-01-01', '2021-01-01', 99);
  END $$;
}
step s2adjusted	{ SELECT pg_system_time() > sys_start AS adjusted FROM uniq WHERE id = 99; }
step s2c	{ COMMIT; }
step s2r	{ ROLLBACK; }
step s2late	{ SELECT id, x FROM late ORDER BY id; }
step show	{ SELECT id, x FROM t ORDER BY id; }
step check	{
  SELECT * FROM pg_check_versioning('t') UNION ALL SELECT * FROM pg_check_versioning('adj')
    UNION ALL SELECT * FROM pg_check_versioning('uniq');
}

session s3
step s3b	{ BEGIN; }
step s3gate	{ SELECT * FROM gate FOR UPDATE; }
step s3c	{ COMMIT; }

# Somebody knows the system time, although the attempt was discarded
permutation s1b s1del s2b s2none s1c s1b s1lock s2time s1upd s1c s2c show
# Without that, it's renewed
permutation s1b s1del s2b s2none s1c s1b s1lock s2upd s1upd s1c s2c show check

# A conflict between a new key and the history is avoided in the same way
permutation s1b s1del s2b s2none s1c s1del1 s2ins s2c show check
permutation s2ins3 s1b s1del s2b s2none s1c s1del1 s2key s2c show check
# Too late
permutation s2b s2ins3 s1del1 s2ins s2r show

# The row is deleted while we wait for it, so nothing happens
permutation s2b s2fix s1adj s1b s1adjdel s2adj s1c s2adjusted s2c check
permutation s2b s2fix s1adj s1b s1adjdel s2adjdel s1c s2adjusted s2c check
# It is adjusted if the row is changed
permutation s2b s2fix s1adj s2adj s2adjusted s2c check
permutation s2b s2fix s1adj s2adjdel s2adjusted s2c check

# The new row isn't inserted because of another conflict
permutation s2b s2fix s1uniq s2nothing s2adjusted s2c check
permutation s2b s2fix s1uniq s2conflict s2adjusted s2c check

# There's no partition for the row, but it doesn't move
permutation s2move
permutation s1trig s2move
permutation s1b s1part s2move s1c

# The row to be replaced goes away while we wait for it, and then there is
# nothing to insert
permutation s2b s2fix s1rep s1b s1repdel s2rep s1c s2adjusted s2c
permutation s2b s2fix s1rep s2rep s2adjusted s2c

# The first attempt has got the system time, and the same statement has to wait
# before it makes use of it
permutation s1b s1late2 s3b s3gate s2gate s1c s1late1 s3c s2late
