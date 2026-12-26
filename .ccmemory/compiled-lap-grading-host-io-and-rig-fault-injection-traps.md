---
name: compiled-lap-grading-host-io-and-rig-fault-injection-traps
description: Assorted lap/rig traps: host I/O load, PR bursts, vSphere lab state and kdump, recovery paths, void-lap grading (queue pass count, dmesg mark, ugrep)…
metadata:
  type: feedback
tags: [compiled, trap, lap, rig, vsphere, grading, host-io, instrumentation]
---

Assorted group (the notes share no single topic): traps that void a lap, mis-grade it, or mislead a diagnosis on the MXFS lab rig. Grouped below by theme.

## Host I/O and slow-LUN attribution

### Recursive grep of /mxfs/evidence saturates sda  [[trap-recursive-grep-of-mxfs-evidence-saturates-sda-under-every-lap]]
- `grep -rln <name> /mxfs/evidence/` (or `rg`, or `grep -r` over `/mxfs`) reads ~400 GB of mostly large files on sda, the 870 SATA SSD that also carries every pool LUN image and every guest root image. No match: grep reads it all at ~540 MB/s buffered, 100% util; every lap in that window measures a saturated host. The Bash tool moves the command to background at its timeout and keeps it running 10 more minutes; exiting the turn does not stop it.
- Observed 2026-11-13 (session eb020448, 21:02:11-21:13:11Z): lapq_csd6 ran wholly inside it, mounts 10-200x slower per I/O than csd5's. The director then saw PSI io full avg300=49 and thought no lap had been running. Evidence: /mxfs/evidence/host_io_pressure_source.md.
- Guard: `scripts/deny_evidence_tree_scan.py` (PreToolUse hook on Bash and Grep, project `.claude/settings.json`) refuses these shapes with exit 2. Do not route around it with `bash -c`, a script file or a subagent; subagent briefs must carry the rule, since a command run any other way never reaches the hook.
- Instead: `find /mxfs/evidence -maxdepth 1 -name '*<name>*'` (metadata only), or grep specific files / one run's directory. Who loads the host now: `sudo -n python3 -I tools/clyde_io_census.py 10` (PSI, per-disk deltas, top tasks by block I/O, comm only). History: `sar -d -p -f /var/log/sysstat/saDD -s HH:MM -e HH:MM` (every minute, CST); `sar -B` and `sar -r` tell buffered reads (page cache grows, kswapd scans) from SCST's O_DIRECT LUN I/O. Lap consoles start with a `HOSTIO` line; check it before trusting a slow lap.

### Unlogged mount gap: divide by serial table-walk entries  [[technique-unlogged-mount-gap-divide-by-serial-table-walk-entries]]
- A mount on a slowed LUN with an unexplained gap between two kernel-log lines: look for a loop of small synchronous reads between them before suspecting PR IN bursts or locks.
- Example (2026-11-13, lapq_csd6, D-BOOTSTRAP-MOUNT-HAS-A-25S-SCAN-FLOOR): 8.3 s between `scsipr: initialized` and P-PRKEY-SELECTED. `mxfs_prledger_select` reads the 256-entry ledger one 512-byte entry at a time: 8.3 s / 256 = 33 ms per command, consistent with the same lap's 64-slot P-HBSCAN walks (938-1403 ms, ~20 ms per slot). Quiet lap csd5 showed the same walk at 25 ms total. READ KEYS printed ms=0, which ruled out H-PRIN-BURST.
- Apply: find the loop between the two lines and count its reads; divide the gap by it; compare per-read with other walks in the same log (P-HBSCAN slot_reads/ms) and a quiet lap's gap. Serial walks on the mount path: prledger walks (now bulk, prledger_bulk_read), prelude/claim/gate HBSCANs (one-command table reads behind dl_*_table_read, default 0), P-RMAN-SNAPSHOT, P-CAW-PURGE-WALL.
- csd6's slow LUN was itself host load (a session's recursive grep saturating sda). Read the lap console's HOSTIO line before calling a slow LUN an MXFS cause.

