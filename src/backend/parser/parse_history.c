/*-------------------------------------------------------------------------
 *
 * parse_history.c
 *		handle commands that change the history of system-versioned tables
 *
 * The commands name the system-versioned table, but their queries work on the
 * history table:
 *
 *		DELETE HISTORY is a DELETE from it.
 *		REDACT HISTORY is an UPDATE of it that sets columns to NULL.
 *		ERASE is a DELETE from the system-versioned table, with a DELETE from
 *		the history table in a CTE.
 *
 * What sets these queries apart is their historyChange.  It allows them to
 * change a history table, see CheckValidResultRel(), and tells the executor to
 * keep a record of what they did, see historycmds.c.
 *
 * Portions Copyright (c) 1996-2026, PostgreSQL Global Development Group
 * Portions Copyright (c) 1994, Regents of the University of California
 *
 *
 * IDENTIFICATION
 *	  src/backend/parser/parse_history.c
 *
 *-------------------------------------------------------------------------
 */
#include "postgres.h"

#include "access/genam.h"
#include "access/sysattr.h"
#include "access/table.h"
#include "catalog/pg_class.h"
#include "catalog/pg_period.h"
#include "catalog/pg_system_versioning.h"
#include "catalog/pg_type.h"
#include "commands/historycmds.h"
#include "nodes/makefuncs.h"
#include "optimizer/clauses.h"
#include "optimizer/optimizer.h"
#include "parser/analyze.h"
#include "parser/parse_clause.h"
#include "parser/parse_collate.h"
#include "parser/parse_cte.h"
#include "parser/parse_history.h"
#include "parser/parse_oper.h"
#include "parser/parse_relation.h"
#include "parser/parsetree.h"
#include "rewrite/prs2lock.h"
#include "utils/builtins.h"
#include "utils/fmgroids.h"
#include "utils/lsyscache.h"
#include "utils/rel.h"

/*
 * Name of the CTE in the query of ERASE.  It shows up in EXPLAIN.
 */
#define ERASE_HISTORY_CTE	"*history*"

static Relation openVersionedTable(ParseState *pstate, HistoryStmt *stmt);
static Query *transformHistoryQuery(ParseState *pstate, HistoryStmt *stmt,
									Relation rel, Oid targetid);
static Node *transformBeforeClause(ParseState *pstate, HistoryStmt *stmt,
								   Relation rel);
static List *transformRedactedColumns(ParseState *pstate, HistoryStmt *stmt,
									  Relation rel);
static void checkRedactedColumn(ParseState *pstate, Relation rel,
								AttrNumber attnum, int location);

/*
 * HistoryCommandName
 *		Get the name of a command, for messages.
 */
const char *
HistoryCommandName(HistoryCommand command)
{
	switch (command)
	{
		case HISTORY_CMD_NONE:
			break;
		case HISTORY_CMD_DELETE:
			return "DELETE HISTORY";
		case HISTORY_CMD_REDACT:
			return "REDACT HISTORY";
		case HISTORY_CMD_ERASE:
			return "ERASE";
	}
	elog(ERROR, "unrecognized history command: %d", (int) command);
	return NULL;				/* keep compiler quiet */
}

/*
 * transformHistoryStmt
 *		Transform DELETE HISTORY, REDACT HISTORY and ERASE.
 */
