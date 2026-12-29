/*-------------------------------------------------------------------------
 *
 * systime.c
 *	  System time of transactions that change system-versioned tables
 *
 * All rows that a transaction writes into system-versioned tables carry the
 * same system time, so that no past state can show half of a transaction.
 * The system time is taken when the transaction first writes into such a
 * table.  Taking it any earlier would make it more likely that a row already
 * has a later system time (see "time conflicts" in execVersioning.c); the
 * time of commit isn't known when the rows are written.
 *
 * It follows that transactions don't commit in the order of their system
 * times.  A query for the state as of some time t gives a repeatable answer
 * only after all transactions with a system time up to t are finished.
 * pg_system_time_horizon() returns the latest time for which that is known to
 * be the case.  To make this possible, each transaction advertises its system
 * time in its PGPROC entry until it ends; a prepared transaction does so in
 * its dummy entry.
 *
 * SystemTimeLock makes sure that no transaction gets a system time before a
 * horizon that was already given out: transactions take their system time
 * under a shared lock, the horizon is computed under an exclusive lock.  The
 * latest horizon is kept in shared memory as a lower limit for all system
 * times assigned later, in case the clock is set back.
 *
 *
 * Portions Copyright (c) 1996-2026, PostgreSQL Global Development Group
 * Portions Copyright (c) 1994, Regents of the University of California
 *
 * IDENTIFICATION
 *	  src/backend/access/transam/systime.c
 *
 *-------------------------------------------------------------------------
 */
#include "postgres.h"

#include "access/parallel.h"
#include "access/systime.h"
#include "access/twophase.h"
#include "access/twophase_rmgr.h"
#include "access/xact.h"
#include "access/xlog.h"
#include "miscadmin.h"
#include "storage/lwlock.h"
#include "storage/proc.h"
#include "storage/procarray.h"
#include "tcop/pquery.h"
#include "utils/builtins.h"
#include "utils/snapmgr.h"
#include "utils/timestamp.h"

/*
 * System time of the current transaction, or 0 if it has none yet.  This can
 * be later than the advertised one, see AdvanceSystemTime().
 */
static TimestampTz XactSystemTime = 0;

/*
 * How many times something has made use of it.  As long as this is 0, nobody
 * can have seen the system time, so we may still take a later one.
 */
static uint64 XactSystemTimeUses = 0;

/*
 * Has pg_system_time() told it to somebody?  Other than a use, that can't be
 * taken back.
 */
static bool XactSystemTimeTold = false;

/* The latest one that pg_system_time() has told, if so */
static TimestampTz XactSystemTimeLastTold = 0;

/*
 * AssignSystemTime
 *		Take the current time as system time, but one after "last".
 */
static void
AssignSystemTime(TimestampTz last)
{
	TimestampTz now;

	if (IsInParallelMode())
		ereport(ERROR,
				(errcode(ERRCODE_INVALID_TRANSACTION_STATE),
				 errmsg("cannot assign a system time during a parallel operation")));

	/*
	 * The advertised system time is cleared together with the transaction ID.
	 * So make sure there is one.  It also lets pg_system_time_horizon() match
	 * transactions with the ones in its snapshot.
	 */
	(void) GetTopTransactionId();

	LWLockAcquire(SystemTimeLock, LW_SHARED);
	now = GetCurrentTimestamp();
	now = Max(now, TransamVariables->lastSystemTimeHorizon);
	now = Max(now, last + 1);
	MyProc->systemTime = now;
	LWLockRelease(SystemTimeLock);

	XactSystemTime = now;
}

/*
 * GetSystemTime
 *		Return the system time of the current transaction, assigning it if
 *		that hasn't happened yet.
 *
 * Call this only if the transaction is about to write.  The system time
 * survives the rollback of a subtransaction.  It is fixed from now on, unless
 * the caller takes that back with ReleaseSystemTimeUse().
 */
TimestampTz
GetSystemTime(void)
{
	(void) PeekSystemTime();
	XactSystemTimeUses++;

	return XactSystemTime;
}

/*
 * PeekSystemTime
 *		Like GetSystemTime, but don't fix the system time.
 *
 * The result may only be used for comparisons.
 */
TimestampTz
PeekSystemTime(void)
{
	if (XactSystemTime == 0)
		AssignSystemTime(0);

	return XactSystemTime;
}

