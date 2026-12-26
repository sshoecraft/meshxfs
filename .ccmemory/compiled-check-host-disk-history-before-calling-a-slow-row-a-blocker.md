---
name: compiled-check-host-disk-history-before-calling-a-slow-row-a-blocker
description: Assorted rig/lap traps: host disk saturation (sar, evidence grep), lap grading and capture validity, fault injection, vSphere lab, defect-analysis tr…
metadata:
  type: feedback
tags: [compiled, rig, release, sar, saturation, noblock, trap, lap-validity, vsphere, harness]
---

Assorted (the articles share no single topic; merge of two assorted articles): diagnosing slow or failed rig rows, and traps in how lab laps are run, instrumented and graded. Absorbs `compiled-lab-rig-and-lap-grading-traps-assorted`. Source of the first part: `check-host-disk-history-before-calling-a-slow-row-a-blocker`.

## Check host disk history before calling a slow row a blocker

A 16-node chk_clean row failed on the release candidate (unclean departure, 80 s unmounts) and was first called a blocker needing a new build, which would have thrown away hours of passed boards. The failure was induced: the DRBD rig's `up` step was running its baseline fio (destructive, full speed) on the same physical disk. That needed two reads nobody had made:

- `LC_ALL=C sar -d --dev=sda -s HH:MM:SS -e HH:MM:SS` on clyde (local time, CST): sysstat keeps 1-minute samples in /var/log/sysstat. 97 % util and aqu-sz 40 in the failing minute.
- The commit walls per second in the row's own kernel logs: `P-TXN-COMMIT ... us=` averaged per second showed 2-15 ms, then 100-300 ms starting the second fio began, then 4 ms again.

Apply: before attributing a stall, a timeout or an unclean departure to the build, line up that minute's sar sample and what every other lane was running (`grep` the other logs by UTC time). If the trigger is saturation the rig made, the policy's noblock rule applies: file the code causes as their own noblock record with the cell, and keep the verified build.

Every step that loads sda on purpose needs the EXCLUSIVE host lock, or must not run beside boards. `tests/drbd_release_verify.sh` now sets DRBD_RIG_NO_BASELINE=1 for this reason.

Read the whole log before writing a negative: the handoff said "no survivor declared the node dead"; the log had the death, the fence and the seal 13 s later. The missing step was the replay retry.

## Slow-lap and host-I/O causes

### Unlogged mount gap: divide by serial table-walk entries
Source: [[technique-unlogged-mount-gap-divide-by-serial-table-walk-entries]]
- An unexplained gap between two kernel-log lines on a slowed LUN: look for a loop of small synchronous reads between them before suspecting PR IN bursts or locks.
- Example (2026-11-13, lapq_csd6, D-BOOTSTRAP-MOUNT-HAS-A-25S-SCAN-FLOOR): 8.3 s between `scsipr: initialized` and P-PRKEY-SELECTED. `mxfs_prledger_select` reads the 256-entry ledger one 512-byte entry at a time: 8.3 s / 256 = 33 ms per command, consistent with the same lap's 64-slot P-HBSCAN walks (938-1403 ms, ~20 ms per slot). Quiet lap csd5 showed the same walk at 25 ms total. READ KEYS printed ms=0, ruling out H-PRIN-BURST.
- Apply: find the loop between the two lines, count its reads, divide the gap by the count, compare with other walks in the log (P-HBSCAN slot_reads/ms) and with a quiet lap's same gap.
- Serial walks on the mount path: prledger walks (now bulk, prledger_bulk_read), prelude/claim/gate HBSCANs (one-command table reads behind dl_*_table_read, default 0), P-RMAN-SNAPSHOT, P-CAW-PURGE-WALL.
- csd6's slow LUN was itself host load (a session's recursive grep saturating sda). Read the lap console's HOSTIO line before calling a slow LUN an MXFS cause.

