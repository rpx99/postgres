/*-------------------------------------------------------------------------
 *
 * execIndexing.c
 *	  routines for inserting index tuples and enforcing unique and
 *	  exclusion constraints.
 *
 * ExecInsertIndexTuples() is the main entry point.  It's called after
 * inserting a tuple to the heap, and it inserts corresponding index tuples
 * into all indexes.  At the same time, it enforces any unique and
 * exclusion constraints:
 *
 * Unique Indexes
 * --------------
 *
 * Enforcing a unique constraint is straightforward.  When the index AM
 * inserts the tuple to the index, it also checks that there are no
 * conflicting tuples in the index already.  It does so atomically, so that
 * even if two backends try to insert the same key concurrently, only one
 * of them will succeed.  All the logic to ensure atomicity, and to wait
 * for in-progress transactions to finish, is handled by the index AM.
 *
 * If a unique constraint is deferred, we request the index AM to not
 * throw an error if a conflict is found.  Instead, we make note that there
 * was a conflict and return the list of indexes with conflicts to the
 * caller.  The caller must re-check them later, by calling index_insert()
 * with the UNIQUE_CHECK_EXISTING option.
 *
 * Exclusion Constraints
 * ---------------------
 *
 * Exclusion constraints are different from unique indexes in that when the
 * tuple is inserted to the index, the index AM does not check for
 * duplicate keys at the same time.  After the insertion, we perform a
 * separate scan on the index to check for conflicting tuples, and if one
 * is found, we throw an error and the transaction is aborted.  If the
 * conflicting tuple's inserter or deleter is in-progress, we wait for it
 * to finish first.
 *
 * There is a chance of deadlock, if two backends insert a tuple at the
 * same time, and then perform the scan to check for conflicts.  They will
 * find each other's tuple, and both try to wait for each other.  The
 * deadlock detector will detect that, and abort one of the transactions.
 * That's fairly harmless, as one of them was bound to abort with a
 * "duplicate key error" anyway, although you get a different error
 * message.
 *
 * If an exclusion constraint is deferred, we still perform the conflict
 * checking scan immediately after inserting the index tuple.  But instead
 * of throwing an error if a conflict is found, we return that information
 * to the caller.  The caller must re-check them later by calling
 * check_exclusion_constraint().
 *
 * Speculative insertion
 * ---------------------
 *
 * Speculative insertion is a two-phase mechanism used to implement
 * INSERT ... ON CONFLICT.  The tuple is first inserted into the heap
 * and the indexes are updated as usual, but if a constraint is violated,
 * we can still back out of the insertion without aborting the whole
 * transaction.  In an INSERT ... ON CONFLICT statement, if a conflict is
 * detected, the inserted tuple is backed out and the ON CONFLICT action is
 * executed instead.
 *
 * Insertion to a unique index works as usual: the index AM checks for
 * duplicate keys atomically with the insertion.  But instead of throwing
 * an error on a conflict, the speculatively inserted heap tuple is backed
 * out.
 *
 * Exclusion constraints are slightly more complicated.  As mentioned
 * earlier, there is a risk of deadlock when two backends insert the same
 * key concurrently.  That was not a problem for regular insertions, when
 * one of the transactions has to be aborted anyway, but with a speculative
 * insertion we cannot let a deadlock happen, because we only want to back
 * out the speculatively inserted tuple on conflict, not abort the whole
 * transaction.
 *
 * When a backend detects that the speculative insertion conflicts with
 * another in-progress tuple, it has two options:
 *
 * 1. back out the speculatively inserted tuple, then wait for the other
 *	  transaction, and retry. Or,
 * 2. wait for the other transaction, with the speculatively inserted tuple
 *	  still in place.
 *
 * If two backends insert at the same time, and both try to wait for each
 * other, they will deadlock.  So option 2 is not acceptable.  Option 1
 * avoids the deadlock, but it is prone to a livelock instead.  Both
 * transactions will wake up immediately as the other transaction backs
 * out.  Then they both retry, and conflict with each other again, lather,
 * rinse, repeat.
 *
 * To avoid the livelock, one of the backends must back out first, and then
 * wait, while the other one waits without backing out.  It doesn't matter
 * which one backs out, so we employ an arbitrary rule that the transaction
 * with the higher XID backs out.
 *
 *
 * WITHOUT OVERLAPS with a B-tree Index
 * ------------------------------------
 *
 * A key on a period is an exclusion constraint, but its index is a B-tree on
 * the scalar columns and the range.  A B-tree can't be searched for
 * overlapping ranges, but it sorts the ranges by their lower bound, and the
 * rows that are already there don't overlap each other.  So to find the rows
 * that overlap a new one, we start at the last one that begins before the new
 * one ends, and go backwards.  The first row that ends before the new one
 * begins is where we can stop: an even earlier one that overlaps the new row
 * would overlap that row, too.
 *
 * We may only stop at rows of which we know that they don't overlap others.
 * That's not known for a row that another transaction is just inserting, since
 * it might not have been checked yet, nor for one that is just being deleted,
 * since the same transaction may insert overlapping ones.  And it's not known
 * for rows of our own transaction that are yet to be checked at the end of the
 * statement or later.  We keep a list of these ("postponed" rows).  Like that,
 * we never miss a conflict of two rows whose checks have been completed.  To
 * see this, assume that A and B overlap, that B is checked last, and that this
 * check misses A because it stops at X.  Then A, which begins before X and
 * overlaps B, also overlaps X, and A and X have both been checked earlier than
 * B, so the same mistake must have been made before.
 *
 * All this depends on each row being checked at some time.  That's not the case
 * for deferrable constraints while the triggers that do the postponed checks
 * are disabled, such as when changes are replicated.  If that leads to rows that
 * violate the constraint, a later check can miss a conflict with these.  For
 * queries, we don't accept that, so they use such an index only if the
 * constraint isn't deferrable.
 *
 *
 * Portions Copyright (c) 1996-2026, PostgreSQL Global Development Group
 * Portions Copyright (c) 1994, Regents of the University of California
 *
 *
 * IDENTIFICATION
 *	  src/backend/executor/execIndexing.c
 *
 *-------------------------------------------------------------------------
 */
#include "postgres.h"

#include "access/genam.h"
#include "access/parallel.h"
#include "access/relscan.h"
#include "access/tableam.h"
#include "access/xact.h"
#include "catalog/index.h"
#include "catalog/pg_am.h"
#include "commands/trigger.h"
#include "executor/executor.h"
#include "executor/execVersioning.h"
#include "lib/ilist.h"
#include "miscadmin.h"
#include "nodes/nodeFuncs.h"
#include "storage/lmgr.h"
#include "storage/proc.h"
#include "utils/datum.h"
#include "utils/fmgroids.h"
#include "utils/injection_point.h"
#include "utils/hsearch.h"
#include "utils/lsyscache.h"
#include "utils/memutils.h"
#include "utils/multirangetypes.h"
#include "utils/rangetypes.h"
#include "utils/snapmgr.h"

/* waitMode argument to check_exclusion_or_unique_constraint() */
typedef enum
{
	CEOUC_WAIT,
	CEOUC_NOWAIT,
	CEOUC_LIVELOCK_PREVENTING_WAIT,
} CEOUC_WAIT_MODE;

/*
 * Rows of this transaction that might violate a WITHOUT OVERLAPS constraint
 * with a B-tree index, and whose check has been postponed.  They are identified
 * by the TID in the index entry.  An entry that isn't needed anymore does no
 * harm, except that it makes checks and queries that use the index slower.
 */
typedef struct PostponedRowKey
{
	Oid			indexid;
	ItemPointerData tid;
} PostponedRowKey;

typedef struct PostponedRow
{
	PostponedRowKey key;		/* hash key, must be first */
	SubTransactionId subid;		/* subtransaction that inserted the row */
	dlist_node	node;			/* in postponed_list */
} PostponedRow;

/* How many of them belong to an index? */
typedef struct PostponedCount
{
	Oid			indexid;		/* hash key, must be first */
	int64		nrows;
} PostponedCount;

/* All of this lives in TopTransactionContext */
static HTAB *postponed_rows = NULL;
static HTAB *postponed_counts = NULL;
static dlist_head postponed_list;	/* the latest one comes first */
static LocalTransactionId postponed_rows_lxid = InvalidLocalTransactionId;

/*
 * Latest command during which there were postponed rows that have been settled
 * since then.  A snapshot that isn't newer can still show rows that overlap.
 */
static CommandId postponed_last_cid = InvalidCommandId;

/* In a parallel worker: did the leader have postponed rows? */
static bool leader_has_postponed_rows = false;
static CommandId leader_postponed_last_cid = InvalidCommandId;

/* State of an index scan that looks for overlapping ranges */
typedef struct OverlapSearch
{
	Relation	index;
	AttrNumber	attno;			/* range column of the table */
	TypeCacheEntry *typcache;	/* type of the range */
	bool		is_elem;		/* target is an element, not a range? */
	bool		all_disjoint;	/* do the ranges we see not overlap? */
	bool		can_stop;		/* can we use that for the current target? */
	RangeBound	lower;			/* lower bound of the target */
} OverlapSearch;

/* State of a search for overlapping rows in a B-tree index */
typedef struct OverlapScan
{
	Oid			indexid;
	TypeCacheEntry *typcache;	/* NULL if we look for null ranges */
	RangeType  *range;			/* the range that others must not overlap */
	RangeType  *bound;			/* argument of the scan key, if any */
	bool		empty;			/* is that range empty? */
	bool		exact;			/* find all conflicts, see below */

	/* This is only used if there are postponed rows. */
	bool		disjoint;		/* are all rows we have passed disjoint? */
	bool		haslast;
	RangeBound	last;			/* lower bound of the last one */
	List	   *postponed;		/* the postponed ones among them */
} OverlapScan;

typedef enum
{
	OVERLAP_YES,				/* the row overlaps the range */
	OVERLAP_NO,					/* it doesn't, but others might */
	OVERLAP_NO_MORE,			/* neither this nor any further row does */
} OverlapResult;

static bool check_exclusion_or_unique_constraint(Relation heap, Relation index,
												 IndexInfo *indexInfo,
												 const ItemPointerData *tupleid,
												 const Datum *values, const bool *isnull,
												 EState *estate, bool newIndex,
												 CEOUC_WAIT_MODE waitMode,
												 bool violationOK,
												 ItemPointer conflictTid);

static bool index_recheck_constraint(Relation index, const Oid *constr_procs,
									 const Datum *existing_values, const bool *existing_isnull,
									 const Datum *new_values);
static bool index_unchanged_by_update(ResultRelInfo *resultRelInfo,
									  EState *estate, IndexInfo *indexInfo,
									  Relation indexRelation);
static bool index_expression_changed_walker(Node *node,
											Bitmapset *allUpdatedCols);
static bool recheck_trigger_will_fire(ResultRelInfo *resultRelInfo, Oid indexoid);
static bool has_postponed_rows(Oid indexid);
static void add_postponed_row(Oid indexid, const ItemPointerData *tid);
static void remove_postponed_row(Oid indexid, const ItemPointerData *tid);
static int	overlap_scan_init(OverlapScan *oscan, Relation index,
							  const Datum *values, const bool *isnull,
							  bool exact, ScanKey scankeys);
