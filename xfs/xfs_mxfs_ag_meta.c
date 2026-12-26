// SPDX-License-Identifier: GPL-2.0
/*
 * MXFS -- AG metadata handoff, publication writes and stale-buffer invalidation
 */
#define MXFS_TU_ID 25	/* igrab/iput call-site file id */
#include "xfs_mxfs_dlm_priv.h"
/*
 * (design-consult ruling ag-handoff-latch-
 * closing-restartable): the armed handoff latch — see pag_dlm_latched in
 * xfs_ag.h and mxfs_ag_handoff_commit below.  Replaces the
 * admission-window knob (ag_readopt_window_ms): arm 3 of that (blocking
 * acquirers waited at the gate) wedged two nodes, arm 4 (nonblock refused,
 * blocking re-adopted PINNED) livelocked at 1.5-2.2 M refusals per lap; both
 * measured at 25 AGs.  Both gated ADMISSION while the worker still had to win
 * a race to COMMIT; the latch makes the COMMIT itself the admission decision.
 *
 *   ag_handoff_latch      1 = on.  0 = legacy (worker-only COMMIT), for A/B.
 *   ag_handoff_grace_ms   local re-adoptions are admitted for this long after
 *                         the peer's BAST before the latch arms (ruling: 0 to
 *                         validate immediate closing, then 20-25 ms).
 *   ag_handoff_admit_cap  or after this many post-BAST re-adoptions
 *                         (whichever first; 0 = no count cap; ruling: 8).
 */
int mxfs_ag_handoff_latch = 1;
module_param_named(ag_handoff_latch, mxfs_ag_handoff_latch, int, 0644);
MODULE_PARM_DESC(ag_handoff_latch,
	"commit a pending AG handoff at the first holders==0 after the worker prepass + grace (1=on, 0=legacy worker-only COMMIT)");
int mxfs_ag_handoff_grace_ms = 0;
module_param_named(ag_handoff_grace_ms, mxfs_ag_handoff_grace_ms, int, 0644);
MODULE_PARM_DESC(ag_handoff_grace_ms,
	"local re-adoptions admitted for this many ms after a peer's AG BAST before the handoff latch arms (default 0 = immediate)");
int mxfs_ag_handoff_admit_cap = 0;
module_param_named(ag_handoff_admit_cap, mxfs_ag_handoff_admit_cap, int, 0644);
MODULE_PARM_DESC(ag_handoff_admit_cap,
	"the handoff latch also arms after this many post-BAST local re-adoptions (0 = no count cap)");

/* ─── AG allocation locks ─── */

/*
 * Wait while the AG is in the brief drain+unlock demote window.
 * Caller holds pag_dlm_lock; this drops it across schedule() and
 * retakes it before returning.  Returns with pag_dlm_lock held and
 * pag_dlm_demoting cleared.  After waking, the caller MUST re-check
 * cached/release_pending/holders state — the demote may have raced
 * with another thread that re-acquired between unlock and wake.
 */
void
mxfs_ag_dlm_wait_demote(
	struct xfs_perag	*pag)
{
	u64			t0 = 0;
	bool			waited = false;
	bool			had_trans = false, had_dirty = false;

	while (pag->pag_dlm_demoting) {
		DEFINE_WAIT(wait);

		if (!waited) {
			struct xfs_trans *wtp = current->journal_info;

			waited = true;
			t0 = ktime_get_ns();
			atomic64_inc(&mxfs_dlm_stat_demote_wait_n);
			if (wtp) {
				had_trans = true;
				atomic64_inc(&mxfs_dlm_stat_demote_wait_trans);
				if (wtp->t_flags & XFS_TRANS_DIRTY) {
					had_dirty = true;
					atomic64_inc(&mxfs_dlm_stat_demote_wait_dirty);
				}
			}
			/*
			 * publish the sleep as an in-flight AG wait so
			 * the convoy-aware no-inode release fence attributes a
			 * frozen AIL item owned by this sleeper to the handoff
			 * instead of charging it as a wedge — the same class as
			 * the blocking CAW wait in __mxfs_ag_dlm_lock (the
			 * sleeper may hold an ILOCK on a dirty inode in this AG).
			 */
			if (atomic_inc_return(&pag->pag_mxfs_agwait_inflight) == 1)
				WRITE_ONCE(pag->pag_mxfs_agwait_since_ns, t0);
		}
		prepare_to_wait(&pag->pag_dlm_demote_wq, &wait,
				TASK_UNINTERRUPTIBLE);
		mxfs_pag_dlm_unlock(pag, MXFS_SITE);
		schedule();
		finish_wait(&pag->pag_dlm_demote_wq, &wait);
		mxfs_pag_dlm_lock(pag, MXFS_SITE);
	}
	if (waited) {
		s64 ms = (s64)((ktime_get_ns() - t0) / NSEC_PER_MSEC);

		if (atomic_dec_return(&pag->pag_mxfs_agwait_inflight) == 0)
			WRITE_ONCE(pag->pag_mxfs_agwait_since_ns, 0);
		atomic64_add(ms, &mxfs_dlm_stat_demote_wait_ms);
		mxfs_stat_max64(&mxfs_dlm_stat_demote_wait_max, ms);
		if (ms >= 2000)
			mxfs_probe_ratelimited("mxfs: P12-DEMOTE-WAIT-LONG ag=%u comm=%s pid=%d ms=%lld trans=%d dirty=%d -- blocking acquirer slept through a local AG handoff\n",
				pag_agno(pag), current->comm, current->pid,
				(long long)ms, had_trans ? 1 : 0,
				had_dirty ? 1 : 0);
	}
}

/*
 * handoff latch (design-consult ruling
 * ag-handoff-latch-closing-restartable).  Both helpers run under pag_dlm_lock.
 *
 * mxfs_ag_handoff_closing: is local admission closed for this BAST
 * generation?  True once the worker's prepass has run (the publish pass does
 * writeback that must acquire THIS AG — it can only run while admission is
 * open) and either the grace since the BAST is spent or the post-BAST
 * re-adoption count hit the cap.
 *
 * mxfs_ag_handoff_commit: THE release COMMIT — the single point that detaches
 * the cached grant and invalidates in-core authority (step 5.1:
 * epoch/lineage zeroed in the same critical section that publishes the
 * decision).  Formerly reachable only from the worker's Phase 2; now also
 * taken at the last-holder unlock and by a would-be re-adopter, which closes
 * the worker/re-adopter race at the root (the worker lost it ~2 M times per
 * lap at 25 AGs).  Preconditions: holders==0, cached, !demoting.  The caller
 * queues the worker (idempotent) unless it IS the worker; the worker's
 * pag_dlm_latched check then jumps straight to the post-COMMIT drains.
 */
bool
mxfs_ag_handoff_closing(
	struct xfs_perag	*pag)
{
	if (!mxfs_ag_handoff_latch || !pag->pag_dlm_bast_pending ||
	    !pag->pag_dlm_prepass_done)
		return false;
	/* H-F13: an inode of this AG is still unpublished; the worker
	 * publishes it before anyone commits */
	if (mxfs_ag_fence_holds_commit(pag))
		return false;
	if (mxfs_ag_handoff_admit_cap > 0 &&
	    pag->pag_dlm_readopt_n >= (u32)mxfs_ag_handoff_admit_cap)
		return true;
	return jiffies_to_msecs(jiffies - pag->pag_dlm_bast_pending_since) >=
	       (unsigned int)max(mxfs_ag_handoff_grace_ms, 0);
}

/*
 * D-FREED-INODE-HOME-NEVER-PUBLISHED-LIVE-CORE-AFTER-CLEAN-UNMOUNT, H-F13
 * (ag_ialloc_fence, xfs/xfs_mxfs_dlm.c).  An inode allocated in this AG while a
 * peer's BAST is pending on it is an unpublished inode the release has to
 * chase or leave behind, so xfs_dialloc_try_ag passes the AG by.  Read without
 * pag_dlm_lock: an allocation that slips in as the BAST lands is held to the
 * COMMIT check below.
 *
 * Only a BAST pending on a tenure this node holds (cached, or in use by a
 * holder) fences the AG.  The flag is also set on an AG this node holds
 * nothing of: on disk locking every BAST reaches the whole group, and the
 * waiter's re-BASTs land after our release has completed.  Nothing clears
 * such a hint but the next fresh grant (P12-STALE-HINT, mxfs_ag_dlm_lock) or
 * a later BAST past the orphan window, so refusing on it refuses the AG until
 * the peer happens to ask again; with every owned AG in that state the create
 * sweep backed off for 237 s holding its parent directory (jwf1).  The
 * acquire below drops the hint at the fresh grant, and a BAST that lands
 * after it is held to the COMMIT check like any other.  ag_fence_hint_exempt 0
 * is the same-build control that refuses on the hint as before.
 */
bool
mxfs_ag_ialloc_fenced_now(
	struct xfs_mount	*mp,
	struct xfs_perag	*pag)
{
	static atomic_t		hint_n = ATOMIC_INIT(0);
	bool			tenure;
	int			n;

	if (!mp->m_mxfs_dlm || !READ_ONCE(mxfs_ag_ialloc_fence) ||
	    !READ_ONCE(pag->pag_dlm_bast_pending))
		return false;
	tenure = READ_ONCE(pag->pag_dlm_cached) ||
		 READ_ONCE(pag->pag_dlm_holders) > 0;
	if (!tenure) {
		bool	exempt = READ_ONCE(mxfs_ag_fence_hint_exempt);

		atomic_inc(exempt ? &mxfs_ag_fence_hint_passed :
				    &mxfs_ag_fence_hint_refused);
		n = atomic_inc_return(&hint_n);
		if (n <= 32 || (n % 1000) == 0)
			mxfs_probe("mxfs: P-AG-FENCE-HINT ag=%u exempt=%d demoting=%d page_ms=%u n=%d comm=%s -- a BAST is pending on an AG this node holds no tenure of\n",
				pag_agno(pag), exempt ? 1 : 0,
				READ_ONCE(pag->pag_dlm_demoting) ? 1 : 0,
				jiffies_to_msecs(jiffies -
					READ_ONCE(pag->pag_dlm_bast_pending_since)),
				n, current->comm);
		if (exempt)
			return false;
	}
	atomic_inc(&mxfs_ag_ialloc_fenced);
	return true;
}

/*
 * H-F13, under pag_dlm_lock: the release COMMIT waits while an unpublished
 * inode of this AG is listed or one's claim is in flight -- a create admitted
 * before the BAST, or a child the drain deferred -- for at most
 * MXFS_PUB_DRAIN_TIMEOUT_MS from the BAST; after that it commits as before and
 * mxfs_ag_handoff_commit says so.
 */
bool
mxfs_ag_fence_holds_commit(
	struct xfs_perag	*pag)
{
	struct xfs_mount	*mp = pag_mount(pag);

	if (!READ_ONCE(mxfs_ag_ialloc_fence) || !mp->m_mxfs_dlm)
		return false;
	if (jiffies_to_msecs(jiffies - pag->pag_dlm_bast_pending_since) >=
	    MXFS_PUB_DRAIN_TIMEOUT_MS)
		return false;
	return mxfs_pub_ag_exposed(mp, pag_agno(pag));
}

/*
 * 0.75.55 AG release stage split (instrument): how many of this AG's cached
 * buffers are still pinned (their commit not yet checkpointed and inserted
 * into the AIL) and how many carry a log item in the AIL.  Read at two
 * points of the post-COMMIT drain to say whether the empirical sleeps
 * between the log forces are waiting for anything.  Walk only; no locks
 * taken on the buffers.
 */
void
mxfs_ag_bcache_pin_census(
	struct xfs_perag	*pag,
	unsigned int		*pinned,
	unsigned int		*inail)
{
	struct rhashtable_iter	it;
	struct xfs_buf		*bp;

	*pinned = 0;
	*inail = 0;
	rhashtable_walk_enter(&pag->pag_bcache.bc_hash, &it);
	do {
		rhashtable_walk_start(&it);
		while ((bp = rhashtable_walk_next(&it))) {
			unsigned long	li_flags;

			if (IS_ERR(bp)) {
				if (PTR_ERR(bp) == -EAGAIN)
					continue;
				break;
			}
			if (xfs_buf_ispinned(bp))
				(*pinned)++;
			/* lock-free under the walk's RCU (mxfs_buf_bli_peek) */
			if (mxfs_buf_bli_peek(bp, &li_flags, NULL) &&
			    test_bit(XFS_LI_IN_AIL, &li_flags))
				(*inail)++;
		}
		rhashtable_walk_stop(&it);
	} while (bp == ERR_PTR(-EAGAIN));
	rhashtable_walk_exit(&it);
}

/*
 * (D-0351): the publication-write gate around pag_mxfs_grant_epoch.
 * A FREE-obligation copy-in (xfs_iflush P55C) may write the free dinode
 * image only inside the SAME uninterrupted AG EX tenure the ifree committed
 * under, and only if it is guaranteed to be visible to that tenure's release
 * drain.  begin() takes a count and re-checks the epoch under it; the release
 * commit zeroes the epoch and then waits for the count to reach zero before
 * its drain.  Bounded: the copy-in holds the count only across the dinode
 * copy (microseconds, buffer locked).
 */
bool mxfs_ag_pubwrite_begin(struct xfs_perag *pag, uint64_t epoch)
{
	if (!epoch || READ_ONCE(pag->pag_mxfs_grant_epoch) != epoch)
		return false;
	atomic_inc(&pag->pag_mxfs_pubwrite);
	smp_mb__after_atomic();
	if (READ_ONCE(pag->pag_mxfs_grant_epoch) != epoch) {
		atomic_dec(&pag->pag_mxfs_pubwrite);
		return false;
	}
	return true;
}

void mxfs_ag_pubwrite_end(struct xfs_perag *pag)
{
	smp_mb__before_atomic();
	atomic_dec(&pag->pag_mxfs_pubwrite);
}

/*
 * (D-0351, design-consult ruling "mint an explicit per-slot FREE-publication
 * claim; never infer authority from in-core state").  The P55C copy-in
 * stamps the claim; the cluster merge and the partial-write mask consult it
 * through here.  Every field must still hold: a rolled-back flush_seq, a
 * different buffer instance, a re-used inode object, an overlaid image or a
 * moved AG tenure all invalidate it.  The AG check accepts the live grant
 * epoch, or the retiring token (pag_mxfs_rel_epoch) while the release audit's
 * drain is running — the two sanctions P55C itself accepts.
 */
bool mxfs_freepub_claim_valid(struct xfs_inode *ip, struct xfs_buf *bp,
			      struct xfs_perag *pag,
			      const struct xfs_dinode *img, const char **why)
{
	uint64_t ce = READ_ONCE(ip->i_mxfs_freepub_epoch);
	const char *w;

	if (!ce) {
		w = "none";
		goto fail;
	}
	if (READ_ONCE(ip->i_mxfs_freepub_bp) != (void *)bp) {
		w = "buffer";
		goto fail;
	}
	if (READ_ONCE(ip->i_mxfs_pub_flush_seq) !=
	    READ_ONCE(ip->i_mxfs_freepub_seq)) {
		w = "flush_seq";
		goto fail;
	}
	if (READ_ONCE(ip->i_mxfs_freeob) != 2 ||
	    !xfs_iflags_test(ip, MXFS_IF_PUBOB)) {
		w = "obligation";
		goto fail;
	}
	if (!img || be16_to_cpu(img->di_magic) != MXFS_DINODE_MAGIC ||
	    img->di_mode != 0 ||
	    be32_to_cpu(img->di_gen) != READ_ONCE(ip->i_mxfs_freepub_gen)) {
		w = "image";
		goto fail;
	}
	if (pag) {
		uint64_t cur = READ_ONCE(pag->pag_mxfs_grant_epoch);
		uint64_t rel = READ_ONCE(pag->pag_mxfs_rel_epoch);

		if (ce != cur &&
		    !(READ_ONCE(pag->pag_dlm_demoting) && ce == rel)) {
			w = "ag_epoch";
			goto fail;
		}
	}
	if (why)
		*why = "ok";
	return true;
fail:
	if (why)
		*why = w;
	return false;
}
EXPORT_SYMBOL(mxfs_freepub_claim_valid);

void mxfs_freepub_claim_clear(struct xfs_inode *ip, const char *why)
{
	static atomic_t n = ATOMIC_INIT(0);

	if (!READ_ONCE(ip->i_mxfs_freepub_epoch))
		return;
	if (atomic_inc_return(&n) <= 2000)
		mxfs_probe("mxfs: P-FREEPUB-CLAIM-CLEAR ino=%llu gen=%u epoch=%llu seq=%llu why=%s\n",
			(unsigned long long)ip->i_ino, ip->i_mxfs_freepub_gen,
			(unsigned long long)ip->i_mxfs_freepub_epoch,
			(unsigned long long)ip->i_mxfs_freepub_seq, why);
	WRITE_ONCE(ip->i_mxfs_freepub_epoch, 0);
	WRITE_ONCE(ip->i_mxfs_freepub_bp, NULL);
	WRITE_ONCE(ip->i_mxfs_freepub_seq, 0);
	WRITE_ONCE(ip->i_mxfs_freepub_gen, 0);
}
EXPORT_SYMBOL(mxfs_freepub_claim_clear);

static void
mxfs_ag_pubwrite_quiesce(struct xfs_perag *pag)
{
	int spins = 0;

	smp_mb();
	while (atomic_read(&pag->pag_mxfs_pubwrite) > 0) {
		if (++spins > 20000) {	/* ~2 s: a copy-in cannot take this long */
			pr_warn("mxfs: P-FREEOB-GATE-STUCK ag=%u writers=%d -- publication-write gate did not drain before the release drain\n",
				pag_agno(pag),
				atomic_read(&pag->pag_mxfs_pubwrite));
			break;
		}
		usleep_range(50, 100);
	}
}

