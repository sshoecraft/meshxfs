#!/usr/bin/env python3
"""residue_access_node.py -- the node half of tests/residue_access_check.sh.

What does a holder record that a CLEAN unmount left on the TCP authority ledger
do to a later request for the resource it names?  Run on a mounted node, after
every node unmounted cleanly and mounted again (tests/pool_volume_check.sh
REMOUNT=1), while the records are still on the platter.

  census <dev> <out>            every ledger record that names a holder
                                (tools/tauth_page_auth.py --holders), into <out>
  map <mnt> <census> <map>      walk <mnt> once and write "ino path" for every
                                inode an inode-type (type=1) record names
  sweep <map> <census>          an exclusive request on each mapped inode
                                (stat, then utime: a setattr, so an EX inode
                                lock), each timed; then one new directory and
                                one fsynced file per allocation group the
                                records name (type=3, an EX AG lock), each
                                timed

Every operation is timed on its own; one over 30 s is a file operation stalled
past the release policy's bar.  Output lines are fixed shapes the shell half
reads; nothing here judges.
"""
import os
import re
import subprocess
import sys
import time

HOLDER = re.compile(r'^holder page=(\d+) .*?\bauth=(\S+) .*?\btype=(\d+) ag=(\d+) ino=(\d+) '
                    r'ex=(\S+) slot=(\d+) mode=(\d+) shared_mode=(\d+)')


def records(census):
    out = []
    with open(census, errors='replace') as f:
        for line in f:
            m = HOLDER.match(line)
            if m:
                out.append({'page': int(m.group(1)), 'auth': m.group(2), 'type': int(m.group(3)),
                            'ag': int(m.group(4)), 'ino': int(m.group(5)), 'ex': m.group(6),
                            'slot': int(m.group(7)), 'shared': int(m.group(9))})
    return out


def do_census(dev, out):
    t0 = time.monotonic()
    with open(out, 'w') as f:
        rc = subprocess.call(['timeout', '50', 'python3', '/src/mxfs/tools/tauth_page_auth.py', dev,
                              '--holders', '--limit', '1000000'], stdout=f, stderr=subprocess.STDOUT)
    recs = records(out)
    t1 = [r for r in recs if r['type'] == 1]
    t3 = [r for r in recs if r['type'] == 3]
    print('CENSUS rc=%d ms=%d records=%d type1=%d type1_shared=%d type3=%d other=%d' % (
        rc, (time.monotonic() - t0) * 1000, len(recs), len(t1),
        sum(1 for r in t1 if r['shared']), len(t3), len(recs) - len(t1) - len(t3)))


def do_map(mnt, census, mapf):
    want = {r['ino'] for r in records(census) if r['type'] == 1}
    found = {}
    entries = 0
    t0 = time.monotonic()
    try:
        st = os.stat(mnt)
        if st.st_ino in want:
            found[st.st_ino] = mnt
    except OSError:
        pass
    stack = [mnt]
    while stack and len(found) < len(want):
        d = stack.pop()
        try:
            it = os.scandir(d)
        except OSError:
            continue
        with it:
            for e in it:
                entries += 1
                if e.inode() in want and e.inode() not in found:
                    found[e.inode()] = e.path
                try:
                    if e.is_dir(follow_symlinks=False):
                        stack.append(e.path)
                except OSError:
                    pass
    with open(mapf, 'w') as f:
        for ino, p in found.items():
            f.write('%d %s\n' % (ino, p))
    print('MAP wanted=%d found=%d entries_walked=%d ms=%d' % (
        len(want), len(found), entries, (time.monotonic() - t0) * 1000))


def timed(fn):
    t0 = time.monotonic()
    err = None
    try:
        fn()
    except OSError as e:
        err = e.errno
    return (time.monotonic() - t0) * 1000, err


def do_sweep(mapf, census, mnt, tag):
    recs = records(census)
    paths = []
    with open(mapf) as f:
        for line in f:
            ino, p = line.rstrip('\n').split(' ', 1)
            paths.append((int(ino), p))
    worst = []
    over1 = over30 = errors = 0
    total = 0.0
    t0 = time.monotonic()
    for ino, p in paths:
        for op, fn in (('stat', lambda: os.lstat(p)),
                       ('utime', lambda: os.utime(p, follow_symlinks=False))):
            ms, err = timed(fn)
            total += ms
            if err is not None and err != 2:   # ENOENT: removed since the walk (rm was killed mid-tree)
                errors += 1
                print('SWEEP-ERR ino=%d op=%s errno=%d path=%s' % (ino, op, err, p))
            over1 += ms > 1000
            over30 += ms > 30000
            worst.append((ms, op, ino))
    worst.sort(reverse=True)
    print('SWEEP inodes=%d ops=%d errors=%d over_1s=%d over_30s=%d max_ms=%d sum_ms=%d wall_ms=%d' % (
        len(paths), 2 * len(paths), errors, over1, over30, worst[0][0] if worst else 0, total,
        (time.monotonic() - t0) * 1000))
    for ms, op, ino in worst[:5]:
        print('SWEEP-SLOW ms=%d op=%s ino=%d' % (ms, op, ino))
    # allocation groups: the AG records name AG numbers; a new directory goes to the next AG
    # (inode64's rotor), so as many directories as the largest AG number named + 1, each with
    # one fsynced 4 KiB file, reach every one of them.
    ags = sorted({r['ag'] for r in recs if r['type'] == 3})
    n = (max(ags) + 1) * 2 if ags else 0
    base = os.path.join(mnt, 'residue_ag.%s' % tag)
    agmax = 0
    agover30 = agerr = 0
    t1 = time.monotonic()
    if n:
        os.makedirs(base, exist_ok=True)
    for i in range(n):
        def one(i=i):
            d = os.path.join(base, 'd%03d' % i)
            os.mkdir(d)
            fd = os.open(os.path.join(d, 'f'), os.O_CREAT | os.O_WRONLY, 0o644)
            try:
                os.write(fd, b'x' * 4096)
                os.fsync(fd)
            finally:
                os.close(fd)
        ms, err = timed(one)
        agmax = max(agmax, ms)
        agover30 += ms > 30000
        if err is not None:
            agerr += 1
            print('AG-ERR i=%d errno=%d' % (i, err))
    print('AGOPS ags_named=%s dirs=%d errors=%d over_30s=%d max_ms=%d wall_ms=%d' % (
        ','.join(map(str, ags)) or '-', n, agerr, agover30, agmax, (time.monotonic() - t1) * 1000))


def main():
    a = sys.argv[1:]
    if a[:1] == ['census'] and len(a) == 3:
        do_census(a[1], a[2])
    elif a[:1] == ['map'] and len(a) == 4:
        do_map(a[1], a[2], a[3])
    elif a[:1] == ['sweep'] and len(a) == 5:
        do_sweep(a[1], a[2], a[3], a[4])
    else:
        sys.stderr.write(__doc__)
        sys.exit(2)
    print('NODE-DONE %s' % a[0])


if __name__ == '__main__':
    main()
