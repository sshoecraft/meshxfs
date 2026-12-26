---
name: compiled-lap-grading-probe-and-rig-traps-assorted
description: Assorted MXFS lap traps: XBF_DONE, BAST race forcing, passthrough stats, DEBUG probes, graders, kernlog windows/ratelimit, scans, ccdirector hang, co…
metadata:
  type: feedback
tags: [compiled, traps, grading, lap-queue, rig, coherency, kmsg]
---

Assorted group (no single topic): lessons from 2026-11-16..18 lap queues and 2026-12-04/05 grading sessions about reviewing coherency code, forcing races, and grading or running laps without a vacuous or false verdict. Also folds `compiled-kernel-log-capture-windows-and-ratelimit-grading-traps` (section "Kernel log windows and rate limits").

## Coherency code review and race forcing

### Clearing XBF_DONE under a logging holder is harmless
[[trap-clearing-xbf-done-under-a-holder-that-logs-is-harmless-trans-dirty-buf-resets-it]]
- A transaction that joined the buffer and later logs it puts XBF_DONE back itself: xfs_trans_log_buf -> xfs_trans_dirty_buf does `bp->b_flags |= XBF_DONE` (xfs/xfs_trans_buf.c:539). "A joined, unlogged holder's commit leaves a pinned item on a !DONE buffer" does not happen. Measured 2026-11-18 (lapq_pfh2): 1970 forced DONE-clears under joined, unlogged AGF holders, zero losses. A whole A/B was spent before this was seen.
- Real hazard is read order: a keep test that reads XFS_LI_IN_AIL before the pin count can be defeated by checkpoint completion, which inserts into the AIL and then unpins with no buffer lock (xlog_cil_ail_insert_batch, xfs/xfs_log_cil.c:790-798; xfs_buf_item_unpin takes no buffer lock on its ordinary path). Read pin, smp_rmb, then AIL (mxfs_buf_read_pin_then_ail). Loss needs a holder that will NOT log (a reader) or no holder; the next lookup reads the platter over the committed change. Proven twice on 2 nodes with forced windows (lapq_pta3 coldread discard; lapq_pfh3 P47 keep-guard).
- Making the window certain: natural callers rarely meet a pinned first-insert buffer (fresh acquire follows a drained release). A TEST-ONLY knob must put the state in front of the code (run the walk holding the buffer as a reader with no transaction, only when pinned and not yet in the AIL) and widen the window (kick the log worker with mod_delayed_work on m_log->l_work, callable under rcu_read_lock and spinlocks, then spin bounded for the unpin). Count window hits as the EXPOSED clause; two queues before that were VACUOUS.
- Write-I/O completion also sets XBF_DONE, so a cleared buffer written back before its next lookup is rescued.

