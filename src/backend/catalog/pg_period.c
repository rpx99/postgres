/*-------------------------------------------------------------------------
 *
 * pg_period.c
 *	  routines to support manipulation of the pg_period relation
 *
 * A period (PERIOD FOR name (start, end)) consists of two ordinary columns
 * and a hidden, stored generated range column that has the period's name.
 * The range column is what makes a period usable wherever a range column is:
 * in WITHOUT OVERLAPS and PERIOD constraints, in exclusion constraints, in
 * FOR PORTION OF and in expressions.
 *
 * The system-time period (PERIOD FOR SYSTEM_TIME (start, end)) consists of
 * two generated columns only.  See execVersioning.c for what they are for.
 *
 * Portions Copyright (c) 1996-2026, PostgreSQL Global Development Group
 * Portions Copyright (c) 1994, Regents of the University of California
 *
 *
 * IDENTIFICATION
 *	  src/backend/catalog/pg_period.c
 *
 *-------------------------------------------------------------------------
 */
#include "postgres.h"

#include "access/htup_details.h"
#include "access/table.h"
#include "catalog/catalog.h"
#include "catalog/dependency.h"
#include "catalog/indexing.h"
#include "catalog/objectaccess.h"
#include "catalog/pg_class.h"
#include "catalog/pg_constraint.h"
#include "catalog/pg_period.h"
#include "catalog/pg_system_versioning.h"
#include "catalog/pg_type.h"
#include "commands/defrem.h"
#include "utils/builtins.h"
#include "utils/catcache.h"
#include "utils/rel.h"
#include "utils/syscache.h"


/*
 * StorePeriod
 *		Create the pg_period entry of a period.
 *
 * The columns and the CHECK constraint must exist already.  A system-time
 * period has neither a range column nor a CHECK constraint.  Returns the OID
 * of the new entry.
 */
Oid
StorePeriod(Relation rel, const char *pername, char pertype,
			AttrNumber startattnum, AttrNumber endattnum,
			AttrNumber rangeattnum, Oid rngtypid, Oid checkoid)
{
	Relation	pg_period;
	HeapTuple	tuple;
	Datum		values[Natts_pg_period];
	bool		nulls[Natts_pg_period] = {0};
	NameData	pername_data;
	Oid			periodId;
	ObjectAddress myself,
				referenced;

	pg_period = table_open(PeriodRelationId, RowExclusiveLock);

	periodId = GetNewOidWithIndex(pg_period, PeriodObjectIndexId,
								  Anum_pg_period_oid);
	namestrcpy(&pername_data, pername);

	values[Anum_pg_period_oid - 1] = ObjectIdGetDatum(periodId);
	values[Anum_pg_period_perrelid - 1] = ObjectIdGetDatum(RelationGetRelid(rel));
	values[Anum_pg_period_pername - 1] = NameGetDatum(&pername_data);
	values[Anum_pg_period_pertype - 1] = CharGetDatum(pertype);
	values[Anum_pg_period_perstart - 1] = Int16GetDatum(startattnum);
	values[Anum_pg_period_perend - 1] = Int16GetDatum(endattnum);
	values[Anum_pg_period_perrange - 1] = Int16GetDatum(rangeattnum);
	values[Anum_pg_period_perrngtype - 1] = ObjectIdGetDatum(rngtypid);
	values[Anum_pg_period_percheck - 1] = ObjectIdGetDatum(checkoid);

	tuple = heap_form_tuple(RelationGetDescr(pg_period), values, nulls);
	CatalogTupleInsert(pg_period, tuple);
	heap_freetuple(tuple);

	ObjectAddressSet(myself, PeriodRelationId, periodId);
	if (pertype == PERIOD_SYSTEM)
	{
		/* The period goes away together with any of its columns */
		ObjectAddressSubSet(referenced, RelationRelationId,
							RelationGetRelid(rel), startattnum);
		recordDependencyOn(&myself, &referenced, DEPENDENCY_AUTO);
		ObjectAddressSubSet(referenced, RelationRelationId,
							RelationGetRelid(rel), endattnum);
		recordDependencyOn(&myself, &referenced, DEPENDENCY_AUTO);
	}
	else
	{
		/*
		 * The period goes away together with its hidden column.  That column
		 * in turn depends on the start and end columns through its generation
		 * expression, so there is no need to depend on them here.
		 */
		ObjectAddressSubSet(referenced, RelationRelationId,
							RelationGetRelid(rel), rangeattnum);
		recordDependencyOn(&myself, &referenced, DEPENDENCY_AUTO);

		/* The CHECK constraint is part of the period */
		ObjectAddressSet(referenced, ConstraintRelationId, checkoid);
		recordDependencyOn(&referenced, &myself, DEPENDENCY_INTERNAL);
	}

	InvokeObjectPostCreateHook(PeriodRelationId, periodId, 0);

	table_close(pg_period, RowExclusiveLock);

	return periodId;
}

