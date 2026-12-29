/*-------------------------------------------------------------------------
 *
 * pg_system_versioning.c
 *	  routines to support manipulation of the pg_system_versioning relation
 *
 * There is an entry for each table with system versioning.  It connects the
 * table to its history table.  For quick tests, pg_class.relversioning tells
 * which of the two a table is, if any.
 *
 * Portions Copyright (c) 1996-2026, PostgreSQL Global Development Group
 * Portions Copyright (c) 1994, Regents of the University of California
 *
 *
 * IDENTIFICATION
 *	  src/backend/catalog/pg_system_versioning.c
 *
 *-------------------------------------------------------------------------
 */
#include "postgres.h"

#include "access/genam.h"
#include "access/htup_details.h"
#include "access/stratnum.h"
#include "access/table.h"
#include "access/xact.h"
#include "catalog/catalog.h"
#include "catalog/indexing.h"
#include "catalog/partition.h"
#include "catalog/pg_class.h"
#include "catalog/pg_inherits.h"
#include "catalog/pg_system_versioning.h"
#include "catalog/pg_versioning_gap.h"
#include "miscadmin.h"
#include "storage/lmgr.h"
#include "utils/builtins.h"
#include "utils/fmgroids.h"
#include "utils/inval.h"
#include "utils/lsyscache.h"
#include "utils/rel.h"
#include "utils/syscache.h"
#include "utils/timestamp.h"

static void HistoryOptionsGetDatums(const HistoryOptions *options,
									NameData *svtimezone,
									Datum *values, bool *nulls);


/*
 * SetRelationVersioning
 *		Set the relversioning flag of a table.
 */
void
SetRelationVersioning(Oid relid, char versioning)
{
	Relation	pg_class;
	HeapTuple	tuple;

	pg_class = table_open(RelationRelationId, RowExclusiveLock);

	tuple = SearchSysCacheCopy1(RELOID, ObjectIdGetDatum(relid));
	if (!HeapTupleIsValid(tuple))
		elog(ERROR, "cache lookup failed for relation %u", relid);
	((Form_pg_class) GETSTRUCT(tuple))->relversioning = versioning;
	CatalogTupleUpdate(pg_class, &tuple->t_self, tuple);

	heap_freetuple(tuple);
	table_close(pg_class, RowExclusiveLock);
}

/*
 * SetHistoryReplicaIdentityFull
 *		Let the full row be the replica identity of a history table.
 */
void
SetHistoryReplicaIdentityFull(Oid histrelid)
{
	Relation	pg_class;
	HeapTuple	tuple;

	pg_class = table_open(RelationRelationId, RowExclusiveLock);

	tuple = SearchSysCacheCopy1(RELOID, ObjectIdGetDatum(histrelid));
	if (!HeapTupleIsValid(tuple))
		elog(ERROR, "cache lookup failed for relation %u", histrelid);
	((Form_pg_class) GETSTRUCT(tuple))->relreplident = REPLICA_IDENTITY_FULL;
	CatalogTupleUpdate(pg_class, &tuple->t_self, tuple);

	heap_freetuple(tuple);
	table_close(pg_class, RowExclusiveLock);
}

/*
 * StoreSystemVersioning
 *		Make a table system-versioned, using the given history table.
 */
void
StoreSystemVersioning(Oid relid, Oid histrelid, char conflict,
					  bool valid, TimestampTz since,
					  const HistoryOptions *options)
{
	Relation	pg_system_versioning;
	HeapTuple	tuple;
	NameData	svtimezone;
	Datum		values[Natts_pg_system_versioning];
	bool		nulls[Natts_pg_system_versioning] = {0};

	pg_system_versioning = table_open(SystemVersioningRelationId,
									  RowExclusiveLock);

	values[Anum_pg_system_versioning_svrelid - 1] = ObjectIdGetDatum(relid);
	values[Anum_pg_system_versioning_svhistrelid - 1] = ObjectIdGetDatum(histrelid);
	values[Anum_pg_system_versioning_svconflict - 1] = CharGetDatum(conflict);
	values[Anum_pg_system_versioning_svsuspended - 1] = BoolGetDatum(false);
	values[Anum_pg_system_versioning_svvalid - 1] = BoolGetDatum(valid);
	values[Anum_pg_system_versioning_svsince - 1] = TimestampTzGetDatum(since);
	HistoryOptionsGetDatums(options, &svtimezone, values, nulls);

	tuple = heap_form_tuple(RelationGetDescr(pg_system_versioning),
							values, nulls);
	CatalogTupleInsert(pg_system_versioning, tuple);
	heap_freetuple(tuple);

	table_close(pg_system_versioning, RowExclusiveLock);

	SetRelationVersioning(relid, RELVERSIONING_CURRENT);
	foreach_oid(partrelid, find_all_inheritors(histrelid, NoLock, NULL))
		SetRelationVersioning(partrelid, RELVERSIONING_HISTORY);
}

