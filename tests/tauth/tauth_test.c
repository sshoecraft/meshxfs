// SPDX-License-Identifier: GPL-2.0
/*
 * tauth_test — torn-write recovery for the TCP authority ledger shadow-page
 * store (docs/tcp-authority-ledger.md step 2: "write copy A, kill, verify B
 * wins").  Runs against a temp file through the usermode PAL, i.e. the SAME
 * dlm/tauth_store.c the kernel module links.
 *
 * Cases (every one is an assertion; the process exits non-zero on the first
 * failure and prints a RESULT line per case):
 *   1 format      a freshly formatted region opens, verify = all pages
 *                 exactly one valid copy (A), zero unknown.
 *   2 rmw         write page P twice: seq 1 -> 2 -> 3, copies alternate
 *                 (B, then A), read returns the newest, the other copy still
 *                 validates (never overwrite the only valid copy).
 *   3 torn        write page P with torn_after_bytes=1024 (partial image,
 *                 no flush): the call fails, read STILL returns the previous
 *                 committed image, and the torn copy is not valid.  Then a
 *                 normal write repairs it on that very copy.
 *   4 corrupt-1   flip one byte in the winning copy: read falls back to the
 *                 other copy's older seq (not an error).
 *   5 corrupt-2   destroy both copies: read = -EUCLEAN (UNKNOWN), verify
 *                 reports none=1 and returns -EUCLEAN; a write with the
 *                 caller's content repairs it (repairs counter = 1).
 *   6 identity    a page rewritten with a different fs_gen does not validate
 *                 for this fs (foreign page = not valid, fail closed).
 *   7 ids         seq never regresses across 200 writes on one page; the
 *                 winning copy carries the highest seq.
 *   9 span        with span_commit (the DRBD attachment's store) a commit is
 *                 one swap that writes the whole page to the spare; a writer
 *                 whose base predates another's commit loses that swap and
 *                 writes nothing; a live foreign ticket still refuses it
 *                 (-EBUSY); a span write torn by a crash fails its CRC, the
 *                 other copy stays the truth, and the next commit repairs it.
 *   9e page-swap  on a page_swap_only store (a device of blocks larger than
 *                 the ticket's sector) with tauth_page_swap_batch, a batched
 *                 commit is one one-swap commit per page with its own result
 *                 (a stale page refused alone); with the switch off the batch
 *                 keeps the ticket protocol.
 */
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/stat.h>

#include "dlm/tauth_store.h"

static const char *path;
static int fails;

#define CHECK(cond, ...) do { if (cond) { printf("  PASS " __VA_ARGS__); printf("\n"); } \
    else { printf("  FAIL " __VA_ARGS__); printf("\n"); fails++; } } while (0)

static uint32_t crc(uint32_t s, const void *d, size_t n) { return mxfs_pal_crc32c(s, d, n); }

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

/* mkfs's format, reproduced here byte-for-byte from the shared helpers */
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

