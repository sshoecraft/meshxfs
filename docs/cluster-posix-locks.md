# Cluster-wide flock, POSIX and OFD locks

A lock an application takes on a file of a MeshXFS mount must exclude a process on any node, as
it does on one machine. The VFS keeps flock, POSIX (`fcntl F_SETLK/F_SETLKW/F_GETLK`, `lockf`)
and OFD (`F_OFD_*`) locks in lists hanging off the in-core inode, so without a cluster handler a
lock held on one node excludes nothing on another: two nodes each hold one "exclusive" lock and
both update what it guards. The file operations' `.flock` and `.lock` are the cluster handlers.

flock and POSIX locks are separate namespaces, as on Linux; a flock never conflicts with a POSIX or
OFD lock.

## flock: one resource per inode, held at the node's strongest mode

`MXFS_LTYPE_FLOCK`, one resource per inode (`pal/linux/xfs_file.c`, `xfs_file_flock`). A node holds
it PR while any of its open files holds `LOCK_SH`, EX while one holds `LOCK_EX`. Exclusion among
one node's own open files stays the VFS's (`locks_lock_file_wait`); the resource excludes the
other nodes. This is exact for flock, whose locks are whole-file and owned per open file
description.

- **Local first, then the node's grant.** A lock is granted in the VFS's list, then the node's
  grant is raised to cover it, by one no-queue attempt. A raise from PR to EX releases the PR and
  acquires EX afresh: the local EX proves no `LOCK_SH` holder is left on this node, and an upgrade
  in place would deadlock two nodes converting at once.
- **One step at a time per inode** (`busy`). An unlock marks the inode busy before its local
  removal, so a local waiter the removal lets in finds it busy and raises from what the unlock
  left, never from the grant the unlock is about to release.
- **One operation at a time per open file**, as flock owns its locks per open file description: a
  thread sharing the file never reads "held already" off a local grant whose raise is still in
  flight, or failed and is about to be undone. Close's unlock (`FL_CLOSE`) never gives way to a
  signal; an explicit `LOCK_UN` gives way only to a fatal one.
- **Waiting on another node** is a loop of single no-queue attempts with a jittered backoff up to
  64 ms and a signal check each round. The local grant is undone after each failed attempt, so a
  waiter holds nothing while it sleeps. Never the lock layer's bounded wait and never a revoke: an
  application may hold a flock for days, and a no-queue loser leaves nothing on the resource.
- **Conversions** (`LOCK_SH` to `LOCK_EX` on one open file) are an unlock then a lock, which is
  Linux's own non-atomic conversion: a failed `LOCK_NB` conversion leaves the file holding nothing.
- The switch `cluster_flock` (set at load only) selects this path; at 0 every request goes to the
  VFS's list alone.

## POSIX and OFD: a table of each node's lock records

A node-level proxy cannot carry POSIX semantics: `F_GETLK` must report the actual conflicting
range, type and pid, two nodes' locks on disjoint bytes must not conflict (QEMU holds read locks on
single bytes of an image and probes others with `F_OFD_GETLK`), and a failed upgrade must keep the
owner's read lock. So each node publishes its records, and a request is checked against every
other node's.

### What a node publishes

Only node S writes node S's records. A node's records for an inode are its VFS lock list for that
inode (`i_flctx->flc_posix`: every local owner, POSIX and OFD, already merged and split by the
VFS), written whole each time it changes. Two nodes are always different owners, so no owner
identity crosses nodes: same-node conflicts, merge and split, OFD versus POSIX close rules and
local deadlock detection stay in `posix_lock_file`. A record is {inode number, inode generation,
start, end, pid, read or write, POSIX or OFD}.

### The table and its mutex

Records are kept in 512-byte units per node and per bucket (a bucket is a hash of the inode
number, 1024 of them), each unit stamped with its writer's heartbeat slot, the slot's incarnation
(`epoch`), the volume's generation, a write sequence and a CRC; a bucket's units beyond the first
form a chain of the writer's own spare units. A chain is rewritten copy-on-write: the new units are
written before the head that names them, and the old chain's spares are freed only after the head
is down, so a reader holding the mutex sees the old chain or the new one whole.

