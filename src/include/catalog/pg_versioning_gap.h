/*-------------------------------------------------------------------------
 *
 * pg_versioning_gap.h
 *	  definition of the "versioning gap" system catalog
 *	  (pg_versioning_gap)
 *
 *
 * Portions Copyright (c) 1996-2026, PostgreSQL Global Development Group
 * Portions Copyright (c) 1994, Regents of the University of California
 *
 * src/include/catalog/pg_versioning_gap.h
 *
 * NOTES
 *	  The Catalog.pm module reads this file and derives schema
 *	  information.
 *
 *-------------------------------------------------------------------------
 */
#ifndef PG_VERSIONING_GAP_H
#define PG_VERSIONING_GAP_H

#include "catalog/genbki.h"
#include "catalog/pg_versioning_gap_d.h"	/* IWYU pragma: export */
#include "datatype/timestamp.h"

/* ----------------
 *		pg_versioning_gap definition.  cpp turns this into
 *		typedef struct FormData_pg_versioning_gap
 * ----------------
 */
BEGIN_CATALOG_STRUCT

CATALOG(pg_versioning_gap,8440,VersioningGapRelationId)
{
	Oid			oid;

	/* table with system versioning */
	Oid			vgrelid BKI_LOOKUP(pg_class);

	/*
	 * Name of the role that has suspended system versioning.  It's not an OID
	 * because the role can be dropped later, and this is about the past.
	 */
	NameData	vgrole;

	/* start of the gap, and its end, which is infinity while it lasts */
	TimestampTz vgstart BKI_FORCE_NOT_NULL;
	TimestampTz vgend BKI_FORCE_NOT_NULL;

#ifdef CATALOG_VARLEN			/* nullable fields start here */

	/*
	 * Name of the role that has restored the entry from a dump, if it wasn't
	 * a superuser; then the rest of the entry is only what that role says
	 */
	NameData	vgrestored BKI_FORCE_NULL;
#endif
} FormData_pg_versioning_gap;

END_CATALOG_STRUCT

/* ----------------
 *		Form_pg_versioning_gap corresponds to a pointer to a tuple with
 *		the format of pg_versioning_gap relation.
 * ----------------
 */
typedef FormData_pg_versioning_gap *Form_pg_versioning_gap;

DECLARE_UNIQUE_INDEX_PKEY(pg_versioning_gap_oid_index, 8441, VersioningGapOidIndexId, pg_versioning_gap, btree(oid oid_ops));
DECLARE_INDEX(pg_versioning_gap_vgrelid_vgend_index, 8442, VersioningGapRelidEndIndexId, pg_versioning_gap, btree(vgrelid oid_ops, vgend timestamptz_ops));

#endif							/* PG_VERSIONING_GAP_H */
