/*-------------------------------------------------------------------------
 *
 * historycmds.c
 *	  Bookkeeping for DELETE HISTORY, REDACT HISTORY and ERASE.
 *
 * The commands themselves are ordinary queries, see parse_history.c.  What is
 * special about them is that they change something that is supposed to be
 * unchangeable, often because of a legal duty to delete personal data.  So
 * there are three more things to do:
 *
 * - Keep a record in pg_history_erasure, and in the server log.  It doesn't
 *	 contain the condition of the command, because "customer_id = 12345" would
 *	 be personal data itself.
 *
 * - Tell reports that the history isn't complete, see pg_history_complete().
 *
 * - Remove the values from the statistics.  Lists of most common values and
 *	 histograms would keep them until the next ANALYZE, which might never come.
 *	 That's done just before commit, once for each table.
 *
 * Portions Copyright (c) 1996-2026, PostgreSQL Global Development Group
 * Portions Copyright (c) 1994, Regents of the University of California
 *
 *
 * IDENTIFICATION
 *	  src/backend/commands/historycmds.c
 *
 *-------------------------------------------------------------------------
 */
#include "postgres.h"

#include "access/genam.h"
#include "access/htup_details.h"
#include "access/relation.h"
#include "access/table.h"
#include "access/xact.h"
#include "catalog/catalog.h"
#include "catalog/heap.h"
#include "catalog/indexing.h"
#include "catalog/partition.h"
#include "catalog/pg_class.h"
#include "catalog/pg_history_erasure.h"
#include "catalog/pg_inherits.h"
#include "catalog/pg_period.h"
#include "catalog/pg_publication.h"
#include "catalog/pg_system_versioning.h"
#include "commands/defrem.h"
#include "commands/historycmds.h"
#include "commands/vacuum.h"
#include "miscadmin.h"
#include "parser/parse_history.h"
#include "pgstat.h"
#include "statistics/statistics.h"
#include "storage/bufmgr.h"
#include "storage/lmgr.h"
#include "utils/acl.h"
#include "utils/builtins.h"
#include "utils/fmgroids.h"
#include "utils/lsyscache.h"
#include "utils/memutils.h"
#include "utils/rel.h"
#include "utils/snapmgr.h"
#include "utils/timestamp.h"

/* GUC variable */
bool		log_history_changes = true;

/* set by historymaint.c */
bool		in_history_maintenance = false;

/*
 * OIDs of the tables whose statistics have to be renewed before commit, in
 * TopTransactionContext.  A subtransaction that is rolled back leaves its
 * tables here, which does no harm.
 */
static List *tables_to_analyze = NIL;

static bool PartitionWasChanged(Oid relid);
static void RenewStatistics(Oid relid);
static void CheckRestoreAllowed(Oid relid);
static char *GetRestoringRole(FunctionCallInfo fcinfo, int argno);

/*
 * RecordHistoryChange
 *		Do what is needed after a command that has changed the history.
 *
 * counts is NULL if it didn't find any rows.  There is a record of that, too:
 * it proves that somebody looked for the data.
 */
