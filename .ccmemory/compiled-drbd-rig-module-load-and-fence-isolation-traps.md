---
name: compiled-drbd-rig-module-load-and-fence-isolation-traps
description: Assorted rig/harness/bench traps: DRBD module-load drops, fence cut, snapshot revert, vzdump, vmallocinfo, SCST flush, EXIT trap, lap queues, fsck WA…
metadata:
  type: feedback
tags: [compiled, drbd, trap, fencing, module-load, rig, bench, libvirt, snapshot, dhcp, pve, vzdump, vmallocinfo, scst, fua, vacuous-check, harness, bash-trap, lap-queue, fsck, run.sh]
---

Assorted group (no shared topic; the clusterer could not fit these to a narrower one): DRBD-on-rig traps found at 0.90.122, five clyde lab/bench traps from `compiled-lab-bench-traps-snapshot-revert-vzdump-vmallocinfo-scst-flush`, and harness/rig launch traps from `compiled-harness-and-rig-launch-traps-exit-trap-queue-reparenting-fsck-verdict-and-prep`. Common thread: a step, ack, check or verdict reports success while the thing it appears to prove is absent, stale or restored, and DRBD link loss on one resource or CPU is far more destructive under MXFS's built-in authority than it looks.

# Part 1 - DRBD rig (0.90.122)

## Module load freezes a CPU and drops DRBD links
Source: `trap-loading-mxfs-ko-freezes-a-cpu-and-drops-drbd-links-pinned-to-it`

- On the 2-vCPU rig guests, loading mxfs.ko holds the CPU it runs on ~0.9 s inside the kernel's load_module (code patching of ~48k call sites), before MXFS init (6 ms). Stripping debug info (88 MB -> 11 MB) changes nothing; stock xfs.ko holds ~0.27 s.
- DRBD 8.4 pins each resource's threads to one CPU (`Cpus_allowed_list` of drbd_r_/drbd_w_) and drops a link whose PingAck is 0.5 s late. A load with links up drops every link pinned to that CPU: on six resources, alternate sets {mxfs,mxfs3,mxfs5} / {mxfs2,mxfs4,mxfs6}. Under the built-in authority that fences a host.
- Rule: load the module BEFORE any DRBD link comes up. Packages: modules-load.d at boot. Rig: drbd_rig.sh load_mxfs_node, prep_node MXFS_KEEP_LOADED=1. Boot program: modprobe before drbdadm up.
- Instrument trap: an unpinned ping during the load reads clean (migrates to the free CPU). Pin one per CPU: `taskset -c N ping -D -i 0.05`. VM clocks differ by seconds after boot; stamp steps and pings on the same node's clock. tests/vm_stall_probe.sh does the node-local version and counts DRBD losses; it refuses with no link Connected (a "no loss" result there was once vacuous).
- Unexplained residual: loads without dyndbg=+p stalled as long but dropped no link in 20 loads; with dyndbg=+p 3 of 3 dropped. Load ordering fixes both.

## Built-in authority isolation is per host, exclusion is per resource
Source: `trap-drbd-built-in-authority-isolation-is-per-host-so-one-resource-exclusion-strands-the-others`

- drbd_rig multi-death-test, 6 resources on test1/test2: one resource (mxfs5) missed a PingAck, the other five stayed Connected. The winner's `mxfs_fence_mxfs5` nft table drops that resource's DRBD port AND 7600/tcp + 7601-7603/udp to the peer. Since 0.90.120 those ports are shared by all MXFS filesystems on the host, so every other filesystem lost lock traffic while its DRBD stayed Connected/Primary/Primary with no provable exclusion. Winner's next mount retried the root lock 19 s and shut down; loser's mount of the frozen resource sat in D state at drbd_submit_bio. Queue: D-DRBD-ONE-RESOURCE-EXCLUSION-CUTS-EVERY-RESOURCES-MXFS-TRAFFIC.
- Any change or test reasoning about one resource's fence must ask what the host-wide port cut does to unfenced resources. A real host death hides this (all links drop together); only a single-resource link loss exposes it.
- Link to the first trap: a CPU-pinned link drop from module load is exactly the single-resource-loss trigger.

## Harness trap
- A per-step check grepping the evidence file's last line (`tail -1`) passes a step whose ssh returned nothing, since the previous step's `MOUNT_RC=0` is still last. Judge each step on its own captured output and write `NO_RESULT` when empty.

