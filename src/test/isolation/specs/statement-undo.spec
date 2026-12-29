# Starting a command over after it has changed something
#
# In READ COMMITTED mode, a command that must not follow the update chain (see
# statement-restart.spec) can run into a concurrent change after it has changed
# other rows.  Then it undoes its own changes and starts over with a new
# snapshot.  Everything must happen exactly once: changes, returned rows,
# triggers, transition tables, and old versions in the history.
#
# In most permutations s1 changes the row with id 2, and s2 waits for it after
# having changed the one with id 1.

setup
{
  CREATE TABLE prices (
    id int NOT NULL,
    price int NOT NULL,
    a date,
    b date,
    PERIOD FOR valid_at (a, b),
    PRIMARY KEY (id, valid_at WITHOUT OVERLAPS)
  ) WITH SYSTEM VERSIONING;
  INSERT INTO prices VALUES (1, 5, '2020-01-01', '2030-01-01'),
                            (2, 5, '2020-01-01', '2030-01-01'),
                            (3, 5, '2020-01-01', '2030-01-01');

  CREATE TABLE audit (n int GENERATED ALWAYS AS IDENTITY, msg text);
  CREATE FUNCTION row_trig() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN INSERT INTO audit(msg) VALUES (format('%s %s: %s', TG_WHEN, TG_OP, NEW.price)); RETURN NEW; END $$;
  CREATE FUNCTION stmt_trig() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN INSERT INTO audit(msg) SELECT format('%s rows, sum %s', count(*), sum(price)) FROM new_rows; RETURN NULL; END $$;

  CREATE FUNCTION change_all() RETURNS SETOF int LANGUAGE plpgsql AS $$
    BEGIN
      RETURN NEXT -1;
      RETURN QUERY UPDATE prices SET price = price + 10 WHERE id < 3 RETURNING price;
      RETURN NEXT -2;
    END $$;
  CREATE FUNCTION change_loop() RETURNS SETOF int LANGUAGE plpgsql AS $$
    DECLARE r int;
    BEGIN
      FOR r IN UPDATE prices SET price = price + 10 WHERE id < 3 RETURNING price LOOP RETURN NEXT r; END LOOP;
    END $$;
  CREATE FUNCTION change_catch() RETURNS text LANGUAGE plpgsql AS $$
    BEGIN
      UPDATE prices SET price = price / (3 - id);
      RETURN 'done';
    EXCEPTION WHEN division_by_zero THEN
      RETURN 'caught, ' || (SELECT sum(price) FROM prices);
    END $$;

  CREATE TABLE parts (id int, x int, a date, b date, PERIOD FOR valid_at (a, b)) PARTITION BY RANGE (id);
  CREATE TABLE parts1 PARTITION OF parts FOR VALUES FROM (0) TO (10);
  CREATE TABLE parts2 PARTITION OF parts FOR VALUES FROM (10) TO (20);
  INSERT INTO parts VALUES (1, 0, '2020-01-01', '2030-01-01'), (12, 0, '2020-01-01', '2030-01-01');

  CREATE TABLE moves (k int, id int, x int, a date, b date, PERIOD FOR valid_at (a, b)) PARTITION BY LIST (k);
  CREATE TABLE moves1 PARTITION OF moves (PRIMARY KEY (id, valid_at WITHOUT OVERLAPS)) FOR VALUES IN (1);
  CREATE TABLE moves2 PARTITION OF moves FOR VALUES IN (2);
  INSERT INTO moves SELECT 1, id, 0, '2020-01-01', '2030-01-01' FROM generate_series(3, 1, -1) id;
}

teardown
{
  DROP TABLE prices, audit, parts, moves;
  DROP FUNCTION row_trig, stmt_trig, change_all, change_loop, change_catch;
}

