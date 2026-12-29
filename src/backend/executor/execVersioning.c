/*-------------------------------------------------------------------------
 *
 * execVersioning.c
 *	  Executor support for system-versioned tables
 *
 * A table with system versioning holds current rows only.  When a row is
 * updated or deleted, its old version goes to the history table, together
 * with the span of system time during which it was current.  So the state of
 * the table as of system time t consists of the rows of both tables with
 * start <= t < end.
 *
 * INTERFACE ROUTINES
 *		ExecVersioningPrepareChange	find out if the system time is too early
 *		ExecVersioningBeginChange	look at the old row before a change
 *		ExecVersioningAcceptRow		adjust the system time for a new row
 *		ExecVersioningSaveOldRow	remember the old row after the change
 *		ExecVersioningRowStart		get the start of system time for a new row
 *		ExecVersioningCheckKey		check a new row against the history
 *		ExecVersioningCountChange	count rows of DELETE HISTORY and the like
 *		ExecVersioningFlush			write the old rows to the history table
 *		ExecVersioningDiscard		forget the old rows
 *		ExecVersioningFlushPending	likewise, for all commands that are running
 *
 * NOTES
 *
 * Columns WITHOUT SYSTEM VERSIONING.  If an update changes such columns only,
 * the row keeps its start of system time, and there is no history row.
 *
 * System time.  A new row version starts at the system time of the
 * transaction (see systime.c), and the old one ends at the same time.  If the
 * old version was written by the same transaction, nobody else has ever seen
 * it, and it would have been current for no time at all.  In that case, there
 * is no history row, and the new version keeps the start of the old one.
 *
 * Time conflicts.  Transactions don't commit in the order of their system
 * times.  So it can happen that the old version has a start that isn't before
 * our system time.  Then there is no way to replace it at that time; history
 * would have to be rewritten.  By default, that's a serialization failure.
 * The transaction gets a later system time when it is retried.  With TIME
 * CONFLICT ADJUST, we move on to a system time after the start of the old
 * version instead, which means that our transaction as a whole no longer
 * happens at a single point of system time.
 *
 * But a row that replaces another one always starts when that one ends, or
 * something would be missing from the history for the time in between.  If the
 * old row has ended already, it's too late to adjust the system time for the
 * new one, so that's a serialization failure nevertheless.  If the old row is
 * a version of our own transaction from before the adjustment, it goes to the
 * history like any other in these cases.
 *
 * There is a similar conflict without an old version.  If a transaction with
 * a later system time has deleted a row with a given key, and then we insert
 * a new row with that key, there would be a span of time with two such rows.
 * That's why we look for the key in the history table when inserting into a
 * unique index.  By that time, the index has made sure that no concurrent
 * transaction is about to delete such a row.  This isn't done for unique
 * indexes with expressions or a predicate, see IndexHasHistoryKey().
 *
 * Suspended versioning.  Old versions are lost while system versioning is
 * suspended.  Everything else is as usual, including time conflicts, because
 * the history that exists already must not be contradicted.
 *
 * Who and how.  A table can have columns that record who has changed a row last
 * and what the change was, see ExecVersioningRecordChange().  They are like the
 * start of system time: each version has its own values, and those of an old
 * version go to the history with it.  That says nothing about a deletion, so
 * there is an option to add an extra row to the history for that, see
 * ExecVersioningSaveDeletion().
 *
 * Logical replication.  If the publisher sends the start of system time, its
 * history is replicated as a table of its own.  Then we take the system time
 * of the publisher and don't write any history here.
 *
 * Writing the history.  Old rows are collected and written many at a time, at
 * the latest at the end of the statement before AFTER triggers are fired.  If
 * there are BEFORE ROW triggers or volatile functions in RETURNING, these can
 * look at the history or delete from it, so it is written before each call.
 * Functions can be called from anywhere else, too, such as SET or WHERE.  So
 * all backend-local rows are also written before a nested command starts, and
 * before a subtransaction, whose rollback must not take them along.
 * The history table has neither constraints nor triggers, and the privileges
 * of the user on it don't matter.  From the point of view of transactions, it
 * is a normal table: the history goes away if the change is rolled back.
 *
 * Partitions.  The history can be partitioned by the end of system time.  We
 * never create a partition here, since that takes strong locks in the middle
 * of a transaction.  If there is none for a row, the default partition gets
 * it.  See historymaint.c for the rest.
 *
 *
 * Portions Copyright (c) 1996-2026, PostgreSQL Global Development Group
 * Portions Copyright (c) 1994, Regents of the University of California
 *
 *
 * IDENTIFICATION
 *	  src/backend/executor/execVersioning.c
 *
 *-------------------------------------------------------------------------
 */
#include "postgres.h"

#include "access/genam.h"
#include "access/heapam.h"
#include "access/htup_details.h"
#include "access/systime.h"
#include "access/sysattr.h"
#include "access/table.h"
#include "access/tableam.h"
#include "access/xact.h"
#include "catalog/pg_am_d.h"
#include "catalog/pg_period.h"
#include "catalog/pg_publication.h"
#include "catalog/pg_system_versioning.h"
#include "commands/historymaint.h"
#include "commands/tablecmds.h"
#include "commands/trigger.h"
#include "executor/executor.h"
#include "executor/execVersioning.h"
#include "executor/nodeModifyTable.h"
#include "lib/ilist.h"
#include "miscadmin.h"
#include "storage/latch.h"
#include "storage/lmgr.h"
#include "utils/builtins.h"
#include "utils/datum.h"
#include "utils/fmgroids.h"
#include "utils/lsyscache.h"
#include "utils/memutils.h"
#include "utils/rangetypes.h"
#include "utils/rel.h"
#include "utils/resowner.h"
#include "utils/rls.h"
#include "utils/snapmgr.h"
#include "utils/syscache.h"
#include "utils/timestamp.h"
#include "utils/wait_event.h"

/* GUC variable */
char	   *client_userid = NULL;

/* Write the collected rows when there are that many, or that much data */
#define MAX_HISTORY_TUPLES		1000
#define MAX_HISTORY_BYTES		65535

/*
 * A unique key of the table that is looked for in the history, too
 */
typedef struct HistoryKey
{
	int			number;			/* position in the list of keys */
	Oid			uniqueindex;	/* the unique index of the table */
	bool		nullsnotdistinct;	/* are nulls equal? */
	int			nkeys;			/* number of key columns */
	AttrNumber	attnums[INDEX_MAX_KEYS];	/* their numbers in the table */

	/* WITHOUT OVERLAPS column of the key, if any */
	AttrNumber	rangeattno;
	FmgrInfo	overlaps;
} HistoryKey;

/*
 * What it takes to look for such a key in a history table
 */
typedef struct HistoryKeyIndex
{
	Relation	index;			/* index of the history on (key columns, end) */
	ScanKeyData skeys[INDEX_MAX_KEYS];	/* scan keys, without the values */
	AttrNumber	rangeattno;		/* WITHOUT OVERLAPS column in the history */
} HistoryKeyIndex;

/*
 * A table that has rows of the history: either the history table itself, or
 * one of its partitions
 *
 * Partitions are opened when they are needed for the first time.
 */
typedef struct HistoryTarget
{
	Oid			relid;
	TimestampTz lower;			/* the end of system time is in this range, */
	TimestampTz upper;			/* or anywhere in the default partition */
	bool		isdefault;

	Relation	rel;			/* NULL if it isn't open */
	AttrNumber	startattno;		/* start and end column */
	AttrNumber	endattno;
	AttrNumber *attmap;			/* maps columns to those of the table */
	HistoryKeyIndex *keys;		/* one for each HistoryKey */
	TupleTableSlot *keyslot;	/* for index scans */

	/* rows to be written */
	ResultRelInfo *relInfo;		/* for index insertions; NULL until needed */
	TupleTableSlot **slots;
	int			nslots;
	Size		nbytes;
	BulkInsertState bistate;
} HistoryTarget;

/*
 * The history of a table
 */
typedef struct HistoryTargets
{
	Relation	rel;			/* the table */
	Relation	histrel;		/* its history table, partitioned or not */
	const char *startcol;		/* names of the columns for system time */
	const char *endcol;
	List	   *keys;			/* list of HistoryKey */
	List	   *targets;		/* list of HistoryTarget, one of them for the
								 * default partition */
	MemoryContext context;		/* for all of this */
} HistoryTargets;

/*
 * State for one system-versioned result relation
 */
typedef struct ResultRelVersioning
{
	ResultRelInfo *resultRelInfo;
	bool		adjust;			/* TIME CONFLICT ADJUST? */
	bool		suspended;		/* SYSTEM VERSIONING SUSPEND? */
	bool		extrarow;		/* ON DELETE ADD EXTRA ROW? */
	bool		import;			/* are we importing rows with system times? */
	TimestampTz newsince;		/* start of system versioning if it was set up
								 * by this transaction, else 0 */
	AttrNumber	startattno;		/* start column in the table */
	AttrNumber	operationattno; /* column for the operation, or 0 */

	HistoryTargets *history;
	bool		has_unversioned;	/* any columns WITHOUT SYSTEM VERSIONING? */

	/* for ExecVersioningFlushPending() */
	EState	   *estate;
	bool		pending;		/* in pending_versionings? */
	bool		flushing;		/* is FlushHistory() at work? */
	int			nestlevel;		/* transaction nesting level of the command */
	ResourceOwner owner;		/* resource owner of the command */
	dlist_node	pendingnode;

	/* the row that is being changed */
	TupleTableSlot *oldslot;
	TimestampTz oldstart;		/* its start of system time */
	bool		own;			/* is it a version of our own transaction? */
	bool		inserted;		/* did our transaction insert the row, as far
								 * as recorded? */
	bool		unchanged;		/* no change in versioned columns? */
	TimestampTz newstart;		/* start of the new version, end of the old */
	uint64		timeuse;		/* our use of the system time for a change
								 * that hasn't succeeded yet, else 0 */
} ResultRelVersioning;

/*
 * Where DELETE HISTORY, REDACT HISTORY and ERASE find the system time of a row
 */
typedef struct HistoryRowTimes
{
	TupleTableSlot *slot;
	AttrNumber	startattno;
	AttrNumber	endattno;		/* 0 for a current row */
} HistoryRowTimes;

/* All result relations of running commands that have collected rows */
static dlist_head pending_versionings = DLIST_STATIC_INIT(pending_versionings);

static ResultRelVersioning *GetVersioning(ResultRelInfo *resultRelInfo,
										  EState *estate);
static void FetchOldRow(ResultRelVersioning *versioning, ItemPointer tupleid);
static HistoryTargets *OpenHistory(Relation rel, Oid histrelid,
								   Oid indexoid, LOCKMODE lockmode);
static void OpenHistoryTarget(HistoryTargets *history, HistoryTarget *target);
static void CloseHistory(HistoryTargets *history);
static HistoryTarget *GetHistoryTarget(HistoryTargets *history,
									   TimestampTz end);
static HistoryKey *MakeHistoryKey(Relation rel, Relation uniqueindex);
static void MakeHistoryKeyIndex(HistoryTargets *history,
								HistoryTarget *target, HistoryKey *key,
								HistoryKeyIndex *keyindex);
static TimestampTz LatestHistoryEnd(HistoryTargets *history, HistoryKey *key,
									TupleTableSlot *slot, TimestampTz start);
static bool KeyIsUnchanged(HistoryKey *key, TupleTableSlot *oldslot,
						   TupleTableSlot *newslot);
