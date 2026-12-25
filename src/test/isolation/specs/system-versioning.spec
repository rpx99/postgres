# Time conflicts of system-versioned tables
#
# A transaction gets its system time with its first change to a versioned
# table.  Step "t1" does that in a table that is used for nothing else.  If
# another transaction with a later system time commits first, our transaction
# must not change its rows, or history would run backwards.
#
# In every case, "show" must find no bad_rows, i.e. all periods are valid, and
# those of a key don't overlap.  "orphans" must find no child whose parent
# didn't exist yet when the child was inserted.

setup
{
    CREATE TABLE tick (id int) WITH SYSTEM VERSIONING;
    CREATE TABLE sv (id int PRIMARY KEY, v text) WITH SYSTEM VERSIONING;
    CREATE TABLE sva (id int PRIMARY KEY, v text)
      WITH SYSTEM VERSIONING (TIME CONFLICT ADJUST);
    CREATE TABLE child (id int PRIMARY KEY, pid int REFERENCES sv)
      WITH SYSTEM VERSIONING;
    CREATE TABLE horizons (n int GENERATED ALWAYS AS IDENTITY, h timestamptz);
    CREATE TABLE svd (id int PRIMARY KEY DEFERRABLE INITIALLY DEFERRED)
      WITH SYSTEM VERSIONING;
    CREATE TABLE svp (id int4range, a date, b date, PERIOD FOR p (a, b),
      PRIMARY KEY (id, p WITHOUT OVERLAPS)) WITH SYSTEM VERSIONING;
    INSERT INTO sv VALUES (1, 'old'), (2, 'old');
    INSERT INTO svd VALUES (1);
    INSERT INTO svp VALUES ('[1,2)', '2020-01-01', '2021-01-01');
    INSERT INTO sva VALUES (1, 'old'), (2, 'old');
    CREATE VIEW bad_rows AS
      SELECT t, a.id, a.v FROM (
        SELECT 'sv' AS t, id, v, sys_start AS s, sys_end AS e FROM sv
        UNION ALL SELECT 'sv', id, v, sys_start, sys_end FROM sv_history
        UNION ALL SELECT 'sva', id, v, sys_start, sys_end FROM sva
        UNION ALL SELECT 'sva', id, v, sys_start, sys_end FROM sva_history) a
      WHERE s >= e OR EXISTS (
        SELECT FROM (
          SELECT 'sv' AS t2, id, sys_start AS s2, sys_end AS e2 FROM sv
          UNION ALL SELECT 'sv', id, sys_start, sys_end FROM sv_history
          UNION ALL SELECT 'sva', id, sys_start, sys_end FROM sva
          UNION ALL SELECT 'sva', id, sys_start, sys_end FROM sva_history) b
        WHERE t = t2 AND a.id = b.id AND s <> s2 AND s < e2 AND s2 < e);
}

teardown
{
    DROP VIEW bad_rows;
    DROP TABLE child, sv, sva, svd, svp, tick, horizons;
}

