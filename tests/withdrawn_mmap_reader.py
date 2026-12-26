#!/usr/bin/env python3
# tests/withdrawn_mmap_reader.py <file> <log> [first|mkwrite]
#
# The reader of tests/withdrawn_mmap_lap.sh (D-WITHDRAWN-NODE-SERVES-STALE-MMAP-PAGES): maps
# <file> MAP_SHARED and PROT_READ, faults every page in once (so every page is resident before
# the lap shuts the mount down), then loads the first byte of every page every 20 ms for ever.
# After the first pass each load is a plain memory access: no system call reaches the
# filesystem, which is the path the record says nothing stops.
#
# 'first' as the third argument: only the file's first page is ever loaded.  The lap's
# PARK=fault-in|fault-out arms a test-only park on the first fault of the file, so that one
# fault is the one parked; a load of any other page would be a second fault, refused once the
# mount is shut down, and would end the reader before the parked fault's mapping is read.
#
# 'mkwrite' as the third argument: the file is opened read-write and mapped MAP_SHARED with
# PROT_READ|PROT_WRITE, and the reader's first access is a store of 'W' to the second byte of
# the first page, with no page table entry for it yet: a write fault through do_shared_fault,
# whose ->page_mkwrite the lap's PARK=mkwrite parks (site 4).  Only the first page is loaded
# afterwards, as with 'first'; its first byte is never stored to, so a load of it shows the
# file's content as this node's cached page holds it.
#
# <log> must be on the node's own disk, never on the mount under test.  Lines, each flushed:
#   READER_READY  t=<epoch> pid=<its pid> pages=<n> bytes=<first byte of each page>
#   READER_CHANGE t=<epoch> seq=<pass> bytes=<...>   when any page's first byte changed
#   READER_BEAT   t=<epoch> seq=<pass> bytes=<...>   every 0.5 s
# A load the kernel refuses kills the process with SIGBUS; the lap's wrapper records the exit
# status (135) after the last line.
import mmap
import os
import sys
import time

path, logp = sys.argv[1], sys.argv[2]
mode = sys.argv[3] if len(sys.argv) > 3 else ""
if mode not in ("", "first", "mkwrite"):
    sys.exit("usage: withdrawn_mmap_reader.py <file> <log> [first|mkwrite]")
page = mmap.PAGESIZE
if mode == "mkwrite":
    fd = os.open(path, os.O_RDWR)
    size = os.fstat(fd).st_size
    m = mmap.mmap(fd, size, mmap.MAP_SHARED, mmap.PROT_READ | mmap.PROT_WRITE)
else:
    fd = os.open(path, os.O_RDONLY)
    size = os.fstat(fd).st_size
    m = mmap.mmap(fd, size, mmap.MAP_SHARED, mmap.PROT_READ)
npages = size // page
if mode in ("first", "mkwrite"):
    npages = 1
log = open(logp, "a", buffering=1)
if mode == "mkwrite":
    # the write fault the lap parks: a store before any load, so no read fault maps the page first
    m[1] = ord("W")


def sample():
    return bytes(m[i * page] for i in range(npages))


cur = sample()
log.write("READER_READY t=%.3f pid=%d pages=%d bytes=%s\n"
          % (time.time(), os.getpid(), npages, cur.decode("latin-1")))
seq = 0
last_beat = 0.0
while True:
    s = sample()
    seq += 1
    now = time.time()
    if s != cur:
        log.write("READER_CHANGE t=%.3f seq=%d bytes=%s\n" % (now, seq, s.decode("latin-1")))
        cur = s
    if now - last_beat >= 0.5:
        log.write("READER_BEAT t=%.3f seq=%d bytes=%s\n" % (now, seq, s.decode("latin-1")))
        last_beat = now
    time.sleep(0.02)
