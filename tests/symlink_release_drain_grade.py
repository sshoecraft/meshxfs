#!/usr/bin/env python3
"""tests/symlink_release_drain_grade.py <arm-spec> [<arm-spec> ...] -- grade the control and fix arms of a symlink
release-drain verification queue (lapq_slk1 and its successors).

Each <arm-spec> is ROLE:LABEL, ROLE being C (control: symlink_release_count=1, drain=0) or F (fix: drain=1), LABEL the
label tests/symlink_release_drain_lap.sh ran under (its evidence is /mxfs/evidence/symlink_release_drain/LABEL_<utc>,
the newest one), e.g.  C:slk1c1 F:slk1f1 C:slk1c2 F:slk1f2.

Why a grader: the verdict is not the lap's RESULT line.  A control must show a peer read gone wrong AND the release
that handed the peer the symlink counting the blocks unwritten (symlink_release_undrained growing between the ALOG
read just before that cold read and the one just after it, on the writer A).  A fix must read clean with the
drain exercised (undrained grew) and writing (symlink_release_written grew).  Reading that by hand across four arms
and two parts is where a verdict gets misread.

Per arm and per part (target = readlink of remote targets, attr = lgetxattr on symlinks):
  C  REPRODUCES   >= 1 bad read in that part with undrained grown across it
     BAD-UNCOUNTED  bad reads, none with undrained grown across them (the failure is not this mechanism's: read logs)
     VACUOUS      no wrong or failed read in that part (undrained > 0 alone shows unwritten blocks, not a wrong read)
  F  HOLDS        every read in the part clean, undrained grew during the part, written grew during the part
     VACUOUS      clean but undrained did not grow (the fix was not exercised) or written did not grow
     FAILS        any bad read
An arm whose ALOG lines lack the symlink counters ('missing') or whose evidence is absent is INVALID.
Exit 0 when every C arm REPRODUCES and every F arm HOLDS for every part present, 1 otherwise, 2 on usage/evidence.
"""
import glob
import os
import re
import sys

EV = "/mxfs/evidence/symlink_release_drain"
CTR = re.compile(r"\b(symlink_release_undrained|symlink_release_written|symlink_release_count|symlink_release_drain|"
                 r"symlink_release_seen|symlink_release_admitted)=(\S+)")


def ctrs(line):
    return {k: v for k, v in CTR.findall(line)}


def num(d, k):
    v = d.get(k)
    return int(v) if v is not None and v.lstrip("-").isdigit() else None


def reads(path, tag):
    """yield (pre, verify_line, post) triples for each cold read in one t_/a_ file"""
    pre = None
    ver = None
    with open(path, errors="replace") as f:
        for line in f:
            if line.startswith("ALOG pre"):
                pre, ver = ctrs(line), None
            elif line.startswith(tag):
                ver = line.strip()
            elif line.startswith("ALOG post") and pre is not None:
                yield pre, ver, ctrs(line)
                pre, ver = None, None


