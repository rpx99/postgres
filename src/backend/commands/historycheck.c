/*-------------------------------------------------------------------------
 *
 * historycheck.c
 *	  check that a system-versioned table and its history fit together
 *
 * What system versioning writes is right by construction.  But rows can also
 * come from elsewhere: from a dump, from a table that was maintained by
 * triggers, or from another server.  Then this has to be true:
 *
 * - System time starts before it ends, and doesn't extend into the future.
 * - If the table has an application-time period, that isn't empty, and the
 *	 range column matches it.
 * - At any system time, no two rows have the same key.  If the key is WITHOUT
 *	 OVERLAPS, that means that no two rows with equal scalar columns have
 *	 overlapping ranges.
 *
 * The last point is checked by reading all versions, ordered by the key and
 * the start of system time, while keeping those that haven't ended yet.  So it
 * takes one sort per key, and doesn't depend on indexes.
 *
 * Portions Copyright (c) 1996-2026, PostgreSQL Global Development Group
 * Portions Copyright (c) 1994, Regents of the University of California
 *
 * IDENTIFICATION
 *	  src/backend/commands/historycheck.c
 *
 *-------------------------------------------------------------------------
 */
#include "postgres.h"

#include "access/genam.h"
#include "access/htup_details.h"
#include "access/table.h"
#include "access/tableam.h"
#include "catalog/index.h"
#include "catalog/namespace.h"
#include "catalog/partition.h"
#include "catalog/pg_inherits.h"
#include "catalog/pg_period.h"
#include "catalog/pg_system_versioning.h"
#include "commands/historycmds.h"
#include "commands/historymaint.h"
#include "executor/execVersioning.h"
#include "executor/executor.h"
#include "executor/spi.h"
#include "funcapi.h"
#include "miscadmin.h"
#include "rewrite/rewritePeriod.h"
#include "utils/acl.h"
#include "utils/builtins.h"
#include "utils/datum.h"
#include "utils/fmgroids.h"
#include "utils/guc.h"
#include "utils/lsyscache.h"
#include "utils/memutils.h"
#include "utils/partcache.h"
#include "utils/rel.h"
#include "utils/ruleutils.h"
#include "utils/snapmgr.h"
#include "utils/timestamp.h"
#include "utils/tuplestore.h"

/* Rows to fetch at a time */
#define CHECK_FETCH_SIZE	1000

typedef struct HistoryCheck
{
	Relation	rel;
	Relation	histrel;
	ReturnSetInfo *rsinfo;		/* where to put problems; NULL to raise an
								 * error for the first one */
	bool		quiet;			/* neither of that, just set "found" */
	bool		found;			/* found a problem? */
	bool		extrarow;		/* does the history have rows for deletions? */
	char	   *relname;		/* names for use in queries */
	char	   *histname;
	const char *startcol;
	const char *endcol;
	Oid			save_userid;	/* see StartChecks() */
	int			save_sec_context;
	int			save_nestlevel;
} HistoryCheck;

/* A version of a row that hasn't ended yet, see CheckKey() */
typedef struct OpenVersion
{
	Oid			relid;
	ItemPointerData tid;
	TimestampTz start;
	TimestampTz end;
	Datum		range;
} OpenVersion;

static void StartChecks(HistoryCheck *check);
static void FinishChecks(HistoryCheck *check);
static void RunChecks(HistoryCheck *check, bool keys);
static bool IsHistoryEmpty(Relation histrel);
static bool NeedsKeyCheck(Relation index);
static void CheckRows(HistoryCheck *check, const char *problem,
					  const char *relname, const char *condition);
static void CheckKey(HistoryCheck *check, Relation rel, Relation index);
static void ReportProblem(HistoryCheck *check, const char *problem,
						  Oid relid, ItemPointer tid,
						  Oid otherrelid, ItemPointer othertid);

/*
 * CheckSystemVersioning
 *		Raise an error unless a table and its history fit together.
 *
 * Nobody else may be able to change them in the meantime.  If "keys" is false,
 * don't look for rows with the same key at the same time.  "extrarow" tells
 * whether the table has ON DELETE ADD EXTRA ROW.
 */
