/*-------------------------------------------------------------------------
 *
 * rewritePeriod.c
 *		Expansion of period clauses such as FOR SYSTEM_TIME AS OF.
 *
 * A table in FROM can have clauses that select rows by one of its periods:
 *
 *		SELECT ... FROM t FOR SYSTEM_TIME AS OF x FOR valid_time FROM y TO z
 *
 * Parse analysis attaches them to the RangeTblEntry, and the rewriter
 * replaces the table by a subquery, in this case
 *
 *		(SELECT * FROM (SELECT * FROM t UNION ALL SELECT * FROM history) u
 *		 WHERE sys_start <= x AND sys_end > x AND valid_time && range(y, z)) t
 *
 * All this happens after the point where rules and views are stored, so that
 * a stored view keeps the clause.  The planner pulls up these subqueries, so
 * that the result is planned like an inheritance tree.  The quals are above
 * the UNION ALL because the planner can only pull up its arms, and thus use
 * parameterized index scans on them, if they don't have quals of their own.
 *
 * Row-level security applies to both tables, and thus to the original contents
 * of the rows, before FOR PORTION OF clips them.  The planner can cope with
 * security quals in the arms of the UNION ALL.  The history table doesn't have
 * policies of its own, so rowsecurity.c looks for those of the table.
 *
 * The privileges are those of the table as well: reading old versions takes
 * SELECT HISTORY in addition to SELECT.
 *
 * Unless the time is a constant, the quals contain it in the form of an
 * uncorrelated sub-SELECT, which becomes an InitPlan.  See
 * make_period_bound() for the reasons.
 *
 * For a view, the clauses are passed on to the tables in it that have a period
 * of that name.
 *
 * Portions Copyright (c) 1996-2026, PostgreSQL Global Development Group
 * Portions Copyright (c) 1994, Regents of the University of California
 *
 *
 * IDENTIFICATION
 *	  src/backend/rewrite/rewritePeriod.c
 *
 *-------------------------------------------------------------------------
 */
#include "postgres.h"

#include "access/attmap.h"
#include "access/htup_details.h"
#include "access/relation.h"
#include "access/sysattr.h"
#include "access/table.h"
#include "catalog/heap.h"
#include "catalog/pg_constraint.h"
#include "catalog/pg_period.h"
#include "catalog/pg_system_versioning.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include "nodes/makefuncs.h"
#include "nodes/miscnodes.h"
#include "nodes/nodeFuncs.h"
#include "optimizer/optimizer.h"
#include "parser/parse_coerce.h"
#include "parser/parse_oper.h"
#include "parser/parse_relation.h"
#include "parser/parsetree.h"
#include "replication/logicalworker.h"
#include "replication/walsender.h"
#include "rewrite/rewriteHandler.h"
#include "rewrite/rewriteManip.h"
#include "rewrite/rewritePeriod.h"
#include "utils/builtins.h"
#include "utils/datetime.h"
#include "utils/fmgroids.h"
#include "utils/guc_hooks.h"
#include "utils/lsyscache.h"
#include "utils/partcache.h"
#include "utils/rel.h"
#include "utils/syscache.h"
#include "utils/timestamp.h"

/* GUC variables */
char	   *default_system_time = NULL;
char	   *default_valid_time = NULL;

/* Values of these, only valid if the string isn't empty */
static TimestampTz default_system_time_value;
static Timestamp default_valid_time_value;

typedef struct find_view_period_context
{
	PeriodSelection *ps;
	bool		found;
	bool		for_definition; /* see LookupPeriodSelection() */
} find_view_period_context;

typedef struct push_down_context
{
	List	   *selections;
	bool	   *found;			/* for each selection, any table with it? */
	List	   *constraintDeps; /* those of the current query level */
} push_down_context;

/*
 * The UNION ALL of a table and its history has the system columns as ordinary
 * columns after the other ones, from the first one down to the last one.
 */
#define UnionSystemColumn(rel, attnum) \
	((AttrNumber) (RelationGetNumberOfAttributes(rel) - (attnum)))

typedef struct special_columns_context
{
	int			varno;
	int			sublevels_up;
	List	   *attnums;		/* system columns, and 0 for the whole row */
	int			firstattno;		/* new number of the first one, or 0 to only
								 * collect them */
} special_columns_context;


/*
 * find_view_period_walker
 *		Look for a table with the period in a view's query.
 */
static bool
find_view_period_walker(Node *node, find_view_period_context *context)
{
	if (node == NULL)
		return false;
	if (IsA(node, RangeTblEntry))
	{
		RangeTblEntry *rte = (RangeTblEntry *) node;

		if (rte->rtekind == RTE_RELATION &&
			(rte->relkind == RELKIND_RELATION ||
			 rte->relkind == RELKIND_PARTITIONED_TABLE ||
			 rte->relkind == RELKIND_VIEW))
		{
			Relation	rel = relation_open(rte->relid, AccessShareLock);
			PeriodSelection ps = *context->ps;

			/* Of a table, only a period counts, not any range column */
			if (LookupPeriodSelection(rel, &ps, context->for_definition) &&
				ps.attnum == 0)
			{
				context->ps->system = ps.system;
				context->ps->boundtype = ps.boundtype;
				context->found = true;
			}
			relation_close(rel, NoLock);
		}
		return context->found;
	}
	if (IsA(node, Query))
		return query_tree_walker((Query *) node, find_view_period_walker,
								 context, QTW_EXAMINE_RTES_BEFORE);
	return expression_tree_walker(node, find_view_period_walker, context);
}

/*
 * LookupPeriodSelection
 *		Find the period or range column that ps->name refers to.
 *
 * Fills in the fields of *ps about it.  Returns false if there is none.
 *
 * Without system versioning, a period for system time doesn't count.  But if
 * "for_definition" is true, it does.  That's for parse analysis, since a view
 * can be created before its tables have got system versioning.  That happens
 * while restoring a dump.  If it's still missing when the rewriter sees the
 * query, MakePeriodSubquery() or PushDownPeriodSelections() will complain.
 */
