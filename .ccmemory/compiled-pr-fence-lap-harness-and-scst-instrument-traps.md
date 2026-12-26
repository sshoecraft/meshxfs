---
name: compiled-pr-fence-lap-harness-and-scst-instrument-traps
description: Assorted lap/harness traps: PR fence grading, ledger states, SCSI offline/removal, SCST log floods and counters, sg_persist, sole survivor, lap scrip…
metadata:
  type: feedback
tags: [compiled, trap, lap, pr-ledger, scst, scsi, harness]
---

Assorted group (kind: assorted, no single topic): lessons from MXFS persistent-reservation (PR) fence/quarantine lap queues and the SCST/SCSI/ssh instruments they read, 2026-11-27/28. Sections below by area.

## Grading fences and PR ledger state

### P238-FENCE-DONE is not "fenced" [[trap-p238-fence-done-is-not-a-completed-fence-grade-p236-fence-certified]]
A lap grader counting `P238-FENCE-DONE` reads 0 on an ordinary 2-node fence and grades a correct fence "neither resumed nor fenced".
- `P238-FENCE-DONE` is the `-EEXIST` arm of `v5_pr_fence_prove_locked` (dlm/v5_mount.c): somebody ELSE already certified the victim. At two nodes the survivor is the only prover, so it never prints.
- A node's own completed fence prints, in order: `P236-FENCE-INTENT` (debug level 7, still in a `cat /dev/kmsg` follower), `P-PR-FENCE preempt-and-aborted dead node <id>` (warn), `P236-FENCE-CERTIFIED` (warn), `P236-FENCE-SEALED`.
- Grade on `P236-FENCE-CERTIFIED|P238-FENCE-DONE`; take the PREEMPT instant from the `P-PR-FENCE preempt-and-aborted` line's kmsg stamp (field 3, microseconds since boot) plus that node's own `date +%s%3N` minus `/proc/uptime` pair.
- Seen lapq_deep2 line 2 (tests/idle_session_reset_lap.sh ONLY mode): survivor fenced at ~12 s, victim self-fenced on return, first grader printed FAIL outcome=neither.

### Clean unmount leaves the ledger entry REGISTERED, not RETIRED [[trap-clean-unmount-leaves-pr-ledger-entry-registered-not-retired]]
- A clean departure unregisters its PR key AFTER its last ledger write (under Write Exclusive All Registrants an unregistered initiator cannot write), so its entry stays REGISTERED with the key absent from READ KEYS. Select treats it as reusable (P-PRKEY-STALE-ENTRY).
- `mxfs_prledger_set_retired` is called only on refused-mount unwinds (dlm/v5_mount.c ~28635, ~29852). FENCED is the common "gone" state (P-PRKEY-FENCED).
- A previous boot's REGISTERED entry whose key is present is EITHER a dirty slot (a heartbeat record names the key; its recovery owns it) OR a clean departure's leftover plus a late REGISTER (no record names it; nothing removes it). Tell them apart by heartbeat records, never ledger state.
- Bit lapq_prres_d (D-REGISTER part (c)): STATE=retired staged a REGISTERED entry; the build handled only FENCED/RETIRED, the residue stayed, and a write down the returned path was accepted.

### Same-boot remount logs REGISTERED, not PUBLISHED [[trap-prkey-published-not-logged-when-a-mount-reuses-its-boot-entry]]
- lapq_prl1 control laps prl1tc1/prl1cc1 (module FA8EAC0A): counting `P-PRKEY-PUBLISHED` read 0 though the publish landed. On a second mount of the same boot the key already owns an entry; the kernel logs only `mxfs: P-PRKEY-REGISTERED idx=1 key=0x... gen=1 node=<new node id> rc=0` (dlm/prledger.c prl_own_transition), easily confused with scsipr's `P-PRKEY-REGISTERED '<dev>' key=... keys=N`.
- Grade from the platter: `tests/lib/offline_sector_read.py ledger <dev> 0 <ss>` prints every MXPK entry as idx:state:node:key:seq; the publish is that key's entry changing node id and seq (560286808:..:1 -> 2717961102:..:2). For log counts match both `P-PRKEY-PUBLISHED` and `P-PRKEY-REGISTERED idx=`. tests/prledger_under_run_lap.sh does both.

