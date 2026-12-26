---
name: compiled-rig-lap-queue-bench-guest-and-build-identity-traps
description: Rig/bench traps: lap-queue grading, guest kaslr/initramfs/deb identity, sda root, netconsole loss, dlm user compat, results store, drbd0, VM placement
metadata:
  type: feedback
tags: [compiled, trap, lap-queue, bench, cmpbench, initramfs, build-identity, netconsole, drbd, rig]
---

Rig/bench traps: lap queue, cmpbench guests, build identity, host disk, defect evidence, plus an assorted tail (netconsole, dlm user-mode compat, shared results store, physical PVE pair drbd0, VM image placement). Dated 2026-11-05 unless noted.

## Lap queue lines and grading

**Grading by rc is wrong** `trap-a-lap-line-ending-in-a-power-down-passes-when-its-bench-row-refused-and-v-nvme-is-refused`: tests/lap_queue.sh grades a line by `bash -c "$cmd"`'s exit status, the LAST command's. A line `... bench/cmpbench/cmpbench.sh <track> <row> 2 <wl>; for n in ...; do ssh ... ARM ...; done; scripts/lab_power.sh down test11 test12` reports `rc=0` and passes even when cmpbench.sh refused before booting anything.
- Happened (lapq_epw3, 08:01Z): all four lines refused at once with `CMPBENCH_FAIL: v-nvme's drive does not reproduce (bench/cmpbench/platform_qual.sh host): use v-sata`; queue logged `QUEUE DONE laps=4 pass=4 wall=28s`. The A/B for a critical record measured nothing; only the 7 s lap walls gave it away.
- Apply: check the track is qualified before writing a bench queue (bench/cmpbench runs v-sata only; platform_qual.sh host disqualified v-nvme; records citing v-nvme runs predate that). Grade by the row's verdict and run dir (verdict.txt RUN_OK/RUN_FAILED, the CMPBENCH_FAIL console line), never the queue rc or pass count. A lap wall far below the row's derived bound is the first sign; read the console's first lines. Prefer `cmpbench.sh ... || echo "ROW_RC=$?"` so the console names the failure even when a later cleanup succeeds.

**Lines must start with an executable path** `trap-lap-queue-lines-must-start-with-an-executable-path-build-with-queue-build-module`: tests/lap_queue.sh and tests/lap_queue_chain.sh validate every line first: the first word after the bound must be an executable file (`[ -x "$script" ]`, lap_queue.sh:112, lap_queue_chain.sh:104). `300 make -j16 modules ...` makes the chain refuse: `queue line names a script that is not executable: [make]`. Env-var prefixes (`FOO=1 tests/x.sh`) are fine.
- Rebuild the tree's mxfs.ko as a queue step with `scripts/queue_build_module.sh` (bound 300 s; full rebuild measured 33 s at -j16 on clyde; prints srcversion, keeps every built module). Put it at the head of a queue chained after every queue whose preps deploy the tree's module, so no lap runs on a module rebuilt under it.
- For a compile check while a queue deploys the tree's mxfs.ko, build single objects only (`make -C /lib/modules/$(uname -r)/build M=$PWD dlm/foo.o ...`): never relinks mxfs.ko (check `modinfo -F srcversion mxfs.ko` before/after).
- A bench verification can run a patched build before the tree's module may be relinked: `packaging/mkdeb.sh` stages DKMS source and builds no mxfs.ko in the tree; stage the .deb in its own dir at the moment of the change so later source edits cannot leak in.

## Bench guest boot layout (kaslr/modload)

