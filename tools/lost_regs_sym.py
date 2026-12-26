#!/usr/bin/env python3
"""tools/lost_regs_sym.py <registers.txt> <System.map> [--config <kernel config>] [--vmlinux <vmlinux>]

Say what a lost guest's vCPU registers alone show.  Input is the QEMU 'info registers -a' dump that
tools/vm_lost_capture.sh writes (registers.txt) for a guest that stopped answering, and the guest kernel's
System.map (root-only on Ubuntu: pass it as <(sudo cat /boot/System.map-<ver>)).  The guests load mxfs.ko
built on this host, so its vermagic names their kernel.

For each vCPU it prints one LOST_REGS line:
  rip=   RIP symbolized as name+offset once the KASLR slide is known
  stack= where RSP is: a cpu_entry_area exception stack (DF, NMI, DB, MCE; located from the TSS that TR
         names, so a double fault's handler shows as stack=DF), a vmalloc'd stack, or the kernel image
  if=    the interrupt flag (RFL bit 9); hlt= whether QEMU reports the vCPU halted
  cr2=   the last page-fault address, classed GUARD-SHAPED when it lies in the page just below a
         THREAD_SIZE-aligned address in the randomized kernel VA range: the shape of a push past a vmapped
         stack's bottom, which the CPU cannot deliver as #PF and turns into a double fault
         (arch/x86/kernel/traps.c exc_double_fault, handle_stack_overflow).  The dump cannot show that page
         is unmapped; read it together with stack=DF

The slide: x86_64 KASLR moves the kernel image by a multiple of CONFIG_PHYSICAL_ALIGN (from --config,
default 0x200000).  A slide is a candidate when it maps every vCPU's kernel-text RIP into
[_stext, _etext).  With --vmlinux (scripts/extract-vmlinux of the guest's vmlinuz), a candidate must also
put a HLT byte (0xf4) just before every halted vCPU's RIP: a halted vCPU's RIP is the instruction after
its hlt.  Every surviving candidate is printed with the symbols it yields; LOST_REGS lines are printed
only when exactly one survives, and the tool never chooses among several.

Layout constants are the 6.8 x86_64 ones (arch/x86/include/asm/cpu_entry_area.h ESTACKS_MEMBERS:
guard page then stack for DF, NMI, DB, MCE in that order; EXCEPTION_STKSZ 8 KiB without KASAN;
THREAD_SIZE 16 KiB).  The exception stacks start at the page after the TSS, whose size is TR's limit
plus one, rounded up to a page.
"""
import argparse
import bisect
import re
import struct
import sys

PAGE = 0x1000
ESTACK = 0x2000          # EXCEPTION_STKSZ, PAGE_SIZE << 1 without KASAN
THREAD_SIZE = 0x4000     # x86_64 THREAD_SIZE without KASAN
ESTACK_NAMES = ["DF", "NMI", "DB", "MCE"]
# KASLR shuffles the direct map, vmalloc and vmemmap inside one range (arch/x86/mm/kaslr.c, from
# __PAGE_OFFSET_BASE_L4), so an address there is "randomized kernel VA", not provably vmalloc.
VMALLOC_LO = 0xffff888000000000
VMALLOC_HI = 0xfffffe0000000000               # cpu_entry_area starts here


def parse_regs(path):
    cpus = []
    cur = None
    for line in open(path, errors="replace"):
        m = re.match(r"^CPU#(\d+)", line)
        if m:
            cur = {"cpu": int(m.group(1))}
            cpus.append(cur)
            continue
        if cur is None:
            continue
        for k, v in re.findall(r"\b(RIP|RSP|RBP|RFL|CR2|CR3)=([0-9a-fA-F]+)", line):
            cur[k] = int(v, 16)
        m = re.search(r"\bHLT=(\d)", line)
        if m:
            cur["HLT"] = int(m.group(1))
        m = re.match(r"^(TR|GDT)\s*=\s*(?:[0-9a-fA-F]{4}\s+)?([0-9a-fA-F]{16})\s+([0-9a-fA-F]+)", line)
        if m:
            cur[m.group(1) + "_base"] = int(m.group(2), 16)
            cur[m.group(1) + "_limit"] = int(m.group(3), 16)
    return cpus


def load_map(path):
    addrs, names = [], []
    stext = etext = None
    for line in open(path, errors="replace"):
        parts = line.split()
        if len(parts) < 3:
            continue
        try:
            a = int(parts[0], 16)
        except ValueError:
            continue
        if parts[1] in "aAuUwWvV":
            continue
        if parts[2] == "_stext":
            stext = a
        elif parts[2] == "_etext":
            etext = a
        addrs.append(a)
        names.append(parts[2])
    order = sorted(range(len(addrs)), key=lambda i: addrs[i])
    return [addrs[i] for i in order], [names[i] for i in order], stext, etext


def symbolize(addrs, names, a):
    i = bisect.bisect_right(addrs, a) - 1
    if i < 0:
        return "?"
    return "%s+0x%x" % (names[i], a - addrs[i])


def config_align(path):
    if not path:
        return 0x200000
    for line in open(path, errors="replace"):
        m = re.match(r"^CONFIG_PHYSICAL_ALIGN=(0x[0-9a-fA-F]+|\d+)", line)
        if m:
            return int(m.group(1), 0)
    return 0x200000