Query *
transformHistoryStmt(ParseState *pstate, HistoryStmt *stmt)
{
	Query	   *qry;
	Relation	rel;
	HistoryChange *change;
	Oid			histrelid;

	/* It's too easy to forget it, and there is no way back */
	if (stmt->whereClause == NULL && stmt->command != HISTORY_CMD_DELETE)
		ereport(ERROR,
				(errcode(ERRCODE_SYNTAX_ERROR),
				 errmsg("%s requires a WHERE clause",
						HistoryCommandName(stmt->command)),
				 errhint("Use %s if all rows are meant.", "WHERE true")));

	rel = openVersionedTable(pstate, stmt);
	histrelid = GetHistoryTable(RelationGetRelid(rel));
	if (stmt->command == HISTORY_CMD_REDACT)
		LockCurrentPartitions(RelationGetRelid(rel));

	change = makeNode(HistoryChange);
	change->command = stmt->command;
	change->relid = RelationGetRelid(rel);
	change->reason = stmt->reason;

	if (stmt->command == HISTORY_CMD_ERASE)
	{
		ParseState *sub_pstate = make_parsestate(pstate);
		CommonTableExpr *cte = makeNode(CommonTableExpr);
		HistoryStmt *hstmt = makeNode(HistoryStmt);
		Query	   *hqry;

		/* The condition is transformed twice, and that changes it */
		*hstmt = *stmt;
		hstmt->whereClause = copyObject(stmt->whereClause);

		hqry = transformHistoryQuery(sub_pstate, hstmt, rel, histrelid);
		hqry->historyChange = change;
		hqry->querySource = QSRC_ORIGINAL;
		hqry->canSetTag = false;
		free_parsestate(sub_pstate);

		cte->ctename = pstrdup(ERASE_HISTORY_CTE);
		cte->ctematerialized = CTEMaterializeDefault;
		cte->ctequery = (Node *) hqry;
		cte->location = -1;

		qry = transformHistoryQuery(pstate, stmt, rel, RelationGetRelid(rel));
		qry->cteList = list_make1(cte);
		qry->hasModifyingCTE = pstate->p_hasModifyingCTE = true;
	}
	else
		qry = transformHistoryQuery(pstate, stmt, rel, histrelid);
	qry->historyChange = change;

	/*
	 * If the command names nothing but a time, or not even that, the executor
	 * can empty whole partitions, see ExecVersioningDeletePartitions().
	 */
	if (stmt->command == HISTORY_CMD_DELETE && stmt->whereClause == NULL &&
		stmt->usingClause == NIL && stmt->withClause == NULL &&
		stmt->returningClause == NULL)
	{
		change->whole = true;
		if (stmt->before)
		{
			OpExpr	   *before = castNode(OpExpr, qry->jointree->quals);

			change->before = copyObject(lsecond(before->args));
			if (contain_subplans(change->before))
				change->whole = false;
		}
	}

	table_close(rel, NoLock);

	return qry;
}

/*
 * openVersionedTable
 *		Open and lock the table that the command names, and check that it has
 *		a history.
 */
static Relation
openVersionedTable(ParseState *pstate, HistoryStmt *stmt)
{
	RangeVar   *relation = stmt->relation;
	Relation	rel;

	/* As for other commands, a transition table hides the table */
	if (relation->schemaname == NULL &&
		scanNameSpaceForENR(pstate, relation->relname))
		ereport(ERROR,
				(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
				 errmsg("relation \"%s\" cannot be the target of a modifying statement",
						relation->relname)));

	rel = parserOpenTable(pstate, relation, RowExclusiveLock);

	if (rel->rd_rel->relversioning == RELVERSIONING_HISTORY)
		ereport(ERROR,
				(errcode(ERRCODE_WRONG_OBJECT_TYPE),
				 errmsg("\"%s\" is a history table",
						RelationGetRelationName(rel)),
				 errhint("Use %s with the system-versioned table \"%s\".",
						 HistoryCommandName(stmt->command),
						 get_rel_name(GetSystemVersionedTable(RelationGetRelid(rel)))),
				 parser_errposition(pstate, relation->location)));

	if (rel->rd_rel->relversioning != RELVERSIONING_CURRENT)
		ereport(ERROR,
				(errcode(ERRCODE_WRONG_OBJECT_TYPE),
				 errmsg("table \"%s\" does not have system versioning",
						RelationGetRelationName(rel)),
				 parser_errposition(pstate, relation->location)));

	/*
	 * The history table has the old versions of all partitions, and nothing
	 * tells to which of them a version belonged.
	 */
	if (rel->rd_rel->relispartition)
	{
		Oid			topmost = GetSystemVersionedTable(GetHistoryTable(RelationGetRelid(rel)));

		ereport(ERROR,
				(errcode(ERRCODE_WRONG_OBJECT_TYPE),
				 errmsg("%s cannot be used with partition \"%s\"",
						HistoryCommandName(stmt->command),
						RelationGetRelationName(rel)),
				 errhint("Use the partitioned table \"%s\" instead.",
						 get_rel_name(topmost)),
				 parser_errposition(pstate, relation->location)));
	}

	/*
	 * A rule could keep the current rows from being deleted, and nobody would
	 * notice.
	 */
	if (stmt->command == HISTORY_CMD_ERASE && rel->rd_rules != NULL)
	{
		for (int i = 0; i < rel->rd_rules->numLocks; i++)
		{
			if (rel->rd_rules->rules[i]->event == CMD_DELETE)
				ereport(ERROR,
						(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
						 errmsg("%s cannot be used with table \"%s\" because it has a rule for %s",
								"ERASE", RelationGetRelationName(rel),
								"DELETE"),
						 parser_errposition(pstate, relation->location)));
		}
	}

	return rel;
}

