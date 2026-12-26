#!/usr/bin/env python3
"""recycle_poison_grade.py -- read one tests/noino_reclaim_lap.sh evidence directory
for D-2TCP-SOAK-FREED-INODES-LIVE-CORE-AFTER-CLEAN-UNMOUNT-ON-HONOR-0-DEFAULT, by the
READ of /mxfs/evidence/lapq_prr1.queue (and lapq_prr2.queue).

Usage: tools/recycle_poison_grade.py <evidence dir> [<evidence dir> ...]

Per node it prints the switch and its three counters (ctr_<node>.txt), the
P-RECYCLE-POISONED lines by outcome, the free-over-live markers (P55C-FREE-FOREIGN
on the freeing node, P-DIALLOC-DISKLIVE on the allocating one) and P3-SKIP-DBLFREE.
Then, for every free-over-live inode, the chain H-LC1 predicts on the node that
freed it, in log order:

    P-INACT-POISONED-SKIP ino=I gen=D          (the poisoned shell evicted)
    P-RECYCLE-POISONED ino=I gen_in=D outcome=kept read=0   (recycled, no re-read)
    P3-EFREE-Q ino=I gen=D agbno=N             (the dead life's block freed)
    P55C-FREE-FOREIGN ino=I gen=D+1            (the free refused at the live home)

D is the dead generation: P55C's gen less one (xfs_inode_uninit bumps it once).
Each dead-map free's block N is matched against the other node's
P3-SKIP-DBLFREE bno=N lines.  Last, the cold audit's rc and its
'inobt-FREE ... LIVE core' errors from chk.txt.

It prints what it read and a per-lap line:
  GRADE control: H-LC1 SUPPORTED / FALSIFIED / VACUOUS (no free-over-live inode)
  GRADE fix:     PASS / FAIL with the conditions that failed
The arm is the lap's recycle_poisoned_reread as both nodes read it back.  The
grade is the READ's rule applied mechanically; a session still reads every
refused line and every failing chain before it writes the grade anywhere.
"""
import os
import re
import sys

LINE = re.compile(r'^(\d+),(\d+),(\d+),[^;]*;(.*)$')
KV = re.compile(r'(\w+)=(\S+)')
U32 = 1 << 32


def kmsg(path):
    """[(index, message text, {key: value})] for the mxfs lines of one log"""
    out = []
    try:
        with open(path, 'rb') as f:
            for i, raw in enumerate(f):
                s = raw.decode('utf-8', 'replace').rstrip('\n')
                m = LINE.match(s)
                text = m.group(4) if m else s
                if 'mxfs:' not in text:
                    continue
                body = text.split('mxfs:', 1)[1].strip()
                kv = dict(KV.findall(body.split(' -- ', 1)[0]))
                out.append((i, body, kv))
    except OSError:
        pass
    return out


def counters(path):
    c = {}
    try:
        with open(path, errors='replace') as f:
            for s in f:
                m = re.match(r'^NCL_CTR (\w+)=(\S+)', s)
                if m:
                    c[m.group(1)] = m.group(2)
    except OSError:
        pass
    return c


def tag(body):
    return body.split(' ', 1)[0]