static bool OnlyUnversionedChanged(ResultRelVersioning *versioning,
								   TupleTableSlot *oldslot,
								   TupleTableSlot *newslot);
pg_noreturn static void ReportTimeConflict(Relation rel, TimestampTz rowtime,
										   TimestampTz systemtime);
static void WarnTimeAdjusted(Relation rel, TimestampTz systemtime);
static void AddHistoryRow(ResultRelVersioning *versioning, EState *estate,
						  TupleTableSlot *rowslot, TimestampTz end,
						  bool deletion);
static Datum MakeRecordedValue(Form_pg_attribute att, char operation);
static void CheckImportedRow(ResultRelVersioning *versioning,
							 HistoryTarget *target, TupleTableSlot *histslot);
static bool FindOverlappingRow(ResultRelVersioning *versioning,
							   HistoryKey *key, HistoryTarget *histtarget,
							   TupleTableSlot *histslot,
							   TimestampTz start, TimestampTz end,
							   TimestampTz *otherstart, TimestampTz *otherend);
pg_noreturn static void ReportImportConflict(Relation rel, TimestampTz start,
											 TimestampTz end,
											 TimestampTz otherstart,
											 TimestampTz otherend);
static void FlushHistory(ResultRelVersioning *versioning, EState *estate);
static void FlushHistoryTarget(HistoryTarget *target, EState *estate);
static void WaitForSystemTime(Relation rel, TimestampTz start);


/*
 * GetVersioning
 *		Return the versioning state of a result relation, setting it up if
 *		that hasn't happened yet.
 */
static ResultRelVersioning *
GetVersioning(ResultRelInfo *resultRelInfo, EState *estate)
{
	Relation	rel = resultRelInfo->ri_RelationDesc;
	ResultRelVersioning *versioning = resultRelInfo->ri_Versioning;
	FormData_pg_system_versioning form;
	FormData_pg_period period;
	MemoryContext oldcontext;

	if (versioning)
		return versioning;

	Assert(RelationIsSystemVersioned(rel));

	oldcontext = MemoryContextSwitchTo(estate->es_query_cxt);

	versioning = palloc0_object(ResultRelVersioning);
	versioning->resultRelInfo = resultRelInfo;
	versioning->estate = estate;

	if (!GetSystemVersioning(RelationGetRelid(rel), &form))
		elog(ERROR, "cache lookup failed for system versioning of relation %u",
			 RelationGetRelid(rel));
	versioning->adjust = (form.svconflict == TIME_CONFLICT_ADJUST);
	versioning->suspended = form.svsuspended;
	versioning->extrarow = form.svextrarow;

	if (!GetSystemPeriod(RelationGetRelid(rel), &period))
		elog(ERROR, "cache lookup failed for system-time period of relation %u",
			 RelationGetRelid(rel));
	versioning->startattno = period.perstart;

	/*
	 * Whoever changes the table has locked its history, too.  By locking out
	 * all others, an import can compare versions without missing any that
	 * others are about to write.
	 */
	versioning->import =
		(ExecSystemTimeSource(resultRelInfo) == SYSTEM_TIME_IMPORTED);

	versioning->history = OpenHistory(rel, form.svhistrelid, InvalidOid,
									  versioning->import ?
									  ShareRowExclusiveLock :
									  RowExclusiveLock);

	/*
	 * DETACH PARTITION creates a history table, too, but the history itself
	 * is an older one then.
	 */
	if (versioning->history->histrel->rd_createSubid != InvalidSubTransactionId &&
		form.svsince >= GetInitialSystemTime())
		versioning->newsince = form.svsince;

	for (int i = 0; i < RelationGetNumberOfAttributes(rel); i++)
	{
		Form_pg_attribute att = TupleDescAttr(RelationGetDescr(rel), i);

		if (!att->attisdropped && !att->attversioned)
			versioning->has_unversioned = true;
		if (!att->attisdropped &&
			att->attgenerated == ATTRIBUTE_GENERATED_OPERATION)
			versioning->operationattno = att->attnum;
	}

	versioning->oldslot = table_slot_create(rel, &estate->es_tupleTable);

	resultRelInfo->ri_Versioning = versioning;
	estate->es_versioned_result_relations =
		lappend(estate->es_versioned_result_relations, versioning);

	MemoryContextSwitchTo(oldcontext);

	return versioning;
}

/*
 * OpenHistory
 *		Open the history table of a table, and prepare for looking for keys and
 *		for new rows.
 *
 * If "onlyindex" is valid, only the key with that unique index matters.
 *
 * If the history is partitioned, others can add partitions.  What makes sure
 * that we don't miss any is that we lock the default partition first, since
 * its rows would have to move to the new one.  Partitions can't go away while
 * we have a lock on the partitioned table.
 */
static HistoryTargets *
OpenHistory(Relation rel, Oid histrelid, Oid onlyindex, LOCKMODE lockmode)
{
	HistoryTargets *history = palloc0_object(HistoryTargets);
	FormData_pg_period period;

	if (!GetSystemPeriod(RelationGetRelid(rel), &period))
		elog(ERROR, "cache lookup failed for system-time period of relation %u",
			 RelationGetRelid(rel));

	history->context = CurrentMemoryContext;
	history->rel = rel;
	history->histrel = table_open(histrelid, lockmode);
	history->startcol = get_attname(RelationGetRelid(rel), period.perstart,
									false);
	history->endcol = get_attname(RelationGetRelid(rel), period.perend, false);

	foreach_oid(indexoid, RelationGetIndexList(rel))
	{
		Relation	index;

		if (OidIsValid(onlyindex) && indexoid != onlyindex)
			continue;
		index = index_open(indexoid, AccessShareLock);

		/*
		 * While CREATE INDEX CONCURRENTLY is at work, or if it has failed,
		 * the key isn't enforced for the current rows, either.  Once it is,
		 * all writers have to look at the history, although the index isn't
		 * valid yet, see CheckNewHistoryKey().
		 */
		if (index->rd_index->indisready && IndexHasHistoryKey(index))
		{
			HistoryKey *key = MakeHistoryKey(rel, index);

			key->number = list_length(history->keys);
			history->keys = lappend(history->keys, key);
		}
		index_close(index, NoLock);
	}

	if (history->histrel->rd_rel->relkind == RELKIND_PARTITIONED_TABLE)
	{
		LockDefaultHistoryPartition(history->histrel, RowExclusiveLock);
		foreach_ptr(HistoryPartition, part, GetHistoryPartitions(history->histrel))
		{
			HistoryTarget *target = palloc0_object(HistoryTarget);

			target->relid = part->relid;
			target->lower = part->lower;
			target->upper = part->upper;
			target->isdefault = part->isdefault;
			history->targets = lappend(history->targets, target);
		}
	}
	else
	{
		HistoryTarget *target = palloc0_object(HistoryTarget);

		target->relid = histrelid;
		target->isdefault = true;
		OpenHistoryTarget(history, target);
		history->targets = list_make1(target);
	}

	return history;
}

/*
 * OpenHistoryTarget
 *		Open one of the tables with rows of the history.
 */
static void
OpenHistoryTarget(HistoryTargets *history, HistoryTarget *target)
{
	Relation	rel = history->rel;
	Relation	histrel;
	TupleDesc	tupdesc;
	int			ncolumns = 0;
	MemoryContext oldcontext;

	if (target->rel)
		return;

	oldcontext = MemoryContextSwitchTo(history->context);

	histrel = table_open(target->relid,
						 target->relid == RelationGetRelid(history->histrel) ?
						 NoLock : RowExclusiveLock);
	tupdesc = RelationGetDescr(histrel);

	/* Match the columns by name */
	target->attmap = palloc0_array(AttrNumber, tupdesc->natts);
	for (int i = 0; i < tupdesc->natts; i++)
	{
		Form_pg_attribute att = TupleDescAttr(tupdesc, i);
		AttrNumber	attnum;

		if (att->attisdropped)
			continue;
		attnum = get_attnum(RelationGetRelid(rel), NameStr(att->attname));

		/* DROP COLUMN ... KEEP HISTORY leaves it only in the history */
		if (attnum == InvalidAttrNumber)
			continue;

		if (attnum < 0 ||
			TupleDescAttr(RelationGetDescr(rel), attnum - 1)->atttypid != att->atttypid)
			elog(ERROR, "column \"%s\" of history table \"%s\" does not match table \"%s\"",
				 NameStr(att->attname),
				 RelationGetRelationName(histrel),
				 RelationGetRelationName(rel));
		target->attmap[i] = attnum;
		ncolumns++;
		if (strcmp(NameStr(att->attname), history->startcol) == 0)
			target->startattno = i + 1;
		if (strcmp(NameStr(att->attname), history->endcol) == 0)
			target->endattno = i + 1;
	}
	if (target->startattno == 0 || target->endattno == 0)
		elog(ERROR, "history table \"%s\" lacks the columns for system time",
			 RelationGetRelationName(histrel));
	for (int i = 0; i < RelationGetNumberOfAttributes(rel); i++)
	{
		if (!TupleDescAttr(RelationGetDescr(rel), i)->attisdropped)
			ncolumns--;
	}
	if (ncolumns != 0)
		elog(ERROR, "history table \"%s\" lacks a column of table \"%s\"",
			 RelationGetRelationName(histrel),
			 RelationGetRelationName(rel));

	target->rel = histrel;
	target->keyslot = table_slot_create(histrel, NULL);
	target->keys = palloc0_array(HistoryKeyIndex, list_length(history->keys));
	foreach_ptr(HistoryKey, key, history->keys)
		MakeHistoryKeyIndex(history, target, key, &target->keys[key->number]);

	MemoryContextSwitchTo(oldcontext);
}

/*
 * CloseHistory
 *		Undo what OpenHistory() has done, except for the locks.
 */
static void
CloseHistory(HistoryTargets *history)
{
	foreach_ptr(HistoryTarget, target, history->targets)
	{
		Assert(target->nslots == 0);

		if (target->rel == NULL)
			continue;
		if (target->relInfo)
		{
			ExecCloseIndices(target->relInfo);
			FreeBulkInsertState(target->bistate);
		}
		for (int i = 0; i < list_length(history->keys); i++)
			index_close(target->keys[i].index, NoLock);
		ExecDropSingleTupleTableSlot(target->keyslot);
		table_close(target->rel, NoLock);
		target->rel = NULL;
	}
	table_close(history->histrel, NoLock);
}

/*
 * GetHistoryTarget
 *		Find the table for an old version with the given end of system time.
 */
static HistoryTarget *
GetHistoryTarget(HistoryTargets *history, TimestampTz end)
{
	HistoryTarget *result = NULL;

	foreach_ptr(HistoryTarget, target, history->targets)
	{
		if (target->isdefault)
		{
			if (result == NULL)
				result = target;
		}
		else if (target->lower <= end && end < target->upper)
		{
			result = target;
			break;
		}
	}
	if (result == NULL)
		elog(ERROR, "history table \"%s\" has no default partition",
			 RelationGetRelationName(history->histrel));
	OpenHistoryTarget(history, result);

	return result;
}

/*
 * IndexHasHistoryKey
 *		Is this a unique index whose keys are looked for in the history, too?
 *
 * That's not possible if a column of the key is WITHOUT SYSTEM VERSIONING,
 * because the history doesn't tell when it has changed.
 *
 * There is a corresponding index of the history table for each of them, see
 * CreateHistoryKeyIndex().
 *
 * This doesn't tell whether the index is ready or valid.
 */
