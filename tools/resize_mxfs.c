/*
 * resize_mxfs — Grow an MXFS filesystem when the underlying device has expanded
 *
 * On-disk layout:
 *   [MXFS super 4KB] [journal region] [disklock region] [XFS data to end]
 *
 * Growing means extending the last XFS allocation group to the full AG size,
 * then adding new AGs at the end of the XFS data area, as xfs_growfs_data does.
 * The MXFS super, journal, and disklock regions are at fixed offsets at the
 * start of the device and are not moved.  Offline only: the kernel refuses
 * growfs on a cluster volume.
 *
 * Usage: resize_mxfs [-v] [-n] /dev/sdX
 *
 * Steps:
 *   1. Read and validate the MXFS super; get the device size (BLKGETSIZE64)
 *   2. Read the XFS superblock; refuse while any heartbeat slot shows a node
 *      mounted or a journal no mount has replayed
 *   3. Plan: any AG before the last that is short (left by an earlier
 *      resize_mxfs) to agblocks, the last AG toward agblocks, then whole new
 *      AGs and a final one of at least 64 blocks; every AG extension edited in
 *      memory first, so a refusal writes nothing
 *   4. Mark the primary superblock in progress (the kernel will not mount it)
 *   5. Write the extensions, the new AGs, the secondary superblocks and the
 *      MXFS super; count sb_fdblocks from every AGF
 *   6. Write the primary superblock with the new geometry, the mark cleared
 *   An interrupted run leaves the volume unmountable, and a second run
 *   finishes it.
 *
 * Standalone — no libmxfs linkage. Uses POSIX I/O directly.
 *
 * Copyright (c) 2026
 * SPDX-License-Identifier: GPL-2.0
 */

#define _GNU_SOURCE

#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <stdbool.h>
#include <stdarg.h>
#include <ctype.h>                      /* the hardware UUID's digits (THIS MACHINE'S BOOTS) */
#include <string.h>
#include <errno.h>
#include <unistd.h>
#include <fcntl.h>
#include <sys/types.h>
#include <sys/stat.h>
#include <sys/ioctl.h>
#include <sys/file.h>
#include <dirent.h>
#include <linux/fs.h>
#include <linux/pr.h>                   /* the takeover fence's PR keys */
#include <scsi/sg.h>

#include <mxfs/mxfs_super.h>
#include <mxfs/mxfs_common.h>
#include "mxfs_offline.h"           /* PR READ KEYS, the DRBD minor */

/* Version */
#define STRINGIFY2(x) #x
#define STRINGIFY(x)  STRINGIFY2(x)
#define RESIZE_MXFS_VERSION  STRINGIFY(MXFS_VERSION_MAJOR) "." \
                             STRINGIFY(MXFS_VERSION_MINOR) "." \
                             STRINGIFY(MXFS_VERSION_PATCH)

/* MXFS on-disk constants (XFS-derived structures) */
#define MXFS_SB_MAGIC            0x4D585342  /* "MXSB" */
#define MXFS_AGF_MAGIC           0x4D414746  /* "MAGF" */
#define MXFS_AGI_MAGIC           0x4D414749  /* "MAGI" */
#define MXFS_AGFL_MAGIC          0x4D41464C  /* "MAFL" */
#define MXFS_ABTB_CRC_MAGIC           0x4D413342  /* "MA3B" */
#define MXFS_ABTC_CRC_MAGIC           0x4D413343  /* "MA3C" */
#define MXFS_IBT_CRC_MAGIC           0x4D494133  /* "MIA3" */
#define MXFS_FIBT_CRC_MAGIC          0x4D464933  /* "MFI3" */

#define XFS_BLOCKSIZE           4096
#define NULLFSINO               0xFFFFFFFFFFFFFFFFULL

/* Minimum blocks for last AG */
#define MIN_AG_BLOCKS           64

/* The XFS sector size of this volume, which is the logical block size it was
 * formatted for (docs/4kn-support.md): 512, or 4096.  Read from the primary
 * superblock and checked against the envelope and the device before anything
 * is written. */
static uint32_t sectsize = 512;

/* The blocks the four AG header sectors take: 1 at 512 (they share block 0),
 * 4 at 4096 (each its own sector, and a sector is a block). */
static uint32_t hdr_blocks(void)
{
    return (4 * sectsize + XFS_BLOCKSIZE - 1) / XFS_BLOCKSIZE;
}

/* New AG free-space layout: the headers, then the BNO, CNT, INO and FINO
 * roots (blocks 0-4 at 512, 0-7 at 4096); free space starts after them */
static uint32_t new_ag_header_blocks(void)
{
    return hdr_blocks() + 4;
}

/* ─── Software CRC32C (Castagnoli polynomial 0x82F63B78) ─── */

static uint32_t crc32c_table[256];
static bool crc32c_initialized;

static void crc32c_init(void)
{
    uint32_t i, j, crc;

    for (i = 0; i < 256; i++) {
        crc = i;
        for (j = 0; j < 8; j++) {
            if (crc & 1)
                crc = (crc >> 1) ^ 0x82F63B78;
            else
                crc >>= 1;
        }
        crc32c_table[i] = crc;
    }
    crc32c_initialized = true;
}

static uint32_t crc32c(uint32_t crc, const void *data, size_t len)
{
    const uint8_t *p = data;
    size_t i;

    if (!crc32c_initialized)
        crc32c_init();

    for (i = 0; i < len; i++)
        crc = (crc >> 8) ^ crc32c_table[(crc ^ p[i]) & 0xFF];

    return crc;
}

/* ─── Big-endian read helpers ─── */

static uint16_t get_be16(const void *p)
{
    const uint8_t *b = p;
    return (uint16_t)((uint16_t)b[0] << 8 | b[1]);
}

static uint32_t get_be32(const void *p)
{
    const uint8_t *b = p;
    return (uint32_t)b[0] << 24 | (uint32_t)b[1] << 16 |
           (uint32_t)b[2] << 8 | (uint32_t)b[3];
}

static uint64_t get_be64(const void *p)
{
    const uint8_t *b = p;
    return (uint64_t)b[0] << 56 | (uint64_t)b[1] << 48 |
           (uint64_t)b[2] << 40 | (uint64_t)b[3] << 32 |
           (uint64_t)b[4] << 24 | (uint64_t)b[5] << 16 |
           (uint64_t)b[6] << 8 | (uint64_t)b[7];
}

/* ─── Big-endian write helpers ─── */

static void put_be16(void *p, uint16_t v)
{
    uint8_t *b = p;
    b[0] = (uint8_t)(v >> 8);
    b[1] = (uint8_t)(v);
}

static void put_be32(void *p, uint32_t v)
{
    uint8_t *b = p;
    b[0] = (uint8_t)(v >> 24);
    b[1] = (uint8_t)(v >> 16);
    b[2] = (uint8_t)(v >> 8);
    b[3] = (uint8_t)(v);
}

static void put_be64(void *p, uint64_t v)
{
    uint8_t *b = p;
    b[0] = (uint8_t)(v >> 56);
    b[1] = (uint8_t)(v >> 48);
    b[2] = (uint8_t)(v >> 40);
    b[3] = (uint8_t)(v >> 32);
    b[4] = (uint8_t)(v >> 24);
    b[5] = (uint8_t)(v >> 16);
    b[6] = (uint8_t)(v >> 8);
    b[7] = (uint8_t)(v);
}

/* ─── XFS CRC helper ─── */

/*
 * XFS stores CRC as native uint32_t (little-endian on x86).
 * Seed ~0U, with final complement (~crc).
 */
static void xfs_set_crc(void *buf, size_t len, size_t crc_off)
{
    uint32_t *field = (uint32_t *)((uint8_t *)buf + crc_off);
    *field = 0;
    *field = ~crc32c(~0U, buf, len);
}

/* does the stored CRC at crc_off match the buffer (len <= one block)?  Every
 * header and btree block this tool edits is checked first: an edit recomputes
 * the CRC, and would otherwise launder a torn or corrupt block into one the
 * kernel's verifiers accept */
static bool xfs_crc_ok(const void *buf, size_t len, size_t crc_off)
{
    uint8_t tmp[4096];
    uint32_t stored;

    if (len > sizeof(tmp))
        return false;
    memcpy(tmp, buf, len);
    memcpy(&stored, tmp + crc_off, 4);
    memset(tmp + crc_off, 0, 4);
    return (uint32_t)~crc32c(~0U, tmp, len) == stored;
}

/* ─── Helpers ─── */

static bool opt_verbose;
static bool opt_dryrun;
/* -r: finish a run whose mark is on the primary superblock */
static bool opt_resume;
/* the device's SG_IO state, its logical block size: mxfs_off_is_blkdev,
 * mxfs_off_sg, mxfs_off_lbs (tools/mxfs_offline.h) */

/* TEST ONLY: RESIZE_MXFS_TEST_STOP=<stage> ends the run at once at that stage, as
 * an interruption would (tests/resize_offline_check.sh proves a second run then
 * finishes the volume).  Stages: mark (the in-progress mark written), btree1 (an
 * extension's first btree block written, the rest not), btrees (an extension's
 * btree blocks written, its AGF/AGI not), extended (every extension
 * written), newags, secondaries, envelope.  Unset: no effect. */
static void test_stop(const char *stage)
{
    const char *s = getenv("RESIZE_MXFS_TEST_STOP");

    if (s && strcmp(s, stage) == 0) {
        fprintf(stderr, "resize_mxfs: TEST STOP at %s (RESIZE_MXFS_TEST_STOP)\n", stage);
        _exit(3);
    }
}

static void pr_info(const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    vfprintf(stdout, fmt, ap);
    va_end(ap);
}

static void pr_verbose(const char *fmt, ...)
{
    va_list ap;
    if (!opt_verbose)
        return;
    va_start(ap, fmt);
    vfprintf(stdout, fmt, ap);
    va_end(ap);
}

static void pr_err(const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    vfprintf(stderr, fmt, ap);
    va_end(ap);
}

static const char *human_size(uint64_t bytes, char *buf, size_t buflen)
{
    if (bytes >= (uint64_t)1024 * 1024 * 1024)
        snprintf(buf, buflen, "%.2f GiB", (double)bytes / (1024.0 * 1024 * 1024));
    else if (bytes >= 1024 * 1024)
        snprintf(buf, buflen, "%.2f MiB", (double)bytes / (1024.0 * 1024));
    else if (bytes >= 1024)
        snprintf(buf, buflen, "%.2f KiB", (double)bytes / 1024.0);
    else
        snprintf(buf, buflen, "%llu B", (unsigned long long)bytes);
    return buf;
}

/*
 * Read a buffer from fd at the given offset, through this host's descriptor
 * (O_DIRECT on a device).  read_sectors() below is the reader everything uses.
 */
static int read_direct(int fd, uint64_t offset, void *buf, uint64_t len)
{
    void *aligned;
    uint64_t done = 0;
    ssize_t ret;

    if (posix_memalign(&aligned, 4096, len) != 0) {
        pr_err("resize_mxfs: posix_memalign failed for %llu bytes\n",
               (unsigned long long)len);
        return -1;
    }

    while (done < len) {
        uint64_t chunk = len - done;
        if (chunk > 1048576)
            chunk = 1048576;

        ret = pread(fd, (char *)aligned + done, chunk, offset + done);
        if (ret < 0) {
            pr_err("resize_mxfs: pread at offset %llu failed: %s\n",
                   (unsigned long long)(offset + done), strerror(errno));
            free(aligned);
            return -1;
        }
        if (ret == 0) {
            pr_err("resize_mxfs: unexpected EOF at offset %llu\n",
                   (unsigned long long)(offset + done));
            free(aligned);
            return -1;
        }
        done += ret;
    }

    memcpy(buf, aligned, len);
    free(aligned);
    return 0;
}

/* Every read that a write is computed from comes off the platter: on a SCSI
 * device a READ(16) with FUA once the volume's logical block size is known
 * (mxfs_off_lbs): a plain read sees another initiator's last write only on a target
 * that serves no read from a cache that missed it (the SCST pool measured so,
 * tests/xinit_read_coherence_lap.sh), and FUA asks every target for the medium;
 * directly otherwise (plat_read, below). */
/*
 * THE PLAN'S READS, READ AGAIN UNDER THE RESERVATION (D-OFFLINE-RUN-PRE-RESERVATION-
 * WINDOWS-UNSEEN-OUTSIDE-SB-AND-ENVELOPE).  The run plans every extension -- AG
 * headers and free-space btree paths read, edited in memory -- before its mark, and
 * writes those edited blocks after its reservation.  Its second look reads the
 * primary superblock, the heartbeat table and the envelope again, but nothing else
 * the plan was made from, so a writer that takes no claim (a released tool on
 * another node) landing on one of those blocks before the reservation was
 * overwritten by the plan's older image.  Every read_sectors range from the run's
 * start to its second look is recorded (offset, length, CRC32C of what it read);
 * the second look reads each again under the reservation and refuses on any
 * change.  The primary superblock's own sector is this run's mark by then (checked
 * by mark_held): within a recorded range it is compared as the plan read it.
 * RESIZE_MXFS_PLAN_RECHECK=0 is the control: the second look as before.
 */
struct rsz_read_rec {
    uint64_t off, len;
    uint32_t crc;
};
static struct rsz_read_rec *rsz_reads;
static size_t rsz_nreads, rsz_reads_cap;
static bool rsz_reads_on = true;        /* from the run's start to its second look */
static bool rsz_reads_lost;             /* the record could not grow */

static void rsz_read_note(uint64_t off, const void *buf, uint64_t len)
{
    if (!rsz_reads_on || rsz_reads_lost)
        return;
    if (rsz_nreads == rsz_reads_cap) {
        size_t cap = rsz_reads_cap ? rsz_reads_cap * 2 : 256;
        struct rsz_read_rec *n = realloc(rsz_reads, cap * sizeof(*n));

        if (!n) {
            rsz_reads_lost = true;
            return;
        }
        rsz_reads = n;
        rsz_reads_cap = cap;
    }
    rsz_reads[rsz_nreads].off = off;
    rsz_reads[rsz_nreads].len = len;
    rsz_reads[rsz_nreads].crc = crc32c(~0U, buf, len);
    rsz_nreads++;
}

static int read_sectors_raw(int fd, uint64_t offset, void *buf, uint64_t len)
{
    if (mxfs_off_lbs && mxfs_off_is_blkdev && offset % mxfs_off_lbs == 0 && len % mxfs_off_lbs == 0 &&
        len <= 1048576)
        return mxfs_off_plat_read(fd, offset, buf, (uint32_t)len, mxfs_off_lbs);
    return read_direct(fd, offset, buf, len);
}

static int read_sectors(int fd, uint64_t offset, void *buf, uint64_t len)
{
    int rc = read_sectors_raw(fd, offset, buf, len);

    if (rc == 0)
        rsz_read_note(offset, buf, len);
    return rc;
}

/* 0 every recorded range reads as the plan read it; 1 one changed (why says
 * which); 2 one could not be read again, or the record is incomplete.  sb_off and
 * sb_plan: the primary superblock sector's offset and its image as planned
 * (sb_len bytes), patched over the re-read wherever a range covers it */
static int rsz_plan_reads_unchanged(int fd, uint64_t sb_off, const uint8_t *sb_plan,
                                    uint32_t sb_len, char *why, size_t wl)
{
    const char *e = getenv("RESIZE_MXFS_PLAN_RECHECK");
    size_t i, nblk = 0;

    rsz_reads_on = false;
    if (e && !strcmp(e, "0"))
        return 0;
    if (rsz_reads_lost) {
        snprintf(why, wl, "the record of what the plan read is incomplete (out of memory)");
        return 2;
    }
    for (i = 0; i < rsz_nreads; i++) {
        const struct rsz_read_rec *r = &rsz_reads[i];
        uint8_t *b = NULL;
        uint64_t lo, hi;
        int same;

        if (posix_memalign((void **)&b, 4096, r->len) != 0 ||
            read_sectors_raw(fd, r->off, b, r->len) < 0) {
            free(b);
            snprintf(why, wl, "byte %llu (%llu bytes), which the plan read, could not be "
                     "read again", (unsigned long long)r->off, (unsigned long long)r->len);
            return 2;
        }
        lo = r->off > sb_off ? r->off : sb_off;
        hi = r->off + r->len < sb_off + sb_len ? r->off + r->len : sb_off + sb_len;
        if (lo < hi)
            memcpy(b + (lo - r->off), sb_plan + (lo - sb_off), hi - lo);
        same = crc32c(~0U, b, r->len) == r->crc;
        free(b);
        nblk += r->len;
        if (!same) {
            snprintf(why, wl, "byte %llu (%llu bytes) changed since this run planned from "
                     "it (a writer that takes no claim wrote it)",
                     (unsigned long long)r->off, (unsigned long long)r->len);
            return 1;
        }
    }
    pr_verbose("the plan's %zu reads (%zu bytes) read again under the reservation: "
               "unchanged\n", rsz_nreads, nblk);
    return 0;
}

/*
 * THE RUN'S WRITES, READ BACK BEFORE THE COMMIT (D-OFFLINE-TOOL-WRITE-ON-
 * MULTIPATH-OVERTAKEN-BY-A-LATE-REQUEUED-WRITE).  Every 512-byte unit this run
 * writes is kept with the image it last wrote there (a later write of a unit
 * replaces the earlier); after the envelope and before the commit -- while the
 * volume is still marked, so no mount and no other offline writer is on it --
 * each is read back through the platter read, and a unit that differs (an
 * earlier write of it executed late, after the newer one) is reported, written
 * again with the run's image and read back once more.  The primary superblock
 * sector is not read back here: its last write is the commit, a COMPARE AND
 * WRITE from the run's own mark image, which refuses if anything changed it.  A
 * read-back cannot see a write that lands after it: what bounds that within the
 * run is that on SCSI every write is a passthrough that executes at most once
 * (mxfs_off_plat_write), and a failed one stops the run before any later write.
 * RESIZE_MXFS_READBACK=0 is the control.  RESIZE_MXFS_TEST_LATEWRITE=<off>[:<file>]
 * (TEST ONLY) writes, just before the read-back, the 512 bytes of <file> (or the
 * image this run FIRST wrote at byte offset <off>) over that unit, standing in for
 * that late execution.
 */
struct rb_unit {
    uint64_t off;               /* byte offset, a multiple of 512; UINT64_MAX free */
    bool     caw;               /* last written by COMPARE AND WRITE (a heartbeat record a
                                 * settle cleared): a difference is another writer's, never
                                 * a late copy of the run's -- compared, never rewritten */
    uint8_t  last[512];         /* the last image this run wrote there */
};
static struct rb_unit *rb_tab;
static size_t rb_cap, rb_n;
static bool rb_suspend;         /* the read-back's own rewrites are not the run's images */
static bool rb_overflow;        /* a unit could not be kept: the read-back cannot vouch */
static size_t rb_fixed;         /* units the read-back found changed and put right */
static uint64_t rsz_sg_writes, rsz_plain_writes;   /* write_sectors' commands, by kind */

static struct rb_unit *rb_slot(uint64_t off, bool add)
{
    size_t h, i;

    if (add && (rb_n + 1) * 2 > rb_cap) {
        size_t ncap = rb_cap ? rb_cap * 2 : 4096;
        struct rb_unit *nt = malloc(ncap * sizeof(*nt));

        if (!nt)
            return NULL;
        for (i = 0; i < ncap; i++)
            nt[i].off = UINT64_MAX;
        for (i = 0; i < rb_cap; i++) {
            if (rb_tab[i].off == UINT64_MAX)
                continue;
            h = (size_t)(rb_tab[i].off / 512 * 0x9E3779B97F4A7C15ull) & (ncap - 1);
            while (nt[h].off != UINT64_MAX)
                h = (h + 1) & (ncap - 1);
            nt[h] = rb_tab[i];
        }
        free(rb_tab);
        rb_tab = nt;
        rb_cap = ncap;
    }
    if (!rb_cap)
        return NULL;
    h = (size_t)(off / 512 * 0x9E3779B97F4A7C15ull) & (rb_cap - 1);
    while (rb_tab[h].off != UINT64_MAX && rb_tab[h].off != off)
        h = (h + 1) & (rb_cap - 1);
    if (rb_tab[h].off == UINT64_MAX) {
        if (!add)
            return NULL;
        rb_tab[h].off = off;
        rb_n++;
        return &rb_tab[h];
    }
    return &rb_tab[h];
}

static bool rb_on(void)
{
    const char *s = getenv("RESIZE_MXFS_READBACK");

    return !(s && !strcmp(s, "0"));
}

/* note what the run just wrote (whole 512-byte units only: every write is) */
static void rb_note_kind(uint64_t off, const void *buf, uint64_t len, bool caw)
{
    const uint8_t *b = buf;

    /* kept with the read-back off too: the control's test injection needs it */
    if (rb_suspend || off % 512 || len % 512)
        return;
    for (uint64_t u = 0; u < len; u += 512) {
        struct rb_unit *r = rb_slot(off + u, false);

        if (!r) {
            r = rb_slot(off + u, true);
            if (!r) {
                rb_overflow = true;
                return;
            }
        }
        memcpy(r->last, b + u, 512);
        r->caw = caw;
    }
}

static void rb_note(uint64_t off, const void *buf, uint64_t len)
{
    rb_note_kind(off, buf, len, false);
}

static void rb_note_caw(uint64_t off, const void *buf, uint64_t len)
{
    rb_note_kind(off, buf, len, true);
}

static int write_sectors(int fd, uint64_t offset, const void *buf, uint64_t len);
static bool run_exclusion(void);

/* read every unit back; 0 all as written, 1 some differed and were written again
 * (and now read back right), -1 a read failed or a unit still differs */
