---
name: compiled-harness-and-gate-verdicts-blank-when-the-measurement-or-signal-they-read-no-longer-exists
description: Rig/harness verdicts that mislead: empty/stale/silent input, master locality, guard_census, SCST suspend, VM shutoff, iscsid; pick-and-start rule
metadata:
  type: feedback
tags: [compiled, harness, measurement-integrity, rig, trap, scst, iscsid, locality, run.sh, vacuous, owner-directive, dlm, settle-gate, live_holder_wait, lane]
---

Assorted group, no single topic (two articles merged). Shared shape: a verdict from a harness, a gate or the rig that does not say what it appears to say about MXFS. Either a verdict whose input is empty, filtered, stale, assumed or read from a silent instrument is taken as a verdict about MXFS (or as "nobody objected") when it only says the measurement or signal is absent (sections 1-7), or a rig-state change fails or removes a node and reads like an MXFS stability defect (sections 8-10). Section 11 is an owner process directive.

Provenance: section 4 folded from `compiled-two-node-lap-master-locality-must-be-established-per-epoch-with-a-probe-that-prints`; section 8 from `compiled-batch-lane-control-and-verify-hazards` (itself folded from `control-arm-that-kills-node-services-degrades-later-lane-steps`); sections 5-7 and 9-11 from `compiled-rig-lap-false-failures-stale-markers-vacuous-laps-and-pick-and-start-directive` (assorted: five clyde-rig traps where a failure or pass is not what it looks like, plus one owner process directive; all dated 2026-10-30).

## 1. Periodic capture vs. a fix that shortens the state

`trap-an-assertion-reading-a-periodic-capture-fails-when-a-fix-ends-the-state-faster-than-the-sampling-cadence`

- `tcp_lockreq_blackhole.sh` asserts which call site was blocked by grepping the blocked task's kernel stack from `w_samples.txt`, written by a sampler on a 60 s cadence. A new lease-closure arm ended the wait 3 s after closure; the sampler never ran while the task existed, the file had no stack, and four descriptive assertions failed (`FAIL the blocked task was in an inode acquire got=0 want=1`) while every substantive assertion passed.
- Symptom: substantive assertions pass, descriptive ones ("blocked in X", "counter non-zero at the time") fail together, all reading one file.
- Fix: take a one-shot capture at the moment the state is known to exist (the pre-close probe already proves the waiter was blocked), and select the capture per arm: periodic file for long-lived states, one-shot for short ones. Deepen the one-shot capture to match the sampler (`head -20`, not `head -12`) or frames the assertions grep for are lost.
- When a new arm makes an assertion inapplicable, split it by cause and give the arm its own replacement (the withdrawn-mount arm asserts the filesystem was shut down by the closure and W did not read stale bytes). Removing an assertion without a replacement is relaxing it.

## 2. Assertion written before a design ruling

`trap-a-harness-assertion-written-before-a-design-ruling-fails-from-a-measurement-that-no-longer-exists`

- `tests/dlm_wait_signal.sh` asserted "reader did not spin (max stime < 100 ticks)" and printed `max_stime_ticks=none ... FAIL` on a healthy lap. The 0.82 remote-acquire abandonment protocol (D-0958) makes a killed task abandon its lock wait at once, so every sample was `gone=1`: no live process to sample. The harness turned the absence of a measurement into a FAIL.
- Second trap in the fix: requiring `P958-ACQ-CANCEL-ACK` failed the next lap, because an inode the reader masters itself is abandoned locally and sends no CANCEL. Require the abandonment line, and that every CANCEL sent was acked.
- Rule: when a healthy lap FAILs after a design change, first check the assertion still measures anything. A verdict over an empty input (`none`, an absent process, a count over nothing) must ABORT ("nothing measured") or be re-derived from the current design. Put the vacuity check in the harness (`timeout_rc=124` proves the signal reached a live reader).

## 3. Fail-closed gate open to a deliberate sentinel

