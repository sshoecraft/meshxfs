#!/usr/bin/env python3
"""caw_claim_dup_load.py -- one node's load for tests/caw_claim_dup_lap.sh.

  caw_claim_dup_load.py <dir> make <dirs>
  caw_claim_dup_load.py <dir> run <rank> <dirs> <rounds> <start_epoch> <period_s>

Every round all nodes give their cached inode locks back (sync, drop_caches=2), wait for the round's common
wall-clock start and then, directory by directory in one order, create the round's name with O_EXCL.  No node
holds the directory's lock at that moment, so all of them claim a slot for it at once.  Exactly one create of a
name may succeed; two successes mean two nodes held the directory exclusively.

Prints WIN <dir> <round> for each success and one LOAD line.  An EIO ends the run: the filesystem is gone.
"""
import errno
import os
import sys
import time

top = sys.argv[1]
if sys.argv[2] == "make":
    for d in range(int(sys.argv[3])):
        os.makedirs("%s/d%03d" % (top, d))
    os.sync()
    print("MAKE_DONE")
    sys.exit(0)
rank, dirs, rounds = int(sys.argv[3]), int(sys.argv[4]), int(sys.argv[5])
start, period = float(sys.argv[6]), float(sys.argv[7])
wins = exist = late = ops = 0
worst = 0.0
errs = {}
for r in range(rounds):
    os.sync()
    # a recently used dentry survives the first passes
    for i in range(4):
        with open("/proc/sys/vm/drop_caches", "w") as f:
            f.write("2")
    wait = start + r * period - time.time()
    if wait > 0:
        time.sleep(wait)
    else:
        late += 1
    for d in range(dirs):
        t = time.monotonic()
        try:
            fd = os.open("%s/d%03d/r%03d" % (top, d, r), os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o644)
            os.write(fd, b"%d\n" % rank)
            os.close(fd)
            wins += 1
            print("WIN %d %d" % (d, r))
        except FileExistsError:
            exist += 1
        except OSError as e:
            errs[e.errno] = errs.get(e.errno, 0) + 1
            if e.errno == errno.EIO:
                break
        ops += 1
        worst = max(worst, time.monotonic() - t)
    if errno.EIO in errs:
        break
print("LOAD rank=%d ops=%d wins=%d exist=%d late=%d max_op_s=%.1f errs=%s" % (
    rank, ops, wins, exist, late, worst, ",".join("%d:%d" % kv for kv in sorted(errs.items())) or "none"))