/*
 * RenewSystemTime
 *		Try to get a system time later than the given one.
 *
 * This is possible only as long as the system time of the current transaction
 * hasn't been used for anything.  Then the transaction looks as if it had
 * started to write only now.  Returns false otherwise.
 */
bool
RenewSystemTime(TimestampTz last)
{
	if (XactSystemTimeUses != 0 || XactSystemTimeTold)
		return false;

	AssignSystemTime(last);

	return true;
}

/*
 * SystemTimeIsStale
 *		Was the system time assigned already, but not used?
 *
 * If so, it's worthwhile to look for conflicts before using it, because they
 * can be avoided with RenewSystemTime().  It doesn't matter whether the current
 * statement has assigned it.  It can have been waiting for a lock since then.
 */
bool
SystemTimeIsStale(void)
{
	return XactSystemTimeUses == 0 && !XactSystemTimeTold &&
		XactSystemTime != 0;
}

/*
 * GetSystemTimeUses
 *		Return a token for the latest call of GetSystemTime().
 */
uint64
GetSystemTimeUses(void)
{
	return XactSystemTimeUses;
}

/*
 * ReleaseSystemTimeUse
 *		Tell that the system time wasn't written anywhere after all.
 *
 * "use" comes from GetSystemTimeUses().  If there have been other uses since
 * then, this does nothing, which is always safe.
 */
void
ReleaseSystemTimeUse(uint64 use)
{
	if (use != 0 && use == XactSystemTimeUses)
		XactSystemTimeUses--;
}

/*
 * ResetSystemTimeUses
 *		Take back all uses since GetSystemTimeUses() has returned "uses".
 */
void
ResetSystemTimeUses(uint64 uses)
{
	Assert(uses <= XactSystemTimeUses);
	XactSystemTimeUses = uses;
}

/*
 * GetSystemTimeIfAssigned
 *		Return the system time for a later call of RestoreSystemTime().
 */
TimestampTz
GetSystemTimeIfAssigned(void)
{
	return XactSystemTime;
}

/*
 * RestoreSystemTime
 *		Take back what AdvanceSystemTime() has done since the system time was "t".
 *
 * This is for a command whose changes were undone.  "t" is 0 if the transaction
 * had no system time then.
 */
void
RestoreSystemTime(TimestampTz t)
{
	if (XactSystemTime == 0)
		return;

	/*
	 * If we've got a new system time instead of an unused one since then, it's
	 * the one that we advertise, and we can't go back any further.
	 */
	t = Max(t, MyProc->systemTime);

	/* Neither can we if somebody knows it */
	if (XactSystemTimeTold)
		t = Max(t, XactSystemTimeLastTold);

	Assert(t <= XactSystemTime);
	XactSystemTime = t;
}

/*
 * RefreshSystemTime
 *		Take a later system time now if there is one that nobody has used.
 *
 * After waiting for others, this avoids conflicts with the times that they
 * have written.
 */
void
RefreshSystemTime(void)
{
	if (XactSystemTime != 0)
		(void) RenewSystemTime(XactSystemTime);
}

/*
 * AdvanceSystemTime
 *		Use a later system time for the rest of the current transaction.
 *
 * The advertised system time doesn't change, since there can be rows that
 * already have it.
 */
void
AdvanceSystemTime(TimestampTz t)
{
	(void) GetSystemTime();

	XactSystemTime = Max(XactSystemTime, t);
}

/*
 * GetInitialSystemTime
 *		Like GetSystemTime, but ignore AdvanceSystemTime
 *
 * No row that the current transaction has written starts before that, except
 * for those that kept their start because only columns WITHOUT SYSTEM
 * VERSIONING have changed.
 */
TimestampTz
GetInitialSystemTime(void)
{
	(void) PeekSystemTime();

	return MyProc->systemTime;
}

/*
 * SystemTimeHasAdvanced
 *		Has the current transaction written rows with different system times?
 *
 * More precisely, could it have?
 */
bool
SystemTimeHasAdvanced(void)
{
	return XactSystemTime != 0 && XactSystemTime != MyProc->systemTime;
}

/*
 * AtEOXact_SystemTime
 *		Clean up at the end of a transaction.
 *
 * The advertised system time is not our business.  ProcArrayEndTransaction()
 * clears it at the very moment when the transaction ceases to be running, and
 * PREPARE TRANSACTION leaves it to the dummy PGPROC entry.
 */