static int rb_verify(int fd, const char *device, uint64_t skip_off, uint32_t skip_len)
{
    uint32_t blk = mxfs_off_lbs && mxfs_off_lbs > 512 ? mxfs_off_lbs : 512;
    uint8_t *rd;
    size_t bad = 0, fixed = 0, i;
    int rc = 0, rc2;

    if (!rb_n)
        return 0;
    if (blk > 4096) {
        pr_err("resize_mxfs: %s: a %u-byte logical block is beyond the read-back\n", device,
               blk);
        return -1;
    }
    {
        const char *t = getenv("RESIZE_MXFS_TEST_LATEWRITE");
        struct rb_unit *r = t ? rb_slot(strtoull(t, NULL, 0) / 512 * 512, false) : NULL;

        if (t) {
            uint64_t o = strtoull(t, NULL, 0) / 512 * 512;
            uint64_t bo = o / blk * blk;
            uint8_t img[4096] __attribute__((aligned(4096)));
            uint8_t late[512];
            const char *file = strchr(t, ':');
            bool have = false;

            /* TEST ONLY: the late execution of an earlier write of this unit,
             * written the ordinary way (a write around the passthrough, as the dead
             * path's queued command would be), inside the block it lives in: the
             * file's 512 bytes, else the run's own first image of the unit */
            if (file) {
                FILE *f = fopen(file + 1, "rb");

                have = f && fread(late, 1, 512, f) == 512;
                if (f)
                    fclose(f);
            }
            if (!r || !have || mxfs_off_plat_read(fd, bo, img, blk, blk) < 0)
                pr_err("resize_mxfs: TEST LATEWRITE at %llu: no such unit written, no "
                       "image, or unreadable; not injected\n", (unsigned long long)o);
            else {
                memcpy(img + (o - bo), late, 512);
                if (pwrite(fd, img, blk, (off_t)bo) == (ssize_t)blk && fsync(fd) == 0) {
                    (void)ioctl(fd, BLKFLSBUF, 0);
                    pr_info("resize_mxfs: TEST LATEWRITE: an earlier image written back "
                            "over the unit at %llu\n", (unsigned long long)o);
                } else
                    pr_err("resize_mxfs: TEST LATEWRITE at %llu failed\n",
                           (unsigned long long)o);
            }
        }
    }
    if (!rb_on()) {
        pr_info("resize_mxfs: the read-back is off (RESIZE_MXFS_READBACK=0): %zu units this "
                "run wrote not read back (writes: %llu passthrough, %llu ordinary)\n", rb_n,
                (unsigned long long)rsz_sg_writes, (unsigned long long)rsz_plain_writes);
        return 0;
    }
    if (rb_overflow) {
        pr_err("resize_mxfs: %s: the run could not keep every unit it wrote (no memory); "
               "the read-back cannot vouch for them\n", device);
        return -1;
    }
    if (posix_memalign((void **)&rd, 4096, blk) != 0)
        return -1;
    for (i = 0; i < rb_cap; i++) {
        struct rb_unit *r = &rb_tab[i];
        uint64_t bo;

        if (r->off == UINT64_MAX)
            continue;
        /* the primary superblock sector: the commit's COMPARE AND WRITE vouches */
        if (r->off >= skip_off && r->off < skip_off + skip_len)
            continue;
        bo = r->off / blk * blk;
        if (read_sectors(fd, bo, rd, blk) < 0) {
            pr_err("resize_mxfs: %s: reading back what this run wrote at %llu failed\n",
                   device, (unsigned long long)r->off);
            rc = -1;
            continue;
        }
        if (memcmp(rd + (r->off - bo), r->last, 512) == 0)
            continue;
        bad++;
        if (r->caw) {
            /* a unit the run last wrote by COMPARE AND WRITE cannot be reverted by
             * a late copy of its own write: another writer changed it.  Never
             * rewritten (it may be that writer's claim) */
            pr_err("resize_mxfs: %s: the 512 bytes at %llu, which this run last wrote by "
                   "COMPARE AND WRITE, have been changed by another writer; not committed\n",
                   device, (unsigned long long)r->off);
            free(rd);
            return -1;
        }
        pr_err("resize_mxfs: %s: LATE WRITE: the 512 bytes at %llu are not what this run "
               "last wrote there (an earlier write of them landed after it); writing them "
               "again\n", device, (unsigned long long)r->off);
        /* the block rebuilt from what this run last wrote in each of its units
         * (a unit it never wrote keeps what the platter holds) */
        for (uint64_t u = 0; u < blk; u += 512) {
            struct rb_unit *o = rb_slot(bo + u, false);

            /* never the primary superblock sector (it keeps the platter's, marked),
             * nor a unit last written by COMPARE AND WRITE (another writer's now?) */
            if (o && !o->caw && !(bo + u >= skip_off && bo + u < skip_off + skip_len))
                memcpy(rd + u, o->last, 512);
        }
        rb_suspend = true;
        rc2 = write_sectors(fd, bo, rd, blk);
        rb_suspend = false;
        if (rc2 < 0 || read_sectors(fd, bo, rd, blk) < 0 ||
            memcmp(rd + (r->off - bo), r->last, 512) != 0) {
            /* a rewrite whose outcome is unknown: nothing more is written */
            pr_err("resize_mxfs: %s: the unit at %llu could not be put right; nothing more "
                   "is written\n", device, (unsigned long long)r->off);
            free(rd);
            return -1;
        }
        fixed++;
    }
    rb_fixed = fixed;
    free(rd);
    pr_info("resize_mxfs: read back %zu units this run wrote: %zu differed, %zu written "
            "again (writes: %llu passthrough, %llu ordinary)\n", rb_n, bad, fixed,
            (unsigned long long)rsz_sg_writes, (unsigned long long)rsz_plain_writes);
    return rc < 0 ? -1 : bad ? 1 : 0;
}

/*
 * Write a buffer to fd at the given offset.
 * Uses pwrite with aligned memory for O_DIRECT compatibility.
 */
static int write_sectors(int fd, uint64_t offset, const void *buf, uint64_t len)
{
    void *aligned;
    ssize_t ret;
    uint64_t done = 0;

    if (opt_dryrun)
        return 0;

    /* this run's DRBD fence still standing (tools/mxfs_offline.h THE DRBD RUN FENCE):
     * every write checks it first, as a claim's and mkfs's writes do -- one read of
     * /proc/drbd, nothing when no fence is held */
    if (mxfs_off_drbd_fence_check(fd, "resize_mxfs", "the device") != 0)
        return -1;

    if (posix_memalign(&aligned, 4096, len) != 0) {
        pr_err("resize_mxfs: posix_memalign failed for %llu bytes\n",
               (unsigned long long)len);
        return -1;
    }

    memcpy(aligned, buf, len);

    while (done < len) {
        uint64_t chunk = len - done;
        if (chunk > 1048576)
            chunk = 1048576;

        /* on a SCSI device every write is a passthrough WRITE(16), which
         * dm-multipath never requeues onto a second path: a block this run writes
         * twice can then not be reverted by a late copy of its earlier write
         * (mxfs_off_plat_write; D-OFFLINE-TOOL-WRITE-ON-MULTIPATH-OVERTAKEN-BY-A-
         * LATE-REQUEUED-WRITE).  RESIZE_MXFS_SG_WRITES=0 is the control: the
         * ordinary write, as before.  Only once the run's block-0 identity probe
         * ran (run_exclusion): a passthrough on a partition addresses the whole
         * LUN.  64 KiB a command: within the smallest max_hw_sectors a path may
         * have (sg_io refuses a longer transfer with EIO, before sending it) */
        if (run_exclusion() &&
            !(getenv("RESIZE_MXFS_SG_WRITES") && !strcmp(getenv("RESIZE_MXFS_SG_WRITES"), "0"))) {
            uint64_t sgc = chunk > 65536 ? 65536 : chunk;
            int src = mxfs_off_plat_write(fd, offset + done, (char *)aligned + done,
                                          (uint32_t)sgc, mxfs_off_lbs);

            if (src == 0) {
                done += sgc;
                rsz_sg_writes++;
                continue;
            }
            if (src == -4) {
                pr_err("resize_mxfs: RESERVATION CONFLICT on the passthrough write at offset "
                       "%llu: an initiator registered on the LUN and reserved it since this "
                       "run looked (a node mounting); that write was not made, nothing more "
                       "is written\n", (unsigned long long)(offset + done));
                free(aligned);
                return -1;
            }
            if (src == -1) {
                pr_err("resize_mxfs: the passthrough write of %llu bytes at offset %llu "
                       "failed, its outcome unknown; nothing more is written.  The volume "
                       "stays marked: when no resize_mxfs runs on any node, run "
                       "resize_mxfs -r to finish it\n", (unsigned long long)sgc,
                       (unsigned long long)(offset + done));
                free(aligned);
                return -1;
            }
            /* -2: not a SCSI device here (DRBD, a file, a loop): the ordinary write */
        }

        ret = pwrite(fd, (char *)aligned + done, chunk, offset + done);
        if (ret < 0) {
            pr_err("resize_mxfs: pwrite at offset %llu failed: %s\n",
                   (unsigned long long)(offset + done), strerror(errno));
            /* RESERVATION CONFLICT (the block layer's EBADE): an initiator that
             * registered and reserved the LUN since this run's looks */
            if (errno == EBADE)
                pr_err("resize_mxfs: RESERVATION CONFLICT: a node registered on the LUN "
                       "and reserved it since this run looked; it writes nothing more\n");
            free(aligned);
            return -1;
        }
        done += ret;
        rsz_plain_writes++;
    }

    free(aligned);
    rb_note(offset, buf, len);
    return 0;
}

/* ─── XFS superblock field read/write ─── */

/*
 * Parsed XFS superblock fields needed for resize.
 */
struct xfs_sb_info {
    uint32_t magic;
    uint32_t blocksize;
    uint64_t dblocks;
    uint8_t  uuid[16];
    uint64_t logstart;
    uint64_t rootino;
    uint64_t rbmino;
    uint64_t rsumino;
    uint32_t agblocks;
    uint32_t agcount;
    uint32_t logblocks;
    uint16_t versionnum;
    uint8_t  blocklog;
    uint8_t  sectlog;
    uint8_t  inodelog;
    uint8_t  inopblog;
    uint8_t  agblklog;
    uint8_t  imax_pct;
    uint64_t icount;
    uint64_t ifree;
    uint64_t fdblocks;
    uint32_t inoalignmt;
    uint8_t  dirblklog;
    uint32_t logsunit;
    uint32_t features2;
    uint32_t bad_features2;
    uint32_t feat_compat;
    uint32_t feat_ro_compat;
    uint32_t feat_incompat;
    uint32_t feat_log_incompat;
    uint32_t spino_align;
    uint16_t sectsize;
    uint16_t inodesize;
    uint16_t inopblock;
    uint8_t  logsectlog;    /* 0 at 512; the sector's log2 on a larger one */
    uint16_t logsectsize;
};

/*
 * Parse XFS superblock from its raw sector buffer.
 */
static void parse_xfs_sb(const uint8_t *sec, struct xfs_sb_info *sb)
{
    sb->magic       = get_be32(sec + 0);
    sb->blocksize   = get_be32(sec + 4);
    sb->dblocks     = get_be64(sec + 8);
    memcpy(sb->uuid, sec + 32, 16);
    sb->logstart    = get_be64(sec + 48);
    sb->rootino     = get_be64(sec + 56);
    sb->rbmino      = get_be64(sec + 64);
    sb->rsumino     = get_be64(sec + 72);
    sb->agblocks    = get_be32(sec + 84);
    sb->agcount     = get_be32(sec + 88);
    sb->logblocks   = get_be32(sec + 96);
    sb->versionnum  = get_be16(sec + 100);
    sb->sectsize    = get_be16(sec + 102);
    sb->inodesize   = get_be16(sec + 104);
    sb->inopblock   = get_be16(sec + 106);
    sb->blocklog    = sec[120];
    sb->sectlog     = sec[121];
    sb->inodelog    = sec[122];
    sb->inopblog    = sec[123];
    sb->agblklog    = sec[124];
    sb->imax_pct    = sec[127];
    sb->icount      = get_be64(sec + 128);
    sb->ifree       = get_be64(sec + 136);
    sb->fdblocks    = get_be64(sec + 144);
    sb->inoalignmt  = get_be32(sec + 180);
    sb->dirblklog   = sec[192];
    sb->logsectlog  = sec[193];
    sb->logsectsize = get_be16(sec + 194);
    sb->logsunit    = get_be32(sec + 196);
    sb->features2   = get_be32(sec + 200);
    sb->bad_features2 = get_be32(sec + 204);
    sb->feat_compat = get_be32(sec + 208);
    sb->feat_ro_compat = get_be32(sec + 212);
    sb->feat_incompat = get_be32(sec + 216);
    sb->feat_log_incompat = get_be32(sec + 220);
    sb->spino_align = get_be32(sec + 228);
}

/*
 * The primary superblock sector as this run read it off the platter (step 4: its
 * CRC checked, and with the run exclusion the very image the mark's COMPARE AND
 * WRITE compared against after the second look), the base every superblock this
 * run writes is built from.  NULL until then.
 */
static const uint8_t *sb_base_img;

/* TEST ONLY: RESIZE_MXFS_SB_FROM_IMAGE=0 builds every superblock from the parsed
 * fields alone, as before, which writes the label, sb_lsn and every other field
 * it does not parse as a constant: the same-build control of
 * D-RESIZE-MXFS-COMMIT-ZEROES-QUOTA-INODES-STRIPE-GEOMETRY-AND-META-UUID.  Unset or
 * any other value: from the platter's image (build_sb_from_image). */
static bool sb_from_image(void)
{
    const char *s = getenv("RESIZE_MXFS_SB_FROM_IMAGE");

    return !(s && strcmp(s, "0") == 0);
}

/*
 * A superblock sector built from the platter's primary (sb_base_img), changing only
 * what a grow changes: sb_dblocks, sb_agcount and sb_fdblocks (recounted from the
 * AGFs), sb_inprogress, and the CRC.  Every other byte is the volume's own: the
 * label (sb_fname, which mxfs_admin -L writes into every copy), sb_lsn, the quota
 * inodes and flags, the stripe unit and width, sb_meta_uuid, the feature words,
 * and whatever a later format adds.  sb_lsn stays the primary's: a grow is not a
 * logged change, and log recovery replays a logged superblock buffer only when
 * the buffer is newer than the sector's sb_lsn (xlog_recover_get_buf_lsn), so
 * keeping it keeps every replay decision the volume had (0 would make any logged
 * superblock image newer than the grown one).
 *
 * The primary also has the offline-tool owner record (384..495) cleared: the
 * commit clears the mark, and every rebuild that clears a mark zeroes its owner.
 * Its run generation (496..511) is kept, and the commit moves it on.
 *
 * A secondary is the same image with what a secondary carries instead (as
 * mkfs_mxfs writes them): inprogress 1, sb_icount and sb_ifree 0, sb_rootino,
 * sb_rbmino and sb_rsumino NULLFSINO, and no owner record or run generation
 * (384..511 zero: those belong to the primary's mark).  It is built from the
 * primary rather than from the secondary it replaces, because every copy must
 * carry the grown geometry and the primary's identity fields (label, features,
 * sb_lsn and the quota fields, as XFS's own growfs copies its in-core superblock
 * into every secondary), and an old AG's copy was written by mkfs or an earlier
 * grow and may be older than the primary.  A secondary's counters are the
 * exception: a new AG's copy is written (write_new_ag) before sb_fdblocks is
 * recounted from the AGFs and keeps the earlier count; nothing reads a
 * secondary's counters back (the kernel and chk_mxfs take the primary's).
 */
static void build_sb_from_image(uint8_t *sec, const struct xfs_sb_info *sb,
                                bool primary)
{
    memcpy(sec, sb_base_img, sectsize);
    put_be64(sec + 8, sb->dblocks);
    put_be32(sec + 88, sb->agcount);
    put_be64(sec + 144, sb->fdblocks);
    sec[126] = primary ? 0 : 1;     /* inprogress */
    memset(sec + MXFS_OFF_OWNER_OFF, 0, MXFS_OFF_GEN_OFF - MXFS_OFF_OWNER_OFF);
    if (!primary) {
        put_be64(sec + 56, NULLFSINO);  /* rootino */
        put_be64(sec + 64, NULLFSINO);  /* rbmino */
        put_be64(sec + 72, NULLFSINO);  /* rsumino */
        put_be64(sec + 128, 0);         /* icount */
        put_be64(sec + 136, 0);         /* ifree */
        memset(sec + MXFS_OFF_GEN_OFF, 0, sizeof(struct mxfs_off_gen));
    }
    xfs_set_crc(sec, sectsize, 224);    /* over the whole sector */
}

/*
 * Write the full XFS superblock sector (sectsize bytes): from the platter's
 * primary (build_sb_from_image) once step 4 has read it, else -- and under the
 * test-only RESIZE_MXFS_SB_FROM_IMAGE=0 -- from parsed fields alone.
 * Used for the primary SB and every secondary SB copy.
 *
 * For secondary SBs: inprogress=1, icount/ifree=0,
 * rootino/rbmino/rsumino=NULLFSINO.
 */
static void build_xfs_sb_sector(uint8_t *sec, const struct xfs_sb_info *sb,
                                bool primary)
{
    if (sb_base_img && sb_from_image()) {
        build_sb_from_image(sec, sb, primary);
        return;
    }
    memset(sec, 0, sectsize);

    put_be32(sec + 0, MXFS_SB_MAGIC);
    put_be32(sec + 4, sb->blocksize);
    put_be64(sec + 8, sb->dblocks);
    /* rblocks[16], rextents[24] = 0 */
    memcpy(sec + 32, sb->uuid, 16);
    put_be64(sec + 48, sb->logstart);
    put_be64(sec + 56, primary ? sb->rootino : NULLFSINO);
    put_be64(sec + 64, primary ? sb->rbmino : NULLFSINO);
    put_be64(sec + 72, primary ? sb->rsumino : NULLFSINO);
    put_be32(sec + 80, 1); /* rextsize */
    put_be32(sec + 84, sb->agblocks);
    put_be32(sec + 88, sb->agcount);
    /* rbmblocks[92] = 0 */
    put_be32(sec + 96, sb->logblocks);
    put_be16(sec + 100, sb->versionnum);
    put_be16(sec + 102, sb->sectsize);
    put_be16(sec + 104, sb->inodesize);
    put_be16(sec + 106, sb->inopblock);
    /* fname[108] = 0, 12 bytes */
    sec[120] = sb->blocklog;
    sec[121] = sb->sectlog;
    sec[122] = sb->inodelog;
    sec[123] = sb->inopblog;
    sec[124] = sb->agblklog;
    sec[125] = 0;  /* rextslog */
    sec[126] = primary ? 0 : 1;  /* inprogress */
    sec[127] = sb->imax_pct;
    put_be64(sec + 128, primary ? sb->icount : 0);
    put_be64(sec + 136, primary ? sb->ifree : 0);
    put_be64(sec + 144, sb->fdblocks);
    /* frextents[152] = 0 */
    put_be64(sec + 160, NULLFSINO);  /* uquotino */
    put_be64(sec + 168, NULLFSINO);  /* gquotino */
    put_be16(sec + 176, 0);  /* qflags */
    sec[178] = 0;  /* flags */
    sec[179] = 0;  /* shared_vn */
    put_be32(sec + 180, sb->inoalignmt);
    put_be32(sec + 184, 0);  /* unit */
    put_be32(sec + 188, 0);  /* width */
    sec[192] = sb->dirblklog;
    /* the log sector as formatted: 0 at 512, the sector size on a larger one
     * (writing 0 there would leave XFS_SB_VERSION_SECTORBIT with no log
     * sector, which the kernel refuses) */
    sec[193] = sb->logsectlog;
    put_be16(sec + 194, sb->logsectsize);
    put_be32(sec + 196, sb->logsunit);
    put_be32(sec + 200, sb->features2);
    put_be32(sec + 204, sb->bad_features2);
    put_be32(sec + 208, sb->feat_compat);
    put_be32(sec + 212, sb->feat_ro_compat);
    put_be32(sec + 216, sb->feat_incompat);
    put_be32(sec + 220, sb->feat_log_incompat);
    /* crc at 224 — computed below */
    put_be32(sec + 228, sb->spino_align);
    put_be64(sec + 232, NULLFSINO);  /* pquotino */
    put_be64(sec + 240, 0);  /* lsn */
    /* meta_uuid[248] = 0 */

    xfs_set_crc(sec, sectsize, 224);    /* over the whole sector */
}

/* ─── New AG structure writers ─── */

/*
 * Write the AGF sector (sectsize bytes) for a new AG.
 */
static void write_agf_sector(uint8_t *sec, uint32_t agno, uint32_t aglen,
                              uint32_t freeblks, const uint8_t *uuid)
{
    uint32_t h = hdr_blocks();

    memset(sec, 0, sectsize);

    put_be32(sec + 0x00, MXFS_AGF_MAGIC);
    put_be32(sec + 0x04, 1);          /* versionnum */
    put_be32(sec + 0x08, agno);       /* seqno */
    put_be32(sec + 0x0C, aglen);      /* length */
    put_be32(sec + 0x10, h);          /* roots[0] = bnoroot, after the headers */
    put_be32(sec + 0x14, h + 1);      /* roots[1] = cntroot */
    put_be32(sec + 0x18, 0);          /* roots[2] = rmaproot (disabled) */
    put_be32(sec + 0x1C, 1);          /* levels[0] = bnolevel */
    put_be32(sec + 0x20, 1);          /* levels[1] = cntlevel */
    put_be32(sec + 0x24, 0);          /* levels[2] = rmaplevel */

    /* An empty AGFL, as the kernel's own new-AG init writes it
     * (xfs_agfblock_init): flfirst one past fllast.  xfs_alloc_put_freelist
     * advances fllast before it stores, so the first block goes to slot 1 and
     * the active range [flfirst, fllast] always counts flcount.  flfirst=0 with
     * fllast=0 put the first four blocks in slots 1-4 with flfirst still 0: an
     * active range of 5 against a count of 4, which xfs_agfl_needs_reset calls
     * corrupt on the AGF's next read ('Reset corrupted AGFL on AG 6. 4 blocks
     * leaked', lapq_rgf1 laps 8-9, on an AG this tool wrote). */
    put_be32(sec + 0x28, 1);          /* flfirst */
    put_be32(sec + 0x2C, 0);          /* fllast */
    put_be32(sec + 0x30, 0);          /* flcount */

    put_be32(sec + 0x34, freeblks);   /* freeblks */
    put_be32(sec + 0x38, freeblks);   /* longest */
    put_be32(sec + 0x3C, 0);          /* btreeblks */

    memcpy(sec + 0x40, uuid, 16);     /* uuid */

    /* spare64, lsn = 0 (already zeroed by memset) */

    xfs_set_crc(sec, sectsize, 0xD8);    /* crc, over the whole sector */
}

/*
 * Write the AGI sector (sectsize bytes) for a new AG (no allocated inodes).
 */
static void write_agi_sector(uint8_t *sec, uint32_t agno, uint32_t aglen,
                              const uint8_t *uuid)
{
    uint32_t h = hdr_blocks();
    int i;

    memset(sec, 0, sectsize);

    put_be32(sec + 0x00, MXFS_AGI_MAGIC);
    put_be32(sec + 0x04, 1);             /* versionnum */
    put_be32(sec + 0x08, agno);          /* seqno */
    put_be32(sec + 0x0C, aglen);         /* length */
    put_be32(sec + 0x10, 0);             /* count = 0 (no inodes) */
    put_be32(sec + 0x14, h + 2);         /* root = inobt, two after the headers */
    put_be32(sec + 0x18, 1);             /* level = 1 */
    put_be32(sec + 0x1C, 0);             /* freecount = 0 */
    put_be32(sec + 0x20, 0xFFFFFFFF);    /* newino = NULLAGINO */
    put_be32(sec + 0x24, 0xFFFFFFFF);    /* dirino = NULLAGINO */

    /* unlinked[64] = all 0xFFFFFFFF */
    for (i = 0; i < 64; i++)
        put_be32(sec + 0x28 + i * 4, 0xFFFFFFFF);

    memcpy(sec + 0x128, uuid, 16);      /* uuid */

    /* finobt fields */
    put_be32(sec + 0x148, h + 3);       /* free_root = finobt, after the inobt's */
    put_be32(sec + 0x14C, 1);           /* free_level = 1 */

    xfs_set_crc(sec, sectsize, 0x138);   /* crc, over the whole sector */
}

/*
 * Write the AGFL sector (sectsize bytes) for a new AG (empty free list).
 */
static void write_agfl_sector(uint8_t *sec, uint32_t agno, const uint8_t *uuid)
{
    /* the sector holds (sectsize - 36) / 4 entries: 119 at 512, 1015 at 4096 */
    int nbno = (int)((sectsize - 0x24) / 4);
    int i;

    memset(sec, 0, sectsize);

    put_be32(sec + 0x00, MXFS_AGFL_MAGIC);
    put_be32(sec + 0x04, agno);          /* seqno */
    memcpy(sec + 0x08, uuid, 16);        /* uuid */
    /* lsn[0x18] = 0 */
    /* crc at 0x20 — computed below */

    /* All AGFL entries = 0xFFFFFFFF (NULLAGBLOCK) */
    for (i = 0; i < nbno; i++)
        put_be32(sec + 0x24 + i * 4, 0xFFFFFFFF);

    xfs_set_crc(sec, sectsize, 0x20);    /* crc, over the whole sector */
}

/*
 * Write a V5 short-form btree block (4096 bytes).
 * Matches mkfs_mxfs.c write_btree_block() layout exactly.
 */
static void write_btree_block(uint8_t *blk, uint32_t magic,
                               uint32_t agno, uint64_t blkno_abs,
                               uint16_t numrecs,
                               const uint8_t *rec_data, size_t rec_len,
                               const uint8_t *uuid)
{
    memset(blk, 0, XFS_BLOCKSIZE);

    /* V5 short-form btree header */
    put_be32(blk + 0x00, magic);              /* magic */
    put_be16(blk + 0x04, 0);                  /* level = 0 (leaf) */
    put_be16(blk + 0x06, numrecs);            /* numrecs */
    put_be32(blk + 0x08, 0xFFFFFFFF);         /* leftsib = null */
    put_be32(blk + 0x0C, 0xFFFFFFFF);         /* rightsib = null */
    put_be64(blk + 0x10, blkno_abs * 8);      /* blkno in 512B sectors */
    /* lsn[0x18] = 0 */
    memcpy(blk + 0x20, uuid, 16);             /* uuid */
    put_be32(blk + 0x30, agno);               /* owner */

    /* records at 0x38 */
    if (numrecs > 0 && rec_data && rec_len > 0)
        memcpy(blk + 0x38, rec_data, rec_len);

    xfs_set_crc(blk, XFS_BLOCKSIZE, 0x34);    /* crc */
}

/*
 * Write all structures for one new AG.
 *
 * fd:              file descriptor
 * agno:            AG number
 * aglen:           number of blocks in this AG
 * agblocks_std:    standard agblocks (for SB copies)
 * xfs_data_offset: byte offset of XFS data start on device
 * sb:              parsed XFS superblock (with updated fields for new geometry)
 * uuid:            filesystem UUID
 */