### Forcing a BAST-work race
[[technique-forcing-a-bast-work-race-needs-the-right-instance-and-a-content-checking-reader]]
- Seven forcing queues (lapq_cre1..cre12, item coldread-estale-live-file, 2026-11-18) failed to meet an 8 us race between a placeholder BAST work's reference decision and the iget caller's drop.
- A work_struct can be queued again while running; each queued instance owns its own igrab reference. ilock_begin arms src=7, ilock_end arms src=1 on the same inode. A test spin holding the FIRST instance keeps count >= 3 (base + running + queued), so "count reads 1" never happens, and the second instance only runs after the insert. Make the spin yield as soon as `work_pending()` shows another instance queued.
- Forced caller drop at xfs_lookup's rebind arm came > 20 ms after the iget (lookup waits on the child behind the release the spinning work owes). Drop right after `xfs_iget` returns (dbg_p142_force_rebind=2).
- The worse consequence (a peer served a FREED file's page cache under a reused inode number) was invisible until the reader printed each wrong record with its owner (`tests/p142_create_lookup.py` 'PROBLEM badrec ... owner=f35/r0'). A bare badbytes count read as noise and was misattributed to the fix. When a workload reuses inode numbers, check every record against its owner.
- Why: an identity-failed BAST work must never bail. Keeping its ref orphans the inode (ESTALE, busy inodes); dropping it abandons the release, leaving a cached grant undrained (stale data). Fixed in mxfs_dlm_work_stale_dispose (bast_stale_recheck).

## Instruments that read nothing

### Guest disk stats miss SCSI passthrough
[[trap-guest-disk-stats-count-no-scsi-passthrough-caw-and-fua-reads-invisible]]
- `/sys/class/block/<dev>/stat` counts bio I/O only. blk_account_io_start skips passthrough requests (/src/linux/block/blk-mq.c ~1116) unless the queue's `iostats_passthrough` is set; the 6.8.0-101 guests have no such file. On a CAW volume the lock traffic is passthrough (`pal/linux/kern.c` caw_manual_bio -> blk_execute_rq), as are FUA coherency reads (mxfs_scsi_exec_in -> scsi_execute_cmd), READ(16) slot reads and FUA writes.
- lapq_mwl1 (2026-11-18): loaded merge laps showed 98-187 LUN I/Os a node, busy fraction 0.23-0.41, read as "not device-bound". mwl2 with passthrough counted: ~800 commands a node at 33-84 ms each, device fraction 1.2-2.7: device-bound. D-state stacks (`blk_execute_rq`) were the tell.
- Do instead: read the module's `passthru_stats` parameter (added 0.90.138: per kind caw/rd/wr, count, summed and max us, in-flight peak; PR commands not counted) before and after the window; `tests/fourkn_merge_2node.sh` ptstat/ptdelta does this. A module older than 0.90.138 has no counter, so a disk-stat verdict about CAW I/O on it is vacuous.

### DEBUG probe blind after a harness reboot; packaged module autoload
[[trap-debug-probe-blind-after-harness-reboot-and-pool-guest-autoloads-packaged-module]]
- `mxfs_pal_log(MXFS_LOG_DEBUG, ...)` is `pr_debug` (pal/linux/kern.c ~6137), printing only with dynamic debug enabled for mxfs; run.sh's prep enables it. A harness that reboots a node and insmods by hand (tests/boot_fence_wait_bound_lap.sh after its outage) does not, so every DEBUG line is dropped there.
- lapq_bfw4 (2026-11-18): new `P-BOOT-FENCE-DRIVE-OTHER` probe was DEBUG and printed 0 lines in every arm; the fix worked (peer's victim certified first, then this host's, then the mount); the READ's witness clause still failed; re-run with the probe at WARN. A probe a READ grades, on a path reached after a reboot or own insmod, must log at INFO or WARN.
- test3 has the mxfs 0.90.134 package installed via DKMS with /etc/modules-load.d/mxfs.conf, so every boot loads it; a harness insmod then fails `insmod: File exists` (lapq_bfw2 aborted all five arms). tests/boot_fence_wait_bound_lap.sh now rmmods a boot-loaded module first and names its srcversion; any harness that reboots pool nodes and insmods needs the same.

## Kernel log windows and rate limits
Source: `compiled-kernel-log-capture-windows-and-ratelimit-grading-traps`. A count or a missing line read from a rig kernel log is only evidence if the log's window matches the row and the print site is not rate-limited. Three ways it misleads a grade: the log starts too late (false "clean"/"unexposed"), starts too early (false "failing"), or omits lines the code printed (false "path did not run"). Check each before acting on a count or an absence. That article's own sources: [[trap-run-sh-kernlog-is-the-end-of-row-ring-and-heavy-rows-lose-their-first-minute]], [[trap-followed-kmsg-starts-with-the-ring-dump-holding-the-previous-rows-lines]], [[trap-log-repeating-limit-hides-lines-across-laps-on-one-boot]]; it had itself folded `compiled-kernel-log-capture-windows-and-ratelimit-traps-when-grading-rows`, `compiled-kernel-log-capture-windows-and-ratelimit-traps-in-row-grading`, `compiled-kernel-log-evidence-windows-ring-overflow-ratelimit-and-previous-row-bleed`.

### End-of-row ring dump loses the first minute of heavy rows (false "clean"/"unexposed")
[[trap-run-sh-kernlog-is-the-end-of-row-ring-and-heavy-rows-lose-their-first-minute]]
- `run.sh pull_row_artifacts` (`dmesg -T`, run.sh ~:2621) captures each guest's kernel log ONCE, at row end, from a 16 MiB ring. A heavy-logging row (dir_reuse_path_flap with IOTRACE=1 MAPLOG=1 + CREATE_LOAD writes ~300 `buf_io` lines/s, 137k lines) overflows it, so `kernlog_<node>.gz` starts 35-45 s after the row's first fault injection. Zero matches is then NOT "the event did not happen"; it may be outside the window.
- Found 2026-12-05 (session 73, mxfs .138): every lapq_bvf1/lapq_bif1 path-cut row had been graded "unexposed"/"clean" from kernlogs that did not reach the first cut (bif1 lap 5: log from 01:17:44, first cut 01:16:58). A verification count (1 of 6 clean rows) had to be withdrawn. `/mxfs/evidence/netconsole.log` holds only boot lines and does not recover it.
- Do: before grading any "count of X lines" from a kernlog, compare the log's first timestamp with the earliest event the read cares about (e.g. cuts.txt's first act=zombie-on). `tools/pt_zero_grade.sh` prints `covers=yes|no`.
- For fault-injecting heavy-logging rows, follow the kernel log for the whole row (`dmesg --follow` into a node file, pulled at the end): `tests/dir_reuse_path_flap.sh KEEP_KMSG=1` (default), `tests/lib/rig.sh kmsg_follow_start` for rig.sh-based laps.
- A disposition-critical negative read from a ring dump needs this check first.