void
RecordHistoryChange(HistoryChange *change, HistoryChangeCounts *counts)
{
	Oid			histrelid = GetHistoryTable(change->relid);
	Relation	pg_history_erasure;
	HeapTuple	tuple;
	Datum		values[Natts_pg_history_erasure] = {0};
	bool		nulls[Natts_pg_history_erasure] = {0};
	Oid			erasureid;
	TimestampTz now = GetCurrentTimestamp();
	int64		ncurrent = counts ? counts->ncurrent : 0;
	int64		nhistory = counts ? counts->nhistory : 0;
	char	   *relname = get_rel_name(change->relid);
	char	   *nspname = get_namespace_name(get_rel_namespace(change->relid));
	char	   *rolename = GetUserNameFromId(GetUserId(), false);
	NameData	heschema,
				hetable,
				herole;
	char		kind;

	/*
	 * It isn't worth mentioning if there was nothing to do for the automatic
	 * deletion.
	 */
	if (in_history_maintenance && counts == NULL)
		return;

	if (relname == NULL || nspname == NULL)
		elog(ERROR, "cache lookup failed for relation %u", change->relid);

	switch (change->command)
	{
		case HISTORY_CMD_DELETE:
			kind = in_history_maintenance ? HISTORY_ERASURE_MAXIMUM :
				HISTORY_ERASURE_DELETE;
			break;
		case HISTORY_CMD_REDACT:
			kind = HISTORY_ERASURE_REDACT;
			break;
		case HISTORY_CMD_ERASE:
			kind = HISTORY_ERASURE_ERASE;
			break;
		default:
			elog(ERROR, "unrecognized history command: %d",
				 (int) change->command);
	}

	pg_history_erasure = table_open(HistoryErasureRelationId, RowExclusiveLock);

	erasureid = GetNewOidWithIndex(pg_history_erasure,
								   HistoryErasureOidIndexId,
								   Anum_pg_history_erasure_oid);
	namestrcpy(&heschema, nspname);
	namestrcpy(&hetable, relname);
	namestrcpy(&herole, rolename);
	values[Anum_pg_history_erasure_oid - 1] = ObjectIdGetDatum(erasureid);
	values[Anum_pg_history_erasure_herelid - 1] = ObjectIdGetDatum(change->relid);
	values[Anum_pg_history_erasure_heschema - 1] = NameGetDatum(&heschema);
	values[Anum_pg_history_erasure_hetable - 1] = NameGetDatum(&hetable);
	values[Anum_pg_history_erasure_hekind - 1] = CharGetDatum(kind);
	values[Anum_pg_history_erasure_herole - 1] = NameGetDatum(&herole);
	values[Anum_pg_history_erasure_hetime - 1] = TimestampTzGetDatum(now);
	values[Anum_pg_history_erasure_hecurrent - 1] = Int64GetDatum(ncurrent);
	values[Anum_pg_history_erasure_hehistory - 1] = Int64GetDatum(nhistory);
	if (ncurrent + nhistory > 0)
	{
		/* Current rows would have been seen until now */
		values[Anum_pg_history_erasure_hestart - 1] =
			TimestampTzGetDatum(counts->start);
		values[Anum_pg_history_erasure_heend - 1] =
			TimestampTzGetDatum(ncurrent > 0 ? Max(now, counts->end) :
								counts->end);
	}
	else
	{
		nulls[Anum_pg_history_erasure_hestart - 1] = true;
		nulls[Anum_pg_history_erasure_heend - 1] = true;
	}
	if (change->reason)
		values[Anum_pg_history_erasure_hereason - 1] =
			CStringGetTextDatum(change->reason);
	else
		nulls[Anum_pg_history_erasure_hereason - 1] = true;
	nulls[Anum_pg_history_erasure_herestored - 1] = true;

	tuple = heap_form_tuple(RelationGetDescr(pg_history_erasure), values, nulls);
	CatalogTupleInsert(pg_history_erasure, tuple);
	heap_freetuple(tuple);
	table_close(pg_history_erasure, RowExclusiveLock);

	if (log_history_changes)
		ereport(LOG,
				(errmsg("%s on table \"%s.%s\" by role \"%s\": %" PRId64 " current rows, %" PRId64 " old versions",
						HistoryCommandName(change->command),
						nspname, relname, rolename, ncurrent, nhistory),
				 errhidestmt(true),
				 errhidecontext(true)));

	if (counts)
	{
		MemoryContext oldcontext = MemoryContextSwitchTo(TopTransactionContext);

		tables_to_analyze = list_concat_unique_oid(tables_to_analyze,
												   counts->relids);

		/*
		 * Usually, the values have been removed from the current rows by an
		 * UPDATE in the same transaction, so the statistics of the table need
		 * the same treatment.
		 */
		if (change->command == HISTORY_CMD_REDACT)
		{
			foreach_oid(relid, find_all_inheritors(change->relid, NoLock, NULL))
			{
				if (PartitionWasChanged(relid))
					tables_to_analyze = list_append_unique_oid(tables_to_analyze,
															   relid);
			}
		}

		/* There are statistics of a partitioned table as a whole, too */
		foreach_oid(relid, list_copy(tables_to_analyze))
		{
			if (get_rel_relispartition(relid))
				tables_to_analyze =
					list_concat_unique_oid(tables_to_analyze,
										   get_partition_ancestors(relid));
		}
		MemoryContextSwitchTo(oldcontext);
	}

	/*
	 * Subscribers may have copies that they don't get rid of.  If this is
	 * automatic, there is nobody to tell, and it happens every day.
	 */
	if (in_history_maintenance)
		return;
	foreach_oid(pubid, GetHistoryPublications(histrelid, false))
		ereport(WARNING,
				(errmsg("publication \"%s\" does not publish this change of the history of table \"%s\"",
						get_publication_name(pubid, false), relname),
				 errdetail("Subscribers can still have copies of old versions.")));
}