static int write_new_ag(int fd, uint32_t agno, uint32_t aglen,
                         uint64_t xfs_data_offset,
                         const struct xfs_sb_info *sb,
                         const uint8_t *uuid)
{
    uint8_t *block, *hdr;
    uint32_t h = hdr_blocks();
    uint64_t ag_byte_offset;
    uint32_t free_start;
    uint32_t freeblks;
    uint8_t rec[8];

    block = calloc(1, XFS_BLOCKSIZE);
    hdr = calloc(h, XFS_BLOCKSIZE);
    if (!block || !hdr) {
        pr_err("resize_mxfs: failed to allocate AG buffer\n");
        free(block);
        free(hdr);
        return -1;
    }

    ag_byte_offset = xfs_data_offset +
                     (uint64_t)agno * sb->agblocks * XFS_BLOCKSIZE;

    /* Free space starts after header blocks */
    free_start = new_ag_header_blocks();
    freeblks = aglen - new_ag_header_blocks();

    pr_verbose("  AG %u: offset=%llu aglen=%u free_start=%u freeblks=%u\n",
               agno, (unsigned long long)ag_byte_offset, aglen,
               free_start, freeblks);

    /* The headers: SB + AGF + AGI + AGFL, a sector each (four sectors in
     * block 0 at 512; blocks 0-3 at 4096) */
    memset(hdr, 0, (size_t)h * XFS_BLOCKSIZE);

    /* SB sector (secondary copy) */
    build_xfs_sb_sector(hdr + 0, sb, false);

    /* AGF sector */
    write_agf_sector(hdr + sectsize, agno, aglen, freeblks, uuid);

    /* AGI sector */
    write_agi_sector(hdr + 2 * sectsize, agno, aglen, uuid);

    /* AGFL sector */
    write_agfl_sector(hdr + 3 * sectsize, agno, uuid);

    if (write_sectors(fd, ag_byte_offset, hdr, (uint64_t)h * XFS_BLOCKSIZE) < 0)
        goto fail;

    /* Block h: BNO btree root — one record for all free space */
    memset(rec, 0, sizeof(rec));
    put_be32(rec + 0, free_start);  /* startblock */
    put_be32(rec + 4, freeblks);    /* blockcount */

    write_btree_block(block, MXFS_ABTB_CRC_MAGIC, agno,
                      (uint64_t)agno * sb->agblocks + h,
                      1, rec, 8, uuid);

    if (write_sectors(fd, ag_byte_offset + (uint64_t)h * XFS_BLOCKSIZE, block,
                      XFS_BLOCKSIZE) < 0)
        goto fail;

    /* Block h + 1: CNT btree root — same single free extent record */
    write_btree_block(block, MXFS_ABTC_CRC_MAGIC, agno,
                      (uint64_t)agno * sb->agblocks + h + 1,
                      1, rec, 8, uuid);

    if (write_sectors(fd, ag_byte_offset + (uint64_t)(h + 1) * XFS_BLOCKSIZE, block,
                      XFS_BLOCKSIZE) < 0)
        goto fail;

    /* Block h + 2: INO btree root — empty (no inodes in new AG) */
    write_btree_block(block, MXFS_IBT_CRC_MAGIC, agno,
                      (uint64_t)agno * sb->agblocks + h + 2,
                      0, NULL, 0, uuid);

    if (write_sectors(fd, ag_byte_offset + (uint64_t)(h + 2) * XFS_BLOCKSIZE, block,
                      XFS_BLOCKSIZE) < 0)
        goto fail;

    /* Block h + 3: FINO btree root — empty (no inode chunks, so no free inodes) */
    write_btree_block(block, MXFS_FIBT_CRC_MAGIC, agno,
                      (uint64_t)agno * sb->agblocks + h + 3,
                      0, NULL, 0, uuid);

    if (write_sectors(fd, ag_byte_offset + (uint64_t)(h + 3) * XFS_BLOCKSIZE, block,
                      XFS_BLOCKSIZE) < 0)
        goto fail;

    free(block);
    free(hdr);
    return 0;

fail:
    free(block);
    free(hdr);
    return -1;
}

/* ─── Journal slices no mount has replayed ─── */

/*
 * resize_mxfs is an offline tool: the kernel refuses growfs on a cluster volume
 * (mxfs_sb_mutation_refuse), and this tool edits logged metadata in place (the
 * primary superblock, and the AGF, AGI and free-space btrees of an AG it
 * extends).  A journal slice holding transactions no mount has replayed would
 * have its replay land on top of those edits, and a node that still has the
 * volume mounted would keep writing under them.  Both show the same way in the
 * disklock heartbeat region, read as chk_mxfs's scan_unreplayed reads it but
 * stricter (every recovery guard with a descriptor or outcome refuses, a
 * quarantined or replayed one included, where chk lets those pass): a slot
 * whose incarnation never released it (ACTIVE: mounted now, or crashed;
 * WITHDRAWN: its mount shut down) or a recovery that has not finished (a
 * RECOVERY GUARD carrying a descriptor or outcome).  Any such slot refuses the
 * resize before anything is written; the volume must be mounted once (the
 * mounting node replays) and unmounted cleanly on every node first.  O_EXCL on
 * the device already refuses a volume this node has mounted.
 */
#define DLK_RECORD_SIZE         512
#define DLK_HB_SLOTS            64
#define DLK_MAGIC               0x4D584C4B  /* "MXLK" */
#define DLK_FLAG_ACTIVE         1
#define DLK_FLAG_WITHDRAWN      2
#define DLK_FLAG_RECOVERY_GUARD 3
#define DLK_RECOV_DESC_OFF      40          /* after the 40-byte slot header */
#define DLK_RECOV_OUTCOME_OFF   (DLK_RECOV_DESC_OFF + 120)

/* ─── Reads from the platter, and the superblock mark as a claim ───
 *
 * The run's exclusion (D-RESIZE-MXFS-RACES-A-MOUNT-OR-RESIZE-BEFORE-ITS-IN-
 * PROGRESS-MARK; /mxfs/evidence/resize_run_exclusion_design.md): a mount reads
 * the primary superblock (refusing sb_inprogress) BEFORE it claims its heartbeat
 * slot, and then reads it again (the module's resize_mark_recheck).  So this
 * tool marks the superblock FIRST and looks for a claimed slot AFTER: either its
 * look sees the mount's slot, or the mount's second read sees its mark.  Both
 * looks must see the last completed write, which a plain read on the SCST path
 * does not promise: on a SCSI device every slot and superblock read here is a
 * READ(16) with FUA, and the mark is a COMPARE AND WRITE from the image read, so
 * of two resize_mxfs runs on two nodes only one marks.  A device that does not
 * answer SG_IO (a DRBD replica, a regular file) is read and written directly.
 * The primitives -- READ(16)/COMPARE AND WRITE through SG_IO, the passthrough
 * probe, the device's writers -- are tools/mxfs_offline.h's, shared with
 * chk_mxfs and mxfs_admin. */

/* RESIZE_MXFS_RUN_EXCLUSION=0 is the control: the order before the exclusion
 * (look, then mark with a plain write; a mark found at the start resumed
 * without --resume).  Unset or 1: the exclusion. */
static bool run_exclusion(void)
{
    const char *s = getenv("RESIZE_MXFS_RUN_EXCLUSION");

    return !(s && strcmp(s, "0") == 0);
}

/* TEST ONLY: RESIZE_MXFS_TEST_HOLD=<stage>:<seconds> pauses the run at that
 * stage, holding a window open for another node to act in: premark (the
 * superblock read, its mark not yet written), marked (the mark written, the
 * second look not yet made), scanned (the second look done, nothing edited),
 * envelope-write (inside step 11: its phase check passed, its write not yet made
 * -- a run stalled mid-phase).  Unset: no effect. */
static void test_hold(const char *stage)
{
    const char *s = getenv("RESIZE_MXFS_TEST_HOLD");
    size_t l = strlen(stage);

    if (s && strncmp(s, stage, l) == 0 && s[l] == ':') {
        int secs = atoi(s + l + 1);

        fprintf(stderr, "resize_mxfs: TEST HOLD at %s for %d s (RESIZE_MXFS_TEST_HOLD)\n",
                stage, secs);
        if (secs > 0)
            sleep((unsigned)secs);
        fprintf(stderr, "resize_mxfs: TEST HOLD at %s over\n", stage);
    }
}

/* Is the primary superblock sector still this run's marked image?  Checked
 * before each phase: a resize_mxfs -r on another node takes the mark over by
 * moving it on, and this run then stops before it writes another phase beside
 * the one that took over.  0 yes, -1 no (or unreadable). */
static int mark_held(int fd, uint64_t off, const uint8_t *img, uint32_t ss)
{
    uint8_t *cur = NULL;
    int rc = -1;

    if (posix_memalign((void **)&cur, 4096, ss) == 0 &&
        mxfs_off_plat_read(fd, off, cur, ss, ss) == 0 && memcmp(cur, img, ss) == 0)
        rc = 0;
    free(cur);
    return rc;
}

/* the check before a phase: false (with the reason printed) when the run must
 * stop because its mark is gone */
static bool phase_may_write(int fd, uint64_t off, const uint8_t *img, uint32_t ss,
                            bool have, const char *phase, const char *device)
{
    /* the run's reservation still its own (tools/mxfs_offline.h THE RUN'S
     * RESERVATION): one the target dropped excludes nobody */
    if (have && (mxfs_off_resv_check(fd, "resize_mxfs", device) != 0 ||
                 mxfs_off_drbd_fence_check(fd, "resize_mxfs", device) != 0)) {
        pr_err("resize_mxfs: %s: before %s: stopping -- the volume stays marked in "
               "progress: when no resize_mxfs runs on any node, run resize_mxfs -r\n",
               device, phase);
        return false;
    }
    if (!have || mark_held(fd, off, img, ss) == 0)
        return true;
    /* the mark is gone: so goes this run's key (no key without a mark) */
    (void)mxfs_off_resv_drop(fd, "resize_mxfs", device);
    pr_err("resize_mxfs: %s: before %s: the primary superblock is no longer this run's "
           "mark (another resize_mxfs -r took it over, or it cannot be read); stopping "
           "-- the volume stays marked in progress for the run that holds the mark\n",
           device, phase);
    return false;
}

/*
 * TAKING A RUN OVER (D-RESIZE-MXFS-R-TAKEOVER-OF-A-STALLED-LIVE-RUN-CAN-
 * INTERLEAVE-ITS-WRITES).  -r moves a found mark on by COMPARE AND WRITE, and the
 * run that marked it checks its mark before each phase (phase_may_write) and
 * commits by COMPARE AND WRITE from its own image -- but a run alive and stalled
 * INSIDE a phase (SIGSTOP, a long path failover) between that check and its
 * plain writes resumes them after a takeover, over the taker's.  No check the
 * stalled process makes can exclude that.  A PR fence (the taker preempting the
 * run's key) excludes it only while a reservation stands on the LUN, and none
 * stands once the cluster's last mount has gone: a stall longer than that writes
 * freely (/mxfs/evidence/review_resize_r_takeover_fence.txt, R2).  So -r takes
 * over only a run PROVEN OVER, from the owner record every run writes into its
 * mark (rsz_owner_fill: host, boot id, PID namespace, pid):
 *   - the record names this host and another boot: that boot, and every process
 *     of it, has ended;
 *   - the record names this host, this boot and this PID namespace, and its pid
 *     is gone (tools/mxfs_offline.h mxfs_off_owner_dead_here);
 *   - or the operator states the record's host down for good with -D <host>
 *     (powered off, never to run that resize again: the contract a fence=manual
 *     attachment already has); -D unknown for a mark with no owner record (a
 *     resize_mxfs that wrote none).  -D is never taken for a run of this machine
 *     in this boot that is running or cannot be tested (rsz_down_this_boot).
 * Anything else refuses, naming the owner and both ways on: -r on the owner's
 * host (after it reboots, if it went down), or -D.  So a live run is never taken
 * over, whatever the attachment.  RESIZE_MXFS_TAKEOVER_PROOF=0 is the control: -r
 * takes any mark over, as before.
 *
 * MXRZ KEYS.  A run's own reservation is under an MXOR run key (tools/
 * mxfs_offline.h THE RUN'S RESERVATION), held while its mark stands.  The stale-claim settle (A
 * CLAIM THAT NEVER MOUNTED, below) registers one only for the instants of its own
 * preempts or its unmark, by plain REGISTER (never REGISTER AND IGNORE: that
 * would replace a key this host's initiator still holds -- a dead incarnation's,
 * the target a peer's recovery proves its fence by), and lets it go before it
 * returns.  Its top 32 bits read "MXRZ" (dlm/scsipr.h MXFS_TOOL_KEY_PREFIX), so
 * one an interruption leaves is told apart: a later run removes it
 * (rsz_clear_tool_keys), and a mount past its recheck and the whole-cluster
 * bootstrap retire it (dlm/v5_mount.c mxfs_v5_dlm_retire_tool_keys).
 */
#define RSZ_KEY_PREFIX  0x4D58525A00000000ULL      /* "MXRZ" (dlm/scsipr.h MXFS_TOOL_KEY_PREFIX) */
#define RSZ_KEY_MASK    0xFFFFFFFF00000000ULL
/* -D: the host of the run that holds the mark, stated down for good */
static const char *opt_owner_down;

static bool takeover_proof(void)
{
    const char *s = getenv("RESIZE_MXFS_TAKEOVER_PROOF");

    return !(s && strcmp(s, "0") == 0);
}

static bool rsz_tool_key(uint64_t k)
{
    return (k & RSZ_KEY_MASK) == RSZ_KEY_PREFIX;
}

/* THIS MACHINE'S BOOTS: the boot record beside the hardware UUID, which tells an
 * earlier boot of this machine from the boot of a clone sharing its identity.  The
 * rule began here and is every offline tool's now: tools/mxfs_offline.h THIS
 * MACHINE'S BOOTS (mxfs_off_boot_record, mxfs_off_boot_known, mxfs_off_owner_state)
 * holds it, and this tool always asks for the listing.  A machine whose hardware
 * UUID cannot be read never lists a boot: -r there needs -D.
 * MXFS_OFF_BOOT_RECORD (or RESIZE_MXFS_BOOT_RECORD, its earlier name) names another
 * record file (test harnesses). */
#define RSZ_BOOT_RECORD mxfs_off_boot_record_path()

/* -D states a host down for good, and is never taken for a run of THIS machine in
 * THIS boot (D-RESIZE-R-D-TAKES-OVER-A-RUN-OF-THIS-HOST-ON-THE-HOSTNAME-ALONE): a
 * host that is running this command is not down, and the run may be alive -- its
 * pid answers here, or it cannot be tested from here (another PID namespace, a
 * pid this user may not signal).  The hostname match alone took such a run over,
 * a resize RUNNING on this host through another device node of the volume
 * included, and two runs then wrote the same metadata.  The rule is the shared
 * gate's (tools/mxfs_offline.h mxfs_off_owner_alive_here, mxfs_off_owner_this_boot):
 * RUNNING is decided without the boot record (an unlisted boot must never turn a
 * run alive here into one -D can take), the two untestable states with it, which
 * this tool always asks.  A record of this identity and boot that the boot record
 * does not list stays -D's to take: it cannot be told from a memory-state
 * clone's, whose host may truly be down.
 * MXFS_OFF_DOWN_THIS_BOOT=0 is the control: -D is taken on the hostname alone, as
 * before. */
static bool rsz_down_this_boot(const struct mxfs_off_owner *o)
{
    const char *s = getenv("MXFS_OFF_DOWN_THIS_BOOT");
    int st;

    if (s && !strcmp(s, "0"))
        return false;
    if (mxfs_off_owner_alive_here(o))
        return true;
    st = mxfs_off_owner_state(o, true);
    return st == MXFS_OFF_OWNER_OTHER_PIDNS || st == MXFS_OFF_OWNER_RUNNING ||
           st == MXFS_OFF_OWNER_PID_UNREAD;
}

/* is the run that holds this mark provably over (TAKING A RUN OVER)?  Every
 * outcome is printed */
static bool rsz_owner_over(const uint8_t *sec, const char *device)
{
    struct mxfs_off_owner o;
    char hn[64] = "";

    if (!takeover_proof())
        return true;
    memcpy(&o, sec + MXFS_OFF_OWNER_OFF, sizeof(o));
    if (memcmp(o.magic, MXFS_OFF_OWNER_MAGIC, 8) != 0) {
        if (opt_owner_down && strcmp(opt_owner_down, "unknown") == 0) {
            pr_info("resize_mxfs: %s: the mark carries no owner record; taken over on -D "
                    "unknown (the operator states the host of its run down for good)\n",
                    device);
            return true;
        }
        pr_err("resize_mxfs: %s: refused: the mark carries no owner record (a resize_mxfs "
               "that writes none), so whether its run is over cannot be shown.  When the "
               "host it ran on is down for good, run resize_mxfs -r -D unknown; nothing "
               "has been written\n", device);
        return false;
    }
    if (opt_owner_down) {
        if (strncmp(opt_owner_down, o.host, sizeof(o.host)) == 0) {
            /* the owner's state before the operator's statement, as the shared
             * gate asks it */
            if (rsz_down_this_boot(&o)) {
                pr_err("resize_mxfs: %s: refused: the run that holds the mark (pid %u) is "
                       "a run of THIS machine in THIS boot -- still running on this host, "
                       "or one whose process cannot be tested from here (another PID "
                       "namespace, a container's): it cannot be shown stopped and may be "
                       "alive, and -D cannot state a running host down for good.  Run "
                       "resize_mxfs -r once that run has ended (from its own namespace, "
                       "if it ran in one); nothing has been written\n", device, o.pid);
                return false;
            }
            pr_info("resize_mxfs: %s: the run that holds the mark (host %.40s, pid %u) is "
                    "taken over on -D: the operator states %.40s down for good\n", device,
                    o.host, o.pid, o.host);
            return true;
        }
        pr_err("resize_mxfs: %s: refused: -D names %s, but the run that holds the mark "
               "ran on %.40s; nothing has been written\n", device, opt_owner_down, o.host);
        return false;
    }
    gethostname(hn, sizeof(hn) - 1);
    /* the shared owner proof (tools/mxfs_offline.h mxfs_off_owner_state), always
     * with the boot record: this host by its host identity (the machine-id with the
     * hardware UUID folded in, tools/mxfs_offline.h THE HOST IDENTITY A MARK
     * CARRIES; rsz_owner_fill writes the same value), never by the hostname alone
     * (a clone or a container with this hostname is another machine, whose live
     * run must not read as an earlier boot of this one) */
    switch (mxfs_off_owner_state(&o, true)) {
    case MXFS_OFF_OWNER_OVER_BOOT:
        /* another boot of THIS machine: this machine's own boot record lists it */
        pr_info("resize_mxfs: %s: the run that holds the mark (pid %u) ran in an "
                "earlier boot of this host (listed in %s): it is over\n", device,
                o.pid, RSZ_BOOT_RECORD);
        return true;
    case MXFS_OFF_OWNER_BOOT_UNLISTED:
        /* a clone sharing the machine identity runs its own boots, which only its
         * own copy of the record holds */
        pr_err("resize_mxfs: %s: refused: the run that holds the mark (pid %u) names "
               "this machine's identity but a boot this machine's own record (%s) does "
               "not list: another machine sharing the identity (a clone) may be running "
               "it.  When host %.40s is down for good, run resize_mxfs -r -D %.40s; "
               "nothing has been written\n", device, o.pid, RSZ_BOOT_RECORD, o.host,
               o.host);
        return false;
    case MXFS_OFF_OWNER_HERE_UNLISTED:
        /* a memory-state clone shares the boot id, and the host identity too where
         * its hardware UUID is the same or unreadable on both, and its PID space is
         * not this one's */
        pr_err("resize_mxfs: %s: refused: the run that holds the mark (pid %u) names "
               "this machine's identity and this boot, but this machine's record (%s) "
               "does not list the boot beside this machine's hardware UUID: a clone "
               "sharing both may be running it.  When host %.40s is down for good, run "
               "resize_mxfs -r -D %.40s; nothing has been written\n", device, o.pid,
               RSZ_BOOT_RECORD, o.host, o.host);
        return false;
    case MXFS_OFF_OWNER_OVER_PID:
        pr_info("resize_mxfs: %s: the run that holds the mark (pid %u, this boot) is "
                "gone: it is over\n", device, o.pid);
        return true;
    case MXFS_OFF_OWNER_OTHER_PIDNS:
        pr_err("resize_mxfs: %s: refused: the run that holds the mark (pid %u) ran in "
               "another PID namespace of this host: run resize_mxfs -r from that "
               "namespace; nothing has been written\n", device, o.pid);
        return false;
    case MXFS_OFF_OWNER_RUNNING:
    case MXFS_OFF_OWNER_PID_UNREAD:
        pr_err("resize_mxfs: %s: refused: the run that holds the mark (pid %u) is still "
               "running on this host; nothing has been written\n", device, o.pid);
        return false;
    default:
        break;
    }
    pr_err("resize_mxfs: %s: refused: the run that holds the mark ran on host %.40s (pid "
           "%u), and from %s it cannot be shown over (another machine, or a machine "
           "identity that could not be read): it may be alive and stalled, and would "
           "write again.  Run resize_mxfs -r on %.40s (after it reboots, if it went "
           "down), or, when %.40s is down for good, resize_mxfs -r -D %.40s; nothing has "
           "been written\n", device, o.host, o.pid, hn, o.host, o.host, o.host);
    return false;
}

/* this run's key: MXRZ and 32 random bits */
static uint64_t rsz_new_key(void)
{
    uint32_t r = 0;
    int ufd = open("/dev/urandom", O_RDONLY | O_CLOEXEC);

    if (ufd >= 0) {
        if (read(ufd, &r, sizeof(r)) != (ssize_t)sizeof(r))
            r = 0;
        close(ufd);
    }
    if (r == 0)
        r = (uint32_t)getpid() ^ (uint32_t)time(NULL);
    return RSZ_KEY_PREFIX | (r ? r : 1);
}

/* is <key> registered?  1 yes, 0 no, -1 cannot tell */
static int rsz_key_registered(int fd, uint64_t key)
{
    uint64_t keys[MXFS_OFF_PR_MAX_KEYS];
    int n, unsupported = 0;

    n = mxfs_off_pr_read_keys(fd, keys, MXFS_OFF_PR_MAX_KEYS, &unsupported);
    if (n < 0)
        return -1;
    for (int i = 0; i < n; i++)
        if (keys[i] == key)
            return 1;
    return 0;
}

/* THE SHORT-LIVED KEY (MXRZ KEYS, above): registered for the settle's preempts or
 * unmark and let go before it returns.  SCSI only. */
static uint64_t rsz_tmp_key;

/* let it go, verified: 0 gone, -1 still registered or unknown (printed) */
static int rsz_tmp_drop(int fd, const char *device)
{
    struct pr_registration reg;
    int still;

    if (!rsz_tmp_key)
        return 0;
    /* The preempt this key made, or a release, posts a unit attention to the other
     * registrants' nexuses, this host's other paths among them.  Through a multipath map
     * the unregister then meets it on one path, sd (6.8) does not reissue a PR command on
     * one, and dm puts the key back on every path it had removed it from: a -r on the LIO
     * bench target refused with its short-lived key 'still registered' right after
     * preempting the stopped run's key (lapq_tkb4 lap 1).  The failed command consumed the
     * unit attention, so the unregister is made again, at most 3 times, while READ KEYS
     * still shows the key, as mxfs_off_resv_drop does for a run key. */
    for (int attempt = 0; attempt < 3; attempt++) {
        memset(&reg, 0, sizeof(reg));
        reg.old_key = rsz_tmp_key;
        (void)ioctl(fd, IOC_PR_REGISTER, &reg);
        still = rsz_key_registered(fd, rsz_tmp_key);
        if (still <= 0)
            break;
    }
    if (still == 0) {
        rsz_tmp_key = 0;
        return 0;
    }
    pr_err("resize_mxfs: %s: the short-lived PR key 0x%016llx could not be let go (%s): "
           "a resize_mxfs run on this host removes it, or a mount on another node retires "
           "it (this host's own mounts are refused while its initiator holds it)\n", device,
           (unsigned long long)rsz_tmp_key, still < 0 ? "READ KEYS failed" :
           "still registered");
    return -1;
}

/* plain REGISTER (above: never REGISTER AND IGNORE).  0 registered; -1 refused
 * (this host's initiator already holds a key, or the target refused: printed
 * only with say) */
