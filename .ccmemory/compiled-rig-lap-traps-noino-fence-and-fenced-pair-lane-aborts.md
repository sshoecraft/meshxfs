---
name: compiled-rig-lap-traps-noino-fence-and-fenced-pair-lane-aborts
description: Assorted rig/lap/harness traps: noino churn, fenced-pair inhibit, /run tmpfs, LUN pool lock, prep wiring, dmesg sweeps, forge PR, lap grading, reaper
metadata:
  type: feedback
tags: [compiled, rig, lap, noino, fence, drbd, harness, tmpfs, lun-pool, dmesg, scsi-pr, reaper, trap]
---

Assorted group (no single topic): traps where a rig, harness, prep step or lap reports a failure or pass that comes from rig wiring, tooling or an evidence gap, not from the filesystem. None is ever a reason to widen a timeout or loosen a gate. Sections: A no-inode laps, B fenced-pair lane aborts, C /run tmpfs exhaustion `compiled-rig-lap-node-run-tmpfs-exhaustion`, D LUN pool lock `compiled-lun-pool-lock-holding-breaks-lane-prep`, E prep wiring / sweep verdicts / forge writes / lap grading / reaper `compiled-rig-prep-device-wiring-dmesg-sweep-and-forge-reservation-traps`.

# A. No-inode release laps: stat of evicted files is vacuous
Source: `trap-no-inode-releases-come-from-shared-dir-churn-not-stats-of-evicted-files`

**What bit us:** a lap meant to drive MXFS's no-inode release path (xfs/xfs_mxfs_noino.c, mxfs_noino_drain_fence) did it this way:
- node S created 40 files, synced, and ran `echo 2 > /proc/sys/vm/drop_caches`;
- the peer then stat'ed them.

The peer drew 40 `v5_bast ... mode=3` BASTs on S, each served in ~10 ms, and no fence line ever appeared. That was VACUOUS 6 of 6 laps across two lanes. Those BASTs are not no-inode releases (they are PR BASTs served without the no-inode drain fence).

**Separate trap:** with the frozen item the only thing in the AIL, the fence's push target (`ail_max`) is that item itself, so the fence lands at once. The node must keep committing newer items behind it.

**What works:** run tests/mpath/pathload.py on both nodes. Its create/rename/unlink churn in one shared directory makes a peer reuse inode numbers this node still holds a corpse grant for, and that is the no-inode release. tests/noino_acq_takeover_ab.sh documents the mechanism (H-AT1). Exposure is still probabilistic: about one 30 s window in two at 2 nodes.

**Also: never edit a lap script while a lane is running it.** bash reads scripts incrementally. Two edits mid-lane here made those laps' results meaningless; write a new queue after the lane ends.

Record: D-8CAWMPATH-SURVIVOR-SHUTS-DOWN-ON-NOINO-EFI-WEDGE-DURING-PEER-FENCE.

# B. Lane steps after a fenced pair abort and get named to the wrong record
Source: `trap-lane-batches-after-a-fenced-pair-abort-and-get-named-to-the-wrong-record`

**What bit us (session after 67, 0.90.134):** the g2 lane ran the third_vote run and then the yield-scan, marker and fsx runs. Third_vote lap 3 restored the rig's ssh node fence, and test1 power-fenced test2 during the remount. tools/rig_fence_virsh.sh left `~/.local/state/mxfs-rig-fence/test2.inhibit`, and nothing in scripts/drbd_rig.sh step_third_vote_test releases it.

**What followed:**
- Lap 4 aborted at power-up.
- Then two whole controls ran 10 laps each in 24 s, all ABORT at prep with exposure 0, and printed "10 of 10 laps failed with the fix out".
- All 20 aborts were attached as cells of the yield-scan and marker records.

