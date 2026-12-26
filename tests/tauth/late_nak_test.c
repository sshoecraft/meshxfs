// SPDX-License-Identifier: GPL-2.0
/*
 * late_nak_test — D-2TCP-RENAME-OF-OWN-JUST-CREATED-FILE-RETURNS-ENOENT, in usermode.
 *
 * Rig shape (lapq_pfa1 lap 6, 2/net/mesh/direct, module BD3E005E403879D0AB86704, kept kmsg of
 * /mxfs/evidence/noino_reclaim/20261128T195732Z_2-net-mesh-direct_fix_h0_test9-test10): B's EX
 * upgrade on the soak's directory was refused with EDEADLK while B's inode layer held NL (its own
 * PR release was still being retired at the master), so B sent the orphan NAK -- the gen-0
 * unconditional LOCK_RELEASE, which names no grant (mxfs_dlm_release_orphan_if_unheld) -- and
 * retried.  Its retry was granted EX gen 156; one ledger commit later the master retired gen 156
 * and promoted its own EX (gen 158) while B still used 156.  Both nodes wrote the directory block
 * under concurrent EX grants and the entry B had just created was lost on disk.
 *
 * The transport does not order messages: NET2 delivers on receipt with no reorder hold and is
 * at-least-once (dlm/net2_ctx.h, struct net2_dir_rx), and the master's ledger prepare can hold a
 * release past the commit of a grant decided after it.  A release that names no grant is applied
 * to whatever grant of its sender the master's table holds when it is decided.
 *
 * H-NAK-OVERTAKE: a NAK the master decides after the sender's NEXT acquisition was granted retires
 * that live grant and promotes a conflicting waiter.
 * Falsifier: phase 1's late NAK leaves B's grant in A's table and A's EX is not granted.
 *
 * Harness: two nodes, A the bootstrap (lowest slot), B; R1 and R2 inode resources mastered by A.
 *   1  B holds nothing on R1 and sends the NAK; A's transport parks it (hold_releases).  B then
 *      takes EX on R1 and A grants it.  The parked NAK is delivered.  B's grant must still be in
 *      A's table, and A's own EX on R1 must not be granted while B holds EX.
 *   2  The control, what the NAK exists for: B takes EX on R2, then B's mirror of that grant is
 *      removed with no release (the mirror eaten: the master keeps a GRANTED entry nobody holds).
 *      B sends the NAK, delivered at once.  A's table must no longer hold B's EX on R2, and A's
 *      EX on R2 must be granted.
 *   3  The rig's order: B's EX wait on R3 is refused while A holds EX and its acquisition record
 *      is kept; B sends the NAK (parked at A), A releases, B takes EX on R3, the NAK is
 *      delivered.  The NAK must have ended B's record, so B's grant is a fresh acquisition, and
 *      the late NAK must leave it.
 *   4  The rig's whole chain: A and B hold PR on R4; B's upgrade to EX is refused and its request
 *      captured; B's PR mirror is lost (the master keeps B's PR: the "phantom" B's NAK is for); B
 *      sends the NAK (parked at A); A releases, and B's refused acquisition is granted EX by A --
 *      promoted, or a duplicate of its request delivered, as an at-least-once transport may --
 *      with the grant parked at B; the NAK is delivered and retires that grant; A takes EX; B
 *      starts a new wait and the parked grant is delivered into it.  B must not take it.
 *   5  As 4 up to the NAK (parked at A); then A releases and B's new wait is granted EX on R5;
 *      a duplicate of B's refused request reaches A (a re-affirm of B's EX), then the NAK.  B's
 *      grant must survive both.
 * Arms: DL_NAK_FLOOR=0 must fail 1 and 3, DL_NAK_GRANT_REFUSE=0 must fail 4,
 * DL_REAFFIRM_ACQ_FWD=0 must fail 5 (tests/tauth/late_nak_test.sh runs all four).
 * A FAIL in 1, 3, 4 or 5 reproduces the rig defect; a FAIL in 2 is a fix that stopped healing phantoms.
 */
