#!/usr/bin/env python3
"""tests/path_flap_read_exposure.py <flap-out-dir> <run-logs-dir> -- did the path cuts of a
tests/dir_reuse_path_flap.sh run land on the nodes' cold reads, and did any I/O error reach the
filesystem or the application?  Read from the run's kept artifacts only; raw counts, one line.

Candidate R1 of D-32CAWMPATH-DIR-REUSE-ROUND7-RANK9-FAILED-WITH-READDIR-AND-LOOKUPS-WHOLE: a transient
EIO on a cold read during a multipath path event, surfacing as content_bad.  A run disposes of it for
the shipped settings only if cuts demonstrably stalled the I/O-carrying path while cold reads ran.

Inputs:
  <flap-out-dir>/cuts.txt   one line per node per cut, written by the lap:
                            '<host UTC iso ms> node=<n> net=<a|b> act=down|up active_before=<a|b|?>'
                            and after the settle 'node=<n> act=after active_after=<a|b|?>'
  <run-logs-dir>/kernlog_<node>.gz   the run's kept kernel rings (guest stamps '[Tue Nov 10 03:29:15 2026]',
                            UTC, as tests/dir_reuse_path_flap.sh already windows them)

Per node, a cut's STALL is [the host's down stamp, the node's first 'Failing path' line after it]
(the I/O-carrying path's commands wait there until the session times out and dm-multipath retries
them on the other path); with no 'Failing path' within 30 s the stall is [down, up].  A node's cold-read
WINDOW in round r is [PHASE=dc-done, PHASE=verify-done] from its mxfs-DRCph marks (the ls, the lookups
and the content reads all run inside it).  Kernel stamps have 1 s resolution, so a window is widened
by 1 s at each end.

Printed (one line):
  cuts=<node-cuts> real_cuts=<cuts on the path that carried I/O: active_before == net>
  failovers=<real cuts after which the node's I/O-carrying network changed>
  cut_in_verify=<real cuts whose stall overlapped a cold-read window of that node>
  verify_windows=<cold-read windows seen> nodes_hit=<nodes with cut_in_verify > 0>
  dm_eio=<'I/O error, dev dm-' / 'Buffer I/O error on dev dm-' lines: an error the multipath device returned
          upward (a 'Buffer I/O error on dev sdX' is the failed path device's own: path_err)>
  fs_eio=<mxfs/XFS lines naming an I/O error: 'metadata I/O error', 'log I/O error', 'I/O Error Detected',
          'xfs_do_force_shutdown'>
  content_bad=<mxfs-drc-CONTENT lines> content_err=<of them, cmp_rc=2: an open or read error>
  path_err=<'rejecting I/O to offline device' and sdX-level I/O error / buffer I/O error lines: the failed path's own errors,
            expected under a cut and absorbed by multipath; reported, never graded>
  cuts_inrow=<node-cuts made while that node's row still ran: the down stamp no later than 1 s after the
            node's last mxfs-DRCph mark.  A cut the flapper starts just before the row ends lands after the
            workload with no I/O to carry (active_before '?'), so 'real_cuts / cuts' undercounts a run whose
            last cut missed the row (lapq_r1pf1 lap 5: 21/32 real, every miss its fourth cut)>
  path_failed=<real cuts followed within 30 s by that node's 'Failing path' line: dm-multipath failed the cut
            path with I/O on it and moved that I/O to the other path.  The kernel's own record of a failover;
            'failovers' rests on a 1 s path-counter sample after the settle, which reads '?' whenever the node is
            idle in that second (lapq_r1pf1 lap 7: 23 of 32 after-reads '?')>
  caw_retry=<'dlm_caw: caw_slot|read_slot N I/O error' lines: a lock-slot SG_IO the cut path failed and the
            CAW transport retried itself (dlm/dlm_caw.c, up to MXFS_CAW_IO_MAX_RETRIES); an error that stopped
            inside the filesystem, reported, never graded -- one that escaped shows as fs_eio or content_err>
  caw_exhausted=<of them, the last allowed retry ('retry 5/5'): the next failure is returned to the caller>
  cut_in_write=<real cuts whose stall overlapped a WRITE window of that node: [PHASE=wave1-done,
            PHASE=create-done] of a round, widened 1 s each end -- the first wave's sync (its data and inode
            writeback), the second wave's creates and its sync.  For CUT_AT=wave1, the write-phase exposure the
            round-7 record's route (3) asks for>
  write_windows=<write windows seen> nodes_hit_write=<nodes with cut_in_write > 0>
then up to 6 'EX ...' lines quoting the dm_eio / fs_eio / content lines.
"""
import gzip
import os
import re
import sys
from datetime import datetime, timedelta, timezone

