#!/usr/bin/env python3
"""
tools/iunl_bucket_replay.py -- rebuild one node's AGI unlinked lists from its
own kernel log and name the first operation after which a bucket is not a list.

WHY IT EXISTS.  D-SOLE-SURVIVOR-REAP-FOLLOWS-A-STALE-UNLINKED-POINTER-IFREE-
EINVAL-SHUTS-DOWN: a sole survivor's reaper followed a stale next pointer that
turned out to be the visible end of a corrupted bucket (a cycle 324->333->133->
324 in the committed list).  Every insert prints P82-ADD (with next=, the
in-core successor after the insert) and every remove prints P82-REM (head=,
next=, at_head=), so when the module ran with p82add_cap raised the log holds
every edit this node made to its own bucket, and the list can be replayed.

WHAT IT CHECKS, per (agno, bucket), from the first moment the bucket is known
empty (a remove at the head that left next=NULLAGINO) onward, so the model is
complete from then on (a bucket edited by another node is not complete; pass
--after to start where the node was alone, e.g. --after P-SOLE-SURVIVOR):

  ADD-NEXT-MISMATCH   an insert whose in-core next after the insert is not the
                      head the model holds (an insert into an EMPTY bucket that
                      kept a non-NULL next is the fossil case: FOSSIL-KEPT)
  REM-NEXT-MISMATCH   a remove whose in-core next (next=) is not the successor
                      this node's own edits gave the inode: a value imported
                      into core by an iget or reload from a platter image
  REM-HEAD-MISMATCH   a remove at the head whose head= is not the model's head
  REM-PRED-COUNT      a mid-list remove whose agino has no predecessor, or more
                      than one, in the model
  CYCLE               the model, walked from the head, revisits a node
  TWO-PREDECESSORS    after an op, some node is the successor of two members

Only ops with rc=0 change the model.  Output: one line per finding with the
kernel-log line number, then a per-bucket summary.  Exit 0 if no finding,
1 if any, 2 if the input carried no P82-ADD/P82-REM line at all (nothing was
measured -- not a clean result).

Usage: tools/iunl_bucket_replay.py [--after PATTERN] [--bucket N] [--agno N]
                                   [--max-findings N] KMSG_FILE
"""
import argparse
import re
import sys

NULL = 0xffffffff

ADD_RE = re.compile(r'P82-ADD ino=(\d+) agno=(\d+) agino=0x([0-9a-f]+) '
                    r'bucket=(-?\d+) vfs_nlink=\d+ next=0x([0-9a-f]+) rc=(-?\d+)')
REM_RE = re.compile(r'P82-REM ino=(\d+) agno=(\d+) agino=0x([0-9a-f]+) '
                    r'bucket=(-?\d+) head=0x([0-9a-f]+) next=0x([0-9a-f]+) '
                    r'at_head=(\d) rc=(-?\d+)')


class Bucket:
    def __init__(self):
        self.known = False      # model complete from here on
        self.head = None
        self.nxt = {}           # agino -> next agino (members only)
        self.ops = 0
        self.findings = 0
        self.first = None


