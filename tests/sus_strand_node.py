#!/usr/bin/env python3
"""tests/sus_strand_node.py -- the node-side steps of tests/sus_strand_lap.sh (one round of the strand
D-2TCP-SOAK-UNLINK-OF-A-SHARED-NAME-STALLED-31S-NO-PEER-DEATH's H-SUS3 names).  Each subcommand prints
'SUS_<WHAT> key=value ...' lines and nothing else on stdout.

  mk <dir> <name>                 create <dir>/<name> and <dir>/<name>.src (4 KiB each, fsync'd); print both inos
  cache <path>                    stat <path> (this node caches the incarnation); print ino, gen-less identity
  renamer <dir> <name> <look_s>   ONE thread: stat <name> (a shared ILOCK, which leaves this task's reader stamp on
                                  the inode's rwsem), rename <name>.src over <name> (the injector holds it before its
                                  first set acquire), then stat <name> once every 20 ms for <look_s> s (the same
                                  thread's later lookups of the number); print each step's result and wall time
  reincarnate <dir> <name> <ino> <tries>
                                  unlink <name>, then create <name>.r<i> (fsync'd) until one gets inode number <ino>
                                  (at most <tries>); rename that one to <name>, unlink the others; print reuse=1|0
  unlink <path>                   unlink <path>, timed (the peer's operation on the name)
  unlinksync <path>               unlink <path>, then fsync its directory and sync, so this node's inactivation
                                  frees the number (the peer's half of a reincarnation)
  recreate <dir> <name> <ino> <tries>
                                  create <name>.r<i> (fsync'd) until one gets inode number <ino> (at most <tries>),
                                  rename it to <name>, unlink the others; print reuse=1|0.  Run on the node whose
                                  partition holds <ino>: MXFS allocates inodes only in AGs this node owns
                                  (xfs/libxfs/xfs_ialloc.c xfs_dialloc), so only that node can reuse the number.
"""
import errno
import os
import sys
import time


def now():
    return time.monotonic()


def out(what, **kv):
    print("SUS_%s %s" % (what, " ".join("%s=%s" % (k, v) for k, v in kv.items())), flush=True)


def mkfile(path):
    fd = os.open(path, os.O_CREAT | os.O_WRONLY | os.O_TRUNC, 0o644)
    try:
        os.write(fd, b"s" * 4096)
        os.fsync(fd)
    finally:
        os.close(fd)
    return os.stat(path).st_ino


def err_name(e):
    return errno.errorcode.get(e.errno, str(e.errno))


