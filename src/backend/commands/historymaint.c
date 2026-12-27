/*-------------------------------------------------------------------------
 *
 * historymaint.c
 *	  Partitions and retention periods of the history of system-versioned
 *	  tables.
 *
 * A history table can be partitioned by the end of system time.  Since that is
 * the time when a row is written there, new rows go to the partition for the
 * present, and old ones can be removed by dropping whole partitions.
 *
 * Partitions are created ahead of time by autovacuum, see MaintainHistory().
 * If it doesn't get to that, for whatever reason, the rows end up in the
 * default partition, so nobody is ever kept from changing the table.  The next
 * maintenance creates the missing partition and moves the rows there.
 *
 * Retention periods.  The minimum is for those who must keep records: no
 * command deletes or changes old versions before it is over.  The maximum is
 * for those who must not keep them any longer: autovacuum deletes old versions
 * when it is over.  Both count from the end of system time of a version, or
 * from the end of the year in which that is.
 *
 * All this happens in the time zone that was in effect when the options were
 * set, no matter which one the current session has.
 *
 * Portions Copyright (c) 1996-2026, PostgreSQL Global Development Group
 * Portions Copyright (c) 1994, Regents of the University of California
 *
 *
 * IDENTIFICATION
 *	  src/backend/commands/historymaint.c
 *
 *-------------------------------------------------------------------------
 */
#include "postgres.h"

#include "access/genam.h"
#include "access/heapam.h"
#include "access/htup_details.h"
#include "access/reloptions.h"
#include "access/stratnum.h"
#include "access/table.h"
#include "access/tableam.h"
#include "access/tupconvert.h"
#include "access/xact.h"
#include "catalog/dependency.h"
#include "catalog/namespace.h"
#include "catalog/partition.h"
#include "catalog/pg_authid.h"
#include "catalog/pg_inherits.h"
#include "catalog/pg_period.h"
#include "catalog/pg_statistic.h"
#include "catalog/toasting.h"
#include "commands/defrem.h"
#include "commands/historycmds.h"
#include "commands/historymaint.h"
#include "commands/tablecmds.h"
#include "executor/executor.h"
#include "executor/spi.h"
#include "miscadmin.h"
#include "nodes/makefuncs.h"
#include "partitioning/partbounds.h"
#include "partitioning/partdesc.h"
#include "storage/bufmgr.h"
#include "storage/lmgr.h"
#include "storage/procarray.h"
#include "utils/acl.h"
#include "utils/builtins.h"
#include "utils/datetime.h"
#include "utils/fmgroids.h"
#include "utils/fmgrprotos.h"
#include "utils/guc.h"
#include "utils/lsyscache.h"
#include "utils/partcache.h"
#include "utils/rel.h"
#include "utils/snapmgr.h"
#include "utils/syscache.h"
#include "utils/timestamp.h"
#include "utils/tuplestore.h"
#include "utils/typcache.h"

/* Number of partitions to have ready, besides the one for the present */
#define FUTURE_PARTITIONS		2

/* Create at most that many partitions for old rows at a time */
#define MAX_OLD_PARTITIONS		100

/* Autovacuum doesn't wait longer than this for a lock */
#define HISTORY_LOCK_TIMEOUT	"1s"

static pg_tz *HistoryTimeZone(const HistoryOptions *options);
static TimestampTz SubtractRetention(const Interval *interval, bool align,
									 pg_tz *tz, TimestampTz now);
static TimestampTz PartitionBoundary(const Interval *interval, pg_tz *tz,
									 int64 number);
static void GetPartitionBounds(const HistoryOptions *options, TimestampTz t,
							   TimestampTz *lower, TimestampTz *upper);
static char *PartitionLabel(const HistoryOptions *options, TimestampTz lower);
static Oid	CreateHistoryPartition(Oid histrelid, const char *label,
								   bool isdefault, TimestampTz lower,
								   TimestampTz upper);
static Node *makeBoundValue(TimestampTz t);
static List *FindMissingPartitions(List *parts, TimestampTz lower,
								   TimestampTz upper);
static bool CreateMissingPartitions(Oid histrelid,
									const HistoryOptions *options,
									TimestampTz lower, TimestampTz upper);
static Tuplestorestate *TakeRowsFromDefault(Relation defaultrel,
											TimestampTz lower,
											TimestampTz upper);
static void InsertTakenRows(Oid partrelid, Relation defaultrel,
							Tuplestorestate *store);
static AttrNumber HistoryEndAttno(Oid relid);
static bool FindOldestEnd(Relation rel, TimestampTz *oldest);
static bool HistoryTableIsRemovable(Relation rel);
static bool NeedsPartitionMaintenance(Oid histrelid,
									  const HistoryOptions *options);
static Relation OpenForMaintenance(Oid relid, int steps,
								   FormData_pg_system_versioning *versioning,
								   HistoryOptions *options);
static Relation LockHistoryForMaintenance(Oid relid, int steps,
										  FormData_pg_system_versioning *versioning,
										  HistoryOptions *options, bool *locked);
static void DeleteExpiredRows(Oid relid, TimestampTz cutoff);
static void MaintainPartitions(Oid histrelid, const HistoryOptions *options);


/*
 * CheckHistoryOptions
 *		Complain about options that make no sense.
 */
void
CheckHistoryOptions(const HistoryOptions *options)
{
	Interval	zero = {0};

	if (options->has_partition)
	{
		const Interval *p = &options->partition;

		/*
		 * The bounds must be at regular distances, and the partitions large
		 * enough for autovacuum to keep up.
		 */
		if (INTERVAL_NOT_FINITE(p) ||
			(p->month != 0) + (p->day != 0) + (p->time != 0) != 1 ||
			p->month < 0 || p->day < 0 ||
			(p->time != 0 && p->time < USECS_PER_HOUR))
			ereport(ERROR,
					(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
					 errmsg("invalid interval for partitions of the history: \"%s\"",
							DatumGetCString(DirectFunctionCall1(interval_out,
																IntervalPGetDatum(p)))),
					 errdetail("It must be at least one hour, and consist only of years and months, only of days, or only of hours and smaller units.")));
	}

	for (int i = 0; i < 2; i++)
	{
		const Interval *p = i == 0 ? &options->minimum : &options->maximum;

		if (!(i == 0 ? options->has_minimum : options->has_maximum))
			continue;
		if (INTERVAL_NOT_FINITE(p) ||
			p->month < 0 || p->day < 0 || p->time < 0 ||
			DatumGetBool(DirectFunctionCall2(interval_eq, IntervalPGetDatum(p),
											 IntervalPGetDatum(&zero))))
			ereport(ERROR,
					(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
					 errmsg("invalid retention period: \"%s\"",
							DatumGetCString(DirectFunctionCall1(interval_out,
																IntervalPGetDatum(p)))),
					 errdetail("A retention period must be positive and finite.")));
	}

	if (options->has_minimum && options->has_maximum &&
		DatumGetBool(DirectFunctionCall2(interval_lt,
										 IntervalPGetDatum(&options->maximum),
										 IntervalPGetDatum(&options->minimum))))
		ereport(ERROR,
				(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
				 errmsg("maximum retention period must not be shorter than the minimum")));

	(void) HistoryTimeZone(options);
}

