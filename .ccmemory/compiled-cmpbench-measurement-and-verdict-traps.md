---
name: compiled-cmpbench-measurement-and-verdict-traps
description: cmpbench traps (gate vs unmount, PR clear, fio direct, drop_caches, mdtest, atime, NUMA); GPT consults go through codex exec, not the ask_gpt tool
metadata:
  type: feedback
tags: [compiled, cmpbench, bench, gfs2, ocfs2, reproducibility, trap, fencing, mdtest, fio, numa, gpt, codex, consult]
---

Two unrelated topics share this article: (1) cmpbench harness traps, (2) how to consult GPT (codex CLI, at the end).

cmpbench (`bench/cmpbench`) runs the same workloads (md-shared, md-private, tree-walk, tree-untar-rm, integrity, fio-shared-stripe, integ-partition, integ-powercut) on GFS2, OCFS2 and MeshXFS clusters and compares them. These are the traps where harness state or host state, not the filesystem, produced the number or the verdict. Where per-run work counters were identical and time or verdict still moved, the cause was what the harness left behind (kernel-log window, fencing keys, cluster locks, phase alignment, guest memory placement, what mdtest timed). Everything in the cmpbench sections was measured on 2-node GFS2 unless noted.

## Verdicts: the gate window and fencing

### The kernel-log gate runs before the unmount
`trap-cmpbench-kernel-gate-scans-before-unmount-so-a-withdraw-during-unmount-reads-as-umount-fail`

