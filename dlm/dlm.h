/*
 * MXFS — Multinode XFS
 * Portable DLM engine — data structures and API
 *
 * Manages the distributed lock table. Processes lock requests from the
 * local cache and from remote peers, enforces the 6-mode compatibility
 * matrix, and handles lock queuing, granting, conversion, and BAST.
 *
 * Ported from kernel/mxfs_dlm.h — replaces kernel types with PAL types.
 *
 * Copyright (c) 2026
 * SPDX-License-Identifier: GPL-2.0
 */

#ifndef MXFS_LIBMXFS_DLM_H
#define MXFS_LIBMXFS_DLM_H

#include "../pal/pal.h"
#include "../include/mxfs/mxfs_common.h"
#include "../include/mxfs/mxfs_dlm.h"

/* ─── Lock entry — one per (resource, owner) pair ─── */

struct mxfs_lock {
	struct mxfs_resource_id resource;
	mxfs_node_id_t      owner;
	uint8_t              mode;       /* MXFS_LOCK_NL..MXFS_LOCK_EX */
	uint8_t              state;      /* MXFS_LSTATE_* */
	uint32_t             flags;      /* MXFS_LKF_* */
	uint64_t             queued_at;  /* when lock request was first queued */
	uint64_t             granted_at; /* mxfs_pal_time_ms() timestamp */
	uint32_t             grant_gen;  /* sess-tcp: per-grant generation token */
	bool                 handoff;    /* this grant is a cross-node EX
									  * handoff (a DIFFERENT node held EX since
									  * this owner last did) — set by the master
									  * from dg_shadow.last_owner, delivered to
									  * the grantee.  The reliable replacement
									  * for the lossy DIR_MODIFY evict-ring. */
	uint32_t             dir_epoch;  /* (design review): per-resource MONOTONIC
									  * cross-node handoff epoch.  The master bumps
									  * dg_shadow.epoch on every cross-node EX
									  * handoff and stamps it on each grant; the
									  * grantee stores it here.  LEVEL-triggered
									  * (compare > valid_epoch) replacement for the
									  * edge-triggered `handoff` bool — a grantee
									  * that missed intermediate handoffs still sees
									  * the epoch advanced and refreshes exactly
									  * once. */
	mxfs_epoch_t         request_epoch; /* requester's epoch, echoed in grant */
	/*
	 * (tcp-authority-ledger step 3): the holder's ledger identity
	 * and the DURABLE grant id.  Master side: filled at decision time from
	 * the LOCK_REQ (owner_inc/slot/req_id), from the ledger after the
	 * commit (auth_epoch/grant_seq/lineage).  Holder side (mirror): copied
	 * from the LOCK_GRANT so the LOCK_RELEASE carries them back.
	 * `imported` = a ledger-backed blocker installed from a page load
	 * (no live table history; gen 0; released only by its owner's
	 * {node, inc, grant_id} or by the recovery purge).  `decide_gen` = the
	 * page-ownership generation the decision was made under; the commit
	 * and the delivery both re-check it.
	 */
	uint64_t             owner_inc;
	uint16_t             owner_slot;
	bool                 imported;
	uint32_t             req_id;
	/*
	 * The logical acquisition this entry serves, as the requester named it
	 * (see acq_seq in struct mxfs_dlm_lock_req).  A re-send carrying the
	 * same acq_seq, owner_inc and mode is the SAME wait: the entry keeps
	 * its place in the chain and keeps queued_at, so its age is the age of
	 * the wait rather than the age of the last re-send.
	 *
	 * acq_bast_ms is when a blocking notification was last fired on this
	 * entry's behalf.  A re-send does not fire another one until that is
	 * older than the re-fire interval, so a lost notification is still
	 * recovered while a one-second re-send cadence cannot turn into a
	 * notification storm at a holder that is already draining.
	 */
	uint64_t             acq_seq;
	uint64_t             acq_last_ms;   /* last re-send seen for this wait */
	uint64_t             acq_bast_ms;   /* last blocking notification fired */
	uint32_t             acq_retx;      /* re-sends absorbed by this entry */
	uint64_t             auth_epoch;
	uint64_t             grant_seq;
	uint64_t             lineage;
	uint64_t             decide_gen;
	/* a PENDING_RELEASE whose retirement commit failed (neither
	 * durable nor superseded) carries its release identity here and is
	 * re-driven by the master's mxfs_dlm_release_retry_tick; 0 = not
	 * stuck (the transition that set PENDING_RELEASE is in flight). */
	uint64_t             rel_failed_ms;
	/* instrument: when a peer's release last set PENDING_RELEASE, so a
	 * re-send answered by nobody can say how long the transition has run */
	uint64_t             rel_pending_ms;
	uint32_t             rel_id;
	bool                 rel_remote;
	/*
	 * 0.89.0 (D-0977): open-holder marks.  open_op = the mark change this
	 * entry's pending release carries (set when it goes PENDING_RELEASE,
	 * copied into the transition item).  open_holders / open_snap = the
	 * record's mask the master stamped on THIS grant (holder side: from the
	 * LOCK_GRANT; master side: from the commit) and whether the entry is an
	 * exclusive grant that carries a valid snapshot.
	 */
	int8_t               open_op;
	/* The mark change of a release of an earlier tenure of this node that was
	 * taken off the list unapplied (mxfs_dl_rel_superseded bit 8): the next
	 * release that states none carries it.  Own entries only. */
	int8_t               open_owed;
	/* The master whose grant this entry of ours mirrors; 0 = made here. */
	mxfs_node_id_t       grant_from;
	uint32_t             kept_left;     /* on ctx->kept: page_left_n of its page then */
	/* acq_seq is that of a request which met an entry read from the ledger: the
	 * lock may be a later acquisition's, so the name alone ends nothing */
	bool                 name_unsure;
	bool                 open_snap;
	uint64_t             open_holders;
	/* a LOCAL grant just made GRANTED by finalize and not yet
	 * claimed by a waiter or a later local request (cleared by both under
	 * the table write lock).  If the waiter is gone (budget exhausted while
	 * the grant was PENDING_DURABLE) the master releases the orphan itself
	 * — the local analogue of the unsolicited-GRANT LOCK_RELEASE. */
	bool                 unclaimed;
	/*
	 * A LOCK_CANCEL for this entry's acquisition arrived while its grant
	 * was still committing (PENDING_DURABLE).  When the commit lands the
	 * grant is retired instead of delivered: the requester has left, and a
	 * delivery it might never receive cannot be relied on to bounce it.
	 */
	bool                 cancelled;
	/*
	 * A fresh request whose grant the ledger refused for capacity (its home
	 * page full) stays queued as a WAITING waiter instead of being freed, so
	 * a later request for the resource queues behind it rather than taking
	 * the next free entry first (dl_capacity_park).  cap_parked_ms = when it
	 * was last refused or re-asked; one not re-asked for MXFS_CAP_PARK_TTL_MS
	 * is dropped by the next request for the resource.
	 */
	bool                 cap_parked;
	uint64_t             cap_parked_ms;
	/*
	 * A shared read grant this node made for itself on a resource whose master
	 * is a dead node in blocked recovery (dlm.c, rblk_shadow_read): never in
	 * the ledger, never sent, released locally.  rblk_master is that dead
	 * master.  rblk_revoked: the file layer has been asked to give it back,
	 * and it serves nothing more meanwhile.
	 */
	bool                 rblk_shadow;
	bool                 rblk_revoked;
	mxfs_node_id_t       rblk_master;
	struct mxfs_lock     *next;      /* hash chain link */
	struct mxfs_lock     *work_next; /* deferred BAST/grant work list */
	void                 *pend_waiter; /* the mxfs_dlm_pending a
									  * LOCAL thread is blocked on for THIS queued
									  * entry (NULL when none / not local-queued).
									  * Never dereferenced — identity only.  Set by
									  * dlm_lock_impl when queueing WAITING, cleared
									  * at promotion and at the requester's own
									  * timeout-unlink.  mxfs_dlm_unlock's WAITING/
									  * BLOCKED fallback MUST NOT reap an entry with
									  * a live waiter attached (run19/20 proven: it
									  * ate a concurrent create's in-flight request,
									  * whose dangling pointer then freed a recycled
									  * LIVE remote grant at timeout -> concurrent
									  * EX -> durable dirent loss). */
};

/* ─── Pending remote request — tracks outstanding lock forwarded to master ─── */

#define MXFS_DLM_PENDING_BITS  8
#define MXFS_DLM_PENDING_SIZE  (1 << MXFS_DLM_PENDING_BITS)

struct mxfs_dlm_pending {
	struct mxfs_dlm_pending *next;          /* hash chain */
	struct mxfs_resource_id resource;
	mxfs_mutex_t            *lock;
	mxfs_cond_t             *cond;
	bool                    done;
	uint8_t                 granted_mode;
	uint8_t                 want_mode;      /* the mode this wait asked for; NL = any grant answers it */
	int                     status;         /* 0 or negative errno */
	mxfs_epoch_t            request_epoch;  /* epoch when request was sent */
	uint32_t                req_id;         /* idempotent retry id */
	uint32_t                first_req;      /* the first request of the acquisition this
						 * attempt belongs to; a grant that answers an
						 * older one is another acquisition's
						 * (mxfs_dl_grant_names_wait).  0 = unknown */
	uint32_t                flags;          /* the request's MXFS_LKF_*: a would-block
						 * deny answers only a request that asked
						 * not to queue */
};

/*
 * (step 3e): a LOCK_RELEASE sent to a remote master that has not
 * been ACKed yet.  The releaser stops using the lock at once but keeps
 * this state — re-sending on a timer (mxfs_dlm_release_retry_tick) — and
 * may not report release / unmount completion until the ACK
 * (mxfs_dlm_wait_release_acks).
 */
struct mxfs_dlm_pending_release {
	struct mxfs_dlm_pending_release *next;
	struct mxfs_resource_id resource;
	uint32_t                rel_id;     /* what its acknowledgement names */
	uint32_t                order;      /* its first rel_id: taken as the entry left the
	                                     * table, so it orders the tenures */
	uint32_t                grant_gen;
	uint64_t                auth_epoch;
	uint64_t                grant_seq;
	uint64_t                lineage;
	uint64_t                name;       /* the ended tenure's acquisition; 0 = no tenure */
	uint64_t                upto;       /* every acquisition up to this one is over */
	uint64_t                view;       /* what the master asked to have echoed */
	uint8_t                 mode;
	int8_t                  open_op;    /* 0.89.0: the mark change every re-send carries */
	bool                    warned;     /* named once as long unacknowledged */
	bool                    held;       /* a thread that sends it has it in hand: whoever takes
	                                     * it off the list leaves it to that thread to free */
	bool                    gone;       /* taken off the list while held */
	bool                    sending;    /* a send of it is under way */
	bool                    kept;         /* for its open mark: its master was dead when it was made */
	int                     refused_sends; /* of `sends`, those before the last refusal, in the
						* departure's wait (dl_relall_refused_by_page) */
	uint32_t                page;       /* the resource's ledger page */
	uint32_t                seq;        /* its place on the list, ascending from the head */
	mxfs_node_id_t          sent_to;    /* the master the last send went to */
	int                     sends;
	uint64_t                sent_ms;    /* the last send; 0 = refused, or never sent */
	uint64_t                first_ms;   /* the first send */
};

struct mxfs_tauth_ledger;       /* dlm/tauth_ledger.h */

/* ─── Callback function types ─── */

struct mxfs_dlm_ctx;

/* Queued lock was promoted to GRANTED */
typedef void (*mxfs_dlm_grant_cb)(struct mxfs_dlm_ctx *ctx,
				  const struct mxfs_resource_id *resource,
				  mxfs_node_id_t owner,
				  uint8_t mode);

/* Incompatible request arrived for a lock we hold — downgrade or release */
typedef void (*mxfs_dlm_bast_cb)(struct mxfs_dlm_ctx *ctx,
				 const struct mxfs_resource_id *resource,
				 mxfs_node_id_t owner,
				 uint8_t requested_mode);

/* Send a DLM message to a remote node */
typedef int (*mxfs_dlm_send_cb)(struct mxfs_dlm_ctx *ctx,
				mxfs_node_id_t target,
				const void *msg, size_t len);

/* Membership changed — all locks purged, caches must be invalidated */
typedef void (*mxfs_dlm_membership_cb)(struct mxfs_dlm_ctx *ctx);

/*
 * 0.90.21: one holder a ledger record names, put to the mount layer's
 * settled-owner oracle (owners_settled_cb in the context).  {node, inc} is
 * the exclusive holder and `slot` the heartbeat slot the record gives it;
 * node == 0 asks about a shared-holder bit, which names a slot and no
 * incarnation.  `settled` and `why` are the answer; `tenant` / `tenant_inc`
 * name who the same table read shows holding `slot` (0 = nobody), which is
 * the node that answers for a shared-holder bit on it.
 */
struct mxfs_dlm_owner_query {
	mxfs_node_id_t  node;
	uint64_t        inc;
	int             slot;
	bool            settled;
	const char      *why;
	mxfs_node_id_t  tenant;
	uint64_t        tenant_inc;
};

/* ─── Per-mount DLM context ─── */

/* A grant a wait solicited that arrived between two of its attempts; see
 * the acq[] entry in the context below. */