### A followed log (dump then --follow) opens with the previous row's lines (false "failing")
[[trap-followed-kmsg-starts-with-the-ring-dump-holding-the-previous-rows-lines]]
- `tests/dir_reuse_path_flap.sh KEEP_KMSG` (any "dump the ring, then dmesg --follow" capture) reaches back before the row on purpose (covers=yes), but on a node not rebooted between rows the dump also carries the previous row's lines.
- What bit: `tools/pt_zero_grade.sh` counted whole-file greps. lapq_bvf2 lap 2 (an F row, fix on) graded test19 src_changed_bmbt=1 leaf_zero=1 shutdown=1 corruption=2 (a falsifying grade), all from bif1 lap 50's 02:41:21 refusal (a G control row), 16 minutes before bvf2's first cut. The row itself was clean.
- Rule: window any count from a followed log to the row's own start. pt_zero_grade.sh now filters by the out= directory's UTC stamp and prints `row_start=`. Before acting on a failing grade, compare the timestamps of the offending lines against the row's first cut.
- Provenance: session 74 of run 190acfe1 (2026-12-05).

### mxfs_pal_log_repeating rate limit hides lines across laps on one boot (false "path did not run")
[[trap-log-repeating-limit-hides-lines-across-laps-on-one-boot]]
- `mxfs_pal_log_repeating` (pal/pal.h) keys its limit on the FORMAT STRING, node-wide, for the whole boot: first lines free, then one per interval, doubling up to ten minutes; a site quiet for half an hour starts over. Rig nodes are not rebooted between laps, so a lap 10-20 minutes after another can print zero lines from a site such as P238-FENCE-HOLDER-STATE, P-ADMIT-FINAL-BLOCK-KEY or P-RBLK-* refusals though the code ran.
- Seen 2026-12-04 (session 67, lapq_dst1): lap 1's survivor printed P238-FENCE-HOLDER-STATE every second; lap 3's survivors printed none, which looked like "the acquire pass never ran". Deciding evidence was an UNRATELIMITED line on the same path (xfs_alert 'MXFS foreign replay slot=N: NOT replayed', xfs/xfs_mxfs_recovery.c), also absent, so the worker really did not run.
- Do: before concluding a path did not run from a missing line, check whether it goes through `mxfs_pal_log_repeating` / `mxfs_pal_log_attempt` (or pr_*_ratelimited); if so, find a plain `mxfs_pal_log` / `xfs_alert` on the same path, or set `log_repeat_limit=0` for the lap.
- Related lap-design lesson (same session): which survivor proves a fence is the race's choice (the lowest slot proved on 1 of 7 lapq_rel1 laps); TEST ONLY `dbg_death_fence_delay_ms` on the other survivors steers it (`tests/lio_fence_refusal.sh` `LFR_FENCE_LOWEST_DELAY_MS`).