#define NNODES 2
#include "dlm_mesh.h"

extern int mxfs_dl_nak_floor;
extern int mxfs_dl_nak_grant_refuse;
extern int mxfs_dl_rel_names;
extern int mxfs_dl_grant_names_wait;
extern int mxfs_dl_reaffirm_acq_fwd;

/* DL_NAK_FLOOR=0 / DL_NAK_GRANT_REFUSE=0 / DL_REAFFIRM_ACQ_FWD=0: that fix part
 * off, as before the fix (a control arm) */
static void knob_from_env(const char *name, int *knob)
{
    const char *v = getenv(name);

    if (v && *v)
        *knob = atoi(v);
}

/* does n's lock table hold a GRANTED entry of `owner` on r at `mode` or stronger? */
static int table_holds(struct vnode *n, const struct mxfs_resource_id *r, mxfs_node_id_t owner,
                       uint8_t mode)
{
    struct mxfs_lock *lk;
    uint32_t i;
    int found = 0;

    mxfs_pal_rwlock_rdlock(n->dlm->table_rwlock);
    for (i = 0; i < n->dlm->bucket_count && !found; i++)
        for (lk = n->dlm->buckets[i]; lk; lk = lk->next)
            if (lk->resource.type == r->type && lk->resource.ino == r->ino &&
                lk->resource.ag_number == r->ag_number && lk->owner == owner &&
                lk->state == MXFS_LSTATE_GRANTED && lk->mode >= mode) {
                found = 1;
                break;
            }
    mxfs_pal_rwlock_unlock(n->dlm->table_rwlock);
    return found;
}

/* how many LOCK_RELEASEs hold_releases has parked at n */
static int held_count(struct vnode *n)
{
    struct vmsg *m;
    int c = 0;

    mxfs_pal_mutex_lock(n->qlock);
    for (m = n->held_rel; m; m = m->next)
        c++;
    mxfs_pal_mutex_unlock(n->qlock);
    return c;
}

/* the parked LOCK_RELEASEs, each through the single-release path as a request worker applies
 * one; returns how many */
static int deliver_held_releases(struct vnode *n)
{
    struct vmsg *m, *list;
    int c = 0;

    mxfs_pal_mutex_lock(n->qlock);
    list = n->held_rel;
    n->held_rel = n->held_rel_tail = NULL;
    mxfs_pal_mutex_unlock(n->qlock);
    while ((m = list) != NULL) {
        const struct mxfs_dlm_lock_release *rel = (const struct mxfs_dlm_lock_release *)m->buf;

        list = m->next;
        mxfs_dlm_process_remote_release(n->dlm, rel->hdr.sender, rel);
        free(m);
        c++;
    }
    return c;
}

/* remove n's own GRANTED mirror of r with no release: what a membership purge or a lost
 * mirror leaves (the master's entry survives, nobody holds it) */
static int eat_mirror(struct vnode *n, const struct mxfs_resource_id *r)
{
    uint32_t b = 0;
    struct mxfs_lock **pp, *lk;
    int eaten = 0;

    mxfs_pal_rwlock_wrlock(n->dlm->table_rwlock);
    for (b = 0; b < n->dlm->bucket_count && !eaten; b++)
        for (pp = &n->dlm->buckets[b]; (lk = *pp) != NULL; pp = &lk->next)
            if (lk->resource.type == r->type && lk->resource.ino == r->ino &&
                lk->resource.ag_number == r->ag_number && lk->owner == n->id &&
                lk->state == MXFS_LSTATE_GRANTED) {
                *pp = lk->next;
                n->dlm->lock_count--;
                mxfs_pal_free(lk);
                eaten = 1;
                break;
            }
    mxfs_pal_rwlock_unlock(n->dlm->table_rwlock);
    return eaten;
}

