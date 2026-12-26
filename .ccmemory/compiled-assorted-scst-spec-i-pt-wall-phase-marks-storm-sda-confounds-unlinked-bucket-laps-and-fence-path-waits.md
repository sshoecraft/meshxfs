---
name: compiled-assorted-scst-spec-i-pt-wall-phase-marks-storm-sda-confounds-unlinked-bucket-laps-and-fence-path-waits
description: Assorted traps: SCST SPEC_I_PT semantics, bracketing timed ops with kmsg marks, sda storm confounds, unlinked-bucket lap design, fence-path waits
metadata:
  type: feedback
tags: [compiled, assorted, scst, pr, harness, lap-design, dlm, fence]
---

Assorted group: five unrelated traps (SCST persistent reservations, measurement method, storm confounds, lap design, DLM fence code), all from 2026-11-28 unless noted.

## SCST SPEC_I_PT semantics
From `trap-scst-spec-i-pt-needs-a-port-transportid-and-an-unregistered-nexus`. On the lab's SCST target (/src/scst/scst/src/scst_pres.c), PERSISTENT RESERVE OUT REGISTER with SPEC_I_PT:
- A TransportID that is a bare iSCSI name (format 00b, `sg_persist -X iqn.foo`) is a WILDCARD: SCST registers only sessions already logged in under that name (scst_pr_register_with_spec_i_pt :1412-1448). For a name no host uses nothing is registered and the command still returns GOOD (lapq_prg1).
- A PORT TransportID (format 01b, `-X 'iqn.foo,i,0x4d5847440001'`) goes through scst_pr_add_registrant (:1449-1466) and registers an initiator port with no session. lapq_prg2: that registrant alone then held a Write Exclusive - All Registrants reservation after the issuing nexus unregistered, and every real unregistered initiator's write failed with RESERVATION CONFLICT.
- SPEC_I_PT from an I_T nexus ALREADY registered is refused (:1787-1792, ILLEGAL REQUEST). Name a third-party port before your own REGISTER, never after.
- SPEC_I_PT also registers the issuing nexus under the same key.
- APTPL is one device-wide bit, set by whichever REGISTER came last (:1803-1805). A REGISTER without APTPL from anyone clears persistence for the whole LU.
- READ RESERVATION reports key 0 for an all-registrants (type 7) reservation (:2643), so code classifying the holder by key sees 0.
- PREEMPT AND ABORT with SARK=0 under an all-registrants reservation removes every other registration (:2277-2287).
Why: the MXFS sole-survivor gate preempts with sark=0, and tool/module code classifies reservations by holder key; any design adding a registrant nobody owns (a persistent guard) meets all of these. Probe: tests/pr_guard_specipt_probe.sh. Review: /mxfs/evidence/design_review_guard_reservation_1128.txt.

## Bracket timed operations with kmsg marks
From `trap-wall-phase-split-from-kmsg-needs-both-ends-marked`. pool_volume_check times `mount -t mxfs` on the node (MOUNT rc= us=); the node's kmsg carries the module's lines. Splitting that wall into phases by assuming where the mount ENDED (e.g. at "Ending clean mount") and subtracting the wall put "~24 s before the module's first line" (a guest root-disk stall was the candidate) — wrong. With `/dev/kmsg` marks around mount(8) the module started 0.1 s after MOUNT-START; the missing time was AFTER "Ending clean mount": the per-AG reservation pass (8.5 s) and a 17 s silent stretch (the 64-slot registration outcome scan) before "DLM lock caching enabled".
Rule: never attribute a phase to the gap between a measured wall and one log marker. Bracket the op with kernel-log marks at both ends (tests/pool_volume_check.sh now writes `mxfs-volcheck: MOUNT-START` / `MOUNT-END rc=`), then attribute every gap between consecutive lines. A silent stretch of N seconds at storm latency (~0.15-0.3 s/read) is often a serial per-slot or per-AG read loop that logs nothing.
Provenance: D-2TCP-REMOUNT-ROOT-INODE-EIO-AT-25S-DEADLINE, lapq_vf2 vf2_s1 vs lapq_rmv2 rmv2_s1.

