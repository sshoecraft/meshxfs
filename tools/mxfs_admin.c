/*
 * MXFS — Multinode XFS
 * mxfs_admin: show and change MXFS filesystem parameters offline
 *
 * The MXFS counterpart of xfs_admin.  xfs_admin is a script that hands each
 * option to xfs_db / xfs_repair; those read the wrong sectors on an MXFS
 * device (the XFS superblock sits behind the MXFS envelope), so this is a
 * standalone program that reads and writes the structures itself, in the
 * same style as mkfs_mxfs and chk_mxfs.
 *
 *   -l            print the label
 *   -L LABEL      set the label (at most 12 bytes; "--" clears it)
 *   -u            print the UUID
 *   -c NAME       set the cluster name (mount then needs -o cluster=NAME);
 *                 -c "" clears it
 *   -O dirshard   make directory sharding available (docs/dir-sharding.md)
 *   -i            print every MXFS setting
 *   offline DEVICE / online DEVICE
 *                 take the volume out of service on this node, and bring it
 *                 back, while the other nodes keep it mounted (below)
 *
 * The print options only read, and work on a mounted filesystem.  Every
 * change first proves that no node can write the device
 * (tools/mxfs_offline.h: O_EXCL, a quiet heartbeat table across a recheck,
 * no SCSI-PR registrant) and refuses otherwise.
 *
 * Label writes follow xfs_db's label command (xfsprogs db/sb.c): the label
 * lives in every allocation group's superblock, so every one is rewritten
 * and its CRC recomputed, not just the primary.
 *
 * Copyright (c) 2026
 * SPDX-License-Identifier: GPL-2.0
 */

#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <stdbool.h>
#include <string.h>
#include <errno.h>
#include <unistd.h>
#include <fcntl.h>
#include <getopt.h>
#include <limits.h>
#include <poll.h>
#include <signal.h>
#include <time.h>
#include <dirent.h>
#include <sys/stat.h>
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <sys/sysmacros.h>
#include <linux/fs.h>

#include <mxfs/mxfs_super.h>
#include <mxfs/mxfs_dirshard.h>
#include <mxfs/mxfs_common.h>
#include "mxfs_offline.h"

#define STRINGIFY2(x) #x
#define STRINGIFY(x) STRINGIFY2(x)
#define MXFS_ADMIN_VERSION STRINGIFY(MXFS_VERSION_MAJOR) "." \
                           STRINGIFY(MXFS_VERSION_MINOR) "." \
                           STRINGIFY(MXFS_VERSION_PATCH)

/* XFS superblock (xfs_dsb), big-endian except the CRC */
#define MXFS_SB_MAGIC            0x4D585342  /* "MXSB" */
#define XFS_SB_OFF_BLOCKSIZE    4
#define XFS_SB_OFF_UUID         32
#define XFS_SB_OFF_AGBLOCKS     84
#define XFS_SB_OFF_AGCOUNT      88
#define XFS_SB_OFF_SECTSIZE     102
#define XFS_SB_OFF_FNAME        108
#define XFS_SB_FNAME_LEN        12
#define XFS_SB_OFF_INCOMPAT     216
#define XFS_SB_OFF_CRC          224

/* ─── CRC32C (Castagnoli), as mkfs_mxfs and the kernel compute it ─── */

static uint32_t crc32c_table[256];
static bool crc32c_initialized;

static uint32_t crc32c(uint32_t crc, const void *data, size_t len)
{
    const uint8_t *p = data;
    size_t i;

    if (!crc32c_initialized) {
        uint32_t n, j, c;

        for (n = 0; n < 256; n++) {
            c = n;
            for (j = 0; j < 8; j++)
                c = (c & 1) ? (c >> 1) ^ 0x82F63B78 : c >> 1;
            crc32c_table[n] = c;
        }
        crc32c_initialized = true;
    }
    for (i = 0; i < len; i++)
        crc = (crc >> 8) ^ crc32c_table[(crc ^ p[i]) & 0xFF];
    return crc;
}

static uint16_t get_be16(const uint8_t *p)
{
    return (uint16_t)((p[0] << 8) | p[1]);
}

static uint32_t get_be32(const uint8_t *p)
{
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) |
           ((uint32_t)p[2] << 8) | (uint32_t)p[3];
}

static void put_be32(uint8_t *p, uint32_t v)
{
    p[0] = (uint8_t)(v >> 24);
    p[1] = (uint8_t)(v >> 16);
    p[2] = (uint8_t)(v >> 8);
    p[3] = (uint8_t)v;
}

/* XFS keeps the CRC in CPU order, seed ~0, complemented. */
static void xfs_set_crc(uint8_t *buf, size_t len)
{
    uint32_t *field = (uint32_t *)(buf + XFS_SB_OFF_CRC);

    *field = 0;
    *field = ~crc32c(~0U, buf, len);
}

static bool xfs_crc_ok(uint8_t *buf, size_t len)
{
    uint32_t *field = (uint32_t *)(buf + XFS_SB_OFF_CRC);
    uint32_t stored = *field, want;

    *field = 0;
    want = ~crc32c(~0U, buf, len);
    *field = stored;
    return stored == want;
}

/* ─── the device ─── */

struct admin_dev {
    const char *path;
    int fd;                         /* O_RDONLY, or O_RDWR|O_EXCL to change */
    struct mxfs_ondisk_super sup;
    /* the primary XFS superblock sector: sectsize bytes, the volume's logical
     * block size (docs/4kn-support.md), so at most MXFS_LBS_MAX */
    uint8_t sb[MXFS_LBS_MAX];
    uint32_t blocksize, agblocks, agcount, sectsize;
};

static int read_full(int fd, void *buf, size_t len, uint64_t off)
{
    ssize_t n = pread(fd, buf, len, (off_t)off);

    return n == (ssize_t)len ? 0 : -1;
}

/*
 * The offline run claim (tools/mxfs_offline.h; D-CHK-MXFS-REPAIR-AND-MXFS-
 * ADMIN-WRITE-WITHOUT-THE-OFFLINE-RUN-EXCLUSION).  A change snaps the volume
 * (envelope, primary superblock sector, heartbeat table) right after its open,
 * before the reads it decides from; its first write marks the primary
 * superblock (COMPARE AND WRITE on SCSI) and looks again, so a mount that read
 * the envelope before its slot claim, a resize_mxfs, a chk_mxfs repair or
 * another mxfs_admin on another node refuses this run instead of running on,
 * or under, what it rewrites.  Every write of the primary superblock keeps the
 * mark; the end of the run clears it.  MXFS_ADMIN_RUN_EXCLUSION=0 is the
 * control: writes as before, unclaimed.
 */
static struct mxfs_off_claim admin_claim;
static bool admin_snapped, admin_claim_refused;
#define ADMIN_CLAIM_OFF (getenv("MXFS_ADMIN_RUN_EXCLUSION") && \
                         !strcmp(getenv("MXFS_ADMIN_RUN_EXCLUSION"), "0"))

