#!/usr/bin/env python3
"""Check every static-branch site of an x86-64 .ko against the module's own jump table.

  ko_jump_label_check.py FILE.ko [...]

The compiler emits a jump at each site; objtool rewrites the ones whose key has
bit 1 set into a no-op.  A site left as a jump makes the kernel stop with
"jump_label: Fatal kernel bug, unexpected op" (BUG in __jump_label_patch) the
first time its key is switched, which for the pr_debug sites is at module load
under dyndbg=+p.  Exit 1 if any site does not hold the instruction the kernel
will expect.
"""
import collections
import struct
import sys

NOPS = {2: (b'\x66\x90',), 5: (b'\x0f\x1f\x44\x00\x00', b'\x0f\x1f\x44\x00\x08')}


def sections(d):
    shoff = struct.unpack_from('<Q', d, 40)[0]
    ent, num, stridx = struct.unpack_from('<HHH', d, 58)
    if num == 0:
        num = struct.unpack_from('<Q', d, shoff + 32)[0]
    raw = [struct.unpack_from('<IIQQQQIIQQ', d, shoff + i * ent) for i in range(num)]
    if stridx == 0xffff:
        stridx = raw[0][6]
    base = raw[stridx][4]
    out = []
    for r in raw:
        e = d.index(b'\0', base + r[0])
        out.append(dict(name=d[base + r[0]:e].decode(), off=r[4], size=r[5], link=r[6], info=r[7]))
    return out


def check(path, limit=10):
    d = open(path, 'rb').read()
    secs = sections(d)
    names = {s['name']: i for i, s in enumerate(secs)}
    if '__jump_table' not in names:
        print(f'{path}: no jump table')
        return 0
    jt = secs[names['__jump_table']]
    rel = secs[names['.rela__jump_table']]
    sym = secs[rel['link']]
    strs = secs[sym['link']]['off']
    relocs = {}
    for o in range(rel['off'], rel['off'] + rel['size'], 24):
        r_off, info, add = struct.unpack_from('<QQq', d, o)
        n, _, _, shndx, val, _ = struct.unpack_from('<IBBHQQ', d, sym['off'] + (info >> 32) * 24)
        relocs[r_off] = (shndx, val + add, n)
    bad = 0
    seen = collections.Counter()
    for e in range(0, jt['size'], 16):
        sh, off, _ = relocs[e]
        tsh, toff, _ = relocs[e + 4]
        ksh, koff, kname = relocs[e + 8]
        # the relocation is pc-relative to the field, so the addend carries no offset of its own
        site = secs[sh]['off'] + off
        op = d[site:site + 5]
        # the key relocation's addend holds the entry's flag bits: bit 0 branch, bit 1 "make this a no-op"
        want_nop = bool(koff & 2)
        if op[0] == 0xeb or op[0] == 0xe9:
            have = 'jmp'
        elif op[:2] == NOPS[2][0]:
            have = 'nop2'
        elif op in NOPS[5]:
            have = 'nop5'
        else:
            have = 'other'
        ok = have.startswith('nop') if want_nop else have == 'jmp'
        seen[(want_nop, have)] += 1
        if not ok:
            bad += 1
            if bad <= limit:
                e2 = d.index(b'\0', strs + kname)
                print(f'  BAD site {secs[sh]["name"]}+{off:#x} bytes={op.hex()} have={have} want_nop={want_nop} key={d[strs + kname:e2].decode() or secs[ksh]["name"]}+{koff:#x}')
    print(f'{path}: entries={jt["size"] // 16} bad={bad} ' + ' '.join(f'{"nop" if k[0] else "jmp"}-wanted/{k[1]}={v}' for k, v in sorted(seen.items())))
    return bad


sys.exit(1 if sum(check(p) for p in sys.argv[1:]) else 0)
