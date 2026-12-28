# MeshXFS Roadmap

What MeshXFS 1.0 is, the work that gets there, in order, and what comes after
it. An item leaves this file when it is done, and the `CHANGELOG.md` entry for
that version records it. Design lives in `docs/`, broken things live in the
defect queue (`tools/defects.py`), and platforms live in `data/platforms.json`
(`tools/platforms.py`).

## What 1.0 is

MeshXFS 1.0 is the release an administrator can put general-purpose production
data on, keep for years, and run through failures and upgrades without help from
its developers.

It builds on what every release already passes: the cluster suite at 2, 4, 8 and
16 nodes on both lock managers, the integrity suite, the failure tests, and the
release packages installed on every released platform (`README.md`, "How a
release is validated").

How the work is run:

- **1.0 ships when every item in Phases 1 to 4 is done**, except the two speed
  items (1 and 11). Speed is always worked on and never holds a release.
- **The phases run in order.** Items within a phase can overlap. Phases carry no
  dates. Phase 1 ships as 0.91; each later phase gets its version when it starts.
- **Releases on the way to 1.0 keep today's bar:** no open defect that can lose
  data, or crash, hang or shut down a node (`docs/release-process.md`).
- **Speed has one yardstick per cluster size:** native XFS on one node; GFS2 and
  OCFS2 at the same node count, on the same storage, for a cluster.

## Phase 1: Discovery

What these six find sets the size of everything after them, so they come first.
Anything found that can lose data, or crash, hang or shut down a node, is fixed
before 0.91 ships, as for every release. The rest goes into the defect queue for
item 7.

1. **Fast `stat`.** Measure what one `stat` costs on each lock manager when no
   other node is using the file: lock requests, messages, storage I/O and inode
   re-reads. `tools/defects.py show D-0-90-135-MDTEST-PRIVATE-STAT` has the
   first comparison to run. A coherency fix is never traded for speed.
   **Done when** that `stat` is answered from the node's own memory, with no lock
   request and no storage I/O, and every coherency test still passes.
2. **Lock checking (lockdep).** Run the cluster suite, the failure tests and the
   integrity suite on a kernel that checks the order and context of every lock,
   on both lock managers. lockdep switches itself off at its first report, from
   any driver. **Done when** a full run on each lock manager reports nothing and
   ends with lockdep still on.
3. **Memory checking (KASAN).** The same runs on a kernel that checks every
   memory access, started with `kasan_multi_shot` so that it prints every report
   and not only the first. **Done when** a full run on each lock manager reports
   nothing.
4. **xfstests on one node.** Run the `generic` tests and the `xfs` tests that
   apply (`docs/test-plan.md`, T-07-02). A test is excluded only when it needs a
   feature MeshXFS does not offer, never because it fails, and the tree lists
   each exclusion with its reason. **Done when** every other test has passed or
   has a record in the defect queue.
5. **xfstests in a cluster.** The same tests with a second node mounted, then
   with that node working in the same filesystem. **Done when** every result
   matches the one-node run, or the difference has a record in the defect queue.
6. **Module parameters, classified.** Each one is an administrator setting, a
   tuning setting, an internal constant, a development or fault-injection
   switch, or obsolete. **Done when** the tree records a class for every
   parameter and the build refuses one that has none.

A kernel built for items 2 and 3 runs several times slower than a release
kernel. Those runs take their time limits from native XFS on the same kernel,
set the node-death timers to match, and never grade a release.

## Phase 2: Correctness and completeness

7. **Resolve what Phase 1 left in the defect queue.** **Done when** each of those
   records has left it, fixed and verified or disproved.
8. **POSIX ACLs.** Add ACL support to the module. A node drops its cached ACL
   when it gives up the file's lock, so a permission removed on one node is
   refused on every node. **Done when** the xfstests ACL tests pass, and a
   cross-node test passes on both lock managers.
9. **The POSIX contract.** Publish what MeshXFS guarantees between nodes (file
   locks, `mmap`, append, rename, deleted files still open, `fsync`) and which
   XFS features it leaves out. **Done when** `mxfs(5)` states it, each guarantee
   names the test behind it, and asking for a feature that is left out gets a
   clear refusal.
10. **Large volumes.** Qualify 1, 4, 16, 64 and 100 TB: thin-provisioned LUNs
    for geometry and addressing, dense fills at the sizes the lab's disks hold.
    Each size covers:
    - format, mount on every node, the cluster and integrity suites, and
      `chk_mxfs`;
    - a node's death and its recovery, and growing to the next size;
    - allocation across distant allocation groups and near the end of the
      volume, large inode numbers, large sparse files, and millions of files;
    - filling past 95% and draining, repeatedly;
    - mount, recovery and check times, and how the lock tables scale.

    **Done when** every size passes on both lock managers.
11. **Metadata and small-file speed.** Create, `stat`, delete, tree extraction, `find`,
    `ls -lR`, `rsync` and kernel builds. The benchmark gains a one-node MeshXFS
    row, so the filesystem's own cost and the cluster's cost are separate
    numbers. **Done when** MeshXFS is within 2x of native XFS on one node, and
    level with GFS2 and OCFS2 at the same node count.
12. **Applications.** A Linux kernel build on every node at once, Git, SQLite
    shared between nodes, PostgreSQL and MariaDB through a power cut, Samba with
    ACLs, and NFS export. **Done when** each has a repeatable test in the tree
    and passes it.

## Phase 3: Production engineering

13. **Cluster status and diagnostics.** `mxfs_admin status` shows the volume,
    its lock manager and protocol, every node with its journal, heartbeat and
    fencing state, and any recovery in progress. Lock and wait details,
    statistics, and `mxfs_admin diagnose`, which collects a support bundle,
    follow it. Text for people, JSON for tools. **Done when** every state the
    failure tests produce can be told from this output without the kernel log.
14. **Production module.** The shipped module has administrator and tuning
    parameters only, all documented and fewer than 50. Development and
    fault-injection switches exist only in development builds. **Done when** the
    release verification passes on that module: the build that is tested is the
    build that is published.
15. **Compatibility contract.** What 1.x promises about upgrades, in the table
    below. **Done when** every line has a test that passes, and the README
    states the contract.
16. **Kernel tracking.** Build checks run on a schedule against the released
    platforms' current kernels, newly published distribution and Proxmox
    kernels, and upstream release candidates. **Done when** a new kernel is
    checked without anyone asking, and the README names the first MeshXFS
    release for each kernel.
17. **Lock network requirements.** The setup guides give the locks a private
    network between the nodes, with its ports, firewall rules and `peers=` list.
    **Done when** they do, and a test shows that hosts outside the list, and
    malformed messages, are refused.
18. **Clones and restores.** `mxfs_admin` gives a LUN clone or a restored
    snapshot a new identity, so it can be mounted beside the original. Backup,
    restore and moving a volume to replacement hardware are documented.
    **Done when** each procedure has been carried out from its document.
19. **Administrator documentation.** Man pages that match the release, and
    guides for general-purpose and Proxmox deployment, choosing a lock manager,
    multipath, failure behaviour, durability, tuning, upgrades, backup and
    recovery, and troubleshooting. **Done when** an administrator new to MeshXFS
    builds a working cluster from the documents alone, within 15 minutes of the
    storage being attached.

The compatibility contract of item 15:

| Case | What 1.x promises |
|---|---|
| Upgrade to a release with the same protocol | one node at a time, with the cluster serving |
| Upgrade to a release with a new protocol or volume format | a documented offline upgrade |
| Upgrade interrupted part-way | can be finished or run again |
| Return to a compatible release | supported and tested |
| Return to an incompatible release | refused |
| An incompatible node tries to join | refused before it can write |

Any change to the protocol or the volume format lands before Phase 4, so 1.x
starts from a settled one.

## Phase 4: Release qualification

20. **Freeze** features, volume format and lock protocol. Only fixes go in after
    this.
21. **Seven-day endurance run.** Two clusters side by side, one on each lock
    manager: mixed data and metadata work, its integrity checked throughout,
    while nodes die and return, networks and paths are interrupted, memory runs
    short, and the volume fills and drains. It is run for 1.0; other releases
    keep the usual verification of about 12 hours. **Done when** seven days pass
    with no data error, crash, hang or growth in memory use.
22. **Full release verification** on the frozen build, with items 2 to 5
    repeated on the same source. **Done when** the release gate passes and those
    runs are clean.
23. **Release candidate.** Published for administrators to run on their own
    storage arrays, networks and kernels. **Done when** 30 days pass without a
    confirmed report of lost data, a crash or a hang.
24. **Publish 1.0**, with its qualification results, supported configurations
    and compatibility contract.

## After 1.0

- **Larger clusters:** 32 nodes, with node-death timing measured at that size.
- **An authenticated lock network.**
- **Rolling upgrades across protocol versions.**
- **4K-native LUNs** at 4, 8 and 16 nodes, and over multipath.
- **Physical hardware qualification:** storage arrays, Fibre Channel, SAS, and
  10 and 25 GbE networks.
- **Passthrough disks** (the `pass` attachment) in the release matrix.
- **NVMe:** fencing by NVMe reservations, NVMe-oF as a fabric, and the
  `disk/fused` lock method. The first step is finding out whether the lab can
  test it.
- **More lock methods:** `net/server`, `disk/reserve`, `disk/pr` and
  `disk/paxos`, described in `docs/attachment-methods.md`.
- **One interface for every fencing method** (`docs/fencing.md`), so power,
  hypervisor, cloud and NVMe fencing plug in the same way. A design review comes
  first, because it changes recovery.

Outside this plan: a graphical interface, an RDMA lock transport, a built-in
Prometheus exporter, native replication and snapshots, and stretched clusters.