session s1
step s1b	{ BEGIN; }
step s1upd	{ UPDATE prices FOR PORTION OF valid_at FROM '2025-01-01' TO '2026-01-01' SET price = 8 WHERE id = 2; }
step s1del	{ DELETE FROM prices WHERE id = 2; }
step s1ins	{ INSERT INTO prices VALUES (4, 7, '2021-01-01', '2022-01-01'); }
step s1part	{ UPDATE parts SET x = 5 WHERE id = 12; }
step s1split	{ UPDATE prices FOR PORTION OF valid_at FROM '2025-01-01' TO '2026-01-01' SET price = 8 WHERE id = 1; }
step s1second	{ UPDATE prices SET price = 9 WHERE id = 1 AND a = '2025-01-01'; }
step s1third	{ UPDATE prices SET price = 6 WHERE id = 3; }
step s1move	{ UPDATE prices SET price = 5 WHERE id = 2; }
step s1share	{ SELECT id FROM moves WHERE id = 2 FOR KEY SHARE; }
step s1move3	{ UPDATE moves SET x = 1 WHERE id = 3; }
step s1c	{ COMMIT; }
step s1r	{ ROLLBACK; }
step s1trig	{ CREATE TRIGGER r1 BEFORE UPDATE ON prices FOR EACH ROW EXECUTE FUNCTION row_trig();
		  CREATE TRIGGER r2 AFTER UPDATE ON prices FOR EACH ROW EXECUTE FUNCTION row_trig();
		  CREATE TRIGGER s2 AFTER UPDATE ON prices REFERENCING NEW TABLE AS new_rows FOR EACH STATEMENT EXECUTE FUNCTION stmt_trig(); }
step s1defer	{ CREATE CONSTRAINT TRIGGER d AFTER UPDATE ON prices DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION row_trig(); }

session s2
step s2b	{ BEGIN; }
step s2all	{ UPDATE prices SET price = price + 10; }
step s2ret	{ UPDATE prices FOR PORTION OF valid_at FROM '2025-07-01' TO '2027-01-01' SET price = price + 10 WHERE id < 3 RETURNING id, price, a, b; }
step s2prep	{ SET plan_cache_mode = force_generic_plan;
		  PREPARE p(date, date) AS UPDATE prices FOR PORTION OF valid_at FROM $1 TO $2 SET price = price + 10 WHERE id < 3 RETURNING id, price, a, b; }
step s2exec	{ EXECUTE p('2025-07-01', '2027-01-01'); }
step s2del	{ DELETE FROM prices FOR PORTION OF valid_at FROM '2025-07-01' TO '2027-01-01' RETURNING id; }
step s2merge	{ MERGE INTO prices p USING (VALUES (1), (2), (7)) v(i) ON id = i
		    WHEN MATCHED AND price = 8 THEN DELETE
		    WHEN MATCHED THEN UPDATE SET price = price + 10
		    WHEN NOT MATCHED THEN INSERT VALUES (i, 0, '2020-01-01', '2021-01-01'); }
step s2moves	{ UPDATE moves SET k = 2, x = x + 10 WHERE k = 1 RETURNING id, x; }
step s2none	{ MERGE INTO prices p USING (VALUES (1), (2)) v(i) ON id = i
		    WHEN MATCHED AND id = 2 THEN DO NOTHING
		    WHEN MATCHED THEN UPDATE SET price = price + 10; }
step s2repl	{ INSERT INTO prices VALUES (1, 77, '2022-01-01', '2028-01-01') ON OVERLAP REPLACE; }
step s2fill	{ INSERT INTO prices VALUES (1, 77, '2019-01-01', '2031-01-01'), (4, 77, '2020-01-01', '2030-01-01') ON OVERLAP FILL; }
step s2func	{ SELECT * FROM change_all(); }
step s2loop	{ SELECT * FROM change_loop(); }
step s2catch	{ SELECT change_catch(); }
step s2error	{ UPDATE prices SET price = price / (3 - id); }
step s2part	{ UPDATE parts SET id = CASE WHEN id < 10 THEN id + 10 ELSE id - 10 END, x = x + 1; }
step s2ins	{ INSERT INTO prices VALUES (9, 9, '2020-01-01', '2030-01-01'); }
step s2sp	{ SAVEPOINT sp; }
step s2rsp	{ ROLLBACK TO sp; }
step s2rr	{ BEGIN ISOLATION LEVEL REPEATABLE READ; }
step s2state	{ SELECT count(*) FROM prices; }
step s2c	{ COMMIT; }

