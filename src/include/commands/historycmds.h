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

/* GUC variable */
extern PGDLLIMPORT bool log_history_changes;

extern void RecordHistoryChange(HistoryChange *change,
								HistoryChangeCounts *counts);
extern void PreCommit_HistoryChanges(void);
extern void AtEOXact_HistoryChanges(void);
extern void TransferHistoryErasures(Oid fromrelid, Oid torelid, bool copy);

#endif							/* HISTORYCMDS_H */