static void admin_claim_atexit(void)
{
    if (admin_claim.held)
        (void)mxfs_off_claim_release(&admin_claim);
}

/* TEST ONLY: MXFS_ADMIN_TEST_HOLD=prewrite:<seconds> pauses the change just
 * before its first write (in both arms), after its proof that no node writes */
static void admin_test_hold_prewrite(void)
{
    static bool done;
    const char *s = getenv("MXFS_ADMIN_TEST_HOLD");

    if (done || !s || strncmp(s, "prewrite:", 9) != 0)
        return;
    done = true;
    fprintf(stderr, "mxfs_admin: TEST HOLD at prewrite for %d s (MXFS_ADMIN_TEST_HOLD)\n",
            atoi(s + 9));
    sleep((unsigned)atoi(s + 9));
    fprintf(stderr, "mxfs_admin: TEST HOLD at prewrite over\n");
}

static int write_full(int fd, const void *buf, size_t len, uint64_t off)
{
    ssize_t n;

    admin_test_hold_prewrite();
    if (!ADMIN_CLAIM_OFF) {
        if (admin_claim_refused)
            return -1;
        if (!admin_claim.held) {
            if (!admin_snapped || admin_claim.fd != fd ||
                mxfs_off_claim_take(&admin_claim) != 0) {
                admin_claim_refused = true;
                return -1;
            }
        }
        return mxfs_off_claim_write(&admin_claim, buf, len, off);
    }
    n = pwrite(fd, buf, len, (off_t)off);
    return n == (ssize_t)len ? 0 : -1;
}

static uint64_t ag_sb_offset(const struct admin_dev *d, uint32_t agno)
{
    return d->sup.xfs_data_offset +
           (uint64_t)agno * d->agblocks * d->blocksize;
}

static int dev_open(struct admin_dev *d, const char *path, bool change)
{
    uint32_t stored, want;

    memset(d, 0, sizeof(*d));
    d->path = path;
    d->fd = open(path, change ? (O_RDWR | O_EXCL) : O_RDONLY);
    if (d->fd < 0) {
        fprintf(stderr, "mxfs_admin: cannot open %s%s: %s%s\n", path,
                change ? " exclusively" : "", strerror(errno),
                change && errno == EBUSY ? " (is it mounted here?)" : "");
        return -1;
    }
    if (change) {
        struct stat st;

        /* the reads below go through this host's page cache: drop what an
         * earlier opener cached, so they read the platter */
        if (fstat(d->fd, &st) == 0 && S_ISBLK(st.st_mode))
            (void)ioctl(d->fd, BLKFLSBUF, 0);
        /* the claim's snapshot, before the reads the change is decided from */
        if (!ADMIN_CLAIM_OFF) {
            if (mxfs_off_claim_snapshot(&admin_claim, d->fd, "mxfs_admin",
                                        MXFS_OFF_TOOL_ADMIN, path, false) != 0)
                return -1;
            admin_snapped = true;
            atexit(admin_claim_atexit);
            /* the take right after the snapshot (D-OFFLINE-RUN-PRE-RESERVATION-WINDOWS-
             * UNSEEN-OUTSIDE-SB-AND-ENVELOPE, its second window): taken at the first
             * write, the change was decided from reads no reservation covered, and a
             * writer that checks no mark (a released binary on another node) could land
             * between them and be overwritten -- the take's second look re-reads only
             * the primary superblock and the envelope.  A refusal here is the one the
             * first write would have met: nothing is written.  MXFS_OFF_EARLY_TAKE=0 is
             * the control: the take at the first write, as before. */
            {
                const char *e = getenv("MXFS_OFF_EARLY_TAKE");

                if (!(e && !strcmp(e, "0")) &&
                    mxfs_off_claim_take(&admin_claim) != 0) {
                    admin_claim_refused = true;
                    return -1;
                }
            }
        }
    }
    if (read_full(d->fd, &d->sup, sizeof(d->sup), 0) < 0 ||
        d->sup.magic != MXFS_FORMAT_MAGIC) {
        fprintf(stderr, "mxfs_admin: %s carries no MXFS envelope\n", path);
        return -1;
    }
    stored = d->sup.crc;
    d->sup.crc = 0;
    want = crc32c(~0U, &d->sup, sizeof(d->sup));
    d->sup.crc = stored;
    if (stored != want) {
        fprintf(stderr, "mxfs_admin: the MXFS envelope CRC does not match "
                "(stored 0x%08X, computed 0x%08X); run chk_mxfs\n",
                stored, want);
        return -1;
    }
    if (d->sup.flags & ~MXFS_FORMAT_F_KNOWN) {
        fprintf(stderr, "mxfs_admin: the envelope carries flags 0x%x this "
                "tool does not know; it is older than the format\n",
                d->sup.flags & ~MXFS_FORMAT_F_KNOWN);
        return -1;
    }
    /* the claim's control (MXFS_ADMIN_RUN_EXCLUSION=0) skips its snapshot, and
     * with it the run-exclusion format's gate: that has a control of its own */
    if (change && ADMIN_CLAIM_OFF && !mxfs_off_format_ok(&d->sup, "mxfs_admin", path))
        return -1;
    if (read_full(d->fd, d->sb, sizeof(d->sb), d->sup.xfs_data_offset) < 0 ||
        get_be32(d->sb) != MXFS_SB_MAGIC) {
        fprintf(stderr, "mxfs_admin: no XFS superblock at the envelope's data "
                "offset %llu\n", (unsigned long long)d->sup.xfs_data_offset);
        return -1;
    }
    d->blocksize = get_be32(d->sb + XFS_SB_OFF_BLOCKSIZE);
    d->agblocks = get_be32(d->sb + XFS_SB_OFF_AGBLOCKS);
    d->agcount = get_be32(d->sb + XFS_SB_OFF_AGCOUNT);
    d->sectsize = get_be16(d->sb + XFS_SB_OFF_SECTSIZE);
    /* the XFS sector is the logical block the volume was formatted for */
    if (d->sectsize != mxfs_super_lbs(&d->sup) || !d->blocksize ||
        !d->agblocks || !d->agcount) {
        fprintf(stderr, "mxfs_admin: unexpected XFS geometry (sectsize %u, the "
                "envelope's logical block %u, blocksize %u agblocks %u agcount "
                "%u)\n", d->sectsize, mxfs_super_lbs(&d->sup), d->blocksize,
                d->agblocks, d->agcount);
        return -1;
    }
    /* ... and still the device's: an image moved between a 512-byte and a
     * 4K-native device would have its regions read at the wrong places */
    {
        struct stat st;
        int lbs = 0;

        if (fstat(d->fd, &st) == 0 && S_ISBLK(st.st_mode) &&
            ioctl(d->fd, BLKSSZGET, &lbs) == 0 && (uint32_t)lbs != d->sectsize) {
            fprintf(stderr, "mxfs_admin: this volume was formatted for %u-byte "
                    "logical blocks and %s has %d-byte ones\n", d->sectsize,
                    path, lbs);
            return -1;
        }
    }
    if (!xfs_crc_ok(d->sb, d->sectsize)) {
        fprintf(stderr, "mxfs_admin: the primary XFS superblock CRC does not "
                "match; run chk_mxfs\n");
        return -1;
    }
    return 0;
}