void
mxfs_ag_handoff_commit(
	struct xfs_perag	*pag,
	const char		*who,
	atomic64_t		*stat)
{
	WARN_ON_ONCE(pag->pag_dlm_holders != 0 || pag->pag_dlm_demoting);
	pag->pag_dlm_cached = false;
	pag->pag_dlm_bast_pending = false;
	/* Latched so a lost worker is re-queued by the rx watchdog
	 * (P275-AG-STUCK-LATCH); cleared with demoting at completion. */
	pag->pag_dlm_bast_scheduled = true;
	/* a strand marker cannot outlive a release COMMIT. */
	pag->pag_dlm_readopt_pending = false;
	pag->pag_dlm_prepass_done = false;
	pag->pag_dlm_demoting = true;
	pag->pag_dlm_latched = true;
	pag->pag_dlm_latch_ns = ktime_get_ns();
	/* remember the detached tenure's identity for the
	 * clean-release marker the worker publishes after its drain —
	 * same critical section as the invalidation, so the saved pair is
	 * exactly the one the tokens of this tenure carry. */
	pag->pag_mxfs_rel_epoch = READ_ONCE(pag->pag_mxfs_grant_epoch);
	pag->pag_mxfs_rel_lineage = READ_ONCE(pag->pag_mxfs_grant_lineage);
	WRITE_ONCE(pag->pag_mxfs_grant_epoch, 0);
	WRITE_ONCE(pag->pag_mxfs_grant_lineage, 0);
	pag->pag_mxfs_grant_single = false;	/* (D-0353) */
	/* (D-0351): no FREE-obligation copy-in that validated against
	 * the epoch just zeroed may still be between its check and its
	 * attach — the worker's drain must see every sanctioned image. */
	mxfs_ag_pubwrite_quiesce(pag);
	/* H-F13: a COMMIT the fence's window let through with an inode of
	 * this AG still unpublished */
	if (READ_ONCE(mxfs_ag_ialloc_fence) && pag_mount(pag)->m_mxfs_dlm &&
	    mxfs_pub_ag_exposed(pag_mount(pag), pag_agno(pag))) {
		static atomic_t pafe_n = ATOMIC_INIT(0);

		atomic_inc(&mxfs_ag_fence_escaped);
		if (atomic_inc_return(&pafe_n) <= 200)
			pr_warn("mxfs: P-AG-FENCE-ESCAPE ag=%u by=%s page_ms=%u -- the release COMMIT went past the fence's window with an unpublished inode of this AG still listed or claiming\n",
				pag_agno(pag), who ? who : "worker",
				jiffies_to_msecs(jiffies -
					pag->pag_dlm_bast_pending_since));
	}
	if (stat)
		atomic64_inc(stat);
	if (who)
		mxfs_probe_ratelimited("mxfs: P12-LATCH ag=%u by=%s readopt=%u page_ms=%u comm=%s\n",
			pag_agno(pag), who, pag->pag_dlm_readopt_n,
			jiffies_to_msecs(jiffies -
				pag->pag_dlm_bast_pending_since),
			current->comm);
}

/*
 * Acquire per-AG DLM EX lock with node-local holder counting.
 * Multiple threads on the same node share one DLM lock grant;
 * XFS's existing AGF/AGI buffer locks serialize local threads.
 *
 * Holder counting handles nesting: inode allocation acquires
 * the AG lock, then calls block allocation within the same AG
 * which also tries to acquire — the nested call increments
 * the counter without DLM I/O.
 */

/*
 * ROOT FIX (confirmed P90-FUA-OVER-LOGGED, FIRED 7× on the
 * shutdown node): does this buffer carry a LOGGED-but-not-yet-checkpointed
 * modification that lives ONLY in core?  If so, clearing XBF_DONE +
 * FUA/bio-re-reading the on-disk image would DMA-clobber that uncheckpointed
 * change with stale disk content = the lost-update family (inode-cluster
 * di_size→0, bnobt lost-removal → block double-alloc → double-free shutdown).
 *
 * A buffer is authoritative-in-core when ANY of:
 *   - it is pinned (a CIL commit referencing it is in flight), or
 *   - it has log items attached (b_log_item or a non-empty b_li_list — a BLI
 *     whose transaction modified it), or
 *   - that BLI is DIRTY or IN_AIL (committed, not yet written back), or
 *   - it is delwri-queued (about to be written back from core).
 * In every one of these states the in-core image is ahead of (or equal to)
 * disk and MUST NOT be overwritten by a re-read.  Mirrors the protection the
 * AG-meta invalidation path has carried since /; this helper just
 * makes it reusable for the inode-cluster invalidation paths (xfs_icache.c),
 * which previously staled unconditionally and were the proven clobber site.
 */
bool
mxfs_buf_has_uncheckpointed_mods(struct xfs_buf *bp)
{
	struct xfs_buf_log_item	*bip;

	if (!bp)
		return false;
	if (xfs_buf_ispinned(bp))
		return true;
	if (!list_empty(&bp->b_li_list))
		return true;
	bip = bp->b_log_item;
	if (bip) {
		if (test_bit(XFS_LI_DIRTY, &bip->bli_item.li_flags) ||
		    test_bit(XFS_LI_IN_AIL, &bip->bli_item.li_flags))
			return true;
		/* BLI attached at all → a transaction touched this buffer */
		return true;
	}
	if (bp->b_flags & _XBF_DELWRI_Q)
		return true;
	return false;
}

/*
 * (design review design-consult design — VERIFIED against kernel
 * source xfs_btree.c:454 xfs_btree_agblock_calc_crc):  Does this AG-meta
 * buffer carry modifications that have NOT yet been written to disk (i.e. the
 * in-core image is strictly AHEAD of the on-disk image)?
 *
 * This resolves the (P110)/(P117) CONTRADICTION.  Both fired on
 * the SAME in-AIL bnobt/cntbt buffer with OPPOSITE verdicts because the
 * in-core BLI flags (b_log_item attached, XFS_LI_IN_AIL, dirty=0, pin=0)
 * cannot distinguish two cases that share identical flags:
 *   (A) drained pre-yield, content ON disk, BLI merely lingers in the AIL
 *       until the next log-tail-advancing checkpoint  -> safe to discard.
 *   (B) un-destaged, content NOT on disk (disk pristine)  -> MUST keep;
 *       discarding reverts this node's own allocations -> AG-meta corruption
 *       (cntbt CRC err74 + AGF verify fail + shutdown — PROVEN).
 *
 * The reliable discriminator is the LSN the write verifier stamps into the
 * metadata payload.  xfs_btree_agblock_calc_crc / the AGF/AGI calc_crc paths
 * copy bip->bli_item.li_lsn into the on-disk header (bb_lsn / agf_lsn / ...)
 * at WRITE-SUBMIT time only.  The log item's li_lsn advances earlier, at
 * CIL->AIL insertion.  So:
 *   - pinned (in CIL, not yet in AIL)               -> un-destaged (true)
 *   - in AIL and li_lsn  >  payload_lsn             -> modified since last
 *                                                      write submit -> true
 *   - in AIL and li_lsn <= payload_lsn             -> last mods were written
 *                                                      (at least to the shared
 *                                                      SCST cache) -> false
 * No blocking I/O: payload_lsn is read straight out of the already-resident
 * b_addr.  Scoped to the AG-meta buffers the invalidation path walks.
 *
 * That comparison only holds while the LSN in the header is this node's own.
 * After a cold read it is the one the last writer stamped, from ITS journal,
 * and journals do not advance together: with the peer's ahead, a change this
 * node commits on top of the peer's image has li_lsn < payload_lsn and reads as
 * written although it never left memory.  A reclaim of the AG by another local
 * task (mxfs_ag_meta_coldread_discard, fresh_peer=false) then dropped the bnobt
 * and cntbt roots of a committed free and kept the AGF: the block was lost and
 * agf_freeblks read one more than the trees (16 nodes on the on-disk lock
 * manager; P121-COLDREAD-AIL-ARTIFACT undestaged=0, then
 * P-READ-OVER-UNDESTAGED lseq=1 wseq=0).  With the peer's journal behind, a
 * written buffer reads as unwritten and a superseded image is kept.
 *
 * The node-local pair b_mxfs_logged_seq / b_mxfs_written_seq has neither fault:
 * xfs_trans_log_buf advances the first, and every AG-metadata write submit
 * copies it to the second at the point where the header LSN is stamped
 * (mxfs_dir_buf_is_undestaged decides on the same pair, for the same reason).
 *
 * agmeta_undestaged_seq: 1 = decide on the pair (default); 0 = on the LSNs, the
 * rule before it, kept as the same-build control.  agmeta_unwritten_ail_n counts
 * decisions about a buffer in the AIL, unpinned, with a change not yet written
 * (a lap in which it stays 0 asked nothing).  agmeta_lsn_false_clean_n
 * counts decisions where the LSNs call an unwritten buffer written, and
 * agmeta_lsn_false_owed_n those where they call a written one unwritten, in
 * either setting.  Each is zeroed by writing 0 to it.
 */
static int mxfs_agmeta_undestaged_seq = 1;
module_param_named(agmeta_undestaged_seq, mxfs_agmeta_undestaged_seq, int, 0644);
MODULE_PARM_DESC(agmeta_undestaged_seq,
	"whether an AG-metadata buffer still has unwritten changes is decided by 1 = this node's own logged/written counters (default), 0 = the LSN in its header, which a peer may have stamped (same-build control)");
static atomic_t mxfs_agmeta_unwritten_ail_n = ATOMIC_INIT(0);
module_param_named(agmeta_unwritten_ail_n,
		   mxfs_agmeta_unwritten_ail_n.counter, int, 0644);
MODULE_PARM_DESC(agmeta_unwritten_ail_n,
	"keep-or-drop decisions about an AG-metadata buffer in the AIL whose last change has not been written");
static atomic_t mxfs_agmeta_lsn_false_clean_n = ATOMIC_INIT(0);
module_param_named(agmeta_lsn_false_clean_n,
		   mxfs_agmeta_lsn_false_clean_n.counter, int, 0644);
MODULE_PARM_DESC(agmeta_lsn_false_clean_n,
	"AG-metadata buffers with committed, unwritten changes that their header LSN calls written");
static atomic_t mxfs_agmeta_lsn_false_owed_n = ATOMIC_INIT(0);
module_param_named(agmeta_lsn_false_owed_n,
		   mxfs_agmeta_lsn_false_owed_n.counter, int, 0644);
MODULE_PARM_DESC(agmeta_lsn_false_owed_n,
	"AG-metadata buffers with every change written that their header LSN calls unwritten");

static xfs_lsn_t
mxfs_ag_meta_payload_lsn(struct xfs_buf *bp)
{
	__be32	magic;

	if (!bp->b_addr)
		return 0;
	magic = *(__be32 *)bp->b_addr;
	switch (be32_to_cpu(magic)) {
	case MXFS_AGF_MAGIC:
		return be64_to_cpu(((struct xfs_agf *)bp->b_addr)->agf_lsn);
	case MXFS_AGI_MAGIC:
		return be64_to_cpu(((struct xfs_agi *)bp->b_addr)->agi_lsn);
	case MXFS_AGFL_MAGIC:
		return be64_to_cpu(((struct xfs_agfl *)bp->b_addr)->agfl_lsn);
	default:
		/* short-pointer (AG) btree blocks: bnobt/cntbt/inobt/finobt/rmap */
		return be64_to_cpu(
			((struct xfs_btree_block *)bp->b_addr)->bb_u.s.bb_lsn);
	}
}

bool
mxfs_buf_is_undestaged(struct xfs_buf *bp)
{
	unsigned long		li_flags;
	xfs_lsn_t		bli_lsn, payload_lsn;
	bool			by_lsn, by_seq;

	if (!bp)
		return false;
	/* In the CIL: pinned, not yet even in the AIL — definitely un-destaged. */
	if (xfs_buf_ispinned(bp))
		return true;
	/* callers include lock-free walks: read the log item under RCU
	 * (mxfs_buf_bli_peek), never through a held pointer */
	if (!mxfs_buf_bli_peek(bp, &li_flags, &bli_lsn))
		return false;		/* no log item ever, or freed at write
					 * completion — content is on disk */
	if (!test_bit(XFS_LI_IN_AIL, &li_flags))
		/*
		 * (b62r4 ROOT, PROVEN by
		 * P110@18:11:38.727064): a BLI exists from first modification
		 * until xfs_buf_item_done at WRITE COMPLETION — so a live BLI
		 * that is neither pinned nor in the AIL is in the async
		 * CIL→AIL transition window (unpinned by the commit-record
		 * callback, AIL insertion not yet visible).  The old
		 * `return false` called that DESTAGED; the P117 release-path
		 * stale-clean then cleared XBF_DONE on a bnobt mid free-chain
		 * (deferred AG unlock between two back-to-back frees), the
		 * next free cold-read the LAGGING platter image over the
		 * committed-unwritten insert, and computed a right-merge on
		 * the reverted base → bnobt/cntbt permanently disagree about
		 * the first free → peer's `i != 1` shutdown.  A live BLI not
		 * yet in the AIL is committed-unwritten by construction:
		 * report undestaged.
		 */
		return true;
	payload_lsn = mxfs_ag_meta_payload_lsn(bp);
	/* li_lsn strictly newer than the LSN last stamped at write-submit => the
	 * current content has not been written since it was last modified, if this
	 * node stamped it */
	by_lsn = XFS_LSN_CMP(bli_lsn, payload_lsn) > 0;
	if (!mxfs_buf_is_ag_metadata(bp))
		return by_lsn;
	by_seq = READ_ONCE(bp->b_mxfs_logged_seq) !=
		 READ_ONCE(bp->b_mxfs_written_seq);
	if (by_seq)
		atomic_inc(&mxfs_agmeta_unwritten_ail_n);
	if (by_seq != by_lsn) {
		atomic_inc(by_seq ? &mxfs_agmeta_lsn_false_clean_n :
				    &mxfs_agmeta_lsn_false_owed_n);
		if (by_seq)
			mxfs_probe_ratelimited("mxfs: P-AGMETA-LSN-FALSE-CLEAN daddr=%lld ops=%s li_lsn=%llx header_lsn=%llx lseq=%u wseq=%u used=%s comm=%s -- the header LSN calls an unwritten change written: another node's journal stamped it\n",
				(long long)xfs_buf_daddr(bp),
				bp->b_ops && bp->b_ops->name ?
					bp->b_ops->name : "?",
				(unsigned long long)bli_lsn,
				(unsigned long long)payload_lsn,
				READ_ONCE(bp->b_mxfs_logged_seq),
				READ_ONCE(bp->b_mxfs_written_seq),
				READ_ONCE(mxfs_agmeta_undestaged_seq) ?
					"counters" : "lsn", current->comm);
	}
	return READ_ONCE(mxfs_agmeta_undestaged_seq) ? by_seq : by_lsn;
}

/*
 * destaged-vs-undestaged discriminator for DIRECTORY metadata
 * buffers (dir3 data/block/leaf/free, da3 node) and dir data-fork BMBT
 * blocks.  Needed because the dpn=100 storm's true silent dirent loss
 * (node3_dir63/64 vanished cluster-wide after successful creates) was
 * produced by the in-AIL skip in xfs_da_read_buf: a dir block whose
 * content was drained-durable at release but whose BLI lingers in the AIL
 * was treated as "this node's committed unwritten work" and NOT refreshed
 * on the next tenure — the subsequent RMW added our new entry to a base
 * image missing the peer's entries and clobbered them on destage.
 * (The original payload-LSN implementation was replaced in run14d —
 * see the comment inside.)
 */
bool
mxfs_dir_buf_is_undestaged(struct xfs_buf *bp)
{
	if (!bp)
		return false;
	if (xfs_buf_ispinned(bp))
		return true;
	/*
	 * run14d (instrumented, PROVEN via P35A): the former payload-LSN
	 * compare here was cross-node-UNSAFE.  The LSN in a dir block's
	 * header is stamped by whichever node last write-submitted the
	 * block, from ITS OWN journal sequence; comparing it to our local
	 * li_lsn is meaningless.  Every observed misjudgement showed
	 * li_lsn < payload_lsn — impossible within one journal (the stamp
	 * is copied FROM li_lsn at submit, and re-logging only moves li_lsn
	 * forward), so the stamp provably came from a peer.  The false
	 * "destaged" verdict let xfs_da_read_buf re-read disk over our own
	 * committed-unwritten dirent inserts — the zero_silent_loss
	 * own-dirent ENOENT + durable-loss family (node5_dir33 et al).
	 *
	 * The node-local logged/written sequence pair is exact: every
	 * xfs_trans_log_buf bumps b_mxfs_logged_seq, every write submit
	 * snapshots it into b_mxfs_written_seq.  Unequal => this buffer
	 * carries local modifications that have not left for disk; equal =>
	 * the last local mods were submitted (the destaged-stale
	 * case stays refreshable, so the lost-update fix is kept).
	 */
	return bp->b_mxfs_logged_seq != bp->b_mxfs_written_seq;
}

/*
 * The pin count and then the log item's AIL membership, read in that order,
 * for a keep-or-drop decision on a cached buffer.  Returns the pin count's
 * verdict and sets *in_ail.
 *
 * Checkpoint completion inserts an item into the AIL and then unpins its
 * buffer (xlog_cil_ail_insert_batch), without the buffer lock.  A decision
 * that reads AIL membership first and the pin count second can land between
 * the two and see a block whose changes sit in a just-finished checkpoint,
 * unwritten, as neither pinned nor in the AIL, i.e. clean.  Measured at the
 * modify-path directory evict: the block was dropped, the next read took the
 * platter's older (or never-written) image, and the logged changes were lost
 * or the read failed as corrupt.  Read in this order, unpinned means any
 * checkpoint that carried the item has already put it in the AIL; the
 * barrier pairs with the unpin's atomic decrement.
 */
