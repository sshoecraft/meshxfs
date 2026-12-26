# What the TCP lock manager's partition timers protect

The TCP lock manager answers a lost peer connection with two timers: a 40 s reconnect grace before the
peer is declared dead (`tcp_death_grace_ms`, `dlm/v5_mount.c:245`) and a 20 s freeze of every
non-NL acquire after any connect or disconnect (`memb_settle_ms`, `dlm/v5_mount.c:355`, enforced in
`dlm_lock_impl`, `dlm/dlm.c:10612-10667`). On a two-node lock-network partition with both disk
heartbeats live they put about 59 s on the path from the cut to a survivor's next operation (19.2 s
of TCP keepalive, then the 40 s grace; the rest is the heartbeat window and the recovery).

The consult on that shape (`docs/rulings/silent-peer-death-under-the-stall-limit.md`, "A lock-network
partition with both disk heartbeats live") ruled that shorter timers are unsafe only if the grace or
the freeze is masking one of eight conditions, and that those are audited before a timer moves. This
is that audit, against the code as it stands. Each finding names the code it rests on.

## Why the timers exist

Both answer failures of an older protocol:

- The grace went from 15 s to 40 s because a CPU-starved but live node, falsely declared dead, had
  its resources remastered by its peers and split the filesystem when it came back
  (`dlm/v5_mount.c:245`). At the time, a TCP death purged the victim's grants at once.
- The disconnect handler's comment names the other failure: an immediate purge "forgets the peer's
  held EX -> concurrent grant -> dir lost-update" (`dlm/v5_mount.c:15374-15380`).
- A send that timed out used to tear the socket down, dropping every grant, release and BAST message
  buffered in it, and that was the proven cause of a durable directory-entry loss
  (`dlm/peer.c:1113-1131`).

All three mechanisms are gone:

- **Grants are no longer purged at a death declaration.** Since D-0286, a victim that owns a
  heartbeat slot keeps its grants frozen in the masters' tables, and its mastership, until its
  journal slice is replayed (`v5_tcp_declare_dead`, `dlm/v5_mount.c:14852-14933`).
  `v5_refresh_active_nodes` deliberately does not filter dead nodes out of the view
  (`dlm/v5_mount.c:3321-3328`).
- **A timed-out send keeps its connection.** It returns -EAGAIN for the caller to retry
  (`dlm/peer.c:1132-1139`). Only a hard socket error still tears the socket down.
- **Every lock message whose loss matters is re-sent until answered.**
  - A requester re-sends `LOCK_REQ` each second, and the master answers it again from the same
    durable grant (`include/mxfs/mxfs_dlm.h:331-341`).
  - `LOCK_RELEASE` is retried until `LOCK_RELEASE_ACK`, which the master sends only once the
    release is durable (`include/mxfs/mxfs_dlm.h:314-317`; the retry tick runs in
    `v5_tcp_death_worker_fn`, `dlm/v5_mount.c:15597-15600`).
  - BASTs are fired again (`MXFS_DLM_ACQ_BAST_REFIRE_MS`, `dlm/dlm.c:9642-9650`).
  - `LOCK_CANCEL` and `OWNER_SEAL` carry acknowledgments.
  - `CACHE_INVAL` is no longer sent.

## The eight conditions

1. **Ownership dropped on disconnect: not done.** The disconnect handler only records the
   suspicion and stamps the freeze (`dlm/v5_mount.c:15381-15407`). It does not purge, unregister or
   change the view. At the declaration a slotted victim's grants stay frozen until replay (above).
   One exception: a victim with no heartbeat slot is purged at once (`dlm/v5_mount.c:14934-14943`,
   `16795-16820`). It owns no journal slice, and it cannot be a member holding grants:
   - A TCP mount claims its heartbeat slot and starts beating before it announces itself, so a peer
     sees the slot live before the node enters its view (`dlm/v5_mount.c:2124-2128`).
   - A TCP death is declared at least the keepalive plus the grace after the cut, many times the
     heartbeat monitor's 2 s scan, so by then every member's slot is in the survivor's slot map.
   - Only the grace=0 control declares at the disconnect itself.
2. **Conflicting grants released when the freeze ends: not done.** The freeze is each acquiring
   thread sleeping in 100 ms steps (`dlm/dlm.c:10621-10626`). It queues nothing and releases nothing.
   When it ends, the acquire takes the ordinary master path, where the suspect peer's grants are
   still recorded. No master revokes a grant from a holder that does not answer: a page authority in
   the view is never treated as dead (`dlm_authority_dead`, `dlm/dlm.c:4633-4649`, "never steal"),
   and the full-page reclaim asks holders to release (`P-CAP-RECLAIM`, `dlm/dlm.c:7314`).
3. **Reconnecting into stale grants without reconciliation: safe without it, on the reading
   above.** A reconnect inside the grace cancels the suspicion (`dlm/v5_mount.c:15299-15320`). The
   handshake carries no incarnation or generation (`dlm/peer.c` `NODE_JOIN`). Reconciliation is not
   needed for safety because nothing is revoked during the gap (condition 2), and losing any of the
   messages above leaves the master believing a grant is held, never the holder believing one the
   master has given away. On the XFS side, every connect makes a cached EX re-acquire through the
   slow path (`P-TCPEX-REACQ`, `xfs/xfs_mxfs_ilock.c:4631`).
   - After a declaration, the same identity's connect is ignored (`P164-DEAD-REJECT`,
     `dlm/v5_mount.c:15239-15244`) and so are its announces (`:15817`).
   - Its lock messages are dropped (`P164-DEAD-MSG-DROP`, `dlm/v5_mount.c:2789-2801`, while
     `dl_dead_sender_drop=1`).
   - It returns only as a new incarnation through a mount.
   - The two behaviours the argument rests on are in the code:
     - A master answers every re-sent request it has already granted by sending the same grant again.
       A re-affirmed grant of a lower mode than the wait asked for does not complete the wait
       (`P-GRANT-BELOW-WANT`, `dlm/dlm.c:1826-1854`; added after a re-affirmed shared grant completed
       an exclusive wait and a rename changed a directory under it). A grant with an epoch newer than
       the request's is discarded (`dlm/dlm.c:1815-1825`).
     - A waiter whose BAST went unanswered fires it again when its own acquire wait runs out, and a
       direct grant that keeps the grantee holding collects the BAST its waiters need
       (`collect_grantee_bast_if_waiters`, `dlm/dlm.c:2142-2179`).
