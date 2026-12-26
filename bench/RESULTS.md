# MeshXFS benchmark results

*Results as of 2026-12-25. Generated from the raw runs and the release boards by `bench/cmpbench/report_page.py`; edit `bench/cmpbench/results_template.md`, not this file.*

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

<!-- bench_report: start (written by tools/bench_report.py from the release boards; edit the tool, not this table) -->
#### Shared SAN LUN, single path

| Nodes | Sequential write | Sequential read | Random write | Random read | Measured |
|---:|---:|---:|---:|---:|:---|
| 2 | 526 MiB/s (102%) | 912 MiB/s (169%) | 74,136 IOPS (157%) | 78,716 IOPS (176%) | 0.90.138, 2026-12-25 |
| 4 | 749 MiB/s (146%) | 580 MiB/s (107%) | 93,820 IOPS (199%) | 124,384 IOPS (279%) | 0.90.138, 2026-12-25 |
| 8 | 576 MiB/s (112%) | 1,129 MiB/s (209%) | 160,013 IOPS (339%) | 202,431 IOPS (454%) | 0.90.138, 2026-12-25 |
| 16 | 2,757 MiB/s (539%) | 600 MiB/s (111%) | 285,129 IOPS (605%) | 296,810 IOPS (666%) | 0.90.138, 2026-12-25 |

#### Shared 4K-native SAN LUN (4096-byte blocks), single path

| Nodes | Sequential write | Sequential read | Random write | Random read | Measured |
|---:|---:|---:|---:|---:|:---|
| 2 | 502 MiB/s (98%) | 612 MiB/s (113%) | 61,788 IOPS (118%) | 62,077 IOPS (132%) | 0.90.138, 2026-12-25 |

#### Shared SAN LUN, multipath

| Nodes | Sequential write | Sequential read | Random write | Random read | Measured |
|---:|---:|---:|---:|---:|:---|
| 2 | 535 MiB/s (105%) | 662 MiB/s (146%) | 54,582 IOPS (161%) | 59,796 IOPS (162%) | 0.90.138, 2026-12-25 |
| 4 | 1,021 MiB/s (202%) | 928 MiB/s (204%) | 103,215 IOPS (305%) | 142,848 IOPS (387%) | 0.90.138, 2026-12-25 |
| 8 | 696 MiB/s (137%) | 570 MiB/s (125%) | 116,291 IOPS (344%) | 138,194 IOPS (375%) | 0.90.138, 2026-12-25 |
| 16 | 1,357 MiB/s (268%) | 1,770 MiB/s (390%) | 203,994 IOPS (603%) | 272,656 IOPS (740%) | 0.90.138, 2026-12-25 |

#### Shared LUN over the TCP lock network, single path

| Nodes | Sequential write | Sequential read | Random write | Random read | Measured |
|---:|---:|---:|---:|---:|:---|
| 2 | 538 MiB/s (105%) | 703 MiB/s (130%) | 73,230 IOPS (147%) | 73,645 IOPS (174%) | 0.90.138, 2026-12-25 |
| 4 | 537 MiB/s (105%) | 684 MiB/s (126%) | 95,484 IOPS (192%) | 110,662 IOPS (261%) | 0.90.138, 2026-12-25 |
| 8 | 767 MiB/s (150%) | 569 MiB/s (105%) | 191,246 IOPS (385%) | 219,369 IOPS (518%) | 0.90.138, 2026-12-25 |
| 16 | 2,197 MiB/s (429%) | 1,660 MiB/s (307%) | 273,768 IOPS (552%) | 396,724 IOPS (938%) | 0.90.138, 2026-12-25 |

#### Shared 4K-native LUN (4096-byte blocks) over the TCP lock network, single path

| Nodes | Sequential write | Sequential read | Random write | Random read | Measured |
|---:|---:|---:|---:|---:|:---|
| 2 | 457 MiB/s (89%) | 631 MiB/s (117%) | 65,152 IOPS (127%) | 66,489 IOPS (148%) | 0.90.138, 2026-12-25 |

#### Shared LUN over the TCP lock network, multipath