`trap-editing-bench-modload-or-kaslr-sh-voids-every-bench-guest-until-kaslr-off-reruns`: bench guests (test11/test12 and any cmpbench lane) load iscsi_tcp and mxfs from their initramfs before udev via harness/node/modload.sh, so module code lands at fixed addresses. harness/node/kaslr.sh computes `SETUP=$(cat kaslr.sh modload.sh | md5sum | cut -c1-12)` from the TREE's copies (NFS /src/mxfs/harness/node), baked into the initramfs at `kaslr.sh off` time; `kaslr.sh show` reports `boot_current=yes` only when /run/cmpbench_modules_first.log carries the same id.
- Any edit to modload.sh or kaslr.sh makes every bench guest fail the row's boot-layout gate (harness/row.sh `step "boot layout"`, `boot_current=no`) until `bash /src/mxfs/harness/node/kaslr.sh off` reruns on that guest (update-grub + update-initramfs, ~18 s) and it reboots. Saved guests (CMPBENCH_SNAPSHOT=1, harness/vmsnap.sh) must be made again. No setup script; run by hand per guest.
- Apply: before editing either file, find which bench rows are queued/running; put a `kaslr.sh off` line for their guests at the head of the next bench queue (tests/evidence/lapq_epw4.queue line 1 did this for test11/test12); never edit either while a bench row is between power cycle and gate. Row-time reload (harness/node/fs.sh modload) runs the tree's modload.sh directly, so takes an edit at once.
- Measured (session 68, run fb383e90): the loader keeps its log in /run (lost at power-down) and `kaslr.sh show` reports only boot_load=ok|fail|none; harness/row.sh now saves it as steps/modlog.<node>. Claude Code's Edit replaces a file by rename (inode changed), so a running bash script keeps reading its old copy; an `mv` of a same-directory copy does the same.

## Module loaded from the initramfs

`trap-a-module-loaded-from-the-initramfs-sees-no-etc-machine-id-or-iscsi-initiator-name` (D-CMPBENCH-CAW-POWER-CUT-NODE-REJOIN-MOUNT-REFUSED-EACCES): `dlm/hostid.c` read host identity (`/etc/machine-id`, else `/etc/iscsi/initiatorname.iscsi`) ONCE at module init and latched it. Bench guests load mxfs from initramfs (kaslr.sh modules-first hook: `mxfs: loading out-of-tree module` at ~1.0 s, real root at ~2.8 s). Ubuntu 24.04 initramfs: no hook copies `/etc/machine-id`; open-iscsi's hook (`/usr/share/initramfs-tools/hooks/iscsi:30`) copies the IQN to `/etc/initiatorname.iscsi`, NOT `/etc/iscsi/initiatorname.iscsi`. So `host_valid=0` latched for the module's life and every mount needing a per-boot PR key refused: `P-PRKEY-NO-IDENTITY host_valid=0 boot_valid=1 ... refusing to register`, then mount(2) -EPERM. The row's own rmmod/modprobe from the root fs hid it; only the power-cut REJOIN (keeps initramfs module) failed.
- Anything read from the filesystem at init (`mxfs_pal_read_file`) may run before root is mounted; read host files at the first guaranteed-root point (a mount). `/proc` (boot_id) is fine.
- An initramfs with only SOME files (e.g. dracut image with IQN but no machine-id) would latch a different identity source than the next boot's root: read identity where the answer is the same every boot.
- `P-HOSTID` was pr_debug and never reached the kernel log; a once-per-module-life line a later decision cites belongs at INFO.
- Fix: host part moved to first mount (`mxfs_host_identity_complete()` at top of `mxfs_v5_dlm_init`); `P-HOSTID-LOAD` at load records what the module could see.

## Build identity of a guest's module

`trap-same-version-deb-install-is-a-no-op-and-a-version-string-cannot-name-a-build` (lapq_epw1; defect D-VM-PACKAGE-REPORTS-OK-FOR-A-SAME-VERSION-PACKAGE-APT-NEVER-INSTALLED): `bench/cmpbench/vm_package.sh` ran `apt-get install -y ... /root/cmpbench_mxfs.deb` for a rebuilt 0.90.138 onto guests already holding a 0.90.138. apt: `mxfs is already the newest version (0.90.138). 0 upgraded, 0 newly installed`; DKMS rebuilt nothing, install took 2 s, and every check (`PKG=` dpkg-query, `MOD=` `modinfo -F version`, initramfs `cmp` against the module on disk) still passed, so the script printed `ok` and chained rows tested the OLD build.
- Within an open version a rebuilt package keeps its version string. `--reinstall` (or `dpkg -i`) is needed to rerun maintainer scripts (prerm `dkms remove`, postinst `dkms build/install`). vm_package.sh now uses `apt-get install --reinstall` (headers in a separate call) and requires `MODNEW=yes` (module file newer than a stamp taken before the install).
- A version string never identifies a build. Prove it with module mtime vs install start, a build-unique log line (e.g. `P-HOSTID-LOAD`), or srcversion compared with a build of the same source.
- An install step reporting success in seconds where a DKMS build takes minutes: read its apt log first.