/*
 * transformHistoryQuery
 *		Make the query that changes one table: either the history table of rel,
 *		or, for ERASE, rel itself.
 */
static Query *
transformHistoryQuery(ParseState *pstate, HistoryStmt *stmt,
					  Relation rel, Oid targetid)
{
	Query	   *qry = makeNode(Query);
	bool		history = targetid != RelationGetRelid(rel);
	Alias	   *alias = stmt->relation->alias;
	ParseNamespaceItem *nsitem;
	Node	   *before;
	Node	   *qual;

	qry->commandType = stmt->command == HISTORY_CMD_REDACT ? CMD_UPDATE :
		CMD_DELETE;

	/* process the WITH clause independently of all else */
	if (stmt->withClause)
	{
		qry->hasRecursive = stmt->withClause->recursive;
		qry->cteList = transformWithClause(pstate, stmt->withClause);
		qry->hasModifyingCTE = pstate->p_hasModifyingCTE;
	}

	/*
	 * This is like setTargetTable(), except that the columns of the history
	 * table are known by the name of the system-versioned table.
	 */
	if (alias == NULL && history)
		alias = makeAlias(RelationGetRelationName(rel), NIL);
	pstate->p_target_relation = table_open(targetid, RowExclusiveLock);
	nsitem = addRangeTableEntryForRelation(pstate, pstate->p_target_relation,
										   RowExclusiveLock, alias,
										   !history ||
										   pstate->p_target_relation->rd_rel->relkind == RELKIND_PARTITIONED_TABLE,
										   false);
	pstate->p_target_nsitem = nsitem;
	qry->resultRelation = nsitem->p_rtindex;

	/*
	 * ExecCheckPermissions() maps privileges on the history table to those on
	 * the system-versioned table.  SELECT is added by markVarForSelectPriv().
	 */
	nsitem->p_perminfo->requiredPerms = history ? ACL_DELETE_HISTORY :
		ACL_DELETE;
	if (in_history_maintenance)
		nsitem->p_perminfo->requiredPerms = 0;
	addNSItemToQuery(pstate, nsitem, true, true, true);

	/* from here on, this is like transformDeleteStmt() */
	nsitem->p_lateral_only = true;
	nsitem->p_lateral_ok = false;
	transformFromClause(pstate, stmt->usingClause);
	nsitem->p_lateral_only = false;
	nsitem->p_lateral_ok = true;

	before = transformBeforeClause(pstate, stmt, rel);
	qual = transformWhereClause(pstate, stmt->whereClause,
								EXPR_KIND_WHERE, "WHERE");
	if (before)
		qual = make_and_qual(before, qual);

	transformReturningClause(pstate, qry, stmt->returningClause,
							 EXPR_KIND_RETURNING);

	if (stmt->command == HISTORY_CMD_REDACT)
		qry->targetList = transformRedactedColumns(pstate, stmt, rel);

	qry->rtable = pstate->p_rtable;
	qry->rteperminfos = pstate->p_rteperminfos;
	qry->jointree = makeFromExpr(pstate->p_joinlist, qual);

	qry->hasSubLinks = pstate->p_hasSubLinks;
	qry->hasTargetSRFs = pstate->p_hasTargetSRFs;

	assign_query_collations(pstate, qry);

	return qry;
}

/*
 * transformBeforeClause
 *		Transform FOR SYSTEM_TIME BEFORE, or return NULL if there is none.
 *
 * Old versions that ended until then are the ones that no query for this time
 * or a later one can see.
 */
