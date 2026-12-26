#!/usr/bin/env python3
"""Stamped-block I/O for the comparison benchmark's data-integrity workloads
(wl/integ.sh).  Runs on a node, as root, against the filesystem under test.

Every 4 KiB block written carries a stamp: run, writing node, file id, block
number, generation, and a CRC32 over the whole block.  One O_DIRECT read of a
block therefore says whether it is complete (CRC), whose it is (file id and
block number), which version it is (generation) and who wrote it (node).

A writer prints "W <fid> <gen>" before it writes and "ACK <fid> <gen> <nblk>"
only after fsync() returned, one line each, flushed.  The caller on clyde keeps
that stream on clyde: the ledger of what the filesystem acknowledged lives off
the filesystem under test, and the verifier never takes the filesystem's word
for what was written.

  stampio.py ledger  --dir D --node K --run R --files F --blocks B (--gens G | --seconds S)
                     [--owner K2 --gen-base X]   write node K2's files (a takeover)
  stampio.py verify  --dir D --run R --blocks B LEDGER...
  stampio.py overlap --file P --node K --run R --blocks B --seconds S
  stampio.py verify-overlap --file P --run R --blocks B LEDGER...
  stampio.py raw-read  --file P --run R --port N --seconds S
  stampio.py raw-write --file P --node K --run R --peer IP:PORT --seconds S
  stampio.py churn   --dir D --node K --run R --seconds S
  stampio.py verify-churn --dir D --run R LEDGER...
  stampio.py samefile --mode replace|truncate|rename --dir D --node K --target K2 --run R
                     --blocks B --seconds S [--stall-s L] [--stacks FILE [--stacks-s T]]
  stampio.py verify-samefile --dir D --run R --blocks B LEDGER...
  stampio.py reflink-src   --dir D --node K --run R --blocks B
  stampio.py reflink-clone --dir D --node K --nodes N --run R --blocks B --copies C
  stampio.py reflink-cow   --dir D --node K --nodes N --run R --blocks B --copies C
  stampio.py verify-reflink --dir D --run R --blocks B LEDGER...
  stampio.py soak-init --dir D --node K --run R
  stampio.py soak      --dir D --node K --run R --seconds S [--stall-s L] [--stacks FILE [--stacks-s T]]
  stampio.py verify-soak --dir D --run R LEDGER...

Every verify prints one INTEG_* summary line with its counts and up to 20
PROBLEM lines, and exits 1 on any problem, 0 otherwise.
"""
import argparse
import errno
import fcntl
import mmap
import os
import random
import socket
import struct
import sys
import threading
import time
import zlib

BS = 4096
HDR = struct.Struct("<4sQIQQQQ")      # magic run node fid block gen spare = 48 bytes
MAGIC = b"MXI1"
CRC_OFF = BS - 4
OVERLAP_FID = 999_999_999
ODIRECT = getattr(os, "O_DIRECT", 0o40000)


def run_id(text):
    return zlib.crc32(text.encode()) | (len(text) << 32)


# Every random choice and every payload byte comes from generators seeded by --seed and the
# node number, so a run that fails can be made again exactly: same blocks, same order, same data.
PAYLOAD = random.Random(1)
# samefile runs a writer and a mutator thread in one process: one line at a time on stdout.
OUT_LOCK = threading.Lock()


def out(line):
    with OUT_LOCK:
        sys.stdout.write(line + "\n")
        sys.stdout.flush()


class Buf:
    """Page-aligned buffers: O_DIRECT needs the memory aligned too."""

    def __init__(self, nblocks):
        self.n = nblocks
        self.mm = mmap.mmap(-1, nblocks * BS)

    def stamp(self, i, run, node, fid, block, gen, rnd=None):
        o = i * BS
        self.mm[o:o + HDR.size] = HDR.pack(MAGIC, run, node, fid, block, gen, 0)
        self.mm[o + HDR.size:o + CRC_OFF] = (rnd or PAYLOAD).randbytes(CRC_OFF - HDR.size)
        self.mm[o + CRC_OFF:o + BS] = struct.pack("<I", zlib.crc32(self.mm[o:o + CRC_OFF]))

    def view(self, nblocks):
        return memoryview(self.mm)[:nblocks * BS]


def parse(block):
    """(state, fields): state is zero | torn | stamped."""
    if not any(block):
        return "zero", None
    if struct.unpack("<I", block[CRC_OFF:BS])[0] != zlib.crc32(block[:CRC_OFF]):
        return "torn", None
    magic, run, node, fid, blk, gen, _ = HDR.unpack(block[:HDR.size])
    if magic != MAGIC:
        return "torn", None
    return "stamped", (run, node, fid, blk, gen)


