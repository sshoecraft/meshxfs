#!/usr/bin/env python3
"""stack_profile.py -- where this node's time inside the filesystem goes, by sampled kernel stacks.

  stack_profile.py <seconds> [every_s=0.25] [comm=python3]

Every <every_s> seconds: the kernel stack of each thread of processes named <comm> that is inside mxfs, and of each
kernel thread inside mxfs.  One line a thread and sample,

  S <utc seconds> <U|K> <tid> <comm> <func < func < ...>

innermost function first, mxfs and block-layer functions only.  Wall-clock stamps, so that the samples of several
nodes can be laid side by side: while every node waits for one lock, the node whose line is not a wait holds it.
Runs on a node, as root.  Read by tests/samefile_rename_lap.sh.
"""
import os
import sys
import time

seconds = float(sys.argv[1])
every = float(sys.argv[2]) if len(sys.argv) > 2 else 0.25
comm = sys.argv[3] if len(sys.argv) > 3 else "python3"
ALSO = ("blk_execute_rq", "submit_bio_wait", "io_schedule", "schedule_timeout", "msleep", "rwsem_down", "__mutex_lock")


def read(path):
    try:
        with open(path) as f:
            return f.read()
    except OSError:
        return ""


def functions(stack):
    out, inside = [], False
    for line in stack.split("\n"):
        name = line.split(" ", 1)[-1]
        if "[mxfs]" in name:
            inside = True
            out.append(name.split("+")[0])
        elif name.startswith(ALSO):
            out.append(name.split("+")[0])
    return out if inside else []


end = time.monotonic() + seconds
samples = 0
print("PROFILE_START %.3f" % time.time())
while time.monotonic() < end:
    t0 = time.monotonic()
    now = time.time()
    samples += 1
    for pid in os.listdir("/proc"):
        if not pid.isdigit() or int(pid) == os.getpid():
            continue
        stat = read("/proc/%s/stat" % pid)
        if not stat:
            continue
        name = stat[stat.index("(") + 1:stat.rindex(")")]
        kernel = bool(int(stat.rsplit(")", 1)[1].split()[6]) & 0x200000)       # PF_KTHREAD
        if not kernel and name != comm:
            continue
        for tid in ([pid] if kernel else os.listdir("/proc/%s/task" % pid)):
            f = functions(read("/proc/%s/task/%s/stack" % (pid, tid)))
            if f:
                print("S %.3f %s %s %s %s" % (now, "K" if kernel else "U", tid, name.replace(" ", "_"), "<".join(f)))
    left = every - (time.monotonic() - t0)
    if left > 0:
        time.sleep(left)
print("PROFILE_END samples=%d" % samples)