def walk_problems(b, hop_limit):
    """Walk the model from its head; return a list of problem strings."""
    probs = []
    seen = set()
    cur = b.head
    hops = 0
    while cur is not None and cur != NULL:
        if cur in seen:
            probs.append('CYCLE at 0x%x after %d hops' % (cur, hops))
            break
        seen.add(cur)
        if cur not in b.nxt:
            # the head or a successor names an agino the model never saw
            # inserted while known: the list leaves the model
            probs.append('DANGLING 0x%x (not a member the model holds)' % cur)
            break
        cur = b.nxt[cur]
        hops += 1
        if hops > hop_limit:
            probs.append('TOO-LONG > %d hops' % hop_limit)
            break
    succ = {}
    for a, n in b.nxt.items():
        if n == NULL:
            continue
        succ.setdefault(n, []).append(a)
    for n, preds in succ.items():
        if len(preds) > 1:
            probs.append('TWO-PREDECESSORS 0x%x <- %s' %
                         (n, ','.join('0x%x' % p for p in sorted(preds))))
    return probs


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('kmsg')
    ap.add_argument('--after', default=None,
                    help='start replaying after the first line matching this')
    ap.add_argument('--bucket', type=int, default=None)
    ap.add_argument('--agno', type=int, default=None)
    ap.add_argument('--max-findings', type=int, default=200)
    ap.add_argument('--hop-limit', type=int, default=100000)
    a = ap.parse_args()

    buckets = {}
    started = a.after is None
    nops = 0
    findings = 0
    printed = 0

    def report(lineno, key, what, line):
        nonlocal findings, printed
        b = buckets[key]
        findings += 1
        b.findings += 1
        if b.first is None:
            b.first = lineno
        if printed < a.max_findings:
            printed += 1
            print('FINDING line=%d agno=%d bucket=%d %s :: %s' %
                  (lineno, key[0], key[1], what, line.strip()[:220]))

    with open(a.kmsg, 'r', errors='replace') as f:
        for lineno, line in enumerate(f, 1):
            if not started:
                if a.after in line:
                    started = True
                continue
            m = ADD_RE.search(line)
            r = None if m else REM_RE.search(line)
            if not m and not r:
                continue
            if m:
                ino, agno, agino, bucket, nxt, rc = (int(m.group(1)),
                    int(m.group(2)), int(m.group(3), 16), int(m.group(4)),
                    int(m.group(5), 16), int(m.group(6)))
            else:
                ino, agno, agino, bucket, head, nxt, at_head, rc = (
                    int(r.group(1)), int(r.group(2)), int(r.group(3), 16),
                    int(r.group(4)), int(r.group(5), 16), int(r.group(6), 16),
                    int(r.group(7)), int(r.group(8)))
            if a.bucket is not None and bucket != a.bucket:
                continue
            if a.agno is not None and agno != a.agno:
                continue
            nops += 1
            key = (agno, bucket)
            b = buckets.setdefault(key, Bucket())
            b.ops += 1
            if rc != 0:
                continue
            if m:
                if b.known:
                    if b.head == NULL and nxt != NULL:
                        report(lineno, key,
                               'FOSSIL-KEPT insert 0x%x into an EMPTY bucket kept next=0x%x' %
                               (agino, nxt), line)
                    elif nxt != b.head:
                        report(lineno, key,
                               'ADD-NEXT-MISMATCH insert 0x%x next=0x%x model_head=0x%x' %
                               (agino, nxt, b.head), line)
                    if agino in b.nxt:
                        report(lineno, key,
                               'ADD-OF-MEMBER 0x%x was already a member' % agino, line)
                    b.nxt[agino] = nxt
                    b.head = agino
                    for p in walk_problems(b, a.hop_limit):
                        report(lineno, key, p, line)
                        break
                continue
            # remove: next= is the removed inode's in-core successor, which
            # this node's own edits set; a different value was imported into
            # core by something else (an iget or reload from a platter image)
            if b.known and agino in b.nxt and b.nxt[agino] != nxt:
                report(lineno, key,
                       'REM-NEXT-MISMATCH remove 0x%x in-core next=0x%x model_next=0x%x' %
                       (agino, nxt, b.nxt[agino]), line)
            if at_head:
                if b.known and head != b.head:
                    report(lineno, key,
                           'REM-HEAD-MISMATCH remove 0x%x head=0x%x model_head=0x%x' %
                           (agino, head, b.head), line)
                if b.known:
                    b.nxt.pop(agino, None)
                    b.head = nxt
                elif nxt == NULL:
                    # the bucket is empty now: the model is complete from here
                    b.known = True
                    b.head = NULL
                    b.nxt = {}
                    continue
            else:
                if b.known:
                    preds = [p for p, n in b.nxt.items() if n == agino]
                    if len(preds) != 1:
                        report(lineno, key,
                               'REM-PRED-COUNT mid-list remove 0x%x has %d predecessors in the model (%s)' %
                               (agino, len(preds),
                                ','.join('0x%x' % p for p in sorted(preds))), line)
                    for p in preds:
                        b.nxt[p] = nxt
                    b.nxt.pop(agino, None)
            if b.known:
                for p in walk_problems(b, a.hop_limit):
                    report(lineno, key, p, line)
                    break

    if nops == 0:
        print('NO-INPUT: no P82-ADD/P82-REM line%s in %s -- nothing was measured' %
              (' after %r' % a.after if a.after else '', a.kmsg))
        return 2
    for key in sorted(buckets):
        b = buckets[key]
        print('BUCKET agno=%d bucket=%d ops=%d known=%d members_now=%d findings=%d first_finding_line=%s' %
              (key[0], key[1], b.ops, 1 if b.known else 0, len(b.nxt),
               b.findings, b.first if b.first else '-'))
    print('TOTAL ops=%d findings=%d (printed %d)' % (nops, findings, printed))
    return 1 if findings else 0


if __name__ == '__main__':
    sys.exit(main())
