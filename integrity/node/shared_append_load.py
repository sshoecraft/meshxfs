#!/usr/bin/env python3
"""Load on files all nodes share, with several processes on every node, whose result tells whether two nodes ever held one
file at once or a process worked on an old copy of one.

  shared_append_load.py init <dir> <files>
  shared_append_load.py run <dir> <node> <seconds> <processes> <files> [<stall limit in seconds, default 30>]
  shared_append_load.py verify <dir> <files> <nodes> <ledger>...
  shared_append_load.py turns <ledger>...

init (once, on one node): the shared files f0.., the counters c0 and c1, the directories n0 and n1.
run (on every working node at the same time, into one directory): each process does one of these in turn, at random:
  append  open a shared file, write one numbered line at its end, close it.  The place is taken from the file's size, so
          two nodes that hold the file at once write to the same place and one line is gone; so does a process that writes
          before its node has read the file again after another node's turn.
  count   read a number, add one and write it back, under a POSIX lock.  Two holders lose an increment.
  name    make a file in one shared directory, move an older one to the other, remove the oldest.  Two holders lose a name.
It prints the ledger of what the filesystem said was done:
  APP <file> <node>.<process> <lines>      CTR <file> <increments>      NAME <directory>/<name>
  OPS node= process= ops= slowest_ms= slowest=<operation> errors= first=<text>
  STALL <operation> took <seconds> start_utc= end_utc=      one operation (one system call) longer than the limit
  T <file> <node>.<process> <line> <real time in microseconds when its write returned>: where a lost line belongs in the
  kernel logs (tests/lost_append_window.py)
  C <counter> <node>.<process> <value written> <asked> <got the lock> <gave it back>     real time in microseconds
  INTEG_APPEND_LIVE ok=<operations> error= stall= slowest_ms= slowest=     this node's sum; exit 1 on an error or a stall
turns (anywhere, on all nodes' ledgers): how the counters' locks went round, one line for each counter:
  TURNS <counter> turns= per_s= held_ms_p50= wait_ms_p50= wait_ms_p99= wait_ms_max= passed_p50= passed_max= nodes_min= nodes_max=
  passed: turns others took between a call and its lock (a queue of W waiters passes nobody over more than W times);
  nodes_min, nodes_max: the turns of the node that had fewest and most
verify (on any node, after a sync on all of them): reads every file and both directories, compares them with the ledgers of
the <nodes> working nodes (one file each, or all in one: /dev/stdin):
  VERIFY lines= missing= twice= disorder= strange= counter_off= names= names_missing= names_extra= load_errors= nodes=
  INTEG_APPEND ok=<lines> and the same in the integrity suite's words
and up to 20 PROBLEM lines, and LOST <file> <node>.<process> <first>-<last> for every run of missing lines.  Exit 1 on any
problem, also when a node's ledger is not whole.
"""
import fcntl
import multiprocessing
import os
import random
import sys
import time

WIDTH = 24
COUNTERS = 2
KEEP = 12


class Clock:
    """Times every operation by itself: what an application waits for is one system call."""

    def __init__(self, limit):
        self.limit, self.ops, self.slowest, self.what, self.lines = limit, 0, 0.0, "none", []

    def __call__(self, label, fn, *args):
        t0, wall = time.monotonic(), time.time()
        try:
            return fn(*args)
        finally:
            took = time.monotonic() - t0
            if took > self.slowest:
                self.slowest, self.what = took, label
            if took > self.limit:
                self.lines.append("STALL %s took %.3f start_utc=%s end_utc=%s" % (
                    label.replace(" ", "_"), took, utc(wall), utc(wall + took)))


def utc(t):
    return time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime(t)) + ".%03dZ" % (t % 1 * 1000)


def one_append(clock, name, path, text, sync):
    fd = clock("open " + name, os.open, path, os.O_WRONLY | os.O_APPEND)
    try:
        n = clock("append " + name, os.write, fd, text)
        if n != len(text):
            raise OSError("short append: %d of %d bytes" % (n, len(text)))
        if sync:
            clock("fsync " + name, os.fsync, fd)
    finally:
        clock("close " + name, os.close, fd)


def one_count(clock, name, path):
    fd = clock("open " + name, os.open, path, os.O_RDWR)
    try:
        asked = time.time_ns()
        clock("lock " + name, fcntl.lockf, fd, fcntl.LOCK_EX)
        got = time.time_ns()
        value = int(clock("read " + name, os.pread, fd, 32, 0) or b"0")
        clock("write " + name, os.pwrite, fd, b"%020d" % (value + 1), 0)
        clock("unlock " + name, fcntl.lockf, fd, fcntl.LOCK_UN)
        return "%d %d %d %d" % (value + 1, asked // 1000, got // 1000, time.time_ns() // 1000)
    finally:
        clock("close " + name, os.close, fd)


def make_name(path):
    os.close(os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o644))


