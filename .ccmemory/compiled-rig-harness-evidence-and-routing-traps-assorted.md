---
name: compiled-rig-harness-evidence-and-routing-traps-assorted
description: Assorted rig traps: evidence reading false zeros, vacuous A/Bs, DLM routing judges, window/lock/fixture traps, lap-queue module pinning, hand-off REA…
metadata:
  type: feedback
tags: [compiled, traps, rig, harness, evidence, dlm, assorted, lap-queue, build, locking]
---

Assorted group (no single topic; merge of two assorted articles): lessons from 2026-11/12 rig, harness and evidence work, grouped by theme. Absorbs `compiled-lap-queue-module-build-pinning-and-lock-hand-off-read-traps` (part "Lap-queue module identity and hand-off READs" at the end; that article was itself split out of [[compiled-harness-assertions-must-target-the-property-not-the-gate-snapshot-or-downstream-effect]]).

## Evidence reading: false zeros and mis-attribution

### Timestamps must be read, not guessed `trap-record-and-queue-timestamps-guessed-instead-of-read-from-date-u`
A defect record's appended entry and a lap queue's "Written ... before any lap runs" line are evidence: the grader orders them against lap starts to prove a READ was written before its laps. A time typed from memory is a fabrication even when close.
- Session 141 left a "05:1xZ" placeholder in lapq_rcb1's header, fixed after the re-insert. Session 142 wrote "Written 2026-11-07 from 06:05Z (date -u read then)" in lapq_rab1's header with no clock read (actual 05:33-05:35Z) and stamped two defect-record appends "05:5xZ" (actual 05:44-05:46Z). Corrected: queue edited before insert; records by a CORRECTION append (defects.py appends cannot be edited in place without --replace of the whole field).
- Put `date -u +%FT%TZ` in the same Bash call as the write it stamps (or the call just before) and copy the printed value. A file mtime (`ls --time-style=full-iso`) is also a clock reading.
- Never write "(date -u read then)" unless the reading is in the transcript. A wrong stamp already in a record gets a CORRECTION entry naming wrong and real stamp.
- Queue-file comment continuation lines must start with '#': tests/lap_queue_insert.sh refuses a line without a numeric bound ("REFUSED: queue line has no numeric bound").

### Kept row kernel logs are gzipped `trap-board-row-kernel-logs-are-gzipped-plain-grep-reads-zero`
A row run with `MXFS_KEEP_ARTIFACTS=1` keeps `tests/evidence/run_<row>_<run_id>/` with `kernlog_test1.gz`, `kernlog_test2.gz`, `test1`, `test1.raw`, `test1.rc` and the same per node; no file is named *kmsg*, *dmesg* or *klog*. `grep -E 'BUG:|Oops|...'` reads compressed bytes and returns 0, looking like a clean integrity sweep. 2026-11-06 (lapq_wmm3's five rows): first sweep said hits=0 per row; `zgrep -a` found 10 `Call Trace` lines (all MXFS instruments' own dump_stack: P123-DIRFENCE-SKIP, P4ST-ENOENT-STACK, P142-BWORK-STALE; no fault).
- Sweep with `zgrep -a` (or `zcat ... | grep -a`) and print each log's line count first so an empty/unread log shows.
- The kernlog spans the node's boot up to the row, so it is cumulative: earlier laps' lines (deliberate shutdown, fence) appear in every later row's copy; read each hit's timestamp against the row's window.
- A `Call Trace:` is not a fault by itself; read the 6 lines above: an `mxfs: P...` line plus `dump_stack_lvl`/`dump_stack` frames is an instrument printing its stack.

