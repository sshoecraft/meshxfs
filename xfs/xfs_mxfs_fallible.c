// SPDX-License-Identifier: GPL-2.0
/*
 * MXFS -- per-task context: directory drains, recovery tasks and fallible acquires
 */
#define MXFS_TU_ID 14	/* igrab/iput call-site file id */
#include "xfs_mxfs_dlm_priv.h"
static DEFINE_SPINLOCK(mxfs_dirdrain_lock);
static DEFINE_HASHTABLE(mxfs_dirdrain_hash, MXFS_DIRDRAIN_HASH_BITS);

void
mxfs_dirdrain_enter(struct mxfs_dirdrain_task *e)
{
	e->task = current;
	e->mode = MXFS_LOCK_NL;
	spin_lock(&mxfs_dirdrain_lock);
	hash_add(mxfs_dirdrain_hash, &e->node, (unsigned long)current);
	spin_unlock(&mxfs_dirdrain_lock);
}

void
mxfs_dirdrain_exit(struct mxfs_dirdrain_task *e)
{
	spin_lock(&mxfs_dirdrain_lock);
	hash_del(&e->node);
	spin_unlock(&mxfs_dirdrain_lock);
}

/* Stamp the innermost active bracket of this task with the outgoing held
 * mode.  No-op when the caller was not bracketed (fail-safe: unsanctioned). */
void
mxfs_dirdrain_set_mode(uint8_t mode)
{
	struct mxfs_dirdrain_task *e;

	spin_lock(&mxfs_dirdrain_lock);
	hash_for_each_possible(mxfs_dirdrain_hash, e, node,
			       (unsigned long)current) {
		if (e->task == current) {
			e->mode = mode;
			break;
		}
	}
	spin_unlock(&mxfs_dirdrain_lock);
}

/* Fence query (xfs_buf_submit_ex): is the current task a sanctioned
 * EX-tenure release drain?  Any active bracket at EX sanctions (nesting:
 * an inner PR bracket does not revoke an outer EX one — the task is still
 * inside the outer EX drain). */
bool
mxfs_task_in_dir_drain(void)
{
	struct mxfs_dirdrain_task *e;
	bool sanctioned = false;

	spin_lock(&mxfs_dirdrain_lock);
	hash_for_each_possible(mxfs_dirdrain_hash, e, node,
			       (unsigned long)current) {
		if (e->task == current && e->mode == MXFS_LOCK_EX) {
			sanctioned = true;
			break;
		}
	}
	spin_unlock(&mxfs_dirdrain_lock);
	return sanctioned;
}

static DEFINE_SPINLOCK(mxfs_recovtask_lock);
static DEFINE_HASHTABLE(mxfs_recovtask_hash, 4);

void
mxfs_recovtask_enter(struct mxfs_recovtask *e, uint8_t phase)
{
	e->task = current;
	e->phase = phase;
	spin_lock(&mxfs_recovtask_lock);
	hash_add(mxfs_recovtask_hash, &e->node, (unsigned long)current);
	spin_unlock(&mxfs_recovtask_lock);
}

void
mxfs_recovtask_exit(struct mxfs_recovtask *e)
{
	spin_lock(&mxfs_recovtask_lock);
	hash_del(&e->node);
	spin_unlock(&mxfs_recovtask_lock);
}

void
mxfs_recovtask_set_phase(uint8_t phase)
{
	struct mxfs_recovtask *e;

	spin_lock(&mxfs_recovtask_lock);
	hash_for_each_possible(mxfs_recovtask_hash, e, node,
			       (unsigned long)current) {
		if (e->task == current) {
			e->phase = phase;
			break;
		}
	}
	spin_unlock(&mxfs_recovtask_lock);
}

static DEFINE_SPINLOCK(mxfs_acqfall_lock);
static DEFINE_HASHTABLE(mxfs_acqfall_hash, 4);

/*
 * H-JMB2: how long after its start (fill_super's entry) a mount's root lookup
 * may still wait.  Past it every wait of that lookup ends as a refusal: the
 * membership-settle gate waits no longer, a fallible acquire's transition wait
 * ends -EREMCHG, the DLM retry loop returns -EAGAIN as when its budget is
 * spent, the untrusted iget takes no further budget, and the root inode
 * lock's parking arms give up.  The mount then fails through its ordinary
 * unwind.  Without it a joiner whose incumbent cannot install the two-node
 * view was refused 31-36 s after its mount began (the bounds were counted
 * from the root lookup, after ~5 s of mount phases), or not at all when the
 * root inode's master stayed unreachable.  25 s: the 30 s stall limit less the
 * measured unwind (0.9 s) and room for a loaded host.  0 = no deadline, the
 * waits as before (the same-build control).
 */
static int mxfs_mount_root_deadline_ms = 25000;
module_param_named(mount_root_deadline_ms, mxfs_mount_root_deadline_ms, int, 0644);
MODULE_PARM_DESC(mount_root_deadline_ms,
		 "ms after a mount's start past which its root lookup stops waiting and the mount is refused (25000, default); 0 = no deadline (test control)");

/*
 * D-DEPARTED-NODE-DID-NOT-MOUNT-AGAIN-AFTER-A-CLEAN-UNMOUNT-CAUSE-UNREAD.  The
 * root lookup's deadline counted from fill_super's entry, but the mount's
 * admission barrier, which runs before the root lookup, has its own and longer
 * bound (MXFS_BARRIER_ADMISSION_WAIT_MS, 30 s, extended up to 72 s).  A barrier
 * that waited out an explained condition -- a recovery or a departure still
 * settling -- left the root lookup a deadline already past, and the mount
 * failed EIO on its first RETRY answer: measured, a remount 17.4 s in the
 * barrier reached the root lookup 26.9 s after its start and was refused 146 ms
 * later (P-MOUNT-ROOT-DEADLINE since_mount_ms=27018, lapq_sgd7 line 2).  With
 * this on, the deadline counts from the barrier's admission: each wait is held
 * to its own bound, and what follows the barrier gets the whole root-lookup
 * budget.  A mount whose barrier did not run (no admission stamp) counts from
 * its start as before.  1 = so; 0 = from the mount's start (the same-build
 * control).
 *
 * D-MOUNT-PARKED-ON-UNGRANTABLE-ROOT-LOCK-WAITS-INDEFINITELY.  Counted from the
 * admit, a mount whose admission took its ordinary ~5 s (fill_super's phases
 * plus a barrier that waited on nothing: wait_ms ~2100, rounds=2) and whose
 * root inode's master stayed unreachable was refused 25 s after the admit and
 * returned 30.2-31.6 s after it began (lapq_dsc3 f1/f2, lapq_rjd1 c1/f1/c2/f2:
 * P-MOUNT-ROOT-DEADLINE since_mount_ms 29962-30188, then ~1.4 s of unwind),
 * past the 30 s stall limit by construction.  2 (default): the deadline is
 * the later of the mount's start + mount_root_deadline_ms and the admit +
 * mount_root_floor_ms.  An ordinary admission keeps the mount's own 25 s
 * (refused ~26.4 s after it began); a barrier that waited out an explained
 * condition still leaves the root lookup the floor after it, which is what
 * the admit clock was added for (lapq_sgd7: reached the root lookup 26.9 s in
 * and was refused 146 ms later).  1 and 0 stay as same-build controls.
 */