void
CheckSystemVersioning(Oid relid, Oid histrelid, bool keys, bool extrarow)
{
	HistoryCheck check = {0};

	check.extrarow = extrarow;
	check.rel = table_open(relid, AccessShareLock);
	check.histrel = table_open(histrelid, AccessShareLock);
	StartChecks(&check);
	RunChecks(&check, keys);
	FinishChecks(&check);
	table_close(check.histrel, NoLock);
	table_close(check.rel, NoLock);
}

/*
 * HistoryMatchesKey
 *		Do the versions of all rows of a table satisfy the constraint that the
 *		given index enforces for the current ones?
 */
bool
HistoryMatchesKey(Relation rel, Oid histrelid, Oid indexoid)
{
	HistoryCheck check = {0};
	Relation	index = index_open(indexoid, AccessShareLock);

	if (IndexHasHistoryKey(index))
	{
		FormData_pg_system_versioning versioning;

		if (!GetSystemVersioning(RelationGetRelid(rel), &versioning))
			elog(ERROR, "cache lookup failed for system versioning of relation %u",
				 RelationGetRelid(rel));
		check.extrarow = versioning.svextrarow;

		/* StartChecks() doesn't care whether it's only a partition */
		check.rel = rel;
		check.histrel = table_open(histrelid, AccessShareLock);
		check.quiet = true;
		if (!IsHistoryEmpty(check.histrel))
		{
			StartChecks(&check);
			CheckKey(&check, rel, index);
			FinishChecks(&check);
		}
		table_close(check.histrel, NoLock);
	}
	index_close(index, NoLock);

	return !check.found;
}

/*
 * InvalidHistoryKeys
 *		Return the unique indexes of a table that don't enforce their keys, but
 *		would have to look at the history if they did.
 *
 * They are left behind by a failed CREATE INDEX CONCURRENTLY.  Whoever makes
 * them valid must call CheckNewHistoryKey() then.
 */
List *
InvalidHistoryKeys(Relation rel)
{
	List	   *result = NIL;

	if (rel->rd_rel->relversioning != RELVERSIONING_CURRENT)
		return NIL;

	foreach_oid(indexoid, RelationGetIndexList(rel))
	{
		Relation	index;

		if (get_index_isvalid(indexoid))
			continue;
		index = index_open(indexoid, AccessShareLock);
		if (IndexHasHistoryKey(index))
			result = lappend_oid(result, indexoid);
		index_close(index, NoLock);
	}

	return result;
}

/*
 * CheckNewHistoryKey
 *		Check the old versions of rows when a unique index becomes valid.
 *
 * Those who write to the table must have started to use the index before, with
 * all of their transactions, so that they look for conflicts with the history
 * on their own.  We find what was there earlier.
 */
void
CheckNewHistoryKey(Oid indexoid)
{
	Oid			relid = IndexGetRelation(indexoid, true);
	Relation	rel;
	FormData_pg_system_versioning versioning;

	if (!OidIsValid(relid))
		return;					/* there was nothing to reindex */
	rel = table_open(relid, AccessShareLock);

	if (rel->rd_rel->relversioning == RELVERSIONING_CURRENT &&
		GetSystemVersioning(relid, &versioning) &&
		versioning.svvalid &&
		!HistoryMatchesKey(rel, versioning.svhistrelid, indexoid))
		SetSystemVersioningNotValid(versioning.svrelid);
	table_close(rel, NoLock);
}

/*
 * NeedsKeyCheck
 *		Does the history have to satisfy the constraint of this index?
 *
 * An invalid one doesn't enforce anything.  It's enough to check an index of a
 * partitioned table once, not again for each partition.
 */
static bool
NeedsKeyCheck(Relation index)
{
	if (!index->rd_index->indisvalid || !IndexHasHistoryKey(index))
		return false;

	return !index->rd_rel->relispartition ||
		!get_index_isvalid(get_partition_parent(RelationGetRelid(index), false));
}

/*
 * HistorySatisfiesKeys
 *		Do the versions of all rows of a table satisfy all constraints that the
 *		indexes of this table enforce?
 */