struct mxfs_dlm_acq_grant {
	uint8_t             have;
	uint8_t             mode;
	uint8_t             handoff;
	uint32_t            grant_gen;
	uint32_t            dir_epoch;
	uint64_t            auth_epoch;
	uint64_t            grant_seq;
	uint64_t            lineage;
	uint64_t            adopted_ms;
};

struct dlm_rblk_wset;   /* dlm.c: rblk_shadow_read's writer set */
struct dlm_rblk_pin;    /* dlm.c: rblk_route_pin's pinned pages */

struct mxfs_dlm_ctx {
	/* Lock hash table */
	struct mxfs_lock    **buckets;
	uint32_t            bucket_count;
	uint32_t            lock_count;
	mxfs_rwlock_t       *table_rwlock;

	/* Node identity */
	mxfs_node_id_t      local_node;

	/* Shutdown flag: when set, remote lock requests fail fast.
	 *
	 * Set at UNMOUNT and nowhere else.  It is NOT set by the withdrawal path,
	 * so it says nothing about a node that has lost its authority over the
	 * shared LUN while still mounted — that is what `authority` below is for,
	 * and the two must not be conflated: productive acquisitions closing is
	 * not the same event as the DLM engine going away. */
	volatile bool        shutting_down;

	/* The filesystem's unmount has begun (put_super's entry,
	 * mxfs_dlm_unmount_begun), many store commits before shutting_down
	 * goes up; requests are still served in full.  Read only by the bulk
	 * authority passes (dl_umount_takeover_stop); unmount_begun_ms is the
	 * time it went up, for their log line. */
	volatile bool        unmount_begun;
	uint64_t             unmount_begun_ms;

	/* "Has this incarnation's authority over the shared LUN closed?", asked
	 * of the layer above rather than called directly, because this file also
	 * builds user-mode against binaries that do not link the disklock.  NULL
	 * means nobody is tracking an authority here and there is nothing to
	 * lose.  Takes cb_data, like every other callback on this context. */
	int                 (*authority_lost_cb)(void *data);

	/* sess-tcp double-grant fix: monotonic per-grant generation counter.
	 * Protected by table_rwlock (every grant site holds it).  Never 0. */
	uint32_t             grant_gen_next;

	/* Epoch */
	mxfs_epoch_t        current_epoch;
	mxfs_mutex_t        *epoch_lock;

	/* Active node list for distributed mastering */
	struct {
		mxfs_node_id_t  nodes[MXFS_MAX_NODES];
		int             count;
		mxfs_mutex_t    *lock;
	} active_nodes;

	/* wall-clock (ms) of the most recent membership CHANGE (set in
	 * mxfs_dlm_update_active_nodes whenever the active set changed).  The
	 * grant path freezes EX grants for mxfs_memb_settle_ms after a change so
	 * the workload never runs while membership/mastership is still converging
	 * (cluster formation ramp 1->N, or a real death) — the proven split-brain
	 * window (P-STALEMASTER-GRANT at active_count<N).  0 = no change yet. */
	uint64_t            last_memb_change_ms;

	/* v0.11.78 (D7): view-signature convergence proof.  The wall-clock
	 * settle window above is the FALLBACK; the fast path settles as soon
	 * as every node in my active view has confirmed (via the lease
	 * beacon's piggybacked view signature) that it computes the SAME
	 * sorted-membership signature — i.e. mastery (nodes[hash%count]) is
	 * provably identical cluster-wide.  my_view_* are written under
	 * active_nodes.lock together with the set; peer_views[] entries are
	 * written by the lease RX path and read by the settle gate. */
	uint32_t            my_view_count;
	uint64_t            my_view_hash;
	/* a view of two or more members has been installed in this context.
	 * Written under active_nodes.lock with the view, never cleared: the
	 * membership callback runs after that lock is dropped, and a count it
	 * reads then can already be a later view's. */
	bool                view_was_multi;
	struct {
		mxfs_node_id_t  node_id;    /* 0 = slot empty */
		uint32_t        count;
		uint64_t        hash;
		uint64_t        rx_ms;      /* mxfs_pal_time_ms() at receipt */
		bool            withdrawn;  /* the beacon renewed WITHDRAWN */
	} peer_views[MXFS_MAX_NODES];
	/*
	 * dl_settle_skip_excluded: members of the active view whose exclusion a
	 * durable certificate proves (member_fenced_cb answered yes).  Such a
	 * member is dead, kept in the view only for mastership until its slice is
	 * replayed, and never beacons again, so the settle gate does not wait for
	 * its confirmation.  Written under active_nodes.lock; an entry is dropped
	 * when its node leaves the view.  settle_excluded_scan_ms is when the
	 * gate last asked member_fenced_cb (a platter read), so concurrent
	 * waiters ask at most once per MXFS_DLM_SETTLE_EXCL_SCAN_MS.
	 */
	mxfs_node_id_t      settle_excluded[MXFS_MAX_NODES];
	int                 settle_excluded_n;
	uint64_t            settle_excluded_scan_ms;

	/* Pending remote requests (waiting for remote master grant) */
	struct mxfs_dlm_pending *pending_buckets[MXFS_DLM_PENDING_SIZE];
	mxfs_mutex_t        *pending_lock;

	/* Callbacks */
	mxfs_dlm_grant_cb       grant_cb;
	mxfs_dlm_bast_cb        bast_cb;
	mxfs_dlm_send_cb        send_cb;
	mxfs_dlm_membership_cb  membership_cb;
	void                    *cb_data;
	/*
	 * 0.74.0 (D-FENCE-PRECOMMAND-RETRY-UNBOUNDED-NO-BLOCKED-STATE-0904): is
	 * `node` a DEAD member whose journal-slice recovery is terminally
	 * blocked on this node's prover (fence unprovable past the bounded
	 * series)?  Its grants stay frozen in the master table until a later
	 * re-drive proves exclusion, so a request that conflicts with one of
	 * them is DENIED (MXFS_ERR_RECOVERY_BLOCKED / -EHOSTDOWN) instead of
	 * queued behind it for the whole acquire budget.  Answered from the
	 * mount layer's per-slot blocked table; NULL or 0 = not blocked.
	 */
	int                     (*recovery_blocked_cb)(void *data,
						       mxfs_node_id_t node);
	/*
	 * Is `node` a dead member whose pending recovery already carries a
	 * durable certificate proving its incarnation excluded (stage
	 * SNAPSHOTTING or later, read from the platter)?  Its writes are refused
	 * at the target, so it can commit no ledger change; the owner-seal
	 * barrier need not wait for it (dl_seal_skip_certified).  NULL or 0 = no.
	 */
	int                     (*member_fenced_cb)(void *data, mxfs_node_id_t node);
	/*
	 * 0.75.28: is `node` a LIVE member — lease valid, identity not retired,
	 * recovery neither blocked nor refused?  Answers the acquire path's
	 * question once its budget is exhausted: a request queued behind a live
	 * master or live holders is waiting on a slow release, not on a
	 * coordination failure, so the requester keeps waiting instead of
	 * shutting its own mount down.  NULL = no oracle (nothing is live).
	 */
	int                     (*node_live_cb)(void *data, mxfs_node_id_t node);
	/*
	 * D-PARTITION-SURVIVOR-LOOKUP-FAILS-EIO-AT-20S-WHILE-THE-CUT-OFF-MASTER-
	 * IS-LIVE: is the lock-network link to `node` down — no connection, or
	 * this node's data to it unacknowledged and its oldest segment being
	 * retransmitted — and, unless `any_size`, is `node` the only other live
	 * member?  1 with *silent_ms (how long nothing has been acknowledged or
	 * received) and *why ("disconnected", "unacked", or with
	 * acq_unconfirmed_reach_probes "probes"); 0 when the link was
	 * acknowledging, or the cluster has another member and any_size is 0.
	 * Membership (node_live_cb) cannot tell a master on the far side of a
	 * cut, still a member until its death is declared, from a live master
	 * that dropped one request; the transport can.  sample (may be NULL) is
	 * filled with what the answer was read from, whatever it is, for the
	 * P958 line that reports the decision.  NULL = no oracle.
	 */
	int                     (*node_link_down_cb)(void *data,
						     mxfs_node_id_t node,
						     int any_size,
						     uint64_t *silent_ms,
						     const char **why,
						     char *sample,
						     size_t sample_len);
	/*
	 * 0.84.2: is the CALLING task's acquire of `resource` at a fallible
	 * boundary — a caller audited to fail its operation cleanly instead of
	 * waiting (open, getattr, the read path)?  Answered by the mount layer's
	 * per-task registry.  The engine uses it for exactly one thing: a task
	 * that has been sent a fatal signal leaves the wait with -EINTR at its
	 * next one-second attempt boundary, and the classifier above abandons
	 * the acquisition by name.  A caller that is not registered is never
	 * interrupted, because it cannot unwind.  NULL = nobody is fallible.
	 */
	int                     (*acq_fallible_cb)(void *data,
						   const struct mxfs_resource_id *resource);
	/*
	 * H-JMB2: how many ms THIS task's acquire of `resource` may still wait,
	 * when it sits at a fallible boundary with a deadline (the mount's root
	 * lookup, mount_root_deadline_ms from the mount's start); -1 for no
	 * deadline.  At 0 the waits end and the acquire is refused: the settle
	 * gate waits no longer, a transition wait ends -EREMCHG, and the retry
	 * loop returns -EAGAIN as when its budget is spent.  A first attempt is
	 * always made.  NULL = no deadlines.
	 */
	int                     (*acq_deadline_cb)(void *data,
						   const struct mxfs_resource_id *resource);
	/*
	 * 0.75.115: is THIS node's own session poisoned — its log shut down, its
	 * heartbeat slot withdrawn, its PR key retained, a survivor still to fence
	 * and replay its slice?  While that holds, an incarnation may not release
	 * an on-disk grant: the grant is the evidence the survivor's fence-time
	 * manifest is sealed from, and a released one comes back 'notheld' against
	 * every image the dead incarnation logged under it.
	 *
	 * The mount layer enforces that at each of its own release wrappers, which
	 * is one gate per caller and therefore one gate to forget — the inode FREE
	 * path was missed for exactly that reason (D-0945).  This oracle exists so
	 * the question can also be asked HERE, at the two primitives every release
	 * funnels through, where forgetting is not possible.  NULL = no oracle.
	 */
	int                     (*local_poisoned_cb)(void *data);
	/*
	 * 0.75.30 (D-TCP-REFUSED-VICTIM-KEEPS-MASTERSHIP-OUT-OF-MASK-RESOURCES-
	 * UNAVAILABLE-0910): is `owner` a dead node whose slice replay was
	 * TERMINALLY REFUSED?  Such a node leaves the view (its pages are
	 * remastered and taken over like a completed recovery's) but its
	 * ledger records are NOT retired wholesale: the grants inside its
	 * quarantined domain stay frozen for the life of the mount, only the
	 * provably out-of-domain ones are purged.  res == NULL asks about the
	 * owner alone: 1 = refused (with *slot_out its heartbeat slot, or -1),
	 * 0 = not a refused victim.  res != NULL asks about one record of a
	 * refused owner: 1 = keep it frozen (inside the domain, or not provably
	 * outside it, or FSWIDE), 0 = provably outside, retire it.  NULL =
	 * no refusals exist (every purge is unconditional).
	 */
	int                     (*refused_owner_cb)(void *data, mxfs_node_id_t owner,
						    const struct mxfs_resource_id *res,
						    int *slot_out);

