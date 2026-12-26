---
name: compiled-rig-lap-design-grading-and-host-state-traps-assorted
description: Assorted rig traps: lap-design cut points, run.sh/queue headers, grep/grader miscounts, dmesg arm mixing, clyde reboot units, defect-removal checks,…
metadata:
  type: feedback
tags: [compiled, rig, lap-design, grading, drbd, mkfs, assorted]
---

Assorted group (no single topic): twelve lessons from rig lap design, lap/queue mechanics, grader miscounts, host state after reboot, defect-removal discipline and one DLM class trap. Grouped by theme below.

## Lap design: where to cut a path (mkfs / offline tools)

**mkfs cut at 'claimed' hits step 1b passthrough in both arms** — [[trap-mkfs-cut-at-claimed-hold-hits-step-1b-passthrough-in-both-arms]]
tools/mkfs_mxfs.c step 1b (the new primary superblock's stub sector and the old envelope's invalidation at byte 0) writes through `mkfs_write_once` -> `mxfs_off_plat_write`: SCSI passthrough on a LUN, in BOTH arms of MKFS_MXFS_SG_WRITES (that switch only covers region writes, `mkfs_sg_write`/`mkfs_sg_zero`). A failure there stops the format with "invalidating the old envelope failed", NOT with `mkfs_sg_fail`'s "its outcome unknown; nothing more is written" line.
Seen 2026-12-03 (session 43): lapq_mkl4 (tests/mkfs_latewrite_lap.sh, HOLD_AT=claimed, WATCH_POLL_S=0.01) had three laps where the netem cut caught step 1b: two control laps ABORTed ("the control's format stopped before its last write") and one fix lap graded FAIL (no 'outcome unknown' line). None exercised the change under test. lapq_mkl5 with HOLD_AT=wiped (mkfs_stage_hold("wiped") right after step 1b) exposed both arms: control laps reproduced late journal writes, fix laps stopped on the 'outcome unknown' line.
Rule: cut at the end of the `wiped` hold (or later stages: journal, disklock, regions...), not `claimed`. Before choosing a stage hold as the cut point, check which write function the NEXT writes go through in each arm.