| Nodes | Sequential write | Sequential read | Random write | Random read | Measured |
|---:|---:|---:|---:|---:|:---|
| 2 | 544 MiB/s (113%) | 733 MiB/s (249%) | 60,938 IOPS (191%) | 67,766 IOPS (193%) | 0.90.138, 2026-12-25 |
| 4 | 522 MiB/s (108%) | 973 MiB/s (330%) | 88,515 IOPS (278%) | 131,820 IOPS (376%) | 0.90.138, 2026-12-25 |
| 8 | 781 MiB/s (162%) | 627 MiB/s (213%) | 182,490 IOPS (574%) | 227,630 IOPS (650%) | 0.90.138, 2026-12-25 |
| 16 | 2,145 MiB/s (446%) | 1,251 MiB/s (425%) | 190,460 IOPS (599%) | 244,159 IOPS (698%) | 0.90.138, 2026-12-25 |
<!-- bench_report: end -->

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

*Runs: 2026-11-02 to 2026-12-25 · kernel 6.8.0-101-generic · MeshXFS 0.90.138*

### 2 nodes

#### I/O

| Filesystem | Seq write MiB/s | Seq read MiB/s | Rand write IOPS | Rand read IOPS | Buffered rand write IOPS | Buffered rand read IOPS | Shared file read IOPS | Shared file write IOPS | Striped file write IOPS |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| XFS (1 node) | **513** | **540** | 59,061 | 58,159 | 74,645 | 5,522 |  |  |  |
| MeshXFS CAW | 506 | **540** | 84,034 | **82,626** | 93,297 | 9,882 | 19,339 | 19,318 | 21,306 |
| MeshXFS TCP | 506 | **540** | 82,766 | 81,346 | **94,441** | 10,300 | 18,865 | 18,853 | 20,086 |
| GFS2 | 501 | **540** | **84,525** | 81,853 | 94,395 | 10,141 | **37,056** | **37,012** | **42,954** |
| OCFS2 | 506 | 539 | 84,232 | 81,042 | 86,610 | **10,689** | 763 | 758 | 852 |

#### Metadata and trees

| Filesystem | Create/s own dir | Stat/s own dir | Unlink/s own dir | Create/s shared dir | Unlink/s shared dir | Untar s | rm -r s | find s | ls -lR s |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| XFS (1 node) | **37,760** | **353,712** | **46,559** |  |  | **9.2** | **4.7** | **0.9** | **1.5** |
| MeshXFS CAW | 808 | 627 | 379 | 80 | 183 | 381 | 396 | DNF | DNF |
| MeshXFS TCP | 1,776 | 2,658 | 1,479 | 286 | 650 | DNF | DNF | 23.0 | 152 |
| GFS2 | 9,963 | 184,821 | 41,781 | failed | failed | 30.1 | 34.5 | 5.5 | 43.9 |
| OCFS2 | 3,537 | 284,465 | 20,748 | **486** | **719** | 70.3 | 69.6 | 5.3 | 74.3 |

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

*Runs: 2026-11-03 · kernel 7.0.14-24-pve · MeshXFS 0.90.134*

#### 2 guests

| Filesystem | Seq write MiB/s | Seq read MiB/s | Rand write IOPS | Rand read IOPS | First write s | Clone s | Boot s | Migrate s | Snapshot s | Backup s |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| XFS (pve1 only) | 112 | 272 | **18,804** | 50,680 | 24.6 | **38.2** | 25.4 |  | 1.5 | 24.2 |
| MeshXFS TCP | 209 | 795 | 13,342 | **135,190** | 16.9 | 38.7 | 25.5 | 12.2 | 1.5 | 24.2 |
| OCFS2 (aio=native) | **210** | **798** | 16,361 | 123,006 | **14.9** | 52.2 | **14.1** | **11.5** | 1.5 | **23.1** |

#### 4 guests

| Filesystem | Seq write MiB/s | Seq read MiB/s | Rand write IOPS | Rand read IOPS | First write s | Clone s | Boot s | Migrate s | Snapshot s | Backup s |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| XFS (pve1 only) | 112 | 272 | 13,260 | 50,145 | 43.4 | 41.6 | 31.0 |  | **1.5** | 24.2 |
| MeshXFS TCP | **202** | 793 | 21,232 | 141,339 | **27.2** | **37.5** | 30.8 | 12.4 | 1.6 | 24.4 |
| OCFS2 (aio=native) | 195 | **797** | **22,591** | **147,942** | 27.6 | 58.3 | **19.3** | **11.3** | **1.5** | **22.9** |

#### 8 guests

| Filesystem | Seq write MiB/s | Seq read MiB/s | Rand write IOPS | Rand read IOPS | First write s | Clone s | Boot s | Migrate s | Snapshot s | Backup s |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| XFS (pve1 only) | 112 | 271 | 14,963 | 49,056 | 79.5 | 45.1 | 33.5 |  | **1.5** | 24.3 |
| MeshXFS TCP | **201** | **790** | 28,319 | 142,190 | **51.9** | **40.2** | 40.0 | **12.1** | 1.6 | 24.1 |
| OCFS2 (aio=native) | 194 | 788 | **30,126** | **146,633** | 52.6 | 57.7 | **31.0** | 12.2 | **1.5** | **23.8** |