def worker(top, node, p, stop_at, files, limit, results):
    rnd = random.Random(node * 1009 + p)
    apps, counts, live, serial, stamps = [0] * files, [0] * COUNTERS, [], 0, []
    clock, ops, errors, first = Clock(limit), 0, 0, ""
    while time.monotonic() < stop_at:
        pick = rnd.random()
        try:
            if pick < 0.6:
                f = rnd.randrange(files)
                label = "append f%d" % f
                text = ("%d.%d.%d" % (node, p, apps[f] + 1)).ljust(WIDTH - 1).encode() + b"\n"
                one_append(clock, "f%d" % f, "%s/f%d" % (top, f), text, rnd.random() < 0.1)
                apps[f] += 1
                stamps.append("T f%d %d.%d %d %d" % (f, node, p, apps[f], time.time_ns() // 1000))
            elif pick < 0.75:
                c = rnd.randrange(COUNTERS)
                label = "count c%d" % c
                stamps.append("C c%d %d.%d %s" % (c, node, p, one_count(clock, "c%d" % c, "%s/c%d" % (top, c))))
                counts[c] += 1
            else:
                serial += 1
                name = "%d.%d.%d" % (node, p, serial)
                label = "create n0/%s" % name
                clock(label, make_name, "%s/n0/%s" % (top, name))
                live.append("n0/" + name)
                if len(live) > KEEP // 2 and live[-KEEP // 2].startswith("n0/"):
                    old = live[-KEEP // 2]
                    label = "rename " + old
                    clock(label, os.rename, "%s/%s" % (top, old), "%s/n1/%s" % (top, old[3:]))
                    live[-KEEP // 2] = "n1/" + old[3:]
                if len(live) > KEEP:
                    label = "unlink " + live[0]
                    clock(label, os.unlink, "%s/%s" % (top, live[0]))
                    live.pop(0)
        except (OSError, ValueError) as e:
            errors += 1
            first = first or "%s: %s" % (label, e)
            if errors >= 20:
                break
        ops += 1
    lines = ["APP f%d %d.%d %d" % (f, node, p, n) for f, n in enumerate(apps)]
    lines += ["CTR c%d %d" % (c, n) for c, n in enumerate(counts)]
    lines += ["NAME " + n for n in live]
    lines.append("OPS node=%d process=%d ops=%d slowest_ms=%d slowest=%s errors=%d first=%s" % (
        node, p, ops, clock.slowest * 1000, clock.what.replace(" ", "_"), errors, first.replace(" ", "_") or "none"))
    results.put((lines + clock.lines + stamps, ops, errors, len(clock.lines), clock.slowest, clock.what))


def init(top, files):
    os.makedirs(top + "/n0")
    os.mkdir(top + "/n1")
    for f in range(files):
        make_name("%s/f%d" % (top, f))
    for c in range(COUNTERS):
        with open("%s/c%d" % (top, c), "wb") as fh:
            fh.write(b"%020d" % 0)
    os.sync()
    for name in sorted(os.listdir(top)):
        print("INO %s/%s %d" % (top, name, os.stat("%s/%s" % (top, name)).st_ino))
    print("INIT_DONE")
    return 0


def run(top, node, seconds, processes, files, limit):
    results = multiprocessing.Queue()
    stop_at = time.monotonic() + seconds
    procs = [multiprocessing.Process(target=worker, args=(top, node, p, stop_at, files, limit, results)) for p in range(processes)]
    for proc in procs:
        proc.start()
    ops = errors = stalls = 0
    slowest, what = 0.0, "none"
    for proc in procs:
        lines, o, e, s, t, w = results.get()
        print("\n".join(lines))
        ops, errors, stalls = ops + o, errors + e, stalls + s
        if t > slowest:
            slowest, what = t, w
    for proc in procs:
        proc.join()
    print("INTEG_APPEND_LIVE ok=%d error=%d stall=%d slowest_ms=%d slowest=%s" % (
        ops, errors, stalls, slowest * 1000, what.replace(" ", "_")))
    print("LOAD_DONE node=%d" % node)
    return 1 if errors or stalls else 0


def verify(top, files, nodes, ledgers):
    want, counts, names, load_errors, done = {}, {}, set(), 0, 0
    for path in ledgers:
        with open(path, errors="replace") as fh:
            for line in fh:
                word = line.split()
                if line.startswith("APP "):
                    want[(word[1], word[2])] = int(word[3])
                elif line.startswith("CTR "):
                    counts[word[1]] = counts.get(word[1], 0) + int(word[2])
                elif line.startswith("NAME "):
                    names.add(word[1])
                elif line.startswith("OPS "):
                    load_errors += int(line.split(" errors=")[1].split()[0])
                elif line.startswith("LOAD_DONE "):
                    done += 1
    problems = []
    lines = missing = twice = disorder = strange = counter_off = 0
    for f in range(files):
        seen = {}
        with open("%s/f%d" % (top, f), "rb") as fh:
            data = fh.read()
        for at in range(0, len(data), WIDTH):
            text = data[at:at + WIDTH]
            word = text.decode(errors="replace").rstrip().split(".")
            if len(text) != WIDTH or not text.endswith(b"\n") or len(word) != 3 or not all(x.isdigit() for x in word):
                strange += 1
                problems.append("f%d at %d: %r" % (f, at, text[:WIDTH]))
                continue
            seen.setdefault("%s.%s" % (word[0], word[1]), []).append(int(word[2]))
            lines += 1
        writers = {w for (name, w) in want if name == "f%d" % f} | set(seen)
        for w in sorted(writers):
            got, upto = seen.get(w, []), want.get(("f%d" % f, w), 0)
            lost = sorted(set(range(1, upto + 1)) - set(got))
            missing += len(lost)
            twice += len(got) - len(set(got))
            strange += len([n for n in set(got) if n > upto])
            if got != sorted(got):
                disorder += 1
                problems.append("f%d writer %s: its lines are out of order" % (f, w))
            for n in lost:
                if n - 1 not in lost:
                    print("LOST f%d %s %d-%d" % (f, w, n, next(m for m in range(n, upto + 2) if m + 1 not in lost)))
            if lost:
                problems.append("f%d writer %s: %d of %d lines missing, first %s" % (f, w, len(lost), upto, lost[:5]))
    for c, total in sorted(counts.items()):
        with open("%s/%s" % (top, c), "rb") as fh:
            value = int(fh.read() or b"0")
        if value != total:
            counter_off += abs(value - total)
            problems.append("%s holds %d after %d increments" % (c, value, total))
    have = {"%s/%s" % (d, n) for d in ("n0", "n1") for n in os.listdir("%s/%s" % (top, d))}
    names_missing, names_extra = sorted(names - have), sorted(have - names)
    problems += ["name missing: " + n for n in names_missing[:5]] + ["name nobody left: " + n for n in names_extra[:5]]
    for text in problems[:20]:
        print("PROBLEM " + text)
    print("VERIFY lines=%d missing=%d twice=%d disorder=%d strange=%d counter_off=%d names=%d names_missing=%d names_extra=%d "
          "load_errors=%d nodes=%d" % (lines, missing, twice, disorder, strange, counter_off, len(have), len(names_missing),
                                         len(names_extra), load_errors, done))
    print("INTEG_APPEND ok=%d missing=%d torn=%d stale=%d foreign=%d gone=%d unrenamed=%d error=%d ledgers=%d" % (
        lines, missing, strange, counter_off, twice + disorder, len(names_missing), len(names_extra), load_errors, done))
    return 1 if problems or load_errors or done != nodes or not lines else 0


def turns(ledgers):
    took = {}
    for path in ledgers:
        with open(path, errors="replace") as fh:
            for line in fh:
                word = line.split()
                if line.startswith("C ") and len(word) == 7:
                    took.setdefault(word[1], []).append((int(word[3]), word[2].split(".")[0], int(word[4]), int(word[5]), int(word[6])))
    for c, all_turns in sorted(took.items()):
        all_turns.sort()                                        # the value written is the turn's place in the order
        got = [t[3] for t in all_turns]
        waits = sorted((t[3] - t[2]) / 1000 for t in all_turns)
        held = sorted((t[4] - t[3]) / 1000 for t in all_turns)
        passed = sorted(sum(1 for at in got[:i] if at > t[2]) for i, t in enumerate(all_turns))
        nodes = [sum(1 for t in all_turns if t[1] == n) for n in {t[1] for t in all_turns}]
        n = len(all_turns)
        print("TURNS %s turns=%d per_s=%.1f held_ms_p50=%d wait_ms_p50=%d wait_ms_p99=%d wait_ms_max=%d passed_p50=%d passed_max=%d "
              "nodes_min=%d nodes_max=%d" % (c, n, n / max(1e-6, (got[-1] - got[0]) / 1e6), held[n // 2], waits[n // 2],
                                              waits[n * 99 // 100], waits[-1], passed[n // 2], passed[-1], min(nodes), max(nodes)))
    return 0 if took else 1


def main():
    if len(sys.argv) == 4 and sys.argv[1] == "init":
        return init(sys.argv[2], int(sys.argv[3]))
    if len(sys.argv) in (7, 8) and sys.argv[1] == "run":
        return run(sys.argv[2], int(sys.argv[3]), float(sys.argv[4]), int(sys.argv[5]), int(sys.argv[6]),
                   float(sys.argv[7]) if len(sys.argv) == 8 else 30.0)
    if len(sys.argv) >= 6 and sys.argv[1] == "verify":
        return verify(sys.argv[2], int(sys.argv[3]), int(sys.argv[4]), sys.argv[5:])
    if len(sys.argv) >= 3 and sys.argv[1] == "turns":
        return turns(sys.argv[2:])
    sys.exit(__doc__)


if __name__ == "__main__":
    sys.exit(main())
