---
name: compiled-verify-batch-attempt-freshness
description: Assorted defects.py/rig-lane/rig traps plus harness-measurement traps: budgets from printed bounds, knob mechanism buckets, ratio-to-median blindness.
metadata:
  type: feedback
tags: [compiled, defects, tools, lap-design, rig_lane, lanes, rig, lab, libvirt, dkms, scst, timing, trap, harness, measurement, budget, detector-design]
---

Assorted group (merged articles sharing no single topic beyond the defect queue, rig/lane tooling and harness measurement): (2f) a `tools/defects.py remove` publishes the record's summary; (2g) old incidents may already be named by a CHANGELOG removal; (3) lap design (one directory per worker); (4) lane queue files under tests/evidence/lanes/ and filtered-row prep; (5) building and powering the lab rig (DKMS oversubscription, virt-clone serial log, stale addr pins); (6) lanes sharing the SCST target double CAW latency; (7) harness measurement traps: budgets from printed bounds, knob mechanism vs fallback, ratio-to-median detectors. Absorbed: `compiled-harness-budgets-and-detectors-must-derive-from-printed-bounds-and-absolute-baselines` (section 7), `compiled-lab-rig-scheduling-clone-and-address-pin-traps` (sections 5 and 6) and earlier `compiled-defects-remove-fixed-prerequisites` and `compiled-rig-lane-queue-copy-trap`. Source slugs they themselves cited are kept below as plain slugs. Related: [[compiled-make-modules-under-running-lanes-trap]] (building `mxfs.ko` in place under running lanes).

# 2. Defect-queue traps

## 2f. The record summary is what gets published

`compiled-defects-removal-changelog-summary-narrowing` (source `trap-removal-changelog-prints-the-record-summary-so-narrow-it-before-proposing`).

- A `tools/defects.py remove` prints its CHANGELOG entry as the record's **summary** in bold plus `--why` (tools/defects.py `cmd_remove`).
- Seen 2026-10-23 (session 900576df's successor): the fsx `/tmp` log record's summary claimed more than the laps observed until `defects.py update -m` replaced it with the measured claim. A drafting agent then found five of seven tooling records with over-claiming summaries; each needed the same narrowing.
- Before any removal, read the record's summary next to the evidence's FAIL lines; if it names a mechanism, a consequence or a scope the laps did not show, `update -m` it to the measured claim first.
- If a failure the summary describes is not what was reproduced (e.g. the jdt 31 s unmount that prints `ms=` and reaches no grader), open a separate record for it before narrowing, so nothing observed leaves the queue silently.
- The `--why` given at `remove` time is published: keep it to the measured numbers.

## 2g. Old incidents may already be named by a CHANGELOG removal

`compiled-incidents-already-named-by-changelog-removals` (source `trap-old-incidents-may-already-be-named-by-a-removal-grep-changelog-for-the-stamp-first`).

Why an old incident looks unexplained:
- `tools/criteria.py incidents` lists runs that no open record names and no annotation settles.
- A removal (`defects.py remove`) writes `retired_by` only for runs that are already in a run ledger at that moment. For any other run `retire_cells` prints "not in the run ledger; nothing to retire".
- The boards moved into run ledgers on 2026-10-21 (`migrated: 2026-10-21` on the ledger line, `build: null`), after many removals had already happened. Runs those removals named in `CHANGELOG.md` therefore arrived unretired and look like unexplained failures.

The miss: session 9123eb8f's sweep (evidence file `tests/evidence/incident_preassert_sweep_20261022T2355Z.txt`):
- Groups f and g (8/disk/caw, 2026-10-19 19:15-19:17Z) were reported as "never reached the ledger, no open record covers them" and queued for new records. `CHANGELOG.md`'s removal of D-RIG-SCST-RECONFIG-SUSPENDS-EVERY-LUN-BEHIND-A-FROZEN-GUESTS-COMMAND (the lab's 49 s SCST suspend) names every one of those runs by config, row and stamp.
- Group b (2/net/mesh/mpath 2026-10-20) was likewise named by the removals of D-TCP-CAPACITY-WAIT-NEVER-ENDS-HANGS-JOIN-FREEZE and D-FAILED-MOUNT-UNWIND-RACES-REAP-WORKER-FREES-AG-AND-HANGS.
- Cost avoided: new records there would have re-opened fixed defects.