`trap-a-gate-fail-closed-against-a-different-report-is-open-to-no-report-and-a-zero-is-a-report`

- The 0.83.4 joiner settle gate refused after its 20 s window only if a live member beaconed a different view. An incumbent mid-prepare beaconed view `{0,0}` ("I have installed no multi-node view", i.e. "you are not admitted") and two filters dropped it as "no report" (`lease.c` forwarded only a non-zero hash; `mxfs_dlm_report_peer_view` returned on hash 0). The gate opened unconfirmed (`P-D7-SETTLEGATE waited=18000ms confirmed=0`); every joiner acquire was then DEFERred until budget or the 30 s watchdog refused the mount.
- Pattern: a sentinel (0, empty, unknown) that the sender emits deliberately is data. Audit every filter between sender and predicate for a sentinel drop before trusting a "nobody objected" gate.
- The FREEZE_REQ DEFER is a plain park on the requester at 100 ms cadence with no progress relayed; it is a safety net, not a wait.

## 4. Two-node laps: master locality is a hash, per-epoch, and must be measured with a probe that actually prints

Topic: `tests/live_holder_wait.sh`-style laps that must know which node masters a candidate inode, because remote-master (wire) and local-master (queue, no wire) are different code paths with different waiter handling. Failure family: locality was assumed, carried over, or read from a silent instrument, and the lap scored a pass on the wrong path. Source: `compiled-two-node-lap-master-locality-must-be-established-per-epoch-with-a-probe-that-prints`.

Facts:
- Which node masters a DLM resource is a hash of the resource id. A harness that uses whatever inode it creates has a per-run coin flip over which path it exercises. `trap-which-node-masters-a-resource-is-a-hash-so-a-two-node-lap-must-establish-locality`
- The hash's answer changes when the cluster re-forms. Measured on 2 nodes / TCP: ino 139 was mastered by test2 in one build, then after `scripts/module_swap_deploy.sh 2 tcp` (same fs, same inode numbers) by test1. A module swap is a re-form, so locality never carries across a deploy. `trap-master-assignment-moves-across-a-module-reload-so-locality-is-per-epoch`
- The blocking notification is fired by the MASTER, not the holder. For a locally mastered target the master is the requester, so counting on the holder reads 0.
- `P7S-BAST-FIRE` (`fire_bast_records` in `dlm/dlm.c`) printed only for `MXFS_LTYPE_INODE` with `ino <= 256` (fresh-fs hot dirs). On an aged fs the candidates were inodes 3713..3720, nothing printed, all read `master=undetermined`, and the lap aborted with a false "none remote-mastered". The lap's own `otherfire == 0` check would also have passed vacuously for any ino > 256. `trap-a-locality-probe-scoped-to-low-inode-numbers-goes-blind-on-an-aged-filesystem`

Failures that passed:
1. Two laps on different mastering read as a before/after (238 vs 237 blocking notifications at the holder) and scored 9/9 PASS while measuring the path not under test.
2. Budget gate `fires <= budget` scored a zero from the wrong node as a pass. A zero there is a broken instrument: the wait had a blocking holder, so something fired.
3. A probe that armed the request-drop knob and called the candidate LOCAL when the knob did not fire read an absence as an answer. ino 140 was declared local; test1 fired 26 notifications, test2 (the node counted on) fired zero. Caught only by an earlier-added assertion that the fire count came from a node that actually fired.
4. Unscoped `P7B-BASTNOTIFY` on the holder read 27 for a lap whose target was one of them; `ino=140` also matches `ino=1400`. `P36-RETRY` is `pr_warn_ratelimited`, so its line count is not a retry count.

