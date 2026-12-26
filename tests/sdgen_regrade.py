#!/usr/bin/env python3
"""tests/sdgen_regrade.py -- grade a tests/dir_owed_nested_lap.sh AB=sdgen lap by
what each stale self-demote decided, for
D-ACQUIRE-IN-FLIGHT-COMPLETES-ON-THE-EX-ITS-OWN-NODE-RELEASED.

  tests/sdgen_regrade.py [--arm control|fix] [--kv] <evidence-dir> [<evidence-dir> ...]

--arm names the arm instead of reading it from the lap's RESULT line (the lap
itself calls this before it prints one); --kv prints one SDGRADE line per
directory, key=value, for tests/dir_owed_nested_lap.sh to grade from.

Why a regrade.  The lap's own grade keys every rule on held_mode=5: the record's
failures (dpkb5, dpkb6, dpob1) were self-demotes that ENTERED with the in-core
grant already the acquirer's EX.  Under the exposure lever H-SDLB
(dbg_selfdemote_late_ms on B only) the release pipeline reads its held mode at
its top, BEFORE the lever's hold, and the acquirer's EX is granted DURING the
hold; so the same failure prints held_mode=3 mode=5 (in-core EX at the decision)
and the lap's grade calls it unexposed.  What decides the failure is the
in-core mode at the decision, the acquire in flight, and whether the release
committed: a self-demote commit under an acquire with mode=5 released the
acquirer's EX (the master hands it off: P64-MASTER-HANDOFF), whatever held mode
it captured.  So here both shapes count: held_mode=5 or mode=5.

Per lap, per node log (kmsg_A.txt, kmsg_B.txt):
  stale_ex   P-SELFDEMOTE-STALE with acq>=1 and held_mode=5 or mode=5 (the
             exposure: a self-demote entered on the acquirer's EX)
  for each, the decision that follows for that inode, the first of
    COMMIT   P-REL-COMMIT-UNDER-ACQ self_demote=1 (mode=5 or held_mode=5)
    ACQABORT P15-REL-ACQ-INFLIGHT (the release kept the grant because an
             acquire of the node is in flight)
    ABORT    P15-REL-ABORT without an ACQ-INFLIGHT line first (another reason)
  with ex/pr/pin as that line prints them; a decision with ex=pr=pin=0 met no
  holder, so only the acquire-in-flight rule could have kept the grant: in the
  control (selfdemote_gen_check=0) a stale self-demote is exempt from that rule
  and commits; in the fix it must ACQABORT.  Those are the DECISIVE entries.
  cua_ex     P-REL-COMMIT-UNDER-ACQ self_demote=1 with mode=5 or held_mode=5
  lowered    P-ACQ-MODE-LOWERED
  pstale_ex  P-STALE-DIR-OP dlm_mode=5 plat=STALE (B only, the symptom)
  quiesce    P-SELFDEMOTE-QUIESCE (the lever dbg_selfdemote_quiesce_ms held a
             stale self-demote for its holders), quiesce_zero those that saw
             zero holders before the bound

Verdict per lap (the arm from the lap's own RESULT line, sdgen=0|1):
  UNEXPOSED     no stale_ex on either node
  control REPRODUCED  a decisive COMMIT and P-ACQ-MODE-LOWERED
  control EXPOSED-NO-FAILURE  stale_ex but no decisive COMMIT (every one met a
                holder or aborted for another reason): counted, not graded
  fix PASS      no cua_ex, no lowered, at least one decisive ACQABORT
  fix EXPOSED-NOT-DECISIVE  no cua_ex, no lowered, but every stale_ex met a
                holder: counted, not graded
  fix FAIL      any cua_ex or lowered
The lap's own BUG/shutdown/read-back grade is reported beside it (its RESULT
line's shutdown=, bad=, missing=, fails=), not re-derived.
"""
import os
import re
import sys

FIELD = re.compile(r'(?:^| )([a-z_]+)=(\S+)')


