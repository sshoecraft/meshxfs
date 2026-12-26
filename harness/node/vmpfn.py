#!/usr/bin/env python3
"""The physical page frames behind a kernel module's code, read from the kernel's own page
tables through /proc/kcore.

A module's code is vmalloc memory: contiguous in the kernel's address space, but each 4 KiB page
is whatever page the allocator had free when the module loaded.  The L2 cache is indexed by
physical address (256 KiB, 8-way, 64-byte lines on clyde's Broadwell: 512 sets, so a page's
colour is its frame number mod 8, and under a guest's 2 MiB host mappings the guest's frame
number keeps those bits), so the same module loaded at the same virtual address can sit
differently in the cache from one load to the next.

  sudo bench/cmpbench/node/vmpfn.py <module>...     one line per module:
      VMPFN <module> text=<address> pages=<n> runs=<n> colors=<c0>/.../<c7> digest=<12 hex>
  sudo bench/cmpbench/node/vmpfn.py -v <module>     the same, then each page's frame number

runs: how many stretches of consecutive frames the pages form (1 = physically contiguous).
digest: over the ordered frame list, so two loads with the same physical layout print the same.
Reads /proc/kallsyms, /proc/vmallocinfo, /sys/module/<module>/sections and /proc/kcore (root;
kernel.kptr_restrict 1 or 0 with CAP_SYSLOG for real addresses).
"""
import hashlib
import struct
import sys

PFN_MASK = 0x000FFFFFFFFFF000
PRESENT, PSE = 0x1, 0x80


class Kcore:
    def __init__(self, path="/proc/kcore"):
        self.f = open(path, "rb")
        h = self.f.read(64)
        if h[:4] != b"\x7fELF" or h[4] != 2:
            raise SystemExit("VMPFN_FAIL /proc/kcore is not a 64-bit ELF")
        phoff, = struct.unpack_from("<Q", h, 32)
        phentsize, phnum = struct.unpack_from("<HH", h, 54)
        self.segs = []
        for i in range(phnum):
            self.f.seek(phoff + i * phentsize)
            p = self.f.read(phentsize)
            ptype, _flags, off, vaddr, _paddr, filesz = struct.unpack_from("<IIQQQQ", p, 0)
            if ptype == 1:                                   # PT_LOAD
                self.segs.append((vaddr, filesz, off))

    def read(self, va, n):
        for vaddr, size, off in self.segs:
            if vaddr <= va and va + n <= vaddr + size:
                self.f.seek(off + va - vaddr)
                return self.f.read(n)
        raise KeyError(hex(va))

    def u64(self, va):
        return struct.unpack("<Q", self.read(va, 8))[0]


def symbol(name):
    for line in open("/proc/kallsyms"):
        p = line.split()
        if len(p) >= 3 and p[2] == name:
            a = int(p[0], 16)
            if a == 0:
                raise SystemExit("VMPFN_FAIL /proc/kallsyms hides addresses (kptr_restrict)")
            return a
    raise SystemExit(f"VMPFN_FAIL no symbol {name}")


def walk(kc, pgd, pob, va):
    """The frame number backing va, or None if it is not mapped (4-level paging)."""
    tab = pgd
    for shift in (39, 30, 21, 12):
        e = kc.u64(tab + 8 * ((va >> shift) & 511))
        if not e & PRESENT:
            return None
        if shift in (30, 21) and e & PSE:                    # 1 GiB or 2 MiB mapping
            base = e & PFN_MASK & ~((1 << shift) - 1)
            return (base + (va & ((1 << shift) - 1))) >> 12
        if shift == 12:
            return (e & PFN_MASK) >> 12
        tab = pob + (e & PFN_MASK)
    return None


def text_area(module):
    """[start, end) of the vmalloc allocation holding the module's .text."""
    t = int(open(f"/sys/module/{module}/sections/.text").read().strip(), 16)
    if t == 0:
        raise SystemExit("VMPFN_FAIL /sys/module sections hide addresses (needs root)")
    for line in open("/proc/vmallocinfo"):
        r = line.split()[0].split("-")
        s, e = int(r[0], 16), int(r[1], 16)
        if s <= t < e:
            return t, e
    raise SystemExit(f"VMPFN_FAIL {module}'s .text {t:#x} is in no /proc/vmallocinfo area "
                     "(hashed pointers: kernel.kptr_restrict 0?)")


def main(argv):
    verbose = "-v" in argv
    mods = [a for a in argv if a != "-v"]
    if not mods:
        raise SystemExit(__doc__)
    kc = Kcore()
    pgd = symbol("init_top_pgt")
    pob = kc.u64(symbol("page_offset_base"))
    for m in mods:
        start, end = text_area(m)
        pfns = []
        va = start
        while va < end:
            pfn = walk(kc, pgd, pob, va)
            if pfn is None:                                  # the area's guard page
                break
            pfns.append(pfn)
            va += 4096
        colors = [0] * 8
        for p in pfns:
            colors[p % 8] += 1
        runs = sum(1 for i, p in enumerate(pfns) if i == 0 or p != pfns[i - 1] + 1)
        digest = hashlib.md5(",".join(f"{p:x}" for p in pfns).encode()).hexdigest()[:12]
        print(f"VMPFN {m} text={start:#x} pages={len(pfns)} runs={runs} "
              f"colors={'/'.join(map(str, colors))} digest={digest}")
        if verbose:
            print(" ".join(f"{p:x}" for p in pfns))


if __name__ == "__main__":
    main(sys.argv[1:])
