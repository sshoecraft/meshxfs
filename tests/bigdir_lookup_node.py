#!/usr/bin/env python3
"""One node's part of tests/bigdir_lookup_lap.sh: name lookups in one large shared directory while a peer changes it.

  bigdir_lookup_node.py make DIR FILES
      creates FILES names of about 200 characters, each file with a block allocated at once (fallocate), so that the
      directory's own blocks lie scattered between the files' and its block map outgrows the inode (a btree map)
  bigdir_lookup_node.py run DIR NODE SECONDS CHANGE_MS
      node 1 changes the directory every CHANGE_MS milliseconds: it creates one name and removes the one it made two
      changes earlier.  Every other node looks names up as fast as it can: three names that never exist (each a new
      one, so no cached answer serves it), then one that always does.

Prints one line:
  BIGDIR node=<k> role=<writer|reader> ops=<n> slowest_ms=<x> p99_ms=<x> p50_ms=<x> bad=<answers that were wrong> first_bad=<name:answer>
A wrong answer is a name that never existed found, a name that always exists missing, or any other error.
"""
import os
import random
import sys
import time

PAD = "x" * 185


def kept(i):
    return "keep%06d_%s" % (i, PAD)


def make(top, files):
    for i in range(files):
        fd = os.open(os.path.join(top, kept(i)), os.O_CREAT | os.O_WRONLY, 0o644)
        os.posix_fallocate(fd, 0, 4096)
        os.close(fd)
    os.sync()
    print("MADE %d" % files, flush=True)


def timed(took, what, *args):
    t0 = time.monotonic()
    try:
        what(*args)
        answer = "ok"
    except FileNotFoundError:
        answer = "enoent"
    except OSError as e:
        answer = "errno%d" % e.errno
    took.append(time.monotonic() - t0)
    return answer


def create(path):
    os.close(os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o644))


def run(top, node, seconds, change_ms):
    took, bad, first = [], 0, ""
    end = time.monotonic() + seconds
    files = len([n for n in os.listdir(top) if n.startswith("keep")])
    rng = random.Random(node)
    n = 0
    while time.monotonic() < end:
        n += 1
        if node == 1:
            name = "chg%08d_%s" % (n, PAD)
            answer, want = timed(took, create, os.path.join(top, name)), "ok"
            if n > 2:
                gone = "chg%08d_%s" % (n - 2, PAD)
                timed(took, os.unlink, os.path.join(top, gone))
            time.sleep(change_ms / 1000.0)
        elif n % 4:
            name, want = "none%d_%08d_%s" % (node, n, PAD), "enoent"
            answer = timed(took, os.stat, os.path.join(top, name))
        else:
            name, want = kept(rng.randrange(files)), "ok"
            answer = timed(took, os.stat, os.path.join(top, name))
        if answer != want:
            bad += 1
            first = first or "%s:%s" % (name[:20], answer)
    if node == 1:
        for i in range(max(1, n - 1), n + 1):
            os.unlink(os.path.join(top, "chg%08d_%s" % (i, PAD)))
    took.sort()
    print("BIGDIR node=%d role=%s ops=%d slowest_ms=%.1f p99_ms=%.2f p50_ms=%.2f bad=%d first_bad=%s" % (
        node, "writer" if node == 1 else "reader", len(took), took[-1] * 1000, took[int(len(took) * 0.99)] * 1000,
        took[len(took) // 2] * 1000, bad, first or "-"), flush=True)


if sys.argv[1] == "make":
    make(sys.argv[2], int(sys.argv[3]))
else:
    run(sys.argv[2], int(sys.argv[3]), float(sys.argv[4]), float(sys.argv[5]))
