<!-- Design-consult ruling (Astra) on how a custodian proves every live writer holds an obligation case's freeze before it frees anything, and the invariants that make the proof sound. -->
# Proving the obligation freeze before a free: the scan acknowledgment

Question: D-OBLIGATION-COMPLETION-RERUN-CAN-FREE-A-REUSED-EXTENT-A-SECOND-TIME, hazard 1 of
`caw-open-efi-completion-sole-writer-and-reuse.md`. A live peer installs a dead node's OPEN
obligation case in its freeze only when its monitor next scans the heartbeat table. Until then it
can take an AG the custodian has just freed an extent in and allocate that extent, and a re-run
of the case (same process or a successor) reads it EMPTY and frees it a second time. The earlier
ruling asked for explicit acknowledgments. Two shapes were weighed:

- **A, per-case tuples.** Each node publishes (slot, victim epoch, pub_seq) for every case it has
  installed. Exact, but the heartbeat record has 16 free bytes, not one per open case.
- **B, a scan count.** Each node publishes how many complete freeze scans it has finished, and a
  custodian waits for the count to move on far enough that some scan must have read its case.

B was chosen. It fits in 16 bytes and scales with any number of cases, at the price of a stricter
scan and publication protocol, which is the rest of this document.

## The acknowledgment (dlm/disklock.h, `mxfs_hb_oblack`)

Every ACTIVE heartbeat record carries `{magic, crc32c, scan_gen}`, the 16 bytes after an evict
ring cut from 19 entries to 18. The crc binds the block to the record's slot, mkfs generation,
node id and epoch, so it cannot validate for another incarnation or slot. A record without a valid
block is an unproven peer, never a proven one. The layout change is fenced by protocol
generation 23: a generation-22 node publishes no count and would read the block as a ring entry.

`scan_gen` counts complete freeze scans. A monitor pass earns one only if all three hold:

1. **A beat carrying the current count landed before the pass began** (`obl_scan_pub ==
   obl_scan_gen` with `obl_scan_pub_valid`, set only when a beat's compare-and-write returned
   success). Without this rule the count can run ahead of what peers have seen: two scans before
   the case exists, a failed beat between them, then one successful beat publishes a count two
   ahead of the custodian's baseline although no scan has read the case.
2. **It read every other slot.** An unread slot is unscanned, never empty.
3. **Every OPEN or INVALID case it saw is installed on this node.** A case this mount holds
   settled (lifted for its own log recovery, `mxfs_oblf_settle`) is not installed, so that pass
   does not count. The observer callback returns whether the reported state now holds.

The count moves only at the end of a qualifying pass, on the heartbeat thread, by one. It never
wraps (u64, one per pass) and never resets within an incarnation: the same-boot reclaim of an
adopted record seeds it from the record it re-takes.

## Why two

The custodian notes a peer's count `g0` in a read issued after the OPEN record was durable. A beat
carrying `g0+1` must have landed after that observation. The pass that earns `g0+2` began after
that beat landed (rule 1), so after the case was durable, read the case's slot, and installed its
freeze before any beat published `g0+2`. One is not enough: a pass already running when the case
was published can finish and publish `g0+1` without having read it. Ordering is relative to the
peer's sector within the custodian's read, not to the read's completion, and a whole-table
snapshot is not required.

## The custodian (xfs/xfs_mxfs_recov_obl.c, `mxfs_recov_obl_complete`)

Before the first free of every run (a re-run and a successor each prove again):

1. **Its own freeze, synchronously.** The engine re-reads the case, takes a settled case up again
   and installs the freeze from that record, then checks the installed freeze covers exactly that
   case. Excluding this node from the acknowledgment cohort does not cover its other tasks, which
   allocate too.
