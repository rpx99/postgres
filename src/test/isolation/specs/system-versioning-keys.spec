# Time conflicts of system-versioned tables: unique keys and foreign keys
#
# As in system-versioning.spec, step "t1" gives the first transaction an
# earlier system time than the second one has.  What happens in the second
# transaction must not contradict what the first one does, even if the rows
# that the second one has changed are gone.
#
# "bad" shows keys that existed twice at the same time.  "orphans" shows rows
# that referenced a row that did not exist at that time.

setup
{
    CREATE TABLE tick (id int) WITH SYSTEM VERSIONING;

    -- no primary key, but all sorts of other ones
    CREATE TABLE uq (id int, email text UNIQUE,
      code int UNIQUE NULLS NOT DISTINCT, note text) WITH SYSTEM VERSIONING;
    CREATE UNIQUE INDEX uq_id ON uq (id);
    INSERT INTO uq VALUES (1, 'a', NULL), (2, 'b', 2);
    CREATE TABLE uqa (id int PRIMARY KEY, email text UNIQUE)
      WITH SYSTEM VERSIONING (TIME CONFLICT ADJUST);
    INSERT INTO uqa VALUES (1, 'a');
    CREATE TABLE uqd (id int PRIMARY KEY,
      email text UNIQUE DEFERRABLE INITIALLY DEFERRED) WITH SYSTEM VERSIONING;
    INSERT INTO uqd VALUES (1, 'a');

    CREATE TABLE p (id int PRIMARY KEY, x text) WITH SYSTEM VERSIONING;
    CREATE TABLE cna (id int, pid int REFERENCES p) WITH SYSTEM VERSIONING;
    CREATE TABLE cr (id int, pid int REFERENCES p ON DELETE RESTRICT
      ON UPDATE RESTRICT) WITH SYSTEM VERSIONING;
    CREATE TABLE cc (id int, pid int REFERENCES p ON DELETE CASCADE
      ON UPDATE CASCADE) WITH SYSTEM VERSIONING;
    CREATE TABLE cn (id int, pid int REFERENCES p ON DELETE SET NULL
      ON UPDATE SET NULL) WITH SYSTEM VERSIONING;
    CREATE TABLE cdef (id int, pid int DEFAULT 9 REFERENCES p
      DEFERRABLE INITIALLY DEFERRED) WITH SYSTEM VERSIONING;
    INSERT INTO p VALUES (1), (2), (3), (4), (5), (9);

    CREATE TABLE pa (id int PRIMARY KEY, x text)
      WITH SYSTEM VERSIONING (TIME CONFLICT ADJUST);
    CREATE TABLE ca (id int, pid int REFERENCES pa ON DELETE CASCADE)
      WITH SYSTEM VERSIONING (TIME CONFLICT ADJUST);
    INSERT INTO pa VALUES (1), (2);
    INSERT INTO ca VALUES (1, 1), (2, 2);

    CREATE TABLE tp (id int4range, a date, b date, PERIOD FOR v (a, b),
      PRIMARY KEY (id, v WITHOUT OVERLAPS)) WITH SYSTEM VERSIONING;
    CREATE TABLE tc (id int, pid int4range, a date, b date,
      PERIOD FOR v (a, b),
      FOREIGN KEY (pid, PERIOD v) REFERENCES tp (id, PERIOD v)
      ON DELETE CASCADE) WITH SYSTEM VERSIONING;
    INSERT INTO tp VALUES ('[1,2)', '2020-01-01', '2021-01-01');

    CREATE VIEW keys AS
      SELECT 'uq' AS t, k, sys_start AS s, sys_end AS e
      FROM (SELECT id, email, code, sys_start, sys_end FROM uq UNION ALL
            SELECT id, email, code, sys_start, sys_end FROM uq_history) x,
        unnest(ARRAY['id ' || id, 'email ' || email,
                     'code ' || coalesce(code::text, 'null')]) k
      UNION ALL SELECT 'uqa', email, sys_start, sys_end FROM uqa
      UNION ALL SELECT 'uqa', email, sys_start, sys_end FROM uqa_history
      UNION ALL SELECT 'uqd', email, sys_start, sys_end FROM uqd
      UNION ALL SELECT 'uqd', email, sys_start, sys_end FROM uqd_history;
    CREATE FUNCTION orphans(child text, parent text)
      RETURNS TABLE (id int, pid int) LANGUAGE plpgsql AS $$
    BEGIN
      RETURN QUERY EXECUTE format('
        SELECT id, pid
        FROM (SELECT id, pid, sys_start AS s, sys_end AS e FROM %1$I
              UNION ALL SELECT id, pid, sys_start, sys_end FROM %2$I) c
        WHERE pid IS NOT NULL AND NOT tstzmultirange(tstzrange(s, e)) <@ (
          SELECT coalesce(range_agg(tstzrange(sys_start, sys_end)), tstzmultirange())
          FROM (SELECT id, sys_start, sys_end FROM %3$I
                UNION ALL SELECT id, sys_start, sys_end FROM %4$I) p
          WHERE p.id = c.pid)', child, child || '_history',
        parent, parent || '_history');
    END $$;
}