bool
HistorySatisfiesKeys(Relation rel, Oid histrelid)
{
	bool		result = true;

	foreach_oid(indexoid, RelationGetIndexList(rel))
	{
		Relation	index = index_open(indexoid, AccessShareLock);
		bool		needed = NeedsKeyCheck(index);

		index_close(index, NoLock);
		if (needed && !HistoryMatchesKey(rel, histrelid, indexoid))
		{
			result = false;
			break;
		}
	}

	return result;
}

/*
 * IsHistoryEmpty
 *		Is there nothing to compare?  Dead rows don't matter.
 */
static bool
IsHistoryEmpty(Relation histrel)
{
	bool		result = true;

	if (histrel->rd_rel->relkind != RELKIND_PARTITIONED_TABLE)
		return HistoryTableIsEmpty(histrel);

	foreach_oid(partrelid, find_all_inheritors(RelationGetRelid(histrel),
											   AccessShareLock, NULL))
	{
		Relation	partrel;

		if (partrelid == RelationGetRelid(histrel))
			continue;
		partrel = table_open(partrelid, NoLock);
		result = HistoryTableIsEmpty(partrel);
		table_close(partrel, NoLock);
		if (!result)
			break;
	}

	return result;
}

/*
 * pg_check_versioning(table)
 *		Return the problems that CheckSystemVersioning() would complain about.
 */
Datum
pg_check_versioning(PG_FUNCTION_ARGS)
{
	Oid			relid = PG_GETARG_OID(0);
	HistoryCheck check = {0};
	FormData_pg_system_versioning versioning;
	AclResult	aclresult;

	check.rel = table_open(relid, AccessShareLock);
	if (!GetSystemVersioning(relid, &versioning))
		ereport(ERROR,
				(errcode(ERRCODE_WRONG_OBJECT_TYPE),
				 errmsg("table \"%s\" does not have system versioning",
						RelationGetRelationName(check.rel))));
	if (versioning.svrelid != relid)
		ereport(ERROR,
				(errcode(ERRCODE_WRONG_OBJECT_TYPE),
				 errmsg("cannot check the history of partition \"%s\" alone",
						RelationGetRelationName(check.rel)),
				 errhint("Check the partitioned table \"%s\" instead.",
						 get_rel_name(versioning.svrelid))));
	aclresult = pg_class_aclcheck(relid, GetUserId(), ACL_MAINTAIN);
	if (aclresult != ACLCHECK_OK)
		aclcheck_error(aclresult, get_relkind_objtype(check.rel->rd_rel->relkind),
					   RelationGetRelationName(check.rel));

	InitMaterializedSRF(fcinfo, 0);
	check.rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
	check.extrarow = versioning.svextrarow;
	check.histrel = table_open(versioning.svhistrelid, AccessShareLock);
	StartChecks(&check);
	RunChecks(&check, true);
	FinishChecks(&check);
	table_close(check.histrel, NoLock);
	table_close(check.rel, NoLock);

	return (Datum) 0;
}

/*
 * StartChecks
 *		Prepare for running queries.
 */
static void
StartChecks(HistoryCheck *check)
{
	Relation	rel = check->rel;
	Oid			relid = RelationGetRelid(rel);
	FormData_pg_period period;
	char		workmembuf[32];

	if (!GetSystemPeriod(relid, &period))
		elog(ERROR, "cache lookup failed for system-time period of relation %u",
			 relid);
	check->relname = quote_qualified_identifier(get_namespace_name(RelationGetNamespace(rel)),
												RelationGetRelationName(rel));
	if (rel->rd_rel->relkind != RELKIND_PARTITIONED_TABLE)
		check->relname = psprintf("ONLY %s", check->relname);
	check->histname = quote_qualified_identifier(get_namespace_name(RelationGetNamespace(check->histrel)),
												 RelationGetRelationName(check->histrel));
	if (check->histrel->rd_rel->relkind != RELKIND_PARTITIONED_TABLE)
		check->histname = psprintf("ONLY %s", check->histname);
	check->startcol = quote_identifier(get_attname(relid, period.perstart, false));
	check->endcol = quote_identifier(get_attname(relid, period.perend, false));

	/*
	 * The operators of the key columns can be anybody's, so run the queries
	 * as the owner of the table, like any other maintenance command.
	 */
	GetUserIdAndSecContext(&check->save_userid, &check->save_sec_context);
	SetUserIdAndSecContext(rel->rd_rel->relowner,
						   check->save_sec_context | SECURITY_RESTRICTED_OPERATION |
						   SECURITY_NOFORCE_RLS);
	check->save_nestlevel = NewGUCNestLevel();
	RestrictSearchPath();
	RestrictPeriodDefaults();
	snprintf(workmembuf, sizeof(workmembuf), "%d", maintenance_work_mem);
	(void) set_config_option("work_mem", workmembuf,
							 PGC_USERSET, PGC_S_SESSION,
							 GUC_ACTION_SAVE, true, 0, false);

	/* We want to see what others have committed before we got our locks */
	PushActiveSnapshot(GetLatestSnapshot());
	SPI_connect();
}