bool
mxfs_buf_read_pin_then_ail(struct xfs_buf *bp, bool *in_ail)
{
	struct xfs_buf_log_item	*bip;
	bool			pinned = xfs_buf_ispinned(bp);

	smp_rmb();
	bip = bp->b_log_item;
	*in_ail = bip && test_bit(XFS_LI_IN_AIL, &bip->bli_item.li_flags);
	return pinned;
}

/*
 * ROOT FIX for the dir_reuse_coherency round-1
 * format-transition durable loss (PROVEN dirwr trace + 2× design review
 * consult on the captured bytes).  A dir format transition
 * (block->leaf / sf->block / leaf->node) REUSES the SAME daddr for dir
 * block 0 while changing its on-disk magic/ops IN PLACE, WITHOUT advancing
 * any cluster-visible dir generation.  A pre-conversion cached image of
 * that daddr (carrying the OLD format + content) therefore stays
 * b_mxfs_dir_gen == i_dlm_dir_gen = "current" to every gen-keyed
 * read-invalidation (xfs_da_read_buf) and write-submit guard
 * (dir_ex_write_guard / dataclobber, both keyed on bgen < dir_gen); a later
 * AIL/delwri writeback of that stale image overwrites the post-conversion
 * data block, durably dropping the just-added dirent.  PROVEN byte-exact:
 * node7 journals node7_f1 -> daddr120, then daddr120 is written WITHOUT it
 * (24 block-fmt entries), node6 writes daddr120 as xfs_dir3_BLOCK — all
 * gen==2.
 *
 * Bump i_dlm_dir_gen at the conversion site so every pre-conversion cached
 * buffer is now detectably stale (bgen < dir_gen), and stamp the LIVE
 * converted buffers (dbp = block0-now-data, lbp = new leaf) to the new gen
 * so they stay authoritative.  Advance loaded_gen in lockstep: WE did this
 * modification in-core, so our base is NOT a stale peer base
 * (gen==loaded_gen => no spurious self-skip / stale-base reload of our own
 * just-converted fork).  Handoff-independent (unlike mxfs_dir_gen_per_handoff,
 * which is capped <= loaded_gen and misses 2nd+ intra-round fast-path
 * handoffs): the bump happens on the actual conversion, every time.
 */
int mxfs_dir_conv_genbump;	/* DEFAULT 0 — conversion-site gen bump did NOT fix the loss (the root is the modify-evict keep-guard, not a missing conversion bump); kept as an A/B lever. */
module_param_named(dir_conv_genbump, mxfs_dir_conv_genbump, int, 0644);
MODULE_PARM_DESC(dir_conv_genbump,
		 "Bump dir gen on block<->leaf<->node format transition so "
		 "pre-conversion cached blocks are detected stale (1=on default)");

void
mxfs_dir_gen_bump_on_convert(struct xfs_inode *dp, struct xfs_buf *dbp,
			     struct xfs_buf *lbp)
{
	struct xfs_mount	*mp;

	if (!mxfs_dir_conv_genbump || !dp)
		return;
	mp = dp->i_mount;
	if (!mp->m_mxfs_dlm || mxfs_v5_dlm_is_single_node(mp->m_mxfs_dlm) ||
	    !S_ISDIR(VFS_I(dp)->i_mode))
		return;

	dp->i_dlm_dir_gen++;
	if (dp->i_dlm_dir_loaded_gen < dp->i_dlm_dir_gen)
		dp->i_dlm_dir_loaded_gen = dp->i_dlm_dir_gen;
	if (dbp)
		dbp->b_mxfs_dir_gen = dp->i_dlm_dir_gen;
	if (lbp)
		lbp->b_mxfs_dir_gen = dp->i_dlm_dir_gen;
	if (unlikely(mxfs_dirwr_enabled || mxfs_instr_enabled))
		mxfs_pal_log(MXFS_LOG_DEBUG,
			"mxfs: P36-CONV-GENBUMP ino=%llu new_gen=%llu loaded=%u",
			(unsigned long long)dp->i_ino,
			(unsigned long long)dp->i_dlm_dir_gen,
			dp->i_dlm_dir_loaded_gen);
}

/*
 * dir data-fork BMBT read coherency (instrumented, PROVEN family:
 * 3 nodes shut down on "ir.loaded != ifp->if_nextents" in
 * xfs_iread_extents during the 16-node dpn=100 mkdir storm once the
 * shared dir's data fork went BTREE).  After a DLM reload of a grown
 * dir, the dinode (and thus if_broot + if_nextents) is FRESH — the
 * reload stales+re-reads the inode cluster buffer — but the bmbt CHILD
 * blocks the lazy xfs_iread_extents walk visits are read through the
 * normal buffer cache, and NOTHING invalidated those: dir DATA/LEAF
 * blocks are covered by the v0.4.7 b_mxfs_dir_gen hook in
 * xfs_da_read_buf, AG btrees by mxfs_ag_meta_invalidate_stale, the
 * dinode by the reload itself — bmbt children were the uncovered
 * class.  A peer's grow rewrites a bmbt block IN PLACE at the same
 * daddr, so our cached copy is stale yet XBF_DONE → the walk loads a
 * prior-tenure record count that mismatches the fresh if_nextents →
 * EFSCORRUPTED shutdown.  Same gen scheme as the da hook: invalidate a
 * CLEAN cached bmbt block whose b_mxfs_dir_gen lags the owning dir's
 * i_dlm_dir_gen (bumped on every reload), stamp on invalidate.
 * Deadlock-safe: XBF_TRYLOCK; skip dirty/in-AIL/pinned/delwri (our
 * copy is then authoritative).  Self-gates: multi-node dirs only.
 */
void
mxfs_dir_bmbt_invalidate_stale(struct xfs_inode *dp, xfs_daddr_t d, int len)
{
	struct xfs_mount	*mp;
	struct xfs_buf		*cbp = NULL;

	if (!dp)
		return;
	mp = dp->i_mount;
	if (!mp->m_mxfs_dlm || mxfs_v5_dlm_alone_skips(mp->m_mxfs_dlm, MXFS_SS_DIR_BMBT_INVAL) ||
	    !S_ISDIR(VFS_I(dp)->i_mode) || dp->i_dlm_dir_gen == 0)
		return;
	/*
	 * ROOT FIX for zero_silent_loss: only
	 * invalidate the cached bmbt leaf when the in-core extent list is NOT
	 * loaded (need_iread).  When the iext tree IS loaded it is the
	 * authoritative in-core copy of the dir's extent map, and the
	 * transaction machinery keeps the cached bmbt leaf buffer in lockstep
	 * with it.  Clearing XBF_DONE here makes the bmbt cursor's very next
	 * read (e.g. inside xfs_bmap_add_extent_hole_real during a mkdir)
	 * cold-fetch the STALE on-disk leaf, reverting the leaf buffer away
	 * from the loaded iext tree by exactly the in-flight record.  Proven
	 * live on the 16-node dpn=100 storm: P64-LEFTCONTIG-DESYNC ino=131
	 * iext=N leaf_numrecs=N-1 comm=mkdir -> xfs_bmap_add_extent_hole_real
	 * i!=1 -> xfs_trans_cancel -> shutdown; and the torn (dinode=N,
	 * leaf=N-1) image a peer then reads as P59-IREAD-MISMATCH loaded=N-1
	 * if_nextents=N.  This is the exact revert documented for the
	 * sibling evict path (mxfs_dir_evict_bmbt_blocks is gated need_iread at
	 * its call site, mxfs_dir_drain_evict_data_blocks) and the tenure
	 * authority guard the AG sibling carries (mxfs_ag_meta_invalidate_stale,
	 * ); the bmbt hook was added without either guard.
	 * need_iread==1 is precisely the reload / xfs_iread_extents window the
	 * hook was built for (cold-read a peer's fresh children), so the
	 * fix is fully preserved.
	 */
	if (!xfs_need_iread_extents(&dp->i_df))
		return;
	if (xfs_buf_incore(mp->m_ddev_targp, d, len, XBF_TRYLOCK, &cbp) != 0 ||
	    !cbp)
		return;
	{
		struct xfs_buf_log_item	*bip = cbp->b_log_item;
		bool dirty = bip && test_bit(XFS_LI_DIRTY,
					     &bip->bli_item.li_flags);
		bool in_ail = bip && test_bit(XFS_LI_IN_AIL,
					      &bip->bli_item.li_flags);

		/* FIX-14: undestaged check unconditional (the
		 * in_ail gate was the CIL-window bypass — see the P-DE-BLK
		 * site). */
		if ((cbp->b_flags & XBF_DONE) &&
		    cbp->b_mxfs_dir_gen != dp->i_dlm_dir_gen &&
		    !dirty &&
		    !mxfs_dir_buf_is_undestaged(cbp) &&
		    !xfs_buf_ispinned(cbp) &&
		    !(cbp->b_flags & _XBF_DELWRI_Q)) {
			if (unlikely(mxfs_dirwr_enabled || mxfs_instr_enabled))
				mxfs_probe_ratelimited(
					"mxfs: P133-BMBT-INVAL ino=%llu daddr=%lld buf_gen=%u inode_gen=%u -> re-read\n",
					(unsigned long long)dp->i_ino, (long long)d,
					cbp->b_mxfs_dir_gen, dp->i_dlm_dir_gen);
			cbp->b_flags &= ~(XBF_DONE | _XBF_FUA_FRESH);
			cbp->b_mxfs_dir_gen = dp->i_dlm_dir_gen;
		} else if ((cbp->b_flags & XBF_DONE) &&
			   cbp->b_mxfs_dir_gen != dp->i_dlm_dir_gen) {
			mxfs_probe_ratelimited(
				"mxfs: P133-BMBT-STALE-SKIP ino=%llu daddr=%lld buf_gen=%u inode_gen=%u dirty=%d in_ail=%d pin=%d delwri=%d\n",
				(unsigned long long)dp->i_ino, (long long)d,
				cbp->b_mxfs_dir_gen, dp->i_dlm_dir_gen,
				dirty, in_ail, xfs_buf_ispinned(cbp),
				!!(cbp->b_flags & _XBF_DELWRI_Q));
		}
	}
	xfs_buf_relse(cbp);
}

/*
 * AG free-space read coherency.  Invalidate a cached AG-metadata
 * buffer (agf/agi/agfl/bnobt/cntbt/inobt/finobt) at [d, d+len) whose stamp
 * lags pag->pag_dlm_meta_gen (bumped on every fresh AG acquire), so the
 * caller's sanctioned read FUA-re-reads a peer's committed free-space and we
 * don't double-allocate (-> bmap/SB corruption under concurrent rename).
 * Deadlock-safe: XBF_TRYLOCK, and skip a dirty/pinned/delwri buffer (our copy
 * is then authoritative — clearing XBF_DONE on it would lose our update / trip
 * the write verifier).  Mirrors xfs_da_read_buf's i_dlm_dir_gen invalidation.
 * Multi-node only; no-op single-node or when nothing is cached.
 */
/*
 * THE AGFL GETS THE SAME READ-TIME TENURE CHECK AS THE AGF.
 *
 * A fresh AG grant makes holders visible (xfs_mxfs_ag_lock.c) before the
 * acquirer's invalidation walk runs, and a local sibling can nest on the grant
 * in between.  xfs_read_agf / xfs_read_agi and every AG btree block read call
 * mxfs_ag_meta_invalidate_stale first, so a prior-tenure copy is re-read; the
 * AGFL read did not, so such a sibling read the fresh AGF but the AGFL cached
 * from the earlier tenure, with XBF_DONE, and indexed the fresh
 * agf_flfirst/agf_fllast into free-list entries a peer may have consumed and
 * replaced -- then logged an AGF/AGFL change computed from that mix, and the
 * walk cannot make that holder re-read.  agfl_read_gen_hook=1 (default) runs
 * the hook before the AGFL read; 0 = no check, as before (the same-build
 * control).  agfl_read_prior_n counts, at either setting, AGFL reads that
 * found a cached copy from an earlier tenure, behind the AG's meta generation,
 * with XBF_DONE -- the copy the control trusts and the hook re-reads.
 */
/*
 * (D-SOLE-SURVIVOR-AG-META-READS-SKIP-THE-READ-TIME-CHECK-IN-THE-FRESH-GRANT-
 * WINDOW) Who may skip the AG-metadata read-time check (mxfs_agfl_read_gen,
 * mxfs_ag_meta_invalidate_stale) because it is alone?  A mount that has never
 * had a peer holds nothing but its own images.  A SOLE SURVIVOR -- alone now,
 * multi-node earlier in this mount -- holds copies it cached before a departed
 * peer's last tenure on the AG: a clean departure runs no cached-view
 * invalidation, so they stay stale until its next fresh grant's walk, and a
 * sibling nested on that grant before the walk read them unchecked.
 * ag_meta_sole_survivor_check=1 (the default): only a never-multi mount skips;
 * a sole survivor runs the check (the window drop and the generation test) as a
 * multi-node mount does.  0 = every single-node mount skips, as before (the
 * same-build control).  Read at each check.  Default 1 after the A/B on the
 * three-departure shape (lapq_sol5: controls read stale AG headers in the
 * window in 3 of 3 exposed laps, the switch in 0 of 3).
 */
static int mxfs_ag_meta_sole_survivor_check = 1;
module_param_named(ag_meta_sole_survivor_check, mxfs_ag_meta_sole_survivor_check, int, 0644);
MODULE_PARM_DESC(ag_meta_sole_survivor_check,
	"a sole survivor (alone now, multi-node earlier in this mount) runs the AG-metadata read-time check: 1=on (default), 0=every single-node mount skips it (the control)");
static atomic_t mxfs_ag_meta_sole_checked_n = ATOMIC_INIT(0);
module_param_named(ag_meta_sole_checked_n, mxfs_ag_meta_sole_checked_n.counter, int, 0644);
MODULE_PARM_DESC(ag_meta_sole_checked_n,
	"AG-metadata read-time checks a sole survivor ran that the control would have skipped (ag_meta_sole_survivor_check=1)");

/* may this single-node mount skip the read-time check?  Only one that never
 * had a peer, with the switch on; every single-node mount with it off */
static bool
mxfs_ag_meta_alone_skips(struct xfs_mount *mp)
{
	if (!READ_ONCE(mxfs_ag_meta_sole_survivor_check) ||
	    !mxfs_v5_dlm_sole_survivor(mp->m_mxfs_dlm))
		return true;
	atomic_inc(&mxfs_ag_meta_sole_checked_n);
	return false;
}

static int mxfs_agfl_read_gen_hook = 1;
module_param_named(agfl_read_gen_hook, mxfs_agfl_read_gen_hook, int, 0644);
MODULE_PARM_DESC(agfl_read_gen_hook,
	"the AGFL read re-reads a cached AGFL from an earlier AG tenure, as the AGF/AGI/btree reads do (1, default); 0 = it trusts the cached copy, as before (same-build control)");
static atomic_t mxfs_agfl_read_prior_n = ATOMIC_INIT(0);
module_param_named(agfl_read_prior_n, mxfs_agfl_read_prior_n.counter, int, 0644);
MODULE_PARM_DESC(agfl_read_prior_n,
	"AGFL reads that found a cached AGFL from an earlier AG tenure, behind the AG's meta generation, with XBF_DONE (either setting of agfl_read_gen_hook; a copy the walk already re-read also counts, its generation stamp is not advanced by that path)");
/* the hole itself: such a read made while a fresh grant's walk is pending
 * (pag_mxfs_walk_pending), i.e. by a sibling nested before the walk */
static atomic_t mxfs_agfl_read_prewalk_n = ATOMIC_INIT(0);
module_param_named(agfl_read_prewalk_n, mxfs_agfl_read_prewalk_n.counter, int, 0644);
MODULE_PARM_DESC(agfl_read_prewalk_n,
	"of agfl_read_prior_n, reads made while a fresh grant's invalidation walk had not finished: a sibling about to use an earlier tenure's AGFL (trusted with agfl_read_gen_hook=0, re-read with 1)");

/*
 * INSIDE A FRESH GRANT'S PRE-WALK WINDOW, AN AG-METADATA READ DROPS AN EARLIER
 * TENURE'S COPY ON THE WALK'S OWN TERMS.
 *
 * Every AG-metadata read (AGF, AGI, AGFL, AG btree blocks) runs
 * mxfs_ag_meta_invalidate_stale first, whose test is the buffer's generation
 * stamp against the AG's.  That stamp read current on copies that differed
 * from the platter (lapq_agt9: 15-34 such AGFLs a node a lap) whenever a CAW
 * fresh grant found its lock slot generation unchanged and so did not advance
 * the meta generation (ag_fresh_gen_bump, below, now advances it), and a
 * sibling nested on the grant before the walk would use it.  The walk about to
 * run drops every cached AG-metadata buffer it can lock; while it is pending
 * (pag_mxfs_walk_pending), a read drops the buffer it is about to read on the
 * same terms -- clean (not dirty, pinned, in the AIL, delwri-queued or under
 * write), XBF_DONE, and not modified by this node in this tenure (b_tenure_id,
 * stamped when a transaction logs it) -- with no generation test at all.  At
 * worst a current copy is read again.  ag_window_drop=0 restores the
 * generation test alone (the same-build control); ag_window_drop_n counts.
 */
static int mxfs_ag_window_drop = 1;
module_param_named(ag_window_drop, mxfs_ag_window_drop, int, 0644);
MODULE_PARM_DESC(ag_window_drop,
	"inside a fresh AG grant's pre-walk window, an AG-metadata read drops a clean cached copy not modified in this tenure, as the walk would (1, default); 0 = the generation test alone (same-build control)");
