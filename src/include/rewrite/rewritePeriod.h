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

#include "nodes/parsenodes.h"
#include "nodes/primnodes.h"
#include "utils/relcache.h"

extern bool LookupPeriodSelection(Relation rel, PeriodSelection *ps);
extern bool PeriodSelectionsKeepKeys(List *selections);
extern bool PeriodSelectionsNeedSubquery(RangeTblEntry *rte);
extern Query *MakePeriodSubquery(Query *parsetree, int rt_index, Relation rel);
extern List *AdjustPoliciesForVersions(List *quals, int rt_index,
									   Relation rel);
extern void PushDownPeriodSelections(Query *viewquery, List *selections,
									 Relation view);
extern Expr *GetPeriodBoundExpr(Query *subquery);

#endif							/* REWRITEPERIOD_H */
