# The offline run exclusion

An offline writer (`resize_mxfs`, a `chk_mxfs` repair, an `mxfs_admin` change, `mkfs_mxfs -f`) edits a
volume in place, with no node mounted. It keeps every other writer away with the **run exclusion**
(`tools/mxfs_offline.h`):

- it snapshots the envelope, the primary superblock sector and the heartbeat table;
- it marks the primary superblock `sb_inprogress` by COMPARE AND WRITE;
- it takes the run's reservation (below);
- it looks again. The heartbeat table and the envelope must be as snapped, and no SCSI-PR registrant
  other than the run's own key may exist.

A mount refuses a marked superblock. A mount can still read the superblock before the mark and claim its
heartbeat slot after the second look, so the module reads the primary superblock and the envelope CRC
again after its slot claim, and refuses if anything but the live counters changed
(`resize_mark_recheck`, `pal/linux/xfs_super.c`).

The exclusion holds between this release's tools and this release's module. Every node runs the same
release: a release is installed on every node before any of them mounts a volume or runs a tool on it.
No on-disk field exists to refuse an earlier release's binaries; MXFS has one envelope magic, "MXFS",
and its format changes are marked by envelope flags, which every writer and the module refuse when they
do not know them.

## The run's reservation

`tools/mxfs_offline.h`, "THE RUN'S RESERVATION"; `resize_mxfs` the same. On a SCSI LUN every offline run
holds a persistent reservation for as long as its mark stands: **Write Exclusive - Registrants Only**
(type 5) under a key of its own whose top 32 bits read `MXOR` (`dlm/scsipr.h MXFS_RUN_KEY_PREFIX`),
computed from the owner record in its mark. The key is registered through the block layer on the device
the tool opened, so a multipath map registers it on every path.

- A writer that registers no key (any initiator outside the run) has every write refused at the target
  with RESERVATION CONFLICT while the run holds the volume.
- A mount registers. It may write its own PR-ledger row, which registrants may write. Its RESERVE of
  Write Exclusive - All Registrants then meets the run's reservation, and it is refused inside its DLM
  init, before any slot claim. That is a clean unwind (`P304-RESV-OFFLINE-RUN` names the run).
- **The reservation comes before the mark and before the reads a repair is decided from.** A fresh run
  takes it and settles under it before the mark's COMPARE AND WRITE. A run stopped between its RESERVE
  and its mark leaves its key over an unmarked superblock; a later run or a mount removes it after a wait
  that re-reads the reservation and the sector.
- **A takeover** (`chk_mxfs -y -r`, `resize_mxfs -r`, `mkfs_mxfs -f` over a stopped format, the owner
  proven over) retires the stopped run's commands before it writes (`tools/mxfs_offline.h`, "THE
  TAKEOVER RETIRES THE STOPPED RUN'S COMMANDS"). A re-key alone takes the stopped key out of the table
  and aborts nothing, and when the stopped run ran on this host (it crashed and the host rebooted) its
  accepted write may still be pending on the very nexus the takeover writes through. So the takeover
  works path by path, by SCSI passthrough on each SCSI disk of the map, and every nexus is preempted
  with abort from a different one: one path re-keys to a temporary run key (REGISTER AND IGNORE
  EXISTING KEY, so a reservation it holds is never released) and PREEMPTs AND ABORTs every other run
  key, this host's other paths included; a second path takes this run's key and PREEMPTs AND ABORTs
  the temporary one; this run's key is then registered on every path. The block layer's ioctl would
  lose the abort on a multipath map.
- The abort is trusted only where the target states it: page 0xC9 must say PA_NEXUS on every path,
  the same page and unit on each, read before the preempts and again after the reservation is held,
  as the module reads it for a kind-32 fence. A target that does not, another initiator's key, or a
  single path whose own nexus is registered (no host can preempt its only nexus from itself: the run is
  taken over from another host, or with a second path) is refused with the mark and its key kept. A
  takeover that stops part way leaves its own run keys registered, so the next takeover preempts them
  in turn. The unit attentions the preempts post are consumed on every path before the first write.
  The takeover takes the reservation before it moves the mark on. `MXFS_OFF_TAKEOVER_PREEMPT=0` is the
  control: the re-key.
  `resize_mxfs -r` removes the stopped run's keys before its stale-claim settle. That settle registers
  a short-lived key of its own, and its writes must not meet the stopped run's reservation.
- Each run checks the reservation before every write and every phase. A reservation the target dropped
  stops the run with its mark kept. A target that does not confirm PTPL_A=1 (persistence through its own
  restart) is refused before anything is written (`MXFS_OFF_RESV_PTPL_REQUIRED=0` is the control).