2. **The proof** (`mxfs_disklock_obl_freeze_proof`). It reads no sector itself: every finished
   monitor pass publishes a reduced view of each slot it read (`oblp_done`) with the time its
   first read was issued, and the proof uses only passes that began after it did. That adds no I/O
   and no hold of the context lock to the heartbeat's path. For every slot but this node's and the
   victim's:

   | first seen, or later | discharged when |
   |---|---|
   | EMPTY, zeroed, bad magic, another mkfs generation | at once: no writer of this filesystem |
   | RETIRE_PENDING | at once: published only after a completed clean unmount |
   | ACTIVE | its count reaches the first valid count read for it plus two, or the slot holds another incarnation |
   | WITHDRAWN | a GUARD whose descriptor names that incarnation reaches FENCED, or the slot moves on |
   | GUARD, valid descriptor | stage FENCED or later, or it names another incarnation |
   | GUARD, no descriptor | at once: a sweep guard is laid only over an unclaimed slot |
   | GUARD, descriptor present and invalid | never by itself: unproven |
   | unreadable | never by itself: unproven |

   A different incarnation in a slot discharges it because a slot is claimed only from a
   departed, retired or recovered record, and the newcomer's registration scan reads the case,
   which was durable before the custodian's baseline, before the newcomer's first allocation.
   Suspected death is not fencing: a WITHDRAWN record or a GUARD below FENCED stays owed.
3. At the budget (`obl_freeze_proof_ms`) nothing has been freed; the case stays OPEN for the
   worker's next run. Waiting is a liveness cost, never a reason to proceed.

One proof per run suffices, because what it proves persists: a proven peer keeps the freeze until
it reads the case's completion, a node that loses its freezes re-enters through registration, and
a stale report cannot lift a newer synchronous install (below).

## What else the proof depends on

- **An acquire that passed the freeze check before it landed** (xfs/xfs_mxfs_ag_lock.c,
  `__mxfs_ag_dlm_lock`). The check is made when an acquire begins; one that then waited for the
  cluster grant while the custodian freed an extent and gave the AG back would be granted into the
  freeze. Every grant is re-checked on its way out and given back if the AG is frozen and the
  caller is neither the custodian nor a transaction that already retained the grant. A retained
  grant was taken while nothing in the AG could be freed, since freeing needs the grant.
- **A failed registration read.** The registration scan is all that stands before a mount's first
  allocation. A slot it cannot read is installed filesystem-wide (INVALID) until a monitor pass
  reads it.
- **A stale report against a synchronous install.** The ladder and the engine set a slot's state
  from what they have just read or made durable (reported with `obs_ms` 0). A monitor report whose
  sector was read no later than that is ignored, so a report read before an install cannot lift it
  and one read before a completion cannot re-install it.
- **Overlapping cases** stay independent: the freeze is kept per victim slot and the acquire reads
  the union.

## Not covered here

- **Two nodes: the victim's next incarnation joining.** With no third node the only other writer
  is the victim rebooted. Its admission must not let it allocate in a frozen AG before it has read
  the case; that interlock with the join barrier is part (a) of the defect.
- **The custodian's exemption is per task, not per case.** A custodian completing case A passes
  case B's freeze too, and its AGFL refill could take an extent B's completer freed and has not
  recorded. The exemption must apply to the case being completed only.

## Tests (same build, test-only switches)

- Proof off (`obl_freeze_proof=0`) with a peer whose scans are held back
  (`dbg_obl_observe_suppress=1`): the custodian frees X and gives the AG back, the peer takes
  exactly X through the ordinary acquire, the progress record of X fails, and the re-run frees X
  again. Oracle: a cold `chk_mxfs -n` reports X both allocated and free.
- Proof on, same schedule: with the peer held back the run ends at the budget having freed
  nothing; once released, the run proves and frees, the peer's take of X is refused by the freeze,
  and the re-run finds X FULL. The cold check is clean.
- Also needed: a pass straddling the publication (the peer read the victim's slot before OPEN
  and publishes `g0+1` without the freeze; the custodian must keep waiting); a beat that fails
  between two scans; a WITHDRAWN peer that is not yet fenced; the custodian's own non-custodian
  tasks blocked; the custodian's death in the vulnerable interval.