### Sole survivor is not single-node; allocator refuses entry numbers [[trap-sole-survivor-is-not-single-node-and-allocator-refuses-entry-numbers]]
Two default-build facts that made four queues (lapq_pra1-pra4) measure nothing:
1. `mxfs_v5_dlm_is_single_node()` (dlm/v5_mount.c ~35536) answers "not single-node" for a mount that has EVER had a peer while `sole_survivor_multi=1` (default since 0.90.138). A record saying "returns early on a single-node mount, so a sole survivor ..." is about the `sole_survivor_multi=0` control world; check the record's date against the switch. Survivor frees, discharges, recycles run the multi-node arms.
2. `mxfs_dialloc_validate_candidate` (xfs/libxfs/xfs_ialloc.c ~2221) refuses any picked inode number holding a FREE, FREE_PENDING or CHAIN_LIVE free-publication entry (`dialloc_pubpend_refuse=1`, probe P946-VALIDATE-PUBPEND) on every mount that has had a peer. A create never recycles an entry-bearing number; `P-FREEOB-CHAIN-LIVE` (chain > 0) is never minted on the default build: 0 lines in 3750 kernel logs vs 14382 P946 refusals. Hazards needing "chain > 0" or "a FREE entry against a live-again number" are unreachable.
- Also: the committed free image is written by mxfsaild ~10 ms after the ifree commits, so a later ssh step never meets the entry; back-to-back remove+create allocates a different number (inactivation has not freed it yet); `dmesg | grep` on a lab node's 16 MB ring costs ~1 s per call.

## SCSI / multipath

### SCSI OFFLINE is no quarantine [[trap-scsi-offline-refused-from-transport-offline-quarantine-silently-fails]]
- Trap 1: `scsi_device_set_state(p, SDEV_OFFLINE)` returns -EINVAL from SDEV_TRANSPORT_OFFLINE (drivers/scsi/scsi_lib.c state table); a path whose iSCSI session failed past its replacement timeout, or whose PR command just timed out after a long wait, is in that state. lapq_prmq2 line 3: `P-PR-PATH-QUARANTINED ... offline_rc=-22`; path came back, fill adopted it. Stepping TRANSPORT_OFFLINE -> QUIESCE -> OFFLINE under `p->state_mutex` succeeds (`pr_offline_via_quiesce`).
- Trap 2: a successful OFFLINE does not stay. `__scsi_internal_device_block_nowait` (scsi_lib.c ~2950) moves OFFLINE -> BLOCK on session failure (legal), the next unblock moves BLOCK -> RUNNING; QUIESCE -> BLOCK is legal. iscsid (open-iscsi 2.1.9: strings 'online device %s', 'running') writes `running` on session reopen; sysfs `store_state_field` accepts RUNNING<->OFFLINE. lapq_prnm1 lines 2 and 6: offline_rc=0, path read offline after fault lifted, then 'Power-on or device reset occurred' (re-login), device running, fill adopted it 190 ms later. The earlier belief "an unblock leaves OFFLINE alone" was true of the unblock alone and wrong as a conclusion.
- What holds: only a removed device (`scsi_remove_device`, SDEV_DEL); nothing but a rescan brings it back, as a NEW scsi_device (new pointer, maybe new sdX, same H:C:T:L). Quarantine must remove the device and remember H:C:T:L. MXFS: `pal/linux/kern.c` `pr_quarantine_durable`.
- Apply: grade by `/sys/class/scsi_device/H:C:T:L/device/state` (absent = removed) after session recovery AND after rescan, never on a log line or sd name.

