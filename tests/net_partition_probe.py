#!/usr/bin/env python3
"""net_partition_probe.py <target-file> <create-path> <out>
   net_partition_probe.py --make <parent> <tag> <k> <list-out>
   net_partition_probe.py --dirs <out> <tag> <dir> [<dir> ...]

One timed probe of a file and a directory that ANOTHER node holds, run detached
on a node by tests/net_partition_minority_lap.sh so that it keeps waiting after
the harness's ssh has returned.  Three steps, each needing the holder's lock:

  stat    os.stat(<target-file>)
  read    a full read of <target-file>
  create  os.open(<create-path>, O_CREAT | O_EXCL) in the held directory

Every step's end is stamped on this node's clock in ms with its result, ok or
the errno name.  <out> lives OFF the filesystem under test (the harness's
evidence directory over NFS): a record of an operation stored on the thing
being measured proves nothing.  A START line is written and fsynced before the
first step, so a probe that never ran is told apart from one still blocked;
the END line is written and fsynced once the last step returns.

--make and --dirs (tests/net_partition_sustained.sh XP_DIRS): which node masters
an inode's lock is a hash of the inode number with its low three bits cleared,
re-decided at every cluster formation, so one probe target is mastered by the
node that gets cut off in about half the laps.  --make creates
<parent>/xs.<tag>.<j>/x.dat (64 KiB) for j = 0, 1, ... until <k> distinct
eight-inode shards are covered (at most 8k tries), syncs them, writes the chosen
directories with their inode numbers to <list-out> (one 'dir ino' line each) and
prints 'XS_OK k=<n>'.  --dirs runs the three steps above on <dir>/x.dat and
<dir>/p.<tag> for every <dir> at once, one thread each, so a wait one target's
master never answers cannot hide another's result: one 'DPROBE' line per target
as it finishes, then 'DPROBE_END' once all have.
"""
import errno
import os
import sys
import threading
import time


def now_ms():
    return int(time.time() * 1000)


def emit(out, line):
    with open(out, "a") as f:
        f.write(line + "\n")
        f.flush()
        os.fsync(f.fileno())


def step(fn):
    try:
        fn()
        return "ok"
    except OSError as e:
        return errno.errorcode.get(e.errno, str(e.errno))


def make_dirs(parent, tag, k, listout):
    chosen, seen, j = [], set(), 0
    while len(chosen) < k and j < 8 * k:
        d = os.path.join(parent, f"xs.{tag}.{j}")
        os.makedirs(d, exist_ok=True)
        with open(os.path.join(d, "x.dat"), "wb") as f:
            f.write(os.urandom(65536))
            f.flush()
            os.fsync(f.fileno())
        ino = os.stat(d).st_ino
        if ino >> 3 not in seen:
            seen.add(ino >> 3)
            chosen.append((d, ino))
        j += 1
    fd = os.open(parent, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)
    with open(listout, "w") as f:
        for d, ino in chosen:
            f.write(f"{d} {ino}\n")
        f.flush()
        os.fsync(f.fileno())
    print(f"XS_OK k={len(chosen)} tries={j}")
    return 0 if len(chosen) == k else 1


def probe_dirs(out, tag, dirs):
    lock = threading.Lock()
    t0 = now_ms()
    emit(out, f"DPROBE_START t0_ms={t0} pid={os.getpid()} n={len(dirs)}")

    def one(d):
        target = os.path.join(d, "x.dat")

        def read_all():
            with open(target, "rb") as g:
                while g.read(1 << 20):
                    pass

        def make():
            os.close(os.open(os.path.join(d, f"p.{tag}"),
                             os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o644))

        r_stat = step(lambda: os.stat(target))
        t_stat = now_ms()
        r_read = step(read_all)
        t_read = now_ms()
        r_create = step(make)
        t_create = now_ms()
        with lock:
            emit(out, f"DPROBE dir={d} stat={r_stat} stat_end_ms={t_stat} "
                      f"read={r_read} read_end_ms={t_read} create={r_create} "
                      f"create_end_ms={t_create}")

    threads = [threading.Thread(target=one, args=(d,), daemon=True) for d in dirs]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    emit(out, f"DPROBE_END t0_ms={t0} n={len(dirs)} wait_ms={now_ms() - t0}")
    return 0


def main():
    if len(sys.argv) >= 2 and sys.argv[1] == "--make":
        if len(sys.argv) != 6:
            sys.stderr.write(__doc__)
            sys.exit(2)
        sys.exit(make_dirs(sys.argv[2], sys.argv[3], int(sys.argv[4]), sys.argv[5]))
    if len(sys.argv) >= 2 and sys.argv[1] == "--dirs":
        if len(sys.argv) < 5:
            sys.stderr.write(__doc__)
            sys.exit(2)
        sys.exit(probe_dirs(sys.argv[2], sys.argv[3], sys.argv[4:]))
    if len(sys.argv) != 4:
        sys.stderr.write(__doc__)
        sys.exit(2)
    target, create, out = sys.argv[1:]
    t0 = now_ms()
    emit(out, f"PROBE_START t0_ms={t0} pid={os.getpid()}")

    def read_all():
        with open(target, "rb") as g:
            while g.read(1 << 20):
                pass

    def make():
        os.close(os.open(create, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o644))

    r_stat = step(lambda: os.stat(target))
    t_stat = now_ms()
    r_read = step(read_all)
    t_read = now_ms()
    r_create = step(make)
    t_create = now_ms()
    emit(out, f"PROBE_END t0_ms={t0} stat_end_ms={t_stat} stat={r_stat} "
              f"read_end_ms={t_read} read={r_read} create_end_ms={t_create} "
              f"create={r_create} wait_ms={t_create - t0}")


if __name__ == "__main__":
    main()
