# Ruling: a dead node's recovery on slow storage (gpt-6-astra, 2026-11-09)

The question: on slow shared storage, survivors of a node death stall far past the 30 s limit, because each
step of the elected replayer's recovery does I/O sized by the volume, not by what the victim held
(D-3PLUS-NODE-SURVIVOR-STALL-OVER-30S-WHEN-THE-REPLAYERS-STORAGE-IS-SLOW). The survivors resume only after
the recovery is published and the victim's lock pages have moved to new masters.

Measured with a 20 ms delay on every packet each survivor sends to its iSCSI portal, at 4/net/mesh/direct
(lapq_rrc1w4, lapq_rrc2w1):

| step | wall |
|---|---|
| cut to withdrawal | 12 s |
| fence | 0.4 s |
| manifest collect (full ledger scan) | 10.4 s serial, 7.2 s with 8 reads in flight |
| pre-replay verify | 4.6 s |
| slice stability proof (`mxfs_slice_stabilize`) | 21 s; the replay that follows applied one transaction |
| ledger retire | 0.65 s |
| survivors' remaster after completion | 14-19 s |

Survivor stalls were 56-67 s. They had been 66-77 s before the lock-record scan in `mxfs_disklock_purge_node`
was dropped; that scan was a 32 MiB read that zeroed nothing.

## The invariants every option has to keep

- **F, the fence closes the victim's write epoch.** After the certified point no victim command, whether
  admitted earlier, retried, or sent on another path, adds a logical change anywhere on the LUN. The victim
  cannot regain access by re-registering. The certificate names the victim incarnation, the LUN, the
  reservation configuration and the recovery epoch.
- **M, the manifest is a defined cut.** The victim's grant membership is frozen or versioned at the
  recovery cut. A survivor's commit that grants to, revokes from or transfers away from the victim must not
  straddle the collection.
- **O, one authorised writer per ledger page.** A view change in memory never creates a second writer
  while an old writer's I/O can still land.
- **D, publication follows durable recovery.** A zeroed heartbeat is read in its incarnation and recovery
  epoch; an unqualified zero is open to ABA.

## The slice stability proof

- Repeated equal reads prove observed quiet, not quiescence. A delayed write can land after any finite
  number of equal passes, and equal journal contents say nothing about a late write elsewhere on the LUN.
  The proof is safe only through F, or through a hard, justified bound on how late a write can arrive.
  Its origin (docs/rulings/unstable-slice-read-snapshot-replay.md) was writes observed landing about 6 s
  after an SCST PREEMPT AND ABORT, which that ruling named a target defect to fix.
- **A1, chosen direction.** When the certificate is a qualified PREEMPT_ABORT_PROVEN, the proof is
  skipped: one coherent read of the journal, normal crash-log validation, replay from that image. The
  qualification is per target, backend, version and topology. It needs traces tying reservation removal,
  task abort, backend completion and the P&A status together. It also needs fault injection with victim
  writes held before the reservation check, between check and task registration, in target queues, after
  backend submission and in host multipath retry queues, across every path, reconnect, path reinstatement
  and controller failover. Per-block generation patterns must show that no old-incarnation write becomes
  visible after the fence. Weaker fence kinds keep the proof, which is still observed quiet for them; that
  branch stays unsound until it has a bound of its own.
- **A2**, bounding the proof to the log's live region, needs its own proof that the region taken from an
  unstable first read covers every byte that could change the recovered head, tail or records, including
  wraparound, torn headers and split I/O. With F in place, narrowing ordinary recovery reads is worth having
  and the equality passes are redundant.
- **A3**, one comparison pass instead of two, saves one full read. It is no safer and no less safe than
  today, because neither proves quiescence.
- **A4**, one read with the manifest's grant lineage rejecting post-fence writes, is unsound. A post-fence
  write can carry the same lineage as a pre-fence one. A transaction appended after the snapshot is never
  seen. A direct metadata write elsewhere overwrites regardless of what replay accepts.

## The manifest

