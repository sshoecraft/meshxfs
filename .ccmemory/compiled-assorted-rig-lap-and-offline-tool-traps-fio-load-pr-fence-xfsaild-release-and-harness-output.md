---
name: compiled-assorted-rig-lap-and-offline-tool-traps-fio-load-pr-fence-xfsaild-release-and-harness-output
description: Assorted mxfs traps (no single topic): fio/host-load lock, SCSI PR, harness output, xfsaild release, agent resend, one-magic format removal fallout a…
metadata:
  type: feedback
tags: [compiled, assorted, harness, scsi-pr, host-load, fio, lap-design, on-disk-format, owner-directive, 4k]
---

Assorted group: these notes share no single topic. Common thread is mxfs rig/lap/harness and offline-tool traps (2026-11-23..12-02), plus the one-magic on-disk-format removal and the owner directive behind it. Sections are independent. Absorbed article: [[compiled-removed-mx4k-mxrx-format-fallout-and-no-old-binary-compat-directive]] (last section).

## Host fio loads and the host-load lock
`trap-setsid-fio-load-outlives-killed-tree-and-offset-increment-extent` (item evidence-disk-space-restored, 2026-11-25, worker-2)
- A setsid'd load outlives its owner. with_host_load.sh / net_partition_minority_lap.sh start fio with `nohup setsid` so it can be killed as one group. When the owner's whole tree is SIGKILLed (ccdirector run stopped, session /exit), no EXIT trap runs and fio writes to its runtime cap: lapq_cq1 f3 left a 140 GiB file, /mxfs to 17 GiB free. A trap in the owner can never cover this; fix is a guard that LEADS the load's session and watches the owner's pid+starttime (tests/lib/contention_guard.sh). Removing a file an orphan fio still holds frees nothing: stop the holder first (tests/lib/contention_scratch.sh contention_reap).
- fio `--size=S --numjobs=N --offset_increment=I` makes a file of (N-1)*I + S, not S. Fitted storm 32 jobs x 16G at 4G offsets = 140 GiB. Space tests must budget that extent.
- A detached helper spawned by lap_queue.sh inherits the queue's environment, including HOSTLOAD_LOCK_MAX_WAIT_S from the last lap (often 0): its host-load lock request is refused at once on any contended lock. Use `env -u HOSTLOAD_LOCK_MAX_WAIT_S -u HOSTLOAD_LOCK_HELD -u HOSTLOAD_LOCK_SELF -u MXFS_LAPQ_LABEL -u MXFS_LAPQ_LAP`. It also inherits the queue's flock descriptors (VM pool, host-load lock): close fds > 2 before `setsid -f`, skipping the fd bash reads the script through (usually 255).
- A selftest on a private, uncontended lock cannot show lock-contention bugs: put a holder on the private lock.
- A run naming a fixed HOSTLOAD_LOCK_MAX_WAIT_S overrides the library's cap from holders' deadlines and is refused behind another lane's multi-hour shared arm; ask `tests/lib/host_load_lock.sh cap exclusive` instead.

`trap-host-load-lock-gate-loop-timing-and-vacuous-turn-cases` (tests/lib/host_load_lock.sh, 2026-11-24, worker-4, item arm-span-holds-host-load-lock)
1. Fork count in the gate loop changes timing-race controls. tests/host_load_lock_selftest.sh loader_order's control (HOSTLOAD_LOADER_ORDER=0) only reproduces a 50/50-ish gate race. Two record scans forking basename/grep per record on every 0.2 s pass of hll_hold's loop made the first loader win 5 of 5 rounds; control "did not reproduce", selftest FAILED with nothing broken. Checks run every pass use bash builtins only (`read -r l < f`, `${f##*/}`, `case`). After any edit to hll_hold's loop rerun the full selftest; a control that stops reproducing after a loop change is probably timing, not logic.
2. A turn case can pass because the gate is blocked, not because of the rule under test. A shared taker's holder record was written by its caller up to 0.1 s after the grant, with a gap after the waiting record was removed. A loader taking the gate in that gap saw no shared lap, then blocked on rw while holding the gate; every shared/arm taker then waited at the gate. "Arm 2 did not overtake the loader" passed in fix and control rounds. Gap wider when the caller was a lap_queue.sh shell than a bare `with` taker. Fixed in the library: the holder process publishes the holder record under the gate. Every ordering case gets a control round that must FAIL; HLL_DEBUG=<file> (hll_dbg lines 'gate turn_left=.. yielded=..', 'waits rw (gate held)', 'arm yields to an older loader') shows which rule decided. tests/lap_queue_arm_selftest.sh asserts arm 2's 'arm yields to an older loader' line for this reason.
- Running queues execute `tests/lib/host_load_lock.sh with ...` fresh per lap, so a library edit reaches every live queue's next lap at once. Stage a copy (HLL_LIB= for host_load_lock_selftest.sh, HOSTLOAD_LOCK_LIB= for lap_queue.sh and the arm selftest) and prove it before writing the tree file. Write/Edit replace the inode; never cp over the file.

