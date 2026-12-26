# MeshXFS benchmark results

<!-- results: asof -->

Three benchmarks, each on its own hardware; their results are never put on one scale. What
each one measures, on what, and how is in [`README.md`](README.md):

1. **MeshXFS against native XFS:** every released shared-LUN configuration, measured by the
   release boards on the lab's virtual-machine rig.
2. **The filesystem test:** XFS, MeshXFS, GFS2 and OCFS2 running the same file, metadata and
   tree workloads on the same storage.
3. **Proxmox VE:** virtual machines whose disks live on XFS, MeshXFS, GFS2, OCFS2 or CetraFS,
   on two physical Proxmox hosts.

Every number comes from a run that passed its checks: a clean kernel log on every node and the
filesystem's own fsck afterwards. Bold marks the best value in each column of each table:
highest MiB/s, IOPS or operations per second, lowest seconds. Ties are all bold; a column where
every filesystem ties has none. Each cell is the newest run of that workload: **DNF** means it
did not finish within its time bound, **failed** that it failed its checks. Neither has a
number, and an older passing run never stands in for it.

## MeshXFS against native XFS

Every node runs the same fio workloads at once on its own file on the shared MeshXFS mount:
sequential write and read at 1 MiB, random write and read at 4 KiB, O_DIRECT, queue depth 32.
Each figure is the whole cluster's throughput, summed over its nodes; the percentage beside it
is that sum against native XFS mounted on one node, on the same LUN, over the same path. The
nodes are KVM virtual machines on one host, sharing an iSCSI LUN served from that host. The
method is in [`README.md`](README.md#what-is-measured).

<!-- results: boards -->

## The filesystem test: XFS, MeshXFS, GFS2, OCFS2

The cluster's nodes are virtual machines on one host (3 vCPUs and 4 GiB each), sharing an
iSCSI LUN on a Samsung 870 EVO SATA SSD over an isolated storage network; the lock traffic
runs on a network of its own. XFS runs on one node, the storage's speed with no cluster
coordination, and appears in every node count's tables as that reference. The workloads are
defined in [`README.md`](README.md#workloads):

| Column | What it measures | Better |
| --- | --- | --- |
| Seq write / read MiB/s, Rand write / read IOPS | each node its own 2 GiB file: 1 MiB sequential and 4 KiB random, O_DIRECT, queue depth 32, 60 s measured, summed over the nodes | higher |
| Buffered rand write / read IOPS | the same random phases through the page cache, ending with fsync; the mean of three runs | higher |
| Shared file read / write IOPS | every node 4 KiB random reads and writes over one shared 16 GiB file | higher |
| Striped file write IOPS | the same file, each node writing only its own slice, every block verified | higher |
| Create/s, Stat/s, Unlink/s own dir | mdtest, one rank per node, each in its own directory | higher |
| Create/s, Unlink/s shared dir | mdtest, every rank in one shared directory | higher |
| Untar s, rm -r s | every node extracts the Linux 6.8 tree (83,411 files) into its own directory at once, then removes it, from cold caches | lower |
| find s, ls -lR s | every node walks one shared tree at once, from cold caches | lower |

<!-- results: runs v-sata -->

<!-- results: speed v-sata -->

## Proxmox VE: virtual machines on a shared filesystem

Two physical Proxmox VE 9 hosts (pve1, pve2), each on one 1 GbE NIC that carries storage,
replication and migration. The filesystem is mounted on both as a shared Proxmox directory
storage, and the load is guest VMs whose disks are files on it, with 2, 4 and 8 guests running
at once, split evenly between the hosts. XFS runs on pve1 only. The scope, setup and steps of a
run are in [`README.md`](README.md#the-proxmox-ve-benchmark).

The I/O columns are measured by fio inside the guests, all guests at once, and summed across
them. The time columns are Proxmox operations timed from the host.

| Column | What it measures | Better |
| --- | --- | --- |
| Seq write MiB/s | Sequential writes, 1 MiB blocks, queue depth 32, O_DIRECT, on a 1 GiB file in each guest; 15 s warm-up, then 120 s measured | higher |
| Seq read MiB/s | The same, reading | higher |
| Rand write IOPS | Random writes, 4 KiB blocks, queue depth 32, same file and window | higher |
| Rand read IOPS | Random reads, 4 KiB blocks, queue depth 32 | higher |
| First write s | Time for every guest to write its whole 1 GiB file once, all starting together: the cost of a new disk's first write (qcow2 and filesystem allocation) | lower |
| Clone s | `qm clone --full` of the 16 GiB Ubuntu source VM onto the filesystem; the mean across the guests | lower |
| Boot s | All guests started together, until the last one answers ssh | lower |
| Migrate s | Live migration of guest 1 to the other host while it writes (4 KiB random, queue depth 8); two-host filesystems only | lower |
| Snapshot s | `qm snapshot` of guest 1; the median of five | lower |
| Backup s | `vzdump` of guest 1 in snapshot mode with zstd, to the host's local disk; the median of three | lower |

### DRBD track: the hosts' own SSDs

Dual-primary DRBD over each host's Samsung 850 EVO SSD, replicated over the 1 GbE link. XFS's
guests share one host's link and disk. GFS2, MeshXFS CAW and CetraFS do not run on DRBD
(Findings).

<!-- results: runs p-drbd -->

<!-- results: tables p-drbd -->

### QNAP track: the shared iSCSI LUN

A QNAP TS-231P iSCSI LUN (128 GiB, write-through) over the same 1 GbE network. Its link caps
sequential throughput for every filesystem, and its own random-write rate moves 26% from run to
run, so the random-I/O columns do not separate these filesystems. CetraFS runs raw disk images,
as its Proxmox plugin sets it up, and Proxmox has no snapshots of a raw image on a directory
storage, so its Snapshot column is empty.

<!-- results: runs p-qnap -->

<!-- results: tables p-qnap -->

### Findings

**OCFS2 needs `aio=native` on Proxmox 9.** With Proxmox's default `aio=io_uring`, OCFS2 guests on
DRBD could not boot: every direct I/O to their disks failed with EIO (`ocfs2_dio_end_io: Direct IO
failed, bytes = -5`), on both of OCFS2's cluster stacks (o2cb and the DLM user stack). On the QNAP
the same path logged about 325 EAGAIN errors (-11) per run, which QEMU retried. With the guest
disks on `aio=native` the guests booted and ran with a clean kernel log.

**Not every filesystem runs on DRBD.** GFS2 needs a fence device; DRBD has no SCSI reservations
for `fence_scsi`, and no SBD or IPMI fencing is set up here. MeshXFS CAW and CetraFS need SCSI
COMPARE AND WRITE, which DRBD does not provide. Those run on the QNAP only.

**XFS clones are larger.** A full clone takes 6.6 GiB on XFS against 4.4 GiB on every other
filesystem: QEMU sets a 1 MiB extent-size hint on an image it creates on XFS, so each 64 KiB qcow2
cluster written allocates a whole 1 MiB extent. That is what a Proxmox directory storage on XFS
gets by default.

**The QNAP limits what it can measure.** Its raw LUN gave 26% different random-write rates run to
run (2,618 to 3,296 IOPS), so its random-I/O numbers carry that noise.

### Reproducibility

Reads, clones, snapshots and backups repeat within a few percent; writes and boots still move
between runs, by up to 8% and 22%. Measured on 2026-11-03 as the spread between two complete runs
of the same filesystem on the DRBD track:

| Metric | XFS (one host) | MeshXFS TCP (two hosts) |
| --- | --- | --- |
| Sequential and random read | 0.0-0.8% | 0.1-0.5% |
| Random write | 0.7% (G=2), 0.7% (G=4), 5.5% (G=8) | 0.1% (G=2), 0.5% (G=4), 6.4% (G=8) |
| Sequential write | 0.1-0.6% | 0.5-8.4% |
| First write | 0.1-9.5% | 0.5-6.7% |
| Clone, snapshot, backup | 0.0-6.2% | 0.0-3.5% |
| Boot to ssh | 0.0-11% | 6.7-22% |
| Live migration (one sample) | n/a | 0.9-9.3% |

The write spread comes from the hosts' one 1 GbE link: DRBD replication alternates between
108 MB/s and 54 MB/s for stretches of 4-30 s, and a run's write rate depends on how much of each
it caught. The 120 s measured window averages most of it out. Boot time is the guests' own boot
and DHCP. A single-run difference smaller than these spreads is not a difference between
filesystems. The QNAP track was not qualified: its raw LUN alone moves 26% run to run.

## Sources

- Every run's raw output (fio JSON, mdtest output, tree timings, Proxmox task logs, kernel logs,
  fsck output, the run's configuration record) is kept on the lab host under
  `~/.local/state/mxfs/bench/results/<track>/<filesystem>/<nodes>/<run>/`; the release boards
  in `data/criteria.json`.
- The workloads are `bench/cmpbench/wl/` and `tests/suite/fio_perf.sh`; the method is
  [`README.md`](README.md).
- This page is generated by `bench/cmpbench/report_page.py` from
  `bench/cmpbench/results_template.md`, and rebuilt by every release.