/*
 * RemovePeriodById
 *		Guts of period deletion.
 */
void
RemovePeriodById(Oid periodId)
{
	Relation	pg_period;
	HeapTuple	tuple;

	pg_period = table_open(PeriodRelationId, RowExclusiveLock);

	tuple = SearchSysCache1(PERIODOID, ObjectIdGetDatum(periodId));
	if (!HeapTupleIsValid(tuple))
		elog(ERROR, "cache lookup failed for period %u", periodId);

	/* Usually DROP SYSTEM VERSIONING did that; see also historycmds.c */
	if (((Form_pg_period) GETSTRUCT(tuple))->pertype == PERIOD_SYSTEM)
		RemoveVersioningGaps(((Form_pg_period) GETSTRUCT(tuple))->perrelid);

	CatalogTupleDelete(pg_period, &tuple->t_self);

	ReleaseSysCache(tuple);
	table_close(pg_period, RowExclusiveLock);
}

/*
 * RenamePeriod
 *		Rename a period along with its CHECK constraint.
 *
 * The caller has renamed the hidden range column.  The name of the CHECK
 * constraint always follows from the name of the period, so that the
 * constraints of parent and child tables match.
 */
void
RenamePeriod(Oid relid, const char *oldname, const char *newname)
{
	Relation	pg_period;
	HeapTuple	tuple;
	Form_pg_period perform;

	pg_period = table_open(PeriodRelationId, RowExclusiveLock);

	tuple = SearchSysCacheCopy2(PERIODRELNAME,
								ObjectIdGetDatum(relid),
								CStringGetDatum(oldname));
	if (!HeapTupleIsValid(tuple))
		elog(ERROR, "cache lookup failed for period \"%s\" of relation %u",
			 oldname, relid);
	perform = (Form_pg_period) GETSTRUCT(tuple);

	namestrcpy(&perform->pername, newname);
	CatalogTupleUpdate(pg_period, &tuple->t_self, tuple);

	RenameConstraintById(perform->percheck, MakePeriodCheckName(newname));

	InvokeObjectPostAlterHook(PeriodRelationId, perform->oid, 0);

	heap_freetuple(tuple);
	table_close(pg_period, RowExclusiveLock);
}

/*
 * GetPeriodOfType
 *		Common guts of GetApplicationPeriod and GetSystemPeriod.
 */
static bool
GetPeriodOfType(Oid relid, char pertype, FormData_pg_period *period)
{
	CatCList   *list;
	bool		found = false;

	list = SearchSysCacheList1(PERIODRELNAME, ObjectIdGetDatum(relid));
	for (int i = 0; i < list->n_members; i++)
	{
		Form_pg_period perform = (Form_pg_period) GETSTRUCT(&list->members[i]->tuple);

		if (perform->pertype == pertype)
		{
			if (period)
				memcpy(period, perform, sizeof(FormData_pg_period));
			found = true;
			break;
		}
	}
	ReleaseCatCacheList(list);

	return found;
}

/*
 * GetApplicationPeriod
 *		Look up the application-time period of a table.
 *
 * Returns false if there is none.  There can be at most one.  "period" can be
 * NULL if the caller only wants to know whether there is a period.
 */
bool
GetApplicationPeriod(Oid relid, FormData_pg_period *period)
{
	return GetPeriodOfType(relid, PERIOD_APPLICATION, period);
}

