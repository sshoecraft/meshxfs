#!/usr/bin/env python3
"""Several processes of one node creating and removing files in directories spread over every AG.

  shared_ag_churn.py run <node> <mnt> <seconds> <processes> <dirs> [<slot ms>]
  shared_ag_churn.py verify <node> <mnt> <dirs>

run: the directories d.<k> exist (the lap made them, so they lie in AGs both nodes use).  Each process
keeps up to 40 files of 4 to 256 KiB in the half of the directories its node owns, creating one and
removing the oldest in turn, so its transactions change free space and inodes of AGs the other node is
using too.  Half of the files are fsynced; the other half's commits stay in the log's memory for a while.
With <slot ms> the nodes take turns by the clock, A in the even slots and B in the odd ones.  Process w of
each node works in d.<w>: it creates files there, fsyncing each, and removes all but the newest 5 of the
OTHER node's files there.  So each node frees blocks in the AG the other allocates from, starts its turn
on free-space blocks the other wrote last, and forces the log between operations on one grant.  Then
files= is what it created and removed= how many of the other node's files it removed.
  CHURN node=N ok=B files=K ops=N errors=E first=<text> [removed=R]
verify: reads every file of <node>, whose content follows from its name.
  VERIFY node=N files=K bad=B
Runs on a node.
"""
import hashlib
import os
import random
import sys
import time


def content(name, size):
    block = hashlib.sha256(name.encode()).digest() * 128
    return (block * (size // len(block) + 1))[:size]


def mine(node, dirs):
    """the half of the directories this node uses: the same draw on both nodes, one half each"""
    ks = list(range(dirs))
    random.Random(7).shuffle(ks)
    half = sorted(ks[:dirs // 2])
    return half if node == "A" else sorted(set(range(dirs)) - set(half))


def worker(node, mnt, seconds, w, dirs):
    rnd, live, ops, end = random.Random("%s.%d" % (node, w)), [], 0, time.monotonic() + seconds
    ks = mine(node, dirs)
    while time.monotonic() < end:
        size = rnd.choice((4096, 16384, 65536, 262144))
        name = "%s.%d.%d.%d" % (node, w, ops, size)
        path = "%s/d.%d/%s" % (mnt, rnd.choice(ks), name)
        fd = os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o644)
        try:
            os.write(fd, content(name, size))
            if rnd.random() < 0.5:
                os.fsync(fd)
        finally:
            os.close(fd)
        live.append(path)
        ops += 1
        if len(live) > 40:
            os.unlink(live.pop(0))
            ops += 1
    return len(live), ops


def turns(node, mnt, seconds, w, slot):
    rnd, made, removed, end = random.Random("%s.%d" % (node, w)), 0, 0, time.monotonic() + seconds
    d, other = "%s/d.%d" % (mnt, w), "B." if node == "A" else "A."
    while time.monotonic() < end:
        if int(time.time() * 1000 / slot) % 2 != (node == "B"):
            time.sleep(0.002)
            continue
        for _ in range(4):
            size = rnd.choice((4096, 16384, 65536))
            name = "%s.%d.%09d.%d" % (node, w, made, size)
            fd = os.open(d + "/" + name, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o644)
            try:
                os.write(fd, content(name, size))
                os.fsync(fd)
            finally:
                os.close(fd)
            made += 1
        theirs = sorted((n for n in os.listdir(d) if n.startswith(other)), key=lambda n: int(n.split(".")[2]))
        for name in theirs[:-5][:8]:
            os.unlink(d + "/" + name)
            removed += 1
    return made, made + removed, removed


def run(node, mnt, seconds, procs, dirs, slot):
    kids = []
    for w in range(procs):
        r, wr = os.pipe()
        if os.fork() == 0:
            os.close(r)
            try:
                text = "%d %d - %d" % turns(node, mnt, seconds, w, slot) if slot else \
                    "%d %d - 0" % worker(node, mnt, seconds, w, dirs)
            except OSError as e:
                text = "0 0 %s:%s 0" % (os.strerror(e.errno).replace(" ", "_"), e.filename)
            os.write(wr, text.encode())
            os._exit(0)
        os.close(wr)
        kids.append(r)
    files = ops = errors = removed = 0
    first = "-"
    for r in kids:
        with os.fdopen(r) as f:
            got = f.read().split()
        k, n, err, r = got if len(got) == 4 else ("0", "0", "died", "0")
        files, ops, removed = files + int(k), ops + int(n), removed + int(r)
        if err != "-":
            errors, first = errors + 1, first if first != "-" else err
    print("CHURN node=%s ok=%d files=%d ops=%d errors=%d first=%s%s"
          % (node, errors == 0, files, ops, errors, first, " removed=%d" % removed if slot else ""))


def verify(node, mnt, dirs):
    files = bad = 0
    for k in range(dirs):
        d = "%s/d.%d" % (mnt, k)
        for name in os.listdir(d):
            if not name.startswith(node + "."):
                continue
            files += 1
            size = int(name.rsplit(".", 1)[1])
            try:
                with open(d + "/" + name, "rb") as f:
                    same = f.read() == content(name, size)
            except OSError:
                same = False
            if not same:
                bad += 1
                print("BAD %s/%s" % (d, name))
    print("VERIFY node=%s files=%d bad=%d" % (node, files, bad))


if sys.argv[1] == "run":
    run(sys.argv[2], sys.argv[3], int(sys.argv[4]), int(sys.argv[5]), int(sys.argv[6]),
        int(sys.argv[7]) if len(sys.argv) > 7 else 0)
else:
    verify(sys.argv[2], sys.argv[3], int(sys.argv[4]))