bool
LookupPeriodSelection(Relation rel, PeriodSelection *ps, bool for_definition)
{
	AttrNumber	attnum;
	Form_pg_attribute att;
	Oid			basetype;

	check_stack_depth();

	ps->system = false;
	ps->periodid = InvalidOid;
	ps->attnum = InvalidAttrNumber;
	ps->boundtype = InvalidOid;

	if (rel->rd_rel->relkind == RELKIND_VIEW)
	{
		find_view_period_context context;

		context.ps = ps;
		context.found = false;
		context.for_definition = for_definition;
		if (rel->rd_rules)		/* could be missing while restoring a dump */
			(void) find_view_period_walker((Node *) get_view_query(rel),
										   &context);
		if (context.found)
			return true;
	}
	else
	{
		HeapTuple	tuple;

		tuple = SearchSysCache2(PERIODRELNAME,
								ObjectIdGetDatum(RelationGetRelid(rel)),
								CStringGetDatum(ps->name));
		if (HeapTupleIsValid(tuple))
		{
			Form_pg_period perform = (Form_pg_period) GETSTRUCT(tuple);

			ps->system = (perform->pertype == PERIOD_SYSTEM);
			ps->periodid = perform->oid;
			ps->boundtype = TupleDescAttr(RelationGetDescr(rel),
										  perform->perstart - 1)->atttypid;
			ReleaseSysCache(tuple);

			/* Without system versioning there are no old versions */
			return !ps->system || for_definition ||
				rel->rd_rel->relversioning == RELVERSIONING_CURRENT;
		}
	}

	/* No such period, so look for a range column */
	attnum = get_attnum(RelationGetRelid(rel), ps->name);
	if (attnum <= 0)
		return false;
	att = TupleDescAttr(RelationGetDescr(rel), attnum - 1);
	basetype = getBaseType(att->atttypid);
	if (type_is_multirange(basetype))
		basetype = get_multirange_range(basetype);
	else if (!type_is_range(basetype))
		return false;
	ps->attnum = attnum;
	ps->boundtype = get_range_subtype(basetype);

	return true;
}

/*
 * PeriodSelectionsKeepKeys
 *		Are the unique keys of a table still unique with these clauses?
 *
 * They aren't if more than one version of a row can be returned.
 */
bool
PeriodSelectionsKeepKeys(List *selections)
{
	foreach_node(PeriodSelection, ps, selections)
	{
		if (ps->system && ps->kind != PERIOD_SELECT_AS_OF)
			return false;
	}
	return true;
}

/*
 * make_period_bound
 *		Prepare a time for use in quals.
 *
 * "expr" is a call of one of the functions that check the time, such as
 * pg_period_bound().  If its arguments aren't constants, wrap it in a
 * sub-SELECT, which becomes an InitPlan.  That way
 *
 * - it is evaluated only once, no matter how expensive it is,
 * - it is not evaluated by EXPLAIN,
 * - errors and warnings appear once, even in a parallel query.
 *
 * The planner recognizes these sub-SELECTs with GetPeriodBoundExpr().  It
 * uses a single InitPlan for equal ones, and looks at the expression in order
 * to estimate selectivities.
 */
static Expr *
make_period_bound(Query *query, FuncExpr *expr)
{
	Query	   *subquery;
	SubLink    *sublink;

	subquery = makeNode(Query);
	subquery->commandType = CMD_SELECT;
	subquery->querySource = QSRC_ORIGINAL;
	subquery->canSetTag = true;
	subquery->targetList = list_make1(makeTargetEntry((Expr *) expr, 1,
													  pstrdup("bound"),
													  false));
	subquery->jointree = makeFromExpr(NIL, NULL);

	sublink = makeNode(SubLink);
	sublink->subLinkType = EXPR_SUBLINK;
	sublink->subselect = (Node *) subquery;
	sublink->location = -1;

	query->hasSubLinks = true;

	return (Expr *) sublink;
}

/*
 * GetPeriodBoundExpr
 *		If this is a sub-SELECT of make_period_bound(), get its expression.
 *
 * Returns NULL otherwise.
 */
Expr *
GetPeriodBoundExpr(Query *subquery)
{
	TargetEntry *tle;

	if (subquery->commandType != CMD_SELECT ||
		subquery->rtable != NIL ||
		list_length(subquery->targetList) != 1 ||
		subquery->jointree->quals != NULL)
		return NULL;

	tle = linitial_node(TargetEntry, subquery->targetList);
	if (!IsA(tle->expr, FuncExpr))
		return NULL;

	switch (((FuncExpr *) tle->expr)->funcid)
	{
		case F_PG_SYSTEM_TIME_BOUND:
		case F_PG_PERIOD_BOUND:
		case F_PG_PERIOD_RANGE:
			return tle->expr;
		default:
			return NULL;
	}
}

/*
 * make_catalog_op
 *		Make a call of an operator in pg_catalog.
 */
static Node *
make_catalog_op(const char *opname, Node *left, Node *right)
{
	return (Node *) make_op(NULL,
							list_make2(makeString("pg_catalog"),
									   makeString(pstrdup(opname))),
							left, right, NULL, -1);
}

/*
 * make_system_time_bound
 *		Prepare a system time of a clause for use in quals.
 */
static Expr *
make_system_time_bound(Query *query, Relation rel, Node *arg, bool as_of)
{
	FuncExpr   *expr;

	/* Is it a constant that will pass the checks at any time from now on? */
	if (IsA(arg, Const) && !((Const *) arg)->constisnull)
	{
		TimestampTz t = DatumGetTimestampTz(((Const *) arg)->constvalue);

		if ((!as_of || t <= GetCurrentTimestamp()) &&
			!HistoryHasGapAfter(RelationGetRelid(rel), t))
			return (Expr *) arg;
	}

	expr = makeFuncExpr(F_PG_SYSTEM_TIME_BOUND, TIMESTAMPTZOID,
						list_make3(arg,
								   makeConst(OIDOID, -1, InvalidOid,
											 sizeof(Oid),
											 ObjectIdGetDatum(RelationGetRelid(rel)),
											 false, true),
								   makeBoolConst(as_of, false)),
						InvalidOid, InvalidOid, COERCE_EXPLICIT_CALL);
	return make_period_bound(query, expr);
}

/*
 * make_text_const
 *		Make a constant of type text, for the name of a period.
 */
static Node *
make_text_const(const char *str)
{
	return (Node *) makeConst(TEXTOID, -1, InvalidOid, -1,
							  CStringGetTextDatum(str), false, false);
}

/*
 * make_checked_bound
 *		Make a call of pg_period_bound(), which rejects a null value.
 */
static FuncExpr *
make_checked_bound(PeriodSelection *ps, Node *arg)
{
	return makeFuncExpr(F_PG_PERIOD_BOUND, exprType(arg),
						list_make2(arg, make_text_const(ps->name)),
						InvalidOid, InvalidOid, COERCE_EXPLICIT_CALL);
}

/*
 * add_system_time_quals
 *		Add the quals for a clause about system time to query.
 *
 * varno 1 of the query is the UNION ALL of the table and its history.
 */
