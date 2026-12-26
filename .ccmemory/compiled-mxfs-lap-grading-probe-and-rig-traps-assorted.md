---
name: compiled-mxfs-lap-grading-probe-and-rig-traps-assorted
description: Assorted MXFS traps: XBF_DONE clears, BAST race forcing, passthrough stats, DEBUG probes, lap graders, ESTALE, ccdirector NFS hang, config lock, unmo…
metadata:
  type: feedback
tags: [compiled, mxfs, grading, lap-queue, traps, ccdirector]
---

Assorted group (no single topic): traps met while reviewing MXFS coherency code, forcing races, and grading lap queues/rig runs, mostly 2026-11-16..18. Sections by area.

## Coherency code review and race forcing

### XBF_DONE clears under a holder that logs are harmless
[[trap-clearing-xbf-done-under-a-holder-that-logs-is-harmless-trans-dirty-buf-resets-it]]
- A transaction that joined the buffer and later logs it puts XBF_DONE back itself: xfs_trans_log_buf -> xfs_trans_dirty_buf does `bp->b_flags |= XBF_DONE` (xfs/xfs_trans_buf.c:539). "A joined, unlogged holder's commit leaves a pinned item on a !DONE buffer" does not happen. Measured 2026-11-18 (lapq_pfh2): 1970 forced DONE-clears under joined, unlogged AGF holders, zero losses. A whole A/B was spent before this was seen.
- Real hazard is read order: a keep test reading the log item's XFS_LI_IN_AIL before the pin count can be defeated by checkpoint completion, which inserts into the AIL and THEN unpins with no buffer lock (xlog_cil_ail_insert_batch, xfs/xfs_log_cil.c:790-798; xfs_buf_item_unpin takes no buffer lock on its ordinary path). Read pin, smp_rmb, then AIL (mxfs_buf_read_pin_then_ail). The loss needs a holder that will NOT log (a reader) or no holder; the next lookup reads the platter over the committed change. Proven twice on 2 nodes with forced windows (lapq_pta3 coldread discard; lapq_pfh3 P47 keep-guard).
- Making the window certain: natural callers rarely meet a pinned first-insert buffer (a fresh acquire follows a drained release). A TEST-ONLY knob must put the state in front of the code (run the walk holding the buffer as a reader with no transaction, only when pinned and not yet in the AIL) and widen the window (kick the log worker with mod_delayed_work on m_log->l_work, callable under rcu_read_lock and spinlocks, then spin bounded for the unpin). Count window hits as the EXPOSED clause; two queues before that were VACUOUS.
- Write-I/O completion also sets XBF_DONE, so a cleared buffer written back before its next lookup is rescued too.

### Forcing a BAST-work race
[[technique-forcing-a-bast-work-race-needs-the-right-instance-and-a-content-checking-reader]]
- Seven forcing queues (lapq_cre1..cre12, item coldread-estale-live-file, 2026-11-18) failed to meet an 8 us race between a placeholder BAST work's reference decision and the iget caller's drop. Reasons:
  1. A work_struct can be queued again while it runs; each queued instance owns its own igrab reference. ilock_begin arms src=7, ilock_end arms src=1 on the same inode. A test spin holding the FIRST instance keeps the count >= 3 (base + running + queued), so "count reads 1" never happens, and the second instance only runs after the insert. Make any test spin yield as soon as `work_pending()` shows another instance queued.
  2. Where the forced caller drop sits matters: a drop forced at xfs_lookup's rebind arm came > 20 ms after the iget (lookup waits on the child behind the release the spinning work owes). Drop right after `xfs_iget` returns (dbg_p142_force_rebind=2), the shape of the lookup's own retry arms.