/* The exclusion proof, run once before the first change. */
static int dev_prove_offline(struct admin_dev *d)
{
    int dfd, rc;

    dfd = open(d->path, O_RDONLY | O_DIRECT);
    if (dfd < 0) {
        fprintf(stderr, "mxfs_admin: cannot open %s O_DIRECT: %s\n",
                d->path, strerror(errno));
        return -1;
    }
    printf("proving no node can write %s:\n", d->path);
    rc = mxfs_off_prove_no_writer(d->fd, dfd, d->sup.disklock_offset,
                                  mxfs_super_lbs(&d->sup));
    close(dfd);
    if (rc < 0)
        fprintf(stderr, "mxfs_admin: refusing to change %s\n", d->path);
    return rc;
}

static int envelope_write(struct admin_dev *d)
{
    d->sup.crc = 0;
    d->sup.crc = crc32c(~0U, &d->sup, sizeof(d->sup));
    if (write_full(d->fd, &d->sup, sizeof(d->sup), 0) < 0 ||
        (fsync(d->fd) && (admin_claim.write_failed = true))) {
        /* a failed flush is a write that may not have landed: the release keeps the
         * volume marked (code re-review of the claim, N2) */
        /* a refused claim wrote nothing and has said why; errno means nothing */
        if (!admin_claim_refused)
            fprintf(stderr, "mxfs_admin: writing the MXFS envelope failed: %s\n",
                    strerror(errno));
        return -1;
    }
    return 0;
}

/*
 * Apply @edit to every allocation group's superblock and rewrite it with its
 * CRC recomputed.  Each secondary is verified before it is touched: one that
 * does not validate is reported and left alone, since rewriting it would
 * stamp a good CRC over bad contents.
 */
static int for_each_sb(struct admin_dev *d,
                       void (*edit)(uint8_t *sec, const void *arg),
                       const void *arg)
{
    uint8_t sec[MXFS_LBS_MAX];      /* one sector: d->sectsize bytes */
    uint32_t agno, bad = 0;

    for (agno = 0; agno < d->agcount; agno++) {
        uint64_t off = ag_sb_offset(d, agno);

        if (read_full(d->fd, sec, d->sectsize, off) < 0 ||
            get_be32(sec) != MXFS_SB_MAGIC || !xfs_crc_ok(sec, d->sectsize)) {
            fprintf(stderr, "mxfs_admin: AG %u superblock does not validate; "
                    "left unchanged (run chk_mxfs)\n", agno);
            bad++;
            continue;
        }
        edit(sec, arg);
        xfs_set_crc(sec, d->sectsize);
        if (write_full(d->fd, sec, d->sectsize, off) < 0) {
            if (!admin_claim_refused)
                fprintf(stderr, "mxfs_admin: writing AG %u superblock failed: "
                        "%s\n", agno, strerror(errno));
            return -1;
        }
        if (agno == 0)
            memcpy(d->sb, sec, d->sectsize);
    }
    if (fsync(d->fd)) {
        admin_claim.write_failed = true;    /* the release keeps the mark (N2) */
        fprintf(stderr, "mxfs_admin: fsync failed: %s\n", strerror(errno));
        return -1;
    }
    return bad ? -1 : 0;
}

/* ─── the options ─── */

static void print_label(const struct admin_dev *d)
{
    char label[XFS_SB_FNAME_LEN + 1];

    memcpy(label, d->sb + XFS_SB_OFF_FNAME, XFS_SB_FNAME_LEN);
    label[XFS_SB_FNAME_LEN] = '\0';
    printf("label = \"%s\"\n", label);
}

static void uuid_text(const uint8_t *u, char out[37])
{
    snprintf(out, 37, "%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-"
             "%02x%02x%02x%02x%02x%02x",
             u[0], u[1], u[2], u[3], u[4], u[5], u[6], u[7],
             u[8], u[9], u[10], u[11], u[12], u[13], u[14], u[15]);
}

static void print_uuid(const struct admin_dev *d)
{
    char u[37];

    uuid_text(d->sb + XFS_SB_OFF_UUID, u);
    printf("UUID = %s\n", u);
}

static void cluster_name_of(const struct admin_dev *d, char *out)
{
    if (d->sup.flags & MXFS_FORMAT_F_CLUSTER_NAME) {
        memcpy(out, d->sup.cluster_name, MXFS_CLUSTER_NAME_LEN);
        out[MXFS_CLUSTER_NAME_LEN - 1] = '\0';
    } else {
        strcpy(out, "(none)");
    }
}

static void print_info(const struct admin_dev *d)
{
    char name[MXFS_CLUSTER_NAME_LEN];
    uint32_t incompat = get_be32(d->sb + XFS_SB_OFF_INCOMPAT);

    cluster_name_of(d, name);
    printf("device             %s\n", d->path);
    print_label(d);
    print_uuid(d);
    printf("cluster name       %s\n", name);
    printf("envelope version   %u\n", d->sup.version);
    printf("protocol gen       %u\n", d->sup.cluster_proto_gen);
    printf("envelope flags     0x%08x\n", d->sup.flags);
    printf("node limit         %u (per-node log slices)\n",
           d->sup.xfs_log_node_count);
    printf("max nodes          %u (at format time)\n", d->sup.max_nodes);
    printf("device size        %llu bytes\n",
           (unsigned long long)d->sup.device_size);
    printf("XFS data           %llu bytes at offset %llu\n",
           (unsigned long long)d->sup.xfs_data_size,
           (unsigned long long)d->sup.xfs_data_offset);
    printf("XFS geometry       blocksize %u, %u AGs of %u blocks\n",
           d->blocksize, d->agcount, d->agblocks);
    printf("directory sharding %s\n",
           (d->sup.flags & MXFS_FORMAT_F_DIRSHARD) &&
           (incompat & MXFS_DIRSHARD_SB_INCOMPAT) ? "available" :
           !(d->sup.flags & MXFS_FORMAT_F_DIRSHARD) &&
           !(incompat & MXFS_DIRSHARD_SB_INCOMPAT) ? "off" :
           "GATES DISAGREE (run chk_mxfs)");
}

static void edit_label(uint8_t *sec, const void *arg)
{
    memset(sec + XFS_SB_OFF_FNAME, 0, XFS_SB_FNAME_LEN);
    memcpy(sec + XFS_SB_OFF_FNAME, arg, strlen(arg));
}