static int mxfs_mount_root_deadline_from_admit = 2;
module_param_named(mount_root_deadline_from_admit, mxfs_mount_root_deadline_from_admit, int, 0644);
MODULE_PARM_DESC(mount_root_deadline_from_admit,
		 "where the root lookup's deadline (mount_root_deadline_ms) counts from: 2 (default) = the later of the mount's start + mount_root_deadline_ms and the admission barrier's admit + mount_root_floor_ms; 1 = from the admit (test control); 0 = from the mount's start (test control)");

/* with mount_root_deadline_from_admit=2: the least a root lookup gets after
 * the admission barrier's admit, however long the barrier waited.  10 s: the
 * root lookup after a barrier that waited out a departure met RETRY answers
 * for longer than 146 ms (lapq_sgd7) and a 25 s floor is the 30 s overrun
 * itself; past the floor the mount is refused and may be retried. */
static int mxfs_mount_root_floor_ms = 10000;
module_param_named(mount_root_floor_ms, mxfs_mount_root_floor_ms, int, 0644);
MODULE_PARM_DESC(mount_root_floor_ms,
		 "with mount_root_deadline_from_admit=2, the least time the root lookup gets after the admission barrier's admit (10000, default)");
/*
 * D-2TCP-REMOUNT-ROOT-INODE-EIO-AT-25S-DEADLINE.  The mount's root lookup was
 * an untrusted iget, whose "is this number allocated?" walk of AG 0's inode
 * btree is bracketed by AG 0's cluster lock (xfs_iget_cache_miss).  For a
 * joining mount that lock is the longest wait of its mount: in lapq_ldc1 (5 s
 * ledger-commit stand-in, both nodes remounting after both unmounted) every
 * remount whose joiner masters AG 0's ledger page took 33.5-36.3 s (8 of 8:
 * the page, taken over by the first node back from its own previous
 * incarnation, is handed to the joiner, activated there and then granted,
 * three serial commits) and every one where it does not took 18.1-18.6 s (4
 * of 4).  The walk proves nothing the root inode needs: sb_rootino is a
 * superblock field, the inode is read under its own cluster lock (taken
 * before the read, below the imap), and the v5 inode verifier refuses a
 * buffer whose di_ino is not this number; xfs_mountfs then refuses a root
 * that is not a directory.  1 = the root lookup is a trusted iget when
 * xfs_imap places the inode arithmetically (one block per cluster, or aligned
 * inode chunks), so no inode btree is read and AG 0's lock is not taken;
 * otherwise the untrusted lookup as before.  0 = the untrusted lookup always
 * (the control).  Default 1 since lapq_rmt1/lapq_rmt2 (no mount took AG 0's
 * lock with it on; worst joiner remount 25.8 s against 33.5-36.3 s whenever the
 * joiner mastered AG 0 with it off) and lapq_rmv1 (the 2-node TCP integrity
 * rows all PASS with P-MOUNT-ROOT-TRUSTED on every mount).
 */
static int mxfs_mount_root_trusted_imap = 1;
module_param_named(mount_root_trusted_imap, mxfs_mount_root_trusted_imap, int, 0644);
MODULE_PARM_DESC(mount_root_trusted_imap,
		 "1 (default) = the mount's root inode lookup places the inode arithmetically (no inode btree walk, no AG 0 lock) where the geometry allows; 0 = an untrusted lookup under AG 0's lock (the control)");

/* live registrations that carry a deadline: the lookups below take the
 * registry's lock only while there is one */
static atomic_t mxfs_acqfall_deadlines = ATOMIC_INIT(0);

/*
 * 0.90.131: ends owed to no begin (struct mxfs_acqfallible unowed[]), summed
 * over every live registration.  mxfs_dlm_ilock_end reads only this on its
 * fast path and looks a registration up only while it is non-zero.
 * acqfall_unowed_skip=0 is the control: give-ups are still counted, every
 * end decrements as it did before, and a given-up member's unlock prints
 * P71-UNDERFLOW.
 */
atomic_t mxfs_acqfall_unowed_total = ATOMIC_INIT(0);
int mxfs_acqfall_unowed_skip = 1;
module_param_named(acqfall_unowed_skip, mxfs_acqfall_unowed_skip, int, 0644);
MODULE_PARM_DESC(acqfall_unowed_skip,
		 "an unlock of an inode whose fallible acquire gave up and counted no holder skips its DLM end (1, default); 0 = the end runs and underflows (test control)");
atomic_t mxfs_acqfall_unowed_skip_n = ATOMIC_INIT(0);
module_param_named(acqfall_unowed_skip_n, mxfs_acqfall_unowed_skip_n.counter, int, 0444);
MODULE_PARM_DESC(acqfall_unowed_skip_n,
		 "DLM ends skipped because a give-up owed none (acqfall_unowed_skip)");

static inline int
mxfs_acqfall_mode_ix(uint8_t mode)
{
	return mode == MXFS_LOCK_EX ? 1 : 0;
}

static void
mxfs_acqfall_enter_kind(struct mxfs_acqfallible *e, u64 id, bool ag,
			u64 deadline_ns)
{
	e->task = current;
	e->ino = id;
	e->ag = ag;
	e->gave_up = false;
	e->rc = 0;
	e->unowed[0] = e->unowed[1] = 0;
	e->deadline_ns = deadline_ns;
	e->lookup = false;
	e->evict_owed = false;
	e->grant_lost = false;
	e->dropped = false;
	e->epoch_set = false;
	e->epoch = 0;
	if (deadline_ns)
		atomic_inc(&mxfs_acqfall_deadlines);
	spin_lock(&mxfs_acqfall_lock);
	hash_add(mxfs_acqfall_hash, &e->node, (unsigned long)current);
	spin_unlock(&mxfs_acqfall_lock);
}

void
mxfs_acqfall_enter(struct mxfs_acqfallible *e, u64 ino)
{
	mxfs_acqfall_enter_kind(e, ino, false, 0);
}