- The worse consequence (a peer served a FREED file's page cache under a reused inode number) was invisible until the workload's reader printed each wrong record with its file (`tests/p142_create_lookup.py` 'PROBLEM badrec ... owner=f35/r0'). A bare badbytes count read as noise and was first misattributed to the fix. When a workload reuses inode numbers, check every read record against its owner.
- Why it matters: an identity-failed BAST work must never bail. Keeping its ref orphans the inode (ESTALE, busy inodes); dropping it abandons the release, leaving a cached grant undrained (stale data). Fixed in mxfs_dlm_work_stale_dispose (bast_stale_recheck).

## Measurement and probe traps

### Guest disk stats count no SCSI passthrough
[[trap-guest-disk-stats-count-no-scsi-passthrough-caw-and-fua-reads-invisible]]
- `/sys/class/block/<dev>/stat` sees only bio I/O. The block layer skips passthrough requests in `blk_account_io_start` (`/src/linux/block/blk-mq.c` ~1116) unless the queue's `iostats_passthrough` is set; the 6.8.0-101 guests have no such file. On a CAW volume the lock traffic is passthrough (`pal/linux/kern.c` caw_manual_bio -> blk_execute_rq), as are FUA coherency reads (mxfs_scsi_exec_in -> scsi_execute_cmd), READ(16) slot reads and FUA writes.
- lapq_mwl1 (2026-11-18): loaded merge laps showed 98-187 LUN I/Os a node, busy fraction 0.23-0.41, read as "not device-bound". mwl2 with passthrough counted: ~800 commands a node at 33-84 ms each, device fraction 1.2-2.7: device-bound. D-state stacks (`blk_execute_rq`) were the tell.
- Do instead: read the module's `passthru_stats` parameter (added 0.90.138: per kind caw/rd/wr, count, summed and max us, in-flight peak; PR commands not counted) before and after the window; `tests/fourkn_merge_2node.sh` ptstat/ptdelta does this. A module older than 0.90.138 has no counter, so a disk-stat verdict about CAW I/O on it is vacuous.

### DEBUG probe invisible after a harness reboot; pool guest autoloads packaged module
[[trap-debug-probe-blind-after-harness-reboot-and-pool-guest-autoloads-packaged-module]]
- `mxfs_pal_log(MXFS_LOG_DEBUG, ...)` is `pr_debug` (pal/linux/kern.c ~6137), printing only where dynamic debug is enabled for mxfs. run.sh's prep enables it; a harness that reboots and insmods by hand (tests/boot_fence_wait_bound_lap.sh after its outage) does not, so every DEBUG line is dropped. lapq_bfw4 (2026-11-18): new `P-BOOT-FENCE-DRIVE-OTHER` probe at DEBUG printed 0 lines in every arm though the fix worked (peer's victim certified first, then this host's, then the mount); the READ's witness clause failed and the queue was re-run with the probe at WARN. A probe a READ grades, on a path reached after a reboot or own insmod, must log at INFO or WARN.
- test3 has mxfs 0.90.134 installed through DKMS with /etc/modules-load.d/mxfs.conf, so every boot loads it; a harness insmod then fails `insmod: File exists` (lapq_bfw2 aborted all five arms). tests/boot_fence_wait_bound_lap.sh now rmmods a boot-loaded module first and names its srcversion; any harness that reboots pool nodes and insmods needs the same step.

### Phase thresholds from conflated reads; LOAD=0 rows on a loaded drive
[[trap-phase-threshold-from-conflated-reads-and-unleased-host-load-voids-load0-rows]]
- lapq_rwl3 control arm had to show "recount_ms >= 2000" or be VACUOUS. The 2000 came from lapq_rwl2's "pre-DLM" span of 77 serial AG-header reads, which was two passes over 20 AGs: the statfs medium fold (put_super's cancel_work_sync waits for it; starts with P-FREECNT-PEER, runs before P-SB-SUMMARY-LOCK) and the summary recount (P-SB-SYNC-PRE to P-SB-RECOUNT-DONE). Recount alone was 1.2-2.1 s, so 3 of 4 control node-rows missed and a run cost another rig cycle. Before freezing a per-phase clause, find that phase's own start/end probe lines in kmsg and count reads between them; never take a bound from a span that only mostly matches a function.
- Holding ccdirector's `clyde-sda` does not stop another lane loading sda. tests/net_partition_minority's npmcontend hosts fio, or a 4-node prep, ran unleased beside these laps: every second of a LOAD=0 row read sda at 100% util; heartbeats slowed past 2000 ms, which looked like the fix's fault until timestamps put them in the seed, before any unmount. tests/caw_relall_wall_lap.sh now prints LOAD0-SDA-BUSY. Write "INVALID if the drive is busy" into a READ before the run; attribute slow beats by timestamp against phase markers.