	/*
	 * (tcp-authority-ledger step 3): the durable authority ledger.
	 * `ledger_required` is set by the mount layer for a TCP mount on a
	 * volume that carries the region (PROTO_GEN 8 requires it); until
	 * mxfs_dlm_attach_ledger runs, every grant is REFUSED (activation
	 * barrier: no in-memory grant may coexist with EMPTY records).
	 * `ledger_gen` is the page-ownership generation: bumped on every
	 * membership change (my_view_hash folded with our incarnation), the
	 * ledger's owner_gen mirrors it, and every decision records it.
	 * `ledger_failed` latches a proven-unrecoverable ledger state (fail
	 * stop: no further grants; releases still ACK).  `ledger_fenced` says
	 * the fail-stop was the target refusing this node's writes (its key is
	 * off the LUN): the refused grants answer -ESHUTDOWN, not -EIO.
	 */
	struct mxfs_tauth_ledger *ledger;
	/* heartbeat-slot -> {node, incarnation} resolver (the disklock table),
	 * used to name the owner of an imported shared-holder bit.  0 = the
	 * slot has no live tenant (the bit still blocks, owner UNKNOWN). */
	mxfs_node_id_t          (*slot_node_cb)(void *data, int slot, uint64_t *inc_out);
	uint64_t                *page_import_gen;   /* per page: gen last imported */
	/* (D-0348 step 2): the ROUTING GEOMETRY — the region's page
	 * count and hash seed.  Set from the ledger at attach, or explicitly
	 * (mxfs_dlm_set_ledger_geometry) for a node that read the region header
	 * but holds no active ledger; 0/0 = the minimum geometry, seed 0 (CAW
	 * transport / pre-attach).  Every member must route identically. */
	uint32_t                page_count;
	uint64_t                hash_seed;
	uint16_t                hash_version;   /* routing version; 0 = version 1 */
	/* dl_takeover_hot_first: resources whose home pages a takeover pass
	 * moves before the rest (mxfs_dlm_set_takeover_hot); set once at mount,
	 * before any pass can run, and freed with the context */
	struct mxfs_resource_id *takeover_hot;
	uint32_t                takeover_hot_n;
	/* dl_page_master_hrw, read once at mxfs_dlm_create and fixed for the
	 * context's life: which member masters a page (dlm_pick_master).  A
	 * write to the parameter while mounted must not re-route a live view. */
	bool                    page_master_hrw;
	bool                    ledger_required;
	volatile bool           ledger_failed;
	volatile bool           ledger_fenced;
	uint64_t                local_inc;
	uint16_t                local_slot;
	uint64_t                ledger_gen;
	uint64_t                view_seq;       /* membership changes seen: makes
											 * ledger_gen MONOTONIC (a view
											 * flap A->B->A must not reuse
											 * a generation: harness-proven
											 * stale cached pages) */
	mxfs_atomic32_t         req_id_next;    /* dlm_next_id */
	mxfs_atomic32_t         rel_id_next;
	/* The peers' grants a membership change took off the table, on pages that
	 * stayed this node's, until the page is read again (dl_import_keeps_gen):
	 * one chain per bucket, under table_rwlock; and how often each page has
	 * stopped being this node's. */
	struct mxfs_lock        **kept;
	uint32_t                *page_left_n;
	/* a page has left this node since the last drop of the entries that stood for
	 * other nodes' locks on such pages (dl_entry_needs_page bit 2) */
	bool                    peer_sweep_owed;
	/* recovery-purged owners: a record whose owner is here is retired on
	 * page load instead of imported (dead ids never return). */
	/* walked: an owner purge walk (mxfs_dlm_ledger_purge_owner) has begun
	 * for it on this mount -- done, under way, or queued for re-drive; a
	 * mark from a page takeover alone (dlm_page_departed_authority) walks
	 * nothing (see mxfs_dl_import_purge_skip_purged) */
	struct { mxfs_node_id_t node; int slot; bool walked; } purged_owners[MXFS_MAX_NODES];
	int                     purged_owner_count;
	/*
	 * 0.84.5 (D-...-0960): incarnations a bulk takeover was asked to take
	 * over by name (mxfs_dlm_handoff_takeover).  Keyed by {node, inc}, not
	 * by node id, because one of them is this node's OWN previous
	 * incarnation — the settled predecessor whose pages the takeover-only
	 * pass moves — and marking that node id purged would retire this
	 * incarnation's records too.  dlm_authority_dead answers true for
	 * them, so a request on one of their pages is served on demand ahead
	 * of the pass instead of parking for the whole pass.
	 */
	struct { mxfs_node_id_t node; uint64_t inc; } settled_auth[MXFS_MAX_NODES];
	int                     settled_auth_count;
	/*
	 * 0.84.5 (D-...-0960): monotonic count of page takeovers this node has
	 * completed (prepared to their owner, activated when the owner is us),
	 * counted once per page at the end of the per-page transaction, by
	 * every path (bulk, orphan sweep, on demand).  It is the progress a
	 * request parked on a page in transition watches: answered to remote
	 * requesters in LOCK_DENY grant_gen and in NOT_OWNER prepared_seq.
	 * transition_progress_rx is the highest value a bootstrap has relayed
	 * to this node.
	 */
	uint64_t                takeover_pages_done;
	uint64_t                transition_progress_rx;
	uint64_t                transition_answers;     /* AUTH_TRANSITION denies sent */
	/* the page and the result of the last on-demand takeover a request made,
	 * named by the line that reports a stalled transition wait: most of the
	 * ways that takeover can fail return silently */
	uint32_t                ondemand_last_page;
	int                     ondemand_last_rc;
	/*
	 * 0.75.20 (D-...-0909): members that have announced a clean departure
	 * (a FROZEN hand-off flagged MXFS_HANDOFF_F_DEPARTING) but whose
	 * goodbye has not yet dropped them from the view.  Hand-off routing
	 * (the eager pass, the FROZEN receiver's serve-or-relay decision, the
	 * hand-off re-check) maps pages over the view WITHOUT them — the same
	 * mapping the departing node used — so a page it handed us is served
	 * here instead of relayed straight back to it.  Written and read under
	 * active_nodes.lock; an entry is dropped when its node leaves the view.
	 * `departing` is the local node's own state, set for the departure
	 * hand-off pass so its FROZENs carry the flag.
	 */
	struct { mxfs_node_id_t node; uint64_t inc; } departing_nodes[MXFS_MAX_NODES];
	int                     departing_count;
	bool                    departing;
	/*
	 * dl_depart_route_around (D-SURVIVOR-LOCK-REQS-TO-A-DEPARTING-MASTER-
	 * WAIT-OUT-ITS-TEARDOWN): a departure announces itself when its teardown
	 * begins (MXFS_HANDOFF_DEPARTING), so peers master its pages for their
	 * new requests and ask it for each page they need, instead of waiting
	 * for its GOODBYE.  depart_route is the departing node's own state: from
	 * the announcement it serves such an ask, releasing its own grants on the
	 * page first.  The counters are the departure's (depart_ask_*) and the
	 * peer's (route_*), printed by P-DEPART-ROUTE-* lines.
	 */
	bool                    depart_route;
	uint64_t                depart_route_t0;        /* announcement, ms */
	uint64_t                depart_pass_t0;         /* hand-off pass begun, ms; 0 = not yet */
	uint64_t                depart_asks_served;
	uint64_t                depart_asks_declined;   /* dl_depart_ask_fit */
	uint64_t                depart_ask_released;
	uint64_t                depart_ask_release_fail;
	uint64_t                depart_ask_max_ms;
	uint64_t                route_rx;               /* announcements received */
	uint64_t                route_woken;            /* requests woken by them */
	uint64_t                route_unsent;           /* sends to a departing master skipped */
	/* The SEAL CUT of the fence-time manifest (TCP replay authority): an
	 * owner listed here has been fenced and its ledger records are being
	 * (or have been) collected as the replay gate's authority.  Its late
	 * releases are refused, so the sealed authority cannot change between
	 * the seal and the replay verdict; the recovery purge is the only
	 * retirement and clears the entry (mxfs_dlm_purge_node). */
	struct { mxfs_node_id_t node; uint64_t inc; } sealed_owners[MXFS_MAX_NODES];
	int                     sealed_owner_count;
	uint64_t                sealed_releases_refused;
	/* unanchored releases (orphan NAKs) this master dropped because the
	 * sender's entry was acquired after the NAK was sent
	 * (dlm_rrel_floor_admits) */
	uint64_t                rrel_floor_skips;
	/* D-TEARDOWN-REQUEST-BACKLOG-DRAINS-AT-8MS-AN-ITEM-AFTER-THE-TRANSPORT-STOPS:
	 * where a peer's release costs its request worker once this node's
	 * teardown has begun (shutting_down at entry).  Milliseconds summed over
	 * every such release: in the page prepare, waiting for table_rwlock, in
	 * the promote (the ledger commit, the finalize and the ACK's send), and in
	 * the ledger commits alone; ACK sends whose first try failed, the time
	 * their resend's sleep and resend took, and resends that failed too.
	 * Several workers add to them at once, hence atomics.  Printed once, as
	 * P-RREL-TEARDOWN-COST, by mxfs_dlm_log_teardown_costs. */
	mxfs_atomic32_t         td_rrel_n, td_rrel_ms, td_rrel_max_ms;
	mxfs_atomic32_t         td_rrel_prep_ms, td_rrel_lock_ms, td_rrel_promote_ms;
	mxfs_atomic32_t         td_commit_n, td_commit_ms, td_commit_max_ms;
	mxfs_atomic32_t         td_ack_fail_n, td_ack_resend_ms, td_ack_fail2_n;
	/* the page prepares made once the teardown had begun (any caller): how
	 * many, ms in dlm_page_ensure_mine and in dlm_ledger_import_page, and how
	 * many took 5 ms or more in each; the longest of either */
	mxfs_atomic32_t         td_prep_n, td_prep_ensure_ms, td_prep_import_ms;
	mxfs_atomic32_t         td_prep_ensure_slow_n, td_prep_import_slow_n, td_prep_max_ms;
	uint64_t                td_gen_first;   /* ledger_gen at the first such prepare */
	/* the releases a clean departure's acknowledgement waits ended with still
	 * unacknowledged (mxfs_dlm_release_all's pre and post waits), for
	 * mxfs_dlm_relall_unclean */
	int                     relall_left;
	/* The seal barrier this node is running as prover, if any
	 * (mxfs_dlm_seal_barrier): the members asked to seal seal_bar_victim
	 * under seal_bar_id, and which of them have answered with what.  Under
	 * table_rwlock; seal_bar_n == 0 when no barrier is in progress. */
	uint32_t                seal_bar_id;
	mxfs_node_id_t          seal_bar_victim;
	mxfs_node_id_t          seal_bar_nodes[MXFS_MAX_NODES];
	int32_t                 seal_bar_rc[MXFS_MAX_NODES];
	bool                    seal_bar_acked[MXFS_MAX_NODES];
	int                     seal_bar_n;
	/* (D-0342): owners whose ledger purge did NOT complete (a page
	 * commit failed or the view moved mid-walk).  Their imported blockers
	 * stay in the table — they mirror the bits still on the platter — and
	 * the MASTER re-runs the purge from mxfs_dlm_release_retry_tick over
	 * the pages it masters NOW until a whole pass returns 0. */
	struct { mxfs_node_id_t node; int slot; uint64_t since_ms; int rc; }
							purge_pending[MXFS_MAX_NODES];
	int                     purge_pending_count;
	uint64_t                ledger_purge_partial, ledger_purge_redrives;
	/* instrumentation: which dlm_lock_impl site answered
	 * MXFS_DLM_RETRY (index = site, see dlm_retry()); the exhaustion
	 * message prints the tally so 'failed after 10 retries' names its
	 * cause. */
	uint32_t                retry_why[11];  /* [10] = ledger capacity wait */
	/* instrumentation: which exit of dlm_ledger_prepare and the page
	 * functions under it parked a retry_why[4] ('prepare') answer (index =
	 * DLM_PREP_*, see dlm_prep_site() in dlm.c; [0] = a park that named no
	 * exit, which should stay 0) */
	uint32_t                prep_site[12];
	/* un-ACKed releases (holder side) */
	struct mxfs_dlm_pending_release *rel_pending;
	mxfs_mutex_t            *rel_lock;
	/*
	 * Where dl_rel_pending_fifo appends: the last record's next field, or
	 * &rel_pending while the list is empty.  Kept under rel_lock by every
	 * insertion and removal, whatever the switch says.
	 */
	struct mxfs_dlm_pending_release **rel_pending_tailp;
	/*
	 * Instrument (D-CLEAN-UNMOUNT-RELEASES-EVERY-GRANT-ONE-AT-A-TIME-61S-FOR-96K),
	 * under rel_lock: the records on the list and the most there were since
	 * the last release-all began; the RELEASE_ACK searches of the list since
	 * then, the records they passed and the longest search.
	 */
	uint32_t                rel_pending_len, rel_pending_len_max;
	uint32_t                rel_seq;        /* under rel_lock: the last listed release's `seq` */
	/* under rel_lock: a master's answers "not here yet" (MXFS_ERR_REMASTER) to
	 * a listed release, read by the clean departure's barrier
	 * (dl_relall_refused_waits) */
	uint64_t                rel_refusals;
	/*
	 * Under rel_lock, for dl_relall_refused_by_page.  rel_page_due exists while that
	 * barrier waits and has rel_page_n entries, one a ledger page: from when on one
	 * refused release of the page may ask for it again, or MXFS_DLM_REL_PAGE_HERE once an
	 * answer has shown the page to be at its master.  rel_probe_from: the `seq` of the
	 * last release that asked, for the pages take turns; rel_probes: how many have.
	 * rel_refused_some: a refused release may be on the list.
	 */
	uint64_t                *rel_page_due;
	uint32_t                rel_page_n;
	uint32_t                rel_probe_from;
	uint64_t                rel_probes;
	bool                    rel_refused_some;
	/* How many listed releases there are per hash of their resource, kept under
	 * rel_lock: an acquire reads it without the lock and walks the list only
	 * when its resource may be on it. */
#define MXFS_DLM_REL_CNT_SLOTS  8192
	uint32_t                rel_pending_cnt[MXFS_DLM_REL_CNT_SLOTS];
	uint64_t                rel_ack_searches, rel_ack_steps, rel_ack_steps_max;
	/*
	 * D-2TCP-SURVIVOR-RX-THREAD-HELD-IN-GOODBYE-DRAIN-UNMOUNT-OVER-30S, fix
	 * part B (dl_relall_stall_measured), under rel_lock: the longest time from
	 * a release's first send to its acknowledgement, in two consecutive 60 s
	 * windows (the current one began at rel_ack_rtt_win_ms), so the clean
	 * departure's barrier knows how long this master is taking to apply a
	 * release right now, not at some time in the mount's past.
	 */
	uint64_t                rel_ack_rtt_win_ms, rel_ack_rtt_cur, rel_ack_rtt_prev;
	/*
	 * dl_relall_est_grant_rtt, under acq_lock (a leaf spinlock: the acquire
	 * path that samples it may hold inode locks): the longest wall of a
	 * queued acquire granted by a remote master, from its start to the grant,
	 * in two consecutive 60 s windows.  It includes that master's ledger
	 * commit, so a departer that masters nothing and has had no release
	 * acknowledged lately still knows what a release will cost there.
	 */
	uint64_t                grant_rtt_win_ms, grant_rtt_cur, grant_rtt_prev;
	/* the release-all's remote phase, written by its own thread: how long
	 * its releases' records waited for rel_lock, and the time in their
	 * sends (us) */
	uint64_t                relall_lockwait_us, relall_send_us;
	/*
	 * REQUESTER SIDE: cancellations sent and not yet acknowledged, retried
	 * on the release retry tick and given up after the same number of sends
	 * as a release.  Under rel_lock.  Owned by the engine, never by the task
	 * that abandoned the wait: cleanup must not depend on that task still
	 * existing.
	 */
	struct mxfs_dlm_pending_cancel {
		struct mxfs_dlm_pending_cancel *next;
		struct mxfs_resource_id resource;
		uint64_t                acq_seq;
		uint64_t                sent_ms;
		uint32_t                cancel_id;
		uint64_t                upto;       /* every acquisition up to this one is over */
		uint8_t                 mode;
		int                     sends;
	} *cancel_pending;
	uint32_t                cancel_id_next;
	uint64_t                cancel_sent;     /* first sends */
	uint64_t                cancel_resends;
	uint64_t                cancel_acked;
	uint64_t                cancel_unacked;  /* given up after max sends */
	/*
	 * MASTER SIDE: acquisitions whose sender abandoned them, so that a
	 * re-send of one that was still in flight — or replayed by a transport
	 * reconnect — cannot recreate the waiter or take a grant nobody will
	 * install.  On a single TCP stream a re-send cannot overtake the CANCEL
	 * that follows it, so this ring is the belt for the reconnect case, not
	 * the ordering.  Count-bounded, oldest overwritten; under table_rwlock.
	 */
#define MXFS_DLM_CANCEL_TOMBS 64
	struct {
		mxfs_node_id_t          sender;
		uint64_t                owner_inc;
		uint64_t                acq_seq;
		uint64_t                ms;
	} cancel_tomb[MXFS_DLM_CANCEL_TOMBS];
	uint32_t                cancel_tomb_next;
	/*
	 * 0.84.13, MASTER SIDE: acquisitions whose grant this master saw the
	 * sender CONSUME and release (LOCK_RELEASE with acq_done), so that a
	 * re-send of one that was still in flight when the grant went out is
	 * not queued as a fresh request after the release — which minted a
	 * second grant for a wait that no longer existed and had the requester
	 * bounce it (P958-ACQ-GRANT-BOUNCED, s594c).  Same shape as the cancel
	 * ring; larger, because releases are far more frequent than cancels
	 * and the window a stale re-send can span is the one-second re-send
	 * cadence plus transport latency.
	 */
#define MXFS_DLM_CONSUMED_TOMBS 256
	struct {
		mxfs_node_id_t          sender;
		uint64_t                owner_inc;
		uint64_t                acq_seq;
		uint64_t                ms;
	} consumed_tomb[MXFS_DLM_CONSUMED_TOMBS];
	uint32_t                consumed_tomb_next;
	uint64_t                consumed_tomb_added;
	uint64_t                consumed_resend_refused;
	/* TEST ONLY (dl_stale_resend_ino): the last LOCK_REQ sent for the named
	 * inode, re-sent once after that inode's next LOCK_RELEASE. */
	struct mxfs_dlm_lock_req dbg_stale_req;
	int                     dbg_stale_req_valid;
	uint64_t                cancel_rx;             /* cancels processed */
	uint64_t                cancel_waiters_removed;
	uint64_t                cancel_grants_retired;
	uint64_t                cancel_grants_retiring;
	uint64_t                cancel_absent;
	uint64_t                cancel_resend_refused; /* tombstoned re-sends */
	/* counters (P-TAUTH lines) */
	uint64_t                ledger_grants, ledger_denies, ledger_imports,
				ledger_ghosts, ledger_remaster, release_acks,
				release_resends, release_unacked,
				ledger_late_deliveries, ledger_imports_resolved,
				/* 0.75.5: a predecessor's shared bit on our own
							 * slot, released at import */
							ledger_import_residue,
							/* D-0966: an imported record of this incarnation
							 * adopted by a local request (fresh grant gen) */
							ledger_imports_adopted,
							/* 0.89.0 (D-0977): open-mark changes applied with
							 * no grant to ride (release found no table entry) */
							open_mark_only,
							/* refused bundles whose release was
							 * re-committed alone / retirements the master
							 * had to re-drive from the tick */
							ledger_release_recommits, ledger_release_stuck,
							ledger_release_redrives, ledger_local_orphans,
							/* 0.90.18: commits the ledger refused because the
							 * page image was loaded under an older ownership
							 * generation, re-read under the current one and
							 * retried (a membership change stales every cached
							 * page; a local release committed against one was
							 * dropped as "remastered" and stayed on the platter) */
							ledger_stale_image_retries;
	/* dl_capacity_reclaim: the full page last asked to make room and when
	 * (one page asked at most once per MXFS_DL_CAP_RECLAIM_MS; a lost update
	 * between two refusals only asks again) */
	uint32_t                cap_reclaim_page;
	uint64_t                cap_reclaim_ms;