/*
 * PartitionWasChanged
 *		Has this session changed the contents of a table recently?
 *
 * We don't want to analyze thousands of partitions because of a few rows in
 * one of them.  The counters include some earlier transactions, that's fine.
 */
static bool
PartitionWasChanged(Oid relid)
{
	PgStat_TableStatus *entry;

	if (!pgstat_track_counts)
		return true;

	entry = find_tabstat_entry(relid);
	return entry != NULL &&
		(entry->counts.tuples_inserted > 0 ||
		 entry->counts.tuples_updated > 0 ||
		 entry->counts.tuples_deleted > 0);
}

/*
 * PreCommit_HistoryChanges
 *		Renew the statistics of the changed tables.
 */
void
PreCommit_HistoryChanges(void)
{
	List	   *relids = tables_to_analyze;

	if (relids == NIL)
		return;
	tables_to_analyze = NIL;

	/*
	 * Like a manual ANALYZE, this keeps its locks until the end of the
	 * transaction.  Take them in the same order everywhere.
	 */
	list_sort(relids, list_oid_cmp);
	foreach_oid(relid, relids)
		RenewStatistics(relid);
}

/*
 * LockCurrentPartitions
 *		Lock the partitions of the current table for REDACT HISTORY.
 *
 * It only changes the history, but also renews the statistics of the current
 * table.  We must not wait for that lock at the end, since somebody else can
 * wait for the history then.  Everybody locks the current table first.
 */
void
LockCurrentPartitions(Oid relid)
{
	(void) find_all_inheritors(relid, AccessShareLock, NULL);
}

/*
 * RenewStatistics
 *		Remove the statistics of a table, and compute new ones.
 *
 * ANALYZE doesn't replace the statistics if there are no rows left, so it isn't
 * enough.
 */
static void
RenewStatistics(Oid relid)
{
	VacuumParams params = {0};
	Relation	rel;
	LOCKMODE	lockmode = AccessShareLock;
	Oid			save_userid;
	int			save_sec_context;

	/*
	 * Don't use ShareUpdateExclusiveLock.  Another session can hold it, and
	 * wait for the end of our transaction, as CREATE INDEX CONCURRENTLY does.
	 */
	rel = try_relation_open(relid, AccessShareLock);
	if (rel == NULL)
		return;					/* dropped since then */
	if (rel->rd_rel->relkind != RELKIND_RELATION &&
		rel->rd_rel->relkind != RELKIND_PARTITIONED_TABLE)
	{
		relation_close(rel, NoLock);
		return;
	}

	/* This waits for a concurrent ANALYZE, which could have seen the values */
	LockStatistics(relid, false);

	/* If it's possible without waiting, renew the numbers in pg_class, too */
	if (ConditionalLockRelation(rel, ShareUpdateExclusiveLock))
		lockmode = ShareUpdateExclusiveLock;

	/* Changes of catalogs with a TOAST table need a snapshot */
	PushActiveSnapshot(GetTransactionSnapshot());
	RemoveStatistics(relid, 0);
	foreach_oid(indexoid, RelationGetIndexList(rel))
		RemoveStatistics(indexoid, 0);
	foreach_oid(statoid, RelationGetStatExtList(rel))
	{
		RemoveStatisticsDataById(statoid, false);
		RemoveStatisticsDataById(statoid, true);
	}
	PopActiveSnapshot();
	CommandCounterIncrement();

	/*
	 * The user may lack the privilege to analyze the table.  Like the
	 * maintenance of indexes, this is a part of the command, so do it as the
	 * owner of the table.
	 */
	GetUserIdAndSecContext(&save_userid, &save_sec_context);
	SetUserIdAndSecContext(rel->rd_rel->relowner,
						   save_sec_context | SECURITY_RESTRICTED_OPERATION);
	relation_close(rel, NoLock);

	params.options = VACOPT_ANALYZE;
	params.log_analyze_min_duration = -1;
	PushActiveSnapshot(GetTransactionSnapshot());
	analyze_rel(relid, NULL, &params, NIL, true,
				GetAccessStrategy(BAS_VACUUM), lockmode);
	PopActiveSnapshot();
	CommandCounterIncrement();

	SetUserIdAndSecContext(save_userid, save_sec_context);
}