Apply: before recording an old incident, `grep -n '<ISO stamp>' CHANGELOG.md`. A hit inside a paragraph headed `**Removed from the queue, fixed and verified|disproved: <ID>.**` means the run is accounted for.

# 3. Lap design: one directory per worker (`compiled-defects-remove-fixed-prerequisites`)

Source: `trap-one-shared-directory-serializes-a-nodes-inode-lock-race-workload` (article `compiled-race-lap-design-per-worker-directories`).

What bit:
- A lap meant to make the cached-AG yield scan (run before every slow-path inode DLM acquire) overlap on one node ran 8 create/unlink workers per node in ONE shared directory: 0 overlaps in 4280 pairs.
- Cause: VFS takes the parent directory's i_rwsem exclusive for create and unlink, so a node's workers queue on it and only one inode-lock acquire per node is ever in flight.
- Context: defect D-YIELD-SCAN-SAVE-RESTORE-OF-AG-BAST-STALL-ITERS-RACES-AND-STICKS-AT-200; prechecks in tests/evidence/lanes/g2_pre_attempt15*_20261024*.

Second trap:
- With a directory per worker index (worker w of both nodes in dir w), scans overlapped once per node in ~2300, and no scan drained inline: an MXFS hot-path scan with nothing to do lasts microseconds, so a save-restore race window stays closed under a natural workload.
- A test-only hold inside the scan (dbg_yield_scan_hold_us, written at runtime on both arms) gave ~720 overlaps per node, and the old code stuck on both nodes.

How to apply:
- For node-local concurrency in a lap, give each worker its own directory; share the directory across nodes, not across a node's workers.
- Count what the lap means to trigger (a counter of calls and of overlaps) before reading a zero result as "fixed".
- A hold that widens a window goes on both arms alike, at runtime, and is declared in the lap header.

# 4. Rig lane queues and board laps

## 4a. Lane queue label reuse overwrites evidence (`compiled-defects-remove-fixed-prerequisites`)

Source article `compiled-lane-queue-label-reuse-overwrites-evidence` (raw note `trap-lane-queue-label-reused-overwrites-an-earlier-attempts-queue-file`).

- Lane queues live at `tests/evidence/lanes/queue_<group>_<label>.txt`. The label (a14, a15, a16, a17, w12, ...) is chosen by each session; nothing reserves it.
- Failure: session 66 (2026-10-24) wrote new queues as `queue_g2_a16.txt` and `queue_host_a16.txt` with Python `open('w')`. Both names already belonged to lanes an earlier session ran (`g2_a16_20261024T010135Z`, `host_a16_20261024T010132Z`). The writes silently replaced committed evidence.
- Recovery: `rig_lane.sh` copies its queue into the lane's own directory at start (`tests/evidence/lanes/<lane>_<stamp>/queue`). The originals were copied back from there and the new queues renamed to an unused label.
- How to apply:
  - Before writing a queue file, `ls tests/evidence/lanes/ | grep _<label>` and pick a label with no queue file and no lane directory.
  - Never write a queue with `open('w')` or `>` to a name you have not checked; the Write tool refuses an unread existing file, which is the safer path.
  - If one is overwritten, its lane directory's `queue` file is the copy that ran.

## 4b. Editing a lane queue file does not change a running lane (`compiled-rig-lane-queue-copy-trap`)

Source `trap-editing-a-lane-queue-file-does-not-change-a-running-lane`.

- A session rewrote a pending line in `tests/evidence/lanes/queue_g8b_w12b.txt` (adding `HOLD_A_MS=4000`) while the lane was on step 1, and concluded "the verification line changed before step 2 started".
- `scripts/rig_lane.sh:55` copies the queue into the lane directory at start (`cp "$QUEUE" "$OUT/queue"`) and reads only that copy (`:101 done < "$OUT/queue"`). The step ran with the old line, `HOLD_A_MS` at its default 8000; the lap logs show `hold_a_ms=8000`.

