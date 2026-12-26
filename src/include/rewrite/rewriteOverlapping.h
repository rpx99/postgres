/*-------------------------------------------------------------------------
 *
 * rewriteOverlapping.h
 *		Expansion of OVERLAPPING PERIOD: temporal joins and aggregation.
 *
 *
 * Portions Copyright (c) 1996-2026, PostgreSQL Global Development Group
 * Portions Copyright (c) 1994, Regents of the University of California
 *
 * src/include/rewrite/rewriteOverlapping.h
 *
 *-------------------------------------------------------------------------
 */
#ifndef REWRITEOVERLAPPING_H
#define REWRITEOVERLAPPING_H

#include "nodes/parsenodes.h"

extern void RewriteOverlapping(Query *query);

#endif							/* REWRITEOVERLAPPING_H */
