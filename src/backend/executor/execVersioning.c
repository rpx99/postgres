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
 *		ExecVersioningBeginChange	look at the old row before a change
 *		ExecVersioningSaveOldRow	remember the old row after the change
 *		ExecVersioningRowStart		get the start of system time for a new row
 *		ExecVersioningCheckKey		check a new row against the history
 *		ExecVersioningCountChange	count rows of DELETE HISTORY and the like
 *		ExecVersioningFlush			write the old rows to the history table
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
 * Logical replication.  If the publisher sends the start of system time, its
 * history is replicated as a table of its own.  Then we take the system time
 * of the publisher and don't write any history here.
 *
 * Writing the history.  Old rows are collected and written many at a time, at
 * the latest at the end of the statement before AFTER triggers are fired.
 * The history table has neither constraints nor triggers, and the privileges
 * of the user on it don't matter.  From the point of view of transactions, it
 * is a normal table: the history goes away if the change is rolled back.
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
#include "catalog/pg_system_versioning.h"
#include "executor/executor.h"
#include "executor/execVersioning.h"
#include "executor/nodeModifyTable.h"
#include "miscadmin.h"
#include "storage/latch.h"
#include "utils/datum.h"
#include "utils/fmgroids.h"
#include "utils/lsyscache.h"
#include "utils/memutils.h"
#include "utils/rangetypes.h"
#include "utils/rel.h"
#include "utils/snapmgr.h"
#include "utils/syscache.h"
#include "utils/timestamp.h"
#include "utils/wait_event.h"

/* Write the collected rows when there are that many, or that much data */
#define MAX_HISTORY_TUPLES		1000
#define MAX_HISTORY_BYTES		65535

/*
 * What it takes to look for a key in the history table
 */
typedef struct HistoryKey
{
	Oid			uniqueindex;	/* the unique index of the table */
	Relation	index;			/* index of the history on (key columns, end) */
	bool		nullsnotdistinct;	/* are nulls equal? */
	int			nkeys;			/* number of key columns */
	AttrNumber	attnums[INDEX_MAX_KEYS];	/* their numbers in the table */
	ScanKeyData skeys[INDEX_MAX_KEYS];	/* scan keys, without the values */

	/* WITHOUT OVERLAPS column of the key, if any */
	AttrNumber	rangeattno;		/* in the table */
	AttrNumber	histrangeattno; /* in the history table */
	FmgrInfo	overlaps;
} HistoryKey;

/*
 * State for one system-versioned result relation
 */