bool
IndexHasHistoryKey(Relation index)
{
	Form_pg_index form = index->rd_index;

	if (!form->indisunique ||
		(index->rd_rel->relam != BTREE_AM_OID && !form->indisexclusion) ||
		!heap_attisnull(index->rd_indextuple, Anum_pg_index_indpred, NULL))
		return false;
	for (int i = 0; i < form->indnkeyatts; i++)
	{
		if (form->indkey.values[i] <= 0 ||
			!get_attversioned(form->indrelid, form->indkey.values[i]))
			return false;
	}
	return true;
}

/*
 * MakeHistoryKey
 *		Collect what we need to know about a unique index of the table.
 */
static HistoryKey *
MakeHistoryKey(Relation rel, Relation uniqueindex)
{
	HistoryKey *key = palloc0_object(HistoryKey);
	Form_pg_index uniqueform = uniqueindex->rd_index;

	key->uniqueindex = RelationGetRelid(uniqueindex);
	key->nullsnotdistinct = uniqueform->indnullsnotdistinct;
	key->nkeys = uniqueform->indnkeyatts;
	for (int i = 0; i < key->nkeys; i++)
		key->attnums[i] = uniqueform->indkey.values[i];
	if (uniqueform->indisexclusion)
	{
		Oid			rangetype;

		key->nkeys--;
		key->rangeattno = key->attnums[key->nkeys];
		rangetype = getBaseType(TupleDescAttr(RelationGetDescr(rel),
											  key->rangeattno - 1)->atttypid);
		fmgr_info(type_is_multirange(rangetype) ?
				  F_MULTIRANGE_OVERLAPS_MULTIRANGE : F_RANGE_OVERLAPS,
				  &key->overlaps);
	}

	return key;
}

/*
 * MakeHistoryKeyIndex
 *		Find the index of a history table that corresponds to a unique index of
 *		the table, and prepare for using it.
 */
static void
MakeHistoryKeyIndex(HistoryTargets *history, HistoryTarget *target,
					HistoryKey *key, HistoryKeyIndex *keyindex)
{
	Relation	rel = history->rel;
	Relation	histrel = target->rel;
	Relation	uniqueindex = index_open(key->uniqueindex, AccessShareLock);
	bool		overlaps = uniqueindex->rd_index->indisexclusion;

	if (key->rangeattno != 0)
		keyindex->rangeattno =
			get_attnum(RelationGetRelid(histrel),
					   get_attname(RelationGetRelid(rel), key->rangeattno,
								   false));

	foreach_oid(indexoid, RelationGetIndexList(histrel))
	{
		Relation	index = index_open(indexoid, RowExclusiveLock);
		Form_pg_index form = index->rd_index;
		bool		match;

		match = index->rd_rel->relam == BTREE_AM_OID &&
			form->indisvalid &&
			(form->indnkeyatts == key->nkeys + 1 || form->indisunique) &&
			form->indnkeyatts > key->nkeys &&
			form->indkey.values[key->nkeys] == target->endattno &&
			heap_attisnull(index->rd_indextuple, Anum_pg_index_indpred, NULL);
		for (int i = 0; match && i < key->nkeys; i++)
			match = form->indkey.values[i] > 0 &&
				index->rd_indcollation[i] == uniqueindex->rd_indcollation[i] &&
				(overlaps ||
				 index->rd_opfamily[i] == uniqueindex->rd_opfamily[i]) &&
				target->attmap[form->indkey.values[i] - 1] == key->attnums[i];
		if (!match)
		{
			index_close(index, NoLock);
			continue;
		}

		for (int i = 0; i < key->nkeys; i++)
		{
			Oid			opr;

			opr = get_opfamily_member(index->rd_opfamily[i],
									  index->rd_opcintype[i],
									  index->rd_opcintype[i],
									  BTEqualStrategyNumber);
			if (!OidIsValid(opr))
				elog(ERROR, "missing operator %d(%u,%u) in opfamily %u",
					 BTEqualStrategyNumber, index->rd_opcintype[i],
					 index->rd_opcintype[i], index->rd_opfamily[i]);
			ScanKeyEntryInitialize(&keyindex->skeys[i], 0, i + 1,
								   BTEqualStrategyNumber, InvalidOid,
								   index->rd_indcollation[i],
								   get_opcode(opr), (Datum) 0);
		}
		ScanKeyInit(&keyindex->skeys[key->nkeys], key->nkeys + 1,
					BTGreaterStrategyNumber, F_TIMESTAMPTZ_GT, (Datum) 0);

		keyindex->index = index;
		index_close(uniqueindex, NoLock);
		return;
	}

	elog(ERROR, "history table \"%s\" lacks an index that corresponds to index \"%s\"",
		 RelationGetRelationName(histrel),
		 RelationGetRelationName(uniqueindex));
}

/*
 * LatestHistoryEnd
 *		Look for old rows with the same key as the given new row that were
 *		current after the given time.
 *
 * Returns the latest end of such a row, or 0 if there is none.  If the key is
 * WITHOUT OVERLAPS, only rows with overlapping ranges count.
 */
static TimestampTz
LatestHistoryEnd(HistoryTargets *history, HistoryKey *key,
				 TupleTableSlot *slot, TimestampTz start)
{
	Datum		values[INDEX_MAX_KEYS];
	int			flags[INDEX_MAX_KEYS];
	Datum		newrange = (Datum) 0;
	TimestampTz result = 0;

	for (int i = 0; i < key->nkeys; i++)
	{
		bool		isnull;

		values[i] = slot_getattr(slot, key->attnums[i], &isnull);
		if (isnull && !key->nullsnotdistinct)
			return 0;
		flags[i] = isnull ? SK_ISNULL | SK_SEARCHNULL : 0;
	}
	if (key->rangeattno != 0)
	{
		bool		isnull;

		newrange = slot_getattr(slot, key->rangeattno, &isnull);
		if (isnull)
			return 0;
	}

	foreach_ptr(HistoryTarget, target, history->targets)
	{
		HistoryKeyIndex *keyindex;
		IndexScanDesc scan;

		/* Nothing in this partition ends later than that */
		if (!target->isdefault && target->upper <= start)
			continue;

		OpenHistoryTarget(history, target);
		keyindex = &target->keys[key->number];
		for (int i = 0; i < key->nkeys; i++)
		{
			keyindex->skeys[i].sk_argument = values[i];
			keyindex->skeys[i].sk_flags = flags[i];
		}
		keyindex->skeys[key->nkeys].sk_argument = TimestampTzGetDatum(start);

		/*
		 * We need to see what others have committed recently, no matter how
		 * old our snapshot is.
		 */
		scan = index_beginscan(target->rel, keyindex->index, SnapshotSelf,
							   NULL, key->nkeys + 1, 0, SO_NONE);
		index_rescan(scan, keyindex->skeys, key->nkeys + 1, NULL, 0);
		while (index_getnext_slot(scan, ForwardScanDirection, target->keyslot))
		{
			TimestampTz rowend;
			bool		isnull;

			if (key->rangeattno != 0)
			{
				Datum		oldrange;

				oldrange = slot_getattr(target->keyslot, keyindex->rangeattno,
										&isnull);
				if (isnull ||
					!DatumGetBool(FunctionCall2(&key->overlaps, newrange,
												oldrange)))
					continue;
			}

			rowend = DatumGetTimestampTz(slot_getattr(target->keyslot,
													  target->endattno,
													  &isnull));
			Assert(!isnull);
			result = Max(result, rowend);
		}
		index_endscan(scan);
		ExecClearTuple(target->keyslot);
	}

	return result;
}

/*
 * KeyIsUnchanged
 *		Do two versions of a row have the same key?
 */
static bool
KeyIsUnchanged(HistoryKey *key, TupleTableSlot *oldslot,
			   TupleTableSlot *newslot)
{
	TupleDesc	tupdesc = oldslot->tts_tupleDescriptor;

	for (int i = 0; i < key->nkeys + (key->rangeattno != 0 ? 1 : 0); i++)
	{
		CompactAttribute *att = TupleDescCompactAttr(tupdesc, key->attnums[i] - 1);
		Datum		oldvalue;
		Datum		newvalue;
		bool		oldnull;
		bool		newnull;

		oldvalue = slot_getattr(oldslot, key->attnums[i], &oldnull);
		newvalue = slot_getattr(newslot, key->attnums[i], &newnull);
		if (oldnull || newnull ||
			!datum_image_eq(oldvalue, newvalue, att->attbyval, att->attlen))
			return false;
	}

	return true;
}

/*
 * OnlyUnversionedChanged
 *		Does an update change columns WITHOUT SYSTEM VERSIONING and no others?
 *
 * The start of system time isn't known yet, so it's ignored, and so is what we
 * record about the change.  An update that changes nothing at all is like an
 * ordinary change.
 */
static bool
OnlyUnversionedChanged(ResultRelVersioning *versioning,
					   TupleTableSlot *oldslot, TupleTableSlot *newslot)
{
	TupleDesc	tupdesc = oldslot->tts_tupleDescriptor;
	bool		changed = false;

	slot_getallattrs(oldslot);
	slot_getallattrs(newslot);

	/* Look at the columns that would settle it first */
	for (int pass = 0; pass < 2; pass++)
	{
		for (int i = 0; i < tupdesc->natts; i++)
		{
			Form_pg_attribute att = TupleDescAttr(tupdesc, i);

			if (att->attisdropped ||
				att->attgenerated == ATTRIBUTE_GENERATED_VIRTUAL ||
				ATTRIBUTE_GENERATED_IS_RECORDED(att->attgenerated) ||
				i + 1 == versioning->startattno ||
				att->attversioned != (pass == 1))
				continue;

			if (oldslot->tts_isnull[i] == newslot->tts_isnull[i] &&
				(oldslot->tts_isnull[i] ||
				 datum_image_eq(oldslot->tts_values[i], newslot->tts_values[i],
								att->attbyval, att->attlen)))
				continue;

			if (att->attversioned)
				return false;
			changed = true;
			break;
		}
		if (!changed)
			return false;
	}

	return true;
}

/*
 * ReportTimeConflict
 *		Raise a serialization failure because of a later system time.
 */
static void
ReportTimeConflict(Relation rel, TimestampTz rowtime, TimestampTz systemtime)
{
	char	   *rowtimestr = pstrdup(timestamptz_to_str(rowtime));

	ereport(ERROR,
			(errcode(ERRCODE_T_R_SERIALIZATION_FAILURE),
			 errmsg("could not serialize access due to a later change in system time"),
			 errdetail("A row of table \"%s\" was changed at system time %s, but this transaction has system time %s.",
					   RelationGetRelationName(rel), rowtimestr,
					   timestamptz_to_str(systemtime)),
			 errhint("The transaction might succeed if retried."),
			 errtable(rel)));
}

/*
 * WarnTimeAdjusted
 *		Tell that the transaction has moved on to a later system time.
 */
static void
WarnTimeAdjusted(Relation rel, TimestampTz systemtime)
{
	ereport(WARNING,
			(errcode(ERRCODE_WARNING),
			 errmsg("system time adjusted to %s because of a concurrent change to table \"%s\"",
					timestamptz_to_str(systemtime),
					RelationGetRelationName(rel)),
			 errtable(rel)));
}

/*
 * FetchOldRow
 *		Get a row that is about to be updated or deleted.
 */
