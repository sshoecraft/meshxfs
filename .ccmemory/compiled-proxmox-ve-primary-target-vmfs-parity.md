---
name: compiled-proxmox-ve-primary-target-vmfs-parity
description: Assorted: Proxmox VE VMFS-parity primary target; lap EXPOSED must show data-path I/O; rig-evidence traps (journalctl -k, harness verdicts, oops)
metadata:
  type: feedback
tags: [compiled, proxmox, target, vmfs, priorities, testing, exposure, multipath, trap, evidence, pve9, journal, harness, vacuity, rig, netconsole, oops, srcversion]
---

Assorted article, no single topic: (1) the project's primary deployment target; (2) how a lap must prove the hazard's trigger occurred before a fix is called verified; (3-5) reading evidence off the rig correctly: kernel logs across reboots, harness row verdicts that did not measure the filesystem, guest capture limits, control-build identity, guest oops resolution. Sources: `feedback-proxmox-ve-is-the-primary-target-vmfs-parity`, `compiled-lap-exposure-must-show-data-path-carried-io`, and `compiled-journalctl-kernel-log-current-boot-trap-on-rebooted-test-hosts` (Parts 3-5), which itself folded `compiled-harness-row-verdicts-that-do-not-measure-what-they-claim` and `compiled-rig-guest-instrument-capture-and-oops-resolution`.

# Part 1: Primary target

## Decision (user, 2026-10-13)
Made after research found VMware's VMFS has the largest installed base of any clustered filesystem (VMware base about 300k-400k customers, ~40-45% of virtualization platforms). Windows Cluster Shared Volumes under Hyper-V is second. Linux GFS2/OCFS2/Veritas CFS are far smaller. `feedback-proxmox-ve-is-the-primary-target-vmfs-parity`

User's reading: VMFS is everywhere only because ESXi ships it by default and there is no alternative. Quote: "I guess we target Proxmox as our primary base. Because Proxmox with MXFS puts it on par with VMware and VMFS." `feedback-proxmox-ve-is-the-primary-target-vmfs-parity`