**How to apply:**
- After any DRBD or fence lap in a lane, read the lane's next step logs for `fenced and inhibited` / `could not start` before trusting a control.
- A control that finishes 10 laps in seconds measured nothing.
- Move the aborted laps' cells with `tools/defects.py update <wrong record> --drop-cell ... --drop-why` to a record that names the real cause.
- Release a stale inhibit only with `tools/rig_fence_virsh.sh release <target> <episode> <requester>`, after its episode is over.
- Guest journals on test1..32 are `Storage=volatile`, so a powered-off or fenced boot's logs are gone. Evidence must be captured inside the step: dmesg, `drbdsetup events`, the fence handler's own log.
- Record: D-DRBD-THIRD-VOTE-RESTORE-POWER-FENCED-LIVE-TEST2-AND-LEFT-IT-INHIBITED.

# C. Node /run tmpfs full kills pathload silently; laps grade VACUOUS
Source: `compiled-rig-lap-node-run-tmpfs-exhaustion` (itself from `trap-node-run-tmpfs-full-kills-pathload-silently-and-laps-grade-vacuous`; session 86, lane g2_a20, 2026-10-24).

## What bit us
- tests/fenced_ledger_rig_lap.sh (/run/fledger_<label>) and tests/noino_fence_efd_hold_lap.sh (/run/noinoefd_<label>) put each node's pathload logs in /run, a ~360 MB tmpfs, and never remove them.
- Fifteen fenced_reason laps left ~70 MB each on test1; /run reached 100%. From then on every pathload started on test1 died on its first write.
- Signs: a 0-byte `pid` file, an empty `.out` with no traceback (stderr is in /run too), no python3 left running, nothing in dmesg or the journal.
- Twelve noino laps then graded VACUOUS stage=no-fence: S's load never ran, so R ran uncontended (`mutex_busy=0`) and no fence came.

## How to spot it
- A lap's `<node>_load.txt` holds only `LOADREC_END` (no PATHLOAD, MAXOP_MS or ERRS line), and `STAGE <node>:  max_op_ms=` is empty.
- Check `df -h /run` on the node before reading anything into a VACUOUS or ABORT verdict.

## Aborted laps leave loads running
- A lap that ABORTs after starting its loads leaves them running. The next lap's forced prep reformats the volume under them (millions of ERR ENOENT in their ops.log), and they keep filling /run.
- Touch `/run/<lap>_<label>.stop` on both nodes after any aborted lap.

## A lane's own grep can be a vacuous negative
- g2_a20 step 6 grepped `*load_postmortem*`, but those laps write `test<N>_load.txt`, so the glob matched no file. Read the files directly before citing a negative.

Records: D-RIG-LAPS-LEAVE-LOAD-LOGS-IN-NODE-RUN-AND-A-FULL-RUN-KILLS-THE-NEXT-LOAD, D-NOINO-LAP-ABORT-LEAVES-ITS-LOADS-RUNNING-INTO-THE-NEXT-LAP.

# D. Holding the LUN pool lock on purpose breaks running lanes' prep
Source: `compiled-lun-pool-lock-holding-breaks-lane-prep` (from `trap-a-precheck-holding-the-lun-pool-lock-breaks-running-lanes-preps`).

## What bit (2026-10-24, session 80)
- The precheck of `tests/batch_lap_wait_lap.sh` held the LUN pool lock for 20 s on purpose (`tools/lun_pool.sh quiet sleep 20`), four times in three minutes, while seven lanes ran.
- Lap pw9c10 of a peer_window control on g8b started its prep in that window: run.sh waited 18 s for the pool lock and its quiet preflight 19 s more, so its prep (84 s of its own work) took 121 s against the lap's own `timeout 120 ./run.sh ... prep_cluster`.
- The lap ABORTed at stage=prep and was recorded INCOMPLETE.

## Why
- Almost every lap wraps its own prep in `timeout N ./run.sh ... prep_cluster` (about 490 such sites in 290 files). That inner bound counts any wait on another lane's lock.

## How to apply
- Never run anything that holds the pool lock, the power-up lock or the host perf lock on purpose while lanes run. Run such prechecks when `tests/evidence/lanes/*/` show no live lane, or put them in a lane queue after the others (`scripts/lane_after.sh`).
- When a lap goes INCOMPLETE with 'STAGE prep rc=124', read its prep.log 'pool lock waited N s' lines and the pool's lock.log (`$(lab_need paths pool)/lock.log`, holds over 10 s with pid and command) to name the holder before anything else; that pair is the evidence the failure was infra.

