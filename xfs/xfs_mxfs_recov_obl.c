// SPDX-License-Identifier: GPL-2.0
/*
 * MXFS — real EFI completion for a dead peer's OPEN obligation case
 * (D-FOREIGN-SLICE-INTENTS-ABANDONED, 0.85.0; the TCP custody model in
 * docs/dlm-protocol.md "Item 5").
 *
 * The custodian is the survivor holding the recovery execution lease for a
 * victim whose descriptor is durably at IMAGES_REPLAYED with an OPEN
 * obligation record: the victim's base images are replayed and home (nobody
 * re-replays past that milestone), the dead node's grants are retired, and
 * the AGs in the record's mask are frozen on every live node against every
 * ordinary acquire (xfs_mxfs_dlm.c, the obligation freeze).  What is owed is
 * the free of every extent an open EFI named: the victim logged the intent,
 * unmapped the extent from its file, and died before the done transaction
 * that would have inserted it into the bnobt.
 *
 * Per extent, in the list's canonical (agno, agbno) order, ONE bounded live
 * transaction on this node: read the AGF, query the bnobt over the extent:
 *   EMPTY  — still allocated: free it directly (xfs_free_ag_extent, owner
 *            unknown, no reservation, busy-extent bookkeeping kept), commit.
 *            No replacement EFI, no deferred work, no roll.
 *   FULL   — already free: skip.  Safe ONLY because the freeze never
 *            lapsed: the only writer that could have freed it is a prior
 *            custodian whose committed free was replayed home before this
 *            case resumed (the worker's takeover dependency), and nobody
 *            could have re-allocated it since.
 *   SPARSE — partially free: neither answer is safe; the case goes TERMINAL
 *            (OBLIGATION_UNRECONCILABLE over the record's AG mask) and the
 *            quarantine takes over from the freeze.
 * After the last extent the log is forced, the allocation metadata is
 * destaged home and the device flushed, then the completion proof is made
 * durable and OBLIGATIONS_DONE advanced in one compare-and-write.  Only then
 * does the ladder release anything.
 *
 * Re-runs.  Any failure returns the case to the worker, which runs it again
 * over the same durable list, and a custodian that dies leaves it to a
 * successor (which replays the dead custodian's slice first).  EMPTY cannot
 * tell an extent never freed from one freed and then allocated again, and the
 * engine's own later transactions can allocate one it freed: the freelist
 * refill of extent k+1's transaction, or a btree split, may take extent k's
 * blocks.  So each extent's completion is made durable before the next
 * transaction begins (docs/rulings/caw-open-efi-completion-sole-writer-and-
 * reuse.md): its transaction commits, the log is forced, and the per-extent
 * progress record (recov_obl_done.h) names it.  A re-run skips every recorded
 * entry without consulting the btrees; only the entry in flight at the
 * failure is decided by EMPTY/FULL, which is safe because nothing ran after
 * its transaction.
 */
#include <linux/delay.h>
#include <linux/kthread.h>
#include <linux/moduleparam.h>
#include "xfs_platform.h"
#include "xfs_fs.h"
#include "xfs_shared.h"
#include "xfs_format.h"
#include "xfs_log_format.h"
#include "xfs_trans_resv.h"
#include "xfs_bit.h"
#include "xfs_mount.h"
#include "xfs_btree.h"
#include "xfs_alloc.h"
#include "xfs_alloc_btree.h"
#include "xfs_rmap.h"
#include "xfs_extent_busy.h"
#include "xfs_trans.h"
#include "xfs_log.h"
#include "xfs_error.h"
#include "xfs_ag.h"
#include "xfs_mxfs_dlm.h"
#include "../dlm/v5_mount.h"
#include "../dlm/disklock.h"	/* MXFS_OBL_* observer states */
#include "../dlm/recov_obl.h"
#include "../dlm/recov_obl_done.h"

/* the custodian's wait for a quiet AG: one transaction time, budgeted like
 * a dead holder's frozen grant */
#define MXFS_OBL_QUIESCE_MS	120000u

/*
 * TEST ONLY (kill-the-custodian lap): a one-shot hold, in ms, taken after
 * the FIRST extent's transaction has committed and before the second is
 * begun.  The harness destroys the custodian inside the hold, so the
 * successor finds one extent already freed (FULL) and the rest still
 * allocated (EMPTY) over the same durable list.  Consumed on use.
 */
static int mxfs_dbg_obl_engine_hold_ms;
module_param_named(dbg_obl_engine_hold_ms, mxfs_dbg_obl_engine_hold_ms, int, 0644);
MODULE_PARM_DESC(dbg_obl_engine_hold_ms,
	"TEST: one-shot hold (ms) inside the obligation engine after the first extent commits");

/*
 * The per-extent progress record (the re-run safety above).  1, the default:
 * after each extent's transaction the log is forced and the entry recorded
 * before the next transaction begins, and a re-run skips every recorded
 * entry.  0 is the measurement control only: every run re-decides every entry
 * from the free-space btrees, which is the double free the record exists to
 * prevent.
 */
static int mxfs_obl_progress_enable = 1;
module_param_named(obl_progress_enable, mxfs_obl_progress_enable, int, 0644);
MODULE_PARM_DESC(obl_progress_enable,
	"1 (default): record each completed obligation extent durably before the next one, so a re-run never re-decides it; 0: measurement control only");

/*
 * The settle of a handed case before this mount's own log recovery
 * (mxfs_recov_obl_settle).  1, the default: the mount's barrier settles every
 * OPEN case it hands to the post-mount worker and lifts this node's freeze
 * for it, so this node's own intent recovery and unlinked processing in the
 * case's AGs do not wait on a freeze only the post-mount engine lifts.  0 is
 * the measurement control: the freeze stays through the mount.
 */
int mxfs_obl_settle_enable = 1;
module_param_named(obl_settle_enable, mxfs_obl_settle_enable, int, 0644);
MODULE_PARM_DESC(obl_settle_enable,
	"1 (default): settle a handed obligation case before the mount's own log recovery and lift this node's freeze for it; 0: measurement control only");

/*
 * The settle's second part.  On the bootstrap path the barrier hands a case
 * with no freeze installed yet; the disklock monitor installs it from the
 * case's sector a few hundred ms later, inside the mount, and that freeze then
 * holds this node's own log recovery.  1, the default: a settle that finds
 * nothing installed marks the case settled anyway (mxfs_oblf_settle), so the
 * monitor's install of it is suppressed until the worker takes the case up.
 * 0 is the measurement control: nothing is marked and the late freeze stands.
 */
static int mxfs_obl_settle_uninstalled = 1;
module_param_named(obl_settle_uninstalled, mxfs_obl_settle_uninstalled, int,
		   0644);
MODULE_PARM_DESC(obl_settle_uninstalled,
	"1 (default): a settle that finds no freeze installed yet marks the case settled so the monitor's later install of it is suppressed; 0: measurement control only");

/*
 * TEST ONLY: the re-run positive control.  dbg_obl_engine_reuse=1 (one-shot):
 * after entry 0 completes EMPTY->freed, force the log so the free is no longer
 * busy, then take exactly that extent onto the AGFL in a transaction of the
 * engine's own, as a freelist refill in a later completion transaction can
 * (mxfs_dbg_alloc_agfl_exact).  dbg_obl_engine_rerun_after=N (one-shot): after
 * entry N-1 completes, end the run with -EAGAIN so the worker runs the case
 * again from the durable list.  Both armed with obl_progress_enable=0: the
 * re-run reads entry 0 EMPTY (it is on the AGFL) and frees it a second time,
 * one block both on the AGFL and in the free-space btrees.
 */
static int mxfs_dbg_obl_engine_reuse;
module_param_named(dbg_obl_engine_reuse, mxfs_dbg_obl_engine_reuse, int, 0644);
MODULE_PARM_DESC(dbg_obl_engine_reuse,
	"TEST: one-shot: after entry 0 is freed, put exactly that extent on the AGFL");
static int mxfs_dbg_obl_engine_rerun_after;
module_param_named(dbg_obl_engine_rerun_after, mxfs_dbg_obl_engine_rerun_after,
		   int, 0644);
MODULE_PARM_DESC(dbg_obl_engine_rerun_after,
	"TEST: one-shot: after entry N-1 completes, end the run with -EAGAIN so the case is re-run");

