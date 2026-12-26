#!/usr/bin/env python3
"""tests/sweep_lock_ab_grade.py -- grade a lap queue that runs sustained_io in two
arms of a heartbeat switch: dl_sweep_table_unlocked (hypothesis H-SIO3 of
D-2NETMESH-BOTH-NODES-WITHDRAW-HB-LEASE-EXPIRED-UNDER-SEQ-WRITE-0-90-132,
/mxfs/evidence/lapq_sws1), dl_hb_read_anchored_sleep (H-SIO6,
/mxfs/evidence/lapq_hsa1) or dl_hb_slot_reads (H-SIO7, /mxfs/evidence/lapq_hsb1).

  tests/sweep_lock_ab_grade.py /mxfs/evidence/lapq_sws1 [--window-s 140]

For every lap console <prefix>_<N>.console it reads the run directory the row
logged ("logs: <dir>"), the row's verdict line, and each node's
"SWEEPN <node> ... <dl_sweep_table_reads_n> <dl_sweep_table_unlocked>" line,
or for H-SIO6 its "HSAN <node> <dl_hb_issue_gap_max_ms> <dl_hb_sleep_shortened_n>
<dl_hb_read_anchored_sleep> <dl_hb_decl_held_n>" line, or for H-SIO7 its "HSBN
<node> <dl_hb_slot_reads> <dl_hb_slot_reads_n> <dl_hb_io_workers_n>
<dl_hb_issue_gap_max_ms> <dl_hb_confirm_held_n>" line, or for the whole-record
verification (/mxfs/evidence/lapq_hwv1) its "HWVN <node> <dl_hb_table_read>
<dl_fence_sweep_table_read> <dl_sweep_table_unlocked> <dl_hb_slot_reads>
<dl_auth_suspend> <dl_hb_slot_reads_n>" line; the arm is the switch
those lines report, never the queue line's intent (a lap with none of them, such
as a block-traced run, prints arm=?).  Every arm's TOTAL lines also count, per
class, the lines that mean worse than a suspension (CLOSED, WITHDRAW, HB-STALL,
SHUTDOWN, HUNG-TASK, IO-ERROR, BUG-OOPS, SELF-FENCE) and the nodes that logged
any of them.
From each node's kernlog_<node>.gz in that directory it keeps only the lines
stamped inside [run start, run start + window] -- the kernel log of a node that
was not rebooted between laps also holds the laps before it -- and prints, per
node, every lease suspension, every monitor pass slow enough to be logged
(P-HB-MONSLOW with its lease_ms field), every slow beat (P-HB-SLOW), every
heartbeat I/O abandoned at its bound (P-HB-IO-ABANDON), and a count of the
lines that mean worse (closure, stall, shutdown, hung task, BUG, Oops).

Each suspension is classed by what preceded it on the same node within 8 s:
  SWEEP-LOCK  a monitor pass whose longest ctx->lock wait was >= 1000 ms
              behind mxfs_disklock_read_hb_table (the mechanism H-SIO3 names)
  IO-BOUND    a beat or table read that ran out the hb_io bound (rc=-110),
              or an abandoned heartbeat command
  OTHER       neither
The window and the 8 s / 1000 ms limits are printed with the result; nothing
here decides the hypothesis -- the queue header's REACHED/SUPPORTED rules do,
read against these lines.
"""
import datetime
import glob
import gzip
import os
import re
import sys

STAMP = re.compile(r'^\[([A-Z][a-z]{2} [A-Z][a-z]{2} +\d+ \d\d:\d\d:\d\d \d{4})\] (.*)$')
RUNDIR = re.compile(r'run_[a-z_0-9]+_(\d{8}T\d{6})Z')
LEAD_S = 8
LOCKWAIT_MS = 1000
LEASE_MS = 8000     # the SCSI attachment's authority lease (P290 lease_ms=8000)
# P290-AUTH-WITHDRAW-THREAD is the withdraw thread starting at mount, not a withdrawal
WORSE = re.compile(r'P290-AUTH-CLOSED|P290-AUTH-WITHDRAW(?!-THREAD)|P278-HB-STALL|Shutting down filesystem|'
                   r'blocked for more than|BUG:|Oops|I/O error|P131-SELF-FENCE')