### Fleet-synchronous stalls: check periodic PR bursts before blaming data load  [[trap-fleet-synchronous-stalls-check-periodic-pr-in-bursts-before-blaming-data-load]]
- Before blaming data load for heartbeat beats at the 2 s cap or authority lease runouts, bin events by second across nodes. In lapq_lig3 (2026-11-13, 16/net/mesh/direct sustained_io) every cap-hit cluster (4-10 nodes within 1-3 s) started 0-4 s after a second in which >= 8 nodes logged `scsipr: read_keys`. Host sda did not stall at those seconds. Bounding fleet data in flight 4x lower (lun_inflight_gate) did not remove the clusters. Laps lig1-lig3 had chased the data hypothesis first.
- Why: SCST marks PERSISTENT RESERVE IN `SCST_SERIALIZED` (scst_lib.c ~1188); `__scst_check_blocked_dev` calls `scst_block_dev`, so every later command on the LU from every initiator waits, including the heartbeat COMPARE AND WRITE and FUA metadata reads. MXFS's periodic probes (reservation audit in v5_resv_health_tick, D8 self-check in v5_tcp_death_worker_fn) each send READ KEYS, READ RESERVATION, READ KEYS, fleet-aligned.
- "Jitter" trap: `next = now + P - now % Q` is NOT jitter; it snaps onto a Q grid of the monotonic clock and VMs booted together share it. A counter of passes since mount aligns peers the same way. Spread periodic cluster-wide probes by slot against the shared wall clock (`mxfs_pal_time_real_ms`).
- Tools: `tests/lig_lap_grade.py <lapq_X.queue> --timeline`; `tests/hostdisk_series.py <hostdisk_*.txt> [from to]`.

## Fault injection and vSphere lab