/*
 * TEST ONLY (the freeze proof's positive control,
 * docs/rulings/obligation-freeze-scan-acknowledgment.md).
 * dbg_obl_prog_fail_after=N (one-shot): entry N-1's free commits and is forced
 * to the log, and its progress record is then not written: the run ends as a
 * failed progress write does, with the entry freed, durable and unrecorded, and
 * the AG given back at the commit.  The re-run decides that entry again.
 */
static int mxfs_dbg_obl_prog_fail_after;
module_param_named(dbg_obl_prog_fail_after, mxfs_dbg_obl_prog_fail_after, int,
		   0644);
MODULE_PARM_DESC(dbg_obl_prog_fail_after,
	"TEST: one-shot: entry N-1's progress record is not written and the run ends as a failed progress write");

/*
 * TEST ONLY (tests/obl_join_proof_lap.sh).  dbg_obl_proof_hold_ms=N
 * (one-shot): the next run that has an extent left to decide holds after
 * installing its own freeze and before its freeze proof, for at most N ms or
 * until dbg_obl_proof_release is written nonzero (the release is cleared
 * when the hold begins).  The harness puts a joining node inside its
 * admission barrier during the hold, so the proof that follows meets it
 * there.  Nothing is freed during the hold.
 */
static int mxfs_dbg_obl_proof_hold_ms;
module_param_named(dbg_obl_proof_hold_ms, mxfs_dbg_obl_proof_hold_ms, int, 0644);
MODULE_PARM_DESC(dbg_obl_proof_hold_ms,
	"TEST: one-shot: hold the next obligation run before its freeze proof for at most N ms");
static int mxfs_dbg_obl_proof_release;
module_param_named(dbg_obl_proof_release, mxfs_dbg_obl_proof_release, int, 0644);
MODULE_PARM_DESC(dbg_obl_proof_release,
	"TEST: nonzero ends a dbg_obl_proof_hold_ms hold");

/*
 * Decide an extent before refilling the freelist for it.  A run that ended
 * after an entry's free committed and before its progress record (a failed
 * log force or record write, or the completer's death) leaves that entry to
 * be decided again by the next run, the extent free.  That run's first
 * transaction is the entry's own, and a freelist refill made before the
 * decision can take exactly that free extent onto the AGFL (a one-block refill
 * takes a one-block free extent as readily as any), after which the decision
 * reads it EMPTY and frees it a second time: one block on the AGFL and free.
 * 1, the default: the decision is made first, under the same AG grant and
 * transaction; FULL skips both the refill and the free, and an EMPTY extent is
 * still allocated, so the refill that precedes its free cannot take it.  0 is
 * the measurement control: refill, then decide, as before.
 */
static int mxfs_obl_decide_first = 1;
module_param_named(obl_decide_first, mxfs_obl_decide_first, int, 0644);
MODULE_PARM_DESC(obl_decide_first,
	"1 (default): decide an obligation extent before refilling the freelist for it; 0: measurement control only");

/*
 * TEST ONLY (obl_decide_first's positive control).  dbg_obl_refill_takes_entry
 * =1 (one-shot): the first freelist refill the engine makes while the entry it
 * serves is free takes exactly that extent onto the AGFL
 * (mxfs_dbg_alloc_agfl_exact), the choice a size-based refill can make.
 */
static int mxfs_dbg_obl_refill_takes_entry;
module_param_named(dbg_obl_refill_takes_entry, mxfs_dbg_obl_refill_takes_entry,
		   int, 0644);
MODULE_PARM_DESC(dbg_obl_refill_takes_entry,
	"TEST: one-shot: the next obligation freelist refill made while its entry is free takes exactly that extent onto the AGFL");

/*
 * The case's claim on its AGs before its first free (dlm/recov_obl_done.h,
 * THE CLAIM).  The engine task is exempt from every obligation freeze, so a
 * second case's engine sharing an AG could take an extent the first case
 * freed and has not recorded yet, and the first case's re-run would read it
 * EMPTY and free it a second time: two cases on one custodian, a custodian
 * whose death leaves its own case to the successor that also takes over the
 * case it was completing, or two custodians.  With the claim at most one case
 * frees in an AG until it completes, across custodian deaths.  1, the default;
 * 0 is the measurement control only (no claim is made or checked).
 */
static int mxfs_obl_claim = 1;
module_param_named(obl_claim, mxfs_obl_claim, int, 0644);
MODULE_PARM_DESC(obl_claim,
	"1 (default): an obligation case claims its AGs durably before its first free and waits while another case holds a claim on one of them; 0: measurement control only");

/*
 * TEST ONLY (obl_claim's positive control).  dbg_obl_refill_takes_other=1
 * (one-shot): the extent dbg_obl_prog_fail_after left freed and unrecorded is
 * taken onto the AGFL (mxfs_dbg_alloc_agfl_exact) by the first freelist refill
 * an engine run makes for ANOTHER slot's case in that extent's AG while the
 * extent is still unrecorded and free -- the choice a size-based refill of a
 * second case sharing the AG can make.
 */
static int mxfs_dbg_obl_refill_takes_other;
module_param_named(dbg_obl_refill_takes_other, mxfs_dbg_obl_refill_takes_other,
		   int, 0644);
MODULE_PARM_DESC(dbg_obl_refill_takes_other,
	"TEST: one-shot: the next obligation freelist refill another case makes in the AG of an unrecorded free left by dbg_obl_prog_fail_after takes exactly that extent onto the AGFL");

/* The unrecorded free dbg_obl_prog_fail_after left.  Only the reap worker
 * runs the engine, so only that worker reads or writes it. */
static struct {
	struct xfs_mount	*mp;
	unsigned int		slot;
	xfs_agnumber_t		agno;
	xfs_agblock_t		agbno;
	xfs_extlen_t		len;
} mxfs_dbg_obl_inflight;

/*
 * TEST ONLY, write-only: "agno:agbno:len", or "slot:S" / "slot:S:hold".  This
 * node takes exactly that extent onto the AGFL in a transaction of its own,
 * through the ordinary blocking AG acquire -- the one a peer's allocation
 * takes, so an obligation freeze installed here makes it wait.  The write
 * returns at once and the take runs in a thread of its own (see the set
 * callback below); the outcome is the P-OBL-DBG-PEER-TAKE line, written when
 * the take has committed and been forced to the log, or failed (an argument
 * that names nothing takeable says P-OBL-DBG-PEER-TAKE-REFUSED).  It is how a
 * peer that has not
 * installed a case's freeze allocates an extent the custodian has just freed.
 * "slot:S" takes entry 0 of slot S's OPEN obligation list, read from the
 * durable list before anything is freed (P-OBL-DBG-PEER-TAKE-RESOLVE).  With
 * ":hold" the acquire is held after its freeze check and before it asks for
 * the grant until dbg_ag_postcheck_release is written (xfs_mxfs_ag_lock.c):
 * an acquire admitted before the freeze landed, granted after the custodian
 * freed the extent (oblf_admit_recheck's control).
 */