/*
 * HistoryTimeZone
 *		Get the time zone that the options are for.
 */
static pg_tz *
HistoryTimeZone(const HistoryOptions *options)
{
	pg_tz	   *tz = pg_tzset(options->timezone);

	if (tz == NULL || !pg_tz_acceptable(tz))
		ereport(ERROR,
				(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
				 errmsg("time zone \"%s\" not recognized", options->timezone)));
	return tz;
}

/*
 * GetMinimumRetentionCutoff
 *		Old versions may be deleted if they ended before the returned time.
 */
TimestampTz
GetMinimumRetentionCutoff(const HistoryOptions *options, TimestampTz now)
{
	if (!options->has_minimum)
		return DT_NOEND;
	return SubtractRetention(&options->minimum, options->minalign,
							 HistoryTimeZone(options), now);
}

/*
 * GetProtectedHistoryTime
 *		Get the time from which on old versions of a system-versioned table must
 *		be kept.  It's infinity if there is no minimum retention period.
 */
TimestampTz
GetProtectedHistoryTime(Oid relid)
{
	HistoryOptions options;

	if (!GetHistoryOptions(relid, &options))
		return DT_NOEND;
	return GetMinimumRetentionCutoff(&options, GetCurrentTimestamp());
}

/*
 * ReportProtectedHistory
 *		Complain about the deletion of a version that must be kept.
 *
 * "end" is the end of its system time, or infinity for a current row.  Only
 * those who can read the history get to know the former.
 */
void
ReportProtectedHistory(Relation rel, TimestampTz end, TimestampTz protected)
{
	Oid			relid = RelationGetRelid(rel);

	if (rel->rd_rel->relversioning != RELVERSIONING_HISTORY)
		relid = GetHistoryTable(relid);
	relid = GetSystemVersionedTable(relid);

	ereport(ERROR,
			(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
			 errmsg("cannot delete rows of table \"%s\" before the end of their retention period",
					get_rel_name(relid)),
			 TIMESTAMP_IS_NOEND(end) ?
			 errdetail("The retention period of a current row has not begun yet.") :
			 pg_class_aclcheck(relid, GetUserId(), ACL_SELECT_HISTORY) == ACLCHECK_OK ?
			 errdetail("There is an old version that ended at %s, but only those that ended before %s can be deleted.",
					   pstrdup(timestamptz_to_str(end)),
					   pstrdup(timestamptz_to_str(protected))) :
			 errdetail("There is an old version that did not end before %s.",
					   pstrdup(timestamptz_to_str(protected)))));
}

/*
 * CheckHistoryRetention
 *		Complain if a table is about to be dropped, but has rows that must be
 *		kept.
 *
 * It can be a system-versioned table, a history table, or a partition of one.
 */
void
CheckHistoryRetention(Relation rel)
{
	bool		history = rel->rd_rel->relversioning == RELVERSIONING_HISTORY;
	Oid			relid = RelationGetRelid(rel);
	TimestampTz protected;
	AttrNumber	attnum = 0;
	TupleTableSlot *slot;
	Snapshot	snapshot;
	TableScanDesc scan;

	/* Temporary tables must go away at the end of the session */
	if (rel->rd_rel->relversioning == RELVERSIONING_NONE ||
		rel->rd_rel->relpersistence == RELPERSISTENCE_TEMP ||
		!RELKIND_HAS_STORAGE(rel->rd_rel->relkind) ||
		RelationGetNumberOfBlocks(rel) == 0)
		return;

	relid = GetSystemVersionedTable(history ? relid : GetHistoryTable(relid));
	if (!OidIsValid(relid))
		return;
	protected = GetProtectedHistoryTime(relid);
	if (TIMESTAMP_IS_NOEND(protected))
		return;

	if (history)
	{
		FormData_pg_period period;

		if (!GetSystemPeriod(relid, &period))
			elog(ERROR, "table \"%s\" has no system-time period",
				 get_rel_name(relid));
		attnum = get_attnum(RelationGetRelid(rel),
							get_attname(relid, period.perend, false));
	}

	slot = table_slot_create(rel, NULL);
	snapshot = RegisterSnapshot(GetLatestSnapshot());
	scan = table_beginscan(rel, snapshot, 0, NULL, SO_NONE);
	while (table_scan_getnextslot(scan, ForwardScanDirection, slot))
	{
		TimestampTz end = DT_NOEND;

		CHECK_FOR_INTERRUPTS();
		if (history)
		{
			bool		isnull;

			end = DatumGetTimestampTz(slot_getattr(slot, attnum, &isnull));
			if (end < protected)
				continue;
		}
		ReportProtectedHistory(rel, end, protected);
	}
	table_endscan(scan);
	UnregisterSnapshot(snapshot);
	ExecDropSingleTupleTableSlot(slot);
}

/*
 * GetMaximumRetentionCutoff
 *		Old versions have to be deleted if they ended before the returned time.
 *
 * The minimum retention period has precedence.
 */
TimestampTz
GetMaximumRetentionCutoff(const HistoryOptions *options, TimestampTz now)
{
	TimestampTz result;

	if (!options->has_maximum)
		return DT_NOBEGIN;
	result = SubtractRetention(&options->maximum, options->maxalign,
							   HistoryTimeZone(options), now);
	return Min(result, GetMinimumRetentionCutoff(options, now));
}

/*
 * SubtractRetention
 *		Compute the time before which a retention period has begun that is over
 *		by now.
 *
 * If "align" is true, retention periods begin at the end of a year.
 *
 * The result must never move backwards, or else a version that could be
 * deleted yesterday would be protected today.  So if a month doesn't have that
 * many days, this isn't about its last day as usual, but about the first day
 * of the next month.
 */