static void edit_dirshard_on(uint8_t *sec, const void *arg)
{
    (void)arg;
    put_be32(sec + XFS_SB_OFF_INCOMPAT,
             get_be32(sec + XFS_SB_OFF_INCOMPAT) | MXFS_DIRSHARD_SB_INCOMPAT);
}

static int set_label(struct admin_dev *d, const char *label)
{
    char val[XFS_SB_FNAME_LEN + 1];

    /* xfs_db's spelling of an empty label */
    if (!strcmp(label, "--") || !strcmp(label, "\"\"") || !strcmp(label, "''"))
        label = "";
    if (strlen(label) > XFS_SB_FNAME_LEN) {
        fprintf(stderr, "mxfs_admin: a label is at most %d bytes\n",
                XFS_SB_FNAME_LEN);
        return -1;
    }
    snprintf(val, sizeof(val), "%s", label);
    if (for_each_sb(d, edit_label, val) < 0)
        return -1;
    printf("writing all %u superblocks\nnew label = \"%s\"\n", d->agcount, val);
    return 0;
}

static int set_cluster_name(struct admin_dev *d, const char *name)
{
    char before[MXFS_CLUSTER_NAME_LEN];

    if (name[0] && !mxfs_cluster_name_valid(name)) {
        fprintf(stderr, "mxfs_admin: a cluster name is 1-%d characters of "
                "A-Z a-z 0-9 . _ -\n", MXFS_CLUSTER_NAME_LEN - 1);
        return -1;
    }
    cluster_name_of(d, before);
    memset(d->sup.cluster_name, 0, sizeof(d->sup.cluster_name));
    if (name[0]) {
        snprintf(d->sup.cluster_name, sizeof(d->sup.cluster_name), "%s", name);
        d->sup.flags |= MXFS_FORMAT_F_CLUSTER_NAME;
    } else {
        d->sup.flags &= ~MXFS_FORMAT_F_CLUSTER_NAME;
    }
    if (envelope_write(d) < 0)
        return -1;
    printf("cluster name %s -> %s\n", before, name[0] ? name : "(none)");
    if (name[0])
        printf("every node must now mount with -o cluster=%s\n", name);
    return 0;
}

/* Both gates, the XFS superblocks first: until the envelope flag lands the
 * kernel still treats the feature as off, so a stop part-way leaves a
 * filesystem that mounts exactly as before (chk_mxfs reports the mismatch). */
static int set_dirshard_on(struct admin_dev *d)
{
    if ((d->sup.flags & MXFS_FORMAT_F_DIRSHARD) &&
        (get_be32(d->sb + XFS_SB_OFF_INCOMPAT) & MXFS_DIRSHARD_SB_INCOMPAT)) {
        printf("directory sharding is already available\n");
        return 0;
    }
    if (d->sup.cluster_proto_gen < 18) {
        fprintf(stderr, "mxfs_admin: this format (protocol gen %u) predates "
                "directory sharding\n", d->sup.cluster_proto_gen);
        return -1;
    }
    if (for_each_sb(d, edit_dirshard_on, NULL) < 0)
        return -1;
    d->sup.flags |= MXFS_FORMAT_F_DIRSHARD;
    if (envelope_write(d) < 0)
        return -1;
    printf("directory sharding is available; creating a sharded directory "
           "also needs the\nmxfs module parameter dirshard_mkdir_enable=1\n");
    return 0;
}

/*
 * -e: udev's view of the volume (61-mxfs-probe.rules imports it).  blkid has
 * no MXFS prober, so its builtin reports nothing for a MeshXFS volume, or a
 * stale signature another format left outside MXFS's regions (an OCFS2
 * superblock at 8 KiB: D-MKFS-FORCE-LEAVES-FOREIGN-SIGNATURES-BLKID-REPORTS-MXFS-AS-OCFS2).
 * udev runs this on every block device, so anything that is not an MXFS
 * envelope with a matching CRC exits 1 without a word.
 */
static int probe_export(const char *path)
{
    struct mxfs_ondisk_super sup;
    uint8_t sb[512];
    char label[XFS_SB_FNAME_LEN + 1];
    const uint8_t *u = sup.fs_uuid;
    uint32_t stored;
    bool label_ok = true;
    int fd, i;

    fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0)
        return 1;
    if (read_full(fd, &sup, sizeof(sup), 0) < 0 || sup.magic != MXFS_FORMAT_MAGIC) {
        close(fd);
        return 1;
    }
    stored = sup.crc;
    sup.crc = 0;
    if (crc32c(~0U, &sup, sizeof(sup)) != stored) {
        close(fd);
        return 1;
    }
    label[0] = '\0';
    if (read_full(fd, sb, sizeof(sb), sup.xfs_data_offset) == 0 &&
        get_be32(sb) == MXFS_SB_MAGIC) {
        memcpy(label, sb + XFS_SB_OFF_FNAME, XFS_SB_FNAME_LEN);
        label[XFS_SB_FNAME_LEN] = '\0';
    }
    close(fd);
    /* udev's _ENC form escapes anything but these; a label outside them is
     * left out rather than half-encoded */
    for (i = 0; label[i]; i++)
        if (!((label[i] >= 'a' && label[i] <= 'z') || (label[i] >= 'A' && label[i] <= 'Z') ||
              (label[i] >= '0' && label[i] <= '9') || label[i] == '.' ||
              label[i] == '_' || label[i] == '-'))
            label_ok = false;

    printf("ID_FS_TYPE=mxfs\nID_FS_USAGE=filesystem\nID_FS_VERSION=%u\n", sup.version);
    for (i = 0; i < 2; i++)
        printf("ID_FS_UUID%s=%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-"
               "%02x%02x%02x%02x%02x%02x\n", i ? "_ENC" : "",
               u[0], u[1], u[2], u[3], u[4], u[5], u[6], u[7],
               u[8], u[9], u[10], u[11], u[12], u[13], u[14], u[15]);
    /* udev skips an empty value on import, so an empty ID_FS_LABEL cannot
     * clear a label a stale foreign signature gave the device (measured on
     * systemd-udev 255: a leftover OCFS2 label and its by-label link stayed).
     * MXFS_LABELLED=1 says the envelope has one; without it the rule clears
     * the label after the import. */
    if (!label_ok)
        label[0] = '\0';
    if (label[0])
        printf("ID_FS_LABEL=%s\nID_FS_LABEL_ENC=%s\nMXFS_LABELLED=1\n", label, label);
    return 0;
}

/* ─── offline / online: one volume's maintenance on one node ─── */

