# The envelope super

The first 4096 bytes of an MXFS volume are the **envelope super**, `struct mxfs_ondisk_super`
(`include/mxfs/mxfs_super.h`). It names where every region of the volume lives: the journal, the
disklock table, the recovery manifest, the TCP authority ledger, the PR registrant ledger, the
bootstrap record, the slice lifecycle records and the XFS data area. Every mount and every tool reads
it before anything else, and refuses a volume whose envelope does not validate.

## Layout

All multi-byte fields are little-endian. Offsets are bytes from the start of the envelope.

| offset | size | field | changed after mkfs by |
|---|---|---|---|
| 0 | 4 | `magic`: `MXFS_FORMAT_MAGIC` "MXFS", on every volume whatever its sector size (`MXFS_FORMAT_F_LBS` marks a 4K-native one, `docs/4kn-support.md`) | never |
| 4 | 4 | `version` (`MXFS_FORMAT_VERSION`) | never |
| 8 | 4 | `flags` (`MXFS_FORMAT_F_*`) | `mxfs_admin -c` (cluster name flag), `mxfs_admin -O dirshard`, `chk_mxfs -U` (protogate) |
| 12 | 4 | `crc` | every writer |
| 16 | 16 | `fs_uuid` | never |
| 32 | 8 | `device_size` | `resize_mxfs` |
| 40 | 8 | `xfs_data_size` | `resize_mxfs` |
| 48..103 | | journal, disklock, `max_nodes`, `journal_slot_sectors`, `xfs_data_offset`, log slice geometry | never |
| 104 | 4 | `cluster_proto_gen` | `chk_mxfs -U` |
| 108..191 | | region offsets and sizes (rman, tauth, prkey, bootstrap, slife) | never |
| 192 | 64 | `cluster_name` | `mxfs_admin -c` |
| 256 | 4 | `logical_block_size` (valid with `MXFS_FORMAT_F_LBS`) | never |
| 260 | 4 | `pad1` | never |
| 264 | 3832 | `reserved` | never (mkfs zero-fills it) |

The CRC is CRC32C, seed `~0`, over the whole 4096 bytes with `crc` zero, stored as computed (not
complemented, unlike XFS's own CRCs).

## Who writes it, and how

The kernel never writes the envelope; it only reads it (at mount, and again before its slot claim to
see whether an offline tool ran in between).

`mkfs_mxfs` builds a fresh image (`memset` zero, then the fields) and writes it once a format's regions
are in place. It writes onto a device it is formatting, never in place over a volume someone keeps.

Every other writer rewrites the envelope **in place, read-modify-write**: it reads the whole 4096 bytes
from the device, changes fields, recomputes the CRC and writes the 4096 bytes back in one write.

| writer | fields it changes |
|---|---|
| `resize_mxfs`, step 11 | `device_size`, `xfs_data_size`, `crc` |
| `mxfs_admin -c NAME` / `-c ""` | `cluster_name`, `flags`, `crc` |
| `mxfs_admin -O dirshard` | `flags`, `crc` |
| `chk_mxfs -U` (`--upgrade-protogate`) | `flags`, `cluster_proto_gen`, `crc` |
| `chk_mxfs -a/-A`, envelope CRC repair | `crc` |

## Why an in-place rewrite cannot tear

A 4 KiB write to a LUN with 512-byte logical blocks is eight sector writes. A target is held to no more
than each logical block reaching the medium whole or not at all: across a power loss it may persist any
subset of the eight, in any order.

Every field of the envelope, the CRC with them, lies in sector 0 (bytes 0..511). The `reserved` bytes
that fill sectors 1..7 are written by mkfs's zero fill and by nothing else. A read-modify-write
therefore writes back sectors 1..7 exactly as they already are on the medium, and differs from what is
there in sector 0 alone. Whatever subset of the eight writes survives, the envelope on the medium is,
byte for byte, either the one before the write or the one after it. There is no third image, so no
CRC-failing mix that every mount and tool would refuse, and nothing mixed for the CRC repair to bless.

A power loss during an envelope write therefore leaves exactly the state a stop just before that write,
or just after it, leaves. Each writer's crash handling (the offline-run mark, `resize_mxfs -r`, the
order in which `mxfs_admin -O` and `chk_mxfs -U` write the envelope and the XFS superblocks) covers both
of those states. A torn envelope write adds none of its own.

`tests/envelope_torn_mix_lap.sh` measures this on a pool LUN. For each in-place writer it reads the
envelope before and after a real run. It classes all 256 sector subsets by their bytes, and writes
every prefix and suffix mix onto the LUN with `dd`, judging each by the CRC, `chk_mxfs -n`,
`mxfs_admin -i`, `resize_mxfs -n` and a mount. A positive control, a synthetic writer whose change spans
sectors 0 and 2, has to produce third images that the mount refuses for their CRC. That proves the
instrument sees a tear when one exists.

## Per attachment

The argument needs one property of the storage and no more: **a logical block is written whole or not
at all.** It holds for every attachment MXFS supports:

| attachment | logical block | the envelope write |
|---|---|---|
| SCST or LIO target, 512-byte LUN (fileio or block backend) | 512 | eight sector writes; changes only sector 0 |
| 512e device (512 logical, 4096 physical) | 512 | eight logical-sector writes, one aligned physical sector; changes only sector 0 |
| 4K-native LUN (`MXFS_FORMAT_F_LBS`, `logical_block_size` 4096) | 4096 | one logical block |
| DRBD (each node's backing device, replicated per request) | the backing device's | as for that device, on each replica |
| vSphere shared disk (pRDM / shared VMDK) | 512 (or 4096 on a 4Kn RDM) | as the row above for that block size |

A target that could leave a single logical block half written (a mix *inside* a sector) is beneath this
property. On such storage every single-sector record MXFS keeps would be exposed alike: heartbeats,
ledger entries, lifecycle records. Its envelope would be the least of it.

## What would break it

- **A field at byte 512 or later.** Its change and the CRC would then sit in different sectors, and a
  torn write could persist one without the other. The `_Static_assert` in `mxfs_super.h` refuses such a
  layout at build time. Growing past sector 0 needs a crash-safe envelope write first: for example a
  second copy with a generation, read newest-valid, or a sector-sized commit record. Raising the number
  in the assert is never the fix.
- **A writer that builds the envelope from a fresh struct over a live volume** instead of the bytes it
  read. It would rewrite `reserved` (zero over whatever is there), and its write would differ from the
  medium outside sector 0. Every in-place writer must keep the read-modify-write shape.

## What the CRC repair can and cannot know

`chk_mxfs`'s repair recomputes the CRC over whatever envelope it reads. No MXFS writer can leave a
CRC-failing envelope, so a CRC mismatch means damage from outside MXFS's writers: a stray write, or
media. The repair has no second copy to compare against and cannot tell which bytes are damaged.
Stamping a valid CRC over the image makes it mountable whatever it says. The torn-image lap's control
arm shows this directly: a mixed image passed through `chk_mxfs -a` mounts.
