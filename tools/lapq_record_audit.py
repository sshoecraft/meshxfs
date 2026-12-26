#!/usr/bin/env python3
"""lapq_record_audit.py -- finished lap queues whose grade never reached the record they were run for.

    tools/lapq_record_audit.py [--days N] [--all]

For every /mxfs/evidence/lapq_<label>.queue changed in the last N days (default 30), whose subject line (the
header's first line, '# <label>: D-...') names a defect id still in the queue (ccproject_defects.py --json) and
whose log reached QUEUE DONE, print the queue when no field of that record mentions it ('lapq_<label>', or the
bare label as a word).  Ids the rest of the header names are context, not the queue's subject.  A record that never names a
queue run for it is missing a measurement the rig already paid for: session 36 found lapq_mut1, lapq_cah1 and
lapq_dsil10 that way, and session 37 found lapq_nxm1, the deciding native-XFS comparison for
D-2TCP-NOINO-SOAK-OPS-STALL-OVER-30S-WITH-LOCK-TIMEOUTS-ON-THE-SHARED-DIR.

--all also lists queues whose log never reached QUEUE DONE (died, killed, or still running).

The evidence tree is on the rig's busy disk: this reads one directory listing, each candidate queue's first 8 KiB
and its log's last 8 KiB, never a recursive walk.  Run it while no quiet-host lap is measuring.
"""
import json
import os
import re
import subprocess
import sys
import time

EV = '/mxfs/evidence'
QRE = re.compile(r'^lapq_(.+)\.queue$')
IDRE = re.compile(r'\bD-[A-Z0-9][A-Z0-9-]*[A-Z0-9]\b')


def records():
    out = subprocess.run(['ccproject_defects.py', '--json'], capture_output=True, text=True, timeout=120)
    if out.returncode != 0:
        sys.exit('ccproject_defects.py --json failed: %s' % out.stderr.strip()[:300])
    return {r['id']: json.dumps(r) for r in json.loads(out.stdout)['defects']}


def head(path, n=8192):
    try:
        with open(path, 'rb') as f:
            return f.read(n).decode('utf-8', 'replace')
    except OSError:
        return ''


def tail(path, n=8192):
    try:
        with open(path, 'rb') as f:
            f.seek(0, os.SEEK_END)
            size = f.tell()
            f.seek(max(0, size - n))
            return f.read().decode('utf-8', 'replace')
    except OSError:
        return None


def subject_line(header, label):
    """The header's subject: its first line, '# <label>: D-..., ...' by every queue's convention.  The rest of a
    header names other records as context ('is D-...'s class and is not graded here', 'the shape of D-...'s laps'),
    and counting those listed rnk1-rnk4 as missing from the soak record they only borrowed a shape from."""
    for line in header.splitlines():
        if line.strip():
            return line if line.startswith('#') else ''
    return ''


def named_ids(header, ids):
    found = set()
    for tok in IDRE.findall(header):
        if tok in ids:
            found.add(tok)
            continue
        # a header that cut the id short: accept a prefix that names exactly one open record
        cand = [i for i in ids if i.startswith(tok)]
        if len(cand) == 1 and len(tok) >= 16:
            found.add(cand[0])
    return found


def mentioned(label, text):
    return ('lapq_' + label) in text or re.search(r'(?<![\w-])%s(?![\w-])' % re.escape(label), text) is not None


def main():
    days = 30
    show_all = '--all' in sys.argv
    if '--days' in sys.argv:
        days = int(sys.argv[sys.argv.index('--days') + 1])
    recs = records()
    ids = set(recs)
    cutoff = time.time() - days * 86400
    rows = []
    for name in os.listdir(EV):
        m = QRE.match(name)
        if not m:
            continue
        path = os.path.join(EV, name)
        try:
            mt = os.stat(path).st_mtime
        except OSError:
            continue
        if mt < cutoff:
            continue
        label = m.group(1)
        hit = named_ids(subject_line(head(path), label), ids)
        if not hit:
            continue
        log = tail(os.path.join(EV, 'lapq_%s.log' % label))
        done = log is not None and 'QUEUE DONE' in log
        if not done and not show_all:
            continue
        missing = sorted(i for i in hit if not mentioned(label, recs[i]))
        if missing:
            rows.append((mt, label, done, missing))
    rows.sort(reverse=True)
    for mt, label, done, missing in rows:
        print('%s lapq_%s %s' % (time.strftime('%Y-%m-%d', time.gmtime(mt)), label,
                                 'DONE' if done else 'NOT-DONE'))
        for i in missing:
            print('    not on %s' % i)
    print('%d queue(s) whose open record does not name them (last %d days%s)' % (
        len(rows), days, ', including unfinished' if show_all else ''))
    return 1 if rows else 0


if __name__ == '__main__':
    sys.exit(main())
