#!/usr/bin/env python3
"""tools/marker_param_statistics.py -- module parameters whose writes cannot set a value, named from source.

    tools/marker_param_statistics.py [repo]      prints one parameter name per line

run.sh's prep marker (marker_params_knobs) records every owner-readable-and-writable mxfs parameter as a knob and
refuses a later row when one reads differently live.  A parameter declared with module_param_cb whose ops' .set
handler never reads the value written -- a write zeroes a counter set, or triggers a dump -- holds no setting a row
could leave behind: whatever is written, the parameter's state is the same, so what it reads back is a statistic
that moves with the workload.  estale_out (pal/linux/xfs_iops.c mxfs_eo_set) is one: after a row met an -ESTALE its
open=1/0 reval_marks=3 differed from the prepped open=0/0 reval_marks=0 and every later run.sh on the prep was refused
'marker stale' (lapq_drc32i laps 6-18).

The rule, per module_param_cb(name, &ops, ...): find ops' initializer (struct kernel_param_ops ops = { ... }); if it
has no .set, or its .set handler's body never names the handler's first argument (the written string), print name.
A handler that passes the value on (param_set_int(val, kp), kstrtouint(val, ...)) names it and stays a knob.  An ops
struct or handler this cannot find prints nothing: an unrecognised parameter stays a knob (fail closed -- a refused
row is visible, a missed knob is not).
"""
import os
import re
import sys

DIRS = ('xfs', 'pal', 'dlm', 'mxfs_clayer')

CB = re.compile(r'module_param_cb\(\s*([a-z0-9_]+)\s*,\s*&\s*([A-Za-z0-9_]+)')
OPS = re.compile(r'struct\s+kernel_param_ops\s+([A-Za-z0-9_]+)\s*=\s*\{([^}]*)\}', re.S)
SET = re.compile(r'\.set\s*=\s*([A-Za-z0-9_]+)')
COMMENT = re.compile(r'/\*.*?\*/|//[^\n]*', re.S)


def handler_body(src, fn):
    """(first argument name, body text) of fn's definition in src, or None."""
    m = re.search(r'\b' + re.escape(fn) + r'\s*\(\s*const\s+char\s*\*\s*([A-Za-z0-9_]+)\s*,[^)]*\)\s*\{', src)
    if not m:
        return None
    depth, i = 1, m.end()
    while i < len(src) and depth:
        c = src[i]
        depth += c == '{'
        depth -= c == '}'
        i += 1
    return m.group(1), src[m.end():i - 1]


def main():
    repo = sys.argv[1] if len(sys.argv) > 1 else os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    files = {}
    for d in DIRS:
        for root, _, names in os.walk(os.path.join(repo, d)):
            for n in names:
                if n.endswith('.c'):
                    p = os.path.join(root, n)
                    with open(p, errors='replace') as f:
                        files[p] = COMMENT.sub(' ', f.read())
    every = '\n'.join(files.values())
    out = set()
    for src in files.values():
        ops = {m.group(1): m.group(2) for m in OPS.finditer(src)}
        for m in CB.finditer(src):
            name, opsname = m.groups()
            init = ops.get(opsname)
            if init is None:
                continue
            s = SET.search(init)
            if not s:
                out.add(name)
                continue
            hb = handler_body(src, s.group(1)) or handler_body(every, s.group(1))
            if hb is None:
                continue
            arg, body = hb
            if not re.search(r'\b' + re.escape(arg) + r'\b', body):
                out.add(name)
    for n in sorted(out):
        print(n)


if __name__ == '__main__':
    main()