typedef struct ResultRelVersioning
{
	ResultRelInfo *resultRelInfo;
	bool		adjust;			/* TIME CONFLICT ADJUST? */
	bool		suspended;		/* SYSTEM VERSIONING SUSPEND? */
	bool		import;			/* are we importing rows with system times? */
	TimestampTz newsince;		/* start of system versioning if it was set up
								 * by this transaction, else 0 */
	AttrNumber	startattno;		/* start column in the table */

	Relation	histrel;
	ResultRelInfo *histRelInfo; /* for index insertions; NULL until needed */
	AttrNumber	histstartattno; /* start and end column in the history table */
	AttrNumber	histendattno;
	AttrNumber *attmap;			/* maps history columns to those of the table */
	bool		has_unversioned;	/* any columns WITHOUT SYSTEM VERSIONING? */
	List	   *keys;			/* list of HistoryKey */
	TupleTableSlot *keyslot;	/* for index scans on the history */

	/* the row that is being changed */
	TupleTableSlot *oldslot;
	TimestampTz oldstart;		/* its start of system time */
	bool		own;			/* is it a version of our own transaction? */
	bool		unchanged;		/* no change in versioned columns? */
	TimestampTz newstart;		/* start of the new version, end of the old */

	/* rows to be written */
	TupleTableSlot **slots;
	int			nslots;
	Size		nbytes;
	BulkInsertState bistate;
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

static ResultRelVersioning *GetVersioning(ResultRelInfo *resultRelInfo,
										  EState *estate);
static HistoryKey *MakeHistoryKey(Relation rel, Relation uniqueindex,
								  Relation histrel, AttrNumber histendattno);
static TimestampTz LatestHistoryEnd(HistoryKey *key, Relation histrel,
									AttrNumber histendattno,
									TupleTableSlot *slot, TimestampTz start,
									TupleTableSlot *keyslot);
static bool KeyIsUnchanged(HistoryKey *key, TupleTableSlot *oldslot,
						   TupleTableSlot *newslot);
static bool OnlyUnversionedChanged(ResultRelVersioning *versioning,
								   TupleTableSlot *oldslot,
								   TupleTableSlot *newslot);
pg_noreturn static void ReportTimeConflict(Relation rel, TimestampTz rowtime,
										   TimestampTz systemtime);
static void WarnTimeAdjusted(Relation rel, TimestampTz systemtime);
static void AddHistoryRow(ResultRelVersioning *versioning, EState *estate,
						  TupleTableSlot *rowslot, TimestampTz end);
static void CheckImportedRow(ResultRelVersioning *versioning,
							 TupleTableSlot *histslot);
static bool FindOverlappingRow(ResultRelVersioning *versioning,
							   HistoryKey *key, TupleTableSlot *histslot,
							   TimestampTz start, TimestampTz end,
							   TimestampTz *otherstart, TimestampTz *otherend);
pg_noreturn static void ReportImportConflict(Relation rel, TimestampTz start,
											 TimestampTz end,
											 TimestampTz otherstart,
											 TimestampTz otherend);
static void FlushHistory(ResultRelVersioning *versioning, EState *estate);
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
	TupleDesc	tupdesc;
	int			ncolumns = 0;
	MemoryContext oldcontext;

	if (versioning)
		return versioning;

	Assert(RelationIsSystemVersioned(rel));

	oldcontext = MemoryContextSwitchTo(estate->es_query_cxt);

	versioning = palloc0_object(ResultRelVersioning);
	versioning->resultRelInfo = resultRelInfo;

	if (!GetSystemVersioning(RelationGetRelid(rel), &form))
		elog(ERROR, "cache lookup failed for system versioning of relation %u",
			 RelationGetRelid(rel));
	versioning->adjust = (form.svconflict == TIME_CONFLICT_ADJUST);
	versioning->suspended = form.svsuspended;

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

	/* Match the columns by name */
	versioning->histrel = table_open(form.svhistrelid, versioning->import ?
									 ShareRowExclusiveLock : RowExclusiveLock);
	tupdesc = RelationGetDescr(versioning->histrel);

	/*
	 * DETACH PARTITION creates a history table, too, but the history itself
	 * is an older one then.
	 */
	if (versioning->histrel->rd_createSubid != InvalidSubTransactionId &&
		form.svsince >= GetInitialSystemTime())
		versioning->newsince = form.svsince;

	versioning->attmap = palloc0_array(AttrNumber, tupdesc->natts);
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
				 RelationGetRelationName(versioning->histrel),
				 RelationGetRelationName(rel));
		versioning->attmap[i] = attnum;
		ncolumns++;
		if (attnum == period.perstart)
			versioning->histstartattno = i + 1;
		if (attnum == period.perend)
			versioning->histendattno = i + 1;
	}
	if (versioning->histstartattno == 0 || versioning->histendattno == 0)
		elog(ERROR, "history table \"%s\" lacks the columns for system time",
			 RelationGetRelationName(versioning->histrel));
	for (int i = 0; i < RelationGetNumberOfAttributes(rel); i++)
	{
		Form_pg_attribute att = TupleDescAttr(RelationGetDescr(rel), i);

		if (att->attisdropped)
			continue;
		ncolumns--;
		if (!att->attversioned)
			versioning->has_unversioned = true;
	}
	if (ncolumns != 0)
		elog(ERROR, "history table \"%s\" lacks a column of table \"%s\"",
			 RelationGetRelationName(versioning->histrel),
			 RelationGetRelationName(rel));

	foreach_oid(indexoid, RelationGetIndexList(rel))
	{
		Relation	index = index_open(indexoid, AccessShareLock);

		if (IndexHasHistoryKey(index))
			versioning->keys = lappend(versioning->keys,
									   MakeHistoryKey(rel, index,
													  versioning->histrel,
													  versioning->histendattno));
		index_close(index, NoLock);
	}
	versioning->oldslot = table_slot_create(rel, &estate->es_tupleTable);
	versioning->keyslot = table_slot_create(versioning->histrel,
											&estate->es_tupleTable);

	resultRelInfo->ri_Versioning = versioning;
	estate->es_versioned_result_relations =
		lappend(estate->es_versioned_result_relations, versioning);

	MemoryContextSwitchTo(oldcontext);

	return versioning;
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
 *		Find the index of the history table that corresponds to a unique
 *		index of the table, and prepare for using it.
 */
