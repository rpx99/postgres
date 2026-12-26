/*-------------------------------------------------------------------------
 *
 * rewriteOverlapping.c
 *		Expansion of OVERLAPPING PERIOD: temporal joins.
 *
 * A temporal join gives the same result at each point in time as the ordinary
 * one applied to the rows that are valid at that time.  There
 * is no executor support for this.  Rather, we replace it by ordinary joins
 * and subqueries here, after the views in the query have been expanded and
 * row-level security has been applied.
 *
 * In the following, "l" and "r" are the two sides of a join, "p" is the period
 * of either, and "quals" is the join condition.
 *
 * An inner join just gets another qual:
 *
 *		l JOIN r ON quals AND l.p && r.p
 *
 * and the common period is l.p * r.p.  In a left join, the left side stays as
 * it is.  It gets joined to the matching rows and to the parts of l.p that no
 * row matches:
 *
 *		l CROSS JOIN LATERAL
 *			(SELECT r.*, l.p * r.p AS vt FROM r WHERE quals AND l.p && r.p
 *			 UNION ALL
 *			 SELECT NULL, ..., g.vt
 *			 FROM (SELECT range_agg(r.p) AS m
 *				   FROM r WHERE quals AND l.p && r.p) x,
 *				  LATERAL unnest(multirange(l.p) - coalesce(x.m, '{}')) g(vt))
 *
 * A right join is the mirror image of that.  An anti join has only the second
 * part of the UNION ALL, and so has a semi join, but with
 *
 *				  LATERAL unnest(multirange(l.p) * x.m) g(vt)
 *
 * A full join is
 *
 *		(SELECT l.*, r.*, vt FROM l LEFT JOIN r ON quals
 *			OVERLAPPING PERIOD (l.p, r.p) AS vt
 *		 UNION ALL
 *		 SELECT NULL, ..., r.*, vt FROM r LEFT ANTI JOIN l ON quals
 *			OVERLAPPING PERIOD (r.p, l.p) AS vt)
 *
 *
 * Portions Copyright (c) 1996-2026, PostgreSQL Global Development Group
 * Portions Copyright (c) 1994, Regents of the University of California
 *
 * IDENTIFICATION
 *	  src/backend/rewrite/rewriteOverlapping.c
 *
 *-------------------------------------------------------------------------
 */
#include "postgres.h"

#include "access/htup_details.h"
#include "access/table.h"
#include "catalog/pg_aggregate.h"
#include "catalog/pg_class.h"
#include "catalog/pg_operator.h"
#include "catalog/pg_range.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include "nodes/makefuncs.h"
#include "nodes/nodeFuncs.h"
#include "optimizer/optimizer.h"
#include "optimizer/prep.h"
#include "parser/analyze.h"
#include "parser/parse_oper.h"
#include "parser/parse_relation.h"
#include "parser/parsetree.h"
#include "rewrite/rewriteManip.h"
#include "rewrite/rewriteOverlapping.h"
#include "utils/builtins.h"
#include "utils/fmgroids.h"
#include "utils/lsyscache.h"
#include "utils/rel.h"
#include "utils/syscache.h"
#include "utils/typcache.h"

/*
 * An input with more range table entries than this isn't duplicated, but
 * becomes a CTE.  Otherwise the size of the query could grow exponentially
 * with the nesting depth of temporal joins.
 */
#define MAX_DUPLICATED_RTES		16

/*
 * A part of a query that has been moved into a subquery
 *
 * The output columns are first the given Vars of the original query, then the
 * other expressions that were wanted, in particular the period.
 */
typedef struct MovedInput
{
	Query	   *query;			/* the subquery, as a child of the original
								 * query */
	Relids		relids;			/* relations and joins that were moved */
	List	   *vars;			/* Vars that refer to them, varlevelsup = 0 */
	AttrNumber	periodattno;	/* output column with the period */
	CommonTableExpr *cte;		/* if set, use this rather than the query */
	int			ctedepth;		/* depth of the query that contains it */
} MovedInput;

typedef struct collect_vars_context
{
	Relids		relids;
	List	   *vars;
	int			sublevels_up;
} collect_vars_context;

typedef struct renumber_context
{
	int		   *rtmap;			/* new RT index for each old one, or 0 */
	int			sublevels_up;
} renumber_context;

typedef struct replace_vars_context
{
	MovedInput *input;
	int			depth;			/* how much deeper is the tree than the Vars? */
	int			newvarno;		/* RT index of the new relation */
	int			attoffset;		/* where its columns begin */
	int			ojrelid;		/* join that doesn't exist any more, or 0 */
	Relids		nullingrels;	/* to be added */
	int			sublevels_up;
} replace_vars_context;

static void rewrite_join_tree(Query *query, Node *jtnode);
static void rewrite_temporal_join(Query *query, JoinExpr *outer);
static void rewrite_one_sided_join(Query *query, JoinExpr *outer);
static void rewrite_full_join(Query *query, JoinExpr *outer);


/*
 * RewriteOverlapping
 *		Expand all OVERLAPPING PERIOD clauses at this level of the query.
 *
 * This modifies the query in place.
 */
