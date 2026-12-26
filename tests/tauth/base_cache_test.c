// SPDX-License-Identifier: GPL-2.0
/*
 * base_cache_test — the TCP ledger store's base cache (tauth_base_cache,
 * dlm/tauth_store.c mxfs_tauth_page_write_entry) against a temp file through
 * the usermode PAL, two store instances on one region: A (the cache on, the
 * page's writer) and B (another writer of the same page: a takeover, a peer, a
 * recovery).  Built and run by tests/tauth/run_base_cache_test.sh.
 * (D-2TCP-NOINO-SOAK-OPS-STALL-OVER-30S-WITH-LOCK-TIMEOUTS-ON-THE-SHARED-DIR;
 * the cases answer the fresh-context review kept at
 * /mxfs/evidence/review_tauth_base_read_elision_20261120.txt.)
 *
 *   1 fill      an entry transition that reads back exactly fills A's entry
 *   2 hit       the next entry transition derived from it makes no base read
 *               (one read: the readback) and lands seq+1 on the other copy
 *   3 foreign1  B commits once since A's last: A's cached transition of its
 *               stale image is refused -ESTALE and B's commit stands
 *   4 refill    A re-reads, commits (full path, fills), and hits again
 *   5 foreign2  B commits twice (both copies changed): A refused, B stands
 *   6 ticket    a live foreign ticket on the spare: A's cached transition
 *               answers -EBUSY (the read path's refusal), nothing written
 *   7 drop      a commit through the read path (mxfs_tauth_page_write) ends
 *               A's entry: the next entry transition reads
 *   8 refresh   after tauth_base_cache_refresh (16) cached transitions the
 *               next one reads the platter (22 reads over 20 transitions)
 *   9 repair    a repair commit (no valid copy) never fills: its new copy is
 *               not the truth
 *  10 seq       every transition's seq is the platter's truth + 1; an
 *               independent reader sees A's last image after every hit
 */
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "dlm/tauth_store.h"

static const char *path;
static int fails;

#define CHECK(cond, ...) do { if (cond) { printf("  PASS " __VA_ARGS__); printf("\n"); } \
    else { printf("  FAIL " __VA_ARGS__); printf("\n"); fails++; } } while (0)

static uint32_t crc(uint32_t s, const void *d, size_t n) { return mxfs_pal_crc32c(s, d, n); }

/* `base` base reads plus one readback per transition, exactly */
static int reads_ok(uint64_t d, uint64_t base, uint64_t commits)
{
    return d == base + commits;
}

static void raw_write(uint64_t off, const void *buf, size_t len)
{
    int fd = open(path, O_WRONLY);
    if (fd < 0 || pwrite(fd, buf, len, off) != (ssize_t)len) { perror("raw_write"); exit(2); }
    fsync(fd); close(fd);
}

static void raw_read(uint64_t off, void *buf, size_t len)
{
    int fd = open(path, O_RDONLY);
    if (fd < 0 || pread(fd, buf, len, off) != (ssize_t)len) { perror("raw_read"); exit(2); }
    close(fd);
}

static void format_region(uint64_t base, const uint8_t uuid[16])
{
    struct mxfs_tauth_region_hdr *rh = calloc(1, sizeof(*rh));
    struct mxfs_tauth_page *pg = calloc(1, sizeof(*pg));
    uint32_t fs_gen = mxfs_tauth_fs_gen(uuid);
    uint32_t p;
    int fd = open(path, O_WRONLY);

    if (fd < 0 || ftruncate(fd, base + MXFS_TAUTH_REGION_BYTES) < 0) { perror("truncate"); exit(2); }
    close(fd);
    mxfs_tauth_region_init(rh, fs_gen, uuid, MXFS_TAUTH_NPAGES, 0x5eed0000c0ffee11ULL, 1000, crc);
    raw_write(base + mxfs_tauth_hdr_off(0), rh, sizeof(*rh));
    for (p = 0; p < MXFS_TAUTH_NPAGES; p++) {
        mxfs_tauth_page_init_empty(pg, p, fs_gen, uuid, 1, 1000, crc);
        raw_write(base + mxfs_tauth_page_off(MXFS_TAUTH_NPAGES, p, 0), pg, sizeof(*pg));
    }
    free(rh); free(pg);
}

static int open_store(struct mxfs_tauth_store *s, mxfs_bdev_t *dev, uint64_t base,
                      const uint8_t uuid[16], uint32_t node, int cache)
{
    int rc = mxfs_tauth_store_open(s, dev, base, MXFS_TAUTH_REGION_BYTES, uuid, node, 0x1000 + node);

    if (rc)
        return rc;
    s->span_commit = true;      /* the one-swap path the cache serves */
    if (cache)
        s->pcache = calloc(s->npages, sizeof(*s->pcache));
    return 0;
}

