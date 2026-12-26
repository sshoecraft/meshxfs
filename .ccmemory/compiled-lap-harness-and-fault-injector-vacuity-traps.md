---
name: compiled-lap-harness-and-fault-injector-vacuity-traps
description: Assorted lap/rig traps: LKTIMEOUT grading, dir_reuse time box, kmsg level, queue parser/insert timing, vacuous injectors, NFS log lag, remount 82s
metadata:
  type: feedback
tags: [compiled, lap-queue, injector, harness, rig, drbd, tcp]
---

Assorted group (no single topic): traps seen 2026-11-14 in lap harnesses, lap queues and fault injectors. Common thread: a lap graded on a signal that was vacuous, mis-measured, or never reached.

## Grading / measurement traps

### P-LKTIMEOUT-REMOTE is one 1 s attempt, not a silence ([[trap-lktimeout-remote-line-is-one-1s-attempt-not-a-silence]])
- `P-LKTIMEOUT-REMOTE` (dlm/dlm.c, after `pending_wait(pend, MXFS_LOCK_ACQUIRE_WAIT_MS)`) prints once per unanswered **1 s** attempt of a remote-mastered acquire. The caller re-sends under the same name, so a lock merely contended 2-4 s logs 2-4 lines. It is `pr_debug_ratelimited` (10 lines per 5 s), so line count is not a duration either.
- lapq_dsil2 (tests/drbd_fio_silence_lap.sh) graded SILENCE by counting any line (11 and 16 on a healthy DRBD pair under fio_perf). Both nodes kept ticking (max tick gap ~6 s), no PingAck missed, every row passed; longest wait on one resource ~3 s.
- Apply: measure the **span** on one resource (type/ino/ag/master/req) by joining lines up to 6 s apart (lower bound), compare with stall_limit_s; also check liveness ticks, PingAck/fence, `P-ACQ-ATTEMPT-SLOW att_ms`. Never the count.
- Related coupling: a master's v5_rrq_worker waits on `mxfs_tauth_ledger_page_mine`'s mutex while a ledger commit does synchronous FUA reads or CAS emulation on drbd0, so remote lock service on DRBD depends on replication latency.

### dir_reuse rows are time-boxed ([[trap-dir-reuse-time-box-caps-rounds-check-rounds-min-reaches-the-target-round]])
- tests/suite/dir_reuse_coherency.sh stops starting rounds once DRC_TIME_BUDGET_S (default 100 s) is spent (rank 1 decides at the loop head). lapq_e32a (32/disk/caw/mpath, emulated 09-04 modargs) ended every row at rounds=6 ('drc rounds_done>=8 (6 in 100s)'), so 33 rows could never reach round 7.
- Why: 09-04 PASS rows had 10-11 rounds; today's pace at 32 nodes was 16.7-20 s a round; queue sizing assumed the old count.
- Apply: read rounds_min from the first row before trusting a queue's size. Widen the box without weakening the pace verdict with MXFS_TEST_ENV="$(<file)" holding DRC_TIME_BUDGET_S=X DRC_MIN_ROUNDS=8*X/100 (spaces inside a queue line's quoted env value break lap_queue's parser, so use a file). Add RULE0_CALIBRATE=1 so run.sh's flat 120 s kill box (tt) does not kill it; the record is tagged calibrate and is a variant.
- run.sh's marker counter filter missed `WRITE_ONCE(v, v + 1)` counters until 2026-11-14 (ag_bounded_n), making every later row 'marker stale'. If a new counter style appears, extend MARKER_COUNTERS.

### Guest logs on the NFS evidence tree ([[trap-guest-log-on-nfs-evidence-tree-invisible-to-host-until-close-or-fsync]])
- Guests mount /mxfs/evidence as nfs4 with write-back caching (vm.dirty_expire_centisecs=3000). A long-lived guest process writing a log there (python `open(..., buffering=1)`, any write() without close/fsync) is invisible to a host reader for up to ~30 s.
- A shell loop redirected to the file (`while ...; do echo ...; done > f`) looks live because each forked child closes the inherited fd and every close(2) on NFS flushes; a single process holding the fd never closes until exit.
- lapq_qfn1 voided all 4 rows of tests/mpath/path_queued_fence.sh at a 5 s gate 'writer completed passes before the cut (got no)' while the writer had logged 140+ passes. Probe tests/mpath/qfence_writer_nfs_probe.sh: line-buffered control host 0 / node 96 lines after 3 s; flush+fsync per line host 61 / node 70.
- Apply: a guest-side writer read by the host mid-run must `flush()` + `os.fsync()` each record, or the host reads via ssh on the guest. After a wedge, a writer stuck in D state never closes, so unsynced lines never arrive and the log under-reports.