void
RewriteOverlapping(Query *query)
{
	bool		found = false;

	check_stack_depth();

	foreach_node(RangeTblEntry, rte, query->rtable)
	{
		if (rte->periodKind != RTE_PERIOD_NONE)
		{
			found = true;
			break;
		}
	}
	if (!found)
		return;

	foreach_ptr(Node, jtnode, query->jointree->fromlist)
		rewrite_join_tree(query, jtnode);
}

/*
 * rewrite_join_tree
 *		Expand the temporal joins in a jointree, from the bottom to the top.
 */
static void
rewrite_join_tree(Query *query, Node *jtnode)
{
	JoinExpr   *j;

	check_stack_depth();

	if (!IsA(jtnode, JoinExpr))
		return;					/* there are no nested FromExprs yet */
	j = (JoinExpr *) jtnode;

	rewrite_join_tree(query, j->larg);
	rewrite_join_tree(query, j->rarg);

	if (IsA(j->rarg, RangeTblRef) &&
		rt_fetch(((RangeTblRef *) j->rarg)->rtindex,
				 query->rtable)->periodKind == RTE_PERIOD_JOIN)
		rewrite_temporal_join(query, j);
}

/*
 * collect_vars_walker
 *		Collect the distinct Vars that refer to any of the relids.
 */
static bool
collect_vars_walker(Node *node, collect_vars_context *context)
{
	if (node == NULL)
		return false;
	if (IsA(node, Var))
	{
		Var		   *var = (Var *) node;

		if (var->varlevelsup == context->sublevels_up &&
			bms_is_member(var->varno, context->relids))
		{
			foreach_node(Var, other, context->vars)
			{
				if (other->varno == var->varno &&
					other->varattno == var->varattno)
					return false;
			}
			var = copyObject(var);
			var->varlevelsup = 0;
			context->vars = lappend(context->vars, var);
		}
		return false;
	}
	if (IsA(node, Query))
	{
		bool		result;

		context->sublevels_up++;
		result = query_tree_walker((Query *) node, collect_vars_walker,
								   context, 0);
		context->sublevels_up--;
		return result;
	}
	return expression_tree_walker(node, collect_vars_walker, context);
}

/*
 * renumber_walker
 *		Adjust the RT indexes in a new subquery.
 *
 * It has been made by IncrementVarSublevelsUp(), so all Vars refer to the
 * parent query.  Those that refer to a relation that was moved into the
 * subquery have to refer to the subquery itself.
 */
static bool
renumber_walker(Node *node, renumber_context *context)
{
	if (node == NULL)
		return false;
	if (IsA(node, Var))
	{
		Var		   *var = (Var *) node;

		if (var->varlevelsup == context->sublevels_up + 1 &&
			context->rtmap[var->varno] != 0)
		{
			Bitmapset  *nullingrels = NULL;
			int			i = -1;

			var->varno = context->rtmap[var->varno];
			var->varlevelsup--;

			/* Joins outside of the subquery don't matter here */
			while ((i = bms_next_member(var->varnullingrels, i)) >= 0)
			{
				if (context->rtmap[i] != 0)
					nullingrels = bms_add_member(nullingrels,
												 context->rtmap[i]);
			}
			var->varnullingrels = nullingrels;

			/* We don't need this any more */
			var->varnosyn = 0;
			var->varattnosyn = 0;
		}
		return false;
	}
	if (context->sublevels_up == 0)
	{
		if (IsA(node, RangeTblRef))
		{
			RangeTblRef *rtr = (RangeTblRef *) node;

			rtr->rtindex = context->rtmap[rtr->rtindex];
			Assert(rtr->rtindex != 0);
			return false;
		}
		if (IsA(node, JoinExpr))
		{
			JoinExpr   *j = (JoinExpr *) node;

			if (j->rtindex != 0)
				j->rtindex = context->rtmap[j->rtindex];
			/* fall through to examine children */
		}
	}
	if (IsA(node, Query))
	{
		bool		result;

		context->sublevels_up++;
		result = query_tree_walker((Query *) node, renumber_walker,
								   context, 0);
		context->sublevels_up--;
		return result;
	}
	return expression_tree_walker(node, renumber_walker, context);
}

/*
 * replace_vars_walker
 *		Let Vars refer to the output of a subquery, see replace_moved_vars().
 */
static bool
replace_vars_walker(Node *node, replace_vars_context *context)
{
	if (node == NULL)
		return false;
	if (IsA(node, Var))
	{
		Var		   *var = (Var *) node;

		if (var->varlevelsup == context->sublevels_up + context->depth &&
			bms_is_member(var->varno, context->input->relids))
		{
			int			attno = context->attoffset;

			foreach_node(Var, other, context->input->vars)
			{
				attno++;
				if (other->varno == var->varno &&
					other->varattno == var->varattno)
				{
					var->varno = context->newvarno;
					var->varattno = attno;
					var->varlevelsup = context->sublevels_up;
					var->varnullingrels =
						bms_difference(var->varnullingrels,
									   context->input->relids);
					if (context->ojrelid != 0)
						var->varnullingrels =
							bms_del_member(var->varnullingrels,
										   context->ojrelid);
					var->varnullingrels =
						bms_add_members(var->varnullingrels,
										context->nullingrels);
					var->varnosyn = 0;
					var->varattnosyn = 0;
					return false;
				}
			}
			elog(ERROR, "column %d of relation %d not found in subquery",
				 var->varattno, var->varno);
		}
		return false;
	}
	if (IsA(node, Query))
	{
		bool		result;

		context->sublevels_up++;
		result = query_tree_walker((Query *) node, replace_vars_walker,
								   context, 0);
		context->sublevels_up--;
		return result;
	}
	return expression_tree_walker(node, replace_vars_walker, context);
}