### First board row's log carries the previous queue's tail `trap-first-board-rows-kept-log-carries-the-previous-queues-tail-on-a-handed-over-pool-vm`
When a queue's `#@pool` takes VMs the previous queue left running (inside tools/vm_pool.sh's 600 s release grace) and the board prep does not restart them, the first row's kept log (`tests/evidence/run_precond_readiness_<run_id>/kernlog_<node>.gz`) holds the node's whole ring including the previous queue's last rows.
- Seen 2026-11-06 grading lapq_wrp4 (run 20261106T212058Z-g2, board started 21:20:58Z): `tools/run_kernlog_sweep.py` reported 1 `did not reconnect within 2000 ms -- declaring dead` and 2 `P-PR-FENCE` lines in precond_readiness (a row that kills nobody). Timestamps 21:19:23-28 fell inside lapq_wrp3's crash_audit row (85 s, ended 21:20:31Z), which kills a node on purpose and keeps no run_ dir. test1 ran both boards without restart.
- Risk: a READ like "no declared death or PR fence outside the rows that kill a node" reads violated, or a real hit from the previous run is charged to the wrong build.
- Compare every sweep hit's `[date]` with the run start (run_id or console `=== run @ ... ===`); a hit before it belongs to whatever ran then: find that queue's row by walls (console `[Ns/Ms]`, evidence dir mtime). A READ should declare pre-start hits out of scope, or the queue should restart the pool VMs before its board.

### Bash tool grep is ugrep `trap-tool-shell-grep-is-ugrep-and-refuses-complex-patterns-silently-under-2-devnull`
In the Bash tool on clyde `grep` is a shell function wrapping ugrep 7.8.4 (`type grep` -> function; `command grep` is GNU grep 3.11). Not exported, so scripts the tool launches (`bash -c`, harnesses, lap queues) use /usr/bin/grep.
- 2026-11-06: `grep -a -o -E 'P958-[A-Z-]+[^|]{0,140}' dmesg.txt` and `grep -rh -a -o -E '(variant|...)[^ ]*[= ][^|]{0,160}'` printed `ugrep: error: error at position N ... exceeds complexity limits` and matched nothing (negated bracket with large bounded repeat expands to a UTF-8 automaton too big). Under `2>/dev/null` this is a silent 0.
- Use `command grep` or `LC_ALL=C` (both worked) for bounded repeats/negated classes. A count or "no matches" feeding a defect disposition must come from a grep with visible stderr or be re-run with `command grep`. zgrep worked (runs /usr/bin/grep).

### integ-soak: writer counter vs reader verdict `trap-integ-soak-per-node-counter-line-is-its-own-count-the-verdict-is-the-reader-line`
2026-11-06: a session grepped only `INTEG soak-names` and `INTEG soak-counter` lines; from `INTEG_SOAK_COUNTER ok=228742 ... ok=238468` it reported "counters exact" and "no data lost" to the owner and into a defect record.
- `INTEG soak-counter node=X ok=N` is that node's own increment count. The verdict is the reader's line `INTEG soak reader=<node> ... INTEG_SOAK ok= missing= stale= ...` (node/stampio.py verify-soak).
- Same runs showed lost updates: CAW stale=68667 missing=74026 of 968972; TCP stale=221434 missing=233694 of 467210. Critical defect D-POSIX-AND-FLOCK-LOCKS-ARE-NODE-LOCAL-TWO-NODES-HOLD-ONE-EXCLUSIVE-LOCK, caught by the defect session, not the reporting one.
- Read an integ-* verdict from verifier lines (`INTEG <wl> reader=` / `INTEG_VERIFY` / `INTEG_SOAK`) and integrity/integ_summary.py's 'blocks failed' column, never a writer's ok=. Before "no data lost", show the verifier's missing/torn/stale/foreign/gone fields.

## Vacuous A/Bs and routing changes