**Path cut at the START of an idle tool hold fails the session before any write rides it** — [[trap-path-cut-during-an-idle-tool-hold-fails-the-session-before-any-write-rides-it]]
Applies to any multipath late-write lap that cuts one path (netem delay/drop on a guest SAN NIC) while an offline tool (mkfs_mxfs, chk_mxfs, resize_mxfs, mxfs_admin) runs.
What happened (lapq_mkl1, 2026-12-03, 8 laps, all invalid): tests/mkfs_latewrite_lap.sh applied a 20 s FIFO netem delay the moment mkfs printed 'TEST HOLD at disklock for 8 s'. With tools/mpath_settings.sh (NOP-Out 2/2, replacement_timeout 2) the cut path's iSCSI session failed ~4 s into the hold, before the format wrote anything, so every write went down the other path and nothing was requeued. Evidence: qdisc counters 'Sent 434 bytes 5 pkt' (NOP traffic only). Then every run, both arms, stopped at its PR release ('this run's PR key ... could not be let go (still registered)'), since a run cannot unregister its key on a nexus whose session is down. No lap VALID.
Apply:
- Cut at the END of the hold (or on a progress line), not its start: writes must be in flight on the cut path during the few seconds before NOP-Out timeout fails it. Trigger from a watcher ON the node (poll the tool's output file every 50 ms, then tc), not from the lap host's ssh polling (lands >= 1 s late). Remove the tool's output file before starting the watcher, or a previous lap's file fires the cut at once.
- An offline tool holds its PR key until the end: give it a second hold at 'prerelease' (MXFS_OFF_TEST_HOLD takes 'stage:s,stage:s'; prerelease = last write done, key and mark still held) long enough to lift the cut and let the path return, or every run stops at its release.
- Take the 'before' read at that prerelease hold (regions final), not after the tool returns: late originals of a 20 s FIFO delay land at cut+20-24 s, and a read after a long hold already contains them (READ1 == READ0, falsely VACUOUS).
- VALID needs write data on the cut path: qdisc Sent bytes well above NOP traffic (e.g. >= 64 KiB), not just 'a cut was applied'.
- A rerun after a path-failure stop can be refused by D-OFFLINE-RERUN-REFUSED-WHEN-A-STOPPED-RUNS-KEY-SURVIVES-ON-ONE-MULTIPATH-NEXUS (REGISTER rc 24 through dm-multipath); grade that as the other record's, not the fix's failure.
Reshaped lap: tests/mkfs_latewrite_lap.sh (session 38); queue lapq_mkl2.

## Queue and run.sh mechanics

**`run.sh CFG --pool prep_cluster ROW` does not prep** — [[trap-run-sh-prep-cluster-in-a-row-filter-does-not-prep]]
run.sh treats every name after the options as a test filter. A filtered run never preps: it checks the cluster marker first and refuses unless the marker names this exact config, build and `MOUNTED`.
Observed (lapq_pfd2, 2026-12-03): both `path_mount_degraded` F lines exited rc=1 in 21-25 s with no RESULT. Lap 13: `marker stale: test1 live='<srcver>' want='<srcver> MOUNTED'`, then `ERROR: cluster is prepped for 2/net/mesh/mpath ... Run './run.sh 2/net/mesh/mpath prep_cluster' first` (the zombie arm's `tests/pool_volume_check.sh` just before had unmounted the cluster). Lap 14: `cluster is prepped for 2/net/mesh/mpath ..., you requested 2/disk/caw/mpath`.
Apply: chain a prep line with `&&` to the row, as lapq_rdb3 does: `... ./run.sh <cfg> --pool prep_cluster < /dev/null && PF_KEEP_KMSG=1 ... ./run.sh <cfg> --pool <row> < /dev/null`. Derive the bound for both halves, with a preflight wait in each. General form: `trap-run-sh-filtered-row-list-refused-unless-cluster-marker-names-the-config` (in compiled-assorted-mxfs-harness-dlm-and-steering-traps-...). Putting `prep_cluster` in the filter list does not get around it.

**Lap queue without `#@pool` header; sg_persist text; Makefile header deps** — [[trap-lap-queue-without-pool-header-aborts-every-pool-check-while-preps-pass]]
Three small traps (2026-11-28):
1. A lap queue file without `#@pool 2` in its header still runs: `run.sh ... --pool prep_cluster` lines succeed (no RESULT line, rc 0), but every `tests/pool_volume_check.sh` / pool lap line ends `RESULT: ABORT ... no pool nodes: run it from a lap queue with '#@pool'` in 2-3 s. The queue looks busy and burns its list. Check the header has `#@pool N` (and `#@module <ko>` when not building) before launching; grep the first check's RESULT a minute in. (lapq_vfm1 lost a whole verification this way.)
2. sg_persist 0.67 prints `Persist Through Power Loss Active(PTPL_A): 1` with no space before the parenthesis. A grader regex with a space finds nothing (lapq_ptpl1 aborted at its capability read). Match with ` ?\(`.
3. tools/Makefile lists `mxfs_offline.h` as a dependency of chk_mxfs and mxfs_admin only. After an edit to that header a plain `make` leaves resize_mxfs and mkfs_mxfs stale though both include it. Packages are unaffected (packaging/common.sh compiles every tool from source), but the rig uses the tree's binaries: rebuild with `make -B resize_mxfs mkfs_mxfs`, or build into a scratch tool set. The Makefile itself is the owner's to change.
Also: to replace a tool binary running lanes may exec, copy to a dot-temp name in the same directory and `mv` over it (atomic rename), never `cp` over the live file.

## Evidence reading and grading

**Defect records miss A/B grades; grep queue headers for the switch** — [[trap-defect-record-misses-ab-grades-grep-queue-headers-for-the-switch]]
`data/defects.json` records are not a complete index of what the rig measured. Queue grades from the ccdirector/worker era were often never written back; a queue that died mid-arm can leave no trace. A record's `next` text can say a lever was "never measured on this soak" when a queue measured it.
Observed (session 36, 2026-12-03, D-2TCP-NOINO-SOAK-OPS-STALL-OVER-30S-WITH-LOCK-TIMEOUTS-ON-THE-SHARED-DIR):
- `dialloc_ag_mute`: lapq_mut1 (2026-11-22, 9 laps, QUEUE DONE) A/B'd it; grade not on the record. Graded from kept files: fix arm no better, mute almost never engaged.
- `create_agwait_handoff`: lapq_cah1 (2026-11-20/21, 9 laps) A/B'd it; grade absent.
- `create_intent_ex` / `create_intent_rename`: next text said "never measured on this soak", but lapq_cmb1 (2026-11-23) measured them: they doubled the shared directory's transitions per operation. lapq_cdm1's header quotes that result.
- lapq_dsil10 (DRBD H-SWAP-MISCOMPARE instrument lap) built and brought the rig up 2026-11-21, then died inside its arm, no QUEUE DONE, nothing reached D-2NETMESH-DRBD-NODE-SYNC-WEDGED. Its existing `.log` made a re-chain under the same label refuse ("pick another label"); re-run as lapq_dsil11.
Apply, before designing an A/B of a module switch or harness knob:
1. `grep -l '<switch_name>' /mxfs/evidence/lapq_*.queue`; for each hit read the header's hypothesis and READ, and `grep 'QUEUE DONE' lapq_<label>.log`.
2. If it ran and the record has no grade, have a `miner` agent extract per-lap raw numbers by the header's READ (STALL lines per node, worst SLOWEST, the switch's exposure counter). Record the grade before choosing the next cut.
3. A queue with a `.log` but no QUEUE DONE died. Re-run under a new label, copying the frozen header verbatim plus a dated note. Never reuse the label.
4. Test log existence with `[ -f lapq_X.log ]` directly. Do not use `[ -f ] && grep ... | cut || echo`: the pipeline's status is `cut`'s, so `||` never fires and an existing log looks absent.

**Soak lap's prep mount lacks EXTRA_MODARGS; live dmesg mixes arms** — [[trap-lap-prep-mount-runs-without-extra-modargs-so-live-dmesg-mixes-arms]]
Before judging an A/B arm vacuous from a node's live `dmesg`, place each line on its mount: the prep mount (prep.log) loads the module WITHOUT the lap line's MXFS_EXTRA_MODARGS, then the lap reloads it with them. Nodes are not rebooted between laps, so one dmesg holds several mounts (MXFS-MEMBERSHIP lines mark them). Reading sysfs (=1) and grepping dmesg at the same moment proves nothing about which mount a line came from.
Also: a lap's kmsg_A/B.txt capture starts after the lap's mount, so anything a switch does AT mount (hand-off worker passes in the first seconds) is absent from kmsg_*.txt even when it ran; read the node's dmesg (by mount) or add a census line that also prints later.
Cost (session 27, 2026-12-03): lapq_wrm1 (H-WARM, dl_warm_hot_pages) was cut after 4 of 7 laps as "f arm vacuous, warm_marked=0 on both nodes"; the zeros were the prep mount's. The instrument lap (wrm2, P-WARM-HOT-WALK) showed the walk had marked 22/11/11 pages all along; the A/B was requeued in full (wrm3).

**DRBD fence-peer grep also matches unfence-peer** — [[trap-drbd-fence-peer-grep-also-matches-unfence-peer]]
`helper command:.*fence-peer` (or any unanchored `fence-peer`) also matches `helper command: /sbin/drbdadm unfence-peer <res>` and its `... exit code 0` line. DRBD 8.4 runs unfence-peer after every resync that ends with the peer UpToDate, so any lap that reconnects a pair counts phantom fence-peer runs.
Seen 2026-12-03 (session 43): lapq_rfn2 (tests/drbd_runfence_lap.sh) graded "no fence-peer run" NOT-HELD with 4/0 on a lap where every other prediction held; all four matches were two unfence-peer runs (start + exit lines), `drbdadm fence-peer` 0 times. Re-run lapq_rfn3 with the fixed count passed.
Count the handler's own start line only: `grep -aE 'helper command: [^ ]*drbdadm fence-peer( |$)' | grep -avc 'exit code'`. Matters because under `fencing resource-and-stonith` a real fence-peer run powers the peer off (the rig's node fence), so a phantom count reads as a fencing event.