/*
 * HistoryOptionsGetDatums
 *		Fill in the columns of pg_system_versioning for the given options.
 */
static void
HistoryOptionsGetDatums(const HistoryOptions *options, NameData *svtimezone,
						Datum *values, bool *nulls)
{
	namestrcpy(svtimezone, options->timezone);
	values[Anum_pg_system_versioning_svtimezone - 1] = NameGetDatum(svtimezone);
	values[Anum_pg_system_versioning_svminalign - 1] = BoolGetDatum(options->minalign);
	values[Anum_pg_system_versioning_svmaxalign - 1] = BoolGetDatum(options->maxalign);
	values[Anum_pg_system_versioning_svextrarow - 1] = BoolGetDatum(options->extrarow);
	values[Anum_pg_system_versioning_svpartition - 1] = IntervalPGetDatum(&options->partition);
	nulls[Anum_pg_system_versioning_svpartition - 1] = !options->has_partition;
	values[Anum_pg_system_versioning_svminimum - 1] = IntervalPGetDatum(&options->minimum);
	nulls[Anum_pg_system_versioning_svminimum - 1] = !options->has_minimum;
	values[Anum_pg_system_versioning_svmaximum - 1] = IntervalPGetDatum(&options->maximum);
	nulls[Anum_pg_system_versioning_svmaximum - 1] = !options->has_maximum;
}

/*
 * UpdateHistoryOptions
 *		Change how the history of a system-versioned table is stored, and for
 *		how long.
 */
void
UpdateHistoryOptions(Oid relid, const HistoryOptions *options)
{
	Relation	pg_system_versioning;
	HeapTuple	tuple;
	HeapTuple	newtuple;
	NameData	svtimezone;
	Datum		values[Natts_pg_system_versioning] = {0};
	bool		nulls[Natts_pg_system_versioning] = {0};
	bool		replaces[Natts_pg_system_versioning] = {0};

	pg_system_versioning = table_open(SystemVersioningRelationId,
									  RowExclusiveLock);

	tuple = SearchSysCache1(SYSVERRELID, ObjectIdGetDatum(relid));
	if (!HeapTupleIsValid(tuple))
		elog(ERROR, "cache lookup failed for system versioning of relation %u",
			 relid);

	HistoryOptionsGetDatums(options, &svtimezone, values, nulls);
	for (int i = Anum_pg_system_versioning_svminalign;
		 i <= Natts_pg_system_versioning; i++)
		replaces[i - 1] = true;
	newtuple = heap_modify_tuple(tuple, RelationGetDescr(pg_system_versioning),
								 values, nulls, replaces);
	CatalogTupleUpdate(pg_system_versioning, &newtuple->t_self, newtuple);

	heap_freetuple(newtuple);
	ReleaseSysCache(tuple);
	table_close(pg_system_versioning, RowExclusiveLock);
}

/*
 * GetHistoryOptions
 *		Look up how the history of a system-versioned table is stored, and for
 *		how long.
 *
 * Returns false if the table isn't system-versioned.
 */
bool
GetHistoryOptions(Oid relid, HistoryOptions *options)
{
	HeapTuple	tuple;
	Form_pg_system_versioning form;
	Datum		value;
	bool		isnull;

	/* A partition shares the history of the topmost table */
	if (get_rel_relispartition(relid))
		relid = llast_oid(get_partition_ancestors(relid));

	tuple = SearchSysCache1(SYSVERRELID, ObjectIdGetDatum(relid));
	if (!HeapTupleIsValid(tuple))
		return false;
	form = (Form_pg_system_versioning) GETSTRUCT(tuple);

	memset(options, 0, sizeof(HistoryOptions));
	strlcpy(options->timezone, NameStr(form->svtimezone), NAMEDATALEN);
	options->minalign = form->svminalign;
	options->maxalign = form->svmaxalign;
	options->extrarow = form->svextrarow;

	value = SysCacheGetAttr(SYSVERRELID, tuple,
							Anum_pg_system_versioning_svpartition, &isnull);
	options->has_partition = !isnull;
	if (!isnull)
		options->partition = *DatumGetIntervalP(value);
	value = SysCacheGetAttr(SYSVERRELID, tuple,
							Anum_pg_system_versioning_svminimum, &isnull);
	options->has_minimum = !isnull;
	if (!isnull)
		options->minimum = *DatumGetIntervalP(value);
	value = SysCacheGetAttr(SYSVERRELID, tuple,
							Anum_pg_system_versioning_svmaximum, &isnull);
	options->has_maximum = !isnull;
	if (!isnull)
		options->maximum = *DatumGetIntervalP(value);
	ReleaseSysCache(tuple);

	return true;
}

