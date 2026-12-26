#!/usr/bin/env python3
"""Node side of tests/p142_create_lookup_lap.sh: one node creates files that the
other looks up the moment their names appear.

    p142_create_lookup.py writer DIR SECONDS [--hold-ms 200] [--keep 50] [--churn 0|1]
    p142_create_lookup.py reader DIR SECONDS [--poll-ms 5]
    p142_create_lookup.py verify DIR

writer: for file i, create DIR/f_<i>, then keep writing it (4 KiB records, no
fsync) for --hold-ms, so the file's inode stays dirty on this node while the
peer looks it up -- the peer's iget then finds the dinode still free on the
platter and coordinates for it (xfs_iget_cache_miss, P127-IGET-COORD), and this
node's next write wants the inode back during that coordination, which arms the
peer's BAST work on an inode it has not inserted yet.  The file is then closed
and its final size and checksum are appended to DIR/manifest.<i // 1000>.  Files
more than --keep behind are unlinked (their names are appended to DIR/gone), so
inode numbers are reused: an inode reference nobody owns turns into an ESTALE on
a later name that reuses the number.  Every record is the file index and record
number repeated, so a reader can tell any wrong byte.

reader: every --poll-ms lists DIR and, for every name it has not looked at yet,
stats it and reads it to the end, checking every record it reads belongs to that
file.  An error is classified by errno; ENOENT on a name the writer has unlinked
since is the workload, anything else is printed.  At the end it prints
'P142CL READER looked=N read_bytes=B enoent=E estale=S other=O badbytes=X
stalls=T max_op_ms=M' and one 'PROBLEM ...' line per error (first 40).  An
operation over 30 s is a stall.

verify: after both nodes have stopped, synced and dropped caches, reads every
file the manifests list as kept and checks size and checksum; prints
'P142CL VERIFY files=N ok=K bad=B missing=M estale=S other=O'.
"""
import errno
import hashlib
import os
import sys
import time

REC = 4096
STALL_S = 30.0