static void
add_system_time_quals(Query *query, Relation rel, PeriodSelection *ps)
{
	FormData_pg_period period;
	Node	   *startvar,
			   *endvar;
	Node	   *start,
			   *end;
	List	   *quals = NIL;

	if (ps->kind == PERIOD_SELECT_ALL)
		return;

	if (!GetSystemPeriod(RelationGetRelid(rel), &period))
		elog(ERROR, "table \"%s\" has no system-time period",
			 RelationGetRelationName(rel));
	startvar = (Node *) makeVar(1, period.perstart, TIMESTAMPTZOID, -1,
								InvalidOid, 0);
	endvar = (Node *) makeVar(1, period.perend, TIMESTAMPTZOID, -1,
							  InvalidOid, 0);

	start = eval_const_expressions(NULL, ps->start);
	end = eval_const_expressions(NULL, ps->end);

	if (ps->kind == PERIOD_SELECT_BETWEEN_SYMMETRIC)
	{
		MinMaxExpr *least = makeNode(MinMaxExpr);
		MinMaxExpr *greatest;

		/* LEAST and GREATEST ignore null values, so check them before */
		least->minmaxtype = TIMESTAMPTZOID;
		least->op = IS_LEAST;
		least->args = list_make2(make_checked_bound(ps, start),
								 make_checked_bound(ps, end));
		least->location = -1;
		greatest = copyObject(least);
		greatest->op = IS_GREATEST;

		start = eval_const_expressions(NULL, (Node *) least);
		end = eval_const_expressions(NULL, (Node *) greatest);
	}

	start = (Node *) make_system_time_bound(query, rel, start,
											ps->kind == PERIOD_SELECT_AS_OF);
	if (end)
		end = (Node *) make_system_time_bound(query, rel, end, false);

	/*
	 * The end of the current versions is infinity.  Once that has been
	 * substituted, the qual about it doesn't refer to the table anymore and
	 * is checked once before the scan.
	 */
	switch (ps->kind)
	{
		case PERIOD_SELECT_AS_OF:
			quals = list_make2(make_catalog_op("<=", startvar, start),
							   make_catalog_op(">", endvar, copyObject(start)));
			break;
		case PERIOD_SELECT_FROM_TO:
			quals = list_make3(make_catalog_op("<", startvar, end),
							   make_catalog_op(">", endvar, start),
							   make_catalog_op("<", copyObject(start),
											   copyObject(end)));
			break;
		case PERIOD_SELECT_BETWEEN:
		case PERIOD_SELECT_BETWEEN_SYMMETRIC:
			quals = list_make3(make_catalog_op("<=", startvar, end),
							   make_catalog_op(">", endvar, start),
							   make_catalog_op("<=", copyObject(start),
											   copyObject(end)));
			break;
		case PERIOD_SELECT_CONTAINED_IN:
			quals = list_make2(make_catalog_op(">=", startvar, start),
							   make_catalog_op("<=", endvar, end));
			break;
		case PERIOD_SELECT_ALL:
		case PERIOD_SELECT_PORTION:
			elog(ERROR, "unexpected period clause for system time");
	}

	query->jointree->quals = make_and_qual(query->jointree->quals,
										   (Node *) make_ands_explicit(quals));
}

/*
 * clip_target
 *		Replace a column of the query by the result of GREATEST or LEAST.
 */
static void
clip_target(Query *query, AttrNumber attnum, MinMaxOp op, Node *bound)
{
	TargetEntry *tle = list_nth_node(TargetEntry, query->targetList,
									 attnum - 1);
	MinMaxExpr *expr = makeNode(MinMaxExpr);
	Oid			coltype = exprType((Node *) tle->expr);
	int32		coltypmod = exprTypmod((Node *) tle->expr);
	Oid			basetype = getBaseType(coltype);

	expr->minmaxtype = basetype;
	expr->minmaxcollid = exprCollation((Node *) tle->expr);
	expr->inputcollid = expr->minmaxcollid;
	expr->op = op;
	expr->args = list_make2(tle->expr, bound);
	expr->location = -1;

	tle->expr = (Expr *) coerce_to_target_type(NULL, (Node *) expr, basetype,
											   coltype, coltypmod,
											   COERCION_EXPLICIT,
											   COERCE_IMPLICIT_CAST, -1);
}

/*
 * add_range_quals
 *		Add the quals for a clause about an application-time period or a range
 *		column to the query, and clip the columns for FOR PORTION OF.
 */