/*
 * The earliest deadline among the current task's registrations for `id` (an
 * AG number when `ag`): an enclosing registration's deadline binds the
 * acquires nested in it.  0 for none.
 */
static u64
mxfs_acqfall_deadline_of(u64 id, bool ag)
{
	struct mxfs_acqfallible *e;
	u64 deadline = 0;

	if (!atomic_read(&mxfs_acqfall_deadlines))
		return 0;
	spin_lock(&mxfs_acqfall_lock);
	hash_for_each_possible(mxfs_acqfall_hash, e, node,
			       (unsigned long)current) {
		if (e->task == current && e->ag == ag && e->ino == id &&
		    e->deadline_ns && (!deadline || e->deadline_ns < deadline))
			deadline = e->deadline_ns;
	}
	spin_unlock(&mxfs_acqfall_lock);
	return deadline;
}

/* ms left before that deadline (0 once it has passed), or -1 for none */
static int
mxfs_acqfall_deadline_left_ms(u64 id, bool ag)
{
	u64 deadline = mxfs_acqfall_deadline_of(id, ag);
	u64 now;

	if (!deadline)
		return -1;
	now = ktime_get_ns();
	if (now >= deadline)
		return 0;
	return (int)min_t(u64, (deadline - now) / NSEC_PER_MSEC, INT_MAX);
}

/* Has the deadline of the current task's registered acquire of this inode
 * passed?  False when it carries none. */
bool
mxfs_acqfall_past_deadline(u64 ino)
{
	return mxfs_acqfall_deadline_left_ms(ino, false) == 0;
}

/* The DLM engine's question (acq_deadline_cb): ms left, or -1 for none. */
int
mxfs_acq_task_deadline_left_ms(uint64_t ino)
{
	return mxfs_acqfall_deadline_left_ms(ino, false);
}

int
mxfs_acq_task_deadline_left_ms_ag(uint32_t agno)
{
	return mxfs_acqfall_deadline_left_ms(agno, true);
}

/* noinline: the dropped-count line names its caller by return address */
noinline void
mxfs_acqfall_exit(struct mxfs_acqfallible *e)
{
	static atomic_t	p_dropped_n = ATOMIC_INIT(0);
	int		n, pr, ex;

	spin_lock(&mxfs_acqfall_lock);
	hash_del(&e->node);
	/* a given-up member unlocked with XFS_ILOCK_MXFS_NOEND never reached
	 * an end to consume its count: nothing is owed past the registration */
	pr = e->unowed[0];
	ex = e->unowed[1];
	n = pr + ex;
	e->unowed[0] = e->unowed[1] = 0;
	spin_unlock(&mxfs_acqfall_lock);
	if (e->deadline_ns) {
		e->deadline_ns = 0;
		atomic_dec(&mxfs_acqfall_deadlines);
	}
	if (n) {
		atomic_sub(n, &mxfs_acqfall_unowed_total);
		/*
		 * Instrument, no behaviour: a count dropped here was owed by a
		 * give-up whose unlock had not run yet or ran with
		 * XFS_ILOCK_MXFS_NOEND.  The caller names which: a NOEND site
		 * (mxfs_ilock_fallible) drops by design, a site that unlocks
		 * after its exit leaves that unlock's end to underflow.
		 */
		if (atomic_inc_return(&p_dropped_n) <= 64)
			mxfs_probe("mxfs: P-ACQFALL-UNOWED-DROPPED ino=%llu ex=%d pr=%d comm=%s by=%pS -- a registration ended with ends still owed none; an unlock after this point runs its end\n",
				(unsigned long long)e->ino, ex, pr,
				current->comm, __builtin_return_address(0));
	}
}

/*
 * The DLM end's question, asked only while mxfs_acqfall_unowed_total is
 * non-zero: does the current task owe no end for this inode in this mode?
 * Consumes one when it does.
 */
bool
mxfs_acqfall_consume_unowed(u64 ino, uint8_t mode)
{
	struct mxfs_acqfallible *e;
	int ix = mxfs_acqfall_mode_ix(mode);
	bool consumed = false;

	spin_lock(&mxfs_acqfall_lock);
	hash_for_each_possible(mxfs_acqfall_hash, e, node,
			       (unsigned long)current) {
		if (e->task == current && !e->ag && e->ino == ino &&
		    e->unowed[ix]) {
			e->unowed[ix]--;
			consumed = true;
			break;
		}
	}
	spin_unlock(&mxfs_acqfall_lock);
	if (consumed)
		atomic_dec(&mxfs_acqfall_unowed_total);
	return consumed;
}

/* Is the current task's acquire of THIS inode allowed to fail instead of
 * waiting?  The innermost registration for the inode answers. */
bool
mxfs_acqfall_armed_for(u64 ino)
{
	struct mxfs_acqfallible *e;
	bool armed = false;

	spin_lock(&mxfs_acqfall_lock);
	hash_for_each_possible(mxfs_acqfall_hash, e, node,
			       (unsigned long)current) {
		if (e->task == current && !e->ag && e->ino == ino) {
			armed = true;
			break;
		}
	}
	spin_unlock(&mxfs_acqfall_lock);
	return armed;
}

/* The DLM engine's question (acq_fallible_cb), for a killed task. */
int
mxfs_acq_task_fallible_for(uint64_t ino)
{
	return mxfs_acqfall_armed_for(ino) ? 1 : 0;
}

/* 0.84.5: the same question for an AG acquire the task registered. */
int
mxfs_acq_task_fallible_for_ag(uint32_t agno)
{
	struct mxfs_acqfallible *e;
	bool armed = false;

	spin_lock(&mxfs_acqfall_lock);
	hash_for_each_possible(mxfs_acqfall_hash, e, node,
			       (unsigned long)current) {
		if (e->task == current && e->ag && e->ino == agno) {
			armed = true;
			break;
		}
	}
	spin_unlock(&mxfs_acqfall_lock);
	return armed ? 1 : 0;
}

/*
 * 0.84.5 (D-...-0960): the untrusted iget's AG acquire, at a boundary when
 * the task may already fail the inode it is looking up (the mount's root
 * inode: registered by mxfs_iget_root_fallible).  A stalled authority
 * transition then ends the acquire with -EREMCHG instead of waiting for
 * ever, and the lookup fails; for any other task this is the plain
 * blocking acquire.
 */
