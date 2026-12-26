---
name: compiled-870-evo-qd1-latency-phases-unreproducible-and-status-answers-measured-only
description: cmpbench 870 EVO QD1 drift; measured-only status answers; owner scoping rules; rig traps: /run noexec, capped P74 probe, i_dlm_stale mark
metadata:
  type: feedback
tags: [compiled, cmpbench, 870-evo, reproducibility, status, owner-correction, proxmox, gfs2, state-dir, training, rig, trap, vacuous-verdict, coherency]
---

Central topic: bench/cmpbench reproducibility on clyde's Samsung 870 EVO (v-sata LUN) — latency-bound (QD1) phases wander with the drive's own state and no script setting pins them — plus the owner's rules on status answers (measured facts, never an unconditioned finish time), four scoping corrections on what to run, where, and against what reference (training load, GFS2, Proxmox, run-output location), and a closing section of assorted rig/instrument traps where a harness result looked like a filesystem verdict but measured something else. Absorbs `compiled-owner-scoping-corrections-training-gfs2-proxmox-vm-numbers-and-run-output-location` and `compiled-rig-instrument-and-install-traps-noexec-run-capped-probe-and-stale-mark` (the latter is an assorted group with no shared topic with the rest).

## fio-own-buf rand_read_buf: IOPS = 1 / per-read latency  `trap-a-qd1-phase-on-the-870-evo-follows-the-drives-own-per-read-latency-and-no-harness-setting-fixes-it`
- fio-own-buf's rand_read_buf on XFS (v-sata, 1 node) qualified at 0.32% (5924/5905 IOPS) one afternoon, then deviated -6.6%, -7.5%, -3.5% that evening. A week of "make one run reproduce" had assumed the scripts could pin it.
- Measured 2026-11-01 with tests/cmpbench_run_monitor.sh beside each run: buffered reads under libaio run one at a time (wl/fio.sh), so IOPS = 1/per-read latency. 1/IOPS = guest device latency (fio disk_util read_ticks/read_ios) + a constant 17.2-17.6 us in all runs.
- Host iostat on sda (the 870): drive wait 70-100 us. Path above the drive (guest minus drive) held at 76-78 us. turbostat: pinned CPUs at 2400 MHz throughout. Drive never idle >1 s from prepare to end of read (not the 6.8 s SLC->TLC trigger). No guest timer fired. Host CPU 96% idle.
- Five back-to-back runs, nothing changed: 5088-6034 IOPS (17%), drive wait 100/87/90/90/70 us; temperature 26-34 C did not predict it. The afternoon-vs-evening "shift" was a coincidence of a few samples.
- 32 parallel buffered readers measured the guest page cache (271k-301k IOPS, 10.5%), not the drive.
- mkfs discard never reaches the drive: SCST thin_provisioned=0, image fully written, /mxfs without discard.
- Astra consult: a consumer SSD's internal state is history dependent and has no reset; two agreeing runs show repeatability within one drive state, not across states. A 2% band at ~170 us/read allows only ~3.4 us of movement.
- Apply: two qualifying runs agreeing clears nothing for a QD1 phase on this drive; look at the drive's own per-read wait across several runs before trusting a band.
- Owner decision 2026-11-01: fio-own-buf runs 3 times per benchmark row and reports the MEAN. bench/cmpbench/report.py `RUNS` is the one table (cmpbench.sh wl_reps, bands.py check/verdict/qualify, the report all read it); every other workload runs once.
- Do not propose or apply a script change for a fix whose mechanism was not measured first. The owner had to point out the troubleshooting rule after a "change the read phase" recommendation; the diagnostic run then disproved it.
- cmpbench_luns.sh fill refuses while the guest's iSCSI session is still registered on the target after a row powers test11 off; a fill between rows needs that session gone first.

