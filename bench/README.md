# MeshXFS benchmarks

This page is how MeshXFS's benchmarks are run: what each one measures, on what
hardware, and how. **The results are in [`RESULTS.md`](RESULTS.md)**, rebuilt from
the raw data by every release (`bench/cmpbench/report_page.py`).

There are three benchmarks:

1. **MeshXFS against native XFS** (below): every MeshXFS release measured on each
   shared-LUN configuration it ships, by the release boards.
2. **The filesystem test** ("Comparison against GFS2, OCFS2 and XFS", `v-sata`):
   XFS, MeshXFS, GFS2 and OCFS2 running the same file, metadata and tree workloads
   on the same storage.
3. **The Proxmox VE benchmark** (in the same section): virtual machines whose disks
   live on XFS, MeshXFS, GFS2, OCFS2 or CetraFS, on two physical Proxmox hosts.

## MeshXFS against native XFS

### What is measured

On each configuration, every node runs the same four fio workloads at the
same time, each node writing and reading its own file on the shared MeshXFS
mount (`tests/suite/fio_perf.sh`):

| Workload | Block size | I/O |
|---|---|---|
| Sequential write | 1 MiB | O_DIRECT, libaio, queue depth 32 |
| Sequential read | 1 MiB | O_DIRECT, libaio, queue depth 32 |
| Random write | 4 KiB | O_DIRECT, libaio, queue depth 32 |
| Random read | 4 KiB | O_DIRECT, libaio, queue depth 32 |

Each figure is the whole cluster's throughput: the sum over its nodes. The
percentage beside it is that sum against native XFS mounted on one node, on
the same LUN, over the same path, on the same hardware
(`tests/suite/fio_perf_vs_xfs.sh`). At 100% the cluster together moves as much
as one native XFS mount of that LUN.

The test hardware: each node is a KVM virtual machine on one host, and the
shared LUN is served to the nodes by an SCST iSCSI target on that host. A
single-path configuration reaches the LUN over one iSCSI session per node; a
multipath one over two, assembled by dm-multipath. On a shared SAN LUN the
nodes take every cluster lock with SCSI COMPARE AND WRITE on the LUN itself;
over the TCP lock network they exchange locks with each other instead.

### Results

Every configuration's numbers are in [`RESULTS.md`](RESULTS.md#meshxfs-against-native-xfs), with the
other benchmarks' results; `tools/bench_report.py` writes them there from the release boards, and
the release checks refuse to publish a release whose page differs from its boards.

### Running it

On the lab rig these rows run through the suite runner, one configuration at
a time; the native-XFS baseline is captured once per rig and path with
`./run.sh 1/xfs fio_perf` (the exact command is in the header of
`tests/suite/fio_perf_vs_xfs.sh`):

```
./run.sh 2/disk/caw/direct fio_perf fio_perf_vs_xfs   # one configuration's rows
tools/criteria.py 2/disk/caw/direct                   # the board they land on
tools/bench_report.py                                 # rewrite RESULTS.md's board tables from the boards
```

## Comparison against GFS2, OCFS2 and XFS

The tables above measure MeshXFS against itself: each node driving its own
file. This benchmark puts MeshXFS beside the two clustered filesystems a
Proxmox administrator would otherwise use, GFS2 and OCFS2, and beside native
XFS on one node. It runs them through the same workloads on the same storage.
The workloads that matter most are the ones where nodes share a directory or a
file, because that is where a clustered filesystem's coordination costs show.

It measures speed and nothing else. Whether a filesystem keeps the data it was given is the
integrity suite's question (`integrity/`, `integrity/README.md`), run on the same tracks and
nodes by the same row machinery; this benchmark only throws out the numbers of a run whose
filesystem failed its check or shut down (below).

### The Proxmox VE benchmark

**Results: [`RESULTS.md`](RESULTS.md)**, rebuilt from the raw runs at every release.