/*
 * UpdateSystemVersioningConflict
 *		Change how a system-versioned table deals with time conflicts.
 */
void
UpdateSystemVersioningConflict(Oid relid, char conflict)
{
	Relation	pg_system_versioning;
	HeapTuple	tuple;

	pg_system_versioning = table_open(SystemVersioningRelationId,
									  RowExclusiveLock);

	tuple = SearchSysCacheCopy1(SYSVERRELID, ObjectIdGetDatum(relid));
	if (!HeapTupleIsValid(tuple))
		elog(ERROR, "cache lookup failed for system versioning of relation %u",
			 relid);
	((Form_pg_system_versioning) GETSTRUCT(tuple))->svconflict = conflict;
	CatalogTupleUpdate(pg_system_versioning, &tuple->t_self, tuple);

	heap_freetuple(tuple);
	table_close(pg_system_versioning, RowExclusiveLock);
}

/*
 * UpdateSystemVersioningSince
 *		Set the time from which on the history of a table is complete.
 */
void
UpdateSystemVersioningSince(Oid relid, TimestampTz since)
{
	Relation	pg_system_versioning;
	HeapTuple	tuple;

	pg_system_versioning = table_open(SystemVersioningRelationId,
									  RowExclusiveLock);

	tuple = SearchSysCacheCopy1(SYSVERRELID, ObjectIdGetDatum(relid));
	if (!HeapTupleIsValid(tuple))
		elog(ERROR, "cache lookup failed for system versioning of relation %u",
			 relid);
	((Form_pg_system_versioning) GETSTRUCT(tuple))->svsince = since;
	CatalogTupleUpdate(pg_system_versioning, &tuple->t_self, tuple);

	heap_freetuple(tuple);
	table_close(pg_system_versioning, RowExclusiveLock);
}

/*
 * SetSystemVersioningNotValid
 *		Remember that not all old versions satisfy the unique constraints.
 */
void
SetSystemVersioningNotValid(Oid relid)
{
	Relation	pg_system_versioning;
	HeapTuple	tuple;
	Form_pg_system_versioning form;

	pg_system_versioning = table_open(SystemVersioningRelationId,
									  RowExclusiveLock);

	/* Somebody else can do the same because of another partition */
	LockDatabaseObject(SystemVersioningRelationId, relid, 0, ExclusiveLock);

	tuple = SearchSysCacheCopy1(SYSVERRELID, ObjectIdGetDatum(relid));
	if (!HeapTupleIsValid(tuple))
		elog(ERROR, "cache lookup failed for system versioning of relation %u",
			 relid);
	form = (Form_pg_system_versioning) GETSTRUCT(tuple);
	if (form->svvalid)
	{
		form->svvalid = false;
		CatalogTupleUpdate(pg_system_versioning, &tuple->t_self, tuple);
	}

	heap_freetuple(tuple);
	table_close(pg_system_versioning, RowExclusiveLock);
}

/*
 * TransferVersioningGaps
 *		Copy or move the entries for gaps in the history of a table to another
 *		one, because it gets rows from that history.
 */
