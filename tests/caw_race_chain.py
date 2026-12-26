#!/usr/bin/env python3
"""Merge the logs of 'caw_verify race' racers and check that their successes form one chain.

  caw_race_chain.py <racer.log> [<racer.log> ...]

Each racer logs 'S <from> <to>' per successful COMPARE AND WRITE, 'T <stamp> ...' per torn block read,
'E ...' per failed command, and a closing 'RACER id= rounds= ok= ...' line.  If the target executes
every CAW as one atomic step, across every initiator and path:

  dup_from=0   no two successes replaced the same record (two CAWs both matched one image)
  torn=0       no racer read a block mixing two records
  broken=0     every success's <from> is the <to> of an earlier success, except one first success
               from a block no racer had written (from=0)
  heads=1      the chain has exactly one end

Prints the counts and 'RESULT: PASS|FAIL|INVALID'.  INVALID: a racer log has no RACER line (it did
not finish), or fewer than two racers had a success (nothing raced).  Exit 0 PASS, 1 FAIL, 2 INVALID.
"""
import collections
import sys


def main(paths):
    succ = []
    torn = 0
    errs = 0
    racers = []
    unfinished = []
    for p in paths:
        fin = False
        with open(p) as f:
            for line in f:
                w = line.split()
                if not w:
                    continue
                if w[0] == "S" and len(w) >= 3:
                    succ.append((int(w[1]), int(w[2])))
                elif w[0] == "T":
                    torn += 1
                elif w[0] == "E":
                    errs += 1
                elif w[0] == "RACER":
                    fin = True
                    racers.append(line.strip())
        if not fin:
            unfinished.append(p)
    by_from = collections.Counter(f for f, _ in succ)
    dup_from = sum(c - 1 for c in by_from.values() if c > 1)
    tos = set(t for _, t in succ)
    froms = set(f for f, _ in succ)
    broken = sum(1 for f, _ in succ if f != 0 and f not in tos)
    zero_starts = by_from.get(0, 0)
    heads = len(tos - froms)
    winners = len(set(t >> 48 for _, t in succ))
    for r in racers:
        print(r)
    print(f"CHAIN: successes={len(succ)} racers_with_success={winners} dup_from={dup_from} "
          f"torn={torn} broken={broken} zero_starts={zero_starts} heads={heads} errors={errs}")
    if unfinished or winners < 2:
        why = f"unfinished={','.join(unfinished)}" if unfinished else "fewer than two racers succeeded"
        print(f"RESULT: INVALID {why}")
        return 2
    bad = dup_from or torn or broken or zero_starts > 1 or heads != 1
    print("RESULT: " + ("FAIL" if bad else "PASS"))
    return 1 if bad else 0


if __name__ == "__main__":
    if len(sys.argv) < 2:
        print(__doc__)
        sys.exit(2)
    sys.exit(main(sys.argv[1:]))