/*
 * AtEOXact_HistoryChanges
 *		Forget about the changed tables at the end of a transaction.
 */
void
AtEOXact_HistoryChanges(void)
{
	/* The memory goes away with TopTransactionContext */
	tables_to_analyze = NIL;
}

/*
 * TransferHistoryErasures
 *		Let the records of one table apply to another one, which takes over its
 *		old versions.  They keep the name of the original table.
 */
void
TransferHistoryErasures(Oid fromrelid, Oid torelid, bool copy)
{
	Relation	pg_history_erasure;
	ScanKeyData key;
	SysScanDesc scan;
	HeapTuple	tuple;

	pg_history_erasure = table_open(HistoryErasureRelationId, RowExclusiveLock);
	ScanKeyInit(&key,
				Anum_pg_history_erasure_herelid,
				BTEqualStrategyNumber, F_OIDEQ,
				ObjectIdGetDatum(fromrelid));
	scan = systable_beginscan(pg_history_erasure, HistoryErasureRelidIndexId,
							  true, NULL, 1, &key);
	while (HeapTupleIsValid(tuple = systable_getnext(scan)))
	{
		HeapTuple	newtuple = heap_copytuple(tuple);
		Form_pg_history_erasure erasure = (Form_pg_history_erasure) GETSTRUCT(newtuple);

		erasure->herelid = torelid;
		if (copy)
		{
			erasure->oid = GetNewOidWithIndex(pg_history_erasure,
											  HistoryErasureOidIndexId,
											  Anum_pg_history_erasure_oid);
			CatalogTupleInsert(pg_history_erasure, newtuple);
		}
		else
			CatalogTupleUpdate(pg_history_erasure, &tuple->t_self, newtuple);
		heap_freetuple(newtuple);
	}
	systable_endscan(scan);
	table_close(pg_history_erasure, RowExclusiveLock);
	CommandCounterIncrement();
}

/*
 * pg_history_complete(table, time)
 *		Would a query as of that time return all rows with their values?
 *
 * The answer is about the whole table.  It can be false although a query
 * doesn't miss anything, for example because the record of an erasure only has
 * the total range of system time.
 */
Datum
pg_history_complete(PG_FUNCTION_ARGS)
{
	Oid			relid = PG_GETARG_OID(0);
	TimestampTz t = PG_GETARG_TIMESTAMPTZ(1);
	FormData_pg_system_versioning versioning;
	AclResult	aclresult;
	Relation	pg_history_erasure;
	ScanKeyData key;
	SysScanDesc scan;
	HeapTuple	tuple;
	bool		result = true;

	if (get_rel_name(relid) == NULL)
		ereport(ERROR,
				(errcode(ERRCODE_UNDEFINED_TABLE),
				 errmsg("relation with OID %u does not exist", relid)));

	if (!GetSystemVersioning(relid, &versioning))
		ereport(ERROR,
				(errcode(ERRCODE_WRONG_OBJECT_TYPE),
				 errmsg("table \"%s\" does not have system versioning",
						get_rel_name(relid))));

	aclresult = pg_class_aclcheck(relid, GetUserId(), ACL_SELECT_HISTORY);
	if (aclresult != ACLCHECK_OK)
		aclcheck_error(aclresult, get_relkind_objtype(get_rel_relkind(relid)),
					   get_rel_name(relid));

	/* What was before isn't known, or versions were not kept */
	if (t < versioning.svsince || HistoryHasGapAfter(versioning.svrelid, t))
		PG_RETURN_BOOL(false);

	pg_history_erasure = table_open(HistoryErasureRelationId, AccessShareLock);
	ScanKeyInit(&key,
				Anum_pg_history_erasure_herelid,
				BTEqualStrategyNumber, F_OIDEQ,
				ObjectIdGetDatum(versioning.svrelid));
	scan = systable_beginscan(pg_history_erasure, HistoryErasureRelidIndexId,
							  true, NULL, 1, &key);
	while (result && HeapTupleIsValid(tuple = systable_getnext(scan)))
	{
		Datum		start,
					end;
		bool		isnull;

		/* Both are null if there were no rows */
		start = heap_getattr(tuple, Anum_pg_history_erasure_hestart,
							 RelationGetDescr(pg_history_erasure), &isnull);
		if (isnull)
			continue;
		end = heap_getattr(tuple, Anum_pg_history_erasure_heend,
						   RelationGetDescr(pg_history_erasure), &isnull);
		if (isnull)
			continue;

		if (DatumGetTimestampTz(start) <= t && t < DatumGetTimestampTz(end))
			result = false;
	}
	systable_endscan(scan);
	table_close(pg_history_erasure, AccessShareLock);

	PG_RETURN_BOOL(result);
}