# E. Rig wiring and harness verdict traps
Folded from `compiled-rig-prep-device-wiring-dmesg-sweep-and-forge-reservation-traps`; its Part 2 was folded from `compiled-lap-grading-and-review-evidence-traps` (session 8815bf68, 2026-10-24) plus traps from `compiled-batch-control-fix-switch-scoping`.

## E1. Prep fails on device identity: the node or device is not wired for this rig

- **Platform sets made of rig VMs.** The `ubuntu2404` verification set lived on test5..test8 (moved there from test3/test4 after the same trap at 4 nodes). The first 8-node boards (`NODES=8 tests/board_4node_chain.sh ... tcp cawd`) died in 60 s with `PREP FAIL: bad nodes: test5(unmounted) ...` and `NODE_PREP_FAIL: device identity: ...:shared-lun-0 ... absent`. test5..8 held one iSCSI node record, for `plat-ubuntu2404`, and none for `:shared`. `prep_node.sh` refused, which is its job. `NODE_PREP_FAIL: device identity ... absent` is rig wiring, never a filesystem verdict, and `tools/criteria.py` classes it as rig noise. Fix: platform sets are VMs of their own, named `<platform>-N` and never `testN` (`ubuntu2404-1..8`, clones of test5); test5..8 got their platform record deleted, the `mxfs` package purged, and the `:shared` record (`node.startup = automatic`) created and logged in. Before the first board at a new node count, check each rig node has exactly one node record naming `:shared` (`iscsiadm -m node` on test1..testN). `trap-a-platform-set-made-of-rig-vms-is-met-unwired-when-the-rig-grows-to-include-them`
- **The `tcp` condition is wired to a rig that no longer exists on the multipath fleet.** `tcp` is run.sh condition 1 (TCP DLM over the LIO tcm_loop rig, LUN XML-wired into guests as `/dev/sda`); `caw` is condition 4 (dm-multipath, `/dev/mapper/mpatha`). On the multipath fleet `./run.sh 32 tcp prep_cluster` dies in prep_fs with `FS_PREP_FAIL: /dev/sda (sda) is claimed by: dm-1 ... This deployment condition's rig is not wired on this fleet`. The 32/tcp column's 20 PASS cells are from the older rig/build. To exercise TCP DLM on the current fleet: `MXFS_DEV=/dev/mapper/mpatha MXFS_CRIT=/src/mxfs/criteria.tcpmp.json ./run.sh 32 tcp prep_cluster`. `MXFS_CRIT` keeps results off the primary board, because cells are keyed `<N>/<dlm>` with no rig dimension and a different rig would silently overwrite the column in place. The force_transport gate in `d0286_tcp_wedge.sh` / `d0287_remaster_measure.sh` checks transport, not rig, so it is still satisfied. `trap-32-tcp-condition-device-is-xml-sda-use-mxfs-dev-mpatha-and-mxfs-crit`
- **Bare `run.sh prep_cluster` on the 2-node QNAP TCP rig.** `MXFS_FORCE_PREP=1 ./run.sh 2 tcp prep_cluster` without `MXFS_NODE_LIST=test1,test2` and `MXFS_DEV=/dev/disk/by-path/ip-192.168.1.4:3260-iscsi-...-lun-0` picks the fleet default `/dev/sda` and fails in 13-20 s with the same `claimed by: dm-1` error, after it has already unmounted and unloaded the nodes. Every following harness then exits in 1 s with `INFRA: precondition not met (A='<id>' B=' ')`. Three rig steps were wasted. On this rig never call run.sh prep by hand; drive through `tests/sess511_chain_0756.sh <label> <steps>` (11 = held rejoin arm, 12 = delayed sameboot arm 1), which exports both variables. If a one-off prep is unavoidable, export the two first. `trap-bare-run-sh-prep-on-the-qnap-2node-rig-needs-mxfs-dev-and-node-list-exported`