int
mxfs_ag_dlm_lock_fallible_for(struct xfs_mount *mp, struct xfs_perag *pag,
			      u64 ino)
{
	struct mxfs_acqfallible	acqfall;
	int			error;

	if (!mxfs_acqfall_armed_for(ino))
		return mxfs_ag_dlm_lock(mp, pag);
	/* the AG acquire waits no longer than the lookup it serves (H-JMB2) */
	mxfs_acqfall_enter_kind(&acqfall, pag_agno(pag), true,
				mxfs_acqfall_deadline_of(ino, false));
	error = mxfs_ag_dlm_lock(mp, pag);
	mxfs_acqfall_exit(&acqfall);
	if (error == -EREMCHG)
		pr_warn(
		    "mxfs: P960-AUTH-TRANSITION-FAIL ino=%llu ag=%u mode=%u laps=0 mounting=%d comm=%s -- the takeover this AG acquire waits on stalled; failing THIS lookup with -EREMCHG, not the mount, and not shutting down\n",
			(unsigned long long)ino, pag_agno(pag), MXFS_LOCK_EX,
			(!mp->m_super || !mp->m_super->s_root) ? 1 : 0,
			current->comm);
	return error;
}

/*
 * 0.89.69: the SB summary lock's acquire, registered for the summary key so
 * a stalled page transition fails it (-EREMCHG) instead of waiting for ever;
 * see mxfs_sb_summary_lock for why every caller can take that.
 */
int
mxfs_sb_summary_lock_fallible(struct xfs_mount *mp, uint64_t key,
			      struct mxfs_grant_result *gres)
{
	struct mxfs_acqfallible	acqfall;
	void			*dlm = READ_ONCE(mp->m_mxfs_dlm);
	int			rc;

	if (!dlm)
		return -ENODEV;
	/* test only: a log worker that has taken the context parks here, as one
	 * inside a long acquire does */
	if (current->flags & PF_WQ_WORKER)
		mxfs_dbg_sb_cover_park(mp);
	mxfs_acqfall_enter(&acqfall, key);
	rc = mxfs_v5_dlm_inode_lock(dlm, key, MXFS_LOCK_EX, gres);
	mxfs_acqfall_exit(&acqfall);
	if (rc == -EREMCHG)
		pr_warn("mxfs: P960-AUTH-TRANSITION-FAIL-SB slot=%u key=%llu rc=%d comm=%s -- the takeover the SB summary lock waited on stalled; failing THIS lock (the caller covers nothing and never writes the SB unlocked), not the mount\n",
			mp->m_mxfs_node_slot, (unsigned long long)key, rc,
			current->comm);
	return rc;
}

/*
 * 0.84.5 (D-...-0960): the mount's root inode lookup as a fallible boundary
 * — nothing dirty, no transaction, the mount not yet published.  The AG
 * acquire inside the untrusted iget and the inode lock after it may both be
 * refused; either refusal fails the MOUNT through its ordinary unwind.
 */
int
mxfs_iget_root_fallible(struct xfs_mount *mp, xfs_ino_t ino,
			struct xfs_inode **ipp)
{
	struct mxfs_acqfallible	acqfall;
	int			dl_ms = READ_ONCE(mxfs_mount_root_deadline_ms);
	int			mode = READ_ONCE(mxfs_mount_root_deadline_from_admit);
	int			floor_ms = READ_ONCE(mxfs_mount_root_floor_ms);
	u64			deadline = 0;
	u64			base = mp->m_mxfs_mount_t0_ns;
	u64			admit = mp->m_mxfs_barrier_admit_ns;
	const char		*from = "mount";
	int			iget_flags = XFS_IGET_UNTRUSTED;
	int			error;

	/* mount_root_trusted_imap: only where xfs_imap would not walk the
	 * inode btree for a trusted number either */
	if (READ_ONCE(mxfs_mount_root_trusted_imap) &&
	    ino == mp->m_sb.sb_rootino &&
	    (M_IGEO(mp)->blocks_per_cluster == 1 || M_IGEO(mp)->inoalign_mask)) {
		iget_flags = 0;
		pr_info("mxfs: P-MOUNT-ROOT-TRUSTED ino=%llu bpc=%u inoalign_mask=%u comm=%s -- the root lookup places the inode arithmetically; AG 0's lock is not taken (mount_root_trusted_imap)\n",
			(unsigned long long)ino, M_IGEO(mp)->blocks_per_cluster,
			M_IGEO(mp)->inoalign_mask, current->comm);
	}

	/*
	 * H-JMB2: one deadline for the whole lookup, counted from the mount's
	 * start -- or, with mount_root_deadline_from_admit, from the admission
	 * barrier's admit (see the switch).  The registration stays open across
	 * the inode lock below, whose own registration (mxfs_ilock_fallible)
	 * carries none: the earliest deadline of the task's registrations for
	 * the inode binds.
	 */
	if (dl_ms > 0 && base) {
		deadline = base + (u64)dl_ms * NSEC_PER_MSEC;
		if (mode == 1 && admit > base) {
			deadline = admit + (u64)dl_ms * NSEC_PER_MSEC;
			from = "admit";
		} else if (mode == 2 && admit > base && floor_ms > 0 &&
			   admit + (u64)floor_ms * NSEC_PER_MSEC > deadline) {
			deadline = admit + (u64)floor_ms * NSEC_PER_MSEC;
			from = "admit-floor";
		}
	}
	mxfs_acqfall_enter_kind(&acqfall, ino, false, deadline);
	error = xfs_iget(mp, NULL, ino, iget_flags, 0, ipp);
	if (!error) {
		error = mxfs_ilock_fallible(*ipp, XFS_ILOCK_EXCL);
		if (error) {
			xfs_irele(*ipp);
			*ipp = NULL;
		}
	}
	mxfs_acqfall_exit(&acqfall);
	if (error && deadline && ktime_get_ns() >= deadline)
		pr_warn("mxfs: P-MOUNT-ROOT-DEADLINE ino=%llu rc=%d deadline_ms=%d since_mount_ms=%llu since_admit_ms=%llu from=%s comm=%s -- the mount's root lookup was refused at its deadline; the mount fails rather than wait on\n",
			(unsigned long long)ino, error, dl_ms,
			(unsigned long long)((ktime_get_ns() -
					      mp->m_mxfs_mount_t0_ns) /
					     NSEC_PER_MSEC),
			mp->m_mxfs_barrier_admit_ns ?
			(unsigned long long)((ktime_get_ns() -
					      mp->m_mxfs_barrier_admit_ns) /
					     NSEC_PER_MSEC) : 0ULL,
			from, current->comm);
	return error;
}

/* The hook's verdict: this acquire is being abandoned, fail the operation
 * with `rc` (0.84.5: -EIO for an abandoned wait, -EAGAIN for a stalled
 * authority transition — the caller may simply try again later).  Every
 * caller is a begin-hook arm that returns with no holder counted for `mode`,
 * so the unlock of what this begin took owes no DLM end (unowed[]). */
