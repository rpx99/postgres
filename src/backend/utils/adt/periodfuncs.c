/*-------------------------------------------------------------------------
 *
 * periodfuncs.c
 *	  Functions that check the times in period clauses of a FROM item.
 *
 * The rewriter puts calls of these functions into queries, see
 * rewritePeriod.c.  They run when the query is executed because the times can
 * be parameters.
 *
 * Portions Copyright (c) 1996-2026, PostgreSQL Global Development Group
 * Portions Copyright (c) 1994, Regents of the University of California
 *
 *
 * IDENTIFICATION
 *	  src/backend/utils/adt/periodfuncs.c
 *
 *-------------------------------------------------------------------------
 */
#include "postgres.h"

#include "catalog/pg_period.h"
#include "catalog/pg_system_versioning.h"
#include "nodes/parsenodes.h"
#include "utils/builtins.h"
#include "utils/fmgrprotos.h"
#include "utils/lsyscache.h"
#include "utils/rangetypes.h"
#include "utils/timestamp.h"
#include "utils/typcache.h"


/*
 * Report a null value in a period clause.
 */
static void
null_period_bound(const char *pername)
{
	ereport(ERROR,
			(errcode(ERRCODE_NULL_VALUE_NOT_ALLOWED),
			 errmsg("time for period \"%s\" must not be null", pername)));
}

/*
 * pg_system_time_bound(time, table, as_of)
 *		Check a system time and return it.
 */
Datum
pg_system_time_bound(PG_FUNCTION_ARGS)
{
	TimestampTz t;
	Oid			relid;

	if (PG_ARGISNULL(0))
		null_period_bound(SYSTEM_PERIOD_NAME);
	if (PG_ARGISNULL(1) || PG_ARGISNULL(2))
		PG_RETURN_NULL();

	t = PG_GETARG_TIMESTAMPTZ(0);
	relid = PG_GETARG_OID(1);

	/* Nobody knows yet what will be known in the future */
	if (PG_GETARG_BOOL(2) && t > GetCurrentTimestamp())
		ereport(ERROR,
				(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
				 errmsg("system time must not be in the future"),
				 errdetail("The time is %s.", timestamptz_to_str(t))));

	/*
	 * While system versioning was suspended, changes didn't leave any trace.
	 * That affects all times before the end of that gap, not only the ones in
	 * it, because the old version that such a change replaced could have been
	 * there for a long time.
	 */
	if (HistoryHasGapAfter(relid, t))
	{
		char	   *relname = get_rel_name(relid);

		ereport(WARNING,
				(errcode(ERRCODE_WARNING),
				 errmsg("history of table \"%s\" is incomplete",
						relname ? relname : "???"),
				 errdetail("System versioning was suspended after %s.",
						   timestamptz_to_str(t))));
	}

	PG_RETURN_TIMESTAMPTZ(t);
}

/*
 * pg_period_bound(time, name)
 *		Check a time for a period or range column and return it.
 */
Datum
pg_period_bound(PG_FUNCTION_ARGS)
{
	if (PG_ARGISNULL(0))
		null_period_bound(PG_ARGISNULL(1) ? "" :
						  text_to_cstring(PG_GETARG_TEXT_PP(1)));

	PG_RETURN_DATUM(PG_GETARG_DATUM(0));
}

/*
 * pg_period_range(dummy, start, end, kind, name)
 *		Make the range that a period clause compares the period with.
 *
 * "dummy" is only there to give us the type.  "kind" is a PeriodSelectKind.
 */
Datum
pg_period_range(PG_FUNCTION_ARGS)
{
	Oid			rngtypid = get_fn_expr_rettype(fcinfo->flinfo);
	TypeCacheEntry *typcache;
	PeriodSelectKind kind;
	RangeBound	lower,
				upper;
	int			cmp;

	typcache = range_get_typcache(fcinfo, rngtypid);

	kind = PG_ARGISNULL(3) ? PERIOD_SELECT_FROM_TO :
		(PeriodSelectKind) PG_GETARG_INT32(3);

	/* A null value is an open end in FOR PORTION OF, as in UPDATE */
	if ((PG_ARGISNULL(1) || PG_ARGISNULL(2)) && kind != PERIOD_SELECT_PORTION)
		null_period_bound(PG_ARGISNULL(4) ? "" :
						  text_to_cstring(PG_GETARG_TEXT_PP(4)));

	lower.val = PG_ARGISNULL(1) ? (Datum) 0 : PG_GETARG_DATUM(1);
	lower.infinite = PG_ARGISNULL(1);
	lower.inclusive = true;
	lower.lower = true;

	upper.val = PG_ARGISNULL(2) ? (Datum) 0 : PG_GETARG_DATUM(2);
	upper.infinite = PG_ARGISNULL(2);
	upper.inclusive = (kind == PERIOD_SELECT_BETWEEN ||
					   kind == PERIOD_SELECT_BETWEEN_SYMMETRIC);
	upper.lower = false;

	cmp = range_cmp_bound_values(typcache, &lower, &upper);
	if (cmp > 0 && kind == PERIOD_SELECT_BETWEEN_SYMMETRIC)
	{
		Datum		tmp = lower.val;

		lower.val = upper.val;
		upper.val = tmp;
		cmp = -1;
	}

	/* Nothing is between two times in the wrong order */
	if (cmp > 0)
		PG_RETURN_RANGE_P(make_empty_range(typcache));

	PG_RETURN_RANGE_P(make_range(typcache, &lower, &upper, false,
								 fcinfo->context));
}