How to apply:
- A running lane's commands are in `tests/evidence/lanes/<lane>_<stamp>/queue`, never the queue file it was started from. Cite that copy, and read each lap log's own header for the parameters that ran.
- To change a step that has not run yet, stop the lane at a step boundary and start a new lane with a new label; an in-place edit of the original has no effect.

## 4c. A filtered board row needs a prepped group (`compiled-rig-lane-queue-copy-trap`)

Article `compiled-harness-batch-board-lane-prep`, source note `trap-board-batch-on-a-new-module-needs-a-prep-step-in-the-lane-queue`.

- A filtered row (`./run.sh <config> <row>`) refuses an unprepped group ("Run './run.sh <config> prep_cluster' first").
- A failing path row leaves the victim unmounted, and a board lap never re-forms the group.
- How to apply: before filtered board rows on a new module, put `MXFS_FORCE_PREP=1 ./run.sh <config> --group <g> prep_cluster` in the lane queue, and re-prep after a row that takes a node down.
- Never edit a running lane's queue: rig_lane.sh runs its own copy (see 4b).
- A follow-on lane on the same configuration cannot start until the first lane exits, because rig_lane.sh holds each configuration it names for its whole life. Two lanes on overlapping node groups (g4c test7-10 vs g8 test7-14) are not caught by that hold: order them with scripts/lane_after.sh.

# 5. Building and powering the lab rig (from `compiled-lab-rig-scheduling-clone-and-address-pin-traps`)

Three traps, each a case of the rig's configuration silently disagreeing with the host or the resolver. The first is a scheduling error; the other two are stale or copied configuration.

## 5a. Host oversubscription: concurrent DKMS compiles
Source: `trap-two-8-node-platform-sets-compiling-dkms-at-once-oversubscribe-clyde-and-overrun-the-install-budget` (0.90.36).
- The packaged round's install step is a DKMS compile of the whole module on every guest. It is budgeted per guest at 45 core-minutes on a 4-vCPU guest, which is 660 s (`tests/packaged_round.sh`).
- `tests/full_verify.sh` (POWER=1) ran two platform sets per group. At 8 nodes, rhel9 and ubuntu2404 compiled together: 16 guests x 4 vCPUs = 64 vCPUs on clyde's 56 cores.
- Six of eight alma9 nodes were still in the %post DKMS build at 660 s (rc 124, `install_*.log` ends at "Running scriptlet"), and the round failed. At 4 nodes the same pairing is 32 vCPUs and installed in 426-527 s.
- Fix: one set per group at 8 nodes, `PLATFORM_GROUPS="pve9 debian13 rhel9 ubuntu2404"`.
- Do not widen INSTALL_S. The per-guest budget is right and the schedule oversubscribed the host. At any new node count, compute concurrent compile vCPUs (sets x nodes x 4) against `nproc` on clyde before choosing groups.

## 5b. virt-clone copies the source's serial log path
Source: `trap-virt-clone-copies-the-sources-serial-log-path-so-no-clone-starts-while-the-source-runs` (0.90.25).
- `scripts/lab_clone_node.sh test5 ubuntu2404-1 ... ubuntu2404-8` cloned the images, restarted test5, then died at the first clone's start with `Cannot open log file: '/var/log/libvirt/qemu/test5-serial.log': Device or resource busy`.
- The rig VM definitions carry `<log file='/var/log/libvirt/qemu/<name>-serial.log' append='on'/>` under both `<serial>` and `<console>`. `virt-clone` rewrites only name, UUID, MAC and disk, so every clone names the source's log file, which the running source holds open.
- It had never appeared because the osimager-built platform VMs (pve9-*, alma9-*, debian13-*) have a bare `<serial type='pty'>` with no log line, and every earlier clone was of one of those.
- Repair of clones already made: `virsh dumpxml --inactive <clone> | sed "s#<source>-serial.log#<clone>-serial.log#g" > file; virsh define file`. The images need nothing, since identity rewrite happens before first start.
- After any `virt-clone`, grep the clone's definition for the source's NAME. Anything still carrying it (log files, sockets, channel paths, nvram) is shared with the source and will either refuse to open or be written by both.