static void
add_range_quals(Query *query, Relation rel, PeriodSelection *ps)
{
	FormData_pg_period period;
	bool		is_period = false;
	AttrNumber	attnum = ps->attnum;
	Form_pg_attribute att;
	Oid			basetype,
				rngtype;
	Node	   *var;
	Node	   *bound;
	Node	   *qual;

	if (ps->kind == PERIOD_SELECT_ALL)
		return;

	if (OidIsValid(ps->periodid))
	{
		if (!GetApplicationPeriod(RelationGetRelid(rel), &period))
			elog(ERROR, "table \"%s\" has no application-time period",
				 RelationGetRelationName(rel));
		is_period = true;
		attnum = period.perrange;
	}

	att = TupleDescAttr(RelationGetDescr(rel), attnum - 1);
	basetype = getBaseType(att->atttypid);
	rngtype = type_is_multirange(basetype) ? get_multirange_range(basetype) :
		basetype;
	var = (Node *) makeVar(1, attnum, att->atttypid, att->atttypmod,
						   att->attcollation, 0);
	if (basetype != att->atttypid)
		var = (Node *) makeRelabelType((Expr *) var, basetype, -1,
									   InvalidOid, COERCE_IMPLICIT_CAST);

	/* Make the point in time or the range to compare with */
	if (ps->kind == PERIOD_SELECT_AS_OF)
	{
		bound = eval_const_expressions(NULL,
									   (Node *) make_checked_bound(ps, ps->start));
	}
	else
	{
		bound = (Node *)
			makeFuncExpr(F_PG_PERIOD_RANGE, rngtype,
						 list_make5(makeNullConst(rngtype, -1, InvalidOid),
									ps->start,
									ps->end,
									makeConst(INT4OID, -1, InvalidOid,
											  sizeof(int32),
											  Int32GetDatum(ps->kind),
											  false, true),
									make_text_const(ps->name)),
						 InvalidOid, InvalidOid, COERCE_EXPLICIT_CALL);
		bound = eval_const_expressions(NULL, bound);
	}
	if (!IsA(bound, Const))
		bound = (Node *) make_period_bound(query, castNode(FuncExpr, bound));

	switch (ps->kind)
	{
		case PERIOD_SELECT_AS_OF:
			qual = make_catalog_op("@>", var, bound);
			break;
		case PERIOD_SELECT_FROM_TO:
		case PERIOD_SELECT_BETWEEN:
		case PERIOD_SELECT_BETWEEN_SYMMETRIC:
		case PERIOD_SELECT_PORTION:
			qual = make_catalog_op("&&", var, bound);
			break;
		case PERIOD_SELECT_CONTAINED_IN:
			qual = make_catalog_op("<@", var, bound);

			/* An empty range is contained in any range, but selects nothing */
			if (!is_period)
				qual = make_and_qual(qual, (Node *)
									 makeBoolExpr(NOT_EXPR,
												  list_make1(makeFuncExpr(rngtype == basetype ?
																		  F_ISEMPTY_ANYRANGE :
																		  F_ISEMPTY_ANYMULTIRANGE,
																		  BOOLOID,
																		  list_make1(copyObject(var)),
																		  InvalidOid,
																		  InvalidOid,
																		  COERCE_EXPLICIT_CALL)),
												  -1));
			break;
		default:
			elog(ERROR, "unrecognized period clause: %d", (int) ps->kind);
			qual = NULL;		/* keep compiler quiet */
	}
	query->jointree->quals = make_and_qual(query->jointree->quals, qual);

	if (ps->kind == PERIOD_SELECT_PORTION)
	{
		TargetEntry *tle = list_nth_node(TargetEntry, query->targetList,
										 attnum - 1);
		Node	   *clip = copyObject(bound);

		if (is_period)
		{
			Oid			subtype = get_range_subtype(rngtype);

			/* An unbounded end yields null, which GREATEST and LEAST ignore */
			clip_target(query, period.perstart, IS_GREATEST, (Node *)
						makeFuncExpr(F_LOWER_ANYRANGE, subtype,
									 list_make1(copyObject(bound)),
									 get_typcollation(subtype), InvalidOid,
									 COERCE_EXPLICIT_CALL));
			clip_target(query, period.perend, IS_LEAST, (Node *)
						makeFuncExpr(F_UPPER_ANYRANGE, subtype,
									 list_make1(copyObject(bound)),
									 get_typcollation(subtype), InvalidOid,
									 COERCE_EXPLICIT_CALL));
		}

		if (rngtype != basetype)
			clip = coerce_to_target_type(NULL, clip, rngtype, basetype, -1,
										 COERCION_EXPLICIT,
										 COERCE_IMPLICIT_CAST, -1);
		tle->expr = (Expr *)
			coerce_to_target_type(NULL,
								  make_catalog_op("*", copyObject(var), clip),
								  basetype, att->atttypid, att->atttypmod,
								  COERCION_EXPLICIT, COERCE_IMPLICIT_CAST, -1);
	}
}

/*
 * special_columns_walker
 *		Find references to system columns and to the whole row of a table, or
 *		change them into references to additional columns of the subquery.
 *
 * This modifies the tree in place, like ChangeVarNodes().
 */
static bool
special_columns_walker(Node *node, special_columns_context *context)
{
	if (node == NULL)
		return false;
	if (IsA(node, Var))
	{
		Var		   *var = (Var *) node;

		if (var->varno == context->varno &&
			var->varlevelsup == context->sublevels_up &&
			var->varattno <= 0)
		{
			if (context->firstattno == 0)
				context->attnums = list_append_unique_int(context->attnums,
														  var->varattno);
			else
			{
				foreach_int(attnum, context->attnums)
				{
					if (attnum == var->varattno)
					{
						var->varattno = context->firstattno +
							foreach_current_index(attnum);
						break;
					}
				}
			}
		}
		return false;
	}
	if (IsA(node, Query))
	{
		bool		result;

		context->sublevels_up++;
		result = query_tree_walker((Query *) node, special_columns_walker,
								   context, 0);
		context->sublevels_up--;
		return result;
	}
	return expression_tree_walker(node, special_columns_walker, context);
}

/*
 * find_special_columns
 *		Prepare the parsetree for the replacement of a table by a subquery.
 *
 * A subquery doesn't have system columns, so it needs additional columns for
 * those that are referenced.  Then a reference to the whole row would include
 * them, so that has to become an additional column, too.
 *
 * Returns a list of the attribute numbers of the additional columns.
 */
static List *
find_special_columns(Query *parsetree, int rt_index, Relation rel)
{
	special_columns_context context;
	bool		found = false;

	context.varno = rt_index;
	context.sublevels_up = 0;
	context.attnums = NIL;
	context.firstattno = 0;
	(void) query_tree_walker(parsetree, special_columns_walker, &context, 0);

	foreach_int(attnum, context.attnums)
	{
		if (attnum < 0)
			found = true;
	}
	if (!found)
		return NIL;

	context.firstattno = RelationGetNumberOfAttributes(rel) + 1;
	(void) query_tree_walker(parsetree, special_columns_walker, &context, 0);

	return context.attnums;
}

/*
 * make_column_targets
 *		Make a target list with the given columns of varno 1.
 *
 * "attnums" has the column number for each column of "rel", or 0 to get a
 * null value.  If it's NULL, it's all of them.  The columns are followed by
 * the given system columns.
 */
static List *
make_column_targets(Relation rel, const AttrNumber *attnums, List *syscols)
{
	TupleDesc	tupdesc = RelationGetDescr(rel);
	List	   *result = NIL;
	TargetEntry *tle;

	for (int i = 0; i < tupdesc->natts; i++)
	{
		Form_pg_attribute att = TupleDescAttr(tupdesc, i);
		AttrNumber	attnum = attnums ? attnums[i] : i + 1;
		Expr	   *expr;

		/* expandRTE() and others expect dropped columns to be like this */
		if (att->attisdropped)
			expr = (Expr *) makeNullConst(INT4OID, -1, InvalidOid);
		else if (attnum == 0)
			expr = (Expr *) makeNullConst(att->atttypid, att->atttypmod,
										  att->attcollation);
		else
			expr = (Expr *) makeVar(1, attnum, att->atttypid, att->atttypmod,
									att->attcollation, 0);
		result = lappend(result,
						 makeTargetEntry(expr, i + 1,
										 pstrdup(NameStr(att->attname)),
										 false));
	}

	foreach_int(attnum, syscols)
	{
		const FormData_pg_attribute *att = SystemAttributeDefinition(attnum);

		tle = makeTargetEntry((Expr *) makeVar(1, attnum,
											   att->atttypid,
											   att->atttypmod,
											   att->attcollation, 0),
							  list_length(result) + 1,
							  pstrdup(NameStr(att->attname)),
							  false);
		result = lappend(result, tle);
	}

	return result;
}