static int
mxfs_dbg_obl_peer_take_run(
	const char		*val)
{
	struct xfs_mount	*mp = READ_ONCE(mxfs_dbg_mp);
	struct xfs_perag	*pag;
	struct xfs_trans	*tp;
	struct xfs_buf		*agbp = NULL;
	unsigned int		agno, agbno, len, slot;
	unsigned long		t0 = jiffies;
	bool			hold = false;
	int			error;

	if (sscanf(val, "slot:%u", &slot) == 1) {
		struct mxfs_recov_obl	rec;
		struct mxfs_recov_obl_ext *ext;
		uint32_t		count = 0;
		uint64_t		vepoch = 0;

		if (!mp || !mp->m_mxfs_dlm || slot >= 64)
			return -ENODEV;
		hold = strstr(val, ":hold") != NULL;
		ext = kvcalloc(MXFS_RECOV_OBL_MAX_EXTENTS, sizeof(*ext),
			       GFP_KERNEL);
		if (!ext)
			return -ENOMEM;
		error = mxfs_v5_dlm_recovery_read_obl(mp->m_mxfs_dlm, (int)slot,
						      &rec, ext, &count, &vepoch);
		if (error || !count || !mxfs_recov_obl_is_open(&rec)) {
			xfs_alert(mp,
	"MXFS: P-OBL-DBG-PEER-TAKE-RESOLVE slot=%u rc=%d count=%u open=%d -- TEST: no OPEN list to take entry 0 from; nothing taken",
				  slot, error, count,
				  error ? 0 : (mxfs_recov_obl_is_open(&rec) ? 1 : 0));
			kvfree(ext);
			return error ? error : -ENOENT;
		}
		agno = ext[0].agno;
		agbno = XFS_FSB_TO_AGBNO(mp, ext[0].fsbno);
		len = ext[0].len;
		kvfree(ext);
		xfs_alert(mp,
	"MXFS: P-OBL-DBG-PEER-TAKE-RESOLVE slot=%u entry 0 agno=%u agbno=%u len=%u hold=%d -- TEST: the take targets the case's first extent",
			  slot, agno, agbno, len, hold ? 1 : 0);
	} else if (sscanf(val, "%u:%u:%u", &agno, &agbno, &len) != 3 || !len) {
		return -EINVAL;
	}
	if (!mp || !mp->m_mxfs_dlm || agno >= mp->m_sb.sb_agcount ||
	    (uint64_t)agbno + len > mp->m_sb.sb_agblocks)
		return -ENODEV;
	pag = xfs_perag_get(mp, agno);
	if (!pag)
		return -EINVAL;
	xfs_alert(mp,
	"MXFS: P-OBL-DBG-PEER-TAKE-BEGIN agno=%u agbno=%u len=%u frozen=%d -- TEST: taking exactly this extent onto the AGFL through the ordinary blocking AG acquire",
		  agno, agbno, len, mxfs_oblf_covers_agno(mp, agno) ? 1 : 0);
	error = xfs_trans_alloc(mp, &M_RES(mp)->tr_itruncate, 0, 0, 0, &tp);
	if (error)
		goto out;
	if (hold)
		WRITE_ONCE(mxfs_dbg_ag_postcheck_task, current);
	error = mxfs_ag_dlm_lock(mp, pag);
	/* an acquire that ended before its freeze check never consumed it */
	if (hold && READ_ONCE(mxfs_dbg_ag_postcheck_task) == current)
		WRITE_ONCE(mxfs_dbg_ag_postcheck_task, NULL);
	if (error)
		goto cancel;
	error = xfs_alloc_read_agf(pag, tp, 0, &agbp);
	if (!error)
		error = mxfs_dbg_alloc_agfl_exact(tp, pag, agbp, agbno, len);
	if (error) {
		mxfs_ag_dlm_unlock(mp, pag);
		goto cancel;
	}
	mxfs_ag_dlm_unlock_deferred(tp, pag);
	error = xfs_trans_commit(tp);
	if (!error)
		error = xfs_log_force(mp, XFS_LOG_SYNC);
	goto out;
cancel:
	xfs_trans_cancel(tp);
out:
	xfs_alert(mp,
	"MXFS: P-OBL-DBG-PEER-TAKE agno=%u agbno=%u len=%u rc=%d wait_ms=%u -- TEST: %s",
		  agno, agbno, len, error, jiffies_to_msecs(jiffies - t0),
		  error ? "the extent was not taken" :
			  "the extent is on this node's AGFL, committed and forced");
	xfs_perag_put(pag);
	return 0;
}

static int
mxfs_dbg_obl_peer_take_thread(
	void			*data)
{
	char			*val = data;
	struct xfs_mount	*mp = READ_ONCE(mxfs_dbg_mp);
	int			rc = mxfs_dbg_obl_peer_take_run(val);

	if (rc && mp)
		xfs_alert(mp,
	"MXFS: P-OBL-DBG-PEER-TAKE-REFUSED arg=%s rc=%d -- TEST: nothing taken",
			  val, rc);
	kfree(val);
	return 0;
}

/*
 * The take runs in a thread of its own: a parameter's set callback runs under
 * the module's parameter lock, so a take that waits on a freeze or on the
 * post-check hold would hold every other mxfs parameter read and write on this
 * node behind it -- including dbg_ag_postcheck_release, the write that ends
 * the hold (olgc1b: the observer's release on P timed out behind the held
 * take).  The outcome is the P-OBL-DBG-PEER-TAKE line.
 */
static int
mxfs_dbg_obl_peer_take_set(
	const char		*val,
	const struct kernel_param *kp)
{
	struct task_struct	*t;
	char			*copy = kstrndup(val, 64, GFP_KERNEL);

	if (!copy)
		return -ENOMEM;
	strim(copy);
	t = kthread_run(mxfs_dbg_obl_peer_take_thread, copy, "mxfs_dbg_take");
	if (IS_ERR(t)) {
		kfree(copy);
		return PTR_ERR(t);
	}
	return 0;
}
static const struct kernel_param_ops mxfs_dbg_obl_peer_take_ops = {
	.set = mxfs_dbg_obl_peer_take_set,
};
module_param_cb(dbg_obl_peer_take, &mxfs_dbg_obl_peer_take_ops, NULL, 0200);
MODULE_PARM_DESC(dbg_obl_peer_take,
	"TEST (write-only): agno:agbno:len -- take exactly that extent onto the AGFL through the ordinary blocking AG acquire");
/*
 * The freeze proof (docs/rulings/obligation-freeze-scan-acknowledgment.md).
 * Before a run's first free the engine installs the case's freeze on this node
 * synchronously and then waits until every other writer that could allocate
 * has installed it too, or is fenced, departed or absent
 * (mxfs_v5_dlm_obl_freeze_proof): a live peer that has not yet scanned the
 * case could otherwise allocate an extent this run frees, and a re-run would
 * read it EMPTY and free it a second time.  1, the default; 0 is the
 * measurement control only (the run frees at once, as before).
 */
static int mxfs_obl_freeze_proof = 1;
module_param_named(obl_freeze_proof, mxfs_obl_freeze_proof, int, 0644);
MODULE_PARM_DESC(obl_freeze_proof,
	"1 (default): before freeing anything of an obligation case, prove every other writer that could allocate holds its freeze; 0: measurement control only");

/*
 * How long the proof may wait.  A live peer acknowledges within about three
 * heartbeat intervals (the count it publishes must move on by two after the
 * first read); the budget is ten.  At the budget nothing has been freed and
 * the case stays OPEN for the worker's next run.
 */
static unsigned int mxfs_obl_freeze_proof_ms = 20000;
module_param_named(obl_freeze_proof_ms, mxfs_obl_freeze_proof_ms, uint, 0644);
MODULE_PARM_DESC(obl_freeze_proof_ms,
	"budget (ms) for the obligation freeze proof before a run frees anything (20000)");

/* per-extent notices are bounded per case; the counters are not */
#define MXFS_OBL_NOTICES	64u

/* the free-space verdict on [agbno, agbno + len), read in this transaction */
static int
mxfs_recov_obl_decide(
	struct xfs_trans	*tp,
	struct xfs_perag	*pag,
	struct xfs_buf		*agbp,
	xfs_agblock_t		agbno,
	xfs_extlen_t		len,
	enum xbtree_recpacking	*outcome)
{
	struct xfs_btree_cur	*cur;
	int			error;

	cur = xfs_bnobt_init_cursor(tp->t_mountp, tp, agbp, pag);
	error = xfs_alloc_has_records(cur, agbno, len, outcome);
	xfs_btree_del_cursor(cur, error);
	return error;
}

/*
 * The freelist refill before a free, with the positive controls of
 * obl_decide_first (armed, a refill made while the entry it serves is free
 * takes exactly that extent onto the AGFL first) and of obl_claim (armed, a
 * refill for another slot's case takes the unrecorded free that
 * dbg_obl_prog_fail_after left in this AG).
 */
static int
mxfs_recov_obl_refill(
	struct xfs_trans	*tp,
	struct xfs_perag	*pag,
	unsigned int		slot,
	xfs_agblock_t		agbno,
	xfs_extlen_t		len,
	struct xfs_buf		**agbpp)
{
	struct xfs_mount	*mp = tp->t_mountp;
	int			take = READ_ONCE(mxfs_dbg_obl_refill_takes_entry);
	int			other = READ_ONCE(mxfs_dbg_obl_refill_takes_other);
	int			error;