	/*
	 * (tcp-authority-ledger step 4): ordered page handoff.  A page
	 * is decided on ONLY while page_state == DLM_PS_MINE and the ledger's
	 * cached image says ACTIVE(self); every other state parks the decision
	 * (-EAGAIN -> RETRY / REMASTER, fail closed).  Arrays are per page,
	 * protected by table_rwlock (write) for state changes.
	 *   bootstrap_cb   this node holds the LOWEST LIVE heartbeat slot and
	 *                  the membership has settled: it may claim UNOWNED
	 *                  pages and takes over a departed authority's pages
	 *   node_inc_cb    node id -> mount incarnation (0 = unknown) from the
	 *                  disklock table; a PREPARED must name the target's
	 *                  incarnation
	 */
	uint8_t                 *page_state;        /* DLM_PS_* */
	uint64_t                *page_req_ms;       /* last FREEZE_REQ sent */
	/* per page: an AG lock's no-queue request met it not ready and answered
	 * would-block; mxfs_dlm_prepare_wanted (the hand-off worker) prepares it.
	 * page_want_any: some page is marked since the last pass. */
	uint8_t                 *page_want;
	int                     page_want_any;
	uint64_t                prepare_wanted_pages;   /* prepared by that pass */
	uint64_t                prepare_wanted_failed;  /* its attempts that did not */
	/* dl_warm_hot_pages: the ledger generation the warm walk of takeover_hot
	 * runs for, its position in that list, and the pages it has marked */
	uint64_t                warm_hot_gen;
	uint32_t                warm_hot_next;
	uint64_t                warm_hot_marked;
	/* the walk's census for the generation it runs (P-WARM-HOT-WALK): pages
	 * another member masters, pages already ready, pages marked; and passes
	 * that returned before walking because the ledger was not active */
	uint32_t                warm_hot_remote;
	uint32_t                warm_hot_ready;
	uint32_t                warm_hot_gen_marked;
	uint64_t                warm_hot_inactive;
	bool                    (*bootstrap_cb)(void *data);
	/* (D-0345): WHO the bootstrap node is (id, incarnation; 0 =
	 * unknown), so a non-bootstrap master of an UNOWNED page can ask it to
	 * claim-and-hand-over instead of parking forever */
	mxfs_node_id_t          (*bootstrap_node_cb)(void *data, uint64_t *inc_out);
	uint64_t                (*node_inc_cb)(void *data, mxfs_node_id_t node);
	/* 0.75.69 (D-...-0927): is {node, inc} the CURRENT occupant of some
	 * heartbeat slot (the disklock table's "who is there now")?  The durable
	 * answer to whether a ledger page's authority or prepared target is
	 * still alive: a per-mount purged list cannot name the incarnations of
	 * eras this mount never saw, and the slot map can. */
	bool                    (*occupant_cb)(void *data, mxfs_node_id_t node,
					       uint64_t inc);
	/* 0.89.3 (D-0981): is {node, inc} a recovery VICTIM whose slice replay
	 * has not yet reached IMAGES_REPLAYED — its ledger records are the
	 * evidence the replay's current-safety check judges against the sealed
	 * fence-time manifest, and retiring one of them before that judgement
	 * is "authority mutated after the seal", a terminal whole-filesystem
	 * quarantine.  Dead is not reclaimable: this overrides every dead
	 * classification at the takeover choke point (dlm_takeover_page). */
	bool                    (*recovery_judging_cb)(void *data, mxfs_node_id_t node,
						       uint64_t inc);
	/* 0.90.64: does `slot` -- this mount's own -- still carry the records
	 * of the incarnation that held it before, kept for a recovery
	 * judgement?  True for the victim slot a whole-cluster bootstrap owner
	 * adopted as its own log, while its term is open: a resume or a
	 * takeover verifies that slot's replay against those records again, so
	 * a page import must install them as that incarnation's holders, never
	 * release them as residue of our own slot.  *node / *inc name the
	 * incarnation a shared bit of the slot is attributed to.  NULL = never. */
	bool                    (*slot_retained_cb)(void *data, int slot,
						    mxfs_node_id_t *node, uint64_t *inc);
	/*
	 * 0.90.21: have these holders LEFT FOR GOOD, with nothing of their
	 * journal slices left to replay?  A ledger record outlives the mount it
	 * names whenever that mount's release never reached the platter (a
	 * release dropped after its re-sends while every member was unmounting;
	 * a crash recovered by members that have since left), and the master
	 * that imports the page installs it as a live holder.  The per-mount
	 * lists (purged_owners, settled_auth) name only what THIS mount saw
	 * leave, and nothing can ask a holder that is in nobody's view to let
	 * go.  Measured on 4/tcp (0.90.18, tests/quiesce_remount_access.sh): a
	 * clean four-way unmount left 39 exclusive inode records, the next era's
	 * master of one page imported one of them, and a stat of that inode from
	 * another node queued behind it for as long as it was allowed to wait.
	 *
	 * The mount layer answers from ONE fresh pass over the heartbeat table
	 * (mxfs_disklock_incarnations_settled has the rule and its reasons).
	 * Returns the number answered settled, or a negative error with every
	 * answer false.  NULL = no oracle: nothing is retired on this ground.
	 */
	int                     (*owners_settled_cb)(void *data,
						     struct mxfs_dlm_owner_query *q,
						     int n);
	/* imported holders of owners in nobody's view are re-judged on the
	 * release tick: a record kept at import because its holder's tenancy
	 * was still being settled is retired once it has been */
	uint64_t                settled_judge_ms;   /* the last re-judgement */
	/* an import installed a holder no member carries (set under the table
	 * write lock); the tick clears it before a pass that finds none left */
	volatile bool           settled_scan_owed;
	/* exclusive holders already answered settled.  An incarnation is a
	 * random value that never establishes a second tenancy, so the answer
	 * cannot change and the next page that names the same holder needs no
	 * read of the heartbeat table.  A shared-holder bit names a slot, whose
	 * state does change, and is never remembered.  Ring, table_rwlock. */
	struct { mxfs_node_id_t node; uint64_t inc; } settled_owners[MXFS_MAX_NODES];
	uint32_t                settled_owner_next;
	uint64_t                ledger_settled_retired,     /* holders retired */
				ledger_settled_kept,        /* judged, not settled */
				ledger_settled_judgements,  /* oracle calls */
				ledger_settled_errors,      /* oracle or commit failed */
				ledger_tenant_attributed,   /* shared bits given the
							     * tenant the table named */
				unheld_answers;             /* notifications answered
							     * by the lock layer */
	volatile bool           handoff_scan;       /* eager pass owed */
	/*
	 * (D-0349): an EAGER per-page activation pass was tried here
	 * (tick walks every page the view names ours and runs the acquire
	 * chain) and REFUTED: in the 12-node usermode ramp it flooded the
	 * bootstrap node's serialized FREEZE_REQ handling (formation_test 9
	 * fails, -110 lock timeouts) and at the format-v2 geometry (67651
	 * pages) it is O(pages) durable writes per view change.  Pages stay
	 * lazily acquired; the bootstrap prepares UNOWNED pages in one
	 * transition (mxfs_tauth_ledger_prepare_unowned).  See ccmemory
	 * docs/rulings/d0349-eager-page-activation.md.
	 */
	uint64_t                handoff_reqs, handoff_frozen, handoff_defers,
				handoff_not_owner, handoff_activations,
				handoff_prepares, handoff_parked,
				handoff_takeovers, handoff_retargets,
				handoff_retarget_departed,  /* pages prepared for a node
							     * that left the view, taken
							     * back for a request */
				handoff_relay_on_ask,       /* pages prepared to this
							     * node and never consumed,
							     * activated when their new
							     * owner asked */
				handoff_ondemand,
				handoff_takeover_interrupted, /* D-0953: bulk passes
														   * stopped between pages
														   * because this mount
														   * began leaving */
							handoff_decertified,     /* D-0962: bulk passes stopped
													  * between pages because a peer
													  * joined on a lower slot and is
													  * now the certified writer */
							takeover_skip_noinc,     /* takeover pages taken to this
													  * node because the slot map could
													  * not name their hand-off owner's
													  * incarnation; the hand-off tick
													  * passes them on */
							handoff_refused_leaving,      /* D-0953: FROZEN hand-offs
														   * to a leaving mount, left
														   * PREPARED for the successor */
							handoff_auth_closed,     /* pages neither prepared,
													  * activated nor decided on
													  * because this incarnation's
													  * authority over the LUN has
													  * closed */
							handoff_self_consumed,   /* takeovers that activated a
													  * page a departed authority
													  * had prepared to this mount
													  * and whose FROZEN never came */
							handoff_stale_targets,   /* 0.75.18: hand-offs refused
													  * because the view moved
													  * during the freeze drain */
							handoff_depart_rx,       /* 0.75.20: departure hand-offs
													  * received and served */
							handoff_skip_dead;       /* hand-offs not made because
													  * the owner the view named is
													  * a member that is not live
													  * (a dead one held in the
													  * view); the page stayed with
													  * its live authority */
	/*
	 * Queue receipts from remote masters (MXFS_MSG_LOCK_QUEUED).  A master
	 * that cannot grant a remote request now queues it and says so; this
	 * records WHEN it last said so, per resource, so a requester whose
	 * acquire budget is spent can tell "the master has my request and a
	 * holder is draining" from "nothing has ever answered me".  Without it
	 * the two are the same observation — silence — and the acquire path
	 * cannot choose between waiting and giving up.
	 *
	 * Deliberately per-RESOURCE and not per-request: the pending entry that
	 * carries a request id is freed and reallocated on every one-second
	 * retry, so a per-request record would have to outlive the thing that
	 * names it.  What per-resource costs is precision in ONE direction only
	 * — a receipt for another task's acquire of the same inode can make this
	 * one look answered — and that direction is the safe one: it can only
	 * make a requester keep waiting, never make it give up on a master that
	 * is in fact serving it.
	 *
	 * Small ring, newest wins, no eviction policy beyond age: an entry that
	 * is not refreshed simply goes stale and stops counting as evidence.
	 */
#define MXFS_DLM_QACK_SLOTS  32
	struct {
		struct mxfs_resource_id resource;
		uint64_t                ms;      /* mxfs_pal_time_ms of arrival */
		mxfs_node_id_t          master;
		uint32_t                req_id;
	} qack[MXFS_DLM_QACK_SLOTS];
	uint32_t                qack_next;
	uint64_t                qack_rx;     /* receipts recorded */
	/*
	 * TEST ONLY (dl_qack_fault_*, dlm.c): receipts for the faulted inode held
	 * back on this node before they count.  Only mxfs_dlm_process_queued_ack
	 * touches these, under table_rwlock; they start zeroed with the ctx.
	 * Sized for two waiting tasks on the inode (a held read and a kworker
	 * were both measured waiting in lapq_unr1), each re-sent once a second
	 * and held 14 s: ~30 at once, and an overflow voids the arm.
	 */
#define MXFS_DLM_QACK_HELD_SLOTS 64
	struct {
		struct mxfs_resource_id resource;
		uint64_t                due_ms;  /* when it counts; 0 = slot free */
		mxfs_node_id_t          master;
		uint32_t                req_id;
		uint8_t                 mode;
	} qack_held[MXFS_DLM_QACK_HELD_SLOTS];
	uint32_t                qack_fault_gen;   /* knob generation they were held under */
	uint8_t                 qack_fault_first; /* mode 2: this generation's first went through */