static atomic_t mxfs_ag_window_drop_n = ATOMIC_INIT(0);
module_param_named(ag_window_drop_n, mxfs_ag_window_drop_n.counter, int, 0644);
MODULE_PARM_DESC(ag_window_drop_n,
	"AG-metadata copies (AGF/AGI/AGFL/btree) a read dropped inside a fresh grant's pre-walk window");

/*
 * A dropped AGF or AGI is re-read from the platter, but the in-core summary
 * built from it (pagf_*, pagi_*) is rebuilt only while XFS_AGSTATE_AGF_INIT /
 * AGI_INIT is clear.  The fresh grant clears them when it bumps the meta
 * generation; in the generation-current case (a CAW grant whose slot
 * generation read unchanged, with ag_fresh_gen_bump=0) they are
 * still set, so the reader would get the platter's header beside the previous
 * tenure's summary -- the desync the walk clears both bits for
 * (xfs_mxfs_buf.c, P15).  So the fresh grant clears both bits after its
 * generation check whatever it found (mxfs_ag_grant_summary_reset,
 * xfs_mxfs_ag_lock.c, under pag_dlm_lock before the grant's holders are
 * visible: what the walk does a moment later, done before any sibling can
 * read -- this also covers a header not in the buffer cache at all, which
 * has no drop), and dropping the header clears its bit again under the
 * header's buffer lock.  The read that follows rebuilds the summary from what
 * it read; the rebuild folds only the difference into the counters
 * (mxfs_pag_agf_reinit / mxfs_pag_agi_reinit), so a summary that already
 * agreed moves nothing.  ag_window_drop_summary=0 leaves the summary at both
 * points (same-build control).
 */
static int mxfs_ag_window_drop_summary = 1;
module_param_named(ag_window_drop_summary, mxfs_ag_window_drop_summary, int, 0644);
MODULE_PARM_DESC(ag_window_drop_summary,
	"a fresh AG grant clears the AGF/AGI summary init bits whatever the generation says, and a pre-walk window drop of the AGF/AGI clears its bit, as the walk does, so a window read rebuilds pagf/pagi from the header it reads (1, default); 0 = the summary is left as it was (same-build control)");
static atomic_t mxfs_ag_window_drop_summary_n = ATOMIC_INIT(0);
module_param_named(ag_window_drop_summary_n, mxfs_ag_window_drop_summary_n.counter, int, 0644);
MODULE_PARM_DESC(ag_window_drop_summary_n,
	"AGF/AGI window drops that cleared a summary init bit that was set");
static atomic_t mxfs_ag_grant_summary_reset_n = ATOMIC_INIT(0);
module_param_named(ag_grant_summary_reset_n, mxfs_ag_grant_summary_reset_n.counter, int, 0644);
MODULE_PARM_DESC(ag_grant_summary_reset_n,
	"fresh AG grants whose AGF/AGI summary init bits were still set after the generation check and were cleared by ag_window_drop_summary");
/* window reads of the AGF/AGI that found the header not cached (no drop to
 * make; the grant's reset is what rebuilds the summary for these) */
static atomic_t mxfs_ag_window_hdr_uncached_n = ATOMIC_INIT(0);
module_param_named(ag_window_hdr_uncached_n, mxfs_ag_window_hdr_uncached_n.counter, int, 0644);
MODULE_PARM_DESC(ag_window_hdr_uncached_n,
	"AGF/AGI reads inside a fresh grant's pre-walk window that found the header not in the buffer cache");

/* caller holds pag_dlm_lock, at a fresh grant before its holders are visible */
void
mxfs_ag_grant_summary_reset(struct xfs_perag *pag)
{
	bool	f, i;

	if (!READ_ONCE(mxfs_ag_window_drop_summary))
		return;
	f = test_and_clear_bit(XFS_AGSTATE_AGF_INIT, &pag->pag_opstate);
	i = test_and_clear_bit(XFS_AGSTATE_AGI_INIT, &pag->pag_opstate);
	if (f || i)
		atomic_inc(&mxfs_ag_grant_summary_reset_n);
}

/*
 * A FRESH CAW GRANT ADVANCES THE AG'S META GENERATION EVEN WHEN THE SLOT'S
 * GENERATION READS UNCHANGED.
 *
 * Every AG-metadata read trusts a cached copy whose b_mxfs_ag_gen is not
 * behind pag_dlm_meta_gen (mxfs_ag_meta_invalidate_stale), on the premise that
 * a fresh grant advances the meta generation whenever a peer may have changed
 * the AG.  On CAW the fresh grant advanced it only when the AG lock slot's
 * on-disk generation differed from the one this node last saw.  That counter
 * is the slot's ABA counter, and a slot claim writes it as 1 (dlm_caw.c), so a
 * grant that claims the slot afresh reads 1 again after a peer's whole tenure:
 * the meta generation stayed put and earlier-tenure copies that differed from
 * the platter read current (lapq_agt9: why=gen, buf_tenure < tenure, meta_gen
 * unchanged over three fresh grants in a row,
 * D-AG-META-GEN-STAMPED-CURRENT-ON-A-COPY-THAT-DIFFERS-FROM-THE-PLATTER).
 * A fresh grant follows this node's release of the slot, after which a peer
 * may have held the AG, so it advances the generation as the TCP and
 * read-failure branches always have.  The fresh walk re-reads every cached
 * AG-metadata buffer at a fresh grant anyway, so the advance costs no more
 * reads than the walk makes; what it adds is the generation guard for reads
 * the walk does not cover -- a sibling's read before the walk reaches the
 * buffer, and the discard of an earlier tenure's in-AIL log-tail artifact.
 * ag_fresh_gen_bump=0 keeps the slot-generation test alone (the same-build
 * control).  The counters say how each CAW fresh grant's check came out.
 * With the window drop off and the bump off, 12-21 window reads a node a lap
 * returned an AGFL, AGF or AGI that differed from the platter, every one
 * stamped by a platter read one tenure back; with the bump, none over the
 * same number of reads (lapq_ggs1).
 */
static int mxfs_ag_fresh_gen_bump = 1;
module_param_named(ag_fresh_gen_bump, mxfs_ag_fresh_gen_bump, int, 0644);
MODULE_PARM_DESC(ag_fresh_gen_bump,
	"a CAW fresh AG grant whose lock slot generation reads unchanged still advances the AG's meta generation (1, default); 0 = the slot-generation test alone (same-build control)");
static atomic_t mxfs_ag_grant_gen_n[3];
module_param_named(ag_grant_gen_advanced_n, mxfs_ag_grant_gen_n[0].counter, int, 0644);
module_param_named(ag_grant_gen_same_n, mxfs_ag_grant_gen_n[1].counter, int, 0644);
module_param_named(ag_grant_gen_noread_n, mxfs_ag_grant_gen_n[2].counter, int, 0644);
MODULE_PARM_DESC(ag_grant_gen_same_n,
	"fresh AG grants whose lock slot generation read unchanged (ag_grant_gen_advanced_n: it moved; ag_grant_gen_noread_n: no slot generation, TCP or a failed read -- these always advance)");
static atomic_t mxfs_ag_fresh_gen_bump_n = ATOMIC_INIT(0);
module_param_named(ag_fresh_gen_bump_n, mxfs_ag_fresh_gen_bump_n.counter, int, 0644);
MODULE_PARM_DESC(ag_fresh_gen_bump_n,
	"fresh AG grants with an unchanged slot generation whose meta generation ag_fresh_gen_bump advanced");

/* caller holds pag_dlm_lock, at a fresh grant before its holders are visible */
bool
mxfs_ag_fresh_gen_outcome(struct xfs_perag *pag, int outcome, u64 disk_gen)
{
	int	n;

	if (outcome < 0 || outcome > 2)
		return false;
	n = atomic_inc_return(&mxfs_ag_grant_gen_n[outcome]);
	if (outcome != 1)
		return false;
	if (n <= 16 || (n & 1023) == 0)
		mxfs_probe("mxfs: P-AG-GRANT-GEN-SAME agno=%u disk_gen=%llu seen=%llu meta_gen=%llu tenure=%llu bump=%d n=%d -- fresh grant read the lock slot generation unchanged\n",
			pag_agno(pag), (unsigned long long)disk_gen,
			(unsigned long long)pag->pag_dlm_disk_gen_seen,
			(unsigned long long)pag->pag_dlm_meta_gen,
			(unsigned long long)pag->ag_dlm_tenure_id,
			READ_ONCE(mxfs_ag_fresh_gen_bump), n);
	if (!READ_ONCE(mxfs_ag_fresh_gen_bump))
		return false;
	atomic_inc(&mxfs_ag_fresh_gen_bump_n);
	return true;
}

static void
mxfs_ag_meta_window_drop(struct xfs_mount *mp, struct xfs_perag *pag,
			 xfs_daddr_t d, int len)
{
	struct xfs_buf		*cbp = NULL;
	struct xfs_buf_log_item	*bip;
	bool			in_ail, pinned;
	int			err;

	if (!READ_ONCE(mxfs_ag_window_drop) ||
	    !READ_ONCE(pag->pag_mxfs_walk_pending))
		return;
	err = xfs_buf_incore(mp->m_ddev_targp, d, len, XBF_TRYLOCK, &cbp);
	if (err || !cbp) {
		xfs_agnumber_t	agno = pag_agno(pag);

		if (err != -EAGAIN &&
		    (d == XFS_AG_DADDR(mp, agno, XFS_AGF_DADDR(mp)) ||
		     d == XFS_AG_DADDR(mp, agno, XFS_AGI_DADDR(mp))))
			atomic_inc(&mxfs_ag_window_hdr_uncached_n);
		return;
	}
	bip = cbp->b_log_item;
	pinned = mxfs_buf_read_pin_then_ail(cbp, &in_ail);
	if ((cbp->b_flags & XBF_DONE) && !pinned && !in_ail &&
	    !(cbp->b_flags & (_XBF_DELWRI_Q | XBF_WRITE)) &&
	    !(bip && test_bit(XFS_LI_DIRTY, &bip->bli_item.li_flags)) &&
	    !(pag->ag_dlm_tenure_id &&
	      cbp->b_tenure_id == pag->ag_dlm_tenure_id)) {
		cbp->b_flags &= ~(XBF_DONE | _XBF_FUA_FRESH);
		cbp->b_mxfs_ag_gen = pag->pag_dlm_meta_gen;
		cbp->b_mxfs_ag_gen_tenure = pag->ag_dlm_tenure_id;
		cbp->b_mxfs_ag_gen_site = MXFS_AG_GEN_SITE_WINDOW;
		atomic_inc(&mxfs_ag_window_drop_n);
		if (READ_ONCE(mxfs_ag_window_drop_summary)) {
			xfs_agnumber_t	agno = pag_agno(pag);
			int		bit = -1;

			if (d == XFS_AG_DADDR(mp, agno, XFS_AGF_DADDR(mp)))
				bit = XFS_AGSTATE_AGF_INIT;
			else if (d == XFS_AG_DADDR(mp, agno, XFS_AGI_DADDR(mp)))
				bit = XFS_AGSTATE_AGI_INIT;
			if (bit >= 0 && test_and_clear_bit(bit, &pag->pag_opstate))
				atomic_inc(&mxfs_ag_window_drop_summary_n);
		}
	}
	xfs_buf_relse(cbp);
}
/* of agfl_read_prewalk_n, reads after which the hook had dropped the copy
 * (XBF_DONE cleared, generation advanced): the read went to the platter */
static atomic_t mxfs_agfl_prewalk_reread_n = ATOMIC_INIT(0);
module_param_named(agfl_prewalk_reread_n, mxfs_agfl_prewalk_reread_n.counter, int, 0644);
MODULE_PARM_DESC(agfl_prewalk_reread_n,
	"of agfl_read_prewalk_n, reads whose earlier-tenure copy the hook dropped so the read went to the platter (0 with agfl_read_gen_hook=0)");
/* TEST ONLY: sibling AGFL tenure checks made by dbg_fresh_walk_agfl_read */
static atomic_t mxfs_dbg_agfl_window_read_n = ATOMIC_INIT(0);
module_param_named(dbg_agfl_window_read_n, mxfs_dbg_agfl_window_read_n.counter, int, 0644);
MODULE_PARM_DESC(dbg_agfl_window_read_n,
	"TEST ONLY: AGFL tenure checks dbg_fresh_walk_agfl_read made inside a fresh grant's pre-walk window");

void
mxfs_agfl_read_gen(struct xfs_mount *mp, struct xfs_perag *pag,
		   xfs_daddr_t d, int len)
{
	struct xfs_buf	*cbp = NULL;
	bool		prewalk = false;

	if (!mp->m_mxfs_dlm || (mxfs_v5_dlm_is_single_node(mp->m_mxfs_dlm) &&
				mxfs_ag_meta_alone_skips(mp)))
		return;
	/* the witness: the same tests the hook's discard arm starts from
	 * (needs a meta generation to compare against; the check below does
	 * not -- mxfs_ag_meta_invalidate_stale's window drop runs without one) */
	if (pag->pag_dlm_meta_gen &&
	    !xfs_buf_incore(mp->m_ddev_targp, d, len, XBF_TRYLOCK, &cbp) && cbp) {
		if ((cbp->b_flags & XBF_DONE) &&
		    pag->ag_dlm_tenure_id &&
		    cbp->b_tenure_id != pag->ag_dlm_tenure_id &&
		    cbp->b_mxfs_ag_gen < pag->pag_dlm_meta_gen) {
			int	n = atomic_inc_return(&mxfs_agfl_read_prior_n);

			if (READ_ONCE(pag->pag_mxfs_walk_pending)) {
				int	w = atomic_inc_return(
						&mxfs_agfl_read_prewalk_n);

				prewalk = true;
				if (w <= 64 || (w & 1023) == 0)
					pr_warn("mxfs: P-AGFL-READ-PREWALK agno=%u daddr=%lld buf_tenure=%llu tenure=%llu hook=%d n=%d comm=%s -- a sibling reads the AGFL before the fresh grant's walk; the cached copy is from an earlier tenure\n",
						pag_agno(pag), (long long)d,
						(unsigned long long)cbp->b_tenure_id,
						(unsigned long long)pag->ag_dlm_tenure_id,
						READ_ONCE(mxfs_agfl_read_gen_hook), w,
						current->comm);
			}
			if (n <= 32 || (n & 1023) == 0)
				mxfs_probe("mxfs: P-AGFL-READ-PRIOR agno=%u daddr=%lld buf_tenure=%llu tenure=%llu buf_gen=%llu gen=%llu hook=%d n=%d comm=%s -- the cached AGFL is from an earlier tenure\n",
					pag_agno(pag), (long long)d,
					(unsigned long long)cbp->b_tenure_id,
					(unsigned long long)pag->ag_dlm_tenure_id,
					(unsigned long long)cbp->b_mxfs_ag_gen,
					(unsigned long long)pag->pag_dlm_meta_gen,
					READ_ONCE(mxfs_agfl_read_gen_hook), n,
					current->comm);
		}
		xfs_buf_relse(cbp);
	}
	if (!READ_ONCE(mxfs_agfl_read_gen_hook))
		return;
	/* the AGF's check, its pre-walk window drop included */
	mxfs_ag_meta_invalidate_stale(mp, pag, d, len);
	/* did the hook drop the copy the window read would have used */
	if (prewalk && !xfs_buf_incore(mp->m_ddev_targp, d, len, XBF_TRYLOCK,
				       &cbp) && cbp) {
		if (!(cbp->b_flags & XBF_DONE) &&
		    cbp->b_mxfs_ag_gen == pag->pag_dlm_meta_gen)
			atomic_inc(&mxfs_agfl_prewalk_reread_n);
		xfs_buf_relse(cbp);
	}
}

/*
 * TEST ONLY (dbg_fresh_walk_agfl_read, xfs_mxfs_ag_lock.c): inside a fresh
 * grant's pre-walk window, run the tenure check a nested sibling's
 * xfs_alloc_read_agfl runs before its read -- trylocks only, so it cannot wait
 * on a buffer the acquiring task's caller holds.
 */
/*
 * TEST ONLY instrument for the window read: is the cached AGFL a copy that
 * differs from the platter?  At a fresh grant this node holds the AG and the
 * peer's changes were drained before it gave the AG up, so the platter is the
 * current AGFL.  Compares only a clean copy (XBF_DONE, not pinned, not in the
 * AIL, not dirty): one carrying this node's own committed change differs from
 * the platter legitimately.  1 = differs (stale), 0 = same, -1 = not compared
 * (not cached, not DONE, held, carrying our change, or the read failed).
 */
static atomic_t mxfs_agfl_window_cmp_n = ATOMIC_INIT(0);
module_param_named(agfl_window_cmp_n, mxfs_agfl_window_cmp_n.counter, int, 0644);
MODULE_PARM_DESC(agfl_window_cmp_n,
	"TEST ONLY: window AGFL copies compared with the platter (dbg_fresh_walk_agfl_read)");
static atomic_t mxfs_agfl_window_stale_before_n = ATOMIC_INIT(0);
module_param_named(agfl_window_stale_before_n, mxfs_agfl_window_stale_before_n.counter, int, 0644);
MODULE_PARM_DESC(agfl_window_stale_before_n,
	"TEST ONLY: window AGFL copies that differed from the platter before the tenure check (either setting)");
static atomic_t mxfs_agfl_window_stale_after_n = ATOMIC_INIT(0);
module_param_named(agfl_window_stale_after_n, mxfs_agfl_window_stale_after_n.counter, int, 0644);
MODULE_PARM_DESC(agfl_window_stale_after_n,
	"TEST ONLY: window AGFL copies still XBF_DONE after the tenure check and different from the platter -- what a sibling's read would use (the control keeps them; the fix must leave none)");

