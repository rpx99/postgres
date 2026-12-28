/*-------------------------------------------------------------------------
 *
 * pg_period.h
 *	  definition of the "period" system catalog (pg_period)
 *
 *
 * Portions Copyright (c) 1996-2026, PostgreSQL Global Development Group
 * Portions Copyright (c) 1994, Regents of the University of California
 *
 * src/include/catalog/pg_period.h
 *
 * NOTES
 *	  The Catalog.pm module reads this file and derives schema
 *	  information.
 *
 *-------------------------------------------------------------------------
 */
#ifndef PG_PERIOD_H
#define PG_PERIOD_H

#include "catalog/genbki.h"
#include "catalog/objectaddress.h"
#include "catalog/pg_period_d.h"	/* IWYU pragma: export */
#include "utils/relcache.h"

/* ----------------
 *		pg_period definition.  cpp turns this into
 *		typedef struct FormData_pg_period
 * ----------------
 */
BEGIN_CATALOG_STRUCT

CATALOG(pg_period,8431,PeriodRelationId)
{
	Oid			oid;			/* oid */

	/* table containing the period */
	Oid			perrelid BKI_LOOKUP(pg_class);

	/* name of the period, also the name of its hidden range column, if any */
	NameData	pername;

	/* kind of period, see PERIOD_xxx constants below */
	char		pertype;

	int16		perstart;		/* attnum of the start column */
	int16		perend;			/* attnum of the end column */
	int16		perrange;		/* attnum of the hidden range column, or 0 for
								 * system time */

	/* range type that corresponds to the period */
	Oid			perrngtype BKI_LOOKUP(pg_type);

	/*
	 * CHECK constraint that keeps the start before the end, or 0 for system
	 * time
	 */
	Oid			percheck BKI_LOOKUP_OPT(pg_constraint);
} FormData_pg_period;

END_CATALOG_STRUCT

/* ----------------
 *		Form_pg_period corresponds to a pointer to a tuple with
 *		the format of pg_period relation.
 * ----------------
 */
typedef FormData_pg_period *Form_pg_period;

DECLARE_UNIQUE_INDEX_PKEY(pg_period_oid_index, 8432, PeriodObjectIndexId, pg_period, btree(oid oid_ops));
DECLARE_UNIQUE_INDEX(pg_period_perrelid_pername_index, 8433, PeriodRelidNameIndexId, pg_period, btree(perrelid oid_ops, pername name_ops));

MAKE_SYSCACHE(PERIODOID, pg_period_oid_index, 8);
MAKE_SYSCACHE(PERIODRELNAME, pg_period_perrelid_pername_index, 8);

DECLARE_FOREIGN_KEY((perrelid, perstart), pg_attribute, (attrelid, attnum));
DECLARE_FOREIGN_KEY((perrelid, perend), pg_attribute, (attrelid, attnum));
DECLARE_FOREIGN_KEY_OPT((perrelid, perrange), pg_attribute, (attrelid, attnum));

#ifdef EXPOSE_TO_CLIENT_CODE

#define		  PERIOD_APPLICATION	'a' /* application time (valid time) */
#define		  PERIOD_SYSTEM			's' /* system time */

#endif							/* EXPOSE_TO_CLIENT_CODE */


/* the name of the system-time period of every table that has one */
#define SYSTEM_PERIOD_NAME	"system_time"

extern Oid	StorePeriod(Relation rel, const char *pername, char pertype,
						AttrNumber startattnum, AttrNumber endattnum,
						AttrNumber rangeattnum, Oid rngtypid, Oid checkoid);
extern void RemovePeriodById(Oid periodId);
extern void RenamePeriod(Oid relid, const char *oldname, const char *newname);

extern bool GetApplicationPeriod(Oid relid, FormData_pg_period *period);
extern bool GetSystemPeriod(Oid relid, FormData_pg_period *period);
extern bool GetPeriodUsingColumn(Oid relid, AttrNumber attnum,
								 FormData_pg_period *period);
extern bool IsSystemTimeColumn(Relation rel, AttrNumber attnum);
extern bool IsSystemTimeOrRecordedColumn(Relation rel, AttrNumber attnum);
extern bool IsPeriodColumn(Relation rel, AttrNumber attnum);
extern Oid	GetPeriodRangeType(Oid boundtype);
extern char *MakePeriodCheckName(const char *pername);
extern Oid	GetPeriodRelation(Oid periodId);

#endif							/* PG_PERIOD_H */
