/*-------------------------------------------------------------------------
 *
 * execVersioning.h
 *	  prototypes for execVersioning.c
 *
 * Portions Copyright (c) 1996-2026, PostgreSQL Global Development Group
 * Portions Copyright (c) 1994, Regents of the University of California
 *
 * src/include/executor/execVersioning.h
 *
 *-------------------------------------------------------------------------
 */
#ifndef EXECVERSIONING_H
#define EXECVERSIONING_H

#include "nodes/execnodes.h"

/* Does this relation have system versioning? */
#define RelationIsSystemVersioned(rel) \
	((rel)->rd_rel->relversioning == RELVERSIONING_CURRENT)

/* GUC variable: the user that an application works for */
extern PGDLLIMPORT char *client_userid;

extern bool IndexHasHistoryKey(Relation index);

/*
 * What DELETE HISTORY, REDACT HISTORY or ERASE did
 */
typedef struct HistoryChangeCounts
{
	int64		ncurrent;		/* number of current rows */
	int64		nhistory;		/* number of old versions */
	int64		nremoved;		/* how many of them were in partitions that
								 * have been emptied as a whole */
	TimestampTz start;			/* lowest start of system time of them */
	TimestampTz end;			/* highest end of the old versions */
	List	   *relids;			/* OIDs of the tables with changes */
	TimestampTz protected;		/* old versions that end at this time or later
								 * must be kept */
} HistoryChangeCounts;

extern void ExecVersioningAbandonChange(ResultRelInfo *resultRelInfo);
extern void ExecVersioningBeginChange(ResultRelInfo *resultRelInfo,
									  EState *estate, ItemPointer tupleid,
									  bool replace);
extern TimestampTz ExecVersioningPrepareChange(ResultRelInfo *resultRelInfo,
											   EState *estate,
											   ItemPointer tupleid);
extern void ExecVersioningAdjustTime(ResultRelInfo *resultRelInfo,
									 TimestampTz systemtime);
extern TimestampTz ExecVersioningGetRowStart(ResultRelInfo *resultRelInfo,
											 EState *estate,
											 TupleTableSlot *slot);
extern void ExecVersioningAcceptRow(ResultRelInfo *resultRelInfo,
									EState *estate, TupleTableSlot *slot);
extern bool ExecVersioningAdjusts(ResultRelInfo *resultRelInfo,
								  EState *estate);
extern void ExecVersioningCheckReplacement(ResultRelInfo *resultRelInfo,
										   EState *estate,
										   TupleTableSlot *slot,
										   TimestampTz end);
extern TimestampTz ExecVersioningChangeTime(ResultRelInfo *resultRelInfo);
extern char ExecVersioningChangeOperation(ResultRelInfo *resultRelInfo);
extern void ExecVersioningSaveOldRow(ResultRelInfo *resultRelInfo,
									 EState *estate);
extern void ExecVersioningSaveDeletion(ResultRelInfo *resultRelInfo,
									   EState *estate);
extern void ExecVersioningRecordChange(ResultRelInfo *resultRelInfo,
									   EState *estate, TupleTableSlot *slot,
									   CmdType cmdtype);
extern void ExecVersioningDeletePartitions(EState *estate,
										   HistoryChange *change);
extern void ExecVersioningBeginReplace(EState *estate, TimestampTz start,
									   char operation);
extern void ExecVersioningEndReplace(EState *estate);
extern TimestampTz ExecVersioningRowStart(ResultRelInfo *resultRelInfo,
										  EState *estate, TupleTableSlot *slot,
										  CmdType cmdtype);
extern SystemTimeSource ExecSystemTimeSource(ResultRelInfo *resultRelInfo);
extern AttrNumber ExecSystemEndColumn(ResultRelInfo *resultRelInfo);
extern TimestampTz ExecVersioningGivenRowStart(ResultRelInfo *resultRelInfo,
											   EState *estate,
											   const NullableDatum *given);
extern bool ExecVersioningImportOldVersion(ResultRelInfo *resultRelInfo,
										   EState *estate,
										   TupleTableSlot *slot);
extern void ExecVersioningCheckKey(ResultRelInfo *resultRelInfo,
								   EState *estate, Relation index,
								   TupleTableSlot *slot, bool update);
extern void ExecVersioningRecheckKey(Relation rel, Relation index,
									 TupleTableSlot *slot);
extern void ExecVersioningCountChange(ResultRelInfo *resultRelInfo,
									  EState *estate, ItemPointer tupleid);
extern void ExecVersioningFlush(EState *estate);
extern void ExecVersioningDiscard(EState *estate);
extern void ExecVersioningFlushPending(void);
extern void AtEOXact_Versioning(bool isCommit);
extern void AtEOSubXact_Versioning(bool isCommit, int nestlevel);
extern void ExecVersioningCheckGivenOperation(ResultRelInfo *resultRelInfo,
											  TupleTableSlot *slot,
											  bool extrarow);
extern void ExecVersioningClose(EState *estate);

#endif							/* EXECVERSIONING_H */