	/*
	 * REQUESTER SIDE: the logical acquisitions this node currently has in
	 * flight against remote masters, so that every one-second re-send of
	 * the same wait carries the same acq_seq.
	 *
	 * Keyed by RESOURCE, not by task, because that is the granularity the
	 * master keys on: two local tasks acquiring one inode produce a single
	 * entry in the master's table (it dedups by owner node), so a per-task
	 * identity would hand the master two names for one queue entry.
	 *
	 * An entry is minted when a resource has no live acquisition, reused by
	 * every re-send and by every restart of the acquire classifier, and
	 * retired when the acquire ends.  ACQ_IDLE_MS is the backstop for a
	 * path that ends without retiring: it must comfortably exceed the
	 * one-second re-send cadence plus the classifier's longest backoff
	 * between restarts (5 s), and must be short enough that a genuinely
	 * new acquire minutes later gets a new name.
	 *
	 * A re-send that asks for a DIFFERENT mode is a different acquisition
	 * and mints a new sequence, so one name can never come to mean two
	 * different requests.
	 */
#define MXFS_DLM_ACQ_SLOTS   512
/* names of tenures that ended above what their release could state (dlm_acq_name_ended) */
#define MXFS_DLM_ACQ_ENDED   64
/* orphan NAKs whose request floor is remembered (dlm_acq_nak_floor): the
 * most recent this many, oldest overwritten */
#define MXFS_DLM_NAK_FLOORS  32
#define MXFS_DLM_ACQ_IDLE_MS 15000
/*
 * THE STATUS-DELIVERY CONTRACT a remote wait is judged against.  Every
 * re-send (period P = the one-second pending wait) is a status opportunity
 * the master answers with LOCK_QUEUED echoing that attempt's req_id.  D is the
 * allowance for that answer to arrive — an engineering service budget, not a
 * transport guarantee; N is how many consecutive opportunities may go
 * unanswered.  H = N x P + D is the bound after which a still-pending wait
 * whose master is a live member is DEGRADED_UNCONFIRMED.  Neither the 180 s
 * acquire budget nor the receipt-staleness window takes part.
 */
#define MXFS_DLM_ACQ_STATUS_LATENCY_MS 15000   /* D */
#define MXFS_DLM_ACQ_STATUS_MISSES     30      /* N */
/*
 * Outstanding attempt nonces kept per wait.  A receipt is accepted up to D
 * after its attempt was issued, and attempts are issued once per P, so the
 * ring must hold at least D / P of them or a reply that is inside the
 * allowance is rejected because its nonce has already been evicted.  Four
 * held about four seconds of history against a fifteen-second allowance; a
 * design consult named the contradiction.  Sixteen covers D at P with a
 * margin for a burst of attempts around a classifier restart.
 */
#define MXFS_DLM_ACQ_ATTEMPTS          16
/*
 * How often a re-send of a wait the master already has may fire another
 * blocking notification at the holder.  Not zero, because a notification can
 * be lost and re-sends are the only thing that would recover it; not the
 * one-second re-send cadence, because a holder in a long release drain then
 * receives one per second for the whole drain (measured: 238 across one 244 s
 * wait).  Ten seconds bounds the recovery of a lost notification at ten
 * seconds while cutting a 244 s drain's share to ~24.
 */
#define MXFS_DLM_ACQ_BAST_REFIRE_MS 10000
	struct {
		struct mxfs_resource_id resource;
		uint64_t                acq_seq;
		uint64_t                first_ms;  /* immutable first submission */
		uint64_t                last_ms;   /* last re-send */
		uint64_t                bast_ms;   /* last notification fired locally */
		/*
		 * The task that opened this record.  RECORDED, NOT KEYED ON — the
		 * name is deliberately per resource and mode, because the master
		 * models one wait per (resource, sender NODE) and a per-task name
		 * would push a second task's re-sends back onto replace-and-requeue
		 * and return that shape to one notification per re-send.  This field
		 * exists to MEASURE whether two tasks on one node ever share a record
		 * at all, which is what decides whether that sharing is worth a
		 * design change.  A design consult predicted it matters; nothing has
		 * yet observed it here.
		 */
		int                     owner_pid;
		uint8_t                 mode;
		uint8_t                 in_use;
		/*
		 * DEGRADED_UNCONFIRMED.  A remote master that is a live member and
		 * has never receipted this wait is, from here, indistinguishable
		 * from one holding the request behind a long drain — except by the
		 * receipts it sends.  master and receipt_ms are the evidence; a
		 * wait whose re-sends have gone unanswered for acq_degrade_ms since
		 * its first submission or its last receipt is marked degraded
		 * (degraded_ms), said once in the log, and exported through the
		 * mount's debugfs so the stall is visible without the stalled lock.
		 * A receipt or a grant clears it.  Nothing here ends the wait: a
		 * caller that cannot be failed keeps waiting, and this is how that
		 * wait stops being silent.
		 */
		mxfs_node_id_t          master;       /* who the attempts went to */
		uint64_t                receipt_ms;   /* arrival of the last ACCEPTED
											   * confirmation (diagnostic) */
		uint64_t                confirm_ms;   /* ISSUE time of the attempt that
											   * confirmation answered: the
											   * absence clock's anchor, so a
											   * delayed reply cannot buy an
											   * arbitrary new interval */
		uint64_t                degraded_ms;  /* 0 = not degraded */
		/* When this wait first met the early-leave predicate of a
		 * fallible waiter (acq_unconfirmed_leave), 0 = not since its
		 * last receipt or grant.  Makes the count once per wait, and
		 * lets a later receipt or grant count the would-leave as false. */
		uint64_t                unconf_ms;
		/* When the early leave was first held back for this wait because
		 * its master's lock-network link was down (acq_unconfirmed_reach),
		 * 0 = not since its last receipt or grant: the line once per wait. */
		uint64_t                unreach_ms;
		uint32_t                retx;         /* re-sends of this wait */
		uint32_t                rejected;     /* receipts naming no outstanding
											   * attempt of this wait, or from
											   * a node that is not its master,
											   * or later than the allowance */
		/* The outstanding attempts (req_id is the per-attempt nonce the
		 * master echoes) with their issue times, recorded BEFORE the send. */
		struct {
			uint32_t            req_id;
			uint64_t            sent_ms;
		} attempt[MXFS_DLM_ACQ_ATTEMPTS];
		uint8_t                 attempt_next;
		uint32_t                first_req;    /* the first of them all: a grant that
											   * answers an older request is not
											   * this wait's */
		/* Its caller asked not to queue and gave up with no answer: the
		 * record stays only to adopt a late grant for the next try, and no
		 * wait goes on under it.  The idle scan retires it as abandoned,
		 * never as a live wait lost; a later try that finds it starts a new
		 * age. */
		uint8_t                 gave_up;
		/*
		 * A GRANT THIS WAIT SOLICITED THAT ARRIVED BETWEEN TWO OF ITS
		 * ATTEMPTS.  The requester registers a pending entry only for the
		 * one second each attempt waits; between attempts — the 50 ms
		 * between descents, and the classifier's backoff of up to five
		 * seconds between restarts — there is none, and a grant landing
		 * then used to be read as unsolicited: the mirror was unwound, a
		 * release bounced it back, the master retired the grant and
		 * promoted the next waiter, and this wait's next re-send queued
		 * again at the BACK.  The wait solicited that grant; the pending
		 * entry is only the attempt's accounting.  So the grant is kept
		 * here, with the mirror it already installed in the local table,
		 * and the wait's next attempt claims it without sending.  A wait
		 * that never comes back for it — retired idle, ended by anything
		 * other than the claim — releases it exactly as the bounce did.
		 */
		struct mxfs_dlm_acq_grant grant;
	} acq[MXFS_DLM_ACQ_SLOTS];
	int                     acq_high;     /* slots in use end below this one */
	uint64_t                acq_ended[MXFS_DLM_ACQ_ENDED];
	uint32_t                acq_ended_next;
	/*
	 * Its own lock, and always the innermost one.  table_rwlock is a sleeping
	 * lock and the LOCAL-master queue path holds it while it needs an
	 * acquisition stamp, so this table cannot be protected by table_rwlock
	 * without an ordering hazard.  Nothing under this lock sleeps.
	 */
	mxfs_spinlock_t         *acq_lock;
	uint64_t                acq_seq_next;
	/*
	 * The request floor of each recent orphan NAK, under acq_lock
	 * (dlm_acq_nak_floor, dlm_nak_refuses_grant): a grant of `res` that
	 * answers an attempt sent before the NAK (its req_id below `req_floor`)
	 * belongs to an acquisition the NAK ended and that the master may retire
	 * on the NAK's arrival, so no wait of this node takes it.
	 */
	struct {
		struct mxfs_resource_id res;
		uint32_t        req_floor;
		bool            used;
	} nak_floor[MXFS_DLM_NAK_FLOORS];
	uint32_t                nak_floor_next;
	uint64_t                nak_grants_refused;
	uint64_t                acq_minted;    /* logical acquisitions started */
	uint64_t                acq_retired;   /* ... ended */
	uint64_t                acq_retx_kept; /* re-sends the master absorbed */
	uint64_t                acq_requeued;  /* re-sends that replaced an entry */
	uint64_t                acq_bast_refire; /* re-fires under the interval */
	/*
	 * The three ways this table can lose a live wait's history, each counted
	 * separately so the question "does it, here, under a real workload?" has
	 * an answer instead of an argument.  All three degrade to the behaviour
	 * that predates the table: a fresh name, no backdated queue time, and a
	 * notification fired.  None of them can hang or corrupt; they can only
	 * stop the fix from helping.
	 */
	uint64_t                acq_key_collide; /* record reused by a 2nd task */
	uint64_t                acq_evict_live;  /* in-use record evicted, full */
	uint64_t                acq_idle_live;   /* in-use record retired as idle */
	uint64_t                acq_gave_up;     /* no-queue tries given up unanswered */
	uint64_t                acq_gave_up_retired; /* their records retired idle */
	/* Grants that arrived between two attempts of a live wait. */
	uint64_t                acq_grant_adopted;  /* kept for the wait */
	uint64_t                acq_grant_claimed;  /* taken by its next attempt */
	uint64_t                acq_grant_vanished; /* mirror gone before the claim */
	uint64_t                acq_grant_released; /* no claimant; handed back */
	uint64_t                acq_grant_bounced;  /* no wait at all; bounced */
	uint64_t                grant_below_want;   /* a grant below a wait's mode left it pending */
	uint64_t                deny_not_asked;     /* a would-block deny left a blocking wait pending */
	uint64_t                ledger_deny_waits;  /* ledger-error denies from a master, waited
						     * out as unanswered instead of failed */
	uint64_t                unlock_fallback_inflight_skips; /* a release with no granted
							     * entry left a PENDING_* transition alone */
	/* dlm_wire_release_all in progress: a master whose release send failed
	 * after its retries is not sent the rest (they are left to its departure
	 * purge, as an unacked release is).  One departed peer otherwise cost
	 * 200 ms per grant: 62 s of unmount for ~310 grants (8/net/mesh/mpath). */
	bool                    relall_active;
	int                     relall_unreachable_n;
	mxfs_node_id_t          relall_unreachable[8];
	uint64_t                relall_unreachable_skips;
	uint64_t                relall_send_fail;   /* release sends that failed after retries */
	/* the volume of the resources this context grants EX on, learned at its
	 * first dg_grant_ex: the double-grant shadow is one table for every
	 * mount on the host, and a dead owner's entries are released in it for
	 * this mount's volume only */
	mxfs_volume_id_t        dg_volume;
	bool                    dg_volume_set;
	/*
	 * rblk_shadow_read (dlm.c): the resources a grant may still be writing
	 * under, read from the ledger for the blocked dead masters the set covers,
	 * and the count of shadow grants made under it.  rblk_drop_gen moves at
	 * every drop, so an install built from coverage read before a drop is
	 * refused.  All three under table_rwlock.
	 */
	struct dlm_rblk_wset    *rblk_wset;
	uint32_t                rblk_drop_gen;
	uint32_t                rblk_shadow_n;
	/*
	 * rblk_route_pin (dlm.c): the routing pin of the members whose recovery
	 * is blocked, and the pins it replaced, kept until teardown because a
	 * router that read one may still be using it.  A pin is never changed in
	 * place; the pointer is swapped under active_nodes.lock and read under it.
	 */
	struct dlm_rblk_pin     *rblk_pin;
	struct dlm_rblk_pin     *rblk_pin_retired;
};

