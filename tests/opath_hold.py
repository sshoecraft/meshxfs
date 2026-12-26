#!/usr/bin/env python3
"""Keep a file's inode in core through an O_PATH descriptor, then stat and drop it on cue.

  opath_hold.py <path> <cuedir> <outfile> <max_s>
      open <path> with O_PATH (no open of the file: a peer's free is not
      deferred by it, and nothing reads or writes the file), write
      "HELD ino=<n> nlink=<n>" to <outfile>; then, each within <max_s> seconds:
        when <cuedir>/stat appears:  fstat the descriptor (the getattr asks
                                     this node's lock for the inode and takes
                                     its link count) and write
                                     "STAT nlink=<n> rc=0" or "STAT rc=<errno>"
        when <cuedir>/close appears: close the descriptor (this node's last
                                     reference to the inode goes) and write
                                     "CLOSED", then exit 0.
      A cue that does not appear in time writes "TIMEOUT <cue>" and exits 3
      (the descriptor closes as the process ends).

Used by tests/sole_survivor_difree_lap.sh SHAPE=held: the inode stays cached on
the survivor, it adopts nlink 0 while the peer still holds the file open after
unlinking it, and its last reference goes after the peer freed it and left.
"""
import errno
import os
import sys
import time


def wait_for(path, max_s):
    end = time.monotonic() + max_s
    while time.monotonic() < end:
        if os.path.exists(path):
            return True
        time.sleep(0.1)
    return False


def main(argv):
    if len(argv) != 5:
        sys.stderr.write(__doc__)
        return 2
    path, cuedir, outfile, max_s = argv[1], argv[2], argv[3], float(argv[4])
    fd = os.open(path, os.O_PATH)
    st = os.fstat(fd)
    with open(outfile, "a") as out:
        out.write("HELD ino=%d nlink=%d\n" % (st.st_ino, st.st_nlink))
        out.flush()
        if not wait_for(os.path.join(cuedir, "stat"), max_s):
            out.write("TIMEOUT stat\n")
            return 3
        try:
            st = os.fstat(fd)
            out.write("STAT nlink=%d rc=0\n" % st.st_nlink)
        except OSError as e:
            out.write("STAT rc=%d (%s)\n" % (e.errno, errno.errorcode.get(e.errno, "?")))
        out.flush()
        if not wait_for(os.path.join(cuedir, "close"), max_s):
            out.write("TIMEOUT close\n")
            return 3
        os.close(fd)
        out.write("CLOSED\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