### Never recursively grep /mxfs/evidence
Source: [[trap-recursive-grep-of-mxfs-evidence-saturates-sda-under-every-lap]]
- `grep -rln <name> /mxfs/evidence/` (or `rg`, or `grep -r` over `/mxfs`) reads ~400 GB on sda, the 870 SATA SSD that also carries every pool LUN image and guest root image. With no match grep reads it all at ~540 MB/s buffered, 100% util; every lap in that window measures a saturated host. The Bash tool moves the command to background at its timeout and keeps it running 10 more minutes; ending the turn does not stop it.
- Observed 2026-11-13 (session eb020448, 21:02:11-21:13:11Z): lapq_csd6 ran wholly inside it, mounts 10-200x slower per I/O than csd5's. The director then saw PSI io full avg300=49 and thought no lap had run. Evidence: /mxfs/evidence/host_io_pressure_source.md.
- Guard: `scripts/deny_evidence_tree_scan.py` (PreToolUse hook on Bash and Grep, project `.claude/settings.json`) refuses these shapes, exit 2. Do not route around it with `bash -c`, a script file or a subagent; subagent briefs must carry the rule since other routes never reach the hook.
- Instead: `find /mxfs/evidence -maxdepth 1 -name '*<name>*'` (metadata only), or grep specific files / one run's directory. Who loads the host now: `sudo -n python3 -I tools/clyde_io_census.py 10`. History: `sar -d -p -f /var/log/sysstat/saDD -s HH:MM -e HH:MM` (every minute, CST); `sar -B` / `sar -r` separate buffered reads (page cache grows, kswapd scans) from SCST's O_DIRECT LUN I/O. Lap consoles start with a `HOSTIO` line.

### Fleet-synchronous stalls: check periodic PR bursts before blaming data load
Source: [[trap-fleet-synchronous-stalls-check-periodic-pr-in-bursts-before-blaming-data-load]]
- Before blaming data load for heartbeat beats at the 2 s cap or authority lease runouts, bin events by second across nodes. In lapq_lig3 (2026-11-13, 16/net/mesh/direct sustained_io) every cap-hit cluster (4-10 nodes within 1-3 s) started 0-4 s after a second in which >= 8 nodes logged `scsipr: read_keys`. Host sda did not stall then. Bounding fleet data in flight 4x lower (lun_inflight_gate) did not remove the clusters. Laps lig1-lig3 had chased the data hypothesis first.
- Why: SCST marks PERSISTENT RESERVE IN `SCST_SERIALIZED` (scst_lib.c ~1188); `__scst_check_blocked_dev` calls `scst_block_dev`, so every later command on the LU from every initiator waits, including heartbeat COMPARE AND WRITE and FUA metadata reads. MXFS's periodic probes (reservation audit in v5_resv_health_tick, D8 self-check in v5_tcp_death_worker_fn) each send READ KEYS, READ RESERVATION, READ KEYS, fleet-aligned.
- Jitter trap: `next = now + P - now % Q` is NOT jitter; it snaps onto a Q grid of the node's monotonic clock, and VMs booted together share that grid. A counter of passes since mount aligns peers the same way. Spread periodic cluster-wide probes by slot against the shared wall clock (`mxfs_pal_time_real_ms`).
- Tools: `tests/lig_lap_grade.py <lapq_X.queue> --timeline`; `tests/hostdisk_series.py <hostdisk_*.txt> [from to]`.

## Lap grading and capture validity

