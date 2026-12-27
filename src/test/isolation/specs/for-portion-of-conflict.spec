# Concurrent changes and UPDATE/DELETE FOR PORTION OF
#
# FOR PORTION OF splits a row into the changed portion and its temporal
# leftovers.  The leftovers are new rows that are not chained to the old one,
# so a command that waits for the old row cannot find them by following the
# update chain.  To avoid losing changes silently, such a command must start
# over with a new snapshot in READ COMMITTED mode, or fail with a serialization
# error at the other isolation levels, if one of its target rows was
# concurrently updated or deleted.  If the other transaction rolls back, it
# must proceed normally.
#
# In each permutation s1 changes the row first and s2 waits for it.

setup
{
  CREATE TABLE prices (
    id int NOT NULL,
    valid_at daterange NOT NULL,
    price int NOT NULL
  );
  INSERT INTO prices VALUES (1, '[2020-01-01,2030-01-01)', 5);

  -- An UPDATE that sets price >= 100 moves the row to the other partition.
  CREATE TABLE pprices (
    id int NOT NULL,
    valid_at daterange NOT NULL,
    price int NOT NULL
  ) PARTITION BY RANGE (price);
  CREATE TABLE pprices_low PARTITION OF pprices FOR VALUES FROM (0) TO (100);
  CREATE TABLE pprices_high PARTITION OF pprices FOR VALUES FROM (100) TO (200);
  INSERT INTO pprices VALUES (1, '[2020-01-01,2030-01-01)', 5);

  CREATE FUNCTION prices_trig() RETURNS trigger LANGUAGE plpgsql AS
  $$ BEGIN IF TG_OP = 'DELETE' THEN RETURN OLD; END IF; RETURN NEW; END $$;
}

teardown
{
  DROP TABLE prices, pprices;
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
  UPDATE prices
    FOR PORTION OF valid_at FROM '2025-01-01' TO '2026-01-01'
    SET price = 8
    WHERE id = 1;
}
step s1del
{
  DELETE FROM prices
    FOR PORTION OF valid_at FROM '2025-01-01' TO '2026-01-01'
    WHERE id = 1;
}
step s1plainupd
{
  UPDATE prices SET price = price + 1 WHERE id = 1;
}
step s1plaindel
{
  DELETE FROM prices WHERE id = 1;
}
step s1lock { SELECT * FROM prices WHERE id = 1 FOR UPDATE; }
step s1pupd
{
  UPDATE pprices
    FOR PORTION OF valid_at FROM '2025-01-01' TO '2026-01-01'
    SET price = 8
    WHERE id = 1;
}
step s1pmove
{
  UPDATE pprices
    FOR PORTION OF valid_at FROM '2025-01-01' TO '2026-01-01'
    SET price = 150
    WHERE id = 1;
}
step s1c { COMMIT; }
step s1r { ROLLBACK; }

session s2
setup { SET datestyle TO ISO, YMD; }
step s2rc { BEGIN ISOLATION LEVEL READ COMMITTED; }
step s2rr { BEGIN ISOLATION LEVEL REPEATABLE READ; }
step s2ser { BEGIN ISOLATION LEVEL SERIALIZABLE; }
step s2updSame
{
  UPDATE prices
    FOR PORTION OF valid_at FROM '2025-01-01' TO '2026-01-01'
    SET price = 10
    WHERE id = 1;
}
step s2updOverlap
{
  UPDATE prices
    FOR PORTION OF valid_at FROM '2025-07-01' TO '2026-07-01'
    SET price = 10
    WHERE id = 1;
}
step s2updOther
{
  UPDATE prices
    FOR PORTION OF valid_at FROM '2027-01-01' TO '2028-01-01'
    SET price = 10
    WHERE id = 1;
}
step s2delSame
{
  DELETE FROM prices
    FOR PORTION OF valid_at FROM '2025-01-01' TO '2026-01-01'
    WHERE id = 1;
}
step s2delOverlap
{
  DELETE FROM prices
    FOR PORTION OF valid_at FROM '2025-07-01' TO '2026-07-01'
    WHERE id = 1;
}
step s2delOther
{
  DELETE FROM prices
    FOR PORTION OF valid_at FROM '2027-01-01' TO '2028-01-01'
    WHERE id = 1;
}
step s2pupd
{
  UPDATE pprices
    FOR PORTION OF valid_at FROM '2027-01-01' TO '2028-01-01'
    SET price = 10
    WHERE id = 1;
}
step s2pmove
{
  UPDATE pprices
    FOR PORTION OF valid_at FROM '2027-01-01' TO '2028-01-01'
    SET price = 160
    WHERE id = 1;
}
step s2pdel
{
  DELETE FROM pprices
    FOR PORTION OF valid_at FROM '2027-01-01' TO '2028-01-01'
    WHERE id = 1;
}
step s2plainupd
{
  UPDATE prices SET price = price * 10 WHERE id = 1;
}
step s2plaindel
{
  DELETE FROM prices WHERE id = 1;
}
step s2q { SELECT * FROM prices ORDER BY id, valid_at; }
step s2pq { SELECT * FROM pprices ORDER BY id, valid_at; }
step s2c { COMMIT; }
step s2r { ROLLBACK; }

