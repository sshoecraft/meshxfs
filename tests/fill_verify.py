#!/usr/bin/env python3
"""Write files whose every byte names its file and offset, and check them later.

    fill_verify.py fill DIR TAG BYTES [--file-mib 64]
    fill_verify.py verify DIR

fill: writes DIR/<TAG>_<n> files of --file-mib MiB each until BYTES are written
(the last file shorter), every 4 KiB record '<name> r<offset> ' repeated, each
file fsynced and closed before the next; a write that fails with ENOSPC ends the
fill there, its partial file removed.  Prints 'FILL tag=T files=N bytes=B
enospc=0|1 errors=E max_op_ms=M'.

verify: reads every regular file in DIR and checks every record against the
file's name.  Prints 'VERIFY files=N bytes=B bad=K errors=E max_op_ms=M' and one
'PROBLEM ...' line per bad file (first 40).  A cross-linked, stale or zeroed
block reads as bad: each record carries its file's name and its own offset.

Used by tests/resize_grow_lap.sh (files before a grow, and files filling past the
old end of the device after it).
"""
import errno
import os
import sys
import time

REC = 4096


def record(name, off):
    head = ("%s r%d " % (name, off)).encode()
    return (head * (REC // len(head) + 1))[:REC]


def fill(d, tag, total, file_mib):
    fsz = file_mib * 1024 * 1024
    files = written = errors = 0
    enospc = 0
    max_ms = 0.0
    n = 0
    while written < total and not enospc:
        name = "%s_%d" % (tag, n)
        p = os.path.join(d, name)
        size = min(fsz, total - written)
        size -= size % REC
        if size <= 0:
            break
        t0 = time.monotonic()
        try:
            fd = os.open(p, os.O_CREAT | os.O_WRONLY | os.O_EXCL, 0o644)
        except OSError as e:
            # a full volume can refuse the create itself (no inode or directory
            # block left): the fill's end, exactly as ENOSPC on a write
            if e.errno == errno.ENOSPC:
                enospc = 1
                break
            raise
        try:
            buf = bytearray()
            for off in range(0, size, REC):
                buf += record(name, off)
                if len(buf) >= 1024 * 1024:
                    os.write(fd, buf)
                    buf = bytearray()
            if buf:
                os.write(fd, buf)
            os.fsync(fd)
            os.close(fd)
            fd = -1
            files += 1
            written += size
        except OSError as e:
            if fd >= 0:
                os.close(fd)
            os.unlink(p)
            if e.errno == errno.ENOSPC:
                enospc = 1
            else:
                errors += 1
                print("PROBLEM fill %s %s" % (name, e), flush=True)
        max_ms = max(max_ms, (time.monotonic() - t0) * 1000.0)
        n += 1
    print("FILL tag=%s files=%d bytes=%d enospc=%d errors=%d max_op_ms=%.0f"
          % (tag, files, written, enospc, errors, max_ms), flush=True)
    return 0


def verify(d):
    files = total = bad = errors = 0
    problems = 0
    max_ms = 0.0
    try:
        names = sorted(os.listdir(d))
    except OSError as e:
        print("PROBLEM verify listdir %s %s" % (d, e), flush=True)
        print("VERIFY files=0 bytes=0 bad=0 errors=1 max_op_ms=0", flush=True)
        return 0
    for name in names:
        p = os.path.join(d, name)
        if not os.path.isfile(p):
            continue
        t0 = time.monotonic()
        nbad = 0
        try:
            with open(p, "rb") as f:
                off = 0
                while True:
                    b = f.read(REC)
                    if not b:
                        break
                    if b != record(name, off)[:len(b)] or len(b) != REC:
                        nbad += 1
                    off += len(b)
                total += off
            files += 1
        except OSError as e:
            errors += 1
            if problems < 40:
                problems += 1
                print("PROBLEM verify %s %s" % (name, e), flush=True)
        if nbad:
            bad += 1
            if problems < 40:
                problems += 1
                print("PROBLEM verify %s bad_records=%d" % (name, nbad), flush=True)
        max_ms = max(max_ms, (time.monotonic() - t0) * 1000.0)
    print("VERIFY files=%d bytes=%d bad=%d errors=%d max_op_ms=%.0f"
          % (files, total, bad, errors, max_ms), flush=True)
    return 0


def main(argv):
    if len(argv) >= 5 and argv[1] == "fill":
        mib = 64
        if "--file-mib" in argv:
            mib = int(argv[argv.index("--file-mib") + 1])
        return fill(argv[2], argv[3], int(argv[4]), mib)
    if len(argv) >= 3 and argv[1] == "verify":
        return verify(argv[2])
    print(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