def read_file(path, nblocks=None):
    """The file's blocks by O_DIRECT, or None if it is gone."""
    try:
        fd = os.open(path, os.O_RDONLY | ODIRECT)
    except FileNotFoundError:
        return None
    try:
        size = os.fstat(fd).st_size
        n = (size + BS - 1) // BS if nblocks is None else nblocks
        buf = Buf(max(n, 1))
        got = os.preadv(fd, [buf.view(n)], 0) if n else 0
        return [bytes(buf.mm[i * BS:(i + 1) * BS]) for i in range(got // BS)]
    finally:
        os.close(fd)


def read_file_ino(path):
    """read_file's blocks plus the inode number the open reached, or (None, None) if it is gone.

    The churn reader names the inode in a PROBLEM line, so a wrong read can be matched to the
    kernel's lines about that inode."""
    try:
        fd = os.open(path, os.O_RDONLY | ODIRECT)
    except FileNotFoundError:
        return None, None
    try:
        st = os.fstat(fd)
        n = (st.st_size + BS - 1) // BS
        buf = Buf(max(n, 1))
        got = os.preadv(fd, [buf.view(n)], 0) if n else 0
        return [bytes(buf.mm[i * BS:(i + 1) * BS]) for i in range(got // BS)], st.st_ino
    finally:
        os.close(fd)


def mono():
    """CLOCK_MONOTONIC in seconds, the clock a guest's printk timestamps follow."""
    return "%.6f" % time.clock_gettime(time.CLOCK_MONOTONIC)


def write_blocks(fd, buf, n, off_block):
    v = buf.view(n)
    done = 0
    while done < len(v):
        done += os.pwritev(fd, [v[done:]], off_block * BS + done)


def fname(fid):
    return "f%d.dat" % fid


def read_ledgers(paths):
    """fid -> {'att': max attempted gen, 'ack': max acked gen, 'nblk': blocks}"""
    led = {}
    for p in paths:
        with open(p, errors="replace") as f:
            for line in f:
                w = line.split()
                if len(w) >= 3 and w[0] in ("W", "ACK"):
                    try:
                        fid, gen = int(w[1]), int(w[2])
                    except ValueError:
                        continue
                    e = led.setdefault(fid, {"att": 0, "ack": 0, "nblk": 0, "del": False})
                    if w[0] == "W":
                        e["att"] = max(e["att"], gen)
                    else:
                        e["ack"] = max(e["ack"], gen)
                        if len(w) >= 4:
                            e["nblk"] = max(e["nblk"], int(w[3]))
                elif len(w) >= 2 and w[0] == "DEL":
                    led.setdefault(int(w[1]), {"att": 0, "ack": 0, "nblk": 0, "del": False})["del"] = True
    return led


class Tally:
    # stall: one operation (a write and its fsync, a read, an unlink, a rename, a truncate) took
    # longer than the stall limit (data/release_policy.json stall_limit_s): a stability failure.
    # unrenamed: integ-soak's temp file left in place, its rename never done.  Its own class, not
    # stale: one count mixing them with lost counter updates read a run whose counter lost nothing
    # (all 288,068 values written once) as 234 lost updates (plk1 CAW, 2026-11-07), and could as
    # easily hide a real lost update among the leftovers.
    KEYS = ("ok", "missing", "torn", "stale", "foreign", "future", "unwritten", "inflight", "gone", "error", "stall", "unrenamed")

    def __init__(self, name):
        self.name = name
        self.c = dict.fromkeys(self.KEYS, 0)
        self.problems = []
        # the slowest timed operation, stall or not, so a run that stalled nowhere still says how close it came
        # (a native-XFS arm beside an MXFS arm, lapq_nxm1); printed by report() as its own SLOWEST line
        self.slowest = (0.0, "", 0.0, 0.0)
        self.ntimed = 0

    def add(self, key, what=None):
        self.c[key] += 1
        if what and len(self.problems) < 20:
            self.problems.append("PROBLEM %s %s" % (key, what))

    def bad(self):
        return sum(self.c[k] for k in ("missing", "torn", "stale", "foreign", "future", "gone", "error", "stall", "unrenamed"))

    def timed(self, limit, what, fn, *args):
        """fn(*args), counted a stall if it took longer than limit seconds.

        Every stall is also printed at once as a STALL line with its start and end in UTC and
        its start on CLOCK_MONOTONIC (the clock the node's kernel log stamps lines with, give or
        take its offset): the tally keeps only its first 20 problems, and a stall among a run's
        many ESTALE errors was lost with no time to find it by in the kernel log
        (D-2TCP-SOAK-UNLINK-OF-A-SHARED-NAME-STALLED-31S-NO-PEER-DEATH, lapq_phr2 and lapq_irs2)."""
        w0 = time.time()
        t0 = time.monotonic()
        tid = threading.get_native_id()
        RUNNING[tid] = (t0, what)
        try:
            r = fn(*args)
        finally:
            RUNNING.pop(tid, None)
        dt = time.monotonic() - t0
        self.ntimed += 1
        if dt > self.slowest[0]:
            self.slowest = (dt, what, w0, t0)
        if limit and dt > limit:
            self.add("stall", "%s took %.1f s (limit %g s)" % (what, dt, limit))
            out("STALL %s %s took %.3f s (limit %g s) start_utc=%s end_utc=%s start_mono=%.6f" % (
                self.name, what, dt, limit,
                time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime(w0)) + ".%03dZ" % int((w0 % 1) * 1000),
                time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime(w0 + dt)) + ".%03dZ" % int(((w0 + dt) % 1) * 1000),
                t0))
        return r

    def report(self, extra=""):
        out("%s %s%s" % (self.name, " ".join("%s=%d" % (k, self.c[k]) for k in self.KEYS), extra))
        if self.ntimed:
            dt, what, w0, t0 = self.slowest
            out("SLOWEST %s %s took %.3f s timed_ops=%d start_utc=%s start_mono=%.6f" % (
                self.name, what, dt, self.ntimed,
                time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime(w0)) + ".%03dZ" % int((w0 % 1) * 1000), t0))
        for p in self.problems:
            out(p)
        return 1 if self.bad() else 0


# The operation each thread is in, for watch_ops: {thread id: (start on CLOCK_MONOTONIC, what)}.
RUNNING = {}


def kernel_stack(tid, pid="self"):
    try:
        with open("/proc/%s/task/%s/stack" % (pid, tid)) as f:
            return [ln.split("] ", 1)[-1].strip() for ln in f]
    except OSError:
        return []


def fs_kernel_threads():
    """[(pid, name, state, stack)] of every kernel thread that is inside the filesystem."""
    found = []
    for pid in filter(str.isdigit, os.listdir("/proc")):
        try:
            with open("/proc/%s/stat" % pid) as f:
                head, rest = f.read().rsplit(")", 1)
        except OSError:
            continue
        w = rest.split()
        if w[1] != "2" and pid != "2":
            continue
        st = kernel_stack(pid, pid)
        if any("xfs" in fr for fr in st):
            found.append((pid, head.split("(", 1)[1], w[0], st))
    return found


def watch_ops(path, limit, done):
    """Write to <path> what this node was doing whenever one of its operations is past <limit>
    seconds: the operation's own kernel stack and that of every kernel thread inside the filesystem,
    again every 2 s until it returns.  The kernel log alone does not say who holds a lock the whole
    cluster is waiting for: the 0.90.138 release's 8-node soak stalled every node for 38-47 s twice
    and its log ring had wrapped long before the run ended."""
    left = 600
    with open(path, "w") as f:
        while not done.wait(0.5) and left > 0:
            now = time.monotonic()
            slow = [(tid, now - t0, what) for tid, (t0, what) in list(RUNNING.items()) if now - t0 > limit]
            if not slow:
                continue
            left -= 1
            f.write("SLOW_OP mono=%.3f utc=%s\n" % (now, time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())))
            for tid, age, what in slow:
                f.write("  OP tid=%d age_s=%.1f %s\n    %s\n" % (tid, age, what, " < ".join(kernel_stack(tid))))
            for pid, name, state, st in fs_kernel_threads():
                f.write("  KT pid=%s %s %s\n    %s\n" % (pid, name, state, " < ".join(st)))
            f.flush()
            done.wait(1.5)


def run_watched(a, threads):
    """Run <threads> to their end, with watch_ops beside them when --stacks names a file."""
    done = threading.Event()
    watch = threading.Thread(target=watch_ops, args=(a.stacks, a.stacks_s, done)) if a.stacks else None
    for x in threads + ([watch] if watch else []):
        x.start()
    for x in threads:
        x.join()
    done.set()


# --- ledger: own files rewritten generation after generation ---------------

def cmd_ledger(a):
    run = run_id(a.run)
    owner = a.owner if a.owner is not None else a.node
    os.makedirs(a.dir, exist_ok=True)
    fids = [owner * 1_000_000 + i for i in range(a.files)]
    fds = {fid: os.open(os.path.join(a.dir, fname(fid)), os.O_RDWR | os.O_CREAT | ODIRECT, 0o644) for fid in fids}
    buf = Buf(a.blocks)
    deadline = time.monotonic() + a.seconds if a.seconds else None
    gen = a.gen_base
    while True:
        gen += 1
        if a.gens and gen - a.gen_base > a.gens:
            break
        if deadline and time.monotonic() >= deadline:
            break
        for fid in fids:
            for b in range(a.blocks):
                buf.stamp(b, run, a.node, fid, b, gen)
            out("W %d %d" % (fid, gen))
            t0 = time.monotonic()
            write_blocks(fds[fid], buf, a.blocks, 0)
            os.fsync(fds[fid])
            dt = time.monotonic() - t0
            out("ACK %d %d %d" % (fid, gen, a.blocks))
            if a.stall_s and dt > a.stall_s:
                # one write and its fsync longer than the stall limit (integ-stall judges these
                # on every node but the one whose storage it stalled)
                out("STALL %d %d %.1f" % (fid, gen, dt))
    out("LEDGER_DONE node=%d gens=%d" % (a.node, gen - a.gen_base - 1))


def cmd_verify(a):
    run = run_id(a.run)
    led = read_ledgers(a.ledgers)
    t = Tally("INTEG_VERIFY")
    for fid in sorted(led):
        e = led[fid]
        blocks = read_file(os.path.join(a.dir, fname(fid)), a.blocks)
        if blocks is None:
            if e["ack"]:
                t.add("gone", "fid=%d acked_gen=%d: file missing" % (fid, e["ack"]))
            continue
        blocks += [bytes(BS)] * (a.blocks - len(blocks))
        for b, data in enumerate(blocks):
            st, f = parse(data)
            where = "fid=%d block=%d acked=%d attempted=%d" % (fid, b, e["ack"], e["att"])
            if st == "zero":
                t.add("missing" if e["ack"] else "unwritten", where + " reads zeros" if e["ack"] else None)
            elif st == "torn" and e["att"] > e["ack"]:
                # an overwrite in flight at a power cut: never acknowledged, so
                # its blocks may hold any mix of the two generations
                t.add("inflight")
            elif st == "torn":
                t.add("torn", where)
            else:
                frun, fnode, ffid, fblk, fgen = f
                if frun != run or ffid != fid or fblk != b:
                    t.add("foreign", where + " holds run=%x fid=%d block=%d gen=%d node=%d" % (frun, ffid, fblk, fgen, fnode))
                elif fgen < e["ack"]:
                    t.add("stale", where + " holds gen=%d node=%d" % (fgen, fnode))
                elif fgen > e["att"]:
                    t.add("future", where + " holds gen=%d node=%d" % (fgen, fnode))
                else:
                    t.add("ok")
    return t.report(" files=%d" % len(led))


