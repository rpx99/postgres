# Concurrent INSERT ... ON OVERLAP
#
# A command that meets a period that another transaction has occupied, or a
# row that it has changed, waits for that transaction.  If it commits, then
#
# - without ON OVERLAP, or with ON OVERLAP ERROR, we get an exclusion
#   violation as always, if the period is still occupied;
#
# - with REPLACE or FILL, the command starts over with a new snapshot in READ
#   COMMITTED mode, and we get a serialization failure at the other isolation
#   levels.  The command was fitted to rows that no longer look like that, and
#   to fit it to rows that its snapshot does not show would overwrite or
#   ignore a change that nobody has seen.
#
# If the other transaction rolls back, the command proceeds normally.

setup
{
  CREATE TABLE fit (
    id int4range,
    valid_at int4range,
    price int NOT NULL,
    PRIMARY KEY (id, valid_at WITHOUT OVERLAPS)
  );
  INSERT INTO fit VALUES ('[1,1]', '[10,20)', 1);
}

teardown
{
  DROP TABLE fit;
}

session s1
step s1b	{ BEGIN; }
step s1rep	{ INSERT INTO fit VALUES ('[1,1]', '[12,30)', 2) ON OVERLAP REPLACE; }
step s1fill	{ INSERT INTO fit VALUES ('[1,1]', '[12,30)', 2) ON OVERLAP FILL; }
step s1ins	{ INSERT INTO fit VALUES ('[1,1]', '[20,30)', 2); }
step s1upd	{ UPDATE fit FOR PORTION OF valid_at FROM 12 TO 14 SET price = 2 WHERE id = '[1,1]'; }
step s1until	{ UPDATE fit FOR PORTION OF valid_at FROM 12 UNTIL CHANGED SET price = 2 WHERE id = '[1,1]'; }
step s1del	{ DELETE FROM fit FOR PORTION OF valid_at FROM 12 TO 14 WHERE id = '[1,1]'; }
step s1delall	{ DELETE FROM fit; }
step s1c	{ COMMIT; }
step s1r	{ ROLLBACK; }

session s2
step s2rc	{ BEGIN ISOLATION LEVEL READ COMMITTED; }
step s2rr	{ BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT 1 AS snapshot; }
step s2ser	{ BEGIN ISOLATION LEVEL SERIALIZABLE; SELECT 1 AS snapshot; }
step s2rep	{ INSERT INTO fit VALUES ('[1,1]', '[5,25)', 3) ON OVERLAP REPLACE; }
step s2fill	{ INSERT INTO fit VALUES ('[1,1]', '[5,25)', 3) ON OVERLAP FILL; }
step s2err	{ INSERT INTO fit VALUES ('[1,1]', '[22,25)', 3) ON OVERLAP ERROR; }
step s2until	{ UPDATE fit FOR PORTION OF valid_at FROM 13 UNTIL CHANGED SET price = 3 WHERE id = '[1,1]'; }
step s2c	{ COMMIT; }

session s3
step s3show	{ SELECT valid_at, price FROM fit ORDER BY valid_at; }


# READ COMMITTED: the other transaction commits
permutation s1b s2rc s1rep s2rep s1c s2c s3show
permutation s1b s2rc s1rep s2fill s1c s2c s3show
permutation s1b s2rc s1fill s2rep s1c s2c s3show
permutation s1b s2rc s1fill s2fill s1c s2c s3show
permutation s1b s2rc s1ins s2rep s1c s2c s3show
permutation s1b s2rc s1ins s2fill s1c s2c s3show
permutation s1b s2rc s1upd s2rep s1c s2c s3show
permutation s1b s2rc s1upd s2fill s1c s2c s3show
permutation s1b s2rc s1until s2rep s1c s2c s3show
permutation s1b s2rc s1until s2fill s1c s2c s3show
permutation s1b s2rc s1del s2rep s1c s2c s3show
permutation s1b s2rc s1del s2fill s1c s2c s3show
permutation s1b s2rc s1delall s2rep s1c s2c s3show
permutation s1b s2rc s1delall s2fill s1c s2c s3show
permutation s1b s2rc s1rep s2until s1c s2c s3show
permutation s1b s2rc s1upd s2until s1c s2c s3show
permutation s1b s2rc s1del s2until s1c s2c s3show
permutation s1b s2rc s1rep s2err s1c s2c s3show
permutation s1b s2rc s1fill s2err s1c s2c s3show
permutation s1b s2rc s1ins s2err s1c s2c s3show

# READ COMMITTED: the other transaction rolls back
permutation s1b s2rc s1rep s2rep s1r s2c s3show
permutation s1b s2rc s1rep s2fill s1r s2c s3show
permutation s1b s2rc s1fill s2rep s1r s2c s3show
permutation s1b s2rc s1fill s2fill s1r s2c s3show
permutation s1b s2rc s1upd s2rep s1r s2c s3show
permutation s1b s2rc s1upd s2fill s1r s2c s3show
permutation s1b s2rc s1ins s2err s1r s2c s3show

