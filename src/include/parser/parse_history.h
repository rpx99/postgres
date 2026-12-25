/*-------------------------------------------------------------------------
 *
 * parse_history.h
 *		handle commands that change the history of system-versioned tables
 *
 *
 * Portions Copyright (c) 1996-2026, PostgreSQL Global Development Group
 * Portions Copyright (c) 1994, Regents of the University of California
 *
 * src/include/parser/parse_history.h
 *
 *-------------------------------------------------------------------------
 */
#ifndef PARSE_HISTORY_H
#define PARSE_HISTORY_H

#include "parser/parse_node.h"

extern Query *transformHistoryStmt(ParseState *pstate, HistoryStmt *stmt);
extern const char *HistoryCommandName(HistoryCommand command);

#endif							/* PARSE_HISTORY_H */