int mxfs_dbg_agfl_cycle_every;
module_param_named(dbg_agfl_cycle_every, mxfs_dbg_agfl_cycle_every, int, 0644);
MODULE_PARM_DESC(dbg_agfl_cycle_every,
	"TEST ONLY (default 0): every Nth xfs_alloc_fix_freelist takes one block off the AG free list and puts it straight back, so the AGFL sector changes in that node's tenure");
atomic_t mxfs_dbg_agfl_cycle_seq = ATOMIC_INIT(0);
atomic_t mxfs_dbg_agfl_cycle_n = ATOMIC_INIT(0);
module_param_named(dbg_agfl_cycle_n, mxfs_dbg_agfl_cycle_n.counter, int, 0644);
MODULE_PARM_DESC(dbg_agfl_cycle_n,
	"TEST ONLY: free-list get/put cycles dbg_agfl_cycle_every made");
atomic_t mxfs_agfl_put_n = ATOMIC_INIT(0);
module_param_named(agfl_put_n, mxfs_agfl_put_n.counter, int, 0644);
MODULE_PARM_DESC(agfl_put_n,
	"AGFL entries written by xfs_alloc_put_freelist on this node (what changes the AGFL sector a peer may have cached)");
/* why a window copy was not compared: not cached / held by another task /
 * not XBF_DONE / carrying this node's change (pinned, in the AIL, dirty,
 * delwri) / the platter read failed */
static atomic_t mxfs_agfl_window_skip_n[5];
module_param_named(agfl_window_skip_uncached_n, mxfs_agfl_window_skip_n[0].counter, int, 0644);
module_param_named(agfl_window_skip_held_n, mxfs_agfl_window_skip_n[1].counter, int, 0644);
module_param_named(agfl_window_skip_notdone_n, mxfs_agfl_window_skip_n[2].counter, int, 0644);
module_param_named(agfl_window_skip_own_n, mxfs_agfl_window_skip_n[3].counter, int, 0644);
module_param_named(agfl_window_skip_readerr_n, mxfs_agfl_window_skip_n[4].counter, int, 0644);
MODULE_PARM_DESC(agfl_window_skip_uncached_n,
	"TEST ONLY: window AGFL checks that found no cached AGFL (the others: _held_n, _notdone_n, _own_n, _readerr_n)");

/* TEST ONLY: why a stale window AGFL survived the tenure check: stamped this
 * tenure / generation not behind / neither */
static atomic_t mxfs_agfl_window_kept_why_n[3];
module_param_named(agfl_window_kept_tenure_n, mxfs_agfl_window_kept_why_n[0].counter, int, 0644);
module_param_named(agfl_window_kept_gen_n, mxfs_agfl_window_kept_why_n[1].counter, int, 0644);
module_param_named(agfl_window_kept_other_n, mxfs_agfl_window_kept_why_n[2].counter, int, 0644);
MODULE_PARM_DESC(agfl_window_kept_gen_n,
	"TEST ONLY: stale window AGFLs the tenure check kept because their generation stamp was not behind the AG's (the others: _tenure_n, _other_n)");

static int
mxfs_agfl_window_compare(struct xfs_mount *mp, xfs_daddr_t d, int len)
{
	struct xfs_buf	*cbp = NULL;
	struct xfs_buf	*pbp = NULL;
	int		rc = -1;
	int		why = -1;

	{
		/* trylock only: -EAGAIN = cached and held, anything else with
		 * no buffer = not cached */
		int	err = xfs_buf_incore(mp->m_ddev_targp, d, len,
					     XBF_TRYLOCK, &cbp);

		if (err || !cbp) {
			cbp = NULL;
			why = err == -EAGAIN ? 1 : 0;
		}
	}
	if (cbp) {
		if (!(cbp->b_flags & XBF_DONE) || !cbp->b_addr) {
			why = 2;
		} else {
			struct xfs_buf_log_item	*bip = cbp->b_log_item;
			bool			in_ail;
			bool			pinned = mxfs_buf_read_pin_then_ail(cbp, &in_ail);

			if (pinned || in_ail || (cbp->b_flags & _XBF_DELWRI_Q) ||
			    (bip && test_bit(XFS_LI_DIRTY, &bip->bli_item.li_flags))) {
				why = 3;
			} else if (xfs_buf_read_uncached(mp->m_ddev_targp, d, len,
							 &pbp, NULL)) {
				why = 4;
			} else {
				/* the free-block entries only: the header's
				 * agfl_lsn/agfl_crc differ whenever another
				 * node last wrote the sector, with the same
				 * free list (lapq_agt8: first_diff=30, in
				 * agfl_lsn) -- that copy is not stale */
				size_t	hdr = sizeof(struct xfs_agfl);

				rc = memcmp((char *)cbp->b_addr + hdr,
					    (char *)pbp->b_addr + hdr,
					    BBTOB(len) - hdr) ? 1 : 0;
				xfs_buf_relse(pbp);
			}
		}
		xfs_buf_relse(cbp);
	}
	if (rc < 0 && why >= 0)
		atomic_inc(&mxfs_agfl_window_skip_n[why]);
	return rc;
}

/*
 * TEST ONLY: perform the read a sibling makes in the window (the ordinary read
 * path, trylock) and compare bytes [from, to) of what it returned with an
 * uncached platter read.  A result carrying this node's own change in this
 * tenure (dirty, pinned, in the AIL, or stamped this tenure) differs from the
 * platter legitimately and is counted apart.  which: 0 AGFL, 1 AGF, 2 AGI.
 */
static atomic_t mxfs_window_read_n[3];
static atomic_t mxfs_window_read_stale_n[3];
static atomic_t mxfs_window_read_own_n[3];
module_param_named(agfl_window_read_n, mxfs_window_read_n[0].counter, int, 0644);
module_param_named(agfl_window_read_stale_n, mxfs_window_read_stale_n[0].counter, int, 0644);
module_param_named(agfl_window_read_own_n, mxfs_window_read_own_n[0].counter, int, 0644);
module_param_named(agf_window_read_n, mxfs_window_read_n[1].counter, int, 0644);
module_param_named(agf_window_read_stale_n, mxfs_window_read_stale_n[1].counter, int, 0644);
module_param_named(agf_window_read_own_n, mxfs_window_read_own_n[1].counter, int, 0644);
module_param_named(agi_window_read_n, mxfs_window_read_n[2].counter, int, 0644);
module_param_named(agi_window_read_stale_n, mxfs_window_read_stale_n[2].counter, int, 0644);
module_param_named(agi_window_read_own_n, mxfs_window_read_own_n[2].counter, int, 0644);
/* TEST ONLY: of window_read_stale_n, reads the generation guard judged current
 * (b_mxfs_ag_gen not behind pag_dlm_meta_gen), and of those, stamped in the
 * current tenure */
static atomic_t mxfs_window_read_stale_gen_n[3];
static atomic_t mxfs_window_read_stale_gen_now_n[3];
module_param_named(agfl_window_read_stale_gen_n, mxfs_window_read_stale_gen_n[0].counter, int, 0644);
module_param_named(agf_window_read_stale_gen_n, mxfs_window_read_stale_gen_n[1].counter, int, 0644);
module_param_named(agi_window_read_stale_gen_n, mxfs_window_read_stale_gen_n[2].counter, int, 0644);
module_param_named(agfl_window_read_stale_gen_now_n, mxfs_window_read_stale_gen_now_n[0].counter, int, 0644);
module_param_named(agf_window_read_stale_gen_now_n, mxfs_window_read_stale_gen_now_n[1].counter, int, 0644);
module_param_named(agi_window_read_stale_gen_now_n, mxfs_window_read_stale_gen_now_n[2].counter, int, 0644);
MODULE_PARM_DESC(agf_window_read_stale_gen_n,
	"TEST ONLY: stale window reads (agfl_/agf_/agi_window_read_stale_n) whose generation stamp was not behind the AG's; *_stale_gen_now_n: of those, stamped in the current tenure");
MODULE_PARM_DESC(agfl_window_read_stale_n,
	"TEST ONLY: window reads of the AGFL whose returned free-block entries differed from the platter (agfl_window_read_n made, agfl_window_read_own_n this node's own change; agf_window_read_* and agi_window_read_* the same for the AGF and AGI, read through xfs_alloc_read_agf / xfs_ialloc_read_agi)");
/* TEST ONLY: a window read of the AGF/AGI whose in-core summary differed from
 * the header it returned (the reader would size allocations from the summary) */
static atomic_t mxfs_window_summary_bad_n[2];
module_param_named(agf_window_summary_bad_n, mxfs_window_summary_bad_n[0].counter, int, 0644);
module_param_named(agi_window_summary_bad_n, mxfs_window_summary_bad_n[1].counter, int, 0644);
MODULE_PARM_DESC(agf_window_summary_bad_n,
	"TEST ONLY: window reads through xfs_alloc_read_agf whose pagf summary (freeblks/flcount/longest/btreeblks/bno_level/cnt_level) differed from the AGF returned (agi_window_summary_bad_n: xfs_ialloc_read_agi, pagi count/freecount)");

/* compare a window read's returned, locked buffer with the platter */
static void
mxfs_window_buf_check(struct xfs_mount *mp, struct xfs_perag *pag,
		      struct xfs_buf *rbp, xfs_daddr_t d, int len,
		      size_t from, size_t to, int which)
{
	static const char * const	name[] = { "agfl", "agf", "agi" };
	struct xfs_buf			*pbp = NULL;

	atomic_inc(&mxfs_window_read_n[which]);
	{
		struct xfs_buf_log_item	*bip = rbp->b_log_item;
		bool			in_ail;
		bool			pinned = mxfs_buf_read_pin_then_ail(rbp, &in_ail);

		if (pinned || in_ail || (rbp->b_flags & _XBF_DELWRI_Q) ||
		    (bip && test_bit(XFS_LI_DIRTY, &bip->bli_item.li_flags)) ||
		    (pag->ag_dlm_tenure_id &&
		     rbp->b_tenure_id == pag->ag_dlm_tenure_id)) {
			atomic_inc(&mxfs_window_read_own_n[which]);
		} else if (!xfs_buf_read_uncached(mp->m_ddev_targp, d, len,
						  &pbp, NULL)) {
			if (memcmp((char *)rbp->b_addr + from,
				   (char *)pbp->b_addr + from, to - from)) {
				atomic_inc(&mxfs_window_read_stale_n[which]);
				/* the generation guard judged it current; and of
				 * those, stamped in this tenure (after this grant's
				 * generation check: the falsifier) */
				if (rbp->b_mxfs_ag_gen >= pag->pag_dlm_meta_gen) {
					atomic_inc(&mxfs_window_read_stale_gen_n[which]);
					if (rbp->b_mxfs_ag_gen_tenure ==
					    pag->ag_dlm_tenure_id)
						atomic_inc(&mxfs_window_read_stale_gen_now_n[which]);
				}
				pr_warn_ratelimited("mxfs: P-AG-WINDOW-READ-STALE %s agno=%u daddr=%lld buf_tenure=%llu tenure=%llu buf_gen=%llu gen_site=%u gen_tenure=%llu meta_gen=%llu disk_gen_seen=%llu bli=%d hook=%d drop=%d bump=%d -- a window read returned an image that differs from the platter\n",
					name[which], pag_agno(pag),
					(long long)d,
					(unsigned long long)rbp->b_tenure_id,
					(unsigned long long)pag->ag_dlm_tenure_id,
					(unsigned long long)rbp->b_mxfs_ag_gen,
					rbp->b_mxfs_ag_gen_site,
					(unsigned long long)rbp->b_mxfs_ag_gen_tenure,
					(unsigned long long)pag->pag_dlm_meta_gen,
					(unsigned long long)pag->pag_dlm_disk_gen_seen,
					bip ? 1 : 0,
					READ_ONCE(mxfs_agfl_read_gen_hook),
					READ_ONCE(mxfs_ag_window_drop),
					READ_ONCE(mxfs_ag_fresh_gen_bump));
			}
			xfs_buf_relse(pbp);
		}
	}
}

/* the ordinary read path, trylock, then the platter comparison */
static void
mxfs_window_read_check(struct xfs_mount *mp, struct xfs_perag *pag,
		       xfs_daddr_t d, int len, const struct xfs_buf_ops *ops,
		       size_t from, size_t to, int which)
{
	struct xfs_buf	*rbp = NULL;

	if (xfs_trans_read_buf(mp, NULL, mp->m_ddev_targp, d, len, XBF_TRYLOCK,
			       &rbp, ops) || !rbp)
		return;
	mxfs_window_buf_check(mp, pag, rbp, d, len, from, to, which);
	xfs_buf_relse(rbp);
}

/*
 * TEST ONLY: the AGF and AGI reads a window sibling makes, through the same
 * functions (xfs_alloc_read_agf, xfs_ialloc_read_agi: the generation test, the
 * window drop and the summary rebuild all as shipped), trylock so the acquiring
 * task cannot wait on a header its caller holds.  Each returned header is
 * compared with the platter, and the in-core summary with the header: both are
 * read under the header's buffer lock, which every summary update holds.
 */
static void
mxfs_window_hdr_check(struct xfs_mount *mp, struct xfs_perag *pag, int len)
{
	xfs_agnumber_t	agno = pag_agno(pag);
	struct xfs_buf	*bp = NULL;

	if (!xfs_alloc_read_agf(pag, NULL, XFS_ALLOC_FLAG_TRYLOCK, &bp) && bp) {
		struct xfs_agf	*agf = bp->b_addr;

		mxfs_window_buf_check(mp, pag, bp,
				XFS_AG_DADDR(mp, agno, XFS_AGF_DADDR(mp)), len,
				0, offsetof(struct xfs_agf, agf_lsn), 1);
		if (xfs_perag_initialised_agf(pag) &&
		    (pag->pagf_freeblks != be32_to_cpu(agf->agf_freeblks) ||
		     pag->pagf_flcount != be32_to_cpu(agf->agf_flcount) ||
		     pag->pagf_longest != be32_to_cpu(agf->agf_longest) ||
		     pag->pagf_btreeblks != be32_to_cpu(agf->agf_btreeblks) ||
		     pag->pagf_bno_level != be32_to_cpu(agf->agf_bno_level) ||
		     pag->pagf_cnt_level != be32_to_cpu(agf->agf_cnt_level))) {
			atomic_inc(&mxfs_window_summary_bad_n[0]);
			pr_warn_ratelimited("mxfs: P-AG-WINDOW-SUMMARY-BAD agf agno=%u pagf_freeblks=%u agf_freeblks=%u pagf_flcount=%u agf_flcount=%u pagf_longest=%u agf_longest=%u drop=%d summary=%d -- a window read's pagf differs from the AGF it returned\n",
				agno, pag->pagf_freeblks,
				be32_to_cpu(agf->agf_freeblks),
				pag->pagf_flcount, be32_to_cpu(agf->agf_flcount),
				pag->pagf_longest, be32_to_cpu(agf->agf_longest),
				READ_ONCE(mxfs_ag_window_drop),
				READ_ONCE(mxfs_ag_window_drop_summary));
		}
		xfs_buf_relse(bp);
	}
	bp = NULL;
	if (!xfs_ialloc_read_agi(pag, NULL, XFS_IALLOC_FLAG_TRYLOCK, &bp) && bp) {
		struct xfs_agi	*agi = bp->b_addr;

		mxfs_window_buf_check(mp, pag, bp,
				XFS_AG_DADDR(mp, agno, XFS_AGI_DADDR(mp)), len,
				0, offsetof(struct xfs_agi, agi_uuid), 2);
		if (xfs_perag_initialised_agi(pag) &&
		    (pag->pagi_count != be32_to_cpu(agi->agi_count) ||
		     pag->pagi_freecount != be32_to_cpu(agi->agi_freecount))) {
			atomic_inc(&mxfs_window_summary_bad_n[1]);
			pr_warn_ratelimited("mxfs: P-AG-WINDOW-SUMMARY-BAD agi agno=%u pagi_count=%u agi_count=%u pagi_freecount=%u agi_freecount=%u drop=%d summary=%d -- a window read's pagi differs from the AGI it returned\n",
				agno, pag->pagi_count,
				be32_to_cpu(agi->agi_count),
				pag->pagi_freecount,
				be32_to_cpu(agi->agi_freecount),
				READ_ONCE(mxfs_ag_window_drop),
				READ_ONCE(mxfs_ag_window_drop_summary));
		}
		xfs_buf_relse(bp);
	}
}

/*
 * TEST ONLY: before the window's AGF and AGI reads (which run the read-time
 * check as shipped), is the cached copy a sibling would be handed one that
 * differs from the platter?  The AGFL has this "before" measure
 * (agfl_window_stale_before_n); the AGF and AGI had only the "after" one, so a
 * fix arm could show no exposure on them even when it removed a stale copy
 * (lapq_sol1/sol2: control laps whose only stale window reads were the AGF or
 * the AGI).  Clean copies only (XBF_DONE, not pinned, not in the AIL, not dirty,
 * not delwri, not stamped this tenure); trylock only.  which: 0 AGF, 1 AGI.
 */
static atomic_t mxfs_hdr_window_stale_before_n[2];
module_param_named(agf_window_stale_before_n, mxfs_hdr_window_stale_before_n[0].counter, int, 0644);
module_param_named(agi_window_stale_before_n, mxfs_hdr_window_stale_before_n[1].counter, int, 0644);
MODULE_PARM_DESC(agf_window_stale_before_n,
	"TEST ONLY: window AGF copies (agi_window_stale_before_n: AGI) that differed from the platter before the read-time check (dbg_fresh_walk_agfl_read)");