# REPEATABLE READ: the other transaction commits
permutation s1b s2rr s1rep s2rep s1c s2c s3show
permutation s1b s2rr s1rep s2fill s1c s2c s3show
permutation s1b s2rr s1fill s2rep s1c s2c s3show
permutation s1b s2rr s1fill s2fill s1c s2c s3show
permutation s1b s2rr s1ins s2rep s1c s2c s3show
permutation s1b s2rr s1ins s2fill s1c s2c s3show
permutation s1b s2rr s1upd s2rep s1c s2c s3show
permutation s1b s2rr s1upd s2fill s1c s2c s3show
permutation s1b s2rr s1until s2rep s1c s2c s3show
permutation s1b s2rr s1until s2fill s1c s2c s3show
permutation s1b s2rr s1del s2rep s1c s2c s3show
permutation s1b s2rr s1del s2fill s1c s2c s3show
permutation s1b s2rr s1delall s2rep s1c s2c s3show
permutation s1b s2rr s1delall s2fill s1c s2c s3show
permutation s1b s2rr s1rep s2until s1c s2c s3show
permutation s1b s2rr s1upd s2until s1c s2c s3show
permutation s1b s2rr s1del s2until s1c s2c s3show
permutation s1b s2rr s1rep s2err s1c s2c s3show
permutation s1b s2rr s1fill s2err s1c s2c s3show
permutation s1b s2rr s1ins s2err s1c s2c s3show

# REPEATABLE READ: the other transaction rolls back
permutation s1b s2rr s1rep s2rep s1r s2c s3show
permutation s1b s2rr s1rep s2fill s1r s2c s3show
permutation s1b s2rr s1fill s2rep s1r s2c s3show
permutation s1b s2rr s1fill s2fill s1r s2c s3show
permutation s1b s2rr s1upd s2rep s1r s2c s3show
permutation s1b s2rr s1upd s2fill s1r s2c s3show
permutation s1b s2rr s1ins s2err s1r s2c s3show

# SERIALIZABLE: the other transaction commits
permutation s1b s2ser s1rep s2rep s1c s2c s3show
permutation s1b s2ser s1rep s2fill s1c s2c s3show
permutation s1b s2ser s1fill s2rep s1c s2c s3show
permutation s1b s2ser s1fill s2fill s1c s2c s3show
permutation s1b s2ser s1ins s2rep s1c s2c s3show
permutation s1b s2ser s1ins s2fill s1c s2c s3show
permutation s1b s2ser s1upd s2rep s1c s2c s3show
permutation s1b s2ser s1upd s2fill s1c s2c s3show
permutation s1b s2ser s1until s2rep s1c s2c s3show
permutation s1b s2ser s1until s2fill s1c s2c s3show
permutation s1b s2ser s1del s2rep s1c s2c s3show
permutation s1b s2ser s1del s2fill s1c s2c s3show
permutation s1b s2ser s1delall s2rep s1c s2c s3show
permutation s1b s2ser s1delall s2fill s1c s2c s3show
permutation s1b s2ser s1rep s2until s1c s2c s3show
permutation s1b s2ser s1upd s2until s1c s2c s3show
permutation s1b s2ser s1del s2until s1c s2c s3show
permutation s1b s2ser s1rep s2err s1c s2c s3show
permutation s1b s2ser s1fill s2err s1c s2c s3show
permutation s1b s2ser s1ins s2err s1c s2c s3show

# SERIALIZABLE: the other transaction rolls back
permutation s1b s2ser s1rep s2rep s1r s2c s3show
permutation s1b s2ser s1rep s2fill s1r s2c s3show
permutation s1b s2ser s1fill s2rep s1r s2c s3show
permutation s1b s2ser s1fill s2fill s1r s2c s3show
permutation s1b s2ser s1upd s2rep s1r s2c s3show
permutation s1b s2ser s1upd s2fill s1r s2c s3show
permutation s1b s2ser s1ins s2err s1r s2c s3show

# The other transaction commits before the command starts, but after the
# snapshot was taken
permutation s2rr s1rep s2rep s2c s3show
permutation s2rr s1rep s2fill s2c s3show
permutation s2rr s1fill s2rep s2c s3show
permutation s2rr s1fill s2fill s2c s3show
permutation s2rr s1upd s2rep s2c s3show
permutation s2rr s1upd s2fill s2c s3show
permutation s2rr s1del s2rep s2c s3show
permutation s2rr s1del s2fill s2c s3show
permutation s2ser s1rep s2rep s2c s3show
permutation s2ser s1rep s2fill s2c s3show
permutation s2ser s1fill s2rep s2c s3show
permutation s2ser s1fill s2fill s2c s3show
permutation s2ser s1upd s2rep s2c s3show
permutation s2ser s1upd s2fill s2c s3show
permutation s2ser s1del s2rep s2c s3show
permutation s2ser s1del s2fill s2c s3show

# With READ COMMITTED each command has its own snapshot, so nothing is wrong
permutation s2rc s1rep s2rep s2c s3show
permutation s2rc s1rep s2fill s2c s3show
permutation s2rc s1fill s2rep s2c s3show
permutation s2rc s1fill s2fill s2c s3show
permutation s2rc s1upd s2rep s2c s3show
permutation s2rc s1upd s2fill s2c s3show
permutation s2rc s1del s2rep s2c s3show
permutation s2rc s1del s2fill s2c s3show