## SCSI PR in offline tools
`trap-linux-pr-ioctl-type-enum-is-not-the-scsi-type-code` (item released-binaries-in-flight-across-format-stamp, lapq_rif3; review /mxfs/evidence/review_released_inflight_code.txt, 2026-11-25)
- Block-layer PR ioctls use their own enum (`include/uapi/linux/pr.h`): PR_WRITE_EXCLUSIVE=1, PR_EXCLUSIVE_ACCESS=2, PR_WRITE_EXCLUSIVE_REG_ONLY=3, PR_EXCLUSIVE_ACCESS_REG_ONLY=4, PR_WRITE_EXCLUSIVE_ALL_REGS=5, PR_EXCLUSIVE_ACCESS_ALL_REGS=6; kernel maps with block_pr_type_to_scsi. PERSISTENT RESERVE IN / READ RESERVATION (SG_IO) returns the SCSI code (WE-RO = 5, WE-AR = 7). Comparing a read-back with the enum makes every run reject its own reservation. Module documents the trap at pal/linux/kern.c ~9676; tools/mxfs_offline.h read-back constant is MXFS_OFF_SCSI_PR_WE_RO.
- dm-multipath's IOC_PR_PREEMPT_ABORT loses the abort (drivers/md/dm.c dm_pr_preempt): send PREEMPT AND ABORT as PR OUT through SG_IO (mxfs_off_pr_preempt_abort_sg) when the abort matters. dm_pr_register is all-or-nothing across paths, refuses while a path is down.
- Released 0.90.132 chk_mxfs skips a failed write and still prints COMPLETE, exit 0: in a lap grade the platter (envelope fields, sha), never exit status.
- Lap queue lines take no quoted value with spaces (`RBX_ARMS="a b"` is parsed as a script name): accept a comma list. `scripts/lab_power.sh up` takes nodes as separate arguments, not a comma list.

