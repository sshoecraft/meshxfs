#!/usr/bin/env python3
"""ko_param_default.py — the value a kernel module's variables start with, read
from the .ko itself, before any node loads it.

A module parameter's default is the initial value of the C variable behind it,
which the compiler puts in .data (or .bss when it is zero).  A node's
/sys/module/<m>/parameters/<p> shows only what a loaded module holds now: after
a board's last row has unloaded the module there is nothing to read, and a node
that ran a lap may hold a value the lap set.  This reads the build itself, so a
verification that rests on a default ("this build runs the fix") can be checked
against the very file a queue line just built.

Usage: tools/ko_param_default.py <module.ko> <c-symbol> [<c-symbol> ...]
  Prints one line per symbol, '<symbol>=<value> section=<name> size=<bytes>',
  the value as a signed little-endian integer of the symbol's size (1, 2, 4 or
  8 bytes; a symbol in a NOBITS section such as .bss is 0).  The symbol is the
  C variable's name, not the parameter's: module_param_named(dir_owed_sole,
  mxfs_dir_owed_sole, int, 0644) is read as mxfs_dir_owed_sole.
Exit: 0 when every symbol was found and read; 1 when one was not (its line
  says why); 2 on a usage or file error.

Reads ELF64 little-endian relocatable objects only (what kbuild makes on
x86_64), where a symbol's value is its offset in its own section.  A variable
whose initial value needs a relocation (a pointer) is not what this reads.

Host-load lock: none (tests/lib/host_load_lock.sh hll_lap_mode).  It reads one
.ko file and loads and measures nothing, so a lap queue runs it at once beside
a loaded lap instead of a loaded lap later.
"""
# host_load_lock: none
import struct
import sys

SHT_SYMTAB = 2
SHT_NOBITS = 8
SHN_UNDEF = 0
SHN_LORESERVE = 0xFF00


def cstr(blob, off):
    end = blob.index(b"\0", off)
    return blob[off:end].decode("ascii", "replace")


def sections(blob):
    if blob[:4] != b"\x7fELF" or blob[4] != 2 or blob[5] != 1:
        raise ValueError("not an ELF64 little-endian file")
    shoff = struct.unpack_from("<Q", blob, 0x28)[0]
    shentsize, shnum, shstrndx = struct.unpack_from("<HHH", blob, 0x3A)
    out = []
    for i in range(shnum):
        (name, stype, flags, addr, off, size, link, info, align,
         entsize) = struct.unpack_from("<IIQQQQIIQQ", blob, shoff + i * shentsize)
        out.append({"name_off": name, "type": stype, "off": off, "size": size,
                    "link": link, "entsize": entsize})
    strtab = out[shstrndx]
    for s in out:
        s["name"] = cstr(blob, strtab["off"] + s["name_off"])
    return out


def symbols(blob, secs):
    """{name: (shndx, value, size)} for every defined symbol of .symtab."""
    found = {}
    for s in secs:
        if s["type"] != SHT_SYMTAB:
            continue
        names = secs[s["link"]]
        ent = s["entsize"] or 24
        for k in range(s["size"] // ent):
            name, info, other, shndx, value, size = struct.unpack_from(
                "<IBBHQQ", blob, s["off"] + k * ent)
            if shndx == SHN_UNDEF or shndx >= SHN_LORESERVE or not name:
                continue
            found.setdefault(cstr(blob, names["off"] + name), (shndx, value, size))
    return found


def main(argv):
    if len(argv) < 3:
        sys.stderr.write(__doc__.split("\n\n")[2] + "\n")
        return 2
    try:
        with open(argv[1], "rb") as fh:
            blob = fh.read()
        secs = sections(blob)
    except (OSError, ValueError) as e:
        sys.stderr.write("ko_param_default: %s: %s\n" % (argv[1], e))
        return 2
    syms = symbols(blob, secs)
    rc = 0
    for want in argv[2:]:
        if want not in syms:
            print("%s=NOT_FOUND (no defined symbol of that name in %s)" % (want, argv[1]))
            rc = 1
            continue
        shndx, value, size = syms[want]
        sec = secs[shndx]
        if size not in (1, 2, 4, 8):
            print("%s=UNREADABLE section=%s size=%d (not a 1, 2, 4 or 8 byte integer)"
                  % (want, sec["name"], size))
            rc = 1
            continue
        if sec["type"] == SHT_NOBITS:
            val = 0
        else:
            fmt = {1: "<b", 2: "<h", 4: "<i", 8: "<q"}[size]
            val = struct.unpack_from(fmt, blob, sec["off"] + value)[0]
        print("%s=%d section=%s size=%d" % (want, val, sec["name"], size))
    return rc


if __name__ == "__main__":
    sys.exit(main(sys.argv))