/*
 * FinishChecks
 *		Undo what StartChecks() has done.
 */
static void
FinishChecks(HistoryCheck *check)
{
	if (SPI_finish() != SPI_OK_FINISH)
		elog(ERROR, "SPI_finish failed");
	PopActiveSnapshot();

	AtEOXact_GUC(false, check->save_nestlevel);
	SetUserIdAndSecContext(check->save_userid, check->save_sec_context);
}

/*
 * RunChecks
 *		Do all the checks, those of the keys only if "keys" is true.
 */
static void
RunChecks(HistoryCheck *check, bool keys)
{
	Relation	rel = check->rel;
	Oid			relid = RelationGetRelid(rel);
	FormData_pg_period period;
	StringInfoData cond;

	/* A row for a deletion starts and ends at the same time */
	initStringInfo(&cond);
	appendStringInfo(&cond, "%s %s %s", check->startcol,
					 check->extrarow ? ">" : ">=", check->endcol);
	CheckRows(check, "start of system time is not less than its end",
			  check->histname, cond.data);

	/* Only such a row has the operation for a deletion */
	for (int i = 0; i < RelationGetDescr(rel)->natts; i++)
	{
		Form_pg_attribute att = TupleDescAttr(RelationGetDescr(rel), i);
		const char *name = quote_identifier(NameStr(att->attname));

		if (att->attisdropped ||
			att->attgenerated != ATTRIBUTE_GENERATED_OPERATION)
			continue;
		resetStringInfo(&cond);
		appendStringInfo(&cond, "(%s = %s) <> "
						 "(%s IS NOT NULL AND %s::pg_catalog.text OPERATOR(pg_catalog.=) '%c' COLLATE pg_catalog.\"C\")",
						 check->startcol, check->endcol,
						 name, name, CHANGE_OPERATION_DELETE);
		CheckRows(check, "operation does not match system time",
				  check->histname, cond.data);
		resetStringInfo(&cond);
		appendStringInfo(&cond, "%s::pg_catalog.text OPERATOR(pg_catalog.=) '%c' COLLATE pg_catalog.\"C\"",
						 name, CHANGE_OPERATION_DELETE);
		CheckRows(check, "operation does not match system time",
				  check->relname, cond.data);

		/* There are no others.  Null is possible if the column was added later */
		resetStringInfo(&cond);
		appendStringInfo(&cond, "%s::pg_catalog.text COLLATE pg_catalog.\"C\" OPERATOR(pg_catalog.<>) ALL "
						 "(ARRAY['%c', '%c', '%c']::pg_catalog.text[])",
						 name, CHANGE_OPERATION_INSERT, CHANGE_OPERATION_UPDATE,
						 CHANGE_OPERATION_DELETE);
		CheckRows(check, "invalid operation", check->histname, cond.data);
		CheckRows(check, "invalid operation", check->relname, cond.data);
	}

	resetStringInfo(&cond);
	appendStringInfo(&cond, "%s > (SELECT pg_catalog.clock_timestamp())",
					 check->endcol);
	CheckRows(check, "system time is in the future", check->histname, cond.data);

	resetStringInfo(&cond);
	appendStringInfo(&cond, "%s > (SELECT pg_catalog.clock_timestamp())",
					 check->startcol);
	CheckRows(check, "system time is in the future", check->relname, cond.data);

	if (GetApplicationPeriod(relid, &period))
	{
		Oid			rangetype = TupleDescAttr(RelationGetDescr(rel),
											  period.perrange - 1)->atttypid;
		const char *start = quote_identifier(get_attname(relid, period.perstart, false));
		const char *end = quote_identifier(get_attname(relid, period.perend, false));
		char	   *constructor = format_type_be_qualified(rangetype);

		resetStringInfo(&cond);
		appendStringInfo(&cond,
						 "CASE WHEN %s OPERATOR(pg_catalog.<) %s "
						 "THEN %s IS DISTINCT FROM %s(%s, %s) ELSE true END",
						 start, end,
						 quote_identifier(get_attname(relid, period.perrange, false)),
						 constructor, start, end);
		CheckRows(check, "period is empty or does not match its range column",
				  check->histname, cond.data);
	}

	if (!keys)
		return;
	foreach_oid(indexoid, RelationGetIndexList(rel))
	{
		Relation	index = index_open(indexoid, AccessShareLock);

		if (NeedsKeyCheck(index))
			CheckKey(check, rel, index);
		index_close(index, NoLock);
	}

	/* Partitions can have unique indexes of their own */
	if (rel->rd_rel->relkind != RELKIND_PARTITIONED_TABLE)
		return;
	foreach_oid(partrelid, find_all_inheritors(relid, AccessShareLock, NULL))
	{
		Relation	partrel;

		if (partrelid == relid)
			continue;
		partrel = table_open(partrelid, NoLock);
		foreach_oid(indexoid, RelationGetIndexList(partrel))
		{
			Relation	index = index_open(indexoid, AccessShareLock);

			if (NeedsKeyCheck(index))
				CheckKey(check, partrel, index);
			index_close(index, NoLock);
		}
		table_close(partrel, NoLock);
	}
}

