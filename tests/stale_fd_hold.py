#!/usr/bin/env python3
"""stale_fd_hold.py <file> <go-file> <result-file> <max-wait-s> -- hold a descriptor open, write through it later.

For tests/sole_survivor_residue_lap.sh MODE=incarn: the survivor opens a file while its peer is a member and keeps
the descriptor; the lap changes what the platter holds under that inode number and departs the peer; then the
survivor writes through the descriptor it has held all along.  Nothing here resolves the name again: the write
goes through the descriptor, so whether it lands is decided by the reload under the descriptor's own acquire.

Appends to <result-file>, one line each:
  READY ino=<n> gen=<generation, or ? when FS_IOC_GETVERSION fails> pid=<pid>
  WRITE rc=0 bytes=<n>            the write and its fsync returned
  WRITE errno=<n> name=<ERRNO> at=<pwrite|fsync>
  TIMEOUT                         <go-file> did not appear within <max-wait-s>
  DONE
Exit 0 after DONE, 1 on TIMEOUT, 2 on usage or an open failure.
"""
import array
import errno
import fcntl
import os
import sys
import time

FS_IOC_GETVERSION = 0x80087601
PAYLOAD = b"STALE-FD-WRITE!\n"


def main(argv):
    if len(argv) != 5:
        print(__doc__)
        return 2
    path, go, res, max_wait = argv[1], argv[2], argv[3], float(argv[4])

    def say(line):
        with open(res, "a") as f:
            f.write(line + "\n")
            f.flush()
            os.fsync(f.fileno())

    try:
        fd = os.open(path, os.O_RDWR)
    except OSError as e:
        say(f"OPEN errno={e.errno} name={errno.errorcode.get(e.errno, '?')}")
        return 2
    os.pread(fd, 16, 0)
    gen = "?"
    try:
        buf = array.array("l", [0])
        fcntl.ioctl(fd, FS_IOC_GETVERSION, buf)
        gen = str(buf[0] & 0xFFFFFFFF)
    except OSError:
        pass
    say(f"READY ino={os.fstat(fd).st_ino} gen={gen} pid={os.getpid()}")
    end = time.monotonic() + max_wait
    while not os.path.exists(go):
        if time.monotonic() >= end:
            say("TIMEOUT")
            return 1
        time.sleep(0.2)
    at = "pwrite"
    try:
        n = os.pwrite(fd, PAYLOAD, 0)
        at = "fsync"
        os.fsync(fd)
        say(f"WRITE rc=0 bytes={n}")
    except OSError as e:
        say(f"WRITE errno={e.errno} name={errno.errorcode.get(e.errno, '?')} at={at}")
    say("DONE")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