static void
FetchOldRow(ResultRelVersioning *versioning, ItemPointer tupleid)
{
	Relation	rel = versioning->resultRelInfo->ri_RelationDesc;
	TransactionId xmin;
	bool		isnull;

	if (!table_tuple_fetch_row_version(rel, tupleid, SnapshotAny,
									   versioning->oldslot))
		elog(ERROR, "failed to fetch old row of system-versioned table");

	xmin = DatumGetTransactionId(slot_getsysattr(versioning->oldslot,
												 MinTransactionIdAttributeNumber,
												 &isnull));
	Assert(!isnull);
	versioning->oldstart =
		DatumGetTimestampTz(slot_getattr(versioning->oldslot,
										 versioning->startattno, &isnull));
	if (isnull)
		elog(ERROR, "found a null system time in table \"%s\"",
			 RelationGetRelationName(rel));

	/*
	 * If a row that we have written has an earlier start, it has kept that of
	 * a version that others can have seen.
	 */
	versioning->own = TransactionIdIsCurrentTransactionId(xmin) &&
		versioning->oldstart >= GetInitialSystemTime();
	versioning->unchanged = false;

	versioning->inserted = false;
	if (versioning->own && versioning->operationattno != InvalidAttrNumber)
	{
		Datum		operation = slot_getattr(versioning->oldslot,
											 versioning->operationattno,
											 &isnull);

		if (!isnull)
		{
			text	   *value = DatumGetTextPP(operation);

			versioning->inserted = VARSIZE_ANY_EXHDR(value) > 0 &&
				*VARDATA_ANY(value) == CHANGE_OPERATION_INSERT;
		}
	}

	/*
	 * If this transaction has set up system versioning, the existing rows got
	 * its system time, although they were written by other transactions.
	 */
	if (versioning->newsince != 0 && versioning->oldstart == versioning->newsince)
		versioning->own = true;
}

/*
 * ExecVersioningPrepareChange
 *		Find out if a row can be deleted at the current system time.
 *
 * With TIME CONFLICT ADJUST, returns the earliest possible system time if
 * that's later than the current one, and 0 otherwise.  This has no effect yet.
 * After doing it for all of the rows that are to be deleted together, call
 * ExecVersioningAdjustTime() with the latest of these times.
 */
TimestampTz
ExecVersioningPrepareChange(ResultRelInfo *resultRelInfo, EState *estate,
							ItemPointer tupleid)
{
	ResultRelVersioning *versioning = GetVersioning(resultRelInfo, estate);

	if (!versioning->adjust)
		return 0;

	FetchOldRow(versioning, tupleid);
	if (versioning->own || versioning->oldstart < PeekSystemTime() ||
		RenewSystemTime(versioning->oldstart))
		return 0;
	return versioning->oldstart + 1;
}

/*
 * ExecVersioningAdjustTime
 *		Move on to a later system time because of a conflict with a row.
 *
 * Does nothing if the current system time is late enough.
 */
void
ExecVersioningAdjustTime(ResultRelInfo *resultRelInfo, TimestampTz systemtime)
{
	/* Something else can have moved on even further in the meantime */
	if (systemtime <= PeekSystemTime())
		return;

	AdvanceSystemTime(systemtime);
	WarnTimeAdjusted(resultRelInfo->ri_RelationDesc, GetSystemTime());
}

/*
 * ExecVersioningGetRowStart
 *		Return the start of system time that a new row in the slot has got.
 */
TimestampTz
ExecVersioningGetRowStart(ResultRelInfo *resultRelInfo, EState *estate,
						  TupleTableSlot *slot)
{
	ResultRelVersioning *versioning = GetVersioning(resultRelInfo, estate);
	Datum		start;
	bool		isnull;

	start = slot_getattr(slot, versioning->startattno, &isnull);
	Assert(!isnull);

	return DatumGetTimestampTz(start);
}

/*
 * ExecVersioningAcceptRow
 *		Move on to the system time when a new row in the slot starts.
 *
 * With TIME CONFLICT ADJUST, that can be later than the current system time.
 * Call this when the row has passed all constraints and policies.  One that
 * is rejected must not have an effect on the system time, nor tell anything
 * about the rows it is in conflict with.
 */
void
ExecVersioningAcceptRow(ResultRelInfo *resultRelInfo, EState *estate,
						TupleTableSlot *slot)
{
	/* The publisher's system time isn't ours */
	if (!RelationIsSystemVersioned(resultRelInfo->ri_RelationDesc) ||
		ExecSystemTimeSource(resultRelInfo) == SYSTEM_TIME_REPLICATED ||
		!GetVersioning(resultRelInfo, estate)->adjust)
		return;

	ExecVersioningAdjustTime(resultRelInfo,
							 ExecVersioningGetRowStart(resultRelInfo, estate,
													   slot));
}

/*
 * ExecVersioningAdjusts
 *		Does the table have TIME CONFLICT ADJUST?
 */
bool
ExecVersioningAdjusts(ResultRelInfo *resultRelInfo, EState *estate)
{
	return RelationIsSystemVersioned(resultRelInfo->ri_RelationDesc) &&
		GetVersioning(resultRelInfo, estate)->adjust;
}

/*
 * ExecVersioningBeginChange
 *		Look at a row that is about to be updated or deleted.
 *
 * This determines the start of system time for the new version, and detects
 * time conflicts.  If it turns out that the row was changed concurrently, the
 * caller has to call this again for its latest version.
 *
 * "replace" tells that the row is deleted because others take its place that
 * start at the current system time.  Usually, a version of our own transaction
 * just disappears.  But if the system time was adjusted since then, that would
 * leave a gap.  If they start even later, the caller has to announce that with
 * ExecVersioningBeginReplace().
 *
 * With TIME CONFLICT ADJUST, the change can need a later system time than the
 * current one.  This doesn't adjust it yet.  Before the row is changed, call
 * ExecVersioningAcceptRow() for its new version, or ExecVersioningAdjustTime()
 * with the result of ExecVersioningChangeTime() if there is none.
 *
 * There is no conflict if the transaction hasn't written anything with its
 * system time yet.  It just gets a new one then.
 */
void
ExecVersioningBeginChange(ResultRelInfo *resultRelInfo, EState *estate,
						  ItemPointer tupleid, bool replace)
{
	ResultRelVersioning *versioning = GetVersioning(resultRelInfo, estate);
	TimestampTz systemtime;

	/* The last attempt, if any, has failed */
	ExecVersioningAbandonChange(resultRelInfo);

	FetchOldRow(versioning, tupleid);

	if (!versioning->own && versioning->oldstart >= PeekSystemTime())
		(void) RenewSystemTime(versioning->oldstart);

	systemtime = GetSystemTime();
	versioning->timeuse = GetSystemTimeUses();

	if (replace)
		systemtime = Max(systemtime, estate->es_versioning_start);

	if (!versioning->own && versioning->oldstart >= systemtime)
	{
		if (!versioning->adjust)
			ReportTimeConflict(resultRelInfo->ri_RelationDesc,
							   versioning->oldstart, systemtime);

		systemtime = versioning->oldstart + 1;
	}

	if (versioning->own && !(replace && versioning->oldstart < systemtime))
		versioning->newstart = versioning->oldstart;
	else
		versioning->newstart = systemtime;
}

/*
 * ExecVersioningAbandonChange
 *		Forget about the change announced with ExecVersioningBeginChange.
 *
 * Call this if the row was not changed after all.
 */
void
ExecVersioningAbandonChange(ResultRelInfo *resultRelInfo)
{
	ResultRelVersioning *versioning = resultRelInfo->ri_Versioning;

	if (versioning == NULL)
		return;

	ReleaseSystemTimeUse(versioning->timeuse);
	versioning->timeuse = 0;
}

/*
 * ExecVersioningChangeTime
 *		Return the system time when the row given to ExecVersioningBeginChange
 *		ends, which is when a row that replaces it has to start.
 *
 * If the row was a version of our own transaction, that's when it started,
 * unless ExecVersioningBeginChange was told otherwise.
 */
TimestampTz
ExecVersioningChangeTime(ResultRelInfo *resultRelInfo)
{
	return resultRelInfo->ri_Versioning->newstart;
}

/*
 * ExecVersioningChangeOperation
 *		Return what has happened to the row given to ExecVersioningBeginChange
 *		if it goes on, be it as a new version of itself or as rows that
 *		replace it.
 *
 * Nobody has seen a version that our own transaction has inserted.  So if the
 * new one takes its place from the beginning, that's still an insertion.
 *
 * This also works for tables that have no versioning.
 */
char
ExecVersioningChangeOperation(ResultRelInfo *resultRelInfo)
{
	ResultRelVersioning *versioning = resultRelInfo->ri_Versioning;

	if (versioning && versioning->inserted &&
		versioning->newstart == versioning->oldstart)
		return CHANGE_OPERATION_INSERT;
	return CHANGE_OPERATION_UPDATE;
}

/*
 * ExecVersioningCheckReplacement
 *		Check that a new row starts when the row that it replaces has ended.
 *
 * "end" comes from ExecVersioningChangeTime().  It can differ if the system
 * time was adjusted between the two, for example because of another row that
 * the new one replaces, too.
 */
void
ExecVersioningCheckReplacement(ResultRelInfo *resultRelInfo, EState *estate,
							   TupleTableSlot *slot, TimestampTz end)
{
	Relation	rel = resultRelInfo->ri_RelationDesc;
	TimestampTz start;
	char	   *startstr;

	/* The history has a gap anyway */
	if (GetVersioning(resultRelInfo, estate)->suspended)
		return;

	start = ExecVersioningGetRowStart(resultRelInfo, estate, slot);
	if (start == end)
		return;

	startstr = pstrdup(timestamptz_to_str(start));
	ereport(ERROR,
			(errcode(ERRCODE_T_R_SERIALIZATION_FAILURE),
			 errmsg("could not serialize access due to a later change in system time"),
			 errdetail("A new row of table \"%s\" would start at system time %s, but a row that it replaces has ended at %s.",
					   RelationGetRelationName(rel), startstr,
					   timestamptz_to_str(end)),
			 errhint("The transaction might succeed if retried."),
			 errtable(rel)));
}

/*
 * ExecVersioningSaveOldRow
 *		Remember the row given to ExecVersioningBeginChange for the history.
 *
 * Call this after the row was updated or deleted successfully.
 */
void
ExecVersioningSaveOldRow(ResultRelInfo *resultRelInfo, EState *estate)
{
	ResultRelVersioning *versioning = resultRelInfo->ri_Versioning;

	versioning->timeuse = 0;

	/* It goes on */
	if (versioning->unchanged)
		return;

	/* Nobody has ever seen it, unless the new version starts later */
	if (versioning->own && versioning->oldstart >= versioning->newstart)
		return;

	/* The history has a gap */
	if (versioning->suspended)
		return;

	Assert(versioning->oldstart < versioning->newstart);

	AddHistoryRow(versioning, estate, versioning->oldslot,
				  versioning->newstart, false);
}

/*
 * ExecVersioningSaveDeletion
 *		With ON DELETE ADD EXTRA ROW, add a row to the history that tells who
 *		has deleted the row given to ExecVersioningBeginChange.
 *
 * Call this after ExecVersioningSaveOldRow() if nothing takes the place of the
 * row.  The new row starts and ends at the time of the deletion.
 */
void
ExecVersioningSaveDeletion(ResultRelInfo *resultRelInfo, EState *estate)
{
	ResultRelVersioning *versioning = resultRelInfo->ri_Versioning;

	/* Nobody has ever seen a row that our own transaction has inserted */
	if (!versioning->extrarow || versioning->suspended || versioning->inserted)
		return;

	AddHistoryRow(versioning, estate, versioning->oldslot,
				  versioning->newstart, true);
}

/*
 * AddHistoryRow
 *		Put a row on the list of those that are to be written to the history.
 *
 * "rowslot" has the row as it was in the table, and "end" is the end of its
 * system time.  If "deletion" is true, add the extra row for a deletion at that
 * time instead.
 */