/*
 * CheckRows
 *		Report all rows that meet a condition.
 */
static void
CheckRows(HistoryCheck *check, const char *problem, const char *relname,
		  const char *condition)
{
	char	   *query;
	Portal		portal;

	query = psprintf("SELECT tableoid, ctid FROM %s WHERE %s",
					 relname, condition);
	portal = SPI_cursor_open_with_args(NULL, query, 0, NULL, NULL, NULL,
									   true, CURSOR_OPT_NO_SCROLL);
	do
	{
		SPI_cursor_fetch(portal, true, CHECK_FETCH_SIZE);
		for (uint64 i = 0; i < SPI_processed; i++)
		{
			HeapTuple	tuple = SPI_tuptable->vals[i];
			TupleDesc	tupdesc = SPI_tuptable->tupdesc;
			bool		isnull;
			Oid			relid = DatumGetObjectId(SPI_getbinval(tuple, tupdesc, 1, &isnull));
			ItemPointer tid = DatumGetItemPointer(SPI_getbinval(tuple, tupdesc, 2, &isnull));

			ReportProblem(check, problem, relid, tid, InvalidOid, NULL);
		}
		SPI_freetuptable(SPI_tuptable);
	} while (SPI_processed > 0);
	SPI_cursor_close(portal);
}

/*
 * CheckKey
 *		Report all versions that have the same key at the same system time.
 *
 * "index" is the index that enforces the key, and "rel" is its table.  That's
 * the table that is being checked or a partition of it.
 */
