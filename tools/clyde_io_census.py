#!/usr/bin/env python3
"""clyde_io_census.py -- who is doing the lab host's disk I/O right now.

Samples, over one window, everything needed to name the source of host I/O pressure on clyde:
  /proc/pressure/io                 some/full avg10/avg60/avg300 at the end of the window
  /proc/diskstats deltas            per whole disk: r/w MB/s, IOPS, %util, average await
  /proc/<pid>/io deltas             per task: read_bytes / write_bytes (what reached the block layer)
  /proc/<pid>/comm, /proc/<pid>/stat comm, ppid and state -- and for a shell running a script, the
                                    script it holds open on fd 255 (a readlink, not a read of its memory)
  /proc/meminfo                     Dirty and Writeback

It never reads /proc/<pid>/cmdline, environ or maps: those take the task's mmap_lock, and one task wedged
holding its own makes every reader hang unkillably (CLAUDE.md, "NEVER WEDGE THE LAB HOST").  /proc/<pid>/io
takes the task's exec_update_lock killably and its sighand lock, never mmap_lock.

Reading another user's /proc/<pid>/io needs root: run it through `sudo -n`.  Without root it sees only the
caller's own tasks, and says so on its first line (tasks_readable=).

A task's read_bytes includes every child it has reaped, so a parent shell shows a child's whole history the
moment the child exits; a census line naming a shell names the tree under it.

Usage:
  sudo -n python3 -I tools/clyde_io_census.py [--brief] [--top N] [SECONDS]
    SECONDS  window length (default 2)
    --brief  one line, 'HOSTIO ...', for a lap console or a preflight
    --top N  tasks listed (default 10 in full mode, 3 in brief mode)
"""
import os
import sys
import time


def psi():
    out = {}
    try:
        with open('/proc/pressure/io') as f:
            for line in f:
                kind, *kv = line.split()
                for item in kv:
                    k, v = item.split('=')
                    out['%s_%s' % (kind, k)] = v
    except OSError:
        pass
    return out


def disks():
    out = {}
    with open('/proc/diskstats') as f:
        for line in f:
            p = line.split()
            name = p[2]
            if not os.path.exists('/sys/block/%s/device' % name) and not name.startswith('nvme'):
                continue  # whole physical disks only: no partitions, loops, dm or md
            if not os.path.isdir('/sys/block/%s' % name):
                continue
            v = [int(x) for x in p[3:14]]
            out[name] = v  # rd_ios rd_merges rd_sect rd_ms wr_ios wr_merges wr_sect wr_ms inflight io_ms weighted_ms
    return out


def tasks():
    out = {}
    readable = 0
    for pid in os.listdir('/proc'):
        if not pid.isdigit():
            continue
        try:
            with open('/proc/%s/io' % pid) as f:
                rb = wb = 0
                for line in f:
                    if line.startswith('read_bytes:'):
                        rb = int(line.split()[1])
                    elif line.startswith('write_bytes:'):
                        wb = int(line.split()[1])
            readable += 1
            out[int(pid)] = (rb, wb)
        except (OSError, ValueError):
            continue
    return out, readable


def describe(pid):
    comm = state = ppid = '?'
    try:
        with open('/proc/%d/stat' % pid) as f:
            s = f.read()
        comm = s[s.index('(') + 1:s.rindex(')')]
        rest = s[s.rindex(')') + 2:].split()
        state, ppid = rest[0], rest[1]
    except (OSError, ValueError):
        pass
    script = ''
    try:
        t = os.readlink('/proc/%d/fd/255' % pid)  # bash keeps the script it runs on fd 255
        if not t.startswith(('/dev/', 'pipe:', 'socket:')):
            script = t
    except OSError:
        pass
    return comm, state, ppid, script


def mem():
    out = {}
    with open('/proc/meminfo') as f:
        for line in f:
            k, v = line.split(':', 1)
            if k in ('Dirty', 'Writeback'):
                out[k] = int(v.split()[0]) // 1024
    return out