# --- overlap: every node writes random blocks of one shared file ------------

def cmd_overlap(a):
    run = run_id(a.run)
    fd = os.open(a.file, os.O_RDWR | os.O_CREAT | ODIRECT, 0o644)
    buf = Buf(1)
    rnd = random.Random(a.seed * 1000003 + a.node * 7919)
    deadline = time.monotonic() + a.seconds
    gen = 0
    while time.monotonic() < deadline:
        gen += 1
        picks = sorted(rnd.sample(range(a.blocks), min(8, a.blocks)))
        out("W %d %d %s" % (a.node, gen, ",".join(map(str, picks))))
        for b in picks:
            buf.stamp(0, run, a.node, OVERLAP_FID, b, gen)
            write_blocks(fd, buf, 1, b)
        os.fsync(fd)
        out("ACK %d %d %s" % (a.node, gen, ",".join(map(str, picks))))
    out("OVERLAP_DONE node=%d gens=%d" % (a.node, gen))


def cmd_verify_overlap(a):
    run = run_id(a.run)
    att, acked = {}, set()          # node -> max attempted gen; blocks some ack covered
    for p in a.ledgers:
        with open(p, errors="replace") as f:
            for line in f:
                w = line.split()
                if len(w) == 4 and w[0] in ("W", "ACK"):
                    node, gen = int(w[1]), int(w[2])
                    if w[0] == "W":
                        att[node] = max(att.get(node, 0), gen)
                    else:
                        acked.update(int(x) for x in w[3].split(","))
    t = Tally("INTEG_OVERLAP")
    blocks = read_file(a.file, a.blocks)
    if blocks is None:
        t.add("gone", "%s missing" % a.file)
        return t.report()
    blocks += [bytes(BS)] * (a.blocks - len(blocks))
    for b, data in enumerate(blocks):
        st, f = parse(data)
        if st == "zero":
            t.add("missing" if b in acked else "unwritten", "block=%d reads zeros after an acked write" % b if b in acked else None)
        elif st == "torn":
            t.add("torn", "block=%d" % b)
        else:
            frun, fnode, ffid, fblk, fgen = f
            if frun != run or ffid != OVERLAP_FID or fblk != b:
                t.add("foreign", "block=%d holds fid=%d block=%d node=%d" % (b, ffid, fblk, fnode))
            elif fgen > att.get(fnode, 0):
                t.add("future", "block=%d holds node=%d gen=%d, attempted %d" % (b, fnode, fgen, att.get(fnode, 0)))
            else:
                t.add("ok")
    return t.report(" writers=%d" % len(att))


# --- raw: read-after-write across nodes -------------------------------------
# The writer writes a block of its file, fsyncs, and sends the generation to
# the next node over the lock network; that node reads the block at once with
# O_DIRECT and must see that generation or a later one.

def cmd_raw_read(a):
    run = run_id(a.run)
    srv = socket.create_server(("0.0.0.0", a.port), reuse_port=False)
    srv.settimeout(a.seconds + 120)
    conn, _ = srv.accept()
    conn.settimeout(120)
    f = conn.makefile("rw")
    ok = stale = bad = 0
    for line in f:
        w = line.split()
        if w[0] == "END":
            break
        blk, gen = int(w[0]), int(w[1])
        blocks = read_file(a.file, blk + 1)
        st, fl = parse(blocks[blk]) if blocks and len(blocks) > blk else ("zero", None)
        if st == "stamped" and fl[0] == run and fl[3] == blk and fl[4] >= gen:
            ok += 1
            f.write("OK\n")
        elif st == "stamped" and fl[0] == run and fl[3] == blk:
            stale += 1
            f.write("STALE %d\n" % fl[4])
            if stale <= 20:
                out("PROBLEM stale block=%d wanted>=%d read=%d" % (blk, gen, fl[4]))
        else:
            bad += 1
            f.write("BAD %s\n" % st)
            if bad <= 20:
                out("PROBLEM %s block=%d wanted>=%d" % ("torn" if st == "torn" else "missing", blk, gen))
        f.flush()
    out("INTEG_RAW_READ ok=%d stale=%d bad=%d" % (ok, stale, bad))
    return 1 if stale or bad else 0


def cmd_raw_write(a):
    run = run_id(a.run)
    host, port = a.peer.rsplit(":", 1)
    fd = os.open(a.file, os.O_RDWR | os.O_CREAT | ODIRECT, 0o644)
    buf = Buf(1)
    for b in range(64):                       # the file exists, every block stamped
        buf.stamp(0, run, a.node, 0, b, 0)
        write_blocks(fd, buf, 1, b)
    os.fsync(fd)
    deadline = time.monotonic() + 60
    while True:                               # the reader may still be starting
        try:
            conn = socket.create_connection((host, int(port)), timeout=5)
            break
        except OSError:
            if time.monotonic() > deadline:
                raise
            time.sleep(0.5)
    conn.settimeout(120)
    f = conn.makefile("rw")
    gen = 0
    lat = []
    deadline = time.monotonic() + a.seconds
    while time.monotonic() < deadline:
        gen += 1
        blk = gen % 64
        buf.stamp(0, run, a.node, 0, blk, gen)
        write_blocks(fd, buf, 1, blk)
        os.fsync(fd)
        t0 = time.monotonic()
        f.write("%d %d\n" % (blk, gen))
        f.flush()
        f.readline()
        lat.append(time.monotonic() - t0)
    f.write("END\n")
    f.flush()
    lat.sort()
    p50 = lat[len(lat) // 2] * 1000 if lat else 0
    p99 = lat[int(len(lat) * 0.99)] * 1000 if lat else 0
    out("INTEG_RAW_WRITE rounds=%d read_ms_p50=%.1f read_ms_p99=%.1f" % (gen, p50, p99))
    return 0


# --- churn: create, write, delete and read files in a shared directory ------

def cmd_churn(a):
    run = run_id(a.run)
    os.makedirs(a.dir, exist_ok=True)
    rnd = random.Random(a.seed * 1000003 + a.node * 104729)
    buf = Buf(32)
    mine = []
    seq = 0
    t = Tally("INTEG_CHURN_LIVE")
    deadline = time.monotonic() + a.seconds
    while time.monotonic() < deadline:
        r = rnd.random()
        if r < 0.5 or not mine:
            seq += 1
            fid = a.node * 1_000_000 + seq
            n = rnd.randint(1, 32)
            for b in range(n):
                buf.stamp(b, run, a.node, fid, b, 1)
            path = os.path.join(a.dir, fname(fid))
            out("W %d 1" % fid)
            fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_EXCL | ODIRECT, 0o644)
            write_blocks(fd, buf, n, 0)
            os.fsync(fd)
            os.close(fd)
            out("ACK %d 1 %d" % (fid, n))
            mine.append(fid)
        elif r < 0.75:
            fid = mine.pop(rnd.randrange(len(mine)))
            os.unlink(os.path.join(a.dir, fname(fid)))
            out("DEL %d" % fid)
        else:
            # Read any node's file: whatever it holds must be its own data
            # (or zeros not yet written); never another file's, never torn.
            try:
                names = os.listdir(a.dir)
            except OSError as e:
                t.add("error", "listdir %s: %s" % (a.dir, e))
                continue
            if not names:
                continue
            name = rnd.choice(names)
            try:
                fid = int(name[1:-4])
            except ValueError:
                continue
            # A file another node deleted after the listing is ENOENT, as on
            # any filesystem; any other error reaches the application and is
            # counted (ESTALE has been seen on an open).
            try:
                blocks, ino = read_file_ino(os.path.join(a.dir, name))
            except OSError as e:
                t.add("error", "fid=%d read: %s mono=%s" % (fid, e, mono()))
                continue
            if blocks is None:
                continue
            for b, data in enumerate(blocks):
                st, f = parse(data)
                if st == "torn":
                    t.add("torn", "fid=%d block=%d ino=%d mono=%s (live read)" % (fid, b, ino, mono()))
                elif st == "stamped" and (f[0] != run or f[2] != fid or f[3] != b):
                    t.add("foreign", "fid=%d block=%d holds fid=%d block=%d node=%d ino=%d nblk=%d mono=%s (live read)" % (fid, b, f[2], f[3], f[1], ino, len(blocks), mono()))
                elif st == "stamped":
                    t.add("ok")
    out("CHURN_DONE node=%d created=%d kept=%d" % (a.node, seq, len(mine)))
    return t.report()