### Pacing path cuts on the workload's own kmsg marks ([[technique-pace-path-cuts-on-the-workloads-own-kmsg-marks]])
- Trap: a free-running path flap (cut, 4 s down, ~22 s iSCSI re-login settle, gap: ~35 s/cycle) almost never lands in a sub-second window. dir_reuse cold reads (PHASE=dc-done..verify-done) take <1 s of a ~7 s round; lapq_r1pf1 lap 7 put 0 of 24 real cuts there. More laps only add chance.
- Technique: read the per-node state the cut needs (the I/O-carrying path) BEFORE waiting (takes 2+ s). Follow one node's marks live: `timeout B tools/mxfs_sshpass.sh <node> "timeout B dmesg -w | grep -a --line-buffered <mark>" >> pace.txt &`, bounded on both ends so remote dmesg cannot outlive the row. Note `wc -l` at wait start, poll new lines every 0.1 s for the next barrier mark (PHASE=wrbar-done), cut at once. r1pf2a: cut landed 4 ms after the mark. Kill the stream's pid before any bare `wait`. Implemented as tests/dir_reuse_path_flap.sh CUT_AT=wrbar.
- Grading traps (tests/path_flap_read_exposure.py): count cuts after the row ended separately (`cuts_inrow`; they carry no I/O and deflate real/total). A 1 s path-counter sample after settle reads '?' on an idle node; use the kernel's 'Failing path' line within 30 s of the cut as failover proof (`path_failed`). sd-level 'I/O error, dev sdX' and 'rejecting I/O to offline device' are the cut path's own errors multipath absorbs; an escaped error shows as 'I/O error, dev dm-'. CAW SG_IO errors ('dlm_caw: caw_slot N I/O error -5, retry k/5') stop inside MXFS (transport retries); count them, 'retry 5/5' is the one that matters.

## Harness / queue mechanics

### kmsg probes and filtered run.sh ([[trap-kmsg-probe-lines-below-guest-console-level-never-reach-netconsole-and-filtered-run-sh-needs-marker]])
Voided lapq_dsil1 (10-repeat DRBD fio_perf silence reproduction) with zero exposure:
1. Guests run console_loglevel 1; netconsole is a console, so a /dev/kmsg line without a level prefix (default 4) never reaches /mxfs/evidence/netconsole.log. A probe meant to survive fence/power-off/panic must `echo "<0>..." > /dev/kmsg`, and the lap should verify its own first line reached netconsole.log before the workload (tests/netconsole_reach_check.sh only proves its own <0> marker).
2. run.sh refuses a FILTERED row (`run.sh <cfg> <test>`) unless the prep marker matches config+build: "cluster is prepped for X, you requested Y". `scripts/drbd_rig.sh mxfs` mounts MXFS on /dev/drbd0 but writes no marker, and the previous lane on the same VMs (e.g. 2/net/mesh/pass) leaves its own. Run `scripts/drbd_rig.sh suite prep_cluster` (forced prep, writes marker, ~30 s) before filtered `suite <test>` rows. A looping lap must ABORT when a step produces no row line, or refusals grade as row FAILs.
- Provenance: worker-2, 2026-11-14, lapq_dsil1 lap 4; fixed in tests/drbd_fio_silence_lap.sh and tests/drbd_silence_probe.sh, re-placed as lapq_dsil2.