void
mxfs_acqfall_give_up_rc(u64 ino, int rc, uint8_t mode)
{
	struct mxfs_acqfallible *e;
	bool counted = false;

	spin_lock(&mxfs_acqfall_lock);
	hash_for_each_possible(mxfs_acqfall_hash, e, node,
			       (unsigned long)current) {
		if (e->task == current && !e->ag && e->ino == ino) {
			e->gave_up = true;
			e->rc = rc;
			if (e->unowed[mxfs_acqfall_mode_ix(mode)] < U16_MAX) {
				e->unowed[mxfs_acqfall_mode_ix(mode)]++;
				counted = true;
			}
			break;
		}
	}
	spin_unlock(&mxfs_acqfall_lock);
	if (counted)
		atomic_inc(&mxfs_acqfall_unowed_total);
}

void
mxfs_acqfall_give_up(u64 ino, uint8_t mode)
{
	mxfs_acqfall_give_up_rc(ino, -EIO, mode);
}

/* Read and clear, so a caller that retries starts from a clean verdict.
 * *rc receives the errno the give-up named (valid only when true). */
bool
mxfs_acqfall_taken(struct mxfs_acqfallible *e, int *rc)
{
	bool gave_up = e->gave_up;

	if (rc && gave_up)
		*rc = e->rc ? e->rc : -EIO;
	e->gave_up = false;
	e->rc = 0;
	return gave_up;
}

/*
 * 0.84.13: PEEK, from inside an audited call, at whether the current
 * task's registered acquire of this inode has already been refused.  The
 * lookup registers the directory around xfs_dir_lookup, whose own
 * xfs_ilock_data_map_shared carries the acquire; when that acquire gave
 * up the local lock is still taken (xfs_ilock returns void) and the lookup
 * would go on to read directory blocks under no grant — a stale image
 * cached as current.  So the lookup asks here, right after its lock, and
 * returns before it reads anything; the verdict is read and cleared by the
 * registering caller, not by this peek.
 */
bool
mxfs_acqfall_refused(u64 ino)
{
	struct mxfs_acqfallible *e;
	bool refused = false;

	spin_lock(&mxfs_acqfall_lock);
	hash_for_each_possible(mxfs_acqfall_hash, e, node,
			       (unsigned long)current) {
		if (e->task == current && !e->ag && e->ino == ino) {
			refused = e->gave_up;
			break;
		}
	}
	spin_unlock(&mxfs_acqfall_lock);
	return refused;
}
EXPORT_SYMBOL(mxfs_acqfall_refused);

/*
 * The acquire under the current task's lookup of this directory completed on a
 * grant that a release of this node had already given away (P-ACQ-MODE-LOWERED).
 * The epoch moved before the lookup samples it, so an epoch that stays where the
 * sample found it would prove nothing.
 */
void
mxfs_acqfall_grant_lost(u64 ino)
{
	struct mxfs_acqfallible *e;

	spin_lock(&mxfs_acqfall_lock);
	hash_for_each_possible(mxfs_acqfall_hash, e, node,
			       (unsigned long)current) {
		if (e->task == current && !e->ag && e->ino == ino) {
			if (e->lookup)
				e->grant_lost = true;
			break;
		}
	}
	spin_unlock(&mxfs_acqfall_lock);
}

/*
 * xfs_dir_lookup's question right after it has locked the directory; on an error
 * the caller must read nothing.  -EIO: the acquire under that lock was refused
 * (as mxfs_acqfall_refused).  For the name lookup that registered the directory
 * (mxfs_dir_lookup_fallible) also:
 *   -ESTALE when the reload under that acquire found another incarnation on the
 *   platter: the fork in hand is a dead directory's.  xfs_lookup asks that at its
 *   start, before any acquire, and with dir_lookup_one_lock this is the first;
 *   a sample of i_dlm_epoch, and the drop of the cached blocks the refresh left
 *   to it.  The caller holds the directory's lock and grant from before this call
 *   until it has read the entry, so the sample is of the tenure the entry is read
 *   under and every block the read finds cached was read under that lock, unless
 *   the drop had to leave one: `dropped` says that it did not.
 */
int
mxfs_dir_lookup_granted(struct xfs_inode *dp)
{
	struct mxfs_acqfallible *e;
	struct mxfs_acqfallible *mine = NULL;	/* this task's, no other's */
	bool refused = false;
	bool evict = false;

	spin_lock(&mxfs_acqfall_lock);
	hash_for_each_possible(mxfs_acqfall_hash, e, node,
			       (unsigned long)current) {
		if (e->task == current && !e->ag && e->ino == dp->i_ino) {
			refused = e->gave_up;
			if (!refused && e->lookup) {
				mine = e;
				e->epoch = READ_ONCE(dp->i_dlm_epoch);
				/* the loss is behind the sample: name an
				 * epoch that is over, and the entry is read
				 * again */
				if (unlikely(e->grant_lost))
					e->epoch--;
				e->epoch_set = true;
				evict = e->evict_owed;
				e->evict_owed = false;
			}
			break;
		}
	}
	spin_unlock(&mxfs_acqfall_lock);
	if (refused)
		return -EIO;
	if (!mine)
		return 0;
	if (mxfs_incarn_map_refused(dp, "dir_lookup"))
		return -ESTALE;
	smp_rmb();	/* the epoch before the entry, as a seqlock reader */
	if (evict)
		mine->dropped = mxfs_dir_lookup_evict_owed(dp);
	return 0;
}
EXPORT_SYMBOL(mxfs_dir_lookup_granted);

/*
 * THE EXPLICIT, ERROR-RETURNING ACQUIRE for an audited call site.
 *
 * xfs_ilock returns void and always takes the local lock components it is
 * asked for; the cluster grant underneath it is what can fail.  A caller
 * converted to this interface gets the answer at the acquisition itself,
 * before it touches any state the grant protects: 0 with every component of
 * `flags` held and the grant established, or -EIO (or -EINTR for a killed
 * task) with every component of `flags` released again — exactly the ones
 * this call took, nothing it did not.  Only the named inode may give up;
 * nested acquires of other inodes inside the ride wait as they always did.
 *
 * Audited sites: open (mxfs_dlm_open_protect, its own ride), getattr, and
 * the read path (the coherency envelope and the IOLOCK ride).  Each sits
 * where nothing is dirty and no transaction is open.
 */