def worse_class(text):
    """The class of one WORSE line, for the per-arm totals."""
    for pat, k in ((r'P290-AUTH-CLOSED', 'CLOSED'), (r'P290-AUTH-WITHDRAW', 'WITHDRAW'),
                   (r'P278-HB-STALL', 'HB-STALL'), (r'Shutting down filesystem', 'SHUTDOWN'),
                   (r'blocked for more than', 'HUNG-TASK'), (r'I/O error', 'IO-ERROR'),
                   (r'BUG:|Oops', 'BUG-OOPS'), (r'P131-SELF-FENCE', 'SELF-FENCE')):
        if re.search(pat, text):
            return k
    return 'OTHER'


def field(text, name):
    m = re.search(r'\b' + re.escape(name) + r'=(\S+)', text)
    return m.group(1) if m else None


def num(text, name):
    v = field(text, name)
    try:
        return int(v)
    except (TypeError, ValueError):
        return None


def parse_console(path):
    run_dir = None
    verdict = None
    sweep = {}
    hsan = {}
    hsbn = {}
    hwvn = {}
    # newline='\n': the ssh banner that lands inside a SWEEPN line carries bare
    # carriage returns, and universal newlines would split the line there
    with open(path, errors='replace', newline='\n') as f:
        for line in f:
            line = line.rstrip('\n').replace('\r', ' ')
            m = re.match(r'^\s*logs: (\S+)', line)
            if m and RUNDIR.search(m.group(1)):
                run_dir = m.group(1)
            m = re.match(r'^\s*(PASS|FAIL|SKIP|FLAKY)\s+sustained_io\s+(.*)$', line)
            if m:
                verdict = m.group(1) + ' ' + m.group(2)[:150]
            m = re.match(r'^SWEEPN (test\d+) .*?(\d+) (\d+)\s*$', line)
            if m:
                sweep[m.group(1)] = (int(m.group(2)), int(m.group(3)))
            # the four counters are the line's last four numbers (an ssh banner
            # can land between the node name and them)
            m = re.match(r'^HSAN (test\d+) .*?(\d+) (\d+) (\d+) (\d+)\s*$', line)
            if m:
                hsan[m.group(1)] = tuple(int(m.group(i)) for i in range(2, 6))
            # H-SIO7: the five counters are the line's last five numbers
            m = re.match(r'^HSBN (test\d+) .*?(\d+) (\d+) (\d+) (\d+) (\d+)\s*$', line)
            if m:
                hsbn[m.group(1)] = tuple(int(m.group(i)) for i in range(2, 7))
            # whole-record verification: five switches then the slot-read counter,
            # the line's last six numbers
            m = re.match(r'^HWVN (test\d+) .*?(\d+) (\d+) (\d+) (\d+) (\d+) (\d+)\s*$', line)
            if m:
                hwvn[m.group(1)] = tuple(int(m.group(i)) for i in range(2, 8))
    return run_dir, verdict, sweep, hsan, hsbn, hwvn


def node_lines(gz, t0, t1):
    """The lines of this lap's own mount: from the last 'DLM init: node_id=...
    requested_transport' line (each lap's prep reloads the module and mounts
    anew) to the end of the dump, which run.sh takes after the row.  The guest's
    dmesg -T stamps can sit seconds off the host's clock, so the run directory's
    host-UTC name is not used to cut the log; t0/t1 are used only when a log has
    no mount line at all."""
    stamped = []
    last_mount = None
    with gzip.open(gz, 'rt', errors='replace', newline='\n') as f:
        for line in f:
            m = STAMP.match(line.rstrip('\n'))
            if not m:
                continue
            t = datetime.datetime.strptime(re.sub(' +', ' ', m.group(1)), '%a %b %d %H:%M:%S %Y')
            if 'mxfs: DLM init: node_id=' in m.group(2) and 'requested_transport' in m.group(2):
                last_mount = len(stamped)
            stamped.append((t, m.group(2)))
    if last_mount is not None:
        return stamped[last_mount:]
    return [(t, x) for t, x in stamped if t0 <= t <= t1]