# Part 2 - clyde lab/bench traps
Source article: `compiled-lab-bench-traps-snapshot-revert-vzdump-vmallocinfo-scst-flush` (five traps: a revert that undoes an install, a DNS name that stops resolving 3 h after a save, a 1 s "backup", an address check that cannot match, a flush that is acked and never done).

## Libvirt snapshot revert of bench/lab guests

### Restored guest keeps its expired DHCP leases, so its lab DNS name vanishes
Source: `trap-restored-libvirt-guest-keeps-expired-dhcp-leases-so-its-lab-dns-name-vanishes`

A guest started from a libvirt memory+disk snapshot (`virsh snapshot-revert --running`, as `bench/cmpbench/vmsnap.sh revert` does) holds the addresses and DHCP leases it had at the save and never asks the server for one.

- Why it bites on clyde: the lab bridge br0's DHCP/DNS is clyde's dnsmasq (`/etc/dnsmasq.d/lab.conf`: range .100-.200, **3 h leases**, `dhcp-authoritative`, domain `vm.localdomain`, no reservations for test VMs). dnsmasq answers DNS for a guest only while it holds that guest's lease. Guests send no DHCP release at shutdown, so a lease lives 3 h past the save, then the name is gone.
- Test VM names resolve nowhere else (no /etc/hosts entry), so `tools/mxfs_sshpass.sh` -> `tools/mxfs_lab.sh lab_addr` falls back to `virsh domifaddr --source lease|arp|agent`. The storage NICs (libvirt networks mxfs-san-a/b) had lost their leases too; the ARP source reads the host neighbour table, which in the seconds after a revert gave the lab address (stale entry), then the storage-network address only, then nothing while entries re-resolved. With nothing, lab_addr returns the bare name and ssh fails at once ("Could not resolve hostname").
- Observed 2026-11-01: 3 of 4 2-node reverts died `does not answer ssh after its revert` 22 s in (one ssh answered, the next fell in the gap). The previous session's restore tests passed only because they ran within 3 h of the saves. `tests/vmsnap_revert_probe.sh <row> <node>` samples every source each 0.5 s after a revert; `PROBE_RENEW=<addr>` adds the fix.
- Latent second hazard: the restored lease timers resume from the save, so the guest would renew mid-row (storage NICs ~30 min in, br0 ~1.5 h in) leases the servers no longer hold.
- Fix (in vmsnap.sh since 0.90.136): record the lab address and all addresses at `make`; at `revert` ssh to the recorded address first, run `networkctl renew <every configured link>` (authoritative dnsmasq re-grants the same address; DNS resolved within 3.4 s), then require the name to resolve to the saved address and every address unchanged.
- Applies to any snapshot/restore of lab guests: reach a restored guest by address, renew its leases, never trust its name until then.

### An internal snapshot holds the disk too, so later package installs vanish at the next revert
Source: `trap-libvirt-internal-snapshot-revert-restores-the-guest-disk-so-later-package-installs-vanish`

Context (2026-11-01, clyde): `bench/cmpbench/vmsnap.sh` saves each bench guest (test11, test12) per row as a libvirt internal snapshot of its qcow2 root (`snapshot-create-as`, memory AND disk), and `cmpbench.sh` reverts to it at the start of every VM-track row so the guest's code sits on the same physical pages every run.

- The trap: `snapshot-revert` puts the guest's disk back as it was at the save, so after any row the guest's installed packages, initramfs, /etc and everything else are those of that row's snapshot. A package installed after the save (e.g. `vm_package.sh` moving MeshXFS to another build) silently disappears at the next revert, and a later fresh boot (a new `vmsnap.sh make`, or `CMPBENCH_SNAPSHOT=0`) boots whatever disk state the last revert left, not what was last installed.
- Measured state when written: both guests carried MeshXFS 0.90.135 (dpkg and modinfo, srcversion F6DB8C864811D09DAE5AF9C) and all nine snapshots (xfs on test11; gfs2, ocfs2, mxfs-caw, mxfs-tcp on both) were made on it, while `cmpbench.sh`'s default `CMPBENCH_MXFS_RELEASE` is 0.90.134; a VM-track MeshXFS row must therefore pass 0.90.135, and node/fs.sh `release_ok` refuses a mismatch at mkfs.
- Any change to a bench guest's software (package, kernel, initramfs, /etc) is followed by `vmsnap.sh make <row> <node>` for EVERY row on that guest, or the change exists only until the next revert.
- Keep every snapshot of a guest on one disk state; a mixed set makes the guest's packages depend on which row ran last.
- Before trusting what a bench guest has installed, check it after the revert, not before (`dpkg-query -W mxfs` on the restored guest).
- Moving the guests to another build: `vm_package.sh` (an older version needs apt's --allow-downgrades), `node/kaslr.sh off` again so the initramfs carries the new mxfs (its size sets the hole every row's modules load into), a fresh boot to check `kaslr.sh show`, then `vmsnap.sh make` for all rows.