def cmd_verify_churn(a):
    run = run_id(a.run)
    led = read_ledgers(a.ledgers)
    t = Tally("INTEG_CHURN")
    present = set()
    for name in os.listdir(a.dir):
        try:
            present.add(int(name[1:-4]))
        except ValueError:
            t.add("foreign", "unexpected name %s" % name)
    for fid in sorted(set(led) | present):
        e = led.get(fid)
        if e is None:
            t.add("foreign", "fid=%d exists but no node ever wrote it" % fid)
            continue
        if e["del"]:
            if fid in present:
                t.add("stale", "fid=%d was deleted but still exists" % fid)
            continue
        if not e["ack"]:
            continue
        blocks = read_file(os.path.join(a.dir, fname(fid)))
        if blocks is None:
            t.add("gone", "fid=%d acked with %d blocks, file missing" % (fid, e["nblk"]))
            continue
        if len(blocks) < e["nblk"]:
            t.add("missing", "fid=%d acked %d blocks, file has %d" % (fid, e["nblk"], len(blocks)))
        for b, data in enumerate(blocks[:e["nblk"]]):
            st, f = parse(data)
            if st == "zero":
                t.add("missing", "fid=%d block=%d reads zeros" % (fid, b))
            elif st == "torn":
                t.add("torn", "fid=%d block=%d" % (fid, b))
            elif f[0] != run or f[2] != fid or f[3] != b:
                t.add("foreign", "fid=%d block=%d holds fid=%d block=%d node=%d" % (fid, b, f[2], f[3], f[1]))
            else:
                t.add("ok")
    return t.report(" files=%d" % len(present))


# --- samefile: one file, two nodes: its writer, and a node that unlinks, truncates or renames it -
# Every node runs a writer on its own file and a mutator on the next node's file (its own on one
# node), at once.  The writer keeps two fds open, O_DIRECT and buffered, and rewrites every block
# generation after generation through them in turn, fsync after each; after each fsync it reads
# the file back through both and must find exactly the generation it just wrote (zeros allowed
# only for truncated blocks).  Any one operation of either thread slower than --stall-s is a
# stall, which fails the run like a bad block.  The mutator:
#   replace   takes the name away from the open file, alternately by unlink() then a new file
#             under the name and by rename() of a stamped decoy over it.  The writer's inode lives
#             on, open, on another node: its blocks are still its own, and a replacement must only
#             ever hold its own stamps.  Before each replacement goes, the mutator reads it back.
#   truncate  truncates the file to a random whole number of blocks, again and again
#   rename    renames it into a subdirectory and back, again and again, ending at its own name
# The mutator stops a sixth of the run (at least 5 s) before the writer, so the writer's last
# rounds are whole: afterwards every name holds exactly what the ledgers say (verify-samefile).
# Ledger lines beyond W/ACK/DEL: "NAME <basename> <fid> <seq>", the file a name holds from then on,
# the highest seq winning (the writer names its file with seq 0; only a mutator renames after it).

SAMEFILE_SUB = "sub"


def samefile_fid(node):
    return node * 1_000_000 + 7


def check_block(t, data, run, fid, b, gen, zero_ok, where, torn_ok=False):
    """One block read live: exactly fid/b at generation gen (gen None: any generation)."""
    st, f = parse(data)
    if st == "zero":
        if zero_ok:
            t.add("unwritten")
        else:
            t.add("missing", where + " reads zeros")
    elif st == "torn":
        if torn_ok:
            t.add("inflight")
        else:
            t.add("torn", where)
    elif f[0] != run or f[2] != fid or f[3] != b:
        t.add("foreign", where + " holds run=%x fid=%d block=%d gen=%d node=%d" % (f[0], f[2], f[3], f[4], f[1]))
    elif gen is not None and f[4] < gen:
        t.add("stale", where + " holds gen=%d, wrote %d" % (f[4], gen))
    elif gen is not None and f[4] > gen:
        t.add("future", where + " holds gen=%d, wrote %d" % (f[4], gen))
    else:
        t.add("ok")


def write_sync(fd, buf, n):
    write_blocks(fd, buf, n, 0)
    os.fsync(fd)


def samefile_writer(a, run, stop_at, t, res):
    """Two fds on one file, one O_DIRECT and one buffered: odd generations go through the first,
    even ones through the page cache, so each generation's write must invalidate or update what
    the other path holds.  After each write and fsync the file is read back through both."""
    fid = samefile_fid(a.node)
    path = os.path.join(a.dir, fname(fid))
    rnd = random.Random(a.seed * 1000003 + a.node * 31 + 1)
    buf, rb = Buf(a.blocks), Buf(a.blocks)
    fd = os.open(path, os.O_RDWR | os.O_CREAT | ODIRECT, 0o644)
    # The buffered fd reopens the inode fd already holds, never the name: the mutator takes the
    # name away the moment it appears, and a second open by name got its replacement (replace
    # mode: odd generations into one file, even ones into the other, reported as foreign and
    # stale blocks) or nothing (rename mode: FileNotFoundError, a writer that wrote nothing and a
    # name no ledger leaves).  0.90.138 release run, integ-samefile on 2-node CAW.
    fdb = os.open("/proc/self/fd/%d" % fd, os.O_RDWR)
    out("NAME %s %d 0" % (fname(fid), fid))
    gen = 0
    try:
        while time.monotonic() < stop_at:
            gen += 1
            via = "direct" if gen % 2 else "buffered"
            for b in range(a.blocks):
                buf.stamp(b, run, a.node, fid, b, gen, rnd)
            out("W %d %d" % (fid, gen))
            try:
                t.timed(a.stall_s, "fid=%d gen=%d %s write+fsync" % (fid, gen, via),
                        write_sync, fd if gen % 2 else fdb, buf, a.blocks)
            except OSError as e:
                t.add("error", "fid=%d gen=%d %s write/fsync: %s" % (fid, gen, via, e))
                break
            out("ACK %d %d %d" % (fid, gen, a.blocks))
            # Read back through the same fds: whatever the mutator did to the name, the inode is
            # this writer's alone.  Only a truncate makes blocks read zero (or the file shorter).
            try:
                got = t.timed(a.stall_s, "fid=%d gen=%d direct read" % (fid, gen),
                              os.preadv, fd, [rb.view(a.blocks)], 0)
                direct = [bytes(rb.mm[b * BS:(b + 1) * BS]) if (b + 1) * BS <= got else bytes(BS)
                          for b in range(a.blocks)]
                bdata = t.timed(a.stall_s, "fid=%d gen=%d buffered read" % (fid, gen),
                                os.pread, fdb, a.blocks * BS, 0)
                buffered = [bdata[b * BS:(b + 1) * BS] if (b + 1) * BS <= len(bdata) else bytes(BS)
                            for b in range(a.blocks)]
            except OSError as e:
                t.add("error", "fid=%d gen=%d read back: %s" % (fid, gen, e))
                break
            for path_name, blocks in (("direct", direct), ("buffered", buffered)):
                for b, data in enumerate(blocks):
                    check_block(t, data, run, fid, b, gen, a.mode == "truncate",
                                "writer fid=%d block=%d gen=%d (%s write, %s read)" % (fid, b, gen, via, path_name))
    finally:
        os.close(fd)
        os.close(fdb)
    res["gens"] = gen