def grade(ev):
    print(f'=== {ev}')
    nodes = ('A', 'B')
    logs = {n: kmsg(os.path.join(ev, f'kmsg_{n}.txt')) for n in nodes}
    ctrs = {n: counters(os.path.join(ev, f'ctr_{n}.txt')) for n in nodes}
    arms = set()
    deadfrees = {n: [] for n in nodes}       # (ino, deadgen, agbno, chain ok, why)
    skips = {n: [] for n in nodes}
    fol = {n: 0 for n in nodes}
    disklive = {n: 0 for n in nodes}
    outcomes = {n: {} for n in nodes}
    refused_lines = []
    for n in nodes:
        c = ctrs[n]
        arms.add(c.get('recycle_poisoned_reread', 'absent'))
        L = logs[n]
        for i, body, kv in L:
            t = tag(body)
            if t == 'P-RECYCLE-POISONED':
                o = kv.get('outcome', '?')
                outcomes[n][o] = outcomes[n].get(o, 0) + 1
                if o == 'refused':
                    refused_lines.append((n, body[:300]))
            elif t == 'P3-SKIP-DBLFREE':
                skips[n].append(kv.get('bno'))
            elif t == 'P-DIALLOC-DISKLIVE':
                disklive[n] += 1
        print(f'node {n}: reread={c.get("recycle_poisoned_reread", "absent")} '
              f'kept={c.get("recycle_poisoned_kept", "absent")} '
              f'adopted={c.get("recycle_poisoned_adopted", "absent")} '
              f'refused={c.get("recycle_poisoned_refused", "absent")} '
              f'lines={outcomes[n]} skip_dblfree={len(skips[n])} {skips[n]} '
              f'diallocs_disklive={disklive[n]}')
        # every free-over-live inode this node freed
        for idx, (i, body, kv) in enumerate(L):
            if tag(body) != 'P55C-FREE-FOREIGN':
                continue
            fol[n] += 1
            ino = kv.get('ino')
            try:
                dead = (int(kv.get('gen', '0')) - 1) % U32
            except ValueError:
                dead = -1
            # walk back from the P55C for the chain: the newest of each line before it.
            # P3-EFREE-Q is printed only for an extent in AG 0 (xfs/libxfs/xfs_bmap.c, the
            # probe's own condition), so an inode whose blocks lie in another AG has none:
            # the free is then anchored on the P55C line itself (anchor=P55C), which names
            # the dead generation plus one.
            efree = rec = skip = None
            for j in range(idx - 1, -1, -1):
                jb, jkv = L[j][1], L[j][2]
                jt = tag(jb)
                if jkv.get('ino') != ino:
                    continue
                if jt == 'P3-EFREE-Q' and efree is None and jkv.get('gen') == str(dead):
                    efree = (L[j][0], jkv.get('agbno'))
                elif jt == 'P-RECYCLE-POISONED' and rec is None \
                        and jkv.get('gen_in') == str(dead):
                    rec = (L[j][0], jkv.get('outcome'), jkv.get('read'), jkv.get('stale_in'))
                elif jt == 'P-INACT-POISONED-SKIP' and skip is None \
                        and jkv.get('gen') == str(dead):
                    skip = L[j][0]
                    break
            anchor = efree[0] if efree is not None else i
            ok = (rec is not None and skip is not None
                  and rec[1] == 'kept' and rec[2] == '0' and skip < rec[0] < anchor)
            why = (f'skip@{skip} recycle@{rec[0] if rec else None} '
                   f'outcome={rec[1] if rec else None} read={rec[2] if rec else None} '
                   f'stale_in={rec[3] if rec else None} '
                   f'{"efree@" + str(efree[0]) if efree else "anchor=P55C@" + str(i) + " (no AG-0 P3-EFREE-Q)"}')
            deadfrees[n].append((ino, dead, efree[1] if efree else None, ok, why))
            print(f'  free-over-live ino={ino} deadgen={dead} disk_gen={kv.get("disk_gen")} '
                  f'agbno={efree[1] if efree else None} H-LC1-chain={"yes" if ok else "NO"} ({why})')
    # dead-map frees against the other node's skips
    for n in nodes:
        other = 'B' if n == 'A' else 'A'
        blocks = [d[2] for d in deadfrees[n] if d[2] is not None]
        if blocks:
            matched = [b for b in blocks if b in skips[other]]
            print(f'  node {n} dead-map blocks {blocks}: matched by node {other} P3-SKIP-DBLFREE {matched}')
    # the cold audit
    chk_rc, chk_live = 'none', []
    try:
        with open(os.path.join(ev, 'chk.txt'), errors='replace') as f:
            for s in f:
                m = re.match(r'^NCL_CHK_RC=(\d+)', s)
                if m:
                    chk_rc = m.group(1)
                if 'inobt-FREE' in s and 'LIVE core' in s:
                    m2 = re.search(r'\(ino (\d+)\)', s)
                    chk_live.append(m2.group(1) if m2 else '?')
    except OSError:
        pass
    print(f'  chk_rc={chk_rc} chk_live_core={chk_live}')
    for n, line in refused_lines[:20]:
        print(f'  REFUSED {n}: {line}')
    total_fol = fol['A'] + fol['B']
    total_skip = len(skips['A']) + len(skips['B'])
    arm = arms.pop() if len(arms) == 1 else 'mixed'
    if arm == '0':
        chains = [d for n in nodes for d in deadfrees[n]]
        audited = set(chk_live)
        freed = {d[0] for d in chains}
        if not chains and not chk_live:
            print('GRADE control: VACUOUS (no free-over-live inode)')
        elif all(d[3] for d in chains) and audited <= freed:
            print(f'GRADE control: H-LC1 SUPPORTED ({len(chains)} of {len(chains)} chains, '
                  f'audit inodes {sorted(audited)} all freed by such a chain)')
        else:
            bad = [d[0] for d in chains if not d[3]] + sorted(audited - freed)
            print(f'GRADE control: H-LC1 FALSIFIED by {bad}')
    elif arm == '1':
        fails = []
        for n in nodes:
            if ctrs[n].get('recycle_poisoned_kept') != '0':
                fails.append(f'{n} kept={ctrs[n].get("recycle_poisoned_kept")}')
        if total_fol:
            fails.append(f'P55C-FREE-FOREIGN={total_fol}')
        if disklive['A'] + disklive['B']:
            fails.append(f'P-DIALLOC-DISKLIVE={disklive["A"] + disklive["B"]}')
        if total_skip:
            fails.append(f'P3-SKIP-DBLFREE={total_skip}')
        if chk_rc != '0':
            fails.append(f'chk_rc={chk_rc}')
        ran = sum(int(ctrs[n].get('recycle_poisoned_adopted', '0') or 0) +
                  int(ctrs[n].get('recycle_poisoned_refused', '0') or 0) for n in nodes
                  if ctrs[n].get('recycle_poisoned_adopted', 'x').isdigit())
        print(f'GRADE fix: {"PASS" if not fails else "FAIL " + ", ".join(fails)} '
              f'(adopted+refused={ran}; the INTEGRITY clause and every refused line read by hand)')
    else:
        print(f'GRADE none: recycle_poisoned_reread read back as {arm} (not one value on both nodes)')


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        return 2
    for ev in sys.argv[1:]:
        grade(ev.rstrip('/'))
    return 0


if __name__ == '__main__':
    sys.exit(main())