## 5c. Stale `addr` pins in the lab file
Source: `trap-a-stale-addr-line-in-the-lab-file-fails-lab-power-up-while-ssh-by-name-still-works` (0.90.35).
- `~/.config/mxfslab/lab*` still pinned `pve9-1=192.168.120.194 pve9-2=192.168.120.138` from the two-node era. DHCP had moved the guests to .192 and .137.
- `scripts/lab_power.sh up pve9` waits on `lab_addr <node>`, which prefers the lab file's `addr` over the resolver. It reported "NOT UP within 240 s" and exited 1, while `tools/mxfs_sshpass.sh pve9-1 ...` by name answered at once because DNS had the current address. A POWER=1 chain (`tests/full_verify.sh`, `tests/release_verify_chain.sh`) would have failed at its first platform step.
- Diagnosis when a node is "not up" but reachable by name: compare `getent hosts <node>` and `ip neigh show dev br0 | grep -i <mac from virsh domiflist>` with `lab_addr <node>`.
- An `addr` entry is needed only for a node the resolver does not know. Here alma9-* and debian13-* have no DNS names; pve9-* and ubuntu2404-* do. Delete entries the resolver covers instead of re-pinning them, because `lab_addr` falls back to `getent ahostsv4`. Leave `lab.backup` alone.

# 6. Lanes sharing the SCST target double CAW latency
Source: `trap-lanes-sharing-the-scst-target-double-caw-latency-and-overrun-tight-lap-bounds`, via `compiled-scst-shared-target-caw-latency-lap-bounds`.

## Trap
All rig groups reach pool LUNs on ONE SCST target on clyde. When create-heavy lanes run at the same time (a 40000-create stage on disk/caw, a TCP ledger-heavy unmount lap, even a local-disk create loop on a node), every COMPARE AND WRITE another lane issues takes about twice as long. In tests/fourkn_merge_2node.sh the kernel's CAW-ILOCK avg went from ~1.5 ms to 3.0-3.7 ms, the worker from a 7.8 s median to 15.4 s, and its 16 s client bound (WBOUND) cut the other node's half. Lap 104 of a 298-lap run failed that way (D-FOURKN-MERGE-WORKLOAD-OVERRAN-16S-WHEN-EVERY-CAW-TOOK-TWICE-AS-LONG).

