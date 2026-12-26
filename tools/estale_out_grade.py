#!/usr/bin/env python3
"""estale_out_grade.py -- read lapq_eo1-style laps of tests/noino_reclaim_lap.sh for the -ESTALE
instrument (P-ESTALE-OUT, the estale_out counter) and print raw counts, per lap and node, for the
queue's READ to be graded from.

    tools/estale_out_grade.py [-v] <lap console>...      e.g. /mxfs/evidence/lapq_eo1_7.console

Per lap it reads the console (the NCL_* lines and RESULT) and the lap's evidence directory, named
by the console's evidence= field (kmsg_A.txt, kmsg_B.txt).  Per node it prints:

  CHECK  R (estale_out retry counts summed over the operations), D (estale_out's read count, which
         has no retry), E (NCL_RECORDED soak_names_errors); R + D against E is the instrument's own
         check.
  ESC    the attempt=2 P-ESTALE-OUT lines (escapes), each paired with the same pid's latest
         attempt=1 line before it for the same name -- the refused side first.  The refused side
         is the one the refusal that produced the escape names: the nearest P240-QUAR-NSOP-REFUSE
         (same pid, by inode), P217-RENAME-TGT-PREFLIGHT (same pid, by name) or
         P95-OPEN-POISONED-INCARNATION (by inode) before the escape, back to the pid's previous
         P-ESTALE-OUT line (SITE counts which); without one, of the escape's name and name2 (a
         rename's source and target), the one whose inode the escape line marks incarn_stale,
         then dlm_stale:
           unpaired  no such attempt=1 line
           n0        the first attempt's line names no inode for that name (0: a negative dentry)
           n1        the rest, split into
             same_newincarn  the same inode number as the first attempt's, but the retry's lookup
                       adopted a new incarnation of it between the two lines (P-RECYCLE-POISONED
                       outcome=adopted): P-ESTALE-OUT prints no generation, so this marker is
                       what tells a reused number from the stale inode itself
             same      the escape's inode for that name is the first attempt's, no adoption
             newer_stale  another inode, carrying incarn_stale=1 or dlm_stale=1 on the escape
                       line, with a fresh look at the name between the two lines: a
                       P-DREVAL-REVAL ret=0 of it, or a lookup's P-LKUP-REBIND(-CHANGED) of it
             other     anything else in n1
         and markers counted over all paired escapes, each read between the two lines:
           xincarn   a P-RELOAD-XINCARN-POISON of the escape's inode (a cached dead incarnation
                     poisoned at the retry's reload)
           rebind    a P-LKUP-REBIND-CHANGED of the name whose now_ino is the escape's inode
           lookup    any P-LKUP-REBIND or P-LKUP-REBIND-CHANGED of the name (a lookup re-read it)
           refused   a P-RECYCLE-POISONED outcome=refused of the escape's inode
           kept      a P-RECYCLE-POISONED outcome=kept of the escape's inode (the retry's lookup
                     reused this node's dead cached copy without the platter re-read)
           adopted   a P-RECYCLE-POISONED outcome=adopted of the escape's inode
           gone      a P217-RENAME-TGT-PREFLIGHT of the name (same pid) whose lookup under the held
                     locks failed or found another inode than the VFS's target: the name changed
                     after the retry's lookup (H-RUE3's step)
           noreval   the escape line's reval_age_ms is -1 or absent (no LOOKUP_REVAL walk stamped)
         ESCBY splits the kept and xincarn markers by n1 class.
  INTEG  P-RECYCLE-POISONED outcome=kept, P55C-FREE-FOREIGN, P-DIALLOC-DISKLIVE, P3-SKIP-DBLFREE
         line counts in the node's kernel log.
  LINES  the P-ESTALE-OUT line total (the module prints the first 4000 per load: CAPPED when it
         reached that, and escapes past the cap are not in the pairing).

and per lap the harness RESULT, NCL_CHK rc and NCL_KMSG shutdown/fault fields.  -v adds one
tab-separated line per escape.  It decides nothing: the READ's clauses are applied by whoever
grades, from these counts.
"""

import os
import re
import sys

FIELD = re.compile(r'(\w+)=(\S*)')
PRINT_CAP = 4000

WANT = ('P-ESTALE-OUT', 'P-DREVAL-REVAL', 'P-LKUP-REBIND', 'P-RELOAD-XINCARN-POISON',
        'P-RECYCLE-POISONED', 'P55C-FREE-FOREIGN', 'P-DIALLOC-DISKLIVE', 'P3-SKIP-DBLFREE',
        'P240-QUAR-NSOP-REFUSE', 'P217-RENAME-TGT-PREFLIGHT', 'P95-OPEN-POISONED-INCARNATION')