def grade_node(lines):
    events = []
    worse = []
    for t, text in lines:
        if 'P290-AUTH-SUSPENDED ' in text:
            events.append((t, 'SUSP', text))
        elif 'P290-AUTH-RESUMED ' in text:
            events.append((t, 'RESUMED', 'suspended_ms=%s anchor_ms=%s deadline_ms=%s' % (
                field(text, 'suspended_ms'), field(text, 'anchor_ms'), field(text, 'deadline_ms'))))
        elif 'P-HB-MONSLOW ' in text and 'lease_ms=' in text:
            events.append((t, 'MONSLOW', 'monitor_ms=%s table_read_ms=%s table_rc=%s lockwaits=%s '
                           'lockwait_max_ms=%s max_holder=%s' % (
                               field(text, 'monitor_ms'), field(text, 'table_read_ms'),
                               field(text, 'table_rc'), field(text, 'lockwaits'),
                               field(text, 'lockwait_max_ms'), field(text, 'max_holder'))))
        elif 'P-HB-SLOW ' in text:
            events.append((t, 'HBSLOW', 'write_ms=%s lockwait_ms=%s rc=%s age_since_last_ok_ms=%s' % (
                field(text, 'write_ms'), field(text, 'lockwait_ms'), field(text, 'rc'),
                field(text, 'age_since_last_ok_ms'))))
        elif 'P-HB-IO-ABANDON ' in text:
            events.append((t, 'ABANDON', 'op=%s bound_ms=%s outstanding=%s' % (
                field(text, 'op'), field(text, 'bound_ms'), field(text, 'outstanding'))))
        elif 'P-HB-IO-LATE ' in text:
            # the abandoned command's own return: held_ms is its whole latency
            events.append((t, 'LATE', 'op=%s rc=%s held_ms=%s' % (
                field(text, 'op'), field(text, 'rc'), field(text, 'held_ms'))))
        elif 'P-HB-IO-BUSY ' in text:
            events.append((t, 'BUSY', 'op=%s outstanding=%s' % (field(text, 'op'), field(text, 'outstanding'))))
        elif 'P-HB-ISSUE-GAP ' in text:
            events.append((t, 'ISSUEGAP', 'gap_ms=%s anchored=%s max_ms=%s' % (
                field(text, 'gap_ms'), field(text, 'anchored'), field(text, 'max_ms'))))
        elif 'P-HB-DECL-HELD ' in text:
            events.append((t, 'DECLHELD', 'slot=%s eq=%s since_change_ms=%s window_ms=%s' % (
                field(text, 'slot'), field(text, 'eq'), field(text, 'since_change_ms'),
                field(text, 'window_ms'))))
        if WORSE.search(text):
            worse.append((t, text[:160]))
    return events, worse


def classify(events, raw):
    """raw: the node's in-window (t, text) lines; returns [(t, class, cause)]."""
    out = []
    for t, kind, text in events:
        if kind != 'SUSP':
            continue
        cls, cause = 'OTHER', '-'
        for t2, text2 in raw:
            if not (t - datetime.timedelta(seconds=LEAD_S) <= t2 <= t):
                continue
            if 'P-HB-MONSLOW ' in text2 and 'lease_ms=' in text2:
                holder = field(text2, 'max_holder') or ''
                lw = num(text2, 'lockwait_max_ms') or 0
                if lw >= LOCKWAIT_MS and holder.startswith('mxfs_disklock_read_hb_table'):
                    cls, cause = 'SWEEP-LOCK', '%s lockwait_max_ms=%d %s' % (
                        t2.strftime('%H:%M:%S'), lw, holder)
                    break
                if field(text2, 'table_rc') == '-110' and cls == 'OTHER':
                    cls, cause = 'IO-BOUND', '%s monitor table_read_ms=%s table_rc=-110' % (
                        t2.strftime('%H:%M:%S'), field(text2, 'table_read_ms'))
            elif 'P-HB-SLOW ' in text2 and field(text2, 'rc') == '-110' and cls == 'OTHER':
                cls, cause = 'IO-BOUND', '%s beat write_ms=%s rc=-110' % (
                    t2.strftime('%H:%M:%S'), field(text2, 'write_ms'))
            elif 'P-HB-IO-ABANDON ' in text2 and cls == 'OTHER':
                cls, cause = 'IO-BOUND', '%s abandoned op=%s' % (t2.strftime('%H:%M:%S'), field(text2, 'op'))
        out.append((t, cls, cause))
    return out