/*
 * add_special_columns
 *		Add what find_special_columns() has found to the subquery.
 */
static void
add_special_columns(Query *query, Relation rel, List *attnums, bool is_union)
{
	List	   *targets = list_copy(query->targetList);

	foreach_int(attnum, attnums)
	{
		Expr	   *expr;
		const char *name;

		if (attnum < 0)
		{
			const FormData_pg_attribute *att = SystemAttributeDefinition(attnum);

			expr = (Expr *) makeVar(1, is_union ?
									UnionSystemColumn(rel, attnum) : attnum,
									att->atttypid, att->atttypmod,
									att->attcollation, 0);
			name = NameStr(att->attname);
		}
		else
		{
			RowExpr    *row = makeNode(RowExpr);

			foreach_node(TargetEntry, tle, targets)
				row->args = lappend(row->args, copyObject(tle->expr));
			row->row_typeid = rel->rd_rel->reltype;
			row->row_format = COERCE_IMPLICIT_CAST;
			row->location = -1;
			expr = (Expr *) row;
			name = "wholerow";
		}
		query->targetList =
			lappend(query->targetList,
					makeTargetEntry(expr, list_length(query->targetList) + 1,
									pstrdup(name), false));
	}
}

/*
 * all_system_columns
 *		List all system columns in the order of UnionSystemColumn().
 */
static List *
all_system_columns(void)
{
	List	   *result = NIL;

	for (int attnum = -1; attnum > FirstLowInvalidHeapAttributeNumber; attnum--)
		result = lappend_int(result, attnum);
	return result;
}

/*
 * make_simple_query
 *		Make a query SELECT targetlist FROM rte.
 */
static Query *
make_simple_query(RangeTblEntry *rte, RTEPermissionInfo *perminfo,
				  List *targetlist)
{
	Query	   *query = makeNode(Query);
	RangeTblRef *rtr = makeNode(RangeTblRef);

	query->commandType = CMD_SELECT;
	query->querySource = QSRC_ORIGINAL;
	query->canSetTag = true;
	query->rtable = list_make1(rte);
	if (perminfo)
	{
		query->rteperminfos = list_make1(perminfo);
		rte->perminfoindex = 1;
	}
	query->targetList = targetlist;
	rtr->rtindex = 1;
	query->jointree = makeFromExpr(list_make1(rtr), NULL);

	return query;
}

/*
 * make_history_attrmap
 *		Map the columns of a table to those of its history.
 *
 * The history has the same columns, but not in the same place.  It can also
 * have columns that have been dropped from the table.
 */
static AttrMap *
make_history_attrmap(Relation rel, Oid histrelid)
{
	AttrMap    *attmap = make_attrmap(RelationGetNumberOfAttributes(rel));

	for (int i = 0; i < attmap->maplen; i++)
	{
		Form_pg_attribute att = TupleDescAttr(RelationGetDescr(rel), i);

		if (!att->attisdropped)
			attmap->attnums[i] = get_attnum(histrelid, NameStr(att->attname));
	}
	return attmap;
}

/*
 * MapPoliciesToHistory
 *		Change quals about a table so that they refer to its history.
 */
List *
MapPoliciesToHistory(List *quals, int rt_index, Relation rel, Oid histrelid)
{
	AttrMap    *attmap = make_history_attrmap(rel, histrelid);
	bool		found_whole_row;
	Node	   *result;

	result = map_variable_attnos((Node *) quals, rt_index, 0, attmap,
								 get_rel_type_id(histrelid),
								 &found_whole_row);
	free_attrmap(attmap);

	return castNode(List, result);
}

/*
 * make_history_query
 *		Make a query that reads the old versions of rows of a table.
 */
static Query *
make_history_query(Relation rel, RangeTblEntry *rte,
				   RTEPermissionInfo *perminfo)
{
	Oid			histrelid = GetHistoryTable(RelationGetRelid(rel));
	Relation	histrel;
	AttrMap    *attmap;
	RangeTblEntry *histrte;
	RTEPermissionInfo *histperminfo;
	Query	   *result;
	int			i;

	/* The caller has locked the table, but not the history */
	histrel = table_open(histrelid, AccessShareLock);

	attmap = make_history_attrmap(rel, histrelid);

	histrte = makeNode(RangeTblEntry);
	histrte->rtekind = RTE_RELATION;
	histrte->relid = histrelid;
	histrte->relkind = histrel->rd_rel->relkind;
	histrte->rellockmode = AccessShareLock;
	histrte->inh = true;
	histrte->inFromCl = true;
	histrte->noPeriodDefaults = true;
	histrte->eref = makeAlias(RelationGetRelationName(histrel), NIL);
	for (i = 0; i < RelationGetNumberOfAttributes(histrel); i++)
	{
		Form_pg_attribute att = TupleDescAttr(RelationGetDescr(histrel), i);

		histrte->eref->colnames =
			lappend(histrte->eref->colnames,
					makeString(att->attisdropped ? pstrdup("") :
							   pstrdup(NameStr(att->attname))));
	}

	/*
	 * The privileges are checked on the table itself, so none are required
	 * here.  But we need to know whose policies apply.
	 */
	histrte->historyOf = RelationGetRelid(rel);
	histperminfo = makeNode(RTEPermissionInfo);
	histperminfo->relid = histrelid;
	histperminfo->inh = true;
	histperminfo->requiredPerms = 0;
	histperminfo->checkAsUser = perminfo->checkAsUser;

	result = make_simple_query(histrte, histperminfo,
							   make_column_targets(rel, attmap->attnums,
												   all_system_columns()));

	/*
	 * All partitions share one history, so pick the rows of this one.  The
	 * user may not have the right to see the other rows, so this has to
	 * happen before any function in the query can look at them.
	 */
	if (rel->rd_rel->relispartition)
	{
		List	   *partqual = copyObject(RelationGetPartitionQual(rel));
		bool		found_whole_row;

		partqual = (List *) map_variable_attnos((Node *) partqual, 1, 0,
												attmap, InvalidOid,
												&found_whole_row);
		if (partqual != NIL)
			histrte->securityQuals =
				list_make1(make_ands_explicit(partqual));
	}

	free_attrmap(attmap);
	table_close(histrel, NoLock);

	return result;
}

/*
 * make_versions_rte
 *		Make an RTE for the UNION ALL of a table and its history.
 */