Common lesson: the `/dev/sda claimed by dm-1` and `device identity ... absent` strings mean the device or node binding is wrong for the rig under test. Check the condition's rig, the exported `MXFS_DEV`/`MXFS_NODE_LIST`, and the iSCSI records before reading anything into the failure.

## E2. Sweep verdicts that count nothing as zero or count the previous run

`tests/tmpfile_churn_kill.sh` (tck) produced two consecutive false FAILs of the node_death_replay board row on 0.27.7 while the FS behaved correctly. Three compounding flaws, all fixed:

1. ssh-timeout counters summed as zero. A `timeout 60 $SSH` sweep that hit rc=124 wrote a bare header with no counters, and `sum()` treated the node as all zeros. A replayer whose ring provably held both victims' "foreign replay of slot N complete" lines gave frc=0 < victims=2, a false FAIL; the same gap can hide a real shutdown on an unreported node, a false PASS. Fix: command hoisted to `TCK_SWEEP_CMD`, one retry pass, then `SWEEP_MISSING` fails the lap closed. An evidence gap is a verdict, never a zero.
2. The `--no-prep` lap greps cumulative dmesg. `arm_prep` clears rings; lap 1 of the board row does not, so the recovery WAIT counted the previous run's replay-complete lines and released at +21 s, before heartbeat expiry (~62 s), unmounting the fleet mid-death-window. frc=0 was then legitimate (recovery never ran) but looked like a real no-replay defect. Fix: `dmesg -C` on every node at `--no-prep` lap start.
3. 36 separate full-ring greps per sweep against a 16 MB printk-flooded ring on a pegged 1-2 vCPU VM exceeded 60 s, which produced the rc=124s in (1). Fix: dump the ring once to `/tmp/tck_ring` and grep the file.

After all three the row passed (316 s / 470 s) with WAIT released at the genuine +77/+79 s and frc=2/2 on both laps.

Rules: any harness that sums per-node counters must fail closed on a missing per-node report; any cumulative-dmesg grep must be windowed by ring clear or marker. Other harnesses with the same shape are suspect across back-to-back runs: `d526_mass_unmount_verify`, `fr_mount_barrier_fail`, `rman_matrix`. Also: run.sh retains fail logs at `/tmp/run_<name>_<RUN_ID>`; the `logs: /tmp/tmp.*` path it prints is deleted at exit, so harvest the `run_*` copy. And `rman_matrix.sh`'s `$1` is the evidence dir, not an arm; `rman_matrix.sh base_shared base_shared base_shared` runs two arms with evidence in `./base_shared`. `trap-a-cumulative-dmesg-sweep-produces-false-verdicts`

## E3. Raw LUN writes are refused unless the writer holds the reservation or nobody does

In `tests/authtail_mount_unwind.sh` lap s91b the survivor was unmounted first and the peer destroyed, and two seconds later the forge ran from the unmounted survivor: `SG_IO write failed: status=24 ...`. `status=%u` is decimal (`tools/recov_forge.c:338`), so 24 = 0x18 = RESERVATION CONFLICT, not the FUA problem named in the first output line (the FUA fallback had already fired and the retry was `fua=0`). The LUN is held WRITE EXCLUSIVE via SCSI PR; only the holder may write. A VM `destroy` kills the guest instantly but the appliance purges the key with the iSCSI session on its own, much longer schedule, so the destroyed peer still held the reservation. Reads are unaffected (`recov_forge dump` and `save` succeeded from the same node), which is what makes it confusing.

- Issue a raw LUN write from a node that is mounted and holds the reservation, or from a state where nobody holds it.
- `tests/d513_fswide_abort_preserves_death.sh` works from an unmounted survivor because it destroys the victim first; the still-mounted survivor fences and takes the reservation, and its own later unmount releases it. Copying its forge step into a harness with a different node order reproduces the failure.
- A cleanup write on the way out (restoring a forged slot) has the same problem and is worse: a terminal forged record left behind refuses every later mount including the next prep. Give it a bounded retry that outlasts the appliance's purge delay, and report tries and wall so a slow purge is visible.

`trap-a-raw-forge-write-to-the-shared-lun-is-refused-while-another-initiator-holds-the-reservation`