static HistoryKey *
MakeHistoryKey(Relation rel, Relation uniqueindex, Relation histrel,
			   AttrNumber histendattno)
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
		key->histrangeattno =
			get_attnum(RelationGetRelid(histrel),
					   get_attname(RelationGetRelid(rel), key->rangeattno,
								   false));
		rangetype = getBaseType(TupleDescAttr(RelationGetDescr(rel),
											  key->rangeattno - 1)->atttypid);
		fmgr_info(type_is_multirange(rangetype) ?
				  F_MULTIRANGE_OVERLAPS_MULTIRANGE : F_RANGE_OVERLAPS,
				  &key->overlaps);
	}

	foreach_oid(indexoid, RelationGetIndexList(histrel))
	{
		Relation	index = index_open(indexoid, RowExclusiveLock);
		Form_pg_index form = index->rd_index;
		bool		match;

		match = index->rd_rel->relam == BTREE_AM_OID &&
			form->indisvalid &&
			(form->indnkeyatts == key->nkeys + 1 || form->indisunique) &&
			form->indnkeyatts > key->nkeys &&
			form->indkey.values[key->nkeys] == histendattno &&
			heap_attisnull(index->rd_indextuple, Anum_pg_index_indpred, NULL);
		for (int i = 0; match && i < key->nkeys; i++)
			match = form->indkey.values[i] > 0 &&
				index->rd_indcollation[i] == uniqueindex->rd_indcollation[i] &&
				(uniqueform->indisexclusion ||
				 index->rd_opfamily[i] == uniqueindex->rd_opfamily[i]) &&
				get_attnum(RelationGetRelid(rel),
						   get_attname(RelationGetRelid(histrel),
									   form->indkey.values[i], false)) == key->attnums[i];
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
			ScanKeyEntryInitialize(&key->skeys[i], 0, i + 1,
								   BTEqualStrategyNumber, InvalidOid,
								   index->rd_indcollation[i],
								   get_opcode(opr), (Datum) 0);
		}
		ScanKeyInit(&key->skeys[key->nkeys], key->nkeys + 1,
					BTGreaterStrategyNumber, F_TIMESTAMPTZ_GT, (Datum) 0);

		key->index = index;
		return key;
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
LatestHistoryEnd(HistoryKey *key, Relation histrel, AttrNumber histendattno,
				 TupleTableSlot *slot, TimestampTz start,
				 TupleTableSlot *keyslot)
{
	IndexScanDesc scan;
	TimestampTz result = 0;

	for (int i = 0; i < key->nkeys; i++)
	{
		bool		isnull;

		key->skeys[i].sk_argument = slot_getattr(slot, key->attnums[i],
												 &isnull);
		if (isnull && !key->nullsnotdistinct)
			return 0;
		key->skeys[i].sk_flags = isnull ? SK_ISNULL | SK_SEARCHNULL : 0;
	}
	key->skeys[key->nkeys].sk_argument = TimestampTzGetDatum(start);

	/*
	 * We need to see what others have committed recently, no matter how old
	 * our snapshot is.
	 */
	scan = index_beginscan(histrel, key->index, SnapshotSelf, NULL,
						   key->nkeys + 1, 0, SO_NONE);
	index_rescan(scan, key->skeys, key->nkeys + 1, NULL, 0);
	while (index_getnext_slot(scan, ForwardScanDirection, keyslot))
	{
		TimestampTz rowend;
		bool		isnull;

		if (key->rangeattno != 0)
		{
			Datum		newrange;
			Datum		oldrange;

			newrange = slot_getattr(slot, key->rangeattno, &isnull);
			if (isnull)
				continue;
			oldrange = slot_getattr(keyslot, key->histrangeattno, &isnull);
			if (isnull ||
				!DatumGetBool(FunctionCall2(&key->overlaps, newrange, oldrange)))
				continue;
		}

		rowend = DatumGetTimestampTz(slot_getattr(keyslot, histendattno,
												  &isnull));
		Assert(!isnull);
		result = Max(result, rowend);
	}
	index_endscan(scan);
	ExecClearTuple(keyslot);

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
 * The start of system time isn't known yet, so it's ignored.  An update that
 * changes nothing at all is like an ordinary change.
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
 * ExecVersioningBeginChange
 *		Look at a row that is about to be updated or deleted.
 *
 * This determines the start of system time for the new version, and detects
 * time conflicts.  If it turns out that the row was changed concurrently, the
 * caller has to call this again for its latest version.
 */
void
ExecVersioningBeginChange(ResultRelInfo *resultRelInfo, EState *estate,
						  ItemPointer tupleid)
{
	Relation	rel = resultRelInfo->ri_RelationDesc;
	ResultRelVersioning *versioning = GetVersioning(resultRelInfo, estate);
	TimestampTz systemtime = GetSystemTime();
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

	/*
	 * If this transaction has set up system versioning, the existing rows got
	 * its system time, although they were written by other transactions.
	 */
	if (versioning->newsince != 0 && versioning->oldstart == versioning->newsince)
		versioning->own = true;

	if (!versioning->own && versioning->oldstart >= systemtime)
	{
		if (!versioning->adjust)
			ReportTimeConflict(rel, versioning->oldstart, systemtime);

		AdvanceSystemTime(versioning->oldstart + 1);
		systemtime = GetSystemTime();
		WarnTimeAdjusted(rel, systemtime);
	}

	versioning->newstart = versioning->own ? versioning->oldstart : systemtime;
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

	/* Nobody has ever seen it, or it goes on */
	if (versioning->own || versioning->unchanged)
		return;

	/* The history has a gap */
	if (versioning->suspended)
		return;

	Assert(versioning->oldstart < versioning->newstart);

	AddHistoryRow(versioning, estate, versioning->oldslot,
				  versioning->newstart);
}

/*
 * AddHistoryRow
 *		Put a row on the list of those that are to be written to the history.
 *
 * "rowslot" has the row as it was in the table, and "end" is the end of its
 * system time.
 */
static void
AddHistoryRow(ResultRelVersioning *versioning, EState *estate,
			  TupleTableSlot *rowslot, TimestampTz end)
{
	TupleDesc	tupdesc = RelationGetDescr(versioning->histrel);
	TupleTableSlot *slot;
	MemoryContext oldcontext;

	oldcontext = MemoryContextSwitchTo(estate->es_query_cxt);
	if (versioning->slots == NULL)
		versioning->slots = palloc0_array(TupleTableSlot *, MAX_HISTORY_TUPLES);
	slot = versioning->slots[versioning->nslots];
	if (slot == NULL)
	{
		slot = table_slot_create(versioning->histrel, &estate->es_tupleTable);
		versioning->slots[versioning->nslots] = slot;
	}
	MemoryContextSwitchTo(oldcontext);

	slot_getallattrs(rowslot);
	ExecClearTuple(slot);
	for (int i = 0; i < tupdesc->natts; i++)
	{
		AttrNumber	attnum = versioning->attmap[i];

		if (attnum == 0 ||
			TupleDescAttr(tupdesc, i)->attgenerated == ATTRIBUTE_GENERATED_VIRTUAL)
		{
			slot->tts_values[i] = (Datum) 0;
			slot->tts_isnull[i] = true;
		}
		else
		{
			slot->tts_values[i] = rowslot->tts_values[attnum - 1];
			slot->tts_isnull[i] = rowslot->tts_isnull[attnum - 1];
		}
	}
	slot->tts_values[versioning->histendattno - 1] =
		TimestampTzGetDatum(end);
	slot->tts_isnull[versioning->histendattno - 1] = false;
	ExecStoreVirtualTuple(slot);
	ExecMaterializeSlot(slot);
	versioning->nslots++;

	for (int i = 0; i < tupdesc->natts; i++)
	{
		CompactAttribute *att = TupleDescCompactAttr(tupdesc, i);

		if (!slot->tts_isnull[i])
			versioning->nbytes += att->attlen > 0 ? att->attlen :
				datumGetSize(slot->tts_values[i], att->attbyval, att->attlen);
	}

	if (versioning->nslots >= MAX_HISTORY_TUPLES ||
		versioning->nbytes >= MAX_HISTORY_BYTES)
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
 * meantime.
 */
void
ExecVersioningBeginReplace(ResultRelInfo *resultRelInfo, EState *estate)
{
	estate->es_versioning_start = resultRelInfo->ri_Versioning->newstart;
}

void
ExecVersioningEndReplace(EState *estate)
{
	estate->es_versioning_start = 0;
}

/*
 * ExecVersioningRowStart
 *		Return the start of system time for a new row or row version.
 *
 * The slot has the new row, complete except for this one column.  This also
 * works for tables that have the columns for system time but no versioning.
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
	foreach_ptr(HistoryKey, key, versioning->keys)
	{
		TimestampTz latest;

		if (!versioning->adjust)
			break;
		if (cmdtype == CMD_UPDATE &&
			KeyIsUnchanged(key, versioning->oldslot, slot))
			continue;

		latest = LatestHistoryEnd(key, versioning->histrel,
								  versioning->histendattno, slot, start,
								  versioning->keyslot);
		if (latest != 0)
		{
			AdvanceSystemTime(latest);
			start = GetSystemTime();
			if (cmdtype == CMD_UPDATE)
				versioning->newstart = start;
			WarnTimeAdjusted(rel, start);
		}
	}

	return start;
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
	if (start >= end)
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

	AddHistoryRow(versioning, estate, slot, end);

	return true;
}

/*
 * CheckImportedRow
 *		Check that an old version that was just written to the history doesn't
 *		overlap another version with the same key.
 */
static void
CheckImportedRow(ResultRelVersioning *versioning, TupleTableSlot *histslot)
{
	TimestampTz start;
	TimestampTz end;
	bool		isnull;

	start = DatumGetTimestampTz(slot_getattr(histslot,
											 versioning->histstartattno,
											 &isnull));
	end = DatumGetTimestampTz(slot_getattr(histslot, versioning->histendattno,
										   &isnull));

	foreach_ptr(HistoryKey, key, versioning->keys)
	{
		TimestampTz otherstart;
		TimestampTz otherend;

		if (FindOverlappingRow(versioning, key, histslot, start, end,
							   &otherstart, &otherend))
			ReportImportConflict(versioning->resultRelInfo->ri_RelationDesc,
								 start, end, otherstart, otherend);
	}
}

/*
 * FindOverlappingRow
 *		Look for another version with the same key as the given old version,
 *		both in the history and among the current rows.
 */
static bool
FindOverlappingRow(ResultRelVersioning *versioning, HistoryKey *key,
				   TupleTableSlot *histslot, TimestampTz start,
				   TimestampTz end, TimestampTz *otherstart,
				   TimestampTz *otherend)
{
	Relation	rel = versioning->resultRelInfo->ri_RelationDesc;
	Datum		values[INDEX_MAX_KEYS];
	Datum		range = (Datum) 0;
	Relation	index;
	ScanKeyData skeys[INDEX_MAX_KEYS];
	Oid		   *exclops = NULL;
	Oid		   *exclprocs = NULL;
	uint16	   *exclstrats = NULL;
	IndexScanDesc scan;
	bool		found = false;
	bool		isnull;

	/* First the history.  This is similar to LatestHistoryEnd(). */
	for (int i = 0; i < key->nkeys; i++)
	{
		values[i] = slot_getattr(histslot,
								 key->index->rd_index->indkey.values[i],
								 &isnull);
		if (isnull && !key->nullsnotdistinct)
			return false;
		key->skeys[i].sk_argument = values[i];
		key->skeys[i].sk_flags = isnull ? SK_ISNULL | SK_SEARCHNULL : 0;
	}
	key->skeys[key->nkeys].sk_argument = TimestampTzGetDatum(start);
	if (key->rangeattno != 0)
	{
		range = slot_getattr(histslot, key->histrangeattno, &isnull);
		if (isnull)
			return false;
	}

	scan = index_beginscan(versioning->histrel, key->index, SnapshotSelf, NULL,
						   key->nkeys + 1, 0, SO_NONE);
	index_rescan(scan, key->skeys, key->nkeys + 1, NULL, 0);
	while (!found &&
		   index_getnext_slot(scan, ForwardScanDirection, versioning->keyslot))
	{
		TupleTableSlot *slot = versioning->keyslot;

		if (ItemPointerEquals(&slot->tts_tid, &histslot->tts_tid))
			continue;
		*otherstart = DatumGetTimestampTz(slot_getattr(slot,
													   versioning->histstartattno,
													   &isnull));
		*otherend = DatumGetTimestampTz(slot_getattr(slot,
													 versioning->histendattno,
													 &isnull));
		if (*otherstart >= end)
			continue;
		if (key->rangeattno != 0)
		{
			Datum		other = slot_getattr(slot, key->histrangeattno, &isnull);

			if (isnull ||
				!DatumGetBool(FunctionCall2(&key->overlaps, range, other)))
				continue;
		}
		found = true;
	}
	index_endscan(scan);
	ExecClearTuple(versioning->keyslot);
	if (found)
		return true;

	/* Now the current rows, using the unique index */
	index = index_open(key->uniqueindex, AccessShareLock);
	if (index->rd_index->indisexclusion)
		RelationGetExclusionInfo(index, &exclops, &exclprocs, &exclstrats);
	for (int i = 0; i < index->rd_index->indnkeyatts; i++)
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
							   i < key->nkeys ? key->skeys[i].sk_flags : 0,
							   i + 1, strategy, InvalidOid,
							   index->rd_indcollation[i], proc,
							   i < key->nkeys ? values[i] : range);
	}

	scan = index_beginscan(rel, index, SnapshotSelf, NULL,
						   index->rd_index->indnkeyatts, 0, SO_NONE);
	index_rescan(scan, skeys, index->rd_index->indnkeyatts, NULL, 0);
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
		for (int i = 0; scan->xs_recheck && match &&
			 i < index->rd_index->indnkeyatts; i++)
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

	foreach_ptr(HistoryKey, k, versioning->keys)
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
	latest = LatestHistoryEnd(key, versioning->histrel,
							  versioning->histendattno, slot, start,
							  versioning->keyslot);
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
	Relation	histrel;
	AttrNumber	histendattno;
	HistoryKey *key;
	TupleTableSlot *keyslot;
	TimestampTz start;
	TimestampTz latest;
	bool		isnull;

	if (!IndexHasHistoryKey(index))
		return;

	if (!GetSystemVersioning(RelationGetRelid(rel), &form))
		elog(ERROR, "cache lookup failed for system versioning of relation %u",
			 RelationGetRelid(rel));
	if (!GetSystemPeriod(RelationGetRelid(rel), &period))
		elog(ERROR, "cache lookup failed for system-time period of relation %u",
			 RelationGetRelid(rel));

	histrel = table_open(form.svhistrelid, RowExclusiveLock);
	histendattno = get_attnum(RelationGetRelid(histrel),
							  get_attname(RelationGetRelid(rel),
										  period.perend, false));
	key = MakeHistoryKey(rel, index, histrel, histendattno);
	keyslot = table_slot_create(histrel, NULL);

	start = DatumGetTimestampTz(slot_getattr(slot, period.perstart, &isnull));
	Assert(!isnull);
	latest = LatestHistoryEnd(key, histrel, histendattno, slot, start,
							  keyslot);
	if (latest != 0)
		ReportTimeConflict(rel, latest, start);

	ExecDropSingleTupleTableSlot(keyslot);
	index_close(key->index, NoLock);
	table_close(histrel, NoLock);
}

