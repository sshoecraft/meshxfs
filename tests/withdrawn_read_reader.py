#!/usr/bin/env python3
# tests/withdrawn_read_reader.py <file> <log> <nbytes>
#
# The read() of tests/withdrawn_mmap_lap.sh PARK=read
# (D-WITHDRAWAL-DOES-NOT-WAIT-FOR-READS-ALREADY-PAST-THE-SHUTDOWN-CHECK): one buffered read() of
# <nbytes> from offset 0 of <file>, on a node whose page cache holds none of it, so the read goes
# to storage through the filesystem's read mapping (where the lap's test-only park holds it), and
# what came back is counted byte by byte.
#
# <log> must be on the node's own disk, never on the mount under test.  Lines, each flushed:
#   READR_START t=<epoch> pid=<its pid> want=<nbytes>
#   READR_DONE  t=<epoch> rc=<bytes returned> errno=<0, or the read's errno> F=<n> G=<n>
#               zero=<n> other=<n> first=<the first 16 bytes, latin-1, non-printables as '.'>
# The counts are of the returned bytes: F, the file's own content as the lap wrote it; G, the
# content of the file the survivor writes into the blocks freed when it removes this one; zero;
# anything else.
import os
import sys
import time

path, logp, want = sys.argv[1], sys.argv[2], int(sys.argv[3])
log = open(logp, "a", buffering=1)
log.write("READR_START t=%.3f pid=%d want=%d\n" % (time.time(), os.getpid(), want))
err = 0
data = b""
try:
    fd = os.open(path, os.O_RDONLY)
    try:
        data = os.read(fd, want)
    finally:
        os.close(fd)
except OSError as e:
    err = e.errno
nf = data.count(b"F")
ng = data.count(b"G")
nz = data.count(b"\0")
first = "".join(chr(c) if 32 <= c < 127 else "." for c in data[:16])
log.write("READR_DONE t=%.3f rc=%d errno=%d F=%d G=%d zero=%d other=%d first=%s\n"
          % (time.time(), len(data), err, nf, ng, nz, len(data) - nf - ng - nz, first))