int main(void)
{
    static const uint8_t uuid[16] = {1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16};
    const uint64_t base = 65536;
    struct mxfs_tauth_store A, B;
    struct mxfs_tauth_page *pa = calloc(1, sizeof(*pa)), *pb = calloc(1, sizeof(*pb));
    struct mxfs_tauth_page *chk = calloc(1, sizeof(*chk)), *raw = calloc(1, sizeof(*raw));
    mxfs_bdev_t *dev;
    uint32_t P = 777, fs_gen = mxfs_tauth_fs_gen(uuid);
    uint64_t r0, seq0;
    int rc, copy, i, ok;
    char tmpl[] = "/tmp/base_cache_test_XXXXXX";
    int tfd = mkstemp(tmpl);

    if (tfd < 0) { perror("mkstemp"); return 2; }
    close(tfd);
    path = tmpl;
    setenv("MXFS_TAUTH_BASE_CACHE", "1", 1);
    printf("=== base_cache_test file=%s page=%u ===\n", path, P);
    format_region(base, uuid);
    dev = mxfs_pal_bdev_open(path);
    if (!dev || open_store(&A, dev, base, uuid, 7, 1) || open_store(&B, dev, base, uuid, 8, 0)) {
        printf("RESULT FAIL setup\n");
        return 2;
    }

    /* 1 fill */
    rc = mxfs_tauth_page_read(&A, P, pa, &copy);
    pa->ent[1].state = MXFS_TAUTH_ST_ACTIVE; pa->ent[1].grant_seq64 = 1;
    rc |= mxfs_tauth_page_write_entry(&A, pa, 5, 9);
    CHECK(rc == 0 && A.pcache[P] != NULL && mxfs_atomic32_get(&A.pcache_n) == 1,
          "1 an exact entry transition fills the entry: rc=%d seq=%llu", rc, (unsigned long long)pa->hdr.seq);

    /* 2 hit */
    r0 = A.reads; seq0 = pa->hdr.seq;
    pa->ent[1].grant_seq64 = 2;
    rc = mxfs_tauth_page_write_entry(&A, pa, 5, 9);
    rc |= mxfs_tauth_page_read(&B, P, chk, &copy);
    CHECK(rc == 0 && reads_ok(A.reads - r0, 0, 1) && pa->hdr.seq == seq0 + 1 && chk->hdr.seq == seq0 + 1 &&
          chk->ent[1].grant_seq64 == 2,
          "2 cached transition: reads=+%llu (readback only) seq=%llu platter=%llu grant=%llu",
          (unsigned long long)(A.reads - r0), (unsigned long long)pa->hdr.seq,
          (unsigned long long)chk->hdr.seq, (unsigned long long)chk->ent[1].grant_seq64);

    /* 3 foreign1: B commits once, A's image is stale */
    rc = mxfs_tauth_page_read(&B, P, pb, &copy);
    pb->ent[1].grant_seq64 = 1000;
    rc |= mxfs_tauth_page_write(&B, pb, 5, 9, 0);
    pa->ent[1].grant_seq64 = 3;
    rc |= (mxfs_tauth_page_write_entry(&A, pa, 5, 9) == -ESTALE) ? 0 : 1;
    rc |= mxfs_tauth_page_read(&B, P, chk, &copy);
    CHECK(rc == 0 && chk->ent[1].grant_seq64 == 1000 && chk->hdr.seq == pb->hdr.seq && A.pcache[P] == NULL,
          "3 one foreign commit: A refused -ESTALE, B's commit stands (grant=%llu seq=%llu), entry gone",
          (unsigned long long)chk->ent[1].grant_seq64, (unsigned long long)chk->hdr.seq);

    /* 4 refill and hit again */
    rc = mxfs_tauth_page_read(&A, P, pa, &copy);
    pa->ent[1].grant_seq64 = 4;
    r0 = A.reads;
    rc |= mxfs_tauth_page_write_entry(&A, pa, 5, 9);
    ok = reads_ok(A.reads - r0, 2, 1);
    pa->ent[1].grant_seq64 = 5;
    r0 = A.reads;
    rc |= mxfs_tauth_page_write_entry(&A, pa, 5, 9);
    CHECK(rc == 0 && ok && reads_ok(A.reads - r0, 0, 1), "4 a full transition refills (3 reads), the next hits (1 read)");

    /* 5 foreign2: B commits twice */
    rc = mxfs_tauth_page_read(&B, P, pb, &copy);
    pb->ent[1].grant_seq64 = 2000;
    rc |= mxfs_tauth_page_write(&B, pb, 5, 9, 0);
    pb->ent[1].grant_seq64 = 2001;
    rc |= mxfs_tauth_page_write(&B, pb, 5, 9, 0);
    pa->ent[1].grant_seq64 = 6;
    rc |= (mxfs_tauth_page_write_entry(&A, pa, 5, 9) == -ESTALE) ? 0 : 1;
    rc |= mxfs_tauth_page_read(&B, P, chk, &copy);
    CHECK(rc == 0 && chk->ent[1].grant_seq64 == 2001 && chk->hdr.seq == pb->hdr.seq,
          "5 two foreign commits: A refused -ESTALE, B's second stands (grant=%llu)",
          (unsigned long long)chk->ent[1].grant_seq64);

    /* 6 a live foreign ticket on the spare */
    rc = mxfs_tauth_page_read(&A, P, pa, &copy);
    pa->ent[1].grant_seq64 = 7;
    rc |= mxfs_tauth_page_write_entry(&A, pa, 5, 9);        /* fills; truth = `copy` of the read + 1 */
    rc |= mxfs_tauth_page_read(&B, P, chk, &copy);          /* copy = the truth now */
    {
        struct mxfs_tauth_ticket tk;
        uint64_t spare_off = base + mxfs_tauth_page_off(MXFS_TAUTH_NPAGES, P, copy ? 0 : 1);
        uint64_t truth_seq = chk->hdr.seq;

        raw_read(spare_off, raw, sizeof(*raw));
        memset(&tk, 0, sizeof(tk));
        tk.magic = MXFS_TAUTH_TICKET_MAGIC; tk.version = MXFS_TAUTH_VERSION;
        tk.page_id = P; tk.fs_gen = fs_gen; tk.proposed_seq = truth_seq + 1;
        tk.base_seq = truth_seq; tk.base_nonce = chk->hdr.write_nonce;
        tk.ticket_nonce = 77; tk.writer_node = 99; tk.writer_inc = 1;
        tk.crc32c = mxfs_tauth_ticket_crc(&tk, crc);
        raw_write(spare_off, &tk, sizeof(tk));
        pa->ent[1].grant_seq64 = 8;
        i = mxfs_tauth_page_write_entry(&A, pa, 5, 9);
        rc |= mxfs_tauth_page_read(&B, P, chk, &copy);
        CHECK(rc == 0 && i == -EBUSY && chk->hdr.seq == truth_seq && chk->ent[1].grant_seq64 == 7,
              "6 a live foreign ticket on the spare: A answers %d (-EBUSY), nothing written (seq=%llu)",
              i, (unsigned long long)chk->hdr.seq);
        raw_write(spare_off, raw, sizeof(*raw));            /* the ticket withdrawn */
    }

    /* 7 a read-path commit ends the entry */
    rc = mxfs_tauth_page_read(&A, P, pa, &copy);
    pa->ent[1].grant_seq64 = 9;
    rc |= mxfs_tauth_page_write_entry(&A, pa, 5, 9);        /* fills */
    pa->ent[1].grant_seq64 = 10;
    rc |= mxfs_tauth_page_write(&A, pa, 5, 9, 0);           /* the read path: drops */
    ok = (A.pcache[P] == NULL);
    pa->ent[1].grant_seq64 = 11;
    r0 = A.reads;
    rc |= mxfs_tauth_page_write_entry(&A, pa, 5, 9);
    CHECK(rc == 0 && ok && reads_ok(A.reads - r0, 2, 1), "7 a read-path commit drops the entry; the next entry transition reads");

    /* 8 refresh: the entry above was filled with uses=0; 20 more transitions */
    r0 = A.reads;
    for (i = 0, rc = 0; i < 20; i++) {
        pa->ent[1].grant_seq64 = 100 + i;
        rc |= mxfs_tauth_page_write_entry(&A, pa, 5, 9);
    }
    CHECK(rc == 0 && reads_ok(A.reads - r0, 2, 20), "8 16 cached transitions, then one reads: reads=+%llu over 20 (want 22)",
          (unsigned long long)(A.reads - r0));

    /* 10 an independent reader sees A's last image */
    rc = mxfs_tauth_page_read(&B, P, chk, &copy);
    CHECK(rc == 0 && chk->hdr.seq == pa->hdr.seq && chk->ent[1].grant_seq64 == 119 &&
          chk->hdr.write_nonce == pa->hdr.write_nonce,
          "10 the platter's truth is A's last transition (seq=%llu grant=%llu)",
          (unsigned long long)chk->hdr.seq, (unsigned long long)chk->ent[1].grant_seq64);

    /* 9 repair: both copies destroyed; the repair commit must not fill */
    memset(raw, 0, sizeof(*raw));
    raw_write(base + mxfs_tauth_page_off(MXFS_TAUTH_NPAGES, P, 0), raw, sizeof(*raw));
    raw_write(base + mxfs_tauth_page_off(MXFS_TAUTH_NPAGES, P, 1), raw, sizeof(*raw));
    memset(pa, 0, sizeof(*pa)); pa->hdr.page_id = P;
    for (i = 0; i < (int)MXFS_TAUTH_ENTRIES_PER_PAGE; i++) pa->ent[i].state = MXFS_TAUTH_ST_UNKNOWN;
    rc = mxfs_tauth_page_write_entry(&A, pa, 5, 9);
    CHECK(rc == 0 && A.pcache[P] == NULL && A.repairs >= 1,
          "9 a repair commit (no valid copy) leaves the page uncached (rc=%d repairs=%llu)",
          rc, (unsigned long long)A.repairs);

    mxfs_tauth_store_release(&A);
    unlink(path);
    printf("=== base_cache_test RESULT %s fails=%d ===\n", fails ? "FAIL" : "PASS", fails);
    return fails ? 1 : 0;
}