def main(argv):
    if len(argv) < 2:
        print(__doc__, file=sys.stderr)
        return 2
    cmd = argv[1]
    if cmd == "mk":
        d, name = argv[2], argv[3]
        os.makedirs(d, exist_ok=True)
        tgt = mkfile(os.path.join(d, name))
        src = mkfile(os.path.join(d, name + ".src"))
        dfd = os.open(d, os.O_RDONLY)
        os.fsync(dfd)
        os.close(dfd)
        out("MK", target_ino=tgt, src_ino=src)
        return 0
    if cmd == "cache":
        st = os.stat(argv[2])
        out("CACHE", ino=st.st_ino, size=st.st_size)
        return 0
    if cmd == "renamer":
        # renamer <dir> <name> <look_s> [<look_path>]: the lookups after the rename go to <look_path> (default
        # <dir>/<name>) -- the reincarnated number's own path when it was re-created in another directory
        d, name, look_s = argv[2], argv[3], float(argv[4])
        tgt, src = os.path.join(d, name), os.path.join(d, name + ".src")
        look = argv[5] if len(argv) > 5 else tgt
        try:
            out("STAT0", ino=os.stat(tgt).st_ino, rc=0)
        except OSError as e:
            out("STAT0", ino=0, rc=err_name(e))
        t0 = now()
        try:
            os.rename(src, tgt)
            rc = 0
        except OSError as e:
            rc = err_name(e)
        out("RENAME", rc=rc, ms=int((now() - t0) * 1000))
        end, n, errs, worst = now() + look_s, 0, {}, 0.0
        while now() < end:
            t1 = now()
            try:
                os.stat(look)
                k = "ok"
            except OSError as e:
                k = err_name(e)
            dt = now() - t1
            worst = max(worst, dt)
            errs[k] = errs.get(k, 0) + 1
            n += 1
            time.sleep(0.02)
        out("LOOK", n=n, worst_ms=int(worst * 1000), results=",".join("%s:%d" % kv for kv in sorted(errs.items())))
        return 0
    if cmd == "reincarnate":
        d, name, want, tries = argv[2], argv[3], int(argv[4]), int(argv[5])
        tgt = os.path.join(d, name)
        t0 = now()
        os.unlink(tgt)
        # XFS frees an unlinked inode only at its inactivation, which runs in
        # background inodegc; a sync of the filesystem flushes it (xfs_fs_sync_fs
        # -> xfs_inodegc_flush), so the number is free before the creates ask
        # for one.  Measured without it (lapq_sss1 line 2, rounds 1-2): 64
        # creates, none on the freed number.
        dfd = os.open(d, os.O_RDONLY)
        try:
            os.fsync(dfd)
        finally:
            os.close(dfd)
        os.sync()
        made, hit = [], None
        for i in range(tries):
            p = os.path.join(d, "%s.r%d" % (name, i))
            ino = mkfile(p)
            made.append(p)
            if ino == want:
                hit = p
                break
        if hit:
            os.rename(hit, tgt)
            made.remove(hit)
        for p in made:
            os.unlink(p)
        out("REINC", reuse=1 if hit else 0, tries=len(made) + (1 if hit else 0), ms=int((now() - t0) * 1000))
        return 0
    if cmd == "mkreuse":
        # mkreuse <dir> <name> <tries> <steer-knob-path> <deadline_s>: find a number THIS node can re-create, and leave
        # <dir>/<name> on it.  Each try: create a scratch file (number S), unlink it and sync (this node's
        # inactivation frees S), then create again with the steer armed at S (retried 1 s apart until <deadline_s>:
        # the allocator cools a number still held); a hit is renamed to <name>.  A number re-creatable by this node is
        # one in an AG it owns (xfs/libxfs/xfs_ialloc.c's strict partition): the calibration finds one without
        # needing the node's slot.  [<master>]: 1 keeps a hit only when this node masters its lock (the module's
        # read-only dbg_ialloc_want_master_self beside <steer-knob-path>, set at the steered allocation); a hit a peer
        # masters is kept under <name>.keep<t> (so the next calibration lands on another number) and the search goes on.
        d, name, tries, knob, dl = argv[2], argv[3], int(argv[4]), argv[5], float(argv[6])
        want_master = int(argv[7]) if len(argv) > 7 else 0
        mknob = os.path.join(os.path.dirname(knob), "dbg_ialloc_want_master_self")
        tgt = os.path.join(d, name)
        t0 = now()
        skipped = []
        for t in range(tries):
            scratch = os.path.join(d, "%s.cal%d" % (name, t))
            s = mkfile(scratch)
            os.unlink(scratch)
            dfd = os.open(d, os.O_RDONLY)
            try:
                os.fsync(dfd)
            finally:
                os.close(dfd)
            os.sync()
            end = now() + dl
            k = 0
            while True:
                with open(knob, "w") as f:
                    f.write("%d\n" % s)
                p = os.path.join(d, "%s.cal%d.%d" % (name, t, k))
                ino = mkfile(p)
                if ino == s:
                    ms_self = "na"
                    if want_master:
                        with open(mknob) as f:
                            ms_self = f.read().strip()
                    if want_master and ms_self != "1":
                        os.rename(p, os.path.join(d, "%s.keep%d" % (name, t)))
                        skipped.append("%d:%s" % (s, ms_self))
                        break
                    os.rename(p, tgt)
                    out("MKREUSE", ok=1, ino=s, tries=t + 1, steers=k + 1, master_self=ms_self,
                        skipped=",".join(skipped) or "-", ms=int((now() - t0) * 1000))
                    return 0
                os.unlink(p)
                k += 1
                if now() + 1.0 >= end:
                    break
                time.sleep(1.0)
        out("MKREUSE", ok=0, ino=0, tries=tries, steers=0, master_self="na", skipped=",".join(skipped) or "-",
            ms=int((now() - t0) * 1000))
        return 0
    if cmd == "mksrc":
        # mksrc <dir> <name>: only the rename source <dir>/<name>.src (the renaming node's own file)
        d, name = argv[2], argv[3]
        src = mkfile(os.path.join(d, name + ".src"))
        out("MKSRC", src_ino=src)
        return 0
    if cmd == "unlinksync":
        tgt = argv[2]
        t0 = now()
        try:
            os.unlink(tgt)
            rc = 0
        except OSError as e:
            rc = err_name(e)
        dfd = os.open(os.path.dirname(tgt) or ".", os.O_RDONLY)
        try:
            os.fsync(dfd)
        finally:
            os.close(dfd)
        os.sync()
        out("UNLINKSYNC", rc=rc, ms=int((now() - t0) * 1000))
        return 0
    if cmd == "recreate":
        # recreate <dir> <name> <ino> <tries> [<steer-knob-path> <deadline_s>]: with a steer knob, each try arms it
        # (the allocator's next allocation starts at <ino>'s AG and chunk) and a try that misses is unlinked and
        # retried after 1 s, until <deadline_s>: the peer that freed <ino> still holds its grant until a BAST-driven
        # drain releases it, and the allocator cools such a peer-held number (500-1000 ms) instead of waiting on it
        # (xfs/libxfs/xfs_ialloc.c, MXFS_RESV_COOL_MS) -- measured: lapq_sss2 line 2, one steered try, miss.
        d, name, want, tries = argv[2], argv[3], int(argv[4]), int(argv[5])
        knob = argv[6] if len(argv) > 6 else None
        deadline = now() + (float(argv[7]) if len(argv) > 7 else 1e9)
        tgt = os.path.join(d, name)
        t0 = now()
        made, hit, seen = [], None, []
        for i in range(tries):
            if knob:
                with open(knob, "w") as f:
                    f.write("%d\n" % want)
            p = os.path.join(d, "%s.n%d" % (name, i))
            ino = mkfile(p)
            if len(seen) < 4:
                seen.append(ino)
            if ino == want:
                hit = p
                break
            if knob:
                os.unlink(p)
                if now() + 1.0 >= deadline:
                    break
                time.sleep(1.0)
            else:
                made.append(p)
        if hit:
            os.rename(hit, tgt)
            if hit in made:
                made.remove(hit)
        for p in made:
            os.unlink(p)
        out("RECREATE", reuse=1 if hit else 0, tries=i + 1 if tries else 0,
            first_inos=",".join(str(x) for x in seen), ms=int((now() - t0) * 1000))
        return 0
    if cmd == "unlink":
        t0 = now()
        try:
            os.unlink(argv[2])
            rc = 0
        except OSError as e:
            rc = err_name(e)
        out("UNLINK", rc=rc, ms=int((now() - t0) * 1000))
        return 0
    print("unknown subcommand %s" % cmd, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