static TimestampTz
SubtractRetention(const Interval *interval, bool align, pg_tz *tz,
				  TimestampTz now)
{
	struct pg_tm tm;
	fsec_t		fsec;
	int			offset;
	int64		months;
	int64		days;
	TimestampTz result;

	if (timestamp2tm(now, &offset, &tm, &fsec, NULL, tz) != 0)
		ereport(ERROR,
				(errcode(ERRCODE_DATETIME_VALUE_OUT_OF_RANGE),
				 errmsg("timestamp out of range")));

	months = (int64) tm.tm_year * MONTHS_PER_YEAR + tm.tm_mon - 1 -
		interval->month;
	if (months < 0)
		return DT_NOBEGIN;
	tm.tm_year = months / MONTHS_PER_YEAR;
	tm.tm_mon = months % MONTHS_PER_YEAR + 1;
	days = date2j(tm.tm_year, tm.tm_mon, 1);
	if (tm.tm_mday > day_tab[isleap(tm.tm_year)][tm.tm_mon - 1])
	{
		days += day_tab[isleap(tm.tm_year)][tm.tm_mon - 1];
		tm.tm_hour = tm.tm_min = tm.tm_sec = 0;
		fsec = 0;
	}
	else
		days += tm.tm_mday - 1;

	days -= interval->day;
	if (days < 0)
		return DT_NOBEGIN;
	j2date((int) days, &tm.tm_year, &tm.tm_mon, &tm.tm_mday);

	offset = DetermineTimeZoneOffset(&tm, tz);
	if (tm2timestamp(&tm, fsec, &offset, &result) != 0 ||
		pg_sub_s64_overflow(result, interval->time, &result) ||
		!IS_VALID_TIMESTAMP(result))
		return DT_NOBEGIN;

	if (align)
	{
		if (timestamp2tm(result, &offset, &tm, &fsec, NULL, tz) != 0)
			return DT_NOBEGIN;
		tm.tm_mon = tm.tm_mday = 1;
		tm.tm_hour = tm.tm_min = tm.tm_sec = 0;
		offset = DetermineTimeZoneOffset(&tm, tz);
		if (tm2timestamp(&tm, 0, &offset, &result) != 0)
			return DT_NOBEGIN;
	}

	return result;
}

/*
 * PartitionBoundary
 *		Return one of the points in time where partitions meet.
 *
 * Months are counted from the year 2000, days from a Monday, and smaller units
 * independently of the time zone, since there can be hours that occur twice or
 * not at all.
 */
static TimestampTz
PartitionBoundary(const Interval *interval, pg_tz *tz, int64 number)
{
	struct pg_tm tm = {0};
	int			offset;
	TimestampTz result;
	bool		valid;

	if (interval->month != 0)
	{
		int64		months = 2000 * MONTHS_PER_YEAR + number * interval->month;

		valid = months > 0 && months / MONTHS_PER_YEAR <= PG_INT32_MAX;
		tm.tm_year = months / MONTHS_PER_YEAR;
		tm.tm_mon = months % MONTHS_PER_YEAR + 1;
		tm.tm_mday = 1;
	}
	else if (interval->day != 0)
	{
		int64		days = date2j(2001, 1, 1) + number * interval->day;

		valid = days >= 0 && days <= PG_INT32_MAX;
		if (valid)
			j2date((int) days, &tm.tm_year, &tm.tm_mon, &tm.tm_mday);
	}
	else
	{
		result = (int64) (date2j(2001, 1, 1) - POSTGRES_EPOCH_JDATE) *
			USECS_PER_DAY;
		if (pg_mul_s64_overflow(number, interval->time, &number) ||
			pg_add_s64_overflow(result, number, &result) ||
			!IS_VALID_TIMESTAMP(result))
			result = number < 0 ? DT_NOBEGIN : DT_NOEND;
		return result;
	}

	if (valid && IS_VALID_JULIAN(tm.tm_year, tm.tm_mon, tm.tm_mday))
	{
		offset = DetermineTimeZoneOffset(&tm, tz);
		if (tm2timestamp(&tm, 0, &offset, &result) == 0)
			return result;
	}
	return number < 0 ? DT_NOBEGIN : DT_NOEND;
}

/*
 * GetPartitionBounds
 *		Find out which partition is the one for a given time.
 */
static void
GetPartitionBounds(const HistoryOptions *options, TimestampTz t,
				   TimestampTz *lower, TimestampTz *upper)
{
	const Interval *interval = &options->partition;
	pg_tz	   *tz = HistoryTimeZone(options);
	struct pg_tm tm;
	fsec_t		fsec;
	int			offset;
	int64		number;

	Assert(options->has_partition);

	if (timestamp2tm(t, &offset, &tm, &fsec, NULL, tz) != 0)
		ereport(ERROR,
				(errcode(ERRCODE_DATETIME_VALUE_OUT_OF_RANGE),
				 errmsg("timestamp out of range")));

	/* Get close to it */
	if (interval->month != 0)
		number = ((int64) (tm.tm_year - 2000) * MONTHS_PER_YEAR +
				  tm.tm_mon - 1) / interval->month;
	else if (interval->day != 0)
		number = (date2j(tm.tm_year, tm.tm_mon, tm.tm_mday) -
				  date2j(2001, 1, 1)) / interval->day;
	else
		number = (t - PartitionBoundary(interval, tz, 0)) / interval->time;

	/* The rest is due to rounding, or to a change of the clock at midnight */
	while (PartitionBoundary(interval, tz, number) > t)
		number--;
	while (PartitionBoundary(interval, tz, number + 1) <= t)
		number++;

	*lower = PartitionBoundary(interval, tz, number);
	*upper = PartitionBoundary(interval, tz, number + 1);
}

/*
 * PartitionLabel
 *		Get the part of the name of a partition that tells its time.
 */
static char *
PartitionLabel(const HistoryOptions *options, TimestampTz lower)
{
	const Interval *interval = &options->partition;
	pg_tz	   *tz = interval->time != 0 ? pg_tzset("GMT") :
		HistoryTimeZone(options);
	struct pg_tm tm;
	fsec_t		fsec;
	int			offset;

	if (TIMESTAMP_NOT_FINITE(lower) ||
		timestamp2tm(lower, &offset, &tm, &fsec, NULL, tz) != 0)
		return pstrdup("p");
	if (interval->month != 0 && interval->month % MONTHS_PER_YEAR == 0)
		return psprintf("p%04d", tm.tm_year);
	if (interval->month != 0)
		return psprintf("p%04d_%02d", tm.tm_year, tm.tm_mon);
	if (interval->day != 0)
		return psprintf("p%04d_%02d_%02d", tm.tm_year, tm.tm_mon, tm.tm_mday);
	return psprintf("p%04d_%02d_%02d_%02d%02d", tm.tm_year, tm.tm_mon,
					tm.tm_mday, tm.tm_hour, tm.tm_min);
}

/*
 * GetHistoryPartitions
 *		Return a list of the partitions of a history table as HistoryPartition,
 *		in the order of their bounds.  The default partition is the last one.
 */
