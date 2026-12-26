---
name: compiled-release-stall-lap-and-build-traps-stall-timelines-lock-waiters-queues-and-objtool
description: Assorted 0.90.138 lessons: stall timelines, slow paths, waiter polling, lost-grant laps, LSN compare, queue files, splice edits, objtool, issues
metadata:
  type: feedback
tags: [compiled, stall, lap-queue, release, locks, build]
---

Assorted tail with no single topic: lessons from release, stall, lock-lap and build work (mostly 0.90.138), grouped by what they share.

## Stalls: read the timeline and a healthy lap before theorising

**Line up every node's longest op** (`technique-line-up-every-nodes-longest-operation-by-start-and-end-before-blaming-the-node-that-stalled-longest`). `path_fenced_return` at 16 nodes failed on one survivor's 33.0 s stall while the other 14 stalled 19-21 s; it read like one node held 13 s longer by recovery. On one time line from each `load_<node>/ops.log` (start ms, end ms, operation), all 15 resumed within a second of each other, 27-28 s after the cut. The long one had begun 2.4 s before the cut (a lock directory all 16 nodes take in turn) and got its turn 3 s after the others.
- Take each node's longest operation; print start and end relative to the fault (`links.log` has the moment of the cut). Outage is cut-to-resume, the same for every node; a row's stall figure is the operation's length, which also counts queueing before the fault and after it.
- Same end on every node: the known detection-and-fence time. Later end on one node only: something held that node; it needs its own look.
- Say in the defect record which it was. Two records can describe a survivor stall over 30 s (slow detection, slow replay); the time line decides.

**Take the slowest op of a PASSING lap apart first** (`technique-take-the-slowest-operation-of-a-healthy-lap-apart-before-reproducing-a-rare-stall`; 16 nodes, net/mesh, renames between two shared directories). One rename in a suite run took 30.8 s; the suite keeps no debug lines, so its logs named no lock. A theory from reading the lock manager (a renamed wait loses its queue place) cost most of a session and was wrong. A lap that had PASSED hours earlier with debug lines on held the answer: its slowest rename (11.5 s), split into lock waits, showed both directories granted exclusively, given up mid-commit to wait for an allocation group, and queued for again. The stall is that round repeated.
- `python3 tests/samefile_rename_trace.py <evidence> <arm> [count] [events]` prints every grant of the two directories inside the operation and what the lock's master saw. More trips than the op needs = the fault.
- Test a theory first against lines the code cannot avoid printing (a pr_warn on its path); their absence in the failing run ended the wrong theory in one grep.
- A workload line naming a slow op needs its start on the kernel clock (`start_mono=` in stampio.py) or it cannot be placed in the kernel log.
- "Two operations end at the same moment the others stop" means starvation (a loop losing to the others each round): look for a place that gives locks up and queues again, not a lost message.
- Trap beside it: a queue file written while the rig is busy is not parsed until launched. `WAVES="11:0 3:14"` (value with spaces) is refused by `tests/lap_queue.sh` ("names a script that is not executable"), and a used label aborts. Check both when writing; use commas inside values.
- Pinning locks across a wait: pin every inode of the set or none. Pinning only the directories leaves the relock waiting for the file, and a peer holding a lower-numbered file while waiting for the pinned directory closes a cycle.

**A fix proven on the failing lines can leave the slow path** (`trap-a-fix-proven-on-the-failing-lines-can-leave-the-slow-path-that-made-them-fail`; 16 nodes unmounting together, network lock manager). Three nodes left uncleanly with 2, 8 and 18 releases unconfirmed. Their logs proved a cause (asks put off, a wait that ended too early); both corrections passed unit laps with ONE pending release each and were queued for the rig as complete. The same line (`P-RELALL-ACK-BARRIER`) on the PASSING nodes showed waits of 7 to 18 s with 250-850 releases pending, against at most 5.8 s on the last good build. Re-sends went at about 50 a second, so a node with 1,500 pending would still have hit the 30 s ceiling and left uncleanly with both corrections on.
- When a cause is proven from failing nodes, extract that line for every node and workload of the run, and the newest passing run on the previous build, and compare. A passing node near the limit is the next failure.
- A unit lap for a queue or re-send needs hundreds of items as well as one: `tests/tauth/depart_ask_view_test.sh`, lap `many` (240 releases, 4 s against 19 s).
- In the simulated mesh (`tests/tauth/dlm_mesh.h`) a node's tick thread re-sends all the time; a real departing node has joined that thread. Hold it (`tick_hold`) or the control passes.
- The mesh does not model the master's request workers, which hold a departing node's releases back 300 ms to 2 s to write them in one commit (`lock_rx_depart_gather_ms`); any departure re-send rhythm must be slower than that gather, or each copy makes it longer.
- Related: [[trap-a-correction-made-from-a-review-opens-its-own-hole-review-the-corrections-again]].