/*
 * replace_moved_vars
 *		Replace references to the relations that were moved.
 *
 * "node" is the original query itself, or an expression that has been copied
 * from there to a level that is deeper by "depth".  The new Vars refer to
 * "newvarno" at the level of "node".  The columns of the input begin after
 * "attoffset" there.
 */
static void
replace_moved_vars(Node *node, MovedInput *input, int depth,
				   int newvarno, int attoffset, int ojrelid,
				   Relids nullingrels)
{
	replace_vars_context context;

	context.input = input;
	context.depth = depth;
	context.newvarno = newvarno;
	context.attoffset = attoffset;
	context.ojrelid = ojrelid;
	context.nullingrels = nullingrels;
	context.sublevels_up = 0;

	(void) query_or_expression_tree_walker(node, replace_vars_walker,
										   &context, 0);
}

/*
 * var_name
 *		Choose a name for the column of a subquery that stands for a Var.
 */
static char *
var_name(Query *query, Var *var)
{
	RangeTblEntry *rte = rt_fetch(var->varno, query->rtable);

	if (var->varattno > 0 && var->varattno <= list_length(rte->eref->colnames))
		return pstrdup(strVal(list_nth(rte->eref->colnames,
									   var->varattno - 1)));
	return pstrdup(rte->eref->aliasname);
}

/*
 * make_child_query
 *		Make an empty subquery of the given query.
 */
static Query *
make_child_query(Query *query)
{
	Query	   *result = makeNode(Query);

	result->commandType = CMD_SELECT;
	result->querySource = QSRC_ORIGINAL;
	result->canSetTag = true;
	result->hasRowSecurity = query->hasRowSecurity;
	result->jointree = makeFromExpr(NIL, NULL);

	return result;
}

/*
 * add_target
 *		Add an output column to a query, and return its number.
 */
static AttrNumber
add_target(Query *query, Expr *expr, char *name)
{
	AttrNumber	resno = list_length(query->targetList) + 1;

	query->targetList = lappend(query->targetList,
								makeTargetEntry(expr, resno, name, false));
	return resno;
}

/*
 * target_var
 *		Make a Var for an output column of a subquery.
 */
static Var *
target_var(Query *subquery, int varno, AttrNumber attno, Index levelsup)
{
	TargetEntry *tle = list_nth_node(TargetEntry, subquery->targetList,
									 attno - 1);

	Assert(tle->resno == attno);
	return makeVar(varno, attno,
				   exprType((Node *) tle->expr),
				   exprTypmod((Node *) tle->expr),
				   exprCollation((Node *) tle->expr),
				   levelsup);
}

/*
 * add_rte
 *		Add an RTE to a query, and return its index.
 */
static int
add_rte(Query *query, RangeTblEntry *rte)
{
	query->rtable = lappend(query->rtable, rte);
	return list_length(query->rtable);
}

/*
 * make_ref
 *		Make a jointree node for a relation.
 */
static Node *
make_ref(int rtindex)
{
	RangeTblRef *rtr = makeNode(RangeTblRef);

	rtr->rtindex = rtindex;
	return (Node *) rtr;
}

/*
 * make_subquery_rte
 *		Make an RTE for a subquery.
 */
static RangeTblEntry *
make_subquery_rte(Query *subquery, bool lateral)
{
	RangeTblEntry *rte = makeNode(RangeTblEntry);

	rte->rtekind = RTE_SUBQUERY;
	rte->subquery = subquery;
	rte->lateral = lateral;
	rte->inFromCl = true;
	rte->eref = makeAlias("unnamed_subquery", NIL);
	foreach_node(TargetEntry, tle, subquery->targetList)
		rte->eref->colnames = lappend(rte->eref->colnames,
									  makeString(pstrdup(tle->resname)));

	return rte;
}

/*
 * make_dummy_rte
 *		Make an RTE that takes the place of a relation that was moved.
 */
static RangeTblEntry *
make_dummy_rte(Alias *eref)
{
	RangeTblEntry *rte = makeNode(RangeTblEntry);

	rte->rtekind = RTE_RESULT;
	rte->eref = eref ? eref : makeAlias("*RESULT*", NIL);
	return rte;
}

/*
 * set_sublink_flag
 *		Set hasSubLinks of a new query.
 */
static void
set_sublink_flag(Query *query)
{
	query->hasSubLinks = checkExprHasSubLink((Node *) query);
}