static RangeTblEntry *
make_versions_rte(Relation rel, RangeTblEntry *rte,
				  RTEPermissionInfo *perminfo)
{
	RangeTblEntry *mainrte;
	RangeTblEntry *result;
	Query	   *query;
	Query	   *arms[2];
	SetOperationStmt *setop;
	RangeTblRef *rtr;

	mainrte = copyObject(rte);
	perminfo->requiredPerms |= ACL_SELECT_HISTORY;

	arms[0] = make_simple_query(mainrte, copyObject(perminfo),
								make_column_targets(rel, NULL,
													all_system_columns()));
	arms[1] = make_history_query(rel, rte, perminfo);

	query = makeNode(Query);
	query->commandType = CMD_SELECT;
	query->querySource = QSRC_ORIGINAL;
	query->canSetTag = true;
	query->jointree = makeFromExpr(NIL, NULL);
	query->targetList = copyObject(arms[0]->targetList);

	setop = makeNode(SetOperationStmt);
	setop->op = SETOP_UNION;
	setop->all = true;

	for (int i = 0; i < 2; i++)
	{
		RangeTblEntry *armrte = makeNode(RangeTblEntry);

		armrte->rtekind = RTE_SUBQUERY;
		armrte->subquery = arms[i];
		armrte->eref = makeAlias(psprintf("*SELECT* %d", i + 1), NIL);
		foreach_node(TargetEntry, tle, arms[i]->targetList)
			armrte->eref->colnames = lappend(armrte->eref->colnames,
											 makeString(pstrdup(tle->resname)));
		query->rtable = lappend(query->rtable, armrte);
	}
	rtr = makeNode(RangeTblRef);
	rtr->rtindex = 1;
	setop->larg = (Node *) rtr;
	rtr = makeNode(RangeTblRef);
	rtr->rtindex = 2;
	setop->rarg = (Node *) rtr;

	foreach_node(TargetEntry, tle, query->targetList)
	{
		Oid			type = exprType((Node *) tle->expr);
		int32		typmod = exprTypmod((Node *) tle->expr);
		Oid			collation = exprCollation((Node *) tle->expr);

		setop->colTypes = lappend_oid(setop->colTypes, type);
		setop->colTypmods = lappend_int(setop->colTypmods, typmod);
		setop->colCollations = lappend_oid(setop->colCollations, collation);
		tle->expr = (Expr *) makeVar(1, tle->resno, type, typmod, collation, 0);
	}
	query->setOperations = (Node *) setop;

	result = makeNode(RangeTblEntry);
	result->rtekind = RTE_SUBQUERY;
	result->subquery = query;
	result->inFromCl = true;
	result->alias = copyObject(rte->alias);
	result->eref = copyObject(rte->eref);
	while (list_length(result->eref->colnames) < list_length(query->targetList))
	{
		TargetEntry *tle = list_nth_node(TargetEntry, query->targetList,
										 list_length(result->eref->colnames));

		result->eref->colnames = lappend(result->eref->colnames,
										 makeString(pstrdup(tle->resname)));
	}

	return result;
}

/*
 * select_period_columns
 *		Require SELECT privilege on the columns that a clause uses.
 */
static void
select_period_columns(Relation rel, PeriodSelection *ps,
					  RTEPermissionInfo *perminfo)
{
	AttrNumber	attnums[2] = {ps->attnum, ps->attnum};

	if (ps->kind == PERIOD_SELECT_ALL)
		return;

	if (OidIsValid(ps->periodid))
	{
		FormData_pg_period period;

		if (ps->system ?
			!GetSystemPeriod(RelationGetRelid(rel), &period) :
			!GetApplicationPeriod(RelationGetRelid(rel), &period))
			elog(ERROR, "table \"%s\" has no such period",
				 RelationGetRelationName(rel));
		attnums[0] = period.perstart;
		attnums[1] = period.perend;
	}

	for (int i = 0; i < 2; i++)
		perminfo->selectedCols =
			bms_add_member(perminfo->selectedCols,
						   attnums[i] - FirstLowInvalidHeapAttributeNumber);
}

/*
 * PeriodSelectionsNeedSubquery
 *		Do the clauses have to be expanded by MakePeriodSubquery()?
 *
 * The clauses of a view that select from the tables in it don't.  They are for
 * PushDownPeriodSelections().
 */
bool
PeriodSelectionsNeedSubquery(RangeTblEntry *rte)
{
	foreach_node(PeriodSelection, ps, rte->periodSelections)
	{
		if (OidIsValid(ps->periodid) || ps->attnum != 0)
			return true;
	}
	return false;
}

/*
 * default_period_selection
 *		Make a clause AS OF for one of the parameters.
 */
static PeriodSelection *
default_period_selection(Relation rel, const char *name, Node *time)
{
	PeriodSelection *ps = makeNode(PeriodSelection);

	ps->kind = PERIOD_SELECT_AS_OF;
	ps->name = pstrdup(name);
	ps->start = time;
	ps->location = -1;
	if (!LookupPeriodSelection(rel, ps, false))
		elog(ERROR, "table \"%s\" has no period \"%s\"",
			 RelationGetRelationName(rel), name);

	return ps;
}

/*
 * AddDefaultPeriodSelections
 *		Apply default_system_time and default_valid_time to a table.
 *
 * They have no effect on a table that has its own clause for the period.
 */
