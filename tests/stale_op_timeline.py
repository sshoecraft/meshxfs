#!/usr/bin/env python3
"""tests/stale_op_timeline.py -- what both nodes did to a directory around each
P-STALE-DIR-OP of a tests/dir_owed_nested_lap.sh lap (STALE_LOG=1).

A P-STALE-DIR-OP line says a lookup ran while its directory carried
i_dlm_stale, and (with the admission table) when that task's DLM hold was
counted.  Whether the base it read was really out of date depends on what
happened to the directory between that admission and the lookup: a full
release on B (P51-REL), a grant to the peer (P74-GRANT on A), A's own release.
This prints, for each selected stale op, B's and A's events on the directory
in that interval and a little before, on one wall clock (each node's monotonic
kernel timestamps are mapped to realns through its own lines that carry both).

Usage: tests/stale_op_timeline.py <lap evidence dir> [--gap N] [--src S]
           [--max K] [--before-ms M]
  --gap N   only stale ops whose dir_gen - loaded_gen == N
  --src S   only stale ops with stale_src=S
  --max K   at most K stale ops (default 3)
  --before-ms M  also show M ms before the admission (default 5)
       tests/stale_op_timeline.py <lap evidence dir> --classify
  Every stale op, classified by the directory's grant generations, which
  order every grant of the lock on both nodes without the nodes' clocks
  (millisecond cross-node ordering by wall clock is skewed): g_adm, B's last
  grant before the task's admission, and g_op, B's last grant before its
  lookup.  PEER-EX-INSIDE: an EX grant to A has a generation in (g_adm, g_op],
  so A could have changed the directory while the task held its count, and the
  base it read may be out of date.  B-RELEASED-INSIDE: B fully released the
  directory (P51-REL) between the two.  Otherwise CURRENT: no grant to the peer
  came between the task's admission and its lookup, and the flag alone made it
  a stale op.
Reads kmsg_A.txt and kmsg_B.txt of the evidence directory.  Measurement only.
"""
import re
import sys

TS = re.compile(r'^\[\s*([0-9]+\.[0-9]+)\]')
KV = re.compile(r'(\w+)=(\S+)')


def load(path):
    lines = []
    with open(path, 'rb') as fh:
        for raw in fh:
            s = raw.decode('utf-8', 'replace').rstrip('\n')
            m = TS.match(s)
            if m:
                lines.append((float(m.group(1)), s))
    return lines