static Node *
transformBeforeClause(ParseState *pstate, HistoryStmt *stmt, Relation rel)
{
	FormData_pg_period period;
	AttrNumber	endattno;
	Node	   *bound;
	Node	   *endvar;

	if (stmt->before == NULL)
		return NULL;

	if (strcmp(stmt->beforePeriod, SYSTEM_PERIOD_NAME) != 0)
		ereport(ERROR,
				(errcode(ERRCODE_SYNTAX_ERROR),
				 errmsg("%s can only be used with system time", "BEFORE"),
				 parser_errposition(pstate, stmt->location)));

	if (!GetSystemPeriod(RelationGetRelid(rel), &period))
		elog(ERROR, "table \"%s\" has no system-time period",
			 RelationGetRelationName(rel));
	endattno = get_attnum(RelationGetRelid(pstate->p_target_relation),
						  get_attname(RelationGetRelid(rel), period.perend,
									  false));
	Assert(endattno != InvalidAttrNumber);

	bound = transformPeriodTime(pstate, stmt->beforePeriod, TIMESTAMPTZOID,
								stmt->before);
	/* this rejects a null value */
	bound = (Node *) makeFuncExpr(F_PG_PERIOD_BOUND, TIMESTAMPTZOID,
								  list_make2(bound,
											 makeConst(TEXTOID, -1, InvalidOid, -1,
													   CStringGetTextDatum(stmt->beforePeriod),
													   false, false)),
								  InvalidOid, InvalidOid,
								  COERCE_EXPLICIT_CALL);

	/*
	 * Without a WHERE clause, the command doesn't need the privilege to read
	 * old versions, so don't mark this column as one that is read.
	 */
	endvar = (Node *) makeVar(pstate->p_target_nsitem->p_rtindex, endattno,
							  TIMESTAMPTZOID, -1, InvalidOid, 0);

	return (Node *) make_op(pstate,
							list_make2(makeString("pg_catalog"),
									   makeString("<=")),
							endvar, bound, NULL, stmt->location);
}

/*
 * transformRedactedColumns
 *		Make the target list for REDACT HISTORY, which sets columns to NULL.
 */
static List *
transformRedactedColumns(ParseState *pstate, HistoryStmt *stmt, Relation rel)
{
	Relation	histrel = pstate->p_target_relation;
	TupleDesc	tupdesc = RelationGetDescr(rel);
	RTEPermissionInfo *perminfo = pstate->p_target_nsitem->p_perminfo;
	List	   *tlist = NIL;
	Bitmapset  *redacted = NULL;	/* of columns of rel */

	foreach_node(ResTarget, col, stmt->columns)
	{
		AttrNumber	histattnum = attnameAttNum(histrel, col->name, true);
		AttrNumber	attnum;
		Form_pg_attribute att;

		if (histattnum == InvalidAttrNumber)
			ereport(ERROR,
					(errcode(ERRCODE_UNDEFINED_COLUMN),
					 errmsg("column \"%s\" of relation \"%s\" does not exist",
							col->name, RelationGetRelationName(rel)),
					 parser_errposition(pstate, col->location)));
		if (histattnum < 0)
			ereport(ERROR,
					(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
					 errmsg("cannot assign to system column \"%s\"",
							col->name),
					 parser_errposition(pstate, col->location)));
		if (col->indirection != NIL)
			ereport(ERROR,
					(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
					 errmsg("cannot redact a part of column \"%s\"",
							col->name),
					 parser_errposition(pstate, col->location)));

		if (bms_is_member(histattnum - FirstLowInvalidHeapAttributeNumber,
						  perminfo->updatedCols))
			ereport(ERROR,
					(errcode(ERRCODE_DUPLICATE_COLUMN),
					 errmsg("column \"%s\" specified more than once",
							col->name),
					 parser_errposition(pstate, col->location)));

		/*
		 * The history table can have columns that the table doesn't have
		 * anymore.  They weren't part of the key.
		 */
		attnum = get_attnum(RelationGetRelid(rel), col->name);
		if (attnum != InvalidAttrNumber)
		{
			checkRedactedColumn(pstate, rel, attnum, col->location);
			redacted = bms_add_member(redacted, attnum);
		}

		/*
		 * Don't care about NOT NULL domains.  Like in the result of an outer
		 * join, the value is missing.
		 */
		att = TupleDescAttr(RelationGetDescr(histrel), histattnum - 1);
		tlist = lappend(tlist,
						makeTargetEntry((Expr *) makeNullConst(att->atttypid,
															   att->atttypmod,
															   att->attcollation),
										histattnum, pstrdup(col->name), false));
		perminfo->updatedCols =
			bms_add_member(perminfo->updatedCols,
						   histattnum - FirstLowInvalidHeapAttributeNumber);
	}

	/*
	 * The history table has the values of stored generated columns.  Don't
	 * leave behind one that reveals what the user wants to get rid of.
	 */
	for (int i = 0; i < tupdesc->natts; i++)
	{
		Form_pg_attribute att = TupleDescAttr(tupdesc, i);
		Bitmapset  *used = NULL;
		int			attnum = -1;

		if (att->attisdropped || att->attgenerated != ATTRIBUTE_GENERATED_STORED ||
			bms_is_member(att->attnum, redacted))
			continue;

		pull_varattnos(TupleDescGetDefault(tupdesc, att->attnum), 1, &used);

		/* A period range is made of the period's columns only */
		while ((attnum = bms_next_member(used, attnum)) >= 0)
		{
			AttrNumber	usedattno = attnum + FirstLowInvalidHeapAttributeNumber;

			if (usedattno == InvalidAttrNumber ||
				bms_is_member(usedattno, redacted))
				ereport(ERROR,
						(errcode(ERRCODE_INVALID_COLUMN_REFERENCE),
						 errmsg("cannot redact the history without generated column \"%s\"",
								NameStr(att->attname)),
						 errdetail("Column \"%s\" is computed from a column that is to be redacted.",
								   NameStr(att->attname)),
						 errhint("Add it to the list of columns.")));
		}
	}

	return tlist;
}