def create_stamped(path, buf, n):
    """A new file (O_EXCL) holding buf's n blocks, durable."""
    fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_EXCL | ODIRECT, 0o644)
    try:
        write_blocks(fd, buf, n, 0)
        os.fsync(fd)
    finally:
        os.close(fd)


def wait_for(path, seconds):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        if os.path.exists(path):
            return True
        time.sleep(0.05)
    return False


def samefile_mutator(a, run, stop_at, t, res):
    tfid = samefile_fid(a.target)
    tname = fname(tfid)
    tpath = os.path.join(a.dir, tname)
    rnd = random.Random(a.seed * 1000003 + a.node * 31 + 2)
    ops = 0
    if not wait_for(tpath, 30):
        t.add("error", "%s never appeared (its writer did not start)" % tname)
        res["ops"] = 0
        return
    if a.mode == "replace":
        buf, cur, seq = Buf(a.blocks), None, 0
        while time.monotonic() < stop_at:
            if cur is not None:     # the replacement about to go: still exactly its own
                try:
                    blocks = t.timed(a.stall_s, "read replacement fid=%d" % cur, read_file, tpath, a.blocks)
                except OSError as e:
                    t.add("error", "read replacement fid=%d: %s" % (cur, e))
                    break
                if blocks is None:
                    t.add("gone", "replacement fid=%d: %s missing" % (cur, tname))
                    break
                blocks += [bytes(BS)] * (a.blocks - len(blocks))
                for b, data in enumerate(blocks):
                    check_block(t, data, run, cur, b, 1, False, "replacement fid=%d block=%d" % (cur, b))
            seq += 1
            rfid = a.node * 1_000_000 + 500_000 + seq
            for b in range(a.blocks):
                buf.stamp(b, run, a.node, rfid, b, 1, rnd)
            try:
                if seq % 2:         # unlink, then a new file under the name
                    t.timed(a.stall_s, "unlink %s" % tname, os.unlink, tpath)
                    if cur is not None:
                        out("DEL %d" % cur)
                    out("W %d 1" % rfid)
                    t.timed(a.stall_s, "create+write+fsync replacement fid=%d" % rfid, create_stamped, tpath, buf, a.blocks)
                    out("ACK %d 1 %d" % (rfid, a.blocks))
                else:               # a stamped decoy renamed over the name
                    dpath = os.path.join(a.dir, "d%d.dat" % rfid)
                    out("W %d 1" % rfid)
                    t.timed(a.stall_s, "create+write+fsync decoy fid=%d" % rfid, create_stamped, dpath, buf, a.blocks)
                    out("ACK %d 1 %d" % (rfid, a.blocks))
                    t.timed(a.stall_s, "rename decoy over %s" % tname, os.rename, dpath, tpath)
                    if cur is not None:
                        out("DEL %d" % cur)
            except OSError as e:
                t.add("error", "replace %s with fid=%d (op %d): %s" % (tname, rfid, seq, e))
                break
            out("NAME %s %d %d" % (tname, rfid, seq))
            cur = rfid
            ops += 1
            time.sleep(rnd.uniform(0.1, 0.5))
    elif a.mode == "truncate":
        while time.monotonic() < stop_at:
            k = rnd.randint(0, a.blocks)
            try:
                t.timed(a.stall_s, "truncate %s to %d blocks" % (tname, k), os.truncate, tpath, k * BS)
                out("TRUNC %d %d" % (tfid, k))
                ops += 1
                # Read it by name: zeros or the writer's own blocks, never another file's.  A
                # block read while the writer rewrites it may mix the two generations.
                blocks = t.timed(a.stall_s, "read %s by name" % tname, read_file, tpath, a.blocks) or []
            except OSError as e:
                t.add("error", "truncate/read %s to %d blocks: %s" % (tname, k, e))
                break
            for b, data in enumerate(blocks):
                check_block(t, data, run, tfid, b, None, True, "by name fid=%d block=%d" % (tfid, b), torn_ok=True)
            time.sleep(rnd.uniform(0.05, 0.3))
    else:                           # rename
        sub = os.path.join(a.dir, SAMEFILE_SUB)
        os.makedirs(sub, exist_ok=True)
        cur = tpath
        try:
            while time.monotonic() < stop_at:
                ops += 1
                nxt = os.path.join(sub, "r%d.%d.dat" % (tfid, ops)) if cur == tpath else tpath
                try:
                    t.timed(a.stall_s, "rename %s -> %s" % (cur, nxt), os.rename, cur, nxt)
                    cur = nxt
                    blocks = t.timed(a.stall_s, "read %s" % cur, read_file, cur, a.blocks)
                except OSError as e:
                    t.add("error", "rename %s -> %s: %s" % (cur, nxt, e))
                    break
                # None is no such file; an empty list is the writer's file before its first write.
                if blocks is None:
                    t.add("gone", "%s missing right after renaming it there" % cur)
                    break
                for b, data in enumerate(blocks):
                    check_block(t, data, run, tfid, b, None, False, "renamed fid=%d block=%d" % (tfid, b), torn_ok=True)
                time.sleep(rnd.uniform(0.05, 0.3))
        finally:
            if cur != tpath:
                try:
                    os.rename(cur, tpath)
                except OSError as e:
                    t.add("error", "rename %s back to %s: %s" % (cur, tpath, e))
    res["ops"] = ops


def cmd_samefile(a):
    run = run_id(a.run)
    os.makedirs(a.dir, exist_ok=True)
    t0 = time.monotonic()
    tw, tm = Tally("INTEG_SAMEFILE_WRITER"), Tally("INTEG_SAMEFILE_MUTATOR")
    rw, rm = {}, {}
    margin = max(5.0, a.seconds / 6)
    run_watched(a, [threading.Thread(target=samefile_writer, args=(a, run, t0 + a.seconds, tw, rw)),
                    threading.Thread(target=samefile_mutator, args=(a, run, t0 + a.seconds - margin, tm, rm))])
    out("SAMEFILE_DONE node=%d target=%d mode=%s gens=%d ops=%d" % (
        a.node, a.target, a.mode, rw.get("gens", 0), rm.get("ops", 0)))
    r1 = tw.report(" mode=%s node=%d" % (a.mode, a.node))
    r2 = tm.report(" mode=%s node=%d target=%d" % (a.mode, a.node, a.target))
    return 1 if r1 or r2 or "gens" not in rw or "ops" not in rm else 0


