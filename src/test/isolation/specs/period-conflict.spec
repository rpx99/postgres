# Concurrent changes of tables with a PERIOD
#
# FOR PORTION OF splits a row into the changed portion and its temporal
# leftovers.  A command that waits for the old row can't find the leftovers by
# following the update chain.  On a table with an application-time period, no
# UPDATE, DELETE or MERGE may silently miss them, with or without FOR PORTION
# OF.  So if a target row was concurrently changed, each of them must start over
# with a new snapshot in READ COMMITTED mode, or fail with a serialization error
# at the other isolation levels.  They proceed normally if the other transaction
# rolls back.
#
# In each permutation s1 changes the row first and s2 waits for it.

setup
{
  CREATE TABLE prices (
    id int NOT NULL,
    price int NOT NULL,
    a date,
    b date,
    PERIOD FOR valid_at (a, b)
  );
  INSERT INTO prices VALUES (1, 5, '2020-01-01', '2030-01-01');

  -- An UPDATE that sets price >= 100 moves the row to the other partition.
  CREATE TABLE pprices (
    id int NOT NULL,
    price int NOT NULL,
    a date,
    b date,
    PERIOD FOR valid_at (a, b)
  ) PARTITION BY RANGE (price);
  CREATE TABLE pprices_low PARTITION OF pprices FOR VALUES FROM (0) TO (100);
  CREATE TABLE pprices_high PARTITION OF pprices FOR VALUES FROM (100) TO (200);
  INSERT INTO pprices VALUES (1, 5, '2020-01-01', '2030-01-01');

  -- Not a period, so nothing special
  CREATE TABLE noperiod (id int PRIMARY KEY, price int NOT NULL,
                         twice int GENERATED ALWAYS AS (price * 2) STORED);
  INSERT INTO noperiod VALUES (1, 5);

  CREATE TABLE uniq (id int PRIMARY KEY, price int NOT NULL, a date, b date,
                     PERIOD FOR valid_at (a, b));
  INSERT INTO uniq VALUES (1, 5, '2020-01-01', '2030-01-01');

  CREATE FUNCTION prices_trig() RETURNS trigger LANGUAGE plpgsql AS
  $$ BEGIN IF TG_OP = 'DELETE' THEN RETURN OLD; END IF; RETURN NEW; END $$;
}

teardown
{
  DROP TABLE prices, pprices, noperiod, uniq;
  DROP FUNCTION prices_trig();
}

session s1
setup { SET datestyle TO ISO, YMD; }
step s1trig
{
  CREATE TRIGGER prices_trig BEFORE UPDATE OR DELETE ON prices
    FOR EACH ROW EXECUTE FUNCTION prices_trig();
}
step s1b { BEGIN; }
step s1upd
{
  UPDATE prices FOR PORTION OF valid_at FROM '2025-01-01' TO '2026-01-01'
    SET price = 8 WHERE id = 1;
}
step s1del
{
  DELETE FROM prices FOR PORTION OF valid_at FROM '2025-01-01' TO '2026-01-01'
    WHERE id = 1;
}
step s1plainupd { UPDATE prices SET price = price + 1 WHERE id = 1; }
step s1plaindel { DELETE FROM prices WHERE id = 1; }
step s1lock { SELECT * FROM prices WHERE id = 1 FOR UPDATE; }
step s1pupd
{
  UPDATE pprices FOR PORTION OF valid_at FROM '2025-01-01' TO '2026-01-01'
    SET price = 8 WHERE id = 1;
}
step s1pmove
{
  UPDATE pprices FOR PORTION OF valid_at FROM '2025-01-01' TO '2026-01-01'
    SET price = 150 WHERE id = 1;
}
step s1noperiod { UPDATE noperiod SET price = price + 1; }
step s1uniq { UPDATE uniq SET price = price + 1; }
step s1c { COMMIT; }
step s1r { ROLLBACK; }