static void
AddHistoryRow(ResultRelVersioning *versioning, EState *estate,
			  TupleTableSlot *rowslot, TimestampTz end, bool deletion)
{
	HistoryTarget *target = GetHistoryTarget(versioning->history, end);
	TupleDesc	rowdesc = RelationGetDescr(versioning->resultRelInfo->ri_RelationDesc);
	TupleDesc	tupdesc = RelationGetDescr(target->rel);
	TupleTableSlot *slot;
	MemoryContext oldcontext;

	oldcontext = MemoryContextSwitchTo(estate->es_query_cxt);
	if (target->slots == NULL)
		target->slots = palloc0_array(TupleTableSlot *, MAX_HISTORY_TUPLES);
	slot = target->slots[target->nslots];
	if (slot == NULL)
	{
		slot = table_slot_create(target->rel, &estate->es_tupleTable);
		target->slots[target->nslots] = slot;
	}
	MemoryContextSwitchTo(oldcontext);

	slot_getallattrs(rowslot);
	ExecClearTuple(slot);
	for (int i = 0; i < tupdesc->natts; i++)
	{
		AttrNumber	attnum = target->attmap[i];

		if (attnum == 0 ||
			TupleDescAttr(tupdesc, i)->attgenerated == ATTRIBUTE_GENERATED_VIRTUAL)
		{
			slot->tts_values[i] = (Datum) 0;
			slot->tts_isnull[i] = true;
		}
		else if (deletion &&
				 ATTRIBUTE_GENERATED_IS_RECORDED(TupleDescAttr(rowdesc, attnum - 1)->attgenerated))
		{
			oldcontext = MemoryContextSwitchTo(GetPerTupleMemoryContext(estate));
			slot->tts_values[i] =
				MakeRecordedValue(TupleDescAttr(rowdesc, attnum - 1),
								  CHANGE_OPERATION_DELETE);
			slot->tts_isnull[i] = false;
			MemoryContextSwitchTo(oldcontext);
		}
		else
		{
			slot->tts_values[i] = rowslot->tts_values[attnum - 1];
			slot->tts_isnull[i] = rowslot->tts_isnull[attnum - 1];
		}
	}
	slot->tts_values[target->endattno - 1] = TimestampTzGetDatum(end);
	slot->tts_isnull[target->endattno - 1] = false;
	if (deletion)
	{
		slot->tts_values[target->startattno - 1] = TimestampTzGetDatum(end);
		slot->tts_isnull[target->startattno - 1] = false;
	}
	ExecStoreVirtualTuple(slot);
	ExecMaterializeSlot(slot);
	target->nslots++;
	if (!versioning->pending)
	{
		versioning->pending = true;
		versioning->nestlevel = GetCurrentTransactionNestLevel();
		versioning->owner = CurrentResourceOwner;
		dlist_push_tail(&pending_versionings, &versioning->pendingnode);
	}

	for (int i = 0; i < tupdesc->natts; i++)
	{
		CompactAttribute *att = TupleDescCompactAttr(tupdesc, i);

		if (!slot->tts_isnull[i])
			target->nbytes += att->attlen > 0 ? att->attlen :
				datumGetSize(slot->tts_values[i], att->attbyval, att->attlen);
	}

	if (target->nslots >= MAX_HISTORY_TUPLES ||
		target->nbytes >= MAX_HISTORY_BYTES)
		FlushHistory(versioning, estate);
}

/*
 * ExecVersioningBeginReplace
 *		Prepare for inserting rows that replace the one that was just changed.
 *
 * These are leftovers of FOR PORTION OF, or the row itself if it moves to
 * another partition.  If the row was a version of our own transaction, it
 * keeps its start of system time, and so do the new rows.  That makes a
 * difference only if the system time of the transaction was adjusted in the
 * meantime.  "start" comes from ExecVersioningChangeTime().  It doesn't matter
 * for tables without versioning.
 *
 * "operation" is what to record about the new rows.  It comes from
 * ExecVersioningChangeOperation(), or is '\0' for a row that is really new.
 *
 * These rows can't start any later, so a conflict between their key and the
 * history is an error even with TIME CONFLICT ADJUST.
 */
void
ExecVersioningBeginReplace(EState *estate, TimestampTz start, char operation)
{
	estate->es_versioning_start = start;
	estate->es_change_operation = operation;
}

void
ExecVersioningEndReplace(EState *estate)
{
	estate->es_versioning_start = 0;
	estate->es_change_operation = '\0';
}

/*
 * ExecVersioningRowStart
 *		Return the start of system time for a new row or row version.
 *
 * The slot has the new row, complete except for this one column.  This also
 * works for tables that have the columns for system time but no versioning.
 *
 * With TIME CONFLICT ADJUST, the result can be later than the current system
 * time, see ExecVersioningAcceptRow().
 */
TimestampTz
ExecVersioningRowStart(ResultRelInfo *resultRelInfo, EState *estate,
					   TupleTableSlot *slot, CmdType cmdtype)
{
	Relation	rel = resultRelInfo->ri_RelationDesc;
	ResultRelVersioning *versioning;
	TimestampTz start;

	if (!RelationIsSystemVersioned(rel))
		return GetSystemTime();

	versioning = GetVersioning(resultRelInfo, estate);

	/*
	 * If the row was changed after our initial system time, treat this as an
	 * ordinary change, so that we don't mistake it for our own version later.
	 */
	if (cmdtype == CMD_UPDATE && versioning->has_unversioned &&
		!versioning->own &&
		versioning->oldstart < GetInitialSystemTime() &&
		OnlyUnversionedChanged(versioning, versioning->oldslot, slot))
	{
		versioning->unchanged = true;
		versioning->newstart = versioning->oldstart;
		return versioning->newstart;
	}

	/*
	 * Conflicts between the key and the history can be avoided as long as
	 * nobody has made use of our system time, by taking a new one.
	 */
	if (estate->es_versioning_start == 0 &&
		!(cmdtype == CMD_UPDATE && versioning->own))
	{
		if (cmdtype == CMD_UPDATE)
			ReleaseSystemTimeUse(versioning->timeuse);
		if (SystemTimeIsStale())
		{
			TimestampTz last = 0;

			foreach_ptr(HistoryKey, key, versioning->history->keys)
			{
				TimestampTz latest;

				if (cmdtype == CMD_UPDATE &&
					KeyIsUnchanged(key, versioning->oldslot, slot))
					continue;
				latest = LatestHistoryEnd(versioning->history, key, slot,
										  PeekSystemTime());
				last = Max(last, latest);
			}
			if (last != 0)
				(void) RenewSystemTime(last);
		}
		if (cmdtype == CMD_UPDATE && versioning->timeuse != 0)
		{
			TimestampTz systemtime = GetSystemTime();

			versioning->timeuse = GetSystemTimeUses();
			versioning->newstart = Max(versioning->newstart, systemtime);
		}
	}

	if (cmdtype == CMD_UPDATE)
		start = versioning->newstart;
	else if (estate->es_versioning_start != 0)
		start = estate->es_versioning_start;
	else
		start = GetSystemTime();

	/*
	 * With TIME CONFLICT ADJUST, avoid conflicts between the key and the
	 * history, as far as they can be seen already.
	 */
	foreach_ptr(HistoryKey, key, versioning->history->keys)
	{
		TimestampTz latest;

		if (!versioning->adjust)
			break;
		/* ExecVersioningCheckKey() will complain if that's necessary */
		if (cmdtype != CMD_UPDATE && estate->es_versioning_start != 0)
			break;
		if (cmdtype == CMD_UPDATE &&
			KeyIsUnchanged(key, versioning->oldslot, slot))
			continue;

		latest = LatestHistoryEnd(versioning->history, key, slot, start);
		if (latest != 0)
		{
			start = Max(latest, PeekSystemTime());
			if (cmdtype == CMD_UPDATE)
				versioning->newstart = start;
		}
	}

	return start;
}

/*
 * ExecVersioningRecordChange
 *		Fill in the columns that record who changes a row and how.
 *
 * Call this after ExecVersioningRowStart(), with the same arguments.  If only
 * columns WITHOUT SYSTEM VERSIONING have changed, it's still the same version,
 * so it keeps the old values.
 */
void
ExecVersioningRecordChange(ResultRelInfo *resultRelInfo, EState *estate,
						   TupleTableSlot *slot, CmdType cmdtype)
{
	ResultRelVersioning *versioning = resultRelInfo->ri_Versioning;
	TupleDesc	tupdesc = RelationGetDescr(resultRelInfo->ri_RelationDesc);
	char		operation;

	if (cmdtype == CMD_UPDATE)
		operation = ExecVersioningChangeOperation(resultRelInfo);
	else if (estate->es_change_operation != '\0')
		operation = estate->es_change_operation;
	else
		operation = CHANGE_OPERATION_INSERT;

	for (int i = 0; i < tupdesc->natts; i++)
	{
		Form_pg_attribute att = TupleDescAttr(tupdesc, i);

		if (att->attisdropped ||
			!ATTRIBUTE_GENERATED_IS_RECORDED(att->attgenerated))
			continue;

		if (cmdtype == CMD_UPDATE && versioning && versioning->unchanged)
			slot->tts_values[i] = slot_getattr(versioning->oldslot, i + 1,
											   &slot->tts_isnull[i]);
		else
		{
			slot->tts_values[i] = MakeRecordedValue(att, operation);
			slot->tts_isnull[i] = false;
		}
	}
}

/*
 * MakeRecordedValue
 *		Make the current value for a column that records who changes a row or
 *		how, see CheckRecordedColumnType().
 *
 * It's an error if the value is too long for the column.
 */
static Datum
MakeRecordedValue(Form_pg_attribute att, char operation)
{
	char		opstr[2] = {operation, '\0'};
	const char *value;

	if (att->attgenerated == ATTRIBUTE_GENERATED_OPERATION)
		value = opstr;
	else if (att->attgenerated == ATTRIBUTE_GENERATED_CLIENT_USERID &&
			 client_userid[0] != '\0')
		value = client_userid;
	else
		value = GetUserNameFromId(GetSessionUserId(), false);

	switch (att->atttypid)
	{
		case TEXTOID:
			return CStringGetTextDatum(value);
		case VARCHAROID:
			return DirectFunctionCall3(varcharin, CStringGetDatum(value),
									   ObjectIdGetDatum(InvalidOid),
									   Int32GetDatum(att->atttypmod));
		case BPCHAROID:
			return DirectFunctionCall3(bpcharin, CStringGetDatum(value),
									   ObjectIdGetDatum(InvalidOid),
									   Int32GetDatum(att->atttypmod));
	}
	elog(ERROR, "unexpected type %u of column \"%s\"",
		 att->atttypid, NameStr(att->attname));
	return (Datum) 0;			/* keep compiler quiet */
}

/*
 * ExecSystemTimeSource
 *		Tell where the system time of new rows comes from.
 */
SystemTimeSource
ExecSystemTimeSource(ResultRelInfo *resultRelInfo)
{
	if (resultRelInfo->ri_RootResultRelInfo)
		resultRelInfo = resultRelInfo->ri_RootResultRelInfo;
	return resultRelInfo->ri_systemTimeSource;
}

/*
 * ExecSystemEndColumn
 *		Return the number of the column for the end of system time.
 */
