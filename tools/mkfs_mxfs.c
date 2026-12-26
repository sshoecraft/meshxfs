/*
 * mkfs.mxfs — Format a block device for MXFS (Multinode XFS)
 *
 * Creates the on-disk layout:
 *   [MXFS super 4KB] [journal region] [disklock region] [XFS data to end]
 *
 * Usage: mkfs.mxfs [-f] [-v] /dev/sdX
 *
 * Steps:
 *   1. Get device size
 *   2. Calculate region offsets
 *   3. Write MXFS on-disk superblock at offset 0
 *   4. Format journal region (super + slot headers)
 *   5. Zero disklock region
 *   6. Format XFS natively (at xfs_data_offset)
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
#include <string.h>
#include <errno.h>
#include <unistd.h>
#include <fcntl.h>
#include <time.h>
#include <sys/types.h>
#include <sys/stat.h>
#include <sys/ioctl.h>
#include <linux/fs.h>
#include <sys/vfs.h>            /* statfs: a loop's backing file on a shared filesystem */
#include <pthread.h>

#include <mxfs/mxfs_super.h>
#include <mxfs/mxfs_dirshard.h>  /* MXFS_DIRSHARD_SB_INCOMPAT, MXFS_FORMAT_F_DIRSHARD */
#include <mxfs/mxfs_common.h>
#include <mxfs/mxfs_tauth.h>     /* TCP authority ledger region */

/* ─── Constants from libmxfs headers (duplicated to stay standalone) ─── */

/* Journal layout (from journal.h) */
#define MXFS_JOURNAL_MAGIC              0x4D584A4C  /* "MXJL" */
#define MXFS_JOURNAL_VERSION            1
#define MXFS_JOURNAL_SECTOR_SIZE        512
#define MXFS_JOURNAL_SLOT_SIZE_SECTORS  2048        /* 1 MB per slot */
#define MXFS_JOURNAL_SLOT_FLAG_CLEAN    0x00

/* Disklock layout (from disklock.h) */
#define MXFS_DISKLOCK_RECORD_SIZE       512
#define MXFS_DISKLOCK_MAX_SLOTS         65536
#define MXFS_DISKLOCK_HB_SLOTS          64
#define MXFS_DISKLOCK_HB_SIZE           (MXFS_DISKLOCK_HB_SLOTS * \
                                         MXFS_DISKLOCK_RECORD_SIZE)
#define MXFS_DISKLOCK_REGION_SIZE       (MXFS_DISKLOCK_HB_SIZE + \
                                         (uint64_t)MXFS_DISKLOCK_MAX_SLOTS * \
                                         MXFS_DISKLOCK_RECORD_SIZE)

/* Default max nodes */
#define MXFS_MAX_NODES                  64

/* Minimum device size: reserve ~96MB + at least 100MB for XFS */
#define MXFS_MIN_DEVICE_SIZE            (200ULL * 1024 * 1024)

/* Align down to 4KB boundary */
#define ALIGN_DOWN_4K(x)                ((x) & ~(uint64_t)4095)

/* Align up to 4KB boundary */
#define ALIGN_UP_4K(x)                  (((x) + 4095) & ~(uint64_t)4095)

/* Version */
#define STRINGIFY2(x) #x
#define STRINGIFY(x)  STRINGIFY2(x)
#define MKFS_MXFS_VERSION  STRINGIFY(MXFS_VERSION_MAJOR) "." \
                           STRINGIFY(MXFS_VERSION_MINOR) "." \
                           STRINGIFY(MXFS_VERSION_PATCH)

/* ─── MXFS on-disk constants (XFS-derived structures) ─── */

#define MXFS_SB_MAGIC            0x4D585342  /* "MXSB" */
#define MXFS_AGF_MAGIC           0x4D414746  /* "MAGF" */
#define MXFS_AGI_MAGIC           0x4D414749  /* "MAGI" */
#define MXFS_AGFL_MAGIC          0x4D41464C  /* "MAFL" */
#define MXFS_ABTB_CRC_MAGIC           0x4D413342  /* "MA3B" */
#define MXFS_ABTC_CRC_MAGIC           0x4D413343  /* "MA3C" */
#define MXFS_IBT_CRC_MAGIC           0x4D494133  /* "MIA3" */
#define MXFS_FIBT_CRC_MAGIC          0x4D464933  /* "MFI3" */
#define MXFS_DINODE_MAGIC        0x4D4E      /* "MN" */

#define XFS_BLOCKSIZE           4096
#define XFS_BLOCKLOG            12
#define XFS_SECTSIZE            512
#define XFS_SECTLOG             9
#define XFS_INODESIZE           512
#define XFS_INODELOG            9
#define XFS_INOPBLOCK           8
#define XFS_INOPBLOG            3
#define XFS_INOALIGNMT          8
#define XFS_SPINO_ALIGN         4
#define XFS_IMAX_PCT            25
#define XFS_REXTSIZE            1
#define XFS_DIRBLKLOG           0
#define XFS_INODES_PER_CHUNK    64
#define XFS_INODE_CHUNK_BLOCKS  8   /* 64 * 512 / 4096 */

/* Feature flags.
 * ATTRBIT (0x0010) is preset at format time (#94 closure + design review
 * ruling): FEATURES2 already advertises ATTR2, and leaving ATTRBIT unset
 * makes the kernel perform a LAZY per-node xfs_add_attr + whole-SB log on
 * the first xattr-bearing create — an uncoordinated cluster-wide SB feature
 * transition that diverges peers' in-core superblocks and false-refuses
 * foreign replay of the transitioning node's slice.  Stock mkfs.xfs presets
 * this bit; so do we.  The kernel refuses a cluster mount without it. */
#define XFS_SB_VERSIONNUM      0xB4B5
/* the sector and log sector sizes are larger than 512 (xfs_validate_sb_common
 * refuses a log sector size without it) */
#define XFS_SB_VERSION_SECTORBIT 0x0800
#define XFS_SB_FEATURES2       0x018A  /* LAZYSBCOUNT|ATTR2|PROJID32|CRC */
#define XFS_SB_FEAT_RO_COMPAT_FINOBT  (1 << 0)  /* free inode btree */
/* C7: FTYPE|SPINODES + MXFS_PROTOGATE (bit 30).  The PROTOGATE
 * incompat bit makes every pre-gate mxfs kernel REFUSE the mount outright
 * (inherited upstream unknown-incompat check) — the preventative half of
 * the C7 version gate; see include/mxfs/mxfs_super.h. */
/* MXFS_DIRSHARD (bit 29, include/mxfs/mxfs_dirshard.h), the directory-sharding
 * gate, is added only under -D; see format_dirshard. */
#define XFS_SB_FEAT_INCOMPAT   (0x03 | (1u << 30))

/* Null filesystem inode */
#define NULLFSINO              0xFFFFFFFFFFFFFFFFULL

/* ─── CRC32C (Castagnoli polynomial 0x82F63B78), hardware when present ─── */

#include "crc32c.h"

/* ─── The run exclusion (mkfs_run_exclusion, below) ───
 * The offline tools' proof and claim (tools/mxfs_offline.h): over a readable MXFS
 * volume this run marks the old primary superblock and holds the LUN's reservation
 * before its first write, then writes the new primary superblock already marked,
 * and clears that mark (key first) only once the format is durable.
 * D-MKFS-MXFS-F-FORMATS-A-VOLUME-WITH-NO-OFFLINE-RUN-EXCLUSION. */
#include "mxfs_offline.h"

static struct mxfs_off_claim mkfs_claim;
static bool mkfs_marked;                /* the claim is held: the new primary sb is written marked */
static struct mxfs_off_owner mkfs_owner;        /* the owner record the mark carries */
static uint8_t mkfs_sb_marked[4096] __attribute__((aligned(4096)));
static uint32_t mkfs_sb_ss;             /* 0 until the new primary sb is written marked */
static bool mkfs_done;                  /* the format finished and its mark is cleared */
static bool mkfs_excl_ran;              /* the proof passed: the old envelope goes first */
static uint64_t mkfs_new_sb_off;        /* this format's primary superblock (xfs_data_offset) */
static bool mkfs_stub_done;             /* this format's primary sb sector already carries the mark */
static uint64_t mkfs_tk_key;            /* a takeover with no envelope: the stopped run's key */
static const char *mkfs_fence_device = "";  /* the device, for the per-write DRBD fence check */
static bool mkfs_stub_unknown;          /* (b)/(c): the stub's write has an unknown outcome */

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

/* ─── UUID generation ─── */

/* (D-0348 step 2): draw @len bytes from /dev/urandom (the
 * authority-ledger hash seed).  Returns 0 or -1 (message printed). */
static int read_random_bytes(void *buf, size_t len)
{
    int fd = open("/dev/urandom", O_RDONLY);
    ssize_t ret;

    if (fd < 0) {
        fprintf(stderr, "mkfs.mxfs: cannot open /dev/urandom: %s\n",
                strerror(errno));
        return -1;
    }
    ret = read(fd, buf, len);
    close(fd);
    if (ret != (ssize_t)len) {
        fprintf(stderr, "mkfs.mxfs: short read from /dev/urandom\n");
        return -1;
    }
    return 0;
}

static int gen_uuid(uint8_t *uuid)
{
    int fd = open("/dev/urandom", O_RDONLY);
    ssize_t ret;

    if (fd < 0) {
        fprintf(stderr, "mkfs.mxfs: cannot open /dev/urandom: %s\n",
                strerror(errno));
        return -1;
    }

    ret = read(fd, uuid, 16);
    close(fd);

    if (ret != 16) {
        fprintf(stderr, "mkfs.mxfs: short read from /dev/urandom\n");
        return -1;
    }

    /* UUID version 4 */
    uuid[6] = (uuid[6] & 0x0F) | 0x40;
    /* UUID variant 1 */
    uuid[8] = (uuid[8] & 0x3F) | 0x80;

    return 0;
}

/* ─── Helpers ─── */

static bool verbose;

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
    if (!verbose)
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

/* Ceiling of log2(v), v must be > 0 */
static uint32_t ceil_log2(uint32_t v)
{
    uint32_t r = 0;
    uint32_t t = 1;

    while (t < v) {
        t <<= 1;
        r++;
    }
    return r;
}

/* TEST ONLY (-Z): skip the XFS log-region zero.  See the log zeroing block. */
static bool skip_log_zero;

/*
 * -L zero|claim: who zeroes the XFS log slices' payload.  zero: this tool
 * does, with BLKZEROOUT over the whole log area (the control).  claim: this
 * tool leaves it, because every slice's lifecycle record is written
 * INIT_REQUIRED (write_slife_records) and nothing reads a slice's payload
 * before a claimant has zeroed it through the kernel's FUA path, read it back
 * and persisted READY (docs/slice-lifecycle.md; the claim in
 * pal/linux/xfs_super.c runs before the log is mounted, foreign recovery skips
 * a slice that is not READY).  The design already treats this tool's zero as
 * untrusted; on a 4096-byte-block LUN it was 5.6-6.0 s of a 7 s format
 * (D-1CAW4K-CLUSTER-OPS-TIMING-OVER-10S-WITH-A-5S-MOUNT-GAP).  claim is the
 * default: a reformat over a filesystem whose every slice held its genuine
 * dirty log lost nothing and replayed nothing old, on 4096- and 512-byte LUNs,
 * through first claims, peer recovery, own-slice recovery and a cold check
 * (lapq_mlc4); -L zero is the control.
 */
static bool log_zero_by_claim = true;

/* -D: format with directory sharding available (docs/dir-sharding.md).  Sets
 * both on-disk gates together, the XFS sb incompat bit 29 and the envelope
 * MXFS_FORMAT_F_DIRSHARD; without it neither is set and the kernel never
 * shards a directory on this filesystem.  Experimental, off by default. */
static bool format_dirshard;

/* -c NAME: the cluster this filesystem belongs to (MXFS_FORMAT_F_CLUSTER_NAME);
 * every mount must then pass -o cluster=NAME.  NULL = unnamed. */
static const char *format_cluster_name;

/* TEST ONLY (-H): the authority ledger's routing version written into the
 * region header.  A module reads it at attach and routes by it, so one module
 * can be measured on both: version 1 hashes every resource to its own page,
 * version 2 groups eight consecutive inode numbers per page. */
static uint16_t format_tauth_hash_version = MXFS_TAUTH_HASH_VERSION;

/* SOURCE_DATE_EPOCH, as for a reproducible build: the time every timestamp this
 * tool writes carries (the authority ledger's stamps, the first inodes' times)
 * instead of the clock's.  With it, and /dev/urandom bound to a file of fixed
 * bytes (the filesystem uuid and the ledger's seed), two formats of one device
 * size are byte-identical, which is how tests/mkfs_layout_identity.py shows a
 * change to this tool leaves a layout as it was. */
static bool format_epoch_set;
static time_t format_epoch;

static time_t format_time(void)
{
    return format_epoch_set ? format_epoch : time(NULL);
}

/* The device's logical block size (BLKSSZGET; docs/4kn-support.md): 512, or 4096
 * for a 4K-native device.  It is the XFS sector size, and on a larger block
 * every 512-byte unit of a record region (journal, disklock, PR registrants,
 * bootstrap, slice lifecycle) gets a block of its own (mxfs_rec_phys).  At 512
 * every layout below is the one this tool always wrote. */
static uint32_t dev_lbs = MXFS_REC_UNIT;

/* The filesystem blocks the four AG header sectors take: one at 512 (they share
 * block 0), four at 4096 (each a sector, and a sector is a block).  Everything
 * this tool places after the headers in an AG starts that much later. */
static uint32_t hdr_blocks(void)
{
    return (4 * dev_lbs + XFS_BLOCKSIZE - 1) / XFS_BLOCKSIZE;
}

/*
 * ─── Writes that execute at most once on a multipath LUN ───
 * (D-MKFS-REGION-WRITES-ON-MULTIPATH-CAN-BE-OVERTAKEN-BY-A-LATE-REQUEUED-COPY)
 *
 * An ordinary write through dm-multipath that meets a path failure is requeued
 * onto another path while the original may still sit queued at the target on
 * the failed one, and the target accepts both from this host's initiator.  The
 * original executing after the commit, or after the mark is released and a
 * node mounts, reverts or overwrites a block of the live volume.  A WRITE(16)
 * or WRITE SAME(16) sent by SG_IO goes down one path and is never cloned or
 * requeued (tools/mxfs_offline.h, above mxfs_off_plat_write), so on a SCSI LUN
 * every write this format makes goes out that way: the region writes, the
 * zeroing (BLKZEROOUT is the kernel's WRITE SAME, requeueable like any other
 * write), a forced format's signature wipe, and the mark's release where the
 * target has no COMPARE AND WRITE.  A command that fails has an unknown outcome
 * and stops the run; nothing is then written the ordinary way instead.
 *
 * The bulk writes carry no FUA.  What makes them durable is the same as for the
 * ordinary writes: the flush before the superblock that names the regions and
 * the flush after it.  A flush reaches the logical unit's cache whichever path
 * carries it, and every passthrough write it must cover has already completed.
 * Step 1b's two writes keep FUA (mkfs_write_once).
 *
 * Only once the run's block-0 identity probe has passed (mxfs_off_sg == 1): a
 * passthrough on a partition or an offset map addresses the whole LUN.  64 KiB a
 * command, as resize_mxfs: within the smallest max_hw_sectors a path may have
 * (sg_io refuses a longer transfer before sending it).
 *
 * MKFS_MXFS_SG_WRITES=0 is the control: every write the ordinary way, as before.
 */
#define MKFS_SG_CHUNK 65536u
static int mkfs_sg_writes = -1;         /* -1 not read yet, 0 the control, 1 on */
static uint64_t mkfs_sg_cmds;           /* passthrough write commands this run completed */
static uint64_t mkfs_ws_bytes;          /* the largest WRITE SAME this device takes, 0 none */
static int mkfs_ws_refused;             /* a WRITE SAME was refused: zero by WRITE(16) */
static uint8_t mkfs_zbuf[MKFS_SG_CHUNK] __attribute__((aligned(4096)));    /* stays zero */

static bool mkfs_sg_on(void)
{
    if (mkfs_sg_writes < 0) {
        const char *v = getenv("MKFS_MXFS_SG_WRITES");

        mkfs_sg_writes = !(v && !strcmp(v, "0"));
        if (!mkfs_sg_writes)
            fprintf(stderr, "mkfs.mxfs: TEST CONTROL in effect: MKFS_MXFS_SG_WRITES=0: the "
                    "format's writes go the ordinary way, which dm-multipath can requeue "
                    "onto another path while the original is still queued on the failed "
                    "one\n");
    }
    return mkfs_sg_writes && mxfs_off_is_blkdev && mxfs_off_sg == 1;
}

/* say why a passthrough write stopped the run */
static void mkfs_sg_fail(const char *what, uint64_t off, uint64_t len, int rc)
{
    if (rc == -4)
        pr_err("mkfs.mxfs: RESERVATION CONFLICT on the passthrough %s of %llu bytes at "
               "offset %llu: another initiator holds the LUN; that write was not made, "
               "nothing more is written\n", what, (unsigned long long)len,
               (unsigned long long)off);
    else
        pr_err("mkfs.mxfs: the passthrough %s of %llu bytes at offset %llu failed "
               "(rc %d), its outcome unknown; nothing more is written.  The volume has no "
               "envelope until a format completes: run mkfs_mxfs -f again\n", what,
               (unsigned long long)len, (unsigned long long)off, rc);
}

/* len bytes at off, both whole blocks of dev_lbs, as passthrough WRITE(16)s without
 * FUA.  0 written; -1 failed (said), the failed command's outcome unknown */
static int mkfs_sg_write(int fd, uint64_t off, const void *buf, uint64_t len)
{
    unsigned char cdb[16];
    uint8_t *data;
    uint64_t done = 0;
    int rc = 0;

    if (len == 0)
        return 0;
    if (!dev_lbs || off % dev_lbs || len % dev_lbs) {
        pr_err("mkfs.mxfs: a write of %llu bytes at offset %llu is not in whole %u-byte "
               "blocks; nothing more is written\n", (unsigned long long)len,
               (unsigned long long)off, dev_lbs);
        return -1;
    }
    if (posix_memalign((void **)&data, 4096, MKFS_SG_CHUNK) != 0) {
        pr_err("mkfs.mxfs: posix_memalign failed for a passthrough write\n");
        return -1;
    }
    while (done < len) {
        uint32_t n = len - done < MKFS_SG_CHUNK ? (uint32_t)(len - done) : MKFS_SG_CHUNK;

        memcpy(data, (const uint8_t *)buf + done, n);
        mxfs_off_sg_lba_cdb(cdb, 0x8A, (off + done) / dev_lbs, n / dev_lbs, false);
        rc = mxfs_off_sg_cmd(fd, cdb, 16, data, n, SG_DXFER_TO_DEV);
        if (rc != 0) {
            mkfs_sg_fail("write", off + done, n, rc);
            break;
        }
        done += n;
        __atomic_add_fetch(&mkfs_sg_cmds, 1, __ATOMIC_RELAXED);
    }
    free(data);
    return rc == 0 ? 0 : -1;
}

/* the largest zeroing command the device takes, in whole blocks and at most 4 MiB:
 * queue/write_zeroes_max_bytes of the block device, which on a dm-multipath map is
 * the limit every path shares.  0 where it takes none */
static uint64_t mkfs_ws_max(int fd)
{
    struct stat st;
    char path[96];
    unsigned long long v = 0;
    FILE *f;

    if (fstat(fd, &st) != 0 || !S_ISBLK(st.st_mode) || !dev_lbs)
        return 0;
    snprintf(path, sizeof(path), "/sys/dev/block/%u:%u/queue/write_zeroes_max_bytes",
             major(st.st_rdev), minor(st.st_rdev));
    f = fopen(path, "r");
    if (!f)
        return 0;
    if (fscanf(f, "%llu", &v) != 1)
        v = 0;
    fclose(f);
    if (v > 4194304)
        v = 4194304;
    return v - v % dev_lbs;
}

/* n bytes at off, whole blocks, zeroed by passthrough: WRITE SAME(16) of one zero
 * block in commands of mkfs_ws_bytes, or WRITE(16)s of zeros where the device takes
 * no WRITE SAME (none offered, or one refused as an ILLEGAL REQUEST, which executed
 * nothing).  Several threads may zero disjoint chunks at once.  0 done; -1 failed */
static int mkfs_sg_zero(int fd, uint64_t off, uint64_t n)
{
    unsigned char cdb[16];
    uint64_t done = 0;

    while (done < n) {
        uint64_t c;
        int rc;

        if (mkfs_ws_bytes && !__atomic_load_n(&mkfs_ws_refused, __ATOMIC_RELAXED)) {
            c = n - done < mkfs_ws_bytes ? n - done : mkfs_ws_bytes;
            mxfs_off_sg_lba_cdb(cdb, 0x93, (off + done) / dev_lbs, (uint32_t)(c / dev_lbs),
                                false);
            rc = mxfs_off_sg_cmd(fd, cdb, 16, mkfs_zbuf, dev_lbs, SG_DXFER_TO_DEV);
            if (rc == -2) {
                __atomic_store_n(&mkfs_ws_refused, 1, __ATOMIC_RELAXED);
                continue;
            }
            if (rc != 0) {
                mkfs_sg_fail("WRITE SAME", off + done, c, rc);
                return -1;
            }
        } else {
            c = n - done < MKFS_SG_CHUNK ? n - done : MKFS_SG_CHUNK;
            mxfs_off_sg_lba_cdb(cdb, 0x8A, (off + done) / dev_lbs, (uint32_t)(c / dev_lbs),
                                false);
            rc = mxfs_off_sg_cmd(fd, cdb, 16, mkfs_zbuf, (uint32_t)c, SG_DXFER_TO_DEV);
            if (rc != 0) {
                mkfs_sg_fail("zero write", off + done, c, rc);
                return -1;
            }
        }
        done += c;
        __atomic_add_fetch(&mkfs_sg_cmds, 1, __ATOMIC_RELAXED);
    }
    return 0;
}

/* one zeroing chunk the way this run zeroes: by passthrough on a SCSI LUN, else
 * BLKZEROOUT.  0 done; non-zero failed */
static int mkfs_zero_chunk(int fd, uint64_t off, uint64_t n)
{
    uint64_t range[2] = { off, n };

    if (mkfs_sg_on())
        return mkfs_sg_zero(fd, off, n);
    /* on DRBD the run's fence still its own before every write (tools/mxfs_offline.h
     * THE DRBD RUN FENCE): one undone stops the format with its mark kept */
    if (mxfs_off_drbd_fence_check(fd, "mkfs.mxfs", mkfs_fence_device) != 0)
        return -1;
    return ioctl(fd, BLKZEROOUT, range);
}

/*
 * Write a buffer to fd at the given offset: by passthrough on a SCSI LUN (above),
 * otherwise pwrite with O_DIRECT alignment via posix_memalign.
 */