int main(int argc, char **argv)
{
    static const uint8_t uuid[16] = {1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16};
    static const uint8_t uuid2[16] = {9,9,9,9,5,6,7,8,9,10,11,12,13,14,15,16};
    const uint64_t base = 65536;   /* pretend envelope offset */
    struct mxfs_tauth_store s;
    struct mxfs_tauth_page *pg = calloc(1, sizeof(*pg)), *raw = calloc(1, sizeof(*raw));
    mxfs_bdev_t *dev;
    uint32_t two, one, none, P = 1234, fs_gen = mxfs_tauth_fs_gen(uuid);
    int rc, copy, i;
    char tmpl[] = "/tmp/tauth_test_XXXXXX";

    (void)argc; (void)argv;
    int tfd = mkstemp(tmpl);
    if (tfd < 0) { perror("mkstemp"); return 2; }
    close(tfd);
    path = tmpl;
    printf("=== tauth_test file=%s npages=%u region=%llu bytes ===\n", path,
           MXFS_TAUTH_NPAGES, (unsigned long long)MXFS_TAUTH_REGION_BYTES);

    /* 1 format */
    format_region(base, uuid);
    dev = mxfs_pal_bdev_open(path);
    if (!dev) { perror("bdev_open"); return 2; }
    rc = mxfs_tauth_store_open(&s, dev, base, MXFS_TAUTH_REGION_BYTES, uuid, 7, 0x1234);
    CHECK(rc == 0, "1 open after format rc=%d", rc);
    rc = mxfs_tauth_store_verify(&s, &two, &one, &none);
    CHECK(rc == 0 && one == MXFS_TAUTH_NPAGES && two == 0 && none == 0,
          "1 verify fresh: rc=%d two=%u one=%u none=%u", rc, two, one, none);
    rc = mxfs_tauth_page_read(&s, P, pg, &copy);
    CHECK(rc == 0 && copy == 0 && pg->hdr.seq == 1 && pg->ent[0].state == MXFS_TAUTH_ST_EMPTY,
          "1 read fresh page: rc=%d copy=%d seq=%llu", rc, copy, (unsigned long long)pg->hdr.seq);

    /* 2 rmw */
    pg->ent[3].state = MXFS_TAUTH_ST_ACTIVE; pg->ent[3].ex_node = 42; pg->ent[3].grant_seq64 = 1;
    rc = mxfs_tauth_page_write(&s, pg, 5, 9, 0);
    CHECK(rc == 0 && pg->hdr.seq == 2, "2 write#1 rc=%d seq=%llu", rc, (unsigned long long)pg->hdr.seq);
    rc = mxfs_tauth_page_read(&s, P, pg, &copy);
    CHECK(rc == 0 && copy == 1 && pg->hdr.seq == 2 && pg->ent[3].ex_node == 42,
          "2 read after write#1: copy=%d seq=%llu owner=%u", copy, (unsigned long long)pg->hdr.seq, pg->ent[3].ex_node);
    raw_read(base + mxfs_tauth_page_off(MXFS_TAUTH_NPAGES, P, 0), raw, sizeof(*raw));
    CHECK(mxfs_tauth_page_valid(raw, P, fs_gen, crc) && raw->hdr.seq == 1,
          "2 copy A untouched (seq 1 still valid)");
    pg->ent[3].grant_seq64 = 2;
    rc = mxfs_tauth_page_write(&s, pg, 5, 9, 0);
    rc |= mxfs_tauth_page_read(&s, P, pg, &copy);
    CHECK(rc == 0 && copy == 0 && pg->hdr.seq == 3 && pg->ent[3].grant_seq64 == 2,
          "2 write#2 alternated to copy A: copy=%d seq=%llu", copy, (unsigned long long)pg->hdr.seq);
    raw_read(base + mxfs_tauth_page_off(MXFS_TAUTH_NPAGES, P, 1), raw, sizeof(*raw));
    CHECK(mxfs_tauth_page_valid(raw, P, fs_gen, crc) && raw->hdr.seq == 2, "2 copy B still valid (seq 2)");

    /* 3 torn — the changed bytes (entry 20, offset 2688) lie BEYOND the
     * 1024-byte tear, so the partial image is header(seq 4)+stale tail:
     * crc must reject it.  (A tear that happens to contain every changed
     * byte is indistinguishable from a complete write, and correctly so.) */
    pg->ent[20].state = MXFS_TAUTH_ST_ACTIVE; pg->ent[20].grant_seq64 = 77;
    rc = mxfs_tauth_page_write(&s, pg, 5, 9, 1024);
    CHECK(rc == -EIO, "3 torn write reports failure rc=%d", rc);
    rc = mxfs_tauth_page_read(&s, P, pg, &copy);
    CHECK(rc == 0 && copy == 0 && pg->hdr.seq == 3 && pg->ent[20].state == MXFS_TAUTH_ST_EMPTY,
          "3 read after torn: previous commit wins (copy=%d seq=%llu ent20.state=%u)", copy,
          (unsigned long long)pg->hdr.seq, pg->ent[20].state);
    raw_read(base + mxfs_tauth_page_off(MXFS_TAUTH_NPAGES, P, 1), raw, sizeof(*raw));
    CHECK(!mxfs_tauth_page_valid(raw, P, fs_gen, crc), "3 torn copy B does not validate");
    CHECK(s.torn_seen >= 1, "3 store counted the torn copy (torn_seen=%llu)", (unsigned long long)s.torn_seen);
    pg->ent[3].grant_seq64 = 3;
    rc = mxfs_tauth_page_write(&s, pg, 5, 9, 0);
    rc |= mxfs_tauth_page_read(&s, P, pg, &copy);
    CHECK(rc == 0 && copy == 1 && pg->hdr.seq == 4 && pg->ent[3].grant_seq64 == 3,
          "3 repair: next write lands on the torn copy B (copy=%d seq=%llu)", copy, (unsigned long long)pg->hdr.seq);

    /* 4 corrupt one byte of the winner (B, seq 4) */
    raw_read(base + mxfs_tauth_page_off(MXFS_TAUTH_NPAGES, P, 1), raw, sizeof(*raw));
    ((uint8_t *)raw)[2000] ^= 0xff;
    raw_write(base + mxfs_tauth_page_off(MXFS_TAUTH_NPAGES, P, 1), raw, sizeof(*raw));
    rc = mxfs_tauth_page_read(&s, P, pg, &copy);
    CHECK(rc == 0 && copy == 0 && pg->hdr.seq == 3, "4 bit-flip in winner: fallback to copy A seq=%llu", (unsigned long long)pg->hdr.seq);

    /* 5 destroy both */
    memset(raw, 0, sizeof(*raw));
    raw_write(base + mxfs_tauth_page_off(MXFS_TAUTH_NPAGES, P, 0), raw, sizeof(*raw));
    rc = mxfs_tauth_page_read(&s, P, pg, &copy);
    CHECK(rc == -EUCLEAN, "5 both copies invalid: read = -EUCLEAN (UNKNOWN) rc=%d", rc);
    rc = mxfs_tauth_store_verify(&s, &two, &one, &none);
    CHECK(rc == -EUCLEAN && none == 1, "5 verify: rc=%d none=%u", rc, none);
    memset(pg, 0, sizeof(*pg)); pg->hdr.page_id = P;
    for (i = 0; i < (int)MXFS_TAUTH_ENTRIES_PER_PAGE; i++) pg->ent[i].state = MXFS_TAUTH_ST_UNKNOWN;
    rc = mxfs_tauth_page_write(&s, pg, 5, 9, 0);
    rc |= mxfs_tauth_page_read(&s, P, pg, &copy);
    CHECK(rc == 0 && pg->hdr.seq == 1 && pg->ent[0].state == MXFS_TAUTH_ST_UNKNOWN && s.repairs == 1,
          "5 repair write with caller content: seq=%llu repairs=%llu", (unsigned long long)pg->hdr.seq, (unsigned long long)s.repairs);
    rc = mxfs_tauth_store_verify(&s, &two, &one, &none);
    CHECK(rc == 0 && none == 0, "5 verify after repair: rc=%d none=%u", rc, none);

    /* 6 foreign identity */
    mxfs_tauth_page_init_empty(raw, P, mxfs_tauth_fs_gen(uuid2), uuid2, 99, 1000, crc);
    raw_write(base + mxfs_tauth_page_off(MXFS_TAUTH_NPAGES, P, 1), raw, sizeof(*raw));
    rc = mxfs_tauth_page_read(&s, P, pg, &copy);
    CHECK(rc == 0 && pg->hdr.seq == 1 && copy == 0, "6 foreign-fs page (seq 99) ignored: seq=%llu copy=%d", (unsigned long long)pg->hdr.seq, copy);

    /* 7 monotonic */
    {
        uint64_t last = pg->hdr.seq;
        int ok = 1;
        for (i = 0; i < 200 && ok; i++) {
            pg->ent[1].grant_seq64 = i;
            if (mxfs_tauth_page_write(&s, pg, 5, 9, 0) || mxfs_tauth_page_read(&s, P, pg, &copy) ||
                pg->hdr.seq != last + 1 || pg->ent[1].grant_seq64 != (uint64_t)i)
                ok = 0;
            last = pg->hdr.seq;
        }
        CHECK(ok && last == 201, "7 200 writes: seq monotonic, final=%llu", (unsigned long long)last);
    }

    /* 9 span: a single commit in ONE swap that compares the spare's sector 0
     * and writes the whole page (span_commit, the DRBD attachment's store) */
    {
        struct mxfs_tauth_page *other = calloc(1, sizeof(*other));
        struct mxfs_tauth_ticket tk;
        struct mxfs_tauth_wslot ws;
        uint64_t w0 = s.writes, last;
        int prev;

        s.span_commit = true;
        rc = mxfs_tauth_page_read(&s, P, pg, &copy);
        last = pg->hdr.seq;
        prev = copy;
        pg->ent[2].state = MXFS_TAUTH_ST_ACTIVE; pg->ent[2].grant_seq64 = 9;
        rc |= mxfs_tauth_page_write(&s, pg, 5, 9, 0);
        rc |= mxfs_tauth_page_read(&s, P, pg, &copy);
        CHECK(rc == 0 && pg->hdr.seq == last + 1 && pg->ent[2].grant_seq64 == 9 && copy != prev &&
              s.span_commits == 1 && s.writes == w0 + 1,
              "9 one-swap commit lands on the spare: seq=%llu copy=%d span=%llu writes=+%llu",
              (unsigned long long)pg->hdr.seq, copy, (unsigned long long)s.span_commits,
              (unsigned long long)(s.writes - w0));
        raw_read(base + mxfs_tauth_page_off(MXFS_TAUTH_NPAGES, P, prev), raw, sizeof(*raw));
        CHECK(mxfs_tauth_page_valid(raw, P, fs_gen, crc) && raw->hdr.seq == last,
              "9 the other copy still holds the previous commit (seq %llu)", (unsigned long long)raw->hdr.seq);

        /* 9b a writer that read its base before another's commit compares
         * the spare's sector 0 as it read it, and loses: nothing written */
        memcpy(other, pg, sizeof(*other));
        rc = mxfs_tauth_page_write_base(&s, other, &ws);
        pg->ent[2].grant_seq64 = 10;
        rc |= mxfs_tauth_page_write(&s, pg, 5, 9, 0);
        other->ent[2].grant_seq64 = 666;
        other->hdr.seq = ws.next;
        other->hdr.crc32c = mxfs_tauth_page_crc(other, crc);
        rc |= mxfs_pal_bdev_compare_and_write_span(dev, ws.off, ws.spare0, other, MXFS_TAUTH_PAGE_BYTES) == -EAGAIN ? 0 : -1;
        rc |= mxfs_tauth_page_read(&s, P, pg, &copy);
        CHECK(rc == 0 && pg->ent[2].grant_seq64 == 10 && pg->hdr.seq == last + 2,
              "9b the late writer's swap miscompares; the first commit stands (seq=%llu grant=%llu)",
              (unsigned long long)pg->hdr.seq, (unsigned long long)pg->ent[2].grant_seq64);

        /* 9c a live ticket of another writer on the spare still refuses it */
        rc = mxfs_tauth_page_write_base(&s, pg, &ws);
        memset(&tk, 0, sizeof(tk));
        tk.magic = MXFS_TAUTH_TICKET_MAGIC; tk.version = MXFS_TAUTH_VERSION;
        tk.page_id = P; tk.fs_gen = fs_gen; tk.proposed_seq = ws.next;
        tk.base_seq = pg->hdr.seq; tk.base_nonce = pg->hdr.write_nonce;
        tk.ticket_nonce = 77; tk.writer_node = 99; tk.writer_inc = 1;
        tk.crc32c = mxfs_tauth_ticket_crc(&tk, crc);
        raw_write(ws.off, &tk, sizeof(tk));
        pg->ent[2].grant_seq64 = 11;
        rc = mxfs_tauth_page_write(&s, pg, 5, 9, 0);
        CHECK(rc == -EBUSY && s.span_commits == 2, "9c a live foreign ticket on the spare: rc=%d span=%llu",
              rc, (unsigned long long)s.span_commits);
        raw_write(ws.off, ws.spare0, sizeof(ws.spare0));

        /* 9d a span write torn by a crash: the copy fails its CRC, the other
         * copy stays the truth, and the next commit lands on the torn copy */
        rc = mxfs_tauth_page_read(&s, P, pg, &copy);
        last = pg->hdr.seq;
        prev = copy;
        rc |= mxfs_tauth_page_write_base(&s, pg, &ws);
        memcpy(other, pg, sizeof(*other));
        other->ent[30].state = MXFS_TAUTH_ST_ACTIVE; other->ent[30].grant_seq64 = 5;
        other->hdr.seq = ws.next;
        other->hdr.crc32c = mxfs_tauth_page_crc(other, crc);
        raw_write(ws.off, other, 1024);     /* header and the first entries only */
        rc |= mxfs_tauth_page_read(&s, P, pg, &copy);
        CHECK(rc == 0 && pg->hdr.seq == last && copy == prev && pg->ent[30].state != MXFS_TAUTH_ST_ACTIVE,
              "9d torn span copy does not validate: the truth stays seq=%llu copy=%d",
              (unsigned long long)pg->hdr.seq, copy);
        pg->ent[2].grant_seq64 = 12;
        rc = mxfs_tauth_page_write(&s, pg, 5, 9, 0);
        rc |= mxfs_tauth_page_read(&s, P, pg, &copy);
        CHECK(rc == 0 && pg->hdr.seq == last + 1 && copy != prev && pg->ent[2].grant_seq64 == 12,
              "9d the next one-swap commit repairs the torn copy (seq=%llu copy=%d)",
              (unsigned long long)pg->hdr.seq, copy);

        /* 9e a batched commit on a page_swap_only store (a device whose block
         * is larger than the ticket's sector): with tauth_page_swap_batch each
         * page is the single commit's one swap, its own result; without it the
         * batch keeps the ticket protocol (which this 512-byte file still
         * serves, so only the span counter tells the two routes apart) */
        {
            struct mxfs_tauth_wreq w[2];
            struct mxfs_tauth_page *q = calloc(1, sizeof(*q));
            uint64_t sp0, seqp, seqq;
            int i;

            s.page_swap_only = true;
            mxfs_tauth_page_swap_batch = 1;
            rc = mxfs_tauth_page_read(&s, P, pg, &copy);
            rc |= mxfs_tauth_page_read(&s, P + 1, q, NULL);   /* formatted in case 1 */
            seqp = pg->hdr.seq;
            seqq = q->hdr.seq;
            pg->ent[3].state = MXFS_TAUTH_ST_ACTIVE; pg->ent[3].grant_seq64 = 41;
            q->ent[3].state = MXFS_TAUTH_ST_ACTIVE; q->ent[3].grant_seq64 = 42;
            w[0].pg = pg; w[0].authority_epoch = 5; w[0].rc = -1;
            w[1].pg = q;  w[1].authority_epoch = 5; w[1].rc = -1;
            sp0 = s.span_commits;
            rc |= mxfs_tauth_page_write_many(&s, w, 2, 9);
            rc |= mxfs_tauth_page_read(&s, P, pg, NULL);
            rc |= mxfs_tauth_page_read(&s, P + 1, q, NULL);
            CHECK(rc == 0 && w[0].rc == 0 && w[1].rc == 0 && s.span_commits == sp0 + 2 &&
                  pg->hdr.seq == seqp + 1 && q->hdr.seq == seqq + 1 &&
                  pg->ent[3].grant_seq64 == 41 && q->ent[3].grant_seq64 == 42,
                  "9e page_swap_only + tauth_page_swap_batch: a 2-page batch is two one-swap commits "
                  "(rc=%d/%d span=+%llu seq=%llu/%llu)", w[0].rc, w[1].rc,
                  (unsigned long long)(s.span_commits - sp0),
                  (unsigned long long)pg->hdr.seq, (unsigned long long)q->hdr.seq);

            /* a stale base in the batch is refused per page, as the single
             * commit refuses it, and the other page still lands */
            memcpy(other, pg, sizeof(*other));
            pg->ent[3].grant_seq64 = 43;
            rc = mxfs_tauth_page_write(&s, pg, 5, 9, 0);    /* moves P past `other` */
            other->ent[3].grant_seq64 = 666;
            q->ent[3].grant_seq64 = 44;
            w[0].pg = other; w[0].rc = -1;
            w[1].pg = q;     w[1].rc = -1;
            rc |= mxfs_tauth_page_write_many(&s, w, 2, 9);
            rc |= mxfs_tauth_page_read(&s, P, pg, NULL);
            rc |= mxfs_tauth_page_read(&s, P + 1, q, NULL);
            CHECK(rc == 0 && w[0].rc == -ESTALE && w[1].rc == 0 &&
                  pg->ent[3].grant_seq64 == 43 && q->ent[3].grant_seq64 == 44,
                  "9e a stale page in the batch is refused alone (rc=%d/%d grant=%llu/%llu)",
                  w[0].rc, w[1].rc, (unsigned long long)pg->ent[3].grant_seq64,
                  (unsigned long long)q->ent[3].grant_seq64);

            /* the control: the switch off keeps the batch's ticket protocol,
             * which a one-swap-only store refuses unless that refusal is off
             * too (this file store is 512-byte, so the protocol can run) */
            mxfs_tauth_page_swap_batch = 0;
            mxfs_tauth_page_ticket_refuse = 0;
            for (i = 0; i < 2; i++)
                w[i].rc = -1;
            pg->ent[3].grant_seq64 = 45;
            q->ent[3].grant_seq64 = 46;
            w[0].pg = pg; w[1].pg = q;
            sp0 = s.span_commits;
            rc = mxfs_tauth_page_write_many(&s, w, 2, 9);
            CHECK(rc == 0 && w[0].rc == 0 && w[1].rc == 0 && s.span_commits == sp0,
                  "9e the switch off: the batch keeps the ticket protocol (rc=%d/%d span=+%llu)",
                  w[0].rc, w[1].rc, (unsigned long long)(s.span_commits - sp0));

            /* the refusal on: the same batch is refused before anything is
             * issued, and the callers' headers come back as they were given */
            mxfs_tauth_page_ticket_refuse = 1;
            for (i = 0; i < 2; i++)
                w[i].rc = -1;
            sp0 = s.span_commits;
            rc = mxfs_tauth_page_write_many(&s, w, 2, 9);
            CHECK(w[0].rc == -EOPNOTSUPP && w[1].rc == -EOPNOTSUPP && s.span_commits == sp0,
                  "9e the refusal on: a one-swap-only store refuses the ticket protocol (rc=%d/%d/%d)",
                  rc, w[0].rc, w[1].rc);
            s.page_swap_only = false;
            free(q);
        }
        s.span_commit = false;
        free(other);
    }
    /* region header: spare copy B invalid + copy A valid => open works; both zero => open fails */
    memset(raw, 0, sizeof(*raw));
    raw_write(base + mxfs_tauth_hdr_off(0), raw, MXFS_TAUTH_PAGE_BYTES);
    rc = mxfs_tauth_store_open(&s, dev, base, MXFS_TAUTH_REGION_BYTES, uuid, 7, 0x1234);
    CHECK(rc == -EUCLEAN, "8 no valid region header: open = -EUCLEAN rc=%d", rc);

    mxfs_pal_bdev_close(dev);
    unlink(path);
    printf("=== tauth_test: fails=%d ===\n", fails);
    return fails ? 1 : 0;
}
