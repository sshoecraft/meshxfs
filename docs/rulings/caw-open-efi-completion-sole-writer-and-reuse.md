<!-- Design-consult ruling (Astra) on completing a dead node's open EFI on the CAW transport, and on the re-run safety of the shared completion engine. -->
# Completing a dead node's open EFI: CAW, the sole writer, and extent reuse

Question: D-CAW-FOREIGN-REPLAY-REFUSES-AN-OPEN-EFI-AND-QUARANTINES-THE-AG. On CAW a dead node's
open extent-free intent is refused, its AG is quarantined and the survivor's own operations in
that AG fail with EIO. The TCP transport completes such a case under a freeze
(`docs/dlm-protocol.md`, "As built on the TCP transport"). Proposed: the same model on CAW, plus
the CAW half of retiring the dead node's grants.

## The invariant the completion must keep

For every extent an OPEN case frees: from its first completion free until that case's completion
is durably recorded, nothing may reallocate it. That must hold across transaction boundaries,
retryable errors, the completing node's death, a recovery-lease takeover and membership changes.

The free-space query does not provide it. FULL can justify skipping a free that already happened.
EMPTY cannot tell "not yet freed" from "freed, then allocated to someone else", and a re-run that
frees an EMPTY extent of the second kind frees a live file's blocks. Replaying the completer's
journal, or making its frees durable, does not exclude reuse either.

## What breaks the invariant today, on both transports

1. **A peer without the freeze.** A node installs the freeze on its next heartbeat-table scan.
   The engine releases the AG grant after every extent, so a node that has not scanned yet can
   take the AG between two extents and allocate an extent just freed. Any later re-run of the
   list then frees it a second time. No node death is needed: one retryable failure of the same
   engine is enough. Inferring that a node has scanned from heartbeat advances is unsound,
   because a pass whose table read fails still writes the heartbeat.
2. **The completer's own allocator.** The engine is exempt from its own freeze, and its
   transactions refill the AGFL and split the free-space btrees. A refill in extent k+1's
   transaction can take a block freed for extent k. A re-run after a retryable failure, or a
   successor after the completer's death, then reads that block EMPTY and frees it again while it
   sits on the AGFL. That gives one block two owners, with one node.

## Ruling

- **A1-A3 (the CAW branch) are sound only when the completer is the only permitted writer.**
  That means every other incarnation is fenced, and a joining node cannot allocate before it has
  observed the OPEN record. A node count is not the condition. The check must hold before the
  first free and must be interlocked with admission, not made once and forgotten.
- **Containment now, on both transports:** complete only when the completer is the sole
  permitted writer, and otherwise keep the refusal. A refusal is a stability failure; a double
  free is corruption.
- **Re-run safety is required even for a sole writer (hazard 2).** The engine must record each
  extent's completion durably before any later transaction can reuse that extent. Then a re-run
  skips recorded extents without consulting the free-space btrees, and only the one extent that
  was in flight at a failure is decided by EMPTY/FULL. That decision is safe, because nothing ran
  after its transaction. One extent per transaction, then a log force, then the durable progress
  record, then the next extent. A batch of extents in one transaction is not safe: the batch's own
  refill can reuse an extent freed earlier in the same transaction.
- **General fix for more writers: explicit, case-specific acknowledgments.** Each node publishes,
  in its own heartbeat record, that its incarnation has installed the freeze for case (slot,
  victim epoch, pub_seq). It publishes after installing, and the freeze is retained until it sees
  durable completion. A failed table read is never an acknowledgment. A missing acknowledgment
  means wait or fence the node, never proceed on a timeout. A joiner's registration must not be
  able to miss a concurrent OPEN publication.
- **Holding the AG grant for the whole case** protects only while the completer lives. The
  argument that a dead completer's grant outlives every peer's next scan (12 s) is a timing
  argument, not a proof. Holding works as a barrier only if the protection survives or transfers
  across the completer's death with no unlocked interval.
- **Skipping the manifest re-check after OPEN is correct.** The OPEN record proves the check
  passed, that the images and the list are durable, and that clearing the dead node's grants is
  authorized and may already have partly happened. So the check runs before the OPEN publication
  (`v5_rman_prepurge_check`, site `obl-publish`), and later passes skip it once the case has
  reached OBLIGATIONS_DONE. The CAW purge in the OPEN branch must be resumable: it re-scans
  idempotently on every pass and is marked done only after its flush.
- **The same crash window exists without obligations.** A retry after the ordinary step-1 purge
  (a flush failure, or the replayer's death before GRANTS_RELEASED) runs the manifest re-check
  over grants the purge already cleared, and quarantines a completed recovery. It needs a
  release-authorized state of its own.
- **Overlapping cases:** the freeze is the union over open cases, and acknowledgments and proofs
  stay per case. Overlapping extents across cases need explicit validation.

## Tests the flip needs (same build, test-only switches)

- Feature off: the refusal, as today. Feature on with a sole writer: completion, no quarantine.
- A deterministic reuse race on both transports: hold back one node's freeze installation, free
  extent X, have that node allocate exactly X, then force (a) a same-process re-run and (b) the
  completer's death. The positive control must show the double free, and the fix must refuse or
  skip X. The oracle is that no extent owned by a live allocation is also free. "Recovery
  completed" or "no EIO" is not an oracle.
- The completer's own refill reusing a freed extent (force btree growth and a low AGFL), then a
  re-run.
- A crash at every persistence boundary, from the image flush to the heartbeat zero, including
  every prefix of the purge scan.
- A successive completer's death; overlapping cases on one AG; a join racing the OPEN
  publication; heartbeat writes succeeding while table reads fail.