## PVE pair (pve1/pve2): storage `local` takes no backups, so `vzdump --storage local` fails
Source: `trap-pve-pair-local-storage-has-no-backup-content-so-vzdump-storage-local-fails`

Seen 2026-11-01 on the physical pair (pve1 192.168.1.80, pve2 192.168.1.81, PVE 9.1.1, kernel 7.0.14-24-pve), `bench/cmpbench` `wl/guests.sh` on p-drbd xfs 1n guests-2.

- What bit: the guests-* workload's backup step ran `vzdump <id> --storage local --mode snapshot --compress zstd` and exited 255 in ~1 s: `could not get storage information for 'local': can't use storage 'local' for backups - wrong content type`. `/etc/pve/storage.cfg` on both hosts: `dir: local  path /var/lib/vz  content snippets`. The only storage with backup content is `shared` (dir at /mnt/shared), which is unmounted (inactive) since the pair moved to the `vms` MeshXFS datastore. The timing line read `backup_vzdump 1.06` s, which looked like a fast backup until pve.log was read.
- Fix used: `vzdump <id> --dumpdir /var/lib/vz/dump ...` (the directory exists, root-owned, 21 GB free on pve1, ~6 GB on pve2). No storage definition needed, nothing on the hosts changed. Cleanup removes `/var/lib/vz/dump/vzdump-qemu-<id>-*`.
- Any vzdump on the pair names a directory (`--dumpdir`) or a storage whose `content` includes `backup` (check `pvesm status --content backup` first); never assume `local` takes backups.
- Do not change the pair's storage.cfg to make a test pass: the hosts are the owner's.
- A timed step that finishes implausibly fast (a 16 GB backup in 1 s) failed; read the tool's own output before trusting the time. In guests.sh `timed` fails the run on rc!=0, so the run did stop there; the trap is only in reading timings.txt alone.
- `tests/pve_storage_ops.sh` is not affected: it backs up to the shared storage it creates.

## `/proc/vmallocinfo` at kptr_restrict=0 prints hashed pointers, so address-containment checks pass vacuously
Source: `trap-vmallocinfo-prints-hashed-pointers-at-kptr-restrict-0-so-address-checks-pass-vacuously`

Measured 2026-11-01 on the bench guests (Ubuntu 24.04, kernel 6.8.0-101), building `bench/cmpbench/node/modload.sh`: a loader that waits for each module's init sections to be freed before loading the next, by checking whether the addresses in `/sys/module/<m>/sections/.init.*` still lie inside an area listed in `/proc/vmallocinfo`.

- What bit: run from the initramfs (init-top), every module "settled" at 0 ms and the boot layout still moved (mxfs at c02ce000 / c02d5000 / c02d4000 across boots, iSCSI modules in different orders). `/proc/vmallocinfo` prints its ranges with %pK. At `kernel.kptr_restrict=0` (the kernel's default, still in force in the initramfs; Ubuntu's sysctl.d sets 1 only after boot) %pK prints HASHED pointers, while `/sys/module/*/sections` (kallsyms_show_value: root with CAP_SYSLOG) prints real ones. The containment check could never match, so it reported "freed" at once. The same check run in the booted system (kptr_restrict=1) worked and caught a live init region.
- Before comparing kernel addresses from two interfaces, check each prints real addresses in that context: in the initramfs, `echo 1 > /proc/sys/kernel/kptr_restrict` first (root then sees real %pK values).
- Give any "is X still mapped/allocated" check a positive control that must match: modload.sh first requires the module's own .text to be found in /proc/vmallocinfo and fails loudly otherwise.
- A wait loop whose every iteration ends at once (settle_ms=0 everywhere) is a sign the condition is vacuous, not that the system is fast.

## clyde SCST vdisk_fileio (o_direct=1) acks SYNCHRONIZE CACHE and FUA without flushing the drive
Source: `trap-scst-vdisk-fileio-o-direct-acks-sync-cache-and-fua-without-flushing-the-drive`

Found 2026-10-31 while checking a bench/README.md claim that "every flush and FUA write a filesystem sends goes through to the device".

- Source: `/home/steve/src/scst/scst/src/dev_handlers/scst_vdisk.c` (scst_vdisk 3.11.0-pre+caw-abort-reclaim.7): `vdisk_fsync()` (~line 1573) returns at once, completing the command, when `virt_dev->nv_cache || wt_flag || o_direct_flag || nullio`. SYNCHRONIZE CACHE (`vdisk_synchronize_cache`, ~1609), the post-write sync of a FUA write (~2939, ~5634) and START STOP all go through it. Even without o_direct, the fileio path only does `filemap_write_and_wait_range` (`generic_write_sync` is `#if 0`), i.e. it writes back the host page cache and never asks the backing filesystem or drive to flush.
- State on clyde: every vdisk_fileio device (22: cmpsata, cmpnvme, the rig pool LUNs...) runs `o_direct=1 write_through=0 nv_cache=0`. The initiators see `write_cache=write_back fua=1` (bench rows record it as `INITIATOR` in config.txt), so filesystems DO send flushes and FUA writes; the target acks them, and sda's /proc/diskstats flush counter stayed 0 through whole GFS2 bench rows.
- A write is acknowledged once the drive has it in its volatile cache. A guest power-cut (`virsh destroy`) loses nothing the target acked, because clyde and the drive keep power; a clyde power loss or drive reset could lose acknowledged writes. Durability tests through these LUNs prove the protocol and the filesystem's ordering, not media durability.
- Flush cost is zero for every filesystem on these LUNs: benchmarks see an array with a protected write cache.
- Any claim that a target "honours FUA" or "flushes" on clyde must cite this; `tools/fua_verify` style checks observe the command protocol only.

# Part 3 - harness/rig launch traps (from `compiled-harness-and-rig-launch-traps-exit-trap-queue-reparenting-fsck-verdict-and-prep`)
Each cost a wasted run or a false verdict.

## A later EXIT trap replaces an earlier restore
Source: `trap-a-later-trap-exit-silently-replaces-an-earlier-restore-trap`

bash holds ONE handler per signal. `trap 'restore; capture' EXIT` inside an optional arm followed later by an unconditional `trap capture EXIT` loses the restore. Found 2026-11-04 (session 28) in tests/d_intents_2tcp_open_efi.sh: MODE=terminal_rejoin wrote obl_complete_enable=0 on W and set a trap to put it back, then line ~381's `trap capture EXIT` replaced it, so every terminal_rejoin lap left W's completion OFF until the next module reload. The next lap on that pair without a prep would have run as a control while graded as a fix.
- Put every restore inside the one function the final EXIT/TERM trap calls (a flag or saved value decides whether it runs), never in a trap set earlier.
- When adding a switch a lap writes at run time, grep the script for every later `trap ... EXIT` first.
- Restores must tolerate running twice (EXIT after TERM) and a restarted node (fresh module defaults).

## `setsid -w` lap queue inside a background task dies at the relay
Source: `trap-setsid-w-lap-queue-inside-a-background-task-dies-at-the-relay`

Session 16 started six queues (ll1, nj1, sr1, oobw8, oobc4, fg1b) each as `setsid -w tests/lap_queue.sh <label> <queue> > ... ; echo rc` inside a `run_in_background: true` Bash call (so each end would notify and count toward the Stop gate). At the relay (2026-11-04 ~01:02Z) all died with their in-flight lap: no `QUEUE lap=N rc=` line, no `QUEUE DONE`, runner gone from `ps -C lap_queue.sh`. Half-done node state: fuser lap fgc3 cut off inside its power-cycle restore, test19 kept running with iscsid killed; a control lap left loads running.
- Why: `setsid -w` waits for its child, so the queue lived exactly as long as the background task, which the harness tears down at relay. Detaching does not help when the process is waited on by something the session owns.
- Do instead: `nohup setsid tests/lap_queue.sh <label> <queue> > tests/evidence/lapq_<label>.out 2>&1 < /dev/null &` from a foreground Bash call; `ps -o pid,ppid -C lap_queue.sh` shows PPID 1. Chain next queues with `tests/lap_queue_chain.sh` started the same way. Do not wrap a queue in a background task just to be notified; the next session reads `tests/evidence/lapq_<label>.log`.
- At session start read every queue log the previous session names. A lap with a `starting` line and no `rc=` line was killed: re-run under a NEW label (keeps the killed lap's /run paths and followers from being read as the new lap's), and check its nodes for state its exit trap never restored (dead daemons, set knobs, running loads).

## fsck.cetra "OK" can carry a leaked-block WARN; gh cannot attach files
Source: `trap-cetrafs-fsck-prints-ok-with-leaked-blocks-and-gh-cannot-attach-issue-files`

fsck.cetra 0.9.3 help: `exit: 0 clean, 1 problems found`. Only `ERR:` counts; `WARN:` lines (leaked data blocks included) exit 0 and still print `cetrafs fsck: OK`. The p-qnap CetraFS 0.9.3 guests-2 run (`bench/results/p-qnap/cetrafs/2n/20261103T173610Z`) printed:
```
WARN: 659099 data block(s) marked in use but referenced by no inode (leaked)
  content: 2 inodes, 2 extents, 2 data blocks referenced, 479993 queued for free, 659099 leaked
cetrafs fsck: OK
```
A session read only the verdict and reported "fsck was clean after both runs". It was not. That run is where pve2 oopsed in `cetrafs_inode_cold_work` after unmount (https://github.com/cetrafs/cetrafs/issues/8). On 0.9.1 the leak class printed `3 problem(s) found`, so classification changed between versions.
- Grep any checker's body for `WARN|ERR|leak|problem`; never trust the verdict line or rc alone.
- Harness fix (0.90.137): `harness/node/fs.sh` `check_verdict` fails a cetrafs check on any `^WARN:` and logs every WARN/ERR line as `CHECK_FINDING` (before: only `tail -5`). `fs.sh verdict <row> <output> <rc>` reruns the verdict on saved output; `tests/fs_check_verdict.sh` replays it over every saved `check.log`: 794 runs, only that CetraFS run flipped. Run it after any change to the checker verdict.
- New checker/version: read its exit-code contract (`strings` of the binary or `--help`) first.
- GitHub issues: `gh` and the REST API cannot attach files (web UI only). Flatten evidence into text files, `gh gist create -d "<desc>" *.txt *.log` (secret by default; URL is last output line), link the gist in the issue body. Binary tarballs can't go in a gist. Read every file before publishing.

## run.sh test filter never preps; bench/integrity run the installed package
Source: `trap-run-sh-test-filter-never-preps-and-the-bench-suite-tests-the-installed-package-not-the-tree`

Each cost a wasted launch on 2026-11-03 (session d23177f3).
1. `./run.sh <config> --group <g> <test>` never preps, even with `MXFS_FORCE_PREP=1`. With a different srcversion in the prep marker it prints `ERROR: cluster is prepped for 2/net/mesh/mpath (srcver=F6DB...), you requested ... (srcver=4AD1...)` and exits 1 in ~10 s; four board rows "ran" in 40 s and produced nothing. Run `MXFS_FORCE_PREP=1 ./run.sh <config> --group <g> prep_cluster` first. A row that changes cluster state (path_fenced_return fences a node) needs its own prep before the next row.
2. `integrity/suite.sh` (and every bench row) takes `/tmp/mxfs_run.lock` exclusively and refuses while a rig `run.sh` holds it shared: `INTEGRITY_FAIL: a rig run is using clyde: <pid> <stamp> run.sh ...`. The printed pid/stamp come from the holder record and can be stale (named a process from hours earlier, gone from /proc); the live holder is in `/proc/locks` under the lock file's inode. Rig work and bench/integrity runs on clyde go one after the other, never side by side.
3. Bench and integrity rows run the INSTALLED MeshXFS package, not the tree's `mxfs.ko`. `harness/node/fs.sh` checks `dpkg-query` and `modinfo` against `CMPBENCH_MXFS_RELEASE` (default last release). To test a tree fix: `packaging/mkdeb.sh <outdir>` (~20 s, no make), then `bench/cmpbench/vm_package.sh <deb> <version> test11 test12` (~214 s for two VMs), then `CMPBENCH_MXFS_RELEASE=<version> CMPBENCH_SNAPSHOT=0 integrity/suite.sh v-sata mxfs-caw 2 <workload>`. Saved bench guests (vmsnap) still hold the old package and restore it on their next restore; a fresh boot of test11/test12 now carries the new one.
