---
name: compiled-owner-directives-lab-storage-guests-trees-and-harness-traps
description: Assorted owner directives and rig/harness traps: QNAP LUN, PVE iso, osimager guests, stale dist, no tree copies, vacuous laps, probe math, PVE templa…
metadata:
  type: feedback
tags: [compiled, owner-directive, qnap, proxmox, osimager, release, harness, rig, measurement-integrity, ssh]
---

Assorted group (no single topic): owner directives and traps about the lab's storage, guests, release tree and harness behavior, plus rig lap/probe measurement-integrity traps (folded from `compiled-rig-harness-window-widening-and-measurement-integrity-traps`).

## QNAP NAS (192.168.1.8)
`trap-qnap-qcli-lun-create-right-after-service-enable-fails-no-fbdisk`
- QNAP-DR at 192.168.1.8 (TS-231P, ARM, QTS; one static volume "Storage" holding the owner's `data` (~8 TB) and `src` shares). Admin ssh is key-based; `qcli` needs `qcli -l user=admin pw=... saveauthsid=yes` once (password NOT in the lab secrets store; the owner supplies it).
- Failure (2026-10-27): with iSCSI service off, a session ran `qcli_iscsi -F ServiceEnable=yes ISNSEnable=no` and 3 s later `qcli_iscsi -c Name=cmpbench Capacity=64 LUNType=File volumeID=1 Allocation=Instant WCEnable=yes FUAEnable=yes`. /var/log/iscsi_util.log: `iSCSI_Add_LUN: can't get a free fbdisk device!`; image under /share/CACHEDEV1_DATA/.@iscsi.img/ removed, LUN stayed in config with status FAIL, LUN ACLs failed (`Unable to add iSCSI Initiator Mapped LUN`), initiator logged in to a target with no disk. fbdisk module loaded and /sys/block/fbdisk0..7 existed but no /dev/fbdisk* nodes. The owner reported that creating it manually needed no restart of anything — the web UI path works.
- Apply: do not create QNAP LUNs/targets through qcli after enabling the service from qcli; ask the owner to create them in the web UI, then work from the initiator side. Never touch volume/pool/share commands (owner's data is on the same volume). Diagnose from /var/log/iscsi_lib.log and /var/log/iscsi_util.log, not qcli's "ok!" lines (they printed success while the LUN failed).
- Clean undo that worked: `qcli_iscsi -r lunID=N`; `qcli_iscsi -R targetID=N`; `qcli_iscsi -F ServiceEnable=no`; on the initiator `iscsiadm -m node -T <iqn> -o delete` and `-m discoverydb ... -o delete`.

## PVE iso storage
`feedback-pve-iso-storage-is-clydes-iso-export-on-every-node`
- Owner directive 2026-10-27: "/mnt/pve/iso should be an export from CLYDE ... and CLYDE will mount whichever qnap data it needs ... if we do a build on ANY pve node when it downloads the image it downloads it to /iso on CLYDE. so when you run --local ... OR --latest the image will always be there - they MUST be the same directories/mounts".
- What went wrong: pve1/pve2 `iso` storage mounted 192.168.1.8:/data/media/cdimages/os straight from the QNAP. Proxmox keeps ISOs under `<storage path>/template/iso/`, so an osimager proxmox build on pve1 put ubuntu-24.04.5 in /iso/template/iso/ on clyde; osimager checks only clyde's `/iso/<name>` (iso_path), saw nothing, asked Proxmox to download; the next build on pve2 failed "refusing to override existing file".
- Apply: clyde's `/iso` -> /data/media/cdimages/os (clyde's /data is NFS from the QNAP). Every PVE node (pve1/pve2, nested PVE VMs) gets the library ONLY via its Proxmox `iso` storage: nfs from clyde, export /srv/pve-iso, whose `template/iso` is a bind of /data/media/cdimages/os on clyde (parent exported ro with crossmnt, child rw with `mp`, so a download never lands on clyde's root disk).
- NO `/iso` on a PVE host in any form: not a symlink into /mnt/pve/iso, not a second NFS mount ("a hack"); a session made each on 2026-10-27 and had to undo them. Never point a PVE node's iso storage at the QNAP directly.

## Test guests are osimager-built
`feedback-test-guests-are-osimager-built-never-cloud-images`
- Owner directive 2026-10-27, planning the Proxmox guest benchmark on pve1/pve2: "you will _never_ _ever_ use a cloud image ... you will use vms built by osimager". Existing Proxmox tests that clone from a cloud-image guest must be fixed.
- Prompt: a session proposed the Debian 12 genericcloud image because `scripts/pve_cloud_guest.sh` builds VM 9000 `mxfs-guest-src` from it (cloud-init sets root ssh and guest agent). `tests/pve_live_migrate.sh`, `tests/pve_ha_failover.sh`, `tests/pve_storage_ops.sh` clone or size that source VM.
- Apply: every guest on a Proxmox host and every lab VM comes from an osimager spec (`lab/vms.md`, `lab/README.md`), like the testN fleet. Never propose a vendor cloud image, downloaded qcow2 or container. `scripts/pve_cloud_guest.sh` and its dependent tests are a defect to fix, not a pattern. `lab/vms.md` already says nothing is tested "in a container or on a downloaded image: neither is the platform a user runs".

## Stale dist/<V> trap
`trap-dist-version-dir-can-hold-packages-built-from-an-older-tree`
- `dist/<version>/` keeps whatever `scripts/release.sh` last built for that VERSION; a version stays open for days, so the tree moves on under the same number. `tests/full_verify.sh` (step 3) treated any `dist/<V>` matching its `SHA256SUMS` as a finished build and ran every platform's packaged round and hung-node test on it; `release.sh --publish` publishes an existing `dist/<V>` without rebuilding.
- Bit 2026-10-25: 0.90.134 release verification on build 08FE0DAEF9EA4D9779FDE16 installed a `dist/0.90.134` built 2026-10-21: DKMS source had `MXFS_DISKLOCK_SCSI_DEAD_THRESHOLD 17` vs the tree's 6, 45 module sources different. All 16 platform rounds "passed" on old code (death at threshold=17, +39-71 s) while rig boards ran threshold=6. Found only because hung-node `threshold=17` disagreed with the rig's.
- Apply: before trusting any packaged-install result or publishing, run `tools/dist_tree_check.sh <V>` (compares the .deb's `/usr/src/mxfs-<V>` with the tree both ways; rc 0 = this tree's source). full_verify now stops on a stale dist, stamps each platform log `=== dist <V> sha256sums=<hash> ===`, and `tools/release_status.py` marks platform rows Not ready unless the stamp matches a dist passing the check. A stale dist must be moved aside by hand, then the packages step rerun. A packaged module's srcversion never equals the tree's (DKMS builds per kernel), so compare source. Record: D-FULL-VERIFY-REUSES-A-DIST-BUILT-FROM-ANOTHER-TREE-FOR-THE-PLATFORM-ROUNDS.

## Parallel creators and the carve signal
`trap-parallel-creators-do-not-raise-a-node-create-rate-and-blur-the-carve-signal`
- Trap: a slow harness create loop (alloc_witness fill, ~3-4.4 ms per `: >` create, bash builtin) cannot be sped up by several creators in separate directories; one node's creates are serialised inside the filesystem.
- Measured 2026-10-25, build 08FE0DAEF9EA4D9779FDE16 (session 6 of run 5a5c7546): 2/net/mesh/direct4k: 9 creators 1754 creates in 5.22 s = 336/s; 1 creator 19712 in 60 s = 328/s. 2/net/mesh/drbd: 9 creators 4674 in 52 s = 90/s; 1 creator 6208 in 60 s = 103/s.
- Worse effect: with concurrent creators a carve (new inode chunk) no longer proves the free-inode reserve is gone. xfs_dialloc's first AG pass trylocks the AGI; a sibling holding it makes the allocator carve elsewhere while free inodes remain. On the DRBD run rank 2's fill carved once, then its 1440 phase-1 creates found free inodes and made zero carves; own_ag/overlap/breadth floors failed.
- Apply: never parallelise a create-driven harness phase to beat a time bound; measure the node's create rate first. A phase needing "reserve exhausted" is judged by a single creator's carve, or carves keeping pace with creates over a window, never the first carve under concurrency. A row that cannot drain an aged partition in budget is a filesystem create-rate question, not a harness speed-up.

## Never copy the source tree
`feedback-never-copy-the-source-tree-releases-come-from-the-one-tree`
- Owner 2026-10-24, SECOND correction (first is part 1 of `compiled-no-sibling-copies-of-the-mxfs-tree`): Owner directive: delete the copies and never make a copy of the source again; that is not how releases are done.
- `~/src` held 13 copies (mxfs-a14/-a15/-a17/-b/-c/-d0349/-dev/-e/-f/-g/-ledger/-v130, mxfs_alt, ~27 GB) and two dangling `mxfs-wt-*` symlinks. a14/a15/a17 were named for release-candidate attempts: sessions staged the next attempt in a copy because the RUNNING candidate's freeze made any tree change invalidate it. `tools/sibling_sync.sh` (2026-10-17) existed only to sync copies.
- First correction was a memory note only; copies never cleaned up or raised, so the owner found them again.
- Measured before deletion: every file differing from main was OLDER than main's (exception: d0349's `dlm/tauth_ledger.h`, a 10-17 experiment). Nothing in main referenced them except comments.
- `~/src/mxfs-evidence` is NOT a copy: bind mount of `/mxfs/evidence` (`/etc/fstab` line 19; same dev:inode) so nodes can write evidence through the `/src` NFS export. Say so up front.
- Apply: never create a copy, clone, worktree, rsync or sibling of the tree — not for a freeze, control build, A/B arm, old-version rebuild or "staging area". Release from the one tree; if a freeze blocks a change, abandon the attempt or wait, else ask the owner. A pre-fix control is a switch in the one tree (module parameter / env knob). When the owner corrects something physical, fix the physical state or raise it in the same session; a memory note alone does not.

# Rig lap and probe measurement-integrity traps

Folded from `compiled-rig-harness-window-widening-and-measurement-integrity-traps` (nine notes sharing one theme: a lap, probe or derivation that printed PASS/FAIL or a root cause without measuring what it claimed; plus bounded-wait technique and rig-host hygiene; it itself folded `compiled-pve-rig-traps-san-disk-up-template-loss-and-backgrounded-ssh-arm-chains`, two Proxmox-rig harness traps seen 2026-10-14 on pve9-5/6/7).

## Opening a race window: the knob must widen only the window under test

- `trap-a-test-delay-in-a-serial-service-thread-keeps-the-other-side-out-of-the-window-it-was-meant-to-widen`: a 300 ms `peer_recv_start_delay_ms` in `start_recv_thread` was applied to BOTH the outbound connect path and the accept thread. There is one accept thread per mount serving every peer, so the delay made it answer nobody else; inbound setups queued in the listen backlog and arrived after every outbound window had closed. The control lap lost no thread yet printed `PASS overlaps=2`, because the accept thread waking from its own delay and accepting the next queued connection from the same peer satisfies "replaced within 50 ms of store" (`by=accept age_ms=304`).
  - Put a widening delay only in the path whose window is widened, never in a serial service thread the other side must pass through.
  - Instrument lines name both parties (`by=` and `inst_by=`) so the harness requires a cross-direction event instead of inferring one from timing.
  - Write the "exercised" test from the prediction's own wording (the queue said `thread_pid=0`; a looser test let a vacuous lap pass).
  - A control lap that reproduces nothing is not evidence against the hypothesis until its precondition line is read; here the fix arm's `P-PEER-REPLACED by=connect-install state=0` named the real path, no timing window needed.
- `trap-the-iflush-pause-knob-misses-cluster-passengers-and-holds-xfsailds-whole-delayed-write-list`: `dbg_iflush_pause_ino` is keyed on the pushed inode, not the cluster. If the parent shares the child's inode cluster and is pushed first, the child rides as a passenger unpaused (pause_n=0 every round); fix is padding the parent with 64 files so the child lands in another cluster. Second, the sleep sits inside the AIL push loop, so buffers already queued are submitted only after it returns, and a release drain waiting on its own flush waits out the pause, landing parent and child together (pause_n=1, drain_ms=2537, window never opened). Fix: pin the child with `dbg_ail_pin_ino` for one `ail_push` kick, unpin, arm the pause, kick again. The pin is also honoured inside `xfs_iflush_cluster`, which the release drain calls, so a pin left armed across the peer's coordination makes a fix look broken.
- Common lesson: two vacuous laps preceded each working one. Read the knob's own counter (`pause_n`, `overlaps`) before trusting a lap's verdict.

## Scoring: assert the violation, not its ingredients

- `trap-co-occurrence-of-two-probes-is-not-a-race-waking-is-not-acting`: `takeovers >= 1 && P236-FENCE-INTENT-RESUME >= 1` reported "two actors under one attempt" and was wrong three ways: RETIRE_PENDING was never published (an earlier assertion in the lap had already failed saying so), the resumed worker issued nothing (`KEY_ABSENT_UNPROVEN(6) proves_excl=0`), and the in-node guard had refused it five times (`P304-FENCE-PROVE-BUSY`).
  - Count the violation (the old prover proving exclusion under the old term after a takeover raised it), not co-occurring events; the term is the cross-node guard.
  - A FAIL message must not narrate a mechanism the lap did not establish.
  - When an earlier assertion has failed, dependent later assertions are unscoreable; exit VACUOUS rather than report downstream FAILs about a state never reached.
  - A bound shorter than the injection it must outlast measures the injection: a 90 s unmount bound against a 300 s test hold failed by construction. Derive it as `HOLD_MS/1000 + slack`. When a lap refutes its own hypothesis (the unmount blocking was correct serialisation against the node's own outstanding attempt), assert the safe property directly instead of deleting the test.

## Reading probes and the ring

- `trap-check-cumulative-vs-last-value-before-dividing-probe-fields`: two wrong root causes from real data. (1) A subtracted residue (35.1 ms wall minus 9.3 ms sleep, over 2.7 attempts = 9.42 ms) was named "slot I/O service time"; it held everything else in the loop, including un-instrumented `find_slot` and `caw_inode_backoff`. Name a residue "unaccounted" and look for a direct probe; absence of one is the finding. (2) `read_ms` is assigned (`=`) per poll, `reads` is cumulative; dividing them is meaningless. `slept_ms` printed `last_sleep_ms` while cumulative `sleep_tot_ms` existed unprinted. A claim of "~242 ms per acquire wait unaccounted" had to be retracted for mixing cumulative `el_ms` with last-value fields. Before dividing: grep each field's assignment (`+=` vs `=`), confirm numerator and denominator count the same episodes, check whether a direct probe already ships, and print a residue as a residue. `tools/caw_unlock_audit.py` encodes this.
- `trap-a-mount-time-info-line-rotates-out-of-the-guest-ring-before-a-windowed-lap-reads-it-so-expose-the-fact-as-a-module-parameter`: a once-per-mount INFO line (`P290-AUTH-WITHDRAW-THREAD`) had rotated out of the victim's ring 150 s later (thousands of capped probe lines per mount, P74-GRANT alone capped at 8000 per boot); a whole-ring `dmesg | grep -c` read 0 and the lap FAILed on that alone. Thread comm cannot substitute (all PAL threads are `mxfs-worker`), and a post-prep capture races ring churn. Expose the fact as a read-only module parameter maintained by the code (`auth_withdraw_threads`, read from `/sys/module/mxfs/parameters/`), falling back to the ring only for a module lacking it and saying so in the assertion text. Companion to `technique-ask-the-built-module-which-probes-exist-before-trusting-any-harness-that-counts-one`.

## Measuring a target you do not own

- `technique-measure-a-targets-task-retirement-from-the-initiators-when-you-do-not-own-the-target`: for a closed-source appliance, `tests/pr_retirement_probe.sh` has the victim run N O_DIRECT threads writing a rising 64-bit counter into N blocks, the survivor read the window O_DIRECT in a tight loop emitting a row on every change, and the victim power-cut (`virsh destroy`), never shut down. Counters stopping is the victim's death in the observer's own data, so no cross-host clock is needed; any change after a quiescent gap is a late landing from the dead nexus.
  - O_DIRECT needs a block-aligned buffer, not just offset: use `mmap.mmap(-1, n)` with `os.preadv`/`os.pwritev`, since pymalloc memory gives EINVAL that reads as "write refused".
  - Rate-limit change rows to one per 50 ms (never hides the post-gap row).
  - Quiescence at the end of observation counts: the gap runs to `READER_DONE wall=`.
  - A positive control is mandatory (survivor saw the window advance while the victim lived). State the resolution.
  - A clean result is a qualified contract for that target, firmware, backend and topology; declare it in `data/rigs.json` with evidence, read it fail-closed, and re-measure on change.

## Bounding a wait for a caller that holds no lease

- `technique-bound-a-slotless-callers-wait-with-the-window-that-lets-a-peer-take-its-role`: the slotless bootstrap-owner barrier hang (diagnosed in `trap-a-barrier-whose-two-exits-are-both-slot-derived-hangs-forever-for-the-one-caller-that-has-no-slot`) was cured by swapping the source of both exits (beat: disklock heartbeat to bootstrap record write timestamp; authority-closed: lease deadline to abandon window since our last landed record write, or term already taken over), not by a timeout or letting the waiter satisfy its own wait (0.89.34 self-beat was reverted in 0.89.36 for deleting the property under measurement). Ask what window lets someone else take the caller's role and bound the wait with that. Stamp issue time, not completion time. Verified: `P307-LURESET-BARRIER ... arm=bootstrap-term beat_landed=1 wait_ms=1021`, with `deadline_ms=0 incarnation=0` showing the authority object never armed. A pinned module (rmmod refcnt=2) plus `/proc/<pid>/comm` and `/stack` proved the heartbeat thread alive before any fix was written. `MXFS_AUTH_NOT_ADMITTED` reports authority HELD by design, so any "has my authority closed?" gate answers no forever for a caller that never lands a beat; check that when an authority-gate wait does not terminate.

## Rig host: timer loss and evidence loss

- `trap-vsphere-guest-jiffies-jump-then-freeze-stalls-every-mxfs-sleeper-at-once`: guests on an oversubscribed host lose kernel timers (nested vSphere: jiffies +516,630 in 1.4 s then frozen; plain KVM rig guests with clyde at loadavg 300-400: soft lockups 39-194 s, RCU "timer wakeup didn't happen"). Every MXFS thread sits in S state in a timed sleep at once while userspace may run; the result looks like MXFS failure (lone node's lease expiry and self-fence, a peer declared dead hundreds of seconds late, survivor EIO that is its own correct self-fence). Three critical/high records were filed and later removed. Before diagnosing "every thread stopped" or "rig VM unreachable", check clyde `/proc/loadavg`, the guest serial log (`sudo -n tail /var/log/libvirt/qemu/<vm>-serial.log`), and compare `jiffies:` in `/proc/timer_list` minus INITIAL_JIFFIES (4294667296, HZ=1000) with `/proc/uptime` in ms (`tests/vsphere_lone_mount_stall.sh` samples this). Do not add load: never two full kernel builds in parallel; a `docker exec` build whose client dies keeps compiling.
- `trap-long-rig-run-evidence-in-scratchpad-is-lost-to-a-host-reboot`: a 6-lap board with `D385_OUT` in the session scratchpad was lost with a clean host reboot ~15 min in; the rig needed a ~7 min rebuild and the whole board rerun. Anything a later session must read (lap logs, dmesg harvests, probe sweeps) goes under `tests/evidence/<topic>/` (NFS) at launch, not copied afterwards; same for `AGIFC_OUT`, `TMPC_OUT`, `FTR_OUT`. Also: a self-numbered session label can disagree with the loop's resume numbering, so label evidence unambiguously.

## Proxmox rig: `pve_mxfs_san_disk.sh up` reformats the LUN and destroys the clone template

Seen 2026-10-14 on pve9-5/6/7.

- `trap-pve-san-disk-up-reformats-lun-and-destroys-the-template-guest-the-vm-tests-clone`: `scripts/pve_mxfs_san_disk.sh up` wipes and re-runs `mkfs.mxfs` on the SAN LUN (pve9-5/6/7, /mnt/mxfssan). The cloud-image source guest VM 9000 (`scripts/pve_cloud_guest.sh`) keeps its config on the hosts, but its disk `mxfssan:9000/vm-9000-disk-0.raw` lived on that LUN, so after any `up` the template is a config with no disk.
  - Observed: a session ran `up` for a reproducer (~04:30Z 2026-10-14); the next full Proxmox suite failed `tests/pve_live_migrate.sh` at its first step, 2 s in: `clone failed: volume 'mxfssan:9000/vm-9000-disk-0.raw' does not exist`. It reads like a lost file on MXFS; it is not. `ls /mnt/mxfssan/images` shows an empty directory dated at the reformat.
  - Rule: use `join` (never formats) to re-mount. After any `up`, rebuild the template with `PVE_HOSTS="..." scripts/pve_cloud_guest.sh` (destroy the stale 9000 config first) before the live-migrate / HA rows. (Note the osimager-only directive above: this cloud-image template is itself a defect to fix.)

## Proxmox rig: `a && b && nohup x &` over ssh backgrounds the whole chain and skews two-host start

- `trap-backgrounded-and-list-holds-ssh-arm-open-and-skews-two-host-start`: in a remote arm command like
  `on host "decode > f && decode > g && for ...; do nohup setsid loop & done && nohup setsid sampler >/dev/null 2>&1 </dev/null & echo ARMED" 30`
  the trailing `&` applies to the WHOLE `&&` chain. The chain runs in a background subshell that inherits ssh's stdout, and the last command (the sampler) runs in that subshell's FOREGROUND, so the subshell (and ssh's channel) lives as long as the sampler. `ARMED` still prints, so `grep -q ARMED` succeeds, but the `on` call returns only when its `timeout 30` kills it.
  - Effect: tests/pve_churn_fairness.sh arms p0 then p1 with ARM_S=20, so p0's arm returned at T+10 and p1's loops began ~T+11 (measured +10.88 s, pve9-5/6). p0 ran solo for 11 s (one 3.6 s tenure of 1244 creates) and the harness reported "participant 1 starved" at 0.40-0.46 for weeks; the D-DRBD-PAIR-SHARED-DIR-CHURN-STARVES-PARTICIPANT-1 record was built on it. Fixed arming: 0.98.
  - Fix: background each launch on its own inside braces: `a && b && { for ...; do nohup ... & done; nohup ... & } && echo ARMED`. The same shape was in tests/pve_tree_walk.sh and tests/pve_pair_concurrency.sh.
  - Detect: have every timed loop write its actual start time (`echo START $EPOCHREALTIME`) and log each host's arm completion relative to T. A two-host comparison whose starts differ by >1 s measured the start, not the sharing. A per-host sum of op latencies short of the window (29 s of 40) is the same tell from old evidence.