# READ COMMITTED: s2 starts over if s1 commits
permutation s1b s2rc s1upd s2updSame s1c s2c s2q
permutation s1b s2rc s1upd s2updOverlap s1c s2c s2q
permutation s1b s2rc s1upd s2updOther s1c s2c s2q
permutation s1b s2rc s1upd s2delSame s1c s2c s2q
permutation s1b s2rc s1upd s2delOverlap s1c s2c s2q
permutation s1b s2rc s1upd s2delOther s1c s2c s2q
permutation s1b s2rc s1del s2updSame s1c s2c s2q
permutation s1b s2rc s1del s2updOverlap s1c s2c s2q
permutation s1b s2rc s1del s2updOther s1c s2c s2q
permutation s1b s2rc s1del s2delSame s1c s2c s2q
permutation s1b s2rc s1del s2delOverlap s1c s2c s2q
permutation s1b s2rc s1del s2delOther s1c s2c s2q

# READ COMMITTED: s2 proceeds if s1 rolls back
permutation s1b s2rc s1upd s2updSame s1r s2c s2q
permutation s1b s2rc s1upd s2updOverlap s1r s2c s2q
permutation s1b s2rc s1upd s2updOther s1r s2c s2q
permutation s1b s2rc s1upd s2delSame s1r s2c s2q
permutation s1b s2rc s1upd s2delOverlap s1r s2c s2q
permutation s1b s2rc s1upd s2delOther s1r s2c s2q
permutation s1b s2rc s1del s2updSame s1r s2c s2q
permutation s1b s2rc s1del s2updOverlap s1r s2c s2q
permutation s1b s2rc s1del s2updOther s1r s2c s2q
permutation s1b s2rc s1del s2delSame s1r s2c s2q
permutation s1b s2rc s1del s2delOverlap s1r s2c s2q
permutation s1b s2rc s1del s2delOther s1r s2c s2q

# REPEATABLE READ: s2 fails if s1 commits
permutation s1b s2rr s1upd s2updSame s1c s2c s2q
permutation s1b s2rr s1upd s2updOverlap s1c s2c s2q
permutation s1b s2rr s1upd s2updOther s1c s2c s2q
permutation s1b s2rr s1upd s2delSame s1c s2c s2q
permutation s1b s2rr s1upd s2delOverlap s1c s2c s2q
permutation s1b s2rr s1upd s2delOther s1c s2c s2q
permutation s1b s2rr s1del s2updSame s1c s2c s2q
permutation s1b s2rr s1del s2updOverlap s1c s2c s2q
permutation s1b s2rr s1del s2updOther s1c s2c s2q
permutation s1b s2rr s1del s2delSame s1c s2c s2q
permutation s1b s2rr s1del s2delOverlap s1c s2c s2q
permutation s1b s2rr s1del s2delOther s1c s2c s2q

# REPEATABLE READ: s2 proceeds if s1 rolls back
permutation s1b s2rr s1upd s2updSame s1r s2c s2q
permutation s1b s2rr s1upd s2updOverlap s1r s2c s2q
permutation s1b s2rr s1upd s2updOther s1r s2c s2q
permutation s1b s2rr s1upd s2delSame s1r s2c s2q
permutation s1b s2rr s1upd s2delOverlap s1r s2c s2q
permutation s1b s2rr s1upd s2delOther s1r s2c s2q
permutation s1b s2rr s1del s2updSame s1r s2c s2q
permutation s1b s2rr s1del s2updOverlap s1r s2c s2q
permutation s1b s2rr s1del s2updOther s1r s2c s2q
permutation s1b s2rr s1del s2delSame s1r s2c s2q
permutation s1b s2rr s1del s2delOverlap s1r s2c s2q
permutation s1b s2rr s1del s2delOther s1r s2c s2q

# SERIALIZABLE: s2 fails if s1 commits
permutation s1b s2ser s1upd s2updSame s1c s2c s2q
permutation s1b s2ser s1upd s2updOverlap s1c s2c s2q
permutation s1b s2ser s1upd s2updOther s1c s2c s2q
permutation s1b s2ser s1upd s2delSame s1c s2c s2q
permutation s1b s2ser s1upd s2delOverlap s1c s2c s2q
permutation s1b s2ser s1upd s2delOther s1c s2c s2q
permutation s1b s2ser s1del s2updSame s1c s2c s2q
permutation s1b s2ser s1del s2updOverlap s1c s2c s2q
permutation s1b s2ser s1del s2updOther s1c s2c s2q
permutation s1b s2ser s1del s2delSame s1c s2c s2q
permutation s1b s2ser s1del s2delOverlap s1c s2c s2q
permutation s1b s2ser s1del s2delOther s1c s2c s2q

