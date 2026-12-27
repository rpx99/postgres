# Starting a command over after a concurrent change
#
# In READ COMMITTED mode, a command that must not follow the update chain (see
# for-portion-of-conflict.spec) starts over with a new snapshot if it has not
# changed anything yet.  If it has, it must fail.  Nothing may happen twice.
#
# In each permutation s1 changes a row first and s2 waits for it.

setup
{
  CREATE TABLE prices (
    id int NOT NULL,
    price int NOT NULL,
    a date,
    b date,
    PERIOD FOR valid_at (a, b),
    sys_start timestamptz GENERATED ALWAYS AS ROW START,
    sys_end timestamptz GENERATED ALWAYS AS ROW END,
    PERIOD FOR SYSTEM_TIME (sys_start, sys_end)
  ) WITH SYSTEM VERSIONING;
  INSERT INTO prices VALUES (1, 5, '2020-01-01', '2030-01-01'),
                            (2, 5, '2020-01-01', '2030-01-01');
  CREATE TABLE audit (msg text);

  CREATE FUNCTION writes(int) RETURNS int LANGUAGE plpgsql VOLATILE AS $$
    BEGIN INSERT INTO audit VALUES ('called for ' || $1); RETURN $1; END $$;
  CREATE FUNCTION change(int) RETURNS int LANGUAGE plpgsql AS $$
    DECLARE r int;
    BEGIN
      UPDATE prices FOR PORTION OF valid_at FROM '2026-01-01' TO '2027-01-01'
        SET price = price + 10 WHERE id = $1 RETURNING price INTO r;
      RETURN r;
    END $$;
  CREATE FUNCTION change_sql(int) RETURNS int LANGUAGE sql AS $$
    UPDATE prices FOR PORTION OF valid_at FROM '2026-01-01' TO '2027-01-01'
      SET price = price + 10 WHERE id = $1 RETURNING price;
    $$;
  CREATE FUNCTION stmt_trig() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN INSERT INTO audit VALUES (TG_WHEN || ' ' || TG_LEVEL); RETURN NEW; END $$;
}

teardown
{
  DROP TABLE prices, audit;
  DROP FUNCTION writes, change, change_sql, stmt_trig;
}

session s1
step s1b	{ BEGIN; }
step s1upd	{ UPDATE prices FOR PORTION OF valid_at FROM '2025-01-01' TO '2026-01-01' SET price = 8 WHERE id = 1; }
step s1upd2	{ UPDATE prices FOR PORTION OF valid_at FROM '2025-01-01' TO '2026-01-01' SET price = 8 WHERE id = 2; }
step s1c	{ COMMIT; }
step s1after	{ CREATE TRIGGER t AFTER UPDATE ON prices FOR EACH STATEMENT EXECUTE FUNCTION stmt_trig(); }
step s1before	{ CREATE TRIGGER t BEFORE UPDATE ON prices FOR EACH STATEMENT EXECUTE FUNCTION stmt_trig(); }
step s1rule	{ CREATE RULE r AS ON UPDATE TO prices DO ALSO INSERT INTO audit VALUES ('rule'); }

session s2
step s2b	{ BEGIN; }
step s2ret	{ UPDATE prices FOR PORTION OF valid_at FROM '2026-01-01' TO '2027-01-01' SET price = price + 10 WHERE id = 1 RETURNING id, price, a, b; }
step s2both	{ UPDATE prices FOR PORTION OF valid_at FROM '2026-01-01' TO '2027-01-01' SET price = price + 10; }
step s2writes	{ UPDATE prices FOR PORTION OF valid_at FROM '2026-01-01' TO '2027-01-01' SET price = price + 10 WHERE writes(id) = 1; }
step s2plpgsql	{ SELECT change(1); }
step s2sql	{ SELECT change_sql(1); }
step s2prep	{ PREPARE p(int) AS UPDATE prices FOR PORTION OF valid_at FROM '2026-01-01' TO '2027-01-01' SET price = price + 10 WHERE id = $1 RETURNING price; }
step s2exec	{ EXECUTE p(1); }
step s2cte	{ WITH w AS (UPDATE prices FOR PORTION OF valid_at FROM '2026-01-01' TO '2027-01-01' SET price = price + 10 WHERE id = 1 RETURNING price) SELECT * FROM w; }
step s2first	{ INSERT INTO prices VALUES (3, 5, '2020-01-01', '2030-01-01'); }
step s2c	{ COMMIT; }

session s3
step s3b	{ BEGIN; }
step s3upd	{ UPDATE prices FOR PORTION OF valid_at FROM '2028-01-01' TO '2029-01-01' SET price = price + 100 WHERE id = 1; }
step s3c	{ COMMIT; }

session s4
step show	{ SELECT id, price, a, b FROM prices ORDER BY id, a; }
step audit	{ SELECT msg, count(*) FROM audit GROUP BY msg ORDER BY msg; }
step check	{ SELECT * FROM pg_check_versioning('prices'); }

# It works, and rows are returned only once
permutation s1b s1upd s2ret s1c show check
permutation s1b s1upd s2plpgsql s1c show
permutation s1b s1upd s2prep s2exec s1c show
# more than once in a row
permutation s1b s1upd s3b s3upd s2ret s1c s3c show check
# AFTER STATEMENT triggers fire only once
permutation s1after s1b s1upd s2ret s1c show audit
# Too late: another row was already changed
permutation s1b s1upd2 s2both s1c show
# The first row was the one in conflict, so both are changed
permutation s1b s1upd s2both s1c show check
# A function or trigger has already changed something
permutation s1b s1upd s2writes s1c show audit
permutation s1before s1b s1upd s2ret s1c show audit
# Not supported
permutation s1b s1upd s2sql s1c show
permutation s1b s1upd s2cte s1c show
permutation s1rule s1b s1upd s2both s1c show audit
# The system time is already in use, and too early
permutation s2b s2first s1b s1upd s1c s2ret s2c show check
# It has been taken by the command itself, so it gets a new one
permutation s2b s1b s1upd s2ret s1c s2c show check