## How to apply
- Rank work by whether it serves Proxmox VE clusters using MeshXFS as a VMFS-style shared datastore: several PVE hosts on one shared SAN LUN (FC or iSCSI, multipathed in production), holding VM disks, with live migration and HA between hosts. `feedback-proxmox-ve-is-the-primary-target-vmfs-parity`
- Earlier research (Proxmox forum staff, PVE storage docs, PVE 9 SAN guides, array vendors' Linux guides): Proxmox has no supported cluster filesystem. Its supported SAN path is thick LVM, which lost snapshots until PVE 9's volume chains. Production SANs are multipathed (at least two NICs/paths, four as vendor minimum). Proxmox recommends 3+ nodes for HA, or 2 plus a QDevice. Fibre Channel still leads enterprise SAN revenue; iSCSI leads the midmarket. `feedback-proxmox-ve-is-the-primary-target-vmfs-parity`
- Also in the 1% for now: multi-writer VMDK on vSphere, the frozen-hypervisor case, 32 nodes, general Linux app clusters. Record what turns up there; don't lead with it. See feedback-spend-time-on-the-common-case-not-the-rare-corner-case. `feedback-proxmox-ve-is-the-primary-target-vmfs-parity`
- Don't assume which PVE features matter most (live migration, HA, qcow2 snapshots/thin provisioning, backup). Check with the user or research it. `feedback-proxmox-ve-is-the-primary-target-vmfs-parity`

# Part 2: A lap's exposure must show the data path carried I/O (`compiled-lap-exposure-must-show-data-path-carried-io`)

## Rule
A lap's EXPOSED that only proves the load ran (by any path) is not exposure. Read the specific path/sdev's own data counters in both arms first. `exposure-must-show-the-data-path-carried-io-not-just-the-load-ran`

## What happened
`tests/late_register_hold_lap.sh` (defect D-LATE-PATH-REGISTER-TIMED-OUT-MAY-EXECUTE-AFTER-A-FENCE-AND-RESTORE-THE-KEY, 2026-10-24) passed a 10/10 fix-off run and a 6/6 fix-on run at two configurations, and still never reached the trigger. `exposure-must-show-the-data-path-carried-io-not-just-the-load-ran`

- EXPOSED printed when the victim's load completed operations through the multipath map by ANY path. The late path's own counters (sdb reads/writes in `state_<node>_*.txt`) did not move in either arm. With the other path up, dm-multipath sent nothing down the returning path, so the trigger (a write behind an unresolved REGISTER) was never reached. `exposure-must-show-the-data-path-carried-io-not-just-the-load-ran`
- The fix-off arm's FAIL was the fix's own flag (held=0) plus requests_sent=7-8. That count is multipathd's 2 s checker TURs over a 15 s window, not data. `exposure-must-show-the-data-path-carried-io-not-just-the-load-ran`

## How to apply
Before calling a fix verified, open one fix-off lap and one fix-on lap and confirm, from the instrument nearest the hazard (the specific sdev's data counters, the specific lock's grant), that the trigger happened in the fix-off arm and in every counted fix-on lap. Make sure the fix-off arm's failure checks do not include the fix's own switch, and that FAIL counts only the hazard's own events (data writes, not checker or PR commands). `exposure-must-show-the-data-path-carried-io-not-just-the-load-ran`

# Part 3: Reading kernel logs across reboots on the pve9 rig

Folded from `compiled-journalctl-kernel-log-current-boot-trap-on-rebooted-test-hosts` (Parts 3, 4 and 5 are all from it). Source: `trap-journalctl-k-implies-current-boot-only-on-rebooted-test-hosts`.

## The trap
`journalctl -k` (and `--dmesg`) implies `-b` — the CURRENT boot only, even with `--since`. On the pve9 rig the fault rows fence pve9-7 (it reboots) and the HA test power-cuts a host, so a "kernel log since the run mark" read with `-k` silently lost the boot that ran most of the workload. Plain `dmesg` loses it too (ring is per boot).

## Seen
- A full-pass sweep reported 0 modify-path P36 warnings on pve9-7 from a 0-line dmesg; the previous boot's journal held 109 (all from older builds, as it turned out — but the zero was vacuous).
- Next pass, `-k --since T0` again missed pve9-5/pve9-7's earlier boots; the run mark was absent from those files, which is what exposed it.

## How to apply
- Read kernel lines across boots with `journalctl _TRANSPORT=kernel --no-pager -o short-iso --since '<T0>'` (does not imply -b; persistent journal is on, /var/log/journal exists on pve9 hosts, TZ UTC).
- Always count the run mark in the captured file; mark=0 means the capture does not cover the run, so every zero in it is void.
- Count `Linux version` lines to see how many boots the window crossed.
- Grep a probe by its full tag (`P88-CLOBBER`, not `P88`): `P88-PUBOB-*` is an unrelated family sharing the prefix.

# Part 4: Harness row verdicts that do not measure what they claim

Folded from `compiled-journalctl-kernel-log-current-boot-trap-on-rebooted-test-hosts` (which had folded `compiled-harness-row-verdicts-that-do-not-measure-what-they-claim`). Topic: test-harness rows whose verdict, exclusion or capture step did not reflect what the filesystem did. In every case a harness artefact was read as evidence. A PASS, a FAIL, or an exclusion from the board each needs the row's script, the probe counts and the artefact's lifetime checked before it is believed.

## 4.1. Do not exclude a row for what its comment says it does
`trap-a-row-excluded-for-what-its-harness-supposedly-does-was-never-read` (0.90.40). Five rows (`dlm_membership`, `crash_consistency`, `fence_during_write`, `fault_netpartition`, `soak`) were left off the DRBD board as "restart a killed node with a plain virsh start". None of them kills or restarts a node:
- `dlm_membership` and `fault_netpartition` only iptables-block DLM port 7600.
- `fence_during_write` injects nothing and asserts that no fence happens.
- `crash_consistency` only drops caches.
- `soak` has no fault at all.

The only `virsh destroy/start` on that path is the prep-time `power_cycle_node` in `run.sh`. A misleading `run.sh:542` comment is the likely source of the claim. Read what the row's script does before excluding it or calling it inapplicable. Real node-kill rows are `coord=host` (e.g. `node_death_replay`).

## 4.2. A harness FAIL below its designed N is not a filesystem verdict
`trap-node-death-replay-row-unrunnable-below-32-nodes-slotmap-empty-and-32-node-geometry`. At 4/caw on 0.70.18, `node_death_replay` failed in 3 s with `could not pick 2 victims of class 'shared'` and every node at `slot=?`. Two independent causes in `tests/tmpfile_churn_kill.sh` (~143-168):
- The slot map greps `disklock: claimed heartbeat slot N` from `journalctl -k --since -20min` and dmesg. The journal was flooded with `P291-EXWIN` probe lines, so no node had a slot. Fix direction: read the slot from sysfs or the disklock table.
- Victim classes are hard-wired to 32 nodes (`slot 7..24 = single`, everything else `shared`, `ag = slot % 25`). At N=4 every node is "shared". Victim selection must come from declared geometry.

A small-N board has zero death/replay coverage even when everything else is green. Do not file this FAIL as a replay defect.

## 4.3. A create workload re-run on an un-re-prepped mount measures overwrites
`trap-rerunning-a-create-workload-on-the-same-mount-measures-overwrites-not-creates` (chain 139). `crash_consistency` re-run with `create_cost_ms=1` on the mount a failed run had left behind PASSED in 23 s and 29 s of a 90 s budget. The `.crash_consistency/node<R>_f<i>` files already existed, so every `dd oflag=sync` was an O_TRUNC overwrite and not a shared-directory create. The probe that fires on every create >= 1 ms logged 102 lines on 9 nodes (leg A) and 1 line on 1 node (leg B), against about 3200 on 32 nodes expected. Leg B's in-tenure sample set was empty, so the A/B had no B side.
- A create-pace measurement needs a directory that does not exist yet: prep, or `CC_TAG=<word>` (puts the run in `.crash_consistency_<word>`).
- Compare the probe count to the planned population (3200) before reading any per-sample statistic. A count an order of magnitude low means the harness measured something else.
- The board runs `crash_consistency` right after `rsync_paired` on a fresh directory. A standalone re-run on the same mount is not the board condition.

## 4.4. A vacuity gate keyed on a failure artefact cannot score a pass
`trap-anti-vacuity-gate-keyed-on-a-failure-artefact-refuses-to-score-a-pass` (chain 126, the shared-directory vs `CC_PRIVATE=1` A/B). The gate declared a leg unscored when no new `tests/evidence/run_crash_consistency_*` directory appeared, but that directory is written only when the row FAILS. So the private legs, the ones expected to pass, were discarded. The captured output had the answer: private laps PASS 18 s and 19 s with 32/32 nodes and 204/204 checks; shared laps FAIL at 90/90 s with 0/32 nodes.
- A liveness gate must key on an artefact produced in every outcome. Ask whether the key exists when the result is the good one; if not, it is a pass-suppressor.
- The right key was `=== run @ 32/caw (run_id=<stamp>) ===`, which `run.sh` prints on every invocation. Fixed in `tests/sess480_chain126_cc_private_barrier.sh`: score on a fresh `run_id` plus a `nodes_pass` verdict row, and use the evidence directory only for parked/straggler detail.
- Anti-vacuity gates are code and need falsification like what they guard. A gate only ever exercised against failures has never been tested.
- Result recovered: `D-32NODE-SHARED-DIR-CREATE-PACE` (raised major to critical) owns the `crash_consistency` row. `D-CRASH-CONSISTENCY-FLEETWIDE-BARRIER-TIMEOUT-401` loses that row as evidence without being disproved.

## 4.5. `timeout` around an unkillable step never returns
`trap-timeout-around-an-unkillable-umount-never-returns-so-a-stall-capture-after-it-never-runs` (0.90.14 and 0.90.16, 4/tcp chk_clean, twice). `timeout 60 umount $MNT` sends SIGTERM at 60 s and then waits for its child. An umount stuck in the kernel (`xfs_ail_push_all_sync`) never exits, so `timeout` never returned and the stall capture after it never ran. The 180 s row budget killed the node script and the run recorded `rc=124` with no output and no stack. `timeout -k` does not help, because SIGKILL does not end a task in the kernel either.
- Fix (`tests/tooling/chk_clean.sh`, 0.90.16): background the umount, poll `kill -0 $pid` against the script's own deadline, and capture while it is still in flight. Capture `/proc/<pid>/stack` of the umount task first, then xfsaild, the mxfs-* workers, kworkers with xfs/mxfs frames and D-state tasks.
- Do not wrap in `timeout` any step that can stick in the kernel (umount, mount, sync, a fenced node's I/O) if a later step must observe the stall.

## Part 4 common thread
Before trusting a harness result, check:
- the row's script, not its comment or header;
- the geometry the row was written for;
- the freshness of the mount and directory it ran against;
- that every gate and capture step can execute on the outcome being hoped for or feared.

# Part 5: Getting an instrument line or an oops out of a rig guest

Folded from `compiled-journalctl-kernel-log-current-boot-trap-on-rebooted-test-hosts` (which had folded `compiled-rig-guest-instrument-capture-and-oops-resolution`). What can be recovered from a rig guest after the fact, and how to tell which build produced it.

## 5.1. Capture channels are narrower than they look

- **Netconsole is panic-only.** The first reading (0.90.29) was "the console passes KERN_ERR and above", from a `pr_warn` unload instrument that appeared in node journals but not in `tests/evidence/netconsole.log`. The re-measurement (0.90.37) corrected it. About 1,000 `pr_err` probe lines across test1-14 landed in each node's `dmesg`, and `netconsole.log` held none. On test3 `/proc/sys/kernel/printk` reads `1 4 1 1`, so console loglevel is 1 and only KERN_EMERG reaches the consoles. A panic or oops still arrives because it raises the console level. See `trap-the-rig-panic-channel-carries-kern-err-and-above-so-a-pr-warn-instrument-line-never-reaches-it`.
  - A count of 0 in the channel for any non-panic tag is a capture limit, never evidence the line was absent.
  - Before relying on the channel, confirm one known occurrence of the line is in `netconsole.log`.
  - To make a line survive a guest panic, print it at the moment of the panic, or raise the console level on the nodes for that investigation only and restore it afterwards.
- **The node journal holds about two minutes of a loaded lap.** Journals held 78-82.5K kernel lines whatever `--since` asked for, which under multi-victim load is under two minutes. Lines printed at prep (module unload, mount, join) read 0 five minutes later. The followed logs `klog_<node>.txt.gz` start at T0, after prep, so they do not hold prep-time lines either. `journalctl -b` also hides everything before a victim's restart. See `trap-a-rig-nodes-journal-keeps-two-minutes-under-load-so-a-prep-time-line-is-gone-before-the-lap-ends`.
  - Read prep-time lines within a minute of the prep.
  - When a journal read returns 0 for a tag, print the journal's first and last epoch beside the count. A first epoch later than the event makes the zero a capture failure.
- **Superseded advice.** The journal note and the control-build note both suggest printing at `pr_err` so the panic channel keeps the line. The 0.90.37 re-measurement shows `pr_err` does not reach netconsole. Collect from `dmesg` promptly, or print at panic time. Do not trust `pr_err` to reach the channel.
- **Guest pstore was empty**, so the ring history before a guest panic is not recoverable. Plan probes that print at console level, or reproduce on demand. See `technique-resolve-a-guest-oops-offset-by-disassembling-the-hosts-own-vmlinuz`.

## 5.2. Control builds: identify by sha256 and a printed line, not srcversion

A fix that adds a safety (here, module exit stopping unjoined threads) needs a control arm: the same test on a module without it. Compile the safety out behind an `#ifdef` and build `make modules KCFLAGS=-DMXFS_TEST_NO_THREAD_REAP` (`scripts/queue_build_module.sh` takes `MXFS_KCFLAGS=`). See `technique-a-control-build-made-with-kcflags-keeps-the-srcversion-so-name-it-by-sha256-and-a-line-it-prints`.

- modpost's srcversion hashes source text, not compiler flags. The control and fix builds of 0.90.30 had the same srcversion (`7B9190EE705E969E04D0F5C`). Prep, harnesses and the cluster marker all identify a build by srcversion, so they cannot tell the arms apart.
- Make the control build print a line only it can print (`P-THREAD-REAP-DISABLED` at each unload), record the file's sha256 beside the flags, and keep each built module under `tests/evidence/modules/`. The next build overwrites the tree's file and the next prep overwrites the node's copy, and a panic's return addresses can only be read against the file that ran.
- A KCFLAGS change rebuilds every object (28 s), so the build after the control build is a full one too.
- Queue order: control build, prep, test, rig up, fix build, prep, test. Never leave the control build as the tree's `mxfs.ko`.
- Result: control arm with two unjoined threads took down 4 of 4 nodes, 8 faults, all `mxfs-worker`, every address ending in the low 12 bits of the wrapper's sleep return in that build (objdump of the kept file).

## 5.3. Resolving a guest oops offset on the host

Guests and clyde run the same 6.8.0-101-generic, so `RIP: func+0xOFF` resolves without debug symbols:

1. `sudo -n /src/linux/scripts/extract-vmlinux /boot/vmlinuz-6.8.0-101-generic > <scratchpad>/vmlinux` (stripped ELF, about 65 MB).
2. `sudo -n grep ' T func$' /boot/System.map-6.8.0-101-generic` for the unrelocated address (the map is root-only).
3. `objdump -d --start-address=... --stop-address=...` and find `addr+OFF`, usually a `ud2` in the cold tail. Follow the branch that jumps to it.

Example: `iput+0x1c5` was `BUG_ON(inode->i_state & I_CLEAR)`, meaning the caller released an already-evicted inode, i.e. the object was freed under the worker. See `technique-resolve-a-guest-oops-offset-by-disassembling-the-hosts-own-vmlinuz`.