static RangeType *make_overlap_scankey(Relation index, TypeCacheEntry *typcache,
									   const RangeBound *upper, ScanKey key);
static void overlap_scan_restart(OverlapScan *oscan);
static bool overlap_scan_getnext(IndexScanDesc scan, ScanDirection direction,
								 TupleTableSlot *slot, ItemPointer entrytid);
static OverlapResult overlap_scan_check(OverlapScan *oscan, Datum value,
										bool isnull, bool settled,
										const ItemPointerData *entrytid);
static void overlap_scan_end(OverlapScan *oscan, bool conflict);
static void ExecWithoutOverlapsNotEmpty(Relation rel, NameData attname, Datum attval,
										char typtype, Oid atttypid);

/* ----------------------------------------------------------------
 *		ExecOpenIndices
 *
 *		Find the indices associated with a result relation, open them,
 *		and save information about them in the result ResultRelInfo.
 *
 *		At entry, caller has already opened and locked
 *		resultRelInfo->ri_RelationDesc.
 * ----------------------------------------------------------------
 */
void
ExecOpenIndices(ResultRelInfo *resultRelInfo, bool speculative)
{
	Relation	resultRelation = resultRelInfo->ri_RelationDesc;
	List	   *indexoidlist;
	ListCell   *l;
	int			len,
				i;
	RelationPtr relationDescs;
	IndexInfo **indexInfoArray;

	resultRelInfo->ri_NumIndices = 0;

	/* fast path if no indexes */
	if (!RelationGetForm(resultRelation)->relhasindex)
		return;

	/*
	 * Get cached list of index OIDs
	 */
	indexoidlist = RelationGetIndexList(resultRelation);
	len = list_length(indexoidlist);
	if (len == 0)
		return;

	/* This Assert will fail if ExecOpenIndices is called twice */
	Assert(resultRelInfo->ri_IndexRelationDescs == NULL);

	/*
	 * allocate space for result arrays
	 */
	relationDescs = palloc_array(Relation, len);
	indexInfoArray = palloc_array(IndexInfo *, len);

	resultRelInfo->ri_NumIndices = len;
	resultRelInfo->ri_IndexRelationDescs = relationDescs;
	resultRelInfo->ri_IndexRelationInfo = indexInfoArray;

	/*
	 * For each index, open the index relation and save pg_index info. We
	 * acquire RowExclusiveLock, signifying we will update the index.
	 *
	 * Note: we do this even if the index is not indisready; it's not worth
	 * the trouble to optimize for the case where it isn't.
	 */
	i = 0;
	foreach(l, indexoidlist)
	{
		Oid			indexOid = lfirst_oid(l);
		Relation	indexDesc;
		IndexInfo  *ii;

		indexDesc = index_open(indexOid, RowExclusiveLock);

		/* extract index key information from the index's pg_index info */
		ii = BuildIndexInfo(indexDesc);

		/*
		 * If the indexes are to be used for speculative insertion, add extra
		 * information required by unique index entries.
		 */
		if (speculative && ii->ii_Unique && !indexDesc->rd_index->indisexclusion)
			BuildSpeculativeIndexInfo(indexDesc, ii);

		relationDescs[i] = indexDesc;
		indexInfoArray[i] = ii;
		i++;
	}

	list_free(indexoidlist);
}

/* ----------------------------------------------------------------
 *		ExecCloseIndices
 *
 *		Close the index relations stored in resultRelInfo
 * ----------------------------------------------------------------
 */
void
ExecCloseIndices(ResultRelInfo *resultRelInfo)
{
	int			i;
	int			numIndices;
	RelationPtr indexDescs;
	IndexInfo **indexInfos;

	numIndices = resultRelInfo->ri_NumIndices;
	indexDescs = resultRelInfo->ri_IndexRelationDescs;
	indexInfos = resultRelInfo->ri_IndexRelationInfo;

	for (i = 0; i < numIndices; i++)
	{
		/* This Assert will fail if ExecCloseIndices is called twice */
		Assert(indexDescs[i] != NULL);

		/* Give the index a chance to do some post-insert cleanup */
		index_insert_cleanup(indexDescs[i], indexInfos[i]);

		/* Drop lock acquired by ExecOpenIndices */
		index_close(indexDescs[i], RowExclusiveLock);

		/* Mark the index as closed */
		indexDescs[i] = NULL;
	}

	/*
	 * We don't attempt to free the IndexInfo data structures or the arrays,
	 * instead assuming that such stuff will be cleaned up automatically in
	 * FreeExecutorState.
	 */
}

/* ----------------------------------------------------------------
 *		ExecInsertIndexTuples
 *
 *		This routine takes care of inserting index tuples
 *		into all the relations indexing the result relation
 *		when a heap tuple is inserted into the result relation.
 *
 *		When EIIT_IS_UPDATE is set and EIIT_ONLY_SUMMARIZING isn't,
 *		executor is performing an UPDATE that could not use an
 *		optimization like heapam's HOT (in more general terms a
 *		call to table_tuple_update() took place and set
 *		'update_indexes' to TU_All).  Receiving this hint makes
 *		us consider if we should pass down the 'indexUnchanged'
 *		hint in turn.  That's something that we figure out for
 *		each index_insert() call iff EIIT_IS_UPDATE is set.
 *		(When that flag is not set we already know not to pass the
 *		hint to any index.)
 *
 *		If EIIT_ONLY_SUMMARIZING is set, an equivalent optimization to
 *		HOT has been applied and any updated columns are indexed
 *		only by summarizing indexes (or in more general terms a
 *		call to table_tuple_update() took place and set
 *		'update_indexes' to TU_Summarizing). We can (and must)
 *		therefore only update the indexes that have
 *		'amsummarizing' = true.
 *
 *		Unique and exclusion constraints are enforced at the same
 *		time.  This returns a list of index OIDs for any unique or
 *		exclusion constraints that are deferred and that had
 *		potential (unconfirmed) conflicts.  (if EIIT_NO_DUPE_ERROR,
 *		the same is done for non-deferred constraints, but report
 *		if conflict was speculative or deferred conflict to caller)
 *
 *		If 'arbiterIndexes' is nonempty, EIIT_NO_DUPE_ERROR applies only to
 *		those indexes.  NIL means EIIT_NO_DUPE_ERROR applies to all indexes.
 * ----------------------------------------------------------------
 */
List *
ExecInsertIndexTuples(ResultRelInfo *resultRelInfo,
					  EState *estate,
					  uint32 flags,
					  TupleTableSlot *slot,
					  List *arbiterIndexes,
					  bool *specConflict)
{
	ItemPointer tupleid = &slot->tts_tid;
	List	   *result = NIL;
	bool		speculation_failed = false;
	int			i;
	int			numIndices;
	RelationPtr relationDescs;
	Relation	heapRelation;
	IndexInfo **indexInfoArray;
	ExprContext *econtext;
	Datum		values[INDEX_MAX_KEYS];
	bool		isnull[INDEX_MAX_KEYS];

	Assert(ItemPointerIsValid(tupleid));

	/*
	 * Get information from the result relation info structure.
	 */
	numIndices = resultRelInfo->ri_NumIndices;
	relationDescs = resultRelInfo->ri_IndexRelationDescs;
	indexInfoArray = resultRelInfo->ri_IndexRelationInfo;
	heapRelation = resultRelInfo->ri_RelationDesc;

	/* Sanity check: slot must belong to the same rel as the resultRelInfo. */
	Assert(slot->tts_tableOid == RelationGetRelid(heapRelation));

	/*
	 * We will use the EState's per-tuple context for evaluating predicates
	 * and index expressions (creating it if it's not already there).
	 */
	econtext = GetPerTupleExprContext(estate);

	/* Arrange for econtext's scan tuple to be the tuple under test */
	econtext->ecxt_scantuple = slot;

	/*
	 * for each index, form and insert the index tuple
	 */
	for (i = 0; i < numIndices; i++)
	{
		Relation	indexRelation = relationDescs[i];
		IndexInfo  *indexInfo;
		bool		applyNoDupErr;
		IndexUniqueCheck checkUnique;
		bool		indexUnchanged;
		bool		satisfiesConstraint;

		if (indexRelation == NULL)
			continue;

		indexInfo = indexInfoArray[i];

		/* If the index is marked as read-only, ignore it */
		if (!indexInfo->ii_ReadyForInserts)
			continue;

		/*
		 * Skip processing of non-summarizing indexes if we only update
		 * summarizing indexes
		 */
		if ((flags & EIIT_ONLY_SUMMARIZING) && !indexInfo->ii_Summarizing)
			continue;

		/* Check for partial index */
		if (indexInfo->ii_Predicate != NIL)
		{
			ExprState  *predicate;

			/*
			 * If predicate state not set up yet, create it (in the estate's
			 * per-query context)
			 */
			predicate = indexInfo->ii_PredicateState;
			if (predicate == NULL)
			{
				predicate = ExecPrepareQual(indexInfo->ii_Predicate, estate);
				indexInfo->ii_PredicateState = predicate;
			}

			/* Skip this index-update if the predicate isn't satisfied */
			if (!ExecQual(predicate, econtext))
				continue;
		}

		/*
		 * FormIndexDatum fills in its values and isnull parameters with the
		 * appropriate values for the column(s) of the index.
		 */
		FormIndexDatum(indexInfo,
					   slot,
					   estate,
					   values,
					   isnull);

		/* Check whether to apply noDupErr to this index */
		applyNoDupErr = (flags & EIIT_NO_DUPE_ERROR) &&
			(arbiterIndexes == NIL ||
			 list_member_oid(arbiterIndexes,
							 indexRelation->rd_index->indexrelid));

		/*
		 * The index AM does the actual insertion, plus uniqueness checking.
		 *
		 * For an immediate-mode unique index, we just tell the index AM to
		 * throw error if not unique.
		 *
		 * For a deferrable unique index, we tell the index AM to just detect
		 * possible non-uniqueness, and we add the index OID to the result
		 * list if further checking is needed.
		 *
		 * For a speculative insertion (used by INSERT ... ON CONFLICT), do
		 * the same as for a deferrable unique index.
		 *
		 * WITHOUT OVERLAPS constraints are checked below, even if the index AM
		 * could tell equal keys.
		 */
		if (!indexRelation->rd_index->indisunique ||
			indexRelation->rd_index->indisexclusion)
			checkUnique = UNIQUE_CHECK_NO;
		else if (applyNoDupErr)
			checkUnique = UNIQUE_CHECK_PARTIAL;
		else if (indexRelation->rd_index->indimmediate)
			checkUnique = UNIQUE_CHECK_YES;
		else
			checkUnique = UNIQUE_CHECK_PARTIAL;

		/*
		 * There's definitely going to be an index_insert() call for this
		 * index.  If we're being called as part of an UPDATE statement,
		 * consider if the 'indexUnchanged' = true hint should be passed.
		 */
		indexUnchanged = ((flags & EIIT_IS_UPDATE) &&
						  index_unchanged_by_update(resultRelInfo,
													estate,
													indexInfo,
													indexRelation));

		satisfiesConstraint =
			index_insert(indexRelation, /* index relation */
						 values,	/* array of index Datums */
						 isnull,	/* null flags */
						 tupleid,	/* tid of heap tuple */
						 heapRelation,	/* heap relation */
						 checkUnique,	/* type of uniqueness check to do */
						 indexUnchanged,	/* UPDATE without logical change? */
						 indexInfo);	/* index AM may need this */

		/*
		 * If the index has an associated exclusion constraint, check that.
		 * This is simpler than the process for uniqueness checks since we
		 * always insert first and then check.  If the constraint is deferred,
		 * we check now anyway, but don't throw error on violation or wait for
		 * a conclusive outcome from a concurrent insertion; instead we'll
		 * queue a recheck event.  Similarly, noDupErr callers (speculative
		 * inserters) will recheck later, and wait for a conclusive outcome
		 * then.
		 *
		 * An index for an exclusion constraint can't also be UNIQUE (not an
		 * essential property, we just don't allow it in the grammar), so no
		 * need to preserve the prior state of satisfiesConstraint.
		 *
		 * A constraint that is checked at the end of the statement works like
		 * a deferred one here.  But it must never go unchecked, so if the
		 * recheck trigger won't fire, check for each row instead.
		 */
		if (indexInfo->ii_ExclusionOps != NULL)
		{
			bool		violationOK;
			CEOUC_WAIT_MODE waitMode;

			if (applyNoDupErr)
			{
				violationOK = true;
				waitMode = CEOUC_LIVELOCK_PREVENTING_WAIT;
			}
			else if (!indexRelation->rd_index->indimmediate ||
					 (indexRelation->rd_index->indstmtend &&
					  recheck_trigger_will_fire(resultRelInfo,
												RelationGetRelid(indexRelation))))
			{
				violationOK = true;
				waitMode = CEOUC_NOWAIT;
			}
			else
			{
				violationOK = false;
				waitMode = CEOUC_WAIT;
			}

			satisfiesConstraint =
				check_exclusion_or_unique_constraint(heapRelation,
													 indexRelation, indexInfo,
													 tupleid, values, isnull,
													 estate, false,
													 waitMode, violationOK, NULL);
		}

		if ((checkUnique == UNIQUE_CHECK_PARTIAL ||
			 indexInfo->ii_ExclusionOps != NULL) &&
			!satisfiesConstraint)
		{
			/*
			 * The tuple potentially violates the uniqueness or exclusion
			 * constraint, so make a note of the index so that we can re-check
			 * it later.  Speculative inserters are told if there was a
			 * speculative conflict, since that always requires a restart. ON
			 * OVERLAP accepts a deferrable constraint as arbiter; ON CONFLICT
			 * doesn't get here with one.
			 */
			result = lappend_oid(result, RelationGetRelid(indexRelation));
			if (indexInfo->ii_WithoutOverlaps &&
				indexInfo->ii_Am == BTREE_AM_OID)
				add_postponed_row(RelationGetRelid(indexRelation), tupleid);
			if (((indexRelation->rd_index->indimmediate &&
				  !indexRelation->rd_index->indstmtend) || applyNoDupErr) &&
				specConflict)
			{
				*specConflict = true;
				speculation_failed = true;
			}
		}
		else if (indexRelation->rd_index->indisunique &&
				 RelationIsSystemVersioned(heapRelation) &&
				 ExecSystemTimeSource(resultRelInfo) != SYSTEM_TIME_REPLICATED)
		{
			/*
			 * The key is unique among the current rows.  It must not have
			 * been in use at a later system time than ours, either.  If the
			 * constraint is rechecked later, that's done there.
			 */
			ExecVersioningCheckKey(resultRelInfo, estate, indexRelation, slot,
								   (flags & EIIT_IS_UPDATE) != 0);
		}
	}

	/* The caller is going to kill the row, so it won't be checked again */
	if (speculation_failed)
	{
		foreach_oid(indexid, result)
			remove_postponed_row(indexid, tupleid);
	}

	return result;
}