	if (other > 0 && mxfs_dbg_obl_inflight.mp == mp &&
	    mxfs_dbg_obl_inflight.slot != slot &&
	    mxfs_dbg_obl_inflight.agno == pag_agno(pag)) {
		struct xfs_buf		*agbp = NULL;
		enum xbtree_recpacking	o = XBTREE_RECPACKING_SPARSE;
		xfs_agblock_t		xbno = mxfs_dbg_obl_inflight.agbno;
		xfs_extlen_t		xlen = mxfs_dbg_obl_inflight.len;

		error = xfs_alloc_read_agf(pag, tp, 0, &agbp);
		if (error)
			return error;
		error = mxfs_recov_obl_decide(tp, pag, agbp, xbno, xlen, &o);
		if (error)
			return error;
		if (o == XBTREE_RECPACKING_FULL &&
		    cmpxchg(&mxfs_dbg_obl_refill_takes_other, other, 0) == other) {
			error = mxfs_dbg_alloc_agfl_exact(tp, pag, agbp, xbno, xlen);
			xfs_alert(mp,
	"MXFS: P-OBL-DBG-REFILL-TAKE-OTHER slot=%u from_slot=%u agno=%u agbno=%u len=%u rc=%d -- TEST: this case's freelist refill took exactly another case's unrecorded free extent",
				  slot, mxfs_dbg_obl_inflight.slot, pag_agno(pag),
				  xbno, xlen, error);
			if (error)
				return error;
		}
	}

	if (take > 0) {
		struct xfs_buf		*agbp = NULL;
		enum xbtree_recpacking	o = XBTREE_RECPACKING_SPARSE;

		error = xfs_alloc_read_agf(pag, tp, 0, &agbp);
		if (error)
			return error;
		error = mxfs_recov_obl_decide(tp, pag, agbp, agbno, len, &o);
		if (error)
			return error;
		if (o == XBTREE_RECPACKING_FULL &&
		    cmpxchg(&mxfs_dbg_obl_refill_takes_entry, take, 0) == take) {
			error = mxfs_dbg_alloc_agfl_exact(tp, pag, agbp, agbno, len);
			xfs_alert(mp,
	"MXFS: P-OBL-DBG-REFILL-TAKE agno=%u agbno=%u len=%u rc=%d -- TEST: this completion's freelist refill took exactly the free extent of the entry it serves",
				  pag_agno(pag), agbno, len, error);
			if (error)
				return error;
		}
	}
	return xfs_free_extent_fix_freelist(tp, pag, agbpp);
}

/*
 * One extent, one transaction.  Returns 0 with *outcome set, or -errno.  A
 * FULL/SPARSE outcome commits the (possibly AGFL-dirtied) transaction rather
 * than cancelling it: xfs_alloc_fix_freelist may legitimately have moved
 * blocks into the freelist, and a dirty cancel is a shutdown.  The decision is
 * made before the refill (obl_decide_first, above).
 */
static int
mxfs_recov_obl_one(
	struct xfs_mount	*mp,
	struct xfs_perag	*pag,
	unsigned int		slot,
	xfs_agblock_t		agbno,
	xfs_extlen_t		len,
	enum xbtree_recpacking	*outcome)
{
	struct xfs_trans	*tp;
	struct xfs_buf		*agbp = NULL;
	int			error;

	error = xfs_trans_alloc(mp, &M_RES(mp)->tr_itruncate, 0, 0, 0, &tp);
	if (error)
		return error;
	/* blocking: the custodian task is exempt from the freeze it holds;
	 * the dead node's grant on this AG is already retired */
	error = mxfs_ag_dlm_lock(mp, pag);
	if (error)
		goto cancel;
	if (READ_ONCE(mxfs_obl_decide_first)) {
		error = xfs_alloc_read_agf(pag, tp, 0, &agbp);
		if (error)
			goto unlock_cancel;
		error = mxfs_recov_obl_decide(tp, pag, agbp, agbno, len, outcome);
		if (error)
			goto unlock_cancel;
		if (*outcome == XBTREE_RECPACKING_EMPTY) {
			error = mxfs_recov_obl_refill(tp, pag, slot, agbno, len,
						      &agbp);
			if (error)
				goto unlock_cancel;
		}
	} else {
		/* the measurement control: refill, then decide */
		error = mxfs_recov_obl_refill(tp, pag, slot, agbno, len, &agbp);
		if (error)
			goto unlock_cancel;
		error = mxfs_recov_obl_decide(tp, pag, agbp, agbno, len, outcome);
		if (error)
			goto unlock_cancel;
	}
	if (*outcome == XBTREE_RECPACKING_EMPTY) {
		error = xfs_free_ag_extent(tp, agbp, agbno, len,
					   &XFS_RMAP_OINFO_ANY_OWNER,
					   XFS_AG_RESV_NONE);
		if (error)
			goto unlock_cancel;
		xfs_extent_busy_insert(tp, pag_group(pag), agbno, len, 0);
	}
	/* the AG grant is released when the transaction is freed, like
	 * every other extent free on this node */
	mxfs_ag_dlm_unlock_deferred(tp, pag);
	return xfs_trans_commit(tp);

unlock_cancel:
	mxfs_ag_dlm_unlock(mp, pag);
cancel:
	xfs_trans_cancel(tp);
	return error;
}

/*
 * TEST ONLY (dbg_obl_engine_reuse): the reuse a later completion
 * transaction's freelist refill can make, made deterministic.  The log is
 * forced first so the extent just freed is no longer busy; the extent then
 * goes onto the AGFL in a transaction of this task (exempt from the freeze it
 * completes), and the log is forced again so a successor would replay it.
 */
static int
mxfs_recov_obl_dbg_reuse(
	struct xfs_mount	*mp,
	struct xfs_perag	*pag,
	xfs_agblock_t		agbno,
	xfs_extlen_t		len)
{
	struct xfs_trans	*tp;
	struct xfs_buf		*agbp = NULL;
	int			error;

	error = xfs_log_force(mp, XFS_LOG_SYNC);
	if (error)
		return error;
	error = xfs_trans_alloc(mp, &M_RES(mp)->tr_itruncate, 0, 0, 0, &tp);
	if (error)
		return error;
	error = mxfs_ag_dlm_lock(mp, pag);
	if (error)
		goto cancel;
	error = xfs_alloc_read_agf(pag, tp, 0, &agbp);
	if (error)
		goto unlock_cancel;
	error = mxfs_dbg_alloc_agfl_exact(tp, pag, agbp, agbno, len);
	if (error)
		goto unlock_cancel;
	mxfs_ag_dlm_unlock_deferred(tp, pag);
	error = xfs_trans_commit(tp);
	if (!error)
		error = xfs_log_force(mp, XFS_LOG_SYNC);
	return error;

unlock_cancel:
	mxfs_ag_dlm_unlock(mp, pag);
cancel:
	xfs_trans_cancel(tp);
	return error;
}

/*
 * The case's claim (dlm/recov_obl_done.h, THE CLAIM).  Every AG lock of the
 * mask is held, taken in ascending order, across the scan and the claim's
 * write: a custodian claiming a case that shares one of those AGs takes the
 * same lock first, so either it reads this claim from the platter or this scan
 * reads its.  The caller is the custodian task (m_mxfs_oblf_task), so the
 * acquires do not wait on the obligation freezes of these AGs.  Returns 0 with
 * the claim durable and set in *prog, -EINPROGRESS when another case holds a
 * claim on one of the AGs (*blocker names its slot), or -errno (nothing
 * claimed).
 */
static int
mxfs_recov_obl_claim(
	struct xfs_mount		*mp,
	unsigned int			slot,
	uint64_t			mask,
	struct mxfs_rman_obl_prog	*prog,
	int				*blocker)
{
	struct mxfs_v5_dlm		*dlm = mp->m_mxfs_dlm;
	struct xfs_perag		**held;
	unsigned int			agno, nheld = 0, j;
	int				rc = 0;

	*blocker = -1;
	held = kcalloc(64, sizeof(*held), GFP_KERNEL);
	if (!held)
		return -ENOMEM;
	for (agno = 0; agno < 64; agno++) {
		struct xfs_perag	*pag;

		if (!(mask & (1ULL << agno)))
			continue;
		pag = agno < mp->m_sb.sb_agcount ? xfs_perag_get(mp, agno) : NULL;
		if (!pag) {
			rc = -EFSCORRUPTED;
			break;
		}
		rc = mxfs_ag_dlm_lock(mp, pag);
		if (rc) {
			xfs_perag_put(pag);
			break;
		}
		held[nheld++] = pag;
	}
	if (!rc)
		rc = mxfs_v5_dlm_recovery_obl_claim_scan(dlm, (int)slot, mask,
							 blocker);
	if (!rc) {
		prog->flags |= MXFS_RMAN_OBL_PROG_F_CLAIMED;
		rc = mxfs_v5_dlm_recovery_obl_prog_write(dlm, (int)slot, prog);
		if (rc)
			prog->flags &= ~MXFS_RMAN_OBL_PROG_F_CLAIMED;
	} else if (rc == -EBUSY) {
		rc = -EINPROGRESS;
	}
	for (j = nheld; j > 0; j--) {
		mxfs_ag_dlm_unlock(mp, held[j - 1]);
		xfs_perag_put(held[j - 1]);
	}
	kfree(held);
	return rc;
}