/*
 * move_to_subquery
 *		Move parts of the query's FROM clause into a subquery.
 *
 * "jtnodes" are the parts.  The caller has removed them from the jointree
 * already.  "quals" becomes the WHERE clause of the subquery.  "exprs" are
 * expressions over the moved relations that will be output columns as well,
 * the last one of them being the period.  "others" is a tree that contains
 * other references to the moved relations, in addition to the query itself.
 *
 * The references aren't changed yet, that's up to replace_moved_vars().
 */
static MovedInput *
move_to_subquery(Query *query, List *jtnodes, Node *quals, List *exprs,
				 Node *others)
{
	MovedInput *result = palloc0_object(MovedInput);
	Query	   *subquery = make_child_query(query);
	collect_vars_context vcontext;
	renumber_context rcontext;
	int			rtindex;

	foreach_ptr(Node, jtnode, jtnodes)
		result->relids = bms_add_members(result->relids,
										 get_relids_in_jointree(jtnode, true, true));

	foreach_node(RowMarkClause, rc, query->rowMarks)
	{
		if (bms_is_member(rc->rti, result->relids))
			ereport(ERROR,
					(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
			/*------
			  translator: %s is a SQL row locking clause such as FOR UPDATE */
					 errmsg("%s cannot be applied to the nullable side of a temporal join",
							LCS_asString(rc->strength))));
	}

	/* Move the RTEs */
	rcontext.rtmap = palloc0_array(int, list_length(query->rtable) + 1);
	rcontext.sublevels_up = 0;

	rtindex = -1;
	while ((rtindex = bms_next_member(result->relids, rtindex)) >= 0)
	{
		ListCell   *lc = list_nth_cell(query->rtable, rtindex - 1);
		RangeTblEntry *rte = lfirst_node(RangeTblEntry, lc);

		if (rte->rtekind == RTE_CTE && rte->self_reference)
			ereport(ERROR,
					(errcode(ERRCODE_INVALID_RECURSION),
					 errmsg("recursive reference to query \"%s\" must not appear within a temporal outer join",
							rte->ctename)));

		if (rte->perminfoindex != 0)
		{
			RTEPermissionInfo *perminfo;

			perminfo = getRTEPermissionInfo(query->rteperminfos, rte);
			subquery->rteperminfos = lappend(subquery->rteperminfos, perminfo);
			lfirst(lc) = make_dummy_rte(rte->eref);
			rte->perminfoindex = list_length(subquery->rteperminfos);
		}
		else
			lfirst(lc) = make_dummy_rte(rte->eref);

		rcontext.rtmap[rtindex] = add_rte(subquery, rte);
	}

	/* Which columns are needed? */
	vcontext.relids = result->relids;
	vcontext.vars = NIL;
	vcontext.sublevels_up = 0;
	(void) query_tree_walker(query, collect_vars_walker, &vcontext, 0);
	(void) collect_vars_walker(others, &vcontext);
	result->vars = vcontext.vars;

	foreach_node(Var, var, result->vars)
		(void) add_target(subquery, (Expr *) var, var_name(query, var));
	foreach_ptr(Expr, expr, exprs)
		result->periodattno = add_target(subquery, expr, "key");
	llast_node(TargetEntry, subquery->targetList)->resname = "period";
	subquery->hasTargetSRFs =
		expression_returns_set((Node *) subquery->targetList);

	subquery->jointree = makeFromExpr(jtnodes, quals);
	set_sublink_flag(subquery);

	/* Now adjust all references, with a copy that doesn't share anything */
	subquery = copyObject(subquery);
	IncrementVarSublevelsUp((Node *) subquery, 1, 0);
	(void) query_tree_walker(subquery, renumber_walker, &rcontext, 0);

	result->query = subquery;
	return result;
}

/*
 * must_evaluate_once_walker
 *		Look for reasons not to duplicate a query.
 */
static bool
must_evaluate_once_walker(Node *node, int *nrtes)
{
	if (node == NULL)
		return false;
	if (IsA(node, RangeTblEntry))
	{
		/*
		 * TABLESAMPLE needn't be repeatable.  Volatile functions are checked
		 * by the caller.
		 */
		return ((RangeTblEntry *) node)->tablesample != NULL ||
			++(*nrtes) > MAX_DUPLICATED_RTES;
	}
	if (IsA(node, Query))
		return query_tree_walker((Query *) node, must_evaluate_once_walker,
								 nrtes, QTW_EXAMINE_RTES_BEFORE);
	return expression_tree_walker(node, must_evaluate_once_walker, nrtes);
}

/*
 * make_input_cte
 *		If the input can't be duplicated, make a CTE of it.
 *
 * "parent" is the query that will contain it, which is deeper by "depth" than
 * the query that the input was moved from.
 */
