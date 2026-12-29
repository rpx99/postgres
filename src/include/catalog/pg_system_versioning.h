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

	/*
	 * Do the old versions satisfy the unique constraints of the table?  They
	 * need not if a constraint was added later on.
	 */
	bool		svvalid;

	/* system time from which on the history is complete */
	TimestampTz svsince BKI_FORCE_NOT_NULL;

	/* do the limits below count from the end of the year? */
	bool		svminalign;
	bool		svmaxalign;

	/* does a deletion add a row to the history that tells who did it? */
	bool		svextrarow;

	/* time zone for these limits and for the bounds of partitions */
	NameData	svtimezone;

	/* The rest can be null.  See HistoryOptions for a convenient form. */
#ifdef CATALOG_VARLEN
	/* span of system time in a partition of the history */
	interval	svpartition BKI_FORCE_NULL;

	/* how long old versions are kept: at least that long, at most that long */
	interval	svminimum BKI_FORCE_NULL;
	interval	svmaximum BKI_FORCE_NULL;
#endif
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

/*
 * How the history is stored, and for how long
 */
typedef struct HistoryOptions
{
	bool		has_partition;	/* create partitions? */
	Interval	partition;		/* for that much system time each */
	bool		has_minimum;	/* a minimum retention period? */
	Interval	minimum;
	bool		minalign;		/* counted from the end of the year? */
	bool		has_maximum;	/* likewise for the maximum */
	Interval	maximum;
	bool		maxalign;
	char		timezone[NAMEDATALEN];
	bool		extrarow;		/* add a row for a deletion? */
} HistoryOptions;

extern void SetRelationVersioning(Oid relid, char versioning);
extern void SetHistoryReplicaIdentityFull(Oid histrelid);
extern void StoreSystemVersioning(Oid relid, Oid histrelid, char conflict,
								  bool valid, TimestampTz since,
								  const HistoryOptions *options);
extern void UpdateHistoryOptions(Oid relid, const HistoryOptions *options);
extern bool GetHistoryOptions(Oid relid, HistoryOptions *options);
extern void UpdateSystemVersioningConflict(Oid relid, char conflict);
extern void UpdateSystemVersioningSince(Oid relid, TimestampTz since);
extern void SetSystemVersioningNotValid(Oid relid);
extern void TransferVersioningGaps(Oid fromrelid, Oid torelid, bool copy);
extern void SetSystemVersioningSuspended(Oid relid, bool suspended);
extern bool HasOpenVersioningGap(Oid relid);
extern void SuspendSystemVersioning(Oid relid, TimestampTz start);
extern void StoreVersioningGap(Oid relid, const char *rolename,
							   TimestampTz start, TimestampTz end,
							   const char *restoredby);
extern void RemoveVersioningGaps(Oid relid);
extern void ResumeSystemVersioning(Oid relid, TimestampTz end);
extern void RemoveSystemVersioning(Oid relid);
extern bool GetSystemVersioning(Oid relid,
								FormData_pg_system_versioning *versioning);
extern Oid	GetHistoryTable(Oid relid);
extern bool HistoryHasGapAfter(Oid relid, TimestampTz t);
extern void InvalidateHistoryRelcache(Oid relid);
extern void LockTableOfHistory(Oid histrelid);
extern Oid	GetSystemVersionedTable(Oid histrelid);

#endif							/* PG_SYSTEM_VERSIONING_H */
