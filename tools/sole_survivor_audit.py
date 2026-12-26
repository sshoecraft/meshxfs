#!/usr/bin/env python3
"""Census every single-node fast path in the tree, with its enclosing function.

WHY THIS EXISTS.  mxfs_v5_dlm_is_single_node() answers "is this mount
single-node RIGHT NOW".  A large number of guards ask it when the question
they actually need answered is "has this volume ever had another node during
this mount", because that is what decides whether anybody else can still hold
a view of the metadata in hand.  The sole survivor of a peer's death or clean
departure answers yes to the first and no to the second, so every guard of the
first kind switches itself off at the moment a departed peer's residue is on
the platter and nobody is left to publish it.

mxfs_v5_dlm_sole_survivor() is the second predicate and already exists.  The
gap between how many call sites use each one is the size of the class:

    D-0904 closed this on ONE call site.  D-0949 found another, three
    campaigns later, and it had deleted 187 inode chunks in a single lap
    without ever printing a line -- because its only probe sat inside a
    branch requiring not-multi-node while itself requiring multi-node.

Reading 400 references by hand, once per session, is how a class stays open.
This script does the reading, so what a session spends its judgement on is
which of these guards is load-bearing.

WHAT IT REPORTS.  Only guards where SINGLE-NODE TAKES THE BRANCH -- i.e. where
being alone means skipping work.  A `!is_single_node()` test guards work that
only runs when peers exist; a departing peer disables that too, but the shape
is different and is reported separately under --inverted.

This is a STATIC census and it cannot tell you which guards matter.  It ranks
nothing and it decides nothing: a site is dangerous when the work it skips has
consequences that outlive the membership change (freeing metadata a departed
peer may reference, skipping validation of state a departed peer wrote,
skipping an invalidation of a cache the peer's writes made stale, whole-writing
a buffer whose slots the peer owned).  A site is fine when the work it skips is
a lock or a message that a rejoining peer would force to be re-taken anyway.
Deciding which is which is the reader's job; finding all of them is this
script's.

Usage:
    tools/sole_survivor_audit.py                 # positive guards, grouped
    tools/sole_survivor_audit.py --inverted      # !is_single_node() sites too
    tools/sole_survivor_audit.py --csv           # file,line,function,shape
    tools/sole_survivor_audit.py --csv --all     # every condition on the family, counted or not

Every form counts (find_guards, below): a condition over several lines, the
predicate negated over a block of peer-only work, an else-branch skipped, the
predicate reached through a wrapper function or a cached local.
MXFS_GUARD_FORMS=0 is the control: the old one-line matcher.
"""
import argparse
import json
import os
import re
import sys

PRED = "mxfs_v5_dlm_is_single_node"
SOLE = "mxfs_v5_dlm_sole_survivor"

# A C function definition at column 0: either "name(" on its own line (the
# kernel's style, return type on the line above) or "type name(".
FUNC = re.compile(r"^([A-Za-z_][A-Za-z0-9_]*)\s*\(")
# "type name(" on one line ("bool mxfs_v5_dlm_is_mds(struct ...)", "static int x(void)"): one or
# more type words or stars, then the name.  FUNC alone missed these, and every guard in such a
# function was keyed to the kernel-style function above it.  A line ending in ";" is a prototype
# or a declaration, not a definition.  MXFS_GUARD_TYPED_DEF=0 takes only FUNC, as before: the
# control.
TYPED_FUNC = re.compile(r"^(?:[A-Za-z_][A-Za-z0-9_]*[\s*]+)+\**([A-Za-z_][A-Za-z0-9_]*)\s*\(")
TYPED_DEF = os.environ.get("MXFS_GUARD_TYPED_DEF", "1") != "0"
SKIP_KEYWORDS = {"if", "for", "while", "switch", "return", "sizeof", "else", "typedef"}
# Column-0 macro invocations that are not function definitions.  Counted as
# names, a module parameter added between a function and a guard below it
# re-attributed that guard to "MODULE_PARM_DESC", which the census then read
# as a new, unreviewed site.
NOT_FUNC = re.compile(r"^(MODULE_[A-Z_]+|module_param\w*|EXPORT_SYMBOL\w*|"
                      r"DEFINE_\w+|DECLARE_\w+|module_init|module_exit|"
                      r"late_initcall\w*|subsys_initcall\w*)$")


