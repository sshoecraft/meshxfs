#!/usr/bin/env python3
"""pathload.py — the load a path-fault row runs on every node, and its audit.

A path fault is only a test if something is using the filesystem when it
lands, and only a verdict if what was acknowledged can be checked afterwards
(docs/mpath-verification.md, section 3).  One instance per node:

  run     loops until the stop file appears, each lap doing
            - a private file: create, write, fsync; once fsync returns the
              path and its sha256 go into the manifest (an acknowledged file)
            - metadata churn in a directory every node shares: create, rename,
              unlink of the lap before, and a listing every tenth lap
            - a cross-node mutual exclusion: mkdir of one shared name is the
              lock; the holder plants an O_EXCL marker inside, looks for
              anyone else's, and removes both.  A second holder inside, or a
              marker that would not create, is a double grant.
          Every operation is logged with its start and end time, so the stall
          a fault caused is the longest gap between completions, read from
          the log and not from a guess about timers.
  verify  reads every file of a manifest (written by ANOTHER node's run) and
          compares checksums.
  stall   reads an ops log and prints the longest gap between completed
          operations inside a time window, with the operations either side.
  leftovers  checks the churn names a node's runs should have left in the
          shared directory against what is there (see leftovers()).

The log and manifest live OUTSIDE the filesystem under test (a local
directory on the node): a record of what was acknowledged that is stored on
the thing being broken proves nothing.

Usage:
  pathload.py run <node> <mountpoint> <outdir> <stopfile> [<size_bytes>]
  pathload.py verify <manifest>
  pathload.py stall <opslog> <from_ms> <to_ms>
  pathload.py leftovers <node> <shared_dir> <run_outdir>...
Env (run): PATHLOAD_VERIFY=1  check each churn file before unlinking it
"""
import errno
import gzip
import hashlib
import os
import sys
import time


def opentext(path):
    """A log for reading: the file, or its .gz once tests/lib/queue_compress.sh
    (after the queue's end) or tools/compress_evidence.py replaced it losslessly.
    A missing file raises FileNotFoundError as before."""
    if not os.path.exists(path) and os.path.exists(path + ".gz"):
        return gzip.open(path + ".gz", "rt", errors="replace")
    return open(path)


def now_ms():
    return int(time.time() * 1000)