/*
 * An admin takes a volume out of service on one node, works on that node (a
 * module upgrade: the module unloads only with no MXFS mount left), and
 * brings the volume back, while the other nodes keep it mounted and serving.
 *
 * offline writes a marker first, so nothing mounts the volume here again in
 * the meantime: the Proxmox storage plugin mounts an unmounted MXFS storage
 * on its next status pass (it remounted a datastore 12 s after a plain
 * umount), and the DRBD boot program mounts its resource at boot; both leave
 * a marked volume alone.  Then it unmounts, a clean departure the other
 * nodes see as one, and on DRBD demotes and takes the resource down on this
 * node only: a peer that steps down to Secondary and disconnects is not a
 * lost peer, so nothing fences (scripts/drbd_rig.sh offline-test).
 *
 * online loads the module if it is not loaded, before any DRBD link comes
 * up (a load holds a CPU past DRBD's 0.5 s ping), brings DRBD up, waits for
 * the resync, promotes, mounts with the options it was mounted with, and
 * removes the marker last.  Whether this node's module may join the others
 * is the mount's to decide: every node declares its protocol generation in
 * its heartbeat, and a joiner facing an incompatible cluster withdraws
 * (dlm/disklock.h, the C7 version gate).
 */
#define OFFLINE_DIR       "/var/lib/mxfs/offline"
#define DRBD_MAJOR        147
#define UMOUNT_BOUND_S    170   /* the DRBD unit's clean stop gives its umount the same */
#define MOUNT_BOUND_S     300   /* and its boot its mount (MOUNT_TIMEOUT_S) */
#define UNIT_BOUND_S      200   /* the unit's stop: that umount, then the DRBD steps */
#define CMD_BOUND_S       30
#define MODPROBE_BOUND_S  60
#define DRBD_CONNECT_S    30    /* DRBD retries a connection every connect-int (10 s) */
#define DRBD_STALL_S      30    /* a resync that moves nothing this long is not one */
#define UMOUNT_BUSY_RC    32
#define MAX_MOUNTS        8

struct offline_mark {
    char uuid[37];
    char device[PATH_MAX];      /* as the admin named it */
    char realdev[PATH_MAX];     /* what that name resolved to then */
    char drbd[128];             /* its DRBD resource, or empty */
    int  primary;               /* the resource was Primary here */
    int  unit;                  /* mxfs-drbd@<resource> was running */
    char mount[PATH_MAX];       /* where it was mounted, or empty */
    char options[1024];         /* with which options */
};

/* /proc/mounts escapes a space, tab, newline or backslash as \ooo */
static void unescape_mount_field(char *s)
{
    char *r = s, *w = s;

    while (*r) {
        if (r[0] == '\\' && r[1] >= '0' && r[1] <= '7' && r[2] >= '0' &&
            r[2] <= '7' && r[3] >= '0' && r[3] <= '7') {
            *w++ = (char)((r[1] - '0') * 64 + (r[2] - '0') * 8 + (r[3] - '0'));
            r += 4;
        } else {
            *w++ = *r++;
        }
    }
    *w = '\0';
}

/*
 * The MXFS mounts on this node, with their mountpoints and options: of the
 * device rdev, or of any device when rdev is 0.  -1 when /proc/mounts cannot
 * be read.
 */
static int mxfs_mounts_of(dev_t rdev, char mnt[][PATH_MAX], char opts[][1024], int max)
{
    char line[3 * PATH_MAX], src[PATH_MAX], mp[PATH_MAX], type[64], o[1024];
    struct stat st;
    FILE *f = fopen("/proc/mounts", "r");
    int n = 0;

    if (!f)
        return -1;
    while (n < max && fgets(line, sizeof(line), f)) {
        if (sscanf(line, "%4095s %4095s %63s %1023s", src, mp, type, o) != 4 ||
            strcmp(type, "mxfs"))
            continue;
        unescape_mount_field(src);
        unescape_mount_field(mp);
        if (rdev && (stat(src, &st) || !S_ISBLK(st.st_mode) || st.st_rdev != rdev))
            continue;
        snprintf(mnt[n], PATH_MAX, "%s", mp);
        snprintf(opts[n], 1024, "%s", o);
        n++;
    }
    fclose(f);
    return n;
}

/* A resource taken down answers cstate with nothing, or Unconfigured */
static bool drbd_is_down(const char *res)
{
    char cs[64];

    mxfs_off_drbd_query("cstate", res, cs, sizeof(cs));
    return !cs[0] || !strcmp(cs, "Unconfigured");
}

/* The resource's out-of-sync KiB from /proc/drbd (DRBD 8.4's), or -1 */
static long drbd_out_of_sync(const char *res)
{
    char m[32], line[512], *p, *e;
    long minor, id, oos = -1;
    bool here = false;
    FILE *f;

    mxfs_off_drbd_query("sh-minor", res, m, sizeof(m));
    if (!m[0] || !(f = fopen("/proc/drbd", "r")))
        return -1;
    minor = strtol(m, NULL, 10);
    while (fgets(line, sizeof(line), f)) {
        p = line;
        while (*p == ' ')
            p++;
        id = strtol(p, &e, 10);
        if (e != p && *e == ':') {
            here = id == minor;
            continue;
        }
        if (here && (p = strstr(line, "oos:"))) {
            oos = strtol(p + 4, NULL, 10);
            break;
        }
    }
    fclose(f);
    return oos;
}

/* The volume's UUID without a word on failure: online's device may be a DRBD
 * device that is down, or a name that moved */
static int uuid_quiet(const char *path, char out[37])
{
    struct mxfs_ondisk_super sup;
    uint8_t sb[512];
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    int rc = -1;

    if (fd < 0)
        return -1;
    if (read_full(fd, &sup, sizeof(sup), 0) == 0 && sup.magic == MXFS_FORMAT_MAGIC &&
        read_full(fd, sb, sizeof(sb), sup.xfs_data_offset) == 0 &&
        get_be32(sb) == MXFS_SB_MAGIC) {
        uuid_text(sb + XFS_SB_OFF_UUID, out);
        rc = 0;
    }
    close(fd);
    return rc;
}

static int mark_write(const struct offline_mark *m)
{
    char path[PATH_MAX], tmp[PATH_MAX];
    FILE *f;

    if ((mkdir("/var/lib/mxfs", 0755) && errno != EEXIST) ||
        (mkdir(OFFLINE_DIR, 0755) && errno != EEXIST)) {
        fprintf(stderr, "mxfs_admin: cannot create %s: %s\n", OFFLINE_DIR, strerror(errno));
        return -1;
    }
    snprintf(path, sizeof(path), OFFLINE_DIR "/%s", m->uuid);
    /* a dot name until it is whole: the readers skip dot names */
    snprintf(tmp, sizeof(tmp), OFFLINE_DIR "/.%s.new", m->uuid);
    f = fopen(tmp, "w");
    if (!f) {
        fprintf(stderr, "mxfs_admin: cannot write %s: %s\n", tmp, strerror(errno));
        return -1;
    }
    fprintf(f, "uuid=%s\ndevice=%s\nrealdev=%s\ndrbd=%s\nprimary=%d\nunit=%d\n"
            "mount=%s\noptions=%s\n", m->uuid, m->device, m->realdev, m->drbd,
            m->primary, m->unit, m->mount, m->options);
    if (fflush(f) || fsync(fileno(f)) || fclose(f) || rename(tmp, path)) {
        fprintf(stderr, "mxfs_admin: cannot write %s: %s\n", path, strerror(errno));
        unlink(tmp);
        return -1;
    }
    return 0;
}