## Host-local tool checks on /mxfs (sda) confound storm laps
From `trap-host-local-tool-checks-on-mxfs-sda-confound-storm-laps`. `tests/resize_offline_check.sh` makes loop images under `/mxfs` (header: "a fresh mktemp -d under /mxfs"), which is clyde's sda, the disk a host-load storm lap (`tests/with_host_load.sh HOSTLOAD_SHAPE=...:write:...`, e.g. lapq_ctx3) saturates. Measured 2026-11-28 (session 14) with lapq_ctx3 storm laps running (load average ~60):
- 512-byte cases ~6 s each, 4096-byte EXCL cases ~150 s each, run overran 360 s;
- a second run printed NOTHING in 360 s;
- both runs added I/O to the storm lap's measured disk, a confound.
`tests/offline_writers_check.sh` (OWC_WORKDIR, default /var/tmp) and `tests/chk_quarantine_repair_unit.sh` (/dev/shm image, /var/tmp archive) stay off sda, but CPU contention at load 30-60 still slows them ~1.6x (the quarantine unit overran its 660 s bound whole; its stages run apart passed).
Do instead: before a host-local tool check, look for a running storm lap (queue logs' `host_load_lock=self` on the current lap, or `tests/lib/host_load_lock.sh` holders). Run sda-backed checks only when no loader holds the host-load lock, or point their image dir off sda. A check killed by `timeout` (SIGTERM) skips its EXIT trap: list `losetup -a` for its work dir afterwards. A detach of a loop still held by a child doing I/O on the loaded disk stays pending; leave it rather than forcing it.

## Unlinked-bucket lap design
From `trap-unlinked-bucket-lap-first-file-hashes-to-slot-one-bucket` (found grading lapq_ssrl1 / lapq_sshl1):
1. agino % 64 of the first files in a fresh directory is predictable. Inode chunks are 64-inode aligned; a directory created on a fresh chunk is index 0 and its first file index 1, so `agino % 64 == 1`. Every clustered unlink insert goes to the inserter's SLOT bucket (D-0525), and the node in slot 1 uses bucket 1. A lap expecting "the single-node walk of bucket agino%64 misses the peer's slot bucket" is UNEXPOSED when the first file touched is index 1 and the peer holds slot 1: the walk finds it and loads the whole bucket in core, so no later open reloads (ssrl1 c2: walk_buckets=1 b_bucket=1, skipped=1, no harm). Touch the last-made file first (e.g. `tac` the handle list), and always print the walked bucket next to the peer's slot bucket.
2. A file created alone in a fresh inode chunk takes the chunk with it when freed (noikeep). A lap that frees F then creates files waiting for F's number to come back never sees it (sshl1 c1: F=2097280, 300 creates, VACUOUS number-not-reused). Create a keeper in the same directory before F so the chunk stays allocated.
Both produce a VACUOUS or falsely "no harm" control that reads like evidence the single-node step is harmless.

## Never wait on the node's own authority in the fence path
From `trap-fence-path-runs-on-heartbeat-monitor-never-wait-on-own-authority`. The heartbeat monitor thread (dlm/disklock.c disklock_hb_fn) calls `ctx->vergate_cb` inline: `v5_vergate_cb` -> `v5_pr_fence_dead_node_rc` -> `v5_fencer_closed` (dlm/v5_mount.c). Any wait in that path on this node's OWN authority (e.g. `mxfs_authority_wait` until readmitted) parks the monitor. Its progress stamp stops; the beat anchors renewal at that stale stamp, so the deadline it buys is already past (P290-AUTH-SUSPENDED-BEAT, no readmission), and past the bound it stops beating. Under dl_auth_deep_suspend with no cap nothing ever closes it: permanent SUSPENDED, every op parked at the gate.
Rule: in fence/death code refuse (return "not proved", let the fence retry re-drive) instead of waiting on local authority. Found by fresh-context review in session 10 of the 2026-11-28 run (H1); the first fix version had the wait. Before adding any blocking call in dlm/ death/fence paths, trace callers back to disklock_hb_fn and the PR worker; both must keep ticking for the authority to renew.