session s1
setup       { SET client_min_messages = error; }
step b1rc   { BEGIN ISOLATION LEVEL READ COMMITTED; }
step b1rr   { BEGIN ISOLATION LEVEL REPEATABLE READ; }
step b1s    { BEGIN ISOLATION LEVEL SERIALIZABLE; }
step t1     { INSERT INTO tick VALUES (1); }
step u1     { UPDATE sv SET v = 'u1' WHERE id = 1; }
step d1     { DELETE FROM sv WHERE id = 1; }
step i1     { INSERT INTO sv VALUES (1, 'i1'); }
step i1c    { INSERT INTO sv VALUES (1, 'i1c') ON CONFLICT (id) DO UPDATE SET v = 'i1c'; }
step m1     { MERGE INTO sv USING (VALUES (1)) x(i) ON id = i WHEN MATCHED THEN UPDATE SET v = 'm1'; }
step k1     { UPDATE sv SET id = 1 WHERE id = 2; }
step d9     { DELETE FROM sv WHERE id = 9; }
step c1     { INSERT INTO child VALUES (1, 9); }
step c1o    { INSERT INTO child VALUES (1, 1); }
step ua1    { UPDATE sva SET v = 'ua1' WHERE id = 1; }
step da1    { DELETE FROM sva WHERE id = 1; }
step ia1    { INSERT INTO sva VALUES (1, 'ia1'); }
step ka1    { UPDATE sva SET id = 1 WHERE id = 2; }
step id1    { INSERT INTO svd VALUES (1); }
step ip1    { INSERT INTO svp VALUES ('[1,2)', '2020-06-01', '2020-07-01'); }
step ip1o   { INSERT INTO svp VALUES ('[1,2)', '2022-06-01', '2022-07-01'); }
step pp1    { UPDATE svp FOR PORTION OF p FROM '2020-10-01' TO '2020-11-01' SET id = '[2,3)'; }
step sn1    { SELECT count(*) FROM tick; }
step hz1    { INSERT INTO horizons (h) SELECT pg_system_time_horizon(); }
step cur    { BEGIN; DECLARE c CURSOR FOR SELECT pg_system_time_horizon(); }
step fetch
{
    DO $$
    DECLARE c refcursor := 'c'; h timestamptz;
    BEGIN FETCH c INTO h; INSERT INTO horizons (h) VALUES (h); END $$;
}
step ccur   { CLOSE c; COMMIT; }
step time1  { SELECT pg_system_time() = (SELECT max(sys_start) FROM sv) AS same; }
step sp1    { SAVEPOINT s; }
step rb1    { ROLLBACK TO s; }
step e1     { COMMIT; }

session s2
setup       { SET client_min_messages = error; }
step b2rc   { BEGIN ISOLATION LEVEL READ COMMITTED; }
step b2rr   { BEGIN ISOLATION LEVEL REPEATABLE READ; }
step b2s    { BEGIN ISOLATION LEVEL SERIALIZABLE; }
step t2     { INSERT INTO tick VALUES (2); }
step u2     { UPDATE sv SET v = 'u2' WHERE id = 1; }
step d2     { DELETE FROM sv WHERE id = 1; }
step i2     { INSERT INTO sv VALUES (9, 'i2'); }
step ua2    { UPDATE sva SET v = 'ua2' WHERE id = 1; }
step da2    { DELETE FROM sva WHERE id = 1; }
step dd2    { DELETE FROM svd WHERE id = 1; }
step dp2    { DELETE FROM svp FOR PORTION OF p FROM '2020-05-01' TO '2020-08-01'; }
step e2     { COMMIT; }
step r2     { ROLLBACK; }

session s3
step hzshow
{
    SELECT h < sys_start AS before FROM horizons, sv WHERE id = 1 ORDER BY n;
}
step show
{
    SELECT 'sv' AS t, id, v, 'now' AS era FROM sv
    UNION ALL SELECT 'sv', id, v, 'history' FROM sv_history
    UNION ALL SELECT 'sva', id, v, 'now' FROM sva
    UNION ALL SELECT 'sva', id, v, 'history' FROM sva_history
    ORDER BY 1, 2, 4, 3;
    SELECT * FROM bad_rows;
}
step orphans
{
    SELECT count(*) AS children FROM child;
    SELECT id FROM child c WHERE NOT EXISTS (
      SELECT FROM (SELECT id, sys_start AS s, sys_end AS e FROM sv
                   UNION ALL SELECT id, sys_start, sys_end FROM sv_history) p
      WHERE p.id = c.pid AND s <= c.sys_start AND c.sys_start < e);
}

# The other transaction has changed the row with a later system time.
permutation b1rc t1 b2rc u2 e2 u1 e1 show
permutation b1rr t1 b2rr u2 e2 u1 e1 show
permutation b1s t1 b2s u2 e2 u1 e1 show
permutation b1rc t1 b2rc u2 e2 d1 e1 show
permutation b1rc t1 b2rc u2 e2 m1 e1 show
permutation b1rc t1 b2rc u2 e2 i1c e1 show
permutation b1rc t1 b2rc i2 e2 d9 e1 show

# The same, but we have to wait for it.
permutation b1rc t1 b2rc u2 u1 e2 e1 show
permutation b1rr t1 b2rr u2 u1 e2 e1 show
permutation b1s t1 b2s u2 u1 e2 e1 show
permutation b1rc t1 b2rc u2 i1c e2 e1 show