static int mark_read(const char *path, struct offline_mark *m)
{
    char line[PATH_MAX + 32], *v;
    FILE *f = fopen(path, "r");

    if (!f)
        return -1;
    memset(m, 0, sizeof(*m));
    while (fgets(line, sizeof(line), f)) {
        mxfs_off_trim_end(line);
        if (!(v = strchr(line, '=')))
            continue;
        *v++ = '\0';
        if (!strcmp(line, "uuid"))
            snprintf(m->uuid, sizeof(m->uuid), "%s", v);
        else if (!strcmp(line, "device"))
            snprintf(m->device, sizeof(m->device), "%s", v);
        else if (!strcmp(line, "realdev"))
            snprintf(m->realdev, sizeof(m->realdev), "%s", v);
        else if (!strcmp(line, "drbd"))
            snprintf(m->drbd, sizeof(m->drbd), "%s", v);
        else if (!strcmp(line, "primary"))
            m->primary = atoi(v);
        else if (!strcmp(line, "unit"))
            m->unit = atoi(v);
        else if (!strcmp(line, "mount"))
            snprintf(m->mount, sizeof(m->mount), "%s", v);
        else if (!strcmp(line, "options"))
            snprintf(m->options, sizeof(m->options), "%s", v);
    }
    fclose(f);
    return m->uuid[0] ? 0 : -1;
}

/* The marker this device was taken offline under: by the name the admin used,
 * by what that name resolved to, or by the volume's UUID */
static int mark_find(const char *path, struct offline_mark *m)
{
    char real[PATH_MAX], uuid[37], file[PATH_MAX];
    bool have_real = realpath(path, real) != NULL;
    bool have_uuid = uuid_quiet(path, uuid) == 0;
    struct dirent *e;
    DIR *dir = opendir(OFFLINE_DIR);

    if (!dir)
        return -1;
    while ((e = readdir(dir))) {
        if (e->d_name[0] == '.')
            continue;
        snprintf(file, sizeof(file), OFFLINE_DIR "/%s", e->d_name);
        if (mark_read(file, m) < 0)
            continue;
        if (!strcmp(m->device, path) || (have_real && !strcmp(m->realdev, real)) ||
            (have_uuid && !strcmp(m->uuid, uuid))) {
            closedir(dir);
            return 0;
        }
    }
    closedir(dir);
    return -1;
}

static void mark_remove(const struct offline_mark *m)
{
    char path[PATH_MAX];

    snprintf(path, sizeof(path), OFFLINE_DIR "/%s", m->uuid);
    if (unlink(path) && errno != ENOENT)
        fprintf(stderr, "mxfs_admin: cannot remove %s: %s\n", path, strerror(errno));
}

/*
 * After offline: whether the module can be reloaded now.  It unloads only
 * with no MXFS mount left, and loading it with any DRBD link up holds a CPU
 * past DRBD's ping timeout, so the peer drops the link and fences this node.
 */
static void reload_report(void)
{
    char mnt[MAX_MOUNTS][PATH_MAX], opts[MAX_MOUNTS][1024], line[512], *cs;
    int n = mxfs_mounts_of(0, mnt, opts, MAX_MOUNTS), i, links = 0;
    FILE *f;

    for (i = 0; i < n; i++)
        printf("  still mounted here: %s\n", mnt[i]);
    f = fopen("/proc/drbd", "r");
    while (f && fgets(line, sizeof(line), f)) {
        if (!(cs = strstr(line, "cs:")))
            continue;
        if (strncmp(cs, "cs:StandAlone", 13) && strncmp(cs, "cs:WFConnection", 15) &&
            strncmp(cs, "cs:Unconfigured", 15)) {
            mxfs_off_trim_end(line);
            printf("  DRBD link up here: %s\n", line);
            links++;
        }
    }
    if (f)
        fclose(f);
    if (n <= 0 && !links)
        printf("mxfs can be reloaded on this node now: no MXFS volume is mounted "
               "and no DRBD link is up\n");
    else
        printf("mxfs cannot be reloaded on this node yet: take the volumes above "
               "offline too (mxfs_admin offline DEVICE)%s\n", links ?
               "; loading it with a DRBD link up holds a CPU past DRBD's ping "
               "timeout and the peer fences this node" : "");
}

