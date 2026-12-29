/*-------------------------------------------------------------------------
 *
 * systime.h
 *	  System time of transactions that change system-versioned tables
 *
 * Portions Copyright (c) 1996-2026, PostgreSQL Global Development Group
 * Portions Copyright (c) 1994, Regents of the University of California
 *
 * src/include/access/systime.h
 *
 *-------------------------------------------------------------------------
 */
#ifndef SYSTIME_H
#define SYSTIME_H

#include "access/transam.h"
#include "datatype/timestamp.h"

extern TimestampTz GetSystemTime(void);
extern TimestampTz PeekSystemTime(void);
extern bool RenewSystemTime(TimestampTz last);
extern bool SystemTimeIsStale(void);
extern uint64 GetSystemTimeUses(void);
extern void ReleaseSystemTimeUse(uint64 use);
extern void ResetSystemTimeUses(uint64 uses);
extern TimestampTz GetSystemTimeIfAssigned(void);
extern void RestoreSystemTime(TimestampTz t);
extern void RefreshSystemTime(void);
extern TimestampTz GetInitialSystemTime(void);
extern void AdvanceSystemTime(TimestampTz t);
extern bool SystemTimeHasAdvanced(void);

extern void AtEOXact_SystemTime(void);
extern void AtPrepare_SystemTime(void);
extern void systime_twophase_recover(FullTransactionId fxid, uint16 info,
									 void *recdata, uint32 len);

#endif							/* SYSTIME_H */