session s2
setup { SET datestyle TO ISO, YMD; }
step s2rc { BEGIN ISOLATION LEVEL READ COMMITTED; }
step s2rr { BEGIN ISOLATION LEVEL REPEATABLE READ; }
step s2ser { BEGIN ISOLATION LEVEL SERIALIZABLE; }
step s2upd { UPDATE prices SET price = price * 10 WHERE id = 1; }
step s2del { DELETE FROM prices WHERE id = 1; }
step s2mupd
{
  MERGE INTO prices t USING (VALUES (1)) s(id) ON t.id = s.id
    WHEN MATCHED THEN UPDATE SET price = t.price * 10
    WHEN NOT MATCHED THEN INSERT VALUES (s.id, 0, '2020-01-01', '2021-01-01');
}
step s2mdel
{
  MERGE INTO prices t USING (VALUES (1)) s(id) ON t.id = s.id
    WHEN MATCHED THEN DELETE;
}
step s2mnot
{
  MERGE INTO prices t USING (VALUES (2)) s(id) ON t.id = s.id
    WHEN NOT MATCHED BY SOURCE THEN DELETE;
}
step s2portion
{
  UPDATE prices FOR PORTION OF valid_at FROM '2027-01-01' TO '2028-01-01'
    SET price = 10 WHERE id = 1;
}
step s2lock { SELECT * FROM prices WHERE id = 1 FOR UPDATE; }
step s2pupd { UPDATE pprices SET price = price * 10 WHERE id = 1; }
step s2pmove { UPDATE pprices SET price = 160 WHERE id = 1; }
step s2pdel { DELETE FROM pprices WHERE id = 1; }
step s2pmerge
{
  MERGE INTO pprices t USING (VALUES (1)) s(id) ON t.id = s.id
    WHEN MATCHED THEN UPDATE SET price = 160;
}
step s2noperiod { UPDATE noperiod SET price = price * 10 RETURNING *; }
step s2uniq
{
  INSERT INTO uniq VALUES (1, 0, '2020-01-01', '2021-01-01')
    ON CONFLICT (id) DO UPDATE SET price = uniq.price * 10 RETURNING *;
}
step s2cur { DECLARE c CURSOR FOR SELECT * FROM prices WHERE id = 1; FETCH c; }
step s2curupd { UPDATE prices SET price = price * 10 WHERE CURRENT OF c; }
step s2curdel { DELETE FROM prices WHERE CURRENT OF c; }
step s2pcur { DECLARE c CURSOR FOR SELECT * FROM pprices WHERE id = 1; FETCH c; }
step s2pcurupd { UPDATE pprices SET price = price * 10 WHERE CURRENT OF c; }
step s2q { SELECT * FROM prices ORDER BY id, a; }
step s2pq { SELECT * FROM pprices ORDER BY id, a; }
step s2c { COMMIT; }
step s2r { ROLLBACK; }

# READ COMMITTED: s2 starts over if s1 commits, except with a cursor
permutation s1b s2rc s1upd s2upd s1c s2c s2q
permutation s1b s2rc s1upd s2del s1c s2c s2q
permutation s1b s2rc s1upd s2mupd s1c s2c s2q
permutation s1b s2rc s1upd s2mdel s1c s2c s2q
permutation s1b s2rc s1upd s2mnot s1c s2c s2q
permutation s1b s2rc s1del s2upd s1c s2c s2q
permutation s1b s2rc s1del s2del s1c s2c s2q
permutation s1b s2rc s1del s2mupd s1c s2c s2q
permutation s1b s2rc s1del s2mdel s1c s2c s2q
permutation s1b s2rc s1del s2mnot s1c s2c s2q

