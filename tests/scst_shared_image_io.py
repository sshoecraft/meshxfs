#!/usr/bin/env python3
"""scst_shared_image_io.py — on an initiator: does the target keep every write it acknowledged?

  scst_shared_image_io.py <device> <seconds> [threads]

Run by tests/scst_shared_image_write_loss.sh.  Each thread owns a disjoint part of the device and
writes 4 KiB-512 KiB O_DIRECT extents, half of them in-order appends with FUA (O_DSYNC), each 4 KiB block stamped with its own number and a
generation, reading other extents of its part back as it goes.  A block whose write returned
success must read back as that write; one whose write returned an error may hold the old or the
new content.  At the end the whole part is read three times.  Prints one RESULT line:
  lost=   blocks an acknowledged write is missing from, with no error from the read
  steady= those that read back the same wrong bytes all three times at the end
  zero=   lost blocks that read as zeros
The JOURNAL line is the same count in 512-byte sectors, for a region written as a journal is.
  werr= rerr=  writes and reads that returned an error (the kernel's own retries are below this)
"""
import mmap
import os
import random
import struct
import sys
import threading
import time

BLK = 4096
MAXB = 128                      # 512 KiB, the size the journal snapshot's reads reach the target in


def stamp(block, gen):
    return struct.pack("<QQ", block, gen) * (BLK // 16)


class Part(threading.Thread):
    def __init__(self, path, first, count, until, seed):
        super().__init__()
        self.path, self.first, self.count, self.until = path, first, count, until
        self.rng = random.Random(seed)
        self.want = {}          # block -> tuple of generations it may hold
        self.lost, self.steady, self.zero = {}, 0, 0
        self.writes = self.reads = self.werr = self.rerr = 0
        self.failed = None

    def check(self, first, data, note):
        for i in range(len(data) // BLK):
            b = first + i
            ok = self.want.get(b)
            if ok is None:
                continue
            got = data[i * BLK:(i + 1) * BLK]
            if not any(got == stamp(b, g) for g in ok):
                self.lost.setdefault(b, []).append((note, bytes(got)))

    def read(self, fd, buf, first, n, note):
        self.reads += 1
        try:
            got = os.preadv(fd, [memoryview(buf)[:n * BLK]], first * BLK)
        except OSError:
            self.rerr += 1
            return
        self.check(first, bytes(buf[:got]), note)

    def run(self):
        try:
            self.work()
        except Exception as e:          # noqa: BLE001 - reported on the RESULT line
            self.failed = repr(e)

    def work(self):
        fd = os.open(self.path, os.O_RDWR | os.O_DIRECT)
        # a journal's writes carry FUA, which the target may take down another path
        fua = os.open(self.path, os.O_RDWR | os.O_DIRECT | os.O_DSYNC)
        buf = mmap.mmap(-1, MAXB * BLK)
        gen, seq = 0, self.first
        while time.time() < self.until:
            n = self.rng.choice((1, 2, 8, 16, 64, 64, MAXB))
            append = self.rng.random() < 0.5
            if append:                          # as a journal writes: in order, with FUA
                if seq + n > self.first + self.count:
                    seq = self.first
                at = seq
                seq += n
            else:
                at = self.first + self.rng.randrange(self.count - n)
            gen += 1
            data = b"".join(stamp(at + i, gen) for i in range(n))
            buf[:len(data)] = data
            self.writes += 1
            try:
                put = os.pwritev(fua if append else fd, [memoryview(buf)[:len(data)]], at * BLK) // BLK
            except OSError:
                self.werr += 1
                put = 0
            for i in range(n):
                b = at + i
                self.want[b] = (gen,) if i < put else self.want.get(b, ()) + (gen,) if b in self.want else None
                if self.want[b] is None:
                    del self.want[b]
            if self.rng.random() < 0.5:
                self.read(fd, buf, self.first + self.rng.randrange(self.count - MAXB), MAXB, "live")
        os.fsync(fd)
        for again in range(3):
            for at in range(self.first, self.first + self.count, MAXB):
                self.read(fd, buf, at, min(MAXB, self.first + self.count - at), "end%d" % again)
        for seen in self.lost.values():
            end = [d for note, d in seen if note.startswith("end")]
            self.steady += len(end) == 3 and len(set(end)) == 1
            self.zero += any(not d.strip(b"\0") for _, d in seen)
        os.close(fua)
        os.close(fd)


SEC = 512


def sector(number, gen):
    return struct.pack("<QQ", number | 1 << 63, gen) * (SEC // 16)


class Journal:
    """A region written as a journal is: records of 1-64 sectors laid end to end from one cursor,
    several in flight at once, each write with FUA.  A record begins at any 512-byte sector, so two
    records in flight can share one 4 KiB block of the file behind the LUN."""

    def __init__(self, path, first, sectors, until, writers=8):
        self.path, self.first, self.sectors, self.until = path, first, sectors, until
        self.at, self.gen, self.lock = 0, 1, threading.Lock()
        self.want, self.records, self.werr, self.rerr, self.failed = {}, 0, 0, 0, None
        self.threads = [threading.Thread(target=self.guard, args=(i,)) for i in range(writers)]

    def guard(self, i):
        try:
            self.write(random.Random(1000 + i))
        except Exception as e:          # noqa: BLE001 - reported on the RESULT line
            self.failed = repr(e)

    def write(self, rng):
        # JOURNAL_FUA=0: on the image itself, what SCST's async handler does with a FUA write
        fua = 0 if os.environ.get("JOURNAL_FUA") == "0" else os.O_DSYNC
        fd = os.open(self.path, os.O_RDWR | os.O_DIRECT | fua)
        buf = mmap.mmap(-1, 64 * SEC)
        while time.time() < self.until:
            n = rng.randint(1, 64)
            with self.lock:
                if self.at + n > self.sectors:
                    self.at, self.gen = 0, self.gen + 1
                at, gen = self.at, self.gen
                self.at += n
                self.records += 1
            buf[:n * SEC] = b"".join(sector(at + i, gen) for i in range(n))
            try:
                put = os.pwritev(fd, [memoryview(buf)[:n * SEC]], (self.first + at) * SEC) // SEC
            except OSError:
                self.werr += 1
                put = 0
            with self.lock:
                for i in range(n):
                    if i < put:
                        self.want[at + i] = gen
                    else:
                        self.want.pop(at + i, None)
        os.close(fd)

    def check(self):
        """Sectors an acknowledged write is missing from, read three times: {sector: bytes seen}."""
        lost = {}
        fd = os.open(self.path, os.O_RDONLY | os.O_DIRECT)
        buf = mmap.mmap(-1, 64 * SEC)
        for _ in range(3):
            for at in range(0, self.sectors, 64):
                try:
                    got = os.preadv(fd, [buf], (self.first + at) * SEC) // SEC
                except OSError:
                    self.rerr += 1
                    continue
                for i in range(got):
                    gen = self.want.get(at + i)
                    seen = bytes(buf[i * SEC:(i + 1) * SEC])
                    if gen and seen != sector(at + i, gen):
                        lost.setdefault(at + i, []).append(seen)
        os.close(fd)
        return lost


def main():
    path, secs = sys.argv[1], int(sys.argv[2])
    nthr = int(sys.argv[3]) if len(sys.argv) > 3 else 16
    fd = os.open(path, os.O_RDONLY)
    blocks = os.lseek(fd, 0, os.SEEK_END) // BLK
    os.close(fd)
    # the last eighth is the journal; the parts share the rest
    jblocks = blocks // 8
    blocks -= jblocks
    journal = Journal(path, blocks * (BLK // SEC), jblocks * (BLK // SEC), time.time() + secs)
    each = blocks // nthr
    parts = [Part(path, i * each, each, time.time() + secs, i) for i in range(nthr)]
    for p in parts + journal.threads:
        p.start()
    for p in parts + journal.threads:
        p.join()
    jlost = journal.check()
    bad = [p.failed for p in parts if p.failed]
    for p in parts:
        for b, seen in list(p.lost.items())[:3]:
            print("LOST block=%d want_gen=%s seen=%s" % (
                b, p.want.get(b), [(note, struct.unpack("<QQ", d[:16])) for note, d in seen][:4]))
    for n, seen in sorted(jlost.items())[:12]:
        print("JOURNAL_LOST sector=%d in_block=%d want_gen=%d seen=%s same_each_read=%s" % (
            n, n % (BLK // SEC), journal.want[n],
            "zero" if not seen[0].strip(b"\0") else struct.unpack("<QQ", seen[0][:16]), len(set(seen)) == 1))
    print("JOURNAL lost=%d records=%d sectors=%d werr=%d rerr=%d error=%s" % (
        len(jlost), journal.records, len(journal.want), journal.werr, journal.rerr, journal.failed or "none"))
    print("RESULT lost=%d steady=%d zero=%d writes=%d reads=%d werr=%d rerr=%d stamped=%d thread_errors=%s" % (
        sum(len(p.lost) for p in parts), sum(p.steady for p in parts), sum(p.zero for p in parts),
        sum(p.writes for p in parts), sum(p.reads for p in parts), sum(p.werr for p in parts),
        sum(p.rerr for p in parts), sum(len(p.want) for p in parts), bad or "none"))
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