def enclosing_functions(lines):
    """Map line index -> the most recent column-0 function-ish name."""
    out = [None] * len(lines)
    cur = None
    for i, raw in enumerate(lines):
        if raw and not raw[0].isspace() and not raw.startswith(("#", "/", "*", "}")):
            m = FUNC.match(raw)
            if (TYPED_DEF and not m and not raw.rstrip().endswith(";")
                    and raw.split(None, 1)[0] not in SKIP_KEYWORDS):
                m = TYPED_FUNC.match(raw)
            if (m and m.group(1) not in SKIP_KEYWORDS
                    and not NOT_FUNC.match(m.group(1))):
                cur = m.group(1)
            else:
                # "static int" / "void" on its own line: the name follows.
                bare = raw.strip()
                if bare and not bare.endswith((";", ",")) and "(" not in bare:
                    pass  # a return type; the next line carries the name
        out[i] = cur
    return out


def source_files(root):
    for dirpath, dirnames, filenames in os.walk(root):
        # .claude holds agent worktrees: whole copies of the tree, each of
        # which would count every guard again as a new site
        dirnames[:] = [d for d in dirnames
                       if d not in (".git", ".ccloop", ".ccmemory", ".claude",
                                    "tests", "bench", "packaging", "docs")]
        for fn in filenames:
            if fn.endswith((".c", ".h")):
                yield os.path.join(dirpath, fn)


# ---------------------------------------------------------------------------
# EVERY FORM OF THE GUARD (D-GUARD-CENSUS-MISSES-MULTI-LINE-AND-INVERTED-SINGLE-NODE-GUARDS).
#
# The line matcher below (classify + follows_with_exit) saw a guard only when
# the predicate's line was followed by an exit: a condition that went on to a
# second line ("if (!dlm || is_single_node(dlm) ||\n !S_ISDIR(...))\n
# return;", the shape of mxfs_dir_bmbt_invalidate_stale) was invisible, a
# negated guard over a block of peer-only work ("if (!is_single_node(dlm))
# { coherency step }") was never counted, and a predicate reached through a
# wrapper (mxfs_dlm_mount_is_single_node, mxfs_ag_meta_alone_skips) or a cached
# local ("bool alone = is_single_node(dlm); ... if (alone) return;") was not
# a predicate to it at all.  So guard_census reading new=0 did not mean every
# guard of the class had been judged.
#
# find_guards() reads conditions, not lines: comments and strings blanked,
# every if (...) matched to its closing parenthesis across lines, its body
# read as a block or one statement, an else noted.  A site counts as a guard
# when being alone SKIPS WORK:
#   pos-exit   alone makes the condition true and the branch exits
#   pos-else   alone takes the then-branch, so the else-branch's work is skipped
#   neg-block  the predicate is negated and guards a block: its work runs only
#              with peers (the read-time coherency sites of pal/linux/xfs_buf.c)
#   mixed      the condition holds the predicate both negated and not
# Listed but not counted (being alone does not skip work there):
#   neg-exit   'if (!alone) return;' -- the work after it runs only alone
#   pos-block  extra work done only when alone, nothing skipped
# MXFS_GUARD_FORMS=0 is the control: the line matcher alone, as before.
FORMS = os.environ.get("MXFS_GUARD_FORMS", "1") != "0"
# any identifier ending in is_single_node or sole_survivor, ever_multi, ->single_node.  Anchored on the
# literal suffix: a leading '\w*' made the engine re-scan every identifier of every function body.
FAMILY = r"(?:is_single_node\b|sole_survivor\b|\bever_multi\b|->\s*single_node\b)"
FAMILY_RE = re.compile(FAMILY)
MEMBER_CHAIN = re.compile(r"(?:[A-Za-z_]\w*(?:\[[^\]]*\])?\s*(?:->|\.)\s*)+$")
EXIT_RE = re.compile(r"^(return\b[^;]*;|goto\s+\w+\s*;|break\s*;|continue\s*;)")
PROBE_RE = re.compile(r"^(MXFS_SOLE_SKIP_NOTE|pr_warn|pr_info|pr_debug|printk|mxfs_pal_log|"
                      r"trace_|atomic_inc|atomic64_inc|WRITE_ONCE\s*\(\s*\w+_noted)\b")