/*
 * CheckRestoreAllowed
 *		May the user add to what is known about the history of a table?
 *
 * The functions below exist for pg_dump.  Once the table has system
 * versioning, only a superuser can use them, because reports trust what they
 * find in the catalogs.  Before that, the owner can: they could as well make
 * up the old versions.
 */
static void
CheckRestoreAllowed(Oid relid)
{
	char		relkind = get_rel_relkind(relid);

	if (relkind == '\0')
		ereport(ERROR,
				(errcode(ERRCODE_UNDEFINED_TABLE),
				 errmsg("relation with OID %u does not exist", relid)));
	if (!object_ownercheck(RelationRelationId, relid, GetUserId()))
		aclcheck_error(ACLCHECK_NOT_OWNER, get_relkind_objtype(relkind),
					   get_rel_name(relid));
	LockRelationOid(relid, ShareUpdateExclusiveLock);
	if (get_rel_relispartition(relid) || !GetSystemPeriod(relid, NULL))
		ereport(ERROR,
				(errcode(ERRCODE_WRONG_OBJECT_TYPE),
				 errmsg("table \"%s\" does not have a system-time period of its own",
						get_rel_name(relid))));
	if (get_rel_versioning(relid) != RELVERSIONING_NONE && !superuser())
		ereport(ERROR,
				(errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
				 errmsg("permission denied to restore information about the history of table \"%s\"",
						get_rel_name(relid)),
				 errdetail("Only superusers can do that while the table has system versioning.")));
}

/*
 * GetRestoringRole
 *		Get the name of the role that is responsible for a restored entry, or
 *		NULL if it's as good as one that the server has made.
 *
 * Owners have to be able to restore their dumps, but we can't know whether
 * what they tell about the past is true.  So their name goes into the entry.
 * A superuser is trusted to pass on what the dump says about that.
 */
static char *
GetRestoringRole(FunctionCallInfo fcinfo, int argno)
{
	if (!superuser())
		return GetUserNameFromId(GetUserId(), false);
	return PG_ARGISNULL(argno) ? NULL : NameStr(*PG_GETARG_NAME(argno));
}

/*
 * pg_restore_versioning_gap(table, role, start, end, restored by)
 *		Add an entry to pg_versioning_gap.
 *
 * The end is infinity if system versioning is suspended.  It is then again as
 * soon as the table gets it.
 */
Datum
pg_restore_versioning_gap(PG_FUNCTION_ARGS)
{
	Oid			relid;
	Name		rolename;
	TimestampTz start;
	TimestampTz end;

	for (int i = 0; i <= 3; i++)
	{
		if (PG_ARGISNULL(i))
			ereport(ERROR,
					(errcode(ERRCODE_NULL_VALUE_NOT_ALLOWED),
					 errmsg("argument %d must not be null", i + 1)));
	}
	relid = PG_GETARG_OID(0);
	rolename = PG_GETARG_NAME(1);
	start = PG_GETARG_TIMESTAMPTZ(2);
	end = PG_GETARG_TIMESTAMPTZ(3);

	CheckRestoreAllowed(relid);
	if (start > end)
		ereport(ERROR,
				(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
				 errmsg("start of the gap must not be after its end")));
	if (TIMESTAMP_IS_NOEND(end) &&
		(get_rel_versioning(relid) != RELVERSIONING_NONE ||
		 HasOpenVersioningGap(relid)))
		ereport(ERROR,
				(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
				 errmsg("cannot add a gap without an end to the history of table \"%s\"",
						get_rel_name(relid))));

	StoreVersioningGap(relid, NameStr(*rolename), start, end,
					   GetRestoringRole(fcinfo, 4));
	CommandCounterIncrement();

	if (log_history_changes)
		ereport(LOG,
				(errmsg("gap in the history of table \"%s.%s\" restored by role \"%s\"",
						get_namespace_name(get_rel_namespace(relid)),
						get_rel_name(relid),
						GetUserNameFromId(GetUserId(), false)),
				 errhidecontext(true)));

	PG_RETURN_VOID();
}

