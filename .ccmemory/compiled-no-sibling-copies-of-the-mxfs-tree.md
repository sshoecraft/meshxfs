---
name: compiled-no-sibling-copies-of-the-mxfs-tree
description: Owner rule: no mxfs sibling trees; assorted rig/crash/fence traps (root-0600 files, stale SG_IO helpers, 870 LUNs) plus DLM repro/counter traps (CAW…
metadata:
  type: feedback
tags: [compiled, feedback, owner-correction, sibling-tree, rig, fencing, crash-forensics, trap, dlm, caw, tcp, assorted]
---

Opening: ASSORTED article, parts share no single topic. Part 1 is the owner's correction against copying the mxfs tree (source `feedback-no-sibling-copies-of-the-mxfs-tree`), merged with an assorted article of rig/crash traps (`compiled-sibling-prep-mkfs-and-register-word-decoding`; parts D-G and I): rig or crash evidence looks valid while bound to the wrong tree, binary, disk, capture path or writer. Part J (absorbed from [[compiled-dlm-repro-and-counter-interpretation-traps-caw-tcp]]) is three DLM traps where a counter, mode or record that looks like the evidence is a different thing.

# 1. No sibling copies of the mxfs tree

## What happened
Sessions worked around the release-candidate freeze (a RUNNING candidate freezes source, tests, tools, scripts in ~/src/mxfs) by copying the whole tree to siblings and staging changes there "to merge before the next freeze": mxfs-a14, -a15, -a17 (all 0.90.134), plus older ones (mxfs-b, -c, -d0349, -dev, -e, -f, -g, -v130, -ledger, mxfs_alt), and moved evidence to ~/src/mxfs-evidence (171 GB). Two dangling symlinks pointed at deleted worktrees. Inventory taken 2026-10-24: 13 trees, ~27 GB, each with 19-759 source files differing from main, unmerged work scattered across them. `feedback-no-sibling-copies-of-the-mxfs-tree`

The owner saw `ls -ld ~/src/mxfs*` and objected strongly to the copies, asking what the session was doing. `feedback-no-sibling-copies-of-the-mxfs-tree`

## How to apply
- Never create a new copy, clone, worktree or sibling of the mxfs tree, for any reason (freeze workaround, pre-fix control build, old-version rebuild). `feedback-no-sibling-copies-of-the-mxfs-tree`
- Never stage new work in an existing sibling. `feedback-no-sibling-copies-of-the-mxfs-tree`
- Never delete a sibling without the owner's word: several hold unmerged changes. `feedback-no-sibling-copies-of-the-mxfs-tree`
- A pre-fix control is built from a switch in the one tree (a module parameter or env knob that turns the fix off), not from a second checkout. `feedback-no-sibling-copies-of-the-mxfs-tree`
- 2026-10-24: the owner found the copies a second time and had all 13 deleted; see feedback-never-copy-the-source-tree-releases-come-from-the-one-tree.

# D. Tree ownership and harness tooling

## Tree files are root-owned by design; mktemp writers make them 0600

Source: `trap-node-written-tree-files-are-root-0600-via-mktemp-mv`, via `compiled-tree-ownership-and-release-tooling-traps`.

**The layout (owner, 2026-10-21):**
- `/src` normally mounts from the QNAP, `192.168.1.4:/src`. Its export maps to root (`anon=root`), so every file in the tree there is root-owned.
- While clyde is away from the QNAP, the tree lives in `/home/steve/src` (copied there with root ownership kept). It is bind-mounted at `/src` (`/etc/fstab`) and exported to the rig with `no_root_squash`, so node writes still land root-owned.
- Once clyde is back onsite, `/src` mounts from `192.168.1.4:/src` again.
- The owner said leave it: do not change the export, do not chown the tree. Root-owned files in the tree are the normal state, not damage to repair.
- A session guessed at causes before the owner explained. Check `findmnt /src` and `/etc/exports` before guessing.

**Why 0600:** writers that do `mktemp` + write + `mv` into the tree (`tests/suite/fio_perf.sh` for the baseline and `bench.json`, `tests/tooling/fio_vs_xfs_baseline.sh` for `bench.json`). `mktemp` always creates 0600 whatever the umask, and `mv`/`cp` keep it. Root-owned plus 0600 is readable by root only. Ordinary writes come out 0644 and stay readable.

**How to apply:**
- Any harness writing into the tree with `mktemp`+`mv` must `chmod 0644` before the `mv`.
- Host tools must work on root-owned files they can read, and never assume they own the tree.
- `findmnt /src` must show the bind (`/dev/nvme0n1p2[/home/steve/src]`) until the move is done, and the QNAP mount after it. The old `192.168.1.8:/src` fstab line was commented out on 2026-10-21 so it cannot stack over the bind.

**Fixed so far:** `fio_perf.sh` chmods the baseline 0644; seven yardsticks and `bench.json` were made 0644. Still open: the two `bench.json` writers (`fio_perf.sh:196`, `fio_vs_xfs_baseline.sh:101`).

## Self-test harnesses need a label and their caller's bound

Source: `trap-self-test-harnesses-need-a-label-and-their-caller-bound`, via `compiled-tree-ownership-and-release-tooling-traps`.

**Facts, from the scripts' own headers:** all three start `LABEL=${1:?label}`, so called with no arguments they exit at once.
- `tests/chk_oracle_calibration.sh <label>`: host-local (loop device, no rig). Header derives ~50 s, **caller bound 150 s**.
- `tests/rig_lib_contract.sh <label> [node=test1]`: needs test1 up with a mounted 2-node cluster (it unmounts the peer behind a live node). Header derives ~150 s, **bound 300 s**. Exit 0 PASS, 1 FAIL, 2 INFRA.
- `tests/capture_fault_gate.sh <label> [--healthy|--healthy-only] [--only h]`: 60 manifest entries (`tests/capture_gate.manifest`), each harness run with `MXFS_FAULT_RSX_NTH=1`; it bounds each lap itself from the manifest (fault laps sum to 17030 s worst case). Harnesses default to test1,test2 at 2/net/mesh/direct; 9 entries set NOPREP=1 and reuse the live mount, 45 prep it themselves. Verdict line `RESULT: PASS|FAIL label=<label> entries=...`.

**How to apply:** pass a label; wrap the first two in `timeout` with their header's bound (the "never wrap" rule is for run.sh, which bounds its own rows); power and form g2 (test1,test2) on the module under test before the contract and the gate; read the gate's verdict from its RESULT line, not only its rc.

## criteria ledger cache goes stale in a long-lived process

Source: `trap-criteria-ledger-cache-goes-stale-in-a-long-lived-process`, via `compiled-tree-ownership-and-release-tooling-traps`.

**The trap:** `tools/criteria.py` `read_ledger()` caches each board's run ledger per process (`ledger_cache`), and only `append_ledger()` in the SAME process invalidates it. A process that imports criteria/defects and then runs `./run.sh` laps as children reads the ledger as it was before the laps: a failed lap is missed and counts are stale.

**How to apply:** any new Python that imports `criteria` (or `defects`, which reads through it) and lives across subprocesses that record runs must clear `criteria.ledger_cache` after each child before reading verdicts. Short CLI invocations are unaffected.

# E. Stale single-file SG_IO helper binaries

Source: `trap-make-tools-does-not-rebuild-the-single-file-sg-io-helpers`. `tools/Makefile` TOOLS is `mkfs_mxfs chk_mxfs resize_mxfs mxfs_admin fua_verify`. The single-file SG_IO and forge helpers - `tools/caw_verify`, `tools/caw_slotdump`, `tools/recov_forge`, `tools/mxfs_mmapio`, `tests/caw/caw_align_probe`, `tests/fence_inflight/prprobe` - are built only by `scripts/platform_build.sh` (`gcc -O2 -Wall -I include -o "$h" "$h.c"`), never by `make tools` or `make modules`.

Found 2026-10-22 (0.90.134, 4K-native work): `caw_verify.c`, `caw_slotdump.c` and `recov_forge.c` were changed on 2026-10-21 to take LBAs in the device's own logical blocks, but the binaries in the tree dated from 2026-10-14 and still took 512-byte LBAs (`caw_verify` printed `<lba_512>` in its usage). The nodes run the tree's binaries over NFS, so a board row on a 4096-byte LUN handing `caw_verify` a device-block LBA would have written 8x too far in: into the journal or the mounted volume.

Apply:
- After editing any of those six `.c` files, rebuild them with platform_build.sh's command, or compare each binary's mtime with its source before a rig run (`stat -c %Y`).
- When a tool's behaviour seems not to match its source, run its usage text first: a stale binary shows the old text.

# F. Pool LUNs stay on the SATA 870; capture yardsticks there

Source: `feedback-pool-luns-stay-on-the-sata-870-capture-yardsticks-there`. The rig's pool LUN images (`~/disks` -> `/mxfs/disks`, `/mxfs` = `/dev/sda`, a SATA Samsung SSD 870, ~512 MiB/s) moved off the NVMe root on 2026-10-22 by the owner's direction. When a session recommended moving them back to the NVMe (990 EVO Plus) because native XFS on a pool LUN measured only 511 MiB/s sequential write, the owner answered: "LOL -NO-".

Apply:
- Never propose moving the pool LUNs (or the VMs, or evidence) back to the NVMe. The 870 is the rig's LUN backing.
- A native-XFS yardstick measured on a pool LUN is bounded by the 870's SATA link: `host_disk[sda ... MiBs_max=512]` in the capture's own sampler. 511 MiB/s seq write and 539 MiB/s seq read on the 4K-native LUN (2026-10-22) are the disk, not XFS.
- Yardsticks captured before the move (the 512-byte `.xfs_fio_baseline.disk-caw-*.scst-fio.json`, 2026-10-01/04, 1133/1291 MiB/s) were measured on the NVMe and are stale for every board run on the 870: `tools/xfs_baseline_refresh.sh` says to re-measure whenever the LUN backing changes. Re-capture them on the 870 before grading any board's `fio_perf_vs_xfs`.
- Capture only on a quiet host: a board run or a package build on the lab VMs (whose disks are also on `/mxfs`) loads the same 870 and biases the yardstick low.

# G. Fencing lessons

(Two fencing lessons, a loose fit here: one on evidence capture, one on fence design. Sources: `trap-ssh-kmsg-stream-loses-the-line-before-an-emergency-restart-use-clydes-netconsole` and `feedback-no-fence-design-may-store-hypervisor-credentials-on-cluster-nodes`, via `compiled-fence-test-capture-and-fence-credential-rules`.)

## Capture: ssh kmsg stream loses the line before emergency_restart()

- Observed in the fence=quorum split tests (vstest2): the module prints `P-QUORUM-LOST-RESET` and calls `emergency_restart()` in the same breath. One run's `tools/node_kmsg_stream.sh` capture (ssh `cat /dev/kmsg`) had the line, the next run's did not: the remote `cat` and sshd never get scheduled before the reset. A check reading only the stream reported FAIL on a reset that happened.
- How to apply: for any line a node prints right before resetting itself (self-fence, panic, quorum loss), load netconsole on the node (`modprobe netconsole netconsole=@/eth0,6666@192.168.120.1/`) - it transmits from inside printk.
- clyde already runs a listener (`tools/netconsole_listen.sh status`: socat on 6666, log `tests/evidence/netconsole.log`). It is the rig's: do not start/stop it from a test; record the log's byte size before and read only what is appended (`tail -c +N`). `tests/vsphere_shared_fence.sh` `split` does exactly this.

## Design: no fence may put hypervisor credentials on cluster nodes

- User rejected fence=vcenter outright. The 0.90.128 `fence=vcenter` design (docs/shared-disk-attachment.md, "Method: vcenter"; tools/mxfs_fence_vcenter.py) keeps `/etc/mxfs/vcenter.conf` + a 0600 `password_file=` on EVERY node, for an account that can power VMs off. User, 2026-10-13: "a clear text password to the entire vSphere environment with administrative access. You're insane." Scoping the vCenter role does not answer it; mode 0600 does not answer it.
- Why: any one compromised or misconfigured guest then holds the power to power off arbitrary VMs in the customer's vSphere. No storage admin will deploy a filesystem that requires that, and a session marked "working on vSphere" done on top of it.
- How to apply: a fence for a hypervisor-attached shared disk must not depend on credentials living inside the guests. Credential-free mechanisms to evaluate first: storage-side fencing reachable from the guest (in-guest iSCSI + SCSI PR), operator confirmation (`fence=manual`), guest self-fencing with the VMware virtual watchdog (vWDT, HW version 17+, `wdat_wdt`) plus a disk-based lease, SBD-style. Raise any design that needs a management-plane credential with the user BEFORE building it.

# I. Technique: decode a crash's "impossible" register words as data to name the writer

Source: `technique-decode-corrupt-register-words-as-data-to-name-the-writer` (found session 36, run 7e16fd1d).

- When a kernel crash shows "impossible" values (a non-canonical pointer in a register, a folio order of 189), the value is usually the BYTES OF WHATEVER OVERWROTE the structure, not a random flip. Decode it before calling the source unknown.
- How: take the 64-bit word, split it in memory order (little-endian on x86), and read it as fp16, bf16, two fp32, ASCII, and small ints. Structured data stands out.
- Worked case: `D-HOST-CLYDE-CRASH-XAS-SPLIT-ALLOC-FOLIO-ORDER-CORRUPT-0901A` (clyde host panic 2026-09-01) carried RSI `0xc1d8c166c1c7c1d1` and `0xc21dc0d8c0fcc209` for two months as "neither a valid kernel pointer, source unproven". Decoded, each is four fp16 values, all negative in a -2.4..-3.1 band (log-probability shaped tensor data). Eight halves with top byte 0xc0-0xc2 occur by chance ~1e-15. That was the direct evidence that disposed the record: ML tensor data over the `radix_tree_node` slab; mxfs never loads on the host.
- Why two unrelated processes hit it in the same millisecond: `xa_get_order` adds `xa_node->shift`, so a garbage `order` in `__filemap_add_folio` means the shared radix-tree node slab was overwritten.
- Why it matters: the record was mis-disposed once on another crash's evidence, then sat open as "unknown corrupter"; the answer was in the registers already transcribed.
- Transcribe register dumps verbatim when filing a host crash. The archived dmesg and pstore copies of that crash were later found deleted (empty `/var/lib/systemd/pstore/<id>/` dirs, no `.evidence/crash_*`), and the transcription was the only surviving copy.

# J. DLM repro and counter-interpretation traps (CAW vs TCP)

Absorbed from [[compiled-dlm-repro-and-counter-interpretation-traps-caw-tcp]]. Its own absorbed duplicates (same three traps, same facts): [[compiled-dlm-gen-counter-master-locality-and-stale-map-attribution-traps]], [[compiled-dlm-repro-and-counter-attribution-traps-caw-tcp]], [[compiled-dlm-repro-and-instrumentation-traps-grant-counters-master-locality-stale-free-attribution]], [[compiled-caw-tcp-dlm-repro-traps-grant-counters-master-locality-and-stale-map-attribution]].

## CAW: two "grant generation" queries return different counters
Source: [[trap-caw-grant-gen-and-grant-handoff-return-different-counters]]
- `mxfs_v5_dlm_inode_grant_gen()` -> `mxfs_dlm_caw_grant_seq32()`: the LOCAL grant-sequence counter (bumps on every grant_meta store, including memory-only shortcut grants).
- `mxfs_v5_dlm_inode_grant_handoff(..., &gen)` -> `mxfs_dlm_caw_grant_handoff()`: `gen` is the slot's `dir_epoch`, which moves only when a different node takes the write grant.
- On TCP both are the same `grant_gen`, so code proven on TCP compares them safely; on CAW a comparison never matches.
- Cost (found 2026-11-14, item fresh-dir-create-pace-32): `mxfs_ilock_tenure_change_check`'s `dir_gg_refresh` compared `hgg` (dir_epoch) with `i_dlm_cached_grant_gen`, which the slow-path grant and every reload's `mxfs_dir_base_stamp` write from `grant_gen` (seq). EVERY cached-EX `xfs_ilock` of a directory reloaded it and drain-evicted its blocks, and the reload re-stamped the seq, forever. 6156 reloads in one 32-node crash_consistency create phase (2 per create, one per parent lock in xfs_create), 1915 in dir_reuse; all found disk identical to in-core. Fixed behind `dir_gg_refresh_caw_epoch`.
- Apply: before comparing any two gen/epoch/token values from the DLM layer, trace each to its CAW and TCP implementation in `dlm/v5_mount.c` and confirm the same counter on BOTH transports. Signature of this bug: a refresh/adopt that fires on every op with an identical outcome (PW-ADOPT incore==disk); count adopt outcomes by the reload's stale src (`tests/cc_dirlock_report.py` does this) before assuming reloads do coherency work.

## Directed TCP lock-chain repro must pin which node masters the resource
Source: [[trap-directed-tcp-lock-repro-must-pin-which-node-masters-the-resource]]
- A directed reproducer of a TCP lock-manager wait chain must control WHICH node masters the inode's lock, or it can be vacuous by construction.
- Mastership is per ledger page (seeded hash + node view, dlm/dlm.c dlm_pick_master); a lap reusing the same inode number every round gets the same master every round, so all rounds share one outcome.
- Local master: an acquire answered with this node's own just-released tenure keeps the SAME grant generation, so the release's gen-aware unlock still retires it (P-ACQ-RELMARK-WAIT outcome=released). Remote master: the re-affirm mints a NEW generation, the paused release is refused stale (P6G-STALE-RELEASE-SKIP) and the grant stays held; the peer waits on it.
- Seen on D-2TCP-SOAK-UNLINK-OF-A-SHARED-NAME-STALLED-31S: lapq_sssc7 had A mastering X in every round (A logged P64-MASTER-HANDOFF for X) and no wait ever bound; the natural stall (lapq_irs2) had the peer as master.
- Who masters: the node logging `P64-MASTER-HANDOFF ino=X` (ratelimited, so not a gate); in-kernel `mxfs_v5_dlm_inode_master_self()`; test-only readback `dbg_ialloc_want_master_self` after a consumed `dbg_ialloc_want_ino` steer (`tests/sus_strand_node.py mkreuse <master>`).
- A short test-only hold of a lock is what makes a peer's BAST pending at the drop; with no hold the drop finds asked=0, nothing is deferred onto the transaction, and the trans-free punt path never runs.

## i_dlm_stale on an inodegc free is not evidence of a stale-map free
Source: [[trap-stale-map-free-is-an-earlier-nl-stale-inodegc-free-not-the-record-before-the-skip]]
- A P3-SKIP-DBLFREE is printed on the VICTIM's legitimate free (python3, syscall context). The P3-EFREE-Q right before it is that victim's own queue record (EX, stale=0), so it says nothing about who freed the block first.
- An EARLIER inodegc kworker free of the same block at `dlm_mode=0 stale=1` is NOT a stale-map free. The 08:40Z 2026-11-10 entry on D-2CAW-SOAK-FREE-FROM-A-STALE-EXTENT-MAP-... read it so (cause "C3"); the platter falsified it at ~17:40Z:
  - Each such free follows `P-INACT-LOCAL-EPOCH ino=<same> gen=<same> ... disk_cc=N mem_cc=N ... verdict=ours guard=1 ccg=1`. xfs_inactive's local-epoch guard (xfs/xfs_inode.c ~8144-8225) read the whole dinode first; the platter held the same life with no newer changecount, so the map was current.
  - i_dlm_stale with stale_src=5 (bast_process_rel) is set on EVERY grant release; it over-approximates. P-FREE-OWNER-SUSPECT why=0x2 and P-INACT-STALEMAP fire on ~every TCP local-unlink inactivation (350-550/node/lap) with 0 damage.
  - i_dlm_mode reads NL there because xfs_inactive takes a RAW EX (mxfs_v5_dlm_inode_lock), not the cached grant. Mode is telemetry.
- Attribute a skip: grep the earlier frees of that agno/agbno on both nodes; for each, look up its ino+gen's P-INACT-LOCAL-EPOCH verdict. Only 'peer-changed'/'reused'/'peer-freed' or a missing verdict leaves it a candidate. A why=0x10 (MXFS_IF_RECYCLE_KEPT, poisoned shell recycled without re-read) suspect free is the H-LC1 signature.
- Each node's kmsg line numbers order only that node's events; a match on the peer is unordered. P3-EFREE-Q covers AG 0 only and stops at 20000 per module life; P-INACT-LOCAL-EPOCH stops at 500 prints, so a missing match may be a capture gap.