## Guest root disk is the pool disk

`trap-guest-root-images-share-the-870-with-the-pool-luns-read-sda-not-nvme`: when a rig guest's root disk stalls (jbd2/dm-0 hung task, slow boot, slow journald), read host `sda` in sysstat, not `nvme0n1`. `~/vms/qemu` is a symlink to `/mxfs/vms/qemu` since 2026-10-22; `/mxfs` is `/dev/sda` (Samsung 870 SATA), same disk as `~/disks/pool` (every pool LUN, SCST vdisk_fileio `o_direct=1`). A row writing the LUN at full rate (sustained_io at 8 nodes: ~470 MB/s, sda 99.5% util, aqu-sz ~64, await ~60 ms) starves guest root writes on the same queue.
- A session opened D-8NETMESH-SUSTAINED-IO-GUEST-ROOT-JBD2-BLOCKED-30S-WITH-THE-HOST-NVME-IDLE reading "nvme0n1 ~1% busy" while sda was 99.5%. One line of `compiled-rig-lap-harness-traps-and-benchmark-report-rules` ("VM root images are on NVMe (/)") is wrong; `compiled-revert-control-pre-fix-source-and-per-part-switches` part E3 is right.
- `findmnt -T <image path>` before naming the disk; `virsh domblklist <node> --details` gives the path. Owner rule: never propose moving pool LUNs, VMs or evidence back to the NVMe.

`feedback-vm-images-live-on-mxfs-because-sessions-kept-filling-root`: Owner, 2026-11-05: "the VMs were moved to /mxfs because you kept filling up / over and over".
- The 32 rig guest images (~/vms/qemu -> /mxfs/vms/qemu), pool LUN files (~/disks -> /mxfs/disks) and tests/evidence (-> /src/mxfs-evidence) sit on sda, the Samsung 870 SATA SSD mounted at /mxfs, because earlier sessions repeatedly filled clyde's root filesystem on the NVMe. Root filling is a host-safety failure (journald, jbd2, the build, Claude itself live there).
- Guest-root stalls from pool-LUN writes on the same sda queue are never fixed by moving images, LUNs or evidence back to the NVMe. Measure first (raw-LUN fio control with no MXFS), then rig-side scheduling on sda (I/O priority classes or cgroup io weights between QEMU and SCST's vdisk threads) or the workload's own I/O shape.
- Anything written under / on clyde (scratch dumps, image copies, build trees) is what filled it before: keep bulk data off /.

## Defect records citing deleted sibling trees

`trap-defect-records-citing-sibling-tree-evidence-point-at-deleted-paths`: owner banned sibling tree copies (`compiled-no-sibling-copies-of-the-mxfs-tree`); on 2026-11-05 `ls ~/src | grep ^mxfs` showed only `mxfs`. Records written earlier cite queues/evidence/builds inside them. Measured: 14 of 107 open records cite `src/mxfs-<x>` (mxfs-a15, -a17, -b, -c, -e, -f, -g, -0, -evidence). Example: D-ABANDONED-ACQUIRE-UNPAIRED-DLM-END-AT-OPEN-AND-UNFLAGGED-SITES's A/B (queue `tests/queues/acqfall_set_helpers_ab_tcpdirect.queue`, label acqsh, 30 laps) launched from ~/src/mxfs-c on 2026-10-19, never graded; neither queue nor `lapq_acqsh.log` exists now.
- Find them: python over `data/defects.json` with `re.findall(r'src/mxfs-[a-z0-9]+', json.dumps(record))`.
- Before working such a record, check the cited path exists; if not, the evidence is gone: re-create the queue from the header text the record quotes and re-run from the main tree on its current build. Say so on the record (`tools/defects.py update ... -a`).
- Keep every queue, console and evidence directory under the main tree's `tests/evidence/` (or the bench's XDG state dir).