MON = {m: i for i, m in enumerate('Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec'.split(), 1)}
STAMP = re.compile(r'^\[(?:\w{3}) (\w{3}) +(\d+) (\d+):(\d+):(\d+) (\d{4})\]')


def kstamp(ln):
    m = STAMP.match(ln)
    if not m or m.group(1) not in MON:
        return None
    return datetime(int(m.group(6)), MON[m.group(1)], int(m.group(2)), int(m.group(3)), int(m.group(4)),
                    int(m.group(5)), tzinfo=timezone.utc)


def hstamp(s):
    return datetime.strptime(s.rstrip('Z'), '%Y-%m-%dT%H:%M:%S.%f').replace(tzinfo=timezone.utc)


def main():
    out, logs = sys.argv[1], sys.argv[2]
    cuts = {}          # node -> list of dict(down, up, net, active_before, active_after)
    try:
        with open(os.path.join(out, 'cuts.txt')) as f:
            for ln in f:
                p = ln.split()
                if len(p) < 3:
                    continue
                kv = dict(x.split('=', 1) for x in p[1:] if '=' in x)
                n = kv.get('node')
                if not n:
                    continue
                lst = cuts.setdefault(n, [])
                if kv.get('act') == 'down':
                    lst.append({'down': hstamp(p[0]), 'up': None, 'net': kv.get('net'),
                                'before': kv.get('active_before', '?'), 'after': '?'})
                elif kv.get('act') == 'up' and lst:
                    lst[-1]['up'] = hstamp(p[0])
                elif kv.get('act') == 'after' and lst:
                    lst[-1]['after'] = kv.get('active_after', '?')
    except OSError:
        print('cuts=unread (no cuts.txt in %s)' % out)
        return 2
    start = min((c['down'] for l in cuts.values() for c in l), default=None)
    t = dict(cuts=0, real_cuts=0, failovers=0, cut_in_verify=0, verify_windows=0, nodes_hit=0,
             dm_eio=0, fs_eio=0, content_bad=0, content_err=0, path_err=0, cuts_inrow=0, path_failed=0,
             caw_retry=0, caw_exhausted=0, cut_in_write=0, write_windows=0, nodes_hit_write=0)
    ex = []
    # dm_eio is the multipath device's own errors only.  A bare 'Buffer I/O error' also matched the failed PATH
    # device's 'Buffer I/O error on dev sdb, logical block 1, async page read' -- a buffered readahead of the raw sd
    # device (a prober's, after 'rejecting I/O to offline device'), which never passed through dm or the filesystem --
    # and graded lapq_g32c lap 3 (g32cf1, test10 23:21:20 / test18 23:21:42) EIO-SURFACED with dm_eio=2 while the
    # filesystem's own read through the map in the same second returned ident_rc=0.  A path device's buffered error
    # is the failed path's own, counted with path_err like its 'I/O error, dev sd' lines.
    rx_dm = re.compile(r'I/O error, dev dm-|Buffer I/O error on dev dm-')
    rx_fs = re.compile(r'metadata I/O error|log I/O error|I/O Error Detected|xfs_do_force_shutdown|Shutting down filesystem')
    rx_path = re.compile(r'rejecting I/O to offline device|I/O error, dev sd|Buffer I/O error on dev sd')
    rx_caw = re.compile(r'dlm_caw: (?:caw_slot|read_slot) \d+ I/O error -?\d+, retry (\d+)/(\d+)')
    for name in sorted(os.listdir(logs)):
        if not (name.startswith('kernlog_') and name.endswith('.gz')):
            continue
        node = name[len('kernlog_'):-3]
        try:
            with gzip.open(os.path.join(logs, name), 'rt', errors='replace') as f:
                ls = f.read().splitlines()
        except OSError:
            continue
        # this run's lines only: from the first cut (or the first DRCph mark) on
        first_mark = None
        for ln in ls:
            if 'mxfs-DRCph r=1 ' in ln and 'PHASE=create-start' in ln:
                first_mark = kstamp(ln)
        lo = min(x for x in (start, first_mark) if x is not None) - timedelta(seconds=5) if (start or first_mark) else None
        fails, windows, open_dc = [], [], {}
        wwindows, open_w1 = [], {}
        last_mark = None
        for ln in ls:
            ts = kstamp(ln)
            if ts is None or (lo and ts < lo):
                continue
            if 'Failing path' in ln:
                fails.append(ts)
            if 'mxfs-DRCph r=' in ln:
                last_mark = ts
            mc = rx_caw.search(ln)
            if mc:
                t['caw_retry'] += 1
                if mc.group(1) == mc.group(2):
                    t['caw_exhausted'] += 1
            m = re.search(r'mxfs-DRCph r=(\d+) rank=\d+ PHASE=(dc-done|verify-done)', ln)
            if m:
                if m.group(2) == 'dc-done':
                    open_dc[m.group(1)] = ts
                elif m.group(1) in open_dc:
                    windows.append((open_dc.pop(m.group(1)) - timedelta(seconds=1), ts + timedelta(seconds=1)))
            mw = re.search(r'mxfs-DRCph r=(\d+) rank=\d+ PHASE=(wave1-done|create-done)', ln)
            if mw:
                if mw.group(2) == 'wave1-done':
                    open_w1[mw.group(1)] = ts
                elif mw.group(1) in open_w1:
                    wwindows.append((open_w1.pop(mw.group(1)) - timedelta(seconds=1), ts + timedelta(seconds=1)))
            if rx_dm.search(ln):
                t['dm_eio'] += 1
                if len(ex) < 6:
                    ex.append('%s %s' % (node, ln[:220]))
            elif rx_fs.search(ln):
                t['fs_eio'] += 1
                if len(ex) < 6:
                    ex.append('%s %s' % (node, ln[:220]))
            elif rx_path.search(ln):
                t['path_err'] += 1
            if 'mxfs-drc-CONTENT' in ln and 'MISMATCH' in ln:
                t['content_bad'] += 1
                if 'cmp_rc=2' in ln:
                    t['content_err'] += 1
                if len(ex) < 6:
                    ex.append('%s %s' % (node, ln[ln.find('mxfs-drc'):][:220]))
        t['verify_windows'] += len(windows)
        t['write_windows'] += len(wwindows)
        hit = 0
        whit = 0
        for c in cuts.get(node, []):
            t['cuts'] += 1
            if last_mark is not None and c['down'] <= last_mark + timedelta(seconds=1):
                t['cuts_inrow'] += 1
            if c['before'] != c['net']:
                continue
            t['real_cuts'] += 1
            if c['after'] not in ('?', c['net']):
                t['failovers'] += 1
            end = next((x for x in fails if c['down'] <= x <= c['down'] + timedelta(seconds=30)), None)
            if end is not None:
                t['path_failed'] += 1
            if end is None:
                end = c['up'] or c['down'] + timedelta(seconds=8)
            if any(w0 <= end and c['down'] <= w1 for w0, w1 in windows):
                t['cut_in_verify'] += 1
                hit = 1
            if any(w0 <= end and c['down'] <= w1 for w0, w1 in wwindows):
                t['cut_in_write'] += 1
                whit = 1
        t['nodes_hit'] += hit
        t['nodes_hit_write'] += whit
    print(' '.join('%s=%d' % (k, v) for k, v in t.items()))
    for e in ex:
        print('EX ' + e)
    return 0


if __name__ == '__main__':
    sys.exit(main())