def grade_part(role, files, tag):
    nread = bad = bad_counted = 0
    first_pre = last_post = None
    first_sa = last_sa = None
    invalid = []
    for p in files:
        for pre, ver, post in reads(p, tag):
            s0, a0 = num(pre, "symlink_release_seen"), num(pre, "symlink_release_admitted")
            s1, a1 = num(post, "symlink_release_seen"), num(post, "symlink_release_admitted")
            if None not in (s0, a0, s1, a1):
                if first_sa is None:
                    first_sa = (s0, a0)
                last_sa = (s1, a1)
            u0, u1 = num(pre, "symlink_release_undrained"), num(post, "symlink_release_undrained")
            w0, w1 = num(pre, "symlink_release_written"), num(post, "symlink_release_written")
            if None in (u0, u1, w0, w1):
                invalid.append("%s: counters missing" % os.path.basename(p))
                continue
            if first_pre is None:
                first_pre = (u0, w0)
            last_post = (u1, w1)
            nread += 1
            isbad = ver is None or " bad=0 " not in ver + " "
            if isbad:
                bad += 1
                if u1 > u0:
                    bad_counted += 1
    if invalid or nread == 0:
        return "INVALID", "reads=%d %s" % (nread, ";".join(invalid[:3]) or "no reads")
    du, dw = last_post[0] - first_pre[0], last_post[1] - first_pre[1]
    # exposure counters exist from lapq_slk2's build on; older runs have none (expo None: not graded on them)
    expo = (last_sa[0] - first_sa[0], last_sa[1] - first_sa[1]) if first_sa is not None else None
    m = "reads=%d bad=%d bad_with_undrained_grown=%d undrained+%d written+%d" % (nread, bad, bad_counted, du, dw)
    if role == "N":     # the fix on the normal path, no injector: clean is all it must show
        if expo is not None:
            m += " seen+%s admitted+%s" % expo
        return ("FAILS" if bad else "HOLDS"), m
    if expo is not None:
        ds, da = expo
        m += " seen+%s admitted+%s" % (ds, da)
        # exposure is a validity condition: an admitted symlink release that found the part's blocks unwritten
        if not (isinstance(da, int) and da > 0 and du > 0):
            return "VACUOUS-UNEXPOSED", m
    if role == "C":
        if bad == 0:
            return "VACUOUS", m
        return ("REPRODUCES" if bad_counted else "BAD-UNCOUNTED"), m
    if bad:
        return "FAILS", m
    return ("HOLDS" if du > 0 and dw > 0 else "VACUOUS"), m


def main(argv):
    if not argv:
        print(__doc__.strip().splitlines()[0], file=sys.stderr)
        return 2
    ok = True
    for spec in argv:
        role, _, label = spec.partition(":")
        if role not in ("C", "F", "N") or not label:
            print("bad arm spec %r (want C:label, F:label or N:label)" % spec, file=sys.stderr)
            return 2
        dirs = sorted(glob.glob(os.path.join(EV, label + "_*")))
        if not dirs:
            print("ARM %s %s INVALID no evidence under %s/%s_*" % (role, label, EV, label))
            ok = False
            continue
        d = dirs[-1]
        arm = "/mxfs/evidence/%s_arm.txt" % label
        armtxt = open(arm, errors="replace").read().replace("\n", " ") if os.path.exists(arm) else "no arm file"
        print("ARM %s %s evidence=%s arm=[%s]" % (role, label, d, armtxt[:300]))
        # B's disk reads during the arm (pr_debug 'buf_io R' in its kept log from the lap's mark): an F arm with none
        # never tested the platter (director, 2026-11-10); no buf_io line of either kind means the instrument was off
        bread_n = bio_n = 0
        kb = os.path.join(d, "kmsg_b.txt")
        if os.path.exists(kb):
            with open(kb, errors="replace") as f:
                for line in f:
                    if "mxfs: buf_io " in line:
                        bio_n += 1
                        if "mxfs: buf_io R " in line:
                            bread_n += 1
        print("  B_DISK buf_io_R=%d buf_io_any=%d" % (bread_n, bio_n))
        if role in ("F", "N") and bio_n == 0:
            print("  ARM INVALID: B's kept log has no buf_io line (instrument off)")
            ok = False
            continue
        if role == "F" and bread_n == 0:
            print("  ARM VACUOUS: B issued no disk read during the arm")
            ok = False
            continue
        for part, pat, tag in (("target", "t_*.txt", "SVERIFY"), ("attr", "a_*.txt", "AVERIFY"),
                               ("attrc", "c_*.txt", "AVERIFY")):
            files = sorted(glob.glob(os.path.join(d, pat)))
            if not files:
                continue
            v, m = grade_part(role, files, tag)
            print("  PART %s %s %s" % (part, v, m))
            if v not in ("REPRODUCES", "HOLDS"):
                ok = False
    print("VERDICT %s" % ("ALL ARMS AS REQUIRED" if ok else "NOT VERIFIED"))
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
