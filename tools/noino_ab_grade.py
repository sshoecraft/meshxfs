#!/usr/bin/env python3
"""noino_ab_grade.py -- per-lap numbers of a noino_reclaim storm A/B lap queue, for grading its frozen READ.

    tools/noino_ab_grade.py <lapq-label> [--arm-re REGEX]

Reads /mxfs/evidence/lapq_<label>.log for each finished lap's RESULT line (evidence=, module=, console=), then the
lap's evidence directory and console.  The arm is the lap's with_host_load label (e.g. rah1_c1 -> arm 'c'), taken
from the console's queue command line or the RESULT line; --arm-re picks it out of that label (default: the letters
after the last underscore).

Per lap it prints:
    valid       SOAK_DONE seconds on A/B (both >= 600 is a full soak), the module srcversion, host-load ran
    stall       STALL lines on A+B, and the slowest names op (s, node, op)
    rahead      resv_ahead_queued / granted / denied per node (NCL_CTR lines, when the queue asked for them)
    boot        ledger page bootstraps: 'P-TAUTH-ACTIVATE ... from=UNOWNED' (A+B) and 'P-HOFF-FROZEN-RX' (A+B)
    prep1       'P-ACQ-NOQUEUE-PREPARE-SLOW type=1' lines (A+B) and their summed ms
    safety      NCL_VERIFY_RC A/B, the NCL_CHK rc, corrupt* from NCL_KMSG, INTEG counters, kernel BUG/Oops/
                shutdown lines, hung-task reports that are not a guest root jbd2/dm-0, names-thread errors
and then the means per arm for slowest-op, boot and prep1.  It reads only; nothing is graded for you.
"""
import argparse
import collections
import os
import re
import statistics
import sys

EV = '/mxfs/evidence'


def read(path):
    try:
        with open(path, 'r', errors='replace') as f:
            return f.read()
    except OSError:
        return ''


def laps(label):
    out = []
    starts = {}
    for line in read(os.path.join(EV, 'lapq_%s.log' % label)).splitlines():
        m = re.match(r'QUEUE lap=(\d+) starting .*?with_host_load\.sh (\S+)', line)
        if m:
            starts[int(m.group(1))] = m.group(2)
            continue
        m = re.match(r'QUEUE lap=(\d+) rc=(-?\d+) .*', line)
        if not m:
            continue
        ev = re.search(r'evidence=(\S+)', line)
        con = re.search(r'console=(\S+)', line)
        mod = re.search(r'srcversion=(\S+)', line) or re.search(r'module=([0-9A-F]+)@', line)
        out.append({'lap': int(m.group(1)), 'rc': int(m.group(2)), 'line': line,
                    'label': starts.get(int(m.group(1))),
                    'ev': ev.group(1) if ev else None, 'console': con.group(1) if con else None,
                    'module': mod.group(1) if mod else '?'})
    return out


def evidence_dir(lap):
    """the lap's evidence dir: from the RESULT line, else the console's NCL_LAP_START evidence="""
    if lap['ev'] and os.path.isdir(lap['ev']):
        return lap['ev']
    con = read(lap['console']) if lap['console'] else ''
    m = re.search(r'NCL_LAP_START .*?evidence=(\S+)', con)
    if m and os.path.isdir(m.group(1)):
        return m.group(1)
    if lap['ev']:
        # the RESULT line's path can be cut; take the unique dir it prefixes
        base = os.path.dirname(lap['ev'])
        stem = os.path.basename(lap['ev'])
        try:
            hits = [d for d in os.listdir(base) if d.startswith(stem)]
        except OSError:
            hits = []
        if len(hits) == 1:
            return os.path.join(base, hits[0])
    return None


def arm_of(lap, arm_re):
    lab = lap.get('label')
    if not lab:
        con = read(lap['console']) if lap['console'] else ''
        m = re.search(r'with_host_load\.sh (\S+)', con) or re.search(r'label=(\S+)', lap['line'])
        lab = m.group(1) if m else '?'
    a = re.search(arm_re, lab)
    return lab, (a.group(1) if a else '?')


def slowest(evd):
    best = (0.0, '', '')
    stalls = 0
    for node in 'AB':
        for line in read(os.path.join(evd, 'soak_%s.txt' % node)).splitlines():
            if line.startswith('STALL '):
                stalls += 1
            m = re.match(r'(?:STALL|SLOWEST) INTEG_SOAK_NAMES (.*?) took ([\d.]+) s', line)
            if m and float(m.group(2)) > best[0]:
                best = (float(m.group(2)), node, m.group(1)[:60])
    return stalls, best