- A mount past its post-claim recheck (no mark: no run holds the volume) retires a leftover `MXOR` key
  as it does `resize_mxfs`'s `MXRZ` ones. No module key is derived with either prefix.
- On the same host, another tool is kept out by block-device exclusivity, not by the reservation. Every
  offline tool opens O_EXCL, and a mount holds its device.
- The control is `MXFS_OFF_RUN_RESERVE=0`.

## The mark's owner record

A run that stops leaves its mark, and the mark keeps every mount and every other writer out until some
run takes it over. Taking over a run that is alive and stalled is the one thing a takeover must never
do: the stalled run resumes and writes over the taker's work, and no check the stalled process makes can
see past the point where it stalled. So the mark says who wrote it, in enough detail that another run can
**prove** its writer gone, or else refuse.

The record is 112 bytes at bytes 384..495 of the primary superblock sector (`struct mxfs_off_owner`,
`tools/mxfs_offline.h`). XFS's own superblock ends near byte 304. The record sits inside the sector so
that the one COMPARE AND WRITE that sets the mark also names its owner, and every rewrite that clears the
mark zeroes the record. The run generation (`MXOFFGEN`, bytes 496..511) follows it and is a separate
record. Integers are little-endian.

| bytes | field | what it holds | why |
|---|---|---|---|
| 384..391 | `magic` | `MXOFFRUN` | a mark without it has no owner record: nothing about its run can be shown |
| 392..395 | `tool` | low 8 bits: 1 `resize_mxfs`, 2 `chk_mxfs`, 3 `mxfs_admin`, 4 `mkfs_mxfs`; the bits above are that tool's own flags | a tool takes over only marks of its own kind, and names the right remedy for the others |
| 396..399 | `pid` | the run's process id | with the next four fields, what proves the process gone |
| 400..407 | `when` | seconds since the epoch on the owner's clock | for the operator; never compared (a clock step would turn a live owner into a dead one) |
| 408..447 | `host` | the hostname, a NUL-terminated string cut at 40 bytes; and the start time, below | the name the operator reads and states with `-D` |
| 448..463 | `host_uuid` | the host identity, below | which machine wrote the mark; a hostname does not say |
| 464..471 | `pidns` | the inode of the owner's PID namespace | a pid means something only in the namespace it was taken in |
| 472..479 | `token` | a number drawn for this invocation | tells two marks of one host apart; a repair journal names the token of the run it belongs to |
| 480..495 | `boot` | the boot id (`/proc/sys/kernel/random/boot_id`) | a pid is reused across boots; every process of an earlier boot is gone |

**The start time.** A pid alone does not name a process: once the owner is gone its pid can be given to
a long-lived daemon, and "the pid answers" would refuse every takeover until that daemon ends. The run
therefore stores its own start time (`/proc/self/stat` field 22, clock ticks since boot, which no
wall-clock step moves) in `host[32..39]`. It is stored only when the hostname's NUL falls inside
`host[0..31]`, and every reader takes `host` as a string that stops at that NUL, so the hostname reads the
same with or without it. A pid that answers is the owner only while it still carries that start time.
A record without one (a hostname of 32 characters or more, or a `/proc` that does not show the run's own
PID namespace) is judged by its pid alone. Two readings are compared only inside one time namespace;
anything that cannot be read counts as the owner still running.