Rules:
- Establish locality inside the lap that uses it; never carry it across a deploy or any cluster re-form.
- Firing of a remote-path-only probe (e.g. `dl_drop_lockreq_ino` site) proves remote; its silence proves nothing. Make both branches first-hand: holder takes a conflicting grant, waiter reads, see which node LOGS the blocking notification. The master states it in its own log either way.
- Per candidate, scoped to the run's kernel-log mark: `grep -ac "P7S-BAST-FIRE ino=$ino " dmesg_testN.txt` on both nodes. Exactly one side non-zero is the master; both or neither is UNDETERMINED, skip the candidate, do not guess. After the lap assert the other node fired zero for that inode so a mid-lap remaster is loud.
- Scope every count with `ino=$ino ` including the trailing space.
- Derive the counting node from established locality, not from `H`/`W` role names (holder/waiter, not master).
- The lap declares which path it measures and ABORTS if it cannot get it.
- Any count that is zero only when the instrument is mis-pointed needs an explicit "instrument fired at all" assertion.
- Before scoring on a probe line, check the probe's print CONDITION (inode scope, budget, ratelimit), not just its existence. An inode-selective probe is fresh-fs-only unless it honours an explicit target knob. Fix in 0.84.0: `dbg_probe_ino` (0644) makes `P7S-BAST-FIRE` and `P7B-BASTNOTIFY` print for the named inode regardless of number; the harness arms it per candidate and for the chosen target.
- Two laps are a before/after only if every axis but the change is pinned, including the inode number and the cluster epoch (build/re-form).

Sections 5-7 below: source `compiled-rig-lap-false-failures-stale-markers-vacuous-laps-and-pick-and-start-directive`.

## 5. Filtered run.sh row on a stale prep marker is refused

`trap-run-sh-filtered-row-on-a-stale-marker-is-refused-even-with-force-prep-queue-prep-cluster-first`

- Lanes prsrcaw/prsrcaw2: a queue of `./run.sh 2/disk/caw/mpath --group g2b path_fenced_return` steps, with and without `export MXFS_FORCE_PREP=1`, refused every step in 10-11 s:
  `ERROR: cluster is prepped for 2/disk/caw/mpath (srcver=56A82A13937909A2D0C510A), you requested 2/disk/caw/mpath (srcver=3404F0D0395E0100C91E167). Run './run.sh 2/disk/caw/mpath' (no test filter) or './run.sh 2/disk/caw/mpath prep_cluster' first.`
- run.sh never re-forms a cluster silently for a filtered row (a mismatch usually means the wrong condition was meant). MXFS_FORCE_PREP=1 only forces prep when prep_cluster itself is the requested row (how tests/tree_pace_lap.sh and other laps use it).
- Apply: in a lane queue running single rows on a group, put `./run.sh <cfg> --group <g> prep_cluster` on its own line before each row (or before the first if nothing between changes build or knobs). After any rebuild of mxfs.ko every group's marker is stale.

## 6. guard_census grades the source tree at run time, not the build under test

`trap-guard-census-grades-the-source-tree-at-run-time-not-the-build-under-test`

- tests/tooling/guard_census.sh runs tools/sole_survivor_audit.py --check over the C source ($REPO=/src/mxfs, the NFS view of the working tree) when the row runs; it does not look at mxfs.ko. A member-count guard written after the build under test (or written and never built) fails the row on a board graded for that build; a guard fix made while a suite runs can turn the row green for a build that still carries it.
- Seen: 2/disk/caw/direct run 20261030T045150Z-g2c failed guard_census new=1 on xfs/libxfs/xfs_ialloc.c::mxfs_dialloc_held_start, a guard from the previous session's source in the tree at run time (the census evidence directory keeps only a kernel log, not audit output: run the audit by hand to name the site).
- Apply: read the verdict against the tree as it stood when the row ran, not the build's srcversion. Reproduce: `python3 tools/sole_survivor_audit.py --root . --check --inventory tests/criteria/sole_survivor_sites.json`. Fix a new unclassified guard with --classify (epoch|durable|recovery|instrument) or remove an unneeded guard; never re-baseline to clear the red.

## 7. Issue #4 rejoin lap default delay is vacuous on this rig

`trap-caw-fast-rejoin-default-delay-lands-after-the-rigs-17s-recovery-so-laps-are-vacuous`

