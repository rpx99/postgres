# DELETE HISTORY, REDACT HISTORY and ERASE with concurrent changes of the table
#
# A concurrent change adds an old version that ERASE cannot see.  It must not
# survive, so ERASE has to fail at every isolation level.

setup
{
    CREATE TABLE e (id int PRIMARY KEY, name text) WITH SYSTEM VERSIONING;
    INSERT INTO e VALUES (1, 'a'), (2, 'a');
}
# another transaction, otherwise there is no old version
setup		{ UPDATE e SET name = 'b'; }

teardown
{
    DROP TABLE e;
}

session s1
step b1rc	{ BEGIN ISOLATION LEVEL READ COMMITTED; SELECT 1 AS one; }
step b1rr	{ BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT 1 AS one; }
step b1sr	{ BEGIN ISOLATION LEVEL SERIALIZABLE; SELECT 1 AS one; }
step erase1	{ ERASE FROM e WHERE id = 1; }
step delh1	{ DELETE HISTORY FROM e WHERE id = 1; }
step red1	{ REDACT HISTORY e (name) WHERE id = 1; }
step upd1	{ UPDATE e SET name = NULL WHERE id = 1; }
step c1		{ COMMIT; }

session s2
step b2rc	{ BEGIN ISOLATION LEVEL READ COMMITTED; SELECT 1 AS one; }
step b2rr	{ BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT 1 AS one; }
step b2sr	{ BEGIN ISOLATION LEVEL SERIALIZABLE; SELECT 1 AS one; }
step upd2	{ UPDATE e SET name = 'c' WHERE id = 1; }
step del2	{ DELETE FROM e WHERE id = 1; }
step erase2	{ ERASE FROM e WHERE id = 1; }
step other2	{ ERASE FROM e WHERE id = 2; }
step red2	{ REDACT HISTORY e (name) WHERE id = 1; }
step c2		{ COMMIT; }
step show	{ SELECT id, name, sys_end = 'infinity' AS current
			  FROM e FOR SYSTEM_TIME ALL ORDER BY id, sys_start; }

# READ COMMITTED: the other change first
permutation b1rc b2rc upd2 erase1 c2 c1 show
permutation b1rc b2rc del2 erase1 c2 c1 show
permutation b1rc b2rc erase2 erase1 c2 c1 show
# ERASE first
permutation b1rc b2rc erase1 upd2 c1 c2 show
permutation b1rc b2rc erase1 del2 c1 c2 show
# old versions only: no conflict, as if they had come first
permutation b1rc b2rc upd2 delh1 c2 c1 show
permutation b1rc b2rc delh1 upd2 c1 c2 show
permutation b1rc b2rc upd2 red1 c2 c1 show
permutation b1rc b2rc red1 upd2 c1 c2 show
# the value disappears from all versions, or it fails
permutation b1rc b2rc upd1 upd2 red1 c1 c2 show
permutation b1rc b2rc upd2 upd1 c2 red1 c1 show
# both change the same old versions
permutation b1rc b2rc red2 erase1 c2 c1 show
permutation b1rc b2rc red2 delh1 c2 c1 show
permutation b1rc b2rc delh1 red2 c1 c2 show
# different rows
permutation b1rc b2rc erase1 other2 c1 c2 show

# REPEATABLE READ: the other change first
permutation b1rr b2rr upd2 erase1 c2 c1 show
permutation b1rr b2rr del2 erase1 c2 c1 show
permutation b1rr b2rr erase2 erase1 c2 c1 show
# ERASE first
permutation b1rr b2rr erase1 upd2 c1 c2 show
permutation b1rr b2rr erase1 del2 c1 c2 show
# old versions only: no conflict, as if they had come first
permutation b1rr b2rr upd2 delh1 c2 c1 show
permutation b1rr b2rr delh1 upd2 c1 c2 show
permutation b1rr b2rr upd2 red1 c2 c1 show
permutation b1rr b2rr red1 upd2 c1 c2 show
# the value disappears from all versions, or it fails
permutation b1rr b2rr upd1 upd2 red1 c1 c2 show
permutation b1rr b2rr upd2 upd1 c2 red1 c1 show
# both change the same old versions
permutation b1rr b2rr red2 erase1 c2 c1 show
permutation b1rr b2rr red2 delh1 c2 c1 show
permutation b1rr b2rr delh1 red2 c1 c2 show
# different rows
permutation b1rr b2rr erase1 other2 c1 c2 show

# SERIALIZABLE: the other change first
permutation b1sr b2sr upd2 erase1 c2 c1 show
permutation b1sr b2sr del2 erase1 c2 c1 show
permutation b1sr b2sr erase2 erase1 c2 c1 show
# ERASE first
permutation b1sr b2sr erase1 upd2 c1 c2 show
permutation b1sr b2sr erase1 del2 c1 c2 show
# old versions only: no conflict, as if they had come first
permutation b1sr b2sr upd2 delh1 c2 c1 show
permutation b1sr b2sr delh1 upd2 c1 c2 show
permutation b1sr b2sr upd2 red1 c2 c1 show
permutation b1sr b2sr red1 upd2 c1 c2 show
# the value disappears from all versions, or it fails
permutation b1sr b2sr upd1 upd2 red1 c1 c2 show
permutation b1sr b2sr upd2 upd1 c2 red1 c1 show
# both change the same old versions
permutation b1sr b2sr red2 erase1 c2 c1 show
permutation b1sr b2sr red2 delh1 c2 c1 show
permutation b1sr b2sr delh1 red2 c1 c2 show
# different rows
permutation b1sr b2sr erase1 other2 c1 c2 show