static void
mxfs_hdr_window_before(struct xfs_mount *mp, struct xfs_perag *pag,
		       xfs_daddr_t d, int len, size_t to, int which)
{
	struct xfs_buf	*cbp = NULL;
	struct xfs_buf	*pbp = NULL;

	if (xfs_buf_incore(mp->m_ddev_targp, d, len, XBF_TRYLOCK, &cbp) || !cbp)
		return;
	if ((cbp->b_flags & XBF_DONE) && cbp->b_addr &&
	    !(pag->ag_dlm_tenure_id && cbp->b_tenure_id == pag->ag_dlm_tenure_id)) {
		struct xfs_buf_log_item	*bip = cbp->b_log_item;
		bool			in_ail;
		bool			pinned = mxfs_buf_read_pin_then_ail(cbp, &in_ail);

		if (!pinned && !in_ail && !(cbp->b_flags & _XBF_DELWRI_Q) &&
		    !(bip && test_bit(XFS_LI_DIRTY, &bip->bli_item.li_flags)) &&
		    !xfs_buf_read_uncached(mp->m_ddev_targp, d, len, &pbp, NULL)) {
			if (memcmp(cbp->b_addr, pbp->b_addr, to))
				atomic_inc(&mxfs_hdr_window_stale_before_n[which]);
			xfs_buf_relse(pbp);
		}
	}
	xfs_buf_relse(cbp);
}

void
mxfs_dbg_agfl_window_read(struct xfs_perag *pag)
{
	struct xfs_mount	*mp = pag_mount(pag);
	xfs_daddr_t		d = XFS_AG_DADDR(mp, pag_agno(pag),
						 XFS_AGFL_DADDR(mp));
	int			len = XFS_FSS_TO_BB(mp, 1);
	int			before, after;

	atomic_inc(&mxfs_dbg_agfl_window_read_n);
	before = mxfs_agfl_window_compare(mp, d, len);
	if (before >= 0)
		atomic_inc(&mxfs_agfl_window_cmp_n);
	if (before == 1)
		atomic_inc(&mxfs_agfl_window_stale_before_n);
	mxfs_agfl_read_gen(mp, pag, d, len);
	after = mxfs_agfl_window_compare(mp, d, len);
	if (after == 1) {
		struct xfs_buf	*cbp = NULL;

		atomic_inc(&mxfs_agfl_window_stale_after_n);
		/* which of the tenure check's guards kept it */
		if (!xfs_buf_incore(mp->m_ddev_targp, d, len, XBF_TRYLOCK,
				    &cbp) && cbp) {
			int	why;

			if (pag->ag_dlm_tenure_id &&
			    cbp->b_tenure_id == pag->ag_dlm_tenure_id)
				why = 0;	/* stamped this tenure */
			else if (cbp->b_mxfs_ag_gen >= pag->pag_dlm_meta_gen)
				why = 1;	/* generation not behind */
			else
				why = 2;	/* neither: the check skipped it */
			struct xfs_buf	*pbp = NULL;
			long long	clsn = -1, plsn = -1;
			int		diff_at = -1;

			atomic_inc(&mxfs_agfl_window_kept_why_n[why]);
			/* which side is newer: each copy's agfl_lsn (the log
			 * position of the last write of the sector), and where
			 * they first differ */
			if (cbp->b_addr)
				clsn = be64_to_cpu(((struct xfs_agfl *)cbp->b_addr)->agfl_lsn);
			if (!xfs_buf_read_uncached(mp->m_ddev_targp, d, len, &pbp,
						   NULL)) {
				int	k;

				plsn = be64_to_cpu(((struct xfs_agfl *)pbp->b_addr)->agfl_lsn);
				for (k = 0; k < BBTOB(len); k++)
					if (((u8 *)cbp->b_addr)[k] !=
					    ((u8 *)pbp->b_addr)[k]) {
						diff_at = k;
						break;
					}
				xfs_buf_relse(pbp);
			}
			pr_warn_ratelimited("mxfs: P-AGFL-WINDOW-STALE-KEPT agno=%u why=%s buf_tenure=%llu tenure=%llu buf_gen=%llu gen_site=%u gen_tenure=%llu meta_gen=%llu disk_gen_seen=%llu cache_lsn=0x%llx platter_lsn=0x%llx first_diff=%d hook=%d -- a stale AGFL survived the tenure check\n",
				pag_agno(pag),
				why == 0 ? "tenure" : why == 1 ? "gen" : "other",
				(unsigned long long)cbp->b_tenure_id,
				(unsigned long long)pag->ag_dlm_tenure_id,
				(unsigned long long)cbp->b_mxfs_ag_gen,
				cbp->b_mxfs_ag_gen_site,
				(unsigned long long)cbp->b_mxfs_ag_gen_tenure,
				(unsigned long long)pag->pag_dlm_meta_gen,
				(unsigned long long)pag->pag_dlm_disk_gen_seen,
				clsn, plsn, diff_at,
				READ_ONCE(mxfs_agfl_read_gen_hook));
			xfs_buf_relse(cbp);
		}
	}
	if (before == 1 || after == 1)
		pr_warn_ratelimited("mxfs: P-AGFL-WINDOW-STALE agno=%u daddr=%lld before=%d after=%d hook=%d comm=%s -- the cached AGFL a sibling would read before the walk differs from the platter (after: once its tenure check has run)\n",
			pag_agno(pag), (long long)d, before, after,
			READ_ONCE(mxfs_agfl_read_gen_hook), current->comm);
	/* the sibling's actual reads, AGFL then AGF and AGI, each against the
	 * platter (the AGFL's check ran above, as xfs_alloc_read_agfl runs it;
	 * the AGF's and AGI's run inside their read functions, as shipped) */
	mxfs_window_read_check(mp, pag, d, len, &xfs_agfl_buf_ops,
			       sizeof(struct xfs_agfl), BBTOB(len), 0);
	/* the AGF's and AGI's "before" measure, on the bytes mxfs_window_hdr_check
	 * compares after */
	mxfs_hdr_window_before(mp, pag,
			XFS_AG_DADDR(mp, pag_agno(pag), XFS_AGF_DADDR(mp)), len,
			offsetof(struct xfs_agf, agf_lsn), 0);
	mxfs_hdr_window_before(mp, pag,
			XFS_AG_DADDR(mp, pag_agno(pag), XFS_AGI_DADDR(mp)), len,
			offsetof(struct xfs_agi, agi_uuid), 1);
	mxfs_window_hdr_check(mp, pag, len);
}

void
mxfs_ag_meta_invalidate_stale(struct xfs_mount *mp, struct xfs_perag *pag,
			      xfs_daddr_t d, int len)
{
	struct xfs_buf	*cbp = NULL;

	if (!mp->m_mxfs_dlm || (mxfs_v5_dlm_is_single_node(mp->m_mxfs_dlm) &&
				mxfs_ag_meta_alone_skips(mp)))
		return;
	/* before the generation gate: the window drop does not use it */
	mxfs_ag_meta_window_drop(mp, pag, d, len);
	if (!pag->pag_dlm_meta_gen)
		return;
	if (xfs_buf_incore(mp->m_ddev_targp, d, len, XBF_TRYLOCK, &cbp) != 0 ||
	    !cbp)
		return;
	{
		struct xfs_buf_log_item *bip = cbp->b_log_item;
		bool dirty = bip && test_bit(XFS_LI_DIRTY,
					     &bip->bli_item.li_flags);
		bool in_ail;
		bool pinned = mxfs_buf_read_pin_then_ail(cbp, &in_ail);

		/*
		 * (design review design-consult) — DLM-TENURE AUTHORITY, the structural
		 * replacement for the gen/LSN preserve-vs-discard heuristics that
		 * lost the AGI unlinked-list head for ~12 sessions.  If this buffer
		 * was read/modified during the CURRENT AG-DLM hold (b_tenure_id ==
		 * ag_dlm_tenure_id), it is this-node-authoritative: we hold the AG
		 * EX, so NO peer can have advanced the on-disk image, and any
		 * in-core modification (e.g. a just-committed iunlink INSERT,
		 * P82-ADD) is the truth.  Discarding it and re-reading disk reverts
		 * our own committed-but-not-yet-durable work (the proven
		 * P82-ADD -> P117-discard -> P71 NULLAGINO corruption -> shutdown in
		 * test_unlink_visibility).  Return immediately — never a discard
		 * candidate mid-tenure.  Only PRIOR-tenure buffers (b_tenure_id !=
		 * current, e.g. a prev-epoch drained log-tail artifact that lingers
		 * in_ail) fall through to the gen-based cold-read below; those ARE
		 * durable on disk (Invariant #1 drained them before we yielded), so
		 * re-reading the peer's image is correct (preserves the
		 * bnobt-double-free fix).  b_tenure_id is stamped to the current
		 * tenure when a transaction logs the buffer (xfs_trans_log_buf ->
		 * mxfs_ag_meta_track), not by the read sites: a copy only read in
		 * this tenure keeps its earlier tenure and is re-checked here.
		 */
		if (pag->ag_dlm_tenure_id &&
		    cbp->b_tenure_id == pag->ag_dlm_tenure_id) {
			xfs_buf_relse(cbp);
			return;
		}

		if (cbp->b_mxfs_ag_gen >= pag->pag_dlm_meta_gen) {
			/* Already at (or past) the current AG generation —
			 * content is fresh, nothing to do.
			 * P101: catch "treated fresh but actually a
			 * pristine (whole-AG-free) bnobt/cntbt leaf" — the
			 * stale-V0-over-V1 clobber.  If this buffer is a level-0
			 * bnobt/cntbt with numrecs<=2 (pristine-ish) we are about
			 * to hand the allocator a pristine free-space tree under
			 * a current gen stamp.  Logs daddr+gen+numrecs so we can
			 * see whether the no-op branch is the clobber source. */
			if (unlikely(mxfs_instr_enabled) && (cbp->b_flags & XBF_DONE) &&
			    cbp->b_addr &&
			    (cbp->b_ops == &xfs_bnobt_buf_ops ||
			     cbp->b_ops == &xfs_cntbt_buf_ops)) {
				struct xfs_btree_block *bb = cbp->b_addr;
				if (be16_to_cpu(bb->bb_level) == 0 &&
				    be16_to_cpu(bb->bb_numrecs) <= 2) {
					__be32 *r0 = (__be32 *)((char *)bb +
						XFS_BTREE_SBLOCK_CRC_LEN);
					mxfs_probe_ratelimited("mxfs: P101-INVAL-NOOP-PRISTINE agno=%u daddr=%lld %s numrecs=%u rec0=[%u,%u] buf_gen=%llu pag_gen=%llu\n",
						pag_agno(pag), (long long)d,
						cbp->b_ops == &xfs_bnobt_buf_ops ? "bno" : "cnt",
						be16_to_cpu(bb->bb_numrecs),
						be32_to_cpu(r0[0]), be32_to_cpu(r0[1]),
						(unsigned long long)cbp->b_mxfs_ag_gen,
						(unsigned long long)pag->pag_dlm_meta_gen);
				}
			}
		} else if ((cbp->b_flags & XBF_DONE) &&
			   !dirty && !in_ail && !pinned &&
			   !(cbp->b_flags & _XBF_DELWRI_Q) &&
			   !(cbp->b_flags & XBF_WRITE)) {
			/*
			 * REVERT of (instrument step 2b — PROVEN by the
			 * ino=132 AGI-unlinked-loss timeline): the `!in_ail`
			 * exclusion is RESTORED.  removed it on the theory
			 * that a !dirty buffer's content is already on the coherent
			 * SCST cache, so an in-AIL buffer is just a stale prior-hold
			 * snapshot safe to discard.  That theory conflates two
			 * distinct lifecycle points:
			 *   - COMMIT clears XFS_LI_DIRTY (the BLI dirty bit) and moves
			 *     the item into the AIL (XFS_LI_IN_AIL set).  The modified
			 *     block is STILL only in core at this point.
			 *   - WRITEBACK (AIL push) is what actually pushes the block to
			 *     the SCST cache, and only THEN is the item removed from
			 *     the AIL.
			 * So a committed-but-not-yet-written-back buffer has DIRTY
			 * CLEAR but IN_AIL SET, and its content is NOT yet on the
			 * coherent cache.  Discarding+re-reading it loses this node's
			 * committed work.  PROVEN: P82-ADD logs an inode onto the AGI
			 * unlinked bucket (commit succeeds, AGI now in_ail, head=our
			 * agino); the very next AG reacquire hit this branch and
			 * discarded daddr=2 (the AGI); the re-read returned the
			 * pre-ADD head=NULLAGINO; xfs_iunlink_remove_inode then read a
			 * garbage/empty bucket head -> XFS_CORRUPTION_ERROR (line 632,
			 * P71-INSTR) -> shutdown.  An in-AIL AG-meta buffer is ALWAYS
			 * this-node-ahead (the AG-DLM EX serialises peers and a proper
			 * release drains the AIL before unlock, invariant #1), so a
			 * genuine prior-hold stale buffer is NOT in_ail after release —
			 * it is clean+DONE and is still correctly discarded here.  Only
			 * this-node-ahead committed work is in_ail, and that must be
			 * preserved (it falls through to the else branch below).
			 */
			/*
			 * Stale (gen-lagging) and safe to discard: clear DONE
			 * so the read below re-reads the peer's committed
			 * block.  ONLY here do we advance the gen stamp — the
			 * buffer's content is about to become fresh.
			 */
			cbp->b_flags &= ~(XBF_DONE | _XBF_FUA_FRESH);
			cbp->b_mxfs_ag_gen = pag->pag_dlm_meta_gen;
			cbp->b_mxfs_ag_gen_tenure = pag->ag_dlm_tenure_id;
			cbp->b_mxfs_ag_gen_site = MXFS_AG_GEN_SITE_HOOK;
		} else if ((cbp->b_ops == &xfs_bnobt_buf_ops ||
			    cbp->b_ops == &xfs_cntbt_buf_ops ||
			    cbp->b_ops == &xfs_agf_buf_ops ||
			    cbp->b_ops == &xfs_agfl_buf_ops ||
			    cbp->b_ops == &xfs_agi_buf_ops ||
			    cbp->b_ops == &xfs_inobt_buf_ops ||
			    cbp->b_ops == &xfs_finobt_buf_ops) &&
			   in_ail && !dirty && !pinned &&
			   !(cbp->b_flags & _XBF_DELWRI_Q) &&
			   !(cbp->b_flags & XBF_WRITE) &&
			   (cbp->b_flags & XBF_DONE) &&
			   !mxfs_buf_is_undestaged(cbp)) {
			/*
			 * EXTENDED from {bnobt,cntbt} to the
			 * full AG-meta set {agf,agfl,agi,inobt,finobt}.  The
			 * shared on-disk AG epoch (P102-ACQ) now advances
			 * pag_dlm_meta_gen whenever a PEER touched the AG, so a
			 * prev-epoch in-AIL AGF/AGI log-tail artifact can be just
			 * as stale as a bnobt one.  WITHOUT this, the fresh-acquire
			 * pagf/pagi reset (P102-ACQ) re-reads the SAME stale in-AIL
			 * AGF (the branch below PROTECTs it), so the RMW still
			 * builds on an inconsistent free-space base → the proven
			 * agf_longest>agf_freeblks corruption + xfs_agf_verify
			 * shutdown under 100-file stress.  SAFE: the
			 * mxfs_buf_is_undestaged() guard above already handles
			 * AGF→agf_lsn, AGI→agi_lsn, AGFL→agfl_lsn, btree→bb_lsn
			 * (mxfs_ag_meta_payload_lsn), so a this-node-ahead
			 * un-written AGI iunlink-head buffer is still PROTECTED
			 *  — only truly-destaged prev-epoch artifacts
			 * reach here.
			 */
			/*
			 * the branch below
			 * ONLY runs for a genuinely-DRAINED prev-epoch buffer.
			 * The new mxfs_buf_is_undestaged() LSN check (payload
			 * bb_lsn vs BLI li_lsn) is the reliable A-vs-B
			 * discriminator the in-AIL flags alone could not provide.
			 * If this buffer's content is NOT on disk yet (case B —
			 * un-destaged, the PROVEN single-node self-corruption:
			 * P117 staling it while P110 kept it -> cntbt CRC err74 +
			 * AGF corruption + shutdown), this `else if` is now
			 * FALSE and the buffer falls through to the /43
			 * PROTECT-in-AIL branch (kept, gen left lagging).  Only a
			 * truly-written (li_lsn <= payload_lsn) gen-lagging in-AIL
			 * buffer reaches the discard below, so a peer's newer
			 * split is still cold-read (cross-node fix
			 * preserved) without reverting this node's own work.
			 */
			/*
			 * FIX (design review design-consult ROOT): the "in-AIL AG-meta
			 * is ALWAYS this-node-ahead" assumption (/103) is
			 * WRONG for a PREVIOUS-epoch (gen-lagging) buffer.  AIL
			 * presence OUTLIVES the synchronous buffer write: the BLI
			 * is removed from the AIL on LOG-TAIL advancement (the
			 * next checkpoint), NOT on buffer writeback completion.
			 * So after a node drains+bwrites its bnobt/cntbt at AG
			 * yield (Invariant #1: content durable on disk), the
			 * buffer stays in_ail=1 until the unrelated checkpoint
			 * fires.  A peer then acquires the AG and commits a newer
			 * allocation to disk.  On re-acquire, the gen-based hook
			 * would re-read the peer's image — but the OLD code saw
			 * in_ail=1 and PROTECTED this now-stale log-tail artifact,
			 * so the allocator RMW'd a stale base and xfsaild later
			 * flushed it over the peer's durable split =
			 * P93-REVERT-CLOBBER → `ltbno+ltlen>bno` double-free
			 * shutdown (PROVEN every clobbering write is
			 * in_ail=1 dirty=0 pin=0 delwri=0, buf_gen=0 < pag_gen=5,
			 * disk_nr > buf_nr).
			 *
			 * Since buf_gen < pag_gen, this buffer is from a PRIOR AG
			 * tenure whose durable state was already synchronously
			 * flushed before the previous yield — it CANNOT hold
			 * unsaved local commits (those would be dirty/pinned, not
			 * clean+in_ail).  Discard it (stale + clear DONE) so the
			 * next read cold-reads the peer's committed free-space
			 * tree.  Scoped to bnobt/cntbt (the proven victims) and
			 * gen-lagging + clean-but-in_ail (the log-tail artifact);
			 * a CURRENT-epoch (buf_gen==pag_gen) in-AIL buffer is
			 * genuinely this-node-ahead and is NOT reached here (the
			 * buf_gen>=pag_gen branch above handles it), preserving
			 * the AGI unlinked-list protection.
			 */
			xfs_buf_stale(cbp);
			cbp->b_flags &= ~(XBF_DONE | _XBF_FUA_FRESH);
			mxfs_probe_ratelimited("mxfs: P117-INAIL-STALE-ARTIFACT daddr=%lld %s buf_gen=%llu pag_gen=%llu -- discarded prev-epoch in-AIL log-tail artifact\n",
				(long long)cbp->b_maps[0].bm_bn,
				cbp->b_ops == &xfs_bnobt_buf_ops ? "bnobt" :
				cbp->b_ops == &xfs_cntbt_buf_ops ? "cntbt" :
				cbp->b_ops == &xfs_agf_buf_ops ? "agf" :
				cbp->b_ops == &xfs_agfl_buf_ops ? "agfl" :
				cbp->b_ops == &xfs_agi_buf_ops ? "agi" :
				cbp->b_ops == &xfs_inobt_buf_ops ? "inobt" :
				cbp->b_ops == &xfs_finobt_buf_ops ? "finobt" : "?",
				(unsigned long long)cbp->b_mxfs_ag_gen,
				(unsigned long long)pag->pag_dlm_meta_gen);
		} else {
			/*
			 * FIX: stale (gen-lagging) but we CANNOT
			 * invalidate it now (pinned / BLI-dirty / delwri-queued
			 * / not-DONE).  The OLD code stamped b_mxfs_ag_gen to
			 * the current gen here unconditionally — which marked a
			 * STALE, un-refreshed buffer as "fresh", so every later
			 * read-hook saw gen-current and never re-read it.  Under
			 * concurrent 4-node rename this froze a stale bnobt
			 * buffer (whole-AG-free, post-mkfs view) as authoritative
			 * → the allocator double-allocated already-used free
			 * space → cnt/bno disagree → xfs_alloc.c i!=1 corruption
			 * + FS shutdown (P70-INSTR: bno_gen==pag_gen yet
			 * bno_disk_differs=1, pin=1).  Do NOT advance the gen:
			 * leave it lagging so the NEXT read-hook (once the buffer
			 * is unpinned/clean) re-reads the peer's committed block.
			 *
			 * FIX: the OLD guard discarded a buffer that is
			 * committed-but-not-yet-written-back (XFS_LI_IN_AIL set)
			 * yet has XFS_LI_DIRTY clear + pin==0 (P70 proved bno can
			 * be in this state: bno_dirty=0 bno_pin=0 yet
			 * bno_disk_differs=1 = in-core AHEAD of disk).  Discarding
			 * it re-read the STALE on-disk image → LOST the committed
			 * update → cnt/bno diverge → xfs_alloc.c i!=1 shutdown.
			 * An in-AIL AG-meta buffer is ALWAYS this-node-ahead (the
			 * AG-DLM EX serialises peers; release drains the AIL), so
			 * preserving it is correct; the gen stays lagging so once
			 * writeback clears it from the AIL a later read refreshes.
			 */
			if (in_ail)
				mxfs_probe("mxfs: P77-INSTR PROTECT-in-AIL daddr=%lld gen=%llu pag_gen=%llu dirty=%d pin=%d delwri=%d flags=0x%x\n",
					(long long)cbp->b_maps[0].bm_bn,
					(unsigned long long)cbp->b_mxfs_ag_gen,
					(unsigned long long)pag->pag_dlm_meta_gen,
					dirty, xfs_buf_ispinned(cbp) ? 1 : 0,
					(cbp->b_flags & _XBF_DELWRI_Q) ? 1 : 0,
					cbp->b_flags);
			/*
			 * (D-AGI-FREECOUNT-BTREE-DIVERGENCE-STALE-AGI-RMW-399,
			 * Design-consult layer 2): a PRIOR-tenure AG-meta buffer that is
			 * in the AIL, clean, unpinned and UNDESTAGED (its committed
			 * image never reached the medium) is an invariant violation,
			 * not a protect case.  The /103 premise behind this
			 * branch — "in-AIL AG-meta is always this-node-ahead because
			 * release drains" — holds only if every AG-meta modification
			 * ran under tenure; proved the O_TMPFILE linkat and
			 * rename-whiteout xfs_iunlink_remove ran with none, so this
			 * exact state (P77 dirty=0 pin=0 delwri=0 + undestaged AGI)
			 * was the stale base that RMW'd agi_freecount +-1 and then
			 * published it.  Both outcomes from here are corruption:
			 * protecting it RMWs a stale base; writing it clobbers the
			 * peer; discarding it drops our committed update.  With the
			 * callers bracketed (0.23.11) this cannot occur; if it does,
			 * it names a new un-tenured AG-meta writer — alarm with the
			 * tenure pair and a stack so the writer can be found.
			 */
			if (in_ail && !dirty && !xfs_buf_ispinned(cbp) &&
			    !(cbp->b_flags & _XBF_DELWRI_Q) &&
			    /* a reclaim advances the generation inside one
			     * tenure: this tenure's own unwritten change is
			     * expected here */
			    cbp->b_tenure_id != pag->ag_dlm_tenure_id &&
			    mxfs_buf_is_undestaged(cbp)) {
				static atomic_t ptu_n = ATOMIC_INIT(0);
				int ptu_seq = atomic_inc_return(&ptu_n);

				if (ptu_seq <= 200)
					pr_warn("mxfs: P-AGMETA-PRIORTENURE-UNDESTAGED-INAIL agno=%u daddr=%lld ops=%s buf_tenure=%llu cur_tenure=%llu buf_gen=%llu pag_gen=%llu holders=%d comm=%s realns=%llu -- committed-unwritten AG-meta image from a PRIOR tenure survived its release: an un-tenured AG-meta writer exists (premise violation)\n",
						pag_agno(pag),
						(long long)cbp->b_maps[0].bm_bn,
						mxfs_agmeta_name(cbp),
						(unsigned long long)cbp->b_tenure_id,
						(unsigned long long)pag->ag_dlm_tenure_id,
						(unsigned long long)cbp->b_mxfs_ag_gen,
						(unsigned long long)pag->pag_dlm_meta_gen,
						READ_ONCE(pag->pag_dlm_holders),
						current->comm,
						(unsigned long long)ktime_get_real_ns());
				if (ptu_seq <= 4)
					dump_stack();
			}
			/*
			 * P86: log EVERY stale-but-skipped AG-meta buffer
			 * (not just in_ail).  A gen-lagging buffer that is pinned /
			 * dirty / delwri / not-DONE is left STALE here — the
			 * allocator then RMWs a stale base = the bnobt lost-update
			 * (pristine-revert) that shuts down at xfs_alloc.c:2231.
			 * P77 only covered in_ail; this catches the pinned/dirty
			 * cases flagged ("can't refresh a locked buffer").
			 * Ratelimited so it surfaces without flooding.
			 */
			mxfs_probe_ratelimited("mxfs: P86-INSTR STALE-SKIP daddr=%lld gen=%llu pag_gen=%llu DONE=%d dirty=%d pin=%d in_ail=%d delwri=%d flags=0x%x\n",
				(long long)cbp->b_maps[0].bm_bn,
				(unsigned long long)cbp->b_mxfs_ag_gen,
				(unsigned long long)pag->pag_dlm_meta_gen,
				(cbp->b_flags & XBF_DONE) ? 1 : 0,
				dirty, xfs_buf_ispinned(cbp) ? 1 : 0,
				in_ail ? 1 : 0,
				(cbp->b_flags & _XBF_DELWRI_Q) ? 1 : 0,
				cbp->b_flags);
		}
	}
	xfs_buf_relse(cbp);
}

