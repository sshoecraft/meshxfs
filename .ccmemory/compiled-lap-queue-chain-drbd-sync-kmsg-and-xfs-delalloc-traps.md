---
name: compiled-lap-queue-chain-drbd-sync-kmsg-and-xfs-delalloc-traps
description: Assorted traps: lap queue label reuse/chain kills, DRBD sync stalls, hypothesis re-test, kmsg per-instance grading, XFS dir addname, cluster delalloc
metadata:
  type: feedback
tags: [compiled, trap, lap, drbd, kmsg, xfs, delalloc, assorted]
---

Assorted group (clustered loosely; folded from `compiled-lap-harness-queue-chain-drbd-sync-kmsg-and-xfs-dir-delalloc-traps`, split out of the cmpbench merge because the combined article would approach the size ceiling): traps hit while running lap queues and writing lap harnesses on the MXFS rig, plus two XFS-behavior traps that lap designs got wrong.

## Lap queues and chains

**Queue label reuse overwrites old campaigns** `trap-a-lap-queue-label-may-already-exist-list-it-before-writing-the-queue-file`, `trap-killing-a-lap-chain-by-pattern-hits-every-chain-that-names-its-log`
- 2026-11-05: writing `tests/evidence/lapq_ipc1.queue` for a new batch silently replaced an earlier session's `lapq_ipc1.queue` (power-cut reruns; stopped three times, never ran a lap, role taken by lapq_epw1/epw2). The Write tool said "updated" instead of "created"; that word was the only sign. Old text was not committed, so gone. New queue moved to label lapq_ipx1; a note was appended to `lapq_ipc1.out`, whose lines described a queue that no longer existed.
- Labels are short (3-5 chars) and reused across sessions; `.out`, `.log`, `_N.console` and evidence dirs (`tests/evidence/<stamp>_<harness>_<label>`) all key on them.
- Before choosing a label: `ls tests/evidence/lapq_<label>* tests/evidence/*_<label>* 2>/dev/null` must print nothing.
- If Write says "updated" for a file meant to be new, stop: something was overwritten.
- Defect records cite queues by label (`lapq_ipc1 (the power-cut reruns)`), so a reused label makes an older record's pointer read as the new batch.
- Also hit: `tests/lap_queue.sh <label>` writes consoles `lapq_<label>_<n>.console` fresh each lap (the `.log` is appended). Writing `lapq_dsl1.queue` for a new campaign overwrote a 2026-11-04 campaign's queue file and its lap-1 console.

**Re-chaining mid-campaign** (run fb383e90 session 61, 2026-11-05)
- A chain's cmdline is `tests/lap_queue_chain.sh <after-log>[,<after-log>...] <bound> <label> <queue>`. Killing "the f4a1 chain" with `tools/mxfs_pgrep.sh 'lap_queue_chain\.sh .*f4a1'` also matched the hsb1 chain, whose AFTER list was `lapq_pwb1.log,lapq_f4a1.log,...`; hsb1 (must run alone on the rig) was left unchained. Match the LABEL argument positionally (read `/proc/<pid>/cmdline`, compare the 4th argument after `tests/lap_queue_chain.sh`), or kill only a PID read from the `.out` line the chain printed.
- A chain whose predecessor already wrote QUEUE DONE starts immediately, and the old chain you meant to replace may have started first. Old f4a1 chain had started f4a1 on g2e a minute earlier; the new hd3g queue then ABORTed both laps at stage=prep (g2e busy), and a second f4a1 chain waiting on hd3g was seconds from starting a duplicate f4a1 on the same group. Order: stop the old chain FIRST, re-read the predecessor's log (newest QUEUE START), then start the new.
- `nohup setsid ... &` printing `[1]+ Done` right away is setsid's wrapper exiting, not the chain; confirm with the chain's own `waiting for ...` line in its .out.