session s3
step s3b	{ BEGIN; }
step s3upd	{ UPDATE prices FOR PORTION OF valid_at FROM '2028-01-01' TO '2029-01-01' SET price = price + 100 WHERE id = 3; }
step s3c	{ COMMIT; }

session s4
step show	{ SELECT id, price, a, b FROM prices ORDER BY id, a; }
# Make sure that s2 has got as far as waiting for s3
step waits	{ DO $$ BEGIN
		    WHILE NOT EXISTS (SELECT FROM pg_stat_activity a, pg_stat_activity b
		      WHERE a.application_name LIKE 'isolation/%/s2' AND b.application_name LIKE 'isolation/%/s3'
		        AND a.datname = current_database() AND b.datname = current_database()
		        AND b.pid = ANY (pg_blocking_pids(a.pid)))
		    LOOP PERFORM pg_sleep(0.01), pg_stat_clear_snapshot(); END LOOP; END $$; }
step locked	{ SELECT id FROM prices WHERE id = 1 FOR UPDATE SKIP LOCKED; }
step free	{ SELECT id FROM prices ORDER BY id FOR UPDATE SKIP LOCKED; }
step parts	{ SELECT tableoid::regclass, * FROM parts ORDER BY id, a; }
step audit	{ SELECT msg, count(*) FROM audit GROUP BY msg ORDER BY msg; }
# One old version for each row that was changed
step old	{ SELECT id, price, a, b FROM prices FOR SYSTEM_TIME ALL EXCEPT ALL SELECT id, price, a, b FROM prices ORDER BY id, a, price; }
step check	{ SELECT * FROM pg_check_versioning('prices'); }

permutation s1b s1upd s2all s1c show old check
permutation s1b s1upd s2ret s1c show old check
permutation s2prep s1b s1upd s2exec s1c show
permutation s1b s1upd s2ret s1r show old check
permutation s1b s1del s2ret s1c show old check
permutation s1b s1upd s2del s1c show old check
permutation s1b s1upd s2merge s1c show old check

# Triggers: rolled back and fired again, or fired only once
permutation s1trig s1b s1upd s2all s1c show audit
permutation s1defer s1b s1upd s2all s1c audit

# Rows returned to functions
permutation s1b s1upd s2func s1c show
permutation s1b s1upd s2loop s1c show

# ON OVERLAP: several existing rows, and several new ones
permutation s1split s1b s1second s2repl s1c show old check
permutation s1b s1ins s2fill s1c show check

# A row moves to another partition, in both directions
permutation s1b s1part s2part s1c parts

# s2 has to start over twice.  The second time it has not changed anything yet,
# but it has locked the rows, and keeps them locked.
permutation s1b s1upd s3b s3upd s2all locked s1c waits locked s3c show old check

# The row with id 2 is the last one physically here, so s2 changes the other two
# first.  But it undoes that before it waits, and then locks the rows in the
# order of the primary key.  So s1 can still get at the third row while s2 waits
# for the second one.  Otherwise this would be a deadlock.
permutation s1move s1b s1upd s2all free s1third s1c show old check
permutation s1move s1b s1upd s2del free s1third s1c show old check

# The same if s2 needs a stronger lock because it moves rows to another
# partition, although it doesn't change a key
permutation s1b s1share s2moves s1move3 s1c

# MERGE doesn't wait for a row that it isn't going to change
permutation s1b s1upd s2none s1c show

# In a transaction that has made other changes with its system time before.
# That time is older than the change of s1, so this is a time conflict.
permutation s2b s2ins s1b s1upd s2all s1c s2c show check
# This one isn't
permutation s2b s1b s1upd s2all s1c s2c show old check

# An error in the command must not leave a subtransaction behind.  The error is
# in the third row, since the first two are fetched before anything is changed.
permutation s2error s2state s2catch show
permutation s2b s2sp s2error s2rsp s2all s2state s2c show
permutation s2b s2error s2c s2state

# No change for the higher isolation levels
permutation s2rr s2state s1b s1upd s2all s1c s2c show