static int cmd_offline(const char *path)
{
    char mnt[MAX_MOUNTS][PATH_MAX], opts[MAX_MOUNTS][1024], out[2048];
    char unit[192], role[64];
    struct offline_mark m, old;
    struct admin_dev d;
    struct stat st;
    int n, i, rc;

    if (stat(path, &st) || !S_ISBLK(st.st_mode)) {
        fprintf(stderr, "mxfs_admin: %s is not a block device\n", path);
        return 1;
    }
    if (dev_open(&d, path, false) < 0)
        return 1;
    memset(&m, 0, sizeof(m));
    uuid_text(d.sb + XFS_SB_OFF_UUID, m.uuid);
    close(d.fd);
    n = mxfs_mounts_of(st.st_rdev, mnt, opts, MAX_MOUNTS);
    if (n < 0) {
        fprintf(stderr, "mxfs_admin: cannot read /proc/mounts: %s\n", strerror(errno));
        return 1;
    }
    if (mark_find(path, &old) == 0 && n == 0) {
        printf("%s (UUID %s) is already offline on this node\n", path, m.uuid);
        return 0;
    }
    snprintf(m.device, sizeof(m.device), "%s", path);
    if (!realpath(path, m.realdev))
        snprintf(m.realdev, sizeof(m.realdev), "%s", path);
    if (major(st.st_rdev) == DRBD_MAJOR) {
        if (mxfs_off_drbd_resource_of(st.st_rdev, m.drbd, sizeof(m.drbd)) < 0) {
            fprintf(stderr, "mxfs_admin: %s is a DRBD device, and no resource "
                    "drbdadm knows names it\n", path);
            return 1;
        }
        mxfs_off_drbd_query("role", m.drbd, role, sizeof(role));
        m.primary = !strncmp(role, "Primary", 7);
        snprintf(unit, sizeof(unit), "mxfs-drbd@%s.service", m.drbd);
        {
            char *argv[] = { "systemctl", "is-active", "--quiet", unit, NULL };

            m.unit = mxfs_off_run_bounded(argv, CMD_BOUND_S, NULL, 0) == 0;
        }
    }
    if (n > 0) {
        snprintf(m.mount, sizeof(m.mount), "%s", mnt[0]);
        snprintf(m.options, sizeof(m.options), "%s", opts[0]);
    }
    if (mark_write(&m) < 0)
        return 1;

    if (m.unit) {
        char *argv[] = { "systemctl", "stop", unit, NULL };

        rc = mxfs_off_run_bounded(argv, UNIT_BOUND_S, out, sizeof(out));
        if (rc) {
            fprintf(stderr, "mxfs_admin: systemctl stop %s: rc=%d %s\n", unit, rc, out);
            fprintf(stderr, "mxfs_admin: %s stays marked offline; its unit's log says "
                    "why (journalctl -u %s)\n", path, unit);
            return 1;
        }
        printf("  stopped %s (its clean departure: unmount, Secondary, down)\n", unit);
    } else {
        for (i = 0; i < n; i++) {
            char *argv[] = { "umount", mnt[i], NULL };

            rc = mxfs_off_run_bounded(argv, UMOUNT_BOUND_S, out, sizeof(out));
            if (rc == 124) {
                fprintf(stderr, "mxfs_admin: the unmount of %s has not returned in %d s: "
                        "it is stuck in the kernel; %s stays marked offline\n",
                        mnt[i], UMOUNT_BOUND_S, path);
                return 1;
            }
            if (rc) {
                mxfs_off_trim_end(out);
                fprintf(stderr, "mxfs_admin: umount %s: %s%s\n", mnt[i], out,
                        rc == UMOUNT_BUSY_RC ? "; something still uses it (fuser -vm "
                        "MOUNTPOINT): move its guests to another node first" : "");
                /* nothing was taken down: the volume stays as it was */
                if (i == 0)
                    mark_remove(&m);
                return 1;
            }
            printf("  unmounted %s\n", mnt[i]);
        }
    }
    if (m.drbd[0] && !drbd_is_down(m.drbd)) {
        char *sec[] = { "drbdadm", "secondary", m.drbd, NULL };
        char *down[] = { "drbdadm", "down", m.drbd, NULL };

        rc = mxfs_off_run_bounded(sec, CMD_BOUND_S, out, sizeof(out));
        if (!rc)
            rc = mxfs_off_run_bounded(down, CMD_BOUND_S, out, sizeof(out));
        if (rc) {
            mxfs_off_trim_end(out);
            fprintf(stderr, "mxfs_admin: DRBD %s: %s; %s stays marked offline\n",
                    m.drbd, out, path);
            return 1;
        }
        printf("  DRBD %s Secondary and down on this node; its peer stays Primary\n", m.drbd);
    }
    n = mxfs_mounts_of(st.st_rdev, mnt, opts, MAX_MOUNTS);
    if (n != 0 || (m.drbd[0] && !drbd_is_down(m.drbd))) {
        fprintf(stderr, "mxfs_admin: %s is still %s on this node\n", path,
                n != 0 ? "mounted" : "up in DRBD");
        return 1;
    }
    printf("%s (UUID %s) is offline on this node; mxfs_admin online %s brings it back\n",
           path, m.uuid, path);
    reload_report();
    return 0;
}

/* Bring the resource up, wait for its peer and the resync, and promote it if
 * it was Primary */
static int drbd_back(const struct offline_mark *m)
{
    char cs[64], ds[64], last_ds[64] = "", out[2048];
    char *up[] = { "drbdadm", "up", (char *)m->drbd, NULL };
    char *pri[] = { "drbdadm", "primary", (char *)m->drbd, NULL };
    time_t start = time(NULL), moved = start;
    long oos, last_oos = -2;
    bool linked = false;
    int rc;

    if (drbd_is_down(m->drbd)) {
        rc = mxfs_off_run_bounded(up, CMD_BOUND_S, out, sizeof(out));
        if (rc) {
            mxfs_off_trim_end(out);
            fprintf(stderr, "mxfs_admin: drbdadm up %s: %s\n", m->drbd, out);
            return -1;
        }
    }
    for (;;) {
        mxfs_off_drbd_query("cstate", m->drbd, cs, sizeof(cs));
        mxfs_off_drbd_query("dstate", m->drbd, ds, sizeof(ds));
        if (!strcmp(ds, "UpToDate/UpToDate"))
            break;
        if (!linked) {
            if (cs[0] && strcmp(cs, "WFConnection") && strcmp(cs, "StandAlone") &&
                strcmp(cs, "Unconfigured")) {
                linked = true;
                moved = time(NULL);
            } else if (time(NULL) - start >= DRBD_CONNECT_S) {
                fprintf(stderr, "mxfs_admin: DRBD %s did not connect to its peer in %d s "
                        "(%s %s); a node that comes back takes its data from its peer\n",
                        m->drbd, DRBD_CONNECT_S, cs, ds);
                return -1;
            }
        } else {
            oos = drbd_out_of_sync(m->drbd);
            if (oos != last_oos || strcmp(ds, last_ds)) {
                last_oos = oos;
                snprintf(last_ds, sizeof(last_ds), "%s", ds);
                moved = time(NULL);
            } else if (time(NULL) - moved >= DRBD_STALL_S) {
                fprintf(stderr, "mxfs_admin: DRBD %s's resync moved nothing in %d s "
                        "(%s %s, %ld KiB out of sync)\n", m->drbd, DRBD_STALL_S, cs, ds, oos);
                return -1;
            }
        }
        sleep(1);
    }
    printf("  DRBD %s connected and UpToDate/UpToDate (%ld s)\n", m->drbd,
           (long)(time(NULL) - start));
    if (m->primary) {
        rc = mxfs_off_run_bounded(pri, MODPROBE_BOUND_S, out, sizeof(out));
        if (rc) {
            mxfs_off_trim_end(out);
            fprintf(stderr, "mxfs_admin: drbdadm primary %s: %s\n", m->drbd, out);
            return -1;
        }
        printf("  DRBD %s Primary\n", m->drbd);
    }
    return 0;
}