/* page_state */
#define DLM_PS_UNKNOWN   0   /* not examined under this generation */
#define DLM_PS_MINE      1   /* ACTIVE(self): decisions allowed */
#define DLM_PS_FROZEN    2   /* handed off / not ours: no decisions */
#define DLM_PS_WANTED    3   /* the view names us owner; handoff pending */

/* ─── Per-mount lifecycle ─── */

struct mxfs_dlm_ctx *mxfs_dlm_create(mxfs_node_id_t local_node);
void mxfs_dlm_destroy(struct mxfs_dlm_ctx *ctx);
/* dump the P-LKT lock-table event ring (0 = every inode) */
void mxfs_dlm_lkt_dump(uint64_t want_ino);

/* ─── Lock operations (called from cache on miss) ─── */

int mxfs_dlm_lock(struct mxfs_dlm_ctx *ctx,
		  const struct mxfs_resource_id *resource,
		  uint8_t mode, uint32_t flags,
		  uint8_t *granted_mode);

/* retry-budget variant — see dlm.c.  Lets the xfs inode-acquire slow
 * path poll in short windows so it can re-yield cached basted AGs DURING the
 * acquire (breaks the inode<->AG ABBA deadlock). */
int mxfs_dlm_lock_retries(struct mxfs_dlm_ctx *ctx,
		  const struct mxfs_resource_id *resource,
		  uint8_t mode, uint32_t flags,
		  uint8_t *granted_mode, int max_retries);

/* a queued acquire that ends at an absolute mxfs_pal_time_ms deadline and
 * takes its request back from the master when it ends without a grant */
int mxfs_dlm_lock_until(struct mxfs_dlm_ctx *ctx,
			const struct mxfs_resource_id *resource,
			uint8_t mode, uint32_t flags,
			uint8_t *granted_mode, uint64_t deadline_ms);

/* a no-queue acquire that names the master, if any, that left it unanswered
 * (see dlm.c) */
int mxfs_dlm_lock_noqueue(struct mxfs_dlm_ctx *ctx,
			  const struct mxfs_resource_id *resource,
			  uint8_t mode, uint32_t flags,
			  uint8_t *granted_mode,
			  mxfs_node_id_t *unanswered_master);

/* 0.74.0: locally-mastered resource granted to a dead node whose recovery is
 * RECOVERY_BLOCKED (see recovery_blocked_cb), or (0.75.21) a resource
 * mastered by such a node.  1 = yes, fail the operation now; 0 = no. */
int mxfs_dlm_resource_held_by_blocked(struct mxfs_dlm_ctx *ctx,
				      const struct mxfs_resource_id *resource);

/* 0.75.28: after an acquire timed out — is the party it waits on live?  1 when
 * the resource's remote master is a live member (node_live_cb), or, for a
 * locally mastered resource, when it has at least one GRANTED holder and every
 * remote holder is a live member.  0 when there is nothing live to wait for:
 * no holder at all, a dead/blocked/refused holder or master, or no oracle. */
int mxfs_dlm_resource_wait_is_live(struct mxfs_dlm_ctx *ctx,
				   const struct mxfs_resource_id *resource);

/* After an acquire timed out and wait_is_live said no — is the party it waits
 * on a node declared dead whose recovery has not run (its grants frozen until
 * its slice is replayed)?  1 when a remote master that is not live is one
 * (`frozen` says so), or when a locally mastered resource's holders that are
 * not live are all such nodes and there is at least one.  `frozen` may sleep;
 * it is called with no engine lock held. */
int mxfs_dlm_resource_wait_on_frozen(struct mxfs_dlm_ctx *ctx,
				     const struct mxfs_resource_id *resource,
				     int (*frozen)(void *data, mxfs_node_id_t node),
				     void *data);

/* Record a master's MXFS_MSG_LOCK_QUEUED receipt for its resource. */
void mxfs_dlm_process_queued_ack(struct mxfs_dlm_ctx *ctx,
				 mxfs_node_id_t sender,
				 const struct mxfs_dlm_lock_resp *resp);

/* Has the party this acquire waits on given first-hand evidence that it HAS
 * the request?  1 for a locally mastered resource, whose holder table is read
 * directly; for a remote master, 1 only while a queue receipt newer than
 * stale_ms stands.  0 means the wait rests on membership alone — the master
 * is a live member and has answered this resource with nothing at all. */
int mxfs_dlm_resource_wait_is_receipted(struct mxfs_dlm_ctx *ctx,
					const struct mxfs_resource_id *resource,
					uint64_t stale_ms);

/*
 * A snapshot of one degraded acquisition (see the acq[] comment): a wait on
 * a remote master that has gone unanswered past acq_degrade_ms.  The struct
 * lives in include/mxfs/mxfs_dlm.h so the xfs overlay's debugfs reader can
 * see it.  Iterate with prev = -1 first; returns the next in-use degraded
 * slot (> prev) with *out filled, or -1 when exhausted.  Times are
 * mxfs_pal_time_ms() stamps.
 */
int mxfs_dlm_acq_degraded_iter(struct mxfs_dlm_ctx *ctx, int prev,
			       struct mxfs_dlm_acq_state *out);
/* How long a remote wait's re-sends may go unanswered before it is degraded;
 * 0 disables the state.  Module parameter acq_degrade_ms. */
extern unsigned int mxfs_dlm_acq_degrade_ms;
/* How old a master's queue receipt may be and still count as evidence that it
 * has an acquire's request (ms): the window of
 * mxfs_dlm_resource_wait_is_receipted as the XFS classifier and the engine's
 * early leave of a fallible wait both ask it.  Module parameter
 * acq_receipt_stale_ms. */
extern unsigned int mxfs_acq_receipt_stale_ms;

int mxfs_dlm_unlock(struct mxfs_dlm_ctx *ctx,
		    const struct mxfs_resource_id *resource);

/* FIX-20b: mirror-bypassing unconditional (gen=0) LOCK_RELEASE to the
 * remote master — phantom-grant reconcile only (see dlm.c). */
int mxfs_dlm_send_unconditional_release(struct mxfs_dlm_ctx *ctx,
					const struct mxfs_resource_id *resource);

/*  guarded orphan-grant NAK — sends the FIX-20b
 * unconditional release ONLY if the local table holds no entry of ANY state
 * for the resource (in-flight acquires block it).  -EBUSY = held locally,
 * nothing sent.  Heals master-side zombie grants left by the
 * membership-change table purge (see dlm.c). */
int mxfs_dlm_release_orphan_if_unheld(struct mxfs_dlm_ctx *ctx,
				      const struct mxfs_resource_id *resource);

/*
 * 0.90.22: the lock layer's own answer to a blocking notification for a grant
 * this node does not hold.  A master that imported a shared-holder bit a
 * departed incarnation left on the platter names the slot's present tenant
 * as its owner and notifies it; the tenant holds nothing, and what it holds
 * is exactly what its own table records (its entries survive every
 * membership change), so the answer needs no knowledge the filesystem has.
 * Measured on 4/tcp before this existed: a tenant still mounting parked the
 * notification and three mounts were refused after 70 s (v22a_inj6), and
 * mounted tenants left two such bits standing on a directory while three
 * create bursts were killed at 30 s (v22b_lap2).
 *
 * Sends a release carrying MXFS_DLM_GEN_UNHELD to `master` when this node has
 * no entry of any state and no request in flight for the resource.  That
 * generation is one no grant ever carries: the master applies the release to
 * an entry it never granted or re-affirmed (generation 0: a ledger import)
 * and drops it as stale against any grant it made, so an answer that crosses
 * a request of ours on the wire cannot take away what that request was given.
 * Returns 0 = answered, -EBUSY = this node holds or is asking for the
 * resource (the notification is the filesystem's to act on), or an error.
 */
#define MXFS_DLM_GEN_UNHELD     0xFFFFFFFFu
int mxfs_dlm_answer_unheld(struct mxfs_dlm_ctx *ctx,
			   const struct mxfs_resource_id *resource,
			   mxfs_node_id_t master);

/* Gen-aware release: releases ONLY the tenure whose
 * grant_gen == expected_gen.  Returns -ESTALE (touching nothing) if a
 * same-owner GRANTED entry with a different gen owns the resource — i.e. a
 * re-acquire completed during the caller's async release window.
 * expected_gen=0 = unconditional (legacy behavior). */
int mxfs_dlm_unlock_gen(struct mxfs_dlm_ctx *ctx,
			const struct mxfs_resource_id *resource,
			uint32_t expected_gen);
/*
 * 0.89.0 (D-0977): the gen-aware release carrying the releaser's open-holder
 * mark change (MXFS_TAUTH_OPEN_*).  The op rides the LOCK_RELEASE to the
 * master and every re-send of it, and the master applies it inside the
 * ledger transition that retires the grant; mxfs_dlm_unlock_gen is this with
 * MXFS_TAUTH_OPEN_NONE.
 */
int mxfs_dlm_unlock_open(struct mxfs_dlm_ctx *ctx,
			 const struct mxfs_resource_id *resource,
			 uint32_t expected_gen, int open_op);
/*
 * dl_reclaim_page_batch: a reclaim walk's releases, staged and committed one
 * ledger page at a time (dlm.c has the rules).  begin returns NULL when the
 * switch is off, on a mount with no ledger, or when the batch cannot be
 * allocated; every call takes NULL as "the single way".  unlock_batched
 * releases this node's granted tenure of the resource (open_op as
 * mxfs_dlm_unlock_open's): 0 when staged, else the single release's answer.
 * flush commits what is staged (why: the cause the instrument counts); end
 * flushes and frees.  Callers hold no DLM lock.
 */
struct mxfs_dlm_relbatch;
#define MXFS_DLM_RCB_FLUSH_GANG		0	/* a gang (or the walk) ended */
#define MXFS_DLM_RCB_FLUSH_SLEEP	1	/* before a step that can sleep */
#define MXFS_DLM_RCB_FLUSH_SINGLE	2	/* before a release made the single way */
#define MXFS_DLM_RCB_FLUSH_FULL		3	/* the batch is full */
struct mxfs_dlm_relbatch *mxfs_dlm_relbatch_begin(struct mxfs_dlm_ctx *ctx);
int mxfs_dlm_unlock_batched(struct mxfs_dlm_ctx *ctx, struct mxfs_dlm_relbatch *rb,
			    const struct mxfs_resource_id *resource, int open_op);