## How to apply
- Before a long run of a lap whose bound is near 2x its own median wall, check what else will load the target while it runs; keep create-heavy lanes (lmu traces, alloc fills, rsync) off it, or schedule the run when nothing else runs.
- When a timing-graded lap fails with no error in its kernel log, compare the per-op CAW latency counters (CAW-ILOCK n/tot_ms/avg_us lines) against a passing lap before suspecting the filesystem, and list every lane running in the window (tests/evidence/lanes/*/summary.log step times).
- Single-writer creates on 2/disk/caw/direct cost 6-18 ms each (D-SINGLE-WRITER-CREATE-PACE-...), against the ~2.2 ms tests/last_member_umount_lap.sh assumed from the TCP lock manager: a lap bound derived on net/mesh overruns on disk/caw in its setup stage. Derive per lock manager.
- Do not run your own ad-hoc load probes on rig nodes while another lane's timing-graded laps run.

# 7. Harness measurement traps (from `compiled-harness-budgets-and-detectors-must-derive-from-printed-bounds-and-absolute-baselines`)

Three lessons sharing one failure: a number or verdict derived from the wrong source (design prose, a knob's comment, the sample under test) reads as evidence while measuring something else.

## 7a. Mount budgets come from the barrier's printed bound

`technique-derive-a-mount-budget-from-the-barriers-printed-bound-not-from-the-windows-it-is-built-from`: `tests/fence_kind_matrix.sh` set a 96 s mount budget summed from observation windows in design comments (abandon observation, takeover observation, 45 s stability proof, refused claims). Seven of eight arms FAILed with rc=TIMEOUT at 96 s. The code was fine.

- The mount barrier prints its own deadline when it extends it: `P-BARRIER-GHOST-EXTEND undeclared=1 window_ms=62000 bound_ms=122000`. Read that line from the evidence capture.
- Derivation: `MXFS_BARRIER_ADMISSION_WAIT_MS` (30 s) + dead window (`MXFS_DISKLOCK_DEAD_THRESHOLD` 31 heartbeats x 2 s = 62 s) + admission wait again = 122 s, granted once from the loop start.
- Derive the budget from the constants or the printed `bound_ms`, and name them in the budget comment so it is re-derivable when a constant moves. A budget summed from prose is an estimate dressed as a derivation.
- A forged or leftover GUARD slot is an undeclared death: any harness that plants one gets the 122 s bound, not 30 s. A mount budget under ~140 s fails such a lap on the harness's own assertion.
- Contrast: a descriptor whose VERSION the build cannot validate was refused in 1 s with rc=32. The barrier waits for a class-refused certificate (a prover may appear) and does not wait for one it cannot parse.

## 7b. A knob's designed mechanism can fail while its fallback produces the shape

`trap-a-knobs-designed-mechanism-can-fail-every-time-while-its-fallback-still-produces-the-shape-and-a-per-load-print-budget-is-spent-before-the-first-round` (D-0948 verification, 2-node TCP):

- `dbg_force_sparse_carve=2` requests the upper half of the next chunk-aligned region as an exact allocation; every request was refused (`P-DIALLOC-FORCE-SPARSE ... got=no`, 110/110). Holes-below records (holemask 0xff) appeared anyway, because `=1|2` also forces every carve sparse and the ordinary near-bno search lands a half-chunk extent in the upper half of any region whose lower half is occupied. A verdict keyed on `got=yes` would have called the lap vacuous; trusting the design doc would have attributed the shape to the wrong mechanism. Bucket probe lines by the field that says which mechanism produced the record (holemask value, got=yes/no) before crediting a knob.
- A "first N per load" print budget is consumed by whatever runs first, usually not the measured window. Knobs armed before the harness started let the aging phase (1200 fallocates) spend all 200 `P-DIALLOC-HOLEPICK` lines; rounds read `HOLEPICKLINES=0` while the exact resettable counter read 176383. Zero lines next to a nonzero counter is the budget, not a contradiction. The counter is the evidence; the line count is not. The ring also retained under 10 s at that logging rate.

## 7c. A ratio-to-median detector goes blind when the baseline degraded

`trap-ratio-to-median-detector-goes-blind-when-the-baseline-is-what-degraded`: chain 129 swept files/node F at P=32 and flagged an op index as a spike if its mean was >= 10x the median of per-index means. Output said spikes vanish as F grows (`spike_indices=none` at F=64 and 128) while the same run's per-index means included 2056, 2816, 1581, 2114 ms. The median had climbed into the hundreds of ms, so a 2.8 s create was under 10x. The detector measured dispersion; the failure was a uniform shift of the whole distribution.

- Before writing any threshold as a ratio to a statistic of the same sample, ask whether the thing hunted can move the denominator. If it can, the detector goes blind at exactly the severity that matters, in the direction of good news.
- Use an absolute budget when one exists (per-criterion budgets derived from native XFS; `mean >= 200 ms` would have fired on every one of those indices), or fix the denominator to a known-good baseline measured elsewhere (private-directory arm, earlier F, native XFS), never the run under test.
- A detector's verdict line must never be the only thing it emits; the printed per-index means are the only reason the miss was catchable.
- The run's real result: shared-directory create cost at P=32 for F = 8/16/32/64/128 was 193, 169, 550, 1558, 2151 ms, rising with outstanding work. Filed against `D-32NODE-SHARED-DIR-CREATE-PACE`. The F=128 arm was cut off by its own guard (3611 of 4096 samples), recorded as a result rather than widened.

## 7d. Common rule

Take the figure from the system's own printed value or a fixed absolute baseline, and cross-check any verdict against a second emission (counter, field bucket, raw distribution). A budget, knob credit or detector that cannot be re-derived from something the system printed is a guess.