int
mxfs_recov_obl_complete(
	struct xfs_mount		*mp,
	unsigned int			slot)
{
	struct mxfs_v5_dlm		*dlm = mp->m_mxfs_dlm;
	struct mxfs_recov_obl		rec;
	struct mxfs_recov_obl_ext	*ext = NULL;
	struct mxfs_rman_obl_done	*proof = NULL;
	struct mxfs_rman_obl_prog	*prog = NULL;
	struct xfs_perag		*pag = NULL;
	uint32_t			count = 0, i, notices = 0, start = 0;
	uint32_t			n_empty = 0, n_full = 0;
	uint64_t			victim_epoch = 0;
	xfs_agnumber_t			cur_agno = NULLAGNUMBER;
	unsigned long			t0 = jiffies;
	bool				progress =
		READ_ONCE(mxfs_obl_progress_enable) != 0;
	int				rc;

	if (!dlm || slot >= 64)
		return -EINVAL;
	ext = kvcalloc(MXFS_RECOV_OBL_MAX_EXTENTS, sizeof(*ext), GFP_KERNEL);
	proof = kzalloc(sizeof(*proof), GFP_KERNEL);
	prog = kzalloc(sizeof(*prog), GFP_KERNEL);
	if (!ext || !proof || !prog) {
		rc = -ENOMEM;
		goto out;
	}
	/* the victim epoch from the sector the record is read from: the case key
	 * this node's freeze is installed under */
	rc = mxfs_v5_dlm_recovery_read_obl(dlm, (int)slot, &rec, ext, &count,
					   &victim_epoch);
	if (rc) {
		xfs_alert(mp,
	"MXFS: P-OBL-ENGINE-READ slot=%u rc=%d -- the obligation record/list did not read back valid; nothing completed (the ladder holds the case)",
			  slot, rc);
		rc = rc < 0 ? rc : -EPROTO;
		goto out;
	}
	if (!mxfs_recov_obl_is_open(&rec) || count != rec.count ||
	    (rec.flags & MXFS_RECOV_OBL_F_FSWIDE)) {
		xfs_alert(mp,
	"MXFS: P-OBL-ENGINE-NOTOPEN slot=%u flags=0x%x count=%u/%u -- not a completable OPEN case; nothing completed",
			  slot, rec.flags, count, rec.count);
		rc = -EPROTO;
		goto out;
	}
	/*
	 * Feature gate: an EFI on a filesystem with reverse mapping or
	 * reference counting names owner and refcount work this completion
	 * does not perform; mkfs_mxfs never sets those bits, and a volume
	 * that carries them is refused terminally rather than half-completed.
	 */
	if (xfs_has_rmapbt(mp) || xfs_has_reflink(mp)) {
		xfs_alert(mp,
	"MXFS: P-OBL-ENGINE-FEATURE slot=%u rmapbt=%d reflink=%d -- this completion is defined for FINOBT-only geometry; publishing a TERMINAL outcome over ag_mask=0x%llx",
			  slot, xfs_has_rmapbt(mp) ? 1 : 0,
			  xfs_has_reflink(mp) ? 1 : 0,
			  (unsigned long long)rec.obl_ag_mask);
		goto terminal;
	}
	/* the list validated against the header's geometry; re-check it
	 * against the MOUNTED geometry, which is the one the frees use */
	for (i = 0; i < count; i++) {
		if (ext[i].agno >= mp->m_sb.sb_agcount || ext[i].len == 0 ||
		    (uint64_t)XFS_FSB_TO_AGBNO(mp, ext[i].fsbno) + ext[i].len >
			    mp->m_sb.sb_agblocks ||
		    XFS_FSB_TO_AGNO(mp, ext[i].fsbno) != ext[i].agno ||
		    (i && (ext[i].agno < ext[i - 1].agno ||
			   (ext[i].agno == ext[i - 1].agno &&
			    XFS_FSB_TO_AGBNO(mp, ext[i].fsbno) <
			    XFS_FSB_TO_AGBNO(mp, ext[i - 1].fsbno) +
			    ext[i - 1].len)))) {
			xfs_alert(mp,
	"MXFS: P-OBL-ENGINE-GEOM slot=%u entry %u fsbno=%llu agno=%u len=%u -- outside the mounted geometry or non-canonical; publishing a TERMINAL outcome",
				  slot, i, (unsigned long long)ext[i].fsbno,
				  ext[i].agno, ext[i].len);
			goto terminal;
		}
	}

	/*
	 * Resume from the durable progress record: its entries are complete and
	 * are never decided again from the free-space btrees (a recorded extent
	 * may since have been allocated by the engine's own refill, so EMPTY
	 * would be a second free).  A record that cannot be read decides
	 * nothing: the case stays OPEN and retries.
	 */
	if (progress) {
		rc = mxfs_v5_dlm_recovery_obl_prog_read(dlm, (int)slot, prog);
		if (rc == 0) {
			start = prog->done;
			n_empty = prog->n_empty;
			n_full = prog->n_full;
			for (i = 0; i < start; i++)
				if (mxfs_rman_obl_prog_bit(prog, i))
					mxfs_rman_obl_done_set(proof, i);
			xfs_notice(mp,
	"MXFS: P-OBL-PROGRESS-RESUME slot=%u done=%u/%u n_empty=%u n_full=%u seq=%llu completer=%u/%llu -- the recorded entries are complete and are not decided again",
				   slot, start, count, n_empty, n_full,
				   (unsigned long long)prog->seq,
				   prog->completer_node,
				   (unsigned long long)prog->completer_epoch);
		} else if (rc == -ENOENT) {
			memset(prog, 0, sizeof(*prog));
		} else {
			xfs_alert(mp,
	"MXFS: P-OBL-PROGRESS-READ-FAIL slot=%u rc=%d -- the progress record did not read back; nothing decided, the case stays OPEN and retries",
				  slot, rc);
			rc = rc < 0 ? rc : -EIO;
			goto out;
		}
	}

	/*
	 * The case's freeze on this node before anything is freed: installed
	 * synchronously from the record just read (a case this mount settled
	 * before its own log recovery is taken up again) and checked to cover
	 * exactly this case, because this node's other tasks allocate too.  Then,
	 * with any extent left to decide, the proof that every other writer that
	 * could allocate holds it as well.
	 */
	mxfs_oblf_unsettle(mp, (int)slot);
	(void)mxfs_oblf_note(mp, (int)slot, MXFS_OBL_OPEN, 0, victim_epoch,
			     rec.pub_seq, rec.obl_ag_mask, false, 0);
	if (!mxfs_oblf_holds_case(mp, (int)slot, victim_epoch, rec.pub_seq,
				  rec.obl_ag_mask)) {
		xfs_alert(mp,
	"MXFS: P-OBL-ENGINE-NOFREEZE slot=%u victim_epoch=%llu seq=%u ag_mask=0x%llx -- this node's freeze does not hold the case; nothing freed, the case stays OPEN and retries",
			  slot, (unsigned long long)victim_epoch, rec.pub_seq,
			  (unsigned long long)rec.obl_ag_mask);
		rc = -EAGAIN;
		goto out;
	}
	/*
	 * The claim before the first free (dlm/recov_obl_done.h, THE CLAIM).  A
	 * case that holds it already (a re-run, or a successor taking the case
	 * over) goes on; one that another case's claim blocks frees nothing and
	 * is tried again soon.  The claim needs the progress record it lives in.
	 */
	if (start < count && progress && READ_ONCE(mxfs_obl_claim) &&
	    !(prog->flags & MXFS_RMAN_OBL_PROG_F_CLAIMED)) {
		unsigned long	c0 = jiffies;
		int		blocker = -1;

		WRITE_ONCE(mp->m_mxfs_oblf_task, current);
		rc = mxfs_recov_obl_claim(mp, slot, rec.obl_ag_mask, prog,
					  &blocker);
		WRITE_ONCE(mp->m_mxfs_oblf_task, NULL);
		if (rc == -EINPROGRESS) {
			xfs_notice(mp,
	"MXFS: P-OBL-CLAIM-WAIT slot=%u by_slot=%d ag_mask=0x%llx done=%u/%u -- another OPEN case holds its claim on an AG of this one; nothing freed, the case is tried again in %u ms",
				   slot, blocker,
				   (unsigned long long)rec.obl_ag_mask, start,
				   count, MXFS_OBL_CLAIM_RETRY_MS);
			goto out;
		}
		if (rc) {
			xfs_alert(mp,
	"MXFS: P-OBL-CLAIM-FAIL slot=%u rc=%d at_slot=%d ag_mask=0x%llx -- the claim is not durable; nothing freed, the case stays OPEN and retries",
				  slot, rc, blocker,
				  (unsigned long long)rec.obl_ag_mask);
			goto out;
		}
		xfs_notice(mp,
	"MXFS: P-OBL-CLAIM slot=%u ag_mask=0x%llx done=%u/%u wall_ms=%u -- the case holds its claim on its AGs; no other case may free in them until it completes",
			   slot, (unsigned long long)rec.obl_ag_mask, start, count,
			   jiffies_to_msecs(jiffies - c0));
	} else if (start < count && !READ_ONCE(mxfs_obl_claim)) {
		xfs_alert(mp,
	"MXFS: P-OBL-CLAIM-OFF slot=%u ag_mask=0x%llx done=%u/%u -- obl_claim=0 (measurement control): freeing without a claim on the case's AGs",
			  slot, (unsigned long long)rec.obl_ag_mask, start, count);
	}
	if (start < count) {
		int	ph = READ_ONCE(mxfs_dbg_obl_proof_hold_ms);

		if (ph > 0 && cmpxchg(&mxfs_dbg_obl_proof_hold_ms, ph, 0) == ph) {
			unsigned long	h0 = jiffies;
			unsigned long	hend = h0 + msecs_to_jiffies(ph);

			WRITE_ONCE(mxfs_dbg_obl_proof_release, 0);
			xfs_alert(mp,
	"MXFS: P-OBL-DBG-PROOF-HOLD slot=%u start=%u count=%u hold_ms=%d -- TEST: the run holds before its freeze proof until released",
				  slot, start, count, ph);
			while (!READ_ONCE(mxfs_dbg_obl_proof_release) &&
			       time_before(jiffies, hend) && !xfs_is_shutdown(mp))
				msleep(100);
			xfs_alert(mp,
	"MXFS: P-OBL-DBG-PROOF-HOLD-END slot=%u held_ms=%u released=%d",
				  slot, jiffies_to_msecs(jiffies - h0),
				  READ_ONCE(mxfs_dbg_obl_proof_release) ? 1 : 0);
		}
	}
	if (start < count && READ_ONCE(mxfs_obl_freeze_proof)) {
		uint64_t	unproven = 0;

		rc = mxfs_v5_dlm_obl_freeze_proof(dlm, (int)slot,
						  READ_ONCE(mxfs_obl_freeze_proof_ms),
						  &unproven);
		if (rc) {
			xfs_alert(mp,
	"MXFS: P-OBL-ENGINE-UNPROVEN slot=%u rc=%d unproven=0x%llx start=%u count=%u -- a writer that could allocate is not proven to hold the case's freeze; nothing freed, the case stays OPEN and retries",
				  slot, rc, (unsigned long long)unproven, start,
				  count);
			rc = (rc == -EAGAIN || rc == -ESHUTDOWN) ? -EAGAIN : rc;
			goto out;
		}
	} else if (start < count) {
		xfs_alert(mp,
	"MXFS: P-OBL-ENGINE-PROOF-OFF slot=%u start=%u count=%u -- obl_freeze_proof=0 (measurement control): freeing without proving that the other writers hold the case's freeze",
			  slot, start, count);
	}

	xfs_notice(mp,
	"MXFS: P-OBL-ENGINE-START slot=%u count=%u start=%u ag_mask=0x%llx seq=%u progress=%d -- completing the dead peer's open EFI extents in live transactions",
		   slot, count, start, (unsigned long long)rec.obl_ag_mask,
		   rec.pub_seq, progress ? 1 : 0);
	WRITE_ONCE(mp->m_mxfs_oblf_task, current);

	for (i = start; i < count; i++) {
		enum xbtree_recpacking	outcome = XBTREE_RECPACKING_SPARSE;
		xfs_agblock_t		agbno = XFS_FSB_TO_AGBNO(mp, ext[i].fsbno);

		if (xfs_is_shutdown(mp)) {
			rc = -EIO;
			goto out_task;
		}
		if (ext[i].agno != cur_agno) {
			if (pag)
				xfs_perag_put(pag);
			pag = xfs_perag_get(mp, ext[i].agno);
			if (!pag) {
				rc = -EFSCORRUPTED;
				goto out_task;
			}
			cur_agno = ext[i].agno;
			/* no ordinary holder may be inside the AG when the
			 * first completion transaction commits (the freeze
			 * keeps new ones out; existing ones drain) */
			rc = mxfs_ag_dlm_quiesce_wait(mp, pag,
						      MXFS_OBL_QUIESCE_MS);
			if (rc) {
				xfs_alert(mp,
	"MXFS: P-OBL-ENGINE-QUIESCE slot=%u agno=%u rc=%d -- the AG did not go quiet inside the budget; the case stays OPEN and retries",
					  slot, cur_agno, rc);
				goto out_task;
			}
		}
		rc = mxfs_recov_obl_one(mp, pag, slot, agbno, ext[i].len, &outcome);
		if (rc) {
			xfs_alert(mp,
	"MXFS: P-OBL-ENGINE-EXTENT-FAIL slot=%u entry %u agno=%u agbno=%u len=%u rc=%d",
				  slot, i, cur_agno, agbno, ext[i].len, rc);
			if (rc == -EFSCORRUPTED || rc == -EFSBADCRC)
				goto terminal_task;
			goto out_task;
		}
		if (outcome == XBTREE_RECPACKING_SPARSE) {
			xfs_alert(mp,
	"MXFS: P-OBL-ENGINE-SPARSE slot=%u entry %u agno=%u agbno=%u len=%u -- the extent is PARTIALLY free; neither freeing nor skipping is safe; publishing a TERMINAL outcome",
				  slot, i, cur_agno, agbno, ext[i].len);
			goto terminal_task;
		}
		if (outcome == XBTREE_RECPACKING_EMPTY) {
			mxfs_rman_obl_done_set(proof, i);
			n_empty++;
		} else {
			n_full++;
		}
		if (notices++ < MXFS_OBL_NOTICES)
			xfs_notice(mp,
	"MXFS: P-OBL-ENGINE-EXTENT slot=%u entry %u agno=%u agbno=%u len=%u %s",
				   slot, i, cur_agno, agbno, ext[i].len,
				   outcome == XBTREE_RECPACKING_EMPTY ?
					"EMPTY->freed" : "FULL->already-free");
		/*
		 * This entry's completion is durable before the next transaction
		 * can begin: the log force puts its free in this node's slice (a
		 * successor replays that first), then the record names the entry.
		 * A failure ends the run before anything else touches the AG, so
		 * the re-run's EMPTY/FULL decision for this one entry stays safe.
		 */
		if (progress) {
			rc = xfs_log_force(mp, XFS_LOG_SYNC);
			if (rc) {
				xfs_alert(mp,
	"MXFS: P-OBL-PROGRESS-FORCE-FAIL slot=%u entry %u rc=%d -- the free is not durable in this node's log; nothing recorded, the case stays OPEN and retries",
					  slot, i, rc);
				goto out_task;
			}
			prog->done = i + 1;
			prog->n_empty = n_empty;
			prog->n_full = n_full;
			if (outcome == XBTREE_RECPACKING_EMPTY)
				mxfs_rman_obl_prog_set(prog, i);
			{
				int	pf = READ_ONCE(mxfs_dbg_obl_prog_fail_after);

				if (pf > 0 && (uint32_t)pf == i + 1 &&
				    cmpxchg(&mxfs_dbg_obl_prog_fail_after, pf, 0) == pf) {
					xfs_alert(mp,
	"MXFS: P-OBL-DBG-PROG-FAIL slot=%u entry %u agno=%u agbno=%u len=%u -- TEST: the entry's free is durable and its progress record is not written; the run ends as a failed progress write",
						  slot, i, cur_agno, agbno, ext[i].len);
					if (outcome == XBTREE_RECPACKING_EMPTY) {
						mxfs_dbg_obl_inflight.slot = slot;
						mxfs_dbg_obl_inflight.agno = cur_agno;
						mxfs_dbg_obl_inflight.agbno = agbno;
						mxfs_dbg_obl_inflight.len = ext[i].len;
						mxfs_dbg_obl_inflight.mp = mp;
					}
					rc = -EIO;
				} else {
					rc = mxfs_v5_dlm_recovery_obl_prog_write(dlm,
								(int)slot, prog);
					/* the unrecorded free is recorded now */
					if (!rc && mxfs_dbg_obl_inflight.mp == mp &&
					    mxfs_dbg_obl_inflight.slot == slot &&
					    mxfs_dbg_obl_inflight.agno == cur_agno &&
					    mxfs_dbg_obl_inflight.agbno == agbno)
						mxfs_dbg_obl_inflight.mp = NULL;
				}
			}
			if (rc) {
				xfs_alert(mp,
	"MXFS: P-OBL-PROGRESS-WRITE-FAIL slot=%u entry %u rc=%d -- the entry is not recorded; no further transaction begins, and the re-run decides this one entry again (nothing ran after it)",
					  slot, i, rc);
				goto out_task;
			}
		}
		if (i == 0 && outcome == XBTREE_RECPACKING_EMPTY) {
			int	reuse = READ_ONCE(mxfs_dbg_obl_engine_reuse);

			if (reuse > 0 &&
			    cmpxchg(&mxfs_dbg_obl_engine_reuse, reuse, 0) == reuse) {
				int	rrc = mxfs_recov_obl_dbg_reuse(mp, pag, agbno,
								       ext[i].len);

				xfs_alert(mp,
	"MXFS: P-OBL-DBG-REUSE slot=%u entry 0 agno=%u agbno=%u len=%u rc=%d -- TEST: the extent just freed was put on the AGFL by this engine's own transaction, as a later freelist refill can",
					  slot, cur_agno, agbno, ext[i].len, rrc);
				if (xfs_is_shutdown(mp)) {
					rc = -EIO;
					goto out_task;
				}
			}
		}
		{
			int	ra = READ_ONCE(mxfs_dbg_obl_engine_rerun_after);

			if (ra > 0 && (uint32_t)ra == i + 1 &&
			    cmpxchg(&mxfs_dbg_obl_engine_rerun_after, ra, 0) == ra) {
				xfs_alert(mp,
	"MXFS: P-OBL-DBG-RERUN slot=%u after entry %u -- TEST: this run ends with -EAGAIN; the worker runs the case again from the durable list",
					  slot, i);
				rc = -EAGAIN;
				goto out_task;
			}
		}
		if (i == 0) {
			int	hold = READ_ONCE(mxfs_dbg_obl_engine_hold_ms);

			if (hold > 0 &&
			    cmpxchg(&mxfs_dbg_obl_engine_hold_ms, hold, 0) == hold) {
				/*
				 * The hold exists so the successor meets a DURABLE
				 * committed free (the FULL branch).  A commit alone
				 * parks in the CIL: measured s614c (/mxfs/evidence/
				 * 20260913T043857Z_intents2tcp_s614c) the custodian
				 * destroyed inside the hold left nothing of entry 0
				 * in its slice and the successor read it EMPTY.  The
				 * engine's own durability point is the log force
				 * below, after every extent; the knob forces here so
				 * the death lands between a durable entry 0 and the
				 * rest, which is the case the takeover must handle.
				 */
				xfs_log_force(mp, XFS_LOG_SYNC);
				xfs_alert(mp,
	"MXFS: P-OBL-ENGINE-HOLD slot=%u entry 0 committed and forced to the log; holding %d ms before entry 1 (TEST: the harness kills this custodian inside the hold)",
					  slot, hold);
				msleep(hold);
			}
		}
	}
	if (pag) {
		xfs_perag_put(pag);
		pag = NULL;
	}

	/*
	 * Home-write before the proof: log force, then write home the
	 * free-space metadata of every AG the case's list names and flush the
	 * device (mxfs_recov_obl_home_flush).  After this the frees exist on
	 * the platter independently of this node's log.  It never waits for
	 * this node's whole AIL: a survivor operation's intent parked on this
	 * case's freeze stays there until the freeze lifts.
	 */
	xfs_log_force(mp, XFS_LOG_SYNC);
	rc = mxfs_recov_obl_home_flush(mp, slot, ext, count);
	if (rc) {
		xfs_alert(mp,
	"MXFS: P-OBL-ENGINE-HOMEFLUSH-FAIL slot=%u rc=%d -- the completion metadata is not proven home; no proof written, the case stays OPEN and retries",
			  slot, rc);
		goto out_task;
	}

	proof->count = count;
	proof->n_empty = n_empty;
	proof->n_full = n_full;
	proof->n_sparse = 0;
	memcpy(proof->fs_uuid, &mp->m_sb.sb_uuid, sizeof(proof->fs_uuid));
	rc = mxfs_v5_dlm_recovery_obl_done_write(dlm, (int)slot, proof);
	if (rc) {
		xfs_alert(mp,
	"MXFS: P-OBL-ENGINE-PROOF-FAIL slot=%u rc=%d -- the completion proof is not durable; the case stays OPEN and retries",
			  slot, rc);
		goto out_task;
	}
	rc = mxfs_v5_dlm_recovery_advance_obl_done(dlm, (int)slot);
	if (rc) {
		xfs_alert(mp,
	"MXFS: P-OBL-ENGINE-DONE-FAIL slot=%u rc=%d -- OBLIGATIONS_DONE did not land; the case stays OPEN and retries",
			  slot, rc);
		goto out_task;
	}
	WRITE_ONCE(mp->m_mxfs_oblf_task, NULL);
	/* synchronous: OBLIGATIONS_DONE is durable */
	(void)mxfs_oblf_note(mp, (int)slot, MXFS_OBL_NONE, 0, 0, 0, 0, false, 0);
	xfs_notice(mp,
	"MXFS: P-OBL-COMPLETE slot=%u count=%u n_empty=%u n_full=%u ag_mask=0x%llx wall_ms=%u -- every open EFI obligation of the dead peer is completed, home and proven; OBLIGATIONS_DONE durable, freeze lifted",
		   slot, count, n_empty, n_full,
		   (unsigned long long)rec.obl_ag_mask,
		   jiffies_to_msecs(jiffies - t0));
	rc = 0;
	goto out;

terminal_task:
	WRITE_ONCE(mp->m_mxfs_oblf_task, NULL);
terminal:
	if (pag) {
		xfs_perag_put(pag);
		pag = NULL;
	}
	rc = mxfs_recov_obl_publish_terminal(mp, slot, rec.obl_ag_mask);
	if (rc == 0)
		rc = 1;		/* terminal published: the caller latches it */
	goto out;

out_task:
	WRITE_ONCE(mp->m_mxfs_oblf_task, NULL);
out:
	if (pag)
		xfs_perag_put(pag);
	kfree(prog);
	kfree(proof);
	kvfree(ext);
	return rc;
}