List *
GetHistoryPartitions(Relation histrel)
{
	PartitionDesc partdesc = RelationGetPartitionDesc(histrel, false);
	PartitionBoundInfo boundinfo = partdesc->boundinfo;
	List	   *result = NIL;
	HistoryPartition *part;

	if (partdesc->nparts == 0)
		return NIL;

	/* indexes[i] is the partition below the bound i, and above the previous */
	for (int i = 0; i <= boundinfo->ndatums; i++)
	{
		if (boundinfo->indexes[i] < 0)
			continue;
		part = palloc0_object(HistoryPartition);
		part->relid = partdesc->oids[boundinfo->indexes[i]];
		if (i == 0 ||
			boundinfo->kind[i - 1][0] != PARTITION_RANGE_DATUM_VALUE)
			TIMESTAMP_NOBEGIN(part->lower);
		else
			part->lower = DatumGetTimestampTz(boundinfo->datums[i - 1][0]);
		if (i == boundinfo->ndatums ||
			boundinfo->kind[i][0] != PARTITION_RANGE_DATUM_VALUE)
			TIMESTAMP_NOEND(part->upper);
		else
			part->upper = DatumGetTimestampTz(boundinfo->datums[i][0]);
		result = lappend(result, part);
	}

	if (partition_bound_has_default(boundinfo))
	{
		part = palloc0_object(HistoryPartition);
		part->relid = partdesc->oids[boundinfo->default_index];
		TIMESTAMP_NOBEGIN(part->lower);
		TIMESTAMP_NOEND(part->upper);
		part->isdefault = true;
		result = lappend(result, part);
	}

	return result;
}

/*
 * LockDefaultHistoryPartition
 *		Lock the default partition of a history table.
 *
 * From then on, nobody can add a partition.  The caller must have a lock on the
 * history table that keeps others from dropping partitions.
 */
void
LockDefaultHistoryPartition(Relation histrel, LOCKMODE lockmode)
{
	Oid			relid = get_default_oid_from_partdesc(RelationGetPartitionDesc(histrel, false));

	if (OidIsValid(relid))
		LockRelationOid(relid, lockmode);
}

/*
 * makeBoundValue
 *		Make the parse tree for a bound of a partition.
 */
static Node *
makeBoundValue(TimestampTz t)
{
	A_Const    *n = makeNode(A_Const);

	/* This is in ISO format with an offset, so it doesn't lose anything */
	n->val.sval.type = T_String;
	n->val.sval.sval = pstrdup(timestamptz_to_str(t));
	n->location = -1;
	return (Node *) n;
}

/*
 * CreateHistoryPartition
 *		Create a partition of a history table, and return its OID.
 *
 * The caller has to deal with rows in the default partition that belong to the
 * new one.  This takes an exclusive lock on the history table.
 */
static Oid
CreateHistoryPartition(Oid histrelid, const char *label, bool isdefault,
					   TimestampTz lower, TimestampTz upper)
{
	char	   *histname = get_rel_name(histrelid);
	Oid			namespaceId = get_rel_namespace(histrelid);
	char	   *nspname = get_namespace_name(namespaceId);
	CreateStmt *stmt = makeNode(CreateStmt);
	PartitionBoundSpec *bound = makeNode(PartitionBoundSpec);
	Relation	histrel;
	Oid			ownerId;
	ObjectAddress address;
	Datum		toast_options;

	histrel = table_open(histrelid, AccessExclusiveLock);
	ownerId = histrel->rd_rel->relowner;
	stmt->relation = makeRangeVar(nspname,
								  ChooseRelationName(histname, NULL, label,
													 namespaceId, false), -1);
	stmt->relation->relpersistence = histrel->rd_rel->relpersistence;
	table_close(histrel, NoLock);

	bound->strategy = PARTITION_STRATEGY_RANGE;
	bound->is_default = isdefault;
	bound->location = -1;
	if (!isdefault)
	{
		bound->lowerdatums = list_make1(makeBoundValue(lower));
		bound->upperdatums = list_make1(makeBoundValue(upper));
	}

	stmt->inhRelations = list_make1(makeRangeVar(nspname, histname, -1));
	stmt->partbound = bound;
	stmt->oncommit = ONCOMMIT_NOOP;

	address = DefineRelation(stmt, RELKIND_RELATION, ownerId, NULL, NULL);
	CommandCounterIncrement();

	toast_options = transformRelOptions((Datum) 0, NIL, "toast", NULL,
										true, false);
	NewRelationCreateToastTable(address.objectId, toast_options);
	CommandCounterIncrement();

	/* If it isn't in use yet, that comes later for all partitions */
	if (get_rel_versioning(histrelid) == RELVERSIONING_HISTORY)
	{
		SetRelationVersioning(address.objectId, RELVERSIONING_HISTORY);
		CommandCounterIncrement();
		CopyHistoryReplicaIdentity(histrelid, address.objectId);
	}

	return address.objectId;
}

/*
 * CreateDefaultHistoryPartition
 *		Create the default partition of a new history table.
 */
void
CreateDefaultHistoryPartition(Oid histrelid)
{
	(void) CreateHistoryPartition(histrelid, "default", true, 0, 0);
}

/*
 * CreateHistoryPartitions
 *		Create those partitions for the present and the near future that don't
 *		exist yet.
 */
void
CreateHistoryPartitions(Oid histrelid, const HistoryOptions *options)
{
	TimestampTz t = GetCurrentTimestamp();

	for (int i = 0; i <= FUTURE_PARTITIONS; i++)
	{
		TimestampTz lower;
		TimestampTz upper;

		GetPartitionBounds(options, t, &lower, &upper);
		(void) CreateMissingPartitions(histrelid, options, lower, upper);
		if (TIMESTAMP_IS_NOEND(upper))
			break;
		t = upper;
	}
}

/*
 * CopyHistoryPartitions
 *		Create the same partitions that another history table has.
 */
void
CopyHistoryPartitions(Oid histrelid, Relation from)
{
	CreateDefaultHistoryPartition(histrelid);
	foreach_ptr(HistoryPartition, part, GetHistoryPartitions(from))
	{
		if (!part->isdefault)
			(void) CreateHistoryPartition(histrelid, "p", false,
										  part->lower, part->upper);
	}
}

/*
 * FindMissingPartitions
 *		Find out which partitions are missing for the given range.
 *
 * If there are partitions in that range already, because the interval was
 * changed or the user has created them, there can be gaps between them.
 * Returns a list of HistoryPartition without OIDs.
 */