### A later default routes an A/B around its path `trap-a-later-default-can-route-an-ab-around-the-path-it-tests`
lapq_spl1, 2026-11-06: splice A/B for D-PRE65-SPLICE-READ, six laps on Debian 12, ~7M splices each, all CLEAN, measured nothing. `xfs_file_splice_read` (pal/linux/xfs_file.c) checks `withdraw_read_recheck && m_mxfs_clustered` BEFORE reading `splice_read_iolock_once`, returning through `->read_iter` alone. `withdraw_read_recheck` had become 1 by default hours earlier (another defect's fix, lapq_wrp3) and a one-node MXFS mount is clustered (m_mxfs_clustered set wherever the v5 DLM starts). Both arms took the single acquisition; the double-lock path never ran. The queue READ predated the flip, the switch read back correctly (once=0/1), verdicts were well-formed.
- Before an A/B READ, read the function top-down to the branch under test, list every earlier `if` that can return first with its CURRENT default.
- Validity witness = a counter on the path itself (spl2 added `splice_wrapper_lock_n` / `splice_read_iter_n`; VALID control requires > 0), not the switch's read-back.
- When a fix's default flips, grep other switches behind the same early branch and re-check their queued A/Bs.
- Install probe also lied: `grep -c name` over the .ko counted string literals, read "both"; undefined symbols (`nm -u`) are the imports. Build checks' `kcompat <krel>:` probe lists (scripts/vm_kbuild_check.sh consoles) say which kcompat branch a kernel compiles.

### DLM request routing must be mirrored in every page-ownership judge `trap-dlm-request-routing-change-must-be-mirrored-in-every-page-ownership-judge`
0.90.138, dl_depart_route_around, D-SURVIVOR-LOCK-REQS-TO-A-DEPARTING-MASTER-WAIT-OUT-ITS-TEARDOWN. The switch changed request routing (`mxfs_dlm_resource_master` -> `dlm_page_route_master_locked`: a departing member's pages go to their owner over the view without it). Three places in `dlm/dlm.c` still judged ownership by another mapping and defeated it:
1. `dlm_page_ensure_mine` compared `dlm_page_owner` (plain view mapping, still naming the departing node until GOODBYE) with local node, so the survivor parked every request routed to itself (`P960-PARK-NOT-OWNER owner=<departing>`) BEFORE `dlm_page_acquire`, the only path sending FREEZE_REQ. The departing node logged asks=0.
2. `dlm_page_handoff_owner` (hand-off scan, FROZEN receiver, `dlm_page_hand_to` target check) drops EVERY departing member from the modulo, re-homing most survivors' own pages; with plain-mapped requests, a scan in the announced window handed a survivor's page to the other survivor, the next request pulled it back, the scan froze it again (P-TAUTH-HANDOFF why=view-change, PREPARED back, FROZEN).
3. FREEZE_REQ acceptance (`dlm_page_owner(page) != sender` -> DEFER) on a third member (bootstrap node, UNOWNED page) refused the routed owner's ask (`P-TAUTH-HANDOFF-DEFER my_owner=<departing>`).
- When changing which node masters a page for requests, grep every consumer of `dlm_page_owner`, `dlm_page_master_locked`, `dlm_page_handoff_owner`, `dlm_owns_page_cb` and the FREEZE_REQ acceptance in dlm/dlm.c and make each agree or state why not. Fix: one helper `dlm_page_request_owner` (routing mapping, equal to plain with nobody departing).
- Test in `tests/tauth/stale_image_release_test.c` with TWO AND THREE members: on two, dropping one leaves one so all mappings agree and cases 2-3 cannot show (laps 18-19 two members, 20-23 three).
- Instrument first: park, DEFER and hand-off lines were already in the log; the unit test's log named the cause each time before any patch.

### rmap zap already covers fork copying file PTEs `technique-an-rmap-zap-already-covers-fork-copying-file-ptes`
A session wrote "known edge not handled: a fork() copying a file PTE concurrently with the zaps" into D-WITHDRAWAL-DOES-NOT-WAIT-FOR-READS-ALREADY-PAST-THE-SHUTDOWN-CHECK (pal/linux/xfs_file.c mxfs_withdraw_zap_pass) and the next planned to file it. Not an edge (correction recorded on that record, 2026-11-06):
- Zap is `unmap_mapping_range(mapping, 0, 0, 0)`: rmap walk of the file's vmas under `i_mmap_rwsem` (read), PTEs cleared under each PTE lock.
- `dup_mmap` (/src/linux/mm/mmap.c:1708-1819 on 7.3; kernel/fork.c on 6.8) write-locks parent mm and every parent vma (`mmap_write_lock_killable`, `vma_start_write_killable`), inserts the child vma into the file's tree under `i_mmap_rwsem` (write) IMMEDIATELY AFTER the parent's (`mapping_rmap_tree_insert_after(tmp, mpnt, mapping)`), then copies page tables (`copy_page_range`).
- Insertion before the walk: walk visits parent then child, clear and copy serialize on the parent's PTE lock. After the walk: parent PTEs already gone, no fault can refill (parent mm/vmas write-locked).
- File PTEs are copied at fork only for a vma with `anon_vma` or `VM_COPY_ON_FORK` (`vma_needs_copy`, mm/memory.c:1564-1586); MAP_SHARED file mapping without anon pages copies none.
- Before filing a "fork race" against a file-mapping zap, check whether it is an rmap walk (unmap_mapping_range / unmap_mapping_folio); insert-after is the kernel's guarantee (truncate relies on it). A zap walking a private list of mms/vmas or per-process table needs its own argument.

## Rig windows, locks and harness fixtures

### Window open must wait out the pool's release grace `trap-a-rig-window-open-meets-the-last-pool-queues-vms-sitting-out-their-release-grace`
2026-11-06, window intw4: harness/peer_window.sh waited 180 s after the gate opened for clyde to run no VM (twice ACPI's 90 s shutdown). The defect session's last queue (lapq_hrb1, '#@pool 2', default grace) left test1/test2 running idle; tools/vm_pool.sh release shuts a pool queue's VMs only after they stay unheld for its grace, 600 s default. The wait gave up at 180 s and released an 8 h window with no row run.
- A wait for "clyde has no VM running" must cover grace plus shutdown: 600 + ACPI 90 + destroy = 800 s (peer_window.sh now), or the last queue before the gate carries grace=0. Derive bounds from every step between predecessor exit and VMs off.

### A helper taking its own locks refuses its caller `trap-a-helper-that-takes-its-own-locks-refuses-when-called-from-the-run-holding-them`
2026-11-06, window intw3: harness/row.sh gained a node-prep step calling `harness/vmsnap.sh make`, which takes /tmp/mxfs_res.clyde.lock (bench lock), node locks and holds itself. The row already held all three; flock(2) on a fresh open of the same file in a child conflicts with the parent's open file description. make printed `VMSNAP_FAIL a bench is running: <the row's own pid>`; all four MeshXFS rows of an 8 h window died in ~4 minutes each. The step could not be exercised before the window (rows need clyde alone) nor in pieces.
- Before calling a harness tool from inside a run, check whether it takes a lock the run holds (`grep -n runlock_take\|runlock_nodes\|vmhold_take\|vmpool_take`).
- Pattern now: the tool accepts the holder's pid (`VMSNAP_ROW_PID=$$`) and only verifies each lock is held with a holder line naming that pid (harness/vmsnap.sh take_locks).
- A step that cannot run until a scarce window opens must be run once outside it in the same lock context: take the same locks in a shell, then call it (done for test11/test12 afterwards).

### Lap harness die() must undo fixtures `trap-lap-harness-die-must-undo-the-steps-fixtures-or-the-next-queued-lap-inherits-them`
tests/pve_pair_failover.sh withdraw-holder (lapq_dhr3, 2026-11-06, nested pair B): new guard `pause_alone` refused the first lap before its pause. `die()` printed `LEFT: ... umount /mnt/pvefail-bind there` and exited, leaving the bind holder mounted, conf armed and `mount_refuse_shutdown_sb` at 0. tests/lap_queue.sh started the next lap at once: `mount --bind` stacked on the leftover (`grep -c` read 2, "could not bind-mount ... '2'"), namespace laps failed the guard on the leftover bind. All eight step laps measured nothing; 13 minutes of rig time. The leftover switch value was read by the next lap as "the original" to restore.
- The guard counted MXFS *mount points* in /proc/mounts, so the step's own bind holder (second mount point of the SAME filesystem) failed it. Count filesystems: mountinfo field 3 (major:minor) against `mountpoint -d $MNT`, fstype after the ` - ` separator; the awk works under mawk, gawk, busybox.
- A LEFT line is for a human; a queue has none. Give the harness an UNDO (host + command) set as each fixture is created, run by `die()` before exit, cleared after the normal restore.
- Keep any original value a step overwrites in a host file (e.g. `/run/<step>_<name>.orig`, written only if absent) and restore from it.
- At a step's start, clear what an earlier failed run may have left (stacked binds, holder pid in /run) and log it.
- Never edit a harness while a queued lap executes it (bash reads incrementally); wait for the queue's next line.

### Namespace holder pins every mount existing at creation `trap-namespace-holder-made-before-other-mounts-stop-keeps-them-alive`
A mount-namespace holder (`unshare -m --propagation private sleep ...`) pins EVERY mount the host had at that moment. Seen: lapq_dhr4 lap 7 (tests/pve_pair_failover.sh withdraw-holder HOLDER=ns, nested pair B, 2026-11-06). The step made the holder, THEN pause_alone stopped the other resource's unit (mxfs-drbd@mxfs2, /mnt/shared2 on /dev/drbd1). Host-namespace unmount succeeded; the holder's namespace still had /mnt/shared2 so drbd1's MXFS superblock lived on:
- the unit's `drbdadm secondary` failed rc=11 (device in use);
- the one-shot global heartbeat pause (dl_inject_hb_pause_ms) landed on that mount and the lap withdrew drbd1 (`withdrawn_dev=drbd1`), voiding it.
- pause_alone read only `/proc/self/mountinfo` of the ssh shell (host namespace), passing: "its only MXFS filesystem (1 mount point(s): /mnt/shared)".
- Stop/unmount everything that must not be pinned BEFORE creating the holder; then check the holder's own `/proc/<pid>/mountinfo` for other MXFS filesystems by device number (field 3), not mount point. Any "which filesystems exist" check with namespace holders must read every relevant namespace's mountinfo.
- tools/mxfs_drbd_fence_self.py cmd_stop unmounts the FIRST remaining MXFS mount of the device (mxfs_mounted_on), so a rejoin's unit restart takes off ONE extra same-namespace mount (e.g. a single bind holder). A rejoin control with one bind holder rejoins and never exercises the shut-down-superblock cause; laps 5 and 9 printed OTHER with `bind=fail` and journal line `unmounted /mnt/pvefail-bind`. Use a holder in another namespace, or two or more extra same-namespace mounts.

## Lap-queue module identity and hand-off READs

Absorbed from `compiled-lap-queue-module-build-pinning-and-lock-hand-off-read-traps`: lap-queue module identity (which mxfs.ko a queue's laps actually run) and, loosely attached, how to write a READ for a lock-cost change.

### Building a new module while an unpinned queue runs
Source: [[technique-build-a-new-module-while-an-unpinned-queue-runs]]
- Situation: a running lap queue whose QUEUE START line has no `module=` note (no `#@module`, no build line, no MXFS_KO) deploys the TREE's mxfs.ko at every lap's prep. Rebuilding the tree changes what its later laps run. Chaining the new queue after it costs the whole run's wall (an hour for a 4-lap storm queue).
- Technique (2026-12-04, session 70, nsx1 running on CC44FBA9...):
  1. Build only while the running queue's lap is past prep (NCL_SOAK_START or the harness's equivalent, minutes before the next prep); check its console.
  2. Find the saved copy of the build it runs: `for f in /mxfs/evidence/modules/*.ko; do echo "$(modinfo -F srcversion $f) $f"; done | grep <srcversion>`.
  3. Compile-check the edited object alone first (does not touch mxfs.ko): `make -C /lib/modules/$(uname -r)/build M=$PWD dlm/dlm.o`.
  4. `scripts/queue_build_module.sh` (takes the build flock, saves the copy, prints `ko=<path>`), then at once `cp -p <saved old .ko> mxfs.ko.restore && mv mxfs.ko.restore mxfs.ko` and confirm `modinfo -F srcversion mxfs.ko`.
  5. Pin the new queue to the new copy with `#@module`.
- Why `cp -p`: it keeps the old file's older mtime, so the next `make` sees the objects as newer and relinks. A plain copy gets a fresh mtime and make would silently keep the old module in the tree.
- Check afterwards: the running queue's next lap prints the deployed srcversion (e.g. NCL_DEVICES ... srcversion=); it must still be the old one.

### A queue's build line compiles when the lock frees, not when the queue starts
Source: [[trap-queue-build-line-compiles-the-tree-when-the-lock-frees-not-when-the-queue-starts]]
- Trap: a queue whose line 1 is `scripts/queue_build_module.sh` waits for the shared host-load lock (a storm lap elsewhere holds it exclusively 15-25 min), and only then runs `make`. Any source edit made in between is compiled into the queue's module. If the edit is half-done the build warns, the RESULT is FAIL, nothing is pinned, and every later lap deploys the tree's mxfs.ko, an intermediate module the queue header never described.
- Evidence (twice in consecutive sessions, 2026-12-04): lapq_rga1's build compiled pal/linux/kern.c between two edits (warning: unused variable), and the next build reused that kern.o because its mtime was newer than the edited source. Then lapq_wrx2's build waited 652 s behind a storm lap and compiled dlm/scsipr.c with a helper written but not yet called (srcversion 174CA4533FA6D0E654B4E22, -Wunused-function); in that module the consumers already refused fence kind 23 while the producer still minted it. wrx2 had to be cut (tests/lap_queue_cut.sh) and re-queued.
- Apply: when the module is already built, pin it with `#@module /mxfs/evidence/modules/mxfs_<ver>_<sha>.ko` in the queue file and no build line (check srcversion with `modinfo -F srcversion`). If a queue must build, edit no module source until its line 1 RESULT is in the queue log. After a build that compiled a file mid-edit, `touch` that file before the next build: make compares mtimes, and an object compiled from old text can be newer than the edited source.

### A cheaper lock hand-off raises the hand-off rate
Source: [[trap-cheaper-lock-hand-off-raises-the-hand-off-rate-so-per-op-cost-falls-less]]
- When a change makes each hand-off of a contended cluster lock cheaper (fewer ledger commits, shorter master wall), the two contending nodes hand the lock back and forth MORE often per unit of work. A READ predicting the saving per workload operation under-reads the mechanism, and a frozen threshold can fail on a fix that works.
- Observed (lapq_wrx3 quiet pair, 2026-12-04, D-2TCP-NOINO-SOAK-OPS-STALL-OVER-30S-WITH-LOCK-TIMEOUTS-ON-THE-SHARED-DIR, cplock_wr_ex), the soak's counter file:
  - commits per hand-off: control G/B = 6677/6673 = 1.00 (two commits per hand-off), fix 3/7829 = 0.0004 (one): the mechanism held exactly;
  - counter increments per hand-off fell from 11.1 (74099/6673) to 8.5 (66824/7829): the lock changed hands 30% more often per increment;
  - transitions per increment fell only 34.9% (0.180 -> 0.117), so the frozen ">= 40% per increment" clause was NOT MET; by the disposition rule the default stayed off.
- Apply: predict the per-hand-off quantity the change acts on (commits per hand-off, master wall per hand-off) and grade the defect's outcome (stall length, worst op) separately. If a per-op or total-load clause is wanted, size it from the per-hand-off saving MINUS a hand-off-rate rise, or measure the control's hand-off rate first; do not assume the hand-off count stays fixed. After a miss, a new READ written before new laps may restate the prediction per hand-off; never regrade the old laps with a softened clause.
