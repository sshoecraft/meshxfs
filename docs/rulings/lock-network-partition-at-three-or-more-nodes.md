# A lock-network partition at three or more nodes

What ends a partition of the TCP lock network when the shared LUN stays reachable on every side, at
three or more members, and what any shape that ends it must enforce. Record:
`D-SILENT-PEER-DEATH-TAKES-35S-TO-DETECT-SO-SURVIVORS-STALL-OVER-30S`, item (c).

## The question

A node cut off the lock network on every packet, while its disk heartbeat keeps landing, is declared
dead by each survivor after the TCP grace (`v5_tcp_declare_dead`, `dlm/v5_mount.c`): it is retired,
and its grants and masterships stay frozen in the masters' tables until its slice is replayed. At
exactly two members the declaration also issues a bare PREEMPT AND ABORT, the target serialises the
race, and the loser self-fences. At three or more live members that bare fence is suppressed,
because a lease-less preempt once removed a key while another survivor held the per-slot fencing
attempt lease, and that holder could then never certify the victim or replay its slice.

So at three or more members nothing fences the cut node. Its heartbeat never stops, so the monitor
never starts the fence pipeline, and the lease-layer expiry carries no observed incarnation, so the
prover refuses it (a death with epoch 0 must not issue a victim-specific fence). Measured on four
nodes (nine laps, both arms of the frozen-holder A/B): survivors' operations that need the cut
node's grants stalled 213-252 s and ended only when the cut node's own acquire ran out its retry
budget and its fail-fast shutdown withdrew it, or when it was destroyed. A stall over 30 s is a
stability failure (`stall_limit_s`, `data/release_policy.json`).

Three shapes went to gpt-6-astra on 2026-11-06:

- **S1, the majority fences a live minority.** A survivor that declared the node dead and sees a
  strict live majority takes the victim slot's attempt lease and fences the victim's current
  incarnation and key, read from its live heartbeat record.
- **S2, the minority withdraws itself.** A node of three or more registered members that, after
  its grace, no longer sees a strict live majority withdraws at once, through the withdrawal its
  fail-fast shutdown already performs (admission closed, WITHDRAWN stamp, heartbeat stopped,
  filesystem shut down). Survivors run the existing pipeline unchanged.
- **S3, S2 with S1 as the fallback** when the minority has not stopped within a bound.

## The ruling

**The gap is a liveness hole between TCP retirement and the end of the victim's storage authority.
It is no reason to weaken the fence, the certificate or the replay proof.**

### S2 first, and only for what it solves

S2 is the first shape to build: the existing deferred death's grace, followed by terminal withdrawal
on a node that no longer sees a strict live majority. It answers the measured 3-1 isolation without
a live-victim intent write and without a new reason to preempt another node. The epoch-0 refusal,
the certificate and the replay requirements stay as they are, and a WITHDRAWN stamp never shortens
the recovery window. S2 does not solve non-transitive reachability or a withdrawal path that cannot
run; those need the coordinated exclusion below.

Conditions S2 must enforce before it is relied on:

1. **A fixed denominator.** The majority is counted over the configured, registered identities.
   Local retirement must never remove identities from the denominator, so no side manufactures a
   majority by declaring the others dead. A tie is no majority. Survivors of a configured three-node
   cluster that split 1-1 do not inherit the two-node exception; the transition into and out of that
   exception is defined explicitly.
2. **An irreversible local authority gate.** Withdrawal closes admission and stops heartbeat
   renewal through a small gate that the heartbeat and filesystem paths obey, and that waits for
   nothing that can be blocked: no journal space, no distributed lock, no blocked worker, no journal
   flush, no successful WITHDRAWN stamp write. The stamp is best-effort notice, never a precondition
   for stopping renewals and never a survivor-side shortcut. Once taken, the gate is terminal for the
   incarnation: restored connectivity, a smaller denominator or a delayed heartbeat completion never
   revives its authority.
3. **Proven read termination.** Heartbeat cessation alone is not withdrawal. Reads, including cached
   reads, loads through resident mmap mappings and a paused thread that resumes with stale local
   authority, must end before the earliest moment survivors may recover; graceful shutdown completion
   is not the safety dependency.
4. **Race-safe heartbeat and stamp handling.** No heartbeat already queued or retried may erase the
   WITHDRAWN state or restart renewal after the gate; a terminal CAS transition serves only if every
   heartbeat retry path honours it.
5. **Generation-bound recovery.** Survivors fence the incarnation and key they observed stop (a
   nonzero incarnation), with no re-registration of the old key, no key reuse and no reuse of the
   journal slice before the old recovery completes.
6. **One recoverable fencing attempt.** Attempt-lease transfer and a prover that dies mid-attempt
   must never recreate the "key gone, slice unrecoverable" failure.
7. **Frozen ownership until recovery completes.** No acquire budget, grace expiry or majority count
   substitutes for the certificate plus the exclusive replay before the frozen grants are released.

### Ties need an authority, not a preference

