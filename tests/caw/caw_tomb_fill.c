/*
 * caw_tomb_fill — fill a freshly formatted MXFS volume's CAW lock table with
 * one tombstone in EVERY slot, each for an inode resource that hashes to
 * exactly that slot.
 *
 * Why: a long-lived volume's table ends up all tombstones (a released slot is
 * never made never-used again; an 8-node tree copy left 65,487 of 65,536), and
 * reaching that state by real workload takes ~65,536 distinct locked inodes
 * and tens of minutes.  This produces the end state directly, for measuring
 * what a lock lookup costs on it (tests/caw_saturated_create_cost.sh).
 *
 * Every tombstone sits at its own home slot, displacement 0, so the table is
 * valid for a volume that keeps probe bounds (MXFS_FORMAT_F_PROBEBOUND, every
 * bound 0) and for one that does not; it has no never-used slot at all, which
 * is the worst case for a walk that runs to one.  The resources are inode
 * numbers from 2^62 up, which no real inode of the volume has, so nothing ever
 * re-claims them as the same resource; a claim recycles them as a different
 * resource, as it does any tombstone.
 *
 * Refuses unless every lock record reads never-used (all-zero magic): that
 * holds only on a volume just formatted and not mounted since, which is the
 * only kind this may write.  Reads and writes with O_DIRECT.
 *
 * Usage: caw_tomb_fill <device>
 * Build: gcc -O2 -Wall -I include -o tests/caw/caw_tomb_fill tests/caw/caw_tomb_fill.c
 *
 * SPDX-License-Identifier: GPL-2.0
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <fcntl.h>
#include <errno.h>
#include <stdint.h>
#include <sys/ioctl.h>
#include <linux/fs.h>

#include <mxfs/mxfs_super.h>

#define RECORD_SIZE     512
#define CAW_MAX_SLOTS   65536u
#define HB_SLOTS        64
#define TOMB_MAGIC      0x4D58444Cu     /* "MXDL" */
#define LTYPE_INODE     1
#define BATCH           256             /* records per read/write */

/* Mirrors struct mxfs_resource_id (include/mxfs/mxfs_common.h). */
struct resid {
    uint64_t volume;
    uint64_t ino;
    uint64_t offset;
    uint32_t ag_number;
    uint8_t  type;
    uint8_t  pad[3];
};

/* Mirrors struct mxfs_caw_lock_slot (dlm/dlm_caw.h), as tools/caw_slotdump.c does. */
struct caw_slot {
    uint32_t magic;
    uint32_t generation;
    struct resid resource;
    uint64_t holders_ex, holders_pw, holders_pr, holders_cw, holders_cr;
    uint64_t waiters;
    uint8_t  granted_mode, waiter_mode, revoke, pad0;
    uint32_t ex_grant_streak;
    uint64_t last_modified_ms;
    uint64_t yield_to;
    uint64_t yield_set_ms;
    uint64_t waiters_ex;
    uint32_t dir_epoch;
    uint8_t  last_ex_slot;
    uint8_t  pad3[3];
    uint64_t dir_block0_fsb;
    uint32_t dir_block0_gen;
    uint32_t pad4;
    uint64_t open_holders;
    uint64_t ex_grant_epoch;
    uint64_t resource_lineage;
    uint32_t probe_bound;
    uint8_t  claim_pending;     /* claimer's node slot + 1 until confirmed */
    uint8_t  reserved[331];
};
_Static_assert(sizeof(struct caw_slot) == RECORD_SIZE, "caw_slot layout drifted from 512 bytes");

/* resource_hash_raw (dlm/dlm_shared.c): FNV-1a 32 over the raw resource bytes */
static uint32_t hash_raw(const struct resid *r)
{
    const uint8_t *d = (const uint8_t *)r;
    uint32_t h = 2166136261u;

    for (size_t i = 0; i < sizeof(*r); i++) {
        h ^= d[i];
        h *= 16777619u;
    }
    return h;
}