def kmsg_counts(evd):
    boot_act = boot_frz = prep_n = 0
    prep_ms = 0
    bad = collections.Counter()
    for node in 'AB':
        txt = read(os.path.join(evd, 'kmsg_%s.txt' % node))
        for line in txt.splitlines():
            if 'P-TAUTH-ACTIVATE' in line and 'from=UNOWNED' in line:
                boot_act += 1
            elif 'P-HOFF-FROZEN-RX' in line:
                boot_frz += 1
            elif 'P-ACQ-NOQUEUE-PREPARE-SLOW type=1 ' in line:
                prep_n += 1
                m = re.search(r' ms=(\d+)', line)
                if m:
                    prep_ms += int(m.group(1))
            elif re.search(r'\bBUG:|Oops|general protection fault, .*kernel|Shutting down filesystem', line):
                bad['%s:bug/shutdown' % node] += 1
            elif 'blocked for more than' in line and not re.search(r'jbd2/dm-0|jbd2/sda|appstreamcli', line):
                bad['%s:hung' % node] += 1
    return boot_act, boot_frz, prep_n, prep_ms, bad


def console_facts(con):
    f = {}
    for node in 'AB':
        m = re.search(r'NCL_SOAK %s: SOAK_DONE .*?seconds=(\d+)' % node, con)
        f['secs_' + node] = int(m.group(1)) if m else -1
        m = re.search(r'NCL_SOAK %s: .*?INTEG_SOAK_NAMES ok=\d+ (.*?) node=' % node, con)
        f['integ_' + node] = m.group(1) if m else '?'
        m = re.search(r'NCL_VERIFY %s: .*?NCL_VERIFY_RC=(\d+)' % node, con)
        f['verify_' + node] = m.group(1) if m else '?'
        m = re.search(r'NCL_KMSG %s: corrupt=(\d+) corrupt2=(\d+) corrupt3=(\d+)' % node, con)
        f['corrupt_' + node] = '/'.join(m.groups()) if m else '?'
    m = re.search(r'NCL_CHK \S+ on \S+ rc=(\d+)', con)
    f['chk'] = m.group(1) if m else '?'
    f['hostload'] = 'NCL_HOSTLOAD_MARK' in con or 'HOSTLOAD' in con
    return f


def ctrs(evd, names):
    out = {}
    for node in 'AB':
        txt = read(os.path.join(evd, 'ctr_%s.txt' % node))
        vals = []
        for n in names:
            m = re.findall(r'NCL_CTR %s=(-?\d+)' % n, txt)
            vals.append(m[-1] if m else '?')
        out[node] = '/'.join(vals)
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('label')
    ap.add_argument('--arm-re', default=r'_([a-z]+)\d*$')
    a = ap.parse_args()
    per_arm = collections.defaultdict(lambda: collections.defaultdict(list))
    for lap in laps(a.label):
        lab, arm = arm_of(lap, a.arm_re)
        evd = evidence_dir(lap)
        if not evd:
            print('lap %d %s arm=%s rc=%d NO EVIDENCE DIR (%s)' % (lap['lap'], lab, arm, lap['rc'],
                                                                  lap['line'][:160]))
            continue
        con = read(lap['console']) if lap['console'] else ''
        cf = console_facts(con)
        stalls, (sl_s, sl_n, sl_op) = slowest(evd)
        ba, bf, pn, pms, bad = kmsg_counts(evd)
        rc = ctrs(evd, ['resv_ahead_queued', 'resv_ahead_granted', 'resv_ahead_denied'])
        print('lap %d %s arm=%s rc=%d module=%s evidence=%s' % (lap['lap'], lab, arm, lap['rc'], lap['module'],
                                                               os.path.basename(evd)))
        print('   valid  secs A/B %d/%d hostload=%s' % (cf['secs_A'], cf['secs_B'], cf['hostload']))
        print('   stall  STALL=%d slowest=%.3f s (%s %s)' % (stalls, sl_s, sl_n, sl_op))
        print('   rahead queued/granted/denied A %s B %s' % (rc['A'], rc['B']))
        print('   boot   activate_from_unowned=%d frozen_rx=%d total=%d' % (ba, bf, ba + bf))
        print('   prep1  n=%d sum=%.1f s' % (pn, pms / 1000.0))
        print('   safety verify A/B %s/%s chk=%s corrupt A %s B %s integ A [%s] B [%s] kernel=%s' % (
            cf['verify_A'], cf['verify_B'], cf['chk'], cf['corrupt_A'], cf['corrupt_B'], cf['integ_A'],
            cf['integ_B'], dict(bad) or 'none'))
        per_arm[arm]['slowest'].append(sl_s)
        per_arm[arm]['stall'].append(stalls)
        per_arm[arm]['boot'].append(ba + bf)
        per_arm[arm]['prep1_s'].append(pms / 1000.0)
    for arm, d in sorted(per_arm.items()):
        print('ARM %s laps=%d slowest_mean=%.2f stall_laps=%d boot_mean=%.1f prep1_mean=%.1f s  slowest=%s' % (
            arm, len(d['slowest']), statistics.mean(d['slowest']), sum(1 for s in d['stall'] if s),
            statistics.mean(d['boot']), statistics.mean(d['prep1_s']),
            ' '.join('%.1f' % s for s in d['slowest'])))
    return 0


if __name__ == '__main__':
    sys.exit(main())