/* ----------------------------------------------------------------
 *		ExecCheckIndexConstraints
 *
 *		This routine checks if a tuple violates any unique or
 *		exclusion constraints.  Returns true if there is no conflict.
 *		Otherwise returns false, and the TID of the conflicting
 *		tuple is returned in *conflictTid.
 *
 *		If 'arbiterIndexes' is given, only those indexes are checked.
 *		NIL means all indexes.
 *
 *		Note that this doesn't lock the values in any way, so it's
 *		possible that a conflicting tuple is inserted immediately
 *		after this returns.  This can be used for either a pre-check
 *		before insertion or a re-check after finding a conflict.
 *
 *		'tupleid' should be the TID of the tuple that has been recently
 *		inserted (or can be invalid if we haven't inserted a new tuple yet).
 *		This tuple will be excluded from conflict checking.
 * ----------------------------------------------------------------
 */
bool
ExecCheckIndexConstraints(ResultRelInfo *resultRelInfo, TupleTableSlot *slot,
						  EState *estate, ItemPointer conflictTid,
						  const ItemPointerData *tupleid, List *arbiterIndexes)
{
	int			i;
	int			numIndices;
	RelationPtr relationDescs;
	Relation	heapRelation;
	IndexInfo **indexInfoArray;
	ExprContext *econtext;
	Datum		values[INDEX_MAX_KEYS];
	bool		isnull[INDEX_MAX_KEYS];
	ItemPointerData invalidItemPtr;
	bool		checkedIndex = false;

	ItemPointerSetInvalid(conflictTid);
	ItemPointerSetInvalid(&invalidItemPtr);

	/*
	 * Get information from the result relation info structure.
	 */
	numIndices = resultRelInfo->ri_NumIndices;
	relationDescs = resultRelInfo->ri_IndexRelationDescs;
	indexInfoArray = resultRelInfo->ri_IndexRelationInfo;
	heapRelation = resultRelInfo->ri_RelationDesc;

	/*
	 * We will use the EState's per-tuple context for evaluating predicates
	 * and index expressions (creating it if it's not already there).
	 */
	econtext = GetPerTupleExprContext(estate);

	/* Arrange for econtext's scan tuple to be the tuple under test */
	econtext->ecxt_scantuple = slot;

	/*
	 * For each index, form index tuple and check if it satisfies the
	 * constraint.
	 */
	for (i = 0; i < numIndices; i++)
	{
		Relation	indexRelation = relationDescs[i];
		IndexInfo  *indexInfo;
		bool		satisfiesConstraint;

		if (indexRelation == NULL)
			continue;

		indexInfo = indexInfoArray[i];

		if (!indexInfo->ii_Unique && !indexInfo->ii_ExclusionOps)
			continue;

		/* If the index is marked as read-only, ignore it */
		if (!indexInfo->ii_ReadyForInserts)
			continue;

		/* When specific arbiter indexes requested, only examine them */
		if (arbiterIndexes != NIL &&
			!list_member_oid(arbiterIndexes,
							 indexRelation->rd_index->indexrelid))
			continue;

		if (!indexRelation->rd_index->indimmediate)
			ereport(ERROR,
					(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
					 errmsg("ON CONFLICT does not support deferrable unique constraints/exclusion constraints as arbiters"),
					 errtableconstraint(heapRelation,
										RelationGetRelationName(indexRelation))));

		checkedIndex = true;

		/* Check for partial index */
		if (indexInfo->ii_Predicate != NIL)
		{
			ExprState  *predicate;

			/*
			 * If predicate state not set up yet, create it (in the estate's
			 * per-query context)
			 */
			predicate = indexInfo->ii_PredicateState;
			if (predicate == NULL)
			{
				predicate = ExecPrepareQual(indexInfo->ii_Predicate, estate);
				indexInfo->ii_PredicateState = predicate;
			}

			/* Skip this index-update if the predicate isn't satisfied */
			if (!ExecQual(predicate, econtext))
				continue;
		}

		/*
		 * FormIndexDatum fills in its values and isnull parameters with the
		 * appropriate values for the column(s) of the index.
		 */
		FormIndexDatum(indexInfo,
					   slot,
					   estate,
					   values,
					   isnull);

		satisfiesConstraint =
			check_exclusion_or_unique_constraint(heapRelation, indexRelation,
												 indexInfo, tupleid,
												 values, isnull, estate, false,
												 CEOUC_WAIT, true,
												 conflictTid);
		if (!satisfiesConstraint)
			return false;
	}

	if (arbiterIndexes != NIL && !checkedIndex)
		elog(ERROR, "unexpected failure to find arbiter index");

	return true;
}

/* ----------------------------------------------------------------
 *		ExecGetOverlapArbiter
 *
 *		Get the position of the index that supports the WITHOUT OVERLAPS
 *		constraint used by INSERT ... ON OVERLAP.
 * ----------------------------------------------------------------
 */
static int
ExecGetOverlapArbiter(ResultRelInfo *resultRelInfo)
{
	for (int i = 0; i < resultRelInfo->ri_NumIndices; i++)
	{
		Relation	index = resultRelInfo->ri_IndexRelationDescs[i];

		/*
		 * While REINDEX CONCURRENTLY is running there can be more than one
		 * arbiter, but only a valid one is known to be complete.
		 */
		if (index != NULL && index->rd_index->indisvalid &&
			list_member_oid(resultRelInfo->ri_onConflictArbiterIndexes,
							RelationGetRelid(index)))
			return i;
	}

	elog(ERROR, "unexpected failure to find arbiter index");
	return -1;					/* keep compiler quiet */
}

/*
 * list_sort comparator for a list of TIDs
 */
static int
list_tid_cmp(const ListCell *a, const ListCell *b)
{
	return ItemPointerCompare((ItemPointer) lfirst(a),
							  (ItemPointer) lfirst(b));
}

/* ----------------------------------------------------------------
 *		ExecFindOverlaps
 *
 *		Find the rows that have the same key as the one in the slot, and an
 *		overlapping period, according to the WITHOUT OVERLAPS constraint used
 *		by INSERT ... ON OVERLAP.
 *
 *		With a snapshot, this returns the rows visible to it.  Without one,
 *		it returns all rows that the constraint would complain about.  If
 *		another transaction is just inserting or deleting such a row, we wait
 *		for it, and then start again.
 *
 *		The result is a list of palloc'd TIDs, in physical order.  The order
 *		of the index depends on how its pages happened to be split, but the
 *		one we return determines in which order rows are locked and triggers
 *		are fired.
 * ----------------------------------------------------------------
 */