int
mxfs_ilock_fallible(struct xfs_inode *ip, uint flags)
{
	struct mxfs_acqfallible	acqfall;
	int			ret = 0, rc = 0;

	mxfs_acqfall_enter(&acqfall, ip->i_ino);
	xfs_ilock(ip, flags);
	if (mxfs_acqfall_taken(&acqfall, &rc)) {
		/*
		 * 0.87.23: the begin hook installed nothing for a request that
		 * gave up (it reset the inode to NONE and returned), so no DLM
		 * end is owed for these components — an end here found no
		 * holder and printed P71-UNDERFLOW on every give-up.
		 */
		xfs_iunlock(ip, flags | XFS_ILOCK_MXFS_NOEND);
		ret = fatal_signal_pending(current) ? -EINTR : rc;
	}
	mxfs_acqfall_exit(&acqfall);
	return ret;
}

/*
 * 0.84.4: readdir is an audited site — nothing dirty, no transaction, the
 * VFS holds only the directory's i_rwsem — and it acquires the directory's
 * cluster lock at up to four places (the consumer refresh, the shortform
 * outer lock, the format dispatch, and once per data block of a leaf
 * listing), each of which may now be refused.  One line names the stage so
 * a lap can say WHICH acquire the fault met.
 */
int
mxfs_readdir_refused(struct xfs_inode *dp, const char *stage, int rc)
{
	pr_warn_ratelimited(
	    "mxfs: P958-READDIR-REFUSED ino=%llu stage=%s rc=%d comm=%s -- readdir refused: the cluster acquire was abandoned; failing the listing instead of waiting on it\n",
		(unsigned long long)dp->i_ino, stage, rc, current->comm);
	return rc;
}

/*
 * 0.84.13: the lookup is an audited site.  Nothing is dirty and no
 * transaction is open; the VFS holds the parent's i_rwsem and a refused
 * lookup fails the path walk with the refusal's errno, which is what every
 * syscall that resolves a name reports.  Two acquires: the consumer refresh
 * (stage=refresh; not taken with dir_lookup_one_lock) and the directory read
 * inside xfs_dir_lookup (stage=dir), which asks mxfs_dir_lookup_granted right
 * after its lock so a refused acquire reads no directory block.
 */
int
mxfs_lookup_refused(struct xfs_inode *dp, const char *stage, int rc)
{
	pr_warn_ratelimited(
	    "mxfs: P958-LOOKUP-REFUSED ino=%llu stage=%s rc=%d comm=%s -- lookup refused: the directory's cluster acquire was abandoned; failing the name resolution instead of waiting on it\n",
		(unsigned long long)dp->i_ino, stage, rc, current->comm);
	return rc;
}

/*
 * 0.84.14: the write path's timestamp update.  A direct write whose data
 * grant is a cached PR fast-paths its shared IOLOCK ride and then, inside
 * kiocb_modified, xfs_vn_update_time takes ILOCK_EXCL — a cluster EX in a
 * transaction that is reserved and clean with nothing joined.  Measured
 * (s596d) as the first request such a write sends, so it is the acquire a
 * discarded request meets.  Register the inode around the call: the acquire
 * gives up at its budget, xfs_vn_update_time asks mxfs_acqfall_refused after
 * its lock and cancels the clean reservation, and the verdict is reported
 * here with the write's own stage name.
 */
int
mxfs_kiocb_modified_fallible(struct kiocb *iocb)
{
	struct file		*file = iocb->ki_filp;
	struct xfs_inode	*ip = XFS_I(file_inode(file));
	struct mxfs_acqfallible	acqfall;
	int			error, rc = 0;

	/*
	 * kiocb_modified for a blocking iocb is file_remove_privs then
	 * file_update_time.  Only the second is registered: the setuid strip
	 * runs a setattr and possibly an xattr removal, each with its own
	 * transaction and ilock and no peek, so a refused acquire under them
	 * would proceed on a local lock with no grant.  They wait, as before.
	 */
	error = file_remove_privs(file);
	if (error)
		return error;
	mxfs_acqfall_enter(&acqfall, ip->i_ino);
	error = file_update_time(file);
	if (mxfs_acqfall_taken(&acqfall, &rc)) {
		error = fatal_signal_pending(current) ? -EINTR : rc;
		pr_warn_ratelimited(
		    "mxfs: P958-WRITE-REFUSED ino=%llu stage=timestamp mode=excl rc=%d comm=%s -- write refused: the cluster acquire was abandoned; failing the write with nothing held instead of waiting on it\n",
			(unsigned long long)ip->i_ino, error, current->comm);
	}
	mxfs_acqfall_exit(&acqfall);
	return error;
}
EXPORT_SYMBOL(mxfs_kiocb_modified_fallible);

/*
 * 0.84.15: the attribute-change transaction (chmod, chown, utimensat) as an
 * audited boundary.  xfs_trans_alloc_ichange reserves tr_ichange, takes
 * ILOCK_EXCL — a cluster EX — and only then joins the inode and reserves
 * quota, so that acquire is the first request the change sends and the
 * reservation behind it is clean with nothing joined.  Register the inode
 * around the call: the acquire gives up at its budget, the allocator asks
 * mxfs_acqfall_refused right after its lock and cancels the reservation, and
 * the verdict is reported here with the operation's name.  The dquots the
 * caller allocated before the transaction are released on its own error
 * path, exactly as for any other allocation failure.
 */
int
mxfs_trans_alloc_ichange_fallible(struct xfs_inode *ip, struct xfs_dquot *udqp,
				  struct xfs_dquot *gdqp, struct xfs_dquot *pdqp,
				  bool force, struct xfs_trans **tpp,
				  const char *op)
{
	struct mxfs_acqfallible	acqfall;
	int			error, rc = 0;

	mxfs_acqfall_enter(&acqfall, ip->i_ino);
	error = xfs_trans_alloc_ichange(ip, udqp, gdqp, pdqp, force, tpp);
	if (mxfs_acqfall_taken(&acqfall, &rc)) {
		error = fatal_signal_pending(current) ? -EINTR : rc;
		pr_warn_ratelimited(
		    "mxfs: P958-SETATTR-REFUSED ino=%llu op=%s rc=%d comm=%s -- attribute change refused: the cluster acquire was abandoned; the clean reservation is cancelled instead of waiting on it\n",
			(unsigned long long)ip->i_ino, op, error, current->comm);
	}
	mxfs_acqfall_exit(&acqfall);
	return error;
}
EXPORT_SYMBOL(mxfs_trans_alloc_ichange_fallible);

