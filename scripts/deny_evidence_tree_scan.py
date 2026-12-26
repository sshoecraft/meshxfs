#!/usr/bin/env python3
"""deny_evidence_tree_scan.py -- Claude Code PreToolUse hook: refuse a recursive read of /mxfs or /mxfs/evidence.

Why: /mxfs is clyde's sda, the one SATA SSD that carries every pool LUN image, every lab guest's root image and
the 400 GB evidence tree.  On 2026-11-13 a session's `grep -rln <name> /mxfs/evidence/` read that tree at ~540 MB/s
for 11 minutes (the Bash tool backgrounds a timed-out command and lets it run 10 more minutes), saturated sda and
voided every lap running on the rig (lap queue csd6;
D-RIG-SESSION-RECURSIVE-READ-OF-THE-EVIDENCE-TREE-SATURATES-SDA-UNDER-LAPS).

Registered in .claude/settings.json under hooks.PreToolUse for Bash and Grep.  Reads the hook JSON on stdin; exit 2
(with the reason on stderr, which Claude Code hands back to the model) refuses the call, exit 0 allows it.

Refused, when the target is /mxfs, one of its top-level directories (/mxfs/evidence, /mxfs/disks, /mxfs/vms, ...),
or a glob directly under one of those (/mxfs/evidence/*, /mxfs/evidence/2026*), named outright or reached through
`cd` (a target of `.` or no target at all):
  grep/egrep/fgrep/zgrep/ugrep with -r/-R/--recursive/-d recurse (combined flags such as -rln included)
  rg/ag/ack/ripgrep (recursive by default)
  find on such a root with -exec/-execdir/-ok, or piped into xargs
  du on such a root
  the Grep tool with such a path
Allowed: everything else -- a grep of named files under /mxfs/evidence, a recursive grep of one run's evidence
directory, a recursive grep of the source tree, find -name/-newer listings, ls.

A command this parser cannot tokenize is allowed (exit 0): the hook must never block unrelated work, and the
shapes it refuses are plain ones.
"""
import json
import os
import re
import shlex
import sys

ROOT = '/mxfs'
GREPS = {'grep', 'egrep', 'fgrep', 'zgrep', 'zegrep', 'ugrep', 'ug', 'bzgrep', 'xzgrep'}
ALWAYS_RECURSIVE = {'rg', 'ripgrep', 'ag', 'ack', 'ack-grep', 'pt', 'sift'}
CONTENT_READERS = GREPS | ALWAYS_RECURSIVE | {'cat', 'zcat', 'xzcat', 'bzcat', 'md5sum', 'sha1sum', 'sha256sum',
                                              'sha512sum', 'b2sum', 'cksum', 'wc', 'strings', 'cmp', 'head',
                                              'tail', 'awk', 'sed', 'perl', 'python3', 'python', 'file', 'od',
                                              'xxd', 'hexdump', 'dd', 'tar', 'gzip', 'xz', 'zstd'}
WRAPPERS = {'sudo', 'timeout', 'nice', 'ionice', 'nohup', 'setsid', 'env', 'command', 'time', 'exec', 'stdbuf',
            'chrt', 'taskset', 'builtin'}

MSG = ("REFUSED by scripts/deny_evidence_tree_scan.py: this reads %s recursively. /mxfs is clyde's sda, which "
       "carries every pool LUN, every guest root image and the 400 GB evidence tree; a recursive read of it "
       "saturates sda for minutes and voids every lap running on the rig "
       "(D-RIG-SESSION-RECURSIVE-READ-OF-THE-EVIDENCE-TREE-SATURATES-SDA-UNDER-LAPS). Instead: "
       "`ls -t /mxfs/evidence | head` or `find /mxfs/evidence -maxdepth 1 -name '*<name>*'` to locate, then grep "
       "the named files (or one run's directory: grep -r X /mxfs/evidence/<run-dir>/).")


def norm(path, cwd):
    if path.startswith('~'):
        path = os.path.expanduser(path)
    if not path.startswith('/'):
        if cwd is None:
            return None
        path = os.path.join(cwd, path)
    return os.path.normpath(path)


def is_big(path, cwd):
    """True for /mxfs, a top-level directory of it, or a glob directly under one of those."""
    p = norm(path, cwd)
    if p is None:
        return False
    if p == ROOT:
        return True
    if not p.startswith(ROOT + '/'):
        return False
    parts = p[len(ROOT) + 1:].split('/')
    if any(c in parts[0] for c in '*?['):
        return True
    if len(parts) == 1:
        return True
    return len(parts) == 2 and any(c in parts[1] for c in '*?[')


def strip_wrappers(toks):
    i = 0
    while i < len(toks):
        t = toks[i]
        if re.match(r'^[A-Za-z_][A-Za-z0-9_]*=', t):
            i += 1
            continue
        base = os.path.basename(t)
        if base in WRAPPERS:
            i += 1
            # skip the wrapper's own options and, for timeout/nice/chrt/taskset, its numeric argument
            while i < len(toks) and (toks[i].startswith('-') or re.match(r'^[0-9.]+[smhd]?$', toks[i])):
                if toks[i] in ('-n', '-c', '-s', '-k', '-u', '-g', '-o', '-e') and i + 1 < len(toks):
                    i += 1
                i += 1
            continue
        break
    return toks[i:]