Each bucket has a mutex, `MXFS_LTYPE_PLOCK` (res.ino = the bucket's index), taken by no-queue
attempts: EX to check and rewrite this node's records, PR to read them for `F_GETLK`, held for a
few I/Os and never across a wait for an application's lock. The lock layer's holder is the node,
so this node's own threads are serialized beside it, one operation per (mount, bucket) at a time.
Neither grant authorizes metadata, so neither enters a fence-time manifest
(`mxfs_ltype_app_lock`).

### Where the records live

In the envelope's journal region, which every volume has: one slot per heartbeat slot, each a run
of 512-byte units that the kernel otherwise never writes (it reads only the region's super) and
`chk_mxfs` reads only the headers of. In node S's slot, unit 1 + b is S's head for bucket b and the
units past the 1024 heads are S's spares. Only node S writes slot S, so a torn write by an
incarnation that is being fenced can only damage records that stop counting at its recovery, and
no two nodes ever write one unit.

On a device of 4 KiB logical blocks the journal region is one of the volume's record regions: the
PAL keeps each 512-byte unit in a block of its own and writes the unit over a zero tail, so the
heads of neighbouring buckets never share a write. On a 512-byte-logical device with 4 KiB physical
sectors a power cut can tear a physical sector, the same hazard the CAW slot table carries; a torn
unit of a live or unrecovered node fails its CRC and is refused, never read as empty.

### Requests

- **Set** (`F_SETLK`, `F_SETLKW`): under the bucket's EX, read every other node's records for the
  inode. A conflict: release, then `EAGAIN`, or for `F_SETLKW` a jittered backoff with a signal
  check and the check again from the top. No conflict: `posix_lock_file` applies the request
  locally inside the EX; a local conflict queues it on its local blocker and returns
  `FILE_LOCK_DEFERRED`, so the EX is released and the VFS waits as it does for a local lock,
  then calls back in and the check runs again from the top. Applied: this node's records for the
  inode are rewritten with FUA before the EX is released. A failed write after the local apply
  shuts the mount down: the VFS's merge cannot be undone reliably, and a node whose records do not
  match its locks must not keep running.
- **Room before change.** One lock can split one of its owner's ranges into three and an unlock
  one into two, so before `posix_lock_file` the node reserves spares for its current count of the
  inode's locks plus two (plus one for an unlock, nothing for a close). A slot that cannot hold
  them refuses the call with `ENOLCK` with nothing changed.
- **Unlock**, close's included: the local removal, then the rewrite, under the EX. An unlock that
  removes nothing its owner holds touches no record, which is most closes of a file somebody else
  locked. A close's unlock never fails: if the mutex cannot be had for a reason other than another
  node's brief hold, or the slot has no room for the copy-on-write, the VFS's list still loses the
  locks, the node's records of the inode shrink in memory only, and the bucket's next rewrite
  carries the change. Until then the other nodes see a lock that is gone, which excludes more than
  it should and never less.
- **Test** (`F_GETLK`): `posix_test_lock` first; with no local conflict, under the bucket's PR,
  the first conflicting record of another node, reported with its range and type and a negative
  pid (an OFD lock's as -1), which is how the VFS reports any remote lock.
- **lockd and nfsd.** Without `FOP_ASYNC_LOCK` they send their blocking requests non-blocking: the
  server answers "blocked" and the NFS client asks again, rather than waiting for a grant callback.
- The switch `cluster_plock` (set at load only) selects this path; at 0 every call goes to
  `posix_lock_file` / `posix_test_lock`, as with no `.lock`.

### Whose records count

A unit stamped (slot S, epoch E) is in force exactly while S's heartbeat record is non-empty and
names E:

- a live node's records count;
- a dead node's records keep counting through its fence, journal replay and grant purge, because
  the recovery guard carries the victim's epoch byte for byte;
- they stop counting when its heartbeat sector is zeroed, which happens only after the purge
  (stage `GRANTS_RELEASED`) and is already the cluster's recovery-complete broadcast, so voiding
  needs no step of its own;
- a node that mounts again draws a new epoch, so its old units are void and are overwritten as it
  uses their buckets;
- a unit whose magic, CRC or volume generation does not match (including whatever mkfs left on the
  device) holds no records.

A falsely-declared-dead node's processes may still believe they hold their locks: the fence ends
its storage access, not their belief.

## Nodes whose switches differ

A node with `cluster_flock` or `cluster_plock` off keeps those locks in its own VFS lists and
excludes nothing for a node with it on: the two exclude each other no more than two lock managers
over one filesystem do. So every heartbeat record of a tenure names both switches
(`MXFS_HB_FEAT_FLOCK`, `MXFS_HB_FEAT_PLOCK` in the feature word, stamped before the claim and
never changed mid-tenure), and a record whose bits differ from this node's is treated exactly as a
record of the other transport: a joiner facing a live one withdraws (`P-VERGATE-JOIN`), and the
monitor fences a live one that got in (`P-VERGATE`). A record without the bits says "node-local",
which is what every older build does, so the defaults stay compatible with those builds, and a
module older than the handlers can join only a cluster whose switches are off.

## Open: what a lock costs

Every set and every unlock takes the bucket's mutex through the lock manager and releases it, reads
the other nodes' records and writes this node's with FUA, even when no other node ever touches the
file. A process that locks and unlocks in a loop (a database, a mail spool, a counter) pays that on
every iteration, where one machine pays a list update. The direction, not yet built: keep a
grant on the node after its last use and give it up only when another node asks, as the inode
locks do. A contender's attempt already can make a lazily cached holder let go
(`MXFS_LKF_DEMAND`: TCP sends the holder a blocking notice, CAW sets the sticky revoke bit).
- flock: the node keeps its FLOCK grant after the last local unlock, and gives it up on such a
  notice only when no local open file holds a conflicting mode; a held flock still never yields.
- POSIX/OFD: the node keeps a bucket's mutex EX with its own records changed in memory, and
  writes them before it gives the mutex up. Whenever the node does not hold a bucket, its records
  of that bucket on the disk are current; records lost with a node that dies holding the mutex are
  exactly the locks that die with its processes. A conflict found in what the node read when it
  took the mutex is read again from the disk before it is reported, so a lock of a node that has
  since been recovered cannot block forever.
The measure that decides it: lock and unlock rate with no contention against single-node XFS, and
with two nodes contending against GFS2's plocks.