/*
 * The cold-read discard's keep-or-drop reads, in the order they are taken.
 *
 * Checkpoint completion inserts a buffer's log item into the AIL and then
 * unpins the buffer (xlog_cil_ail_insert_batch), without the buffer lock, so
 * the lock the discard holds does not stop it.  Reading AIL membership first
 * and the pin count second can land between the two and see a buffer whose
 * change sits in a just-finished checkpoint, unwritten, as neither in the AIL
 * nor pinned, i.e. clean; staling it then hands the next reader the platter's
 * older image over a committed AGF/AGI/btree change.  Pin first, then AIL
 * membership (mxfs_buf_read_pin_then_ail), and the non-artifact arm also keeps
 * a buffer whose last local change has not left for disk
 * (mxfs_buf_is_undestaged).
 *
 * coldread_pin_then_ail: 1 = that order and guard (default); 0 = AIL then pin,
 * no guard, the order before it, kept as the same-build control.  Writing it
 * resets the counters below.
 *
 * coldread_pta_refused_n: discards the old order would have made and this one
 * refused (switch 1).  coldread_pta_staled_n: discards the old order made that
 * the new one would have refused (switch 0).  coldread_pta_lost_n: of those,
 * buffers re-read later from the platter while their log item was still in the
 * AIL with unwritten content: the committed change replaced.
 *
 * coldread_pta_window_us is TEST ONLY (default 0): the natural window is a few
 * instructions, so a lap can widen it.  When set, the prefilter lets pinned
 * buffers through, and the locked re-check, on a buffer pinned and not in the
 * AIL at its first AIL read, kicks the log worker and spins up to that many
 * microseconds for the unpin before reading the pin count, in either setting.
 * coldread_pta_window_n counts those spins and coldread_pta_window_hit_n the
 * ones that saw the unpin.  With the window set, the cached fast-path adopt
 * (mxfs_ag_dlm_lock's re-adoption of this node's own cached EX, which follows
 * every local release while the released tenure's commits are still in the
 * CIL) also runs this discard with fresh_peer=false, the arguments of the
 * slow-path cached adopt: that caller needs two local threads racing a fresh
 * acquire and a lap of shell loops almost never meets it (lapq_pta1: no
 * pinned first-insert buffer in front of any walk).  coldread_pta_calls_n
 * counts discard walks.  Each counter is also zeroed by writing 0 to it.
 */
static int mxfs_coldread_pin_then_ail = 1;
static atomic_t mxfs_coldread_pta_refused_n = ATOMIC_INIT(0);
static atomic_t mxfs_coldread_pta_staled_n = ATOMIC_INIT(0);
static atomic_t mxfs_coldread_pta_lost_n = ATOMIC_INIT(0);
static atomic_t mxfs_coldread_pta_window_n = ATOMIC_INIT(0);
static atomic_t mxfs_coldread_pta_window_hit_n = ATOMIC_INIT(0);
static atomic_t mxfs_coldread_pta_calls_n = ATOMIC_INIT(0);
static unsigned int mxfs_coldread_pta_window_us;

/* TEST ONLY: the cached fast-path adopt runs the discard too (see above) */
bool
mxfs_coldread_pta_forced(void)
{
	return READ_ONCE(mxfs_coldread_pta_window_us) != 0;
}

static int coldread_pin_then_ail_set(const char *val,
				     const struct kernel_param *kp)
{
	int rc = param_set_int(val, kp);

	if (!rc) {
		atomic_set(&mxfs_coldread_pta_refused_n, 0);
		atomic_set(&mxfs_coldread_pta_staled_n, 0);
		atomic_set(&mxfs_coldread_pta_lost_n, 0);
		atomic_set(&mxfs_coldread_pta_window_n, 0);
		atomic_set(&mxfs_coldread_pta_window_hit_n, 0);
		atomic_set(&mxfs_coldread_pta_calls_n, 0);
	}
	return rc;
}

static const struct kernel_param_ops coldread_pin_then_ail_ops = {
	.set = coldread_pin_then_ail_set,
	.get = param_get_int,
};
module_param_cb(coldread_pin_then_ail, &coldread_pin_then_ail_ops,
		&mxfs_coldread_pin_then_ail, 0644);
MODULE_PARM_DESC(coldread_pin_then_ail,
	"1 = the AG cold-read discard reads the pin count before AIL membership and keeps undestaged buffers (default); 0 = AIL then pin, the prior order (control); writing it resets the coldread_pta_* counters");
module_param_named(coldread_pta_refused_n,
		   mxfs_coldread_pta_refused_n.counter, int, 0644);
MODULE_PARM_DESC(coldread_pta_refused_n,
	"AG cold-read discards the AIL-then-pin order would have made and the pin-then-AIL order refused");
module_param_named(coldread_pta_staled_n,
		   mxfs_coldread_pta_staled_n.counter, int, 0644);
MODULE_PARM_DESC(coldread_pta_staled_n,
	"AG cold-read discards made under coldread_pin_then_ail=0 that the pin-then-AIL order would have refused");
module_param_named(coldread_pta_lost_n,
		   mxfs_coldread_pta_lost_n.counter, int, 0644);
MODULE_PARM_DESC(coldread_pta_lost_n,
	"buffers counted in coldread_pta_staled_n later re-read from disk with their log item in the AIL and content unwritten");
module_param_named(coldread_pta_window_n,
		   mxfs_coldread_pta_window_n.counter, int, 0644);
MODULE_PARM_DESC(coldread_pta_window_n,
	"TEST ONLY: re-checks that spun in the coldread_pta_window_us window");
module_param_named(coldread_pta_window_hit_n,
		   mxfs_coldread_pta_window_hit_n.counter, int, 0644);
MODULE_PARM_DESC(coldread_pta_window_hit_n,
	"TEST ONLY: window spins that saw the buffer unpinned");
module_param_named(coldread_pta_calls_n,
		   mxfs_coldread_pta_calls_n.counter, int, 0644);
MODULE_PARM_DESC(coldread_pta_calls_n,
	"AG cold-read discard walks (multi-node mounts)");
module_param_named(coldread_pta_window_us, mxfs_coldread_pta_window_us,
		   uint, 0644);
MODULE_PARM_DESC(coldread_pta_window_us,
	"TEST ONLY (default 0): microseconds the AG cold-read re-check spins between its AIL and pin reads waiting for a checkpoint to unpin the buffer; capped at 100000");

/*
 * Buffers coldread_pta_staled_n counted, so the read path can tell when one of
 * them is re-read with its committed change still unwritten.  A small ring:
 * the control arm of a lap, not a cache; an entry is dropped when matched or
 * overwritten.
 */
#define MXFS_PTA_RING	64
static DEFINE_SPINLOCK(mxfs_pta_ring_lock);
static struct {
	struct xfs_buf	*bp;
	xfs_daddr_t	daddr;
} mxfs_pta_ring[MXFS_PTA_RING];
static unsigned int mxfs_pta_ring_next;
atomic_t mxfs_coldread_pta_ring_n = ATOMIC_INIT(0);

static void
mxfs_coldread_pta_ring_add(struct xfs_buf *bp)
{
	unsigned int	i;

	spin_lock(&mxfs_pta_ring_lock);
	i = mxfs_pta_ring_next++ % MXFS_PTA_RING;
	if (!mxfs_pta_ring[i].bp)
		atomic_inc(&mxfs_coldread_pta_ring_n);
	mxfs_pta_ring[i].bp = bp;
	mxfs_pta_ring[i].daddr = xfs_buf_daddr(bp);
	spin_unlock(&mxfs_pta_ring_lock);
}

/*
 * Called by the buffer read path before it reads a buffer that lacks
 * XBF_DONE, when the ring is not empty.  A match whose log item is still in
 * the AIL with content not yet written means the read replaces a committed
 * change with the platter's image.
 */
void
mxfs_coldread_pta_reread(struct xfs_buf *bp)
{
	unsigned int	i;
	bool		hit = false;
	bool		in_ail;

	spin_lock(&mxfs_pta_ring_lock);
	for (i = 0; i < MXFS_PTA_RING; i++) {
		if (mxfs_pta_ring[i].bp == bp &&
		    mxfs_pta_ring[i].daddr == xfs_buf_daddr(bp)) {
			mxfs_pta_ring[i].bp = NULL;
			atomic_dec(&mxfs_coldread_pta_ring_n);
			hit = true;
			break;
		}
	}
	spin_unlock(&mxfs_pta_ring_lock);
	if (!hit)
		return;
	mxfs_buf_read_pin_then_ail(bp, &in_ail);
	if (in_ail && mxfs_buf_is_undestaged(bp)) {
		atomic_inc(&mxfs_coldread_pta_lost_n);
		pr_warn_ratelimited("mxfs: P-COLDREAD-PTA-LOST daddr=%lld ops=%s comm=%s -- a buffer the AIL-then-pin discard staled is re-read from disk while its committed change is unwritten in the AIL\n",
			(long long)xfs_buf_daddr(bp),
			bp->b_ops && bp->b_ops->name ? bp->b_ops->name : "?",
			current->comm);
	}
}