static void
CheckKey(HistoryCheck *check, Relation rel, Relation index)
{
	Form_pg_index form = index->rd_index;
	int			nkeys = form->indnkeyatts;
	AttrNumber	rangeattno = InvalidAttrNumber;
	StringInfoData keys;		/* the scalar key columns */
	StringInfoData cols;		/* what to read from both tables */
	StringInfoData cond;
	StringInfoData histcond;
	StringInfoData query;
	char	   *relname;
	FmgrInfo	overlaps;
	bool		typbyval = false;
	int16		typlen = 0;
	Portal		portal;
	List	   *open = NIL;
	MemoryContext keycontext;
	MemoryContext rowcontext;
	uint64		nrows;

	if (form->indisexclusion)
	{
		Oid			rangetype;

		rangeattno = form->indkey.values[--nkeys];
		rangetype = getBaseType(TupleDescAttr(RelationGetDescr(rel),
											  rangeattno - 1)->atttypid);
		fmgr_info(type_is_multirange(rangetype) ?
				  F_MULTIRANGE_OVERLAPS_MULTIRANGE : F_RANGE_OVERLAPS,
				  &overlaps);
		get_typlenbyval(rangetype, &typlen, &typbyval);
	}

	initStringInfo(&keys);
	initStringInfo(&cols);
	initStringInfo(&cond);
	for (int i = 0; i < nkeys; i++)
	{
		Form_pg_attribute att = TupleDescAttr(RelationGetDescr(rel),
											  form->indkey.values[i] - 1);
		const char *name = quote_identifier(NameStr(att->attname));

		appendStringInfo(&keys, "%sk%d", i > 0 ? ", " : "", i + 1);
		appendStringInfo(&cols, ", %s", name);
		if (OidIsValid(index->rd_indcollation[i]))
			appendStringInfo(&cols, " COLLATE %s",
							 generate_collation_name(index->rd_indcollation[i]));
		appendStringInfo(&cols, " AS k%d", i + 1);
		if (!form->indnullsnotdistinct)
			appendStringInfo(&cond, "%s %s IS NOT NULL",
							 cond.len > 0 ? " AND" : " WHERE", name);
	}
	if (rangeattno != InvalidAttrNumber)
	{
		const char *name = quote_identifier(get_attname(RelationGetRelid(rel),
														rangeattno, false));

		appendStringInfo(&cols, ", %s AS r", name);
		appendStringInfo(&cond, "%s %s IS NOT NULL",
						 cond.len > 0 ? " AND" : " WHERE", name);
	}
	else
		appendStringInfoString(&cols, ", NULL AS r");

	/* The history has the old versions of all partitions */
	relname = quote_qualified_identifier(get_namespace_name(RelationGetNamespace(rel)),
										 RelationGetRelationName(rel));
	if (rel->rd_rel->relkind != RELKIND_PARTITIONED_TABLE)
		relname = psprintf("ONLY %s", relname);
	initStringInfo(&histcond);
	appendStringInfoString(&histcond, cond.data);
	if (rel->rd_rel->relispartition)
	{
		Expr	   *partqual = get_partition_qual_relid(RelationGetRelid(rel));

		if (partqual)
			appendStringInfo(&histcond, "%s (%s)",
							 histcond.len > 0 ? " AND" : " WHERE",
							 deparse_expression((Node *) partqual,
												deparse_context_for(RelationGetRelationName(rel),
																	RelationGetRelid(rel)),
												false, false));
	}

	/* The history comes first, so that this determines the column types */
	initStringInfo(&query);
	appendStringInfo(&query,
					 "SELECT t, c, s, e, r, "
					 "pg_catalog.row_number() OVER (%s%s ORDER BY s) = 1 "
					 "FROM (SELECT tableoid AS t, ctid AS c, %s AS s, %s AS e%s FROM %s%s "
					 "UNION ALL "
					 "SELECT tableoid, ctid, %s, %s%s FROM %s%s) v "
					 "ORDER BY %s%ss",
					 nkeys > 0 ? "PARTITION BY " : "", keys.data,
					 check->startcol, check->endcol, cols.data,
					 check->histname, histcond.data,
					 check->startcol, check->endcol, cols.data,
					 relname, cond.data,
					 keys.data, nkeys > 0 ? ", " : "");

	keycontext = AllocSetContextCreate(CurrentMemoryContext,
									   "versions with the same key",
									   ALLOCSET_DEFAULT_SIZES);
	rowcontext = AllocSetContextCreate(CurrentMemoryContext,
									   "comparison of versions",
									   ALLOCSET_DEFAULT_SIZES);
	portal = SPI_cursor_open_with_args(NULL, query.data, 0, NULL, NULL, NULL,
									   true, CURSOR_OPT_NO_SCROLL);
	do
	{
		SPI_cursor_fetch(portal, true, CHECK_FETCH_SIZE);
		nrows = SPI_processed;
		for (uint64 i = 0; i < nrows; i++)
		{
			HeapTuple	tuple = SPI_tuptable->vals[i];
			TupleDesc	tupdesc = SPI_tuptable->tupdesc;
			Datum		values[6];
			bool		nulls[6];
			TimestampTz start;
			bool		isextra;
			MemoryContext oldcontext;
			OpenVersion *version;

			heap_deform_tuple(tuple, tupdesc, values, nulls);

			if (DatumGetBool(values[5]))
			{
				open = NIL;
				MemoryContextReset(keycontext);
			}

			start = DatumGetTimestampTz(values[2]);

			/* The extra row for a deletion isn't a version */
			isextra = !nulls[3] && DatumGetTimestampTz(values[3]) == start;
			MemoryContextReset(rowcontext);
			foreach_ptr(OpenVersion, other, open)
			{
				bool		same_key = true;

				if (other->end <= start)
				{
					open = foreach_delete_current(open, other);
					if (rangeattno != InvalidAttrNumber && !typbyval)
						pfree(DatumGetPointer(other->range));
					pfree(other);
					continue;
				}
				if (isextra && other->start == start)
					continue;
				if (rangeattno != InvalidAttrNumber)
				{
					/* This can detoast its arguments, and there can be many */
					oldcontext = MemoryContextSwitchTo(rowcontext);
					same_key = DatumGetBool(FunctionCall2(&overlaps, values[4],
														  other->range));
					MemoryContextSwitchTo(oldcontext);
				}
				if (same_key)
					ReportProblem(check, "same key at the same system time",
								  DatumGetObjectId(values[0]),
								  DatumGetItemPointer(values[1]),
								  other->relid, &other->tid);
			}

			if (isextra)
				continue;

			oldcontext = MemoryContextSwitchTo(keycontext);
			version = palloc0_object(OpenVersion);
			version->relid = DatumGetObjectId(values[0]);
			version->tid = *DatumGetItemPointer(values[1]);
			version->start = start;
			version->end = DatumGetTimestampTz(values[3]);
			if (rangeattno != InvalidAttrNumber)
				version->range = datumCopy(values[4], typbyval, typlen);
			open = lappend(open, version);
			MemoryContextSwitchTo(oldcontext);
		}
		SPI_freetuptable(SPI_tuptable);
	} while (nrows > 0 && !(check->quiet && check->found));
	SPI_cursor_close(portal);
	MemoryContextDelete(rowcontext);
	MemoryContextDelete(keycontext);
}