## DRBD rig sync `trap-drbd-rig-up-initial-sync-stalls-every-other-lane`
- `scripts/drbd_rig.sh up` does a full initial sync of the 20 GiB pool LUN N1 to N2 (~148 MiB/s, ~139 s). Both pool LUNs live on the clyde filesystem holding every other lane's LUN and the guest images, so it is a lane-wide I/O event.
- Measured 2026-11-05 (session 61) while tests/lun_pool_drbd_guard_lap.sh ran on g2: lapq_hd3f laps 7-8 (g2e death probe) ABORTed at stage=dirtier (40 creates + 40 dir fsyncs per round, ~0.2 s/round normally; first round began >20 s after launch) during sync windows 03:32:15-03:34:33Z and 03:35:03-03:37:22Z. lapq_sdc2 lap 3 (g2d, CAW dir_owed_nested) ran ~60 s slow in round 1 and was killed at its 540 s bound (rc=124).
- Never run drbd_rig.sh up beside timing-sensitive lanes. For a lap needing DRBD attached/UpToDate/Primary-Primary that never reads the device's data, set `DRBD_RIG_SKIP_SYNC=1` (new current UUID, bitmap cleared; replicas differ wherever nothing was written through DRBD; never use for a lap that reads or checks data). tests/lun_pool_drbd_guard_lap.sh defaults to it.
- Same mechanism as tools/lun_pool.sh's snapshot comment: bulk writes into that filesystem's page cache stall the target's writes to every LUN.

## Hypotheses on long records `trap-a-new-hypothesis-on-a-long-record-can-be-a-variant-its-own-history-already-disproved`
- D-2NETMESH-BOTH-NODES-WITHDRAW-HB-LEASE-EXPIRED-UNDER-SEQ-WRITE-0-90-132 (2026-11-05). 2026-10-28 the record logged "DISPROVED and removed: pacing the heartbeat to a 2 s period" (`dl_hb_paced`): 8-node sustained_io A/B, paced arm 3 suspensions and 73 beats abandoned at the 2 s hb_io bound vs 0 and 3 for control. Reason: overrunning cycles start the next at once, so every node's heartbeat I/O meets in the 32 KiB slot region back to back, and SCST holds a read overlapping a COMPARE AND WRITE until it completes.
- 2026-11-04 H-SIO6 part 1 (`dl_hb_read_anchored_sleep`: sleep until one interval after the monitor read was ISSUED) was built (A3240A7BAA6DD2126AE88DF) and defaulted ON: same mechanism. 12-run A/B (lapq_hsa1) failed the same way: fix runs suspended on 8/8 and 3/8 nodes with 140-159 abandoned heartbeat I/Os per run; control 3/3 pass with 7-14 abandoned. The hypothesis never cited the 10-28 disproof; the record had ~30 segments, disproof in the middle.
- Before a new hypothesis: `tools/defects.py show <id> > file`, grep for `DISPROVED`, `REFUTED`, `removed`, `control ... PASS`; list what was tried; state why the new one is not one of those or why the earlier test does not apply.
- "Shorten the cycle / issue sooner" for the heartbeat is presumed harmful; on SCST LUNs heartbeat I/O rate is what convoys.
- Default a new fix OFF (1 = test arm) until its A/B passes; defaulting on ships the refuted behaviour into every board run on that build.