/*
 * 0.84.20: the extended-attribute CHANGE (setxattr, removexattr, the
 * security init of a new inode) as an audited boundary.  xfs_attr_set reserves its transaction through
 * xfs_trans_alloc_inode — and, for an inode with no attr fork yet, first
 * runs xfs_attr_add_fork's own reservation the same way — so the ILOCK_EXCL
 * inside that allocator is the change's first request, taken on a
 * reservation that is clean with nothing joined.  Register the inode around
 * the allocator only: the allocator asks mxfs_acqfall_refused right after
 * its lock and cancels the reservation, and the verdict is reported here
 * with the change's stage (addfork, set, remove).  The transaction body
 * that follows a granted acquire holds ILOCK_EXCL throughout and takes no
 * further acquire of this inode, so nothing after the boundary can be
 * refused.
 */
int
mxfs_attr_trans_alloc_fallible(struct xfs_inode *ip, struct xfs_trans_res *resv,
			       unsigned int dblocks, unsigned int rblocks,
			       bool force, struct xfs_trans **tpp,
			       const char *stage)
{
	struct mxfs_acqfallible	acqfall;
	int			error, rc = 0;

	mxfs_acqfall_enter(&acqfall, ip->i_ino);
	error = xfs_trans_alloc_inode(ip, resv, dblocks, rblocks, force, tpp);
	if (mxfs_acqfall_taken(&acqfall, &rc)) {
		error = fatal_signal_pending(current) ? -EINTR : rc;
		pr_warn_ratelimited(
		    "mxfs: P958-XATTRSET-REFUSED ino=%llu stage=%s rc=%d comm=%s -- extended-attribute change refused: the cluster acquire was abandoned; the clean reservation is cancelled instead of waiting on it\n",
			(unsigned long long)ip->i_ino, stage, error, current->comm);
	}
	mxfs_acqfall_exit(&acqfall);
	return error;
}
EXPORT_SYMBOL(mxfs_attr_trans_alloc_fallible);

/*
 * 0.84.21: the page fault as an audited boundary — the ruling's separate
 * case, because its failure is VM_FAULT_SIGBUS to the faulting task rather
 * than an errno.  A read fault takes a counted PR hold directly
 * (mxfs_dlm_ilock_begin, not xfs_ilock) before filemap_fault; a write
 * fault first updates the timestamps (file_update_time ->
 * xfs_vn_update_time, ILOCK_EXCL in a reserved clean transaction) and then
 * takes a counted EX hold before iomap_page_mkwrite.  Each of those is
 * taken with no folio locked, nothing dirty and no transaction joined, so a
 * refusal leaves nothing to undo beyond the hold itself: the hook's end is
 * called for a begin that installed nothing, exactly as xfs_iunlock does
 * for every other fallible site, and the fault returns SIGBUS.  The nested
 * xfs_ilock inside the iomap path rides the counted hold and sends no
 * request of its own.
 */
int
mxfs_dlm_ilock_begin_fallible(struct xfs_inode *ip, uint8_t mode)
{
	struct mxfs_acqfallible	acqfall;
	int			ret = 0, rc = 0;

	mxfs_acqfall_enter(&acqfall, ip->i_ino);
	mxfs_dlm_ilock_begin(ip, mode);
	if (mxfs_acqfall_taken(&acqfall, &rc)) {
		mxfs_dlm_ilock_end(ip, mode);
		ret = fatal_signal_pending(current) ? -EINTR : rc;
	}
	mxfs_acqfall_exit(&acqfall);
	/*
	 * -EAGAIN names a stalled authority transition, not a lost request;
	 * an errno caller may simply try again later, but a fault has no
	 * retry, so it waits it out exactly as an unregistered caller does.
	 */
	if (ret == -EAGAIN) {
		mxfs_dlm_ilock_begin(ip, mode);
		ret = 0;
	}
	return ret;
}

int
mxfs_fault_update_time_fallible(struct file *file)
{
	struct xfs_inode	*ip = XFS_I(file_inode(file));
	struct mxfs_acqfallible	acqfall;
	int			error, rc = 0;

	mxfs_acqfall_enter(&acqfall, ip->i_ino);
	error = file_update_time(file);
	if (mxfs_acqfall_taken(&acqfall, &rc))
		error = fatal_signal_pending(current) ? -EINTR : rc;
	else
		error = 0;	/* upstream ignores a timestamp failure here */
	mxfs_acqfall_exit(&acqfall);
	/* A stalled authority transition: the update was cancelled clean
	 * (as any failed timestamp update is ignored here); the hold that
	 * follows waits it out. */
	if (error == -EAGAIN)
		error = 0;
	return error;
}

int
mxfs_fault_refused(struct xfs_inode *ip, const char *stage, int rc)
{
	pr_warn_ratelimited(
	    "mxfs: P958-FAULT-REFUSED ino=%llu stage=%s rc=%d comm=%s -- page fault refused: the cluster acquire was abandoned; SIGBUS to the faulting task instead of waiting on it\n",
		(unsigned long long)ip->i_ino, stage, rc, current->comm);
	return rc;
}
EXPORT_SYMBOL(mxfs_dlm_ilock_begin_fallible);
EXPORT_SYMBOL(mxfs_fault_update_time_fallible);
EXPORT_SYMBOL(mxfs_fault_refused);

int
mxfs_dir_lookup_fallible(struct xfs_inode *dp, const struct xfs_name *name,
			 xfs_ino_t *inum, struct xfs_name *ci_name,
			 uint8_t *ftypep, bool evict_owed,
			 unsigned long *epoch)
{
	struct mxfs_acqfallible	acqfall;
	int			error, rc = 0;

	mxfs_acqfall_enter(&acqfall, dp->i_ino);
	/* only this task reads these, through its own registration */
	acqfall.lookup = true;
	acqfall.evict_owed = evict_owed;
	error = xfs_dir_lookup(NULL, dp, name, inum, ci_name, ftypep);
	if (mxfs_acqfall_taken(&acqfall, &rc)) {
		error = mxfs_lookup_refused(dp, "dir",
				fatal_signal_pending(current) ? -EINTR : rc);
	} else if (acqfall.epoch_set && acqfall.epoch != *epoch) {
		/* counted in either setting: the grant the caller's sample was
		 * taken under, or none, ended before the entry was read */
		atomic_inc(&mxfs_dir_lookup_epoch_moved_n);
		/* the new sample answers for the entry only when no block of an
		 * earlier tenure can have been read; if one may have, the
		 * caller's stands and sends the lookup round again */
		if (acqfall.dropped && (READ_ONCE(mxfs_dir_lookup_one_lock) &
					MXFS_DIR_LOOKUP_ONE_EPOCH))
			*epoch = acqfall.epoch;
	}
	mxfs_acqfall_exit(&acqfall);
	return error;
}