### Queue pass count counts run.sh FAIL rows as pass
Source: [[trap-lap-queue-pass-count-counts-run-sh-fail-rows-as-pass]]
- lapq_nrp1 (2026-11-13) logged `QUEUE DONE laps=13 pass=13`, every path_fabric lap `rc=0 ... no RESULT line`, yet three of six rows FAILED with a live-node shutdown (`lapq_nrp1_{5,9,13}.console`: `FAIL  path_fabric`). run.sh exits 0 after a row FAIL; lap_queue.sh counts any rc=0 as pass.
- Apply: for queues of `./run.sh <cfg> --pool <row>`, grade from each console's row line (`grep -E '^\s+(PASS|FAIL)' lapq_<label>_<n>.console`) and the board dir's kernel logs, never the queue's pass count or rc.
- path_fabric keeps `kmsg_<node>_fromnode.gz` only for failing or over-limit rows; set `PF_KEEP_KMSG=1` on the row line when PASS rows must show something (e.g. a fix arm's exposure line).

### net_partition_minority windows miss mount-time lines
Source: [[trap-npm-lap-windows-miss-mount-time-lines-so-arm-witness-must-come-from-in-window-lines]]
- A READ validating its arm from a line printed once at module load/mount (e.g. `P-HB-BEAT-THREAD` for `dl_hb_beat_thread=1`) voids every lap: `tests/net_partition_minority_lap.sh` windows (`win_final_`, `win_end_`) open after mount and `kmsg_follow_<node>.txt` holds only `FOLLOW_STARTED`. The evidence dir records `MXFS_EXTRA_MODARGS` nowhere (not prep.log, not version_*.txt).
- Apply: witness the arm from a line printed repeatedly in-window that only one arm can print (beat split: any `beat_thread=1` field on P-HB-SLOW / P-HB-ISSUE-GAP; bwc1 F survivors printed 2-13 each, C 0), or have the lap print the sysfs param at window start. Check when writing a READ.
- On the rrc3w2 host-writer fit: a lease closure (`AUTHORITY_LEASE_EXPIRED`) following the node's own P975-EVICT-WEDGE / `P-WITHDRAW` is the withdraw's consequence (it stops the beat), not a lease cause. Classify closures against the node's first shutdown line first (tests/bwc_ab_grade.py: POST-SHUTDOWN). Provenance: worker-2 grading lapq_bwc1, 2026-11-13.

### `dmesg | sed from MARK` after a long soak is empty
Source: [[trap-dmesg-from-mark-after-long-soak-is-empty-use-kmsg-follower]]
- On a dyndbg=+p MXFS guest a soak of a few hundred seconds fills the ring; the start mark rotates out, the capture holds only the ssh banner, and every count (kmsg hits, P3-SKIP-DBLFREE) reads 0: a clean-looking lap that measured nothing. Seen in lapq_smf1 laps 6, 8, 10 (tests/integ_soak_lap.sh, 1800 s, 2026-11-10): each kmsg_A/B.txt was 5 lines of banner; netconsole.log did not carry the mxfs lines either.
- Check before trusting a kmsg-derived zero: capture contains the start mark and an end mark.
- Fix (tests/noino_reclaim_lap.sh always did this; integ_soak_lap.sh now copies it): (1) before the start mark, `nohup setsid sh -c 'echo $$ > KL.pid; exec cat /dev/kmsg > KL'`; (2) at the end write an end mark, kill the follower, `awk '/MARK$/{f=1} f' KL`; (3) grade INVALID when either mark is missing.
- A module counter reset at lap start (skip_dblfree_count) is independent of the ring and stays valid, but the lines naming the inode are lost.

### Claude shell `grep` is ugrep, scripts run GNU grep
Source: [[trap-claude-shell-grep-is-ugrep-so-buffering-tests-lie]]
- In the Claude Code Bash shell on clyde `type grep` is a function running the claude binary as ugrep 7.8.4. Scripts run by lap_queue.sh / run.sh get /usr/bin/grep (GNU grep 3.11). ugrep flushes each line into a file; GNU grep block-buffers, so a live-polled capture (`( on host cmd > file ) &` through `grep -avE` banner filters) holds every marker until the remote command exits.
- Bit lapq_uva2 and lapq_uva3 (2026-11-10): every test arm voided, the holder's HELD arrived only at EOF after the fail path released it. Before uva3 a session ran a "pipe test on clyde" in the Claude shell, saw grep flush, and wrongly ruled buffering out; file mtimes showed the capture's last write 0.4 s after the release.
- Apply: (1) test a script's tool with the binary the script calls: `/usr/bin/grep` or `env -i bash -c ...`; (2) every filter in a live-polled pipe needs line buffering: `grep --line-buffered`, `sed -u`, `stdbuf -oL`; (3) a marker present after the run but "never seen" during it: compare the capture file's mtime to the release time; last write right after release means buffering.
- Related: trap-lap-polls-live-output-through-block-buffered-grep (lapq_bul1).

## Defect-analysis traps

### Reachability trace by direct callers misses wrappers
Source: [[trap-reachability-trace-by-direct-callers-misses-wrappers-and-false-disproves]]
- Mapping direct callers of a function (e.g. `v5_pr_worker_start`) and checking whether the path function (`v5_bootstrap_run`) calls any misses wrapper calls. `v5_bootstrap_run` calls `mxfs_v5_dlm_recovery_acquire` (one-line wrapper of `_bounded`, which proves and arms the retry, which starts the PR worker) and `v5_fence_retry_one`; neither was in the grep, the trace concluded "no PR worker can exist at the refusal" and nearly removed a real defect as DISPROVED. The code carried a comment recording the path as MEASURED (s151a, at `v5_refused_mount_stop_workers`).
- A disproval is a disposition; a one-level caller walk is sampling, not enumeration, and fails silently.
- Apply: build the target's caller set transitively to a fixed point, intersect with the path's calls; grep source comments for the path's name plus "measured"; get the fresh-agent review before removing a record as disproved (here it caught it: `/mxfs/evidence/switch_review_1113x.txt` Q1). Provenance: item tcp-mount-refusal-uaf, 2026-11-13, worker-4.

### No-peer recovery is bootstrap, not P163, and skips the settle purge
Source: [[trap-no-peer-recovery-is-bootstrap-not-p163-and-skips-the-settle-purge]]
- A lap waiting for `P163-RECOVERY-COMPLETE` after an unclean departure with NO peer mounted FAILS on a recovery that happened. When the departer was the last node, the next mount recovers via whole-cluster bootstrap: kmsg `P-BOOT-ADOPTED-LOG slot=<victim>` ("bootstrap owner mounting a certified victim's slice as its own log"), `P-BOOT-RECOVERY-COMPLETE term=N K=<victim slot>`, victim's view `P-BOOT-STATE RECOVERY_COMPLETE victims=<mask>`; mount takes ~26 s (waits out the death window); no P163 line.
- Beyond the instrument: the bootstrap owner ADOPTS the victim's slot index (`mxfs_disklock_claim_victim_slot` sets slice_adopted=false); its own-slot settle takes `P226-SETTLE-PASS1-NOPURGE`, leaving the index's leftover bits unpurged, invisible to the CAW teardown census (held/owed only) at its later clean departure. "Peers recover the slot and their purge clears the index" is FALSE with no peer; any fix relying on a peer's post-replay purge must also cover the bootstrap path.
- Apply: count `P163-RECOVERY-COMPLETE\|P-BOOT-RECOVERY-COMPLETE`; when reasoning about who purges a dead node's CAW index, check a live member existed. Provenance: lapq_csd4b (2026-11-13, D-CAW-DEGRADED-SETTLE-LEAK-CAN-BE-CERTIFIED-CLEAN-AT-DEPARTURE), A kmsg 971.11-971.17 in /mxfs/evidence/20261113T161243Z_settledeg_csd4bdlastff.

## Fault injection and vSphere lab

### virsh suspend never expires guest SCSI timers
Source: [[trap-virsh-suspend-freeze-never-expires-guest-scsi-timers-use-san-mute]]
- lapq_palv3 (2026-11-10, item lab-deploy-hygiene): freezing the victim 40 s with `virsh suspend` (past the guest's 30 s SCSI command timeout) to force the frozen-victim PAL lap's cleanup to meet a degraded multipath map forced nothing: sda and sdb 'active ready running', 0 in flight, no D-state task.
- Why: a paused KVM guest's clock stops, so jiffies-based SCSI timers never see the pause (dmesg 'clocksource: Long readout interval ... cs_nsec: 42723337783 wd_nsec: 495993284'; wall clock fell further behind the host each freeze: 6 s, 48 s, 56 s). After PREEMPT AND ABORT the victim's writes return RESERVATION CONFLICT (one burst on thaw); dm-multipath treats that as a nexus error, not a path failure.
- Apply: for real timeouts, EH, iSCSI session recovery and failed/queueing paths use `scripts/san_net.sh mute <node> a|b on` (netem loss 100% on the node's SAN tap; frames reach the target, no answer returns); tests/mpath/preempt_abort_landing.sh has it as PAL_MUTE=1, lifted after the cleanup's first snapshot. Never rely on freeze length to cross a guest timeout. Grade "degraded" from the victim's own state (sysfs state/inflight, multipathd path states, D-state tasks), never the injected parameter.

### vSphere panic lap: kdump reboots the victim, vCenter certifies by boot tag
Source: [[trap-vsphere-panic-lap-kdump-reboots-the-victim-and-vcenter-certifies-by-boot-tag]]
- On vSphere shared-attachment kill laps (tests/vsphere_shared_fence.sh kill panic) the victim must stay powered on and silent so the survivor's fence=vcenter powers it off. A fresh mkosimage AlmaLinux 9 guest has kdump ACTIVE (crashkernel=1G-2G:192M,...): sysrq-c boots the crash kernel, saves a vmcore under /var/crash and reboots. The new boot re-tags its VM (mxfs-vcenter-tag.service), so the survivor certifies `P238-SHARED-FENCE-ENDED ... obs=host-booted-again` (kind 29) with no power-off, and the harness check "victim's VM is powered off" fails (got poweredOn). `kernel.panic=0` does NOT stop this; kdump intercepts first.
- Apply: before every panic lap `systemctl stop kdump` on the victim and confirm `/sys/kernel/kexec_crash_loaded` = 0 (tests/vsw1_kill_lap.sh does and records it). Measured 2026-11-13 lap l1-DA vs l2-CA..l8-CB.
- Same rebuild: `pip3 install pyvmomi` on EL9 gives pyvmomi 9.x needing Python >= 3.10, fails on EL9's 3.9 ("Python 3.10 or newer is required"), then scripts/vsphere_fence_setup.sh fails "pyVmomi does not import". Pin `pip3 install "pyvmomi<9"` (8.0.3.0.1 imports). The ISO kernel's kernel-devel (5.14.0-611.5.1.el9_7) is gone from repos: install `kernel kernel-devel` (latest) and reboot before scripts/platform_build.sh.

### vSphere lab memories describe guests and shared disk that no longer exist
Source: [[trap-vsphere-lab-memories-describe-guests-and-shared-disk-that-no-longer-exist]]
- Compiled vSphere memories (nested ESXi lab, esxhost2 lockups, shared attachment) describe vstest1/vstest2 and the multi-writer VMDK on datastore mxfs-shared as standing; on clyde they are not (measured 2026-11-13, worker-1, item silent-peer-pass-shared, no VM started; disks removed 2026-10-14..16):
  - `~/vms/vsphere` (the `vms` NFS datastore) holds only two vCLS-* folders (mtime 2026-10-14).
  - `/mxfs/disks/vsphere` (`~/disks/vsphere`, backing of `scripts/vsphere_lun.sh`'s vsphere01.img and so VMFS mxfs-shared) is empty (mtime 2026-10-16).
  - `~/vms/vmware/shared-cvmdk` gone; no SCST target named vsphere; lab file and dnsmasq name no vstest; `getent hosts vstest1.vm.localdomain` returns nothing. Left: ESXi boot disks and vCenter's disks in `~/vms/vmware/{esxhost,esxhost2,vcenter}`.
- Cost avoided: a director plan was about to queue a lap powering down the pool, starting 46 GiB of nested hypervisors and running kill laps on nonexistent guests; every lap VOID, a chain slot wasted.
- Apply: before planning vSphere work, `ls ~/vms/vsphere` should show vstest* folders and `ls /mxfs/disks/vsphere` vsphere01.img. If missing, rebuild: (1) mkosimage guests on vsphere/lab one at a time; (2) `vsphere_lun.sh setup` and `datastore`, then `vsphere_shared_disks.sh vmdk` (each new VMDK gets a new naa id: update `SHARED_WWID`); (3) `PLATFORM_TREE=... scripts/platform_build.sh` per guest. Needs the nested lab running, so a memory-gated window.