List *
ExecFindOverlaps(ResultRelInfo *resultRelInfo, TupleTableSlot *slot,
				 EState *estate, Snapshot snapshot)
{
	int			arbiter = ExecGetOverlapArbiter(resultRelInfo);
	Relation	heap = resultRelInfo->ri_RelationDesc;
	Relation	index = resultRelInfo->ri_IndexRelationDescs[arbiter];
	IndexInfo  *indexInfo = resultRelInfo->ri_IndexRelationInfo[arbiter];
	int			indnkeyatts = IndexRelationGetNumberOfKeyAttributes(index);
	ExprContext *econtext = GetPerTupleExprContext(estate);
	TupleTableSlot *save_scantuple = econtext->ecxt_scantuple;
	TupleTableSlot *existing_slot;
	Datum		values[INDEX_MAX_KEYS];
	bool		isnull[INDEX_MAX_KEYS];
	ScanKeyData scankeys[INDEX_MAX_KEYS];
	int			nscankeys = indnkeyatts;
	bool		btree = (index->rd_rel->relam == BTREE_AM_OID);
	OverlapScan oscan;
	SnapshotData DirtySnapshot;
	IndexScanDesc index_scan;
	ItemPointerData entrytid;
	List	   *result;

	Assert(indexInfo->ii_WithoutOverlaps);
	Assert(indexInfo->ii_ExclusionOps != NULL);

	econtext->ecxt_scantuple = slot;
	FormIndexDatum(indexInfo, slot, estate, values, isnull);

	for (int i = 0; i < indnkeyatts; i++)
	{
		/* Nulls don't conflict with anything */
		if (isnull[i] && !indexInfo->ii_NullsNotDistinct)
		{
			econtext->ecxt_scantuple = save_scantuple;
			return NIL;
		}

		ScanKeyEntryInitialize(&scankeys[i],
							   isnull[i] ? SK_ISNULL | SK_SEARCHNULL : 0,
							   i + 1,
							   indexInfo->ii_ExclusionStrats[i],
							   InvalidOid,
							   index->rd_indcollation[i],
							   indexInfo->ii_ExclusionProcs[i],
							   values[i]);
	}
	if (btree)
	{
		nscankeys = overlap_scan_init(&oscan, index, values, isnull, true,
									  scankeys);
		if (oscan.empty)
		{
			/* An empty range doesn't overlap anything */
			overlap_scan_end(&oscan, true);
			econtext->ecxt_scantuple = save_scantuple;
			return NIL;
		}
	}

	InitDirtySnapshot(DirtySnapshot);

	existing_slot = table_slot_create(heap, NULL);
	econtext->ecxt_scantuple = existing_slot;

retry:
	CHECK_FOR_INTERRUPTS();
	result = NIL;
	if (btree)
		overlap_scan_restart(&oscan);
	index_scan = index_beginscan(heap, index,
								 snapshot ? snapshot : &DirtySnapshot,
								 NULL, nscankeys, 0, SO_NONE);
	index_rescan(index_scan, scankeys, nscankeys, NULL, 0);

	while (overlap_scan_getnext(index_scan,
								btree ? BackwardScanDirection : ForwardScanDirection,
								existing_slot, &entrytid))
	{
		ItemPointer tid;

		/* A B-tree index only gives us candidates */
		if (btree)
		{
			Datum		existing_values[INDEX_MAX_KEYS];
			bool		existing_isnull[INDEX_MAX_KEYS];
			OverlapResult overlap;

			FormIndexDatum(indexInfo, existing_slot, estate,
						   existing_values, existing_isnull);
			overlap = overlap_scan_check(&oscan,
										 existing_values[indnkeyatts - 1],
										 existing_isnull[indnkeyatts - 1],
										 snapshot != NULL ||
										 (!TransactionIdIsValid(DirtySnapshot.xmin) &&
										  !TransactionIdIsValid(DirtySnapshot.xmax)),
										 &entrytid);
			if (overlap == OVERLAP_NO)
				continue;
			if (overlap == OVERLAP_NO_MORE)
				break;
		}

		/* If lossy indexscan, must recheck the condition */
		if (index_scan->xs_recheck)
		{
			Datum		existing_values[INDEX_MAX_KEYS];
			bool		existing_isnull[INDEX_MAX_KEYS];

			FormIndexDatum(indexInfo, existing_slot, estate,
						   existing_values, existing_isnull);
			if (!index_recheck_constraint(index,
										  indexInfo->ii_ExclusionProcs,
										  existing_values,
										  existing_isnull,
										  values))
				continue;
		}

		/* As in check_exclusion_or_unique_constraint() */
		if (snapshot == NULL)
		{
			TransactionId xwait;

			xwait = TransactionIdIsValid(DirtySnapshot.xmin) ?
				DirtySnapshot.xmin : DirtySnapshot.xmax;

			if (TransactionIdIsValid(xwait))
			{
				index_endscan(index_scan);
				if (DirtySnapshot.speculativeToken)
					SpeculativeInsertionWait(DirtySnapshot.xmin,
											 DirtySnapshot.speculativeToken);
				else
					XactLockTableWait(xwait, heap, &existing_slot->tts_tid,
									  XLTW_RecheckExclusionConstr);
				list_free_deep(result);
				goto retry;
			}
		}

		tid = palloc_object(ItemPointerData);
		ItemPointerCopy(&existing_slot->tts_tid, tid);
		result = lappend(result, tid);
	}

	index_endscan(index_scan);

	/* This wasn't a check of any row, so leave the postponed ones alone */
	if (btree)
		overlap_scan_end(&oscan, true);

	econtext->ecxt_scantuple = save_scantuple;
	ExecDropSingleTupleTableSlot(existing_slot);

	list_sort(result, list_tid_cmp);

	return result;
}

/* ----------------------------------------------------------------
 *		ExecReportOverlap
 *
 *		Raise the error for a violation of the WITHOUT OVERLAPS constraint
 *		used by INSERT ... ON OVERLAP.
 * ----------------------------------------------------------------
 */
void
ExecReportOverlap(ResultRelInfo *resultRelInfo, TupleTableSlot *slot,
				  TupleTableSlot *existing, EState *estate)
{
	int			arbiter = ExecGetOverlapArbiter(resultRelInfo);
	Relation	heap = resultRelInfo->ri_RelationDesc;
	Relation	index = resultRelInfo->ri_IndexRelationDescs[arbiter];
	IndexInfo  *indexInfo = resultRelInfo->ri_IndexRelationInfo[arbiter];
	ExprContext *econtext = GetPerTupleExprContext(estate);
	Datum		values[INDEX_MAX_KEYS];
	bool		isnull[INDEX_MAX_KEYS];
	char	   *error_new;
	char	   *error_existing;

	econtext->ecxt_scantuple = slot;
	FormIndexDatum(indexInfo, slot, estate, values, isnull);
	error_new = BuildIndexValueDescription(index, values, isnull);

	econtext->ecxt_scantuple = existing;
	FormIndexDatum(indexInfo, existing, estate, values, isnull);
	error_existing = BuildIndexValueDescription(index, values, isnull);

	ereport(ERROR,
			(errcode(ERRCODE_EXCLUSION_VIOLATION),
			 errmsg("conflicting key value violates exclusion constraint \"%s\"",
					RelationGetRelationName(index)),
			 error_new && error_existing ?
			 errdetail("Key %s conflicts with existing key %s.",
					   error_new, error_existing) :
			 errdetail("Key conflicts with existing key."),
			 errtableconstraint(heap, RelationGetRelationName(index))));
}

/*
 * Are there postponed rows of this transaction in the given index, or in any
 * index if that is InvalidOid?
 */
static bool
has_postponed_rows(Oid indexid)
{
	PostponedCount *count;

	if (postponed_rows == NULL ||
		postponed_rows_lxid != MyProc->vxid.lxid ||
		hash_get_num_entries(postponed_rows) == 0)
		return false;
	if (!OidIsValid(indexid))
		return true;

	count = hash_search(postponed_counts, &indexid, HASH_FIND, NULL);
	return count != NULL && count->nrows > 0;
}

/*
 * Fill in the hash key for a postponed row
 */
static inline void
make_postponed_key(PostponedRowKey *key, Oid indexid,
				   const ItemPointerData *tid)
{
	memset(key, 0, sizeof(PostponedRowKey));	/* there's padding */
	key->indexid = indexid;
	ItemPointerCopy(tid, &key->tid);
}

/*
 * Remember that the check of a row has been postponed
 */