AttrNumber
ExecSystemEndColumn(ResultRelInfo *resultRelInfo)
{
	if (resultRelInfo->ri_systemEndAttno == InvalidAttrNumber)
	{
		Oid			relid = RelationGetRelid(resultRelInfo->ri_RelationDesc);
		FormData_pg_period period;

		if (!GetSystemPeriod(relid, &period))
			elog(ERROR, "cache lookup failed for system-time period of relation %u",
				 relid);
		resultRelInfo->ri_systemEndAttno = period.perend;
	}

	return resultRelInfo->ri_systemEndAttno;
}

/*
 * ExecVersioningGivenRowStart
 *		Like ExecVersioningRowStart, for a row that comes with its start of
 *		system time.
 */
TimestampTz
ExecVersioningGivenRowStart(ResultRelInfo *resultRelInfo, EState *estate,
							const NullableDatum *given)
{
	Relation	rel = resultRelInfo->ri_RelationDesc;
	TimestampTz start;

	if (given->isnull)
		ereport(ERROR,
				(errcode(ERRCODE_NOT_NULL_VIOLATION),
				 errmsg("null value for the start of system time in table \"%s\"",
						RelationGetRelationName(rel)),
				 errtable(rel)));
	start = DatumGetTimestampTz(given->value);

	if (ExecSystemTimeSource(resultRelInfo) == SYSTEM_TIME_IMPORTED &&
		RelationIsSystemVersioned(rel))
	{
		/* Lock the history before looking at any other version */
		(void) GetVersioning(resultRelInfo, estate);

		if (start > GetSystemTime())
			ereport(ERROR,
					(errcode(ERRCODE_DATA_EXCEPTION),
					 errmsg("system time %s is in the future",
							timestamptz_to_str(start))));
	}

	/*
	 * The clock of the publisher can be ahead of ours.  Nobody must see
	 * system time from the future, so give our clock time to catch up.
	 */
	if (ExecSystemTimeSource(resultRelInfo) == SYSTEM_TIME_REPLICATED &&
		RelationIsSystemVersioned(rel))
		WaitForSystemTime(rel, start);

	return start;
}

/*
 * The apply worker waits for at most this difference between the clocks of
 * the publisher and the subscriber.
 */
#define MAX_CLOCK_DIFFERENCE_MS	10000

/*
 * WaitForSystemTime
 *		Wait until the given system time isn't in the future anymore.
 */
static void
WaitForSystemTime(Relation rel, TimestampTz start)
{
	for (;;)
	{
		long		delay = TimestampDifferenceMilliseconds(GetCurrentTimestamp(),
															start);

		/*
		 * The difference is rounded up, so there's no error if it is 0.
		 */
		if (delay <= 0)
			return;

		if (delay > MAX_CLOCK_DIFFERENCE_MS)
			ereport(ERROR,
					(errcode(ERRCODE_DATA_EXCEPTION),
					 errmsg("system time %s is in the future",
							timestamptz_to_str(start)),
					 errdetail("The publisher has sent it for a row of table \"%s\".",
							   RelationGetRelationName(rel)),
					 errhint("Synchronize the clocks of the publisher and the subscriber.")));

		(void) WaitLatch(MyLatch,
						 WL_LATCH_SET | WL_TIMEOUT | WL_EXIT_ON_PM_DEATH,
						 delay, WAIT_EVENT_LOGICAL_APPLY_SYSTEM_TIME);
		ResetLatch(MyLatch);
		CHECK_FOR_INTERRUPTS();
	}
}

/*
 * ExecVersioningCheckGivenOperation
 *		Check the operation of a row that comes with its system time.
 *
 * Only the extra row for a deletion has CHANGE_OPERATION_DELETE.
 */
void
ExecVersioningCheckGivenOperation(ResultRelInfo *resultRelInfo,
								  TupleTableSlot *slot, bool extrarow)
{
	Relation	rel = resultRelInfo->ri_RelationDesc;
	TupleDesc	tupdesc = RelationGetDescr(rel);

	for (int i = 0; i < tupdesc->natts; i++)
	{
		Form_pg_attribute att = TupleDescAttr(tupdesc, i);
		Datum		value;
		bool		isnull;
		bool		isdeletion = false;
		bool		valid = true;

		if (att->attisdropped ||
			att->attgenerated != ATTRIBUTE_GENERATED_OPERATION)
			continue;

		value = slot_getattr(slot, i + 1, &isnull);
		if (!isnull)
		{
			text	   *str = DatumGetTextPP(value);
			int			len = VARSIZE_ANY_EXHDR(str);

			if (att->atttypid == BPCHAROID)
				len = bpchartruelen(VARDATA_ANY(str), len);
			isdeletion = (len == 1 && *VARDATA_ANY(str) == CHANGE_OPERATION_DELETE);
			valid = isdeletion ||
				(len == 1 && (*VARDATA_ANY(str) == CHANGE_OPERATION_INSERT ||
							  *VARDATA_ANY(str) == CHANGE_OPERATION_UPDATE));
		}
		if (!valid)
			ereport(ERROR,
					(errcode(ERRCODE_DATA_EXCEPTION),
					 errmsg("invalid operation in column \"%s\"",
							NameStr(att->attname)),
					 errdetail("The operation must be \"%c\", \"%c\" or \"%c\".",
							   CHANGE_OPERATION_INSERT, CHANGE_OPERATION_UPDATE,
							   CHANGE_OPERATION_DELETE),
					 errtable(rel)));
		if (isdeletion == extrarow)
			continue;
		ereport(ERROR,
				(errcode(ERRCODE_DATA_EXCEPTION),
				 extrarow ?
				 errmsg("row that starts and ends at the same system time must have operation \"%c\" in column \"%s\"",
						CHANGE_OPERATION_DELETE, NameStr(att->attname)) :
				 errmsg("operation \"%c\" in column \"%s\" is only possible for a row that starts and ends at the same system time",
						CHANGE_OPERATION_DELETE, NameStr(att->attname)),
				 errtable(rel)));
	}
}

/*
 * ExecVersioningImportOldVersion
 *		If the row is an old version, write it to the history.
 *
 * "slot" has a row for the table, but the column for the end of system time is
 * filled in.  Returns false if that is infinity or null, so that the row is a
 * current one.
 */
bool
ExecVersioningImportOldVersion(ResultRelInfo *resultRelInfo, EState *estate,
							   TupleTableSlot *slot)
{
	Relation	rel = resultRelInfo->ri_RelationDesc;
	ResultRelVersioning *versioning;
	TimestampTz start;
	TimestampTz end;
	bool		isnull;

	end = DatumGetTimestampTz(slot_getattr(slot,
										   ExecSystemEndColumn(resultRelInfo),
										   &isnull));
	if (isnull || TIMESTAMP_IS_NOEND(end))
		return false;

	if (!RelationIsSystemVersioned(rel))
		ereport(ERROR,
				(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
				 errmsg("cannot insert old versions of rows into table \"%s\"",
						RelationGetRelationName(rel)),
				 errdetail("The table does not have system versioning.")));

	/* This checks and keeps the start of system time */
	slot->tts_tableOid = RelationGetRelid(rel);
	ExecComputeStoredGenerated(resultRelInfo, estate, slot, CMD_INSERT);
	if (resultRelInfo->ri_WithCheckOptions != NIL)
		ExecWithCheckOptions(WCO_RLS_INSERT_CHECK, resultRelInfo, slot, estate);
	if (rel->rd_rel->relispartition)
		ExecPartitionCheck(resultRelInfo, slot, estate, true);

	versioning = GetVersioning(resultRelInfo, estate);
	start = DatumGetTimestampTz(slot_getattr(slot, versioning->startattno,
											 &isnull));
	Assert(!isnull);
	if (start > end || (start == end && !versioning->extrarow))
		ereport(ERROR,
				(errcode(ERRCODE_DATA_EXCEPTION),
				 errmsg("start of system time must be less than its end"),
				 errdetail("The row has a system time from %s to %s.",
						   pstrdup(timestamptz_to_str(start)),
						   pstrdup(timestamptz_to_str(end)))));
	if (end > GetSystemTime())
		ereport(ERROR,
				(errcode(ERRCODE_DATA_EXCEPTION),
				 errmsg("system time %s is in the future",
						timestamptz_to_str(end))));
	ExecVersioningCheckGivenOperation(resultRelInfo, slot, start == end);

	/*
	 * Old versions don't have to meet the constraints of today, but the rows
	 * of a table with a period have always had to meet this one.
	 */
	if (resultRelInfo->ri_hasPeriod)
	{
		FormData_pg_period period;
		bool		valid = true;

		if (!GetApplicationPeriod(RelationGetRelid(rel), &period))
			elog(ERROR, "cache lookup failed for period of relation %u",
				 RelationGetRelid(rel));
		if (slot_attisnull(slot, period.perstart) ||
			slot_attisnull(slot, period.perend))
			valid = false;
		else
		{
			Datum		range = slot_getattr(slot, period.perrange, &isnull);

			valid = !isnull && !RangeIsEmpty(DatumGetRangeTypeP(range));
		}
		if (!valid)
			ereport(ERROR,
					(errcode(ERRCODE_CHECK_VIOLATION),
					 errmsg("old version of a row for table \"%s\" has an empty or incomplete period \"%s\"",
							RelationGetRelationName(rel),
							NameStr(period.pername)),
					 errtable(rel)));
	}

	AddHistoryRow(versioning, estate, slot, end, false);

	return true;
}

/*
 * CheckImportedRow
 *		Check that an old version that was just written to the history doesn't
 *		overlap another version with the same key.
 */
static void
CheckImportedRow(ResultRelVersioning *versioning, HistoryTarget *target,
				 TupleTableSlot *histslot)
{
	TimestampTz start;
	TimestampTz end;
	bool		isnull;

	start = DatumGetTimestampTz(slot_getattr(histslot, target->startattno,
											 &isnull));
	end = DatumGetTimestampTz(slot_getattr(histslot, target->endattno,
										   &isnull));

	/*
	 * The extra row for a deletion isn't a version, but there can't be one
	 * whose system time continues after that.
	 */
	foreach_ptr(HistoryKey, key, versioning->history->keys)
	{
		TimestampTz otherstart;
		TimestampTz otherend;

		if (FindOverlappingRow(versioning, key, target, histslot,
							   start, end, &otherstart, &otherend))
			ReportImportConflict(versioning->resultRelInfo->ri_RelationDesc,
								 start, end, otherstart, otherend);
	}
}

/*
 * FindOverlappingRow
 *		Look for another version with the same key as the given old version,
 *		both in the history and among the current rows.
 *
 * "histslot" has that version, which is a row of "histtarget".
 */