void
AtEOXact_SystemTime(void)
{
	XactSystemTime = 0;
	XactSystemTimeUses = 0;
	XactSystemTimeTold = false;
	XactSystemTimeLastTold = 0;
}

/*
 * AtPrepare_SystemTime
 *		Record the advertised system time in the two-phase state file.
 */
void
AtPrepare_SystemTime(void)
{
	if (MyProc->systemTime != 0)
		RegisterTwoPhaseRecord(TWOPHASE_RM_SYSTIME_ID, 0,
							   &MyProc->systemTime, sizeof(TimestampTz));
}

/*
 * systime_twophase_recover
 *		Advertise the system time of a prepared transaction after a restart.
 */
void
systime_twophase_recover(FullTransactionId fxid, uint16 info,
						 void *recdata, uint32 len)
{
	PGPROC	   *proc = TwoPhaseGetDummyProc(fxid, false);

	Assert(len == sizeof(TimestampTz));
	memcpy(&proc->systemTime, recdata, sizeof(TimestampTz));
}

/*
 * pg_system_time
 *		SQL function: the system time of the current transaction, or NULL if
 *		it has none (yet).
 */
Datum
pg_system_time(PG_FUNCTION_ARGS)
{
	if (XactSystemTime == 0)
		PG_RETURN_NULL();

	/* Now somebody knows it, even if the command is started over */
	XactSystemTimeTold = true;
	XactSystemTimeLastTold = XactSystemTime;
	PG_RETURN_TIMESTAMPTZ(XactSystemTime);
}

/*
 * pg_system_time_horizon
 *		SQL function: the latest system time whose state is final.
 *
 * No transaction that is still running, or that starts later, can write a row
 * with a system time up to the result.  Also, the snapshot of the current
 * query sees everything that was written with such a system time, unless it is
 * the current transaction that wrote it.
 */
Datum
pg_system_time_horizon(PG_FUNCTION_ARGS)
{
	TimestampTz since;
	TimestampTz horizon;
	TimestampTz oldest;
	bool		lost;

	if (RecoveryInProgress())
		ereport(ERROR,
				(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
				 errmsg("recovery is in progress"),
				 errhint("The system time horizon cannot be determined during recovery.")));

	/*
	 * Our snapshot can be older than the information that we are going to
	 * look at.  So determine a time at which it surely hadn't been taken yet:
	 * the start of the transaction if there is just one snapshot for all of
	 * it, or else the start of the statement.  A cursor uses the snapshot of
	 * the statement that has opened it.
	 */
	if (XactHasImportedSnapshot())
		ereport(ERROR,
				(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
				 errmsg("cannot determine the system time horizon for an imported snapshot"),
				 errhint("Call %s in the transaction that exports the snapshot.",
						 "pg_system_time_horizon()")));
	if (IsolationUsesXactSnapshot())
		since = GetCurrentTransactionStartTimestamp();
	else
	{
		since = GetCurrentStatementStartTimestamp();
		if (ActivePortal)
			since = Min(since, ActivePortal->creation_time);
	}

	LWLockAcquire(SystemTimeLock, LW_EXCLUSIVE);
	horizon = GetCurrentTimestamp();
	horizon = Max(horizon, TransamVariables->lastSystemTimeHorizon);
	oldest = GetOldestSystemTime(since, &lost);
	if (oldest != 0)
		horizon = Min(horizon, oldest);
	TransamVariables->lastSystemTimeHorizon =
		Max(horizon, TransamVariables->lastSystemTimeHorizon);
	LWLockRelease(SystemTimeLock);

	/*
	 * If a transaction has ended since our snapshot was taken, but isn't
	 * known any more, there is no way to tell which system time it had.
	 */
	if (lost)
		ereport(ERROR,
				(errcode(ERRCODE_T_R_SERIALIZATION_FAILURE),
				 errmsg("could not determine the system time horizon due to concurrent transactions"),
				 IsolationUsesXactSnapshot() ?
				 errhint("Call %s at the start of the transaction.",
						 "pg_system_time_horizon()") :
				 errhint("The query might succeed if retried.")));

	/*
	 * The oldest of the transactions, or the next one to start, can still
	 * write rows with the time we computed.
	 */
	PG_RETURN_TIMESTAMPTZ(horizon - 1);
}