def cmd_verify_samefile(a):
    """Every name the ledgers leave (the highest-seq NAME line for it) holds exactly its file's
    last acknowledged generation in every block, whole length; nothing else is in the directory."""
    run = run_id(a.run)
    led = read_ledgers(a.ledgers)
    names = {}                      # basename -> (seq, fid)
    for p in a.ledgers:
        with open(p, errors="replace") as f:
            for line in f:
                w = line.split()
                if len(w) == 4 and w[0] == "NAME":
                    seq, fid = int(w[3]), int(w[2])
                    if w[1] not in names or seq > names[w[1]][0]:
                        names[w[1]] = (seq, fid)
    t = Tally("INTEG_SAMEFILE")
    for name, (_, fid) in sorted(names.items()):
        e = led.get(fid)
        if e is None or not e["ack"]:
            t.add("error", "%s names fid=%d, which no ledger acknowledged" % (name, fid))
            continue
        blocks = read_file(os.path.join(a.dir, name))
        if blocks is None:
            t.add("gone", "%s (fid=%d acked gen=%d) missing" % (name, fid, e["ack"]))
            continue
        if len(blocks) != e["nblk"]:
            t.add("missing" if len(blocks) < e["nblk"] else "future",
                  "%s (fid=%d) has %d blocks, acked %d" % (name, fid, len(blocks), e["nblk"]))
        for b, data in enumerate(blocks[:e["nblk"]]):
            st, f = parse(data)
            where = "%s fid=%d block=%d acked=%d attempted=%d" % (name, fid, b, e["ack"], e["att"])
            if st == "zero":
                t.add("missing", where + " reads zeros")
            elif st == "torn":
                t.add("torn", where)
            elif f[0] != run or f[2] != fid or f[3] != b:
                t.add("foreign", where + " holds fid=%d block=%d gen=%d node=%d" % (f[2], f[3], f[4], f[1]))
            elif f[4] < e["ack"]:
                t.add("stale", where + " holds gen=%d" % f[4])
            elif f[4] > e["att"]:
                t.add("future", where + " holds gen=%d" % f[4])
            else:
                t.add("ok")
    for d in (a.dir, os.path.join(a.dir, SAMEFILE_SUB)):
        try:
            present = os.listdir(d)
        except FileNotFoundError:
            continue
        for name in present:
            p = os.path.join(d, name)
            if os.path.isdir(p):
                continue
            if d != a.dir or name not in names:
                t.add("stale", "%s exists: no ledger leaves a file there" % p)
    return t.report(" names=%d" % len(names))


# --- reflink: clones of every node's file, made at once, then the source rewritten ---------------
# Four phases, each on every node at once, the caller waiting for all between them:
#   reflink-src    node K writes its source (fid K*1e6+9), gen 1, durable
#   reflink-clone  node K clones every node's source --copies times with FICLONE; each clone, read
#                  back at once, must equal its source; then a random quarter of its blocks are
#                  rewritten with the clone's own stamps and it must read back exactly again
#   reflink-cow    node K rewrites a random quarter of its own source (gen 2) while it deletes
#                  every odd copy of its own clones: the source's copy-on-write and the shared
#                  extents' release, at once, beside the other nodes doing the same
#   verify-reflink every source holds gen 2 where it was rewritten and gen 1 elsewhere; every
#                  clone holds its own stamps where it was rewritten and its source's gen 1
#                  everywhere else (a source rewrite showing in a clone is the copy-on-write
#                  failing); a deleted clone is gone; nothing else is in the directory
# Ledger lines: "SRC <sfid> <nblk>", "CLONE <cfid> <sfid>", "CW <cfid> <b,b,...>",
# "SW <sfid> <gen> <b,b,...>", "DEL <cfid>".  A filesystem without FICLONE: the first clone fails
# with EOPNOTSUPP/EINVAL/EXDEV/ENOTTY, reflink-clone prints REFLINK_UNSUPPORTED and exits 3.

FICLONE = 0x40049409


def reflink_src_fid(node):
    return node * 1_000_000 + 9


def reflink_clone_fid(node, src_node, copy):
    return node * 1_000_000 + 600_000 + src_node * 1000 + copy


def cmd_reflink_src(a):
    run = run_id(a.run)
    os.makedirs(a.dir, exist_ok=True)
    sfid = reflink_src_fid(a.node)
    buf = Buf(a.blocks)
    rnd = random.Random(a.seed * 1000003 + a.node * 31 + 3)
    for b in range(a.blocks):
        buf.stamp(b, run, a.node, sfid, b, 1, rnd)
    t = Tally("INTEG_REFLINK_SRC")
    out("W %d 1" % sfid)
    t.timed(a.stall_s, "create+write+fsync source fid=%d" % sfid, create_stamped,
            os.path.join(a.dir, fname(sfid)), buf, a.blocks)
    out("ACK %d 1 %d" % (sfid, a.blocks))
    out("SRC %d %d" % (sfid, a.blocks))
    return t.report(" node=%d" % a.node)


def expect_clone(t, blocks, run, cfid, sfid, nblk, rewritten, where):
    """A clone read back: its own stamp (gen 1) on rewritten blocks, its source's gen 1 elsewhere."""
    if blocks is None:
        t.add("gone", where + ": file missing")
        return
    if len(blocks) != nblk:
        t.add("missing" if len(blocks) < nblk else "future", where + ": %d blocks, want %d" % (len(blocks), nblk))
    for b, data in enumerate(blocks[:nblk]):
        if b in rewritten:
            check_block(t, data, run, cfid, b, 1, False, where + " block=%d (rewritten)" % b)
        else:
            check_block(t, data, run, sfid, b, 1, False, where + " block=%d (shared with fid=%d)" % (b, sfid))


def clone_file(src, dst):
    sfd = os.open(src, os.O_RDONLY)
    try:
        dfd = os.open(dst, os.O_RDWR | os.O_CREAT | os.O_EXCL, 0o644)
        try:
            fcntl.ioctl(dfd, FICLONE, sfd)
            os.fsync(dfd)
        finally:
            os.close(dfd)
    finally:
        os.close(sfd)


def rewrite_blocks(path, buf, picks):
    """Each picked block i of path from buf's slot i, then fsync."""
    fd = os.open(path, os.O_RDWR | ODIRECT)
    try:
        for b in picks:
            os.pwritev(fd, [memoryview(buf.mm)[b * BS:(b + 1) * BS]], b * BS)
        os.fsync(fd)
    finally:
        os.close(fd)