/*
 * ExecVersioningCountChange
 *		Count a row that DELETE HISTORY, REDACT HISTORY or ERASE has just
 *		changed.  tupleid is its old version.
 */
void
ExecVersioningCountChange(ResultRelInfo *resultRelInfo, EState *estate,
						  ItemPointer tupleid)
{
	Relation	rel = resultRelInfo->ri_RelationDesc;
	HistoryRowTimes *times = resultRelInfo->ri_HistoryRowTimes;
	HistoryChangeCounts *counts = estate->es_history_counts;
	TimestampTz start;
	bool		isnull;

	if (times == NULL)
	{
		MemoryContext oldcontext = MemoryContextSwitchTo(estate->es_query_cxt);
		bool		history = rel->rd_rel->relversioning == RELVERSIONING_HISTORY;
		Oid			relid = RelationGetRelid(rel);
		FormData_pg_period period;

		if (history)
			relid = GetSystemVersionedTable(relid);
		if (!GetSystemPeriod(relid, &period))
			elog(ERROR, "table \"%s\" has no system-time period",
				 RelationGetRelationName(rel));

		times = palloc0_object(HistoryRowTimes);
		times->slot = table_slot_create(rel, &estate->es_tupleTable);
		times->startattno = period.perstart;
		if (history)
		{
			times->startattno = get_attnum(RelationGetRelid(rel),
										   get_attname(relid, period.perstart, false));
			times->endattno = get_attnum(RelationGetRelid(rel),
										 get_attname(relid, period.perend, false));
		}
		resultRelInfo->ri_HistoryRowTimes = times;

		if (counts == NULL)
		{
			counts = palloc0_object(HistoryChangeCounts);
			TIMESTAMP_NOEND(counts->start);
			TIMESTAMP_NOBEGIN(counts->end);
			estate->es_history_counts = counts;
		}
		counts->relids = list_append_unique_oid(counts->relids,
												RelationGetRelid(rel));
		MemoryContextSwitchTo(oldcontext);
	}

	if (!table_tuple_fetch_row_version(rel, tupleid, SnapshotAny, times->slot))
		elog(ERROR, "failed to fetch old row of table \"%s\"",
			 RelationGetRelationName(rel));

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
		counts->end = Max(counts->end, end);
		counts->nhistory++;
	}
	else
		counts->ncurrent++;
	ExecClearTuple(times->slot);
}