/*
 * One extent's packing in the free-space btree, read only: an empty
 * transaction carries the AGF and btree buffers, nothing is logged, the
 * transaction is cancelled clean.  The caller is this node's custodian task
 * (m_mxfs_oblf_task), so the AG grant does not wait on its own freeze.
 */
static int
mxfs_recov_obl_query(
	struct xfs_mount	*mp,
	struct xfs_perag	*pag,
	xfs_agblock_t		agbno,
	xfs_extlen_t		len,
	enum xbtree_recpacking	*outcome)
{
	struct xfs_trans	*tp;
	struct xfs_buf		*agbp = NULL;
	struct xfs_btree_cur	*cur;
	int			error;

	tp = xfs_trans_alloc_empty(mp);
	error = mxfs_ag_dlm_lock(mp, pag);
	if (error)
		goto cancel;
	error = xfs_alloc_read_agf(pag, tp, 0, &agbp);
	if (!error) {
		cur = xfs_bnobt_init_cursor(mp, tp, agbp, pag);
		error = xfs_alloc_has_records(cur, agbno, len, outcome);
		xfs_btree_del_cursor(cur, error);
	}
	mxfs_ag_dlm_unlock(mp, pag);
cancel:
	xfs_trans_cancel(tp);
	return error;
}

/*
 * (D-HANDED-OPEN-CASE-FREEZE-STALLS-THE-OWNERS-OWN-LOG-RECOVERY-IN-THE-FROZEN-AG)
 * Settle an OPEN case this mount's recovery barrier handed to the post-mount
 * worker, so this node's own log recovery may run in the case's AGs before
 * the engine does.  The freeze exists for one hazard: an extent a completer
 * freed but did not yet record reads EMPTY again once something allocates
 * it, and the next run would free it a second time.  With the per-extent
 * progress record at most one entry can be in that state -- the one at
 * `done` -- and only when its completer died between its log force and its
 * record.  Every completer's slice is replayed before the barrier hands the
 * case (a case waiting on an unreplayed dead slot is never settled), so that
 * entry reads FULL (its free landed) or EMPTY (it did not: the extent is
 * still allocated, nothing can take it).  A FULL entry is recorded here --
 * a btree read and a progress-record write, no transaction is logged -- and
 * the first EMPTY ends the walk.  Then every recorded entry is never decided
 * again and every unrecorded one is still allocated, so no allocation on this
 * node can be freed twice by the engine, and this node's freeze for the case
 * is lifted (mxfs_oblf_settle) until the worker takes it up.
 *
 * Returns 0 when settled and lifted, 1 when the freeze must stay (switched off, progress
 * recording off, a non-OPEN or filesystem-wide case, a list entry outside the
 * mounted geometry or a SPARSE extent: the engine publishes those terminal),
 * <0 on failure (the freeze stays; the engine retries the case as before).
 */