static List *
FindMissingPartitions(List *parts, TimestampTz lower, TimestampTz upper)
{
	List	   *gaps = NIL;
	TimestampTz t = lower;

	foreach_ptr(HistoryPartition, part, parts)
	{
		HistoryPartition *gap;

		if (part->isdefault || part->upper <= t || part->lower >= upper)
			continue;
		if (part->lower > t)
		{
			gap = palloc0_object(HistoryPartition);
			gap->lower = t;
			gap->upper = part->lower;
			gaps = lappend(gaps, gap);
		}
		t = part->upper;
	}
	if (t < upper)
	{
		HistoryPartition *gap = palloc0_object(HistoryPartition);

		gap->lower = t;
		gap->upper = upper;
		gaps = lappend(gaps, gap);
	}

	return gaps;
}

/*
 * CreateMissingPartitions
 *		Create the partitions that are missing for the given range.
 *
 * Returns whether anything had to be done.  "options" are just for the names.
 */
static bool
CreateMissingPartitions(Oid histrelid, const HistoryOptions *options,
						TimestampTz lower, TimestampTz upper)
{
	Relation	histrel = table_open(histrelid, AccessShareLock);
	List	   *parts = GetHistoryPartitions(histrel);
	Oid			defaultrelid = InvalidOid;
	List	   *gaps;
	Relation	defaultrel;

	foreach_ptr(HistoryPartition, part, parts)
	{
		if (part->isdefault)
			defaultrelid = part->relid;
	}
	gaps = FindMissingPartitions(parts, lower, upper);
	table_close(histrel, NoLock);

	if (gaps == NIL)
		return false;

	/*
	 * Take the lock on the partitioned table first, like everybody else.  The
	 * maintenance has it already, see LockHistoryForMaintenance(), and
	 * otherwise the history has just been created or is locked anyway.
	 */
	LockRelationOid(histrelid, AccessExclusiveLock);
	defaultrel = OidIsValid(defaultrelid) ?
		table_open(defaultrelid, AccessExclusiveLock) : NULL;
	foreach_ptr(HistoryPartition, gap, gaps)
	{
		Tuplestorestate *store = NULL;
		Oid			partrelid;

		if (defaultrel)
			store = TakeRowsFromDefault(defaultrel, gap->lower, gap->upper);
		partrelid = CreateHistoryPartition(histrelid,
										   PartitionLabel(options, gap->lower),
										   false, gap->lower, gap->upper);
		if (store)
			InsertTakenRows(partrelid, defaultrel, store);
	}
	if (defaultrel)
		table_close(defaultrel, NoLock);

	return true;
}

/*
 * HistoryEndAttno
 *		Return the column for the end of system time in the partition of a
 *		history table.
 */
static AttrNumber
HistoryEndAttno(Oid relid)
{
	Oid			histrelid = llast_oid(get_partition_ancestors(relid));
	Relation	histrel = table_open(histrelid, NoLock);
	AttrNumber	attnum = get_partition_col_attnum(RelationGetPartitionKey(histrel), 0);
	AttrNumber	result = get_attnum(relid, get_attname(histrelid, attnum, false));

	table_close(histrel, NoLock);
	return result;
}

/*
 * TakeRowsFromDefault
 *		Delete the rows for the given range from the default partition, and
 *		return them.
 *
 * Returns NULL if there are none.
 */
static Tuplestorestate *
TakeRowsFromDefault(Relation defaultrel, TimestampTz lower, TimestampTz upper)
{
	Tuplestorestate *store = NULL;
	AttrNumber	attnum = HistoryEndAttno(RelationGetRelid(defaultrel));
	TupleTableSlot *slot;
	Snapshot	snapshot;
	TableScanDesc scan;
	ScanKeyData key[2];

	if (RelationGetNumberOfBlocks(defaultrel) == 0)
		return NULL;

	ScanKeyInit(&key[0], attnum, BTGreaterEqualStrategyNumber,
				F_TIMESTAMPTZ_GE, TimestampTzGetDatum(lower));
	ScanKeyInit(&key[1], attnum, BTLessStrategyNumber,
				F_TIMESTAMPTZ_LT, TimestampTzGetDatum(upper));

	slot = table_slot_create(defaultrel, NULL);
	snapshot = RegisterSnapshot(GetLatestSnapshot());
	scan = table_beginscan(defaultrel, snapshot, 2, key, SO_NONE);
	while (table_scan_getnextslot(scan, ForwardScanDirection, slot))
	{
		CHECK_FOR_INTERRUPTS();
		if (store == NULL)
			store = tuplestore_begin_heap(false, false, maintenance_work_mem);
		tuplestore_puttupleslot(store, slot);
		simple_table_tuple_delete(defaultrel, &slot->tts_tid, snapshot);
	}
	table_endscan(scan);
	UnregisterSnapshot(snapshot);
	ExecDropSingleTupleTableSlot(slot);
	CommandCounterIncrement();

	return store;
}

/*
 * InsertTakenRows
 *		Insert the rows from TakeRowsFromDefault() into the new partition.
 */
static void
InsertTakenRows(Oid partrelid, Relation defaultrel, Tuplestorestate *store)
{
	Relation	partrel = table_open(partrelid, AccessExclusiveLock);
	EState	   *estate = CreateExecutorState();
	ResultRelInfo *resultRelInfo = makeNode(ResultRelInfo);
	TupleTableSlot *fromslot = MakeSingleTupleTableSlot(RelationGetDescr(defaultrel),
														&TTSOpsMinimalTuple);
	TupleTableSlot *toslot = table_slot_create(partrel, NULL);
	TupleConversionMap *map = convert_tuples_by_name(RelationGetDescr(defaultrel),
													 RelationGetDescr(partrel));
	BulkInsertState bistate = GetBulkInsertState();
	CommandId	cid = GetCurrentCommandId(true);

	InitResultRelInfo(resultRelInfo, partrel, 0, NULL, 0);
	ExecOpenIndices(resultRelInfo, false);
	while (tuplestore_gettupleslot(store, true, false, fromslot))
	{
		CHECK_FOR_INTERRUPTS();
		ResetPerTupleExprContext(estate);
		if (map)
			execute_attr_map_slot(map->attrMap, fromslot, toslot);
		else
			ExecCopySlot(toslot, fromslot);
		table_tuple_insert(partrel, toslot, cid, 0, bistate);
		(void) ExecInsertIndexTuples(resultRelInfo, estate, 0, toslot, NIL,
									 NULL);
	}
	ExecCloseIndices(resultRelInfo);
	FreeBulkInsertState(bistate);
	ExecDropSingleTupleTableSlot(fromslot);
	ExecDropSingleTupleTableSlot(toslot);
	FreeExecutorState(estate);
	tuplestore_end(store);
	table_close(partrel, NoLock);
	CommandCounterIncrement();
}

