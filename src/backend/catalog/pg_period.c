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
#include "catalog/pg_type.h"
#include "commands/defrem.h"
#include "utils/builtins.h"
#include "utils/catcache.h"
#include "utils/rel.h"
#include "utils/syscache.h"


/*
 * StorePeriod
 *		Create the pg_period entry of an application-time period.
 *
 * The columns and the CHECK constraint must exist already.  Returns the OID
 * of the new entry.
 */
Oid
StorePeriod(Relation rel, const char *pername,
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
	values[Anum_pg_period_pertype - 1] = CharGetDatum(PERIOD_APPLICATION);
	values[Anum_pg_period_perstart - 1] = Int16GetDatum(startattnum);
	values[Anum_pg_period_perend - 1] = Int16GetDatum(endattnum);
	values[Anum_pg_period_perrange - 1] = Int16GetDatum(rangeattnum);
	values[Anum_pg_period_perrngtype - 1] = ObjectIdGetDatum(rngtypid);
	values[Anum_pg_period_percheck - 1] = ObjectIdGetDatum(checkoid);

	tuple = heap_form_tuple(RelationGetDescr(pg_period), values, nulls);
	CatalogTupleInsert(pg_period, tuple);
	heap_freetuple(tuple);

	/*
	 * The period goes away together with its hidden column.  That column in
	 * turn depends on the start and end columns through its generation
	 * expression, so there is no need to depend on them here.
	 */
	ObjectAddressSet(myself, PeriodRelationId, periodId);
	ObjectAddressSubSet(referenced, RelationRelationId,
						RelationGetRelid(rel), rangeattnum);
	recordDependencyOn(&myself, &referenced, DEPENDENCY_AUTO);

	/* The CHECK constraint is part of the period */
	ObjectAddressSet(referenced, ConstraintRelationId, checkoid);
	recordDependencyOn(&referenced, &myself, DEPENDENCY_INTERNAL);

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
 * GetApplicationPeriod
 *		Look up the application-time period of a table.
 *
 * Returns false if there is none.  There can be at most one.  "period" can be
 * NULL if the caller only wants to know whether there is a period.
 */
bool
GetApplicationPeriod(Oid relid, FormData_pg_period *period)
{
	CatCList   *list;
	bool		found = false;

	list = SearchSysCacheList1(PERIODRELNAME, ObjectIdGetDatum(relid));
	for (int i = 0; i < list->n_members; i++)
	{
		Form_pg_period perform = (Form_pg_period) GETSTRUCT(&list->members[i]->tuple);

		if (perform->pertype == PERIOD_APPLICATION)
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

	if (!GetApplicationPeriod(relid, &perform))
		return false;
	if (perform.perstart != attnum &&
		perform.perend != attnum &&
		perform.perrange != attnum)
		return false;
	if (period)
		*period = perform;
	return true;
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
 * GetPeriodColumnAddress
 *		Return the address of the hidden range column of a period.
 *
 * Returns InvalidObjectAddress if there is no such period.
 */
ObjectAddress
GetPeriodColumnAddress(Oid periodId)
{
	ObjectAddress result = InvalidObjectAddress;
	HeapTuple	tuple;

	tuple = SearchSysCache1(PERIODOID, ObjectIdGetDatum(periodId));
	if (HeapTupleIsValid(tuple))
	{
		Form_pg_period perform = (Form_pg_period) GETSTRUCT(tuple);

		ObjectAddressSubSet(result, RelationRelationId,
							perform->perrelid, perform->perrange);
		ReleaseSysCache(tuple);
	}

	return result;
}