/*
 * GetSystemPeriod
 *		Look up the system-time period of a table, like GetApplicationPeriod.
 */
bool
GetSystemPeriod(Oid relid, FormData_pg_period *period)
{
	return GetPeriodOfType(relid, PERIOD_SYSTEM, period);
}

/*
 * GetPeriodUsingColumn
 *		Look up the period that a column belongs to, as its start, end or
 *		hidden range column.
 *
 * Returns false if there is none.
 */
bool
GetPeriodUsingColumn(Oid relid, AttrNumber attnum, FormData_pg_period *period)
{
	FormData_pg_period perform;

	Assert(attnum > 0);

	if ((GetApplicationPeriod(relid, &perform) &&
		 (perform.perstart == attnum ||
		  perform.perend == attnum ||
		  perform.perrange == attnum)) ||
		(GetSystemPeriod(relid, &perform) &&
		 (perform.perstart == attnum ||
		  perform.perend == attnum)))
	{
		if (period)
			*period = perform;
		return true;
	}
	return false;
}

/*
 * IsSystemTimeColumn
 *		Is this the start or end column of the system-time period of a table?
 */
bool
IsSystemTimeColumn(Relation rel, AttrNumber attnum)
{
	char		generated = TupleDescAttr(RelationGetDescr(rel), attnum - 1)->attgenerated;
	FormData_pg_period period;

	if (generated == ATTRIBUTE_GENERATED_ROW_START)
		return true;
	return generated == ATTRIBUTE_GENERATED_VIRTUAL &&
		GetSystemPeriod(RelationGetRelid(rel), &period) &&
		period.perend == attnum;
}

/*
 * IsSystemTimeOrRecordedColumn
 *		Is this a column for system time, or one that records who has changed
 *		the row, or how?
 *
 * Whoever may give the system time of a row can give these values, too.
 */
bool
IsSystemTimeOrRecordedColumn(Relation rel, AttrNumber attnum)
{
	char		generated = TupleDescAttr(RelationGetDescr(rel), attnum - 1)->attgenerated;

	return ATTRIBUTE_GENERATED_IS_RECORDED(generated) ||
		IsSystemTimeColumn(rel, attnum);
}

/*
 * IsPeriodColumn
 *		Is this a generated column that belongs to a period?
 *
 * That's either a column for system time, or the hidden range column of an
 * application-time period.
 */
bool
IsPeriodColumn(Relation rel, AttrNumber attnum)
{
	char		generated = TupleDescAttr(RelationGetDescr(rel), attnum - 1)->attgenerated;
	FormData_pg_period period;

	if (generated == ATTRIBUTE_GENERATED_STORED)
		return GetApplicationPeriod(RelationGetRelid(rel), &period) &&
			period.perrange == attnum;
	return generated && IsSystemTimeColumn(rel, attnum);
}

/*
 * GetPeriodRangeType
 *		Return the range type for a period whose columns have the given type,
 *		or InvalidOid if the type isn't supported.
 */
Oid
GetPeriodRangeType(Oid boundtype)
{
	switch (boundtype)
	{
		case DATEOID:
			return DATERANGEOID;
		case TIMESTAMPOID:
			return TSRANGEOID;
		case TIMESTAMPTZOID:
			return TSTZRANGEOID;
		default:
			return InvalidOid;
	}
}

/*
 * MakePeriodCheckName
 *		Return the name of the CHECK constraint of the given period.
 */
char *
MakePeriodCheckName(const char *pername)
{
	return makeObjectName(pername, NULL, "check");
}

/*
 * GetPeriodRelation
 *		Return the table that a period belongs to.
 *
 * Returns InvalidOid if there is no such period.
 */
Oid
GetPeriodRelation(Oid periodId)
{
	Oid			result = InvalidOid;
	HeapTuple	tuple;

	tuple = SearchSysCache1(PERIODOID, ObjectIdGetDatum(periodId));
	if (HeapTupleIsValid(tuple))
	{
		result = ((Form_pg_period) GETSTRUCT(tuple))->perrelid;
		ReleaseSysCache(tuple);
	}

	return result;
}