def cmd_reflink_clone(a):
    run = run_id(a.run)
    t = Tally("INTEG_REFLINK_CLONE")
    rnd = random.Random(a.seed * 1000003 + a.node * 31 + 4)
    buf = Buf(a.blocks)
    made = 0
    for c in range(1, a.copies + 1):
        for s in range(1, a.nodes + 1):
            sfid, cfid = reflink_src_fid(s), reflink_clone_fid(a.node, s, c)
            src, dst = os.path.join(a.dir, fname(sfid)), os.path.join(a.dir, fname(cfid))
            try:
                t.timed(a.stall_s, "FICLONE fid=%d -> fid=%d" % (sfid, cfid), clone_file, src, dst)
            except OSError as e:
                if made == 0 and e.errno in (errno.EOPNOTSUPP, errno.EINVAL, errno.EXDEV, errno.ENOTTY):
                    try:
                        os.unlink(dst)
                    except OSError:
                        pass
                    out("REFLINK_UNSUPPORTED errno=%s (%s)" % (errno.errorcode.get(e.errno, e.errno), e.strerror))
                    return 3
                t.add("error", "FICLONE fid=%d -> fid=%d: %s" % (sfid, cfid, e))
                continue
            made += 1
            out("CLONE %d %d" % (cfid, sfid))
            where = "clone fid=%d of fid=%d" % (cfid, sfid)
            expect_clone(t, t.timed(a.stall_s, "read " + where, read_file, dst), run, cfid, sfid, a.blocks, set(), where)
            picks = sorted(rnd.sample(range(a.blocks), a.blocks // 4))
            for b in picks:
                buf.stamp(b, run, a.node, cfid, b, 1, rnd)
            try:
                t.timed(a.stall_s, "rewrite " + where, rewrite_blocks, dst, buf, picks)
            except OSError as e:
                t.add("error", "rewrite %s: %s" % (where, e))
                continue
            out("CW %d %s" % (cfid, ",".join(map(str, picks))))
            expect_clone(t, t.timed(a.stall_s, "read " + where, read_file, dst), run, cfid, sfid, a.blocks, set(picks), where + " after rewrite")
    out("REFLINK_CLONE_DONE node=%d clones=%d" % (a.node, made))
    return t.report(" node=%d clones=%d" % (a.node, made))


def cmd_reflink_cow(a):
    run = run_id(a.run)
    t = Tally("INTEG_REFLINK_COW")
    rnd = random.Random(a.seed * 1000003 + a.node * 31 + 5)
    sfid = reflink_src_fid(a.node)
    path = os.path.join(a.dir, fname(sfid))
    picks = sorted(rnd.sample(range(a.blocks), a.blocks // 4))
    buf = Buf(a.blocks)
    for b in picks:
        buf.stamp(b, run, a.node, sfid, b, 2, rnd)
    victims = [os.path.join(a.dir, fname(reflink_clone_fid(a.node, s, c)))
               for c in range(1, a.copies + 1, 2) for s in range(1, a.nodes + 1)]

    def deleter():
        for v in victims:
            try:
                t.timed(a.stall_s, "unlink " + v, os.unlink, v)
                out("DEL %d" % int(os.path.basename(v)[1:-4]))
            except FileNotFoundError:
                pass                # its clone was never made (a failed FICLONE, counted then)
            except OSError as e:
                t.add("error", "unlink %s: %s" % (v, e))
    th = threading.Thread(target=deleter)
    th.start()
    out("W %d 2" % sfid)
    try:
        t.timed(a.stall_s, "rewrite source fid=%d" % sfid, rewrite_blocks, path, buf, picks)
        out("SW %d 2 %s" % (sfid, ",".join(map(str, picks))))
    except OSError as e:
        t.add("error", "rewrite source fid=%d: %s" % (sfid, e))
    th.join()
    out("REFLINK_COW_DONE node=%d rewritten=%d deleted=%d" % (a.node, len(picks), len(victims)))
    return t.report(" node=%d" % a.node)


def cmd_verify_reflink(a):
    run = run_id(a.run)
    srcs, clones, cw, sw, dels = {}, {}, {}, {}, set()
    for p in a.ledgers:
        with open(p, errors="replace") as f:
            for line in f:
                w = line.split()
                try:
                    if len(w) == 3 and w[0] == "SRC":
                        srcs[int(w[1])] = int(w[2])
                    elif len(w) == 3 and w[0] == "CLONE":
                        clones[int(w[1])] = int(w[2])
                    elif len(w) == 3 and w[0] == "CW":
                        cw[int(w[1])] = set(int(x) for x in w[2].split(","))
                    elif len(w) == 4 and w[0] == "SW":
                        sw[int(w[1])] = set(int(x) for x in w[3].split(","))
                    elif len(w) == 2 and w[0] == "DEL":
                        dels.add(int(w[1]))
                except ValueError:
                    continue
    t = Tally("INTEG_REFLINK")
    for sfid, nblk in sorted(srcs.items()):
        where = "source fid=%d" % sfid
        blocks = read_file(os.path.join(a.dir, fname(sfid)))
        if blocks is None:
            t.add("gone", where + ": file missing")
            continue
        if len(blocks) != nblk:
            t.add("missing", where + ": %d blocks, want %d" % (len(blocks), nblk))
        for b, data in enumerate(blocks[:nblk]):
            check_block(t, data, run, sfid, b, 2 if b in sw.get(sfid, ()) else 1, False, where + " block=%d" % b)
    for cfid, sfid in sorted(clones.items()):
        path = os.path.join(a.dir, fname(cfid))
        if cfid in dels:
            if os.path.exists(path):
                t.add("stale", "clone fid=%d was deleted but exists" % cfid)
            continue
        where = "clone fid=%d of fid=%d" % (cfid, sfid)
        expect_clone(t, read_file(path), run, cfid, sfid, srcs.get(sfid, a.blocks), cw.get(cfid, set()), where)
    known = {fname(f) for f in srcs} | {fname(f) for f in clones if f not in dels}
    deleted = {fname(f) for f in dels}      # a deleted clone back is counted above, once
    for name in os.listdir(a.dir):
        if name not in known and name not in deleted:
            t.add("stale", "%s exists: no ledger leaves a file there" % name)
    return t.report(" sources=%d clones=%d deleted=%d" % (len(srcs), len(clones), len(dels)))


# --- soak: long contention on one directory's names and one file's lock -------------------------
# Every node, for --seconds, two threads:
#   names    in <dir>/ns: create a temp file t<node>.<i> (O_EXCL) holding one stamped block and
#            rename it over one of 64 shared names x<j>; unlink a shared name; read a shared
#            name (whatever it holds must be one complete stamp of a file some node created, at
#            block 0, this run); list the directory.  ENOENT on a shared name another node just
#            removed is expected; every other error is counted.
#   counter  a POSIX lock on <dir>/counter.dat, then read its block (the counter, as the gen of
#            its stamp), write counter+1, fsync, unlock; "INC <value>" for every value written.
#            Under a lock that excludes the other nodes every value 1..total is written exactly
#            once (verify-soak); two nodes writing the same value is a lost update.
# Any one operation slower than --stall-s is a stall.  Ledger lines: "W/ACK <fid>" for each temp
# file, "REN <fid> <j>", "INC <value>".

SOAK_NAMES = 64
COUNTER_FID = 888_888_888
# temp file ids: SOAK_FID0 + node * 1e8 + i, a range no other workload's ids reach
SOAK_FID0 = 2_000_000_000


def soak_names(a, run, stop_at, t, res):
    d = os.path.join(a.dir, "ns")
    rnd = random.Random(a.seed * 1000003 + a.node * 31 + 6)
    buf = Buf(1)
    i = ops = 0
    while time.monotonic() < stop_at:
        r = rnd.random()
        j = rnd.randrange(SOAK_NAMES)
        xj = os.path.join(d, "x%d.dat" % j)
        try:
            if r < 0.4:
                i += 1
                fid = SOAK_FID0 + a.node * 100_000_000 + i
                tmp = os.path.join(d, "t%d.%d.dat" % (a.node, i))
                buf.stamp(0, run, a.node, fid, 0, 1, rnd)
                out("W %d 1" % fid)
                t.timed(a.stall_s, "create+write+fsync %s" % tmp, create_stamped, tmp, buf, 1)
                out("ACK %d 1 1" % fid)
                t.timed(a.stall_s, "rename %s over x%d" % (tmp, j), os.rename, tmp, xj)
                out("REN %d %d" % (fid, j))
            elif r < 0.6:
                try:
                    t.timed(a.stall_s, "unlink x%d" % j, os.unlink, xj)
                except FileNotFoundError:
                    pass
            elif r < 0.95:
                try:
                    blocks = t.timed(a.stall_s, "read x%d" % j, read_file, xj)
                except FileNotFoundError:
                    blocks = None
                for data in (blocks or [])[:1]:
                    st, f = parse(data)
                    if st == "torn":
                        t.add("torn", "x%d" % j)
                    elif st == "zero":
                        t.add("missing", "x%d reads zeros" % j)
                    elif f[0] != run or f[3] != 0 or f[2] <= SOAK_FID0:
                        t.add("foreign", "x%d holds run=%x fid=%d block=%d" % (j, f[0], f[2], f[3]))
                    else:
                        t.add("ok")
            else:
                for name in t.timed(a.stall_s, "listdir ns", os.listdir, d):
                    if not (name.startswith(("x", "t")) and name.endswith(".dat")):
                        t.add("foreign", "unexpected name %s" % name)
            ops += 1
        except OSError as e:
            t.add("error", "names op on x%d: %s" % (j, e))
    res["ops"] = ops


def soak_counter(a, run, stop_at, t, res):
    path = os.path.join(a.dir, "counter.dat")
    rnd = random.Random(a.seed * 1000003 + a.node * 31 + 7)
    buf = Buf(1)
    fd = os.open(path, os.O_RDWR | ODIRECT)
    incs = 0
    try:
        while time.monotonic() < stop_at:
            try:
                t.timed(a.stall_s, "lock counter", fcntl.lockf, fd, fcntl.LOCK_EX)
                try:
                    got = t.timed(a.stall_s, "read counter", os.preadv, fd, [buf.view(1)], 0)
                    st, f = parse(bytes(buf.mm[:BS])) if got == BS else ("zero", None)
                    if st != "stamped" or f[0] != run or f[2] != COUNTER_FID:
                        t.add("torn" if st == "torn" else "foreign", "counter block reads %s" % st)
                        break
                    v = f[4] + 1
                    buf.stamp(0, run, a.node, COUNTER_FID, 0, v, rnd)
                    t.timed(a.stall_s, "write+fsync counter %d" % v, write_sync, fd, buf, 1)
                    out("INC %d" % v)
                    incs += 1
                    t.add("ok")
                finally:
                    fcntl.lockf(fd, fcntl.LOCK_UN)
            except OSError as e:
                t.add("error", "counter: %s" % e)
                break
            time.sleep(rnd.uniform(0, 0.002))
    finally:
        os.close(fd)
    res["incs"] = incs


def cmd_soak_init(a):
    """The shared directory and the counter at 0, once, from one node, before the soak."""
    run = run_id(a.run)
    os.makedirs(os.path.join(a.dir, "ns"), exist_ok=True)
    buf = Buf(1)
    buf.stamp(0, run, a.node, COUNTER_FID, 0, 0)
    create_stamped(os.path.join(a.dir, "counter.dat"), buf, 1)
    out("SOAK_INIT_DONE")
    return 0


def cmd_soak(a):
    run = run_id(a.run)
    t0 = time.monotonic()
    tn, tc = Tally("INTEG_SOAK_NAMES"), Tally("INTEG_SOAK_COUNTER")
    rn, rc = {}, {}
    run_watched(a, [threading.Thread(target=soak_names, args=(a, run, t0 + a.seconds, tn, rn)),
                    threading.Thread(target=soak_counter, args=(a, run, t0 + a.seconds, tc, rc))])
    out("SOAK_DONE node=%d ops=%d incs=%d seconds=%.0f" % (a.node, rn.get("ops", 0), rc.get("incs", 0), time.monotonic() - t0))
    r1 = tn.report(" node=%d" % a.node)
    r2 = tc.report(" node=%d" % a.node)
    return 1 if r1 or r2 or "ops" not in rn or "incs" not in rc else 0


def cmd_verify_soak(a):
    """Every counter value written exactly once and the counter at their number; every shared name
    holds a temp file some node acknowledged and renamed there, each file under one name at most;
    no temp file left."""
    run = run_id(a.run)
    led = read_ledgers(a.ledgers)
    incs, renamed = {}, {}
    for p in a.ledgers:
        with open(p, errors="replace") as f:
            for line in f:
                w = line.split()
                try:
                    if len(w) == 2 and w[0] == "INC":
                        incs[int(w[1])] = incs.get(int(w[1]), 0) + 1
                    elif len(w) == 3 and w[0] == "REN":
                        renamed.setdefault(int(w[1]), set()).add(int(w[2]))
                except ValueError:
                    continue
    t = Tally("INTEG_SOAK")
    total = sum(incs.values())
    dup = sorted(v for v, c in incs.items() if c > 1)
    for v in dup[:20]:
        t.add("stale", "counter value %d written %d times: a lost update" % (v, incs[v]))
    t.c["stale"] += max(0, len(dup) - 20)
    gaps = [v for v in range(1, total + 1) if v not in incs]
    for v in gaps[:20]:
        t.add("missing", "counter value %d never written" % v)
    t.c["missing"] += max(0, len(gaps) - 20)
    blocks = read_file(os.path.join(a.dir, "counter.dat"), 1)
    st, f = parse(blocks[0]) if blocks else ("zero", None)
    if st != "stamped" or f[2] != COUNTER_FID:
        t.add("torn" if st == "torn" else "missing", "counter.dat reads %s" % st)
    elif f[4] != max(incs, default=0):
        t.add("stale" if f[4] < max(incs, default=0) else "future",
              "counter.dat holds %d, the highest value written is %d" % (f[4], max(incs, default=0)))
    else:
        t.add("ok")
    seen = {}
    d = os.path.join(a.dir, "ns")
    for name in sorted(os.listdir(d)):
        p = os.path.join(d, name)
        if name.startswith("t"):
            t.add("unrenamed", "temp file %s left (never renamed)" % name)
            continue
        blocks = read_file(p, 1)
        st, f = parse(blocks[0]) if blocks else ("zero", None)
        if st != "stamped":
            t.add("torn" if st == "torn" else "missing", "%s reads %s" % (name, st))
            continue
        fid = f[2]
        if f[0] != run or f[3] != 0:
            t.add("foreign", "%s holds run=%x block=%d" % (name, f[0], f[3]))
        elif fid not in led or not led[fid]["ack"]:
            t.add("future", "%s holds fid=%d, which no node acknowledged" % (name, fid))
        elif int(name[1:-4]) not in renamed.get(fid, ()):
            t.add("foreign", "%s holds fid=%d, renamed only to x%s" % (name, fid, sorted(renamed.get(fid, ()))))
        elif fid in seen:
            t.add("foreign", "fid=%d is under %s and %s" % (fid, seen[fid], name))
        else:
            seen[fid] = name
            t.add("ok")
    return t.report(" increments=%d names=%d" % (total, len(seen)))


def main():
    p = argparse.ArgumentParser()
    s = p.add_subparsers(dest="cmd", required=True)
    for name in ("ledger", "verify", "overlap", "verify-overlap", "raw-read", "raw-write", "churn",
                 "verify-churn", "samefile", "verify-samefile", "reflink-src", "reflink-clone",
                 "reflink-cow", "verify-reflink", "soak-init", "soak", "verify-soak"):
        q = s.add_parser(name)
        q.add_argument("--mode", choices=("replace", "truncate", "rename"))
        q.add_argument("--target", type=int)
        q.add_argument("--nodes", type=int, default=1)
        q.add_argument("--copies", type=int, default=8)
        q.add_argument("--stall-s", type=float, default=30.0,
                       help="an operation slower than this is a stall (data/release_policy.json stall_limit_s)")
        q.add_argument("--stacks", help="samefile, soak: write kernel stacks here while an operation is slow (watch_ops)")
        q.add_argument("--stacks-s", type=float, default=5.0, help="samefile, soak: how slow, in seconds")
        q.add_argument("--run", required=True)
        q.add_argument("--dir")
        q.add_argument("--file")
        q.add_argument("--node", type=int, default=0)
        q.add_argument("--owner", type=int)
        q.add_argument("--gen-base", type=int, default=0)
        q.add_argument("--files", type=int, default=16)
        q.add_argument("--blocks", type=int, default=64)
        q.add_argument("--gens", type=int, default=0)
        q.add_argument("--seconds", type=float, default=0)
        q.add_argument("--port", type=int, default=9750)
        q.add_argument("--peer")
        q.add_argument("--seed", type=int, default=1)
        q.add_argument("ledgers", nargs="*")
    a = p.parse_args()
    global PAYLOAD
    PAYLOAD = random.Random(a.seed * 1000003 + a.node)
    fn = {"ledger": cmd_ledger, "verify": cmd_verify, "overlap": cmd_overlap,
          "verify-overlap": cmd_verify_overlap, "raw-read": cmd_raw_read,
          "raw-write": cmd_raw_write, "churn": cmd_churn, "verify-churn": cmd_verify_churn,
          "samefile": cmd_samefile, "verify-samefile": cmd_verify_samefile,
          "reflink-src": cmd_reflink_src, "reflink-clone": cmd_reflink_clone,
          "reflink-cow": cmd_reflink_cow, "verify-reflink": cmd_verify_reflink,
          "soak-init": cmd_soak_init, "soak": cmd_soak, "verify-soak": cmd_verify_soak}[a.cmd]
    if a.cmd == "samefile" and (a.mode is None or a.target is None or a.dir is None or not a.node):
        p.error("samefile needs --mode, --dir, --node and --target")
    sys.exit(fn(a) or 0)


if __name__ == "__main__":
    main()