static int cmd_online(const char *path)
{
    char out[2048], loaded[64] = "", installed[64] = "", unit[192], now[37];
    struct offline_mark m;
    FILE *f;
    int rc;

    if (mark_find(path, &m) < 0) {
        fprintf(stderr, "mxfs_admin: %s was not taken offline on this node (no "
                "marker in %s)\n", path, OFFLINE_DIR);
        return 1;
    }
    /* the module before any DRBD link */
    if (access("/sys/module/mxfs", F_OK)) {
        char *argv[] = { "modprobe", "mxfs", NULL };

        rc = mxfs_off_run_bounded(argv, MODPROBE_BOUND_S, out, sizeof(out));
        if (rc) {
            mxfs_off_trim_end(out);
            fprintf(stderr, "mxfs_admin: modprobe mxfs: %s\n", out);
            return 1;
        }
        printf("  loaded mxfs\n");
    }
    if ((f = fopen("/sys/module/mxfs/version", "r"))) {
        if (fgets(loaded, sizeof(loaded), f))
            mxfs_off_trim_end(loaded);
        fclose(f);
    }
    {
        char *argv[] = { "modinfo", "-F", "version", "mxfs", NULL };

        if (mxfs_off_run_bounded(argv, CMD_BOUND_S, installed, sizeof(installed)) != 0)
            installed[0] = '\0';
        mxfs_off_trim_end(installed);
    }
    if (loaded[0] && installed[0] && strcmp(loaded, installed))
        printf("NOTE: the loaded mxfs is %s and the installed one %s: the new one "
               "loads only once no MXFS volume is mounted here (rmmod mxfs; "
               "modprobe mxfs)\n", loaded, installed);
    if (m.drbd[0] && drbd_back(&m) < 0) {
        fprintf(stderr, "mxfs_admin: %s stays marked offline\n", path);
        return 1;
    }
    if (m.mount[0]) {
        char *argv[] = { "mount", "-t", "mxfs", "-o", m.options, m.device, m.mount, NULL };

        rc = mxfs_off_run_bounded(argv, MOUNT_BOUND_S, out, sizeof(out));
        if (rc) {
            mxfs_off_trim_end(out);
            fprintf(stderr, "mxfs_admin: mount %s on %s: %s%s; %s stays marked offline\n",
                    m.device, m.mount, rc == 124 ? "no answer in 300 s" : out,
                    rc == 124 ? "" : " (the reason is in the kernel log: dmesg | grep mxfs)",
                    path);
            return 1;
        }
        printf("  mounted %s on %s\n", m.device, m.mount);
    }
    mark_remove(&m);
    snprintf(unit, sizeof(unit), "mxfs-drbd@%s.service", m.drbd);
    if (m.unit) {
        /* its boot finds the volume mounted and only reports it ready */
        char *argv[] = { "systemctl", "start", unit, NULL };

        rc = mxfs_off_run_bounded(argv, CMD_BOUND_S, out, sizeof(out));
        if (rc)
            fprintf(stderr, "mxfs_admin: systemctl start %s: rc=%d %s\n", unit, rc, out);
        else
            printf("  started %s\n", unit);
    }
    /* the volume the device holds now, which is not the one the marker names
     * when the device was formatted again while it was offline */
    if (uuid_quiet(m.device, now) < 0)
        snprintf(now, sizeof(now), "%s", m.uuid);
    else if (strcmp(now, m.uuid))
        printf("NOTE: %s held the volume with UUID %s when it was taken offline; it "
               "now holds another volume\n", path, m.uuid);
    printf("%s (UUID %s) is online on this node%s%s (mxfs %s)\n", path, now,
           m.mount[0] ? ", mounted on " : "", m.mount, loaded[0] ? loaded : "?");
    return 0;
}

static void usage(void)
{
    fprintf(stderr,
        "Usage: mxfs_admin [-liuV] [-L label] [-c name] [-O dirshard] DEVICE\n"
        "       mxfs_admin offline DEVICE\n"
        "       mxfs_admin online DEVICE\n"
        "\n"
        "offline takes the volume out of service on this node while the other\n"
        "nodes keep it: it unmounts it here and, on DRBD, steps this node down\n"
        "to Secondary and takes the resource down here.  Nothing mounts it here\n"
        "again (the Proxmox storage, the DRBD boot) until online, which brings\n"
        "DRBD back, resyncs, promotes and mounts it as it was.  Between the two,\n"
        "with every volume offline, the module can be reloaded.\n"
        "\n"
        "Show or change MXFS filesystem parameters.  Changes are refused\n"
        "unless no node can write the device (all nodes unmounted, no\n"
        "heartbeat advancing, no SCSI-PR registrant).\n"
        "\n"
        "  -l          print the label\n"
        "  -L LABEL    set the label (at most 12 bytes; -- clears it)\n"
        "  -u          print the UUID\n"
        "  -c NAME     set the cluster name; every mount must then pass\n"
        "              -o cluster=NAME.  -c \"\" clears it\n"
        "  -O dirshard make directory sharding available (experimental)\n"
        "  -i          print every MXFS setting\n"
        "  -e          print the volume's ID_FS_* properties for udev\n"
        "              (exits 1, silently, on anything that is not MXFS)\n"
        "  -V          print the version and exit\n");
}

int main(int argc, char *argv[])
{
    struct admin_dev d;
    const char *label = NULL, *cluster = NULL;
    bool show_label = false, show_uuid = false, show_info = false;
    bool dirshard_on = false, change;
    int opt, rc = 0;

    /* -e stands alone: udev's import, no other option, no diagnostics */
    if (argc == 3 && !strcmp(argv[1], "-e"))
        return probe_export(argv[2]);
    if (argc == 3 && !strcmp(argv[1], "offline"))
        return cmd_offline(argv[2]);
    if (argc == 3 && !strcmp(argv[1], "online"))
        return cmd_online(argv[2]);

    while ((opt = getopt(argc, argv, "liuVL:c:O:")) != -1) {
        switch (opt) {
        case 'l': show_label = true; break;
        case 'i': show_info = true; break;
        case 'u': show_uuid = true; break;
        case 'L': label = optarg; break;
        case 'c': cluster = optarg; break;
        case 'O':
            if (strcmp(optarg, "dirshard") && strcmp(optarg, "dirshard=1")) {
                fprintf(stderr, "mxfs_admin: -O knows only 'dirshard'\n");
                return 1;
            }
            dirshard_on = true;
            break;
        case 'V':
            printf("mxfs_admin version %s\n", MXFS_ADMIN_VERSION);
            return 0;
        default:
            usage();
            return 1;
        }
    }
    if (optind != argc - 1 ||
        !(show_label || show_uuid || show_info || label || cluster ||
          dirshard_on)) {
        usage();
        return 1;
    }
    change = label || cluster || dirshard_on;

    if (dev_open(&d, argv[optind], change) < 0)
        return 1;
    if (change && dev_prove_offline(&d) < 0) {
        close(d.fd);
        return 1;
    }
    if (label && set_label(&d, label) < 0)
        rc = 1;
    if (!rc && cluster && set_cluster_name(&d, cluster) < 0)
        rc = 1;
    if (!rc && dirshard_on && set_dirshard_on(&d) < 0)
        rc = 1;
    if (show_label && !show_info)
        print_label(&d);
    if (show_uuid && !show_info)
        print_uuid(&d);
    if (show_info)
        print_info(&d);
    if (admin_claim.held && mxfs_off_claim_release(&admin_claim) < 0)
        rc = 1;
    if (admin_claim_refused)
        fprintf(stderr, "mxfs_admin: refused: the volume could not be claimed for an "
                "offline change (see above)\n");
    close(d.fd);
    return rc;
}