## kmsg capture grading `trap-pf-keep-kmsg-logs-open-with-the-previous-rows-tail`
- `tests/mpath/lib.sh` keeps each node's followed kernel log of a path row as `tests/evidence/board_<run>_<row>/kmsg_<node>_fromnode.gz` (PF_KEEP_KMSG=1, or any failed row). The follower starts with the node's ring, so the file OPENS WITH THE PREVIOUS ROW'S TAIL (P-probe bursts, unmount, module exit). A module's exit lines (F4-REGISTRY-TOTAL, P286-F4-ORPHAN, P-BUF-LEAKED-TOTAL, ...) are printed by the NEXT row's prep (MXFS_FORCE_PREP reloads the module), so a row's own exit is in the next row's file, or only in the ring if nothing ran after.
- lapq_f4a1 (2026-11-05) alternated control/fix rows on one node pair. Per file, each fix row "had" 7-9 P285-F4 submit_gen=0 lines and an orphan (the control row's lines, same timestamps); per instance the fix rows were 0/0.
- Grade per module instance: merge every capture of the node, drop duplicate lines, sort by kernel uptime stamp, cut at each `Mounting V5 Filesystem <uuid>` (each prep's mkfs gives a new uuid; rejoin remount repeats the uuid). `tests/f4_ab_grade.py <node> <board dirs...> [dmesg.txt]` does this for F4 counters; copy its segmentation for other probes.
- For the LAST row's module exit, read the node's ring (`dmesg`) before anything reloads the module; save as evidence.
- `zcat kmsg | grep -c P287` also matches sibling probes (P287-ICWR-* vs P287-F4-SUPPRESSED-COMPLETION): match the full probe name.

## XFS directory addname compares no names `trap-xfs-dir-addname-compares-no-names-in-any-format-node-included`
- A harness predicted a duplicate-name insert in a NODE-format dir would fail EEXIST (and in a dirty transaction shut the node down) while shortform/block/leaf would add a second entry. Wrong: no format compares names on insert.
- `xfs_dir2_node_addname` (xfs/libxfs/xfs_dir2_node.c ~2395) calls `xfs_da3_node_lookup_int`, inserts only on -ENOENT. With `XFS_DA_OP_ADDNAME` the leaf lookup is `xfs_dir2_leafn_lookup_for_addname` (~634-781): walks the hash run for a data block with free space, ALWAYS returns -ENOENT (~780), never compares a name. Only `xfs_dir2_leafn_lookup_for_entry` (lookup/remove/replace) returns -EEXIST.
- `xfs_dir_canenter` is the same addname with inum 0 and JUSTCHECK, so a space check cannot see the name.
- Only protection is the caller's lookup (`xfs_dir_lookup_locked`, name-comparing). Upstream relies on the VFS; MXFS must re-check under the parent's cross-node EX lock (xfs_create's Mode A lookup, `ns_insert_recheck` for symlink/link).
- Measured: tests/ns_insert_race_lap.sh lapq_nsr1 lap 7 (nsrnc1, FORM=node, 2000 entries, ns_insert_recheck=0) listed the name twice on both nodes, no EEXIST, no shutdown; fix lap (nsrnf1) refused EEXIST via the re-check. Directory blocks are fs blocks (mkfs_mxfs XFS_DIRBLKLOG 0, 4 KiB): >~500 entries is node format.
- A duplicate name naming two live inodes keeps link counts consistent, so a checker that resolves entries and compares nlink passes it; tools/chk_mxfs now compares each directory's names (de_names_report).

## Cluster mount: no delalloc, no post-EOF blocks `trap-cluster-mount-buffered-writes-allocate-at-write-time-no-post-eof-blocks`
- A lap needing real blocks past EOF (close-time trim, xfs_file_release -> xfs_free_eofblocks) wrote 64 KiB appends + fsync expecting speculative preallocation; the peer read 8192 512-byte blocks for 4 MiB: nothing past EOF.
- Why: pal/linux/xfs_iomap.c xfs_buffered_write_iomap_begin ~2027-2041: `if (mp->m_mxfs_dlm && !READ_ONCE(mxfs_dbg_cluster_delalloc)) return xfs_direct_write_iomap_begin(...)`. Cluster mounts never make delayed allocations (each host's free-space counter would over-commit; tests/pve_delalloc_overcommit.sh lost data). Buffered writes allocate unwritten extents at write() time via the direct path, sized to the write, EOF-aligned only (xfs_iomap_eof_align_last_fsb); no speculative prealloc. `dbg_cluster_delalloc` module param (default 0) is the test-only way back.
- An extent size hint leaves post-EOF blocks: set on the EMPTY file (FS_IOC_FSGETXATTR 0x801c581f / FS_IOC_FSSETXATTR 0x401c5820, struct fsxattr 28 bytes, fsx_xflags |= FS_XFLAG_EXTSIZE 0x800, fsx_extsize = 1 MiB), write 4 MiB + 4 KiB: last allocation rounds to 5 MiB (esize=4198400 eblocks=10240, tests/evidence/20261104T151959Z_joinoblf_jofcc2). xfs_can_free_eofblocks exempts only DIFLAG_PREALLOC/APPEND, not EXTSIZE, so a later close of a file opened for write trims them. Keep the file open on the writer (forked child holding the fd) or its own first close trims first.
- Placement: a node's data goes near the file's inode, i.e. the creator's AG. Data V wrote into a file W created did NOT land in V's AG (lapq_jof2 jofic1: froze ag_mask=0x100 where V's own files were; K's free never parked). To put blocks in a node's AG, let that node create the file.