/*
 * FindOldestEnd
 *		Find the earliest end of system time in a partition of a history table.
 */
static bool
FindOldestEnd(Relation rel, TimestampTz *oldest)
{
	AttrNumber	attnum = HistoryEndAttno(RelationGetRelid(rel));
	TupleTableSlot *slot;
	Snapshot	snapshot;
	TableScanDesc scan;
	bool		found = false;

	if (RelationGetNumberOfBlocks(rel) == 0)
		return false;

	slot = table_slot_create(rel, NULL);
	snapshot = RegisterSnapshot(GetLatestSnapshot());
	scan = table_beginscan(rel, snapshot, 0, NULL, SO_NONE);
	while (table_scan_getnextslot(scan, ForwardScanDirection, slot))
	{
		bool		isnull;
		TimestampTz end = DatumGetTimestampTz(slot_getattr(slot, attnum,
														   &isnull));

		CHECK_FOR_INTERRUPTS();
		if (!found || end < *oldest)
			*oldest = end;
		found = true;
	}
	table_endscan(scan);
	UnregisterSnapshot(snapshot);
	ExecDropSingleTupleTableSlot(slot);

	return found;
}

/*
 * HistoryTableIsEmpty
 *		Is there no row in a table that anybody could see from now on?
 */
bool
HistoryTableIsEmpty(Relation rel)
{
	TupleTableSlot *slot;
	Snapshot	snapshot;
	TableScanDesc scan;
	bool		result;

	if (RelationGetNumberOfBlocks(rel) == 0)
		return true;

	slot = table_slot_create(rel, NULL);
	snapshot = RegisterSnapshot(GetLatestSnapshot());
	scan = table_beginscan(rel, snapshot, 0, NULL, SO_NONE);
	result = !table_scan_getnextslot(scan, ForwardScanDirection, slot);
	table_endscan(scan);
	UnregisterSnapshot(snapshot);
	ExecDropSingleTupleTableSlot(slot);

	return result;
}

/*
 * HistoryTableIsRemovable
 *		Is there no row in a table that any transaction could still see?
 *
 * Unlike HistoryTableIsEmpty(), this takes care of transactions that have an
 * older snapshot, and still see rows that have been deleted since then.  A
 * partition that was emptied like with TRUNCATE has no such rows.
 */
static bool
HistoryTableIsRemovable(Relation rel)
{
	TupleTableSlot *slot;
	SnapshotData snapshot;
	TableScanDesc scan;
	bool		result;

	if (RelationGetNumberOfBlocks(rel) == 0)
		return true;

	/* This gets the current horizon, rather than one from an earlier command */
	(void) GetOldestNonRemovableTransactionId(rel);

	slot = table_slot_create(rel, NULL);
	InitNonVacuumableSnapshot(snapshot, GlobalVisTestFor(rel));
	scan = table_beginscan(rel, &snapshot, 0, NULL, SO_NONE);
	result = !table_scan_getnextslot(scan, ForwardScanDirection, slot);
	table_endscan(scan);
	ExecDropSingleTupleTableSlot(slot);

	return result;
}

/*
 * GetHistoriesToMaintain
 *		Return the OIDs of all tables whose history might need maintenance.
 */
List *
GetHistoriesToMaintain(void)
{
	Relation	pg_system_versioning = table_open(SystemVersioningRelationId,
												  AccessShareLock);
	SysScanDesc scan;
	HeapTuple	tuple;
	List	   *result = NIL;

	scan = systable_beginscan(pg_system_versioning, InvalidOid, false, NULL, 0,
							  NULL);
	while (HeapTupleIsValid(tuple = systable_getnext(scan)))
	{
		Oid			relid = ((Form_pg_system_versioning) GETSTRUCT(tuple))->svrelid;

		/* We can't access temporary tables of others */
		if ((heap_attisnull(tuple, Anum_pg_system_versioning_svpartition, NULL) &&
			 heap_attisnull(tuple, Anum_pg_system_versioning_svmaximum, NULL)) ||
			get_rel_persistence(relid) == RELPERSISTENCE_TEMP)
			continue;
		result = lappend_oid(result, relid);
	}
	systable_endscan(scan);
	table_close(pg_system_versioning, AccessShareLock);

	return result;
}

/*
 * NeedsPartitionMaintenance
 *		Is there anything to do for MaintainPartitions()?
 *
 * This keeps no locks.
 */
static bool
NeedsPartitionMaintenance(Oid histrelid, const HistoryOptions *options)
{
	Relation	histrel = table_open(histrelid, AccessShareLock);
	List	   *parts = GetHistoryPartitions(histrel);
	TimestampTz t = GetCurrentTimestamp();
	TimestampTz present;
	TimestampTz lower;
	TimestampTz upper;
	bool		result = false;

	GetPartitionBounds(options, t, &present, &upper);
	for (int i = 0; i <= FUTURE_PARTITIONS && !result; i++)
	{
		GetPartitionBounds(options, t, &lower, &upper);
		result = FindMissingPartitions(parts, lower, upper) != NIL;
		if (TIMESTAMP_IS_NOEND(upper))
			break;
		t = upper;
	}

	foreach_ptr(HistoryPartition, part, parts)
	{
		Relation	partrel;

		if (result)
			break;
		if (!part->isdefault && part->upper > present)
			continue;

		partrel = table_open(part->relid, AccessShareLock);
		if (!part->isdefault)
			result = HistoryTableIsRemovable(partrel);
		else if (FindOldestEnd(partrel, &t))
		{
			GetPartitionBounds(options, t, &lower, &upper);
			result = FindMissingPartitions(parts, lower, upper) != NIL;
		}
		table_close(partrel, AccessShareLock);
	}
	table_close(histrel, AccessShareLock);

	return result;
}

/*
 * OpenForMaintenance
 *		Open a table whose history needs maintenance, and get its options.
 *
 * Returns NULL if there is nothing to do for "steps", perhaps because the
 * table has been changed or dropped in the meantime.
 */
static Relation
OpenForMaintenance(Oid relid, int steps,
				   FormData_pg_system_versioning *versioning,
				   HistoryOptions *options)
{
	/* This keeps the table from losing its system versioning */
	Relation	rel = try_table_open(relid, AccessShareLock);

	if (rel == NULL)
		return NULL;
	if (GetSystemVersioning(relid, versioning) &&
		GetHistoryOptions(relid, options) &&
		((options->has_maximum && (steps & HISTORY_MAINT_ROWS)) ||
		 (options->has_partition && (steps & HISTORY_MAINT_PARTITIONS))))
		return rel;

	table_close(rel, AccessShareLock);
	return NULL;
}