/* the acq_seq of n's acquisition record for r (any mode), 0 = none */
static uint64_t acq_record_seq(struct vnode *n, const struct mxfs_resource_id *r)
{
    uint64_t seq = 0;
    int i;

    mxfs_pal_spinlock_lock(n->dlm->acq_lock);
    for (i = 0; i < MXFS_DLM_ACQ_SLOTS; i++)
        if (n->dlm->acq[i].in_use && n->dlm->acq[i].resource.type == r->type &&
            n->dlm->acq[i].resource.ino == r->ino &&
            n->dlm->acq[i].resource.ag_number == r->ag_number)
            seq = n->dlm->acq[i].acq_seq;
    mxfs_pal_spinlock_unlock(n->dlm->acq_lock);
    return seq;
}

/* the acquisition name the master n stores on owner's GRANTED entry of r, 0 = none */
static uint64_t entry_acq_seq(struct vnode *n, const struct mxfs_resource_id *r,
                              mxfs_node_id_t owner)
{
    struct mxfs_lock *lk;
    uint64_t seq = 0;
    uint32_t i;

    mxfs_pal_rwlock_rdlock(n->dlm->table_rwlock);
    for (i = 0; i < n->dlm->bucket_count; i++)
        for (lk = n->dlm->buckets[i]; lk; lk = lk->next)
            if (lk->resource.type == r->type && lk->resource.ino == r->ino &&
                lk->resource.ag_number == r->ag_number && lk->owner == owner &&
                lk->state == MXFS_LSTATE_GRANTED)
                seq = lk->acq_seq;
    mxfs_pal_rwlock_unlock(n->dlm->table_rwlock);
    return seq;
}

/* B's transport with a tap: the last LOCK_REQ B sends for cap_res is kept, so
 * the test can deliver a duplicate of it later, as an at-least-once transport
 * may */
static struct mxfs_resource_id cap_res;
static volatile int cap_on;
static unsigned char cap_buf[512];
static size_t cap_len;

static int tap_send(struct mxfs_dlm_ctx *ctx, mxfs_node_id_t target, const void *msg,
                    size_t len)
{
    const struct mxfs_dlm_msg_hdr *hdr = msg;

    if (cap_on && len >= sizeof(struct mxfs_dlm_lock_req) && len <= sizeof(cap_buf) &&
        hdr->type == MXFS_MSG_LOCK_REQ) {
        const struct mxfs_dlm_lock_req *rq = msg;

        if (rq->resource.type == cap_res.type && rq->resource.ino == cap_res.ino &&
            rq->resource.ag_number == cap_res.ag_number) {
            memcpy(cap_buf, msg, len);
            cap_len = len;
        }
    }
    return vsend(ctx, target, msg, len);
}

static int wait_table(struct vnode *n, const struct mxfs_resource_id *r, mxfs_node_id_t owner,
                      uint8_t mode, int want, uint64_t ms)
{
    uint64_t t0 = mxfs_pal_time_ms();

    while (table_holds(n, r, owner, mode) != want && mxfs_pal_time_ms() - t0 < ms)
        mxfs_pal_sleep_ms(5);
    return table_holds(n, r, owner, mode) == want;
}

static int wait_held(struct vnode *n, int want, uint64_t ms)
{
    uint64_t t0 = mxfs_pal_time_ms();

    while (held_count(n) < want && mxfs_pal_time_ms() - t0 < ms)
        mxfs_pal_sleep_ms(2);
    return held_count(n) >= want;
}

