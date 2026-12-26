/*-------------------------------------------------------------------------
 *
 * historymaint.h
 *	  prototypes for historymaint.c.
 *
 *
 * Portions Copyright (c) 1996-2026, PostgreSQL Global Development Group
 * Portions Copyright (c) 1994, Regents of the University of California
 *
 * src/include/commands/historymaint.h
 *
 *-------------------------------------------------------------------------
 */
#ifndef HISTORYMAINT_H
#define HISTORYMAINT_H

#include "catalog/pg_system_versioning.h"
#include "storage/lockdefs.h"
#include "utils/relcache.h"

/*
 * A partition of a history table
 */
typedef struct HistoryPartition
{
	Oid			relid;
	TimestampTz lower;			/* rows whose system time ends in [lower, */
	TimestampTz upper;			/* upper); not for the default partition */
	bool		isdefault;
} HistoryPartition;

extern void CheckHistoryOptions(const HistoryOptions *options);
extern TimestampTz GetMinimumRetentionCutoff(const HistoryOptions *options,
											 TimestampTz now);
extern TimestampTz GetMaximumRetentionCutoff(const HistoryOptions *options,
											 TimestampTz now);

extern TimestampTz GetProtectedHistoryTime(Oid relid);
pg_noreturn extern void ReportProtectedHistory(Relation rel, TimestampTz end,
											   TimestampTz protected);
extern void CheckHistoryRetention(Relation rel);

extern List *GetHistoryPartitions(Relation histrel);
extern void LockDefaultHistoryPartition(Relation histrel, LOCKMODE lockmode);
extern void CreateDefaultHistoryPartition(Oid histrelid);
extern void CreateHistoryPartitions(Oid histrelid,
									const HistoryOptions *options);
extern void CopyHistoryPartitions(Oid histrelid, Relation from);

extern bool HistoryTableIsEmpty(Relation rel);

/* What MaintainHistory() can do */
#define HISTORY_MAINT_ROWS			0x01	/* delete expired rows */
#define HISTORY_MAINT_PARTITIONS	0x02	/* create and drop partitions */

extern void MaintainHistory(Oid relid, int steps, bool automatic);
extern List *GetHistoriesToMaintain(void);

#endif							/* HISTORYMAINT_H */