**The host identity.** `/etc/machine-id` alone does not name a machine. A clone that kept it is another
machine with the same one, and a clone made from a running machine's memory also shares the boot id and
the init PID namespace's inode: a mark written on the original would read on the clone as this machine,
this boot, a pid that is free here. So the identity is made from the machine-id **and** the machine's
hardware UUID (`/sys/class/dmi/id/product_uuid`, the hypervisor's or the board's, not the disk's):

| the writer can read the hardware UUID | identity |
|---|---|
| yes | machine-id XOR scramble(hardware UUID) |
| no, or it is a placeholder (all zeros, all f) | machine-id |

`scramble` is a fixed one-to-one map of the UUID's 16 bytes that sends zero, and only zero, to zero. A
reader computes its own identity the same way and compares the 16 bytes once. Three properties follow
exactly, not by the odds of a hash:

- Two machines with one machine-id and different hardware UUIDs never have the same identity. Each reads
  the other's mark as another machine's.
- The two forms of one machine-id never agree. A mark written where the UUID could be read is another
  machine's to a reader that cannot read it, and the reverse. A mixed pair always refuses. The reader
  never tries the other form: matching a record against the bare machine-id is exactly the clone's
  takeover.
- An identity of all zeros means "could not be read" and matches nothing.

A plain XOR would not do: systemd initialises a virtual machine's machine-id from its hardware UUID, and
the two would cancel to zero on every such machine. The hardware UUID is readable by root only, so a tool
run unprivileged on an image file carries the machine-id form on both sides.
`MXFS_OFF_HOST_HARDWARE=0` is the control (the machine-id alone, written and compared).

The run's reservation key is computed from the record's `pid`, `host_uuid`, `pidns`, `token` and `boot`
as they stand in the record, by the run that wrote it and by the run that preempts it alike. Neither
recomputes an identity for the key.

### The boot record

`/var/lib/mxfs/resize_boots` (`MXFS_OFF_BOOT_RECORD` names another file) lists the boots in which this
machine has marked a volume. Each line is `<boot id, 32 hex digits> <hardware UUID, 36 characters>`. A run
appends its line durably (O_APPEND, fsync) before its mark is written, once per boot.

A mark's boot counts as a boot of **this** machine only when the file lists it beside the hardware UUID
this machine reads now. That is what tells an earlier boot of this machine from the boot of another
machine with the same host identity (the same hardware UUID, or none readable on either). The file alone
could not: it may be shared over the network, or copied with the disk. The UUID alone could not: it says
nothing about boots.

- A run that **judges** a mark never records its own boot first. A clone that listed the shared boot
  before judging would vouch for the original's run.
- A machine whose hardware UUID cannot be read lists no boot.
- `chk_mxfs`, `mxfs_admin` and `mkfs_mxfs` ask for the listing on **block devices only**. A LUN is what
  two machines with one identity both reach. An image file is not shared between machines, the flock a
  run holds on it already shows no other run of this host alive, and an unprivileged user repairing an
  image cannot read a hardware UUID at all, so there the identity and the boot id decide.
  `MXFS_OFF_BOOT_PROOF=0` is the control. `resize_mxfs` asks on every device.

### What a takeover may do

The reader sorts the owner into one state (`mxfs_off_owner_state`). "Listed" applies where the boot
record is asked for; elsewhere those rows collapse into the ones above them.

| state | what the reader can show | `-r` | `-r -D <the record's hostname>` |
|---|---|---|---|
| `OVER_BOOT` | this host identity, an earlier boot, listed | taken over | taken over |
| `OVER_PID` | this host identity, this boot (listed), this PID namespace, and the pid is gone, or answers with another start time than the record's | taken over | taken over |
| `ELSEWHERE` | the identity is not this reader's: another machine, the other form of the identity, or an identity or boot id unread on either side | refused, naming `-D` | taken over |
| `BOOT_UNLISTED` | this host identity, another boot, not listed | refused, naming `-D` and the boot record | taken over |
| `HERE_UNLISTED` | this host identity and this boot id, not listed | refused, naming `-D` and the boot record | taken over |
| `OTHER_PIDNS` | this machine and boot, another PID namespace (a container's run) | refused: run it from that namespace | refused: `-D` cannot state a running host down |
| `RUNNING` | this machine, boot and namespace, and the pid answers with the record's start time (or nothing proves it reused) | refused: never taken over | refused |
| `PID_UNREAD` | this machine, boot and namespace, and the pid cannot be tested (pid 1 or less, or a process this user may not signal) | refused | refused |

- `-r` is `chk_mxfs -y -r` for `chk_mxfs` and `mxfs_admin` marks, and a second `mkfs_mxfs -f` for a
  format's. `-D` is `mkfs_mxfs -R`. `mxfs_admin` takes no mark over.
- `-D` is the operator's statement that the named host is down for good. It must name the record's
  hostname, and it is believed only where nothing here contradicts it: a host that is running this
  command is not down, so the three states of this machine in this boot refuse it.
- `RUNNING` is decided without the boot record: an unlisted boot must never turn a run that is alive here
  into one `-D` can take.
- `chk_mxfs`'s journalled resume (a repair journal or the operator repair lock naming the run by its
  token) takes the mark over with no `-r`, and only in the two `OVER` states. Anything else asks for
  `-r`.
- `resize_mxfs -r` uses the same states and always asks the boot record. Its `-D <host>` follows the
  table too: the three states of this machine in this boot refuse it (the same control,
  `MXFS_OFF_DOWN_THIS_BOOT=0`). It differs in two things: a `-D` that does not name the record's hostname
  refuses even where the run is provably over, and `-D unknown` takes over a mark with no owner record.
- Controls: `MXFS_OFF_TAKEOVER_PROOF=0` (`-r` takes any mark of its own kind), `MXFS_OFF_DOWN_THIS_BOOT=0`
  (`-D` on the hostname alone), `MXFS_OFF_PID_START=0` (no start time written or compared).

### What the owner proof cannot tell

- **Two machines with one host identity that share a boot id**: a memory-state clone whose hardware UUID
  is the same as the original's, or neither of which can read one. Once the clone has marked, its boot
  record lists the shared boot, and the original's run reads there as this machine's with its pid gone.
  Where no UUID is readable the boot is never listed, so on a block device every takeover there needs
  `-D`.
- **A hardware UUID that changes** (a VM registered anew, a board replaced) turns the machine's earlier
  marks into another machine's: refused until `-D`.
- **A container with its own boot record, or one that cannot read the hardware UUID.** Its run reads on
  the host as `HERE_UNLISTED` or `ELSEWHERE`, not as `OTHER_PIDNS`, and `-D` is then taken although the
  host is up. The record cannot be told from a clone's whose host is truly down.
- **A boot record that cannot be written when the run marks** (the boot-time check, before `/var` is
  writable). The run warns and goes on with its boot unlisted. If it stops, the takeover after the reboot
  refuses until `-D <this host>`.
- **A stall that begins after the proof.** The proof shows the owner gone when the taker looked. The
  run's reservation is what refuses a write that arrives later.

## mkfs_mxfs is an offline writer too

`mkfs_mxfs -f` overwrites every region of whatever is on the device, so it takes the same exclusion
before its first write, `wipefs` included (`tools/mkfs_mxfs.c`, `mkfs_run_exclusion`). Its O_EXCL open
keeps out only this host. What it proves depends on what the device holds:

- **A usable MXFS volume** (an envelope, and a superblock of its sector size at its data offset). It runs
  the offline tools' proof: no heartbeat slot advancing over the 10 s window, no PR key registered (each
  key named), and a DRBD peer that cannot write. Then it takes the shared claim: the mark by COMPARE AND
  WRITE, the run's reservation, and the second look. A mark another run holds refuses the format.