REFUSALS = ('P240-QUAR-NSOP-REFUSE', 'P217-RENAME-TGT-PREFLIGHT', 'P95-OPEN-POISONED-INCARNATION')


def fields(text):
    """the key=value words of a probe line, first occurrence of each key"""
    out = {}
    for k, v in FIELD.findall(text):
        if k not in out:
            if len(v) >= 2 and v[0] == '"' and v[-1] == '"':
                v = v[1:-1]
            out[k] = v
    return out


def probe_name(text):
    """the probe tag after 'mxfs: ', or None"""
    i = text.find('mxfs: ')
    if i < 0:
        return None
    rest = text[i + 6:]
    return rest.split(' ', 1)[0]


def read_kmsg(path):
    """[(line number, probe, fields)] for the probes this grader reads"""
    events = []
    try:
        fh = open(path, 'r', errors='replace')
    except OSError as exc:
        print('WARN cannot read %s: %s' % (path, exc))
        return events
    with fh:
        for num, line in enumerate(fh, 1):
            if 'mxfs: P' not in line:
                continue
            if not any(w in line for w in WANT):
                continue
            tag = probe_name(line)
            if tag is None:
                continue
            events.append((num, tag, fields(line[line.find('mxfs: ') + 6:])))
    return events


def console_info(path):
    """the console's NCL lines this grader needs"""
    info = {'evidence': None, 'config': None, 'result': '', 'chk': '', 'kmsg': {},
            'estale_out': {}, 'names_errors': {}, 'srcversion': {}}
    with open(path, 'r', errors='replace') as fh:
        for line in fh:
            line = line.rstrip('\n')
            if line.startswith('NCL_LAP_START'):
                f = fields(line)
                info['evidence'] = f.get('evidence')
                info['config'] = f.get('config')
            elif line.startswith('RESULT'):
                info['result'] = line
                f = fields(line)
                if f.get('evidence') and not info['evidence']:
                    info['evidence'] = f['evidence']
            elif line.startswith('NCL_CHK'):
                info['chk'] = line
            elif line.startswith('NCL_KMSG '):
                node = line.split()[1].rstrip(':')
                info['kmsg'][node] = fields(line)
            elif line.startswith('NCL_COUNTERS'):
                # 'NCL_COUNTERS A: NCL_CTR x=... NCL_CTR estale_out=lookup=0/0 ... reval_marks=N NCL_CTR ...'
                for part in re.split(r'\s(?=[AB]: )', line[len('NCL_COUNTERS '):]):
                    node = part[:1]
                    m = re.search(r'NCL_CTR estale_out=(.*?)(?= NCL_CTR |$)', part)
                    if m:
                        info['estale_out'][node] = m.group(1).strip()
            elif line.startswith('NCL_RECORDED A soak_names_errors') or \
                    line.startswith('NCL_RECORDED B soak_names_errors'):
                node = line.split()[1]
                info['names_errors'][node] = int(fields(line).get('soak_names_errors', '-1'))
            elif line.startswith('NCL_DEVICES'):
                for node, sv in re.findall(r'([AB]): NCL_DEV=\S+ srcversion=(\S+)', line):
                    info['srcversion'][node] = sv
    return info


def counter_rd(text):
    """R and D from an estale_out value 'lookup=0/0 ... open=501/81 read=0/0 reval_marks=N'"""
    r = d = 0
    ops = {}
    for op, first, retry in re.findall(r'(\w+)=(\d+)/(\d+)', text or ''):
        ops[op] = (int(first), int(retry))
        if op == 'read':
            d += int(first)
        else:
            r += int(retry)
    return r, d, ops


def name_side(f, key):
    """(ino, incarn_stale, dlm_stale) the line holds for name key, or None"""
    if f.get('name') == key:
        return (f.get('ino', '0'), f.get('incarn_stale', '0'), f.get('dlm_stale', '0'))
    if f.get('name2') == key:
        return (f.get('ino2', '0'), f.get('incarn_stale2', '0'), f.get('dlm_stale2', '0'))
    return None