void mxfs_dlm_relbatch_flush(struct mxfs_dlm_ctx *ctx, struct mxfs_dlm_relbatch *rb, int why);
void mxfs_dlm_relbatch_end(struct mxfs_dlm_ctx *ctx, struct mxfs_dlm_relbatch *rb);
/*
 * 0.89.0 (D-0977): the open-holder mask snapshot the master stamped on the
 * EXCLUSIVE grant this node holds for `resource`.  0 + *oh_out when such a
 * grant is held and carries a snapshot; -EIO when no exclusive grant is held
 * (the caller must not free: it does not hold the authority the snapshot
 * belongs to).  The snapshot is authoritative for the grant's lifetime and
 * only ever too conservative (see struct mxfs_dlm_lock_resp).
 */
int mxfs_dlm_open_holders(struct mxfs_dlm_ctx *ctx,
			  const struct mxfs_resource_id *resource,
			  uint64_t *oh_out);
/* D-0966: adopt-and-release a GRANTED entry of ours that has no generation
 * (an imported ledger record nobody adopted); -ENOENT if there is none. */
int mxfs_dlm_unlock_genless(struct mxfs_dlm_ctx *ctx,
			    const struct mxfs_resource_id *resource);
/* a release whose caller found no tenure of ours to anchor it to: releases a
 * generation-less grant or an abandoned request of ours, never a grant that
 * carries a generation (-ESTALE: a fresh acquire minted it after the caller
 * looked). */
int mxfs_dlm_unlock_unanchored(struct mxfs_dlm_ctx *ctx,
			       const struct mxfs_resource_id *resource);

int mxfs_dlm_lock_convert(struct mxfs_dlm_ctx *ctx,
			  const struct mxfs_resource_id *resource,
			  mxfs_node_id_t owner, uint8_t new_mode);

void mxfs_dlm_release_all(struct mxfs_dlm_ctx *ctx);
void mxfs_dlm_withdraw_release_all(struct mxfs_dlm_ctx *ctx);
/* dl_depart_route_around: a clean departure's announcement to its peers, made
 * just before its release of its grants; the number of peers told (0: switch
 * off, the last node, or a departure that is not clean).  since_shutdown_ms:
 * how long its requests have been dropped unannounced, for the log line. */
int mxfs_dlm_depart_announce(struct mxfs_dlm_ctx *ctx, uint64_t since_shutdown_ms);
/* One P-RREL-TEARDOWN-COST line: what peers' releases cost this node's request
 * workers once its teardown had begun (nothing when none arrived then). */
void mxfs_dlm_log_teardown_costs(struct mxfs_dlm_ctx *ctx);
/* After mxfs_dlm_release_all: true when the acknowledgement barrier
 * (dl_relall_ack_barrier) ended with releases unacknowledged and
 * dl_relall_barrier_expiry_unclean says such a departure is not clean. */
bool mxfs_dlm_relall_unclean(struct mxfs_dlm_ctx *ctx);
/* The ledger page a resource's record lives on (its master's unit). */
/* Is the resource's ledger page at this node, or still on its way?  (No ledger: here.) */
bool mxfs_dlm_resource_page_here(struct mxfs_dlm_ctx *ctx,
				 const struct mxfs_resource_id *resource);

uint32_t mxfs_dlm_resource_page(struct mxfs_dlm_ctx *ctx,
				const struct mxfs_resource_id *resource);
/* dl_rrel_batch: `n` releases from `sender`, all of one ledger page, in their
 * arrival order.  The eligible ones (see the definition) are applied as one
 * ledger transition and acknowledged after it; every other one is served by
 * mxfs_dlm_process_remote_release afterwards, in order.  Returns how many the
 * batch applied. */
int mxfs_dlm_process_remote_release_batch(struct mxfs_dlm_ctx *ctx, mxfs_node_id_t sender,
					  const struct mxfs_dlm_lock_release *rels, int n);
/* dl_rrel_batch_pages: a run may span ledger pages (see the definition) */
extern int mxfs_dl_rrel_batch_pages;
/* dl_depart_route_around: the members whose clean-departure announcement this
 * node received and which are still in the view, at most `max` of them copied
 * to `out`; returns how many (0 whenever the switch is off).  For the mount
 * layer's bootstrap election (dl_depart_bootstrap_skip, dlm/v5_mount.c). */
int mxfs_dlm_departing_nodes(struct mxfs_dlm_ctx *ctx, mxfs_node_id_t *out, int max);
bool mxfs_dlm_node_is_departing(struct mxfs_dlm_ctx *ctx, mxfs_node_id_t node);
/* whether a departing hand-off from `node` could still record a departure that
 * changes a page's owner here: `node` is in the view and not yet recorded */
bool mxfs_dlm_departure_mark_open(struct mxfs_dlm_ctx *ctx, mxfs_node_id_t node);
/* whether some peer in the view has not announced its clean departure (a survivor) */
bool mxfs_dlm_peer_staying(struct mxfs_dlm_ctx *ctx);
/* dl_relall_expiry_survivor_only (defined in dlm/dlm.c): a release barrier that
 * ended with releases unapplied makes the departure unclean only while a peer
 * stays; read by the departure verdict in dlm/v5_mount.c and by the barrier */
extern int mxfs_dl_relall_expiry_survivor_only;
/* put_super's entry: this mount is leaving, though its teardown is still many
 * store commits away.  From here a bulk pass over a departed authority's pages
 * starts no further page while no peer is staying (dl_umount_takeover_stop,
 * dlm/dlm.c); a page a request needs is still taken over on demand. */
void mxfs_dlm_unmount_begun(struct mxfs_dlm_ctx *ctx);

/* ─── Node failure ─── */

int mxfs_dlm_purge_node(struct mxfs_dlm_ctx *ctx, mxfs_node_id_t node);

/*
 * Purge stale lock entries for a specific resource.
 *
 * Removes all lock table entries for the given resource that are owned
 * by nodes other than the local node. Called from inode_cache.c when
 * a DLM lock request times out — the timeout indicates a stale remote
 * holder (from a defunct master) that will never release via BAST.
 *
 * After purging, promotes any waiters that become unblocked.
 * Returns the number of stale entries removed.
 */
int mxfs_dlm_purge_stale_for_resource(struct mxfs_dlm_ctx *ctx,
				       const struct mxfs_resource_id *resource);

/* ─── Distributed mastering ─── */

mxfs_node_id_t mxfs_dlm_resource_master(struct mxfs_dlm_ctx *ctx,
					const struct mxfs_resource_id *resource);
bool mxfs_dlm_is_resource_master(struct mxfs_dlm_ctx *ctx,
				 const struct mxfs_resource_id *resource);
/* v0.11.78 (D7): view-signature convergence proof plumbing.
 * get_view_sig is the lease-TX provider (returns my hash, fills count);
 * report_peer_view is fed by the lease RX path with a peer's signature. */
uint64_t mxfs_dlm_get_view_sig(struct mxfs_dlm_ctx *ctx, uint32_t *count);
void mxfs_dlm_report_peer_view(struct mxfs_dlm_ctx *ctx,
			       mxfs_node_id_t node,
			       uint32_t count, uint64_t hash, bool withdrawn);

int mxfs_dlm_update_active_nodes(struct mxfs_dlm_ctx *ctx,
				 const mxfs_node_id_t *nodes, int count);
bool mxfs_dlm_is_single_node(struct mxfs_dlm_ctx *ctx);
/* has any view installed in this context named two or more members? */
bool mxfs_dlm_view_was_multi(struct mxfs_dlm_ctx *ctx);
bool mxfs_dlm_node_in_view(struct mxfs_dlm_ctx *ctx, mxfs_node_id_t node);
/* Has a recovery purged this node id (one incarnation)?  Nothing it sent
 * before its death may be decided after that purge. */
bool mxfs_dlm_owner_purged(struct mxfs_dlm_ctx *ctx, mxfs_node_id_t node);
/* sess-tcp: highest mode THIS node holds for `resource` in its local mirror
 * (GRANTED/CONVERTING entry owned by local_node), or MXFS_LOCK_NL if none.
 * Used to detect a phantom-EX on the TCP transport. */
uint8_t mxfs_dlm_held_mode(struct mxfs_dlm_ctx *ctx,
			   const struct mxfs_resource_id *resource);
/* diagnostic: table entries on a ledger page still between
 * decision and finalize (PENDING_DURABLE / PENDING_RELEASE) — what a
 * handoff freeze waits on. */
int mxfs_dlm_page_pending_count(struct mxfs_dlm_ctx *ctx, uint32_t page);
/*  atomic-context-safe form of the above.  The
 * table_rwlock is a SLEEPING lock (struct rw_semaphore) in the kernel PAL,
 * so mxfs_dlm_held_mode MUST NOT be called with a spinlock held.  This
 * variant uses the trylock and reports -EWOULDBLOCK instead of scheduling.
 * Callers must treat -EWOULDBLOCK as "cannot tell", never as "not held". */
int mxfs_dlm_held_mode_nb(struct mxfs_dlm_ctx *ctx,
			  const struct mxfs_resource_id *resource,
			  uint8_t *out_mode);
/* 1 = every entry of ours is GRANTED, 0 = none, -EBUSY = one is in flight,
 * -EWOULDBLOCK = table busy.  Never schedules. */
int mxfs_dlm_settled_grant_nb(struct mxfs_dlm_ctx *ctx,
			      const struct mxfs_resource_id *resource);
/* per-grant generation token THIS node holds for `resource` (highest-mode
 * GRANTED/CONVERTING entry owned by local_node), 0 if none.  Reliable
 * lock-changed-hands signal for the dir-EX fast-path staleness check. */
uint8_t mxfs_dlm_granted_mode(struct mxfs_dlm_ctx *ctx,
			      const struct mxfs_resource_id *resource);
/* diagnostic: the state of THIS node's most advanced entry for `resource`
 * in any state (GRANTED, CONVERTING, PENDING_DURABLE, PENDING_RELEASE,
 * WAITING, BLOCKED, in that order), with its mode and generation;
 * MXFS_LSTATE_UNLOCKED when it has none. */
uint8_t mxfs_dlm_own_entry(struct mxfs_dlm_ctx *ctx,
			   const struct mxfs_resource_id *resource,
			   uint8_t *mode_out, uint32_t *gen_out);
uint32_t mxfs_dlm_grant_gen(struct mxfs_dlm_ctx *ctx,
			    const struct mxfs_resource_id *resource);
/* durable grant id + lineage of our held grant (false = none). */
bool mxfs_dlm_grant_id(struct mxfs_dlm_ctx *ctx,
		       const struct mxfs_resource_id *resource,
		       uint64_t *auth_epoch, uint64_t *grant_seq,
		       uint64_t *lineage);
bool mxfs_dlm_ex_grant_id(struct mxfs_dlm_ctx *ctx,
			  const struct mxfs_resource_id *resource,
			  uint64_t *auth_epoch, uint64_t *grant_seq);

/* did THIS node's currently-held EX grant for `resource` arrive as a
 * cross-node handoff (a DIFFERENT node held EX since we last did)?  Returns the
 * handoff bool; *gen_out (if non-NULL) gets the grant_gen of that held grant so
 * the caller can consume the handoff exactly once per grant episode.  Reliable
 * acked-protocol signal computed by the master from dg_shadow.last_owner — the
 * replacement for the lossy DIR_MODIFY evict-ring (i_dlm_dir_gen). */
bool mxfs_dlm_grant_was_handoff(struct mxfs_dlm_ctx *ctx,
				const struct mxfs_resource_id *resource,
				uint32_t *gen_out);

/* (design review): return the MONOTONIC cross-node handoff epoch the master
 * stamped on our currently-held grant for `resource` (0 if not held / no DLM).
 * Level-triggered replacement for the one-shot handoff bool: the XFS layer keeps
 * a per-inode valid_epoch and refreshes its cached dir base whenever this
 * returned epoch exceeds it. */
uint32_t mxfs_dlm_grant_dir_epoch(struct mxfs_dlm_ctx *ctx,
				  const struct mxfs_resource_id *resource);

/*
 * Read-only grants on a blocked dead master's resources (dlm.c,
 * rblk_shadow_read).  install: the INODE resources a grant may still be
 * writing under (writers[n]), read from the ledger after every dead master in
 * covered[] was blocked with its exclusion verified; it replaces any earlier
 * set, and -EAGAIN means a drop ran since drop_gen was read
 * (mxfs_dlm_rblk_drop_gen), so the coverage the caller computed may be stale.
 * drop: stop covering `node` (0 = every node) and ask the file layer to give
 * back each shadow grant made for it.  covered: copy the covered masters into
 * out[max] and return how many.  is_rblk_shadow: is THIS node's grant on
 * `resource` such a grant (a cached image under it is of unknown age).
 */
extern int mxfs_rblk_shadow_read;      /* the switch; 0 = refused as before */
int      mxfs_dlm_rblk_wset_install(struct mxfs_dlm_ctx *ctx, uint32_t drop_gen,
				    const mxfs_node_id_t *covered, int ncovered,
				    const struct mxfs_resource_id *writers,
				    uint32_t n);
void     mxfs_dlm_rblk_wset_drop(struct mxfs_dlm_ctx *ctx, mxfs_node_id_t node,
				 const char *why);