4. **A PR fence taken as read revocation: not done.** At two nodes the TCP death issues a bare
   PREEMPT AND ABORT (`v5_tcp_declare_dead` -> `v5_pr_fence_dead_node`, `dlm/v5_mount.c:14922`).
   Certification, replay and the purge run only from the heartbeat monitor's expiry
   (`v5_disklock_expire_cb` -> `v5_handle_node_death` -> `v5_death_fence_handoff`,
   `dlm/v5_mount.c:16778-16843`). That fires when the victim's heartbeat has not changed for the
   window, which is longer than the victim's own lease (the window less
   `MXFS_DISKLOCK_SCSI_LEASE_RESERVE_MS`, 4 s). By then the victim's authority is SUSPENDED or CLOSED,
   and its cluster-lock acquires wait or fail (condition 8). Measured on the partition: 11.6 s from
   the preempt to `heartbeat expired after 6 checks`.
5. **Journal quiet inferred from elapsed time: not done.** The replay rests on the certificate of
   the PREEMPT AND ABORT (`EXCLUSION PROVED`, `dlm/scsipr.c:2506`, `3253`, `3415`) and on the
   heartbeat stop.
   - The owner seal's 3 s settle bounds a polled state, a sealed owner's releases leaving
     PENDING_RELEASE, and returns -EBUSY for a retry when the bound runs out (`mxfs_dlm_seal_owner`,
     `dlm/dlm.c:3040-3106`).
   - The seal barrier waits for every member's answer, and skips only members proven sealed, purged
     or RECOVERY_BLOCKED, whose writes the target refuses (`mxfs_dlm_seal_barrier`,
     `dlm/dlm.c:3172-3226`).
6. **A delayed old-generation message or a re-registration restoring authority: refused.**
   - A retired identity's connects, announces and lock messages are refused (condition 3).
   - A node that finds its own key preempted freezes itself and never registers it again
     (`P-PR-SELFFENCE`, `dlm/v5_mount.c:15638-15646`).
   - A late path's registration is ruled separately ("Registering a late path under a short lease",
     same ruling document).
7. **A lease renewed from a delayed beat's completion: not done.** Renewals anchor at the beat's
   issue instant (`dlm/disklock.c:4829-4833`, `4437-4440`). An abandoned beat that lands late renews
   from its own anchor (`dlm/disklock.c:2081`), and `auth_renew_bounded` refuses any beat landing
   after `revalidate_by_ms` (`dlm/disklock.c:4035-4049`).
8. **An asynchronous suspension taken as proof that cached access stopped: the survivor does not
   rely on it, and the victim's suspension does not stop all cached access.**
   - The survivor cannot see the victim's state over a cut network. It waits out the heartbeat
     window (condition 4).
   - On the victim, a SUSPENDED authority holds every cluster-lock acquire
     (`mxfs_mount_auth_gate` from `mxfs_dlm_ilock_begin`, `xfs/xfs_mxfs_ilock.c:5151-5153`), getattr
     and every write (`mxfs_mount_write_admitted`, `pal/linux/xfs_super.c:2370-2462`). A CLOSED
     authority withdraws the mount.
   - Installed mmap mappings pass no gate. That hazard is the ruling's open item on revoking
     installed mappings. It is the same whatever the timers: the grace changes when it starts, not
     its shape.

## What follows for the timers

At two nodes, on the code read here, neither the grace nor the freeze protects a correctness
condition. Shortening them moves when an eviction is attempted. The fence, the read-authority wait
and the deferred purge are unchanged. Two items stay open:

- **A false death is a fence, not a pause.** A starved but live node is fenced at two nodes: safe
  only because the fence and the read wait are correct, and disruptive. The rig's guests stall
  10-30 s under host load (D-8NETMESH-SUSTAINED-IO-GUEST-ROOT-JBD2-BLOCKED-30S-WITH-THE-HOST-NVME-IDLE).
  A grace near 5 s turns such a stall into an eviction, so the grace is chosen from measured
  application-level progress gaps under the rig's load, and both false fences and the partition's
  cut-to-resumption are measured on the change.
- **At three or more nodes a TCP death fences nothing.** It retires the identity and leaves the
  fence to the heartbeat and lease death paths (`P-TCPDEATH-DEFERRED`, `dlm/v5_mount.c:14909-14920`;
  `v5_lease_expire_cb`, `:16828-16831`). A node falsely declared dead while its disk heartbeat still
  lands is then shut out (connects, announces and messages refused) but not fenced until one of
  those paths fires. What ends that state, and how long it takes, is established before the grace
  is shortened above two nodes.

The reconnect path has a further availability hazard. A second disconnect of the same node restarts
its grace (`tcp_suspect_since` is restamped for the same node, `dlm/v5_mount.c:15383-15386`), and a
reconnect clears it, so a peer whose connection flaps faster than the grace is never declared dead.
The ruling's "a reconnect must never reset an operation's progress deadline" applies: a shorter grace
makes the flap window smaller but does not remove the reset.