static int rsz_tmp_register(int fd, const char *device, bool say)
{
    struct pr_registration reg;
    uint64_t key = rsz_new_key();
    int rc;

    memset(&reg, 0, sizeof(reg));
    reg.new_key = key;
    rc = ioctl(fd, IOC_PR_REGISTER, &reg);
    /* a status back is not proof the target did nothing: a key it holds is let
     * go like any other */
    if (rc == 0 || rsz_key_registered(fd, key) == 1)
        rsz_tmp_key = key;
    if (rc == 0 && rsz_tmp_key)
        return 0;
    if (rsz_tmp_key)
        (void)rsz_tmp_drop(fd, device);
    if (say)
        pr_err("resize_mxfs: %s: registering a short-lived PR key failed (rc %d: %s; this "
               "host's initiator may already hold a registration)\n", device, rc,
               rc < 0 ? strerror(errno) : "SCSI status");
    return -1;
}

/* READ KEYS lists a key once per I_T nexus that registered it: a multipathed
 * node's appears once per path (docs/multipath-attach.md).  One preempt removes
 * every registration of a key, so each loop below works on the distinct keys:
 * the list folded in place, its new length returned */
static int rsz_distinct_keys(uint64_t *keys, int n)
{
    int m = 0;

    for (int i = 0; i < n; i++) {
        bool seen = false;

        for (int j = 0; j < m; j++)
            if (keys[j] == keys[i])
                seen = true;
        if (!seen)
            keys[m++] = keys[i];
    }
    return m;
}

/* PREEMPT AND ABORT one key with the short-lived one.  0 done (a preempt that
 * failed while the key reads gone -- removed already -- counts as done), -1
 * failed (printed) */
static int rsz_preempt(int fd, uint64_t victim, const char *what, const char *device)
{
    struct pr_preempt pre;
    int rc;

    /* by SCSI passthrough: the block layer's PREEMPT AND ABORT loses its abort on a
     * multipath map (tools/mxfs_offline.h mxfs_off_pr_preempt_abort_sg); WE-AR is 7 */
    rc = mxfs_off_pr_preempt_abort_sg(fd, rsz_tmp_key, victim, 0x07);
    if (rc == -2) {
        memset(&pre, 0, sizeof(pre));
        pre.old_key = rsz_tmp_key;
        pre.new_key = victim;
        pre.type = PR_WRITE_EXCLUSIVE_ALL_REGS;
        rc = ioctl(fd, IOC_PR_PREEMPT_ABORT, &pre);
    }
    if (rc != 0 && rsz_key_registered(fd, victim) == 0)
        rc = 0;
    if (rc != 0) {
        pr_err("resize_mxfs: %s: preempting %s (key 0x%016llx) failed (rc %d: %s)\n",
               device, what, (unsigned long long)victim, rc,
               rc < 0 ? strerror(errno) : "SCSI status");
        return -1;
    }
    pr_info("resize_mxfs: %s: PR key 0x%016llx (%s) preempted (PREEMPT AND ABORT): "
            "fenced\n", device, (unsigned long long)victim, what);
    return 0;
}

/* an MXRZ key an interrupted settle left (MXRZ KEYS, above) removed: first by
 * plain REGISTER old=key new=0, which succeeds for one this host's initiator holds,
 * then by preempting the rest with a short-lived key.  Only where no run can be
 * using one: no mark set (a fresh run), or -r with its run proven over.  0 none
 * left, -1 refused (printed) */
static int rsz_clear_keys(int fd, const char *device, bool (*pick)(uint64_t),
                          const char *what);

static int rsz_clear_tool_keys(int fd, const char *device)
{
    return rsz_clear_keys(fd, device, rsz_tool_key,
                          "a short-lived key an interrupted run left");
}

/* the run keys of a stopped run whose mark is about to be cleared (tools/
 * mxfs_offline.h THE RUN'S RESERVATION: no run key stands without a mark) */
static int rsz_clear_run_keys(int fd, const char *device)
{
    return rsz_clear_keys(fd, device, mxfs_off_run_key, "the stopped run's run key");
}

static int rsz_clear_keys(int fd, const char *device, bool (*pick)(uint64_t),
                          const char *what)
{
    uint64_t keys[MXFS_OFF_PR_MAX_KEYS];
    int n, unsupported = 0, left = 0;

    if (!mxfs_off_is_blkdev || mxfs_off_sg != 1)
        return 0;
    n = mxfs_off_pr_read_keys(fd, keys, MXFS_OFF_PR_MAX_KEYS, &unsupported);
    if (n < 0)
        return unsupported ? 0 : -1;
    n = rsz_distinct_keys(keys, n);
    for (int i = 0; i < n; i++) {
        struct pr_registration reg;

        if (!pick(keys[i]))
            continue;
        memset(&reg, 0, sizeof(reg));
        reg.old_key = keys[i];
        if (ioctl(fd, IOC_PR_REGISTER, &reg) == 0 && rsz_key_registered(fd, keys[i]) == 0)
            pr_info("resize_mxfs: %s: %s (0x%016llx, this host's) let go\n", device,
                    what, (unsigned long long)keys[i]);
        else
            left++;
    }
    if (!left)
        return 0;
    if (rsz_tmp_register(fd, device, true) < 0)
        return -1;
    n = mxfs_off_pr_read_keys(fd, keys, MXFS_OFF_PR_MAX_KEYS, &unsupported);
    n = n < 0 ? n : rsz_distinct_keys(keys, n);
    for (int i = 0; i < n; i++)
        if (pick(keys[i]) && keys[i] != rsz_tmp_key &&
            rsz_preempt(fd, keys[i], what, device) < 0) {
            (void)rsz_tmp_drop(fd, device);
            return -1;
        }
    return rsz_tmp_drop(fd, device);
}

/* the number of slots that refuse; their list in why.  snap (NULL, or 64 x 512
 * bytes) gets every slot's record as read, refusing or not */
static int scan_unreplayed(int fd, const struct mxfs_ondisk_super *s,
                           char *why, size_t whylen, uint8_t *snap)
{
    uint32_t lbs = mxfs_super_lbs(s);
    uint8_t *rec;
    int n = 0;

    why[0] = 0;
    if (posix_memalign((void **)&rec, 4096, lbs) != 0)
        return -1;
    for (int i = 0; i < DLK_HB_SLOTS; i++) {
        uint64_t off = mxfs_rec_phys(s->disklock_offset,
                                     s->disklock_offset + (uint64_t)i * DLK_RECORD_SIZE,
                                     lbs);
        uint32_t magic, flags, dmagic, omagic;
        const char *what;
        size_t l;

        /* a whole logical block: the record is its first 512 bytes */
        if (mxfs_off_plat_read(fd, off - off % lbs, rec, lbs, lbs) < 0) {
            what = "unreadable";
        } else {
            const uint8_t *r = rec + off % lbs;

            if (snap)
                memcpy(snap + (size_t)i * DLK_RECORD_SIZE, r, DLK_RECORD_SIZE);
            memcpy(&magic, r, 4);
            memcpy(&flags, r + 4, 4);
            if (magic != DLK_MAGIC)
                continue;
            if (flags == DLK_FLAG_ACTIVE) {
                what = "ACTIVE (mounted, or not recovered)";
            } else if (flags == DLK_FLAG_WITHDRAWN) {
                what = "WITHDRAWN";
            } else if (flags == DLK_FLAG_RECOVERY_GUARD) {
                memcpy(&dmagic, r + DLK_RECOV_DESC_OFF, 4);
                memcpy(&omagic, r + DLK_RECOV_OUTCOME_OFF, 4);
                if (dmagic == 0 && omagic == 0)
                    continue;   /* the unlinked-bucket sweep's working guard */
                what = "RECOVERY GUARD";
            } else {
                continue;
            }
        }
        n++;
        l = strlen(why);
        snprintf(why + l, whylen - l, "%sslot %d %s", l ? ", " : "", i, what);
    }
    free(rec);
    return n;
}

/*
 * A CLAIM THAT NEVER MOUNTED (D-MOUNT-DEAD-BETWEEN-CLAIM-AND-RECHECK-UNDER-A-
 * RESIZE-MARK-STRANDS-ITS-SLOT).  A mount claims its heartbeat slot inside its
 * DLM init and reads the superblock again after it (pal/linux/xfs_super.c, the
 * recheck after mxfs_v5_dlm_init).  One that dies in between, with this tool's
 * mark set, leaves its slot ACTIVE and its PR key registered; every mount then
 * refuses on the mark before its claim, so no peer ever declares that slot dead,
 * and -r refused on the ACTIVE slot: the volume was unmountable with nothing
 * shipped to recover it.  What such a mount has written by then (traced in
 * dlm/v5_mount.c mxfs_v5_dlm_init): its PR registration and reservation, its
 * PR-ledger entry, its heartbeat record (ACTIVE, a fresh random epoch), its
 * beats, and on CAW a purge of its own slot's lock records -- no superblock, AG
 * or journal write: its first write to the filesystem comes after the recheck
 * (xfs_super.c: "the slice zeroing below ... this mount's first write").
 * Whether one stale claim got past its recheck cannot be read off the platter
 * (its slice lifecycle record is stamped only on the slot's first claim since
 * mkfs).  It does not need to be: the RUN says it.  A run passes its second
 * look only with no slot claimed that was not there at its first look, so:
 *   - the run passed its second look (the mark's owner record carries
 *     RSZ_OWNER_LOOKED, set by COMPARE AND WRITE the moment it passed): every
 *     claim on the platter now was made after that look, so after the mark, so
 *     its recheck saw the mark -- it refused, or died before journaling
 *     anything.  (One record can predate the look: a RETIRE_PENDING one, keyless
 *     at the look, that counts as keyed again because the same host and boot
 *     re-registered its identical key (dlm/prledger.c derives it from host, boot
 *     and volume).  RETIRE_PENDING is written only after its unmount record is
 *     durable (dlm/disklock.h), so its slice holds nothing to replay either.)
 *     -r settles each: the record must not move across the writer's
 *     own death window (the ident's window_ms, + one beat: a live node beats),
 *     its key is preempted with this run's own (SCSI; on DRBD the peer must be
 *     Secondary), and the record is zeroed by COMPARE AND WRITE from the image
 *     watched.  The run then resumes.
 *   - the run did not pass its second look (no LOOKED): it edited nothing but
 *     the mark (refused, its unmark lost -- no COMPARE AND WRITE, an ambiguous
 *     write -- or killed before the look).  A stale claim may then be a node
 *     that mounted, journaled and died, which a mounted peer must recover, and
 *     a peer's fence needs that node's key still registered to prove it
 *     (scsipr.c KEY_ABSENT_UNPROVEN).  So -r touches no slot and no key: it
 *     clears that mark alone and stops; mounting the volume recovers the slots,
 *     and the resize is run again.
 *   - a mark with no owner record (a tool that writes none): -r refuses as
 *     before, saying why.
 * RESIZE_MXFS_SETTLE_CLAIMS=0 is the control: -r refuses on the slot, as before.
 */
#define DLK_FLAG_RETIRE_PENDING 4
#define DLK_NODE_OFF            8
#define DLK_EPOCH_OFF           24
#define DLK_IDENT_OFF           360         /* struct mxfs_hb_identity */
#define DLK_IDENT_MAGIC         0x4449584Du /* "MXID" */
#define DLK_IDENT_PRKEY_OFF     (DLK_IDENT_OFF + 40)
#define DLK_IDENT_WIN_OFF       (DLK_IDENT_OFF + 56)    /* window_ms, ~window_ms */
#define DLK_HB_INTERVAL_MS      2000        /* MXFS_DISKLOCK_HB_INTERVAL_MS */
#define DLK_LONGEST_WINDOW_MS   (31 * 2000) /* MXFS_DISKLOCK_DEAD_THRESHOLD beats */
/* in the owner record's tool word, beside MXFS_OFF_TOOL_RESIZE (tools/mxfs_offline.h
 * MXFS_OFF_TOOL_MASK keeps the code): the run's second look passed */
#define RSZ_OWNER_LOOKED        0x100u

struct stale_claim {
    int      slot;
    uint32_t node, flags;
    uint64_t epoch, pr_key, win_ms, recoff, blkoff;
    uint8_t  blk[4096] __attribute__((aligned(4096)));
};

static bool settle_claims(void)
{
    const char *s = getenv("RESIZE_MXFS_SETTLE_CLAIMS");

    return !(s && strcmp(s, "0") == 0);
}

/* this run's owner record into a marked sector (its token unique to the run, so
 * two runs' marks never read alike) */
static uint64_t rsz_token;

static void rsz_owner_fill(uint8_t *sec, bool looked)
{
    struct mxfs_off_owner o;
    char hn[64] = "";

    if (!rsz_token)
        rsz_token = ((uint64_t)rsz_new_key() << 32) ^ (uint64_t)time(NULL) ^
                    ((uint64_t)getpid() << 16);
    memset(&o, 0, sizeof(o));
    memcpy(o.magic, MXFS_OFF_OWNER_MAGIC, 8);
    o.tool = MXFS_OFF_TOOL_RESIZE | (looked ? RSZ_OWNER_LOOKED : 0);
    o.pid = (uint32_t)getpid();
    o.when = (uint64_t)time(NULL);
    gethostname(hn, sizeof(hn) - 1);
    memcpy(o.host, hn, sizeof(o.host));
    mxfs_off_host_uuid(o.host_uuid);
    o.pidns = mxfs_off_pidns();
    o.token = rsz_token;
    mxfs_off_boot_id(o.boot);
    memcpy(sec + MXFS_OFF_OWNER_OFF, &o, sizeof(o));
}

/* the mark's owner: 1 a resize run that passed its second look, 0 one that did
 * not, -1 no owner record (a tool that writes none) */
static int rsz_mark_looked(const uint8_t *sec)
{
    struct mxfs_off_owner o;

    memcpy(&o, sec + MXFS_OFF_OWNER_OFF, sizeof(o));
    if (memcmp(o.magic, MXFS_OFF_OWNER_MAGIC, 8) != 0 ||
        (o.tool & MXFS_OFF_TOOL_MASK) != MXFS_OFF_TOOL_RESIZE)
        return -1;
    return (o.tool & RSZ_OWNER_LOOKED) ? 1 : 0;
}

/* one slot's record block (the record is at recoff within it) */
static int read_slot_block(int fd, const struct mxfs_ondisk_super *s, int slot,
                           uint8_t *blk, uint64_t *blkoff, uint64_t *recoff)
{
    uint32_t lbs = mxfs_super_lbs(s);
    uint64_t off = mxfs_rec_phys(s->disklock_offset, s->disklock_offset +
                                 (uint64_t)slot * DLK_RECORD_SIZE, lbs);

    *blkoff = off - off % lbs;
    *recoff = off % lbs;
    return mxfs_off_plat_read(fd, *blkoff, blk, lbs, lbs);
}

/* -r only, before the first look: every stale claim settled or explained.  0 go
 * on; 1 refused (printed); 2 the mark of a run refused before it edited was
 * cleared, and the run stops (printed) */
static int settle_stale_claims(int fd, const struct mxfs_ondisk_super *s,
                               const uint8_t *sbraw, uint32_t ss, const char *device)
{
    static struct stale_claim c[DLK_HB_SLOTS];
    uint64_t keys[MXFS_OFF_PR_MAX_KEYS];
    uint32_t lbs = mxfs_super_lbs(s);
    int nc = 0, nkeys = -1, unsupported = 0, looked;
    uint64_t wait_ms = 0;
    bool scsi = mxfs_off_is_blkdev && mxfs_off_sg == 1;

    if (scsi)
        nkeys = mxfs_off_pr_read_keys(fd, keys, MXFS_OFF_PR_MAX_KEYS, &unsupported);
    if (nkeys > 0)
        nkeys = rsz_distinct_keys(keys, nkeys);
    for (int i = 0; i < DLK_HB_SLOTS; i++) {
        struct stale_claim *x = &c[nc];
        uint32_t magic, flags, imagic, win, winv;
        const uint8_t *r;
        bool keyed = false;

        if (read_slot_block(fd, s, i, x->blk, &x->blkoff, &x->recoff) < 0)
            continue;               /* scan_unreplayed names it */
        r = x->blk + x->recoff;
        memcpy(&magic, r, 4);
        memcpy(&flags, r + 4, 4);
        if (magic != DLK_MAGIC)
            continue;
        memcpy(&x->node, r + DLK_NODE_OFF, 4);
        memcpy(&x->epoch, r + DLK_EPOCH_OFF, 8);
        memcpy(&imagic, r + DLK_IDENT_OFF, 4);
        x->pr_key = 0;
        if (imagic == DLK_IDENT_MAGIC)
            memcpy(&x->pr_key, r + DLK_IDENT_PRKEY_OFF, 8);
        for (int k = 0; k < nkeys; k++)
            if (x->pr_key && keys[k] == x->pr_key)
                keyed = true;
        /* ACTIVE; or a release that kept its key registered */
        if (!(flags == DLK_FLAG_ACTIVE || (flags == DLK_FLAG_RETIRE_PENDING && keyed)))
            continue;
        memcpy(&win, r + DLK_IDENT_WIN_OFF, 4);
        memcpy(&winv, r + DLK_IDENT_WIN_OFF + 4, 4);
        /* from the platter: never longer than the longest window a module uses */
        x->win_ms = imagic == DLK_IDENT_MAGIC && win && winv == ~win &&
                    win <= DLK_LONGEST_WINDOW_MS ? win : DLK_LONGEST_WINDOW_MS;
        if (scsi && !x->pr_key) {
            pr_err("resize_mxfs: %s: refused: heartbeat slot %d (node %u) carries no PR "
                   "key in its record, so its claim cannot be fenced; nothing has been "
                   "written\n", device, i, x->node);
            return 1;
        }
        x->slot = i;
        x->flags = flags;
        if (x->win_ms + DLK_HB_INTERVAL_MS > wait_ms)
            wait_ms = x->win_ms + DLK_HB_INTERVAL_MS;
        nc++;
    }
    if (!nc)
        return 0;
    looked = rsz_mark_looked(sbraw);
    for (int j = 0; j < nc; j++)
        pr_info("resize_mxfs: %s: stale heartbeat claim: slot %d node %u epoch 0x%016llx "
                "%s key 0x%016llx\n", device, c[j].slot, c[j].node,
                (unsigned long long)c[j].epoch, c[j].flags == DLK_FLAG_ACTIVE ? "ACTIVE" :
                "RETIRE PENDING", (unsigned long long)c[j].pr_key);
    if (looked < 0) {
        pr_err("resize_mxfs: %s: refused: the mark carries no resize_mxfs owner record (a "
               "run of a tool that writes none), so whether that run passed its second "
               "look -- and the claims above were made after it -- cannot be read; nothing "
               "has been written\n", device);
        return 1;
    }
    if (!looked)
        goto clear_mark;

    /* a live node beats every DLK_HB_INTERVAL_MS: its record moves inside its
     * own death window */
    pr_info("resize_mxfs: %s: %d stale heartbeat claim(s) found; watching %llu ms "
            "(the longest writer's death window and one beat) for a beat\n", device,
            nc, (unsigned long long)wait_ms);
    {
        struct timespec ts = { (time_t)(wait_ms / 1000), (long)(wait_ms % 1000) * 1000000L };

        while (nanosleep(&ts, &ts) < 0 && errno == EINTR)
            ;
    }
    for (int j = 0; j < nc; j++) {
        uint8_t *now = NULL;
        uint64_t bo, ro;
        bool moved;

        if (posix_memalign((void **)&now, 4096, lbs) != 0 ||
            read_slot_block(fd, s, c[j].slot, now, &bo, &ro) < 0) {
            free(now);
            pr_err("resize_mxfs: %s: refused: heartbeat slot %d could not be read "
                   "again; nothing has been written\n", device, c[j].slot);
            return 1;
        }
        moved = memcmp(now + ro, c[j].blk + c[j].recoff, DLK_RECORD_SIZE) != 0;
        free(now);
        if (moved) {
            pr_err("resize_mxfs: %s: refused: heartbeat slot %d (node %u) moved while "
                   "watched: a node is mounting or mounted; nothing has been "
                   "written\n", device, c[j].slot, c[j].node);
            return 1;
        }
    }

    /* fence each one: on SCSI its key removed (on DRBD the peer Secondary).  A
     * claim made from this host (its initiator holds the key) is unregistered by
     * plain REGISTER old=its key new=0; every other is preempted with a
     * short-lived key, let go after (MXRZ KEYS) */
    if (scsi) {
        bool all_own = true;

        if (nkeys < 0) {
            pr_err("resize_mxfs: %s: refused: READ KEYS failed, so the stale claims "
                   "cannot be fenced; nothing has been written\n", device);
            return 1;
        }
        for (int k = 0; k < nkeys; k++)
            for (int j = 0; j < nc; j++) {
                struct pr_registration reg;

                if (!c[j].pr_key || keys[k] != c[j].pr_key)
                    continue;
                memset(&reg, 0, sizeof(reg));
                reg.old_key = keys[k];
                if (ioctl(fd, IOC_PR_REGISTER, &reg) == 0 &&
                    rsz_key_registered(fd, keys[k]) == 0)
                    pr_info("resize_mxfs: %s: PR key 0x%016llx (the stale claim's, this "
                            "host's) unregistered: fenced\n", device,
                            (unsigned long long)keys[k]);
                else
                    all_own = false;
            }
        if (!all_own) {
            if (rsz_tmp_register(fd, device, true) < 0)
                return 1;
            nkeys = mxfs_off_pr_read_keys(fd, keys, MXFS_OFF_PR_MAX_KEYS, &unsupported);
            nkeys = nkeys < 0 ? nkeys : rsz_distinct_keys(keys, nkeys);
            for (int k = 0; k < nkeys; k++)
                for (int j = 0; j < nc; j++)
                    if (c[j].pr_key && keys[k] == c[j].pr_key &&
                        rsz_preempt(fd, keys[k], "the stale claim's", device) < 0) {
                        (void)rsz_tmp_drop(fd, device);
                        return 1;
                    }
            if (rsz_tmp_drop(fd, device) < 0)
                return 1;
        }
        nkeys = mxfs_off_pr_read_keys(fd, keys, MXFS_OFF_PR_MAX_KEYS, &unsupported);
        if (nkeys < 0) {
            pr_err("resize_mxfs: %s: refused: READ KEYS after the fence failed; nothing "
                   "has been written\n", device);
            return 1;
        }
        for (int k = 0; k < nkeys; k++)
            for (int j = 0; j < nc; j++)
                if (c[j].pr_key && keys[k] == c[j].pr_key) {
                    pr_err("resize_mxfs: %s: refused: key 0x%016llx is still registered "
                           "after the fence; nothing has been written\n", device,
                           (unsigned long long)keys[k]);
                    return 1;
                }
    } else {
        char why[512];

        if (mxfs_off_device_writers(fd, why, sizeof(why)) != 0) {
            pr_err("resize_mxfs: %s: refused: %s; the stale claims cannot be settled "
                   "while a writer on the peer cannot be ruled out; nothing has been "
                   "written\n", device, why);
            return 1;
        }
    }

    if (0) {
clear_mark: ;
        /* the run that marked never passed its second look: it edited nothing but
         * the mark.  The mark alone is cleared, from the image read; no slot and
         * no key is touched (a stale claim may be a node that mounted and died,
         * whose peer recovery needs its key) */
        uint8_t *cur = NULL, *img = NULL;
        char why[512];
        int rc = -1;

        if (!scsi && mxfs_off_device_writers(fd, why, sizeof(why)) != 0) {
            pr_err("resize_mxfs: %s: refused: %s; the mark cannot be cleared by a plain "
                   "write while a writer on the peer cannot be ruled out; nothing has been "
                   "written\n", device, why);
            return 1;
        }
        /* a dead claim's reservation refuses an unregistered initiator's write: the
         * unmark is made under a short-lived key, the claim's own left alone */
        /* (a plain REGISTER refused here means this host's initiator already holds a
         * registration -- a stale claim's made from this host, left alone -- and a
         * registrant may write under All Registrants: the unmark goes ahead without
         * one, and the target decides) */
        /* the stopped run's run key goes before its mark (tools/mxfs_offline.h THE
         * RUN'S RESERVATION: no run key stands without a mark); its reservation
         * with it */
        if (scsi && rsz_clear_run_keys(fd, device) < 0) {
            pr_err("resize_mxfs: %s: refused: the stopped run's run key could not be "
                   "removed, or READ KEYS failed; the mark stays, nothing else written\n",
                   device);
            return 1;
        }
        mxfs_off_tolerate_run_keys = false;
        if (scsi && nkeys > 0)
            (void)rsz_tmp_register(fd, device, false);
        if (posix_memalign((void **)&cur, 4096, ss) == 0 &&
            posix_memalign((void **)&img, 4096, ss) == 0 &&
            mxfs_off_plat_read(fd, s->xfs_data_offset, cur, ss, ss) == 0 &&
            memcmp(cur, sbraw, ss) == 0) {
            memcpy(img, cur, ss);
            img[126] = 0;
            memset(img + MXFS_OFF_OWNER_OFF, 0, sizeof(struct mxfs_off_owner));
            mxfs_off_gen_set(img, mxfs_off_gen_of(cur) + 1);
            mxfs_off_sb_set_crc(img, ss);
            rc = mxfs_off_plat_caw(fd, s->xfs_data_offset, cur, img, ss);
            if (rc == -2)
                rc = write_sectors(fd, s->xfs_data_offset, img, ss) < 0 ? -1 : 0;
        }
        free(cur);
        free(img);
        (void)rsz_tmp_drop(fd, device);
        if (rc != 0) {
            pr_err("resize_mxfs: %s: refused: the mark could not be cleared (the "
                   "superblock changed, or the write failed -- a reservation this host "
                   "holds no registration under refuses it: then run resize_mxfs -r on "
                   "another node); nothing else written\n", device);
            return 1;
        }
        pr_err("resize_mxfs: %s: the run that marked this volume never passed its second "
               "look, so it changed nothing but its mark: the mark is cleared, nothing "
               "else was written.  Mount the volume on one node (it recovers the stale "
               "slots above), unmount it on every node, then run resize_mxfs again.\n",
               device);
        return 2;
    }

    /* the run passed its second look: every claim was made after it and never
     * journaled.  Each record zeroed, from the image watched. */
    for (int j = 0; j < nc; j++) {
        uint8_t *nb = NULL;
        int rc = -1;

        if (posix_memalign((void **)&nb, 4096, lbs) == 0) {
            memcpy(nb, c[j].blk, lbs);
            memset(nb + c[j].recoff, 0, DLK_RECORD_SIZE);
            rc = mxfs_off_plat_caw(fd, c[j].blkoff, c[j].blk, nb, lbs);
            if (rc == -2) {
                uint8_t *cur = NULL;

                rc = 1;
                if (posix_memalign((void **)&cur, 4096, lbs) == 0 &&
                    mxfs_off_plat_read(fd, c[j].blkoff, cur, lbs, lbs) == 0 &&
                    memcmp(cur, c[j].blk, lbs) == 0)
                    rc = write_sectors(fd, c[j].blkoff, nb, lbs) < 0 ? -1 : 0;
                free(cur);
            }
        }
        free(nb);
        if (rc != 0) {
            pr_err("resize_mxfs: %s: refused: heartbeat slot %d could not be freed (%s); "
                   "%d of %d stale claims were\n", device, c[j].slot,
                   rc == 1 ? "it changed since it was watched" : "the write failed",
                   j, nc);
            return 1;
        }
        pr_info("resize_mxfs: %s: heartbeat slot %d freed: its claim (node %u, epoch "
                "0x%016llx) was made after the run's second look (the mark says it "
                "passed), so its mount's recheck saw the mark and it journaled nothing; "
                "it did not beat in %llu ms, and its PR key is fenced\n", device,
                c[j].slot, c[j].node, (unsigned long long)c[j].epoch,
                (unsigned long long)wait_ms);
    }
    return 0;
}