### Queue line parser ([[trap-lap-queue-line-parser-splits-on-spaces-use-dollar-lt-file-for-shared-modargs]])
- tests/lap_queue_insert.sh (and lap_queue.sh's parse) finds the command's script by walking space-separated words, skipping each whose part before '=' is a valid identifier. A long `MXFS_EXTRA_MODARGS="a=1 b=2 ..."` passes only because each modarg looks like an assignment.
- `MXFS_EXTRA_MODARGS="$(cat tests/x.modargs)"` is REFUSED ("queue line names a script that is not executable: [tests/x.modargs)\"]"). Use `MXFS_EXTRA_MODARGS="$(<tests/x.modargs)"` (no space; lines run via `bash -c` from the tree root, trailing newline stripped). Lets a big switch set (tests/emulated_0904.modargs, 65 switches) live in one file. Verify the expansion equals the original string before queueing.
- Storage shaping (tools/storage_shape.sh) is not a run_variant term; a shaped row without modargs/mkfs opts boards as a plain default run. Add `MXFS_TEST_ENV=MXFS_STORAGE_SHAPE=<ms>ms_<rate>mbit` to shaped rows.
- Provenance: worker-2, lapq_e09d/e32a placement 2026-11-14.

### A queue inserted behind the running one can start within minutes ([[trap-a-queue-inserted-behind-the-running-one-can-start-within-minutes-finish-review-edits-first]])
- Session worker-1, 2026-11-14, item refused-mount-followups. lapq_ucs1 was inserted behind running e09a at ~15:04Z "because e09a still has hours to run" (waiter deadlines days out). e09a finished 15:06; ucs1 built its module and ran all ten laps 15:06-15:12Z while the pre-grade review's findings were still being applied to tests/tcp_death_windows_lap.sh and 16 more laps were being appended to its queue file. Appended laps never ran (runner read the file at start), the "AMENDED before any line ran" note was false, and four part-8 laps were regraded by hand from raw kernel logs before the record could be removed.
- Why: waiter bounds/deadlines are sums of lap CEILINGS (bound + lock wait + 240 + 60), worst cases; actual wall can be a fraction (e09a: 13 laps of 87 lines ran; ucs1: 342 s vs ~6000 s ceiling sum).
- Apply: finish the pre-grade review AND apply its findings AND finish the queue file BEFORE `tests/lap_queue_insert.sh --go`; insertion means "may start now". Never append laps after insert; write a new label (a label is used once; --remove only works on a queue still waiting). Before grading compare the lap script mtime (`ls -l --time-style=+%T`, local time) with lap start times in lapq_<label>.log; if an edit overlapped, regrade from raw kmsg and say so in the queue file and removal --why. Check predecessor progress (tail lapq_<running>.log; QUEUE DONE?) right before inserting, not waiter deadlines.

## Vacuous injectors / forcings

### Forcing that clears a protective mark ([[trap-forcing-that-clears-a-protective-mark-creates-the-state-it-claims-to-widen]])
- dbg_recycle_force_poison (xfs/xfs_icache.c:1235-1248) fires on a regular-file shell that is stale-marked OR unpoisoned, and clears i_dlm_stale. Real multi-node code re-reads every stale-marked shell regardless of recycle_poisoned_reread (:1296-1305). A control "reproducing" content_bad proves nothing about reachability unless shells arrived naturally (poisoned_in=1 stale_in=0), which skips the forcing entirely.
- lapq_r5d2 (round-7 record): CP3 control failed with a round-7-shaped ESTALE; every failing shell's P-DBG-RECYCLE-FORCE-POISON line showed stale_in=1 poisoned_in=1 and kept_unmarked_lines == forced_lines (zero natural entries). Reachability clause (c) failed; record stayed open.
- Apply: (1) census the injector's "arrived as" fields on inodes that actually failed; (2) compare with the real code's guard predicates; (3) check natural-path outcomes exceed shots. A forcing may widen a window, never remove a guard the real code applies.

### Reg-release landing loop forcings ([[trap-reg-release-landing-loop-forcings-sit-behind-the-unbounded-ail-drain]])
- In mxfs_dlm_bast_process a regular file's core is already home before mxfs_bast_flush_inode_core_for_release: page flush (xfs_mxfs_bast.c ~5591), unpin settle, mxfs_bast_wait_own_log_item_off_ail -> mxfs_ail_drain_inode_sync, which is UNBOUNDED (returns only when unpinned and out of the AIL, xfs_mxfs_durable.c ~236). The landing loop takes the clean early-out (~2281), so any injector after it (dbg_reg_land_pause_ms) never fires.
- lapq_rrh3 ran 6 forced arms graded only "FORCING INSUFFICIENT"; reg_land_pause_n=0 on every node, unchecked. lapq_rrh1's explanation ("the drain's own flush takes the core") was also off.
- Apply: require the injector's fire counter > 0 in every C arm, else the lap is void, not insufficient. P-REG-DURABLE-FAIL (and in-release P241 CLMERGE clean detach) needs a change logged AFTER that drain: for a regular file, the post-NL page flush (mxfs_bast_drain_site_abba ~2076) writing pages dirtied during release (file written while a peer pulls it, the rsync_paired shape). A synced quiescent file (dir_reuse verify phase) cannot reach it; at 32 nodes drc32m's 69 events were all in rsync_paired. A faithful forcing keeps a write landing during release, not delay xfsaild.

### Authority injector at the dio write gate ([[trap-authority-injector-at-the-dio-write-gate-never-meets-a-suspension]])
- The dio arm of the authority write gate (pal/linux/xfs_file.c, mxfs_mount_write_admitted(..., "dio")) is the ENTRY of xfs_file_dio_write, before any inode lock. Later gates (mxfs_dlm_ilock_begin's mxfs_mount_auth_gate "ilock", getattr) WAIT out a SUSPENDED lease, so in-flight writers park at ilock and are readmitted there; no new write() starts during the ~1.4 s suspension; nothing reaches the dio gate while SUSPENDED.
- lapq_agr1: five gate-gap laps with four O_DIRECT writers each, all VACUOUS: P290-AUTH-GATE-RESUMED site=ilock x4, zero P290-AUTH-GATE-GAP.
- Apply: hold the chosen submission BEFORE its first reading until the condition holds (e.g. lease deadline passed), then let its own reading meet it: dbg_auth_gate_gap_ms pre-hold, P290-AUTH-GATE-PREHOLD. Log the held submission's own decision (GAP-DECIDED ok=) and grade on it, not "any refusal". An injector inside auth_check (dbg_auth_suspend_gap_ms) avoids the problem since the ilock gate calls it too.

## Unmount / remount traps

### Same-boot remount refused at ~82 s ([[trap-same-boot-remount-82s-refusal-means-a-dirty-predecessor-slot-its-own-key-blocks]])
- Signature: same-boot mount refused RC=32 after ~82 s (P-BARRIER-CLOCK result=bound, wait ~72 s); kmsg shows P236-CLAIM-UNCERTIFIED / P238-FENCE-HOLDER-STATE for its OWN previous incarnation's slot about once a second; peer loops P-PR-FENCE-KEY-LIVE-ELSEWHERE / KEY_HELD_BY_LIVE_MEMBER.
- Why: the PR key is per boot; a successor on the same host re-registers the SAME key (P-PRKEY-REUSED), so no peer can PREEMPT the dead predecessor without fencing the live successor. A teardown that leaves its slot ACTIVE (dirty departure, or a refusal that never released) leaves a certificate that can never exist.
- Apply: do not chase fence/barrier; find why the previous teardown left the slot ACTIVE. P277-SLOT-RETAINED-UNMOUNT-DIRTY or P277-FINAL-FLUSH-FAILED = log write refused; missing P304-RETIRE-PENDING-RELEASED = slot never released. Seen twice 2026-11-14: TCP ledger-open refusal never released its slot (D-TCP-LEDGER-REFUSAL-...); fill_super's out_unmount unwind unregistered the PR key inside the DLM shutdown, before xfs_unmountfs, so its own log write was refused -52 (D-MOUNT-UNWIND-UNREGISTERS-PR-KEY-...; lapq_tdw2 laps 4/6). A teardown that writes the log must keep its PR registration until after the final flush, as put_super does with mxfs_v5_dlm_detach_pr_key.
- Injector placement: once teardown detaches the key, ctx->scsipr is NULL inside the shutdown, so PR-worker-start injectors there are vacuous. Use the slice-claim refusal (dbg_slife_refuse -> out_filestream_unmount), which keeps PR context attached and writes no log.

### Normal unmount detaches PR key first; whole-hold msleep is a hung task ([[trap-normal-unmount-detaches-pr-key-before-dlm-shutdown-and-whole-hold-msleep-is-a-hung-task]])
Found grading lapq_tdw1 (item tcp-death-prover-windows, 2026-11-14).
1. put_super calls `mxfs_v5_dlm_detach_pr_key` (pal/linux/xfs_super.c ~2921), setting `ctx->scsipr = NULL`, then `mxfs_v5_dlm_shutdown_defer_release` (~2935). Any injector inside the shutdown needing the PR context (e.g. `v5_pr_worker_start`, returns at `!ctx->scsipr && !v5_noscsi`) is VACUOUS on a SCSI-PR attachment's normal unmount (two laps each in lapq_tdp2 and lapq_tdw1 wasted). To reach shutdown with PR context attached, fail the mount after the DLM attached: `dbg_admission_refuse=1` -> fill_super `out_unmount` (no detach). On DRBD/shared attachments detach is a no-op, so a normal unmount reaches it. Before blaming the fix, print every gate the injected call checks (P-SHUTDOWN-PR-REARM now does).
2. A dbg hold sleeping its whole hold in one `mxfs_pal_sleep_ms` (msleep, TASK_UNINTERRUPTIBLE) > 30 s trips khungtaskd ("task mxfs-worker blocked for more than 30 seconds", stack at hold site); a READ that fails on "hung task on either node" then fails, or a real stall hides behind the hold. Sleep in <=1 s slices. Harnesses must count `blocked for more than` too: tcp_death_windows_lap.sh did not, and three laps reported PASS over hung-task lines.