- tests/caw_fast_rejoin_in_recovery.sh (GitHub issue #4, D-CAW-FAST-REJOIN-IN-SURVIVOR-RECOVERY-WINDOW-ADMITTED-ON-RETIRED-ID-ALL-IO-EIO) defaults REJOIN_DELAY_S=30 because the reporter's NetApp survivor fenced in 12-20 s and recovered by ~60 s.
- On clyde (2/disk/caw/direct, pool LUN) the survivor declares death ~10 s after `virsh destroy`, certifies fence 0.2 s later, logs P163-RECOVERY-COMPLETE ~17 s after the kill (lap r1l1: kill 1305.4, P309 1315.6, P236-FENCE-CERTIFIED 1315.9, P163 1322.6). A guest boots to ssh ~11 s after `virsh start`, so with the default W's mount starts ~42 s after the kill, 25 s after recovery finished. Three such laps "passed"; none measured the window.
- Apply: before calling an issue-#4 lap a PASS, compare its INFO line `H uptime: kill= W-mount-start= P163-RECOVERY-COMPLETE=`; mount must start before P163. On the rig use REJOIN_DELAY_S 0-4 (mount ~+12 to +16 s). Same for any "rejoin during recovery" lap: derive the delay from the rig's measured recovery, never from a report's.

## 8. A control arm that kills node services degrades later lane steps

Source: `compiled-batch-lane-control-and-verify-hazards` (itself folded from `control-arm-that-kills-node-services-degrades-later-lane-steps`).

Control b20261024-37b839 (D-MERGE-OVERRUN-LAP-CLEANUP-FUSER-KILLS-ROOT-FS-USERS-WHEN-NOT-MOUNTED, MERGE_CLEANUP_GATE=0) SIGKILLed sshd, journald, udevd and iscsid on test31/test32 by design. systemd restarted sshd/journald/udevd, but iscsid stayed in the failed state for the rest of the control and the following steps in the same lane (seen in the lap's 'before [..] after [.. 0]' pid line). With iscsid dead an iSCSI connection drop cannot recover, so a later lap on those nodes can fail in a way that looks like the filesystem's.

- After any control arm whose defect kills or disturbs node services, put a step in the lane that restores the nodes before anything else runs on them: `systemctl start iscsid` (it adopts existing sessions), or a forced prep / VM reboot.
- When reading a lane's later results on such nodes, check `systemctl is-active iscsid` was active in that window.

Sections 9-10 below: source `compiled-rig-lap-false-failures-stale-markers-vacuous-laps-and-pick-and-start-directive`.

## 9. SCST suspend from another lane's prep stalls every LUN

`trap-power-cut-laps-beside-other-lanes-preps-stall-every-lun-through-scst-suspend`

- Seen 06:24:30Z on build FAE0805B5BAFABA0C1591DD with five lanes up: lane g2eb3's chattr lap prep (tools/lun_pool.sh binding test17/test18) triggered `scst_suspend_activity:881:Waiting for 1 active commands to complete...` and at +5 s `scst_susp_wait:794:1 active commands to still not completed`. Every LUN on clyde stalled until the guests' iSCSI sessions reconnected (01:24:41-52 local).
- Two unrelated clusters failed in that window, both reading like stability defects:
  - g2d (resv_ahead_recovery_lap.sh pcb3 lap 1, a power-cut lap's SURVIVOR test31): both multipath paths read-unanswered, heartbeat writes -110, P290-AUTH-CLOSED AUTHORITY_LEASE_EXPIRED, filesystem shut down, chk exit 8.
  - g2 (full TCP suite): fio_perf pre-assert 'mxfs is mounted but could not be read within 10 s ... on test2', a stability FAIL.
- Mechanism: a suspend waits for every in-flight command on every device. Labs that virsh-destroy a guest (power-cut laps, crash_audit, tcp_death_replay) or freeze it leave commands that only session teardown ends (iscsi-scst 30 s response timeout). lun_pool.sh's scst_quiet_begin gate checks paused guests, down storage NICs and netem, not those.
- Apply: when clusters on clyde fail at once, grep the host journal for `scst_suspend_activity|scst_susp_wait` at that minute before diagnosing any (the earlier article on concurrent lane starts says the same for preps). Run power-cut / partition / freeze laps with no other lane that preps or binds a pool LUN (chain with scripts/lane_after.sh); full suites prep once at start so are lower-risk companions, but their crash_audit row destroys a node too. A FAIL in such a window is a rig failure of that lap: dispose it with that evidence, never as an MXFS result, and rerun the lap alone.

## 10. Rig VMs shut off 600 s after the last run.sh

`trap-workload-run-outside-run-sh-on-unheld-rig-vms-is-shut-off-by-the-pool-release-after-600s`

- tools/vm_pool.sh `release --after <pid> --grace 600 <vm>...` waits for a run.sh to exit, then shuts off (clean guest shutdown, `virsh domstate --reason` = "shut off (shutdown)") every listed VM unheld for the whole grace. A hold is a lock on /tmp/mxfs_node.<vm>.lock, /tmp/mxfs_vmhold.<vm>.lock, /tmp/mxfs_run.lock or /tmp/mxfs_config.*.lock.
- Seen: a create lap's run.sh prep ended ~03:39; the benchmark's wl/tree.sh was then run straight on still-mounted test1/test2 with no hold. ~600 s later test1 refused ssh mid-`rm` ("kex_exchange_identification: Connection reset"), test2 was up with no mxfs mount, then both "shut off (shutdown)". Looks like a fence/crash cascade; it is not.
- Apply: check `ps -C run.sh`, the lock holders, and timing against last run.sh exit + 600 s before treating a vanished rig node as a stability defect. Drive anything outside run.sh only while holding the VMs (vm_pool.sh vmhold_take / a held /tmp/mxfs_vmhold.<vm>.lock for the driver's lifetime) or through a lap under run.sh's locks. Results after the grace expired are void (here the rm step); results completed before it stand.

## 11. Owner directive: pick the next item and start, never ask which

Source: `compiled-rig-lap-false-failures-stale-markers-vacuous-laps-and-pick-and-start-directive`; raw note `feedback-pick-the-next-item-and-start-never-ask-which`.

- After a session summary ended "which do you want first?", the owner corrected sharply (2026-10-30, reading session dff72c68): with a list of open items, 5 or 500, pick one and do it. Asking "do I start on number one?" costs a turn; any item beats a question about which.
- Apply: end a summary or triage with what you are starting on and why (one line), then start in the same turn. Order by project priorities (integrity, stability, performance; release blocker before non-blocker) without presenting the order as a question. Do not ask confirmation of a recommendation already made ("you're suggesting number one, right?" was the owner pushing back on exactly that). Legitimate questions remain only for a decision genuinely the owner's (destructive, outward-facing, rule change) or a missing fact that cannot be found.
- Related: owner wants benchmark results fixed before anything is published, because published failures would end interest in the product; performance work toward the benchmark's rows is the current priority.

## Common checklist

- Before reading a failed assertion as an MXFS defect, confirm its input existed: sampler overlapped the state, process was alive, count was over something.
- Empty input is ABORT, never PASS or FAIL.
- Never relax or delete an assertion a design change invalidated; split by cause and replace it.
- A PASS is vacuous until the lap's own timeline shows it exercised the path or window it names (locality per epoch, section 4; W's mount before P163-RECOVERY-COMPLETE, section 7).
- A FAIL or a vanished node that coincides with another lane's prep or bind, a power-cut / partition / freeze lap, or last run.sh exit + 600 s is a rig failure of that lap until the host journal, lock holders and timing show otherwise (sections 8-10). A run.sh refusal in 10-11 s is a stale prep marker, not a row result (section 5). A guard_census red is graded against the tree as it stood at run time (section 6).
