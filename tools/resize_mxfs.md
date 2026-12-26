# resize_mxfs -- MeshXFS Resize Tool

## Overview

`resize_mxfs` grows an MeshXFS filesystem after the underlying block device has been expanded. It appends new XFS allocation groups at the end of the XFS data area, then updates the XFS and MXFS superblocks to reflect the new geometry.

## How Growing Works

```
Before:
|<-- MXFS reserved (~96MB) -->|<-- XFS data (AG 0, AG 1) -->|
0                              xfs_data_offset               old_dev_end

After:
|<-- MXFS reserved (~96MB) -->|<-- XFS data (AG 0, AG 1, AG 2, AG 3, ...) -->|
0                              xfs_data_offset                                 new_dev_end
```

The MXFS super, journal, and disklock regions are at fixed offsets at the start of the device and are never moved. Only the XFS data area grows by adding new AGs at the end.

## Usage

```bash
resize_mxfs [-v] [-n] [-r [-D HOST]] [-V] /dev/sdX
```

Options:
- `-v` -- Verbose output (show per-AG details)
- `-n` -- Dry run (show what would be done, don't write)
- `-r` -- Finish a run that did not complete (its in-progress mark is on the primary superblock); see "Taking a run over (-r)"
- `-D HOST` -- With `-r`: the host the unfinished run was on is down for good (powered off, never to run that resize again); `unknown` for a mark that names no host
- `-V` -- Print version and exit

Returns 0 on success, 1 on error.

## How It Works

1. Opens device and reads MXFS super from offset 0
2. Validates MeshXFS magic (0x5346584D "MXFS"), version, and CRC32C
3. Gets new device size via `BLKGETSIZE64` (block device) or `fstat` (regular file)
4. Validates new size > old size (stored in MXFS super `device_size`)
5. Reads existing XFS superblock at `xfs_data_offset`
6. Calculates new geometry:
   - Computes available blocks starting from `old_agcount * agblocks` (respecting XFS address space)
   - Determines number of full new AGs + optional partial last AG
   - Drops remainder if < 64 blocks (MIN_AG_BLOCKS)
7. For each new AG, writes: SB copy + AGF + AGI + AGFL (in one 4KB block), BNO btree root, CNT btree root, INO btree root (empty), FINO btree root (empty)
8. Updates primary XFS superblock: dblocks, agcount, fdblocks (every other byte kept: see "What Each Superblock It Writes Is Built From")
9. Updates secondary SB copies in all existing AGs (1 through old_agcount-1)
10. Updates MXFS super: device_size, xfs_data_size, CRC
11. Syncs and closes

## New AG Layout

Each new AG has 5 header blocks and the rest is free space:

| Block | Contents |
|-------|----------|
| 0 | SB (secondary copy) + AGF + AGI + AGFL (4 sectors) |
| 1 | BNO btree root (1 record: free_start to end) |
| 2 | CNT btree root (1 record: same free extent) |
| 3 | INO btree root (empty, 0 records) |
| 4 | FINO btree root (empty, 0 records -- free inode btree) |
| 5+ | Free space |

Free blocks per AG = aglen - 5.

The AGI includes finobt fields: `agi_free_root = 4` (finobt root block), `agi_free_level = 1`.

## What Each Superblock It Writes Is Built From

Every superblock sector the tool writes (each new AG's secondary, each existing AG's secondary, and the primary at
the commit) is built from the primary sector as read off the platter at step 5. That sector is CRC-checked, and under
the run exclusion it is the image the mark's COMPARE AND WRITE compared against. Only what a grow changes is
rewritten: `sb_dblocks`, `sb_agcount`, `sb_fdblocks` (recounted from the AGFs), `sb_inprogress` and the CRC. Every
other byte is the volume's own: the label (`sb_fname`, which `mxfs_admin -L` writes into every copy), `sb_lsn`, the
feature words, and the quota, stripe and `sb_meta_uuid` fields, together with whatever a later format adds.

- `sb_lsn` stays the primary's. A grow is not a logged change, and log recovery replays a logged superblock buffer
  only when that buffer is newer than the sector's `sb_lsn`. A zero there would make any logged superblock image
  newer than the grown one.
- The primary has the offline-tool owner record (bytes 384-495) cleared, because the commit clears the mark. Its run
  generation (bytes 496-511) moves on.
- A secondary is the same image with what a secondary carries in place of the primary's values, as `mkfs_mxfs` writes
  them: `sb_inprogress` 1, `sb_icount`/`sb_ifree` 0, `sb_rootino`/`sb_rbmino`/`sb_rsumino` NULLFSINO, and bytes
  384-511 zero. It is built from the primary, not from the copy it replaces, so that every copy describes the grown
  volume. A new AG's secondary is written before `sb_fdblocks` is recounted and carries the earlier count. Nothing
  reads a secondary's counters back: the kernel and `chk_mxfs` take the primary's.

`RESIZE_MXFS_SB_FROM_IMAGE=0` (test only) selects the earlier builder, which writes every field it does not parse as
a constant: label empty, `sb_lsn` 0, quota inodes NULLFSINO, stripe unit and width 0, `sb_meta_uuid` zero. It is the
same-build control of tests/resize_sb_keep_check.sh (loop devices, every byte, both sector sizes, both grow shapes) and
of tests/resize_grow_lap.sh `SBKEEP=1` (the rig: a labelled volume, mounted, grown, verified and checked).

## XFS Address Space

In XFS, AG offsets are computed as `agno * agblocks`. If the old last AG was shorter than `agblocks`, there is an address-space gap between the old data end and where new AGs begin. This is standard XFS behavior -- the "missing" blocks are simply not part of the filesystem.

## CRC Conventions

- **XFS CRC**: `crc32c(~0U, buf, len)`, final complement (`~crc`), stored as native `uint32_t`
- **MXFS super CRC**: `crc32c(~0U, buf, 4096)` with crc field zeroed, NOT complemented (raw CRC value)
- **Btree block CRC**: same as XFS CRC, at offset 0x34 in the 4KB block

## Build

```bash
cc -Wall -Wextra -O2 -I../include -o resize_mxfs resize_mxfs.c
```

No external dependencies. No libmxfs linkage -- standalone program.

## Key Files

- `tools/resize_mxfs.c` -- source code
- `tools/mkfs_mxfs.c` -- reference for AG structure formatting patterns
- `include/mxfs/mxfs_super.h` -- shared on-disk super struct

## Safety

- Refuses to run if new device size <= old device size
- Dry run mode (`-n`) shows plan without modifying disk
- Writes new AG structures first, then updates superblocks (crash before SB update = old FS still valid)
- Supports both block devices (BLKGETSIZE64) and regular files (fstat)

## Taking a run over (-r)

A run marks the primary superblock in progress (`sb_inprogress`) before its first edit and clears the mark with
its commit, the last write. Every mount refuses a marked volume. A run that stopped (killed, a node that died, a
failed write) leaves the mark, and `resize_mxfs -r` finishes it. The contract:

- **-r takes a run over only when its owner is shown gone.** The mark's owner record names the run's host (its
  hostname and its host identity: `/etc/machine-id` with the machine's hardware UUID folded in when that can be
  read, the machine-id alone when it cannot; `docs/run-exclusion-format.md`, "The owner record"), boot and process.
  A machine that shares the machine-id under another hardware UUID (a clone) is another machine, and so is a
  record written in the form the reader cannot compute. `MXFS_OFF_HOST_HARDWARE=0` is that fold's control.
  `-r` finishes it on that machine once that boot has ended or that process is gone, or anywhere once the operator
  states that host down for good with `-D <host>`. A clone or a container that shares the hostname is another
  machine and refuses. "That machine" also needs the mark's boot listed in this machine's boot record,
  `/var/lib/mxfs/resize_boots`, beside the hardware UUID it reads now (`/sys/class/dmi/id/product_uuid`). Every run
  appends that line durably before it marks. A clone that kept `/etc/machine-id`, or a record file shared over the
  network or copied from another machine, does not carry this machine's UUID, so it never passes another machine's
  live run as over. A machine whose UUID cannot be read (or reads as all zeros or all f) lists no boot, and `-r`
  of its runs needs `-D`. The record and the rule are shared with `chk_mxfs`, `mxfs_admin` and `mkfs_mxfs`
  (`tools/mxfs_offline.h`, THIS MACHINE'S BOOTS): every offline run that marks a block device lists its boot in the
  same file. `MXFS_OFF_BOOT_RECORD` (or `RESIZE_MXFS_BOOT_RECORD`, its earlier name) names another record file
  (test harnesses). A live run is never
  taken over, whatever the attachment: a PR fence would exclude a stalled
  run only while a reservation stands on the LUN, and none stands once the cluster's last mount is gone. The tool
  registers no PR key for a run. The full contract is the comment above the takeover code in
  `tools/resize_mxfs.c`; `RESIZE_MXFS_TAKEOVER_PROOF=0` is its control. The commit is a COMPARE AND WRITE from the
  run's own marked image, so a run that was taken over finds the mark moved and stops.
- **On DRBD** `-r`, like every run, needs the replication link Connected on protocol C, this replica Primary and
  the peer Secondary.
- **A mount that died between its heartbeat claim and its superblock recheck** (it claimed after the run's second
  look, saw the mark, and died before giving its slot back) leaves an ACTIVE slot and its PR registration, which no
  peer can recover while the mark keeps every mount out. A mount writes nothing to the filesystem before its
  recheck. Whether one stale claim got past its recheck cannot be read off the platter, but the run can say it:
  every run writes an owner record into its mark and sets LOOKED in it, by COMPARE AND WRITE, once its second look
  has passed (a takeover keeps the LOOKED of the mark it takes over).
  - The mark says LOOKED: every claim on the platter was made after the second look, so its recheck saw the mark
    and it journaled nothing. `-r` watches each record for its writer's death window (`window_ms` from the
    record, plus one beat), removes its PR key (unregistered when this host holds it, otherwise preempted with a
    short-lived key of the tool's, let go before `-r` goes on; on DRBD the peer must be Secondary), frees the slot
    by COMPARE AND WRITE from the image watched, and finishes the run.
  - The mark does not say LOOKED: the run never passed its second look, so it changed nothing but the mark, and a
    stale claim may be a node that mounted and died, whose peer recovery needs its key. `-r` clears that mark alone
    and touches no slot and no key. Mount the volume on one node (it recovers the slots), unmount it everywhere,
    and resize again.
  - A mark with no owner record refuses `-r`, saying so.
  `RESIZE_MXFS_SETTLE_CLAIMS=0` is the control (`-r` refuses on the slot, as before).
- **Short-lived keys.** The only PR keys the tool registers are the settle's, prefix `MXRZ`, by plain REGISTER
  (never one that replaces a key this host already holds). One an interruption leaves is removed by the next
  resize run, and retired by a mount past its recheck or by the whole-cluster bootstrap.

## What the run relies on from the transport

- **A write exists once.** An ordinary write through dm-multipath that meets a path failure is requeued onto another
  path, while the original may still sit queued at the target on the dead one. Both are accepted under the run's own
  registration, and the original executing after a newer write of the same block would revert it. So on a SCSI
  device every write the run makes is a WRITE(16) passthrough (`mxfs_off_plat_write`, 64 KiB a command).
  dm-multipath sends a passthrough down one path and never clones or requeues it, and the SCSI midlayer retries
  no passthrough command it sent, so the write executes at most once (iSCSI). A failed one is an unknown outcome
  that stops the run with the volume marked. Nothing yet aborts what a stopped run may still have queued at the
  target; that window is an open record. Errors that mean the command was never sent are retried: EAGAIN from a
  map reload, and NOT READY becoming-ready or ALUA transition. A UNIT ATTENTION saying
  this initiator's reservation or registration was preempted stops the run. Passthrough is used only once the
  run's block-0 identity probe has run. DRBD, files and loops take the ordinary write; they have no dm-multipath
  queue. `RESIZE_MXFS_SG_WRITES=0` is the control.
- **What it wrote reads back, before the commit.** After the envelope and before the commit, while the volume is
  still marked, every 512-byte unit the run wrote is read back against the image it last wrote there.
  - That includes its COMPARE AND WRITE images.
  - The primary superblock sector is the exception. Its last write is the commit, a COMPARE AND WRITE from the
    run's own mark image, which refuses if anything changed it.
  - A unit that differs is reported (`LATE WRITE`), written again inside the marked phase, and read back once
    more. Nothing is written after the commit.
  - A unit the run could not keep (out of memory) fails the run.

  A read-back cannot see a write that lands after it; the bullet above is what bounds that within the run.
  `RESIZE_MXFS_READBACK=0` is the control. `RESIZE_MXFS_TEST_LATEWRITE=<byte offset>[:<file>]` (test only) writes
  the file's 512 bytes, or the image the run first wrote there, over that unit just before the read-back.
- **A look sees the other side's completed write.** The run's looks read with READ(16) FUA, and without the bit only
  on a target that refuses it. The module's post-claim look reads with FUA whatever `fua_disable` declares
  (`recheck_read_coherent`). After its second look the run prints which read its looks used, and this host's
  module's `fua_disable` and `recheck_read_coherent`. Where the bit is refused, the exclusion rests on the target
  serving no read from a cache that missed another initiator's write. `tools/fua_verify write` on one node and
  `readplain` on another prove it (docs/iscsi_setup.md §4.3; `tests/xinit_read_coherence_lap.sh` measures it on a
  pool LUN).

## History

- v0.6.0 (2026-03-10): Added FINOBT root block (block 4) to new AGs. AGI now includes finobt fields (free_root=4, free_level=1). NEW_AG_HEADER_BLOCKS increased from 4 to 5.
- v0.6.0 (2026-03-06): Initial implementation. Adds new XFS AGs after existing data, updates XFS and MXFS superblocks. Supports dry run, verbose mode, block devices and regular files. Iterative resize (multiple grow operations) tested and working.
