#!/usr/bin/env python3
"""compress_evidence.py -- gzip large plain-text evidence files in place, losslessly.

The rig's LUN pool, the guest images and /mxfs/evidence share clyde's root
filesystem, and the host preflight refuses every fleet run below 10 GB free.
Uncompressed load logs are the cheap space: two path_failover ops.log files
from 2026-10-04 were 9.1 GB as text and 124 MB gzipped.  Nothing is deleted:
each file is replaced by its .gz only after the .gz is written and verified,
and every reader of a kept log can zcat it.

Usage:
    tools/compress_evidence.py [--min-mb N] [--min-age-min N] [--jobs N] [--slice K/N] [--dry-run] [DIR]

--slice K/N takes only the top-level entries of DIR in slice K of N (sorted
by name, every N-th from the K-th), so a big tree can be compressed in parts,
each under its own bounded hold of tests/lib/host_load_lock.sh exclusive (the
work reads and writes clyde's sda, under every pool LUN and guest image).

DIR defaults to /mxfs/evidence.  Only files over --min-mb (default 100) that
are not already compressed, were not modified in the last --min-age-min
minutes (default 120, so a running row's log is left to its writer), and
whose first 64 KiB is text are touched.  Each
file is compressed with pigz (gzip when pigz is absent) under a timeout of
--timeout seconds (default 300) into <file>.gz.tmp, then tested with
`gzip -t`; a file whose .gz fails the test, or that changed (inode, size,
mtime) while it was being compressed, keeps its original and the temporary
.gz is discarded; only a verified one is renamed to <file>.gz before the
original is removed.  Prints one line per file and a total.
"""
from __future__ import annotations

import argparse
import concurrent.futures
import os
import shutil
import signal
import subprocess
import sys
import time

SKIP_SUFFIXES = (".gz", ".gz.tmp", ".xz", ".zst", ".bz2", ".img", ".ko", ".tar", ".zip")


def is_text(path: str) -> bool:
    with open(path, "rb") as f:
        head = f.read(65536)
    if b"\0" in head:
        return False
    try:
        head.decode("utf-8")
    except UnicodeDecodeError as e:
        # a multibyte character cut at the 64 KiB boundary is still text
        return e.start >= len(head) - 4
    return True


def slice_roots(root: str, k: int, n: int) -> list[str]:
    # the top-level entries of root, sorted by name, every n-th from the k-th
    # (round robin, so one slice is not all of a big producer's run dirs)
    names = sorted(os.listdir(root))
    return [os.path.join(root, x) for i, x in enumerate(names) if i % n == k - 1]


def candidates(root: str, min_bytes: int, min_age_s: int,
               roots: list[str] | None = None) -> list[tuple[int, str]]:
    # a file a running row is still writing must not be swapped for a .gz
    # under its writer: the tail written after the copy would be lost
    newest = time.time() - min_age_s
    found = []
    walks = []
    for r in (roots if roots is not None else [root]):
        if os.path.isdir(r) and not os.path.islink(r):
            walks.extend(os.walk(r))
        elif os.path.isfile(r):
            walks.append((os.path.dirname(r), [], [os.path.basename(r)]))
    for dirpath, _dirs, files in walks:
        for name in files:
            if name.endswith(SKIP_SUFFIXES):
                continue
            path = os.path.join(dirpath, name)
            try:
                st = os.lstat(path)
            except OSError:
                continue
            if not os.path.isfile(path) or os.path.islink(path):
                continue
            if st.st_mtime > newest:
                continue
            if st.st_size >= min_bytes and is_text(path):
                found.append((st.st_size, path))
    return sorted(found, reverse=True)


def identity(path: str) -> tuple[int, int, int]:
    st = os.stat(path)
    return st.st_ino, st.st_size, st.st_mtime_ns


# the temporaries this process is writing, removed if it is told to stop
# (tests/lib/queue_compress.sh runs it under a timeout, which sends TERM)
ACTIVE_TMPS: set[str] = set()


def on_term(signum, _frame):
    for t in list(ACTIVE_TMPS):
        try:
            os.unlink(t)
        except OSError:
            pass
    os._exit(128 + signum)