static void
make_input_cte(Query *parent, MovedInput *input, int depth)
{
	CommonTableExpr *cte;
	char	   *name = "overlapping";
	int			nrtes = 0;
	int			suffix = 0;
	bool		unique;

	if (!must_evaluate_once_walker((Node *) input->query, &nrtes) &&
		!contain_volatile_functions((Node *) input->query))
		return;

	do
	{
		unique = true;
		foreach_node(CommonTableExpr, other, parent->cteList)
		{
			if (strcmp(other->ctename, name) == 0)
			{
				unique = false;
				name = psprintf("overlapping_%d", ++suffix);
				break;
			}
		}
	} while (!unique);

	cte = makeNode(CommonTableExpr);
	cte->ctename = name;
	cte->ctematerialized = CTEMaterializeAlways;
	cte->ctequery = copyObject((Node *) input->query);
	IncrementVarSublevelsUp(cte->ctequery, depth, 1);
	cte->location = -1;
	cte->cterefcount = 2;
	foreach_node(TargetEntry, tle, input->query->targetList)
	{
		cte->ctecolnames = lappend(cte->ctecolnames,
								   makeString(pstrdup(tle->resname)));
		cte->ctecoltypes = lappend_oid(cte->ctecoltypes,
									   exprType((Node *) tle->expr));
		cte->ctecoltypmods = lappend_int(cte->ctecoltypmods,
										 exprTypmod((Node *) tle->expr));
		cte->ctecolcollations = lappend_oid(cte->ctecolcollations,
											exprCollation((Node *) tle->expr));
	}

	parent->cteList = lappend(parent->cteList, cte);
	input->cte = cte;
	input->ctedepth = depth;
}

/*
 * make_input_rte
 *		Make an RTE for the input.
 *
 * "depth" tells how much deeper the query with the RTE is than the query that
 * the input was moved from.
 */
static RangeTblEntry *
make_input_rte(MovedInput *input, int depth)
{
	Query	   *subquery;
	RangeTblEntry *rte;

	if (input->cte != NULL)
	{
		CommonTableExpr *cte = input->cte;

		rte = makeNode(RangeTblEntry);
		rte->rtekind = RTE_CTE;
		rte->ctename = pstrdup(cte->ctename);
		rte->ctelevelsup = depth - input->ctedepth;
		rte->coltypes = list_copy(cte->ctecoltypes);
		rte->coltypmods = list_copy(cte->ctecoltypmods);
		rte->colcollations = list_copy(cte->ctecolcollations);
		rte->inFromCl = true;
		rte->eref = makeAlias(cte->ctename, copyObject(cte->ctecolnames));
		return rte;
	}

	subquery = copyObject(input->query);
	if (depth > 0)
		IncrementVarSublevelsUp((Node *) subquery, depth, 1);
	return make_subquery_rte(subquery, false);
}

/*
 * copy_to_depth
 *		Copy an expression into a subquery that is deeper by "depth".
 */
static Node *
copy_to_depth(Node *node, int depth)
{
	node = copyObject(node);
	if (depth > 0)
		IncrementVarSublevelsUp(node, depth, 0);
	return node;
}

/*
 * make_func
 *		Make a function call that doesn't deal with collations.
 */
static Expr *
make_func(Oid funcid, Oid resulttype, List *args)
{
	return (Expr *) makeFuncExpr(funcid, resulttype, args,
								 InvalidOid, InvalidOid,
								 COERCE_EXPLICIT_CALL);
}

/*
 * add_matching_input
 *		Let a new query select the rows of the input that match.
 *
 * "period" is the period of the other side.  Returns a Var for the period of
 * the input.
 */
static Var *
add_matching_input(Query *query, MovedInput *input, Node *quals, Node *period,
				   int depth)
{
	Var		   *result;
	Expr	   *overlap;
	int			varno;

	varno = add_rte(query, make_input_rte(input, depth));
	result = target_var(input->query, varno, input->periodattno, 0);

	quals = copy_to_depth(quals, depth);
	replace_moved_vars(quals, input, depth, varno, 0, 0, NULL);
	overlap = make_opclause(OID_RANGE_OVERLAP_OP, BOOLOID, false,
							(Expr *) copy_to_depth(period, depth),
							(Expr *) copyObject(result),
							InvalidOid, InvalidOid);
	set_opfuncid((OpExpr *) overlap);

	query->jointree = makeFromExpr(list_make1(make_ref(varno)),
								   make_and_qual(quals, (Node *) overlap));

	return result;
}

/*
 * make_pieces_query
 *		Make a subquery that returns pieces of the period of the other side.
 *
 * If "covered" is true, those are the ones for which there is a matching row
 * in the input, else the ones for which there is none.  The last column is
 * the piece.  Before that, there is a null value for each Var of the input if
 * "extend" is true.
 */