# READ COMMITTED: s2 proceeds if s1 rolls back
permutation s1b s2rc s1upd s2upd s1r s2c s2q
permutation s1b s2rc s1upd s2del s1r s2c s2q
permutation s1b s2rc s1upd s2mupd s1r s2c s2q
permutation s1b s2rc s1upd s2mdel s1r s2c s2q
permutation s1b s2rc s1upd s2mnot s1r s2c s2q
permutation s1b s2rc s1del s2upd s1r s2c s2q
permutation s1b s2rc s1del s2del s1r s2c s2q
permutation s1b s2rc s1del s2mupd s1r s2c s2q
permutation s1b s2rc s1del s2mdel s1r s2c s2q
permutation s1b s2rc s1del s2mnot s1r s2c s2q

# REPEATABLE READ: s2 fails if s1 commits
permutation s1b s2rr s1upd s2upd s1c s2c s2q
permutation s1b s2rr s1upd s2del s1c s2c s2q
permutation s1b s2rr s1upd s2mupd s1c s2c s2q
permutation s1b s2rr s1upd s2mdel s1c s2c s2q
permutation s1b s2rr s1upd s2mnot s1c s2c s2q
permutation s1b s2rr s1del s2upd s1c s2c s2q
permutation s1b s2rr s1del s2del s1c s2c s2q
permutation s1b s2rr s1del s2mupd s1c s2c s2q
permutation s1b s2rr s1del s2mdel s1c s2c s2q
permutation s1b s2rr s1del s2mnot s1c s2c s2q

# REPEATABLE READ: s2 proceeds if s1 rolls back
permutation s1b s2rr s1upd s2upd s1r s2c s2q
permutation s1b s2rr s1upd s2del s1r s2c s2q
permutation s1b s2rr s1upd s2mupd s1r s2c s2q
permutation s1b s2rr s1upd s2mdel s1r s2c s2q
permutation s1b s2rr s1upd s2mnot s1r s2c s2q
permutation s1b s2rr s1del s2upd s1r s2c s2q
permutation s1b s2rr s1del s2del s1r s2c s2q
permutation s1b s2rr s1del s2mupd s1r s2c s2q
permutation s1b s2rr s1del s2mdel s1r s2c s2q
permutation s1b s2rr s1del s2mnot s1r s2c s2q

# SERIALIZABLE: s2 fails if s1 commits
permutation s1b s2ser s1upd s2upd s1c s2c s2q
permutation s1b s2ser s1upd s2del s1c s2c s2q
permutation s1b s2ser s1upd s2mupd s1c s2c s2q
permutation s1b s2ser s1upd s2mdel s1c s2c s2q
permutation s1b s2ser s1upd s2mnot s1c s2c s2q
permutation s1b s2ser s1del s2upd s1c s2c s2q
permutation s1b s2ser s1del s2del s1c s2c s2q
permutation s1b s2ser s1del s2mupd s1c s2c s2q
permutation s1b s2ser s1del s2mdel s1c s2c s2q
permutation s1b s2ser s1del s2mnot s1c s2c s2q

# SERIALIZABLE: s2 proceeds if s1 rolls back
permutation s1b s2ser s1upd s2upd s1r s2c s2q
permutation s1b s2ser s1upd s2del s1r s2c s2q
permutation s1b s2ser s1upd s2mupd s1r s2c s2q
permutation s1b s2ser s1upd s2mdel s1r s2c s2q
permutation s1b s2ser s1upd s2mnot s1r s2c s2q
permutation s1b s2ser s1del s2upd s1r s2c s2q
permutation s1b s2ser s1del s2del s1r s2c s2q
permutation s1b s2ser s1del s2mupd s1r s2c s2q
permutation s1b s2ser s1del s2mdel s1r s2c s2q
permutation s1b s2ser s1del s2mnot s1r s2c s2q