/*
 * 0.84.11: a namespace operation (create, mkdir) is an audited site at its
 * FIRST cluster acquire — the parent directory's exclusive lock, taken after
 * the transaction has been reserved and before anything is allocated, logged
 * or joined.  A refusal there cancels a clean reservation through the
 * operation's ordinary error path and fails the syscall with the refusal's
 * errno; it never cancels a dirty transaction, which is not an undo.  One
 * line names the operation so a lap can say which acquire the fault met.
 */
/*
 * 0.84.19: the extended-attribute READ is an audited site.  xfs_attr_get and
 * xfs_attr_list take the attr-fork lock themselves, hold no transaction and
 * have nothing dirty, and every caller of theirs returns the error: getxattr
 * and listxattr to userspace; the capability read inside truncate, write
 * and setattr reads as "nothing to strip" and the operation goes on to its
 * own acquire; exec fails.  (POSIX ACLs and the handle ioctls are not
 * compiled into this module — xfs_acl.o and xfs_handle.o are excluded in
 * Kbuild — so there is no ACL read on a permission check.)  Measured (s601g)
 * as the FIRST acquire an ftruncate through a held fd sends, ahead of the
 * size transaction, so it was the acquire a discarded request met there.
 */
int
mxfs_xattr_refused(struct xfs_inode *ip, const char *op, int rc)
{
	pr_warn_ratelimited(
	    "mxfs: P958-XATTR-REFUSED ino=%llu op=%s rc=%d comm=%s -- extended-attribute read refused: the cluster acquire was abandoned; failing the read with nothing held instead of waiting on it\n",
		(unsigned long long)ip->i_ino, op, rc, current->comm);
	return rc;
}
EXPORT_SYMBOL(mxfs_xattr_refused);

int
mxfs_namespace_refused(struct xfs_inode *dp, const char *op, int rc)
{
	pr_warn_ratelimited(
	    "mxfs: P958-NAMESPACE-REFUSED op=%s ino=%llu rc=%d comm=%s -- %s refused: the directory's cluster acquire was abandoned; cancelling the clean reservation and failing the operation instead of waiting on it\n",
		op, (unsigned long long)dp->i_ino, rc, current->comm, op);
	return rc;
}

/*
 * 0.84.11: the SET forms.  remove and link take their first acquire as a
 * pair (the directory and the child, xfs_lock_two_inodes inside
 * xfs_trans_alloc_dir), rename as two to five (xfs_lock_inodes); at both
 * the transaction is reserved and clean and nothing is joined.  Every
 * distinct member is registered for the duration of the set acquire, so
 * any of them may give up.  A member that gave up does not stop the
 * remaining members' acquires — they wait exactly as they always did, and
 * the set helpers' own ordering, ABBA breaker and rwsem retry loops run
 * unchanged — so a refusal costs at most one budget per faulted member.
 * The verdicts are read after the set is taken; on any refusal the whole
 * set is released again (an unlock after a given-up acquire is the same
 * balance mxfs_ilock_fallible relies on) and the first refusal's errno is
 * returned with nothing held.
 *
 * The registrations end only after that release.  A given-up member's
 * acquire installed no holder, and its unlock's DLM end consumes the count
 * the give-up left on the member's registration; ended first, the
 * registration took the count with it and the end ran against no holder
 * (P71-UNDERFLOW at both helpers in acqcv2's acqfall_unowed_skip=1 arm).
 */
int
mxfs_lock_two_inodes_fallible(struct xfs_inode *ip0, uint ip0_mode,
			      struct xfs_inode *ip1, uint ip1_mode)
{
	struct mxfs_acqfallible	f0, f1;
	int			rc0 = 0, rc1 = 0, ret = 0;
	bool			g0, g1;

	mxfs_acqfall_enter(&f0, ip0->i_ino);
	mxfs_acqfall_enter(&f1, ip1->i_ino);
	xfs_lock_two_inodes(ip0, ip0_mode, ip1, ip1_mode);
	g0 = mxfs_acqfall_taken(&f0, &rc0);
	g1 = mxfs_acqfall_taken(&f1, &rc1);
	if (g0 || g1) {
		xfs_iunlock(ip1, ip1_mode);
		xfs_iunlock(ip0, ip0_mode);
		ret = fatal_signal_pending(current) ? -EINTR : (g0 ? rc0 : rc1);
	}
	mxfs_acqfall_exit(&f1);
	mxfs_acqfall_exit(&f0);
	return ret;
}

/*
 * With @rd the set is taken by mxfs_lock_inodes_relock, which checks each
 * member right after its grant: a dead member refused there (@rd->drop)
 * returns -ESTALE with every grant already ended and no rwsem taken, so
 * nothing is released here.  A given-up member's end inside that refusal
 * consumes its registration's unowed count, as xfs_iunlock's would.
 */
int
mxfs_lock_inodes_fallible(struct xfs_inode **ips, int n, uint lock_mode,
			  struct mxfs_relock_dead *rd)
{
	struct mxfs_acqfallible	f[5];
	int			i, ret = 0;

	if (n > 5)
		n = 5;
	for (i = 0; i < n; i++) {
		if (!ips[i] || (i && ips[i] == ips[i - 1]))
			continue;
		mxfs_acqfall_enter(&f[i], ips[i]->i_ino);
	}
	if (rd) {
		ret = mxfs_lock_inodes_relock(ips, n, lock_mode, rd);
		if (ret)
			goto out_exit;	/* -ESTALE, nothing held */
	} else {
		xfs_lock_inodes(ips, n, lock_mode);
	}
	for (i = 0; i < n; i++) {
		int frc = 0;

		if (!ips[i] || (i && ips[i] == ips[i - 1]))
			continue;
		if (mxfs_acqfall_taken(&f[i], &frc) && !ret)
			ret = frc;
	}
	if (ret) {
		for (i = n - 1; i >= 0; i--) {
			if (!ips[i] || (i && ips[i] == ips[i - 1]))
				continue;
			xfs_iunlock(ips[i], lock_mode);
		}
		if (fatal_signal_pending(current))
			ret = -EINTR;
	}
out_exit:
	/* after the release, as mxfs_lock_two_inodes_fallible's */
	for (i = 0; i < n; i++) {
		if (!ips[i] || (i && ips[i] == ips[i - 1]))
			continue;
		mxfs_acqfall_exit(&f[i]);
	}
	return ret;
}

/* 0 = current task is not in recovery context. */
uint8_t
mxfs_task_recovery_phase(void)
{
	struct mxfs_recovtask *e;
	uint8_t phase = 0;

	spin_lock(&mxfs_recovtask_lock);
	hash_for_each_possible(mxfs_recovtask_hash, e, node,
			       (unsigned long)current) {
		if (e->task == current) {
			phase = e->phase;
			break;
		}
	}
	spin_unlock(&mxfs_recovtask_lock);
	return phase;
}