### Unmount wall half is in put_super
[[trap-unmount-wall-half-is-in-put-super-before-dlm-shutdown]]
- lapq_gbd2w4 (D-2TCP-SURVIVOR-RX-THREAD-HELD-IN-GOODBYE-DRAIN-UNMOUNT-OVER-30S): H-GB3 graded with P-TAUTH-TEARDOWN-STATS, whose window starts at 'DLM shutting down'. With every ledger store commit delayed 5 s, about half of each unmount wall came BEFORE that mark, in put_super (departer 40.5 of 54.4 s): serial ledger commits, inode EX re-acquires, SB summary lock/unlock (ino 180355073's resource), and `mxfs_dlm_ag_force_release_all` PHASE 2, one synchronous commit per self-mastered AG (P5U-AGUNLOCK lines 5.1 s apart). The hypothesis looked falsified only because the window was wrong.
- Split every unmount from kmsg timestamps: 'Unmounting Filesystem' -> 'DLM shutting down' -> 'DLM shutdown complete'. Self-mastered AG releases print `P5U-AGUNLOCK ... rc=`; peer-mastered print no rc and are instant.
- From 0.90.138, P-TAUTH-UNMOUNT-STATS (marked at put_super entry, with pre_dlm_* fields) and P-UMOUNT-AGPUB cover the whole unmount; grade from those.
- The release-all ack barrier gives up after a 3 s no-progress stall bound (ceiling 30 s). A master commit > 3 s makes the departure unclean (P-DEPART-UNCLEAN-UNACKED) and the survivor runs recovery.

## Lap graders and scanners

### Fixed node names, cumulative streams, zero counts
[[trap-lap-graders-assume-test1-is-x-and-node-streams-are-cumulative-since-boot]] (2026-11-18, worker-1: beat-thread default verification, round-7 phantom-grant census)
1. `tests/bwc_ab_grade.py` assumed survivors test2..test4 and X = test1. A `#@pool 4` queue gets free VMs; `lapq_bwv2` ran on test3..test6 with X = test3; the grader printed `test2 NO WINDOW`, graded test4 alone and still printed totals (`FORCED F holds=2` instead of 6). Read the node set from the evidence (`win_final_*.txt`, `x=` on the RESULT line); any `NO WINDOW` means partial grade, never a pass.
2. Kept kernel logs are whole rings/streams, not rows. `/root/dmesg.stream` (`tests/node_kmsg_keep.sh` -> `stream_<node>.txt.gz`) is cumulative since boot: cut at `mxfs: P-HOSTID-LOAD` (one per module load), take the LAST loads as the queue's runs (`tests/bwk_churn_grade.py`); a run's segment ends with the unmount the NEXT prep makes. `run_<test>_<RUN_ID>/kernlog_<node>.gz` (run.sh `pull_row_artifacts`) is `dmesg -T` at row end: the 16 MiB ring, holding EARLIER rows of the same boot; every row of one board run writes `mxfs-rowmark <RUN_ID>-<ns>` with the SAME run id, so a row's own mark is the LAST one with its id. Counting from the first mark attributed 1821 lines to rows that had 570. The ring WRAPS on the busiest node (test1) inside a row, at 32 nodes and even at 2: the file then holds no mark; a missing line there is not a zero. State per file whether the row's mark is still in it. `tests/held_check_census.py` does all this.
3. A zero count of a probe line needs: (a) proof the probe could print (`mxfs_probe` is `pr_debug`; `tests/setup/prep_node.sh` loads with `dyndbg=+p`; show a same-file probe present in each file); (b) the coverage from point 2; (c) a denominator (checks' counters live in `/sys/module/mxfs/parameters`, in no ring unless the harness writes them). 727 kept runs showed 0 `P106-STALE-EX` lines and could not say how many checks ran; `tests/suite/dir_reuse_coherency.sh` now writes `mxfs-drc-HELDCHK` (checks, real samples, refusals, findings) at row end. A site counter is not a sample count: the verify sampler refuses past 2 concurrent verifies (`verify_stats`).
4. Lines printing at mount are outside every row window, and some print twice: `P-HB-BEAT-THREAD` prints at each heartbeat start (mount and the unmount tail). Witness an arm from `beat_thread=1` lines inside the window or from the ring since the last module load. `tests/mass_umount_reps.sh N D 3 ...` makes 3 departure rounds but only 2 remount rounds.
- Related: a queue whose laps take no pool VM (the DRBD pair) needs `#@pool 2 from=test1,test2`, or the previous queue's deferred release (600 s grace) shuts the pair off between steps. A scan of all kept 16/32-node kernlogs is ~28 GB gz on sda (the rig drive): 4 streams, niced, ~8 min.

### drc32 iteration scan is slow
[[trap-drc32-iteration-scan-takes-a-minute-per-32-node-lap-run-it-under-the-run-tool]]
- tests/drc32_iteration_scan.py <label> <first> <last> greps all six rows' kept kernlogs (32 nodes each) from /mxfs/evidence over NFS. Grading lapq_rvd1 (2026-11-18): laps 12-18 (4 six-row + 3 prep/readback laps) took 288 s; laps 4-11 ran past a `timeout 600` inside a Bash call and the scanner was killed at lap 12 (rc=124, output silently ends mid-lap; the Bash tool also backgrounded it at its 120 s cap).
- Grade 32-node rvl/rvd/drc queues with the ccdirector `run` tool (no 10-minute cap), splitting the lap range if needed; budget ~75 s per six-row lap. Check output ends with the last lap's INTEG line before reading a clean verdict. tests/rvl_ab_scan.py (cache_coherency rows only) is fast (<2 min for 19 laps).

### noino_reclaim PASS laps carry ESTALE
[[trap-noino-reclaim-lap-pass-carries-estale-errors-fail-comes-from-stall-clauses]] (worker-4, item coldread-estale-live-file)
- In `tests/noino_reclaim_lap.sh` (2/net/mesh/direct integ-soak), RESULT FAIL lists `soak-names ... error=N stall=M`; PROBLEM lines in `soak_<n>.txt` are `[Errno 116] Stale file handle` on renames/unlinks. Every PASS lap carries them too (2026-11-16 lapq_cre1, five PASS laps: error=24-59 per node) because the harness does not fail a lap on them (D-2NODE-SHARED-DIR-RENAME-UNLINK-CONTENTION-RETURNS-EIO-CAW-ESTALE-TCP). The 2026-11-18 lapq_cre2 fix laps failed only on `STALL ... took N s (limit 30 s)` lines.
- Cost: two defect records got a false "cre1 had error=0 / later laps error=0" sentence and each needed an appended correction.
- Before attributing a FAIL, tabulate per node and lap from `soak_{A,B}.txt` the INTEG_SOAK_NAMES/COUNTER `error=` and `stall=` fields plus the STALL lines' max `took`, for BOTH arms and any earlier comparison queue. PROBLEM lines are capped at 20 per node; read the summary line's `error=` for the true count.
- A switch's A/B split means nothing if its branch never executed; check its probe lines (here RECHECK/LASTREF = 0 in every lap) before blaming or crediting it.

### 32-node dir_reuse rounds start late; sdX Buffer I/O error is the path's own
[[trap-32-node-row-rounds-start-minutes-after-run-sh-names-the-test-and-sd-buffer-io-error-is-not-dm-eio]] (lapq_g32b/g32c, 32/disk/caw/mpath dir_reuse flap rows, 2026-11-16/17)
1. run.sh prints `marked 1 PENDING for <config>: dir_reuse_coherency` right after preflight; at 32 nodes round 1 begins ~3 min later (mount/setup across 32 guests). tests/dir_reuse_path_flap.sh's wait_mark gave up after a flat 30 s with no DRCph mark, so all three g32b flap rows made 0 cuts (VACUOUS); at 8 nodes the gap fit in 30 s. Any "no progress for N s means stopped" timer must start only after the first progress mark of THIS row. `dmesg -w` replays the whole ring first, so snapshot the line count before waiting. Proof source: fork_samples.txt (10 s counter samples with wall times).
2. `Buffer I/O error on dev sdX, logical block N, async page read` during a path cut is the failed PATH device's own error (buffered readahead of the raw sd device by a prober, right after `rejecting I/O to offline device`), not an error dm-multipath returned. tests/path_flap_read_exposure.py matched any `Buffer I/O error` as dm_eio and graded g32cf1 EIO-SURFACED falsely; fixed to `Buffer I/O error on dev dm-` only. Before filing an "EIO reached userspace" defect, read the device name: dm-N = multipath returned it; sdX = the path, absorbed.
- Per-node fork counters in dir_reuse_path_flap RESULT lines are cumulative since the prep's module load; per-row = difference between consecutive rows.

## Rig and tooling

### VM-pool lease does not cover run.sh's configuration lock
[[trap-vm-pool-lease-does-not-cover-run-sh-configuration-lock]]
- run.sh takes a host-wide lock per configuration (`/tmp/mxfs_config.<config>.lock`, e.g. `3-disk-caw-mpath`) regardless of pool VMs. Holding ccdirector `vm-pool` and lane leases does not stop another worker's same-config run with a different group (`--group pool-test4-test5-test6`) holding it.
- lapq_bli5 (2026-11-18): two of four fix-on path_fabric rows printed `ERROR: configuration 3-disk-caw-mpath is held by another run: ... --group pool-test4-test5-test6` after `MXFS_CONFIG_LOCK_WAIT_S=120`, rc=3; no row ran, both INVALID, replacement queue needed.
- Set `MXFS_CONFIG_LOCK_WAIT_S` long enough to outlast a neighbour's row (600 s worked in lapq_bli5b); wait time is recorded in the `.waits` file and does not count against the row's bound. Grade every row line for that ERROR before counting it.

### ccdirector tool silent 1800 s: own MCP server stuck in NFS open
[[trap-ccdirector-tool-silent-1800s-means-own-mcp-server-stuck-in-nfs-open]]
- Symptom: a ccdirector MCP tool (acquire, resources, run) aborts with "sent no response or progress for 1800s", yet `ccdirector status` (CLI) shows the resource's units free and this worker waiting.
- Cause (2026-11-18, worker-1): the session's own ccdirector MCP server (python3 child of the session's claude process) in uninterruptible sleep in `nfs_set_open_stateid_locked`, an NFSv4.1 open on /src.
- A retry does harm: the first request stays queued as a ticket at the head of the resource queue; since it fits the free units, nothing behind it is granted, blocking every other worker's request until the owning claude process exits.
- Check before any retry (reads comm, stat, wchan only, never cmdline):
```
p=$$; while [ "$p" -gt 1 ] && [ "$(cat /proc/$p/comm)" != claude ]; do p=$(ps -o ppid= -p "$p" | tr -d ' '); done; echo "claude=$p"; for i in 1 2 3; do for c in $(cat /proc/$p/task/*/children); do echo "$c $(cat /proc/$c/comm) $(cut -d' ' -f3 /proc/$c/stat) $(cat /proc/$c/wchan)"; done; sleep 1; done
```
A python3 child in state D in nfs_set_open_stateid_locked on all three samples = affected session.
- Cure: end the session. Call no ccdirector tool again. `kill -KILL <python3 pid>` (the NFS wait is killable), then `kill -TERM <claude pid>`. The pool relaunches the worker on the same item with a working server and the dead ticket is dropped. Record state first on the defect record or transcript.