/*
 * LockHistoryForMaintenance
 *		Open a table for maintenance like OpenForMaintenance(), and lock its
 *		history exclusively if its partitions have to be changed.
 *
 * Somebody who has changed the table has locks on both the table and its
 * history, and might want a stronger lock on the table next, for example for
 * ALTER TABLE.  So we mustn't have the table locked while we wait for the lock
 * on the history, nor the other way round.
 *
 * If our own transaction has a lock on one of them from before, we can't give
 * that up, and there can be a deadlock as with any other lock upgrade.
 */
static Relation
LockHistoryForMaintenance(Oid relid, int steps,
						  FormData_pg_system_versioning *versioning,
						  HistoryOptions *options, bool *locked)
{
	Oid			lockedrelid = InvalidOid;

	for (;;)
	{
		Relation	rel;
		Oid			histrelid;

		CHECK_FOR_INTERRUPTS();

		/* If we have locked the history, don't wait for the table */
		if (OidIsValid(lockedrelid) &&
			!ConditionalLockRelationOid(relid, AccessShareLock))
		{
			UnlockRelationOid(lockedrelid, AccessExclusiveLock);
			lockedrelid = InvalidOid;
		}
		rel = OpenForMaintenance(relid, steps, versioning, options);
		if (OidIsValid(lockedrelid))
			UnlockRelationOid(relid, AccessShareLock);

		/* Did we wait for the right history, if any? */
		histrelid = rel ? versioning->svhistrelid : InvalidOid;
		*locked = OidIsValid(lockedrelid) && lockedrelid == histrelid;
		if (*locked)
			return rel;
		if (OidIsValid(lockedrelid))
			UnlockRelationOid(lockedrelid, AccessExclusiveLock);
		lockedrelid = InvalidOid;

		if (rel == NULL ||
			!options->has_partition || !(steps & HISTORY_MAINT_PARTITIONS) ||
			!NeedsPartitionMaintenance(histrelid, options))
			return rel;

		*locked = ConditionalLockRelationOid(histrelid, AccessExclusiveLock);
		if (*locked)
			return rel;

		table_close(rel, AccessShareLock);
		LockRelationOid(histrelid, AccessExclusiveLock);
		lockedrelid = histrelid;
	}
}

/*
 * MaintainHistory
 *		Delete what is older than the maximum retention period, create the
 *		partitions that will be needed soon, and drop those that are empty.
 *
 * "steps" tells which of this to do, as a combination of HISTORY_MAINT_xxx.
 * "automatic" is true if this is done by autovacuum.  Then others have
 * precedence, so we don't wait for them for long.
 */
void
MaintainHistory(Oid relid, int steps, bool automatic)
{
	Relation	rel;
	FormData_pg_system_versioning versioning;
	HistoryOptions options;
	Oid			save_userid;
	int			save_sec_context;
	int			save_nestlevel;
	bool		locked;

	save_nestlevel = NewGUCNestLevel();
	if (automatic)
		(void) set_config_option("lock_timeout", HISTORY_LOCK_TIMEOUT,
								 PGC_USERSET, PGC_S_SESSION,
								 GUC_ACTION_SAVE, true, 0, false);

	/* Only one at a time */
	LockDatabaseObject(SystemVersioningRelationId, relid, 0,
					   ShareUpdateExclusiveLock);

	rel = LockHistoryForMaintenance(relid, steps, &versioning, &options,
									&locked);
	if (rel == NULL)
	{
		AtEOXact_GUC(false, save_nestlevel);
		return;
	}

	/*
	 * There can be functions of the owner in indexes.  Temporary tables can't
	 * be created in a security-restricted operation, but they can only be our
	 * own.
	 */
	GetUserIdAndSecContext(&save_userid, &save_sec_context);
	SetUserIdAndSecContext(rel->rd_rel->relowner,
						   save_sec_context | SECURITY_NOFORCE_RLS |
						   (RelationUsesLocalBuffers(rel) ? 0 :
							SECURITY_RESTRICTED_OPERATION));
	RestrictSearchPath();

	if (options.has_maximum && (steps & HISTORY_MAINT_ROWS))
	{
		TimestampTz now = GetCurrentTimestamp();
		TimestampTz cutoff = GetMaximumRetentionCutoff(&options, now);

		/*
		 * Usually, there is something to delete at any time.  For autovacuum,
		 * once a day is enough, unless the retention period is so short that
		 * it matters.
		 */
		if (automatic &&
			(options.maximum.month != 0 || options.maximum.day != 0))
		{
			struct pg_tm tm;
			fsec_t		fsec;
			int			offset;
			pg_tz	   *tz = HistoryTimeZone(&options);

			if (!TIMESTAMP_NOT_FINITE(cutoff) &&
				timestamp2tm(cutoff, &offset, &tm, &fsec, NULL, tz) == 0)
			{
				tm.tm_hour = tm.tm_min = tm.tm_sec = 0;
				offset = DetermineTimeZoneOffset(&tm, tz);
				if (tm2timestamp(&tm, 0, &offset, &now) == 0)
					cutoff = Min(cutoff, now);
			}
		}

		if (!TIMESTAMP_NOT_FINITE(cutoff))
			DeleteExpiredRows(relid, cutoff);
	}

	if (options.has_partition && (steps & HISTORY_MAINT_PARTITIONS))
	{
		/*
		 * If the need for this has just come up, the history isn't locked
		 * yet.  Now that we have a lock on the table, we can't wait for that.
		 * Then it's left for the next time.
		 */
		if (!locked && NeedsPartitionMaintenance(versioning.svhistrelid, &options))
			locked = ConditionalLockRelationOid(versioning.svhistrelid,
												AccessExclusiveLock);
		if (locked)
			MaintainPartitions(versioning.svhistrelid, &options);
	}

	AtEOXact_GUC(false, save_nestlevel);
	SetUserIdAndSecContext(save_userid, save_sec_context);
	table_close(rel, NoLock);
}

/*
 * DeleteExpiredRows
 *		Delete all old versions that ended before the given time.
 */
static void
DeleteExpiredRows(Oid relid, TimestampTz cutoff)
{
	char	   *query;

	query = psprintf("DELETE HISTORY FROM %s BEFORE SYSTEM_TIME %s",
					 quote_qualified_identifier(get_namespace_name(get_rel_namespace(relid)),
												get_rel_name(relid)),
					 quote_literal_cstr(timestamptz_to_str(cutoff - 1)));

	PushActiveSnapshot(GetLatestSnapshot());
	SPI_connect();
	in_history_maintenance = true;
	PG_TRY();
	{
		if (SPI_execute(query, false, 0) != SPI_OK_DELETE)
			elog(ERROR, "SPI_execute failed: %s", query);
	}
	PG_FINALLY();
	{
		in_history_maintenance = false;
	}
	PG_END_TRY();
	if (SPI_finish() != SPI_OK_FINISH)
		elog(ERROR, "SPI_finish failed");
	PopActiveSnapshot();
	CommandCounterIncrement();
}