# With BEFORE ROW triggers, s2 locks the row in another code path
permutation s1trig s1b s2rc s1upd s2upd s1c s2c s2q
permutation s1trig s1b s2rc s1upd s2del s1c s2c s2q
permutation s1trig s1b s2rc s1upd s2mupd s1c s2c s2q
permutation s1trig s1b s2rc s1upd s2mdel s1c s2c s2q
permutation s1trig s1b s2rc s1upd s2mnot s1c s2c s2q
permutation s1trig s1b s2rc s1del s2upd s1c s2c s2q
permutation s1trig s1b s2rc s1del s2del s1c s2c s2q
permutation s1trig s1b s2rc s1del s2mupd s1c s2c s2q
permutation s1trig s1b s2rc s1del s2mdel s1c s2c s2q
permutation s1trig s1b s2rc s1del s2mnot s1c s2c s2q
permutation s1trig s1b s2rr s1upd s2upd s1c s2c s2q
permutation s1trig s1b s2rr s1upd s2del s1c s2c s2q
permutation s1trig s1b s2rr s1upd s2mupd s1c s2c s2q
permutation s1trig s1b s2rr s1upd s2mdel s1c s2c s2q
permutation s1trig s1b s2rr s1upd s2mnot s1c s2c s2q
permutation s1trig s1b s2rr s1del s2upd s1c s2c s2q
permutation s1trig s1b s2rr s1del s2del s1c s2c s2q
permutation s1trig s1b s2rr s1del s2mupd s1c s2c s2q
permutation s1trig s1b s2rr s1del s2mdel s1c s2c s2q
permutation s1trig s1b s2rr s1del s2mnot s1c s2c s2q
permutation s1trig s1b s2ser s1upd s2upd s1c s2c s2q
permutation s1trig s1b s2ser s1upd s2del s1c s2c s2q
permutation s1trig s1b s2ser s1upd s2mupd s1c s2c s2q
permutation s1trig s1b s2ser s1upd s2mdel s1c s2c s2q
permutation s1trig s1b s2ser s1upd s2mnot s1c s2c s2q
permutation s1trig s1b s2ser s1del s2upd s1c s2c s2q
permutation s1trig s1b s2ser s1del s2del s1c s2c s2q
permutation s1trig s1b s2ser s1del s2mupd s1c s2c s2q
permutation s1trig s1b s2ser s1del s2mdel s1c s2c s2q
permutation s1trig s1b s2ser s1del s2mnot s1c s2c s2q
permutation s1trig s1b s2rc s1upd s2upd s1r s2c s2q
permutation s1trig s1b s2rc s1upd s2del s1r s2c s2q
permutation s1trig s1b s2rc s1upd s2mupd s1r s2c s2q
permutation s1trig s1b s2rc s1upd s2mdel s1r s2c s2q
permutation s1trig s1b s2rc s1upd s2mnot s1r s2c s2q

# The other way round: s1 has no FOR PORTION OF
permutation s1b s2rc s1plainupd s2upd s1c s2c s2q
permutation s1b s2rc s1plainupd s2del s1c s2c s2q
permutation s1b s2rc s1plainupd s2portion s1c s2c s2q
permutation s1b s2rc s1plaindel s2upd s1c s2c s2q
permutation s1b s2rc s1plaindel s2del s1c s2c s2q
permutation s1b s2rc s1plaindel s2portion s1c s2c s2q
permutation s1b s2rr s1plainupd s2upd s1c s2c s2q
permutation s1b s2rr s1plainupd s2del s1c s2c s2q
permutation s1b s2rr s1plainupd s2portion s1c s2c s2q
permutation s1b s2rr s1plaindel s2upd s1c s2c s2q
permutation s1b s2rr s1plaindel s2del s1c s2c s2q
permutation s1b s2rr s1plaindel s2portion s1c s2c s2q
permutation s1b s2ser s1plainupd s2upd s1c s2c s2q
permutation s1b s2ser s1plainupd s2del s1c s2c s2q
permutation s1b s2ser s1plainupd s2portion s1c s2c s2q
permutation s1b s2ser s1plaindel s2upd s1c s2c s2q
permutation s1b s2ser s1plaindel s2del s1c s2c s2q
permutation s1b s2ser s1plaindel s2portion s1c s2c s2q