**Polling old waiters more often made waits longer** (`trap-letting-old-waiters-poll-more-often-through-the-contended-mutex-makes-waits-longer`; 16 nodes, 64 processes on two fcntl locks held 2 ms a turn, `tests/member_churn_load_lap.sh CHURN=none`, lapq_mko4 and mko7 line 2, 2026-12-24).
- Symptom: one waiter passed over up to 455 times, 24 to 47 s. It looked like unfair polling (sleep grows with every try), so the first fix let old waiters look more often: 54 and 65 s, a third of the operations. Each look took the cluster mutex the unlocking node also needs.
- Cure: an existing switch, off by default, `cplock_peek=1` (the look reads other nodes' records without the mutex): 3.0 s, most operations of all arms.
- `cplock_queued=1` (arrival order for the same mutex) sounded like the obvious remedy and stopped the load on all 16 nodes in 4 of 4 arms.
- When waiters starve, ask what a look COSTS and who else needs what it takes; more looks help only when a look is free.
- Before writing a fix, run every existing switch of that path ALONE as an arm (module parameters need no build); one 75 s arm each would have named the cure before any code. Give each new idea its own arm beside the old way and the switches.
- A lap line naming its own COUNTERS must include the NEED counter, or the verdict is VACUOUS however good the run was (the churn lap adds it itself now).

## Laps and coherency: forcing the case that can fail

**Lost-grant control on net/mesh** (`trap-a-lost-grant-control-on-net-mesh-shows-nothing-unless-the-holder-is-its-own-lock-master`). A directed lap held a release between its commit and unlock and let a task of the same node ask again (`tests/release_window_lap.sh`). The control was expected to lose the grant every round; on net/mesh it lost it in 2 of 9 rounds, never on a file.
- Why: an inode's lock master follows from its number (hash over the ledger's pages), so on two nodes half the inodes are mastered by the peer. The holder's own master answers a repeated request with the grant as it stands, same generation, and the unlock takes it. A remote master numbers the grant anew (so does disk/caw); the unlock names the old number and is refused (`P6G-STALE-RELEASE-SKIP rel_gen=630 cur_gen=633`). The lap passed for a reason unrelated to the fix.
- Have the lever's log line print `mxfs_v5_dlm_inode_master_self()`, repeat the arm until enough rounds were on a holder-mastered inode, and count those rounds in the RESULT line. Same for fixed arms: a pass on remotely mastered inodes proves nothing. On disk/caw expect the control to lose nothing, and say so instead of calling it exposed.

**Never compare a block header LSN with a local log item's** (`trap-an-lsn-in-a-shared-block-header-belongs-to-the-last-writers-journal`). Each node has its own journal and they do not advance together; agf_lsn, agi_lsn, bb_lsn are the last writer's. After a cold read, comparing with this node's `bli_item.li_lsn` says nothing: with the peer's journal ahead, a committed change that never left memory reads as written. `mxfs_buf_is_undestaged` did this for AG metadata and dropped a free from the bnobt/cntbt while the AGF kept it (chk_mxfs: AGF freeblks one more than the BNO tree). The directory twin had been fixed for the same reason long before; the AG one was left.
- Ask "has this buffer unwritten local changes?" as `b_mxfs_logged_seq != b_mxfs_written_seq`, never by LSN. When one predicate is fixed for a cross-node reason, check its siblings in the same file.
- Finding such damage from a volume and logs (under an hour, no reproduction): `tools/mxfs_ag_space_audit.py --img <image> --xfs-off <chk_mxfs -v xfs_data_offset> <agno>` names the block with no owner or two (a leaked block = a free reached the AGF and not the trees). In node kernel logs look for `P-READ-OVER-UNDESTAGED` with an AG-metadata `ops=`; its `last_staler=` names the function that threw the content away. To keep the volume, see [[trap-a-reflink-copy-of-a-served-lun-image-makes-scst-reads-fail-as-hardware-errors]] first.
- Lap design: two nodes churning their own files in shared directories almost never share free-space blocks (each allocates in its home AG; 9 cases in 165,000 decisions). Having each node remove the OTHER node's files, in alternating time slots with fsync between operations, met the case thousands of times a minute (`tests/lib/shared_ag_churn.py ... <slot ms>`, `tests/foreign_lsn_reclaim_lap.sh`).

## Files, builds and release steps

**Never write a lap queue under a used label** (`trap-writing-a-lap-queue-under-a-used-label-destroys-the-old-campaigns-queue-file`). Writing `/mxfs/evidence/lapq_srk1.queue` for a new lap overwrote the queue file of a same-label campaign from seven weeks earlier. `tests/lap_queue_after.sh` and `tests/lap_queue.sh` refuse a label whose `lapq_<label>.log` exists, but run after the queue file is written, so the refusal is too late. A queue file is evidence (header holds hypothesis and pass conditions written before the laps; the `.log` keeps only commands and bounds). Three-letter labels with a number are nearly all taken (thousands of campaigns).
1. `ls /mxfs/evidence/lapq_<label>*` must find nothing.
2. Create with exclusive mode: `open(path, 'x')` in Python or `set -C` in bash; never `'w'` or `>`.
3. If it happens anyway: rebuild the laps from `lapq_<label>.log` (`QUEUE lap=N starting bound=Bs ... cmd=[...]` gives every bound and command in order), say in the file it was restored and what is lost, and point at where the campaign was graded.