int main(void)
{
    struct mxfs_resource_id R1, R2, R3, R4, R5;
    struct vnode *A, *B;
    struct lock_job *j;
    mxfs_node_id_t v2[2];
    uint8_t granted = 0;
    uint64_t x_rec;
    int rc, x_parked, x_granted, x_eaten;

    tl_mktemp("late_nak_test");
    knob_from_env("DL_NAK_FLOOR", &mxfs_dl_nak_floor);
    knob_from_env("DL_NAK_GRANT_REFUSE", &mxfs_dl_nak_grant_refuse);
    knob_from_env("DL_REL_NAMES", &mxfs_dl_rel_names);
    /* a grant older than the wait's first request is refused by its own rule as well, which would hide
     * what this arm turns off */
    if (!mxfs_dl_nak_grant_refuse)
        mxfs_dl_grant_names_wait = 0;
    knob_from_env("DL_REAFFIRM_ACQ_FWD", &mxfs_dl_reaffirm_acq_fwd);
    printf("=== late_nak_test file=%s dl_nak_floor=%d dl_nak_grant_refuse=%d dl_reaffirm_acq_fwd=%d ===\n",
           tl_path, mxfs_dl_nak_floor, mxfs_dl_nak_grant_refuse, mxfs_dl_reaffirm_acq_fwd);
    format_region(base, uuid);
    dev = mxfs_pal_bdev_open(tl_path);
    if (!dev) { perror("bdev_open"); return 2; }
    rc = mxfs_tauth_ledger_open(&probe, dev, base, MXFS_TAUTH_REGION_BYTES, uuid, 99, 9999, 63);
    if (rc) { printf("probe open rc=%d\n", rc); return 2; }

    A = node_up(0, 1000, 5000, 1, 1);
    B = node_up(1, 1000 + 7919, 5001, 2, 1);
    B->dlm->send_cb = tap_send;
    v2[0] = A->id; v2[1] = B->id;
    membership(v2, 2);
    mxfs_pal_sleep_ms(200);
    R1 = res_mastered_by(A, A->id, 100000);
    R2 = res_mastered_by(A, A->id, R1.ino + 1);
    printf("  INFO R1 ino=%llu page=%u, R2 ino=%llu page=%u, both mastered by A\n",
           (unsigned long long)R1.ino, tl_page(&R1), (unsigned long long)R2.ino, tl_page(&R2));

    /* ── 1. a NAK delivered after B's next grant ── */
    CHECK(mxfs_dlm_held_mode(B->dlm, &R1) == MXFS_LOCK_NL, "1 B holds nothing on R1");
    settle(B);
    A->hold_releases = 1;
    rc = mxfs_dlm_release_orphan_if_unheld(B->dlm, &R1);
    x_parked = rc == 0 && wait_held(A, 1, 2000);
    CHECK(x_parked, "1 exposure: B's NAK sent (rc=%d) and parked at A before A decides it", rc);
    rc = lock_sync(B, &R1, MXFS_LOCK_EX, &granted);
    x_granted = rc == 0 && granted == MXFS_LOCK_EX && table_holds(A, &R1, B->id, MXFS_LOCK_EX);
    CHECK(x_granted, "1 exposure: B's EX on R1 granted by A after the NAK was sent (rc=%d)", rc);
    printf("EXPOSURE parked=%d granted=%d\n", x_parked, x_granted);
    CHECK(deliver_held_releases(A) == 1, "1 the parked NAK delivered to A");
    CHECK(table_holds(A, &R1, B->id, MXFS_LOCK_EX),
          "1 A's table still records B's EX on R1 after the late NAK");
    CHECK(mxfs_dlm_held_mode(B->dlm, &R1) == MXFS_LOCK_EX, "1 B's lock layer reads its EX on R1");
    rc = mxfs_dlm_lock_retries(A->dlm, &R1, MXFS_LOCK_EX, 0, &granted, 2);
    printf("  INFO 1 A's EX on R1 while B holds EX: rc=%d granted=%u\n", rc, granted);
    CHECK(rc != 0, "1 A's EX on R1 not granted while B holds EX (rc=%d): no double grant", rc);
    if (rc == 0)
        mxfs_dlm_unlock(A->dlm, &R1);
    mxfs_dlm_unlock(B->dlm, &R1);
    settle(B);

    /* ── 2. the control: a phantom the NAK must still retire ── */
    rc = lock_sync(B, &R2, MXFS_LOCK_EX, &granted);
    CHECK(rc == 0 && table_holds(A, &R2, B->id, MXFS_LOCK_EX),
          "2 B's EX on R2 granted by A (rc=%d)", rc);
    settle(B);
    x_eaten = eat_mirror(B, &R2);
    CHECK(x_eaten && mxfs_dlm_held_mode(B->dlm, &R2) == MXFS_LOCK_NL,
          "2 exposure: B's mirror of its EX on R2 removed with no release (B holds nothing)");
    rc = mxfs_dlm_release_orphan_if_unheld(B->dlm, &R2);
    CHECK(rc == 0, "2 B's NAK on R2 sent (rc=%d)", rc);
    settle(B);
    {
        uint64_t t0 = mxfs_pal_time_ms();

        while (table_holds(A, &R2, B->id, MXFS_LOCK_EX) && mxfs_pal_time_ms() - t0 < 2000)
            mxfs_pal_sleep_ms(5);
    }
    CHECK(!table_holds(A, &R2, B->id, MXFS_LOCK_EX),
          "2 the NAK retired the phantom: A's table no longer records B's EX on R2");
    rc = lock_sync(A, &R2, MXFS_LOCK_EX, &granted);
    CHECK(rc == 0 && granted == MXFS_LOCK_EX, "2 A's EX on R2 granted after the phantom's NAK (rc=%d)",
          rc);
    if (rc == 0)
        mxfs_dlm_unlock(A->dlm, &R2);

    /* ── 3. the rig's order: B's refused wait is still recorded when it sends the NAK ── */
    R3 = res_mastered_by(A, A->id, R2.ino + 1);
    rc = lock_sync(A, &R3, MXFS_LOCK_EX, &granted);
    CHECK(rc == 0, "3 A holds EX on R3 (rc=%d)", rc);
    rc = mxfs_dlm_lock_retries(B->dlm, &R3, MXFS_LOCK_EX, 0, &granted, 0);
    x_rec = acq_record_seq(B, &R3);
    printf("  INFO 3 B's EX on R3 while A holds it: rc=%d; B's acquisition record for R3: acq_seq=%llu\n",
           rc, (unsigned long long)x_rec);
    CHECK(rc != 0 && x_rec != 0,
          "3 exposure: B's wait on R3 refused and its acquisition record kept (acq_seq=%llu)",
          (unsigned long long)x_rec);
    settle(B);
    A->hold_releases = 1;
    rc = mxfs_dlm_release_orphan_if_unheld(B->dlm, &R3);
    CHECK(rc == 0 && wait_held(A, 1, 2000), "3 B's NAK on R3 sent (rc=%d) and parked at A", rc);
    CHECK(acq_record_seq(B, &R3) == 0, "3 the NAK ended B's acquisition record for R3");
    mxfs_dlm_unlock(A->dlm, &R3);
    settle(A);
    rc = lock_sync(B, &R3, MXFS_LOCK_EX, &granted);
    CHECK(rc == 0 && table_holds(A, &R3, B->id, MXFS_LOCK_EX),
          "3 B's EX on R3 granted by A after the NAK (rc=%d)", rc);
    CHECK(entry_acq_seq(A, &R3, B->id) > x_rec,
          "3 B's grant on R3 is a fresh acquisition (entry acq_seq=%llu, refused wait's %llu)",
          (unsigned long long)entry_acq_seq(A, &R3, B->id), (unsigned long long)x_rec);
    CHECK(deliver_held_releases(A) == 1, "3 the parked NAK delivered to A");
    CHECK(table_holds(A, &R3, B->id, MXFS_LOCK_EX),
          "3 A's table still records B's EX on R3 after the late NAK");
    rc = mxfs_dlm_lock_retries(A->dlm, &R3, MXFS_LOCK_EX, 0, &granted, 2);
    CHECK(rc != 0, "3 A's EX on R3 not granted while B holds EX (rc=%d): no double grant", rc);
    if (rc == 0)
        mxfs_dlm_unlock(A->dlm, &R3);
    mxfs_dlm_unlock(B->dlm, &R3);
    settle(B);

    /* ── 4. the rig's whole chain: a grant for the refused acquisition reaches B's new wait ── */
    R4 = res_mastered_by(A, A->id, R3.ino + 1);
    rc = lock_sync(A, &R4, MXFS_LOCK_PR, &granted);
    CHECK(rc == 0, "4 A holds PR on R4 (rc=%d)", rc);
    rc = lock_sync(B, &R4, MXFS_LOCK_PR, &granted);
    CHECK(rc == 0 && table_holds(A, &R4, B->id, MXFS_LOCK_PR), "4 B holds PR on R4 (rc=%d)", rc);
    settle(B);
    cap_res = R4;
    cap_len = 0;
    cap_on = 1;
    rc = mxfs_dlm_lock_retries(B->dlm, &R4, MXFS_LOCK_EX, 0, &granted, 0);
    cap_on = 0;
    printf("  INFO 4 B's PR->EX upgrade on R4 while A holds PR: rc=%d captured_req=%zu\n", rc, cap_len);
    CHECK(rc != 0 && cap_len > 0, "4 exposure: B's EX on R4 refused and its request captured (rc=%d)", rc);
    x_eaten = eat_mirror(B, &R4);
    CHECK(x_eaten && mxfs_dlm_held_mode(B->dlm, &R4) == MXFS_LOCK_NL &&
          table_holds(A, &R4, B->id, MXFS_LOCK_PR),
          "4 exposure: B's PR mirror gone, A's table still records B's PR (the phantom)");
    settle(B);
    A->hold_releases = 1;
    rc = mxfs_dlm_release_orphan_if_unheld(B->dlm, &R4);
    CHECK(rc == 0 && wait_held(A, 1, 2000), "4 B's NAK on R4 sent (rc=%d) and parked at A", rc);
    B->hold_grants = 1;
    mxfs_dlm_unlock(A->dlm, &R4);
    if (!wait_table(A, &R4, B->id, MXFS_LOCK_EX, 1, 500)) {
        /* nothing of B's refused attempt was queued: deliver a duplicate of it */
        vsend(B->dlm, A->id, cap_buf, cap_len);
    }
    x_granted = wait_table(A, &R4, B->id, MXFS_LOCK_EX, 1, 3000);
    {
        uint64_t t0 = mxfs_pal_time_ms();

        while (!B->held_gr && mxfs_pal_time_ms() - t0 < 2000)
            mxfs_pal_sleep_ms(5);
    }
    CHECK(x_granted && B->held_gr != NULL,
          "4 exposure: A granted B EX on R4 for the refused acquisition, the grant parked at B");
    CHECK(deliver_held_releases(A) == 1, "4 the parked NAK delivered to A");
    CHECK(!table_holds(A, &R4, B->id, MXFS_LOCK_EX),
          "4 the NAK retired the refused acquisition's grant (its acq_seq is below the floor)");
    rc = lock_sync(A, &R4, MXFS_LOCK_EX, &granted);
    CHECK(rc == 0, "4 A holds EX on R4 (rc=%d)", rc);
    j = lock_async(B, &R4, MXFS_LOCK_EX, 2);
    mxfs_pal_sleep_ms(300);
    CHECK(release_held_grants(B) == 1, "4 the parked grant delivered to B during its new wait");
    lock_wait(j, 8000);
    printf("  INFO 4 B's new wait on R4 while A holds EX: done=%d rc=%d granted=%u held=%u\n",
           j->done, j->rc, j->granted, mxfs_dlm_held_mode(B->dlm, &R4));
    CHECK(j->done && j->rc != 0,
          "4 B's new wait did not take the refused acquisition's grant (rc=%d): no double grant",
          j->rc);
    CHECK(mxfs_dlm_held_mode(B->dlm, &R4) != MXFS_LOCK_EX, "4 B does not hold EX on R4 while A does");
    if (j->done && j->rc == 0)
        mxfs_dlm_unlock(B->dlm, &R4);
    lock_finish(j);
    mxfs_dlm_unlock(A->dlm, &R4);
    settle(A);

    /* ── 5. a stale duplicate of the refused request re-affirms B's fresh grant ── */
    R5 = res_mastered_by(A, A->id, R4.ino + 1);
    rc = lock_sync(A, &R5, MXFS_LOCK_PR, &granted);
    CHECK(rc == 0, "5 A holds PR on R5 (rc=%d)", rc);
    rc = lock_sync(B, &R5, MXFS_LOCK_PR, &granted);
    CHECK(rc == 0, "5 B holds PR on R5 (rc=%d)", rc);
    settle(B);
    cap_res = R5;
    cap_len = 0;
    cap_on = 1;
    rc = mxfs_dlm_lock_retries(B->dlm, &R5, MXFS_LOCK_EX, 0, &granted, 0);
    cap_on = 0;
    CHECK(rc != 0 && cap_len > 0, "5 exposure: B's EX on R5 refused and its request captured (rc=%d)", rc);
    CHECK(eat_mirror(B, &R5), "5 exposure: B's PR mirror gone (the master keeps B's PR)");
    settle(B);
    A->hold_releases = 1;
    rc = mxfs_dlm_release_orphan_if_unheld(B->dlm, &R5);
    CHECK(rc == 0 && wait_held(A, 1, 2000), "5 B's NAK on R5 sent (rc=%d) and parked at A", rc);
    mxfs_dlm_unlock(A->dlm, &R5);
    settle(A);
    rc = lock_sync(B, &R5, MXFS_LOCK_EX, &granted);
    CHECK(rc == 0 && table_holds(A, &R5, B->id, MXFS_LOCK_EX),
          "5 B's new wait granted EX on R5 (rc=%d)", rc);
    x_rec = entry_acq_seq(A, &R5, B->id);
    vsend(B->dlm, A->id, cap_buf, cap_len);        /* the stale duplicate */
    mxfs_pal_sleep_ms(300);
    printf("  INFO 5 A's entry of B's EX on R5: acq_seq %llu before the duplicate, %llu after\n",
           (unsigned long long)x_rec, (unsigned long long)entry_acq_seq(A, &R5, B->id));
    CHECK(deliver_held_releases(A) == 1, "5 the parked NAK delivered to A");
    CHECK(table_holds(A, &R5, B->id, MXFS_LOCK_EX),
          "5 A's table still records B's EX on R5 after the duplicate and the late NAK");
    CHECK(mxfs_dlm_held_mode(B->dlm, &R5) == MXFS_LOCK_EX, "5 B's lock layer reads its EX on R5");
    rc = mxfs_dlm_lock_retries(A->dlm, &R5, MXFS_LOCK_EX, 0, &granted, 2);
    CHECK(rc != 0, "5 A's EX on R5 not granted while B holds EX (rc=%d): no double grant", rc);
    if (rc == 0)
        mxfs_dlm_unlock(A->dlm, &R5);
    mxfs_dlm_unlock(B->dlm, &R5);
    settle(B);

    mxfs_dlm_release_all(A->dlm);
    mxfs_dlm_release_all(B->dlm);
    node_down(B);
    node_down(A);
    mxfs_tauth_ledger_close(&probe);
    mxfs_pal_bdev_close(dev);
    unlink(tl_path);
    printf("=== late_nak_test RESULT %s fails=%d ===\n", tl_fails ? "FAIL" : "PASS", tl_fails);
    return tl_fails ? 1 : 0;
}