class Elf:
    def __init__(self, path):
        self.data = open(path, "rb").read()
        d = self.data
        if d[:4] != b"\x7fELF" or d[4] != 2:
            raise ValueError("%s is not an ELF64 file" % path)
        phoff, = struct.unpack_from("<Q", d, 0x20)
        phentsize, phnum = struct.unpack_from("<HH", d, 0x36)
        self.loads = []
        for i in range(phnum):
            off = phoff + i * phentsize
            ptype, = struct.unpack_from("<I", d, off)
            if ptype != 1:
                continue
            p_offset, p_vaddr = struct.unpack_from("<QQ", d, off + 8)
            p_filesz, = struct.unpack_from("<Q", d, off + 32)
            self.loads.append((p_vaddr, p_offset, p_filesz))

    def byte_at(self, va):
        for vaddr, offset, filesz in self.loads:
            if vaddr <= va < vaddr + filesz:
                return self.data[offset + (va - vaddr)]
        return None


def stack_of(c):
    rsp = c.get("RSP")
    if rsp is None:
        return "?"
    trb, trl = c.get("TR_base"), c.get("TR_limit")
    if trb is not None and trl is not None and rsp >= VMALLOC_HI:
        est = trb + ((trl + 1 + PAGE - 1) // PAGE) * PAGE
        for k, name in enumerate(ESTACK_NAMES):
            guard = est + k * (PAGE + ESTACK)
            lo, hi = guard + PAGE, guard + PAGE + ESTACK
            if guard <= rsp < lo:
                return "%s-GUARD" % name
            if lo <= rsp < hi:
                return "%s(top-0x%x)" % (name, hi - rsp)
        return "cpu_entry_area(+0x%x from TSS)" % (rsp - trb)
    if VMALLOC_LO <= rsp < VMALLOC_HI:
        top = (rsp | (THREAD_SIZE - 1)) + 1
        return "kva(top-0x%x if a %d KiB vmapped stack)" % (top - rsp, THREAD_SIZE // 1024)
    if rsp >= 0xffffffff80000000:
        return "kernel-image"
    return "user"


def cr2_class(cr2):
    if cr2 is None:
        return "?"
    if cr2 < 0x0000800000000000:
        return "user"
    if VMALLOC_LO <= cr2 < VMALLOC_HI:
        above = (cr2 | (PAGE - 1)) + 1
        if above % THREAD_SIZE == 0:
            return "GUARD-SHAPED(0x%x below %d KiB-aligned 0x%x)" % (above - cr2, THREAD_SIZE // 1024, above)
        return "kva"
    return "kernel"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("registers")
    ap.add_argument("sysmap")
    ap.add_argument("--config")
    ap.add_argument("--vmlinux")
    a = ap.parse_args()

    cpus = parse_regs(a.registers)
    addrs, names, stext, etext = load_map(a.sysmap)
    if not cpus or stext is None or etext is None:
        print("LOST_REGS_FAIL cpus=%d stext=%s etext=%s" % (len(cpus), stext, etext))
        return 2
    align = config_align(a.config)
    elf = Elf(a.vmlinux) if a.vmlinux else None

    ktext = [c for c in cpus if c.get("RIP", 0) >= 0xffffffff80000000]
    if not ktext:
        print("LOST_REGS_FAIL no vCPU has a kernel-image RIP")
        return 2
    lo_slide = max(c["RIP"] for c in ktext) - etext
    hi_slide = min(c["RIP"] for c in ktext) - stext
    first = -(-lo_slide // align) * align
    cands = []
    s = max(first, 0)
    while s <= hi_slide:
        ok = all(stext <= c["RIP"] - s < etext for c in ktext)
        why = ""
        if ok and elf is not None:
            for c in ktext:
                if c.get("HLT") == 1:
                    b = elf.byte_at(c["RIP"] - s - 1)
                    if b != 0xF4:
                        ok = False
                        why = "cpu%d byte-before-rip=%s" % (c["cpu"], "none" if b is None else "0x%02x" % b)
                        break
        print("LOST_REGS_SLIDE slide=0x%x %s %s" % (s, "KEPT" if ok else "DROPPED", why or " ".join(
            "cpu%d=%s" % (c["cpu"], symbolize(addrs, names, c["RIP"] - s)) for c in ktext)))
        if ok:
            cands.append(s)
        s += align
    print("LOST_REGS_CANDIDATES align=0x%x kept=%d checked_hlt_byte=%s" % (align, len(cands), "yes" if elf else "no"))
    if len(cands) != 1:
        return 1
    slide = cands[0]
    for c in cpus:
        rip = c.get("RIP")
        sym = symbolize(addrs, names, rip - slide) if rip is not None and rip >= 0xffffffff80000000 else "user-or-module"
        rfl = c.get("RFL", 0)
        print("LOST_REGS cpu=%d rip=%s stack=%s if=%d hlt=%s cr2=0x%x(%s) rsp=0x%x" % (
            c["cpu"], sym, stack_of(c), 1 if rfl & 0x200 else 0, c.get("HLT", "?"),
            c.get("CR2", 0), cr2_class(c.get("CR2")), c.get("RSP", 0)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