def fields(line):
    return dict(FIELD.findall(line))


def ex_shaped(f):
    return f.get('held_mode') == '5' or f.get('mode') == '5'


def grade_log(path):
    out = {'stale': 0, 'stale_ex': 0, 'cua_ex': 0, 'lowered': 0, 'decisive_commit': 0,
           'decisive_acqabort': 0, 'holder_or_other': 0, 'pending': 0, 'quiesce': 0,
           'quiesce_zero': 0, 'entries': []}
    if not os.path.exists(path):
        return None
    waiting = {}          # ino -> (stale line fields, time)
    with open(path, errors='replace') as fh:
        for line in fh:
            if 'mxfs: P-' not in line and 'mxfs: P15-' not in line:
                continue
            m = re.search(r'\[\s*(\d+\.\d+)\]', line)
            t = m.group(1) if m else '?'
            if 'P-SELFDEMOTE-STALE ' in line:
                f = fields(line)
                out['stale'] += 1
                if int(f.get('acq', '0')) >= 1 and ex_shaped(f):
                    out['stale_ex'] += 1
                    waiting[f.get('ino')] = (f, t)
                continue
            if 'P-ACQ-MODE-LOWERED ' in line:
                out['lowered'] += 1
                continue
            if 'P-SELFDEMOTE-QUIESCE ' in line:
                out['quiesce'] += 1
                if fields(line).get('zero') == '1':
                    out['quiesce_zero'] += 1
                continue
            if 'P-REL-COMMIT-UNDER-ACQ ' in line:
                f = fields(line)
                if f.get('self_demote') == '1' and ex_shaped(f):
                    out['cua_ex'] += 1
                    w = waiting.pop(f.get('ino'), None)
                    if w is not None:
                        holders = (f.get('ex'), f.get('pr'), f.get('pin'))
                        dec = holders == ('0', '0', '0')
                        out['decisive_commit' if dec else 'holder_or_other'] += 1
                        out['entries'].append('%s ino=%s COMMIT ex/pr/pin=%s/%s/%s%s' % (
                            w[1], f.get('ino'), *holders, ' DECISIVE' if dec else ''))
                continue
            if 'P15-REL-ACQ-INFLIGHT ' in line:
                f = fields(line)
                w = waiting.pop(f.get('ino'), None)
                if w is not None:
                    holders = (f.get('ex'), f.get('pr'), f.get('pin'))
                    dec = holders == ('0', '0', '0')
                    out['decisive_acqabort' if dec else 'holder_or_other'] += 1
                    out['entries'].append('%s ino=%s ACQABORT ex/pr/pin=%s/%s/%s%s' % (
                        w[1], f.get('ino'), *holders, ' DECISIVE' if dec else ''))
                continue
            if 'P15-REL-ABORT ' in line:
                f = fields(line)
                w = waiting.pop(f.get('ino'), None)
                if w is not None:
                    out['holder_or_other'] += 1
                    out['entries'].append('%s ino=%s ABORT ex/pr/pin=%s/%s/%s' % (
                        w[1], f.get('ino'), f.get('ex'), f.get('pr'), f.get('pin')))
    out['pending'] = len(waiting)
    return out


def count(path, pat):
    if not os.path.exists(path):
        return 0
    r = re.compile(pat)
    with open(path, errors='replace') as fh:
        return sum(1 for line in fh if r.search(line))


def lap_result(d):
    # the lap's own RESULT line, from its console next to the queue log
    label = os.path.basename(d).split('_downest_')[-1]
    for c in sorted(os.listdir('/mxfs/evidence')):
        if c.startswith('lapq_') and c.endswith('.console'):
            p = os.path.join('/mxfs/evidence', c)
            try:
                with open(p, errors='replace') as fh:
                    for line in fh:
                        if line.startswith('RESULT:') and ('label=%s ' % label) in line:
                            return line.strip()
            except OSError:
                pass
    return ''