def record(idx, n):
    head = ("f%d r%d " % (idx, n)).encode()
    return (head * (REC // len(head) + 1))[:REC]


def churn(d, end, tally):
    """Create and unlink small files in d until end: the directory changes
    under the reader's lookups all the time, so a lookup that slept between
    reading an entry and getting its inode finds the directory's grant lost and
    goes round xfs_lookup's rebind arm (it lets go of the inode and reads the
    entry again) -- the caller's drop the natural orphan followed."""
    n = 0
    while time.time() < end:
        p = os.path.join(d, "c_%d" % (n % 64))
        try:
            fd = os.open(p, os.O_CREAT | os.O_WRONLY | os.O_TRUNC, 0o644)
            os.close(fd)
            os.unlink(p)
        except OSError as e:
            tally["errors"] += 1
            if tally["errors"] <= 20:
                print("PROBLEM churn %s %s" % (p, e), flush=True)
        n += 1
    tally["ops"] = n


def writer(d, secs, hold_ms, keep, churn_on=0):
    os.makedirs(d, exist_ok=True)
    end = time.time() + secs
    tally = {"errors": 0, "ops": 0}
    th = None
    if churn_on:
        import threading
        th = threading.Thread(target=churn, args=(d, end, tally), daemon=True)
        th.start()
    i = 0
    stalls = 0
    max_ms = 0.0
    errs = 0
    with open(os.path.join(d, "gone"), "a") as gone:
        while time.time() < end:
            name = os.path.join(d, "f_%d" % i)
            h = hashlib.sha1()
            size = 0
            t_hold = time.time() + hold_ms / 1000.0
            try:
                t0 = time.time()
                fd = os.open(name, os.O_CREAT | os.O_WRONLY | os.O_EXCL, 0o644)
                n = 0
                while True:
                    b = record(i, n)
                    os.write(fd, b)
                    h.update(b)
                    size += REC
                    n += 1
                    if time.time() >= t_hold:
                        break
                    time.sleep(0.005)
                os.close(fd)
                ms = (time.time() - t0) * 1000.0 - hold_ms
                max_ms = max(max_ms, ms)
                if ms > STALL_S * 1000:
                    stalls += 1
                    print("PROBLEM stall writer f_%d took %.0f ms beyond its hold" % (i, ms), flush=True)
                with open(os.path.join(d, "manifest.%d" % (i // 1000)), "a") as m:
                    m.write("f_%d %d %s\n" % (i, size, h.hexdigest()))
            except OSError as e:
                errs += 1
                if errs <= 40:
                    print("PROBLEM writer f_%d %s" % (i, e), flush=True)
            if i >= keep:
                old = "f_%d" % (i - keep)
                try:
                    os.unlink(os.path.join(d, old))
                    gone.write(old + "\n")
                    gone.flush()
                except OSError as e:
                    errs += 1
                    if errs <= 40:
                        print("PROBLEM writer unlink %s %s" % (old, e), flush=True)
            i += 1
    if th is not None:
        th.join()
    errs += tally["errors"]
    print("P142CL WRITER files=%d errors=%d stalls=%d max_extra_ms=%.0f churn_ops=%d"
          % (i, errs, stalls, max_ms, tally["ops"]), flush=True)
    return 0


BAD_SHOWN = [0]


def check_bytes(name, data, off, ino=0, t0=0.0):
    """Count the 4 KiB records in data (read at file offset off) that are not
    the record the writer put there, and print the first 200 of them: which
    file and inode, which record, and what the record held instead (its first
    bytes, whether it is all zeros, and which file/record it does belong to)."""
    try:
        idx = int(name.split("_", 1)[1])
    except ValueError:
        return 0
    bad = 0
    for k in range(0, len(data) - REC + 1, REC):
        n = (off + k) // REC
        got = data[k:k + REC]
        if got != record(idx, n):
            bad += 1
            BAD_SHOWN[0] += 1
            if BAD_SHOWN[0] <= 200:
                zero = got.count(0)
                head = got[:24]
                owner = head.split(b" ")[:2]
                # mono: CLOCK_MONOTONIC, the clock of the kernel log's stamps
                print("PROBLEM badrec name=%s ino=%d rec=%d off=%d len=%d zeros=%d head=%r owner=%s at=%.6f mono=%.6f"
                      % (name, ino, n, off + k, len(data), zero, head,
                         b"/".join(owner).decode("ascii", "replace"), t0,
                         time.monotonic()),
                      flush=True)
    return bad


def reader(d, secs, poll_ms):
    end = time.time() + secs
    seen = set()
    looked = rbytes = enoent = estale = other = badbytes = stalls = 0
    max_ms = 0.0
    problems = 0
    while time.time() < end:
        try:
            names = os.listdir(d)
        except OSError as e:
            other += 1
            problems += 1
            if problems <= 40:
                print("PROBLEM listdir %s" % e, flush=True)
            time.sleep(poll_ms / 1000.0)
            continue
        for name in names:
            if not name.startswith("f_") or name in seen:
                continue
            seen.add(name)
            looked += 1
            p = os.path.join(d, name)
            t0 = time.time()
            try:
                os.stat(p)
                with open(p, "rb") as f:
                    ino = os.fstat(f.fileno()).st_ino
                    off = 0
                    while True:
                        tr = time.time()
                        b = f.read(1 << 16)
                        if not b:
                            break
                        whole = len(b) - len(b) % REC
                        if whole != len(b) and BAD_SHOWN[0] < 200:
                            # every write is one whole record, so a read that
                            # ends inside one saw a size no write left behind
                            BAD_SHOWN[0] += 1
                            print("PROBLEM partialrec name=%s ino=%d off=%d len=%d at=%.6f"
                                  % (name, ino, off, len(b), tr), flush=True)
                        badbytes += check_bytes(name, b[:whole], off, ino, tr)
                        off += len(b)
                        rbytes += len(b)
            except OSError as e:
                if e.errno == errno.ENOENT:
                    enoent += 1
                else:
                    if e.errno == errno.ESTALE:
                        estale += 1
                    else:
                        other += 1
                    problems += 1
                    if problems <= 40:
                        print("PROBLEM reader %s %s" % (name, e), flush=True)
            ms = (time.time() - t0) * 1000.0
            max_ms = max(max_ms, ms)
            if ms > STALL_S * 1000:
                stalls += 1
                print("PROBLEM stall reader %s took %.0f ms" % (name, ms), flush=True)
        time.sleep(poll_ms / 1000.0)
    print("P142CL READER looked=%d read_bytes=%d enoent=%d estale=%d other=%d badbytes=%d stalls=%d max_op_ms=%.0f"
          % (looked, rbytes, enoent, estale, other, badbytes, stalls, max_ms), flush=True)
    return 0


def verify(d):
    gone = set()
    try:
        with open(os.path.join(d, "gone")) as g:
            gone = {l.strip() for l in g if l.strip()}
    except OSError:
        pass
    files = ok = bad = missing = estale = other = 0
    for m in sorted(x for x in os.listdir(d) if x.startswith("manifest.")):
        with open(os.path.join(d, m)) as f:
            for line in f:
                parts = line.split()
                if len(parts) != 3 or parts[0] in gone:
                    continue
                files += 1
                name, size, digest = parts[0], int(parts[1]), parts[2]
                try:
                    with open(os.path.join(d, name), "rb") as fh:
                        data = fh.read()
                    if len(data) == size and hashlib.sha1(data).hexdigest() == digest:
                        ok += 1
                    else:
                        bad += 1
                        print("PROBLEM verify %s size=%d want=%d" % (name, len(data), size), flush=True)
                except OSError as e:
                    if e.errno == errno.ENOENT:
                        missing += 1
                    elif e.errno == errno.ESTALE:
                        estale += 1
                    else:
                        other += 1
                    print("PROBLEM verify %s %s" % (name, e), flush=True)
    print("P142CL VERIFY files=%d ok=%d bad=%d missing=%d estale=%d other=%d" % (files, ok, bad, missing, estale, other),
          flush=True)
    return 0


def main(argv):
    if len(argv) < 3:
        print(__doc__)
        return 2
    role, d = argv[1], argv[2]
    opts = dict(zip(argv[4::2], argv[5::2])) if len(argv) > 4 else {}
    if role == "writer":
        return writer(d, float(argv[3]), float(opts.get("--hold-ms", 200)), int(opts.get("--keep", 50)),
                      int(opts.get("--churn", 0)))
    if role == "reader":
        return reader(d, float(argv[3]), float(opts.get("--poll-ms", 5)))
    if role == "verify":
        return verify(d)
    print(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