### sg_dd to a removed sd device makes a file [[trap-sg-dd-to-a-removed-sd-device-creates-a-file-that-blocks-its-node]]
- `sg_dd ... of=/dev/sdX` (or `dd of=`) after the device was removed (SDEV_DEL, `echo 1 > .../delete`, MXFS `pr_quarantine_durable`) creates a regular file at /dev/sdX on the guest devtmpfs; with `seek=<last LBA>` it is a sparse file LUN-sized. After a rescan devtmpfs cannot create the node over it. `sg_turs` says "Inappropriate ioctl for device", multipathd logs "tur checker doesn't support this device", path is `active undef` or `failed faulty`; every later prep's two-path check fails ("mounted on 1 active path(s)").
- Observed lapq_prmq4 lines 5-7, lapq_prkp2 line 2 (test3): /dev/sda was a 21474836480-byte file written by tests/pr_mount_quarantine_lap.sh's probe.
- Fix: guard every write probe with `[ -b $DEV ]`. Recovery: `rm -f /dev/sdX` (only after `[ -f ] && [ ! -b ]`), delete the device again and rescan sessions, then `tests/mpath/path_heal.sh <map>` (rescan, set running, `multipathd reconfigure`, wait for every path ready). `udevadm trigger` alone does not recreate the node.

### sg_persist: INQUIRY first, exit 0 on failure [[trap-sg-persist-sends-inquiry-first-and-exits-0-on-transport-failure]]
- Without `-n` (`--no-inquiry`) sg_persist sends an INQUIRY before the PR command. On a cut/delayed/muted path the INQUIRY sits in the delay; session fails (`DID_TRANSPORT_DISRUPTED`), the PR OUT behind it is refused locally (`DID_NO_CONNECT`), never reaching the target; the lap measures nothing about a late PR command and looks like a clean negative ("the late REGISTER never landed").
- In that failure sg_persist exited 0 (lapq_prlate2, Ubuntu 24.04 sg3-utils). Grade its printed text (`transport:`, `Host_status`, `Sense key`), never rc.
- A path cut or session reset leaves a unit attention (`I_T nexus loss occurred`) on the next command down that nexus; issue two `sg_turs` per path first.
- Every sg_persist in a lap gets `-n`. See `tests/pr_register_late_land_lap.sh`.

## SCST target and host log

### One kernel line per reservation conflict [[trap-scst-logs-a-kernel-line-per-reservation-conflict-racers-flood-the-guard]]
- SCST writes `scst_set_cmd_error_status: Reservation conflict (dev ..., initiator ...)` to the host kernel log for EVERY refused command. A fenced initiator that keeps issuing commands floods clyde's log; `mxfs-clyde-guard` halts the rig (`reason: FLOOD`, >60 lines/s for 64 s); every queue's next preflight is refused for 300 s, laps voided.
- lapq_cawrace2: two caw_verify racers ran 30,000 rounds past a PREEMPT AND ABORT, ~41k conflicts in 70 s, guard halted 06:14:51Z; snapshot 399/400 conflict lines; voided sig4k3 line 2 and ctx2 laps 6-9.
- A lap that fences an initiator must stop its I/O at the first conflict: `caw_verify --stop-on-conflict`, or bound the loop by conflicts, not rounds. On a FLOOD halt read the snapshot's `dmesg_tail` and count distinct lines first; a conflict flood points at a lap, not the host.

