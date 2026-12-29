/*-------------------------------------------------------------------------
 *
 * historycmds.h
 *	  prototypes for historycmds.c.
 *
 *
 * Portions Copyright (c) 1996-2026, PostgreSQL Global Development Group
 * Portions Copyright (c) 1994, Regents of the University of California
 *
 * src/include/commands/historycmds.h
 *
 *-------------------------------------------------------------------------
 */
#ifndef HISTORYCMDS_H
#define HISTORYCMDS_H

#include "executor/execVersioning.h"
#include "nodes/parsenodes.h"
#include "utils/relcache.h"

/* GUC variable */
extern PGDLLIMPORT bool log_history_changes;

/* Is it the system that deletes old versions? */
extern bool in_history_maintenance;

extern void RecordHistoryChange(HistoryChange *change,
								HistoryChangeCounts *counts);
extern void PreCommit_HistoryChanges(void);
extern void LockCurrentPartitions(Oid relid);
extern void AtEOXact_HistoryChanges(void);
extern void TransferHistoryErasures(Oid fromrelid, Oid torelid, bool copy);

/* in historycheck.c */
extern void CheckSystemVersioning(Oid relid, Oid histrelid, bool keys,
								  bool extrarow);
extern bool HistoryMatchesKey(Relation rel, Oid histrelid, Oid indexoid);
extern List *InvalidHistoryKeys(Relation rel);
extern void CheckNewHistoryKey(Oid indexoid);
extern bool HistorySatisfiesKeys(Relation rel, Oid histrelid);

#endif							/* HISTORYCMDS_H */