/*
 * pg_restore_history_erasure(table, schema name, table name, kind, role, time,
 *							  current rows, old versions, start, end, reason,
 *							  restored by)
 *		Add an entry to pg_history_erasure.
 *
 * The table is null if it doesn't exist anymore.  If it does, only a superuser
 * can give it another name than it has.  Otherwise owners could make it look
 * as if the entry was about the table of somebody else.
 */
Datum
pg_restore_history_erasure(PG_FUNCTION_ARGS)
{
	Relation	pg_history_erasure;
	HeapTuple	tuple;
	Datum		values[Natts_pg_history_erasure] = {0};
	bool		nulls[Natts_pg_history_erasure] = {0};
	char		kind;
	char	   *restoredby;
	NameData	heschema,
				hetable,
				herestored;

	for (int i = 1; i <= 7; i++)
	{
		if (PG_ARGISNULL(i))
			ereport(ERROR,
					(errcode(ERRCODE_NULL_VALUE_NOT_ALLOWED),
					 errmsg("argument %d must not be null", i + 1)));
	}
	kind = PG_GETARG_CHAR(3);
	if (kind != HISTORY_ERASURE_DELETE && kind != HISTORY_ERASURE_REDACT &&
		kind != HISTORY_ERASURE_ERASE && kind != HISTORY_ERASURE_MAXIMUM)
		ereport(ERROR,
				(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
				 errmsg("invalid kind of history erasure: \"%c\"", kind)));

	if (!PG_ARGISNULL(0))
		CheckRestoreAllowed(PG_GETARG_OID(0));
	else if (!superuser())
		ereport(ERROR,
				(errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
				 errmsg("permission denied to restore information about the history of a dropped table"),
				 errdetail("Only superusers can do that.")));

	pg_history_erasure = table_open(HistoryErasureRelationId, RowExclusiveLock);
	values[Anum_pg_history_erasure_oid - 1] =
		ObjectIdGetDatum(GetNewOidWithIndex(pg_history_erasure,
											HistoryErasureOidIndexId,
											Anum_pg_history_erasure_oid));
	values[Anum_pg_history_erasure_herelid - 1] =
		ObjectIdGetDatum(PG_ARGISNULL(0) ? InvalidOid : PG_GETARG_OID(0));

	/* The other arguments are in the order of the columns */
	StaticAssertStmt(Anum_pg_history_erasure_heschema == 3 &&
					 Natts_pg_history_erasure == 13,
					 "arguments must match pg_history_erasure");
	for (int i = 1; i < PG_NARGS() - 1; i++)
	{
		values[i + 1] = PG_GETARG_DATUM(i);
		nulls[i + 1] = PG_ARGISNULL(i);
	}
	heschema = *PG_GETARG_NAME(1);
	hetable = *PG_GETARG_NAME(2);
	if (!superuser())
	{
		Oid			relid = PG_GETARG_OID(0);

		namestrcpy(&heschema, get_namespace_name(get_rel_namespace(relid)));
		namestrcpy(&hetable, get_rel_name(relid));
	}
	values[Anum_pg_history_erasure_heschema - 1] = NameGetDatum(&heschema);
	values[Anum_pg_history_erasure_hetable - 1] = NameGetDatum(&hetable);

	restoredby = GetRestoringRole(fcinfo, PG_NARGS() - 1);
	if (restoredby)
	{
		namestrcpy(&herestored, restoredby);
		values[Anum_pg_history_erasure_herestored - 1] = NameGetDatum(&herestored);
	}
	else
		nulls[Anum_pg_history_erasure_herestored - 1] = true;

	tuple = heap_form_tuple(RelationGetDescr(pg_history_erasure), values, nulls);
	CatalogTupleInsert(pg_history_erasure, tuple);
	heap_freetuple(tuple);
	table_close(pg_history_erasure, RowExclusiveLock);

	if (log_history_changes)
		ereport(LOG,
				(errmsg("record of a change of the history of table \"%s.%s\" restored by role \"%s\"",
						NameStr(heschema), NameStr(hetable),
						GetUserNameFromId(GetUserId(), false)),
				 errhidecontext(true)));

	PG_RETURN_VOID();
}