def payload(node, lap, size):
    seed = hashlib.sha256(f"{node}:{lap}".encode()).digest()
    return (seed * (size // len(seed) + 1))[:size]


def run(node, mnt, outdir, stopfile, size):
    os.makedirs(outdir, exist_ok=True)
    # the pid, so a harness can read this process's kernel stack while an
    # operation of it is blocked (/proc/<pid>/stack)
    with open(os.path.join(outdir, "pid"), "w") as f:
        f.write(f"{os.getpid()}\n")
    priv = os.path.join(mnt, "pathload", node)
    shared = os.path.join(mnt, "pathload", "shared")
    lockdir = os.path.join(shared, "LOCK")
    os.makedirs(priv, exist_ok=True)
    os.makedirs(shared, exist_ok=True)
    ops = open(os.path.join(outdir, "ops.log"), "a", buffering=1)
    man = open(os.path.join(outdir, "manifest"), "a", buffering=1)
    # The inode number each create was given, as the creating node saw it.
    # A cold audit that finds a name naming the wrong inode (seen once on
    # 8/net/mesh/mpath: a churn file left by one row named a number that was
    # free on disk) can then be read against what the creator was handed,
    # instead of against kernel logs that a passing row deletes.
    inos = open(os.path.join(outdir, "inos.log"), "a", buffering=1)
    counts = {"ok": 0, "err": 0, "mutex_held": 0, "mutex_busy": 0, "double_grant": 0,
              "verify_fail": 0}

    # The log and the manifest are read by the harness WHILE this runs, from
    # the other end of an NFS mount.  A buffered write stays in this node's
    # page cache until writeback gets to it, tens of seconds: the harness saw
    # an empty log 20 s into a load that had completed 2000 operations.  So
    # all three are pushed to the server twice a second, after an operation,
    # never only between laps: on 8/disk/caw/mpath a first lap took 20 s (a
    # 6.5 s mutex, then an 11.5 s listing of the shared directory), and its
    # three completed operations reached the server 4 s after the harness had
    # read the log empty and failed the row's "load is running" check.
    last_sync = [now_ms()]

    def push():
        if now_ms() - last_sync[0] >= 500:
            for f in (ops, man, inos):
                f.flush()
                os.fsync(f.fileno())
            last_sync[0] = now_ms()

    # The system call an operation is in, and its path.  An operation is
    # several calls (the mutex is mkdir, open, listdir, unlink, rmdir), and an
    # error line that names only the operation cannot say which call the
    # filesystem refused: four rows of 'mutex ERR ESTALE' were spent that way.
    # Logged after the errno as 'at=<call> path=<path>', so every reader that
    # takes the first four fields or greps ' ERR ' reads the line as before.
    where = ["", ""]

    def call(name, path, fn, *args):
        where[0], where[1] = name, path
        return fn(path, *args)

    def op(name, fn):
        t0 = now_ms()
        where[0] = where[1] = ""
        try:
            r = fn()
            ops.write(f"{t0} {now_ms()} {name} ok\n")
            counts["ok"] += 1
            return r
        except OSError as e:
            at = f" at={where[0]} path={where[1]}" if where[0] else ""
            ops.write(f"{t0} {now_ms()} {name} ERR {errno.errorcode.get(e.errno, e.errno)}{at}\n")
            counts["err"] += 1
            return None
        finally:
            push()

    def write_private(lap):
        p = os.path.join(priv, f"f{lap:07d}")
        data = payload(node, lap, size)
        fd = os.open(p, os.O_CREAT | os.O_WRONLY | os.O_TRUNC, 0o644)
        try:
            inos.write(f"{now_ms()} {p} {os.fstat(fd).st_ino}\n")
            os.write(fd, data)
            os.fsync(fd)
        finally:
            os.close(fd)
        return p, hashlib.sha256(data).hexdigest()

    # PATHLOAD_VERIFY=1: before the churn unlinks the previous lap's file, it
    # checks that the name still resolves to the inode that lap's create was
    # handed, with one link.  Without it, an unlink whose lookup finds the name
    # already dead (its inode freed under it) is swallowed as FileNotFoundError
    # and the dead name stays in the directory unseen: the one case of a name
    # naming a free inode was found only because a row's LAST churn file is
    # never unlinked.  A failed check is logged (ops.log 'verify ERR', and
    # verify.log) and the name is left in place for the cold audit.
    check_prev = os.environ.get("PATHLOAD_VERIFY") == "1"
    churn_ino = {}
    verify_log = open(os.path.join(outdir, "verify.log"), "a", buffering=1) if check_prev else None

    def verify_prev(lap):
        p = os.path.join(shared, f"{node}.{lap - 1}.r")
        want = churn_ino.pop(lap - 1, None)
        if want is None:
            return True
        try:
            st = os.lstat(p)
        except OSError as e:
            why = f"err={errno.errorcode.get(e.errno, e.errno)}"
        else:
            if st.st_ino == want and st.st_nlink == 1:
                return True
            why = f"ino={st.st_ino} nlink={st.st_nlink}"
        t = now_ms()
        verify_log.write(f"{t} VERIFY_FAIL {p} want_ino={want} {why}\n")
        ops.write(f"{t} {t} verify ERR {p} want_ino={want} {why}\n")
        counts["verify_fail"] += 1
        return False

    def churn(lap):
        a = os.path.join(shared, f"{node}.{lap}")
        fd = os.open(a, os.O_CREAT | os.O_WRONLY, 0o644)
        try:
            ino = os.fstat(fd).st_ino
            inos.write(f"{now_ms()} {a} {ino}\n")
        finally:
            os.close(fd)
        os.rename(a, a + ".r")
        if check_prev:
            churn_ino[lap] = ino
        if lap > 0:
            if check_prev and not verify_prev(lap):
                return
            try:
                os.unlink(os.path.join(shared, f"{node}.{lap - 1}.r"))
            except FileNotFoundError:
                pass

    def mutex(lap):
        try:
            call("mkdir", lockdir, os.mkdir)
        except FileExistsError:
            counts["mutex_busy"] += 1
            return
        mine = os.path.join(lockdir, node)
        failed = None
        try:
            fd = call("open", mine, os.open, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o644)
            os.close(fd)
            inside = call("listdir", lockdir, os.listdir)
            if inside != [node]:
                counts["double_grant"] += 1
                ops.write(f"{now_ms()} {now_ms()} mutex DOUBLE_GRANT inside={','.join(sorted(inside))}\n")
            counts["mutex_held"] += 1
        except OSError:
            # the cleanup below makes calls of its own; keep the one that failed
            failed = list(where)
            raise
        finally:
            # an unlink the filesystem refuses is an error of the operation
            # too, not something to swallow: log it, then still remove the
            # lock so the other nodes are not shut out for the rest of the run
            try:
                call("unlink", mine, os.unlink)
            except FileNotFoundError:
                pass
            except OSError as e:
                t = now_ms()
                ops.write(f"{t} {t} mutex ERR {errno.errorcode.get(e.errno, e.errno)} at=unlink path={mine}\n")
                counts["err"] += 1
            try:
                call("rmdir", lockdir, os.rmdir)
            except OSError as e:
                if failed is None:
                    raise
                # the body's failure is the operation's error; this one is
                # a second, logged on its own line
                t = now_ms()
                ops.write(f"{t} {t} mutex ERR {errno.errorcode.get(e.errno, e.errno)} at=rmdir path={lockdir}\n")
                counts["err"] += 1
            if failed is not None:
                where[0], where[1] = failed

    lap = 0
    while not os.path.exists(stopfile):
        r = op("write", lambda: write_private(lap))
        if r:
            man.write(f"{r[1]} {r[0]}\n")
        op("churn", lambda: churn(lap))
        op("mutex", lambda: mutex(lap))
        if lap % 10 == 0:
            op("list", lambda: os.listdir(shared))
        lap += 1
    ops.close()
    man.close()
    inos.close()
    if verify_log:
        verify_log.close()
    print(f"PATHLOAD node={node} laps={lap} ok={counts['ok']} err={counts['err']} "
          f"mutex_held={counts['mutex_held']} mutex_busy={counts['mutex_busy']} "
          f"double_grant={counts['double_grant']}"
          + (f" verify_fail={counts['verify_fail']}" if check_prev else ""))


def verify(manifest, workers=16):
    """Every file of a manifest, read back and checksummed.  The files are
    read by several threads at once: reading a file another node wrote takes
    a lock round trip on this cluster before the first byte, and one reader
    at a time made the read-back of a long run take minutes."""
    from concurrent.futures import ThreadPoolExecutor
    want = {}
    with opentext(manifest) as f:
        for line in f:
            line = line.replace("\x00", "")
            if not line.strip():
                continue
            sha, path = line.split(None, 1)
            want[path.rstrip("\n")] = sha

    def one(item):
        path, sha = item
        # A file that does not verify says how: a read that failed is not a
        # read that returned other bytes, and only the second is the
        # filesystem handing back wrong data.
        try:
            with open(path, "rb") as g:
                data = g.read()
        except FileNotFoundError:
            detail.append(f"MISSING {path}")
            return "missing"
        except OSError as e:
            detail.append(f"BAD {path} read_error={errno.errorcode.get(e.errno, e.errno)}")
            return "bad"
        if hashlib.sha256(data).hexdigest() == sha:
            return "ok"
        nz = sum(1 for b in data if b)
        detail.append(f"BAD {path} content size={len(data)} nonzero_bytes={nz} "
                      f"head={data[:8].hex()} want_sha={sha[:16]}")
        return "bad"

    detail = []
    t0 = now_ms()
    with ThreadPoolExecutor(max_workers=workers) as ex:
        res = list(ex.map(one, want.items()))
    ms = now_ms() - t0
    for line in sorted(detail)[:200]:
        print(line)
    ok, bad, missing = res.count("ok"), res.count("bad"), res.count("missing")
    # bad= counts both kinds; read_errors= is the part of it whose read failed (the detail
    # lines above are capped at 200, so a grader cannot count the kinds from them)
    rerr = sum(1 for line in detail if line.startswith("BAD ") and " read_error=" in line)
    print(f"VERIFY files={len(res)} ok={ok} bad={bad} missing={missing} ms={ms} workers={workers} read_errors={rerr}")


def stall(opslog, lo, hi):
    """The longest gap between completions that overlaps [lo, hi].

    A gap counts when any part of it lies in the window: one that began before
    the fault, or one still open when the window closed (its far edge is then
    the first completion after the window, or the window's end when the log
    has none, in which case the true stall is at least that long).
    """
    ends = []
    errs = 0
    with opentext(opslog) as f:
        for line in f:
            # a log still being appended over NFS can show a run of NULs
            # where a later write reached the server first
            p = line.replace("\x00", "").split()
            if len(p) < 4 or not (p[0].isdigit() and p[1].isdigit()):
                continue
            t1 = int(p[1])
            if p[3] == "ok":
                ends.append(t1)
            elif lo <= t1 <= hi:
                errs += 1
    ends.sort()
    worst = (0, 0, 0)
    for a, b in zip(ends, ends[1:]):
        if b >= lo and a <= hi and b - a > worst[0]:
            worst = (b - a, a, b)
    if ends and ends[-1] < hi and hi - max(ends[-1], lo) > worst[0]:
        worst = (hi - ends[-1], ends[-1], hi)
    inwin = sum(1 for t in ends if lo <= t <= hi)
    print(f"STALL max_ms={worst[0]} last_before_ms={worst[1]} first_after_ms={worst[2]} "
          f"completed_in_window={inwin} errors_in_window={errs}")


def leftovers(node, shared, outdirs):
    """The churn names a node's runs should have left in the shared directory,
    checked against what is there.  outdirs are that node's run directories in
    the order the runs ran on ONE mount; each run's laps restart at 0, so a
    later run replaces and then unlinks an earlier run's leftover of the same
    lap number, as the churn does.  Lap k created <node>.<k>, renamed it to
    <node>.<k>.r and unlinked <node>.<k-1>.r unless its check of that name
    failed (verify.log), so replaying inos.log gives every name that should
    remain and the inode its create was handed.  Run it on a node that did
    not create them, after dropping its caches, and the lookups go to disk
    through the lock manager."""
    expect = {}
    for d in outdirs:
        failed = set()
        try:
            with opentext(os.path.join(d, "verify.log")) as f:
                for line in f:
                    p = line.split()
                    if len(p) >= 3 and p[1] == "VERIFY_FAIL":
                        failed.add(os.path.basename(p[2]))
        except FileNotFoundError:
            pass
        with opentext(os.path.join(d, "inos.log")) as f:
            for line in f:
                p = line.replace("\x00", "").split()
                if len(p) != 3 or os.path.dirname(p[1]) != shared:
                    continue
                base = os.path.basename(p[1])
                head, _, k = base.rpartition(".")
                if head != node or not k.isdigit():
                    continue
                k = int(k)
                expect[f"{node}.{k}.r"] = int(p[2])
                prev = f"{node}.{k - 1}.r"
                if k > 0 and prev not in failed:
                    expect.pop(prev, None)
    have = sorted(n for n in os.listdir(shared) if n.startswith(node + "."))
    ok = bad = 0
    for name, want in sorted(expect.items()):
        try:
            st = os.lstat(os.path.join(shared, name))
        except OSError as e:
            print(f"LEFTOVER BAD {name} want_ino={want} err={errno.errorcode.get(e.errno, e.errno)}")
            bad += 1
            continue
        if st.st_ino == want and st.st_nlink == 1:
            ok += 1
        else:
            print(f"LEFTOVER BAD {name} want_ino={want} ino={st.st_ino} nlink={st.st_nlink}")
            bad += 1
    unexpected = [n for n in have if n not in expect]
    for name in unexpected:
        try:
            st = os.lstat(os.path.join(shared, name))
            what = f"ino={st.st_ino} nlink={st.st_nlink}"
        except OSError as e:
            what = f"err={errno.errorcode.get(e.errno, e.errno)}"
        print(f"LEFTOVER UNEXPECTED {name} {what}")
    print(f"LEFTOVERS node={node} expected={len(expect)} ok={ok} bad={bad} unexpected={len(unexpected)}")


def main():
    a = sys.argv[1:]
    if len(a) >= 5 and a[0] == "run":
        run(a[1], a[2], a[3], a[4], int(a[5]) if len(a) > 5 else 16384)
    elif len(a) == 2 and a[0] == "verify":
        verify(a[1])
    elif len(a) == 4 and a[0] == "stall":
        stall(a[1], int(a[2]), int(a[3]))
    elif len(a) >= 4 and a[0] == "leftovers":
        leftovers(a[1], a[2], a[3:])
    else:
        sys.stderr.write(__doc__)
        sys.exit(2)


if __name__ == "__main__":
    main()