- **B3**, the full scan with bounded concurrency, is the lowest-risk change. It is in the tree
  (`tauth_scan_inflight`), but the 20 ms arm measured only a 30 % gain (`lapq_rrc2w1`): with the guest's
  ACKs delayed too, the read was limited by throughput, not by command count. It must keep exact coverage
  and error accounting and must not starve the fence, the verify or survivor traffic.
- **B1**, a durable per-slot index of the ledger pages that can hold a grant to that slot, is the
  long-term shape. It is a format change. Its invariant: no durable grant to a victim exists on a page
  missing from that victim's candidate set. False positives are allowed, false negatives never. That means
  adding the page to the index durably before the grant commits, and deleting it only once nothing can need
  it, with slot reuse fenced by incarnation. An unreadable index fails closed or triggers a full-scan
  rebuild under the same pinned cut. B1 changes the meaning of "fail closed if any page is unreadable" from
  every page of the ledger to every candidate page; that change has to be decided, not slipped in.
- **B2**, asking the live masters for their in-memory images checked by page seq, is unsound as stated.
  A seq does not identify one immutable committed image: a master can hold a dirty or stale image under the
  same seq. Its I/O saving is also uncertain once the check is real.

## Remastering

- A victim holding no grant on a page does not make it safe to grant from that page. The page still needs
  one authorised writer, any stale writer drained, and the survivors' grants reconstructed.
- **C1, chosen direction:** run the normal durable page transition early and publish readiness per page,
  so a page becomes usable once it holds no victim grant, its new master is durable and the operation's
  whole dependency set is ready. It no longer waits for the whole recovery. Transitions run demand-first and
  in parallel where page serialisation allows.
- **C2:** transitions may be prepared, and even made durable, during the manifest and replay steps if
  they keep the victim's grants and their replay lineage, keep victim-dependent resources blocked, and are
  re-validated against the page's current version under its commit serialisation. A prepared image written
  over a newer one would resurrect retired grants or erase survivor commits.
- **C3**, a durable takeover descriptor read through by every reader and writer with lazy physical
  transitions, is sound but a larger protocol change.

## The bar

Even with the whole stability proof removed, the measured phases add up to 39-44 s under the 20 ms arm, and
they still contain a full journal read. A hard 30 s bound on successful recovery also needs a bounded fault
model: detection time, storage response time, retries and ownership publication must all be bounded. What
storage latency the 30 s limit is measured under has to be decided. Under arbitrary I/O hangs, safety may
require failing an operation or withdrawing rather than releasing uncertain authority. A timeout never
turns an incomplete fence or manifest into permission to proceed.

## The end-to-end budget under drive contention (second consult, gpt-6-astra, 2026-11-09)

The condition was refitted to real contention: a host writer of 1 MiB O_DIRECT at 450 MiB/s on the drive
under every pool LUN, behind an SCST fileio target that advertises a write-back cache, so each FUA write,
flush and FUA-bit CAW is a sync of the image file and costs 1-5 s, and each read 1-3 s. With every
candidate switch on (early proof at certification, held minority run, cached withdrawal stamp, rendezvous
mastership), the survivors' worst operations still stalled 42-43 s, against 48 s on the shipped defaults.

- **A stall is B + D + R + V + U**: B, the time the operation had already waited before the cut; D, cut
  to a withdrawal the survivors can act on; R, certification through recovery completion; V, completion
  becoming visible to that survivor; U, its own remaining work. Measured B was up to 9 s, a contended
  directory handoff among live nodes. With D at its floor of about 11 s, about 10 s are left for V, R
  and U together, and R alone holds several serial durable operations at 1-5 s each.
- **S2's detection cannot be made storage-independent.** From lock-network evidence alone an isolated
  node cannot tell partitioned peers from crashed ones, and it must withdraw in the first case and never
  in the second. Its disk proof (a beat written after the issue of the last read that showed the old
  stamp, consumed within 5.5 s) is bounded by the peers' beat interval plus the read latency; at this
  load the peers beat every 4.5-6.2 s, so the proof arrives only on a fast cycle.