int
mxfs_recov_obl_settle(
	struct xfs_mount		*mp,
	unsigned int			slot,
	uint32_t			*out_done,
	uint32_t			*out_count)
{
	struct mxfs_v5_dlm		*dlm = mp->m_mxfs_dlm;
	struct mxfs_recov_obl		rec;
	struct mxfs_recov_obl_ext	*ext = NULL;
	struct mxfs_rman_obl_prog	*prog = NULL;
	struct xfs_perag		*pag = NULL;
	xfs_agnumber_t			cur_agno = NULLAGNUMBER;
	uint32_t			count = 0, i, start = 0, recorded = 0;
	uint64_t			victim_epoch = 0;
	const char			*end = "end-of-list";
	bool				task_set = false;
	bool				mark_uninstalled;
	int				rc;

	*out_done = 0;
	*out_count = 0;
	if (!dlm || slot >= 64)
		return -EINVAL;
	if (!READ_ONCE(mxfs_obl_settle_enable) ||
	    !READ_ONCE(mxfs_obl_progress_enable))
		return 1;
	mark_uninstalled = READ_ONCE(mxfs_obl_settle_uninstalled) != 0;
	ext = kvcalloc(MXFS_RECOV_OBL_MAX_EXTENTS, sizeof(*ext), GFP_KERNEL);
	prog = kzalloc(sizeof(*prog), GFP_KERNEL);
	if (!ext || !prog) {
		rc = -ENOMEM;
		goto out;
	}
	/* the victim epoch from the sector the record is read from: the case
	 * key the monitor reports (mxfs_oblf_settle) */
	rc = mxfs_v5_dlm_recovery_read_obl(dlm, (int)slot, &rec, ext, &count,
					   &victim_epoch);
	if (rc) {
		rc = rc < 0 ? rc : -EPROTO;
		goto out;
	}
	if (!mxfs_recov_obl_is_open(&rec) || count != rec.count ||
	    (rec.flags & MXFS_RECOV_OBL_F_FSWIDE)) {
		rc = 1;
		goto out;
	}
	rc = mxfs_v5_dlm_recovery_obl_prog_read(dlm, (int)slot, prog);
	if (rc == -ENOENT) {
		memset(prog, 0, sizeof(*prog));
		rc = 0;
	}
	if (rc)
		goto out;
	start = prog->done;
	if (start > count) {
		rc = -EPROTO;
		goto out;
	}
	/* no engine may be running on this node yet: the worker that runs it
	 * starts after the mount */
	if (READ_ONCE(mp->m_mxfs_oblf_task)) {
		rc = 1;
		goto out;
	}
	WRITE_ONCE(mp->m_mxfs_oblf_task, current);
	task_set = true;
	for (i = start; i < count; i++) {
		enum xbtree_recpacking	outcome = XBTREE_RECPACKING_SPARSE;
		xfs_agblock_t		agbno = XFS_FSB_TO_AGBNO(mp, ext[i].fsbno);

		if (ext[i].agno >= mp->m_sb.sb_agcount || ext[i].len == 0 ||
		    (uint64_t)agbno + ext[i].len > mp->m_sb.sb_agblocks ||
		    XFS_FSB_TO_AGNO(mp, ext[i].fsbno) != ext[i].agno) {
			rc = 1;			/* the engine's geometry check decides */
			goto out;
		}
		if (ext[i].agno != cur_agno) {
			if (pag)
				xfs_perag_put(pag);
			pag = xfs_perag_get(mp, ext[i].agno);
			if (!pag) {
				rc = -EFSCORRUPTED;
				goto out;
			}
			cur_agno = ext[i].agno;
		}
		rc = mxfs_recov_obl_query(mp, pag, agbno, ext[i].len, &outcome);
		if (rc)
			goto out;
		if (outcome == XBTREE_RECPACKING_EMPTY) {
			end = "EMPTY";
			break;
		}
		if (outcome != XBTREE_RECPACKING_FULL) {
			xfs_alert(mp,
	"MXFS: P-OBL-SETTLE-SPARSE slot=%u entry %u agno=%u agbno=%u len=%u -- partially free; the case is not settled (the freeze stays, the engine decides it)",
				  slot, i, cur_agno, agbno, ext[i].len);
			rc = 1;
			goto out;
		}
		prog->done = i + 1;
		prog->n_full++;
		rc = mxfs_v5_dlm_recovery_obl_prog_write(dlm, (int)slot, prog);
		if (rc) {
			xfs_alert(mp,
	"MXFS: P-OBL-SETTLE-WRITE-FAIL slot=%u entry %u rc=%d -- the FULL entry is not recorded; the case is not settled (the freeze stays)",
				  slot, i, rc);
			goto out;
		}
		recorded++;
	}
	*out_done = prog->done;
	*out_count = count;
	xfs_notice(mp,
	"MXFS: P-OBL-SETTLE slot=%u done=%u->%u/%u recorded_full=%u stop=%s seq=%u ag_mask=0x%llx -- every entry is recorded or still allocated; nothing this node allocates can be freed twice",
		   slot, start, prog->done, count, recorded, end, rec.pub_seq,
		   (unsigned long long)rec.obl_ag_mask);
	/* the freeze installed for exactly this case, or (nothing installed
	 * yet) the mark that keeps the monitor's later install of it off */
	rc = mxfs_oblf_settle(mp, (int)slot, victim_epoch, rec.pub_seq,
			      mark_uninstalled);
	if (rc) {
		xfs_alert(mp,
	"MXFS: P-OBL-SETTLE-NOFREEZE slot=%u victim_epoch=%llu seq=%u rc=%d mark_uninstalled=%d -- the freeze installed for the slot is not this case, or none is installed and the case is not marked; nothing lifted",
			  slot, (unsigned long long)victim_epoch, rec.pub_seq,
			  rc, mark_uninstalled ? 1 : 0);
		rc = 1;
	}
out:
	if (task_set)
		WRITE_ONCE(mp->m_mxfs_oblf_task, NULL);
	if (pag)
		xfs_perag_put(pag);
	kfree(prog);
	kvfree(ext);
	return rc;
}