/* ─── Extending a short AG in place ─── */

/*
 * Every AG but the last must be exactly sb_agblocks long: AG n begins at
 * n * agblocks, and the kernel refuses a volume whose AGF or AGI length says
 * otherwise (xfs_validate_ag_length).  A volume whose last AG is short gets a
 * new AG after it only once that AG has been extended to the full length --
 * what xfs_growfs_data_private does with xfs_ag_extend_space before it adds
 * AGs.  The extension raises the AGF and AGI lengths and puts the new range
 * [old length, new length) into the AG's free space: merged into the last free
 * extent when that one ends at the old length, else as a new extent at the end.
 *
 * Offline, with no transaction, the btrees are edited in memory and written
 * after every change has been made and checked.  Only edits that need no new
 * block are made: the bnobt's rightmost record grown or a record appended to
 * its rightmost leaf, and the cntbt record moved or inserted in a leaf with
 * room, the parents' keys fixed where a leaf's first record changed.  An edit
 * that would split a leaf or empty one refuses the resize with nothing
 * written (a free-space tree that full or that empty is not the common case;
 * the refusal says so and nothing is lost).
 */
#define BT_HDR          0x38                            /* short-form V5 header */
#define BT_LEAF_MAX     ((XFS_BLOCKSIZE - BT_HDR) / 8)      /* 505 alloc records */
#define BT_NODE_MAX     ((XFS_BLOCKSIZE - BT_HDR) / 12)     /* 336 keys + ptrs */

struct bt_blk {
    uint32_t agbno;
    bool     dirty;
    uint8_t  data[XFS_BLOCKSIZE];
};

struct bt_ctx {
    int      fd;
    uint64_t ag_off;        /* byte offset of the AG */
    uint64_t ag_abs;        /* the AG's first block, for blkno checks */
    uint32_t agno;
    uint32_t aglen;         /* the AG's length after the extension */
    uint8_t  uuid[16];      /* the filesystem's: every block must carry it */
    int      nblk;
    struct bt_blk blk[24];
};

static struct bt_blk *bt_get(struct bt_ctx *c, uint32_t agbno, uint32_t magic)
{
    struct bt_blk *b;

    for (int i = 0; i < c->nblk; i++)
        if (c->blk[i].agbno == agbno) {
            /* the one tree's pointer at a block the other tree holds */
            if (get_be32(c->blk[i].data) != magic) {
                pr_err("resize_mxfs: AG %u: block %u is a %08x btree block, reached as "
                       "a %08x one; run chk_mxfs\n", c->agno, agbno,
                       get_be32(c->blk[i].data), magic);
                return NULL;
            }
            return &c->blk[i];
        }
    if (agbno == 0 || agbno >= c->aglen) {
        pr_err("resize_mxfs: AG %u: btree pointer %u outside the AG (%u blocks)\n",
               c->agno, agbno, c->aglen);
        return NULL;
    }
    if (c->nblk >= (int)(sizeof(c->blk) / sizeof(c->blk[0]))) {
        pr_err("resize_mxfs: AG %u: btree deeper than this tool edits\n", c->agno);
        return NULL;
    }
    b = &c->blk[c->nblk];
    if (read_sectors(c->fd, c->ag_off + (uint64_t)agbno * XFS_BLOCKSIZE,
                     b->data, XFS_BLOCKSIZE) < 0)
        return NULL;
    if (get_be32(b->data) != magic ||
        get_be64(b->data + 0x10) != (c->ag_abs + agbno) * 8 ||
        get_be32(b->data + 0x30) != c->agno ||
        memcmp(b->data + 0x20, c->uuid, 16) != 0 ||
        !xfs_crc_ok(b->data, XFS_BLOCKSIZE, 0x34) ||
        get_be16(b->data + 0x06) > (get_be16(b->data + 0x04) ?
                                    BT_NODE_MAX : BT_LEAF_MAX)) {
        pr_err("resize_mxfs: AG %u: block %u is not a valid %08x btree block "
               "(magic %08x blkno %llu owner %u numrecs %u); run chk_mxfs\n",
               c->agno, agbno, magic, get_be32(b->data),
               (unsigned long long)get_be64(b->data + 0x10),
               get_be32(b->data + 0x30), get_be16(b->data + 0x06));
        return NULL;
    }
    b->agbno = agbno;
    b->dirty = false;
    c->nblk++;
    return b;
}

/* -1, 0, 1 for records/keys a, b by the tree's order: bnobt by start, cntbt by
 * (count, start) */
static int bt_cmp(bool cnt, uint32_t as, uint32_t ac, uint32_t bs, uint32_t bc)
{
    if (cnt && ac != bc)
        return ac < bc ? -1 : 1;
    if (as != bs)
        return as < bs ? -1 : 1;
    return 0;
}

#define BT_MAXLEV 8
struct bt_path {
    int            levels;
    struct bt_blk *b[BT_MAXLEV];    /* [0] the leaf ... [levels-1] the root */
    int            idx[BT_MAXLEV];  /* the child chosen in b[lev], lev >= 1 */
};

/* walk from the root to the leaf whose range holds (s, cnt): at each node the
 * last key not above it (the first when every key is above) */
static int bt_descend(struct bt_ctx *c, uint32_t magic, uint32_t root, int levels,
                      bool cnt, uint32_t s, uint32_t n, struct bt_path *p)
{
    uint32_t agbno = root;

    if (levels < 1 || levels > BT_MAXLEV) {
        pr_err("resize_mxfs: AG %u: btree level %d out of range\n", c->agno, levels);
        return -1;
    }
    p->levels = levels;
    for (int lev = levels - 1; lev >= 0; lev--) {
        struct bt_blk *b = bt_get(c, agbno, magic);
        int nr, i;

        if (!b)
            return -1;
        if (get_be16(b->data + 0x04) != lev) {
            pr_err("resize_mxfs: AG %u: block %u has level %u, expected %d; run chk_mxfs\n",
                   c->agno, agbno, get_be16(b->data + 0x04), lev);
            return -1;
        }
        p->b[lev] = b;
        if (lev == 0)
            break;
        nr = get_be16(b->data + 0x06);
        if (nr < 1) {
            pr_err("resize_mxfs: AG %u: empty btree node %u; run chk_mxfs\n", c->agno, agbno);
            return -1;
        }
        for (i = nr - 1; i > 0; i--) {
            const uint8_t *k = b->data + BT_HDR + i * 8;
            if (bt_cmp(cnt, get_be32(k), get_be32(k + 4), s, n) <= 0)
                break;
        }
        p->idx[lev] = i;
        agbno = get_be32(b->data + BT_HDR + BT_NODE_MAX * 8 + i * 4);
    }
    return 0;
}

/*
 * bt_insert and bt_delete edit leaves only: no node key changes while a plan
 * edits, and every node key is refreshed from the leaves once the plan's edits
 * are done (bt_refresh_keys).  So while the plan edits, each key is a lower
 * bound for its leaf (a delete at a leaf's front leaves the key at the record
 * it removed), and an insert lands in the leaf whose key is the last not above
 * it -- below the next leaf's key, above everything in the leaves before.  The
 * leaves can then be written in any order: deletes only remove, and an insert
 * keeps its leaf inside the bounds the unchanged keys set, so whatever subset of
 * leaves an interruption leaves written, the leaves read in order are in order,
 * and the keys on disk still guide every descent to the record.  (Raising a
 * key at the delete would let the insert that follows land in the leaf before,
 * above that leaf's old key still on disk: a rerun's descent then misses it.)
 */
static int bt_insert(struct bt_ctx *c, uint32_t magic, uint32_t root, int levels,
                     bool cnt, uint32_t s, uint32_t n)
{
    struct bt_path p;
    uint8_t *recs;
    int nr, pos;

    if (bt_descend(c, magic, root, levels, cnt, s, n, &p) < 0)
        return -1;
    recs = p.b[0]->data + BT_HDR;
    nr = get_be16(p.b[0]->data + 0x06);
    if (nr >= (int)BT_LEAF_MAX) {
        pr_err("resize_mxfs: AG %u: the %s leaf at block %u is full (%d records): "
               "adding the extension's free extent would split it, which this tool "
               "does not do; nothing has been written\n",
               c->agno, cnt ? "cntbt" : "bnobt", p.b[0]->agbno, nr);
        return -1;
    }
    for (pos = 0; pos < nr; pos++) {
        int r = bt_cmp(cnt, get_be32(recs + pos * 8), get_be32(recs + pos * 8 + 4), s, n);
        if (r == 0) {
            pr_err("resize_mxfs: AG %u: free extent [%u,%u) already in the %s; run chk_mxfs\n",
                   c->agno, s, s + n, cnt ? "cntbt" : "bnobt");
            return -1;
        }
        if (r > 0)
            break;
    }
    memmove(recs + (pos + 1) * 8, recs + pos * 8, (size_t)(nr - pos) * 8);
    put_be32(recs + pos * 8, s);
    put_be32(recs + pos * 8 + 4, n);
    put_be16(p.b[0]->data + 0x06, (uint16_t)(nr + 1));
    p.b[0]->dirty = true;
    return 0;
}

static int bt_delete(struct bt_ctx *c, uint32_t magic, uint32_t root, int levels,
                     bool cnt, uint32_t s, uint32_t n)
{
    struct bt_path p;
    uint8_t *recs;
    int nr, pos;

    if (bt_descend(c, magic, root, levels, cnt, s, n, &p) < 0)
        return -1;
    recs = p.b[0]->data + BT_HDR;
    nr = get_be16(p.b[0]->data + 0x06);
    for (pos = 0; pos < nr; pos++)
        if (bt_cmp(cnt, get_be32(recs + pos * 8), get_be32(recs + pos * 8 + 4), s, n) == 0)
            break;
    if (pos == nr) {
        pr_err("resize_mxfs: AG %u: free extent [%u,%u) not found in the %s; run chk_mxfs\n",
               c->agno, s, s + n, cnt ? "cntbt" : "bnobt");
        return -1;
    }
    if (nr == 1 && levels > 1) {
        pr_err("resize_mxfs: AG %u: moving the %s record would empty leaf %u, "
               "which this tool does not free; nothing has been written\n",
               c->agno, cnt ? "cntbt" : "bnobt", p.b[0]->agbno);
        return -1;
    }
    memmove(recs + pos * 8, recs + (pos + 1) * 8, (size_t)(nr - pos - 1) * 8);
    memset(recs + (nr - 1) * 8, 0, 8);
    put_be16(p.b[0]->data + 0x06, (uint16_t)(nr - 1));
    p.b[0]->dirty = true;
    return 0;
}

/* a free-space btree block read from disk into b and checked: magic, level,
 * blkno, owner, UUID, CRC, and a record count a block of its level can hold
 * (not 0 in a node).  0, or -1 with the reason printed */
static int bt_read_checked(int fd, const struct bt_ctx *c, uint32_t magic, uint32_t agbno,
                           int lev, uint8_t *b)
{
    const char *name = magic == MXFS_ABTC_CRC_MAGIC ? "cntbt" : "bnobt";

    if (agbno == 0 || agbno >= c->aglen ||
        read_sectors(fd, c->ag_off + (uint64_t)agbno * XFS_BLOCKSIZE, b, XFS_BLOCKSIZE) < 0 ||
        get_be32(b) != magic || get_be16(b + 0x04) != lev ||
        get_be64(b + 0x10) != (c->ag_abs + agbno) * 8 || get_be32(b + 0x30) != c->agno ||
        memcmp(b + 0x20, c->uuid, 16) != 0 || !xfs_crc_ok(b, XFS_BLOCKSIZE, 0x34)) {
        pr_err("resize_mxfs: AG %u: %s block %u (level %d) fails its checks; run chk_mxfs\n",
               c->agno, name, agbno, lev);
        return -1;
    }
    if (get_be16(b + 0x06) > (lev ? BT_NODE_MAX : BT_LEAF_MAX) ||
        (lev > 0 && get_be16(b + 0x06) == 0)) {
        pr_err("resize_mxfs: AG %u: %s block %u holds %u records at level %d; run chk_mxfs\n",
               c->agno, name, agbno, get_be16(b + 0x06), lev);
        return -1;
    }
    return 0;
}

/* walk a free-space btree's leaves left to right from disk -- down the leftmost
 * edge, then the right siblings, so no node key is trusted -- every block
 * checked, every record inside [0, aglen) and in the tree's order within and
 * across leaves (the bnobt's not overlapping), visit() called for each */
static int bt_walk(int fd, const struct bt_ctx *c, uint32_t magic, uint32_t root, int levels,
                   void (*visit)(void *arg, uint32_t s, uint32_t n), void *arg)
{
    bool cnt = magic == MXFS_ABTC_CRC_MAGIC, first = true;
    uint8_t *b;
    uint32_t agbno = root, ps = 0, pn = 0;
    int lev = levels - 1, guard = 0;

    if (levels < 1 || levels > BT_MAXLEV) {
        pr_err("resize_mxfs: AG %u: btree level %d out of range\n", c->agno, levels);
        return -1;
    }
    if (posix_memalign((void **)&b, 4096, XFS_BLOCKSIZE) != 0)
        return -1;
    for (;;) {
        if (++guard > 1 << 20 || bt_read_checked(fd, c, magic, agbno, lev, b) < 0) {
            free(b);
            return -1;
        }
        if (lev > 0) {          /* down the leftmost edge */
            agbno = get_be32(b + BT_HDR + BT_NODE_MAX * 8);
            lev--;
            continue;
        }
        for (int i = 0; i < get_be16(b + 0x06); i++) {
            uint32_t s = get_be32(b + BT_HDR + i * 8), n = get_be32(b + BT_HDR + i * 8 + 4);

            if (n == 0 || (uint64_t)s + n > c->aglen ||
                (!first && bt_cmp(cnt, ps, pn, s, n) >= 0) ||
                (!first && !cnt && s < ps + pn)) {
                pr_err("resize_mxfs: AG %u: %s record [%u,+%u) out of order, overlapping or "
                       "past %u blocks; run chk_mxfs\n", c->agno, cnt ? "cntbt" : "bnobt",
                       s, n, c->aglen);
                free(b);
                return -1;
            }
            first = false;
            ps = s;
            pn = n;
            visit(arg, s, n);
        }
        agbno = get_be32(b + 0x0C);     /* rightsib */
        if (agbno == 0xFFFFFFFF)
            break;
    }
    free(b);
    return 0;
}

struct cnt_match {
    uint32_t s;
    int      n;
    uint32_t count[8];
};

static void cnt_match_visit(void *arg, uint32_t s, uint32_t n)
{
    struct cnt_match *m = arg;

    if (s != m->s)
        return;
    if (m->n < (int)(sizeof(m->count) / sizeof(m->count[0])))
        m->count[m->n] = n;
    m->n++;
}

/*
 * The cntbt brought to hold (s, n) as the one record that starts at s.  Free
 * extents do not overlap, so a consistent cntbt holds one record per start:
 * any other record starting at s is the extent as it was before this extension
 * (the merge's old count) or as an interrupted run left it, whatever target that
 * run had and however far its writes got, and is removed.  (s, n) is inserted
 * unless it is already there.  It reads the cntbt from disk, so it must come
 * before any other cntbt edit of the plan.
 */
static int bt_cnt_reconcile(struct bt_ctx *c, uint32_t root, int levels, uint32_t s, uint32_t n)
{
    struct cnt_match m = { .s = s };
    bool have = false;

    if (bt_walk(c->fd, c, MXFS_ABTC_CRC_MAGIC, root, levels, cnt_match_visit, &m) < 0)
        return -1;
    if (m.n > (int)(sizeof(m.count) / sizeof(m.count[0]))) {
        pr_err("resize_mxfs: AG %u: %d cntbt records start at block %u; run chk_mxfs\n",
               c->agno, m.n, s);
        return -1;
    }
    for (int i = 0; i < m.n; i++) {
        if (m.count[i] == n) {
            have = true;
            continue;
        }
        if (bt_delete(c, MXFS_ABTC_CRC_MAGIC, root, levels, true, s, m.count[i]) < 0)
            return -1;
    }
    if (!have && bt_insert(c, MXFS_ABTC_CRC_MAGIC, root, levels, true, s, n) < 0)
        return -1;
    return 0;
}

/* the first key of a block (a node's key 0, a leaf's record 0) as this plan has
 * it: the plan's copy when it holds the block, else read from disk and checked */
static int bt_first_key(struct bt_ctx *c, uint32_t magic, uint32_t agbno, int lev,
                        uint8_t key[8])
{
    uint8_t *b;

    for (int i = 0; i < c->nblk; i++)
        if (c->blk[i].agbno == agbno) {
            if (get_be32(c->blk[i].data) != magic ||
                get_be16(c->blk[i].data + 0x04) != lev ||
                get_be16(c->blk[i].data + 0x06) == 0) {
                pr_err("resize_mxfs: AG %u: block %u is not a non-empty level-%d %08x "
                       "btree block; run chk_mxfs\n", c->agno, agbno, lev, magic);
                return -1;
            }
            memcpy(key, c->blk[i].data + BT_HDR, 8);
            return 0;
        }
    if (posix_memalign((void **)&b, 4096, XFS_BLOCKSIZE) != 0)
        return -1;
    if (bt_read_checked(c->fd, c, magic, agbno, lev, b) < 0) {
        free(b);
        return -1;
    }
    if (get_be16(b + 0x06) == 0) {
        pr_err("resize_mxfs: AG %u: empty btree leaf %u below a node; run chk_mxfs\n",
               c->agno, agbno);
        free(b);
        return -1;
    }
    memcpy(key, b + BT_HDR, 8);
    free(b);
    return 0;
}

/*
 * Every node key below agbno made equal to its child's first key, bottom up.
 * Run at the end of every plan, once its leaf edits are done (bt_insert): the
 * keys they left as lower bounds become exact, and so do the keys an earlier,
 * interrupted run did not reach (a commit writes leaves before nodes).  The
 * nodes are taken into the plan (and written when changed); a leaf is read from
 * the plan's copy when it has one, else from disk.
 */
static int bt_refresh_keys(struct bt_ctx *c, uint32_t magic, uint32_t agbno, int lev)
{
    struct bt_blk *b;
    int nr;

    if (lev == 0)
        return 0;
    b = bt_get(c, agbno, magic);
    if (!b)
        return -1;
    nr = get_be16(b->data + 0x06);
    if (get_be16(b->data + 0x04) != lev || nr < 1) {
        pr_err("resize_mxfs: AG %u: block %u has level %u and %d keys, expected a "
               "level-%d node; run chk_mxfs\n", c->agno, agbno, get_be16(b->data + 0x04),
               nr, lev);
        return -1;
    }
    for (int i = 0; i < nr; i++) {
        uint32_t child = get_be32(b->data + BT_HDR + BT_NODE_MAX * 8 + i * 4);
        uint8_t key[8];

        if (bt_refresh_keys(c, magic, child, lev - 1) < 0 ||
            bt_first_key(c, magic, child, lev - 1, key) < 0)
            return -1;
        if (memcmp(b->data + BT_HDR + i * 8, key, 8) != 0) {
            memcpy(b->data + BT_HDR + i * 8, key, 8);
            b->dirty = true;
        }
    }
    return 0;
}

/* an AG's header blocks (SB + AGF + AGI + AGFL sectors) read and checked: AGF and
 * AGI magic, seqno, CRC and UUID.  0, or -1 with the reason printed */
static int read_ag_hdr(int fd, uint32_t agno, uint64_t xfs_data_offset,
                       const struct xfs_sb_info *sb, uint8_t *hdr)
{
    uint8_t *agf = hdr + sectsize, *agi = hdr + 2 * sectsize;

    if (read_sectors(fd, xfs_data_offset + (uint64_t)agno * sb->agblocks * XFS_BLOCKSIZE,
                     hdr, (uint64_t)hdr_blocks() * XFS_BLOCKSIZE) < 0)
        return -1;
    if (get_be32(agf) != MXFS_AGF_MAGIC || get_be32(agf + 0x08) != agno ||
        memcmp(agf + 0x40, sb->uuid, 16) != 0 || !xfs_crc_ok(agf, sectsize, 0xD8) ||
        get_be32(agi) != MXFS_AGI_MAGIC || get_be32(agi + 0x08) != agno ||
        memcmp(agi + 0x128, sb->uuid, 16) != 0 || !xfs_crc_ok(agi, sectsize, 0x138)) {
        pr_err("resize_mxfs: AG %u: the AGF or AGI fails its checks (magic %08x/%08x, "
               "seqno %u/%u, CRC %s/%s, UUID %s/%s); run chk_mxfs\n", agno,
               get_be32(agf), get_be32(agi), get_be32(agf + 0x08), get_be32(agi + 0x08),
               xfs_crc_ok(agf, sectsize, 0xD8) ? "ok" : "bad",
               xfs_crc_ok(agi, sectsize, 0x138) ? "ok" : "bad",
               memcmp(agf + 0x40, sb->uuid, 16) ? "foreign" : "ok",
               memcmp(agi + 0x128, sb->uuid, 16) ? "foreign" : "ok");
        return -1;
    }
    return 0;
}

