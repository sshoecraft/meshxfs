#!/usr/bin/env python3
"""Node side of tests/agfl_churn_lap.sh: churn an AG's free list from one node.

    agfl_churn.py work DIR TAG SECONDS [--files 16] [--span-kib 2048] [--nodes 1] [--fill 0.5]
    agfl_churn.py verify DIR

work: until SECONDS have passed, create --files files DIR/<TAG>_<gen>_<i>, each
written as 4 KiB records at every other 4 KiB of --span-kib (so every file is many
extents with holes between), fsync each, read each back and check every record,
then unlink every other file of the batch and start the next.  The files kept are
capped at --fill of the volume's size shared among --nodes workers: past the cap the
oldest kept files are unlinked first, so a fast run churns at a steady footprint
instead of filling the volume (lapq_ggs2 lap 15: three TCP workers kept 1634 files
of 1 MiB on a 2 GiB volume and every later write met a real ENOSPC; lapq_agt14 lap
11 the same at ~1538).  The cap reads the volume's total size (f_blocks), which is
fixed, never its free space, which a cluster mount may report from this node's
view only.  Two nodes doing
this in one directory allocate and free fragmented extents in the same AG in
alternating tenures, so the free-space btrees split and join and the AG free
list (AGFL) is taken from and returned to by both nodes -- the AGFL changes
between one node's tenures, which is what
D-AGFL-READ-HAS-NO-TENURE-CHECK-SIBLING-ON-FRESH-GRANT-USES-STALE-FREELIST needs
a peer to do.  Prints 'AGFLCHURN WORK tag=T files=N records=R unlinked=U bad=B
errors=E max_op_ms=M' and one 'PROBLEM ...' line per error (first 40).  An
operation over 30 s is counted in stalls.  While it runs it also prints, flushed,
a 'CHURN-PROGRESS' line every 10 s (the counts so far and the operation in flight
with its age, from a thread, so a worker blocked in a syscall still reports) and a
'CHURN-SLOWOP' line for each operation over 5 s as it ends: the tally comes only at
the end, and a worker killed by the lap's bound left nothing to attribute
(lapq_agt21's storm laps: every worker killed at 210 s, files=0).  Neither prefix
starts with 'AGFLCHURN ', whose fields the lap sums.

verify: after both nodes have stopped and synced, read every file left in DIR
and check every record against the name; prints 'AGFLCHURN VERIFY files=N
records=R bad=B errors=E'.

Every record is '<name> r<offset>' repeated, so any wrong byte is caught.
"""
import collections
import os
import sys
import threading
import time

REC = 4096
STALL_S = 30.0
SLOW_S = 5.0
PROGRESS_S = 10.0


class Progress:
    """The work loop's counts and the operation in flight, printed every PROGRESS_S by a
    daemon thread: a blocking syscall releases the GIL, so a main thread stuck in the
    filesystem does not stop the report."""

    def __init__(self, tag):
        self.tag = tag
        self.t_start = time.time()
        self.op = None
        self.op_t0 = 0.0
        self.counts = {}
        self.lock = threading.Lock()

    def begin(self, op, name):
        with self.lock:
            self.op = "%s:%s" % (op, name)
            self.op_t0 = time.time()

    def end(self, ms, **counts):
        with self.lock:
            op = self.op
            self.op = None
            self.counts = counts
        if ms > SLOW_S * 1000:
            print("CHURN-SLOWOP tag=%s op=%s ms=%.0f t=%.1f" % (self.tag, op, ms, time.time() - self.t_start),
                  flush=True)

    def report(self):
        while True:
            time.sleep(PROGRESS_S)
            now = time.time()
            with self.lock:
                cur = "%s age_ms=%.0f" % (self.op, (now - self.op_t0) * 1000.0) if self.op else "none"
                c = " ".join("%s=%s" % kv for kv in sorted(self.counts.items()))
            print("CHURN-PROGRESS tag=%s t=%.1f %s cur=%s" % (self.tag, now - self.t_start, c, cur), flush=True)