## Grading traps

### Graders with fixed node names; kept logs are rings, not rows
[[trap-lap-graders-assume-test1-is-x-and-node-streams-are-cumulative-since-boot]] (worker-1, beat-thread verification, round-7 phantom-grant census, 2026-11-18)
1. `tests/bwc_ab_grade.py` assumed survivors test2..test4, X = test1. A `#@pool 4` queue gets free VMs; `lapq_bwv2` ran on test3..test6 with X = test3, grader printed `test2 NO WINDOW`, graded test4 alone and still printed totals (`FORCED F holds=2` instead of 6). Read the node set from the evidence (`win_final_*.txt`, `x=` on RESULT); any `NO WINDOW` means partial grade, never a pass.
2. `/root/dmesg.stream` (`tests/node_kmsg_keep.sh` -> `stream_<node>.txt.gz`) is cumulative since node boot: cut at `mxfs: P-HOSTID-LOAD` (one per module load), take the LAST loads (`tests/bwk_churn_grade.py`). A run's segment ends with the unmount the NEXT prep makes. `run_<test>_<RUN_ID>/kernlog_<node>.gz` (run.sh `pull_row_artifacts`) is `dmesg -T` at row end: the 16 MiB ring, holding EARLIER rows of the same boot; every row of one board run writes `mxfs-rowmark <RUN_ID>-<ns>` with the SAME run id, so a row's own mark is the LAST one with its id. Counting from the first mark attributed 1821 lines to rows that had 570. The ring WRAPS on the busiest node (test1) inside a row, even at 2 nodes: the file then holds no mark; a missing line is not a zero. State per file whether the mark is present. `tests/held_check_census.py` does this.
3. A zero count of a probe line needs: (a) proof the probe could print (`mxfs_probe` is `pr_debug`; `tests/setup/prep_node.sh` loads with `dyndbg=+p`; show a same-file probe present in each file); (b) the coverage from 2; (c) a denominator (counters live in `/sys/module/mxfs/parameters`, in no ring unless the harness writes them). 727 kept runs showed 0 `P106-STALE-EX` lines and could not say how many checks ran; `tests/suite/dir_reuse_coherency.sh` now writes `mxfs-drc-HELDCHK` (checks, real samples, refusals, findings) per row. A site counter is not a sample count: the verify sampler refuses past 2 concurrent verifies (`verify_stats`).
4. Mount-time lines are outside row windows and some print twice: `P-HB-BEAT-THREAD` prints at heartbeat start, at mount and again in the unmount tail; witness an arm from `beat_thread=1` lines inside the window or the ring since last module load. `tests/mass_umount_reps.sh N D 3 ...` makes 3 departure rounds but only 2 remount rounds.
- Related: a queue whose laps take no pool VM (the DRBD pair) needs `#@pool 2 from=test1,test2`, or the previous queue's deferred release (600 s grace) shuts the pair off between steps. A scan of all kept 16/32-node kernlogs is ~28 GB gz on sda (the rig drive): 4 streams, niced, ~8 min.

### drc32 scan duration
[[trap-drc32-iteration-scan-takes-a-minute-per-32-node-lap-run-it-under-the-run-tool]]
tests/drc32_iteration_scan.py <label> <first> <last> greps all six rows' kept kernlogs (32 nodes each) from /mxfs/evidence over NFS. Measured 2026-11-18 grading lapq_rvd1: laps 12-18 (4 six-row + 3 prep/readback laps) took 288 s; laps 4-11 ran past a `timeout 600` in Bash and the scanner was killed at lap 12 (rc=124, output silently ends mid-lap; the Bash tool also backgrounded it at its 120 s cap). Grade 32-node rvl/rvd/drc queues with the ccdirector `run` tool (no 10-minute cap), splitting the lap range, budget ~75 s per six-row lap. Check the output ends with the last lap's INTEG line before reading a clean verdict. tests/rvl_ab_scan.py (cache_coherency rows only) is fast (<2 min for 19 laps).