- **An MXFS signature whose envelope or superblock cannot be used, or no MXFS volume** (a first format).
  There is no superblock to mark, so mkfs checks what the device can still answer:
  - the PR keys;
  - the DRBD role: the link Connected on protocol C, this replica Primary, the peer Secondary;
  - where a magic is, the heartbeat table over the same window.

  Then it marks the sector this format's primary superblock will occupy. The mark is a stub carrying
  `sb_inprogress` and its owner record, written by COMPARE AND WRITE from what the look read, followed by
  the run's reservation and a second look. Two formats racing on one LUN exclude each other: the
  COMPARE AND WRITE comes first, then the reservation.
- **A device that answers no SCSI PR and is neither DRBD nor SCSI-backed or NVMe** (a plain loop). It
  needs no proof. The module admits a clustered mount only where PR answers, and the exclusive open has
  ruled out this host.

The new primary superblock is written already marked and carries the same owner. From the format's first
write on, the old envelope is gone (step 1b invalidates it), and the sector a mount would read as the
primary superblock is marked. So no mount can start on a half-written volume, and a mount that read the old
envelope and then stalls is refused at its superblock read. Once everything is durable, the key is dropped
first and the mark cleared after it.

**Recovery.** A format that stopped leaves its mark. If it stopped after the envelope was gone, the mark
sits where the format puts its primary superblock. Running `mkfs_mxfs -f` again, with the same options,
finds it and takes the run over under the owner proof every offline writer uses ("What a takeover may
do", above): the owner shown gone as a run of this machine (an earlier boot, or this boot with its
process gone; on a block device with that boot in this machine's boot record), or the operator's
`-R <host>`, which is refused for a run of this machine in this boot. The takeover moves or preempts the
stopped run's key. A registered key that is not a stopped format's
always refuses, this host's own included. Formatting over it would erase the ledger entry the next mount
needs to recognise it. The tool prints the `sg_persist` that lets it go.

**Cost.** The heartbeat window adds 10 s to every format over an existing volume. A first format adds a
few SCSI commands. The timing rows that format over a volume carry the window in their budgets.
**Control:** `MKFS_MXFS_RUN_EXCLUSION=0`, which is announced when used.

## What it does not cover

These are open records, not part of the exclusion's guarantee:

- **A DRBD peer promoted during a run** (D-DRBD-PEER-PROMOTED-DURING-AN-OFFLINE-RUN-IS-NOT-EXCLUDED).
- **A multipath map with a path down** refuses the run (D-OFFLINE-RUN-REFUSES-WHILE-A-MULTIPATH-PATH-IS-DOWN).