# SERIALIZABLE: s2 proceeds if s1 rolls back
permutation s1b s2ser s1upd s2updSame s1r s2c s2q
permutation s1b s2ser s1upd s2updOverlap s1r s2c s2q
permutation s1b s2ser s1upd s2updOther s1r s2c s2q
permutation s1b s2ser s1upd s2delSame s1r s2c s2q
permutation s1b s2ser s1upd s2delOverlap s1r s2c s2q
permutation s1b s2ser s1upd s2delOther s1r s2c s2q
permutation s1b s2ser s1del s2updSame s1r s2c s2q
permutation s1b s2ser s1del s2updOverlap s1r s2c s2q
permutation s1b s2ser s1del s2updOther s1r s2c s2q
permutation s1b s2ser s1del s2delSame s1r s2c s2q
permutation s1b s2ser s1del s2delOverlap s1r s2c s2q
permutation s1b s2ser s1del s2delOther s1r s2c s2q

# After a rollback, s2 can retry and neither change is lost
permutation s1b s2rc s1upd s2updOverlap s1c s2r s2rc s2updOverlap s2c s2q
permutation s1b s2rc s1upd s2updOther s1c s2r s2rc s2updOther s2c s2q
permutation s1b s2rc s1upd s2delOverlap s1c s2r s2rc s2delOverlap s2c s2q
permutation s1b s2rc s1upd s2delOther s1c s2r s2rc s2delOther s2c s2q
permutation s1b s2rc s1del s2updOverlap s1c s2r s2rc s2updOverlap s2c s2q
permutation s1b s2rc s1del s2updOther s1c s2r s2rc s2updOther s2c s2q
permutation s1b s2rc s1del s2delOverlap s1c s2r s2rc s2delOverlap s2c s2q
permutation s1b s2rc s1del s2delOther s1c s2r s2rc s2delOther s2c s2q

# A plain UPDATE or DELETE in s1 conflicts as well, a mere row lock does not
permutation s1b s2rc s1plainupd s2updOther s1c s2c s2q
permutation s1b s2rc s1plainupd s2delOther s1c s2c s2q
permutation s1b s2rc s1plaindel s2updOther s1c s2c s2q
permutation s1b s2rc s1plaindel s2delOther s1c s2c s2q
permutation s1b s2rc s1lock s2updOther s1c s2c s2q
permutation s1b s2rc s1lock s2delOther s1c s2c s2q

# With BEFORE ROW triggers, s2 locks the row in another code path
permutation s1trig s1b s2rc s1upd s2updOther s1c s2c s2q
permutation s1trig s1b s2rc s1upd s2delOther s1c s2c s2q
permutation s1trig s1b s2rc s1del s2updOther s1c s2c s2q
permutation s1trig s1b s2rc s1del s2delOther s1c s2c s2q
permutation s1trig s1b s2rc s1upd s2updOther s1r s2c s2q
permutation s1trig s1b s2rc s1upd s2delOther s1r s2c s2q
permutation s1trig s1b s2rc s1del s2updOther s1r s2c s2q
permutation s1trig s1b s2rc s1del s2delOther s1r s2c s2q
permutation s1trig s1b s2rr s1upd s2updOther s1c s2c s2q
permutation s1trig s1b s2rr s1upd s2delOther s1c s2c s2q
permutation s1trig s1b s2rr s1del s2updOther s1c s2c s2q
permutation s1trig s1b s2rr s1del s2delOther s1c s2c s2q
permutation s1trig s1b s2rr s1upd s2updOther s1r s2c s2q
permutation s1trig s1b s2rr s1upd s2delOther s1r s2c s2q
permutation s1trig s1b s2rr s1del s2updOther s1r s2c s2q
permutation s1trig s1b s2rr s1del s2delOther s1r s2c s2q

# Partitioned table, with and without moving the row to another partition
permutation s1b s2rc s1pupd s2pupd s1c s2c s2pq
permutation s1b s2rc s1pupd s2pmove s1c s2c s2pq
permutation s1b s2rc s1pupd s2pdel s1c s2c s2pq
permutation s1b s2rc s1pmove s2pupd s1c s2c s2pq
permutation s1b s2rc s1pmove s2pmove s1c s2c s2pq
permutation s1b s2rc s1pmove s2pdel s1c s2c s2pq
permutation s1b s2rc s1pupd s2pupd s1r s2c s2pq
permutation s1b s2rc s1pupd s2pmove s1r s2c s2pq
permutation s1b s2rc s1pupd s2pdel s1r s2c s2pq
permutation s1b s2rc s1pmove s2pupd s1r s2c s2pq
permutation s1b s2rc s1pmove s2pmove s1r s2c s2pq
permutation s1b s2rc s1pmove s2pdel s1r s2c s2pq

# Known gap: a command without FOR PORTION OF in s2 follows the update chain in
# READ COMMITTED mode and misses the leftovers of s1.
permutation s1b s2rc s1upd s2plainupd s1c s2c s2q
permutation s1b s2rc s1upd s2plaindel s1c s2c s2q
permutation s1b s2rc s1del s2plainupd s1c s2c s2q
permutation s1b s2rc s1del s2plaindel s1c s2c s2q