### noino_reclaim PASS laps carry ESTALE
[[trap-noino-reclaim-lap-pass-carries-estale-errors-fail-comes-from-stall-clauses]] (worker-4, item coldread-estale-live-file)
- In `tests/noino_reclaim_lap.sh` (2/net/mesh/direct integ-soak), RESULT FAIL lists `soak-names ... error=N stall=M`; PROBLEM lines in `soak_<n>.txt` are `[Errno 116] Stale file handle` on renames/unlinks. Every PASS lap carries them too (2026-11-16 lapq_cre1, five PASS laps: error=24-59 per node) because the harness does not fail a lap on them (D-2NODE-SHARED-DIR-RENAME-UNLINK-CONTENTION-RETURNS-EIO-CAW-ESTALE-TCP). The 2026-11-18 lapq_cre2 fix laps failed only on `STALL ... took N s (limit 30 s)` lines.
- Cost: two defect records got a false "cre1 had error=0 / later laps error=0" sentence and each needed an appended correction.
- Before attributing a FAIL, tabulate per node and lap from `soak_{A,B}.txt` the INTEG_SOAK_NAMES/COUNTER `error=` and `stall=` fields plus the STALL lines' max `took`, for BOTH arms and any earlier comparison queue. PROBLEM lines are capped at 20 per node; read the summary `error=` for the true count.
- A switch's A/B split means nothing if its branch never executed; check its probe lines (RECHECK/LASTREF = 0 in every lap) before blaming or crediting it.

### Phase thresholds and unleased load
[[trap-phase-threshold-from-conflated-reads-and-unleased-host-load-voids-load0-rows]]
- Trap 1: lapq_rwl3 (2026-11-18) control arm had to show "recount_ms >= 2000" or be VACUOUS. The 2000 came from lapq_rwl2's "pre-DLM" span of 77 serial AG-header reads, really two passes over 20 AGs: the statfs medium fold (put_super's cancel_work_sync waits for it; starts with P-FREECNT-PEER, before P-SB-SUMMARY-LOCK) and the summary recount (P-SB-SYNC-PRE to P-SB-RECOUNT-DONE). Recount alone was 1.2-2.1 s, so 3 of 4 control node-rows missed the threshold, costing another rig cycle. Find a phase's own start/end probe lines in the kmsg and count its reads between them; never take a bound from a span that only mostly matches a function.
- Trap 2: holding ccdirector's `clyde-sda` does not stop another lane loading sda. tests/net_partition_minority's npmcontend hosts fio, or a 4-node prep, ran unleased beside these laps. Every second of a LOAD=0 row read sda at 100% util; heartbeats slowed past 2000 ms, which looked like the fix's fault until timestamps put them in the seed, before any unmount. tests/caw_relall_wall_lap.sh now prints LOAD0-SDA-BUSY. Write "INVALID if the drive is busy" into a READ before the run; attribute slow beats by timestamp against phase markers.

### 32-node row start and Buffer I/O error device
[[trap-32-node-row-rounds-start-minutes-after-run-sh-names-the-test-and-sd-buffer-io-error-is-not-dm-eio]] (lapq_g32b/g32c, 32/disk/caw/mpath dir_reuse flap rows, 2026-11-16/17)
1. run.sh prints `marked 1 PENDING for <config>: dir_reuse_coherency` right after preflight; at 32 nodes round 1 begins ~3 min later (mount/setup across 32 guests). tests/dir_reuse_path_flap.sh's wait_mark gave up after a flat 30 s with no DRCph mark, so all three g32b flap rows made 0 cuts (VACUOUS); at 8 nodes the gap fit in 30 s. A "no progress for N s means stopped" timer must start only after the first progress mark of THIS row. `dmesg -w` replays the whole ring first: snapshot the line count before waiting. fork_samples.txt (10 s counter samples with wall times) shows when rounds began.
2. `Buffer I/O error on dev sdX, logical block N, async page read` during a path cut is the failed PATH device's own error (buffered readahead of the raw sd device by a prober, after `rejecting I/O to offline device`), not an error dm-multipath returned. tests/path_flap_read_exposure.py matched any `Buffer I/O error` as dm_eio and graded g32cf1 EIO-SURFACED falsely; fixed to `Buffer I/O error on dev dm-` only. dm-N = multipath returned it; sdX = path, absorbed.
- Per-node fork counters in dir_reuse_path_flap RESULT lines are cumulative since the prep's module load; per-row = difference between consecutive rows.