# one pass over the text: a block comment, a line comment, a string or a char literal (one regex, so the
# census of ~465k lines stays near a second, the guard_census row's measured budget)
COMMENT_OR_LITERAL = re.compile(r"/\*.*?\*/|//[^\n]*|\"(?:\\.|[^\"\\\n])*\"|'(?:\\.|[^'\\\n])*'", re.S)
NOT_NEWLINE = re.compile(r"[^\n]")


def strip_c(text):
    """Blank comments, string and char literals; keep every newline (line numbers hold)."""
    def spaces(s):
        if "\n" not in s:
            return " " * len(s)
        return "\n".join(" " * len(part) for part in s.split("\n"))

    def blank(m):
        s = m.group(0)
        if s[0] in "\"'":
            return s[0] + spaces(s[1:-1]) + s[-1]
        return spaces(s)
    return COMMENT_OR_LITERAL.sub(blank, text)


BRACKETS = {"(": re.compile(r"[()]"), "{": re.compile(r"[{}]")}
ASSIGN_RE = re.compile(r"\b([A-Za-z_]\w*)\s*=(?!=)([^;]*);")


def match_close(s, i, open_c, close_c):
    """Index just past the bracket matching s[i] == open_c, or -1."""
    depth = 0
    for m in BRACKETS[open_c].finditer(s, i):
        if m.group(0) == open_c:
            depth += 1
        else:
            depth -= 1
            if depth == 0:
                return m.end()
    return -1


def func_bodies(stripped):
    """(name, body_start, body_end) for each column-0 function definition."""
    out = []
    # "type name(" on one line, or the kernel's "name(" at column 0 with the type on the line above
    for m in re.finditer(r"(?m)^(?:([A-Za-z_][\w \t\*]*[\s\*]))?([A-Za-z_]\w*)\s*\(", stripped):
        name = m.group(2)
        if name in SKIP_KEYWORDS or NOT_FUNC.match(name):
            continue
        rtype = m.group(1) or ""
        if not rtype:
            ps = stripped.rfind("\n", 0, max(m.start() - 1, 0))
            rtype = stripped[ps + 1:m.start()]
        if rtype.split()[:1] and rtype.split()[0] in SKIP_KEYWORDS:
            continue
        p = match_close(stripped, m.end() - 1, "(", ")")
        if p < 0:
            continue
        k = p
        while k < len(stripped) and stripped[k] in " \t\n":
            k += 1
        if k < len(stripped) and stripped[k] == "{":
            e = match_close(stripped, k, "{", "}")
            if e > 0:
                out.append((name, rtype, k, e))
    return out


def find_wrappers(files):
    """Functions that answer the membership question for their callers.

    A short (at most 25 lines) bool-returning function whose body consults
    the family: mxfs_dlm_mount_is_single_node, mxfs_ag_meta_alone_skips,
    mxfs_pubob_free_owed.  Iterated to a fixpoint, so a wrapper of a wrapper is one too.
    The family's own definitions in dlm/ are not wrappers of themselves."""
    names = set()
    defs = []
    for path, stripped, bodies in files:
        for name, rtype, b, e in bodies:
            # bool only: an int function that consults the family returns an error code
            # (mxfs_quar_gate_locked), and 'error = f(...); if (error)' is not a membership
            # decision -- taken as one it listed every 'if (error)' of xfs_rename as a guard
            if not re.search(r"\b(bool|_Bool)\b", rtype):
                continue
            body = stripped[b:e]
            if body.count("\n") > 25:
                continue
            defs.append((name, body))
    while True:
        pat = re.compile(FAMILY + (r"|\b(?:" + "|".join(map(re.escape, sorted(names))) + r")\s*\(" if names else ""))
        added = {n for n, body in defs if n not in names and not FAMILY_RE.fullmatch(n)
                 and not re.fullmatch(r"\w*(is_single_node|sole_survivor)", n) and pat.search(body)}
        if not added:
            return names
        names |= added