int main(int argc, char **argv)
{
    if (argc != 2) {
        fprintf(stderr, "usage: %s <device>\n", argv[0]);
        return 2;
    }
    const char *dev = argv[1];
    int fd = open(dev, O_RDWR | O_DIRECT);
    if (fd < 0) {
        fprintf(stderr, "open %s: %s\n", dev, strerror(errno));
        return 1;
    }
    int v = 0;
    if (ioctl(fd, BLKSSZGET, &v) < 0 || v < 512 || v > (int)MXFS_LBS_MAX || (v & (v - 1))) {
        fprintf(stderr, "%s: no usable logical block size\n", dev);
        return 1;
    }
    uint32_t lbs = (uint32_t)v;

    uint8_t *sbuf, *buf;
    if (posix_memalign((void **)&sbuf, 4096, MXFS_SUPER_SIZE) ||
        posix_memalign((void **)&buf, 4096, (size_t)BATCH * lbs)) {
        fprintf(stderr, "out of memory\n");
        return 1;
    }
    if (pread(fd, sbuf, MXFS_SUPER_SIZE, 0) != MXFS_SUPER_SIZE) {
        fprintf(stderr, "read super: %s\n", strerror(errno));
        return 1;
    }
    struct mxfs_ondisk_super *sb = (struct mxfs_ondisk_super *)sbuf;
    if (sb->magic != MXFS_FORMAT_MAGIC || mxfs_super_lbs(sb) != lbs) {
        fprintf(stderr, "%s: not an MXFS volume for %u-byte blocks\n", dev, lbs);
        return 1;
    }
    uint64_t vid = 0xcbf29ce484222325ULL;     /* FNV-1a 64 over fs_uuid */
    for (int i = 0; i < 16; i++) {
        vid ^= sb->fs_uuid[i];
        vid *= 0x100000001b3ULL;
    }
    uint64_t dloff = sb->disklock_offset;
    uint64_t table_off = dloff + (uint64_t)HB_SLOTS * RECORD_SIZE;
    uint64_t phys0 = mxfs_rec_phys(dloff, table_off, lbs);
    if (mxfs_rec_phys(dloff, table_off + RECORD_SIZE, lbs) != phys0 + lbs) {
        fprintf(stderr, "lock records are not one block apart; refusing\n");
        return 1;
    }

    /* every record never-used, or nothing is written */
    for (uint32_t s = 0; s < CAW_MAX_SLOTS; s += BATCH) {
        if (pread(fd, buf, (size_t)BATCH * lbs, phys0 + (uint64_t)s * lbs) != (ssize_t)BATCH * lbs) {
            fprintf(stderr, "read lock records %u..: %s\n", s, strerror(errno));
            return 1;
        }
        for (uint32_t j = 0; j < BATCH; j++) {
            uint32_t magic;

            memcpy(&magic, buf + (size_t)j * lbs, sizeof(magic));
            if (magic != 0) {
                fprintf(stderr, "lock record %u is in use (magic 0x%08x): only a volume just "
                        "formatted and never mounted may be filled\n", s + j, magic);
                return 1;
            }
        }
    }

    /* one inode resource per home slot */
    uint64_t *ino_of = calloc(CAW_MAX_SLOTS, sizeof(*ino_of));
    if (!ino_of) {
        fprintf(stderr, "out of memory\n");
        return 1;
    }
    uint32_t filled = 0;
    uint64_t tries = 0;
    struct resid r;
    memset(&r, 0, sizeof(r));
    r.volume = vid;
    r.type = LTYPE_INODE;
    for (uint64_t ino = 1ULL << 62; filled < CAW_MAX_SLOTS; ino++, tries++) {
        r.ino = ino;
        uint32_t home = hash_raw(&r) % CAW_MAX_SLOTS;
        if (!ino_of[home]) {
            ino_of[home] = ino;
            filled++;
        }
    }

    uint64_t lineage = 0x5eed000000000001ULL;
    for (uint32_t s = 0; s < CAW_MAX_SLOTS; s += BATCH) {
        memset(buf, 0, (size_t)BATCH * lbs);
        for (uint32_t j = 0; j < BATCH; j++) {
            struct caw_slot t;

            memset(&t, 0, sizeof(t));
            t.magic = TOMB_MAGIC;
            t.generation = 2;
            t.resource = r;
            t.resource.ino = ino_of[s + j];
            t.last_ex_slot = 0xFF;
            t.ex_grant_epoch = 1;
            t.resource_lineage = lineage++;
            t.probe_bound = 0;
            memcpy(buf + (size_t)j * lbs, &t, sizeof(t));
        }
        if (pwrite(fd, buf, (size_t)BATCH * lbs, phys0 + (uint64_t)s * lbs) != (ssize_t)BATCH * lbs) {
            fprintf(stderr, "write lock records %u..: %s\n", s, strerror(errno));
            return 1;
        }
    }
    if (fsync(fd) < 0) {
        fprintf(stderr, "fsync: %s\n", strerror(errno));
        return 1;
    }
    printf("FILLED tomb=%u hash_tries=%llu volume_id=0x%016llx lbs=%u\n",
           CAW_MAX_SLOTS, (unsigned long long)tries, (unsigned long long)vid, lbs);
    close(fd);
    return 0;
}