uint32_t mxfs_dlm_rblk_drop_gen(struct mxfs_dlm_ctx *ctx);
int      mxfs_dlm_rblk_covered(struct mxfs_dlm_ctx *ctx, mxfs_node_id_t *out,
			       int max);
bool     mxfs_dlm_grant_is_rblk_shadow(struct mxfs_dlm_ctx *ctx,
				       const struct mxfs_resource_id *resource);

/*
 * The routing pin of a member whose recovery is blocked (dlm.c,
 * rblk_route_pin).  scan: read the ledger for the pages whose header names
 * `node` (its authority, or the target of a PREPARED image) and pin them to it
 * in the routing; 0 = pinned, <0 = the ledger could not be read whole (no pin;
 * the caller reads again later).  drop: unpin `node` (0 = every node).
 * pinned: copy the pinned members into out[max] and return how many.
 */
extern int mxfs_rblk_route_pin;        /* the switch; 0 = the view alone routes */
int      mxfs_dlm_rblk_pin_scan(struct mxfs_dlm_ctx *ctx, mxfs_node_id_t node);
void     mxfs_dlm_rblk_pin_drop(struct mxfs_dlm_ctx *ctx, mxfs_node_id_t node,
				const char *why);
int      mxfs_dlm_rblk_pinned(struct mxfs_dlm_ctx *ctx, mxfs_node_id_t *out,
			      int max);

/* ─── Epoch ─── */

mxfs_epoch_t mxfs_dlm_advance_epoch(struct mxfs_dlm_ctx *ctx);
mxfs_epoch_t mxfs_dlm_get_epoch(struct mxfs_dlm_ctx *ctx);

/* ─── Remote request processing (called by peer recv path) ─── */

/* the requester's ledger identity + request id ride with the
 * request; the grant id + lineage ride with the grant; the release carries
 * everything the ledger validates.  Passed as the wire structs. */
int mxfs_dlm_process_remote_request(struct mxfs_dlm_ctx *ctx,
				    mxfs_node_id_t sender,
				    const struct mxfs_dlm_lock_req *req);

int mxfs_dlm_process_remote_grant(struct mxfs_dlm_ctx *ctx,
				  const struct mxfs_dlm_lock_resp *resp);

/* Abandon this node's live wait on a resource: tell the master (LOCK_CANCEL,
 * retried until acknowledged), retire the acquisition record, and release
 * any grant that had been kept for it.  The caller has already decided to
 * fail its operation and installs nothing. */
void mxfs_dlm_acq_abandon(struct mxfs_dlm_ctx *ctx,
			  const struct mxfs_resource_id *resource,
			  uint8_t mode);
int mxfs_dlm_process_cancel(struct mxfs_dlm_ctx *ctx, mxfs_node_id_t sender,
			    const struct mxfs_dlm_lock_cancel *msg);
void mxfs_dlm_process_cancel_ack(struct mxfs_dlm_ctx *ctx,
				 const struct mxfs_dlm_cancel_ack *ack);
int mxfs_dlm_process_remote_release(struct mxfs_dlm_ctx *ctx,
				    mxfs_node_id_t sender,
				    const struct mxfs_dlm_lock_release *rel);

int mxfs_dlm_process_release_ack(struct mxfs_dlm_ctx *ctx,
				 const struct mxfs_dlm_release_ack *ack);

/* ─── durable authority ledger (tcp-authority-ledger step 3) ─── */

/* Activation barrier: the mount layer attaches the opened ledger with this
 * mount's ledger identity BEFORE the first grant.  On a TCP mount with
 * ledger_required set, grants are refused until this runs. */
/* routing geometry without (or before) an attached ledger. */
void mxfs_dlm_set_ledger_geometry(struct mxfs_dlm_ctx *ctx, uint32_t npages,
				  uint64_t hash_seed, uint16_t hash_version);
void mxfs_dlm_attach_ledger(struct mxfs_dlm_ctx *ctx,
			    struct mxfs_tauth_ledger *ledger,
			    uint64_t local_inc, uint16_t local_slot);

/* Recovery purge (the ONLY event that retires a ledger-backed blocker):
 * clears every record of `node` (exclusive) / `slot` (shared, -1 = none)
 * on the pages this node masters, and drops the matching imported table
 * entries.  Call after the victim is proven fenced and its slice replayed,
 * or after a clean departure.  Returns records cleared or -errno. */
int mxfs_dlm_ledger_purge_owner(struct mxfs_dlm_ctx *ctx, mxfs_node_id_t node,
				int slot);

/*
 * 0.90.64: release the records of our own slot's predecessor {node, inc}
 * that the page import kept while slot_retained_cb named it, once it no
 * longer does (the bootstrap term that kept them is complete).  It is the
 * release a page import makes of our slot's residue, deferred: `node` is
 * remembered as purged first, so no import from then on keeps a record of
 * it; every imported shared holder on our slot under `node` becomes our
 * residue and is released through the local-master unlock (or is dropped
 * when a grant of our own covers the same bit), and the exclusive records
 * are purged by that node id.  Caller holds NO locks.  Returns the number
 * of shared holders released, or -errno.
 */
int mxfs_dlm_ledger_release_retained_slot(struct mxfs_dlm_ctx *ctx,
					  mxfs_node_id_t node, uint64_t inc);

/*
 * 0.75.30: the SELECTIVE recovery purge for a terminally refused victim
 * (refused_owner_cb must name it).  Retires, on the pages this node
 * masters, only the records of `node`/`slot` whose resource the callback
 * classifies as provably outside the victim's quarantined domain, and drops
 * the matching table entries (imported blockers and live grants alike),
 * re-evaluating their waiters through the ledger.  The owner is NOT marked
 * purged and its remaining records import as frozen blockers wherever they
 * are met.  Returns records cleared or -errno (a partial walk is reported,
 * never re-driven: the re-drive path is the unconditional purge).
 */
int mxfs_dlm_ledger_purge_owner_selective(struct mxfs_dlm_ctx *ctx,
					  mxfs_node_id_t node, int slot);
int mxfs_dlm_purge_node_selective(struct mxfs_dlm_ctx *ctx, mxfs_node_id_t node);

/*
 * Seal a fenced owner's authority before its fence-time manifest is
 * collected from the ledger (TCP replay authority; the CAW transport needs
 * no seal because a fenced victim can no longer CAS its own slots).  From
 * this call on, a release naming {node, inc} is refused (the releaser is
 * dead; its records stay as blockers until the recovery purge), and the
 * call returns only once no release of that owner is still committing, so
 * the platter image the collector reads is the image the replay gate will
 * re-check.  Idempotent.  0, or -EBUSY when an in-flight release of the
 * owner did not settle within the bound (the caller retries the snapshot).
 * With rblk_seal_giveback (default), this node's read-only grants made for the
 * owner are given back first, and -EBUSY also when one is still in the table
 * at the bound.
 */
int mxfs_dlm_seal_owner(struct mxfs_dlm_ctx *ctx, mxfs_node_id_t node,
			uint64_t inc);

/* TEST ONLY (v5_mount.c dbg_rblk_seal_probe_ms): undo a probe's local seal of
 * a dead, blocked owner, so the lap that probed it can go on */
void mxfs_dlm_dbg_unseal_owner(struct mxfs_dlm_ctx *ctx, mxfs_node_id_t node);
extern int mxfs_rblk_seal_giveback;	/* dlm.c: see mxfs_dlm_seal_owner */

/*
 * The seal cut on every authority, not just this one: seal {node, inc}
 * here, then ask every other live member to seal it (MXFS_MSG_OWNER_SEAL)
 * and wait until each has answered that it has.  On TCP each ledger page is
 * committed by its own master, so a victim still on the network can release
 * through any of them; only when all have sealed is the platter image the
 * collector reads the image the replay gate will re-check.  0; -EBUSY when a
 * member's seal did not settle; -EAGAIN when a member did not answer within
 * the bound or could not be sent to.  On error the caller retries the
 * snapshot, as for mxfs_dlm_seal_owner.
 */
int mxfs_dlm_seal_barrier(struct mxfs_dlm_ctx *ctx, mxfs_node_id_t node,
			  uint64_t inc);
/* Inbound MXFS_MSG_OWNER_SEAL (may sleep: the seal drains) and its ack. */
void mxfs_dlm_process_owner_seal(struct mxfs_dlm_ctx *ctx, mxfs_node_id_t sender,
				 const struct mxfs_dlm_owner_seal *msg);
void mxfs_dlm_process_owner_seal_ack(struct mxfs_dlm_ctx *ctx, mxfs_node_id_t sender,
				     const struct mxfs_dlm_owner_seal *msg);
/* Outbound MXFS_MSG_RECOV_HINT to every live member but this node and the
 * victim, after a recovery milestone is durable; scheduling only.  Returns
 * the number of members it was sent to. */
int mxfs_dlm_send_recov_hint(struct mxfs_dlm_ctx *ctx, uint32_t slot,
			     mxfs_node_id_t victim, uint64_t inc, uint32_t phase);

/* ─── ordered page handoff (tcp-authority-ledger step 4) ─── */

/* Inbound MXFS_MSG_PAGE_HANDOFF (any kind). */
int  mxfs_dlm_process_page_handoff(struct mxfs_dlm_ctx *ctx, mxfs_node_id_t sender,
				   const struct mxfs_dlm_page_handoff *msg);

/* Periodic driver (call with mxfs_dlm_release_retry_tick): the eager
 * prepare of pages that moved away at the last view change, FREEZE_REQ
 * retries for pages this node wants, retargeting of PREPAREDs whose target
 * was recovery-purged.  Does ledger I/O; never holds the table lock across
 * it. */
void mxfs_dlm_handoff_tick(struct mxfs_dlm_ctx *ctx);

/* Prepares (owns + imports) each ledger page an AG lock's no-queue request
 * met not ready, on the caller's thread, which must hold no filesystem lock:
 * the no-queue request itself does no ledger I/O.  Call it with the hand-off
 * tick. */
void mxfs_dlm_prepare_wanted(struct mxfs_dlm_ctx *ctx);

/* The certified successor's takeover of a departed authority's pages
 * (dead: after the fence certificate, BEFORE the lease unregister; clean:
 * on GOODBYE).  Only the node bootstrap_cb names (lowest live slot) may
 * call it: it PREPAREs every page still ACTIVE({node,inc}) to that page's
 * owner under the current view and retargets PREPAREDs aimed at the
 * departed node.  Returns pages prepared, or -errno. */
int  mxfs_dlm_handoff_takeover(struct mxfs_dlm_ctx *ctx, mxfs_node_id_t node,
			       uint64_t inc);

/* dl_takeover_hot_first: the resources whose home pages a takeover pass
 * (mxfs_dlm_handoff_takeover) moves first, in this order.
 * Copied; call once, before the context is in use.  0 or -ENOMEM. */
int  mxfs_dlm_set_takeover_hot(struct mxfs_dlm_ctx *ctx,
			       const struct mxfs_resource_id *res, uint32_t n);

/* Clean departure: freeze + PREPARE every page this node serves to its
 * owner under the view WITHOUT this node, then tell the targets.  Call
 * after release_all, before GOODBYE.  Returns pages left un-prepared
 * (0 = clean; > 0 means the successor's takeover on GOODBYE finishes it). */
int  mxfs_dlm_handoff_depart(struct mxfs_dlm_ctx *ctx);
/* 0.75.69 (D-...-0927): one pass over every ledger page; every page whose
 * authority is dead (no live member carries that incarnation) is taken over
 * to its owner under the view.  Bootstrap node only (-EPERM elsewhere);
 * waits for the membership to settle first.  Returns pages prepared, or
 * -EAGAIN when some were skipped. */
int  mxfs_dlm_takeover_orphans(struct mxfs_dlm_ctx *ctx);

/* Holder-side release bookkeeping: re-send un-ACKed LOCK_RELEASEs older
 * than the retry interval (call from a periodic thread); wait (bounded)
 * for every outstanding ACK — returns the number still un-ACKed. */
void mxfs_dlm_release_retry_tick(struct mxfs_dlm_ctx *ctx);
int  mxfs_dlm_wait_release_acks(struct mxfs_dlm_ctx *ctx, uint64_t timeout_ms);

/* ─── Compatibility check ─── */

int mxfs_dlm_modes_compatible(uint8_t held, uint8_t requested);

/* ─── Transport-agnostic DLM dispatch function pointers ───
 *
 * These typedefs allow consumers (inode_cache, alloc, etc.) to call
 * DLM lock/unlock/convert without knowing whether the underlying
 * transport is TCP-based DLM or disk-based CAW.  The mount layer
 * sets the concrete function pointers during mount.
 */
typedef int (*mxfs_dlm_lock_fn)(void *ctx,
				 const struct mxfs_resource_id *resource,
				 uint8_t mode, uint32_t flags,
				 uint8_t *granted_mode);
typedef int (*mxfs_dlm_unlock_fn)(void *ctx,
				   const struct mxfs_resource_id *resource);
typedef int (*mxfs_dlm_convert_fn)(void *ctx,
				    const struct mxfs_resource_id *resource,
				    uint8_t new_mode);

#endif /* MXFS_LIBMXFS_DLM_H */