/* an AG's length as its headers record it -- the shorter of the AGF's and the
 * AGI's, so an extension interrupted between their writes still reads short and
 * is planned again -- or 0 when its headers fail their checks (printed) */
static uint32_t agf_length(int fd, uint32_t agno, uint64_t xfs_data_offset,
                           const struct xfs_sb_info *sb)
{
    uint8_t *hdr = calloc(hdr_blocks(), XFS_BLOCKSIZE);
    uint32_t len = 0, li;

    if (hdr && read_ag_hdr(fd, agno, xfs_data_offset, sb, hdr) == 0) {
        len = get_be32(hdr + sectsize + 0x0C);
        li = get_be32(hdr + 2 * sectsize + 0x0C);
        if (li < len)
            len = li;
    }
    free(hdr);
    return len;
}

/* the blocks an AG gives sb_fdblocks: agf_freeblks + agf_flcount + agf_btreeblks,
 * as the kernel counts them (xfs_initialize_perag_data); -1 when its headers fail */
static int64_t agf_fdblocks(int fd, uint32_t agno, uint64_t xfs_data_offset,
                            const struct xfs_sb_info *sb)
{
    uint8_t *hdr = calloc(hdr_blocks(), XFS_BLOCKSIZE);
    int64_t v = -1;

    if (hdr && read_ag_hdr(fd, agno, xfs_data_offset, sb, hdr) == 0)
        v = (int64_t)get_be32(hdr + sectsize + 0x34) + get_be32(hdr + sectsize + 0x30) +
            get_be32(hdr + sectsize + 0x3C);
    free(hdr);
    return v;
}

/*
 * One AG's extension from `from` to `to` blocks, made in two steps so that every
 * extension of a run can be planned -- read, checked, edited in memory -- before
 * anything of any of them is written.
 *
 * It is also the recovery of an interrupted run.  A commit writes the btree
 * leaves, then their nodes, then the AGI and last the AGF, with freeblks and
 * longest recomputed from the bnobt itself, so whatever an interruption leaves,
 * the next plan finds and finishes it, with `resuming` set (the primary
 * superblock still marked in progress): AGF/AGI lengths anywhere between `from`
 * and `to`; the bnobt's rightmost free extent already ending anywhere past
 * `from` -- at `to`, or short of it when the device grew again since -- and then
 * grown to `to`; the cntbt brought to hold that extent as the one record with
 * its start (bt_cnt_reconcile), whatever mix of old and new records it was left
 * with; node keys an interrupted commit did not reach refreshed with those of
 * this plan's own edits (bt_refresh_keys).  Without the mark each of those
 * states is refused as an
 * inconsistency for chk_mxfs.  The run marks the primary superblock in progress
 * before its first write and clears it last (main), so the kernel mounts none of
 * those states in between.
 */
struct ext_plan {
    struct bt_ctx *c;
    uint8_t  *hdr;
    uint32_t agno, from, to;
    uint32_t bno_root, bno_lev;
    char     what[160];
};

static void plan_free(struct ext_plan *x)
{
    free(x->c);
    free(x->hdr);
    x->c = NULL;
    x->hdr = NULL;
}

static int plan_extend(int fd, uint32_t agno, uint32_t from, uint32_t to, bool resuming,
                       uint64_t xfs_data_offset, const struct xfs_sb_info *sb,
                       struct ext_plan *x)
{
    struct bt_ctx *c;
    struct bt_path p;
    uint8_t *agf, *agi;
    uint32_t cnt_root, cnt_lev, L, LI, ls = 0, lc = 0, e = 0, s, n;
    int nr;

    memset(x, 0, sizeof(*x));
    x->agno = agno;
    x->from = from;
    x->to = to;
    x->c = c = calloc(1, sizeof(*c));
    x->hdr = calloc(hdr_blocks(), XFS_BLOCKSIZE);
    if (!c || !x->hdr) {
        pr_err("resize_mxfs: out of memory planning AG %u\n", agno);
        goto fail;
    }
    if (from >= to) {
        pr_err("resize_mxfs: AG %u: no extension from %u to %u blocks\n", agno, from, to);
        goto fail;
    }
    if (read_ag_hdr(fd, agno, xfs_data_offset, sb, x->hdr) < 0)
        goto fail;
    agf = x->hdr + sectsize;
    agi = x->hdr + 2 * sectsize;
    L = get_be32(agf + 0x0C);
    LI = get_be32(agi + 0x0C);
    /* a length past `from` only an interrupted run leaves, and it left the
     * primary superblock marked in progress */
    if (L < from || L > to || LI < from || LI > to ||
        (!resuming && (L != from || LI != from))) {
        pr_err("resize_mxfs: AG %u: AGF/AGI length %u/%u, the extension %u..%u blocks%s; "
               "run chk_mxfs\n", agno, L, LI, from, to,
               resuming ? "" : ", and no earlier run is marked in progress");
        goto fail;
    }
    c->fd = fd;
    c->agno = agno;
    c->aglen = to;
    c->ag_abs = (uint64_t)agno * sb->agblocks;
    c->ag_off = xfs_data_offset + c->ag_abs * XFS_BLOCKSIZE;
    memcpy(c->uuid, sb->uuid, 16);
    x->bno_root = get_be32(agf + 0x10);
    x->bno_lev  = get_be32(agf + 0x1C);
    cnt_root    = get_be32(agf + 0x14);
    cnt_lev     = get_be32(agf + 0x20);
    pr_verbose("  AG %u: bnobt level %u, cntbt level %u, AGF length %u\n", agno,
               x->bno_lev, cnt_lev, L);

    /* the bnobt's rightmost record */
    if (bt_descend(c, MXFS_ABTB_CRC_MAGIC, x->bno_root, (int)x->bno_lev, false, to, 0, &p) < 0)
        goto fail;
    nr = get_be16(p.b[0]->data + 0x06);
    if (nr > 0) {
        ls = get_be32(p.b[0]->data + BT_HDR + (nr - 1) * 8);
        lc = get_be32(p.b[0]->data + BT_HDR + (nr - 1) * 8 + 4);
        e = ls + lc;
    }
    if (nr > 0 && e > to) {
        pr_err("resize_mxfs: AG %u: free extent [%u,%u) runs past %u blocks; run chk_mxfs\n",
               agno, ls, e, to);
        goto fail;
    }
    if (nr > 0 && e > from) {
        /* the bnobt already frees part or all of the extension: an earlier run
         * wrote it and was interrupted before its AGF (a commit writes the trees
         * first), whatever its target was -- this one's, or a smaller one when
         * the device has grown again since.  That run marked the primary in
         * progress; without the mark this is a free extent past the AG's end,
         * not this tool's to fix.  Its start is the old last extent's (it was
         * merged) or `from` (it was appended), never past `from`. */
        if (!resuming || ls > from) {
            pr_err("resize_mxfs: AG %u: free extent [%u,%u) runs past the AG's length %u%s; "
                   "run chk_mxfs\n", agno, ls, e, from,
                   resuming ? "" : ", and no earlier run is marked in progress");
            goto fail;
        }
        s = ls;
        n = to - ls;
        if (e < to) {
            put_be32(p.b[0]->data + BT_HDR + (nr - 1) * 8 + 4, n);
            p.b[0]->dirty = true;
            snprintf(x->what, sizeof(x->what), "free extent [%u,%u), an interrupted run's, "
                     "grown to [%u,%u)", ls, e, ls, to);
        } else {
            snprintf(x->what, sizeof(x->what), "free extent [%u,%u), an interrupted run's, "
                     "already in place", ls, e);
        }
    } else if (nr > 0 && e == from) {
        /* merge: the rightmost record grows to the new end (its start, the
         * bnobt's order, stays; a parent key holding it as a first record is
         * refreshed below, as the kernel refreshes it) */
        s = ls;
        n = to - ls;
        put_be32(p.b[0]->data + BT_HDR + (nr - 1) * 8 + 4, n);
        p.b[0]->dirty = true;
        snprintf(x->what, sizeof(x->what), "free extent [%u,%u) grown to [%u,%u)",
                 ls, e, ls, to);
    } else {
        /* append: a new free extent [from, to) after the last one */
        s = from;
        n = to - from;
        if (bt_insert(c, MXFS_ABTB_CRC_MAGIC, x->bno_root, (int)x->bno_lev, false, s, n) < 0)
            goto fail;
        snprintf(x->what, sizeof(x->what), "free extent [%u,%u) added", from, to);
    }
    /* the cntbt: (s, n) the one record starting at s -- the merge's old record
     * moved, and whatever an interrupted run left starting there removed */
    if (bt_cnt_reconcile(c, cnt_root, (int)cnt_lev, s, n) < 0)
        goto fail;
    /* every node key made exact: those the edits above left as lower bounds,
     * and those an interrupted commit did not reach */
    if (bt_refresh_keys(c, MXFS_ABTB_CRC_MAGIC, x->bno_root, (int)x->bno_lev - 1) < 0 ||
        bt_refresh_keys(c, MXFS_ABTC_CRC_MAGIC, cnt_root, (int)cnt_lev - 1) < 0)
        goto fail;
    put_be32(agf + 0x0C, to);
    put_be32(agi + 0x0C, to);
    return 0;
fail:
    plan_free(x);
    return -1;
}

/* walk the bnobt's leaves left to right from disk: the sum and the longest of its
 * records, each block checked, every record inside [0, aglen) and in order */
struct free_sum {
    uint64_t sum;
    uint32_t longest;
};

static void free_sum_visit(void *arg, uint32_t s, uint32_t n)
{
    struct free_sum *f = arg;

    (void)s;
    f->sum += n;
    if (n > f->longest)
        f->longest = n;
}

static int bt_walk_free(int fd, const struct bt_ctx *c, uint32_t root, int levels,
                        uint64_t *sum, uint32_t *longest)
{
    struct free_sum f = { 0, 0 };

    if (bt_walk(fd, c, MXFS_ABTB_CRC_MAGIC, root, levels, free_sum_visit, &f) < 0)
        return -1;
    *sum = f.sum;
    *longest = f.longest;
    return 0;
}

/* write a planned extension: the btree blocks, then the AGF and AGI with the
 * lengths and the free-space counters recomputed from the bnobt as written */
static int commit_extend(int fd, struct ext_plan *x)
{
    struct bt_ctx *c = x->c;
    uint8_t *agf = x->hdr + sectsize, *agi = x->hdr + 2 * sectsize;
    uint64_t sum;
    uint32_t longest;

    /* leaves first, then nodes a level at a time upward.  Until the nodes are
     * written the old keys on disk stay lower bounds that guide every descent
     * (bt_insert), whichever leaves an interruption leaves written, and the
     * rerun's plan makes them exact (bt_refresh_keys).  A node written before
     * its leaf could instead hold a key above records the leaf still has, and a
     * descent would pass them by. */
    for (int lev = 0, nw = 0; lev < BT_MAXLEV; lev++) {
        for (int i = 0; i < c->nblk; i++) {
            char stage[24];

            if (!c->blk[i].dirty || get_be16(c->blk[i].data + 0x04) != lev)
                continue;
            xfs_set_crc(c->blk[i].data, XFS_BLOCKSIZE, 0x34);
            if (write_sectors(fd, c->ag_off + (uint64_t)c->blk[i].agbno * XFS_BLOCKSIZE,
                              c->blk[i].data, XFS_BLOCKSIZE) < 0)
                return -1;
            test_stop("btree1");    /* one tree's leaf written, the other's not */
            snprintf(stage, sizeof(stage), "write%d", ++nw);
            test_stop(stage);       /* the first nw blocks written */
        }
        if (lev == 0)
            test_stop("leaves");    /* every leaf written, no node */
    }
    test_stop("btrees");
    if (bt_walk_free(fd, c, x->bno_root, (int)x->bno_lev, &sum, &longest) < 0)
        return -1;
    put_be32(agf + 0x34, (uint32_t)sum);
    put_be32(agf + 0x38, longest);
    xfs_set_crc(agf, sectsize, 0xD8);
    xfs_set_crc(agi, sectsize, 0x138);
    /* the AGF and AGI sectors alone: the planned header copy also holds the AG's
     * superblock sector as it was read, and for AG 0 at 512 bytes that is the
     * primary, which now carries the run's in-progress mark.  The AGI first: an
     * interruption between the two leaves the AGF short, and a rerun selects a
     * short AG by the shorter of the two lengths (agf_length) */
    if (write_sectors(fd, c->ag_off + 2 * sectsize, agi, sectsize) < 0)
        return -1;
    test_stop("agi");
    if (write_sectors(fd, c->ag_off + sectsize, agf, sectsize) < 0)
        return -1;
    pr_info("  AG %u: %u -> %u blocks, %s; freeblks %llu longest %u\n", x->agno, x->from,
            x->to, x->what, (unsigned long long)sum, longest);
    return 0;
}

/* ─── MXFS super CRC helper ─── */

/*
 * MXFS super CRC: crc32c(~0U, buf, 4096) with crc field zeroed, NOT complemented.
 */
static uint32_t mxfs_super_crc(const struct mxfs_ondisk_super *sup)
{
    struct mxfs_ondisk_super tmp;
    memcpy(&tmp, sup, sizeof(tmp));
    tmp.crc = 0;
    return crc32c(~0U, &tmp, sizeof(tmp));
}

/* ─── Usage ─── */

static void usage(const char *prog)
{
    fprintf(stderr,
            "Usage: %s [-v] [-n] [-r [-D HOST]] [-V] DEVICE\n"
            "\n"
            "Grow an MXFS filesystem after the underlying device has been expanded.\n"
            "Offline: no node may have it mounted, and one run at a time.\n"
            "\n"
            "  -v    Verbose output\n"
            "  -n    Dry run (show what would be done, don't write)\n"
            "  -r    Resume: finish a run that did not complete (its mark is on the\n"
            "        primary superblock).  Only a run shown to be over is taken\n"
            "        over: run it on the host that run was on (after that host\n"
            "        rebooted, if it went down).\n"
            "  -D HOST  With -r: the host the unfinished run was on is down for good\n"
            "        (powered off, never to run that resize again); 'unknown' for a\n"
            "        mark that names no host.\n"
            "  -V    Print version and exit\n",
            prog);
}

/* ─── Main ─── */