def record(name, off):
    head = ("%s r%d " % (name, off)).encode()
    return (head * (REC // len(head) + 1))[:REC]


def check_file(path, name, span):
    """Return (records_checked, bad_records) for a file written by work()."""
    good = bad = 0
    with open(path, "rb") as f:
        for off in range(0, span, 2 * REC):
            f.seek(off)
            b = f.read(REC)
            if b == record(name, off):
                good += 1
            else:
                bad += 1
    return good + bad, bad


def work(d, tag, secs, nfiles, span, nodes, fill):
    end = time.time() + secs
    files = records = unlinked = bad = errors = stalls = trimmed = 0
    max_ms = 0.0
    problems = 0
    gen = 0
    # each kept file holds span/2 bytes of records; this node keeps at most its
    # share of fill x the volume
    st = os.statvfs(d)
    cap_files = max(nfiles, int(st.f_blocks * st.f_frsize * fill / max(nodes, 1) // (span // 2)))
    kept = collections.deque()
    prog = Progress(tag)
    threading.Thread(target=prog.report, daemon=True).start()
    while time.time() < end:
        batch = []
        for i in range(nfiles):
            if time.time() >= end:
                break
            name = "%s_%d_%d" % (tag, gen, i)
            p = os.path.join(d, name)
            t0 = time.time()
            prog.begin("create", name)
            fd = -1
            try:
                fd = os.open(p, os.O_CREAT | os.O_WRONLY | os.O_EXCL, 0o644)
                for off in range(0, span, 2 * REC):
                    os.pwrite(fd, record(name, off), off)
                os.fsync(fd)
                os.close(fd)
                fd = -1
                n, b = check_file(p, name, span)
                records += n
                bad += b
                if b and problems < 40:
                    problems += 1
                    print("PROBLEM badrec %s bad=%d" % (name, b), flush=True)
                files += 1
                batch.append(p)
            except OSError as e:
                errors += 1
                if problems < 40:
                    problems += 1
                    print("PROBLEM write %s %s" % (name, e), flush=True)
                # a failed write (ENOSPC on a full volume) leaves a partly
                # written file: remove it, or verify reads its unwritten
                # records as bad (lapq_agt14 lap 11: verify_bad=687 was four
                # such files, every written file intact)
                if fd >= 0:
                    try:
                        os.close(fd)
                    except OSError:
                        pass
                    # only a file this pass created (O_EXCL succeeded); a
                    # failed create must not unlink someone else's file
                    try:
                        os.unlink(p)
                    except OSError:
                        pass
            ms = (time.time() - t0) * 1000.0
            max_ms = max(max_ms, ms)
            if ms > STALL_S * 1000:
                stalls += 1
            prog.end(ms, files=files, unlinked=unlinked, errors=errors, stalls=stalls, max_op_ms="%.0f" % max_ms)
        kept.extend(batch[1::2])
        drop = batch[::2]
        while len(kept) > cap_files:
            drop.append(kept.popleft())
            trimmed += 1
        for p in drop:
            t0 = time.time()
            prog.begin("unlink", os.path.basename(p))
            try:
                os.unlink(p)
                unlinked += 1
            except OSError as e:
                errors += 1
                if problems < 40:
                    problems += 1
                    print("PROBLEM unlink %s %s" % (p, e), flush=True)
            ms = (time.time() - t0) * 1000.0
            max_ms = max(max_ms, ms)
            if ms > STALL_S * 1000:
                stalls += 1
            prog.end(ms, files=files, unlinked=unlinked, errors=errors, stalls=stalls, max_op_ms="%.0f" % max_ms)
        gen += 1
    print("AGFLCHURN WORK tag=%s files=%d records=%d unlinked=%d bad=%d errors=%d stalls=%d max_op_ms=%.0f trimmed=%d cap_files=%d"
          % (tag, files, records, unlinked, bad, errors, stalls, max_ms, trimmed, cap_files), flush=True)
    return 0


def punch(fd, off, length):
    """fallocate(PUNCH_HOLE | KEEP_SIZE): free the extent under [off, off+length)."""
    import ctypes
    import ctypes.util
    libc = ctypes.CDLL(ctypes.util.find_library("c"), use_errno=True)
    libc.fallocate.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_long, ctypes.c_long]
    if libc.fallocate(fd, 0x02 | 0x01, off, length) != 0:
        e = ctypes.get_errno()
        raise OSError(e, os.strerror(e))


def shared(d, tag, slot, secs, nfiles, span):
    """Both nodes write into the SAME files: this node owns the records at
    offsets (2*k + slot) * REC, so every extent it allocates lands in the AG of
    files its peer also extends -- the two nodes allocate and free in one AG in
    alternating tenures (MXFS keeps each node's own files in its own AGs, so
    per-node files never share an AG).  Each pass writes its records into every
    file, fsyncs, reads them back, then punches every other one of its records
    (a free of the extent); the peer's records are never touched or checked."""
    end = time.time() + secs
    passes = records = punched = bad = errors = stalls = 0
    max_ms = 0.0
    problems = 0
    while time.time() < end:
        for i in range(nfiles):
            if time.time() >= end:
                break
            name = "shared_%d" % i
            p = os.path.join(d, name)
            t0 = time.time()
            try:
                fd = os.open(p, os.O_CREAT | os.O_RDWR, 0o644)
                own = [(2 * k + slot) * REC for k in range(span // (2 * REC))]
                for off in own:
                    os.pwrite(fd, record("%s.%s" % (name, tag), off), off)
                os.fsync(fd)
                for off in own:
                    b = os.pread(fd, REC, off)
                    records += 1
                    if b != record("%s.%s" % (name, tag), off):
                        bad += 1
                        if problems < 40:
                            problems += 1
                            print("PROBLEM badrec %s off=%d" % (name, off), flush=True)
                for off in own[passes % 2::2]:
                    punch(fd, off, REC)
                    punched += 1
                os.fsync(fd)
                os.close(fd)
            except OSError as e:
                errors += 1
                if problems < 40:
                    problems += 1
                    print("PROBLEM shared %s %s" % (name, e), flush=True)
            ms = (time.time() - t0) * 1000.0
            max_ms = max(max_ms, ms)
            if ms > STALL_S * 1000:
                stalls += 1
        passes += 1
    print("AGFLCHURN SHARED tag=%s slot=%d passes=%d records=%d punched=%d bad=%d errors=%d stalls=%d max_op_ms=%.0f"
          % (tag, slot, passes, records, punched, bad, errors, stalls, max_ms), flush=True)
    return 0


def verify(d, span):
    files = records = bad = errors = stalls = 0
    max_ms = 0.0
    # a directory that cannot be listed (EIO, a block failing its verifier --
    # the face a double-allocated directory block takes -- or ENOENT) is a
    # counted error with a tally, not a traceback the lap would call a rig fault
    t0 = time.monotonic()
    try:
        names = sorted(os.listdir(d))
    except OSError as e:
        print("PROBLEM verify listdir %s %s" % (d, e), flush=True)
        names = []
        errors += 1
    # every read is an operation like the workers': one over 30 s is a stall
    ms = (time.monotonic() - t0) * 1000.0
    max_ms = max(max_ms, ms)
    if ms > STALL_S * 1000:
        stalls += 1
    for name in names:
        p = os.path.join(d, name)
        t0 = time.monotonic()
        try:
            n, b = check_file(p, name, span)
            records += n
            bad += b
            files += 1
            if b:
                print("PROBLEM verify %s bad=%d" % (name, b), flush=True)
        except OSError as e:
            errors += 1
            print("PROBLEM verify %s %s" % (name, e), flush=True)
        ms = (time.monotonic() - t0) * 1000.0
        max_ms = max(max_ms, ms)
        if ms > STALL_S * 1000:
            stalls += 1
            print("PROBLEM verify-stall %s ms=%.0f" % (name, ms), flush=True)
    print("AGFLCHURN VERIFY files=%d records=%d bad=%d errors=%d stalls=%d max_op_ms=%.0f"
          % (files, records, bad, errors, stalls, max_ms), flush=True)
    return 0


def main(argv):
    if len(argv) < 3:
        print(__doc__)
        return 2
    opts = {}
    rest = []
    i = 2
    while i < len(argv):
        if argv[i].startswith("--") and i + 1 < len(argv):
            opts[argv[i]] = argv[i + 1]
            i += 2
        else:
            rest.append(argv[i])
            i += 1
    span = int(opts.get("--span-kib", 2048)) * 1024
    if argv[1] == "work" and len(rest) >= 3:
        return work(rest[0], rest[1], float(rest[2]), int(opts.get("--files", 16)), span,
                    int(opts.get("--nodes", 1)), float(opts.get("--fill", 0.5)))
    if argv[1] == "shared" and len(rest) >= 4:
        return shared(rest[0], rest[1], int(rest[2]), float(rest[3]), int(opts.get("--files", 16)), span)
    if argv[1] == "verify" and rest:
        return verify(rest[0], span)
    print(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