static int write_sectors(int fd, uint64_t offset, const void *buf, uint64_t len)
{
    void *aligned;
    ssize_t ret;
    uint64_t done = 0;

    if (mkfs_sg_on())
        return mkfs_sg_write(fd, offset, buf, len);
    /* on DRBD the run's fence still its own before every write (tools/mxfs_offline.h
     * THE DRBD RUN FENCE): one undone stops the format with its mark kept */
    if (mxfs_off_drbd_fence_check(fd, "mkfs.mxfs", mkfs_fence_device) != 0)
        return -1;
    if (posix_memalign(&aligned, 4096, len) != 0) {
        pr_err("mkfs.mxfs: posix_memalign failed for %llu bytes\n",
               (unsigned long long)len);
        return -1;
    }

    memcpy(aligned, buf, len);

    while (done < len) {
        uint64_t chunk = len - done;
        if (chunk > 1048576)
            chunk = 1048576;  /* 1MB at a time */

        ret = pwrite(fd, (char *)aligned + done, chunk, offset + done);
        if (ret < 0) {
            pr_err("mkfs.mxfs: pwrite at offset %llu failed: %s\n",
                   (unsigned long long)(offset + done), strerror(errno));
            free(aligned);
            return -1;
        }
        done += ret;
    }

    free(aligned);
    return 0;
}

/*
 * Write len bytes (whole 512-byte units) of a record region that starts at
 * start, at off: the offset the unit has in the region's 512-byte addressing.
 * At 512 that is the bytes themselves.  On a larger logical block each unit is
 * the first 512 bytes of the block mxfs_rec_phys names, the rest of the block
 * zero, as the module's PAL writes and compares it.
 */
static int write_record(int fd, uint64_t start, uint64_t off, const void *buf,
                        uint64_t len)
{
    uint8_t *blk;
    uint64_t k;
    int rc = 0;

    if (dev_lbs == MXFS_REC_UNIT)
        return write_sectors(fd, off, buf, len);
    blk = malloc(dev_lbs);
    if (!blk) {
        pr_err("mkfs.mxfs: out of memory\n");
        return -1;
    }
    for (k = 0; k < len && !rc; k += MXFS_REC_UNIT) {
        memset(blk, 0, dev_lbs);
        memcpy(blk, (const uint8_t *)buf + k, MXFS_REC_UNIT);
        rc = write_sectors(fd, mxfs_rec_phys(start, off + k, dev_lbs), blk, dev_lbs);
    }
    free(blk);
    return rc;
}

/*
 * Read the whole zeroed disklock region back (zero_region only samples one
 * block every 4 MB) and say whether every byte is zero.  The certificate below
 * is a claim about every lock record, so it rests on every byte having been
 * read, not on BLKZEROOUT or pwrite having reported success.
 */
static bool region_reads_all_zero(int fd, uint64_t offset, uint64_t len)
{
    const uint64_t chunk = 4194304;
    uint8_t *buf;
    uint64_t done;
    bool zero = true;

    if (posix_memalign((void **)&buf, 4096, chunk) != 0)
        return false;
    for (done = 0; done < len && zero; done += chunk) {
        uint64_t n = len - done < chunk ? len - done : chunk;
        uint64_t i;

        if (pread(fd, buf, n, offset + done) != (ssize_t)n) {
            zero = false;
            break;
        }
        for (i = 0; i < n; i++)
            if (buf[i]) {
                pr_err("mkfs.mxfs: disklock region byte at %llu reads 0x%02x after "
                       "zeroing; no clean-table certificate is written\n",
                       (unsigned long long)(offset + done + i), buf[i]);
                zero = false;
                break;
            }
    }
    free(buf);
    return zero;
}

/*
 * The clean-table certificate (include/mxfs/mxfs_super.h) in every heartbeat
 * record: the disklock region was just zeroed and is read back whole here, so
 * no lock record holds a bit of any slot index, and a node that claims slot k
 * first need not read the whole lock table to learn that (the module's
 * caw_own_reclaim_cert).  The record's header stays zero -- every reader still
 * sees what mkfs always left -- and the block sits in the body, which nobody
 * reads unless the record is ACTIVE.  Each record is read back and compared.
 * If any byte of the region did not read back zero, no certificate is written
 * and every first mount scans, as before.  Only with -C.
 */
/* -C: write the certificates */
static bool format_hb_cert;
/* set when write_hb_clean_certs wrote and read back every certificate: the
 * superblock then carries MXFS_FORMAT_F_HBCERT, which a kernel that does not
 * know the certificate refuses */
static int hb_certs_written;

