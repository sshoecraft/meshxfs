#!/usr/bin/env python3
# tests/withdrawn_reuse_writer.py <dir> <f_extents> <nbytes> <max_files> <budget_s>
#
# The survivor's half of tests/withdrawn_mmap_lap.sh PARK=read
# (D-WITHDRAWAL-DOES-NOT-WAIT-FOR-READS-ALREADY-PAST-THE-SHUTDOWN-CHECK): after F is removed, write
# files of <nbytes> of 'G' into <dir> (G.1, G.2, ...) until one of them holds some of F's old
# blocks, so the withdrawn node's parked read, which still maps F's old extents, meets another
# file's bytes when it goes to storage.
#
# Why a loop, not one file: lapq_wrp1's three read laps (2026-11-06) removed F, synced and wrote
# one G at once, and G landed every time right after F's old extent, never on it.  A removal only
# queues the inode's inactivation (the background inodegc worker frees the blocks), and statfs
# only expedites that worker without waiting for it (pal/linux/xfs_super.c xfs_fs_statfs); sync
# forces the log but does not flush inodegc (xfs_fs_sync_fs).  So the free could land after the
# sync, still uncommitted ('busy') when G allocated, and the allocator steps over a busy extent.
# Each try here therefore asks statfs to push the worker, waits <settle> for it, forces the log
# so the free commits, and only then writes the next file.
#
# <f_extents>: F's extents as 'physical:length,physical:length' in bytes (tests/fiemap_extents.py
# on the node that made F).  <budget_s>: seconds this may take in all, from its start; a try is
# begun only while at least 3 s of it are left.  Every file it writes is kept: their blocks stay
# allocated to G files for the rest of the lap.
#
# Lines, each flushed:
#   REUSE_START t=<epoch> dir=<dir> f=[<extents>] nbytes= max_files= budget_s= settle_s=
#   REUSE_TRY   i=<n> t=<epoch> file=G.<n> g=[physical:length ...] overlap=<bytes of F's old blocks>
#   REUSE_DONE  t=<epoch> tries=<n> hit=<0|1> hit_file=<G.n or -> overlap=<bytes> elapsed_s=
import fcntl
import os
import struct
import sys
import time

FS_IOC_FIEMAP = 0xC020660B
FIEMAP_FLAG_SYNC = 0x1
SETTLE_S = 1.0


def extents(path, cap=64):
    buf = bytearray(32 + 56 * cap)
    struct.pack_into("<QQIIII", buf, 0, 0, 0xFFFFFFFFFFFFFFFF, FIEMAP_FLAG_SYNC, 0, cap, 0)
    fd = os.open(path, os.O_RDONLY)
    try:
        fcntl.ioctl(fd, FS_IOC_FIEMAP, buf)
    finally:
        os.close(fd)
    out = []
    for i in range(struct.unpack_from("<I", buf, 20)[0]):
        lo, po, ln = struct.unpack_from("<QQQ", buf, 32 + 56 * i)
        out.append((po, ln))
    return out


def overlap(fx, gx):
    return sum(max(0, min(f0 + fl, g0 + gl) - max(f0, g0)) for f0, fl in fx for g0, gl in gx)


d, fspec, nbytes, max_files, budget = (sys.argv[1], sys.argv[2], int(sys.argv[3]),
                                       int(sys.argv[4]), float(sys.argv[5]))
fx = [(int(p), int(l)) for p, l in (e.split(":") for e in fspec.split(",") if e)]
if not fx:
    print("REUSE_DONE t=%.3f tries=0 hit=0 hit_file=- overlap=0 elapsed_s=0 (no F extents given)"
          % time.time(), flush=True)
    sys.exit(2)
t0 = time.time()
print("REUSE_START t=%.3f dir=%s f=[%s] nbytes=%d max_files=%d budget_s=%.0f settle_s=%.1f"
      % (t0, d, fspec, nbytes, max_files, budget, SETTLE_S), flush=True)
tries, hit_file, ov = 0, "-", 0
for i in range(1, max_files + 1):
    if time.time() - t0 > budget - 3:
        break
    os.statvfs(d)
    time.sleep(SETTLE_S)
    os.sync()
    name = "G.%d" % i
    p = os.path.join(d, name)
    fd = os.open(p, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o644)
    try:
        os.write(fd, b"G" * nbytes)
        os.fsync(fd)
    finally:
        os.close(fd)
    gx = extents(p)
    ov = overlap(fx, gx)
    tries = i
    print("REUSE_TRY i=%d t=%.3f file=%s g=[%s] overlap=%d"
          % (i, time.time(), name, " ".join("%d:%d" % e for e in gx), ov), flush=True)
    if ov > 0:
        hit_file = name
        break
print("REUSE_DONE t=%.3f tries=%d hit=%d hit_file=%s overlap=%d elapsed_s=%.1f"
      % (time.time(), tries, 1 if ov > 0 else 0, hit_file, ov, time.time() - t0), flush=True)
sys.exit(0)