teardown
{
    DROP FUNCTION orphans;
    DROP VIEW keys;
    DROP TABLE tick, uq, uqa, uqd, cna, cr, cc, cn, cdef, p, ca, pa, tc, tp;
}

session s1
setup       { SET client_min_messages = error; }
step b1rc   { BEGIN ISOLATION LEVEL READ COMMITTED; }
step b1rr   { BEGIN ISOLATION LEVEL REPEATABLE READ; }
step b1s    { BEGIN ISOLATION LEVEL SERIALIZABLE; }
step t1     { INSERT INTO tick VALUES (1); }
step iemail { INSERT INTO uq VALUES (11, 'a', 11); }
step iid    { INSERT INTO uq VALUES (1, 'x', 11); }
step inull  { INSERT INTO uq VALUES (11, 'x', NULL); }
step iother { INSERT INTO uq VALUES (11, NULL, 11); }
step uemail { UPDATE uq SET email = 'a' WHERE id = 2; }
step unote  { UPDATE uq SET note = 'n' WHERE id = 2; }
step ia     { INSERT INTO uqa VALUES (11, 'a'); }
step id     { INSERT INTO uqd VALUES (11, 'a'); }
step d1     { DELETE FROM p WHERE id = 1; }
step d2     { DELETE FROM p WHERE id = 2; }
step d3     { DELETE FROM p WHERE id = 3; }
step d4     { DELETE FROM p WHERE id = 4; }
step d5     { DELETE FROM p WHERE id = 5; }
step k1     { UPDATE p SET id = 11 WHERE id = 1; }
step k3     { UPDATE p SET id = 13 WHERE id = 3; }
step x1     { UPDATE p SET x = 'x' WHERE id = 1; }
step di5    { DELETE FROM p WHERE id = 5; INSERT INTO p VALUES (5); }
step da1    { DELETE FROM pa WHERE id = 1; }
step ua2    { UPDATE pa SET x = 'x' WHERE id = 2; }
step dt     { DELETE FROM tp; }
step dtp    { DELETE FROM tp FOR PORTION OF v FROM '2020-06-01' TO '2020-07-01'; }
step dtq    { DELETE FROM tp FOR PORTION OF v FROM '2020-10-01' TO '2020-11-01'; }
step e1     { COMMIT; }

session s2
setup       { SET client_min_messages = error; }
step b2rc   { BEGIN ISOLATION LEVEL READ COMMITTED; }
step b2rr   { BEGIN ISOLATION LEVEL REPEATABLE READ; }
step b2s    { BEGIN ISOLATION LEVEL SERIALIZABLE; }
step duq    { DELETE FROM uq WHERE id = 1; }
step duqa   { DELETE FROM uqa WHERE id = 1; }
step duqd   { DELETE FROM uqd WHERE id = 1; }
step ic     { INSERT INTO cna VALUES (1, 1); INSERT INTO cr VALUES (2, 2); INSERT INTO cc VALUES (3, 3); INSERT INTO cn VALUES (4, 4); INSERT INTO cdef VALUES (5, 5); }
step dc     { DELETE FROM cna; DELETE FROM cr; DELETE FROM cc; DELETE FROM cn; DELETE FROM cdef; }
step ica    { INSERT INTO ca VALUES (3, 1); }
step dca    { DELETE FROM ca WHERE id = 3; }
step up1    { UPDATE pa SET x = 'y' WHERE id = 1; }
step up2    { UPDATE pa SET x = 'y' WHERE id = 2; }
step itc    { INSERT INTO tc VALUES (1, '[1,2)', '2020-06-01', '2020-08-01'); }
step dtc    { DELETE FROM tc; }
step c2     { COMMIT; }
step e2     { COMMIT; }
step r2     { ROLLBACK; }