## Netconsole listener silently losing panics

`trap-netconsole-listener-running-while-every-datagram-goes-to-a-deleted-file` (found 2026-11-06, session 106 of run fb383e90): `tools/netconsole_listen.sh status` printed `running pid=38951` while `tests/evidence/netconsole.log` had not been written since 2026-10-17. `ss -ulpn | grep :6666` showed NINE socat processes on UDP 6666, all `UDP-RECV:6666,reuseaddr`, eight started from deleted sibling clones (`~/src/mxfs-a15`, `-a14`, `-g`, `-f`, `-d0349`, `-e`, `-c`, `-b`), parent 1. Linux hands a unicast datagram to ONE socket on a shared port (the last bound got everything), so every guest panic for 20 days went into pid 4094486's `netconsole.log (deleted)`. This tree's own listener also wrote to a deleted inode (`readlink /proc/38951/fd/1` ended `(deleted)`): the evidence directory had been replaced under it.
- Recovery: a deleted file stays readable while its writer lives: `cp /proc/<pid>/fd/1 tests/evidence/<name>.log` BEFORE killing anything. The recovered 14 MB held a stack-guard panic trace for an open critical record, an MXFS mount-unwind NULL deref nobody had recorded, and seven iSCSI receive-worker panics nobody had recorded.
- Guests' console level: test1/test2 run `console_loglevel` 1 (`/proc/sys/kernel/printk` first field = 1). netconsole is a console, so it carries ONLY level-0 (KERN_EMERG) records, plus an oops/panic, which raises the level itself (console_verbose) before printing. A marker written `<4>` (or unprefixed) to `/dev/kmsg` never reaches clyde; `<0>` does (lapq_uch2 line 4 FAILED with `<4>`, the `<0>` rerun PASSED in 1.5 s). Do not expect ordinary mxfs P-lines in netconsole.log; expect only panics and `<0>` marks.
- Before trusting "no panic text was captured", run `tools/netconsole_listen.sh status` (now exits 3 and prints LOST for another socket on the port or a deleted/moved output file) and `ss -Hulpn 'sport = :6666'`.
- The listener now binds without `reuseaddr`, so a duplicate fails to bind instead of silently splitting the stream; `tests/netconsole_reach_check.sh <nodes>` proves each node's `<0>` marker arrives.
- The netconsole log has no per-line host or wall clock; place a crash by its uptime against the run's other logs (a peer's dmesg that continues past that uptime is not the crashed node), by matching registers (CR2/RSP) against a `tools/vm_lost_capture.sh` dump, and by `<0>` marks a lap writes.
- A lost guest with no log: `tools/lost_regs_sym.py registers.txt <(sudo cat /boot/System.map-6.8.0-101-generic) --config <(sudo cat /boot/config-...) --vmlinux <extract-vmlinux output>` (guests run clyde's own 6.8.0-101-generic; mxfs.ko vermagic says so) gives RIPs, the RSP stack (DF/NMI/DB/MCE from the TSS) and a guard-shaped CR2.

## dlm.c builds in user mode too: no atomic_inc

`trap-dlm-user-mode-compat-has-no-atomic-inc`: `dlm/dlm.c` is compiled into mxfs.ko by kbuild and in user mode by `tests/tauth/Makefile` (every tauth test program links `dlm.o`). `dlm/dlm_user_compat.h` provides `atomic_inc_return`, `ATOMIC_INIT`, `READ_ONCE` and `module_param_named`, but **not `atomic_inc`**. A bare `atomic_inc(&x)` passes `tools/kbuild_syntax_check.sh` and the warn sweep (kernel build) and becomes an implicit declaration in user mode, so the tauth programs fail to link.
- gcc reports an implicit declaration only at its *first* use in the translation unit; rebuild after each fix until the user-mode compile prints nothing.
- Check after any dlm/dlm.c edit (scratch OBJDIR): `make -C tests/tauth OBJDIR=<scratch>/obj <scratch>/obj/dlm.o 2>&1 | grep -E 'warning|error'`, then `make -C tests/tauth OBJDIR=<scratch>/obj test` (all 12 programs, ~110 s).
- Use `(void)atomic_inc_return(&counter);` in engine code. Kernel-only atomics are fine only inside `#ifdef __KERNEL__`.
- Seen 2026-11-05: the `dl_reserve_held_master` counters (added the session before) had already broken the user-mode link unnoticed.

## Dev-build cmpbench runs pollute the published results store

`trap-defect-work-cmpbench-runs-share-the-bench-results-store-and-replace-published-numbers`: On 2026-11-05 the defect-queue session (mxfs-1f/mxfs-62) ran `bench/cmpbench/cmpbench.sh` on v-sata MeshXFS 2-node rows (`fio-own`, `tree-untar-rm`, five invocations) on its in-progress 0.90.138 build, srcversion 29D20F018651FA03EDC0D5A. Those runs write to `~/.local/state/mxfs/bench/results/`, the store the published page is built from.
- `bench/cmpbench/report_page.py` shows each workload's newest invocation, so it silently swapped the page's 0.90.135 MeshXFS I/O numbers for the dev build's: CAW rand write 84,399 -> 83,945, runs line "MeshXFS 0.90.135, MeshXFS 0.90.138". Caught only because the runs line named two versions.
- Fix: `MXFS_RELEASE` in report_page.py, {"v-sata": "0.90.135", "p-drbd": "0.90.134", "p-qnap": "0.90.134"}. A MeshXFS run counts only if its `config.txt` PACKAGE line names that version; each left-out invocation is printed on stderr.
- When a track's benchmark moves to a new MeshXFS release, update `MXFS_RELEASE` in the same change.
- Before publishing (RESULTS.md or the shared doc), read every runs line: more than one MeshXFS version, or a date you did not run, means someone else's runs got in.
- Selecting by "newest" in a store shared with another session needs a pin on what the published series is.

## Physical PVE pair: drbd0 and .deb installs

`trap-physical-pair-drbd0-may-hold-a-benchmark-fs-and-refuses-tree-install`: pve1 192.168.1.80 / pve2 192.168.1.81, met 2026-11-05.
- drbd0 is shared with the comparison benchmark's DRBD rows. An OCFS2 or GFS2 row formats /dev/drbd0 and does not put MeshXFS back. Afterwards `systemctl restart mxfs-drbd@mxfs` cycles promote / mount / step down six times with `mxfs (drbd0): Invalid superblock magic number` and fails the unit (tools/mxfs_drbd_fence_self.py returns 1 after attempt 6, left Primary); the boot program blames "something other than MeshXFS promoted it" because the benchmark also left the peer Primary with nothing mounted.
- Before restarting the unit, from a Primary node run `blkid -p -o export /dev/drbd0` (blkid does not know mxfs, so an MXFS volume prints nothing; `TYPE=ocfs2`/`gfs2` means a benchmark left it). `pvesm status` shows `drbd-mxfs` storage `disabled` while the benchmark owns it.
- With no cmpbench queue running (`ps -o pid,etime,cmd -C cmpbench.sh -C queue.sh`), restore as docs/drbd-setup.md does: `mkfs.mxfs -f /dev/drbd0` on pve1 (Primary), `drbdadm secondary mxfs` on pve2, `systemctl restart mxfs-drbd@mxfs` on pve1 then pve2 (~11-12 s each). Owner's standing instruction after an OCFS2 row: bring the pair's MeshXFS datastore back.
- The pair runs the mxfs .deb, so a tree install is refused. `FROM_TREE=1 scripts/pve_pair_update.sh` runs `make install OVERWRITE=1`; packaging/install_source.sh check_host exits 1 where `dpkg-query -W mxfs` says installed ("remove it with: apt remove mxfs pve-storage-mxfs"). Build packages from the tree and use `DEBS="<mxfs .deb> <pve-storage-mxfs .deb>" scripts/pve_pair_update.sh` (apt over the installed package, DKMS builds on each host), or measure on the installed build when it carries the switch under test.

Absorbed article: `compiled-rig-and-bench-environment-traps-netconsole-user-compat-results-store-drbd0-vm-placement` (the five lessons above from netconsole through VM image placement).