### virsh suspend never expires guest SCSI timers; use san mute  [[trap-virsh-suspend-freeze-never-expires-guest-scsi-timers-use-san-mute]]
- lapq_palv3 (2026-11-10, item lab-deploy-hygiene): froze the victim 40 s with `virsh suspend` (past the 30 s SCSI command timeout) to force the frozen-victim PAL lap's cleanup to meet a degraded multipath map. It forced nothing: sda and sdb 'active ready running', 0 in flight, no D-state task.
- A paused KVM guest's clock stops, so jiffies-based SCSI timers never see the pause. Evidence: dmesg 'clocksource: Long readout interval ... cs_nsec: 42723337783 wd_nsec: 495993284'; wall clock fell further behind after each freeze: 6 s, 48 s, 56 s.
- Fenced writes are not path failures: after PREEMPT AND ABORT the victim's writes return RESERVATION CONFLICT (one burst on thaw); dm-multipath treats that as a nexus error, so no path fails.
- Real timeouts / EH / iSCSI session recovery / failed or queueing paths: `scripts/san_net.sh mute <node> a|b on` (netem loss 100% on the node's SAN tap; frames reach the target, no answer returns). tests/mpath/preempt_abort_landing.sh has it as PAL_MUTE=1, lifted after the cleanup's first snapshot. Never rely on a freeze's length to cross a guest timeout. Grade "degraded" from the victim's own state (sysfs state/inflight, multipathd path states, D-state tasks), never from the injected parameter.

### vSphere panic lap: kdump reboots the victim  [[trap-vsphere-panic-lap-kdump-reboots-the-victim-and-vcenter-certifies-by-boot-tag]]
- On vSphere shared-attachment kill laps (tests/vsphere_shared_fence.sh kill panic) the victim must stay powered on and silent so the survivor's fence=vcenter powers it off. A fresh mkosimage AlmaLinux 9 guest has kdump ACTIVE (crashkernel=1G-2G:192M,...): sysrq-c boots the crash kernel, saves a vmcore under /var/crash and reboots. The new boot re-tags its VM (mxfs-vcenter-tag.service), so the survivor's helper certifies `P238-SHARED-FENCE-ENDED ... obs=host-booted-again` (kind 29) with no power-off, and the harness's "victim's VM is powered off" check fails (got poweredOn). `kernel.panic=0` does NOT stop it: kdump intercepts first.
- Before every panic lap: `systemctl stop kdump` on the victim and confirm `/sys/kernel/kexec_crash_loaded` = 0 (tests/vsw1_kill_lap.sh does it and records the state). Measured 2026-11-13 lap l1-DA vs l2-CA..l8-CB.
- Same rebuild: `pip3 install pyvmomi` on EL9 gives pyvmomi 9.x, needing Python >= 3.10, fails on EL9's 3.9 ("Python 3.10 or newer is required"); scripts/vsphere_fence_setup.sh then fails "pyVmomi does not import". Pin `pip3 install "pyvmomi<9"` (8.0.3.0.1 imports). The ISO kernel's kernel-devel (5.14.0-611.5.1.el9_7) is gone from the repos: install `kernel kernel-devel` (latest) and reboot before scripts/platform_build.sh.

### vSphere lab memories describe guests and shared disk that no longer exist  [[trap-vsphere-lab-memories-describe-guests-and-shared-disk-that-no-longer-exist]]
- Compiled vSphere memories (nested ESXi lab, esxhost2 lockups, shared attachment) describe vstest1/vstest2 and the multi-writer VMDK on datastore mxfs-shared as standing. Measured 2026-11-13 (worker-1, item silent-peer-pass-shared), no VM started: `~/vms/vsphere` (the `vms` NFS datastore) holds only two vCLS-* folders (mtime 2026-10-14); `/mxfs/disks/vsphere` (`~/disks/vsphere`, backing of `scripts/vsphere_lun.sh`'s vsphere01.img, so of VMFS mxfs-shared) is empty (mtime 2026-10-16); `~/vms/vmware/shared-cvmdk` is gone; no SCST target named vsphere; lab file and dnsmasq name no vstest; `getent hosts vstest1.vm.localdomain` returns nothing. Left: ESXi boot disks and vCenter disks in `~/vms/vmware/{esxhost,esxhost2,vcenter}`.
- A director plan was about to queue a lap powering down the pool, starting 46 GiB of nested hypervisors and running kill laps on nonexistent guests; every lap VOID and a chain slot wasted.
- Before any vSphere work: `ls ~/vms/vsphere` should show vstest* folders and `ls /mxfs/disks/vsphere` vsphere01.img. If missing, begin with a rebuild: (1) mkosimage guests on vsphere/lab, one at a time; (2) `vsphere_lun.sh setup` and `datastore`, then `vsphere_shared_disks.sh vmdk` (each new VMDK gets a new naa id, update `SHARED_WWID`); (3) `PLATFORM_TREE=... scripts/platform_build.sh` per guest. Needs the nested lab running: a memory-gated window.

## Recovery and defect-disposition reasoning

### No-peer recovery is bootstrap, not P163, and skips the settle purge  [[trap-no-peer-recovery-is-bootstrap-not-p163-and-skips-the-settle-purge]]
- A lap waiting for `P163-RECOVERY-COMPLETE` after an unclean departure with NO peer mounted FAILS on a recovery that happened. When the departer was the last node, the next mount recovers via whole-cluster bootstrap: kmsg shows `P-BOOT-ADOPTED-LOG slot=<victim>` ("bootstrap owner mounting a certified victim's slice as its own log") and `P-BOOT-RECOVERY-COMPLETE term=N K=<victim slot>`; the victim's view shows `P-BOOT-STATE RECOVERY_COMPLETE victims=<mask>`. Mount takes ~26 s (waits out the death window). No P163 line.
- The bootstrap owner ADOPTS the victim's slot index (`mxfs_disklock_claim_victim_slot` sets slice_adopted=false); its own-slot settle takes `P226-SETTLE-PASS1-NOPURGE`: leftover index bits stay unpurged and the CAW teardown census (held/owed only) cannot see them at that node's later clean departure. "Peers recover the slot and their purge clears the index" is FALSE in the no-peer case; any fix relying on a peer's post-replay purge must cover the bootstrap path.
- In a recovery wait, count `P163-RECOVERY-COMPLETE\|P-BOOT-RECOVERY-COMPLETE`. When reasoning about who purges a dead node's CAW index, check whether a live member existed.
- Provenance: lapq_csd4b (2026-11-13, D-CAW-DEGRADED-SETTLE-LEAK-CAN-BE-CERTIFIED-CLEAN-AT-DEPARTURE), A kmsg 971.11-971.17 in /mxfs/evidence/20261113T161243Z_settledeg_csd4bdlastff.

### Reachability trace by direct callers misses wrappers  [[trap-reachability-trace-by-direct-callers-misses-wrappers-and-false-disproves]]
- Deciding whether `v5_pr_worker_start` can be reached on a path by mapping its direct callers and checking whether `v5_bootstrap_run` calls any misses wrappers. `v5_bootstrap_run` calls `mxfs_v5_dlm_recovery_acquire` (one-line wrapper of `_bounded`, which proves and arms the retry, which starts the PR worker) and `v5_fence_retry_one`; neither name was in the grep, so the trace concluded "no PR worker can exist at the refusal" and nearly removed a real defect as DISPROVED. The code even carried a comment recording the path as MEASURED (s151a, at `v5_refused_mount_stop_workers`).
- A disproval is a disposition; a one-level caller walk is sampling, not enumeration, and fails silently.
- Apply: walk callers transitively to a fixed point and intersect with the calls on the path; grep source comments for the path's name plus "measured" before claiming unreachable; get the fresh-agent review BEFORE removing a record as disproved (here it caught it: `/mxfs/evidence/switch_review_1113x.txt` Q1).
- Provenance: item tcp-mount-refusal-uaf, 2026-11-13, worker-4.

## Lap grading: evidence that reads clean but measured nothing

### Lap queue pass count counts run.sh FAIL rows as pass  [[trap-lap-queue-pass-count-counts-run-sh-fail-rows-as-pass]]
- lapq_nrp1 (2026-11-13) logged `QUEUE DONE laps=13 pass=13`, every path_fabric lap `rc=0 ... no RESULT line`. Three of six rows had FAILED, each with a live-node shutdown (`lapq_nrp1_{5,9,13}.console`: `FAIL  path_fabric`). run.sh exits 0 after a row FAIL; lap_queue.sh counts any rc=0 as pass.
- For queues of `./run.sh <cfg> --pool <row>` lines, grade from each console's row line (`grep -E '^\s+(PASS|FAIL)' lapq_<label>_<n>.console`) and the board dir's kernel logs, never the queue pass count or rc.
- path_fabric keeps `kmsg_<node>_fromnode.gz` only for failing or over-limit rows; set `PF_KEEP_KMSG=1` on the row line when PASS rows must show something (e.g. a fix arm's exposure line).

### NPM lap windows miss mount-time lines  [[trap-npm-lap-windows-miss-mount-time-lines-so-arm-witness-must-come-from-in-window-lines]]
- A lap READ validating its arm from a once-at-load/mount line (e.g. `P-HB-BEAT-THREAD` for `dl_hb_beat_thread=1`) voids every lap: `tests/net_partition_minority_lap.sh` windows (`win_final_`, `win_end_`) open after mount and `kmsg_follow_<node>.txt` holds only `FOLLOW_STARTED`. The evidence dir records `MXFS_EXTRA_MODARGS` nowhere (not prep.log, not version_*.txt).
- Witness the arm from a line printed repeatedly in-window that only one arm can print (beat split: any `beat_thread=1` field on P-HB-SLOW / P-HB-ISSUE-GAP; bwc1 F survivors printed 2-13 each, C 0), or have the lap print the sysfs param at window start. Check when writing a READ, before any line runs.
- On the rrc3w2 host-writer fit, a lease closure (`AUTHORITY_LEASE_EXPIRED`) following the node's own P975-EVICT-WEDGE / `P-WITHDRAW` is the withdraw's consequence (withdraw stops the beat), not a lease cause. Classify closures against the node's first shutdown line before counting (tests/bwc_ab_grade.py: POST-SHUTDOWN).
- Provenance: worker-2 grading lapq_bwc1, 2026-11-13.

### dmesg from MARK after a long soak is empty  [[trap-dmesg-from-mark-after-long-soak-is-empty-use-kmsg-follower]]
- On a dyndbg=+p MXFS guest a soak of a few hundred seconds fills the ring buffer; `dmesg | sed -n '/MARK/,$p'` at the end finds the mark rotated out. The capture holds only the ssh banner, so every count (kmsg pattern hits, P3-SKIP-DBLFREE lines) reads 0: looks clean, measured nothing.
- Seen in lapq_smf1 laps 6, 8, 10 (tests/integ_soak_lap.sh, 1800 s, 2026-11-10): each kmsg_A/B.txt was 5 lines of banner; netconsole.log did not carry the mxfs lines either.
- Check: the capture must contain the start mark AND an end mark.
- Fix (tests/noino_reclaim_lap.sh always did this; integ_soak_lap.sh now copies it): (1) before the start mark, start a follower `nohup setsid sh -c 'echo $$ > KL.pid; exec cat /dev/kmsg > KL'`; (2) at end write an end mark, kill the follower, `awk '/MARK$/{f=1} f' KL`; (3) grade INVALID when either mark is missing.
- A module counter reset at lap start (e.g. skip_dblfree_count) is independent of the ring and stays valid, but the inode-naming lines are lost.

### Claude shell grep is ugrep, so buffering tests lie  [[trap-claude-shell-grep-is-ugrep-so-buffering-tests-lie]]
- In the Claude Code Bash tool's shell on clyde, `type grep` is a shell FUNCTION running the claude binary as ugrep 7.8.4. Scripts run by lap_queue.sh / run.sh get /usr/bin/grep (GNU grep 3.11). Into a file, ugrep flushes each line; GNU grep block-buffers, so a live-polled capture (`( on host cmd > file ) &` with on() piping through `grep -avE` banner filters) holds every marker until the remote command exits.
- Bit lapq_uva2 and lapq_uva3 (2026-11-10): every test arm voided, the holder's HELD arrived only at EOF after the fail path released it. Before uva3 a session ran a "pipe test on clyde" in the Claude shell, saw grep flush, and wrongly ruled buffering out. File mtimes showed the truth: the capture's last write came 0.4 s after the release.
- Apply: (1) test a script's tool behaviour with the binary the script calls: `/usr/bin/grep` or `env -i bash -c ...`, never bare `grep` in the Claude shell; (2) every filter in a live-polled pipe needs line buffering: `grep --line-buffered`, `sed -u`, `stdbuf -oL`; (3) a marker present after the run but "never seen" during it: compare the capture's mtime with the release time; last write right after release means buffering, not a dead or late producer.
- Related (not in this group): trap-lap-polls-live-output-through-block-buffered-grep (lapq_bul1).
