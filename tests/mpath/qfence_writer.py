#!/usr/bin/env python3
"""tests/mpath/qfence_writer.py -- the file side of tests/mpath/path_queued_fence.sh.

Every 4 KiB block of the target file carries a header naming who wrote it and in which pass,

    b"QF <tag> gen=<g> blk=<b> \\n" followed by the tag's first byte up to 4096 bytes,

so a cold read tells, block by block, whose write the platter holds.

modes:
  init  <path> <mb> <tag>           create the file, write every block once (gen 0), fsync; prints QFINIT
  loop  <path> <tag> <stop> <log>   overwrite every block in place, pass after pass (gen 1, 2, ...), fsync after
                                    each pass; one log line per pass, '<start_ms> <end_ms> <gen> ok' or
                                    '<start_ms> <end_ms> <gen> err=<errno>'; after an error it waits 0.2 s and
                                    tries the next pass; ends when <stop> exists and prints QFLOOP
  once  <path> <tag>                one pass (gen 1) and fsync; prints QFONCE start_ms= end_ms= rc=
  check <path> <want_tag> <mb>      read every block (the caller drops the page cache first) and classify it:
                                    want (the tag asked for), foreign (another tag: whose, and which pass),
                                    bad (no header); prints QFCHECK size= blocks= want= foreign= bad= short=
                                    foreign_tags=[tag:count,...] first_foreign=[blk:header,...]
"""
import errno
import os
import sys
import time

BLK = 4096


def now_ms():
    return int(time.time() * 1000)


def block(tag, gen, b):
    head = b"QF %s gen=%d blk=%d \n" % (tag.encode(), gen, b)
    return head + tag.encode()[:1] * (BLK - len(head))


def one_pass(fd, tag, gen, nblk):
    buf = b"".join(block(tag, gen, b) for b in range(nblk))
    off = 0
    while off < len(buf):
        off += os.pwrite(fd, buf[off:], off)
    os.fsync(fd)


def nblocks(fd):
    return os.fstat(fd).st_size // BLK


def main(argv):
    if len(argv) < 2:
        print(__doc__)
        return 2
    mode = argv[1]
    if mode == "init":
        path, mb, tag = argv[2], int(argv[3]), argv[4]
        fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_TRUNC, 0o644)
        nblk = mb * 1024 * 1024 // BLK
        one_pass(fd, tag, 0, nblk)
        os.close(fd)
        print("QFINIT path=%s blocks=%d tag=%s" % (path, nblk, tag), flush=True)
        return 0
    if mode == "once":
        path, tag = argv[2], argv[3]
        s = now_ms()
        rc = 0
        try:
            fd = os.open(path, os.O_RDWR)
            one_pass(fd, tag, 1, nblocks(fd))
            os.close(fd)
        except OSError as e:
            rc = e.errno or 1
        print("QFONCE start_ms=%d end_ms=%d rc=%d" % (s, now_ms(), rc), flush=True)
        return 0 if rc == 0 else 1
    if mode == "loop":
        path, tag, stop, logp = argv[2], argv[3], argv[4], argv[5]
        # The log lives on the NFS-mounted evidence tree and the harness reads it from the lab host
        # while this process still holds it open.  An NFS client keeps written pages in its own cache
        # until the file is closed, fsynced or written back (dirty_expire 30 s), so a line-buffered
        # write alone left the host reading an empty log 5 s into the row (lapq_qfn1 laps 3/5/7/9:
        # 'writer completed passes before the cut' read no, the log held 140+ ok lines on the node).
        # Each line is therefore fsynced before the next pass starts, which also keeps every pass
        # already logged readable on the host if this process later blocks for good on the LUN.
        log = open(logp, "a", buffering=1)

        def logline(text):
            log.write(text)
            log.flush()
            os.fsync(log.fileno())

        fd = os.open(path, os.O_RDWR)
        nblk = nblocks(fd)
        gen = 0
        ok = err = 0
        while not os.path.exists(stop):
            gen += 1
            s = now_ms()
            try:
                one_pass(fd, tag, gen, nblk)
                logline("%d %d %d ok\n" % (s, now_ms(), gen))
                ok += 1
            except OSError as e:
                logline("%d %d %d err=%s\n" % (s, now_ms(), gen, errno.errorcode.get(e.errno, e.errno)))
                err += 1
                time.sleep(0.2)
        try:
            os.close(fd)
        except OSError:
            pass
        print("QFLOOP passes=%d ok=%d err=%d" % (gen, ok, err), flush=True)
        return 0
    if mode == "check":
        path, want, mb = argv[2], argv[3], int(argv[4])
        expect = mb * 1024 * 1024 // BLK
        fd = os.open(path, os.O_RDONLY)
        size = os.fstat(fd).st_size
        nw = nf = nb = n = 0
        tags = {}
        first = []
        while True:
            d = os.pread(fd, BLK, n * BLK)
            if not d:
                break
            head = d.split(b"\n", 1)[0]
            parts = head.split(b" ")
            if len(parts) >= 3 and parts[0] == b"QF":
                t = parts[1].decode(errors="replace")
                if t == want:
                    nw += 1
                else:
                    nf += 1
                    tags[t] = tags.get(t, 0) + 1
                    if len(first) < 3:
                        first.append("%d:%s" % (n, head.decode(errors="replace").replace(" ", "_")))
            else:
                nb += 1
                if len(first) < 3:
                    first.append("%d:nohdr" % n)
            n += 1
        os.close(fd)
        print("QFCHECK size=%d blocks=%d want=%d foreign=%d bad=%d short=%d foreign_tags=[%s] first_foreign=[%s]" % (
            size, n, nw, nf, nb, max(0, expect - n),
            ",".join("%s:%d" % kv for kv in sorted(tags.items())), ",".join(first)), flush=True)
        return 0
    print(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
