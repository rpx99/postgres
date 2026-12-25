/*-------------------------------------------------------------------------
 *
 * rewritePeriod.h
 *		Expansion of period clauses such as FOR SYSTEM_TIME AS OF.
 *
 *
 * Portions Copyright (c) 1996-2026, PostgreSQL Global Development Group
 * Portions Copyright (c) 1994, Regents of the University of California
 *
 * src/include/rewrite/rewritePeriod.h
 *
 *-------------------------------------------------------------------------
 */
#ifndef REWRITEPERIOD_H
#define REWRITEPERIOD_H

#include "datatype/timestamp.h"
#include "nodes/parsenodes.h"
#include "nodes/primnodes.h"
#include "utils/relcache.h"

/* The times that apply to tables without a period clause */
typedef struct PeriodDefaults
{
	bool		has_system_time;
	bool		has_valid_time;
	TimestampTz system_time;
	Timestamp	valid_time;
} PeriodDefaults;

/* GUC variables */
extern PGDLLIMPORT char *default_system_time;
extern PGDLLIMPORT char *default_valid_time;

extern bool LookupPeriodSelection(Relation rel, PeriodSelection *ps,
								  bool for_definition);
extern bool PeriodSelectionsKeepKeys(List *selections);
extern void AddDefaultPeriodSelections(RangeTblEntry *rte, Relation rel);
extern bool PeriodSelectionsNeedSubquery(RangeTblEntry *rte);
extern bool PeriodSelectionsNeedHistory(RangeTblEntry *rte, Relation view);
extern Query *MakePeriodSubquery(Query *parsetree, int rt_index, Relation rel);
extern List *MapPoliciesToHistory(List *quals, int rt_index, Relation rel,
								  Oid histrelid);
extern void PushDownPeriodSelections(Query *viewquery, List *selections,
									 Relation view);
extern Expr *GetPeriodBoundExpr(Query *subquery);

extern void GetPeriodDefaults(PeriodDefaults *defaults);
extern bool PeriodDefaultsEqual(const PeriodDefaults *a,
								const PeriodDefaults *b);
extern bool PeriodDefaultsAffect(Relation rel);

#endif							/* REWRITEPERIOD_H */