static bool
FindOverlappingRow(ResultRelVersioning *versioning, HistoryKey *key,
				   HistoryTarget *histtarget, TupleTableSlot *histslot,
				   TimestampTz start, TimestampTz end,
				   TimestampTz *otherstart, TimestampTz *otherend)
{
	HistoryTargets *history = versioning->history;
	int			keyno = key->number;
	HistoryKeyIndex *histindex = &histtarget->keys[keyno];
	Relation	rel = versioning->resultRelInfo->ri_RelationDesc;
	Datum		values[INDEX_MAX_KEYS];
	int			flags[INDEX_MAX_KEYS];
	Datum		range = (Datum) 0;
	Relation	index;
	ScanKeyData skeys[INDEX_MAX_KEYS];
	Oid		   *exclops = NULL;
	Oid		   *exclprocs = NULL;
	uint16	   *exclstrats = NULL;
	int			nskeys;
	bool		checkrange;
	IndexScanDesc scan;
	bool		found = false;
	bool		isnull;

	/* First the history.  This is similar to LatestHistoryEnd(). */
	for (int i = 0; i < key->nkeys; i++)
	{
		values[i] = slot_getattr(histslot,
								 histindex->index->rd_index->indkey.values[i],
								 &isnull);
		if (isnull && !key->nullsnotdistinct)
			return false;
		flags[i] = isnull ? SK_ISNULL | SK_SEARCHNULL : 0;
	}
	if (key->rangeattno != 0)
	{
		range = slot_getattr(histslot, histindex->rangeattno, &isnull);
		if (isnull)
			return false;
	}

	foreach_ptr(HistoryTarget, target, history->targets)
	{
		HistoryKeyIndex *keyindex;
		TupleTableSlot *slot;

		if (!target->isdefault && target->upper <= start)
			continue;

		OpenHistoryTarget(history, target);
		keyindex = &target->keys[keyno];
		slot = target->keyslot;
		for (int i = 0; i < key->nkeys; i++)
		{
			keyindex->skeys[i].sk_argument = values[i];
			keyindex->skeys[i].sk_flags = flags[i];
		}
		keyindex->skeys[key->nkeys].sk_argument = TimestampTzGetDatum(start);

		scan = index_beginscan(target->rel, keyindex->index, SnapshotSelf,
							   NULL, key->nkeys + 1, 0, SO_NONE);
		index_rescan(scan, keyindex->skeys, key->nkeys + 1, NULL, 0);
		while (!found && index_getnext_slot(scan, ForwardScanDirection, slot))
		{
			if (target == histtarget &&
				ItemPointerEquals(&slot->tts_tid, &histslot->tts_tid))
				continue;
			*otherstart = DatumGetTimestampTz(slot_getattr(slot,
														   target->startattno,
														   &isnull));
			*otherend = DatumGetTimestampTz(slot_getattr(slot,
														 target->endattno,
														 &isnull));
			if (*otherstart >= end)
				continue;
			if (key->rangeattno != 0)
			{
				Datum		other = slot_getattr(slot, keyindex->rangeattno,
												 &isnull);

				if (isnull ||
					!DatumGetBool(FunctionCall2(&key->overlaps, range, other)))
					continue;
			}
			found = true;
		}
		index_endscan(scan);
		ExecClearTuple(slot);
		if (found)
			return true;
	}

	/* Now the current rows, using the unique index */
	index = index_open(key->uniqueindex, AccessShareLock);
	if (index->rd_index->indisexclusion)
		RelationGetExclusionInfo(index, &exclops, &exclprocs, &exclstrats);

	/*
	 * We can't search a B-tree for overlapping ranges, so look at all rows
	 * with the same scalar key.
	 */
	checkrange = (exclops && index->rd_rel->relam == BTREE_AM_OID);
	nskeys = checkrange ? key->nkeys : index->rd_index->indnkeyatts;
	for (int i = 0; i < nskeys; i++)
	{
		StrategyNumber strategy = BTEqualStrategyNumber;
		RegProcedure proc;

		if (exclops)
		{
			strategy = exclstrats[i];
			proc = exclprocs[i];
		}
		else
			proc = get_opcode(get_opfamily_member(index->rd_opfamily[i],
												  index->rd_opcintype[i],
												  index->rd_opcintype[i],
												  BTEqualStrategyNumber));

		ScanKeyEntryInitialize(&skeys[i],
							   i < key->nkeys ? flags[i] : 0,
							   i + 1, strategy, InvalidOid,
							   index->rd_indcollation[i], proc,
							   i < key->nkeys ? values[i] : range);
	}

	scan = index_beginscan(rel, index, SnapshotSelf, NULL, nskeys, 0, SO_NONE);
	index_rescan(scan, skeys, nskeys, NULL, 0);
	while (!found &&
		   index_getnext_slot(scan, ForwardScanDirection, versioning->oldslot))
	{
		TupleTableSlot *slot = versioning->oldslot;
		bool		match = true;

		*otherstart = DatumGetTimestampTz(slot_getattr(slot,
													   versioning->startattno,
													   &isnull));
		*otherend = DT_NOEND;
		if (*otherstart >= end)
			continue;
		if (checkrange)
		{
			Datum		other = slot_getattr(slot, key->rangeattno, &isnull);

			match = !isnull &&
				DatumGetBool(FunctionCall2(&key->overlaps, range, other));
		}
		for (int i = 0; scan->xs_recheck && match && i < nskeys; i++)
		{
			Datum		other = slot_getattr(slot, key->attnums[i], &isnull);

			match = !isnull && !(skeys[i].sk_flags & SK_ISNULL) &&
				DatumGetBool(FunctionCall2Coll(&skeys[i].sk_func,
											   skeys[i].sk_collation,
											   other, skeys[i].sk_argument));
		}
		found = match;
	}
	index_endscan(scan);
	ExecClearTuple(versioning->oldslot);
	index_close(index, NoLock);

	return found;
}

/*
 * ReportImportConflict
 *		Complain about a given system time that overlaps that of another
 *		version with the same key.
 *
 * "otherstart" is 0 if it isn't known.
 */
static void
ReportImportConflict(Relation rel, TimestampTz start, TimestampTz end,
					 TimestampTz otherstart, TimestampTz otherend)
{
	char	   *startstr = pstrdup(timestamptz_to_str(start));
	char	   *endstr = pstrdup(timestamptz_to_str(end));
	char	   *otherendstr = pstrdup(timestamptz_to_str(otherend));

	ereport(ERROR,
			(errcode(ERRCODE_EXCLUSION_VIOLATION),
			 errmsg("system time of a row for table \"%s\" overlaps that of another version with the same key",
					RelationGetRelationName(rel)),
			 otherstart == 0 ?
			 errdetail("The row has a system time from %s to %s, and the other version ends at %s.",
					   startstr, endstr, otherendstr) :
			 errdetail("The row has a system time from %s to %s, and the other version one from %s to %s.",
					   startstr, endstr, timestamptz_to_str(otherstart),
					   otherendstr),
			 errtable(rel)));
}

/*
 * ExecVersioningCheckKey
 *		Check that a new row doesn't conflict with the history of its key.
 *
 * This must be called after the row was inserted into the given unique index
 * without a conflict.  "update" tells whether it is a new version of the row
 * given to ExecVersioningBeginChange.
 */
void
ExecVersioningCheckKey(ResultRelInfo *resultRelInfo, EState *estate,
					   Relation index, TupleTableSlot *slot, bool update)
{
	ResultRelVersioning *versioning = GetVersioning(resultRelInfo, estate);
	HistoryKey *key = NULL;
	TimestampTz start;
	TimestampTz latest;
	bool		isnull;

	foreach_ptr(HistoryKey, k, versioning->history->keys)
	{
		if (k->uniqueindex == RelationGetRelid(index))
			key = k;
	}

	/* Not all unique indexes are checked */
	if (key == NULL)
		return;

	/* Old versions from the same command count, too */
	if (versioning->import)
		FlushHistory(versioning, estate);

	/* If the old version was fine, the new one is, too */
	if (update && KeyIsUnchanged(key, versioning->oldslot, slot))
		return;

	start = DatumGetTimestampTz(slot_getattr(slot, versioning->startattno,
											 &isnull));
	Assert(!isnull);
	latest = LatestHistoryEnd(versioning->history, key, slot, start);
	if (latest != 0 && versioning->import)
		ReportImportConflict(resultRelInfo->ri_RelationDesc, start, DT_NOEND,
							 0, latest);
	if (latest != 0)
		ReportTimeConflict(resultRelInfo->ri_RelationDesc, latest, start);
}

/*
 * ExecVersioningRecheckKey
 *		Like ExecVersioningCheckKey, but without executor state.
 *
 * This is for keys that are checked at the end of the statement or
 * transaction.
 */
void
ExecVersioningRecheckKey(Relation rel, Relation index, TupleTableSlot *slot)
{
	FormData_pg_system_versioning form;
	FormData_pg_period period;
	HistoryTargets *history;
	TimestampTz start;
	bool		isnull;

	if (!IndexHasHistoryKey(index))
		return;

	if (!GetSystemVersioning(RelationGetRelid(rel), &form))
		elog(ERROR, "cache lookup failed for system versioning of relation %u",
			 RelationGetRelid(rel));
	if (!GetSystemPeriod(RelationGetRelid(rel), &period))
		elog(ERROR, "cache lookup failed for system-time period of relation %u",
			 RelationGetRelid(rel));

	history = OpenHistory(rel, form.svhistrelid, RelationGetRelid(index),
						  RowExclusiveLock);

	start = DatumGetTimestampTz(slot_getattr(slot, period.perstart, &isnull));
	Assert(!isnull);
	foreach_ptr(HistoryKey, key, history->keys)
	{
		TimestampTz latest;

		latest = LatestHistoryEnd(history, key, slot, start);
		if (latest != 0)
			ReportTimeConflict(rel, latest, start);
	}

	CloseHistory(history);
}

/*
 * GetHistoryChangeCounts
 *		Get the counters of the current command, which has the given table or
 *		history table as a target.
 */
static HistoryChangeCounts *
GetHistoryChangeCounts(EState *estate, Relation rel)
{
	HistoryChangeCounts *counts = estate->es_history_counts;
	MemoryContext oldcontext;

	oldcontext = MemoryContextSwitchTo(estate->es_query_cxt);

	if (counts == NULL)
	{
		Oid			relid = RelationGetRelid(rel);

		if (rel->rd_rel->relversioning != RELVERSIONING_HISTORY)
			relid = GetHistoryTable(relid);
		relid = GetSystemVersionedTable(relid);

		counts = palloc0_object(HistoryChangeCounts);
		TIMESTAMP_NOEND(counts->start);
		TIMESTAMP_NOBEGIN(counts->end);
		counts->protected = GetProtectedHistoryTime(relid);
		estate->es_history_counts = counts;
	}
	counts->relids = list_append_unique_oid(counts->relids,
											RelationGetRelid(rel));

	MemoryContextSwitchTo(oldcontext);
	return counts;
}

/*
 * GetHistoryRowTimes
 *		Prepare for reading the system time of rows of a system-versioned table
 *		or a history table.  The slot is added to the list, see
 *		table_slot_create().
 */
static HistoryRowTimes *
GetHistoryRowTimes(Relation rel, List **slots)
{
	bool		history = rel->rd_rel->relversioning == RELVERSIONING_HISTORY;
	Oid			relid = RelationGetRelid(rel);
	FormData_pg_period period;
	HistoryRowTimes *times;

	if (history)
		relid = GetSystemVersionedTable(relid);
	if (!GetSystemPeriod(relid, &period))
		elog(ERROR, "table \"%s\" has no system-time period",
			 RelationGetRelationName(rel));

	times = palloc0_object(HistoryRowTimes);
	times->slot = table_slot_create(rel, slots);
	times->startattno = period.perstart;
	if (history)
	{
		times->startattno = get_attnum(RelationGetRelid(rel),
									   get_attname(relid, period.perstart, false));
		times->endattno = get_attnum(RelationGetRelid(rel),
									 get_attname(relid, period.perend, false));
	}

	return times;
}

/*
 * CountHistoryChange
 *		Count the row in times->slot, and complain if it must be kept.
 */