def find_guards(stripped, wrappers, bodies):
    """Rows (line_index, shape, counted, condition text) for every condition on the family."""
    starts = [0]
    for m in re.finditer("\n", stripped):
        starts.append(m.end())

    def line_of(pos):
        lo, hi = 0, len(starts) - 1
        while lo < hi:
            mid = (lo + hi + 1) // 2
            if starts[mid] <= pos:
                lo = mid
            else:
                hi = mid - 1
        return lo

    wrap_alt = (r"|\b(?:" + "|".join(map(re.escape, sorted(wrappers))) + r")\s*\(") if wrappers else ""
    pred = FAMILY + wrap_alt
    pred_re = re.compile(pred)
    rows = []
    for name, _rtype, b, e in bodies:
        body = stripped[b:e]
        if not pred_re.search(body):
            continue
        # cached locals: 'x = <expr on the family>;' (a declaration or an assignment, not '==')
        locals_ = set()
        for m in ASSIGN_RE.finditer(body):
            if m.group(1) not in SKIP_KEYWORDS and pred_re.search(m.group(2)):
                locals_.add(m.group(1))
        tok_re = (re.compile(pred + r"|\b(?:" + "|".join(map(re.escape, sorted(locals_))) + r")\b(?!\s*\()")
                  if locals_ else pred_re)
        for m in re.finditer(r"\bif\s*\(", body):
            cs = m.end() - 1
            ce = match_close(body, cs, "(", ")")
            if ce < 0:
                continue
            cond = body[cs + 1:ce - 1]
            hits = list(tok_re.finditer(cond))
            if not hits:
                continue
            # negated: a '!' before the operand, looking past a member chain ('!ctx->ever_multi',
            # '!mp->m_dlm->single_node') and opening parentheses
            def ident_start(p):
                while p > 0 and (cond[p - 1].isalnum() or cond[p - 1] == "_"):
                    p -= 1
                return p
            neg = [bool(re.search(r"!\s*\(*\s*$", re.sub(MEMBER_CHAIN, "", cond[:ident_start(h.start())])))
                   for h in hits]
            k = ce
            while k < len(body) and body[k] in " \t\n":
                k += 1
            if k < len(body) and body[k] == "{":
                be = match_close(body, k, "{", "}")
                if be < 0:
                    continue
                inner = body[k + 1:be - 1]
                stmts = [s.strip() for s in re.split(r";", inner) if s.strip()]
                first = ""
                for s in stmts:
                    s2 = s + ";"
                    if PROBE_RE.match(s2) or s2.startswith("{"):
                        continue
                    first = s2
                    break
                is_exit = bool(EXIT_RE.match(first))
                after = be
            else:
                se = body.find(";", k)
                if se < 0:
                    continue
                first = body[k:se + 1].strip()
                is_exit = bool(EXIT_RE.match(first))
                after = se + 1
            rest = body[after:after + 40].lstrip()
            has_else = rest.startswith("else") and not re.match(r"else\s+if\b", rest)
            if all(neg):
                shape = "neg-exit" if is_exit else "neg-block"
            elif not any(neg):
                shape = "pos-exit" if is_exit else ("pos-else" if has_else else "pos-block")
            else:
                shape = "mixed"
            counted = shape in ("pos-exit", "pos-else", "neg-block", "mixed")
            rows.append((line_of(b + m.start()), shape, counted, " ".join(cond.split())[:160]))
    return rows


def classify(line):
    """positive = single-node takes the branch; inverted = the opposite."""
    # Strip the negated form first so a compound test is judged on the
    # occurrence that actually decides the branch.
    if re.search(r"!\s*" + PRED, line):
        return "inverted"
    return "positive"


