#!/usr/bin/env python3
"""How long the file operations of a node's ordinary programs take, without their help.

  opwatch.py [--slow-s 5] [--stall-s 30] [--skip sync,umount,mount]

For workloads whose programs are not ours (rsync, sha256sum, find), which cannot time their own
calls the way stampio.py does.  A program is inside one operation for as long as a cluster
filesystem's code is on its kernel stack and it has completed no system call: the kernel counts
each task's completed calls (a histogram trigger on raw_syscalls:sys_exit, an instance of its own),
so a program that makes the same call again and again is not taken for one that waits in it.
Sampled every --every seconds, which is the error of every time printed.

Prints an OP line, with the kernel stack, when an operation passes --slow-s, an OPSTALL line when it
passes --stall-s, and at SIGTERM or SIGINT
  OPWATCH samples=N slow=N stalls=N longest_s=X comm=C syscall=S skipped_longest_s=Y
A run without that line measured nothing.  --skip names programs whose one call writes out or walks
everything the node holds (sync): their time follows the data, so it is reported and is no stall.
Runs on a node, as root.
"""
import argparse
import os
import re
import signal
import sys
import time

FS = re.compile(r"\[(mxfs|gfs2|ocfs2|xfs|dlm|ocfs2_dlm)\]")
TRACE = "/sys/kernel/tracing"
INST = TRACE + "/instances/opwatch"
HIST = INST + "/events/raw_syscalls/sys_exit"
TRIGGER = "hist:keys=common_pid:size=32768"
STOP = []


def read(path):
    try:
        with open(path) as f:
            return f.read()
    except OSError:
        return ""


def write(path, text):
    with open(path, "w") as f:
        f.write(text)


def completed():
    """{tid: system calls completed since the watch began}"""
    return {int(m[1]): int(m[2])
            for m in re.finditer(r"common_pid:\s*(\d+) \} hitcount:\s*(\d+)", read(HIST + "/hist"))}


def inside():
    """[(tid, comm, stack)] of every user task with filesystem code on its kernel stack"""
    found = []
    for pid in os.listdir("/proc"):
        if not pid.isdigit() or int(pid) == os.getpid():
            continue
        try:
            tids = os.listdir("/proc/%s/task" % pid)
        except OSError:
            continue
        for tid in tids:
            base = "/proc/%s/task/%s/" % (pid, tid)
            stat = read(base + "stat")
            if not stat or int(stat.rsplit(")", 1)[1].split()[6]) & 0x200000:      # PF_KTHREAD
                continue
            stack = read(base + "stack")
            if FS.search(stack):
                found.append((int(tid), stat[stat.index("(") + 1:stat.rindex(")")], stack))
    return found


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--slow-s", type=float, default=5.0)
    ap.add_argument("--stall-s", type=float, default=30.0)
    ap.add_argument("--every", type=float, default=0.5)
    ap.add_argument("--skip", default="sync,umount,mount")
    a = ap.parse_args()
    skip = set(a.skip.split(","))
    for s in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(s, lambda *unused: STOP.append(1))
    if not os.path.isdir(INST):
        os.mkdir(INST)
    write(HIST + "/trigger", TRIGGER)
    since, samples, slow, stalls = {}, 0, 0, 0
    longest, skipped = (0.0, "-", "-"), 0.0
    print("OPWATCH_START slow_s=%g stall_s=%g" % (a.slow_s, a.stall_s), flush=True)
    try:
        while not STOP:
            # the tasks first, then the counts: a call that ends in between moves its count and
            # starts the task's time over, so an operation is never made longer than it was
            tasks, done, now, seen = inside(), completed(), time.monotonic(), {}
            samples += 1
            for tid, comm, stack in tasks:
                t0, count, said = since.get(tid, (now, None, 0))
                if count != done.get(tid, 0):
                    t0, said = now, 0
                age, call = now - t0, read("/proc/%d/syscall" % tid).split(" ")[0].strip() or "-"
                if comm in skip:
                    skipped = max(skipped, age)
                else:
                    if age > longest[0]:
                        longest = (age, comm, call)
                    level = (age > a.slow_s) + (age > a.stall_s)
                    if level > said:
                        slow, stalls, said = slow + (said == 0), stalls + (level == 2), level
                        print("%s %s tid=%d comm=%s syscall=%s age_s=%.1f %s" % (
                            "OPSTALL" if level == 2 else "OP", time.strftime("%FT%TZ", time.gmtime()), tid,
                            comm, call, age, " < ".join(x.split(" ", 1)[-1] for x in stack.split("\n") if x)), flush=True)
                seen[tid] = (t0, done.get(tid, 0), said)
            since = seen
            time.sleep(a.every)
    finally:
        write(HIST + "/trigger", "!" + TRIGGER)
        os.rmdir(INST)
    print("OPWATCH samples=%d slow=%d stalls=%d longest_s=%.1f comm=%s syscall=%s skipped_longest_s=%.1f" % (
        samples, slow, stalls, longest[0], longest[1], longest[2], skipped), flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
