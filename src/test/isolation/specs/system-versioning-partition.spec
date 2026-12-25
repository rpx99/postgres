# System-versioned partitioned tables
#
# Step "t1" gives the first transaction an earlier system time than the second
# one has.
#
# "seamless" is true for a version that ends when the next one starts, "bad"
# shows keys that existed twice at the same time.

setup
{
    CREATE TABLE tick (id int) WITH SYSTEM VERSIONING;
    CREATE TABLE pt (id int, k int, x text, PRIMARY KEY (id, k))
      PARTITION BY LIST (k) WITH SYSTEM VERSIONING;
    CREATE TABLE pt1 PARTITION OF pt FOR VALUES IN (1);
    CREATE TABLE pt2 PARTITION OF pt FOR VALUES IN (2);
    CREATE TABLE pt3 (LIKE pt INCLUDING ALL);
    CREATE TABLE pt4 PARTITION OF pt FOR VALUES IN (4) PARTITION BY LIST (k);
    CREATE TABLE pt44 PARTITION OF pt4 DEFAULT;
    INSERT INTO pt VALUES (1, 1, 'a'), (2, 2, 'b'), (4, 4, 'd');
    INSERT INTO pt3 VALUES (3, 3, 'c');

    -- All versions, no matter which history has them.  The histories come and
    -- go, so this can't be a view.
    CREATE FUNCTION versions()
      RETURNS TABLE (tab regclass, id int, k int, x text, s timestamptz, e timestamptz)
      LANGUAGE plpgsql AS $$
    DECLARE t regclass;
    BEGIN
      FOR t IN SELECT oid FROM pg_class
        WHERE relname ~ '^pt[1-4]*(_history)?$' AND relkind = 'r' ORDER BY relname
      LOOP
        RETURN QUERY EXECUTE format('SELECT %L::regclass, id, k, x, sys_start, sys_end FROM %s', t, t);
      END LOOP;
    END $$;
}

teardown
{
    DROP FUNCTION versions;
    DROP TABLE pt, tick;
    DROP TABLE IF EXISTS pt1, pt3, pt4;
}

session s1
step b1rc	{ BEGIN ISOLATION LEVEL READ COMMITTED; }
step b1rr	{ BEGIN ISOLATION LEVEL REPEATABLE READ; }
step b1s	{ BEGIN ISOLATION LEVEL SERIALIZABLE; }
step t1		{ INSERT INTO tick VALUES (1); }
step m1		{ UPDATE pt SET k = 2 WHERE id = 1; }
step x1		{ UPDATE pt SET x = x || ' s1' WHERE id = 1; }
step xp1	{ UPDATE pt1 SET x = x || ' s1' WHERE id = 1; }
step xp3	{ UPDATE pt3 SET x = x || ' s1' WHERE id = 3; }
step xp4	{ UPDATE pt44 SET x = x || ' s1' WHERE id = 4; }
step i1		{ INSERT INTO pt VALUES (1, 1, 'again'); }
step ip1	{ INSERT INTO pt1 VALUES (1, 1, 'again'); }
step i3		{ INSERT INTO pt VALUES (3, 3, 'again'); }
step c1		{ COMMIT; }

session s2
step b2rc	{ BEGIN ISOLATION LEVEL READ COMMITTED; }
step b2rr	{ BEGIN ISOLATION LEVEL REPEATABLE READ; }
step b2s	{ BEGIN ISOLATION LEVEL SERIALIZABLE; }
step m2		{ UPDATE pt SET k = 2 WHERE id = 1; }
step x2		{ UPDATE pt SET x = x || ' s2' WHERE id = 1; }
step d2		{ DELETE FROM pt WHERE id = 1; }
step d3		{ DELETE FROM pt3; }
step attach	{ ALTER TABLE pt ATTACH PARTITION pt3 FOR VALUES IN (3); }
step detach	{ ALTER TABLE pt DETACH PARTITION pt1; }
step detach4	{ ALTER TABLE pt DETACH PARTITION pt4; }
step suspend	{ ALTER TABLE pt SET SYSTEM VERSIONING SUSPEND; }
step resume	{ ALTER TABLE pt SET SYSTEM VERSIONING RESUME; }
step c2		{ COMMIT; }
step r2		{ ROLLBACK; }
step show
{
    SELECT tab, id, k, x,
        lead(s, 1, 'infinity') OVER w = e AS seamless
      FROM versions() WINDOW w AS (PARTITION BY id ORDER BY s) ORDER BY id, s;
    SELECT DISTINCT a.id, a.k AS bad FROM versions() a JOIN versions() b USING (id, k)
      WHERE a.s <> b.s AND a.s < b.e AND b.s < a.e;
}

# a row moves to another partition while another transaction changes it
permutation b1rc b2rc m2 x1 c2 c1 show
permutation b1rr b2rr m2 x1 c2 c1 show
permutation b1s b2s m2 x1 c2 c1 show
permutation b1rc b2rc x2 m1 c2 c1 show
permutation b1rr b2rr x2 m1 c2 c1 show
permutation b1s b2s x2 m1 c2 c1 show
permutation b1rc b2rc m2 x1 r2 c1 show
permutation b1rc b2rc m2 xp1 c2 c1 show

# the same with a time conflict
permutation b1rc t1 b2rc m2 c2 x1 c1 show
permutation b1rr t1 b2rr m2 c2 x1 c1 show
permutation b1s t1 b2s m2 c2 x1 c1 show
permutation b1rc t1 b2rc x2 c2 m1 c1 show
# the key exists in the common history
permutation b1rc t1 b2rc m2 c2 i1 c1 show
permutation b1rc t1 b2rc d2 c2 ip1 c1 show
permutation b1rc t1 b2rc d2 ip1 c2 c1 show

# DETACH waits for changes, and moves their old versions
permutation b1rc x1 detach c1 show
permutation b1rc xp1 detach c1 show
permutation b1rc xp4 detach4 c1 show
# others wait for DETACH, and write to the right history
permutation b1rc b2rc detach xp1 c2 c1 show
permutation b1rr b2rc detach xp1 c2 c1 show
permutation b1s b2rc detach xp1 c2 c1 show
permutation b1rc b2rc detach x1 c2 c1 show
permutation b1rc b2rc detach xp1 r2 c1 show
permutation b1rc b2rc detach4 xp4 c2 c1 show
# conflicts are found in the new history
permutation b1rc t1 d2 detach ip1 c1 show
permutation b1rr t1 d2 detach ip1 c1 show

# ATTACH waits for changes, and takes over their old versions
permutation b1rc xp3 attach c1 show
# others wait for ATTACH, and write to the right history
permutation b1rc b2rc attach xp3 c2 c1 show
permutation b1rr b2rc attach xp3 c2 c1 show
permutation b1s b2rc attach xp3 c2 c1 show
permutation b1rc b2rc attach xp3 r2 c1 show
# conflicts are found in the common history
permutation b1rc t1 d3 attach i3 c1 show
permutation b1rr t1 d3 attach i3 c1 show

# SUSPEND and RESUME wait for those who change a partition directly
permutation b1rc xp1 suspend c1 resume show
permutation b1rc suspend xp4 resume c1 show
permutation b1rc b2rc suspend xp1 resume c2 c1 show