### QNAP track: the shared iSCSI LUN

A QNAP TS-231P iSCSI LUN (128 GiB, write-through) over the same 1 GbE network. Its link caps
sequential throughput for every filesystem, and its own random-write rate moves 26% from run to
run, so the random-I/O columns do not separate these filesystems. CetraFS runs raw disk images,
as its Proxmox plugin sets it up, and Proxmox has no snapshots of a raw image on a directory
storage, so its Snapshot column is empty.

*Runs: 2026-11-03 to 2026-11-05 · kernel 7.0.14-24-pve · CetraFS 0.9.4, MeshXFS 0.90.134*

#### 2 guests

| Filesystem | Seq write MiB/s | Seq read MiB/s | Rand write IOPS | Rand read IOPS | First write s | Clone s | Boot s | Migrate s | Snapshot s | Backup s |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| XFS (pve1 only) | 110 | 112 | **723** | 1,063 | 24.9 | **36.8** | 43.6 |  | 1.5 | 63.9 |
| MeshXFS CAW | **112** | 112 | 715 | 1,074 | **24.6** | 37.0 | 34.2 | 13.2 | 1.5 | 51.2 |
| MeshXFS TCP | **112** | 112 | 715 | 1,072 | 25.7 | 37.0 | 35.5 | 16.1 | 1.5 | 47.9 |
| GFS2 | **112** | 112 | 679 | 1,004 | 30.4 | 44.3 | 42.4 | 14.9 | 1.5 | **46.1** |
| OCFS2 (aio=native) | **112** | **113** | 721 | **1,097** | 24.9 | 53.2 | 25.2 | **11.1** | **1.4** | **46.1** |
| CetraFS (raw disks) | **112** | 112 | 719 | 1,044 | 24.8 | 48.5 | **23.6** | 14.4 |  | 56.3 |

#### 4 guests

| Filesystem | Seq write MiB/s | Seq read MiB/s | Rand write IOPS | Rand read IOPS | First write s | Clone s | Boot s | Migrate s | Snapshot s | Backup s |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| XFS (pve1 only) | 111 | 111 | 668 | 1,081 | 46.5 | 41.2 | 55.7 |  | 1.5 | 63.9 |
| MeshXFS CAW | **113** | **112** | 655 | 1,053 | 45.9 | **39.0** | 42.8 | 15.5 | **1.4** | 47.9 |
| MeshXFS TCP | **113** | **112** | 653 | **1,087** | 46.9 | **39.0** | 43.8 | 11.5 | 1.5 | 48.8 |
| GFS2 | 111 | **112** | 600 | 1,001 | 53.9 | 48.9 | 47.0 | 11.9 | 1.5 | 47.0 |
| OCFS2 (aio=native) | **113** | **112** | 657 | 1,024 | **45.1** | 59.2 | 35.1 | **11.1** | 1.5 | **45.9** |
| CetraFS (raw disks) | 112 | **112** | **671** | 1,007 | 45.9 | 48.3 | **34.2** | 14.3 |  | 56.4 |

#### 8 guests

| Filesystem | Seq write MiB/s | Seq read MiB/s | Rand write IOPS | Rand read IOPS | First write s | Clone s | Boot s | Migrate s | Snapshot s | Backup s |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| XFS (pve1 only) | 108 | 108 | 616 | 852 | 88.6 | 43.3 | 98.4 |  | 1.5 | 66.2 |
| MeshXFS CAW | 114 | 112 | 643 | 999 | 83.7 | **39.6** | 72.8 | 15.2 | 1.5 | 48.5 |
| MeshXFS TCP | 113 | 112 | 620 | **1,122** | **83.1** | 39.8 | 72.1 | 13.2 | **1.4** | 47.8 |
| GFS2 | **118** | 111 | 583 | 1,112 | 108 | 56.7 | 72.9 | 11.6 | **1.4** | **46.1** |
| OCFS2 (aio=native) | 108 | 102 | 632 | 789 | 86.0 | 59.5 | 61.3 | **11.2** | **1.4** | 48.0 |
| CetraFS (raw disks) | 113 | **113** | **656** | 945 | 83.3 | 49.2 | **60.3** | 11.3 |  | 56.8 |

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
