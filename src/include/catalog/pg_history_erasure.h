/*-------------------------------------------------------------------------
 *
 * pg_history_erasure.h
 *	  definition of the "history erasure" system catalog
 *	  (pg_history_erasure)
 *
 *
 * Portions Copyright (c) 1996-2026, PostgreSQL Global Development Group
 * Portions Copyright (c) 1994, Regents of the University of California
 *
 * src/include/catalog/pg_history_erasure.h
 *
 * NOTES
 *	  The Catalog.pm module reads this file and derives schema
 *	  information.
 *
 *-------------------------------------------------------------------------
 */
#ifndef PG_HISTORY_ERASURE_H
#define PG_HISTORY_ERASURE_H

#include "catalog/genbki.h"
#include "catalog/pg_history_erasure_d.h"	/* IWYU pragma: export */
#include "datatype/timestamp.h"

/* ----------------
 *		pg_history_erasure definition.  cpp turns this into
 *		typedef struct FormData_pg_history_erasure
 *
 *		This is the evidence of what DELETE HISTORY, REDACT HISTORY and ERASE
 *		have done, and it outlives the table.  So there are names besides the
 *		OID of the table and instead of the OID of the role, and there are no
 *		dependencies.
 * ----------------
 */
BEGIN_CATALOG_STRUCT

CATALOG(pg_history_erasure,8447,HistoryErasureRelationId)
{
	Oid			oid;

	/* OID and name of the table; it may not exist anymore */
	Oid			herelid;
	NameData	heschema;
	NameData	hetable;

	/* what was done; see HISTORY_ERASURE_xxx constants below */
	char		hekind;

	/* name of the role that did it, and when */
	NameData	herole;
	TimestampTz hetime BKI_FORCE_NOT_NULL;

	/* number of current rows and of old versions */
	int64		hecurrent BKI_FORCE_NOT_NULL;
	int64		hehistory BKI_FORCE_NOT_NULL;

#ifdef CATALOG_VARLEN			/* variable-length fields start here */
	/* system time that is covered by them; NULL if there weren't any */
	TimestampTz hestart BKI_FORCE_NULL;
	TimestampTz heend BKI_FORCE_NULL;

	/* what the user gave as reason */
	text		hereason BKI_FORCE_NULL;

	/*
	 * Name of the role that has restored the entry from a dump, if it wasn't
	 * a superuser; then the rest of the entry is only what that role says
	 */
	NameData	herestored BKI_FORCE_NULL;
#endif
} FormData_pg_history_erasure;

END_CATALOG_STRUCT

/* ----------------
 *		Form_pg_history_erasure corresponds to a pointer to a tuple with
 *		the format of pg_history_erasure relation.
 * ----------------
 */
typedef FormData_pg_history_erasure *Form_pg_history_erasure;

DECLARE_TOAST(pg_history_erasure, 8448, 8449);

DECLARE_UNIQUE_INDEX_PKEY(pg_history_erasure_oid_index, 8450, HistoryErasureOidIndexId, pg_history_erasure, btree(oid oid_ops));
DECLARE_INDEX(pg_history_erasure_herelid_index, 8451, HistoryErasureRelidIndexId, pg_history_erasure, btree(herelid oid_ops));

#ifdef EXPOSE_TO_CLIENT_CODE

#define HISTORY_ERASURE_DELETE		'd' /* DELETE HISTORY */
#define HISTORY_ERASURE_REDACT		'r' /* REDACT HISTORY */
#define HISTORY_ERASURE_ERASE		'e' /* ERASE */
#define HISTORY_ERASURE_MAXIMUM		'm' /* HISTORY RETENTION MAXIMUM */

#endif							/* EXPOSE_TO_CLIENT_CODE */

#endif							/* PG_HISTORY_ERASURE_H */