void
TransferVersioningGaps(Oid fromrelid, Oid torelid, bool copy)
{
	Relation	pg_versioning_gap;
	ScanKeyData key;
	SysScanDesc scan;
	HeapTuple	tuple;

	pg_versioning_gap = table_open(VersioningGapRelationId, RowExclusiveLock);
	ScanKeyInit(&key,
				Anum_pg_versioning_gap_vgrelid,
				BTEqualStrategyNumber, F_OIDEQ,
				ObjectIdGetDatum(fromrelid));
	scan = systable_beginscan(pg_versioning_gap, VersioningGapRelidEndIndexId,
							  true, NULL, 1, &key);
	while (HeapTupleIsValid(tuple = systable_getnext(scan)))
	{
		HeapTuple	newtuple = heap_copytuple(tuple);
		Form_pg_versioning_gap gap = (Form_pg_versioning_gap) GETSTRUCT(newtuple);

		gap->vgrelid = torelid;
		if (copy)
		{
			gap->oid = GetNewOidWithIndex(pg_versioning_gap,
										  VersioningGapOidIndexId,
										  Anum_pg_versioning_gap_oid);
			CatalogTupleInsert(pg_versioning_gap, newtuple);
		}
		else
			CatalogTupleUpdate(pg_versioning_gap, &tuple->t_self, newtuple);
		heap_freetuple(newtuple);
	}
	systable_endscan(scan);
	table_close(pg_versioning_gap, RowExclusiveLock);
	CommandCounterIncrement();
}

/*
 * SetSystemVersioningSuspended
 *		Set the svsuspended flag of a system-versioned table.
 */
void
SetSystemVersioningSuspended(Oid relid, bool suspended)
{
	Relation	pg_system_versioning;
	HeapTuple	tuple;

	pg_system_versioning = table_open(SystemVersioningRelationId,
									  RowExclusiveLock);

	tuple = SearchSysCacheCopy1(SYSVERRELID, ObjectIdGetDatum(relid));
	if (!HeapTupleIsValid(tuple))
		elog(ERROR, "cache lookup failed for system versioning of relation %u",
			 relid);
	((Form_pg_system_versioning) GETSTRUCT(tuple))->svsuspended = suspended;
	CatalogTupleUpdate(pg_system_versioning, &tuple->t_self, tuple);

	heap_freetuple(tuple);
	table_close(pg_system_versioning, RowExclusiveLock);
}

/*
 * SuspendSystemVersioning
 *		Suspend system versioning, and open a gap in the history.
 */
void
SuspendSystemVersioning(Oid relid, TimestampTz start)
{
	StoreVersioningGap(relid, GetUserNameFromId(GetUserId(), false),
					   start, DT_NOEND, NULL);
	SetSystemVersioningSuspended(relid, true);
}

/*
 * HasOpenVersioningGap
 *		Is there a gap in the history of a table that hasn't ended yet?
 */
bool
HasOpenVersioningGap(Oid relid)
{
	Relation	pg_versioning_gap;
	ScanKeyData key[2];
	SysScanDesc scan;
	bool		result;

	pg_versioning_gap = table_open(VersioningGapRelationId, AccessShareLock);
	ScanKeyInit(&key[0],
				Anum_pg_versioning_gap_vgrelid,
				BTEqualStrategyNumber, F_OIDEQ,
				ObjectIdGetDatum(relid));
	ScanKeyInit(&key[1],
				Anum_pg_versioning_gap_vgend,
				BTEqualStrategyNumber, F_TIMESTAMPTZ_EQ,
				TimestampTzGetDatum(DT_NOEND));
	scan = systable_beginscan(pg_versioning_gap, VersioningGapRelidEndIndexId,
							  true, NULL, 2, key);
	result = HeapTupleIsValid(systable_getnext(scan));
	systable_endscan(scan);
	table_close(pg_versioning_gap, AccessShareLock);

	return result;
}

/*
 * StoreVersioningGap
 *		Add an entry for a gap in the history of a table.
 *
 * "restoredby" is the name of the role that is restoring it, or NULL.
 */
void
StoreVersioningGap(Oid relid, const char *rolename, TimestampTz start,
				   TimestampTz end, const char *restoredby)
{
	Relation	pg_versioning_gap;
	HeapTuple	tuple;
	Datum		values[Natts_pg_versioning_gap];
	bool		nulls[Natts_pg_versioning_gap] = {0};
	NameData	vgrole;
	NameData	vgrestored;

	namestrcpy(&vgrole, rolename);

	pg_versioning_gap = table_open(VersioningGapRelationId, RowExclusiveLock);

	values[Anum_pg_versioning_gap_oid - 1] =
		ObjectIdGetDatum(GetNewOidWithIndex(pg_versioning_gap,
											VersioningGapOidIndexId,
											Anum_pg_versioning_gap_oid));
	values[Anum_pg_versioning_gap_vgrelid - 1] = ObjectIdGetDatum(relid);
	values[Anum_pg_versioning_gap_vgrole - 1] = NameGetDatum(&vgrole);
	values[Anum_pg_versioning_gap_vgstart - 1] = TimestampTzGetDatum(start);
	values[Anum_pg_versioning_gap_vgend - 1] = TimestampTzGetDatum(end);
	if (restoredby)
	{
		namestrcpy(&vgrestored, restoredby);
		values[Anum_pg_versioning_gap_vgrestored - 1] = NameGetDatum(&vgrestored);
	}
	else
		nulls[Anum_pg_versioning_gap_vgrestored - 1] = true;

	tuple = heap_form_tuple(RelationGetDescr(pg_versioning_gap),
							values, nulls);
	CatalogTupleInsert(pg_versioning_gap, tuple);
	heap_freetuple(tuple);

	table_close(pg_versioning_gap, RowExclusiveLock);
}

