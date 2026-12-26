#!/usr/bin/env python3
"""godown_holder.py <mount> <trigger-file> <stop-file> -- TEST ONLY.

Opens <mount> at once and keeps the descriptor; when <trigger-file> appears it
shuts that filesystem down through the descriptor (XFS_IOC_GOINGDOWN with
XFS_FSOP_GOING_FLAGS_NOLOGFLUSH, the shutdown tests/fenced_ledger_rig_lap.sh
INJECT=shutdown gives V) and exits; when <stop-file> appears first it closes the
descriptor and exits without doing anything.

Why the descriptor is taken early: a lap that has to shut a SURVIVOR down after
a cluster verdict cannot count on opening the mount then.  Once a dead node's
recovery is RECOVERY_BLOCKED, every operation on an inode that node mastered
fails at the entry gate (P-RBLK-COVERS-DEAD-MASTER), and opening a directory
takes its inode lock, so an open made after the verdict can be refused for the
very node the lap needs to stop.  A descriptor opened before the injection needs
no lock to issue the ioctl.

Prints 'GODOWN_ARMED pid=<p> mnt=<m>' once the descriptor is open, then
'GODOWN_DONE rc=<0|errno>' or 'GODOWN_STOPPED'.  The caller bounds its life
(timeout on the node); the trigger and stop files belong in the node's /run,
never on the filesystem being shut down.
"""
import fcntl
import os
import struct
import sys
import time

XFS_IOC_GOINGDOWN = 0x8004587D          # _IOR('X', 125, __u32)
XFS_FSOP_GOING_FLAGS_NOLOGFLUSH = 2


def main():
    if len(sys.argv) != 4:
        print("usage: godown_holder.py <mount> <trigger-file> <stop-file>", file=sys.stderr)
        return 2
    mnt, trig, stop = sys.argv[1:4]
    fd = os.open(mnt, os.O_RDONLY)
    print("GODOWN_ARMED pid=%d mnt=%s" % (os.getpid(), mnt), flush=True)
    while True:
        if os.path.exists(stop):
            os.close(fd)
            print("GODOWN_STOPPED", flush=True)
            return 0
        if os.path.exists(trig):
            try:
                fcntl.ioctl(fd, XFS_IOC_GOINGDOWN,
                            struct.pack("I", XFS_FSOP_GOING_FLAGS_NOLOGFLUSH))
                rc = 0
            except OSError as e:
                rc = e.errno
            os.close(fd)
            print("GODOWN_DONE rc=%d" % rc, flush=True)
            return 0 if rc == 0 else 1
        time.sleep(0.2)


if __name__ == "__main__":
    sys.exit(main())