/*
 * ReportProblem
 *		Add a problem to the result, or raise an error.
 */
static void
ReportProblem(HistoryCheck *check, const char *problem, Oid relid,
			  ItemPointer tid, Oid otherrelid, ItemPointer othertid)
{
	Datum		values[5];
	bool		nulls[5] = {0};

	check->found = true;
	if (check->quiet)
		return;
	if (check->rsinfo == NULL)
		ereport(ERROR,
				(errcode(ERRCODE_CHECK_VIOLATION),
				 errmsg("history table \"%s\" cannot be the history of table \"%s\"",
						RelationGetRelationName(check->histrel),
						RelationGetRelationName(check->rel)),
				 othertid ?
				 errdetail("Row (%u,%u) of table \"%s\" and row (%u,%u) of table \"%s\": %s.",
						   ItemPointerGetBlockNumber(tid),
						   ItemPointerGetOffsetNumber(tid),
						   get_rel_name(relid),
						   ItemPointerGetBlockNumber(othertid),
						   ItemPointerGetOffsetNumber(othertid),
						   get_rel_name(otherrelid), problem) :
				 errdetail("Row (%u,%u) of table \"%s\": %s.",
						   ItemPointerGetBlockNumber(tid),
						   ItemPointerGetOffsetNumber(tid),
						   get_rel_name(relid), problem)));

	values[0] = CStringGetTextDatum(problem);
	values[1] = ObjectIdGetDatum(relid);
	values[2] = ItemPointerGetDatum(tid);
	values[3] = ObjectIdGetDatum(otherrelid);
	values[4] = ItemPointerGetDatum(othertid);
	nulls[3] = nulls[4] = (othertid == NULL);
	tuplestore_putvalues(check->rsinfo->setResult, check->rsinfo->setDesc,
						 values, nulls);
}