**Scope.** Proxmox VE 9 virtual machines whose disks live on a shared filesystem, with 2, 4 and
8 guests running at once, on two storage platforms of the same two-host cluster. Five
filesystems: XFS (on one host, the reference: the storage's speed with no cluster coordination),
MeshXFS (with CAW and with TCP locking), GFS2, OCFS2 and CetraFS. It measures what the guests'
disks deliver and how long Proxmox's VM operations take: cloning, booting, live migration,
snapshots and backups.

**Setup.** Two Proxmox VE 9 hosts, each on one 1 GbE NIC that carries everything: storage,
replication, migration.

| Host | CPU | RAM |
| --- | --- | --- |
| pve1 | Intel Core i3-9100, 4 cores | 16 GB |
| pve2 | Intel Core i3-8100, 4 cores | 23 GB |

| Storage track | Device under the filesystem |
| --- | --- |
| DRBD (`p-drbd`) | dual-primary DRBD over each host's Samsung 850 EVO SSD, replicated over the 1 GbE link |
| QNAP (`p-qnap`) | QNAP TS-231P iSCSI LUN, 128 GiB, write-through, over the same 1 GbE network |

| Filesystem | How it runs | Tracks |
| --- | --- | --- |
| XFS | stock `mkfs.xfs`; one host only (not a cluster filesystem) | DRBD, QNAP |
| MeshXFS | the release package's `mkfs.mxfs`, both hosts; CAW (locks on the LUN) or TCP (lock manager on the network) | DRBD (TCP), QNAP (CAW and TCP) |
| GFS2 | gfs2-utils, `dlm_controld` on Proxmox's corosync, `fence_scsi`; both hosts | QNAP |
| OCFS2 | ocfs2-tools; o2cb stack on the QNAP, the DLM user stack on DRBD; guest disks `aio=native`; both hosts | DRBD, QNAP |
| CetraFS | its release packages, mounted `nofilelock` with raw disk images, as its Proxmox plugin sets it up; both hosts | QNAP |

GFS2 needs a fence device, and DRBD offers none here (no SCSI reservations, no SBD or IPMI).
MeshXFS CAW and CetraFS need SCSI COMPARE AND WRITE, which DRBD does not provide. Those run on
the QNAP only.

**Method.** Each run formats the filesystem fresh, mounts it on both hosts at
`/mnt/pve/<track>-<fs>`, adds it as a shared Proxmox directory storage, then, with G guests:

1. Full clones of one Ubuntu 24.04 VM (16 GiB disk), spread evenly over both hosts; each clone
   timed.
2. All guests started; time until every one answers ssh.
3. First write: every guest writes its 1 GiB test file once, all at once (the cost of a new
   disk's first write).
4. fio in every guest at once on that file: sequential write and read at 1 MiB, random write
   and read at 4 KiB, O_DIRECT, queue depth 32; 15 s ramp, 120 s measured.
5. Guest 1 live-migrated to the other host and back while it writes: each migration's time and
   the longest pause in its writes.
6. Five snapshots and deletions, and three vzdump backups, of guest 1; each reported by its
   median.

Guest disks use Proxmox's defaults (`cache=none`, `aio=io_uring`), except OCFS2's, which need
`aio=native` to run on Proxmox 9 (`RESULTS.md`, Findings), and CetraFS's raw images.

**What a number must pass.** A run's numbers are shown only if every node's kernel log stayed
clean through the run and its unmount, and the filesystem's own fsck passed afterwards
(Validity check, below). Each cell is one run; the test itself was qualified by running it
twice and comparing (Statistics, below), and `RESULTS.md` gives the run-to-run spread to read
the tables by.

The rest of this section is how the harness does it.

The benchmark is in `bench/cmpbench/`, the row machinery both suites share in `harness/`:

| path | what it is |
|---|---|
| `cmpbench/cmpbench.sh` | the driver: one track, one filesystem row, one node count |
| `cmpbench/matrix.sh` | runs a track's whole matrix, one invocation after another |
| `cmpbench/node/` | what runs on a node for the speed workloads: mdtest under MPI, the tree steps |
| `cmpbench/wl/` | the workloads |
| `cmpbench/report.py`, `cmpbench/bands.py` | the tables (the speed workloads per workload, guests-* per metric), and each workload's noise band, from the raw results; `cmpbench/report_md.sh` puts the rows, their failures and the tables in one Markdown file |
| `cmpbench/report_page.py`, `cmpbench/results_template.md` | the published results page, [`RESULTS.md`](RESULTS.md), for all three benchmarks, rebuilt from the data ("Publishing the results", below) |
| `cmpbench/ior/` | the ior/mdtest source and checksum |
| `harness/row.sh` | one row: tracks, locks, bring-up, a fresh filesystem per run, the check and the kernel-log gate |
| `harness/node/` | what runs on a node for any suite: iSCSI attach, filesystem bring-up and teardown, the boot layout |
| `harness/luns.sh`, `harness/node_setup.sh`, `harness/vmsnap.sh`, `harness/pin.sh`, `harness/queue.sh` | the SCST LUNs, the node software, the saved guests, the pinning, the queue runner |
| `$BENCH_STATE/results/<track>/<row>/<N>n/<stamp>/` | every run's raw output (below), out of the tree (`harness/state.sh`: `~/.local/state/mxfs/bench`, on clyde's root NVMe, never the 870 EVO a v-sata row measures) |
| `$BENCH_STATE/shakeout/` | the harness's first runs, kept but not part of any table: one repetition each, with harness defects since fixed |

### Tracks

A track is one storage path and one set of nodes. Each track answers its own
question, and results from different tracks are never put on one curve. Every
MeshXFS row runs a MeshXFS package built as for a release (`dist/<version>/`) and
installed as a user installs it, with the module options it ships. The pair runs
0.90.134. A VM-track MeshXFS row runs 0.90.138: it is started with
`CMPBENCH_MXFS_RELEASE=0.90.138` and `CMPBENCH_MXFS_DEB` naming that release's package, which is
installed in every guest the row is restored from (below); `node/fs.sh` refuses a node whose installed package
and module are not the version the row names.

There are two kinds of track:

- **The filesystem test** (`v-sata`): the filesystem runs inside test VMs on
  clyde, which are the cluster's nodes, and the workloads below run on it
  directly.
- **The Proxmox test** (`p-*`): the filesystem is mounted on the two physical
  Proxmox hosts as shared storage, so the cluster has two nodes, and the load
  comes from guest VMs whose disks are files on it (`cache=none`), as a Proxmox
  user runs it. Its measurements are taken inside the guests.

| track | cluster nodes | storage | node counts |
|---|---|---|---|
| `v-sata` | test VMs on clyde (test11, test12; 3 vCPU, 4 GiB each, root disks on the NVMe) | SCST iSCSI LUN on clyde's Samsung 870 EVO SATA SSD (`/mxfs`) | 1 (XFS), 2 |
| `p-drbd` | pve1 192.168.1.80, pve2 192.168.1.81 | dual-primary DRBD over each host's Samsung 850 EVO | 2 hosts; 2, 4, 8 guests |
| `p-qnap` | pve1, pve2 | QNAP TS-231P iSCSI LUN (192.168.1.8) over 1 GbE | 2 hosts; 2, 4, 8 guests |
| `p-scst` | pve1, pve2 | SCST iSCSI LUN on clyde's 990 NVMe, over the LAN (192.168.1.166) | 2 hosts; 2, 4, 8 guests |

The former `v-nvme` track (the same VMs on a LUN on clyde's 990 EVO Plus NVMe) is
refused by the driver: that drive does not give the same number twice. The bench's own
fio seq_write job run straight on its image, nothing else on clyde, gave 1,894, 676,
750, 744 and 518 MiB/s back to back; its write cache runs out after about 80 GB and its
rate afterwards wanders 209–1,107 MiB/s from one 10 s window to the next. The 870 EVO
gives every fio-own phase within 0.8% (`cmpbench/platform_qual.sh host`). Node counts
above 2 come back once the 2-node rows reproduce.

On `v-sata` the iSCSI portal is on the isolated storage network `mxfs-san-a`
(192.168.121.1), and every lock stack (MeshXFS's TCP lock network, corosync,
the GFS2 DLM, OCFS2's o2net) talks on the nodes' `br0` addresses, so storage
and lock traffic never share a link. Everything on that track runs on one host:
the results show what the filesystems do relative to each other on a
controlled storage path, not what a physical SAN delivers.

### The platform under the guests

A test that cannot give the same number twice is not measuring anything, and no
filesystem's number can repeat on a platform that does not. So the layers under the
guests are qualified on their own, bottom-up, before any filesystem runs: the drive
from clyde (`cmpbench/platform_qual.sh host`), then the raw LUN from inside a guest
through SCST and iSCSI (`platform_qual.sh lun`). Each layer is run twice back to back
from the same starting state. Every setting below was found that way and is kept only
because a one-variable comparison showed what it does.

| setting | where | what it removed |
|---|---|---|
| the LUN on the 870 EVO, `write_through=0` | `harness/luns.sh sata` | the 990's write-cache cliff; with `write_through=1` every write waited for the drive (4 KiB random write 7.8k IOPS against 54k) |
| guest vCPUs, QEMU emulator and vhost threads, the LUN's SCST vdisk threads and SCST's iSCSI rx/tx pool pinned to NUMA node 0, where both drives' controllers are | `harness/pin.sh`, applied after the attach (SCST starts the LUN's threads per session) and undone when the row ends | sequential spread 1.6% → 0.0%, and 236 ms read stalls |
| the guest's storage NIC on a vCPU of its own: its interrupts on vCPU 2, every process slice held to vCPUs 0–1 | `harness/node/storage_vcpu.sh` | random I/O that depended on where the guest scheduler put the workload: fio on the NIC's interrupt vCPU ran 29.9k IOPS, on the other 48.6k, and unpinned it swung between the two second by second |
| iSCSI receive in the initiator's workqueue (`iscsi_tcp recv_from_iscsi_q=Y`) | `harness/node/attach.sh recvq` | TCP zero-window stalls: the guest's receive window closed ~18 times a minute and the target sat out its ~200 ms persist timer each time with the drive idle (1 MiB reads ~490 MiB/s, p99 ~255 ms, against 538 and 60 ms) |
| the guests' memory bound to node 0 and allocated at boot | `numatune strict nodeset=0` and immediate allocation in test11/test12's definitions (`bench/harness/vmxml/`); `pin.sh apply` refuses a guest without it | NUMA balancing migrating guest pages mid-run (test11 booted with 400 MiB on node 1), and the host's first-touch faults charged to the first workload after boot |
| every guest page mapped through a 2 MiB EPT entry: KVM's iTLB-multihit split (`kvm.nx_huge_pages`) off while a row runs, and before the guests boot the host's page cache dropped and node 0 compacted, a guest under 99% on 2 MiB host pages refusing the row | `cmpbench.sh` (the previous `nx_huge_pages` comes back when the row ends; `config.txt` has the `HOSTKVM` and `GUEST HOSTMAP` lines, every run's `host.txt` the mappings before and after it, from `harness/hoststate.sh`) | with the split on (clyde's Broadwell is exposed to iTLB multihit), KVM maps a 2 MiB page as 512 4 KiB ones once the guest executes anything in it: ~75% of each guest's memory was 4 KiB-mapped, where the splits fell moved with every boot, and md-shared created 5.5% slower; with the split off but the guests left to race for free 2 MiB blocks, one boot backed test11 73% and test12 99.5% and lost 2.4% of create to test11's 4 KiB share |
| the LUN image written end to end | `harness/luns.sh fill sata` (and `setup` writes a new image); never fallocated | the host converting unwritten extents on first write, at places GFS2 picks at random per filesystem |
| the guests' root disks off the drive under test | `/home/steve/vms-bench/`; the driver refuses a node whose root disk is on the LUN's drive | the guests' own journal commits flushing the bench drive every 5 s |
| the guests at their full 4 GiB, no balloon | domain definition; the driver records each guest's vCPUs and memory in `config.txt` | buffered reads and mdtest stat swinging ~10% by how much of their working set stayed cached |
| clyde to itself | the driver takes the rig lock exclusive and refuses, and voids a run, while any other VM, initiator or bench is active | a rig prep suspending the SCST target under the LUN, and any other load sharing the disk, the target and the CPUs |
| the guest kernel and every module at the same virtual address: `nokaslr`; the iSCSI initiator and mxfs loaded by the initramfs before udev starts, one module at a time, each once the one before has freed its init sections; each row's modules loaded the same way into the hole mxfs leaves | `harness/node/kaslr.sh`, `harness/node/modload.sh`, `node/fs.sh modload`; the driver refuses a guest set up otherwise | with KASLR, XFS md-private created 33.4-40.0k files/s across fresh boots while two runs inside one boot agreed to 0.07-1.7%: the same instructions per create in every boot, IPC moving with L2 code misses. `nokaslr` alone left 34.2-37.2k, xfs.ko landing a few pages apart by the order udev happened to load modules in |
| user-space address randomization off (`kernel.randomize_va_space=0`) | `harness/node/kaslr.sh` | mdtest's stat phase spending 0.90-0.93 s of user time in some runs and 1.00-1.05 s in others for the same million stats; five runs in one boot, create 1.53% → 1.07%, stat 4.26% → 2.13%, unlink 2.43% → 0.86% |
| every row started from the guest saved for its filesystem: memory and disk, saved once right after the row's modules loaded, with no iSCSI session, /src unmounted and every systemd timer and cron stopped; each row reverts to it, reaches it at the address it was saved with and has it renew its DHCP leases (a restored guest holds the leases it was saved with, which the lab's DHCP server has long let run out, and the lab's DNS knows a guest only while it holds one), sets the guest's clock from the host's and checks every module's physical frames against the record | `harness/vmsnap.sh make <row> <node>...` once per row and guest (made for every row on test11 and test12; `vmsnap.sh show` lists them); the driver refuses a node without one (`CMPBENCH_SNAPSHOT=0` boots fresh), and the snapshot is a platform line. A saved guest holds the guest's disk as well as its memory, so a restore also puts its packages back as they were at the save: a package change on a bench guest (`vm_package.sh`) is followed by `vmsnap.sh make` for every row on it | a fresh boot put each module's code on other physical pages, and the L2 cache is indexed by physical address: with every module at the same virtual address, four boots spread md-private create 3.0%, stat 3.2%, unlink 4.7%, against 0.68%, 2.07% and 0.70% over three restored rows. In a fresh boot the guests' housekeeping timers also fired wherever they fell due |
| every phase that reads back what its workload wrote starts 3 s after the remount and cache drop before it: tree-walk's find and ls, tree-untar-rm's rm | `cmpbench/wl/tree.sh` (`soon`) | the 870 takes writes into an SLC cache and, once it has had no command for ~6.8 s, moves them into TLC oldest first, at a pace that changes from one time to the next (1 GiB read back in write order after 12 s idle: 25% moved one time, 53% the next) and never all of it; any command, a single read every 2 s, restarts that clock (`cmpbench/drivefold.py`). A walk started 10 s after its remount read its first 150-1,550 of 3,228 blocks from TLC at a median of ~115 µs and the rest from SLC at ~89 µs, the boundary wherever the drive had got to (`cmpbench/blklat.py` over a block trace), and find took 0.846-0.962 s over four runs from the saved guest. Started 3 s after the remount's last command, every read finds the data where the writes left it |

With all of it, the raw LUN from a guest gives seq_write 0.7%, rand_write 1.3%,
seq_read 0.1% and rand_read 1.8% across back-to-back runs, writes before reads.

The Proxmox hosts:

| host | CPU | RAM |
|---|---|---|
| pve1 | Intel Core i3-9100, 4 cores / 4 threads | 16 GB |
| pve2 | Intel Core i3-8100, 4 cores / 4 threads | 23 GB |

Each has one 1 GbE NIC, which carries iSCSI or DRBD replication and the lock
traffic together. The guests are cloned from VM 100 on pve1, osimager's build of
ubuntu-24-latest with fio added (`CMPBENCH_GUEST_SRC`): 2 vCPUs and 2 GiB each, CPU type
host, which live-migrates between the two hosts because their CPUs differ only in turbo
(`ida`), a power feature migration does not carry. At 8 guests, 4 per host, the guests'
vCPUs outnumber each host's cores two to one, so the filesystem's own work competes with
them for CPU. The two hosts' Samsung 850 EVOs differ in size
(250 GB and 500 GB); DRBD uses the smaller. Neither host is fenced, rebooted or
power-cycled by the benchmark.

### Storage controls

**clyde's SCST LUNs** (`harness/luns.sh`) are 64 GiB `vdisk_fileio` images, the VM
test's `sata` on the 870 EVO and the Proxmox test's `pve` on the 990 NVMe, fully
allocated, with `o_direct=1` and
SCST's default write handling (`write_through=0`, `nv_cache=0`). Each node's
kernel sees a disk with a write-back cache and FUA (`write_cache=write_back fua=1`,
recorded per node in each row's `config.txt` as `INITIATOR`), so the filesystems
send their cache flushes and FUA writes as they would to any such disk, and the
target completes them without flushing the drive: with `o_direct=1`, SCST's
`vdisk_fsync()` returns at once (`scst/src/dev_handlers/scst_vdisk.c`), and the
870 under the `sata` LUN counted no cache flush through whole GFS2 rows. A write
is acknowledged once the drive has it in its own cache. To the filesystems the
LUN is a data-centre array with a protected write cache: a flush costs them
nothing, on every row alike. No host page cache sits between the initiators and
the disk, so clyde's RAM caches nothing and no working set needs to exceed it.
SCST answers COMPARE AND WRITE on every LUN; no setting turns it off.

**The QNAP LUN** is what a QNAP user gets from the web UI with QTS defaults:

| setting | value |
|---|---|
| model | QNAP TS-231P (ARM, 1 GB RAM), QTS, one static volume |
| LUN | 50 GB, file-based, Instant Allocation, 512-byte sectors |
| report volatile write cache | **off** (default): hosts see a write-through disk and send no flushes |
| FUA | **off** (default) |

Probed from pve1 with `tests/scsi_caw_probe.sh` on a scratch block of the empty
LUN, 2026-10-27:

| command | QNAP's answer |
|---|---|
| READ(16) | Good |
| READ(16) with FUA | ILLEGAL REQUEST, invalid field in CDB (05/24/00): refused with FUA off |
| COMPARE AND WRITE | Good; the readback holds the new data |
| COMPARE AND WRITE, stale compare | MISCOMPARE during verify (0E/1D/00) |
| COMPARE AND WRITE, restore | Good; the readback holds the original |

So the QNAP implements COMPARE AND WRITE, and `mxfs-caw` runs on it. Its
refusal of the FUA bit does not touch MeshXFS on the released defaults:
`fua_disable` defaults to 1, so MeshXFS sends no FUA bit and reads with plain
reads (`pal/linux/kern.c`, `mxfs_pal_cdb_fua`), and the package's
`/etc/modprobe.d/mxfs.conf` sets `target_cache_protected=1`. A volume mounted
with `fua_disable=0` (the crash-durable mode, still in development) would be
refused on this LUN until FUA is turned on. Whether the QNAP's file-based LUN
holds acknowledged writes in its own RAM before they reach its disks is not
measured; its cache cannot be dropped from outside.

**DRBD** on the pair uses the resource `mxfs` (protocol C, two primaries) on
each host's Samsung 850 EVO; DRBD has no COMPARE AND WRITE.

Every node on a track runs the same kernel; the driver refuses a run whose
nodes differ, and records `uname -r` with every result.

### Filesystems

Every run gets a filesystem of its own: formatted and mounted fresh before it, unmounted
and checked when it ends. A filesystem shared by a row's runs handed each one the files,
fill level and free-space layout the runs before it left. Format and mount use defaults, except where a clustered filesystem
needs a parameter to run at all: journal count, cluster name, lock protocol.
The exact command lines are in each run's `config.txt`.

| row | format | lock stack | fencing |
|---|---|---|---|
| `xfs` | `mkfs.xfs -f` | none: one node only | none |
| `mxfs-caw` | `mkfs.mxfs -f` from the MeshXFS package (above) | SCSI COMPARE AND WRITE on the LUN | SCSI PR (its own) |
| `mxfs-tcp` | the same | MeshXFS TCP lock network; its on-disk records still use COMPARE AND WRITE | SCSI PR (its own); DRBD's on the pair |
| `mxfs-tcp-shared` | the same | MeshXFS TCP lock network, no COMPARE AND WRITE (`fence=quorum`, `peers=a/b`): what a disk without COMPARE AND WRITE runs (`docs/shared-disk-attachment.md`) | corosync quorum; two nodes only |
| `gfs2` | `mkfs.gfs2 -p lock_dlm -t <cluster>:cmpbench -j N` | dlm_controld on corosync (knet), no pacemaker: it is not in the lock or I/O path. On the pair, Proxmox's own corosync | `fence_scsi` with `aptpl=1`, from `dlm.conf`; on the pair keyed by the Proxmox corosync node ids. Not run on the pair's DRBD resource without SBD |
| `ocfs2` | `mkfs.ocfs2 -N N --cluster-stack=o2cb`; on the pair's DRBD resource `--cluster-stack=pcmk` | o2cb, OCFS2's own stack; on DRBD the DLM user stack (`dlm_controld` on Proxmox's corosync), as Proxmox users run OCFS2 there | o2cb self-fence; DLM fencing off on DRBD, which has no fence device here |
| `cetrafs` | `mkfs.cetra -f`, mounted `nofilelock` after `modprobe cetrafs`, as its Proxmox plugin does | CetraFS's own, on the LUN | its own |

MeshXFS runs as a user would: the rig's prep loads it with debug prints on,
and the driver turns dynamic debug off and the repeat limit back to its
default before any workload.

`mxfs-caw` runs where the target honours COMPARE AND WRITE: SCST and the QNAP
do (above); DRBD does not, so `p-drbd` has no `mxfs-caw` row.
`mxfs-tcp-shared` is a two-party attachment, so it runs at two nodes only.

`fence_scsi` registers with `aptpl=1` because SCST takes the persistence
setting of the whole LUN from every PERSISTENT RESERVE OUT REGISTER: a
registration without it turns persistence off for every registrant. Between
rows, every reservation on the LUN is cleared, once, before any node starts the
row's stack; never between a GFS2 row's runs, because dlm_controld registers
each node's fence key when it starts and a clear after that leaves GFS2 nothing
to fence with. Each GFS2 row's `config.txt` records the keys and the
reservation it ran with (`FENCE_PR`).

`xfs` is a single-node reference: the ceiling of the device and path with no
cluster coordination. It is never the denominator of a scaling figure.

Durability is not identical across rows. All rows on a track write to the same
target with the same cache settings; they differ in when metadata reaches the
journal: XFS
and MeshXFS force the log on fsync, GFS2 forces its log when a lock moves to
another node, and OCFS2 commits every 5 seconds by default.

### Workloads

Each workload is a script under `wl/`; its parameters, job files and command
lines are kept with every run.

| id | definition | bound |
|---|---|---:|
| `fio-own` | each node its own 2 GiB file, written in full first (unmeasured, at most 240 s); seq write and read at 1 MiB, rand write and read at 4 KiB; O_DIRECT, libaio, iodepth 32, one job; 10 s ramp, 60 s measured | 900 s |
| `fio-own-buf` | `fio-own`'s random write and read without O_DIRECT, ending with fsync; the read phase follows the write phase at once and starts cold (fio drops the file's cache), and its buffered reads run one at a time | 600 s |
| `fio-shared-overlap` | one 16 GiB file, written in full first from node 1; every node 4 KiB random read/write (50/50) over the whole file; O_DIRECT; 60 s | 900 s |
| `fio-shared-stripe` | the same file; node k writes only within the k-th 1/N of it, 4 KiB random, time based (10 s ramp, 60 s measured, as the other fio phases); every block carries crc32c and is read back and verified as soon as its write completes | 600 s |
| `md-private` | mdtest, one rank per node, each in its own directory; create, stat, unlink of empty files. Create stops at 60 s (stonewall) or 1,000,000 items; its rate is mdtest's stonewall figure, what every rank had made when the stonewall expired over the stonewall's time, not the phase's rate, because past the stonewall mdtest has each lagging rank catch up to the leader alone. stat and unlink cover everything created; each phase ends with a timed sync | 900 s |
| `md-shared` | as `md-private`, every rank in one directory, distinct names; create and unlink only. In one directory the catch-up is uncontended creation: 8,215 files in 1.96 s on 2-node GFS2, against 1,640/s while both ranks created. A rank's stat of its own files there stays on its node (one DLM request per node in the whole phase on GFS2, under a second), the cache figure md-private's stat already measures | 900 s |
| `tree-untar-rm` | every node extracts linux-6.8 (83,411 files, zstd, from node-local RAM) into its own directory under one shared parent at once; each tree is counted from another node; every node unmounts and mounts again and drops its caches (the counts' readdirs update the atime of every directory they read, which on a clustered filesystem leaves the reader holding the owner's directory locks); then every node removes its tree at once, from that cold state | 1200 s |
| `tree-walk` | node 1 extracts one tree; every node unmounts and mounts again (dropping caches leaves a clustered filesystem's locks on node 1) and drops its caches; every node runs `find` at once, then `ls -lR` at once, each phase started together; `find` must count every file on every node | 900 s |
| `guests-<G>` | the Proxmox tracks only, and their only workloads, never in a default list (`wl/guests.sh`): the row's filesystem as a Proxmox directory storage named `<device>-<row>` (shared on two nodes); G full qcow2 clones of the source VM, one after another on the first node, each timed, spread over the nodes, all started, each answering ssh within 180 s; `first_write`: every guest writes its whole 1 GiB fio file once, all at one agreed second, timed and reported apart (the cost of a disk's first write: qcow2 cluster and filesystem extent allocation); then fio in every guest at once on those blocks (seq write and read at 1 MiB, rand write and read at 4 KiB, O_DIRECT, iodepth 32, 15 s ramp, 120 s measured: on p-drbd a shorter window caught a write-back burst, and then two replication rates alternating, in a different mix each row); on two nodes guest 1 live-migrated to the other node and back while it writes, each migration timed with the longest gap in its write log; a snapshot, its deletion and a vzdump backup of guest 1, timed. Any step's error, a guest not answering or a phase with no fio result fails the run | twice its measured wall, a line in G (`guests_bound` in `cmpbench.sh`) |

Every workload is bounded twice: on clyde, and on each node with a shorter
bound, so nothing runs on after the bound. A run that reaches its bound is
recorded as did-not-finish (DNF) with the bound, and shown that way in the
tables: it is a result. Nothing is deleted inside a measured window; leftovers
go with the next format.

The tree workloads read their source from the node's RAM (`/dev/shm`): most rig
VMs' 6 GiB roots have no room for it, and a local disk image would sit on one of
clyde's two benchmark disks and compete with the filesystem under test. The kernel
tree is a 172 MB zstd tarball; it takes that much of the VM's 4 GB while its
workload runs, on every row alike, and is deleted when the workload ends.

The fio workloads measure steady state (files written in full, then measured).
The metadata and tree workloads start cold: caches are dropped on every node
before every run. Runs follow one another with no idle time, as on a host serving
VMs. A 600 s idle before every measured run was tried and removed: the 870 EVO's
state at a run then depended on what the run before had written and how much of it
the drive had cleaned up while idle (fio-shared-overlap ran 36,808 IOPS after
fio-own-buf and 40,304 after itself), while with no idle two rows agreed on every
metric within 0.0–2.3%. Every timed span ends with its work durable: untar and rm
include a `syncfs`, and each mdtest phase ends with a sync inside its timing
(`-Y`), so no phase hands the next one its unwritten metadata. A working set
served from cache sits well inside the guests' memory: mdtest creates at most
1,000,000 items per rank, where 2,000,000 just about filled 4 GiB and stat's rate
then depended on reclaim. mdtest runs under Open MPI over ssh on the lock network, one
rank per node, so its phase barriers time every node together. ior and mdtest
4.0.0 are built from the upstream release tarball, kept with its checksum in
`ior/`.

### Validity check

A number is shown only from a run whose filesystem held up under it. This is not
an integrity test (that is `integrity/`); it only keeps a number measured on a
broken filesystem out of the tables:

- the workload's own check: fio verify on `fio-shared-stripe` (part of the job as
  qualified), cross-node file counts on the tree workloads (a count that comes up short
  or meets an error fails the run; one stopped by its own 90 s bound with no error leaves
  the run unfinished, DNF);
- every node's kernel log, read from a mark stamped before the run through the
  run's unmount and check, holds no filesystem shutdown, withdraw, corruption
  report, BUG, Oops, hung task or I/O error (a GFS2 node once withdrew in the
  unmount, a second after a check made before it had passed);
- after every run, the filesystem's own checker on the unmounted storage:
  `xfs_repair -n`, `tools/chk_mxfs -v`, `fsck.gfs2 -n`, `fsck.ocfs2 -fn`,
  `fsck.cetra`.

A failed run is listed with its reason under the tables; its numbers are not
shown.

### What each run keeps

`$BENCH_STATE/results/<track>/<row>/<N>n/<stamp>/` holds `driver.log`, `config.txt`
(format command, module or tool versions, mount options, LUN or DRBD state, each
guest's vCPUs and memory, the storage-vCPU layout and the pinning, KVM's switches and how
the host backs and maps each guest's memory), `hostmem_boot.txt` (that backing and mapping
right after the guests boot, which the 99% floor is checked against), `pin.log`,
`nodes.txt` and `cluster.txt` (node names, lock-network addresses, kernels),
`verdict.txt` (every run's check clean or not), and per workload and run `r<k>/`:
`gate.txt` (workload exit, kernel-log gate, filesystem check, any VOID or DEVIATION),
`mkfs.log`, `mount.<node>`, `umount.<node>`, `check.log`, `host.txt` (clyde's load, and each
guest's host backing and EPT mappings just before and after the run), `workload.log`, `bands.txt` (the
comparison with the previous row), the raw output (fio JSON and job files,
`mdtest.txt`, the tree steps' timings), each node's kernel log from the run's mark, and any matching
kernel-log lines; a deviation adds each node's kernel log and memory state.

### Statistics

One run is the result, as one run is what an administrator makes. A test earns that by
being qualified once: run twice, each run in a row of its own (`cmpbench/qualify.sh`), on
XFS on one node and on a clustered filesystem on two. Since every run on a VM track starts
from the saved guest (below), two full rows qualify every workload of a row at once, each
workload's run in them starting exactly as in a row of its own (`cmpbench/qualify_rows.sh`). A filesystem that voids its own runs
cannot qualify a test: GFS2 withdrew in its own unmount after three of five md-shared runs, so
md-shared is qualified on MeshXFS. A workload qualifies only from a run in both rows. A row starts its nodes from the guest saved for its filesystem (above),
and on a VM track so does every run in it: before each run after the first the guests are
powered off and started again from that saved guest, the LUN attached and pinned and the
stack started, as at the start of the row (`reset_nodes` in `cmpbench.sh`, ~35 s;
`CMPBENCH_RESTORE_EACH=0` runs a row's workloads back to back in one boot instead). So a
run starts exactly as its qualifying runs did, whatever ran before it: two runs inside one
fresh boot agreed to 0.1% on md-shared create while fresh boots differed by up to 6%, by
where each boot happened to put the kernel's and the filesystem's code. It also
keeps one filesystem's failure to itself: a withdrawn GFS2 mount hangs its unmount, and a
MeshXFS untar that outlived its bound left its mount busy, and in both the next run's
format found the device in use and the row ended there. On the physical pair, which is
never powered from here, a run that leaves a node unusable stops its row. Two runs that
disagree by more than 5% mean the test is broken and it is fixed, never repeated and
averaged; two that agree pass it. A run its filesystem voided (a withdraw, a failed check)
is no result and counts for nothing. The two runs' spread is the test's own noise on this
platform, kept in `cmpbench/bands.json` keyed to the platform lines of `config.txt`
(`cmpbench/bands.py`).

Every workload runs once per benchmark row, except fio-own-buf, which runs three times and
reports the mean of its passed runs (`cmpbench/report.py` `RUNS`, which `cmpbench.sh` and
`bands.py` read too). Its read phase is one buffered read at a time, so its rate is one over
the 870 EVO's own per-read latency, and that latency moved 70-100 us across five back-to-back
runs with nothing changed (5,088-6,034 IOPS, 17%): no harness setting decides it, so one run
of it is not a result. Such a workload is qualified the same way, two rows, with each row's
mean as that row's result.

Every row's result for a workload, of any filesystem, is compared with the newest earlier row
of the same track, filesystem and node count on the same platform in which that workload
passed (`bands.py prev`): one failed run leaves the rest of its row's runs good to judge
by. A move beyond the test's noise (at least 2%) is a deviation: that run fails, each
node's kernel log and memory state are kept beside it, and the row carries on with the
next workload. A failed test never stops the bench; only infrastructure does (a VOID run,
a failed reset). 1% was too tight: XFS fio-own rand_write moved 1.16% across four runs with
nothing changed, and a single run judged at 1% failed as often as it passed. A run with no earlier passed run, or on a platform
with no qualified band, is recorded as UNJUDGED. The tables give each run's value and the
worst node's p99 latency where the workload measures one.

`guests-*` has tables of its own, per track and metric: filesystems down (with their node
count, since XFS runs on one), guest counts across. Each cell is the sum over the guests of
first_write and the four steady-state phases (MiB/s for the sequential ones, IOPS for the random
ones, with the worst guest's p99), then the Proxmox operations in seconds: one full clone (the
mean over the guests' clones), boot to ssh, first_write's wall, each live migration and its
longest write gap, snapshot, snapshot deletion and backup. A guests-* run of the linked-clone
harness before 0.90.137 has no first_write phase; its guest I/O measured qcow2 overlay growth
over a template, and it reports nothing.

### Results

The Proxmox results are [`RESULTS.md`](RESULTS.md), generated by `cmpbench/report_page.py` from
`cmpbench/results_template.md` and the raw runs, and rebuilt by every release.

The numbers are in `bench/comparison.json`: every run (passed or not, with its gate verdict, DNF bound and every metric, aggregate and per node) and every cell's median, minimum, maximum, coefficient of variation and scaling efficiency. `bench/cmpbench/report.py --json --readme` writes it from `$BENCH_STATE/results/` and rewrites the median tables below from it.

<!-- cmpbench: start (written by bench/cmpbench/report.py from bench/comparison.json; edit the tool, not this table) -->

<!-- cmpbench: end -->

### What this benchmark is not

It is not an integrity test (`integrity/` is), and on the Proxmox tracks it is not a test of
host workloads: there the load is only guest VMs, one writer per disk image on a shared
datastore, as Proxmox runs it (the VM-datastore model, the guests-* workloads above).

## Publishing the results

`bench/RESULTS.md` is generated, never edited by hand. `bench/cmpbench/report_page.py` builds it
from `bench/cmpbench/results_template.md`: the template holds the page's text, and each marker
line in it becomes tables built from the data.

| Marker | Becomes | From |
|---|---|---|
| `<!-- results: boards -->` | MeshXFS against native XFS, per configuration and node count | the release boards (`tools/bench_report.py`: `data/criteria.json`, `data/release_table.json`, `data/release_builds.json`) |
| `<!-- results: speed v-sata -->` | the filesystem test: per node count an I/O table and a metadata-and-tree table | `$BENCH_STATE/results/v-sata/` |
| `<!-- results: tables p-drbd -->`, `p-qnap` | the Proxmox tracks: one table per guest count | `$BENCH_STATE/results/p-*/` |
| `<!-- results: runs <track> -->` | the dates, kernel and MeshXFS package of that track's runs | each run's `config.txt` |
| `<!-- results: asof -->` | the date of the newest run on the page | |

What reaches the page: for each track, filesystem, node count and workload, the newest invocation
that ran it, passed or not. Its passed runs give the number (the median, or the mean for a
workload in `report.py` `RUNS`); if none passed, the cell says DNF or failed, and an older pass
never stands in for it. A track's invocations from before `SINCE` (the harness its current rows
ran on) are left out, and a filesystem in `EXCLUDED` is kept off with the line given there. A
MeshXFS run counts only if its package is the one that track's benchmark rows run
(`MXFS_RELEASE`: 0.90.138 on `v-sata`, 0.90.134 on the pair), read from the run's own
`config.txt`: the defect work runs `cmpbench.sh` on the same VMs with development builds, and
those runs land in the same results store. When a track moves to a new MeshXFS release, change
`MXFS_RELEASE` with it. In
each table the best value of each column is bold (highest MiB/s, IOPS or ops/s, lowest seconds;
ties all bold, none when every row ties).

To publish:

1. Run the benchmarks: the release boards with `./run.sh <configuration> fio_perf fio_perf_vs_xfs`
   (above), the filesystem test and the Proxmox tracks with `cmpbench/cmpbench.sh` or a queue
   (`harness/queue.sh`).
2. `cmpbench/hostload.py <row directory>` says for each run of a row whether the lab host was quiet
   while it was measured. A LOADED run shared the host's CPUs with another program, so its number is
   not the filesystem's alone: `cmpbench/quiet_rerun.py` makes those runs again once the host is quiet.
3. `bench/cmpbench/report_page.py` prints the page; `--write` writes `bench/RESULTS.md`. Read
   it: a DNF or failed cell is a run to look at before it is published.
4. A release does the rest: `scripts/release.sh` writes the page on a build, and `--publish`
   refuses while the committed page differs from what the data says (`report_page.py --check`)
   or while a released configuration's board holds no passing result (`tools/release_text_check.py`
   through `tools/bench_report.py --check`). Commit the rewritten page and publish again.

The raw runs are on the lab host only (`~/.local/state/mxfs/bench`), so the page is generated
there. Text that changes goes in the template, which quotes no number from the tables: a number
written into the text goes stale the first time the page is rebuilt from newer runs.
