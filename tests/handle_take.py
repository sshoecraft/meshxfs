#!/usr/bin/env python3
"""Print the file handle of each named file, for tests/handle_reopen.py's `open`.

  handle_take.py <handlefile> <path> [<path> ...]
      name_to_handle_at every <path> and write one line per file,
      "<handle type> <handle bytes as hex>", to <handlefile> ("-" = stdout).
      The files are left as they are: not opened, not unlinked.

A handle names an inode number and a generation, so a handle taken on one node
opens on another: `handle_reopen.py open <mountpoint> <handlefile>` there reaches
each file through open_by_handle_at, which on a node that does not have the
inode in core is an untrusted lookup of the number (pal/linux/xfs_export.c).

prints: one handle per line, or raises on the first file that has none.
"""
import ctypes
import ctypes.util
import sys

libc = ctypes.CDLL(ctypes.util.find_library("c"), use_errno=True)
MAX_HANDLE_SZ = 128
AT_FDCWD = -100


class FileHandle(ctypes.Structure):
    _fields_ = [("handle_bytes", ctypes.c_uint),
                ("handle_type", ctypes.c_int),
                ("f_handle", ctypes.c_ubyte * MAX_HANDLE_SZ)]


def take(path):
    fh = FileHandle()
    fh.handle_bytes = MAX_HANDLE_SZ
    mid = ctypes.c_int()
    if libc.name_to_handle_at(AT_FDCWD, path.encode(), ctypes.byref(fh),
                              ctypes.byref(mid), 0) != 0:
        e = ctypes.get_errno()
        raise OSError(e, "name_to_handle_at " + path)
    return "%d %s" % (fh.handle_type, bytes(fh.f_handle[:fh.handle_bytes]).hex())


def main(argv):
    if len(argv) < 3:
        sys.stderr.write(__doc__)
        return 2
    lines = [take(p) for p in argv[2:]]
    text = "\n".join(lines) + "\n"
    if argv[1] == "-":
        sys.stdout.write(text)
    else:
        with open(argv[1], "w") as f:
            f.write(text)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