/*
 * MaintainPartitions
 *		Subroutine of MaintainHistory() for the partitions of a history table.
 *
 * The caller has an exclusive lock on the history table.
 */
static void
MaintainPartitions(Oid histrelid, const HistoryOptions *options)
{
	Relation	histrel;
	List	   *parts;
	Oid			defaultrelid = InvalidOid;
	TimestampTz lower;
	TimestampTz upper;

	Assert(CheckRelationOidLockedByMe(histrelid, AccessExclusiveLock, false));

	/* First of all what others are waiting for */
	CreateHistoryPartitions(histrelid, options);

	histrel = table_open(histrelid, NoLock);
	parts = GetHistoryPartitions(histrel);
	table_close(histrel, NoLock);

	/* Partitions of the past that are empty, probably because of a deletion */
	GetPartitionBounds(options, GetCurrentTimestamp(), &lower, &upper);
	foreach_ptr(HistoryPartition, part, parts)
	{
		Relation	partrel;
		bool		drop;
		ObjectAddress address;

		if (part->isdefault)
		{
			defaultrelid = part->relid;
			continue;
		}
		if (part->upper > lower)
			continue;
		partrel = table_open(part->relid, AccessExclusiveLock);
		drop = HistoryTableIsRemovable(partrel);
		table_close(partrel, NoLock);
		if (!drop)
			continue;
		ObjectAddressSet(address, RelationRelationId, part->relid);
		performDeletion(&address, DROP_RESTRICT, PERFORM_DELETION_INTERNAL);
	}
	CommandCounterIncrement();

	/* Rows in the default partition that are from another time */
	for (int i = 0; OidIsValid(defaultrelid) && i < MAX_OLD_PARTITIONS; i++)
	{
		Relation	defaultrel = table_open(defaultrelid, AccessShareLock);
		TimestampTz oldest;
		bool		found = FindOldestEnd(defaultrel, &oldest);

		table_close(defaultrel, NoLock);
		if (!found)
			break;
		GetPartitionBounds(options, oldest, &lower, &upper);
		if (!CreateMissingPartitions(histrelid, options, lower, upper))
			break;
	}
}

/*
 * pg_maintain_history(table)
 *		Do what autovacuum does from time to time.
 */
Datum
pg_maintain_history(PG_FUNCTION_ARGS)
{
	Oid			relid = PG_GETARG_OID(0);
	char	   *relname = get_rel_name(relid);
	FormData_pg_system_versioning versioning;
	AclResult	aclresult;

	if (relname == NULL)
		ereport(ERROR,
				(errcode(ERRCODE_UNDEFINED_TABLE),
				 errmsg("relation with OID %u does not exist", relid)));
	if (!GetSystemVersioning(relid, &versioning))
		ereport(ERROR,
				(errcode(ERRCODE_WRONG_OBJECT_TYPE),
				 errmsg("table \"%s\" does not have system versioning",
						relname)));
	if (versioning.svrelid != relid)
		ereport(ERROR,
				(errcode(ERRCODE_WRONG_OBJECT_TYPE),
				 errmsg("cannot maintain the history of partition \"%s\" alone",
						relname),
				 errhint("Use the partitioned table \"%s\" instead.",
						 get_rel_name(versioning.svrelid))));
	aclresult = pg_class_aclcheck(relid, GetUserId(), ACL_MAINTAIN);
	if (aclresult != ACLCHECK_OK)
		aclcheck_error(aclresult, get_relkind_objtype(get_rel_relkind(relid)),
					   relname);
	PreventCommandIfReadOnly("pg_maintain_history()");

	MaintainHistory(relid, HISTORY_MAINT_ROWS | HISTORY_MAINT_PARTITIONS, false);

	PG_RETURN_VOID();
}

/*
 * pg_stat_get_history_start(history table)
 *		Return the start of system time of the oldest version, for
 *		pg_stat_history.
 *
 * This only looks at the statistics of the column, so it isn't exact.  Finding
 * the real value would mean to read the whole table, since there is no index
 * for that.
 */
Datum
pg_stat_get_history_start(PG_FUNCTION_ARGS)
{
	Oid			histrelid = PG_GETARG_OID(0);
	Oid			relid = GetSystemVersionedTable(histrelid);
	FormData_pg_period period;
	char	   *colname;
	TimestampTz result = DT_NOEND;
	Oid			ltopr;

	/* It's a value from the table */
	if (!OidIsValid(relid) || !GetSystemPeriod(relid, &period) ||
		(!has_privs_of_role(GetUserId(), ROLE_PG_READ_ALL_STATS) &&
		 pg_class_aclcheck(relid, GetUserId(), ACL_SELECT_HISTORY) != ACLCHECK_OK))
		PG_RETURN_NULL();
	colname = get_attname(relid, period.perstart, true);
	if (colname == NULL)
		PG_RETURN_NULL();
	ltopr = lookup_type_cache(TIMESTAMPTZOID, TYPECACHE_LT_OPR)->lt_opr;

	foreach_oid(partrelid, find_all_inheritors(histrelid, NoLock, NULL))
	{
		HeapTuple	tuple;
		AttStatsSlot sslot;

		tuple = SearchSysCache3(STATRELATTINH, ObjectIdGetDatum(partrelid),
								Int16GetDatum(get_attnum(partrelid, colname)),
								BoolGetDatum(false));
		if (!HeapTupleIsValid(tuple))
			continue;
		if (get_attstatsslot(&sslot, tuple, STATISTIC_KIND_HISTOGRAM, ltopr,
							 ATTSTATSSLOT_VALUES))
		{
			if (sslot.nvalues > 0)
				result = Min(result, DatumGetTimestampTz(sslot.values[0]));
			free_attstatsslot(&sslot);
		}
		if (get_attstatsslot(&sslot, tuple, STATISTIC_KIND_MCV, InvalidOid,
							 ATTSTATSSLOT_VALUES))
		{
			for (int i = 0; i < sslot.nvalues; i++)
				result = Min(result, DatumGetTimestampTz(sslot.values[i]));
			free_attstatsslot(&sslot);
		}
		ReleaseSysCache(tuple);
	}

	if (TIMESTAMP_IS_NOEND(result))
		PG_RETURN_NULL();
	PG_RETURN_TIMESTAMPTZ(result);
}