def main(argv):
    brief = False
    top = None
    secs = 2.0
    i = 0
    while i < len(argv):
        a = argv[i]
        if a == '--brief':
            brief = True
        elif a == '--top':
            i += 1
            top = int(argv[i])
        elif a in ('-h', '--help'):
            print(__doc__)
            return 0
        else:
            secs = float(a)
        i += 1
    if top is None:
        top = 3 if brief else 10

    d0, (t0, n0), w0 = disks(), tasks(), time.monotonic()
    time.sleep(secs)
    d1, (t1, n1), w1 = disks(), tasks(), time.monotonic()
    el = w1 - w0
    p = psi()
    m = mem()
    stamp = time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())

    drows = []
    for name in sorted(d1):
        if name not in d0:
            continue
        a, b = d0[name], d1[name]
        rd_ios, wr_ios = b[0] - a[0], b[4] - a[4]
        rmb = (b[2] - a[2]) * 512 / el / 1e6
        wmb = (b[6] - a[6]) * 512 / el / 1e6
        util = min(100.0, (b[9] - a[9]) / (el * 1000) * 100)
        ios = rd_ios + wr_ios
        aw = ((b[3] - a[3]) + (b[7] - a[7])) / ios if ios else 0.0
        drows.append((name, rmb, wmb, ios / el, util, aw, b[8]))

    trows = []
    for pid, (rb, wb) in t1.items():
        if pid not in t0:
            continue
        dr, dw = rb - t0[pid][0], wb - t0[pid][1]
        if dr + dw <= 0:
            continue
        trows.append((dr + dw, pid, dr / el / 1e6, dw / el / 1e6))
    trows.sort(reverse=True)
    # What no task's counters account for: I/O the kernel issued on nobody's behalf that /proc/<pid>/io
    # records (on clyde chiefly SCST's vdisk_fileio LUN I/O to the pool images), plus write-back of pages a
    # task dirtied before the window.  Negative when tasks' readahead outran the disk inside the window.
    unr = sum(r[1] for r in drows) - sum(t[2] for t in trows)
    unw = sum(r[2] for r in drows) - sum(t[3] for t in trows)

    if brief:
        dpart = ' '.join('%s_util=%.0f%% %s_rMBs=%.1f %s_wMBs=%.1f' % (r[0], r[4], r[0], r[1], r[0], r[2]) for r in drows)
        tpart = ','.join('%s:%d:%.1fr/%.1fw' % (describe(pid)[0].replace(' ', '_'), pid, rm, wm)
                         for _, pid, rm, wm in trows[:top]) or 'none'
        print('HOSTIO %s window=%.1fs io_some10=%s io_full10=%s io_full60=%s io_full300=%s %s dirty_MB=%s '
              'writeback_MB=%s tasks_readable=%d top=%s unattributed=%.1fr/%.1fw' % (
                  stamp, el, p.get('some_avg10', '?'), p.get('full_avg10', '?'), p.get('full_avg60', '?'),
                  p.get('full_avg300', '?'), dpart, m.get('Dirty', '?'), m.get('Writeback', '?'), n1, tpart,
                  unr, unw))
        return 0

    print('== clyde_io_census %s window=%.1fs tasks_readable=%d (uid %d)' % (stamp, el, n1, os.getuid()))
    print('psi_io some avg10=%s avg60=%s avg300=%s | full avg10=%s avg60=%s avg300=%s' % (
        p.get('some_avg10', '?'), p.get('some_avg60', '?'), p.get('some_avg300', '?'),
        p.get('full_avg10', '?'), p.get('full_avg60', '?'), p.get('full_avg300', '?')))
    print('meminfo Dirty=%sMB Writeback=%sMB' % (m.get('Dirty', '?'), m.get('Writeback', '?')))
    print('%-10s %9s %9s %9s %6s %9s %8s' % ('disk', 'rMB/s', 'wMB/s', 'IOPS', '%util', 'await_ms', 'inflight'))
    for r in drows:
        print('%-10s %9.1f %9.1f %9.0f %6.1f %9.2f %8d' % r)
    print('top tasks by block I/O over the window (read_bytes/write_bytes deltas; a parent includes reaped children):')
    print('%8s %8s %2s %-18s %9s %9s  %s' % ('pid', 'ppid', 'st', 'comm', 'rMB/s', 'wMB/s', 'script(fd255)'))
    for _, pid, rm, wm in trows[:top]:
        comm, st, ppid, script = describe(pid)
        print('%8d %8s %2s %-18s %9.1f %9.1f  %s' % (pid, ppid, st, comm[:18], rm, wm, script))
    if not trows:
        print('  (no task moved block I/O in the window)')
    print('unattributed (disks minus tasks; kernel-issued I/O such as SCST LUN traffic, earlier write-back): '
          '%.1f rMB/s %.1f wMB/s' % (unr, unw))
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