int main(int argc, char *argv[])
{
    const char *device = NULL;
    int opt, fd;
    struct stat st;
    bool is_blkdev;
    uint64_t new_device_size;
    char hbuf1[64], hbuf2[64], hbuf3[64], hbuf4[64];

    /* MXFS super */
    struct mxfs_ondisk_super msup;
    uint32_t computed_crc;

    /* XFS superblock: read as a whole filesystem block, which an O_DIRECT
     * descriptor can read on a device of either logical block size */
    uint8_t xfs_sb_raw[XFS_BLOCKSIZE];
    struct xfs_sb_info sb;

    /* Resize geometry */
    uint64_t new_xfs_data_size;
    uint64_t new_dblocks;
    uint32_t old_agcount;
    uint32_t new_agcount;
    uint32_t new_last_agblocks;
    uint64_t added_freeblks;
    uint32_t agno;
    /* the old last AG's length before and after its extension, and the AGs
     * before it found short (left by an earlier resize) with their lengths */
    uint32_t old_last_len = 0, new_last_len = 0, last_agf_len = 0;
    uint32_t repair_ag[64], repair_len[64];
    int nrepair = 0;
    /* every extension, planned before anything is written */
    static struct ext_plan plans[65];
    int nplan = 0;
    /* the primary superblock says an earlier run did not finish */
    bool resuming = false;
    /* the heartbeat table as the plan was made from it, and again after the
     * mark: a byte that differs is a node that mounted or unmounted between */
    static uint8_t slots0[DLK_HB_SLOTS * DLK_RECORD_SIZE];
    static uint8_t slots3[DLK_HB_SLOTS * DLK_RECORD_SIZE];
    /* the envelope as first read; the primary superblock sector as this run
     * marked it (the image every later phase checks is still there) */
    static struct mxfs_ondisk_super msup0;
    static uint8_t mark_img[XFS_BLOCKSIZE] __attribute__((aligned(4096)));
    bool have_mark = false;
    /* the owner record this run's mark carries: its run key (THE RUN'S RESERVATION) */
    struct mxfs_off_owner run_owner;

    /* line-buffered, so a log of this run (a pipe) keeps the errors, which go
     * to stderr unbuffered, in order with the progress lines */
    setvbuf(stdout, NULL, _IOLBF, 0);
    /* every passthrough write and COMPARE AND WRITE that lands is kept for the
     * read-back before 'done' (rb_verify) */
    mxfs_off_write_note = rb_note;
    mxfs_off_caw_note = rb_note_caw;

    while ((opt = getopt(argc, argv, "vnrD:V")) != -1) {
        switch (opt) {
        case 'v':
            opt_verbose = true;
            break;
        case 'r':
            opt_resume = true;
            break;
        case 'D':
            /* with -r: the host of the run that holds the mark, down for good
             * (TAKING A RUN OVER) */
            opt_owner_down = optarg;
            break;
        case 'n':
            opt_dryrun = true;
            break;
        case 'V':
            printf("resize_mxfs version %s\n", RESIZE_MXFS_VERSION);
            return 0;
        default:
            usage(argv[0]);
            return 1;
        }
    }

    if (optind >= argc) {
        usage(argv[0]);
        return 1;
    }

    device = argv[optind];

    /* Validate device/file exists */
    if (stat(device, &st) < 0) {
        pr_err("resize_mxfs: %s: %s\n", device, strerror(errno));
        return 1;
    }

    is_blkdev = S_ISBLK(st.st_mode);
    mxfs_off_is_blkdev = is_blkdev;
    if (!is_blkdev && !S_ISREG(st.st_mode)) {
        pr_err("resize_mxfs: %s: not a block device or regular file\n", device);
        return 1;
    }

    /*
     * Open device for reading first (validation phase).
     *
     * 0.89.6 (ledger D-A-TEST-HARNESS-CAN-REPORT-A-VERDICT-ABOUT-MXFS,
     * buffered-reader class): the geometry every later decision is made
     * from is read here, so this descriptor is direct too — a buffered read
     * on a node where another opener holds the device returns the page
     * cache's first image, not the platter (measured s67e), and a resize
     * planned from that image would be applied to a different filesystem.
     * On a block device there is no fallback, and O_EXCL refuses a device
     * this node has mounted.  A regular-file image (the unit-test target
     * class) may be opened buffered when the file's filesystem has no
     * direct I/O, and says so.
     */
    fd = open(device, O_RDWR | O_DIRECT | (is_blkdev ? O_EXCL : 0));
    if (fd < 0 && !is_blkdev && (errno == EINVAL || errno == EOPNOTSUPP)) {
        pr_info("resize_mxfs: %s: no direct I/O on this file's filesystem; "
                "reading the image buffered\n", device);
        fd = open(device, O_RDWR);
    }
    if (fd < 0) {
        if (errno == EBUSY)
            pr_err("resize_mxfs: %s: device is busy (mounted on this node?)\n",
                   device);
        else
            pr_err("resize_mxfs: %s: %s\n", device, strerror(errno));
        return 1;
    }

    /* ─── Step 1: Get new device size ─── */

    if (is_blkdev) {
        if (ioctl(fd, BLKGETSIZE64, &new_device_size) < 0) {
            pr_err("resize_mxfs: %s: cannot get device size: %s\n",
                   device, strerror(errno));
            close(fd);
            return 1;
        }
    } else {
        new_device_size = (uint64_t)st.st_size;
    }

    /* ─── Step 2: Read and validate MXFS super ─── */

    if (read_sectors(fd, 0, &msup, sizeof(msup)) < 0) {
        close(fd);
        return 1;
    }

    if (msup.magic != MXFS_FORMAT_MAGIC) {
        pr_err("resize_mxfs: %s: bad MXFS magic (0x%08x, expected 0x%08x)\n",
               device, msup.magic, MXFS_FORMAT_MAGIC);
        close(fd);
        return 1;
    }

    if (msup.version < MXFS_FORMAT_VERSION_MIN || msup.version > MXFS_FORMAT_VERSION) {
        pr_err("resize_mxfs: %s: unsupported MXFS version %u (expected %u..%u)\n",
               device, msup.version, MXFS_FORMAT_VERSION_MIN, MXFS_FORMAT_VERSION);
        close(fd);
        return 1;
    }

    computed_crc = mxfs_super_crc(&msup);
    if (msup.crc != computed_crc) {
        pr_err("resize_mxfs: %s: MXFS super CRC mismatch "
               "(on-disk 0x%08x, computed 0x%08x)\n",
               device, msup.crc, computed_crc);
        close(fd);
        return 1;
    }

    /* a format this tool does not know: it cannot tell what it would break */
    if (msup.flags & ~MXFS_FORMAT_F_KNOWN) {
        pr_err("resize_mxfs: %s: the envelope carries flags 0x%x this tool does not "
               "know; it is older than the format\n", device,
               msup.flags & ~MXFS_FORMAT_F_KNOWN);
        close(fd);
        return 1;
    }

    pr_verbose("MXFS super validated: magic=0x%08x version=%u crc=0x%08x\n",
               msup.magic, msup.version, msup.crc);
    pr_verbose("  device_size=%llu xfs_data_offset=%llu xfs_data_size=%llu\n",
               (unsigned long long)msup.device_size,
               (unsigned long long)msup.xfs_data_offset,
               (unsigned long long)msup.xfs_data_size);

    /* every read from here on comes off the platter (read_sectors) */
    mxfs_off_lbs = mxfs_super_lbs(&msup);
    msup0 = msup;
    if (run_exclusion() && mxfs_off_sg_probe(fd, "resize_mxfs", device) < 0) {
        close(fd);
        return 1;
    }

    /* ─── Step 3: a device smaller than the envelope says is never right ─── */

    /* (a device that has not grown is decided in step 5: a volume an earlier
     * resize_mxfs left with a short AG before the last is repaired without
     * growing anything) */
    if (new_device_size < msup.device_size) {
        pr_err("resize_mxfs: %s: device size (%s) is smaller than the "
               "filesystem's (%s)\n",
               device,
               human_size(new_device_size, hbuf1, sizeof(hbuf1)),
               human_size(msup.device_size, hbuf2, sizeof(hbuf2)));
        close(fd);
        return 1;
    }

    /* ─── Step 4: Read existing XFS superblock ─── */

    if (mxfs_off_plat_read(fd, msup.xfs_data_offset, xfs_sb_raw, XFS_BLOCKSIZE,
                  mxfs_super_lbs(&msup)) < 0) {
        close(fd);
        return 1;
    }

    parse_xfs_sb(xfs_sb_raw, &sb);
    resuming = xfs_sb_raw[126] != 0;        /* sb_inprogress */
    /* a mark another offline tool owns (its owner record, tools/mxfs_offline.h)
     * is never this tool's to resume: a chk_mxfs repair or an mxfs_admin change
     * in progress, or stopped, is finished by chk_mxfs -y -r */
    if (resuming && run_exclusion() &&
        mxfs_off_mark_owner(xfs_sb_raw, NULL) != MXFS_OFF_TOOL_RESIZE) {
        struct mxfs_off_owner o;
        uint32_t own = mxfs_off_mark_owner(xfs_sb_raw, &o);

        pr_err("resize_mxfs: %s: the primary superblock is marked in progress by %s "
               "(host %.40s): that run is in progress on some node, or stopped before "
               "it finished.  Nothing has been written.  When none runs on any node, "
               "run chk_mxfs -y -r to finish it, then resize again.\n", device,
               mxfs_off_tool_name(own), o.host);
        close(fd);
        return 1;
    }
    /* A mark is a run that did not finish -- or one running now on another
     * node, which this run cannot tell apart from here.  Only the operator can
     * say no resize_mxfs is running anywhere (-r). */
    if (resuming && run_exclusion() && !opt_resume && !opt_dryrun) {
        pr_err("resize_mxfs: %s: the primary superblock is marked in progress "
               "(sb_inprogress=%u): another resize_mxfs is running on some node, or "
               "an earlier run did not finish.  Nothing has been written.  When no "
               "resize_mxfs is running on any node, run again with -r to finish "
               "it.\n", device, xfs_sb_raw[126]);
        close(fd);
        return 1;
    }
    if (!mxfs_off_format_ok(&msup, "resize_mxfs", device)) {
        close(fd);
        return 1;
    }
    if (resuming)
        pr_info("resize_mxfs: %s: the primary superblock is marked in progress by an "
                "earlier run that did not finish: resuming it\n", device);

    if (sb.magic != MXFS_SB_MAGIC) {
        pr_err("resize_mxfs: %s: bad XFS magic at offset %llu "
               "(0x%08x, expected 0x%08x)\n",
               device, (unsigned long long)msup.xfs_data_offset,
               sb.magic, MXFS_SB_MAGIC);
        close(fd);
        return 1;
    }

    /* The sector is the logical block the volume was formatted for
     * (docs/4kn-support.md), and the device must still have it: new AG
     * headers are placed and checksummed by it. */
    if (sb.sectsize != mxfs_super_lbs(&msup) ||
        (sb.sectsize != 512 && sb.sectsize != 4096)) {
        pr_err("resize_mxfs: %s: XFS sector size %u is not the %u-byte logical "
               "block the envelope records\n", device, sb.sectsize,
               mxfs_super_lbs(&msup));
        close(fd);
        return 1;
    }
    if (is_blkdev) {
        int lbs = 0;

        if (ioctl(fd, BLKSSZGET, &lbs) < 0 || (uint32_t)lbs != sb.sectsize) {
            pr_err("resize_mxfs: %s: this volume was formatted for %u-byte "
                   "logical blocks and the device has %d-byte ones\n",
                   device, sb.sectsize, lbs);
            close(fd);
            return 1;
        }
    }
    sectsize = sb.sectsize;

    /* The primary is rewritten into itself and into every secondary, the old
     * ones and the new, each with a fresh CRC.  A field this tool does not
     * cross-check (the root inode, the inode geometry, a feature word) that
     * went bad in the primary would then be in every copy with a valid CRC and
     * no good copy left for chk_mxfs to restore from.  A run that stopped
     * after its in-progress mark wrote it with its CRC (step 7), so a resumed
     * primary passes here. */
    if (!xfs_crc_ok(xfs_sb_raw, sectsize, 224)) {
        pr_err("resize_mxfs: %s: the primary XFS superblock's CRC does not match "
               "its contents; nothing has been written: run chk_mxfs\n", device);
        close(fd);
        return 1;
    }
    /* every superblock this run writes is built from this image (build_sb_from_image) */
    sb_base_img = xfs_sb_raw;

    if (sb.blocksize != XFS_BLOCKSIZE) {
        pr_err("resize_mxfs: %s: unexpected XFS blocksize %u (expected %u)\n",
               device, sb.blocksize, XFS_BLOCKSIZE);
        close(fd);
        return 1;
    }

    pr_verbose("XFS superblock at offset %llu:\n",
               (unsigned long long)msup.xfs_data_offset);
    pr_verbose("  dblocks=%llu agcount=%u agblocks=%u fdblocks=%llu\n",
               (unsigned long long)sb.dblocks, sb.agcount,
               sb.agblocks, (unsigned long long)sb.fdblocks);

    /* ─── Step 4a: -r takes over only a run proven over (TAKING A RUN OVER);
     *     a short-lived key an interrupted run left is removed (MXRZ KEYS); then
     *     the stale claims settled, or the mark of a run that edited nothing
     *     cleared (A CLAIM THAT NEVER MOUNTED) ─── */

    if (!opt_dryrun && run_exclusion()) {
        /* an image file: two runs on this host kept apart from here on, the settle
         * included (step 7 locks the descriptor it reopens) */
        if (!is_blkdev && flock(fd, LOCK_EX | LOCK_NB) < 0) {
            pr_err("resize_mxfs: %s: another process holds this image (flock: %s); "
                   "nothing has been written\n", device, strerror(errno));
            close(fd);
            return 1;
        }
        if (resuming && opt_resume && !rsz_owner_over(xfs_sb_raw, device)) {
            close(fd);
            return 1;
        }
        /* a takeover on DRBD (tools/mxfs_offline.h THE DRBD RUN FENCE): the stopped run's
         * fence is lifted for the look, and this run's taken right after it -- before the
         * settle below writes and before the planning phase, so the peer, seen Secondary,
         * is never promotable over the stopped run's mark (DRBD run fence re-review F13,
         * O2).  A look that refuses makes the stopped run's fence again, as this run's,
         * for the next takeover to lift */
        if (resuming && opt_resume && mxfs_off_drbd_fence_wanted(fd)) {
            char why[1024];

            if (mxfs_off_drbd_fence_inherit(fd, "resize_mxfs", device, true) != 0) {
                close(fd);
                return 1;
            }
            if (mxfs_off_device_writers(fd, why, sizeof(why)) != 0) {
                pr_err("resize_mxfs: %s: refused: %s; nothing has been written\n", device,
                       why);
                if (mxfs_off_drbd_block_wanted()) {
                    printf("  DRBD: the stopped run's mark stands; making its fence again\n");
                    fflush(stdout);
                    if (mxfs_off_drbd_fence_take(fd, "resize_mxfs", device, true) != 0)
                        pr_err("resize_mxfs: %s: the stopped run's DRBD fence could NOT be "
                               "made again in full (above): until a takeover finishes, keep "
                               "the peer Secondary\n", device);
                }
                close(fd);
                return 1;
            }
            if (mxfs_off_drbd_fence_take(fd, "resize_mxfs", device, true) != 0) {
                close(fd);
                return 1;
            }
        }
        /* the stopped run's own run keys (tools/mxfs_offline.h THE RUN'S RESERVATION)
         * are not writers to refuse on: this run preempts them before it moves the
         * mark on (step 7), or before it clears a mark that edited nothing */
        if (resuming && opt_resume)
            mxfs_off_tolerate_run_keys = true;
        /* a takeover that retires the stopped run's commands (below) preempts with
         * abort a short-lived key the stopped run's settle left too: its unmark may
         * have been written under one */
        bool rsz_retire = resuming && opt_resume && mxfs_off_resv_wanted(fd) &&
                     mxfs_off_takeover_preempt_on();
        /* no run can be using one now: no mark, or a mark whose run is over */
        if ((!resuming || opt_resume) && !rsz_retire && rsz_clear_tool_keys(fd, device) < 0) {
            pr_err("resize_mxfs: %s: refused: a short-lived PR key an interrupted run "
                   "left could not be removed, or READ KEYS failed; nothing has been "
                   "written\n", device);
            close(fd);
            return 1;
        }
        /* the stopped run's own run keys and their reservation (tools/mxfs_offline.h
         * THE RUN'S RESERVATION), its owner proven over: removed before the settle,
         * whose short-lived key this host's nexus could not register while it held
         * one, and whose writes the stopped run's reservation would refuse (code
         * review R7).  The mark stands meanwhile; step 7 takes this run's own.
         * Removed by PREEMPT AND ABORT from another path of each nexus, so a write the
         * stopped run left queued at the target is retired before this run writes
         * (tools/mxfs_offline.h THE TAKEOVER RETIRES THE STOPPED RUN'S COMMANDS); a
         * plain unregister of a key this host's nexus holds would take it out of the
         * table and leave that write free to land after this run's
         * (D-RESIZE-STOPPED-RUN-QUEUED-WRITE-NOT-ABORTED).  MXFS_OFF_TAKEOVER_PREEMPT=0
         * is the control: the plain unregister, as before. */
        if (resuming && opt_resume) {
            int krc;

            if (rsz_retire)
                krc = mxfs_off_takeover_retire_release(fd, "resize_mxfs", device,
                                                       MXFS_OFF_RUN_KEY_PREFIX |
                                                       (rsz_new_key() & 0xFFFFFFFFULL),
                                                       rsz_tool_key);
            else
                krc = rsz_clear_run_keys(fd, device);
            if (krc < 0) {
                pr_err("resize_mxfs: %s: refused: the stopped run's run key could not be "
                       "retired, or READ KEYS failed; nothing has been written\n", device);
                close(fd);
                return 1;
            }
        }
        if (resuming && opt_resume && settle_claims()) {
            int src = settle_stale_claims(fd, &msup, xfs_sb_raw, sectsize, device);

            if (src != 0) {
                /* 2: the stopped run's mark cleared, so no run's mark stands and the
                 * DRBD fence goes; 1: refused, the mark stands and keeps its fence */
                if (src == 2)
                    (void)mxfs_off_drbd_fence_drop(fd, "resize_mxfs", device);
                close(fd);
                return 1;
            }
        }
    }

    /* ─── Step 4b: no journal slice may hold unreplayed transactions ─── */

    {
        char why[1024];
        int n = scan_unreplayed(fd, &msup, why, sizeof(why), slots0);

        if (n != 0) {
            pr_err("resize_mxfs: %s: refused: %s%s.  A journal slice that no mount "
                   "has replayed, or a node that still has the volume mounted, "
                   "would land on what this tool writes.  Mount the filesystem "
                   "once (the mounting node replays), unmount it cleanly on every "
                   "node, and run resize_mxfs again.\n", device,
                   n < 0 ? "the disklock region could not be read" : why,
                   n < 0 ? "" : "");
            close(fd);
            return 1;
        }
        /* a takeover on DRBD lifts the stopped run's fence first, so the look sees
         * the peer as it is; a fresh run lifts a stopped run's fence that left no
         * mark (tools/mxfs_offline.h THE DRBD RUN FENCE) */
        if (run_exclusion() && !opt_dryrun &&
            mxfs_off_drbd_fence_inherit(fd, "resize_mxfs", device, resuming) != 0) {
            close(fd);
            return 1;
        }
        if (run_exclusion() && mxfs_off_device_writers(fd, why, sizeof(why)) != 0) {
            pr_err("resize_mxfs: %s: refused: %s.  Unmount the volume on every node "
                   "(and stop any unit that mounts it) first; nothing has been "
                   "written.\n", device, why);
            close(fd);
            return 1;
        }
    }

    /* ─── Step 5: Calculate new geometry ─── */

    /*
     * AG n begins at n * agblocks, and every AG but the last must be exactly
     * agblocks long.  So: first any AG before the last that is short -- what an
     * earlier resize_mxfs left, adding AGs after a short last AG without
     * extending it (D-RESIZE-MXFS-LEAVES-OLD-LAST-AG-SHORT-SO-THE-GROWN-VOLUME-
     * WONT-MOUNT) -- is extended to agblocks, which needs no growth of the
     * device; then the old last AG is extended toward agblocks as far as the
     * device allows (xfs_ag_extend_space's job in xfs_growfs_data_private);
     * only once it is full are whole AGs added, and a final short one only when
     * it has at least MIN_AG_BLOCKS (XFS_MIN_AG_BLOCKS: a smaller remainder is
     * left unused, as the kernel's growfs rounds it off).
     */

    old_agcount = sb.agcount;
    {
        uint64_t max_xfs_blocks;    /* blocks from xfs_data_offset to the end */
        uint64_t last_start = (uint64_t)(old_agcount - 1) * sb.agblocks;
        uint64_t avail_for_new = 0;
        uint32_t full_new_ags = 0;
        uint32_t remainder = 0;
        bool grown;

        max_xfs_blocks = (new_device_size - msup.xfs_data_offset) / XFS_BLOCKSIZE;
        old_last_len = (uint32_t)(sb.dblocks - last_start);

        /* the AGs before the last: each must be agblocks long, or short (left by
         * an earlier resize) and then repaired */
        nrepair = 0;
        for (agno = 0; agno + 1 < old_agcount; agno++) {
            uint32_t len = agf_length(fd, agno, msup.xfs_data_offset, &sb);

            if (len == 0 || len > sb.agblocks || len < new_ag_header_blocks()) {
                pr_err("resize_mxfs: %s: AG %u's AGF cannot be read or says length "
                       "%u (agblocks %u); run chk_mxfs\n", device, agno, len,
                       sb.agblocks);
                close(fd);
                return 1;
            }
            if (len < sb.agblocks) {
                if (nrepair >= (int)(sizeof(repair_ag) / sizeof(repair_ag[0]))) {
                    pr_err("resize_mxfs: %s: more short AGs than this tool repairs "
                           "in one run\n", device);
                    close(fd);
                    return 1;
                }
                repair_ag[nrepair] = agno;
                repair_len[nrepair] = len;
                nrepair++;
            }
        }
        {
            uint32_t len = agf_length(fd, old_agcount - 1, msup.xfs_data_offset, &sb);

            /* longer than the superblock's remainder only after a run that
             * extended it and was interrupted before its superblock (the
             * primary superblock then still says in progress): finished below */
            if (len < old_last_len || len > sb.agblocks ||
                (len > old_last_len && !resuming)) {
                pr_err("resize_mxfs: %s: the last AG's AGF says length %u, the "
                       "superblock %u (dblocks %llu)%s; run chk_mxfs\n", device, len,
                       old_last_len, (unsigned long long)sb.dblocks,
                       len > old_last_len && !resuming ?
                       ", and no earlier run is marked in progress" : "");
                close(fd);
                return 1;
            }
            last_agf_len = len;
            if (len > old_last_len)
                pr_info("resize_mxfs: %s: the last AG was extended to %u blocks by an "
                        "earlier run that did not finish (the superblock says %u): "
                        "finishing it\n", device, len, old_last_len);
        }

        /* the data area, not the envelope's device size, decides: an
         * interrupted run may have rewritten the envelope already */
        grown = max_xfs_blocks > sb.dblocks;
        /* resuming, there is always something to do: at least the commit (the
         * free-block count, the secondaries, the envelope and the primary with
         * the mark cleared) -- a repair-only run interrupted after its last AGF
         * leaves no short AG and no growth, and must still be finished */
        if (!grown && nrepair == 0 && !resuming) {
            pr_err("resize_mxfs: %s: new device size (%s, %llu XFS blocks) is not "
                   "larger than the current filesystem (%s, %llu blocks), and no AG "
                   "needs repair\n", device,
                   human_size(new_device_size, hbuf1, sizeof(hbuf1)),
                   (unsigned long long)max_xfs_blocks,
                   human_size(msup.device_size, hbuf2, sizeof(hbuf2)),
                   (unsigned long long)sb.dblocks);
            close(fd);
            return 1;
        }

        new_last_len = old_last_len;
        if (grown) {
            uint64_t fit = max_xfs_blocks - last_start;

            new_last_len = fit >= sb.agblocks ? sb.agblocks : (uint32_t)fit;
            if (new_last_len < old_last_len)
                new_last_len = old_last_len;
            if (new_last_len == sb.agblocks &&
                max_xfs_blocks > (uint64_t)old_agcount * sb.agblocks) {
                avail_for_new = max_xfs_blocks - (uint64_t)old_agcount * sb.agblocks;
                full_new_ags = (uint32_t)(avail_for_new / sb.agblocks);
                remainder = (uint32_t)(avail_for_new -
                                       (uint64_t)full_new_ags * sb.agblocks);
                if (remainder > 0 && remainder < MIN_AG_BLOCKS)
                    remainder = 0;
            }
        }

        if (new_last_len < last_agf_len) {
            pr_err("resize_mxfs: %s: an earlier run extended the last AG to %u blocks, "
                   "and the device now holds only %u of it; give the device back its "
                   "size and run resize_mxfs -r\n", device, last_agf_len, new_last_len);
            close(fd);
            return 1;
        }
        new_agcount = old_agcount + full_new_ags + (remainder > 0 ? 1 : 0);
        new_last_agblocks = (remainder > 0) ? remainder : sb.agblocks;
        if (new_agcount > old_agcount)
            new_dblocks = (uint64_t)(new_agcount - 1) * sb.agblocks + new_last_agblocks;
        else
            new_dblocks = last_start + new_last_len;
        if (new_dblocks == sb.dblocks && nrepair == 0 && !resuming) {
            pr_err("resize_mxfs: %s: the device grew by less than one usable block "
                   "(%llu XFS blocks fit, the filesystem has %llu): nothing to do\n",
                   device, (unsigned long long)max_xfs_blocks,
                   (unsigned long long)sb.dblocks);
            close(fd);
            return 1;
        }
        new_xfs_data_size = new_dblocks * XFS_BLOCKSIZE;

        /* free blocks the new AGs bring; the extensions add theirs when made */
        added_freeblks = 0;
        for (agno = old_agcount; agno < new_agcount; agno++) {
            uint32_t this_aglen;
            if (agno == new_agcount - 1 && remainder > 0)
                this_aglen = remainder;
            else
                this_aglen = sb.agblocks;
            added_freeblks += this_aglen - new_ag_header_blocks();
        }
        if (grown && avail_for_new > 0 && remainder == 0 &&
            avail_for_new % sb.agblocks)
            pr_info("resize_mxfs: %llu block(s) at the end of the device are below "
                    "the %u-block minimum for an AG and stay unused\n",
                    (unsigned long long)(avail_for_new % sb.agblocks), MIN_AG_BLOCKS);
    }

    /* ─── Print resize plan ─── */

    pr_info("resize_mxfs v%s — growing %s\n", RESIZE_MXFS_VERSION, device);
    pr_info("Old device size: %s\n",
            human_size(msup.device_size, hbuf1, sizeof(hbuf1)));
    pr_info("New device size: %s\n",
            human_size(new_device_size, hbuf2, sizeof(hbuf2)));
    pr_info("Old XFS data: %s (%u AGs)\n",
            human_size(msup.xfs_data_size, hbuf1, sizeof(hbuf1)),
            old_agcount);
    pr_info("New XFS data: %s (%u AGs)\n",
            human_size(new_xfs_data_size, hbuf2, sizeof(hbuf2)),
            new_agcount);
    for (int i = 0; i < nrepair; i++)
        pr_info("Repairing AG %u: %u -> %u blocks (short before the last AG)\n",
                repair_ag[i], repair_len[i], sb.agblocks);
    if (new_last_len > old_last_len)
        pr_info("Extending AG %u: %u -> %u blocks\n", old_agcount - 1,
                old_last_len, new_last_len);
    if (new_agcount > old_agcount) {
        pr_info("Adding %u new AG%s (AG %u",
                new_agcount - old_agcount,
                (new_agcount - old_agcount) > 1 ? "s" : "",
                old_agcount);
        if (new_agcount - old_agcount > 1)
            pr_info(" - AG %u", new_agcount - 1);
        pr_info(")\n");
    }

    for (agno = old_agcount; agno < new_agcount; agno++) {
        uint32_t this_aglen;
        if (agno == new_agcount - 1)
            this_aglen = new_last_agblocks;
        else
            this_aglen = sb.agblocks;
        pr_info("  AG %u: %u blocks, %u free\n",
                agno, this_aglen, this_aglen - new_ag_header_blocks());
    }

    pr_info("Updating XFS superblock: dblocks %llu -> %llu\n",
            (unsigned long long)sb.dblocks,
            (unsigned long long)new_dblocks);
    pr_info("Updating MXFS super: device_size %s -> %s\n",
            human_size(msup.device_size, hbuf3, sizeof(hbuf3)),
            human_size(new_device_size, hbuf4, sizeof(hbuf4)));

    /* ─── Step 5b: plan every extension in memory: a refusal comes now, with
     *     nothing of any AG written ─── */

    for (int i = 0; i < nrepair; i++) {
        if (plan_extend(fd, repair_ag[i], repair_len[i], sb.agblocks, resuming,
                        msup.xfs_data_offset, &sb, &plans[nplan]) < 0)
            goto plan_refused;
        nplan++;
    }
    if (new_last_len > old_last_len) {
        if (plan_extend(fd, old_agcount - 1, old_last_len, new_last_len, resuming,
                        msup.xfs_data_offset, &sb, &plans[nplan]) < 0)
            goto plan_refused;
        nplan++;
    }
    for (int i = 0; i < nplan; i++)
        pr_info("  AG %u: %u -> %u blocks: %s\n", plans[i].agno, plans[i].from,
                plans[i].to, plans[i].what);

    if (opt_dryrun) {
        pr_info("resize_mxfs: dry run — no changes written\n");
        for (int i = 0; i < nplan; i++)
            plan_free(&plans[i]);
        close(fd);
        return 0;
    }
    if (0) {
plan_refused:
        pr_err("resize_mxfs: %s: refused; nothing has been written\n", device);
        for (int i = 0; i < nplan; i++)
            plan_free(&plans[i]);
        close(fd);
        return 1;
    }

    /* ─── Step 6: Reopen with O_DIRECT if possible ─── */

    close(fd);

    /* the same policy as the validation open: direct on a block device
     * with no fallback, buffered only for a regular-file image whose
     * filesystem has no direct I/O */
    fd = open(device, O_RDWR | O_DIRECT | O_SYNC | (is_blkdev ? O_EXCL : 0));
    if (fd < 0 && !is_blkdev && (errno == EINVAL || errno == EOPNOTSUPP)) {
        pr_info("resize_mxfs: %s: no direct I/O on this file's filesystem; "
                "writing the image buffered\n", device);
        fd = open(device, O_RDWR | O_SYNC);
    }
    if (fd < 0) {
        pr_err("resize_mxfs: cannot reopen %s for writing%s: %s\n",
               device, is_blkdev ? " direct (O_DIRECT|O_SYNC)" : "",
               strerror(errno));
        return 1;
    }

    /* ─── Step 7: mark the primary superblock in progress ─── */

    /* The kernel refuses to mount a volume whose primary superblock says an
     * offline operation is in progress (xfs_fs_fill_super, 'Offline file system
     * operation in progress!').  Set before the first edit and cleared by the
     * final superblock write, it keeps every state an interruption can leave
     * from being mounted until resize_mxfs, run again, has finished it.
     *
     * It is also the run's claim.  Marked FIRST, then the heartbeat slots are
     * read again: a mount claims its slot and then reads the superblock again
     * (the module's resize_mark_recheck), so either this look sees its slot or
     * its read sees this mark.  The mark is one sector, the superblock alone
     * (at 512-byte sectors the rest of the block is AG 0's AGF, AGI and AGFL,
     * which a node mounting in the window may be writing), and on a SCSI device
     * a COMPARE AND WRITE from the image just read: of two runs, one marks. */
    if (run_exclusion()) {
        uint8_t *img0 = NULL, *img1 = NULL, *img2 = NULL;
        char why[1024];
        int rc, n;
        bool rsz_resv_first = false;    /* the reservation taken before the mark */

        if (!is_blkdev && flock(fd, LOCK_EX | LOCK_NB) < 0) {
            pr_err("resize_mxfs: %s: another process holds this image (flock: %s); "
                   "nothing has been written\n", device, strerror(errno));
            close(fd);
            return 1;
        }
        if (posix_memalign((void **)&img0, 4096, sectsize) != 0 ||
            posix_memalign((void **)&img1, 4096, sectsize) != 0 ||
            posix_memalign((void **)&img2, 4096, sectsize) != 0 ||
            mxfs_off_plat_read(fd, msup.xfs_data_offset, img0, sectsize, sectsize) < 0) {
            pr_err("resize_mxfs: %s: cannot read the primary superblock to mark it; "
                   "nothing has been written\n", device);
            free(img0); free(img1); free(img2);
            close(fd);
            return 1;
        }
        /* exactly what step 4 read and the plan was made from: a run that
         * marked since then, a mount that wrote it, a resumed mark that was
         * cleared (a run that finished) all refuse this one */
        if (memcmp(img0, xfs_sb_raw, sectsize) != 0) {
            pr_err("resize_mxfs: %s: the primary superblock changed since this run "
                   "read it (sb_inprogress %u, was %u): another resize_mxfs ran, or a "
                   "node wrote it; nothing has been written\n",
                   device, img0[126], xfs_sb_raw[126]);
            free(img0); free(img1); free(img2);
            close(fd);
            return 1;
        }
        memcpy(img1, img0, sectsize);
        /* a fresh run marks 1; a resumed one takes the mark over by moving it
         * on (1..255), so of two runs given -r one moves it */
        img1[126] = resuming ? (uint8_t)(img0[126] == 255 ? 1 : img0[126] + 1) : 1;
        /* this run's owner record (A CLAIM THAT NEVER MOUNTED reads it; its token
         * makes two runs' marks differ).  LOOKED once its own second look passes
         * -- or from the start for a takeover of a mark that says LOOKED, or has
         * no owner record: the volume has stood marked since that run, which may
         * have edited, so this mark must never read as 'nothing edited' if this
         * run dies before its own look */
        rsz_owner_fill(img1, resuming && rsz_mark_looked(img0) != 0);
        /* this boot in this machine's record before the mark names it (THIS
         * MACHINE'S BOOTS) */
        mxfs_off_boot_record("resize_mxfs", device, "resize_mxfs -r", "-D");
        xfs_set_crc(img1, sectsize, 224);
        memcpy(&run_owner, img1 + MXFS_OFF_OWNER_OFF, sizeof(run_owner));
        test_hold("premark");
        /* the look again, right before the fence: the planning phase and a close and
         * reopen lie between the first look and here, and a peer promoted, writing
         * and demoted inside that gap is otherwise seen only where it touched what the
         * second look re-reads (review F17) */
        if (run_exclusion() && mxfs_off_drbd_minor(fd) >= 0 &&
            mxfs_off_device_writers(fd, why, sizeof(why)) != 0) {
            pr_err("resize_mxfs: %s: refused: %s; nothing has been written\n", device, why);
            free(img0); free(img1); free(img2);
            close(fd);
            return 1;
        }
        /* THE DRBD RUN FENCE (tools/mxfs_offline.h), before the mark: the peer, seen
         * Secondary by the look, outdated and its link down for the whole run.  A
         * refusal that leaves no mark of a run puts the link back; one that may leave
         * a mark keeps the fence with it, and -r lifts both */
        if (mxfs_off_drbd_fence_take(fd, "resize_mxfs", device, resuming) != 0) {
            free(img0); free(img1); free(img2);
            close(fd);
            return 1;
        }
        /* THE RUN'S RESERVATION (tools/mxfs_offline.h): a takeover holds it before
         * it moves the mark on -- the stopped run's reservation refuses this run's
         * write until its key is preempted, and the sector is marked throughout */
        if (resuming && run_exclusion() &&
            mxfs_off_resv_take(fd, "resize_mxfs", device, &run_owner, true) != 0) {
            pr_err("resize_mxfs: %s: refused: the stopped run's mark was not taken over; "
                   "nothing has been written\n", device);
            free(img0); free(img1); free(img2);
            close(fd);
            return 1;
        }
        /* THE RESERVATION BEFORE THE MARK (tools/mxfs_offline.h): a fresh run holds
         * its reservation before its mark, as mxfs_off_claim_take does for the other
         * tools, so no unregistered initiator can write between the mark and the
         * reservation (D-OFFLINE-RUN-PRE-RESERVATION-WINDOWS-UNSEEN-OUTSIDE-SB-AND-
         * ENVELOPE window 1; the fresh-context review of the linger key, T3, found resize
         * still marking first).  A stopped run's unmarked key holding the LUN is removed
         * first (mxfs_off_clear_unmarked_run_resv).  MXFS_OFF_RESERVE_FIRST=0: the mark
         * first, as before. */
        rsz_resv_first = !resuming && run_exclusion() && mxfs_off_reserve_first();
        if (rsz_resv_first) {
            struct mxfs_off_claim tc;

            memset(&tc, 0, sizeof(tc));
            tc.fd = fd;
            tc.dfd = fd;                /* opened O_DIRECT above */
            tc.tool = "resize_mxfs";
            tc.device = device;
            tc.sb_off = msup.xfs_data_offset;
            tc.ss = sectsize;
            if (mxfs_off_clear_unmarked_run_resv(&tc, &run_owner) != 0 ||
                mxfs_off_resv_take(fd, "resize_mxfs", device, &run_owner, false) != 0) {
                pr_err("resize_mxfs: %s: refused: this run's reservation could not be "
                       "held before its mark (above); nothing has been written\n", device);
                (void)mxfs_off_drbd_fence_drop(fd, "resize_mxfs", device);
                free(img0); free(img1); free(img2);
                close(fd);
                return 1;
            }
            test_hold("reserved");
        }
        mxfs_off_tolerate_run_keys = false;
        rc = mxfs_off_plat_caw(fd, msup.xfs_data_offset, img0, img1, sectsize);
        if (rc == -1) {
            /* the target may or may not have executed it (a transport error, a
             * path that died): the platter says which */
            uint8_t *cur = NULL;

            if (posix_memalign((void **)&cur, 4096, sectsize) == 0 &&
                mxfs_off_plat_read(fd, msup.xfs_data_offset, cur, sectsize, sectsize) == 0)
                rc = memcmp(cur, img1, sectsize) == 0 ? 0 :
                     memcmp(cur, img0, sectsize) == 0 ? -4 : -1;
            free(cur);
        }
        if (rc != 0 && rc != -2 && !(rc == -1 && resuming))
            /* not marked by this run: a takeover's key let go (the sector stays
             * the stopped run's mark).  An unknown outcome of a takeover keeps it:
             * the sector is marked either way */
            (void)mxfs_off_resv_drop(fd, "resize_mxfs", device);
        /* a fresh run's mark not written: its DRBD fence goes too; a mark that may
         * stand (or a takeover's, the stopped run's mark) keeps it */
        if (!resuming && (rc == 1 || rc == -3 || rc == -4))
            (void)mxfs_off_drbd_fence_drop(fd, "resize_mxfs", device);
        if (rc == 1) {
            pr_err("resize_mxfs: %s: the primary superblock changed between this "
                   "run's read and its mark (COMPARE AND WRITE miscompared): another "
                   "resize_mxfs marked it, or a node wrote it; nothing has been "
                   "written\n", device);
            free(img0); free(img1); free(img2);
            close(fd);
            return 1;
        }
        if (rc == -3) {
            pr_err("resize_mxfs: %s: the target has no COMPARE AND WRITE, so a "
                   "resize_mxfs on another node could not be excluded; refused, "
                   "nothing has been written\n", device);
            free(img0); free(img1); free(img2);
            close(fd);
            return 1;
        }
        /* not SCSI (a loop, DRBD with its peer Secondary, a regular file under
         * flock): a direct write */
        if (rc == -2)
            rc = write_sectors(fd, msup.xfs_data_offset, img1, sectsize) < 0 ? -1 : 0;
        if (rc != 0) {
            pr_err("resize_mxfs: %s: %s\n", device,
                   rc == -4 ? "marking the primary superblock failed and it reads "
                              "unmarked; nothing has been written" :
                              "marking the primary superblock failed and its state "
                              "is unknown: the mark MAY be set.  When no resize_mxfs "
                              "runs on any node and no node has it mounted, run "
                              "resize_mxfs -r");
            free(img0); free(img1); free(img2);
            close(fd);
            return 1;
        }
        memcpy(mark_img, img1, sectsize);
        have_mark = true;
        pr_verbose("primary superblock marked in progress (sb_inprogress=%u, %s)\n",
                   img1[126], mxfs_off_sg== 1 ? "COMPARE AND WRITE" : "direct write");
        test_stop("mark");
        test_hold("marked");

        /* after the mark, everything the plan was made from once more: a node
         * that claimed a slot, registered a key or wrote the envelope since the
         * first look refuses the resize here, before anything is edited.  The
         * whole heartbeat table must read as it did (a node that mounted and
         * unmounted again in between leaves a changed record behind, and may
         * have allocated from the space the plan extends). */
        /* a fresh run holds its reservation from before its mark (above); under
         * MXFS_OFF_RESERVE_FIRST=0 it takes it here, its mark now standing */
        n = 0;
        rsz_reads_on = false;   /* what the plan read is recorded: checked below */
        if (!resuming && !rsz_resv_first &&
            mxfs_off_resv_take(fd, "resize_mxfs", device, &run_owner, false) != 0) {
            snprintf(why, sizeof(why), "this run's reservation could not be held "
                     "(above)");
            n = 1;
        }
        /* the sector still this run's mark once the reservation is held: an
         * unregistered writer could have rewritten it in between (code review R2) */
        if (n == 0 && mark_held(fd, msup.xfs_data_offset, img1, sectsize) != 0) {
            snprintf(why, sizeof(why), "the primary superblock changed after this run "
                     "marked it (a writer that takes no claim rewrote it)");
            n = 1;
        }
        if (n == 0)
            n = scan_unreplayed(fd, &msup, why, sizeof(why), slots3);
        if (n == 0 && memcmp(slots0, slots3, sizeof(slots0)) != 0) {
            for (int i = 0; i < DLK_HB_SLOTS; i++)
                if (memcmp(slots0 + (size_t)i * DLK_RECORD_SIZE,
                           slots3 + (size_t)i * DLK_RECORD_SIZE, DLK_RECORD_SIZE)) {
                    snprintf(why, sizeof(why), "heartbeat slot %d changed since this "
                             "run planned (a node mounted or unmounted)", i);
                    break;
                }
            n = 1;
        }
        if (n == 0 && mxfs_off_device_writers(fd, why, sizeof(why)) != 0)
            n = 1;
        if (n == 0) {
            struct mxfs_ondisk_super now;

            if (read_sectors(fd, 0, &now, MXFS_SUPER_SIZE) < 0 ||
                memcmp(&now, &msup0, MXFS_SUPER_SIZE) != 0) {
                snprintf(why, sizeof(why), "the envelope changed since this run "
                         "planned");
                n = 1;
            }
        }
        /* everything else the plan read (THE PLAN'S READS, READ AGAIN UNDER THE
         * RESERVATION): 2, a range that cannot be read again, refuses like a change */
        if (n == 0 && rsz_plan_reads_unchanged(fd, msup.xfs_data_offset, xfs_sb_raw,
                                               sectsize, why, sizeof(why)) != 0)
            n = 1;
        if (n != 0) {
            /* the mark back as it was, by COMPARE AND WRITE only -- unless a
             * node already rewrote the sector from its own superblock (no
             * mark).  Without COMPARE AND WRITE the mark stays: a plain rewrite
             * could land over a superblock write of the node now mounting, and
             * that node's next superblock write clears the mark itself. */
            /* the key goes before the mark (THE RUN'S RESERVATION): one that
             * cannot be let go keeps the mark */
            if (mxfs_off_resv_drop(fd, "resize_mxfs", device) != 0) {
                pr_err("resize_mxfs: %s: refused: %s; the mark stays with this run's "
                       "key: when no resize_mxfs runs on any node, run resize_mxfs -r\n",
                       device, n < 0 ? "the disklock region could not be read" : why);
                free(img0); free(img1); free(img2);
                close(fd);
                return 1;
            }
            /* exactly the sector as found: the run changed nothing else */
            memcpy(img2, img0, sectsize);
            rc = mxfs_off_plat_caw(fd, msup.xfs_data_offset, img1, img2, sectsize);
            /* no COMPARE AND WRITE on DRBD: under this run's fence the replica has one
             * writer, so the mark goes back by a read, a compare and a plain write; a
             * fence undone keeps the mark, and the fence with it (review F5) */
            if (rc == -2 && mxfs_off_drbd_fenced &&
                mxfs_off_drbd_fence_ours(mxfs_off_drbd_minor(fd))) {
                uint8_t *cur = NULL;

                if (posix_memalign((void **)&cur, 4096, sectsize) != 0 ||
                    mxfs_off_plat_read(fd, msup.xfs_data_offset, cur, sectsize,
                                       sectsize) != 0)
                    rc = -1;
                else if (memcmp(cur, img1, sectsize) != 0)
                    rc = 1;
                else
                    rc = write_sectors(fd, msup.xfs_data_offset, img2, sectsize) == 0 &&
                         fsync(fd) == 0 ? 0 : -1;
                free(cur);
            }
            /* a fresh run's mark gone: its DRBD fence goes too; a mark that stays
             * keeps it */
            if (!resuming && (rc == 0 || rc == 1))
                (void)mxfs_off_drbd_fence_drop(fd, "resize_mxfs", device);
            pr_err("resize_mxfs: %s: refused: %s; %s\n", device,
                   n < 0 ? "the disklock region could not be read" : why,
                   rc == 0 ? "the mark is cleared, nothing else was written" :
                   rc == 1 ? "the superblock was rewritten since the mark (by the "
                             "node now mounted), nothing else was written" :
                   rc == -2 && mxfs_off_drbd_fenced ?
                             "the mark stays, and this run's DRBD fence with it (the "
                             "fence was undone, so no write here is the only one): when "
                             "no resize_mxfs runs on any node, run resize_mxfs -r" :
                   rc == -2 ? "the mark stays (no COMPARE AND WRITE here): the node "
                              "now mounted clears it with its next superblock write; "
                              "do not run resize_mxfs -r while any node has the "
                              "volume mounted" :
                             "the mark could NOT be cleared: when no node has the "
                             "volume mounted and no resize_mxfs is running, run "
                             "resize_mxfs -r");
            free(img0); free(img1); free(img2);
            close(fd);
            return 1;
        }
        /* the second look passed: said in the mark, by COMPARE AND WRITE from it
         * (A CLAIM THAT NEVER MOUNTED: every claim made from now on is one whose
         * recheck sees this mark) */
        memcpy(img2, mark_img, sectsize);
        rsz_owner_fill(img2, true);
        xfs_set_crc(img2, sectsize, 224);
        rc = mxfs_off_plat_caw(fd, msup.xfs_data_offset, mark_img, img2, sectsize);
        if (rc == -2) {
            rc = mark_held(fd, msup.xfs_data_offset, mark_img, sectsize) == 0 &&
                 write_sectors(fd, msup.xfs_data_offset, img2, sectsize) == 0 ? 0 : -1;
        } else if (rc == -1 && mark_held(fd, msup.xfs_data_offset, img2, sectsize) == 0) {
            rc = 0;             /* the ambiguous outcome reads as written */
        }
        if (rc != 0) {
            pr_err("resize_mxfs: %s: %s; nothing else has been written: run resize_mxfs "
                   "-r\n", device, rc == 1 ? "the mark was taken over before this run "
                   "could record its second look" : "recording the passed second look in "
                   "the mark failed (the mark stays, saying the look did not pass)");
            free(img0); free(img1); free(img2);
            close(fd);
            return 1;
        }
        memcpy(mark_img, img2, sectsize);
        free(img0); free(img1); free(img2);
        /* which read the looks used, and this host's module's declaration
         * (D-RESIZE-RUN-EXCLUSION-ASSUMES-COHERENT-READS-WHERE-FUA-IS-DECLARED-OFF) */
        mxfs_off_look_report("resize_mxfs", device);
        test_hold("scanned");
    } else {
        /* CONTROL (RESIZE_MXFS_RUN_EXCLUSION=0): the slots once more, then the
         * mark with a plain write of the whole block */
        uint8_t header_block[XFS_BLOCKSIZE];
        char why[1024];
        int n = scan_unreplayed(fd, &msup, why, sizeof(why), NULL);

        if (n != 0) {
            pr_err("resize_mxfs: %s: refused before writing: %s\n", device,
                   n < 0 ? "the disklock region could not be read" : why);
            close(fd);
            return 1;
        }
        test_hold("scanned");

        if (read_sectors(fd, msup.xfs_data_offset, header_block, XFS_BLOCKSIZE) < 0) {
            close(fd);
            return 1;
        }
        header_block[126] = 1;              /* sb_inprogress */
        xfs_set_crc(header_block, sectsize, 224);
        if (write_sectors(fd, msup.xfs_data_offset, header_block, XFS_BLOCKSIZE) < 0) {
            pr_err("resize_mxfs: failed marking the primary superblock in progress; "
                   "nothing else has been written\n");
            close(fd);
            return 1;
        }
    }
    test_stop("mark");

    /* ─── Step 7a: the planned extensions ─── */

    if (!phase_may_write(fd, msup.xfs_data_offset, mark_img, sectsize, have_mark,
                         "the extensions", device)) {
        close(fd);
        return 1;
    }

    if (nplan)
        pr_info("Extending AGs in place...\n");
    for (int i = 0; i < nplan; i++) {
        if (commit_extend(fd, &plans[i]) < 0) {
            pr_err("resize_mxfs: AG %u: the extension's write failed; the volume is "
                   "marked in progress (it will not mount): run resize_mxfs -r\n",
                   plans[i].agno);
            close(fd);
            return 1;
        }
        plan_free(&plans[i]);
    }
    test_stop("extended");

    /* ─── Step 7b: Update XFS superblock fields for new geometry ─── */

    sb.dblocks = new_dblocks;
    sb.agcount = new_agcount;
    (void)added_freeblks;   /* sb_fdblocks is recounted from the AGFs below */

    /* ─── Step 8: Write new AG structures ─── */

    if (!phase_may_write(fd, msup.xfs_data_offset, mark_img, sectsize, have_mark,
                         "the new AGs", device)) {
        close(fd);
        return 1;
    }

    if (new_agcount > old_agcount)
        pr_info("Writing new AG structures...\n");

    for (agno = old_agcount; agno < new_agcount; agno++) {
        uint32_t this_aglen;
        if (agno == new_agcount - 1)
            this_aglen = new_last_agblocks;
        else
            this_aglen = sb.agblocks;

        if (write_new_ag(fd, agno, this_aglen, msup.xfs_data_offset,
                         &sb, sb.uuid) < 0) {
            pr_err("resize_mxfs: failed writing AG %u\n", agno);
            close(fd);
            return 1;
        }
    }

    test_stop("newags");

    /* ─── Step 8b: sb_fdblocks counted from every AGF, as the kernel counts it
     *     (xfs_initialize_perag_data): right however many runs it took ─── */

    {
        uint64_t fd_total = 0;

        for (agno = 0; agno < new_agcount; agno++) {
            int64_t v = agf_fdblocks(fd, agno, msup.xfs_data_offset, &sb);

            if (v < 0) {
                pr_err("resize_mxfs: AG %u: the AGF fails its checks after the writes; the "
                       "volume is marked in progress: run chk_mxfs\n", agno);
                close(fd);
                return 1;
            }
            fd_total += (uint64_t)v;
        }
        sb.fdblocks = fd_total;
    }

    /* ─── Step 10: Update secondary SB copies in existing AGs (1 to old_agcount-1) ─── */

    if (!phase_may_write(fd, msup.xfs_data_offset, mark_img, sectsize, have_mark,
                         "the secondary superblocks", device)) {
        close(fd);
        return 1;
    }

    pr_info("Updating secondary XFS superblock copies...\n");

    for (agno = 1; agno < old_agcount; agno++) {
        uint8_t header_block[XFS_BLOCKSIZE];
        uint64_t ag_offset = msup.xfs_data_offset +
                             (uint64_t)agno * sb.agblocks * XFS_BLOCKSIZE;

        /* Read existing AG header block to preserve AGF/AGI/AGFL */
        if (read_sectors(fd, ag_offset, header_block, XFS_BLOCKSIZE) < 0) {
            close(fd);
            return 1;
        }

        /* Rebuild just the SB sector (its first sectsize bytes) as secondary */
        build_xfs_sb_sector(header_block, &sb, false);

        if (write_sectors(fd, ag_offset, header_block, XFS_BLOCKSIZE) < 0) {
            pr_err("resize_mxfs: failed updating SB copy in AG %u\n", agno);
            close(fd);
            return 1;
        }
    }

    test_stop("secondaries");

    /* ─── Step 11: Update MXFS super ─── */

    if (!phase_may_write(fd, msup.xfs_data_offset, mark_img, sectsize, have_mark,
                         "the envelope", device)) {
        close(fd);
        return 1;
    }

    pr_info("Updating MXFS superblock...\n");
    /* TEST ONLY: inside the phase, its check passed and its write not yet made:
     * the window a stalled run resumes from (the takeover fence's proof) */
    test_hold("envelope-write");

    if (new_device_size > msup.device_size)
        msup.device_size = new_device_size;
    msup.xfs_data_size = new_xfs_data_size;
    msup.crc = 0;
    msup.crc = mxfs_super_crc(&msup);

    if (write_sectors(fd, 0, &msup, MXFS_SUPER_SIZE) < 0) {
        pr_err("resize_mxfs: failed updating MXFS superblock; the volume is marked "
               "in progress: run resize_mxfs -r\n");
        close(fd);
        return 1;
    }

    test_stop("envelope");

    /* ─── Step 11b: every unit this run wrote, read back while the volume is
     *     still marked (no mount, no other offline writer can be on it), before
     *     the commit makes it mountable (rb_verify); a unit put right is written
     *     inside this phase, never after the commit ─── */
    if (!phase_may_write(fd, msup.xfs_data_offset, mark_img, sectsize, have_mark,
                         "the read-back", device)) {
        close(fd);
        return 1;
    }
    {
        int vrc = rb_verify(fd, device, msup.xfs_data_offset, sectsize);

        if (vrc < 0) {
            pr_err("resize_mxfs: %s: what this run wrote does not read back as written; "
                   "not committed: the volume stays marked.  When no resize_mxfs runs on "
                   "any node, run resize_mxfs -r\n", device);
            close(fd);
            return 1;
        }
    }

    /* ─── Step 12: the primary superblock, last: the new geometry, and the
     *     in-progress mark cleared -- the run's commit point ─── */

    pr_info("Updating primary XFS superblock...\n");
    {
        uint8_t header_block[XFS_BLOCKSIZE];

        /* the full first block (SB + AGF + AGI + AGFL at 512): only the SB
         * sector is rebuilt (at 4096 the sector is the whole block) */
        if (read_sectors(fd, msup.xfs_data_offset, header_block, XFS_BLOCKSIZE) < 0) {
            close(fd);
            return 1;
        }
        build_xfs_sb_sector(header_block, &sb, true);   /* inprogress 0 */
        if (have_mark) {
            /* the run generation (tools/mxfs_offline.h, the sector's last 16
             * bytes) moved on, never reset: the rebuild above keeps the
             * marked image's (the earlier builder, RESIZE_MXFS_SB_FROM_IMAGE=0,
             * zeroes it), and a later writer's COMPARE AND WRITE must not find a sector
             * byte for byte as it was before a run (ABA) */
            mxfs_off_gen_set(header_block, mxfs_off_gen_of(mark_img) + 1);
            mxfs_off_sb_set_crc(header_block, sectsize);
        }
        /* the DRBD fence must have lasted to the commit (THE DRBD RUN FENCE): one
         * undone let the peer write beside the run, and the volume stays marked */
        if (have_mark && mxfs_off_drbd_fence_check_full(fd, "resize_mxfs", device) != 0) {
            pr_err("resize_mxfs: %s: not committed: the volume stays marked in progress; "
                   "when no resize_mxfs runs on any node, run resize_mxfs -r\n", device);
            close(fd);
            return 1;
        }
        if (have_mark && mxfs_off_resv_drop(fd, "resize_mxfs", device) != 0) {
            /* the run's key goes before its mark (THE RUN'S RESERVATION): one that
             * cannot be let go keeps the volume marked */
            pr_err("resize_mxfs: %s: not committed: the volume stays marked in progress; "
                   "when no resize_mxfs runs on any node, run resize_mxfs -r\n", device);
            close(fd);
            return 1;
        }
        if (have_mark) {
            /* the commit: from this run's marked image only, the superblock
             * sector alone (by COMPARE AND WRITE on SCSI: a run that took the
             * mark over is not overwritten) */
            int crc = mxfs_off_plat_caw(fd, msup.xfs_data_offset, mark_img, header_block,
                               sectsize);

            if (crc == -2)
                crc = write_sectors(fd, msup.xfs_data_offset, header_block,
                                    sectsize) < 0 ? -1 : 0;
            if (crc == -1 && mark_held(fd, msup.xfs_data_offset, header_block,
                                       sectsize) == 0) {
                crc = 0;        /* the ambiguous outcome reads as written */
                rb_note(msup.xfs_data_offset, header_block, sectsize);
            }
            if (crc != 0) {
                pr_err("resize_mxfs: %s: %s\n", device,
                       crc == 1 ? "the primary superblock is no longer this run's "
                                  "mark (another resize_mxfs -r took it over); not "
                                  "committed -- the run that holds the mark finishes "
                                  "the volume" :
                                  "failed updating the primary XFS superblock; the "
                                  "volume is marked in progress: run resize_mxfs -r");
                close(fd);
                return 1;
            }
        } else if (write_sectors(fd, msup.xfs_data_offset, header_block,
                                 XFS_BLOCKSIZE) < 0) {
            pr_err("resize_mxfs: failed updating the primary XFS superblock; the "
                   "volume is marked in progress: run resize_mxfs -r\n");
            close(fd);
            return 1;
        }
    }

    /* Sync */
    if (fsync(fd) < 0)
        pr_err("resize_mxfs: warning: fsync failed: %s\n", strerror(errno));

    /* committed: the DRBD link back, the run's writes resyncing to the peer
     * (tools/mxfs_offline.h THE DRBD RUN FENCE) */
    if (have_mark && mxfs_off_drbd_fence_drop(fd, "resize_mxfs", device) != 0) {
        close(fd);
        return 1;
    }

    close(fd);

    /* a late write found and put right: the volume is right, but on a run whose
     * writes execute once that is evidence a premise failed -- say so in the exit */
    if (rb_fixed) {
        pr_err("resize_mxfs: done, with %zu unit(s) this run wrote found changed before "
               "the commit and put right (LATE WRITE above): exit 4\n", rb_fixed);
        return 4;
    }

    pr_info("resize_mxfs: done\n");

    return 0;
}