## E4. Laps and their evidence

### Attributing an INCOMPLETE lap to infra needs node dmesg and every lock holder named
`technique-infra-proven-proposal-needs-node-kmsg-window-and-every-lock-holder-named`

"No MXFS signature" cannot rest on a harness log being silent, and a blocking lock's holder left unnamed leaves an MXFS unmount stalling under the lock not ruled out. For an INCOMPLETE lap, what it takes:
- Each node's own dmesg ring for the window, pulled after the fact: `dmesg --time-format iso | awk '$1 >= "<start>" && $1 < "<end>"'`. Show the ring reaches back to boot, state the capture command, and show any repeated benign line (e.g. one 'reservation conflict' pair per module load) is the baseline at every load.
- Every holder named down the chain: the pool lock (`run.sh` preflight under `lun_pool.sh quiet`) -> the power-up lock (`lab_power.sh up` of each lane) -> for each holder, the host journal's libvirtd 'Domain id=N name=...' and systemd-machined 'terminated' lines, proving the VMs booted from off.
- Re-run every disposition-critical negative yourself (e.g. no other domain started in the window).
- Lane logs give step windows. lab_power's own 'host power-up lock held' line exists only when the caller keeps its output.

### Lap helper `on()` returns grep's rc, not the remote rc
`trap-lap-on-helper-rc-is-greps-not-the-ssh-commands`

tests/fourkn_merge_2node.sh's `on() { timeout ... ssh ... | grep -avE '^Warning:...'; }` returns grep's status: 1 when the killed client printed nothing, 0 when anything printed. A lap testing `rc=124` on that line could never see an overrun and graded every lap VACUOUS (tests/merge_overrun_lap.sh).
- `fuser -m DIR` on a directory that is no longer a mount point counts every user of the root filesystem (~130), and misses a looping bash worker with no file open at that instant.
- Apply: grade overruns from measured walls against the bound, holds from /proc/mounts plus `ps -C <comm>`. Never trust rc through a pipeline without PIPESTATUS.

### lane_after.sh matches a lane's wait log
From `trap-draft-run-sh-in-drafts-tree-becomes-lap-tree-root`: scripts/lane_after.sh picks `ls -dt lanes/<name>_*`, which also matches `<name>_wait.log`. A wait log newer than the lane dir keeps it waiting.

### The VFS retries ESTALE lookups, hiding xfs_lookup give-ups
`trap-vfs-retries-estale-lookup-so-workload-errors-miss-resolver-giveups`

Linux retries a path walk that returned -ESTALE (LOOKUP_REVAL), so a single xfs_lookup give-up is invisible to userspace. Measured on 4/disk/caw/mpath path_mount_degraded, typeflip_relookup_shell_dead=0: 5 shell-dead give-ups on test7, every pathload op ok (err=0).
- P201-RELOOKUP is mxfs_probe_ratelimited, so pairing give-up lines with relookup lines fails past ~10 per burst.
- Apply: a lap grading a lookup/resolver fix must read a module counter of the outcome (atomic_t + module_param_cb with mxfs_dbg_atomic_param_ops, write resets), not the workload's error count or ratelimited probe lines.

### kmsg_<node>_fromnode.gz holds the ring since boot
`trap-kmsg-fromnode-holds-ring-since-boot-count-after-pf-mark`

The path rows' kernel-log follower (tests/lib/rig.sh ~292-305) starts by dumping the node's whole dmesg ring, so `kmsg_<node>_fromnode.gz` in a `board_*` dir holds every line since boot, including earlier rows on the same boot. A fix-off path_mount_degraded run "showed" 10 `why=shell-dead` relookups that need the fix on; they were byte-identical to the previous fix-on run's lines, from before this run's PF-MARK.
- Apply: `zcat f.gz | sed -n '/PF-MARK/,$p'` before counting any probe per run. Plain `grep -r` also skips the .gz files entirely, so use zgrep/zcat.

## E5. Own-rig argv flag and the VM-pool reaper

### Own-rig configuration in a probe's argv masks own-rig bugs