# After a rollback, s2 can retry and no change is lost
permutation s1b s2rc s1upd s2upd s1c s2r s2rc s2upd s2c s2q
permutation s1b s2rc s1upd s2del s1c s2r s2rc s2del s2c s2q
permutation s1b s2rc s1upd s2mupd s1c s2r s2rc s2mupd s2c s2q
permutation s1b s2rc s1upd s2mdel s1c s2r s2rc s2mdel s2c s2q
permutation s1b s2rc s1upd s2mnot s1c s2r s2rc s2mnot s2c s2q
permutation s1b s2rc s1del s2upd s1c s2r s2rc s2upd s2c s2q
permutation s1b s2rc s1del s2del s1c s2r s2rc s2del s2c s2q
permutation s1b s2rc s1del s2mupd s1c s2r s2rc s2mupd s2c s2q
permutation s1b s2rc s1del s2mdel s1c s2r s2rc s2mdel s2c s2q
permutation s1b s2rc s1del s2mnot s1c s2r s2rc s2mnot s2c s2q

# A mere row lock does not conflict, and SELECT FOR UPDATE follows the chain
permutation s1b s2rc s1lock s2upd s1c s2c s2q
permutation s1b s2rc s1lock s2del s1c s2c s2q
permutation s1b s2rc s1lock s2mupd s1c s2c s2q
permutation s1b s2rc s1upd s2lock s1c s2c s2q

# Partitioned table, with and without moving the row to another partition
permutation s1b s2rc s1pupd s2pupd s1c s2c s2pq
permutation s1b s2rc s1pupd s2pmove s1c s2c s2pq
permutation s1b s2rc s1pupd s2pdel s1c s2c s2pq
permutation s1b s2rc s1pupd s2pmerge s1c s2c s2pq
permutation s1b s2rc s1pmove s2pupd s1c s2c s2pq
permutation s1b s2rc s1pmove s2pmove s1c s2c s2pq
permutation s1b s2rc s1pmove s2pdel s1c s2c s2pq
permutation s1b s2rc s1pmove s2pmerge s1c s2c s2pq
permutation s1b s2rc s1pmove s2pupd s1r s2c s2pq
permutation s1b s2rc s1pmove s2pmove s1r s2c s2pq
permutation s1b s2rc s1pmove s2pdel s1r s2c s2pq
permutation s1b s2rc s1pmove s2pmerge s1r s2c s2pq

# A generated column alone changes nothing, and ON CONFLICT locks the latest row
permutation s1b s2rc s1noperiod s2noperiod s1c s2c
permutation s1b s2rc s1uniq s2uniq s1c s2c

# A cursor can return a row that is changed before UPDATE ... WHERE CURRENT OF
# starts, with or without a wait
permutation s1b s2rc s2cur s1upd s1c s2curupd s2c s2q
permutation s1b s2rc s2cur s1upd s1c s2curdel s2c s2q
permutation s1b s2rc s2cur s1del s1c s2curupd s2c s2q
permutation s1b s2rc s2cur s1del s1c s2curdel s2c s2q
permutation s1b s2rc s2cur s1plaindel s1c s2curupd s2c s2q
permutation s1b s2rc s2cur s1upd s2curupd s1c s2c s2q
permutation s1b s2rc s2cur s1upd s1r s2curupd s2c s2q
permutation s1b s2rc s2cur s1lock s1c s2curupd s2c s2q
permutation s1b s2rr s2cur s1upd s1c s2curupd s2c s2q
permutation s1b s2rc s2pcur s1pupd s1c s2pcurupd s2c s2pq
permutation s1b s2rc s2pcur s1pmove s1c s2pcurupd s2c s2pq
# It's not a conflict if the same transaction has changed the row
permutation s2rc s2cur s2upd s2curupd s2c s2q
permutation s2rc s2cur s2portion s2curupd s2c s2q