static void
add_postponed_row(Oid indexid, const ItemPointerData *tid)
{
	PostponedRowKey key;
	PostponedRow *entry;
	PostponedCount *count;
	bool		found;

	/* The memory of an earlier transaction's tables is gone already */
	if (postponed_rows_lxid != MyProc->vxid.lxid)
		postponed_rows = NULL;
	if (postponed_rows == NULL)
	{
		HASHCTL		ctl;

		ctl.keysize = sizeof(PostponedRowKey);
		ctl.entrysize = sizeof(PostponedRow);
		ctl.hcxt = TopTransactionContext;
		postponed_rows = hash_create("Postponed WITHOUT OVERLAPS checks", 64,
									 &ctl,
									 HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
		ctl.keysize = sizeof(Oid);
		ctl.entrysize = sizeof(PostponedCount);
		postponed_counts = hash_create("Postponed WITHOUT OVERLAPS indexes", 16,
									   &ctl,
									   HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
		dlist_init(&postponed_list);
		postponed_last_cid = InvalidCommandId;
		postponed_rows_lxid = MyProc->vxid.lxid;
	}

	count = hash_search(postponed_counts, &indexid, HASH_ENTER, &found);
	if (!found)
		count->nrows = 0;

	make_postponed_key(&key, indexid, tid);
	entry = hash_search(postponed_rows, &key, HASH_ENTER, &found);
	if (found)
		return;
	entry->subid = GetCurrentSubTransactionId();
	dlist_push_head(&postponed_list, &entry->node);
	count->nrows++;
}

/*
 * Delete the entry of a postponed row
 */
static void
delete_postponed_row(PostponedRow *entry)
{
	PostponedCount *count;

	count = hash_search(postponed_counts, &entry->key.indexid, HASH_FIND, NULL);
	Assert(count != NULL && count->nrows > 0);
	count->nrows--;
	dlist_delete(&entry->node);
	hash_search(postponed_rows, &entry->key, HASH_REMOVE, NULL);
}

/*
 * Forget about a postponed row, since it has been checked
 *
 * If this subtransaction might be rolled back without the row, that also takes
 * back what made the check succeed.  So keep the entry in this case.
 */
static void
remove_postponed_row(Oid indexid, const ItemPointerData *tid)
{
	PostponedRowKey key;
	PostponedRow *entry;

	if (!has_postponed_rows(indexid))
		return;

	make_postponed_key(&key, indexid, tid);
	entry = hash_search(postponed_rows, &key, HASH_FIND, NULL);
	if (entry != NULL &&
		(GetCurrentTransactionNestLevel() == 1 ||
		 entry->subid == GetCurrentSubTransactionId()))
	{
		delete_postponed_row(entry);
		postponed_last_cid = GetCurrentCommandId(false);
	}
}

/* ----------------------------------------------------------------
 *		ExecForgetPostponedRow
 *
 *		Tell that a row whose check was postponed has gone.
 * ----------------------------------------------------------------
 */
void
ExecForgetPostponedRow(Oid indexid, const ItemPointerData *tid)
{
	remove_postponed_row(indexid, tid);
}

/* ----------------------------------------------------------------
 *		AtEOSubXact_OverlapChecks
 *
 *		Update the postponed rows at the end of a subtransaction.
 *
 *		If it's rolled back, its rows are gone.  Otherwise they belong to the
 *		parent.  Subtransaction IDs only increase, so the rows are the latest
 *		ones.
 * ----------------------------------------------------------------
 */
void
AtEOSubXact_OverlapChecks(bool isCommit, SubTransactionId mySubid,
						  SubTransactionId parentSubid)
{
	dlist_mutable_iter iter;

	if (!has_postponed_rows(InvalidOid))
		return;

	dlist_foreach_modify(iter, &postponed_list)
	{
		PostponedRow *entry = dlist_container(PostponedRow, node, iter.cur);

		Assert(entry->subid <= mySubid);
		if (entry->subid != mySubid)
			break;
		if (isCommit)
			entry->subid = parentSubid;
		else
			delete_postponed_row(entry);
	}
}

/*
 * Prepare for finding the rows that overlap a range with a B-tree index
 *
 * "scankeys" must already be set up for the scalar columns of the key.  This
 * adds the one for the range, and returns the number of keys.
 * The scan must go backwards, and overlap_scan_check() must be called for each
 * row to find out if it does overlap, and if the scan can stop.
 *
 * If a postponed row overlaps both the given range and a row of another
 * transaction, the scan normally may stop at the latter, because the postponed
 * check is going to fail anyway.  But INSERT with ON CONFLICT or ON OVERLAP has
 * to deal with all rows that overlap at the moment, since the postponed one
 * might still be changed.  Use "exact" for these.
 */
static int
overlap_scan_init(OverlapScan *oscan, Relation index,
				  const Datum *values, const bool *isnull,
				  bool exact, ScanKey scankeys)
{
	int			rangeatt = IndexRelationGetNumberOfKeyAttributes(index) - 1;
	RangeBound	lower;
	RangeBound	upper;

	memset(oscan, 0, sizeof(OverlapScan));
	oscan->indexid = RelationGetRelid(index);
	oscan->exact = exact;

	/*
	 * With NULLS NOT DISTINCT, null ranges are equal.  The caller has set up a
	 * key for finding these.
	 */
	if (isnull[rangeatt])
		return rangeatt + 1;

	oscan->range = DatumGetRangeTypeP(values[rangeatt]);
	oscan->typcache = lookup_type_cache(RangeTypeGetOid(oscan->range),
										TYPECACHE_RANGE_INFO);
	range_deserialize(oscan->typcache, oscan->range, &lower, &upper,
					  &oscan->empty);

	/* An empty range doesn't overlap anything, so the bound doesn't matter */
	if (oscan->empty)
		upper.infinite = true;

	oscan->bound = make_overlap_scankey(index, oscan->typcache, &upper,
										&scankeys[rangeatt]);

	return rangeatt + 1;
}

/*
 * Make a scan key for ranges that begin before the given upper bound
 *
 * Returns the range that is used as the argument, or NULL if there is none.
 */
static RangeType *
make_overlap_scankey(Relation index, TypeCacheEntry *typcache,
					 const RangeBound *upper, ScanKey key)
{
	int			rangeatt = IndexRelationGetNumberOfKeyAttributes(index) - 1;
	Oid			opfamily = index->rd_opfamily[rangeatt];
	Oid			opcintype = index->rd_opcintype[rangeatt];
	Oid			opr;
	RangeBound	probelower;
	RangeBound	probeupper;
	StrategyNumber strategy;
	RangeType  *bound;

	/* Every range begins before the end of time, except for nulls */
	if (upper->infinite)
	{
		ScanKeyEntryInitialize(key, SK_ISNULL | SK_SEARCHNOTNULL, rangeatt + 1,
							   InvalidStrategy, InvalidOid, InvalidOid,
							   InvalidOid, (Datum) 0);
		return NULL;
	}

	/*
	 * If the bound is exclusive, we are looking for ranges that sort before
	 * the smallest range that begins there, which contains nothing else.  If
	 * it's inclusive, use the largest range that begins there; the few that
	 * begin right after the bound don't matter.  These ranges aren't
	 * necessarily in canonical form, but that's not needed for comparing them.
	 */
	probelower = *upper;
	probelower.lower = true;
	probelower.inclusive = true;
	probeupper = *upper;
	probeupper.inclusive = true;
	if (upper->inclusive)
	{
		probeupper.val = (Datum) 0;
		probeupper.infinite = true;
		probeupper.inclusive = false;
		strategy = BTLessEqualStrategyNumber;
	}
	else
		strategy = BTLessStrategyNumber;
	bound = range_serialize(typcache, &probelower, &probeupper, false, NULL);

	opr = get_opfamily_member(opfamily, opcintype, opcintype, strategy);
	if (!OidIsValid(opr))
		elog(ERROR, "missing operator %d(%u,%u) in opfamily %u",
			 strategy, opcintype, opcintype, opfamily);
	ScanKeyEntryInitialize(key, 0, rangeatt + 1, strategy,
						   InvalidOid, index->rd_indcollation[rangeatt],
						   get_opcode(opr), RangeTypePGetDatum(bound));

	return bound;
}

/*
 * Prepare for starting the scan again from the beginning
 */
static void
overlap_scan_restart(OverlapScan *oscan)
{
	oscan->disjoint = true;
	if (oscan->haslast && !oscan->last.infinite &&
		!oscan->typcache->rngelemtype->typbyval)
		pfree(DatumGetPointer(oscan->last.val));
	oscan->haslast = false;
	list_free_deep(oscan->postponed);
	oscan->postponed = NIL;
}

/*
 * Like index_getnext_slot(), but also return the TID from the index entry
 *
 * The TID in the slot is a different one if the row has been changed by a HOT
 * update.  "entrytid" must not be changed between calls.
 */
static bool
overlap_scan_getnext(IndexScanDesc scan, ScanDirection direction,
					 TupleTableSlot *slot, ItemPointer entrytid)
{
	for (;;)
	{
		if (!scan->xs_heap_continue)
		{
			ItemPointer tid = index_getnext_tid(scan, direction);

			if (tid == NULL)
				return false;
			ItemPointerCopy(tid, entrytid);
		}
		if (index_fetch_heap(scan, slot))
			return true;
	}
}

/*
 * Does a row found by the scan overlap the range?
 *
 * "value" and "isnull" are the row's range.  "settled" tells whether we know
 * that no other transaction is just inserting or deleting the row.
 */
static OverlapResult
overlap_scan_check(OverlapScan *oscan, Datum value, bool isnull, bool settled,
				   const ItemPointerData *entrytid)
{
	TypeCacheEntry *typcache = oscan->typcache;
	RangeType  *range;
	OverlapResult result = OVERLAP_NO;

	/* If looking for nulls, the scan finds nothing else */
	if (typcache == NULL)
		return OVERLAP_YES;
	if (isnull)
		return OVERLAP_NO;

	CHECK_FOR_INTERRUPTS();

	range = DatumGetRangeTypeP(value);

	if (range_overlaps_internal(typcache, range, oscan->range))
		result = OVERLAP_YES;
	else if (range_before_internal(typcache, range, oscan->range))
	{
		if (has_postponed_rows(oscan->indexid))
		{
			PostponedRowKey key;
			RangeBound	lower;
			RangeBound	upper;
			bool		empty;
			bool		byval = typcache->rngelemtype->typbyval;

			if (oscan->exact)
				settled = false;
			make_postponed_key(&key, oscan->indexid, entrytid);
			if (hash_search(postponed_rows, &key, HASH_FIND, NULL) != NULL)
			{
				ItemPointer tid = palloc_object(ItemPointerData);

				ItemPointerCopy(entrytid, tid);
				oscan->postponed = lappend(oscan->postponed, tid);
				settled = false;
			}

			/*
			 * Keep track of whether the rows we pass overlap each other.  Each
			 * one begins no later than the last one.
			 */
			range_deserialize(typcache, range, &lower, &upper, &empty);
			if (oscan->haslast)
			{
				if (range_cmp_bounds(typcache, &upper, &oscan->last) >= 0)
					oscan->disjoint = false;
				if (!oscan->last.infinite && !byval)
					pfree(DatumGetPointer(oscan->last.val));
			}
			oscan->last = lower;
			if (!lower.infinite && !byval)
				oscan->last.val = datumCopy(lower.val, false,
											typcache->rngelemtype->typlen);
			oscan->haslast = true;
		}
		if (settled)
			result = OVERLAP_NO_MORE;
	}

	if ((Pointer) range != DatumGetPointer(value))
		pfree(range);

	return result;
}

/*
 * Clean up after the scan
 *
 * If the scan has found no conflict, this checks the postponed rows that it
 * has passed, too.  All the rows that might overlap these are among the ones
 * we have seen, or else would also overlap the one where the scan has stopped.
 * That way, when many rows of a key are to be checked, it doesn't matter in
 * which order this happens.
 */
static void
overlap_scan_end(OverlapScan *oscan, bool conflict)
{
	if (!conflict && oscan->disjoint)
	{
		foreach_ptr(ItemPointerData, tid, oscan->postponed)
			remove_postponed_row(oscan->indexid, tid);
	}

	overlap_scan_restart(oscan);
	if (oscan->bound)
		pfree(oscan->bound);
}

/* ----------------------------------------------------------------
 *		ExecInitOverlapSearch
 *
 *		Prepare for an index scan that looks for rows whose range overlaps a
 *		given one, or contains a given element, using the B-tree index of a
 *		WITHOUT OVERLAPS constraint.
 *
 *		This works like finding conflicts of a new row, which is explained at
 *		the beginning of this file.  It relies on the rows not overlapping each
 *		other, and that's only certain for rows that have been checked and are
 *		all visible to one snapshot.
 *
 *		'targettype' is the type of the range or element.
 * ----------------------------------------------------------------
 */
OverlapSearch *
ExecInitOverlapSearch(Relation index, Snapshot snapshot, Oid targettype)
{
	OverlapSearch *search = palloc0_object(OverlapSearch);
	int			rangeatt = IndexRelationGetNumberOfKeyAttributes(index) - 1;
	Oid			rangetype;
	HeapTupleHeader indexhdr = index->rd_indextuple->t_data;
	TransactionId xmin = HeapTupleHeaderGetXmin(indexhdr);
	CommandId	last_cid;

	search->index = index;
	search->attno = index->rd_index->indkey.values[rangeatt];
	rangetype = getBaseType(get_atttype(index->rd_index->indrelid,
										search->attno));
	search->typcache = lookup_type_cache(rangetype, TYPECACHE_RANGE_INFO);
	if (search->typcache->rngelemtype == NULL)
		elog(ERROR, "type %u is not a range type", rangetype);
	search->is_elem = !type_is_range(getBaseType(targettype));

	/*
	 * If the snapshot is older than the constraint, it might show rows that
	 * violate it.  That's also possible if our own transaction has added the
	 * constraint, because a cursor can call functions that look at the table
	 * only when rows are fetched.
	 *
	 * And if the command that is being executed further up has changed rows,
	 * these might be yet to be checked.  They have been checked since then if
	 * we use the snapshot of an earlier command, but it still shows the state
	 * before that.
	 */
	if (!IsMVCCSnapshot(snapshot))
		search->all_disjoint = false;
	else if (TransactionIdIsCurrentTransactionId(xmin))
		search->all_disjoint =
			HeapTupleHeaderGetCmin(indexhdr) < snapshot->curcid;
	else
		search->all_disjoint = !XidInMVCCSnapshot(xmin, snapshot);

	if (leader_has_postponed_rows ||
		has_postponed_rows(RelationGetRelid(index)))
		search->all_disjoint = false;

	last_cid = ExecOverlapChecksCommand();
	if (last_cid != InvalidCommandId && snapshot->curcid <= last_cid)
		search->all_disjoint = false;

	return search;
}

/* ----------------------------------------------------------------
 *		ExecSetOverlapTarget
 *
 *		Set the range or element to look for.
 *
 *		This fills in 'key', which must be used in addition to those for the
 *		other key columns, in a backward scan.  All that is allocated in the
 *		current memory context, or part of 'target', must stay valid during
 *		the scan.
 * ----------------------------------------------------------------
 */
void
ExecSetOverlapTarget(OverlapSearch *search, Datum target, ScanKey key)
{
	RangeBound	upper;
	bool		empty = false;

	if (search->is_elem)
	{
		search->lower.val = target;
		search->lower.infinite = false;
		search->lower.inclusive = true;
		search->lower.lower = true;
		upper = search->lower;
		upper.lower = false;
	}
	else
		range_deserialize(search->typcache, DatumGetRangeTypeP(target),
						  &search->lower, &upper, &empty);

	/*
	 * The rows needn't overlap an empty range, since all ranges contain it.
	 * That's not worth any effort, so look at all of them.
	 */
	if (empty)
		upper.infinite = true;
	search->can_stop = search->all_disjoint && !empty;

	(void) make_overlap_scankey(search->index, search->typcache, &upper, key);
}

/* ----------------------------------------------------------------
 *		ExecOverlapSearchDone
 *
 *		Is this row, returned by a backward scan, entirely before the target,
 *		so that no further ones can overlap it?
 * ----------------------------------------------------------------
 */
bool
ExecOverlapSearchDone(OverlapSearch *search, TupleTableSlot *slot)
{
	Datum		value;
	bool		isnull;
	RangeType  *range;
	RangeBound	lower;
	RangeBound	upper;
	bool		empty;
	bool		result;

	if (!search->can_stop)
		return false;

	value = slot_getattr(slot, search->attno, &isnull);
	if (isnull)
		return false;

	range = DatumGetRangeTypeP(value);
	range_deserialize(search->typcache, range, &lower, &upper, &empty);
	result = !empty &&
		range_cmp_bounds(search->typcache, &upper, &search->lower) < 0;
	if ((Pointer) range != DatumGetPointer(value))
		pfree(range);

	return result;
}

/* ----------------------------------------------------------------
 *		ExecOverlapChecksPending
 *
 *		Has this transaction changed rows that might violate a WITHOUT OVERLAPS
 *		constraint with a B-tree index until they are checked?
 * ----------------------------------------------------------------
 */
bool
ExecOverlapChecksPending(void)
{
	return leader_has_postponed_rows || has_postponed_rows(InvalidOid);
}

/* ----------------------------------------------------------------
 *		ExecOverlapChecksCommand
 *
 *		Return the latest command that had such rows which have been checked
 *		since then, or InvalidCommandId.
 * ----------------------------------------------------------------
 */
CommandId
ExecOverlapChecksCommand(void)
{
	if (IsParallelWorker())
		return leader_postponed_last_cid;
	if (postponed_rows == NULL || postponed_rows_lxid != MyProc->vxid.lxid)
		return InvalidCommandId;
	return postponed_last_cid;
}

/* ----------------------------------------------------------------
 *		ExecSetOverlapChecksPending
 *
 *		Tell a parallel worker what the two functions above have returned in
 *		the leader.
 * ----------------------------------------------------------------
 */
void
ExecSetOverlapChecksPending(bool pending, CommandId cid)
{
	Assert(IsParallelWorker());
	leader_has_postponed_rows = pending;
	leader_postponed_last_cid = cid;
}

/*
 * Check for violation of an exclusion or unique constraint
 *
 * heap: the table containing the new tuple
 * index: the index supporting the constraint
 * indexInfo: info about the index, including the exclusion properties
 * tupleid: heap TID of the new tuple we have just inserted (invalid if we
 *		haven't inserted a new tuple yet)
 * values, isnull: the *index* column values computed for the new tuple
 * estate: an EState we can do evaluation in
 * newIndex: if true, we are trying to build a new index (this affects
 *		only the wording of error messages)
 * waitMode: whether to wait for concurrent inserters/deleters
 * violationOK: if true, don't throw error for violation
 * conflictTid: if not-NULL, the TID of the conflicting tuple is returned here
 *
 * Returns true if OK, false if actual or potential violation
 *
 * 'waitMode' determines what happens if a conflict is detected with a tuple
 * that was inserted or deleted by a transaction that's still running.
 * CEOUC_WAIT means that we wait for the transaction to commit, before
 * throwing an error or returning.  CEOUC_NOWAIT means that we report the
 * violation immediately; so the violation is only potential, and the caller
 * must recheck sometime later.  This behavior is convenient for deferred
 * exclusion checks; we need not bother queuing a deferred event if there is
 * definitely no conflict at insertion time.
 *
 * CEOUC_LIVELOCK_PREVENTING_WAIT is like CEOUC_NOWAIT, but we will sometimes
 * wait anyway, to prevent livelocking if two transactions try inserting at
 * the same time.  This is used with speculative insertions, for INSERT ON
 * CONFLICT statements. (See notes in file header)
 *
 * If violationOK is true, we just report the potential or actual violation to
 * the caller by returning 'false'.  Otherwise we throw a descriptive error
 * message here.  When violationOK is false, a false result is impossible.
 *
 * Note: The indexam is normally responsible for checking unique constraints,
 * so this normally only needs to be used for exclusion constraints.  But this
 * function is also called when doing a "pre-check" for conflicts on a unique
 * constraint, when doing speculative insertion.  Caller may use the returned
 * conflict TID to take further steps.
 */
static bool
check_exclusion_or_unique_constraint(Relation heap, Relation index,
									 IndexInfo *indexInfo,
									 const ItemPointerData *tupleid,
									 const Datum *values, const bool *isnull,
									 EState *estate, bool newIndex,
									 CEOUC_WAIT_MODE waitMode,
									 bool violationOK,
									 ItemPointer conflictTid)
{
	Oid		   *constr_procs;
	uint16	   *constr_strats;
	Oid		   *index_collations = index->rd_indcollation;
	int			indnkeyatts = IndexRelationGetNumberOfKeyAttributes(index);
	IndexScanDesc index_scan;
	ScanKeyData scankeys[INDEX_MAX_KEYS];
	SnapshotData DirtySnapshot;
	int			i;
	bool		conflict;
	bool		found_self;
	ExprContext *econtext;
	TupleTableSlot *existing_slot;
	TupleTableSlot *save_scantuple;
	int			nscankeys = indnkeyatts;
	bool		btree_overlaps = (indexInfo->ii_WithoutOverlaps &&
								  indexInfo->ii_Am == BTREE_AM_OID);
	OverlapScan oscan;
	ItemPointerData entrytid;
	ItemPointerData self_entrytid;

	if (indexInfo->ii_ExclusionOps)
	{
		constr_procs = indexInfo->ii_ExclusionProcs;
		constr_strats = indexInfo->ii_ExclusionStrats;
	}
	else
	{
		constr_procs = indexInfo->ii_UniqueProcs;
		constr_strats = indexInfo->ii_UniqueStrats;
	}

	/*
	 * If this is a WITHOUT OVERLAPS constraint, we must also forbid empty
	 * ranges/multiranges. This must happen before we look for NULLs below, or
	 * a UNIQUE constraint could insert an empty range along with a NULL
	 * scalar part.
	 */
	if (indexInfo->ii_WithoutOverlaps)
	{
		/*
		 * Look up the type from the heap tuple, but check the Datum from the
		 * index tuple.
		 */
		AttrNumber	attno = indexInfo->ii_IndexAttrNumbers[indnkeyatts - 1];

		if (!isnull[indnkeyatts - 1])
		{
			TupleDesc	tupdesc = RelationGetDescr(heap);
			Form_pg_attribute att = TupleDescAttr(tupdesc, attno - 1);
			TypeCacheEntry *typcache = lookup_type_cache(att->atttypid,
														 TYPECACHE_DOMAIN_BASE_INFO);
			char		typtype;

			if (OidIsValid(typcache->domainBaseType))
				typtype = get_typtype(typcache->domainBaseType);
			else
				typtype = typcache->typtype;

			ExecWithoutOverlapsNotEmpty(heap, att->attname,
										values[indnkeyatts - 1],
										typtype, att->atttypid);
		}
	}

	/*
	 * If any of the input values are NULL, and the index uses the default
	 * nulls-are-distinct mode, the constraint check is assumed to pass (i.e.,
	 * we assume the operators are strict).  Otherwise, we interpret the
	 * constraint as specifying IS NULL for each column whose input value is
	 * NULL.
	 */
	if (!indexInfo->ii_NullsNotDistinct)
	{
		for (i = 0; i < indnkeyatts; i++)
		{
			if (isnull[i])
				return true;
		}
	}

	/*
	 * Search the tuples that are in the index for any violations, including
	 * tuples that aren't visible yet.
	 */
	InitDirtySnapshot(DirtySnapshot);

	for (i = 0; i < indnkeyatts; i++)
	{
		ScanKeyEntryInitialize(&scankeys[i],
							   isnull[i] ? SK_ISNULL | SK_SEARCHNULL : 0,
							   i + 1,
							   constr_strats[i],
							   InvalidOid,
							   index_collations[i],
							   constr_procs[i],
							   values[i]);
	}
	if (btree_overlaps)
		nscankeys = overlap_scan_init(&oscan, index, values, isnull,
									  waitMode == CEOUC_LIVELOCK_PREVENTING_WAIT ||
									  conflictTid != NULL,
									  scankeys);

	/*
	 * Need a TupleTableSlot to put existing tuples in.
	 *
	 * To use FormIndexDatum, we have to make the econtext's scantuple point
	 * to this slot.  Be sure to save and restore caller's value for
	 * scantuple.
	 */
	existing_slot = table_slot_create(heap, NULL);

	econtext = GetPerTupleExprContext(estate);
	save_scantuple = econtext->ecxt_scantuple;
	econtext->ecxt_scantuple = existing_slot;

	/*
	 * May have to restart scan from this point if a potential conflict is
	 * found.
	 */
retry:
	conflict = false;
	found_self = false;
	if (btree_overlaps)
		overlap_scan_restart(&oscan);
	index_scan = index_beginscan(heap, index,
								 &DirtySnapshot, NULL, nscankeys, 0,
								 SO_NONE);
	index_rescan(index_scan, scankeys, nscankeys, NULL, 0);

	while (overlap_scan_getnext(index_scan,
								btree_overlaps ? BackwardScanDirection : ForwardScanDirection,
								existing_slot, &entrytid))
	{
		TransactionId xwait;
		XLTW_Oper	reason_wait;
		Datum		existing_values[INDEX_MAX_KEYS];
		bool		existing_isnull[INDEX_MAX_KEYS];
		char	   *error_new;
		char	   *error_existing;

		/*
		 * Ignore the entry for the tuple we're trying to check.
		 */
		if (ItemPointerIsValid(tupleid) &&
			ItemPointerEquals(tupleid, &existing_slot->tts_tid))
		{
			if (found_self)		/* should not happen */
				elog(ERROR, "found self tuple multiple times in index \"%s\"",
					 RelationGetRelationName(index));
			found_self = true;
			self_entrytid = entrytid;
			continue;
		}

		/*
		 * Extract the index column values and isnull flags from the existing
		 * tuple.
		 */
		FormIndexDatum(indexInfo, existing_slot, estate,
					   existing_values, existing_isnull);

		/* A B-tree index only gives us candidates for overlapping rows */
		if (btree_overlaps)
		{
			OverlapResult overlap;

			overlap = overlap_scan_check(&oscan,
										 existing_values[indnkeyatts - 1],
										 existing_isnull[indnkeyatts - 1],
										 !TransactionIdIsValid(DirtySnapshot.xmin) &&
										 !TransactionIdIsValid(DirtySnapshot.xmax),
										 &entrytid);
			if (overlap == OVERLAP_NO)
				continue;
			if (overlap == OVERLAP_NO_MORE)
				break;
		}

		/* If lossy indexscan, must recheck the condition */
		if (index_scan->xs_recheck)
		{
			if (!index_recheck_constraint(index,
										  constr_procs,
										  existing_values,
										  existing_isnull,
										  values))
				continue;		/* tuple doesn't actually match, so no
								 * conflict */
		}

		/*
		 * At this point we have either a conflict or a potential conflict.
		 *
		 * If an in-progress transaction is affecting the visibility of this
		 * tuple, we need to wait for it to complete and then recheck (unless
		 * the caller requested not to).  For simplicity we do rechecking by
		 * just restarting the whole scan --- this case probably doesn't
		 * happen often enough to be worth trying harder, and anyway we don't
		 * want to hold any index internal locks while waiting.
		 */
		xwait = TransactionIdIsValid(DirtySnapshot.xmin) ?
			DirtySnapshot.xmin : DirtySnapshot.xmax;

		if (TransactionIdIsValid(xwait) &&
			(waitMode == CEOUC_WAIT ||
			 (waitMode == CEOUC_LIVELOCK_PREVENTING_WAIT &&
			  DirtySnapshot.speculativeToken &&
			  TransactionIdPrecedes(GetCurrentTransactionId(), xwait))))
		{
			reason_wait = indexInfo->ii_ExclusionOps ?
				XLTW_RecheckExclusionConstr : XLTW_InsertIndex;
			index_endscan(index_scan);
			if (DirtySnapshot.speculativeToken)
				SpeculativeInsertionWait(DirtySnapshot.xmin,
										 DirtySnapshot.speculativeToken);
			else
				XactLockTableWait(xwait, heap,
								  &existing_slot->tts_tid, reason_wait);
			goto retry;
		}

		/*
		 * We have a definite conflict (or a potential one, but the caller
		 * didn't want to wait).  Return it to caller, or report it.
		 */
		if (violationOK)
		{
			conflict = true;
			if (conflictTid)
			{
				*conflictTid = existing_slot->tts_tid;

				/*
				 * The conflicting tuple decides the outcome of INSERT ... ON
				 * CONFLICT, so for SSI purposes it has been read, even when
				 * nothing gets written afterwards.  The dirty snapshot used
				 * by the scan is not an MVCC snapshot, so SSI ignored that
				 * read.  Read the tuple again with the query snapshot to
				 * record it. The result is of no interest here, the caller
				 * checks visibility itself.
				 *
				 * Some callers, such as the logical replication apply worker,
				 * may have not set es_snapshot.  Since such callers are not
				 * executing INSERT ... ON CONFLICT, there is nothing to
				 * record for SSI; skip the read in that case.
				 */
				if (IsolationIsSerializable() &&
					estate->es_snapshot != InvalidSnapshot)
				{
					INJECTION_POINT("check-exclusion-or-unique-constraint-conflict", NULL);
					(void) table_tuple_fetch_row_version(heap, conflictTid,
														 estate->es_snapshot,
														 existing_slot);
				}
			}
			break;
		}

		error_new = BuildIndexValueDescription(index, values, isnull);
		error_existing = BuildIndexValueDescription(index, existing_values,
													existing_isnull);
		if (newIndex)
			ereport(ERROR,
					(errcode(ERRCODE_EXCLUSION_VIOLATION),
					 errmsg("could not create exclusion constraint \"%s\"",
							RelationGetRelationName(index)),
					 error_new && error_existing ?
					 errdetail("Key %s conflicts with key %s.",
							   error_new, error_existing) :
					 errdetail("Key conflicts exist."),
					 errtableconstraint(heap,
										RelationGetRelationName(index))));
		else
			ereport(ERROR,
					(errcode(ERRCODE_EXCLUSION_VIOLATION),
					 errmsg("conflicting key value violates exclusion constraint \"%s\"",
							RelationGetRelationName(index)),
					 error_new && error_existing ?
					 errdetail("Key %s conflicts with existing key %s.",
							   error_new, error_existing) :
					 errdetail("Key conflicts with existing key."),
					 errtableconstraint(heap,
										RelationGetRelationName(index))));
	}

	index_endscan(index_scan);

	/*
	 * Ordinarily, at this point the search should have found the originally
	 * inserted tuple (if any), unless we exited the loop early because of
	 * conflict.  However, it is possible to define exclusion constraints for
	 * which that wouldn't be true --- for instance, if the operator is <>. So
	 * we no longer complain if found_self is still false.
	 */

	if (btree_overlaps)
	{
		overlap_scan_end(&oscan, conflict);
		if (!conflict && found_self)
			remove_postponed_row(RelationGetRelid(index), &self_entrytid);
	}

	econtext->ecxt_scantuple = save_scantuple;

	ExecDropSingleTupleTableSlot(existing_slot);

#ifdef USE_INJECTION_POINTS
	if (!conflict)
		INJECTION_POINT("check-exclusion-or-unique-constraint-no-conflict", NULL);
#endif

	return !conflict;
}

/*
 * Check for violation of an exclusion constraint
 *
 * This is a dumbed down version of check_exclusion_or_unique_constraint
 * for external callers. They don't need all the special modes.
 */
void
check_exclusion_constraint(Relation heap, Relation index,
						   IndexInfo *indexInfo,
						   const ItemPointerData *tupleid,
						   const Datum *values, const bool *isnull,
						   EState *estate, bool newIndex)
{
	(void) check_exclusion_or_unique_constraint(heap, index, indexInfo, tupleid,
												values, isnull,
												estate, newIndex,
												CEOUC_WAIT, false, NULL);
}

/*
 * Check for violation of a WITHOUT GAPS constraint
 *
 * The periods of all rows that have the given key must form a single
 * contiguous range, or there must be no such rows.  The period in "values"
 * and the row it is from don't matter.
 *
 * As with exclusion constraints, rows that other transactions are inserting,
 * updating or deleting at the same time matter, so we wait for them to finish.
 * Two transactions that change rows with the same key can't both miss the
 * other one's changes, since each does this after its own changes.  If they
 * wait for each other, that is a deadlock, and one of them fails.
 */
void
check_without_gaps_constraint(Relation heap, Relation index,
							  IndexInfo *indexInfo,
							  const Datum *values, const bool *isnull,
							  EState *estate)
{
	int			nkeys = IndexRelationGetNumberOfKeyAttributes(index) - 1;
	Oid			periodtype;
	bool		is_multirange;
	TypeCacheEntry *typcache;
	ScanKeyData scankeys[INDEX_MAX_KEYS];
	SnapshotData DirtySnapshot;
	IndexScanDesc index_scan;
	ExprContext *econtext;
	TupleTableSlot *existing_slot;
	TupleTableSlot *save_scantuple;
	MemoryContext tmpcontext;
	MemoryContext oldcontext;
	RangeType **ranges;
	int			nranges;
	int			maxranges;
	MultirangeType *covered;

	Assert(indexInfo->ii_WithoutOverlaps && nkeys > 0);

	for (int i = 0; i < nkeys; i++)
	{
		/* Keys with nulls are all different, unless NULLS NOT DISTINCT */
		if (isnull[i] && !indexInfo->ii_NullsNotDistinct)
			return;

		ScanKeyEntryInitialize(&scankeys[i],
							   isnull[i] ? SK_ISNULL | SK_SEARCHNULL : 0,
							   i + 1,
							   indexInfo->ii_ExclusionStrats[i],
							   InvalidOid,
							   index->rd_indcollation[i],
							   indexInfo->ii_ExclusionProcs[i],
							   values[i]);
	}

	/* The index might use an opclass for any range, so look at the table */
	periodtype = getBaseType(TupleDescAttr(RelationGetDescr(heap),
										   indexInfo->ii_IndexAttrNumbers[nkeys] - 1)->atttypid);
	is_multirange = type_is_multirange(periodtype);
	typcache = lookup_type_cache(is_multirange ? periodtype :
								 get_range_multirange(periodtype),
								 TYPECACHE_MULTIRANGE_INFO);

	tmpcontext = AllocSetContextCreate(CurrentMemoryContext,
									   "WITHOUT GAPS check",
									   ALLOCSET_SMALL_SIZES);

	InitDirtySnapshot(DirtySnapshot);
	existing_slot = table_slot_create(heap, NULL);
	econtext = GetPerTupleExprContext(estate);
	save_scantuple = econtext->ecxt_scantuple;
	econtext->ecxt_scantuple = existing_slot;

retry:
	MemoryContextReset(tmpcontext);
	nranges = 0;
	maxranges = 16;
	ranges = MemoryContextAlloc(tmpcontext, maxranges * sizeof(RangeType *));

	index_scan = index_beginscan(heap, index, &DirtySnapshot, NULL, nkeys, 0,
								 SO_NONE);
	index_rescan(index_scan, scankeys, nkeys, NULL, 0);

	while (index_getnext_slot(index_scan, ForwardScanDirection, existing_slot))
	{
		TransactionId xwait;
		Datum		existing_values[INDEX_MAX_KEYS];
		bool		existing_isnull[INDEX_MAX_KEYS];
		Datum		period;
		RangeType **newranges;
		int			nnewranges;

		CHECK_FOR_INTERRUPTS();

		FormIndexDatum(indexInfo, existing_slot, estate,
					   existing_values, existing_isnull);

		/* If lossy indexscan, must recheck the condition */
		if (index_scan->xs_recheck)
		{
			bool		matches = true;

			for (int i = 0; i < nkeys && matches; i++)
			{
				if (isnull[i] || existing_isnull[i])
					matches = (isnull[i] && existing_isnull[i]);
				else
					matches = DatumGetBool(OidFunctionCall2Coll(indexInfo->ii_ExclusionProcs[i],
																index->rd_indcollation[i],
																existing_values[i],
																values[i]));
			}
			if (!matches)
				continue;
		}

		/* Wait for others, as in check_exclusion_or_unique_constraint() */
		xwait = TransactionIdIsValid(DirtySnapshot.xmin) ?
			DirtySnapshot.xmin : DirtySnapshot.xmax;
		if (TransactionIdIsValid(xwait))
		{
			index_endscan(index_scan);
			if (DirtySnapshot.speculativeToken)
				SpeculativeInsertionWait(DirtySnapshot.xmin,
										 DirtySnapshot.speculativeToken);
			else
				XactLockTableWait(xwait, heap, &existing_slot->tts_tid,
								  XLTW_RecheckExclusionConstr);
			goto retry;
		}

		/* A null period, possible with UNIQUE, says nothing about the time */
		if (existing_isnull[nkeys])
			continue;

		/* Remember the period, which might be in the slot's buffer */
		oldcontext = MemoryContextSwitchTo(tmpcontext);
		period = PointerGetDatum(PG_DETOAST_DATUM_COPY(existing_values[nkeys]));
		if (is_multirange)
			multirange_deserialize(typcache->rngtype,
								   DatumGetMultirangeTypeP(period),
								   &nnewranges, &newranges);
		else
		{
			newranges = palloc_object(RangeType *);
			newranges[0] = DatumGetRangeTypeP(period);
			nnewranges = 1;
		}
		while (nranges + nnewranges > maxranges)
		{
			maxranges *= 2;
			ranges = repalloc_array(ranges, RangeType *, maxranges);
		}
		for (int i = 0; i < nnewranges; i++)
			ranges[nranges++] = newranges[i];
		MemoryContextSwitchTo(oldcontext);
	}

	index_endscan(index_scan);

	/* This merges adjacent ranges, so more than one remains if there's a gap */
	oldcontext = MemoryContextSwitchTo(tmpcontext);
	covered = make_multirange(typcache->type_id, typcache->rngtype,
							  nranges, ranges);
	if (covered->rangeCount > 1)
	{
		RangeBound	lower1,
					upper1,
					lower2,
					upper2;
		RangeType  *gap;
		Datum		gap_values[INDEX_MAX_KEYS];
		bool		gap_isnull[INDEX_MAX_KEYS];
		char	   *error_gap;

		/* Report the first gap */
		multirange_get_bounds(typcache->rngtype, covered, 0, &lower1, &upper1);
		multirange_get_bounds(typcache->rngtype, covered, 1, &lower2, &upper2);
		upper1.inclusive = !upper1.inclusive;
		upper1.lower = true;
		lower2.inclusive = !lower2.inclusive;
		lower2.lower = false;
		gap = make_range(typcache->rngtype, &upper1, &lower2, false, NULL);

		memcpy(gap_values, values, nkeys * sizeof(Datum));
		memcpy(gap_isnull, isnull, nkeys * sizeof(bool));
		gap_values[nkeys] = is_multirange ?
			MultirangeTypePGetDatum(make_multirange(typcache->type_id,
													typcache->rngtype, 1, &gap)) :
			RangeTypePGetDatum(gap);
		gap_isnull[nkeys] = false;
		error_gap = BuildIndexValueDescription(index, gap_values, gap_isnull);

		ereport(ERROR,
				(errcode(ERRCODE_CHECK_VIOLATION),
				 errmsg("gap between rows of table \"%s\" violates constraint \"%s\"",
						RelationGetRelationName(heap),
						RelationGetRelationName(index)),
				 error_gap ?
				 errdetail("No row covers key %s.", error_gap) : 0,
				 errtableconstraint(heap, RelationGetRelationName(index))));
	}
	MemoryContextSwitchTo(oldcontext);
	MemoryContextDelete(tmpcontext);

	econtext->ecxt_scantuple = save_scantuple;
	ExecDropSingleTupleTableSlot(existing_slot);
}

/*
 * Check existing tuple's index values to see if it really matches the
 * exclusion condition against the new_values.  Returns true if conflict.
 */
static bool
index_recheck_constraint(Relation index, const Oid *constr_procs,
						 const Datum *existing_values, const bool *existing_isnull,
						 const Datum *new_values)
{
	int			indnkeyatts = IndexRelationGetNumberOfKeyAttributes(index);
	int			i;

	for (i = 0; i < indnkeyatts; i++)
	{
		/* Assume the exclusion operators are strict */
		if (existing_isnull[i])
			return false;

		if (!DatumGetBool(OidFunctionCall2Coll(constr_procs[i],
											   index->rd_indcollation[i],
											   existing_values[i],
											   new_values[i])))
			return false;
	}

	return true;
}

/*
 * Check if ExecInsertIndexTuples() should pass indexUnchanged hint.
 *
 * When the executor performs an UPDATE that requires a new round of index
 * tuples, determine if we should pass 'indexUnchanged' = true hint for one
 * single index.
 */
static bool
index_unchanged_by_update(ResultRelInfo *resultRelInfo, EState *estate,
						  IndexInfo *indexInfo, Relation indexRelation)
{
	Bitmapset  *updatedCols;
	Bitmapset  *extraUpdatedCols;
	Bitmapset  *allUpdatedCols;
	bool		hasexpression = false;
	List	   *idxExprs;

	/*
	 * Check cache first
	 */
	if (indexInfo->ii_CheckedUnchanged)
		return indexInfo->ii_IndexUnchanged;
	indexInfo->ii_CheckedUnchanged = true;

	/*
	 * Check for indexed attribute overlap with updated columns.
	 *
	 * Only do this for key columns.  A change to a non-key column within an
	 * INCLUDE index should not be counted here.  Non-key column values are
	 * opaque payload state to the index AM, a little like an extra table TID.
	 *
	 * Note that row-level BEFORE triggers won't affect our behavior, since
	 * they don't affect the updatedCols bitmaps generally.  It doesn't seem
	 * worth the trouble of checking which attributes were changed directly.
	 */
	updatedCols = ExecGetUpdatedCols(resultRelInfo, estate);
	extraUpdatedCols = ExecGetExtraUpdatedCols(resultRelInfo, estate);
	for (int attr = 0; attr < indexInfo->ii_NumIndexKeyAttrs; attr++)
	{
		int			keycol = indexInfo->ii_IndexAttrNumbers[attr];

		if (keycol <= 0)
		{
			/*
			 * Skip expressions for now, but remember to deal with them later
			 * on
			 */
			hasexpression = true;
			continue;
		}

		if (bms_is_member(keycol - FirstLowInvalidHeapAttributeNumber,
						  updatedCols) ||
			bms_is_member(keycol - FirstLowInvalidHeapAttributeNumber,
						  extraUpdatedCols))
		{
			/* Changed key column -- don't hint for this index */
			indexInfo->ii_IndexUnchanged = false;
			return false;
		}
	}

	/*
	 * When we get this far and index has no expressions, return true so that
	 * index_insert() call will go on to pass 'indexUnchanged' = true hint.
	 *
	 * The _absence_ of an indexed key attribute that overlaps with updated
	 * attributes (in addition to the total absence of indexed expressions)
	 * shows that the index as a whole is logically unchanged by UPDATE.
	 */
	if (!hasexpression)
	{
		indexInfo->ii_IndexUnchanged = true;
		return true;
	}

	/*
	 * Need to pass only one bms to expression_tree_walker helper function.
	 * Avoid allocating memory in common case where there are no extra cols.
	 */
	if (!extraUpdatedCols)
		allUpdatedCols = updatedCols;
	else
		allUpdatedCols = bms_union(updatedCols, extraUpdatedCols);

	/*
	 * We have to work slightly harder in the event of indexed expressions,
	 * but the principle is the same as before: try to find columns (Vars,
	 * actually) that overlap with known-updated columns.
	 *
	 * If we find any matching Vars, don't pass hint for index.  Otherwise
	 * pass hint.
	 */
	idxExprs = RelationGetIndexExpressions(indexRelation);
	hasexpression = index_expression_changed_walker((Node *) idxExprs,
													allUpdatedCols);
	list_free(idxExprs);
	if (extraUpdatedCols)
		bms_free(allUpdatedCols);

	if (hasexpression)
	{
		indexInfo->ii_IndexUnchanged = false;
		return false;
	}

	/*
	 * Deliberately don't consider index predicates.  We should even give the
	 * hint when result rel's "updated tuple" has no corresponding index
	 * tuple, which is possible with a partial index (provided the usual
	 * conditions are met).
	 */
	indexInfo->ii_IndexUnchanged = true;
	return true;
}

/*
 * Indexed expression helper for index_unchanged_by_update().
 *
 * Returns true when Var that appears within allUpdatedCols located.
 */
static bool
index_expression_changed_walker(Node *node, Bitmapset *allUpdatedCols)
{
	if (node == NULL)
		return false;

	if (IsA(node, Var))
	{
		Var		   *var = (Var *) node;

		if (bms_is_member(var->varattno - FirstLowInvalidHeapAttributeNumber,
						  allUpdatedCols))
		{
			/* Var was updated -- indicates that we should not hint */
			return true;
		}

		/* Still haven't found a reason to not pass the hint */
		return false;
	}

	return expression_tree_walker(node, index_expression_changed_walker,
								  allUpdatedCols);
}

/*
 * ExecWithoutOverlapsNotEmpty - raise an error if the tuple has an empty
 * range or multirange in the given attribute.
 */
static void
ExecWithoutOverlapsNotEmpty(Relation rel, NameData attname, Datum attval, char typtype, Oid atttypid)
{
	bool		isempty;
	RangeType  *r;
	MultirangeType *mr;

	switch (typtype)
	{
		case TYPTYPE_RANGE:
			r = DatumGetRangeTypeP(attval);
			isempty = RangeIsEmpty(r);
			break;
		case TYPTYPE_MULTIRANGE:
			mr = DatumGetMultirangeTypeP(attval);
			isempty = MultirangeIsEmpty(mr);
			break;
		default:
			elog(ERROR, "WITHOUT OVERLAPS column \"%s\" is not a range or multirange",
				 NameStr(attname));
	}

	/* Report a CHECK_VIOLATION */
	if (isempty)
		ereport(ERROR,
				(errcode(ERRCODE_CHECK_VIOLATION),
				 errmsg("empty WITHOUT OVERLAPS value found in column \"%s\" in relation \"%s\"",
						NameStr(attname), RelationGetRelationName(rel))));
}

/*
 * recheck_trigger_will_fire
 *		Will the trigger that rechecks the given index's constraint be fired?
 *
 * It isn't if the user has disabled it, or if session_replication_role is
 * "replica", as in logical replication workers.
 */
static bool
recheck_trigger_will_fire(ResultRelInfo *resultRelInfo, Oid indexoid)
{
	TriggerDesc *trigdesc = resultRelInfo->ri_TrigDesc;

	if (trigdesc == NULL)
		return false;

	for (int i = 0; i < trigdesc->numtriggers; i++)
	{
		Trigger    *trigger = &trigdesc->triggers[i];

		if (trigger->tgfoid == F_UNIQUE_KEY_RECHECK &&
			trigger->tgconstrindid == indexoid)
		{
			if (trigger->tgenabled == TRIGGER_FIRES_ALWAYS)
				return true;
			return trigger->tgenabled ==
				(SessionReplicationRole == SESSION_REPLICATION_ROLE_REPLICA ?
				 TRIGGER_FIRES_ON_REPLICA : TRIGGER_FIRES_ON_ORIGIN);
		}
	}

	return false;
}