- Row `bench/cmpbench/results-dev/rest300/v-sata/gfs2/2n/20261031T170836Z`, md-shared r2, 2-node GFS2, Ubuntu 6.8.0-101 guests, seen 2026-10-31.
- `cmpbench.sh` runs `gate` (dmesg from the run's mark, KPAT) and THEN `retire_fs` (unmount on every node at once, then fsck). The gate scanned at 17:23:25. At 17:23:26 test11's GFS2 logged `Transaction error -30: Unable to write revokes.` and withdrew (trace: glock_work_func -> do_xmote -> rgrp_go_sync -> gfs2_log_flush -> gfs2_withdraw). The unmount of the withdrawn fs then hung past its 180 s bound.
- gate.txt read `GATE_OK` then `UMOUNT_FAIL`. The step files `steps/umount.<node>` were overwritten by the row-end unmount (UMOUNT_OK), so nothing in the result dir named the withdraw.
- Mechanism, read from /src/linux/fs/gfs2: unmount's shutdown log flush clears SDF_JOURNAL_LIVE (log.c ~1129). A demote of a dirty rgrp glock arriving then (the other node is unmounting too) runs rgrp_go_sync -> gfs2_ail_empty_gl -> __gfs2_trans_begin, which returns -EROFS when the journal is not live (trans.c ~88-100), logged at glops.c:127. Upstream 7.1-rc7 logs and returns there; the 6.8 guest kernel withdrew.
- Found only by booting test11 again and reading `journalctl -b -1 -k`. Guest journald is persistent, but a fresh row power-cycles the guests, so read it before the next row.
- Apply: a run's kernel-log verdict must cover its unmount too (scan again after `retire_fs`, before the next run), and step files reused by later steps need per-run copies. A UMOUNT_FAIL is a finding about the filesystem until its kernel log says otherwise.

### SCSI PR cleared after the cluster stack registered its keys
`trap-clearing-scsi-pr-after-dlm-controld-unfence-leaves-gfs2-unfenced`

- `bench/cmpbench/node/fs.sh` ran `pr_clear` (sg_persist register-ignore + CLEAR) before EVERY run's mkfs. dlm_controld registers each node's fence_scsi key only when it starts (`unfence scsi` in dlm.conf), so from the first run's mkfs on, GFS2 ran with no registrations at all.
- What it produced (2-node GFS2, v-sata, 2026-10-31):
  - integ-partition: each side's fence_scsi "fenced" the other in ~1 s with nothing to preempt. Both removed the peer from the lockspace and replayed the peer's journal while the peer was still writing (dmesg on both: `remove member`, `Replaying journal`, zero reservation conflicts); fsck.gfs2 rc=4 afterwards. A harness-made split brain, not a GFS2 result.
  - integ-powercut: the victim's rejoin ran dlm_controld's unfence, which registered its key and created a fresh write-exclusive-registrants-only reservation. The survivor, unregistered, hit `reservation conflict` on its next journal write 3 s later and withdrew (cycle 2 of both runs, identical).
- Fix: clear reservations once per row from one node BEFORE any node starts the stack (`fs.sh prclear`, called by cmpbench.sh), never between GFS2 runs; record `FENCE_PR keys=[..] reservation=[..]` in config.txt. After: keys 0x1 0x2 + WERO reservation, powercut 5/5 cycles both runs, partition passes both runs (same keeper each time), fsck clean.
- Apply: anywhere a test clears or resets SCSI PR state (sg_persist --clear, LUN reset, target restart), ask who registered the keys and when. A cluster stack that registers at daemon start (dlm_controld unfence, pacemaker fence_scsi unfence, MeshXFS at mount) will not re-register just because a run started. Verify fencing is armed by reading the keys (`sg_persist --in --read-keys`) during the run, not by the stack's config. A "fence" that completes in ~1 s with zero reservation conflicts on the loser is the signature of fencing with nothing to preempt. A clear racing a peer's unfence (two nodes clearing in parallel at stack start) has the same effect: do it once, from one node, before starting.

## Workload generators: what the job and the benchmark actually measure

### fio `common()` sets no `direct=1`
`trap-cmpbench-fio-common-block-has-no-direct-check-the-generated-job-file`

- In `bench/cmpbench/wl/fio.sh`, `common()` (ioengine, iodepth, time_based, ramp, runtime) does NOT set `direct=1`; each job section adds it itself. When fio-shared-stripe's private [global] (which had direct=1) was replaced with `common()`, the job silently became buffered I/O.
- Symptom on 2-node GFS2: about 740 IOPS per node (not ~20k), the per-second rate capped at exactly 1024 (verify_backlog), and about 4,800 inode-glock DLM requests per node per run. A gfs2_glock_queue ftrace with a stacktrace trigger (gltype==2 && state!=2) showed EX from gfs2_file_buffered_write and PR from gfs2_file_read_iter's buffered path. Three pairs of runs were spent theorizing about fio file reopens before the trace showed it.
- Rule: after editing a fio job generator, read the generated `job.<node>.<phase>.fio` in the run dir before believing a result (grep direct). On GFS2, direct I/O to one file from several nodes holds the inode glock DEFERRED on all of them (18-20 DLM requests per run); any buffered read or write on that file forces SH/EX and ping-pong.

### mdtest in one shared directory: the phase rate mixes solo catch-up, and the after-phase hook runs inside the timing
`trap-mdtest-shared-directory-phase-rate-mixes-solo-catch-up-and-hooks-time-themselves`

Measured on 2-node GFS2, `bench/cmpbench` md-shared (mdtest 4.0.0, `-W 60 -n 1000000`, every rank in one directory), 2026-10-31.

- The phase rate is not the shared-directory rate. With a stonewall, mdtest stops every rank at 60 s, takes the max item count, then has each lagging rank create up to it ALONE (`updateStoneWallIterations`, mdtest.c:1120-1144, continuation at :1203-1217). In one shared directory the ranks split the directory lock unevenly (53,319 vs 45,104 items at the stonewall), and the lagging rank's catch-up is uncontended: 8,215 files in 1.96 s (~4,190/s) against 1,640/s for both ranks together. The phase rate (items / phase time) mixes the two by how far apart the ranks were, plus the `-Y` sync after the phase (0.22 s in one run, 1.01 s in the next): 1,714 vs 1,687 ops/s for the same split.
- The contended rate is mdtest's own stonewall figure: sum of every rank's `stonewall hit with N items` (printed per rank at `-v`, mdtest.c:1124) over the `File creation (stonewall): T sec` time (:1401). It repeated to 0.12% and 0.5% within rows. The ops/sec column of that `(stonewall)` line is NOT a rate: it prints `stonewall_item_sum` (and showed 0.000 on rank 0).
- `--saveRankPerformanceDetails=<csv>` gives each rank's `time_before_barrier` per phase, which shows whether ranks finished apart. In unlink they finished within 0.3-0.45 s of each other, so unlink has no solo tail; its variance came from elsewhere (drive read latency, see the cmpbench drive notes).
- Stat of each rank's own files in a shared directory never leaves the node on GFS2 (1 inode DLM request per node in the whole phase) and lasted under 1 s: it measures local cache speed, the same thing md-private's stat measures.
- Phase hooks: `--run-cmd-before-phase` runs before `t_start` (outside the timing). `--run-cmd-after-phase` runs in `phase_end()` after `t_end_before_barrier` but before `t_end`, i.e. INSIDE the reported phase time (mdtest.c:277-302; the help text at :2310-2311 says so). Instrument with before-phase snapshots plus one after mdtest exits (`bench/cmpbench/node/mdsnap.sh`, `bench/cmpbench/mdphase.py`).
- Apply: any mdtest phase over a shared directory with unequal rank progress reports a mix. Report the stonewall figure for create (`bench/cmpbench/report.py` `m_mdtest` does), and check per-rank times before trusting any other phase's rate.

## Cluster-lock state at phase start

### drop_caches leaves a clustered fs's locks with the writer: remount between the write and the read
`trap-drop-caches-does-not-release-cluster-locks-remount-for-cold-cross-node-reads`

Measured on 2-node GFS2, `bench/cmpbench` (0.90.136).

- tree-walk: node 1 extracts the tree, every node drops caches, every node runs find. Node 1's find took 2.2 s in one run and 7.8 s in the next: it still held the glocks it took creating the tree, so it walked whatever part it reached first at local speed. The slowest node's figure moved 44%.
- integrity: each node writes a tree, both drop caches, then the next node hashes it. The hash took 14.3 s in one run and 16.3 s in the next, because the reader pulled about 13,000 inode locks off the writer, at a pace set by GFS2's demote hold times. With a remount it took 9.0 s and reproduced within 0.4-1.3%.
- Rule: on any clustered filesystem (GFS2, OCFS2, MeshXFS), "caches dropped everywhere" is not a cold, symmetric starting state. Unmount on every node and mount again (node 1 first) between the step that writes and the step that reads: `bench/cmpbench/wl/remount.sh`.
- Related, same session, phase alignment: a node that runs two timed phases back to back (find, then ls -lR) overlaps the other node's first phase by however far ahead it got. Start each phase on every node together, at a sub-second shared instant. Whole-second sleeps from each node's own clock leave nodes a second apart whenever the launch straddles a second boundary.

### A cross-node readdir updates atime and takes the owner's directory locks
`trap-cross-node-readdir-updates-atime-and-steals-gfs2-directory-locks`

- cmpbench tree-untar-rm on 2-node GFS2 (v-sata, 2026-10-31): each node untars its own tree, then each tree is counted (`find -type f`) from the OTHER node, then every node rm's its own tree. rm ran 10.3-15.2 s across five rows although every node did identical work each run (6,252 reads, ~395k DLM requests, identical lock census).
- Mechanism (verified): the reader's readdir updates atime on every directory it reads. relatime updates when atime <= ctime/mtime, and freshly extracted directories qualify (tar restores mtime; ctime is now). On GFS2 an atime update needs the inode glock EX, so the reader took EX on all 5,457 of the owner's directories (census: each node EX on its own non-directory inodes PLUS the other tree's directories, its own directories UN; the owner's tree dir atime = the count's timestamp). The owner's rm then recalled every directory lock, and each recall's cost depended on whether the reader's journal still held the dirty atime (gfs2_logd timing). OCFS2 reproduced the same script (rm 0.24%) because its atime_quantum (60 s) skips atime on directories that new.
- What worked: remount every node (`wl/remount.sh`) + drop caches between the cross-node read and the next timed phase: rm 36.1-37.6 s across three rows (cold now: 89.9k inode reads per node). drop_caches alone does not release cluster locks.
- Apply: in any multi-node workload, a step that READS on node B what node A just wrote changes lock ownership on a clustered fs even though it writes nothing; atime makes reads into writes. Before timing a later phase on A, remount everywhere (or don't read cross-node in between). When per-run work counters are identical but time moves, look for which node holds what locks at phase start, not for different work. Checking tools: GFS2 `/sys/kernel/debug/gfs2/<fs>/glocks` (count `G:` lines by n:<type>/ and s:<state>), `sbstats` (dlm: line per lock type = DLM requests, summed over CPUs).

## Host and guest: memory placement and first-touch faults

### Unbound guest RAM is migrated by NUMA balancing, and host first-touch faults show up as guest sys time
`trap-bench-guest-memory-numa-placement-and-first-touch-faults-charged-as-guest-sys`

- Found on clyde (2 NUMA nodes, kernel.numa_balancing=1) with `tests/guest_host_fault_probe.sh`. It samples the QEMU fault counts, KSM, the NUMA hint/migrate counters and the cgroup memory.numa_stat once a second, and reads only /proc/<pid>/stat and status, never maps.
- pin.sh pinned the vCPUs to node 0 but did not bind memory. test11 booted with 400 MiB on node 1. During one integrity copy, NUMA balancing took 55,900 hint faults and migrated 10,881 pages. test11's QEMU took 102,827 faults, and tar's guest sys time was 3.02 s against 2.36 s, so the copy took 7.6 s against 5.7 s. Where memory lands at boot depends on each host node's free memory at that moment.
- Without immediate allocation, the first workload after a boot took 24,625 host first-touch faults and the next run took 28. The guest counts host faults handled in the vCPU thread as its OWN system time, not as steal: steal read 0 throughout.
- KSM was on (run=1) but pages_sharing stayed 0. It was ruled out.
- Fix, now in the definitions: `virsh numatune <g> --mode strict --nodeset 0 --config` plus `<memoryBacking><allocation mode='immediate'/></memoryBacking>`, both in place at boot. After the fix, host faults per copy fell to 0-5 and integrity copy reproduced within 0.3-2.1%. pin.sh apply refuses an unbound guest, and cmpbench config.txt records mem_alloc and mem=node0, so bands key on them.
- Diagnostic that pointed here: tar's user CPU was constant across runs while its sys CPU moved 14-19%.

## GPT consults go through the codex CLI

Folded from `compiled-gpt-consults-go-through-codex-cli`; its single source was `feedback-ask-gpt-through-the-codex-cli-not-the-api-tool`.

Owner, 2026-12-25: "for GPT: can you use the codex cli instead?" The `mcp__ask_gpt__query` tool runs on API credit, which was used up for days while the release title waited for it. `codex` is signed in with the owner's ChatGPT account, so it needs no credit, and answers in 5 to 15 s.

**Rule:** a question for GPT goes through `codex exec`. Its default model is `gpt-6.3-astra`, so it can stand in for the Astra consult when that tool is out of credit too.

**How to call it** (codex-cli 0.180.0), from an empty directory so that the prompt is all it sees:

```
codex exec --skip-git-repo-check --ephemeral --sandbox read-only --web-search disabled \
  --no-read-memories --no-subagents --effort high --color never \
  -C <empty dir> -o <answer file> - < <prompt file> > <log> 2>&1
```

- The default effort is `none`: give `--effort high` for anything that matters.
- `codex login status` says whether it is signed in.
- `/src/mxfs` is a trusted project in its config: never start it there without `--sandbox read-only`. It is an agent and may run commands and edit files.
- The line "This thread is configured to ask a human for approval" is a warning; the run goes on.

**Release titles:** the prompt and the rule on what a title must carry are in [[compiled-release-procedure-banner-table-and-ship-on-pass]]. GPT copies the three-item shape of the style example and drops the fourth point (three runs, each a different one missing). Say "the title line itself must name all of these: ..." and list them.