**Storm laps: guest-root jbd2 hung_task counted as fault lines** — [[trap-storm-laps-guest-root-jbd2-hung-task-counted-as-fault-lines]]
Under `with_host_load.sh` (HOSTLOAD_SHAPE=32:1024:1024:write:450 on clyde's sda) the pool guests' root disks (images also on sda) stall: guest kernel prints `INFO: task jbd2/dm-0-8 blocked for more than 30/60 seconds` with a `jbd2_journal_commit_transaction -> __wait_on_buffer` stack. `tests/noino_reclaim_lap.sh` counts `hung_task|blocked for more than` as `fault` lines (awk ~line 328) and FAILs on `fault_lines>0`. In lapq_ctx3 lap 4 all 14 fault lines were dm-0 (guest root), not MXFS. Check which task the hung_task line names: `jbd2/dm-0` is the guest OS root fs; an MXFS hang names mxfs threads or a task in an mxfs stack.
Evidence: /mxfs/evidence/noino_reclaim/20261128T142053Z_2-net-mesh-direct_fix_h0_test25-test26/kmsg_A.txt:5748 (session 15, 2026-11-28).
The storm also inflates the guest's own I/O (python page faults, logs on root fs), so a soak op's wall under the storm is not purely MXFS. That alone does not excuse a stall: native XFS on the same LUN under the same storm had a worst op of 1.5-2.0 s (lapq_nxm1).

**Technique: cut both nodes' kmsg to one wall axis for a STALL window** — [[technique-stall-window-cuts-both-nodes-kmsg-to-one-wall-axis]]
To decompose a noino_reclaim soak STALL ('... took N s ... start_utc=...'): `SCRATCH=<scratchpad> tests/stall_window.py <evidence-dir> <start_utc> <seconds> [--grep REGEX]`. Writes win_A.txt / win_B.txt (every kmsg record in [start-3 s, end+2 s], prefixed with seconds from the op's start) and prints per-node tag counts. Guest kmsg records carry monotonic microseconds only; the tool takes each node's mono->wall offset from the first record printing realms= or realns=, so A and B land on one axis (guest offsets differ ~10-15 ms, close enough for lock hand-off chains).
Why: sessions 26 and 27 hand-rolled the same 20-line python four times to align P-RRQ-SLOW-ITEM / P34-ACQ-SLOW / P-LKTIMEOUT-* lines with a stall window. Pair with latp_A/B.txt (LATPROBE=1): 'B ... ios=0 util_pct=100' samples and R rd_ms in the thousands mark a LUN freeze common to both nodes (10 s seen in lapq_rnk6 lap 3), to be subtracted before attributing the rest to the filesystem.
Session 27 (2026-12-02), D-2TCP-NOINO-SOAK-OPS-STALL-OVER-30S-WITH-LOCK-TIMEOUTS-ON-THE-SHARED-DIR.

## Host state and defect removal

**clyde reboot with /src mounting late leaves nfs-server, guard and latch stopped** — [[trap-clyde-reboot-leaves-nfs-server-guard-and-latch-stopped-when-src-mounts-late]]
Observed 2026-12-02 (host booted 2026-11-29 07:16; src.mount only active 07:59). `systemctl is-active mxfs-clyde-guard.service mxfs-crash-latch.service nfs-server` all inactive, ConditionResult=no, no journal entries this boot. Units are enabled and RequiresMountsFor=/src but were skipped at boot.
- Preflight additionally FAILs on SCST `mgmt_dbg` (boot default) and WARNs sda wbt; fix with `sudo scripts/scst_setup.sh reset-trace` and `sudo tools/rig_sda_io.sh standing`.
- Preflight does NOT check nfs-server. With it down, a guest's `mount -t nfs 192.168.120.1:/src /src` hangs (rc 124 under timeout 60) and the guest keeps its local stub /src/mxfs (an old tools/chk_mxfs only), so run.sh's node tool probe prints `TOOL_MISSING /src/mxfs/tools/mkfs_mxfs` / `.../tests/suite/tools/fsx` and every lap is `INVALID prep failed (rc=1)` in ~70 s. The "rebuild with scripts/platform_build.sh" advice it prints is wrong here.
Fix at session start after any host reboot: `sudo systemctl start mxfs-crash-latch.service mxfs-clyde-guard.service nfs-server`, the two preflight fixes, then preflight; verify a guest can mount /src (`findmnt -n /src` on the node) before queuing laps.

**remove --fixed without reading concurrent lanes on equivalent code** — [[trap-remove-fixed-without-reading-concurrent-lanes-on-equivalent-code]]
A record's disposition rule is written for one verification queue, but other lanes often run the same code path concurrently (an A/B's control arm IS the default build). Removing on the verification queue's PASS alone can be contradicted minutes later.
Seen 2026-11-28 (session 21): D-2TCP-REMOUNT-ROOT-INODE-EIO-AT-25S-DEADLINE was removed --fixed on lapq_vfm2 (10/10 checks, every remount < 30 s), per its frozen rule. lapq_mpb1's control arm c1 (module 99EDD30..., same mount path plus a new switch at default 0) had already FAILED the same acceptance: joiner remount 30.9 s under the same storm. The record was re-opened and the CHANGELOG entry corrected the same session.
Apply: before `remove --fixed`, list every queue log (/mxfs/evidence/lapq_*.log) whose laps ran a build with the same code path, including control arms of A/B queues for unrelated switches, and grep their RESULT lines for the record's acceptance (here: pool_volume_check 'remount on ... took N ms'). Any FAIL is a counterexample under unchanged acceptance; the record stays open. Storm intensity varies per lane (mpb1's checker took 44 s vs vfm2's 26 s), so "every check passed" on one lane is not a margin.

## DLM: RESOURCE_FREE class

**AG resfree class is not "holds no cluster lock"** — [[trap-ag-resfree-class-is-not-holds-no-cluster-lock]]
The AG acquire class RESOURCE_FREE (`mxfs_ag_dlm_lock_resfree`, used by `mxfs_trans_agwait_handoff`) is the caller's promise it holds no ILOCK rwsem and no transaction. NOT a promise that it holds no cluster (DLM) grant another node may be waiting for.
- The remove/rename pre-acquire hand-off (`mxfs_trans_agwait_handoff` with `dropped != NULL`) holds nothing in use: inode grants are cached and released when BASTed.
- The post-roll seam (`P271-AGWAIT-SEAM`, `dropped == NULL`, often a kworker running inactivation) drops its ILOCKs but KEEPS the inode's EX grant: inactivation takes its own per-inode EX (`P-INACT-EX`) for the whole truncate+ifree.
Cost (session 28, 2026-12-03): the first build of the pre-grant hold yield (H-YIELD, lapq_yld1) sent MXFS_LKF_HOLDSNONE from every resfree wait. In yld1 lap 7 the peer's waiter for the held AG was a seam waiter holding inode 136 EX — what this node's relock waited for — so the master never marked it, the hold ran to its 6 s bound and the lap stalled 39 s. Fixed by class `MXFS_AG_RESFREE_HOLDSNONE` used only by `mxfs_ag_dlm_lock_resfree_handoff`.
Apply: before treating any "resource-free" wait as unable to be part of a cross-node cycle, check which caller it is; the seam can be.
