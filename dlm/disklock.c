/*
 * MXFS — Multinode XFS
 * Portable on-disk lock state persistence
 *
 * Persists DLM lock state and node heartbeats to a reserved region
 * on the shared block device. Uses PAL bdev_read/bdev_write for
 * sector-aligned atomic I/O visible to all nodes immediately.
 *
 * Ported from kernel/mxfs_disklock.c — kernel file I/O replaced
 * with PAL block device I/O, delayed_work replaced with PAL thread.
 *
 * Copyright (c) 2026
 * SPDX-License-Identifier: GPL-2.0
 */


#include "disklock.h"
#include "scsipr.h"     /* the fence certificate stores enum
						 * mxfs_fence_kind and is validated with
						 * mxfs_fence_kind_proves_exclusion() — the ONE
						 * predicate every replay gate must use */
#include "../include/mxfs/mxfs_super.h"
#include "../include/mxfs/mxfs_tauth.h"    /* ledger-manifest slot_idx bound */
#include "recov_obl_done.h"                 /* 0.85.0: the completion proof */

/*
 * Instr gate for diagnostic probes — mirrors caw_instr_on() in dlm_caw.c.
 * mxfs_instr_enabled lives in the xfs overlay (xfs_mxfs_dlm.c) and is
 * linked into mxfs.ko alongside this file; user-mode dlm builds (no
 * overlay) compile the gate out.  Pure logging, no side effects.
 */
#ifdef __KERNEL__
#include <linux/module.h>
#include <linux/moduleparam.h>
extern int mxfs_instr_enabled;
#define dl_instr_on() (unlikely(mxfs_instr_enabled))

/*
 * (ruling, Hazards section 7): deterministic fault injection
 * for the CLOSURE GATE.  The ruling requires POSITIVE observation of each
 * refusal path, and none of them occur naturally on a healthy rig — a gate
 * that never fails proves only that it was never asked.  Each knob is a
 * CONSUMABLE count: writing N arms the next N hits of its site, each hit
 * decrements, 0 disarms.  TEST ONLY — all default 0 and stay 0 in production.
 */
static int mxfs_dl_inject_closure_read;
module_param_named(dl_inject_closure_read, mxfs_dl_inject_closure_read,
		   int, 0644);
MODULE_PARM_DESC(dl_inject_closure_read,
		 "TEST ONLY: fail the next N closure-gate heartbeat sector "
		 "reads with -EIO (consumable; 0=off)");

static int mxfs_dl_inject_closure_crc;
module_param_named(dl_inject_closure_crc, mxfs_dl_inject_closure_crc,
		   int, 0644);
MODULE_PARM_DESC(dl_inject_closure_crc,
		 "TEST ONLY: make the next N closure-gate predicate "
		 "evaluations read the descriptor as unparseable (-EPROTO), "
		 "as a torn/miscrc'd record would (consumable; 0=off)");

static int mxfs_dl_inject_closure_mask;
module_param_named(dl_inject_closure_mask, mxfs_dl_inject_closure_mask,
		   int, 0644);
MODULE_PARM_DESC(dl_inject_closure_mask,
		 "TEST ONLY: perturb the ag_mask the next N closure-gate "
		 "REVALIDATIONS read, so the expected-vs-platter compare "
		 "fails and the purge must stop -ESTALE (consumable; 0=off)");

/*
 * dl_inject_retire_auth_close (BEAT-SPLIT-3 verification of
 * D-WITH-DL-HB-BEAT-THREAD-0-THE-SHIPPED-DEFAULT): close THIS node's authority
 * at the next N retiring-slot settlements, right after the settlement has
 * taken ctx->lock and before the authority re-check (hb_retire_auth_stop) and
 * the WITHDRAWN or EMPTY compare-and-write.  That is the closure the re-check
 * exists for, landing inside the context-lock wait, which no healthy rig times
 * on demand.  The reason is AUTHORITY_LEASE_EXPIRED: a lease that ran out
 * during the wait.  With dl_retire_auth_recheck=0 the write is then made after
 * the closure (the control reproduces the defect: P304-RETIRE-EXPIRED-WITHDRAWN
 * or P304-RETIRE-COMPLETED-BY-PEER after P-DBG-RETIRE-AUTH-CLOSE); with 1 it is
 * not (P-HB-RETIRE-AUTH-STOP).  Consumable count; TEST ONLY.
 */
static int mxfs_dl_inject_retire_auth_close;
module_param_named(dl_inject_retire_auth_close, mxfs_dl_inject_retire_auth_close,
		   int, 0644);
MODULE_PARM_DESC(dl_inject_retire_auth_close,
		 "TEST ONLY: close this node's authority inside the next N "
		 "retiring-slot settlements' context-lock hold, before the "
		 "authority re-check and the WITHDRAWN/EMPTY compare-and-write "
		 "(consumable; 0=off)");

/* (D-FENCED-VICTIM-NONCONTAINMENT-498 verification): pause THIS
 * node's heartbeat thread ONCE for N ms while its data path keeps running —
 * the false-death shape.  > the 62 s expiry makes the peers fence a
 * LIVE node with a real certificate and replay its slice; the victim then
 * must self-withdraw on its bounced writes (P277) and stop.  Consumed on
 * use (one-shot).  TEST ONLY. */
static int mxfs_dl_inject_hb_pause_ms;
module_param_named(dl_inject_hb_pause_ms, mxfs_dl_inject_hb_pause_ms,
		   int, 0644);
MODULE_PARM_DESC(dl_inject_hb_pause_ms,
		 "TEST ONLY: pause the disklock heartbeat thread once for N "
		 "ms (false-death injection; one-shot, 0=off)");

/* D-BEAT-WAITS-ON-CTX-LOCK-ACROSS-DEAD-PATH-LIVE-NODE-SHUTS-DOWN verification:
 * the next recovery fencing intent this node attempts holds the disklock
 * context lock for N ms before its first read, from the recovery context
 * (never the heartbeat thread: refused there, so the test cannot turn into a
 * same-thread stall).  It stands in, deterministically, for the recovery
 * holders measured holding the lock across seconds of disk I/O on a contended
 * LUN, so every lap meets the mechanism: with dl_hb_beat_thread=0 the beat
 * waits behind the hold; with 1 it must renew during it.  P-DL-INJECT-CTXLOCK-
 * HOLD prints at the start and the end, the end with renewed_during=0|1.
 * Changes timing only.  One-shot (consumed on use); TEST ONLY. */
static int mxfs_dl_inject_ctxlock_hold_ms;
module_param_named(dl_inject_ctxlock_hold_ms, mxfs_dl_inject_ctxlock_hold_ms,
		   int, 0644);
MODULE_PARM_DESC(dl_inject_ctxlock_hold_ms,
		 "TEST ONLY: hold the disklock context lock for N ms once, "
		 "inside the next recovery fencing intent, from the recovery "
		 "context (one-shot, 0=off)");

/* D-BEAT-WAITS-ON-CTX-LOCK-ACROSS-DEAD-PATH-LIVE-NODE-SHUTS-DOWN verification,
 * the monitor fail-stop lap (lapq_bmf1): pause the heartbeat MONITOR once for
 * N ms at the entry of its pass, after the progress stamp the beat holds it to
 * and before any step that would move that stamp.  dl_inject_hb_pause_ms cannot
 * do this under dl_hb_beat_thread=1: it pauses the beat thread, the opposite
 * thread.  With the split, a pause past the step bound must make the beat
 * withhold (P-HB-MON-STUCK), the lease run out one lease after the stamp, and
 * the beat resume when the monitor does (P-HB-MON-RESUMED); a pause under the
 * bound must change nothing.  With the switch off the one thread is beat and
 * monitor both, so the pause sits where a long monitor pass sits, after a beat
 * and before the next: the control's shape.  Refused on the beat thread
 * (P-DL-INJECT-MON-PAUSE-SKIP, the knob stays armed).  P-DL-INJECT-MON-PAUSE
 * prints at the start and the end.  Changes timing only.  One-shot (consumed on
 * use); TEST ONLY. */
static int mxfs_dl_inject_hb_mon_pause_ms;
module_param_named(dl_inject_hb_mon_pause_ms, mxfs_dl_inject_hb_mon_pause_ms,
		   int, 0644);
MODULE_PARM_DESC(dl_inject_hb_mon_pause_ms,
		 "TEST ONLY: pause the disklock heartbeat MONITOR once for N ms "
		 "at its pass's entry, after its progress stamp (never the beat "
		 "thread; one-shot, 0=off)");

/* 0.89.20 TEST ONLY: skip the heartbeat's pre-issue AUTHORITY check for
 * exactly one cycle, so a beat issued after this node's authority lease had
 * already lapsed actually reaches mxfs_disklock_authority_renew.  That
 * renewal guard — refuse, and close the epoch, when the anchor is already
 * past the deadline — is defence in depth and no live path reaches it,
 * because the pre-issue check stops the heartbeat first.  A guard that
 * nothing can exercise is a guard nobody knows works.  One-shot. */
static int mxfs_dbg_hb_skip_auth_check;
module_param_named(dbg_hb_skip_auth_check, mxfs_dbg_hb_skip_auth_check,
		   int, 0644);
MODULE_PARM_DESC(dbg_hb_skip_auth_check,
		 "TEST ONLY: skip the heartbeat's pre-issue authority check "
		 "once, so a stale-anchored renewal reaches the guard that "
		 "must refuse it (one-shot, 0=off)");

/* 0.89.20 TEST ONLY: the beat reaches the target and its COMPLETION is then
 * withheld for N ms.  The ordering the issue-time anchor exists for: the
 * update is visible to peers, they age it while this node waits, and only
 * afterwards is the success delivered.  A deadline anchored at completion
 * would grant authority measured from an instant that had already passed for
 * everyone else.  One-shot. */
static int mxfs_dbg_hb_completion_delay_ms;
module_param_named(dbg_hb_completion_delay_ms, mxfs_dbg_hb_completion_delay_ms,
		   int, 0644);
MODULE_PARM_DESC(dbg_hb_completion_delay_ms,
		 "TEST ONLY: withhold a landed heartbeat's completion for N "
		 "ms, so the renewal must still derive its deadline from when "
		 "the beat was issued (one-shot, 0=off)");

/*
 * 0.75.90 TEST ONLY (D-0932, D-0933 part 2): hold this prover for N ms in the
 * window where its fencing intent is DURABLE on the platter but no PREEMPT AND
 * ABORT has been issued — i.e. a descriptor at stage FENCING naming this node
 * as fence_prover_node and nothing done under it yet.
 *
 * That window is the entire premise of the attempt-takeover path: a peer may
 * only take the attempt over once it can prove the holder's incarnation is
 * REVOKED, and until then the slice waits.  Killing a prover parked here leaves
 * exactly the on-disk state a prover that died mid-attempt leaves — a REAL
 * descriptor written by a real prover, not a forged one.
 *
 * It exists because the window is otherwise unreachable on a two-node rig.
 * Measured (chain s583f, both laps, all four journals): P238-FENCE-HOLDER-SLOT,
 * verdict=REVOKED and P238-FENCE-TAKEOVER are all ZERO, because two symmetric
 * survivors make every victim a previous boot of a live host and
 * boot-succession proves exclusion before any attempt is left standing.
 *
 * Writable at 0644 so a harness can arm it on ONE node at runtime, via
 * /sys/module/mxfs/parameters/, without reloading the module or giving the two
 * nodes different insmod arguments.  Never set in production.
 */
static int mxfs_dl_fence_postintent_pause_ms;
module_param_named(dl_fence_postintent_pause_ms,
		   mxfs_dl_fence_postintent_pause_ms, int, 0644);
MODULE_PARM_DESC(dl_fence_postintent_pause_ms,
		 "TEST ONLY: hold the prover N ms after its fencing intent is "
		 "durable and before the PREEMPT AND ABORT is issued (0=off)");

/*
 * TEST ONLY (measurement M1 of the lease-close design review, the forced
 * race): hold the prover N ms after its read of the victim's record and its
 * dl_death_cas_confirm check, before the intent's compare-and-write, so a
 * victim whose storage returns inside the hold lands its beat first.  The
 * intent must then miscompare, and the re-drive find the moved stamp and
 * abandon the death; a victim that is still away loses the race.  One-shot:
 * the knob goes back to 0 as it fires.  Armed on the prover's node only, at
 * runtime through /sys/module/mxfs/parameters/.  0 (default): no hold.
 */
static int mxfs_dl_fence_preintent_hold_ms;
module_param_named(dl_fence_preintent_hold_ms,
		   mxfs_dl_fence_preintent_hold_ms, int, 0644);
MODULE_PARM_DESC(dl_fence_preintent_hold_ms,
		 "TEST ONLY: hold the prover N ms between its read of the victim's "
		 "record and the fencing intent's compare-and-write, once (0=off)");

/*
 * 0.89.16 TEST ONLY: stamp this fence KIND on the durable certificate instead
 * of the one the attempt actually proved.
 *
 * It exists to produce the one state this build cannot otherwise reach: a
 * descriptor on the platter carrying a proof contract that has since been
 * REVOKED — the certificate an older build wrote and a corrected build has to
 * refuse.  This build refuses to MINT those kinds, so without an injection
 * nothing ever puts one on a platter, and the refusal at the CONSUMING end is
 * a branch nobody has seen fire.
 *
 * It is deliberately narrow and it cannot loosen anything.  Every check the
 * constructor makes still runs, against the kind the attempt actually proved;
 * only the value written into the descriptor is replaced, and the values worth
 * injecting are exactly the ones the consuming side then refuses — so an
 * injected lap is strictly more conservative than an uninjected one.  The
 * substitution is printed with the certificate, so no lap can mistake an
 * injected kind for a measured one.  Never set in production.
 */
static int mxfs_dl_fence_cert_kind_inject;
module_param_named(dl_fence_cert_kind_inject, mxfs_dl_fence_cert_kind_inject,
		   int, 0644);
MODULE_PARM_DESC(dl_fence_cert_kind_inject,
		 "TEST ONLY: write this fence kind into the durable "
		 "certificate instead of the proved one, so the consuming side "
		 "meets a revoked proof contract (0=off)");

/* Consume one armed injection: true and decrement while the knob is >0. */
static inline bool dl_inject_take(int *knob)
{
	if (*knob > 0) {
		(*knob)--;
		return true;
	}
	return false;
}

/*
 * dbg_hb_abandon_await_move_ms (TEST ONLY, default 0): forcing for
 * D-BEAT-WAITS-ON-CTX-LOCK-ACROSS-DEAD-PATH-LIVE-NODE-SHUTS-DOWN's trigger.  The
 * trigger is an abandoned heartbeat command meeting a path cache that a read's
 * bound has already moved to the live path (lapq_pvd3/pvb11: then the abandon
 * passes over the live path).  It was reached in about one row in three, because
 * the abandon usually came before the move.  With this set, an abandoned command
 * whose path cache still holds the path it was issued on waits up to this long
 * for the cache to move to another path before the abandon passes a path over.
 * TIMING ONLY: it never chooses or changes a path; what the abandon then passes
 * over is decided exactly as without it (path_unanswered_idle_spare included).
 * P-HB-FORCE-AWAIT-MOVE logs each wait, and dl_hb_force_moves counts those whose
 * cache did move.
 */
static unsigned int mxfs_dbg_hb_abandon_await_move_ms;
module_param_named(dbg_hb_abandon_await_move_ms, mxfs_dbg_hb_abandon_await_move_ms, uint, 0644);
MODULE_PARM_DESC(dbg_hb_abandon_await_move_ms,
		 "TEST: an abandoned heartbeat command waits up to this long (ms) "
		 "for the path cache to move off the path it was issued on before "
		 "the abandon passes a path over; timing only (0 = off, default)");
static atomic_t mxfs_dl_hb_force_moves = ATOMIC_INIT(0);
module_param_named(dl_hb_force_moves, mxfs_dl_hb_force_moves.counter, int, 0444);
MODULE_PARM_DESC(dl_hb_force_moves,
		 "abandoned heartbeat commands whose forced wait saw the path "
		 "cache move off their issue path (dbg_hb_abandon_await_move_ms; "
		 "read-only)");

/* how long the heartbeat thread waits on one of its own I/Os before it goes
 * on without it and passes over the path it went to (see HEARTBEAT I/O THAT A
 * TARGET NEVER ANSWERS).  One heartbeat interval: an I/O unanswered for a whole
 * cycle has already made the cycle late, and the next one goes to another path,
 * so a live node's beat lands within about two intervals of a path's death. */
static unsigned int mxfs_hb_io_bound_ms = MXFS_DISKLOCK_HB_INTERVAL_MS;
module_param_named(hb_io_bound_ms, mxfs_hb_io_bound_ms, uint, 0644);
MODULE_PARM_DESC(hb_io_bound_ms,
		 "The heartbeat thread waits at most this long (ms) for one of "
		 "its own reads or its beat's compare-and-write, then goes on "
		 "without it while a worker waits the command out, and the next "
		 "one goes to another path of the LUN (2000, one heartbeat "
		 "interval, default); 0 issues them synchronously on the "
		 "heartbeat thread (same-build control)");

/* P-HB-SLOW prints a beat whose issue-to-completion took longer than this.
 * Beats under it print nothing, so at the default a peer's beat latency during
 * another node's slow phase (the CAW dead-node purge's whole-table scan, whose
 * extra readers on a contended LUN are the mechanism that would push beats
 * toward lease expiry) reads as silence, not as a number.  0 prints every beat
 * (one line a heartbeat interval), which is how a lap measures it.  Logging
 * only: nothing the heartbeat does depends on it. */
static unsigned int mxfs_hb_slow_log_ms = 2000;
module_param_named(hb_slow_log_ms, mxfs_hb_slow_log_ms, uint, 0644);
MODULE_PARM_DESC(hb_slow_log_ms,
		 "P-HB-SLOW names a heartbeat beat that took longer than this "
		 "(ms) from issue to completion (2000, default); 0 names every "
		 "beat, for a lap that measures beat latency");

/* A SCSI attachment's lease deadline suspends this node's authority instead of
 * closing it (disklock.h, MXFS_DISKLOCK_SCSI_LEASE_RESERVE_MS).  Read when the
 * lease is derived, at mount. */
static int mxfs_dl_auth_suspend = 1;
module_param_named(dl_auth_suspend, mxfs_dl_auth_suspend, int, 0644);
MODULE_PARM_DESC(dl_auth_suspend,
		 "a SCSI attachment's lease deadline suspends the mount until a "
		 "beat lands inside the peers' dead window (1, default); 0 closes "
		 "its authority at the deadline (same-build control)");

/* A silent peer is declared only after the longer of this node's death window
 * and the one the peer published (hb_dead_threshold_for). */
static int mxfs_dl_peer_window = 1;
module_param_named(dl_peer_window, mxfs_dl_peer_window, int, 0644);
MODULE_PARM_DESC(dl_peer_window,
		 "declare a silent peer dead only after the longer of this node's "
		 "death window and the one it published, a peer that published "
		 "none held to its attachment's default (1, default); 0 holds "
		 "every peer to this node's own window (same-build control)");

/* validate_lockstate checks the heartbeat half only: nothing writes a lock
 * record any more, and on a COMPARE AND WRITE volume the region it would read
 * is the CAW slot table, whose live slots carry MXFS_CAW_MAGIC. */
static int mxfs_dl_validate_lockrec;
module_param_named(dl_validate_lockrec, mxfs_dl_validate_lockrec, int, 0644);
MODULE_PARM_DESC(dl_validate_lockrec,
		 "at disklock init also check the first lock-record slot for the "
		 "disklock magic, as before (1, same-build control); 0 checks the "
		 "heartbeat slot only (default)");

/*
 * mxfs_disklock_purge_node does not scan the 65536 lock records: nothing
 * writes one (mxfs_disklock_write_grant has no caller), so the scan's 512
 * reads of 32 MiB found nothing in every death measured (P-PURGE-DONE
 * purged=0) and cost 338 ms on an idle drive, 11-26 s on a contended one,
 * all of it before the heartbeat publication the survivors wait for.
 */
static int mxfs_dl_purge_record_scan;
module_param_named(dl_purge_record_scan, mxfs_dl_purge_record_scan, int, 0644);

/*
 * The voluntary WITHDRAWN stamp (mxfs_disklock_withdraw) is a COMPARE AND
 * WRITE from this node's own last written slot image when that image is known
 * (hb_img_valid), as every own-slot beat is (hb_cas_own_slot); only a miscompare
 * or an indeterminate result falls back to reading the slot first.  The read it
 * skips was there to refuse a recovery guard a survivor had laid on our slot,
 * and the exact-image CAW refuses that guard just the same.  Under a busy drive
 * that read cost up to ~3 s between the withdrawal decision and the stamp the
 * survivors wait to see (lapq_rrc3w2 lap 11: P-DL-CTXLOCK-LONG held_ms=3079 in
 * mxfs_disklock_withdraw).
 */
/*
 * dl_hb_beat_thread (D-BEAT-WAITS-ON-CTX-LOCK-ACROSS-DEAD-PATH-LIVE-NODE-SHUTS-DOWN):
 * the authority lease is renewed by a thread of its own that never takes the
 * disklock context lock.  With 0 the heartbeat thread beats under ctx->lock and
 * then runs the monitor pass, so any ctx->lock holder in slow disk I/O delays
 * the beat: lapq_ewf1 lap 2 (4 nodes, TCP, no path fault) had every survivor's
 * beat wait 4.2-4.3 s behind a recovery path holding ctx->lock 5.0 s across a
 * read or CAS on the contended LUN (mxfs_disklock_recovery_read,
 * mxfs_disklock_recovery_read_outcome, recov_cas_durable), the issue gap pass
 * the 8 s lease, and all three survivors self-fence within 0.6 s.  With 1 the
 * beat runs on disklock_beat_fn under hb_own_lock alone, the lock every write
 * of this node's own record and its compare image (hb_img) takes, nested
 * inside ctx->lock where the writer holds that; the heartbeat thread becomes
 * the monitor.  Snapshotted per heartbeat start (ctx->beat_split).
 *
 * Default 1 since 2026-11-18.  What it rests on: with a non-beat holder made
 * to keep ctx->lock 4 s, the one-thread beat could not land during the hold and
 * the beat thread renewed through it, 6 holds of 6 in each arm on TCP and on
 * CAW (lapq_bwc4, lapq_bwk4); the monitor's fail-stop withholds the lease when
 * the monitor itself stalls (lapq_bmf2); clean departures, withdrawn
 * retirements, takeover and the DRBD clean-release write ran under it with no
 * lost own-record compare-and-write (lapq_bwk1, lapq_bwk3); 32 nodes claiming
 * and departing together lost no lease (lapq_bwk5).  0 is the control.  The
 * user-mode build's default stays 0: no lap ran the split there.
 */
static int mxfs_dl_hb_beat_thread = 1;
module_param_named(dl_hb_beat_thread, mxfs_dl_hb_beat_thread, int, 0644);
MODULE_PARM_DESC(dl_hb_beat_thread,
		 "1 (default): the authority lease is renewed by a beat thread of its own "
		 "that never takes the disklock context lock (only the own-record lock); "
		 "the heartbeat thread runs the monitor pass alone; 0: beat and monitor on "
		 "one thread, the beat under the context lock, as before (control)");
/*
 * dl_retire_auth_recheck (D-WITH-DL-HB-BEAT-THREAD-0-THE-SHIPPED-DEFAULT): the
 * authority re-check before a peer's retiring-slot compare-and-write
 * (hb_retire_auth_stop), on every configuration.  BEAT-SPLIT-2 ran it only
 * under dl_hb_beat_thread, so with the shipped default the WITHDRAWN write in
 * hb_retire_settle and the EMPTY write in mxfs_disklock_retire_cas_empty still
 * ran after a context-lock wait of any length with nothing checked after it,
 * and a node whose authority closed meanwhile (on DRBD nothing at the target
 * refuses it) stamped a membership change.  The check is fail-closed: a closed
 * authority skips the write and the slot stays RETIRE_PENDING for a node that
 * holds authority.  Every closure is a self-fence (lease expiry, SAN isolation,
 * PR conflict, slot takeover: the callers of mxfs_authority_close), and a
 * mount's authority starts NOT_ADMITTED, which is not closed, so no clean-path
 * settlement (the mount thread's P305 and admission settlements, the monitor,
 * the settle worker) depends on the write running after a closure.
 * 1 (default): the re-check runs; 0: none, as before BEAT-SPLIT-2 (the control
 * arm that reproduces the write after closure).
 */
static int mxfs_dl_retire_auth_recheck = 1;
module_param_named(dl_retire_auth_recheck, mxfs_dl_retire_auth_recheck, int, 0644);
MODULE_PARM_DESC(dl_retire_auth_recheck,
		 "1 (default): a peer's retiring-slot WITHDRAWN or EMPTY compare-and-write "
		 "re-checks this node's authority under the context lock just before the "
		 "write and skips it on a closed authority or self-fence, whatever "
		 "dl_hb_beat_thread is; 0: no re-check, as before (control)");
static int mxfs_dl_withdraw_cached;
module_param_named(dl_withdraw_cached, mxfs_dl_withdraw_cached, int, 0644);
MODULE_PARM_DESC(dl_withdraw_cached,
		 "1: the WITHDRAWN stamp is a CAW from the own cached slot image when "
		 "it is known, reading the slot only on a miscompare; 0 (default): "
		 "read the slot first, then CAW, as before");
MODULE_PARM_DESC(dl_purge_record_scan,
		 "a dead node's purge also scans every lock record for ones it "
		 "owned, as before (1, same-build control); 0 skips the scan and "
		 "keeps the heartbeat gate and publication (default)");

/*
 * The fence-time manifest's two header writes (the invalidation and the seal,
 * mxfs_disklock_recovery_manifest_write) are plain writes, each followed by
 * the flush that already follows it, instead of FUA writes followed by that
 * flush.  The flush makes every write completed before it durable on any
 * target, whether or not it honours FUA, so the order and durability of
 * invalidate -> entries -> seal -> pointer are unchanged; what goes is one
 * durable operation per header.  On a write-back LUN whose target turns each
 * FUA write and each SYNCHRONIZE CACHE into a sync of its backing file, that
 * is two of the seven durable operations between the manifest collect and the
 * FENCED seal, each 1-3 s behind a contended drive (lapq_rrc4w1 lap 7:
 * collect done -> P-RMAN-SEALED 10.7 s while this node's FUA heartbeat writes
 * took 2.0-2.9 s).  0 (default) keeps the FUA writes: the same-build control.
 * 2 also skips the invalidation when the media preread shows no sealed-looking
 * header.  3 writes the entries and the sealed header under ONE flush, with no
 * invalidation at all: the only reader (the replay loader) reads a manifest
 * only through a FENCED descriptor's pointer, published by the seal's CAS
 * after this flush, and checks every header field against that pointer and the
 * descriptor and the entries against its crc, so the order of the two writes
 * inside the flush cannot be observed (safety argument on
 * D-3PLUS-NODE-SURVIVOR-STALL-OVER-30S-WHEN-THE-REPLAYERS-STORAGE-IS-SLOW).
 */
static int mxfs_rman_seal_lean;
module_param_named(rman_seal_lean, mxfs_rman_seal_lean, int, 0644);
MODULE_PARM_DESC(rman_seal_lean,
		 "1: the recovery manifest's header writes are plain writes made "
		 "durable by the flush after each; 0 (default): FUA writes and the "
		 "same flushes, as before");

/* The monitor reads the whole heartbeat table in one command per pass, so a
 * pass costs one wait in the device queue rather than one per slot. */
static int mxfs_dl_hb_table_read = 1;
module_param_named(dl_hb_table_read, mxfs_dl_hb_table_read, int, 0644);
MODULE_PARM_DESC(dl_hb_table_read,
		 "the heartbeat monitor reads all heartbeat records in one "
		 "command per pass (1, default); 0 reads them one slot at a "
		 "time, as before (same-build control)");

/*
 * ONE COMMAND PER SLOT.  The table read above is one READ(16) of all 64
 * records.  A target that keeps SCSI atomicity per LBA range (SCST: a command
 * that overlaps an earlier-admitted COMPARE AND WRITE waits for it, and a CAW
 * waits for every earlier command it overlaps) sees that one command overlap
 * every live node's beat, so each node's table read waited for the beats
 * admitted before it and held up every beat admitted after it: the cluster's
 * beats and table reads queued as one chain.  Under sustained_io at
 * 8/net/mesh/direct an SCST block trace showed every heartbeat CAW blocked only
 * by heartbeat table reads (median 438 ms, max 1880) and every table read
 * blocked only by beats (median 569 ms, max 1831), and beats abandoned at the
 * 2 s hb_io bound suspended the lease
 * (D-2NETMESH-BOTH-NODES-WITHDRAW-HB-LEASE-EXPIRED-UNDER-SEQ-WRITE-0-90-132).
 *
 * With this on, the pass reads each other slot with its own 512-byte command,
 * all issued at once on the heartbeat I/O pool and waited for together under
 * the same hb_io bound (hb_io_read_many): each read overlaps one beat, and a
 * beat waits only for the reads of its own slot.  Every slot is still read
 * every pass, as the single-slot reads the table read replaced were, so every
 * consumer of the pass sees the coverage it was written for; a slot whose read
 * failed is unread this pass, exactly as a failed single-slot read left it.
 * The fence-retry sweep's own table read, once a minute, is left as it is.
 * 0 reads the table in one command, as before (the same-build control).
 */
static int mxfs_dl_hb_slot_reads = 1;
module_param_named(dl_hb_slot_reads, mxfs_dl_hb_slot_reads, int, 0644);
MODULE_PARM_DESC(dl_hb_slot_reads,
		 "the heartbeat monitor reads each other slot with its own "
		 "command, all at once, so no read overlaps two nodes' beats (1, "
		 "default); 0 reads the whole table in one command, as before "
		 "(same-build control)");
/* the slot reads issued since load, and the largest heartbeat I/O pool any
 * mount on this node has grown to: a lap shows with them which arm ran */
static atomic_t mxfs_dl_hb_slot_reads_n = ATOMIC_INIT(0);
module_param_named(dl_hb_slot_reads_n, mxfs_dl_hb_slot_reads_n.counter, int, 0444);
MODULE_PARM_DESC(dl_hb_slot_reads_n,
		 "heartbeat monitor slot reads issued since load (dl_hb_slot_reads)");
static atomic_t mxfs_dl_hb_io_workers_n = ATOMIC_INIT(0);
module_param_named(dl_hb_io_workers_n, mxfs_dl_hb_io_workers_n.counter, int, 0444);
MODULE_PARM_DESC(dl_hb_io_workers_n,
		 "the most heartbeat I/O workers one mount's pool has held since load");

/* The fence-retry sweep's read of the whole heartbeat table
 * (mxfs_disklock_read_hb_table) is one command that waits out the device queue
 * like any other; it holds no context state while it waits, so it does not
 * hold ctx->lock (see the function). */
static int mxfs_dl_sweep_table_unlocked = 1;
module_param_named(dl_sweep_table_unlocked, mxfs_dl_sweep_table_unlocked, int, 0644);
MODULE_PARM_DESC(dl_sweep_table_unlocked,
		 "the fence-retry sweep reads the heartbeat table without "
		 "holding the disklock context lock (1, default); 0 holds it "
		 "across the read, as before (same-build control)");
/* how many of those reads were issued since load, in either setting: a lap
 * that compares the settings shows with it that the sweep ran in each */
static atomic_t mxfs_dl_sweep_table_reads_n = ATOMIC_INIT(0);
module_param_named(dl_sweep_table_reads_n, mxfs_dl_sweep_table_reads_n.counter, int, 0444);
MODULE_PARM_DESC(dl_sweep_table_reads_n,
		 "fence-retry sweep reads of the heartbeat table since load");

/*
 * THE FENCE-RETRY SWEEP, ONE COMMAND PER SLOT.  dl_hb_slot_reads took the
 * monitor's whole-table read apart because, at a target that keeps SCSI
 * atomicity per LBA range, a read of all 64 records overlaps every live node's
 * beat (COMPARE AND WRITE) and chains them.  It left the sweep's own table read
 * as it was, and that read has the same shape: once a minute, from the PR
 * worker's start, which is the mount, so every node of a cluster mounted
 * together issues it in the same second.  At 16/net/mesh/direct under
 * sustained_io (D-16NODE-SUSTAINED-IO-AUTHORITY-LEASES-RUN-OUT-UNDER-FULL-DATA-LOAD,
 * lapq_lds2) the target's own per-command timing showed 37 of the 39 slow
 * beats held before execution (not executing, not queued, not sending), and
 * beats of nodes whose slots do not overlap released in the same millisecond
 * (9 at once), as only a command overlapping all of them can do; the guests'
 * 32 KiB table read at the table's base took 3230 ms in that second, every
 * node's beats hit the 2 s bound with it, and the clusters come 60 s apart.
 *
 * With this set the sweep reads each slot with its own command, all at once on
 * the heartbeat I/O pool under the hb_io bound (hb_io_read_many), runs of slots
 * the sweep last read empty sharing one, as the monitor's reads do; a slot
 * whose read did not return in time is read on its own by the sweep, as it is
 * when the table read fails.  Each slot is still read from the platter on each
 * sweep.  0 (default until it is verified): one command, as before (the
 * same-build control).  The other whole-table readers (the admission sweep,
 * plock_find, the mount path's scans) are not changed by it.
 */
static int mxfs_dl_sweep_slot_reads;
module_param_named(dl_sweep_slot_reads, mxfs_dl_sweep_slot_reads, int, 0644);
MODULE_PARM_DESC(dl_sweep_slot_reads,
		 "the fence-retry sweep reads each heartbeat slot with its own "
		 "command, all at once, so no read overlaps two nodes' beats (1); "
		 "0 (default) reads the whole table in one command, as before "
		 "(same-build control)");
/* the sweep's slot read commands issued since load: a lap shows with it, and
 * with dl_sweep_table_reads_n (every sweep in either setting), which arm ran */
static atomic_t mxfs_dl_sweep_slot_reads_n = ATOMIC_INIT(0);
module_param_named(dl_sweep_slot_reads_n, mxfs_dl_sweep_slot_reads_n.counter, int, 0444);
MODULE_PARM_DESC(dl_sweep_slot_reads_n,
		 "fence-retry sweep slot read commands issued since load "
		 "(dl_sweep_slot_reads)");

/* The mount admission sweep (mxfs_disklock_get_recovery_pending_slots) asks
 * every peer slot's heartbeat record on each pass of the admission barrier.
 * One command per slot is 63 serial reads a pass: measured on 2/disk/caw/
 * direct4k with the host disk saturated (lapq_scd1 r1d1b), each pass took
 * ~2.6 s and the barrier made two (wait_ms=5239).  With this set the sweep
 * reads the whole table in one command (mxfs_disklock_read_hb_table, as the
 * fence-retry sweep does) and judges every slot from that copy; a failed
 * table read falls back to the per-slot reads.  On by default since lapq_adm2
 * (the sweep 3.8-4.4 s -> 0.24 s at load, the same mask/retire decisions in
 * every arm) and lapq_ort1 (the full mount-path candidate, both remounts under
 * 30 s at load). */
static int mxfs_dl_admit_sweep_table_read = 1;
module_param_named(dl_admit_sweep_table_read, mxfs_dl_admit_sweep_table_read, int, 0644);
MODULE_PARM_DESC(dl_admit_sweep_table_read,
		 "the mount admission sweep reads all heartbeat records in one "
		 "command (1, default); 0 reads them one slot at a time "
		 "(same-build control)");
/* admission sweeps since load, in either setting (P-ADMIT-SWEEP names each) */
static atomic_t mxfs_dl_admit_sweep_n = ATOMIC_INIT(0);
module_param_named(dl_admit_sweep_n, mxfs_dl_admit_sweep_n.counter, int, 0444);
MODULE_PARM_DESC(dl_admit_sweep_n,
		 "mount admission sweeps of the heartbeat records since load");

/* A clean release's recovery give-back (mxfs_disklock_recovery_relinquish_owned)
 * asks all 64 heartbeat records whether this incarnation still owns a recovery
 * descriptor, one command per slot, one after another.  On 2/disk/caw/mpath with
 * the host disk saturated (lapq_rwl2) that took 3.5-4.6 s of each clean unmount,
 * and 7.4 s when another lane's prep shared the disk.  With this set to N > 1
 * the give-back first reads the 64 records on N threads, each a disjoint run of
 * slots one command a slot, so the reads wait in the device queue together.
 * Each command still covers one record, as before: not one table read, which on
 * a target that keeps per-LBA atomicity (SCST) overlaps every live peer's beat
 * CAW and has held peers' beats past their 2 s bound (see dl_hb_slot_reads).
 * The reads take no context lock (the heartbeat is stopped and the DLM's
 * workers joined by then; the per-slot fallback below takes it as before).
 * Every slot is then judged from its copy exactly as from its own read: a
 * descriptor this incarnation owns is given back by a CAS from that image, a
 * CAS that loses re-reads that slot alone and judges once more, and a slot
 * whose read failed is read again on its own.  32 (default, measured): in
 * lapq_rwl3 (same forcing) the give-back took 2.3-4.7 s one slot at a time and
 * 152-294 ms on 16 threads, all 64 slots judged from the threads' reads; but 16
 * threads are 4 reads a thread, and under heavier contention one node took
 * 616 ms (lapq_rwl4), so 32 (2 a thread).  The burst of 32 first attempts runs
 * after the release-all has finished, well under the node's bounded FUA-read
 * pool (224 first attempts).  0 or 1: one slot at a time, as before (the
 * control); at most 64. */
static int mxfs_dl_relinquish_read_threads = 32;
module_param_named(dl_relinquish_read_threads, mxfs_dl_relinquish_read_threads, int, 0644);
MODULE_PARM_DESC(dl_relinquish_read_threads,
		 "threads a clean release's recovery give-back reads the heartbeat "
		 "records on first, one command a slot (32, default; 0/1 = one slot "
		 "at a time, as before; at most 64)");

/*
 * The rest of the mount path's whole-table scans, one switch per phase so each
 * is measured alone (mxfs_disklock_hbscan_begin; P-HBSCAN names every scan in
 * both settings).  Each scan asked the 64 heartbeat records one command at a
 * time; with the host disk saturated on 2/disk/caw/direct4k (lapq_scd1 r1d1b,
 * ~31 ms a command) each scan took ~2 s:
 *   dl_prelude_table_read: the transport census, the same-boot predecessor
 *     scan and the bootstrap survivor scan's baseline (three scans, ~6 s
 *     between 'DLM init' and the claim);
 *   dl_claim_table_read: the obligation registration scan and the protected
 *     mask refresh (two scans, the 4.35 s before P-HB-AT-CLAIM-MONITOR);
 *   dl_gate_table_read: the version join gate, the stale-slot snapshot and the
 *     WITHDRAWN scan (three scans, the 6.1 s before discovery and
 *     P-PLOCK-READY).
 * With a switch set its scans read the whole table in one command
 * (MXFS_DISKLOCK_HB_SIZE; four 64 KiB transfers on a 4K record region) and judge
 * every slot from that copy with unchanged decisions.  A failed table read falls
 * back to that scan's per-slot reads.  Re-reads of a few slots inside a scan's
 * poll loop stay per slot.  All three are on by default since lapq_adm2 (each
 * scan family 5.8-8.5 s -> 0.35-0.48 s per remount at load, P-HBSCAN
 * table_rc=0 on every scan, the same decisions in every arm) and lapq_ort1
 * (the full mount-path candidate, both remounts under 30 s at load).
 */
static int mxfs_dl_prelude_table_read = 1;
module_param_named(dl_prelude_table_read, mxfs_dl_prelude_table_read, int, 0644);
MODULE_PARM_DESC(dl_prelude_table_read,
		 "the mount prelude's heartbeat scans (transport census, same-boot "
		 "scan, bootstrap scan baseline) read the table in one command (1, "
		 "default); 0 reads one slot at a time (same-build control)");
static int mxfs_dl_claim_table_read = 1;
module_param_named(dl_claim_table_read, mxfs_dl_claim_table_read, int, 0644);
MODULE_PARM_DESC(dl_claim_table_read,
		 "the obligation registration scan and the protected-mask refresh "
		 "read the heartbeat table in one command (1, default); 0 reads one "
		 "slot at a time (same-build control)");
static int mxfs_dl_gate_table_read = 1;
module_param_named(dl_gate_table_read, mxfs_dl_gate_table_read, int, 0644);
MODULE_PARM_DESC(dl_gate_table_read,
		 "the version join gate, the stale-slot snapshot and the WITHDRAWN "
		 "scan read the heartbeat table in one command (1, default); 0 reads "
		 "one slot at a time (same-build control)");
/* those scans since load, in either setting (P-HBSCAN names each) */
static atomic_t mxfs_dl_hbscan_n = ATOMIC_INIT(0);
module_param_named(dl_hbscan_n, mxfs_dl_hbscan_n.counter, int, 0444);
MODULE_PARM_DESC(dl_hbscan_n,
		 "mount-path heartbeat table scans since load (dl_*_table_read)");

/*
 * The heartbeat pass ends with a sleep before the next pass's beat.  A fixed
 * MXFS_DISKLOCK_HB_INTERVAL_MS after the monitor's read returns puts that read's
 * whole latency between two beats as well as the interval: under bulk I/O on an
 * SCST LUN each node's table read waits behind the beats other nodes admitted
 * before it (SCSI-atomic overlap with their COMPARE AND WRITE) and reaches the
 * 2 s hb_io bound, the beat before it can too, and the gap between two beats'
 * issue instants reached 7.4 s against an 8 s lease
 * (D-2NETMESH-BOTH-NODES-WITHDRAW-HB-LEASE-EXPIRED-UNDER-SEQ-WRITE-0-90-132).
 * Anchored, the sleep runs until the interval has passed since the pass's last
 * monitor read was ISSUED, so a slow read stops adding its latency to the beat
 * gap.  Checks then stand an interval apart issue to issue, not completion to
 * issue, and the stale count alone no longer implies the window: the read that
 * first saw a stamp can have been issued before the beat it saw.  The window is
 * kept by the declaration's own check (dl_hb_decl_window_gate, THE STALE COUNT
 * IS NOT THE WINDOW), never by this cadence.  A pass that issued no monitor
 * read sleeps the full interval, as before.  0 sleeps the full interval after
 * every pass, as before (the same-build control).
 *
 * MEASURED WORSE, SO OFF BY DEFAULT.  In the same-build A/B of lapq_hsa1
 * (sustained_io at 8/net/mesh/direct, build A3240A7BAA6DD2126AE88DF) the
 * anchored runs suspended on 8 of 8 and 3 of 8 nodes with 140-159 heartbeat
 * I/Os abandoned at the hb_io bound per run, while the fixed-sleep runs
 * suspended on none with 7-14 abandoned.  A shorter gap issues each node's
 * beat straight after a slow table read, so the eight nodes' heartbeat I/O
 * meets in the slot region back to back: the same result as pacing the
 * heartbeat to a 2 s period, disproved on 2026-10-28 (dl_hb_paced: 73 beats
 * abandoned against 3).  1 remains the A/B's test arm only.
 */
static int mxfs_dl_hb_read_anchored_sleep = 0;
module_param_named(dl_hb_read_anchored_sleep, mxfs_dl_hb_read_anchored_sleep, int, 0644);
MODULE_PARM_DESC(dl_hb_read_anchored_sleep,
		 "the heartbeat pass sleeps until one interval after its last monitor "
		 "read was issued (1, TEST ONLY: measured to multiply abandoned "
		 "heartbeat I/O and suspend nodes); 0 sleeps a full interval after "
		 "every pass (default)");
/* passes whose sleep the anchor shortened, and the longest gap between two
 * beats' issue instants on this node, since load (either setting) */
static atomic_t mxfs_dl_hb_sleep_shortened_n = ATOMIC_INIT(0);
module_param_named(dl_hb_sleep_shortened_n, mxfs_dl_hb_sleep_shortened_n.counter, int, 0444);
MODULE_PARM_DESC(dl_hb_sleep_shortened_n,
		 "heartbeat passes whose sleep the read anchor shortened, since load");
static atomic_t mxfs_dl_hb_issue_gap_max_ms = ATOMIC_INIT(0);
module_param_named(dl_hb_issue_gap_max_ms, mxfs_dl_hb_issue_gap_max_ms.counter, int, 0444);
MODULE_PARM_DESC(dl_hb_issue_gap_max_ms,
		 "the longest gap between two consecutive beats' issue instants on this "
		 "node, in ms, since load");
/*
 * dl_hb_nap_deadline_clamp (D-16NODE-SUSTAINED-IO-AUTHORITY-LEASES-RUN-OUT-UNDER-
 * FULL-DATA-LOAD).  On one thread the cycle is beat, monitor pass, then a fixed
 * interval's nap, so at a saturated target, where every command waits behind the
 * bytes in flight (~1 s each with 16 nodes at queue depth 32, measured in
 * lapq_qds1: the beat's latency followed the queue depth at constant throughput),
 * the gap between two beats' issue instants reached 4.4-6.0 s and the gap plus
 * the next beat's latency 8.6 s against an 8 s lease.  With the switch at 1 the
 * nap ends early enough that the next beat is ISSUED no later than the current
 * lease deadline less one heartbeat I/O bound and dl_hb_nap_clamp_safety_ms: a
 * beat that takes the whole bound still lands that margin before the deadline.
 * The nap only ever shortens; under light load the deadline lies far ahead and the
 * nap stays one interval, so the extra heartbeat I/O is confined to the cycles that
 * would otherwise run the lease thin.  Unlike dl_hb_read_anchored_sleep (always
 * shortened, measured to bunch the fleet's beats), the nap never goes below
 * dl_hb_nap_clamp_min_ms, so a cycle already past its due point (or after an
 * abandoned beat, whose deadline is the previous landed one's) does not spin.
 * What it cannot change: a renewal anchored at the issue instant extends the
 * deadline and never moves it back, and a peer declares this node dead only from
 * its own counts and the declaration window, which a sooner beat cannot shorten;
 * this node's own declarations keep the window check (dl_hb_decl_window_gate)
 * whatever its cadence.  Only the one-thread loop: with dl_hb_beat_thread the
 * beat thread keeps its own issue-anchored cadence.  0: the fixed nap (control).
 */
static int mxfs_dl_hb_nap_deadline_clamp;
module_param_named(dl_hb_nap_deadline_clamp, mxfs_dl_hb_nap_deadline_clamp, int, 0644);
MODULE_PARM_DESC(dl_hb_nap_deadline_clamp,
		 "1: the heartbeat's nap ends early enough that the next beat is issued "
		 "by the lease deadline less hb_io_bound_ms and dl_hb_nap_clamp_safety_ms "
		 "(never below dl_hb_nap_clamp_min_ms); 0: a fixed interval (default)");
static unsigned int mxfs_dl_hb_nap_clamp_safety_ms = 1500;
module_param_named(dl_hb_nap_clamp_safety_ms, mxfs_dl_hb_nap_clamp_safety_ms, uint, 0644);
MODULE_PARM_DESC(dl_hb_nap_clamp_safety_ms,
		 "dl_hb_nap_deadline_clamp: the margin a beat taking the whole I/O bound "
		 "still lands before the lease deadline, in ms (default 1500)");
static unsigned int mxfs_dl_hb_nap_clamp_min_ms = 250;
module_param_named(dl_hb_nap_clamp_min_ms, mxfs_dl_hb_nap_clamp_min_ms, uint, 0644);
MODULE_PARM_DESC(dl_hb_nap_clamp_min_ms,
		 "dl_hb_nap_deadline_clamp: the shortest nap the clamp leaves, in ms "
		 "(default 250)");
static atomic_t mxfs_dl_hb_nap_clamped_n = ATOMIC_INIT(0);
module_param_named(dl_hb_nap_clamped_n, mxfs_dl_hb_nap_clamped_n.counter, int, 0444);
MODULE_PARM_DESC(dl_hb_nap_clamped_n,
		 "heartbeat naps dl_hb_nap_deadline_clamp shortened, since load");
static atomic_t mxfs_dl_hb_nap_clamp_floor_n = ATOMIC_INIT(0);
module_param_named(dl_hb_nap_clamp_floor_n, mxfs_dl_hb_nap_clamp_floor_n.counter, int, 0444);
MODULE_PARM_DESC(dl_hb_nap_clamp_floor_n,
		 "of those, naps held at dl_hb_nap_clamp_min_ms because the cycle had "
		 "already passed its due point, since load");
/*
 * dl_hb_beat_thread, the monitor's counted lines (read-only, since load):
 * the longest monitor pass; passes slower than two heartbeat intervals
 * (P-HB-MONSLOW); episodes in which the beat withheld renewal from a stuck
 * monitor (P-HB-MON-STUCK); monitor passes that were longer than the bound the
 * beat holds them to while the beat renewed past that bound
 * (P-HB-MONPASS-OVER renewed_past_bound=1, which must stay 0); and monitor
 * stops on a closed authority or a self-fence (P-HB-MON-AUTH-STOP).
 */
static atomic_t mxfs_dl_hb_mon_pass_max_ms = ATOMIC_INIT(0);
module_param_named(dl_hb_mon_pass_max_ms, mxfs_dl_hb_mon_pass_max_ms.counter, int, 0444);
MODULE_PARM_DESC(dl_hb_mon_pass_max_ms,
		 "the longest heartbeat monitor pass on this node, in ms, since load");
static atomic_t mxfs_dl_hb_monslow_n = ATOMIC_INIT(0);
module_param_named(dl_hb_monslow_n, mxfs_dl_hb_monslow_n.counter, int, 0444);
MODULE_PARM_DESC(dl_hb_monslow_n,
		 "heartbeat monitor passes longer than two heartbeat intervals "
		 "(P-HB-MONSLOW), since load");
static atomic_t mxfs_dl_hb_mon_stuck_n = ATOMIC_INIT(0);
module_param_named(dl_hb_mon_stuck_n, mxfs_dl_hb_mon_stuck_n.counter, int, 0444);
MODULE_PARM_DESC(dl_hb_mon_stuck_n,
		 "episodes in which the beat thread withheld the lease renewal from a "
		 "monitor stuck past its bound (P-HB-MON-STUCK), since load");
static atomic_t mxfs_dl_hb_mon_overrenew_n = ATOMIC_INIT(0);
module_param_named(dl_hb_mon_overrenew_n, mxfs_dl_hb_mon_overrenew_n.counter, int, 0444);
MODULE_PARM_DESC(dl_hb_mon_overrenew_n,
		 "monitor passes past their bound during which a beat was still issued "
		 "after the bound ran out (must stay 0), since load");
static atomic_t mxfs_dl_hb_ownlock_slow_n = ATOMIC_INIT(0);
module_param_named(dl_hb_ownlock_slow_n, mxfs_dl_hb_ownlock_slow_n.counter, int, 0444);
MODULE_PARM_DESC(dl_hb_ownlock_slow_n,
		 "beats of the beat thread that waited half a heartbeat interval or "
		 "more on the own-record lock (P-HB-SLOW at WARN), since load");
static atomic_t mxfs_dl_hb_mon_auth_stop_n = ATOMIC_INIT(0);
module_param_named(dl_hb_mon_auth_stop_n, mxfs_dl_hb_mon_auth_stop_n.counter, int, 0444);
MODULE_PARM_DESC(dl_hb_mon_auth_stop_n,
		 "heartbeat monitor passes stopped before a fencing, death or disk-"
		 "writing step because this node's authority had closed or its beat "
		 "had self-fenced (P-HB-MON-AUTH-STOP), since load");
static atomic_t mxfs_dl_hb_retire_auth_stop_n = ATOMIC_INIT(0);
module_param_named(dl_hb_retire_auth_stop_n, mxfs_dl_hb_retire_auth_stop_n.counter, int, 0444);
MODULE_PARM_DESC(dl_hb_retire_auth_stop_n,
		 "retiring-slot settlements (WITHDRAWN or EMPTY compare-and-write of a "
		 "peer's record) stopped under the context lock, just before the write, "
		 "because this node's authority had closed or its beat had self-fenced "
		 "meanwhile (P-HB-RETIRE-AUTH-STOP), since load");
static atomic_t mxfs_dl_ctxlock_noio_reads_n = ATOMIC_INIT(0);
module_param_named(dl_ctxlock_noio_reads_n, mxfs_dl_ctxlock_noio_reads_n.counter, int, 0444);
MODULE_PARM_DESC(dl_ctxlock_noio_reads_n,
		 "with dl_hb_beat_thread=1: record and table reads into a caller's own "
		 "buffer issued without the disklock context lock (DL_READ_NOLOCK), "
		 "since load");

/*
 * THE STALE COUNT IS NOT THE WINDOW.  A death declared on the count needs the
 * window (dead_k x interval) to have run, on this node's clock, from the moment
 * the read that last saw the slot's stamp change had returned (last_change_ms,
 * taken after that read completed: after the beat it saw landed, so after the
 * victim anchored its deadline) to the issue of the declaring read (pass_t0,
 * taken before the pass issues any read).  The victim's revalidation rests on
 * exactly that bound (disklock.h, at MXFS_DISKLOCK_SCSI_LEASE_RESERVE_MS: the
 * declaring read "is issued no earlier than the anchor plus the window";
 * docs/rulings/silent-peer-death-under-the-stall-limit.md, "The count").
 *
 * A fixed sleep after each read made the count imply it.  A sleep anchored at
 * the read's issue (dl_hb_read_anchored_sleep) does not: the read that first
 * saw a stamp can have been issued before the beat it saw (it waited in a
 * queue while the beat landed), so checks issued an interval apart can reach
 * the count up to one read latency early, inside the victim's revalidation
 * bound.  Neither does a baseline set outside this thread
 * (mxfs_disklock_slot_tenancy_retire), which can fall just before a pass.  So
 * every count-based declaration checks the window itself, whatever the
 * cadence; with the fixed sleep and a baseline set by the monitor, the check
 * passes whenever the count does.  A held declaration is decided again on the
 * next pass.  0 declares on the count alone, as before (TEST ONLY: with the
 * anchored sleep that can declare inside the bound).
 */
static int mxfs_dl_hb_decl_window_gate = 1;
module_param_named(dl_hb_decl_window_gate, mxfs_dl_hb_decl_window_gate, int, 0644);
MODULE_PARM_DESC(dl_hb_decl_window_gate,
		 "a death declared on the stale count also needs the whole window to "
		 "have run since the read that last saw the stamp change returned (1, "
		 "default); 0 declares on the count alone, as before (TEST ONLY)");
static atomic_t mxfs_dl_hb_decl_held_n = ATOMIC_INIT(0);
module_param_named(dl_hb_decl_held_n, mxfs_dl_hb_decl_held_n.counter, int, 0444);
MODULE_PARM_DESC(dl_hb_decl_held_n,
		 "count-based death declarations the window check held for a later "
		 "pass, since load");

/*
 * A DEATH ON THE COUNT NEEDS A RECORD THAT WAS READ.  A monitor pass whose read
 * of a slot failed (abandoned at the hb_io bound, or the heartbeat I/O worker
 * still busy with the last one) counts as a pass that saw the stamp unchanged,
 * so a node whose OWN reads time out reaches the count on every live peer at
 * once.  The confirm read before the declaration was the only observation left,
 * and every branch that cancels the eviction needs it to have succeeded: one
 * that failed fell through to the death.  In lapq_hsa1 lap 12 (sustained_io at
 * 8/net/mesh/direct) test14's table read was abandoned six passes running, its
 * confirm read of test12's slot met test12's own compare-and-write in flight and
 * was abandoned too, and test12, whose beats were landing every 4.7 s, was
 * declared dead, fenced and shut down
 * (D-HB-MONITOR-DECLARES-A-LIVE-PEER-DEAD-ON-ITS-OWN-TIMED-OUT-READS).
 *
 * With this on, a death declared on the stale count alone also needs its
 * confirm read to have succeeded and shown the same image; a confirm read that
 * failed holds the declaration, count kept, and the next pass decides again.
 * That read and the one that last saw the stamp change bracket the whole window
 * with no beat landing, whatever failed in between, so the declaration rests on
 * two records actually read.  The early paths (a host corosync dropped, a node
 * that announced its authority closed) fire only below the count and carry
 * their own evidence; they are left as they were.  0 lets a failed confirm read
 * fall through to the death, as before (the same-build control).
 */
static int mxfs_dl_hb_confirm_required = 1;
module_param_named(dl_hb_confirm_required, mxfs_dl_hb_confirm_required, int, 0644);
MODULE_PARM_DESC(dl_hb_confirm_required,
		 "a death declared on the stale count needs its confirm read to "
		 "succeed; a failed one holds the declaration to the next pass (1, "
		 "default); 0 declares on a failed confirm read, as before "
		 "(same-build control)");
static atomic_t mxfs_dl_hb_confirm_held_n = ATOMIC_INIT(0);
module_param_named(dl_hb_confirm_held_n, mxfs_dl_hb_confirm_held_n.counter, int, 0444);
MODULE_PARM_DESC(dl_hb_confirm_held_n,
		 "count-based death declarations held because the confirm read "
		 "failed, since load");

/*
 * TEST ONLY (the reproducer of the defect above): while nonzero, the monitor's
 * table read and its death-confirm read on this node return -ETIMEDOUT without
 * issuing a command, which is what an abandoned read returns.  The beat, the
 * identity read and every other read are untouched, so the node goes on
 * renewing its own lease while it can read no peer's record.  Level-triggered:
 * the harness sets and clears it.  dbg_hb_monitor_unread_n counts the reads it
 * failed, so a lap can show the injection ran.
 */
static int mxfs_dbg_hb_monitor_unread;
module_param_named(dbg_hb_monitor_unread, mxfs_dbg_hb_monitor_unread, int, 0644);
MODULE_PARM_DESC(dbg_hb_monitor_unread,
		 "TEST ONLY: while nonzero, the heartbeat monitor's table read and "
		 "death-confirm read fail as timed out, no command issued (0=off)");
static atomic_t mxfs_dbg_hb_monitor_unread_n = ATOMIC_INIT(0);
module_param_named(dbg_hb_monitor_unread_n, mxfs_dbg_hb_monitor_unread_n.counter, int, 0444);
MODULE_PARM_DESC(dbg_hb_monitor_unread_n,
		 "monitor reads failed by dbg_hb_monitor_unread, since load");

/*
 * TEST ONLY (the obligation-freeze proof's positive control,
 * docs/rulings/obligation-freeze-scan-acknowledgment.md): while nonzero, this
 * node's observer installs no OPEN or INVALID case it reads and its monitor
 * passes earn no freeze-acknowledgment credit.  The node behaves as a live peer
 * that has not yet installed a new case: its beats go on landing with a valid
 * count that does not move.  The victim still leaves its membership view
 * (dlm/v5_mount.c v5_obl_view_drop): held in it, the peer kept the custodian's
 * acquire of every AG the peer masters in the settle gate (62 s per attempt,
 * then -EAGAIN), so the control could never free anything there
 * (/mxfs/evidence/20261104T031959Z_oblproof_ofpc1).  Level-triggered: the
 * harness sets and clears it.
 */
static int mxfs_dbg_obl_observe_suppress;
module_param_named(dbg_obl_observe_suppress, mxfs_dbg_obl_observe_suppress,
		   int, 0644);
MODULE_PARM_DESC(dbg_obl_observe_suppress,
		 "TEST ONLY: while nonzero, install no obligation freeze read "
		 "from the heartbeat table and earn no freeze-acknowledgment "
		 "credit (0=off)");

/*
 * The registration scan (mxfs_disklock_set_recov_obl_cb) runs before the
 * mount's first allocation; a slot it could not read may hold an OPEN case
 * whose freeze this mount then never installs until its monitor reads the slot.
 * 1, the default: an unreadable slot is reported INVALID, which freezes the
 * whole filesystem for that slot on this node until a monitor pass reads it.
 * 0 is the measurement control: the slot is skipped, as before.
 */
static int mxfs_dl_obl_reg_failclosed = 1;
module_param_named(dl_obl_reg_failclosed, mxfs_dl_obl_reg_failclosed, int,
		   0644);
MODULE_PARM_DESC(dl_obl_reg_failclosed,
		 "the obligation registration scan freezes the whole filesystem "
		 "for a slot it could not read until a monitor pass reads it (1, "
		 "default); 0 skips the slot (same-build control)");

/*
 * The admission hold's credit (mxfs_disklock_obl_admit_held).  1, the default:
 * while this mount waits in its admission barrier, a monitor pass that began
 * and ended inside the hold earns the freeze acknowledgment it could not earn
 * by installing (no consumer is registered before xfs_mountfs returns), so a
 * custodian's freeze proof does not wait on a mount held by that custodian's
 * case.  0 is the measurement control: the held mount earns nothing, as
 * before.  A joining node loads a fresh module, so it is set on the insmod
 * line.
 */
static int mxfs_dl_obl_admit_credit = 1;
module_param_named(dl_obl_admit_credit, mxfs_dl_obl_admit_credit, int, 0644);
MODULE_PARM_DESC(dl_obl_admit_credit,
		 "a mount held in its admission barrier acknowledges obligation "
		 "freeze scans (1, default); 0 earns nothing while held "
		 "(same-build control)");

/* TEST ONLY: the registration scan treats this slot's read as failed (-1 off). */
static int mxfs_dbg_obl_reg_read_fail_slot = -1;
module_param_named(dbg_obl_reg_read_fail_slot, mxfs_dbg_obl_reg_read_fail_slot,
		   int, 0644);
MODULE_PARM_DESC(dbg_obl_reg_read_fail_slot,
		 "TEST ONLY: the obligation registration scan treats this slot's "
		 "read as failed (-1=off)");

/*
 * (D-NONCUSTODIAN-MASTER-KEEPS-VICTIM-LEDGER-EX-SO-OPEN-CASE-AG-NEVER-GRANTED)
 * The settled-owner oracle answers settled for an incarnation whose slice is
 * replayed with an OPEN obligation case (hb_replayed_obligation_open).  A
 * survivor that is not the custodian otherwise keeps the dead node's ledger
 * holders until the slot's recovery completes, and the custodian cannot
 * complete the case without the EX of the case's AGs those holders block.
 * 0 = 'present' until the recovery completes, as before: the same-build
 * control.
 */
static int mxfs_dl_settle_obl_open = 1;
module_param_named(dl_settle_obl_open, mxfs_dl_settle_obl_open, int, 0644);
MODULE_PARM_DESC(dl_settle_obl_open,
		 "a dead incarnation whose slice is replayed with an OPEN obligation "
		 "case is a settled ledger holder (1, default); 0 = held until its "
		 "recovery completes (same-build control)");

/*
 * (D-DEAD-SLOT-REMONITORED-FROM-STALE-RECORD-BLOCKS-BOOTSTRAP-TAKEOVER)
 * The monitor's auto-monitor passes over a slot this node declared dead while
 * the slot still shows that occupant's unchanged ACTIVE image (the node,
 * incarnation and stamp the death was declared on; hb_dead_image_unchanged).
 * Re-armed from it, the slot read "monitored, not live, recovery not
 * resolved" for the whole of the victim's recovery, so this node refused the
 * bootstrap role and no survivor could take over a page the dead node owned.
 * 0 re-arms it, as before: the same-build control.
 */
/*
 * (D-2TCP-BOTH-NODES-SELF-FENCE-ON-LEASE-EXPIRY-WHEN-HB-IO-HELD-11S-UNDER-STORM,
 * D-2TCP-IDLE-MOUNTS-WITHDRAW-ON-ISCSI-SESSION-RESET; design review
 * /mxfs/evidence/design_review_lease_close_1128.txt, conditions L1-L3)
 * A death declared on the stale count is decided by the record a confirm read
 * returned.  With this set, the fence intent for that death refuses when the
 * victim's record shows the same incarnation with a stamp that moved since
 * that read: the victim beat again, nothing irreversible has happened (the
 * intent is the first durable step of a death), and the death is abandoned.
 * Because the victim's beat and the intent are both compare-and-writes of the
 * one record, exactly one of them lands first: a beat that lands first makes
 * the intent miscompare and every re-drive then finds the moved stamp; an
 * intent that lands first makes the beat miscompare and the victim fence
 * itself.  The TCP death path drops the stamp: it fences a node that is still
 * beating on disk, on purpose.  1 (default); 0: the intent is laid on a fresh
 * read as before, the control.
 */
/*
 * (same records, design review condition L8 and the broadened B(1)) The
 * observer's own storage decides what its samples of a peer mean.  A read of
 * the peer's record that failed showed nothing, and while this node's own
 * beats are not landing (none for more than two intervals) the peer's stamp
 * standing still says nothing either: in a stall the whole cluster shares, the
 * first read after it would otherwise declare a peer that was as stalled as
 * this node.  With this set a failed read is no sample, no death is declared
 * in such a gap, and when this node's beats land again every peer's window
 * starts over (P-HB-OBSERVER-GAP / -END).  A peer that really died in the gap
 * is declared one window later.  1 (default); 0: as before, the control.
 */
static int mxfs_dl_observer_valid = 1;
module_param_named(dl_observer_valid, mxfs_dl_observer_valid, int, 0444);
MODULE_PARM_DESC(dl_observer_valid,
		 "1 (default): a failed read of a peer's record is no sample, no death is "
		 "declared while this node's own beats are not landing, and every peer's "
		 "window restarts when they land again; 0: as before (the control)");

static int mxfs_dl_death_cas_confirm = 1;
module_param_named(dl_death_cas_confirm, mxfs_dl_death_cas_confirm, int, 0444);
MODULE_PARM_DESC(dl_death_cas_confirm,
		 "1 (default): a fence intent for a death declared on the stale count is "
		 "refused, and the death abandoned, when the victim's record stamp moved "
		 "since the confirm read that decided it; 0: intent on a fresh read, as "
		 "before (the control)");

/*
 * dl_fence_horizon (same records, review of the deep-suspension change, finding
 * 2): the prover does not seal a fence, the step that authorises replay
 * (stage FENCED), until the victim's own trust in what it read has run out by
 * this node's clock.  The victim trusts its reads to anchor + its window less
 * the clock allowance (mxfs_authority_read_trusted), and its anchor is the
 * issue of its last LANDED beat; that beat landed no later than the first read
 * here that saw its stamp.  So the horizon is that read plus the window: the
 * confirm read's first sight of the stamp (death_conf_seen_ms) on a death
 * decided on the count, else the moment the intent landed (a TCP death, a
 * member gone, a peer with dl_death_cas_confirm=0, which all lay the intent on
 * a fresh read and so can find a victim that beat a moment earlier, under
 * dl_auth_deep_suspend one just readmitted).  On the count the horizon has
 * passed long before the seal, so it costs nothing there; on a fresh read it
 * holds the seal to at most one window after the intent, while the manifest is
 * collected.  1 (default): on.  0: seal as soon as the manifest is (the
 * control).
 */
static int mxfs_dl_fence_horizon = 1;
module_param_named(dl_fence_horizon, mxfs_dl_fence_horizon, int, 0444);
/*
 * dl_fence_horizon_unstarted: the horizon wait ends early on a stopped
 * heartbeat (an unmount: the seal is re-driven by whoever owns the attempt
 * next).  A bootstrap takeover seals from the mount path BEFORE this node's
 * heartbeat has started, so "not running" there is not an unmount, and ending
 * the wait at once returned -EINTR from the seal within microseconds; the
 * takeover read the unsealed fence as unproven and refused the mount
 * (D-DRBD-TAKEOVER-SELF-REFUSED-WHILE-FENCE-HORIZON-WAIT-PENDS-THE-SEAL).
 * 1 (default): only a heartbeat that was running when the wait began and has
 * stopped since ends it (a fatal signal still does, always).  0: any stopped
 * heartbeat ends it (the control).
 */
static int mxfs_dl_fence_horizon_unstarted = 1;
/*
 * dl_fence_horizon_stopped: the horizon is the time a victim that is cut off
 * from the LUN but still RUNNING may go on trusting what it read.  Some
 * certificates prove more than the cut: the victim is not running at all.
 * DRBD_STONITH_WITNESSED_V1 certifies the peer powered off and held off (and,
 * on a two-host pair, any other incarnation is an earlier boot of this host);
 * SELF_SUCCESSION_DONE and BOOT_SUCCESSION_ABSENT certify the victim is an
 * earlier boot of a host now running a later one.  A stopped victim trusts
 * nothing, so its seal does not wait.  Measured on the DRBD pair: a bootstrap
 * after a pair outage watched both victims' records frozen for 62 s, then
 * waited 61 s more per victim, one after the other, before replay (the release
 * verification's takeover step ran out its hold budget on it).  Every other
 * kind -- the PR preempts, a replica excluded or demoted, manual, quorum,
 * vCenter -- waits its horizon as before.  1 (default): on.  0: every kind
 * waits (the control).
 */
static int mxfs_dl_fence_horizon_stopped = 1;
module_param_named(dl_fence_horizon_stopped, mxfs_dl_fence_horizon_stopped,
		   int, 0644);
MODULE_PARM_DESC(dl_fence_horizon_stopped,
		 "1 (default): a fence whose certificate proves the victim is not "
		 "running (DRBD STONITH witnessed, a later boot of its host) seals "
		 "without the horizon wait; 0: every fence kind waits (the control)");
module_param_named(dl_fence_horizon_unstarted, mxfs_dl_fence_horizon_unstarted,
		   int, 0644);
MODULE_PARM_DESC(dl_fence_horizon_unstarted,
		 "1 (default): the fence-horizon wait ends early only when a heartbeat "
		 "that was running at its start has stopped, so a bootstrap seal made "
		 "before the heartbeat starts waits its horizon out; 0: any stopped "
		 "heartbeat ends it (the control)");
MODULE_PARM_DESC(dl_fence_horizon,
		 "1 (default): a fence is sealed (replay authorised) only once the "
		 "victim's read trust has run out by this node's clock, counted from the "
		 "first read here that saw the stamp the intent expected; 0: seal at "
		 "once (the control)");
static atomic_t mxfs_dl_fence_horizon_wait_n = ATOMIC_INIT(0);
module_param_named(dl_fence_horizon_wait_n, mxfs_dl_fence_horizon_wait_n.counter,
		   int, 0444);
MODULE_PARM_DESC(dl_fence_horizon_wait_n,
		 "fence seals that waited for the victim's read-trust horizon");
static atomic_t mxfs_dl_fence_horizon_max_ms = ATOMIC_INIT(0);
module_param_named(dl_fence_horizon_max_ms, mxfs_dl_fence_horizon_max_ms.counter,
		   int, 0444);
MODULE_PARM_DESC(dl_fence_horizon_max_ms,
		 "the longest such wait, ms");

/*
 * (same records, design review shape C, the victim side: conditions L4 and L7)
 * A storage stall every node shares used to close every node's authority at
 * revalidate_by_ms, and every filesystem shut down with no peer declared dead.
 * With this set a SCSI attachment's suspended authority does not close there:
 * it stays SUSPENDED (deep), nothing is admitted and nothing read past the
 * point is trusted, and the heartbeat goes on beating.  The first beat whose
 * compare-and-write of this node's own record lands readmits the same
 * incarnation, whenever it lands.  That is sound because a peer's death of
 * this node commits by a compare-and-write of the same record, expecting the
 * image its deciding confirm read saw (dl_death_cas_confirm): the target
 * orders the two, so either this node's beat lands first and the peer's
 * intent miscompares and the death is abandoned, or the intent lands first
 * and this node's beat miscompares and it fences itself (-EPERM) before it
 * admits anything.  It therefore takes effect only with dl_death_cas_confirm
 * and dl_observer_valid set as well (every node of a cluster loads the same
 * switches); without them the authority closes as before.  A beat landing
 * past revalidate_by_ms proves nothing about the peers' declarations, only
 * that none of them committed, and that is what readmission needs.
 * dl_auth_deep_cap_ms > 0 closes after that long past revalidate_by_ms
 * (availability policy, not safety); 0, the default, waits as native XFS
 * waits on its storage.  1 (default); 0: close at revalidate_by_ms (the control).
 */
static int mxfs_dl_auth_deep_suspend = 1;
module_param_named(dl_auth_deep_suspend, mxfs_dl_auth_deep_suspend, int, 0644);
MODULE_PARM_DESC(dl_auth_deep_suspend,
		 "1 (default): a suspended SCSI authority stays suspended past "
		 "revalidate_by and the next landed beat readmits it (needs "
		 "dl_death_cas_confirm and dl_observer_valid); 0: it closes there (the "
		 "control)");
static unsigned int mxfs_dl_auth_deep_cap_ms;
module_param_named(dl_auth_deep_cap_ms, mxfs_dl_auth_deep_cap_ms, uint, 0644);
MODULE_PARM_DESC(dl_auth_deep_cap_ms,
		 "with dl_auth_deep_suspend, close a suspension this many ms past "
		 "revalidate_by; 0 (default): no cap");
/*
 * (same records, condition L7, its own switch so its hazard can be shown)
 * Under dl_auth_deep_suspend a peer may win the race and replay this node's
 * slice while this node is still suspended, and loads through resident
 * MAP_SHARED mappings ask no gate.  With this set, the suspension's start (the
 * lease deadline, a reserve's worth of time before any peer may declare) asks
 * the mount to zap every file mapping, and faults wait at the gate until the
 * authority is readmitted or closed instead of mapping cached folios.  Only
 * consulted with dl_auth_deep_suspend in effect.  0: no zap (the control).
 */
static int mxfs_dl_auth_suspend_readstop = 1;
module_param_named(dl_auth_suspend_readstop, mxfs_dl_auth_suspend_readstop, int, 0644);
MODULE_PARM_DESC(dl_auth_suspend_readstop,
		 "with dl_auth_deep_suspend, a suspension zaps the mount's file mappings "
		 "and holds faults until readmission (1, default); 0: no zap (the control)");
/*
 * (same records, the third review of the deep-suspension change, finding M1)
 * A beat landing past revalidate_by_ms readmits on the peers' STALL_RIDE as
 * last read, before a stall in which this node read nothing; a peer that
 * mounted in the stall with another build or the horizon off is not in that
 * answer.  With this set the readmission waits for a monitor pass begun after
 * the landing that read every slot: every peer advertising the bit admits, one
 * that does not closes.  0: readmit on the landing (the control).
 */
static int mxfs_dl_auth_ride_verify = 1;
module_param_named(dl_auth_ride_verify, mxfs_dl_auth_ride_verify, int, 0644);
MODULE_PARM_DESC(dl_auth_ride_verify,
		 "with dl_auth_deep_suspend, a beat landing past revalidate_by readmits "
		 "only after a full monitor pass since finds every peer advertising "
		 "STALL_RIDE (1, default); 0: readmit on the landing (the control)");
static atomic_t mxfs_dl_auth_deep_n = ATOMIC_INIT(0);
module_param_named(dl_auth_deep_n, mxfs_dl_auth_deep_n.counter, int, 0444);
MODULE_PARM_DESC(dl_auth_deep_n,
		 "suspensions that passed revalidate_by without closing (dl_auth_deep_suspend)");
static atomic_t mxfs_dl_auth_deep_resumed_n = ATOMIC_INIT(0);
module_param_named(dl_auth_deep_resumed_n, mxfs_dl_auth_deep_resumed_n.counter, int, 0444);
MODULE_PARM_DESC(dl_auth_deep_resumed_n,
		 "deep suspensions a landed beat readmitted (dl_auth_deep_suspend)");

static int mxfs_dl_automon_dead_skip = 1;
module_param_named(dl_automon_dead_skip, mxfs_dl_automon_dead_skip, int, 0644);
MODULE_PARM_DESC(dl_automon_dead_skip,
		 "the heartbeat monitor does not re-arm a slot declared dead from its "
		 "occupant's unchanged image (1, default); 0 re-arms it (same-build "
		 "control)");

/*
 * (D-FENCE-TAKEOVER-LIFTS-BLOCKED-VERDICT-NEW-PROVER-NEVER-REDECLARES)
 * A fencing-attempt takeover keeps the dead prover's durable RECOVERY_BLOCKED
 * verdict (MXFS_RECOV_F_FENCE_BLOCKED) and the new prover adopts it as its own
 * (dlm/v5_mount.c, v5_fence_block_adopt); only the certify that proves the
 * victim excluded clears it.  0 clears it at the takeover and adopts nothing,
 * as before: the same-build control.  Read by v5_mount.c as well.
 */
int mxfs_dl_tko_keep_blocked = 1;
module_param_named(dl_tko_keep_blocked, mxfs_dl_tko_keep_blocked, int, 0644);
MODULE_PARM_DESC(dl_tko_keep_blocked,
		 "a fencing-attempt takeover keeps the dead prover's blocked verdict "
		 "and the new prover adopts it (1, default); 0 clears it at the "
		 "takeover (same-build control)");
/*
 * A fencing-attempt takeover (mxfs_disklock_recovery_fence_takeover) skips its
 * MXFS_RECOV_ABANDON_MS observation of an unchanged descriptor.  Its one caller
 * (dlm/v5_mount.c, the claim path) reaches it only after judging the holder's
 * incarnation REVOKED, and every REVOKED verdict is a proof that incarnation
 * can never write again (a certified fence, its slot zeroed or released, a
 * later claim of our own, a durable certificate in its slot), so six seconds
 * of no change adds nothing to it; a third survivor's concurrent takeover is
 * settled by the compare-and-write either way.  Measured: in the second of two
 * deaths in a row the interval was 6.3 s of the survivors' 34.4 s stall after
 * that death (lapq_pds2b4 lap 2, 4/net/mesh/direct).  1 (default): no
 * interval; 0: the interval, as before (the same-build control).
 */
int mxfs_dl_tko_proven_nowait = 1;
module_param_named(dl_tko_proven_nowait, mxfs_dl_tko_proven_nowait, int, 0644);
MODULE_PARM_DESC(dl_tko_proven_nowait,
		 "1 (default): a fencing-attempt takeover of a holder proved revoked "
		 "skips the 6 s abandonment interval; 0: waits it, as before (control)");

/* D-AUTH-GATE-REFUSES-A-WRITE-WHEN-THE-LEASE-RESUMES-BETWEEN-ITS-TWO-STATE-READS:
 * the write gate decides from one verdict (disklock.h, mxfs_authority_check). */
int mxfs_auth_gate_one_read = 1;
module_param_named(auth_gate_one_read, mxfs_auth_gate_one_read, int, 0644);
MODULE_PARM_DESC(auth_gate_one_read,
		 "the write gate and its wait decide admit/wait/refuse from one "
		 "evaluation of the lease (1, default); 0 reads the state a second "
		 "time to tell a suspension from a close, the pre-fix decision "
		 "(same-build control)");

/*
 * D-AUTH-GATE-SUSPENDS-A-LEASE-A-RACING-BEAT-JUST-RENEWED-UNTIL-THE-NEXT-BEAT.
 * The gate reads the deadline without wait_lock and suspends by compare-and-
 * swap; a renewal under wait_lock reads the state, then extends the deadline.
 * A gate that read the deadline before the renewal wrote it can suspend a
 * lease whose deadline now lies ahead, and nothing readmits it until the next
 * beat.  With auth_suspend_recheck=1 each side looks again after its own
 * write, behind a full barrier: the gate re-reads the deadline after its
 * winning compare-and-swap and reverts the suspension if the deadline lies
 * ahead; the renewal re-reads the state after writing the deadline and
 * readmits a suspension it finds.  One of the two always sees the other.  0 is
 * the same-build control.  auth_suspend_stale_n counts the suspensions whose
 * deadline, re-read just after the winning compare-and-swap, lay ahead
 * (P290-AUTH-SUSPENDED-STALE), in either arm.
 */
static int mxfs_auth_suspend_recheck = 1;
module_param_named(auth_suspend_recheck, mxfs_auth_suspend_recheck, int, 0644);
MODULE_PARM_DESC(auth_suspend_recheck,
		 "after suspending a lease the gate re-reads the deadline and "
		 "reverts the suspension if a racing renewal moved it ahead, and the "
		 "renewal re-reads the state after writing the deadline (1, "
		 "default); 0 = neither looks again (same-build control)");
static atomic_t mxfs_auth_suspend_stale_n = ATOMIC_INIT(0);
module_param_named(auth_suspend_stale_n, mxfs_auth_suspend_stale_n.counter,
		   int, 0444);
MODULE_PARM_DESC(auth_suspend_stale_n,
		 "suspensions whose deadline, re-read just after the winning "
		 "compare-and-swap, lay ahead of now (P290-AUTH-SUSPENDED-STALE)");
/*
 * TEST: hold the next gate caller that found the lease past its deadline,
 * between its read of the deadline and its suspending compare-and-swap, until
 * the deadline moves (a beat renewed it) or this many ms pass.  Only a caller
 * that may sleep is held (1 ms slices).  It makes the race certain: the caller
 * then suspends a lease the renewal has just extended.  One-shot (the caller
 * that takes it clears it); P290-AUTH-SUSPEND-GAP / -GAP-END.  0 = off.
 */
static int mxfs_dbg_auth_suspend_gap_ms;
module_param_named(dbg_auth_suspend_gap_ms, mxfs_dbg_auth_suspend_gap_ms,
		   int, 0644);
MODULE_PARM_DESC(dbg_auth_suspend_gap_ms,
		 "TEST: hold the next gate caller that found the lease expired "
		 "between its deadline read and its suspend, until a renewal moves "
		 "the deadline or N ms pass (one-shot, 0=off)");
/*
 * D-AUTHORITY-CLOSE-LOST-WHEN-A-SUSPENSION-IS-READMITTED-BETWEEN-ITS-THREE-
 * SWAPS.  mxfs_authority_close closed with three compare-and-swaps in a row
 * (NOT_ADMITTED, ADMITTED, SUSPENDED -> CLOSED) and no lock; a readmission
 * between the second and the third (the bounded renewal, or the gate's stale-
 * suspension revert) made every one miss, and the close was silently lost.
 * With auth_close_loop=1 the close re-reads the state and swaps from what it
 * read until the state is CLOSED.  0 is the three-swap close, the same-build
 * control; a three-swap close that misses logs P290-AUTH-CLOSE-LOST.
 */
static int mxfs_auth_close_loop = 1;
module_param_named(auth_close_loop, mxfs_auth_close_loop, int, 0644);
MODULE_PARM_DESC(auth_close_loop,
		 "closing the authority re-reads the state and swaps from it until "
		 "the state is CLOSED (1, default); 0 = three fixed compare-and-swaps "
		 "that a readmission between them makes all miss (same-build control)");
/*
 * TEST: the next gate evaluation that answers SUSPENDED requests a close of
 * this node's authority itself, and that close is held between reading the
 * state SUSPENDED and its swap, until the state leaves SUSPENDED (a beat
 * readmits it) or this many ms pass: the readmission lands inside the close
 * every time.  Only a caller that may sleep takes it (1 ms slices).  One-shot;
 * P290-AUTH-CLOSE-RACE / -CLOSE-GAP / -CLOSE-GAP-END.  0 = off.
 */
static int mxfs_dbg_auth_close_race_ms;
module_param_named(dbg_auth_close_race_ms, mxfs_dbg_auth_close_race_ms, int,
		   0644);
MODULE_PARM_DESC(dbg_auth_close_race_ms,
		 "TEST: the next gate evaluation that finds the lease suspended "
		 "closes the authority, holding the close between its SUSPENDED read "
		 "and its swap until the lease leaves SUSPENDED or N ms pass "
		 "(one-shot, 0=off)");
#else
static int mxfs_dl_peer_window = 1;
static int mxfs_dl_validate_lockrec;
static int mxfs_dl_purge_record_scan;
static int mxfs_dl_hb_beat_thread;
static int mxfs_dl_retire_auth_recheck = 1;
static int mxfs_dl_withdraw_cached;
static int mxfs_rman_seal_lean;
static int mxfs_dl_hb_table_read = 1;
static int mxfs_dl_hb_slot_reads = 1;
static atomic_t mxfs_dl_hb_slot_reads_n;
static atomic_t mxfs_dl_hb_io_workers_n;
static int mxfs_dl_sweep_table_unlocked = 1;
static atomic_t mxfs_dl_sweep_table_reads_n;
static int mxfs_dl_sweep_slot_reads;
static atomic_t mxfs_dl_sweep_slot_reads_n;
static int mxfs_dl_admit_sweep_table_read = 1;
static atomic_t mxfs_dl_admit_sweep_n;
static int mxfs_dl_relinquish_read_threads = 32;
static int mxfs_dl_prelude_table_read = 1;
static int mxfs_dl_claim_table_read = 1;
static int mxfs_dl_gate_table_read = 1;
static atomic_t mxfs_dl_hbscan_n;
static int mxfs_dl_hb_read_anchored_sleep = 0;
static atomic_t mxfs_dl_hb_sleep_shortened_n;
static atomic_t mxfs_dl_hb_issue_gap_max_ms;
static int mxfs_dl_hb_nap_deadline_clamp;
static unsigned int mxfs_dl_hb_nap_clamp_safety_ms = 1500;
static unsigned int mxfs_dl_hb_nap_clamp_min_ms = 250;
static atomic_t mxfs_dl_hb_nap_clamped_n;
static atomic_t mxfs_dl_hb_nap_clamp_floor_n;
static atomic_t mxfs_dl_hb_mon_pass_max_ms;
static atomic_t mxfs_dl_hb_monslow_n;
static atomic_t mxfs_dl_hb_mon_stuck_n;
static atomic_t mxfs_dl_hb_mon_overrenew_n;
static atomic_t mxfs_dl_hb_ownlock_slow_n;
static atomic_t mxfs_dl_hb_mon_auth_stop_n;
static atomic_t mxfs_dl_hb_retire_auth_stop_n;
static atomic_t mxfs_dl_ctxlock_noio_reads_n;
static int mxfs_dl_hb_decl_window_gate = 1;
static atomic_t mxfs_dl_hb_decl_held_n;
static int mxfs_dl_hb_confirm_required = 1;
static atomic_t mxfs_dl_hb_confirm_held_n;
static int mxfs_dbg_hb_monitor_unread;	/* user-mode: never armed */
static atomic_t mxfs_dbg_hb_monitor_unread_n;
#define dl_instr_on() (0)
#define dl_inject_take(k) (false)
static int mxfs_dl_auth_suspend = 1;
static unsigned int mxfs_hb_io_bound_ms = MXFS_DISKLOCK_HB_INTERVAL_MS;
static int mxfs_dl_inject_hb_pause_ms;	/* user-mode: never armed */
static int mxfs_dl_inject_ctxlock_hold_ms;	/* user-mode: never armed */
static int mxfs_dl_inject_hb_mon_pause_ms;	/* user-mode: never armed */
static int mxfs_dbg_hb_skip_auth_check;	/* user-mode: never armed */
static int mxfs_dbg_hb_completion_delay_ms;	/* user-mode: never armed */
static int mxfs_dl_fence_cert_kind_inject;	/* user-mode: never armed */
static int mxfs_dbg_obl_observe_suppress;	/* user-mode: never armed */
static int mxfs_dl_obl_reg_failclosed = 1;
static int mxfs_dl_obl_admit_credit = 1;
static int mxfs_dbg_obl_reg_read_fail_slot = -1;	/* user-mode: never armed */
static int mxfs_dl_settle_obl_open = 1;
static int mxfs_dl_observer_valid = 1;
static int mxfs_dl_death_cas_confirm = 1;
static int mxfs_dl_fence_horizon = 1;
static int mxfs_dl_fence_horizon_unstarted = 1;
static int mxfs_dl_fence_horizon_stopped = 1;
static atomic_t mxfs_dl_fence_horizon_wait_n;
static atomic_t mxfs_dl_fence_horizon_max_ms;
static int mxfs_dl_auth_deep_suspend = 1;
static unsigned int mxfs_dl_auth_deep_cap_ms;
static int mxfs_dl_auth_suspend_readstop = 1;
static int mxfs_dl_auth_ride_verify = 1;
static atomic_t mxfs_dl_auth_deep_n;
static atomic_t mxfs_dl_auth_deep_resumed_n;
static int mxfs_dl_automon_dead_skip = 1;
int mxfs_dl_tko_keep_blocked = 1;
int mxfs_dl_tko_proven_nowait = 1;
int mxfs_auth_gate_one_read = 1;
static int mxfs_auth_suspend_recheck = 1;
static atomic_t mxfs_auth_suspend_stale_n;
static int mxfs_dbg_auth_suspend_gap_ms;	/* user-mode: never armed */
static int mxfs_auth_close_loop = 1;
static int mxfs_dbg_auth_close_race_ms;	/* user-mode: never armed */
#endif

/*
 * ctx->lock, taken and given back with its holder named (disklock.h, lock_fn):
 * the heartbeat watchdog prints the holder when the heartbeat thread waits on
 * it, and a hold of MXFS_CTXLOCK_LONG_MS or more is logged at its release with
 * the place it was taken.  hb_pid is the heartbeat thread's: with
 * dl_hb_beat_thread that thread is the MONITOR, and the beat (its own thread)
 * never takes ctx->lock, so every wait counted here is the monitor's.  The
 * monitor's current wait is published (hb_mon_lockwait_since_ms) for the beat's
 * P-HB-MON-STUCK line, which names the holder it is stuck behind.
 */
#define MXFS_CTXLOCK_LONG_MS	2000

static void dl_ctx_lock_at(struct mxfs_disklock_ctx *ctx, const char *fn,
			   int line)
{
	bool hb_self = mxfs_pal_current_pid() == ctx->hb_pid;

	if (hb_self && ctx->hb_pid && ctx->beat_split) {
		WRITE_ONCE(ctx->hb_mon_lockwait_since_ms, mxfs_pal_time_ms());
		if (!ctx->hb_mon_active) {
			mxfs_pal_mutex_lock(ctx->lock);
			WRITE_ONCE(ctx->hb_mon_lockwait_since_ms, 0);
			goto taken;
		}
	}
	if (ctx->hb_mon_active && hb_self) {
		uint64_t t = mxfs_pal_time_ms(), w;
		const char *hfn;
		int hline;

		mxfs_pal_mutex_lock(ctx->lock);
		WRITE_ONCE(ctx->hb_mon_lockwait_since_ms, 0);
		/* the last holder, still named until this take overwrites it: the
		 * one this wait ended behind (read at the start of the wait, the
		 * name was the previous taker's, before a queued waiter had set
		 * its own) */
		hfn = ctx->lock_fn;
		hline = ctx->lock_line;
		w = mxfs_pal_time_ms() - t;
		ctx->hb_mon_lockwait_ms += w;
		if (w) {
			ctx->hb_mon_lockwaits++;
			if (w > ctx->hb_mon_lockwait_max_ms) {
				ctx->hb_mon_lockwait_max_ms = w;
				ctx->hb_mon_lockwait_fn = hfn;
				ctx->hb_mon_lockwait_line = hline;
			}
		}
	} else {
		mxfs_pal_mutex_lock(ctx->lock);
	}
taken:
	ctx->lock_fn = fn;
	ctx->lock_line = line;
	ctx->lock_pid = mxfs_pal_current_pid();
	ctx->lock_ms = mxfs_pal_time_ms();
	/* BEAT-SPLIT-2 (C2b): the monitor got the lock, so the wait it was in
	 * ended and its step stamp moves (see hb_mon_bound) */
	if (hb_self && ctx->hb_pid && ctx->beat_split)
		WRITE_ONCE(ctx->hb_mon_progress_ms, ctx->lock_ms);
}

static void dl_ctx_unlock_at(struct mxfs_disklock_ctx *ctx, const char *fn,
			     int line)
{
	uint64_t t = ctx->lock_ms;
	uint64_t held = t ? mxfs_pal_time_ms() - t : 0;
	const char *took_fn = ctx->lock_fn;
	int took_line = ctx->lock_line;

	ctx->lock_ms = 0;
	mxfs_pal_mutex_unlock(ctx->lock);
	if (held >= MXFS_CTXLOCK_LONG_MS) {
		static int logged;

		if (logged < 200) {
			logged++;
			mxfs_pal_log(MXFS_LOG_WARN,
				     "mxfs: P-DL-CTXLOCK-LONG node %u slot %d "
				     "held_ms=%llu taken=%s:%d released=%s:%d "
				     "pid=%d split=%d -- the disklock context lock "
				     "was held this long; %s",
				     ctx->local_node, ctx->local_slot,
				     (unsigned long long)held,
				     took_fn ? took_fn : "?", took_line, fn, line,
				     mxfs_pal_current_pid(), ctx->beat_split,
				     ctx->beat_split ?
				     "the heartbeat monitor waited on it if it needed "
				     "it meanwhile (the beat, on its own thread, does "
				     "not take it)" :
				     "a beat due meanwhile waited on it");
		}
	}
}

#define dl_ctx_lock(ctx)	dl_ctx_lock_at((ctx), __func__, __LINE__)
#define dl_ctx_unlock(ctx)	dl_ctx_unlock_at((ctx), __func__, __LINE__)

/*
 * BEAT-SPLIT-2 (C2a): NO CONTEXT-LOCK HOLDER WAITS ON A READ.  The review of the
 * beat split found the defect it was opened for still present: ctx->lock held
 * across seconds of disk I/O (lapq_ewf1 lap 2: mxfs_disklock_recovery_read_outcome
 * held it ~5 s across one read on the contended LUN).  The beat no longer waits
 * on that lock, but the monitor does, and a holder in a device-queue wait delays
 * the monitor's pass by the whole wait.
 *
 * DL_READ_NOLOCK(ctx, stmt) runs stmt, a read into a buffer the caller owns,
 * under ctx->lock with dl_hb_beat_thread off (exactly the old code) and without
 * it with the switch on (ctx->beat_split).  It is used only where the lock was
 * held around that read and nothing else, so the transformation changes nothing
 * a caller can observe:
 *   - the read touches no context field (the PAL read, or the heartbeat I/O
 *     pool, which has its own lock), so the lock protected no state across it;
 *   - the caller evaluated the copy after giving the lock back, so a local
 *     write to the same record could already land between the read and the
 *     evaluation; the lock only kept a local write from being CONCURRENT with
 *     the read, and every record is one 512-byte sector that a local writer
 *     changes only by a single-sector compare-and-write, which the target
 *     executes atomically, so a concurrent read returns either the image before
 *     that write or the one after it, the same two images the serialized order
 *     could return.  Multi-record reads (the heartbeat table, a batch of lock
 *     slots) are many such sectors, each judged on its own, as the unlocked
 *     table read already is (mxfs_dl_sweep_table_unlocked).
 * The holds that pair I/O with context state (a compare-and-write whose
 * compare image or outcome is context state, a read followed under the same
 * hold by an update) are not changed here; the audit and its answer for each
 * are in CHANGELOG 'BEAT-SPLIT-2'.  The beat_split snapshot is taken once, so
 * the lock and unlock always pair.  Counted: dl_ctxlock_noio_reads_n.
 *
 * A read taken out from under the lock that runs MXFS_CTXLOCK_LONG_MS or more
 * prints P-DL-NOLOCK-READ-LONG, naming the site as P-DL-CTXLOCK-LONG names a
 * holder: it is the hold the lock no longer makes, so a lap still sees the
 * contended-LUN exposure that used to show as a long holder.
 */
static void dl_read_nolock_note(const struct mxfs_disklock_ctx *ctx,
				uint64_t t0, const char *fn, int line)
{
	static int logged;
	uint64_t ms = mxfs_pal_time_ms() - t0;

	if (ms < MXFS_CTXLOCK_LONG_MS || logged >= 200)
		return;
	logged++;
	mxfs_pal_log(MXFS_LOG_WARN,
		     "mxfs: P-DL-NOLOCK-READ-LONG node %u slot %d read_ms=%llu "
		     "at=%s:%d pid=%d -- a read (or recov_cas_durable's exact-"
		     "image compare-and-write) made without the disklock context "
		     "lock (dl_hb_beat_thread=1) took this long; with the switch "
		     "off it held the lock for it",
		     ctx->local_node, ctx->local_slot, (unsigned long long)ms,
		     fn, line, mxfs_pal_current_pid());
}

#define DL_READ_NOLOCK(ctx, stmt)					\
	do {								\
		bool dl_rd_locked = !READ_ONCE((ctx)->beat_split);	\
		uint64_t dl_rd_t0 = 0;					\
									\
		if (dl_rd_locked) {					\
			dl_ctx_lock(ctx);				\
		} else {						\
			(void)atomic_inc_return(			\
				&mxfs_dl_ctxlock_noio_reads_n);		\
			dl_rd_t0 = mxfs_pal_time_ms();			\
		}							\
		stmt;							\
		if (dl_rd_locked)					\
			dl_ctx_unlock(ctx);				\
		else							\
			dl_read_nolock_note((ctx), dl_rd_t0, __func__,	\
					    __LINE__);			\
	} while (0)

/*
 * dl_hb_beat_thread: the own-record lock.  A writer of this node's own record or
 * of hb_img takes it around that write when the beat runs on its own thread
 * (ctx->beat_split), after ctx->lock if it holds that.  Returns whether it was
 * taken, for the matching unlock: beat_split cannot change under a writer (it is
 * written only while no heartbeat thread runs), but the pair stays correct even
 * if it did.
 */
static bool dl_own_lock(struct mxfs_disklock_ctx *ctx)
{
	if (!ctx->hb_own_lock || !READ_ONCE(ctx->beat_split))
		return false;
	mxfs_pal_mutex_lock(ctx->hb_own_lock);
	return true;
}

static void dl_own_unlock(struct mxfs_disklock_ctx *ctx, bool taken)
{
	if (taken)
		mxfs_pal_mutex_unlock(ctx->hb_own_lock);
}

/*
 * ROOT FIX of the 32/caw budget-timeout family
 * (cache_coherency / crash_consistency / dir_reuse verify convoys) — instrumented
 * PROVEN chain: the heartbeat monitor scan reads peer HB sectors with a
 * PLAIN, CACHEABLE read (see the note at the dead-detect confirm —
 * only DEAD detection got the FUA re-check).  Under storm load the block
 * layer / SCST per-initiator cache returns STALE heartbeat sectors, so a
 * peer's evict-ring head_seq is observed JUMPING BACKWARD (stale) and then
 * forward again (fresh).  The old consume condition (`h != last_evict_seq`)
 * fired on BOTH directions: a backward jump wrap-clamped (h - pos > c) into
 * replaying up to the full 28-entry ring of ALREADY-CONSUMED DIR_MODIFY /
 * INODE_FREE entries, and the following fresh read replayed the overlap
 * again.  Each replayed DIR_MODIFY bumps i_dlm_dir_gen and arms
 * MXFS_IF_DIR_RELOAD on every node caching the dir ("gen-bump is
 * idempotent" is FALSE for the counter) — measured live at 32/caw: during
 * the PURE-READ rename_visibility verify, test20's hot-dir dir_gen advanced
 * 197->859 (~6/s) with ZERO writers anywhere, 689 reload_inode calls ALL
 * with identical dinode fields, P138-WAIT mode=5 (EX) = 0 cluster-wide —
 * i.e. the entire per-op release+reacquire+reload+block-re-read convoy
 * (~0.25s/op, 1920 ops -> 470s wall vs 300s budget) was manufactured by
 * stale-HB ring replay, not by any real coherency traffic.
 *
 * Fix: consume the ring MONOTONICALLY — only when head_seq is genuinely
 * AHEAD of our cursor in wrap-safe int32 distance; never move the cursor
 * backward; a backward/behind observation is a stale read and is skipped
 * (counted + logged).  Peer reboot (head_seq restart) re-baselines via
 * evict_seen=false at fire_dead.  A/B: evict_ring_monotonic=0 restores the
 * old any-difference behavior.
 */
int mxfs_evict_ring_monotonic = 1;

/* Compile-time size verification */
_Static_assert(sizeof(struct mxfs_disklock_record) == 512,
	       "disklock record must be exactly 512 bytes");
_Static_assert(sizeof(struct mxfs_disklock_heartbeat) == 512,
	       "disklock heartbeat must be exactly 512 bytes");

/* FNV-1a 32-bit hash over a resource ID */
static uint32_t resource_hash(const struct mxfs_resource_id *res)
{
	uint32_t hash = 2166136261u;
	const uint8_t *data = (const uint8_t *)res;
	size_t len = sizeof(*res);
	size_t i;

	for (i = 0; i < len; i++) {
		hash ^= data[i];
		hash *= 16777619u;
	}
	return hash;
}

/* Compare two resource IDs for equality */
static bool resource_equal(const struct mxfs_resource_id *a,
			    const struct mxfs_resource_id *b)
{
	return a->volume == b->volume &&
	       a->ino == b->ino &&
	       a->offset == b->offset &&
	       a->ag_number == b->ag_number &&
	       a->type == b->type;
}

/* Compute absolute offset for a lock record slot */
static uint64_t lock_slot_offset(struct mxfs_disklock_ctx *ctx, uint32_t slot)
{
	return ctx->base_offset + MXFS_DISKLOCK_HB_SIZE +
	       (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;
}

/* Compute absolute offset for a heartbeat slot */
static uint64_t hb_slot_offset(struct mxfs_disklock_ctx *ctx,
				mxfs_node_id_t node)
{
	return ctx->base_offset +
	       (uint64_t)(node % MXFS_DISKLOCK_HB_SLOTS) *
	       MXFS_DISKLOCK_RECORD_SIZE;
}

/* Read a single 512-byte sector */
static int read_sector(struct mxfs_disklock_ctx *ctx, uint64_t offset,
			void *buf)
{
	return mxfs_pal_bdev_read(ctx->dev, offset, buf,
				   MXFS_DISKLOCK_RECORD_SIZE);
}

static bool hb_guard_abandoned(struct mxfs_disklock_ctx *ctx, int slot,
			       const struct mxfs_disklock_heartbeat *first);

/* Write a single 512-byte sector */
static int write_sector(struct mxfs_disklock_ctx *ctx, uint64_t offset,
			  const void *buf)
{
	return mxfs_pal_bdev_write(ctx->dev, offset, buf,
				    MXFS_DISKLOCK_RECORD_SIZE);
}

static int write_sector_fua(struct mxfs_disklock_ctx *ctx, uint64_t offset,
			      const void *buf)
{
	return mxfs_pal_bdev_write_fua(ctx->dev, offset, buf,
					MXFS_DISKLOCK_RECORD_SIZE);
}

/*
 * a heartbeat record from a different mkfs generation.  Only
 * meaningful once the mount layer has installed our identity; tools and
 * legacy paths (have_fs_identity == false) treat every record as native.
 */
static bool hb_gen_foreign(const struct mxfs_disklock_ctx *ctx,
			   const struct mxfs_disklock_heartbeat *hb)
{
	return ctx->have_fs_identity && hb->fs_gen != ctx->fs_gen;
}

/*
 * ── MOUNT INCARNATION (D-MOUNT-INCARNATION-CONSTANT-ZERO) ───────────────────
 *
 * `epoch` names ONE published slot tenancy.  It is an OPAQUE, nonzero,
 * cryptographically random 64-bit identity compared for EQUALITY ONLY — never
 * ordered.  A larger value does not mean "newer": a resurrected older record
 * must fail closed, not be reasoned about numerically.
 *
 * Lifecycle (design review-consult ruling):
 *   - drawn BEFORE the first claim publication, so the first durable ACTIVE
 *     record, its feature CRC and every descriptor carry the same value;
 *   - immutable for the life of that published tenancy — transient rewrites
 *     of a still-owned record reuse it;
 *   - losing the slot TERMINATES the incarnation; that value may never
 *     establish a new tenancy, so every claim draws a fresh one.
 *
 * ZERO IS NEVER A WILDCARD.  Under the MXFS_PROTO_GEN 3 gate it has exactly
 * one meaning — "no valid published incarnation" (vacant / purged /
 * uninitialised / legacy).  Every authoritative recovery transition fails
 * closed on zero or on mismatch; only non-authoritative paths (identifying a
 * sector as empty, diagnostic decode, quarantining or purging a legacy record
 * after independent proof) may accept it.
 */
#define MXFS_INCARNATION_DRAWS  16

static mxfs_epoch_t hb_draw_incarnation(void)
{
	mxfs_epoch_t e = 0;
	int i;

	/*
	 * mxfs_pal_get_random_bytes() returns void and cannot report failure.
	 * Its ONLY failure mode is the user-space backend zero-filling the buffer
	 * when /dev/urandom will not open, so a bounded draw-until-nonzero loop
	 * IS the fail-closed detector for it: 16 consecutive all-zero draws from
	 * a working RNG has probability 2^-1024.  Never fall back to a clock —
	 * a timestamp has too little collision resistance exactly in the cases an
	 * incarnation exists to survive (VM snapshot restore, stuck RTC, rapid
	 * reboot, pre-NTP boot).
	 */
	for (i = 0; i < MXFS_INCARNATION_DRAWS; i++) {
		mxfs_pal_get_random_bytes(&e, sizeof(e));
		if (e != 0)
			return e;
	}
	return 0;                   /* caller MUST fail the mount/claim closed */
}

/* A published incarnation is valid iff nonzero. */
static inline bool inc_valid(mxfs_epoch_t e)
{
	return e != 0;
}

/*
 * (D-MONITOR-INCARNATION-DOWNGRADE-TO-ZERO, ruling item 1):
 * rebase a tracked slot's cached incarnation from a sector we just read.
 * A ZERO on the sector never overwrites a known nonzero incarnation — no
 * member at this proto_gen writes one, so it is a torn/spliced sector or a
 * foreign writer, and the slot is flagged inconsistent (P-HB-INC-ZERO)
 * rather than silently re-baselined to "unknown" (which later published a
 * recovery under an unobserved incarnation).
 */
static void hb_rebase_epoch(struct mxfs_disklock_ctx *ctx,
			    struct mxfs_disklock_node_track *nt, int slot,
			    const struct mxfs_disklock_heartbeat *rhb,
			    const char *arm)
{
	if (inc_valid(rhb->epoch) || !inc_valid(nt->last_epoch)) {
		nt->last_epoch = rhb->epoch;
		nt->inc_zero_logged = false;
		return;
	}
	ctx->hb_inc_zero_retained++;
	if (nt->inc_zero_logged)
		return;
	nt->inc_zero_logged = true;
	mxfs_pal_log(MXFS_LOG_ERR,
		     "mxfs: P-HB-INC-ZERO slot=%d node=%u arm=%s flags=0x%x ts=%llu "
		     "cached_inc=%llu -- ACTIVE-looking record with a ZERO incarnation; "
		     "retaining the cached incarnation, slot inconsistent",
		     slot, rhb->node_id, arm, rhb->flags,
		     (unsigned long long)rhb->timestamp_ms,
		     (unsigned long long)nt->last_epoch);
}

/*
 * The REQUIRED-match test.  Both sides must name a real published incarnation
 * AND name the same one.  Zero on either side is a REFUSAL, never a
 * match-anything.  Use this everywhere the old `epoch == 0 || a == b` and
 * `epoch && a == b` idioms appeared.
 */
static inline bool inc_eq(mxfs_epoch_t a, mxfs_epoch_t b)
{
	return a != 0 && b != 0 && a == b;
}

/*
 * — the OTHER equality, deliberately named apart from inc_eq.
 *
 * inc_eq() is the CROSS-SOURCE incarnation proof: "these two independently
 * obtained values name the same KNOWN incarnation".  Zero must fail there:
 * zero is never a wildcard, and two unknowns do not identify each other.
 *
 * recov_tok_eq() is the DESCRIPTOR-TOKEN identity: "this token carries exactly
 * the value that was copied out of THIS descriptor".  Zero equals zero there,
 * because it proves only that both encoded the same UNKNOWN — the binding
 * comes from the rest of the descriptor identity (slot, victim node, recovery
 * generation, term, and the owner check that precedes it), never from this
 * field alone.
 *
 * Using inc_eq() for the second meaning made any descriptor whose victim_epoch
 * is legitimately 0 un-advanceable BY ITS OWN OWNER — and recovery_begin()
 * creates exactly that on the P237-RECOV-INC-UNOBSERVED arm, for a caller that
 * never observed the victim's incarnation.  inc_eq(0,0) is false, so the owner
 * failed its own authentication, mxfs_disklock_recovery_advance() returned
 * -EBUSY for ever, the milestone ladder stopped at FENCED, the freeze gate
 * refused to zero the sector, and the dead node's grants stayed frozen with a
 * silent unbounded retry behind them.  MEASURED on the 32-node rig, 
 * slot 4 held RECOVERY_GUARD/stage=2 for 12 minutes and 11 retries while
 * P234-RECOV-NOTOURS printed two IDENTICAL owner tuples as the "evidence" of a
 * takeover that never happened.
 */
static inline bool recov_tok_eq(uint64_t a, uint64_t b)
{
	return a == b;
}

/*
 * C7 version gate — HB feature block (see disklock.h).
 *
 * The crc binds the declaration to the claimant INCARNATION: it covers the
 * feature fields AND the record's identity (fs_gen, node_id, epoch), all
 * serialized little-endian into a packed scratch, so a feature payload
 * spliced next to a different incarnation's header never validates.
 */
static uint32_t hb_feature_crc(uint32_t fs_gen, mxfs_node_id_t node_id,
			       mxfs_epoch_t epoch,
			       const struct mxfs_hb_feature *ft)
{
	struct {
		uint32_t magic;
		uint16_t proto_gen;
		uint16_t feat_flags;
		uint32_t fs_gen;
		uint32_t node_id;
		uint64_t epoch;
	} __attribute__((packed)) b;

	b.magic      = ft->magic;
	b.proto_gen  = ft->proto_gen;
	b.feat_flags = ft->feat_flags;
	b.fs_gen     = fs_gen;
	b.node_id    = (uint32_t)node_id;
	b.epoch      = (uint64_t)epoch;
	return mxfs_pal_crc32c(~0U, &b, sizeof(b));
}

/* Stamp the outgoing record's feature block (identity fields must be set).
 * takes the ctx so ctx->snlocal is carried in feat_flags on EVERY
 * record this incarnation writes — the marker is write-time provenance and
 * must be uniform across the tenure (ruling item 1). */
/* MXFS_HB_FEAT_STALL_RIDE: this node's death path, as its switches are now */
static bool hb_stall_ride_advert(void)
{
	return READ_ONCE(mxfs_dl_observer_valid) &&
	       READ_ONCE(mxfs_dl_death_cas_confirm) &&
	       READ_ONCE(mxfs_dl_fence_horizon);
}

static void hb_feature_fill(const struct mxfs_disklock_ctx *ctx,
			    struct mxfs_disklock_heartbeat *hb)
{
	hb->feat.magic      = MXFS_HB_FEAT_MAGIC;
	hb->feat.proto_gen  = (uint16_t)MXFS_PROTO_GEN;
	hb->feat.feat_flags = (ctx->snlocal ? MXFS_HB_FEAT_SNLOCAL : 0) |
			      (ctx->claim_fresh ? MXFS_HB_FEAT_ADOPTED : 0) |
			      (ctx->bootstrap_pending ?
				   MXFS_HB_FEAT_BOOTSTRAP_PENDING : 0) |  /* */
						  (ctx->transport_tcp ? MXFS_HB_FEAT_TCP : 0) | /* 0.75.0 */
			      (ctx->attach_drbd ? MXFS_HB_FEAT_DRBD : 0) |
			      (ctx->boot_adopted ? MXFS_HB_FEAT_BOOT_ADOPTED : 0) |
			      (ctx->app_locks & MXFS_HB_FEAT_APP_LOCKS) |
			      (hb_stall_ride_advert() ? MXFS_HB_FEAT_STALL_RIDE : 0);
	hb->feat.crc32c     = hb_feature_crc(hb->fs_gen, hb->node_id,
					     hb->epoch, &hb->feat);
}

/*
 * The obligation-freeze acknowledgment (disklock.h, mxfs_hb_oblack): its crc
 * binds the count to the record's incarnation and slot, little-endian into a
 * packed scratch like the feature block, so a block copied next to another
 * incarnation or into another slot never validates.
 */
static uint32_t hb_oblack_crc(uint32_t slot, uint32_t fs_gen,
			      mxfs_node_id_t node_id, mxfs_epoch_t epoch,
			      const struct mxfs_hb_oblack *ob)
{
	struct {
		uint32_t magic;
		uint32_t slot;
		uint64_t scan_gen;
		uint32_t fs_gen;
		uint32_t node_id;
		uint64_t epoch;
	} __attribute__((packed)) b;

	b.magic    = ob->magic;
	b.slot     = slot;
	b.scan_gen = ob->scan_gen;
	b.fs_gen   = fs_gen;
	b.node_id  = (uint32_t)node_id;
	b.epoch    = (uint64_t)epoch;
	return mxfs_pal_crc32c(~0U, &b, sizeof(b));
}

/* Stamp an outgoing ACTIVE record's acknowledgment with the current count.
 * Called under the ctx lock right before the compare-and-write, so the counts
 * this incarnation publishes never go backwards whichever thread beats. */
static void hb_oblack_fill(const struct mxfs_disklock_ctx *ctx,
			   struct mxfs_disklock_heartbeat *hb, uint32_t slot)
{
	hb->oblack.magic    = MXFS_HB_OBLACK_MAGIC;
	/* READ_ONCE: with dl_hb_beat_thread the beat stamps it under hb_own_lock
	 * while the monitor bumps it under ctx->lock; one word, only ever
	 * incremented, so each stamp is a value the counter held, and stamps
	 * taken in hb_own_lock order never go backwards */
	hb->oblack.scan_gen = READ_ONCE(ctx->obl_scan_gen);
	hb->oblack.crc32c   = hb_oblack_crc(slot, hb->fs_gen, hb->node_id,
					    hb->epoch, &hb->oblack);
}

/* An ACTIVE record's acknowledged count, or false when it carries no valid
 * block (an older build, or a record no beat has stamped yet): unproven. */
static bool hb_oblack_read(const struct mxfs_disklock_heartbeat *hb,
			   uint32_t slot, uint64_t *scan_gen)
{
	if (hb->flags != MXFS_DISKLOCK_FLAG_ACTIVE ||
	    hb->oblack.magic != MXFS_HB_OBLACK_MAGIC ||
	    hb->oblack.crc32c != hb_oblack_crc(slot, hb->fs_gen, hb->node_id,
					       hb->epoch, &hb->oblack))
		return false;
	*scan_gen = hb->oblack.scan_gen;
	return true;
}

/*
 * the identity block's crc binds it to the record it sits in —
 * {slot, flags, fs_gen, node_id, epoch} — as well as to its own fields, so a
 * block copied to another slot, another record role (ACTIVE → GUARD), another
 * mkfs generation or another incarnation does not validate.  Corruption and
 * transplant detection only; authenticity comes from the single-writer slot.
 */
static uint32_t hb_ident_crc(uint32_t slot, uint32_t flags, uint32_t fs_gen,
			     mxfs_node_id_t node_id, mxfs_epoch_t epoch,
			     const struct mxfs_hb_identity *id)
{
	struct {
		uint32_t magic;
		uint16_t ver;
		uint16_t key_gen;
		uint8_t  host_uuid[16];
		uint8_t  boot_uuid[16];
		uint64_t pr_key;
		uint32_t host_src;
		uint32_t slot;
		uint32_t flags;
		uint32_t fs_gen;
		uint32_t node_id;
		uint64_t epoch;
	} __attribute__((packed)) b;

	b.magic   = id->magic;
	b.ver     = id->ver;
	b.key_gen = id->key_gen;
	memcpy(b.host_uuid, id->host_uuid, 16);
	memcpy(b.boot_uuid, id->boot_uuid, 16);
	b.pr_key  = id->pr_key;
	b.host_src = id->host_src;
	b.slot    = slot;
	b.flags   = flags;
	b.fs_gen  = fs_gen;
	b.node_id = (uint32_t)node_id;
	b.epoch   = (uint64_t)epoch;
	return mxfs_pal_crc32c(~0U, &b, sizeof(b));
}

/* Stamp the outgoing record's identity block (flags/identity fields must be
 * set).  A ctx without an installed identity (tools, legacy paths) writes a
 * zeroed block, which never validates. */
static void hb_ident_fill(const struct mxfs_disklock_ctx *ctx,
			  struct mxfs_disklock_heartbeat *hb, uint32_t slot)
{
	if (!ctx->own_ident_set) {
		memset(&hb->ident, 0, sizeof(hb->ident));
		return;
	}
	hb->ident = ctx->own_ident;
	hb->ident.crc32c = hb_ident_crc(slot, hb->flags, hb->fs_gen, hb->node_id,
					hb->epoch, &hb->ident);
	hb->ident.window_ms = (uint32_t)ctx->dead_threshold *
			      MXFS_DISKLOCK_HB_INTERVAL_MS;
	hb->ident.window_ms_inv = ~hb->ident.window_ms;
}

/* The death window a record's writer published, ms; 0 when it published none
 * (a module before the field wrote zeros there) or the check does not hold. */
static uint32_t hb_published_window(const struct mxfs_disklock_heartbeat *hb)
{
	if (!hb->ident.window_ms || hb->ident.window_ms_inv != ~hb->ident.window_ms)
		return 0;
	return hb->ident.window_ms;
}

uint32_t mxfs_hb_published_window(const struct mxfs_disklock_heartbeat *hb)
{
	return hb_published_window(hb);
}

bool mxfs_hb_identity_valid(const struct mxfs_disklock_heartbeat *hb,
			    uint32_t slot)
{
	if (hb->ident.magic != MXFS_HB_IDENT_MAGIC ||
	    hb->ident.ver != MXFS_HB_IDENT_VERSION ||
	    hb->ident.pr_key == 0)
		return false;
	return hb->ident.crc32c == hb_ident_crc(slot, hb->flags, hb->fs_gen,
						hb->node_id, hb->epoch,
						&hb->ident);
}

/*
 * 0.75.77 (D-0933, measured s565): a RECOVERY_GUARD keeps the victim's
 * identity block byte for byte, but the guard writers move `flags` without
 * re-binding the identity crc (only the retirement paths re-bind), and the
 * crc covers the flags — so the block of every guard record read
 * 'identity block invalid' at admission (P-ADMIT-VICTIM-UNFROZEN x6 per
 * node) although it was the victim's own, intact, and exactly what a fence
 * of that victim needs.  Validate it under the state the victim's own writer
 * could have bound it to: ACTIVE at claim, WITHDRAWN or RETIRE_PENDING at a
 * departure.  Every other binding (slot, fs_gen, node, epoch, the block
 * itself) is checked unchanged, so a block copied from another record or
 * another incarnation still fails.  A non-guard record is judged as before.
 */
bool mxfs_hb_guard_identity_valid(const struct mxfs_disklock_heartbeat *hb,
				  uint32_t slot)
{
	static const uint32_t bound_as[] = { MXFS_DISKLOCK_FLAG_ACTIVE,
					     MXFS_DISKLOCK_FLAG_WITHDRAWN,
					     MXFS_DISKLOCK_FLAG_RETIRE_PENDING };
	unsigned int i;

	if (hb->flags != MXFS_DISKLOCK_FLAG_RECOVERY_GUARD)
		return mxfs_hb_identity_valid(hb, slot);
	if (hb->ident.magic != MXFS_HB_IDENT_MAGIC ||
	    hb->ident.ver != MXFS_HB_IDENT_VERSION ||
	    hb->ident.pr_key == 0)
		return false;
	for (i = 0; i < sizeof(bound_as) / sizeof(bound_as[0]); i++)
		if (hb->ident.crc32c == hb_ident_crc(slot, bound_as[i], hb->fs_gen,
						     hb->node_id, hb->epoch,
						     &hb->ident))
			return true;
	return false;
}

/*
 * OBSERVE a peer record's identity.  Only ACTIVE and WITHDRAWN
 * records name their own writer as the slot's incarnation (a GUARD names the
 * guard writer and is never consulted).  The observation is keyed by the
 * exact (node_id, epoch); a different key for a tuple already frozen is a
 * protocol violation and poisons the tuple: no fence by key will ever be
 * issued for it from this node.
 */
#define MXFS_HBFEAT_OK        0
#define MXFS_HBFEAT_LEGACY    1   /* pre-gate writer: all-zero tail */
#define MXFS_HBFEAT_MISMATCH  2   /* gate-aware, different proto_gen */
#define MXFS_HBFEAT_CORRUPT   3   /* bad magic or crc */
#define MXFS_HBFEAT_TRANSPORT 4   /* 0.75.0: valid block, other DLM transport */

static int hb_feature_state(const struct mxfs_disklock_heartbeat *hb);

static void hb_ident_observe(struct mxfs_disklock_ctx *ctx, uint32_t slot,
			     const struct mxfs_disklock_heartbeat *rhb)
{
	struct mxfs_disklock_ident_obs *o = &ctx->ident_obs[slot];

	/* a RETIRE_PENDING record is the writer's own final image
	 * (release_slot re-binds the identity crc to the new flags), so it
	 * names its incarnation's key exactly like ACTIVE/WITHDRAWN — and a
	 * peer that first sees the slot in that state must still be able to
	 * freeze the key for the expiry fence. */
	if (rhb->magic != MXFS_DISKLOCK_MAGIC ||
	    (rhb->flags != MXFS_DISKLOCK_FLAG_ACTIVE &&
	     rhb->flags != MXFS_DISKLOCK_FLAG_WITHDRAWN &&
	     rhb->flags != MXFS_DISKLOCK_FLAG_RETIRE_PENDING) ||
		hb_gen_foreign(ctx, rhb) || !inc_valid(rhb->epoch) ||
		!mxfs_hb_identity_valid(rhb, slot))
		return;
	/* MXFS_HB_FEAT_STALL_RIDE follows the peer's switches as they are now */
	o->feat_ok = hb_feature_state(rhb) == MXFS_HBFEAT_OK;
	o->feat_flags = rhb->feat.feat_flags;
	if (o->valid && o->node == rhb->node_id && inc_eq(o->epoch, rhb->epoch)) {
		/* a published window only ever lengthens what this node waits */
		if (hb_published_window(rhb) > o->window_ms)
			o->window_ms = hb_published_window(rhb);
		if (o->key != rhb->ident.pr_key || o->key_gen != rhb->ident.key_gen) {
			if (!o->conflict)
				mxfs_pal_log(MXFS_LOG_ERR,
				    "mxfs: P-PRKEY-CONFLICT slot=%u node=%u inc=%llu "
				    "frozen=0x%llx/gen%u now=0x%llx/gen%u -- ONE incarnation "
				    "published TWO PR keys; protocol violation.  No fence "
				    "by key will be issued for this incarnation from here",
				    slot, rhb->node_id, (unsigned long long)rhb->epoch,
				    (unsigned long long)o->key, o->key_gen,
				    (unsigned long long)rhb->ident.pr_key,
				    rhb->ident.key_gen);
			o->conflict = true;
		}
		return;
	}
	o->node = rhb->node_id;
	o->epoch = rhb->epoch;
	o->key = rhb->ident.pr_key;
	o->key_gen = rhb->ident.key_gen;
	memcpy(o->host_uuid, rhb->ident.host_uuid, 16);   /* */
	memcpy(o->boot_uuid, rhb->ident.boot_uuid, 16);
	o->window_ms = hb_published_window(rhb);
	o->valid = true;
	o->conflict = false;
}

/* fire_dead: FREEZE the victim's key into the death snapshot for exactly the
 * tuple being declared dead.  Done before expire_cb so the fencer reads the
 * snapshot, never the (possibly successor-rebased) observation. */
static void hb_ident_freeze_victim(struct mxfs_disklock_ctx *ctx,
				   uint32_t slot, mxfs_node_id_t node,
				   mxfs_epoch_t epoch)
{
	const struct mxfs_disklock_ident_obs *o = &ctx->ident_obs[slot];
	bool match = o->valid && !o->conflict && o->node == node &&
		     inc_eq(o->epoch, epoch);

	/*
	 * TCP-DEATH-HAZARD H3: a key already frozen for exactly this tuple (the
	 * TCP-death freeze, mxfs_disklock_freeze_victim_tcp, got there first) is
	 * KEPT when the observation no longer names the tuple (the monitor rebased
	 * onto a successor, or the record went unreadable): that key came from the
	 * victim's own identity block for this incarnation, and a prover may already
	 * have laid its intent with it.  Only an observation of exactly this tuple
	 * that is now CONFLICTED (one incarnation, two keys: a protocol violation)
	 * still zeroes it, the fail-closed direction it always had.
	 */
	if (!match && ctx->pending_key_node[slot] == node &&
	    inc_eq(ctx->pending_key_epoch[slot], epoch) && ctx->pending_key[slot] &&
	    !(o->valid && o->conflict && o->node == node && inc_eq(o->epoch, epoch))) {
		ctx->pending_key_retired[slot] = false;
		mxfs_pal_log(MXFS_LOG_WARN,
			     "mxfs: P-TCPDEATH-KEY-KEPT slot=%u node=%u inc=%llu key=0x%llx "
			     "obs{valid=%d node=%u inc=%llu} -- the key frozen for this "
			     "exact incarnation at its TCP death stands; the observation no "
			     "longer names it",
			     slot, node, (unsigned long long)epoch,
			     (unsigned long long)ctx->pending_key[slot], o->valid, o->node,
			     (unsigned long long)o->epoch);
		return;
	}
	ctx->pending_key_retired[slot] = false;
	ctx->pending_key_node[slot]  = node;
	ctx->pending_key_epoch[slot] = epoch;
	ctx->pending_key[slot]       = match ? o->key : 0;
	ctx->pending_key_gen[slot]   = match ? o->key_gen : 0;
	if (match) {
		memcpy(ctx->pending_host[slot], o->host_uuid, 16);  /* */
		memcpy(ctx->pending_boot[slot], o->boot_uuid, 16);
	} else {
		memset(ctx->pending_host[slot], 0, 16);
		memset(ctx->pending_boot[slot], 0, 16);
	}
	if (!match)
		mxfs_pal_log(MXFS_LOG_WARN,
			     "mxfs: P-PRKEY-VICTIM-UNKNOWN slot=%u node=%u inc=%llu "
			     "obs{valid=%d conflict=%d node=%u inc=%llu} -- no PR "
			     "key frozen for this exact incarnation; a fence of it "
			     "from this node will be REFUSED (NO_VICTIM_KEY)",
			     slot, node, (unsigned long long)epoch, o->valid,
			     o->conflict, o->node, (unsigned long long)o->epoch);
}

/*
 * (D-DEAD-SLOT-REMONITORED-FROM-STALE-RECORD-BLOCKS-BOOTSTRAP-TAKEOVER) Is
 * `rhb` the image this node declared dead in `slot`, unchanged since: the
 * occupant and incarnation frozen at the death (hb_ident_freeze_victim) and
 * the stamp the death was declared on?  A dead slot keeps that image until a
 * recovery guard, a successor's claim or the zeroing at recovery completion
 * replaces it, and it carries nothing new.  Re-armed from it, the slot read
 * "monitored, not live, recovery not resolved" (v5_bootstrap_ready) for the
 * whole of the victim's recovery.  A successor (another incarnation), a stamp
 * that moved, or an incarnation never named answers no and is classified as
 * before.  A statement taken outside dl_ctx_lock.
 */
static bool hb_dead_image_unchanged(struct mxfs_disklock_ctx *ctx, uint32_t slot,
				    const struct mxfs_disklock_node_track *nt,
				    const struct mxfs_disklock_heartbeat *rhb)
{
	bool same;

	if (!READ_ONCE(mxfs_dl_automon_dead_skip) || !inc_valid(rhb->epoch) ||
	    !nt->last_timestamp || rhb->timestamp_ms != nt->last_timestamp)
		return false;
	dl_ctx_lock(ctx);
	same = ctx->pending_key_node[slot] != 0 &&
	       ctx->pending_key_node[slot] == rhb->node_id &&
	       inc_eq(ctx->pending_key_epoch[slot], rhb->epoch);
	dl_ctx_unlock(ctx);
	return same;
}

/*
 * THE DEAD WINDOW IS THE LONGER OF THE TWO NODES'.  A node's lease is derived
 * from its own window (disklock_auth_lease_update), and the window outlasts the
 * lease so that a node whose beats stopped landing has stopped writing before a
 * peer declares it.  That holds between two nodes only if the declaring one
 * waits at least the dead node's window: on a cluster whose nodes run
 * different windows (a dead_timeout_ms on some nodes only, modules of
 * different defaults), nodes with a 12 s window declared a node with the 30 s
 * lease of the default window dead 12.3 s after its last landed beat.  So the
 * checks a silent peer's stamp must stand for are the longer of this node's
 * window and the one the peer publishes in its identity block; a peer that
 * publishes none runs a module from before publication, whose SCSI window was
 * 17 checks, so it is held to that (MXFS_DISKLOCK_SCSI_LEGACY_DEAD_THRESHOLD),
 * not to this module's shorter default; on DRBD or shared, to the 31 checks
 * every module used there before the shared attachment took 6 (0.90.138; a
 * module from then on publishes its window, so only an older one falls here).
 * dl_peer_window=0 holds every peer to this node's own window, as before: the
 * same-build control.
 */
static uint32_t disklock_default_dead_threshold(const struct mxfs_disklock_ctx *ctx);

static int hb_dead_threshold_for(const struct mxfs_disklock_ctx *ctx,
				 uint32_t slot,
				 const struct mxfs_disklock_node_track *nt,
				 mxfs_node_id_t node)
{
	const struct mxfs_disklock_ident_obs *o = &ctx->ident_obs[slot];
	uint32_t w = 0, k;

	if (!mxfs_dl_peer_window)
		return (int)ctx->dead_threshold;
	if (o->valid && !o->conflict && o->node == node &&
	    inc_eq(o->epoch, nt->last_epoch))
		w = o->window_ms;
	if (!w)
		w = (ctx->attach_drbd ? MXFS_DISKLOCK_DEAD_THRESHOLD :
					MXFS_DISKLOCK_SCSI_LEGACY_DEAD_THRESHOLD) *
		    MXFS_DISKLOCK_HB_INTERVAL_MS;
	k = (w + MXFS_DISKLOCK_HB_INTERVAL_MS - 1) / MXFS_DISKLOCK_HB_INTERVAL_MS;
	return (int)(k > ctx->dead_threshold ? k : ctx->dead_threshold);
}

/*
 * THE DEAD WINDOW, SHORTENED BY COROSYNC.  The full window (dead_threshold
 * checks, 12 s on SCSI) exists so that a live node whose heartbeat writes
 * stall, in a path failover or a SCSI error-handling ladder, is not declared
 * dead and fenced.  That stall is in the storage; corosync runs over the
 * hosts' network and keeps such a node a member.  A node whose stamp has stood
 * for MEMBER_GONE_SAMPLES checks AND whose host corosync has dropped from the
 * membership this host holds the vote in is not stalled storage: it is down,
 * or cut off from both networks at once, and either way the cluster it runs
 * in has already left it behind.  Declaring it dead here changes only WHEN
 * the fence runs: the fence leg still has to prove the exclusion on the
 * target (PREEMPT AND ABORT, a witnessed LU reset), the confirm read below
 * still cancels on a stamp that moved, and a host where mxfs_quorumd does not
 * run reports nothing, so its slots keep the whole window.
 *
 * Not on a DRBD replica: the heartbeat there is replicated over the same
 * network corosync uses, so a cut link stops both, and the pair's own fence
 * authority already decides early (the EXCLUDED-SEEN arm).
 *
 * Measured before this (Proxmox VE 9, three hosts on one multipathed LUN,
 * tests/pve_ha_failover.sh 20261014T032955Z): a powered-off host was declared
 * dead 64 s after the power-off, and survivors' creates in the shared root
 * directory waited all of it; the fence, replay and purge after it took 0.7 s.
 */
static bool hb_member_gone(struct mxfs_disklock_ctx *ctx, uint32_t slot,
			   const struct mxfs_disklock_node_track *nt,
			   mxfs_node_id_t node)
{
	const struct mxfs_disklock_ident_obs *o = &ctx->ident_obs[slot];
	uint64_t absent_ms = 0;

	if (ctx->attach_drbd || !nt->live ||
	    nt->equal_samples < MXFS_DISKLOCK_MEMBER_GONE_SAMPLES ||
	    nt->equal_samples >= hb_dead_threshold_for(ctx, slot, nt, node))
		return false;
	if (!o->valid || o->conflict || o->node != node ||
	    !inc_eq(o->epoch, nt->last_epoch))
		return false;
	if (mxfs_pal_quorum_host_absent(o->host_uuid, &absent_ms) != 1 ||
	    absent_ms < MXFS_DISKLOCK_MEMBER_GONE_MS)
		return false;
	mxfs_pal_log(MXFS_LOG_WARN,
		     "mxfs: P163-MEMBER-GONE slot=%u node=%u inc=%llu eq=%d "
		     "absent_ms=%llu -- the heartbeat has stood for %d checks and "
		     "corosync dropped this node's host from the membership; "
		     "declaring the death now instead of after %d checks",
		     slot, node, (unsigned long long)nt->last_epoch,
		     nt->equal_samples, (unsigned long long)absent_ms,
		     nt->equal_samples, ctx->dead_threshold);
	return true;
}

/*
 * THE DEAD WINDOW, SHORTENED BY THE NODE ITSELF (disklock.h, at
 * MXFS_DISKLOCK_ASK_SAMPLES).  Asks a live slot's node whether it lost the
 * LUN while this node's own beat lands, and reports whether it answered that
 * its authority is closed.  The confirm read after this still cancels on a
 * stamp that moved, and the fence still has to prove exclusion.
 */
static bool hb_peer_closed(struct mxfs_disklock_ctx *ctx, uint32_t slot,
			   const struct mxfs_disklock_node_track *nt,
			   mxfs_node_id_t node)
{
	const struct mxfs_disklock_ident_obs *o = &ctx->ident_obs[slot];
	uint64_t now = mxfs_pal_time_ms(), own = ctx->hb_last_ok_ms;

	if (ctx->attach_drbd || !nt->live ||
	    nt->equal_samples < MXFS_DISKLOCK_CLOSED_SAMPLES ||
	    nt->equal_samples >= hb_dead_threshold_for(ctx, slot, nt, node))
		return false;
	if (!o->valid || o->conflict || o->node != node ||
	    !inc_eq(o->epoch, nt->last_epoch))
		return false;
	if (nt->equal_samples >= MXFS_DISKLOCK_ASK_SAMPLES && own &&
	    now - own <= 2 * MXFS_DISKLOCK_HB_INTERVAL_MS) {
		if (nt->equal_samples == MXFS_DISKLOCK_ASK_SAMPLES)
			mxfs_pal_log(MXFS_LOG_WARN,
				     "mxfs: P-SAN-ISOLATED-ASK slot=%u node=%u inc=%llu "
				     "eq=%d own_beat_age_ms=%llu -- the heartbeat has "
				     "stood for %d checks while this node's own land; "
				     "asking that node over corosync whether it lost "
				     "the LUN",
				     slot, node, (unsigned long long)nt->last_epoch,
				     nt->equal_samples, (unsigned long long)(now - own),
				     nt->equal_samples);
		mxfs_pal_quorum_close_ask(node, (uint64_t)nt->last_epoch);
	}
	if (mxfs_pal_quorum_peer_closed(node, (uint64_t)nt->last_epoch) != 1)
		return false;
	mxfs_pal_log(MXFS_LOG_WARN,
		     "mxfs: P-SAN-ISOLATED-PEER-CLOSED slot=%u node=%u inc=%llu "
		     "eq=%d -- that node announced over corosync that its "
		     "authority over the LUN is closed; declaring the death now "
		     "instead of after %d checks",
		     slot, node, (unsigned long long)nt->last_epoch,
		     nt->equal_samples, ctx->dead_threshold);
	return true;
}

bool mxfs_disklock_victim_identity(struct mxfs_disklock_ctx *ctx, int slot,
				   mxfs_node_id_t node, mxfs_epoch_t epoch,
				   uint8_t host_uuid[16], uint8_t boot_uuid[16])
{
	bool ok = false;

	if (!ctx || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS)
		return false;
	dl_ctx_lock(ctx);
	if (ctx->pending_key_node[slot] == node &&
	    inc_eq(ctx->pending_key_epoch[slot], epoch) &&
	    ctx->pending_key[slot]) {
		if (host_uuid)
			memcpy(host_uuid, ctx->pending_host[slot], 16);
		if (boot_uuid)
			memcpy(boot_uuid, ctx->pending_boot[slot], 16);
		ok = true;
	}
	dl_ctx_unlock(ctx);
	return ok;
}

bool mxfs_disklock_host_live_other_boot(struct mxfs_disklock_ctx *ctx,
					const uint8_t host_uuid[16],
					const uint8_t boot_uuid[16],
					mxfs_node_id_t *live_node,
					int *live_slot)
{
	bool found = false;
	uint32_t slot;

	if (!ctx || !host_uuid || !boot_uuid)
		return false;
	dl_ctx_lock(ctx);
	if (ctx->own_ident_set &&
	    memcmp(ctx->own_ident.host_uuid, host_uuid, 16) == 0 &&
	    memcmp(ctx->own_ident.boot_uuid, boot_uuid, 16) != 0) {
		if (live_node)
			*live_node = ctx->local_node;
		if (live_slot)
			*live_slot = ctx->local_slot;
		found = true;
	}
	for (slot = 0; !found && slot < MXFS_DISKLOCK_HB_SLOTS; slot++) {
		const struct mxfs_disklock_ident_obs *o = &ctx->ident_obs[slot];

		if ((int)slot == ctx->local_slot || !ctx->monitored[slot] ||
		    !ctx->node_track[slot].live || !o->valid || o->conflict ||
		    o->node != ctx->slot_node_id[slot])
			continue;
		if (memcmp(o->host_uuid, host_uuid, 16) == 0 &&
		    memcmp(o->boot_uuid, boot_uuid, 16) != 0) {
			if (live_node)
				*live_node = o->node;
			if (live_slot)
				*live_slot = (int)slot;
			found = true;
		}
	}
	dl_ctx_unlock(ctx);
	return found;
}

int mxfs_disklock_key_live_elsewhere(struct mxfs_disklock_ctx *ctx,
				     uint64_t key, mxfs_node_id_t excl_node,
				     mxfs_node_id_t *live_node,
				     int *live_slot)
{
	int found = 0;
	uint32_t slot;

	if (!ctx || !key)
		return -EINVAL;

	dl_ctx_lock(ctx);

	/*
	 * This node's own registration first.  A fencer preempting a key equal to
	 * its own would preempt itself; the DLM layer already refuses that case
	 * separately, but the primitive must not depend on the caller having done
	 * it.
	 */
	if (ctx->own_ident_set && ctx->own_ident.pr_key == key &&
	    ctx->local_node != excl_node) {
		if (live_node)
			*live_node = ctx->local_node;
		if (live_slot)
			*live_slot = ctx->local_slot;
		found = 1;
	}

	for (slot = 0; !found && slot < MXFS_DISKLOCK_HB_SLOTS; slot++) {
		const struct mxfs_disklock_ident_obs *o = &ctx->ident_obs[slot];

		if ((int)slot == ctx->local_slot || !ctx->monitored[slot] ||
		    !ctx->node_track[slot].live || !o->valid || o->conflict ||
		    o->node != ctx->slot_node_id[slot])
			continue;
		if (o->key != key)
			continue;
		/*
		 * Exclude the incarnation being fenced, by NODE.  A mount's node_id is
		 * derived from a per-mount uuid (uuid_to_node_id at DLM init), so a
		 * successor on the victim's host carries a DIFFERENT node_id while
		 * carrying the SAME per-boot PR key — it is therefore not excluded
		 * here and is correctly reported.  Excluding by node rather than by
		 * liveness alone also keeps a legitimate fence working if the victim's
		 * record has not yet been marked not-live, which matters because this
		 * guard fails closed and a false positive would stall recovery.
		 */
		if (o->node == excl_node)
			continue;
		if (live_node)
			*live_node = o->node;
		if (live_slot)
			*live_slot = (int)slot;
		found = 1;
	}

	dl_ctx_unlock(ctx);
	return found;
}

int mxfs_disklock_boot_advancing(struct mxfs_disklock_ctx *ctx,
				 const uint8_t boot_uuid[16], bool *advancing,
				 int *records)
{
	struct mxfs_disklock_heartbeat *a, *b;
	uint32_t slot;
	int rc = 0, n = 0;

	if (!ctx || !ctx->dev || !boot_uuid || !advancing)
		return -EINVAL;
	*advancing = false;
	a = mxfs_pal_alloc(sizeof(*a) * MXFS_DISKLOCK_HB_SLOTS);
	b = mxfs_pal_alloc(sizeof(*b));
	if (!a || !b) {
		rc = -ENOMEM;
		goto out;
	}
	for (slot = 0; slot < MXFS_DISKLOCK_HB_SLOTS; slot++) {
		uint64_t off = ctx->base_offset +
			       (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;

		DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read_prio(ctx->dev, off,
							 &a[slot], sizeof(a[slot])));
		if (rc < 0)
			goto out;
	}
	mxfs_pal_sleep_ms(2500);            /* > one heartbeat interval (2 s) */
	for (slot = 0; slot < MXFS_DISKLOCK_HB_SLOTS; slot++) {
		const struct mxfs_disklock_heartbeat *r = &a[slot];
		uint64_t off = ctx->base_offset +
			       (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;

		if (r->magic != MXFS_DISKLOCK_MAGIC ||
		    (r->flags != MXFS_DISKLOCK_FLAG_ACTIVE &&
		     r->flags != MXFS_DISKLOCK_FLAG_WITHDRAWN &&
		     r->flags != MXFS_DISKLOCK_FLAG_RETIRE_PENDING) ||
			!mxfs_hb_identity_valid(r, slot) ||
			memcmp(r->ident.boot_uuid, boot_uuid, 16) != 0)
			continue;
		n++;
		DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read_prio(ctx->dev, off,
							 b, sizeof(*b)));
		if (rc < 0)
			goto out;
		if (b->magic == MXFS_DISKLOCK_MAGIC && b->node_id == r->node_id &&
		    inc_eq(b->epoch, r->epoch) &&
		    b->timestamp_ms != r->timestamp_ms) {
			mxfs_pal_log(MXFS_LOG_ERR,
				     "mxfs: P238-BOOT-ADVANCING slot=%u node=%u inc=%llu -- "
				     "a record carrying the victim's boot_uuid is "
				     "heartbeating (clone / snapshot-resumed copy); no boot "
				     "boundary can be claimed for that boot",
				     slot, r->node_id, (unsigned long long)r->epoch);
			*advancing = true;
		}
	}
	rc = 0;
out:
	if (records)
		*records = n;
	mxfs_pal_free(a);
	mxfs_pal_free(b);
	return rc;
}

int mxfs_disklock_deaths_undeclared(struct mxfs_disklock_ctx *ctx,
				    unsigned int *window_ms)
{
	int n = 0;
	uint32_t slot;

	if (window_ms)
		*window_ms = 0;
	if (!ctx)
		return 0;
	dl_ctx_lock(ctx);
	for (slot = 0; slot < MXFS_DISKLOCK_HB_SLOTS; slot++) {
		const struct mxfs_disklock_node_track *nt = &ctx->node_track[slot];

		if ((int)slot == ctx->local_slot || !ctx->monitored[slot] ||
		    nt->live || nt->last_timestamp == 0 ||
		    ctx->recovery_pending[slot])
			continue;
		n++;
	}
	if (window_ms)
		*window_ms = (unsigned int)ctx->dead_threshold *
			     MXFS_DISKLOCK_HB_INTERVAL_MS;
	dl_ctx_unlock(ctx);
	return n;
}

uint64_t mxfs_disklock_victim_key(struct mxfs_disklock_ctx *ctx, int slot,
				  mxfs_node_id_t node, mxfs_epoch_t epoch,
				  uint32_t *key_gen)
{
	uint64_t key = 0;

	if (key_gen)
		*key_gen = 0;
	if (!ctx || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS)
		return 0;
	dl_ctx_lock(ctx);
	if (ctx->pending_key_node[slot] == node &&
	    inc_eq(ctx->pending_key_epoch[slot], epoch)) {
		key = ctx->pending_key[slot];
		if (key_gen)
			*key_gen = ctx->pending_key_gen[slot];
	}
	dl_ctx_unlock(ctx);
	return key;
}

/*
 * D-2NETMESH-PASS-KILLED-PEER-FENCE-NEVER-CERTIFIES-SURVIVOR-EIO, tcp_death_prove: freeze the victim's PR key for
 * exactly (slot, node, epoch) at the lock network's death declaration, ~10 s before the heartbeat monitor's own
 * expiry would, so the prover (v5_pr_fence_prove) can name it.  The same act as fire_dead's freeze
 * (hb_ident_freeze_victim): the key comes from this node's observation of the victim's own identity block, and only
 * when that observation is of exactly this incarnation and not conflicted; otherwise the snapshot freezes key 0 and
 * the fence of it is REFUSED (NO_VICTIM_KEY), the fail-closed direction.  A snapshot that already holds this tuple
 * with a key (the monitor got there first) is kept.  A snapshot naming ANOTHER tuple is overwritten here only once
 * that tuple's recovery has completed on this node and none is pending for the slot (pending_key_retired); before
 * that it may serve an older incarnation's recovery still in flight, so this answers false and the caller takes its
 * ordinary path.  The slot stays monitored (only fire_dead clears that), so the dead-image test
 * (hb_dead_image_unchanged, which needs an unmonitored slot) does not change meaning.  True iff the snapshot now
 * holds a non-zero key for exactly this tuple.
 */
bool mxfs_disklock_freeze_victim_tcp(struct mxfs_disklock_ctx *ctx, int slot,
				     mxfs_node_id_t node, mxfs_epoch_t epoch)
{
	bool have;

	if (!ctx || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS || !node || !inc_valid(epoch))
		return false;
	dl_ctx_lock(ctx);
	have = ctx->pending_key_node[slot] == node &&
	       inc_eq(ctx->pending_key_epoch[slot], epoch) && ctx->pending_key[slot];
	/*
	 * TCP-DEATH-HAZARD H2: a snapshot naming another tuple is re-keyed when
	 * that tuple's recovery has completed on this node (pending_key_retired,
	 * set by mxfs_disklock_clear_recovery_pending for exactly that tuple, and
	 * cleared by every write of a snapshot) and no recovery is still pending
	 * for the slot.  No stale key can be reused: every reader of the snapshot
	 * (victim_key, victim_identity, the dead-image test, this function) matches
	 * the exact (node, incarnation), a node id is minted per mount and an
	 * incarnation per claim, and the new key comes from this node's own
	 * observation of the new tuple's identity block (hb_ident_freeze_victim).
	 *
	 * TCP-DEATH-BOUND N3: retired is not the only way a snapshot stops serving
	 * anything.  A snapshot frozen at a TCP death that never became a completed
	 * recovery HERE -- the victim survived and later left cleanly, or the prove
	 * ended SUPERSEDED or INC-MISMATCH, or another node recovered it -- was never
	 * retired, and the slot's next incarnation fell back to the bare fence.  So a
	 * snapshot naming another tuple is also re-keyed once a NEW incarnation has
	 * been admitted to the slot: the monitor tracks exactly the caller's
	 * incarnation there now (node_track last_epoch), which differs from the
	 * snapshot's, and no recovery is pending for the slot.  The snapshot's own
	 * tuple then no longer occupies the slot, and its slice was replayed or
	 * released before the slot could be claimed again, so nothing it could serve
	 * is left; a prover still queued for that tuple asks victim_key for it by the
	 * exact tuple, finds key 0 and refuses (NO_VICTIM_KEY), fail-closed.
	 */
	if (!have && ctx->pending_key_node[slot] != 0 &&
	    !(ctx->pending_key_node[slot] == node &&
	      inc_eq(ctx->pending_key_epoch[slot], epoch)) &&
	    !ctx->recovery_pending[slot] &&
	    (ctx->pending_key_retired[slot] ||
	     (inc_eq(READ_ONCE(ctx->node_track[slot].last_epoch), epoch) &&
	      !inc_eq(ctx->pending_key_epoch[slot], epoch)))) {
		mxfs_pal_log(MXFS_LOG_WARN,
			     "mxfs: P-TCPDEATH-KEY-REKEY slot=%d node=%u inc=%llu "
			     "was{node=%u inc=%llu} why=%s -- the slot's snapshot named "
			     "a victim it can no longer serve; re-keyed for this incarnation",
			     slot, node, (unsigned long long)epoch,
			     ctx->pending_key_node[slot],
			     (unsigned long long)ctx->pending_key_epoch[slot],
			     ctx->pending_key_retired[slot] ?
			     "its recovery completed here" :
			     "a new incarnation was admitted to the slot");
		hb_ident_freeze_victim(ctx, (uint32_t)slot, node, epoch);
		have = ctx->pending_key[slot] != 0;
	} else if (!have && (ctx->pending_key_node[slot] == 0 ||
			     (ctx->pending_key_node[slot] == node &&
			      inc_eq(ctx->pending_key_epoch[slot], epoch)))) {
		hb_ident_freeze_victim(ctx, (uint32_t)slot, node, epoch);
		have = ctx->pending_key[slot] != 0;
	}
	dl_ctx_unlock(ctx);
	return have;
}

int mxfs_disklock_set_identity(struct mxfs_disklock_ctx *ctx,
			       const uint8_t host_uuid[16],
			       const uint8_t boot_uuid[16],
			       uint32_t host_src, uint64_t pr_key,
			       uint32_t key_gen)
{
	if (!ctx || !host_uuid || !boot_uuid || !pr_key)
		return -EINVAL;
	if (ctx->local_slot >= 0)
		return -EBUSY;
	memset(&ctx->own_ident, 0, sizeof(ctx->own_ident));
	ctx->own_ident.magic   = MXFS_HB_IDENT_MAGIC;
	ctx->own_ident.ver     = MXFS_HB_IDENT_VERSION;
	ctx->own_ident.key_gen = (uint16_t)key_gen;
	memcpy(ctx->own_ident.host_uuid, host_uuid, 16);
	memcpy(ctx->own_ident.boot_uuid, boot_uuid, 16);
	ctx->own_ident.pr_key  = pr_key;
	ctx->own_ident.host_src = host_src;
	ctx->own_ident_set = true;
	return 0;
}

/* own_ident_key_fn (disklock.h): make the derived identity key name the
 * incarnation ctx->epoch holds now.  Only before the slot is held: once it
 * is, every record of the tenure carries one key. */
static void hb_ident_key_follow_epoch(struct mxfs_disklock_ctx *ctx, const char *at)
{
	uint64_t key;

	if (!ctx->own_ident_set || !ctx->own_ident_key_fn || ctx->local_slot >= 0 ||
	    !inc_valid(ctx->epoch))
		return;
	key = ctx->own_ident_key_fn(ctx->local_node, ctx->epoch);
	if (!key || key == ctx->own_ident.pr_key)
		return;
	mxfs_pal_log(MXFS_LOG_WARN,
		     "disklock: P-IDENT-KEY-FOLLOWS-EPOCH node=%u epoch=%llu key=0x%llx "
		     "was=0x%llx at=%s -- the identity block's derived key now names the "
		     "incarnation this node's records will carry",
		     ctx->local_node, (unsigned long long)ctx->epoch,
		     (unsigned long long)key,
		     (unsigned long long)ctx->own_ident.pr_key, at);
	ctx->own_ident.pr_key = key;
}

void mxfs_disklock_set_ident_key_fn(struct mxfs_disklock_ctx *ctx,
				    uint64_t (*fn)(mxfs_node_id_t node,
						   mxfs_epoch_t epoch))
{
	if (!ctx)
		return;
	ctx->own_ident_key_fn = fn;
	hb_ident_key_follow_epoch(ctx, "set");
}


static int hb_feature_state(const struct mxfs_disklock_heartbeat *hb)
{
	if (hb->feat.magic == 0 && hb->feat.proto_gen == 0 &&
	    hb->feat.feat_flags == 0 && hb->feat.crc32c == 0)
		return MXFS_HBFEAT_LEGACY;
	if (hb->feat.magic != MXFS_HB_FEAT_MAGIC)
		return MXFS_HBFEAT_CORRUPT;
	if (hb->feat.crc32c != hb_feature_crc(hb->fs_gen, hb->node_id,
					      hb->epoch, &hb->feat))
		return MXFS_HBFEAT_CORRUPT;
	if (hb->feat.proto_gen != (uint16_t)MXFS_PROTO_GEN)
		return MXFS_HBFEAT_MISMATCH;
	return MXFS_HBFEAT_OK;
}

/*
 * did this victim record durably classify itself single-node-local?
 * Fail-closed: only a VALID feature block (crc binds it to the record's own
 * identity triple) may assert the marker — LEGACY, MISMATCH and CORRUPT
 * tails all read as "not snlocal", so a torn or foreign-generation record
 * can never unlock the untagged-replay path.
 */
static bool hb_victim_snlocal(const struct mxfs_disklock_heartbeat *hb)
{
	return hb_feature_state(hb) == MXFS_HBFEAT_OK &&
	       (hb->feat.feat_flags & MXFS_HB_FEAT_SNLOCAL);
}

/*
 * did this victim record durably classify its claim as a pass-2
 * fresh claim (slice ADOPTED)?  Same fail-closed rule as snlocal: only a
 * VALID feature block may assert it.
 */
static bool hb_victim_adopted(const struct mxfs_disklock_heartbeat *hb)
{
	return hb_feature_state(hb) == MXFS_HBFEAT_OK &&
	       (hb->feat.feat_flags & MXFS_HB_FEAT_ADOPTED);
}

/* Did this record's incarnation run on a DRBD attachment?  Only a VALID
 * feature block may say so, as for snlocal. */
static bool hb_victim_drbd(const struct mxfs_disklock_heartbeat *hb)
{
	return hb_feature_state(hb) == MXFS_HBFEAT_OK &&
	       (hb->feat.feat_flags & MXFS_HB_FEAT_DRBD);
}

/*
 * 0.75.0: does this record's VALID feature block name the other DLM
 * transport?  A record that cannot vote (LEGACY / CORRUPT / other proto_gen)
 * is not a mismatch here — the version gate already owns those.
 *
 * It also names a different application-lock regime when its
 * MXFS_HB_FEAT_APP_LOCKS bits differ from this incarnation's: a node keeping
 * flock or POSIX locks node-local excludes nothing for one taking them
 * cluster-wide, exactly as two lock managers exclude nothing from each other,
 * so it is refused and fenced the same way (state 4).
 */
static bool hb_transport_mismatch(const struct mxfs_disklock_ctx *ctx,
				  const struct mxfs_disklock_heartbeat *hb)
{
	if (hb_feature_state(hb) != MXFS_HBFEAT_OK)
		return false;
	if ((hb->feat.feat_flags & MXFS_HB_FEAT_APP_LOCKS) !=
	    (ctx->app_locks & MXFS_HB_FEAT_APP_LOCKS))
		return true;
	return !!(hb->feat.feat_flags & MXFS_HB_FEAT_TCP) != ctx->transport_tcp;
}

/* this incarnation's feature word as its own records carry it, for the
 * refusal lines' "ours" (the record's own word is beside it) */
static uint16_t hb_own_feat_flags(const struct mxfs_disklock_ctx *ctx)
{
	return (ctx->transport_tcp ? MXFS_HB_FEAT_TCP : 0) |
	       (ctx->app_locks & MXFS_HB_FEAT_APP_LOCKS);
}

int mxfs_disklock_scan_transport(mxfs_bdev_t *dev, uint64_t base_offset,
				 uint32_t fs_gen,
				 struct mxfs_disklock_transport_census *c)
{
	struct mxfs_disklock_heartbeat *hb;
	struct mxfs_disklock_hbscan scan;
	uint32_t slot;
	int rc = 0;

	if (!dev || !c)
		return -EINVAL;
	memset(c, 0, sizeof(*c));
	c->first_tcp = -1;
	c->first_caw = -1;
	hb = mxfs_pal_alloc(sizeof(*hb));
	if (!hb)
		return -ENOMEM;
	mxfs_disklock_hbscan_begin(&scan, dev, base_offset, MXFS_HBSCAN_PRELUDE,
				   "transport");
	for (slot = 0; slot < MXFS_DISKLOCK_HB_SLOTS; slot++) {
		uint64_t off = base_offset +
			       (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;

		if (scan.tbl) {
			memcpy(hb, mxfs_disklock_hbscan_rec(&scan, slot), sizeof(*hb));
			rc = 0;
		} else {
			rc = mxfs_pal_bdev_read(dev, off, hb, sizeof(*hb));
			scan.slot_reads++;
		}
		if (rc < 0)
			break;          /* fail closed: the caller refuses on an unread table */
		if (hb->magic != MXFS_DISKLOCK_MAGIC)
			continue;
		if (hb->flags != MXFS_DISKLOCK_FLAG_ACTIVE &&
		    hb->flags != MXFS_DISKLOCK_FLAG_WITHDRAWN)
			continue;       /* empty, guard, retire-pending: not a tenure's own word */
		if (hb->fs_gen == 0 || hb->fs_gen != fs_gen)
			continue;       /* pre-mkfs ghost / legacy */
		if (hb_feature_state(hb) != MXFS_HBFEAT_OK) {
			c->n_unknown++;
			continue;
		}
		if (hb->feat.feat_flags & MXFS_HB_FEAT_TCP) {
			if (c->first_tcp < 0)
				c->first_tcp = (int)slot;
			c->n_tcp++;
		} else {
			if (c->first_caw < 0)
				c->first_caw = (int)slot;
			c->n_caw++;
		}
	}
	mxfs_disklock_hbscan_end(&scan);
	mxfs_pal_free(hb);
	return rc < 0 ? rc : 0;
}

/*
 * ── (#92): CLAIM PROVENANCE — parsing/derivation side ────────────
 *
 * See the block comment above struct mxfs_hb_provenance in disklock.h for
 * the protocol.  The crc mirrors hb_feature_crc: it covers the provenance
 * fields AND the record's identity triple, serialized little-endian into a
 * packed scratch, so a provenance block spliced next to a different
 * incarnation's header never validates.
 */
static uint32_t hb_prov_crc(uint32_t fs_gen, mxfs_node_id_t node_id,
			    mxfs_epoch_t epoch,
			    const struct mxfs_hb_provenance *pv)
{
	struct {
		uint32_t magic;
		uint32_t prev_node;
		uint64_t prev_epoch;
		uint64_t slot_seq;
		uint32_t chain_len;
		uint32_t fs_gen;
		uint32_t node_id;
		uint64_t epoch;
	} __attribute__((packed)) b;

	b.magic      = pv->magic;
	b.prev_node  = pv->prev_node;
	b.prev_epoch = (uint64_t)pv->prev_epoch;
	b.slot_seq   = pv->slot_seq;
	b.chain_len  = pv->chain_len;
	b.fs_gen     = fs_gen;
	b.node_id    = (uint32_t)node_id;
	b.epoch      = (uint64_t)epoch;
	return mxfs_pal_crc32c(~0U, &b, sizeof(b));
}

/* Fail-closed validity: only a block whose magic AND identity-bound crc
 * both check may feed the lineage test.  Pre-carve records carry zeros
 * here (magic 0 ⇒ invalid ⇒ conservative fire). */
static bool hb_prov_valid(const struct mxfs_disklock_heartbeat *hb)
{
	return hb->prov.magic == MXFS_HB_PROV_MAGIC &&
	       hb->prov.crc32c == hb_prov_crc(hb->fs_gen, hb->node_id,
					      hb->epoch, &hb->prov);
}

/*
 * (#92): does this record read as the CLEAN RELEASE STAMP of the
 * expected occupant?  mxfs_disklock_release_slot() CAS-writes the node's
 * own final ACTIVE image with flags flipped to EMPTY, so a clean departure
 * leaves {magic, node_id, epoch, fs_gen} intact under FLAG_EMPTY.
 * the release now writes RETIRE_PENDING and the EMPTY image is
 * produced by whoever proves the PR key absent (hb_retire_settle on a peer,
 * or retire_complete_self); the stamp's shape is unchanged.  An
 * expected epoch we never observed (0) degrades to the node-scoped test —
 * safe here because the ONLY consequence of a match is a clean retire
 * (no fence, no recovery, no slot write).  node == 0 never matches: a
 * snapshot that names nobody identifies nothing.
 */
static bool hb_clean_empty_match(const struct mxfs_disklock_ctx *ctx,
				 const struct mxfs_disklock_heartbeat *hb,
				 mxfs_node_id_t node, mxfs_epoch_t epoch)
{
	if (hb->magic != MXFS_DISKLOCK_MAGIC)
		return false;
	if (hb->flags != MXFS_DISKLOCK_FLAG_EMPTY)
		return false;
	if (hb_gen_foreign(ctx, hb))
		return false;
	if (node == 0 || hb->node_id != node)
		return false;
	if (!inc_valid(epoch))
		return true;            /* degrade to node scope */
	return inc_eq(hb->epoch, epoch);
}

/*
 * ── RETIRE_PENDING settlement ───────────────────────────────────
 *
 * See MXFS_DISKLOCK_FLAG_RETIRE_PENDING in disklock.h.  A record in this
 * state is the departing node's own final image with the flag moved; the
 * identity block (and its crc, re-bound to the flags) still names the key
 * that must be gone before the slot may be consumed.
 */

/* Re-bind an identity block we are about to re-flag: the crc covers flags,
 * and a peer completing (or expiring) the retirement keeps every other
 * field byte for byte — same rule as a recovery GUARD: only `flags` moves. */
static void hb_ident_rebind(struct mxfs_disklock_heartbeat *hb, uint32_t slot)
{
	if (hb->ident.magic != MXFS_HB_IDENT_MAGIC)
		return;                 /* zeroed block never validates anyway */
	hb->ident.crc32c = hb_ident_crc(slot, hb->flags, hb->fs_gen, hb->node_id,
					hb->epoch, &hb->ident);
}

static bool hb_retire_pending(const struct mxfs_disklock_ctx *ctx,
			      const struct mxfs_disklock_heartbeat *hb)
{
	return hb->magic == MXFS_DISKLOCK_MAGIC &&
	       hb->flags == MXFS_DISKLOCK_FLAG_RETIRE_PENDING &&
	       !hb_gen_foreign(ctx, hb);
}

/*
 * (0.60.0, design-consult review #3 condition 8 / hazard H8): every
 * settlement of a RETIRE_PENDING record — EMPTY, WITHDRAWN, the P305 own
 * settle, the self-complete and the departing node's WITHDRAWN re-stamp —
 * is an exact-image COMPARE AND WRITE.  Until 0.59.3 an -EOPNOTSUPP from the
 * CAS fell back to a plain FUA write of the wanted image: an unconditional
 * overwrite of a sector that may have moved since the confirming read (a
 * claimant's ACTIVE record, a peer's settlement), which is precisely the race
 * the CAS exists to lose safely.  Admission already refuses a device whose
 * lock-slot CAS is not operational (P311-CAW-ADMISSION-REFUSED, D-0359), so
 * this is reachable only on runtime CAW loss — and then the record must stay
 * byte-for-byte unchanged.  Logged once per slot; the caller treats it as
 * "not settled this lap".  The same rule covers every other exact-image
 * record write (heartbeat, release, withdraw stamp, recovery milestone):
 * the /read-verify-write and FUA+read-back stand-ins for a
 * missing CAW are gone (0.60.0, D7 companion).  claim_slot_noncaw stays:
 * it writes only an EMPTY sector, before admission, and P311 then refuses
 * the mount.
 */
static void hb_cas_nocaw_locked(struct mxfs_disklock_ctx *ctx, uint32_t slot,
				const char *what)
{
	bool first;

	/* ctx->lock held by the caller */
	first = slot < MXFS_DISKLOCK_HB_SLOTS && !ctx->retire_nocaw_logged[slot];
	if (slot < MXFS_DISKLOCK_HB_SLOTS)
		ctx->retire_nocaw_logged[slot] = true;
	if (first)
		mxfs_pal_log(MXFS_LOG_ERR,
			     "mxfs: P304-CAS-NOCAW slot=%u op=%s -- COMPARE AND WRITE "
			     "reported unsupported on a record write that must be "
			     "an exact-image CAS; refusing to emulate it with an "
			     "unconditional write.  The record is left unchanged "
			     "(fail closed) until CAW works again",
			     slot, what);
}

static void hb_cas_nocaw(struct mxfs_disklock_ctx *ctx, uint32_t slot,
			 const char *what)
{
	dl_ctx_lock(ctx);
	hb_cas_nocaw_locked(ctx, slot, what);
	dl_ctx_unlock(ctx);
}

/*
 * (0.61.6, review #5 condition 4): every exact-image record CAS of
 * the writer classes above goes through hb_caw(), so the runtime-CAW-loss
 * arm (module param dbg_cas_nocaw_ops, a bitmask of HB_CAW_OP_*) can make
 * ONE class report -EOPNOTSUPP on a healthy LUN without issuing the command
 * — tests/cas_nocaw_arms.sh then asserts the fail-closed disposition of that
 * class and that the sector stays byte-identical.  In production the mask
 * reads 0 and this is exactly the PAL call.  The op names are the `what`
 * strings P304-CAS-NOCAW already prints.
 */
enum {
	HB_CAW_OP_HEARTBEAT     = 1u << 0,
	HB_CAW_OP_RELEASE       = 1u << 1,
	HB_CAW_OP_WITHDRAW      = 1u << 2,   /* voluntary own WITHDRAWN stamp */
	HB_CAW_OP_WITHDRAWN     = 1u << 3,   /* peer expiry RETIRE_PENDING -> WITHDRAWN */
	HB_CAW_OP_RESTAMP       = 1u << 4,
	HB_CAW_OP_COMPLETE_SELF = 1u << 5,
	HB_CAW_OP_EMPTY         = 1u << 6,   /* peer settle -> EMPTY */
	HB_CAW_OP_SETTLE_OWN    = 1u << 7,   /* P305 own settle -> EMPTY */
	HB_CAW_OP_MILESTONE     = 1u << 8,   /* recov_cas_durable */
	HB_CAW_OP_GUARD         = 1u << 9,
	HB_CAW_OP_GUARD_REFRESH = 1u << 10,
	HB_CAW_OP_GUARD_ZERO    = 1u << 11,
};

static int hb_caw(struct mxfs_disklock_ctx *ctx, unsigned int op,
		  const char *what, uint64_t off,
		  const void *expect, const void *want)
{
	if (mxfs_pal_dbg_cas_nocaw(op, what))
		return -EOPNOTSUPP;
	return mxfs_pal_bdev_compare_and_write(ctx->dev, off, expect, want);
}

/*
 * HEARTBEAT I/O THAT A TARGET NEVER ANSWERS.
 *
 * A task-management function from another initiator (a LOGICAL UNIT RESET
 * any node's error handler issues, or a PREEMPT AND ABORT) aborts this node's
 * commands queued at the target, and a target may release them without
 * sending any response: iscsi-scst does, whatever the Control mode page's TAS
 * bit says.  The initiator then holds each one for three expiries of its
 * request timeout before its error handler aborts it (libiscsi
 * iscsi_eh_cmd_timed_out: "making progress", the transport check, then the
 * error handler), measured 90 s at a 30 s timeout and 540 s at 180 s.  One
 * such command on the heartbeat thread held the whole cycle, beat and monitor
 * alike, past the 30 s authority lease, so a node another host's reset had
 * touched closed its own authority and shut its mount down
 * (D-A-BYSTANDER-INITIATOR-HANGS-ON-AN-UNANNOUNCED-LU-RESET).
 *
 * So the heartbeat thread's own reads and its beat's compare-and-write run on
 * a small pool of workers, and the thread waits at most hb_io_bound_ms for
 * each.  Past that it goes on without the answer: a read counts as unreadable
 * this pass (every caller already handles a read error), a beat as outcome
 * unknown (the compare image is read again before the next one).  The worker
 * waits the command out and frees what it owns.  No SCSI timeout changes, so
 * nothing here adds an error-handler abort or a reset.
 *
 * A beat that lands after its wait was given up still renews, anchored at its
 * own issue instant: a slow target that answers inside the lease must renew
 * exactly as before.  A late landing is safe for the slot: the next beat
 * compares against an image read after it, and an older beat executing after
 * a newer one miscompares instead of overwriting it.
 *
 * Only these side-effect-free or self-correcting operations are bounded.
 * Recovery and fence compare-and-writes stay synchronous: their callers
 * reason from "it did not land", which a late landing would contradict.
 *
 * The pool starts with MXFS_HB_IO_WORKERS workers.  The monitor's slot reads
 * (dl_hb_slot_reads, hb_io_read_many) issue one command per slot at once, so
 * the pool grows to hold them, to MXFS_HB_IO_WORKERS_MAX at most, and a batch
 * always leaves MXFS_HB_IO_RESERVE workers free for the beat and the identity
 * read.  No more commands than workers are ever outstanding, abandoned ones
 * included: a request that finds every worker holding one is refused at once
 * (-EBUSY) and the lease decides.  Outside the heartbeat's lifetime (pool
 * stopped or never started) the same calls run synchronously on the caller.
 * Stopping joins every worker: a worker may still own an in-flight command,
 * and module text must outlive its completion.
 */
#define MXFS_HB_IO_WORKERS	4
#define MXFS_HB_IO_WORKERS_MAX	(MXFS_DISKLOCK_HB_SLOTS + MXFS_HB_IO_WORKERS)
#define MXFS_HB_IO_RESERVE	2

/*
 * Every heartbeat I/O is a passthrough command on the path the PAL resolved,
 * never a read through the multipath map.  A path whose session has died stays
 * online until its transport gives up on it, 10-20 s on the rig, and the map
 * goes on routing to it until then; the heartbeat thread waited on it read by
 * read, and a live node's beats landed 18.7 s apart across a single-path
 * failover (pal/linux/kern.c, A PATH THAT IS DEAD BUT STILL ONLINE).  So an I/O
 * the thread stops waiting for also passes over the path it went to
 * (mxfs_pal_bdev_path_unanswered), and the next one, beat or read, goes to
 * another path of the same logical unit.
 */
enum { HB_IO_READ_PRIO, HB_IO_BEAT };

struct hb_io {
	struct hb_io    *next;
	int             op;
	uint64_t        off;
	uint32_t        len;
	void            *buf;           /* the read's target, or the beat's compare image */
	void            *want;          /* the beat's new image */
	uint64_t        anchor_ms;      /* the beat's issue instant */
	uint64_t        queued_ms;
	unsigned long   issue_path;     /* the cached path when a worker sent it (mxfs_pal_bdev_cached_path), 0 until then */
	int             rc;
	bool            done;
	bool            abandoned;
};

struct mxfs_disklock_hbio {
	mxfs_mutex_t    *lock;
	mxfs_cond_t     *work;          /* a request was queued, or stop */
	mxfs_cond_t     *done;          /* a request finished, or stop */
	struct hb_io    *head, *tail;
	int             outstanding;    /* queued + running, abandoned included */
	bool            stop;
	int             nthreads;
	mxfs_thread_t   *thread[MXFS_HB_IO_WORKERS_MAX];
	struct mxfs_disklock_ctx *ctx;
	uint64_t        abandoned;      /* waits given up, lifetime of the context */
	uint64_t        late_beats;     /* of those, beats that landed afterwards */
	int             beats_unresolved; /* abandoned beats still in flight */
};

static const char *hb_io_op_name(int op)
{
	return op == HB_IO_READ_PRIO ? "read_prio" : "beat";
}

static int hb_io_exec(struct mxfs_disklock_ctx *ctx, int op, uint64_t off,
		      void *buf, const void *want, uint32_t len)
{
	if (op == HB_IO_READ_PRIO)
		return mxfs_pal_bdev_read_prio(ctx->dev, off, buf, len);
	return mxfs_pal_bdev_compare_and_write(ctx->dev, off, buf, want);
}

static void hb_io_free(struct hb_io *r)
{
	if (r->buf)
		mxfs_pal_free_io(r->buf);
	if (r->want)
		mxfs_pal_free_io(r->want);
	mxfs_pal_free(r);
}

static void hb_io_worker_fn(void *arg)
{
	struct mxfs_disklock_hbio *p = arg;
	struct mxfs_disklock_ctx *ctx = p->ctx;
	struct hb_io *r;
	bool abandoned;

	for (;;) {
		mxfs_pal_mutex_lock(p->lock);
		while (!p->head && !p->stop)
			mxfs_pal_cond_wait(p->work, p->lock);
		r = p->head;
		if (!r) {               /* stopping, and nothing left queued */
			mxfs_pal_mutex_unlock(p->lock);
			break;
		}
		p->head = r->next;
		if (!p->head)
			p->tail = NULL;
		/* the path this command goes down, read under p->lock so an
		 * abandon that holds it sees either 0 (not sent yet) or this */
		r->issue_path = mxfs_pal_bdev_cached_path(ctx->dev);
		mxfs_pal_mutex_unlock(p->lock);

		r->rc = hb_io_exec(ctx, r->op, r->off, r->buf, r->want, r->len);

		mxfs_pal_mutex_lock(p->lock);
		r->done = true;
		p->outstanding--;
		abandoned = r->abandoned;
		if (abandoned && r->op == HB_IO_BEAT) {
			p->beats_unresolved--;
			if (r->rc == 0)
				p->late_beats++;
		}
		mxfs_pal_cond_broadcast(p->done);
		mxfs_pal_mutex_unlock(p->lock);

		if (!abandoned)
			continue;       /* the waiter owns it */
		if (r->op == HB_IO_BEAT && r->rc == 0) {
			ctx->hb_last_ok_ms = mxfs_pal_time_ms();
			mxfs_disklock_authority_renew(ctx, r->anchor_ms);
		}
		mxfs_pal_log(MXFS_LOG_WARN,
			     "mxfs: P-HB-IO-LATE node %u slot %d op=%s off=%llu rc=%d "
			     "held_ms=%llu -- a heartbeat I/O the heartbeat thread "
			     "stopped waiting for has returned%s",
			     ctx->local_node, ctx->local_slot, hb_io_op_name(r->op),
			     (unsigned long long)r->off, r->rc,
			     (unsigned long long)(mxfs_pal_time_ms() - r->queued_ms),
			     r->op == HB_IO_BEAT && r->rc == 0 ?
			     "; the beat landed and renews from its issue instant" : "");
		hb_io_free(r);
	}
}

static int hbio_grow_locked(struct mxfs_disklock_hbio *p, int want);

static int hbio_start(struct mxfs_disklock_ctx *ctx)
{
	struct mxfs_disklock_hbio *p = ctx->hbio;
	int i;

	if (!p) {
		p = mxfs_pal_alloc(sizeof(*p));
		if (!p)
			return -ENOMEM;
		memset(p, 0, sizeof(*p));
		p->lock = mxfs_pal_mutex_create();
		p->work = mxfs_pal_cond_create();
		p->done = mxfs_pal_cond_create();
		if (!p->lock || !p->work || !p->done) {
			if (p->lock)
				mxfs_pal_mutex_destroy(p->lock);
			if (p->work)
				mxfs_pal_cond_destroy(p->work);
			if (p->done)
				mxfs_pal_cond_destroy(p->done);
			mxfs_pal_free(p);
			return -ENOMEM;
		}
		p->ctx = ctx;
		p->stop = true;         /* not running until its workers exist */
		ctx->hbio = p;
	}
	/*
	 * The first workers start under p->lock, through the same path a batch
	 * grows the pool by: the fence-retry sweep (dl_sweep_slot_reads) runs on
	 * the PR worker, which can start before the heartbeat, and the moment
	 * stop reads false it may grow the pool itself.  Written outside the
	 * lock, p->thread[] and p->nthreads could lose a worker's handle, and
	 * hbio_stop would never join that worker before hbio_free.
	 */
	mxfs_pal_mutex_lock(p->lock);
	p->stop = false;
	i = hbio_grow_locked(p, MXFS_HB_IO_WORKERS);
	if (!i) {
		/* no worker: every call runs on its caller, as before */
		p->stop = true;
		mxfs_pal_mutex_unlock(p->lock);
		return -ENOMEM;
	}
	mxfs_pal_mutex_unlock(p->lock);
	return 0;
}

/*
 * With p->lock held: start workers until the pool holds `want` of them,
 * MXFS_HB_IO_WORKERS_MAX at most.  A new worker's first act is to take
 * p->lock, so it waits for the caller to let go (the PAL completes a thread's
 * start before its function runs).  Never after hbio_stop has set stop: the
 * workers it joins are the ones counted when it did.  Returns the pool's size.
 */
static int hbio_grow_locked(struct mxfs_disklock_hbio *p, int want)
{
	if (want > MXFS_HB_IO_WORKERS_MAX)
		want = MXFS_HB_IO_WORKERS_MAX;
	while (!p->stop && p->nthreads < want) {
		mxfs_thread_t *t = mxfs_pal_thread_create(hb_io_worker_fn, p);

		if (!t)
			break;
		p->thread[p->nthreads++] = t;
	}
	if (p->nthreads > atomic_read(&mxfs_dl_hb_io_workers_n))
		atomic_set(&mxfs_dl_hb_io_workers_n, p->nthreads);
	return p->nthreads;
}

static void hbio_stop(struct mxfs_disklock_ctx *ctx)
{
	struct mxfs_disklock_hbio *p = ctx->hbio;
	int i, had;

	if (!p)
		return;
	had = p->nthreads;
	mxfs_pal_mutex_lock(p->lock);
	p->stop = true;
	mxfs_pal_cond_broadcast(p->work);
	mxfs_pal_cond_broadcast(p->done);
	mxfs_pal_mutex_unlock(p->lock);
	/* blocking: a worker may own an in-flight command (see above) */
	for (i = 0; i < p->nthreads; i++) {
		mxfs_pal_thread_join(p->thread[i]);
		p->thread[i] = NULL;
	}
	p->nthreads = 0;
	if (had && p->abandoned)
		mxfs_pal_log(MXFS_LOG_INFO,
			     "mxfs: P-HB-IO-STATS node %u slot %d abandoned=%llu "
			     "late_beats=%llu",
			     ctx->local_node, ctx->local_slot,
			     (unsigned long long)p->abandoned,
			     (unsigned long long)p->late_beats);
}

/* the context is being freed: hbio_stop has run, no worker is left */
static void hbio_free(struct mxfs_disklock_ctx *ctx)
{
	struct mxfs_disklock_hbio *p = ctx->hbio;

	if (!p)
		return;
	mxfs_pal_mutex_destroy(p->lock);
	mxfs_pal_cond_destroy(p->work);
	mxfs_pal_cond_destroy(p->done);
	mxfs_pal_free(p);
	ctx->hbio = NULL;
}

/*
 * One heartbeat I/O, waited for at most hb_io_bound_ms.  A read lands in `buf`
 * only when it returned 0 in time; for a beat `buf` is the compare image and
 * `want` the new one, and `anchor_ms` its issue instant.
 */
static int hb_io_run(struct mxfs_disklock_ctx *ctx, int op, uint64_t off,
		     void *buf, const void *want, uint32_t len,
		     uint64_t anchor_ms)
{
	struct mxfs_disklock_hbio *p = ctx->hbio;
	unsigned int bound = mxfs_hb_io_bound_ms;
	struct hb_io *r;
	uint64_t t0, waited;
	int rc, outstanding;
	unsigned long issued_path;

	/*
	 * dl_hb_beat_thread: the beat holds hb_own_lock across its command, and
	 * every writer of this node's own record (release, withdrawal, restamp,
	 * ctx->lock holders among them) waits on that lock.  An unbounded
	 * synchronous command there would hand a dead path's whole SCSI timeout to
	 * each of them.  So with the split on, hb_io_bound_ms=0 written after the
	 * heartbeat started does not unbound the wait: it stays at one heartbeat
	 * interval, the default bound.  (The split is never started without the
	 * workers; see mxfs_disklock_start_heartbeat.)
	 */
	if (!bound && p && READ_ONCE(ctx->beat_split))
		bound = MXFS_DISKLOCK_HB_INTERVAL_MS;
	if (!p || !bound)
		return hb_io_exec(ctx, op, off, buf, want, len);
	/* the path this command's passthrough goes to, for the test-only forcing
	 * below (dbg_hb_abandon_await_move_ms); read before it is queued */
	issued_path = mxfs_pal_bdev_cached_path(ctx->dev);

	r = mxfs_pal_alloc(sizeof(*r));
	if (!r)
		return -ENOMEM;
	memset(r, 0, sizeof(*r));
	r->buf = mxfs_pal_alloc_io(len);
	if (op == HB_IO_BEAT)
		r->want = mxfs_pal_alloc_io(len);
	if (!r->buf || (op == HB_IO_BEAT && !r->want)) {
		hb_io_free(r);
		return -ENOMEM;
	}
	if (op == HB_IO_BEAT) {
		memcpy(r->buf, buf, len);
		memcpy(r->want, want, len);
	}
	r->op = op;
	r->off = off;
	r->len = len;
	r->anchor_ms = anchor_ms;
	r->queued_ms = t0 = mxfs_pal_time_ms();

	mxfs_pal_mutex_lock(p->lock);
	if (p->stop) {
		mxfs_pal_mutex_unlock(p->lock);
		hb_io_free(r);
		return hb_io_exec(ctx, op, off, buf, want, len);
	}
	if (p->outstanding >= p->nthreads) {
		outstanding = p->outstanding;
		mxfs_pal_mutex_unlock(p->lock);
		hb_io_free(r);
		mxfs_pal_log(MXFS_LOG_WARN,
			     "mxfs: P-HB-IO-BUSY node %u slot %d op=%s off=%llu "
			     "outstanding=%d -- every heartbeat I/O worker is still "
			     "waiting on a command; this one is not issued",
			     ctx->local_node, ctx->local_slot, hb_io_op_name(op),
			     (unsigned long long)off, outstanding);
		return -EBUSY;
	}
	if (p->tail)
		p->tail->next = r;
	else
		p->head = r;
	p->tail = r;
	p->outstanding++;
	mxfs_pal_cond_signal(p->work);
	for (;;) {
		if (r->done)
			break;
		waited = mxfs_pal_time_ms() - t0;
		if (waited >= bound || p->stop) {
			r->abandoned = true;
			p->abandoned++;
			if (op == HB_IO_BEAT)
				p->beats_unresolved++;
			break;
		}
		mxfs_pal_cond_timedwait(p->done, p->lock, bound - waited);
	}
	if (r->abandoned) {
		int moved;
		/* r stays allocated until its worker sees it done; read under p->lock */
		unsigned long sent_on = r->issue_path;

		outstanding = p->outstanding;
		mxfs_pal_mutex_unlock(p->lock);
		{
			unsigned int fw = READ_ONCE(mxfs_dbg_hb_abandon_await_move_ms);

			if (fw && issued_path &&
			    mxfs_pal_bdev_cached_path(ctx->dev) == issued_path) {
				uint64_t f0 = mxfs_pal_time_ms();
				unsigned long cur = issued_path;

				while (mxfs_pal_time_ms() - f0 < fw) {
					mxfs_pal_sleep_ms(10);
					cur = mxfs_pal_bdev_cached_path(ctx->dev);
					if (cur && cur != issued_path)
						break;
				}
				if (cur && cur != issued_path)
					atomic_inc(&mxfs_dl_hb_force_moves);
				mxfs_pal_log(MXFS_LOG_WARN,
					     "mxfs: P-HB-FORCE-AWAIT-MOVE node %u slot %d op=%s "
					     "waited_ms=%llu moved=%d -- test-only: the abandon "
					     "waited for the path cache to move off this "
					     "command's issue path (dbg_hb_abandon_await_move_ms)",
					     ctx->local_node, ctx->local_slot, hb_io_op_name(op),
					     (unsigned long long)(mxfs_pal_time_ms() - f0),
					     (cur && cur != issued_path) ? 1 : 0);
			}
		}
		moved = mxfs_pal_bdev_path_unanswered(ctx->dev, sent_on);
		mxfs_pal_log(MXFS_LOG_WARN,
			     "mxfs: P-HB-IO-ABANDON node %u slot %d op=%s off=%llu "
			     "bound_ms=%u outstanding=%d path_passed_over=%d -- no "
			     "answer in time; the heartbeat goes on without it and a "
			     "worker waits the command out",
			     ctx->local_node, ctx->local_slot, hb_io_op_name(op),
			     (unsigned long long)off, bound, outstanding, moved);
		return -ETIMEDOUT;
	}
	mxfs_pal_mutex_unlock(p->lock);
	rc = r->rc;
	if (rc == 0 && op != HB_IO_BEAT)
		memcpy(buf, r->buf, len);
	hb_io_free(r);
	return rc;
}

int mxfs_disklock_beats_unresolved(struct mxfs_disklock_ctx *ctx)
{
	struct mxfs_disklock_hbio *p = ctx ? ctx->hbio : NULL;
	int n;

	if (!p)
		return 0;
	mxfs_pal_mutex_lock(p->lock);
	n = p->beats_unresolved;
	mxfs_pal_mutex_unlock(p->lock);
	return n;
}

static int hb_read_prio(struct mxfs_disklock_ctx *ctx, uint64_t off,
			void *buf, uint32_t len)
{
	uint64_t t;
	int rc;
	bool mon = ctx->hb_pid && mxfs_pal_current_pid() == ctx->hb_pid;

	if (!ctx->hb_mon_active || !mon) {
		rc = hb_io_run(ctx, HB_IO_READ_PRIO, off, buf, NULL, len, 0);
		/* BEAT-SPLIT-2 (C2b): a read of the monitor's that returned
		 * is a step of progress.  BEAT-SPLIT-3 (3b): only one that
		 * completed; -ETIMEDOUT abandoned at hb_io_bound_ms, an -EBUSY
		 * pool refusal or an I/O error is no step forward */
		if (mon && ctx->beat_split && rc == 0)
			WRITE_ONCE(ctx->hb_mon_progress_ms, mxfs_pal_time_ms());
		return rc;
	}
	t = mxfs_pal_time_ms();
	rc = hb_io_run(ctx, HB_IO_READ_PRIO, off, buf, NULL, len, 0);
	ctx->hb_mon_reads++;
	ctx->hb_mon_read_ms += mxfs_pal_time_ms() - t;
	if (ctx->beat_split && rc == 0)
		WRITE_ONCE(ctx->hb_mon_progress_ms, mxfs_pal_time_ms());
	return rc;
}

/*
 * n heartbeat reads at once (dl_hb_slot_reads), each its own command of
 * lens[i] bytes at offs[i], waited for together for at most hb_io_bound_ms
 * from their issue.  rcs[i] is read i's outcome: 0 with bufs[i] filled;
 * -ETIMEDOUT for one not answered in time
 * (a worker waits it out and frees what it owns, as hb_io_run's does); -EBUSY
 * for one not issued because the pool is full; -ENOMEM; or the command's own
 * error.  The pool grows to hold the batch and leaves MXFS_HB_IO_RESERVE
 * workers free (see MXFS_HB_IO_WORKERS).  Outside the heartbeat's lifetime, or
 * with hb_io_bound_ms 0, the reads run synchronously on the caller one after
 * another, as single-slot reads always did.  One P-HB-IO-ABANDON line per
 * batch names how many were given up.  Returns how many returned 0.
 *
 * sweep: the batch is the fence-retry sweep's (dl_sweep_slot_reads), not the
 * monitor's: its commands count in dl_sweep_slot_reads_n, and a late or busy
 * batch is named P-SWEEP-IO-ABANDON / P-SWEEP-IO-BUSY, so the heartbeat's own
 * counts and the graders that read them see only the heartbeat.
 */
static int hb_io_read_many(struct mxfs_disklock_ctx *ctx, int n,
			   const uint64_t *offs, const uint32_t *lens,
			   uint8_t **bufs, int *rcs, bool sweep)
{
	struct mxfs_disklock_hbio *p = ctx->hbio;
	unsigned int bound = mxfs_hb_io_bound_ms;
	struct hb_io **rq;
	uint64_t t0, waited;
	int i, ok = 0, issued = 0, busy = 0, late = 0, room, outstanding;
	int moved;
	unsigned long sent_on = 0;

	if (n <= 0)
		return 0;
	if (!p || !bound) {
		for (i = 0; i < n; i++) {
			rcs[i] = hb_io_exec(ctx, HB_IO_READ_PRIO, offs[i], bufs[i],
					    NULL, lens[i]);
			if (rcs[i] == 0)
				ok++;
		}
		return ok;
	}
	rq = mxfs_pal_alloc((size_t)n * sizeof(*rq));
	if (!rq) {
		for (i = 0; i < n; i++)
			rcs[i] = -ENOMEM;
		return 0;
	}
	for (i = 0; i < n; i++) {
		struct hb_io *r = mxfs_pal_alloc(sizeof(*r));

		rq[i] = NULL;
		rcs[i] = -ENOMEM;
		if (!r)
			continue;
		memset(r, 0, sizeof(*r));
		r->buf = mxfs_pal_alloc_io(lens[i]);
		if (!r->buf) {
			mxfs_pal_free(r);
			continue;
		}
		r->op = HB_IO_READ_PRIO;
		r->off = offs[i];
		r->len = lens[i];
		rq[i] = r;
	}

	t0 = mxfs_pal_time_ms();
	mxfs_pal_mutex_lock(p->lock);
	if (p->stop) {
		/* the pool is stopping: on the caller, as hb_io_run does */
		mxfs_pal_mutex_unlock(p->lock);
		for (i = 0; i < n; i++) {
			if (!rq[i])
				continue;
			hb_io_free(rq[i]);
			rcs[i] = hb_io_exec(ctx, HB_IO_READ_PRIO, offs[i], bufs[i],
					    NULL, lens[i]);
			if (rcs[i] == 0)
				ok++;
		}
		mxfs_pal_free(rq);
		return ok;
	}
	hbio_grow_locked(p, p->outstanding + n + MXFS_HB_IO_RESERVE);
	room = p->nthreads - MXFS_HB_IO_RESERVE - p->outstanding;
	for (i = 0; i < n; i++) {
		struct hb_io *r = rq[i];

		if (!r)
			continue;
		if (room <= 0) {
			rcs[i] = -EBUSY;
			busy++;
			hb_io_free(r);
			rq[i] = NULL;
			continue;
		}
		r->queued_ms = t0;
		if (p->tail)
			p->tail->next = r;
		else
			p->head = r;
		p->tail = r;
		p->outstanding++;
		room--;
		issued++;
	}
	if (issued)
		mxfs_pal_cond_broadcast(p->work);
	for (;;) {
		bool all = true;

		for (i = 0; i < n; i++) {
			if (rq[i] && !rq[i]->done) {
				all = false;
				break;
			}
		}
		if (all)
			break;
		waited = mxfs_pal_time_ms() - t0;
		if (waited >= bound || p->stop)
			break;
		mxfs_pal_cond_timedwait(p->done, p->lock, bound - waited);
	}
	for (i = 0; i < n; i++) {
		struct hb_io *r = rq[i];

		if (!r)
			continue;
		if (r->done) {
			rcs[i] = r->rc;         /* copied and freed below */
			continue;
		}
		/* the worker frees it when its command returns; its issue
		 * path is read before that, under p->lock.  One path for the
		 * whole batch when every late read went down the same one,
		 * else 0 (not known: passed over as without it). */
		if (!late)
			sent_on = r->issue_path;
		else if (sent_on != r->issue_path)
			sent_on = 0;
		r->abandoned = true;
		if (!sweep)     /* P-HB-IO-STATS counts the heartbeat's own */
			p->abandoned++;
		rcs[i] = -ETIMEDOUT;
		rq[i] = NULL;
		late++;
	}
	outstanding = p->outstanding;
	mxfs_pal_mutex_unlock(p->lock);

	for (i = 0; i < n; i++) {
		struct hb_io *r = rq[i];

		if (!r)
			continue;
		if (rcs[i] == 0) {
			memcpy(bufs[i], r->buf, lens[i]);
			ok++;
		}
		hb_io_free(r);
	}
	mxfs_pal_free(rq);
	atomic_add(issued, sweep ? &mxfs_dl_sweep_slot_reads_n :
				   &mxfs_dl_hb_slot_reads_n);

	if (sweep) {
		if (late) {
			moved = mxfs_pal_bdev_path_unanswered(ctx->dev, sent_on);
			mxfs_pal_log(MXFS_LOG_WARN,
				     "mxfs: P-SWEEP-IO-ABANDON node %u slot %d "
				     "batch=%d late=%d busy=%d bound_ms=%u "
				     "outstanding=%d path_passed_over=%d -- no answer "
				     "in time to %d of the fence-retry sweep's slot "
				     "reads; those slots are read again unlocked",
				     ctx->local_node, ctx->local_slot, n, late, busy,
				     bound, outstanding, moved, late);
		} else if (busy) {
			mxfs_pal_log(MXFS_LOG_WARN,
				     "mxfs: P-SWEEP-IO-BUSY node %u slot %d batch=%d "
				     "busy=%d outstanding=%d -- the heartbeat I/O pool "
				     "is full; those sweep slot reads are read again "
				     "unlocked",
				     ctx->local_node, ctx->local_slot, n, busy,
				     outstanding);
		}
		return ok;
	}
	if (late) {
		moved = mxfs_pal_bdev_path_unanswered(ctx->dev, sent_on);
		mxfs_pal_log(MXFS_LOG_WARN,
			     "mxfs: P-HB-IO-ABANDON node %u slot %d op=read_prio "
			     "batch=%d late=%d busy=%d bound_ms=%u outstanding=%d "
			     "path_passed_over=%d -- no answer in time to %d of a "
			     "batch of slot reads; the heartbeat goes on without them "
			     "and workers wait the commands out",
			     ctx->local_node, ctx->local_slot, n, late, busy, bound,
			     outstanding, moved, late);
	} else if (busy) {
		mxfs_pal_log(MXFS_LOG_WARN,
			     "mxfs: P-HB-IO-BUSY node %u slot %d op=read_prio "
			     "batch=%d busy=%d outstanding=%d -- the heartbeat I/O "
			     "pool is full; those slot reads are not issued",
			     ctx->local_node, ctx->local_slot, n, busy, outstanding);
	}
	return ok;
}

/* the settlement vocabulary is exported (disklock.h) so the mount
 * thread can act on it; the short names stay for the monitor's arms. */
#define HB_RETIRE_EMPTY     MXFS_DISKLOCK_RETIRE_EMPTY
#define HB_RETIRE_WAITING   MXFS_DISKLOCK_RETIRE_WAITING
#define HB_RETIRE_WITHDRAWN MXFS_DISKLOCK_RETIRE_WITHDRAWN
#define HB_RETIRE_CHANGED   MXFS_DISKLOCK_RETIRE_CHANGED

/*
 * (design-consult STOP-SHIP blocker 1): after a CAS mismatch the caller may
 * classify ONLY the sector's current image, never the stale RETIRE_PENDING
 * one.  A peer that lost the CAS to another settler (record now EMPTY) or
 * to a claimant (record now ACTIVE for a NEW incarnation) and then fell
 * through with the pending image would run "WITHDRAWN/other → fire_dead":
 * false death processing, a fence and a replay against a slot a new
 * incarnation already owns.  So CHANGED always carries a fresh FUA image
 * in *rhb, or a negative rc that no caller classifies.
 */
static int hb_retire_reread(struct mxfs_disklock_ctx *ctx, uint64_t off,
			    struct mxfs_disklock_heartbeat *rhb)
{
	int rc;

	DL_READ_NOLOCK(ctx, rc = hb_read_prio(ctx, off, rhb, sizeof(*rhb)));
	return rc ? rc : HB_RETIRE_CHANGED;
}

static const char *hb_key_state_name(int st)
{
	switch (st) {
	case MXFS_DISKLOCK_KEY_ABSENT:  return "ABSENT";
	case MXFS_DISKLOCK_KEY_PRESENT: return "PRESENT";
	default:                        return "UNKNOWN";
	}
}

/*
 * BEAT-SPLIT-2 (A2): STALE AUTHORITY BEFORE A RETIRING-SLOT WRITE.  The monitor
 * checks its authority before it calls hb_retire_settle (hb_mon_gate), but the
 * settlement then waits on ctx->lock, possibly for seconds, and compare-and-
 * writes a peer's retiring slot WITHDRAWN (or EMPTY, through
 * mxfs_disklock_retire_cas_empty, from the DRBD clean-release arm and the
 * settle worker) with nothing checked after the wait.  A node whose authority
 * closed meanwhile then stamps a membership change.  On SCSI the PREEMPT that
 * fenced it refuses the write at the target; on DRBD nothing does, and it lands.
 * So under the beat split the authority is checked again with ctx->lock held,
 * immediately before the write, on the same three conditions hb_mon_gate uses:
 * the authority closed, the beat self-fenced, or the beat thread gone while
 * the heartbeat still runs.  A stopped settlement is left RETIRE_PENDING
 * (WAITING): a live node settles it.  A SUSPENDED authority passes, as it
 * passes hb_mon_gate (its own beat is what readmits it, and no peer can have
 * declared it dead before revalidate_by_ms).
 *
 * BEAT-SPLIT-3: the check runs on every configuration, not only under the
 * split, behind its own switch dl_retire_auth_recheck (default 1; see its
 * comment for why no default-path caller needs the write after a closure).
 * The one thread's top-of-cycle authority check does not cover it: the
 * settlement's context-lock wait comes after that check either way, and the
 * mount thread and the settle worker never pass it.  Off the split the beat
 * thread does not exist, so beat_gone is false and the check is the closed
 * authority or the one thread's self-fence.
 * Caller holds ctx->lock.
 */
static bool hb_retire_auth_stop(struct mxfs_disklock_ctx *ctx, uint32_t slot,
				const char *step)
{
	bool closed, fenced, beat_gone;
	int n;

	/* TEST ONLY (dl_inject_retire_auth_close): the closure lands here,
	 * inside the hold and ahead of the check, in either arm */
	if (dl_inject_take(&mxfs_dl_inject_retire_auth_close)) {
		mxfs_pal_log(MXFS_LOG_ERR,
			     "mxfs: P-DBG-RETIRE-AUTH-CLOSE node %u slot %d "
			     "peer_slot=%u step=%s recheck=%d split=%d -- TEST: "
			     "this node's authority is closed now, inside the "
			     "settlement's context-lock hold, before the re-check "
			     "and the compare-and-write",
			     ctx->local_node, ctx->local_slot, slot, step,
			     (int)READ_ONCE(mxfs_dl_retire_auth_recheck),
			     (int)READ_ONCE(ctx->beat_split));
		mxfs_authority_close(ctx->auth,
				     MXFS_SELF_FENCE_AUTHORITY_LEASE_EXPIRED,
				     "TEST injection (dl_inject_retire_auth_close): "
				     "closed inside a retiring-slot settlement's "
				     "context-lock hold");
	}
	if (!READ_ONCE(mxfs_dl_retire_auth_recheck))
		return false;
	fenced = READ_ONCE(ctx->fenced);
	beat_gone = READ_ONCE(ctx->hb_beat_exited) && ctx->running;
	closed = mxfs_authority_closed(ctx->auth);
	if (!closed && !fenced && !beat_gone)
		return false;
	n = atomic_inc_return(&mxfs_dl_hb_retire_auth_stop_n);
	if (!ctx->hb_retire_auth_logged) {
		ctx->hb_retire_auth_logged = true;
		mxfs_pal_log(MXFS_LOG_WARN,
			     "mxfs: P-HB-RETIRE-AUTH-STOP node %u slot %d peer_slot=%u "
			     "step=%s closed=%d fenced=%d beat_exited=%d split=%d n=%d -- this "
			     "node's authority closed or its beat self-fenced while "
			     "the settlement waited on the context lock; the peer's "
			     "retiring slot is NOT written and stays RETIRE_PENDING "
			     "for a live node to settle",
			     ctx->local_node, ctx->local_slot, slot, step, closed,
			     fenced, beat_gone, (int)READ_ONCE(ctx->beat_split), n);
	}
	return true;
}

/*
 * Settle a RETIRE_PENDING record.  `rhb` holds the plain read that showed
 * the flag; on return it holds the sector's current image (a FUA confirm,
 * then whatever CAS landed, then a re-read if the CAS was lost).
 * Heartbeat-thread context, or the mount thread via
 * mxfs_disklock_retire_settle_slot (immediate = no grace).
 *
 * The key that must be gone is named by the record's own identity block,
 * failing that by the frozen death-time observation of this EXACT
 * incarnation.  Neither → UNKNOWN (blocker 3: an unnamed key is not "no
 * key"; publishing EMPTY there would destroy the only fencing evidence).
 * A valid identity that disagrees with a frozen observation of the same
 * incarnation is a protocol violation: UNKNOWN, loudly.  (design-consult
 * STOP-SHIP #2 blocker 2): a valid identity recording key 0 is NOT
 * "nothing to retire" — a clustered incarnation must have registered a
 * nonzero validated key, so key 0 is an invalid record: UNKNOWN, never
 * ABSENT (0.59.1 published such a record EMPTY on no evidence).  The only
 * settlements of a key-0 record are the departing mount's own
 * retire_complete_self under a single-node/override admission, and P305's
 * topology settle under single_node_exclusive.  Then the tri-state lookup
 * decides (the ASYNC callback for the monitor, the SYNC one for
 * an immediate settlement on the mount thread; there is no OWN):
 *   ABSENT                → CAS to EMPTY (consumable)
 *   PRESENT, in grace     → WAITING (monitor) / WITHDRAWN (immediate)
 *   PRESENT, past grace   → CAS to WITHDRAWN (fence pipeline owns it)
 *   UNKNOWN               → WAITING, forever if need be; escalate per grace
 */
static int hb_retire_settle(struct mxfs_disklock_ctx *ctx, uint32_t slot,
			    uint64_t off, struct mxfs_disklock_heartbeat *rhb,
			    bool immediate)
{
	struct mxfs_disklock_heartbeat *want;
	uint64_t key = 0, now, seen, grace;
	int kstate = MXFS_DISKLOCK_KEY_UNKNOWN;
	bool key_known = false, first_sight;
	const char *kreason;
	int rc;

	/* FUA confirm: the plain monitor read is cacheable. */
	DL_READ_NOLOCK(ctx, rc = hb_read_prio(ctx, off, rhb, sizeof(*rhb)));
	if (rc)
		return rc;
	if (!hb_retire_pending(ctx, rhb))
		return HB_RETIRE_CHANGED;

	/*
	 * A DRBD attachment's clean release is its retirement (MXFS_HB_FEAT_DRBD):
	 * there is no key to prove absent.  Both sides must be DRBD — this mount
	 * and the record's incarnation — and the record is published EMPTY from
	 * its exact image, so a record that moved in between is re-read, never
	 * overwritten.
	 */
	if (ctx->attach_drbd && hb_victim_drbd(rhb)) {
		rc = mxfs_disklock_retire_cas_empty(ctx, slot, rhb, NULL, NULL);
		mxfs_pal_log(rc == HB_RETIRE_EMPTY ? MXFS_LOG_INFO : MXFS_LOG_WARN,
			     "mxfs: P304-RETIRE-DRBD-CLEAN slot=%u node=%u inc=%llu "
			     "rc=%d split=%d -- a DRBD incarnation's clean release "
			     "(written after its durable unmount record)%s",
			     slot, rhb->node_id, (unsigned long long)rhb->epoch, rc,
			     (int)READ_ONCE(ctx->beat_split),
			     rc == HB_RETIRE_EMPTY ? "; slot published EMPTY" :
			     "; not settled this pass");
		return rc;
	}

	{
		const struct mxfs_disklock_ident_obs *o = &ctx->ident_obs[slot];
		bool ident_ok = mxfs_hb_identity_valid(rhb, slot);
		bool obs_ok;

		dl_ctx_lock(ctx);
		obs_ok = o->valid && !o->conflict && o->node == rhb->node_id &&
			 inc_eq(o->epoch, rhb->epoch);
		if (ident_ok && obs_ok && o->key != rhb->ident.pr_key) {
			mxfs_pal_log(MXFS_LOG_ERR,
				     "mxfs: P304-RETIRE-KEY-CONFLICT slot=%u node=%u "
				     "inc=%llu ident_key=0x%llx frozen_key=0x%llx -- the "
				     "release record and the frozen observation name "
				     "different keys for one incarnation; the key is "
				     "UNKNOWN (this record will never be published EMPTY "
				     "on that evidence)",
				     slot, rhb->node_id, (unsigned long long)rhb->epoch,
				     (unsigned long long)rhb->ident.pr_key,
				     (unsigned long long)o->key);
			kreason = "key-conflict";
		} else if (ident_ok) {
			key = rhb->ident.pr_key;
			key_known = true;
			kreason = "ident";
		} else if (obs_ok) {
			key = o->key;
			key_known = true;
			kreason = "frozen-obs";
		} else {
			kreason = "unnamed";
		}
		dl_ctx_unlock(ctx);
	}
	if (key_known && key == 0) {
		/* (blocker 2): the record's identity names key 0.  A
		 * clustered incarnation never has key 0 (fence-capability
		 * admission requires a registered key), so this is not "no key to
		 * retire" — it is a record nobody can prove anything about. */
		kstate = MXFS_DISKLOCK_KEY_UNKNOWN;
		kreason = "key0-invalid";
	} else if (key_known && !immediate) {
		/* monitor: the async table decides PRESENT (grace/WITHDRAWN);
		 * anything else goes to the settle worker below (D1). */
		mxfs_disklock_key_state_fn fn = ctx->key_state_fn;

		if (fn) {
			kstate = fn(ctx->key_state_data, key);
			if (kstate < MXFS_DISKLOCK_KEY_ABSENT ||
			    kstate > MXFS_DISKLOCK_KEY_UNKNOWN)
				kstate = MXFS_DISKLOCK_KEY_UNKNOWN;
		} else {
			kreason = "no-key-state-fn";
		}
	}

	want = mxfs_pal_alloc(sizeof(*want));
	if (!want)
		return -ENOMEM;
	*want = *rhb;

	now = mxfs_pal_time_ms();
	dl_ctx_lock(ctx);
	first_sight = ctx->retire_seen_ms[slot] == 0 ||
		      ctx->retire_seen_node[slot] != rhb->node_id ||
		      !inc_eq(ctx->retire_seen_epoch[slot], rhb->epoch);
	if (first_sight) {
		ctx->retire_seen_ms[slot]    = now;
		ctx->retire_seen_node[slot]  = rhb->node_id;
		ctx->retire_seen_epoch[slot] = rhb->epoch;
		ctx->retire_unknown_log_ms[slot] = 0;
	}
	seen = ctx->retire_seen_ms[slot];
	dl_ctx_unlock(ctx);
	if (first_sight)
		mxfs_pal_log(MXFS_LOG_DEBUG,
			     "mxfs: P304-RETIRE-PENDING-SEEN slot=%u node=%u inc=%llu "
			     "key=0x%llx state=%s via=%s immediate=%d -- clean release "
			     "awaiting proof that its PR key is retired",
			     slot, rhb->node_id, (unsigned long long)rhb->epoch,
			     (unsigned long long)key, hb_key_state_name(kstate),
			     kreason, immediate);

	/*
	 * (0.61.0, D1): the destructive EMPTY publication is never made
	 * here from a table answer.  A key the monitor's table does not show
	 * PRESENT (ABSENT candidate or UNKNOWN) is handed to the settle worker,
	 * which proves absence with a fresh bracket under the departure mutex
	 * and CASes inside that proof; the mount thread (immediate) does the
	 * same inline.  PRESENT from the table keeps the grace/WITHDRAWN rule.
	 */
	if (key_known && key != 0 &&
	    (immediate || kstate != MXFS_DISKLOCK_KEY_PRESENT)) {
		if (!ctx->settle_absent_fn) {
			kreason = "no-settle-fn";
			kstate = MXFS_DISKLOCK_KEY_UNKNOWN;
		} else {
			rc = ctx->settle_absent_fn(ctx->settle_absent_data, slot, key,
						   rhb, immediate);
			if (rc == MXFS_DISKLOCK_RETIRE_PRESENT) {
				kstate = MXFS_DISKLOCK_KEY_PRESENT;   /* fall to the rule */
			} else if (rc == HB_RETIRE_WAITING && !immediate) {
				kstate = MXFS_DISKLOCK_KEY_UNKNOWN;   /* enqueued: the
													   * UNKNOWN arm below
													   * keeps the stalled
													   * escalation */
			} else {
				goto out;   /* EMPTY / CHANGED / WAITING (no proof) / <0 */
			}
		}
	}

	if (kstate == MXFS_DISKLOCK_KEY_UNKNOWN) {
		/*
		 * No PR evidence either way: never EMPTY (would publish a
		 * consumable slot beside a possibly write-capable registration),
		 * never WITHDRAWN (would age a lack of evidence into a recovery
		 * action that assumes a usable PR context).  The record stays
		 * RETIRE_PENDING; the admission barrier holds on it; say so once
		 * per grace so a stalled departure is diagnosable.
		 */
		if (now - seen >= MXFS_DISKLOCK_RETIRE_GRACE_MS &&
		    now - ctx->retire_unknown_log_ms[slot] >=
			MXFS_DISKLOCK_RETIRE_GRACE_MS) {
			ctx->retire_unknown_log_ms[slot] = now;
			mxfs_pal_log(MXFS_LOG_ERR,
				     "mxfs: P304-RETIRE-UNKNOWN-STALLED slot=%u node=%u "
				     "inc=%llu key=0x%llx via=%s waited=%llu ms -- the PR "
				     "key cannot be classified from this node (no PR "
				     "context, READ KEYS failing, truncated view, our own "
				     "registration or the fencing reservation not in "
				     "force, or an unnamed key); the record stays "
				     "RETIRE_PENDING, this slot is NOT consumable and "
				     "admission holds on it until a node with PR "
				     "evidence settles it",
				     slot, rhb->node_id, (unsigned long long)rhb->epoch,
				     (unsigned long long)key, kreason,
				     (unsigned long long)(now - seen));
		}
		rc = HB_RETIRE_WAITING;
		goto out;
	}

	/* PRESENT */
	grace = immediate ? MXFS_DISKLOCK_RETIRE_MOUNT_GRACE_MS :
			    MXFS_DISKLOCK_RETIRE_GRACE_MS;
	if (now - seen < grace) {
		/*
		 * D-0965: the mount thread used to withdraw a PRESENT key at once
		 * ("settle NOW rather than admit and wait").  Measured 2/2 laps on
		 * the 2-node TCP rig (s49ctl): the key was PRESENT because the
		 * record's own host was remounting in the same boot and had just
		 * re-registered the identical per-boot key, 0.2-3 s before it
		 * could settle its predecessor's record; the peer stamped the
		 * record WITHDRAWN 817 ms after first sight, froze the predecessor
		 * as a victim and PREEMPT-AND-ABORTed the key, which removed the
		 * live successor's registration and refused its mount
		 * (P303-FENCECAP-SELFABSENT).  The target cannot tell "the
		 * departure never unregistered" from "the successor registered the
		 * same key", and the live-member guard cannot see a successor that
		 * has not claimed a slot yet.  What safety requires is only that
		 * this mount does not go writable beside the registration: hold
		 * admission (P-ADMIT-RETIRE-PENDING-HELD, the barrier re-sweeps)
		 * and give the same first-sight grace the monitor gives; a
		 * successor settles EMPTY within a second, a departure that truly
		 * never finished is withdrawn after the grace as before.  Ruled by
		 * design consult (design review, 2026-09-18): expiry authorises recovery,
		 * it proves nothing; the grace starts at first sight and is never
		 * reset by a barrier round.  The mount thread's grace is the
		 * shorter MXFS_DISKLOCK_RETIRE_MOUNT_GRACE_MS: its wait, the
		 * withdraw's fence and the replay must all fit the admission
		 * barrier's bound (measured: the full grace expired at 29.3 s of
		 * the 30 s bound; see the constant).
		 */
		if (immediate &&
		    now - ctx->retire_present_log_ms[slot] >= grace) {
			ctx->retire_present_log_ms[slot] = now;
			mxfs_pal_log(MXFS_LOG_WARN,
				     "mxfs: P304-RETIRE-PRESENT-GRACE slot=%u node=%u "
				     "inc=%llu key=0x%llx via=%s seen=%llu ms ago -- the "
				     "key is still registered after a clean release; a "
				     "same-boot successor re-registers the identical key "
				     "before it can settle this record, so admission is "
				     "held for the grace instead of withdrawing and "
				     "fencing at once",
				     slot, rhb->node_id, (unsigned long long)rhb->epoch,
				     (unsigned long long)key, kreason,
				     (unsigned long long)(now - seen));
		}
		rc = HB_RETIRE_WAITING;
		goto out;
	}

	/* Key still present past the grace (or the mount thread is not
	 * willing to wait beside it): the departure never finished.  Hand the
	 * record to the withdraw pipeline — fence the key, replay the
	 * (clean) slice, purge the slot.  Only `flags` moves. */
	want->flags = MXFS_DISKLOCK_FLAG_WITHDRAWN;
	hb_ident_rebind(want, slot);
	dl_ctx_lock(ctx);
	/* the authority again, after the lock wait and just before the write
	 * (BEAT-SPLIT-2, A2) */
	if (hb_retire_auth_stop(ctx, slot, "withdrawn")) {
		dl_ctx_unlock(ctx);
		rc = HB_RETIRE_WAITING;
		goto out;
	}
	rc = hb_caw(ctx, HB_CAW_OP_WITHDRAWN, "withdrawn", off, rhb, want);
	dl_ctx_unlock(ctx);
	if (rc == -EOPNOTSUPP) {
		hb_cas_nocaw(ctx, slot, "withdrawn");
		rc = HB_RETIRE_WAITING;
	} else if (rc == 0) {
		mxfs_pal_log(MXFS_LOG_ERR,
			     "mxfs: P304-RETIRE-EXPIRED-WITHDRAWN slot=%u node=%u "
			     "inc=%llu key=0x%llx via=%s immediate=%d after %llu ms -- "
			     "the PR key is still registered; stamping WITHDRAWN so "
			     "the cluster fences the key and recovers the slot",
			     slot, rhb->node_id, (unsigned long long)rhb->epoch,
			     (unsigned long long)key, kreason, immediate,
			     (unsigned long long)(now - seen));
		*rhb = *want;
		ctx->retire_seen_ms[slot] = 0;
		rc = HB_RETIRE_WITHDRAWN;
	} else if (rc == -EAGAIN) {
		rc = hb_retire_reread(ctx, off, rhb);
	} else {
		mxfs_pal_log(MXFS_LOG_WARN,
			     "mxfs: P304-RETIRE-EXPIRE-WRITEFAIL slot=%u rc=%d -- "
			     "retrying next lap", slot, rc);
	}
out:
	mxfs_pal_free(want);
	return rc;
}

int mxfs_disklock_retire_settle_slot(struct mxfs_disklock_ctx *ctx,
				     uint32_t slot, bool immediate)
{
	struct mxfs_disklock_heartbeat *rhb;
	uint64_t off;
	int rc;

	if (!ctx || !ctx->dev || slot >= MXFS_DISKLOCK_HB_SLOTS)
		return -EINVAL;
	rhb = mxfs_pal_alloc(sizeof(*rhb));
	if (!rhb)
		return -ENOMEM;
	off = ctx->base_offset + (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;
	DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read_prio(ctx->dev, off, rhb,
							 sizeof(*rhb)));
	if (rc == 0 && !hb_retire_pending(ctx, rhb))
		rc = -ENOENT;
	if (rc == 0)
		rc = hb_retire_settle(ctx, slot, off, rhb, immediate);
	mxfs_pal_free(rhb);
	return rc;
}

/*
 * (#92): derive THIS tenancy's provenance from the record the
 * claim is about to consume, and remember it in ctx->own_prov for every
 * subsequent own-record write of this incarnation.  Called with the claim
 * identity (local_node, fs_gen, epoch) already final.
 *
 *   own-stamp reclaim (pass 1)      → predecessor is our own DIRTY record:
 *                                     continue the seq (peers' lineage
 *                                     windows must exclude it), chain = 0,
 *                                     no prev stamp.
 *   fresh claim of a clean EMPTY    → prev = the released stamp,
 *   with valid provenance             seq = prev.seq + 1,
 *                                     chain = min(prev.chain + 1, cap).
 *   anything else (garbage, foreign
 *   generation, zeroed, pre-carve)  → RANDOM 64-bit seq restart, chain 0.
 */
static void hb_prov_derive(struct mxfs_disklock_ctx *ctx,
			   const struct mxfs_disklock_heartbeat *consumed,
			   bool fresh_claim)
{
	struct mxfs_hb_provenance *pv = &ctx->own_prov;

	memset(pv, 0, sizeof(*pv));
	pv->magic = MXFS_HB_PROV_MAGIC;
	if (!fresh_claim && hb_prov_valid(consumed)) {
		pv->slot_seq  = consumed->prov.slot_seq + 1;
		pv->chain_len = 0;
	} else if (fresh_claim &&
		   consumed->magic == MXFS_DISKLOCK_MAGIC &&
		   consumed->flags == MXFS_DISKLOCK_FLAG_EMPTY &&
		   !hb_gen_foreign(ctx, consumed) &&
		   hb_prov_valid(consumed)) {
		pv->prev_node  = (uint32_t)consumed->node_id;
		pv->prev_epoch = (uint64_t)consumed->epoch;
		pv->slot_seq   = consumed->prov.slot_seq + 1;
		pv->chain_len  = consumed->prov.chain_len < MXFS_HB_PROV_CHAIN_CAP ?
				 consumed->prov.chain_len + 1 :
				 MXFS_HB_PROV_CHAIN_CAP;
	} else {
		mxfs_pal_get_random_bytes(&pv->slot_seq, sizeof(pv->slot_seq));
		pv->chain_len = 0;
	}
	pv->crc32c = hb_prov_crc(ctx->fs_gen, ctx->local_node, ctx->epoch, pv);
}

/*
 * ── DURABLE RECOVERY DESCRIPTOR — parsing side ──────────────────
 *
 * See the state-machine comment above MXFS_RECOV_DESC_MAGIC in disklock.h.
 * Three predicates, deliberately different in strictness:
 *
 *   recov_desc_of()      the STRICT reader.  Returns the descriptor only when
 *                        it is a RECOVERY_GUARD record carrying a descriptor
 *                        of a version we understand whose crc validates
 *                        against the record's (victim) identity.  Everything
 *                        that INTERPRETS the recovery — stage tests, owner
 *                        tests, takeover — must use this.
 *   recov_lease_covers_{node,inc}()
 *                        the CONSERVATIVE freeze test.  True for any sector
 *                        that even claims to carry a descriptor, including a
 *                        torn one or one written by a future protocol
 *                        generation.  Everything that would DESTROY or REUSE
 *                        the slot must use this: refusing to act on a
 *                        descriptor we cannot read is correct (the slice
 *                        underneath is mid-recovery), guessing is not.
 *   recov_desc_names_{node,inc}()
 *                        strict identity test, for resolving "whose slot is
 *                        this?" — a torn descriptor names nobody.  The _inc
 *                        form is the AUTHORITATIVE one (required incarnation
 *                        match); _node is for callers whose authority comes
 *                        from elsewhere.  There is deliberately no
 *                        optional-epoch form: zero is never a wildcard.
 *
 * The crc binds the descriptor to the record's identity triple exactly as
 * hb_feature_crc binds the feature block, so a descriptor payload spliced
 * next to a different victim's header never validates.
 */
static uint32_t recov_desc_crc(uint32_t fs_gen, mxfs_node_id_t node_id,
			       mxfs_epoch_t epoch,
			       const struct mxfs_recov_desc *d)
{
	struct {
		uint32_t fs_gen;
		uint32_t node_id;
		uint64_t epoch;
	} __attribute__((packed)) id;
	uint32_t crc;

	id.fs_gen  = fs_gen;
	id.node_id = (uint32_t)node_id;
	id.epoch   = (uint64_t)epoch;
	/* Bytes 0..75: every descriptor field except the crc itself.  The
	 * structure is naturally aligned end to end (asserted in disklock.h), so
	 * this covers no padding. */
	crc = mxfs_pal_crc32c(~0U, d, offsetof(struct mxfs_recov_desc, crc32c));
	return mxfs_pal_crc32c(crc, &id, sizeof(id));
}

static bool recov_desc_present(const struct mxfs_disklock_heartbeat *hb)
{
	return hb->magic == MXFS_DISKLOCK_MAGIC &&
	       hb->flags == MXFS_DISKLOCK_FLAG_RECOVERY_GUARD &&
	       hb->recov.desc.magic == MXFS_RECOV_DESC_MAGIC;
}

static const struct mxfs_recov_desc *
recov_desc_of(const struct mxfs_disklock_heartbeat *hb)
{
	const struct mxfs_recov_desc *d = &hb->recov.desc;

	if (!recov_desc_present(hb))
		return NULL;
	if (d->version != MXFS_RECOV_DESC_VERSION)
		return NULL;            /* a generation we do not speak */
	if (d->crc32c != recov_desc_crc(hb->fs_gen, hb->node_id, hb->epoch, d))
		return NULL;
	/*
	 * (§6.2): the owner kind and the owner slot must agree.  A
	 * bootstrap owner has NO slot (MXFS_RECOV_NO_SLOT); a member owner's
	 * slot is in range (0 = unowned / relinquished is in range too).  A
	 * descriptor that contradicts itself is not a descriptor we act on —
	 * it fails closed exactly like a bad crc.
	 */
	if (d->flags & MXFS_RECOV_F_OWNER_BOOTSTRAP) {
		if (d->owner_slot != MXFS_RECOV_NO_SLOT)
			return NULL;
	} else if (d->owner_slot >= MXFS_DISKLOCK_HB_SLOTS) {
		return NULL;
	}
	return d;
}

/*
 * every owner-field write goes through here so the owner kind
 * (MXFS_RECOV_F_OWNER_BOOTSTRAP) and owner_slot can never disagree, and an
 * ordinary member taking a bootstrap owner's descriptor over clears the kind.
 */
static void recov_desc_set_owner_slot(const struct mxfs_disklock_ctx *ctx,
				      struct mxfs_recov_desc *d)
{
	if (ctx->owner_bootstrap) {
		d->owner_slot = MXFS_RECOV_NO_SLOT;
		d->flags |= MXFS_RECOV_F_OWNER_BOOTSTRAP;
	} else {
		d->owner_slot = (uint16_t)ctx->local_slot;
		d->flags &= ~MXFS_RECOV_F_OWNER_BOOTSTRAP;
	}
}

/*
 * the terminal outcome record (disklock.h) gets the SAME identity
 * binding as the descriptor — crc32c over its own bytes folded with the
 * sector's {fs_gen, node_id, epoch} — so an outcome spliced next to a
 * different victim's header never validates.
 */
static uint32_t recov_outcome_crc(uint32_t fs_gen, mxfs_node_id_t node_id,
				  mxfs_epoch_t epoch,
				  const struct mxfs_recov_outcome *oc)
{
	struct {
		uint32_t fs_gen;
		uint32_t node_id;
		uint64_t epoch;
	} __attribute__((packed)) id;
	uint32_t crc;

	id.fs_gen  = fs_gen;
	id.node_id = (uint32_t)node_id;
	id.epoch   = (uint64_t)epoch;
	crc = mxfs_pal_crc32c(~0U, oc, offsetof(struct mxfs_recov_outcome, crc32c));
	return mxfs_pal_crc32c(crc, &id, sizeof(id));
}

/*
 * The STRICT outcome reader.  Returns the outcome record only when the
 * sector is a RECOVERY_GUARD record and the outcome bytes carry our magic,
 * a version we speak, and a crc that validates against the record's victim
 * identity.  A descriptor written by a build that never had outcome records
 * presents zeroed bytes here and reads as "no outcome", never as garbage.
 */
static const struct mxfs_recov_outcome *
recov_outcome_of(const struct mxfs_disklock_heartbeat *hb)
{
	const struct mxfs_recov_outcome *oc = &hb->recov.outcome;

	if (!recov_desc_present(hb))
		return NULL;
	if (oc->magic != MXFS_RECOV_OUTCOME_MAGIC)
		return NULL;
	if (oc->version != MXFS_RECOV_OUTCOME_VERSION)
		return NULL;
	if (oc->crc32c != recov_outcome_crc(hb->fs_gen, hb->node_id,
					    hb->epoch, oc))
		return NULL;
	return oc;
}

/*
 * (ruling item 8): distinguish "no outcome was ever written" (all
 * zero — the intent-quarantine path and pre-outcome builds) from "an outcome
 * was written but does not validate" (torn/corrupt — must fail closed).
 * recov_outcome_of() answers "valid?"; this answers "any bytes at all?".
 */
static bool recov_outcome_present(const struct mxfs_disklock_heartbeat *hb)
{
	const unsigned char *p = (const unsigned char *)&hb->recov.outcome;
	size_t i;

	for (i = 0; i < sizeof(hb->recov.outcome); i++)
		if (p[i])
			return true;
	return false;
}

/*
 * (D-0493): is this heartbeat record a TERMINAL RECOVERY GUARD — the
 * recovery owner's durable "this slice will never be recovered" verdict that
 * a live cluster runs beside until operator repair?  Contract in disklock.h.
 *
 * The same identity binding as closure_gate_predicate, without a disklock
 * context (the survivor scan runs before one exists): the descriptor must be
 * a RECOVERY_GUARD record of THIS filesystem generation, crc-bound to the
 * sector's own {fs_gen, node, epoch}, naming this very slot and the record's
 * own tuple as the victim, QUARANTINED, and carrying an outcome that either
 * validates as a canonical TERMINAL_REFUSED verdict (0) or is the exact
 * legacy all-zero region of the intent-path quarantine (-ENODATA; terminal,
 * no domain evidence — the admission barrier terminalizes it FSWIDE).  A
 * QUARANTINED descriptor whose outcome bytes are non-zero but do not
 * validate is a torn verdict (-EBADMSG) and every consumer fails closed on
 * it.  -EAGAIN is a live (sub-terminal) descriptor — a victim, not a
 * verdict.
 */
int mxfs_hb_terminal_guard_classify(const struct mxfs_disklock_heartbeat *hb,
				    uint32_t slot, uint32_t fs_gen,
				    const struct mxfs_recov_outcome **oc_out)
{
	const struct mxfs_recov_desc *d;
	const struct mxfs_recov_outcome *oc;

	if (oc_out)
		*oc_out = NULL;
	if (!hb || !recov_desc_present(hb))
		return -ENOENT;
	if (hb->fs_gen != fs_gen)
		return -ESTALE;
	d = recov_desc_of(hb);
	if (!d)
		return -EPROTO;
	if (d->victim_slot != (uint16_t)slot ||
	    d->victim_node != hb->node_id ||
	    !inc_eq(d->victim_epoch, hb->epoch) ||
	    d->victim_fs_gen != hb->fs_gen)
		return -EPROTO;
	if (!(d->flags & MXFS_RECOV_F_QUARANTINED))
		return -EAGAIN;
	oc = recov_outcome_of(hb);
	if (!oc)
		return recov_outcome_present(hb) ? -EBADMSG : -ENODATA;
	if (oc->victim_slot != (uint16_t)slot ||
	    oc->outcome != MXFS_RECOV_OUTCOME_TERMINAL_REFUSED ||
	    (oc->domain_kind != MXFS_RECOV_DOMAIN_FSWIDE &&
	     oc->domain_kind != MXFS_RECOV_DOMAIN_AG_MASK) ||
		(oc->domain_kind == MXFS_RECOV_DOMAIN_FSWIDE && oc->ag_mask != 0) ||
		(oc->domain_kind == MXFS_RECOV_DOMAIN_AG_MASK && oc->ag_mask == 0))
		return -EBADMSG;
	if (oc_out)
		*oc_out = oc;
	return 0;
}

/*
 * (item 5 increment 2): the STRICT obligation-record reader, same
 * shape as recov_outcome_of — the record counts only on a descriptor sector,
 * with our magic/version and a crc that validates against the sector's
 * victim identity (recov_obl.h: mxfs_recov_obl_rec_check).  A sector written
 * by a build that never had the record presents zeroes and reads as "no
 * record"; anything else that fails is "present but invalid", which every
 * consumer must treat as QUARANTINE, never as count 0 (ruling STOP-SHIP 4).
 */
static const struct mxfs_recov_obl *
recov_obl_of(const struct mxfs_disklock_heartbeat *hb)
{
	const struct mxfs_recov_obl *ob = &hb->recov.obl;

	if (!recov_desc_present(hb))
		return NULL;
	if (mxfs_recov_obl_rec_check(ob, hb->fs_gen, (uint32_t)hb->node_id,
				     (uint64_t)hb->epoch, NULL))
		return NULL;
	return ob;
}

static bool recov_obl_present(const struct mxfs_disklock_heartbeat *hb)
{
	const unsigned char *p = (const unsigned char *)&hb->recov.obl;
	size_t i;

	for (i = 0; i < sizeof(hb->recov.obl); i++)
		if (p[i])
			return true;
	return false;
}

/* 0.85.0: the OPEN-obligation observer (defined with the proof code). */
static bool recov_obl_observe(struct mxfs_disklock_ctx *ctx, int slot,
			      const struct mxfs_disklock_heartbeat *hb,
			      uint64_t obs_ms);
/* the freeze proof's view of one read slot (defined with the proof code) */
static void oblp_view_fill(const struct mxfs_disklock_ctx *ctx, uint32_t slot,
			   const struct mxfs_disklock_heartbeat *hb,
			   struct mxfs_disklock_oblp_view *v);

/*
 * (design-consult ruling Q2/Q5.1): the STRUCTURAL verdict of one already-read
 * heartbeat sector — the single place that decides what a sector's recovery
 * object structurally IS, so the monitor and the synchronous readers cannot
 * disagree about it.  Semantic validation (outcome kinds, reasons, AG-mask
 * validity for the mounted filesystem) is XFS-layer policy and lives behind
 * the outcome callback; nothing of that sort belongs here.
 *
 * Two gates were missing from every consumer except the pending sweep and are
 * added here so ALL of them inherit them:
 *
 *   - the GENERATION gate, FIRST.  A sector whose fs_gen is not ours is a
 *     pre-mkfs ghost: it is outside this filesystem's recovery namespace, so
 *     it is neither a verdict nor corruption of one.  Measured a
 *     ghost record quarantined a freshly-formatted filesystem because this
 *     reader looked at its bytes at all.
 *   - the DESCRIPTOR IDENTITY gate.  The descriptor crc binds the SECTOR's
 *     {fs_gen, node_id, epoch}, which travel with a byte-copied record, so
 *     victim_slot is the only binding to the slot the sector was read from.
 *     A misplaced record must not be read as this slot's verdict.
 */
static int recov_outcome_structural(const struct mxfs_disklock_ctx *ctx,
				    const struct mxfs_disklock_heartbeat *hb,
				    int slot,
				    const struct mxfs_recov_outcome **oc_out)
{
	const struct mxfs_recov_desc *d;
	const struct mxfs_recov_outcome *oc;

	if (oc_out)
		*oc_out = NULL;

	if (!recov_desc_present(hb)) {
		/* No descriptor of ours.  A foreign-generation sector that carries
		 * one still reports -ESTALE rather than -ENOENT: "wrong generation"
		 * is evidence, "nothing there" is not. */
		return hb_gen_foreign(ctx, hb) && hb->recov.desc.magic ==
				MXFS_RECOV_DESC_MAGIC ? -ESTALE : -ENOENT;
	}
	if (hb_gen_foreign(ctx, hb))
		return -ESTALE;
	d = recov_desc_of(hb);
	if (!d)
		return -EPROTO;         /* descriptor bytes present but unparseable */
	if (d->victim_slot != (uint16_t)slot)
		return -EPROTO;         /* misplaced/copied record: names another slot */
	if (!(d->flags & MXFS_RECOV_F_QUARANTINED))
		return -EAGAIN;         /* live descriptor, no verdict yet */
	oc = recov_outcome_of(hb);
	if (oc) {
		if (oc_out)
			*oc_out = oc;
		return 0;
	}
	/* QUARANTINED with no valid outcome: intent-path quarantine wrote no
	 * outcome bytes at all (-ENODATA — terminal, but no domain evidence);
	 * anything nonzero that fails validation is corruption the consumer
	 * must fail closed on (-EBADMSG, ruling item 8). */
	return recov_outcome_present(hb) ? -EBADMSG : -ENODATA;
}

/*
 * ── Descriptor victim identification: TWO APIs, never one optional epoch ────
 *
 * An optional-epoch argument recreates exactly the wildcard bug this work
 * exists to kill (ruling Q3: "prefer separate APIs for 'inspect a legacy or
 * empty record' vs 'prove a live incarnation'"), so the node-scoped and the
 * incarnation-scoped questions are separate functions and every caller must
 * state which one it means.
 *
 * _node() is NON-AUTHORITATIVE: "is this slot's descriptor about that node at
 * all?".  Legitimate only where the caller's authority comes from elsewhere —
 * e.g. a purge already justified by independent fencing/protocol proof.  It
 * may NEVER gate replay, descriptor adoption, fence certification or recovery
 * advancement.
 *
 * _inc() is the AUTHORITATIVE test: this descriptor names exactly that
 * (node, incarnation).  Zero on either side is a refusal.
 */
static bool recov_desc_names_node(const struct mxfs_disklock_heartbeat *hb,
				  mxfs_node_id_t node)
{
	const struct mxfs_recov_desc *d = recov_desc_of(hb);

	return d && d->victim_node == node;
}

static bool recov_desc_names_inc(const struct mxfs_disklock_heartbeat *hb,
				 mxfs_node_id_t node, mxfs_epoch_t epoch)
{
	const struct mxfs_recov_desc *d = recov_desc_of(hb);

	return d && d->victim_node == node && inc_eq(d->victim_epoch, epoch);
}

static bool recov_lease_covers_node(const struct mxfs_disklock_heartbeat *hb,
				    mxfs_node_id_t node)
{
	if (!recov_desc_present(hb))
		return false;
	/* Present but unreadable: the sector IS a recovery lease and this is the
	 * victim's own slot, so it can only be about this victim.  Treat it as
	 * covering — frozen until someone who can read it finishes the job. */
	if (!recov_desc_of(hb))
		return true;
	return recov_desc_names_node(hb, node);
}

static bool recov_lease_covers_inc(const struct mxfs_disklock_heartbeat *hb,
				   mxfs_node_id_t node, mxfs_epoch_t epoch)
{
	if (!recov_desc_present(hb))
		return false;
	if (!recov_desc_of(hb))
		return true;            /* unreadable lease on the victim's own slot */
	return recov_desc_names_inc(hb, node, epoch);
}

/*
 * The split broadcast predicate (design-consult ruling, rule 3).
 *
 * "The slot no longer carries the dead stamp" used to mean BOTH "the victim
 * is fenced" AND "the victim's grants have been released" — one bit carrying
 * two independent facts.  With the descriptor, a fenced victim's slot reads
 * RECOVERY_GUARD while its authority is deliberately held frozen, so the
 * ONLY transition that may release a peer's deferred local purge is the
 * final zeroing (CONSUMABLE).
 */
static bool hb_still_dead_stamp(const struct mxfs_disklock_heartbeat *hb,
				mxfs_node_id_t pn, mxfs_epoch_t pe)
{
	if (hb->magic != MXFS_DISKLOCK_MAGIC)
		return false;                       /* zeroed => CONSUMABLE */
	/*
	 * A pending incarnation we never observed (pe == 0: we marked the slot
	 * pending without ever having seen a fresh heartbeat from it) degrades to
	 * the node-scoped test.  That direction is the safe one HERE: a true only
	 * keeps the deferred local purge armed, and the CONSUMABLE zeroing at the
	 * end of recovery releases the barrier regardless of this predicate.
	 */
	if (!inc_valid(pe))
		return hb->node_id == pn || recov_lease_covers_node(hb, pn);
	/*
	 * The victim's own stamp intact — now a REQUIRED match.  A same-node
	 * record at a DIFFERENT incarnation is a SUCCESSOR tenancy, not our
	 * victim: the node rejoined and its own mount replayed the slice, so the
	 * barrier must lift.  That is the designed rejoin release, and it only
	 * became real once incarnations stopped being a constant zero.
	 */
	if (hb->node_id == pn && inc_eq(hb->epoch, pe))
		return true;
	/*
	 * (D-RECOV-ZERO-EPOCH-DESCRIPTOR-AUTHORITY-UNPROVEN, chain-9
	 * s436i on 0.41.10): a same-node record whose incarnation is NOT VALID
	 * (zero) is not a successor tenancy — no claim ever publishes epoch 0
	 * (hb_draw_incarnation fails closed), so it is a torn/stale/pre-0.11.420
	 * image of OUR victim.  Reading it as "the node rejoined and replayed"
	 * released the deferred purge on all 31 survivors two seconds after the
	 * death (P163-RECOVERED with NO replay, pending marker cleared, every
	 * later acquire -ENODATA): the victim's slice was abandoned and its
	 * grants purged.  Keep the barrier armed; the successor arm below needs
	 * a VALID different incarnation.
	 */
	if (hb->node_id == pn && !inc_valid(hb->epoch))
		return true;
	return recov_lease_covers_inc(hb, pn, pe); /* fenced, recovery in flight */
}

/*
 * self-fence probe: re-read the on-disk MXFS superblock and compare
 * its fs_uuid against the volume this mount belongs to.  Returns 1 if the
 * device was re-formatted under us (fence!), 0 if identity still matches,
 * negative on I/O error (do NOT fence on transient read failure).  `buf`
 * is a caller-provided 512-byte sector buffer (the super's magic and
 * fs_uuid both live in the first sector of the device).
 */
static int fs_identity_changed(struct mxfs_disklock_ctx *ctx, void *buf)
{
	const struct mxfs_ondisk_super *sup = buf;
	int rc;

	rc = hb_read_prio(ctx, 0, buf, MXFS_DISKLOCK_RECORD_SIZE);
	if (rc < 0)
		return rc;

	if (sup->magic != MXFS_FORMAT_MAGIC)
		return 1;       /* super destroyed/replaced — not our volume */
	if (memcmp(sup->fs_uuid, ctx->fs_uuid, 16) != 0)
		return 1;       /* re-mkfs'd: new uuid */
	return 0;
}

/*
 * Find a lock record slot for a resource+owner.
 * Uses linear probing from the hash base.
 *
 * Returns the slot index if found, or -1 if not found.
 * If not found and empty_out is non-NULL, *empty_out is set to the
 * first empty slot encountered (for insertion).
 */
static int find_lock_slot(struct mxfs_disklock_ctx *ctx,
			   const struct mxfs_resource_id *resource,
			   mxfs_node_id_t owner, int *empty_out)
{
	uint32_t base = resource_hash(resource) % MXFS_DISKLOCK_MAX_SLOTS;
	uint8_t buf[512];
	int first_empty = -1;
	int result = -1;
	uint32_t i;

	for (i = 0; i < MXFS_DISKLOCK_MAX_SLOTS; i++) {
		uint32_t slot = (base + i) % MXFS_DISKLOCK_MAX_SLOTS;
		uint64_t offset = lock_slot_offset(ctx, slot);
		struct mxfs_disklock_record *rec;
		int rc;

		rc = read_sector(ctx, offset, buf);
		if (rc < 0)
			break;

		rec = (struct mxfs_disklock_record *)buf;

		if (rec->magic != MXFS_DISKLOCK_MAGIC ||
		    rec->flags != MXFS_DISKLOCK_FLAG_ACTIVE) {
			if (first_empty < 0)
				first_empty = (int)slot;
			/* Linear probing: no record past first gap */
			break;
		}

		if (resource_equal(&rec->resource, resource) &&
		    rec->owner == owner) {
			result = (int)slot;
			break;
		}
	}

	if (empty_out)
		*empty_out = first_empty;
	return result;
}

/*
 * Validate existing lockstate region by checking magic on the first heartbeat
 * record.  The lock-record half is checked only under dl_validate_lockrec:
 * no code path writes a lock record (mxfs_disklock_write_grant has no caller),
 * and on a COMPARE AND WRITE volume lock_slot_offset(ctx, 0) is CAW slot 0, so
 * a live slot there read as a corrupt lock record at every such mount.
 */
static int validate_lockstate(struct mxfs_disklock_ctx *ctx)
{
	uint8_t buf[512];
	struct mxfs_disklock_heartbeat *hb;
	struct mxfs_disklock_record *rec;
	int rc;

	/* Check first heartbeat slot */
	rc = read_sector(ctx, hb_slot_offset(ctx, 0), buf);
	if (rc < 0)
		return rc;

	hb = (struct mxfs_disklock_heartbeat *)buf;
	if (hb->flags == MXFS_DISKLOCK_FLAG_ACTIVE &&
	    hb->magic != MXFS_DISKLOCK_MAGIC) {
		mxfs_pal_log(MXFS_LOG_ERR,
			     "disklock: corrupt heartbeat at slot 0 "
			     "(magic=%08x, expected=%08x)",
			     hb->magic, MXFS_DISKLOCK_MAGIC);
		return -EIO;
	}

	if (!mxfs_dl_validate_lockrec)
		return 0;

	/* Check first lock record slot */
	rc = read_sector(ctx, lock_slot_offset(ctx, 0), buf);
	if (rc < 0)
		return rc;

	rec = (struct mxfs_disklock_record *)buf;
	if (rec->flags == MXFS_DISKLOCK_FLAG_ACTIVE &&
	    rec->magic != MXFS_DISKLOCK_MAGIC) {
		mxfs_pal_log(MXFS_LOG_ERR,
			     "disklock: corrupt lock record at slot 0 "
			     "(magic=%08x, expected=%08x)",
			     rec->magic, MXFS_DISKLOCK_MAGIC);
		return -EIO;
	}

	return 0;
}

/*
 * ── OWN-SLOT WRITES ARE COMPARE-AND-WRITE ───────────────────────────
 *
 * D-HB-BLIND-WRITE-CLOBBERS-RECOVERY-GUARD.  See the hb_img comment in
 * disklock.h for the defect; measured on the 32-node rig by
 * tests/hb_guard_clobber_probe.sh (guard destroyed 0.8 s after it was laid
 * into a live node's slot, victim logged nothing).
 *
 * Is `cur` still OUR live record?  Only we ever write this content: our
 * node_id, our mkfs generation, our mount incarnation, flags ACTIVE.  A
 * recovery guard keeps our node_id but moves `flags`; a purge zeroes the
 * sector; a successor claimant writes its own node_id.  So this predicate is
 * exactly "no foreign writer has touched our slot".
 */
static bool hb_own_record(const struct mxfs_disklock_ctx *ctx,
			  const struct mxfs_disklock_heartbeat *cur)
{
	return cur->magic == MXFS_DISKLOCK_MAGIC &&
	       cur->flags == MXFS_DISKLOCK_FLAG_ACTIVE &&
	       cur->node_id == ctx->local_node &&
	       cur->epoch == ctx->epoch &&
	       !hb_gen_foreign(ctx, cur);
}

/* Name what a foreign own-slot image is, for the self-fence log. */
static const char *hb_foreign_kind(const struct mxfs_disklock_ctx *ctx,
				   const struct mxfs_disklock_heartbeat *cur)
{
	if (cur->magic != MXFS_DISKLOCK_MAGIC)
		return "sector PURGED/zeroed (our slice was recovered and retired)";
	if (hb_gen_foreign(ctx, cur))
		return "foreign mkfs generation (device re-formatted under us)";
	if (cur->node_id != ctx->local_node)
		return "another node CLAIMED our slot";
	if (cur->flags == MXFS_DISKLOCK_FLAG_RECOVERY_GUARD)
		return "a survivor laid a RECOVERY GUARD on us -- our journal slice "
		       "is being replayed RIGHT NOW";
	if (cur->flags == MXFS_DISKLOCK_FLAG_WITHDRAWN)
		return "our record was stamped WITHDRAWN by someone else";
	if (cur->flags == MXFS_DISKLOCK_FLAG_RETIRE_PENDING)
		return "our record reads RETIRE_PENDING (our own release stamp)";
	if (cur->flags == MXFS_DISKLOCK_FLAG_EMPTY)
		return "our record reads EMPTY (retirement already completed)";
	if (cur->epoch != ctx->epoch)
		return "a different incarnation of this node owns the slot";
	return "unrecognised foreign image";
}

/*
 * Compare-and-write `want` into our own heartbeat slot from ctx->hb_img.
 *
 * Returns:
 *    0        written; hb_img now equals `want`.
 *   -EPERM    MISCOMPARE and the sector is NOT ours — a recovery/purge/
 *             successor owns it.  The caller MUST self-fence: everything we
 *             write from here on is pollution of a slice somebody else is
 *             replaying, and our exclusion has already been asserted.
 *   -EAGAIN   MISCOMPARE but the sector still holds OUR live record, i.e. our
 *             cached image had drifted (an earlier write whose completion we
 *             never saw did land).  Re-synced; the caller retries next cycle.
 *   <0        I/O error.  The write outcome is INDETERMINATE, so hb_img is
 *             invalidated and the next call re-establishes it by reading.
 *
 * A lost race is never retried in here: on -EAGAIN the content we would write
 * is already one cycle stale, and on -EPERM retrying is the bug.
 */
static int hb_cas_own_slot(struct mxfs_disklock_ctx *ctx, uint64_t off,
			   const struct mxfs_disklock_heartbeat *want,
			   struct mxfs_disklock_heartbeat *scratch,
			   uint64_t anchor_ms)
{
	int rc;

	/* Bootstrap / post-indeterminate: re-establish the compare source. */
	if (!ctx->hb_img_valid) {
		rc = hb_read_prio(ctx, off, scratch, sizeof(*scratch));
		if (rc < 0)
			return rc;
		if (!hb_own_record(ctx, scratch))
			return -EPERM;
		ctx->hb_img = *scratch;
		ctx->hb_img_valid = true;
	}

	/* bounded (HEARTBEAT I/O THAT A TARGET NEVER ANSWERS): -ETIMEDOUT or
	 * -EBUSY is outcome unknown, the indeterminate arm below */
	if (mxfs_pal_dbg_cas_nocaw(HB_CAW_OP_HEARTBEAT, "heartbeat"))
		rc = -EOPNOTSUPP;
	else
		rc = hb_io_run(ctx, HB_IO_BEAT, off, &ctx->hb_img, want,
			       sizeof(*want), anchor_ms);

	if (rc == -EOPNOTSUPP) {
		/*
		 * (0.60.0, review-#3 D7 companion): until 0.59.3 this arm
		 * read-verify-wrote the heartbeat — a CAS emulation with a window in
		 * which a peer's GUARD/settlement lands and is overwritten by our
		 * ACTIVE image.  A clustered RW mount is only admitted on a device
		 * whose lock-slot CAS is operational (P311, D-0359; the TCP
		 * transport is refused for clustered RW at the durability-domain
		 * admission), so this is runtime CAW loss, and the ruling is that
		 * it fails closed: no heartbeat lands, the lease runs out, and the
		 * peers fence us on the ordinary stale window.  Logged once.
		 */
		hb_cas_nocaw_locked(ctx, (uint32_t)ctx->local_slot, "heartbeat");
		goto indeterminate;
	}

	if (rc == 0) {
		ctx->hb_img = *want;
		return 0;
	}

	if (rc == -EAGAIN) {
		/* Somebody else wrote our sector.  Who? */
		int rrc = hb_read_prio(ctx, off, scratch, sizeof(*scratch));
		if (rrc < 0) {
			ctx->hb_img_valid = false;
			return rrc;
		}
		if (hb_own_record(ctx, scratch)) {
			/* Still ours: our cached image drifted, not a takeover. */
			ctx->hb_img = *scratch;
			ctx->hb_img_valid = true;
			mxfs_pal_log(MXFS_LOG_DEBUG,
			    "mxfs: P236-HB-CAS-RESYNC slot=%d node=%u -- own-slot CAS "
			    "MISCOMPARE but the sector still holds OUR live record "
			    "(ts=%llu); re-synced the compare image and retrying. This "
			    "means a previous own-slot write completed without us seeing "
			    "it -- investigate if it repeats.",
			    ctx->local_slot, ctx->local_node,
			    (unsigned long long)scratch->timestamp_ms);
			return -EAGAIN;
		}
		ctx->hb_img_valid = false;
		mxfs_pal_log(MXFS_LOG_ERR,
		    "mxfs: P236-HB-FOREIGN-WRITE slot=%d node=%u -- own-slot CAS "
		    "MISCOMPARE: %s (magic=%08x flags=%u node=%u fs_gen=%u epoch=%llu)",
		    ctx->local_slot, ctx->local_node, hb_foreign_kind(ctx, scratch),
		    scratch->magic, scratch->flags, scratch->node_id, scratch->fs_gen,
		    (unsigned long long)scratch->epoch);
		return -EPERM;
	}

indeterminate:
	/* The write may or may not have landed — the compare source is unknown. */
	ctx->hb_img_valid = false;
	return rc;
}

/*
 * (ruling, part D): heartbeat-stall watchdog.
 *
 * The false-death incident fenced a node whose heartbeat had not
 * landed for the full 62s lease while the node looked alive — and nothing
 * named WHERE the heartbeat cycle was stuck (thread wedge vs ctx->lock
 * starvation vs a write parked in the saturated device queue vs the
 * monitor's 63 peer reads).  P-HB-SLOW only reports after a cycle
 * COMPLETES; a cycle that never completes is exactly the one that kills.
 *
 * The heartbeat thread publishes its stage at each phase boundary
 * (hb_stage_set); this watchdog polls every 2s and, when a non-SLEEP
 * stage is older than 8s (4x the 2s heartbeat interval — a healthy full
 * cycle is milliseconds), logs P278-HB-STALL with the stage and dumps the
 * heartbeat task's kernel stack so the blocked wait site is captured
 * WHILE it is blocked.  Re-logs every 30s while the same stall persists.
 * Diagnostic only: it never fences, never writes, and reads the stage
 * pair racily (a torn read costs one poll).
 */
#define MXFS_HB_STALL_POLL_MS   2000
#define MXFS_HB_STALL_MS        8000
#define MXFS_HB_STALL_RELOG_MS  30000

static void hb_stage_set(struct mxfs_disklock_ctx *ctx, int stage)
{
	ctx->hb_stage = stage;
	ctx->hb_stage_ms = mxfs_pal_time_ms();
}

static const char *hb_stage_name(int stage)
{
	switch (stage) {
	case MXFS_HB_STAGE_SLEEP:    return "SLEEP";
	case MXFS_HB_STAGE_IDCHECK:  return "IDCHECK";
	case MXFS_HB_STAGE_LOCKWAIT: return "LOCKWAIT";
	case MXFS_HB_STAGE_CASWRITE: return "CASWRITE";
	case MXFS_HB_STAGE_MONITOR:  return "MONITOR";
	default:                     return "UNKNOWN";
	}
}

static void disklock_hb_watchdog_fn(void *arg)
{
	struct mxfs_disklock_ctx *ctx = arg;
	uint64_t stall_entered = 0;   /* hb_stage_ms of the stall being tracked */
	uint64_t last_log_ms = 0;

	while (ctx->running) {
		int stage = ctx->hb_stage;
		uint64_t entered = ctx->hb_stage_ms;
		uint64_t now = mxfs_pal_time_ms();

		if (stage != MXFS_HB_STAGE_SLEEP && entered != 0 &&
		    now - entered > MXFS_HB_STALL_MS) {
			if (entered != stall_entered ||
			    now - last_log_ms >= MXFS_HB_STALL_RELOG_MS) {
				stall_entered = entered;
				last_log_ms = now;
				mxfs_pal_log(MXFS_LOG_ERR,
				    "mxfs: P278-HB-STALL node %u slot %d stage=%s "
				    "age_ms=%llu hb_pid=%d -- heartbeat cycle stuck",
				    ctx->local_node, ctx->local_slot,
				    hb_stage_name(stage),
				    (unsigned long long)(now - entered), ctx->hb_pid);
				if (mxfs_pal_stall_stacks())
					mxfs_pal_dump_task_stack(ctx->hb_pid);
				if (stage == MXFS_HB_STAGE_LOCKWAIT) {
					/* racy reads: a holder that just let go
					 * prints its place with held 0 */
					uint64_t t = ctx->lock_ms;
					int hpid = ctx->lock_pid;
					const char *hfn = ctx->lock_fn;

					mxfs_pal_log(MXFS_LOG_ERR,
					    "mxfs: P278-HB-STALL-HOLDER node %u slot %d "
					    "taken=%s:%d pid=%d held_ms=%llu -- the "
					    "context lock the beat waits on",
					    ctx->local_node, ctx->local_slot,
					    hfn ? hfn : "?", ctx->lock_line, hpid,
					    (unsigned long long)(t && now > t ? now - t : 0));
					/* where the holder is blocked, captured
					 * while it is: the cause this exists for */
					if (t && hpid > 0 && hpid != ctx->hb_pid)
						mxfs_pal_dump_task_stack(hpid);
				}
			}
		} else {
			stall_entered = 0;
		}

		/* Condvar timed wait, not msleep: msleep parks this worker in
		 * uninterruptible (D) sleep, which precond_readiness's D-state
		 * scan flags as a stuck task.  The shutdown broadcast also wakes
		 * us immediately on stop. */
		mxfs_pal_mutex_lock(ctx->shutdown_lock);
		if (ctx->running)
			mxfs_pal_cond_timedwait(ctx->shutdown_cond,
						ctx->shutdown_lock,
						MXFS_HB_STALL_POLL_MS);
		mxfs_pal_mutex_unlock(ctx->shutdown_lock);
	}
}

/*
 * (#92 races 6/7 closure): test-only monitor blackout.  While
 * mxfs_monitor_blind=1 the heartbeat thread suppresses ONLY the peer
 * observation pass — its own heartbeat CAS, self-fence, reservation-
 * conflict relay and shutdown handling all stay live — so a test can
 * make one observer miss a peer's ACTIVE->EMPTY->ACTIVE tenancy change
 * without the observer's own record ever going stale (no P225 barrier
 * on other mounts, no fencing risk, no suspend-window arithmetic).
 * The knob is a stretched monitor interval, nothing more.
 *
 * The gate is taken at the scan BOUNDARY only: a pass already in flight
 * finishes untouched, and the first suppressed pass logs an ACK the
 * test must wait for before it starts choreography.  Auto-clears after
 * MXFS_HB_BLIND_MAX_MS or on heartbeat-thread exit; an auto-clear means
 * the run is INVALID (reason is logged, the test asserts reason=user).
 * Param lives in v5_mount.c (this file also builds user-mode).
 */
int mxfs_monitor_blind;
#define MXFS_HB_BLIND_MAX_MS 120000

static struct {
	bool     active;    /* hb thread acked the request */
	uint32_t gen;       /* activation generation */
	uint32_t skips;     /* peer scans suppressed this activation */
	uint32_t hb_ok;     /* successful own-hb writes while blind */
	uint64_t t0;        /* activation time, ms */
} hb_blind;

static void hb_blind_clear(const char *reason)
{
	mxfs_monitor_blind = 0;
	hb_blind.active = false;
	mxfs_pal_log(MXFS_LOG_DEBUG,
		     "mxfs: P163T-BLIND-CLEAR reason=%s gen=%u skips=%u hb_ok=%u",
		     reason, hb_blind.gen, hb_blind.skips, hb_blind.hb_ok);
}

/* Returns true when this cycle's peer scan must be suppressed. */
/* ─── the local authority lease ───────────────────────────────────────────
 *
 * The gate a fenced-but-unaware node needs.  Everything here is deliberately
 * unable to reach the LUN, unable to block, and unable to be reopened.
 */

struct mxfs_authority *mxfs_authority_alloc(void)
{
	struct mxfs_authority *auth = mxfs_pal_alloc(sizeof(*auth));

	if (!auth)
		return NULL;
	memset(auth, 0, sizeof(*auth));
	mxfs_atomic32_set(&auth->state, MXFS_AUTH_NOT_ADMITTED);
	mxfs_atomic32_set(&auth->refcnt, 1);
	/* no monitor pass yet: no peer is known to advertise STALL_RIDE */
	mxfs_atomic32_set(&auth->peers_ride_refused, -1);
	auth->lease_ms = MXFS_DISKLOCK_AUTH_LEASE_MS;
	auth->slot = -1;
	/* without them a gate waiter polls on a short sleep instead */
	auth->wait_lock = mxfs_pal_mutex_create();
	auth->wait_cond = auth->wait_lock ? mxfs_pal_cond_create() : NULL;
	return auth;
}

struct mxfs_authority *mxfs_authority_get(struct mxfs_authority *auth)
{
	if (auth)
		mxfs_atomic32_inc(&auth->refcnt);
	return auth;
}

void mxfs_authority_put(struct mxfs_authority *auth)
{
	if (auth && mxfs_atomic32_dec(&auth->refcnt) == 0) {
		if (auth->wait_cond)
			mxfs_pal_cond_destroy(auth->wait_cond);
		if (auth->wait_lock)
			mxfs_pal_mutex_destroy(auth->wait_lock);
		mxfs_pal_free(auth);
	}
}

/* Wake every gate waiter: the state left SUSPENDED, one way or the other. */
static void auth_wake(struct mxfs_authority *auth)
{
	if (!auth->wait_lock || !auth->wait_cond)
		return;
	mxfs_pal_mutex_lock(auth->wait_lock);
	mxfs_pal_cond_broadcast(auth->wait_cond);
	mxfs_pal_mutex_unlock(auth->wait_lock);
}

/* The window a revalidating beat must complete inside: the peers' window less
 * the clock error across it (2 x MXFS_DISKLOCK_CLOCK_PPM, rounded up). */
static uint64_t auth_window_eff_ms(const struct mxfs_authority *auth)
{
	uint64_t w = auth->window_ms;

	return w - (w * 2 * MXFS_DISKLOCK_CLOCK_PPM + 999999) / 1000000;
}

static void auth_note_closed(struct mxfs_authority *auth, int reason,
			     const char *why, uint64_t now, uint64_t deadline)
{
	auth->close_reason = reason;
	auth->closed_at_ms = now;
	mxfs_atomic32_set(&auth->withdraw_pending, 1);
	mxfs_pal_log(MXFS_LOG_ERR,
		     "mxfs: P290-AUTH-CLOSED node %u slot %d incarnation=%llu "
		     "reason=%s deadline_ms=%llu now_ms=%llu overdue_ms=%lld "
		     "last_ok_ms=%llu -- %s.  This node's authority over the "
		     "shared LUN is CLOSED: every further mutation is refused "
		     "locally, without asking the target and without waiting to "
		     "be told, and only a fresh coordinated admission under a new "
		     "incarnation can restore it",
		     auth->node, auth->slot,
		     (unsigned long long)auth->incarnation,
		     mxfs_self_fence_reason_name(reason),
		     (unsigned long long)deadline, (unsigned long long)now,
		     (long long)(deadline ? (int64_t)(now - deadline) : 0),
		     (unsigned long long)auth->last_ok_ms, why);
	auth_wake(auth);
}

/*
 * SUSPENDED past revalidate_by_ms: no beat landed in time, so a peer may now
 * have declared this node dead.  Close, exactly as an expired lease did before
 * suspension existed.  Exactly one caller wins the transition and logs.
 */
/*
 * Returns the verdict for a SUSPENDED authority: SUSPENDED while the window is
 * open, CLOSED once this call or another closed it.  A lost transition to
 * anything but CLOSED (a beat readmitted it meanwhile) answers SUSPENDED: not
 * admitted by this reading, so a caller that may sleep asks again.
 */
/*
 * dl_auth_deep_suspend in effect for this authority: a SCSI attachment (its
 * deadline suspends), and the peer side's two switches set as well, without
 * which a beat landing past revalidate_by_ms proves nothing (see the switch).
 */
static bool auth_deep_on(const struct mxfs_authority *auth)
{
	static bool refused_logged;

	if (!READ_ONCE(mxfs_dl_auth_deep_suspend) || !auth->suspend_ok)
		return false;
	/* a rider past revalidate_by_ms must have stopped its mapped reads
	 * (dl_auth_suspend_readstop): without the stop, resident page-table
	 * entries keep serving cached bytes after a peer has replayed */
	if (!READ_ONCE(mxfs_dl_auth_suspend_readstop))
		return false;
	/* every live peer's death path must be the one a rider is safe
	 * against, as its record says (MXFS_HB_FEAT_STALL_RIDE); logged by the
	 * monitor pass that found it */
	if (mxfs_atomic32_get((mxfs_atomic32_t *)&auth->peers_ride_refused) != 0)
		return false;
	if (hb_stall_ride_advert())
		return true;
	if (!refused_logged) {
		refused_logged = true;
		mxfs_pal_log(MXFS_LOG_WARN,
			     "mxfs: P290-AUTH-DEEP-REFUSED node %u slot %d "
			     "dl_death_cas_confirm=%d dl_observer_valid=%d "
			     "dl_fence_horizon=%d -- dl_auth_deep_suspend is set but "
			     "the peer side it rests on is not, so a suspension still "
			     "closes at revalidate_by_ms",
			     auth->node, auth->slot,
			     READ_ONCE(mxfs_dl_death_cas_confirm),
			     READ_ONCE(mxfs_dl_observer_valid),
			     READ_ONCE(mxfs_dl_fence_horizon));
	}
	return false;
}

bool mxfs_authority_deep_on(struct mxfs_authority *auth)
{
	return auth && auth_deep_on(auth);
}

static bool auth_readstop_on(const struct mxfs_authority *auth)
{
	return READ_ONCE(mxfs_dl_auth_suspend_readstop) && auth_deep_on(auth);
}

/*
 * A SUSPENDED authority past revalidate_by_ms under dl_auth_deep_suspend: it
 * stays suspended.  The first caller to see it past the point logs once per
 * suspension.  A readmission between this caller's read of the state and the
 * mark leaves a stale mark, which the next suspension's start clears.
 */
static void auth_deep_mark(struct mxfs_authority *auth, uint64_t now)
{
	if (mxfs_atomic32_get(&auth->deep) ||
	    mxfs_atomic32_cmpxchg(&auth->deep, 0, 1) != 0)
		return;
	/*
	 * The caller read revalidate_by_ms without wait_lock.  A renewal that
	 * readmitted the incarnation since then clears the mark under the lock
	 * before or after this swap: re-read the state behind the swap's full
	 * barrier, and a mark made on an admitted authority is taken back with
	 * no line and no count.
	 */
	if (mxfs_atomic32_get(&auth->state) != MXFS_AUTH_SUSPENDED) {
		mxfs_atomic32_set(&auth->deep, 0);
		return;
	}
	(void)atomic_inc_return(&mxfs_dl_auth_deep_n);
	mxfs_pal_log(MXFS_LOG_WARN,
		     "mxfs: P290-AUTH-DEEP-SUSPENDED node %u slot %d "
		     "incarnation=%llu revalidate_by_ms=%llu now_ms=%llu "
		     "suspended_ms=%llu last_ok_ms=%llu cap_ms=%u -- no beat has "
		     "landed inside the peers' dead window, so a peer may declare "
		     "this node dead; it stays suspended instead of closing, and "
		     "the first beat of its own record to land readmits it, unless "
		     "a peer's fence of this record lands first",
		     auth->node, auth->slot,
		     (unsigned long long)auth->incarnation,
		     (unsigned long long)auth->revalidate_by_ms,
		     (unsigned long long)now,
		     (unsigned long long)(now - auth->suspended_at_ms),
		     (unsigned long long)auth->last_ok_ms,
		     READ_ONCE(mxfs_dl_auth_deep_cap_ms));
}

static int auth_suspension_expire(struct mxfs_authority *auth, uint64_t now)
{
	const char *why = "no beat landed inside the peers' dead window after "
			  "the lease suspended, so a peer may now declare this "
			  "node dead";
	uint32_t cap;
	int32_t was;

	if (now < auth->revalidate_by_ms)
		return MXFS_AUTH_SUSPENDED;
	if (auth_deep_on(auth)) {
		cap = READ_ONCE(mxfs_dl_auth_deep_cap_ms);
		if (mxfs_atomic32_get(&auth->readstop_done) !=
		    mxfs_atomic32_get(&auth->suspends)) {
			/*
			 * This suspension's read stop never ran to its end (it
			 * was not asked at the suspension's start, it gave up,
			 * or the thread running it is held): mappings it did not
			 * zap would serve cached bytes after a peer replays, so
			 * the suspension does not go deep.
			 */
			why = "the suspension's mapping read stop had not run to its "
			      "end when the peers' dead window ran out, so this node "
			      "cannot ride the stall (dl_auth_suspend_readstop)";
		} else if (!cap || now < auth->revalidate_by_ms + cap) {
			auth_deep_mark(auth, now);
			return MXFS_AUTH_SUSPENDED;
		} else {
			why = "the suspension outlasted dl_auth_deep_cap_ms past the "
			      "peers' dead window (dl_auth_deep_suspend's availability cap)";
		}
	}
	was = mxfs_atomic32_cmpxchg(&auth->state, MXFS_AUTH_SUSPENDED,
				    MXFS_AUTH_CLOSED);
	if (was == MXFS_AUTH_SUSPENDED) {
		auth_note_closed(auth, MXFS_SELF_FENCE_AUTHORITY_LEASE_EXPIRED,
				 why, now, auth->deadline_ms);
		return MXFS_AUTH_CLOSED;
	}
	return was == MXFS_AUTH_CLOSED ? MXFS_AUTH_CLOSED : MXFS_AUTH_SUSPENDED;
}

/* The deadline as it is now, never a value the compiler kept from before a
 * barrier: renewals write it under wait_lock, the gate reads it without. */
static uint64_t auth_deadline_now(struct mxfs_authority *auth)
{
	return *(volatile uint64_t *)&auth->deadline_ms;
}

/*
 * TEST (dbg_auth_suspend_gap_ms): hold this gate caller between its read of
 * the deadline and its suspending compare-and-swap until a renewal moves the
 * deadline or the hold runs out.  Reached only from the first evaluation of the
 * write gate and the read-side gate (mxfs_authority_check_gate), never from the
 * heartbeat's own path, whose renewal is what the hold waits for.
 */
static void auth_suspend_gap(struct mxfs_authority *auth, uint64_t read_deadline)
{
	uint64_t t0, now;
	int hold;

	if (!mxfs_pal_may_sleep())
		return;
	hold = __atomic_exchange_n(&mxfs_dbg_auth_suspend_gap_ms, 0,
				   __ATOMIC_SEQ_CST);
	if (hold <= 0)
		return;
	t0 = now = mxfs_pal_time_ms();
	mxfs_pal_log(MXFS_LOG_WARN,
		     "mxfs: P290-AUTH-SUSPEND-GAP node %u slot %d read_deadline_ms=%llu "
		     "now_ms=%llu ms=%d -- TEST: this gate found the lease past its "
		     "deadline and is held before it suspends it, until a renewal "
		     "moves the deadline",
		     auth->node, auth->slot, (unsigned long long)read_deadline,
		     (unsigned long long)now, hold);
	while (auth_deadline_now(auth) == read_deadline &&
	       now - t0 < (uint64_t)hold) {
		mxfs_pal_sleep_ms(1);
		now = mxfs_pal_time_ms();
	}
	/* the renewal writes the deadline, then decides under wait_lock whether
	 * to readmit: let that decision finish, so the swap below always comes
	 * after the whole renewal */
	if (auth_deadline_now(auth) != read_deadline && auth->wait_lock) {
		mxfs_pal_mutex_lock(auth->wait_lock);
		mxfs_pal_mutex_unlock(auth->wait_lock);
	}
	mxfs_pal_log(MXFS_LOG_WARN,
		     "mxfs: P290-AUTH-SUSPEND-GAP-END node %u slot %d held_ms=%llu "
		     "renewed=%d deadline_ms=%llu state=%d auth_suspend_recheck=%d -- "
		     "TEST: the held gate now suspends with the deadline it read "
		     "before the hold",
		     auth->node, auth->slot, (unsigned long long)(now - t0),
		     auth_deadline_now(auth) != read_deadline ? 1 : 0,
		     (unsigned long long)auth_deadline_now(auth),
		     mxfs_atomic32_get(&auth->state), mxfs_auth_suspend_recheck);
}

/*
 * Called by the gate that has just won ADMITTED->SUSPENDED, with the deadline
 * it read before the swap.  Returns 1 when the lease is admitted after all (the
 * suspension reverted, or a renewal readmitted it in the meantime), 0 when the
 * suspension stands.
 */
static int auth_suspend_stale(struct mxfs_authority *auth, uint64_t read_deadline)
{
	uint64_t fresh = auth_deadline_now(auth);
	uint64_t now = mxfs_pal_time_ms();
	int32_t was = MXFS_AUTH_SUSPENDED;
	int admitted = 0;

	if (now > fresh)
		return 0;               /* the lease really is over */
	(void)atomic_inc_return(&mxfs_auth_suspend_stale_n);
	if (mxfs_auth_suspend_recheck) {
		was = mxfs_atomic32_cmpxchg(&auth->state, MXFS_AUTH_SUSPENDED,
					    MXFS_AUTH_ADMITTED);
		/* SUSPENDED: reverted here; ADMITTED: a renewal readmitted it */
		admitted = (was == MXFS_AUTH_SUSPENDED ||
			    was == MXFS_AUTH_ADMITTED);
	}
	mxfs_pal_log(MXFS_LOG_WARN,
		     "mxfs: P290-AUTH-SUSPENDED-STALE node %u slot %d "
		     "incarnation=%llu read_deadline_ms=%llu deadline_ms=%llu "
		     "now_ms=%llu revalidate_by_ms=%llu reverted=%d state_was=%d -- "
		     "a beat renewed the lease between this gate's read of the "
		     "deadline and its suspension, so the lease it suspended is not "
		     "over; %s",
		     auth->node, auth->slot,
		     (unsigned long long)auth->incarnation,
		     (unsigned long long)read_deadline,
		     (unsigned long long)fresh, (unsigned long long)now,
		     (unsigned long long)auth->revalidate_by_ms,
		     (was == MXFS_AUTH_SUSPENDED && mxfs_auth_suspend_recheck) ? 1 : 0,
		     was,
		     admitted ? "it is admitted again" :
		     mxfs_auth_suspend_recheck ? "it closed meanwhile" :
		     "auth_suspend_recheck=0 keeps the suspension until the next beat "
		     "(control)");
	if (admitted && mxfs_pal_may_sleep())
		auth_wake(auth);
	return admitted;
}

static int auth_check(struct mxfs_authority *auth, bool gate);

bool mxfs_authority_ok(struct mxfs_authority *auth)
{
	return auth_check(auth, false) == MXFS_AUTH_ADMITTED;
}

int mxfs_authority_check(struct mxfs_authority *auth)
{
	return auth_check(auth, false);
}

static int auth_close_race(struct mxfs_authority *auth);

int mxfs_authority_check_gate(struct mxfs_authority *auth)
{
	int verdict = auth_check(auth, true);

	if (unlikely(verdict == MXFS_AUTH_SUSPENDED &&
		     mxfs_dbg_auth_close_race_ms > 0))
		verdict = auth_close_race(auth);
	return verdict;
}

static int auth_check(struct mxfs_authority *auth, bool gate)
{
	uint64_t deadline, now;
	int32_t was;

	/*
	 * A CLUSTERED MOUNT ALWAYS HAS ONE.  Reaching this with no authority
	 * object means the caller could not establish which incarnation it was
	 * writing for, and there is no safe answer to that but no.
	 */
	if (!auth)
		return MXFS_AUTH_CLOSED;

	/*
	 * The fast path is the whole point: this runs on every mutating
	 * submission, so it is one atomic read and, in the common case, one
	 * compare.  Never a lock, never an allocation, never the LUN.
	 */
	switch (mxfs_atomic32_get(&auth->state)) {
	case MXFS_AUTH_CLOSED:
		return MXFS_AUTH_CLOSED;
	case MXFS_AUTH_NOT_ADMITTED:
		/*
		 * Mount is still establishing itself and no beat has landed yet.
		 * Refusing here would make the filesystem unmountable; the window is
		 * bounded by the mount, which either lands a beat or fails.  It is
		 * NOT the "unknown timestamp reads as fresh" case the ruling warns
		 * about: once a beat has landed this state is never returned to.
		 */
		return MXFS_AUTH_ADMITTED;
	case MXFS_AUTH_SUSPENDED:
		return auth_suspension_expire(auth, mxfs_pal_time_ms());
	default:
		break;
	}

	deadline = auth->deadline_ms;
	now = mxfs_pal_time_ms();
	if (now <= deadline)
		return MXFS_AUTH_ADMITTED;

	/*
	 * EXPIRED, AND THE CALLER IS THE ONE WHO FOUND OUT.  Correctness must not
	 * depend on the pump having run — a timer and a heartbeat thread can be
	 * stalled along with the rest of the VM, which is exactly the state this
	 * gate exists for.  So suspend or close it here, from whatever context
	 * noticed.  Exactly one caller wins the transition and logs.
	 */
	if (auth->suspend_ok &&
	    (now < auth->revalidate_by_ms || auth_deep_on(auth))) {
		if (unlikely(gate && mxfs_dbg_auth_suspend_gap_ms > 0))
			auth_suspend_gap(auth, deadline);
		was = mxfs_atomic32_cmpxchg(&auth->state, MXFS_AUTH_ADMITTED,
					    MXFS_AUTH_SUSPENDED);
		if (was == MXFS_AUTH_ADMITTED) {
			auth->suspended_at_ms = now;
			/* a fresh suspension: any deep mark is a stale one */
			mxfs_atomic32_set(&auth->deep, 0);
			/*
			 * The winning compare-and-swap is a full barrier, so this
			 * reads any deadline a renewal wrote before it.  A renewal
			 * that read the state before the swap (ADMITTED) extended the
			 * deadline and readmits nothing; if the deadline now lies
			 * ahead, this suspension is of a lease that is not over.
			 */
			if (auth_suspend_stale(auth, deadline))
				return MXFS_AUTH_ADMITTED;
			mxfs_atomic32_inc(&auth->suspends);
			mxfs_pal_log(MXFS_LOG_WARN,
				     "mxfs: P290-AUTH-SUSPENDED node %u slot %d "
				     "incarnation=%llu deadline_ms=%llu now_ms=%llu "
				     "revalidate_by_ms=%llu last_ok_ms=%llu "
				     "suspends=%d -- this node's lease ran out "
				     "with no beat landed since; nothing is "
				     "admitted until a beat lands before "
				     "revalidate_by_ms, and the authority closes "
				     "if none does",
				     auth->node, auth->slot,
				     (unsigned long long)auth->incarnation,
				     (unsigned long long)deadline,
				     (unsigned long long)now,
				     (unsigned long long)auth->revalidate_by_ms,
				     (unsigned long long)auth->last_ok_ms,
				     mxfs_atomic32_get(&auth->suspends));
			/*
			 * dl_auth_suspend_readstop: loads through mappings end
			 * now, a reserve's worth of time before any peer may
			 * declare this node; the withdraw thread takes the
			 * request (mxfs_authority_take_readstop).
			 */
			/*
			 * Asked whenever this suspension could go deep at all,
			 * not only when the peers' advertisement allows it now:
			 * the advertisement can change before revalidate_by_ms,
			 * and a deep mark needs this suspension's stop to have
			 * run (auth_suspension_expire).
			 */
			if (READ_ONCE(mxfs_dl_auth_deep_suspend) &&
			    READ_ONCE(mxfs_dl_auth_suspend_readstop))
				mxfs_atomic32_set(&auth->readstop_pending, 1);
			/* found already past the point (a stalled caller) */
			if (now >= auth->revalidate_by_ms)
				return auth_suspension_expire(auth, now);
		}
		/* lost: another caller suspended it (SUSPENDED) or closed it */
		return was == MXFS_AUTH_CLOSED ? MXFS_AUTH_CLOSED
					       : MXFS_AUTH_SUSPENDED;
	}
	was = mxfs_atomic32_cmpxchg(&auth->state, MXFS_AUTH_ADMITTED,
				    MXFS_AUTH_CLOSED);
	if (was == MXFS_AUTH_ADMITTED) {
		auth_note_closed(auth, MXFS_SELF_FENCE_AUTHORITY_LEASE_EXPIRED,
				 "the authority lease expired before this operation "
				 "reached the device", now, deadline);
		return MXFS_AUTH_CLOSED;
	}
	if (was == MXFS_AUTH_SUSPENDED)
		return auth_suspension_expire(auth, now);
	return MXFS_AUTH_CLOSED;
}

bool mxfs_authority_suspended(struct mxfs_authority *auth)
{
	if (!auth)
		return false;
	(void)mxfs_authority_ok(auth);          /* evaluates the deadline */
	return mxfs_atomic32_get(&auth->state) == MXFS_AUTH_SUSPENDED;
}

bool mxfs_authority_closed(struct mxfs_authority *auth)
{
	if (!auth)
		return true;
	(void)mxfs_authority_ok(auth);          /* evaluates both deadlines */
	return mxfs_atomic32_get(&auth->state) == MXFS_AUTH_CLOSED;
}

bool mxfs_authority_wait(struct mxfs_authority *auth, const char *site)
{
	uint64_t t0 = 0, now, by, wait;
	int verdict;

	for (;;) {
		verdict = mxfs_authority_check(auth);
		if (verdict == MXFS_AUTH_ADMITTED) {
			if (t0)
				mxfs_pal_log(MXFS_LOG_DEBUG,
					     "mxfs: P290-AUTH-GATE-RESUMED node %u "
					     "site=%s waited_ms=%llu -- admitted "
					     "after the lease suspended",
					     auth->node, site ? site : "?",
					     (unsigned long long)(mxfs_pal_time_ms() - t0));
			return true;
		}
		/*
		 * Only the verdict says closed.  The pre-fix wait read the state a
		 * second time and took anything but SUSPENDED as closed, so a beat
		 * readmitting the incarnation between the two reads ended the wait
		 * with a refusal (auth_gate_one_read=0 keeps that, as the control).
		 */
		if (mxfs_auth_gate_one_read) {
			if (verdict == MXFS_AUTH_CLOSED)
				return false;
		} else if (!auth ||
			   mxfs_atomic32_get(&auth->state) != MXFS_AUTH_SUSPENDED) {
			return false;           /* closed */
		}
		if (mxfs_pal_fatal_signal_pending())
			return false;
		now = mxfs_pal_time_ms();
		if (!t0)
			t0 = now;
		by = auth->revalidate_by_ms;
		/* past the point a deep suspension (dl_auth_deep_suspend) waits
		 * for the readmitting beat's broadcast, polling at the cap */
		wait = by > now ? by - now : (auth_deep_on(auth) ? 250 : 1);
		if (wait > 250)
			wait = 250;
		if (auth->wait_lock && auth->wait_cond) {
			mxfs_pal_mutex_lock(auth->wait_lock);
			if (mxfs_atomic32_get(&auth->state) == MXFS_AUTH_SUSPENDED)
				(void)mxfs_pal_cond_timedwait(auth->wait_cond,
							      auth->wait_lock, wait);
			mxfs_pal_mutex_unlock(auth->wait_lock);
		} else {
			mxfs_pal_sleep_ms((uint32_t)wait);
		}
	}
}

uint64_t mxfs_authority_remaining_ms(struct mxfs_authority *auth)
{
	uint64_t deadline, now;

	if (!auth || mxfs_atomic32_get(&auth->state) != MXFS_AUTH_ADMITTED)
		return 0;
	deadline = auth->deadline_ms;
	now = mxfs_pal_time_ms();
	return now < deadline ? deadline - now : 0;
}

uint64_t mxfs_authority_fence_earliest_ms(struct mxfs_authority *auth)
{
	if (!auth || mxfs_atomic32_get(&auth->state) != MXFS_AUTH_ADMITTED)
		return 0;
	return auth->revalidate_by_ms;
}

bool mxfs_authority_read_trusted(struct mxfs_authority *auth)
{
	int32_t state;

	if (!auth)
		return false;
	state = mxfs_atomic32_get(&auth->state);
	if (state == MXFS_AUTH_NOT_ADMITTED)
		return true;
	if (state != MXFS_AUTH_ADMITTED && state != MXFS_AUTH_SUSPENDED)
		return false;
	/*
	 * Past the deadline the lease has run out, but no peer can declare this
	 * node dead before revalidate_by_ms: what arrived before then was on
	 * the LUN before any recovery of this node could have started.  A
	 * renewal racing this read only moves it later.
	 */
	return mxfs_pal_time_ms() < auth->revalidate_by_ms;
}

bool mxfs_authority_mmap_held(struct mxfs_authority *auth)
{
	if (!auth || !auth_readstop_on(auth))
		return false;
	/* evaluates the deadline, so a lease past it suspends here */
	return auth_check(auth, false) == MXFS_AUTH_SUSPENDED;
}

/*
 * The same question as mxfs_authority_mmap_held, asked without evaluating the
 * deadline: one atomic read of the state and one of the deadline, no
 * transition, no log, no lock.  For fault-around, which runs ->map_pages under
 * rcu_read_lock (mm/memory.c do_fault_around), where the evaluating check's
 * close (dl_auth_deep_cap_ms) would take wait_lock and sleep.  A lease past its
 * deadline that nothing has suspended yet reads as held here, so fault-around
 * maps nothing and the fault goes on to ->fault, which evaluates it.
 */
bool mxfs_authority_mmap_held_now(struct mxfs_authority *auth)
{
	int32_t state;

	if (!auth || !auth_readstop_on(auth))
		return false;
	state = mxfs_atomic32_get(&auth->state);
	if (state == MXFS_AUTH_SUSPENDED)
		return true;
	return state == MXFS_AUTH_ADMITTED &&
	       mxfs_pal_time_ms() > auth_deadline_now(auth);
}

/*
 * A CLOSED authority refuses reads of what this node has cached as a shut-down
 * mount does.  Under dl_auth_deep_suspend a close can come after a peer fenced
 * this node and replayed (the beat that returns miscompares against the peer's
 * intent), and the shutdown the close raises is asynchronous (the withdraw
 * thread's tick).  It answers for every CLOSED authority, not only while deep
 * suspension is in effect: whether it was in effect when the authority closed
 * is not what the switches say now (a peer's advertisement, or a switch, may
 * have changed since), and a closed incarnation's shutdown follows in any case.
 * CLOSED is sticky, so one atomic read answers, from any context.
 */
bool mxfs_authority_closed_refuses(struct mxfs_authority *auth)
{
	return auth && mxfs_atomic32_get(&auth->state) == MXFS_AUTH_CLOSED;
}

/* what one more run of the suspension's read stop needs: every wait in it ends
 * by one deadline, its drain's 1 s (MXFS_WITHDRAW_FAULT_DRAIN_MS,
 * pal/linux/xfs_file.c), then the 20 ms map grace and the zap passes, which
 * walk the mount's inode list on the CPU; 2 s leaves the passes most of a
 * second */
#define MXFS_AUTH_READSTOP_RUN_MS	2000

void mxfs_authority_readstop_incomplete(struct mxfs_authority *auth)
{
	uint64_t now;
	int32_t was;

	if (!auth || mxfs_atomic32_get(&auth->state) != MXFS_AUTH_SUSPENDED)
		return;
	now = mxfs_pal_time_ms();
	if (now + MXFS_AUTH_READSTOP_RUN_MS < auth->revalidate_by_ms) {
		mxfs_atomic32_set(&auth->readstop_pending, 1);
		return;
	}
	was = mxfs_atomic32_cmpxchg(&auth->state, MXFS_AUTH_SUSPENDED,
				    MXFS_AUTH_CLOSED);
	if (was == MXFS_AUTH_SUSPENDED)
		auth_note_closed(auth, MXFS_SELF_FENCE_AUTHORITY_LEASE_EXPIRED,
				 "the suspension's read stop could not see every "
				 "fault carrying a folio to a mapping end before the "
				 "peers' dead window would run out, so this node "
				 "gives up riding the stall and withdraws",
				 now, auth->deadline_ms);
}

void mxfs_authority_readstop_done(struct mxfs_authority *auth)
{
	if (!auth || mxfs_atomic32_get(&auth->state) != MXFS_AUTH_SUSPENDED)
		return;
	/* the suspension in progress: a readmission since only makes the mark
	 * name a suspension that is over, which the next one's count replaces */
	mxfs_atomic32_set(&auth->readstop_done, mxfs_atomic32_get(&auth->suspends));
}

bool mxfs_authority_take_readstop(struct mxfs_authority *auth)
{
	if (!auth)
		return false;
	/* the withdraw thread asks every 100 ms: let it be what notices a
	 * lease past its deadline, so the request does not wait for a gate */
	if (auth_readstop_on(auth))
		(void)auth_check(auth, false);
	return mxfs_atomic32_xchg(&auth->readstop_pending, 0) != 0;
}

/*
 * A landed beat on an attachment whose deadline suspends (disklock.h,
 * MXFS_DISKLOCK_SCSI_LEASE_RESERVE_MS).  It renews only if it completed before
 * revalidate_by_ms, read now, after the completion; then its own anchor sets
 * the next deadline and the next bound, and a suspended authority whose new
 * deadline still lies ahead is readmitted.  The heartbeat thread and the
 * heartbeat's I/O worker both renew; wait_lock makes each check and the state
 * change it decides one step.
 */
static void auth_renew_bounded(struct mxfs_authority *auth, uint64_t anchor_ms)
{
	uint64_t deadline, now, old_by;
	int32_t state;

	if (auth->wait_lock)
		mxfs_pal_mutex_lock(auth->wait_lock);
	state = mxfs_atomic32_get(&auth->state);
	now = mxfs_pal_time_ms();
	old_by = auth->revalidate_by_ms;
	if (state == MXFS_AUTH_CLOSED)
		goto out;
	/*
	 * dl_auth_deep_suspend: this beat is a compare-and-write of this node's
	 * own record that LANDED, so no peer's fence of that record had landed
	 * before it, and a peer's fence that comes after it expects an image it
	 * no longer finds (dl_death_cas_confirm) and is abandoned.  It renews,
	 * past revalidate_by_ms too.
	 */
	if (now >= auth->revalidate_by_ms && !auth_deep_on(auth)) {
		if (mxfs_atomic32_cmpxchg(&auth->state, state,
					  MXFS_AUTH_CLOSED) == state) {
			if (auth->wait_lock)
				mxfs_pal_mutex_unlock(auth->wait_lock);
			auth_note_closed(auth, MXFS_SELF_FENCE_AUTHORITY_LEASE_EXPIRED,
					 "a heartbeat landed, but only after the "
					 "peers' dead window from the last landed one "
					 "had run out, so a peer may already have "
					 "declared this node dead; it renews nothing",
					 now, auth->deadline_ms);
			return;
		}
		goto out;
	}
	deadline = anchor_ms + (uint64_t)auth->lease_ms;
	/* Never move a deadline backwards: a reordered renewal must not shorten
	 * authority a later one already extended. */
	if (deadline > auth->deadline_ms) {
		auth->deadline_ms = deadline;
		auth->anchor_ms = anchor_ms;
		auth->revalidate_by_ms = anchor_ms + auth_window_eff_ms(auth);
	}
	/*
	 * The state was read before the deadline was written.  A gate that read
	 * the old deadline may have suspended the lease since; it re-reads the
	 * deadline after its swap, and this re-reads the state after the write,
	 * each behind a full barrier (the increment here, the winning swap
	 * there), so at least one of the two sees the other
	 * (auth_suspend_recheck; 0 keeps the first read, the control).
	 */
	mxfs_atomic32_inc(&auth->renew_seq);
	if (mxfs_auth_suspend_recheck) {
		state = mxfs_atomic32_get(&auth->state);
		if (state == MXFS_AUTH_CLOSED)
			goto out;
	}
	if (state != MXFS_AUTH_SUSPENDED)
		goto out;
	/*
	 * dl_auth_ride_verify: a beat landing past revalidate_by_ms readmits on
	 * the peers' STALL_RIDE as this node last read it, before a stall in
	 * which it read nothing.  A peer that mounted meanwhile with another
	 * build or the horizon off can declare this node on the count and seal
	 * at once, while this node trusts what it reads.  So the readmission
	 * waits for a monitor pass begun after this landing that read every
	 * slot (mxfs_authority_ride_verdict); later beats renew meanwhile but
	 * do not readmit.
	 */
	if (mxfs_atomic32_get(&auth->ride_verify))
		goto out;
	if (READ_ONCE(mxfs_dl_auth_ride_verify) &&
	    (mxfs_atomic32_get(&auth->deep) || now >= old_by)) {
		auth->ride_verify_after_ms = now;
		mxfs_atomic32_set(&auth->ride_verify, 1);
		mxfs_pal_log(MXFS_LOG_WARN,
			     "mxfs: P290-AUTH-DEEP-VERIFY node %u slot %d "
			     "incarnation=%llu past_revalidate_ms=%lld -- a beat of "
			     "this node's own record landed after the peers' dead "
			     "window; it is readmitted once a monitor pass begun from "
			     "now reads every slot and finds every peer advertising "
			     "STALL_RIDE (dl_auth_ride_verify)",
			     auth->node, auth->slot,
			     (unsigned long long)auth->incarnation,
			     (long long)now - (long long)old_by);
		goto out;
	}
	if (auth->deadline_ms <= now) {
		mxfs_pal_log(MXFS_LOG_WARN,
			     "mxfs: P290-AUTH-SUSPENDED-BEAT node %u slot %d "
			     "incarnation=%llu anchor_ms=%llu deadline_ms=%llu "
			     "now_ms=%llu revalidate_by_ms=%llu -- a beat landed "
			     "inside the window, so no peer can have declared "
			     "this node dead, but the lease it buys is already "
			     "over; still suspended until the next beat",
			     auth->node, auth->slot,
			     (unsigned long long)auth->incarnation,
			     (unsigned long long)anchor_ms,
			     (unsigned long long)auth->deadline_ms,
			     (unsigned long long)now,
			     (unsigned long long)auth->revalidate_by_ms);
		goto out;
	}
	if (mxfs_atomic32_cmpxchg(&auth->state, MXFS_AUTH_SUSPENDED,
				  MXFS_AUTH_ADMITTED) == MXFS_AUTH_SUSPENDED) {
		mxfs_atomic32_inc(&auth->resumes);
		/* the deep mark, or this beat past the bound: a beat that landed
		 * past it but bought a lease already over renewed the bound
		 * without readmitting, so the bound alone misses that case */
		if (mxfs_atomic32_get(&auth->deep) || now >= old_by) {
			(void)atomic_inc_return(&mxfs_dl_auth_deep_resumed_n);
			mxfs_pal_log(MXFS_LOG_WARN,
				     "mxfs: P290-AUTH-DEEP-RESUMED node %u slot %d "
				     "incarnation=%llu past_revalidate_ms=%llu "
				     "suspended_ms=%llu anchor_ms=%llu deadline_ms=%llu -- "
				     "a beat of this node's own record landed after the "
				     "peers' dead window had run out; no peer's fence of "
				     "the record had landed before it, so the same "
				     "incarnation is admitted again (dl_auth_deep_suspend)",
				     auth->node, auth->slot,
				     (unsigned long long)auth->incarnation,
				     (unsigned long long)(now - old_by),
				     (unsigned long long)(now - auth->suspended_at_ms),
				     (unsigned long long)anchor_ms,
				     (unsigned long long)auth->deadline_ms);
		}
		mxfs_atomic32_set(&auth->deep, 0);
		mxfs_pal_log(MXFS_LOG_WARN,
			     "mxfs: P290-AUTH-RESUMED node %u slot %d "
			     "incarnation=%llu suspended_ms=%llu anchor_ms=%llu "
			     "deadline_ms=%llu revalidate_by_ms=%llu resumes=%d -- "
			     "a beat landed before any peer could declare this "
			     "node dead; the same incarnation is admitted again",
			     auth->node, auth->slot,
			     (unsigned long long)auth->incarnation,
			     (unsigned long long)(now - auth->suspended_at_ms),
			     (unsigned long long)anchor_ms,
			     (unsigned long long)auth->deadline_ms,
			     (unsigned long long)auth->revalidate_by_ms,
			     mxfs_atomic32_get(&auth->resumes));
		if (auth->wait_cond)
			mxfs_pal_cond_broadcast(auth->wait_cond);
	}
out:
	if (auth->wait_lock)
		mxfs_pal_mutex_unlock(auth->wait_lock);
}

/*
 * dl_auth_ride_verify, the monitor's half: after a pass begun at pass_t0.  A
 * deep readmission waiting on it is admitted when the pass began after the
 * landing, read every slot (complete) and found every peer advertising
 * STALL_RIDE (refused == 0); a complete such pass that finds one that does not
 * closes the authority, since a peer that may seal without the horizon could
 * already have declared this node.  An incomplete pass decides nothing.
 */
static void auth_ride_verdict(struct mxfs_authority *auth, uint64_t pass_t0,
			      bool complete, int32_t refused)
{
	uint64_t now;
	int32_t was;

	if (!auth || !mxfs_atomic32_get(&auth->ride_verify) || !complete ||
	    pass_t0 <= auth->ride_verify_after_ms)
		return;
	if (auth->wait_lock)
		mxfs_pal_mutex_lock(auth->wait_lock);
	now = mxfs_pal_time_ms();
	if (!mxfs_atomic32_get(&auth->ride_verify) ||
	    mxfs_atomic32_get(&auth->state) != MXFS_AUTH_SUSPENDED) {
		mxfs_atomic32_set(&auth->ride_verify, 0);
		goto out;
	}
	if (refused) {
		mxfs_atomic32_set(&auth->ride_verify, 0);
		was = mxfs_atomic32_cmpxchg(&auth->state, MXFS_AUTH_SUSPENDED,
					    MXFS_AUTH_CLOSED);
		if (auth->wait_lock)
			mxfs_pal_mutex_unlock(auth->wait_lock);
		if (was == MXFS_AUTH_SUSPENDED)
			auth_note_closed(auth, MXFS_SELF_FENCE_AUTHORITY_LEASE_EXPIRED,
					 "a beat landed after the peers' dead window, but "
					 "the first full monitor pass after it found a peer "
					 "that does not advertise STALL_RIDE, which may have "
					 "declared this node and sealed without waiting out "
					 "its reads (dl_auth_ride_verify)",
					 now, auth->deadline_ms);
		return;
	}
	if (auth->deadline_ms <= now)
		goto out;       /* the lease it renewed is over: the next beat */
	if (mxfs_atomic32_cmpxchg(&auth->state, MXFS_AUTH_SUSPENDED,
				  MXFS_AUTH_ADMITTED) == MXFS_AUTH_SUSPENDED) {
		mxfs_atomic32_set(&auth->ride_verify, 0);
		mxfs_atomic32_inc(&auth->resumes);
		mxfs_atomic32_set(&auth->deep, 0);
		(void)atomic_inc_return(&mxfs_dl_auth_deep_resumed_n);
		mxfs_pal_log(MXFS_LOG_WARN,
			     "mxfs: P290-AUTH-DEEP-RESUMED node %u slot %d "
			     "incarnation=%llu verify_ms=%llu suspended_ms=%llu "
			     "deadline_ms=%llu -- a beat of this node's own record "
			     "landed after the peers' dead window and a full monitor "
			     "pass since found every peer advertising STALL_RIDE; the "
			     "same incarnation is admitted again (dl_auth_deep_suspend, "
			     "dl_auth_ride_verify)",
			     auth->node, auth->slot,
			     (unsigned long long)auth->incarnation,
			     (unsigned long long)(now - auth->ride_verify_after_ms),
			     (unsigned long long)(now - auth->suspended_at_ms),
			     (unsigned long long)auth->deadline_ms);
		if (auth->wait_cond)
			mxfs_pal_cond_broadcast(auth->wait_cond);
	}
out:
	if (auth->wait_lock)
		mxfs_pal_mutex_unlock(auth->wait_lock);
}

void mxfs_authority_renew(struct mxfs_authority *auth, uint64_t anchor_ms,
			  uint64_t last_ok_ms)
{
	uint64_t deadline;
	int32_t state;

	if (!auth)
		return;
	auth->last_ok_ms = last_ok_ms;
	state = mxfs_atomic32_get(&auth->state);
	if (state == MXFS_AUTH_CLOSED)
		return;                 /* sticky: a working heartbeat is not a grant */

	/* past the first beat, an attachment whose deadline suspends renews only
	 * inside the peers' window */
	if (auth->suspend_ok && state != MXFS_AUTH_NOT_ADMITTED) {
		auth_renew_bounded(auth, anchor_ms);
		return;
	}

	/*
	 * A RENEWAL IS ONLY ACCEPTED WHILE THE PREVIOUS AUTHORITY IS STILL VALID.
	 * The anchor is the instant this beat was ISSUED; if authority had already
	 * lapsed by then, the beat was sent by a node that no longer held the LUN
	 * and its success says nothing — a heartbeat CAS succeeds perfectly well
	 * against a target that has released its reservation and stopped refusing
	 * anyone, which is precisely the state the measured defect leaves behind.
	 */
	if (state == MXFS_AUTH_ADMITTED && anchor_ms > auth->deadline_ms) {
		if (mxfs_atomic32_cmpxchg(&auth->state, MXFS_AUTH_ADMITTED,
					  MXFS_AUTH_CLOSED) == MXFS_AUTH_ADMITTED)
			auth_note_closed(auth, MXFS_SELF_FENCE_AUTHORITY_LEASE_EXPIRED,
					 "a heartbeat landed, but it was ISSUED after "
					 "this node's authority had already lapsed, so "
					 "it renews nothing",
					 mxfs_pal_time_ms(), auth->deadline_ms);
		return;
	}

	deadline = anchor_ms + (uint64_t)auth->lease_ms;
	/* Never move a deadline backwards: a reordered renewal must not shorten
	 * authority a later one already extended. */
	if (deadline > auth->deadline_ms) {
		auth->deadline_ms = deadline;
		auth->anchor_ms = anchor_ms;
		auth->revalidate_by_ms = anchor_ms + auth_window_eff_ms(auth);
	}
	if (state == MXFS_AUTH_NOT_ADMITTED &&
	    mxfs_atomic32_cmpxchg(&auth->state, MXFS_AUTH_NOT_ADMITTED,
				  MXFS_AUTH_ADMITTED) == MXFS_AUTH_NOT_ADMITTED)
		mxfs_pal_log(MXFS_LOG_DEBUG,
			     "mxfs: P290-AUTH-ADMITTED node %u slot %d "
			     "incarnation=%llu lease_ms=%u anchor_ms=%llu "
			     "deadline_ms=%llu -- this node's first heartbeat landed; "
			     "it now holds authority over the shared LUN until that "
			     "deadline, and must stop writing at it whether or not "
			     "anything has told it to",
			     auth->node, auth->slot,
			     (unsigned long long)auth->incarnation,
			     auth->lease_ms,
			     (unsigned long long)anchor_ms,
			     (unsigned long long)deadline);
}

/*
 * TEST (dbg_auth_close_race_ms): hold a close that read the state SUSPENDED,
 * before its swap from SUSPENDED, until the state leaves SUSPENDED or the hold
 * runs out.
 */
static void auth_close_hold(struct mxfs_authority *auth, int hold)
{
	uint64_t t0, now;

	t0 = now = mxfs_pal_time_ms();
	mxfs_pal_log(MXFS_LOG_WARN,
		     "mxfs: P290-AUTH-CLOSE-GAP node %u slot %d state=%d ms=%d "
		     "auth_close_loop=%d -- TEST: this close read the state "
		     "SUSPENDED and is held before its swap, until the state leaves "
		     "SUSPENDED",
		     auth->node, auth->slot, mxfs_atomic32_get(&auth->state), hold,
		     mxfs_auth_close_loop);
	while (mxfs_atomic32_get(&auth->state) == MXFS_AUTH_SUSPENDED &&
	       now - t0 < (uint64_t)hold) {
		mxfs_pal_sleep_ms(1);
		now = mxfs_pal_time_ms();
	}
	mxfs_pal_log(MXFS_LOG_WARN,
		     "mxfs: P290-AUTH-CLOSE-GAP-END node %u slot %d held_ms=%llu "
		     "state=%s -- TEST: the held close now swaps",
		     auth->node, auth->slot, (unsigned long long)(now - t0),
		     mxfs_atomic32_get(&auth->state) == MXFS_AUTH_ADMITTED ?
		     "ADMITTED" :
		     mxfs_atomic32_get(&auth->state) == MXFS_AUTH_CLOSED ?
		     "CLOSED" :
		     mxfs_atomic32_get(&auth->state) == MXFS_AUTH_SUSPENDED ?
		     "SUSPENDED" : "NOT_ADMITTED");
}

/*
 * Close this incarnation's authority: one decision that cannot miss.  A
 * readmission (auth_renew_bounded's SUSPENDED->ADMITTED under wait_lock, or
 * auth_suspend_stale's lockless revert) can change the state at any moment, and
 * a close takes neither, so it swaps from the state it just read and reads
 * again when that swap loses, until the state is CLOSED.  Exactly one caller
 * wins the transition and logs.  hold > 0 is the TEST hold above.
 */
static void auth_close(struct mxfs_authority *auth, int reason,
		       const char *why, int hold)
{
	int32_t s;

	if (!auth)
		return;
	if (!mxfs_auth_close_loop) {
		/* the three-swap close (the control) */
		if (mxfs_atomic32_cmpxchg(&auth->state, MXFS_AUTH_NOT_ADMITTED,
					  MXFS_AUTH_CLOSED) == MXFS_AUTH_NOT_ADMITTED ||
		    mxfs_atomic32_cmpxchg(&auth->state, MXFS_AUTH_ADMITTED,
					  MXFS_AUTH_CLOSED) == MXFS_AUTH_ADMITTED)
			goto closed;
		if (hold > 0 &&
		    mxfs_atomic32_get(&auth->state) == MXFS_AUTH_SUSPENDED)
			auth_close_hold(auth, hold);
		if (mxfs_atomic32_cmpxchg(&auth->state, MXFS_AUTH_SUSPENDED,
					  MXFS_AUTH_CLOSED) == MXFS_AUTH_SUSPENDED)
			goto closed;
		s = mxfs_atomic32_get(&auth->state);
		if (s != MXFS_AUTH_CLOSED)
			mxfs_pal_log(MXFS_LOG_ERR,
				     "mxfs: P290-AUTH-CLOSE-LOST node %u slot %d "
				     "incarnation=%llu state=%d reason=%s -- every "
				     "one of this close's three swaps missed (the "
				     "state changed between them), so the authority "
				     "is NOT closed: %s",
				     auth->node, auth->slot,
				     (unsigned long long)auth->incarnation, s,
				     mxfs_self_fence_reason_name(reason), why);
		return;
	}
	for (;;) {
		s = mxfs_atomic32_get(&auth->state);
		if (s == MXFS_AUTH_CLOSED) {
			/* closed by the mount's own shutdown, which had no reason:
			 * this one is recorded as if it had closed it (the PR
			 * surrender reads the reason) */
			if (mxfs_atomic32_xchg(&auth->shutdown_closed, 0))
				goto closed;
			return;                 /* another caller closed it */
		}
		if (hold > 0 && s == MXFS_AUTH_SUSPENDED) {
			auth_close_hold(auth, hold);
			hold = 0;
		}
		if (mxfs_atomic32_cmpxchg(&auth->state, s, MXFS_AUTH_CLOSED) == s)
			goto closed;
	}
closed:
	auth_note_closed(auth, reason, why, mxfs_pal_time_ms(),
			 auth->deadline_ms);
}

void mxfs_authority_close(struct mxfs_authority *auth, int reason,
			  const char *why)
{
	auth_close(auth, reason, why, 0);
}

/*
 * The close of a mount that has shut down and is about to stop beating.  A
 * suspension under dl_auth_deep_suspend ends with a beat of this node's record
 * or with a close, and a withdrawn mount sends no beat again: without this one
 * an operation waiting at the gate waited for good, holding the mount busy, when
 * the shutdown did not come from a close (the PR self-check finding this node's
 * key preempted, or any shutdown that is not a fence).  It raises no withdrawal:
 * that is what is running, and its notice would report a fence to userspace for
 * a shutdown that was none.
 */
void mxfs_authority_close_shutdown(struct mxfs_authority *auth)
{
	int32_t s;

	if (!auth)
		return;
	for (;;) {
		s = mxfs_atomic32_get(&auth->state);
		if (s == MXFS_AUTH_CLOSED)
			return;
		/* published before the state, so a close that finds it CLOSED
		 * finds this too */
		mxfs_atomic32_set(&auth->shutdown_closed, 1);
		if (mxfs_atomic32_cmpxchg(&auth->state, s, MXFS_AUTH_CLOSED) == s)
			break;
		mxfs_atomic32_set(&auth->shutdown_closed, 0);
	}
	auth->closed_at_ms = mxfs_pal_time_ms();
	mxfs_pal_log(MXFS_LOG_WARN,
		     "mxfs: P290-AUTH-CLOSED-SHUTDOWN node %u slot %d "
		     "incarnation=%llu state_was=%d -- this mount has shut down and "
		     "stops beating, so nothing can readmit it; every operation "
		     "waiting on its lease ends now",
		     auth->node, auth->slot,
		     (unsigned long long)auth->incarnation, s);
	auth_wake(auth);
}

/*
 * TEST (dbg_auth_close_race_ms), from a gate evaluation that answered
 * SUSPENDED: close this node's authority now, with the close held across the
 * readmission.  Returns the verdict after the close: CLOSED when it landed,
 * ADMITTED when it was lost and the beat readmitted the lease.
 */
static int auth_close_race(struct mxfs_authority *auth)
{
	int hold;

	if (!mxfs_pal_may_sleep())
		return MXFS_AUTH_SUSPENDED;
	hold = __atomic_exchange_n(&mxfs_dbg_auth_close_race_ms, 0,
				   __ATOMIC_SEQ_CST);
	if (hold <= 0)
		return MXFS_AUTH_SUSPENDED;
	mxfs_pal_log(MXFS_LOG_WARN,
		     "mxfs: P290-AUTH-CLOSE-RACE node %u slot %d state=%d ms=%d "
		     "auth_close_loop=%d -- TEST: a gate found the lease suspended "
		     "and closes this node's authority now, holding the close across "
		     "the readmission",
		     auth->node, auth->slot, mxfs_atomic32_get(&auth->state), hold,
		     mxfs_auth_close_loop);
	auth_close(auth, MXFS_SELF_FENCE_AUTHORITY_LEASE_EXPIRED,
		   "TEST injection (dbg_auth_close_race_ms): a close requested "
		   "while the lease was suspended", hold);
	return auth_check(auth, false);
}

bool mxfs_authority_take_withdraw(struct mxfs_authority *auth, int *reason_out)
{
	/*
	 * 0.89.67: two consumers may race for one withdrawal — the PR worker's
	 * pump and the dedicated withdraw thread — so the take is an exchange
	 * and exactly one of them notifies.
	 */
	if (!auth || mxfs_atomic32_xchg(&auth->withdraw_pending, 0) == 0)
		return false;
	if (reason_out)
		*reason_out = auth->close_reason;
	return true;
}

void mxfs_authority_isolation_check(struct mxfs_authority *auth)
{
	uint64_t now, last_ok;
	int npaths = 0, off;
	char why[192];

	if (!auth || auth->lu_ident_len <= 0 ||
	    !mxfs_pal_quorum_close_asked(auth->node, auth->incarnation))
		return;
	if (mxfs_atomic32_get(&auth->state) == MXFS_AUTH_ADMITTED ||
	    mxfs_atomic32_get(&auth->state) == MXFS_AUTH_SUSPENDED) {
		now = mxfs_pal_time_ms();
		last_ok = auth->last_ok_ms;
		if (!last_ok || now - last_ok < MXFS_DISKLOCK_ISOLATED_MS ||
		    now - auth->iso_checked_ms < MXFS_DISKLOCK_ISO_SCAN_MS)
			return;
		auth->iso_checked_ms = now;
		off = mxfs_pal_lu_paths_offline(auth->lu_ident, auth->lu_ident_len,
						&npaths);
		if (off != 1) {
			if (!auth->iso_refused_logged) {
				auth->iso_refused_logged = true;
				mxfs_pal_log(MXFS_LOG_WARN,
					     "mxfs: P-SAN-ISOLATED-NOT node %u slot %d "
					     "incarnation=%llu beat_age_ms=%llu paths=%d -- "
					     "a peer asks whether this node lost the LUN; "
					     "its beat is late, but %s, so it keeps its "
					     "authority and its lease decides",
					     auth->node, auth->slot,
					     (unsigned long long)auth->incarnation,
					     (unsigned long long)(now - last_ok), npaths,
					     npaths ? "a path to the LUN is still online" :
						      "no SCSI disk carries the LUN's identity");
			}
			return;
		}
		snprintf(why, sizeof(why),
			 "every path to the LUN is offline (%d), this node's beat has "
			 "not landed for %llu ms, and a peer whose beats land asked",
			 npaths, (unsigned long long)(now - last_ok));
		mxfs_authority_close(auth, MXFS_SELF_FENCE_SAN_ISOLATED, why);
	}
	if (mxfs_atomic32_get(&auth->state) != MXFS_AUTH_CLOSED)
		return;
	/* closed, for this reason or any other: say so while asked */
	mxfs_pal_quorum_closed_post(auth->node, auth->incarnation);
}

/*
 * The disklock-context face of the same object.  A context always has one —
 * it is created with the context and outlives it — so these never have to
 * answer for its absence; a NULL context is "this build has no disklock at
 * all", which is the user-mode and single-node case.
 */
bool mxfs_disklock_authority_ok(struct mxfs_disklock_ctx *ctx)
{
	if (!ctx)
		return true;            /* no disklock: nothing to own */
	return mxfs_authority_ok(ctx->auth);
}

void mxfs_disklock_authority_renew(struct mxfs_disklock_ctx *ctx,
				   uint64_t anchor_ms)
{
	if (!ctx)
		return;
	ctx->auth->node = ctx->local_node;
	ctx->auth->slot = ctx->local_slot;
	ctx->auth->incarnation = (uint64_t)ctx->epoch;
	mxfs_authority_renew(ctx->auth, anchor_ms, ctx->hb_last_ok_ms);
}

void mxfs_disklock_authority_close(struct mxfs_disklock_ctx *ctx, int reason,
				   const char *why)
{
	if (!ctx)
		return;
	mxfs_authority_close(ctx->auth, reason, why);
}

bool mxfs_disklock_authority_take_withdraw(struct mxfs_disklock_ctx *ctx,
					   int *reason_out)
{
	if (!ctx)
		return false;
	return mxfs_authority_take_withdraw(ctx->auth, reason_out);
}

struct mxfs_authority *mxfs_disklock_authority(struct mxfs_disklock_ctx *ctx)
{
	return ctx ? ctx->auth : NULL;
}

static bool hb_blind_gate(struct mxfs_disklock_ctx *ctx, int hb_rc)
{
	if (!mxfs_monitor_blind) {
		if (hb_blind.active)
			hb_blind_clear("user");
		return false;
	}
	if (!hb_blind.active) {
		hb_blind.active = true;
		hb_blind.gen++;
		hb_blind.skips = 0;
		hb_blind.hb_ok = 0;
		hb_blind.t0 = mxfs_pal_time_ms();
		mxfs_pal_log(MXFS_LOG_DEBUG, "mxfs: P163T-BLIND-ACK gen=%u slot=%d",
			     hb_blind.gen, ctx->local_slot);
	}
	if (mxfs_pal_time_ms() - hb_blind.t0 > MXFS_HB_BLIND_MAX_MS) {
		hb_blind_clear("timeout");
		return false;
	}
	hb_blind.skips++;
	if (hb_rc == 0)
		hb_blind.hb_ok++;
	mxfs_pal_log(MXFS_LOG_DEBUG, "mxfs: P163T-BLIND-SKIP gen=%u skips=%u hb_rc=%d",
		     hb_blind.gen, hb_blind.skips, hb_rc);
	return true;
}

/* Heartbeat thread: writes heartbeat, sleeps, repeats */
/*
 * 0.89.34 — THE HEARTBEAT PAYLOAD, IN ONE PLACE.
 *
 * Everything a peer reads out of our slot is built here, because there is now
 * more than one thing that can issue a beat: the heartbeat loop, and the
 * post-reset authority barrier, which must renew the lease from whatever
 * thread it happens to be running on.  Two copies of this fill would diverge
 * silently — a field left zeroed reads to a peer as "an older build wrote
 * this" rather than as a bug — so the payload is shared and only the beat's
 * mechanics are not.
 */
static void hb_payload_fill(struct mxfs_disklock_ctx *ctx,
			    struct mxfs_disklock_heartbeat *hb)
{
	memset(hb, 0, sizeof(*hb));
	hb->magic = MXFS_DISKLOCK_MAGIC;
	hb->flags = MXFS_DISKLOCK_FLAG_ACTIVE;
	hb->node_id = ctx->local_node;
	hb->fs_gen = ctx->fs_gen;
	hb->timestamp_ms = mxfs_pal_time_ms();
	hb->epoch = ctx->epoch;
	hb->lock_count = ctx->lock_count;
	hb_feature_fill(ctx, hb);       /* C7 */
	hb->prov = ctx->own_prov;       /* #92: constant per tenure */
	hb_ident_fill(ctx, hb, (uint32_t)ctx->local_slot);   /* */

	/*
	 * publish the inode-eviction ring.  Copy the staging ring in
	 * its physical circular layout; peers reconstruct the logically-recent
	 * entries from head_seq/count.  magic flags the ring as populated
	 * (a node running an older build leaves this zeroed → peers skip).
	 */
	mxfs_pal_mutex_lock(ctx->evict_lock);
	hb->evict.magic = MXFS_EVICT_RING_MAGIC;
	hb->evict.head_seq = ctx->evict_head_seq;
	hb->evict.count = ctx->evict_count;
	hb->evict.pad = 0;
	memcpy(hb->evict.entry, ctx->evict_stage, sizeof(ctx->evict_stage));
	mxfs_pal_mutex_unlock(ctx->evict_lock);
}

/*
 * 0.89.34 — ONE BEAT, ISSUED BY WHOEVER NEEDS IT, RIGHT NOW.
 *
 * WHY THIS EXISTS.  The post-reset authority barrier proves its half by
 * observing a heartbeat ISSUED AFTER THE RESET LAND.  It used to wait for the
 * heartbeat thread to produce one — and the production caller of that barrier
 * IS the heartbeat thread: peer death is declared from the monitor stage of
 * this very loop, and the fence runs inside that dispatch.  So the barrier
 * waited for a beat only it could issue, no beat landed, the lease ran out at
 * exactly its deadline, and the surviving node shut its filesystem down.
 * Measured on the 2/tcp rig: P278-HB-STALL stage=MONITOR with the heartbeat
 * task's own stack inside mxfs_v5_dlm_lu_reset_barrier, monitor_ms=30487,
 * wait_ms=30241 against a 30000 ms lease.
 *
 * The proof the barrier needs does not require the beat to come from any
 * particular thread.  It goes through the same compare-and-write under the
 * same mutex, and it still renews from an anchor taken before it was issued.
 * (A beat no longer waits for a stranded one to resolve: the barrier asks
 * that separately, mxfs_disklock_beats_unresolved.)  Issuing it here is therefore the same
 * proof with one fewer dependency — on another thread's schedule.
 *
 * WHAT THIS DELIBERATELY DOES NOT DO.  It does not drive the heartbeat stage
 * machine, and it runs neither the self-fence nor the conflict callback.
 * Those are the loop's cycle policy, not properties of a beat; the loop sees
 * the same condition on its next cycle and acts on it there.  A -EPERM here
 * simply means no renewal happened, which leaves the caller's lease to expire
 * on its own and refuse — the safe direction.
 *
 * Returns 0 when the beat landed and the lease was renewed.
 */
int mxfs_disklock_beat_now(struct mxfs_disklock_ctx *ctx)
{
	struct mxfs_disklock_heartbeat *hb;
	struct mxfs_disklock_heartbeat *rhb;
	uint64_t offset, t0;
	int rc;

	if (!ctx || !ctx->running || ctx->fenced)
		return -ENODEV;

	/* Both buffers are 512 B and the kernel stack frame limit is 1024. */
	hb = mxfs_pal_alloc(sizeof(*hb));
	if (!hb)
		return -ENOMEM;
	rhb = mxfs_pal_alloc(sizeof(*rhb));
	if (!rhb) {
		mxfs_pal_free(hb);
		return -ENOMEM;
	}

	hb_payload_fill(ctx, hb);
	offset = ctx->base_offset +
		 (uint64_t)ctx->local_slot * MXFS_DISKLOCK_RECORD_SIZE;

	/*
	 * The anchor, and the same pre-issue check the loop makes: the heartbeat
	 * sector is a mutation of the shared LUN like any other, and a node whose
	 * authority has already lapsed must not write it — a peer may already have
	 * fenced this node and laid a recovery guard on this very slot.
	 */
	t0 = mxfs_pal_time_ms();
	/* a SUSPENDED authority still beats: a beat that lands inside the window
	 * is what readmits it, and the CAS against this node's own last image
	 * still refuses a slot a recovery has guarded */
	if (mxfs_authority_closed(ctx->auth)) {
		mxfs_pal_free(rhb);
		mxfs_pal_free(hb);
		return -EPERM;
	}

	/* dl_hb_beat_thread: the own-record lock alone, as the beat thread takes
	 * it, so a direct beat does not wait behind a ctx->lock holder either */
	if (READ_ONCE(ctx->beat_split) && ctx->hb_own_lock) {
		mxfs_pal_mutex_lock(ctx->hb_own_lock);
		hb_oblack_fill(ctx, hb, (uint32_t)ctx->local_slot);
		rc = hb_cas_own_slot(ctx, offset, hb, rhb, t0);
		if (rc == 0) {
			WRITE_ONCE(ctx->obl_scan_pub, hb->oblack.scan_gen);
			WRITE_ONCE(ctx->obl_scan_pub_valid, true);
		}
		mxfs_pal_mutex_unlock(ctx->hb_own_lock);
	} else {
		dl_ctx_lock(ctx);
		hb_oblack_fill(ctx, hb, (uint32_t)ctx->local_slot);
		rc = hb_cas_own_slot(ctx, offset, hb, rhb, t0);
		if (rc == 0) {
			ctx->obl_scan_pub = hb->oblack.scan_gen;
			ctx->obl_scan_pub_valid = true;
		}
		dl_ctx_unlock(ctx);
	}

	if (rc == 0) {
		ctx->hb_last_ok_ms = mxfs_pal_time_ms();
		/* Anchored at the ISSUE instant, never the completion: a
		 * completion-anchored deadline can be younger than the one this
		 * node's peers are able to observe. */
		mxfs_disklock_authority_renew(ctx, t0);
	}
	mxfs_pal_log(rc == 0 ? MXFS_LOG_WARN : MXFS_LOG_ERR,
		     "mxfs: P278-BEAT-NOW node %u slot %d rc=%d issued_ms=%llu "
		     "last_ok_ms=%llu -- a beat issued directly by the caller "
		     "rather than by the heartbeat thread%s",
		     ctx->local_node, ctx->local_slot, rc,
		     (unsigned long long)t0,
		     (unsigned long long)ctx->hb_last_ok_ms,
		     rc == 0 ? "; the lease is renewed from the issue instant" :
			       "; NOTHING was renewed");
	mxfs_pal_free(rhb);
	mxfs_pal_free(hb);
	return rc;
}

/*
 * One monitor pass's slot reads (dl_hb_slot_reads): the commands, and each
 * slot's outcome.  Kept off the heartbeat thread's stack (its frame is held
 * under the 1024-byte limit), and kept across passes for `empty`.
 */
struct hb_slot_reads {
	uint64_t off[MXFS_DISKLOCK_HB_SLOTS];
	uint8_t  *buf[MXFS_DISKLOCK_HB_SLOTS];
	uint32_t len[MXFS_DISKLOCK_HB_SLOTS];
	int      krc[MXFS_DISKLOCK_HB_SLOTS];    /* by command */
	int      first[MXFS_DISKLOCK_HB_SLOTS];  /* each command's first slot */
	int      nslots[MXFS_DISKLOCK_HB_SLOTS]; /* and how many it reads */
	int      rc[MXFS_DISKLOCK_HB_SLOTS];     /* by slot: 0 read into the table */
	/*
	 * Slots this node last read holding no heartbeat record (no disklock
	 * magic).  No node beats in one, so consecutive ones share a command:
	 * the only compare-and-write such a command can meet is a joiner's claim
	 * of one of them, once.  Every slot that holds a record, live or dead,
	 * is read on its own; a slot not yet read, or whose read failed the first
	 * time, is too.  A failed read leaves the bits as they were.
	 */
	uint64_t empty;
	int      n, runs, ok, late, busy;        /* this pass, in commands */
};

/*
 * Read every slot but this node's own into its place in tbl, all at once
 * (hb_io_read_many): one command per slot that holds a record, one per run of
 * slots read empty last time.  Held under ctx->lock for the wait, as the one
 * table read it replaces is.
 */
static void hb_slot_reads_run(struct mxfs_disklock_ctx *ctx,
			      struct hb_slot_reads *sr, uint8_t *tbl)
{
	int s, c, k = 0;

	for (s = 0; s < MXFS_DISKLOCK_HB_SLOTS; s++) {
		sr->rc[s] = -ENODATA;
		if (s == ctx->local_slot)
			continue;
		/* an empty slot right after a run of empty ones joins it */
		if (k && (sr->empty & (1ULL << s)) &&
		    (sr->empty & (1ULL << sr->first[k - 1])) &&
		    sr->first[k - 1] + sr->nslots[k - 1] == s) {
			sr->nslots[k - 1]++;
			sr->len[k - 1] += MXFS_DISKLOCK_RECORD_SIZE;
			continue;
		}
		sr->first[k] = s;
		sr->nslots[k] = 1;
		sr->off[k] = ctx->base_offset +
			     (uint64_t)s * MXFS_DISKLOCK_RECORD_SIZE;
		sr->buf[k] = tbl + (size_t)s * MXFS_DISKLOCK_RECORD_SIZE;
		sr->len[k] = MXFS_DISKLOCK_RECORD_SIZE;
		k++;
	}
	sr->n = k;
	/* into the monitor's own table; without ctx->lock under the beat split
	 * (DL_READ_NOLOCK), and the reads' return is the monitor's progress:
	 * BEAT-SPLIT-3 (3b), only when at least one of them completed */
	DL_READ_NOLOCK(ctx, sr->ok = hb_io_read_many(ctx, k, sr->off, sr->len,
						     sr->buf, sr->krc, false));
	if (ctx->beat_split && sr->ok > 0)
		WRITE_ONCE(ctx->hb_mon_progress_ms, mxfs_pal_time_ms());
	sr->runs = 0;
	sr->late = 0;
	sr->busy = 0;
	for (c = 0; c < k; c++) {
		if (sr->nslots[c] > 1)
			sr->runs++;
		if (sr->krc[c] == -ETIMEDOUT)
			sr->late++;
		else if (sr->krc[c] == -EBUSY)
			sr->busy++;
		for (s = sr->first[c]; s < sr->first[c] + sr->nslots[c]; s++) {
			const struct mxfs_disklock_heartbeat *h;

			sr->rc[s] = sr->krc[c];
			if (sr->krc[c] != 0)
				continue;
			h = (const void *)(tbl + (size_t)s * MXFS_DISKLOCK_RECORD_SIZE);
			if (h->magic != MXFS_DISKLOCK_MAGIC)
				sr->empty |= 1ULL << s;
			else
				sr->empty &= ~(1ULL << s);
		}
	}
	/* the fence-retry sweep cuts its slot reads by the same knowledge, so
	 * even its first batch is a command per record, not one per slot of 64
	 * (mxfs_disklock_read_hb_table_slots); this node's own slot is never
	 * marked empty here, so it stays a command of its own */
	WRITE_ONCE(ctx->sweep_empty, sr->empty);
}

/*
 * dl_hb_beat_thread: the monitor's authority gate.  On one thread the heartbeat
 * checked mxfs_authority_closed at the top of every cycle and broke before the
 * monitor pass, and broke before it again on its own beat's self-fence (-EPERM,
 * or a reformatted device), so no monitor pass and none of its callbacks ever
 * ran after this node's authority had closed.  On its own thread the monitor
 * learned of either only once the beat thread had exited, up to a 2 s nap plus
 * the beat's I/O bound later, and a pass already under way ran on.
 *
 * None of the v5 callbacks gates on authority itself (read 2026-11-13):
 * v5_disklock_expire_cb is v5_handle_node_death, which hands a slotted death to
 * the PR worker (fence prover, recovery election) and bare-fences a slotless
 * one inline (v5_pr_fence_dead_node) then purges it; v5_clean_depart_cb and
 * v5_recovered_cb unregister the node and queue the departure purge and ledger
 * takeover; v5_recov_outcome_cb runs the XFS quarantine; v5_excl_seen_cb starts
 * a stability proof; v5_vergate_cb fences a protocol-incompatible member.
 * hb_retire_settle writes this LUN (CAW of a peer's retiring slot).  So the
 * gate is here: at the top of every pass, every slot, and before each of
 * those steps.  A SUSPENDED authority passes, as it passed the one thread's
 * check (its beat is what readmits it).
 */
static bool hb_mon_gate(struct mxfs_disklock_ctx *ctx, const char *where)
{
	bool closed, fenced, beat_gone;

	if (!ctx->beat_split)
		return false;
	fenced = READ_ONCE(ctx->fenced);
	beat_gone = READ_ONCE(ctx->hb_beat_exited);
	closed = mxfs_authority_closed(ctx->auth);
	if (!closed && !fenced && !beat_gone)
		return false;
	(void)atomic_inc_return(&mxfs_dl_hb_mon_auth_stop_n);
	if (!ctx->hb_mon_gate_logged) {
		ctx->hb_mon_gate_logged = true;
		mxfs_pal_log(MXFS_LOG_WARN,
			     "mxfs: P-HB-MON-AUTH-STOP node %u slot %d at=%s "
			     "closed=%d fenced=%d beat_exited=%d -- this node's "
			     "authority is closed or its beat self-fenced; the "
			     "monitor stops before this step, as the one heartbeat "
			     "thread stopped before its pass",
			     ctx->local_node, ctx->local_slot, where, closed, fenced,
			     beat_gone);
	}
	return true;
}

/*
 * dl_hb_beat_thread: how old the monitor's progress stamp may get before the
 * beat withholds the lease renewal (P-HB-MON-STUCK).
 *
 * On one thread the beat after a pass could not be issued before that pass
 * ended, and the lease ran out when beat + pass + nap between two beats'
 * issue instants exceeded it.  So the one thread survived a pass of at most
 * lease - interval with a full nap in the cycle, and at most the lease itself
 * with no nap and an instant beat; a pass longer than that cost the lease and
 * fail-stopped the node.  That is the property the split must keep: a monitor
 * stuck in a ctx->lock wait or a callback must not hold its lease while it
 * stops consuming evict rings, declaring deaths and advancing the freeze ack.
 *
 * The stamp is written at the top of every monitor iteration and at the end of
 * every pass, so a healthy monitor's stamp is at most one pass, or one nap (one
 * interval), old.  The bound is twice the monitor's measured average pass
 * (a decaying mean of completed passes, hb_mon_pass_avg_ms), held inside
 * [lease - interval, lease]: a monitor whose healthy passes are long (a
 * contended LUN) is not taken for a stuck one before the one thread would
 * have lost the lease to the same pass, and none is allowed longer than the
 * one thread ever could.  A stuck pass never completes, so it never raises the
 * average it is judged by.  At the 8 s lease and 2 s interval: 6-8 s.
 *
 * Withholding is the old fail-stop, not a new one: the lease runs out from the
 * last renewal exactly as when a pass sat between two beats, the authority
 * closes (or suspends, on a SCSI attachment), and a monitor that progresses
 * again before that lets the next beat land, as a late beat did before.
 *
 * BEAT-SPLIT-2, what the stamp measures (C2b).  The second review found the
 * pass-wide stamp tripped a healthy node: a pass takes ctx->lock at ~20 sites,
 * and one legitimate 5 s hold plus a 2 s read aged the stamp past the 6 s bound
 * (P-HB-MON-STUCK), two such holds in one pass suspended the node's writes at
 * ~12 s.  The stamp is now a STEP stamp: it also moves each time the monitor
 * gets ctx->lock (dl_ctx_lock_at) and each time one of its reads returns
 * (hb_read_prio, the pass's table and slot reads), and the nap between passes
 * counts as progress (hb_mon_nap_until_ms, inside the nap's own deadline
 * only: BEAT-SPLIT-3).  Why that is the right test: what a
 * stuck monitor must not keep is a lease while it CANNOT act.  A monitor that
 * gets the lock after a wait has seen the holder release it, and one whose
 * read returned has seen the device answer; each is a monitor whose next step
 * can run.  A wedge is one step that never ends: a lock wait behind a holder
 * that never releases, a read nothing answers (the I/O pool bounds those at
 * hb_io_bound_ms, so this cannot be one), or a callback that never returns.
 * That step's stamp ages past the bound and the beat withholds, as before.
 * What peers wait on from this monitor waits explicitly (the freeze
 * acknowledgment needs the count to move by two, a death needs this node's own
 * declaration or another's), so a long but progressing pass delays those and
 * does not make them unsafe.  A monitor that progresses step by step but never
 * finishes a pass (a livelock) is caught by the pass backstop (hb_mon_pass_cap).
 * The bound stays in [lease - interval, lease]: it now bounds a single step.
 *
 * BEAT-SPLIT-2, how long a wedged monitor keeps the lease (C3, corrected).
 * The CHANGELOG said 6-8 s at the 8 s lease; that is the bound, not the hold.
 * Beats land until the stamp's age passes the bound, and the lease runs from
 * the last landed beat's anchor, so with the anchor at the issue instant a
 * wedged monitor kept its lease up to bound + lease after its last progress:
 * 14-16 s on SCSI (8 s lease) and up to 120 s on DRBD (60 s lease), against
 * at most one lease after the last beat on one thread (the beat preceded the
 * pass's every step).  So the beat now renews from the EARLIER of its issue
 * instant and the monitor's last progress (disklock_beat_fn, hb_renew_anchor):
 * the lease never outlives the monitor's last progress by more than one lease,
 * 8 s on SCSI and 60 s on DRBD, which is the one thread's own bound.  An
 * earlier anchor only moves this node's deadline earlier than its peers' view
 * of it, never later.  A healthy monitor between steps is at most one step
 * old, so its lease is at most one step shorter than before.
 */
static uint32_t hb_mon_bound(const struct mxfs_disklock_ctx *ctx,
			     uint32_t pass_avg)
{
	uint32_t lease = ctx->auth ? ctx->auth->lease_ms :
				     MXFS_DISKLOCK_AUTH_LEASE_MS;
	uint32_t lo = lease > MXFS_DISKLOCK_HB_INTERVAL_MS ?
		      lease - MXFS_DISKLOCK_HB_INTERVAL_MS : lease;
	uint64_t b = 2ULL * pass_avg;

	if (b < lo)
		b = lo;
	if (b > lease)
		b = lease;
	return (uint32_t)b;
}

/*
 * BEAT-SPLIT-2: the pass backstop.  With the step stamp a monitor that keeps
 * taking the lock and getting reads back is never stuck however long its pass
 * runs, so a livelock (a step that loops without finishing the pass) would
 * keep the lease.  A pass older than four step bounds, and never less than two
 * leases, is taken as stuck too: 32 s at the 8 s lease, 240 s at DRBD's 60 s.
 * The slow healthy passes the review derived (one or two 5 s holds plus a 2 s
 * read: 7-14 s) are well inside it; lapq_bwc2 reports each node's largest.
 *
 * BEAT-SPLIT-3 (3b): the cap is now two leases, flat: 16 s at the 8 s lease,
 * 120 s at DRBD's 60 s.  The third review found that only this backstop
 * catches a livelock, and that the renewal anchor (the monitor's last
 * progress) keeps moving through one, so a livelocked monitor held its lease
 * for cap + lease: 40 s on SCSI, 300 s on DRBD.  The derivation of the new
 * cap: the longest pass the one thread survived was one lease (the beat came
 * before every step, and a pass past the lease lost it); the split exists so a
 * pass a little longer than that, which keeps progressing, does not fail-stop
 * a healthy node; the slowest such pass derived is two legitimate 5 s
 * context-lock holds plus a 2 s read after each, 14 s, which is inside two
 * leases at the 8 s lease with 2 s (one interval) to spare.  Nothing derived
 * needs four bounds (24-32 s).  A livelock now keeps the lease at most
 * cap + lease after its pass started: 24 s on SCSI, 180 s on DRBD.  Two other
 * changes narrow what counts as progress inside a pass: a monitor read stamps
 * only when it completed (hb_read_prio, hb_slot_reads_run), and the nap only
 * inside its own deadline (hb_mon_nap_until_ms).  Taking ctx->lock still
 * stamps: it proves the holder released the lock, which is the progress the
 * step stamp is for, and a loop that only re-takes the lock is what this cap
 * ends.
 */
static uint64_t hb_mon_pass_cap(const struct mxfs_disklock_ctx *ctx,
				uint32_t bound)
{
	uint32_t lease = ctx->auth ? ctx->auth->lease_ms :
				     MXFS_DISKLOCK_AUTH_LEASE_MS;

	(void)bound;
	return 2ULL * lease;
}

/*
 * dl_inject_hb_mon_pause_ms: pause the monitor once, at its pass's entry, with
 * nothing stamped meanwhile, so the beat sees exactly a monitor that stopped
 * making progress.  The beat thread is refused and the knob stays armed: a
 * pause there is dl_inject_hb_pause_ms's false death, not a stuck monitor.  The
 * end line reports, relative to the pause's start, when the last beat landed
 * (last_ok_rel_ms) and the authority deadline it left (deadline_rel_ms): under
 * the split a pause past the bound must leave both within one lease of the
 * start, however long the pause.
 */
static void hb_inject_mon_pause(struct mxfs_disklock_ctx *ctx)
{
	int ms = mxfs_dl_inject_hb_mon_pause_ms;
	int pid, beat_pid, left;
	uint64_t t0, t1, ok0, ok1, stamp;
	struct mxfs_authority *auth = ctx->auth;

	if (ms <= 0)
		return;
	pid = mxfs_pal_current_pid();
	beat_pid = ctx->hb_beat_thread ?
		   mxfs_pal_thread_pid(ctx->hb_beat_thread) : -1;
	if (READ_ONCE(ctx->beat_split) && pid == beat_pid) {
		mxfs_pal_log(MXFS_LOG_WARN,
			     "mxfs: P-DL-INJECT-MON-PAUSE-SKIP node %u slot %d "
			     "pid=%d -- reached on the beat thread; not pausing "
			     "here (still armed)", ctx->local_node, ctx->local_slot,
			     pid);
		return;
	}
	mxfs_dl_inject_hb_mon_pause_ms = 0;	/* one-shot */
	t0 = mxfs_pal_time_ms();
	ok0 = READ_ONCE(ctx->hb_last_ok_ms);
	stamp = READ_ONCE(ctx->hb_mon_progress_ms);
	mxfs_pal_log(MXFS_LOG_ERR,
		     "mxfs: P-DL-INJECT-MON-PAUSE node %u slot %d phase=start "
		     "ms=%d beat_split=%d bound_ms=%u lease_ms=%u window_ms=%u "
		     "suspend_ok=%d stamp_age_ms=%llu last_ok_age_ms=%llu "
		     "deadline_rel_ms=%lld pid=%d hb_pid=%d beat_pid=%d -- "
		     "pausing the heartbeat monitor at its pass's entry "
		     "(TEST ONLY)",
		     ctx->local_node, ctx->local_slot, ms,
		     READ_ONCE(ctx->beat_split) ? 1 : 0,
		     READ_ONCE(ctx->hb_mon_bound_ms),
		     auth ? auth->lease_ms : MXFS_DISKLOCK_AUTH_LEASE_MS,
		     auth ? auth->window_ms : 0, auth && auth->suspend_ok ? 1 : 0,
		     (unsigned long long)(t0 > stamp ? t0 - stamp : 0),
		     (unsigned long long)(ok0 && t0 > ok0 ? t0 - ok0 : 0),
		     auth ? (long long)auth->deadline_ms - (long long)t0 : 0LL,
		     pid, ctx->hb_pid, beat_pid);
	for (left = ms; left > 0 && ctx->running; left -= 1000)
		mxfs_pal_sleep_ms(left > 1000 ? 1000 : left);
	t1 = mxfs_pal_time_ms();
	ok1 = READ_ONCE(ctx->hb_last_ok_ms);
	mxfs_pal_log(MXFS_LOG_ERR,
		     "mxfs: P-DL-INJECT-MON-PAUSE node %u slot %d phase=end "
		     "paused_ms=%llu beat_split=%d renewed_during=%d "
		     "last_ok_rel_ms=%lld deadline_rel_ms=%lld auth_state=%d "
		     "mon_stuck=%d running=%d -- the monitor resumes; the rel "
		     "fields are from the pause's start",
		     ctx->local_node, ctx->local_slot,
		     (unsigned long long)(t1 - t0),
		     READ_ONCE(ctx->beat_split) ? 1 : 0, ok1 > ok0 ? 1 : 0,
		     ok1 ? (long long)ok1 - (long long)t0 : 0LL,
		     auth ? (long long)auth->deadline_ms - (long long)t0 : 0LL,
		     auth ? (int)mxfs_atomic32_get(&auth->state) : -1,
		     READ_ONCE(ctx->hb_mon_stuck) ? 1 : 0, ctx->running ? 1 : 0);
}

/* inside disklock_hb_fn's slot loop: a closed authority or a self-fence ends
 * the pass here, with nothing credited and nothing published (hb_mon_gate) */
#define HB_MON_GATE(where)						\
	do {								\
		if (hb_mon_gate(ctx, (where))) {			\
			prot_complete = false;				\
			pass_done = false;				\
			mon_stop = true;				\
			goto hb_mon_stop;				\
		}							\
	} while (0)

/*
 * MXFS_HB_FEAT_STALL_RIDE, after each monitor pass: whether every live peer
 * this node tracks advertises it in the record last read from it.  The
 * authority's deep suspension (auth_deep_on) rides a stall only on 0.  A
 * transition is logged once each way.
 */
static void hb_peers_ride_update(struct mxfs_disklock_ctx *ctx,
				 uint64_t pass_t0, bool complete)
{
	int32_t refused = 0, was;
	uint32_t slot;

	if (!ctx->auth)
		return;
	for (slot = 0; slot < MXFS_DISKLOCK_HB_SLOTS; slot++) {
		const struct mxfs_disklock_node_track *nt = &ctx->node_track[slot];
		const struct mxfs_disklock_ident_obs *o = &ctx->ident_obs[slot];

		/* every slot the monitor tracks, live or not yet: a peer still
		 * joining, or first seen while this node was away, can declare
		 * and fence it as well as a live one */
		if ((int)slot == ctx->local_slot || !ctx->monitored[slot])
			continue;
		if (!nt->live && !o->valid)
			continue;       /* nothing observed of it: no writer to ask */
		if (!o->valid || (nt->live && !inc_eq(o->epoch, nt->last_epoch)) ||
		    !o->feat_ok || !(o->feat_flags & MXFS_HB_FEAT_STALL_RIDE)) {
			refused = (int32_t)slot + 1;
			break;
		}
	}
	was = mxfs_atomic32_xchg(&ctx->auth->peers_ride_refused, refused);
	/* dl_auth_ride_verify: a readmission waiting on a full pass */
	auth_ride_verdict(ctx->auth, pass_t0, complete, refused);
	if (was == refused)
		return;
	if (refused)
		mxfs_pal_log(MXFS_LOG_WARN,
			     "mxfs: P290-AUTH-RIDE-PEER-REFUSED node %u slot %d "
			     "peer_slot=%d peer_node=%u feat_ok=%d feat=0x%x -- a live "
			     "peer does not advertise STALL_RIDE (an older build, or one "
			     "of dl_observer_valid, dl_death_cas_confirm, "
			     "dl_fence_horizon off), so a suspension here closes at "
			     "revalidate_by_ms as before instead of riding the stall",
			     ctx->local_node, ctx->local_slot, refused - 1,
			     ctx->ident_obs[refused - 1].node,
			     ctx->ident_obs[refused - 1].feat_ok ? 1 : 0,
			     ctx->ident_obs[refused - 1].feat_flags);
	else
		mxfs_pal_log(MXFS_LOG_WARN,
			     "mxfs: P290-AUTH-RIDE-PEERS-OK node %u slot %d -- every "
			     "live peer advertises STALL_RIDE; dl_auth_deep_suspend may "
			     "ride a stall",
			     ctx->local_node, ctx->local_slot);
}

static void disklock_hb_fn(void *arg)
{
	struct mxfs_disklock_ctx *ctx = arg;
	/* hb_mon_gate stopped this pass: the thread leaves after it */
	bool mon_stop = false;
	struct mxfs_disklock_heartbeat *hb;
	struct mxfs_disklock_heartbeat *rhb;
	/* the whole heartbeat table, read once per monitor pass */
	uint8_t *hb_tbl;
	/* the pass's slot reads (dl_hb_slot_reads); NULL reads the table whole */
	struct hb_slot_reads *sr;
	/* this pass's records came from slot reads, each slot's outcome in sr */
	bool hb_split = false;
	uint64_t offset;
	int rc;
	/* P-HB-SLOW cycle clocks (persist across loop iterations) */
	uint64_t hb_t0 = 0, hb_tlock = 0, hb_t1 = 0;
	uint64_t hb_last_ok_ms = 0, hb_mon_ms = 0;
	uint64_t hb_tbl_ms = 0, hb_monslow_logged_ms = 0;
	int hb_tbl_rc = 0;
	/* dl_hb_read_anchored_sleep: when this pass last issued a monitor read
	 * (0 = none this pass), and the previous beat's issue instant for the
	 * issue-gap counter */
	uint64_t pass_read_issue_ms = 0, prev_beat_t0 = 0, hb_gap_logged_ms = 0;
	/* dl_auth_ride_verify: the last monitor pass's start, and whether it
	 * read every slot (reset after each verdict) */
	uint64_t ride_pass_t0 = 0;
	bool ride_pass_full = false;

	mxfs_pal_log(MXFS_LOG_DEBUG, "disklock: heartbeat thread started");

	/* Heap-allocate both 512-byte heartbeat buffers to avoid
	 * exceeding the 1024-byte kernel stack frame limit */
	hb = mxfs_pal_alloc(sizeof(*hb));
	if (!hb) {
		mxfs_pal_log(MXFS_LOG_ERR,
			     "disklock: failed to alloc heartbeat buffer");
		return;
	}

	rhb = mxfs_pal_alloc(sizeof(*rhb));
	if (!rhb) {
		mxfs_pal_log(MXFS_LOG_ERR,
			     "disklock: failed to alloc monitor buffer");
		mxfs_pal_free(hb);
		return;
	}

	/* the I/O allocator: the read can go straight to a SCSI passthrough
	 * when the heartbeat I/O worker is off, and that maps the buffer */
	hb_tbl = mxfs_pal_alloc_io(MXFS_DISKLOCK_HB_SIZE);
	if (!hb_tbl) {
		mxfs_pal_log(MXFS_LOG_ERR,
			     "disklock: failed to alloc heartbeat table buffer");
		mxfs_pal_free(rhb);
		mxfs_pal_free(hb);
		return;
	}
	sr = mxfs_pal_alloc(sizeof(*sr));
	if (sr)
		memset(sr, 0, sizeof(*sr));     /* no slot known empty yet */
	else
		mxfs_pal_log(MXFS_LOG_WARN,
			     "disklock: no memory for the monitor's slot reads; it "
			     "reads the heartbeat table in one command this mount");

	while (ctx->running) {
		ctx->hb_mon_active = false;
		pass_read_issue_ms = 0;
		hb_stage_set(ctx, MXFS_HB_STAGE_IDCHECK);
		/*
		 * dl_hb_beat_thread: the beat is disklock_beat_fn's; this thread is
		 * the monitor.  It stops when the beat thread has stopped (a
		 * self-fence, a closed authority, a reformatted device), as the one
		 * thread stopped at those breaks before.  The blind gate reads the
		 * last beat's result.
		 */
		if (ctx->beat_split) {
			/* the progress stamp the beat holds this thread to
			 * (hb_mon_bound), taken before anything here can block */
			hb_t1 = mxfs_pal_time_ms();     /* the pass's own clock */
			WRITE_ONCE(ctx->hb_mon_progress_ms, hb_t1);
			/* the livelock backstop's clock (hb_mon_pass_cap) */
			WRITE_ONCE(ctx->hb_mon_pass_start_ms, hb_t1);
			/* closed authority or self-fence: stop before the pass,
			 * as the one thread did (hb_mon_gate) */
			if (hb_mon_gate(ctx, "pass"))
				break;
			rc = READ_ONCE(ctx->hb_beat_rc);
			goto hb_monitor_pass;
		}
		if (unlikely(mxfs_dl_inject_hb_pause_ms > 0)) {
			int ms = mxfs_dl_inject_hb_pause_ms;

			mxfs_dl_inject_hb_pause_ms = 0;     /* one-shot */
			/* 0.89.66: the authority deadline the last landed beat set, so
			 * a lap whose victim never calls the gate (no writer, so no
			 * P290-AUTH-CLOSED line) still has the deadline to measure a
			 * peer's handoff against. */
			mxfs_pal_log(MXFS_LOG_ERR,
				     "mxfs: P-HB-INJECT-PAUSE node %u slot %d ms=%d "
				     "deadline_ms=%llu last_ok_ms=%llu -- "
				     "heartbeat thread pausing (TEST ONLY, false-death "
				     "injection)", ctx->local_node, ctx->local_slot, ms,
				     (unsigned long long)(ctx->auth ? ctx->auth->deadline_ms : 0),
				     (unsigned long long)(ctx->auth ? ctx->auth->last_ok_ms : 0));
			while (ms > 0 && ctx->running) {
				mxfs_pal_sleep_ms(ms > 1000 ? 1000 : ms);
				ms -= 1000;
			}
			mxfs_pal_log(MXFS_LOG_ERR,
				     "mxfs: P-HB-INJECT-PAUSE node %u slot %d resumed",
				     ctx->local_node, ctx->local_slot);
		}
		/*
		 * self-fence: before writing anything, verify the device
		 * still carries OUR volume's superblock.  If it was re-mkfs'd under
		 * this live mount, every further write from us is ghost pollution
		 * of the new cluster generation — stop heartbeating immediately and
		 * tell the mount layer to force-shutdown.  rhb doubles as the 512B
		 * super read buffer (overwritten by the monitor pass below anyway).
		 */
		if (ctx->have_fs_identity && !ctx->fenced) {
			rc = fs_identity_changed(ctx, rhb);
			if (rc == 1) {
				ctx->fenced = true;
				mxfs_pal_log(MXFS_LOG_ERR,
					     "mxfs: P131-SELF-FENCE node %u slot %d: device "
					     "reformatted under live mount (super fs_uuid "
					     "mismatch) -- stopping heartbeat, forcing "
					     "shutdown",
					     ctx->local_node, ctx->local_slot);
				if (ctx->fence_cb)
					ctx->fence_cb(ctx->fence_cb_data,
						      MXFS_SELF_FENCE_FS_IDENTITY);
				break;
			}
		}

		hb_payload_fill(ctx, hb);

		offset = ctx->base_offset +
			 (uint64_t)ctx->local_slot * MXFS_DISKLOCK_RECORD_SIZE;

		/* (D-RELABORT-...-SELFFENCE instrumented): time every hb write and
		 * track the age since the last SUCCESSFUL one.  test21 was fenced
		 * after its hb failed to land for the FULL 62s lease while the node
		 * looked alive — this names the outage as it grows (write stuck in
		 * the saturated device queue vs mutex held vs hard failure), at zero
		 * cost on the healthy path (one log only when late/slow/failed). */
		hb_t0 = mxfs_pal_time_ms();
		/*
		 * CHECK THE LEASE BEFORE SENDING ANOTHER BEAT.  A thread that was
		 * stalled — parked, descheduled, stuck in a long device wait — comes
		 * back here first, and if its authority lapsed while it was away it
		 * must not go on writing to the shared LUN as though nothing had
		 * happened.  The heartbeat sector is a mutation of that LUN like any
		 * other and gets no "internal I/O" exemption: a peer may already have
		 * fenced this node and laid a recovery guard on this very slot.
		 *
		 * hb_t0 is also THE ANCHOR for the renewal below, captured here
		 * before the lock and before the CAS is issued, so the lease can only
		 * expire earlier than a peer's view of it, never later.
		 */
		/*
		 * TEST ONLY, one-shot: skip the pre-issue check for exactly one
		 * cycle.  It exists to reach the guard inside authority_renew, which
		 * refuses a renewal whose beat was ISSUED after authority had already
		 * lapsed.  That guard is defence in depth and no live path can reach
		 * it — the check just below stops the heartbeat before such a beat
		 * can be sent — so the only way to exercise it is to take the primary
		 * check away for one cycle and let a stale-anchored renewal actually
		 * arrive.  Nothing else is weakened: the renewal still meets every
		 * test it would normally meet.
		 */
		if (unlikely(mxfs_dbg_hb_skip_auth_check)) {
			mxfs_dbg_hb_skip_auth_check = 0;    /* one-shot */
			mxfs_pal_log(MXFS_LOG_ERR,
				     "mxfs: P-DBG-HB-SKIP-AUTH node %u slot %d -- TEST: "
				     "the pre-issue authority check is skipped for this "
				     "one cycle, so a beat issued after the lease lapsed "
				     "reaches the renewal guard",
				     ctx->local_node, ctx->local_slot);
		} else if (mxfs_authority_closed(ctx->auth)) {
			/* SUSPENDED goes on beating (disklock.h,
			 * MXFS_DISKLOCK_SCSI_LEASE_RESERVE_MS): the CAS against
			 * this node's own last image still refuses a slot a
			 * recovery has guarded, and no peer can have declared
			 * this node dead before revalidate_by_ms */
			mxfs_pal_log(MXFS_LOG_ERR,
				     "mxfs: P290-AUTH-HB-STOP node %u slot %d -- authority "
				     "is closed; stopping the heartbeat rather than "
				     "refreshing a slot this node no longer owns",
				     ctx->local_node, ctx->local_slot);
			break;
		}
		hb_stage_set(ctx, MXFS_HB_STAGE_LOCKWAIT);
		dl_ctx_lock(ctx);
		hb_stage_set(ctx, MXFS_HB_STAGE_CASWRITE);
		hb_tlock = mxfs_pal_time_ms();
		/* the freeze acknowledgment is stamped under the lock the write
		 * takes, so the published count never goes backwards */
		hb_oblack_fill(ctx, hb, (uint32_t)ctx->local_slot);
		/* CAS, never a blind write — see hb_cas_own_slot.  rhb is
		 * free again here (the identity check above finished with it). */
		rc = hb_cas_own_slot(ctx, offset, hb, rhb, hb_t0);
		if (rc == 0) {
			ctx->obl_scan_pub = hb->oblack.scan_gen;
			ctx->obl_scan_pub_valid = true;
		}
		dl_ctx_unlock(ctx);
		/* the gap between this beat's issue instant and the previous
		 * one's, which the lease has to span (dl_hb_issue_gap_max_ms) */
		if (prev_beat_t0 && hb_t0 > prev_beat_t0) {
			uint64_t gap = hb_t0 - prev_beat_t0;
			uint32_t lease = ctx->auth ? ctx->auth->lease_ms :
						     MXFS_DISKLOCK_AUTH_LEASE_MS;

			if (gap > (uint64_t)atomic_read(&mxfs_dl_hb_issue_gap_max_ms))
				atomic_set(&mxfs_dl_hb_issue_gap_max_ms,
					   gap > 0x7fffffff ? 0x7fffffff : (int)gap);
			if (gap > lease / 2 && hb_t0 - hb_gap_logged_ms >= 10000) {
				hb_gap_logged_ms = hb_t0;
				mxfs_pal_log(MXFS_LOG_WARN,
					     "mxfs: P-HB-ISSUE-GAP slot=%d gap_ms=%llu "
					     "lease_ms=%u anchored=%d max_ms=%d -- this "
					     "beat was issued more than half a lease "
					     "after the previous one",
					     ctx->local_slot, (unsigned long long)gap,
					     lease,
					     READ_ONCE(mxfs_dl_hb_read_anchored_sleep),
					     atomic_read(&mxfs_dl_hb_issue_gap_max_ms));
			}
		}
		prev_beat_t0 = hb_t0;
		/*
		 * TEST ONLY, one-shot: the beat REACHED THE TARGET and its completion
		 * is then delayed.  This is the ordering the issue-time anchor exists
		 * for — the update is visible to peers, they age it while we wait, and
		 * only afterwards do we get told it succeeded.  An implementation that
		 * anchored the deadline at completion would hand this node authority
		 * it never proved, measured from an instant that had already passed
		 * for everyone else.  Delaying here, AFTER the CAS and BEFORE hb_t1,
		 * is what makes hb_t1 late while hb_t0 stays honest.
		 */
		if (unlikely(mxfs_dbg_hb_completion_delay_ms > 0 && rc == 0)) {
			int ms = mxfs_dbg_hb_completion_delay_ms;

			mxfs_dbg_hb_completion_delay_ms = 0;        /* one-shot */
			mxfs_pal_log(MXFS_LOG_ERR,
				     "mxfs: P-DBG-HB-COMPLETION-DELAY node %u slot %d "
				     "ms=%d issued_ms=%llu -- TEST: this beat is ON THE "
				     "TARGET and its completion is being withheld; peers "
				     "can see it and age it while this node waits",
				     ctx->local_node, ctx->local_slot, ms,
				     (unsigned long long)hb_t0);
			while (ms > 0 && ctx->running) {
				mxfs_pal_sleep_ms(ms > 1000 ? 1000 : ms);
				ms -= 1000;
			}
			mxfs_pal_log(MXFS_LOG_ERR,
				     "mxfs: P-DBG-HB-COMPLETION-DELAY-END node %u slot %d "
				     "issued_ms=%llu delivered_ms=%llu -- TEST: the "
				     "completion is delivered now; the renewal below must "
				     "still derive its deadline from issued_ms",
				     ctx->local_node, ctx->local_slot,
				     (unsigned long long)hb_t0,
				     (unsigned long long)mxfs_pal_time_ms());
		}
		hb_t1 = mxfs_pal_time_ms();

		/*
		 * self-fence.  Our slot no longer holds our record: a survivor
		 * has fenced us and owns our journal slice.  Every further write from
		 * this mount — heartbeat, metadata, log — corrupts a recovery already
		 * in flight, and our exclusion has already been asserted to the
		 * cluster.  Stop heartbeating and force the filesystem down.
		 */
		if (rc == -EPERM) {
			ctx->fenced = true;
			/* Close authority FIRST: the shutdown below is asynchronous, and
			 * between the two nothing else may be admitted to the LUN. */
			mxfs_disklock_authority_close(ctx, MXFS_SELF_FENCE_SLOT_TAKEOVER,
			    "a survivor laid a recovery guard on this node's own "
			    "heartbeat slot");
			mxfs_pal_log(MXFS_LOG_ERR,
				     "mxfs: P236-SELF-FENCE node %u slot %d: our heartbeat "
				     "slot was taken over by a recovery -- stopping "
				     "heartbeat, forcing shutdown",
				     ctx->local_node, ctx->local_slot);
			if (ctx->fence_cb)
				ctx->fence_cb(ctx->fence_cb_data,
					      MXFS_SELF_FENCE_SLOT_TAKEOVER);
			break;
		}

		/* (ruling, part A): RESERVATION CONFLICT on the
		 * own-slot write is the target telling a fenced-but-alive victim
		 * its registration is gone — the ONE fencing signal that cannot
		 * be served from stale media.  Relay to the v5 layer, which
		 * counts conflicts and runs the PR IN inspection that decides
		 * withdraw.  Keep heartbeating meanwhile: the writes bounce
		 * harmlessly, and a transient target hiccup must not kill a
		 * healthy node from here. */
		if (rc == -EBADE && ctx->conflict_cb)
			ctx->conflict_cb(ctx->conflict_cb_data);

		if (rc < 0)
			mxfs_pal_log(MXFS_LOG_ERR,
				     "disklock: heartbeat write failed: %d "
				     "(age_since_last_ok_ms=%llu)", rc,
				     (unsigned long long)(hb_last_ok_ms ?
					 hb_t1 - hb_last_ok_ms : 0));
		else {
			hb_last_ok_ms = ctx->hb_last_ok_ms = hb_t1;
			/* Renew from hb_t0 — the instant this beat was ISSUED — and not
			 * from hb_t1, its completion.  See the lease comment in
			 * disklock.h: a completion-anchored deadline can be younger than
			 * the one this node's peers are able to observe. */
			mxfs_disklock_authority_renew(ctx, hb_t0);
		}
		if (mxfs_hb_slow_log_ms == 0 ||
		    hb_t1 - hb_t0 > mxfs_hb_slow_log_ms ||
		    (hb_last_ok_ms && hb_t1 - hb_last_ok_ms >
		     2 * MXFS_DISKLOCK_HB_INTERVAL_MS))
			mxfs_pal_log(MXFS_LOG_DEBUG,
			    "mxfs: P-HB-SLOW slot=%d write_ms=%llu lockwait_ms=%llu rc=%d age_since_last_ok_ms=%llu prev_cycle_monitor_ms=%llu",
			    ctx->local_slot,
			    (unsigned long long)(hb_t1 - hb_tlock),
			    (unsigned long long)(hb_tlock - hb_t0), rc,
			    (unsigned long long)(hb_last_ok_ms ?
				hb_t1 - hb_last_ok_ms : 0),
				(unsigned long long)hb_mon_ms);

hb_monitor_pass:
		/* Bug 99: check running after each I/O call so
		 * stop_heartbeat is not blocked behind N disk reads */
		if (!ctx->running)
			break;

		/* the unmount tail's heartbeat watches no peer: its callbacks'
		 * data is the mount being torn down (mxfs_disklock_start_beat_only) */
		if (ctx->beat_only)
			goto hb_blind_sleep;

		/* TEST ONLY: the monitor stops progressing here, its stamp
		 * aging from the pass's entry (hb_inject_mon_pause) */
		hb_inject_mon_pause(ctx);
		if (!ctx->running)
			break;

		/* --- Monitor: read remote heartbeat slots --- */
		if (hb_blind_gate(ctx, rc)) {
			hb_mon_ms = 0;
			goto hb_blind_sleep;
		}
		hb_stage_set(ctx, MXFS_HB_STAGE_MONITOR);
		{
			uint32_t slot;
			/* this pass's protected-victim mask (see disklock.h) */
			uint64_t prot_mask = 0;
			bool prot_complete = true;
			uint64_t prot_gen0;
			/* the excluded-peer posting this pass acts on (see the arm
			 * below); one that arrives mid-pass waits for the next pass */
			mxfs_node_id_t excl_node;
			uint64_t excl_seq;
			bool excl_used = false, pass_done = true;
			/*
			 * The freeze acknowledgment (disklock.h, mxfs_hb_oblack).  This
			 * pass earns a scan only if a beat carrying the current count
			 * landed before it began (so a failed beat never lets the count
			 * run ahead of what peers have seen), it reads every other slot,
			 * and every OPEN case it sees is installed here.  pass_t0 is
			 * taken before the pass's first read is issued.
			 */
			uint64_t obl_gen0, pass_t0, tbl_obs_ms = 0;
			/* dl_observer_valid: this node's own beats land, so its samples
			 * of the peers mean something this pass */
			bool obs_ok = true;
			bool obl_scan_ok;
			/*
			 * The admission hold (mxfs_disklock_obl_admit_held): a mount
			 * waiting in its barrier installs nothing (its consumer is not
			 * registered yet) and allocates nothing.  A pass that began
			 * inside a hold and ends inside the same one earns the scan in
			 * place of rule 3; rule 1 (obl_pub_ok) and a complete read
			 * (obl_all_read) are still required.
			 */
			uint64_t obl_hgen0;
			bool obl_pub_ok, obl_held0, obl_all_read = true;
			bool obl_held_credit = false;

			mxfs_pal_mutex_lock(ctx->prot_lock);
			prot_gen0 = ctx->protected_gen;
			mxfs_pal_mutex_unlock(ctx->prot_lock);
			dl_ctx_lock(ctx);
			excl_node = ctx->excl_post_node;
			excl_seq = ctx->excl_post_seq;
			obl_gen0 = ctx->obl_scan_gen;
			/* captured here, at the pass's entry: with dl_hb_beat_thread a
			 * beat that lands during the pass publishes after this read
			 * and earns nothing for this pass, only for the next */
			obl_scan_ok = READ_ONCE(ctx->obl_scan_pub_valid) &&
				      READ_ONCE(ctx->obl_scan_pub) == obl_gen0 &&
				      !READ_ONCE(mxfs_dbg_obl_observe_suppress);
			obl_pub_ok = obl_scan_ok;
			obl_held0 = ctx->obl_admit_held &&
				    READ_ONCE(mxfs_dl_obl_admit_credit);
			obl_hgen0 = ctx->obl_admit_gen;
			dl_ctx_unlock(ctx);
			pass_t0 = mxfs_pal_time_ms();
			if (READ_ONCE(mxfs_dl_observer_valid)) {
				uint64_t own = READ_ONCE(ctx->hb_last_ok_ms);
				bool gap = !own || (pass_t0 > own &&
					pass_t0 - own > 2 * MXFS_DISKLOCK_HB_INTERVAL_MS);

				if (gap) {
					obs_ok = false;
					if (!ctx->obs_gap)
						mxfs_pal_log(MXFS_LOG_WARN,
						    "mxfs: P-HB-OBSERVER-GAP own_beat_age_ms=%llu -- "
						    "this node's own beats are not landing, so the "
						    "peers' standing stamps say nothing: no death is "
						    "declared until they land again (dl_observer_valid)",
						    (unsigned long long)(own ? pass_t0 - own : 0));
					ctx->obs_gap = true;
				} else if (ctx->obs_gap) {
					uint32_t s, n = 0;

					for (s = 0; s < MXFS_DISKLOCK_HB_SLOTS; s++) {
						if (!ctx->monitored[s])
							continue;
						ctx->node_track[s].equal_samples = 0;
						ctx->node_track[s].last_change_ms = pass_t0;
						n++;
					}
					ctx->obs_gap = false;
					mxfs_pal_log(MXFS_LOG_WARN,
					    "mxfs: P-HB-OBSERVER-GAP-END restarted=%u -- this "
					    "node's own beats land again; every monitored peer's "
					    "dead window starts over now (dl_observer_valid)", n);
				}
			}

			/*
			 * One read of the whole table per pass.  Under sustained bulk
			 * I/O every request waits out the device queue (0.3-0.5 s
			 * measured on an SCST LUN and a 1 GbE iSCSI NAS); 63 serial
			 * single-slot reads put 63 of those waits between two beats,
			 * and the 30 s lease expired with nothing stalled
			 * (D-2NETMESH-BOTH-NODES-WITHDRAW-HB-LEASE-EXPIRED-UNDER-SEQ-WRITE-0-90-132).
			 * Each 512-byte record is still read whole.  A timeout or a
			 * busy worker leaves every slot unread this pass, exactly as a
			 * timed-out single-slot read leaves that slot; any other error
			 * falls back to single-slot reads, so one bad sector cannot
			 * blind this monitor to every peer.
			 */
			hb_split = false;
			if (mxfs_dl_hb_table_read) {
				uint64_t t = mxfs_pal_time_ms();

				tbl_obs_ms = t;
				pass_read_issue_ms = t;
				if (READ_ONCE(mxfs_dbg_hb_monitor_unread)) {
					/* TEST ONLY: as an abandoned read returns */
					hb_tbl_rc = -ETIMEDOUT;
					(void)atomic_inc_return(&mxfs_dbg_hb_monitor_unread_n);
				} else if (sr && READ_ONCE(mxfs_dl_hb_slot_reads)) {
					/* ONE COMMAND PER SLOT (dl_hb_slot_reads):
					 * each slot's outcome is in sr->rc */
					hb_slot_reads_run(ctx, sr, hb_tbl);
					hb_split = true;
					hb_tbl_rc = 0;
				} else {
					/* on the PAL's path, never through the map
					 * (see HB_IO_READ_PRIO); into the monitor's
					 * own table (DL_READ_NOLOCK) */
					DL_READ_NOLOCK(ctx,
					    hb_tbl_rc = hb_read_prio(ctx,
							ctx->base_offset, hb_tbl,
							MXFS_DISKLOCK_HB_SIZE));
				}
				hb_tbl_ms = mxfs_pal_time_ms() - t;
			} else {
				/* the control: every slot takes the single-slot read */
				hb_tbl_rc = -EOPNOTSUPP;
				hb_tbl_ms = 0;
			}

			/* what the per-slot work costs beyond the table read */
			ctx->hb_mon_reads = 0;
			ctx->hb_mon_read_ms = 0;
			ctx->hb_mon_lockwait_ms = 0;
			ctx->hb_mon_lockwaits = 0;
			ctx->hb_mon_lockwait_max_ms = 0;
			ctx->hb_mon_lockwait_fn = NULL;
			ctx->hb_mon_lockwait_line = 0;
			ctx->hb_mon_active = true;

			for (slot = 0; slot < MXFS_DISKLOCK_HB_SLOTS; slot++) {
				struct mxfs_disklock_node_track *nt;
				uint64_t off;
				uint64_t obs_ms = 0;	/* when this slot's read was issued */
				int rr;
				int trc;	/* this slot's outcome in the pass's read */
				/* this slot's own read made before ctx->lock (beat split) */
				bool slot_read_early;
				int crr;	/* confirm-before-evict re-read rc */
				/*
				 * the death that fire_dead declares is named
				 * EXPLICITLY — {victim_node, victim_epoch} — instead of being
				 * read back out of slot_node_id[]/node_track[] by the
				 * consumer.  Both of those are rebased onto the SUCCESSOR
				 * before the predecessor's death is dispatched (the
				 * auto-monitor re-arm clobbers slot_node_id, and the
				 * epoch-change arm used to adopt the new incarnation), so a
				 * read-back names the LIVE node as the victim.
				 */
				mxfs_node_id_t victim_node;
				mxfs_epoch_t victim_epoch = 0;
				int dead_k = (int)ctx->dead_threshold;
				/* the stale count reached AND its window run (check_dead) */
				bool count_due = false;
				/* dl_death_cas_confirm: the death below is on the count and
				 * its confirm read showed the victim's live record, stamp
				 * unchanged (set only on the fall-through into fire_dead) */
				bool conf_seen = false;
				/* Rebase state: the successor incarnation to resume tracking
				 * once the predecessor's death has been dispatched. */
				bool rebase_inc = false;
				mxfs_epoch_t rebase_epoch = 0;
				uint64_t rebase_ts = 0;
				mxfs_node_id_t rebase_node = 0;

				if (!ctx->running) {
					prot_complete = false;
					pass_done = false;
					break;
				}
				HB_MON_GATE("slot");

				if ((int)slot == ctx->local_slot)
					continue;

				nt = &ctx->node_track[slot];
				victim_node = ctx->slot_node_id[slot];
				off = ctx->base_offset + (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;

				/* the pass's read of this slot: the table's, or
				 * this slot's own command (dl_hb_slot_reads) */
				trc = hb_split ? sr->rc[slot] : hb_tbl_rc;
				/*
				 * BEAT-SPLIT-2 (C2a): a slot the pass's read left
				 * unread for an error is read again on its own.  Under
				 * the beat split that read is made before ctx->lock,
				 * into the monitor's own buffer, and observed under the
				 * lock below exactly as the table's copy is: that copy
				 * was read without the lock too (DL_READ_NOLOCK).
				 */
				slot_read_early = ctx->beat_split && trc != 0 &&
						  trc != -ETIMEDOUT && trc != -EBUSY;
				rr = -ENODATA;
				if (slot_read_early) {
					obs_ms = mxfs_pal_time_ms();
					pass_read_issue_ms = obs_ms;
					(void)atomic_inc_return(&mxfs_dl_ctxlock_noio_reads_n);
					rr = hb_read_prio(ctx, off, rhb, sizeof(*rhb));
				}
				dl_ctx_lock(ctx);
				if (trc == 0) {
					memcpy(rhb, hb_tbl + (size_t)slot * MXFS_DISKLOCK_RECORD_SIZE,
					       sizeof(*rhb));
					obs_ms = tbl_obs_ms;
					rr = 0;
				} else if (trc == -ETIMEDOUT || trc == -EBUSY) {
					rr = trc;
				} else if (slot_read_early) {
					/* read above, before the lock */
				} else {
					obs_ms = mxfs_pal_time_ms();
					pass_read_issue_ms = obs_ms;
					/* on the PAL's path, never through the map (see
					 * HB_IO_READ_PRIO) */
					rr = hb_read_prio(ctx, off, rhb, sizeof(*rhb));
				}
				/* observe the writer's PR key while the record is
				 * fresh; frozen per exact incarnation (see hb_ident_observe). */
				if (rr == 0)
					hb_ident_observe(ctx, slot, rhb);
				/* the freeze proof's view of this slot, this pass */
				if (rr == 0)
					oblp_view_fill(ctx, slot, rhb, &ctx->oblp_cur[slot]);
				else
					memset(&ctx->oblp_cur[slot], 0,
					       sizeof(ctx->oblp_cur[slot]));
				dl_ctx_unlock(ctx);

				/*
				 * protected-victim mask.  Any validated descriptor
				 * at stage >= SNAPSHOTTING protects this slot's CAW authority
				 * bits; an unreadable record keeps last pass's answer.
				 */
				if (rr == 0) {
					const struct mxfs_recov_desc *pdsc = recov_desc_of(rhb);

					if (pdsc && pdsc->stage >= MXFS_RECOV_STAGE_FENCING)
						prot_mask |= 1ULL << slot;
					/* 0.85.0: the OPEN-obligation observer sees every
					 * readable sector every pass (see recov_obl_observe);
					 * a case it could not install here earns no scan */
					if (!recov_obl_observe(ctx, (int)slot, rhb, obs_ms))
						obl_scan_ok = false;
				} else {
					prot_mask |= ctx->protected_mask & (1ULL << slot);
					obl_scan_ok = false;	/* unread is unscanned */
					obl_all_read = false;
				}

				/*
				 * D2: a slot in recovery-pending
				 * is owned by the recovery protocol — the elected
				 * replayer zeroes it only AFTER the dead node's log
				 * slice is durably replayed.  Watch for that transition
				 * (or a rejoin: same node, new epoch — its own mount
				 * recovery replayed the slice) and only then run the
				 * DEFERRED local purge via recovered_cb.  FUA-confirm
				 * before releasing the barrier: a stale cached read must
				 * not unfreeze the dead node's grants early.
				 */
				{
					bool pend;
					mxfs_node_id_t pn;
					mxfs_epoch_t pe;

					dl_ctx_lock(ctx);
					pend = ctx->recovery_pending[slot];
					pn = ctx->pending_node[slot];
					pe = ctx->pending_epoch[slot];
					dl_ctx_unlock(ctx);

					if (pend) {
						/*
						 * the predicate SPLITS (design review rule 3).
						 * A RECOVERY_GUARD carrying a descriptor that names
						 * this victim means FENCED, not RECOVERED — its
						 * grants are deliberately frozen and the deferred
						 * local purge must stay armed.  Only the final
						 * zeroing (CONSUMABLE) releases it.
						 */
						bool still_dead_stamp = (rr == 0) &&
						    hb_still_dead_stamp(rhb, pn, pe);

						/*
						 * view_follow_released: the elected replayer
						 * has written GRANTS_RELEASED for exactly this
						 * incarnation and dropped it from its view
						 * (v5_dead_grants_retire); follow it now, not when
						 * the slot reads zeroed (see the typedef).  The
						 * descriptor is the strict reader's (crc bound to
						 * the victim's identity), and stages only move
						 * forward, so a lagging read can only be late.
						 * Once per incarnation; the deferred local purge
						 * still waits for the zeroed slot below.
						 */
						if (still_dead_stamp && ctx->released_seen_cb) {
							const struct mxfs_recov_desc *gd =
							    recov_desc_of(rhb);
							bool first = false;

							if (gd && !hb_gen_foreign(ctx, rhb) &&
							    gd->stage >=
								MXFS_RECOV_STAGE_GRANTS_RELEASED &&
							    gd->victim_node == pn &&
							    gd->victim_slot == slot &&
							    inc_eq(gd->victim_epoch, pe)) {
								dl_ctx_lock(ctx);
								first = !inc_eq(
								    ctx->released_seen_epoch[slot], pe);
								if (first)
									ctx->released_seen_epoch[slot] = pe;
								dl_ctx_unlock(ctx);
							}
							if (first)
								HB_MON_GATE("released-seen");
							if (first)
								ctx->released_seen_cb(
								    ctx->released_seen_cb_data,
								    (int)slot, pn, pe,
								    gd->owner_node);
						}

						/*
						 * (#92, ruling item 4): the pending victim's
						 * slot reads as its OWN CLEAN RELEASE STAMP — the
						 * death was declared from a stale read that raced
						 * mxfs_disklock_release_slot, and the node in fact
						 * unmounted cleanly.  The stamp keeps
						 * hb_still_dead_stamp() TRUE forever (node+epoch
						 * intact under EMPTY), so without this arm the
						 * barrier never lifts: no replayer can fence an
						 * EMPTY slot (fence_intent → -ESTALE, the observed
						 * P238-FENCE-NOINTENT rc=-116 livelock).  FUA-confirm,
						 * then run the DEDICATED unlatch: clear the pending
						 * marker and fire the clean-departure callback —
						 * NOT recovered_cb (there was no recovery, and the
						 * P163 purge path's death machinery -- fence, replay,
						 * dead_nodes, which also drops the departer's queued
						 * messages -- does not apply; the clean-departure
						 * callback only marks the id departed so it is not
						 * admitted again, see clean_depart_retire_id).
						 */
						/*
						 * the pending victim's slot reads as its
						 * own RETIRE_PENDING release stamp — settle it
						 * first.  Key absent → the record becomes EMPTY and
						 * the clean-departure arm below unlatches; key
						 * present past grace → WITHDRAWN, and the recovery
						 * pipeline (whose recovery_begin refused the
						 * RETIRE_PENDING image with -ESTALE) proceeds on
						 * its next attempt.
						 */
						if (rr == 0 && still_dead_stamp &&
						    hb_retire_pending(ctx, rhb) &&
						    rhb->node_id == pn) {
							int rs;

							HB_MON_GATE("retire-settle-pend");
							rs = hb_retire_settle(ctx, slot, off, rhb,
									      false);

							/* anything but EMPTY (WAITING,
							 * WITHDRAWN, CHANGED, error) is left for the
							 * next lap's plain read to classify — the
							 * WITHDRAWN arm below picks a WITHDRAWN up
							 * then (one-lap latency, by design). */
							if (rs != HB_RETIRE_EMPTY)
								continue;
						}

						if (rr == 0 && still_dead_stamp &&
						    hb_clean_empty_match(ctx, rhb, pn, pe)) {
							DL_READ_NOLOCK(ctx,
							    crr = hb_read_prio(ctx, off, rhb,
									       sizeof(*rhb)));
							if (crr == 0 &&
							    hb_clean_empty_match(ctx, rhb, pn, pe)) {
								HB_MON_GATE("clean-depart-pend");
								mxfs_disklock_clear_recovery_pending(
								    ctx, (int)slot, pn, pe);
								mxfs_pal_log(MXFS_LOG_WARN,
								    "mxfs: P163-CLEAN-DEPART-PEND slot=%u "
								    "node=%u inc=%llu -- pending victim's slot "
								    "is its own clean release stamp (FUA "
								    "confirmed); unlatching WITHOUT recovery",
								    slot, pn, (unsigned long long)pe);
								if (ctx->clean_depart_cb)
									ctx->clean_depart_cb(
									    ctx->clean_depart_cb_data,
									    (int)slot, pn, pe);
								dl_ctx_lock(ctx);
								nt->last_epoch      = 0;
								nt->last_timestamp  = 0;
								nt->live            = false;
								nt->changed_samples = 0;
								nt->equal_samples   = 0;
								nt->evict_seen      = false;
								nt->seq_seen        = false;
								ctx->monitored[slot] = false;
								dl_ctx_unlock(ctx);
							}
							continue;
						}

						/*
						 * a GUARD record carrying a VALID terminal
						 * outcome + F_QUARANTINED is the recovery owner's
						 * durable "this slice will NEVER be recovered"
						 * verdict (ruling).  Import it — once per
						 * (victim_epoch, publish_seq) — so this node
						 * quarantines the victim's domain instead of timing
						 * out into its own shutdown.  The deferred local
						 * purge stays armed: quarantine is terminal, the
						 * slot never becomes CONSUMABLE on its own.
						 */
						if (rr == 0 && still_dead_stamp) {
							const struct mxfs_recov_outcome *oc = NULL;
							const struct mxfs_recov_desc *qd =
							    recov_desc_of(rhb);
							int src = recov_outcome_structural(ctx, rhb,
											   (int)slot, &oc);

							/*
							 * (design-consult ruling Q1): the old arm fired
							 * the import cb only when
							 * oc->outcome == TERMINAL_REFUSED.  That filter
							 * was itself a BYPASS of the one validator: a
							 * crc-valid record carrying an unknown outcome
							 * kind was skipped silently, pass after pass, so
							 * a QUARANTINED slot never quarantined any live
							 * peer and the D-513 park/timeout shape returned.
							 * Every structurally readable outcome now reaches
							 * the callback, which owns the semantic verdict
							 * and fails closed on anything it rejects.
							 */
							if (src == 0) {
								bool fresh;

								dl_ctx_lock(ctx);
								fresh = !inc_eq(
									ctx->outcome_seen_epoch[slot],
									oc->victim_epoch) ||
									oc->publish_seq >
									    ctx->outcome_seen_seq[slot];
								if (fresh) {
									ctx->outcome_seen_epoch[slot] =
									    oc->victim_epoch;
									ctx->outcome_seen_seq[slot] =
									    oc->publish_seq;
								}
								dl_ctx_unlock(ctx);

								/* before the import, not before the
								 * dedup above: a pass the gate ends
								 * leaves this verdict to no one, and
								 * this node is stopping */
								if (fresh)
									HB_MON_GATE("recov-outcome");
								if (fresh) {
									mxfs_pal_log(MXFS_LOG_ERR,
									    "mxfs: P241-RECOV-TERMINAL-IMPORT "
									    "slot=%u victim=%u/%llu reason=%u "
									    "domain=%u ag_mask=0x%llx seq=%llu "
									    "-- peer %u published a terminal "
									    "verdict; handing it to the validator",
									    slot, oc->victim_node,
									    (unsigned long long)oc->victim_epoch,
									    oc->reason, oc->domain_kind,
									    (unsigned long long)oc->ag_mask,
									    (unsigned long long)oc->publish_seq,
									    oc->owner_node);
									if (ctx->recov_outcome_cb)
										ctx->recov_outcome_cb(
										    ctx->recov_outcome_cb_data,
										    (int)slot, oc);
								}
							}

							/*
							 * (ruling item 8): QUARANTINED
							 * with outcome bytes that DO NOT validate is a
							 * persistent corruption of a terminal verdict —
							 * it must never be silently skipped pass after
							 * pass.  Alert once per slot, and fire the
							 * import cb with oc == NULL EVERY pass (the
							 * fail-closed fswide contract; there is no
							 * (epoch, seq) to dedup on, importers are
							 * idempotent).  The all-zero outcome region
							 * (intent-path quarantine) is NOT this case —
							 * it is a legitimate terminal state with no
							 * domain evidence, handled by the read_outcome
							 * -ENODATA arm at import time.
							 *
							 * -EPROTO joins -EBADMSG here.  A
							 * descriptor whose bytes do not parse, or whose
							 * victim_slot names a different slot, is exactly
							 * as unreadable as a torn verdict, and the
							 * synchronous readers already fail closed on it.
							 * -ESTALE (pre-mkfs ghost) does NOT: it is not
							 * this filesystem's recovery object at all.
							 */
							if (src == -EBADMSG || src == -EPROTO) {
								bool first;

								dl_ctx_lock(ctx);
								first = !ctx->outcome_badcrc_alerted[slot];
								ctx->outcome_badcrc_alerted[slot] = true;
								dl_ctx_unlock(ctx);

								if (first)
									mxfs_pal_log(MXFS_LOG_ERR,
									    "mxfs: P241-RECOV-OUTCOME-BADCRC "
									    "slot=%u victim=%u rc=%d -- PERSISTENT: "
									    "quarantined/guarded slot carries "
									    "unreadable verdict state; no domain "
									    "evidence exists, failing closed "
									    "FSWIDE until operator action",
									    slot, qd ? qd->victim_node : 0, src);
								HB_MON_GATE("recov-outcome-unreadable");
								if (ctx->recov_outcome_cb)
									ctx->recov_outcome_cb(
									    ctx->recov_outcome_cb_data,
									    (int)slot, NULL);
							}
						}

						if (rr == 0 && !still_dead_stamp) {
							DL_READ_NOLOCK(ctx,
							    crr = hb_read_prio(ctx, off, rhb,
									       sizeof(*rhb)));
							if (crr == 0 &&
							    !hb_still_dead_stamp(rhb, pn, pe)) {
								bool successor =
								    rhb->magic == MXFS_DISKLOCK_MAGIC &&
								    rhb->flags ==
									MXFS_DISKLOCK_FLAG_ACTIVE &&
									!hb_gen_foreign(ctx, rhb);

								HB_MON_GATE("recovered");
								mxfs_disklock_clear_recovery_pending(
								    ctx, (int)slot, pn, pe);
								mxfs_pal_log(MXFS_LOG_WARN,
								    "mxfs: P163-RECOVERED slot=%u node=%u -- "
								    "dead slice replay complete (slot "
								    "reclaimed); running deferred local purge",
								    slot, pn);
								if (ctx->recovered_cb)
									ctx->recovered_cb(ctx->recovered_cb_data,
											  (int)slot, pn);
								/*
								 * retire the victim's tracking state
								 * with the victim.  Leaving last_epoch
								 * pinned to the departed incarnation makes
								 * the NEXT occupant of this slot read as an
								 * epoch change against a node that is already
								 * fully recovered — a spurious second death,
								 * whose first act is a per-node fence.
								 *
								 * If a successor already holds the slot,
								 * inherit the slot's membership standing so
								 * it enters dead-detection immediately (an
								 * ACTIVE record proves ownership, not
								 * liveness).  Otherwise forget the slot
								 * entirely and let the auto-monitor
								 * re-baseline on whoever claims it next.
								 */
								dl_ctx_lock(ctx);
								nt->changed_samples = 0;
								nt->equal_samples   = 0;
								nt->evict_seen      = false;
								nt->seq_seen        = false; /* #92 */
								/* a new tenancy: no beat bound yet */
								WRITE_ONCE(nt->beat_lb_ms, 0);
								if (successor) {
									nt->last_epoch     = rhb->epoch;
									nt->last_timestamp = rhb->timestamp_ms;
									nt->last_change_ms = mxfs_pal_time_ms();
									nt->live           = true;
									ctx->monitored[slot]    = true;
									ctx->slot_node_id[slot] = rhb->node_id;
								} else {
									nt->last_epoch     = 0;
									nt->last_timestamp = 0;
									nt->live           = false;
									ctx->monitored[slot]    = false;
								}
								dl_ctx_unlock(ctx);
							}
						}
						continue;
					}
				}

				/*
				 * D2: explicit WITHDRAWN stamp =
				 * voluntary death declaration by a force-shutdown FS.
				 * Confirmed via a cache-piercing re-read (same
				 * discipline as the stale-HB dead-confirm below), it
				 * skips the 31-sample window entirely — peers must start
				 * fence+replay within seconds, with the withdrawn node's
				 * grants frozen meanwhile.  This replaces the old
				 * withdraw_release_all instant-promotion (which handed
				 * peers the withdrawn node's TORN, unreplayed state —
				 * PROVEN drc@16 r13 dirent→freed-inode dangle).
				 */
				/* fire on FIRST SIGHT — no prior-liveness
				 * requirement.  A WITHDRAWN record left by a node that died
				 * (or unmounted) before this monitor ever tracked it is
				 * still a dirty slice needing fence+replay; requiring
				 * `monitored && live` made a no-survivor withdrawn slice
				 * permanently unreachable (the !monitored arm below just
				 * skips it).  The recovery_pending latch above prevents
				 * re-fire once recovery starts, and the WITHDRAWN record
				 * itself names the victim — no tracking state is needed. */
				/*
				 * RETIRE_PENDING on first sight, tracked or not
				 * (same reasoning as the WITHDRAWN arm below: the record
				 * names its own writer).  Settled to EMPTY → the clean-
				 * departure arm below retires the tracking; expired to
				 * WITHDRAWN → the WITHDRAWN arm below fires the death; still
				 * within grace → nothing else may classify this slot this
				 * lap (in particular it must not count toward the stale
				 * window: the release stopped the heartbeat on purpose).
				 */
				if (rr == 0 && hb_retire_pending(ctx, rhb)) {
					int rs;

					HB_MON_GATE("retire-settle");
					rs = hb_retire_settle(ctx, slot, off, rhb, false);

					if (rs < 0 || rs == HB_RETIRE_WAITING)
						continue;
					/* EMPTY / WITHDRAWN / CHANGED: rhb is the sector's
					 * CURRENT image (CHANGED re-reads it after a
					 * lost CAS — never the stale pending image); fall
					 * through and classify it. */
				}

				if (rr == 0 && rhb->magic == MXFS_DISKLOCK_MAGIC &&
				    rhb->flags == MXFS_DISKLOCK_FLAG_WITHDRAWN &&
				    !hb_gen_foreign(ctx, rhb)) {
					DL_READ_NOLOCK(ctx,
					    crr = hb_read_prio(ctx, off, rhb,
							       sizeof(*rhb)));
					if (crr == 0 && rhb->magic == MXFS_DISKLOCK_MAGIC &&
					    rhb->flags == MXFS_DISKLOCK_FLAG_WITHDRAWN) {
						mxfs_pal_log(MXFS_LOG_WARN,
						    "mxfs: P163-WITHDRAW-SEEN slot=%u node=%u -- "
						    "peer declared voluntary death (FS shutdown); "
						    "initiating recovery now",
						    slot, rhb->node_id);
						/* The WITHDRAWN record is the victim's OWN final
						 * record, so its stamp names the victim directly —
						 * no successor is involved and nothing is rebased. */
						hb_rebase_epoch(ctx, nt, slot, rhb, "withdrawn");
						victim_node = rhb->node_id;
						victim_epoch = nt->last_epoch;
						goto fire_dead;
					}
				}

				/*
				 * (D-0519): a CERTIFIED FENCE DESCRIPTOR on first
				 * sight.  The node that expires a RETIRE_PENDING record (or
				 * sees a WITHDRAWN stamp) fences within milliseconds and
				 * rewrites the sector as a RECOVERY_GUARD carrying the
				 * certificate — chain 72 unknown arm: EXPIRED-WITHDRAWN
				 * 5169.000, WITHDRAW-SEEN .008, FENCE-INTENT .0084, so the
				 * WITHDRAWN image existed for ~8 ms.  Every other peer's 2 s
				 * lap missed it and, until now, classified the GUARD record
				 * as "inactive" below: 31 equal samples, 62 s, then the
				 * death — the elected replayer included ("heartbeat expired
				 * after 31 checks" at 5230.6, recovery complete at 5262 —
				 * 93 s after the fence, while the victim's own remount was
				 * refused P300-CLAIM-EXHAUSTED for want of that slot).  The
				 * certificate names the victim (node, incarnation) and
				 * proves its exclusion; nothing is learned by waiting.
				 * FUA-confirm, then fire the death exactly as the WITHDRAWN
				 * arm does: expire_cb marks it pending, v5_handle_node_death
				 * finds the certificate (P238-FENCE-DONE) and dispatches
				 * the election.  Once per (victim, incarnation) per slot;
				 * an attempt still at stage < FENCED is the prover's, and
				 * carries no exclusion proof yet — the stale window remains
				 * the backstop for that and for a refused pending mark.
				 */
				if (rr == 0 && rhb->magic == MXFS_DISKLOCK_MAGIC &&
				    rhb->flags == MXFS_DISKLOCK_FLAG_RECOVERY_GUARD &&
				    !hb_gen_foreign(ctx, rhb)) {
					const struct mxfs_recov_desc *fd = recov_desc_of(rhb);
					bool fresh = false;

					/* fr_stab_cert_arm: a certified exclusion is durable
					 * at SNAPSHOTTING, before the seal FENCED-SEEN waits
					 * for; tell v5 once per incarnation (it re-validates) */
					if (ctx->excl_seen_cb && fd &&
					    fd->stage >= MXFS_RECOV_STAGE_SNAPSHOTTING &&
					    fd->victim_node && fd->victim_slot == slot &&
					    inc_valid(fd->victim_epoch)) {
						bool first;

						dl_ctx_lock(ctx);
						first = !inc_eq(ctx->excl_seen_epoch[slot],
								fd->victim_epoch);
						if (first)
							ctx->excl_seen_epoch[slot] = fd->victim_epoch;
						dl_ctx_unlock(ctx);
						if (first)
							HB_MON_GATE("excl-seen");
						if (first)
							ctx->excl_seen_cb(ctx->excl_seen_cb_data,
									  (int)slot, fd->victim_node,
									  fd->victim_epoch);
					}
					if (fd && fd->stage >= MXFS_RECOV_STAGE_FENCED &&
					    fd->victim_node && fd->victim_slot == slot &&
					    inc_valid(fd->victim_epoch)) {
						dl_ctx_lock(ctx);
						fresh = ctx->fenced_seen_node[slot] != fd->victim_node ||
							!inc_eq(ctx->fenced_seen_epoch[slot],
								fd->victim_epoch);
						dl_ctx_unlock(ctx);
					}
					if (fresh) {
						DL_READ_NOLOCK(ctx,
						    crr = hb_read_prio(ctx, off, rhb,
								       sizeof(*rhb)));
						fd = crr == 0 ? recov_desc_of(rhb) : NULL;
						if (fd && fd->stage >= MXFS_RECOV_STAGE_FENCED &&
						    fd->victim_node && fd->victim_slot == slot &&
						    inc_valid(fd->victim_epoch)) {
							mxfs_node_id_t vn = fd->victim_node;
							mxfs_epoch_t ve = fd->victim_epoch;

							dl_ctx_lock(ctx);
							ctx->fenced_seen_node[slot]  = vn;
							ctx->fenced_seen_epoch[slot] = ve;
							dl_ctx_unlock(ctx);
							mxfs_pal_log(MXFS_LOG_WARN,
							    "mxfs: P163-FENCED-SEEN slot=%u node=%u inc=%llu "
							    "prover=%u stage=%u -- a peer certified this "
							    "incarnation's fence (FUA confirmed); declaring "
							    "the death now instead of after %d silent samples",
							    slot, vn, (unsigned long long)ve,
							    fd->fence_prover_node, fd->stage,
							    ctx->dead_threshold);
							/* The certificate is the authority on the
							 * incarnation (its crc covers the victim
							 * identity); no header rebase needed. */
							nt->last_epoch = ve;
							nt->inc_zero_logged = false;
							victim_node = vn;
							victim_epoch = ve;
							goto fire_dead;
						}
					}
				}

				/*
				 * (#92, ruling item 2): CLEAN DEPARTURE.  A tracked
				 * slot reading FLAG_EMPTY with the stamp of the occupant we
				 * were monitoring is mxfs_disklock_release_slot's clean
				 * unmount, not a death.  Before this arm the EMPTY record
				 * fell into the inactive branch below, accumulated
				 * equal_samples, and fired the FULL death machinery —
				 * expire_cb → per-node fence → recovery election — against
				 * a node that said goodbye properly (the 31-way
				 * mass-unmount false-death storm).  FUA-confirm the stamp
				 * (a successor's claim CAS may have landed between the
				 * plain read and now), then retire the tracking state
				 * quietly: no fence, no expire_cb, no pending latch, and
				 * the sector is left untouched (peers still need the stamp
				 * for their own matching; the next claimant consumes it).
				 */
				if (rr == 0 && ctx->monitored[slot] &&
				    hb_clean_empty_match(ctx, rhb, victim_node,
							 nt->last_epoch)) {
					DL_READ_NOLOCK(ctx,
					    crr = hb_read_prio(ctx, off, rhb,
							       sizeof(*rhb)));
					if (crr == 0 &&
					    hb_clean_empty_match(ctx, rhb, victim_node,
								 nt->last_epoch)) {
						mxfs_pal_log(MXFS_LOG_WARN,
						    "mxfs: P163-CLEAN-DEPART slot=%u node=%u "
						    "inc=%llu -- clean slot release observed (FUA "
						    "confirmed); retiring tracking WITHOUT recovery",
						    slot, victim_node,
						    (unsigned long long)nt->last_epoch);
						HB_MON_GATE("clean-depart");
						if (ctx->clean_depart_cb)
							ctx->clean_depart_cb(ctx->clean_depart_cb_data,
									     (int)slot, victim_node,
									     nt->last_epoch);
						nt->last_epoch      = 0;
						nt->last_timestamp  = 0;
						nt->live            = false;
						nt->changed_samples = 0;
						nt->equal_samples   = 0;
						nt->evict_seen      = false;
						nt->seq_seen        = false;
						ctx->monitored[slot] = false;
						continue;
					}
					/* Confirm refuted the EMPTY (successor claimed it, or
					 * the read failed): fall through and classify whatever
					 * the confirm read actually returned. */
				}

				if (rr < 0 ||
				    rhb->magic != MXFS_DISKLOCK_MAGIC ||
				    rhb->flags != MXFS_DISKLOCK_FLAG_ACTIVE ||
				    hb_gen_foreign(ctx, rhb)) {
					/*
					 * Inactive / garbage / foreign-generation slot (
					 * pre-mkfs ghost writers must never become tracked
					 * members).  Only run the dead-detection state machine
					 * for slots we were already monitoring; an unclaimed
					 * slot is simply skipped.
					 */
					if (!ctx->monitored[slot])
						continue;
					/* dl_observer_valid: a read that failed showed
					 * nothing, so it is no sample */
					if (rr < 0 && READ_ONCE(mxfs_dl_observer_valid))
						continue;
					nt->equal_samples++;
					nt->changed_samples = 0;
					goto check_dead;
				}

				/*
				 * ACTIVE peer heartbeat observed.  In CAW mode the
				 * explicit mxfs_disklock_monitor_node() wiring exists ONLY in
				 * the TCP dlm/mount.c peer-connect path — v5_mount.c (CAW)
				 * never calls it, so monitored[] stayed all-false and the
				 * inode-eviction ring (INODE_FREE + DIR_MODIFY) was NEVER
				 * consumed cross-node (producer staged fine, consumer dispatch
				 * = 0 — proven via P-EVICT-STAGE vs P-EVICT-DISPATCH).  Self-
				 * heal: auto-monitor any active peer slot we see.  Idempotent —
				 * only initialises the slot→node mapping on first sight; the
				 * dead-detection state in node_track was zeroed at create and
				 * is driven below.
				 */
				/*
				 * (D-DEAD-SLOT-REMONITORED-FROM-STALE-RECORD-BLOCKS-BOOTSTRAP-TAKEOVER)
				 * ...but not a slot this node declared dead that still
				 * shows its occupant's unchanged image: re-armed, it read
				 * "monitored, not live, recovery not resolved" until the
				 * victim's recovery completed, this node refused the
				 * bootstrap role meanwhile, and nobody could take over a page
				 * the dead node owned (an OPEN obligation case needing one
				 * never completed).  The slot is classified again as soon as
				 * its record changes.
				 */
				if (!ctx->monitored[slot] &&
				    hb_dead_image_unchanged(ctx, slot, nt, rhb)) {
					if (ctx->automon_skip_logged[slot] != rhb->epoch) {
						ctx->automon_skip_logged[slot] = rhb->epoch;
						mxfs_pal_log(MXFS_LOG_WARN,
						    "mxfs: P-AUTOMON-DEAD-SKIP slot=%u node=%u "
						    "inc=%llu stamp=%llu -- the slot shows the "
						    "unchanged image of the incarnation this node "
						    "declared dead; not re-armed until its record "
						    "changes",
						    slot, rhb->node_id,
						    (unsigned long long)rhb->epoch,
						    (unsigned long long)rhb->timestamp_ms);
					}
					continue;
				}
				if (!ctx->monitored[slot]) {
					ctx->monitored[slot] = true;
					ctx->slot_node_id[slot] = rhb->node_id;
					mxfs_pal_log(MXFS_LOG_DEBUG,
					    "mxfs: P-EVICT-AUTOMON slot=%u node=%u (CAW auto-monitor)",
					    slot, rhb->node_id);
				}

				/*
				 * consume the peer's inode-eviction ring.  For each
				 * {ino, gen} the peer published since we last scanned, invoke
				 * the XFS-layer callback to invalidate a stale NL-cached copy.
				 * All arithmetic on the publish counter is unsigned so it is
				 * wrap-safe; if we fell behind by more than the ring depth we
				 * clamp to the oldest available entry (rare — the ring depth
				 * dwarfs frees-per-HB-interval; a true gap just means a few
				 * extra entries get re-checked harmlessly, or are missed and
				 * caught by the VFS-lookup staleness trap).
				 */
				if (ctx->evict_cb &&
				    rhb->evict.magic == MXFS_EVICT_RING_MAGIC) {
					uint32_t h = rhb->evict.head_seq;
					uint16_t c = rhb->evict.count;
					uint32_t pos;

					if (c > MXFS_EVICT_RING_ENTRIES)
						c = MXFS_EVICT_RING_ENTRIES;

					if (!nt->evict_seen) {
						/* First sighting: adopt head as baseline; do not
						 * replay pre-existing history. */
						nt->last_evict_seq = h;
						nt->evict_seen = true;
					} else if ((int32_t)(h - nt->last_evict_seq) > 0 ||
						   (!mxfs_evict_ring_monotonic &&
						    h != nt->last_evict_seq)) {
						pos = nt->last_evict_seq;
						if ((uint32_t)(h - pos) > c)
							pos = h - c;        /* fell behind > ring depth */
						while (pos != h) {
							uint32_t idx = pos % MXFS_EVICT_RING_ENTRIES;
							uint64_t ino = rhb->evict.entry[idx].ino;
							uint32_t gen = rhb->evict.entry[idx].gen;
							uint32_t type = rhb->evict.entry[idx].type;

							if (ino) {
								if (dl_instr_on())
									mxfs_pal_log(MXFS_LOG_DEBUG,
									    "mxfs: P-EVICT-DISPATCH slot=%u ino=%llu type=%u seq=%u head=%u",
									    slot, (unsigned long long)ino, type,
									    pos, h);
								ctx->evict_cb(ctx->evict_cb_data, ino, gen,
									      type);
							}
							pos++;
						}
						nt->last_evict_seq = h;
					} else if (h != nt->last_evict_seq) {
						/*
						 * head_seq observed BEHIND our cursor: a stale
						 * cached heartbeat read (see the monotonic
						 * fix note above).  Do NOT replay, do NOT move
						 * the cursor back — the next fresh read resumes
						 * exactly where we left off.  Counted for the
						 * Instrumented proof that stale HB reads occur.
						 */
						static uint32_t dl_stale_hb_skips;

						dl_stale_hb_skips++;
						if (dl_stale_hb_skips <= 50 ||
						    (dl_stale_hb_skips & 1023) == 0)
							mxfs_pal_log(MXFS_LOG_WARN,
							    "mxfs: P-EVICT-STALEHB slot=%u h=%u cursor=%u skips=%u -- stale cached HB read, ring replay suppressed",
							    slot, h, nt->last_evict_seq,
							    dl_stale_hb_skips);
					}
				}

				/*
				 * Epoch change = the slot changed hands (the occupant
				 * rebooted, or a different node claimed a released slot).
				 *
				 * .  This arm used to adopt the SUCCESSOR incarnation
				 * into nt->last_epoch and then jump to fire_dead, leaving
				 * every consumer that read node_track back to name the LIVE
				 * successor as the victim.  Under required incarnation
				 * matching that is not a cosmetic mislabel — it lays a
				 * recovery guard on a live member and freezes it.  The victim
				 * is captured HERE, before anything is rebased, and the
				 * successor is picked up again only after the death has been
				 * dispatched (see the rebase block at fire_dead).
				 */
				/*
				 * (D-MONITOR-INCARNATION-DOWNGRADE-TO-ZERO, measured
				 * by tests/d_recov_zero_epoch_verify.sh on 0.41.8): a ZERO
				 * epoch on a slot whose incarnation we know is NOT a change
				 * of hands.  inc_eq(0, X) is false, so this arm used to
				 * declare the restart ('detected epoch change from X to 0'),
				 * fire the death and REBASE the cache to 0 at rebase_only —
				 * every detector then held inc 0, P238-FENCE-NOINC refused
				 * fencing authority, and when the real epoch reappeared it
				 * read as yet another restart: the slice stayed frozen
				 * forever ('NOT replayed — no proven exclusion (-61)' every
				 * 30 s).  A zero is an unreadable/spliced sector (no member
				 * at this proto_gen writes one): retain the cached
				 * incarnation (hb_rebase_epoch logs P-HB-INC-ZERO once) and
				 * fall through to the timestamp arms — a record that no
				 * longer advances expires on the CACHED incarnation and
				 * keeps its fencing authority; a later valid read equal to
				 * the cache is the same incarnation, not a successor.
				 */
				if (nt->last_epoch != 0 && !inc_valid(rhb->epoch)) {
					hb_rebase_epoch(ctx, nt, slot, rhb, "epoch-change");
				} else if (nt->last_epoch != 0 &&
				    !inc_eq(rhb->epoch, nt->last_epoch)) {
					bool already;

					victim_epoch = nt->last_epoch;
					/* victim_node is the PRE-scan snapshot: the auto-monitor
					 * re-arm above may already have retargeted
					 * slot_node_id[] at the successor. */
					rebase_inc   = true;
					rebase_epoch = rhb->epoch;
					rebase_ts    = rhb->timestamp_ms;
					rebase_node  = rhb->node_id;

					dl_ctx_lock(ctx);
					already = ctx->recovery_pending[slot] &&
						  ctx->pending_node[slot] == victim_node &&
						  inc_eq(ctx->pending_epoch[slot], victim_epoch);
					dl_ctx_unlock(ctx);

					if (already) {
						/*
						 * We already declared this exact incarnation dead and
						 * its recovery is in flight.  Re-declaring it would
						 * re-enter the expire path, whose FIRST act is a
						 * per-NODE fence — and the node is live again as the
						 * successor.  Just resume tracking the successor.
						 */
						mxfs_pal_log(MXFS_LOG_WARN,
						    "mxfs: P237-SLOT-REOCCUPIED slot=%u node=%u "
						    "victim_inc=%llu new_inc=%llu new_node=%u -- "
						    "successor tenancy observed while the "
						    "predecessor's recovery is still pending; "
						    "tracking the successor, NOT re-declaring the "
						    "death",
						    slot, victim_node,
						    (unsigned long long)victim_epoch,
						    (unsigned long long)rebase_epoch, rebase_node);
						/* #92: the tracked seq names the PREDECESSOR;
						 * drop it so the fresh-HB block re-seeds from the
						 * successor's own provenance. */
						nt->seq_seen = false;
						goto rebase_only;
					}

					/*
					 * (#92, ruling items 8+9): the successor's
					 * provenance can PROVE the predecessor departed cleanly
					 * even though we never saw the intermediate EMPTY (the
					 * release and the re-claim both landed inside one
					 * monitor interval).  The successor's chain covers every
					 * tenancy back to the last dirty consume: tracked seq S
					 * within [S' - chain, S' - 1] of the new record means
					 * the tenancy we were tracking ended in a clean release
					 * that a later claim consumed.  Unsigned arithmetic is
					 * wrap-safe; seq_seen gates against an untracked
					 * predecessor (pre-carve record or mid-tenure join),
					 * which conservatively fires instead.
					 */
					if (nt->seq_seen && hb_prov_valid(rhb) &&
					    rhb->prov.chain_len > 0) {
						uint64_t d = rhb->prov.slot_seq - nt->last_seq;

						if (d >= 1 && d <= rhb->prov.chain_len) {
							mxfs_pal_log(MXFS_LOG_WARN,
							    "mxfs: P163-CLEAN-DEPART-LINEAGE slot=%u "
							    "node=%u inc=%llu -- successor (node=%u "
							    "inc=%llu seq=%llu chain=%u) proves the "
							    "predecessor's clean release; retiring it "
							    "WITHOUT recovery",
							    slot, victim_node,
							    (unsigned long long)victim_epoch,
							    rebase_node,
							    (unsigned long long)rebase_epoch,
							    (unsigned long long)rhb->prov.slot_seq,
							    rhb->prov.chain_len);
							HB_MON_GATE("clean-depart-lineage");
							if (ctx->clean_depart_cb)
								ctx->clean_depart_cb(
								    ctx->clean_depart_cb_data,
								    (int)slot, victim_node, victim_epoch);
							/* Seed the tracked seq from the successor —
							 * rebase_only resets everything else but
							 * deliberately not these two. */
							nt->last_seq = rhb->prov.slot_seq;
							nt->seq_seen = true;
							goto rebase_only;
						}
					}

					mxfs_pal_log(MXFS_LOG_WARN,
					    "mxfs: node in slot %u has restarted "
					    "(detected epoch change from %llu to %llu), "
					    "reclaiming its resources",
					    slot, (unsigned long long)victim_epoch,
					    (unsigned long long)rebase_epoch);
					goto fire_dead;
				}

				/*
				 * A PEER EXCLUDED FROM THIS REPLICA.  The DRBD pair's fence
				 * authority isolated it, and the mount's own witness confirmed
				 * the link StandAlone with the peer's disk Outdated under the
				 * authority's receipt (mxfs_disklock_post_excluded).  DRBD
				 * completes every write it received from the peer before it
				 * reports the connection closed, and that is before it runs
				 * the fence handler (drivers/block/drbd/drbd_receiver.c,
				 * conn_disconnect → drbd_disconnected), so this record holds
				 * the peer's last beat on this replica and nothing can
				 * advance it again.  The stale window can only run out, and
				 * the authority lease it outwaits governs writes that can no
				 * longer reach this replica.  Measured on the DRBD rig
				 * (0.90.58): exclusion confirmed at +22.8 s, the window
				 * expired at +83.1 s (its passes stall while DRBD holds I/O
				 * for the handler), and everything needing the dead node's
				 * grants waited for it.  Priority re-read, then fire once,
				 * for the incarnation this monitor tracks: a successor
				 * incarnation was dispatched by the epoch-change arm above,
				 * and the fence leg still judges the exclusion itself before
				 * it certifies anything.
				 */
				if (excl_node && victim_node == excl_node &&
				    rhb->node_id == excl_node && ctx->monitored[slot] &&
				    inc_eq(rhb->epoch, nt->last_epoch)) {
					DL_READ_NOLOCK(ctx,
					    crr = hb_read_prio(ctx, off, rhb,
							       sizeof(*rhb)));
					if (crr == 0 &&
					    rhb->magic == MXFS_DISKLOCK_MAGIC &&
					    rhb->flags == MXFS_DISKLOCK_FLAG_ACTIVE &&
					    !hb_gen_foreign(ctx, rhb) &&
					    rhb->node_id == excl_node &&
					    inc_eq(rhb->epoch, nt->last_epoch)) {
						excl_used = true;
						mxfs_pal_log(MXFS_LOG_WARN,
						    "mxfs: P163-EXCLUDED-SEEN slot=%u node=%u "
						    "inc=%llu eq=%d -- excluded from this replica "
						    "by the pair's fence authority, and the "
						    "mount's witness confirmed it; declaring the "
						    "death now instead of after %d silent samples",
						    slot, excl_node,
						    (unsigned long long)nt->last_epoch,
						    nt->equal_samples, ctx->dead_threshold);
						nt->last_timestamp = rhb->timestamp_ms;
						victim_epoch = nt->last_epoch;
						goto fire_dead;
					}
				}

				if (rhb->timestamp_ms != nt->last_timestamp) {
					/* Heartbeat is fresh */
					nt->changed_samples++;
					nt->equal_samples = 0;
					nt->last_timestamp = rhb->timestamp_ms;
					nt->last_change_ms = mxfs_pal_time_ms();
					/* the beat-evidence bounds: the previous
					 * compared read held the old stamp */
					WRITE_ONCE(nt->beat_lb_ms, nt->good_issue_ms);
					WRITE_ONCE(nt->good_issue_ms, obs_ms);
					hb_rebase_epoch(ctx, nt, slot, rhb, "fresh");
					/* #92: record the occupant's slot_seq once per
					 * tenancy (provenance is constant per incarnation, so
					 * the first valid sighting is the whole story).  Every
					 * nt reset clears seq_seen so a new tenancy re-seeds. */
					if (!nt->seq_seen && hb_prov_valid(rhb)) {
						nt->last_seq = rhb->prov.slot_seq;
						nt->seq_seen = true;
					}

					if (nt->changed_samples >= MXFS_DISKLOCK_LIVE_THRESHOLD &&
					    !nt->live) {
						nt->live = true;
						mxfs_pal_log(MXFS_LOG_DEBUG,
						    "disklock: node %u (slot %u) is LIVE",
						    rhb->node_id, slot);
					}
				} else {
					/* Heartbeat is stale */
					nt->equal_samples++;
					nt->changed_samples = 0;
					WRITE_ONCE(nt->good_issue_ms, obs_ms);
				}

				/*
				 * C7 version gate — per-pass validation of every LIVE
				 * current-generation record (not just live-transitions: an
				 * epoch change, a slot reuse, or a peer that was live before
				 * our boot must all be caught; the read is already in hand so
				 * this costs one crc32c per live slot per pass).  A live
				 * incarnation without a valid equal-generation feature block
				 * is protocol-incompatible: confirm on a priority re-read of
				 * the SAME incarnation (transient corruption / stale cache
				 * must not shoot a healthy node), then fence it exactly once
				 * per (slot, epoch).  Fencing only arms after our own join
				 * gate admitted us — a joiner facing an established
				 * incompatible cluster withdraws instead (join_gate).
				 */
				if (nt->live && ctx->vergate_cb && ctx->vergate_admitted &&
				    rhb->magic == MXFS_DISKLOCK_MAGIC &&
				    rhb->flags == MXFS_DISKLOCK_FLAG_ACTIVE &&
				    !hb_gen_foreign(ctx, rhb) &&
				    (hb_feature_state(rhb) != MXFS_HBFEAT_OK ||
				     hb_transport_mismatch(ctx, rhb)) &&   /* 0.75.0 */
					!(ctx->vergate_fenced[slot] &&
					  ctx->vergate_fenced_epoch[slot] == rhb->epoch)) {
					int vfst;

					DL_READ_NOLOCK(ctx,
					    crr = hb_read_prio(ctx, off, rhb,
							       sizeof(*rhb)));
					vfst = (crr == 0) ? hb_feature_state(rhb) : MXFS_HBFEAT_OK;
					/* 0.75.0: a valid block on the other DLM transport is
					 * as incompatible as a foreign proto_gen — the two lock
					 * managers exclude nothing from each other. */
					if (crr == 0 && vfst == MXFS_HBFEAT_OK &&
					    hb_transport_mismatch(ctx, rhb))
						vfst = MXFS_HBFEAT_TRANSPORT;
					if (crr == 0 && vfst != MXFS_HBFEAT_OK &&
					    rhb->magic == MXFS_DISKLOCK_MAGIC &&
					    rhb->flags == MXFS_DISKLOCK_FLAG_ACTIVE &&
					    !hb_gen_foreign(ctx, rhb) &&
					    rhb->epoch == nt->last_epoch) {
						HB_MON_GATE("vergate");
						ctx->vergate_fenced[slot] = true;
						ctx->vergate_fenced_epoch[slot] = rhb->epoch;
						mxfs_pal_log(MXFS_LOG_ERR,
						    "mxfs: P-VERGATE slot=%u node=%u epoch=%llu "
						    "state=%d (1=legacy 2=mismatch 3=corrupt "
						    "4=transport or flock/POSIX lock switches) "
						    "proto_gen=%u ours=%u feat=0x%x ours=0x%x "
						    "(0x8 tcp, 0x40 cluster_flock, 0x80 "
						    "cluster_plock) -- live protocol-"
						    "incompatible member, fencing",
						    slot, rhb->node_id,
						    (unsigned long long)rhb->epoch, vfst,
						    rhb->feat.proto_gen, (unsigned)MXFS_PROTO_GEN,
						    rhb->feat.feat_flags &
						    (MXFS_HB_FEAT_TCP | MXFS_HB_FEAT_APP_LOCKS),
						    hb_own_feat_flags(ctx));
						ctx->vergate_cb(ctx->vergate_cb_data, (int)slot,
								rhb->node_id, rhb->epoch, vfst);
					}
				}

check_dead:
				/* Reached by fall-through or by the inactive/garbage goto:
				 * the occupant we were tracking simply stopped.  No successor
				 * is in play, so the victim IS what node_track still holds. */
				/* dl_observer_valid: no death on samples taken while this
				 * node's own beats were not landing (the window restarts
				 * when they land again) */
				if (!obs_ok)
					continue;
				victim_epoch = nt->last_epoch;
				/*
				 * 0.75.70: a record that was ALREADY frozen when this mount
				 * began monitoring it never became live, and this arm used to
				 * require live — so a crash leftover found at mount was
				 * monitored forever and never declared dead.  Measured on the
				 * two-node TCP rig after both nodes were reset with their
				 * mounts in flight (/mxfs/evidence/20260908T232151Z_restart_s558,
				 * boot journals): four stale ACTIVE records auto-monitored at
				 * mount, 'slot N stale ... will purge' for each, and 21
				 * minutes later zero deaths, zero fences, no recovery, no
				 * bootstrap node, every ledger page request parked.  A
				 * record we have watched stay frozen for the whole dead
				 * window is dead by the same standard as one we watched
				 * stop; the baseline (last_timestamp) must exist, and the
				 * FUA confirm below still applies.
				 */
				dead_k = hb_dead_threshold_for(ctx, slot, nt,
							       victim_node);
				/* THE STALE COUNT IS NOT THE WINDOW: see
				 * dl_hb_decl_window_gate.  pass_t0 was taken before
				 * this pass issued any read of this slot. */
				count_due = nt->equal_samples >= dead_k;
				if (count_due &&
				    READ_ONCE(mxfs_dl_hb_decl_window_gate) &&
				    nt->last_change_ms &&
				    pass_t0 < nt->last_change_ms +
					      (uint64_t)dead_k *
					      MXFS_DISKLOCK_HB_INTERVAL_MS) {
					count_due = false;
					(void)atomic_inc_return(&mxfs_dl_hb_decl_held_n);
					mxfs_pal_log(MXFS_LOG_WARN,
					    "mxfs: P-HB-DECL-HELD slot=%u node=%u inc=%llu "
					    "eq=%d threshold=%d since_change_ms=%llu "
					    "window_ms=%llu anchored=%d -- the stale count "
					    "is reached but the window since the read that "
					    "last saw the stamp change returned has not run; "
					    "deciding again next pass",
					    slot, victim_node,
					    (unsigned long long)victim_epoch,
					    nt->equal_samples, dead_k,
					    (unsigned long long)(pass_t0 > nt->last_change_ms ?
						pass_t0 - nt->last_change_ms : 0),
					    (unsigned long long)dead_k *
						MXFS_DISKLOCK_HB_INTERVAL_MS,
					    READ_ONCE(mxfs_dl_hb_read_anchored_sleep));
				}
				if (nt->equal_samples == (int)ctx->dead_threshold &&
				    dead_k > (int)ctx->dead_threshold)
					mxfs_pal_log(MXFS_LOG_WARN,
					    "mxfs: P-HB-PEER-WINDOW slot=%u node=%u inc=%llu "
					    "eq=%d own_threshold=%u peer_threshold=%d "
					    "published_ms=%u -- this node's own window has "
					    "run out on a silent peer whose window is longer; "
					    "it is held to the peer's, inside which its lease "
					    "may still be running",
					    slot, victim_node,
					    (unsigned long long)victim_epoch,
					    nt->equal_samples, ctx->dead_threshold, dead_k,
					    ctx->ident_obs[slot].window_ms);
				if (count_due &&
				    !nt->live && nt->last_timestamp != 0)
					mxfs_pal_log(MXFS_LOG_WARN,
					    "mxfs: P-HB-GHOST-DEAD slot=%u node=%u inc=%llu eq=%d -- "
					    "frozen since first sight (never live); declaring the "
					    "death on the ordinary path",
					    slot, victim_node, (unsigned long long)victim_epoch,
					    nt->equal_samples);
				if ((count_due ||
				     hb_member_gone(ctx, slot, nt, victim_node) ||
				     hb_peer_closed(ctx, slot, nt, victim_node)) &&
				    (nt->live || nt->last_timestamp != 0)) {
					/*
					 * the monitor read above (mxfs_pal_bdev_read) is
					 * a plain, cacheable read.  Under heavy storm load the
					 * guest block layer / SCST per-initiator cache can return
					 * a STALE heartbeat sector, so a LIVE-but-busy peer looks
					 * frozen and we falsely evict it — triggering an expensive
					 * purge_node (65536-slot FUA scan) + journal replay that
					 * starves the whole cluster (zsl / posix_multi16 verify
					 * hang).  Before evicting, CONFIRM with a FUA, cache-
					 * bypassing priority re-read.  If the heartbeat actually
					 * advanced, it was a stale-read false alarm — do not evict.
					 * Epoch-change reboots reach fire_dead via goto and skip
					 * this confirm (definite restart, no false positive).
					 */
					if (READ_ONCE(mxfs_dbg_hb_monitor_unread)) {
						/* TEST ONLY: as an abandoned read returns */
						crr = -ETIMEDOUT;
						(void)atomic_inc_return(&mxfs_dbg_hb_monitor_unread_n);
					} else {
						/* into the monitor's own buffer
						 * (DL_READ_NOLOCK) */
						DL_READ_NOLOCK(ctx,
						    crr = hb_read_prio(ctx, off, rhb,
								       sizeof(*rhb)));
					}
					/*
					 * A DEATH ON THE COUNT NEEDS A RECORD THAT WAS READ
					 * (dl_hb_confirm_required).  count_due means the
					 * block was entered on the count alone: the early
					 * paths return false once the count is reached.
					 */
					if (crr != 0 && count_due &&
					    READ_ONCE(mxfs_dl_hb_confirm_required)) {
						int held = atomic_inc_return(
							&mxfs_dl_hb_confirm_held_n);

						if (held <= 64 || (held & 255) == 0)
							mxfs_pal_log(MXFS_LOG_WARN,
							    "mxfs: P-HB-CONFIRM-UNREAD slot=%u "
							    "node=%u inc=%llu eq=%d threshold=%d "
							    "crr=%d since_change_ms=%llu held=%d "
							    "-- the stale count is due but the "
							    "confirm read of the record failed, "
							    "so it shows nothing; the "
							    "declaration is held and decided "
							    "again next pass",
							    slot, victim_node,
							    (unsigned long long)victim_epoch,
							    nt->equal_samples, dead_k, crr,
							    (unsigned long long)(pass_t0 >
								nt->last_change_ms ?
								pass_t0 - nt->last_change_ms : 0),
							    held);
						continue;
					}
					if (crr == 0 &&
					    rhb->magic == MXFS_DISKLOCK_MAGIC &&
					    rhb->flags == MXFS_DISKLOCK_FLAG_ACTIVE &&
					    !hb_gen_foreign(ctx, rhb) &&
					    rhb->timestamp_ms != nt->last_timestamp) {
						mxfs_pal_log(MXFS_LOG_DEBUG,
						    "mxfs: P-HBFALSE slot=%u last_ts=%llu fua_ts=%llu "
						    "eq=%d -- stale cached heartbeat read, NOT evicting",
						    slot,
						    (unsigned long long)nt->last_timestamp,
						    (unsigned long long)rhb->timestamp_ms,
						    nt->equal_samples);
						nt->equal_samples = 0;
						nt->changed_samples++;
						nt->last_timestamp = rhb->timestamp_ms;
						nt->last_change_ms = mxfs_pal_time_ms();
						/* this pass's compared read held the old
						 * stamp (good_issue_ms, the stale branch) */
						WRITE_ONCE(nt->beat_lb_ms, nt->good_issue_ms);
						hb_rebase_epoch(ctx, nt, slot, rhb, "fua-confirm");
						continue;
					}
					/*
					 * (#92, ruling item 3): the confirm read shows
					 * the victim's own CLEAN RELEASE STAMP — the release
					 * landed between the plain read (which still said
					 * ACTIVE/stale) and this confirm.  The old arm only
					 * cancelled on ACTIVE + advanced timestamp, so this
					 * window still fired death on a clean unmount.  Same
					 * clean retire as the monitor arm: no fence, no
					 * expire_cb, no pending latch.
					 */
					/* the confirm read found the victim's own
					 * RETIRE_PENDING stamp (release landed inside the stale
					 * window).  Settle: EMPTY → clean retire below; still
					 * within grace → not a death, re-arm the window;
					 * WITHDRAWN → fall through to fire_dead. */
					if (crr == 0 && hb_retire_pending(ctx, rhb) &&
					    rhb->node_id == victim_node) {
						int rs;

						HB_MON_GATE("retire-settle-confirm");
						rs = hb_retire_settle(ctx, slot, off, rhb,
								      false);

						/* (blocker 1): CHANGED means the sector
						 * moved under us — a peer settled it or a claimant
						 * took it.  Whatever it holds now is by definition
						 * not a stale-dead sector for victim_node: never
						 * fire_dead on it from here; the next lap's plain
						 * read classifies the new image (rebase / clean
						 * depart / withdraw).  Only the EMPTY and WITHDRAWN
						 * images WE produced for this exact victim fall
						 * through. */
						if (rs < 0 || rs == HB_RETIRE_WAITING ||
						    rs == HB_RETIRE_CHANGED) {
							nt->equal_samples = 0;
							continue;
						}
					}
					if (crr == 0 &&
					    hb_clean_empty_match(ctx, rhb, victim_node,
								 victim_epoch)) {
						mxfs_pal_log(MXFS_LOG_WARN,
						    "mxfs: P163-CLEAN-DEPART-CONFIRM slot=%u node=%u "
						    "inc=%llu -- dead-confirm read found the clean "
						    "release stamp; retiring tracking WITHOUT "
						    "recovery",
						    slot, victim_node,
						    (unsigned long long)victim_epoch);
						HB_MON_GATE("clean-depart-confirm");
						if (ctx->clean_depart_cb)
							ctx->clean_depart_cb(ctx->clean_depart_cb_data,
									     (int)slot, victim_node,
									     victim_epoch);
						nt->last_epoch      = 0;
						nt->last_timestamp  = 0;
						nt->live            = false;
						nt->changed_samples = 0;
						nt->equal_samples   = 0;
						nt->evict_seen      = false;
						nt->seq_seen        = false;
						ctx->monitored[slot] = false;
						continue;
					}
					conf_seen = count_due && crr == 0 &&
					    rhb->magic == MXFS_DISKLOCK_MAGIC &&
					    rhb->flags == MXFS_DISKLOCK_FLAG_ACTIVE &&
					    rhb->node_id == victim_node &&
					    inc_eq(rhb->epoch, victim_epoch) &&
					    rhb->timestamp_ms == nt->last_timestamp;
fire_dead:
					/* before the death's teardown, freeze and expire_cb:
					 * a node whose authority closed declares no death */
					HB_MON_GATE("expire");
					/*
					 * 0.89.66: the three clocks of the death, so the window
					 * is measured rather than assumed.  last_stamp_ms is the
					 * victim's own beat stamp (ITS clock) — its authority
					 * deadline is that plus the lease.  last_seen_ms is OUR
					 * pass that last saw the stamp change (our clock) — the
					 * dead window starts there; now_ms is where it ended.  A
					 * death reached by one of the gotos above (withdrawn
					 * stamp, certificate, epoch change) prints the same
					 * fields with checks well short of the threshold, which
					 * is how a reader tells the cooperative path from the
					 * silent one.
					 */
					mxfs_pal_log(MXFS_LOG_WARN,
					    "mxfs: node in slot %u is no longer responding "
					    "(heartbeat expired after %d checks), initiating "
					    "recovery [threshold=%d own_threshold=%u "
					    "last_stamp_ms=%llu last_seen_ms=%llu now_ms=%llu]",
					    slot, nt->equal_samples, dead_k,
					    ctx->dead_threshold,
					    (unsigned long long)nt->last_timestamp,
					    (unsigned long long)nt->last_change_ms,
					    (unsigned long long)mxfs_pal_time_ms());
					nt->live = false;
					nt->changed_samples = 0;
					nt->equal_samples = 0;
					ctx->monitored[slot] = false;
					/* the peer died/rebooted — its
					 * evict-ring head_seq restarts.  Drop our cursor baseline
					 * so the monotonic consume guard re-baselines on next
					 * sight instead of ignoring the reborn ring forever. */
					nt->evict_seen = false;
					nt->seq_seen = false;       /* #92: tenancy over */

					/* Bug 108: never use rhb->node_id here.  When the
					 * heartbeat sector has been zeroed (by
					 * disklock_purge_node) or the read failed, rhb->node_id
					 * is 0.  victim_node is the pre-scan snapshot of
					 * slot_node_id[], which monitor_node()/the auto-monitor
					 * set — and, unlike slot_node_id[] itself, it cannot have
					 * been retargeted at a successor earlier in this pass
					 * . */
					/* freeze the victim's PR key into the death
					 * snapshot for exactly this tuple BEFORE the callback
					 * (and before rebase_only may adopt a successor). */
					dl_ctx_lock(ctx);
					hb_ident_freeze_victim(ctx, slot, victim_node,
							       victim_epoch);
					/* dl_death_cas_confirm: what the deciding read saw,
					 * for this tuple only (any other path: none) */
					ctx->death_conf_valid[slot] = conf_seen;
					ctx->death_conf_node[slot]  = victim_node;
					ctx->death_conf_epoch[slot] = victim_epoch;
					ctx->death_conf_ts[slot]    = conf_seen ?
						nt->last_timestamp : 0;
					/* dl_fence_horizon: when this node first
					 * saw that stamp (every writer of
					 * last_change_ms writes a time after a read
					 * that had already seen it) */
					ctx->death_conf_seen_ms[slot] = conf_seen ?
						nt->last_change_ms : 0;
					dl_ctx_unlock(ctx);
					/* again: the freeze waited on ctx->lock */
					HB_MON_GATE("expire-cb");
					if (ctx->expire_cb)
						ctx->expire_cb(ctx->expire_cb_data, victim_node,
							       (int)slot, victim_epoch);
				}
rebase_only:
				/*
				 * — REBASE ONTO THE SUCCESSOR.
				 *
				 * fire_dead has just torn down this slot's tracking state
				 * (live = false, monitored = false).  When the death was
				 * detected *because* a successor incarnation appeared, that
				 * teardown must not leave the successor untracked: an ACTIVE
				 * record proves OWNERSHIP, not LIVENESS.  A node that claimed
				 * the slot and then died before its first heartbeat tick
				 * would otherwise never accumulate the changed_samples needed
				 * to become live, and check_dead — which requires nt->live —
				 * would never fire for it.  Its slice would be abandoned
				 * silently, with the predecessor's marker already cleared.
				 *
				 * So the successor inherits the slot's membership standing
				 * (live = true) rather than re-earning it, and enters the
				 * dead-detection state machine immediately: if it never
				 * advances its timestamp, equal_samples climbs to
				 * dead_threshold and it is declared dead on the normal path,
				 * FUA-confirmed like any other eviction.
				 */
				if (rebase_inc) {
					nt->last_epoch     = rebase_epoch;
					nt->last_timestamp = rebase_ts;
					nt->last_change_ms = mxfs_pal_time_ms();
					/* a new incarnation: no beat bound yet */
					WRITE_ONCE(nt->beat_lb_ms, 0);
					nt->equal_samples  = 0;
					nt->changed_samples = 0;
					nt->live           = true;
					nt->evict_seen     = false;   /* successor ring restarts */
					ctx->monitored[slot]    = true;
					ctx->slot_node_id[slot] = rebase_node;
				}
				continue;  /* after check_dead/fire_dead/rebase_only labels */
			}
hb_mon_stop:

			/*
			 * A pass that finished publishes what it read to the freeze proof
			 * and, when it qualified (see obl_scan_ok above), earns one scan:
			 * the next beat carries the new count.  The count moves only here,
			 * on this thread, and never by more than one per pass.
			 */
			if (pass_done) {
				uint64_t credited = 0;

				dl_ctx_lock(ctx);
				memcpy(ctx->oblp_done, ctx->oblp_cur, sizeof(ctx->oblp_done));
				ctx->oblp_pass_t0 = pass_t0;
				ctx->oblp_pass_seq++;
				/* the hold spanned the whole pass: set at its start and
				 * still set, with no clear in between */
				obl_held_credit = !obl_scan_ok && obl_held0 && obl_pub_ok &&
						  obl_all_read && ctx->obl_admit_held &&
						  ctx->obl_admit_gen == obl_hgen0;
				if ((obl_scan_ok || obl_held_credit) &&
				    ctx->obl_scan_gen == obl_gen0) {
					ctx->obl_scan_gen = obl_gen0 + 1;
					if (obl_held_credit && !ctx->obl_admit_credit_logged) {
						ctx->obl_admit_credit_logged = true;
						credited = obl_gen0 + 1;
					}
				}
				dl_ctx_unlock(ctx);
				if (credited)
					mxfs_pal_log(MXFS_LOG_INFO,
						     "disklock: P-OBL-ADMIT-CREDIT slot=%d "
						     "count=%llu gen=%llu -- a pass inside "
						     "the admission hold earned the freeze "
						     "acknowledgment (first of this hold)",
						     ctx->local_slot,
						     (unsigned long long)credited,
						     (unsigned long long)obl_hgen0);
			}

			if (prot_complete && hb_mon_gate(ctx, "protect")) {
				prot_complete = false;
				mon_stop = true;
			}
			if (prot_complete) {
				/* commit under prot_lock.  An out-of-pass
				 * publication (local proof / sync refresh) that landed while
				 * this pass was reading moved the gen — some of the sectors
				 * above predate it, so the candidate is DISCARDED and the
				 * next pass recomputes from the platter.  The check, the
				 * install and the callback are one critical section. */
				mxfs_pal_mutex_lock(ctx->prot_lock);
				if (prot_gen0 == ctx->protected_gen &&
				    prot_mask != ctx->protected_mask) {
					uint64_t was = ctx->protected_mask;

					ctx->protected_mask = prot_mask;
					mxfs_pal_log(MXFS_LOG_DEBUG,
					    "mxfs: P-RMAN-PROTECT mask=0x%llx was=0x%llx -- victim "
					    "slots whose CAW EX/PW authority is write-protected "
					    "(recovery descriptor present, stage >= FENCING) changed",
					    (unsigned long long)prot_mask, (unsigned long long)was);
					if (ctx->protect_cb)
						ctx->protect_cb(ctx->protect_cb_data, prot_mask);
				}
				mxfs_pal_mutex_unlock(ctx->prot_lock);
			}

			ctx->hb_mon_active = false;
			/* dl_auth_ride_verify: this pass read every slot */
			ride_pass_t0 = pass_t0;
			ride_pass_full = pass_done && obl_all_read;

			/* A whole pass acted on the excluded-peer posting: it is
			 * spent, whether a slot fired on it or none tracks that
			 * node any more (already dead, recovering, or departed —
			 * each has its own arm).  A newer posting stays. */
			if (excl_node && pass_done) {
				dl_ctx_lock(ctx);
				if (ctx->excl_post_seq == excl_seq)
					ctx->excl_post_node = 0;
				dl_ctx_unlock(ctx);
				if (!excl_used)
					mxfs_pal_log(MXFS_LOG_WARN,
					    "mxfs: P163-EXCLUDED-NOSLOT node=%u -- "
					    "no slot this monitor tracks holds that node's "
					    "live incarnation; the posting is spent and "
					    "the slot's own arms decide",
					    excl_node);
			}
		}

		/* monitor-pass duration for the same P-HB-SLOW attribution
		 * (the table read shares ctx->lock with the hb write).  The
		 * next beat waits for this pass, so a pass past a quarter of
		 * the lease is reported where it is seen, not only once the
		 * lease has run out. */
		/* MXFS_HB_FEAT_STALL_RIDE: what the peers read this pass say */
		if (!mon_stop)
			hb_peers_ride_update(ctx, ride_pass_t0, ride_pass_full);
		ride_pass_full = false;
		hb_mon_ms = mxfs_pal_time_ms() - hb_t1;
		if (hb_mon_ms > (uint64_t)atomic_read(&mxfs_dl_hb_mon_pass_max_ms))
			atomic_set(&mxfs_dl_hb_mon_pass_max_ms,
				   hb_mon_ms > 0x7fffffff ? 0x7fffffff : (int)hb_mon_ms);
		/* a gated pass: nothing more is credited or published, and the
		 * thread leaves as the one thread did on a closed authority */
		if (mon_stop)
			break;
		if (ctx->beat_split) {
			/*
			 * dl_hb_beat_thread: the pass against the bound it ran under
			 * (hb_mon_bound).  A beat issued after the stamp this pass
			 * began with had aged past that bound is a renewal the beat
			 * should have withheld; the beat checks before every issue, so
			 * this must never count.  Then fold the pass into the measured
			 * average, republish the bound, and stamp the pass's end.
			 */
			uint32_t bound = READ_ONCE(ctx->hb_mon_bound_ms);
			uint64_t issued = READ_ONCE(ctx->hb_beat_issue_ms);
			uint32_t avg = READ_ONCE(ctx->hb_mon_pass_avg_ms);
			uint64_t pass_ms = hb_mon_ms > 0xffffffffULL ? 0xffffffffULL :
					   hb_mon_ms;
			/* BEAT-SPLIT-2: the bound now holds one STEP, so a pass
			 * past it with beats still issued is a long progressing
			 * pass, not an over-renewal; what must never happen is a
			 * beat issued after the pass backstop ran out */
			uint64_t pcap = hb_mon_pass_cap(ctx, bound);

			if (bound && hb_mon_ms > bound) {
				bool over = issued > hb_t1 + pcap;
				int n = over ? atomic_inc_return(
					&mxfs_dl_hb_mon_overrenew_n) :
					atomic_read(&mxfs_dl_hb_mon_overrenew_n);

				mxfs_pal_log(over ? MXFS_LOG_ERR : MXFS_LOG_WARN,
					     "mxfs: P-HB-MONPASS-OVER node %u slot %d "
					     "monitor_ms=%llu bound_ms=%u pass_cap_ms=%llu "
					     "pass_avg_ms=%u "
					     "stuck=%d stuck_n=%d renewed_past_bound=%d "
					     "overrenew_n=%d last_issue_after_ms=%lld -- "
					     "a monitor pass ran past the step bound "
					     "(renewed_past_bound judges the pass "
					     "backstop pass_cap_ms)%s",
					     ctx->local_node, ctx->local_slot,
					     (unsigned long long)hb_mon_ms, bound,
					     (unsigned long long)pcap, avg,
					     READ_ONCE(ctx->hb_mon_stuck),
					     atomic_read(&mxfs_dl_hb_mon_stuck_n), over, n,
					     (long long)(issued ? (int64_t)(issued - hb_t1) :
						 -1),
					     over ? "; a beat was ISSUED after the pass "
						    "backstop ran out (the lease outlived a "
						    "stuck monitor)" :
						    "; no beat was issued after the pass "
						    "backstop ran out");
			}
			avg = avg ? (uint32_t)((7ULL * avg + pass_ms) / 8) :
				    (uint32_t)pass_ms;
			WRITE_ONCE(ctx->hb_mon_pass_avg_ms, avg);
			WRITE_ONCE(ctx->hb_mon_bound_ms, hb_mon_bound(ctx, avg));
			WRITE_ONCE(ctx->hb_mon_progress_ms, mxfs_pal_time_ms());
			WRITE_ONCE(ctx->hb_mon_pass_start_ms, 0);
		}
		{
			uint32_t lease = ctx->auth ? ctx->auth->lease_ms :
						     MXFS_DISKLOCK_AUTH_LEASE_MS;
			uint64_t now = mxfs_pal_time_ms();
			int slow_n = hb_mon_ms > 2 * MXFS_DISKLOCK_HB_INTERVAL_MS ?
				     atomic_inc_return(&mxfs_dl_hb_monslow_n) : 0;

			if (hb_mon_ms > lease / 4 &&
			    now - hb_monslow_logged_ms >= 60000) {
				hb_monslow_logged_ms = now;
				mxfs_pal_log(MXFS_LOG_WARN,
				    "mxfs: P-HB-MONSLOW slot=%d monitor_ms=%llu "
				    "table_read_ms=%llu table_rc=%d slot_reads=%u "
				    "slot_read_ms=%llu lockwait_ms=%llu lockwaits=%u "
				    "lockwait_max_ms=%llu max_holder=%s:%d lease_ms=%u "
				    "split=%d split_n=%d split_runs=%d split_ok=%d "
				    "split_late=%d split_busy=%d beat_thread=%d n=%d -- "
				    "one monitor pass took over a quarter of the "
				    "authority lease; %s",
				    ctx->local_slot, (unsigned long long)hb_mon_ms,
				    (unsigned long long)hb_tbl_ms, hb_tbl_rc,
				    ctx->hb_mon_reads,
				    (unsigned long long)ctx->hb_mon_read_ms,
				    (unsigned long long)ctx->hb_mon_lockwait_ms,
				    ctx->hb_mon_lockwaits,
				    (unsigned long long)ctx->hb_mon_lockwait_max_ms,
				    ctx->hb_mon_lockwait_fn ? ctx->hb_mon_lockwait_fn : "-",
				    ctx->hb_mon_lockwait_line, lease, hb_split,
				    hb_split ? sr->n : 0, hb_split ? sr->runs : 0,
				    hb_split ? sr->ok : 0,
				    hb_split ? sr->late : 0, hb_split ? sr->busy : 0,
				    ctx->beat_split, slow_n,
				    ctx->beat_split ?
				    "the beat runs on its own thread and holds this "
				    "monitor to its progress bound (P-HB-MON-STUCK)" :
				    "the next beat waits for it");
			} else if (slow_n &&
				   (slow_n <= 200 || (slow_n & 63) == 0)) {
				/* counted (dl_hb_monslow_n): every pass slower
				 * than two intervals, the first 200 lines then
				 * every 64th, so a lap reads the count and the
				 * slowest from the counters, not the ring */
				mxfs_pal_log(MXFS_LOG_WARN,
				    "mxfs: P-HB-MONSLOW slot=%d monitor_ms=%llu "
				    "table_read_ms=%llu table_rc=%d slot_reads=%u "
				    "slot_read_ms=%llu lockwait_ms=%llu split=%d "
				    "split_n=%d split_runs=%d split_ok=%d split_late=%d "
				    "split_busy=%d beat_thread=%d bound_ms=%u n=%d "
				    "max_ms=%d",
				    ctx->local_slot, (unsigned long long)hb_mon_ms,
				    (unsigned long long)hb_tbl_ms, hb_tbl_rc,
				    ctx->hb_mon_reads,
				    (unsigned long long)ctx->hb_mon_read_ms,
				    (unsigned long long)ctx->hb_mon_lockwait_ms, hb_split,
				    hb_split ? sr->n : 0, hb_split ? sr->runs : 0,
				    hb_split ? sr->ok : 0,
				    hb_split ? sr->late : 0, hb_split ? sr->busy : 0,
				    ctx->beat_split, READ_ONCE(ctx->hb_mon_bound_ms),
				    slow_n, atomic_read(&mxfs_dl_hb_mon_pass_max_ms));
			}
		}

		/* Use condvar timed wait so mxfs_disklock_stop_heartbeat()
		 * can wake us immediately instead of waiting up to 2s */
hb_blind_sleep:
		hb_stage_set(ctx, MXFS_HB_STAGE_SLEEP);
		{
			/* dl_hb_read_anchored_sleep: see its declaration */
			uint32_t nap = MXFS_DISKLOCK_HB_INTERVAL_MS;

			if (READ_ONCE(mxfs_dl_hb_read_anchored_sleep) &&
			    pass_read_issue_ms) {
				uint64_t now = mxfs_pal_time_ms();
				uint64_t due = pass_read_issue_ms +
					       MXFS_DISKLOCK_HB_INTERVAL_MS;

				nap = due > now ? (uint32_t)(due - now) : 0;
				if (nap > MXFS_DISKLOCK_HB_INTERVAL_MS)
					nap = MXFS_DISKLOCK_HB_INTERVAL_MS;
				/* shortened by more than a quarter interval:
				 * the read and the pass's own work took that */
				if (nap < MXFS_DISKLOCK_HB_INTERVAL_MS -
					  MXFS_DISKLOCK_HB_INTERVAL_MS / 4)
					(void)atomic_inc_return(&mxfs_dl_hb_sleep_shortened_n);
			}
			/* dl_hb_nap_deadline_clamp: see its declaration */
			if (READ_ONCE(mxfs_dl_hb_nap_deadline_clamp) &&
			    !ctx->beat_split && ctx->auth) {
				uint64_t dl = READ_ONCE(ctx->auth->deadline_ms);
				uint64_t reserve =
				    (uint64_t)READ_ONCE(mxfs_hb_io_bound_ms) +
				    READ_ONCE(mxfs_dl_hb_nap_clamp_safety_ms);
				uint32_t floor = READ_ONCE(mxfs_dl_hb_nap_clamp_min_ms);
				uint64_t now = mxfs_pal_time_ms();
				uint64_t due = dl > reserve ? dl - reserve : 0;
				uint32_t want;

				/* no deadline yet (not admitted): the fixed nap */
				if (dl) {
					want = due > now ?
					    (due - now < nap ? (uint32_t)(due - now) :
					     nap) : 0;
					if (want < floor)
						want = floor;
					if (want < nap) {
						nap = want;
						(void)atomic_inc_return(
						    &mxfs_dl_hb_nap_clamped_n);
						if (want == floor)
							(void)atomic_inc_return(
							    &mxfs_dl_hb_nap_clamp_floor_n);
					}
				}
			}
			/* BEAT-SPLIT-2: the nap between passes is no stuck step.
			 * BEAT-SPLIT-3 (3a): published only once shutdown_lock is
			 * held and the timed wait is next, and only as a deadline
			 * (now + nap), so a monitor wedged on the mutex take, or on
			 * its re-take inside the wait, is not read as napping */
			mxfs_pal_mutex_lock(ctx->shutdown_lock);
			if (ctx->running && nap > 0) {
				if (ctx->beat_split)
					WRITE_ONCE(ctx->hb_mon_nap_until_ms,
						   mxfs_pal_time_ms() + nap);
				mxfs_pal_cond_timedwait(ctx->shutdown_cond,
							ctx->shutdown_lock, nap);
			}
			mxfs_pal_mutex_unlock(ctx->shutdown_lock);
			if (ctx->beat_split) {
				WRITE_ONCE(ctx->hb_mon_progress_ms, mxfs_pal_time_ms());
				WRITE_ONCE(ctx->hb_mon_nap_until_ms, 0);
			}
		}
	}

	/* Fence-path breaks leave ctx->running true with this thread gone —
	 * park the stage at SLEEP so the watchdog does not report a stall
	 * against a deliberately exited heartbeat. */
	hb_stage_set(ctx, MXFS_HB_STAGE_SLEEP);

	if (hb_blind.active)
		hb_blind_clear("shutdown");

	mxfs_pal_free_io(hb_tbl);
	if (sr)
		mxfs_pal_free(sr);
	mxfs_pal_free(rhb);
	mxfs_pal_free(hb);

	mxfs_pal_log(MXFS_LOG_DEBUG, "disklock: heartbeat thread exiting");
	if (ctx->beat_split) {
		/* dl_hb_beat_thread: no beat can still be issued only once the
		 * beat thread has returned too; whichever returns last says so,
		 * and this one tells the beat thread to stop if it has not */
		mxfs_pal_mutex_lock(ctx->shutdown_lock);
		ctx->hb_mon_exited = true;
		if (ctx->hb_beat_exited)
			ctx->hb_exited = true;
		mxfs_pal_cond_broadcast(ctx->shutdown_cond);
		mxfs_pal_mutex_unlock(ctx->shutdown_lock);
	} else {
		ctx->hb_exited = true;
	}
}

/*
 * dl_hb_beat_thread: the beat on a thread of its own.  The same beat the
 * heartbeat thread makes with the switch off, and the same verdicts on it: the
 * reformatted-device check, the pre-issue authority check, the exact-image CAS
 * of this node's own record (hb_cas_own_slot), a self-fence on a foreign image
 * (a recovery guard laid on this slot), the RESERVATION CONFLICT relay, and the
 * renewal anchored at the issue instant.  What differs is the lock: the CAS runs
 * under hb_own_lock alone, never ctx->lock, so a ctx->lock holder in slow disk
 * I/O (a recovery read or CAS, a dead-path read) no longer delays the renewal;
 * and the monitor's pass no longer sits between two beats.  The beat stops when
 * the monitor thread has stopped, and the monitor stops when this has.
 *
 * Not carried over: the stall watchdog's stages (they stay the monitor's;
 * P-HB-SLOW and the lease's own lines report a slow beat here) and the
 * completion-delay and skip-auth-check test arms; the one-shot pause injection
 * pauses this thread, the one whose silence it exists to produce.
 * hb_cas_nocaw_locked's once-per-slot log flag is set here without ctx->lock: a
 * race on it costs at most a repeated log line.
 */
static void disklock_beat_fn(void *arg)
{
	struct mxfs_disklock_ctx *ctx = arg;
	struct mxfs_disklock_heartbeat *hb, *rhb;
	uint64_t offset, t0, tlock, t1, last_ok = 0, prev_t0 = 0, gap_logged = 0;
	/* the renewal's anchor: t0, or the monitor's last progress if earlier */
	uint64_t renew_anchor;
	int rc;

	hb = mxfs_pal_alloc(sizeof(*hb));
	rhb = mxfs_pal_alloc(sizeof(*rhb));
	if (!hb || !rhb) {
		mxfs_pal_log(MXFS_LOG_ERR,
			     "disklock: P-HB-BEAT-THREAD-NOMEM slot %d -- the beat thread "
			     "could not allocate its buffers; stopping it, so the "
			     "monitor stops too and the lease runs out",
			     ctx->local_slot);
		goto out;
	}
	mxfs_pal_log(MXFS_LOG_INFO,
		     "disklock: P-HB-BEAT-THREAD node %u slot %d -- the authority lease "
		     "is renewed by a beat thread of its own, under the own-record lock "
		     "only (dl_hb_beat_thread=1)", ctx->local_node, ctx->local_slot);

	while (ctx->running && !READ_ONCE(ctx->hb_mon_exited)) {
		if (unlikely(mxfs_dl_inject_hb_pause_ms > 0)) {
			int ms = mxfs_dl_inject_hb_pause_ms;

			mxfs_dl_inject_hb_pause_ms = 0;     /* one-shot */
			mxfs_pal_log(MXFS_LOG_ERR,
				     "mxfs: P-HB-INJECT-PAUSE node %u slot %d ms=%d "
				     "deadline_ms=%llu last_ok_ms=%llu -- "
				     "beat thread pausing (TEST ONLY, false-death "
				     "injection)", ctx->local_node, ctx->local_slot, ms,
				     (unsigned long long)(ctx->auth ? ctx->auth->deadline_ms : 0),
				     (unsigned long long)(ctx->auth ? ctx->auth->last_ok_ms : 0));
			while (ms > 0 && ctx->running) {
				mxfs_pal_sleep_ms(ms > 1000 ? 1000 : ms);
				ms -= 1000;
			}
			mxfs_pal_log(MXFS_LOG_ERR,
				     "mxfs: P-HB-INJECT-PAUSE node %u slot %d resumed",
				     ctx->local_node, ctx->local_slot);
		}
		if (ctx->have_fs_identity && !ctx->fenced) {
			rc = fs_identity_changed(ctx, rhb);
			if (rc == 1) {
				ctx->fenced = true;
				mxfs_pal_log(MXFS_LOG_ERR,
					     "mxfs: P131-SELF-FENCE node %u slot %d: device "
					     "reformatted under live mount (super fs_uuid "
					     "mismatch) -- stopping heartbeat, forcing "
					     "shutdown",
					     ctx->local_node, ctx->local_slot);
				if (ctx->fence_cb)
					ctx->fence_cb(ctx->fence_cb_data,
						      MXFS_SELF_FENCE_FS_IDENTITY);
				break;
			}
		}

		hb_payload_fill(ctx, hb);
		offset = ctx->base_offset +
			 (uint64_t)ctx->local_slot * MXFS_DISKLOCK_RECORD_SIZE;
		/* the anchor, before the lock and the issue: see disklock_hb_fn */
		t0 = mxfs_pal_time_ms();
		if (mxfs_authority_closed(ctx->auth)) {
			mxfs_pal_log(MXFS_LOG_ERR,
				     "mxfs: P290-AUTH-HB-STOP node %u slot %d -- authority "
				     "is closed; stopping the heartbeat rather than "
				     "refreshing a slot this node no longer owns",
				     ctx->local_node, ctx->local_slot);
			break;
		}
		/*
		 * The monitor's liveness (hb_mon_bound).  A monitor whose progress
		 * stamp has aged past its bound is stuck — in a ctx->lock wait or a
		 * callback — and this beat would keep its lease while it declares
		 * no death, consumes no evict ring and acknowledges no freeze.  On
		 * one thread such a pass sat between two beats and the lease ran
		 * out; so here no beat is issued until the monitor progresses, and
		 * the lease runs out from the last one the same way.
		 */
		{
			uint64_t stamp = READ_ONCE(ctx->hb_mon_progress_ms);
			uint64_t pstart = READ_ONCE(ctx->hb_mon_pass_start_ms);
			uint32_t bound = READ_ONCE(ctx->hb_mon_bound_ms);
			uint64_t age, page, cap;

			/* BEAT-SPLIT-2: a monitor napping between passes is
			 * progressing now (hb_mon_bound, C2b); BEAT-SPLIT-3 (3a):
			 * only inside the nap's own deadline */
			{
				uint64_t nap_until = READ_ONCE(ctx->hb_mon_nap_until_ms);

				if (nap_until && t0 <= nap_until)
					stamp = t0;
			}
			age = t0 > stamp ? t0 - stamp : 0;
			page = pstart && t0 > pstart ? t0 - pstart : 0;
			cap = hb_mon_pass_cap(ctx, bound);
			/*
			 * BEAT-SPLIT-2 (C3): the renewal runs from the earlier of
			 * this issue instant and the monitor's last progress, so
			 * the lease never outlives that progress by more than one
			 * lease (hb_mon_bound).  Except where the issue instant
			 * already lies past a deadline that closes rather than
			 * suspends: then the renewal keeps t0, so authority_renew's
			 * issued-after-lapse guard still sees when it was issued.
			 */
			renew_anchor = t0;
			if (stamp < t0 && ctx->auth &&
			    (ctx->auth->suspend_ok ||
			     t0 <= READ_ONCE(ctx->auth->deadline_ms)))
				renew_anchor = stamp;

			if (bound && (age > bound || page > cap)) {
				if (!ctx->hb_mon_stuck) {
					uint64_t ws = READ_ONCE(ctx->hb_mon_lockwait_since_ms);
					uint64_t lt = ctx->lock_ms;
					const char *hfn = ctx->lock_fn;
					int hpid = ctx->lock_pid;

					WRITE_ONCE(ctx->hb_mon_stuck, true);
					mxfs_pal_log(MXFS_LOG_ERR,
						     "mxfs: P-HB-MON-STUCK node %u slot %d "
						     "age_ms=%llu bound_ms=%u pass_age_ms=%llu "
						     "pass_cap_ms=%llu why=%s pass_avg_ms=%u "
						     "lease_ms=%u stage=%s last_ok_age_ms=%llu "
						     "mon_lockwait_ms=%llu holder=%s:%d "
						     "holder_pid=%d holder_held_ms=%llu "
						     "mon_pid=%d n=%d -- the heartbeat monitor "
						     "has made no progress for longer than its "
						     "bound (one step: a lock wait, a read or a "
						     "callback), or its pass has run past the "
						     "backstop; the beat withholds the lease "
						     "renewal, so this node fail-stops as it "
						     "did when the monitor shared the beat's "
						     "thread, unless the monitor progresses "
						     "before the lease runs out",
						     ctx->local_node, ctx->local_slot,
						     (unsigned long long)age, bound,
						     (unsigned long long)page,
						     (unsigned long long)cap,
						     age > bound ? "step" : "pass",
						     READ_ONCE(ctx->hb_mon_pass_avg_ms),
						     ctx->auth ? ctx->auth->lease_ms :
								 MXFS_DISKLOCK_AUTH_LEASE_MS,
						     hb_stage_name(ctx->hb_stage),
						     (unsigned long long)(last_ok && t0 > last_ok ?
							 t0 - last_ok : 0),
						     (unsigned long long)(ws && t0 > ws ?
							 t0 - ws : 0),
						     hfn ? hfn : "-", ctx->lock_line, hpid,
						     (unsigned long long)(lt && t0 > lt ?
							 t0 - lt : 0),
						     ctx->hb_pid,
						     atomic_inc_return(&mxfs_dl_hb_mon_stuck_n));
					if (mxfs_pal_stall_stacks()) {
						mxfs_pal_dump_task_stack(ctx->hb_pid);
						if (ws && lt && hpid > 0 &&
						    hpid != ctx->hb_pid)
							mxfs_pal_dump_task_stack(hpid);
					}
				}
				goto beat_nap;
			}
			if (ctx->hb_mon_stuck) {
				WRITE_ONCE(ctx->hb_mon_stuck, false);
				mxfs_pal_log(MXFS_LOG_WARN,
					     "mxfs: P-HB-MON-RESUMED node %u slot %d "
					     "age_ms=%llu bound_ms=%u last_ok_age_ms=%llu "
					     "-- the heartbeat monitor progressed again; "
					     "the beat resumes (the authority check above "
					     "has already stopped it if the lease ran out)",
					     ctx->local_node, ctx->local_slot,
					     (unsigned long long)age, bound,
					     (unsigned long long)(last_ok && t0 > last_ok ?
						 t0 - last_ok : 0));
			}
		}
		WRITE_ONCE(ctx->hb_beat_issue_ms, t0);
		mxfs_pal_mutex_lock(ctx->hb_own_lock);
		tlock = mxfs_pal_time_ms();
		hb_oblack_fill(ctx, hb, (uint32_t)ctx->local_slot);
		/* the renewal's anchor, for a beat that lands after its wait
		 * was given up as well (BEAT-SPLIT-2, C3) */
		rc = hb_cas_own_slot(ctx, offset, hb, rhb, renew_anchor);
		if (rc == 0) {
			/* exactly the count this beat carried, published only once it
			 * landed; the monitor reads it at its pass's entry */
			WRITE_ONCE(ctx->obl_scan_pub, hb->oblack.scan_gen);
			WRITE_ONCE(ctx->obl_scan_pub_valid, true);
		}
		mxfs_pal_mutex_unlock(ctx->hb_own_lock);
		WRITE_ONCE(ctx->hb_beat_rc, rc);

		if (prev_t0 && t0 > prev_t0) {
			uint64_t gap = t0 - prev_t0;
			uint32_t lease = ctx->auth ? ctx->auth->lease_ms :
						     MXFS_DISKLOCK_AUTH_LEASE_MS;

			if (gap > (uint64_t)atomic_read(&mxfs_dl_hb_issue_gap_max_ms))
				atomic_set(&mxfs_dl_hb_issue_gap_max_ms,
					   gap > 0x7fffffff ? 0x7fffffff : (int)gap);
			if (gap > lease / 2 && t0 - gap_logged >= 10000) {
				gap_logged = t0;
				mxfs_pal_log(MXFS_LOG_WARN,
					     "mxfs: P-HB-ISSUE-GAP slot=%d gap_ms=%llu "
					     "lease_ms=%u beat_thread=1 max_ms=%d -- this "
					     "beat was issued more than half a lease "
					     "after the previous one",
					     ctx->local_slot, (unsigned long long)gap,
					     lease, atomic_read(&mxfs_dl_hb_issue_gap_max_ms));
			}
		}
		prev_t0 = t0;
		t1 = mxfs_pal_time_ms();

		if (rc == -EPERM) {
			ctx->fenced = true;
			mxfs_disklock_authority_close(ctx, MXFS_SELF_FENCE_SLOT_TAKEOVER,
			    "a survivor laid a recovery guard on this node's own "
			    "heartbeat slot");
			mxfs_pal_log(MXFS_LOG_ERR,
				     "mxfs: P236-SELF-FENCE node %u slot %d: our heartbeat "
				     "slot was taken over by a recovery -- stopping "
				     "heartbeat, forcing shutdown",
				     ctx->local_node, ctx->local_slot);
			if (ctx->fence_cb)
				ctx->fence_cb(ctx->fence_cb_data,
					      MXFS_SELF_FENCE_SLOT_TAKEOVER);
			break;
		}
		if (rc == -EBADE && ctx->conflict_cb)
			ctx->conflict_cb(ctx->conflict_cb_data);
		if (rc < 0) {
			mxfs_pal_log(MXFS_LOG_ERR,
				     "disklock: heartbeat write failed: %d "
				     "(age_since_last_ok_ms=%llu, beat thread)", rc,
				     (unsigned long long)(last_ok ? t1 - last_ok : 0));
		} else {
			last_ok = ctx->hb_last_ok_ms = t1;
			mxfs_disklock_authority_renew(ctx, renew_anchor);
		}
		/*
		 * A wait on the own-record lock of half an interval or more (a
		 * writer of this node's record held it across its I/O) made this
		 * beat that late: printed at WARN and counted (dl_hb_ownlock_slow_n)
		 * whatever hb_slow_log_ms says, so a lap sees every such hold
		 * without the debug log.  Other slow beats stay at DEBUG.
		 */
		if (tlock - t0 >= MXFS_DISKLOCK_HB_INTERVAL_MS / 2)
			mxfs_pal_log(MXFS_LOG_WARN,
			    "mxfs: P-HB-SLOW slot=%d write_ms=%llu lockwait_ms=%llu rc=%d age_since_last_ok_ms=%llu beat_thread=1 ownlock_slow_n=%d",
			    ctx->local_slot, (unsigned long long)(t1 - tlock),
			    (unsigned long long)(tlock - t0), rc,
			    (unsigned long long)(last_ok ? t1 - last_ok : 0),
			    atomic_inc_return(&mxfs_dl_hb_ownlock_slow_n));
		else if (mxfs_hb_slow_log_ms == 0 || t1 - t0 > mxfs_hb_slow_log_ms ||
		    (last_ok && t1 - last_ok > 2 * MXFS_DISKLOCK_HB_INTERVAL_MS))
			mxfs_pal_log(MXFS_LOG_DEBUG,
			    "mxfs: P-HB-SLOW slot=%d write_ms=%llu lockwait_ms=%llu rc=%d age_since_last_ok_ms=%llu beat_thread=1",
			    ctx->local_slot, (unsigned long long)(t1 - tlock),
			    (unsigned long long)(tlock - t0), rc,
			    (unsigned long long)(last_ok ? t1 - last_ok : 0));

		/* the next beat is due one interval after this one's ISSUE */
beat_nap:
		{
			uint64_t now = mxfs_pal_time_ms();
			uint64_t due = t0 + MXFS_DISKLOCK_HB_INTERVAL_MS;
			uint64_t stamp = READ_ONCE(ctx->hb_mon_progress_ms);
			uint32_t bound = READ_ONCE(ctx->hb_mon_bound_ms);
			uint32_t nap;

			/* wake when the monitor's stamp would pass its bound, if
			 * that comes first, so a stuck monitor is caught at the
			 * bound and not up to an interval after it */
			if (!ctx->hb_mon_stuck && bound && stamp + bound + 1 < due &&
			    stamp + bound + 1 > now)
				due = stamp + bound + 1;
			nap = due > now ? (uint32_t)(due - now) : 0;
			if (nap > MXFS_DISKLOCK_HB_INTERVAL_MS)
				nap = MXFS_DISKLOCK_HB_INTERVAL_MS;
			mxfs_pal_mutex_lock(ctx->shutdown_lock);
			if (ctx->running && !ctx->hb_mon_exited && nap > 0)
				mxfs_pal_cond_timedwait(ctx->shutdown_cond,
							ctx->shutdown_lock, nap);
			mxfs_pal_mutex_unlock(ctx->shutdown_lock);
		}
	}
out:
	mxfs_pal_free(rhb);
	mxfs_pal_free(hb);
	mxfs_pal_log(MXFS_LOG_DEBUG, "disklock: beat thread exiting");
	mxfs_pal_mutex_lock(ctx->shutdown_lock);
	ctx->hb_beat_exited = true;
	if (ctx->hb_mon_exited)
		ctx->hb_exited = true;
	mxfs_pal_mutex_unlock(ctx->shutdown_lock);
	/* the monitor sleeps on the same condition between passes */
	mxfs_pal_mutex_lock(ctx->shutdown_lock);
	mxfs_pal_cond_broadcast(ctx->shutdown_cond);
	mxfs_pal_mutex_unlock(ctx->shutdown_lock);
}

/*
 * No beat of this context can still reach the LUN: the heartbeat thread has
 * returned and no heartbeat I/O is queued or running on a worker, abandoned
 * ones included (an abandoned beat is still a command the target may execute).
 * The heartbeat stops itself once authority is closed (P290-AUTH-HB-STOP), but
 * its thread can be mid-beat when the closure lands.
 */
bool mxfs_disklock_hb_quiet(struct mxfs_disklock_ctx *ctx)
{
	struct mxfs_disklock_hbio *p;
	int outstanding = 0;

	if (!ctx || !READ_ONCE(ctx->hb_exited))
		return false;
	p = ctx->hbio;
	if (p) {
		mxfs_pal_mutex_lock(p->lock);
		outstanding = p->outstanding;
		mxfs_pal_mutex_unlock(p->lock);
	}
	return outstanding == 0;
}

struct mxfs_disklock_ctx *mxfs_disklock_create(mxfs_bdev_t *dev,
						uint64_t disklock_offset,
						mxfs_node_id_t local_node,
						struct mxfs_authority *auth)
{
	struct mxfs_disklock_ctx *ctx;
	int rc;

	if (!dev)
		return NULL;

	ctx = mxfs_pal_alloc(sizeof(*ctx));
	if (!ctx)
		return NULL;

	memset(ctx, 0, sizeof(*ctx));
	/*
	 * Before anything else: without an authority object this context cannot
	 * answer the one question every mutating submission asks it, and the gate
	 * fails closed on a missing one rather than guessing.
	 */
	ctx->auth = auth ? mxfs_authority_get(auth) : mxfs_authority_alloc();
	if (!ctx->auth) {
		mxfs_authority_put(ctx->auth);
		mxfs_pal_free(ctx);
		return NULL;
	}
	ctx->dev = dev;
	ctx->base_offset = disklock_offset;
	ctx->local_node = local_node;
	ctx->local_slot = -1;
	ctx->guard_slot = -1;
	ctx->running = false;
	/*
	 * Draw the mount incarnation before ANY field of ours can be published.
	 * There must be no window in which this ctx could write an ACTIVE record
	 * carrying a zero incarnation — under proto_gen 3 that record would be
	 * indistinguishable from a legacy writer and would be fenced.  A claim
	 * later redraws for its own tenancy (see mxfs_disklock_claim_slot).
	 */
	ctx->epoch = hb_draw_incarnation();
	if (!inc_valid(ctx->epoch)) {
		mxfs_pal_log(MXFS_LOG_ERR,
			     "disklock: no entropy for a mount incarnation -- "
			     "refusing to create a disklock context (failing closed; "
			     "a zero incarnation is not a valid identity)");
		mxfs_authority_put(ctx->auth);
		mxfs_pal_free(ctx);
		return NULL;
	}
	ctx->lock_count = 0;
	ctx->hb_thread = NULL;
	memset(ctx->node_track, 0, sizeof(ctx->node_track));
	memset(ctx->monitored, 0, sizeof(ctx->monitored));
	memset(ctx->slot_node_id, 0, sizeof(ctx->slot_node_id));
	ctx->expire_cb = NULL;
	ctx->expire_cb_data = NULL;
	/* a SCSI attachment until mxfs_disklock_set_attach_drbd says otherwise */
	ctx->dead_threshold = MXFS_DISKLOCK_SCSI_DEAD_THRESHOLD;
	ctx->dead_window_set = false;
	ctx->evict_cb = NULL;
	ctx->evict_cb_data = NULL;
	ctx->evict_head_seq = 0;
	ctx->evict_count = 0;
	memset(ctx->evict_stage, 0, sizeof(ctx->evict_stage));

	ctx->lock = mxfs_pal_mutex_create();
	if (!ctx->lock) {
		mxfs_authority_put(ctx->auth);
		mxfs_pal_free(ctx);
		return NULL;
	}

	ctx->shutdown_lock = mxfs_pal_mutex_create();
	if (!ctx->shutdown_lock) {
		mxfs_pal_mutex_destroy(ctx->lock);
		mxfs_authority_put(ctx->auth);
		mxfs_pal_free(ctx);
		return NULL;
	}

	ctx->shutdown_cond = mxfs_pal_cond_create();
	if (!ctx->shutdown_cond) {
		mxfs_pal_mutex_destroy(ctx->shutdown_lock);
		mxfs_pal_mutex_destroy(ctx->lock);
		mxfs_authority_put(ctx->auth);
		mxfs_pal_free(ctx);
		return NULL;
	}

	ctx->evict_lock = mxfs_pal_mutex_create();
	if (!ctx->evict_lock) {
		mxfs_pal_cond_destroy(ctx->shutdown_cond);
		mxfs_pal_mutex_destroy(ctx->shutdown_lock);
		mxfs_pal_mutex_destroy(ctx->lock);
		mxfs_authority_put(ctx->auth);
		mxfs_pal_free(ctx);
		return NULL;
	}

	ctx->purge_lock = mxfs_pal_mutex_create();
	if (!ctx->purge_lock) {
		mxfs_pal_mutex_destroy(ctx->evict_lock);
		mxfs_pal_cond_destroy(ctx->shutdown_cond);
		mxfs_pal_mutex_destroy(ctx->shutdown_lock);
		mxfs_pal_mutex_destroy(ctx->lock);
		mxfs_authority_put(ctx->auth);
		mxfs_pal_free(ctx);
		return NULL;
	}

	ctx->prot_lock = mxfs_pal_mutex_create();
	if (!ctx->prot_lock) {
		mxfs_pal_mutex_destroy(ctx->purge_lock);
		mxfs_pal_mutex_destroy(ctx->evict_lock);
		mxfs_pal_cond_destroy(ctx->shutdown_cond);
		mxfs_pal_mutex_destroy(ctx->shutdown_lock);
		mxfs_pal_mutex_destroy(ctx->lock);
		mxfs_authority_put(ctx->auth);
		mxfs_pal_free(ctx);
		return NULL;
	}

	rc = validate_lockstate(ctx);
	if (rc < 0) {
		mxfs_pal_log(MXFS_LOG_WARN,
			     "disklock: lockstate validation returned %d "
			     "(may be freshly initialized)", rc);
		/* Not fatal — region may be empty/new */
	}

	mxfs_pal_log(MXFS_LOG_DEBUG,
		     "disklock: initialized for node %u "
		     "(offset=%llu, region size=%llu bytes, %u lock slots)",
		     local_node,
		     (unsigned long long)disklock_offset,
		     (unsigned long long)MXFS_DISKLOCK_REGION_SIZE,
		     MXFS_DISKLOCK_MAX_SLOTS);

	return ctx;
}

void mxfs_disklock_set_snlocal(struct mxfs_disklock_ctx *ctx, bool snlocal)
{
	if (!ctx)
		return;
	/*
	 * Write-time provenance only (ruling item 1): the marker must be
	 * uniform across every record an incarnation ever writes, so it can only
	 * be set before the first claim stamps a record.  Flipping it mid-tenure
	 * would retroactively re-classify records already on the platter.
	 */
	if (ctx->local_slot >= 0) {
		mxfs_pal_log(MXFS_LOG_ERR,
			     "disklock: set_snlocal(%d) REFUSED -- slot %d already "
			     "claimed; the snlocal marker is write-time provenance "
			     "and cannot change mid-tenure",
			     snlocal ? 1 : 0, ctx->local_slot);
		return;
	}
	ctx->snlocal = snlocal;
}

void mxfs_disklock_set_transport_tcp(struct mxfs_disklock_ctx *ctx, bool tcp)
{
	if (!ctx)
		return;
	/* Write-time provenance like snlocal: uniform across the tenure, so it
	 * can only be set before the claim stamps the first record. */
	if (ctx->local_slot >= 0) {
		mxfs_pal_log(MXFS_LOG_ERR,
			     "disklock: set_transport_tcp(%d) REFUSED -- slot %d "
			     "already claimed; the transport marker is write-time "
			     "provenance and cannot change mid-tenure",
			     tcp ? 1 : 0, ctx->local_slot);
		return;
	}
	ctx->transport_tcp = tcp;
}

void mxfs_disklock_set_app_locks(struct mxfs_disklock_ctx *ctx, uint16_t bits)
{
	if (!ctx)
		return;
	/* write-time provenance like the transport: uniform across the tenure */
	if (ctx->local_slot >= 0) {
		mxfs_pal_log(MXFS_LOG_ERR,
			     "disklock: set_app_locks(0x%x) REFUSED -- slot %d "
			     "already claimed; the flock/POSIX lock markers are "
			     "write-time provenance and cannot change mid-tenure",
			     bits, ctx->local_slot);
		return;
	}
	ctx->app_locks = bits & MXFS_HB_FEAT_APP_LOCKS;
}

/*
 * The authority lease this context's attachment allows: the death window less
 * one heartbeat interval on DRBD, never shorter than MXFS_DISKLOCK_AUTH_LEASE_MS
 * (disklock.h, "ON A DRBD ATTACHMENT").  Recomputed when the attachment or the
 * death window is set; the mount sets both before its claim, so before any
 * beat renews.
 */
/*
 * The dead window an attachment gets when none was configured (disklock.h, at
 * MXFS_DISKLOCK_DEAD_THRESHOLD): on DRBD or shared the lease is derived from
 * the window, on SCSI the window from the lease.
 */
/*
 * The shared attachment (attach_drbd with a node-stopped fence: manual,
 * vcenter, quorum) takes the SCSI window too, 6 checks (12 s): a peer replays
 * its slice only after a certificate that the node is stopped, so the window
 * decides how long a survivor waits, not whether a live node can be replayed
 * over.  With the 31-check window a survivor waited 72-76 s for a silently
 * dead peer, over the 30 s stall limit; at 6 checks the same laps resumed in
 * 18.8-24.6 s and an 1800 s soak declared no live node dead (lapq_vsw3,
 * D-SILENT-PEER-DEATH-SURVIVOR-STALL-AT-PASS-OR-SHARED-NEVER-OBSERVED).
 * DRBD keeps 31.
 */
static uint32_t disklock_default_dead_threshold(const struct mxfs_disklock_ctx *ctx)
{
	if (!ctx->attach_drbd)
		return MXFS_DISKLOCK_SCSI_DEAD_THRESHOLD;
	if (ctx->fence_method == MXFS_DISKLOCK_FENCE_MANUAL ||
	    ctx->fence_method == MXFS_DISKLOCK_FENCE_VCENTER ||
	    ctx->fence_method == MXFS_DISKLOCK_FENCE_QUORUM)
		return MXFS_DISKLOCK_SCSI_DEAD_THRESHOLD;
	return MXFS_DISKLOCK_DEAD_THRESHOLD;
}

static void disklock_auth_lease_update(struct mxfs_disklock_ctx *ctx)
{
	uint64_t window = (uint64_t)ctx->dead_threshold * MXFS_DISKLOCK_HB_INTERVAL_MS;
	uint32_t lease = MXFS_DISKLOCK_AUTH_LEASE_MS;
	int suspend = 0;

	/* the shared attachment too: a peer replays its slice only once its
	 * node is stopped (kinds 28, 29), so its last term is zero as well */
	if (ctx->attach_drbd &&
	    window > (uint64_t)MXFS_DISKLOCK_AUTH_LEASE_MS + MXFS_DISKLOCK_HB_INTERVAL_MS)
		lease = (uint32_t)(window - MXFS_DISKLOCK_HB_INTERVAL_MS);
	/* a SCSI attachment: the window less the reserve, and the deadline
	 * suspends (disklock.h, MXFS_DISKLOCK_SCSI_LEASE_RESERVE_MS); a window
	 * too short to hold the reserve and one interval keeps the 30 s lease
	 * and closes at it, as before */
	if (!ctx->attach_drbd &&
	    window >= (uint64_t)MXFS_DISKLOCK_SCSI_LEASE_RESERVE_MS +
		      MXFS_DISKLOCK_HB_INTERVAL_MS) {
		lease = (uint32_t)(window - MXFS_DISKLOCK_SCSI_LEASE_RESERVE_MS);
		suspend = mxfs_dl_auth_suspend ? 1 : 0;
	}
	if (lease != ctx->auth->lease_ms || suspend != ctx->auth->suspend_ok)
		mxfs_pal_log(MXFS_LOG_INFO,
			     "disklock: authority lease %u ms, death window %llu ms, "
			     "deadline %s%s", lease, (unsigned long long)window,
			     suspend ? "suspends" : "closes",
			     ctx->attach_drbd ? " (DRBD or shared attachment: the "
			     "death window less one heartbeat interval)" :
			     suspend ? " (SCSI attachment: the death window less "
			     "the reserve)" : "");
	ctx->auth->window_ms = (uint32_t)window;
	ctx->auth->lease_ms = lease;
	ctx->auth->suspend_ok = suspend;
}

void mxfs_disklock_set_attach_drbd(struct mxfs_disklock_ctx *ctx, bool drbd)
{
	if (!ctx)
		return;
	if (ctx->local_slot >= 0) {
		mxfs_pal_log(MXFS_LOG_ERR,
			     "disklock: set_attach_drbd(%d) REFUSED -- slot %d "
			     "already claimed; the attachment marker is write-time "
			     "provenance and cannot change mid-tenure",
			     drbd ? 1 : 0, ctx->local_slot);
		return;
	}
	ctx->attach_drbd = drbd;
	if (!ctx->dead_window_set)
		ctx->dead_threshold = disklock_default_dead_threshold(ctx);
	disklock_auth_lease_update(ctx);
}

/* The descriptor records no basis: the certifier admitted each kind under
 * exactly one, so a consumer reads it back from the kind. */
static uint8_t cert_basis_of_kind(uint16_t kind)
{
	return kind == MXFS_FENCE_KIND_SHARED_MANUAL_V1 ||
	       kind == MXFS_FENCE_KIND_SHARED_VCENTER_V1 ||
	       kind == MXFS_FENCE_KIND_SHARED_QUORUM_V1 ||
	       kind == MXFS_FENCE_KIND_SHARED_VCENTER_STRICT_V1 ?
	       MXFS_RETIRE_BASIS_NODE_STOPPED : MXFS_RETIRE_BASIS_TARGET_OP;
}

void mxfs_disklock_set_fence_method(struct mxfs_disklock_ctx *ctx, int method)
{
	if (!ctx)
		return;
	ctx->fence_method = method;
	/* the default window depends on the method (shared vs DRBD), and the
	 * mount sets the method after the attachment and the configured window:
	 * re-derive an unconfigured window, before the claim like the attachment */
	if (!ctx->dead_window_set && ctx->local_slot < 0) {
		ctx->dead_threshold = disklock_default_dead_threshold(ctx);
		disklock_auth_lease_update(ctx);
	}
}

bool mxfs_disklock_cert_method_ok(const struct mxfs_disklock_ctx *ctx,
				  uint16_t kind, uint8_t basis, const char **why)
{
	const char *reason = NULL;
	int want = -1;
	/* fence=vcenter's two certificates: 31 only where this module runs the
	 * strict rule, 29 (which may stand on a warm reboot's tag) only where it
	 * runs the control; the switch is fixed for the module's load (0444) */
	int strict_want = -1;

	if (kind == MXFS_FENCE_KIND_SHARED_MANUAL_V1)
		want = MXFS_DISKLOCK_FENCE_MANUAL;
	else if (kind == MXFS_FENCE_KIND_SHARED_VCENTER_V1) {
		want = MXFS_DISKLOCK_FENCE_VCENTER;
		strict_want = 0;
	} else if (kind == MXFS_FENCE_KIND_SHARED_VCENTER_STRICT_V1) {
		want = MXFS_DISKLOCK_FENCE_VCENTER;
		strict_want = 1;
	} else if (kind == MXFS_FENCE_KIND_SHARED_QUORUM_V1)
		want = MXFS_DISKLOCK_FENCE_QUORUM;
	if (want < 0) {
		if (basis == MXFS_RETIRE_BASIS_NODE_STOPPED)
			reason = "a node-stopped basis on a kind that is not the "
				 "shared attachment's";
	} else if (basis != MXFS_RETIRE_BASIS_NODE_STOPPED) {
		reason = "a shared-attachment kind without its node-stopped basis";
	} else if (!ctx || ctx->fence_method != want) {
		reason = "a shared-attachment kind minted under another fence "
			 "method than this mount's";
	} else if (strict_want >= 0 &&
		   (READ_ONCE(mxfs_vcenter_fence_reset_only) != 0) != (strict_want != 0)) {
		reason = strict_want ?
			 "a strict vCenter certificate (kind 31) on a module at "
			 "vcenter_fence_reset_only=0" :
			 "a vCenter certificate minted at vcenter_fence_reset_only=0 "
			 "(kind 29, which may stand on a warm reboot's tag) on a "
			 "module at 1";
	}
	if (why)
		*why = reason;
	return reason == NULL;
}

void mxfs_disklock_set_slot_limit(struct mxfs_disklock_ctx *ctx, uint32_t limit)
{
	if (!ctx)
		return;
	/*
	 * Claim-time bound only (D-LOG-SLICE-SHARED-MULTIWRITER): it decides
	 * which slots a claim may take, so changing it after the claim cannot
	 * retroactively legitimize the slot already held.  Set it before
	 * mxfs_disklock_claim_slot, like snlocal.
	 */
	if (ctx->local_slot >= 0) {
		mxfs_pal_log(MXFS_LOG_ERR,
			     "disklock: set_slot_limit(%u) REFUSED -- slot %d already "
			     "claimed; the claim bound cannot change mid-tenure",
			     limit, ctx->local_slot);
		return;
	}
	ctx->slot_limit = limit;
}

void mxfs_disklock_destroy(struct mxfs_disklock_ctx *ctx)
{
	if (!ctx)
		return;

	mxfs_disklock_stop_heartbeat(ctx);
	hbio_stop(ctx);         /* no-op unless the heartbeat never stopped */
	hbio_free(ctx);

	if (ctx->shutdown_cond)
		mxfs_pal_cond_destroy(ctx->shutdown_cond);
	if (ctx->shutdown_lock)
		mxfs_pal_mutex_destroy(ctx->shutdown_lock);
	if (ctx->evict_lock)
		mxfs_pal_mutex_destroy(ctx->evict_lock);
	if (ctx->purge_lock)
		mxfs_pal_mutex_destroy(ctx->purge_lock);
	if (ctx->prot_lock)
		mxfs_pal_mutex_destroy(ctx->prot_lock);
	if (ctx->hb_own_lock)
		mxfs_pal_mutex_destroy(ctx->hb_own_lock);
	mxfs_pal_mutex_destroy(ctx->lock);
	/*
	 * The authority object is NOT freed with the context.  The mount holds
	 * its own reference and keeps it until every producer of this incarnation
	 * is gone, which is long after this point.
	 */
	mxfs_authority_put(ctx->auth);
	mxfs_pal_free(ctx);

	mxfs_pal_log(MXFS_LOG_DEBUG, "disklock: shutdown complete");
}

int mxfs_disklock_start_heartbeat(struct mxfs_disklock_ctx *ctx)
{
	int hbio_rc;

	if (!ctx || !ctx->dev)
		return -EINVAL;

	if (ctx->running) {
		mxfs_pal_log(MXFS_LOG_WARN,
			     "disklock: heartbeat already running");
		return 0;
	}

	/* the identity the isolation check finds this LUN's paths by: before the
	 * first beat, so it is in place before anyone can ask */
	if (!ctx->attach_drbd && !ctx->auth->lu_ident_len)
		ctx->auth->lu_ident_len =
			mxfs_pal_bdev_lu_ident(ctx->dev, ctx->auth->lu_ident,
					       MXFS_DISKLOCK_LU_IDENT_MAX);

	ctx->running = true;

	/* before the first beat; without workers the heartbeat's I/O runs on its
	 * own thread as it always did, so a failure here is reported, not fatal */
	hbio_rc = hbio_start(ctx);
	if (hbio_rc)
		mxfs_pal_log(MXFS_LOG_WARN,
			     "disklock: heartbeat I/O workers failed to start; the "
			     "heartbeat thread issues its own I/O this mount");

	ctx->hb_exited = false;
	/*
	 * dl_hb_beat_thread: decided here, before either thread exists.  The beat
	 * thread starts first, so the monitor never runs a pass with no beat
	 * behind it; if it cannot start, this mount beats on the one thread as
	 * with the switch off.  The unmount tail's beat-only heartbeat splits too:
	 * its one thread beat under ctx->lock, and the lock-manager teardown and
	 * slot release it runs beside take ctx->lock across disk I/O as any mount
	 * does, so the tail's lease had the same exposure.  There the heartbeat
	 * thread watches no peer and only sleeps between its gate checks.
	 */
	ctx->beat_split = false;
	ctx->hb_beat_exited = false;
	ctx->hb_mon_exited = false;
	ctx->hb_beat_rc = 0;
	ctx->hb_mon_pass_avg_ms = 0;
	ctx->hb_mon_bound_ms = hb_mon_bound(ctx, 0);
	ctx->hb_mon_progress_ms = mxfs_pal_time_ms();
	ctx->hb_mon_stuck = false;
	ctx->hb_beat_issue_ms = 0;
	ctx->hb_mon_gate_logged = false;
	ctx->hb_retire_auth_logged = false;
	ctx->hb_mon_pass_start_ms = 0;
	ctx->hb_mon_nap_until_ms = 0;
	ctx->hb_mon_lockwait_since_ms = 0;
	/* not without the heartbeat I/O workers or with hb_io_bound_ms=0: then
	 * hb_io_run issues the beat synchronously, and the beat would hold
	 * hb_own_lock across a command nothing bounds */
	if (READ_ONCE(mxfs_dl_hb_beat_thread) &&
	    (hbio_rc || !ctx->hbio || !READ_ONCE(mxfs_hb_io_bound_ms))) {
		mxfs_pal_log(MXFS_LOG_WARN,
			     "disklock: P-HB-BEAT-THREAD-REFUSED slot %d workers=%d "
			     "hb_io_bound_ms=%u -- the beat thread needs bounded "
			     "heartbeat I/O; this mount beats on the heartbeat thread "
			     "under the context lock", ctx->local_slot,
			     !hbio_rc && ctx->hbio, READ_ONCE(mxfs_hb_io_bound_ms));
	} else if (READ_ONCE(mxfs_dl_hb_beat_thread)) {
		if (!ctx->hb_own_lock)
			ctx->hb_own_lock = mxfs_pal_mutex_create();
		if (ctx->hb_own_lock) {
			ctx->beat_split = true;
			ctx->hb_beat_thread = mxfs_pal_thread_create(disklock_beat_fn, ctx);
			if (!ctx->hb_beat_thread)
				ctx->beat_split = false;
		}
		if (!ctx->beat_split)
			mxfs_pal_log(MXFS_LOG_WARN,
				     "disklock: P-HB-BEAT-THREAD-FAILED slot %d -- the beat "
				     "thread could not start; this mount beats on the "
				     "heartbeat thread under the context lock",
				     ctx->local_slot);
	}
	ctx->hb_thread = mxfs_pal_thread_create(disklock_hb_fn, ctx);
	if (!ctx->hb_thread) {
		if (ctx->hb_beat_thread) {
			/* the monitor never ran: stop the beat thread as it would */
			mxfs_pal_mutex_lock(ctx->shutdown_lock);
			ctx->hb_mon_exited = true;
			mxfs_pal_cond_broadcast(ctx->shutdown_cond);
			mxfs_pal_mutex_unlock(ctx->shutdown_lock);
			mxfs_pal_thread_join(ctx->hb_beat_thread);
			ctx->hb_beat_thread = NULL;
		}
		hbio_stop(ctx);
		ctx->running = false;
		mxfs_pal_log(MXFS_LOG_ERR,
			     "disklock: failed to start heartbeat thread");
		return -ENOMEM;
	}

	/* part D: stall watchdog.  Diagnostic only — a node without
	 * one is fully functional, so creation failure is not fatal. */
	ctx->hb_pid = mxfs_pal_thread_pid(ctx->hb_thread);
	ctx->hb_watchdog = mxfs_pal_thread_create(disklock_hb_watchdog_fn, ctx);
	if (!ctx->hb_watchdog)
		mxfs_pal_log(MXFS_LOG_WARN,
			     "disklock: heartbeat watchdog failed to start "
			     "(stall diagnostics unavailable this mount)");

	mxfs_pal_log(MXFS_LOG_DEBUG,
		     "disklock: heartbeat started (interval=%u ms)",
		     MXFS_DISKLOCK_HB_INTERVAL_MS);

	return 0;
}

/*
 * The unmount tail's heartbeat.  A clean departure hands this context out for
 * the deferred slot release after the mount's heartbeat thread is joined, since
 * that thread's monitor calls back into the mount being freed.  But the unmount
 * record is written after the whole lock-manager teardown, and with nothing
 * renewing the authority lease a tail longer than the lease (8 s at the default
 * 6-check window) had its log write refused and shut the filesystem down at
 * unmount, leaving the slot for the peers to fence and recover
 * (D-UNMOUNT-FINAL-LOG-WRITE-REFUSED-AFTER-LEASE-EXPIRES-SHUTS-NODE-DOWN).
 * This thread beats and renews and does nothing else: no monitor, and no
 * fence or conflict callback, whose data is that mount.  (With
 * dl_hb_beat_thread the beat is on the beat thread, under the own-record lock
 * only, and the heartbeat thread only sleeps between its gate checks.)  A beat refused or a
 * closed authority still stops it, as on the mount's own heartbeat.  The slot
 * release commit stops it before the slot is released or left to the peers.
 * Called with the mount's heartbeat stopped (joined).
 */
int mxfs_disklock_start_beat_only(struct mxfs_disklock_ctx *ctx)
{
	if (!ctx || ctx->running || ctx->fenced)
		return -EINVAL;
	ctx->fence_cb = NULL;
	ctx->fence_cb_data = NULL;
	ctx->conflict_cb = NULL;
	ctx->conflict_cb_data = NULL;
	ctx->beat_only = true;
	return mxfs_disklock_start_heartbeat(ctx);
}

void mxfs_disklock_stop_heartbeat(struct mxfs_disklock_ctx *ctx)
{
	if (!ctx || !ctx->running)
		return;

	ctx->running = false;

	/* Wake heartbeat thread from its condvar timed wait */
	mxfs_pal_mutex_lock(ctx->shutdown_lock);
	mxfs_pal_cond_broadcast(ctx->shutdown_cond);
	mxfs_pal_mutex_unlock(ctx->shutdown_lock);

	if (ctx->hb_thread) {
		/* Bug 99: timed join first — the running flag + condvar signal
		 * above normally end the thread within one heartbeat cycle
		 * (~2s); 5s covers scheduling jitter without stalling teardown.
		 *
		 *  (2026-07-18): but NEVER abandon the thread on
		 * timeout.  An abandoned kthread still executes module code and
		 * still owns an in-flight 512-byte heartbeat bio; rmmod then
		 * unmaps the module text, and when the slow command finally
		 * completes, bio_endio jumps into freed memory (the recurring
		 * "Unable to access opcode bytes at 0xffffffffc1..." panics —
		 * 4-20 per node in serial-log history, end_clone_bio frames on
		 * the dm-multipath rig).  The stuck write is bounded by the
		 * guest SCSI command timeout + error handling (~180s + EH), so
		 * a blocking join is slow-but-terminating in the worst case —
		 * a slow unmount beats a delayed crash. */
		if (mxfs_pal_thread_join_timeout(ctx->hb_thread, 5000)) {
			mxfs_pal_log(MXFS_LOG_WARN,
				     "disklock: heartbeat thread still in disk I/O "
				     "after 5s -- waiting it out (bounded by the SCSI "
				     "command timeout; do NOT abandon)");
			mxfs_pal_thread_join(ctx->hb_thread);
		}
		ctx->hb_thread = NULL;
	}

	/* dl_hb_beat_thread: the beat thread, with the same never-abandon rule
	 * (an abandoned thread still owns its in-flight beat) */
	if (ctx->hb_beat_thread) {
		if (mxfs_pal_thread_join_timeout(ctx->hb_beat_thread, 5000)) {
			mxfs_pal_log(MXFS_LOG_WARN,
				     "disklock: beat thread still in disk I/O after 5s -- "
				     "waiting it out (bounded by the SCSI command "
				     "timeout; do NOT abandon)");
			mxfs_pal_thread_join(ctx->hb_beat_thread);
		}
		ctx->hb_beat_thread = NULL;
	}

	/* part D: the watchdog wakes from its 2s poll sleep and sees
	 * running==false; its whole loop body is log-only, so a blocking join
	 * is bounded at one poll interval. */
	if (ctx->hb_watchdog) {
		mxfs_pal_thread_join(ctx->hb_watchdog);
		ctx->hb_watchdog = NULL;
	}

	/* after the heartbeat thread: nothing queues work for the pool now */
	hbio_stop(ctx);

	mxfs_pal_log(MXFS_LOG_DEBUG, "disklock: heartbeat stopped");
}

int mxfs_disklock_release_slot(struct mxfs_disklock_ctx *ctx)
{
	struct mxfs_disklock_heartbeat *cur, *want;
	uint64_t off;
	int rc;
	bool own;

	if (!ctx || !ctx->dev || ctx->local_slot < 0) {
		mxfs_pal_log(MXFS_LOG_DEBUG,
			     "disklock: P278-RELEASE-EINVAL ctx=%d dev=%d slot=%d -- "
			     "release_slot has nothing to operate on",
			     ctx != NULL, ctx && ctx->dev != NULL,
			     ctx ? ctx->local_slot : -1);
		return -EINVAL;
	}
	if (ctx->running) {
		mxfs_pal_log(MXFS_LOG_DEBUG,
			     "disklock: P278-RELEASE-EBUSY slot=%d -- heartbeat still "
			     "running; stop_heartbeat first",
			     ctx->local_slot);
		return -EBUSY;      /* stop_heartbeat first — no racing rewrites */
	}

	/*
	 * (D-532 ruling): the clean release retires this incarnation's
	 * only fenceable identity, so every recovery lease it owns must be
	 * durably given back FIRST.  If that cannot be proven, the slot is NOT
	 * cleanly released: it stays ACTIVE, the heartbeat has stopped, peers
	 * (or the next mount) prove death by expiry + fence and take the
	 * recovery over — recoverable.  The alternative — a descriptor owned
	 * by a retired incarnation — is the D-532 permanent-unmount state.
	 */
	rc = mxfs_disklock_recovery_relinquish_owned(ctx);
	if (rc) {
		mxfs_pal_log(MXFS_LOG_WARN,
			     "disklock: P236-RELEASE-DEFERRED-OWNED-RECOVERY slot=%d "
			     "node=%u rc=%d -- a recovery lease give-back did not "
			     "land; leaving our member record ACTIVE so this "
			     "incarnation stays provable-dead (D-532)",
			     ctx->local_slot, ctx->local_node, rc);
		return rc;
	}

	cur  = mxfs_pal_alloc(sizeof(*cur));
	want = mxfs_pal_alloc(sizeof(*want));
	if (!cur || !want) {
		mxfs_pal_free(cur);
		mxfs_pal_free(want);
		return -ENOMEM;
	}

	off = ctx->base_offset +
	      (uint64_t)ctx->local_slot * MXFS_DISKLOCK_RECORD_SIZE;
	rc = mxfs_pal_bdev_read_prio(ctx->dev, off, cur, sizeof(*cur));
	if (rc < 0) {
		mxfs_pal_log(MXFS_LOG_DEBUG,
			     "disklock: P278-RELEASE-READFAIL slot=%d rc=%d -- cannot "
			     "read our record back; leaving it untouched",
			     ctx->local_slot, rc);
		goto out;
	}

	/*
	 * Only clear a record that is still OURS — an evicted/re-claimed slot
	 * belongs to someone else's story now.
	 *
	 * magic+node_id alone was NOT that test.  A recovery guard keeps
	 * the victim's magic and node_id byte for byte and only moves `flags`
	 * (mxfs_disklock_recovery_begin rule 2), so this path used to sail past
	 * the check and blind-write flags=0 straight over a live recovery
	 * descriptor — the same clobber the heartbeat did, just once at unmount.
	 * hb_own_record() tests flags/epoch/fs_gen too, and the clear is a CAS
	 * from the exact image we just read, so a recovery that lands inside the
	 * read→write window loses nothing either.
	 */
	if (!hb_own_record(ctx, cur)) {
		mxfs_pal_log(MXFS_LOG_WARN,
			     "disklock: P236-RELEASE-REFUSED slot=%d node=%u -- %s; "
			     "leaving the sector untouched",
			     ctx->local_slot, ctx->local_node,
			     hb_foreign_kind(ctx, cur));
		rc = -ESTALE;
		goto out;
	}

	/*
	 * (D-0356 / D-377): NOT EMPTY.  The slot is released as
	 * RETIRE_PENDING — our own final image, flag moved, identity crc
	 * re-bound — and becomes consumable only once our PR key is proven
	 * absent (a peer's READ KEYS, or our own retire_complete_self when no
	 * key exists).  Writing EMPTY here published a reusable slot BEFORE
	 * the key that still authorises this initiator was retired; a crash or
	 * a failed unregister in that window left a key nothing names.
	 */
	*want = *cur;
	want->flags = MXFS_DISKLOCK_FLAG_RETIRE_PENDING;
	hb_ident_fill(ctx, want, (uint32_t)ctx->local_slot);
	dl_ctx_lock(ctx);
	own = dl_own_lock(ctx);
	rc = hb_caw(ctx, HB_CAW_OP_RELEASE, "release", off, cur, want);
	if (rc == -EOPNOTSUPP)          /* (0.60.0, D7): fail closed */
		hb_cas_nocaw_locked(ctx, (uint32_t)ctx->local_slot, "release");
	if (rc == 0)
		ctx->hb_img_valid = false;      /* the slot is no longer ours */
	dl_own_unlock(ctx, own);
	dl_ctx_unlock(ctx);

	if (rc == 0) {
		mxfs_pal_log(MXFS_LOG_DEBUG,
			     "disklock: P304-RETIRE-PENDING-RELEASED heartbeat slot %d "
			     "(clean teardown; consumable once the PR key is proven "
			     "retired)",
			     ctx->local_slot);
	} else if (rc == -EAGAIN) {
		mxfs_pal_log(MXFS_LOG_WARN,
			     "disklock: P236-RELEASE-RACE slot=%d node=%u -- the "
			     "sector changed between our read and our CAS (a recovery "
			     "took the slot); not clearing it",
			     ctx->local_slot, ctx->local_node);
	} else {
		mxfs_pal_log(MXFS_LOG_WARN,
			     "disklock: slot %d release write failed: %d",
			     ctx->local_slot, rc);
	}
out:
	mxfs_pal_free(cur);
	mxfs_pal_free(want);
	return rc;
}

int mxfs_disklock_write_grant(struct mxfs_disklock_ctx *ctx,
			       const struct mxfs_resource_id *resource,
			       mxfs_node_id_t owner,
			       uint8_t mode, mxfs_epoch_t epoch)
{
	uint8_t buf[512];
	struct mxfs_disklock_record *rec;
	int empty_slot = -1;
	int existing;
	int target_slot;
	uint64_t offset;
	int rc;

	if (!ctx || !resource || !ctx->dev)
		return -EINVAL;

	dl_ctx_lock(ctx);

	existing = find_lock_slot(ctx, resource, owner, &empty_slot);

	if (existing >= 0) {
		target_slot = existing;
	} else if (empty_slot >= 0) {
		target_slot = empty_slot;
	} else {
		/*
		 * find_lock_slot stopped at the first gap — search further
		 * for any free slot from the hash base.
		 */
		uint32_t base = resource_hash(resource) % MXFS_DISKLOCK_MAX_SLOTS;
		int found = 0;
		uint32_t i;

		for (i = 0; i < MXFS_DISKLOCK_MAX_SLOTS; i++) {
			uint32_t slot = (base + i) % MXFS_DISKLOCK_MAX_SLOTS;
			uint64_t soffset = lock_slot_offset(ctx, slot);

			rc = read_sector(ctx, soffset, buf);
			if (rc < 0)
				continue;

			rec = (struct mxfs_disklock_record *)buf;
			if (rec->magic != MXFS_DISKLOCK_MAGIC ||
			    rec->flags != MXFS_DISKLOCK_FLAG_ACTIVE) {
				target_slot = (int)slot;
				found = 1;
				break;
			}
		}
		if (!found) {
			mxfs_pal_log(MXFS_LOG_ERR, "disklock: no free lock slots");
			dl_ctx_unlock(ctx);
			return -ENOSPC;
		}
	}

	/* Build the record */
	memset(buf, 0, sizeof(buf));
	rec = (struct mxfs_disklock_record *)buf;
	rec->magic = MXFS_DISKLOCK_MAGIC;
	rec->flags = MXFS_DISKLOCK_FLAG_ACTIVE;
	rec->resource = *resource;
	rec->owner = owner;
	rec->mode = mode;
	rec->state = (uint8_t)MXFS_LSTATE_GRANTED;
	rec->granted_at_ms = mxfs_pal_time_ms();
	rec->epoch = epoch;

	offset = lock_slot_offset(ctx, (uint32_t)target_slot);
	rc = write_sector(ctx, offset, buf);

	dl_ctx_unlock(ctx);

	if (rc < 0) {
		mxfs_pal_log(MXFS_LOG_ERR,
			     "disklock: write_grant failed at slot %d: %d",
			     target_slot, rc);
		return rc;
	}

	mxfs_pal_log(MXFS_LOG_DEBUG,
		     "disklock: wrote grant vol=%llu ino=%llu "
		     "owner=%u mode=%u slot=%d",
		     (unsigned long long)resource->volume,
		     (unsigned long long)resource->ino,
		     owner, mode, target_slot);

	return 0;
}

int mxfs_disklock_clear_grant(struct mxfs_disklock_ctx *ctx,
			       const struct mxfs_resource_id *resource,
			       mxfs_node_id_t owner)
{
	uint8_t buf[512];
	int slot;
	uint64_t offset;
	int rc;

	if (!ctx || !resource || !ctx->dev)
		return -EINVAL;

	dl_ctx_lock(ctx);

	slot = find_lock_slot(ctx, resource, owner, NULL);
	if (slot < 0) {
		mxfs_pal_log(MXFS_LOG_DEBUG,
			     "disklock: clear_grant: no record for "
			     "vol=%llu ino=%llu owner=%u",
			     (unsigned long long)resource->volume,
			     (unsigned long long)resource->ino,
			     owner);
		dl_ctx_unlock(ctx);
		return -ENOENT;
	}

	memset(buf, 0, sizeof(buf));

	offset = lock_slot_offset(ctx, (uint32_t)slot);
	rc = write_sector(ctx, offset, buf);

	dl_ctx_unlock(ctx);

	if (rc < 0) {
		mxfs_pal_log(MXFS_LOG_ERR,
			     "disklock: clear_grant failed at slot %d: %d",
			     slot, rc);
		return rc;
	}

	mxfs_pal_log(MXFS_LOG_DEBUG,
		     "disklock: cleared grant vol=%llu ino=%llu "
		     "owner=%u slot=%d",
		     (unsigned long long)resource->volume,
		     (unsigned long long)resource->ino,
		     owner, slot);

	return 0;
}

/*
 * ── the purge publication is an EXACT-IMAGE CAS, never a plain
 *    write (design review refusal 4) ──
 *
 * Zeroing a sector in mxfs_disklock_purge_node() is a PUBLICATION.  On a lock
 * record it releases the dead node's grant; on the heartbeat sector it
 * declares the node consumable and hands the slot back to the claim scan.
 * The code did read_sector() then write_sector() — a read-modify-write with
 * no interlock against the other survivors running the identical purge for
 * the same dead node (six call sites; mount.c's peer-death handlers run one
 * on EVERY survivor).  The losing interleaving needs no exotic timing:
 *
 *     P1 reads slot S      -> the dead node's ACTIVE grant
 *     P2 reads slot S      -> the same image
 *     P2 writes zero       -> S is free
 *     live node E claims S -> writes its own ACTIVE grant
 *     P1 writes zero       -> E's LIVE grant is destroyed
 *
 * E then believes it holds a lock that no longer exists on disk, so the same
 * resource can be granted twice.  The heartbeat variant is worse: the late
 * zero erases a LIVE node's heartbeat record, every peer declares that node
 * dead, and the cluster fences it and replays its journal slice while it is
 * still writing to the LUN.
 *
 * CAS closes it — we only zero the exact image whose predicate we evaluated.
 * -EAGAIN (MISCOMPARE) means the sector moved under us, so the decision was
 * derived from a stale image and must be re-derived from the new one.
 *
 * -EOPNOTSUPP means mxfs_bdev_to_sdev() found no SCSI device behind the bdev
 * at all, so this is not a shared LUN and no second purger can exist.  Fall
 * back to the plain write and COUNT it, rather than failing every purge on a
 * single-node/user-mode device.
 */
#define MXFS_PURGE_CAS_RETRIES  4

static int purge_cas_zero(struct mxfs_disklock_ctx *ctx, uint64_t off,
			  const void *expect, const void *zerobuf,
			  int *nonatomic)
{
	int rc = mxfs_pal_bdev_compare_and_write(ctx->dev, off, expect, zerobuf);

	if (rc == -EOPNOTSUPP) {
		/* (design-consult ruling, D-PURGE-NONATOMIC-PUBLICATION stop-ship
		 * 5): the plain read-then-write fallback IS the defect.  Without an
		 * atomic primitive nothing here can be proven a publication of the
		 * image we evaluated, so the purge is INCOMPLETE and nothing is
		 * published — counted, logged once per purge, never written. */
		if ((*nonatomic)++ == 0)
			mxfs_pal_log(MXFS_LOG_ERR,
				     "disklock: P235-PURGE-NOCAW off=%llu -- no SCSI "
				     "COMPARE AND WRITE behind this device; refusing "
				     "the non-atomic zero, purge stays INCOMPLETE",
				     (unsigned long long)off);
	}
	return rc;
}

/*
 * Does `hb` carry a recovery lease covering `node_id`, and does its
 * descriptor permit THIS node to consume the victim's state right now?
 * -ENOENT = no covering lease (not a refusal), 0 = permitted, anything
 * else = covered but frozen.  Shared by the phase-0 freeze gate, the
 * mid-scan authority revalidation, and purge_hb_zeroable so the three
 * decisions can never drift apart.
 */
static int purge_recov_gate(struct mxfs_disklock_ctx *ctx,
			    const struct mxfs_disklock_heartbeat *hb,
			    mxfs_node_id_t node_id)
{
	const struct mxfs_recov_desc *d;

	if (hb->magic != MXFS_DISKLOCK_MAGIC ||
	    !recov_lease_covers_node(hb, node_id))
		return -ENOENT;
	d = recov_desc_of(hb);
	if (!d)
		return -EPROTO;                 /* torn/newer protocol — never guess */
	if (d->flags & MXFS_RECOV_F_QUARANTINED)
		return -EPERM;                  /* terminal */
	if (d->stage < MXFS_RECOV_STAGE_GRANTS_RELEASED)
		return -EBUSY;                  /* authority not released yet */
	if (d->owner_node != ctx->local_node ||
	    !inc_eq(d->owner_epoch, ctx->epoch))
		return -EBUSY;                  /* the owner's act, not ours */
	return 0;
}

/*
 * May `hb` — a freshly read heartbeat sector image — be zeroed as part of
 * purging `node_id`?  0 = yes, -ENOENT = not this victim's sector (keep
 * scanning), anything else = it IS this victim's sector but is frozen.
 *
 * this repeats the phase-0 freeze gate on the image the CAS then
 * publishes against.  Phase 0 decides from a read taken BEFORE the 65536-
 * record scan, and the old zero pass re-checked only "does the descriptor
 * name this victim" — not its stage or owner.  A descriptor that advanced,
 * changed owner or became unreadable in between was therefore published
 * anyway, defeating the gate.  Deciding here and CASing this exact image
 * makes "the gate says consumable" and "the sector is zeroed" one step.
 */
static int purge_hb_zeroable(struct mxfs_disklock_ctx *ctx,
			     const struct mxfs_disklock_heartbeat *hb,
			     mxfs_node_id_t node_id)
{
	if (hb->magic != MXFS_DISKLOCK_MAGIC)
		return -ENOENT;

	/* Plain member record: ACTIVE, or the voluntary WITHDRAWN stamp. */
	if ((hb->flags == MXFS_DISKLOCK_FLAG_ACTIVE ||
	     hb->flags == MXFS_DISKLOCK_FLAG_WITHDRAWN) &&
		hb->node_id == node_id)
		return 0;

	/* A recovery lease over this victim: zeroing it IS the CONSUMABLE
	 * publication, so it is ours to make only at GRANTS_RELEASED and only
	 * while we still own the recovery. */
	return purge_recov_gate(ctx, hb, node_id);
}

/*
 * (design review item 6D): this used to swallow EVERY I/O
 * failure and always return a success-shaped count.
 *
 * Two of the failures it swallowed are load-bearing.  Zeroing the dead
 * node's heartbeat sector IS the cluster-wide "slice replay done"
 * broadcast — the thing that releases every peer's deferred purge — and a
 * failed write there left the record ACTIVE while the caller went on to
 * log RECOVERY-COMPLETE.  And a read failure on a lock-record sector
 * meant we could not prove the sector was not an ACTIVE grant owned by
 * the dead node, yet the sector was skipped and counted as clean.
 *
 * An incomplete purge is not a purge.  Report:
 *   >= 0  every sector was readable, every ACTIVE record owned by
 *         node_id was zeroed, and the heartbeat sector is provably not
 *         ACTIVE/WITHDRAWN for this node (either zeroed here or already
 *         gone).  Value is the lock-record count, as before.
 *   < 0   the purge could not be proven complete.  The caller must NOT
 *         treat this node's recovery as published.
 */
int mxfs_disklock_purge_node(struct mxfs_disklock_ctx *ctx,
			      mxfs_node_id_t node_id)
{
	uint8_t *buf;
	uint8_t *zerobuf;
	int purged = 0;
	int rd_fail = 0;
	int wr_fail = 0;
	int hb_rd_fail = 0;
	int hb_wr_fail = 0;
	int hb_found = 0;
	int nonatomic = 0;
	uint32_t first_rd_fail = 0;
	int first_rc = 0;
	uint32_t slot;
	int rc;
	int gate_found = 0;
	int gate_slot = -1;
	uint64_t gate_off = 0;
	uint64_t gate_check_ms = 0;
	/*
	 * (budget, chain 32 on 0.51.0): the record scan read the table
	 * ONE 512-byte sector at a time — 65536 synchronous reads, ~8 s per
	 * dead node, 265 s of a 545 s whole-cluster bootstrap (31 victims) and
	 * the same cost on every ordinary death.  The scan now reads
	 * PURGE_BATCH records per I/O (the seal-time manifest collector's
	 * pattern) and falls back to per-sector reads for a batch that fails,
	 * so the rd_fail accounting and the per-record CAS-zero are unchanged.
	 * scan_ms/total_ms are reported on the P-PURGE-DONE line.
	 */
	enum { PURGE_BATCH = 128 };
	uint8_t *batch;
	uint32_t bslot = 0, bvalid = 0;         /* batch covers [bslot, bslot+bvalid) */
	int batch_rc = -ENOMEM;
	uint64_t t_start, t_scan0 = 0, t_scan1 = 0;

	if (!ctx || !ctx->dev)
		return -EINVAL;

	t_start = mxfs_pal_time_ms();
	buf = mxfs_pal_alloc(512);
	zerobuf = mxfs_pal_alloc(512);
	batch = mxfs_pal_alloc((size_t)PURGE_BATCH * MXFS_DISKLOCK_RECORD_SIZE);
	if (!buf || !zerobuf) {
		mxfs_pal_free(buf);
		mxfs_pal_free(zerobuf);
		mxfs_pal_free(batch);
		return -ENOMEM;
	}

	/*
	 * (D-RECOVERY-CTXLOCK-HOLD-HB-STARVATION): the whole purge used
	 * to run under ONE ctx->lock hold — a 65536-sector FUA scan that starved
	 * the heartbeat writer for ~35s (P-HB-SLOW lockwait_ms=34978), more than
	 * half the 62s lease.  Now purge_lock serializes concurrent purges
	 * (the heartbeat writer NEVER takes it) and ctx->lock is taken per-I/O,
	 * so the hb writer interleaves freely.  Order: purge_lock -> ctx->lock,
	 * never the reverse.
	 */
	mxfs_pal_mutex_lock(ctx->purge_lock);

	/*
	 * ── phase 0: the VICTIM-MANIFEST FREEZE gate (design review rule 4) ──
	 *
	 * Locate the victim's heartbeat sector and decide whether its state may
	 * be consumed AT ALL — before a single record is zeroed.  The old order
	 * (purge the 65536 lock records, then look at the heartbeat) destroys
	 * the authority manifest the foreign-replay token gate reads and only
	 * afterwards discovers it was not allowed to.
	 *
	 * The gate refuses when the sector carries a recovery descriptor that is
	 *   - unreadable (torn, or a newer protocol generation) — never guess;
	 *   - QUARANTINED — terminal; losing the slot's capacity is the correct
	 *     failure, silently publishing undischarged obligations is not;
	 *   - below GRANTS_RELEASED — the recovery has not released the victim's
	 *     authority yet, so nothing about it is consumable;
	 *   - owned by another survivor — the final zero is the recovery owner's
	 *     act, serialized with its stage CASes.
	 */
	{
		uint32_t s;

		for (s = 0; s < MXFS_DISKLOCK_HB_SLOTS; s++) {
			uint64_t hb_off = ctx->base_offset +
					  (uint64_t)s * MXFS_DISKLOCK_RECORD_SIZE;
			struct mxfs_disklock_heartbeat *chb;

			/* BEAT-SPLIT-3: the lock only around the read, as below */
			DL_READ_NOLOCK(ctx, rc = read_sector(ctx, hb_off, buf));
			if (rc < 0)
				continue;       /* counted for real in the zeroing pass */
			chb = (struct mxfs_disklock_heartbeat *)buf;
			rc = purge_recov_gate(ctx, chb, node_id);
			if (rc == -ENOENT)
				continue;       /* no covering lease on this sector */
			if (rc) {
				const struct mxfs_recov_desc *d = recov_desc_of(chb);

				mxfs_pal_log(MXFS_LOG_WARN,
				    "disklock: P234-PURGE-FROZEN node=%u slot=%u stage=%d "
				    "owner=%u rc=%d -- the victim's authority manifest is "
				    "frozen by a live recovery descriptor; NOTHING purged "
				    "and nothing may be published",
				    node_id, s, d ? (int)d->stage : -1,
				    d ? (unsigned)d->owner_node : 0u, rc);   /* was %d (node ids >2^31 printed negative) */
				mxfs_pal_mutex_unlock(ctx->purge_lock);
				mxfs_pal_free(buf);
				mxfs_pal_free(zerobuf);
				return rc;
			}
			gate_found = 1;
			gate_off = hb_off;
			gate_slot = (int)s;
			gate_check_ms = mxfs_pal_time_ms();
			break;
		}
	}

	/* test hook, point 1: the freeze gate passed; nothing zeroed
	 * yet.  (A pause here is how the concurrent-purger arm parks the owner
	 * so a non-owner's attempt lands mid-scan.) */
	if (ctx->dbg_purge_hook)
		ctx->dbg_purge_hook(ctx->dbg_purge_hook_data, 1, gate_slot);

	t_scan0 = mxfs_pal_time_ms();
	/* the record scan runs only under the control (dl_purge_record_scan=1):
	 * no lock record is ever written, see the knob */
	for (slot = 0; mxfs_dl_purge_record_scan && slot < MXFS_DISKLOCK_MAX_SLOTS;
	     slot++) {
		uint64_t offset = lock_slot_offset(ctx, slot);
		struct mxfs_disklock_record *rec;

		/* test hook, point 2: a nonzero return forces the first
		 * mid-scan authority re-derivation NOW (the descriptor was changed
		 * under us by the hook), instead of after the 2 s cadence. */
		if (slot == 0 && gate_found && ctx->dbg_purge_hook &&
		    ctx->dbg_purge_hook(ctx->dbg_purge_hook_data, 2, gate_slot))
			gate_check_ms = 0;

		/*
		 * Amortized authority revalidation (~every 2s of scan): with
		 * ctx->lock no longer held across the scan, the recovery
		 * descriptor can move while we work.  Re-derive the phase-0 gate
		 * from its sector so a purge whose authority was lost mid-scan
		 * stops publishing instead of finishing on stale authority.
		 */
		if (gate_found &&
		    mxfs_pal_time_ms() - gate_check_ms > 2000) {
			gate_check_ms = mxfs_pal_time_ms();
			DL_READ_NOLOCK(ctx, rc = read_sector(ctx, gate_off, buf));
			if (rc == 0) {
				rc = purge_recov_gate(ctx,
					(const struct mxfs_disklock_heartbeat *)buf, node_id);
				if (rc == -ENOENT) {
					/* Lease gone: consumed/published elsewhere.  The plain
					 * member-record purge needs no descriptor authority. */
					gate_found = 0;
				} else if (rc) {
					mxfs_pal_log(MXFS_LOG_ERR,
					    "disklock: P234-PURGE-REFROZE-MIDSCAN node=%u "
					    "slot=%u purged=%d rc=%d -- recovery descriptor "
					    "changed under the scan; purge STOPPED and recovery "
					    "is NOT published",
					    node_id, slot, purged, rc);
					/* (D-PURGE-NONATOMIC midscan arm): report the
					 * stop through the same P229-PURGE-INCOMPLETE path the
					 * final-gate refreeze takes, so every non-published
					 * purge carries the one INCOMPLETE line. */
					hb_wr_fail = rc;
					goto purge_done;
				}
			}
			/* Unreadable gate sector: keep scanning; the zeroing pass
			 * counts I/O failures for real and refuses publication. */
		}

		/* batched read; a failed batch degrades to per-sector
		 * reads for its range so every unreadable record is still counted */
		if (batch && slot >= bslot + bvalid) {
			bslot = slot;
			bvalid = MXFS_DISKLOCK_MAX_SLOTS - slot < PURGE_BATCH ?
				 MXFS_DISKLOCK_MAX_SLOTS - slot : PURGE_BATCH;
			DL_READ_NOLOCK(ctx, batch_rc = mxfs_pal_bdev_read(ctx->dev,
						      lock_slot_offset(ctx, bslot),
						      batch,
						      bvalid * MXFS_DISKLOCK_RECORD_SIZE));
		}
		if (batch && batch_rc == 0) {
			memcpy(buf, batch + (size_t)(slot - bslot) * MXFS_DISKLOCK_RECORD_SIZE,
			       MXFS_DISKLOCK_RECORD_SIZE);
			rc = 0;
		} else {
			DL_READ_NOLOCK(ctx, rc = read_sector(ctx, offset, buf));
		}
		if (rc < 0) {
			/* Unreadable: may be an ACTIVE grant owned by the dead
			 * node.  Keep scanning (one bad sector must not abandon
			 * the other 65535) but remember that this pass is not a
			 * proof of completeness. */
			if (!rd_fail) {
				first_rd_fail = slot;
				first_rc = rc;
			}
			rd_fail++;
			continue;
		}

		rec = (struct mxfs_disklock_record *)buf;

		if (rec->magic == MXFS_DISKLOCK_MAGIC &&
		    rec->flags == MXFS_DISKLOCK_FLAG_ACTIVE &&
		    rec->owner == node_id) {
			int tries;

			/* CAS the exact image we just validated.  On MISCOMPARE
			 * the sector changed under us — re-read and re-decide, because
			 * the new occupant may be a LIVE node (see purge_cas_zero). */
			for (tries = 0; ; tries++) {
				dl_ctx_lock(ctx);
				rc = purge_cas_zero(ctx, offset, buf, zerobuf, &nonatomic);
				dl_ctx_unlock(ctx);
				if (rc == 0) {
					purged++;
					break;
				}
				if (rc != -EAGAIN) {
					mxfs_pal_log(MXFS_LOG_ERR,
						     "disklock: purge write failed at slot %u: %d",
						     slot, rc);
					wr_fail++;
					break;
				}
				if (tries >= MXFS_PURGE_CAS_RETRIES) {
					mxfs_pal_log(MXFS_LOG_ERR,
						     "disklock: P235-PURGE-CONTENDED slot=%u "
						     "node=%u -- the record still names the dead "
						     "node after %d CAS retries; this purge is "
						     "NOT complete",
						     slot, node_id, tries);
					wr_fail++;
					break;
				}
				DL_READ_NOLOCK(ctx, rc = read_sector(ctx, offset, buf));
				if (rc < 0) {
					/* Cannot prove the sector is not still the dead node's. */
					if (!rd_fail) {
						first_rd_fail = slot;
						first_rc = rc;
					}
					rd_fail++;
					break;
				}
				if (rec->magic != MXFS_DISKLOCK_MAGIC ||
				    rec->flags != MXFS_DISKLOCK_FLAG_ACTIVE ||
				    rec->owner != node_id)
					break;      /* no longer the dead node's — nothing to do */
			}
		}
	}

	t_scan1 = mxfs_pal_time_ms();
	/* test hook, point 3: record scan done, before the final
	 * heartbeat gate/CAS — the second historical hole's exact window. */
	if (ctx->dbg_purge_hook)
		ctx->dbg_purge_hook(ctx->dbg_purge_hook_data, 3, gate_slot);

	/* Clear the node's heartbeat record — scan for actual slot */
	{
		uint32_t hb_slot;
		struct mxfs_disklock_heartbeat *phb;

		for (hb_slot = 0; hb_slot < MXFS_DISKLOCK_HB_SLOTS; hb_slot++) {
			uint64_t hb_off = ctx->base_offset +
					  (uint64_t)hb_slot * MXFS_DISKLOCK_RECORD_SIZE;
			DL_READ_NOLOCK(ctx, rc = read_sector(ctx, hb_off, buf));
			if (rc < 0) {
				/* An unread HB sector could be this node's — we cannot
				 * claim the broadcast was made. */
				hb_rd_fail++;
				continue;
			}
			phb = (struct mxfs_disklock_heartbeat *)buf;
			/* D2: also clear a WITHDRAWN stamp — zeroing the dead
			 * node's HB sector is the cluster-wide "slice replay done"
			 * signal that releases every peer's deferred local purge.
			 *
			 * and a RECOVERY_GUARD whose descriptor names the victim.
			 * That sector IS the recovery record, so zeroing it is exactly
			 * the CONSUMABLE transition.
			 *
			 * the gate is re-derived HERE, from the image the CAS
			 * publishes against — phase 0 alone is not enough, because it
			 * decides before the 65536-record scan and the descriptor can
			 * move in between. */
			rc = purge_hb_zeroable(ctx, phb, node_id);
			if (rc == -ENOENT)
				continue;                       /* not this victim's sector */
			if (rc < 0) {
				/* It IS the victim's sector, but the gate re-evaluated on
				 * this image refuses.  Phase 0 let us through, so the state
				 * moved under us: report incompleteness — never publish. */
				mxfs_pal_log(MXFS_LOG_ERR,
					     "disklock: P235-PURGE-REFROZE node=%u slot=%u "
					     "rc=%d -- the victim's recovery descriptor changed "
					     "between the freeze gate and the publication; the "
					     "slot is NOT zeroed and recovery is NOT published",
					     node_id, hb_slot, rc);
				hb_found = 1;
				hb_wr_fail = rc;
				break;
			}
			{
				int tries;

				hb_found = 1;
				for (tries = 0; ; tries++) {
					dl_ctx_lock(ctx);
					rc = purge_cas_zero(ctx, hb_off, buf, zerobuf, &nonatomic);
					dl_ctx_unlock(ctx);
					if (rc == 0)
						break;
					if (rc != -EAGAIN) {
						mxfs_pal_log(MXFS_LOG_ERR,
							     "disklock: purge heartbeat failed "
							     "for node %u slot %u: %d",
							     node_id, hb_slot, rc);
						hb_wr_fail = rc;
						break;
					}
					if (tries >= MXFS_PURGE_CAS_RETRIES) {
						mxfs_pal_log(MXFS_LOG_ERR,
							     "disklock: P235-PURGE-CONTENDED-HB "
							     "node=%u slot=%u -- the sector still needs "
							     "publishing after %d CAS retries; "
							     "recovery is NOT published",
							     node_id, hb_slot, tries);
						hb_wr_fail = -EAGAIN;
						break;
					}
					DL_READ_NOLOCK(ctx, rc = read_sector(ctx, hb_off, buf));
					if (rc < 0) {
						hb_rd_fail++;
						hb_wr_fail = rc;
						break;
					}
					/* Re-derive the whole decision from the new image. */
					rc = purge_hb_zeroable(ctx, phb, node_id);
					if (rc == -ENOENT)
						break;      /* already published by another survivor */
					if (rc < 0) {
						mxfs_pal_log(MXFS_LOG_ERR,
							     "disklock: P235-PURGE-REFROZE node=%u "
							     "slot=%u rc=%d -- descriptor changed under "
							     "the publication CAS; NOT published",
							     node_id, hb_slot, rc);
						hb_wr_fail = rc;
						break;
					}
				}
				break;
			}
		}
	}

purge_done:
	mxfs_pal_mutex_unlock(ctx->purge_lock);

	mxfs_pal_free(buf);
	mxfs_pal_free(zerobuf);
	mxfs_pal_free(batch);
	mxfs_pal_log(MXFS_LOG_DEBUG,
		     "disklock: P-PURGE-DONE node=%u purged=%d scan_ms=%llu "
		     "total_ms=%llu batched=%d rec_unread=%d record_scan=%d",
		     node_id, purged,
		     (unsigned long long)(t_scan1 ? t_scan1 - t_scan0 : 0),
		     (unsigned long long)(mxfs_pal_time_ms() - t_start),
		     batch ? 1 : 0, rd_fail, mxfs_dl_purge_record_scan ? 1 : 0);

	if (rd_fail || wr_fail || hb_wr_fail || (!hb_found && hb_rd_fail)) {
		mxfs_pal_log(MXFS_LOG_ERR,
			     "disklock: P229-PURGE-INCOMPLETE node=%u purged=%d "
			     "rec_unread=%d (first slot=%u rc=%d) rec_wrfail=%d "
			     "hb_found=%d hb_unread=%d hb_wrfail=%d nonatomic=%d -- "
			     "this node's recovery MUST NOT be published as complete",
			     node_id, purged, rd_fail, first_rd_fail, first_rc,
			     wr_fail, hb_found, hb_rd_fail, hb_wr_fail, nonatomic);
		return hb_wr_fail ? hb_wr_fail : -EIO;
	}

	if (nonatomic)
		mxfs_pal_log(MXFS_LOG_DEBUG,
			     "disklock: P235-PURGE-NONATOMIC node=%u sectors=%d -- the "
			     "device has no SCSI COMPARE AND WRITE, so %d of this "
			     "purge's publications were plain writes; safe only "
			     "because a non-SCSI bdev cannot be a shared LUN",
			     node_id, nonatomic, nonatomic);

	mxfs_pal_log(MXFS_LOG_DEBUG,
		     "disklock: purged %d lock records for dead node %u",
		     purged, node_id);

	return purged;
}

int mxfs_disklock_read_all(struct mxfs_disklock_ctx *ctx,
			    struct mxfs_disklock_record *records,
			    int max, int *count)
{
	uint8_t buf[512];
	int found = 0;
	uint32_t slot;

	if (!ctx || !records || !count || !ctx->dev)
		return -EINVAL;

	/* (P-HB-SLOW lockwait_ms=26726 root, D-RELABORT-...-SELFFENCE):
	 * do NOT hold ctx->lock across the whole multi-slot read loop — under
	 * device saturation 64 reads x ~400ms = a ~25s continuous hold that
	 * starves the heartbeat writer toward the 62s lease (the test21
	 * self-fence).  Per-slot lock/unlock (the monitor pass precedent)
	 * bounds the writer's wait to ONE read; slot reads are 512B
	 * device-atomic and need no cross-slot mutual exclusion. */
	for (slot = 0; slot < MXFS_DISKLOCK_MAX_SLOTS && found < max; slot++) {
		uint64_t offset = lock_slot_offset(ctx, slot);
		struct mxfs_disklock_record *rec;
		int rc;

		/* BEAT-SPLIT-3: with the beat split, no lock around the read
		 * either (DL_READ_NOLOCK): the copy is judged after unlock */
		DL_READ_NOLOCK(ctx, rc = read_sector(ctx, offset, buf));
		if (rc < 0)
			continue;

		rec = (struct mxfs_disklock_record *)buf;

		if (rec->magic == MXFS_DISKLOCK_MAGIC &&
		    rec->flags == MXFS_DISKLOCK_FLAG_ACTIVE) {
			memcpy(&records[found], rec, sizeof(*rec));
			found++;
		}
	}

	*count = found;

	mxfs_pal_log(MXFS_LOG_DEBUG,
		     "disklock: read_all found %d active lock records", found);
	return 0;
}

/*
 * D2 — voluntary death declaration ("withdraw").
 * The owning FS has force-shut down; its journal slice may hold committed
 * transactions whose buffers were only partially destaged (PROVEN drc@16
 * r13: ifree destaged, dirent-remove abandoned → durable dangling
 * dirent).  Peers MUST replay that slice before they touch anything we
 * held, and they must find out NOW, not after the 62 s stale-sample
 * window.  Stop our heartbeat, then stamp our own HB slot WITHDRAWN
 * (magic/node/fs_gen/epoch kept so the monitor can attribute and
 * generation-check it).  Peers' monitors treat a confirmed WITHDRAWN
 * stamp as instant death → fence → elected slice replay → purge; our
 * grants stay frozen until the replay lands.
 *
 * Sleeps (heartbeat thread join) — process context only.  If the stamp
 * write fails the peers still converge via the normal 62 s stale window;
 * the stamp is a latency optimization for correctness that is enforced
 * by the deferred-purge protocol regardless.
 */
void mxfs_disklock_withdraw(struct mxfs_disklock_ctx *ctx)
{
	struct mxfs_disklock_heartbeat *hb, *cur;
	uint64_t off;
	int rc;
	bool own;

	if (!ctx || !ctx->dev || ctx->local_slot < 0)
		return;

	mxfs_disklock_stop_heartbeat(ctx);

	hb = mxfs_pal_alloc(sizeof(*hb));
	cur = mxfs_pal_alloc(sizeof(*cur));
	if (!hb || !cur) {
		mxfs_pal_free(hb);
		mxfs_pal_free(cur);
		mxfs_pal_log(MXFS_LOG_WARN,
			     "disklock: withdraw stamp alloc failed -- peers will "
			     "detect death via the stale-heartbeat window");
		return;
	}

	off = ctx->base_offset +
	      (uint64_t)ctx->local_slot * MXFS_DISKLOCK_RECORD_SIZE;

	memset(hb, 0, sizeof(*hb));
	hb->magic = MXFS_DISKLOCK_MAGIC;
	hb->flags = MXFS_DISKLOCK_FLAG_WITHDRAWN;
	hb->node_id = ctx->local_node;
	hb->fs_gen = ctx->fs_gen;
	hb->timestamp_ms = mxfs_pal_time_ms();
	hb->epoch = ctx->epoch;
	hb_feature_fill(ctx, hb);       /* C7 */
	hb->prov = ctx->own_prov;
	hb_ident_fill(ctx, hb, (uint32_t)ctx->local_slot);   /* the
									 * WITHDRAWN record may be the only one a
									 * late monitor sees; it must carry the key */

	/*
	 * dl_withdraw_cached: one CAW from the own last written image when it is
	 * known.  A guard a survivor laid on our slot makes it miscompare (the
	 * refusal the read below gave), and a miscompare or an indeterminate
	 * result falls through to that read-then-CAW path unchanged.
	 */
	if (READ_ONCE(mxfs_dl_withdraw_cached)) {
		dl_ctx_lock(ctx);
		own = dl_own_lock(ctx);
		if (ctx->hb_img_valid) {
			rc = hb_caw(ctx, HB_CAW_OP_WITHDRAW, "withdraw", off,
				    &ctx->hb_img, hb);
			if (rc == 0) {
				ctx->hb_img_valid = false;
				dl_own_unlock(ctx, own);
				dl_ctx_unlock(ctx);
				mxfs_pal_free(cur);
				mxfs_pal_log(MXFS_LOG_WARN,
					     "mxfs: P163-WITHDRAW-STAMP slot=%d node=%u rc=0 "
					     "via=cached-image -- voluntary death declared; "
					     "peers will fence, replay our slice, then purge",
					     ctx->local_slot, ctx->local_node);
				mxfs_pal_free(hb);
				return;
			}
			/* miscompare or indeterminate: the image is unknown now */
			ctx->hb_img_valid = false;
		}
		dl_own_unlock(ctx, own);
		dl_ctx_unlock(ctx);
	}

	/*
	 * the stamp used to be a BLIND write.  If a survivor had already
	 * declared us dead and laid a recovery guard/descriptor on our slot (the
	 * TCP-dead-but-disk-alive case this whole pipeline exists for), the
	 * "voluntary death" stamp destroyed the recovery it was trying to trigger
	 * — including a fence certificate whose SCSI-PR key is already consumed
	 * and unrecoverable.  Read first, refuse if the slot is no longer ours,
	 * and CAS from the exact image so a guard landing inside the window wins.
	 */
	rc = mxfs_pal_bdev_read_prio(ctx->dev, off, cur, sizeof(*cur));
	if (rc == 0 && !hb_own_record(ctx, cur)) {
		mxfs_pal_log(MXFS_LOG_WARN,
			     "mxfs: P236-WITHDRAW-REFUSED slot=%d node=%u -- %s; the "
			     "recovery that owns our slot already knows we are dead, "
			     "so the stamp is unnecessary and would destroy it",
			     ctx->local_slot, ctx->local_node,
			     hb_foreign_kind(ctx, cur));
		mxfs_pal_free(hb);
		mxfs_pal_free(cur);
		return;
	}

	dl_ctx_lock(ctx);
	own = dl_own_lock(ctx);
	if (rc == 0) {
		rc = hb_caw(ctx, HB_CAW_OP_WITHDRAW, "withdraw", off, cur, hb);
		if (rc == -EOPNOTSUPP)      /* (0.60.0, D7): fail closed —
									 * peers declare us on the stale window */
			hb_cas_nocaw_locked(ctx, (uint32_t)ctx->local_slot, "withdraw");
	} else {
		/* The read failed — we cannot see the slot, but a peer that never
		 * gets a death signal waits the full 62 s stale window over a node
		 * that is already gone.  Stamp it; the risk is the earlier one
		 * and strictly smaller than never declaring death at all. */
		rc = write_sector_fua(ctx, off, hb);
	}
	ctx->hb_img_valid = false;
	dl_own_unlock(ctx, own);
	dl_ctx_unlock(ctx);
	mxfs_pal_free(cur);
	mxfs_pal_log(MXFS_LOG_WARN,
		     "mxfs: P163-WITHDRAW-STAMP slot=%d node=%u rc=%d -- "
		     "voluntary death declared; peers will fence, replay our "
		     "slice, then purge",
		     ctx->local_slot, ctx->local_node, rc);
	mxfs_pal_free(hb);
}

/*
 * (D-CLEAN-RELEASE-THEN-UNREGISTER-FAIL-LEAVES-UNFENCEABLE-STALE-
 * REGISTRANT-0356 / D-PR-RETIREMENT-FAILURE-NOT-FAIL-CLOSED-377): the clean
 * departure released this slot (record kept, flags=EMPTY) and THEN the late
 * PR unregister could not prove the key gone.  slot=RELEASED + key=PRESENT
 * is unfenceable: nothing names the incarnation the key belongs to, so no
 * peer ever PREEMPTs it and this initiator keeps write privilege after the
 * filesystem is gone.  Re-stamp our own released record WITHDRAWN (identity,
 * epoch, fs_gen and the PR key via hb_ident_fill kept) so the peers'
 * monitor takes the D2 path on first sight: fence the key with
 * PREEMPT AND ABORT, replay the (clean) slice, purge the slot.  The record
 * is the durable "storage authority retirement pending" handoff of the
 * ruling's two-phase departure.
 *
 * CAS from the exact released image: if a joiner already claimed the slot
 * (P236-RESTAMP-REFUSED), the key still names nobody — the caller alerts an
 * INDETERMINATE departure and the operator remedy (sg_persist preempt-abort
 * from a live peer, D-0356 item 3) stands.
 */
int mxfs_disklock_restamp_withdrawn_after_release(struct mxfs_disklock_ctx *ctx)
{
	struct mxfs_disklock_heartbeat *hb, *cur;
	uint64_t off;
	int rc;

	if (!ctx || !ctx->dev || ctx->local_slot < 0)
		return -EINVAL;
	if (ctx->running)
		return -EBUSY;

	hb = mxfs_pal_alloc(sizeof(*hb));
	cur = mxfs_pal_alloc(sizeof(*cur));
	if (!hb || !cur) {
		mxfs_pal_free(hb);
		mxfs_pal_free(cur);
		return -ENOMEM;
	}
	off = ctx->base_offset +
	      (uint64_t)ctx->local_slot * MXFS_DISKLOCK_RECORD_SIZE;
	rc = mxfs_pal_bdev_read_prio(ctx->dev, off, cur, sizeof(*cur));
	if (rc) {
		mxfs_pal_log(MXFS_LOG_DEBUG,
			     "mxfs: P303-RESTAMP-READFAIL slot=%d node=%u rc=%d -- "
			     "cannot read our released record back; not stamping",
			     ctx->local_slot, ctx->local_node, rc);
		goto out;
	}
	/* our own RELEASED record (mxfs_disklock_release_slot keeps identity and
	 * epoch, only flags -> RETIRE_PENDING) or, if the release never
	 * landed, our own ACTIVE record — anything else is someone else's story.
	 * An EMPTY image with our stamp means a peer already proved the key
	 * absent and completed the retirement: nothing left to fence. */
	if (!(cur->magic == MXFS_DISKLOCK_MAGIC &&
	      (cur->flags == MXFS_DISKLOCK_FLAG_RETIRE_PENDING ||
	       cur->flags == MXFS_DISKLOCK_FLAG_ACTIVE) &&
		  cur->node_id == ctx->local_node &&
		  cur->epoch == ctx->epoch &&
		  !hb_gen_foreign(ctx, cur))) {
		mxfs_pal_log(MXFS_LOG_WARN,
			     "mxfs: P303-RESTAMP-REFUSED slot=%d node=%u -- %s; the "
			     "released slot is no longer ours to stamp; departure "
			     "stays INDETERMINATE",
			     ctx->local_slot, ctx->local_node,
			     hb_foreign_kind(ctx, cur));
		rc = -ESTALE;
		goto out;
	}

	memset(hb, 0, sizeof(*hb));
	hb->magic = MXFS_DISKLOCK_MAGIC;
	hb->flags = MXFS_DISKLOCK_FLAG_WITHDRAWN;
	hb->node_id = ctx->local_node;
	hb->fs_gen = ctx->fs_gen;
	hb->timestamp_ms = mxfs_pal_time_ms();
	hb->epoch = ctx->epoch;
	hb_feature_fill(ctx, hb);
	hb->prov = ctx->own_prov;
	hb_ident_fill(ctx, hb, (uint32_t)ctx->local_slot);

	/* the own-record lock too (dl_hb_beat_thread): stop_heartbeat clears
	 * ctx->running before it joins the beat thread, so the running check
	 * above can pass while a beat is still in hb_cas_own_slot, which reads
	 * and writes hb_img under that lock alone */
	dl_ctx_lock(ctx);
	{
		bool own = dl_own_lock(ctx);

		rc = hb_caw(ctx, HB_CAW_OP_RESTAMP, "restamp", off, cur, hb);
		ctx->hb_img_valid = false;
		dl_own_unlock(ctx, own);
	}
	dl_ctx_unlock(ctx);
	if (rc == -EOPNOTSUPP)          /* no plain-write emulation */
		hb_cas_nocaw(ctx, (uint32_t)ctx->local_slot, "restamp");
	mxfs_pal_log(rc ? MXFS_LOG_ERR : MXFS_LOG_WARN,
		     "mxfs: P303-RETIRE-PENDING-RESTAMPED slot=%d node=%u epoch=%llu "
		     "rc=%d -- released slot re-stamped WITHDRAWN because the PR key "
		     "could not be proven retired; peers fence the key, replay the "
		     "clean slice and purge the slot",
		     ctx->local_slot, ctx->local_node,
		     (unsigned long long)ctx->epoch, rc);
out:
	mxfs_pal_free(cur);
	mxfs_pal_free(hb);
	return rc;
}

int mxfs_disklock_retire_complete_self(struct mxfs_disklock_ctx *ctx)
{
	struct mxfs_disklock_heartbeat *cur, *want;
	uint64_t off;
	int rc;

	if (!ctx || !ctx->dev || ctx->local_slot < 0)
		return -EINVAL;
	if (ctx->running)
		return -EBUSY;

	cur = mxfs_pal_alloc(sizeof(*cur));
	want = mxfs_pal_alloc(sizeof(*want));
	if (!cur || !want) {
		mxfs_pal_free(cur);
		mxfs_pal_free(want);
		return -ENOMEM;
	}
	off = ctx->base_offset +
	      (uint64_t)ctx->local_slot * MXFS_DISKLOCK_RECORD_SIZE;
	rc = mxfs_pal_bdev_read_prio(ctx->dev, off, cur, sizeof(*cur));
	if (rc)
		goto out;
	if (!(hb_retire_pending(ctx, cur) &&
	      cur->node_id == ctx->local_node && cur->epoch == ctx->epoch)) {
		mxfs_pal_log(MXFS_LOG_WARN,
			     "mxfs: P304-RETIRE-SELF-REFUSED slot=%d node=%u -- %s; "
			     "leaving the sector untouched",
			     ctx->local_slot, ctx->local_node,
			     hb_foreign_kind(ctx, cur));
		rc = -ESTALE;
		goto out;
	}
	*want = *cur;
	want->flags = MXFS_DISKLOCK_FLAG_EMPTY;
	hb_ident_rebind(want, (uint32_t)ctx->local_slot);

	/* the own-record lock too, for the stop window (see the restamp above) */
	dl_ctx_lock(ctx);
	{
		bool own = dl_own_lock(ctx);

		rc = hb_caw(ctx, HB_CAW_OP_COMPLETE_SELF, "complete-self", off,
			    cur, want);
		ctx->hb_img_valid = false;
		dl_own_unlock(ctx, own);
	}
	dl_ctx_unlock(ctx);
	if (rc == -EOPNOTSUPP)          /* no plain-write emulation */
		hb_cas_nocaw(ctx, (uint32_t)ctx->local_slot, "complete-self");
	mxfs_pal_log(rc ? MXFS_LOG_WARN : MXFS_LOG_INFO,
		     "mxfs: P304-RETIRE-COMPLETED-SELF slot=%d node=%u rc=%d -- "
		     "no PR key to retire; released slot published EMPTY",
		     ctx->local_slot, ctx->local_node, rc);
out:
	mxfs_pal_free(cur);
	mxfs_pal_free(want);
	return rc;
}

void mxfs_disklock_set_key_state_fn(struct mxfs_disklock_ctx *ctx,
				    mxfs_disklock_key_state_fn fn,
				    void *data)
{
	ctx->key_state_fn = fn;
	ctx->key_state_data = data;
}

void mxfs_disklock_set_key_state_sync_fn(struct mxfs_disklock_ctx *ctx,
					 mxfs_disklock_key_state_fn fn)
{
	ctx->key_state_sync_fn = fn;
}

void mxfs_disklock_set_settle_absent_fn(struct mxfs_disklock_ctx *ctx,
					mxfs_disklock_settle_absent_fn fn,
					void *data)
{
	ctx->settle_absent_fn = fn;
	ctx->settle_absent_data = data;
}

/* (0.61.0, D1/D6): see disklock.h.  Caller holds the departure
 * mutex and the scsipr probe_lock (mxfs_scsipr_settle_absent's callback). */
int mxfs_disklock_retire_cas_empty(struct mxfs_disklock_ctx *ctx, uint32_t slot,
				   struct mxfs_disklock_heartbeat *expect,
				   mxfs_disklock_validate_fn validate_fn,
				   void *validate_data)
{
	struct mxfs_disklock_heartbeat *cur, *want;
	uint64_t off;
	int rc;

	if (!ctx || !ctx->dev || !expect || slot >= MXFS_DISKLOCK_HB_SLOTS)
		return -EINVAL;
	cur = mxfs_pal_alloc(sizeof(*cur));
	want = mxfs_pal_alloc(sizeof(*want));
	if (!cur || !want) {
		mxfs_pal_free(cur);
		mxfs_pal_free(want);
		return -ENOMEM;
	}
	off = ctx->base_offset + (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;

	DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read_prio(ctx->dev, off, cur,
							 sizeof(*cur)));
	if (rc)
		goto out;
	if (memcmp(cur, expect, sizeof(*cur)) != 0 || !hb_retire_pending(ctx, cur)) {
		*expect = *cur;
		rc = HB_RETIRE_CHANGED;
		goto out;
	}
	*want = *cur;
	want->flags = MXFS_DISKLOCK_FLAG_EMPTY;
	hb_ident_rebind(want, slot);

	/* D6: the proof is validated ADJACENT to the write — nothing but the
	 * CAS itself between the consume and the platter. */
	if (validate_fn && validate_fn(validate_data) != 0) {
		rc = HB_RETIRE_WAITING;
		goto out;
	}
	dl_ctx_lock(ctx);
	/* the authority again, after the lock wait and just before the write
	 * (BEAT-SPLIT-2, A2): the DRBD clean-release arm reaches here from the
	 * monitor, the settle worker from its own thread */
	if (hb_retire_auth_stop(ctx, slot, "empty")) {
		dl_ctx_unlock(ctx);
		rc = HB_RETIRE_WAITING;
		goto out;
	}
	rc = hb_caw(ctx, HB_CAW_OP_EMPTY, "empty", off, cur, want);
	if (rc == 0)
		ctx->retire_seen_ms[slot] = 0;
	dl_ctx_unlock(ctx);
	if (rc == -EOPNOTSUPP) {
		hb_cas_nocaw(ctx, slot, "empty");
		rc = HB_RETIRE_WAITING;
	} else if (rc == 0) {
		mxfs_pal_log(MXFS_LOG_WARN,
			     "mxfs: P304-RETIRE-COMPLETED-BY-PEER slot=%u node=%u "
			     "inc=%llu key=0x%llx split=%d -- %s; released slot "
			     "published EMPTY (consumable)",
			     slot, cur->node_id, (unsigned long long)cur->epoch,
			     (unsigned long long)cur->ident.pr_key,
			     /* whether the beat split was running when this
			      * settlement wrote: an admission-path settle runs
			      * before the heartbeat starts and shows 0 */
			     (int)READ_ONCE(ctx->beat_split),
			     hb_victim_drbd(cur) ?
			     "a DRBD incarnation's clean release, which is its "
			     "retirement" :
			     "the key is proven retired inside one coherent bracket "
			     "under the departure mutex");
		*expect = *want;
		rc = HB_RETIRE_EMPTY;
	} else if (rc == -EAGAIN) {
		rc = hb_retire_reread(ctx, off, expect);
	} else {
		mxfs_pal_log(MXFS_LOG_DEBUG,
			     "mxfs: P304-RETIRE-COMPLETE-WRITEFAIL slot=%u rc=%d -- "
			     "retrying next lap", slot, rc);
	}
out:
	mxfs_pal_free(cur);
	mxfs_pal_free(want);
	return rc;
}

/* see disklock.h.  Mount thread, under the departure lock. */
int mxfs_disklock_retire_settle_own(struct mxfs_disklock_ctx *ctx,
				    uint32_t slot, mxfs_node_id_t node,
				    mxfs_epoch_t epoch, uint64_t key,
				    const char *proof)
{
	struct mxfs_disklock_heartbeat *cur, *want;
	uint64_t off;
	int rc;

	if (!ctx || !ctx->dev || slot >= MXFS_DISKLOCK_HB_SLOTS || !proof)
		return -EINVAL;
	cur = mxfs_pal_alloc(sizeof(*cur));
	want = mxfs_pal_alloc(sizeof(*want));
	if (!cur || !want) {
		mxfs_pal_free(cur);
		mxfs_pal_free(want);
		return -ENOMEM;
	}
	off = ctx->base_offset + (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;
	DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read_prio(ctx->dev, off, cur,
							 sizeof(*cur)));
	if (rc)
		goto out;
	if (!(hb_retire_pending(ctx, cur) && cur->node_id == node &&
	      inc_eq(cur->epoch, epoch) && mxfs_hb_identity_valid(cur, slot) &&
	      cur->ident.pr_key == key)) {
		mxfs_pal_log(MXFS_LOG_DEBUG,
			     "mxfs: P305-RETIRE-OWN-CHANGED slot=%u node=%u inc=%llu "
			     "key=0x%llx -- the sector no longer holds that exact "
			     "RETIRE_PENDING record (%s; flags=0x%x node=%u inc=%llu "
			     "ident_key=0x%llx); nothing written",
			     slot, node, (unsigned long long)epoch,
			     (unsigned long long)key, hb_foreign_kind(ctx, cur),
			     cur->flags, cur->node_id, (unsigned long long)cur->epoch,
			     (unsigned long long)cur->ident.pr_key);
		rc = MXFS_DISKLOCK_RETIRE_CHANGED;
		goto out;
	}
	*want = *cur;
	want->flags = MXFS_DISKLOCK_FLAG_EMPTY;
	hb_ident_rebind(want, slot);
	dl_ctx_lock(ctx);
	rc = hb_caw(ctx, HB_CAW_OP_SETTLE_OWN, "settle-own", off, cur, want);
	ctx->retire_seen_ms[slot] = 0;
	dl_ctx_unlock(ctx);
	if (rc == -EOPNOTSUPP)          /* no plain-write emulation */
		hb_cas_nocaw(ctx, slot, "settle-own");
	if (rc == 0) {
		mxfs_pal_log(MXFS_LOG_DEBUG,
			     "mxfs: P305-RETIRE-SETTLED-OWN slot=%u node=%u inc=%llu "
			     "key=0x%llx proof=%s -- this boot's previous incarnation's "
			     "clean release settled by its successor; record "
			     "published EMPTY (consumable)",
			     slot, node, (unsigned long long)epoch,
			     (unsigned long long)key, proof);
		rc = MXFS_DISKLOCK_RETIRE_EMPTY;
	} else if (rc == -EAGAIN) {
		mxfs_pal_log(MXFS_LOG_WARN,
			     "mxfs: P305-RETIRE-OWN-CAS-LOST slot=%u node=%u inc=%llu "
			     "-- the sector moved under the settle; re-classify",
			     slot, node, (unsigned long long)epoch);
		rc = MXFS_DISKLOCK_RETIRE_CHANGED;
	} else {
		mxfs_pal_log(MXFS_LOG_ERR,
			     "mxfs: P305-RETIRE-OWN-WRITEFAIL slot=%u rc=%d", slot, rc);
	}
out:
	mxfs_pal_free(cur);
	mxfs_pal_free(want);
	return rc;
}

void mxfs_disklock_set_excl_seen_cb(struct mxfs_disklock_ctx *ctx,
				    mxfs_disklock_excl_seen_cb cb, void *data)
{
	ctx->excl_seen_cb = cb;
	ctx->excl_seen_cb_data = data;
}

void mxfs_disklock_set_released_seen_cb(struct mxfs_disklock_ctx *ctx,
					mxfs_disklock_released_seen_cb cb,
					void *data)
{
	ctx->released_seen_cb = cb;
	ctx->released_seen_cb_data = data;
}

void mxfs_disklock_set_recovered_cb(struct mxfs_disklock_ctx *ctx,
				    mxfs_disklock_recovered_cb cb, void *data)
{
	ctx->recovered_cb = cb;
	ctx->recovered_cb_data = data;
}

void mxfs_disklock_set_clean_depart_cb(struct mxfs_disklock_ctx *ctx,
				       mxfs_disklock_clean_depart_cb cb,
				       void *data)
{
	ctx->clean_depart_cb = cb;
	ctx->clean_depart_cb_data = data;
}

void mxfs_disklock_set_vergate_cb(struct mxfs_disklock_ctx *ctx,
				  mxfs_disklock_vergate_cb cb, void *data)
{
	ctx->vergate_cb = cb;
	ctx->vergate_cb_data = data;
}

void mxfs_disklock_set_recov_outcome_cb(struct mxfs_disklock_ctx *ctx,
					mxfs_disklock_recov_outcome_cb cb,
					void *data)
{
	ctx->recov_outcome_cb = cb;
	ctx->recov_outcome_cb_data = data;
}

int mxfs_disklock_protected_mask_refresh(struct mxfs_disklock_ctx *ctx)
{
	struct mxfs_disklock_heartbeat *rhb;
	struct mxfs_disklock_hbscan scan;
	uint64_t mask = 0;
	uint32_t slot;
	int rc = 0;

	if (!ctx || !ctx->dev)
		return -EINVAL;
	rhb = mxfs_pal_alloc(sizeof(*rhb));
	if (!rhb)
		return -ENOMEM;
	mxfs_disklock_hbscan_begin(&scan, ctx->dev, ctx->base_offset,
				   MXFS_HBSCAN_CLAIM, "protect");
	for (slot = 0; slot < MXFS_DISKLOCK_HB_SLOTS; slot++) {
		uint64_t off = ctx->base_offset +
			       (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;
		int rr;

		if ((int)slot == ctx->local_slot)
			continue;
		if (scan.tbl) {
			memcpy(rhb, mxfs_disklock_hbscan_rec(&scan, slot),
			       sizeof(*rhb));
			rr = 0;
		} else {
			DL_READ_NOLOCK(ctx, rr = mxfs_pal_bdev_read_prio(ctx->dev,
						     off, rhb, sizeof(*rhb)));
			scan.slot_reads++;
		}
		if (rr == 0) {
			const struct mxfs_recov_desc *d = recov_desc_of(rhb);

			if (d && d->stage >= MXFS_RECOV_STAGE_FENCING)
				mask |= 1ULL << slot;
		} else {
			mask |= ctx->protected_mask & (1ULL << slot);
			rc = rr;
		}
	}
	mxfs_disklock_hbscan_end(&scan);
	mxfs_pal_free(rhb);
	mxfs_pal_mutex_lock(ctx->prot_lock);
	if (mask != ctx->protected_mask) {
		mxfs_pal_log(MXFS_LOG_DEBUG,
		    "mxfs: P-RMAN-PROTECT mask=0x%llx was=0x%llx (synchronous refresh)",
		    (unsigned long long)mask, (unsigned long long)ctx->protected_mask);
		ctx->protected_mask = mask;
	}
	ctx->protected_gen++;           /* invalidates any overlapping pass */
	if (ctx->protect_cb)
		ctx->protect_cb(ctx->protect_cb_data, ctx->protected_mask);
	mxfs_pal_mutex_unlock(ctx->prot_lock);
	return rc;
}

void mxfs_disklock_protected_mask_add(struct mxfs_disklock_ctx *ctx, int slot)
{
	uint64_t bit;

	if (!ctx || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS)
		return;
	bit = 1ULL << slot;
	mxfs_pal_mutex_lock(ctx->prot_lock);
	ctx->protected_gen++;           /* invalidates any overlapping pass */
	if (!(ctx->protected_mask & bit)) {
		mxfs_pal_log(MXFS_LOG_DEBUG,
		    "mxfs: P-RMAN-PROTECT mask=0x%llx was=0x%llx (local proof: slot %d "
		    "descriptor at stage >= FENCING is durable / lease claimed against "
		    "it; protected ahead of the monitor pass)",
		    (unsigned long long)(ctx->protected_mask | bit),
		    (unsigned long long)ctx->protected_mask, slot);
		ctx->protected_mask |= bit;
		if (ctx->protect_cb)
			ctx->protect_cb(ctx->protect_cb_data, ctx->protected_mask);
	}
	mxfs_pal_mutex_unlock(ctx->prot_lock);
}

void mxfs_disklock_set_protect_cb(struct mxfs_disklock_ctx *ctx,
				  void (*cb)(void *data, uint64_t mask),
				  void *data)
{
	if (!ctx)
		return;
	ctx->protect_cb = cb;
	ctx->protect_cb_data = data;
	/* hand the consumer a FRESH view at once: a mount must be protected
	 * before its first CAW write, not one heartbeat interval later */
	if (cb)
		(void)mxfs_disklock_protected_mask_refresh(ctx);
}

uint64_t mxfs_disklock_protected_mask(const struct mxfs_disklock_ctx *ctx)
{
	return ctx ? ctx->protected_mask : 0;
}

/*
 * C7 — join-time admission gate (contract in disklock.h).
 *
 * Classify every non-self HB slot once; slots that are ACTIVE, current
 * fs_gen, and carry a bad feature block are SUSPECTS.  A suspect only
 * blocks admission if it is provably LIVE (timestamp/epoch progression
 * across re-reads spanning >1 HB interval); an unchanged suspect after two
 * rechecks is a pre-gate corpse — the normal death/recovery pipeline owns
 * it, admission proceeds.  A live incompatible incumbent ⇒ -EPROTO: the
 * caller must WITHDRAW this mount (asymmetric policy: joiners never fence
 * established members; the established side's monitor fences intruders).
 */
int mxfs_disklock_join_gate(struct mxfs_disklock_ctx *ctx,
			    uint32_t timeout_ms)
{
	/* one allocation: the record buffer and the per-slot suspect state
	 * (1.1 KB on the stack otherwise) */
	struct join_gate_scratch {
		struct mxfs_disklock_heartbeat hb;
		uint64_t ts[MXFS_DISKLOCK_HB_SLOTS];
		mxfs_epoch_t epoch[MXFS_DISKLOCK_HB_SLOTS];
		uint8_t sus[MXFS_DISKLOCK_HB_SLOTS];   /* 0=no, 1=suspect */
	} *scr;
	struct mxfs_disklock_heartbeat *rhb;
	struct mxfs_disklock_hbscan scan;
	uint64_t *sus_ts;
	mxfs_epoch_t *sus_epoch;
	uint8_t *sus;
	uint32_t slot, nsus = 0, recheck, waited = 0;
	int rc, fst;

	if (timeout_ms == 0)
		timeout_ms = 12000;

	scr = mxfs_pal_alloc(sizeof(*scr));
	if (!scr)
		return -ENOMEM;
	rhb = &scr->hb;
	sus_ts = scr->ts;
	sus_epoch = scr->epoch;
	sus = scr->sus;
	memset(sus, 0, sizeof(scr->sus));

	mxfs_disklock_hbscan_begin(&scan, ctx->dev, ctx->base_offset,
				   MXFS_HBSCAN_GATE, "join-gate");
	for (slot = 0; slot < MXFS_DISKLOCK_HB_SLOTS; slot++) {
		uint64_t off;

		if ((int)slot == ctx->local_slot)
			continue;
		off = ctx->base_offset +
		      (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;
		if (scan.tbl) {
			memcpy(rhb, mxfs_disklock_hbscan_rec(&scan, slot),
			       sizeof(*rhb));
			rc = 0;
		} else {
			DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read_prio(ctx->dev,
						     off, rhb, sizeof(*rhb)));
			scan.slot_reads++;
		}
		if (rc < 0) {
			/* Fail closed on unreadable slots: cannot admit against an
			 * unknown.  One retry below via the suspect path. */
			sus[slot] = 1;
			sus_ts[slot] = 0;
			sus_epoch[slot] = 0;
			nsus++;
			continue;
		}
		if (rhb->magic != MXFS_DISKLOCK_MAGIC ||
		    rhb->flags != MXFS_DISKLOCK_FLAG_ACTIVE ||
		    hb_gen_foreign(ctx, rhb))
			continue;           /* empty / withdrawn corpse / ghost */
		fst = hb_feature_state(rhb);
		/* 0.75.0: a valid block on the other DLM transport is a suspect
		 * too — a live one makes this joiner withdraw exactly like a
		 * foreign proto_gen would. */
		if (fst == MXFS_HBFEAT_OK && hb_transport_mismatch(ctx, rhb))
			fst = MXFS_HBFEAT_TRANSPORT;
		if (fst == MXFS_HBFEAT_OK)
			continue;
		sus[slot] = 1;
		sus_ts[slot] = rhb->timestamp_ms;
		sus_epoch[slot] = rhb->epoch;
		nsus++;
		mxfs_pal_log(MXFS_LOG_WARN,
		    "mxfs: P-VERGATE-JOIN-SUSPECT slot=%u node=%u epoch=%llu "
		    "state=%d (1=legacy 2=mismatch 3=corrupt 4=transport or "
		    "flock/POSIX lock switches) feat=0x%x ours=0x%x (0x8 tcp, "
		    "0x40 cluster_flock, 0x80 cluster_plock) -- "
		    "awaiting liveness verdict",
		    slot, rhb->node_id, (unsigned long long)rhb->epoch, fst,
		    rhb->feat.feat_flags &
		    (MXFS_HB_FEAT_TCP | MXFS_HB_FEAT_APP_LOCKS),
		    hb_own_feat_flags(ctx));
	}
	mxfs_disklock_hbscan_end(&scan);

	for (recheck = 0; nsus > 0 && recheck < 2; recheck++) {
		uint32_t nap = MXFS_DISKLOCK_HB_INTERVAL_MS + 1000;

		if (waited + nap > timeout_ms)
			break;
		mxfs_pal_sleep_ms(nap);
		waited += nap;

		for (slot = 0; slot < MXFS_DISKLOCK_HB_SLOTS; slot++) {
			uint64_t off;

			if (!sus[slot])
				continue;
			off = ctx->base_offset +
			      (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;
			DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read_prio(ctx->dev,
							 off, rhb, sizeof(*rhb)));
			if (rc < 0)
				continue;       /* still unreadable — stays suspect */
			if (rhb->magic != MXFS_DISKLOCK_MAGIC ||
			    rhb->flags != MXFS_DISKLOCK_FLAG_ACTIVE ||
			    hb_gen_foreign(ctx, rhb)) {
				sus[slot] = 0;  /* resolved: corpse cleared/withdrawn */
				nsus--;
				continue;
			}
			fst = hb_feature_state(rhb);
			if (fst == MXFS_HBFEAT_OK && hb_transport_mismatch(ctx, rhb))
				fst = MXFS_HBFEAT_TRANSPORT;            /* 0.75.0 */
			if (fst == MXFS_HBFEAT_OK) {
				sus[slot] = 0;  /* compatible incarnation took the slot */
				nsus--;
				continue;
			}
			if (sus_ts[slot] == 0 && sus_epoch[slot] == 0) {
				/* First read of this slot failed earlier: this read is the
				 * BASELINE, not progression.  Stay suspect one more round. */
				sus_ts[slot] = rhb->timestamp_ms;
				sus_epoch[slot] = rhb->epoch;
				continue;
			}
			if (rhb->timestamp_ms != sus_ts[slot] ||
			    rhb->epoch != sus_epoch[slot]) {
				mxfs_pal_log(MXFS_LOG_ERR,
				    "mxfs: P-VERGATE-JOIN slot=%u node=%u epoch=%llu "
				    "state=%d proto_gen=%u ours=%u feat=0x%x ours=0x%x "
				    "(0x8 tcp, 0x40 cluster_flock, 0x80 cluster_plock) "
				    "-- LIVE protocol-"
				    "incompatible incumbent; withdrawing (join refused)",
				    slot, rhb->node_id,
				    (unsigned long long)rhb->epoch, fst,
				    rhb->feat.proto_gen, (unsigned)MXFS_PROTO_GEN,
				    rhb->feat.feat_flags &
				    (MXFS_HB_FEAT_TCP | MXFS_HB_FEAT_APP_LOCKS),
				    hb_own_feat_flags(ctx));
				mxfs_pal_free(scr);
				return -EPROTO;
			}
		}
	}

	mxfs_pal_free(scr);
	if (nsus > 0) {
		/* Unchanged across both rechecks (>1 HB interval each): pre-gate
		 * corpses.  The death pipeline owns them; the monitor's per-pass
		 * validation catches any that later turn out to be slow-writers. */
		mxfs_pal_log(MXFS_LOG_WARN,
		    "mxfs: P-VERGATE-JOIN %u suspect slot(s) classified dead "
		    "corpses -- admitted; monitor enforcement armed", nsus);
	}
	ctx->vergate_admitted = true;
	return 0;
}

void mxfs_disklock_mark_recovery_pending(struct mxfs_disklock_ctx *ctx,
					 int slot, mxfs_node_id_t node,
					 mxfs_epoch_t victim_epoch)
{
	if (!ctx || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS)
		return;
	/*
	 * victim_epoch is an ARGUMENT.  This used to read
	 * node_track[slot].last_epoch back, and the monitor's epoch-change arm
	 * rebases that onto the SUCCESSOR before dispatching the predecessor's
	 * death — so the marker named the live node as the victim, and under
	 * required incarnation matching that match succeeds.
	 */
	dl_ctx_lock(ctx);
	ctx->recovery_pending[slot] = true;
	ctx->pending_node[slot] = node;
	ctx->pending_epoch[slot] = victim_epoch;
	dl_ctx_unlock(ctx);
	mxfs_pal_log(MXFS_LOG_WARN,
		     "mxfs: P163-RECOVERY-PENDING slot=%d node=%u epoch=%llu -- "
		     "purge deferred until slice replay completes%s",
		     slot, node, (unsigned long long)victim_epoch,
		     inc_valid(victim_epoch) ? "" :
			 " (incarnation UNOBSERVED -- node-scoped)");
}

/*
 * (docs/whole-cluster-restart.md §6.4): the whole-cluster bootstrap
 * owner names its victims from the SEALED MANIFEST, not from a monitor death
 * snapshot — no monitor ran (nobody was alive to run one).  The manifest entry
 * was built by the survivor scan from the victim's own identity block, frozen
 * across two full dead windows on the reader's clock; freezing it here as the
 * pending-key snapshot is the same act hb_ident_freeze_victim performs at
 * fire_dead, so the fencer (v5_pr_fence_prove) reads exactly the key the
 * victim published.  A zero key freezes nothing: the fence is then REFUSED
 * (NO_VICTIM_KEY), which is the fail-closed direction.
 */
void mxfs_disklock_mark_recovery_pending_ident(struct mxfs_disklock_ctx *ctx,
					       int slot, mxfs_node_id_t node,
					       mxfs_epoch_t victim_epoch,
					       uint64_t pr_key,
					       uint32_t key_gen,
					       const uint8_t host_uuid[16],
					       const uint8_t boot_uuid[16])
{
	if (!ctx || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS)
		return;
	dl_ctx_lock(ctx);
	ctx->pending_key_retired[slot] = false;
	ctx->pending_key_node[slot]  = node;
	ctx->pending_key_epoch[slot] = victim_epoch;
	ctx->pending_key[slot]       = pr_key;
	ctx->pending_key_gen[slot]   = pr_key ? key_gen : 0;
	if (pr_key && host_uuid && boot_uuid) {
		memcpy(ctx->pending_host[slot], host_uuid, 16);
		memcpy(ctx->pending_boot[slot], boot_uuid, 16);
	} else {
		memset(ctx->pending_host[slot], 0, 16);
		memset(ctx->pending_boot[slot], 0, 16);
	}
	dl_ctx_unlock(ctx);
	mxfs_pal_log(MXFS_LOG_WARN,
		     "mxfs: P-BOOT-VICTIM-FROZEN slot=%d node=%u inc=%llu "
		     "key=0x%llx gen=%u -- victim identity frozen from its own "
		     "published identity block (the sealed manifest after a total "
		     "outage, or the record found at admission), not from a "
		     "monitor death snapshot",
		     slot, node, (unsigned long long)victim_epoch,
		     (unsigned long long)pr_key, key_gen);
	mxfs_disklock_mark_recovery_pending(ctx, slot, node, victim_epoch);
}

bool mxfs_disklock_recovery_is_pending(struct mxfs_disklock_ctx *ctx, int slot)
{
	if (!ctx || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS)
		return false;
	return ctx->recovery_pending[slot];
}

/*
 * COMPARE-and-clear.  The pending marker is a promise about ONE
 * incarnation.  An unconditional clear lets the completion of victim A retire
 * a marker that has since been re-armed for victim B on the same slot — B's
 * slice is then never replayed and nothing records that it was owed.  The
 * window is real: A's recovery runs for seconds (fence + replay + purge +
 * flush), and the slot becomes claimable the moment A's sector is zeroed.
 */
int mxfs_disklock_clear_recovery_pending(struct mxfs_disklock_ctx *ctx,
					 int slot, mxfs_node_id_t node,
					 mxfs_epoch_t victim_epoch)
{
	mxfs_node_id_t hadn;
	mxfs_epoch_t hade;
	int rc;

	if (!ctx || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS)
		return -EINVAL;

	dl_ctx_lock(ctx);
	hadn = ctx->pending_node[slot];
	hade = ctx->pending_epoch[slot];
	if (!ctx->recovery_pending[slot]) {
		rc = -ENOENT;
	} else if (hadn != node) {
		rc = -ESTALE;
	} else if (inc_valid(victim_epoch) && inc_valid(hade) &&
		   !inc_eq(hade, victim_epoch)) {
		/*
		 * Same node, different incarnation: the marker was re-armed for a
		 * SUCCESSOR while our recovery ran.  Leave it — the successor's slice
		 * still owes a replay.
		 */
		rc = -ESTALE;
	} else {
		ctx->recovery_pending[slot] = false;
		/* the descriptor is gone with the pending marker — re-arm
		 * the item-8 corrupt-outcome alert for the slot's next occupant. */
		ctx->outcome_badcrc_alerted[slot] = false;
		/*
		 * TCP-DEATH-HAZARD H2: the death snapshot of exactly this tuple has
		 * served its recovery.  Mark it retired so a later incarnation's TCP
		 * death may re-key it (mxfs_disklock_freeze_victim_tcp); without this
		 * the slot's first death left the snapshot naming that victim for
		 * good, every later TCP death in the slot froze nothing, and it fell
		 * back to the bare fence.  The snapshot itself stays: every reader
		 * keys it by the exact (node, incarnation), so it can serve nothing
		 * but that tuple.
		 */
		if (ctx->pending_key_node[slot] == hadn &&
		    (!inc_valid(hade) || inc_eq(ctx->pending_key_epoch[slot], hade)))
			ctx->pending_key_retired[slot] = true;
		rc = 0;
	}
	dl_ctx_unlock(ctx);

	if (rc == -ESTALE)
		mxfs_pal_log(MXFS_LOG_WARN,
			     "mxfs: P237-PENDING-REARMED slot=%d -- completion for "
			     "node=%u inc=%llu did NOT clear the marker, which now "
			     "names node=%u inc=%llu; that recovery is still owed",
			     slot, node, (unsigned long long)victim_epoch,
			     hadn, (unsigned long long)hade);
	return rc;
}

mxfs_node_id_t mxfs_disklock_pending_node(struct mxfs_disklock_ctx *ctx,
					  int slot)
{
	if (!ctx || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS)
		return 0;
	return ctx->pending_node[slot];
}

int mxfs_disklock_recovery_pending_iter(struct mxfs_disklock_ctx *ctx,
					int prev, mxfs_node_id_t *node)
{
	int slot;

	if (!ctx)
		return -1;
	for (slot = prev + 1; slot < MXFS_DISKLOCK_HB_SLOTS; slot++) {
		if (ctx->recovery_pending[slot]) {
			if (node)
				*node = ctx->pending_node[slot];
			return slot;
		}
	}
	return -1;
}

mxfs_epoch_t mxfs_disklock_pending_epoch(struct mxfs_disklock_ctx *ctx,
					 int slot)
{
	if (!ctx || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS)
		return 0;
	return ctx->pending_epoch[slot];
}

/*  a peer's recovery hint: wake the monitor -- see disklock.h. */
void mxfs_disklock_recov_hint(struct mxfs_disklock_ctx *ctx, uint32_t slot,
			      mxfs_node_id_t victim, uint64_t victim_inc,
			      uint32_t phase)
{
	uint64_t now;
	bool ours;

	if (!ctx || slot >= MXFS_DISKLOCK_HB_SLOTS || (int)slot == ctx->local_slot ||
	    !victim || !victim_inc || !ctx->shutdown_lock || !ctx->shutdown_cond)
		return;
	/* only for an incarnation this node tracks in that slot: its pending
	 * recovery, or the one its monitor last saw there */
	ours = (READ_ONCE(ctx->recovery_pending[slot]) &&
		READ_ONCE(ctx->pending_node[slot]) == victim &&
		inc_eq(READ_ONCE(ctx->pending_epoch[slot]), victim_inc)) ||
	       inc_eq(READ_ONCE(ctx->node_track[slot].last_epoch), victim_inc);
	if (!ours)
		return;
	now = mxfs_pal_time_ms();
	mxfs_pal_mutex_lock(ctx->shutdown_lock);
	if (now - ctx->hint_wake_ms < 250) {
		mxfs_pal_mutex_unlock(ctx->shutdown_lock);
		return;
	}
	ctx->hint_wake_ms = now;
	ctx->hint_wakes++;
	mxfs_pal_cond_signal(ctx->shutdown_cond);
	mxfs_pal_mutex_unlock(ctx->shutdown_lock);
	mxfs_pal_log(MXFS_LOG_INFO,
		     "mxfs: P-RECOV-HINT-RX slot=%u victim=%u inc=%llu phase=%u "
		     "wakes=%llu -- a peer's recovery milestone is durable; the "
		     "monitor reads the slot now (scheduling only)",
		     slot, victim, (unsigned long long)victim_inc, phase,
		     (unsigned long long)ctx->hint_wakes);
}

/* ── DURABLE RECOVERY DESCRIPTOR — the milestone state machine ── */

/*
 * Replace a heartbeat sector by compare-and-write from the EXACT image the
 * caller observed, and make the result durable before returning.
 *
 * Durability is not optional here: the whole point of the FENCED milestone is
 * that it is on the platter before the first CAW purge destroys the evidence
 * a successor would need (design review rule 1).  On a transport without CAW the write
 * is FUA'd and confirmed by a cache-piercing read-back of the descriptor we
 * just wrote — the same discipline claim_slot_noncaw and guard_slot use.
 *
 * A lost race is reported as -EAGAIN and NEVER retried here: the caller must
 * re-read and re-decide, because the sector may now be owned by a successor
 * that has already advanced past our stage.
 */
static int recov_cas_durable(struct mxfs_disklock_ctx *ctx, int slot,
			     const struct mxfs_disklock_heartbeat *expect,
			     const struct mxfs_disklock_heartbeat *want)
{
	uint64_t off;
	int rc;

	off = ctx->base_offset + (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;

	/*
	 * BEAT-SPLIT-2 (C2a): under the beat split the compare-and-write is
	 * issued without ctx->lock.  lapq_ewf1 lap 2 named this hold among the
	 * ~5 s holders.  The lock covered nothing but the command: expect and
	 * want are the caller's, no context field is read for it, and the target
	 * executes the compare-and-write atomically, so a local writer of the same
	 * sector running at the same time makes one of the two miscompare, which
	 * is the -EAGAIN every caller already handles for a peer's write (the lock
	 * never excluded those).  Only the no-CAW log flag is context state; it is
	 * set under the lock as before.
	 */
	if (READ_ONCE(ctx->beat_split)) {
		uint64_t t0 = mxfs_pal_time_ms();

		rc = hb_caw(ctx, HB_CAW_OP_MILESTONE, "recovery-milestone", off,
			    expect, want);
		dl_read_nolock_note(ctx, t0, __func__, __LINE__);
		if (rc == -EOPNOTSUPP) {
			dl_ctx_lock(ctx);
			hb_cas_nocaw_locked(ctx, (uint32_t)slot,
					    "recovery-milestone");
			dl_ctx_unlock(ctx);
		}
	} else {
		dl_ctx_lock(ctx);
		rc = hb_caw(ctx, HB_CAW_OP_MILESTONE, "recovery-milestone", off,
			    expect, want);
		if (rc == -EOPNOTSUPP)
			/* (0.60.0, D7 companion): the FUA-write + read-back
			 * stand-in (0.11.x-0.59.3) could land a milestone over a
			 * successor that had already advanced the descriptor;
			 * the recovery stays at its current stage (fail closed)
			 * and the caller re-decides. */
			hb_cas_nocaw_locked(ctx, (uint32_t)slot,
					    "recovery-milestone");
		dl_ctx_unlock(ctx);
	}

	if (rc == 0)
		rc = mxfs_pal_bdev_flush(ctx->dev);
	return rc;
}

/* Stamp `d` into `want` and seal it against the record's (victim) identity. */
static void recov_desc_seal(struct mxfs_disklock_heartbeat *want)
{
	want->recov.desc.crc32c = recov_desc_crc(want->fs_gen, want->node_id,
						 want->epoch, &want->recov.desc);
}

/*
 * the manifest pointer record gets the SAME identity binding as the
 * descriptor and the outcome — crc32c over its own bytes folded with the
 * sector's {fs_gen, node_id, epoch} — so a pointer spliced next to a
 * different victim's header never validates.
 */
static uint32_t recov_mptr_crc(uint32_t fs_gen, mxfs_node_id_t node_id,
			       mxfs_epoch_t epoch,
			       const struct mxfs_recov_manifest_ptr *mp)
{
	struct {
		uint32_t fs_gen;
		uint32_t node_id;
		uint64_t epoch;
	} __attribute__((packed)) id;
	uint32_t crc;

	id.fs_gen  = fs_gen;
	id.node_id = (uint32_t)node_id;
	id.epoch   = (uint64_t)epoch;
	crc = mxfs_pal_crc32c(~0U, mp,
			      offsetof(struct mxfs_recov_manifest_ptr, crc32c));
	crc = mxfs_pal_crc32c(crc, &mp->writer_epoch, sizeof(mp->writer_epoch));
	return mxfs_pal_crc32c(crc, &id, sizeof(id));
}

/* The STRICT manifest-pointer reader: RECOVERY_GUARD record, our magic, a
 * version we speak, crc valid against the record's victim identity.  A
 * descriptor from a build that never wrote a pointer presents zeroes here
 * and reads as "no pointer", never as garbage. */
static const struct mxfs_recov_manifest_ptr *
recov_mptr_of(const struct mxfs_disklock_heartbeat *hb)
{
	const struct mxfs_recov_manifest_ptr *mp = &hb->recov.mptr;

	if (!recov_desc_present(hb))
		return NULL;
	if (mp->magic != MXFS_RECOV_MPTR_MAGIC ||
	    mp->version != MXFS_RECOV_MPTR_VERSION)
		return NULL;
	if (mp->crc32c != recov_mptr_crc(hb->fs_gen, hb->node_id, hb->epoch, mp))
		return NULL;
	return mp;
}

static void recov_mptr_seal(struct mxfs_disklock_heartbeat *want)
{
	want->recov.mptr.crc32c = recov_mptr_crc(want->fs_gen, want->node_id,
						 want->epoch, &want->recov.mptr);
}

/* crc32c over the manifest header's sealed fields (bytes 0..83). */
static uint32_t rman_hdr_crc(const struct mxfs_rman_hdr *h)
{
	return mxfs_pal_crc32c(~0U, h, offsetof(struct mxfs_rman_hdr, hdr_crc32c));
}

static uint64_t rman_slot_off(const struct mxfs_disklock_ctx *ctx, int slot)
{
	return ctx->rman_offset + (uint64_t)slot * MXFS_RMAN_SLOT_BYTES;
}

/* Monotonic owner liveness stamp: never equal to, never behind, the previous
 * one — survivors detect abandonment by ABSENCE OF CHANGE, so a clock that
 * stalls or steps backwards must not be mistaken for a live owner. */
static uint64_t recov_stamp_after(uint64_t prev)
{
	uint64_t now = mxfs_pal_time_ms();

	return now > prev ? now : prev + 1;
}

/*
 * (design-consult ruling item 7) — the authorization tuple.
 *
 * recov_auth_issue() hands the caller the identity of the recovery it now owns;
 * recov_auth_holds() is the check every stage-changing op runs against the
 * sector it just read.  The owner_term member is what closes the ABA hole:
 * {owner_node, owner_epoch} alone repeat exactly when A is taken over by B and
 * then takes it back within the same session, so a slow A worker holding a
 * pre-B auth would otherwise pass and resume writing under B's (or its own
 * newer) authority.
 *
 * A NULL auth is accepted only where the caller has no prior claim to check —
 * it degrades to the earlier owner-identity test and is never used by the
 * coordinator.
 */
static void recov_auth_issue(struct mxfs_recov_auth *auth,
			     const struct mxfs_recov_desc *d)
{
	if (!auth)
		return;
	auth->victim_node  = d->victim_node;
	auth->victim_epoch = d->victim_epoch;
	auth->recovery_gen = d->recovery_gen;
	auth->owner_term   = d->owner_term;
	auth->victim_slot  = d->victim_slot;
	auth->stage        = d->stage;
}

static bool recov_auth_holds(const struct mxfs_disklock_ctx *ctx,
			     const struct mxfs_recov_desc *d,
			     const struct mxfs_recov_auth *auth)
{
	if (d->owner_node != ctx->local_node ||
	    !inc_eq(d->owner_epoch, ctx->epoch))
		return false;
	if (!auth)
		return true;
	/*
	 * every field below is a TOKEN field — recov_auth_issue copied it
	 * verbatim out of this descriptor — so the test is exact encoded equality,
	 * not an incarnation proof (see recov_tok_eq()).  victim_slot is compared
	 * because the issuer has always copied it and nothing ever checked it: a
	 * stale auth could otherwise pass against a DIFFERENT slot's descriptor
	 * that happened to share victim node, generation and term.  That hazard is
	 * not zero-specific — it applied to nonzero incarnations too.
	 */
	return d->victim_slot  == auth->victim_slot &&
	       d->victim_node  == auth->victim_node &&
	       recov_tok_eq(d->victim_epoch, auth->victim_epoch) &&
	       d->recovery_gen == auth->recovery_gen &&
	       d->owner_term   == auth->owner_term;
}

int mxfs_disklock_recovery_begin(struct mxfs_disklock_ctx *ctx, int slot,
				 mxfs_node_id_t victim,
				 mxfs_epoch_t victim_epoch,
				 uint16_t slice_idx, uint16_t slice_count,
				 uint32_t flags,
				 struct mxfs_recov_auth *out_auth)
{
	struct mxfs_disklock_heartbeat *cur, *want;
	const struct mxfs_recov_desc *d;
	uint64_t off;
	int rc;

	if (!ctx || !ctx->dev || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS ||
	    !victim)
		return -EINVAL;

	/*
	 * ── THIS FUNCTION IS OUT OF THE LIVE RECOVERY PATH ───────────
	 *
	 * It creates a descriptor that reaches MXFS_RECOV_STAGE_FENCED directly,
	 * with fence_kind = MXFS_FENCE_KIND_NONE and no certificate.  That is
	 * exactly the state every gate in this file refuses, and until it
	 * was the ONLY descriptor the cluster ever published — which is why
	 * D-FENCED-STAGE-WITHOUT-PROVEN-EXCLUSION survived the /75/76
	 * campaign: the certificate was designed, given a wire format and a
	 * proto_gen bump, and then never invoked (0 callers).
	 *
	 * FENCED is now reached only through fence_intent() -> the PREEMPT AND
	 * ABORT -> fence_certify(), and the execution lease only through
	 * recovery_claim / recovery_takeover.  design-consult ruling (design-consult,,
	 * correction 3): "recovery_begin() must leave the live recovery path — do
	 * not retain it as a fallback.  Once certified descriptors exist its
	 * -EBUSY behaviour is incompatible, and its direct production of
	 * FENCED/NONE violates the protocol."
	 *
	 * The refusal is here, at the entry, rather than left to code review: a
	 * function that can mint an uncertified fence record is one edit away from
	 * reintroducing the defect, and a loud -EPROTO at the call is far cheaper
	 * to diagnose than a slice replayed against a live writer.
	 */
	mxfs_pal_log(MXFS_LOG_ERR,
	    "disklock: P238-RECOV-BEGIN-RETIRED slot=%d victim=%u -- "
	    "recovery_begin() is retired: it mints a FENCED descriptor with NO "
	    "fence certificate, which every replay gate must refuse.  Use "
	    "fence_intent + PREEMPT AND ABORT + fence_certify to reach FENCED, "
	    "then recovery_claim/recovery_takeover for the execution lease",
	    slot, victim);
	return -EPROTO;

	cur = mxfs_pal_alloc(sizeof(*cur));
	want = mxfs_pal_alloc(sizeof(*want));
	if (!cur || !want) {
		mxfs_pal_free(cur);
		mxfs_pal_free(want);
		return -ENOMEM;
	}
	off = ctx->base_offset + (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;

	DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read_prio(ctx->dev, off, cur,
							 sizeof(*cur)));
	if (rc < 0)
		goto out;

	if (recov_desc_present(cur)) {
		d = recov_desc_of(cur);
		if (!d) {
			mxfs_pal_log(MXFS_LOG_ERR,
			    "disklock: P234-RECOV-UNREADABLE slot=%d victim=%u -- the slot "
			    "carries a recovery descriptor this build cannot validate "
			    "(torn, or a newer protocol generation); refusing to touch it",
			    slot, victim);
			rc = -EPROTO;
			goto out;
		}
		if (d->victim_node != victim) {
			rc = -ESTALE;
			goto out;
		}
		if (d->owner_node == ctx->local_node &&
		    inc_eq(d->owner_epoch, ctx->epoch)) {
			recov_auth_issue(out_auth, d);
			rc = 0;             /* already ours — resume from d->stage */
			goto out;
		}
		mxfs_pal_log(MXFS_LOG_WARN,
		    "disklock: P234-RECOV-OWNED slot=%d victim=%u owner=%u gen=%llu "
		    "stage=%u -- another survivor owns this recovery; not publishing",
		    slot, victim, d->owner_node,
		    (unsigned long long)d->recovery_gen, d->stage);
		rc = -EBUSY;
		goto out;
	}

	if (cur->magic != MXFS_DISKLOCK_MAGIC) {
		/* Zeroed sector: the recovery was already published by someone. */
		rc = -ENOENT;
		goto out;
	}
	if ((cur->flags != MXFS_DISKLOCK_FLAG_ACTIVE &&
	     cur->flags != MXFS_DISKLOCK_FLAG_WITHDRAWN) ||
		cur->node_id != victim || hb_gen_foreign(ctx, cur)) {
		rc = -ESTALE;
		goto out;
	}
	/*
	 * ── SUPERSESSION, not "drift" ────────────────────────────────
	 *
	 * This used to warn and then adopt the sector's incarnation, publishing a
	 * recovery for whoever happened to occupy the slot.  With a constant-zero
	 * epoch the branch was unreachable; with real incarnations it is the
	 * common reboot case, and adopting means laying a RECOVERY_GUARD on a LIVE
	 * member — freezing its authority and, via the self-fence check in
	 * hb_cas_own_slot, forcing its filesystem down.
	 *
	 * A same-node, later, ACTIVE incarnation on this slot can only have got
	 * there through the claim pass-1 own-stamp reclaim, which matches on
	 * node_id alone.  That path sets slice_adopted = false, so the successor's
	 * own mount recovery replayed the ENTIRE slice — including every record we
	 * were about to replay.  The recovery is discharged; it is simply not ours
	 * to publish.
	 *
	 * Everything else fails closed.  Supersession requires ALL of: a valid
	 * feature block at the CURRENT proto_gen (a record we cannot fully
	 * interpret proves nothing), flags == ACTIVE (a WITHDRAWN successor is
	 * itself dead and owes its own replay — do not let its presence retire the
	 * predecessor's marker), both incarnations nonzero (zero is never a
	 * wildcard), and the two differing.  node_id, fs_gen and magic were
	 * already proven above.
	 */
	if (inc_valid(victim_epoch) && !inc_eq(cur->epoch, victim_epoch)) {
		int fst = hb_feature_state(cur);

		if (cur->flags == MXFS_DISKLOCK_FLAG_ACTIVE &&
		    fst == MXFS_HBFEAT_OK &&
		    inc_valid(cur->epoch)) {
			mxfs_pal_log(MXFS_LOG_WARN,
			    "disklock: P237-RECOV-SUPERSEDED slot=%d victim=%u "
			    "victim_inc=%llu slot_inc=%llu -- the victim itself reclaimed "
			    "this slot and its own mount recovery replayed the slice; "
			    "retiring our pending recovery instead of guarding a LIVE "
			    "member",
			    slot, victim, (unsigned long long)victim_epoch,
			    (unsigned long long)cur->epoch);
			rc = MXFS_RECOVERY_SUPERSEDED;
			goto out;
		}
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P237-RECOV-INC-MISMATCH slot=%d victim=%u "
		    "victim_inc=%llu slot_inc=%llu flags=0x%x featstate=%d -- the "
		    "slot no longer carries the incarnation we were asked to recover "
		    "and this is NOT a provable supersession; refusing to publish",
		    slot, victim, (unsigned long long)victim_epoch,
		    (unsigned long long)cur->epoch, cur->flags, fst);
		rc = -ESTALE;
		goto out;
	}
	if (!inc_valid(victim_epoch))
		mxfs_pal_log(MXFS_LOG_DEBUG,
		    "disklock: P237-RECOV-INC-UNOBSERVED slot=%d victim=%u "
		    "on-disk=%llu%s -- the caller never observed the victim's "
		    "incarnation; the descriptor carries the SECTOR's value "
		    "byte for byte (rule 2)%s",
		    slot, victim, (unsigned long long)cur->epoch,
		    inc_valid(cur->epoch) ? "" : " (ZERO)",
		    inc_valid(cur->epoch) ? "" :
		    " -- which is NOT an incarnation: no member at this proto_gen "
		    "writes a zero; a torn/spliced sector or a foreign writer "
		    "(D-MONITOR-INCARNATION-DOWNGRADE-TO-ZERO)");

	/*
	 * Rule 2: the victim's identity is NEVER overwritten.  Everything the
	 * victim wrote — node_id, fs_gen, epoch, its last timestamp, lock_count,
	 * the §7.C mepoch authority record and the version-gate feature block —
	 * is carried through byte for byte.  Only `flags` changes, and the
	 * previously-dead evict-ring bytes become the descriptor.
	 */
	*want = *cur;
	want->flags = MXFS_DISKLOCK_FLAG_RECOVERY_GUARD;
	memset(&want->recov, 0, sizeof(want->recov));
	want->recov.desc.magic          = MXFS_RECOV_DESC_MAGIC;
	want->recov.desc.version        = MXFS_RECOV_DESC_VERSION;
	want->recov.desc.stage          = MXFS_RECOV_STAGE_FENCED;
	want->recov.desc.victim_epoch   = cur->epoch;
	want->recov.desc.owner_epoch    = ctx->epoch;
	/*
	 * The recovery TRANSACTION identity (rule 6).  1, not a counter, and
	 * deliberately so: a descriptor is created at most once per victim
	 * incarnation (begin() refuses when one already exists, and the sector is
	 * only ever zeroed after GRANTS_RELEASED — after which the slot belongs to
	 * a future incarnation with a different victim_epoch).  So the transaction
	 * is named by {victim_node, victim_epoch, victim_slot, recovery_gen}, and
	 * this field exists to stay CONSTANT while owner_term moves.  Do NOT turn
	 * it back into a takeover counter — that is the ABA hole design review rejected.
	 */
	want->recov.desc.recovery_gen   = 1;
	want->recov.desc.owner_stamp_ms = recov_stamp_after(0);
	want->recov.desc.victim_node    = victim;
	want->recov.desc.owner_node     = ctx->local_node;
	want->recov.desc.victim_fs_gen  = cur->fs_gen;
	want->recov.desc.flags          = flags |
	    (cur->flags == MXFS_DISKLOCK_FLAG_WITHDRAWN ?
		 MXFS_RECOV_F_VICTIM_WITHDREW : 0) |
		(hb_victim_snlocal(cur) ? MXFS_RECOV_F_VICTIM_SNLOCAL : 0) |
		(hb_victim_adopted(cur) ? MXFS_RECOV_F_VICTIM_ADOPTED : 0);   /* */
	want->recov.desc.victim_slot    = (uint16_t)slot;
	recov_desc_set_owner_slot(ctx, &want->recov.desc);   /* */
	want->recov.desc.slice_idx      = slice_idx;
	want->recov.desc.slice_count    = slice_count;
	want->recov.desc.stage_seq      = 1;
	want->recov.desc.owner_term     = 1;
	recov_desc_seal(want);

	rc = recov_cas_durable(ctx, slot, cur, want);
	if (rc == 0) {
		recov_auth_issue(out_auth, &want->recov.desc);
		mxfs_pal_log(MXFS_LOG_WARN,
		    "disklock: P234-RECOV-FENCED slot=%d victim=%u epoch=%llu "
		    "slice=%u/%u owner=%u gen=%llu term=1 -- durable recovery "
		    "descriptor laid down; the victim's authority is now FROZEN "
		    "until GRANTS_RELEASED",
		    slot, victim, (unsigned long long)cur->epoch,
		    slice_idx, slice_count, ctx->local_node,
		    (unsigned long long)want->recov.desc.recovery_gen);
	} else
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P234-RECOV-BEGIN-FAIL slot=%d victim=%u rc=%d -- no "
		    "fence record; nothing may be purged or published",
		    slot, victim, rc);
out:
	mxfs_pal_free(cur);
	mxfs_pal_free(want);
	return rc;
}

/*
 * 0.85.0: the milestone advance, shared by the generic entry point and the
 * IMAGES_REPLAYED+census entry point.  `rec` / `census_zero` are consulted
 * only for stage == IMAGES_REPLAYED: the record (OPEN case) or the
 * CENSUS_ZERO flag rides in the same compare-and-write as the milestone, so
 * a descriptor can never be at IMAGES_REPLAYED with its census undecided.
 */
static int recov_advance_impl(struct mxfs_disklock_ctx *ctx, int slot,
			      unsigned int stage,
			      const struct mxfs_recov_auth *auth,
			      const struct mxfs_recov_obl *rec,
			      bool census_zero)
{
	struct mxfs_disklock_heartbeat *cur, *want;
	const struct mxfs_recov_desc *d;
	uint64_t off;
	int rc;

	if (!ctx || !ctx->dev || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS ||
	    stage == MXFS_RECOV_STAGE_NONE || stage > MXFS_RECOV_STAGE_MAX)
		return -EINVAL;
	if ((rec || census_zero) && stage != MXFS_RECOV_STAGE_IMAGES_REPLAYED)
		return -EINVAL;
	if (rec && (rec->flags & (MXFS_RECOV_OBL_F_TERMINAL |
				  MXFS_RECOV_OBL_F_DONE)))
		return -EINVAL;

	cur = mxfs_pal_alloc(sizeof(*cur));
	want = mxfs_pal_alloc(sizeof(*want));
	if (!cur || !want) {
		mxfs_pal_free(cur);
		mxfs_pal_free(want);
		return -ENOMEM;
	}
	off = ctx->base_offset + (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;

	DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read_prio(ctx->dev, off, cur,
							 sizeof(*cur)));
	if (rc < 0)
		goto out;

	d = recov_desc_of(cur);
	if (!d) {
		rc = recov_desc_present(cur) ? -EPROTO : -ESTALE;
		goto out;
	}
	/*
	 * the milestone ladder starts at FENCED, and the ONLY way to
	 * reach FENCED is fence_certify().  Without this, a caller holding no
	 * auth (NULL degrades to the owner-identity test) could advance its own
	 * FENCING intent straight to FENCED — manufacturing a "fence" with
	 * fence_kind still NONE.  The gate would catch it, but the state machine
	 * must not be able to produce the lie in the first place.
	 */
	if (d->stage < MXFS_RECOV_STAGE_FENCED ||
	    stage <= MXFS_RECOV_STAGE_FENCED) {
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P236-RECOV-ADVANCE-PREFENCE slot=%d victim=%u %u->%u -- "
		    "the milestone ladder begins at a CERTIFIED FENCED descriptor; "
		    "only mxfs_disklock_recovery_fence_certify() may reach it",
		    slot, d->victim_node, d->stage, stage);
		rc = -EPERM;
		goto out;
	}
	/* (design review item 15): the manifest pointer is part of the
	 * certificate at EVERY stage >= FENCED; a milestone may not advance
	 * over a descriptor that lost it. */
	if (!recov_mptr_of(cur)) {
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P-RMAN-ADVANCE-NOPTR slot=%d victim=%u %u->%u -- the "
		    "certified descriptor carries no valid fence-time manifest "
		    "pointer; refusing to advance",
		    slot, d->victim_node, d->stage, stage);
		rc = -EPERM;
		goto out;
	}
	if (!recov_auth_holds(ctx, d, auth)) {
		/*
		 * — say WHICH test failed, and never assert a takeover we did
		 * not observe.  The old wording claimed "we were taken over" for every
		 * failure and printed only the owner tuple as its evidence; when the
		 * token comparison was what failed, that produced two IDENTICAL tuples
		 * offered as proof of a takeover, and cost a full rig investigation to
		 * see through.  An owner mismatch IS a takeover; a token mismatch is a
		 * stale/foreign auth; both mean the same thing for publication, and
		 * neither may be guessed at in the log.
		 */
		bool owner_ok = (d->owner_node == ctx->local_node) &&
				inc_eq(d->owner_epoch, ctx->epoch);

		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P234-RECOV-NOTOURS slot=%d victim=%u stage->%u kind=%s "
		    "-- descriptor owner=%u/%llu gen=%llu term=%u vslot=%u vnode=%u "
		    "vepoch=%llu; we are %u/%llu holding auth gen=%llu term=%u "
		    "vslot=%u vnode=%u vepoch=%llu.  NOTHING we did may be published",
		    slot, d->victim_node, stage,
		    owner_ok ? "TOKEN-MISMATCH (stale or foreign auth)"
			     : "TAKEOVER (descriptor owner is not us)",
			d->owner_node, (unsigned long long)d->owner_epoch,
			(unsigned long long)d->recovery_gen, d->owner_term,
			d->victim_slot, d->victim_node,
			(unsigned long long)d->victim_epoch,
			ctx->local_node, (unsigned long long)ctx->epoch,
			auth ? (unsigned long long)auth->recovery_gen : 0ULL,
			auth ? auth->owner_term : 0u,
			auth ? auth->victim_slot : 0u,
			auth ? auth->victim_node : 0u,
			auth ? (unsigned long long)auth->victim_epoch : 0ULL);
		rc = -EBUSY;
		goto out;
	}
	if (d->flags & MXFS_RECOV_F_QUARANTINED) {
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P234-RECOV-QUARANTINED slot=%d victim=%u -- this slice "
		    "carries an obligation this build cannot discharge; the milestone "
		    "state machine is terminal here and the slot never becomes "
		    "consumable without operator action",
		    slot, d->victim_node);
		rc = -EPERM;
		goto out;
	}
	/*
	 * (item 5 increment 2, ruling STOP-SHIP 2 and 4): the
	 * obligation gates.  OBLIGATIONS_DONE is the authorization boundary of
	 * real completion; this build has no completion-proof API, so the
	 * generic advance can NEVER reach it (a later increment adds the proof-
	 * carrying entry point).  GRANTS_RELEASED — the purge milestone — is
	 * refused while a valid NON-terminal record still names open
	 * obligations, and refused outright over record bytes that fail to
	 * validate: an unreadable record is never "no obligations".
	 */
	if (stage == MXFS_RECOV_STAGE_OBLIGATIONS_DONE) {
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P234-RECOV-OBLIGATIONS-NOPROOF slot=%d victim=%u %u->%u "
		    "-- OBLIGATIONS_DONE needs durable completion evidence and this "
		    "build carries no completion; refusing",
		    slot, d->victim_node, d->stage, stage);
		rc = -EPERM;
		goto out;
	}
	if (stage >= MXFS_RECOV_STAGE_GRANTS_RELEASED &&
	    d->stage < MXFS_RECOV_STAGE_OBLIGATIONS_DONE) {
		const struct mxfs_recov_obl *ob = recov_obl_of(cur);

		if (!ob && recov_obl_present(cur)) {
			mxfs_pal_log(MXFS_LOG_ERR,
			    "disklock: P234-RECOV-OBL-CORRUPT slot=%d victim=%u %u->%u -- "
			    "the obligation record does not validate; the purge "
			    "milestone is refused (fail closed)",
			    slot, d->victim_node, d->stage, stage);
			rc = -EPROTO;
			goto out;
		}
		if (ob && ob->count && !(ob->flags & MXFS_RECOV_OBL_F_TERMINAL)) {
			mxfs_pal_log(MXFS_LOG_ERR,
			    "disklock: P234-RECOV-OBLIGATIONS-OPEN slot=%d victim=%u "
			    "%u->%u count=%u ag_mask=0x%llx seq=%u -- the victim's "
			    "obligations are not completed; the purge milestone is "
			    "refused",
			    slot, d->victim_node, d->stage, stage, ob->count,
			    (unsigned long long)ob->obl_ag_mask, ob->pub_seq);
			rc = -EPERM;
			goto out;
		}
		/*
		 * 0.85.0: neither a record nor the CENSUS_ZERO discriminator — the
		 * census of this descriptor was never decided (an IMAGES_REPLAYED
		 * written by a path that carried no verdict).  "No record" is never
		 * "no obligations": refuse the purge milestone, fail closed.
		 */
		if (!ob && !recov_obl_present(cur) &&
		    !(d->flags & MXFS_RECOV_F_CENSUS_ZERO)) {
			mxfs_pal_log(MXFS_LOG_ERR,
			    "disklock: P234-RECOV-OBL-UNDECIDED slot=%d victim=%u %u->%u "
			    "-- the descriptor carries neither an obligation record nor "
			    "the zero-census flag; its census was never decided, so the "
			    "purge milestone is refused (fail closed)",
			    slot, d->victim_node, d->stage, stage);
			rc = -EPERM;
			goto out;
		}
	}
	if (stage <= d->stage) {
		rc = 0;                 /* monotonic: already at or past this stage */
		goto out;
	}
	/*
	 * 0.85.0: the census verdict rides in the IMAGES_REPLAYED CAS.  A fresh
	 * advance to that stage must decide it; a record already in the sector
	 * below IMAGES_REPLAYED can only be terminal evidence, which the
	 * QUARANTINED gate above already refused — anything else is a protocol
	 * error, never silently overwritten.
	 */
	if (stage == MXFS_RECOV_STAGE_IMAGES_REPLAYED) {
		if (!rec && !census_zero) {
			mxfs_pal_log(MXFS_LOG_ERR,
			    "disklock: P234-RECOV-REPLAYED-NOCENSUS slot=%d victim=%u -- "
			    "IMAGES_REPLAYED requested without a census verdict; refusing "
			    "(the caller must use the census-carrying entry point)",
			    slot, d->victim_node);
			rc = -EINVAL;
			goto out;
		}
		if (recov_obl_of(cur)) {
			mxfs_pal_log(MXFS_LOG_ERR,
			    "disklock: P234-RECOV-REPLAYED-RECORD-EXISTS slot=%d victim=%u "
			    "-- the sector already carries a valid obligation record below "
			    "IMAGES_REPLAYED; refusing to overwrite it",
			    slot, d->victim_node);
			rc = -EEXIST;
			goto out;
		}
	}

	*want = *cur;
	want->recov.desc.stage          = (uint16_t)stage;
	want->recov.desc.stage_seq      = d->stage_seq + 1;
	want->recov.desc.owner_stamp_ms = recov_stamp_after(d->owner_stamp_ms);
	if (stage == MXFS_RECOV_STAGE_IMAGES_REPLAYED) {
		if (rec) {
			want->recov.obl = *rec;
			want->recov.obl.crc32c = mxfs_recov_obl_rec_crc(want->fs_gen,
									want->node_id,
									want->epoch,
									&want->recov.obl);
		} else {
			/* the flag IS the verdict; stale bytes from a prior life of
			 * this sector must not read as a corrupt record later */
			memset(&want->recov.obl, 0, sizeof(want->recov.obl));
			want->recov.desc.flags |= MXFS_RECOV_F_CENSUS_ZERO;
		}
	}
	recov_desc_seal(want);

	rc = recov_cas_durable(ctx, slot, cur, want);
	if (rc == 0)
		mxfs_pal_log(MXFS_LOG_DEBUG,
		    "disklock: P234-RECOV-STAGE slot=%d victim=%u %u->%u seq=%llu%s",
		    slot, d->victim_node, d->stage, stage,
		    (unsigned long long)want->recov.desc.stage_seq,
		    stage != MXFS_RECOV_STAGE_IMAGES_REPLAYED ? "" :
		    rec ? " (OPEN obligation record published)" : " (census zero)");
	else
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P234-RECOV-STAGE-FAIL slot=%d victim=%u %u->%u rc=%d -- "
		    "the milestone is NOT durable; the caller must not act as if it is",
		    slot, d->victim_node, d->stage, stage, rc);
out:
	mxfs_pal_free(cur);
	mxfs_pal_free(want);
	return rc;
}

int mxfs_disklock_recovery_advance(struct mxfs_disklock_ctx *ctx, int slot,
				   unsigned int stage,
				   const struct mxfs_recov_auth *auth)
{
	return recov_advance_impl(ctx, slot, stage, auth, NULL, false);
}

int mxfs_disklock_recovery_advance_obl(struct mxfs_disklock_ctx *ctx, int slot,
				       const struct mxfs_recov_auth *auth,
				       const struct mxfs_recov_obl *rec)
{
	if (rec && rec->count == 0)
		rec = NULL;             /* an empty record IS the zero census */
	return recov_advance_impl(ctx, slot, MXFS_RECOV_STAGE_IMAGES_REPLAYED,
				  auth, rec, rec == NULL);
}

/*
 * (D-CAW-LADDER-RETRY-AFTER-THE-PURGE-READS-ITS-OWN-PURGE-AS-AUTHORITY-MUTATED)
 * Make MXFS_RECOV_F_PURGE_AUTHORIZED durable on our own descriptor, after the
 * ladder's manifest check passed and before its first clear of the dead slot's
 * CAW bits.  Only the owner may write it, only at IMAGES_REPLAYED, and never
 * over a valid OPEN obligation record or a quarantined descriptor.  A failure
 * leaves the purge unauthorized for this pass: the caller must not purge.  The
 * bit may still have reached the sector (the compare-and-write landed and its
 * flush failed); the next pass reads it and flushes before it purges.
 */
int mxfs_disklock_recovery_purge_authorize(struct mxfs_disklock_ctx *ctx, int slot,
					   const struct mxfs_recov_auth *auth)
{
	struct mxfs_disklock_heartbeat *cur, *want;
	const struct mxfs_recov_desc *d;
	const struct mxfs_recov_obl *ob;
	uint64_t off;
	int rc;

	if (!ctx || !ctx->dev || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS || !auth)
		return -EINVAL;

	cur = mxfs_pal_alloc(sizeof(*cur));
	want = mxfs_pal_alloc(sizeof(*want));
	if (!cur || !want) {
		mxfs_pal_free(cur);
		mxfs_pal_free(want);
		return -ENOMEM;
	}
	off = ctx->base_offset + (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;

	DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read_prio(ctx->dev, off, cur,
							 sizeof(*cur)));
	if (rc < 0)
		goto out;

	d = recov_desc_of(cur);
	if (!d) {
		rc = recov_desc_present(cur) ? -EPROTO : -ESTALE;
		goto out;
	}
	if (!recov_auth_holds(ctx, d, auth)) {
		rc = -EBUSY;            /* not ours: never authorize another's purge */
		goto out;
	}
	if (d->flags & MXFS_RECOV_F_QUARANTINED) {
		rc = -EPERM;
		goto out;
	}
	if (d->stage != MXFS_RECOV_STAGE_IMAGES_REPLAYED) {
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P-RMAN-PURGE-AUTH-STAGE slot=%d victim=%u stage=%u -- the "
		    "purge authorization belongs to IMAGES_REPLAYED; refusing",
		    slot, d->victim_node, d->stage);
		rc = -EPROTO;
		goto out;
	}
	ob = recov_obl_of(cur);
	if (ob && mxfs_recov_obl_is_open(ob)) {
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P-RMAN-PURGE-AUTH-OPEN slot=%d victim=%u count=%u seq=%u -- "
		    "an OPEN obligation case authorizes its purge by its own record; "
		    "refusing to mark it",
		    slot, d->victim_node, ob->count, ob->pub_seq);
		rc = -EPROTO;
		goto out;
	}
	if (d->flags & MXFS_RECOV_F_PURGE_AUTHORIZED) {
		rc = 0;                 /* already on the sector: idempotent, no write */
		goto out;
	}

	*want = *cur;
	want->recov.desc.flags          = d->flags | MXFS_RECOV_F_PURGE_AUTHORIZED;
	want->recov.desc.stage_seq      = d->stage_seq + 1;
	want->recov.desc.owner_stamp_ms = recov_stamp_after(d->owner_stamp_ms);
	recov_desc_seal(want);

	rc = recov_cas_durable(ctx, slot, cur, want);
	if (rc == 0)
		mxfs_pal_log(MXFS_LOG_WARN,
		    "disklock: P-RMAN-PURGE-AUTH slot=%d victim=%u seq=%llu -- the sealed "
		    "manifest matched the live table; the release of the victim's CAW "
		    "authority is authorized on the platter before its first clear",
		    slot, d->victim_node,
		    (unsigned long long)want->recov.desc.stage_seq);
	else
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P-RMAN-PURGE-AUTH-FAIL slot=%d victim=%u rc=%d -- the purge "
		    "authorization is not proven durable; nothing is purged on this pass",
		    slot, d->victim_node, rc);
out:
	mxfs_pal_free(cur);
	mxfs_pal_free(want);
	return rc;
}

/*
 * fill `want`'s outcome region as a TERMINAL REFUSED record bound
 * to descriptor `d` and the record's victim identity.  Shared by the lease
 * holder's publish path and the leaseless legacy backfill so the two can
 * never diverge in what a terminal record carries.  Touches ONLY the
 * outcome region; the caller owns any descriptor-side change (flag, stamp,
 * seal).  Deterministic for fixed inputs — the backfill path depends on
 * that (racing backfillers write identical bytes).
 */
static void recov_outcome_fill(struct mxfs_disklock_heartbeat *want,
			       const struct mxfs_recov_desc *d,
			       uint16_t reason, uint16_t domain_kind,
			       uint64_t ag_mask, bool digest_valid,
			       uint64_t slice_digest, uint64_t publish_seq,
			       uint32_t refused, uint32_t malformed)
{
	struct mxfs_recov_outcome *oc = &want->recov.outcome;

	memset(oc, 0, sizeof(*oc));
	oc->magic           = MXFS_RECOV_OUTCOME_MAGIC;
	oc->version         = MXFS_RECOV_OUTCOME_VERSION;
	oc->outcome         = MXFS_RECOV_OUTCOME_TERMINAL_REFUSED;
	oc->reason          = reason;
	oc->domain_kind     = domain_kind;
	oc->victim_slot     = d->victim_slot;
	oc->owner_slot      = d->owner_slot;
	oc->victim_epoch    = d->victim_epoch;
	oc->owner_epoch     = d->owner_epoch;
	oc->recovery_gen    = d->recovery_gen;
	oc->ag_mask         = domain_kind == MXFS_RECOV_DOMAIN_AG_MASK ?
			      ag_mask : 0;
	/* Ruling item 5: a failed forensic reread must not gate the verdict.
	 * Publish with the DIGEST_VALID flag clear and the digest zeroed. */
	oc->flags           = digest_valid ?
			      MXFS_RECOV_OUTCOME_F_DIGEST_VALID : 0;
	oc->slice_digest    = digest_valid ? slice_digest : 0;
	oc->publish_seq     = publish_seq;
	oc->victim_node     = d->victim_node;
	oc->victim_fs_gen   = d->victim_fs_gen;
	oc->owner_node      = d->owner_node;
	oc->owner_term      = d->owner_term;
	oc->refused_items   = refused;
	oc->malformed_items = malformed;
	oc->crc32c = recov_outcome_crc(want->fs_gen, want->node_id,
				       want->epoch, oc);
}

/*
 * (ruling): durably publish TERMINAL REFUSED for the victim
 * this auth covers.  Contract in disklock.h.  Authority discipline is
 * recovery_advance's; the write is quarantine-flag + outcome record in one
 * CAS, with the stage deliberately untouched.
 */
static int recov_publish_refusal_body(struct mxfs_disklock_ctx *ctx,
				    int slot,
				    const struct mxfs_recov_auth *auth,
				    const struct mxfs_recov_refusal_info *info,
				    const struct mxfs_recov_obl *obl,
				    struct mxfs_recov_outcome *oc_out)
{
	struct mxfs_disklock_heartbeat *cur, *want;
	const struct mxfs_recov_desc *d;
	const struct mxfs_recov_outcome *old_oc;
	struct mxfs_recov_outcome *oc;
	uint64_t off;
	int rc;

	if (!ctx || !ctx->dev || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS ||
	    !info)
		return -EINVAL;
	/* a record published next to a terminal outcome is evidence
	 * only and MUST say so — an ordinary open-obligation record here would
	 * block the very refusal path it rides on (ruling STOP-SHIP 9). */
	if (obl && !(obl->flags & MXFS_RECOV_OBL_F_TERMINAL))
		return -EINVAL;
	/* ruling: LEGACY_INTENT is NOT a publishable reason here.  No
	 * recovery auth can ever exist over a QUARANTINED descriptor (the
	 * claim path's certificate evaluator refuses it before the owner-
	 * reacquire check), so the legacy backfill is leaseless by
	 * construction and goes through
	 * mxfs_disklock_recovery_backfill_legacy(), never this path. */
	if (info->reason != MXFS_RECOV_REFUSAL_POLICY_REFUSED_COMPLETE &&
	    info->reason != MXFS_RECOV_REFUSAL_PHYSICALLY_TORN &&
	    info->reason != MXFS_RECOV_REFUSAL_AUTHORITY_MUTATED &&
	    info->reason != MXFS_RECOV_REFUSAL_MANIFEST_INVALID &&
	    info->reason != MXFS_RECOV_REFUSAL_ASSEMBLY_DISCONTINUITY &&
	    info->reason != MXFS_RECOV_REFUSAL_DBG_INJECTED &&
	    info->reason != MXFS_RECOV_REFUSAL_INTENTS_UNDISCHARGED &&
	    info->reason != MXFS_RECOV_REFUSAL_OBLIGATION_UNRECONCILABLE)
		return -EINVAL;
	if (info->domain_kind != MXFS_RECOV_DOMAIN_FSWIDE &&
	    info->domain_kind != MXFS_RECOV_DOMAIN_AG_MASK)
		return -EINVAL;
	/* An empty AG mask quarantines nothing — that is not a refusal domain,
	 * it is a bug in the caller's collection pass.  Refuse it rather than
	 * publish a terminal record that enforces nothing. */
	if (info->domain_kind == MXFS_RECOV_DOMAIN_AG_MASK && info->ag_mask == 0)
		return -EINVAL;

	cur = mxfs_pal_alloc(sizeof(*cur));
	want = mxfs_pal_alloc(sizeof(*want));
	if (!cur || !want) {
		mxfs_pal_free(cur);
		mxfs_pal_free(want);
		return -ENOMEM;
	}
	off = ctx->base_offset + (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;

	DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read_prio(ctx->dev, off, cur,
							 sizeof(*cur)));
	if (rc < 0)
		goto out;

	d = recov_desc_of(cur);
	if (!d) {
		rc = recov_desc_present(cur) ? -EPROTO : -ESTALE;
		goto out;
	}
	if (!recov_auth_holds(ctx, d, auth)) {
		bool owner_ok = (d->owner_node == ctx->local_node) &&
				inc_eq(d->owner_epoch, ctx->epoch);

		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P234-RECOV-NOTOURS slot=%d victim=%u op=refusal "
		    "kind=%s -- descriptor owner=%u/%llu gen=%llu term=%u; we are "
		    "%u/%llu holding auth gen=%llu term=%u.  NOTHING we did may be "
		    "published",
		    slot, d->victim_node,
		    owner_ok ? "TOKEN-MISMATCH (stale or foreign auth)"
			     : "TAKEOVER (descriptor owner is not us)",
			d->owner_node, (unsigned long long)d->owner_epoch,
			(unsigned long long)d->recovery_gen, d->owner_term,
			ctx->local_node, (unsigned long long)ctx->epoch,
			auth ? (unsigned long long)auth->recovery_gen : 0ULL,
			auth ? auth->owner_term : 0u);
		rc = -EBUSY;
		goto out;
	}
	if (d->flags & MXFS_RECOV_F_QUARANTINED) {
		old_oc = recov_outcome_of(cur);
		if (old_oc &&
		    old_oc->outcome == MXFS_RECOV_OUTCOME_TERMINAL_REFUSED &&
		    old_oc->reason == info->reason &&
		    old_oc->domain_kind == info->domain_kind &&
		    old_oc->ag_mask == info->ag_mask) {
			/* Idempotent: this refusal already landed.  Hand back the
			 * CANONICAL record — the caller imports what the cluster reads,
			 * not its local draft (whose digest/seq may differ). */
			if (oc_out)
				*oc_out = *old_oc;
			rc = 0;
			goto out;
		}
		/* Quarantined by a DIFFERENT verdict (or corrupt/absent outcome
		 * bytes).  Terminal state never gets rewritten — the first
		 * durable verdict wins.  (The QUARANTINED-with-all-zero-outcome
		 * legacy shape is NOT publishable here either: no auth can exist
		 * over a quarantined descriptor, so that state is only reachable
		 * through the leaseless backfill API.) */
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P241-RECOV-TERMINAL-CONFLICT slot=%d victim=%u -- "
		    "descriptor already quarantined with %s; refusing to "
		    "overwrite a terminal verdict (ours: reason=%u domain=%u)",
		    slot, d->victim_node,
		    old_oc ? "a different outcome record" :
		    (recov_outcome_present(cur) ? "corrupt outcome bytes" :
						  "no outcome record"),
			info->reason, info->domain_kind);
		rc = -EPERM;
		goto out;
	}

	*want = *cur;
	want->recov.desc.flags         |= MXFS_RECOV_F_QUARANTINED;
	want->recov.desc.owner_stamp_ms = recov_stamp_after(d->owner_stamp_ms);
	recov_desc_seal(want);

	old_oc = recov_outcome_of(cur);
	recov_outcome_fill(want, d, info->reason, info->domain_kind,
			   info->ag_mask, info->digest_valid, info->slice_digest,
			   old_oc ? old_oc->publish_seq + 1 : 1,
			   info->refused, info->malformed);
	oc = &want->recov.outcome;
	/*
	 * the obligation record rides in the SAME CAS as the verdict,
	 * re-sealed against this very sector's identity (the writer sealed it
	 * against the sector it read; the victim is dead, so the identity is
	 * the same — but the seal is recomputed rather than trusted).
	 */
	if (obl) {
		want->recov.obl = *obl;
		want->recov.obl.crc32c = mxfs_recov_obl_rec_crc(want->fs_gen,
								want->node_id,
								want->epoch,
								&want->recov.obl);
	}

	rc = recov_cas_durable(ctx, slot, cur, want);
	if (rc == 0 && oc_out)
		*oc_out = *oc;
	if (rc == 0)
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P241-RECOV-TERMINAL slot=%d victim=%u/%llu -- slice "
		    "replay REFUSED (reason=%u domain=%u ag_mask=0x%llx refused=%u "
		    "malformed=%u digest=%llx dvalid=%d seq=%llu); victim domain "
		    "quarantined cluster-wide, slot frozen until operator action",
		    slot, d->victim_node, (unsigned long long)d->victim_epoch,
		    info->reason, info->domain_kind,
		    (unsigned long long)oc->ag_mask, info->refused, info->malformed,
		    (unsigned long long)oc->slice_digest, (int)info->digest_valid,
		    (unsigned long long)oc->publish_seq);
	else
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P241-RECOV-TERMINAL-FAIL slot=%d victim=%u rc=%d -- "
		    "the refusal is NOT durable; the caller must keep its retry "
		    "path armed and must not act as if it landed",
		    slot, d->victim_node, rc);
out:
	mxfs_pal_free(cur);
	mxfs_pal_free(want);
	return rc;
}

int mxfs_disklock_recovery_publish_refusal(struct mxfs_disklock_ctx *ctx,
				    int slot,
				    const struct mxfs_recov_auth *auth,
				    const struct mxfs_recov_refusal_info *info,
				    struct mxfs_recov_outcome *oc_out)
{
	return recov_publish_refusal_body(ctx, slot, auth, info, NULL, oc_out);
}

int mxfs_disklock_recovery_publish_refusal_obl(struct mxfs_disklock_ctx *ctx,
				    int slot,
				    const struct mxfs_recov_auth *auth,
				    const struct mxfs_recov_refusal_info *info,
				    const struct mxfs_recov_obl *obl,
				    struct mxfs_recov_outcome *oc_out)
{
	return recov_publish_refusal_body(ctx, slot, auth, info, obl, oc_out);
}

/* slot-relative byte offset of the obligation zone (recov_obl.h) */
static uint64_t rman_obl_off(const struct mxfs_disklock_ctx *ctx, int slot)
{
	return rman_slot_off(ctx, slot) + MXFS_RMAN_OBL_OFF;
}

/*
 * (item 5 increment 2): make the victim's RECOVER extent list durable
 * in its rman slot zone and hand back the sealed record.  Contract in
 * disklock.h; layout and write protocol in recov_obl.h.
 */
int mxfs_disklock_recovery_obl_write(struct mxfs_disklock_ctx *ctx, int slot,
				     const struct mxfs_recov_auth *auth,
				     struct mxfs_recov_obl_ext *ext,
				     uint32_t count,
				     const struct mxfs_recov_obl_geom *geom,
				     uint64_t census_digest, uint16_t flags,
				     struct mxfs_recov_obl *out_rec)
{
	struct mxfs_disklock_heartbeat *cur = NULL;
	struct mxfs_rman_obl_hdr *hdr = NULL;
	uint8_t *buf = NULL;
	const struct mxfs_recov_desc *d;
	const struct mxfs_recov_obl *old;
	uint64_t base, off, seq, mask = 0;
	uint32_t byte_len = 0, io_len = 0, ecrc = 0;
	bool fsw = false;
	int rc;

	if (!ctx || !ctx->dev || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS ||
	    !auth || !out_rec || !geom || (count && !ext) ||
	    (flags & ~MXFS_RECOV_OBL_F_ALL) || (flags & MXFS_RECOV_OBL_F_DONE))
		return -EINVAL;     /* DONE is set only by advance_obl_done */
	if (count > MXFS_RECOV_OBL_MAX_EXTENTS)
		return -EOVERFLOW;
	if (count && !ctx->rman_offset)
		return -ENODEV;
	memset(out_rec, 0, sizeof(*out_rec));

	cur = mxfs_pal_alloc(sizeof(*cur));
	hdr = mxfs_pal_alloc(sizeof(*hdr));
	if (!cur || !hdr) {
		rc = -ENOMEM;
		goto out;
	}
	off = ctx->base_offset + (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;
	DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read_prio(ctx->dev, off, cur,
							 sizeof(*cur)));
	if (rc < 0)
		goto out;
	d = recov_desc_of(cur);
	if (!d) {
		rc = recov_desc_present(cur) ? -EPROTO : -ESTALE;
		goto out;
	}
	if (d->stage < MXFS_RECOV_STAGE_FENCED) {
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P226-OBL-WRITE-PREFENCE slot=%d victim=%u stage=%u -- "
		    "an obligation list needs a CERTIFIED descriptor", slot,
		    d->victim_node, d->stage);
		rc = -EPERM;
		goto out;
	}
	if (!recov_auth_holds(ctx, d, auth)) {
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P234-RECOV-NOTOURS slot=%d victim=%u op=obl-write -- "
		    "descriptor owner=%u/%llu gen=%llu term=%u; we are %u/%llu.  "
		    "NOTHING we did may be published",
		    slot, d->victim_node, d->owner_node,
		    (unsigned long long)d->owner_epoch,
		    (unsigned long long)d->recovery_gen, d->owner_term,
		    ctx->local_node, (unsigned long long)ctx->epoch);
		rc = -EBUSY;
		goto out;
	}

	/* canonical form + geometry + mask (in place; refusal => quarantine) */
	rc = mxfs_recov_obl_canonicalize(ext, count, geom, &mask, &fsw);
	if (rc) {
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P226-OBL-NONCANONICAL slot=%d victim=%u count=%u rc=%d "
		    "-- the extent list is malformed/overlapping/oversized; nothing "
		    "written (the caller must quarantine)",
		    slot, d->victim_node, count, rc);
		goto out;
	}
	flags &= ~(MXFS_RECOV_OBL_F_FSWIDE | MXFS_RECOV_OBL_F_LIST);
	if (fsw)
		flags |= MXFS_RECOV_OBL_F_FSWIDE;
	if (count)
		flags |= MXFS_RECOV_OBL_F_LIST;

	/*
	 * Publication sequence: strictly greater than any record this sector
	 * carries and any sealed header this slot/victim carries — so a
	 * successor's rewrite is distinguishable from a dead owner's partial
	 * one (same discipline as the manifest writer).  Only a header that
	 * validates for THIS recovery case contributes.
	 */
	seq = 1;
	old = recov_obl_of(cur);
	if (old && old->pub_seq >= seq)
		seq = (uint64_t)old->pub_seq + 1;
	base = rman_obl_off(ctx, slot);
	if (count) {
		rc = mxfs_pal_bdev_read_prio(ctx->dev, base, hdr, sizeof(*hdr));
		if (rc == 0 && hdr->magic == MXFS_RMAN_OBL_MAGIC &&
		    hdr->version == MXFS_RMAN_OBL_VERSION &&
		    hdr->hdr_crc32c == mxfs_rman_obl_hdr_crc(hdr) &&
		    hdr->victim_slot == (uint16_t)slot &&
		    hdr->victim_node == d->victim_node &&
		    hdr->victim_fs_gen == d->victim_fs_gen && hdr->seq >= seq)
			seq = hdr->seq + 1;
		if (rc)
			mxfs_pal_log(MXFS_LOG_DEBUG,
			    "disklock: P226-OBL-HDR-PREREAD slot=%d rc=%d -- could not read "
			    "the old list header; seq continues from the record only",
			    slot, rc);
		if (seq == 0 || seq > 0xFFFFFFFFULL) {
			mxfs_pal_log(MXFS_LOG_ERR,
			    "disklock: P226-OBL-SEQ-EXHAUSTED slot=%d -- publication "
			    "sequence wrapped; refusing to write (fail closed)", slot);
			rc = -EOVERFLOW;
			goto out;
		}

		/* 1. entries, zero-padded to whole 4 KiB blocks, + flush */
		byte_len = count * (uint32_t)sizeof(*ext);
		io_len = (byte_len + MXFS_RMAN_IO_ALIGN - 1) & ~(MXFS_RMAN_IO_ALIGN - 1);
		buf = mxfs_pal_alloc(io_len);
		if (!buf) {
			rc = -ENOMEM;
			goto out;
		}
		memset(buf, 0, io_len);
		memcpy(buf, ext, byte_len);
		ecrc = mxfs_recov_obl_list_crc(ext, count);
		rc = mxfs_pal_bdev_write(ctx->dev,
					 base + (MXFS_RMAN_OBL_ENTRIES_OFF - MXFS_RMAN_OBL_OFF),
					 buf, io_len);
		if (rc == 0)
			rc = mxfs_pal_bdev_flush(ctx->dev);
		if (rc) {
			mxfs_pal_log(MXFS_LOG_ERR,
			    "disklock: P226-OBL-WRITE-FAIL slot=%d victim=%u step=entries "
			    "rc=%d", slot, d->victim_node, rc);
			goto out;
		}

		/* 2. the header LAST, crc'd, FUA + flush */
		memset(hdr, 0, sizeof(*hdr));
		hdr->magic           = MXFS_RMAN_OBL_MAGIC;
		hdr->version         = MXFS_RMAN_OBL_VERSION;
		hdr->flags           = flags;
		hdr->seq             = seq;
		hdr->recovery_gen    = d->recovery_gen;
		hdr->victim_epoch    = (uint64_t)d->victim_epoch;
		hdr->victim_node     = d->victim_node;
		hdr->victim_fs_gen   = d->victim_fs_gen;
		hdr->victim_slot     = (uint16_t)slot;
		hdr->slice_idx       = d->slice_idx;
		hdr->slice_count     = d->slice_count;
		hdr->entry_bytes     = (uint16_t)sizeof(*ext);
		hdr->count           = count;
		hdr->byte_len        = byte_len;
		hdr->entries_crc32c  = ecrc;
		hdr->publisher_node  = ctx->local_node;
		hdr->publisher_epoch = (uint64_t)ctx->epoch;
		hdr->publisher_term  = d->owner_term;
		hdr->agcount         = geom->agcount;
		hdr->census_digest   = census_digest;
		hdr->obl_ag_mask     = mask;
		hdr->stamp_ms        = mxfs_pal_time_ms();
		hdr->agblocks        = geom->agblocks;
		hdr->hdr_crc32c      = mxfs_rman_obl_hdr_crc(hdr);
		rc = mxfs_pal_bdev_write_fua(ctx->dev, base, hdr, sizeof(*hdr));
		if (rc == 0)
			rc = mxfs_pal_bdev_flush(ctx->dev);
		if (rc) {
			mxfs_pal_log(MXFS_LOG_ERR,
			    "disklock: P226-OBL-WRITE-FAIL slot=%d victim=%u step=header "
			    "rc=%d", slot, d->victim_node, rc);
			goto out;
		}
	}

	/* the record the descriptor CAS will carry, sealed to this sector */
	out_rec->magic         = MXFS_RECOV_OBL_MAGIC;
	out_rec->version       = MXFS_RECOV_OBL_VERSION;
	out_rec->flags         = flags;
	out_rec->obl_ag_mask   = mask;
	out_rec->count         = count;
	out_rec->list_crc32c   = count ? ecrc : 0;
	out_rec->census_digest = census_digest;
	out_rec->pub_seq       = count ? (uint32_t)seq : 0;
	out_rec->crc32c = mxfs_recov_obl_rec_crc(cur->fs_gen, (uint32_t)cur->node_id,
						 (uint64_t)cur->epoch, out_rec);
	mxfs_pal_log(MXFS_LOG_DEBUG,
	    "disklock: P226-OBL-WRITE slot=%d victim=%u/%llu gen=%llu count=%u "
	    "ag_mask=0x%llx fswide=%d terminal=%d seq=%llu list_crc=0x%08x "
	    "census=0x%llx bytes=%u -- obligation list durable (UNPUBLISHED until "
	    "a descriptor CAS carries the record)",
	    slot, d->victim_node, (unsigned long long)d->victim_epoch,
	    (unsigned long long)d->recovery_gen, count,
	    (unsigned long long)mask, (int)fsw,
	    (flags & MXFS_RECOV_OBL_F_TERMINAL) ? 1 : 0,
	    (unsigned long long)(count ? seq : 0), ecrc,
	    (unsigned long long)census_digest, byte_len);
	rc = 0;
out:
	mxfs_pal_free(buf);
	mxfs_pal_free(hdr);
	mxfs_pal_free(cur);
	return rc;
}

/*
 * the consumer.  Contract in disklock.h.  Every failure after "a
 * record is present" is -EPROTO = QUARANTINE for the caller; only an all-zero
 * record region is -ENOENT.
 */
int mxfs_disklock_recovery_read_obl(struct mxfs_disklock_ctx *ctx, int slot,
				    struct mxfs_recov_obl *rec_out,
				    struct mxfs_recov_obl_ext *ext_out,
				    uint32_t *count_out,
				    uint64_t *victim_epoch_out)
{
	struct mxfs_disklock_heartbeat *cur = NULL;
	struct mxfs_rman_obl_hdr *hdr = NULL;
	struct mxfs_recov_obl_ext *ents = NULL;
	const struct mxfs_recov_desc *d;
	const struct mxfs_recov_obl *rec;
	const char *why = "ok";
	uint64_t base, off;
	uint32_t io_len;
	int rc;

	if (!ctx || !ctx->dev || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS ||
	    !rec_out)
		return -EINVAL;
	memset(rec_out, 0, sizeof(*rec_out));
	if (count_out)
		*count_out = 0;
	if (victim_epoch_out)
		*victim_epoch_out = 0;

	cur = mxfs_pal_alloc(sizeof(*cur));
	hdr = mxfs_pal_alloc(sizeof(*hdr));
	if (!cur || !hdr) {
		rc = -ENOMEM;
		goto out;
	}
	off = ctx->base_offset + (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;
	DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read_prio(ctx->dev, off, cur,
							 sizeof(*cur)));
	if (rc < 0)
		goto out;
	d = recov_desc_of(cur);
	if (!d) {
		rc = recov_desc_present(cur) ? -EPROTO : -ESTALE;
		goto out;
	}
	rec = &cur->recov.obl;
	rc = mxfs_recov_obl_rec_check(rec, cur->fs_gen, (uint32_t)cur->node_id,
				      (uint64_t)cur->epoch, &why);
	if (rc) {
		if (rc != -ENOENT)
			mxfs_pal_log(MXFS_LOG_ERR,
			    "disklock: P226-OBL-READ-INVALID slot=%d victim=%u -- record: "
			    "%s (rc=%d); treat as QUARANTINE", slot, d->victim_node,
			    why, rc);
		goto out;
	}
	*rec_out = *rec;
	if (victim_epoch_out)
		*victim_epoch_out = (uint64_t)d->victim_epoch;
	if (rec->count == 0) {
		rc = 0;
		goto out;
	}
	if (!ctx->rman_offset) {
		why = "record names a list but the device has no rman region";
		rc = -EPROTO;
		goto bad;
	}
	base = rman_obl_off(ctx, slot);
	rc = mxfs_pal_bdev_read_prio(ctx->dev, base, hdr, sizeof(*hdr));
	if (rc < 0) {
		why = "list header unreadable";
		goto bad;
	}
	rc = mxfs_rman_obl_hdr_check(hdr, rec, d->victim_node,
				     (uint64_t)d->victim_epoch, d->victim_fs_gen,
				     d->victim_slot, d->recovery_gen, &why);
	if (rc) {
		rc = -EPROTO;           /* a missing list under a record is corruption */
		goto bad;
	}
	io_len = (hdr->byte_len + MXFS_RMAN_IO_ALIGN - 1) & ~(MXFS_RMAN_IO_ALIGN - 1);
	ents = mxfs_pal_alloc(io_len);
	if (!ents) {
		rc = -ENOMEM;
		goto out;
	}
	rc = mxfs_pal_bdev_read(ctx->dev,
				base + (MXFS_RMAN_OBL_ENTRIES_OFF - MXFS_RMAN_OBL_OFF),
				ents, io_len);
	if (rc < 0) {
		why = "list entries unreadable";
		goto bad;
	}
	rc = mxfs_recov_obl_list_check(ents, hdr->count, hdr, rec, &why);
	if (rc) {
		rc = -EPROTO;
		goto bad;
	}
	if (ext_out)
		memcpy(ext_out, ents, (size_t)hdr->count * sizeof(*ents));
	if (count_out)
		*count_out = hdr->count;
	rc = 0;
	goto out;
bad:
	mxfs_pal_log(MXFS_LOG_ERR,
	    "disklock: P226-OBL-READ-INVALID slot=%d victim=%u seq=%u count=%u -- "
	    "list: %s (rc=%d); treat as QUARANTINE", slot, d->victim_node,
	    rec->pub_seq, rec->count, why, rc);
out:
	mxfs_pal_free(ents);
	mxfs_pal_free(hdr);
	mxfs_pal_free(cur);
	return rc;
}

/*
 * ── 0.85.0: the COMPLETION PROOF and OBLIGATIONS_DONE (recov_obl_done.h) ──
 *
 * D-FOREIGN-SLICE-INTENTS-ABANDONED, real EFI completion on the TCP
 * transport.  The custodian (the recovery-lease owner at IMAGES_REPLAYED with
 * an OPEN record) completes every listed extent in its own live
 * transactions, forces its log, writes the allocation metadata home and
 * flushes, then makes THIS proof durable and advances the descriptor in one
 * compare-and-write.  Nothing here acquires a filesystem lock; the engine
 * that does lives in the filesystem layer (xfs_mxfs_recov_obl.c).
 */

/* Read the sector and, for an OPEN record, its list header; both validated.
 * Returns 0 with *d / *rec / hdr filled, or the read_obl-class error. */
static int recov_obl_case_load(struct mxfs_disklock_ctx *ctx, int slot,
			       struct mxfs_disklock_heartbeat *cur,
			       struct mxfs_rman_obl_hdr *hdr,
			       const struct mxfs_recov_desc **d_out,
			       const struct mxfs_recov_obl **rec_out,
			       const char **why)
{
	const struct mxfs_recov_desc *d;
	const struct mxfs_recov_obl *rec;
	uint64_t off;
	int rc;

	off = ctx->base_offset + (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;
	DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read_prio(ctx->dev, off, cur,
							 sizeof(*cur)));
	if (rc < 0) {
		*why = "sector unreadable";
		return rc;
	}
	d = recov_desc_of(cur);
	if (!d) {
		*why = "not a recovery descriptor";
		return recov_desc_present(cur) ? -EPROTO : -ESTALE;
	}
	rec = &cur->recov.obl;
	rc = mxfs_recov_obl_rec_check(rec, cur->fs_gen, (uint32_t)cur->node_id,
				      (uint64_t)cur->epoch, why);
	if (rc)
		return rc == -ENOENT ? -ENOENT : -EPROTO;
	if (!mxfs_recov_obl_is_open(rec)) {
		*why = "record is not an OPEN case";
		return -EPROTO;
	}
	if (rec->flags & MXFS_RECOV_OBL_F_FSWIDE) {
		*why = "FSWIDE record never enters completion";
		return -EPROTO;
	}
	if (!ctx->rman_offset) {
		*why = "no rman region";
		return -ENODEV;
	}
	rc = mxfs_pal_bdev_read_prio(ctx->dev, rman_obl_off(ctx, slot), hdr,
				     sizeof(*hdr));
	if (rc < 0) {
		*why = "list header unreadable";
		return rc;
	}
	rc = mxfs_rman_obl_hdr_check(hdr, rec, d->victim_node,
				     (uint64_t)d->victim_epoch, d->victim_fs_gen,
				     d->victim_slot, d->recovery_gen, why);
	if (rc)
		return -EPROTO;
	*d_out = d;
	*rec_out = rec;
	return 0;
}

static uint64_t rman_obl_done_off(const struct mxfs_disklock_ctx *ctx, int slot)
{
	return rman_slot_off(ctx, slot) + MXFS_RMAN_OBL_DONE_OFF;
}

int mxfs_disklock_recovery_obl_done_write(struct mxfs_disklock_ctx *ctx,
					  int slot,
					  const struct mxfs_recov_auth *auth,
					  struct mxfs_rman_obl_done *proof)
{
	struct mxfs_disklock_heartbeat *cur = NULL;
	struct mxfs_rman_obl_hdr *hdr = NULL;
	struct mxfs_rman_obl_done *old = NULL, *back = NULL;
	const struct mxfs_recov_desc *d = NULL;
	const struct mxfs_recov_obl *rec = NULL;
	const char *why = "ok";
	uint64_t base, seq = 1;
	int rc;

	if (!ctx || !ctx->dev || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS ||
	    !auth || !proof)
		return -EINVAL;
	if (proof->n_sparse) {
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P-OBL-DONE-SPARSE slot=%d n_sparse=%u -- a proof may "
		    "not carry a partially free extent; the case is terminal, not "
		    "done", slot, proof->n_sparse);
		return -EINVAL;
	}
	cur = mxfs_pal_alloc(sizeof(*cur));
	hdr = mxfs_pal_alloc(sizeof(*hdr));
	old = mxfs_pal_alloc(sizeof(*old));
	back = mxfs_pal_alloc(sizeof(*back));
	if (!cur || !hdr || !old || !back) {
		rc = -ENOMEM;
		goto out;
	}
	rc = recov_obl_case_load(ctx, slot, cur, hdr, &d, &rec, &why);
	if (rc) {
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P-OBL-DONE-NOCASE slot=%d rc=%d -- %s; no proof written",
		    slot, rc, why);
		goto out;
	}
	if (!recov_auth_holds(ctx, d, auth)) {
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P234-RECOV-NOTOURS slot=%d victim=%u op=obl-done-write "
		    "-- descriptor owner=%u/%llu gen=%llu term=%u; we are %u/%llu.  "
		    "NOTHING we did may be published",
		    slot, d->victim_node, d->owner_node,
		    (unsigned long long)d->owner_epoch,
		    (unsigned long long)d->recovery_gen, d->owner_term,
		    ctx->local_node, (unsigned long long)ctx->epoch);
		rc = -EBUSY;
		goto out;
	}
	if (d->stage != MXFS_RECOV_STAGE_IMAGES_REPLAYED ||
	    (d->flags & MXFS_RECOV_F_QUARANTINED)) {
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P-OBL-DONE-STAGE slot=%d victim=%u stage=%u flags=0x%x "
		    "-- a proof is written only over IMAGES_REPLAYED; refusing",
		    slot, d->victim_node, d->stage, d->flags);
		rc = -EPERM;
		goto out;
	}
	if (proof->count != rec->count ||
	    proof->n_empty + proof->n_full != rec->count) {
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P-OBL-DONE-COUNT slot=%d proof count=%u empty=%u "
		    "full=%u vs record count=%u -- refusing",
		    slot, proof->count, proof->n_empty, proof->n_full, rec->count);
		rc = -EINVAL;
		goto out;
	}

	base = rman_obl_done_off(ctx, slot);
	/* sequence: above any earlier proof block of this slot (a reused slot's
	 * old proof never matches a new case, but the ordering is still kept) */
	if (mxfs_pal_bdev_read_prio(ctx->dev, base, old, sizeof(*old)) == 0 &&
	    old->magic == MXFS_RMAN_OBL_DONE_MAGIC && old->seq >= seq)
		seq = old->seq + 1;

	/* bind the identity; the caller filled the outcome, counters and uuid */
	proof->magic         = MXFS_RMAN_OBL_DONE_MAGIC;
	proof->version       = MXFS_RMAN_OBL_DONE_VERSION;
	proof->flags         = 0;
	proof->length        = MXFS_RMAN_OBL_DONE_BYTES;
	proof->rman_slot     = (uint32_t)slot;
	proof->recovery_gen  = d->recovery_gen;
	proof->victim_epoch  = (uint64_t)d->victim_epoch;
	proof->victim_node   = d->victim_node;
	proof->victim_fs_gen = d->victim_fs_gen;
	proof->pub_seq       = rec->pub_seq;
	proof->list_crc32c   = rec->list_crc32c;
	proof->hdr_crc32c    = hdr->hdr_crc32c;
	proof->obl_ag_mask   = rec->obl_ag_mask;
	proof->owner_term    = d->owner_term;
	proof->stage_seq     = d->stage_seq;
	proof->rcpt_digest   = 0;   /* retained custody: no transfer receipts */
	proof->completer_node  = ctx->local_node;
	proof->completer_slot  = (uint32_t)ctx->local_slot;
	proof->completer_epoch = (uint64_t)ctx->epoch;
	proof->stamp_ms      = mxfs_pal_time_ms();
	proof->seq           = seq;
	memset(proof->pad, 0, sizeof(proof->pad));

	/* phase 1: the body, UNCOMMITTED, durable */
	proof->crc32c = mxfs_rman_obl_done_crc(cur->fs_gen, (uint32_t)cur->node_id,
					       (uint64_t)cur->epoch, proof);
	rc = mxfs_pal_bdev_write_fua(ctx->dev, base, proof, sizeof(*proof));
	if (rc == 0)
		rc = mxfs_pal_bdev_flush(ctx->dev);
	if (rc) {
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P-OBL-DONE-WRITE-FAIL slot=%d step=body rc=%d", slot, rc);
		goto out;
	}
	/* phase 2: COMMITTED, durable, read back */
	proof->flags = MXFS_RMAN_OBL_DONE_F_COMMITTED;
	proof->crc32c = mxfs_rman_obl_done_crc(cur->fs_gen, (uint32_t)cur->node_id,
					       (uint64_t)cur->epoch, proof);
	rc = mxfs_pal_bdev_write_fua(ctx->dev, base, proof, sizeof(*proof));
	if (rc == 0)
		rc = mxfs_pal_bdev_flush(ctx->dev);
	if (rc) {
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P-OBL-DONE-WRITE-FAIL slot=%d step=commit rc=%d", slot, rc);
		goto out;
	}
	rc = mxfs_pal_bdev_read_prio(ctx->dev, base, back, sizeof(*back));
	if (rc == 0)
		rc = mxfs_rman_obl_done_check(back, rec, hdr, cur->fs_gen,
					      (uint32_t)cur->node_id,
					      (uint64_t)cur->epoch, (uint32_t)slot,
					      d->recovery_gen, &why);
	if (rc) {
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P-OBL-DONE-READBACK slot=%d rc=%d -- %s; the proof is "
		    "NOT evidence", slot, rc, why);
		rc = rc > 0 ? -EIO : rc;
		goto out;
	}
	mxfs_pal_log(MXFS_LOG_DEBUG,
	    "disklock: P-OBL-DONE-WRITE slot=%d victim=%u/%llu gen=%llu seq=%llu "
	    "count=%u n_empty=%u n_full=%u ag_mask=0x%llx term=%u stage_seq=%llu "
	    "-- completion proof COMMITTED and read back",
	    slot, d->victim_node, (unsigned long long)d->victim_epoch,
	    (unsigned long long)d->recovery_gen, (unsigned long long)seq,
	    proof->count, proof->n_empty, proof->n_full,
	    (unsigned long long)proof->obl_ag_mask, proof->owner_term,
	    (unsigned long long)proof->stage_seq);
	rc = 0;
out:
	mxfs_pal_free(back);
	mxfs_pal_free(old);
	mxfs_pal_free(hdr);
	mxfs_pal_free(cur);
	return rc;
}

int mxfs_disklock_recovery_advance_obl_done(struct mxfs_disklock_ctx *ctx,
					    int slot,
					    const struct mxfs_recov_auth *auth)
{
	struct mxfs_disklock_heartbeat *cur = NULL, *want = NULL;
	struct mxfs_rman_obl_hdr *hdr = NULL;
	struct mxfs_rman_obl_done *proof = NULL;
	const struct mxfs_recov_desc *d = NULL;
	const struct mxfs_recov_obl *rec = NULL;
	const char *why = "ok";
	int rc;

	if (!ctx || !ctx->dev || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS ||
	    !auth)
		return -EINVAL;
	cur = mxfs_pal_alloc(sizeof(*cur));
	want = mxfs_pal_alloc(sizeof(*want));
	hdr = mxfs_pal_alloc(sizeof(*hdr));
	proof = mxfs_pal_alloc(sizeof(*proof));
	if (!cur || !want || !hdr || !proof) {
		rc = -ENOMEM;
		goto out;
	}
	rc = recov_obl_case_load(ctx, slot, cur, hdr, &d, &rec, &why);
	if (rc == -EPROTO) {
		/* monotonic re-entry: a DONE record under a DONE descriptor */
		const struct mxfs_recov_desc *dd = recov_desc_of(cur);
		const struct mxfs_recov_obl *rr = recov_obl_of(cur);

		if (dd && rr && dd->stage >= MXFS_RECOV_STAGE_OBLIGATIONS_DONE &&
		    (rr->flags & MXFS_RECOV_OBL_F_DONE) &&
		    recov_auth_holds(ctx, dd, auth)) {
			rc = 0;
			goto out;
		}
	}
	if (rc) {
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P234-RECOV-OBL-DONE-NOCASE slot=%d rc=%d -- %s; "
		    "OBLIGATIONS_DONE refused", slot, rc, why);
		goto out;
	}
	if (!recov_auth_holds(ctx, d, auth)) {
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P234-RECOV-NOTOURS slot=%d victim=%u op=obl-done -- "
		    "descriptor owner=%u/%llu gen=%llu term=%u; we are %u/%llu.  "
		    "NOTHING we did may be published",
		    slot, d->victim_node, d->owner_node,
		    (unsigned long long)d->owner_epoch,
		    (unsigned long long)d->recovery_gen, d->owner_term,
		    ctx->local_node, (unsigned long long)ctx->epoch);
		rc = -EBUSY;
		goto out;
	}
	if (d->flags & MXFS_RECOV_F_QUARANTINED) {
		rc = -EPERM;
		goto out;
	}
	if (d->stage != MXFS_RECOV_STAGE_IMAGES_REPLAYED) {
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P234-RECOV-OBL-DONE-STAGE slot=%d victim=%u stage=%u -- "
		    "OBLIGATIONS_DONE is reached only from IMAGES_REPLAYED; refusing",
		    slot, d->victim_node, d->stage);
		rc = -EPERM;
		goto out;
	}
	rc = mxfs_pal_bdev_read_prio(ctx->dev, rman_obl_done_off(ctx, slot), proof,
				     sizeof(*proof));
	if (rc < 0) {
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P234-RECOV-OBL-DONE-NOPROOF slot=%d rc=%d -- the proof "
		    "block is unreadable; OBLIGATIONS_DONE refused", slot, rc);
		goto out;
	}
	rc = mxfs_rman_obl_done_check(proof, rec, hdr, cur->fs_gen,
				      (uint32_t)cur->node_id, (uint64_t)cur->epoch,
				      (uint32_t)slot, d->recovery_gen, &why);
	if (rc == 0 && (proof->owner_term != d->owner_term ||
			proof->stage_seq != d->stage_seq)) {
		why = "proof was authorized under another lease term / stage_seq";
		rc = -EPROTO;
	}
	if (rc) {
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P234-RECOV-OBLIGATIONS-NOPROOF slot=%d victim=%u rc=%d "
		    "-- %s; OBLIGATIONS_DONE refused (the custodian must complete and "
		    "prove again)", slot, d->victim_node, rc, why);
		rc = (rc == -ENOENT || rc == -EINPROGRESS) ? -ENOENT : -EPROTO;
		goto out;
	}

	*want = *cur;
	want->recov.desc.stage          = MXFS_RECOV_STAGE_OBLIGATIONS_DONE;
	want->recov.desc.stage_seq      = d->stage_seq + 1;
	want->recov.desc.owner_stamp_ms = recov_stamp_after(d->owner_stamp_ms);
	want->recov.obl.flags          |= MXFS_RECOV_OBL_F_DONE;
	want->recov.obl.crc32c = mxfs_recov_obl_rec_crc(want->fs_gen,
							want->node_id,
							want->epoch,
							&want->recov.obl);
	recov_desc_seal(want);
	rc = recov_cas_durable(ctx, slot, cur, want);
	if (rc == 0)
		mxfs_pal_log(MXFS_LOG_DEBUG,
		    "disklock: P234-RECOV-OBLIGATIONS-DONE slot=%d victim=%u/%llu "
		    "count=%u n_empty=%u n_full=%u ag_mask=0x%llx seq=%llu -- every "
		    "obligation completed and proven; the freeze may lift",
		    slot, d->victim_node, (unsigned long long)d->victim_epoch,
		    proof->count, proof->n_empty, proof->n_full,
		    (unsigned long long)rec->obl_ag_mask,
		    (unsigned long long)want->recov.desc.stage_seq);
	else
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P234-RECOV-STAGE-FAIL slot=%d victim=%u %u->%u rc=%d -- "
		    "the milestone is NOT durable; the caller must not act as if it is",
		    slot, d->victim_node, d->stage,
		    MXFS_RECOV_STAGE_OBLIGATIONS_DONE, rc);
out:
	mxfs_pal_free(proof);
	mxfs_pal_free(hdr);
	mxfs_pal_free(want);
	mxfs_pal_free(cur);
	return rc;
}

/*
 * ── per-extent completion PROGRESS (recov_obl_done.h) ──
 *
 * Two 2 KiB copies at [60 KiB, 64 KiB) of the victim's rman slot, read and
 * written as one 4 KiB unit.  The reader returns the newest copy that
 * validates for the case the sector names now; the writer replaces the other
 * copy and leaves the newest one as it was, so a write torn by a power loss
 * can only lose the record it was writing.
 */
static uint64_t rman_obl_prog_off(const struct mxfs_disklock_ctx *ctx, int slot)
{
	return rman_slot_off(ctx, slot) + MXFS_RMAN_OBL_PROG_OFF;
}

/* The newest copy of THIS case in an already-read block (its index, or -1),
 * and the highest seq of any well-formed copy in it (another case's too, so a
 * new record always sorts above everything the zone holds). */
static int recov_obl_prog_pick(const uint8_t *blk,
			       const struct mxfs_disklock_heartbeat *cur,
			       const struct mxfs_recov_desc *d,
			       const struct mxfs_recov_obl *rec,
			       const struct mxfs_rman_obl_hdr *hdr, int slot,
			       uint64_t *max_seq)
{
	uint64_t best_seq = 0;
	int best = -1;
	uint16_t c;

	if (max_seq)
		*max_seq = 0;
	for (c = 0; c < MXFS_RMAN_OBL_PROG_COPIES; c++) {
		const struct mxfs_rman_obl_prog *p = (const void *)
			(blk + (size_t)c * MXFS_RMAN_OBL_PROG_COPY_BYTES);
		const char *why = "ok";
		int rc;

		rc = mxfs_rman_obl_prog_check(p, rec, hdr, cur->fs_gen,
					      (uint32_t)cur->node_id,
					      (uint64_t)cur->epoch, (uint32_t)slot,
					      d->recovery_gen, c, &why);
		if ((rc == 0 || rc == -ESTALE) && max_seq && p->seq > *max_seq)
			*max_seq = p->seq;
		if (rc == 0 && (best < 0 || p->seq > best_seq)) {
			best = c;
			best_seq = p->seq;
		}
	}
	return best;
}

int mxfs_disklock_recovery_obl_prog_read(struct mxfs_disklock_ctx *ctx, int slot,
					 struct mxfs_rman_obl_prog *prog_out)
{
	struct mxfs_disklock_heartbeat *cur = NULL;
	struct mxfs_rman_obl_hdr *hdr = NULL;
	const struct mxfs_recov_desc *d = NULL;
	const struct mxfs_recov_obl *rec = NULL;
	const char *why = "ok";
	uint8_t *blk = NULL;
	int rc, best;

	if (!ctx || !ctx->dev || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS ||
	    !prog_out)
		return -EINVAL;
	memset(prog_out, 0, sizeof(*prog_out));
	cur = mxfs_pal_alloc(sizeof(*cur));
	hdr = mxfs_pal_alloc(sizeof(*hdr));
	blk = mxfs_pal_alloc(MXFS_RMAN_OBL_PROG_BYTES);
	if (!cur || !hdr || !blk) {
		rc = -ENOMEM;
		goto out;
	}
	rc = recov_obl_case_load(ctx, slot, cur, hdr, &d, &rec, &why);
	if (rc) {
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P-OBL-PROG-NOCASE slot=%d rc=%d -- %s; no progress read",
		    slot, rc, why);
		goto out;
	}
	rc = mxfs_pal_bdev_read_prio(ctx->dev, rman_obl_prog_off(ctx, slot), blk,
				     MXFS_RMAN_OBL_PROG_BYTES);
	if (rc < 0) {
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P-OBL-PROG-READFAIL slot=%d rc=%d -- the progress block "
		    "is unreadable; nothing may be decided over it", slot, rc);
		goto out;
	}
	best = recov_obl_prog_pick(blk, cur, d, rec, hdr, slot, NULL);
	if (best < 0) {
		rc = -ENOENT;
		goto out;
	}
	memcpy(prog_out, blk + (size_t)best * MXFS_RMAN_OBL_PROG_COPY_BYTES,
	       sizeof(*prog_out));
	rc = 0;
out:
	mxfs_pal_free(blk);
	mxfs_pal_free(hdr);
	mxfs_pal_free(cur);
	return rc;
}

int mxfs_disklock_recovery_obl_prog_write(struct mxfs_disklock_ctx *ctx,
					  int slot,
					  const struct mxfs_recov_auth *auth,
					  struct mxfs_rman_obl_prog *prog)
{
	struct mxfs_disklock_heartbeat *cur = NULL;
	struct mxfs_rman_obl_hdr *hdr = NULL;
	const struct mxfs_recov_desc *d = NULL;
	const struct mxfs_recov_obl *rec = NULL;
	const char *why = "ok";
	uint8_t *blk = NULL, *back = NULL;
	uint64_t base, max_seq = 0;
	int rc, best, target;

	if (!ctx || !ctx->dev || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS ||
	    !auth || !prog)
		return -EINVAL;
	cur = mxfs_pal_alloc(sizeof(*cur));
	hdr = mxfs_pal_alloc(sizeof(*hdr));
	blk = mxfs_pal_alloc(MXFS_RMAN_OBL_PROG_BYTES);
	back = mxfs_pal_alloc(MXFS_RMAN_OBL_PROG_BYTES);
	if (!cur || !hdr || !blk || !back) {
		rc = -ENOMEM;
		goto out;
	}
	rc = recov_obl_case_load(ctx, slot, cur, hdr, &d, &rec, &why);
	if (rc) {
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P-OBL-PROG-NOCASE slot=%d rc=%d -- %s; no progress written",
		    slot, rc, why);
		goto out;
	}
	if (!recov_auth_holds(ctx, d, auth)) {
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P234-RECOV-NOTOURS slot=%d victim=%u op=obl-prog-write "
		    "-- descriptor owner=%u/%llu gen=%llu term=%u; we are %u/%llu.  "
		    "NOTHING we did may be published",
		    slot, d->victim_node, d->owner_node,
		    (unsigned long long)d->owner_epoch,
		    (unsigned long long)d->recovery_gen, d->owner_term,
		    ctx->local_node, (unsigned long long)ctx->epoch);
		rc = -EBUSY;
		goto out;
	}
	if (d->stage != MXFS_RECOV_STAGE_IMAGES_REPLAYED ||
	    (d->flags & MXFS_RECOV_F_QUARANTINED)) {
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P-OBL-PROG-STAGE slot=%d victim=%u stage=%u flags=0x%x "
		    "-- progress is recorded only over IMAGES_REPLAYED; refusing",
		    slot, d->victim_node, d->stage, d->flags);
		rc = -EPERM;
		goto out;
	}
	/* a record with nothing done exists only as the case's claim */
	if ((prog->done == 0 && !(prog->flags & MXFS_RMAN_OBL_PROG_F_CLAIMED)) ||
	    (prog->flags & ~MXFS_RMAN_OBL_PROG_F_ALL) ||
	    prog->done > rec->count ||
	    (uint64_t)prog->n_empty + prog->n_full != prog->done) {
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P-OBL-PROG-COUNT slot=%d done=%u empty=%u full=%u "
		    "count=%u flags=0x%x -- refusing", slot, prog->done, prog->n_empty,
		    prog->n_full, rec->count, prog->flags);
		rc = -EINVAL;
		goto out;
	}

	base = rman_obl_prog_off(ctx, slot);
	rc = mxfs_pal_bdev_read_prio(ctx->dev, base, blk, MXFS_RMAN_OBL_PROG_BYTES);
	if (rc < 0) {
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P-OBL-PROG-READFAIL slot=%d rc=%d -- the progress block "
		    "is unreadable; nothing written", slot, rc);
		goto out;
	}
	best = recov_obl_prog_pick(blk, cur, d, rec, hdr, slot, &max_seq);
	if (best >= 0) {
		const struct mxfs_rman_obl_prog *have = (const void *)
			(blk + (size_t)best * MXFS_RMAN_OBL_PROG_COPY_BYTES);

		if (prog->done < have->done) {
			mxfs_pal_log(MXFS_LOG_ERR,
			    "disklock: P-OBL-PROG-REGRESS slot=%d done=%u < recorded %u "
			    "(seq=%llu) -- progress never moves back; refusing",
			    slot, prog->done, have->done,
			    (unsigned long long)have->seq);
			rc = -ESTALE;
			goto out;
		}
		/* the case's claim never clears: a later record (a settle's, or
		 * one made from an older image) carries it on */
		prog->flags |= have->flags & MXFS_RMAN_OBL_PROG_F_CLAIMED;
	}
	target = best == 0 ? 1 : 0;

	/* bind the identity; the caller filled done, the outcome and counters */
	prog->magic           = MXFS_RMAN_OBL_PROG_MAGIC;
	prog->version         = MXFS_RMAN_OBL_PROG_VERSION;
	prog->copy            = (uint16_t)target;
	prog->length          = MXFS_RMAN_OBL_PROG_COPY_BYTES;
	prog->rman_slot       = (uint32_t)slot;
	prog->recovery_gen    = d->recovery_gen;
	prog->victim_epoch    = (uint64_t)d->victim_epoch;
	prog->victim_node     = d->victim_node;
	prog->victim_fs_gen   = d->victim_fs_gen;
	prog->pub_seq         = rec->pub_seq;
	prog->count           = rec->count;
	prog->list_crc32c     = rec->list_crc32c;
	prog->hdr_crc32c      = hdr->hdr_crc32c;
	prog->obl_ag_mask     = rec->obl_ag_mask;
	prog->completer_node  = ctx->local_node;
	prog->completer_epoch = (uint64_t)ctx->epoch;
	prog->seq             = max_seq + 1;
	prog->stamp_ms        = mxfs_pal_time_ms();
	memset(prog->pad, 0, sizeof(prog->pad));
	prog->crc32c = mxfs_rman_obl_prog_crc(cur->fs_gen, (uint32_t)cur->node_id,
					      (uint64_t)cur->epoch, prog);
	memcpy(blk + (size_t)target * MXFS_RMAN_OBL_PROG_COPY_BYTES, prog,
	       sizeof(*prog));

	rc = mxfs_pal_bdev_write_fua(ctx->dev, base, blk, MXFS_RMAN_OBL_PROG_BYTES);
	if (rc == 0)
		rc = mxfs_pal_bdev_flush(ctx->dev);
	if (rc) {
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P-OBL-PROG-WRITE-FAIL slot=%d done=%u rc=%d", slot,
		    prog->done, rc);
		goto out;
	}
	rc = mxfs_pal_bdev_read_prio(ctx->dev, base, back, MXFS_RMAN_OBL_PROG_BYTES);
	if (rc == 0 &&
	    (recov_obl_prog_pick(back, cur, d, rec, hdr, slot, NULL) != target ||
	     memcmp(back + (size_t)target * MXFS_RMAN_OBL_PROG_COPY_BYTES, prog,
		    sizeof(*prog)) != 0))
		rc = -EIO;
	if (rc) {
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P-OBL-PROG-READBACK slot=%d done=%u rc=%d -- the record "
		    "did not read back as the newest copy; it is NOT progress",
		    slot, prog->done, rc);
		rc = rc > 0 ? -EIO : rc;
		goto out;
	}
	mxfs_pal_log(MXFS_LOG_DEBUG,
	    "disklock: P-OBL-PROG-WRITE slot=%d victim=%u/%llu done=%u/%u "
	    "n_empty=%u n_full=%u seq=%llu copy=%d -- progress durable and read back",
	    slot, d->victim_node, (unsigned long long)d->victim_epoch, prog->done,
	    rec->count, prog->n_empty, prog->n_full, (unsigned long long)prog->seq,
	    target);
	rc = 0;
out:
	mxfs_pal_free(back);
	mxfs_pal_free(blk);
	mxfs_pal_free(hdr);
	mxfs_pal_free(cur);
	return rc;
}

/*
 * The claim scan (contract in disklock.h; recov_obl_done.h, THE CLAIM).  Each
 * slot's verdict is read from the platter, never from the monitor's view: the
 * caller holds the AG locks of `mask`, and only a read made under them sees
 * every claim another custodian made under the same locks.  Anything that
 * cannot be read or validated blocks: an overlapping case this scan cannot
 * see the claim of may hold an unrecorded free in a shared AG.
 */
int mxfs_disklock_recovery_obl_claim_scan(struct mxfs_disklock_ctx *ctx,
					  int own_slot, uint64_t mask,
					  int *blocker)
{
	struct mxfs_disklock_heartbeat *cur = NULL;
	struct mxfs_rman_obl_hdr *hdr = NULL;
	uint8_t *blk = NULL;
	const char *why = "ok";
	int s, rc = 0, best;

	*blocker = -1;
	if (!ctx || !ctx->dev || own_slot < 0 ||
	    own_slot >= MXFS_DISKLOCK_HB_SLOTS || !mask)
		return -EINVAL;
	cur = mxfs_pal_alloc(sizeof(*cur));
	hdr = mxfs_pal_alloc(sizeof(*hdr));
	blk = mxfs_pal_alloc(MXFS_RMAN_OBL_PROG_BYTES);
	if (!cur || !hdr || !blk) {
		rc = -ENOMEM;
		goto out;
	}
	for (s = 0; s < MXFS_DISKLOCK_HB_SLOTS; s++) {
		const struct mxfs_recov_desc *d;
		const struct mxfs_recov_obl *rec;
		const struct mxfs_rman_obl_prog *p;
		uint64_t off;

		if (s == own_slot)
			continue;
		off = ctx->base_offset + (uint64_t)s * MXFS_DISKLOCK_RECORD_SIZE;
		DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read_prio(ctx->dev, off,
							 cur, sizeof(*cur)));
		if (rc < 0) {
			why = "sector unreadable";
			goto blocked;
		}
		rc = 0;
		if (!recov_desc_present(cur))
			continue;		/* no recovery on this slot: no case */
		d = recov_desc_of(cur);
		if (!d) {
			why = "a descriptor this node cannot read";
			rc = -EPROTO;
			goto blocked;
		}
		if (d->stage < MXFS_RECOV_STAGE_IMAGES_REPLAYED ||
		    d->stage >= MXFS_RECOV_STAGE_OBLIGATIONS_DONE ||
		    (d->flags & MXFS_RECOV_F_QUARANTINED))
			continue;		/* no OPEN case can be completing here */
		rec = recov_obl_of(cur);
		if (!rec) {
			if (!recov_obl_present(cur))
				continue;	/* census zero: nothing owed */
			why = "an obligation record that does not validate";
			rc = -EPROTO;
			goto blocked;
		}
		if (!mxfs_recov_obl_is_open(rec) ||
		    (rec->flags & MXFS_RECOV_OBL_F_FSWIDE) ||
		    !(rec->obl_ag_mask & mask))
			continue;		/* done, terminal, never completed
						 * here, or in no AG of ours */
		if (!ctx->rman_offset) {
			why = "no rman region";
			rc = -ENODEV;
			goto blocked;
		}
		rc = mxfs_pal_bdev_read_prio(ctx->dev, rman_obl_off(ctx, s), hdr,
					     sizeof(*hdr));
		if (rc < 0) {
			why = "list header unreadable";
			goto blocked;
		}
		rc = mxfs_rman_obl_hdr_check(hdr, rec, d->victim_node,
					     (uint64_t)d->victim_epoch,
					     d->victim_fs_gen, d->victim_slot,
					     d->recovery_gen, &why);
		if (rc) {
			rc = -EPROTO;
			goto blocked;
		}
		rc = mxfs_pal_bdev_read_prio(ctx->dev, rman_obl_prog_off(ctx, s), blk,
					     MXFS_RMAN_OBL_PROG_BYTES);
		if (rc < 0) {
			why = "progress block unreadable";
			goto blocked;
		}
		rc = 0;
		best = recov_obl_prog_pick(blk, cur, d, rec, hdr, s, NULL);
		if (best < 0)
			continue;		/* never claimed, nothing freed */
		p = (const void *)(blk + (size_t)best * MXFS_RMAN_OBL_PROG_COPY_BYTES);
		if (!(p->flags & MXFS_RMAN_OBL_PROG_F_CLAIMED))
			continue;
		*blocker = s;
		mxfs_pal_log(MXFS_LOG_INFO,
		    "disklock: P-OBL-CLAIM-HELD slot=%d by_slot=%d victim=%u/%llu "
		    "done=%u/%u ag_mask=0x%llx overlap=0x%llx completer=%u -- an "
		    "overlapping case holds its claim", own_slot, s, d->victim_node,
		    (unsigned long long)d->victim_epoch, p->done, rec->count,
		    (unsigned long long)rec->obl_ag_mask,
		    (unsigned long long)(rec->obl_ag_mask & mask), p->completer_node);
		rc = -EBUSY;
		goto out;
	}
	rc = 0;
	goto out;
blocked:
	*blocker = s;
	mxfs_pal_log(MXFS_LOG_ERR,
	    "disklock: P-OBL-CLAIM-SCAN-FAIL slot=%d at_slot=%d rc=%d -- %s; the "
	    "claim is not made (an unreadable case may hold a claim)", own_slot, s,
	    rc, why);
	if (rc >= 0)
		rc = -EIO;
out:
	mxfs_pal_free(blk);
	mxfs_pal_free(hdr);
	mxfs_pal_free(cur);
	return rc;
}

/*
 * The per-sector OPEN-obligation verdict for the observer: what does this
 * already-read sector owe?  Pure function of the bytes; shared by the monitor
 * pass and the registration-time scan so the two cannot disagree.
 */
static bool recov_obl_observe(struct mxfs_disklock_ctx *ctx, int slot,
			      const struct mxfs_disklock_heartbeat *hb,
			      uint64_t obs_ms)
{
	const struct mxfs_recov_desc *d;
	const struct mxfs_recov_obl *rec;
	int state = MXFS_OBL_NONE;
	uint32_t vnode = 0, seq = 0;
	uint64_t vepoch = 0, mask = 0;
	bool fsw = false;

	/* nothing here installs a freeze: no scan of this node can count */
	if (!ctx->recov_obl_cb)
		return false;
	d = recov_desc_of(hb);
	if (d && d->stage >= MXFS_RECOV_STAGE_IMAGES_REPLAYED &&
	    d->stage < MXFS_RECOV_STAGE_OBLIGATIONS_DONE &&
	    !(d->flags & MXFS_RECOV_F_QUARANTINED)) {
		vnode = d->victim_node;
		vepoch = (uint64_t)d->victim_epoch;
		rec = recov_obl_of(hb);
		if (rec) {
			if (mxfs_recov_obl_is_open(rec)) {
				state = MXFS_OBL_OPEN;
				seq = rec->pub_seq;
				mask = rec->obl_ag_mask;
				fsw = (rec->flags & MXFS_RECOV_OBL_F_FSWIDE) != 0;
			}
		} else if (recov_obl_present(hb) ||
			   !(d->flags & MXFS_RECOV_F_CENSUS_ZERO)) {
			state = MXFS_OBL_INVALID;
			fsw = true;
		}
	}
	/*
	 * TEST ONLY: a node that has not installed the case yet (see the knob).
	 * The observer still sees every report, so the membership consequences
	 * of the death are not held back with it (the v5 layer drops the victim
	 * from this node's view; a peer that kept it there would hold every
	 * acquire the custodian makes on an AG this node masters in the settle
	 * gate); the v5 layer passes only NONE on to the filesystem layer, and no
	 * pass earns a scan.
	 */
	if (READ_ONCE(mxfs_dbg_obl_observe_suppress)) {
		(void)ctx->recov_obl_cb(ctx->recov_obl_cb_data, slot, state, vnode,
					vepoch, seq, mask, fsw, obs_ms);
		return false;
	}
	return ctx->recov_obl_cb(ctx->recov_obl_cb_data, slot, state, vnode,
				 vepoch, seq, mask, fsw, obs_ms);
}

bool mxfs_disklock_obl_observe_suppressed(void)
{
	return READ_ONCE(mxfs_dbg_obl_observe_suppress) != 0;
}

void mxfs_disklock_obl_admit_held(struct mxfs_disklock_ctx *ctx, bool held)
{
	uint64_t gen;

	if (!ctx)
		return;
	dl_ctx_lock(ctx);
	if (held == ctx->obl_admit_held) {
		dl_ctx_unlock(ctx);
		return;
	}
	ctx->obl_admit_held = held;
	if (held)
		ctx->obl_admit_credit_logged = false;
	else
		ctx->obl_admit_gen++;
	gen = ctx->obl_admit_gen;
	dl_ctx_unlock(ctx);
	mxfs_pal_log(MXFS_LOG_INFO,
		     "disklock: P-OBL-ADMIT-HELD slot=%d held=%d gen=%llu "
		     "credit=%d -- %s", ctx->local_slot, held ? 1 : 0,
		     (unsigned long long)gen,
		     READ_ONCE(mxfs_dl_obl_admit_credit) ? 1 : 0,
		     held ? "this mount waits in its admission barrier, where it "
			    "cannot allocate: a pass inside the hold acknowledges "
			    "freeze scans" :
			    "the hold ends before the sweep that may admit this "
			    "mount");
}

int mxfs_disklock_set_recov_obl_cb(struct mxfs_disklock_ctx *ctx,
				   mxfs_disklock_recov_obl_cb cb, void *data)
{
	struct mxfs_disklock_heartbeat *hb;
	struct mxfs_disklock_hbscan scan;
	uint64_t tbl_obs_ms;
	int slot, rc = 0;

	if (!ctx || !ctx->dev)
		return -EINVAL;
	ctx->recov_obl_cb = cb;
	ctx->recov_obl_cb_data = data;
	if (!cb)
		return 0;
	/* synchronous scan: the freeze must exist before the first allocation */
	hb = mxfs_pal_alloc(sizeof(*hb));
	if (!hb)
		return -ENOMEM;
	/* a slot judged from the table copy was observed when the table read was
	 * issued, as the monitor's table pass stamps its slots (tbl_obs_ms) */
	tbl_obs_ms = mxfs_pal_time_ms();
	mxfs_disklock_hbscan_begin(&scan, ctx->dev, ctx->base_offset,
				   MXFS_HBSCAN_CLAIM, "obl-reg");
	for (slot = 0; slot < MXFS_DISKLOCK_HB_SLOTS; slot++) {
		uint64_t off = ctx->base_offset +
			       (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;
		uint64_t obs_ms = mxfs_pal_time_ms();
		int rr;

		if (scan.tbl) {
			memcpy(hb, mxfs_disklock_hbscan_rec(&scan, slot), sizeof(*hb));
			obs_ms = tbl_obs_ms;
			rr = 0;
		} else {
			DL_READ_NOLOCK(ctx, rr = mxfs_pal_bdev_read_prio(ctx->dev,
							 off, hb, sizeof(*hb)));
			scan.slot_reads++;
		}
		if (rr == 0 && slot == READ_ONCE(mxfs_dbg_obl_reg_read_fail_slot)) {
			mxfs_pal_log(MXFS_LOG_ERR,
				     "disklock: P-OBL-DBG-REG-READ-FAIL slot=%d -- TEST: "
				     "the registration scan treats this slot's read as "
				     "failed", slot);
			rr = -EIO;
		}
		if (rr) {
			rc = rr;
			/*
			 * The slot may hold an OPEN case, and this scan is all that
			 * stands before the mount's first allocation: fail closed
			 * (the whole filesystem, for this slot) until a monitor pass
			 * reads it.  Its report is newer than this one and replaces it.
			 */
			if (READ_ONCE(mxfs_dl_obl_reg_failclosed)) {
				mxfs_pal_log(MXFS_LOG_WARN,
					     "disklock: P-OBL-REG-UNREAD slot=%d rc=%d -- "
					     "the obligation registration scan could not read "
					     "the slot; it is frozen filesystem-wide here until "
					     "a monitor pass reads it", slot, rr);
				(void)cb(data, slot, MXFS_OBL_INVALID, 0, 0, 0, 0, true,
					 obs_ms);
			}
			continue;
		}
		(void)recov_obl_observe(ctx, slot, hb, obs_ms);
	}
	mxfs_disklock_hbscan_end(&scan);
	mxfs_pal_free(hb);
	return rc;
}

/* the class of a read heartbeat record, for the freeze proof */
static uint8_t oblp_class(const struct mxfs_disklock_ctx *ctx,
			  const struct mxfs_disklock_heartbeat *hb)
{
	if (hb->magic != MXFS_DISKLOCK_MAGIC || hb_gen_foreign(ctx, hb))
		return MXFS_OBLP_EMPTY;
	switch (hb->flags) {
	case MXFS_DISKLOCK_FLAG_ACTIVE:
		return MXFS_OBLP_ACTIVE;
	case MXFS_DISKLOCK_FLAG_WITHDRAWN:
		return MXFS_OBLP_WITHDRAWN;
	case MXFS_DISKLOCK_FLAG_RECOVERY_GUARD:
		return MXFS_OBLP_GUARD;
	case MXFS_DISKLOCK_FLAG_RETIRE_PENDING:
		return MXFS_OBLP_RETIRE;
	default:
		return MXFS_OBLP_EMPTY;
	}
}

static void oblp_view_fill(const struct mxfs_disklock_ctx *ctx, uint32_t slot,
			   const struct mxfs_disklock_heartbeat *hb,
			   struct mxfs_disklock_oblp_view *v)
{
	const struct mxfs_recov_desc *d;

	memset(v, 0, sizeof(*v));
	v->read = 1;
	v->cls = oblp_class(ctx, hb);
	v->node = hb->node_id;
	v->epoch = hb->epoch;
	if (v->cls == MXFS_OBLP_ACTIVE)
		v->ack_valid = hb_oblack_read(hb, slot, &v->ack_gen) ? 1 : 0;
	if (v->cls == MXFS_OBLP_GUARD) {
		d = recov_desc_of(hb);
		if (d) {
			v->desc = 1;
			v->dstage = d->stage;
			v->dv_node = d->victim_node;
			v->dv_epoch = d->victim_epoch;
		} else {
			v->desc = recov_desc_present(hb) ? 2 : 0;
		}
	}
}

/*
 * The freeze proof's state for one slot: the incarnation it waits on (trk_*),
 * and for an ACTIVE one the first acknowledged count read for it.
 */
#define OBLP_T_NEW      0       /* nothing classified yet */
#define OBLP_T_ACTIVE   1       /* waiting for the count to move on by two */
#define OBLP_T_FENCE    2       /* waiting for that incarnation's fence */

struct oblp_trk {
	uint8_t         phase;
	uint8_t         base_valid;
	mxfs_node_id_t  node;
	mxfs_epoch_t    epoch;
	uint64_t        base;
};

/* A GUARD for the incarnation the slot is tracked on: true when it is
 * fenced, or the descriptor names another incarnation (the slot moved on). */
static bool oblp_guard_discharges(const struct oblp_trk *t,
				  const struct mxfs_disklock_oblp_view *v)
{
	if (v->desc == 0)
		return true;    /* a sweep guard: laid only over an unclaimed slot */
	if (v->desc != 1)
		return false;   /* a descriptor that does not validate: unproven */
	if (v->dv_node != t->node || !inc_eq(v->dv_epoch, t->epoch))
		return true;
	return v->dstage >= MXFS_RECOV_STAGE_FENCED;
}

/* One finished pass's view of an owed slot: true when it is discharged. */
static bool oblp_step(struct oblp_trk *t, const struct mxfs_disklock_oblp_view *v)
{
	bool same;

	if (!v->read)
		return false;
	if (t->phase == OBLP_T_NEW) {
		switch (v->cls) {
		case MXFS_OBLP_EMPTY:
		case MXFS_OBLP_RETIRE:
			return true;
		case MXFS_OBLP_ACTIVE:
			t->phase = OBLP_T_ACTIVE;
			t->node = v->node;
			t->epoch = v->epoch;
			if (v->ack_valid) {
				t->base = v->ack_gen;
				t->base_valid = 1;
			}
			return false;
		case MXFS_OBLP_WITHDRAWN:
			t->phase = OBLP_T_FENCE;
			t->node = v->node;
			t->epoch = v->epoch;
			return false;
		case MXFS_OBLP_GUARD:
			if (v->desc == 0)
				return true;
			if (v->desc != 1)
				return false;           /* classified again next pass */
			if (v->dstage >= MXFS_RECOV_STAGE_FENCED)
				return true;
			t->phase = OBLP_T_FENCE;
			t->node = v->dv_node;
			t->epoch = v->dv_epoch;
			return false;
		default:
			return false;
		}
	}
	same = v->node == t->node && inc_eq(v->epoch, t->epoch);
	switch (v->cls) {
	case MXFS_OBLP_EMPTY:
		return true;
	case MXFS_OBLP_RETIRE:
		/* the tracked writer's clean departure, or the slot moved on;
		 * a fenced writer never writes its own retirement */
		return t->phase == OBLP_T_ACTIVE || !same;
	case MXFS_OBLP_ACTIVE:
		if (!same)
			return true;    /* claimed by another incarnation since */
		if (t->phase != OBLP_T_ACTIVE || !v->ack_valid)
			return false;
		if (!t->base_valid) {
			t->base = v->ack_gen;
			t->base_valid = 1;
			return false;
		}
		/* never wraps within an incarnation (u64, one per pass) */
		return v->ack_gen >= t->base + 2;
	case MXFS_OBLP_WITHDRAWN:
		if (!same)
			return true;
		t->phase = OBLP_T_FENCE;
		return false;
	case MXFS_OBLP_GUARD:
		return oblp_guard_discharges(t, v);
	default:
		return false;
	}
}

int mxfs_disklock_obl_freeze_proof(struct mxfs_disklock_ctx *ctx, int victim_slot,
				   unsigned int budget_ms, uint64_t *unproven_out)
{
	struct mxfs_disklock_oblp_view *v;
	struct oblp_trk *trk;
	uint64_t t0, owed = 0, seq = 0, last_seq, pt0;
	unsigned int passes = 0;
	int slot, rc;

	if (!ctx || victim_slot < 0 || victim_slot >= MXFS_DISKLOCK_HB_SLOTS ||
	    ctx->local_slot < 0 || !unproven_out)
		return -EINVAL;
	v = mxfs_pal_alloc(sizeof(ctx->oblp_done));
	trk = mxfs_pal_alloc(MXFS_DISKLOCK_HB_SLOTS * sizeof(*trk));
	if (!v || !trk) {
		mxfs_pal_free(v);
		mxfs_pal_free(trk);
		return -ENOMEM;
	}
	memset(trk, 0, MXFS_DISKLOCK_HB_SLOTS * sizeof(*trk));
	memset(v, 0, sizeof(ctx->oblp_done));
	for (slot = 0; slot < MXFS_DISKLOCK_HB_SLOTS; slot++)
		if (slot != victim_slot && slot != ctx->local_slot)
			owed |= 1ULL << slot;

	t0 = mxfs_pal_time_ms();
	dl_ctx_lock(ctx);
	last_seq = ctx->oblp_pass_seq;
	dl_ctx_unlock(ctx);
	for (;;) {
		bool fresh = false;

		dl_ctx_lock(ctx);
		seq = ctx->oblp_pass_seq;
		pt0 = ctx->oblp_pass_t0;
		/* only a pass whose first read was issued after this call began
		 * read the sectors after the case was durable */
		if (seq != last_seq && pt0 > t0) {
			memcpy(v, ctx->oblp_done, sizeof(ctx->oblp_done));
			fresh = true;
		}
		dl_ctx_unlock(ctx);
		if (fresh) {
			last_seq = seq;
			passes++;
			for (slot = 0; slot < MXFS_DISKLOCK_HB_SLOTS; slot++)
				if ((owed & (1ULL << slot)) &&
				    oblp_step(&trk[slot], &v[slot]))
					owed &= ~(1ULL << slot);
		}
		if (!owed) {
			rc = 0;
			break;
		}
		if (!ctx->running) {
			rc = -ESHUTDOWN;
			break;
		}
		if (mxfs_pal_time_ms() - t0 >= budget_ms) {
			rc = -EAGAIN;
			break;
		}
		mxfs_pal_sleep_ms(250);
	}
	*unproven_out = owed;
	mxfs_pal_log(rc == 0 ? MXFS_LOG_INFO : MXFS_LOG_WARN,
		     "disklock: P-OBL-FREEZE-PROOF victim_slot=%d rc=%d passes=%u "
		     "wall_ms=%llu unproven=0x%llx -- %s", victim_slot, rc, passes,
		     (unsigned long long)(mxfs_pal_time_ms() - t0),
		     (unsigned long long)owed,
		     rc == 0 ? "every other writer that could allocate has installed "
			       "the case's freeze or is fenced, departed or absent" :
			       "a writer that could allocate is not proven to hold the "
			       "case's freeze; nothing may be freed");
	if (rc != 0) {
		for (slot = 0; slot < MXFS_DISKLOCK_HB_SLOTS; slot++) {
			if (!(owed & (1ULL << slot)))
				continue;
			mxfs_pal_log(MXFS_LOG_WARN,
				     "disklock: P-OBL-FREEZE-UNPROVEN slot=%d phase=%u "
				     "node=%u inc=%llu base=%llu/%u last: read=%u cls=%u "
				     "ack=%llu/%u desc=%u dstage=%u",
				     slot, trk[slot].phase, trk[slot].node,
				     (unsigned long long)trk[slot].epoch,
				     (unsigned long long)trk[slot].base,
				     trk[slot].base_valid, v[slot].read, v[slot].cls,
				     (unsigned long long)v[slot].ack_gen,
				     v[slot].ack_valid, v[slot].desc, v[slot].dstage);
		}
	}
	mxfs_pal_free(trk);
	mxfs_pal_free(v);
	return rc;
}

/*
 * (design-consult ruling): the shared state+verdict predicate behind
 * every closure gate.  Evaluated on a freshly read image of the victim's
 * heartbeat sector — never on a cached or amortized copy.
 *
 * `check_auth` selects the two callers' authority contracts.  The PUBLISHER
 * (leased) path passes true together with its live recov_auth: the purge is
 * that owner's act, and a NULL auth would silently degrade recov_auth_holds
 * to a bare owner-identity test.  The SCRUB (leaseless) path passes false —
 * no recovery lease over a quarantined descriptor is obtainable by anyone,
 * so the only thing that path may rely on is that a TERMINAL verdict is
 * irreversible public state; mxfs_disklock_terminal_gate_check carries the
 * extra fail-closed conditions it needs instead.
 *
 * victim_slot is checked against `slot` on every call: the descriptor is a
 * byte-copied record, so that field is the only binding between the sector
 * it was found in and the victim it names.
 *
 * 0 = the victim's out-of-closure domain is well defined; *victim / *ag_mask
 * are filled from THIS image.
 */
static int closure_gate_predicate(struct mxfs_disklock_ctx *ctx,
			      const struct mxfs_disklock_heartbeat *hb,
			      int slot,
			      const struct mxfs_recov_auth *auth,
			      bool check_auth,
			      mxfs_node_id_t *victim, uint64_t *ag_mask)
{
	const struct mxfs_recov_desc *d;
	const struct mxfs_recov_outcome *oc;

	/*
	 * (design-consult review items 4+5): the IDENTITY BINDING, and the reason
	 * the leaseless form is sound at all.
	 *
	 * recov_desc_of() is the strict reader: it requires the sector to be a
	 * RECOVERY_GUARD record (never an ACTIVE heartbeat) and validates the
	 * descriptor's crc against the sector's own {fs_gen, node_id, epoch}
	 * triple.  So a slot whose occupant is LIVE cannot present a descriptor
	 * here at all — the platter read itself, not a cached monitor opinion, is
	 * what proves the slot has no live tenant.  A descriptor spliced beside a
	 * different victim's header does not validate.
	 *
	 * On top of that the checks below bind the verdict to THIS filesystem and
	 * THIS incarnation: a pre-mkfs ghost sector, or a descriptor naming a
	 * different node/incarnation/slot than the record it sits in, authorizes
	 * nothing.  Without them a stale terminal record for an earlier occupant
	 * of a slot could authorize stripping a LATER occupant's grants — the DLM
	 * bit is indexed by slot, so it would name the wrong node.
	 */
	if (hb_gen_foreign(ctx, hb))
		return -ESTALE;
	if (dl_inject_take(&mxfs_dl_inject_closure_crc)) {
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P299-INJECT-GATE-CRC slot=%d -- closure-gate descriptor "
		    "forced unparseable", slot);
		return -EPROTO;
	}
	d = recov_desc_of(hb);
	if (!d)
		return recov_desc_present(hb) ? -EPROTO : -ESTALE;
	if (d->victim_slot != (uint16_t)slot ||
	    d->victim_node != hb->node_id ||
	    !inc_eq(d->victim_epoch, hb->epoch) ||
	    d->victim_fs_gen != hb->fs_gen)
		return -EPROTO;
	if (check_auth && !recov_auth_holds(ctx, d, auth))
		return -EBUSY;
	if (!(d->flags & MXFS_RECOV_F_QUARANTINED))
		return -EINVAL;         /* not terminal — this is the full purge's job */
	oc = recov_outcome_of(hb);
	if (!oc)
		return -EBADMSG;        /* quarantined without a readable verdict */
	if (oc->outcome != MXFS_RECOV_OUTCOME_TERMINAL_REFUSED ||
	    oc->domain_kind != MXFS_RECOV_DOMAIN_AG_MASK ||
	    oc->ag_mask == 0)
		return -EOPNOTSUPP;     /* FSWIDE (or malformed domain): no
								 * out-of-closure set exists */
	if (victim)
		*victim = d->victim_node;
	if (ag_mask)
		*ag_mask = oc->ag_mask;
	return 0;
}

/*
 * One authoritative read of slot's heartbeat sector into a caller-owned 512 B
 * buffer.  Every gate evaluation below starts here — the ruling forbids
 * amortizing or caching the image a destructive CAS is authorized from.
 */
static int closure_read_gate_sector(struct mxfs_disklock_ctx *ctx, int slot,
				    uint8_t *buf)
{
	uint64_t off = ctx->base_offset +
		       (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;
	int rc;

	if (dl_inject_take(&mxfs_dl_inject_closure_read)) {
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P299-INJECT-GATE-READ slot=%d -- closure-gate sector "
		    "read forced to -EIO", slot);
		return -EIO;
	}
	/* BEAT-SPLIT-3: the predicate is judged on buf after unlock either way,
	 * so the lock serialized nothing the gate decides on (DL_READ_NOLOCK) */
	DL_READ_NOLOCK(ctx, rc = read_sector(ctx, off, buf));
	return rc;
}

/* Contract in disklock.h. */
int mxfs_disklock_closure_gate_snapshot(struct mxfs_disklock_ctx *ctx, int slot,
					const struct mxfs_recov_auth *auth,
					mxfs_node_id_t *victim,
					uint64_t *ag_mask)
{
	uint8_t *buf;
	int rc;

	if (!ctx || !ctx->dev || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS ||
	    !auth || !victim || !ag_mask)
		return -EINVAL;
	buf = mxfs_pal_alloc(512);
	if (!buf)
		return -ENOMEM;
	rc = closure_read_gate_sector(ctx, slot, buf);
	if (rc == 0)
		rc = closure_gate_predicate(ctx,
			(const struct mxfs_disklock_heartbeat *)buf, slot,
			auth, true, victim, ag_mask);
	mxfs_pal_free(buf);
	return rc;
}

/* Contract in disklock.h. */
int mxfs_disklock_closure_gate_revalidate(struct mxfs_disklock_ctx *ctx,
					  int slot,
					  const struct mxfs_recov_auth *auth,
					  mxfs_node_id_t victim,
					  uint64_t ag_mask)
{
	mxfs_node_id_t v2 = 0;
	uint64_t m2 = 0;
	uint8_t *buf;
	int rc;

	if (!ctx || !ctx->dev || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS ||
	    !auth)
		return -EINVAL;
	buf = mxfs_pal_alloc(512);
	if (!buf)
		return -ENOMEM;
	rc = closure_read_gate_sector(ctx, slot, buf);
	if (rc == 0)
		rc = closure_gate_predicate(ctx,
			(const struct mxfs_disklock_heartbeat *)buf, slot,
			auth, true, &v2, &m2);
	/*
	 * An unreadable gate sector is NOT a pass.  let the scan carry on
	 * through one; under the ruling every destructive CAS must be
	 * authorized by a gate image we actually read, so I/O failure propagates
	 * and the caller stops with retry-required.
	 */
	if (rc == 0 && dl_inject_take(&mxfs_dl_inject_closure_mask)) {
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P299-INJECT-GATE-MASK slot=%d -- closure-gate revalidate "
		    "ag_mask perturbed 0x%llx->0x%llx", slot,
		    (unsigned long long)m2, (unsigned long long)(m2 ^ 1ULL));
		m2 ^= 1ULL;
	}
	if (rc == 0 && (v2 != victim || m2 != ag_mask))
		rc = -ESTALE;
	mxfs_pal_free(buf);
	return rc;
}

/* Contract in disklock.h. */
int mxfs_disklock_terminal_gate_check(struct mxfs_disklock_ctx *ctx, int slot,
				      mxfs_node_id_t *victim,
				      uint64_t *ag_mask)
{
	uint8_t *buf;
	int rc;

	if (!ctx || !ctx->dev || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS ||
	    !victim || !ag_mask)
		return -EINVAL;
	/*
	 * FAIL CLOSED on liveness, in TWO independent ways (design-consult review item 4:
	 * an advisory tracker alone is not enough, because an UNMONITORED slot
	 * reads as "not live" and that must never mean "known dead").
	 *
	 *  1. Here: our own monitor's opinion.  It is advisory and incomplete, so
	 *     it is used only to REFUSE, never to authorize — a slot it calls
	 *     live (our own included) stops us dead.
	 *  2. Authoritatively, in closure_gate_predicate below: the platter
	 *     sector must be a RECOVERY_GUARD record whose descriptor crc binds
	 *     to its own {fs_gen, node_id, epoch}.  A live tenant writes ACTIVE
	 *     heartbeats there, which cannot present a descriptor at all.  THAT
	 *     is the proof; the monitor check is the belt around it.
	 *
	 * An unmonitored slot therefore does not get stripped on a tracker
	 * technicality — it gets stripped only if the platter itself still shows
	 * a guarded, quarantined, terminally-refused victim of this filesystem.
	 */
	if (mxfs_disklock_slot_live(ctx, slot))
		return -EBUSY;
	buf = mxfs_pal_alloc(512);
	if (!buf)
		return -ENOMEM;
	rc = closure_read_gate_sector(ctx, slot, buf);
	if (rc == 0)
		rc = closure_gate_predicate(ctx,
			(const struct mxfs_disklock_heartbeat *)buf, slot,
			NULL, false, victim, ag_mask);
	mxfs_pal_free(buf);
	return rc;
}

/*
 * (D-4CAWMPATH-FENCED-RETURN-SURVIVORS-STALL-66S-AND-VICTIM-REMOUNT-TIMES-OUT)
 * Contract in disklock.h.  The leaseless gate a BLOCKED WAITER asks before it
 * strips a dead node's state from the one slot it waits on, ahead of the
 * replayer's whole-table purge.  It passes only while the victim's descriptor
 * sits at IMAGES_REPLAYED with PURGE_AUTHORIZED: the owner's manifest check has
 * passed and the release of every one of this incarnation's CAW bits is
 * committed on the platter, so a strip here is the purge's own mutation done
 * early on one slot.  The predicate is an allowlist, not a stage floor: a later
 * stage means the purge has finished and found nothing left, so finding victim
 * state then is a completeness question for the owner, not ours to hide.
 *
 * No dl_ctx_lock around the read: this runs from waiters, and the heartbeat
 * writer must never queue behind a waiter's sector read (the purge-authorize
 * and refusal paths take it for their read-modify-CAW; a pure read needs no
 * serialisation against them, every decision is made on this one image).
 */
int mxfs_disklock_purge_auth_gate_check(struct mxfs_disklock_ctx *ctx, int slot,
					mxfs_node_id_t *victim,
					mxfs_epoch_t *victim_epoch)
{
	const struct mxfs_disklock_heartbeat *hb;
	const struct mxfs_recov_desc *d;
	const struct mxfs_recov_obl *ob;
	uint64_t off;
	uint8_t *buf;
	int rc;

	if (!ctx || !ctx->dev || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS ||
	    !victim || !victim_epoch)
		return -EINVAL;
	/* our monitor calling the slot live refuses; it never authorizes */
	if (mxfs_disklock_slot_live(ctx, slot))
		return -EBUSY;
	buf = mxfs_pal_alloc(MXFS_DISKLOCK_RECORD_SIZE);
	if (!buf)
		return -ENOMEM;
	off = ctx->base_offset + (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;
	rc = mxfs_pal_bdev_read_prio(ctx->dev, off, buf, MXFS_DISKLOCK_RECORD_SIZE);
	if (rc < 0)
		goto out;
	hb = (const struct mxfs_disklock_heartbeat *)buf;
	/* the same identity binding as the closure gate: a ghost of another
	 * mkfs, or a descriptor naming another slot/node/incarnation than the
	 * record it sits in, authorizes nothing (the CAW bit is indexed by slot) */
	if (hb_gen_foreign(ctx, hb)) {
		rc = -ESTALE;
		goto out;
	}
	d = recov_desc_of(hb);
	if (!d) {
		rc = recov_desc_present(hb) ? -EPROTO : -ESTALE;
		goto out;
	}
	if (d->victim_slot != (uint16_t)slot ||
	    d->victim_node != hb->node_id ||
	    !inc_eq(d->victim_epoch, hb->epoch) ||
	    d->victim_fs_gen != hb->fs_gen) {
		rc = -EPROTO;
		goto out;
	}
	/* a terminal case keeps its in-closure grants frozen: the closure
	 * scrub owns it */
	if (d->flags & MXFS_RECOV_F_QUARANTINED) {
		rc = -EINVAL;
		goto out;
	}
	ob = recov_obl_of(hb);
	if (ob && mxfs_recov_obl_is_open(ob)) {
		rc = -EINVAL;
		goto out;
	}
	if (d->stage != MXFS_RECOV_STAGE_IMAGES_REPLAYED) {
		rc = -EINVAL;
		goto out;
	}
	if (!(d->flags & MXFS_RECOV_F_PURGE_AUTHORIZED)) {
		rc = -EAGAIN;           /* not yet: the replay or its check is running */
		goto out;
	}
	*victim = d->victim_node;
	*victim_epoch = d->victim_epoch;
	rc = 0;
out:
	mxfs_pal_free(buf);
	return rc;
}

/*
 * (design-consult ruling): leaseless backfill of the LEGACY intent-path
 * quarantine.  Contract in disklock.h.  A descriptor QUARANTINED with an
 * ALL-ZERO outcome region is terminal state from a pre-outcome build; no
 * recovery auth can ever exist over it (the claim path's certificate
 * evaluator refuses quarantined descriptors before the owner-reacquire
 * check), so the synthesized verdict is written WITHOUT authority — but
 * under the tightest possible predicate, with the descriptor bytes
 * preserved exactly (owner/epoch/gen/term/stage/flags/stamp untouched)
 * and deterministic outcome bytes, so racing backfillers write identical
 * records and the full-record CAS makes the race benign.
 */
int mxfs_disklock_recovery_backfill_legacy(struct mxfs_disklock_ctx *ctx,
				    int slot,
				    struct mxfs_recov_outcome *oc_out)
{
	struct mxfs_disklock_heartbeat *cur, *want;
	const struct mxfs_recov_desc *d;
	const struct mxfs_recov_outcome *oc;
	uint64_t off;
	int tries, rc;

	if (!ctx || !ctx->dev || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS)
		return -EINVAL;

	cur = mxfs_pal_alloc(sizeof(*cur));
	want = mxfs_pal_alloc(sizeof(*want));
	if (!cur || !want) {
		mxfs_pal_free(cur);
		mxfs_pal_free(want);
		return -ENOMEM;
	}
	off = ctx->base_offset + (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;

	for (tries = 0; tries < 5; tries++) {
		DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read_prio(ctx->dev, off,
							 cur, sizeof(*cur)));
		if (rc < 0)
			goto out;

		if (!recov_desc_present(cur)) {
			rc = -ENOENT;       /* no recovery descriptor on this slot */
			goto out;
		}
		if (hb_gen_foreign(ctx, cur)) {
			/* (design-consult ruling Q2): a pre-mkfs ghost is not this
			 * filesystem's recovery object, so it is not "inherited
			 * emptiness" to terminalize either.  Backfill is a WRITE; a
			 * foreign generation may never authorize one.  The classifier
			 * cannot reach this arm any more (read_outcome gates first), but
			 * this is the function that mutates, so it carries its own gate. */
			rc = -ESTALE;
			goto out;
		}
		d = recov_desc_of(cur);
		if (!d) {
			rc = -EPROTO;       /* descriptor bytes present, unparseable */
			goto out;
		}
		if (d->victim_slot != (uint16_t)slot) {
			/* (review): the descriptor CRC binds the
			 * SECTOR's fs_gen/node_id/epoch — bytes that travel with a
			 * byte-copied record — so victim_slot is the only binding
			 * to the slot this sector was read from.  A mismatch is a
			 * misplaced or copied record: never backfill it and never
			 * treat it as legacy emptiness.  (No reason/scope predicate
			 * exists to check beyond this: a legacy descriptor is
			 * exactly QUARANTINED flag + all-zero outcome region.) */
			mxfs_pal_log(MXFS_LOG_ERR,
			    "disklock: P241-RECOV-BACKFILL-IDENT slot=%d victim=%u "
			    "victim_slot=%u -- descriptor's victim identity does not "
			    "match the sector it was read from; refusing backfill "
			    "(fail closed)",
			    slot, d->victim_node, d->victim_slot);
			rc = -EPROTO;
			goto out;
		}
		if (!(d->flags & MXFS_RECOV_F_QUARANTINED)) {
			/* Live descriptor: not legacy-terminal state.  A live recovery
			 * publishes a real verdict with real evidence under its lease;
			 * backfill fills inherited emptiness only. */
			rc = -EAGAIN;
			goto out;
		}
		oc = recov_outcome_of(cur);
		if (oc) {
			/* A verdict already landed (possibly a racing backfiller's).
			 * First durable verdict wins — hand back the canonical record
			 * for import. */
			if (oc_out)
				*oc_out = *oc;
			rc = 0;
			goto out;
		}
		if (recov_outcome_present(cur)) {
			/* Nonzero bytes that fail validation: corruption.  Backfill
			 * fills exact emptiness, it never overwrites — fail closed. */
			mxfs_pal_log(MXFS_LOG_ERR,
			    "disklock: P241-RECOV-BACKFILL-BADOC slot=%d victim=%u -- "
			    "quarantined descriptor carries nonzero outcome bytes that "
			    "fail validation; refusing to overwrite (fail closed)",
			    slot, d->victim_node);
			rc = -EBADMSG;
			goto out;
		}

		/* Eligible: QUARANTINED + outcome region exactly all-zero.  The
		 * intent path recorded no domain evidence, so the synthesized
		 * record is FSWIDE with LEGACY_INTENT provenance (Q1). */
		*want = *cur;
		recov_outcome_fill(want, d,
				   MXFS_RECOV_REFUSAL_LEGACY_INTENT_QUARANTINE,
				   MXFS_RECOV_DOMAIN_FSWIDE,
				   0, false, 0, 1, 0, 0);

		rc = recov_cas_durable(ctx, slot, cur, want);
		if (rc == 0) {
			mxfs_pal_log(MXFS_LOG_WARN,
			    "disklock: P241-RECOV-BACKFILL slot=%d victim=%u -- "
			    "descriptor quarantined by the legacy intent path with no "
			    "outcome record; backfilled a synthesized FSWIDE terminal "
			    "verdict so peers converge instead of parking",
			    slot, d->victim_node);
			if (oc_out)
				*oc_out = want->recov.outcome;
			goto out;
		}
		if (rc != -EAGAIN)
			goto out;           /* I/O failure: not durable, caller re-arms */
		/* CAS lost: something changed under us.  Reread and reclassify —
		 * a racing backfiller's identical record imports via the oc branch
		 * above; anything else reclassifies or fails closed. */
	}
	rc = -EAGAIN;
out:
	if (rc < 0 && rc != -EAGAIN)
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P241-RECOV-BACKFILL-FAIL slot=%d rc=%d -- legacy "
		    "terminalization did NOT land; the caller must fail closed or "
		    "keep its retry path armed",
		    slot, rc);
	mxfs_pal_free(cur);
	mxfs_pal_free(want);
	return rc;
}

/*
 * (ruling item 2): synchronous canonical-outcome read.
 * Return-code contract in disklock.h.  No authority needed — a terminal
 * outcome is public state; -EPERM conflict losers and late mounts both
 * import through here instead of trusting a local draft or waiting a
 * monitor lap.
 */
int mxfs_disklock_recovery_read_outcome(struct mxfs_disklock_ctx *ctx,
				    int slot,
				    struct mxfs_recov_outcome *oc_out)
{
	struct mxfs_disklock_heartbeat *cur;
	const struct mxfs_recov_outcome *oc;
	uint64_t off;
	int rc;

	if (!ctx || !ctx->dev || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS ||
	    !oc_out)
		return -EINVAL;

	cur = mxfs_pal_alloc(sizeof(*cur));
	if (!cur)
		return -ENOMEM;
	off = ctx->base_offset + (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;

	DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read_prio(ctx->dev, off, cur,
							 sizeof(*cur)));
	if (rc < 0)
		goto out;

	rc = recov_outcome_structural(ctx, cur, slot, &oc);
	if (rc == 0)
		*oc_out = *oc;
out:
	mxfs_pal_free(cur);
	return rc;
}

/* Contract in disklock.h (mxfs_disklock_recovery_read_outcomes). */
int mxfs_disklock_recovery_read_outcomes(struct mxfs_disklock_ctx *ctx,
					 int *rc_out,
					 struct mxfs_recov_outcome *oc_out)
{
	struct mxfs_disklock_heartbeat *hb;
	const struct mxfs_recov_outcome *oc;
	uint8_t *tbl;
	int s, rc;

	if (!ctx || !ctx->dev || !rc_out || !oc_out)
		return -EINVAL;
	tbl = mxfs_pal_alloc_io(MXFS_DISKLOCK_HB_SIZE);
	hb = mxfs_pal_alloc(sizeof(*hb));
	if (!tbl || !hb) {
		if (tbl)
			mxfs_pal_free_io(tbl);
		mxfs_pal_free(hb);
		return -ENOMEM;
	}
	rc = mxfs_disklock_read_hb_table(ctx, tbl);
	if (rc < 0)
		goto out;
	for (s = 0; s < MXFS_DISKLOCK_HB_SLOTS && s < 64; s++) {
		/* each slot judged from its copy exactly as from its own read */
		memcpy(hb, tbl + (size_t)s * MXFS_DISKLOCK_RECORD_SIZE, sizeof(*hb));
		rc_out[s] = recov_outcome_structural(ctx, hb, s, &oc);
		if (rc_out[s] == 0)
			oc_out[s] = *oc;
	}
	rc = 0;
out:
	mxfs_pal_free(hb);
	mxfs_pal_free_io(tbl);
	return rc;
}

int mxfs_disklock_recovery_refresh(struct mxfs_disklock_ctx *ctx, int slot,
				   const struct mxfs_recov_auth *auth)
{
	struct mxfs_disklock_heartbeat *cur, *want;
	const struct mxfs_recov_desc *d;
	uint64_t off;
	int rc;

	if (!ctx || !ctx->dev || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS)
		return -EINVAL;

	cur = mxfs_pal_alloc(sizeof(*cur));
	want = mxfs_pal_alloc(sizeof(*want));
	if (!cur || !want) {
		mxfs_pal_free(cur);
		mxfs_pal_free(want);
		return -ENOMEM;
	}
	off = ctx->base_offset + (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;

	DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read_prio(ctx->dev, off, cur,
							 sizeof(*cur)));
	if (rc < 0)
		goto out;

	d = recov_desc_of(cur);
	if (!d) {
		rc = recov_desc_present(cur) ? -EPROTO : -ESTALE;
		goto out;
	}
	if (!recov_auth_holds(ctx, d, auth)) {
		rc = -ESTALE;           /* taken over: stop touching it */
		goto out;
	}

	*want = *cur;
	want->recov.desc.owner_stamp_ms = recov_stamp_after(d->owner_stamp_ms);
	recov_desc_seal(want);

	rc = recov_cas_durable(ctx, slot, cur, want);
out:
	mxfs_pal_free(cur);
	mxfs_pal_free(want);
	return rc;
}

int mxfs_disklock_recovery_read(struct mxfs_disklock_ctx *ctx, int slot,
				struct mxfs_recov_desc *out)
{
	struct mxfs_disklock_heartbeat *cur;
	const struct mxfs_recov_desc *d;
	uint64_t off;
	int rc;

	if (!ctx || !ctx->dev || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS)
		return -EINVAL;

	cur = mxfs_pal_alloc(sizeof(*cur));
	if (!cur)
		return -ENOMEM;
	off = ctx->base_offset + (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;

	DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read_prio(ctx->dev, off, cur,
							 sizeof(*cur)));
	if (rc == 0) {
		d = recov_desc_of(cur);
		if (d) {
			if (out)
				*out = *d;
			rc = 0;
		} else {
			rc = recov_desc_present(cur) ? -EPROTO : -ENOENT;
		}
	}
	mxfs_pal_free(cur);
	return rc;
}

/*
 * A recovery in progress whose fence names this key, read from the platter
 * with no disklock context: a mount asks it before its REGISTER, when no
 * context exists yet (dlm/v5_mount.c v5_own_key_recovery).  The slot table is
 * read in one go; a slot counts when its descriptor validates (recov_desc_of)
 * and its fence_victim_key is the key.  The survivor writes that key into the
 * descriptor at the fence intent, before its PREEMPT AND ABORT, so a recovery
 * whose fence can have removed this key is visible here from that point until
 * the record is released.  A present descriptor that does not validate names
 * nobody and is only counted (*torn).  Returns 1 with *slot_out and *out on a
 * match, 0 when none, negative on a read failure.
 */
int mxfs_disklock_recovery_peek_key(mxfs_bdev_t *dev, uint64_t base_offset,
				    uint64_t key, uint32_t *slot_out,
				    struct mxfs_recov_desc *out, uint32_t *torn)
{
	struct mxfs_disklock_heartbeat *tab;
	const struct mxfs_recov_desc *d;
	uint32_t i, nt = 0;
	int rc;

	if (!dev || !key)
		return -EINVAL;
	tab = mxfs_pal_alloc((size_t)MXFS_DISKLOCK_HB_SLOTS * sizeof(*tab));
	if (!tab)
		return -ENOMEM;
	rc = mxfs_pal_bdev_read_prio(dev, base_offset, tab,
				     (size_t)MXFS_DISKLOCK_HB_SLOTS * sizeof(*tab));
	if (rc == 0) {
		for (i = 0; i < MXFS_DISKLOCK_HB_SLOTS; i++) {
			d = recov_desc_of(&tab[i]);
			if (!d) {
				if (recov_desc_present(&tab[i]))
					nt++;
				continue;
			}
			if (d->fence_victim_key != key)
				continue;
			if (slot_out)
				*slot_out = i;
			if (out)
				*out = *d;
			rc = 1;
			break;
		}
	}
	if (torn)
		*torn = nt;
	mxfs_pal_free(tab);
	return rc;
}

/*
 * The abandonment observation both takeover primitives pay: a FULL
 * MXFS_RECOV_ABANDON_MS of wall on this node's clock, after which the
 * descriptor is re-read and compared.  Two properties, both load-bearing:
 *
 *   - It is never SHORTENED.  An interruptible sleep wakes on any pending
 *     signal, and a proof taken over less than the interval would be a
 *     proof of nothing; so the wait loops until the interval has elapsed
 *     on the monotonic clock, whatever woke it.
 *   - It is ABANDONED, never certified, when a fatal signal is pending on
 *     the calling task (a mount(2) that `timeout` is terminating).  The
 *     caller gets -EINTR and takes nothing over; the descriptor is
 *     untouched and the next attempt starts its own observation.  A
 *     worker thread has no signals and pays the interval in full, as
 *     before.  Measured D-0980: the barrier's bound counted only its own
 *     poll sleeps, so the 6 s inside each takeover was invisible to it,
 *     and a mount(2) parked here could not be ended by SIGTERM.
 */
static int recov_abandon_wait(void)
{
	uint64_t t0 = mxfs_pal_time_ms();
	uint64_t now;
	uint32_t left = MXFS_RECOV_ABANDON_MS;

	for (;;) {
		mxfs_pal_sleep_ms_interruptible(left);
		if (mxfs_pal_fatal_signal_pending())
			return -EINTR;
		now = mxfs_pal_time_ms();
		if (now - t0 >= MXFS_RECOV_ABANDON_MS)
			return 0;
		left = MXFS_RECOV_ABANDON_MS - (uint32_t)(now - t0);
	}
}

int mxfs_disklock_recovery_takeover(struct mxfs_disklock_ctx *ctx, int slot,
				    struct mxfs_recov_auth *out_auth)
{
	struct mxfs_disklock_heartbeat *first, *again, *want;
	const struct mxfs_recov_desc *d0, *d1;
	struct mxfs_recov_desc snap;
	uint64_t off;
	unsigned int stage;
	int rc;

	if (!ctx || !ctx->dev || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS)
		return -EINVAL;

	first = mxfs_pal_alloc(sizeof(*first));
	again = mxfs_pal_alloc(sizeof(*again));
	want = mxfs_pal_alloc(sizeof(*want));
	if (!first || !again || !want) {
		rc = -ENOMEM;
		goto out;
	}
	off = ctx->base_offset + (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;

	DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read_prio(ctx->dev, off, first,
							 sizeof(*first)));
	if (rc < 0)
		goto out;

	d0 = recov_desc_of(first);
	if (!d0) {
		rc = recov_desc_present(first) ? -EPROTO : -ENOENT;
		goto out;
	}
	if (d0->owner_node == ctx->local_node &&
	    inc_eq(d0->owner_epoch, ctx->epoch)) {
		recov_auth_issue(out_auth, d0);
		rc = (int)d0->stage;    /* already ours */
		goto out;
	}
	if (d0->flags & MXFS_RECOV_F_QUARANTINED) {
		rc = -EPERM;
		goto out;
	}
	snap = *d0;

	/*
	 * Rule 5 / the discipline: abandonment is ABSENCE OF CHANGE across
	 * MXFS_RECOV_ABANDON_MS, never clock arithmetic — owner_stamp_ms is the
	 * OWNER's boot-relative time and means nothing on our clock.  Any change
	 * at all (a re-stamp, a stage advance, a takeover by a third node) proves
	 * someone else is driving this recovery.
	 *
	 * This is the SECOND gate, not the first.  A stalled stamp proves only "I
	 * observed no refresh"; the caller must already have confirmed the current
	 * owner's session dead AND fenced from the LUN (header rule 5).  We sleep
	 * MXFS_RECOV_ABANDON_MS here, which is why this call may never run on the
	 * heartbeat monitor thread.  A fatal signal on the caller abandons the
	 * observation (see recov_abandon_wait): nothing is taken over.
	 */
	rc = recov_abandon_wait();
	if (rc)
		goto out;

	DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read_prio(ctx->dev, off, again,
							 sizeof(*again)));
	if (rc < 0)
		goto out;

	d1 = recov_desc_of(again);
	if (!d1) {
		rc = recov_desc_present(again) ? -EPROTO : -ENOENT;
		goto out;
	}
	if (d1->victim_node != snap.victim_node ||
	    d1->victim_epoch != snap.victim_epoch ||
	    d1->owner_node != snap.owner_node ||
	    d1->owner_epoch != snap.owner_epoch ||
	    d1->recovery_gen != snap.recovery_gen ||
	    d1->owner_term != snap.owner_term ||
	    d1->stage != snap.stage ||
	    d1->stage_seq != snap.stage_seq ||
	    d1->owner_stamp_ms != snap.owner_stamp_ms) {
		rc = -EBUSY;            /* owner is alive / a third node took over */
		goto out;
	}

	/*
	 * Take ONLY the owner fields.  Victim identity, recovery_gen and stage are
	 * preserved: recovery_gen names the TRANSACTION and must survive the change
	 * of authority (rule 6), and the successor RESUMES from the recorded
	 * milestone rather than re-running an earlier one, because peers may
	 * already have acted on the later one.  owner_term is what moves — it is
	 * the only field that makes a pre-takeover worker's authorization tuple
	 * fail its recheck.
	 */
	stage = d1->stage;
	*want = *again;
	want->recov.desc.owner_node     = ctx->local_node;
	want->recov.desc.owner_epoch    = ctx->epoch;
	recov_desc_set_owner_slot(ctx, &want->recov.desc);   /* */
	want->recov.desc.owner_term     = d1->owner_term + 1;
	want->recov.desc.stage_seq      = d1->stage_seq + 1;
	want->recov.desc.owner_stamp_ms = recov_stamp_after(d1->owner_stamp_ms);
	recov_desc_seal(want);

	rc = recov_cas_durable(ctx, slot, again, want);
	if (rc == 0) {
		recov_auth_issue(out_auth, &want->recov.desc);
		mxfs_pal_log(MXFS_LOG_WARN,
		    "disklock: P234-RECOV-TAKEOVER slot=%d victim=%u from owner=%u "
		    "gen=%llu term=%u->%u resuming at stage=%u -- this is a RECOVERY "
		    "LEASE, not a member slot: no ACTIVE, no fresh journal over the "
		    "victim's slice, no mount on it until the slot is CONSUMABLE",
		    slot, snap.victim_node, snap.owner_node,
		    (unsigned long long)snap.recovery_gen,
		    snap.owner_term, want->recov.desc.owner_term, stage);
		rc = (int)stage;
	}
out:
	mxfs_pal_free(first);
	mxfs_pal_free(again);
	mxfs_pal_free(want);
	return rc;
}

/*
 * ── THE FENCE-EVIDENCE CHANNEL, C side ─────────────────────────────
 *
 * Measured on the rig: a peer death produces exactly ONE node whose
 * PREEMPT AND ABORT completes and 30 whose 0x05 hits RESERVATION CONFLICT,
 * while the replayer is chosen by lowest_live_slot and — in the captured run —
 * was one of the LOSERS, dispatching foreign replay 22 ms after its own
 * proves_excl=0.  Exclusion is proved by one node and consumed by another, so
 * the proof needs a durable channel between them: the victim's own sector.
 *
 * Four calls implement it.  fence_intent lays down the attempt BEFORE the P&A
 * so the attempt is serialised and a crash mid-fence is distinguishable from
 * "never started"; fence_certify turns a proved exclusion into the immutable
 * certificate and releases the descriptor UNOWNED; recovery_claim takes the
 * unowned certified descriptor as the execution lease; replay_authorized is
 * the gate every destructive step must pass.
 *
 * fence_takeover exists for one specific case and no other: the prover died
 * with the intent durable.  A successor may retry the P&A and certify ITS OWN
 * result.  It may NEVER certify the dead prover's — ruled the inference
 * "intent exists + prover died + victim key absent => the intended P&A
 * completed" UNSOUND, because it depends on target-specific registration-
 * removal semantics.  Where the key is already gone and no new accepted
 * exclusion operation can be performed, the slice stays unreplayable.  That is
 * a deliberate loss of capacity, not a bug to be optimised away.
 */

/* Hand the caller the fencing-ATTEMPT lease it now holds. */
static void recov_fence_auth_issue(struct mxfs_recov_fence_auth *auth,
				   const struct mxfs_recov_desc *d)
{
	if (!auth)
		return;
	auth->victim_node  = d->victim_node;
	auth->victim_epoch = d->victim_epoch;
	auth->recovery_gen = d->recovery_gen;
	auth->victim_key   = d->fence_victim_key;
	auth->fence_term   = d->fence_term;
	auth->victim_slot  = d->victim_slot;
	auth->fence_blocked = (d->flags & MXFS_RECOV_F_FENCE_BLOCKED) != 0;
}

/*
 * Is this descriptor's FENCING-ATTEMPT lease ours?  Deliberately NOT
 * recov_auth_holds(): that one tests the recovery-EXECUTION lease, and the two
 * authorities are held by different nodes at different stages.  The
 * prover identity is the certificate's own fence_prover_* pair, not the owner
 * fields, so a successor that takes the attempt over cannot pass as the
 * original prover.
 */
static bool recov_fence_auth_holds(const struct mxfs_disklock_ctx *ctx,
				   const struct mxfs_recov_desc *d,
				   const struct mxfs_recov_fence_auth *auth)
{
	if (d->owner_node != ctx->local_node ||
	    !inc_eq(d->owner_epoch, ctx->epoch))
		return false;
	/*
	 * at SNAPSHOTTING the certificate's fence_prover_* bytes are
	 * already immutable (they name who PROVED exclusion) and a successor
	 * that took the attempt lease over after the prover died is the rightful
	 * holder without being the prover.  The lease there is owner_* +
	 * fence_term.  At FENCING a takeover rewrites fence_prover_* to the
	 * successor, so the prover test is the same as the owner test and stays.
	 */
	if (d->stage != MXFS_RECOV_STAGE_SNAPSHOTTING &&
	    (d->fence_prover_node != ctx->local_node ||
	     !inc_eq(d->fence_prover_epoch, ctx->epoch)))
		return false;
	if (!auth)
		return false;           /* the attempt lease is never implicit */
	/*
	 * token identity, exactly as in recov_auth_holds —
	 * recov_fence_auth_issue() copies each of these out of this descriptor, so
	 * an UNKNOWN victim incarnation must compare equal to the UNKNOWN it was
	 * issued from.  The substantive "which incarnation did we actually fence?"
	 * question is NOT asked here; it belongs to the certificate's fence_kind /
	 * fence_victim_key, which mxfs_recov_cert_proves_exclusion() checks with
	 * the cross-source comparator.
	 */
	return d->victim_slot  == auth->victim_slot &&
	       d->victim_node  == auth->victim_node &&
	       recov_tok_eq(d->victim_epoch, auth->victim_epoch) &&
	       d->recovery_gen == auth->recovery_gen &&
	       d->fence_term   == auth->fence_term;
}

/* The certificate checks of mxfs_recov_cert_proves_exclusion, with the lowest
 * stage they accept: FENCED for every gate that authorises a mutation,
 * SNAPSHOTTING only for mxfs_disklock_recovery_exclusion_durable. */
static bool recov_cert_proves_exclusion_at(const struct mxfs_recov_desc *d,
					   uint32_t fs_gen, int slot,
					   mxfs_node_id_t victim,
					   mxfs_epoch_t victim_epoch,
					   unsigned int min_stage,
					   const char **why);

bool mxfs_recov_cert_proves_exclusion(const struct mxfs_recov_desc *d,
				      uint32_t fs_gen, int slot,
				      mxfs_node_id_t victim,
				      mxfs_epoch_t victim_epoch,
				      const char **why)
{
	return recov_cert_proves_exclusion_at(d, fs_gen, slot, victim,
					      victim_epoch,
					      MXFS_RECOV_STAGE_FENCED, why);
}

static bool recov_cert_proves_exclusion_at(const struct mxfs_recov_desc *d,
					   uint32_t fs_gen, int slot,
					   mxfs_node_id_t victim,
					   mxfs_epoch_t victim_epoch,
					   unsigned int min_stage,
					   const char **why)
{
	const char *reason = NULL;

	if (!d) {
		reason = "no descriptor";
		goto no;
	}
	/*
	 * Structural validation FIRST, and against the descriptor's OWN identity
	 * fields.  recov_desc_crc() binds the payload to {fs_gen, node_id, epoch}
	 * taken from the record HEADER; recomputing it here from victim_fs_gen /
	 * victim_node / victim_epoch therefore proves two things at once — that
	 * the payload is intact, and that the descriptor's internal identity
	 * agrees with the header it was sealed against.  A payload spliced next to
	 * a different victim's header fails, and so does one whose victim_* fields
	 * were altered.
	 */
	if (d->magic != MXFS_RECOV_DESC_MAGIC) {
		reason = "descriptor magic";
		goto no;
	}
	if (d->version != MXFS_RECOV_DESC_VERSION) {
		reason = "descriptor version not exactly supported";
		goto no;
	}
	if (d->crc32c != recov_desc_crc(d->victim_fs_gen, d->victim_node,
					d->victim_epoch, d)) {
		reason = "crc / descriptor-vs-header identity mismatch";
		goto no;
	}

	/* Identity: this must be the recovery we think it is. */
	if (!victim) {
		reason = "caller named no victim";
		goto no;
	}
	if (d->victim_node != victim) {
		reason = "descriptor names a different victim node";
		goto no;
	}
	if (!d->victim_epoch) {
		reason = "descriptor carries no victim incarnation";
		goto no;
	}
	if (!inc_eq(d->victim_epoch, victim_epoch)) {
		reason = "descriptor names a different victim incarnation";
		goto no;
	}
	if (fs_gen && d->victim_fs_gen != fs_gen) {
		reason = "descriptor belongs to a different mkfs generation";
		goto no;
	}
	if (slot >= 0 && d->victim_slot != (uint16_t)slot) {
		reason = "descriptor names a different slot";
		goto no;
	}
	if (!d->recovery_gen) {
		reason = "recovery_gen is zero";
		goto no;
	}
	if (!d->slice_count || d->slice_idx >= d->slice_count) {
		reason = "slice_idx/slice_count do not name a journal slice";
		goto no;
	}

	/* State: an INTENT is not a fence (rule-1 amendment). */
	if (d->stage < min_stage) {
		reason = d->stage == MXFS_RECOV_STAGE_FENCING ?
		    "fencing ATTEMPT only -- no exclusion has been proved yet" :
		    d->stage == MXFS_RECOV_STAGE_SNAPSHOTTING ?
		    "exclusion proved but the fence-time manifest is not sealed yet" :
		    "descriptor carries no fence stage";
		goto no;
	}
	if (d->flags & MXFS_RECOV_F_QUARANTINED) {
		reason = "slice is QUARANTINED";
		goto no;
	}

	/*
	 * The certificate itself, and the question is CLASSIFICATION, not "did
	 * some attempt once prove exclusion".  A fence kind is a durable
	 * identifier of a construction contract; this build authorises replay only
	 * from a contract it still supports, because an older build having written
	 * the record is not evidence that the older build was right.  Every reader
	 * that did not mint the certificate asks the same function, so a revoked
	 * class cannot be honoured by whichever reader was not updated.
	 */
	if (!mxfs_fence_durable_kind_supported(MXFS_FENCE_RECORD_RECOVERY_DESC,
					       d->fence_kind, &reason)) {
		goto no;
	}
	if (!mxfs_fence_kind_resv_type_ok((enum mxfs_fence_kind)d->fence_kind,
					  d->fence_resv_type)) {
		/*
		 * Without a Write Exclusive reservation held at the verifying read,
		 * removing the victim's registration excludes nobody: an unreserved LU
		 * accepts writes from unregistered initiators.
		 * A SINGLE_NODE_EXCLUSIVE certificate's exclusion comes from topology
		 * (operator-asserted exclusive bdev + single-node membership), not
		 * from a reservation, so it carries no resv_type supporting fact.
		 * An EXCLUSIVE_WRITE_GATE certificate rests on exactly the
		 * single-holder Write Exclusive (1) it installed.
		 *
		 * this tested `== WR_EX_RO`, which rejected the
		 * all-registrants form (0x07) MXFS reserves from proto-gen 5 on.  The
		 * question the certificate rests on is whether the type excludes
		 * NON-REGISTRANTS, and both Write Exclusive forms do.
		 */
		reason = "reservation type at the verify does not support this fence kind";
		goto no;
	}
	if (!d->fence_victim_key) {
		reason = "certificate names no victim key";
		goto no;
	}
	if (!d->fence_prover_node || !d->fence_prover_epoch) {
		reason = "certificate names no prover incarnation";
		goto no;
	}
	if (!d->fence_term) {
		reason = "certificate carries no fencing-attempt term";
		goto no;
	}

	if (why)
		*why = "certified";
	return true;
no:
	if (why)
		*why = reason;
	return false;
}

/*
 * dl_inject_ctxlock_hold_ms: hold the context lock N ms from this (recovery)
 * context, once.  The heartbeat thread is refused and the knob stays armed,
 * because a stall on the beat's own thread measures single-thread
 * serialization, not a holder the beat waits behind.  renewed_during says
 * whether a beat landed while the lock was held (hb_last_ok_ms moved).
 */
static void dl_inject_ctxlock_hold(struct mxfs_disklock_ctx *ctx, int slot,
				   mxfs_node_id_t victim)
{
	int ms = mxfs_dl_inject_ctxlock_hold_ms;
	int pid = mxfs_pal_current_pid();
	uint64_t t0, t1, ok0, ok1;
	int left;

	if (ms <= 0)
		return;
	if (pid == ctx->hb_pid) {
		mxfs_pal_log(MXFS_LOG_WARN,
			     "mxfs: P-DL-INJECT-CTXLOCK-SKIP node %u slot %d pid=%d "
			     "-- the recovery fencing intent ran on the heartbeat "
			     "thread; not holding the lock here (still armed)",
			     ctx->local_node, ctx->local_slot, pid);
		return;
	}
	mxfs_dl_inject_ctxlock_hold_ms = 0;	/* one-shot */
	dl_ctx_lock(ctx);
	t0 = mxfs_pal_time_ms();
	ok0 = READ_ONCE(ctx->hb_last_ok_ms);
	mxfs_pal_log(MXFS_LOG_ERR,
		     "mxfs: P-DL-INJECT-CTXLOCK-HOLD node %u slot %d phase=start "
		     "ms=%d victim=%u victim_slot=%d pid=%d hb_pid=%d beat_split=%d "
		     "last_ok_age_ms=%llu -- holding the disklock context lock "
		     "from the recovery context (TEST ONLY)",
		     ctx->local_node, ctx->local_slot, ms, victim, slot, pid,
		     ctx->hb_pid, READ_ONCE(ctx->beat_split) ? 1 : 0,
		     (unsigned long long)(ok0 && t0 > ok0 ? t0 - ok0 : 0));
	for (left = ms; left > 0 && ctx->running; left -= 1000)
		mxfs_pal_sleep_ms(left > 1000 ? 1000 : left);
	t1 = mxfs_pal_time_ms();
	ok1 = READ_ONCE(ctx->hb_last_ok_ms);
	dl_ctx_unlock(ctx);
	mxfs_pal_log(MXFS_LOG_ERR,
		     "mxfs: P-DL-INJECT-CTXLOCK-HOLD node %u slot %d phase=end "
		     "held_ms=%llu renewed_during=%d last_ok_age_ms=%llu "
		     "beat_split=%d -- the context lock is released; "
		     "renewed_during=1 means a beat landed while it was held",
		     ctx->local_node, ctx->local_slot,
		     (unsigned long long)(t1 - t0), ok1 > ok0 ? 1 : 0,
		     (unsigned long long)(ok1 && t1 > ok1 ? t1 - ok1 : 0),
		     READ_ONCE(ctx->beat_split) ? 1 : 0);
}

/*
 * dl_fence_horizon: the longest window the victim on @slot can be trusting its
 * reads for after its last landed beat.  The victim's read trust is its own
 * dead window (the one it publishes) less a clock allowance
 * (auth_window_eff_ms), so its published window covers it; this node's own is
 * taken when longer.  A victim that publishes none is held to the window such
 * a peer is held to everywhere (v5_tcp_yield_monitor_window_ms).
 */
static uint64_t fence_horizon_window_ms(const struct mxfs_disklock_ctx *ctx,
					int slot)
{
	uint64_t k, w;

	k = ctx->dead_threshold;
	w = READ_ONCE(ctx->ident_obs[slot].window_ms);
	if (!w) {
		uint64_t legacy = ctx->attach_drbd ?
			MXFS_DISKLOCK_DEAD_THRESHOLD :
			MXFS_DISKLOCK_SCSI_LEGACY_DEAD_THRESHOLD;

		if (legacy > k)
			k = legacy;
	}
	k *= MXFS_DISKLOCK_HB_INTERVAL_MS;
	return w > k ? w : k;
}

/*
 * dl_fence_horizon, at the seal: wait until the victim's read trust has run
 * out by this node's clock (the horizon recorded when this node's intent
 * landed).  An attempt with no horizon recorded for this victim here counts
 * one whole window from now, which is never too short.  Interruptible: a
 * fatal signal ends the wait with -EINTR and the seal is re-driven.
 */
static int fence_horizon_wait(struct mxfs_disklock_ctx *ctx, int slot,
			      const struct mxfs_recov_fence_auth *a,
			      uint16_t fence_kind)
{
	uint64_t horizon, now, t0;
	bool known;
	/* dl_fence_horizon_unstarted: a heartbeat not yet started (a bootstrap
	 * seal from the mount path) is not an unmount */
	bool beat_at_start = READ_ONCE(ctx->running) ||
			     !READ_ONCE(mxfs_dl_fence_horizon_unstarted);

	if (!READ_ONCE(mxfs_dl_fence_horizon))
		return 0;
	/* dl_fence_horizon_stopped: the certificate proves the victim is not
	 * running, so it trusts nothing and there is nothing to wait out */
	if (READ_ONCE(mxfs_dl_fence_horizon_stopped) &&
	    (fence_kind == MXFS_FENCE_KIND_DRBD_STONITH_WITNESSED_V1 ||
	     fence_kind == MXFS_FENCE_KIND_SELF_SUCCESSION_DONE ||
	     fence_kind == MXFS_FENCE_KIND_BOOT_SUCCESSION_ABSENT)) {
		mxfs_pal_log(MXFS_LOG_INFO,
		    "disklock: P236-FENCE-HORIZON-STOPPED slot=%d victim=%u inc=%llu "
		    "kind=%u -- the certificate proves the victim is not running; "
		    "sealing without the horizon wait (dl_fence_horizon_stopped)",
		    slot, a->victim_node, (unsigned long long)a->victim_epoch,
		    fence_kind);
		return 0;
	}
	dl_ctx_lock(ctx);
	known = ctx->fence_horizon_node[slot] == a->victim_node &&
		inc_eq(ctx->fence_horizon_epoch[slot], a->victim_epoch) &&
		ctx->fence_horizon_term[slot] == a->fence_term &&
		ctx->fence_horizon_ms[slot];
	horizon = ctx->fence_horizon_ms[slot];
	dl_ctx_unlock(ctx);
	t0 = now = mxfs_pal_time_ms();
	if (!known) {
		horizon = now + fence_horizon_window_ms(ctx, slot);
		dl_ctx_lock(ctx);
		ctx->fence_horizon_ms[slot]    = horizon;
		ctx->fence_horizon_node[slot]  = a->victim_node;
		ctx->fence_horizon_epoch[slot] = a->victim_epoch;
		ctx->fence_horizon_term[slot]  = a->fence_term;
		dl_ctx_unlock(ctx);
	}
	if (now >= horizon)
		return 0;
	(void)atomic_inc_return(&mxfs_dl_fence_horizon_wait_n);
	mxfs_pal_log(MXFS_LOG_WARN,
	    "disklock: P236-FENCE-HORIZON-WAIT slot=%d victim=%u inc=%llu "
	    "wait_ms=%llu known=%d -- the victim may still trust what it read "
	    "until its last landed beat's window has run out; the seal that "
	    "authorises replay waits for that (dl_fence_horizon)",
	    slot, a->victim_node, (unsigned long long)a->victim_epoch,
	    (unsigned long long)(horizon - now), known ? 1 : 0);
	while (now < horizon) {
		uint64_t step = horizon - now;

		/* an unmount ends the wait: the seal is re-driven by whoever
		 * owns the attempt next */
		if (mxfs_pal_fatal_signal_pending() ||
		    (beat_at_start && !READ_ONCE(ctx->running))) {
			mxfs_pal_log(MXFS_LOG_WARN,
			    "disklock: P236-FENCE-HORIZON-ENDED slot=%d victim=%u "
			    "waited_ms=%llu left_ms=%llu why=%s beat_at_start=%d -- "
			    "the wait ended before the horizon; the seal is re-driven",
			    slot, a->victim_node, (unsigned long long)(now - t0),
			    (unsigned long long)(horizon - now),
			    mxfs_pal_fatal_signal_pending() ? "signal" : "unmount",
			    beat_at_start ? 1 : 0);
			return -EINTR;
		}
		mxfs_pal_sleep_ms_interruptible((uint32_t)(step > 250 ? 250 : step));
		now = mxfs_pal_time_ms();
	}
	if ((int)(now - t0) > atomic_read(&mxfs_dl_fence_horizon_max_ms))
		atomic_set(&mxfs_dl_fence_horizon_max_ms, (int)(now - t0));
	mxfs_pal_log(MXFS_LOG_WARN,
	    "disklock: P236-FENCE-HORIZON-END slot=%d victim=%u waited_ms=%llu -- "
	    "the victim's read trust has run out; sealing",
	    slot, a->victim_node, (unsigned long long)(now - t0));
	return 0;
}

int mxfs_disklock_recovery_fence_intent(struct mxfs_disklock_ctx *ctx, int slot,
					mxfs_node_id_t victim,
					mxfs_epoch_t victim_epoch,
					uint64_t victim_key,
					uint16_t slice_idx,
					uint16_t slice_count,
					uint32_t flags,
					struct mxfs_recov_fence_auth *out_auth)
{
	struct mxfs_disklock_heartbeat *cur, *want;
	const struct mxfs_recov_desc *d;
	uint64_t off;
	uint64_t conf_seen_ms = 0;      /* dl_fence_horizon */
	int rc;

	if (!ctx || !ctx->dev || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS ||
	    !victim || !victim_key || !slice_count || slice_idx >= slice_count)
		return -EINVAL;

	cur = mxfs_pal_alloc(sizeof(*cur));
	want = mxfs_pal_alloc(sizeof(*want));
	if (!cur || !want) {
		mxfs_pal_free(cur);
		mxfs_pal_free(want);
		return -ENOMEM;
	}
	off = ctx->base_offset + (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;

	dl_inject_ctxlock_hold(ctx, slot, victim);
	DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read_prio(ctx->dev, off, cur,
							 sizeof(*cur)));
	if (rc < 0)
		goto out;

	if (recov_desc_present(cur)) {
		d = recov_desc_of(cur);
		if (!d) {
			mxfs_pal_log(MXFS_LOG_ERR,
			    "disklock: P236-FENCE-UNREADABLE slot=%d victim=%u -- the slot "
			    "carries a recovery descriptor this build cannot validate; "
			    "refusing to overwrite it with a fencing intent",
			    slot, victim);
			rc = -EPROTO;
			goto out;
		}
		if (d->victim_node != victim ||
		    !inc_eq(d->victim_epoch, victim_epoch)) {
			/*
			 * this exit was silent, and the caller's
			 * P238-FENCE-NOINTENT rc=-116 line cannot say WHICH tuple the
			 * standing descriptor names.  Say it here, once per attempt.
			 */
			mxfs_pal_log(MXFS_LOG_WARN,
			    "disklock: P237-FENCE-DESC-FOREIGN slot=%d victim=%u "
			    "victim_inc=%llu desc_node=%u desc_inc=%llu stage=%u -- the "
			    "slot's standing descriptor names a different victim tuple; "
			    "not laying a second intent",
			    slot, victim, (unsigned long long)victim_epoch,
			    d->victim_node, (unsigned long long)d->victim_epoch,
			    (unsigned)d->stage);
			rc = -ESTALE;
			goto out;
		}
		if (d->stage >= MXFS_RECOV_STAGE_FENCED) {
			/* Someone already proved it.  Nothing for this prover to do. */
			rc = -EEXIST;
			goto out;
		}
		if (d->stage == MXFS_RECOV_STAGE_SNAPSHOTTING) {
			/*
			 * exclusion is PROVED and durable; what is missing is
			 * the sealed manifest.  Our own attempt lease (original prover
			 * or a SNAPSHOTTING takeover) resumes at the scan; anybody
			 * else's is busy exactly like a FENCING attempt.
			 */
			if (d->owner_node == ctx->local_node &&
			    inc_eq(d->owner_epoch, ctx->epoch)) {
				recov_fence_auth_issue(out_auth, d);
				rc = MXFS_FENCE_INTENT_SNAPSHOT_PENDING;
				goto out;
			}
			mxfs_pal_log(MXFS_LOG_WARN,
			    "disklock: P236-FENCE-ATTEMPT-BUSY slot=%d victim=%u owner=%u "
			    "term=%u stage=SNAPSHOTTING -- another survivor holds the "
			    "attempt lease and is writing the fence-time manifest; not "
			    "issuing a PREEMPT AND ABORT (exclusion is already proved)",
			    slot, victim, d->owner_node, d->fence_term);
			rc = -EBUSY;
			goto out;
		}
		/* stage == FENCING: an attempt is already recorded. */
		if (d->owner_node == ctx->local_node &&
		    inc_eq(d->owner_epoch, ctx->epoch) &&
		    d->fence_prover_node == ctx->local_node) {
			recov_fence_auth_issue(out_auth, d);
			rc = 0;             /* our own attempt — resume it */
			goto out;
		}
		mxfs_pal_log(MXFS_LOG_WARN,
		    "disklock: P236-FENCE-ATTEMPT-BUSY slot=%d victim=%u prover=%u "
		    "term=%u key=%llu -- another survivor holds the fencing-attempt "
		    "lease; not issuing a second PREEMPT AND ABORT",
		    slot, victim, d->fence_prover_node, d->fence_term,
		    (unsigned long long)d->fence_victim_key);
		rc = -EBUSY;
		goto out;
	}

	if (cur->magic != MXFS_DISKLOCK_MAGIC) {
		rc = -ENOENT;           /* zeroed: CONSUMABLE, nothing to recover */
		goto out;
	}
	if ((cur->flags != MXFS_DISKLOCK_FLAG_ACTIVE &&
	     cur->flags != MXFS_DISKLOCK_FLAG_WITHDRAWN) ||
		cur->node_id != victim || hb_gen_foreign(ctx, cur)) {
		rc = -ESTALE;
		goto out;
	}

	/*
	 * Rule 2: the victim's identity is never overwritten — only `flags`
	 * changes and the dead evict-ring bytes become the descriptor.  Note the
	 * live-victim race is FAIL-CLOSED by construction: if this node is wrong
	 * about the death, the victim's next ACTIVE heartbeat write clobbers this
	 * intent, and the certify CAS then fails because the sector no longer
	 * matches.  A live node cannot be certified as fenced by accident.
	 */
	/*
	 * — NO ZERO-INCARNATION DESCRIPTOR MAY EVER BE CREATED.
	 *
	 * D-RECOV-ZERO-EPOCH-DESCRIPTOR-AUTHORITY-UNPROVEN: a descriptor that
	 * cannot name its victim's incarnation cannot derive authority from
	 * incarnation identity, and the slot/slice-level quarantine that would be
	 * the alternative is not established.  The design-consult ruling's item 3
	 * offered a choice — prove the seven quarantine invariants, or forbid
	 * zero-epoch descriptors at CREATION.  This is the second.
	 *
	 * The only other creator, recovery_begin(), is retired (see its entry
	 * guard), so with this refusal the class becomes unconstructible rather
	 * than merely unlikely.  A sector whose ACTIVE record carries epoch 0 is
	 * a pre-incarnation-landing (pre-0.11.420) writer; treating it as a
	 * fenceable victim would publish a guard naming an incarnation nobody
	 * observed.
	 */
	if (!inc_valid(cur->epoch)) {
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P238-FENCE-ZEROINC slot=%d victim=%u -- the victim's own "
		    "record carries incarnation 0, so no certificate could ever name "
		    "what it fenced; refusing to lay a fencing intent.  This slot needs "
		    "a build that publishes a real mount incarnation (0.11.420+)",
		    slot, victim);
		rc = -EPROTO;
		goto out;
	}

	/*
	 * (D-FENCE-INTENT-ADOPTS-SECTOR-INCARNATION-0520, measured by
	 * tests/incarnation_mismatch_probe.sh nonzero on chain 61: a GUARD with
	 * victim_epoch=E2 appeared 0.5 s after the sector was rewritten E1->E2,
	 * while every survivor had declared E1 dead).  This function replaced
	 * recovery_begin() as the only descriptor creator but did NOT inherit
	 * its supersession predicate: it copied cur->epoch into the
	 * descriptor whatever the caller asked for, so a death declared for E1
	 * laid a fencing intent — and issued the PREEMPT AND ABORT of E1's
	 * frozen key — against whichever incarnation the sector carried.  On a
	 * LIVE same-node successor that is a guard on a healthy member (the
	 * exact hazard closed in begin); on anything else it is a
	 * descriptor naming an incarnation nobody observed stop, with E1's
	 * pending recovery left standing forever behind it.
	 *
	 * Same predicate as recovery_slot_status(), deliberately no weaker: a
	 * valid feature block at the CURRENT proto_gen, flags == ACTIVE (a
	 * WITHDRAWN successor is itself dead and owes its own replay), both
	 * incarnations nonzero (cur->epoch is nonzero here; victim_epoch is
	 * nonzero because fence_prove refuses inc 0 at its entry), and the two
	 * differing.  SUPERSEDED retires the caller's pending recovery; the
	 * mismatch arm refuses without touching the sector.
	 */
	if (!inc_eq(cur->epoch, victim_epoch)) {
		int fst = hb_feature_state(cur);

		if (cur->flags == MXFS_DISKLOCK_FLAG_ACTIVE &&
		    fst == MXFS_HBFEAT_OK) {
			mxfs_pal_log(MXFS_LOG_WARN,
			    "disklock: P237-FENCE-SUPERSEDED slot=%d victim=%u "
			    "victim_inc=%llu slot_inc=%llu -- the slot carries a LATER "
			    "ACTIVE incarnation of the same node: the victim reclaimed it "
			    "and its own mount recovery owns the slice; laying no intent "
			    "and retiring the pending recovery instead of guarding a LIVE "
			    "member",
			    slot, victim, (unsigned long long)victim_epoch,
			    (unsigned long long)cur->epoch);
			rc = MXFS_RECOVERY_SUPERSEDED;
			goto out;
		}
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P237-FENCE-INC-MISMATCH slot=%d victim=%u "
		    "victim_inc=%llu slot_inc=%llu flags=0x%x featstate=%d -- the slot "
		    "no longer carries the incarnation this prover was asked to fence "
		    "and this is NOT a provable supersession; laying no intent",
		    slot, victim, (unsigned long long)victim_epoch,
		    (unsigned long long)cur->epoch, cur->flags, fst);
		rc = -ESTALE;
		goto out;
	}

	/*
	 * dl_fence_horizon, whatever dl_death_cas_confirm says: the intent below
	 * expects exactly this record, and when it is the one the declaring
	 * confirm read saw, its stamp was first seen here at death_conf_seen_ms.
	 */
	dl_ctx_lock(ctx);
	if (ctx->death_conf_valid[slot] &&
	    ctx->death_conf_node[slot] == victim &&
	    inc_eq(ctx->death_conf_epoch[slot], victim_epoch) &&
	    cur->timestamp_ms == ctx->death_conf_ts[slot])
		conf_seen_ms = ctx->death_conf_seen_ms[slot];
	dl_ctx_unlock(ctx);
	/*
	 * A death with no confirm image (a TCP death, a member gone): the
	 * heartbeat monitor reads this record every pass too, and when the stamp
	 * the intent expects is the one it last tracked, its last_change_ms is a
	 * time after a read that had already seen that stamp.  For a victim that
	 * died, that is close to its death, so the seal waits little past the
	 * intent; a victim that beat since shows another stamp here, and the
	 * horizon counts from the intent as before.
	 */
	if (!conf_seen_ms) {
		const struct mxfs_disklock_node_track *nt = &ctx->node_track[slot];
		uint64_t chg = READ_ONCE(nt->last_change_ms);

		if (chg && READ_ONCE(nt->last_timestamp) == cur->timestamp_ms &&
		    inc_eq(READ_ONCE(nt->last_epoch), victim_epoch))
			conf_seen_ms = chg;
	}

	/*
	 * dl_death_cas_confirm: a death declared on the count is decided by the
	 * record its confirm read saw.  The victim's own live record under the
	 * same incarnation with a stamp that moved since says it beat again: lay
	 * nothing, and the death is abandoned.  An unchanged stamp lets the intent
	 * go on, expecting exactly this record, so a beat landing from here on
	 * makes it miscompare and the re-drive lands here.
	 */
	if (READ_ONCE(mxfs_dl_death_cas_confirm) &&
	    cur->flags == MXFS_DISKLOCK_FLAG_ACTIVE) {
		bool have;
		uint64_t cts;

		dl_ctx_lock(ctx);
		have = ctx->death_conf_valid[slot] &&
		       ctx->death_conf_node[slot] == victim &&
		       inc_eq(ctx->death_conf_epoch[slot], victim_epoch);
		cts = ctx->death_conf_ts[slot];
		/*
		 * The confirm stamp is KEPT: every re-drive of this death (the
		 * replayer's P238-FENCE-REDRIVE, a fence retry) must keep finding
		 * the victim alive.  Dropping it here made the next re-drive lay
		 * the intent on a fresh read and fence a node that had beaten
		 * again and been readmitted (lapq_deep2 line 1, 2026-11-28: the
		 * replay's 30 s retry fenced it 37 s after its readmission).  A
		 * new declaration of this slot sets the stamp afresh.
		 */
		dl_ctx_unlock(ctx);
		if (have && cur->timestamp_ms != cts) {
			mxfs_pal_log(MXFS_LOG_WARN,
			    "disklock: P236-FENCE-VICTIM-ALIVE slot=%d victim=%u inc=%llu "
			    "confirm_ts=%llu now_ts=%llu -- the victim's record moved "
			    "since the confirm read that declared its death: it beat "
			    "again under the same incarnation, so no intent is laid and "
			    "the death is abandoned (dl_death_cas_confirm)",
			    slot, victim, (unsigned long long)victim_epoch,
			    (unsigned long long)cts,
			    (unsigned long long)cur->timestamp_ms);
			rc = MXFS_FENCE_INTENT_VICTIM_ALIVE;
			goto out;
		}
	}

	*want = *cur;
	want->flags = MXFS_DISKLOCK_FLAG_RECOVERY_GUARD;
	memset(&want->recov, 0, sizeof(want->recov));
	want->recov.desc.magic           = MXFS_RECOV_DESC_MAGIC;
	want->recov.desc.version         = MXFS_RECOV_DESC_VERSION;
	want->recov.desc.stage           = MXFS_RECOV_STAGE_FENCING;
	want->recov.desc.victim_epoch    = cur->epoch;
	want->recov.desc.owner_epoch     = ctx->epoch;
	want->recov.desc.recovery_gen    = 1;   /* constant across takeover; see
											 * recovery_begin() for why it is
											 * not a counter */
	want->recov.desc.owner_stamp_ms  = recov_stamp_after(0);
	want->recov.desc.victim_node     = victim;
	want->recov.desc.owner_node      = ctx->local_node;
	want->recov.desc.victim_fs_gen   = cur->fs_gen;
	want->recov.desc.flags           = flags |
	    (cur->flags == MXFS_DISKLOCK_FLAG_WITHDRAWN ?
		 MXFS_RECOV_F_VICTIM_WITHDREW : 0) |
		(hb_victim_snlocal(cur) ? MXFS_RECOV_F_VICTIM_SNLOCAL : 0) |
		(hb_victim_adopted(cur) ? MXFS_RECOV_F_VICTIM_ADOPTED : 0);   /* */
	want->recov.desc.victim_slot     = (uint16_t)slot;
	recov_desc_set_owner_slot(ctx, &want->recov.desc);    /* */
	want->recov.desc.slice_idx       = slice_idx;
	want->recov.desc.slice_count     = slice_count;
	want->recov.desc.stage_seq       = 1;
	/*
	 * owner_term stays 0: this is the fencing-ATTEMPT lease, not the
	 * recovery-EXECUTION lease.  Nothing may be executed under it, and
	 * recovery_advance()/refresh() refuse a pre-FENCED descriptor outright so
	 * an intent cannot be walked up the milestone ladder.
	 */
	want->recov.desc.owner_term      = 0;
	/* Attempt state in the certificate bytes.  fence_kind stays NONE and
	 * fence_resv_type stays 0, which is what makes this read as "not
	 * certified" on every gate. */
	want->recov.desc.fence_kind      = MXFS_FENCE_KIND_NONE;
	want->recov.desc.fence_resv_type = 0;
	want->recov.desc.fence_victim_key  = victim_key;
	want->recov.desc.fence_prover_epoch = ctx->epoch;
	want->recov.desc.fence_stamp_ms  = mxfs_pal_time_ms();
	want->recov.desc.fence_prover_node = ctx->local_node;
	want->recov.desc.fence_pr_gen    = 0;
	want->recov.desc.fence_term      = 1;
	recov_desc_seal(want);

	/* TEST ONLY, see dl_fence_preintent_hold_ms */
	if (unlikely(READ_ONCE(mxfs_dl_fence_preintent_hold_ms) > 0)) {
		int hold = __atomic_exchange_n(&mxfs_dl_fence_preintent_hold_ms, 0,
					       __ATOMIC_SEQ_CST);

		if (hold > 0) {
			mxfs_pal_log(MXFS_LOG_WARN,
			    "disklock: P236-FENCE-PREINTENT-HOLD slot=%d victim=%u "
			    "prover=%u ts=%llu ms=%d -- TEST ONLY: the victim's record "
			    "was read and the intent is built, its compare-and-write "
			    "held so a victim whose storage returns can beat first",
			    slot, victim, ctx->local_node,
			    (unsigned long long)cur->timestamp_ms, hold);
			mxfs_pal_sleep_ms_interruptible((uint32_t)hold);
			mxfs_pal_log(MXFS_LOG_WARN,
			    "disklock: P236-FENCE-PREINTENT-HOLD-END slot=%d victim=%u "
			    "-- TEST ONLY: the intent's compare-and-write is issued now, "
			    "expecting the record read before the hold",
			    slot, victim);
		}
	}

	rc = recov_cas_durable(ctx, slot, cur, want);
	/*
	 * dl_death_cas_confirm, the loser's side at the intent itself: the
	 * compare-and-write missed because the record moved after the read
	 * above.  If what moved it is the victim's own beat (same node, same
	 * incarnation, ACTIVE, a stamp other than the confirm read's), the
	 * victim won the race and the death is abandoned HERE, with the negative
	 * return, so the death path neither marks the node dead nor starts a
	 * slice recovery.  Answering -EAGAIN instead (a non-durable intent, to be
	 * re-driven) let the death path note the node dead in membership and
	 * elect a replayer for the slice of a node that was beating again.
	 */
	if (rc == -EAGAIN && READ_ONCE(mxfs_dl_death_cas_confirm)) {
		bool have;
		uint64_t cts;
		int rr;

		dl_ctx_lock(ctx);
		have = ctx->death_conf_valid[slot] &&
		       ctx->death_conf_node[slot] == victim &&
		       inc_eq(ctx->death_conf_epoch[slot], victim_epoch);
		cts = ctx->death_conf_ts[slot];
		dl_ctx_unlock(ctx);
		DL_READ_NOLOCK(ctx, rr = mxfs_pal_bdev_read_prio(ctx->dev, off, cur,
								 sizeof(*cur)));
		if (have && rr >= 0 && cur->magic == MXFS_DISKLOCK_MAGIC &&
		    cur->flags == MXFS_DISKLOCK_FLAG_ACTIVE &&
		    cur->node_id == victim && inc_eq(cur->epoch, victim_epoch) &&
		    cur->timestamp_ms != cts) {
			mxfs_pal_log(MXFS_LOG_WARN,
			    "disklock: P236-FENCE-VICTIM-ALIVE slot=%d victim=%u inc=%llu "
			    "confirm_ts=%llu now_ts=%llu at=intent-caw -- the intent's "
			    "compare-and-write missed because the victim beat first under "
			    "the same incarnation; no intent was laid and the death is "
			    "abandoned (dl_death_cas_confirm)",
			    slot, victim, (unsigned long long)victim_epoch,
			    (unsigned long long)cts,
			    (unsigned long long)cur->timestamp_ms);
			rc = MXFS_FENCE_INTENT_VICTIM_ALIVE;
			goto out;
		}
		/*
		 * The record moved and could not be read back (or what came back
		 * is not a record): it may be the victim's own beat, so this is
		 * no proof the victim is gone.  Answered as a non-durable intent,
		 * the death path retired the node in membership and started a
		 * slice recovery that a later re-drive, finding the moved stamp,
		 * abandoned -- leaving a readmitted member retired.  Undecided:
		 * nothing laid, decided again later.
		 */
		if (have && (rr < 0 || cur->magic != MXFS_DISKLOCK_MAGIC)) {
			mxfs_pal_log(MXFS_LOG_WARN,
			    "disklock: P236-FENCE-UNDECIDED slot=%d victim=%u inc=%llu "
			    "read_rc=%d at=intent-caw -- the intent's compare-and-write "
			    "missed and the record could not be read back, so whether the "
			    "victim beat first is unknown; nothing laid, the death is "
			    "decided again later (dl_death_cas_confirm)",
			    slot, victim, (unsigned long long)victim_epoch, rr);
			rc = MXFS_FENCE_INTENT_UNDECIDED;
			goto out;
		}
	}
	if (rc == 0) {
		uint64_t now = mxfs_pal_time_ms();
		uint64_t base = now;

		/* dl_fence_horizon: the first read here that saw the stamp the
		 * intent expected — the confirm read's, when the intent expected
		 * the confirmed record, else this one (it landed, so the read it
		 * expected was no later than now) */
		if (conf_seen_ms && conf_seen_ms < now)
			base = conf_seen_ms;
		dl_ctx_lock(ctx);
		/* a WITHDRAWN victim wrote that stamp after its own shutdown,
		 * which already ended its reads: nothing to wait out */
		ctx->fence_horizon_ms[slot]    =
		    cur->flags == MXFS_DISKLOCK_FLAG_WITHDRAWN ? now :
		    base + fence_horizon_window_ms(ctx, slot);
		ctx->fence_horizon_node[slot]  = victim;
		ctx->fence_horizon_epoch[slot] = victim_epoch;
		ctx->fence_horizon_term[slot]  = want->recov.desc.fence_term;
		dl_ctx_unlock(ctx);
		recov_fence_auth_issue(out_auth, &want->recov.desc);
		mxfs_pal_log(MXFS_LOG_DEBUG,
		    "disklock: P236-FENCE-INTENT slot=%d victim=%u epoch=%llu key=%llu "
		    "slice=%u/%u prover=%u term=1 -- fencing intent is DURABLE; the "
		    "PREEMPT AND ABORT may now be issued.  This authorises NOTHING: "
		    "no replay, no purge, no manifest work, no zeroing",
		    slot, victim, (unsigned long long)cur->epoch,
		    (unsigned long long)victim_key, slice_idx, slice_count,
		    ctx->local_node);
		/* TEST ONLY, see dl_fence_postintent_pause_ms: park here so this
		 * prover can be killed with its attempt standing and nothing issued
		 * under it. */
		if (mxfs_dl_fence_postintent_pause_ms > 0) {
			mxfs_pal_log(MXFS_LOG_WARN,
			    "disklock: P236-FENCE-INTENT-HOLD slot=%d victim=%u prover=%u "
			    "ms=%d -- TEST ONLY: the intent is durable and NOTHING has been "
			    "issued under it; holding here so this prover can die with the "
			    "fencing attempt still standing",
			    slot, victim, ctx->local_node,
			    mxfs_dl_fence_postintent_pause_ms);
			/* INTERRUPTIBLE: an uninterruptible hold of this length would
			 * park a kernel task in D state for its whole duration. */
			mxfs_pal_sleep_ms_interruptible(
			    (uint32_t)mxfs_dl_fence_postintent_pause_ms);
			mxfs_pal_log(MXFS_LOG_WARN,
			    "disklock: P236-FENCE-INTENT-RESUME slot=%d victim=%u -- "
			    "proceeding to issue the PREEMPT AND ABORT",
			    slot, victim);
		}
	} else
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P236-FENCE-INTENT-FAIL slot=%d victim=%u rc=%d -- the "
		    "intent is NOT durable; the fence must not be issued (a P&A whose "
		    "result cannot be recorded destroys this slice's only route to "
		    "recovery: the victim key is consumed and no successor can prove "
		    "exclusion)",
		    slot, victim, rc);
out:
	mxfs_pal_free(cur);
	mxfs_pal_free(want);
	return rc;
}

void mxfs_disklock_death_conf_drop(struct mxfs_disklock_ctx *ctx, int slot)
{
	if (!ctx || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS)
		return;
	dl_ctx_lock(ctx);
	ctx->death_conf_valid[slot] = false;
	dl_ctx_unlock(ctx);
}

int mxfs_disklock_recovery_fence_mark_blocked(struct mxfs_disklock_ctx *ctx,
					      int slot,
					      const struct mxfs_recov_fence_auth *auth)
{
	struct mxfs_disklock_heartbeat *cur, *want;
	const struct mxfs_recov_desc *d;
	uint64_t off;
	int rc;

	if (!ctx || !ctx->dev || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS || !auth)
		return -EINVAL;

	cur = mxfs_pal_alloc(sizeof(*cur));
	want = mxfs_pal_alloc(sizeof(*want));
	if (!cur || !want) {
		mxfs_pal_free(cur);
		mxfs_pal_free(want);
		return -ENOMEM;
	}
	off = ctx->base_offset + (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;

	DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read_prio(ctx->dev, off, cur,
							 sizeof(*cur)));
	if (rc < 0)
		goto out;

	d = recov_desc_of(cur);
	if (!d) {
		rc = recov_desc_present(cur) ? -EPROTO : -ESTALE;
		goto out;
	}
	if (d->stage >= MXFS_RECOV_STAGE_FENCED) {
		rc = -EEXIST;
		goto out;
	}
	if (d->stage != MXFS_RECOV_STAGE_FENCING) {
		rc = -EPROTO;
		goto out;
	}
	if (!recov_fence_auth_holds(ctx, d, auth)) {
		rc = -EBUSY;
		goto out;
	}
	if (d->flags & MXFS_RECOV_F_FENCE_BLOCKED) {
		rc = 0;                 /* already published — idempotent, no write */
		goto out;
	}

	*want = *cur;
	want->recov.desc.flags          = d->flags | MXFS_RECOV_F_FENCE_BLOCKED;
	want->recov.desc.fence_stamp_ms = mxfs_pal_time_ms();
	recov_desc_seal(want);

	rc = recov_cas_durable(ctx, slot, cur, want);
	if (rc == 0 && (d->flags & MXFS_RECOV_F_FENCE_CMD_MAY_HAVE_RUN))
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P304-FENCE-BLOCKED-DURABLE slot=%d victim=%u prover=%u "
		    "term=%u cmd_may_have_run=1 -- RECOVERY_BLOCKED is on the "
		    "platter: this term's fence command may have run and the "
		    "attempt cannot certify it (the target did not state the "
		    "retirement class, or the command's outcome was never "
		    "established), and nothing re-drives it; the intent stays "
		    "FENCING under the same lease",
		    slot, d->victim_node, ctx->local_node, d->fence_term);
	else if (rc == 0)
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P304-FENCE-BLOCKED-DURABLE slot=%d victim=%u prover=%u "
		    "term=%u -- RECOVERY_BLOCKED is on the platter: the standing "
		    "fencing attempt proved nothing across its bounded series and is "
		    "re-driven slowly from here; the intent stays FENCING under the "
		    "same lease",
		    slot, d->victim_node, ctx->local_node, d->fence_term);
	else
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P304-FENCE-BLOCKED-DURABLE-FAIL slot=%d victim=%u "
		    "rc=%d -- the blocked verdict could not be made durable; it stays "
		    "in this node's memory and debugfs only",
		    slot, d->victim_node, rc);
out:
	mxfs_pal_free(cur);
	mxfs_pal_free(want);
	return rc;
}

int mxfs_disklock_recovery_fence_arm_submit(struct mxfs_disklock_ctx *ctx,
					    int slot,
					    const struct mxfs_recov_fence_auth *auth)
{
	struct mxfs_disklock_heartbeat *cur, *want;
	const struct mxfs_recov_desc *d;
	uint64_t off;
	int rc;

	if (!ctx || !ctx->dev || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS || !auth)
		return -EINVAL;

	cur = mxfs_pal_alloc(sizeof(*cur));
	want = mxfs_pal_alloc(sizeof(*want));
	if (!cur || !want) {
		mxfs_pal_free(cur);
		mxfs_pal_free(want);
		return -ENOMEM;
	}
	off = ctx->base_offset + (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;

	DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read_prio(ctx->dev, off, cur,
							 sizeof(*cur)));
	if (rc < 0)
		goto out;

	d = recov_desc_of(cur);
	if (!d) {
		rc = recov_desc_present(cur) ? -EPROTO : -ESTALE;
		goto out;
	}
	if (d->stage >= MXFS_RECOV_STAGE_FENCED) {
		rc = -EEXIST;
		goto out;
	}
	if (d->stage != MXFS_RECOV_STAGE_FENCING) {
		rc = -EPROTO;
		goto out;
	}
	if (!recov_fence_auth_holds(ctx, d, auth)) {
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P304-FENCE-ARM-LEASE-LOST slot=%d victim=%u prover=%u "
		    "term=%u -- the fencing-attempt lease is no longer ours; no command "
		    "may be submitted under it",
		    slot, d->victim_node, d->fence_prover_node, d->fence_term);
		rc = -EBUSY;
		goto out;
	}
	if (d->flags & MXFS_RECOV_F_FENCE_CMD_MAY_HAVE_RUN) {
		/*
		 * Already armed — idempotent, no write.  Said out loud since 0.89.63,
		 * because a command that completes a re-driven attempt must be
		 * shown to have a boundary of its own: this IS that boundary, the
		 * one this attempt made and was not told about.
		 */
		mxfs_pal_log(MXFS_LOG_WARN,
		    "disklock: P304-FENCE-ARM-STANDING slot=%d victim=%u prover=%u "
		    "term=%u -- the command-submission boundary of this attempt is "
		    "already durable; proceeding under it without a second write",
		    slot, d->victim_node, ctx->local_node, d->fence_term);
		rc = 0;
		goto out;
	}

	*want = *cur;
	want->recov.desc.flags          = d->flags |
					  MXFS_RECOV_F_FENCE_CMD_MAY_HAVE_RUN;
	want->recov.desc.fence_stamp_ms = mxfs_pal_time_ms();
	recov_desc_seal(want);

	rc = recov_cas_durable(ctx, slot, cur, want);
	if (rc == 0)
		mxfs_pal_log(MXFS_LOG_DEBUG,
		    "disklock: P304-FENCE-ARM slot=%d victim=%u prover=%u term=%u -- "
		    "the command-submission boundary is DURABLE.  From this point a "
		    "PREEMPT-family command MAY have reached the target, so no reader "
		    "may treat this attempt as 'nothing was submitted' again",
		    slot, d->victim_node, ctx->local_node, d->fence_term);
	else
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P304-FENCE-ARM-FAIL slot=%d victim=%u rc=%d -- the "
		    "command-submission boundary is NOT durable, so the command must "
		    "NOT be issued: a preempt nobody can later tell happened is "
		    "indistinguishable from one that did not",
		    slot, d->victim_node, rc);
out:
	mxfs_pal_free(cur);
	mxfs_pal_free(want);
	return rc;
}

int mxfs_disklock_recovery_fence_retryable(struct mxfs_disklock_ctx *ctx,
					   int slot,
					   mxfs_node_id_t *out_victim,
					   mxfs_epoch_t *out_epoch,
					   uint32_t *out_term)
{
	struct mxfs_disklock_heartbeat *cur;
	uint64_t off;
	int rc;

	if (!ctx || !ctx->dev || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS)
		return -EINVAL;

	cur = mxfs_pal_alloc(sizeof(*cur));
	if (!cur)
		return -ENOMEM;
	off = ctx->base_offset + (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;

	DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read_prio(ctx->dev, off, cur,
							 sizeof(*cur)));
	if (rc >= 0)
		rc = mxfs_disklock_recovery_fence_retryable_rec(ctx, cur, out_victim,
								 out_epoch, out_term);
	mxfs_pal_free(cur);
	return rc;
}

/*
 * The whole heartbeat table in one read, under ctx->lock as a single-slot read
 * is: the fence-retry sweep asks every slot, and one command per slot held the
 * context lock for a device-queue wait each time, 64 in a row, so under
 * sustained I/O the heartbeat waited behind the sweep for its own slot copies
 * and its beat (measured 8 nodes: lockwait 0.3-2.1 s per monitor pass, holder
 * mxfs_disklock_recovery_fence_retryable).  buf holds MXFS_DISKLOCK_HB_SIZE
 * bytes from the I/O allocator.
 *
 * Nor does the one read hold ctx->lock (mxfs_dl_sweep_table_unlocked).  Held,
 * the lock was taken for the read's whole wait in the device queue, 1.1-1.5 s
 * under sustained I/O at 8 nodes, and the heartbeat's monitor pass waited that
 * long behind it before its own slots (P-HB-MONSLOW lockwait_ms=1282-1511
 * max_holder=mxfs_disklock_read_hb_table on 3 of 8 nodes in one pass, two of
 * them suspended 4 s later with no beat landed in the lease).  The read is a
 * READ(16) into the caller's buffer, and the caller reads only the copy; no
 * context field is touched until the records are evaluated, which needs no
 * lock either (mxfs_disklock_recovery_fence_retryable_rec).
 */
int mxfs_disklock_read_hb_table(struct mxfs_disklock_ctx *ctx, void *buf)
{
	bool locked = !READ_ONCE(mxfs_dl_sweep_table_unlocked);
	int rc;

	if (!ctx || !ctx->dev || !buf)
		return -EINVAL;
	(void)atomic_inc_return(&mxfs_dl_sweep_table_reads_n);
	if (locked)
		dl_ctx_lock(ctx);
	rc = mxfs_pal_bdev_read_prio(ctx->dev, ctx->base_offset, buf,
				     MXFS_DISKLOCK_HB_SIZE);
	if (locked)
		dl_ctx_unlock(ctx);
	return rc;
}

/* the plan and outcome of one sweep's slot reads; too big for the stack */
struct dl_sweep_reads {
	uint64_t off[MXFS_DISKLOCK_HB_SLOTS];
	uint32_t len[MXFS_DISKLOCK_HB_SLOTS];
	uint8_t *buf[MXFS_DISKLOCK_HB_SLOTS];
	int      rc[MXFS_DISKLOCK_HB_SLOTS];
	int      first[MXFS_DISKLOCK_HB_SLOTS];
	int      nslots[MXFS_DISKLOCK_HB_SLOTS];
};

/* Contract in disklock.h (dl_sweep_slot_reads above says why). */
int mxfs_disklock_read_hb_table_slots(struct mxfs_disklock_ctx *ctx,
				      void *buf, uint64_t *ok_slots)
{
	struct dl_sweep_reads *w;
	uint64_t empty, ok = 0, t0, tr = 0, wall;
	int s, c, k = 0, rc, first_ok = 0, reread = 0, reread_bad = 0, nok = 0;
	bool pool = false;

	*ok_slots = 0;
	if (!ctx || !ctx->dev || !buf)
		return -EINVAL;
	if (READ_ONCE(mxfs_dl_sweep_slot_reads) && ctx->hbio &&
	    READ_ONCE(mxfs_hb_io_bound_ms)) {
		/* a pool that started no worker is left stopped (hbio_start),
		 * and hb_io_read_many then runs the batch serially here */
		mxfs_pal_mutex_lock(ctx->hbio->lock);
		pool = !ctx->hbio->stop;
		mxfs_pal_mutex_unlock(ctx->hbio->lock);
	}
	if (!pool) {
		/* the control, and without a running pool (whose absence would
		 * make the batch 64 serial reads on this thread): one command */
		rc = mxfs_disklock_read_hb_table(ctx, buf);
		if (rc == 0)
			*ok_slots = ~0ULL;
		return rc;
	}
	w = mxfs_pal_alloc(sizeof(*w));
	if (!w)
		return -ENOMEM;
	(void)atomic_inc_return(&mxfs_dl_sweep_table_reads_n);
	/*
	 * One command per slot; a slot the last sweep read holding no record
	 * joins a run of such slots right before it.  No node beats in an empty
	 * slot, so a run can meet only a joiner's claim of one of its slots, once.
	 * A stale mask changes only how the reads are cut, never what is read.
	 */
	empty = READ_ONCE(ctx->sweep_empty);
	for (s = 0; s < MXFS_DISKLOCK_HB_SLOTS; s++) {
		if (k && (empty & (1ULL << s)) &&
		    (empty & (1ULL << w->first[k - 1])) &&
		    w->first[k - 1] + w->nslots[k - 1] == s) {
			w->nslots[k - 1]++;
			w->len[k - 1] += MXFS_DISKLOCK_RECORD_SIZE;
			continue;
		}
		w->first[k] = s;
		w->nslots[k] = 1;
		w->off[k] = ctx->base_offset +
			    (uint64_t)s * MXFS_DISKLOCK_RECORD_SIZE;
		w->buf[k] = (uint8_t *)buf + (size_t)s * MXFS_DISKLOCK_RECORD_SIZE;
		w->len[k] = MXFS_DISKLOCK_RECORD_SIZE;
		k++;
	}
	t0 = mxfs_pal_time_ms();
	first_ok = hb_io_read_many(ctx, k, w->off, w->len, w->buf, w->rc, true);
	/*
	 * A command not answered within the pool's bound, or not issued because
	 * the pool was full, is read again here, one after another and without
	 * the context lock, into its own place in buf: the caller's per-slot
	 * fallback holds ctx->lock across the device wait (DL_READ_NOLOCK with
	 * beat_split off), so every slot late under load would put the beat
	 * behind a locked read, the convoy mxfs_disklock_read_hb_table's comment
	 * measured.  A late command still owns its own buffer, never buf.  Only
	 * a command that fails here too leaves its slots unread, out of
	 * *ok_slots, and the caller reads those on its own as it does after a
	 * failed table read; nothing is judged from an unread slot's bytes.
	 */
	if (first_ok < k) {
		uint64_t r0 = mxfs_pal_time_ms();

		for (c = 0; c < k; c++) {
			if (w->rc[c] == 0)
				continue;
			reread++;
			w->rc[c] = mxfs_pal_bdev_read_prio(ctx->dev, w->off[c],
							   w->buf[c], w->len[c]);
			if (w->rc[c] > 0)
				w->rc[c] = 0;
			if (w->rc[c] != 0)
				reread_bad++;
		}
		tr = mxfs_pal_time_ms() - r0;
	}
	for (c = 0; c < k; c++) {
		if (w->rc[c] != 0)
			continue;
		for (s = w->first[c]; s < w->first[c] + w->nslots[c]; s++) {
			const struct mxfs_disklock_heartbeat *h = (const void *)
				((const uint8_t *)buf +
				 (size_t)s * MXFS_DISKLOCK_RECORD_SIZE);

			ok |= 1ULL << s;
			nok++;
			if (h->magic != MXFS_DISKLOCK_MAGIC)
				empty |= 1ULL << s;
			else
				empty &= ~(1ULL << s);
		}
	}
	WRITE_ONCE(ctx->sweep_empty, empty);
	wall = mxfs_pal_time_ms() - t0;
	/* one line per sweep with the switch at 1, for grading the arm */
	mxfs_pal_log(MXFS_LOG_INFO,
		     "mxfs: P-SWEEP-SLOT-READS node %u slot %d cmds=%d "
		     "pool_ok=%d reread=%d reread_failed=%d slots_ok=%d "
		     "reread_ms=%llu wall_ms=%llu -- the fence-retry sweep's "
		     "slot reads; a reread command was late or not issued on "
		     "the pool and read again without the context lock",
		     ctx->local_node, ctx->local_slot, k, first_ok, reread,
		     reread_bad, nok, (unsigned long long)tr,
		     (unsigned long long)wall);
	mxfs_pal_free(w);
	*ok_slots = ok;
	return ok == ~0ULL ? 0 : -EIO;
}

/* Contract in disklock.h.  The table read takes no context lock, as
 * mxfs_disklock_read_hb_table does not by default: the copy is the caller's
 * and no context field is touched until its records are judged.  Several of
 * these scans run before any disklock context exists (the transport census,
 * the same-boot scan, the bootstrap scan), so it reads the device directly. */
void mxfs_disklock_hbscan_begin(struct mxfs_disklock_hbscan *s,
				mxfs_bdev_t *dev, uint64_t base_offset,
				int phase, const char *who)
{
	int on;

	memset(s, 0, sizeof(*s));
	s->phase = phase;
	s->who = who;
	s->tbl_rc = -EOPNOTSUPP;
	s->t0 = mxfs_pal_time_ms();
	switch (phase) {
	case MXFS_HBSCAN_PRELUDE:
		on = READ_ONCE(mxfs_dl_prelude_table_read);
		break;
	case MXFS_HBSCAN_CLAIM:
		on = READ_ONCE(mxfs_dl_claim_table_read);
		break;
	case MXFS_HBSCAN_GATE:
		on = READ_ONCE(mxfs_dl_gate_table_read);
		break;
	default:
		on = 0;
		break;
	}
	s->on = on;
	s->has_dev = dev ? 1 : 0;
	s->plain_rc = 1;
	if (!on || !dev)
		return;
	s->tbl = mxfs_pal_alloc_io(MXFS_DISKLOCK_HB_SIZE);
	if (!s->tbl) {
		s->tbl_rc = -ENOMEM;
		return;
	}
	s->tbl_rc = mxfs_pal_bdev_read_prio(dev, base_offset, s->tbl,
					    MXFS_DISKLOCK_HB_SIZE);
	if (s->tbl_rc < 0) {
		/* diagnostic only: does a plain read of the same range work?
		 * (P-HBSCAN plain_rc; the copy is discarded either way) */
		s->plain_rc = mxfs_pal_bdev_read(dev, base_offset, s->tbl,
						 MXFS_DISKLOCK_HB_SIZE);
		/* the caller's per-slot reads judge every slot, as before */
		mxfs_pal_free_io(s->tbl);
		s->tbl = NULL;
	}
}

void mxfs_disklock_hbscan_end(struct mxfs_disklock_hbscan *s)
{
	static atomic_t p_hbscan_n = ATOMIC_INIT(0);
	static const char *const phase_name[] = { "prelude", "claim", "gate" };

	(void)atomic_inc_return(&mxfs_dl_hbscan_n);
	if (atomic_inc_return(&p_hbscan_n) <= 1000)
		mxfs_pal_log(MXFS_LOG_INFO,
			     "mxfs: P-HBSCAN phase=%s scan=%s table=%d table_rc=%d "
			     "slot_reads=%d ms=%llu on=%d dev=%d plain_rc=%d -- one "
			     "mount-path scan of the heartbeat records "
			     "(dl_%s_table_read)",
			     s->phase >= 0 && s->phase < 3 ? phase_name[s->phase] : "?",
			     s->who ? s->who : "?", s->tbl ? 1 : 0, s->tbl_rc,
			     s->slot_reads,
			     (unsigned long long)(mxfs_pal_time_ms() - s->t0),
			     s->on, s->has_dev, s->plain_rc,
			     s->phase >= 0 && s->phase < 3 ? phase_name[s->phase] : "?");
	if (s->tbl)
		mxfs_pal_free_io(s->tbl);
	s->tbl = NULL;
}

/* mxfs_disklock_recovery_fence_retryable's answer for one slot's record
 * already read (the record of that slot, from mxfs_disklock_read_hb_table). */
int mxfs_disklock_recovery_fence_retryable_rec(struct mxfs_disklock_ctx *ctx,
					       const void *rec,
					       mxfs_node_id_t *out_victim,
					       mxfs_epoch_t *out_epoch,
					       uint32_t *out_term)
{
	const struct mxfs_disklock_heartbeat *cur = rec;
	const struct mxfs_recov_desc *d;
	int rc, ans = 0;

	if (!ctx || !cur)
		return -EINVAL;

	d = recov_desc_of(cur);
	if (!d) {
		/* No descriptor, or one we cannot validate.  Neither is a retryable
		 * attempt of ours, and "cannot validate" must not read as "no". */
		rc = recov_desc_present(cur) ? -EPROTO : 0;
		goto out;
	}
	rc = 0;
	if (d->stage == MXFS_RECOV_STAGE_SNAPSHOTTING) {
		/*
		 * our own attempt lease at SNAPSHOTTING is ALWAYS
		 * re-drivable — nothing is submitted to the target there, only the
		 * idempotent scan+seal, and leaving it standing parks the slice
		 * forever.  (The fence-retry worker re-enters v5_pr_fence_prove,
		 * whose fence_intent resumes at the scan.)
		 */
		if (d->owner_node != ctx->local_node ||
		    !inc_eq(d->owner_epoch, ctx->epoch))
			goto out;
		if (out_victim)
			*out_victim = d->victim_node;
		if (out_epoch)
			*out_epoch = d->victim_epoch;
		ans = 1;
		goto out;
	}
	if (d->stage != MXFS_RECOV_STAGE_FENCING)
		goto out;
	if (d->fence_prover_node != ctx->local_node ||
	    !inc_eq(d->fence_prover_epoch, ctx->epoch))
		goto out;               /* somebody else's attempt; takeover, not retry */
	if (out_victim)
		*out_victim = d->victim_node;
	if (out_epoch)
		*out_epoch = d->victim_epoch;
	if (out_term)
		*out_term = d->fence_term;
	/*
	 * 0.89.63: OUR attempt with the submission boundary durable.  The platter
	 * cannot say whether a command was issued under that arm — it is written
	 * before the command so that a crash reads conservatively — so the answer
	 * is neither "re-drive" nor "not ours": it is "ours, armed", and the caller
	 * owns the memory that says whether this incarnation ever crossed the
	 * boundary under it.  Answering 0 here was measured (s133c3, s138m): an
	 * arm whose CAS landed and was reported failed was disarmed as somebody
	 * else's ambiguity and never revisited, and the prover's own mount blocked
	 * behind the victim's frozen grants.
	 */
	if (d->flags & MXFS_RECOV_F_FENCE_CMD_MAY_HAVE_RUN) {
		ans = 2;
		goto out;
	}
	ans = 1;
out:
	return rc < 0 ? rc : ans;
}

int mxfs_disklock_recovery_fence_certify(struct mxfs_disklock_ctx *ctx, int slot,
					 const struct mxfs_recov_fence_auth *auth,
					 uint16_t fence_kind,
					 uint16_t fence_resv_type,
					 uint64_t fence_victim_key,
					 uint32_t fence_pr_gen,
					 uint8_t retire_basis,
					 uint8_t retire_claim,
					 uint8_t retire_obs)
{
	struct mxfs_disklock_heartbeat *cur, *want;
	const struct mxfs_recov_desc *d;
	const char *kwhy = NULL;
	uint64_t off;
	int rc;

	if (!ctx || !ctx->dev || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS || !auth)
		return -EINVAL;

	/*
	 * THE CERTIFICATE CAN ONLY EVER SAY THE TRUTH, AND IT HAS TO SAY IT IN A
	 * PROOF CONTRACT THIS BUILD STILL SUPPORTS.  Refuse before touching the
	 * platter — a descriptor that claims an exclusion nobody proved is worse
	 * than no descriptor at all, because every downstream gate trusts it.
	 *
	 * The question asked here is the DURABLE one, through the same classifier
	 * every consuming reader uses.  It used to be the fresh-result predicate
	 * mxfs_fence_kind_proves_exclusion(), which still answers "did this
	 * attempt prove something" for the callers that decide whether to certify
	 * at all — but that is a SECOND, hand-maintained list of code points, and
	 * it still admits classes consumption has revoked.  Two lists drift, and
	 * the drift is not symmetric: a build that can MINT a kind it would REFUSE
	 * to read seals a certificate nothing will ever act on, and a sealed
	 * descriptor answers -EEXIST to every later prover, so the slice it covers
	 * can never be certified by anybody again.  Minting is a subset of
	 * consumption by construction here, not by the two lists happening to
	 * agree.
	 */
	if (!mxfs_fence_durable_kind_supported(MXFS_FENCE_RECORD_RECOVERY_DESC,
					       fence_kind, &kwhy)) {
		mxfs_pal_log(MXFS_LOG_WARN,
		    "disklock: P236-FENCE-NOT-PROVED slot=%d victim=%u kind=%s -- "
		    "refusing to make a certificate durable at a kind this build "
		    "would not accept back: %s.  The intent stays in place "
		    "uncertified and the slice stays unreplayable, which is the "
		    "correct outcome",
		    slot, auth->victim_node,
		    mxfs_fence_kind_name((enum mxfs_fence_kind)fence_kind),
		    kwhy ? kwhy : "?");
		return -EPERM;
	}
	/*
	 * AND IT CAN ONLY SAY THE WHOLE TRUTH.  Exclusion is the admission half:
	 * the victim cannot be given permission for a NEW write.  A certificate
	 * authorises REPLAY, and replay is only safe if the target is also done
	 * with the writes it had already accepted from that victim — a separate
	 * fact, established by a COMPLETED TARGET OPERATION whose own abort scope
	 * covered them, and by nothing else.
	 *
	 * 0.89.16 removed the second way in.  A deployment used to be able to
	 * assert the ordering for its exact target, firmware and LUN, and a
	 * matching assertion certified.  An assertion is not a witness — the
	 * module cannot detect a target that breaks it, and the shipped clause's
	 * whole support was four probe laps that saw no late write in a bounded
	 * window — so a qualified contract is refused here even if some path still
	 * offers one.  This is the choke point every replay-authorising kind
	 * crosses, so the refusal cannot be routed around.
	 *
	 * 0.89.18 removed the last exception.  It was the operator's single-node
	 * topology assertion, carried here on the grounds that its own retirement
	 * half was an open defect rather than a decided one.  It is decided now:
	 * an operator parameter may select an operating mode, and it may not
	 * create a retirement witness.  The assertion is about whether a second
	 * INITIATOR can be holding writes; the victim is a previous INCARNATION,
	 * whose own accepted commands the target may still be finishing, and no
	 * value of a parameter observes that.  So this gate now has no exception
	 * at all, which is the only shape in which it is a choke point.
	 *
	 * 0.90.128: ONE OTHER BASIS, AND ONLY WHERE THE OWNER CHOSE IT.  The
	 * shared attachment (docs/shared-disk-attachment.md) is a disk with no
	 * SCSI arbitration at all, so no target operation exists to run on it.
	 * Its certificates (kinds 28, 29) rest on the victim's NODE being stopped
	 * instead — powered off as vCenter reports it, rebooted into a later
	 * boot, or confirmed stopped by an operator — and say so in their own
	 * basis value.  They pass here only on a mount whose fence= named the
	 * method that produced them (mxfs_disklock_cert_method_ok): no SCSI
	 * mount, and no mount of the other method, can certify one.
	 */
	if (retire_basis == MXFS_RETIRE_BASIS_NODE_STOPPED) {
		const char *mwhy = NULL;

		if (!mxfs_disklock_cert_method_ok(ctx, fence_kind, retire_basis,
						  &mwhy)) {
			mxfs_pal_log(MXFS_LOG_ERR,
			    "disklock: P236-FENCE-NODE-STOPPED-REFUSED slot=%d victim=%u "
			    "kind=%s obs=%s fence_method=%d -- REFUSING TO CERTIFY: %s",
			    slot, auth->victim_node,
			    mxfs_fence_kind_name((enum mxfs_fence_kind)fence_kind),
			    mxfs_retire_observation_name(retire_obs),
			    ctx->fence_method, mwhy ? mwhy : "?");
			return -EPERM;
		}
	} else if (retire_basis != MXFS_RETIRE_BASIS_TARGET_OP) {
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P236-FENCE-NO-RETIREMENT slot=%d victim=%u kind=%s "
		    "basis=%s obs=%s -- REFUSING TO CERTIFY.  Exclusion was proved, "
		    "but only a completed target operation that aborted the "
		    "victim's tasks establishes that the target finished the "
		    "writes it had already accepted from it, and none ran.  A "
		    "replay authorised against surviving writes corrupts "
		    "silently, where a refusal only costs availability",
		    slot, auth->victim_node,
		    mxfs_fence_kind_name((enum mxfs_fence_kind)fence_kind),
		    mxfs_retire_basis_name(retire_basis),
		    mxfs_retire_observation_name(retire_obs));
		return -EPERM;
	}
	if (!mxfs_fence_kind_resv_type_ok((enum mxfs_fence_kind)fence_kind,
					  fence_resv_type)) {
		/* The resv-type supporting fact belongs to the preempt proof and to
		 * the exclusive-write gate (which needs exactly type 1);
		 * SINGLE_NODE_EXCLUSIVE proves exclusion by topology, without a
		 * reservation (see mxfs_recov_cert_proves_exclusion).
		 *
		 * this tested `== WR_EX_RO` and so refused to certify a
		 * PROVED exclusion taken under the all-registrants type — the worst
		 * possible outcome, because the victim key is already consumed by then
		 * and no successor can prove it again.  MEASURED on the rig as
		 * "P238-FENCE-UNRECORDED ... exclusion was PROVED but the certificate
		 * is not durable ... this slice is BLOCKED". */
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P236-FENCE-NO-RESV slot=%d victim=%u kind=%s "
		    "resv_type=0x%02x -- a key preempt only excludes while a Write "
		    "Exclusive reservation (0x%02x or 0x%02x) is held, and the "
		    "exclusive-write gate only under type 0x%02x; refusing to certify",
		    slot, auth->victim_node,
		    mxfs_fence_kind_name((enum mxfs_fence_kind)fence_kind),
		    fence_resv_type, MXFS_PAL_PR_TYPE_WR_EX_RO,
		    MXFS_PAL_PR_TYPE_WR_EX_AR, MXFS_PAL_PR_TYPE_WR_EX);
		return -EPERM;
	}
	if (!fence_victim_key)
		return -EINVAL;
	if (auth->victim_key && fence_victim_key != auth->victim_key) {
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P236-FENCE-KEY-DRIFT slot=%d victim=%u intended=%llu "
		    "removed=%llu -- the key actually preempted is not the key this "
		    "attempt was registered against; refusing to certify",
		    slot, auth->victim_node,
		    (unsigned long long)auth->victim_key,
		    (unsigned long long)fence_victim_key);
		return -EPERM;
	}

	cur = mxfs_pal_alloc(sizeof(*cur));
	want = mxfs_pal_alloc(sizeof(*want));
	if (!cur || !want) {
		mxfs_pal_free(cur);
		mxfs_pal_free(want);
		return -ENOMEM;
	}
	off = ctx->base_offset + (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;

	DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read_prio(ctx->dev, off, cur,
							 sizeof(*cur)));
	if (rc < 0)
		goto out;

	d = recov_desc_of(cur);
	if (!d) {
		rc = recov_desc_present(cur) ? -EPROTO : -ESTALE;
		goto out;
	}
	if (d->stage >= MXFS_RECOV_STAGE_FENCED) {
		/* Already certified AND sealed.  Nothing left for a prover. */
		rc = -EEXIST;
		goto out;
	}
	if (d->stage == MXFS_RECOV_STAGE_SNAPSHOTTING) {
		/* Already certified; idempotent only for OUR attempt lease. */
		rc = recov_fence_auth_holds(ctx, d, auth) ? 0 : -EEXIST;
		goto out;
	}
	if (!recov_fence_auth_holds(ctx, d, auth)) {
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P236-FENCE-LEASE-LOST slot=%d victim=%u prover=%u "
		    "term=%u -- the fencing-attempt lease is no longer ours (we hold "
		    "node=%u epoch=%llu term=%u).  The exclusion we proved is real, "
		    "but it is not ours to certify: another prover owns this attempt "
		    "and will certify its own result",
		    slot, d->victim_node, d->fence_prover_node, d->fence_term,
		    ctx->local_node, (unsigned long long)ctx->epoch, auth->fence_term);
		rc = -EBUSY;
		goto out;
	}
	if (!ctx->rman_offset) {
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P-RMAN-NOREGION slot=%d victim=%u -- this node has no "
		    "recovery-manifest region installed, so it can never seal a "
		    "manifest; refusing to certify (the intent stands for a node that "
		    "can)",
		    slot, d->victim_node);
		rc = -ENODEV;
		goto out;
	}

	/*
	 * FENCING -> SNAPSHOTTING.  The certificate bytes become durable
	 * NOW (the P&A result must never live only in volatile memory), but the
	 * descriptor stays OWNED by the prover's attempt lease: the manifest
	 * scan+seal is still to do, and only mxfs_disklock_recovery_fence_seal()
	 * publishes FENCED + UNOWNED + the manifest pointer in one CAS.  Every
	 * existing gate demands stage >= FENCED, so nothing downstream is
	 * authorised by this write; the writer guard's protection of the
	 * victim's CAW bits begins here.
	 */
	*want = *cur;
	want->recov.desc.stage           = MXFS_RECOV_STAGE_SNAPSHOTTING;
	want->recov.desc.stage_seq       = d->stage_seq + 1;
	want->recov.desc.owner_stamp_ms  = recov_stamp_after(d->owner_stamp_ms);
	/* 0.74.0: the non-proving series ended in a proof — the blocked verdict
	 * is no longer true and must not outlive it on the platter. */
	want->recov.desc.flags           = d->flags & ~MXFS_RECOV_F_FENCE_BLOCKED;
	want->recov.desc.fence_kind      = fence_kind;
	if (mxfs_dl_fence_cert_kind_inject > 0 &&
	    mxfs_dl_fence_cert_kind_inject != (int)fence_kind) {
		mxfs_pal_log(MXFS_LOG_WARN,
		    "disklock: P236-FENCE-CERT-KIND-INJECTED slot=%d victim=%u "
		    "proved=%s(%u) written=%s(%d) -- TEST ONLY: the certificate about "
		    "to become durable carries an INJECTED fence kind, not the one "
		    "this attempt proved.  A lap reading this line is measuring a "
		    "revoked proof contract on purpose",
		    slot, auth->victim_node,
		    mxfs_fence_kind_name((enum mxfs_fence_kind)fence_kind),
		    fence_kind,
		    mxfs_fence_kind_name(
			(enum mxfs_fence_kind)mxfs_dl_fence_cert_kind_inject),
			mxfs_dl_fence_cert_kind_inject);
		want->recov.desc.fence_kind =
		    (uint16_t)mxfs_dl_fence_cert_kind_inject;
	}
	want->recov.desc.fence_resv_type = fence_resv_type;
	want->recov.desc.fence_victim_key = fence_victim_key;
	want->recov.desc.fence_stamp_ms  = mxfs_pal_time_ms();
	want->recov.desc.fence_pr_gen    = fence_pr_gen;
	/* fence_prover_node/epoch and fence_term are carried through from the
	 * intent: the certificate names the incarnation that did the work. */
	recov_desc_seal(want);

	rc = recov_cas_durable(ctx, slot, cur, want);
	if (rc == 0)
		mxfs_pal_log(MXFS_LOG_WARN,
		    "disklock: P236-FENCE-CERTIFIED slot=%d victim=%u epoch=%llu "
		    "kind=%s resv=0x%02x key=%llu pr_gen=%u prover=%u term=%u "
		    "retire_basis=%s claim=%s obs=%s -- exclusion is PROVED and durable "
		    "(stage=SNAPSHOTTING).  The fence-time manifest is written next; "
		    "the descriptor becomes UNOWNED/FENCED only when it is sealed",
		    slot, d->victim_node, (unsigned long long)d->victim_epoch,
		    mxfs_fence_kind_name((enum mxfs_fence_kind)fence_kind),
		    fence_resv_type, (unsigned long long)fence_victim_key,
		    fence_pr_gen, ctx->local_node, d->fence_term,
		    mxfs_retire_basis_name(retire_basis),
		    mxfs_retire_claim_name(retire_claim),
		    mxfs_retire_observation_name(retire_obs));
	else
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P236-FENCE-CERTIFY-FAIL slot=%d victim=%u rc=%d -- the "
		    "exclusion was proved but the certificate is NOT durable.  This "
		    "slice cannot be replayed by anyone: the victim key is consumed, "
		    "so no successor can prove exclusion again",
		    slot, d->victim_node, rc);
out:
	mxfs_pal_free(cur);
	mxfs_pal_free(want);
	return rc;
}

void mxfs_disklock_set_rman(struct mxfs_disklock_ctx *ctx, uint64_t rman_offset,
			    uint64_t rman_size)
{
	if (!ctx)
		return;
	if (rman_size < (uint64_t)MXFS_DISKLOCK_HB_SLOTS * MXFS_RMAN_SLOT_BYTES) {
		/* A short region cannot hold every slot's maximum manifest; treat
		 * it as absent so certify refuses rather than writing past it. */
		if (rman_offset || rman_size)
			mxfs_pal_log(MXFS_LOG_ERR,
			    "disklock: P-RMAN-REGION-SHORT offset=%llu size=%llu need=%llu "
			    "-- recovery-manifest region ignored; this node cannot certify",
			    (unsigned long long)rman_offset,
			    (unsigned long long)rman_size,
			    (unsigned long long)MXFS_DISKLOCK_HB_SLOTS *
				MXFS_RMAN_SLOT_BYTES);
		ctx->rman_offset = 0;
		ctx->rman_size = 0;
		return;
	}
	ctx->rman_offset = rman_offset;
	ctx->rman_size = rman_size;
}

/*
 * Reread the victim sector and confirm the descriptor is at SNAPSHOTTING
 * under OUR attempt lease.  Returns the record in *cur (caller-allocated) so
 * the caller can seal a pointer against the same victim identity.
 */
static int rman_check_lease(struct mxfs_disklock_ctx *ctx, int slot,
			    const struct mxfs_recov_fence_auth *auth,
			    struct mxfs_disklock_heartbeat *cur,
			    const struct mxfs_recov_desc **out_d,
			    const char *site)
{
	const struct mxfs_recov_desc *d;
	uint64_t off = ctx->base_offset + (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;
	int rc;

	DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read_prio(ctx->dev, off, cur,
							 sizeof(*cur)));
	if (rc < 0)
		return rc;
	d = recov_desc_of(cur);
	if (!d)
		return recov_desc_present(cur) ? -EPROTO : -ESTALE;
	if (d->stage >= MXFS_RECOV_STAGE_FENCED)
		return -EEXIST;
	if (d->stage != MXFS_RECOV_STAGE_SNAPSHOTTING)
		return -EPROTO;
	if (!recov_fence_auth_holds(ctx, d, auth)) {
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P-RMAN-LEASE-LOST site=%s slot=%d victim=%u owner=%u "
		    "term=%u -- the attempt lease is no longer ours (we hold node=%u "
		    "epoch=%llu term=%u); the manifest is not ours to write",
		    site, slot, d->victim_node, d->owner_node, d->fence_term,
		    ctx->local_node, (unsigned long long)ctx->epoch, auth->fence_term);
		return -EBUSY;
	}
	*out_d = d;
	return 0;
}

int mxfs_disklock_recovery_manifest_write(struct mxfs_disklock_ctx *ctx, int slot,
					  const struct mxfs_recov_fence_auth *auth,
					  const struct mxfs_rman_entry *ents,
					  uint32_t count, uint32_t scan_slots,
					  uint32_t flags,
					  struct mxfs_recov_manifest_ptr *out_ptr)
{
	struct mxfs_disklock_heartbeat *cur = NULL;
	struct mxfs_rman_hdr *hdr = NULL;
	const struct mxfs_recov_desc *d;
	uint64_t base, seq, stamp;
	uint32_t byte_len, ecrc;
	/* per-step walls for P-RMAN-STEP-MS: lease, preread, invalidate write,
	 * invalidate flush, entries write, entries flush, seal write, seal
	 * flush, post-seal lease read */
	uint64_t ts[10] = { 0 };
	int lean_mode = READ_ONCE(mxfs_rman_seal_lean);
	bool lean = lean_mode != 0, inval_needed = true;
	int rc;

	if (!ctx || !ctx->dev || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS ||
	    !auth || !out_ptr || (count && !ents) || count > MXFS_RMAN_MAX_ENTRIES)
		return -EINVAL;
	if (!ctx->rman_offset)
		return -ENODEV;

	cur = mxfs_pal_alloc(sizeof(*cur));
	hdr = mxfs_pal_alloc(sizeof(*hdr));
	if (!cur || !hdr) {
		rc = -ENOMEM;
		goto out;
	}
	ts[0] = mxfs_pal_time_ms();
	rc = rman_check_lease(ctx, slot, auth, cur, &d, "write");
	ts[1] = mxfs_pal_time_ms();
	if (rc)
		goto out;

	base = rman_slot_off(ctx, slot);
	byte_len = count * (uint32_t)sizeof(struct mxfs_rman_entry);
	stamp = mxfs_pal_time_ms();
	/*
	 * seq: strictly greater than any seq this sector's pointer or the slot's
	 * current header carries, so a takeover's rewrite is distinguishable from
	 * the dead prover's partial one.  Start from the header on the platter.
	 */
	seq = 1;
	{
		const struct mxfs_recov_manifest_ptr *old = recov_mptr_of(cur);

		if (old && old->seq >= seq)
			seq = old->seq + 1;
	}
	rc = mxfs_pal_bdev_read_prio(ctx->dev, base, hdr, sizeof(*hdr));
	ts[2] = mxfs_pal_time_ms();
	/* rman_seal_lean=2: the invalidation is skipped only when the media read
	 * just returned a header that is not even sealed-looking (no magic or no
	 * seal word), which no reader accepts already; a failed read or any
	 * header carrying both words, crc-valid or not, is invalidated as before */
	if (lean_mode >= 2 && rc == 0 &&
	    (hdr->magic != MXFS_RMAN_MAGIC || hdr->seal != MXFS_RMAN_SEAL))
		inval_needed = false;
	/* rman_seal_lean=3: no invalidation and one flush for the entries and
	 * the sealed header together (see mxfs_rman_seal_lean) */
	if (lean_mode >= 3)
		inval_needed = false;
	/* design review item 13: take the old header's seq ONLY from a fully
	 * sealed, crc-valid header for this very slot/victim identity; a torn,
	 * zeroed or foreign header contributes nothing. */
	if (rc == 0 && hdr->magic == MXFS_RMAN_MAGIC &&
	    hdr->version == MXFS_RMAN_VERSION && hdr->seal == MXFS_RMAN_SEAL &&
	    hdr->hdr_crc32c == rman_hdr_crc(hdr) &&
	    hdr->victim_slot == (uint16_t)slot &&
	    hdr->victim_node == d->victim_node &&
	    hdr->victim_fs_gen == d->victim_fs_gen && hdr->seq >= seq)
		seq = hdr->seq + 1;
	if (rc)
		mxfs_pal_log(MXFS_LOG_DEBUG,
		    "disklock: P-RMAN-HDR-PREREAD slot=%d rc=%d -- could not read the "
		    "old manifest header; seq continues from the pointer only", slot, rc);
	if (seq == 0 || seq == ~0ULL) {
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P-RMAN-SEQ-EXHAUSTED slot=%d -- manifest sequence "
		    "wrapped; refusing to write (fail closed)", slot);
		rc = -EOVERFLOW;
		goto out;
	}

	/* 1. invalidate: zeroed header, durable, BEFORE any entry byte lands.
	 * rman_seal_lean: a plain write and the flush after it, instead of an
	 * FUA write and the same flush (see mxfs_rman_seal_lean). */
	memset(hdr, 0, sizeof(*hdr));
	rc = 0;
	if (!inval_needed)
		;	/* nothing sealed-looking to invalidate (rman_seal_lean=2) */
	else if (lean)
		rc = mxfs_pal_bdev_write(ctx->dev, base, hdr, sizeof(*hdr));
	else
		rc = mxfs_pal_bdev_write_fua(ctx->dev, base, hdr, sizeof(*hdr));
	ts[3] = mxfs_pal_time_ms();
	if (rc == 0 && inval_needed)
		rc = mxfs_pal_bdev_flush(ctx->dev);
	ts[4] = mxfs_pal_time_ms();
	ts[5] = ts[6] = ts[4];
	if (rc) {
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P-RMAN-WRITE-FAIL slot=%d victim=%u step=invalidate rc=%d",
		    slot, d->victim_node, rc);
		goto out;
	}

	/* 2. entries + flush.  Block I/O must be whole 4 KiB blocks: the
	 * caller's buffer is zero-padded to MXFS_RMAN_IO_ALIGN (contract in
	 * disklock.h), the crc covers byte_len only. */
	ecrc = ~0U;
	if (byte_len) {
		uint32_t io_len = (byte_len + MXFS_RMAN_IO_ALIGN - 1) &
				  ~(MXFS_RMAN_IO_ALIGN - 1);

		ecrc = mxfs_pal_crc32c(~0U, ents, byte_len);
		rc = mxfs_pal_bdev_write(ctx->dev, base + MXFS_RMAN_ENTRIES_OFF,
					 ents, io_len);
		ts[5] = mxfs_pal_time_ms();
		/* lean 3: the header's flush below makes these durable too */
		if (rc == 0 && lean_mode < 3)
			rc = mxfs_pal_bdev_flush(ctx->dev);
		ts[6] = mxfs_pal_time_ms();
		if (rc) {
			mxfs_pal_log(MXFS_LOG_ERR,
			    "disklock: P-RMAN-WRITE-FAIL slot=%d victim=%u step=entries "
			    "count=%u bytes=%u rc=%d", slot, d->victim_node, count,
			    byte_len, rc);
			goto out;
		}
	}
	if (flags & MXFS_RECOV_MPTR_F_INJECT_TORN)
		ecrc ^= 0xA5A5A5A5u;    /* test knob: the seal lies about the entries */

	/* 3. sealed header (crc + seal in ONE 4 KiB write) + flush. */
	memset(hdr, 0, sizeof(*hdr));
	hdr->magic          = MXFS_RMAN_MAGIC;
	hdr->version        = MXFS_RMAN_VERSION;
	hdr->victim_slot    = (uint16_t)slot;
	hdr->victim_node    = d->victim_node;
	hdr->victim_fs_gen  = d->victim_fs_gen;
	hdr->victim_epoch   = d->victim_epoch;
	hdr->recovery_gen   = d->recovery_gen;
	hdr->fence_term     = d->fence_term;
	hdr->writer_node    = ctx->local_node;
	hdr->writer_epoch   = ctx->epoch;
	hdr->seq            = seq;
	hdr->scan_stamp_ms  = stamp;
	hdr->entry_count    = count;
	hdr->byte_len       = byte_len;
	hdr->entries_crc32c = ecrc;
	hdr->scan_slots     = scan_slots;
	hdr->flags          = flags;
	hdr->hdr_crc32c     = rman_hdr_crc(hdr);
	hdr->seal           = MXFS_RMAN_SEAL;
	if (lean)
		rc = mxfs_pal_bdev_write(ctx->dev, base, hdr, sizeof(*hdr));
	else
		rc = mxfs_pal_bdev_write_fua(ctx->dev, base, hdr, sizeof(*hdr));
	ts[7] = mxfs_pal_time_ms();
	if (rc == 0)
		rc = mxfs_pal_bdev_flush(ctx->dev);
	ts[8] = mxfs_pal_time_ms();
	if (rc) {
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P-RMAN-WRITE-FAIL slot=%d victim=%u step=seal rc=%d",
		    slot, d->victim_node, rc);
		goto out;
	}

	/* The lease must STILL be ours after the last byte landed: a takeover
	 * mid-write means a successor is rewriting this slot and our header may
	 * be the one that loses; only the successor's seal CAS may publish. */
	rc = rman_check_lease(ctx, slot, auth, cur, &d, "post-seal");
	ts[9] = mxfs_pal_time_ms();
	mxfs_pal_log(MXFS_LOG_INFO,
	    "disklock: P-RMAN-STEP-MS slot=%d lean=%d lease=%llu preread=%llu "
	    "inval_write=%llu inval_flush=%llu entries_write=%llu "
	    "entries_flush=%llu seal_write=%llu seal_flush=%llu post_lease=%llu "
	    "total=%llu rc=%d -- the manifest write's serial steps",
	    slot, lean ? 1 : 0,
	    (unsigned long long)(ts[1] - ts[0]),
	    (unsigned long long)(ts[2] - ts[1]),
	    (unsigned long long)(ts[3] - ts[2]),
	    (unsigned long long)(ts[4] - ts[3]),
	    (unsigned long long)(ts[5] - ts[4]),
	    (unsigned long long)(ts[6] - ts[5]),
	    (unsigned long long)(ts[7] - ts[6]),
	    (unsigned long long)(ts[8] - ts[7]),
	    (unsigned long long)(ts[9] - ts[8]),
	    (unsigned long long)(ts[9] - ts[0]), rc);
	if (rc)
		goto out;

	memset(out_ptr, 0, sizeof(*out_ptr));
	out_ptr->magic          = MXFS_RECOV_MPTR_MAGIC;
	out_ptr->version        = MXFS_RECOV_MPTR_VERSION;
	out_ptr->flags          = (uint16_t)flags;
	out_ptr->seq            = seq;
	out_ptr->scan_stamp_ms  = stamp;
	out_ptr->entry_count    = count;
	out_ptr->byte_len       = byte_len;
	out_ptr->entries_crc32c = ecrc;
	out_ptr->hdr_crc32c     = hdr->hdr_crc32c;
	out_ptr->writer_node    = ctx->local_node;
	out_ptr->writer_epoch   = ctx->epoch;
	out_ptr->fence_term     = d->fence_term;
	out_ptr->scan_slots     = scan_slots;
	mxfs_pal_log(MXFS_LOG_DEBUG,
	    "disklock: P-RMAN-SEALED slot=%d victim=%u epoch=%llu term=%u seq=%llu "
	    "entries=%u bytes=%u scan_slots=%u flags=0x%x hdr_crc=0x%08x -- the "
	    "fence-time manifest is durably sealed; publishing the pointer next",
	    slot, d->victim_node, (unsigned long long)d->victim_epoch,
	    d->fence_term, (unsigned long long)seq, count, byte_len, scan_slots,
	    flags, hdr->hdr_crc32c);
	rc = 0;
out:
	mxfs_pal_free(cur);
	mxfs_pal_free(hdr);
	return rc;
}

int mxfs_disklock_recovery_fence_seal(struct mxfs_disklock_ctx *ctx, int slot,
				      const struct mxfs_recov_fence_auth *auth,
				      const struct mxfs_recov_manifest_ptr *mp)
{
	struct mxfs_disklock_heartbeat *cur, *want;
	const struct mxfs_recov_desc *d;
	uint64_t t0, t1 = 0, t2;
	int rc;

	if (!ctx || !ctx->dev || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS ||
	    !auth || !mp || mp->magic != MXFS_RECOV_MPTR_MAGIC)
		return -EINVAL;

	cur = mxfs_pal_alloc(sizeof(*cur));
	want = mxfs_pal_alloc(sizeof(*want));
	if (!cur || !want) {
		rc = -ENOMEM;
		goto out;
	}
	t0 = mxfs_pal_time_ms();
	rc = rman_check_lease(ctx, slot, auth, cur, &d, "seal");
	t1 = mxfs_pal_time_ms();
	/*
	 * dl_fence_horizon: only for a seal still to make (an already-FENCED
	 * record answers below without waiting), and the lease is read again
	 * after the wait, so the compare-and-write expects the record as it is
	 * then.
	 */
	if (rc == 0 && READ_ONCE(mxfs_dl_fence_horizon)) {
		rc = fence_horizon_wait(ctx, slot, auth, d->fence_kind);
		if (rc)
			goto out;
		t0 = mxfs_pal_time_ms();
		rc = rman_check_lease(ctx, slot, auth, cur, &d, "seal");
		t1 = mxfs_pal_time_ms();
	}
	if (rc == -EEXIST) {
		/* Already FENCED.  Idempotent only if it carries OUR pointer. */
		const struct mxfs_recov_manifest_ptr *have = recov_mptr_of(cur);

		rc = (have && have->seq == mp->seq &&
		      have->fence_term == mp->fence_term &&
		      have->writer_node == ctx->local_node &&
		      inc_eq(have->writer_epoch, ctx->epoch)) ? 0 : -EEXIST;
		goto out;
	}
	if (rc)
		goto out;
	if (mp->fence_term != d->fence_term) {
		rc = -ESTALE;           /* a pointer from a superseded term */
		goto out;
	}

	/*
	 * SNAPSHOTTING -> FENCED, prover -> UNOWNED, and the manifest pointer,
	 * in ONE compare-and-write.  Two writes would leave a window in which
	 * the descriptor is certified but still owned by a prover that is not
	 * going to execute the recovery (the argument), or FENCED
	 * without a pointer (which no gate accepts).
	 */
	*want = *cur;
	want->recov.desc.stage           = MXFS_RECOV_STAGE_FENCED;
	want->recov.desc.stage_seq       = d->stage_seq + 1;
	want->recov.desc.owner_stamp_ms  = recov_stamp_after(d->owner_stamp_ms);
	want->recov.desc.owner_node      = MXFS_RECOV_OWNER_NONE;
	want->recov.desc.owner_epoch     = 0;
	want->recov.desc.owner_slot      = 0;
	want->recov.desc.flags          &= ~MXFS_RECOV_F_OWNER_BOOTSTRAP;  /* unowned */
	want->recov.desc.owner_term      = 0;
	recov_desc_seal(want);
	want->recov.mptr = *mp;
	recov_mptr_seal(want);

	rc = recov_cas_durable(ctx, slot, cur, want);
	t2 = mxfs_pal_time_ms();
	mxfs_pal_log(MXFS_LOG_INFO,
	    "disklock: P-RMAN-SEAL-STEP-MS slot=%d lease=%llu cas_flush=%llu rc=%d "
	    "-- the fence seal's serial steps (lease re-read; compare-and-write "
	    "and the flush after it)",
	    slot, (unsigned long long)(t1 - t0), (unsigned long long)(t2 - t1), rc);
	if (rc == 0)
		mxfs_pal_log(MXFS_LOG_DEBUG,
		    "disklock: P236-FENCE-SEALED slot=%d victim=%u epoch=%llu kind=%s "
		    "prover=%u term=%u manifest{seq=%llu entries=%u bytes=%u "
		    "flags=0x%x} -- certificate + sealed fence-time manifest are "
		    "durable (stage=FENCED).  The descriptor is now UNOWNED; the "
		    "elected replayer may claim it",
		    slot, d->victim_node, (unsigned long long)d->victim_epoch,
		    mxfs_fence_kind_name((enum mxfs_fence_kind)d->fence_kind),
		    d->fence_prover_node, d->fence_term,
		    (unsigned long long)mp->seq, mp->entry_count, mp->byte_len,
		    mp->flags);
	else
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P236-FENCE-SEAL-FAIL slot=%d victim=%u rc=%d -- the "
		    "manifest is sealed but the pointer is NOT durable; the attempt "
		    "stays at SNAPSHOTTING and is re-driven (idempotent)",
		    slot, d->victim_node, rc);
out:
	mxfs_pal_free(cur);
	mxfs_pal_free(want);
	return rc;
}

/*
 * the loader proper.  `xd`/`xmp` non-NULL = the ESCROWED descriptor
 * and manifest pointer of the bootstrap owner's adopted slot K (its sector
 * now holds the owner's ACTIVE record, so nothing can be read from it); the
 * pointer's crc is re-verified against the victim identity it was sealed
 * under, exactly as recov_mptr_of does from the sector.
 */
static int rman_manifest_read_impl(struct mxfs_disklock_ctx *ctx, int slot,
				   mxfs_node_id_t victim,
				   mxfs_epoch_t victim_epoch,
				   const struct mxfs_recov_desc *xd,
				   const struct mxfs_recov_manifest_ptr *xmp,
				   struct mxfs_recov_manifest_ptr *out_ptr,
				   struct mxfs_rman_entry **out_ents,
				   uint32_t *out_count,
				   bool *out_no_caw)
{
	struct mxfs_disklock_heartbeat *cur = NULL;
	struct mxfs_rman_hdr *hdr = NULL;
	struct mxfs_rman_entry *ents = NULL;
	const struct mxfs_recov_desc *d;
	const struct mxfs_recov_manifest_ptr *mp;
	uint64_t base, off;
	const char *why = "?";
	int rc;

	if (!ctx || !ctx->dev || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS ||
	    !out_ents || !out_count || !out_no_caw || !victim)
		return -EINVAL;
	*out_ents = NULL;
	*out_count = 0;
	*out_no_caw = false;
	if (!ctx->rman_offset)
		return -ENODEV;

	cur = mxfs_pal_alloc(sizeof(*cur));
	hdr = mxfs_pal_alloc(sizeof(*hdr));
	if (!cur || !hdr) {
		rc = -ENOMEM;
		goto out;
	}
	if (xd) {
		d = xd;
		mp = xmp;
		if (!mp || mp->magic != MXFS_RECOV_MPTR_MAGIC ||
		    mp->version != MXFS_RECOV_MPTR_VERSION ||
		    mp->crc32c != recov_mptr_crc(ctx->fs_gen, victim, victim_epoch, mp)) {
			rc = -EPROTO;
			why = "escrowed manifest pointer does not validate for the victim";
			goto bad;
		}
	} else {
		off = ctx->base_offset + (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;
		DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read_prio(ctx->dev, off,
							 cur, sizeof(*cur)));
		if (rc < 0)
			goto out;
		d = recov_desc_of(cur);
		if (!d) {
			rc = recov_desc_present(cur) ? -EPROTO : -ENOENT;
			why = "no valid descriptor";
			goto bad;
		}
		mp = recov_mptr_of(cur);
	}
	if (d->victim_node != victim || !inc_eq(d->victim_epoch, victim_epoch)) {
		rc = -ESTALE;
		why = "descriptor names a different victim";
		goto bad;
	}
	if (d->stage < MXFS_RECOV_STAGE_FENCED) {
		rc = -EPERM;
		why = "not FENCED";
		goto bad;
	}
	if (!mp) {
		rc = -EPROTO;
		why = "certified descriptor carries no valid manifest pointer";
		goto bad;
	}
	if (out_ptr)
		*out_ptr = *mp;

	base = rman_slot_off(ctx, slot);
	rc = mxfs_pal_bdev_read_prio(ctx->dev, base, hdr, sizeof(*hdr));
	if (rc < 0) {
		why = "manifest header unreadable";
		goto bad;
	}
	if (hdr->magic != MXFS_RMAN_MAGIC || hdr->version != MXFS_RMAN_VERSION) {
		rc = -EPROTO; why = "manifest header magic/version"; goto bad;
	}
	if (hdr->seal != MXFS_RMAN_SEAL) {
		rc = -EPROTO; why = "manifest not sealed"; goto bad;
	}
	if (hdr->hdr_crc32c != rman_hdr_crc(hdr)) {
		rc = -EPROTO; why = "manifest header crc"; goto bad;
	}
	if (hdr->hdr_crc32c != mp->hdr_crc32c || hdr->seq != mp->seq ||
	    hdr->entry_count != mp->entry_count || hdr->byte_len != mp->byte_len ||
	    hdr->entries_crc32c != mp->entries_crc32c ||
	    hdr->fence_term != mp->fence_term ||
	    hdr->writer_node != mp->writer_node ||
	    !inc_eq(hdr->writer_epoch, mp->writer_epoch) ||
	    hdr->scan_slots != mp->scan_slots ||
	    (hdr->flags & (MXFS_RECOV_MPTR_F_NO_CAW_TABLE |
			   MXFS_RECOV_MPTR_F_TAUTH_LEDGER)) !=
			(mp->flags & (MXFS_RECOV_MPTR_F_NO_CAW_TABLE |
				      MXFS_RECOV_MPTR_F_TAUTH_LEDGER)) ||
		hdr->victim_slot != (uint16_t)slot || hdr->victim_node != victim ||
		!inc_eq(hdr->victim_epoch, victim_epoch) ||
		hdr->recovery_gen != d->recovery_gen ||
		hdr->victim_fs_gen != d->victim_fs_gen ||
		hdr->fence_term != d->fence_term) {
		rc = -EPROTO; why = "manifest header does not match the pointer/descriptor"; goto bad;
	}
	/* design review item 12: semantic validation, not just crc. */
	if (hdr->entry_count > MXFS_RMAN_MAX_ENTRIES ||
	    (uint64_t)hdr->byte_len !=
		(uint64_t)hdr->entry_count * sizeof(struct mxfs_rman_entry) ||
		(uint64_t)MXFS_RMAN_ENTRIES_OFF + hdr->byte_len > MXFS_RMAN_SLOT_BYTES) {
		rc = -EPROTO; why = "manifest entry geometry"; goto bad;
	}
	if (hdr->flags & ~(MXFS_RECOV_MPTR_F_NO_CAW_TABLE |
			   MXFS_RECOV_MPTR_F_INJECT_TORN |
			   MXFS_RECOV_MPTR_F_TAUTH_LEDGER)) {
		rc = -EPROTO; why = "manifest header flags"; goto bad;
	}
	if ((hdr->flags & MXFS_RECOV_MPTR_F_NO_CAW_TABLE) &&
	    (hdr->flags & MXFS_RECOV_MPTR_F_TAUTH_LEDGER)) {
		rc = -EPROTO; why = "manifest claims both NO_CAW and a ledger source"; goto bad;
	}
	if (hdr->flags & MXFS_RECOV_MPTR_F_NO_CAW_TABLE) {
		if (hdr->entry_count || hdr->scan_slots) {
			rc = -EPROTO; why = "NO_CAW manifest is not empty"; goto bad;
		}
		*out_no_caw = true;
	} else if (hdr->flags & MXFS_RECOV_MPTR_F_TAUTH_LEDGER) {
		/* the ledger geometry is the consumer's to check (it has the
		 * region open); a scan of zero pages is never a complete manifest */
		if (hdr->scan_slots == 0) {
			rc = -EPROTO; why = "ledger manifest scanned no pages"; goto bad;
		}
	} else if (hdr->scan_slots != MXFS_RMAN_MAX_ENTRIES) {
		rc = -EPROTO; why = "manifest did not scan the whole CAW table"; goto bad;
	}
	{
		size_t i;

		for (i = 0; i < sizeof(hdr->pad); i++)
			if (hdr->pad[i]) {
				rc = -EPROTO; why = "manifest header reserved bytes"; goto bad;
			}
	}
	if (hdr->entry_count) {
		uint32_t crc, i, io_len;

		io_len = (hdr->byte_len + MXFS_RMAN_IO_ALIGN - 1) &
			 ~(MXFS_RMAN_IO_ALIGN - 1);
		ents = mxfs_pal_alloc(io_len);
		if (!ents) {
			rc = -ENOMEM;
			goto out;
		}
		rc = mxfs_pal_bdev_read(ctx->dev, base + MXFS_RMAN_ENTRIES_OFF, ents,
					io_len);
		if (rc < 0) {
			why = "manifest entries unreadable";
			goto bad;
		}
		crc = mxfs_pal_crc32c(~0U, ents, hdr->byte_len);
		if (crc != hdr->entries_crc32c) {
			rc = -EPROTO; why = "manifest entries crc"; goto bad;
		}
		/* entries are in strictly increasing slot order by construction;
		 * every field must be in range; no duplicate slot (and the
		 * {type,id} duplicate check is done by the index builder).
		 *
		 * The slot_idx space depends on the manifest's SOURCE: a CAW
		 * manifest indexes the fixed 65536-slot lock table; a ledger
		 * manifest (0.71.0) indexes the TCP authority ledger, page *
		 * entries-per-page + entry, over the scan_slots pages the collector
		 * read — a region sized for this volume, 26426 pages on the QNAP
		 * LUN, so its indexes run to ~819k.  Bounding both by the CAW table
		 * size refused every ledger manifest with an entry past page 2114
		 * (2026-09-04 s502a: P-RMAN-INVALID rc=-71 on a 90-entry manifest,
		 * replay refused, slice quarantined). */
		uint32_t idx_bound = (hdr->flags & MXFS_RECOV_MPTR_F_TAUTH_LEDGER) ?
		    hdr->scan_slots * MXFS_TAUTH_ENTRIES_PER_PAGE : MXFS_RMAN_MAX_ENTRIES;
		uint32_t idx_max = 0;

		for (i = 0; i < hdr->entry_count; i++) {
			const struct mxfs_rman_entry *e = &ents[i];

			if (e->slot_idx >= idx_bound ||
			    (i && e->slot_idx <= ents[i - 1].slot_idx) ||
			    e->type < MXFS_LTYPE_INODE || e->type > MXFS_LTYPE_ICLUSTER ||
			    !e->mode || (e->mode & ~(MXFS_RMAN_MODE_EX | MXFS_RMAN_MODE_PW)) ||
			    e->flags) {
				mxfs_pal_log(MXFS_LOG_ERR,
				    "disklock: P-RMAN-INVALID-ENTRY slot=%d i=%u/%u slot_idx=%u "
				    "prev=%u bound=%u type=%u mode=0x%x flags=0x%x flagsrc=0x%x "
				    "scan=%u",
				    slot, i, hdr->entry_count, e->slot_idx,
				    i ? ents[i - 1].slot_idx : 0, idx_bound, e->type, e->mode,
				    e->flags, hdr->flags, hdr->scan_slots);
				rc = -EPROTO; why = "manifest entry out of range / order"; goto bad;
			}
			idx_max = e->slot_idx;
		}
		mxfs_pal_log(MXFS_LOG_DEBUG,
		    "disklock: P-RMAN-ENTRIES slot=%d entries=%u idx_max=%u bound=%u "
		    "flags=0x%x scan=%u",
		    slot, hdr->entry_count, idx_max, idx_bound, hdr->flags,
		    hdr->scan_slots);
	}
	*out_ents = ents;
	ents = NULL;
	*out_count = hdr->entry_count;
	mxfs_pal_log(MXFS_LOG_DEBUG,
	    "disklock: P-RMAN-LOADED slot=%d victim=%u epoch=%llu seq=%llu "
	    "entries=%u flags=0x%x writer=%u/%llu term=%u -- sealed fence-time "
	    "manifest validated against the certificate's pointer",
	    slot, victim, (unsigned long long)victim_epoch,
	    (unsigned long long)hdr->seq, hdr->entry_count, hdr->flags,
	    hdr->writer_node, (unsigned long long)hdr->writer_epoch,
	    hdr->fence_term);
	rc = 0;
	goto out;
bad:
	mxfs_pal_log(MXFS_LOG_ERR,
	    "disklock: P-RMAN-INVALID slot=%d victim=%u epoch=%llu rc=%d -- %s; "
	    "no verdict may be taken from this manifest (the replay attempt must "
	    "abort, nothing purged, evidence preserved)",
	    slot, victim, (unsigned long long)victim_epoch, rc, why);
out:
	mxfs_pal_free(ents);
	mxfs_pal_free(cur);
	mxfs_pal_free(hdr);
	return rc;
}

int mxfs_disklock_recovery_manifest_read(struct mxfs_disklock_ctx *ctx, int slot,
					 mxfs_node_id_t victim,
					 mxfs_epoch_t victim_epoch,
					 struct mxfs_recov_manifest_ptr *out_ptr,
					 struct mxfs_rman_entry **out_ents,
					 uint32_t *out_count,
					 bool *out_no_caw)
{
	return rman_manifest_read_impl(ctx, slot, victim, victim_epoch, NULL, NULL,
				       out_ptr, out_ents, out_count, out_no_caw);
}

int mxfs_disklock_recovery_manifest_read_escrow(struct mxfs_disklock_ctx *ctx,
						int slot, mxfs_node_id_t victim,
						mxfs_epoch_t victim_epoch,
						const struct mxfs_recov_desc *d,
						const struct mxfs_recov_manifest_ptr *mptr,
						struct mxfs_recov_manifest_ptr *out_ptr,
						struct mxfs_rman_entry **out_ents,
						uint32_t *out_count,
						bool *out_no_caw)
{
	if (!d || !mptr)
		return -EINVAL;
	return rman_manifest_read_impl(ctx, slot, victim, victim_epoch, d, mptr,
				       out_ptr, out_ents, out_count, out_no_caw);
}

int mxfs_disklock_recovery_mptr_read(struct mxfs_disklock_ctx *ctx, int slot,
				     struct mxfs_recov_manifest_ptr *out)
{
	struct mxfs_disklock_heartbeat *cur;
	const struct mxfs_recov_manifest_ptr *mp;
	int rc;

	if (!ctx || !ctx->dev || !out || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS)
		return -EINVAL;
	cur = mxfs_pal_alloc(sizeof(*cur));
	if (!cur)
		return -ENOMEM;
	DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read_prio(ctx->dev,
				     ctx->base_offset +
				     (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE,
				     cur, sizeof(*cur)));
	if (rc == 0) {
		mp = recov_mptr_of(cur);
		if (mp)
			*out = *mp;
		else
			rc = -ENOENT;
	}
	mxfs_pal_free(cur);
	return rc;
}

int mxfs_disklock_recovery_fence_takeover(struct mxfs_disklock_ctx *ctx,
					  int slot,
					  uint64_t victim_key,
					  struct mxfs_recov_fence_auth *out_auth)
{
	struct mxfs_disklock_heartbeat *first, *again, *want;
	const struct mxfs_recov_desc *d0, *d1;
	struct mxfs_recov_desc snap;
	uint64_t off;
	int rc;

	if (!ctx || !ctx->dev || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS ||
	    !victim_key)
		return -EINVAL;

	first = mxfs_pal_alloc(sizeof(*first));
	again = mxfs_pal_alloc(sizeof(*again));
	want = mxfs_pal_alloc(sizeof(*want));
	if (!first || !again || !want) {
		rc = -ENOMEM;
		goto out;
	}
	off = ctx->base_offset + (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;

	DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read_prio(ctx->dev, off, first,
							 sizeof(*first)));
	if (rc < 0)
		goto out;

	d0 = recov_desc_of(first);
	if (!d0) {
		rc = recov_desc_present(first) ? -EPROTO : -ENOENT;
		goto out;
	}
	if (d0->stage >= MXFS_RECOV_STAGE_FENCED) {
		rc = -EEXIST;           /* already certified; claim it instead */
		goto out;
	}
	if (d0->stage != MXFS_RECOV_STAGE_FENCING &&
	    d0->stage != MXFS_RECOV_STAGE_SNAPSHOTTING) {
		rc = -EPROTO;
		goto out;
	}
	if (d0->owner_node == ctx->local_node &&
	    inc_eq(d0->owner_epoch, ctx->epoch)) {
		recov_fence_auth_issue(out_auth, d0);
		rc = 0;                 /* already ours */
		goto out;
	}
	if (d0->flags & MXFS_RECOV_F_QUARANTINED) {
		rc = -EPERM;
		goto out;
	}
	snap = *d0;

	/*
	 * Same discipline as recovery_takeover: abandonment is ABSENCE OF CHANGE
	 * across MXFS_RECOV_ABANDON_MS, never clock arithmetic.  And the same
	 * precondition — the caller must ALREADY have confirmed the prover's
	 * session dead.  A stalled stamp proves only "I observed no refresh".
	 *
	 * The stakes differ from an execution takeover, though, and in our favour:
	 * taking an attempt lease authorises nothing.  It authorises issuing a NEW
	 * PREEMPT AND ABORT and certifying THAT result.  If two survivors both get
	 * here, exactly one P&A wins and only that one can certify — the loser's
	 * fence_kind is RACE_LOST and certify refuses it.
	 *
	 * Blocks for MXFS_RECOV_ABANDON_MS; never call this on the HB thread.  A
	 * fatal signal on the caller abandons the observation (recov_abandon_wait):
	 * no attempt lease is taken.
	 */
	if (READ_ONCE(mxfs_dl_tko_proven_nowait)) {
		/* see mxfs_dl_tko_proven_nowait: the caller proved the holder's
		 * incarnation revoked, so no change of its can come; the CAS below
		 * against this read settles any other survivor's takeover */
		mxfs_pal_log(MXFS_LOG_INFO,
		    "disklock: P-TKO-PROVEN-NOWAIT slot=%d holder=%u/%llu stage=%u -- "
		    "the holder is proved revoked; taking over without the "
		    "abandonment interval",
		    slot, d0->owner_node, (unsigned long long)d0->owner_epoch,
		    (unsigned)d0->stage);
		memcpy(again, first, sizeof(*again));
	} else {
		rc = recov_abandon_wait();
		if (rc)
			goto out;

		DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read_prio(ctx->dev, off,
							 again, sizeof(*again)));
		if (rc < 0)
			goto out;
	}

	d1 = recov_desc_of(again);
	if (!d1) {
		rc = recov_desc_present(again) ? -EPROTO : -ENOENT;
		goto out;
	}
	if (d1->victim_node != snap.victim_node ||
	    d1->victim_epoch != snap.victim_epoch ||
	    d1->owner_node != snap.owner_node ||
	    d1->owner_epoch != snap.owner_epoch ||
	    d1->recovery_gen != snap.recovery_gen ||
	    d1->fence_term != snap.fence_term ||
	    d1->stage != snap.stage ||
	    d1->stage_seq != snap.stage_seq ||
	    d1->owner_stamp_ms != snap.owner_stamp_ms) {
		rc = -EBUSY;            /* the prover is alive, or a third node took it */
		goto out;
	}

	*want = *again;
	want->recov.desc.owner_node        = ctx->local_node;
	want->recov.desc.owner_epoch       = ctx->epoch;
	recov_desc_set_owner_slot(ctx, &want->recov.desc);      /* */
	want->recov.desc.stage_seq         = d1->stage_seq + 1;
	want->recov.desc.owner_stamp_ms    = recov_stamp_after(d1->owner_stamp_ms);
	if (d1->stage == MXFS_RECOV_STAGE_FENCING) {
		/* A NEW fencing attempt: new term, we become the prover of whatever
		 * we prove. */
		want->recov.desc.fence_term        = d1->fence_term + 1;
		want->recov.desc.fence_prover_node = ctx->local_node;
		want->recov.desc.fence_prover_epoch = ctx->epoch;
		want->recov.desc.fence_victim_key  = victim_key;
		want->recov.desc.fence_stamp_ms    = mxfs_pal_time_ms();
		/*
		 * 0.74.0 cleared the dead prover's blocked verdict here so that the
		 * new prover would start a new non-proving series.  The series is the
		 * new prover's to run; the verdict is not the dead prover's to take
		 * with it.  It says that no attempt has proved the victim excluded,
		 * and the prover dying changes nothing about that.  Cleared, every
		 * other survivor lifted its imported block
		 * (P238-FENCE-UNBLOCKED-IMPORTED) while the new prover, which had
		 * imported the same verdict, re-drove at the blocked pace and never
		 * declared it again: measured r9cf1 at 8/net/mesh/direct, survivors'
		 * operations on the victim's frozen grants ran 78-372 s and six
		 * nodes could not unmount.  The verdict now stands until a certify
		 * proves exclusion; the new prover adopts it and runs a fresh series
		 * under it (dlm/v5_mount.c, v5_fence_block_adopt).
		 * dl_tko_keep_blocked=0 clears it as before.
		 */
		if (!READ_ONCE(mxfs_dl_tko_keep_blocked))
			want->recov.desc.flags        &= ~MXFS_RECOV_F_FENCE_BLOCKED;
		/* 0.89.9: the submission marker is per term.  The dead term's "a
		 * command may have run" becomes PRIOR-TERM history (it still forbids
		 * reading key absence as that command's success); the new term has
		 * submitted nothing, so its own marker starts clear and the retry
		 * worker may re-drive a pre-command non-proving attempt.  Before
		 * this the inherited bit left the taken-over attempt ineligible for
		 * retry for good (sweep s71a cuts 3 and 4). */
		if (d1->flags & (MXFS_RECOV_F_FENCE_CMD_MAY_HAVE_RUN |
				 MXFS_RECOV_F_FENCE_PRIOR_TERM_MAY_HAVE_RUN))
			want->recov.desc.flags        |= MXFS_RECOV_F_FENCE_PRIOR_TERM_MAY_HAVE_RUN;
		want->recov.desc.flags            &= ~MXFS_RECOV_F_FENCE_CMD_MAY_HAVE_RUN;
	}
	/* (design review item 3): at SNAPSHOTTING the certificate bytes —
	 * kind, resv, key, prover, pr_gen, stamp AND fence_term — are IMMUTABLE:
	 * they name the one fencing operation that was proved, and no fencing
	 * operation happens here.  The snapshot lease is owner_node/owner_epoch
	 * (+ stage_seq); the dead holder can never present that incarnation
	 * again, so no term bump is needed to close an ABA. */
	recov_desc_seal(want);

	rc = recov_cas_durable(ctx, slot, again, want);
	if (rc == 0) {
		recov_fence_auth_issue(out_auth, &want->recov.desc);
		if (d1->stage == MXFS_RECOV_STAGE_FENCING)
			mxfs_pal_log(MXFS_LOG_WARN,
			    "disklock: P236-FENCE-ATTEMPT-TAKEOVER slot=%d victim=%u from "
			    "prover=%u term=%u->%u dead_term_armed=%d prior_term_may_have_run=%d "
			    "dead_term_blocked=%d blocked_kept=%d "
			    "-- the previous prover died with the intent durable.  We may "
			    "retry the PREEMPT AND ABORT and certify OUR result; we may "
			    "NEVER certify theirs, and an absent victim key is never read "
			    "as the dead term's success: it needs a proof of this term "
			    "(self or boot succession, the sole-survivor gate)",
			    slot, snap.victim_node, snap.fence_prover_node,
			    snap.fence_term, want->recov.desc.fence_term,
			    (snap.flags & MXFS_RECOV_F_FENCE_CMD_MAY_HAVE_RUN) ? 1 : 0,
			    (want->recov.desc.flags &
			     MXFS_RECOV_F_FENCE_PRIOR_TERM_MAY_HAVE_RUN) ? 1 : 0,
			    (d1->flags & MXFS_RECOV_F_FENCE_BLOCKED) ? 1 : 0,
			    (want->recov.desc.flags & MXFS_RECOV_F_FENCE_BLOCKED) ? 1 : 0);
		else
			mxfs_pal_log(MXFS_LOG_WARN,
			    "disklock: P-RMAN-SNAPSHOT-TAKEOVER slot=%d victim=%u from "
			    "owner=%u term=%u->%u -- the prover died AFTER proving "
			    "exclusion (certificate durable at SNAPSHOTTING) and before "
			    "sealing the fence-time manifest.  We redo the scan and seal "
			    "under the new term; the P&A is NOT repeated and the "
			    "certificate's prover bytes are unchanged",
			    slot, snap.victim_node, snap.owner_node,
			    snap.fence_term, want->recov.desc.fence_term);
	}
out:
	mxfs_pal_free(first);
	mxfs_pal_free(again);
	mxfs_pal_free(want);
	return rc;
}

/*
 * Whether the victim's descriptor already carries a durable certificate that
 * proves its exclusion: at SNAPSHOTTING (the prover's fence-time manifest
 * still to be scanned and sealed) or at any later stage.  Read-only.  It
 * authorises nothing that mutates: a replayer waiting for the seal may begin
 * only read-only work whose soundness rests on the exclusion alone, the slice's
 * stability proof (xfs/xfs_mxfs_recovery.c, fr_stab_early); the claim, the
 * replay and every purge still wait for mxfs_disklock_recovery_claim.
 */
bool mxfs_disklock_recovery_exclusion_durable(struct mxfs_disklock_ctx *ctx,
					      int slot, mxfs_node_id_t victim,
					      mxfs_epoch_t victim_epoch)
{
	struct mxfs_disklock_heartbeat *cur;
	const struct mxfs_recov_desc *d;
	const char *why = NULL;
	bool ok = false;
	int rc;

	if (!ctx || !ctx->dev || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS ||
	    !victim || !victim_epoch)
		return false;
	cur = mxfs_pal_alloc(sizeof(*cur));
	if (!cur)
		return false;
	DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read_prio(ctx->dev,
				     ctx->base_offset +
				     (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE,
				     cur, sizeof(*cur)));
	if (rc >= 0) {
		d = recov_desc_of(cur);
		ok = d && d->victim_node == victim &&
		     inc_eq(d->victim_epoch, victim_epoch) &&
		     recov_cert_proves_exclusion_at(d,
				ctx->have_fs_identity ? ctx->fs_gen : 0, slot,
				victim, victim_epoch,
				MXFS_RECOV_STAGE_SNAPSHOTTING, &why) &&
		     mxfs_disklock_cert_method_ok(ctx, d->fence_kind,
				cert_basis_of_kind(d->fence_kind), &why);
	}
	mxfs_pal_free(cur);
	return ok;
}

int mxfs_disklock_recovery_claim(struct mxfs_disklock_ctx *ctx, int slot,
				 mxfs_node_id_t victim,
				 mxfs_epoch_t victim_epoch,
				 struct mxfs_recov_auth *out_auth)
{
	struct mxfs_disklock_heartbeat *cur, *want;
	const struct mxfs_recov_desc *d;
	const char *why = NULL;
	uint64_t off;
	unsigned int stage;
	int rc;

	if (!ctx || !ctx->dev || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS ||
	    !victim)
		return -EINVAL;

	cur = mxfs_pal_alloc(sizeof(*cur));
	want = mxfs_pal_alloc(sizeof(*want));
	if (!cur || !want) {
		mxfs_pal_free(cur);
		mxfs_pal_free(want);
		return -ENOMEM;
	}
	off = ctx->base_offset + (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;

	DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read_prio(ctx->dev, off, cur,
							 sizeof(*cur)));
	if (rc < 0)
		goto out;

	d = recov_desc_of(cur);
	if (!d) {
		rc = recov_desc_present(cur) ? -EPROTO : -ENOENT;
		goto out;
	}
	if (d->victim_node != victim ||
	    !inc_eq(d->victim_epoch, victim_epoch)) {
		rc = -ESTALE;
		goto out;
	}
	/*
	 * The certificate is checked BEFORE ownership, and that ordering matters:
	 * "-EPERM, not certified" tells the caller to wait for a prover, while
	 * "-EBUSY, owned" tells it another replayer already has the job.  Getting
	 * -EBUSY for an uncertified descriptor would send an elected replayer off
	 * to wait for a recovery that nobody is authorised to run.
	 */
	if (!mxfs_recov_cert_proves_exclusion(d,
		    ctx->have_fs_identity ? ctx->fs_gen : 0,
		    slot, victim, victim_epoch, &why) ||
		!mxfs_disklock_cert_method_ok(ctx, d->fence_kind,
					      cert_basis_of_kind(d->fence_kind),
					      &why) ||
		(!recov_mptr_of(cur) &&
		 (why = "certified but carries no valid fence-time manifest pointer"))) {
		mxfs_pal_log_repeating(MXFS_LOG_WARN,
		    "disklock: P236-CLAIM-UNCERTIFIED slot=%d victim=%u stage=%u "
		    "kind=%u -- %s; refusing the claim.  Nothing on this slice may be "
		    "replayed, purged, repaired or published",
		    slot, victim, d->stage, d->fence_kind, why ? why : "?");
		rc = -EPERM;
		goto out;
	}
	if (d->owner_node == ctx->local_node &&
	    inc_eq(d->owner_epoch, ctx->epoch)) {
		recov_auth_issue(out_auth, d);
		rc = (int)d->stage;     /* idempotent: re-acquire our own auth */
		goto out;
	}
	if (d->owner_node != MXFS_RECOV_OWNER_NONE) {
		rc = -EBUSY;
		goto out;
	}

	/*
	 * Claiming an UNOWNED lease is NOT takeover: there is no prior
	 * owner to displace and nothing to prove dead, so there is no abandonment
	 * wait.  The CAS covers the WHOLE record, so the immutable certificate
	 * bytes are carried through byte for byte and any concurrent change to
	 * them loses the race.
	 */
	stage = d->stage;
	*want = *cur;
	want->recov.desc.owner_node     = ctx->local_node;
	want->recov.desc.owner_epoch    = ctx->epoch;
	recov_desc_set_owner_slot(ctx, &want->recov.desc);   /* */
	want->recov.desc.owner_term     = 1;
	want->recov.desc.stage_seq      = d->stage_seq + 1;
	want->recov.desc.owner_stamp_ms = recov_stamp_after(d->owner_stamp_ms);
	recov_desc_seal(want);

	rc = recov_cas_durable(ctx, slot, cur, want);
	if (rc == 0) {
		recov_auth_issue(out_auth, &want->recov.desc);
		mxfs_pal_log(MXFS_LOG_DEBUG,
		    "disklock: P236-RECOV-CLAIMED slot=%d victim=%u epoch=%llu "
		    "gen=%llu owner=%u term=1 stage=%u -- claimed a CERTIFIED unowned "
		    "recovery (proved by node=%u term=%u); this is a recovery lease, "
		    "not a member slot",
		    slot, victim, (unsigned long long)d->victim_epoch,
		    (unsigned long long)d->recovery_gen, ctx->local_node, stage,
		    d->fence_prover_node, d->fence_term);
		rc = (int)stage;
	}
out:
	mxfs_pal_free(cur);
	mxfs_pal_free(want);
	return rc;
}

/*
 * (D-MOUNT-RECOV-LEASE-STRANDED-BY-DEPARTED-OWNER-UNMOUNTABLE-532,
 * Design-consult ruling): durably GIVE BACK every recovery lease this incarnation
 * still owns, BEFORE the clean member-slot release retires the identity.
 * A mount whose cohort-barrier replay failed abandons its claim here; the
 * descriptor returns to UNOWNED with its stage and certificate preserved,
 * so the next claimant (this node's next incarnation included) proceeds
 * immediately instead of waiting forever on an owner that can never be
 * proved dead (a cleanly departed incarnation has no heartbeat to expire).
 *
 * Caller contract (the ruling's ordering): runs only after the incarnation
 * has stopped submitting recovery work — release_slot already requires the
 * heartbeat stopped and the DLM teardown has joined its workers by then;
 * the mount barrier's replay is synchronous and has returned.
 *
 * Returns 0 iff it can PROVE this incarnation owns no descriptor (none
 * found, or every found one durably given back).  Any read failure or
 * failed give-back returns an error — the caller must then NOT write the
 * clean member release: an owned descriptor with a fenceable owner is
 * recoverable via HB expiry + fence; an unfenceable orphan owner is the
 * D-532 permanent-unmount state.
 */
/* the give-back's first reads (dl_relinquish_read_threads) */
struct dl_relinq_reads;

/* one thread's disjoint run of slots */
struct dl_relinq_part {
	struct dl_relinq_reads *w;
	int		first, n;
	mxfs_thread_t	*thread;
};

struct dl_relinq_reads {
	struct mxfs_disklock_ctx *ctx;
	uint8_t		*tbl;		/* MXFS_DISKLOCK_HB_SIZE, I/O allocator */
	int		rc[MXFS_DISKLOCK_HB_SLOTS];	/* 0 = slot's copy read */
	struct dl_relinq_part part[MXFS_DISKLOCK_HB_SLOTS];
};

static void dl_relinq_read_part(void *arg)
{
	struct dl_relinq_part *p = arg;
	struct dl_relinq_reads *w = p->w;
	int s, rc;

	for (s = p->first; s < p->first + p->n; s++) {
		/* one record a command, no context lock (heartbeat stopped) */
		rc = mxfs_pal_bdev_read_prio(w->ctx->dev, w->ctx->base_offset +
				(uint64_t)s * MXFS_DISKLOCK_RECORD_SIZE,
				w->tbl + (size_t)s * MXFS_DISKLOCK_RECORD_SIZE,
				MXFS_DISKLOCK_RECORD_SIZE);
		w->rc[s] = rc < 0 ? rc : 0;
	}
}

int mxfs_disklock_recovery_relinquish_owned(struct mxfs_disklock_ctx *ctx)
{
	struct mxfs_disklock_heartbeat *cur, *want;
	struct dl_relinq_reads *w = NULL;
	int slot, rc, tries, owned = 0, given = 0, failed = 0;
	int nthr, per, k, np = 0, pre_ok = 0;
	uint64_t t0;

	if (!ctx || !ctx->dev)
		return -EINVAL;
	cur  = mxfs_pal_alloc(sizeof(*cur));
	want = mxfs_pal_alloc(sizeof(*want));
	if (!cur || !want) {
		mxfs_pal_free(cur);
		mxfs_pal_free(want);
		return -ENOMEM;
	}

	t0 = mxfs_pal_time_ms();
	nthr = READ_ONCE(mxfs_dl_relinquish_read_threads);
	if (nthr > MXFS_DISKLOCK_HB_SLOTS)
		nthr = MXFS_DISKLOCK_HB_SLOTS;
	if (nthr > 1) {
		w = mxfs_pal_alloc(sizeof(*w));
		if (w) {
			w->ctx = ctx;
			w->tbl = mxfs_pal_alloc_io(MXFS_DISKLOCK_HB_SIZE);
			if (!w->tbl) {
				mxfs_pal_free(w);
				w = NULL;
			}
		}
	}
	if (w) {
		/* disjoint runs of slots; part 0 runs here, and so does a part
		 * whose thread could not start */
		per = (MXFS_DISKLOCK_HB_SLOTS + nthr - 1) / nthr;
		for (slot = 0; slot < MXFS_DISKLOCK_HB_SLOTS; slot++)
			w->rc[slot] = -EIO;
		for (k = 0; k * per < MXFS_DISKLOCK_HB_SLOTS; k++) {
			w->part[k].w = w;
			w->part[k].first = k * per;
			w->part[k].n = (k + 1) * per <= MXFS_DISKLOCK_HB_SLOTS ?
				       per : MXFS_DISKLOCK_HB_SLOTS - k * per;
			w->part[k].thread = k > 0 ?
				mxfs_pal_thread_create(dl_relinq_read_part,
						       &w->part[k]) : NULL;
			np++;
		}
		dl_relinq_read_part(&w->part[0]);
		for (k = 1; k < np; k++)
			if (!w->part[k].thread)
				dl_relinq_read_part(&w->part[k]);
		for (k = 1; k < np; k++)
			if (w->part[k].thread)
				mxfs_pal_thread_join(w->part[k].thread);
		for (slot = 0; slot < MXFS_DISKLOCK_HB_SLOTS; slot++)
			if (w->rc[slot] == 0)
				pre_ok++;
	}

	for (slot = 0; slot < MXFS_DISKLOCK_HB_SLOTS; slot++) {
		uint64_t off = ctx->base_offset +
			       (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;

		for (tries = 0; tries < 2; tries++) {
			const struct mxfs_recov_desc *d;

			if (w && tries == 0 && w->rc[slot] == 0) {
				/* first judgement from this slot's own read above;
				 * a lost CAS below re-reads it alone */
				memcpy(cur, w->tbl + (size_t)slot *
				       MXFS_DISKLOCK_RECORD_SIZE, sizeof(*cur));
				rc = 0;
			} else {
				DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read_prio(
						ctx->dev, off, cur, sizeof(*cur)));
			}
			if (rc < 0) {
				/* cannot PROVE we do not own this one */
				failed++;
				mxfs_pal_log(MXFS_LOG_WARN,
				    "disklock: P236-RELINQ-READFAIL slot=%d rc=%d -- cannot "
				    "prove this incarnation owns no recovery here",
				    slot, rc);
				break;
			}
			d = recov_desc_of(cur);
			if (!d || d->owner_node != ctx->local_node ||
			    !inc_eq(d->owner_epoch, ctx->epoch))
				break;          /* not ours (any more) — nothing to do */

			owned++;
			*want = *cur;
			want->recov.desc.owner_node     = MXFS_RECOV_OWNER_NONE;
			want->recov.desc.owner_epoch    = 0;
			want->recov.desc.owner_slot     = 0;
			want->recov.desc.flags         &= ~MXFS_RECOV_F_OWNER_BOOTSTRAP;  /* */
			want->recov.desc.owner_term     = 0;
			want->recov.desc.stage_seq      = d->stage_seq + 1;
			want->recov.desc.owner_stamp_ms =
			    recov_stamp_after(d->owner_stamp_ms);
			recov_desc_seal(want);

			rc = recov_cas_durable(ctx, slot, cur, want);
			if (rc == 0) {
				given++;
				mxfs_pal_log(MXFS_LOG_WARN,
				    "disklock: P236-RECOV-RELINQUISH slot=%d victim=%u "
				    "stage=%u -- this departing incarnation (node=%u) gave "
				    "its recovery lease back UNOWNED (stage and certificate "
				    "preserved); the next claimant proceeds without a "
				    "death proof (D-532)",
				    slot, d->victim_node, d->stage, ctx->local_node);
				break;
			}
			if (rc == -EAGAIN && tries == 0) {
				owned--;        /* re-read and re-judge once */
				continue;
			}
			failed++;
			mxfs_pal_log(MXFS_LOG_WARN,
			    "disklock: P236-RELINQ-FAIL slot=%d rc=%d -- the give-back "
			    "did not land; the member slot must NOT be cleanly "
			    "released (identity must stay fenceable)",
			    slot, rc);
			break;
		}
		if (failed)
			break;
	}

	if (owned || failed)
		mxfs_pal_log(MXFS_LOG_DEBUG,
		    "disklock: P236-RELINQ-SUMMARY node=%u owned=%d given_back=%d "
		    "failed=%d",
		    ctx->local_node, owned, given, failed);
	mxfs_pal_log(MXFS_LOG_DEBUG,
	    "disklock: P-RELINQ-WALL node=%u threads=%d parts=%d pre_ok=%d "
	    "owned=%d given_back=%d failed=%d ms=%llu -- a clean release's "
	    "recovery give-back over the heartbeat records "
	    "(dl_relinquish_read_threads: threads>1 read the slots on that many "
	    "threads first, one command a slot; pre_ok slots judged from those "
	    "reads, the rest read one at a time)",
	    ctx->local_node, w ? nthr : 1, np, pre_ok, owned, given, failed,
	    (unsigned long long)(mxfs_pal_time_ms() - t0));

	if (w) {
		mxfs_pal_free_io(w->tbl);
		mxfs_pal_free(w);
	}
	mxfs_pal_free(cur);
	mxfs_pal_free(want);
	return failed ? -EIO : 0;
}

int mxfs_disklock_recovery_relinquish_slot(struct mxfs_disklock_ctx *ctx,
					   int slot,
					   const struct mxfs_recov_auth *auth)
{
	struct mxfs_disklock_heartbeat *cur, *want;
	const struct mxfs_recov_desc *d;
	uint64_t off;
	int rc;

	if (!ctx || !ctx->dev || !auth || slot < 0 ||
	    slot >= MXFS_DISKLOCK_HB_SLOTS)
		return -EINVAL;
	cur  = mxfs_pal_alloc(sizeof(*cur));
	want = mxfs_pal_alloc(sizeof(*want));
	if (!cur || !want) {
		mxfs_pal_free(cur);
		mxfs_pal_free(want);
		return -ENOMEM;
	}
	off = ctx->base_offset + (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;

	DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read_prio(ctx->dev, off, cur,
							 sizeof(*cur)));
	if (rc < 0)
		goto out;
	d = recov_desc_of(cur);
	if (!d || d->owner_node != ctx->local_node ||
	    !inc_eq(d->owner_epoch, ctx->epoch) ||
	    !recov_tok_eq(d->recovery_gen, auth->recovery_gen) ||
	    d->owner_term != auth->owner_term ||
	    d->victim_slot != auth->victim_slot ||
	    d->victim_node != auth->victim_node) {
		rc = -ENOENT;
		goto out;
	}

	*want = *cur;
	want->recov.desc.owner_node     = MXFS_RECOV_OWNER_NONE;
	want->recov.desc.owner_epoch    = 0;
	want->recov.desc.owner_slot     = 0;
	want->recov.desc.flags         &= ~MXFS_RECOV_F_OWNER_BOOTSTRAP;  /* */
	want->recov.desc.owner_term     = 0;
	want->recov.desc.stage_seq      = d->stage_seq + 1;
	want->recov.desc.owner_stamp_ms = recov_stamp_after(d->owner_stamp_ms);
	recov_desc_seal(want);

	rc = recov_cas_durable(ctx, slot, cur, want);
	if (rc == 0)
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P236-RECOV-RELINQUISH-SLOT slot=%d victim=%u stage=%u "
		    "gen=%llu term=%u -- owner node=%u/%llu gave its recovery lease "
		    "back UNOWNED after the bounded completion deadline (stage and "
		    "certificate preserved); a successor may take it over",
		    slot, d->victim_node, d->stage,
		    (unsigned long long)d->recovery_gen, d->owner_term,
		    ctx->local_node, (unsigned long long)ctx->epoch);
	else
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P236-RELINQ-SLOT-FAIL slot=%d victim=%u rc=%d -- the "
		    "give-back did not land",
		    slot, d->victim_node, rc);
out:
	mxfs_pal_free(cur);
	mxfs_pal_free(want);
	return rc;
}

int mxfs_disklock_recovery_slot_status(struct mxfs_disklock_ctx *ctx, int slot,
				       mxfs_node_id_t victim,
				       mxfs_epoch_t victim_epoch)
{
	struct mxfs_disklock_heartbeat *cur;
	uint64_t off;
	int rc;

	if (!ctx || !ctx->dev || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS ||
	    !victim)
		return -EINVAL;

	cur = mxfs_pal_alloc(sizeof(*cur));
	if (!cur)
		return -ENOMEM;
	off = ctx->base_offset + (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;

	DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read_prio(ctx->dev, off, cur,
							 sizeof(*cur)));
	if (rc < 0)
		goto out;

	if (recov_desc_present(cur)) {
		rc = recov_desc_of(cur) ? MXFS_RECOV_SLOT_DESCRIPTOR
					: MXFS_RECOV_SLOT_UNREADABLE;
		goto out;
	}
	if (cur->magic != MXFS_DISKLOCK_MAGIC || hb_gen_foreign(ctx, cur)) {
		rc = MXFS_RECOV_SLOT_CONSUMABLE;
		goto out;
	}
	if ((cur->flags != MXFS_DISKLOCK_FLAG_ACTIVE &&
	     cur->flags != MXFS_DISKLOCK_FLAG_WITHDRAWN) ||
		cur->node_id != victim) {
		rc = MXFS_RECOV_SLOT_FOREIGN;
		goto out;
	}
	/*
	 * Same predicate as recovery_begin's supersession arm, and deliberately no
	 * weaker: a valid feature block at the CURRENT proto_gen, flags == ACTIVE
	 * (a WITHDRAWN successor is itself dead and owes its own replay), both
	 * incarnations nonzero, and the two differing.
	 */
	if (inc_valid(victim_epoch) && !inc_eq(cur->epoch, victim_epoch)) {
		if (cur->flags == MXFS_DISKLOCK_FLAG_ACTIVE &&
		    hb_feature_state(cur) == MXFS_HBFEAT_OK &&
		    inc_valid(cur->epoch))
			rc = MXFS_RECOV_SLOT_SUPERSEDED;
		else
			rc = MXFS_RECOV_SLOT_FOREIGN;
		goto out;
	}
	rc = MXFS_RECOV_SLOT_UNFENCED;
out:
	mxfs_pal_free(cur);
	return rc;
}

int mxfs_disklock_recovery_replay_authorized(struct mxfs_disklock_ctx *ctx,
					     int slot,
					     mxfs_node_id_t victim,
					     mxfs_epoch_t victim_epoch,
					     const struct mxfs_recov_auth *auth,
					     const char *site,
					     uint16_t *out_fence_kind)
{
	struct mxfs_disklock_heartbeat *cur;
	const struct mxfs_recov_desc *d;
	const char *why = NULL;
	uint64_t off;
	int rc;

	if (out_fence_kind)
		*out_fence_kind = MXFS_FENCE_KIND_NONE;
	if (!site)
		site = "?";
	if (!ctx || !ctx->dev || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS ||
	    !victim) {
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P236-REPLAY-REFUSED site=%s slot=%d victim=%u -- bad "
		    "arguments; a gate that cannot identify what it is authorising "
		    "authorises nothing",
		    site, slot, victim);
		return -EINVAL;
	}

	/*
	 * Deliberately a FRESH READ every time, never a cached snapshot.  The
	 * platter is the authority (rule 6) and this gate sits in front of
	 * irreversible work: in-place XFS log replay onto the shared LUN,
	 * destructive manifest repair, sector zeroing.  One extra 512-byte
	 * prio read is not a cost worth trading for that.
	 */
	cur = mxfs_pal_alloc(sizeof(*cur));
	if (!cur)
		return -ENOMEM;
	off = ctx->base_offset + (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;

	DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read_prio(ctx->dev, off, cur,
							 sizeof(*cur)));
	if (rc < 0) {
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P236-REPLAY-REFUSED site=%s slot=%d victim=%u rc=%d -- "
		    "could not read the victim's sector; authorisation is UNKNOWN and "
		    "unknown is refused",
		    site, slot, victim, rc);
		goto out;
	}

	d = recov_desc_of(cur);
	if (!d) {
		rc = recov_desc_present(cur) ? -EPROTO : -ENOENT;
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P236-REPLAY-REFUSED site=%s slot=%d victim=%u rc=%d -- "
		    "%s.  No certificate means no proof that the victim is excluded "
		    "from the LUN, and replaying its journal slice while it can still "
		    "write is how two nodes write the same blocks",
		    site, slot, victim, rc,
		    rc == -EPROTO ? "the descriptor cannot be validated by this build" :
				    "the slot carries no recovery descriptor");
		goto out;
	}

	if (!mxfs_recov_cert_proves_exclusion(d,
		    ctx->have_fs_identity ? ctx->fs_gen : 0,
		    slot, victim, victim_epoch, &why) ||
		!mxfs_disklock_cert_method_ok(ctx, d->fence_kind,
					      cert_basis_of_kind(d->fence_kind),
					      &why) ||
		(!recov_mptr_of(cur) &&
		 (why = "certified but carries no valid fence-time manifest pointer"))) {
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P236-REPLAY-REFUSED site=%s slot=%d victim=%u "
		    "epoch=%llu stage=%u kind=%u resv=0x%02x -- %s",
		    site, slot, victim, (unsigned long long)victim_epoch,
		    d->stage, d->fence_kind, d->fence_resv_type, why ? why : "?");
		rc = -EPERM;
		goto out;
	}

	/*
	 * Certified.  If the caller holds an execution lease it must still be the
	 * current one — otherwise we were taken over while we worked and nothing
	 * we are about to do may be published.  A NULL auth is a pre-claim probe
	 * and gets the certificate answer only.
	 */
	if (auth && !recov_auth_holds(ctx, d, auth)) {
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P236-REPLAY-REFUSED site=%s slot=%d victim=%u -- the "
		    "slice is certified fenced, but the execution lease is now "
		    "owner=%u epoch=%llu term=%u and we hold node=%u epoch=%llu "
		    "gen=%llu term=%u.  We were taken over mid-flight",
		    site, slot, victim, d->owner_node,
		    (unsigned long long)d->owner_epoch, d->owner_term,
		    ctx->local_node, (unsigned long long)ctx->epoch,
		    (unsigned long long)auth->recovery_gen, auth->owner_term);
		rc = -EBUSY;
		goto out;
	}

	if (out_fence_kind)
		*out_fence_kind = d->fence_kind;
	rc = 0;
out:
	mxfs_pal_free(cur);
	return rc;
}

void mxfs_disklock_set_expire_cb(struct mxfs_disklock_ctx *ctx,
				  mxfs_disklock_expire_cb cb, void *data)
{
	ctx->expire_cb = cb;
	ctx->expire_cb_data = data;
}

void mxfs_disklock_set_fs_identity(struct mxfs_disklock_ctx *ctx,
				   const uint8_t *fs_uuid)
{
	mxfs_volume_id_t vid;

	if (!ctx || !fs_uuid)
		return;

	memcpy(ctx->fs_uuid, fs_uuid, 16);
	vid = mxfs_uuid_to_volume_id(fs_uuid, 16);
	ctx->fs_gen = (uint32_t)(vid ^ (vid >> 32));
	if (ctx->fs_gen == 0)
		ctx->fs_gen = 1;        /* 0 means legacy/unset on disk */
	ctx->have_fs_identity = true;
}

/* the same fold, for a caller that has no disklock yet (the bootstrap
 * record is read BEFORE the PR REGISTER, §6.1 waiter rule). */
uint32_t mxfs_disklock_fs_gen_of(const uint8_t *fs_uuid)
{
	mxfs_volume_id_t vid;
	uint32_t gen;

	if (!fs_uuid)
		return 0;
	vid = mxfs_uuid_to_volume_id(fs_uuid, 16);
	gen = (uint32_t)(vid ^ (vid >> 32));
	return gen ? gen : 1;
}

void mxfs_disklock_set_fence_cb(struct mxfs_disklock_ctx *ctx,
				mxfs_disklock_fence_cb cb, void *data)
{
	if (!ctx)
		return;
	ctx->fence_cb = cb;
	ctx->fence_cb_data = data;
}

void mxfs_disklock_set_conflict_cb(struct mxfs_disklock_ctx *ctx,
				   mxfs_disklock_conflict_cb cb, void *data)
{
	if (!ctx)
		return;
	ctx->conflict_cb = cb;
	ctx->conflict_cb_data = data;
}

void mxfs_disklock_set_dbg_purge_hook(struct mxfs_disklock_ctx *ctx,
				      mxfs_disklock_dbg_purge_hook hook,
				      void *data)
{
	if (!ctx)
		return;
	ctx->dbg_purge_hook = hook;
	ctx->dbg_purge_hook_data = data;
}

void mxfs_disklock_set_evict_cb(struct mxfs_disklock_ctx *ctx,
				mxfs_disklock_evict_cb cb, void *data)
{
	if (!ctx)
		return;
	ctx->evict_cb = cb;
	ctx->evict_cb_data = data;
}

/*
 * producer side of the inode-eviction ring.  Record that this node has
 * freed inode `ino` (now at di_gen `gen`).  Non-blocking: append to the in-mem
 * staging ring (overwriting the oldest entry once full — peers detect the gap
 * via the head_seq jump and fall back to a sweep) and bump the publish counter.
 * disklock_hb_fn serialises this into the outgoing heartbeat on its next write.
 */
void mxfs_disklock_note_freed(struct mxfs_disklock_ctx *ctx,
			      uint64_t ino, uint32_t gen, uint32_t type)
{
	uint32_t idx;

	if (!ctx || !ctx->evict_lock)
		return;

	mxfs_pal_mutex_lock(ctx->evict_lock);
	/*
	 * dedup — if the most-recent staged entry is the same (ino,type)
	 * we just published, skip.  A node renaming 20 files in one shared dir
	 * would otherwise stage 20 identical DIR_MODIFY entries and overflow the
	 * 28-deep ring (evicting other peers' useful entries).  One entry per dir
	 * per burst is enough; the consumer's gen-bump is idempotent.
	 */
	if (ctx->evict_head_seq > 0) {
		uint32_t prev = (ctx->evict_head_seq - 1) % MXFS_EVICT_RING_ENTRIES;
		if (ctx->evict_stage[prev].ino == ino &&
		    ctx->evict_stage[prev].type == type) {
			mxfs_pal_mutex_unlock(ctx->evict_lock);
			return;
		}
	}
	idx = ctx->evict_head_seq % MXFS_EVICT_RING_ENTRIES;
	ctx->evict_stage[idx].ino = ino;
	ctx->evict_stage[idx].gen = gen;
	ctx->evict_stage[idx].type = type;
	ctx->evict_head_seq++;
	if (dl_instr_on())
		mxfs_pal_log(MXFS_LOG_DEBUG,
		    "mxfs: P-EVICT-STAGE ino=%llu type=%u head_seq=%u",
		    (unsigned long long)ino, type, ctx->evict_head_seq);
	if (ctx->evict_count < MXFS_EVICT_RING_ENTRIES)
		ctx->evict_count++;
	mxfs_pal_mutex_unlock(ctx->evict_lock);
}

void mxfs_disklock_monitor_node(struct mxfs_disklock_ctx *ctx,
				 mxfs_node_id_t node_id)
{
	int slot = mxfs_disklock_find_node_slot(ctx, node_id);

	if (slot < 0) {
		mxfs_pal_log(MXFS_LOG_WARN,
		    "mxfs: node %u has not started heartbeat yet, "
		    "will retry monitoring", node_id);
		return;
	}

	memset(&ctx->node_track[slot], 0, sizeof(ctx->node_track[slot]));
	ctx->slot_node_id[slot] = node_id;
	ctx->monitored[slot] = true;
	mxfs_pal_log(MXFS_LOG_DEBUG,
	    "disklock: monitoring node %u (slot %d)", node_id, slot);
}

/*
 * v0.5.0: override the dead-declaration window.  The monitor declares a
 * peer dead after dead_threshold consecutive stale heartbeat samples at
 * MXFS_DISKLOCK_HB_INTERVAL_MS each; 0 restores the attachment's default
 * (12 s on SCSI or shared, 62 s on DRBD).  Test rigs need fast fail-detect — crash
 * recovery (lock purge + foreign-slice replay) is gated on this.
 * Floor of 2 samples: one stale sample is sampling-phase noise, not death.
 */
void mxfs_disklock_set_dead_timeout_ms(struct mxfs_disklock_ctx *ctx,
				       uint32_t timeout_ms)
{
	uint32_t samples;

	if (!ctx)
		return;
	if (timeout_ms == 0) {
		ctx->dead_window_set = false;
		ctx->dead_threshold = disklock_default_dead_threshold(ctx);
		disklock_auth_lease_update(ctx);
		return;
	}
	samples = timeout_ms / MXFS_DISKLOCK_HB_INTERVAL_MS;
	if (samples < 2)
		samples = 2;
	ctx->dead_window_set = true;
	ctx->dead_threshold = samples;
	mxfs_pal_log(MXFS_LOG_INFO,
	    "disklock: dead-declaration window set to %u ms (%u samples)",
	    samples * MXFS_DISKLOCK_HB_INTERVAL_MS, samples);
	disklock_auth_lease_update(ctx);
}

/*
 * The mount's witness confirmed that the attachment's fence authority excluded
 * @node from this replica.  The monitor consumes the posting on its next pass
 * (the excluded-peer arm there); the sequence number keeps a newer posting from
 * being cleared by the pass that consumed an older one.
 */
void mxfs_disklock_post_excluded(struct mxfs_disklock_ctx *ctx,
				 mxfs_node_id_t node)
{
	if (!ctx || !node)
		return;
	dl_ctx_lock(ctx);
	ctx->excl_post_node = node;
	ctx->excl_post_seq++;
	dl_ctx_unlock(ctx);
}

/*
 * v0.5.0 foreign-slice replay election: return the lowest live heartbeat
 * slot among the survivors (this node's own slot plus every monitored
 * slot whose tracker says live), excluding skip_slot (the dead node).
 * Survivors each compute this from their own monitor view; the node
 * whose local_slot equals the result is the elected replayer.  Double
 * election is correctness-safe (replay is LSN-gated/idempotent), so a
 * transiently divergent view only costs duplicate work.
 *
 * Called from the heartbeat thread (lease-expire path) — the same thread
 * that mutates monitored[]/node_track[], so no locking is needed.
 */
/*  advisory per-slot liveness — see disklock.h. */
bool mxfs_disklock_slot_live(struct mxfs_disklock_ctx *ctx, int slot)
{
	if (!ctx || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS)
		return false;
	if (slot == ctx->local_slot)
		return true;
	return ctx->monitored[slot] && ctx->node_track[slot].live;
}

/*  advisory beat age of a peer's slot -- see disklock.h. */
long long mxfs_disklock_slot_beat_age_ms(struct mxfs_disklock_ctx *ctx, int slot)
{
	uint64_t at;

	if (!ctx || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS ||
	    slot == ctx->local_slot)
		return -1;
	if (!READ_ONCE(ctx->monitored[slot]) ||
	    !READ_ONCE(ctx->node_track[slot].live))
		return -1;
	at = READ_ONCE(ctx->node_track[slot].last_change_ms);
	if (!at)
		return -1;
	return (long long)(mxfs_pal_time_ms() - at);
}

/*  what the monitor can prove about a peer's beat -- see disklock.h. */
int mxfs_disklock_slot_beat_evidence(struct mxfs_disklock_ctx *ctx, int slot,
				     uint64_t fresh_ms, uint64_t silent_ms)
{
	const struct mxfs_disklock_node_track *nt;
	uint64_t now, lb, seen, good;

	if (!ctx || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS ||
	    slot == ctx->local_slot)
		return MXFS_DL_BEAT_NONE;
	if (!READ_ONCE(ctx->monitored[slot]) ||
	    !READ_ONCE(ctx->node_track[slot].live))
		return MXFS_DL_BEAT_NONE;
	nt = &ctx->node_track[slot];
	lb = READ_ONCE(nt->beat_lb_ms);
	seen = READ_ONCE(nt->last_change_ms);
	good = READ_ONCE(nt->good_issue_ms);
	now = mxfs_pal_time_ms();
	if (lb && now >= lb && now - lb <= fresh_ms)
		return MXFS_DL_BEAT_FRESH;
	/* a read issued silent_ms after the sighting completed still held the
	 * stamp: nothing landed in between */
	if (seen && good > seen && good - seen >= silent_ms)
		return MXFS_DL_BEAT_SILENT;
	return MXFS_DL_BEAT_UNKNOWN;
}

/*  slots other than this node's that it still counts -- see disklock.h. */
int mxfs_disklock_other_slots_held(struct mxfs_disklock_ctx *ctx)
{
	int slot, n = 0;

	if (!ctx)
		return 0;
	for (slot = 0; slot < MXFS_DISKLOCK_HB_SLOTS; slot++) {
		if (slot == ctx->local_slot)
			continue;
		if ((READ_ONCE(ctx->monitored[slot]) &&
		     READ_ONCE(ctx->node_track[slot].live)) ||
		    READ_ONCE(ctx->recovery_pending[slot]))
			n++;
	}
	return n;
}

/*
 * — see disklock.h.  Disk truth about slot occupancy, for the
 * recovery coordinator's takeover gate.  Priority read so it pierces every
 * cache layer the way the recovery ops themselves do; a read failure is
 * reported through *out_read_ok and answered "still resident" so a caller
 * that cannot see the sector never concludes departure from silence.
 */
bool mxfs_disklock_slot_holds_incarnation(struct mxfs_disklock_ctx *ctx,
					  int slot, mxfs_node_id_t node,
					  mxfs_epoch_t epoch,
					  bool *out_read_ok)
{
	struct mxfs_disklock_heartbeat *hb;
	uint64_t off;
	bool held;
	int rc;

	if (out_read_ok)
		*out_read_ok = false;
	if (!ctx || !ctx->dev || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS ||
	    !node)
		return true;            /* cannot prove departure — fail closed */
	/*
	 * No incarnation named.  This function's entire contract is fail-closed
	 * ("cannot prove departure -> say it is still resident"), but the match
	 * below is an equality test, so a zero `epoch` against a real record
	 * would return FALSE — i.e. actively assert departure — from an argument
	 * that proves nothing.  That is the wrong direction, and it is exactly
	 * the wildcard hazard the incarnation work exists to remove.
	 */
	if (!inc_valid(epoch))
		return true;

	hb = mxfs_pal_alloc(sizeof(*hb));
	if (!hb)
		return true;
	off = ctx->base_offset + (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;

	DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read_prio(ctx->dev, off, hb,
							 sizeof(*hb)));
	if (rc < 0) {
		mxfs_pal_free(hb);
		return true;            /* unread sector: assume still resident */
	}
	if (out_read_ok)
		*out_read_ok = true;

	held = (hb->magic == MXFS_DISKLOCK_MAGIC &&
		hb->flags == MXFS_DISKLOCK_FLAG_ACTIVE &&
		hb->node_id == node &&
		hb->epoch == epoch &&
		!hb_gen_foreign(ctx, hb));
	mxfs_pal_free(hb);
	return held;
}

/* — see disklock.h.  The positive-proof sibling of the check above. */
bool mxfs_disklock_slot_carries_incarnation(struct mxfs_disklock_ctx *ctx,
					    int slot, mxfs_node_id_t node,
					    mxfs_epoch_t epoch,
					    bool *out_read_ok)
{
	struct mxfs_disklock_heartbeat *hb;
	uint64_t off;
	bool carried;
	int rc;

	if (out_read_ok)
		*out_read_ok = false;
	if (!ctx || !ctx->dev || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS ||
	    !node || !inc_valid(epoch))
		return false;
	hb = mxfs_pal_alloc(sizeof(*hb));
	if (!hb)
		return false;
	off = ctx->base_offset + (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;

	DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read_prio(ctx->dev, off, hb,
							 sizeof(*hb)));
	if (rc < 0) {
		mxfs_pal_free(hb);
		return false;
	}
	if (out_read_ok)
		*out_read_ok = true;

	carried = (hb->magic == MXFS_DISKLOCK_MAGIC &&
		   (hb->flags == MXFS_DISKLOCK_FLAG_ACTIVE ||
		    hb->flags == MXFS_DISKLOCK_FLAG_WITHDRAWN) &&
		   hb->node_id == node &&
		   hb->epoch == epoch &&
		   !hb_gen_foreign(ctx, hb));
	mxfs_pal_free(hb);
	return carried;
}

/*
 * Is `slot`'s heartbeat record still being written?  Two FRESH priority reads
 * `gap_ms` apart, compared whole: 1 = it changed between them (a writer is
 * still beating there), 0 = unchanged, <0 = a read failed (the caller treats
 * that as changed: silence is never concluded from an unread sector).  The
 * heartbeat monitor stops tracking a slot once its death is declared, so a
 * caller that must know the victim stopped writing reads the disk itself.
 */
int mxfs_disklock_slot_hb_changing(struct mxfs_disklock_ctx *ctx, int slot,
				   uint32_t gap_ms)
{
	struct mxfs_disklock_heartbeat *a, *b;
	uint64_t off;
	int rc;

	if (!ctx || !ctx->dev || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS)
		return -EINVAL;
	a = mxfs_pal_alloc(sizeof(*a));
	b = mxfs_pal_alloc(sizeof(*b));
	if (!a || !b) {
		mxfs_pal_free(a);
		mxfs_pal_free(b);
		return -ENOMEM;
	}
	off = ctx->base_offset + (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;
	DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read_prio(ctx->dev, off, a,
							 sizeof(*a)));
	if (rc >= 0) {
		mxfs_pal_sleep_ms(gap_ms);
		DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read_prio(ctx->dev, off,
							 b, sizeof(*b)));
	}
	if (rc >= 0)
		rc = memcmp(a, b, sizeof(*a)) ? 1 : 0;
	mxfs_pal_free(a);
	mxfs_pal_free(b);
	return rc;
}

/*
 * (barrier resolved-elsewhere ruling, P0): is `slot`'s sector in an
 * ENUMERATED terminal state for victim {node, epoch}?  Only two shapes
 * count, from a FRESH read: (1) a recognized ZERO record (magic 0, flags
 * EMPTY, no node — what recovery completion / clean release leave), or
 * (2) a valid ACTIVE record of OUR mkfs generation naming a DIFFERENT
 * incarnation (a successor can only claim after the predecessor's
 * completion).  Everything else — the victim itself in any flag state,
 * WITHDRAWN, a recovery descriptor, a foreign-generation ghost, bad magic,
 * an unread sector — is NOT terminal (fail closed).  *why names the shape.
 */
bool mxfs_disklock_slot_terminal_for(struct mxfs_disklock_ctx *ctx, int slot,
				     mxfs_node_id_t node, mxfs_epoch_t epoch,
				     const char **why)
{
	struct mxfs_disklock_heartbeat *hb;
	uint64_t off;
	bool term = false;
	int rc;

	if (why)
		*why = "invalid";
	if (!ctx || !ctx->dev || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS || !node)
		return false;
	hb = mxfs_pal_alloc(sizeof(*hb));
	if (!hb)
		return false;
	off = ctx->base_offset + (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;
	DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read_prio(ctx->dev, off, hb,
							 sizeof(*hb)));
	if (rc < 0) {
		if (why)
			*why = "unread";
		mxfs_pal_free(hb);
		return false;
	}
	if (hb->magic == 0 && hb->flags == MXFS_DISKLOCK_FLAG_EMPTY &&
	    hb->node_id == 0 && hb->epoch == 0) {
		term = true;
		if (why)
			*why = "zero";
	} else if (hb->magic == MXFS_DISKLOCK_MAGIC && !hb_gen_foreign(ctx, hb) &&
		   hb->flags == MXFS_DISKLOCK_FLAG_ACTIVE &&
		   (hb->node_id != node || hb->epoch != epoch)) {
		term = true;
		if (why)
			*why = "successor";
	} else if (why) {
		*why = (hb->magic != MXFS_DISKLOCK_MAGIC) ? "badmagic" :
		       hb_gen_foreign(ctx, hb) ? "foreign" :
		       (hb->flags == MXFS_DISKLOCK_FLAG_WITHDRAWN) ? "withdrawn" :
		       (hb->flags == MXFS_DISKLOCK_FLAG_ACTIVE) ? "victim-active" :
		       "descriptor-or-other";
	}
	mxfs_pal_free(hb);
	return term;
}

/* is this sector what a completed recovery leaves? */
static bool hb_zero_record(const struct mxfs_disklock_heartbeat *hb)
{
	return hb->magic == 0 && hb->flags == MXFS_DISKLOCK_FLAG_EMPTY &&
	       hb->node_id == 0 && hb->epoch == 0;
}

/*
 * The clean-table certificate this heartbeat image carries for slot `slot`
 * (include/mxfs/mxfs_super.h), or 0: KIND_MKFS only in a record that is zero
 * but for the block, with a zero identity, bound to this volume's fs_gen, the
 * crc holding.  No other kind is honoured.
 */
static uint32_t hb_clean_cert_kind(const struct mxfs_disklock_ctx *ctx,
				   const struct mxfs_disklock_heartbeat *hb,
				   uint32_t slot)
{
	struct mxfs_hb_clean_cert c;

	if (!ctx->have_fs_identity)
		return 0;
	memcpy(&c, (const uint8_t *)hb + MXFS_HB_CLEAN_CERT_OFF, sizeof(c));
	if (c.magic != MXFS_HB_CLEAN_CERT_MAGIC || c.slot != slot ||
	    c.fs_gen != ctx->fs_gen ||
	    c.crc32c != mxfs_pal_crc32c(~0U, &c, MXFS_HB_CLEAN_CERT_CRC_LEN))
		return 0;
	if (c.kind == MXFS_HB_CLEAN_CERT_KIND_MKFS) {
		/* exactly what mkfs writes: every byte outside the block zero */
		const uint8_t *p = (const uint8_t *)hb;
		size_t i;

		for (i = 0; i < sizeof(*hb); i++)
			if (p[i] && (i < MXFS_HB_CLEAN_CERT_OFF ||
				     i >= MXFS_HB_CLEAN_CERT_OFF + sizeof(c)))
				return 0;
		return c.node_id == 0 && c.epoch == 0 && c.slot_seq == 0 ?
		       MXFS_HB_CLEAN_CERT_KIND_MKFS : 0;
	}
	return 0;
}

/* A slot never claimed since mkfs: the zero record mkfs wrote, its certificate
 * the only non-zero bytes (see disklock.h). */
bool mxfs_disklock_hb_is_mkfs_zero(const struct mxfs_disklock_ctx *ctx,
				   const struct mxfs_disklock_heartbeat *hb,
				   uint32_t slot)
{
	return ctx && hb &&
	       hb_clean_cert_kind(ctx, hb, slot) == MXFS_HB_CLEAN_CERT_KIND_MKFS;
}

/*
 * Is this sector a dead incarnation's slice replayed with an OPEN obligation
 * case?  A valid recovery descriptor at IMAGES_REPLAYED or later, not
 * quarantined, carrying a published non-terminal obligation record.  Nothing
 * of that incarnation is left to replay (the images are home before the
 * milestone), its custodian retired its grants at the milestone, and the
 * case's AGs are held by the obligation freeze, not by its grants: as a
 * ledger holder it is settled (dl_settle_obl_open).
 */
static bool hb_replayed_obligation_open(const struct mxfs_disklock_heartbeat *hb)
{
	const struct mxfs_recov_desc *d = recov_desc_of(hb);
	const struct mxfs_recov_obl *rec;

	if (!d || d->stage < MXFS_RECOV_STAGE_IMAGES_REPLAYED ||
	    (d->flags & MXFS_RECOV_F_QUARANTINED))
		return false;
	rec = recov_obl_of(hb);
	return rec && rec->count > 0 && !(rec->flags & MXFS_RECOV_OBL_F_TERMINAL);
}

/* — see disklock.h. */
int mxfs_disklock_incarnations_settled(struct mxfs_disklock_ctx *ctx,
				       struct mxfs_disklock_inc_query *q, int n)
{
	struct mxfs_disklock_heartbeat *tab, *sec = NULL;
	int slot, i, rc = 0, settled = 0;
	bool tab_io = true;

	if (!ctx || !ctx->dev || !q || n <= 0)
		return -EINVAL;
	for (i = 0; i < n; i++) {
		q[i].settled = false;
		q[i].why = "unread";
		q[i].tenant = 0;
		q[i].tenant_epoch = 0;
	}
	/*
	 * The table is 32 KiB.  Read in one transfer it is one round trip and
	 * one image; that needs a physically contiguous buffer, because the
	 * device read path cannot map the vmalloc memory the general allocator
	 * hands out above 16 KiB.  When the contiguous allocation fails the
	 * table is read a sector at a time through a small buffer instead.
	 */
	tab = mxfs_pal_alloc_io(sizeof(*tab) * MXFS_DISKLOCK_HB_SLOTS);
	if (!tab) {
		tab_io = false;
		tab = mxfs_pal_alloc(sizeof(*tab) * MXFS_DISKLOCK_HB_SLOTS);
		sec = mxfs_pal_alloc(sizeof(*sec));
		if (!tab || !sec) {
			rc = -ENOMEM;
			goto out;
		}
	}
	if (tab_io) {
		DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read_prio(ctx->dev,
					     ctx->base_offset, tab,
					     sizeof(*tab) * MXFS_DISKLOCK_HB_SLOTS));
		if (rc < 0)
			goto out;
	} else {
		/* one sector per lock hold, as the monitor pass reads them: the
		 * heartbeat writer waits for one read at most */
		for (slot = 0; slot < MXFS_DISKLOCK_HB_SLOTS; slot++) {
			uint64_t off = ctx->base_offset +
				       (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;

			DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read_prio(ctx->dev,
							 off, sec, sizeof(*sec)));
			if (rc < 0)
				goto out;
			memcpy(&tab[slot], sec, sizeof(*sec));
		}
	}
	rc = 0;
	for (i = 0; i < n; i++) {
		const struct mxfs_disklock_heartbeat *r;
		bool ours, same;

		if (q[i].slot < 0 || q[i].slot >= MXFS_DISKLOCK_HB_SLOTS) {
			q[i].why = "invalid";
			continue;
		}
		if (q[i].node != 0) {
			if (!inc_valid(q[i].epoch)) {
				q[i].why = "no-incarnation";
				continue;
			}
			for (slot = 0; slot < MXFS_DISKLOCK_HB_SLOTS; slot++) {
				r = &tab[slot];
				if (r->magic == MXFS_DISKLOCK_MAGIC &&
				    !hb_gen_foreign(ctx, r) &&
				    r->flags != MXFS_DISKLOCK_FLAG_EMPTY &&
				    r->node_id == q[i].node &&
				    inc_eq(r->epoch, q[i].epoch))
					break;
			}
			if (slot < MXFS_DISKLOCK_HB_SLOTS) {
				if (slot == q[i].slot &&
				    READ_ONCE(mxfs_dl_settle_obl_open) &&
				    hb_replayed_obligation_open(r)) {
					q[i].settled = true;
					q[i].why = "replayed-obligation-open";
					settled++;
					continue;
				}
				q[i].why = (slot == q[i].slot) ? "present" :
							       "present-elsewhere";
				continue;
			}
		}
		r = &tab[q[i].slot];
		ours = r->magic == MXFS_DISKLOCK_MAGIC && !hb_gen_foreign(ctx, r);
		same = ours && q[i].node != 0 && r->node_id == q[i].node &&
		       inc_eq(r->epoch, q[i].epoch);
		if (ours && r->flags == MXFS_DISKLOCK_FLAG_ACTIVE && r->node_id != 0 &&
		    inc_valid(r->epoch)) {
			q[i].tenant = r->node_id;
			q[i].tenant_epoch = r->epoch;
		}
		if (hb_zero_record(r)) {
			q[i].settled = true;
			q[i].why = "zero";
		} else if (ours && r->flags == MXFS_DISKLOCK_FLAG_EMPTY) {
			q[i].settled = true;
			q[i].why = same ? "released" : "released-by-successor";
		} else if (ours && r->flags == MXFS_DISKLOCK_FLAG_ACTIVE &&
			   q[i].node != 0 && hb_victim_adopted(r) &&
			   !(r->feat.feat_flags & MXFS_HB_FEAT_BOOTSTRAP_PENDING)) {
			q[i].settled = true;
			q[i].why = "successor-fresh-claim";
		} else if (ours && r->flags == MXFS_DISKLOCK_FLAG_ACTIVE &&
			   q[i].node != 0 && hb_feature_state(r) == MXFS_HBFEAT_OK &&
			   (r->feat.feat_flags & MXFS_HB_FEAT_BOOT_ADOPTED) &&
			   !(r->feat.feat_flags & MXFS_HB_FEAT_BOOTSTRAP_PENDING)) {
			/* the slot was adopted by a bootstrap that has completed:
			 * every earlier incarnation of it is recovered */
			q[i].settled = true;
			q[i].why = "successor-bootstrap-adopted";
		} else if (ours && r->flags == MXFS_DISKLOCK_FLAG_RECOVERY_GUARD &&
			   READ_ONCE(mxfs_dl_settle_obl_open) &&
			   hb_replayed_obligation_open(r)) {
			/* a shared bit on a slot whose incarnation is replayed
			 * with an OPEN case: settled as its exclusive holds are */
			q[i].settled = true;
			q[i].why = "replayed-obligation-open";
		} else {
			q[i].why = (r->magic != MXFS_DISKLOCK_MAGIC) ? "badmagic" :
				   hb_gen_foreign(ctx, r) ? "foreign" :
				   (r->flags == MXFS_DISKLOCK_FLAG_WITHDRAWN) ? "withdrawn" :
				   (r->flags == MXFS_DISKLOCK_FLAG_RETIRE_PENDING) ?
							"retire-pending" :
				   (r->flags == MXFS_DISKLOCK_FLAG_RECOVERY_GUARD) ?
							"recovery-descriptor" :
				   (r->flags == MXFS_DISKLOCK_FLAG_ACTIVE) ?
					(q[i].node ? "successor-unproven" : "tenant") :
				   "other";
		}
		if (q[i].settled)
			settled++;
	}
out:
	if (tab_io)
		mxfs_pal_free_io(tab);
	else
		mxfs_pal_free(tab);
	mxfs_pal_free(sec);
	return rc < 0 ? rc : settled;
}

int mxfs_disklock_lowest_live_slot(struct mxfs_disklock_ctx *ctx,
				   int skip_slot)
{
	return mxfs_disklock_lowest_live_slot_mask(ctx,
		(skip_slot >= 0 && skip_slot < MXFS_DISKLOCK_HB_SLOTS) ?
		(1ULL << skip_slot) : 0);
}

int mxfs_disklock_lowest_live_slot_mask(struct mxfs_disklock_ctx *ctx,
					uint64_t skip_mask)
{
	int slot;

	if (!ctx)
		return -1;

	for (slot = 0; slot < MXFS_DISKLOCK_HB_SLOTS; slot++) {
		if ((skip_mask >> slot) & 1ULL)
			continue;
		if (slot == ctx->local_slot)
			return slot;
		if (ctx->monitored[slot] && ctx->node_track[slot].live)
			return slot;
	}
	return -1;
}

/*
 * How many live slots sit BELOW ours — 0 means we are the lowest, i.e. the
 * node mxfs_disklock_lowest_live_slot() elects.
 *
 * The election answers "am I the one", which is all a job needs when the
 * elected node is always able to do it.  It is not enough when the job must
 * still get done if that node is gone: every other node then reads "not me"
 * and the work is simply never performed.  A RANK lets the others queue
 * behind the elected node in a fixed, collision-free order instead, each
 * waiting longer than the one below it before stepping in.
 *
 * Same liveness predicate as the election above, deliberately in the same
 * place: a rank derived from a second, drifting copy of "is that slot live"
 * would put two nodes at rank 0.
 */
int mxfs_disklock_live_slot_rank(struct mxfs_disklock_ctx *ctx)
{
	int slot, rank = 0;

	if (!ctx || ctx->local_slot < 0)
		return -1;      /* no slot claimed: we are not in the order at all */

	for (slot = 0; slot < ctx->local_slot &&
		       slot < MXFS_DISKLOCK_HB_SLOTS; slot++)
		if (ctx->monitored[slot] && ctx->node_track[slot].live)
			rank++;
	return rank;
}

/*
 * 0.75.26: retire a recovered incarnation's TRACKING with it, on the node
 * that completed the recovery.  The monitor's P163-RECOVERED path 
 * already does this for a survivor that learns of the completion by seeing
 * the zeroed sector — but the ELECTED replayer clears the pending marker
 * itself (mxfs_disklock_clear_recovery_pending) before its monitor's next
 * pass, so that path never runs for it and node_track[slot].last_epoch /
 * slot_node_id[slot] stay pinned to the dead incarnation.  The slot's next
 * claimant then reads as an epoch change of the retired victim: measured
 * s516f1 on the 2-node TCP rig (test1 always the elected node) — 'P-EVICT-
 * AUTOMON slot=1 node=<successor>' immediately followed by 'node in slot 1
 * has restarted (detected epoch change from <victim inc> to <successor
 * inc>)', a second death of a node recovered four minutes earlier
 * (NO_VICTIM_KEY, refused), the live successor's goodbye ignored as a
 * recovery-pending identity, 40 s of view skew and a REMASTER storm; in
 * s516b the same shape failed a rejoining mount outright (60 REMASTER
 * retries on the root inode, filesystem shut down).
 *
 * Same policy as the monitor path: if a successor already holds the slot,
 * it inherits the slot's membership standing (an ACTIVE record proves
 * ownership, not liveness — it enters dead-detection immediately);
 * otherwise the slot is forgotten and the auto-monitor re-baselines on
 * whoever claims it next.  Only the exact incarnation that was recovered is
 * retired; a slot already re-tracked for someone else is left alone.
 */
void mxfs_disklock_slot_tenancy_retire(struct mxfs_disklock_ctx *ctx, int slot,
				       mxfs_node_id_t node,
				       mxfs_epoch_t victim_epoch)
{
	struct mxfs_disklock_heartbeat *rhb;
	struct mxfs_disklock_node_track *nt;
	bool successor = false;
	int rc = -ENOMEM;

	if (!ctx || !ctx->dev || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS ||
	    slot == ctx->local_slot)
		return;
	nt = &ctx->node_track[slot];
	if (ctx->slot_node_id[slot] != node ||
	    (inc_valid(victim_epoch) && inc_valid(nt->last_epoch) &&
	     !inc_eq(nt->last_epoch, victim_epoch))) {
		mxfs_pal_log(MXFS_LOG_WARN,
			     "mxfs: P-SLOT-TENANCY-KEPT slot=%d node=%u inc=%llu -- "
			     "tracking names node=%u inc=%llu, not the recovered "
			     "incarnation; left alone",
			     slot, node, (unsigned long long)victim_epoch,
			     ctx->slot_node_id[slot],
			     (unsigned long long)nt->last_epoch);
		return;
	}
	rhb = mxfs_pal_alloc(sizeof(*rhb));
	if (rhb) {
		uint64_t off = ctx->base_offset +
			       (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;

		DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read_prio(ctx->dev, off,
							 rhb, sizeof(*rhb)));
		successor = rc == 0 && rhb->magic == MXFS_DISKLOCK_MAGIC &&
			    rhb->flags == MXFS_DISKLOCK_FLAG_ACTIVE &&
			    !hb_gen_foreign(ctx, rhb) && rhb->node_id != 0 &&
			    rhb->node_id != node && inc_valid(rhb->epoch);
	}
	dl_ctx_lock(ctx);
	nt->changed_samples = 0;
	nt->equal_samples   = 0;
	nt->evict_seen      = false;
	nt->seq_seen        = false;
	WRITE_ONCE(nt->beat_lb_ms, 0);  /* a new tenancy: no beat bound yet */
	if (successor) {
		nt->last_epoch     = rhb->epoch;
		nt->last_timestamp = rhb->timestamp_ms;
		nt->last_change_ms = mxfs_pal_time_ms();
		nt->live           = true;
		ctx->monitored[slot]    = true;
		ctx->slot_node_id[slot] = rhb->node_id;
	} else {
		nt->last_epoch     = 0;
		nt->last_timestamp = 0;
		nt->live           = false;
		ctx->monitored[slot]    = false;
		ctx->slot_node_id[slot] = 0;
	}
	dl_ctx_unlock(ctx);
	mxfs_pal_log(MXFS_LOG_DEBUG,
		     "mxfs: P-SLOT-TENANCY-RETIRED slot=%d node=%u inc=%llu "
		     "successor=%u/%llu -- the recovered incarnation's tracking "
		     "is retired with it; the slot's next claimant is a new "
		     "tenancy, not a restart",
		     slot, node, (unsigned long long)victim_epoch,
		     successor ? rhb->node_id : 0,
		     successor ? (unsigned long long)rhb->epoch : 0ULL);
	mxfs_pal_free(rhb);
}

void mxfs_disklock_unmonitor_node(struct mxfs_disklock_ctx *ctx,
				   mxfs_node_id_t node_id)
{
	uint32_t slot;

	for (slot = 0; slot < MXFS_DISKLOCK_HB_SLOTS; slot++) {
		if (ctx->monitored[slot] && ctx->slot_node_id[slot] == node_id) {
			ctx->monitored[slot] = false;
			ctx->slot_node_id[slot] = 0;
			memset(&ctx->node_track[slot], 0, sizeof(ctx->node_track[slot]));
			mxfs_pal_log(MXFS_LOG_DEBUG,
			    "disklock: unmonitoring node %u (slot %u)", node_id, slot);
			return;
		}
	}

	mxfs_pal_log(MXFS_LOG_WARN,
	    "mxfs: node %u was not being monitored "
	    "(may have already been removed)", node_id);
}

/*
 * Scan the 64 heartbeat slots on disk to find which slot a given
 * node_id occupies.  Returns the slot index (0-63) or -1 if not found.
 */
int mxfs_disklock_find_node_slot(struct mxfs_disklock_ctx *ctx,
				   mxfs_node_id_t node_id)
{
	struct mxfs_disklock_heartbeat *hb;
	uint32_t slot;
	int found = -1;

	if (!ctx || !ctx->dev)
		return -1;

	/*
	 * Check in-memory mapping first (populated by monitor_node / the
	 * auto-monitor).  D2: do NOT gate on
	 * monitored[] — fire_dead clears it right before invoking expire_cb,
	 * and the expire path needs this lookup to mark recovery pending.
	 * slot_node_id[] persists (cleared only by unmonitor_node on a clean
	 * leave), and a node→slot binding never changes within a generation.
	 */
	for (slot = 0; slot < MXFS_DISKLOCK_HB_SLOTS; slot++) {
		if (ctx->slot_node_id[slot] == node_id)
			return (int)slot;
	}

	/* Fall back to disk scan */
	hb = mxfs_pal_alloc(sizeof(*hb));
	if (!hb)
		return -1;

	for (slot = 0; slot < MXFS_DISKLOCK_HB_SLOTS; slot++) {
		uint64_t off = ctx->base_offset +
			       (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;
		int rc = mxfs_pal_bdev_read(ctx->dev, off, hb, sizeof(*hb));
		if (rc < 0)
			continue;
		/* D2: a WITHDRAWN stamp still names its slot — the expire
		 * path must resolve it to mark recovery pending.
		 *
		 * so does a RECOVERY_GUARD whose descriptor names this
		 * victim.  Without that arm a peer that never witnessed the death
		 * resolves slot = -1 and falls into v5_lease_expire_cb's "owns no
		 * heartbeat slot, so owns no journal slice — purge immediately" arm,
		 * which would purge the in-memory grants of a node whose slice is
		 * mid-recovery.  The in-memory slot_node_id[] fast path above masks
		 * this for peers that DID see the death, which is why the disk-scan
		 * arm is the one that has to be right. */
		if (hb->magic == MXFS_DISKLOCK_MAGIC &&
		    (((hb->flags == MXFS_DISKLOCK_FLAG_ACTIVE ||
		       hb->flags == MXFS_DISKLOCK_FLAG_WITHDRAWN) &&
			  hb->node_id == node_id) ||
			 recov_desc_names_node(hb, node_id))) {
			found = (int)slot;
			break;
		}
	}

	mxfs_pal_free(hb);
	return found;
}

/*
 * ASYMMETRIC MDS: resolve which node_id currently occupies a given
 * heartbeat slot (0-63).  Checks the in-memory map first, then reads the slot
 * on disk.  Returns the node_id or 0 if the slot is empty/unreadable.  Used by
 * clients to address the metadata-server node (static v1: MDS = slot 0).
 */
mxfs_node_id_t mxfs_disklock_get_slot_node_id(struct mxfs_disklock_ctx *ctx,
					      int slot)
{
	struct mxfs_disklock_heartbeat *hb;
	mxfs_node_id_t node_id = 0;
	uint64_t off;
	int rc;

	if (!ctx || !ctx->dev || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS)
		return 0;

	if (ctx->slot_node_id[slot])
		return ctx->slot_node_id[slot];

	hb = mxfs_pal_alloc(sizeof(*hb));
	if (!hb)
		return 0;
	off = ctx->base_offset + (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;
	rc = mxfs_pal_bdev_read(ctx->dev, off, hb, sizeof(*hb));
	if (rc >= 0 && hb->magic == MXFS_DISKLOCK_MAGIC &&
	    hb->flags == MXFS_DISKLOCK_FLAG_ACTIVE &&
	    !hb_gen_foreign(ctx, hb))
		node_id = hb->node_id;
	mxfs_pal_free(hb);
	return node_id;
}

/*
 * Claim a unique heartbeat slot (0-63).  Scans all slots; prefers
 * re-claiming our own node_id from a previous mount, otherwise takes
 * the first empty slot.  Returns the slot index or negative errno.
 */
/*
 * (PROVEN BY INSTRUMENT): the slot claim was a non-atomic
 * read-scan + plain FUA write.  Two nodes mounting concurrently (the
 * 4-node criterion harness mounts in parallel) both scanned, both saw
 * the same slot free, both wrote their heartbeat ~0.5s apart — test3
 * and test4 each booted with node_slot=1 / node_bit=2 (MDS-IDENTITY
 * logs), so each saw the OTHER's CAW lock-slot holder bits as its own
 * ("already-held", P15-INSTR slot=50299 h_ex=2).  Result: ZERO mutual
 * exclusion between the two nodes — concurrent EX on the same AG,
 * double inode allocation ("Allocated a known in-use inode"), missing
 * BASTs, stale dinode reloads, FS shutdown (strong_consistency FAIL).
 *
 * Fix: claim the slot with SCSI COMPARE-AND-WRITE from the observed
 * sector image, exactly like the CAW lock slots.  A concurrent claimer
 * miscompares (-EAGAIN), rescans, and takes the next free slot.  Slot
 * uniqueness (invariant: disklock slot 0..63 unique per live node) is
 * then guaranteed by the device's atomic CAW, not by timing luck.
 */
#define MXFS_DISKLOCK_CLAIM_RETRIES 16

/*
 * D-LOG-SLICE-SHARED-MULTIWRITER (ruling, claim-time layer): the
 * exclusive bound on slot numbers a CLAIM may scan.  A slot's journal slice
 * is the identically numbered slice, so a volume formatted with N slices
 * supports at most N members — claiming slot >= N would admit a node with
 * no journal.  Monitor/purge/fence scans deliberately do NOT use this
 * bound: legacy out-of-range occupants must still be seen, declared dead,
 * and fenced.
 */
static uint32_t hb_claim_slot_bound(const struct mxfs_disklock_ctx *ctx)
{
	if (ctx->slot_limit && ctx->slot_limit < MXFS_DISKLOCK_HB_SLOTS)
		return ctx->slot_limit;
	return MXFS_DISKLOCK_HB_SLOTS;
}

/*
 * D-QUARANTINED-SLOT-EXHAUSTS-CLUSTER-ADMISSION-376, design-consult ruling
 * item 1 ("correct the ENOSPC diagnostic; count and report guards").
 *
 * The old message said the cluster was FULL and told the operator to
 * "reformat with more slices (mkfs_mxfs -n)".  Both halves can be wrong and
 * the advice can be actively destructive:
 *
 *   - a slot occupied by a RECOVERY_GUARD is NOT a member.  It is a durable
 *     terminal-refusal verdict awaiting operator repair, and it is the only
 *     copy of that verdict.  Reformatting destroys the very evidence the
 *     quarantine exists to preserve.
 *   - a WITHDRAWN slot is a dirty journal slice awaiting fence+replay, i.e. a
 *     transient state the monitor is already working on — retrying the mount
 *     is the correct response, not reformatting.
 *   - at the maximum supported cluster size the advice is UNFOLLOWABLE:
 *     mkfs_mxfs refuses -n > 32, so a 32-slice volume has no larger format.
 *
 * So classify the table and say what is actually there.  Diagnostic only —
 * this changes no claim decision.  Out-of-range occupants (slot >= slot_max
 * on a volume with fewer slices than MXFS_DISKLOCK_HB_SLOTS) are counted and
 * reported separately: they are a format/protocol violation in their own
 * right and must never be mistaken for admissible members.
 */
static void hb_report_claim_exhausted(struct mxfs_disklock_ctx *ctx,
				      uint32_t slot_max)
{
	struct mxfs_disklock_heartbeat *rec;
	uint32_t slot;
	uint32_t n_active = 0, n_guard = 0, n_withdrawn = 0;
	uint32_t n_other = 0, n_unread = 0, n_outofrange = 0;
	uint32_t n_recovering = 0, n_sweepguard = 0, n_bucketguard_hi = 0;
	int first_guard = -1;
	mxfs_node_id_t first_guard_node = 0;

	rec = mxfs_pal_alloc(sizeof(*rec));
	if (!rec) {
		mxfs_pal_log(MXFS_LOG_ERR,
			     "disklock: no free heartbeat slot in 0..%u (no memory to "
			     "classify the table)", slot_max - 1);
		return;
	}

	for (slot = 0; slot < MXFS_DISKLOCK_HB_SLOTS; slot++) {
		uint64_t off = ctx->base_offset +
			       (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;
		bool occupied;

		if (mxfs_pal_bdev_read(ctx->dev, off, rec, sizeof(*rec)) < 0) {
			if (slot < slot_max)
				n_unread++;
			continue;
		}
		occupied = (rec->magic == MXFS_DISKLOCK_MAGIC) &&
			   !hb_gen_foreign(ctx, rec);

		if (slot >= slot_max) {
			/* beyond the volume's slice count, exactly ONE kind of
			 * record is legitimate — the unclaimed-bucket sweep's transient
			 * RECOVERY_GUARD.  mxfs_unclaimed_bucket_scan() iterates
			 * b < XFS_AGI_UNLINKED_BUCKETS (64) and uses the bucket index AS
			 * the disklock slot index, so on an N-slice volume buckets
			 * N..63 are always unclaimed and their sweeps guard slots N..63
			 * by design.  A MEMBER-shaped record up here (ACTIVE or
			 * WITHDRAWN) is a different matter: this volume has no journal
			 * slice for it, so it is a format/protocol violation. */
			if (occupied &&
			    rec->flags == MXFS_DISKLOCK_FLAG_RECOVERY_GUARD &&
			    !recov_desc_present(rec))
				n_bucketguard_hi++;
			else if (occupied && rec->flags != 0)
				n_outofrange++;
			continue;
		}
		if (!occupied)
			continue;
		switch (rec->flags) {
		case MXFS_DISKLOCK_FLAG_ACTIVE:
			n_active++;
			break;
		case MXFS_DISKLOCK_FLAG_RECOVERY_GUARD: {
			/* a RECOVERY_GUARD is TWO different things and the
			 * difference decides what the operator must do.
			 *   - with a valid QUARANTINED descriptor: a terminal verdict.
			 *     Permanent until an operator accepts the loss.
			 *   - with no descriptor at all: the unclaimed-bucket sweep's
			 *     transient working guard (mxfs_unclaimed_bucket_scan takes
			 *     one on any unclaimed slot < 64 to sweep that AGI bucket).
			 *     It clears itself; reporting it as a quarantine would send
			 *     the operator hunting a verdict that does not exist.
			 * recov_desc_present() requires MXFS_RECOV_DESC_MAGIC in the
			 * body, which a sweep guard never writes. */
			const struct mxfs_recov_desc *d = recov_desc_of(rec);

			if (d && (d->flags & MXFS_RECOV_F_QUARANTINED)) {
				n_guard++;
				if (first_guard < 0) {
					first_guard = (int)slot;
					first_guard_node = rec->node_id;
				}
			} else if (d) {
				n_recovering++;
			} else {
				n_sweepguard++;
			}
			break;
		}
		case MXFS_DISKLOCK_FLAG_WITHDRAWN:
		case MXFS_DISKLOCK_FLAG_RETIRE_PENDING:     /* */
			n_withdrawn++;
			break;
		default:
			n_other++;
			break;
		}
	}
	mxfs_pal_free(rec);

	mxfs_pal_log(MXFS_LOG_ERR,
		     "P300-CLAIM-EXHAUSTED no free heartbeat slot in 0..%u -- "
		     "this volume has %u log slices, and a slot beyond them would "
		     "have no journal.  Table: %u live member(s), %u quarantined "
		     "recovery verdict(s), %u withdrawn slice(s) awaiting replay, "
		     "%u recovery lease(s) in progress, %u bucket-sweep guard(s), "
		     "%u other, %u unreadable (plus %u bucket-sweep guard(s) above "
		     "the slice count, which are normal).",
		     slot_max - 1, slot_max, n_active, n_guard, n_withdrawn,
		     n_recovering, n_sweepguard, n_other, n_unread,
		     n_bucketguard_hi);
	if (n_outofrange)
		mxfs_pal_log(MXFS_LOG_ERR,
			     "P300-CLAIM-OUTOFRANGE %u occupied slot(s) at or "
			     "above %u -- a FORMAT/PROTOCOL VIOLATION: this volume has "
			     "no journal slice for them.  They are not members and were "
			     "not counted as admissible.",
			     n_outofrange, slot_max);

	if (n_guard)
		mxfs_pal_log(MXFS_LOG_ERR,
			     "P300-CLAIM-QUARANTINE %u slot(s) hold a TERMINAL "
			     "REFUSAL VERDICT awaiting operator repair (first: slot %d, "
			     "victim node %u).  Those slices are unreplayable, so this "
			     "volume's usable member count is %u, not %u.  Do NOT "
			     "reformat: mkfs_mxfs -f destroys the verdict, and at 32 "
			     "slices there is no larger format (mkfs_mxfs refuses "
			     "-n > 32).  Read the verdict at "
			     "/sys/kernel/debug/mxfs/<dev>/recovery_blocked on a mounted "
			     "node, or offline with: chk_mxfs --show-quarantine <dev>",
			     n_guard, first_guard, (unsigned)first_guard_node,
			     slot_max - n_guard, slot_max);
	else if (n_withdrawn || n_recovering || n_sweepguard)
		mxfs_pal_log(MXFS_LOG_ERR,
			     "P300-CLAIM-WITHDRAWN %u slot(s) hold a dirty WITHDRAWN "
			     "slice awaiting fence+replay, %u hold a recovery lease in "
			     "progress, %u hold a transient bucket-sweep guard.  A LIVE "
			     "PEER resolves them (it PREEMPT AND ABORTs the departed "
			     "incarnation's retained PR key, then replays): retry the "
			     "mount from a mounted peer's cluster rather than "
			     "reformatting.  With NO other node mounted this state is "
			     "NOT transient: a same-host successor cannot fence its "
			     "predecessor; if no other initiator can write this LUN, "
			     "set single_node_exclusive=1 and retry (fence kind 17), "
			     "otherwise mount a second node first.  See D-379/D-0355.",
			     n_withdrawn, n_recovering, n_sweepguard);
	else
		mxfs_pal_log(MXFS_LOG_ERR,
			     "P300-CLAIM-FULL every slice is held by a live "
			     "member.  The cluster is genuinely at capacity; admitting "
			     "more nodes needs a volume formatted with more slices "
			     "(mkfs_mxfs -n, max 32).");
}

/*
 * Verified non-CAW slot claim — fallback for targets that REJECT the SCSI
 * COMPARE AND WRITE used by the primary claim (this SCST LUN answers opcode
 * 0x89 with ILLEGAL REQUEST / INVALID FIELD IN CDB, sense 0x5/0x24, so the
 * CAW claim returns -EIO and every node would otherwise default to slot 0 ->
 * one shared preferred AG -> concurrent same-AG inode alloc/free corrupts the
 * inobt -> FS shutdown).
 *
 * Unlike the racy earlier plain-write claim (read-scan + blind FUA write,
 * no confirmation — two parallel mounts both took the same slot), this path
 * FUA-WRITES then FUA-READS-BACK and only accepts the slot if our own
 * node_id AND our unique timestamp survived.  A racing claimer that wrote the
 * same slot later wins the read-back; the earlier writer's read-back
 * mismatches and it advances to the next free slot.  The harness also mounts
 * nodes sequentially, so the common path is uncontended.
 */
static int mxfs_disklock_claim_slot_noncaw(struct mxfs_disklock_ctx *ctx)
{
	struct mxfs_disklock_heartbeat *hb;
	struct mxfs_disklock_heartbeat *rec;
	uint32_t slot;
	uint32_t slot_max = hb_claim_slot_bound(ctx);
	int attempt;
	int rc = -ENOSPC;

	hb = mxfs_pal_alloc(sizeof(*hb));
	rec = mxfs_pal_alloc(sizeof(*rec));
	if (!hb || !rec) {
		mxfs_pal_free(hb);
		mxfs_pal_free(rec);
		return -ENOMEM;
	}

	dl_ctx_lock(ctx);

	for (attempt = 0; attempt < MXFS_DISKLOCK_CLAIM_RETRIES; attempt++) {
		int found_slot = -1;
		bool fresh_claim = false;   /* pass-2 = adopted slice */

		/* Pass 1: re-claim our own prior-mount slot (FUA reads). */
		for (slot = 0; slot < slot_max; slot++) {
			uint64_t off = ctx->base_offset +
				       (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;
			rc = mxfs_pal_bdev_read_prio(ctx->dev, off, rec, sizeof(*rec));
			if (rc < 0)
				continue;
			if (rec->magic == MXFS_DISKLOCK_MAGIC &&
			    rec->flags == MXFS_DISKLOCK_FLAG_ACTIVE &&
			    rec->node_id == ctx->local_node &&
			    !hb_gen_foreign(ctx, rec)) {
				found_slot = (int)slot;
				break;
			}
		}

		/* Pass 2: first free / foreign-generation slot (FUA reads). */
		if (found_slot < 0) {
			fresh_claim = true;
			for (slot = 0; slot < slot_max; slot++) {
				uint64_t off = ctx->base_offset +
					       (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;
				rc = mxfs_pal_bdev_read_prio(ctx->dev, off, rec, sizeof(*rec));
				if (rc < 0)
					continue;
				/* never claim a guarded slot (see CAW pass 2). */
				if (rec->magic == MXFS_DISKLOCK_MAGIC &&
				    !hb_gen_foreign(ctx, rec) &&
				    rec->flags == MXFS_DISKLOCK_FLAG_RECOVERY_GUARD)
					continue;
				/* never claim an own-generation WITHDRAWN slot
				 * either.  A WITHDRAWN record is a dirty journal slice whose
				 * owner declared voluntary death — the slice awaits
				 * fence+replay, and claiming it as fresh/ADOPTED silently
				 * discards the committed-but-undestaged transactions it
				 * protects.  The monitor's WITHDRAWN arm recovers it. */
				if (rec->magic == MXFS_DISKLOCK_MAGIC &&
				    !hb_gen_foreign(ctx, rec) &&
				    rec->flags == MXFS_DISKLOCK_FLAG_WITHDRAWN) {
					mxfs_pal_log(MXFS_LOG_WARN,
					    "mxfs: P274-CLAIM-WITHDRAWN-SKIP slot=%u node=%u -- "
					    "dirty withdrawn slice awaits recovery; claiming a "
					    "different slot",
					    slot, rec->node_id);
					continue;
				}
				/* a RETIRE_PENDING release is consumable only once
				 * its PR key is proven absent — the monitor settles it. */
				if (hb_retire_pending(ctx, rec)) {
					mxfs_pal_log(MXFS_LOG_DEBUG,
					    "mxfs: P274-CLAIM-RETIRE-PENDING-SKIP slot=%u node=%u "
					    "-- released slot awaits PR-key retirement proof; "
					    "claiming a different slot",
					    slot, rec->node_id);
					continue;
				}
				if (rec->magic != MXFS_DISKLOCK_MAGIC ||
				    rec->flags != MXFS_DISKLOCK_FLAG_ACTIVE ||
				    hb_gen_foreign(ctx, rec)) {
					found_slot = (int)slot;
					break;
				}
			}
		}

		if (found_slot < 0) {
			rc = -ENOSPC;
			break;
		}

		/* Write our record with a unique timestamp, then verify. */
		hb_prov_derive(ctx, rec, fresh_claim);          /* #92 */
		memset(hb, 0, sizeof(*hb));
		hb->magic = MXFS_DISKLOCK_MAGIC;
		hb->flags = MXFS_DISKLOCK_FLAG_ACTIVE;
		hb->node_id = ctx->local_node;
		hb->fs_gen = ctx->fs_gen;
		hb->timestamp_ms = mxfs_pal_time_ms();
		hb->epoch = ctx->epoch;
		ctx->claim_fresh = fresh_claim; /* before the first record */
		hb_feature_fill(ctx, hb);       /* C7 */
		hb->prov = ctx->own_prov;       /* #92 */
		hb_ident_fill(ctx, hb, (uint32_t)found_slot);   /* */

		{
			uint64_t off = ctx->base_offset +
				       (uint64_t)found_slot * MXFS_DISKLOCK_RECORD_SIZE;
			rc = write_sector_fua(ctx, off, hb);
			if (rc < 0)
				continue;            /* write error — rescan & retry */

			/* Settle, then FUA read-back confirm.  node_id + timestamp must
			 * both match (a racing peer that overwrote us later changes both). */
			mxfs_pal_sleep_ms(30);
			rc = mxfs_pal_bdev_read_prio(ctx->dev, off, rec, sizeof(*rec));
			if (rc == 0 &&
			    rec->magic == MXFS_DISKLOCK_MAGIC &&
			    rec->node_id == ctx->local_node &&
			    rec->timestamp_ms == hb->timestamp_ms) {
				ctx->local_slot = found_slot;
				ctx->slice_adopted = fresh_claim;
				/* read-back-verified image is the CAS compare source.
				 * Use `rec` (what the platter actually holds), not `hb`. */
				ctx->hb_img = *rec;
				ctx->hb_img_valid = true;
				dl_ctx_unlock(ctx);
				mxfs_pal_free(hb);
				mxfs_pal_free(rec);
				mxfs_pal_log(MXFS_LOG_WARN,
					     "disklock: claimed heartbeat slot %d for node %u "
					     "(non-CAW verified, attempt %d, %s)",
					     found_slot, ctx->local_node, attempt,
					     fresh_claim ? "fresh claim -- slice ADOPTED" :
							   "own-stamp reclaim");
				return found_slot;
			}
			/* Lost the race for this slot — rescan (it now reads as a peer's). */
		}
	}

	dl_ctx_unlock(ctx);
	mxfs_pal_free(hb);
	mxfs_pal_free(rec);
	mxfs_pal_log(MXFS_LOG_ERR,
		     "disklock: non-CAW claim failed: %d", rc);
	/* item 1: the same honest table classification on this path. */
	if (rc == -ENOSPC)
		hb_report_claim_exhausted(ctx, slot_max);
	return rc < 0 ? rc : -ENOSPC;
}

/*
 * (D-0523): the claim WAIT.  See MXFS_DISKLOCK_CLAIM_WAIT_MS in
 * disklock.h for the ruling and the measured budget.
 *
 * Called with ctx->lock held after a full pass-2 scan found no claimable
 * slot.  Re-reads and classifies the whole table (an exact re-read after
 * every sleep — never a decision carried across a sleep), then:
 *   permanent           -> today's P300-CLAIM-* diagnostics, -ENOSPC
 *                          (QUARANTINED verdict, out-of-range member,
 *                          unreadable/other record, genuinely full, the
 *                          operator's single_node_exclusive assertion);
 *   no live OTHER member -> before the wait began: today's -ENOSPC (a
 *                          same-host successor cannot fence; P300-CLAIM-
 *                          WITHDRAWN says so); during the wait: every peer
 *                          fell silent — P300-CLAIM-WAIT-PEERS-LOST,
 *                          -ERESTART (v5_mount re-runs the whole-cluster
 *                          bootstrap in this mount, bounded by
 *                          MXFS_V5_CLAIM_BOOTSTRAP_RESTARTS; a second loss
 *                          fails the mount truthfully);
 *   waitable            -> start the ONE absolute deadline on the first
 *                          call, sleep one scan interval with the lock
 *                          dropped, return 0 = rescan (the caller's pass 1 /
 *                          pass 2 run again and claim by exact-image CAW);
 *   deadline            -> P300-CLAIM-WAIT-GAVE-UP, -ETIMEDOUT (transient —
 *                          never -ENOSPC, which reads as permanent).
 * Liveness is CHANGE: an ACTIVE peer counts as live while its stamp moved
 * within the monitor's dead window (dead_threshold x HB interval); on the
 * first scan every ACTIVE record is provisionally live and must re-stamp
 * within that window.  A sweep guard that stops re-stamping is reported
 * once (P300-CLAIM-WAIT-FROZEN-GUARD) and left to the live sweeper's
 * guard_slot reclaim — never reclassified here.  WITHDRAWN and
 * RETIRE_PENDING records stay byte-identical while a peer works on them, so
 * their progress is only the deadline (ruling: no change-as-progress for
 * them).  The wait consumes none of the MXFS_DISKLOCK_CLAIM_RETRIES, which
 * remain for CAW races on a FOUND slot.
 */
struct hb_claim_wait {
	bool     active;
	uint64_t start_ms;
	uint64_t deadline_ms;
	uint32_t laps;
	uint64_t stamp[MXFS_DISKLOCK_HB_SLOTS];
	uint64_t changed_ms[MXFS_DISKLOCK_HB_SLOTS];
	uint8_t  frozen_reported[MXFS_DISKLOCK_HB_SLOTS];
};

static int hb_claim_wait(struct mxfs_disklock_ctx *ctx, uint32_t slot_max,
			 struct hb_claim_wait *w)
{
	struct mxfs_disklock_heartbeat *rec;
	uint32_t slot;
	uint32_t n_active = 0, n_live = 0, n_guard = 0, n_withdrawn = 0;
	uint32_t n_retire = 0, n_recovering = 0, n_sweep = 0, n_other = 0;
	uint32_t n_unread = 0, n_outofrange = 0, waitable;
	uint64_t now = mxfs_pal_time_ms();
	uint64_t dead_ms = (uint64_t)ctx->dead_threshold *
			   MXFS_DISKLOCK_HB_INTERVAL_MS;
	bool first = !w->active;

	rec = mxfs_pal_alloc(sizeof(*rec));
	if (!rec)
		return -ENOMEM;
	for (slot = 0; slot < MXFS_DISKLOCK_HB_SLOTS; slot++) {
		uint64_t off = ctx->base_offset +
			       (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;
		bool occupied;

		if (mxfs_pal_bdev_read(ctx->dev, off, rec, sizeof(*rec)) < 0) {
			if (slot < slot_max)
				n_unread++;
			continue;
		}
		occupied = (rec->magic == MXFS_DISKLOCK_MAGIC) &&
			   !hb_gen_foreign(ctx, rec);
		if (slot >= slot_max) {
			/* only the sweep's transient guard is legitimate up here */
			if (occupied && rec->flags != 0 &&
			    !(rec->flags == MXFS_DISKLOCK_FLAG_RECOVERY_GUARD &&
			      !recov_desc_present(rec)))
				n_outofrange++;
			continue;
		}
		if (!occupied)
			continue;
		switch (rec->flags) {
		case MXFS_DISKLOCK_FLAG_ACTIVE:
			n_active++;
			if (rec->node_id == ctx->local_node)
				break;          /* ours would have been reclaimed by pass 1 */
			if (first || w->stamp[slot] != rec->timestamp_ms) {
				w->stamp[slot] = rec->timestamp_ms;
				w->changed_ms[slot] = now;
			}
			if (now - w->changed_ms[slot] <= dead_ms)
				n_live++;
			break;
		case MXFS_DISKLOCK_FLAG_RECOVERY_GUARD: {
			const struct mxfs_recov_desc *d = recov_desc_of(rec);

			if (d && (d->flags & MXFS_RECOV_F_QUARANTINED)) {
				n_guard++;
			} else if (d) {
				n_recovering++;
			} else {
				n_sweep++;
				if (first || w->stamp[slot] != rec->timestamp_ms) {
					w->stamp[slot] = rec->timestamp_ms;
					w->changed_ms[slot] = now;
				} else if (now - w->changed_ms[slot] >
					   3 * MXFS_DISKLOCK_GUARD_REFRESH_MS &&
					   !w->frozen_reported[slot]) {
					w->frozen_reported[slot] = 1;
					mxfs_pal_log(MXFS_LOG_DEBUG,
						     "disklock: P300-CLAIM-WAIT-FROZEN-GUARD "
						     "slot=%u holder=%u age_ms=%llu -- the "
						     "bucket-sweep guard stopped re-stamping; "
						     "a live sweeper reclaims it (hb_guard_"
						     "abandoned); still waiting on the deadline",
						     slot, rec->node_id,
						     (unsigned long long)(now - w->changed_ms[slot]));
				}
			}
			break;
		}
		case MXFS_DISKLOCK_FLAG_WITHDRAWN:
			n_withdrawn++;
			break;
		case MXFS_DISKLOCK_FLAG_RETIRE_PENDING:
			n_retire++;
			break;
		default:
			n_other++;
			break;
		}
	}
	mxfs_pal_free(rec);

	waitable = n_sweep + n_recovering + n_withdrawn + n_retire;
	if (n_guard || n_outofrange || n_other || n_unread || !waitable ||
	    ctx->snlocal) {
		if (w->active)
			mxfs_pal_log(MXFS_LOG_ERR,
				     "disklock: P300-CLAIM-WAIT-PERMANENT after %llu ms "
				     "(laps=%u): quarantined=%u outofrange=%u other=%u "
				     "unreadable=%u waitable=%u snlocal=%d -- the table "
				     "became permanently unclaimable while waiting",
				     (unsigned long long)(now - w->start_ms), w->laps,
				     n_guard, n_outofrange, n_other, n_unread, waitable,
				     ctx->snlocal ? 1 : 0);
		hb_report_claim_exhausted(ctx, slot_max);
		return -ENOSPC;
	}
	if (!n_live) {
		if (first) {
			hb_report_claim_exhausted(ctx, slot_max);
			return -ENOSPC;
		}
		mxfs_pal_log(MXFS_LOG_ERR,
			     "disklock: P300-CLAIM-WAIT-PEERS-LOST after %llu ms "
			     "(laps=%u): %u ACTIVE record(s), none re-stamped within "
			     "the %llu ms dead window -- no live peer can resolve the "
			     "%u transient record(s); the mount re-runs the "
			     "whole-cluster bootstrap (P300-CLAIM-WAIT-RESTART-BOOTSTRAP)",
			     (unsigned long long)(now - w->start_ms), w->laps,
			     n_active, (unsigned long long)dead_ms, waitable);
		return -ERESTART;
	}
	if (first) {
		w->active = true;
		w->start_ms = now;
		w->deadline_ms = now + MXFS_DISKLOCK_CLAIM_WAIT_MS;
		mxfs_pal_log(MXFS_LOG_WARN,
			     "disklock: P300-CLAIM-WAIT-START no free heartbeat slot "
			     "in 0..%u: %u live member(s), %u bucket-sweep guard(s), "
			     "%u recovery lease(s), %u withdrawn slice(s), %u "
			     "retire-pending record(s) -- all transient and resolved "
			     "by a live peer; waiting up to %u ms (scan every %u ms) "
			     "instead of failing -28 (D-0523)",
			     slot_max - 1, n_active, n_sweep, n_recovering,
			     n_withdrawn, n_retire, MXFS_DISKLOCK_CLAIM_WAIT_MS,
			     MXFS_DISKLOCK_CLAIM_SCAN_MS);
	} else if (now >= w->deadline_ms) {
		mxfs_pal_log(MXFS_LOG_ERR,
			     "disklock: P300-CLAIM-WAIT-GAVE-UP after %llu ms "
			     "(laps=%u): still %u live member(s), %u sweep guard(s), "
			     "%u lease(s), %u withdrawn, %u retire-pending -- the "
			     "transient occupants outlived the measured budget "
			     "(%u ms); failing this mount attempt -110 (transient: "
			     "retry the mount; the peers' recovery is stalled -- see "
			     "their P163/P236/P305 lines)",
			     (unsigned long long)(now - w->start_ms), w->laps,
			     n_active, n_sweep, n_recovering, n_withdrawn, n_retire,
			     MXFS_DISKLOCK_CLAIM_WAIT_MS);
		return -ETIMEDOUT;
	} else if ((w->laps % 5) == 0) {
		mxfs_pal_log(MXFS_LOG_WARN,
			     "disklock: P300-CLAIM-WAIT-SCAN %llu ms (laps=%u): live=%u "
			     "sweep=%u lease=%u withdrawn=%u retire_pending=%u",
			     (unsigned long long)(now - w->start_ms), w->laps,
			     n_live, n_sweep, n_recovering, n_withdrawn, n_retire);
	}
	w->laps++;
	dl_ctx_unlock(ctx);
	mxfs_pal_sleep_ms_interruptible(MXFS_DISKLOCK_CLAIM_SCAN_MS);
	dl_ctx_lock(ctx);
	return 0;
}

/*
 * A CLAIM WHOSE ANSWER IS AN OUTCOME UNKNOWN
 * (D-DISKLOCK-CLAIM-LOST-ANSWER-TAKEN-AS-OWN-STAMP-RECLAIM).
 *
 * A claim's COMPARE AND WRITE can land and still answer an error: a transport
 * error after the target executed it, or a GOOD with a residual
 * (caw_resid_check).  The claim took any answer but success and a miscompare
 * as "did not land" and went to the non-CAW claim, whose first pass re-claims
 * a slot holding this node's id.  A node id is drawn at every mount, so that
 * pass meets exactly the record this mount's own swap just wrote, and takes it
 * as an own-stamp reclaim: slice_adopted false, the slot's slice mounted as
 * this node's own log and replayed in full, where a fresh claim's adopted slice
 * keeps the prior owner's image records from being applied again.  The bootstrap
 * adoption's claim read every error as "nothing adopted" the same way.
 *
 * claim_unknown_resolve=1 (default): such an answer reads the slot back.  This
 * claim's own record there means it landed (success, the claim's kind kept); the
 * compare image means it did not (the error stands: the non-CAW claim cannot
 * meet a record of ours); anything else means another writer changed the slot
 * (a rescan, as a miscompare).  A slot that cannot be read leaves the outcome
 * unknown, and the claim fails closed rather than go on to a claim that could
 * meet its own record.  0 = the error kept as before (the control); the read
 * and the line happen in both, so a lap sees what the control did with it.
 */
static int mxfs_claim_unknown_resolve = 1;
module_param_named(claim_unknown_resolve, mxfs_claim_unknown_resolve, int, 0644);
MODULE_PARM_DESC(claim_unknown_resolve,
		 "1 (default): a heartbeat-slot claim whose COMPARE AND WRITE answers "
		 "an outcome unknown reads the slot back and decides from it (landed, "
		 "not landed, changed); 0: the error kept as before (the control)");

/* Returns 0 (landed), -EAGAIN (changed: rescan), the claim's own rc (not
 * landed), or -EIO with *unknown set (unread: fail closed, no fallback). */
static int hb_claim_outcome(struct mxfs_disklock_ctx *ctx, const char *what,
			    uint64_t off,
			    const struct mxfs_disklock_heartbeat *expected,
			    const struct mxfs_disklock_heartbeat *want,
			    int slot, int rc, bool *unknown)
{
	struct mxfs_disklock_heartbeat *now = mxfs_pal_alloc(sizeof(*now));
	int resolve = READ_ONCE(mxfs_claim_unknown_resolve);
	int rrc = -ENOMEM, out;
	const char *verdict;

	*unknown = false;
	if (now)
		rrc = mxfs_pal_bdev_read_prio(ctx->dev, off, now, sizeof(*now));
	if (rrc < 0) {
		verdict = "unread: the outcome stays unknown";
		out = -EIO;
		*unknown = resolve;
	} else if (memcmp(now, want, sizeof(*now)) == 0) {
		verdict = "landed: this claim's own record is in the slot";
		out = 0;
	} else if (memcmp(now, expected, sizeof(*now)) == 0) {
		verdict = "not landed: the slot holds the image the claim compared";
		out = rc;
	} else {
		verdict = "changed: another writer wrote the slot";
		out = -EAGAIN;
	}
	mxfs_pal_log(MXFS_LOG_WARN,
		     "disklock: P-CLAIM-UNKNOWN %s slot=%d rc=%d reread=%d resolve=%d -- "
		     "the claim's COMPARE AND WRITE answered an outcome unknown; %s%s",
		     what, slot, rc, rrc, resolve, verdict,
		     resolve ? "" : " (claim_unknown_resolve=0, the control: the "
				    "error kept as before)");
	mxfs_pal_free(now);
	return resolve ? out : rc;
}

/* TEST ONLY: dbg_claim_answer_lost=N -- the next N heartbeat-slot claims
 * (and bootstrap adoptions) whose COMPARE AND WRITE landed report an I/O
 * error instead, a lost answer, so a lap can drive the claim's outcome-unknown
 * handling at mount (set it at module load: the first claim is the prep
 * mount's).  The count left reads back.  Never enable it in production. */
static int mxfs_dbg_claim_answer_lost;
module_param_named(dbg_claim_answer_lost, mxfs_dbg_claim_answer_lost, int, 0644);
MODULE_PARM_DESC(dbg_claim_answer_lost,
		 "TEST ONLY: the next N heartbeat-slot claims whose COMPARE AND "
		 "WRITE landed report an I/O error (a lost answer); reads back the "
		 "count left. Never enable in production.");

static int hb_dbg_claim_answer_lost(const char *what, int slot, int rc)
{
	if (rc != 0 || READ_ONCE(mxfs_dbg_claim_answer_lost) <= 0)
		return rc;
	WRITE_ONCE(mxfs_dbg_claim_answer_lost,
		   READ_ONCE(mxfs_dbg_claim_answer_lost) - 1);
	mxfs_pal_log(MXFS_LOG_WARN,
		     "disklock: P-DBG-CLAIM-ANSWER-LOST %s slot=%d left=%d -- TEST ONLY: "
		     "this claim's COMPARE AND WRITE landed and its answer is reported "
		     "lost", what, slot, READ_ONCE(mxfs_dbg_claim_answer_lost));
	return -EIO;
}

/* an answer that left the swap's outcome unknown: not success, not a
 * miscompare, not a refusal the target made before executing */
static bool hb_caw_rc_unknown(int rc)
{
	return rc != 0 && rc != -EAGAIN && rc != -EOPNOTSUPP && rc != -EBADE &&
	       rc != -EINVAL && rc != -ENOMEM;
}

int mxfs_disklock_claim_slot(struct mxfs_disklock_ctx *ctx)
{
	struct mxfs_disklock_heartbeat *hb;
	struct mxfs_disklock_heartbeat *expected;
	struct hb_claim_wait *cw;
	uint32_t slot;
	uint32_t slot_max;
	int attempt;
	int rc = -ENOSPC;
	bool claim_unknown = false;

	if (!ctx || !ctx->dev)
		return -EINVAL;
	slot_max = hb_claim_slot_bound(ctx);

	/*
	 * A claim establishes a NEW published tenancy, so it draws a NEW
	 * incarnation: losing a slot TERMINATES an incarnation, and that value
	 * may never establish a later tenancy.  Drawing here also covers the
	 * non-CAW fallback — claim_slot_noncaw() is only reachable from this
	 * function.
	 *
	 * This deliberately does NOT enter the pass-1 own-stamp match below.
	 * That match is by node_id ONLY, and must stay that way: it is what lets
	 * a rebooted node re-claim its own slot with slice_adopted=false, i.e.
	 * FULL replay of its PREVIOUS incarnation's log records.  Adding an epoch
	 * equality test there would push every rebooted node onto a pass-2 fresh
	 * claim, whose adopted-slice gate suppresses image replay — silently
	 * abandoning that node's own unreplayed journal slice.
	 */
	/*
	 * (§6.2, design-consult ruling Q2): a whole-cluster bootstrap owner
	 * drew its incarnation ONCE when it claimed the bootstrap record, owned
	 * fence intents and recovery descriptors under it, and must become
	 * ACTIVE under the SAME epoch — a second incarnation here would let a
	 * delayed observer see the provisional owner "die" and a stranger
	 * appear.  The pre-drawn value is consumed exactly once.
	 */
	if (inc_valid(ctx->epoch_predrawn)) {
		ctx->epoch = ctx->epoch_predrawn;
		ctx->epoch_predrawn = 0;
	} else {
		ctx->epoch = hb_draw_incarnation();
	}
	if (!inc_valid(ctx->epoch)) {
		mxfs_pal_log(MXFS_LOG_ERR,
			     "disklock: no entropy for a mount incarnation -- "
			     "refusing to claim a heartbeat slot (failing closed)");
		return -EIO;
	}
	/* the incarnation is fixed: a derived identity key follows it before
	 * the first record carrying it is written */
	hb_ident_key_follow_epoch(ctx, "claim");

	hb = mxfs_pal_alloc(sizeof(*hb));
	expected = mxfs_pal_alloc(sizeof(*expected));
	cw = mxfs_pal_alloc(sizeof(*cw));
	if (!hb || !expected || !cw) {
		mxfs_pal_free(hb);
		mxfs_pal_free(expected);
		mxfs_pal_free(cw);
		return -ENOMEM;
	}
	memset(cw, 0, sizeof(*cw));

	dl_ctx_lock(ctx);

	/* (D-0523): `attempt` counts CAW races on a FOUND slot only;
	 * a wait lap rescans without consuming one. */
	for (attempt = 0; attempt < MXFS_DISKLOCK_CLAIM_RETRIES; ) {
		int found_slot = -1;
		bool fresh_claim = false;   /* pass-2 = adopted slice */

		/* First pass: look for our own node_id (re-claim from previous
		 * mount).  Keep the read image — it is the CAW compare buffer. */
		for (slot = 0; slot < slot_max; slot++) {
			uint64_t off = ctx->base_offset +
				       (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;
			rc = mxfs_pal_bdev_read(ctx->dev, off, expected,
						sizeof(*expected));
			if (rc < 0)
				continue;
			if (expected->magic == MXFS_DISKLOCK_MAGIC &&
			    expected->flags == MXFS_DISKLOCK_FLAG_ACTIVE &&
			    expected->node_id == ctx->local_node &&
			    !hb_gen_foreign(ctx, expected)) {
				found_slot = (int)slot;
				break;
			}
		}

		/* Second pass: find first empty slot */
		if (found_slot < 0) {
			fresh_claim = true;
			for (slot = 0; slot < slot_max; slot++) {
				uint64_t off = ctx->base_offset +
					       (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;
				rc = mxfs_pal_bdev_read(ctx->dev, off, expected,
							sizeof(*expected));
				if (rc < 0)
					continue;
				/* NEVER claim a slot carrying a recovery GUARD.
				 * The claim path must not judge guard freshness — the only
				 * sound test needs a timed re-read (see hb_guard_abandoned)
				 * and this path is latency-critical at mount.  Skipping is
				 * always safe: 64 slots, and an ABANDONED guard is reclaimed
				 * by the next live sweeper's guard_slot, so a dead holder
				 * cannot strand the slot permanently. */
				if (expected->magic == MXFS_DISKLOCK_MAGIC &&
				    !hb_gen_foreign(ctx, expected) &&
				    expected->flags == MXFS_DISKLOCK_FLAG_RECOVERY_GUARD)
					continue;
				/* same rule for WITHDRAWN — the record marks a
				 * dirty journal slice awaiting fence+replay.  Consuming it
				 * here as a fresh claim (slice_adopted) discards the
				 * committed transactions in that slice; skip and let the
				 * monitor's WITHDRAWN arm drive recovery. */
				if (expected->magic == MXFS_DISKLOCK_MAGIC &&
				    !hb_gen_foreign(ctx, expected) &&
				    expected->flags == MXFS_DISKLOCK_FLAG_WITHDRAWN) {
					mxfs_pal_log(MXFS_LOG_WARN,
					    "mxfs: P274-CLAIM-WITHDRAWN-SKIP slot=%u node=%u -- "
					    "dirty withdrawn slice awaits recovery; claiming a "
					    "different slot",
					    slot, expected->node_id);
					continue;
				}
				/* same rule for RETIRE_PENDING — the key that
				 * authorises the previous occupant may still be registered;
				 * the monitor settles the record after READ KEYS. */
				if (hb_retire_pending(ctx, expected)) {
					mxfs_pal_log(MXFS_LOG_DEBUG,
					    "mxfs: P274-CLAIM-RETIRE-PENDING-SKIP slot=%u node=%u "
					    "-- released slot awaits PR-key retirement proof; "
					    "claiming a different slot",
					    slot, expected->node_id);
					continue;
				}
				if (expected->magic != MXFS_DISKLOCK_MAGIC ||
				    expected->flags != MXFS_DISKLOCK_FLAG_ACTIVE ||
				    hb_gen_foreign(ctx, expected)) {
					/* foreign-generation (pre-mkfs ghost) records
					 * are claimable — the CAW below overwrites them. */
					found_slot = (int)slot;
					break;
				}
			}
		}

		if (found_slot < 0) {
			/* (D-0523): wait for transient occupants (one
			 * absolute deadline), or fail with the truthful reason. */
			rc = hb_claim_wait(ctx, slot_max, cw);
			if (rc == 0)
				continue;
			dl_ctx_unlock(ctx);
			mxfs_pal_free(hb);
			mxfs_pal_free(expected);
			mxfs_pal_free(cw);
			return rc;
		}

		/* Atomically claim: CAW from the observed image to our record. */
		hb_prov_derive(ctx, expected, fresh_claim);     /* #92 */
		memset(hb, 0, sizeof(*hb));
		hb->magic = MXFS_DISKLOCK_MAGIC;
		hb->flags = MXFS_DISKLOCK_FLAG_ACTIVE;
		hb->node_id = ctx->local_node;
		hb->fs_gen = ctx->fs_gen;
		hb->timestamp_ms = mxfs_pal_time_ms();
		hb->epoch = ctx->epoch;
		ctx->claim_fresh = fresh_claim; /* before the first record */
		hb_feature_fill(ctx, hb);       /* C7 */
		hb->prov = ctx->own_prov;       /* #92 */
		hb_ident_fill(ctx, hb, (uint32_t)found_slot);   /* */

		{
			uint64_t off = ctx->base_offset +
				       (uint64_t)found_slot * MXFS_DISKLOCK_RECORD_SIZE;
			rc = mxfs_pal_bdev_compare_and_write(ctx->dev, off, expected, hb);
			rc = hb_dbg_claim_answer_lost(fresh_claim ? "claim" : "reclaim",
						      found_slot, rc);
			/* an outcome unknown is decided from the slot, never taken
			 * as "did not land" (A CLAIM WHOSE ANSWER IS AN OUTCOME
			 * UNKNOWN) */
			if (hb_caw_rc_unknown(rc))
				rc = hb_claim_outcome(ctx, fresh_claim ? "claim" : "reclaim",
						      off, expected, hb, found_slot, rc,
						      &claim_unknown);
		}

		if (rc == 0) {
			ctx->local_slot = found_slot;
			ctx->slice_adopted = fresh_claim;
			/* the CAW proved `expected` is the image it replaced */
			ctx->claim_cert_kind = fresh_claim ?
				hb_clean_cert_kind(ctx, expected,
						   (uint32_t)found_slot) : 0;
			ctx->claim_via_caw = true;      /* D-0359 */
			/* the CAW just made `hb` the exact on-disk image — it is
			 * the compare source for every later own-slot write. */
			ctx->hb_img = *hb;
			ctx->hb_img_valid = true;
			dl_ctx_unlock(ctx);
			mxfs_pal_free(hb);
			mxfs_pal_free(expected);
			if (cw->active)
				mxfs_pal_log(MXFS_LOG_DEBUG,
					     "disklock: P300-CLAIM-WAIT-DONE slot=%d after "
					     "%llu ms (laps=%u) -- the transient occupant "
					     "cleared and the claim landed (D-0523)",
					     found_slot,
					     (unsigned long long)(mxfs_pal_time_ms() -
								  cw->start_ms),
							 cw->laps);
			mxfs_pal_free(cw);
			mxfs_pal_log(MXFS_LOG_WARN,
				     "disklock: claimed heartbeat slot %d for node %u "
				     "(attempt %d, %s)",
				     found_slot, ctx->local_node, attempt,
				     fresh_claim ? "fresh claim -- slice ADOPTED" :
						   "own-stamp reclaim");
			return found_slot;
		}

		if (rc == -EAGAIN) {
			/* A peer claimed this slot between our read and our CAW —
			 * the exact race that used to hand two nodes the same
			 * node_slot.  Rescan; the peer's record is now visible. */
			mxfs_pal_log(MXFS_LOG_DEBUG,
				     "disklock: P130-CLAIM-RACE slot %d (node %u, "
				     "attempt %d) -- rescanning",
				     found_slot, ctx->local_node, attempt);
			attempt++;
			continue;
		}

		break;  /* hard I/O error or -EOPNOTSUPP */
	}

	dl_ctx_unlock(ctx);
	mxfs_pal_free(hb);
	mxfs_pal_free(expected);
	mxfs_pal_free(cw);

	/* a claim whose outcome stays unknown may have left this node's record
	 * in a slot: the non-CAW claim would take it as an own-stamp reclaim */
	if (claim_unknown) {
		mxfs_pal_log(MXFS_LOG_ERR,
			     "disklock: claim_slot failed closed (CAW rc=%d) -- a claim's "
			     "outcome is unknown and the slot could not be read back; no "
			     "other claim is tried, so this mount fails", rc);
		return -EIO;
	}

	/* CAW claim unavailable on this target — fall back to the verified
	 * non-CAW claim so we still get a UNIQUE slot (never default to 0). */
	{
		int ncrc = mxfs_disklock_claim_slot_noncaw(ctx);
		if (ncrc >= 0)
			return ncrc;
		mxfs_pal_log(MXFS_LOG_ERR,
			     "disklock: claim_slot failed (CAW rc=%d, non-CAW rc=%d)",
			     rc, ncrc);
		return ncrc < 0 ? ncrc : (rc < 0 ? rc : -ENOSPC);
	}
}

int mxfs_disklock_get_slot(struct mxfs_disklock_ctx *ctx)
{
	if (!ctx)
		return -1;
	return ctx->local_slot;
}

const char *mxfs_caw_cap_name(enum mxfs_caw_cap cap)
{
	switch (cap) {
	case MXFS_CAW_CAP_OK:          return "OK";
	case MXFS_CAW_CAP_UNSUPPORTED: return "UNSUPPORTED";
	case MXFS_CAW_CAP_TRANSIENT:   return "TRANSIENT";
	case MXFS_CAW_CAP_VIOLATION:   return "VIOLATION";
	case MXFS_CAW_CAP_FENCED:      return "FENCED";
	}
	return "?";
}

/*
 * (D-0359 step 1).  See disklock.h.  The negative probe CAWs our own
 * heartbeat slot with a compare image that differs from the on-disk record
 * in one field and a write image IDENTICAL to the on-disk record: a correct
 * target answers MISCOMPARE (-EAGAIN) and writes nothing; a target that
 * reports success installed nothing new either (write == disk), so even the
 * violation case cannot damage the record — but it proves the compare is
 * not enforced, which is disqualifying for a lock table.  The read-back
 * afterwards is the second witness: the record must be byte-identical to
 * the image the claim left.
 */
enum mxfs_caw_cap mxfs_disklock_caw_capability(struct mxfs_disklock_ctx *ctx,
					       int *rc_out)
{
	struct mxfs_disklock_heartbeat *wrong, *back;
	uint64_t off;
	int rc, rrc;
	enum mxfs_caw_cap cap;
	bool own;

	if (rc_out)
		*rc_out = 0;
	if (!ctx || ctx->local_slot < 0 || !ctx->hb_img_valid)
		return MXFS_CAW_CAP_TRANSIENT;
	if (!ctx->claim_via_caw) {
		mxfs_pal_log(MXFS_LOG_ERR,
			     "disklock: P311-CAW-CAP slot=%d UNSUPPORTED -- the slot "
			     "claim needed the verified non-CAW fallback: this "
			     "device does not execute COMPARE AND WRITE",
			     ctx->local_slot);
		return MXFS_CAW_CAP_UNSUPPORTED;
	}

	wrong = mxfs_pal_alloc(sizeof(*wrong));
	back = mxfs_pal_alloc(sizeof(*back));
	if (!wrong || !back) {
		mxfs_pal_free(wrong);
		mxfs_pal_free(back);
		return MXFS_CAW_CAP_TRANSIENT;
	}

	dl_ctx_lock(ctx);
	own = dl_own_lock(ctx);
	off = ctx->base_offset +
	      (uint64_t)ctx->local_slot * MXFS_DISKLOCK_RECORD_SIZE;
	*wrong = ctx->hb_img;
	wrong->timestamp_ms ^= 0x5A5A5A5AULL;   /* compare image differs */
	rc = mxfs_pal_bdev_compare_and_write(ctx->dev, off, wrong, &ctx->hb_img);
	rrc = mxfs_pal_bdev_read_prio(ctx->dev, off, back, sizeof(*back));

	if (rc == -EOPNOTSUPP)
		cap = MXFS_CAW_CAP_UNSUPPORTED;
	else if (rc == 0)
		cap = MXFS_CAW_CAP_VIOLATION;       /* mismatch reported success */
	else if (rc == -EAGAIN)
		cap = MXFS_CAW_CAP_OK;
	else if (rc == -EBADE)
		cap = MXFS_CAW_CAP_FENCED;          /* RESERVATION CONFLICT */
	else
		cap = MXFS_CAW_CAP_TRANSIENT;
	if (cap == MXFS_CAW_CAP_OK) {
		if (rrc < 0)
			cap = MXFS_CAW_CAP_TRANSIENT;
		else if (memcmp(back, &ctx->hb_img, sizeof(*back)) != 0)
			cap = MXFS_CAW_CAP_VIOLATION;   /* miscompare changed the record */
	}
	dl_own_unlock(ctx, own);
	dl_ctx_unlock(ctx);

	mxfs_pal_log(cap == MXFS_CAW_CAP_OK ? MXFS_LOG_WARN : MXFS_LOG_ERR,
		     "disklock: P311-CAW-CAP slot=%d %s -- negative probe rc=%d "
		     "(expect -11 MISCOMPARE) readback rc=%d identical=%d "
		     "(claim landed via CAW)",
		     ctx->local_slot, mxfs_caw_cap_name(cap), rc, rrc,
		     rrc < 0 ? -1 :
		     (memcmp(back, &ctx->hb_img, sizeof(*back)) == 0));
	if (rc_out)
		*rc_out = rc;
	mxfs_pal_free(wrong);
	mxfs_pal_free(back);
	return cap;
}

/*
 * the {slot, node_id, incarnation} triple.  See disklock.h.
 *
 * Fails closed and ALL-OR-NOTHING: a partial identity is worse than none,
 * because a consumer that gets a slot but a zero incarnation cannot tell
 * "this mount" from "some earlier tenancy of the same slot", which is
 * exactly the confusion the incarnation exists to prevent.
 */
bool mxfs_disklock_mount_identity(struct mxfs_disklock_ctx *ctx,
				  uint32_t *slot, mxfs_node_id_t *node,
				  mxfs_epoch_t *epoch)
{
	int          s;
	mxfs_epoch_t e;

	if (slot)
		*slot = 0;
	if (node)
		*node = 0;
	if (epoch)
		*epoch = 0;

	if (!ctx)
		return false;

	s = ctx->local_slot;
	e = ctx->epoch;
	if (s < 0 || s >= MXFS_DISKLOCK_HB_SLOTS)
		return false;
	if (!ctx->local_node)
		return false;
	if (!inc_valid(e))
		return false;

	if (slot)
		*slot = (uint32_t)s;
	if (node)
		*node = ctx->local_node;
	if (epoch)
		*epoch = e;
	return true;
}

/* ── recovery GUARD ops (see MXFS_DISKLOCK_FLAG_RECOVERY_GUARD) ── */

/* Staleness by wall delta against the writer's stamp.  Nodes are NTP-synced;
 * an absurdly ahead-of-us stamp (> one stale window) is garbage, not fresh —
 * otherwise a skewed writer could block a slot forever. */
/*
 * Is a recovery GUARD abandoned (its holder died mid-sweep)?
 *
 * CORRECTNESS FIX — the first version of this compared
 * mxfs_pal_time_ms() against hb->timestamp_ms.  That is WRONG across nodes:
 * mxfs_pal_time_ms() is ktime_get_boottime_ns()/1e6, i.e. each node's own
 * UPTIME, so the subtraction mixes the reader's boot clock with the writer's.
 * Two nodes with different uptimes — the normal case — would compute a delta
 * of hours and judge a perfectly FRESH guard stale, which defeats the entire
 * exclusion the guard exists to provide.  (Same trap the heartbeat monitor
 * already avoids, and that tests/hb_live_count.sh documents: HB timestamps
 * are only ever comparable to THEMSELVES.)
 *
 * The only sound test with these clocks is CHANGE: a live holder re-stamps
 * its guard (mxfs_disklock_guard_refresh) as it sweeps, so re-read the record
 * after a refresh interval and see whether the timestamp moved.  Callers are
 * background paths (the unclaimed-bucket scan), so the sleep is affordable —
 * and this is never on the claim fast path, which now skips guards outright
 * rather than judging them.
 */
static bool hb_guard_abandoned(struct mxfs_disklock_ctx *ctx, int slot,
			       const struct mxfs_disklock_heartbeat *first)
{
	struct mxfs_disklock_heartbeat *again;
	uint64_t off;
	bool abandoned = false;
	int rc;

	if (first->node_id == ctx->local_node)
		return false;               /* ours */
	again = mxfs_pal_alloc(sizeof(*again));
	if (!again)
		return false;               /* cannot prove abandoned => leave it */
	off = ctx->base_offset + (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;

	mxfs_pal_sleep_ms(MXFS_DISKLOCK_GUARD_REFRESH_MS * 3);

	DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read_prio(ctx->dev, off, again,
							 sizeof(*again)));
	if (rc == 0) {
		if (again->magic != MXFS_DISKLOCK_MAGIC ||
		    again->flags != MXFS_DISKLOCK_FLAG_RECOVERY_GUARD ||
		    hb_gen_foreign(ctx, again)) {
			abandoned = true;       /* guard released/overwritten meanwhile */
		} else if (again->node_id == first->node_id &&
			   again->timestamp_ms == first->timestamp_ms) {
			abandoned = true;       /* holder stopped re-stamping => dead */
		}
	}
	mxfs_pal_free(again);
	return abandoned;
}

int mxfs_disklock_guard_slot(struct mxfs_disklock_ctx *ctx, int slot)
{
	struct mxfs_disklock_heartbeat *cur, *g;
	uint64_t off;
	bool pend, split;
	int rc;

	if (!ctx || !ctx->dev || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS ||
	    slot == ctx->local_slot)
		return -EINVAL;
	if (ctx->guard_slot >= 0)
		return -EBUSY;

	cur = mxfs_pal_alloc(sizeof(*cur));
	g = mxfs_pal_alloc(sizeof(*g));
	if (!cur || !g) {
		mxfs_pal_free(cur);
		mxfs_pal_free(g);
		return -ENOMEM;
	}
	off = ctx->base_offset + (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;

	/* BEAT-SPLIT-2 (C2a): under the beat split the flag is read under the
	 * lock and the record after it, without the lock (DL_READ_NOLOCK); the
	 * copy was always judged after the unlock */
	split = READ_ONCE(ctx->beat_split);
	dl_ctx_lock(ctx);
	pend = ctx->recovery_pending[slot];
	rc = (pend || split) ? 0 :
	     mxfs_pal_bdev_read_prio(ctx->dev, off, cur, sizeof(*cur));
	dl_ctx_unlock(ctx);
	if (!pend && split)
		DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read_prio(ctx->dev, off,
							 cur, sizeof(*cur)));
	if (pend) {
		rc = -EBUSY;            /* recovery protocol owns the slot */
		goto out;
	}
	if (rc < 0)
		goto out;

	/*
	 * rule 4 (victim-manifest freeze): a guard carrying a RECOVERY
	 * DESCRIPTOR is a recovery lease, strictly stronger than this sweep
	 * guard.  It is never takeable — not even when abandoned, which is why
	 * this test precedes hb_guard_abandoned() rather than joining it.  An
	 * abandoned recovery is resumed via mxfs_disklock_recovery_takeover(),
	 * which preserves the victim identity and the milestone; overwriting it
	 * with a sweep guard would destroy both.
	 */
	if (recov_desc_present(cur)) {
		mxfs_pal_log(MXFS_LOG_WARN,
		    "disklock: P234-GUARD-REFUSED slot=%d -- slot holds a recovery "
		    "lease (victim mid-recovery); the unclaimed-bucket sweep may not "
		    "take it", slot);
		rc = -EBUSY;
		goto out;
	}

	/* Guardable: empty, foreign-gen ghost, bad magic, or a STALE guard.
	 * NOT guardable: a member (ACTIVE — live or dead-pending-detection),
	 * a WITHDRAWN corpse (death pipeline owns it), or a fresh guard. */
	if (cur->magic == MXFS_DISKLOCK_MAGIC && !hb_gen_foreign(ctx, cur) &&
	    (cur->flags == MXFS_DISKLOCK_FLAG_ACTIVE ||
	     cur->flags == MXFS_DISKLOCK_FLAG_WITHDRAWN ||
	     (cur->flags == MXFS_DISKLOCK_FLAG_RECOVERY_GUARD &&
	      !hb_guard_abandoned(ctx, slot, cur)))) {
		rc = -EBUSY;
		goto out;
	}

	memset(g, 0, sizeof(*g));
	g->magic = MXFS_DISKLOCK_MAGIC;
	g->flags = MXFS_DISKLOCK_FLAG_RECOVERY_GUARD;
	g->node_id = ctx->local_node;
	g->fs_gen = ctx->fs_gen;
	g->timestamp_ms = mxfs_pal_time_ms();
	g->epoch = ctx->epoch;
	hb_feature_fill(ctx, g);
	hb_ident_fill(ctx, g, slot);    /* names the GUARD WRITER */

	dl_ctx_lock(ctx);
	rc = hb_caw(ctx, HB_CAW_OP_GUARD, "guard", off, cur, g);
	if (rc == -EOPNOTSUPP) {
		/* (0.60.0, D7 companion): the non-CAW write + settle +
		 * read-back stand-in is gone; a GUARD is laid only by an exact-image
		 * CAS over the victim's record.  Fail closed (no recovery starts). */
		hb_cas_nocaw_locked(ctx, (uint32_t)slot, "guard");
	}
	dl_ctx_unlock(ctx);

	if (rc == 0) {
		ctx->guard_slot = slot;
		ctx->guard_img = *g;
		mxfs_pal_log(MXFS_LOG_WARN,
		    "disklock: P99-GUARD slot=%d node=%u -- recovery guard held for unclaimed-bucket sweep",
		    slot, ctx->local_node);
	}
out:
	mxfs_pal_free(cur);
	mxfs_pal_free(g);
	return rc;
}

int mxfs_disklock_guard_refresh(struct mxfs_disklock_ctx *ctx)
{
	struct mxfs_disklock_heartbeat *cur, *g2;
	uint64_t off;
	int rc;

	if (!ctx || !ctx->dev)
		return -EINVAL;
	if (ctx->guard_slot < 0)
		return -ESTALE;

	cur = mxfs_pal_alloc(sizeof(*cur));
	g2 = mxfs_pal_alloc(sizeof(*g2));
	if (!cur || !g2) {
		mxfs_pal_free(cur);
		mxfs_pal_free(g2);
		return -ENOMEM;         /* guard retained; transient */
	}
	off = ctx->base_offset +
	      (uint64_t)ctx->guard_slot * MXFS_DISKLOCK_RECORD_SIZE;
	*g2 = ctx->guard_img;
	g2->timestamp_ms = mxfs_pal_time_ms();
	if (g2->timestamp_ms <= ctx->guard_img.timestamp_ms)
		g2->timestamp_ms = ctx->guard_img.timestamp_ms + 1;

	dl_ctx_lock(ctx);
	rc = hb_caw(ctx, HB_CAW_OP_GUARD_REFRESH, "guard-refresh", off, &ctx->guard_img, g2);
	if (rc == -EOPNOTSUPP)          /* (0.60.0, D7): fail closed */
		hb_cas_nocaw_locked(ctx, (uint32_t)ctx->guard_slot, "guard-refresh");
	dl_ctx_unlock(ctx);

	if (rc == 0) {
		ctx->guard_img = *g2;
	} else if (rc == -EAGAIN) {
		mxfs_pal_log(MXFS_LOG_WARN,
		    "disklock: P99-GUARD-LOST slot=%d -- record changed under us; sweep must abort",
		    ctx->guard_slot);
		ctx->guard_slot = -1;
		rc = -ESTALE;
	}
	/* other rc: transient IO — guard retained, caller may retry or abort */
	mxfs_pal_free(cur);
	mxfs_pal_free(g2);
	return rc;
}

void mxfs_disklock_unguard(struct mxfs_disklock_ctx *ctx)
{
	struct mxfs_disklock_heartbeat *cur, *z;
	uint64_t off;
	int rc;

	if (!ctx || !ctx->dev || ctx->guard_slot < 0)
		return;
	cur = mxfs_pal_alloc(sizeof(*cur));
	z = mxfs_pal_alloc(sizeof(*z));
	if (!cur || !z) {
		/* Cannot zero now: leave the guard to go stale (62s) — claimable
		 * again after; loud so it is visible. */
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P99-UNGUARD-ENOMEM slot=%d -- guard left to expire",
		    ctx->guard_slot);
		ctx->guard_slot = -1;
		mxfs_pal_free(cur);
		mxfs_pal_free(z);
		return;
	}
	off = ctx->base_offset +
	      (uint64_t)ctx->guard_slot * MXFS_DISKLOCK_RECORD_SIZE;
	memset(z, 0, sizeof(*z));

	dl_ctx_lock(ctx);
	rc = hb_caw(ctx, HB_CAW_OP_GUARD_ZERO, "guard-zero", off, &ctx->guard_img, z);
	if (rc == -EOPNOTSUPP)          /* (0.60.0, D7): fail closed */
		hb_cas_nocaw_locked(ctx, (uint32_t)ctx->guard_slot, "guard-zero");
	dl_ctx_unlock(ctx);

	if (rc == -EAGAIN)
		mxfs_pal_log(MXFS_LOG_DEBUG,
		    "disklock: P99-UNGUARD-RACED slot=%d -- successor overwrote a stale guard; theirs now",
		    ctx->guard_slot);
	else if (rc)
		mxfs_pal_log(MXFS_LOG_ERR,
		    "disklock: P99-UNGUARD-IOERR slot=%d rc=%d -- guard left to expire",
		    ctx->guard_slot, rc);
	else
		mxfs_pal_log(MXFS_LOG_WARN,
		    "disklock: P99-UNGUARD slot=%d -- recovery guard released",
		    ctx->guard_slot);
	ctx->guard_slot = -1;
	mxfs_pal_free(cur);
	mxfs_pal_free(z);
}

int mxfs_disklock_slot_unclaimed(struct mxfs_disklock_ctx *ctx, int slot)
{
	struct mxfs_disklock_heartbeat *rec;
	bool pend, split;
	uint64_t off;
	int rc;

	if (!ctx || !ctx->dev || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS)
		return -EINVAL;
	if (slot == ctx->local_slot)
		return 0;
	rec = mxfs_pal_alloc(sizeof(*rec));
	if (!rec)
		return -ENOMEM;
	off = ctx->base_offset + (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;

	/* BEAT-SPLIT-2 (C2a): as in mxfs_disklock_guard_slot */
	split = READ_ONCE(ctx->beat_split);
	dl_ctx_lock(ctx);
	pend = ctx->recovery_pending[slot];
	rc = (pend || split) ? 0 :
	     mxfs_pal_bdev_read_prio(ctx->dev, off, rec, sizeof(*rec));
	dl_ctx_unlock(ctx);
	if (!pend && split)
		DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read_prio(ctx->dev, off,
							 rec, sizeof(*rec)));

	if (pend)
		rc = 0;                 /* recovery protocol owns it: not unclaimed */
	else if (rc < 0)
		;                       /* propagate the IO error */
	else if (rec->magic != MXFS_DISKLOCK_MAGIC || hb_gen_foreign(ctx, rec))
		rc = 1;                 /* empty / pre-mkfs ghost */
	else if (rec->flags == MXFS_DISKLOCK_FLAG_EMPTY)
		rc = 1;
	else if (recov_lease_covers_node(rec, rec->node_id))
		rc = 0;                 /* a RECOVERY LEASE, never unclaimed —
								 * the slice underneath is mid-recovery even
								 * if its owner stopped re-stamping */
	else if (rec->flags == MXFS_DISKLOCK_FLAG_RECOVERY_GUARD &&
		 hb_guard_abandoned(ctx, slot, rec))
		rc = 1;                 /* dead guard-holder: takeover allowed */
	else
		rc = 0;                 /* ACTIVE / WITHDRAWN / fresh guard */
	mxfs_pal_free(rec);
	return rc;
}

/* true when the HB slot was won by the pass-2 fresh scan — the log
 * slice this node inherits may carry an already-recovered (or foreign)
 * incarnation's dirty records, whose images must not be re-applied at mount
 * (D-FOREIGN-REPLAY-UNGATED-IMAGES: cross-slice LSNs are incomparable). */
bool mxfs_disklock_slice_adopted(struct mxfs_disklock_ctx *ctx)
{
	if (!ctx)
		return false;
	return ctx->slice_adopted;
}

int mxfs_disklock_get_stale_slot_mask(struct mxfs_disklock_ctx *ctx,
					uint64_t threshold_ms,
					int skip_slot,
					uint64_t *out_mask)
{
	struct mxfs_disklock_heartbeat *hb;
	struct mxfs_disklock_hbscan scan;
	uint64_t snap_ts[64];
	uint32_t snap_node[64];
	bool snap_active[64];
	uint64_t mask = 0;
	uint32_t slot;
	/*
	 * Snapshot+wait+rescan strategy: timestamp_ms is from
	 * ktime_get_boottime_ns which resets on reboot, so absolute-age
	 * comparison is unsound across crashes.  Instead, snapshot all
	 * ACTIVE slots' timestamps now, wait long enough for an alive
	 * heartbeat round (default 2s × 5 = 10s), and rescan: any slot
	 * whose timestamp didn't advance is dead and its CAW bits are
	 * stuck-orphan.  threshold_ms is interpreted as the wait window.
	 */

	if (!ctx || !out_mask || !ctx->dev)
		return -EINVAL;

	hb = mxfs_pal_alloc(sizeof(*hb));
	if (!hb)
		return -ENOMEM;

	/* Snapshot pass.  per-slot lock (see read_all comment) — the
	 * old whole-loop hold starved the heartbeat writer for tens of seconds
	 * under device saturation; this path runs from RUNTIME acquire/join
	 * paths (v5_mount), not just mount.  dl_gate_table_read: the snapshot
	 * from one table read, holding no lock (mxfs_disklock_hbscan_begin). */
	mxfs_disklock_hbscan_begin(&scan, ctx->dev, ctx->base_offset,
				   MXFS_HBSCAN_GATE, "stale-snap");
	for (slot = 0; slot < MXFS_DISKLOCK_HB_SLOTS && slot < 64; slot++) {
		uint64_t off = ctx->base_offset +
			       (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;
		int rc;

		snap_active[slot] = false;
		if ((int)slot == skip_slot)
			continue;

		if (scan.tbl) {
			memcpy(hb, mxfs_disklock_hbscan_rec(&scan, slot), sizeof(*hb));
			rc = 0;
		} else {
			DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read(ctx->dev, off,
							    hb, sizeof(*hb)));
			scan.slot_reads++;
		}
		if (rc < 0)
			continue;
		if (hb->magic != MXFS_DISKLOCK_MAGIC ||
		    hb->flags != MXFS_DISKLOCK_FLAG_ACTIVE ||
		    hb_gen_foreign(ctx, hb))
			continue;

		snap_active[slot] = true;
		snap_ts[slot] = hb->timestamp_ms;
		snap_node[slot] = hb->node_id;
	}
	mxfs_disklock_hbscan_end(&scan);

	if (!threshold_ms) {
		/* No-wait path — used when caller knows all peers are dead */
		for (slot = 0; slot < 64; slot++)
			if (snap_active[slot])
				mask |= (1ULL << slot);
		mxfs_pal_free(hb);
		*out_mask = mask;
		return 0;
	}

	/*
	 * Poll for heartbeat advance with early exit, instead of one fixed
	 * sleep(threshold_ms).  A live node rewrites its heartbeat every
	 * MXFS_DISKLOCK_HB_INTERVAL_MS; we only need to observe each active
	 * slot advance ONCE to prove it alive.  A slot that never advances
	 * within the full threshold_ms window is a previous crashed instance
	 * and gets purged.  Correctness is identical to the old fixed-wait
	 * (stale is still declared only after the whole window elapses with
	 * no advance) but the common case — all snapshot-active slots are
	 * live peers — returns in ~one heartbeat interval rather than the
	 * full 10 s, which keeps joining-node mount latency low.
	 */
	{
		bool advanced[64];
		int n_active = 0;
		int n_pending;
		uint64_t waited = 0;
		const uint64_t poll_ms = 500;

		for (slot = 0; slot < 64; slot++) {
			advanced[slot] = false;
			if (snap_active[slot])
				n_active++;
		}

		/* No active slots snapshotted — nothing can be stale, no wait. */
		if (n_active == 0) {
			mxfs_pal_free(hb);
			*out_mask = 0;
			return 0;
		}
		n_pending = n_active;

		while (n_pending > 0 && waited < threshold_ms) {
			mxfs_pal_sleep_ms(poll_ms);
			waited += poll_ms;

			/* per-slot lock (see snapshot-pass comment) — this poll
			 * repeats up to threshold_ms/poll_ms times; the old whole-loop
			 * hold multiplied the heartbeat-writer starvation. */
			for (slot = 0; slot < MXFS_DISKLOCK_HB_SLOTS && slot < 64; slot++) {
				uint64_t off;
				int rc;

				if (!snap_active[slot] || advanced[slot])
					continue;

				off = ctx->base_offset +
				      (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;
				DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read(ctx->dev,
							    off, hb, sizeof(*hb)));
				if (rc < 0)
					continue;

				/* Alive iff still our snapshotted node AND timestamp moved. */
				if (hb->magic == MXFS_DISKLOCK_MAGIC &&
				    hb->flags == MXFS_DISKLOCK_FLAG_ACTIVE &&
				    hb->node_id == snap_node[slot] &&
				    hb->timestamp_ms != snap_ts[slot]) {
					advanced[slot] = true;
					n_pending--;
				}
			}
		}

		/* Anything that never advanced across the full window is stale. */
		for (slot = 0; slot < 64; slot++) {
			if (snap_active[slot] && !advanced[slot]) {
				mask |= (1ULL << slot);
				mxfs_pal_log(MXFS_LOG_INFO,
				    "disklock: slot %u stale (node=%u ts unchanged across %llu ms) -- will purge",
				    slot, snap_node[slot],
				    (unsigned long long)threshold_ms);
			}
		}
	}

	mxfs_pal_free(hb);
	*out_mask = mask;
	return 0;
}

/* see disklock.h — single-pass WITHDRAWN scan for the mount
 * barrier's step-6.5 cohort.  A WITHDRAWN record is a voluntary death
 * declaration over a DIRTY slice; the old barrier snapshotted ACTIVE
 * slots only, so these slices were recovered ASYNC by the monitor while
 * the mount completed and took locks over unreplayed resources. */
int mxfs_disklock_get_withdrawn_slots(struct mxfs_disklock_ctx *ctx,
				       int skip_slot,
				       uint64_t *out_mask,
				       mxfs_node_id_t *out_node,
				       mxfs_epoch_t *out_epoch)
{
	struct mxfs_disklock_heartbeat *hb;
	struct mxfs_disklock_hbscan scan;
	uint64_t mask = 0;
	uint32_t slot;

	if (!ctx || !out_mask || !ctx->dev)
		return -EINVAL;
	*out_mask = 0;

	hb = mxfs_pal_alloc(sizeof(*hb));
	if (!hb)
		return -ENOMEM;

	mxfs_disklock_hbscan_begin(&scan, ctx->dev, ctx->base_offset,
				   MXFS_HBSCAN_GATE, "withdrawn");
	for (slot = 0; slot < MXFS_DISKLOCK_HB_SLOTS && slot < 64; slot++) {
		uint64_t off = ctx->base_offset +
			       (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;
		int rc;

		if ((int)slot == skip_slot)
			continue;

		if (scan.tbl) {
			memcpy(hb, mxfs_disklock_hbscan_rec(&scan, slot), sizeof(*hb));
			rc = 0;
		} else {
			DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read(ctx->dev, off,
							    hb, sizeof(*hb)));
			scan.slot_reads++;
		}
		if (rc < 0)
			continue;
		if (hb->magic != MXFS_DISKLOCK_MAGIC ||
		    hb->flags != MXFS_DISKLOCK_FLAG_WITHDRAWN ||
		    hb_gen_foreign(ctx, hb))
			continue;

		mask |= (1ULL << slot);
		if (out_node)
			out_node[slot] = hb->node_id;
		if (out_epoch)
			out_epoch[slot] = hb->epoch;
	}
	mxfs_disklock_hbscan_end(&scan);

	mxfs_pal_free(hb);
	*out_mask = mask;
	return 0;
}

/* see disklock.h.  The admission barrier's requires-recovery
 * sweep.  Unlike get_withdrawn_slots this also reports slots the fence
 * pipeline has already converted to a recovery descriptor — the
 * measured root was exactly that conversion racing the mount's
 * WITHDRAWN-only scan (monitor consumed the stamp during DLM init, the
 * step-6.5 scan found nothing, and the barrier went live over an
 * unreplayed slice). */
int mxfs_disklock_get_recovery_pending_slots(struct mxfs_disklock_ctx *ctx,
					     int skip_slot,
					     uint64_t *out_mask,
					     mxfs_node_id_t *out_node,
					     mxfs_epoch_t *out_epoch,
					     uint64_t *out_retire_mask)
{
	struct mxfs_disklock_heartbeat *hb;
	uint64_t mask = 0;
	uint32_t slot;
	/* dl_admit_sweep_table_read: the whole table in one command, else NULL */
	uint8_t *tbl = NULL;
	int tbl_rc = -EOPNOTSUPP;
	int admit_on;
	int plain_rc = 1;	/* diagnostic: 1 = not tried */
	int slot_reads = 0;
	uint64_t t0;
	static atomic_t p_admit_sweep_n = ATOMIC_INIT(0);

	if (!ctx || !out_mask || !ctx->dev)
		return -EINVAL;
	*out_mask = 0;
	if (out_retire_mask)
		*out_retire_mask = 0;

	hb = mxfs_pal_alloc(sizeof(*hb));
	if (!hb)
		return -ENOMEM;

	t0 = mxfs_pal_time_ms();
	admit_on = READ_ONCE(mxfs_dl_admit_sweep_table_read);
	if (admit_on) {
		tbl = mxfs_pal_alloc_io(MXFS_DISKLOCK_HB_SIZE);
		tbl_rc = tbl ? mxfs_disklock_read_hb_table(ctx, tbl) : -ENOMEM;
		if (tbl_rc < 0 && tbl) {
			/* diagnostic only (P-ADMIT-SWEEP plain_rc) */
			plain_rc = mxfs_pal_bdev_read(ctx->dev, ctx->base_offset,
						      tbl, MXFS_DISKLOCK_HB_SIZE);
			/* the per-slot reads below judge every slot, as before */
			mxfs_pal_free_io(tbl);
			tbl = NULL;
		}
	}

	for (slot = 0; slot < MXFS_DISKLOCK_HB_SLOTS && slot < 64; slot++) {
		uint64_t off = ctx->base_offset +
			       (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;
		const struct mxfs_recov_desc *d;
		int rc;

		if ((int)slot == skip_slot)
			continue;

		if (tbl) {
			memcpy(hb, tbl + (size_t)slot * MXFS_DISKLOCK_RECORD_SIZE,
			       sizeof(*hb));
			rc = 0;
		} else {
			DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read(ctx->dev, off,
							    hb, sizeof(*hb)));
			slot_reads++;
		}
		if (rc < 0) {
			/* Unread slot: may hold anything — same fail-closed rule as
			 * the (b2) residue gate. */
			mask |= (1ULL << slot);
			continue;
		}
		if (hb->magic != MXFS_DISKLOCK_MAGIC || hb_gen_foreign(ctx, hb))
			continue;               /* consumable / pre-mkfs ghost */

		if (hb->flags == MXFS_DISKLOCK_FLAG_WITHDRAWN) {
			mask |= (1ULL << slot);
			if (out_node)
				out_node[slot] = hb->node_id;
			if (out_epoch)
				out_epoch[slot] = hb->epoch;
			continue;
		}
		/*
		 * (design-consult STOP-SHIP blocker 2): a RETIRE_PENDING stamp is
		 * requires-recovery evidence too.  Sequence it guards: a node
		 * writes RETIRE_PENDING, crashes (or its unregister fails) before
		 * its key is gone; a new node mounts on another slot; the old
		 * registration is still write-capable.  Admission must hold until
		 * the record is settled EMPTY under PR proof or converted to
		 * WITHDRAWN and fenced/replayed/purged — the caller settles it via
		 * mxfs_disklock_retire_settle_slot(immediate).
		 */
		if (hb->flags == MXFS_DISKLOCK_FLAG_RETIRE_PENDING) {
			mask |= (1ULL << slot);
			if (out_retire_mask)
				*out_retire_mask |= (1ULL << slot);
			if (out_node)
				out_node[slot] = hb->node_id;
			if (out_epoch)
				out_epoch[slot] = hb->epoch;
			continue;
		}
		if (!recov_desc_present(hb))
			continue;               /* ACTIVE / EMPTY shapes */
		d = recov_desc_of(hb);
		if (!d) {
			/* The sector IS a recovery lease but this build cannot
			 * validate it: the slice underneath is mid-recovery under
			 * evidence we cannot interpret.  Frozen — pending. */
			mask |= (1ULL << slot);
			continue;
		}
		if (d->stage >= MXFS_RECOV_STAGE_GRANTS_RELEASED)
			continue;               /* complete, awaiting slot zeroing */
		mask |= (1ULL << slot);
		if (out_node)
			out_node[slot] = d->victim_node;
		if (out_epoch)
			out_epoch[slot] = d->victim_epoch;
	}

	(void)atomic_inc_return(&mxfs_dl_admit_sweep_n);
	if (atomic_inc_return(&p_admit_sweep_n) <= 500)
		mxfs_pal_log(MXFS_LOG_INFO,
			     "mxfs: P-ADMIT-SWEEP table=%d table_rc=%d slot_reads=%d "
			     "ms=%llu mask=0x%016llx retire=0x%016llx on=%d plain_rc=%d "
			     "-- one admission sweep of the peer heartbeat records "
			     "(dl_admit_sweep_table_read)",
			     tbl ? 1 : 0, tbl_rc, slot_reads,
			     (unsigned long long)(mxfs_pal_time_ms() - t0),
			     (unsigned long long)mask,
			     (unsigned long long)(out_retire_mask ?
						  *out_retire_mask : 0),
			     admit_on, plain_rc);
	if (tbl)
		mxfs_pal_free_io(tbl);
	mxfs_pal_free(hb);
	*out_mask = mask;
	return 0;
}

/* Contract in disklock.h.  Deliberately NOT the admission sweep above with a
 * kind filter: that one skips the caller's own slot and folds WITHDRAWN and
 * RETIRE_PENDING shapes in, which are scheduling concerns.  This answers one
 * question only — which certified gate-kind recoveries are not finished. */
int mxfs_disklock_gate_owed_sweep(struct mxfs_disklock_ctx *ctx,
				  uint64_t *out_owed,
				  uint64_t *out_unreadable,
				  uint64_t *out_malformed,
				  uint64_t *out_terminal,
				  uint64_t *out_terminal_key)
{
	struct mxfs_disklock_heartbeat *hb;
	uint64_t owed = 0, unreadable = 0, malformed = 0, terminal = 0;
	uint32_t slot;
	int examined = 0;

	if (out_owed)
		*out_owed = 0;
	if (out_unreadable)
		*out_unreadable = 0;
	if (out_malformed)
		*out_malformed = 0;
	if (out_terminal)
		*out_terminal = 0;
	if (out_terminal_key)
		memset(out_terminal_key, 0,
		       sizeof(*out_terminal_key) * MXFS_DISKLOCK_HB_SLOTS);
	if (!ctx || !ctx->dev || !out_owed || !out_unreadable)
		return -EINVAL;

	hb = mxfs_pal_alloc(sizeof(*hb));
	if (!hb)
		return -ENOMEM;

	for (slot = 0; slot < MXFS_DISKLOCK_HB_SLOTS && slot < 64; slot++) {
		uint64_t off = ctx->base_offset +
			       (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;
		const struct mxfs_recov_desc *d;
		int rc;

		DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read(ctx->dev, off, hb,
							    sizeof(*hb)));
		if (rc < 0) {
			unreadable |= (1ULL << slot);
			continue;
		}
		examined++;
		if (hb->magic != MXFS_DISKLOCK_MAGIC || hb_gen_foreign(ctx, hb))
			continue;
		if (!recov_desc_present(hb))
			continue;
		d = recov_desc_of(hb);
		if (!d) {
			/* A recovery lease this build cannot validate: the slice under
			 * it may be mid-recovery under the gate.  Cannot tell. */
			unreadable |= (1ULL << slot);
			continue;
		}
		if (d->fence_kind != MXFS_FENCE_KIND_EXCLUSIVE_WRITE_GATE)
			continue;
		if (d->flags & MXFS_RECOV_F_QUARANTINED) {
			/* terminal refusal published: owes nothing, but its victim key
			 * must still be absent when the gate is lifted */
			terminal |= (1ULL << slot);
			if (out_terminal_key)
				out_terminal_key[slot] = d->fence_victim_key;
			continue;
		}
		if (d->stage >= MXFS_RECOV_STAGE_GRANTS_RELEASED)
			continue;               /* complete, awaiting slot zeroing */
		if (d->stage < MXFS_RECOV_STAGE_SNAPSHOTTING)
			malformed |= (1ULL << slot);
		owed |= (1ULL << slot);
	}

	mxfs_pal_free(hb);
	*out_owed = owed;
	*out_unreadable = unreadable;
	if (out_malformed)
		*out_malformed = malformed;
	if (out_terminal)
		*out_terminal = terminal;
	return examined ? 0 : -EIO;
}

/*
 * (D-FOREIGN-REPLAY step 4a) — CONTINUOUS, CANCELLABLE DEAD CONFIRM.
 *
 * mxfs_disklock_get_stale_slot_mask() above answers "did this slot advance
 * during ONE window", and it re-baselines on every call.  That is fine for
 * the 10 s mount probe, whose only consumer is a decision to defer.  It is
 * NOT sufficient to justify a hardware fence, and chaining several short
 * calls and AND-ing the results does not fix it: an advance that lands
 * between call N's last poll and call N+1's baseline read is invisible to
 * both — N never sees it, N+1 adopts it as its own baseline — so a node
 * whose heartbeat is merely slow can be declared dead by the chain even
 * though it advanced inside the nominal window.  (design-consult review,
 * item 3.)
 *
 * This entry point keeps ONE baseline for the whole window and samples
 * against it, so "never advanced" means never, continuously.  It also
 * re-checks identity on every sample rather than once at the end: a final
 * node-id comparison cannot see an A -> inactive -> A' reclaim in between,
 * and node ids are UUID-derived, so a rebooted host returns with the SAME
 * id.  The heartbeat's own epoch (mount incarnation) is what distinguishes
 * them, and it is pinned at baseline and enforced every sample.
 *
 * A candidate is dropped — i.e. NOT confirmed dead — on any of:
 *   timestamp advanced, node id changed, epoch changed, record no longer
 *   ACTIVE, fs_gen foreign, or the read failed.  Every ambiguity resolves
 *   toward "leave it alone": a missed fence costs availability, a wrong
 *   fence shoots a healthy member.
 *
 * expect_node[] (optional) pins which incarnation the CALLER saw, so a slot
 * that changed hands before this even started is rejected at baseline.
 *
 * cancel (optional) is polled between samples so an unmount can abandon the
 * wait.  It is deliberately NOT honoured after this returns: the caller's
 * fence -> mark-pending sequence must not be interruptible half way.
 *
 * Returns 0 with *out_confirmed set (0 if cancelled), or a negative errno.
 */
int mxfs_disklock_confirm_dead_mask(struct mxfs_disklock_ctx *ctx,
				    uint64_t candidate_mask,
				    const mxfs_node_id_t *expect_node,
				    uint32_t samples,
				    const volatile int *cancel,
				    uint64_t *out_confirmed,
				    mxfs_epoch_t *out_epoch)
{
	/* one allocation: the record buffer and the per-slot baseline
	 * (1.3 KB on the stack otherwise) */
	struct confirm_scratch {
		struct mxfs_disklock_heartbeat hb;
		uint64_t ts[MXFS_DISKLOCK_HB_SLOTS];
		mxfs_epoch_t epoch[MXFS_DISKLOCK_HB_SLOTS];
		mxfs_node_id_t node[MXFS_DISKLOCK_HB_SLOTS];
	} *scr;
	struct mxfs_disklock_heartbeat *hb;
	uint64_t *base_ts;
	mxfs_epoch_t *base_epoch;
	mxfs_node_id_t *base_node;
	uint64_t live = 0;
	uint32_t slot;
	uint32_t i;

	if (!ctx || !out_confirmed || !ctx->dev)
		return -EINVAL;

	*out_confirmed = 0;
	if (out_epoch) {
		for (slot = 0; slot < MXFS_DISKLOCK_HB_SLOTS; slot++)
			out_epoch[slot] = 0;
	}
	if (!candidate_mask || !samples)
		return 0;

	scr = mxfs_pal_alloc(sizeof(*scr));
	if (!scr)
		return -ENOMEM;
	hb = &scr->hb;
	base_ts = scr->ts;
	base_epoch = scr->epoch;
	base_node = scr->node;

	/* ── Baseline pass ───────────────────────────────────────────── */
	for (slot = 0; slot < MXFS_DISKLOCK_HB_SLOTS; slot++) {
		uint64_t off;
		int rc;

		if (!(candidate_mask & (1ULL << slot)))
			continue;

		off = ctx->base_offset +
		      (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;
		DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read(ctx->dev, off, hb,
							    sizeof(*hb)));
		if (rc < 0)
			continue;
		if (hb->magic != MXFS_DISKLOCK_MAGIC ||
		    hb->flags != MXFS_DISKLOCK_FLAG_ACTIVE ||
		    hb_gen_foreign(ctx, hb))
			continue;
		if (expect_node && expect_node[slot] &&
		    hb->node_id != expect_node[slot]) {
			mxfs_pal_log(MXFS_LOG_INFO,
			    "disklock: confirm slot %u baseline node=%u != expected %u "
			    "-- slot changed hands, dropping candidate",
			    slot, hb->node_id, expect_node[slot]);
			continue;
		}

		base_ts[slot] = hb->timestamp_ms;
		base_epoch[slot] = hb->epoch;
		base_node[slot] = hb->node_id;
		live |= (1ULL << slot);
	}

	/* ── Sample against that ONE baseline ────────────────────────── */
	for (i = 0; i < samples && live; i++) {
		mxfs_pal_sleep_ms(MXFS_DISKLOCK_HB_INTERVAL_MS);

		if (cancel && *cancel) {
			mxfs_pal_free(scr);
			return 0;
		}

		for (slot = 0; slot < MXFS_DISKLOCK_HB_SLOTS; slot++) {
			uint64_t off;
			const char *why = NULL;
			int rc;

			if (!(live & (1ULL << slot)))
				continue;

			off = ctx->base_offset +
			      (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;
			DL_READ_NOLOCK(ctx, rc = mxfs_pal_bdev_read(ctx->dev, off,
							    hb, sizeof(*hb)));

			if (rc < 0)
				why = "read failed (cannot prove continuity)";
			else if (hb->magic != MXFS_DISKLOCK_MAGIC ||
				 hb->flags != MXFS_DISKLOCK_FLAG_ACTIVE)
				why = "record no longer ACTIVE";
			else if (hb_gen_foreign(ctx, hb))
				why = "fs_gen went foreign";
			else if (hb->node_id != base_node[slot])
				why = "node id changed";
			else if (hb->epoch != base_epoch[slot])
				why = "epoch changed (rejoined)";
			else if (hb->timestamp_ms != base_ts[slot])
				why = "heartbeat advanced";

			if (why) {
				mxfs_pal_log(MXFS_LOG_INFO,
				    "disklock: confirm slot %u node=%u dropped at sample "
				    "%u/%u -- %s", slot, base_node[slot], i + 1, samples,
				    why);
				live &= ~(1ULL << slot);
			}
		}
	}

	/*
	 * export the BASELINE incarnation of each confirmed slot.  This
	 * is the incarnation held frozen across the whole window — every sample
	 * proved hb->epoch still equalled it, and any slot whose epoch moved was
	 * dropped above.  It is therefore the only incarnation the caller may
	 * name as the victim; re-reading the sector later would race a rejoin.
	 */
	if (out_epoch) {
		for (slot = 0; slot < MXFS_DISKLOCK_HB_SLOTS; slot++) {
			if (live & (1ULL << slot))
				out_epoch[slot] = base_epoch[slot];
		}
	}
	mxfs_pal_free(scr);

	*out_confirmed = live;
	return 0;
}

/* (§6.2): bootstrap-owner identity plumbing — see disklock.h. */
void mxfs_disklock_set_owner_bootstrap(struct mxfs_disklock_ctx *ctx, bool on)
{
	if (!ctx)
		return;
	ctx->owner_bootstrap = on;
}

void mxfs_disklock_predraw_epoch(struct mxfs_disklock_ctx *ctx)
{
	if (!ctx)
		return;
	ctx->epoch_predrawn = ctx->epoch;
}

/* ── (§6.7): same-boot RESUME support ── */

int mxfs_disklock_adopt_epoch(struct mxfs_disklock_ctx *ctx, mxfs_epoch_t epoch)
{
	if (!ctx || !inc_valid(epoch))
		return -EINVAL;
	dl_ctx_lock(ctx);
	if (ctx->local_slot >= 0) {
		dl_ctx_unlock(ctx);
		return -EBUSY;
	}
	ctx->epoch = epoch;
	ctx->epoch_predrawn = epoch;
	hb_ident_key_follow_epoch(ctx, "adopt");   /* under the lock key_live_elsewhere reads it under */
	dl_ctx_unlock(ctx);
	mxfs_pal_log(MXFS_LOG_DEBUG,
		     "disklock: P-BOOT-EPOCH-ADOPTED node=%u epoch=%llu -- the "
		     "resumed bootstrap term's incarnation is this ctx's own",
		     ctx->local_node, (unsigned long long)epoch);
	return 0;
}

int mxfs_disklock_read_record(struct mxfs_disklock_ctx *ctx, int slot,
			      struct mxfs_disklock_heartbeat *out)
{
	if (!ctx || !ctx->dev || !out || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS)
		return -EINVAL;
	return mxfs_pal_bdev_read_prio(ctx->dev, ctx->base_offset +
				       (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE,
				       out, sizeof(*out));
}

/*
 * tcp_death_prove, TCP-DEATH-BOUND N1 (see disklock.h).  The read takes no
 * dl_ctx_lock: the monitor holds that lock across its own priority reads, so
 * waiting on it here would put the TCP grace checker behind the very disk I/O
 * a dead path stalls (D-BEAT-WAITS-ON-CTX-LOCK).  Nothing read here needs it:
 * local_slot, local_node and epoch are fixed for the claim, and the sector is
 * read into a private buffer.
 */
int mxfs_disklock_own_record_fenced(struct mxfs_disklock_ctx *ctx,
				    const char **why)
{
	struct mxfs_disklock_heartbeat *cur;
	int slot, rc;

	if (why)
		*why = "";
	if (!ctx || !ctx->dev)
		return -EINVAL;
	slot = READ_ONCE(ctx->local_slot);
	if (slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS)
		return -ENOENT;
	cur = mxfs_pal_alloc(sizeof(*cur));
	if (!cur)
		return -ENOMEM;
	rc = mxfs_pal_bdev_read_prio(ctx->dev, ctx->base_offset +
				     (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE,
				     cur, sizeof(*cur));
	if (rc < 0) {
		mxfs_pal_free(cur);
		return rc;
	}
	if (hb_own_record(ctx, cur)) {
		rc = 0;
	} else {
		rc = 1;
		if (why) {
			if (cur->magic == MXFS_DISKLOCK_MAGIC &&
			    cur->node_id == ctx->local_node &&
			    cur->flags == MXFS_DISKLOCK_FLAG_RECOVERY_GUARD)
				*why = recov_desc_present(cur) ?
				       "a FENCING descriptor (recovery guard) names this node" :
				       "a fencing intent (recovery guard) names this node";
			else
				*why = hb_foreign_kind(ctx, cur);
		}
	}
	mxfs_pal_free(cur);
	return rc;
}

int mxfs_disklock_reclaim_own_slot(struct mxfs_disklock_ctx *ctx, int slot)
{
	struct mxfs_disklock_heartbeat *hb;
	int rc;

	if (!ctx || !ctx->dev || slot < 0 || slot >= MXFS_DISKLOCK_HB_SLOTS)
		return -EINVAL;
	if (ctx->local_slot >= 0)
		return -EBUSY;
	hb = mxfs_pal_alloc(sizeof(*hb));
	if (!hb)
		return -ENOMEM;
	dl_ctx_lock(ctx);
	rc = mxfs_pal_bdev_read_prio(ctx->dev, ctx->base_offset +
				     (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE,
				     hb, sizeof(*hb));
	if (rc < 0)
		goto out;
	if (!mxfs_hb_feature_bootstrap_pending(hb) || hb_gen_foreign(ctx, hb) ||
	    hb->node_id != ctx->local_node || !inc_eq(hb->epoch, ctx->epoch)) {
		mxfs_pal_log(MXFS_LOG_ERR,
			     "disklock: P-BOOT-RECLAIM-STALE slot=%d flags=%u node=%u "
			     "epoch=%llu pending=%d -- not our ACTIVE|BOOTSTRAP_PENDING "
			     "record under the resumed incarnation (%u/%llu); nothing "
			     "taken", slot, hb->flags, hb->node_id,
			     (unsigned long long)hb->epoch,
			     mxfs_hb_feature_bootstrap_pending(hb) ? 1 : 0,
			     ctx->local_node, (unsigned long long)ctx->epoch);
		rc = -ESTALE;
		goto out;
	}
	ctx->epoch_predrawn = 0;            /* consumed, as the claim would */
	ctx->claim_fresh = false;           /* FULL replay of our own log */
	ctx->bootstrap_pending = true;
	ctx->boot_adopted = true;           /* the same adoption continues */
	ctx->own_prov = hb->prov;           /* the same tenancy continues */
	ctx->local_slot = slot;
	ctx->slice_adopted = false;
	ctx->claim_via_caw = true;
	ctx->hb_img = *hb;
	ctx->hb_img_valid = true;
	{
		uint64_t g;

		/* the same incarnation goes on, so the freeze acknowledgment it
		 * published must not go backwards (disklock.h, mxfs_hb_oblack) */
		if (hb_oblack_read(hb, (uint32_t)slot, &g) && g > ctx->obl_scan_gen) {
			ctx->obl_scan_gen = g;
			ctx->obl_scan_pub = g;
			ctx->obl_scan_pub_valid = true;
		}
	}
	mxfs_pal_log(MXFS_LOG_WARN,
		     "disklock: P-BOOT-RECLAIMED slot %d for node %u epoch=%llu -- "
		     "our own adopted record re-taken for the same-boot resume; "
		     "its slice is FULLY replayed again as our own log",
		     slot, ctx->local_node, (unsigned long long)ctx->epoch);
	rc = slot;
out:
	dl_ctx_unlock(ctx);
	mxfs_pal_free(hb);
	return rc;
}

/* ── (§6.5 shape B): adopt a certified victim slot ── */

bool mxfs_hb_feature_bootstrap_pending(const struct mxfs_disklock_heartbeat *hb)
{
	return hb && hb->magic == MXFS_DISKLOCK_MAGIC &&
	       hb->flags == MXFS_DISKLOCK_FLAG_ACTIVE &&
	       hb->feat.magic == MXFS_HB_FEAT_MAGIC &&
	       (hb->feat.feat_flags & MXFS_HB_FEAT_BOOTSTRAP_PENDING) &&
	       hb->feat.crc32c == hb_feature_crc(hb->fs_gen, hb->node_id,
						 hb->epoch, &hb->feat);
}

void mxfs_disklock_clear_bootstrap_pending(struct mxfs_disklock_ctx *ctx)
{
	if (!ctx)
		return;
	dl_ctx_lock(ctx);
	ctx->bootstrap_pending = false;
	dl_ctx_unlock(ctx);
}

int mxfs_disklock_claim_victim_slot(struct mxfs_disklock_ctx *ctx, int slot,
				    const struct mxfs_recov_desc *expect_desc,
				    uint32_t *old_crc)
{
	struct mxfs_disklock_heartbeat *hb, *expected;
	const struct mxfs_recov_desc *d;
	uint64_t off;
	int rc;

	if (!ctx || !ctx->dev || !expect_desc || slot < 0 ||
	    slot >= MXFS_DISKLOCK_HB_SLOTS)
		return -EINVAL;
	if (ctx->local_slot >= 0)
		return -EBUSY;
	if (!inc_valid(ctx->epoch_predrawn) || ctx->epoch_predrawn != ctx->epoch) {
		mxfs_pal_log(MXFS_LOG_ERR,
			     "disklock: P-BOOT-ADOPT-NO-EPOCH slot=%d -- the adoption "
			     "must run under the pre-drawn bootstrap epoch (ruling "
			     "STOP-SHIP 8); refusing", slot);
		return -EINVAL;
	}
	hb = mxfs_pal_alloc(sizeof(*hb));
	expected = mxfs_pal_alloc(sizeof(*expected));
	if (!hb || !expected) {
		mxfs_pal_free(hb);
		mxfs_pal_free(expected);
		return -ENOMEM;
	}
	off = ctx->base_offset + (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;
	dl_ctx_lock(ctx);
	rc = mxfs_pal_bdev_read_prio(ctx->dev, off, expected, sizeof(*expected));
	if (rc < 0)
		goto out;
	d = recov_desc_of(expected);
	if (expected->flags != MXFS_DISKLOCK_FLAG_RECOVERY_GUARD ||
	    hb_gen_foreign(ctx, expected) || !d ||
	    d->owner_node != ctx->local_node ||
	    !inc_eq(d->owner_epoch, ctx->epoch) ||
	    d->stage < MXFS_RECOV_STAGE_FENCED ||
	    !(d->flags & MXFS_RECOV_F_OWNER_BOOTSTRAP) ||
	    memcmp(d, expect_desc, sizeof(*d)) != 0) {
		mxfs_pal_log(MXFS_LOG_ERR,
			     "disklock: P-BOOT-ADOPT-STALE slot=%d flags=%u desc=%s "
			     "owner=%u/%llu stage=%u -- the sector is not the exact "
			     "guarded image the escrow holds; nothing written",
			     slot, expected->flags, d ? "valid" : "none",
			     d ? d->owner_node : 0,
			     d ? (unsigned long long)d->owner_epoch : 0ULL,
			     d ? d->stage : 0);
		rc = -ESTALE;
		goto out;
	}
	if (old_crc)
		*old_crc = mxfs_pal_crc32c(~0U, expected, sizeof(*expected));

	/* the epoch is consumed exactly once (claim_slot does the same) */
	ctx->epoch_predrawn = 0;
	ctx->claim_fresh = false;           /* FULL replay of the slice */
	ctx->bootstrap_pending = true;
	ctx->boot_adopted = true;
	hb_prov_derive(ctx, expected, false);
	memset(hb, 0, sizeof(*hb));
	hb->magic = MXFS_DISKLOCK_MAGIC;
	hb->flags = MXFS_DISKLOCK_FLAG_ACTIVE;
	hb->node_id = ctx->local_node;
	hb->fs_gen = ctx->fs_gen;
	hb->timestamp_ms = mxfs_pal_time_ms();
	hb->epoch = ctx->epoch;
	hb_feature_fill(ctx, hb);
	hb->prov = ctx->own_prov;
	hb_ident_fill(ctx, hb, (uint32_t)slot);
	rc = mxfs_pal_bdev_compare_and_write(ctx->dev, off, expected, hb);
	rc = hb_dbg_claim_answer_lost("bootstrap-adopt", slot, rc);
	if (hb_caw_rc_unknown(rc)) {
		/* decided from the slot (A CLAIM WHOSE ANSWER IS AN OUTCOME
		 * UNKNOWN); an unread slot keeps the error, and this mount
		 * adopts nothing */
		bool unknown;

		rc = hb_claim_outcome(ctx, "bootstrap-adopt", off, expected, hb, slot,
				      rc, &unknown);
	}
	if (rc == 0) {
		ctx->local_slot = slot;
		ctx->slice_adopted = false;
		ctx->claim_via_caw = true;
		ctx->hb_img = *hb;
		ctx->hb_img_valid = true;
		mxfs_pal_log(MXFS_LOG_WARN,
			     "disklock: P-BOOT-ADOPTED slot %d for node %u epoch=%llu "
			     "-- certified victim slot adopted as this bootstrap "
			     "owner's ACTIVE|BOOTSTRAP_PENDING record; its slice "
			     "will be FULLY replayed as our own log",
			     slot, ctx->local_node, (unsigned long long)ctx->epoch);
		rc = slot;
	} else {
		ctx->bootstrap_pending = false;
		ctx->boot_adopted = false;
		ctx->epoch_predrawn = ctx->epoch;   /* not consumed */
		mxfs_pal_log(MXFS_LOG_ERR,
			     "disklock: P-BOOT-ADOPT-CAS slot=%d rc=%d -- the claim "
			     "CAW did not land; nothing adopted", slot, rc);
	}
out:
	dl_ctx_unlock(ctx);
	mxfs_pal_free(hb);
	mxfs_pal_free(expected);
	return rc;
}