- **Survivor-to-survivor hints are sound as scheduling only.** A hint ("slot N certified", "recovery of
  slot N complete") carries volume, slot, incarnation, recovery generation, attempt sequence and phase. A
  completion hint is sent only after its durable publication, and it schedules the normal authoritative
  re-read; it never releases a grant. Receivers coalesce by record and generation and bound the reads,
  sends never block the sender, and the monitor's polling stays as the fallback. The hint removes the
  polling residual, not the read.
- **Fewer manifest barriers are sound under immutable publication.** Entries and sealed header may share
  one flush, with no prior invalidation, when only a durably published pointer authorises a manifest,
  root and object bind the same slot incarnation and recovery generation, readers validate the whole
  manifest, published objects stay immutable while read, no scan path promotes an unpublished object,
  and an old prover's delayed writes cannot reach the new owner's object (an attempt lease is not an I/O
  fence: per-attempt storage, or proven exclusion of the old writer). The invalidation does not
  protect against a delayed old write either, since that can land after it. Replacing an FUA write
  that is followed by a flush with a plain write and the same flush changes nothing on any target.
- **Majority eviction of a live minority stays the separate protocol the partition ruling set out**
  (docs/rulings/lock-network-partition-at-three-or-more-nodes.md): coherent majority authorisation of one
  incarnation, heartbeat/intent ownership, generation binding, complete exclusion, in-doubt recovery after
  a prover dies past PREEMPT AND ABORT, and a read-stop mechanism. Reusing the attempt lease, certificate
  and replay does not supply the read-stop or the gate-closure evidence S2's stamp gives; fencing early can
  also prevent the victim's stamp.
- **What the 30 s means has to be decided by the owner**: a hard bound inside a declared operating
  envelope, or a statistical objective over a stated workload. Either needs the envelope written down:
  per-class storage service bounds at the guest-facing boundary (queueing included), the S2 witness age
  and the longest an alive peer can go without one, recovery-state size and the count of serial barriers,
  and a bound on B or a rule for which already-running operations the bar covers. Per-operation p99 bounds
  do not add into an end-to-end bound; seven independent p99 steps all pass only 93 % of the time. The
  fitted condition stays a named stress characterisation (stalls, phases, integrity, takeover, the
  two-crash rule); lightening it until the filesystem passes is a change of requirement, not a pass.

## The foreign replay's stale-block writes (third consult, gpt-6-astra, 2026-11-09)

`xlog_find_tail` ends with `xlog_clear_stale_blocks`, which writes blocks stamped with the previous
cycle ahead of the head so that no block in front of it carries the head's cycle. In a foreign replay
those are the only writes made to the victim's slice; under a busy drive they are seconds of serial
I/O on the survivors' path.

- **The writes may be left to the slice's next writer.** The foreign replay reads the immutable
  snapshot and logs into its own slice, so nothing in it depends on them. Skipping them leaves the
  victim's slice exactly as its crash left it: the next tenant's discovery sees the same image a plain
  upstream crash recovery would, and its mount clears the stale region before it appends. What the
  clearing guards against is a writer appending at the head without clearing first, which the next
  tenant's mandatory clear-before-append excludes.
- **Conditions.** Keep the routine's head/tail consistency checks and suppress only the I/O. The
  "foreign" property must be per replay operation and never survive slot reassignment, so the next
  writable owner always runs the normal path and a clearing failure there prevents its append. No
  ordering may depend on these writes (they are plain writes, no FUA or flush). A write error in the
  victim's log region now surfaces at the next tenant's clear instead of in the replay.
- **Obligations that exist with or without it:** publication must follow durable recovery effects,
  and suppressing inherited records on a fresh claim must survive that claimant's own death (an
  incarnation-bound retirement boundary), since clearing ahead of the old head never retired the old
  dirty interval.

## Order

1. Define and qualify the strong fence certificate on this rig's target (SCST with the P&A/teardown fix).
2. A1 for that certificate.
3. Pin the manifest at a recovery cut.
4. C1/C2: early transitions and per-page readiness.
5. Tune B3 with bounded concurrency and recovery-I/O priority.
6. B1 if the ledger scan stays on the critical path.