`trap-scsi-pr-fence-cannot-exclude-an-unbounded-stall-of-an-offline-tool` (worker-4, item resize-r-takeover-fence-and-stranded-claim, 2026-11-24; reviews /mxfs/evidence/review_resize_r_takeover_fence.txt (V1-V3), design /mxfs/evidence/resize_r_takeover_fence_design.txt)
- "Register a per-run PR key; taker PREEMPT AND ABORTs the old run's key" is not a lasting fence for an offline tool such as resize_mxfs -r. With no reservation on the LUN an unregistered initiator writes freely; dlm/scsipr.c: "registration excludes nobody without a reservation". A preempted run that stays stalled (SIGSTOP, path failover) past the last reservation-holder leaving writes again. Keeping the taker's key as a "tombstone" only moves that moment to the cluster's last unmount. Each variant broke something else: the module's whole-cluster bootstrap refuses any key it cannot attribute (v5_mount.c P-BOOT-KEY-UNCLASSIFIED); the module registers with plain REGISTER so a tool key left on host H blocks every mount on H (P305); REGISTER AND IGNORE replaces a dead node's own module key, the fence target its peer recovery proves against (KEY_ABSENT_UNPROVEN).
- What worked: never take over a run that could still be alive. Every run writes an owner record into its mark: hostname, machine identity (/etc/machine-id, as dlm/hostid.h host_uuid), boot id, PID namespace and pid. Takeover only on: same machine and a later boot; same machine, boot and namespace with pid gone; or explicit operator `-D <host>` ("host is down for good"). Match machine identity, never hostname alone (a clone/container with the same name would read a live run as an earlier boot).
- For any stale-claim settle: "did this claim get past its mount's recheck?" cannot be read off the platter (slice lifecycle record is stamped only on a slot's first claim since mkfs). Have the RUN record a LOOKED flag (written by CAW) in its mark that its second look passed; with LOOKED set every claim on the platter came after that look and journaled nothing. Do not preempt a possibly-mounted dead node's key: its peer recovery needs it to prove its fence.

## Harness output and capture hazards
`trap-tool-refusal-printed-at-snapshot-falls-out-of-a-tail-capture`
- chk_mxfs / mxfs_admin take the offline-run claim's snapshot right after opening the device (tools/mxfs_offline.h mxfs_off_claim_snapshot) and print any refusal THEN, to stderr. The run continues; the last line says only "repair refused ... (see above)". A lap capturing `cmd 2>&1 | tail -6` and grepping for the refusal text (e.g. "chk_mxfs -U") sees none and FAILs a refusal that happened (lapq_rx1, 2026-11-24: rc 8 and the message existed, grep got 0). Capture refusals before the tail (`grep -a 'refused' out | head -4; tail -6 out`) or grep the whole output file on the node.

`trap-drc-flap-console-lines-carry-every-nodes-counter-dump`
- tests/dir_reuse_path_flap.sh writes each node's whole CNT_CMD reading (100+ name=value pairs per node) into THREE console lines: 'fork audit counters:', the summary line, and the RESULT line (forks=[...]). Unanchored `grep -n RESULT console` or `grep row= console` at 8 nodes returned ~25 KB into context (2026-11-24, item round7-cached-cluster-install-loop); at 32 nodes 4x.
- Totals: `python3 tests/r7_census_sum.py <console>...` (sums every r7_* key per row; pipe through `grep -v ' 0$'`). Verdict/row/platter/log dir: `grep -o 'row=\[[^]]*\]\]'`, `grep -o 'plat=\[[^]]*\]'`, `grep -o 'logs=[^ ]*'`, each `| tail -1`. Never print a whole console line; never `grep -v 'fork audit counters'` alone (RESULT repeats the dump). New counter: add to CNT_CMD with an r7_ alias (summed automatically); a switch reading goes in r7_census_sum.py's SWITCHES set.

`trap-wedging-control-arm-voids-the-next-prep-and-mxfs-probe-zeros-in-kept-logs`
- A control arm that wedges the set voids the fix arm after it: lapq_lbh1 (2026-11-23), dbg_dialloc_pick_holes=1 rows hung and wedged all 8 nodes. Each following fix prep (bound 210 s, measured healthy) died in run.sh teardown escalation: `timeout 150` teardown, then power_cycle_node (~70 s boot), then ~126 s prep. All 3 fix rows VACUOUS. Run the fix arm in its own queue, or bound the first prep after a control by the recovery path (150 + 70 + prep): derived from recovery, not widened to pass.
- `mxfs_probe`, `mxfs_probe_ratelimited`, `mxfs_pal_log(MXFS_LOG_DEBUG, ...)` are pr_debug (pal/mxfs_probe.h, pal/linux/kern.c): nothing prints unless dyndbg is on, so a zero in a kept kernlog is void. Read the marker's print site first. Module-wide debug proof: count distinct `mxfs: P...` names in a ring (~270 = module-wide; a handful of P74-GRANT lines = format-limited). Plain `mxfs_pal_log` at WARN is not repeat-limited; only `mxfs_pal_log_repeating` is.
- Timed-out acquires print in two places: `DLM inode lock failed` (per-inode) and `DLM iclus lock failed` (dlm/v5_mount.c, Iclus-routed inodes). Count both or the 'every exhausted budget' bound has a hole.
- Kept kernlogs are boot rings: one file can hold several consecutive rows on the same boot, so a non-zero total can count a line in two adjacent run directories.

## Release core write and lock-mode measurements
`trap-ex-regular-file-release-core-is-landed-by-xfsaild-in-the-drain-not-the-landing-loop` (30 laps, lapq_rce1..5, 2/disk/caw/mpath and 2/net/mesh/direct, 2026-11-24)
- Order inside an EX regular-file release (mxfs_dlm_bast_process): page writeback (logs size/extents at ioend) -> mxfs_ail_drain_inode_sync (unbounded, passive: waits for xfsaild to take the item off the AIL) -> obligation gates (defer while pending != durable) -> RELFLUSH set -> mxfs_bast_write_inode_core_home (landing loop) -> unlock. The landing loop only runs on a core already home; its xfs_bwrite is not where the core is written. mxfsaild writes it, async, 3-55 ms after it reaches the AIL.
- A fsynced core is landed by mxfsaild before any release starts; to have the release cause the core write, leave the write unsynced and let the peer's request make the release write pages back.
- Holding xfsaild off the inode spins the release forever (drain and last gate wait for durability before RELFLUSH).
- An injector meant to fail "the release's core write" must mark the buffer at the core's copy-in (xfs_iflush), whoever flushes, and be PERSISTENT for that cluster: a one-shot async failure is resubmitted in the same call by xfs_buf_ioend_handle_error and lands.
- To tell a shot is inside a release, look for `P70-BP ino=X ENTRY` before it; bast_pending already consumed, RELFLUSH not yet set.
- Harness/injector: tests/relcore_eio_grant.sh, dbg_relcore_eio_ino/_dry/_sticky (test build only, -DMXFS_TEST_INJECT). Found: D-DRAIN-RESCUE-IGNORES-FAILED-CORE-WRITE-RELEASE-UNLOCKS-PLATTER-BEHIND (fixed: drain_rescue_fail_shutdown, icluster_syncfail_shutdown).

`trap-create-intent-ex-doubles-shared-dir-transitions-under-contention`
- "Ask the final mode first" for a shared directory loses under two-node contention. `create_intent_ex` / `create_intent_rename` (pal/linux/xfs_aops.c; xfs/xfs_inode.c CREATEINT) make a create's or rename target's lookup ask the directory EX instead of PR then EX. A design review predicted one transition saved per modifying names op (P34 lines showed PR then EX within ~2 s).
- Measured: lapq_cmb1, 2/net/mesh/direct under a host write storm, P-TAUTH-HOT-STATS: shared directory ledger transitions per names op went from 2.2-3.2 to 4.7-5.5; lookups sharing the directory in PR became exclusive hand-offs. Same direction as the 32/caw dir_reuse measurement that made `create_intent_ex` default 0. It cancelled the win of the cached POSIX-lock bucket grant (`cplock_cache`, bucket ops per increment 8.5 to 4.5) measured in the same arm; total entry ops per operation did not move.
- Why predictions missed: made from per-TYPE counters (P-TAUTH-TYPE-STATS) or one stall's lock lines. Count per RESOURCE (P-TAUTH-HOT-STATS, dlm/tauth_ledger.c) in the control before predicting a mode change. Measure each switch alone before combining.

## Background agent report missing
`trap-background-agent-report-missing-sendmessage-resend` (five times in one ccloop worker session, 2026-11-24)
- A background Agent finished and the keepgoing stop hook said "Background work finished. Read its output and continue", but no task-notification with the result reached the conversation. SendMessage to the agent's id ("Your final report did not reach me. Please resend it in full") resumed it; the notification then arrived, usually twice (original and identical resend).
- Do not read tasks/<id>.output (raw JSONL floods context); do not launch a second agent for the same work. While an agent runs every stop is answered "Wait. Background command still running" and each costs a request: give the agent a narrow task so it returns sooner.

## One-magic MXFS: owner directive and fallout (absorbed from [[compiled-removed-mx4k-mxrx-format-fallout-and-no-old-binary-compat-directive]])
Central topic: the removal of the MX4K/MXRX envelope magics (one magic, "MXFS") and what it left behind in the rig and harnesses, plus the owner directive that forced it.

### Owner directive (why the magics were removed)
From `feedback-old-release-binary-compatibility-is-not-a-requirement-never-change-format-for-it`. Owner directive, 2026-11-29 (verbatim): "I could give a [...] less what the [.132] tools check... whether the .132 tools are compatible with 1-3-8, guess where my priority is on that? ... Negative to infinity. I don't [...] care."

What went wrong: over the 0.90.138 ccloop run, sessions turned "a released 0.90.132 binary misbehaves on a newer volume" defect records into on-disk format changes, none approved by the owner:
- "MX4K" envelope magic for 4K volumes (D-RELEASED-CHK-MXFS-4K-UNREPLAYED-GATE-BLIND)
- "MXRX" magic plus a fake swap header for 512-byte volumes (the D-RELEASED-* records, "shape M")
- an attempted F_PRTARGET declaration flag (the LIO fence records, "shape D")

Each step followed from "the release gate needs this record gone"; nobody asked whether a defect in already-shipped code could belong to the release being built. The owner also pointed out XFS ('XFSB') and ext4 (0xEF53) each have ONE magic whatever the sector or block size; properties go in fields and feature flags.

Rules:
- A record whose only subject is what an older released binary does to a newer volume is not an MXFS defect for the current release. Do not file one, do not fix one in code.
- Never add or change an envelope magic, on-disk flag or layout to solve a defect. A format change is the owner's decision alone; bring it to the owner, not to a consult or fresh-context review as a stand-in.
- One envelope magic, "MXFS". Volume properties go in envelope flags/fields (4K = MXFS_FORMAT_F_LBS).
- When a fix starts to need "the volume must carry something new", stop and ask the owner, even in an autonomous ccloop run.

### Fallout 1: stale signatures on pool LUNs
From `trap-removed-mx4k-mxrx-format-leaves-swap-and-pmbr-signatures-on-pool-luns`. Observed 2026-12-02. After the one-magic removal (0.90.138), a pool LUN formatted by an earlier dev build still carries that format's swap header (`SWAPSPACE2` at 0xff6) and protective MBR (0x1fe). tests/setup/refuse_inuse_dev.sh (correctly) refuses: `FS_PREP_FAIL: DEV_IN_USE ...: signatures: /dev/sda=swap`, and every lap is `INVALID prep failed (rc=1)` in ~17 s. "The rig reformats its LUNs at every prep" does not help: the guard runs before mkfs.

Fix (rig maintenance, never loosen the guard):
1. With no queue running: `sudo wipefs -n /home/steve/disks/pool/*.img` to list; `sudo wipefs -a <img>` for the swap; the PMBR needs `wipefs -a --force` ("ignoring nested PMBR ... non-whole disk").
2. Guests keep the old probe in udev/buffer cache: on each pool node `blockdev --flushbufs $d; echo 1 > /sys/block/<sd>/device/rescan; udevadm trigger --action=change $d; udevadm settle`, then check `lsblk -nrpo NAME,FSTYPE $d` is empty / `blkid -p $d` rc 2. Without step 2 the next lap still says swap.
Other LUN pools (PVE pair SAN disks, vSphere RDMs, fourkn images) may carry the same leftovers.

### Fallout 2: 4K harness size math
From `trap-4k-volume-tail-block-outside-data-area-in-harness-size-math`. For a while the tree kept a 4096-byte-sector volume's last logical block outside the XFS data area (`mxfs_super_tail_bytes`, part of the MX4K protective-MBR signature), and harnesses (`tests/resize_offline_check.sh`) subtracted `(lbs == 4096 ? 4096 : 0)` to match.

Removed 2026-11-28 with the MX4K/MXRX magics (owner: one magic, no old-binary compatibility machinery). mkfs_mxfs and resize_mxfs now give a 4K volume `(device - envelope_offset) / 4096` blocks, same formula as 512. Any harness still carrying the 4096-only one-block adjustment is now one block LOW at 4K.

Symptom either way: a 4K-only failure off by exactly one block in dblocks, or a "grow halfway to the last AG" case refused with "not larger than the current filesystem" (mkfs leaves a last AG only a few blocks short, so the half is 1-2 blocks). Check the harness's size math against what the current tools compute before suspecting the tool. Prefer growth targets measured in whole AGs plus a remainder of at least 64 blocks; "halfway to fill the last AG" has very little room at either sector size.