Folded from `compiled-criteria-own-rig-flag-argv-trap`; raw source `trap-criteria-import-sets-own-rig-flag-from-any-argv-config` (via `compiled-batch-control-fix-switch-scoping`). A probe or lap carrying an own-rig configuration in `argv` cannot reproduce a caller's environment that names no configuration, because `tools/criteria.py` sets `MXFS_OWN_RIG` from `sys.argv` at import.

Mechanism:
- `tools/criteria.py` runs, at import time, a scan of `sys.argv[1:]`. If any argument matches `<n>/<class>/<method>/<attach>` and that attachment has its own board (`data/configurations.json` `attaches.<a>.board`, e.g. drbd), it does `os.environ.setdefault("MXFS_OWN_RIG", "1")` and switches CRITERIA to that board.
- That is a property of the PROCESS's command line, not of the call. A probe that imports criteria (directly, or through `tools/defects.py`, ...) and passes `2/net/mesh/drbd` as a command-line argument gets the own-rig flag for free, so it cannot observe a bug whose whole shape is "the flag was not set".

What happened, 0.90.134, D-RELEASE-RUN-BOARD-VERDICT-GRADED-NO-ROW-OF-AN-OWN-RIG-BOARD:
- The lap `tests/release_board_verdict_lap.py` called `board_verdict(cand, sys.argv[3], ...)` in a `python3 -c PROBE root cand 2/net/mesh/drbd board` subprocess.
- With the fix out it passed 20 of 20 laps (measured nothing). With the inputs moved to environment variables it failed 20 of 20 with the fix out, and the fixed tree passes.

Apply:
- A probe or lap that must reproduce a caller's environment passes configurations through env vars or stdin, never argv, and pops `MXFS_OWN_RIG` and `MXFS_CRIT` from the child env.
- Before trusting a fix-out lap, apply the fix diff in reverse by hand and run ONE lap: if it does not fail, the lap is not measuring the defect.

### run.sh's VM-pool reaper powers off unheld nodes 600 s after run.sh exits

Folded from `compiled-lap-batch-traps-control-probe-and-vm-reaper`; raw source `trap-run-sh-vm-pool-reaper-powers-off-unheld-nodes-600s-after-it-exits` (via `compiled-batch-control-fix-switch-scoping`).

Mechanism:
- Every `run.sh` starts `( setsid tools/vm_pool.sh release --after $$ <its nodes> )` (`run.sh:378`).
- Once that `run.sh` exits, the reaper polls `sudo virsh domstate` every 30 s. If a node stays unheld for the whole grace (600 s), it runs `scripts/lab_power.sh down` on it (`tools/vm_pool.sh:107-122`). It shuts off every node nobody holds, mid-lap.
- "Held" means one of: `run.sh`'s node lock `/tmp/mxfs_node.<vm>.lock`; a vmhold `/tmp/mxfs_vmhold.<vm>.lock` (any flock, shared is enough); the whole-rig run lock.

What happened (bitten 2026-10-23, session 16 of run 9aa0fe9b):
- A lane formed g2 with `run.sh prep_cluster` (ended 00:56:02Z), then ran harness laps outside run.sh, which held nothing.
- At 01:06:05Z, 600 s later, test1/test2 got an ACPI poweroff in the middle of lap 4. Laps 5-10 ended INCOMPLETE ("srcversion != tree ()").

Signature:
- no `sudo virsh shutdown` in the journal (`lab_power.sh` calls virsh without sudo);
- `sudo virsh domstate <vm>` every 30 s for exactly 600 s, then nothing;
- qemu log `terminating on signal 15 from pid <libvirtd>` / `reason=shutdown`;
- a clean systemd poweroff on the serial console.

Apply:
- Any rig work that is not under `run.sh` holds no VM: a lane step running a lap script directly, an ad-hoc ssh probe, a soak. Wrap it in `flock -s /tmp/mxfs_vmhold.<vm>.lock <cmd>`, or source `tests/lib/runlock.sh` and call `vmhold_take`.
- When nodes "power themselves off", check this reaper before suspecting the guard or another session.