/*
 * ResumeSystemVersioning
 *		Resume system versioning, and close the gap in the history.
 */
void
ResumeSystemVersioning(Oid relid, TimestampTz end)
{
	Relation	pg_versioning_gap;
	ScanKeyData key[2];
	SysScanDesc scan;
	HeapTuple	tuple;
	Form_pg_versioning_gap gap;

	pg_versioning_gap = table_open(VersioningGapRelationId, RowExclusiveLock);

	ScanKeyInit(&key[0],
				Anum_pg_versioning_gap_vgrelid,
				BTEqualStrategyNumber, F_OIDEQ,
				ObjectIdGetDatum(relid));
	ScanKeyInit(&key[1],
				Anum_pg_versioning_gap_vgend,
				BTEqualStrategyNumber, F_TIMESTAMPTZ_EQ,
				TimestampTzGetDatum(DT_NOEND));
	scan = systable_beginscan(pg_versioning_gap, VersioningGapRelidEndIndexId,
							  true, NULL, 2, key);
	tuple = systable_getnext(scan);
	if (!HeapTupleIsValid(tuple))
		elog(ERROR, "could not find the gap in the history of relation %u",
			 relid);
	tuple = heap_copytuple(tuple);
	systable_endscan(scan);

	gap = (Form_pg_versioning_gap) GETSTRUCT(tuple);
	gap->vgend = Max(end, gap->vgstart);
	CatalogTupleUpdate(pg_versioning_gap, &tuple->t_self, tuple);
	heap_freetuple(tuple);

	table_close(pg_versioning_gap, RowExclusiveLock);

	SetSystemVersioningSuspended(relid, false);
}

/*
 * RemoveVersioningGaps
 *		Remove all entries for gaps in the history of a table.
 */
void
RemoveVersioningGaps(Oid relid)
{
	Relation	pg_versioning_gap;
	ScanKeyData key;
	SysScanDesc scan;
	HeapTuple	tuple;

	pg_versioning_gap = table_open(VersioningGapRelationId, RowExclusiveLock);
	ScanKeyInit(&key,
				Anum_pg_versioning_gap_vgrelid,
				BTEqualStrategyNumber, F_OIDEQ,
				ObjectIdGetDatum(relid));
	scan = systable_beginscan(pg_versioning_gap, VersioningGapRelidEndIndexId,
							  true, NULL, 1, &key);
	while (HeapTupleIsValid(tuple = systable_getnext(scan)))
		CatalogTupleDelete(pg_versioning_gap, &tuple->t_self);
	systable_endscan(scan);
	table_close(pg_versioning_gap, RowExclusiveLock);
}

/*
 * RemoveSystemVersioning
 *		Remove the entry of a system-versioned table.
 *
 * This includes the gaps in its history.  It is up to the caller to reset the
 * flags of the two tables, unless they are dropped as well.
 */
void
RemoveSystemVersioning(Oid relid)
{
	Relation	pg_system_versioning;
	HeapTuple	tuple;

	RemoveVersioningGaps(relid);

	pg_system_versioning = table_open(SystemVersioningRelationId,
									  RowExclusiveLock);

	tuple = SearchSysCache1(SYSVERRELID, ObjectIdGetDatum(relid));
	if (!HeapTupleIsValid(tuple))
		elog(ERROR, "cache lookup failed for system versioning of relation %u",
			 relid);
	CatalogTupleDelete(pg_system_versioning, &tuple->t_self);

	ReleaseSysCache(tuple);
	table_close(pg_system_versioning, RowExclusiveLock);
}

/*
 * GetSystemVersioning
 *		Look up the entry of a system-versioned table.
 *
 * Returns false if the table isn't system-versioned.
 */