def offset(lines):
    """realns - mono, from the lines that carry realns (median of samples)."""
    offs = []
    for mono, s in lines:
        m = re.search(r'realns=([0-9]{15,})', s)
        if m:
            offs.append(int(m.group(1)) / 1e9 - mono)
    if not offs:
        return None
    offs.sort()
    return offs[len(offs) // 2]


GRANT = re.compile(r'P74-GRANT ino=([0-9]+) mode=(PR|EX) status=0 gen=([0-9]+)')


def classify(ev):
    la = load(ev + '/kmsg_A.txt')
    lb = load(ev + '/kmsg_B.txt')
    a_ex = {}       # ino -> set of generations granted EX to A
    b_grants = {}   # ino -> [(mono, gen)] of B's grants, in log order
    b_rel = {}      # ino -> [mono] of B's full releases
    for mono, s in la:
        m = GRANT.search(s)
        if m and m.group(2) == 'EX':
            a_ex.setdefault(m.group(1), set()).add(int(m.group(3)))
    for mono, s in lb:
        m = GRANT.search(s)
        if m:
            b_grants.setdefault(m.group(1), []).append((mono, int(m.group(3))))
            continue
        m = re.search(r'P51-REL ino=([0-9]+) ', s)
        if m:
            b_rel.setdefault(m.group(1), []).append(mono)
    # P74-GRANT is capped (8000 lines per module load, dlm/dlm.c): past either
    # node's last grant line the grants are no longer logged, and a stale op
    # there would read as CURRENT for want of them.  The cutoff is the earlier
    # of the two last lines on B's clock, less a margin for the clock mapping.
    oa, ob = offset(la), offset(lb)
    last_a = max([m for m, s in la if 'P74-GRANT' in s] or [0.0])
    last_b = max([m for m, s in lb if 'P74-GRANT' in s] or [0.0])
    cut_b = min(last_b, last_a + oa - ob if oa is not None and ob is not None else 0.0) - 0.05
    n74a = sum(1 for m, s in la if 'P74-GRANT' in s)
    n74b = sum(1 for m, s in lb if 'P74-GRANT' in s)
    tally = {}
    examples = {}
    nops = 0
    for mono, s in lb:
        if 'P-STALE-DIR-OP' not in s:
            continue
        nops += 1
        f = dict(KV.findall(s))
        dp = f.get('dp')
        age = int(f.get('admit_age_us', '0') or 0) / 1e6
        t_adm = mono - age
        gl = b_grants.get(dp, [])
        g_adm = max([g for t, g in gl if t <= t_adm] or [-1])
        g_op = max([g for t, g in gl if t <= mono] or [-1])
        # The lock's grant generations are one sequence across both nodes
        # (B PR 13650 then B EX 13651; A's release at 13715 then B PR
        # 13716), so a generation in (g_adm, g_op] that B never received went
        # to the peer: B's own log decides it while B's grant lines last.
        bset = set(g for t, g in gl)
        if n74b >= 7999 and mono > last_b - 0.001:
            verdict = 'UNPLACED-PAST-B-GRANT-LOG-CAP'
        elif f.get('admit', 'none') == 'none' or g_adm < 0:
            verdict = 'UNPLACED'
        elif any(g not in bset for g in range(g_adm + 1, g_op + 1)):
            verdict = 'PEER-GRANT-INSIDE'
        elif any(t_adm < t <= mono for t in b_rel.get(dp, ())):
            verdict = 'B-RELEASED-INSIDE'
        elif g_op == g_adm:
            verdict = 'CURRENT-SAME-GRANT'
        else:
            verdict = 'CURRENT-OWN-GRANTS-ONLY'
        try:
            gap = int(f.get('dir_gen', 0)) - int(f.get('loaded_gen', 0))
        except ValueError:
            gap = -99
        key = (verdict, 'gap=%d' % gap, 'src=' + f.get('stale_src', '?'))
        tally[key] = tally.get(key, 0) + 1
        examples.setdefault(verdict, '%s pid=%s g_adm=%d g_op=%d admit=%s' % (
            s.split('mxfs: ', 1)[-1][:60], f.get('pid'), g_adm, g_op, f.get('admit')))
    print('stale ops: %d; A EX grants: %d generations; B grants: %d; P74-GRANT lines A=%d B=%d (cap 8000), cutoff on B at %.3f' % (
        nops, sum(len(v) for v in a_ex.values()), sum(len(v) for v in b_grants.values()),
        n74a, n74b, cut_b))
    for k in sorted(tally, key=lambda x: (x[0], -tally[x])):
        print('%5d %s' % (tally[k], ' '.join(k)))
    for v, e in sorted(examples.items()):
        print('  e.g. %s: %s' % (v, e))
    return 0


def main(argv):
    if len(argv) < 2:
        print(__doc__)
        return 2
    ev = argv[1]
    if len(argv) > 2 and argv[2] == '--classify':
        return classify(ev)
    gap = src = None
    k = 3
    before_ms = 5.0
    i = 2
    while i < len(argv):
        if argv[i] == '--gap':
            gap = int(argv[i + 1]); i += 2
        elif argv[i] == '--src':
            src = argv[i + 1]; i += 2
        elif argv[i] == '--max':
            k = int(argv[i + 1]); i += 2
        elif argv[i] == '--before-ms':
            before_ms = float(argv[i + 1]); i += 2
        else:
            print('unknown argument', argv[i]); return 2
    la = load(ev + '/kmsg_A.txt')
    lb = load(ev + '/kmsg_B.txt')
    oa, ob = offset(la), offset(lb)
    if oa is None or ob is None:
        print('no realns-bearing line on one node: cannot align the clocks')
        return 2
    shown = 0
    for mono, s in lb:
        if 'P-STALE-DIR-OP' not in s:
            continue
        f = dict(KV.findall(s))
        try:
            g = int(f.get('dir_gen', 0)) - int(f.get('loaded_gen', 0))
        except ValueError:
            continue
        if gap is not None and g != gap:
            continue
        if src is not None and f.get('stale_src') != src:
            continue
        dp = f.get('dp')
        op_real = int(f['realns']) / 1e9 if 'realns' in f else mono + ob
        age_us = int(f.get('admit_age_us', '0') or 0)
        adm_real = op_real - age_us / 1e6
        lo = adm_real - before_ms / 1000.0
        hi = op_real + 0.0005
        print('=' * 100)
        print('STALE OP pid=%s gap=%d src=%s admit=%s a_stale=%s a_state=%s state=%s owed=%s age_us=%d' % (
            f.get('pid'), g, f.get('stale_src'), f.get('admit'), f.get('admit_stale'),
            f.get('admit_state'), f.get('state'), f.get('owed'), age_us))
        print('  admitted at %.6f, lookup at %.6f (wall s)' % (adm_real, op_real))
        pat = re.compile(r'(ino|dp)=%s\b' % re.escape(dp))
        ev_lines = []
        for node, lines, off in (('A', la, oa), ('B', lb, ob)):
            for m2, s2 in lines:
                r = m2 + off
                if lo <= r <= hi and pat.search(s2) and 'P-STALE-DIR-OP' not in s2:
                    ev_lines.append((r, node, s2))
        for r, node, s2 in sorted(ev_lines):
            mark = ' <adm' if abs(r - adm_real) < 0.0002 else ''
            body = s2.split('mxfs: ', 1)[-1]
            print('  %+9.3f ms %s %s%s' % ((r - adm_real) * 1000, node, body[:170], mark))
        shown += 1
        if shown >= k:
            break
    if not shown:
        print('no stale op matched')
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
