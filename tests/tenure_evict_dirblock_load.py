#!/usr/bin/env python3
"""tenure_evict_dirblock_load.py <dir> <node> <seconds> <threads> -- one node's load for
tests/tenure_evict_dirblock_lap.sh: creates, renames over shared names and unlinks in one shared
directory, with inode reclaim driven beside them (drop_caches=2, inodes and dentries only).

  tenure_evict_dirblock_load.py <dir> prefill <files>    fill the directory first (one node)

Prints LOAD node=.. ops=.. max_op_s=.. over5s=.. over20s=.. errs=<errno:count,...>.
An EIO ends the thread: the filesystem is gone.
"""
import errno
import os
import random
import sys
import threading
import time

d = sys.argv[1]
if sys.argv[2] == "prefill":
    os.makedirs(d, exist_ok=True)
    for i in range(int(sys.argv[3])):
        os.close(os.open("%s/prefill-long-name-%06d" % (d, i), os.O_CREAT | os.O_WRONLY, 0o644))
    print("PREFILL_DONE", len(os.listdir(d)))
    sys.exit(0)
node, seconds, threads = sys.argv[2], float(sys.argv[3]), int(sys.argv[4])
stop = time.monotonic() + seconds
lock = threading.Lock()
tot = {"ops": 0, "max": 0.0, "o5": 0, "o20": 0}
errs = {}


def timed(fn, *a):
    t = time.monotonic()
    try:
        return fn(*a)
    finally:
        w = time.monotonic() - t
        with lock:
            tot["ops"] += 1
            tot["max"] = max(tot["max"], w)
            tot["o5"] += w > 5
            tot["o20"] += w > 20


def create(p):
    os.close(os.open(p, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o644))


def load(k):
    rnd = random.Random("%s.%d" % (node, k))
    i = 0
    while time.monotonic() < stop:
        i += 1
        tmp = "%s/t.%s.%d.%d" % (d, node, k, i)
        try:
            timed(create, tmp)
            if rnd.random() < 0.5:
                timed(os.rename, tmp, "%s/x%d" % (d, rnd.randrange(64)))
            else:
                timed(os.unlink, tmp)
        except OSError as e:
            with lock:
                errs[e.errno] = errs.get(e.errno, 0) + 1
            if e.errno == errno.EIO:
                return


def reclaim():
    while time.monotonic() < stop:
        with open("/proc/sys/vm/drop_caches", "w") as f:
            f.write("2")
        time.sleep(0.05)


ts = [threading.Thread(target=load, args=(k,)) for k in range(threads)] + [threading.Thread(target=reclaim)]
for t in ts:
    t.start()
for t in ts:
    t.join()
print("LOAD node=%s ops=%d max_op_s=%.1f over5s=%d over20s=%d errs=%s" % (
    node, tot["ops"], tot["max"], tot["o5"], tot["o20"],
    ",".join("%d:%d" % kv for kv in sorted(errs.items())) or "none"))