/*
 * FlushHistory
 *		Write the collected rows of one table.
 */
static void
FlushHistory(ResultRelVersioning *versioning, EState *estate)
{
	MemoryContext oldcontext;
	MemoryContext flushcontext;

	if (versioning->nslots == 0)
		return;

	oldcontext = MemoryContextSwitchTo(estate->es_query_cxt);
	if (versioning->histRelInfo == NULL)
	{
		versioning->histRelInfo = makeNode(ResultRelInfo);
		InitResultRelInfo(versioning->histRelInfo, versioning->histrel,
						  0, NULL, 0);
		ExecOpenIndices(versioning->histRelInfo, false);
		versioning->bistate = GetBulkInsertState();
	}

	/* table_multi_insert() leaks memory */
	flushcontext = AllocSetContextCreate(estate->es_query_cxt,
										 "history rows",
										 ALLOCSET_DEFAULT_SIZES);
	MemoryContextSwitchTo(flushcontext);
	table_multi_insert(versioning->histrel, versioning->slots,
					   versioning->nslots, estate->es_output_cid, 0,
					   versioning->bistate);
	MemoryContextSwitchTo(oldcontext);
	MemoryContextDelete(flushcontext);

	for (int i = 0; i < versioning->nslots; i++)
	{
		(void) ExecInsertIndexTuples(versioning->histRelInfo, estate, 0,
									 versioning->slots[i], NIL, NULL);
		if (!versioning->import)
			ExecClearTuple(versioning->slots[i]);
	}

	/* What the system writes is right, what others give us might not be */
	for (int i = 0; versioning->import && i < versioning->nslots; i++)
	{
		CheckImportedRow(versioning, versioning->slots[i]);
		ExecClearTuple(versioning->slots[i]);
	}

	versioning->nslots = 0;
	versioning->nbytes = 0;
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
 * ExecVersioningClose
 *		Close the history tables and their indexes, keeping the locks.
 */
void
ExecVersioningClose(EState *estate)
{
	foreach_ptr(ResultRelVersioning, versioning,
				estate->es_versioned_result_relations)
	{
		Assert(versioning->nslots == 0);

		if (versioning->histRelInfo)
		{
			ExecCloseIndices(versioning->histRelInfo);
			FreeBulkInsertState(versioning->bistate);
		}
		foreach_ptr(HistoryKey, key, versioning->keys)
			index_close(key->index, NoLock);
		table_close(versioning->histrel, NoLock);
		versioning->resultRelInfo->ri_Versioning = NULL;
	}
	estate->es_versioned_result_relations = NIL;
}