**Splice edits anchored on a repeated line** (`trap-a-splice-edit-anchored-on-a-repeated-line-pastes-a-block-twice-and-bash-n-passes`). `scripts/release.sh` was edited to run platform checks side by side; the new block was joined to the rest at a line occurring twice (`(cd "$OUT" && sha256sum ...`), taking the first. Lines 97-141 were pasted a second time in the build step.
- Symptom: the next package build, 18 hours later, compiled everything, built all three packages, then failed `dist/0.90.138 does not match its SHA256SUMS` (the line writing SHA256SUMS had moved behind a check that reads it; the packages were fine). `bash -n` passed, as did reading only the changed hunk.
- A scripted edit asserts `s.count(anchor) == 1` for every anchor, including where old text resumes. After editing a build/release script, run the edited path once then, or the first run falls on the release.
- Finding it: compare the numbered runs of the file (`L[179:195] == L[96:112]`), delete the copy; do not hand-write the checksum file.

**Clean `make modules` can link an object objtool never rewrote** (`trap-clean-make-modules-can-link-an-object-objtool-never-rewrote-and-every-load-panics`). In /src/mxfs (NFS mount with clock skew) `make modules` ended rc 0 with no warning, yet `xfs_mxfs_pubob.o` went into mxfs.ko without objtool's in-place rewrite: 37 of 2570 static-branch sites still held the compiler's `jmp` instead of a no-op; srcversion and vermagic were right. Every load with `dyndbg=+p` (every rig prep) hit `kernel BUG` in `__jump_label_patch` from `ddebug_change` in `load_module`; the guest panicked and rebooted. The lap looked like a hung prep: last line "PREP STEP 3 form (module load and mount)", the ssh to the rebooted node never ending. Why the write was lost is unknown; the next full build of the same tree was whole.
- Run `tools/ko_jump_label_check.py <file.ko>` on any module before it is pinned or deployed by hand. `tests/lap_queue.sh` refuses a `#@module` that fails it and `scripts/queue_build_module.sh` fails the build; hand-run `make modules` has no such check.
- Prep stopped at "form (module load and mount)" more than a minute: read the tail of /mxfs/evidence/netconsole.log first; a panic there is the answer, not a slow mount.
- A panic in `__jump_label_patch` / "unexpected op" during `load_module` is a bad build, not a filesystem defect: check the file before filing. Name the object with `nm -n` on the .ko around the reported .text offset.

**Run the guard audit before freezing a build** (`trap-a-fix-that-adds-a-single-node-guard-fails-guard-census-on-every-release-board-run-the-audit-before-the-freeze`). The first board of 0.90.138's release run failed `guard_census`: fixes since the last boards had added two `mxfs_v5_dlm_is_single_node()` tests and grown a third function's, unclassified. All 18 release boards run that row, and the next was minutes away.
- `python3 tools/sole_survivor_audit.py --check` (source only, seconds). The other source audits of a build are in `tests/full_verify.sh`.
- Classify: read the guard, then `--classify "file::function" <epoch|durable|recovery|instrument> "<reason>"`. The tool rewrites `tests/criteria/sole_survivor_sites.json` in place and boards read it, so classify into a copy with `--inventory <copy>` and rename it over the original.
- A run already failed on it is evidence about the inventory: `criteria.py amend guard_census --at <config> --iso <stamp> --detector-defect "<what was read>"`. The cell still needs a pass on the build: `tests/queues/guard_census_2_tcp_direct.queue` through `tests/lap_queue.sh` is that one row on two pool VMs.
- Never re-baseline without reading the guards; a guard that skips durable work is a real defect.

**A GitHub issue fixed in the tree still has to be answered** (`trap-a-github-issue-fixed-in-the-tree-still-has-to-be-answered-check-who-wrote-last`). The user asked whether all issues were resolved. The kernel 7.3 build failure (#5) was fixed, tested on two nodes and in the CHANGELOG, but nobody had replied: the reporter asked "Do I something wrong?" 32 days earlier; the only comment was another user's. Earlier sessions read it and moved on because the code was done.
- Fixed in the tree, answered, released are three states; say which. "Fixed" to a reporter means a release they can install.
- Reply when the fix is tested, not when it ships: what broke, that it is not the reporter's mistake, what was tested, that it is in the next release, what to do until then. Post again and close when released.
- Find forgotten ones: `gh issue list --state open --json number,title,comments,updatedAt`; look for no comment, or last comment not `sshoecraft`'s.
- Before quoting a test, open its result (`/mxfs/evidence/packaged_round/<run>/run.log`, `RESULT PASS`) and note the build. A test on an earlier build of the same version is repeated on the release packages before closing (`tests/platform_kernel_round.sh pve92 <kernel>` for a kernel no release claims).
- Replies are impersonal, no "we", "us", "our" (CLAUDE.md, RULE: GITHUB ISSUES NEED NO APPROVAL).
- Related: [[compiled-release-procedure-banner-table-and-ship-on-pass]].