static Query *
make_pieces_query(Query *query, MovedInput *input, Node *quals, Node *period,
				  int depth, bool covered, bool extend)
{
	Oid			rngtype = exprType(period);
	Oid			multitype = get_range_multirange(rngtype);
	Query	   *result = make_child_query(query);
	Query	   *aggquery = make_child_query(query);
	RangeTblEntry *rte;
	RangeTblFunction *rtfunc;
	Aggref	   *aggref;
	Var		   *var;
	Expr	   *pieces;
	int			aggvarno,
				funcvarno;

	if (!OidIsValid(multitype))
		elog(ERROR, "could not find multirange type for data type %s",
			 format_type_be(rngtype));

	/* The subquery with range_agg() */
	var = add_matching_input(aggquery, input, quals, period, depth + 1);

	aggref = makeNode(Aggref);
	aggref->aggfnoid = F_RANGE_AGG_ANYRANGE;
	aggref->aggtype = multitype;
	aggref->aggargtypes = list_make1_oid(rngtype);
	aggref->args = list_make1(makeTargetEntry((Expr *) var, 1, NULL, false));
	aggref->aggkind = AGGKIND_NORMAL;
	aggref->aggsplit = AGGSPLIT_SIMPLE;
	aggref->aggno = -1;
	aggref->aggtransno = -1;
	aggref->location = -1;
	(void) add_target(aggquery, (Expr *) aggref, "matched");
	aggquery->hasAggs = true;
	set_sublink_flag(aggquery);
	aggvarno = add_rte(result, make_subquery_rte(aggquery, false));

	/* The function call */
	var = target_var(aggquery, aggvarno, 1, 0);
	pieces = make_func(F_MULTIRANGE, multitype,
					   list_make1(copy_to_depth(period, depth)));
	if (covered)
		pieces = make_func(F_MULTIRANGE_INTERSECT, multitype,
						   list_make2(pieces, var));
	else
	{
		CoalesceExpr *coalesce = makeNode(CoalesceExpr);
		Oid			typinput,
					typioparam;

		getTypeInputInfo(multitype, &typinput, &typioparam);
		coalesce->coalescetype = multitype;
		coalesce->args = list_make2(var,
									makeConst(multitype, -1, InvalidOid, -1,
											  OidInputFunctionCall(typinput, "{}",
																   typioparam, -1),
											  false, false));
		coalesce->location = -1;
		pieces = make_func(F_MULTIRANGE_MINUS, multitype,
						   list_make2(pieces, coalesce));
	}
	pieces = make_func(F_UNNEST_ANYMULTIRANGE, rngtype, list_make1(pieces));
	((FuncExpr *) pieces)->funcretset = true;

	rtfunc = makeNode(RangeTblFunction);
	rtfunc->funcexpr = (Node *) pieces;
	rtfunc->funccolcount = 1;

	rte = makeNode(RangeTblEntry);
	rte->rtekind = RTE_FUNCTION;
	rte->functions = list_make1(rtfunc);
	rte->lateral = true;
	rte->inFromCl = true;
	rte->eref = makeAlias("unnest", list_make1(makeString("period")));
	funcvarno = add_rte(result, rte);

	result->jointree = makeFromExpr(list_make2(make_ref(aggvarno),
											   make_ref(funcvarno)),
									NULL);

	if (extend)
	{
		foreach_node(Var, v, input->vars)
			(void) add_target(result,
							  (Expr *) makeNullConst(v->vartype, v->vartypmod,
													 v->varcollid),
							  list_nth_node(TargetEntry, input->query->targetList,
											foreach_current_index(v))->resname);
	}
	(void) add_target(result,
					  (Expr *) makeVar(funcvarno, 1, rngtype, -1, InvalidOid, 0),
					  "period");

	return result;
}

/*
 * set_union_all
 *		Let a new query be the UNION ALL of two queries.
 */
static void
set_union_all(Query *query, Query *arm1, Query *arm2)
{
	SetOperationStmt *setop = makeNode(SetOperationStmt);

	setop->op = SETOP_UNION;
	setop->all = true;
	setop->larg = make_ref(add_rte(query, make_subquery_rte(arm1, false)));
	setop->rarg = make_ref(add_rte(query, make_subquery_rte(arm2, false)));

	foreach_node(TargetEntry, tle, arm1->targetList)
	{
		Oid			type = exprType((Node *) tle->expr);
		int32		typmod = exprTypmod((Node *) tle->expr);
		Oid			collation = exprCollation((Node *) tle->expr);

		setop->colTypes = lappend_oid(setop->colTypes, type);
		setop->colTypmods = lappend_int(setop->colTypmods, typmod);
		setop->colCollations = lappend_oid(setop->colCollations, collation);
		(void) add_target(query,
						  (Expr *) makeVar(1, tle->resno, type, typmod,
										   collation, 0),
						  tle->resname);
	}
	query->setOperations = (Node *) setop;
}

/*
 * get_period_result
 *		Get the target entry of the RTE for the result of OVERLAPPING PERIOD.
 *
 * Also mark the RTE as an ordinary subquery.
 */
static TargetEntry *
get_period_result(Query *query, int varno)
{
	RangeTblEntry *rte = rt_fetch(varno, query->rtable);

	Assert(rte->rtekind == RTE_SUBQUERY);
	rte->periodKind = RTE_PERIOD_NONE;

	return linitial_node(TargetEntry, rte->subquery->targetList);
}

/*
 * get_join_periods
 *		Get the periods of a temporal join, as expressions of the query.
 */
