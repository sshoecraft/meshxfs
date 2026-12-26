#!/usr/bin/env python3
# tests/open_unlink_race.py -- the node side of tests/open_unlink_race_lap.sh: one node creates and
# unlinks files in a shared directory as fast as it can, the other lists the directory and opens
# every name it saw, so most opens race the unlink of the file they name.
#
# On a local filesystem an open that loses that race returns ENOENT.  The comparison benchmark's
# churn saw MeshXFS return ESTALE instead, once in 62,627 reads
# (D-OPEN-OF-A-FILE-A-PEER-DELETED-RETURNS-ESTALE-NOT-ENOENT); this makes the race the common case.
#
#   open_unlink_race.py churn <dir> <seconds> [batch]   create `batch` files (write 4 KiB, close),
#                                                      then unlink them all; repeat
#   open_unlink_race.py open <dir> <seconds>            listdir, then open+read every name listed
#
# Every file's 4 KiB begin with a line naming it ("NAME r<seq>"), so an open that reaches another
# file than the name it was given reads that file's name: a peer that removed the name and reused
# its inode number for a newer file under the lookup hands the opener the newer file
# (D-CMPBENCH-CAW-LIVE-READ-RETURNS-ANOTHER-FILES-BLOCKS-AFTER-PEER-UNLINK).  An open that
# precedes the file's write reads nothing, which is not counted against it.
#
# Each mode prints one tally line at the end:
#   RACE_CHURN created=N unlinked=N errors=N
#   RACE_OPEN listed=N opened=N enoent=N estale=N other=N foreign=N badcontent=N unwritten=N
# foreign: the data names another file; badcontent: 4 KiB read that name no file (zeros or
# garbage).  For open, one ESTALE, FOREIGN or BADCONTENT line each (wall time in ns, name) for the
# first 50, so a kernel log line can be matched to it.  Exit 0 iff estale, other, foreign and
# badcontent are all 0 (open) or errors=0 (churn).
import errno
import os
import sys
import time


def content(name):
    """The 4 KiB a file named `name` holds: a line naming it, then padding."""
    return ("NAME %s\n" % name).encode().ljust(4096, b"x")


def churn(d, seconds, batch):
    os.makedirs(d, exist_ok=True)
    created = unlinked = errors = 0
    seq = 0
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        names = []
        for _ in range(batch):
            seq += 1
            p = os.path.join(d, "r%d" % seq)
            try:
                fd = os.open(p, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o644)
                os.write(fd, content("r%d" % seq))
                os.close(fd)
                created += 1
                names.append(p)
            except OSError as e:
                errors += 1
                print("CHURN_ERROR create %s: %s" % (p, e), flush=True)
        for p in names:
            try:
                os.unlink(p)
                unlinked += 1
            except OSError as e:
                errors += 1
                print("CHURN_ERROR unlink %s: %s" % (p, e), flush=True)
    print("RACE_CHURN created=%d unlinked=%d errors=%d" % (created, unlinked, errors), flush=True)
    return 1 if errors else 0


def opener(d, seconds):
    listed = opened = enoent = estale = other = foreign = badcontent = unwritten = 0
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        try:
            names = os.listdir(d)
        except OSError as e:
            other += 1
            print("OPEN_OTHER listdir: %s" % e, flush=True)
            continue
        listed += len(names)
        for n in names:
            p = os.path.join(d, n)
            try:
                fd = os.open(p, os.O_RDONLY)
                try:
                    st = os.fstat(fd)
                    data = os.read(fd, 4096)
                finally:
                    os.close(fd)
                opened += 1
                if not data:
                    unwritten += 1
                elif data != content(n):
                    head = data.split(b"\n", 1)[0]
                    if head.startswith(b"NAME ") and len(data) == 4096 and data == content(head[5:].decode(errors="replace")):
                        foreign += 1
                        if foreign <= 50:
                            print("FOREIGN t_ns=%d name=%s holds=%s ino=%d" % (time.time_ns(), n, head[5:].decode(errors="replace"), st.st_ino), flush=True)
                    else:
                        badcontent += 1
                        if badcontent <= 50:
                            print("BADCONTENT t_ns=%d name=%s len=%d head=%r ino=%d" % (time.time_ns(), n, len(data), data[:24], st.st_ino), flush=True)
            except OSError as e:
                if e.errno == errno.ENOENT:
                    enoent += 1
                elif e.errno == errno.ESTALE:
                    estale += 1
                    if estale <= 50:
                        print("ESTALE t_ns=%d name=%s" % (time.time_ns(), n), flush=True)
                else:
                    other += 1
                    if other <= 50:
                        print("OPEN_OTHER %s: %s" % (n, e), flush=True)
    print("RACE_OPEN listed=%d opened=%d enoent=%d estale=%d other=%d foreign=%d badcontent=%d unwritten=%d"
          % (listed, opened, enoent, estale, other, foreign, badcontent, unwritten), flush=True)
    return 1 if estale or other or foreign or badcontent else 0


def main():
    mode, d, seconds = sys.argv[1], sys.argv[2], float(sys.argv[3])
    if mode == "churn":
        sys.exit(churn(d, seconds, int(sys.argv[4]) if len(sys.argv) > 4 else 16))
    if mode == "open":
        sys.exit(opener(d, seconds))
    sys.exit("mode is churn or open")


if __name__ == "__main__":
    main()
