---
name: compiled-review-corrections-controls-and-local-race-test-coverage
description: Proving lock-protocol fixes: cold re-review of corrections, controls built by removing one, multi-process load, probes that hide waits
metadata:
  type: feedback
tags: [compiled, review, test, dlm, control, inode-lock]
---

How a lock-protocol change gets shown correct: passing runs did not expose faults that a cold review, a control, or a multi-process load did.

## Cold review by a fresh agent
From `technique-cold-agent-review-and-lap-probes-that-hide-the-wait` (CAW `claim_pending` work):
- A fresh agent replaces a refused consult. Astra (429) and Fable (400) both had no credit. A general-purpose agent given only the file, the goal and five named areas to attack (interleavings, every other reader of the record, lost answers, error exits, retry budgets), told to verify each candidate in the code, found six real holes the author's own diff review had missed: identity of a re-read record told by lineage alone; a record left behind on a *successful* exit; an obligation discharged against the wrong record; a wait that ignored the caller's deadline. Laps that raced the happy path had already passed.
- Do it before the first long suite, not after.
- A new on-disk state must be checked against every reader, the recovery manifest first. A lock record that lookups skip but the fence-time manifest collects makes the replay's live check report a mutated authority, which is terminal.

## A correction from a review is new code
From `trap-a-correction-made-from-a-review-opens-its-own-hole-review-the-corrections-again` (0.90.138, `dlm/dlm.c`; corrections of review findings in the lock manager opened 3 new HIGH holes):
- A cold review found five faults in a protocol change; the corrections compiled, passed the whole unit sweep and four clean runs on real nodes. A second cold review, given only the corrected code, showed that the smallest correction (a record that follows its lock's new generation) let the end of a wait give the lock back under the task that had just received it, and that the rule itself left the shared ledger naming a holder nobody could remove. Both were then reproduced in one lap each.
- Again, on the build about to be released: a review had rated one finding "delay only, up to 1 s". It was corrected by a signal that told the waiting task to ask again. Unit sweep, 4- and 16-node runs and the release build all passed. The next cold review showed that with a master that answers later than the pause between two tries, every answer comes for the request before: the task never gets the lock and nobody else does either. Reproduced in the unit mesh with a fixed 1.5 s delay on the master (12 requests in 10 s, no lock); without the signal, 2 requests. The correction had no lap of its own, which is why nothing showed it.

What to do:
- Freeze the tree again and give a fresh agent the corrections, asking "does each one close its finding, and does it open another?". Do it before the build that goes to the rig, and before the packages.
- Before a release, leave a finding whose worst case is a short delay alone and record it. A cure that ends or restarts somebody's wait can cost far more than the delay.
- Write two laps per correction: one for the fault it closes, one for the state it now keeps in step (who else reads or ends that record?). A correction without a lap is not tested, whatever else passed.
- Anything that makes a waiter ask again: test with a slow answerer. `rx_delay_ms` in `tests/tauth/dlm_mesh.h` delays every message to one node by a fixed time, in order.
- A correction without a switch still gets a control: compile the test against a copy of the source with only that correction taken out (`tests/tauth/without.py`).
- Static functions whose fault needs a thread order: compile the source into the test and drive the function by hand (`tests/tauth/rel_list_test.c`).
- Related: `trap-a-control-arm-with-inverted-checks-exits-0-when-the-fault-appears`.

## Controls built from today's source
From `technique-build-a-tests-control-from-the-current-source-by-taking-one-correction-out`:
- Controls kept as copies of an older source (net_names/no_ids, no_claim ...) go stale: a later correction covers the same fault, the control stops showing it, and nobody can say which part is still needed.
- Give every correction without a switch an entry in `tests/tauth/without.py` (old text, new text). The lap script builds the control from the source as it is now; a text no longer found ends the run with exit 3.
- Mark the one check that must fail with `[fault]`. The script requires: corrected source passes; the control fails there and nowhere else. A control failing for another reason is then seen at once.
- When a control stops showing its fault after a new correction, the new one covers it too: take both out in that entry (happened with `cancel-own`).
- One-shot sleeps (`dl_inject_*_gap_ms`) put where the race window is make the thread order certain in both arms.
- A recall handler in a test mesh must not give a lock back before its task has woken (`recall_release` in `dlm_mesh.h`): the filesystem defers it, and the test reports a fault that is its own.

## One writer per node never shows a local race
From `trap-one-writer-per-node-tests-never-show-a-local-race-on-a-fresh-grant` (0.90.138):
- Every board, the integrity suite and the directed lock laps passed, yet three nodes with four processes each appending numbered lines to six shared files lost acknowledged lines in every 60 s run, on both lock managers, with no error and no fault line. The first task to get a file's lock installs the mode before it has read the inode again; the fast path let a second local task in on the mode alone, and it worked on the old size and pages. One writer per node can never reach that, and nearly every multi-node test has one.
- A change to the inode lock path is not tested until it has run with several processes per node on the SAME regular files: `tests/member_churn_load_lap.sh` (`CHURN=0` for no membership change), workload `tests/lib/shared_append_load.py`.
- Its oracle beats checksums: a lost line names its writer and time. `tests/lost_append_window.py <evidence> <arm>` merges every node's kernel lines about that inode around the loss; the cause was readable in one screen.
- Zeros inside the file: right size, stale page. Lines gone without a hole: stale size. `P34F-RELOAD-DIRTYDATA-SKIP` with `vfs_size` one record past the old size is the signature of a local task that wrote before the reload.
- Run the no-fault control early: the loss was first blamed on nodes joining and leaving, and `CHURN=0` disproved that in one lap.
- Editing a lap script in place while a queue runs it spoils that lap (bash reads by offset: "syntax error near unexpected token"). Write a new file and rename it over the old one.

## Lap probes that hid the wait being measured
From `technique-cold-agent-review-and-lap-probes-that-hide-the-wait`:
- `virsh destroy` can return after seconds; a peer started after it may find recovery already over. Start the peer's operation first, then kill.
- A shell whose working directory is on the filesystem looks at that directory when it starts any command, so `t0=$(date ...)` itself blocked on the lock and the wait read as 0.2 s instead of 19 s. Read `/proc/uptime` with the `read` builtin.
- `echo 2 > drop_caches` once leaves recently used dentries, so their inode locks stay held; four passes let go.
- A repeat lap on the same guests keeps the old dmesg: cut from the LAST start mark, not the first.