### Unmount wall split
[[trap-unmount-wall-half-is-in-put-super-before-dlm-shutdown]]
- lapq_gbd2w4 (D-2TCP-SURVIVOR-RX-THREAD-HELD-IN-GOODBYE-DRAIN-UNMOUNT-OVER-30S): H-GB3 graded with P-TAUTH-TEARDOWN-STATS, whose window starts at 'DLM shutting down'. With every ledger store commit delayed 5 s, about half of each unmount wall came BEFORE that mark, in put_super (departer 40.5 of 54.4 s): serial ledger commits (inode EX re-acquires, SB summary lock/unlock on ino 180355073's resource, and `mxfs_dlm_ag_force_release_all` PHASE 2, one synchronous commit per self-mastered AG, P5U-AGUNLOCK lines 5.1 s apart). The hypothesis looked falsified only because the window was wrong.
- Split every unmount from kmsg timestamps: 'Unmounting Filesystem' -> 'DLM shutting down' -> 'DLM shutdown complete'. Self-mastered AG releases print `P5U-AGUNLOCK ... rc=`; peer-mastered print no rc and are instant.
- From 0.90.138, P-TAUTH-UNMOUNT-STATS (marked at put_super entry, with pre_dlm_* fields) and P-UMOUNT-AGPUB cover the whole unmount; grade from those.
- The release-all ack barrier gives up after a 3 s no-progress stall bound (ceiling 30 s). When a master's commit takes longer than 3 s, the departure is declared unclean (P-DEPART-UNCLEAN-UNACKED) and the survivor runs recovery.

## Rig operation

### ccdirector tool silent 1800 s
[[trap-ccdirector-tool-silent-1800s-means-own-mcp-server-stuck-in-nfs-open]] (worker-1, 2026-11-18)
- Symptom: a ccdirector MCP tool (acquire, resources, run) aborts "sent no response or progress for 1800s" while `ccdirector status` (CLI) shows the units free and this worker waiting.
- Cause: the session's own ccdirector MCP server (python3 child of the claude process) in uninterruptible sleep in `nfs_set_open_stateid_locked`, an NFSv4.1 open on /src.
- A retry harms: the first request stays queued as a ticket at the head of the resource queue; as it fits the free units, nothing behind it is granted, blocking every other worker, until the owning claude process exits.
- Check before any retry (comm, stat, wchan only, never cmdline): walk up from `$$` to the process whose comm is `claude`, then three times one second apart print each child's pid, comm, state (field 3 of /proc/<pid>/stat) and /proc/<pid>/wchan. A python3 child in state D in nfs_set_open_stateid_locked on all three samples = affected session.
- Cure: end the session, call no ccdirector tool again, `kill -KILL <python3 pid>` (NFS wait is killable) then `kill -TERM <claude pid>`; the pool relaunches the worker with a working server and the dead ticket is dropped. Record state first on the defect record or transcript.

### vm-pool lease vs run.sh configuration lock
[[trap-vm-pool-lease-does-not-cover-run-sh-configuration-lock]]
run.sh takes a host-wide lock per configuration name (`/tmp/mxfs_config.<config>.lock`, e.g. `3-disk-caw-mpath`) regardless of pool VMs. Holding `vm-pool` and lane leases does not stop another worker's same-config run with a different group (e.g. `--group pool-test4-test5-test6`). lapq_bli5 (2026-11-18): two of four fix-on path_fabric rows printed `ERROR: configuration 3-disk-caw-mpath is held by another run: ... --group pool-test4-test5-test6` after `MXFS_CONFIG_LOCK_WAIT_S=120`, rc=3; no row ran, both INVALID, replacement queue needed. Set `MXFS_CONFIG_LOCK_WAIT_S` long enough to outlast a neighbour's row (600 s worked in lapq_bli5b); the wait is recorded in `.waits` and does not count against the row's bound. Grade every row line for that ERROR before counting it.