## 870 EVO SLC->TLC move after ~6.8 s idle  `trap-870-evo-moves-writes-from-slc-to-tlc-after-6s-without-a-command-reads-after-a-gap-measure-its-pace`
- What bit: tree-walk's cold `find` on XFS (1 node, v-sata LUN, 870 EVO 2TB, fw SVT03B6Q) took 0.846-0.962 s (12.6%) over four runs from the same saved guest, while two runs had once agreed to 0.3%. Host block trace (`trace-cmd record -C mono -e block:block_rq_issue -e block:block_rq_complete -f 'dev == 8388608'`, matched by `bench/cmpbench/blklat.py`) showed two regimes per walk: first 150-1,550 of 3,228 reads at median ~115 us (p90 ~175, no stalls over ~200 us), the rest at median ~89 us (p90 91), boundary elsewhere every run.
- Mechanism (`bench/cmpbench/drivefold.py` / `tests/drive_fold_probe.sh`): writes land in SLC cache; after NO command for ~6.8 s the drive moves them to TLC, oldest first, at a pace that varies per trial: 1 GiB read back in write order after 12 s idle had 25% moved in one pass, 53% in the next; after 24 s, 82% vs 97%. Last ~5-15% never moved within 48 s.
- After 1, 3 or 6 s idle the whole region read at ~85-87 us (SLC): six trials of six.
- ANY command restarts the idle clock: one 4 KiB read every 2 s through a 15 s gap moved nothing (two trials); 15 s with no command moved 75%.
- SLC reads ~86 us, moved (TLC) ~115 us, same as random reads of old data (`tests/drive_wake_probe.sh`).
- The walk reads in about the order the untar wrote, so how far the drive got in the ~12 s between untar and walk (remount + 10 s start delay) set the walk's time.
- Apply: any timed phase reading back earlier-written data must start within a few seconds of the drive's last command (cmpbench starts read-back phases 3 s after remount: `wl/tree.sh soon`, integrity's hash). Never "wait it out": the drive never finishes and the pace varies.
- A filesystem with periodic disk I/O (MeshXFS's disk heartbeat) never lets the drive idle, so its reads always found SLC while XFS/GFS2 drifted into the window: a fairness problem as well as noise.
- Two runs agreeing does not clear a latency-bound phase: find agreed 0.3% in one pair, spread 12.6% over four. Look inside the phase (per-100 ms latency shape) when a short QD1 phase wanders.
- `phasedisk.py` (phase vs clyde's diskstats) splits guest read latency into drive and path; `blklat.py` gives per-read latency/sector over a phase.
- Turning C1E off took ~6-7 us off every host-only QD1 read (115 -> 109 us); the governor changed nothing; neither caused the regime switch.

## Status answers: measured facts, never an unconditioned finish time  `feedback-status-answers-give-measured-facts-never-an-unconditioned-finish-time`
Owner, 2026-11-01 (run ccd46ef8, session 11), after several sessions each quoted a finish time ("two hours", "30 minutes", "85 minutes", "done by 7 AM Sunday") that came and went:
> "every time I ask you about a status or anything like that you spew [...]. That's a flat-out lie"

Why the estimates were wrong:
- Each assumed every remaining run would pass and nothing new would turn up; each round found a new variance source (870 EVO SLC-to-TLC move, tar/zstd pipe vCPU placement, guest code placement...) and fix-plus-rerun cycles were never in the number.
- Later sessions repeated an earlier estimate (e.g. "a GFS2 row takes about an hour") as fact though that row shape had never run under the current harness.
- Scope promises were broken silently: a session agreed "a script that already reproduced is done, I won't run it again", and a later session started a full two-row rerun of every script.

Apply (any task, any project):
- Status = what has finished with its measured duration, and what is running now with the step it is on.
- Give a finish time only when it rests on a measured duration of the same thing under the same harness; say it holds only if every run passes and what happens otherwise (failure = fix and reruns, no end time until then).
- For never-run-in-current-form work, say there is no measured time and when there will be one (e.g. "after GFS2 row A, I'll have its measured time").
- Never repeat a previous session's estimate without checking what it was based on.
- When the plan changes against something the owner was told (rerunning what was declared done, longer scope), say so in the next status, with the reason.

## Owner scoping corrections (benchmark/integrity work, 2026-11-02 and 2026-11-03) — from `compiled-owner-scoping-corrections-training-gfs2-proxmox-vm-numbers-and-run-output-location`

### Training on clyde blocks only timing-dependent work `feedback-clyde-training-blocks-only-timed-benchmark-rows-not-defect-work`
Owner, 2026-11-03, after a session said clyde's v-sata LUN could be used "not at all while you train": "ill say what can happen while training and doing defect work is not timing dependant so it can absolutely happen".
- While the owner runs training (or other load) on clyde, hold only timing-dependent work: cmpbench (bench/cmpbench) rows, qualifications, the untar A/B, anything judged against bands or a pace bar.
- Defect work and correctness tests on clyde's VMs (the MeshXFS rig, the integrity suite's pass/fail rows) are not timing-dependent and may run. A stall bound such as the 30 s stall limit is a hang detector, not a pace measurement.
- What runs during training is the owner's call: when unsure, say which category the job is in and why, rather than holding everything.

### Do not use GFS2 to prove or qualify tests `feedback-do-not-use-gfs2-to-prove-or-qualify-tests`
Owner, 2026-11-02, on seeing GFS2 rows queued to prove new integrity workloads: "your not using GFS for testing again are you?" ("again" = it had come up before, never recorded).
- Background: the approved 0.90.137 plan said new integrity tests must pass "on XFS or GFS2 first"; a session ran integ-samefile on 2-node GFS2 and queued integ-reflink/stall/soak and a guests-* qualification on GFS2. GFS2 also voids its own runs (withdrew in its own unmount during md-shared, 2026-11-01), so it is a poor yardstick for whether a TEST works.
- Apply: prove a new integrity workload or qualify a benchmark workload on XFS one node, then OCFS2 two nodes for the cross-node case. Not GFS2.
- GFS2 stays a ROW of the comparison (MeshXFS vs GFS2, OCFS2, XFS) and of the integrity matrix; it just is not the reference deciding whether a test is sound.
- Changed: GFS2 integ-reflink/stall/soak rows and the p-qnap GFS2 guests qualification were stopped; cross-node proof moved to OCFS2 2-node.

### Proxmox: VM numbers only `feedback-proxmox-benchmark-is-vm-numbers-only-host-level-numbers-are-useless`
Owner, 2026-11-02 (verbatim): "we don't care about host level numbers. They can suck it. No [...] admin cares about them, none of them. Zero admins care about host level numbers." Then: "kill the host workload testing - its useless". Earlier same day: "Nested Proxmox hosts are no place for the VM benchmark ... admins care about how well something runs on a virtual machine."
- On the Proxmox tracks (p-qnap, p-drbd) a benchmark row runs ONLY the VM workloads (guests-*); never host workloads (fio-*, md-*, tree-*, devtree, integ-*) on pve1/pve2. Supersedes the earlier note in compiled-benchmark-script-development-and-bench-platform-reproducibility that "for MeshXFS both matter" and the CetraFS "secondary host-level section".
- A session queued all host workloads on the Proxmox pair because cmpbench's default lists include them; the owner stopped it mid-campaign.
- Flaw found the same day in wl/guests.sh: guests are LINKED clones of a qcow2 template (qm clone --full only for the template). Owner: "do proxmox admins run linked clones? doesnt the initial write a linked clone mean qcow expansion?" Yes: on directory storage a linked clone is an empty qcow2 overlay; guest-io's first writes (fio 1 GiB file, seq write first, then 4K random writes smaller than the 64 KiB cluster) measure overlay allocation and copy-on-write, not a VM disk in use. Production VMs are mostly full clones / installs / restores.
- Apply when reworking guests-*: full clone per guest (qcow2 on dir storage, Proxmox default preallocation), fio region written once before measuring steady state, first-write cost reported separately if at all; keep admin-facing timings (full clone, boot, snapshot, backup, live migration).
- guest-io numbers from linked-clone runs (p-qnap 2026-11-02) are not comparable or publishable; their provision/boot/snapshot/backup/migrate timings stand.
- report.py does not table guests-* metrics yet (io.<guest>.<phase>.json, timings.txt); shows guests-* as pass/fail.

### Run output goes in the XDG state dir, never the source tree `feedback-run-output-goes-in-the-xdg-state-dir-never-the-source-tree`
Owner, 2026-11-02 (verbatim): "move the bench/cmpbench/results OUT OF THE [...] SOURCE TREE ... put them in /mxfs/bench/results or something", then "dont we have a state dir it can go into or something? and a lun image doesnt go into a state dir does it?" and "there's standard stuff for this type of data to go into ... I'm just looking to get it out of the source tree".
- Run output (driver logs, per-run kernel logs, fio/mdtest results, qualification rows, dev probes, release result sets, shakeout) is per-host state. It lives in `${XDG_STATE_HOME:-~/.local/state}/mxfs/bench` (benchmark) and `.../mxfs/integrity` (integrity suite). One definition: `harness/state.sh` (BENCH_STATE, INTEGRITY_STATE; CMPBENCH_STATE / INTEGRITY_STATE override) and `harness/state.py` for Python readers. New harnesses, probes and reports default their output dir from there, never `$CB/results*` or `$REPO/...`.
- LUN images are NOT state: `/mxfs/cmpbench/cmpbench_sata.img` backs the device under test and stays on the measured drive.
- Do not put run output on `/mxfs`: it is /dev/sda, the Samsung 870 EVO the v-sata rows measure; logging there loads the drive being timed (the driver already refuses a guest root on that drive: test11's root there cost seq_write 495 vs 512 MiB/s). Owner suggested /mxfs; the XDG dir on the root NVMe was chosen for that reason and the owner agreed the standard location was the point.
- Done (0.90.137): moved bench/cmpbench/{results,results-qual,results-dev,results-0.90.134,results-0.90.135,shakeout} (1.6 GB) to ~/.local/state/mxfs/bench/ by rename. Repointed: cmpbench.sh, vm_package.sh, platform_qual.sh, qualify.sh, qualify_rows.sh, report.py, status.py, tests/iscsi_path_cpu_probe.sh, tests/fio_buf_parallel_read_probe.sh. 14 defect records citing old paths got an appended evidence note naming the new root.
- Older CHANGELOG entries, memories and queue files still name bench/cmpbench/results*/...: read as ~/.local/state/mxfs/bench/results*/... with the same suffix.

## Assorted rig/instrument traps — from `compiled-rig-instrument-and-install-traps-noexec-run-capped-probe-and-stale-mark`
Three traps where a harness or instrument result looked like a verdict about the filesystem but measured something else.

### /run is noexec on rig guests `trap-rig-guests-mount-run-noexec-so-a-test-installed-helper-there-dies-203-exec`
The rig's Ubuntu guests mount /run as `rw,nosuid,nodev,noexec` (`findmnt -no OPTIONS /run` on test31, 2026-11-05). An executable a test puts there cannot run: a systemd unit whose ExecStart names it dies at once with `Main process exited, code=exited, status=203/EXEC`; a direct call returns 126.
- Cost: tests/suspended_node_evict.sh installed tools/mxfs_rejoin.sh as /run/mxfs/mxfs_rejoin for the fenced-node rejoin A/B (lapq_sne1, session 68). The kernel sent the uevent and udev started mxfs-rejoin@sda.service as designed, but the unit could not exec, so the first fix lap measured nothing about the fix and read like a refutation (HEAL none) until the unit's journal line was read.
- Install test-time executables on the root filesystem (e.g. /usr/local/sbin, removed in the test's EXIT trap); unit files, udev rules and state can stay under /run.
- Make the install step execute the program once (rc 126 = cannot execute) and refuse the lap before the fault is injected, so a broken install is an ABORT, not a measurement.
- When a lap fails because a userspace piece "did nothing", read its own journal (`journalctl -u <unit>`) before reading the failure as the hypothesis being wrong.
- Packages install the real thing to /usr/sbin, so this is harness-only, but a lap that installs by hand must be checked against the package's paths separately (`dpkg-deb -c` of the built .deb).

### Capped peer probe makes "no event in the interval" vacuously true `trap-a-capped-peer-probe-makes-no-event-in-the-interval-vacuously-true`
P74-GRANT (dlm/dlm.c) is capped at 8000 lines per module load and logs every inode grant. A 27000-file tree build on the creating node exhausts that node's budget before the workload under study begins.
- A classifier asking "did any EX grant to the peer fall between this task's admission and its lookup" reported 628/628 CURRENT for lap dsxf1, 2026-11-04: a confident wrong negative. The peer's grant lines ended during the tree build, so no peer generation could fall in an interval. B's own log also ran out 10 s before the lap ended.
- Before trusting a "nothing happened in the interval" verdict from probe lines, find each node's cap and the time of its last line. Mark every interval after either cutoff UNPLACED, never clean.
- Prefer a check needing one node's log only: grant generations are one per-lock sequence across nodes, so a generation in (g_adm, g_op] that B never received went to the peer. That still needs B's log uncapped.
- Count the probe's lines against its cap first (`grep -c` = 7999/8000 is the tell). `tests/stale_op_timeline.py --classify` now prints the cap and the cutoff.

### Directory stale mark is not a stale base `trap-dir-stale-mark-is-not-a-stale-base-compare-the-platter-changecount`
`stale_dir_op_n` and `P-STALE-DIR-OP` (dbg_stale_dir_op_log) count directory lookups that ran while `i_dlm_stale` was set. The mark means "this node may be behind", not "the base is out of date"; several paths set it on a current base:
- **src=5, aborted release:** `mxfs_dlm_bast_process` sets the mark (xfs/xfs_mxfs_bast.c:5294) before `mxfs_bast_nl_entry_cleanup` (:5385) decides the release. The abort exit (P15-REL-ABORT / P15-REL-ACQ-INFLIGHT, "the grant is kept") leaves it set on a grant never given up. 492 of 628 in lap dsxf1, 2026-11-04.
- **Own grant / epoch move read as a handoff:** P63-HANDOFF / P65-EPOCH-ADOPT fire on a grant directly following this node's own previous grant, after the peer logs P64-MASTER-HANDOFF. That bumps dir_gen and owes a reload of a directory nobody else changed.
- **Laggy EVICT-RING-DIRMOD notices** bump dir_gen past loaded_gen during a hold.
- Why it matters: an A/B judged on stale_dir_op_n can read a fix as a regression (dir_bast_arrival_wait raised it from +3 to +628 with no real stale read), or mask a real regression under false positives.
- Never dispose of an integrity record on the raw stale-op count.
- `dbg_stale_dir_op_log=2` (build 66769F17B58999C777277CF on) FUA-reads the directory's platter inode at each stale-marked op and prints `plat=CURRENT|STALE|AHEAD|DIFFERS` with both changecounts. `tests/dir_owed_nested_lap.sh STALE_LOG=2` tallies verdicts and grades plat=STALE=0.
- A control arm serving the bailed fork must show plat=STALE>0: that is the instrument's proof it can see a stale base; read it before trusting any fix-arm zero.
- `tests/stale_op_timeline.py <evidence> --classify` places each op against the lock's grant generations.