void
AddDefaultPeriodSelections(RangeTblEntry *rte, Relation rel)
{
	PeriodDefaults defaults;
	FormData_pg_period period;
	bool		has_system = false;
	bool		has_application = false;

	if (rte->noPeriodDefaults ||
		(rte->relkind != RELKIND_RELATION &&
		 rte->relkind != RELKIND_PARTITIONED_TABLE))
		return;

	GetPeriodDefaults(&defaults);
	if (!defaults.has_system_time && !defaults.has_valid_time)
		return;

	foreach_node(PeriodSelection, ps, rte->periodSelections)
	{
		if (ps->system)
			has_system = true;
		else if (OidIsValid(ps->periodid))
			has_application = true;
	}

	/*
	 * A sample is taken from the table, not from its history.  ONLY doesn't
	 * return anything from a partitioned table, whatever the time is.
	 */
	if (!has_system && defaults.has_system_time &&
		rel->rd_rel->relversioning == RELVERSIONING_CURRENT &&
		(rte->inh || rte->relkind != RELKIND_PARTITIONED_TABLE))
	{
		if (rte->tablesample)
			ereport(ERROR,
					(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
					 errmsg("TABLESAMPLE cannot be used with a system-versioned table while \"%s\" is set",
							"default_system_time")));

		rte->periodSelections =
			lappend(rte->periodSelections,
					default_period_selection(rel, SYSTEM_PERIOD_NAME, (Node *)
											 makeConst(TIMESTAMPTZOID, -1,
													   InvalidOid,
													   sizeof(TimestampTz),
													   TimestampTzGetDatum(defaults.system_time),
													   false, true)));
	}

	if (!has_application && defaults.has_valid_time &&
		GetApplicationPeriod(RelationGetRelid(rel), &period))
	{
		Oid			boundtype = TupleDescAttr(RelationGetDescr(rel),
											  period.perstart - 1)->atttypid;
		Node	   *time;

		time = (Node *) makeConst(TIMESTAMPOID, -1, InvalidOid,
								  sizeof(Timestamp),
								  TimestampGetDatum(defaults.valid_time), false, true);

		/* It's one of date, timestamp and timestamptz */
		time = coerce_to_target_type(NULL, time, TIMESTAMPOID, boundtype, -1,
									 COERCION_EXPLICIT, COERCE_IMPLICIT_CAST,
									 -1);
		rte->periodSelections =
			lappend(rte->periodSelections,
					default_period_selection(rel, NameStr(period.pername),
											 time));
	}
}

/*
 * PeriodSelectionsNeedHistory
 *		Does a view show old versions of rows with these clauses?
 *
 * If it does, SELECT HISTORY is required on the view.  Otherwise, everyone who
 * can use the view could look into the history with the privileges of the
 * view's owner.
 */
bool
PeriodSelectionsNeedHistory(RangeTblEntry *rte, Relation view)
{
	PeriodDefaults defaults;

	foreach_node(PeriodSelection, ps, rte->periodSelections)
	{
		if (ps->system)
			return true;
	}

	GetPeriodDefaults(&defaults);
	if (defaults.has_system_time)
	{
		PeriodSelection ps = {.type = T_PeriodSelection};

		ps.name = SYSTEM_PERIOD_NAME;
		return LookupPeriodSelection(view, &ps, false) && ps.system;
	}

	return false;
}

/*
 * MakePeriodSubquery
 *		Make the subquery that replaces a table with period clauses.
 *
 * The caller has to put it into the RTE.  This also changes the references to
 * system columns in the parsetree.
 */
Query *
MakePeriodSubquery(Query *parsetree, int rt_index, Relation rel)
{
	RangeTblEntry *rte = rt_fetch(rt_index, parsetree->rtable);
	List	   *selections = rte->periodSelections;
	RangeTblEntry *newrte;
	RTEPermissionInfo *perminfo;
	PeriodSelection *system = NULL;
	List	   *remaining = NIL;
	List	   *special_columns;
	Query	   *result;

	/* The original RTE goes into the subquery, without the clauses */
	newrte = copyObject(rte);
	newrte->noPeriodDefaults = true;
	newrte->lateral = false;
	perminfo = copyObject(getRTEPermissionInfo(parsetree->rteperminfos, rte));

	foreach_node(PeriodSelection, ps, selections)
	{
		if (!OidIsValid(ps->periodid) && ps->attnum == 0)
			remaining = lappend(remaining, ps);
		else if (ps->system)
		{
			/* It could have been suspended or dropped since */
			if (rel->rd_rel->relversioning != RELVERSIONING_CURRENT)
				ereport(ERROR,
						(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
						 errmsg("table \"%s\" does not have system versioning",
								RelationGetRelationName(rel))));
			system = ps;
		}
		select_period_columns(rel, ps, perminfo);
	}
	newrte->periodSelections = remaining;

	special_columns = find_special_columns(parsetree, rt_index, rel);

	if (system)
		newrte = make_versions_rte(rel, newrte, perminfo);
	result = make_simple_query(newrte, system ? NULL : perminfo,
							   make_column_targets(rel, NULL, NIL));
	if (system)
		add_system_time_quals(result, rel, system);

	foreach_node(PeriodSelection, ps, selections)
	{
		if (!ps->system && (OidIsValid(ps->periodid) || ps->attnum != 0))
			add_range_quals(result, rel, ps);
	}

	/* Only now, because the whole row has to include the clipped columns */
	add_special_columns(result, rel, special_columns, system != NULL);

	return result;
}

/*
 * push_down_walker
 *		Add period clauses to the tables in a view's query.
 */
static bool
push_down_walker(Node *node, push_down_context *context)
{
	if (node == NULL)
		return false;
	if (IsA(node, RangeTblEntry))
	{
		RangeTblEntry *rte = (RangeTblEntry *) node;
		Relation	rel;

		if (rte->rtekind != RTE_RELATION ||
			(rte->relkind != RELKIND_RELATION &&
			 rte->relkind != RELKIND_PARTITIONED_TABLE &&
			 rte->relkind != RELKIND_VIEW))
			return false;

		rel = relation_open(rte->relid, NoLock);
		foreach_node(PeriodSelection, outer, context->selections)
		{
			PeriodSelection *ps = copyObject(outer);
			bool		own = false;

			if (!LookupPeriodSelection(rel, ps, false) || ps->attnum != 0)
				continue;
			context->found[foreach_current_index(outer)] = true;

			/* A clause in the view itself has precedence */
			foreach_node(PeriodSelection, other, rte->periodSelections)
			{
				if (strcmp(other->name, ps->name) == 0)
					own = true;
			}
			if (own)
				continue;

			if (ps->boundtype != outer->boundtype)
				ereport(ERROR,
						(errcode(ERRCODE_DATATYPE_MISMATCH),
						 errmsg("period \"%s\" has different data types in the tables of a view",
								ps->name),
						 errdetail("In table \"%s\" it is %s instead of %s.",
								   RelationGetRelationName(rel),
								   format_type_be(ps->boundtype),
								   format_type_be(outer->boundtype))));

			/*
			 * If the view groups by the primary key and uses other columns as
			 * well, it can't have more than one version of a row.  The parser
			 * takes care of this if the clause is in the same query.
			 */
			if (ps->system && ps->kind != PERIOD_SELECT_AS_OF)
			{
				Oid			conoid;

				(void) get_primary_key_attnos(rte->relid, false, &conoid);
				if (list_member_oid(context->constraintDeps, conoid))
					ereport(ERROR,
							(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
							 errmsg("only FOR SYSTEM_TIME AS OF can be used with a view that groups by the primary key of table \"%s\"",
									RelationGetRelationName(rel))));
			}

			rte->periodSelections = lappend(rte->periodSelections, ps);
		}
		relation_close(rel, NoLock);
		return false;
	}
	if (IsA(node, Query))
	{
		List	   *save_constraintDeps = context->constraintDeps;

		context->constraintDeps = ((Query *) node)->constraintDeps;
		(void) query_tree_walker((Query *) node, push_down_walker, context,
								 QTW_EXAMINE_RTES_BEFORE);
		context->constraintDeps = save_constraintDeps;
		return false;
	}
	return expression_tree_walker(node, push_down_walker, context);
}