# It's rolled back, so there is no conflict.
permutation b1rc t1 b2rc u2 u1 r2 e1 show
permutation b1rr t1 b2rr u2 u1 r2 e1 show
permutation b1s t1 b2s u2 u1 r2 e1 show

# Our system time is the later one.
permutation b2rc t2 b1rc u1 e1 u2 e2 show
permutation b1rc u1 b2rc u2 e1 e2 show
permutation b1rr u1 b2rr u2 e1 e2 show
permutation b1s u1 b2s u2 e1 e2 show
permutation b1rc t1 u1 b2rc u2 e1 e2 show

# A savepoint doesn't help, but the transaction goes on.
permutation b1rc t1 b2rc u2 e2 sp1 u1 rb1 e1 show

# The row is gone, but its key was in use after our system time.
permutation b1rc t1 b2rc d2 e2 i1 e1 show
permutation b1rr t1 b2rr d2 e2 i1 e1 show
permutation b1s t1 b2s d2 e2 i1 e1 show
permutation b1rc t1 b2rc d2 i1 e2 e1 show
permutation b1rr t1 b2rr d2 i1 e2 e1 show
permutation b1s t1 b2s d2 i1 e2 e1 show
permutation b1rc t1 b2rc d2 e2 k1 e1 show
permutation b1rc t1 b2rc d2 e2 i1c e1 show
permutation b1rc b2rc d2 e2 i1 e1 show

# A row must not reference one with a later system time.
permutation b1rc t1 b2rc i2 e2 c1 e1 orphans
permutation b1rr t1 b2rr i2 e2 c1 e1 orphans
permutation b1s t1 b2s i2 e2 c1 e1 orphans
permutation b1rc b2rc i2 e2 c1 e1 orphans
permutation b1rc t1 c1o b2rc u2 e2 e1 orphans

# With TIME CONFLICT ADJUST, we get a later system time instead.
permutation b1rc t1 b2rc ua2 e2 ua1 e1 show
permutation b1rr t1 b2rr ua2 e2 ua1 e1 show
permutation b1s t1 b2s ua2 e2 ua1 e1 show
permutation b1rc t1 b2rc ua2 ua1 e2 e1 show
permutation b1rc t1 b2rc ua2 e2 da1 ia1 e1 show
permutation b1rc t1 b2rc da2 e2 ia1 e1 show
permutation b1rr t1 b2rr da2 e2 ia1 e1 show
permutation b1s t1 b2s da2 e2 ia1 e1 show
permutation b1rc t1 b2rc da2 e2 ka1 e1 show
# This one can't be foreseen, so it's an error even then.
permutation b1rc t1 b2rc da2 ia1 e2 e1 show

# The other transaction has exactly the same system time as ours.  That's a
# conflict, too.
permutation b1rc t1 b2rc da2 u2 e2 ia1 time1 u1 e1 show

# The key of a deferrable constraint is checked again at the end.
permutation b1rc t1 b2rc dd2 e2 id1 e1
permutation b1rc t1 b2rc dd2 id1 e2 e1
permutation b1rc t1 b2rc dd2 id1 r2 e1
permutation b1rc b2rc dd2 e2 id1 e1

# For a key with a period, only overlapping periods matter.
permutation b1rc t1 b2rc dp2 e2 ip1 e1
permutation b1rc t1 b2rc dp2 ip1 e2 e1
permutation b1rc t1 b2rc dp2 e2 ip1o e1
permutation b1rc t1 b2rc dp2 e2 pp1 e1
permutation b1rc b2rc dp2 e2 ip1 e1

# The horizon is before all system times of transactions that our snapshot
# doesn't see, even if they are finished.
permutation b2rc u2 hz1 e2 hz1 hzshow
permutation b1rr hz1 b2rc u2 e2 hz1 e1 hz1 hzshow
permutation b1rc hz1 b2rc u2 e2 hz1 e1 hzshow
permutation b1rr sn1 b2rc u2 hz1 e2 hz1 e1 hzshow
permutation cur b2rc u2 e2 fetch ccur hzshow