def follows_with_exit(lines, i):
    """Does the guard hand control back, before doing anything else?

    SCAN A FEW LINES, DO NOT JUST LOOK AT THE NEXT ONE.  A guard that has been
    instrumented reads

        if (is_single_node(...)) {
            MXFS_SOLE_SKIP_NOTE(dlm, "site");
            return;
        }

    and a next-line-only test stops seeing it the moment a probe is added --
    so adding instrumentation to a site silently removed it from this census.
    Measured: the count fell 77 -> 70 the instant seven guards were
    instrumented, which is the one direction a safety census must never move
    by accident.

    The scan stops at a closing brace or at anything that is neither a probe
    nor an exit, so a branch that does real work before returning is still not
    counted as a bare skip.
    """
    probe = re.compile(r"^(MXFS_SOLE_SKIP_NOTE|pr_warn|pr_info|pr_debug|"
                       r"printk|mxfs_pal_log|trace_|\{|/\*|\*|//)")
    for k in range(i + 1, min(i + 6, len(lines))):
        t = lines[k].strip()
        if not t:
            continue
        m = re.match(r"^(return\b[^;]*;|goto\s+\w+;|break;)", t)
        if m:
            return m.group(1)
        if t.startswith("}"):
            return ""
        if not probe.match(t):
            return ""
    return ""


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", default=os.path.join(
        os.path.dirname(os.path.abspath(__file__)), ".."))
    ap.add_argument("--inverted", action="store_true",
                    help="also list !is_single_node() sites")
    ap.add_argument("--csv", action="store_true")
    ap.add_argument("--all", action="store_true",
                    help="with --csv: every condition on the family, counted or not "
                         "(neg-exit, pos-block), the exit column empty for an uncounted one")
    ap.add_argument("--baseline", action="store_true",
                    help="write the reviewed site inventory and exit")
    ap.add_argument("--check", action="store_true",
                    help="exit 1 if a guard exists that the inventory does "
                         "not account for")
    ap.add_argument("--inventory", default=None)
    ap.add_argument("--classify", nargs=3, metavar=("SITE", "CLASS", "NOTE"),
                    action="append",
                    help="record a decision: SITE is 'file::function', CLASS "
                         "is epoch|durable|recovery|instrument, NOTE is the "
                         "reason. Repeatable. Writes the inventory and exits.")
    args = ap.parse_args()

    root = os.path.abspath(args.root)
    rows = []
    sole_sites = []
    texts = []
    for path in sorted(source_files(root)):
        try:
            text = open(path, errors="replace").read()
        except OSError:
            continue
        texts.append((path, text))
    if FORMS:
        # parse only the files whose text names the family or a wrapper found so far, to a fixpoint (a
        # wrapper of a wrapper may live in a file that never names the family); the rest of the tree
        # cannot hold a guard
        parsed = {}
        wrappers = set()
        while True:
            for p, t in texts:
                if p in parsed:
                    continue
                if FAMILY_RE.search(t) or any(w in t for w in wrappers):
                    s = strip_c(t)
                    parsed[p] = (p, s, func_bodies(s))
            found = find_wrappers(list(parsed.values()))
            if found <= wrappers:
                break
            wrappers |= found
        for path, text in texts:
            if path not in parsed:
                continue
            _p, stripped, bodies = parsed[path]
            if not FAMILY_RE.search(stripped) and not any(w in stripped for w in wrappers):
                continue
            lines = text.split("\n")
            funcs = enclosing_functions(lines)
            rel = os.path.relpath(path, root)
            for i, line in enumerate(lines):
                if SOLE in line and "bool " + SOLE not in line:
                    sole_sites.append((rel, i + 1, funcs[i] or "?"))
            for li, shape, counted, cond in find_guards(stripped, wrappers, bodies):
                kind = "inverted" if shape.startswith("neg") else "positive"
                rows.append((rel, li + 1, funcs[li] or "?", kind,
                             shape if counted else "", "%s: if (%s)" % (shape, cond)))
        guards = [r for r in rows if r[4]]
        positive = [r for r in rows if r[3] == "positive"]
        inverted = [r for r in rows if r[3] == "inverted"]
    else:
        for path, text in texts:
            lines = text.split("\n")
            if PRED not in text and SOLE not in text:
                continue
            funcs = enclosing_functions(lines)
            rel = os.path.relpath(path, root)
            for i, line in enumerate(lines):
                if SOLE in line and "bool " + SOLE not in line:
                    sole_sites.append((rel, i + 1, funcs[i] or "?"))
                if PRED not in line:
                    continue
                kind = classify(line)
                exit_stmt = follows_with_exit(lines, i)
                rows.append((rel, i + 1, funcs[i] or "?", kind, exit_stmt,
                             line.strip()))
        positive = [r for r in rows if r[3] == "positive"]
        inverted = [r for r in rows if r[3] == "inverted"]
        guards = [r for r in positive if r[4]]

    inv_path = args.inventory or os.path.join(
        root, "tests", "criteria", "sole_survivor_sites.json")

    # THE INVENTORY IS KEYED BY (file, function), NEVER BY LINE.  Line numbers
    # move on every unrelated edit, so a line-keyed baseline would fail on
    # noise and be switched off within a week -- which is how the previous two
    # closures of this class ended up unenforced.
    current = {}
    for r in guards:
        current["%s::%s" % (r[0], r[2])] = current.get(
            "%s::%s" % (r[0], r[2]), 0) + 1

    # THE INVENTORY IS A WORK QUEUE, NOT A TALLY.  A count alone says the class
    # is 77 wide and nothing about which of them anyone has actually thought
    # about -- which is how it stayed open through two closures.  Each site
    # carries a class and the reason, and a re-baseline PRESERVES both, so the
    # sweep survives a session boundary instead of restarting from a number.
    #
    # The classes are the ones a design-consult ruling named (sess574).  The axis is
    # NOT performance versus correctness; it is what fact makes the skipped
    # work unnecessary and what stops that fact changing mid-operation:
    #
    #   epoch        transient coordination, elidable ONLY while an exclusion
    #                against peer admission is HELD for the whole operation.
    #                A bare "am I alone" boolean is a TOCTOU observation and
    #                does not qualify.
    #   durable      the skipped work leaves state a future or rejoining peer
    #                can observe (publication, allocation/reuse validation,
    #                write masking, invalidation obligations, ownership).
    #                Maintain regardless of membership, or convert explicitly
    #                before admitting a peer.
    #   recovery     the answer depends on the DEPARTED PEER'S DISPOSITION --
    #                clean handoff, unfenced, fenced-but-unrecovered, recovered
    #                per-AG -- and not on member count at all.
    #   instrument   a probe. Skipping costs measurement, not correctness.
    #                Still worth recording: an unreachable probe is exactly how
    #                D-0949 stayed invisible for the life of the project.
    #   unclassified nobody has decided yet. The honest default.
    prior = {}
    try:
        with open(inv_path) as f:
            prior = json.load(f).get("sites", {})
    except OSError:
        prior = {}

    def merged(counts):
        """Live guards PLUS every site the inventory already knows about.

        A SITE THAT IS CONVERTED MUST NOT VANISH FROM THE QUEUE.  Rewriting a
        guard so it is no longer a bare single-node skip -- adding a nested
        decision, or removing the membership test altogether -- drops it out of
        the census, and a live-only inventory would then silently discard the
        classification and the reasoning with it.  The two sites this campaign
        understands best, mxfs_submit_partial_inode_write and
        mxfs_dialloc_two_phase, left the census the moment they were touched.
        Losing their records would mean the next session re-derives them from
        nothing, which is exactly how this class survived being closed twice.

        guards == 0 means "no longer a bare skip here"; the class and the note
        stay, so the file remains the record of what was decided and why.
        """
        out = {}
        for k in sorted(set(counts) | set(prior)):
            was = prior.get(k)
            was = was if isinstance(was, dict) else {}
            out[k] = {
                "guards": counts.get(k, 0),
                "class": was.get("class", "unclassified"),
                "note": was.get("note", ""),
            }
        return out

    if args.classify:
        valid = ("epoch", "durable", "recovery", "instrument", "unclassified")
        sites = merged(current)
        for site, cls, note in args.classify:
            if cls not in valid:
                print("FAIL '%s' is not a class (%s)" % (cls, "|".join(valid)))
                return 1
            # A CLASSIFICATION RECORDED AGAINST A TYPO IS WORSE THAN NONE: it
            # reads as a decision while the real guard stays unclassified.  But
            # the census's own definition of a "guard" is narrow -- a BARE
            # single-node skip -- and the sites most worth classifying include
            # ones since converted into a nested decision, or with the
            # membership test removed outright, which are precisely the ones
            # carrying the most reasoning.  So the existence check is against
            # the TREE, not against the census: the file must exist and must
            # contain that function name.
            if site not in sites and site not in current:
                if "::" not in site:
                    print("FAIL '%s' is not 'file::function'" % site)
                    return 1
                sf, fn = site.split("::", 1)
                try:
                    body = open(os.path.join(root, sf), errors="replace").read()
                except OSError:
                    print("FAIL '%s' — no such file in this tree" % sf)
                    return 1
                if fn not in body:
                    print("FAIL '%s' does not appear in %s — check the "
                          "spelling against --csv" % (fn, sf))
                    return 1
            sites.setdefault(site, {"guards": current.get(site, 0),
                                    "class": "unclassified", "note": ""})
            sites[site]["class"] = cls
            sites[site]["note"] = note
        prior = {k: v for k, v in sites.items()}
        args.baseline = True

    if args.baseline:
        os.makedirs(os.path.dirname(inv_path), exist_ok=True)
        sites = merged(current)
        unclassified = sum(1 for v in sites.values()
                           if v["class"] == "unclassified" and v["guards"] > 0)
        with open(inv_path, "w") as f:
            json.dump({
                "note": ("Reviewed inventory of single-node fast paths that "
                         "SKIP WORK. A guard here is not thereby safe; it is "
                         "thereby KNOWN. Regenerate ONLY after classifying the "
                         "new sites -- re-baselining to clear a red is the "
                         "same act as widening a timeout to make a test pass."),
                "classes": {
                    "epoch": "transient coordination, elidable only under a HELD exclusion against peer admission",
                    "durable": "leaves state a future or rejoining peer can observe; maintain regardless of membership",
                    "recovery": "depends on the departed peer's disposition, not on member count",
                    "instrument": "a probe; skipping costs measurement, not correctness",
                    "unclassified": "nobody has decided yet",
                },
                "generated": "tools/sole_survivor_audit.py --baseline",
                "total_guards": len(guards),
                "unclassified_sites": unclassified,
                "sites": sites,
            }, f, indent=2, sort_keys=True)
            f.write("\n")
        print("wrote %s: %d guards across %d (file, function) sites, "
              "%d still unclassified"
              % (inv_path, len(guards), len(current), unclassified))
        return 0

    if args.check:
        try:
            with open(inv_path) as f:
                base = json.load(f).get("sites", {})
        except OSError:
            # FAIL CLOSED.  A missing inventory is not an empty one: it means
            # the gate cannot answer, and a gate that passes when it cannot
            # answer is the failure mode this whole class is made of.
            print("FAIL no inventory at %s — the census gate cannot answer, "
                  "so it refuses" % inv_path)
            return 1
        def basecount(v):
            return v.get("guards", 0) if isinstance(v, dict) else v

        added, grown = [], []
        for k, n in sorted(current.items()):
            if k not in base:
                added.append((k, n))
            elif n > basecount(base[k]):
                grown.append((k, basecount(base[k]), n))
        unclassified = sum(1 for k, v in base.items()
                           if isinstance(v, dict)
                           and v.get("class", "unclassified") == "unclassified"
                           and k in current)
        gone = [k for k in sorted(base) if k not in current]
        for k, n in added:
            print("NEW    %s  (%d guard(s)) — not in the reviewed inventory" % (k, n))
        for k, b, n in grown:
            print("GREW   %s  %d -> %d" % (k, b, n))
        for k in gone:
            print("note   %s is gone (converted or removed)" % k)
        if added or grown:
            print("FAIL %d new site(s), %d grown — a single-node fast path was "
                  "added without being classified. Classify it, then re-run "
                  "with --baseline." % (len(added), len(grown)))
            return 1
        print("OK %d guards, all accounted for by %s (unclassified=%d)"
              % (len(guards), inv_path, unclassified))
        return 0

    if args.csv:
        print("file,line,function,shape,exit")
        for r in (rows if args.all else guards):
            print("%s,%d,%s,%s,%s" % (r[0], r[1], r[2], r[3],
                                      r[4].replace(",", ";")))
        return 0

    print("=== single-node fast paths that SKIP WORK when the node is alone ===")
    print("    (the sole survivor of a departure takes every one of these)")
    print()
    byfunc = {}
    for r in guards:
        byfunc.setdefault((r[0], r[2]), []).append(r)
    for (f, fn), rs in sorted(byfunc.items()):
        print("  %s  %s()" % (f, fn))
        for r in rs:
            print("      :%-6d -> %s" % (r[1], r[4]))
    print()
    print("counts: %d guards that skip work, out of %d %s() references"
          % (len(guards), len(rows), PRED))
    print("        %d references to %s()" % (len(sole_sites), SOLE))
    print()
    print("A guard is DANGEROUS when the work it skips has consequences that")
    print("outlive the membership change.  It is FINE when the work it skips is")
    print("a lock or a message a rejoining peer would force to be re-taken.")
    print("This script does not and cannot make that call.")

    if args.inverted:
        print()
        print("=== !%s() sites (work that runs ONLY with peers) ===" % PRED)
        byfunc = {}
        for r in inverted:
            byfunc.setdefault((r[0], r[2]), []).append(r[1])
        for (f, fn), ls in sorted(byfunc.items()):
            print("  %s  %s()  lines %s" % (f, fn, ",".join(str(x) for x in ls)))
        print()
        print("counts: %d inverted references" % len(inverted))
    return 0


if __name__ == "__main__":
    sys.exit(main())