def grep_recursive_and_targets(toks):
    """(recursive, positional args after the pattern) for a grep-family command."""
    rec = False
    pos = []
    pattern_given = False
    i = 1
    opts_done = False
    while i < len(toks):
        t = toks[i]
        if not opts_done and t == '--':
            opts_done = True
        elif not opts_done and t.startswith('--'):
            name = t.split('=', 1)[0]
            if name in ('--recursive', '--dereference-recursive', '-recursive'):
                rec = True
            elif name == '--directories' and t.endswith('=recurse'):
                rec = True
            elif name in ('--regexp', '--file') :
                pattern_given = True
                if '=' not in t:
                    i += 1
            elif '=' not in t and name in ('--include', '--exclude', '--exclude-dir', '--max-count', '--context',
                                           '--before-context', '--after-context', '--directories', '--devices',
                                           '--label', '--color', '--binary-files'):
                if name == '--directories' and i + 1 < len(toks) and toks[i + 1] == 'recurse':
                    rec = True
                i += 1
        elif not opts_done and t.startswith('-') and len(t) > 1:
            flags = t[1:]
            for j, c in enumerate(flags):
                if c in 'rR':
                    rec = True
                if c in 'efmABCdD':  # options taking an argument: the rest of the cluster or the next token
                    rest = flags[j + 1:]
                    arg = rest if rest else (toks[i + 1] if i + 1 < len(toks) else '')
                    if c in 'ef':
                        pattern_given = True
                    if c == 'd' and arg == 'recurse':
                        rec = True
                    if not rest:
                        i += 1
                    break
        else:
            pos.append(t)
        i += 1
    if not pattern_given and pos:
        pos = pos[1:]
    return rec, pos


def segments(cmd):
    """Split a shell command into pipelines of simple commands (lists of tokens)."""
    cmd = cmd.replace('$(', ' ; ').replace('`', ' ; ').replace(')', ' ; ').replace('(', ' ; ')
    lex = shlex.shlex(cmd, posix=True, punctuation_chars=';&|<>\n')
    lex.whitespace_split = True
    lex.commenters = ''
    pipelines, pipe, cur = [], [], []
    for tok in lex:
        if tok and set(tok) <= set(';&|\n<>'):
            if cur:
                pipe.append(cur)
                cur = []
            if tok in ('|', '|&'):
                continue
            if tok and set(tok) <= set('<>'):
                cur = ['__redirect__']
                continue
            if pipe:
                pipelines.append(pipe)
                pipe = []
            continue
        if cur == ['__redirect__']:
            cur = []
            continue
        cur.append(tok)
    if cur:
        pipe.append(cur)
    if pipe:
        pipelines.append(pipe)
    return pipelines


def check_bash(cmd, cwd):
    try:
        pipelines = segments(cmd)
    except ValueError:
        return None
    for pipe in pipelines:
        find_big = None
        for raw in pipe:
            toks = strip_wrappers(raw)
            if not toks:
                continue
            prog = os.path.basename(toks[0])
            if prog == 'cd':
                tgt = toks[1] if len(toks) > 1 else os.path.expanduser('~')
                n = norm(tgt, cwd)
                cwd = n if n else cwd
                continue
            if prog in GREPS:
                rec, targets = grep_recursive_and_targets(toks)
                if rec:
                    if not targets and cwd and is_big('.', cwd):
                        return cwd
                    for t in targets:
                        if is_big(t, cwd):
                            return t
            elif prog in ALWAYS_RECURSIVE:
                targets = [t for t in toks[1:] if not t.startswith('-')]
                if len(targets) <= 1 and cwd and is_big('.', cwd):
                    return cwd
                for t in targets[1:] if len(targets) > 1 else []:
                    if is_big(t, cwd):
                        return t
            elif prog == 'find':
                roots = []
                for t in toks[1:]:
                    if t.startswith('-') or t in ('!', '('):
                        break
                    roots.append(t)
                if not roots:
                    roots = ['.']
                big = [r for r in roots if is_big(r, cwd)]
                if big:
                    execs = [i for i, t in enumerate(toks) if t in ('-exec', '-execdir', '-ok', '-okdir')]
                    for i in execs:
                        if i + 1 < len(toks) and os.path.basename(toks[i + 1]) in CONTENT_READERS:
                            return big[0]
                    find_big = big[0]
            elif prog == 'xargs' and find_big:
                rest = [t for t in toks[1:] if not t.startswith('-')]
                if any(os.path.basename(t) in CONTENT_READERS for t in rest[:3]):
                    return find_big
            elif prog == 'du':
                targets = [t for t in toks[1:] if not t.startswith('-')]
                if not targets and cwd and is_big('.', cwd):
                    return cwd
                for t in targets:
                    if is_big(t, cwd):
                        return t
    return None


def main():
    try:
        ev = json.load(sys.stdin)
    except (ValueError, OSError):
        return 0
    tool = ev.get('tool_name', '')
    inp = ev.get('tool_input') or {}
    cwd = ev.get('cwd') or os.getcwd()
    hit = None
    if tool == 'Bash':
        hit = check_bash(str(inp.get('command', '')), cwd)
    elif tool == 'Grep':
        path = inp.get('path')
        if path and is_big(str(path), cwd):
            hit = path
        elif not path and is_big('.', cwd):
            hit = cwd
    if hit:
        print(MSG % hit, file=sys.stderr)
        return 2
    return 0


if __name__ == '__main__':
    try:
        sys.exit(main())
    except SystemExit:
        raise
    except Exception:  # a parser fault must never block a tool call
        sys.exit(0)