static int write_hb_clean_certs(int fd, uint64_t disklock_offset,
                                uint64_t disklock_size, const uint8_t uuid[16])
{
    uint8_t rec[MXFS_DISKLOCK_RECORD_SIZE];
    uint8_t *back;
    uint32_t fs_gen = mxfs_tauth_fs_gen(uuid);
    int slot, rc = 0;

    if (!format_hb_cert)
        return 0;
    if (!region_reads_all_zero(fd, disklock_offset, disklock_size)) {
        pr_info("  clean-table certificates: not written (the zeroed disklock region "
                "did not read back all zero)\n");
        return 0;
    }
    if (posix_memalign((void **)&back, 4096, dev_lbs) != 0) {
        pr_err("mkfs.mxfs: posix_memalign failed for certificate readback\n");
        return -1;
    }
    for (slot = 0; slot < MXFS_DISKLOCK_HB_SLOTS && !rc; slot++) {
        struct mxfs_hb_clean_cert c;
        uint64_t unit = disklock_offset + (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE;

        memset(rec, 0, sizeof(rec));
        mxfs_hb_clean_cert_fill(&c, MXFS_HB_CLEAN_CERT_KIND_MKFS, (uint32_t)slot,
                                fs_gen, 0, 0, 0);
        c.crc32c = crc32c(~0U, &c, MXFS_HB_CLEAN_CERT_CRC_LEN);
        memcpy(rec + MXFS_HB_CLEAN_CERT_OFF, &c, sizeof(c));
        rc = write_record(fd, disklock_offset, unit, rec, sizeof(rec));
    }
    if (!rc && fsync(fd) < 0) {
        pr_err("mkfs.mxfs: certificate fsync failed: %s\n", strerror(errno));
        rc = -1;
    }
    for (slot = 0; slot < MXFS_DISKLOCK_HB_SLOTS && !rc; slot++) {
        struct mxfs_hb_clean_cert c;
        uint64_t phys = mxfs_rec_phys(disklock_offset,
                                      disklock_offset + (uint64_t)slot * MXFS_DISKLOCK_RECORD_SIZE,
                                      dev_lbs);

        memset(rec, 0, sizeof(rec));
        mxfs_hb_clean_cert_fill(&c, MXFS_HB_CLEAN_CERT_KIND_MKFS, (uint32_t)slot,
                                fs_gen, 0, 0, 0);
        c.crc32c = crc32c(~0U, &c, MXFS_HB_CLEAN_CERT_CRC_LEN);
        memcpy(rec + MXFS_HB_CLEAN_CERT_OFF, &c, sizeof(c));
        if (pread(fd, back, dev_lbs, phys) != (ssize_t)dev_lbs ||
            memcmp(back, rec, sizeof(rec)) != 0) {
            pr_err("mkfs.mxfs: heartbeat record %d did not read back as written "
                   "(a node still writing to the device, or storage that dropped "
                   "the write)\n", slot);
            rc = -1;
        }
    }
    free(back);
    if (!rc) {
        hb_certs_written = 1;
        pr_verbose("  clean-table certificates written in %d heartbeat records\n",
                   MXFS_DISKLOCK_HB_SLOTS);
    }
    return rc;
}

/*
 * Zero a region on disk, writing in 1MB chunks.
 *
 * v0.3.30: prefer BLKZEROOUT ioctl (uses SCSI WRITE SAME with UNMAP — kernel
 * verifies the device actually accepts and durably persists zeros).  pwrite
 * fallback for devices that don't support the ioctl.  After writes, read
 * back a sample (every 4MB) and verify content is zeros — catches
 * VM/iSCSI/LIO setups that silently drop writes (root cause: pwrite
 * returned success but disklock region retained pre-mkfs ASCII text).
 */
/*
 * The 4 MB BLKZEROOUT commands of one region, issued from several threads over
 * disjoint chunks (MKFS_MXFS_ZERO_THREADS, 1-16; 1 = one after another, as
 * before).  No command grows: each is still one 4 MB WRITE SAME, so the SCST
 * serialization concern below is unchanged; only how many are in flight is.
 * On a 4K-native LUN the disklock region is 512 MiB (one 512-byte record per
 * 4 KiB block) against 32 MiB on 512e, so a serial loop of 128 commands at the
 * target's ~50 ms each held mkfs at 6.6-7.2 s there (mkfs_timing at
 * 1/disk/caw/direct4k and 1/net/mesh/direct4k) and spent most of
 * cluster_ops_timing's 10 s budget before its first mount
 * (D-1CAW4K-CLUSTER-OPS-TIMING-OVER-10S-WITH-A-5S-MOUNT-GAP).
 */
struct zero_par {
    int fd;
    uint64_t offset;
    uint64_t len;
    uint64_t next;              /* next chunk index, taken atomically */
    int failed;
};

static void *zero_par_fn(void *arg)
{
    struct zero_par *zp = arg;
    uint64_t nchunks = (zp->len + 4194303) / 4194304;

    for (;;) {
        uint64_t i = __atomic_fetch_add(&zp->next, 1, __ATOMIC_RELAXED);
        uint64_t off, n;

        if (i >= nchunks || __atomic_load_n(&zp->failed, __ATOMIC_RELAXED))
            break;
        off = i * 4194304;
        n = zp->len - off < 4194304 ? zp->len - off : 4194304;
        if (mkfs_zero_chunk(zp->fd, zp->offset + off, n) != 0) {
            __atomic_store_n(&zp->failed, 1, __ATOMIC_RELAXED);
            break;
        }
    }
    return NULL;
}

static double mono_ms(void)
{
    struct timespec ts;

    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1000.0 + ts.tv_nsec / 1e6;
}

static int zero_region(int fd, uint64_t offset, uint64_t len)
{
    void *zbuf;
    void *vbuf;
    uint64_t done = 0;
    uint64_t chunk;
    uint64_t verify_off;
    ssize_t ret;
    int rc = 0;
    /* MKFS_MXFS_PHASE_TIMES=1: one line per region, how long its zeroing and
     * its verify took (stdout), so a slow mkfs says where the time went */
    int phase = getenv("MKFS_MXFS_PHASE_TIMES") && atoi(getenv("MKFS_MXFS_PHASE_TIMES"));
    int nthreads = getenv("MKFS_MXFS_ZERO_THREADS") ? atoi(getenv("MKFS_MXFS_ZERO_THREADS")) : 1;
    const char *method = "blkzeroout";
    double t_zero0 = mono_ms(), t_zero1 = 0, t_ver0;
    /* resolved here, before any zeroing thread starts: on a SCSI LUN the zeroing is
     * passthrough, and a chunk that fails stops the run rather than being zeroed
     * again the ordinary way (the requeueable write it replaces) */
    bool sg = mkfs_sg_on();
    static bool ws_read;

    if (sg) {
        if (!ws_read) {
            mkfs_ws_bytes = mkfs_ws_max(fd);
            ws_read = true;
        }
        method = mkfs_ws_bytes && !mkfs_ws_refused ? "sg-writesame" : "sg-write";
    }
    if (nthreads < 1)
        nthreads = 1;
    if (nthreads > 16)
        nthreads = 16;
    if (nthreads > 1) {
        struct zero_par zp = { fd, offset, len, 0, 0 };
        pthread_t th[16];
        int started = 0, t;

        for (t = 0; t < nthreads; t++)
            if (pthread_create(&th[t], NULL, zero_par_fn, &zp) == 0)
                started++;
            else
                break;
        if (started == 0)
            zero_par_fn(&zp);   /* no thread: do it here, one at a time */
        for (t = 0; t < started; t++)
            pthread_join(th[t], NULL);
        if (!zp.failed) {
            pr_verbose("  %s %llu bytes at %llu OK (4MB chunks, %d threads)\n", method,
                       (unsigned long long)len, (unsigned long long)offset, started ? started : 1);
            t_zero1 = mono_ms();
            goto verify;
        }
        if (sg)
            return -1;
        /* a chunk failed: zero the whole region again by pwrite, as below */
    }

    /* Try BLKZEROOUT first — kernel-level zero with WRITE SAME / discard.
     * Issue it in bounded chunks: one BLKZEROOUT over the whole region
     * becomes a single strictly-serialized WRITE SAME at the iSCSI target
     * (SCST blocks the device and drains all outstanding commands around
     * it).  A 33MB single command can starve past the initiator's 60s
     * timeout under concurrent CAW load, escalating to ABORT_TASK →
     * LUN_RESET → nexus loss, which wedges the target until host reboot
     * (/root cause).  4MB chunks complete in well under the
     * timeout individually; total cost is the same. */
    {
        uint64_t zdone = 0;
        int zrc = 0;
        while (zdone < len) {
            uint64_t zchunk = len - zdone;
            if (zchunk > 4194304)
                zchunk = 4194304;
            zrc = mkfs_zero_chunk(fd, offset + zdone, zchunk);
            if (zrc != 0)
                break;
            zdone += zchunk;
        }
        if (zrc == 0 && zdone == len) {
            pr_verbose("  %s %llu bytes at %llu OK (4MB chunks)\n", method,
                       (unsigned long long)len,
                       (unsigned long long)offset);
            t_zero1 = mono_ms();
            goto verify;
        }
        if (sg)
            return -1;
        /* ioctl unsupported or failed mid-region — fall through to pwrite
         * for the whole region (pwrite re-zeros from the start; idempotent) */
    }

    if (posix_memalign(&zbuf, 4096, 1048576) != 0) {
        pr_err("mkfs.mxfs: posix_memalign failed for zero buffer\n");
        return -1;
    }
    memset(zbuf, 0, 1048576);

    while (done < len) {
        chunk = len - done;
        if (chunk > 1048576)
            chunk = 1048576;

        ret = pwrite(fd, zbuf, chunk, offset + done);
        if (ret < 0) {
            pr_err("mkfs.mxfs: zero pwrite at offset %llu failed: %s\n",
                   (unsigned long long)(offset + done), strerror(errno));
            free(zbuf);
            return -1;
        }
        done += ret;
    }

    free(zbuf);
    method = "pwrite";
    t_zero1 = mono_ms();

verify:
    t_ver0 = mono_ms();
    if (sg)     /* a WRITE SAME refused part-way leaves the rest to WRITE(16)s */
        method = mkfs_ws_bytes && !mkfs_ws_refused ? "sg-writesame" : "sg-write";
    /* fsync to flush any buffering (esp. when O_DIRECT was unavailable) */
    if (fsync(fd) < 0) {
        pr_err("mkfs.mxfs: zero_region fsync failed: %s\n", strerror(errno));
        return -1;
    }

    /* Read-back verify every 4MB.  Catches setups where the kernel reports
     * write success but the underlying device silently drops the data
     * (observed on this LIO/qemu test setup in).  4MB stride keeps
     * total verify cost <1s for 33MB regions while sampling ~9 points. */
    if (posix_memalign(&vbuf, 4096, 4096) != 0) {
        pr_err("mkfs.mxfs: posix_memalign for verify failed\n");
        return -1;
    }

    for (verify_off = 0; verify_off < len; verify_off += (4 * 1024 * 1024)) {
        const unsigned char *p;
        size_t i;
        size_t bytes_to_check = (len - verify_off > 4096) ? 4096
                                                          : (len - verify_off);

        ret = pread(fd, vbuf, bytes_to_check, offset + verify_off);
        if (ret < 0) {
            pr_err("mkfs.mxfs: zero_region verify pread @%llu: %s\n",
                   (unsigned long long)(offset + verify_off),
                   strerror(errno));
            free(vbuf);
            return -1;
        }
        if ((size_t)ret < bytes_to_check) {
            pr_err("mkfs.mxfs: zero_region verify short read @%llu (%zd/%zu)\n",
                   (unsigned long long)(offset + verify_off),
                   ret, bytes_to_check);
            free(vbuf);
            return -1;
        }
        p = (const unsigned char *)vbuf;
        for (i = 0; i < bytes_to_check; i++) {
            if (p[i] != 0) {
                /*
                 * A non-zero readback at a disklock slot record is not a
                 * storage that dropped the write: it is a node that wrote
                 * its heartbeat AFTER the zeroing (measured s62e: byte 1024
                 * of the region read 0x4b, the 'K' of the MXLK slot magic
                 * 0x4d584c4b, from a node the harness had left mounted).
                 * Name that suspect when the bytes are the magic, and name
                 * it as a possibility otherwise: a live writer is the common
                 * case on a shared LUN, a dropping target the rare one.
                 */
                size_t a = i & ~(size_t)3;
                uint32_t w = 0;

                if (a + 4 <= bytes_to_check)
                    memcpy(&w, p + a, 4);
                if (w == 0x4d584c4bu)
                    pr_err("mkfs.mxfs: zero_region verify FAIL @%llu byte %zu = "
                           "0x%02x — that is the MXLK heartbeat slot magic: a "
                           "node is still mounted and heartbeating into this "
                           "device (check tools/disklock_hb_dump.py <device> "
                           "for a record whose ts_ms advances); unmount it or "
                           "power it off, then retry\n",
                           (unsigned long long)(offset + verify_off + i),
                           i, p[i]);
                else
                    pr_err("mkfs.mxfs: zero_region verify FAIL @%llu byte %zu = "
                           "0x%02x — a node still writing to the device "
                           "(check tools/disklock_hb_dump.py <device> for a "
                           "record whose ts_ms advances), or storage that "
                           "silently dropped the write (try 'blkdiscard "
                           "--zeroout <device>' first or use a different "
                           "backend)\n",
                           (unsigned long long)(offset + verify_off + i),
                           i, p[i]);
                rc = -1;
                goto out;
            }
        }
    }

    pr_verbose("  verified %llu bytes at %llu are zero\n",
               (unsigned long long)len,
               (unsigned long long)offset);
    if (phase)
        printf("mkfs.mxfs: PHASE zero_region off=%llu len=%llu method=%s threads=%d zero_ms=%.1f verify_ms=%.1f\n",
               (unsigned long long)offset, (unsigned long long)len, method, nthreads,
               t_zero1 - t_zero0, mono_ms() - t_ver0);

out:
    free(vbuf);
    return rc;
}

/* ─── Journal formatting ─── */

/*
 * Journal super — 512 bytes at journal_offset.
 * Matches struct mxfs_journal_super from journal.h.
 */
struct journal_super {
    uint32_t    magic;
    uint32_t    version;
    uint32_t    slot_count;
    uint32_t    slot_size_sectors;
    uint32_t    sector_size;
    uint32_t    crc;
    uint8_t     fs_uuid[16];
    uint8_t     reserved[472];
};

/*
 * Per-slot header — 512 bytes at slot start.
 * Matches struct mxfs_journal_slot_hdr from journal.h.
 */
struct journal_slot_hdr {
    uint32_t    magic;
    uint32_t    flags;
    uint32_t    owner;
    uint32_t    head_sector;
    uint32_t    tail_sector;
    uint32_t    crc;
    uint64_t    seq_head;
    uint64_t    seq_tail;
    uint8_t     reserved[472];
};

static int format_journal(int fd, uint64_t journal_offset,
                           uint32_t max_nodes, const uint8_t *uuid)
{
    struct journal_super jsup;
    struct journal_slot_hdr shdr;
    uint64_t slot_offset;
    uint32_t i;

    pr_verbose("  Formatting journal at offset %llu (%u slots)\n",
               (unsigned long long)journal_offset, max_nodes);

    /* Write journal superblock */
    memset(&jsup, 0, sizeof(jsup));
    jsup.magic = MXFS_JOURNAL_MAGIC;
    jsup.version = MXFS_JOURNAL_VERSION;
    jsup.slot_count = max_nodes;
    jsup.slot_size_sectors = MXFS_JOURNAL_SLOT_SIZE_SECTORS;
    jsup.sector_size = MXFS_JOURNAL_SECTOR_SIZE;
    memcpy(jsup.fs_uuid, uuid, 16);

    /* CRC covers entire 512-byte sector with crc field zeroed */
    jsup.crc = 0;
    jsup.crc = crc32c(~0U, &jsup, sizeof(jsup));

    if (write_record(fd, journal_offset, journal_offset, &jsup, 512) < 0)
        return -1;

    /* Write slot headers — each slot is SLOT_SIZE_SECTORS * 512 bytes.
     * Slots start after the journal super sector. */
    for (i = 0; i < max_nodes; i++) {
        slot_offset = journal_offset + 512 +
                      (uint64_t)i * MXFS_JOURNAL_SLOT_SIZE_SECTORS *
                      MXFS_JOURNAL_SECTOR_SIZE;

        memset(&shdr, 0, sizeof(shdr));
        shdr.magic = MXFS_JOURNAL_MAGIC;
        shdr.flags = MXFS_JOURNAL_SLOT_FLAG_CLEAN;
        shdr.owner = 0;  /* unclaimed */
        shdr.head_sector = 1;  /* first usable sector in slot */
        shdr.tail_sector = 1;
        shdr.seq_head = 0;
        shdr.seq_tail = 0;

        shdr.crc = 0;
        shdr.crc = crc32c(~0U, &shdr, sizeof(shdr));

        if (write_record(fd, journal_offset, slot_offset, &shdr, 512) < 0)
            return -1;

        pr_verbose("    Slot %u at offset %llu\n", i,
                   (unsigned long long)mxfs_rec_phys(journal_offset, slot_offset,
                                                     dev_lbs));
    }

    return 0;
}

/* ─── MXFS superblock ─── */

static int write_mxfs_super(int fd, uint64_t super_offset,
                             uint64_t device_size, uint64_t xfs_data_size,
                             uint64_t journal_offset, uint64_t journal_size,
                             uint64_t disklock_offset, uint64_t disklock_size,
                             uint64_t rman_offset, uint64_t rman_size,
                             uint64_t tauth_offset, uint64_t tauth_size,
                             uint64_t prkey_offset, uint64_t prkey_size,
                             uint64_t bootstrap_offset, uint64_t bootstrap_size,
                             uint64_t slife_offset, uint64_t slife_size,
                             uint64_t xfs_data_offset,
                             uint32_t max_nodes,
                             uint32_t log_node_count,
                             uint32_t log_slice_bblks,
                             const uint8_t *uuid)
{
    struct mxfs_ondisk_super sup;

    memset(&sup, 0, sizeof(sup));
    sup.magic = MXFS_FORMAT_MAGIC;
    sup.version = MXFS_FORMAT_VERSION;
    /* C7 version gate: every new format is protocol-gated — members
     * must run code speaking exactly cluster_proto_gen (see mxfs_super.h). */
    sup.flags = MXFS_FORMAT_F_PROTOGATE | MXFS_FORMAT_F_RMAN |
                MXFS_FORMAT_F_TAUTH | MXFS_FORMAT_F_PRKEY64 |
                MXFS_FORMAT_F_BOOTSTRAP | MXFS_FORMAT_F_SLIFE;
    if (format_dirshard)
        sup.flags |= MXFS_FORMAT_F_DIRSHARD;
    if (format_cluster_name) {
        sup.flags |= MXFS_FORMAT_F_CLUSTER_NAME;
        snprintf(sup.cluster_name, sizeof(sup.cluster_name), "%s",
                 format_cluster_name);
    }
    sup.cluster_proto_gen = MXFS_PROTO_GEN;
    /* docs/4kn-support.md: a device of larger logical blocks.  The region sizes
     * below are then the bytes each region spans on it. */
    if (dev_lbs > MXFS_REC_UNIT) {
        sup.flags |= MXFS_FORMAT_F_LBS;
        sup.logical_block_size = dev_lbs;
    }
    /* the heartbeat records carry the clean-table certificate */
    if (hb_certs_written)
        sup.flags |= MXFS_FORMAT_F_HBCERT;
    /* every lock record's probe bound is 0, which is true of the zeroed
     * table (MXFS_FORMAT_F_PROBEBOUND): no entry has been placed anywhere */
    sup.flags |= MXFS_FORMAT_F_PROBEBOUND;
    /* 0.88.0: the slice lifecycle region (mxfs_super.h, MXFS_FORMAT_F_SLIFE). */
    sup.slife_offset = slife_offset;
    sup.slife_size = slife_size;
    /* the recovery manifest region (docs/recovery-manifest.md). */
    sup.rman_offset = rman_offset;
    sup.rman_size = rman_size;
    /* the TCP authority ledger region (docs/tcp-authority-ledger.md). */
    sup.tauth_offset = tauth_offset;
    sup.tauth_size = tauth_size;
    /* the PR registrant ledger region (docs/whole-cluster-restart.md). */
    sup.prkey_offset = prkey_offset;
    sup.prkey_size = prkey_size;
    /* the whole-cluster bootstrap record (docs/whole-cluster-restart.md §5). */
    sup.bootstrap_offset = bootstrap_offset;
    sup.bootstrap_size = bootstrap_size;
    memcpy(sup.fs_uuid, uuid, 16);
    sup.device_size = device_size;
    sup.xfs_data_size = xfs_data_size;
    sup.journal_offset = journal_offset;
    sup.journal_size = journal_size;
    sup.disklock_offset = disklock_offset;
    sup.disklock_size = disklock_size;
    sup.max_nodes = max_nodes;
    sup.journal_slot_sectors = MXFS_JOURNAL_SLOT_SIZE_SECTORS;
    sup.xfs_data_offset = xfs_data_offset;
    sup.xfs_log_node_count = log_node_count;
    sup.xfs_log_slice_bblks = log_slice_bblks;

    /* CRC32C with crc field zeroed */
    sup.crc = 0;
    sup.crc = crc32c(~0U, &sup, sizeof(sup));

    pr_verbose("  Writing MXFS super at offset %llu (CRC=0x%08x)\n",
               (unsigned long long)super_offset, sup.crc);

    return write_sectors(fd, super_offset, &sup, MXFS_SUPER_SIZE);
}

/* ─── Bootstrap record region (docs/whole-cluster-restart.md §5) ───
 *
 * Mirrors struct mxfs_bootstrap_rec (dlm/bootstrap.h) byte for byte: mkfs
 * writes the one IDLE record the kernel requires (an all-zero sector is
 * UNFORMATTED and the kernel fails closed on it).  crc32c over the record
 * with crc32c = 0, seed ~0, no final inversion — the same formula
 * mxfs_bootstrap_rec_crc uses.
 */
struct mkfs_bootstrap_rec {
    uint32_t magic; uint16_t ver; uint16_t state;
    uint64_t term; uint64_t seq; uint64_t stamp_ms;
    uint32_t owner_node; uint32_t owner_key_gen;
    uint64_t owner_epoch; uint64_t owner_pr_key; uint64_t owner_nonce;
    uint8_t owner_host_uuid[16]; uint8_t owner_boot_uuid[16];
    uint8_t fs_uuid[16];
    uint32_t fs_gen; uint32_t host_src;
    uint64_t victim_bitmap; uint64_t complete_bitmap;
    uint64_t ledger_gen; uint64_t manifest_hash;
    uint32_t registrants; uint32_t registrants_done;
    uint64_t claim_stamp_ms; uint64_t seal_stamp_ms; uint64_t complete_stamp_ms;
    uint32_t prev_owner_node; uint32_t prev_fence_kind;
    uint64_t prev_owner_epoch; uint64_t prev_owner_pr_key;
    uint32_t crc32c;
    uint32_t refused_slot; uint32_t refused_reason;    /* v2 */
    uint32_t escrow_pad; uint8_t escrow[264];          /* v3, mptr */
    uint64_t episode_term; uint16_t lineage_count; uint16_t takeover_gen; /* v5 */
    uint8_t reserved[12];
};
_Static_assert(sizeof(struct mkfs_bootstrap_rec) == 512, "bootstrap record");
#define MKFS_BOOTSTRAP_MAGIC    0x5342584Du     /* "MXBS" */

static int write_bootstrap_record(int fd, uint64_t offset, const uint8_t *uuid)
{
    struct mkfs_bootstrap_rec r;

    memset(&r, 0, sizeof(r));
    r.magic = MKFS_BOOTSTRAP_MAGIC;
    r.ver = 5;                              /* MXFS_BOOTSTRAP_REC_VERSION (dlm/bootstrap.h) */
    r.state = 0;                            /* IDLE */
    memcpy(r.fs_uuid, uuid, 16);
    r.crc32c = crc32c(~0U, &r, sizeof(r));
    pr_verbose("  Writing bootstrap record at offset %llu (CRC=0x%08x)\n",
               (unsigned long long)offset, r.crc32c);
    return write_record(fd, offset, offset, &r, sizeof(r));
}

/* ─── Slice lifecycle records (0.88.0) ───
 *
 * struct mxfs_slife_record comes straight from mxfs_super.h (it is the
 * kernel's on-disk definition; the size is asserted there).  One record per
 * log slice, INIT_REQUIRED, bound to this filesystem's uuid; owner fields 0
 * and generation 0 until a claimant brings the slice to READY.  crc32c over
 * the record with crc = 0, seed ~0, the formula the kernel's reader uses.
 * The rest of the region stays zero: a zero record is UNFORMATTED and the
 * kernel fails closed on it, and no slot beyond the slice count is admitted.
 */
static int write_slife_records(int fd, uint64_t offset, uint64_t size,
                               const uint8_t *uuid, uint32_t count)
{
    struct mxfs_slife_record r;
    uint32_t i;

    /* size is the region's span on the device: one record per 512-byte unit */
    if ((uint64_t)count * MXFS_SLIFE_RECORD_SIZE > mxfs_rec_units(size, dev_lbs)) {
        pr_err("mkfs.mxfs: %u log slices do not fit the %llu-byte lifecycle region\n",
               count, (unsigned long long)size);
        return -1;
    }
    for (i = 0; i < count; i++) {
        memset(&r, 0, sizeof(r));
        r.magic = MXFS_SLIFE_MAGIC;
        r.version = MXFS_SLIFE_VERSION;
        r.state = MXFS_SLIFE_INIT_REQUIRED;
        r.slice = i;
        memcpy(r.fs_uuid, uuid, 16);
        r.crc = crc32c(~0U, &r, sizeof(r));
        pr_verbose("  Writing slice lifecycle record %u at offset %llu (INIT_REQUIRED, CRC=0x%08x)\n",
                   i, (unsigned long long)mxfs_rec_phys(offset,
                                                        offset + (uint64_t)i * sizeof(r),
                                                        dev_lbs),
                   r.crc);
        if (write_record(fd, offset, offset + (uint64_t)i * sizeof(r), &r,
                         sizeof(r)) < 0)
            return -1;
    }
    return 0;
}

/* ─── TCP authority ledger region ───
 *
 * Complete valid coverage from the first mount: every page is written as a
 * committed EMPTY page (seq 1) in copy A; copy B and the spare header copy
 * are zero (zero never validates, so the reader always picks A).  A
 * shadow-page store whose pages all validate is what lets "absence == FREE"
 * hold (docs/tcp-authority-ledger.md invariant: complete negative
 * authority).  One sequential write per copy array keeps this fast
 * (2115 pages = 8.3 MiB each). */
/* (D-0348 step 2): the ledger's page count is an mkfs-time
 * parameter.  Default: one record per 64 KiB of device (a generous peak
 * tenure count — mean occupancy stays far below 31/page), clamped to the
 * format's [MIN, MAX]; -t ENTRIES overrides.  128 GiB -> 67,650 pages ->
 * 2.1M records, 528 MiB dual-copy (0.4 % of the device). */
static uint32_t tauth_npages_for_device(uint64_t device_size)
{
    uint64_t entries = device_size / (64ULL * 1024);
    uint64_t npages = (entries + MXFS_TAUTH_ENTRIES_PER_PAGE - 1) /
                      MXFS_TAUTH_ENTRIES_PER_PAGE;

    if (npages < MXFS_TAUTH_NPAGES_MIN)
        npages = MXFS_TAUTH_NPAGES_MIN;
    if (npages > MXFS_TAUTH_NPAGES_MAX)
        npages = MXFS_TAUTH_NPAGES_MAX;
    return (uint32_t)npages;
}

static int format_tauth_region(int fd, uint64_t tauth_offset, uint64_t tauth_size,
                               const uint8_t *uuid, uint32_t npages,
                               uint64_t hash_seed)
{
    struct mxfs_tauth_region_hdr *rh;
    struct mxfs_tauth_page *pg;
    uint32_t fs_gen = mxfs_tauth_fs_gen(uuid);
    uint64_t stamp = (uint64_t)format_time() * 1000ULL;
    uint32_t p;

    if (tauth_size < MXFS_TAUTH_REGION_BYTES_FOR(npages)) {
        pr_err("mkfs.mxfs: tauth region too small (%llu < %llu for %u pages)\n",
               (unsigned long long)tauth_size,
               (unsigned long long)MXFS_TAUTH_REGION_BYTES_FOR(npages), npages);
        return -1;
    }
    if (zero_region(fd, tauth_offset, tauth_size) < 0)
        return -1;
    rh = calloc(1, sizeof(*rh));
    pg = calloc(1, sizeof(*pg));
    if (!rh || !pg) {
        free(rh); free(pg);
        pr_err("mkfs.mxfs: out of memory\n");
        return -1;
    }
    mxfs_tauth_region_init(rh, fs_gen, uuid, npages, hash_seed, stamp, crc32c);
    if (rh->hash_version != format_tauth_hash_version) {
        rh->hash_version = format_tauth_hash_version;
        rh->crc32c = mxfs_tauth_region_crc(rh, crc32c);
    }
    if (write_sectors(fd, tauth_offset + mxfs_tauth_hdr_off(0), rh,
                      sizeof(*rh)) < 0)
        goto fail;
    /*
     * Copy A's pages are contiguous (mxfs_tauth_page_off: page p of copy 0
     * sits at a fixed base + p pages), so build them in batches and write
     * each batch in one call.  One synchronous write per page cost a 20 GiB
     * format 10,571 writes and 25 s, a 128 GiB format 67,650; the bytes and
     * their offsets are the same either way.
     */
    {
        const uint32_t batch = 1024;    /* 4 MiB of pages per write */
        struct mxfs_tauth_page *pages = calloc(batch, sizeof(*pages));

        if (!pages) {
            pr_err("mkfs.mxfs: out of memory\n");
            goto fail;
        }
        for (p = 0; p < npages; p += batch) {
            uint32_t n = npages - p < batch ? npages - p : batch;
            uint32_t i;

            for (i = 0; i < n; i++)
                mxfs_tauth_page_init_empty(&pages[i], p + i, fs_gen, uuid,
                                           1, stamp, crc32c);
            if (write_sectors(fd, tauth_offset +
                              mxfs_tauth_page_off(npages, p, 0),
                              pages, (uint64_t)n * sizeof(*pages)) < 0) {
                free(pages);
                goto fail;
            }
        }
        free(pages);
    }
    /* (docs/tauth-view-table.md §13, build step 1): the control
     * pages.  View slots A/B stay all-zero (= empty, validated as such by
     * mxfs_tauth_ctrl_validate); the ROOT is the mkfs image — no committed
     * view, ballot 0, nonce {0,1} — occupying the first 512 B of its page
     * (the CAW unit); the rest of the page is zero and validated zero. */
    {
        struct mxfs_tauth_root *root = (struct mxfs_tauth_root *)pg;

        memset(pg, 0, sizeof(*pg));
        mxfs_tauth_root_init_empty(root, fs_gen, uuid, stamp, crc32c);
        if (write_sectors(fd, tauth_offset +
                          mxfs_tauth_ctrl_off(MXFS_TAUTH_CTRL_ROOT),
                          pg, sizeof(*pg)) < 0)
            goto fail;
    }
    free(rh); free(pg);
    return 0;
fail:
    free(rh); free(pg);
    return -1;
}

/* ─── Native XFS formatting ─── */

/*
 * XFS geometry calculated from the data region size.
 */
struct xfs_geom {
    uint64_t dblocks;       /* total data blocks */
    uint32_t agcount;       /* number of allocation groups */
    uint32_t agblocks;      /* blocks per AG (except possibly last) */
    uint32_t last_agblocks; /* blocks in last AG */
    uint32_t agblklog;      /* ceil(log2(agblocks)) */
    uint32_t log_ag;        /* AG containing the log */
    uint32_t logblocks;     /* log size in blocks */
    uint64_t logstart;      /* log start in absolute FSB */
    uint64_t rootino;       /* root inode number */
    uint64_t rbmino;        /* realtime bitmap inode */
    uint64_t rsumino;       /* realtime summary inode */
    uint64_t fdblocks;      /* total free data blocks */
    uint8_t  uuid[16];      /* filesystem UUID */
};

/*
 * Calculate AG layout: free blocks, free extents, and AGFL block numbers.
 *
 * AG 0 has two free extents due to the inode chunk at block 16 (8-block aligned):
 *   gap: blocks 9-15 (between AGFL and inode chunk)
 *   main: blocks 24+ (after inode chunk)
 *
 * Other AGs have a single free extent starting after their last used block.
 */
static void calc_ag_layout(const struct xfs_geom *geom, uint32_t agno,
                           uint32_t *out_aglen, uint32_t *out_freeblks,
                           uint32_t *out_free_start, uint32_t *out_free_len,
                           uint32_t *out_free2_start, uint32_t *out_free2_len,
                           uint32_t agfl_blocks[4])
{
    uint32_t aglen;
    uint32_t log_in_ag = 0;

    /* AG length */
    if (agno == geom->agcount - 1)
        aglen = geom->last_agblocks;
    else
        aglen = geom->agblocks;

    *out_aglen = aglen;
    *out_free2_start = 0;
    *out_free2_len = 0;

    /* the headers, then the BNO, CNT, INO and FINO btree roots: blocks 0-4 at
     * 512, 0-7 at 4096 (each header a sector of its own, docs/4kn-support.md) */
    uint32_t meta = hdr_blocks() + 4;

    if (agno == 0) {
        /*
         * AG 0 layout (at 512; at 4096 the headers take blocks 0-3 and
         * everything up to the inode chunk moves down by three):
         *   0:     SB+AGF+AGI+AGFL (1 block)
         *   1-4:   BNO, CNT, INO, FINO btree roots
         *   5-8:   AGFL blocks
         *   9-15:  free gap (7 blocks)
         *   16-23: inode chunk (8 blocks, aligned to INOALIGNMT=8)
         *   24+:   main free space
         */
        agfl_blocks[0] = meta;
        agfl_blocks[1] = meta + 1;
        agfl_blocks[2] = meta + 2;
        agfl_blocks[3] = meta + 3;

        /* Two free extents: the gap up to the inode chunk, and after it */
        *out_free_start = meta + 4;
        *out_free_len = 16 - (meta + 4);
        *out_free2_start = 24;
        *out_free2_len = aglen - 24;
        *out_freeblks = *out_free_len + (aglen - 24);
    } else if (agno == geom->log_ag) {
        /* Log AG: the log starts after the btree roots, AGFL blocks after log */
        log_in_ag = geom->logblocks;
        uint32_t after_log = meta + log_in_ag;
        agfl_blocks[0] = after_log;
        agfl_blocks[1] = after_log + 1;
        agfl_blocks[2] = after_log + 2;
        agfl_blocks[3] = after_log + 3;

        uint32_t used = meta + log_in_ag + 4;
        *out_free_start = used;
        *out_free_len = aglen - used;
        *out_freeblks = aglen - used;
    } else {
        /* Normal AG: AGFL blocks right after the btree roots */
        agfl_blocks[0] = meta;
        agfl_blocks[1] = meta + 1;
        agfl_blocks[2] = meta + 2;
        agfl_blocks[3] = meta + 3;

        uint32_t used = meta + 4;  /* headers, roots and 4 AGFL */
        *out_free_start = used;
        *out_free_len = aglen - used;
        *out_freeblks = aglen - used;
    }
}

/*
 * Write the superblock sector (one sector, dev_lbs bytes) for one AG.
 */
static void write_sb_sector(uint8_t *sec, const struct xfs_geom *geom,
                            uint32_t agno)
{
    bool primary = (agno == 0);
    bool big = dev_lbs > MXFS_REC_UNIT;

    memset(sec, 0, dev_lbs);

    /* [0] magic */
    put_be32(sec + 0, MXFS_SB_MAGIC);
    /* [4] blocksize */
    put_be32(sec + 4, XFS_BLOCKSIZE);
    /* [8] dblocks */
    put_be64(sec + 8, geom->dblocks);
    /* [16] rblocks = 0 */
    /* [24] rextents = 0 */
    /* [32] uuid */
    memcpy(sec + 32, geom->uuid, 16);
    /* [48] logstart */
    put_be64(sec + 48, geom->logstart);
    /* [56] rootino */
    put_be64(sec + 56, primary ? geom->rootino : NULLFSINO);
    /* [64] rbmino */
    put_be64(sec + 64, primary ? geom->rbmino : NULLFSINO);
    /* [72] rsumino */
    put_be64(sec + 72, primary ? geom->rsumino : NULLFSINO);
    /* [80] rextsize */
    put_be32(sec + 80, XFS_REXTSIZE);
    /* [84] agblocks */
    put_be32(sec + 84, geom->agblocks);
    /* [88] agcount */
    put_be32(sec + 88, geom->agcount);
    /* [92] rbmblocks = 0 */
    /* [96] logblocks */
    put_be32(sec + 96, geom->logblocks);
    /* [100] versionnum */
    put_be16(sec + 100, XFS_SB_VERSIONNUM | (big ? XFS_SB_VERSION_SECTORBIT : 0));
    /* [102] sectsize */
    put_be16(sec + 102, (uint16_t)dev_lbs);
    /* [104] inodesize */
    put_be16(sec + 104, XFS_INODESIZE);
    /* [106] inopblock */
    put_be16(sec + 106, XFS_INOPBLOCK);
    /* [108] fname — 12 bytes, leave zero */
    /* [120] blocklog */
    sec[120] = XFS_BLOCKLOG;
    /* [121] sectlog */
    sec[121] = (uint8_t)ceil_log2(dev_lbs);
    /* [122] inodelog */
    sec[122] = XFS_INODELOG;
    /* [123] inopblog */
    sec[123] = XFS_INOPBLOG;
    /* [124] agblklog */
    sec[124] = (uint8_t)geom->agblklog;
    /* [125] rextslog = 0 */
    sec[125] = 0;
    /* [126] inprogress: 0 for primary, 1 for secondary */
    sec[126] = primary ? 0 : 1;
    /* [127] imax_pct */
    sec[127] = XFS_IMAX_PCT;
    /* [128] icount (8 bytes) */
    put_be64(sec + 128, primary ? 64 : 0);
    /* [136] ifree (8 bytes) */
    put_be64(sec + 136, primary ? 61 : 0);
    /* [144] fdblocks (8 bytes) */
    put_be64(sec + 144, geom->fdblocks);
    /* [152] frextents = 0 */
    /* [160] uquotino = NULLFSINO */
    put_be64(sec + 160, NULLFSINO);
    /* [168] gquotino = NULLFSINO */
    put_be64(sec + 168, NULLFSINO);
    /* [176] qflags = 0 */
    put_be16(sec + 176, 0);
    /* [178] flags = 0 */
    sec[178] = 0;
    /* [179] shared_vn = 0 */
    sec[179] = 0;
    /* [180] inoalignmt */
    put_be32(sec + 180, XFS_INOALIGNMT);
    /* [184] unit = 0 */
    put_be32(sec + 184, 0);
    /* [188] width = 0 */
    put_be32(sec + 188, 0);
    /* [192] dirblklog */
    sec[192] = XFS_DIRBLKLOG;
    /* [193] logsectlog, [194] logsectsize: 0 at 512, the sector size above it
     * (docs/4kn-support.md: the log writes in L units) */
    sec[193] = big ? (uint8_t)ceil_log2(dev_lbs) : 0;
    put_be16(sec + 194, big ? (uint16_t)dev_lbs : 0);
    /* [196] logsunit = 1 */
    put_be32(sec + 196, 1);
    /* [200] features2 */
    put_be32(sec + 200, XFS_SB_FEATURES2);
    /* [204] bad_features2 */
    put_be32(sec + 204, XFS_SB_FEATURES2);
    /* [208] features_compat = 0 */
    put_be32(sec + 208, 0);
    /* [212] features_ro_compat = FINOBT */
    put_be32(sec + 212, XFS_SB_FEAT_RO_COMPAT_FINOBT);
    /* [216] features_incompat */
    put_be32(sec + 216, XFS_SB_FEAT_INCOMPAT |
                        (format_dirshard ? MXFS_DIRSHARD_SB_INCOMPAT : 0));
    /* [220] features_log_incompat = 0 */
    put_be32(sec + 220, 0);
    /* [224] crc — computed below (native uint32_t) */
    /* [228] spino_align */
    put_be32(sec + 228, XFS_SPINO_ALIGN);
    /* [232] pquotino = NULLFSINO */
    put_be64(sec + 232, NULLFSINO);
    /* [240] lsn = 0 */
    put_be64(sec + 240, 0);
    /* [248] meta_uuid = all zeros */

    /* Compute CRC — native uint32_t at offset 224, over the whole sector */
    xfs_set_crc(sec, dev_lbs, 224);
}

/*
 * Write the AGF sector (one sector, dev_lbs bytes).
 */
static void write_agf_sector(uint8_t *sec, const struct xfs_geom *geom,
                             uint32_t agno, uint32_t aglen,
                             uint32_t freeblks, uint32_t longest)
{
    uint32_t h = hdr_blocks();

    memset(sec, 0, dev_lbs);

    /* Layout verified against mkfs.xfs reference image:
     * roots[3] at 0x10, levels[3] at 0x1C — NO spare between them.
     */

    /* [0x00] magic */
    put_be32(sec + 0x00, MXFS_AGF_MAGIC);
    /* [0x04] versionnum = 1 */
    put_be32(sec + 0x04, 1);
    /* [0x08] seqno */
    put_be32(sec + 0x08, agno);
    /* [0x0C] length */
    put_be32(sec + 0x0C, aglen);
    /* [0x10] roots[0] = bnoroot, the first block after the headers */
    put_be32(sec + 0x10, h);
    /* [0x14] roots[1] = cntroot */
    put_be32(sec + 0x14, h + 1);
    /* [0x18] roots[2] = rmaproot = 0 (disabled) */
    put_be32(sec + 0x18, 0);
    /* [0x1C] levels[0] = bnolevel = 1 */
    put_be32(sec + 0x1C, 1);
    /* [0x20] levels[1] = cntlevel = 1 */
    put_be32(sec + 0x20, 1);
    /* [0x24] levels[2] = rmaplevel = 0 */
    put_be32(sec + 0x24, 0);
    /* [0x28] flfirst = 1 */
    put_be32(sec + 0x28, 1);
    /* [0x2C] fllast = 4 */
    put_be32(sec + 0x2C, 4);
    /* [0x30] flcount = 4 */
    put_be32(sec + 0x30, 4);
    /* [0x34] freeblks */
    put_be32(sec + 0x34, freeblks);
    /* [0x38] longest = longest contiguous free extent */
    put_be32(sec + 0x38, longest);
    /* [0x3C] btreeblks = 0 */
    put_be32(sec + 0x3C, 0);
    /* [0x40] uuid */
    memcpy(sec + 0x40, geom->uuid, 16);
    /* [0x50] rmap_blocks = 0 */
    /* [0x54] refcount_blocks = 0 */
    /* [0x58] refcount_root = 0 */
    /* [0x5C] refcount_level = 0 */
    /* [0x60-0xCF] spare64[14] = zeros */
    /* [0xD0] lsn = 0 */

    /* [0xD8] crc — native uint32_t, over the whole sector */
    xfs_set_crc(sec, dev_lbs, 0xD8);
}

/*
 * Write the AGI sector (one sector, dev_lbs bytes).
 */
static void write_agi_sector(uint8_t *sec, const struct xfs_geom *geom,
                             uint32_t agno, uint32_t aglen)
{
    bool ag0 = (agno == 0);
    uint32_t h = hdr_blocks();
    int i;

    memset(sec, 0, dev_lbs);

    /* [0x00] magic */
    put_be32(sec + 0x00, MXFS_AGI_MAGIC);
    /* [0x04] versionnum = 1 */
    put_be32(sec + 0x04, 1);
    /* [0x08] seqno */
    put_be32(sec + 0x08, agno);
    /* [0x0C] length */
    put_be32(sec + 0x0C, aglen);
    /* [0x10] count */
    put_be32(sec + 0x10, ag0 ? 64 : 0);
    /* [0x14] root: the inobt root, two blocks after the headers */
    put_be32(sec + 0x14, h + 2);
    /* [0x18] level = 1 */
    put_be32(sec + 0x18, 1);
    /* [0x1C] freecount */
    put_be32(sec + 0x1C, ag0 ? 61 : 0);
    /* [0x20] newino = 128 (inode chunk at block 16, first agino = 16*8 = 128) */
    put_be32(sec + 0x20, ag0 ? 128 : 0xFFFFFFFF);
    /* [0x24] dirino = 0xFFFFFFFF */
    put_be32(sec + 0x24, 0xFFFFFFFF);
    /* [0x28] unlinked[64] = all 0xFFFFFFFF */
    for (i = 0; i < 64; i++)
        put_be32(sec + 0x28 + i * 4, 0xFFFFFFFF);
    /* [0x128] uuid */
    memcpy(sec + 0x128, geom->uuid, 16);

    /* [0x13C] pad32 = 0 */
    /* [0x140] lsn = 0 */

    /* [0x148] free_root: the finobt root, one after the inobt's */
    put_be32(sec + 0x148, h + 3);
    /* [0x14C] free_level = 1 */
    put_be32(sec + 0x14C, 1);
    /* [0x150] ino_blocks = 0 */
    /* [0x154] fino_blocks = 0 */

    /* [0x138] crc — native uint32_t (must be computed after all fields are set),
     * over the whole sector */
    xfs_set_crc(sec, dev_lbs, 0x138);
}

/*
 * Write the AGFL sector (one sector, dev_lbs bytes).
 */
static void write_agfl_sector(uint8_t *sec, const struct xfs_geom *geom,
                              uint32_t agno, const uint32_t agfl_blocks[4])
{
    /* the sector holds (sectsize - 36) / 4 entries: 119 at 512, 1015 at 4096 */
    int nbno = (int)((dev_lbs - 0x24) / 4);
    int i;

    memset(sec, 0, dev_lbs);

    /* [0x00] magic */
    put_be32(sec + 0x00, MXFS_AGFL_MAGIC);
    /* [0x04] seqno */
    put_be32(sec + 0x04, agno);
    /* [0x08] uuid */
    memcpy(sec + 0x08, geom->uuid, 16);
    /* [0x18] lsn = 0 */
    /* [0x20] crc — computed below */

    /* [0x24] bno[0] = 0xFFFFFFFF (unused, before flfirst) */
    put_be32(sec + 0x24, 0xFFFFFFFF);
    /* [0x28] bno[1] through bno[4] = AGFL blocks */
    put_be32(sec + 0x28, agfl_blocks[0]);
    put_be32(sec + 0x2C, agfl_blocks[1]);
    put_be32(sec + 0x30, agfl_blocks[2]);
    put_be32(sec + 0x34, agfl_blocks[3]);
    /* [0x38+] bno[5..nbno-1] = all 0xFFFFFFFF */
    for (i = 5; i < nbno; i++)
        put_be32(sec + 0x24 + i * 4, 0xFFFFFFFF);

    /* [0x20] crc — native uint32_t, over the whole sector */
    xfs_set_crc(sec, dev_lbs, 0x20);
}

/*
 * Write a V5 short-form btree block (4096 bytes).
 * magic: block magic number
 * agno: allocation group number
 * blkno_abs: absolute block number (for daddr calculation)
 * numrecs: number of records
 * rec_data: record data bytes
 * rec_len: total length of record data
 */
static void write_btree_block(uint8_t *blk, uint32_t magic,
                              uint32_t agno, uint64_t blkno_abs,
                              uint16_t numrecs,
                              const uint8_t *rec_data, size_t rec_len,
                              const uint8_t *uuid)
{
    memset(blk, 0, XFS_BLOCKSIZE);

    /* V5 short-form btree header (56 bytes) */
    /* [0x00] magic */
    put_be32(blk + 0x00, magic);
    /* [0x04] level = 0 (leaf) */
    put_be16(blk + 0x04, 0);
    /* [0x06] numrecs */
    put_be16(blk + 0x06, numrecs);
    /* [0x08] leftsib = 0xFFFFFFFF (null) */
    put_be32(blk + 0x08, 0xFFFFFFFF);
    /* [0x0C] rightsib = 0xFFFFFFFF (null) */
    put_be32(blk + 0x0C, 0xFFFFFFFF);
    /* [0x10] blkno = disk address in 512-byte sectors */
    put_be64(blk + 0x10, blkno_abs * 8);
    /* [0x18] lsn = 0 */
    /* [0x20] uuid */
    memcpy(blk + 0x20, uuid, 16);
    /* [0x30] owner = agno */
    put_be32(blk + 0x30, agno);

    /* [0x38] records start here */
    if (numrecs > 0 && rec_data && rec_len > 0)
        memcpy(blk + 0x38, rec_data, rec_len);

    /* [0x34] crc — native uint32_t */
    xfs_set_crc(blk, XFS_BLOCKSIZE, 0x34);
}

/*
 * Write a single inode (512 bytes) into a buffer.
 * For the root directory (ino 128): mode, nlink, inline dir data.
 * For rbmino/rsumino (129,130): allocated but empty.
 * For free inodes (131-191): unallocated.
 */
/*
 * Inode types for write_inode().
 */
#define INODE_ROOT      0   /* Root directory */
#define INODE_RBMINO    1   /* Realtime bitmap */
#define INODE_RSUMINO   2   /* Realtime summary */
#define INODE_FREE      3   /* Free/unallocated inode */

static void write_inode(uint8_t *buf, uint64_t ino, const uint8_t *uuid,
                        int itype, time_t now)
{
    memset(buf, 0, XFS_INODESIZE);

    /* [0x00] magic */
    put_be16(buf + 0x00, MXFS_DINODE_MAGIC);
    /* [0x04] version = 3 (V3 inode, always for CRC-enabled XFS) */
    buf[0x04] = 3;

    if (itype == INODE_ROOT) {
        /* Root directory inode */
        /* [0x02] mode = 040755 = 0x41ED */
        put_be16(buf + 0x02, 0x41ED);
        /* [0x05] format = 1 (LOCAL) */
        buf[0x05] = 1;
        /* [0x10] nlink = 2 */
        put_be32(buf + 0x10, 2);
        /* [0x28] mtime */
        put_be32(buf + 0x28, (uint32_t)now);
        /* [0x30] ctime */
        put_be32(buf + 0x30, (uint32_t)now);
        /* [0x38] size = 6 (short-form dir header) */
        put_be64(buf + 0x38, 6);
        /* [0x53] aformat = 2 (EXTENTS) */
        buf[0x53] = 2;
    } else if (itype == INODE_RBMINO || itype == INODE_RSUMINO) {
        /* Realtime bitmap / summary inodes — allocated, regular file, EXTENTS format */
        /* [0x02] mode = 0100000 = 0x8000 (S_IFREG, no permissions) */
        put_be16(buf + 0x02, 0x8000);
        /* [0x05] format = 2 (EXTENTS) */
        buf[0x05] = 2;
        /* [0x10] nlink = 1 */
        put_be32(buf + 0x10, 1);
        /* [0x28] mtime */
        put_be32(buf + 0x28, (uint32_t)now);
        /* [0x30] ctime */
        put_be32(buf + 0x30, (uint32_t)now);
        /* [0x53] aformat = 2 (EXTENTS) */
        buf[0x53] = 2;
    } else {
        /* Free inode — minimal fields only */
        /* mode=0, format=0, everything else zero */
    }

    /* V3 extension (common to all inodes) */
    /* [0x60] next_unlinked = 0xFFFFFFFF */
    put_be32(buf + 0x60, 0xFFFFFFFF);

    if (itype != INODE_FREE) {
        /* [0x68] changecount = 2 */
        put_be64(buf + 0x68, 2);
        /* [0x90] crtime */
        put_be32(buf + 0x90, (uint32_t)now);
    }

    /* [0x98] ino = self */
    put_be64(buf + 0x98, ino);
    /* [0xA0] uuid */
    memcpy(buf + 0xA0, uuid, 16);

    /* Data fork at 0xB0 */
    if (itype == INODE_ROOT) {
        /* Short-form directory:
         * [0xB0] count = 0 (no entries besides . and ..)
         * [0xB1] i8count = 0 (4-byte parent inos)
         * [0xB2] parent = rootino (128) as big-endian 32-bit
         */
        buf[0xB0] = 0;
        buf[0xB1] = 0;
        put_be32(buf + 0xB2, 128);
    }
    /* RBMINO/RSUMINO with EXTENTS format and 0 extents: data fork is empty (all zeros) */

    /* Compute CRC at offset 0x64 */
    xfs_set_crc(buf, XFS_INODESIZE, 0x64);
}

/*
 * format_xfs_native — Write a minimal XFS v5 filesystem.
 *
 * fd: file descriptor open for writing (O_RDWR)
 * data_size: size of XFS data region in bytes (must be multiple of 4096)
 * base_offset: byte offset on device where XFS data starts
 * uuid: filesystem UUID (16 bytes, pre-generated)
 *
 * Returns 0 on success, -1 on error.
 */
static int format_xfs_native(int fd, uint64_t data_size, uint64_t base_offset,
                             const uint8_t *uuid, uint32_t *log_node_count_io,
                             uint32_t *logblocks_out)
{
    uint32_t log_node_count = *log_node_count_io;   /* 0 = auto-size */
    bool count_explicit = log_node_count != 0;      /* -n given */
    uint32_t h = hdr_blocks();  /* blocks the AG headers take: 1 at 512, 4 at 4096 */
    struct xfs_geom geom;
    uint8_t *hdr = NULL;    /* the AG headers, a sector each */
    uint8_t *block;     /* 4KB working buffer */
    uint8_t *ichunk;    /* 32KB inode chunk buffer */
    uint32_t agno;
    time_t now;
    int rc = -1;

    memset(&geom, 0, sizeof(geom));

    /* Use pre-generated UUID */
    memcpy(geom.uuid, uuid, 16);

    /* ─── Geometry calculation ─── */

    geom.dblocks = data_size / XFS_BLOCKSIZE;

    /*
     * D-LOG-SLICE-SHARED-MULTIWRITER: the internal log is carved
     * into log_node_count per-node slices, the slice index IS the heartbeat
     * slot (identity, no modulo), and the kernel refuses admission of any
     * slot >= log_node_count.  So the count formatted here is the cluster's
     * hard node limit for this filesystem, and every slice must be viable:
     *
     *  - each slice needs ~64MB (16384 fsb).  32MB slices keep the
     *    log tail under constant pressure (rsync wedge); mkfs.xfs has
     *    enforced a 64MB minimum since xfsprogs 5.19.
     *  - XFS caps the whole internal log at 2GiB-10MiB (XFS_MAX_LOG_BYTES,
     *    xfs_fs.h) = 521728 fsb, so at most 32 slices fit; at count=32 each
     *    slice shaves to 16304 fsb (63.7MB) to stay under the cap.
     *  - the log must fit in ONE AG, so AG size is derived FROM the log
     *    requirement (fewer, larger AGs on small devices) — never the other
     *    way around.  If the device cannot host every slice, mkfs FAILS
     *    with the numbers; it never silently shrinks slices (the earlier
     *    AG-fit clamp did, reintroducing the wedge).
     */
    {
        const uint32_t max_log_fsb = (uint32_t)
            (((2ULL << 30) - (10ULL << 20)) / XFS_BLOCKSIZE); /* 521728 */
        const uint32_t slice_want_fsb = 16384;                /* 64MB */
        uint32_t count = log_node_count;
        uint32_t slice_fsb;

        if (count == 0) {
            /* auto: largest power-of-two count <= 32 whose log stays
             * within 1/8 of the data region; tiny devices fall to a
             * single legacy-sized slice. */
            for (count = 32; count >= 2; count >>= 1) {
                slice_fsb = slice_want_fsb;
                if ((uint64_t)count * slice_fsb > max_log_fsb)
                    slice_fsb = max_log_fsb / count;
                if ((uint64_t)count * slice_fsb <= geom.dblocks / 8)
                    break;
            }
            if (count < 2)
                count = 1;
            log_node_count = count;
            *log_node_count_io = count;
        }

        if (count > 1) {
            slice_fsb = slice_want_fsb;
            if ((uint64_t)count * slice_fsb > max_log_fsb)
                slice_fsb = max_log_fsb / count;
            geom.logblocks = count * slice_fsb;
        } else {
            /* single slice: legacy sizing, dblocks/2048 in [1024, 65536] */
            geom.logblocks = (uint32_t)(geom.dblocks / 2048);
            if (geom.logblocks < 1024)
                geom.logblocks = 1024;
            if (geom.logblocks > 65536)
                geom.logblocks = 65536;
        }
    }

    /*
     * XFS convention: agblocks is the standard (maximum) AG size.
     * All AGs except the last have exactly agblocks blocks.
     * The last AG has <= agblocks blocks (the runt).
     * agcount = ceil(dblocks / agblocks).
     *
     * Target ~262144 blocks per AG (~1GB) — but the log AG must contain the
     * whole log (5 header blocks + log + 4 AGFL + 16 btree-root slack), so
     * on devices where a 1GB AG cannot, use fewer, larger AGs.
     */
    geom.agcount = (uint32_t)((geom.dblocks + 262143) / 262144);
    {
        uint64_t log_ag_need = (uint64_t)geom.logblocks + h + 4 + 4 + 16;
        uint64_t max_agcount = geom.dblocks / log_ag_need;

        if (max_agcount < 2) {
            pr_err("mkfs.mxfs: device too small for %u log slices: the log "
                   "needs %llu blocks (%llu MB) inside one AG and the device "
                   "has only %llu blocks (%llu MB) total; use -n with a "
                   "smaller slice count or a bigger device\n",
                   log_node_count,
                   (unsigned long long)log_ag_need,
                   (unsigned long long)(log_ag_need * XFS_BLOCKSIZE >> 20),
                   (unsigned long long)geom.dblocks,
                   (unsigned long long)(geom.dblocks * XFS_BLOCKSIZE >> 20));
            return -1;
        }
        if (geom.agcount > max_agcount)
            geom.agcount = (uint32_t)max_agcount;
    }
    if (geom.agcount < 2)
        geom.agcount = 2;

    /* agblocks = ceil(dblocks / agcount) — guarantees last AG <= agblocks */
    geom.agblocks = (uint32_t)((geom.dblocks + geom.agcount - 1) / geom.agcount);
    geom.last_agblocks = (uint32_t)(geom.dblocks - (uint64_t)(geom.agcount - 1) * geom.agblocks);

    /* Ensure last AG has at least 64 blocks */
    if (geom.last_agblocks < 64) {
        geom.agcount--;
        if (geom.agcount < 2)
            geom.agcount = 2;
        geom.agblocks = (uint32_t)((geom.dblocks + geom.agcount - 1) / geom.agcount);
        geom.last_agblocks = (uint32_t)(geom.dblocks - (uint64_t)(geom.agcount - 1) * geom.agblocks);
    }

    /*
     * (D-RSYNC-LAP-PACE-AG-SHARING-388, design-consult ruling): the kernel
     * gives every node the home AG (node_slot % agcount), so with fewer AGs
     * than nodes, slots >= agcount share a home AG pairwise and their dirops
     * ping-pong the AG EX grant.  Measured 25 AGs / 32 nodes: the 14 shared-AG
     * nodes were exactly the rsync_paired lap-2+ failures (34-60s+ vs 14-27s
     * exclusive); 64 AGs on the same rig: all 32 nodes 14-30s across 8 laps.
     * The log must fit one AG, so agcount is capped at dblocks/log_ag_need;
     * the lever is device size (or fewer slices).  Correctness does not depend
     * on this.
     *
     * The default count is the node limit (32 slices), not the cluster's size:
     * the sharing exists only once a node takes a slot >= agcount, which mkfs
     * cannot know, and costs pace, never correctness.  A WARNING with a minimum
     * device size on every default format of an ordinary LUN under ~64 GB read
     * as "device too small"
     * (D-MKFS-DEFAULT-FORMAT-WARNS-AGCOUNT-BELOW-32-ON-EVERY-LUN-UNDER-64GB), so
     * a default format says it in one line, and the warning with the sizing
     * rule is kept for an explicit -n above agcount: a count the device cannot
     * give every node its own AG for, chosen by the user.
     */
    if (log_node_count > 0 && geom.agcount < log_node_count && !count_explicit) {
        pr_info("mkfs.mxfs: %u allocation groups for %u node slots: nodes in slots "
                "%u-%u share a home AG with a lower slot (pace under contention, "
                "never correctness)\n", geom.agcount, log_node_count,
                geom.agcount, log_node_count - 1);
    } else if (log_node_count > 0 && geom.agcount < log_node_count) {
        uint64_t log_ag_need = (uint64_t)geom.logblocks + h + 4 + 4 + 16;
        uint64_t need_blocks = log_ag_need * (uint64_t)log_node_count;
        uint32_t shared = log_node_count - geom.agcount;

        pr_err("mkfs.mxfs: WARNING: agcount %u < node count %u — %u node slot(s) "
                "(>= %u) will SHARE a home AG with a lower slot and pace "
                "degrades under contention (correctness unaffected).  "
                "Sizing rule: agcount >= nodes (2x for the perf class).  "
                "The %u-slice log (%llu blocks) must fit one AG, so this needs "
                "a device of at least %llu blocks (%llu MB) for %u AGs "
                "(%llu MB for 2x); this device has %llu blocks (%llu MB).\n",
                geom.agcount, log_node_count, shared, geom.agcount,
                log_node_count, (unsigned long long)geom.logblocks,
                (unsigned long long)need_blocks,
                (unsigned long long)(need_blocks * XFS_BLOCKSIZE >> 20),
                log_node_count,
                (unsigned long long)(need_blocks * 2 * XFS_BLOCKSIZE >> 20),
                (unsigned long long)geom.dblocks,
                (unsigned long long)(geom.dblocks * XFS_BLOCKSIZE >> 20));
    }

    geom.agblklog = ceil_log2(geom.agblocks);

    /* Log placement: middle AG */
    geom.log_ag = geom.agcount / 2;

    /* Verify the log fits its AG (log starts at block h + 4 of the log AG,
     * after SB+AGF+AGI+AGFL, BNO, CNT, INO, FINO: block 5 at 512, 8 at 4096;
     * +4 AGFL +16 slack).
     * With multiple slices this must never shrink — a shrunken slice is
     * the wedge — so a misfit is a hard error.  A single legacy
     * slice may still shrink to fit tiny devices. */
    {
        uint32_t log_ag_len = (geom.log_ag == geom.agcount - 1) ?
                               geom.last_agblocks : geom.agblocks;
        if (h + 4 + geom.logblocks + 4 + 16 > log_ag_len) {
            if (log_node_count > 1) {
                pr_err("mkfs.mxfs: internal error: %u-slice log (%u blocks) "
                       "does not fit AG %u (%u blocks) — AG sizing should "
                       "have prevented this\n",
                       log_node_count, geom.logblocks, geom.log_ag,
                       log_ag_len);
                return -1;
            }
            geom.logblocks = log_ag_len - (h + 4) - 4 - 16;
        }
    }

    /* Log start: block h + 4 of the log AG (5 at 512, 8 at 4096).
     * XFS encodes absolute FSBs as (agno << agblklog) | agbno — a packed
     * bitfield, NOT agno * agblocks + agbno.  The kernel's XFS_FSB_TO_AGNO
     * macro uses >> agblklog to extract the AG number. */
    geom.logstart = ((uint64_t)geom.log_ag << geom.agblklog) | (h + 4);

    /* Inode numbers: inode chunk at block 16 (8-aligned), 8 inodes/block = startino 128 */
    geom.rootino = 128;
    geom.rbmino = 129;
    geom.rsumino = 130;

    /* Calculate fdblocks (sum of all AG freeblks).
     * AGFL blocks are reserved for btree allocation and are NOT counted
     * as free — they don't appear in AGF.freeblks or BNO btree records.
     * The mount path validates fdblocks == sum(AGF.freeblks). */
    geom.fdblocks = 0;
    for (agno = 0; agno < geom.agcount; agno++) {
        uint32_t aglen, freeblks, free_start, free_len, free2_start, free2_len;
        uint32_t agfl[4];
        calc_ag_layout(&geom, agno, &aglen, &freeblks,
                       &free_start, &free_len, &free2_start, &free2_len, agfl);
        geom.fdblocks += freeblks;
    }

    pr_verbose("  XFS geometry:\n");
    pr_verbose("    dblocks=%llu agcount=%u agblocks=%u last_agblocks=%u\n",
               (unsigned long long)geom.dblocks, geom.agcount,
               geom.agblocks, geom.last_agblocks);
    pr_verbose("    agblklog=%u log_ag=%u logblocks=%u logstart=%llu\n",
               geom.agblklog, geom.log_ag, geom.logblocks,
               (unsigned long long)geom.logstart);
    pr_verbose("    rootino=%llu fdblocks=%llu\n",
               (unsigned long long)geom.rootino,
               (unsigned long long)geom.fdblocks);

    pr_verbose("  XFS UUID: %02x%02x%02x%02x-%02x%02x-%02x%02x-"
               "%02x%02x-%02x%02x%02x%02x%02x%02x\n",
               geom.uuid[0], geom.uuid[1], geom.uuid[2], geom.uuid[3],
               geom.uuid[4], geom.uuid[5], geom.uuid[6], geom.uuid[7],
               geom.uuid[8], geom.uuid[9], geom.uuid[10], geom.uuid[11],
               geom.uuid[12], geom.uuid[13], geom.uuid[14], geom.uuid[15]);

    /* Allocate working buffers */
    hdr = calloc(h, XFS_BLOCKSIZE);
    block = calloc(1, XFS_BLOCKSIZE);
    ichunk = calloc(1, XFS_INODE_CHUNK_BLOCKS * XFS_BLOCKSIZE);
    if (!hdr || !block || !ichunk) {
        pr_err("mkfs.mxfs: failed to allocate format buffers\n");
        goto out;
    }

    now = format_time();

    /* ─── Write per-AG structures ─── */

    for (agno = 0; agno < geom.agcount; agno++) {
        uint32_t aglen, freeblks, free_start, free_len, free2_start, free2_len;
        uint32_t agfl[4];
        uint64_t ag_byte_offset = base_offset + (uint64_t)agno * geom.agblocks * XFS_BLOCKSIZE;

        calc_ag_layout(&geom, agno, &aglen, &freeblks,
                       &free_start, &free_len, &free2_start, &free2_len, agfl);

        pr_verbose("  AG %u: aglen=%u freeblks=%u free=[%u+%u]",
                   agno, aglen, freeblks, free_start, free_len);
        if (free2_len > 0)
            pr_verbose(" [%u+%u]", free2_start, free2_len);
        pr_verbose("\n");

        /* ─── The headers: SB, AGF, AGI, AGFL, a sector each (four sectors in
         * block 0 at 512; blocks 0-3 at 4096) ─── */
        memset(hdr, 0, (size_t)h * XFS_BLOCKSIZE);

        write_sb_sector(hdr + 0, &geom, agno);
        /* the run exclusion: the new primary superblock is written marked in progress,
         * with this run's owner record, so a mount that reads the new envelope before
         * the format is done is refused as it is by the old marked one; the mark is
         * cleared (from this image) once everything is durable */
        if (agno == 0 && mkfs_marked) {
            hdr[MXFS_OFF_SB_INPROGRESS] = 1;
            memcpy(hdr + MXFS_OFF_OWNER_OFF, &mkfs_owner, sizeof(mkfs_owner));
            xfs_set_crc(hdr, dev_lbs, MXFS_OFF_SB_CRC_OFF);
            memcpy(mkfs_sb_marked, hdr, dev_lbs);
            mkfs_sb_ss = dev_lbs;
        }
        /* longest = the larger free extent; if two extents, free2_len is the bigger one */
        {
            uint32_t longest = free_len;
            if (free2_len > longest)
                longest = free2_len;
            write_agf_sector(hdr + dev_lbs, &geom, agno, aglen, freeblks, longest);
        }
        write_agi_sector(hdr + 2 * dev_lbs, &geom, agno, aglen);
        write_agfl_sector(hdr + 3 * dev_lbs, &geom, agno, agfl);

        if (write_sectors(fd, ag_byte_offset, hdr, (uint64_t)h * XFS_BLOCKSIZE) < 0)
            goto out;

        /* ─── Block h: BNO btree root, the first block after the headers ─── */
        if (free2_len > 0) {
            /* AG 0: two free extents (gap before inode chunk + main free space) */
            uint8_t rec2[16];

            /* BNO btree: records sorted by startblock */
            memset(rec2, 0, sizeof(rec2));
            put_be32(rec2 + 0, free_start);    /* extent 1: startblock */
            put_be32(rec2 + 4, free_len);      /* extent 1: blockcount */
            put_be32(rec2 + 8, free2_start);   /* extent 2: startblock */
            put_be32(rec2 + 12, free2_len);    /* extent 2: blockcount */

            write_btree_block(block, MXFS_ABTB_CRC_MAGIC, agno,
                              (uint64_t)agno * geom.agblocks + h,
                              2, rec2, 16, geom.uuid);
        } else {
            /* Single free extent */
            uint8_t rec[8];
            memset(rec, 0, sizeof(rec));
            put_be32(rec + 0, free_start);     /* startblock */
            put_be32(rec + 4, free_len);       /* blockcount */

            write_btree_block(block, MXFS_ABTB_CRC_MAGIC, agno,
                              (uint64_t)agno * geom.agblocks + h,
                              1, rec, 8, geom.uuid);
        }

        if (write_sectors(fd, ag_byte_offset + (uint64_t)h * XFS_BLOCKSIZE, block,
                          XFS_BLOCKSIZE) < 0)
            goto out;

        /* ─── Block h + 1: CNT btree root ─── */
        if (free2_len > 0) {
            /* AG 0: two free extents, CNT btree sorted by blockcount (ascending) */
            uint8_t rec2[16];
            memset(rec2, 0, sizeof(rec2));

            /* Smaller extent first (gap: 7 blocks), then larger (main free space) */
            put_be32(rec2 + 0, free_start);    /* extent 1: startblock (smaller) */
            put_be32(rec2 + 4, free_len);      /* extent 1: blockcount */
            put_be32(rec2 + 8, free2_start);   /* extent 2: startblock (larger) */
            put_be32(rec2 + 12, free2_len);    /* extent 2: blockcount */

            write_btree_block(block, MXFS_ABTC_CRC_MAGIC, agno,
                              (uint64_t)agno * geom.agblocks + h + 1,
                              2, rec2, 16, geom.uuid);
        } else {
            /* Single free extent */
            uint8_t rec[8];
            memset(rec, 0, sizeof(rec));
            put_be32(rec + 0, free_start);     /* startblock */
            put_be32(rec + 4, free_len);       /* blockcount */

            write_btree_block(block, MXFS_ABTC_CRC_MAGIC, agno,
                              (uint64_t)agno * geom.agblocks + h + 1,
                              1, rec, 8, geom.uuid);
        }

        if (write_sectors(fd, ag_byte_offset + (uint64_t)(h + 1) * XFS_BLOCKSIZE, block,
                          XFS_BLOCKSIZE) < 0)
            goto out;

        /* ─── Block h + 2: INO btree root ─── */
        if (agno == 0) {
            /* AG 0: one inobt record for the inode chunk at block 16 */
            uint8_t ino_rec[16];
            memset(ino_rec, 0, sizeof(ino_rec));
            /* startino = 128 (block 16 * 8 inodes/block) */
            put_be32(ino_rec + 0, 128);
            /* holemask = 0 */
            put_be16(ino_rec + 4, 0);
            /* count = 64 */
            ino_rec[6] = 64;
            /* freecount = 61 */
            ino_rec[7] = 61;
            /* free bitmap: 0xFFFFFFFFFFFFFFF8 (inodes 0-2 allocated, 3-63 free) */
            put_be64(ino_rec + 8, 0xFFFFFFFFFFFFFFF8ULL);

            write_btree_block(block, MXFS_IBT_CRC_MAGIC, agno,
                              (uint64_t)agno * geom.agblocks + h + 2,
                              1, ino_rec, 16, geom.uuid);
        } else {
            /* Other AGs: empty inobt */
            write_btree_block(block, MXFS_IBT_CRC_MAGIC, agno,
                              (uint64_t)agno * geom.agblocks + h + 2,
                              0, NULL, 0, geom.uuid);
        }

        if (write_sectors(fd, ag_byte_offset + (uint64_t)(h + 2) * XFS_BLOCKSIZE, block,
                          XFS_BLOCKSIZE) < 0)
            goto out;

        /* ─── Block h + 3: FINO btree root (free inode btree) ─── */
        if (agno == 0) {
            /* AG 0: finobt has same record as inobt (the chunk has 61 free inodes) */
            uint8_t fino_rec[16];
            memset(fino_rec, 0, sizeof(fino_rec));
            /* startino = 128 (block 16 * 8 inodes/block) */
            put_be32(fino_rec + 0, 128);
            /* holemask = 0 */
            put_be16(fino_rec + 4, 0);
            /* count = 64 */
            fino_rec[6] = 64;
            /* freecount = 61 */
            fino_rec[7] = 61;
            /* free bitmap: 0xFFFFFFFFFFFFFFF8 (inodes 0-2 allocated, 3-63 free) */
            put_be64(fino_rec + 8, 0xFFFFFFFFFFFFFFF8ULL);

            write_btree_block(block, MXFS_FIBT_CRC_MAGIC, agno,
                              (uint64_t)agno * geom.agblocks + h + 3,
                              1, fino_rec, 16, geom.uuid);
        } else {
            /* Other AGs: empty finobt (no inode chunks, so no free inodes) */
            write_btree_block(block, MXFS_FIBT_CRC_MAGIC, agno,
                              (uint64_t)agno * geom.agblocks + h + 3,
                              0, NULL, 0, geom.uuid);
        }

        if (write_sectors(fd, ag_byte_offset + (uint64_t)(h + 3) * XFS_BLOCKSIZE, block,
                          XFS_BLOCKSIZE) < 0)
            goto out;

        /* ─── Inode chunk (AG 0, blocks 16-23) ─── */
        if (agno == 0) {
            int i;
            memset(ichunk, 0, XFS_INODE_CHUNK_BLOCKS * XFS_BLOCKSIZE);

            /* Inode 0 (ino 128): root directory */
            write_inode(ichunk + 0 * XFS_INODESIZE, 128, geom.uuid, INODE_ROOT, now);

            /* Inode 1 (ino 129): rbmino — allocated, empty extents */
            write_inode(ichunk + 1 * XFS_INODESIZE, 129, geom.uuid, INODE_RBMINO, now);

            /* Inode 2 (ino 130): rsumino — allocated, empty extents */
            write_inode(ichunk + 2 * XFS_INODESIZE, 130, geom.uuid, INODE_RSUMINO, now);

            /* Inodes 3-63 (ino 131-191): free inodes */
            for (i = 3; i < XFS_INODES_PER_CHUNK; i++)
                write_inode(ichunk + i * XFS_INODESIZE,
                            128 + (uint64_t)i, geom.uuid, INODE_FREE, now);

            if (write_sectors(fd, ag_byte_offset + 16 * XFS_BLOCKSIZE,
                              ichunk, XFS_INODE_CHUNK_BLOCKS * XFS_BLOCKSIZE) < 0)
                goto out;
        }
    }

    /* ─── Zero the log area ─── */
    /* geom.logstart is a packed FSB (agno << agblklog | agbno) for the SB.
     * Physical byte offset uses the linear formula: (agno * agblocks + agbno) * blocksize.
     * These differ when agblocks != 2^agblklog. */
    {
        uint64_t log_phys_byte = base_offset +
            ((uint64_t)geom.log_ag * geom.agblocks + h + 4) * XFS_BLOCKSIZE;

        pr_verbose("  Zeroing log: %u blocks at AG %u block %u (byte offset %llu)\n",
                   geom.logblocks, geom.log_ag, h + 4,
                   (unsigned long long)log_phys_byte);

        if (skip_log_zero) {
            /* TEST ONLY (-Z): leave whatever the previous filesystem
             * incarnation wrote in the log slices.  Exists to measure what
             * recovery does with a slice that was never zeroed
             * (tests/d0531_stale_slice_recovery.sh); never for a real
             * format. */
            pr_err("mkfs.mxfs: TEST ONLY -Z: log region NOT zeroed (%u blocks "
                   "at byte %llu keep their previous contents)\n",
                   geom.logblocks, (unsigned long long)log_phys_byte);
        } else if (log_zero_by_claim) {
            /* -L claim: each slice is zeroed and proven by its first
             * claimant before anything reads it (the lifecycle records
             * written INIT_REQUIRED below) */
            if (getenv("MKFS_MXFS_PHASE_TIMES") &&
                atoi(getenv("MKFS_MXFS_PHASE_TIMES")))
                printf("mkfs.mxfs: PHASE zero_region off=%llu len=%llu "
                       "method=claim threads=0 zero_ms=0.0 verify_ms=0.0\n",
                       (unsigned long long)log_phys_byte,
                       (unsigned long long)geom.logblocks * XFS_BLOCKSIZE);
            pr_verbose("  Log slices left to the claim-time zero (-L claim)\n");
        } else if (zero_region(fd, log_phys_byte,
                        (uint64_t)geom.logblocks * XFS_BLOCKSIZE) < 0)
            goto out;
    }

    if (logblocks_out)
        *logblocks_out = geom.logblocks;
    rc = 0;
    pr_verbose("  XFS format complete\n");

out:
    free(hdr);
    free(block);
    free(ichunk);
    return rc;
}

/* ─── Existing-signature check ─── */

/*
 * What the device already holds, or NULL when it looks empty: like mkfs.xfs
 * and mkfs.ext4, a format proceeds without asking on an empty device and
 * refuses without -f when there is something to destroy.  MXFS's own
 * envelope first (blkid does not know it), then whatever blkid -p finds
 * (filesystems, partition tables, LVM, RAID, swap), then the XFS magic for a
 * host without blkid.
 */
/* Whatever blkid -p finds (it has no MXFS prober, so a MeshXFS volume shows as
 * nothing, or as a stale signature another format left outside MXFS's own
 * regions), or NULL. */
static const char *blkid_signature(const char *device, char *buf, size_t buflen)
{
    if (!strchr(device, '\'') &&
        (access("/sbin/blkid", X_OK) == 0 || access("/usr/sbin/blkid", X_OK) == 0)) {
        char cmd[512], line[128];
        FILE *p;

        snprintf(cmd, sizeof(cmd),
                 "blkid -p -o export -- '%s' 2>/dev/null | "
                 "sed -n 's/^\\(TYPE\\|PTTYPE\\)=//p' | head -1", device);
        p = popen(cmd, "r");
        if (p) {
            if (fgets(line, sizeof(line), p) && line[0] && line[0] != '\n') {
                line[strcspn(line, "\n")] = '\0';
                snprintf(buf, buflen, "an existing '%s' signature", line);
                pclose(p);
                return buf;
            }
            pclose(p);
        }
    }
    return NULL;
}

static const char *existing_signature(const char *device, char *buf, size_t buflen)
{
    unsigned char sb[512];
    int fd = open(device, O_RDONLY);

    if (fd >= 0) {
        ssize_t n = pread(fd, sb, sizeof(sb), 0);

        close(fd);
        if (n == (ssize_t)sizeof(sb)) {
            uint32_t m = (uint32_t)sb[0] | (uint32_t)sb[1] << 8 |
                         (uint32_t)sb[2] << 16 | (uint32_t)sb[3] << 24;

            if (m == MXFS_FORMAT_MAGIC)
                return "an MXFS filesystem";
            if (!memcmp(sb, "XFSB", 4))
                return "an XFS filesystem";
        }
    }
    return blkid_signature(device, buf, buflen);
}

/*
 * A forced format clears every signature blkid knows before writing anything.
 * MXFS writes only its own regions, so a foreign superblock outside them (an
 * OCFS2 one at 8 KiB, a GPT backup at the end of the device) survived the
 * format and blkid, udev and Proxmox went on reporting the MeshXFS volume as
 * the old filesystem (D-MKFS-FORCE-LEAVES-FOREIGN-SIGNATURES-BLKID-REPORTS-MXFS-AS-OCFS2).
 * Returns 0 when blkid finds nothing afterwards.
 */
static int wipe_foreign_signatures(const char *device)
{
    char sigbuf[160], cmd[512];
    const char *found = blkid_signature(device, sigbuf, sizeof(sigbuf));
    int rc;

    if (!found)
        return 0;
    if (access("/sbin/wipefs", X_OK) != 0 && access("/usr/sbin/wipefs", X_OK) != 0) {
        pr_err("mkfs.mxfs: %s holds %s and wipefs is not installed to clear it; "
               "install util-linux or clear it first\n", device, found);
        return -1;
    }
    pr_info("mkfs.mxfs: clearing %s from %s\n", found, device);
    snprintf(cmd, sizeof(cmd), "wipefs -a -q -- '%s'", device);
    rc = system(cmd);
    if (rc != 0) {
        pr_err("mkfs.mxfs: wipefs -a %s failed (status %d)\n", device, rc);
        return -1;
    }
    found = blkid_signature(device, sigbuf, sizeof(sigbuf));
    if (found) {
        pr_err("mkfs.mxfs: %s still holds %s after wipefs -a\n", device, found);
        return -1;
    }
    return 0;
}

/*
 * A forced format's foreign signatures cleared on a SCSI LUN by passthrough
 * (mkfs_sg_on, above write_sectors): wipefs -a's own writes go the ordinary way,
 * and a copy of one requeued behind a path failure could land after step 5 and
 * zero bytes of the new envelope (the PMBR's 0x1fe and swap's 0xff6 both sit in
 * its first block).  wipefs lists what -a would erase (offset and length of each
 * magic); each magic's blocks are read (READ(16) FUA), the magic zeroed and the
 * blocks written back (WRITE(16) FUA), executed at most once.  The run's
 * descriptor stays open throughout.  0 cleared or nothing found; -1 failed or not
 * listable (nothing is then cleared the ordinary way).
 */
static int wipe_signatures_sg(int fd, const char *device)
{
    char sigbuf[160], cmd[512], line[128];
    const char *found = blkid_signature(device, sigbuf, sizeof(sigbuf));
    unsigned nsig = 0;
    FILE *p;
    int rc = 0;

    if (!found)
        return 0;
    if (access("/sbin/wipefs", X_OK) != 0 && access("/usr/sbin/wipefs", X_OK) != 0) {
        pr_err("mkfs.mxfs: %s holds %s and wipefs is not installed to list it; "
               "install util-linux or clear it first\n", device, found);
        return -1;
    }
    pr_info("mkfs.mxfs: clearing %s from %s (SCSI passthrough)\n", found, device);
    snprintf(cmd, sizeof(cmd),
             "wipefs --noheadings --parsable --output OFFSET,LENGTH -- '%s' 2>/dev/null",
             device);
    p = popen(cmd, "r");
    if (!p) {
        pr_err("mkfs.mxfs: wipefs could not be run to list %s's signatures\n", device);
        return -1;
    }
    while (rc == 0 && fgets(line, sizeof(line), p)) {
        unsigned long long so, sl;
        uint64_t b0, nb;
        uint8_t *blk;

        if (sscanf(line, "%llx,%llu", &so, &sl) != 2 || sl == 0 || sl > 4096) {
            pr_err("mkfs.mxfs: wipefs listed a signature this run cannot read: %s", line);
            rc = -1;
            break;
        }
        b0 = so / dev_lbs * dev_lbs;
        nb = (so + sl - b0 + dev_lbs - 1) / dev_lbs * dev_lbs;
        if (posix_memalign((void **)&blk, 4096, nb) != 0) {
            rc = -1;
            break;
        }
        if (mxfs_off_plat_read(fd, b0, blk, (uint32_t)nb, dev_lbs) != 0) {
            pr_err("mkfs.mxfs: reading the %llu-byte signature at offset 0x%llx failed\n",
                   sl, so);
            rc = -1;
        } else {
            int wrc;

            memset(blk + (so - b0), 0, sl);
            wrc = mxfs_off_plat_write(fd, b0, blk, (uint32_t)nb, dev_lbs);
            if (wrc != 0) {
                mkfs_sg_fail("signature clear", b0, nb, wrc);
                rc = -1;
            } else {
                nsig++;
            }
        }
        free(blk);
    }
    if (pclose(p) != 0 && rc == 0) {
        pr_err("mkfs.mxfs: wipefs failed to list %s's signatures\n", device);
        rc = -1;
    }
    if (rc != 0)
        return -1;
    found = blkid_signature(device, sigbuf, sizeof(sigbuf));
    if (found) {
        pr_err("mkfs.mxfs: %s still holds %s after clearing %u signature(s)\n", device,
               found, nsig);
        return -1;
    }
    return 0;
}

/* ─── Usage ─── */

/* ─── The run exclusion ───
 *
 * mkfs_mxfs -f overwrites every region of a volume.  Before its first write it
 * proves that nothing else can be writing the device, in the form the offline tools
 * use (tools/mxfs_offline.h), and fails closed:
 *  (a) a readable MXFS volume (envelope, and a primary superblock of its sector size
 *      at its data offset): no heartbeat slot advancing over the recheck window, no
 *      PR key registered, no DRBD peer able to write (mxfs_off_prove_no_writer); then
 *      the shared claim -- the mark set by COMPARE AND WRITE in the old primary
 *      superblock, the run's Write Exclusive - Registrants Only reservation, the
 *      second look (mxfs_off_claim_snapshot/take).  A mark another run holds refuses;
 *      a stopped mkfs_mxfs run's own mark is taken over when its owner is proven gone
 *      (its host and boot with its pid gone, or -R <host>).
 *  (b) an MXFS magic whose envelope or superblock cannot be used: there is no superblock
 *      to mark; the heartbeat table at this format's disklock offset over the same
 *      window, the PR keys, the DRBD peer's role.
 *  (c) no MXFS volume (a first format): the PR keys and the DRBD peer's role (no node can
 *      be mounted on it, so there is no heartbeat table to read and no window to wait).
 *  In (b) and (c) the run then marks the sector THIS format's primary superblock goes to
 *  (mkfs_mark_new_sb): a stub carrying sb_inprogress and this run's owner record, set by
 *  COMPARE AND WRITE from what the look read, then the run's reservation and a second look
 *  -- the claim's own order.  So in every case, from the run's first write on, the sector
 *  a mount reads as the primary superblock is marked (a mount that read the old envelope
 *  and stalls before its superblock read is refused at that read: code review of the
 *  exclusion, second pass, B2), two formats racing on one LUN exclude each other (the
 *  CAW, then the reservation), and a stopped run leaves a mark it can find again.
 *  In (a) with a layout that moves the primary superblock, the stub is written at the
 *  new offset before the old envelope is invalidated.  A rerun that finds no envelope
 *  but this format's sector marked by a stopped mkfs_mxfs run takes that run over as (a)
 *  does (owner proven gone, or -R <host>; its run key preempted): B3.
 * A device that answers no SCSI PR and is not DRBD needs none of it: the module admits a
 * clustered mount only where PR answers, so only this host could hold it, and the exclusive
 * open has ruled that out (the cost of a format there is unchanged).
 * A dead node's heartbeat record does not advance, so it never refuses.  A registered
 * PR key always refuses, this host's own included (a format would erase the ledger
 * entry that lets the next mount recognise it), and the remedy is printed.
 */
static void mkfs_key_remedy(const char *device)
{
    fprintf(stderr,
            "mkfs.mxfs: an initiator whose key is registered can still write %s, and a\n"
            "  format over it would erase the ledger entry that lets the next mount\n"
            "  recognise the key.  On the host whose initiator registered it (this host\n"
            "  too, if it is its own: a mount that ended without its teardown), let it go:\n"
            "      sg_persist --out --register --param-rk=<key> --param-sark=0 %s\n"
            "  and fence a node that is down.  Then run mkfs_mxfs again.  Nothing has been\n"
            "  written.\n", device, device);
}

/* the device-level proof alone, for a device with no usable envelope: the PR keys and the
 * DRBD role, and with `window` (an MXFS magic is there: case (b)) the heartbeat table at this
 * format's disklock offset over the recheck window.  A first format (case (c)) has no
 * heartbeat table to read: a node cannot be mounted on a device with no MXFS volume. */
static int mkfs_device_proof(int fd, int dfd, const char *device, uint64_t new_dl_off,
                             bool window)
{
    uint64_t keys[MXFS_OFF_PR_MAX_KEYS];
    int m, n, unsupported = 0;

    if (window && mxfs_off_hb_window_quiet(dfd, new_dl_off, dev_lbs) != 0) {
        fprintf(stderr, "mkfs.mxfs: %s: refused: a node is heartbeating into it; nothing "
                "has been written\n", device);
        return -1;
    }
    m = mxfs_off_drbd_minor(fd);
    if (m >= 0) {
        /* the claim's own rule (mxfs_off_device_writers): the link Connected on protocol C,
         * this replica Primary and the peer Secondary -- a link that is down lets a Primary
         * peer write its own replica (code review of the exclusion, F6) */
        char why[512];

        if (mxfs_off_device_writers(fd, why, sizeof(why)) != 0) {
            fprintf(stderr, "mkfs.mxfs: %s: refused: %s; nothing has been written\n", device,
                    why);
            return -1;
        }
        printf("  DRBD: the link is Connected on protocol C and the peer is Secondary\n");
        return 0;
    }
    n = mxfs_off_pr_read_keys(fd, keys, MXFS_OFF_PR_MAX_KEYS, &unsupported);
    if (unsupported) {
        printf("  SCSI PR: this device answers no PERSISTENT RESERVE IN: no registered "
               "initiator to check\n");
        return 0;
    }
    if (n < 0) {
        fprintf(stderr, "mkfs.mxfs: %s: refused: PERSISTENT RESERVE IN (READ KEYS) failed, "
                "so a registered writer cannot be ruled out; nothing has been written\n",
                device);
        return -1;
    }
    if (n > 0) {
        int foreign = 0;

        /* in a takeover of a stopped format its own run key (the one its mark's owner record
         * names) is the one this run moves or preempts, not a writer; any other key -- another
         * run's MXOR key included -- still refuses (third review, F6) */
        for (int i = 0; i < n; i++)
            foreign += !(mkfs_tk_key && keys[i] == mkfs_tk_key);
        if (foreign > 0) {
            bool runonly = true;

            for (int i = 0; i < n; i++)
                runonly &= mxfs_off_run_key(keys[i]);
            fprintf(stderr, "mkfs.mxfs: %s: refused: %d PR key(s) are registered on this "
                    "LUN:\n", device, n);
            for (int i = 0; i < n; i++)
                fprintf(stderr, "          0x%016llx%s\n", (unsigned long long)keys[i],
                        mxfs_off_run_key(keys[i]) ? "  (an offline run's key)" : "");
            if (runonly && !mkfs_tk_key)
                /* no envelope and only run keys: most likely a mkfs_mxfs run stopped after it
                 * invalidated the old envelope, whose mark is where ITS layout put the primary
                 * superblock -- not where this run's options put it (third review, F5) */
                fprintf(stderr, "mkfs.mxfs: %s: only offline runs' keys: if a mkfs_mxfs run "
                        "stopped here, run mkfs_mxfs -f again with that run's options on the "
                        "unchanged device (its mark is then found and taken over); a chk_mxfs, "
                        "mxfs_admin or resize_mxfs run is finished by that tool's own -r.\n",
                        device);
            mkfs_key_remedy(device);
            return -1;
        }
        printf("  SCSI PR: only the stopped run's key, moved or preempted when its mark is "
               "taken over\n");
        return 0;
    }
    printf("  SCSI PR: no registered initiator\n");
    return 0;
}

/* this run's owner record, as mxfs_off_claim_take writes it (the token drawn here) */
static int mkfs_owner_fill(struct mxfs_off_owner *o)
{
    char hn[64] = "";

    memset(o, 0, sizeof(*o));
    memcpy(o->magic, MXFS_OFF_OWNER_MAGIC, 8);
    o->tool = MXFS_OFF_TOOL_MKFS;
    o->pid = (uint32_t)getpid();
    o->when = (uint64_t)time(NULL);
    gethostname(hn, sizeof(hn) - 1);
    memcpy(o->host, hn, sizeof(o->host));
    mxfs_off_owner_start_put(o);        /* tools/mxfs_offline.h THE OWNER'S START TIME */
    mxfs_off_host_uuid(o->host_uuid);
    o->pidns = mxfs_off_pidns();
    mxfs_off_boot_id(o->boot);
    return read_random_bytes(&o->token, sizeof(o->token));
}

/* the marked stub of this format's primary superblock: the MXSB magic, sb_sectsize,
 * sb_inprogress and the owner record, CRC-sealed; every other field zero.  A mount reading
 * it is refused at its first superblock read (the mark, or the fields); step 4 replaces it
 * with the real superblock, marked the same, in one write */
static void mkfs_stub_sb(uint8_t *sec, uint32_t ss, const struct mxfs_off_owner *o)
{
    memset(sec, 0, ss);
    put_be32(sec, MXFS_SB_MAGIC);
    put_be16(sec + 102, (uint16_t)ss);
    sec[MXFS_OFF_SB_INPROGRESS] = 1;
    memcpy(sec + MXFS_OFF_OWNER_OFF, o, sizeof(*o));
    xfs_set_crc(sec, ss, MXFS_OFF_SB_CRC_OFF);
}

/* is this sector a primary superblock (stub or real) marked by a mkfs_mxfs run? */
static bool mkfs_sector_mkfs_marked(const uint8_t *sec, struct mxfs_off_owner *o)
{
    return (((uint32_t)sec[0] << 24) | ((uint32_t)sec[1] << 16) |
            ((uint32_t)sec[2] << 8) | sec[3]) == MXFS_SB_MAGIC &&
           sec[MXFS_OFF_SB_INPROGRESS] && mxfs_off_mark_owner(sec, o) == MXFS_OFF_TOOL_MKFS;
}

/* (b)/(c): mark this format's primary superblock sector, as the claim marks (a)'s: a
 * takeover holds the reservation first (the stopped run's key preempted, its mark standing
 * throughout); the stub by COMPARE AND WRITE from `snap` (what the look read there); a
 * fresh run then takes its reservation; then the second look -- the sector still this
 * run's, no writer at the device.  0 marked; -1 refused (printed), with nothing of the
 * run's left but what is said. */
static int mkfs_mark_new_sb(int fd, int dfd, const char *device, const uint8_t *snap,
                            bool takeover)
{
    uint8_t stub[4096] __attribute__((aligned(4096)));
    uint8_t cur[4096] __attribute__((aligned(4096)));
    char why[1024] = "";
    const uint32_t ss = dev_lbs;
    const uint64_t off = mkfs_new_sb_off;
    int rc;

    if (mkfs_owner_fill(&mkfs_owner) != 0)
        return -1;
    mkfs_stub_sb(stub, ss, &mkfs_owner);
    /* this boot in this machine's record before the mark names it (tools/mxfs_offline.h
     * THIS MACHINE'S BOOTS): the mkfs_mxfs -f that takes this run over, should it stop,
     * asks for it */
    if (mxfs_off_boot_proof())
        mxfs_off_boot_record("mkfs.mxfs", device, "mkfs_mxfs -f", "-R");
    if (takeover && mxfs_off_resv_take(fd, "mkfs.mxfs", device, &mkfs_owner, true) != 0) {
        fprintf(stderr, "mkfs.mxfs: %s: refused: the stopped run's mark was not taken over; "
                "nothing has been written\n", device);
        return -1;
    }
    mxfs_off_tolerate_run_keys = false;
    rc = mxfs_off_plat_caw(fd, off, snap, stub, ss);
    if (rc == -2 || rc == -3) {
        /* no COMPARE AND WRITE (DRBD with the peer Secondary, a harness's loop, a target
         * without the command): the sector read again must still be what the look read;
         * on a SCSI LUN the reservation taken next keeps a second run out */
        if (mxfs_off_plat_read(dfd, off, cur, ss, ss) < 0 || memcmp(cur, snap, ss) != 0)
            rc = 1;
        else
            rc = write_sectors(fd, off, stub, ss) == 0 && fsync(fd) == 0 ? 0 : -1;
    } else if (rc == -1 && mxfs_off_plat_read(dfd, off, cur, ss, ss) == 0) {
        rc = !memcmp(cur, stub, ss) ? 0 : !memcmp(cur, snap, ss) ? -5 : -1;
    }
    if (rc != 0) {
        fprintf(stderr, "mkfs.mxfs: %s: refused: %s\n", device,
                rc == 1 ? "the sector this format's primary superblock goes to changed since "
                          "the look read it (another format, or a writer, on another node); "
                          "nothing has been written" :
                rc == -4 ? "a node holds the LUN's reservation (it is mounting or mounted); "
                           "nothing has been written" :
                rc == -5 ? "marking it failed with an unknown outcome and it reads unmarked; "
                           "nothing else has been written, but a command still queued at the "
                           "target may yet land the mark: if it does, run mkfs_mxfs -f again "
                           "on this host (it takes its own stopped mark over)" :
                           "marking it failed and its state is unknown: the mark MAY be set; "
                           "when no node runs a format, run mkfs_mxfs -f again");
        (void)mxfs_off_resv_drop(fd, "mkfs.mxfs", device);
        /* a mark that may yet stand keeps the DRBD fence with it (the caller) */
        mkfs_stub_unknown = rc == -1 || rc == -5;
        return -1;
    }
    mkfs_marked = true;                 /* the release clears it; the exit note names it */
    mkfs_stub_done = true;
    /* the second look; a fresh run registers only now, its mark standing */
    if (!takeover && (rc = mxfs_off_resv_take(fd, "mkfs.mxfs", device, &mkfs_owner,
                                              false)) != 0)
        snprintf(why, sizeof(why), "this run's reservation could not be held (above)");
    else if (mxfs_off_plat_read(dfd, off, cur, ss, ss) < 0)
        snprintf(why, sizeof(why), "the marked sector could not be read again");
    else if (memcmp(cur, stub, ss) != 0)
        snprintf(why, sizeof(why), "the marked sector was rewritten after this run marked it "
                 "(a writer that takes no claim)");
    else
        (void)mxfs_off_device_writers(fd, why, sizeof(why));
    if (why[0]) {
        /* the key goes before the mark (no key without a mark); the sector goes back to
         * what the look read, only if it is still this run's stub */
        if (mxfs_off_resv_drop(fd, "mkfs.mxfs", device) != 0) {
            fprintf(stderr, "mkfs.mxfs: %s: refused: %s; the mark stays with this run's key: "
                    "when no node runs a format, run mkfs_mxfs -f again on this host\n",
                    device, why);
            return -1;
        }
        rc = mxfs_off_plat_caw(fd, off, stub, snap, ss);
        if (rc == -2 || rc == -3)
            rc = mxfs_off_plat_read(dfd, off, cur, ss, ss) == 0 && !memcmp(cur, stub, ss) &&
                 write_sectors(fd, off, snap, ss) == 0 && fsync(fd) == 0 ? 0 : -1;
        fprintf(stderr, "mkfs.mxfs: %s: refused: %s; %s\n", device, why,
                rc == 0 && takeover ? "the stopped run's mark is put back (its key already "
                                      "gone), nothing else was written" :
                rc == 0 ? "the mark is cleared, nothing else was written" :
                rc == 1 ? "the sector was rewritten since the mark, nothing else was written" :
                          "the mark could NOT be cleared: when no node runs a format, run "
                          "mkfs_mxfs -f again");
        if (rc == 0 || rc == 1)
            mkfs_marked = mkfs_stub_done = false;
        return -1;
    }
    printf("  this format's primary superblock sector (byte %llu) is marked in progress: "
           "no node can mount until the format is done\n", (unsigned long long)off);
    return 0;
}

/* a loop device another path can reach: its backing file mapped by another loop device too,
 * or on a filesystem other hosts can mount (network or cluster).  0 neither; -1 refused
 * (printed).  The exclusive open keeps out a second opener of THIS device node only. */
static int mkfs_loop_shared(const struct stat *st, const char *device)
{
    static const struct { long magic; const char *name; } shared_fs[] = {
        { 0x6969, "NFS" }, { 0xFF534D42, "CIFS" }, { 0xFE534D42, "SMB2" },
        { 0x00C36400, "Ceph" }, { 0x01161970, "GFS2" }, { 0x7461636F, "OCFS2" },
        { 0x65735546, "FUSE" }, { 0x47504653, "GPFS" }, { 0x0BD00BD0, "Lustre" },
    };
    char p[160], bf[4096];
    struct stat bst;
    struct statfs sfs;
    DIR *d;
    struct dirent *de;
    FILE *f;
    size_t l;

    snprintf(p, sizeof(p), "/sys/dev/block/%u:%u/loop/backing_file", major(st->st_rdev),
             minor(st->st_rdev));
    f = fopen(p, "re");
    if (!f || !fgets(bf, sizeof(bf), f)) {
        if (f)
            fclose(f);
        fprintf(stderr, "mkfs.mxfs: %s: refused: its loop backing file cannot be read (%s), "
                "so another path to it cannot be ruled out; nothing has been written\n",
                device, p);
        return -1;
    }
    fclose(f);
    l = strlen(bf);
    while (l && (bf[l - 1] == '\n' || bf[l - 1] == ' '))
        bf[--l] = 0;
    if (stat(bf, &bst) != 0) {
        fprintf(stderr, "mkfs.mxfs: %s: refused: its backing file %s cannot be examined (%s); "
                "nothing has been written\n", device, bf, strerror(errno));
        return -1;
    }
    if (statfs(bf, &sfs) == 0) {
        for (size_t i = 0; i < sizeof(shared_fs) / sizeof(shared_fs[0]); i++)
            if ((long)sfs.f_type == shared_fs[i].magic) {
                fprintf(stderr, "mkfs.mxfs: %s: refused: its backing file %s is on %s, which "
                        "other hosts can reach, and a loop device answers no persistent "
                        "reservation to keep them out; nothing has been written\n", device,
                        bf, shared_fs[i].name);
                return -1;
            }
    }
    d = opendir("/sys/block");
    while (d && (de = readdir(d)) != NULL) {
        char q[300], ob[4096];
        struct stat ost;
        FILE *g;

        if (strncmp(de->d_name, "loop", 4) != 0)
            continue;
        snprintf(q, sizeof(q), "/sys/block/%s/dev", de->d_name);
        g = fopen(q, "re");
        if (g) {
            unsigned ma, mi;

            if (fscanf(g, "%u:%u", &ma, &mi) == 2 && makedev(ma, mi) == st->st_rdev) {
                fclose(g);
                continue;               /* this device itself */
            }
            fclose(g);
        }
        snprintf(q, sizeof(q), "/sys/block/%s/loop/backing_file", de->d_name);
        g = fopen(q, "re");
        if (!g)
            continue;                   /* not attached */
        if (!fgets(ob, sizeof(ob), g)) {
            fclose(g);
            continue;
        }
        fclose(g);
        l = strlen(ob);
        while (l && (ob[l - 1] == '\n' || ob[l - 1] == ' '))
            ob[--l] = 0;
        if (stat(ob, &ost) == 0 && ost.st_dev == bst.st_dev && ost.st_ino == bst.st_ino) {
            fprintf(stderr, "mkfs.mxfs: %s: refused: /dev/%s maps the same backing file (%s), "
                    "and the exclusive open does not cover it: a mount there would be "
                    "formatted under; detach it first.  Nothing has been written\n", device,
                    de->d_name, bf);
            closedir(d);
            return -1;
        }
    }
    if (d)
        closedir(d);
    return 0;
}

/* step 1b's writes, durable and executed at most once: WRITE(16) passthrough on a SCSI LUN
 * (dm-multipath never requeues it, so a late copy cannot land after the commit or the
 * release: third review, F9 -- the class of D-OFFLINE-TOOL-WRITE-ON-MULTIPATH-OVERTAKEN-BY-A-
 * LATE-REQUEUED-WRITE), else the ordinary write and a flush.  0 written; -1 failed */
static int mkfs_write_once(int fd, uint64_t off, const void *buf, uint32_t len)
{
    int rc = mxfs_off_plat_write(fd, off, buf, len, dev_lbs);

    if (rc == -2)
        rc = write_sectors(fd, off, buf, len) == 0 && fsync(fd) == 0 ? 0 : -1;
    return rc == 0 ? 0 : -1;
}

/* does any heartbeat slot at this disklock offset read ACTIVE (or not read at all)?  Then
 * the window is waited, which refuses a beating one or an unreadable one */
static bool mkfs_hb_any_active(int dfd, uint64_t dl)
{
    for (int slot = 0; slot < MXFS_OFF_HB_SLOTS; slot++) {
        uint8_t sec[512];
        const struct mxfs_off_hb_hdr *hh = (const void *)sec;

        if (mxfs_off_read_sector_direct(dfd, mxfs_off_hb_offset(dl, slot, dev_lbs), sec) < 0)
            return true;
        if (hh->magic == MXFS_OFF_HB_MAGIC && hh->flags == MXFS_OFF_HB_FLAG_ACTIVE)
            return true;
    }
    return false;
}

static int mkfs_run_exclusion(int fd, const char *device, uint64_t device_size,
                              uint64_t new_dl_off)
{
    uint8_t env[4096] __attribute__((aligned(4096)));
    uint8_t sb[4096] __attribute__((aligned(4096)));
    const struct mxfs_ondisk_super *e = (const void *)env;
    bool magic = false, usable = false, own_mark = false;
    uint32_t lbs = 0;
    int dfd, rc;

    /* A device that answers no SCSI PR and is not a DRBD replica: since 0.73.1 the module
     * admits a clustered mount only where PR answers (v5_fence_capability_admit, both
     * transports); without it only a single_node_exclusive mount, whose exclusion is the
     * topology (no second initiator reaches the device) -- and a mount on this host already
     * failed the O_EXCL open.  So no other writer can exist and there is nothing to mark
     * (no COMPARE AND WRITE either).  A harness's own loop device (MXFS_OFF_TEST_LOOP, as the
     * offline tools honour it) is proven and claimed as a LUN is, for the offline checks. */
    {
        struct stat st;
        uint64_t keys[MXFS_OFF_PR_MAX_KEYS];
        int unsupported = 0;
        bool testloop = fstat(fd, &st) == 0 && major(st.st_rdev) == 7 &&
                        getenv("MXFS_OFF_TEST_LOOP");

        if (!testloop && mxfs_off_drbd_minor(fd) < 0) {
            int n = mxfs_off_pr_read_keys(fd, keys, MXFS_OFF_PR_MAX_KEYS, &unsupported);

            if (unsupported) {
                /* only a device the module cannot fence through either: not SCSI-backed
                 * (a SCSI disk refusing passthrough is a partition or a map, whose LUN
                 * may well carry keys) and not NVMe (the module reads keys through the
                 * block layer's pr_ops, which an NVMe namespace has while it answers no
                 * SG_IO): code review of the exclusion, F5 */
                char dir[64], link[512];
                ssize_t ll;
                bool scsi, nvme;

                snprintf(dir, sizeof(dir), "/sys/dev/block/%u:%u", major(st.st_rdev),
                         minor(st.st_rdev));
                scsi = mxfs_off_sysfs_scsi_backed(dir, 0);
                ll = readlink(dir, link, sizeof(link) - 1);
                link[ll > 0 ? ll : 0] = 0;
                nvme = strstr(link, "nvme") != NULL;
                if (scsi || nvme) {
                    fprintf(stderr, "mkfs.mxfs: %s: refused: %s, so no registered initiator "
                            "can be ruled out; run it on the whole LUN (as root).  Nothing has "
                            "been written\n", device, scsi ?
                            "a SCSI disk sits under this device but it answers no SCSI "
                            "passthrough (a partition or a map)" :
                            "this NVMe device's persistent reservations cannot be read here");
                    return -1;
                }
                /* the exclusive open covers this device node only: a loop whose backing file
                 * another loop device maps, or that lives on a filesystem other hosts reach,
                 * can be mounted through the other path (third review, F3) */
                if (major(st.st_rdev) == 7 && mkfs_loop_shared(&st, device) != 0)
                    return -1;
                pr_info("Run exclusion: %s answers no persistent reservation and is not a "
                        "DRBD replica: no node can mount it but on this host (which the "
                        "exclusive open rules out)\n", device);
                /* no proof and no mark, but the old envelope still goes first (step 1b): a
                 * format stopped part-way leaves nothing a mount can follow (third review, F3) */
                mkfs_excl_ran = true;
                return 0;
            }
            if (n < 0) {
                fprintf(stderr, "mkfs.mxfs: %s: refused: PERSISTENT RESERVE IN (READ KEYS) "
                        "failed, so a registered writer cannot be ruled out; nothing has "
                        "been written\n", device);
                return -1;
            }
        }
    }
    dfd = open(device, O_RDONLY | O_DIRECT);
    if (dfd < 0) {
        pr_err("mkfs.mxfs: %s: cannot open it O_DIRECT for the run exclusion's reads: %s\n",
               device, strerror(errno));
        return -1;
    }
    mxfs_off_is_blkdev = true;          /* main() refuses anything else */
    /* SCSI passthrough must address this device before anything is read through it, so the
     * case is decided from reads of the platter (READ(16) with FUA on a SCSI LUN, as the
     * claim's looks read), not from a plain read another initiator's write may not have
     * reached (code review of the exclusion, F4 / second pass B6) */
    mxfs_off_lbs = dev_lbs;
    if (mxfs_off_sg_probe(dfd, "mkfs.mxfs", device) < 0) {
        close(dfd);
        return -1;
    }
    /* a read that fails is a refusal, never "no volume": the case decided from it would skip
     * the proof a volume needs (code review of the exclusion, F4) */
    if (mxfs_off_plat_read(dfd, 0, env, sizeof(env), dev_lbs) != 0) {
        fprintf(stderr, "mkfs.mxfs: %s: refused: the device's first block could not be read, "
                "so what it holds cannot be told; nothing has been written\n", device);
        close(dfd);
        return -1;
    }
    if (e->magic == MXFS_FORMAT_MAGIC) {
        magic = true;
        lbs = mxfs_super_lbs(e);
        /* (a) only for a volume a module can mount here: the device's own logical block size
         * (the module refuses a mismatch, so a node cannot hold such a volume; the claim could
         * not even read it at the envelope's block size).  Anything else is (b): its window,
         * keys and mark cover it (third review of the exclusion, F1) */
        if ((lbs == 512 || lbs == 4096) && lbs == dev_lbs &&
            e->xfs_data_offset &&
            e->xfs_data_offset % lbs == 0 && e->xfs_data_offset % dev_lbs == 0 &&
            e->xfs_data_offset + sizeof(sb) <= device_size &&
            e->disklock_offset && e->disklock_offset < e->xfs_data_offset) {
            if (mxfs_off_plat_read(dfd, e->xfs_data_offset, sb, sizeof(sb), dev_lbs) != 0) {
                fprintf(stderr, "mkfs.mxfs: %s: refused: the primary superblock at byte %llu "
                        "could not be read; nothing has been written\n", device,
                        (unsigned long long)e->xfs_data_offset);
                close(dfd);
                return -1;
            }
            if ((((uint32_t)sb[0] << 24) | ((uint32_t)sb[1] << 16) |
                 ((uint32_t)sb[2] << 8) | sb[3]) == MXFS_SB_MAGIC &&
                (((uint32_t)sb[102] << 8) | sb[103]) == lbs) {
                usable = true;
                own_mark = sb[MXFS_OFF_SB_INPROGRESS] &&
                           mxfs_off_mark_owner(sb, NULL) == MXFS_OFF_TOOL_MKFS;
            }
        }
    }
    if (!usable) {
        /* (b): the heartbeat table is looked at where a readable envelope puts it, else
         * where this format will (F12) */
        uint64_t dl = magic && e->disklock_offset && e->disklock_offset < device_size ?
                      e->disklock_offset : new_dl_off;

        uint8_t snap[4096] __attribute__((aligned(4096)));
        struct mxfs_off_owner prev;
        bool tk = false;

        pr_info("Run exclusion: %s; checking what the device answers\n",
                magic ? "an MXFS signature whose envelope or superblock cannot be used"
                      : "no MXFS volume on the device");
        if (mxfs_off_plat_read(dfd, mkfs_new_sb_off, snap, dev_lbs, dev_lbs) < 0) {
            fprintf(stderr, "mkfs.mxfs: %s: refused: the sector this format's primary "
                    "superblock goes to (byte %llu) could not be read; nothing has been "
                    "written\n", device, (unsigned long long)mkfs_new_sb_off);
            close(dfd);
            return -1;
        }
        /* a stopped mkfs_mxfs run that had invalidated the old envelope: its mark at this
         * format's primary superblock sector is all that is left of it (B3) */
        if (mkfs_sector_mkfs_marked(snap, &prev)) {
            const char *pc = getenv("MXFS_OFF_TAKEOVER_PROOF");
            bool proof_off = pc && !strcmp(pc, "0");

            if (!proof_off && mxfs_off_owner_alive_here(&prev)) {
                fprintf(stderr, "mkfs.mxfs: %s: the primary superblock is marked by a "
                        "mkfs_mxfs run that is RUNNING on this host (pid %u): it is never "
                        "taken over.  Nothing has been written.\n", device, prev.pid);
                close(dfd);
                return -1;
            }
            /* -R states a host down for good: never one that is running this command (the
             * mark a run of this machine left in this boot, in a PID namespace this one
             * cannot test) */
            if (!proof_off && !mxfs_off_owner_dead_here(&prev) &&
                mxfs_off_owner_this_boot(&prev)) {
                fprintf(stderr, "mkfs.mxfs: %s: the primary superblock is marked by a "
                        "mkfs_mxfs run (pid %u) of THIS machine in THIS boot, whose process "
                        "cannot be tested from here (another PID namespace, a container's): "
                        "it cannot be shown stopped and may be alive, and -R cannot state a "
                        "running host down for good.  Nothing has been written.  Run "
                        "mkfs_mxfs -f from that namespace once none runs there.\n", device,
                        prev.pid);
                close(dfd);
                return -1;
            }
            if (!proof_off && !mxfs_off_owner_dead_here(&prev) &&
                !mxfs_off_owner_down_stated(&prev)) {
                fprintf(stderr, "mkfs.mxfs: %s: the primary superblock is marked by a "
                        "mkfs_mxfs run (pid %u on host %.40s) that cannot be shown stopped "
                        "from here%s: it may still be running.  Nothing has been written.  Run "
                        "mkfs_mxfs -f on that host once none runs there, or, if that host "
                        "is down for good, state it with -R %.40s.\n", device, prev.pid,
                        prev.host, mxfs_off_owner_why(&prev), prev.host);
                close(dfd);
                return -1;
            }
            printf("  a stopped mkfs_mxfs run's mark (pid %u on host %.40s): taking it "
                   "over\n", prev.pid, prev.host);
            tk = true;
            mkfs_tk_key = mxfs_off_owner_key(&prev);
        }
        mxfs_off_tolerate_run_keys = tk;
        /* THE DRBD RUN FENCE (tools/mxfs_offline.h) holds here as in (a): a stopped run's
         * fence is lifted before the look (a takeover's, or one that left no mark), and this
         * run's is taken after the look and before the stub -- a first format, a format over
         * an unusable envelope and the takeover of a format past step 1b ran on the looks
         * alone (review F3, F4) */
        rc = mxfs_off_drbd_fence_inherit(fd, "mkfs.mxfs", device, tk) != 0 ? -1 : 0;
        /* (c) waits no window unless a slot there reads ACTIVE: mounted nodes keep the
         * envelope in memory, so byte 0 damaged under them (a stray wipefs, pvcreate) must not
         * read as a first format while they beat (third review, F10) */
        if (rc == 0) {
            rc = mkfs_device_proof(fd, dfd, device, dl, magic || mkfs_hb_any_active(dfd, dl));
            /* a takeover's look refused: the stopped run's stub stands, so its fence is made
             * again, as this run's, for the next takeover to lift once this run is over --
             * a peer that connected for the look must not resync and be promoted onto the
             * half-done format (review F13), as mxfs_off_claim_take does for a claim */
            if (rc != 0 && tk && mxfs_off_drbd_fence_wanted(fd) &&
                mxfs_off_drbd_block_wanted()) {
                printf("  DRBD: the stopped run's mark stands; making its fence again\n");
                fflush(stdout);
                if (mxfs_off_drbd_fence_take(fd, "mkfs.mxfs", device, true) != 0)
                    fprintf(stderr, "mkfs.mxfs: %s: the stopped run's DRBD fence could NOT be "
                            "made again in full (above): until a takeover finishes, keep the "
                            "peer Secondary\n", device);
            }
        }
        /* a takeover's fence keeps whatever down it reaches: the stopped run's stub stands
         * either way (review F13) */
        if (rc == 0 && mxfs_off_drbd_fence_take(fd, "mkfs.mxfs", device, tk) != 0)
            rc = -1;
        if (rc == 0) {
            rc = mkfs_mark_new_sb(fd, dfd, device, snap, tk);
            /* refused: the fence goes where no mark of a run stands (a fresh run's stub not
             * written, or cleared again); it stays with a mark that may (a takeover's, the
             * stopped run's; a stub whose write has an unknown outcome or could not be
             * cleared), for the takeover that lifts both */
            if (rc != 0 && !tk && !mkfs_marked && !mkfs_stub_unknown)
                (void)mxfs_off_drbd_fence_drop(fd, "mkfs.mxfs", device);
        }
        mxfs_off_tolerate_run_keys = false;
        close(dfd);
        if (rc == 0)
            mkfs_excl_ran = true;
        return rc;
    }
    pr_info("Run exclusion: an MXFS volume; proving no node and no offline run holds it\n");
    /* a stopped mkfs_mxfs run's own key is the one its takeover preempts below */
    mxfs_off_tolerate_run_keys = own_mark;
    rc = mxfs_off_prove_no_writer(fd, dfd, e->disklock_offset, lbs);
    mxfs_off_tolerate_run_keys = false;
    close(dfd);
    if (rc != 0) {
        uint64_t keys[MXFS_OFF_PR_MAX_KEYS];
        int unsupported = 0;

        int n;

        fprintf(stderr, "mkfs.mxfs: %s: refused (above); nothing has been written\n", device);
        /* every registered key is named, whatever refused first (the proof stops at a beating
         * slot before it reads the keys): this host's own registration among them is what the
         * operator has to let go */
        n = mxfs_off_pr_read_keys(fd, keys, MXFS_OFF_PR_MAX_KEYS, &unsupported);
        if (n > 0) {
            fprintf(stderr, "mkfs.mxfs: %s: %d PR key(s) are registered on this LUN:\n", device, n);
            for (int i = 0; i < n; i++)
                fprintf(stderr, "          0x%016llx%s\n", (unsigned long long)keys[i],
                        mxfs_off_run_key(keys[i]) ? "  (an offline run's key)" : "");
            mkfs_key_remedy(device);
        }
        return -1;
    }
    /* mkfs replaces whatever format the volume has */
    mxfs_off_format_any = true;
    if (mxfs_off_claim_snapshot(&mkfs_claim, fd, "mkfs.mxfs", MXFS_OFF_TOOL_MKFS, device,
                                true) != 0)
        return -1;
    if (read_random_bytes(&mkfs_claim.token, sizeof(mkfs_claim.token)) < 0)
        return -1;
    if (mxfs_off_claim_take(&mkfs_claim) != 0)
        return -1;
    memcpy(&mkfs_owner, mkfs_claim.mark + MXFS_OFF_OWNER_OFF, sizeof(mkfs_owner));
    mkfs_marked = true;
    mkfs_excl_ran = true;
    return 0;
}

/* the format durable: the run's key goes first, then the new primary superblock's
 * mark, by COMPARE AND WRITE from the image this run wrote (a key that cannot be let
 * go keeps the mark, so no key stands without one) */
static int mkfs_release_mark(int fd, const char *device, uint64_t sb_off)
{
    uint8_t clr[4096] __attribute__((aligned(4096)));
    int rc;

    if (!mkfs_marked)
        return 0;
    if (!mkfs_sb_ss) {
        pr_err("mkfs.mxfs: %s: the format wrote no marked primary superblock; it stays "
               "marked\n", device);
        return -1;
    }
    mxfs_off_test_hold("mkfs.mxfs", "prerelease");
    /* the reservation asked once more after the format's last write, as the shared
     * claim's release does (mxfs_off_claim_release,
     * D-OFFLINE-RUN-RESERVATION-DROPPED-BY-THE-TARGET-UNTIL-THE-NEXT-CHECK): a
     * reservation the target dropped or a PR CLEAR removed during the format let an
     * unregistered writer write beside it, so the volume stays marked and the format is
     * run again.  MXFS_OFF_RELEASE_RESV_CHECK=0 is the control. */
    {
        const char *rs = getenv("MXFS_OFF_RELEASE_RESV_CHECK");

        if (!(rs && !strcmp(rs, "0")) &&
            mxfs_off_resv_check(fd, "mkfs.mxfs", device) != 0) {
            pr_err("mkfs.mxfs: %s: this format's reservation did not last to its end, so "
                   "another writer may have written beside it: the volume stays marked in "
                   "progress; when no node runs a format, run mkfs_mxfs -f again on this "
                   "host\n", device);
            return -1;
        }
    }
    /* the DRBD run fence must have lasted to the format's end too (mxfs_offline.h, THE
     * DRBD RUN FENCE): one undone let the peer write beside the format.  (b)/(c) take
     * it as (a) does (review F3), so this holds for every case */
    if (mxfs_off_drbd_fence_check_full(fd, "mkfs.mxfs", device) != 0) {
        pr_err("mkfs.mxfs: %s: the volume stays marked in progress; run mkfs_mxfs -f again "
               "on this host\n", device);
        return -1;
    }
    if (mxfs_off_resv_drop(fd, "mkfs.mxfs", device) != 0)
        return -1;
    memcpy(clr, mkfs_sb_marked, mkfs_sb_ss);
    clr[MXFS_OFF_SB_INPROGRESS] = 0;
    memset(clr + MXFS_OFF_OWNER_OFF, 0, sizeof(struct mxfs_off_owner));
    xfs_set_crc(clr, mkfs_sb_ss, MXFS_OFF_SB_CRC_OFF);
    rc = mxfs_off_plat_caw(fd, sb_off, mkfs_sb_marked, clr, mkfs_sb_ss);
    /* no COMPARE AND WRITE here (DRBD, a test loop, a target without it -- (b)/(c) mark on
     * one, the reservation keeping a second run out): the sector read again must still be
     * this run's marked image */
    if (rc == -2 || rc == -3) {
        uint8_t cur[4096] __attribute__((aligned(4096)));

        /* a SCSI LUN with no COMPARE AND WRITE clears it by passthrough WRITE(16) with
         * FUA, never requeued (mkfs_sg_on, above write_sectors) */
        rc = mxfs_off_read_direct(fd, sb_off, cur, mkfs_sb_ss) == 0 &&
             !memcmp(cur, mkfs_sb_marked, mkfs_sb_ss) &&
             (mkfs_sg_on() ?
              mxfs_off_plat_write(fd, sb_off, clr, mkfs_sb_ss, mkfs_sb_ss) == 0 :
              pwrite(fd, clr, mkfs_sb_ss, (off_t)sb_off) == (ssize_t)mkfs_sb_ss &&
              fsync(fd) == 0) ? 0 : -1;
    }
    if (rc != 0) {
        pr_err("mkfs.mxfs: %s: clearing the format's mark failed (rc %d): the volume stays "
               "marked in progress; run mkfs_mxfs -f again\n", device, rc);
        return -1;
    }
    mkfs_marked = false;
    /* the mark cleared: the DRBD link back, the format resyncing to the peer */
    return mxfs_off_drbd_fence_drop(fd, "mkfs.mxfs", device) == 0 ? 0 : -1;
}

/* a format that stopped after taking its claim leaves the volume marked (no mount can
 * start on a half-written volume): say how to finish */
static void mkfs_exit_note(void)
{
    if (mkfs_marked && !mkfs_done)
        fprintf(stderr, "mkfs.mxfs: the format stopped after marking the volume in "
                "progress; no node can mount it.  Run mkfs_mxfs -f again on this host, with "
                "the same options on the same-sized device, to finish (its mark is taken over "
                "once this run is gone; "
                "%s).\n", mkfs_stub_done ?
                "the old envelope may already be gone, and the mark is found where this "
                "format puts its primary superblock" : "the old envelope still names it");
}

static void usage(const char *prog)
{
    fprintf(stderr,
            "Usage: %s [-f] [-R host] [-c name] [-D] [-L zero|claim] [-n count] [-d size] [-t entries] [-H version] [-v] [-V] [-Z] DEVICE\n"
            "\n"
            "Format a block device for MXFS (Multinode XFS).\n"
            "\n"
            "  -f          Format even if DEVICE already holds a filesystem or\n"
            "              partition table (without -f that is refused).  Over an\n"
            "              MXFS volume the format first proves no node has it mounted\n"
            "              and no offline tool runs on it, and marks it in progress\n"
            "  -R HOST     A stopped format's mark names HOST, which is down for\n"
            "              good: take that mark over (a format stopped on this host\n"
            "              is taken over without it once its process is gone)\n"
            "  -c NAME     Record the cluster this filesystem belongs to\n"
            "              (1-63 of A-Z a-z 0-9 . _ -); every mount must then\n"
            "              pass -o cluster=NAME.  Change it later with mxfs_admin\n"
            "  -D          EXPERIMENTAL: allow directory sharding on this\n"
            "              filesystem (also needs the mxfs module parameter\n"
            "              dirshard_mkdir_enable=1); off by default\n"
            "  -L MODE     Who zeroes the XFS log slices: claim (default) = each\n"
            "              slice's first claimant, which zeroes and proves it\n"
            "              before anything reads it; zero = this tool, over the\n"
            "              whole log area (every slice is recorded INIT_REQUIRED\n"
            "              either way)\n"
            "  -n COUNT    Per-node XFS log slices = max cluster nodes for\n"
            "              this FS (1-32; default: auto-sized from device)\n"
            "  -d SIZE     Cap the XFS data area at SIZE bytes (K/M/G/T suffix;\n"
            "              default: the whole device).  Like mkfs.xfs -d size=;\n"
            "              used to reproduce a smaller-device geometry (agcount)\n"
            "              on a larger LUN.\n"
            "  -H VERSION  TEST ONLY: write authority-ledger routing VERSION\n"
            "              (1 or 2; default 2), to measure one module on both\n"
            "  -C          Write the clean-table certificate into every heartbeat\n"
            "              record (after reading the zeroed lock table back whole),\n"
            "              so a node's first mount of a slot need not read the\n"
            "              whole lock table; marks the volume MXFS_FORMAT_F_HBCERT,\n"
            "              which a module that does not know it refuses\n"
            "  -v          Verbose output\n"
            "  -V          Print version and exit\n"
            "  -Z          TEST ONLY: do not zero the XFS log region (keeps a\n"
            "              previous incarnation's slice contents for recovery\n"
            "              measurements; never for a real format)\n"
            "\n"
            "Creates: [super 4KB] [journal 64MB] [disklock 32MB] [XFS data to end]\n",
            prog);
}

/* TEST ONLY: a stop point along the format's write order, held through
 * MXFS_OFF_TEST_HOLD=<stage>:<seconds> like the claim's (tools/mxfs_offline.h): a
 * check that kills the run there sees what a format stopped at that stage leaves.
 * What the run printed is flushed first.  The stages, in order: wiped (step 1b: the
 * old envelope invalidated, no region touched), journal (step 2 done), disklock
 * (step 3), regions (steps 3a-3b: manifests, ledgers, bootstrap, lifecycle zeroed),
 * xfs (step 4), slife (step 4a: the lifecycle records), precommit (everything flushed,
 * the new envelope not yet written), committed (the new envelope durable, the mark
 * not yet released).  Unset: nothing. */
static void mkfs_stage_hold(const char *stage)
{
    fflush(stdout);
    mxfs_off_test_hold("mkfs.mxfs", stage);
}

/* ─── Main ─── */

int main(int argc, char *argv[])
{
    const char *device = NULL;
    bool force = false;
    int opt, fd;
    uint64_t device_size;
    uint64_t disklock_offset, journal_offset, xfs_data_offset;
    uint64_t journal_size, disklock_size, xfs_data_size;
    uint64_t rman_offset, rman_size;    /* recovery manifests */
    uint64_t tauth_offset, tauth_size;  /* TCP authority ledger */
    uint64_t prkey_offset, prkey_size;  /* PR registrant ledger */
    uint64_t bootstrap_offset, bootstrap_size;  /* bootstrap record */
    uint64_t slife_offset, slife_size;  /* 0.88.0 slice lifecycle records */
    uint32_t max_nodes = MXFS_MAX_NODES;
    uint32_t log_node_count = 0;    /* 0 = auto-size from the device;
                                     * D-LOG-SLICE-SHARED-MULTIWRITER: the
                                     * old fixed default of 4 silently gave
                                     * a 32-node cluster 8 writers per log
                                     * slice */
    uint8_t uuid[16];
    char hbuf[64], hbuf2[64];
    struct stat st;
    uint64_t data_cap = 0;              /* -d: XFS data-area cap, 0 = whole device */
    uint32_t tauth_npages = 0;          /* -t: authority-ledger records, 0 = derive */
    uint64_t tauth_seed = 0;            /* per-format routing-hash seed */

    while ((opt = getopt(argc, argv, "fc:CDL:n:d:t:H:R:vVZ")) != -1) {
        switch (opt) {
        case 'f':
            force = true;
            break;
        case 'R':
            /* the operator's statement that the host of a stopped format's mark is
             * down for good: its mark may be taken over (tools/mxfs_offline.h) */
            mxfs_off_owner_down = optarg;
            break;
        case 'C':
            format_hb_cert = true;
            break;
        case 'L':
            if (strcmp(optarg, "zero") == 0) {
                log_zero_by_claim = false;
            } else if (strcmp(optarg, "claim") == 0) {
                log_zero_by_claim = true;
            } else {
                pr_err("mkfs.mxfs: -L MODE must be zero or claim\n");
                return 1;
            }
            break;
        case 'H':
            if (strcmp(optarg, "1") == 0) {
                format_tauth_hash_version = MXFS_TAUTH_HASH_V1;
            } else if (strcmp(optarg, "2") == 0) {
                format_tauth_hash_version = MXFS_TAUTH_HASH_V2;
            } else {
                pr_err("mkfs.mxfs: -H VERSION must be 1 or 2\n");
                return 1;
            }
            break;
        case 'c':
            if (!mxfs_cluster_name_valid(optarg)) {
                pr_err("mkfs.mxfs: -c: a cluster name is 1-%d characters "
                       "of A-Z a-z 0-9 . _ -\n", MXFS_CLUSTER_NAME_LEN - 1);
                return 1;
            }
            format_cluster_name = optarg;
            break;
        case 'D':
            format_dirshard = true;
            break;
        case 'Z':
            skip_log_zero = true;
            break;
        case 't': {
            /* (D-0348 step 2): authority-ledger capacity in
             * RECORDS (rounded up to whole 31-record pages). */
            char *end = NULL;
            unsigned long long v = strtoull(optarg, &end, 10);
            unsigned long long np;

            if (end == optarg || *end != '\0' || v == 0) {
                pr_err("mkfs.mxfs: -t ENTRIES must be a positive record count\n");
                return 1;
            }
            np = (v + MXFS_TAUTH_ENTRIES_PER_PAGE - 1) / MXFS_TAUTH_ENTRIES_PER_PAGE;
            if (np < MXFS_TAUTH_NPAGES_MIN || np > MXFS_TAUTH_NPAGES_MAX) {
                pr_err("mkfs.mxfs: -t %llu: the ledger holds %llu-%llu records\n",
                       v,
                       (unsigned long long)MXFS_TAUTH_NPAGES_MIN * MXFS_TAUTH_ENTRIES_PER_PAGE,
                       (unsigned long long)MXFS_TAUTH_NPAGES_MAX * MXFS_TAUTH_ENTRIES_PER_PAGE);
                return 1;
            }
            tauth_npages = (uint32_t)np;
            break;
        }
        case 'd': {
            /* data-area cap (geometry reproduction).  Accepts a
             * plain byte count or K/M/G/T suffix. */
            char *end = NULL;
            unsigned long long v = strtoull(optarg, &end, 10);

            if (end == optarg || v == 0) {
                pr_err("mkfs.mxfs: -d SIZE must be a positive number "
                       "(optional K/M/G/T suffix)\n");
                return 1;
            }
            switch (*end) {
            case 'k': case 'K': v <<= 10; end++; break;
            case 'm': case 'M': v <<= 20; end++; break;
            case 'g': case 'G': v <<= 30; end++; break;
            case 't': case 'T': v <<= 40; end++; break;
            default: break;
            }
            if (*end != '\0') {
                pr_err("mkfs.mxfs: -d: bad size suffix '%s'\n", end);
                return 1;
            }
            data_cap = (uint64_t)v;
            break;
        }
        case 'n':
            log_node_count = (uint32_t)atoi(optarg);
            if (log_node_count < 1 || log_node_count > 32) {
                pr_err("mkfs.mxfs: -n must be 1-32 (XFS caps the internal "
                       "log at 2GiB-10MiB, so at most 32 ~64MB per-node "
                       "slices fit; the slice count is the cluster's hard "
                       "node limit for this filesystem)\n");
                return 1;
            }
            break;
        case 'v':
            verbose = true;
            break;
        case 'V':
            printf("mkfs.mxfs version %s\n", MKFS_MXFS_VERSION);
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

    {
        const char *e = getenv("SOURCE_DATE_EPOCH");

        if (e && *e) {
            char *end = NULL;
            unsigned long long v;

            errno = 0;
            v = strtoull(e, &end, 10);
            if (errno || end == e || *end != '\0' || v > INT32_MAX) {
                pr_err("mkfs.mxfs: SOURCE_DATE_EPOCH='%s' is not a time in seconds\n", e);
                return 1;
            }
            format_epoch = (time_t)v;
            format_epoch_set = true;
        }
    }

    device = argv[optind];
    mkfs_fence_device = device;

    /* Validate device exists and is a block device */
    if (stat(device, &st) < 0) {
        pr_err("mkfs.mxfs: %s: %s\n", device, strerror(errno));
        return 1;
    }
    if (!S_ISBLK(st.st_mode)) {
        pr_err("mkfs.mxfs: %s: not a block device\n", device);
        return 1;
    }

    /* Get device size */
    fd = open(device, O_RDWR | O_EXCL);
    if (fd < 0) {
        if (errno == EBUSY)
            pr_err("mkfs.mxfs: %s: device is busy (mounted?)\n", device);
        else
            pr_err("mkfs.mxfs: %s: %s\n", device, strerror(errno));
        return 1;
    }

    if (ioctl(fd, BLKGETSIZE64, &device_size) < 0) {
        pr_err("mkfs.mxfs: %s: cannot get device size: %s\n",
               device, strerror(errno));
        close(fd);
        return 1;
    }

    /*
     * The device's logical block size decides the layout (docs/4kn-support.md):
     * a volume is formatted for 512-byte blocks (512e devices included) or for
     * 4096-byte ones.  Any other device is refused before anything is written:
     * on one the first write would fail (pwrite ... Invalid argument) and name
     * no cause.
     */
    {
        int lbs = 0;

        if (ioctl(fd, BLKSSZGET, &lbs) < 0) {
            pr_err("mkfs.mxfs: %s: cannot get the logical block size: %s\n",
                   device, strerror(errno));
            close(fd);
            return 1;
        }
        if (lbs != 512 && lbs != 4096) {
            pr_err("mkfs.mxfs: %s has %d-byte logical blocks; this version formats "
                   "devices with 512- or 4096-byte logical blocks only (512e devices "
                   "included)\n", device, lbs);
            close(fd);
            return 1;
        }
        dev_lbs = lbs;
    }

    close(fd);

    if (device_size < MXFS_MIN_DEVICE_SIZE) {
        pr_err("mkfs.mxfs: %s: device too small (%s, minimum %s)\n",
               device,
               human_size(device_size, hbuf, sizeof(hbuf)),
               human_size(MXFS_MIN_DEVICE_SIZE, hbuf2, sizeof(hbuf2)));
        return 1;
    }

    /* ─── Refuse to overwrite something, before printing anything else ─── */

    if (!force) {
        char sigbuf[160];
        const char *found = existing_signature(device, sigbuf, sizeof(sigbuf));

        if (found) {
            fprintf(stderr, "mkfs.mxfs: %s appears to contain %s.\n"
                    "Use the -f option to force overwrite.\n", device, found);
            return 1;
        }
    }
    /* a forced format's wipe of foreign signatures is a write: it comes after the run
     * exclusion (step 1) */

    /* ─── Calculate offsets ─── */

    /* Journal: super sector + max_nodes slots */
    journal_size = MXFS_JOURNAL_SECTOR_SIZE +
                   (uint64_t)max_nodes * MXFS_JOURNAL_SLOT_SIZE_SECTORS *
                   MXFS_JOURNAL_SECTOR_SIZE;

    disklock_size = MXFS_DISKLOCK_REGION_SIZE;
    /* docs/4kn-support.md: the record regions (journal, disklock, PR
     * registrants, bootstrap, slice lifecycle) put each 512-byte unit in a
     * logical block of its own, so each spans units x lbs / 512 bytes, which is
     * what the envelope records (the identity at 512). */
    journal_size = mxfs_rec_span(journal_size, dev_lbs);
    disklock_size = mxfs_rec_span(disklock_size, dev_lbs);

    /* New layout: [MXFS super 4KB] [journal] [disklock] [rman] [XFS data to end]
     * the recovery manifest region — one 2 MiB + 64 KiB slot per
     * heartbeat slot (docs/recovery-manifest.md). */
    rman_size = MXFS_RMAN_REGION_BYTES;
    /* the TCP authority ledger region follows the manifests
     * (docs/tcp-authority-ledger.md): 2 header + 2 x npages page copies.
     * (D-0348 step 2): npages is sized from the device (or -t). */
    if (!tauth_npages)
        tauth_npages = tauth_npages_for_device(device_size);
    tauth_size = MXFS_TAUTH_REGION_BYTES_FOR(tauth_npages);
    if (read_random_bytes(&tauth_seed, sizeof(tauth_seed)) < 0 || tauth_seed == 0) {
        pr_err("mkfs.mxfs: cannot draw the authority-ledger hash seed\n");
        return 1;
    }
    journal_offset = MXFS_SUPER_SIZE;
    /* at 512 the 4 KiB alignment gap after the journal holds the transport
     * self-test scratch sector (step 3b); a larger block's journal span is a
     * whole number of blocks and leaves no gap, so it gets a block of its own */
    disklock_offset = ALIGN_UP_4K(journal_offset + journal_size) +
                      (dev_lbs > MXFS_REC_UNIT ? dev_lbs : 0);
    rman_offset = ALIGN_UP_4K(disklock_offset + disklock_size);
    tauth_offset = ALIGN_UP_4K(rman_offset + rman_size);
    /* the PR registrant ledger (docs/whole-cluster-restart.md
     * item 2): 256 x 512 B CAW-written entries, zero-filled (FREE). */
    prkey_size = mxfs_rec_span(MXFS_PRLEDGER_BYTES, dev_lbs);
    prkey_offset = ALIGN_UP_4K(tauth_offset + tauth_size);
    /* the whole-cluster bootstrap record (§5): one CAW sector in a
     * 4 KiB region, written IDLE (an all-zero sector is UNFORMATTED and the
     * kernel fails closed on it). */
    bootstrap_size = mxfs_rec_span(MXFS_BOOTSTRAP_BYTES, dev_lbs);
    bootstrap_offset = ALIGN_UP_4K(prkey_offset + prkey_size);
    /* 0.88.0: the slice lifecycle records (D-SLICE-CLAIM-TIME-INIT-UNTRUSTED-
     * ZERO-531): one 512 B record per log slice, written INIT_REQUIRED once
     * the native format has settled the slice count (step 4a).  The region
     * is sized for every heartbeat slot so its offset is known here. */
    slife_size = mxfs_rec_span(MXFS_SLIFE_BYTES, dev_lbs);
    slife_offset = ALIGN_UP_4K(bootstrap_offset + bootstrap_size);
    xfs_data_offset = ALIGN_UP_4K(slife_offset + slife_size);
    xfs_data_size = device_size - xfs_data_offset;
    if (data_cap) {
        if (data_cap > xfs_data_size) {
            pr_err("mkfs.mxfs: -d %s exceeds the device's XFS data area (%s)\n",
                   human_size(data_cap, hbuf, sizeof(hbuf)),
                   human_size(xfs_data_size, hbuf2, sizeof(hbuf2)));
            return 1;
        }
        pr_info("  -d: capping XFS data area at %s (device has %s)\n",
                human_size(data_cap, hbuf, sizeof(hbuf)),
                human_size(xfs_data_size, hbuf2, sizeof(hbuf2)));
        xfs_data_size = data_cap;
    }

    if (xfs_data_size < 16 * 1024 * 1024) {
        pr_err("mkfs.mxfs: %s: device too small for XFS data "
               "(only %s available)\n",
               device, human_size(xfs_data_size, hbuf, sizeof(hbuf)));
        return 1;
    }

    /* ─── Print layout ─── */

    pr_info("\nmkfs.mxfs %s\n\n", MKFS_MXFS_VERSION);
    pr_info("  Device:     %s (%s)\n",
            device, human_size(device_size, hbuf, sizeof(hbuf)));
    if (dev_lbs > MXFS_REC_UNIT)
        pr_info("  Logical blocks: %u bytes (each 512-byte record unit in a block "
                "of its own, XFS sectors of %u)\n", dev_lbs, dev_lbs);
    pr_info("  MXFS super: 0 - %llu (4 KB)\n",
            (unsigned long long)(MXFS_SUPER_SIZE - 1));
    pr_info("  Journal:    %llu - %llu (%s, %u slots)\n",
            (unsigned long long)journal_offset,
            (unsigned long long)(disklock_offset - 1),
            human_size(journal_size, hbuf, sizeof(hbuf)),
            max_nodes);
    pr_info("  Disklock:   %llu - %llu (%s)\n",
            (unsigned long long)disklock_offset,
            (unsigned long long)(rman_offset - 1),
            human_size(disklock_size, hbuf, sizeof(hbuf)));
    pr_info("  Manifests:  %llu - %llu (%s, %u slots)\n",
            (unsigned long long)rman_offset,
            (unsigned long long)(tauth_offset - 1),
            human_size(rman_size, hbuf, sizeof(hbuf)), MXFS_RMAN_SLOTS);
    pr_info("  Authority:  %llu - %llu (%s, %u pages x 2 copies, %llu records, seed %016llx)\n",
            (unsigned long long)tauth_offset,
            (unsigned long long)(prkey_offset - 1),
            human_size(tauth_size, hbuf, sizeof(hbuf)), tauth_npages,
            (unsigned long long)tauth_npages * MXFS_TAUTH_ENTRIES_PER_PAGE,
            (unsigned long long)tauth_seed);
    pr_info("  Registrants: %llu - %llu (%s, %u PR-key entries)\n",
            (unsigned long long)prkey_offset,
            (unsigned long long)(bootstrap_offset - 1),
            human_size(prkey_size, hbuf, sizeof(hbuf)),
            (unsigned)MXFS_PRLEDGER_ENTRIES);
    pr_info("  Bootstrap:  %llu - %llu (%s, 1 record)\n",
            (unsigned long long)bootstrap_offset,
            (unsigned long long)(slife_offset - 1),
            human_size(bootstrap_size, hbuf, sizeof(hbuf)));
    pr_info("  Lifecycle:  %llu - %llu (%s, one record per log slice)\n",
            (unsigned long long)slife_offset,
            (unsigned long long)(xfs_data_offset - 1),
            human_size(slife_size, hbuf, sizeof(hbuf)));
    pr_info("  XFS data:   %llu - %llu (%s)\n",
            (unsigned long long)xfs_data_offset,
            (unsigned long long)(xfs_data_offset + xfs_data_size - 1),
            human_size(xfs_data_size, hbuf, sizeof(hbuf)));
    pr_info("\n");

    /* ─── Step 1: Open device for formatting ─── */

    /*
     * 0.89.6 (ledger D-A-TEST-HARNESS-CAN-REPORT-A-VERDICT-ABOUT-MXFS,
     * buffered-reader class): the target is a block device (checked above)
     * and the format is written AND verified through this descriptor.  A
     * buffered fallback would verify the page cache's copy of the bytes
     * rather than a fresh read of the device, and on a node where any
     * other opener holds the device that copy is what a later buffered
     * reader is fed; O_SYNC does not change what a read returns.  So there
     * is no fallback: a device that cannot be opened direct is not
     * formatted.  O_EXCL keeps a mount from starting under the format (the
     * size probe above already took it once; the window between the two
     * opens is closed here).
     *
     * No O_SYNC: it made every write its own device flush, 3.4 ms per 4 KiB
     * write on an NVMe-backed loop device, the bulk of a format's time.
     * Durability comes from flushing at the commit point instead: everything
     * is flushed before the MXFS superblock that declares the device
     * formatted is written, and that superblock is flushed after it, both
     * fatal on failure.  O_DIRECT stays, so every verify still reads the
     * device and never the page cache.
     */
    fd = open(device, O_RDWR | O_EXCL | O_DIRECT);
    if (fd < 0) {
        if (errno == EBUSY)
            pr_err("mkfs.mxfs: %s: device is busy (mounted?)\n", device);
        else
            pr_err("mkfs.mxfs: cannot open %s direct (O_DIRECT|O_SYNC): %s; "
                   "a format is not written or verified through the page "
                   "cache\n", device, strerror(errno));
        return 1;
    }

    /* ─── Step 1a: the run exclusion, before any write (mkfs_run_exclusion) ───
     * On by default; MKFS_MXFS_RUN_EXCLUSION=0 is the control (no proof and no mark, as
     * before: lapq_mkx3's mountreg control formatted under a mounted node). */
    atexit(mkfs_exit_note);
    {
        const char *rx = getenv("MKFS_MXFS_RUN_EXCLUSION");
        static const char *const ctl[] = { "MXFS_OFF_RUN_RESERVE", "MXFS_OFF_TAKEOVER_PROOF",
                                           "MXFS_OFF_CLAIM_SETTLE",
                                           NULL };

        /* a test control that weakens the exclusion is said, never silent (F11) */
        for (int i = 0; ctl[i]; i++) {
            const char *v = getenv(ctl[i]);

            if (v && !strcmp(v, "0"))
                fprintf(stderr, "mkfs.mxfs: TEST CONTROL in effect: %s=0 weakens the run "
                        "exclusion\n", ctl[i]);
        }
        mkfs_new_sb_off = xfs_data_offset;
        if (rx && !strcmp(rx, "0"))
            fprintf(stderr, "mkfs.mxfs: TEST CONTROL in effect: MKFS_MXFS_RUN_EXCLUSION=0: no "
                    "proof, no mark, no reservation; a node mounted or an offline run on "
                    "another node is formatted under\n");
        else if (mkfs_run_exclusion(fd, device, device_size, disklock_offset) != 0) {
            close(fd);
            return 1;
        }
    }
    /* a forced format clears foreign signatures (wipefs opens the device exclusively,
     * so this run's descriptor is let go around it; its mark and reservation stand) */
    if (force && mkfs_sg_on()) {
        /* on a SCSI LUN by passthrough, the descriptor kept (wipe_signatures_sg) */
        if (!strchr(device, '\'') && wipe_signatures_sg(fd, device) != 0) {
            close(fd);
            return 1;
        }
    } else if (force) {
        close(fd);
        if (!strchr(device, '\'') && wipe_foreign_signatures(device) != 0)
            return 1;
        fd = open(device, O_RDWR | O_EXCL | O_DIRECT);
        if (fd < 0) {
            pr_err("mkfs.mxfs: %s: cannot open it again after the signature wipe: %s\n",
                   device, strerror(errno));
            return 1;
        }
    }
    /* ─── Step 1b: the old envelope goes first ───
     * Until step 5 writes the new envelope no node can find a volume here, so none can start
     * a mount on half-written regions, whatever the case (a mount that read the old envelope
     * before this fails its post-claim envelope recheck).  Without it the old envelope stayed
     * valid to the end, and in a format with no mark the new primary superblock it pointed at
     * was readable and unmarked from step 4 (code review of the exclusion, F2).
     * Before it, in (a) with a layout that moves the primary superblock, that new sector is
     * marked too (in (b)/(c) mkfs_mark_new_sb already did): a run stopped from here on
     * leaves no envelope, and its rerun finds the mark there and takes the run over (B3).
     * On EVERY path that formats, the exclusion or not: with the exclusion switched off
     * (MKFS_MXFS_RUN_EXCLUSION=0, the only way past its refusals on an NVMe device or a
     * DRBD resource not Connected yet) the old envelope used to stay valid to step 5, so a
     * reformat with another layout that stopped part-way left it, magic and CRC good, in
     * charge of regions the new format had partly overwritten: the old lifecycle records
     * and the old primary superblock where the new layout had not reached them, a new
     * journal and new lock table where it had.  MKFS_MXFS_ENVELOPE_FIRST=0 is the control
     * of that path alone (no invalidation without the exclusion, as before); with the
     * exclusion the envelope always goes first. */
    {
        static const uint8_t zenv[MXFS_SUPER_SIZE] __attribute__((aligned(4096)));
        const char *ef = getenv("MKFS_MXFS_ENVELOPE_FIRST");
        bool env_first = mkfs_excl_ran || !(ef && !strcmp(ef, "0"));

        if (!env_first)
            fprintf(stderr, "mkfs.mxfs: TEST CONTROL in effect: MKFS_MXFS_ENVELOPE_FIRST=0: "
                    "the old envelope stays valid until the new one replaces it; a format "
                    "that stops part-way leaves it in charge\n");
        if (mkfs_marked && !mkfs_stub_done) {
            uint8_t stub[4096] __attribute__((aligned(4096)));

            /* at an unchanged offset the claim's own mark is already there */
            mkfs_stub_sb(stub, dev_lbs, &mkfs_owner);
            if (mkfs_claim.sb_off != xfs_data_offset &&
                mkfs_write_once(fd, xfs_data_offset, stub, dev_lbs) != 0) {
                pr_err("mkfs.mxfs: %s: marking the new primary superblock's sector failed\n",
                       device);
                close(fd);
                return 1;
            }
            mkfs_stub_done = true;
        }

        if (env_first) {
            pr_info("Invalidating the old envelope (no node can mount until the format is "
                    "done)...\n");
            if (mkfs_write_once(fd, 0, zenv, MXFS_SUPER_SIZE) != 0) {
                pr_err("mkfs.mxfs: %s: invalidating the old envelope failed\n", device);
                close(fd);
                return 1;
            }
            /* TEST ONLY (MXFS_OFF_TEST_HOLD=wiped:<s>): a run stopped with no envelope left
             * (what it printed flushed first: a lap that kills it reads the geometry from it) */
            mkfs_stage_hold("wiped");
        }
    }

    /* Generate filesystem UUID upfront (used by journal, XFS, and MXFS super) */
    if (gen_uuid(uuid) < 0) {
        close(fd);
        return 1;
    }

    /* ─── Step 2: Format journal region ─── */

    pr_info("Formatting journal...\n");
    if (format_journal(fd, journal_offset, max_nodes, uuid) < 0) {
        close(fd);
        return 1;
    }
    mkfs_stage_hold("journal");

    /* ─── Step 3: Zero disklock region ─── */

    pr_info("Zeroing disklock region...\n");
    pr_verbose("  Zeroing %llu bytes at offset %llu\n",
               (unsigned long long)disklock_size,
               (unsigned long long)disklock_offset);

    if (zero_region(fd, disklock_offset, disklock_size) < 0 ||
        write_hb_clean_certs(fd, disklock_offset, disklock_size, uuid) < 0) {
        close(fd);
        return 1;
    }
    mkfs_stage_hold("disklock");

    /* ─── Step 3a: Zero the recovery manifest region ───
     * A manifest slot is valid only with its own header magic + seal, so a
     * zeroed region reads as "no manifest" on every path. */
    pr_info("Zeroing recovery manifest region...\n");
    if (zero_region(fd, rman_offset, rman_size) < 0) {
        close(fd);
        return 1;
    }

    /* ─── Step 3a': Format the TCP authority ledger region ─── */
    pr_info("Formatting TCP authority ledger region (%u pages)...\n",
            tauth_npages);
    if (format_tauth_region(fd, tauth_offset, tauth_size, uuid, tauth_npages,
                            tauth_seed) < 0) {
        close(fd);
        return 1;
    }
    /* ─── Step 3a'': the PR registrant ledger: all entries FREE ─── */
    pr_info("Formatting PR registrant ledger region (%u entries)...\n",
            (unsigned)MXFS_PRLEDGER_ENTRIES);
    if (zero_region(fd, prkey_offset, prkey_size) < 0) {
        close(fd);
        return 1;
    }

    /* ─── Step 3a''': the bootstrap record: IDLE, crc-sealed ─── */
    pr_info("Formatting bootstrap record region (IDLE)...\n");
    if (zero_region(fd, bootstrap_offset, bootstrap_size) < 0 ||
        write_bootstrap_record(fd, bootstrap_offset, uuid) < 0) {
        close(fd);
        return 1;
    }

    /* ─── Step 3a'''': the slice lifecycle region (0.88.0): all zero now;
     * the records are written in step 4a, once the slice count is known ─── */
    pr_info("Formatting slice lifecycle region...\n");
    if (zero_region(fd, slife_offset, slife_size) < 0) {
        close(fd);
        return 1;
    }

    /* ─── Step 3b: Zero the transport self-test scratch sector ───
     *
     * The 4K-alignment gap between the end of the journal region and
     * disklock_offset is dead space no reader ever touches (at 512
     * journal_size is always ≡ 4608 mod 4096, so the gap is always 3584
     * bytes; on a larger block it is the one block left for this).  Its LAST
     * logical block (disklock_offset - lbs) is reserved as a scratch LBA for
     * raw SG_IO transport verification (tests/caw/dlm_lock_correctness.sh:
     * fua_verify / caw_verify), so capability probes never have to write
     * into the journal, disklock, or XFS regions of a live device.  Zero it
     * so the reservation starts defined rather than as stale disk garbage.
     */
    if (disklock_offset - (journal_offset + journal_size) >= dev_lbs) {
        static const uint8_t zsec[MXFS_LBS_MAX];
        pr_verbose("  Scratch sector (transport self-test) at offset %llu\n",
                   (unsigned long long)(disklock_offset - dev_lbs));
        if (write_sectors(fd, disklock_offset - dev_lbs, zsec, dev_lbs) < 0) {
            close(fd);
            return 1;
        }
    }
    mkfs_stage_hold("regions");

    /* ─── Step 4: Format XFS natively ─── */

    pr_info("Formatting XFS (%s at offset %llu)...\n",
            human_size(xfs_data_size, hbuf, sizeof(hbuf)),
            (unsigned long long)xfs_data_offset);

    uint32_t xfs_logblocks = 0;

    if (format_xfs_native(fd, xfs_data_size, xfs_data_offset, uuid,
                           &log_node_count, &xfs_logblocks) < 0) {
        pr_err("mkfs.mxfs: XFS format failed\n");
        close(fd);
        return 1;
    }
    mkfs_stage_hold("xfs");

    /* ─── Step 4a: the slice lifecycle records (0.88.0): INIT_REQUIRED ───
     *
     * The log region was just written by the native format through the same
     * userspace path whose durability the target stack does not promise, so
     * every slice's payload is UNTRUSTED until the node that claims its slot
     * zeroes it through the kernel FUA path and persists READY.  Written here
     * because format_xfs_native is what settles log_node_count.
     */
    pr_info("Writing %u slice lifecycle records (INIT_REQUIRED)...\n",
            log_node_count);
    if (write_slife_records(fd, slife_offset, slife_size, uuid,
                            log_node_count) < 0) {
        close(fd);
        return 1;
    }
    mkfs_stage_hold("slife");

    /* ─── Step 5: Write MXFS superblock at offset 0 ─── */

    pr_info("Writing MXFS superblock...\n");
    /* the run's reservation still its own before the commit: one the target dropped (a PR
     * CLEAR, a takeover from another node) excluded nobody for part of the format, which then
     * stops with the volume marked (code review of the exclusion, F10) */
    if (mkfs_marked && (mxfs_off_resv_check(fd, "mkfs.mxfs", device) != 0 ||
                        mxfs_off_drbd_fence_check(fd, "mkfs.mxfs", device) != 0)) {
        close(fd);
        return 1;
    }
    /* every region must be durable before the superblock names them */
    if (fsync(fd) < 0) {
        pr_err("mkfs.mxfs: flush before the superblock failed: %s\n",
               strerror(errno));
        close(fd);
        return 1;
    }
    mkfs_stage_hold("precommit");
    {
        /* blocks → basic blocks (512B): multiply by blocksize/512 */
        uint32_t slice_blocks = xfs_logblocks / log_node_count;
        uint32_t log_slice_bblks = slice_blocks * (XFS_BLOCKSIZE / 512);

        pr_info("  XFS log: %u per-node slices (%u blocks = %s each)\n",
                log_node_count, slice_blocks,
                human_size((uint64_t)slice_blocks * XFS_BLOCKSIZE,
                           hbuf, sizeof(hbuf)));

    if (write_mxfs_super(fd, 0, device_size, xfs_data_size,
                          journal_offset, journal_size,
                          disklock_offset, disklock_size,
                          rman_offset, rman_size,
                          tauth_offset, tauth_size,
                          prkey_offset, prkey_size,
                          bootstrap_offset, bootstrap_size,
                          slife_offset, slife_size,
                          xfs_data_offset,
                          max_nodes,
                          log_node_count, log_slice_bblks,
                          uuid) < 0) {
        close(fd);
        return 1;
    }
    } /* end log_slice_bblks scope */

    /* the superblock is the commit: a format is not done until it is durable */
    if (fsync(fd) < 0) {
        pr_err("mkfs.mxfs: flush of the superblock failed: %s\n",
               strerror(errno));
        close(fd);
        return 1;
    }
    mkfs_stage_hold("committed");

    /* everything durable: the run's key, then its mark (mkfs_release_mark) */
    if (mkfs_release_mark(fd, device, xfs_data_offset) != 0) {
        close(fd);
        return 1;
    }
    mkfs_done = true;

    close(fd);

    /* which way this format wrote, for a lap to grade (D-MKFS-REGION-WRITES-ON-MULTIPATH-
     * CAN-BE-OVERTAKEN-BY-A-LATE-REQUEUED-COPY) */
    if (mkfs_sg_on())
        pr_info("Writes: %llu SCSI passthrough commands, none requeueable (zeroing by %s)\n",
                (unsigned long long)mkfs_sg_cmds,
                mkfs_ws_bytes && !mkfs_ws_refused ? "WRITE SAME(16)" : "WRITE(16)");
    else if (mxfs_off_is_blkdev && mxfs_off_sg == 1)
        pr_info("Writes: the ordinary path (MKFS_MXFS_SG_WRITES=0)\n");

    pr_info("\n%s formatted successfully (%s usable)\n\n",
            device, human_size(xfs_data_size, hbuf, sizeof(hbuf)));

    return 0;
}