static TargetEntry *
get_join_periods(Query *query, JoinExpr *outer, Node **left, Node **right)
{
	TargetEntry *tle;
	List	   *args;

	tle = get_period_result(query, castNode(RangeTblRef, outer->rarg)->rtindex);
	args = copyObject(castNode(FuncExpr, tle->expr)->args);
	Assert(((FuncExpr *) tle->expr)->funcid == F_RANGE_INTERSECT);
	IncrementVarSublevelsUp((Node *) args, -1, 1);

	*left = linitial(args);
	*right = lsecond(args);
	return tle;
}

/*
 * rewrite_temporal_join
 *		Expand one temporal join.
 *
 * "outer" is the join of the actual one with the RTE for the common period.
 */
static void
rewrite_temporal_join(Query *query, JoinExpr *outer)
{
	JoinExpr   *j = castNode(JoinExpr, outer->larg);

	switch (j->jointype)
	{
		case JOIN_INNER:
			{
				Node	   *left,
						   *right;
				Expr	   *overlap;

				(void) get_join_periods(query, outer, &left, &right);
				overlap = make_opclause(OID_RANGE_OVERLAP_OP, BOOLOID, false,
										(Expr *) left, (Expr *) right,
										InvalidOid, InvalidOid);
				set_opfuncid((OpExpr *) overlap);
				j->quals = make_and_qual(j->quals, (Node *) overlap);
			}
			break;
		case JOIN_LEFT:
		case JOIN_RIGHT:
		case JOIN_SEMI:
		case JOIN_ANTI:
			rewrite_one_sided_join(query, outer);
			break;
		case JOIN_FULL:
			rewrite_full_join(query, outer);
			break;
		default:
			elog(ERROR, "unrecognized join type: %d", (int) j->jointype);
	}
}

/*
 * rewrite_one_sided_join
 *		Expand a temporal left, right, semi, or anti join.
 */
static void
rewrite_one_sided_join(Query *query, JoinExpr *outer)
{
	JoinExpr   *j = castNode(JoinExpr, outer->larg);
	JoinType	jointype = j->jointype;
	Node	   *quals = j->quals;
	Node	   *left,
			   *right;
	Node	   *kept,
			   *moved;
	Node	   *period;			/* of the side that is kept */
	TargetEntry *result;
	MovedInput *input;
	Query	   *subquery;
	RangeTblEntry *rte;
	int			varno;

	result = get_join_periods(query, outer, &left, &right);
	if (jointype == JOIN_RIGHT)
	{
		kept = j->rarg;
		moved = j->larg;
		period = right;
		right = left;
	}
	else
	{
		kept = j->larg;
		moved = j->rarg;
		period = left;
	}

	/* Take out what we want to move, and all that refers to it */
	j->rarg = NULL;
	j->larg = kept;
	j->quals = NULL;
	result->expr = NULL;

	input = move_to_subquery(query, list_make1(moved), NULL,
							 list_make1(right), quals);

	/* Make the new right side */
	subquery = make_child_query(query);
	if (jointype == JOIN_LEFT || jointype == JOIN_RIGHT)
	{
		Query	   *matches = make_child_query(query);
		Var		   *var;

		make_input_cte(subquery, input, 1);

		var = add_matching_input(matches, input, quals, period, 2);
		for (AttrNumber attno = 1; attno <= list_length(input->vars); attno++)
		{
			(void) add_target(matches,
							  (Expr *) target_var(input->query, var->varno,
												  attno, 0),
							  list_nth_node(TargetEntry, input->query->targetList,
											attno - 1)->resname);
		}
		(void) add_target(matches,
						  make_func(F_RANGE_INTERSECT, var->vartype,
									list_make2(copy_to_depth(period, 2), var)),
						  "period");
		set_sublink_flag(matches);

		set_union_all(subquery, matches,
					  make_pieces_query(query, input, quals, period, 2,
										false, true));
	}
	else
	{
		List	   *ctes;

		make_input_cte(subquery, input, 1);
		ctes = subquery->cteList;
		subquery = make_pieces_query(query, input, quals, period, 1,
									 jointype == JOIN_SEMI, false);
		subquery->cteList = ctes;
	}

	rte = make_subquery_rte(subquery, true);
	varno = add_rte(query, rte);

	/* What's left is an inner join */
	j->jointype = JOIN_INNER;
	j->rarg = make_ref(varno);
	rt_fetch(j->rtindex, query->rtable)->jointype = JOIN_INNER;

	result->expr = (Expr *) target_var(subquery, varno,
									   list_length(subquery->targetList), 1);
	replace_moved_vars((Node *) query, input, 0, varno, 0, j->rtindex, NULL);
}

/*
 * make_full_join_arm
 *		Make one part of the UNION ALL for a temporal full join.
 *
 * It contains a temporal join again, with inputs[0] as the left side.
 */