/*
 * ACQUIRE-SIDE COLD-READ (the second half of design review's design:
 * "pair release-discard + acquire-cold-read; one without the other fails").
 *
 * The gen-based read-time invalidate hook (mxfs_ag_meta_invalidate_stale) is
 * unreliable because pag_dlm_meta_gen is observed FROZEN at 1 (/80/116):
 * buf_gen==pag_gen so a stale cached bnobt/cntbt is treated as fresh and the
 * allocator RMWs it -> P93-REVERT-CLOBBER -> double-free shutdown.  Rather than
 * chase the frozen-gen root for a 50th session, make AG free-space coherency
 * gen-INDEPENDENT: when we take a FRESH AG EX grant (or reclaim one a peer may
 * have modified), DISCARD every CLEAN cached AG-meta buffer in this AG so the
 * first access cold-reads the peer's durable tree.  Covers the free-space
 * btrees (bnobt/cntbt/agf) AND the inode-allocation metadata (agi/inobt/finobt)
 * — the AGI's unlinked-list head must be coherent or xfs_iunlink_remove_inode
 * reads a stale bucket head and shuts the FS down.
 *
 * Safe: only CLEAN buffers are discarded (no li_list, not in-AIL, not pinned,
 * not dirty, not delwri-queued) — they carry NO pending change, so nothing is
 * lost.  An in-AIL/pinned buffer is this-node-ahead (Invariant #1: release
 * drains the AIL before unlock) and is left untouched.
 *
 * Called with NO AG-DLM locks held (just after the grant is taken, before any
 * allocator read), so the pag_bcache walk + trylock cannot deadlock.
 */
void
mxfs_ag_meta_coldread_discard(struct xfs_perag *pag, bool fresh_peer)
{
	struct xfs_mount	*mp = pag_mount(pag);
	struct rhashtable_iter	iter;
	struct xfs_buf		*bp;
	unsigned int		discarded = 0;
	unsigned int		ail_discarded = 0;
	bool			pta = READ_ONCE(mxfs_coldread_pin_then_ail) != 0;
	unsigned int		window_us = min_t(unsigned int,
					READ_ONCE(mxfs_coldread_pta_window_us),
					100000);

	if (!mp->m_mxfs_dlm || mxfs_v5_dlm_alone_skips(mp->m_mxfs_dlm, MXFS_SS_AG_COLDREAD_DISCARD))
		return;
	atomic_inc(&mxfs_coldread_pta_calls_n);

	rhashtable_walk_enter(&pag->pag_bcache.bc_hash, &iter);
	do {
		rhashtable_walk_start(&iter);
		while ((bp = rhashtable_walk_next(&iter))) {
			struct xfs_buf_log_item *bip;
			unsigned long pf_li_flags;
			bool pf_bip;
			bool got = false;
			bool ail_artifact = false;

			if (IS_ERR(bp)) {
				if (PTR_ERR(bp) == -EAGAIN)
					continue;
				break;
			}
			/*
			 * FIX: cover the AGI + inode-alloc
			 * btrees, not just the free-space btrees.  The old
			 * filter (bnobt/cntbt only) left a CLEAN cached AGI
			 * stale on a fresh acquire — proven root of the
			 * cross-node iunlink corruption: a peer ADDs an inode
			 * to AG's unlinked bucket (commits disk_head=0x95),
			 * this node fresh-acquires the AG but keeps its stale
			 * in-core AGI (bucket=NULLAGINO), then
			 * xfs_iunlink_remove_inode reads the garbage head ->
			 * XFS_CORRUPTION_ERROR -> shutdown (P71-INSTR
			 * agi_disk_differs=1).  Inode REUSE across nodes makes
			 * inobt/finobt coherency matter too; AGF for the
			 * free-space header.  Same CLEAN-only guards below keep
			 * any this-node-ahead (in-AIL/dirty/pinned) buffer
			 * untouched, so nothing pending is lost.
			 */
			if (bp->b_ops != &xfs_bnobt_buf_ops &&
			    bp->b_ops != &xfs_cntbt_buf_ops &&
			    bp->b_ops != &xfs_agi_buf_ops &&
			    bp->b_ops != &xfs_agf_buf_ops &&
			    bp->b_ops != &xfs_inobt_buf_ops &&
			    bp->b_ops != &xfs_finobt_buf_ops)
				continue;
			if (!(bp->b_flags & XBF_DONE))
				continue;
			/* unlocked prefilter: the log item read lock-free under
			 * RCU (mxfs_buf_bli_peek); the decision is re-checked
			 * under the buffer lock below.  Pin count first, then the
			 * log item's flags (see coldread_pin_then_ail); the test
			 * window lets pinned buffers through to the re-check. */
			if (pta && !window_us) {
				if (xfs_buf_ispinned(bp))
					continue;
				smp_rmb();
			}
			pf_bip = mxfs_buf_bli_peek(bp, &pf_li_flags, NULL);
			/*
			 * — close the xfsaild
			 * P93-REVERT-CLOBBER gap.  The OLD coldread skipped EVERY
			 * in-AIL buffer ("this-node-ahead, Invariant #1 drains
			 * before unlock").  That is WRONG for a prev-epoch
			 * bnobt/cntbt buffer: AIL presence OUTLIVES writeback (the
			 * BLI is removed on log-tail advancement, not on buffer-
			 * write completion).  After a release drains+writes our
			 * free-space btree the buffer stays in_ail until an
			 * unrelated checkpoint fires; a peer then acquires this AG
			 * and commits a newer split to disk.  On re-acquire the
			 * skipped buffer stays cached+stale, and xfsaild can push
			 * it before any read triggers the read-time invalidate hook
			 * (mxfs_ag_meta_invalidate_stale, which only fires on a READ
			 * of that exact daddr) -> it reverts the peer's durable
			 * split = P93-REVERT-CLOBBER -> ltbno+ltlen>bno double-free
			 * shutdown (PROVEN: comm=xfsaild buf_gen<pag_gen disk_nr>nr
			 * dirty=0 pin=0 in_ail=1).  Reliable A-vs-B discriminator is
			 * the payload-LSN check: an UN-destaged buffer (li_lsn >
			 * stamped payload_lsn) genuinely holds this-node-ahead mods
			 * and MUST be preserved; a DESTAGED in-AIL bnobt/cntbt is a
			 * log-tail artifact whose durable content a peer may have
			 * superseded -> discard so first access cold-reads disk
			 * (re-reading our own destaged content loses nothing).
			 * Scoped to the proven P93 victims (bnobt/cntbt); other
			 * AG-meta (agi/inobt/finobt/agf) keep the conservative
			 * in-AIL skip to preserve the AGI unlinked-list
			 * protection.
			 */
			if (pf_bip && test_bit(XFS_LI_IN_AIL, &pf_li_flags)) {
				/*
				 * Inv-2 fix: on a GENUINE fresh-from-peer
				 * grant (fresh_peer), a lingering in-AIL bnobt/cntbt is
				 * provably STALE prior-tenure — Invariant #1 drained any
				 * legitimate this-node-ahead AG-meta before we released to
				 * the peer, and the peer's durable writes have since
				 * superseded the AG.  Discard it UNCONDITIONALLY (the
				 * undestaged li_lsn check misclassified it as this-node-
				 * ahead and PRESERVED it — the proven hole: fresh-acquire
				 * STALED agf/agi but left the in-AIL bnobt/cntbt, which
				 * xfsaild then pushed over the peer's allocation =
				 * P124-ALLOC-REVERT double-free).  On a RECLAIM of our own
				 * cached/pending EX (fresh_peer=false, Invariant #1 NOT
				 * run), keep the conservative undestaged guard — an
				 * undestaged buffer there is genuinely this-node-ahead.
				 */
				if ((bp->b_ops == &xfs_bnobt_buf_ops ||
				     bp->b_ops == &xfs_cntbt_buf_ops) &&
				    (fresh_peer ||
				     /* reads the payload's LSN, and the walk
				      * holds no reference yet: under b_lock */
				     MXFS_WALK_PAYLOAD_TEST(bp,
					!mxfs_buf_is_undestaged(bp))))
					ail_artifact = true;
				else
					continue;
			} else if (!list_empty_careful(&bp->b_li_list)) {
				continue;
			}
			if (pf_bip && test_bit(XFS_LI_DIRTY, &pf_li_flags))
				continue;
			if (!window_us && xfs_buf_ispinned(bp))
				continue;
			if (bp->b_flags & (_XBF_DELWRI_Q | XBF_WRITE))
				continue;

			spin_lock(&bp->b_lock);
			if (bp->b_hold > 0) {
				bp->b_hold++;
				got = true;
			}
			spin_unlock(&bp->b_lock);
			if (!got)
				continue;
			if (!xfs_buf_trylock(bp)) {
				xfs_buf_rele(bp);
				continue;
			}
			/* re-check under the buffer lock — state may have changed.
			 * The buffer lock does not stop checkpoint completion
			 * (AIL insert, then unpin): AIL membership is read once
			 * before the pin count (in_ail_a, the old order) and
			 * once after it (in_ail_c, pin-then-AIL), and the two
			 * verdicts are compared for the witness counters. */
			bip = bp->b_log_item;
			/* logged under the grant this walk follows: a sibling's
			 * commit, never an earlier tenure's leftover
			 * (mxfs_ag_buf_this_tenure) */
			if (fresh_peer && ail_artifact &&
			    mxfs_ag_buf_this_tenure(pag, bp)) {
				mxfs_ag_walk_kept_note();
				xfs_buf_unlock(bp);
				xfs_buf_rele(bp);
				continue;
			}
			{
			bool in_ail_a = bip &&
				test_bit(XFS_LI_IN_AIL, &bip->bli_item.li_flags);
			bool dirty_now = bip &&
				test_bit(XFS_LI_DIRTY, &bip->bli_item.li_flags);
			bool in_ail_c;
			bool pinned_now;
			bool type_ok = bp->b_ops == &xfs_bnobt_buf_ops ||
				       bp->b_ops == &xfs_cntbt_buf_ops;
			bool common_ok;
			bool old_ok, new_ok;

			if (window_us && bip && !in_ail_a &&
			    xfs_buf_ispinned(bp)) {
				ktime_t	until = ktime_add_us(ktime_get(),
							     window_us);

				atomic_inc(&mxfs_coldread_pta_window_n);
				mxfs_xfs_log_work_kick(mp);
				while (xfs_buf_ispinned(bp) &&
				       ktime_before(ktime_get(), until))
					udelay(10);
				if (!xfs_buf_ispinned(bp))
					atomic_inc(&mxfs_coldread_pta_window_hit_n);
			}
			pinned_now = mxfs_buf_read_pin_then_ail(bp, &in_ail_c);
			common_ok = (bp->b_flags & XBF_DONE) && !dirty_now &&
				    !pinned_now &&
				    !(bp->b_flags & (_XBF_DELWRI_Q | XBF_WRITE));
			/* a destaged in-AIL bnobt/cntbt log-tail artifact
			 * (ail_artifact) is also discardable — re-validate it is
			 * still in-AIL + still destaged under the lock. */
			old_ok = common_ok &&
				 ((ail_artifact && in_ail_a && type_ok &&
				   (fresh_peer || !mxfs_buf_is_undestaged(bp))) ||
				  (list_empty_careful(&bp->b_li_list) &&
				   !in_ail_a));
			new_ok = common_ok &&
				 ((ail_artifact && in_ail_c && type_ok &&
				   (fresh_peer || !mxfs_buf_is_undestaged(bp))) ||
				  (list_empty_careful(&bp->b_li_list) &&
				   !in_ail_c && !mxfs_buf_is_undestaged(bp)));
			if (old_ok && !new_ok) {
				if (pta)
					atomic_inc(&mxfs_coldread_pta_refused_n);
				else
					atomic_inc(&mxfs_coldread_pta_staled_n);
				mxfs_probe_ratelimited("mxfs: P-COLDREAD-PTA-%s agno=%u daddr=%lld ops=%s fresh_peer=%d in_ail_a=%d in_ail_c=%d undestaged=%d -- the AIL-then-pin re-check calls this committed buffer clean\n",
					pta ? "REFUSED" : "STALED",
					pag_agno(pag),
					(long long)xfs_buf_daddr(bp),
					bp->b_ops && bp->b_ops->name ?
						bp->b_ops->name : "?",
					fresh_peer ? 1 : 0,
					in_ail_a ? 1 : 0, in_ail_c ? 1 : 0,
					mxfs_buf_is_undestaged(bp) ? 1 : 0);
			}
			if (pta ? new_ok : old_ok) {
				bool ail_ok = ail_artifact &&
					(pta ? in_ail_c : in_ail_a);

				if (!pta && !new_ok)
					mxfs_coldread_pta_ring_add(bp);
				xfs_buf_stale(bp);
				bp->b_flags &= ~XBF_DONE;
				discarded++;
				if (ail_ok) {
					ail_discarded++;
					pr_warn_ratelimited("mxfs: P121-COLDREAD-AIL-ARTIFACT agno=%u daddr=%lld %s buf_tenure=%llu tenure=%llu undestaged=%d fresh_peer=%d lseq=%u wseq=%u -- discarded destaged prev-epoch in-AIL free-space buf (xfsaild revert-clobber prevented)\n",
						pag_agno(pag),
						(long long)bp->b_maps[0].bm_bn,
						bp->b_ops == &xfs_bnobt_buf_ops ?
							"bnobt" : "cntbt",
						(unsigned long long)bp->b_tenure_id,
						(unsigned long long)pag->ag_dlm_tenure_id,
						mxfs_buf_is_undestaged(bp) ? 1 : 0,
						fresh_peer ? 1 : 0,
						bp->b_mxfs_logged_seq,
						bp->b_mxfs_written_seq);
				}
			}
			}
			xfs_buf_unlock(bp);
			xfs_buf_rele(bp);
		}
		rhashtable_walk_stop(&iter);
	} while (bp == ERR_PTR(-EAGAIN));
	rhashtable_walk_exit(&iter);

	if (discarded)
		mxfs_probe_ratelimited("mxfs: P117-COLDREAD-DISCARD agno=%u discarded=%u clean ag-meta bufs (bnobt/cntbt/agi/agf/inobt/finobt) ail_artifact=%u\n",
			pag_agno(pag), discarded, ail_discarded);
}

int
mxfs_ag_buf_disk_differs(struct xfs_buf *bp)
{
	uint32_t	len;
	uint64_t	lba;
	void		*tmp;
	int		rc;

	if (!bp || !bp->b_addr || !bp->b_target || !bp->b_target->bt_bdev)
		return -EINVAL;
	len = BBTOB(bp->b_length);
	if (len == 0 || (len & 511))
		return -EINVAL;
	lba = (uint64_t)bp->b_maps[0].bm_bn + bp->b_target->bt_sector_offset;
	tmp = kmalloc(len, GFP_NOFS);
	if (!tmp)
		return -ENOMEM;
	rc = mxfs_pal_scsi_read_fua_bdev(bp->b_target->bt_bdev, lba, tmp, len);
	if (rc) {
		kfree(tmp);
		return rc < 0 ? rc : -EIO;
	}
	rc = memcmp(tmp, bp->b_addr, len) ? 1 : 0;
	if (rc && mxfs_diff_detail) {
		/*
		 * P35D (instrumented, run14d): localize the divergence.  Set
		 * mxfs_diff_detail=1 to dump the first differing offset, the
		 * byte count that differs, and 16 bytes from each side, so a
		 * persistent post-flush diff can be classified (LSN/CRC field
		 * vs dirent payload vs wholesale different image).
		 */
		uint32_t	off = 0, ndiff = 0, first = len;
		const u8	*a = tmp, *b = bp->b_addr;

		for (off = 0; off < len; off++) {
			if (a[off] != b[off]) {
				if (first == len)
					first = off;
				ndiff++;
			}
		}
		mxfs_probe("mxfs: P35D-DIFF-DETAIL daddr=%lld len=%u first=%u ndiff=%u disk=%16ph core=%16ph\n",
			(long long)bp->b_maps[0].bm_bn, len, first, ndiff,
			a + (first & ~15U), b + (first & ~15U));
	}
	kfree(tmp);
	return rc;
}

/*
 * instrumented DIRECTION PROBE.  For a bnobt/cntbt buffer we are about to
 * WRITE, FUA-read the SAME block from the medium and extract the on-disk
 * level-0 numrecs and first record (start,len).  Decides the /
 * stale-in-AIL question: if the in-core buffer we are writing has FEWER
 * records than disk (and a different rec0), our buffer is BEHIND the medium
 * (a peer wrote a newer version while we did not hold the AG, and our cached
 * in-AIL buffer survived the release) -> we are clobbering a durable peer
 * version.  Returns 0 on success and fills *disk_nr, *disk_s0, *disk_l0;
 * negative on error.
 */
int
mxfs_ag_buf_disk_bnobt(struct xfs_buf *bp, uint16_t *disk_nr,
		       uint32_t *disk_s0, uint32_t *disk_l0)
{
	uint32_t	len;
	uint64_t	lba;
	void		*tmp;
	int		rc;
	struct xfs_btree_block *db;
	__be32		*r0;

	if (!bp || !bp->b_addr || !bp->b_target || !bp->b_target->bt_bdev)
		return -EINVAL;
	len = BBTOB(bp->b_length);
	if (len == 0 || (len & 511))
		return -EINVAL;
	lba = (uint64_t)bp->b_maps[0].bm_bn + bp->b_target->bt_sector_offset;
	tmp = kmalloc(len, GFP_NOFS);
	if (!tmp)
		return -ENOMEM;
	rc = mxfs_pal_scsi_read_fua_bdev(bp->b_target->bt_bdev, lba, tmp, len);
	if (rc) {
		kfree(tmp);
		return rc < 0 ? rc : -EIO;
	}
	db = (struct xfs_btree_block *)tmp;
	r0 = (__be32 *)((char *)db + XFS_BTREE_SBLOCK_CRC_LEN);
	if (disk_nr)
		*disk_nr = be16_to_cpu(db->bb_numrecs);
	if (disk_s0)
		*disk_s0 = be32_to_cpu(r0[0]);
	if (disk_l0)
		*disk_l0 = be32_to_cpu(r0[1]);
	kfree(tmp);
	return 0;
}
