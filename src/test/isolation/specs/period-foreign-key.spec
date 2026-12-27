# Foreign keys with periods, and concurrent changes of a portion of a row
#
# In READ COMMITTED, the check locks the rows that it finds.  If somebody has
# split one of them, its remaining parts are new rows, which the snapshot of the
# check doesn't contain, so it has to look again.

setup
{
  CREATE TABLE parent (id int4range, d1 date, d2 date, x int, PERIOD FOR p (d1, d2),
    PRIMARY KEY (id, p WITHOUT OVERLAPS));
  INSERT INTO parent VALUES ('[1,1]', '2020-01-01', '2021-01-01', 0);
  CREATE TABLE child (id int4range, d1 date, d2 date, PERIOD FOR p (d1, d2),
    FOREIGN KEY (id, PERIOD p) REFERENCES parent (id, PERIOD p));
  CREATE TABLE cparent (id int4range, d1 date, d2 date, x int, PERIOD FOR p (d1, d2),
    PRIMARY KEY (id, p WITHOUT OVERLAPS));
  INSERT INTO cparent SELECT * FROM parent;
  CREATE TABLE cchild (id int4range, d1 date, d2 date, x int, PERIOD FOR p (d1, d2),
    FOREIGN KEY (id, PERIOD p) REFERENCES cparent (id, PERIOD p) ON DELETE CASCADE);
  INSERT INTO cchild VALUES ('[1,1]', '2020-02-01', '2020-12-01', 0);
}

teardown
{
  DROP TABLE child, parent, cchild, cparent;
}

session s1
step b1		{ BEGIN; }
step upd1	{ UPDATE parent FOR PORTION OF p FROM '2020-02-01' TO '2020-03-01' SET x = 1; }
step upd1b	{ UPDATE parent FOR PORTION OF p FROM '2020-07-01' TO '2020-08-01' SET x = 2; }
step del1	{ DELETE FROM parent FOR PORTION OF p FROM '2020-02-01' TO '2020-03-01'; }
step split1	{ UPDATE cchild FOR PORTION OF p FROM '2020-05-01' TO '2020-06-01' SET x = 1; }
step rem1	{ DELETE FROM child; }
step c1		{ COMMIT; }
step r1		{ ROLLBACK; }

session s2
step b2		{ BEGIN; }
step rr2	{ BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT 1 AS x; }
step year2	{ INSERT INTO child VALUES ('[1,1]', '2020-01-01', '2021-01-01'); }
step june2	{ INSERT INTO child VALUES ('[1,1]', '2020-06-01', '2020-07-01'); }
step feb2	{ INSERT INTO child VALUES ('[1,1]', '2020-02-10', '2020-02-20'); }
step pdel2	{ DELETE FROM parent; }
step cdel2	{ DELETE FROM cparent FOR PORTION OF p FROM '2020-04-01' TO '2020-09-01'; }
step c2		{ COMMIT; }

session s3
step q		{ SELECT 'parent' AS t, id, p FROM parent UNION ALL SELECT 'child', id, p FROM child ORDER BY t, p; }
step cq		{ SELECT 'cparent' AS t, id, p, x FROM cparent UNION ALL SELECT 'cchild', id, p, x FROM cchild ORDER BY t, p; }

# the referenced row was split, but nothing is missing
permutation b1 upd1 year2 c1 q
permutation b1 upd1 june2 c1 q
permutation b1 upd1 upd1b year2 c1 q
permutation b1 upd1 year2 r1 q
# a part is gone
permutation b1 del1 june2 c1 q
permutation b1 del1 feb2 c1 q
permutation b1 del1 year2 c1 q
# a snapshot for the whole transaction can't see the new rows
permutation b1 rr2 upd1 year2 c1 c2 q
# deleting the referenced row, while the referencing one is deleted or split
permutation june2 b1 rem1 pdel2 c1 q
permutation june2 b1 rem1 pdel2 r1 q
permutation b1 split1 cdel2 c1 cq
permutation b2 june2 pdel2 c2 q
