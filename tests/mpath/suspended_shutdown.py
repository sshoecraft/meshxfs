#!/usr/bin/env python3
"""Run on one node by tests/mpath/suspended_shutdown.sh: one task loops
stat() on the mount; once its operations wait on a suspended lease
(dl_auth_deep_n moved), this process shuts the filesystem down through an fd it
opened beforehand and reports how long the waiting task took to end.

stat, because it waits on the lease and on nothing else.  A mkdir loop was
caught reading its directory down the dead paths instead, and ended only when
multipath gave the read up, 14 s after the shutdown (lapq_sds1 lap 1).

usage: suspended_shutdown.py <mountpoint> <deep wait s> <end wait s>
prints READY once the loop runs, then one SUSPSD line."""
import fcntl
import os
import signal
import sys
import time

GOINGDOWN = 0x8004587D          # XFS_IOC_GOINGDOWN: _IOR('X', 125, __u32)
NOLOGFLUSH = b"\x02\x00\x00\x00"
DEEP = "/sys/module/mxfs/parameters/dl_auth_deep_n"

mnt, deep_wait, end_wait = sys.argv[1], float(sys.argv[2]), float(sys.argv[3])


def deep():
    with open(DEEP) as f:
        return int(f.read())


root = os.open(mnt, os.O_RDONLY | os.O_DIRECTORY)
home = "%s/suspsd_%d" % (mnt, os.getpid())
os.mkdir(home)
before = deep()
child = os.fork()
if child == 0:
    while True:
        try:
            os.stat(home)
        except OSError as e:
            os._exit(e.errno & 0x7F)
print("READY", flush=True)
t0 = time.monotonic()
while deep() == before:
    if time.monotonic() - t0 > deep_wait:
        os.kill(child, signal.SIGKILL)
        os.waitpid(child, 0)
        print("SUSPSD deep=0 shutdown_rc=- ended=- end_ms=- errno=- wchan=-")
        sys.exit(0)
    time.sleep(0.05)
time.sleep(1)                   # its operation is at the gate by now
done, st = os.waitpid(child, os.WNOHANG)
if done:
    print("SUSPSD deep=1 shutdown_rc=- ended=early end_ms=- errno=%d wchan=-" % os.waitstatus_to_exitcode(st))
    sys.exit(0)
t0 = time.monotonic()
try:
    fcntl.ioctl(root, GOINGDOWN, NOLOGFLUSH)
    rc = 0
except OSError as e:
    rc = e.errno
while True:
    done, st = os.waitpid(child, os.WNOHANG)
    ms = int((time.monotonic() - t0) * 1000)
    if done or ms > end_wait * 1000:
        break
    time.sleep(0.01)
stack = "-"
if not done:
    with open("/proc/%d/stack" % child) as f:
        stack = ",".join(x.split()[-1].split("+")[0] for x in f.read().splitlines()[:6])
    os.kill(child, signal.SIGKILL)
    os.waitpid(child, 0)
print("SUSPSD deep=1 shutdown_rc=%d ended=%s end_ms=%d errno=%s wchan=%s"
      % (rc, "yes" if done else "no", ms, os.waitstatus_to_exitcode(st) if done else "-", stack))
