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

#include "access/htup_details.h"
#include "access/table.h"
#include "catalog/indexing.h"
#include "catalog/partition.h"
#include "catalog/pg_class.h"
#include "catalog/pg_system_versioning.h"
#include "utils/lsyscache.h"
#include "utils/rel.h"
#include "utils/syscache.h"
#include "utils/timestamp.h"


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
 * StoreSystemVersioning
 *		Make a table system-versioned, using the given history table.
 */
void
StoreSystemVersioning(Oid relid, Oid histrelid, char conflict,
					  TimestampTz since)
{
	Relation	pg_system_versioning;
	HeapTuple	tuple;
	Datum		values[Natts_pg_system_versioning];
	bool		nulls[Natts_pg_system_versioning] = {0};

	pg_system_versioning = table_open(SystemVersioningRelationId,
									  RowExclusiveLock);

	values[Anum_pg_system_versioning_svrelid - 1] = ObjectIdGetDatum(relid);
	values[Anum_pg_system_versioning_svhistrelid - 1] = ObjectIdGetDatum(histrelid);
	values[Anum_pg_system_versioning_svconflict - 1] = CharGetDatum(conflict);
	values[Anum_pg_system_versioning_svsince - 1] = TimestampTzGetDatum(since);

	tuple = heap_form_tuple(RelationGetDescr(pg_system_versioning),
							values, nulls);
	CatalogTupleInsert(pg_system_versioning, tuple);
	heap_freetuple(tuple);

	table_close(pg_system_versioning, RowExclusiveLock);

	SetRelationVersioning(relid, RELVERSIONING_CURRENT);
	SetRelationVersioning(histrelid, RELVERSIONING_HISTORY);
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
 * RemoveSystemVersioning
 *		Remove the entry of a system-versioned table.
 *
 * It is up to the caller to reset the flags of the two tables, unless they
 * are dropped as well.
 */
void
RemoveSystemVersioning(Oid relid)
{
	Relation	pg_system_versioning;
	HeapTuple	tuple;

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
 * GetSystemVersionedTable
 *		Return the system-versioned table that a history table belongs to, or
 *		InvalidOid if there is none.
 */
Oid
GetSystemVersionedTable(Oid histrelid)
{
	HeapTuple	tuple;
	Oid			result;

	tuple = SearchSysCache1(SYSVERHISTRELID, ObjectIdGetDatum(histrelid));
	if (!HeapTupleIsValid(tuple))
		return InvalidOid;
	result = ((Form_pg_system_versioning) GETSTRUCT(tuple))->svrelid;
	ReleaseSysCache(tuple);

	return result;
}