static void
CountHistoryChange(HistoryChangeCounts *counts, HistoryRowTimes *times,
				   Relation rel)
{
	TimestampTz start;
	bool		isnull;

	start = DatumGetTimestampTz(slot_getattr(times->slot, times->startattno,
											 &isnull));
	Assert(!isnull);
	counts->start = Min(counts->start, start);
	if (times->endattno != 0)
	{
		TimestampTz end;

		end = DatumGetTimestampTz(slot_getattr(times->slot, times->endattno,
											   &isnull));
		Assert(!isnull);
		if (end >= counts->protected)
			ReportProtectedHistory(rel, end, counts->protected);
		counts->end = Max(counts->end, end);
		counts->nhistory++;
	}
	else
	{
		/* The retention period begins when the row isn't current anymore */
		if (!TIMESTAMP_IS_NOEND(counts->protected))
			ReportProtectedHistory(rel, DT_NOEND, counts->protected);
		counts->ncurrent++;
	}
}

/*
 * ExecVersioningCountChange
 *		Count a row that DELETE HISTORY, REDACT HISTORY or ERASE has just
 *		changed.  tupleid is its old version.
 *
 * This is also what enforces the minimum retention period.  It fails after the
 * fact, but so does the whole command.
 */
void
ExecVersioningCountChange(ResultRelInfo *resultRelInfo, EState *estate,
						  ItemPointer tupleid)
{
	Relation	rel = resultRelInfo->ri_RelationDesc;
	HistoryRowTimes *times = resultRelInfo->ri_HistoryRowTimes;

	if (times == NULL)
	{
		MemoryContext oldcontext = MemoryContextSwitchTo(estate->es_query_cxt);

		(void) GetHistoryChangeCounts(estate, rel);
		times = GetHistoryRowTimes(rel, &estate->es_tupleTable);
		resultRelInfo->ri_HistoryRowTimes = times;
		MemoryContextSwitchTo(oldcontext);
	}

	if (!table_tuple_fetch_row_version(rel, tupleid, SnapshotAny, times->slot))
		elog(ERROR, "failed to fetch old row of table \"%s\"",
			 RelationGetRelationName(rel));
	CountHistoryChange(estate->es_history_counts, times, rel);
	ExecClearTuple(times->slot);
}

/*
 * ExecVersioningDeletePartitions
 *		Empty those partitions of a history table whose rows are all covered by
 *		a DELETE HISTORY command.
 *
 * That's a lot faster than deleting each row, and the space is available at
 * once.  It isn't always possible, though.  Whatever remains is up to the plan
 * of the command, so we can skip a partition for any reason.  In particular, we
 * don't wait for others who use it: they might be waiting for us.
 *
 * The maintenance of the history drops the empty partitions later.  Doing that
 * here would lock the whole history.
 *
 * As with TRUNCATE, a transaction that has an older snapshot doesn't see the
 * rows anymore.
 */
void
ExecVersioningDeletePartitions(EState *estate, HistoryChange *change)
{
	Oid			histrelid = GetHistoryTable(change->relid);
	Relation	histrel;
	TimestampTz before = DT_NOEND;
	List	   *parts;

	if (!OidIsValid(histrelid) ||
		get_rel_relkind(histrelid) != RELKIND_PARTITIONED_TABLE)
		return;

	/*
	 * There could be rows that our snapshot doesn't see, policies that hide
	 * some, or subscribers who need to know about each row.
	 */
	if (IsolationUsesXactSnapshot() ||
		check_enable_rls(change->relid, InvalidOid, true) == RLS_ENABLED ||
		GetHistoryPublications(histrelid, true) != NIL)
		return;

	if (change->before)
	{
		ExprState  *exprstate = ExecPrepareExpr((Expr *) change->before, estate);
		bool		isnull;
		Datum		value;

		value = ExecEvalExprSwitchContext(exprstate,
										  GetPerTupleExprContext(estate),
										  &isnull);
		Assert(!isnull);
		before = DatumGetTimestampTz(value);
		ResetPerTupleExprContext(estate);
	}

	histrel = table_open(histrelid, NoLock);
	parts = GetHistoryPartitions(histrel);
	foreach_ptr(HistoryPartition, part, parts)
	{
		Relation	partrel;
		HistoryChangeCounts *counts;
		HistoryRowTimes *times;
		Snapshot	snapshot;
		TableScanDesc scan;
		int64		nrows = 0;

		/* The upper bound is exclusive, but the time in the command isn't */
		if (part->isdefault ? change->before != NULL :
			part->upper > before && part->upper - 1 > before)
			continue;
		if (!ConditionalLockRelationOid(part->relid, AccessExclusiveLock))
			continue;
		partrel = table_open(part->relid, NoLock);

		/* Does our own session use it, or is there nothing to do? */
		if (partrel->rd_refcnt != 1 ||
			AfterTriggerPendingOnRel(part->relid) ||
			RelationGetNumberOfBlocks(partrel) == 0)
		{
			table_close(partrel, NoLock);
			continue;
		}

		counts = GetHistoryChangeCounts(estate, partrel);
		times = GetHistoryRowTimes(partrel, NULL);
		snapshot = RegisterSnapshot(GetLatestSnapshot());
		scan = table_beginscan(partrel, snapshot, 0, NULL, SO_NONE);
		while (table_scan_getnextslot(scan, ForwardScanDirection, times->slot))
		{
			CHECK_FOR_INTERRUPTS();
			CountHistoryChange(counts, times, partrel);
			nrows++;
		}
		table_endscan(scan);
		UnregisterSnapshot(snapshot);
		ExecDropSingleTupleTableSlot(times->slot);

		if (nrows > 0)
		{
			ExecuteTruncateGuts(list_make1(partrel),
								list_make1_oid(part->relid), NIL,
								DROP_RESTRICT, false, false);
			counts->nremoved += nrows;
		}
		table_close(partrel, NoLock);
	}
	table_close(histrel, NoLock);
}

/*
 * FlushHistory
 *		Write the collected rows of one table.
 */
static void
FlushHistory(ResultRelVersioning *versioning, EState *estate)
{
	ExprContext *econtext;
	TupleTableSlot *scantuple;

	if (!versioning->pending)
		return;

	/*
	 * We can be called by a function that is part of an expression.
	 * Inserting into indexes uses the same context, so put the row back
	 * afterwards.
	 */
	econtext = GetPerTupleExprContext(estate);
	scantuple = econtext->ecxt_scantuple;
	versioning->flushing = true;

	foreach_ptr(HistoryTarget, target, versioning->history->targets)
		FlushHistoryTarget(target, estate);

	/* What the system writes is right, what others give us might not be */
	if (versioning->import)
	{
		foreach_ptr(HistoryTarget, target, versioning->history->targets)
		{
			for (int i = 0; i < target->nslots; i++)
				CheckImportedRow(versioning, target, target->slots[i]);
		}
	}

	foreach_ptr(HistoryTarget, target, versioning->history->targets)
	{
		for (int i = 0; i < target->nslots; i++)
			ExecClearTuple(target->slots[i]);
		target->nslots = 0;
		target->nbytes = 0;
	}

	econtext->ecxt_scantuple = scantuple;
	versioning->flushing = false;
	versioning->pending = false;
	dlist_delete(&versioning->pendingnode);
}

/*
 * FlushHistoryTarget
 *		Subroutine of FlushHistory() for the history table or a partition.
 */
static void
FlushHistoryTarget(HistoryTarget *target, EState *estate)
{
	MemoryContext oldcontext;
	MemoryContext flushcontext;

	if (target->nslots == 0)
		return;

	oldcontext = MemoryContextSwitchTo(estate->es_query_cxt);
	if (target->relInfo == NULL)
	{
		target->relInfo = makeNode(ResultRelInfo);
		InitResultRelInfo(target->relInfo, target->rel, 0, NULL, 0);
		ExecOpenIndices(target->relInfo, false);
		target->bistate = GetBulkInsertState();
	}

	/* table_multi_insert() leaks memory */
	flushcontext = AllocSetContextCreate(estate->es_query_cxt,
										 "history rows",
										 ALLOCSET_DEFAULT_SIZES);
	MemoryContextSwitchTo(flushcontext);
	table_multi_insert(target->rel, target->slots, target->nslots,
					   estate->es_output_cid, 0, target->bistate);
	MemoryContextSwitchTo(oldcontext);
	MemoryContextDelete(flushcontext);

	for (int i = 0; i < target->nslots; i++)
		(void) ExecInsertIndexTuples(target->relInfo, estate, 0,
									 target->slots[i], NIL, NULL);
}

/*
 * ExecVersioningFlush
 *		Write everything that was collected during the statement.
 */
void
ExecVersioningFlush(EState *estate)
{
	foreach_ptr(ResultRelVersioning, versioning,
				estate->es_versioned_result_relations)
		FlushHistory(versioning, estate);
}

/*
 * ExecVersioningDiscard
 *		Forget the collected rows, because the changes were undone.
 *
 * This is called after the subtransaction in which the rows were collected was
 * rolled back, so AtEOSubXact_Versioning() has taken them off the list already.
 */
void
ExecVersioningDiscard(EState *estate)
{
	foreach_ptr(ResultRelVersioning, versioning,
				estate->es_versioned_result_relations)
	{
		foreach_ptr(HistoryTarget, target, versioning->history->targets)
		{
			for (int i = 0; i < target->nslots; i++)
				ExecClearTuple(target->slots[i]);
			target->nslots = 0;
			target->nbytes = 0;
		}
		versioning->pending = false;
	}
}

/*
 * ExecVersioningFlushPending
 *		Write everything that any running command has collected.
 *
 * Call this before a command starts that is nested in another one, since it
 * must see the old versions of all rows whose changes it sees.  Also call it
 * before a subtransaction starts.  Therefore, all rows that are left belong to
 * the current one.
 */
void
ExecVersioningFlushPending(void)
{
	ResourceOwner save_owner = CurrentResourceOwner;
	bool		found;

	/* The index of a history table can call functions, so start from scratch */
	do
	{
		dlist_iter	iter;

		found = false;
		dlist_foreach(iter, &pending_versionings)
		{
			ResultRelVersioning *versioning =
				dlist_container(ResultRelVersioning, pendingnode, iter.cur);

			if (versioning->flushing)
				continue;
			Assert(versioning->nestlevel == GetCurrentTransactionNestLevel());


			/* The history stays open longer than the nested command may last */
			CurrentResourceOwner = versioning->owner;
			FlushHistory(versioning, versioning->estate);
			CurrentResourceOwner = save_owner;
			found = true;
			break;
		}
	} while (found);
}

/*
 * AtEOXact_Versioning
 *		Forget about collected rows at the end of a transaction.
 *
 * There are none unless it was rolled back.
 */
void
AtEOXact_Versioning(bool isCommit)
{
	Assert(!isCommit || dlist_is_empty(&pending_versionings));
	dlist_init(&pending_versionings);
}

/*
 * AtEOSubXact_Versioning
 *		Likewise, at the end of a subtransaction.
 *
 * The commands that ran in it are gone, together with their memory.
 */
void
AtEOSubXact_Versioning(bool isCommit, int nestlevel)
{
	/* The latest ones are at the end */
	while (!dlist_is_empty(&pending_versionings))
	{
		ResultRelVersioning *versioning =
			dlist_tail_element(ResultRelVersioning, pendingnode,
							   &pending_versionings);

		if (versioning->nestlevel < nestlevel)
			break;
		Assert(!isCommit);
		dlist_delete(&versioning->pendingnode);
	}
}

/*
 * ExecVersioningClose
 *		Close the history tables and their indexes, keeping the locks.
 */
void
ExecVersioningClose(EState *estate)
{
	foreach_ptr(ResultRelVersioning, versioning,
				estate->es_versioned_result_relations)
	{
		CloseHistory(versioning->history);
		versioning->resultRelInfo->ri_Versioning = NULL;
	}
	estate->es_versioned_result_relations = NIL;
}