session s3
step bad
{
    SELECT DISTINCT a.t, a.k FROM keys a JOIN keys b USING (t, k)
    WHERE a.s <> b.s AND a.s < b.e AND b.s < a.e;
}
step orphans
{
    SELECT string_agg(id::text, ',' ORDER BY id) AS parents FROM p;
    SELECT c.*, o.* FROM unnest(ARRAY['cna', 'cr', 'cc', 'cn', 'cdef']) c, orphans(c, 'p') o
    UNION ALL SELECT 'ca', * FROM orphans('ca', 'pa');
}
step torphans
{
    SELECT count(*) AS parents FROM tp;
    SELECT c.id FROM tc_history c WHERE NOT c.v <@ (
      SELECT coalesce(range_agg(p.v), datemultirange())
      FROM (SELECT id, v, sys_start, sys_end FROM tp UNION ALL
            SELECT id, v, sys_start, sys_end FROM tp_history) p
      WHERE p.id = c.pid AND p.sys_start <= c.sys_start AND c.sys_end <= p.sys_end);
}

# The other transaction has given up a key that isn't the primary key.
permutation b1rc t1 b2rc duq e2 iemail e1 bad
permutation b1rr t1 b2rr duq e2 iemail e1 bad
permutation b1s t1 b2s duq e2 iemail e1 bad
permutation b1rc t1 b2rc duq iemail e2 e1 bad
permutation b1rc t1 b2rc duq iemail r2 e1 bad
permutation b1rc t1 b2rc duq e2 iid e1 bad
permutation b1rc t1 b2rc duq e2 inull e1 bad
permutation b1rc t1 b2rc duq e2 uemail e1 bad
# Neither other keys nor other columns matter.
permutation b1rc t1 b2rc duq e2 iother e1 bad
permutation b1rc t1 b2rc duq e2 unote e1 bad
permutation b1rc b2rc duq e2 iemail e1 bad
# With TIME CONFLICT ADJUST, we get a later system time instead.
permutation b1rc t1 b2rc duqa e2 ia e1 bad
# This one can't be foreseen, so it's an error even then.
permutation b1rc t1 b2rc duqa ia e2 e1 bad
# The key of a deferrable constraint is checked again at the end.
permutation b1rc t1 b2rc duqd e2 id e1 bad
permutation b1rc t1 b2rc duqd id e2 e1 bad
permutation b1rc t1 b2rc duqd id r2 e1 bad

# The other transaction has referenced the row at a later time.  Its own rows
# are gone, but they must not become orphans.
permutation b1rc t1 b2rc ic c2 dc d1 e1 orphans
permutation b1rr t1 b2rr ic c2 dc d1 e1 orphans
permutation b1s t1 b2s ic c2 dc d1 e1 orphans
permutation b1rc t1 b2rc ic c2 dc d2 e1 orphans
permutation b1rc t1 b2rc ic c2 dc d3 e1 orphans
permutation b1rc t1 b2rc ic c2 dc d4 e1 orphans
permutation b1rc t1 b2rc ic c2 dc d5 e1 orphans
permutation b1rc t1 b2rc ic c2 dc k1 e1 orphans
permutation b1rc t1 b2rc ic c2 dc k3 e1 orphans
# We have to wait for it.
permutation b1rc ic t1 b2rc dc d1 e2 e1 orphans
permutation b1rc ic t1 b2rc dc d3 e2 e1 orphans
permutation b1rc ic t1 b2rc dc d1 r2 e1 orphans
# The rows are still there.
permutation b1rc t1 b2rc ic e2 d3 e1 orphans
permutation b1rc t1 b2rc ic e2 d4 e1 orphans
# The key stays.
permutation b1rc t1 b2rc ic c2 dc x1 e1 orphans
permutation b1rc t1 b2rc ic c2 dc di5 e1 orphans
# Our system time is the later one.
permutation ic dc b1rc d1 d2 d3 d4 d5 e1 orphans
permutation ic b1rc t1 d3 d4 e1 orphans

# With TIME CONFLICT ADJUST, the system time of the removal counts, not the one
# the transaction has started with.
permutation b1rc t1 b2rc ica c2 dca up1 da1 e1 orphans
permutation b1rc t1 b2rc ica c2 dca up2 ua2 da1 e1 orphans
permutation b1rc t1 b2rc ica c2 dca da1 e1 orphans
permutation b1rc t1 b2rc up1 e2 da1 e1 orphans

# For foreign keys with a period, only the lost part of it matters.
permutation b1rc t1 b2rc itc c2 dtc dt e1 torphans
permutation b1rr t1 b2rr itc c2 dtc dt e1 torphans
permutation b1rc t1 b2rc itc c2 dtc dtp e1 torphans
permutation b1rc t1 b2rc itc c2 dtc dtq e1 torphans
permutation itc dtc b1rc dt e1 torphans