An even split (2-2, or 1-1 after a third node dies) is decided by an authority or not at all. One
shared CAS record on the LUN can be that authority if it holds a durable decision (configuration
version, arbitration term, the continuing membership, the incarnations excluded, the execution
state) that survives its coordinator's death: a successor resumes the decision, never picks the
opposite side because a lease expired. A stale arbitration or attempt owner must not issue an old
fencing command after ownership moves; CAS ownership alone does not enforce that at the SCSI command
boundary. The arbiter chooses authority; it proves nothing about the excluded side having stopped,
so the fence and quiescence gates still apply. "Lowest slot in my locally live set" is not
arbitration, and "lowest configured slot" gives up availability whenever that slot is down. Without
an arbiter or a quorum, S2 withdrawing both halves is an explicit availability trade, preferable to a
decision hidden in timing or a local ranking.

### Non-transitive reachability needs one agreed view

When only the A-D link is down, A and D each see a strict majority. Per-victim votes
("majority of declarers", "a fencer reachable from a majority that also declared the victim") either
leave the frozen grants stalled or authorise incompatible exclusions: an intersection node can vote
A out and D out separately. The answer is one continuing view, decided by a quorum-based versioned
membership protocol or by the storage arbiter, that binds the configuration and the incarnations,
prevents conflicting decisions, and handles stale messages and authority transfer. B and C may agree
to exclude D while they still reach it: that is a deliberate eviction to restore a usable lock
topology, not a claim that D is dead. A relay through B or C solves it only if it carries the lock
protocol itself with its ordering and incarnation semantics. The design must not depend on the
target's PREEMPT race to choose membership.

### Live-victim fencing is its own protocol

S1, and S3's fallback, evict a currently live incarnation, which needs its own authorisation and
interlocks, never a timeout bolted onto S2:

- **Shared-sector ownership.** An intent CAS and a heartbeat CAS on one record can each be atomic
  while the protocol is wrong: a heartbeat retry overwrites the intent, the fencer overwrites a newer
  heartbeat, control-field changes read as victim progress, a CAS miscompare reads as a reservation
  conflict. Either heartbeat and recovery control live in separate storage with a generation binding,
  or one record state machine binds every writer, heartbeats included.
- **A coherent binding.** The attempt binds (slot ownership generation, node, incarnation, PR key),
  and nothing may change that binding underneath it. A fresh, generation-bound eviction decision may
  start from a live record; a newly read incarnation is never attached to an old epoch-0 death.
- **Fence coverage.** The published key must cover every access path and registration of the
  incarnation; key reuse, multipath registration, reset and failover and delayed I/O all bear on it.
- **The longer in-doubt interval.** Fencing before the silence window lengthens the time between the
  fence and the certificate. The monitor resumes the same persistent attempt, and a prover that dies
  after PREEMPT AND ABORT but before durable evidence of it is resolved explicitly, never by "the key
  is absent, so our attempt succeeded".
- **A slow victim is a live victim.** A timeout can justify eviction by policy; it never proves
  death. Write exclusion, crash consistency and read stop must hold while the victim runs normally,
  runs partially, or resumes after a long pause.

### The read-stop obligations stand in every shape

WRITE EXCLUSIVE REGISTRANTS ONLY excludes writes; it stops no storage read, no cached read, no load
through a resident mapping and no paused thread. The unchanged-heartbeat window is enough only where
an established invariant puts the victim's latest end of protected authority, quiescence included,
before the earliest recovery or reassignment: conservative renewal timing, no delayed heartbeat
completion granting a new lease after recovery begins, clock-rate and suspend bounds, in-flight
operations, and resident mappings, which a lease check at syscall entry does not stop. The window's
K checks must translate into a guaranteed elapsed-time relation; a margin is a proof only with its
timing and quiescence bounded. Reusing today's authority lease is fine where it already proves these
properties; heartbeat silence does not create a read-stop guarantee that is not otherwise there.

## What S2 counts, and how fast

Counted from retirements alone, S2 decides only after the lock network's notice and the 40 s grace
before a retirement, which put the minority's exit, and the survivors' resumption, past the 30 s
stall limit. So suspicion, withdrawal and retirement are separate decisions:

- **Suspicion** is fast and reversible. A peer whose connection is down and whose reconnect grace
  is open counts as not live for S2, but only while its disk heartbeat still lands (this node's
  monitor saw it change within a few seconds). A peer that crashed stops beating, leaves the count
  before any run can complete, and is left to the disk monitor's death and the recovery deferral.
  So two crashed peers never make survivors withdraw.
- **Withdrawal** happens when a no-majority state that rests on suspects holds unbroken for a few
  seconds; a reconnect breaks the run. The 3+-node connection timers are short enough that the
  notice and the run together leave the survivors' fence and replay inside the stall limit.
- **Retirement** keeps its long grace, so a lost single link (a majority kept on both ends, the
  unsolved non-transitive case) is retired no sooner than before.

None of these is a safety step. A withdrawal only gives up the withdrawing node's own authority
through the terminal gate, and the survivors still fence, certify and replay before any frozen
grant is released. What faster suspicion costs is availability: a symmetric split, or a stall of
all of one node's links, that lasts longer than the notice plus the run now withdraws that side.
That is the tie trade above, reached at a shorter interruption.

## The shape this sets

Self-withdrawal of a node without a strict majority is the ordinary response; coordinated exclusion
of a live node, decided once for the whole cluster and executed through the per-slot attempt
machinery, is the fallback for the cases withdrawal cannot settle.