def open_tmp(tmp: str, timeout: int):
    # created exclusively: a second compressor of the same file (a hand run
    # beside a queue's, overlapping slices) must not share and truncate the
    # first one's stream.  A temporary older than two of its own timeouts is
    # a killed run's and is removed once.
    for attempt in (1, 2):
        try:
            return os.fdopen(os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o644), "wb")
        except FileExistsError:
            try:
                stale = time.time() - os.stat(tmp).st_mtime > 2 * timeout
            except OSError:
                stale = True
            if attempt == 2 or not stale:
                return None
            try:
                os.unlink(tmp)
            except OSError:
                pass
    return None


def compress(path: str, tool: str, timeout: int) -> tuple[str, str]:
    # written under a temporary name and renamed only once verified, so a run
    # killed mid-file leaves no truncated .gz under the name readers look for
    gz = path + ".gz"
    tmp = gz + ".tmp"
    if os.path.exists(gz):
        return path, f"SKIP {gz} already exists"
    try:
        before = identity(path)
    except OSError as e:
        return path, f"FAIL cannot stat: {e}; original kept"
    out = open_tmp(tmp, timeout)
    if out is None:
        return path, f"SKIP {tmp} is another compressor's (not stale)"
    ACTIVE_TMPS.add(tmp)

    def drop(why: str) -> tuple[str, str]:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        ACTIVE_TMPS.discard(tmp)
        return path, f"FAIL {why}; original kept"

    try:
        with out:
            r = subprocess.run([tool, "-c", path], stdout=out, timeout=timeout)
    except subprocess.TimeoutExpired:
        return drop(f"compression exceeded {timeout} s")
    if r.returncode != 0:
        return drop(f"{tool} rc={r.returncode}")
    try:
        t = subprocess.run(["gzip", "-t", tmp], timeout=timeout,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    except subprocess.TimeoutExpired:
        return drop(f"gzip -t exceeded {timeout} s")
    if t.returncode != 0:
        return drop("gzip -t on the result")
    # a writer this tool cannot see (a node writing over NFS, a late row) may
    # have appended while the copy was made: then the .gz is short of the file
    try:
        if identity(path) != before:
            return drop("the file changed while it was being compressed")
    except OSError as e:
        return drop(f"cannot stat after compression: {e}")
    shutil.copystat(path, tmp)
    os.replace(tmp, gz)
    ACTIVE_TMPS.discard(tmp)
    os.unlink(path)
    return path, f"OK {os.path.getsize(gz)} bytes"


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("dir", nargs="?", default="/mxfs/evidence")
    ap.add_argument("--min-mb", type=int, default=100)
    ap.add_argument("--jobs", type=int, default=4)
    ap.add_argument("--timeout", type=int, default=300)
    ap.add_argument("--min-age-min", type=int, default=120,
                    help="skip files modified in the last N minutes (default 120)")
    ap.add_argument("--slice", default="",
                    help="K/N: only the top-level entries of DIR in slice K of N "
                         "(sorted by name, round robin)")
    ap.add_argument("--dry-run", action="store_true")
    a = ap.parse_args()
    signal.signal(signal.SIGTERM, on_term)
    signal.signal(signal.SIGINT, on_term)

    tool = shutil.which("pigz") or shutil.which("gzip")
    if not tool:
        print("no pigz or gzip on PATH", file=sys.stderr)
        return 2
    roots = None
    if a.slice:
        try:
            k, n = (int(x) for x in a.slice.split("/"))
        except ValueError:
            k = n = 0
        if not 1 <= k <= n:
            print(f"--slice {a.slice}: want K/N with 1 <= K <= N", file=sys.stderr)
            return 2
        roots = slice_roots(a.dir, k, n)
    files = candidates(a.dir, a.min_mb * 1024 * 1024, a.min_age_min * 60, roots)
    total = sum(s for s, _ in files)
    print(f"{len(files)} plain-text files over {a.min_mb} MB, {total / 2**30:.1f} GiB")
    if a.dry_run:
        for size, path in files:
            print(f"{size} {path}")
        return 0
    sizes = {p: s for s, p in files}
    failed = 0
    with concurrent.futures.ThreadPoolExecutor(max_workers=a.jobs) as pool:
        for path, verdict in pool.map(lambda sp: compress(sp[1], tool, a.timeout), files):
            print(f"{sizes[path]} {path}: {verdict}")
            failed += verdict.startswith("FAIL")
    st = os.statvfs(a.dir)
    print(f"done: {len(files) - failed} compressed, {failed} failed; "
          f"{st.f_bavail * st.f_frsize / 2**30:.1f} GiB free on {a.dir}'s filesystem")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
