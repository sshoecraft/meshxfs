#!/usr/bin/env python3
# tests/fiemap_extents.py <file> [max_extents]
#
# A file's extents as the filesystem maps them (FS_IOC_FIEMAP, with FIEMAP_FLAG_SYNC so delayed
# allocation is resolved first), one line each:
#   EXTENT logical=<bytes> physical=<bytes> length=<bytes> flags=0x<fe_flags>
# then 'EXTENTS n=<count>'.  Run on a node against its own mount; physical is the byte offset in
# the filesystem's block device as the mount addresses it.  Several laps inlined the same ioctl
# for one extent (tests/fence_late_detection.sh, tests/delayed_write_across_fence.sh,
# tests/admitted_write_parked_across_fence.sh); this one returns all of them, so a lap can tell
# whether one file's blocks went to another.
#
# struct fiemap { u64 fm_start; u64 fm_length; u32 fm_flags; u32 fm_mapped_extents;
#                 u32 fm_extent_count; u32 fm_reserved; struct fiemap_extent fm_extents[]; }
# struct fiemap_extent { u64 fe_logical; u64 fe_physical; u64 fe_length; u64 fe_reserved64[2];
#                        u32 fe_flags; u32 fe_reserved[3]; }   (56 bytes)
import fcntl
import os
import struct
import sys

FS_IOC_FIEMAP = 0xC020660B
FIEMAP_FLAG_SYNC = 0x1
path = sys.argv[1]
cap = int(sys.argv[2]) if len(sys.argv) > 2 else 256
buf = bytearray(32 + 56 * cap)
struct.pack_into("<QQIIII", buf, 0, 0, 0xFFFFFFFFFFFFFFFF, FIEMAP_FLAG_SYNC, 0, cap, 0)
fd = os.open(path, os.O_RDONLY)
try:
    fcntl.ioctl(fd, FS_IOC_FIEMAP, buf)
finally:
    os.close(fd)
mapped = struct.unpack_from("<I", buf, 20)[0]
for i in range(mapped):
    lo, po, ln = struct.unpack_from("<QQQ", buf, 32 + 56 * i)
    fl = struct.unpack_from("<I", buf, 32 + 56 * i + 40)[0]
    print("EXTENT logical=%d physical=%d length=%d flags=0x%x" % (lo, po, ln, fl))
print("EXTENTS n=%d" % mapped)
