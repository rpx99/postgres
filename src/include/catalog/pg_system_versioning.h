/*-------------------------------------------------------------------------
 *
 * pg_system_versioning.h
 *	  definition of the "system versioning" system catalog
 *	  (pg_system_versioning)
 *
 *
 * Portions Copyright (c) 1996-2026, PostgreSQL Global Development Group
 * Portions Copyright (c) 1994, Regents of the University of California
 *
 * src/include/catalog/pg_system_versioning.h
 *
 * NOTES
 *	  The Catalog.pm module reads this file and derives schema
 *	  information.
 *
 *-------------------------------------------------------------------------
 */
#ifndef PG_SYSTEM_VERSIONING_H
#define PG_SYSTEM_VERSIONING_H

#include "catalog/genbki.h"
#include "catalog/pg_system_versioning_d.h" /* IWYU pragma: export */
#include "datatype/timestamp.h"

/* ----------------
 *		pg_system_versioning definition.  cpp turns this into
 *		typedef struct FormData_pg_system_versioning
 * ----------------
 */
BEGIN_CATALOG_STRUCT

CATALOG(pg_system_versioning,8435,SystemVersioningRelationId)
{
	/* table with system versioning */
	Oid			svrelid BKI_LOOKUP(pg_class);

	/* its history table */
	Oid			svhistrelid BKI_LOOKUP(pg_class);

	/* what to do about time conflicts, see TIME_CONFLICT_xxx below */
	char		svconflict;

	/* is it suspended at the moment? */
	bool		svsuspended;

	/* system time from which on the history is complete */
	TimestampTz svsince BKI_FORCE_NOT_NULL;
} FormData_pg_system_versioning;

END_CATALOG_STRUCT

/* ----------------
 *		Form_pg_system_versioning corresponds to a pointer to a tuple with
 *		the format of pg_system_versioning relation.
 * ----------------
 */
typedef FormData_pg_system_versioning *Form_pg_system_versioning;

DECLARE_UNIQUE_INDEX_PKEY(pg_system_versioning_svrelid_index, 8436, SystemVersioningRelidIndexId, pg_system_versioning, btree(svrelid oid_ops));
DECLARE_UNIQUE_INDEX(pg_system_versioning_svhistrelid_index, 8437, SystemVersioningHistrelidIndexId, pg_system_versioning, btree(svhistrelid oid_ops));

MAKE_SYSCACHE(SYSVERRELID, pg_system_versioning_svrelid_index, 8);
MAKE_SYSCACHE(SYSVERHISTRELID, pg_system_versioning_svhistrelid_index, 8);

#ifdef EXPOSE_TO_CLIENT_CODE

#define		  TIME_CONFLICT_ERROR	'e' /* raise a serialization failure */
#define		  TIME_CONFLICT_ADJUST	'a' /* move the system time forward */

#endif							/* EXPOSE_TO_CLIENT_CODE */


extern void SetRelationVersioning(Oid relid, char versioning);
extern void StoreSystemVersioning(Oid relid, Oid histrelid, char conflict,
								  TimestampTz since);
extern void UpdateSystemVersioningConflict(Oid relid, char conflict);
extern void UpdateSystemVersioningSince(Oid relid, TimestampTz since);
extern void TransferVersioningGaps(Oid fromrelid, Oid torelid, bool copy);
extern void SetSystemVersioningSuspended(Oid relid, bool suspended);
extern void SuspendSystemVersioning(Oid relid, TimestampTz start);
extern void ResumeSystemVersioning(Oid relid, TimestampTz end);
extern void RemoveSystemVersioning(Oid relid);
extern bool GetSystemVersioning(Oid relid,
								FormData_pg_system_versioning *versioning);
extern Oid	GetHistoryTable(Oid relid);
extern bool HistoryHasGapAfter(Oid relid, TimestampTz t);
extern void InvalidateHistoryRelcache(Oid relid);
extern Oid	GetSystemVersionedTable(Oid histrelid);

#endif							/* PG_SYSTEM_VERSIONING_H */