def grade_node(events, verbose, lap, node):
    out = {'esc': 0, 'unpaired': 0, 'n0': 0, 'n1': 0, 'same': 0, 'same_newincarn': 0,
           'newer_stale': 0, 'other': 0,
           'xincarn': 0, 'rebind': 0, 'refused': 0, 'keptw': 0, 'lookup': 0, 'noreval': 0,
           'adopted': 0, 'gone': 0, 'lines': 0,
           'site_P240': 0, 'site_P217': 0, 'site_P95': 0, 'site_none': 0,
           'kept': 0, 'p55c': 0, 'disklive': 0, 'dblfree': 0}
    for cls in ('same', 'same_newincarn', 'newer_stale', 'other'):
        out[cls + '_kept'] = 0
        out[cls + '_xincarn'] = 0
    estale = []
    for idx, (num, tag, f) in enumerate(events):
        if tag == 'P-ESTALE-OUT':
            out['lines'] += 1
            estale.append(idx)
        elif tag == 'P-RECYCLE-POISONED' and f.get('outcome') == 'kept':
            out['kept'] += 1
        elif tag == 'P55C-FREE-FOREIGN':
            out['p55c'] += 1
        elif tag == 'P-DIALLOC-DISKLIVE':
            out['disklive'] += 1
        elif tag == 'P3-SKIP-DBLFREE':
            out['dblfree'] += 1

    for pos, idx in enumerate(estale):
        num, tag, f = events[idx]
        if f.get('attempt') != '2':
            continue
        out['esc'] += 1
        if f.get('reval_age_ms', '-1') in ('-1', ''):
            out['noreval'] += 1
        pid = f.get('pid')
        first = None
        key = None
        cands = [c for c in (f.get('name'), f.get('name2')) if c]
        if len(cands) == 2 and cands[0] == cands[1]:
            cands = cands[:1]
        # the refusal that produced the escape: the nearest P240 (by pid), P217 (by pid)
        # or P95 (by one of the escape's inodes) before it, back to the pid's previous
        # P-ESTALE-OUT line; it names the refused side (a rename names two)
        site = 'none'
        named = None
        inos = {f.get('ino'), f.get('ino2')} - {None, '0', ''}
        for back in range(idx - 1, -1, -1):
            bnum, btag, bf = events[back]
            if btag == 'P-ESTALE-OUT' and bf.get('pid') == pid:
                break
            if btag == 'P240-QUAR-NSOP-REFUSE' and bf.get('pid') == pid:
                site = 'P240'
                named = [c for c in cands if name_side(f, c)[0] == bf.get('ino')]
                break
            if btag == 'P217-RENAME-TGT-PREFLIGHT' and bf.get('pid') == pid:
                site = 'P217'
                named = [c for c in cands if c == bf.get('name')]
                break
            if btag == 'P95-OPEN-POISONED-INCARNATION' and bf.get('ino') in inos:
                site = 'P95'
                named = [c for c in cands if name_side(f, c)[0] == bf.get('ino')]
                break
        out['site_' + site] += 1

        # without a refusal naming a side, the name whose inode the escape line marks
        # stale (incarn_stale, then dlm_stale) goes first
        def stale_rank(cand):
            side = name_side(f, cand)
            return (side[1] != '1', side[2] != '1')

        cands.sort(key=stale_rank)
        if named:
            cands = named[:1] + [c for c in cands if c != named[0]]
        for cand in cands:
            for back in range(pos - 1, -1, -1):
                bnum, btag, bf = events[estale[back]]
                if bf.get('pid') == pid and bf.get('attempt') == '1' and \
                        name_side(bf, cand) is not None:
                    first = estale[back]
                    key = cand
                    break
            if first is not None:
                break
        if first is None:
            out['unpaired'] += 1
            if verbose:
                print('ESCAPE\t%s\t%s\tline=%d\top=%s\tname=%s\tino=%s\tclass=unpaired' %
                      (lap, node, num, f.get('op'), f.get('name'), f.get('ino')))
            continue
        fnum = events[first][0]
        fino, fis, fds = name_side(events[first][2], key)
        eino, eis, eds = name_side(f, key)
        reval = xinc = rebind = refused = kept = lookup = adopted = gone = False
        for wnum, wtag, wf in events[first + 1:idx]:
            if wtag == 'P-RECYCLE-POISONED' and wf.get('ino') == eino and \
                    wf.get('outcome') == 'adopted':
                adopted = True
            elif wtag == 'P217-RENAME-TGT-PREFLIGHT' and wf.get('name') == key and \
                    wf.get('pid') == pid and \
                    (wf.get('lookup_rc') != '0' or wf.get('cur_ino') != wf.get('vfs_tgt')):
                gone = True
            if wtag == 'P-DREVAL-REVAL' and wf.get('name') == key and wf.get('ret') == '0':
                reval = True
            elif wtag in ('P-LKUP-REBIND', 'P-LKUP-REBIND-CHANGED') and wf.get('name') == key:
                lookup = True
                if wtag == 'P-LKUP-REBIND-CHANGED' and wf.get('now_ino') == eino:
                    rebind = True
            elif wtag == 'P-RELOAD-XINCARN-POISON' and wf.get('ino') == eino:
                xinc = True
            elif wtag == 'P-RECYCLE-POISONED' and wf.get('ino') == eino and \
                    wf.get('outcome') == 'refused':
                refused = True
            elif wtag == 'P-RECYCLE-POISONED' and wf.get('ino') == eino and \
                    wf.get('outcome') == 'kept':
                kept = True
        out['xincarn'] += xinc
        out['rebind'] += rebind
        out['refused'] += refused
        out['keptw'] += kept
        out['lookup'] += lookup
        out['adopted'] += adopted
        out['gone'] += gone
        if fino in ('0', ''):
            cls = 'n0'
            out['n0'] += 1
        else:
            out['n1'] += 1
            if eino == fino and adopted:
                cls = 'same_newincarn'
            elif eino == fino:
                cls = 'same'
            elif (eis == '1' or eds == '1') and (reval or lookup):
                cls = 'newer_stale'
            else:
                cls = 'other'
            out[cls] += 1
            out[cls + '_kept'] += kept
            out[cls + '_xincarn'] += xinc
        if verbose:
            print('ESCAPE\t%s\t%s\tline=%d\tfirst_line=%d\top=%s\tname=%s\tfirst_ino=%s\tino=%s'
                  '\tincarn_stale=%s\tdlm_stale=%s\treval_age_ms=%s\treval=%d\txincarn=%d'
                  '\trebind=%d\tlookup=%d\trefused=%d\tkept=%d\tadopted=%d\tgone=%d'
                  '\tsite=%s\tclass=%s' %
                  (lap, node, num, fnum, f.get('op'), key, fino, eino, eis, eds,
                   f.get('reval_age_ms'), reval, xinc, rebind, lookup, refused, kept,
                   adopted, gone, site, cls))
    return out