def main():
    args = sys.argv[1:]
    window_s = 140
    if '--window-s' in args:
        i = args.index('--window-s')
        window_s = int(args[i + 1])
        del args[i:i + 2]
    if len(args) != 1:
        sys.stderr.write(__doc__)
        return 2
    prefix = args[0]
    consoles = sorted(glob.glob(prefix + '_*.console'),
                      key=lambda p: int(re.search(r'_(\d+)\.console$', p).group(1)))
    print('window: run start .. +%d s; suspension lead %d s; lock wait >= %d ms behind '
          'mxfs_disklock_read_hb_table' % (window_s, LEAD_S, LOCKWAIT_MS))
    totals = {}
    late = {}
    gaps = {}
    for c in consoles:
        lap = int(re.search(r'_(\d+)\.console$', c).group(1))
        run_dir, verdict, sweep, hsan, hsbn, hwvn = parse_console(c)
        print('=' * 100)
        if hwvn:
            knobs = sorted({v[:5] for v in hwvn.values()})
            arm = 'switches(table,sweep_table,sweep_unlocked,slot_reads,auth_suspend)=%s' % '|'.join(
                ','.join(str(x) for x in k) for k in knobs)
            print('LAP %d %s nodes_with_count=%d run=%s' % (
                lap, arm, len(hwvn), os.path.basename(run_dir) if run_dir else None))
            for node in sorted(hwvn, key=lambda n: int(n[4:])):
                print('  HWVN %-6s table_read=%d fence_sweep_table_read=%d sweep_unlocked=%d slot_reads=%d '
                      'auth_suspend=%d slot_reads_n=%d' % ((node,) + hwvn[node]))
        elif hsbn:
            knobs = sorted({v[0] for v in hsbn.values()})
            arm = 'slot_reads=%s' % ','.join(str(k) for k in knobs)
            gmax = max(v[3] for v in hsbn.values())
            print('LAP %d %s nodes_with_count=%d gap_max_ms=%d run=%s' % (
                lap, arm, len(hsbn), gmax, os.path.basename(run_dir) if run_dir else None))
            for node in sorted(hsbn, key=lambda n: int(n[4:])):
                s, sn, w, g, h = hsbn[node]
                print('  HSBN %-6s slot_reads=%d slot_reads_n=%-6d io_workers=%-3d issue_gap_max_ms=%-5d '
                      'confirm_held=%d' % (node, s, sn, w, g, h))
                gaps.setdefault(arm + ' node-max', []).append(g)
        elif hsan:
            knobs = sorted({v[2] for v in hsan.values()})
            arm = 'anchored=%s' % ','.join(str(k) for k in knobs)
            gmax = max(v[0] for v in hsan.values())
            print('LAP %d %s nodes_with_count=%d gap_max_ms=%d run=%s' % (
                lap, arm, len(hsan), gmax, os.path.basename(run_dir) if run_dir else None))
            for node in sorted(hsan, key=lambda n: int(n[4:])):
                g, s, a, h = hsan[node]
                print('  HSAN %-6s issue_gap_max_ms=%-5d sleep_shortened=%-5d anchored=%d decl_held=%d' % (
                    node, g, s, a, h))
                gaps.setdefault(arm + ' node-max', []).append(g)
                if h:
                    totals[(arm, 'DECL-HELD-nodes')] = totals.get((arm, 'DECL-HELD-nodes'), 0) + 1
        else:
            knobs = sorted({v[1] for v in sweep.values()})
            counts = sorted({v[0] for v in sweep.values()})
            arm = 'unlocked=%s' % ','.join(str(k) for k in knobs) if knobs else 'arm=?'
            print('LAP %d %s sweep_reads=%s nodes_with_count=%d run=%s' % (
                lap, arm, ','.join(str(x) for x in counts), len(sweep),
                os.path.basename(run_dir) if run_dir else None))
        print('  verdict: %s' % verdict)
        if verdict:
            k = 'verdict-' + verdict.split()[0]
            totals[(arm, k)] = totals.get((arm, k), 0) + 1
        if not run_dir or not os.path.isdir(run_dir):
            print('  NO RUN DIRECTORY')
            continue
        t0 = datetime.datetime.strptime(RUNDIR.search(run_dir).group(1), '%Y%m%dT%H%M%S')
        t1 = t0 + datetime.timedelta(seconds=window_s)
        for gz in sorted(glob.glob(os.path.join(run_dir, 'kernlog_*.gz')),
                         key=lambda p: int(re.search(r'test(\d+)', p).group(1))):
            node = re.search(r'kernlog_(test\d+)\.gz', gz).group(1)
            raw = node_lines(gz, t0, t1)
            events, worse = grade_node(raw)
            cls = classify(events, raw)
            rec = os.path.join(run_dir, node)
            reason = ''
            if os.path.exists(rec):
                with open(rec, errors='replace') as f:
                    for line in f:
                        if line.startswith('RESULT:') and 'src=test' in line:
                            reason = line.strip()[:60] + ' ... ' + (line.strip().split('reason=')[-1])[:80]
            print('  %-6s lines=%-5d susp=%d %s%s' % (
                node, len(raw), len(cls),
                ' '.join('%s:%s' % (t.strftime('%H:%M:%S'), k) for t, k, _ in cls),
                ('  | ' + reason) if reason else ''))
            for t, kind, text in events:
                print('      %s %-8s %s' % (t.strftime('%H:%M:%S'), kind, text[:200]))
            for t, k, cause in cls:
                print('      => %s %s caused-by: %s' % (t.strftime('%H:%M:%S'), k, cause))
                totals[(arm, k)] = totals.get((arm, k), 0) + 1
            # the beat-to-beat issue gap around each suspension: the lease the
            # suspension ran out was anchored at (its deadline_ms - lease) and the
            # beat that resumed it was issued at its own anchor_ms
            susp_dl = None
            for t, kind, text in events:
                if kind == 'SUSP':
                    susp_dl = num(text, 'deadline_ms')
                elif kind == 'RESUMED' and susp_dl is not None:
                    anc = num(text, 'anchor_ms')
                    if anc is not None:
                        gap = anc - (susp_dl - LEASE_MS)
                        print('      GAP %s prev_anchor=%d resume_anchor=%d issue_gap_ms=%d' % (
                            t.strftime('%H:%M:%S'), susp_dl - LEASE_MS, anc, gap))
                        gaps.setdefault(arm, []).append(gap)
                    susp_dl = None
            seen = set()
            for t, text in worse:
                k = worse_class(text)
                totals[(arm, 'WORSE-' + k)] = totals.get((arm, 'WORSE-' + k), 0) + 1
                seen.add(k)
            for k in seen:
                totals[(arm, 'WORSE-nodes-' + k)] = totals.get((arm, 'WORSE-nodes-' + k), 0) + 1
            for t, text in worse[:4]:
                print('      !! %s %s' % (t.strftime('%H:%M:%S'), text))
            if len(worse) > 4:
                print('      !! ... %d more' % (len(worse) - 4))
            for t, kind, text in events:
                if kind == 'LATE':
                    late.setdefault((arm, field(text, 'op')), []).append(num(text, 'held_ms') or 0)
                if kind == 'MONSLOW':
                    holder = field(text, 'max_holder') or ''
                    lw = num(text, 'lockwait_max_ms') or 0
                    if holder.startswith('mxfs_disklock_read_hb_table'):
                        totals[(arm, 'MONSLOW-behind-sweep')] = totals.get((arm, 'MONSLOW-behind-sweep'), 0) + 1
                        if lw >= LOCKWAIT_MS:
                            totals[(arm, 'MONSLOW-behind-sweep>=1000')] = \
                                totals.get((arm, 'MONSLOW-behind-sweep>=1000'), 0) + 1
    print('=' * 100)
    for k in sorted(totals):
        print('TOTAL %s %s %d' % (k[0], k[1], totals[k]))
    for k in sorted(gaps):
        print('GAPS %s issue_gap_ms=%s' % (k, ','.join(str(x) for x in sorted(gaps[k]))))
    for k in sorted(late):
        v = sorted(late[k])
        print('LATE %s op=%s n=%d held_ms min=%d median=%d max=%d all=%s' % (
            k[0], k[1], len(v), v[0], v[len(v) // 2], v[-1], ','.join(str(x) for x in v)))
    return 0


if __name__ == '__main__':
    sys.exit(main())