/*
 * checkRedactedColumn
 *		Check that a column can be redacted.
 *
 * Without the key, nobody can tell to which row an old version belongs, and
 * without the times, nobody can tell when it was valid.
 */
static void
checkRedactedColumn(ParseState *pstate, Relation rel, AttrNumber attnum,
					int location)
{
	Form_pg_attribute att = TupleDescAttr(RelationGetDescr(rel), attnum - 1);
	Oid			pkindex;

	if (GetPeriodUsingColumn(RelationGetRelid(rel), attnum, NULL))
		ereport(ERROR,
				(errcode(ERRCODE_INVALID_COLUMN_REFERENCE),
				 errmsg("cannot redact column \"%s\" because it is part of a period",
						NameStr(att->attname)),
				 parser_errposition(pstate, location)));

	if (att->attgenerated == ATTRIBUTE_GENERATED_VIRTUAL)
		ereport(ERROR,
				(errcode(ERRCODE_INVALID_COLUMN_REFERENCE),
				 errmsg("cannot redact virtual generated column \"%s\"",
						NameStr(att->attname)),
				 errhint("Redact the columns it is computed from.")));

	/* The mark of these rows tells that they aren't versions */
	if (att->attgenerated == ATTRIBUTE_GENERATED_OPERATION)
	{
		FormData_pg_system_versioning versioning;

		if (GetSystemVersioning(RelationGetRelid(rel), &versioning) &&
			versioning.svextrarow)
			ereport(ERROR,
					(errcode(ERRCODE_INVALID_COLUMN_REFERENCE),
					 errmsg("cannot redact column \"%s\" because it marks the extra rows for deletions",
							NameStr(att->attname)),
					 parser_errposition(pstate, location)));
	}

	pkindex = RelationGetPrimaryKeyIndex(rel, true);
	if (OidIsValid(pkindex))
	{
		Relation	index = index_open(pkindex, AccessShareLock);

		for (int i = 0; i < IndexRelationGetNumberOfKeyAttributes(index); i++)
		{
			if (index->rd_index->indkey.values[i] == attnum)
				ereport(ERROR,
						(errcode(ERRCODE_INVALID_COLUMN_REFERENCE),
						 errmsg("cannot redact column \"%s\" because it is part of the primary key",
								NameStr(att->attname)),
						 parser_errposition(pstate, location)));
		}
		index_close(index, NoLock);
	}
}