def main(argv):
    verbose = False
    args = []
    for a in argv[1:]:
        if a == '-v':
            verbose = True
        else:
            args.append(a)
    if not args:
        print(__doc__.strip().split('\n\n')[1])
        return 2
    for console in args:
        info = console_info(console)
        lap = os.path.basename(console)
        print('LAP %s config=%s evidence=%s srcversion=%s' %
              (lap, info['config'], info['evidence'],
               ','.join('%s:%s' % kv for kv in sorted(info['srcversion'].items()))))
        print('  %s' % (info['result'][:220] if info['result'] else 'RESULT none'))
        chk = re.search(r'rc=(\d+)', info['chk'])
        print('  NCL_CHK rc=%s' % (chk.group(1) if chk else 'none'))
        for node in ('A', 'B'):
            k = info['kmsg'].get(node, {})
            print('  KMSG %s shutdown=%s fault=%s corrupt2=%s corrupt3=%s cls2=%s' %
                  (node, k.get('shutdown'), k.get('fault'), k.get('corrupt2'), k.get('corrupt3'),
                   k.get('cls2')))
        if not info['evidence']:
            print('  WARN no evidence directory named in the console')
            continue
        for node in ('A', 'B'):
            r, d, ops = counter_rd(info['estale_out'].get(node))
            e = info['names_errors'].get(node, -1)
            events = read_kmsg(os.path.join(info['evidence'], 'kmsg_%s.txt' % node))
            g = grade_node(events, verbose, lap, node)
            print('  CHECK %s R=%d D=%d E=%d R+D-E=%d estale_out=[%s]' %
                  (node, r, d, e, r + d - e, info['estale_out'].get(node, 'absent')))
            print('  ESC %s esc=%d unpaired=%d n0=%d n1=%d same=%d same_newincarn=%d '
                  'newer_stale=%d other=%d xincarn=%d rebind=%d lookup=%d adopted=%d gone=%d '
                  'refused=%d kept=%d noreval=%d' %
                  (node, g['esc'], g['unpaired'], g['n0'], g['n1'], g['same'],
                   g['same_newincarn'], g['newer_stale'], g['other'], g['xincarn'],
                   g['rebind'], g['lookup'], g['adopted'], g['gone'], g['refused'],
                   g['keptw'], g['noreval']))
            print('  ESCBY %s same(kept=%d xincarn=%d) same_newincarn(kept=%d xincarn=%d) '
                  'newer_stale(kept=%d xincarn=%d) other(kept=%d xincarn=%d)' %
                  (node, g['same_kept'], g['same_xincarn'], g['same_newincarn_kept'],
                   g['same_newincarn_xincarn'], g['newer_stale_kept'],
                   g['newer_stale_xincarn'], g['other_kept'], g['other_xincarn']))
            print('  SITE %s P240=%d P217=%d P95=%d none=%d' %
                  (node, g['site_P240'], g['site_P217'], g['site_P95'], g['site_none']))
            print('  INTEG %s kept=%d p55c=%d disklive=%d dblfree=%d' %
                  (node, g['kept'], g['p55c'], g['disklive'], g['dblfree']))
            print('  LINES %s p_estale_out=%d%s' %
                  (node, g['lines'], ' CAPPED' if g['lines'] >= PRINT_CAP else ''))
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