/*
 * PushDownPeriodSelections
 *		Apply the period clauses of a view to the tables in its query.
 */
void
PushDownPeriodSelections(Query *viewquery, List *selections, Relation view)
{
	push_down_context context;

	context.selections = selections;
	context.constraintDeps = NIL;
	context.found = palloc0_array(bool, list_length(selections));

	(void) push_down_walker((Node *) viewquery, &context);

	/* The view or a table could have been changed after parse analysis */
	foreach_node(PeriodSelection, ps, selections)
	{
		if (!context.found[foreach_current_index(ps)])
			ereport(ERROR,
					(errcode(ERRCODE_UNDEFINED_OBJECT),
					 errmsg("no table in view \"%s\" has a period \"%s\"",
							RelationGetRelationName(view), ps->name)));
	}
	pfree(context.found);
}

/*
 * period_defaults_apply
 *		Do default_system_time and default_valid_time apply at the moment?
 *
 * Referential integrity checks need the current rows.  They would fail if
 * someone could hide rows from them.  The same goes for replication.
 */
static bool
period_defaults_apply(void)
{
	return !InNoForceRLSOperation() && !am_walsender &&
		!IsLogicalWorker();
}

/*
 * GetPeriodDefaults
 *		Get the default times that apply at the moment.
 */
void
GetPeriodDefaults(PeriodDefaults *defaults)
{
	memset(defaults, 0, sizeof(PeriodDefaults));

	/* Usually there are none */
	if (default_system_time[0] == '\0' && default_valid_time[0] == '\0')
		return;
	if (!period_defaults_apply())
		return;

	if (default_system_time[0] != '\0')
	{
		defaults->has_system_time = true;
		defaults->system_time = default_system_time_value;
	}
	if (default_valid_time[0] != '\0')
	{
		defaults->has_valid_time = true;
		defaults->valid_time = default_valid_time_value;
	}
}

/*
 * PeriodDefaultsEqual
 */
bool
PeriodDefaultsEqual(const PeriodDefaults *a, const PeriodDefaults *b)
{
	return a->has_system_time == b->has_system_time &&
		a->has_valid_time == b->has_valid_time &&
		a->system_time == b->system_time &&
		a->valid_time == b->valid_time;
}

/*
 * PeriodDefaultsAffect
 *		Do the default times make a difference for this table?
 */
bool
PeriodDefaultsAffect(Relation rel)
{
	PeriodDefaults defaults;

	GetPeriodDefaults(&defaults);

	return (defaults.has_system_time &&
			rel->rd_rel->relversioning == RELVERSIONING_CURRENT) ||
		(defaults.has_valid_time &&
		 GetApplicationPeriod(RelationGetRelid(rel), NULL));
}

/*
 * replace_guc_string
 *		Replace the string that a check_hook has got.
 */
static bool
replace_guc_string(char **newval, const char *str)
{
	char	   *copy = guc_strdup(LOG, str);

	if (!copy)
		return false;
	guc_free(*newval);
	*newval = copy;
	return true;
}

/*
 * GUC check_hook for default_system_time
 *
 * Store the time in a form that doesn't depend on other settings or on the
 * current time.  Otherwise the string would mean something else in a parallel
 * worker, or when the parameter is restored later.
 */
bool
check_default_system_time(char **newval, void **extra, GucSource source)
{
	ErrorSaveContext escontext = {T_ErrorSaveContext};
	Datum		value;
	TimestampTz *result;
	struct pg_tm tm;
	fsec_t		fsec;
	int			tz;
	char		buf[MAXDATELEN + 1];

	if ((*newval)[0] == '\0')
		return true;

	if (!DirectInputFunctionCallSafe(timestamptz_in, *newval, InvalidOid, -1,
									 (Node *) &escontext, &value))
		return false;

	if (TIMESTAMP_NOT_FINITE(DatumGetTimestampTz(value)))
	{
		GUC_check_errdetail("The time must be finite.");
		return false;
	}

	if (timestamp2tm(DatumGetTimestampTz(value), &tz, &tm, &fsec, NULL, NULL) != 0)
		return false;
	EncodeDateTime(&tm, fsec, true, tz, NULL, USE_ISO_DATES, buf);
	if (!replace_guc_string(newval, buf))
		return false;

	result = (TimestampTz *) guc_malloc(LOG, sizeof(TimestampTz));
	if (!result)
		return false;
	*result = DatumGetTimestampTz(value);
	*extra = result;

	return true;
}

/*
 * GUC assign_hook for default_system_time
 */
void
assign_default_system_time(const char *newval, void *extra)
{
	if (extra)
		default_system_time_value = *(TimestampTz *) extra;
}

/*
 * GUC check_hook for default_valid_time
 */
bool
check_default_valid_time(char **newval, void **extra, GucSource source)
{
	ErrorSaveContext escontext = {T_ErrorSaveContext};
	Datum		value;
	Timestamp  *result;
	struct pg_tm tm;
	fsec_t		fsec;
	char		buf[MAXDATELEN + 1];

	if ((*newval)[0] == '\0')
		return true;

	if (!DirectInputFunctionCallSafe(timestamp_in, *newval, InvalidOid, -1,
									 (Node *) &escontext, &value))
		return false;

	if (TIMESTAMP_NOT_FINITE(DatumGetTimestamp(value)))
	{
		GUC_check_errdetail("The time must be finite.");
		return false;
	}

	if (timestamp2tm(DatumGetTimestamp(value), NULL, &tm, &fsec, NULL, NULL) != 0)
		return false;
	EncodeDateTime(&tm, fsec, false, 0, NULL, USE_ISO_DATES, buf);
	if (!replace_guc_string(newval, buf))
		return false;

	result = (Timestamp *) guc_malloc(LOG, sizeof(Timestamp));
	if (!result)
		return false;
	*result = DatumGetTimestamp(value);
	*extra = result;

	return true;
}

/*
 * GUC assign_hook for default_valid_time
 */
void
assign_default_valid_time(const char *newval, void *extra)
{
	if (extra)
		default_valid_time_value = *(Timestamp *) extra;
}