### write_cmd_count counts close-aborted writes; journalctl --since is local time [[trap-scst-write-cmd-count-counts-close-aborted-writes-and-journalctl-since-is-local-time]]
(lapq_mzl9 grading, 2026-11-27.) The path-flap lap's `late_execs` (tests/iotrace_late_writes.py, tests/zombie_late_writes.py) is every rise of the muted session's SCST `write_cmd_count`. A default-arm fence lap printed late_execs=1 and a fill-register lap 2 with 2 HAZARDs, which by the queue's frozen READ meant "fence not met".
- Counter source (/src/scst): `scst_finish_cmd` (scst/src/scst_targ.c) increments `io_stats[cmd->data_direction]` for every finished command. `scst_set_cmd_error_status` (scst_lib.c) sets `data_direction = SCST_DATA_NONE` first, so a write refused with RESERVATION CONFLICT (or any CHECK CONDITION) is NOT counted. A write still waiting for Data-Out when its connection closes is aborted by NEXUS_LOSS_SESS (iscsi-scst nthread.c close_conn, iscsi.c conn_abort / iscsi_fail_data_waiting_cmnd) with no status, so it IS counted though never executed.
- Tell apart in the host kernel log: `scst_set_cmd_error_status:...:Reservation conflict (dev X, initiator Y, tgt_id N)`, `TM fn NEXUS_LOSS_SESS/6 (... initiator Y, target T)`, `Aborted cmd ... finished`. With a 15 s netem delay on the cut NIC, real late executions land ~15.0 s after the cut; close-aborted ones ~19 s (conn error ~4 s + delay), in control and fence arms alike. The lap keeps `host_scst.txt`; analysis prints `late_execs`, `late_aborted`, `late_rejected`, `hostlog=`. `tools/iotrace_regrade.sh <evidence dir>` regrades from the journal; `tools/mpf_queue_grade.py <label>` prints a fence queue's laps with window-scoped kernel-log counts.
- Second trap: `journalctl -k --utc --since "2026-11-27 14:20:56"` printed `-- No entries --`. `--utc` changes only OUTPUT; `--since/--until` are LOCAL time (clyde UTC-6), so the window was six hours ahead; the empty answer was misread as "target logged nothing" for two requests. Use `--since "@<epoch>"` (and `-o short-unix`), and distrust "No entries" until `journalctl -k -n 2` shows the journal is readable.
- Apply: before treating a counter as "executions", read where the counted object increments and which outcomes change the bucket; the instrument is right until code and a second source prove otherwise, then fix the instrument.

## Lap script and node mechanics

### Lab nodes autoload mxfs at boot [[trap-lab-nodes-autoload-mxfs-at-boot-insmod-file-exists]]
After a node restart, `insmod /root/mxfs.ko.prep ...` must be preceded by `[ -d /sys/module/mxfs ] && rmmod mxfs`, then insmod, then compare `/sys/module/mxfs/srcversion` with the tree's. Some nodes (test3, test5 seen) autoload a module at boot (possibly an older installed one with other args): lapq_prres_u and lapq_prres_b aborted every line with `insmod: ERROR: could not insert module /root/mxfs.ko.prep: File exists` on test3/test5 while test1 loaded fine. A boot-loaded module may lack force_transport=1 (TCP), so reuse is not an option.

### ssh wrapper blank lines defeat non-empty tests [[trap-ssh-wrapper-blank-lines-make-nonempty-file-tests-lie]]
Output via `tools/mxfs_sshpass.sh` (laps' `on`/`vklog` helpers) can open with blank lines (filtered login banner) even when the remote grep matched nothing. `[ -s "$OUT/lines.txt" ]` or `| grep -q .` fires at once. lapq_prkp1 lines 2-4: the watch "saw" a withdrawal at +1.2 s with zero matching lines, cleaned up and unmounted the node 7 s in; three laps void; lapq_prap1 had the same test on the adopt line. Test for the line: `grep -aqE '<pattern>' file`; for state words take the first matching line (`grep -m1 -E '^(running|offline|...)$'`), as tests/pr_mount_quarantine_lap.sh does.

### Swap a running lap script by rename [[technique-swap-a-running-lap-script-by-rename-not-in-place]]
bash reads a running script by byte offset; an in-place edit (Edit/Write rewrite the same inode) while a queue runs it makes the running instance read shifted bytes, possibly execute a half line, and void the lap (prmq1 laps 3-4, prmq2 lap 4 were voided so). Technique: `cp -p script <scratch>/script; edit the copy; bash -n <scratch>/script && mv <scratch>/script script`. rename() swaps the directory entry; the running bash keeps the old inode, the next lap gets the new file. Used on tests/pr_known_path_lap.sh and tests/pr_adopt_proof_lap.sh mid-queue with no voided lap. Scratch must be on the same filesystem for atomic rename (cross-fs mv copies and unlinks, still leaving the old inode to the running reader). Does not help a script that `source`s another file mid-run: that file is read fresh when sourced.