static Query *
make_full_join_arm(Query *query, MovedInput *inputs[2], Node *quals,
				   JoinType jointype)
{
	Query	   *result = make_child_query(query);
	Query	   *periodquery = make_child_query(query);
	JoinExpr   *j = makeNode(JoinExpr);
	JoinExpr   *outer = makeNode(JoinExpr);
	RangeTblEntry *rte;
	List	   *periods = NIL;
	int			periodvarno;

	quals = copy_to_depth(quals, 2);
	for (int i = 0; i < 2; i++)
	{
		int			varno = add_rte(result, make_input_rte(inputs[i], 2));

		Assert(varno == i + 1);
		replace_moved_vars(quals, inputs[i], 2, varno, 0, 0, NULL);
		periods = lappend(periods,
						  target_var(inputs[i]->query, varno,
									 inputs[i]->periodattno, 1));
	}

	/* The join itself */
	rte = makeNode(RangeTblEntry);
	rte->rtekind = RTE_JOIN;
	rte->jointype = jointype;
	rte->eref = makeAlias("unnamed_join", NIL);
	j->jointype = jointype;
	j->larg = make_ref(1);
	j->rarg = make_ref(2);
	j->quals = quals;
	j->rtindex = add_rte(result, rte);

	/* Add the common period, just like parse analysis */
	(void) add_target(periodquery,
					  make_func(F_RANGE_INTERSECT, exprType(linitial(periods)),
								periods),
					  "period");
	rte = make_subquery_rte(periodquery, true);
	rte->periodKind = RTE_PERIOD_JOIN;
	periodvarno = add_rte(result, rte);

	rte = makeNode(RangeTblEntry);
	rte->rtekind = RTE_JOIN;
	rte->jointype = JOIN_INNER;
	rte->eref = makeAlias("unnamed_join", NIL);
	outer->jointype = JOIN_INNER;
	outer->larg = (Node *) j;
	outer->rarg = make_ref(periodvarno);
	outer->rtindex = add_rte(result, rte);

	result->jointree = makeFromExpr(list_make1(outer), NULL);

	/*
	 * The output has the columns of the left side of the full join first.  In
	 * an anti join, that's our right side, which isn't available.
	 */
	for (int i = 0; i < 2; i++)
	{
		int			side = (jointype == JOIN_ANTI) ? 1 - i : i;

		foreach_node(Var, v, inputs[side]->vars)
		{
			AttrNumber	attno = foreach_current_index(v) + 1;
			Expr	   *expr;

			if (jointype == JOIN_ANTI && side == 1)
				expr = (Expr *) makeNullConst(v->vartype, v->vartypmod,
											  v->varcollid);
			else
			{
				Var		   *var = target_var(inputs[side]->query, side + 1,
											 attno, 0);

				if (side == 1)
					var->varnullingrels = bms_make_singleton(j->rtindex);
				expr = (Expr *) var;
			}
			(void) add_target(result, expr,
							  list_nth_node(TargetEntry,
											inputs[side]->query->targetList,
											attno - 1)->resname);
		}
	}
	(void) add_target(result,
					  (Expr *) target_var(periodquery, periodvarno, 1, 0),
					  "period");
	set_sublink_flag(result);

	/* That's it, now expand it */
	RewriteOverlapping(result);

	return result;
}

/*
 * rewrite_full_join
 *		Expand a temporal full join.
 */
static void
rewrite_full_join(Query *query, JoinExpr *outer)
{
	JoinExpr   *j = castNode(JoinExpr, outer->larg);
	Node	   *quals = j->quals;
	Node	   *left,
			   *right,
			   *larg = j->larg,
			   *rarg = j->rarg;
	TargetEntry *result;
	MovedInput *inputs[2];
	MovedInput *swapped[2];
	Query	   *subquery;
	Query	   *arm1,
			   *arm2;
	int			varno;

	result = get_join_periods(query, outer, &left, &right);

	j->larg = j->rarg = NULL;
	j->quals = NULL;
	result->expr = NULL;

	inputs[0] = move_to_subquery(query, list_make1(larg), NULL,
								 list_make1(left), quals);
	inputs[1] = move_to_subquery(query, list_make1(rarg), NULL,
								 list_make1(right), quals);
	swapped[0] = inputs[1];
	swapped[1] = inputs[0];

	subquery = make_child_query(query);
	make_input_cte(subquery, inputs[0], 1);
	make_input_cte(subquery, inputs[1], 1);

	arm1 = make_full_join_arm(query, inputs, quals, JOIN_LEFT);
	arm2 = make_full_join_arm(query, swapped, quals, JOIN_ANTI);
	set_union_all(subquery, arm1, arm2);

	varno = add_rte(query, make_subquery_rte(subquery, false));

	/*
	 * Keep the JoinExpr, since there can be Vars that refer to columns merged
	 * by it.  The subquery takes the place of the left side, and we need
	 * something for the right side.
	 */
	j->jointype = JOIN_INNER;
	j->larg = make_ref(varno);
	j->rarg = make_ref(add_rte(query, make_dummy_rte(NULL)));
	rt_fetch(j->rtindex, query->rtable)->jointype = JOIN_INNER;

	result->expr = (Expr *) target_var(subquery, varno,
									   list_length(subquery->targetList), 1);
	replace_moved_vars((Node *) query, inputs[0], 0, varno, 0, j->rtindex, NULL);
	replace_moved_vars((Node *) query, inputs[1], 0, varno,
					   list_length(inputs[0]->vars), j->rtindex, NULL);
}