def main():
    args = sys.argv[1:]
    force_arm = None
    kv = False
    if '--arm' in args:
        i = args.index('--arm')
        if i + 1 >= len(args) or args[i + 1] not in ('control', 'fix'):
            sys.stderr.write('--arm takes control or fix\n')
            return 2
        force_arm = args[i + 1]
        del args[i:i + 2]
    if '--kv' in args:
        args.remove('--kv')
        kv = True
    if not args:
        sys.stderr.write(__doc__)
        return 2
    for d in args:
        res = '' if force_arm else lap_result(d)
        if force_arm:
            arm = force_arm
        else:
            m = re.search(r'\bsdgen=(\d)', res)
            arm = {'0': 'control', '1': 'fix'}.get(m.group(1) if m else '', '?')
        tot = {'stale_ex': 0, 'cua_ex': 0, 'lowered': 0, 'decisive_commit': 0,
               'decisive_acqabort': 0, 'holder_or_other': 0, 'pending': 0, 'quiesce': 0,
               'quiesce_zero': 0}
        lines = ['== %s arm=%s' % (d, arm)]
        for node in ('A', 'B'):
            g = grade_log(os.path.join(d, 'kmsg_%s.txt' % node))
            if g is None:
                lines.append('  %s: no kmsg_%s.txt' % (node, node))
                continue
            for k in tot:
                tot[k] += g[k]
            lines.append('  %s: stale=%d stale_ex=%d cua_ex=%d lowered=%d quiesce=%d/%d decisions: commit_decisive=%d acqabort_decisive=%d holder_or_other=%d undecided=%d'
                         % (node, g['stale'], g['stale_ex'], g['cua_ex'], g['lowered'],
                            g['quiesce_zero'], g['quiesce'], g['decisive_commit'],
                            g['decisive_acqabort'], g['holder_or_other'], g['pending']))
            for e in g['entries']:
                lines.append('     ' + e)
        pst = count(os.path.join(d, 'kmsg_B.txt'), r'P-STALE-DIR-OP .* dlm_mode=5 .* plat=STALE ')
        own = ' '.join(x for x in res.split() if x.split('=')[0] in
                       ('shutdown', 'ok', 'bad', 'missing', 'fails', 'sdlate_held', 'sdlate_moved', 'chk_rc'))
        if tot['stale_ex'] == 0:
            v = 'UNEXPOSED'
        elif arm == 'control':
            v = 'REPRODUCED' if (tot['decisive_commit'] >= 1 and tot['lowered'] >= 1) else 'EXPOSED-NO-FAILURE'
        elif arm == 'fix':
            if tot['cua_ex'] or tot['lowered']:
                v = 'FAIL'
            else:
                v = 'PASS' if tot['decisive_acqabort'] >= 1 else 'EXPOSED-NOT-DECISIVE'
        else:
            v = 'NO-ARM'
        if kv:
            print('SDGRADE arm=%s verdict=%s stale_ex=%d decisive_commit=%d decisive_acqabort=%d holder_or_other=%d undecided=%d cua_ex=%d lowered=%d pstale_ex=%d quiesce=%d quiesce_zero=%d end'
                  % (arm, v, tot['stale_ex'], tot['decisive_commit'], tot['decisive_acqabort'],
                     tot['holder_or_other'], tot['pending'], tot['cua_ex'], tot['lowered'], pst,
                     tot['quiesce'], tot['quiesce_zero']))
            continue
        for line in lines:
            print(line)
        print('  VERDICT %s %s (stale_ex=%d cua_ex=%d lowered=%d decisive_commit=%d decisive_acqabort=%d pstale_ex=%d quiesce=%d/%d) lap: %s'
              % (arm, v, tot['stale_ex'], tot['cua_ex'], tot['lowered'], tot['decisive_commit'],
                 tot['decisive_acqabort'], pst, tot['quiesce_zero'], tot['quiesce'], own))
    return 0


if __name__ == '__main__':
    sys.exit(main())