bool
GetSystemVersioning(Oid relid, FormData_pg_system_versioning *versioning)
{
	HeapTuple	tuple;

	/* A partition shares the history of the topmost table */
	if (get_rel_relispartition(relid))
		relid = llast_oid(get_partition_ancestors(relid));

	tuple = SearchSysCache1(SYSVERRELID, ObjectIdGetDatum(relid));
	if (!HeapTupleIsValid(tuple))
		return false;
	memcpy(versioning, GETSTRUCT(tuple), sizeof(FormData_pg_system_versioning));
	ReleaseSysCache(tuple);

	return true;
}

/*
 * GetHistoryTable
 *		Return the history table of a table, or InvalidOid if there is none.
 */
Oid
GetHistoryTable(Oid relid)
{
	FormData_pg_system_versioning versioning;

	if (!GetSystemVersioning(relid, &versioning))
		return InvalidOid;
	return versioning.svhistrelid;
}

/*
 * HistoryHasGapAfter
 *		Was system versioning of the table suspended at some time after t?
 */
bool
HistoryHasGapAfter(Oid relid, TimestampTz t)
{
	Relation	pg_versioning_gap;
	ScanKeyData key[2];
	SysScanDesc scan;
	bool		result;

	/* A partition shares the history of the topmost table */
	if (get_rel_relispartition(relid))
		relid = llast_oid(get_partition_ancestors(relid));

	pg_versioning_gap = table_open(VersioningGapRelationId, AccessShareLock);
	ScanKeyInit(&key[0],
				Anum_pg_versioning_gap_vgrelid,
				BTEqualStrategyNumber, F_OIDEQ,
				ObjectIdGetDatum(relid));
	ScanKeyInit(&key[1],
				Anum_pg_versioning_gap_vgend,
				BTGreaterStrategyNumber, F_TIMESTAMPTZ_GT,
				TimestampTzGetDatum(t));
	scan = systable_beginscan(pg_versioning_gap,
							  VersioningGapRelidEndIndexId, true,
							  NULL, 2, key);
	result = HeapTupleIsValid(systable_getnext(scan));
	systable_endscan(scan);
	table_close(pg_versioning_gap, AccessShareLock);

	return result;
}

/*
 * InvalidateHistoryRelcache
 *		Invalidate plans that read the history of the table, if it has one.
 *
 * To be called when something changes that also affects the history, but isn't
 * stored for it, such as the policies.
 */
void
InvalidateHistoryRelcache(Oid relid)
{
	HeapTuple	tuple;

	tuple = SearchSysCache1(SYSVERRELID, ObjectIdGetDatum(relid));
	if (HeapTupleIsValid(tuple))
	{
		CacheInvalidateRelcacheByRelid(((Form_pg_system_versioning) GETSTRUCT(tuple))->svhistrelid);
		ReleaseSysCache(tuple);
	}
}

/*
 * LockTableOfHistory
 *		Lock the table that a history table belongs to, if it is one.
 *
 * Whoever reads a history table directly has to do this before looking at the
 * policies for row-level security, which are those of the table, and keep the
 * lock.  Otherwise these could change after that, but before the snapshot is
 * taken that decides which rows are visible.
 */
void
LockTableOfHistory(Oid histrelid)
{
	Oid			relid;

	if (get_rel_versioning(histrelid) != RELVERSIONING_HISTORY)
		return;

	relid = GetSystemVersionedTable(histrelid);
	if (OidIsValid(relid))
		LockRelationOid(relid, AccessShareLock);
}

/*
 * GetSystemVersionedTable
 *		Return the system-versioned table that a history table belongs to, or
 *		InvalidOid if there is none.
 *
 * "histrelid" can also be a partition of the history table.
 */
Oid
GetSystemVersionedTable(Oid histrelid)
{
	HeapTuple	tuple;
	Oid			result;

	if (get_rel_relispartition(histrelid))
	{
		List	   *ancestors = get_partition_ancestors(histrelid);

		if (ancestors != NIL)
			histrelid = llast_oid(ancestors);
	}

	tuple = SearchSysCache1(SYSVERHISTRELID, ObjectIdGetDatum(histrelid));
	if (!HeapTupleIsValid(tuple))
		return InvalidOid;
	result = ((Form_pg_system_versioning) GETSTRUCT(tuple))->svrelid;
	ReleaseSysCache(tuple);

	return result;
}
