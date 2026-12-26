// SPDX-License-Identifier: GPL-2.0
/*
 * late_release_test.c — can the release of an earlier tenure end the grant a node holds now?
 *
 * A release call returns before the resource's master has acknowledged the release, and the tick
 * sends it again until it has.  The master tells a late release from the tenure it finds by the
 * generation and the grant id.  A membership change makes every master read its entries again from the
 * ledger, which has no generation, and a shared grant has no id (dlm/dlm.c, mxfs_dl_rel_superseded).
 *
 * N releases R, whose master is A; the release is lost on its way.  N asks for R again and is granted.
 * D joins, A stays R's master.  The tick sends the old release again.  Then K asks for R exclusive.
 * K may have it only once N, which was asked for it, has given it up: a grant to K while N holds R is
 * the fault.  Laps, each with the switch on and with it off (the control, which must show the fault):
 *   shared-exclusive   the lost release is a shared tenure's, N now holds R exclusive
 *   shared-shared      the same, N now holds R shared
 *   exclusive-again    both tenures are exclusive and carry one grant id (the master never saw the end)
 *   mode               as shared-exclusive with the master's half alone (dl_rel_superseded=2)
 *
 * And the leftover of a lost release on a page that moves to N itself (mxfs_dl_residue_spares_adopted):
 * N finds its own shared bit on the page, marks the page as read and then releases the bit.  Another
 * task of N asks for R in between and is granted with that bit:
 *   leftover           N keeps the grant its task was given
 *
 * The other ways, each with the switch bit that closes it alone and with that bit off:
 *   order              N's second grant is on its way when A reads its entries again; the tick sends the old
 *                      release before the grant arrives (dl_rel_superseded bit 4)
 *   mark               the lost release said that N has the file open; N's next release says nothing about
 *                      it, and K must still find the mark (bit 8)
 *   ack-exclusive,     A carried the release out and only its acknowledgement was lost; N holds R shared
 *   ack-shared         again under a new record.  The ledger refuses the old release, and A must not drop
 *                      N's entry for it, or N is never asked and nobody gets R any more (bit 2)
 *   leftover-twice     N's exclusive record on a page that moved to N, over a second membership change
 *                      (dl_residue_spares_adopted bit 2)
 *   late-grant         N gives up a wait whose grant is on its way and starts another; K has R by then.  The
 *                      grant must not complete the second wait (dl_grant_names_wait bit 1)
 *   gen-kept           as shared-shared, closed by A alone: the entry it reads again keeps its generation
 *                      (dl_import_keeps_gen, dl_rel_superseded=0)
 *   behind-request     the old release reaches A behind N's new request and after A has read its entries again
 *   moved, moved-look  the page goes to D, which reads N's grant from the ledger; the tick must not send the old
 *                      release there (dl_rel_superseded bit 1 alone, bit 4 alone)
 *   two-askers         two tasks of N ask at once and the second one's request reaches A first.  A's newer grant
 *                      carries the older number; dropped, it leaves N with a release A does not know (bit 2)
 *   cancel-held        a task of N gives up an upgrade A has just granted; N still holds R shared
 *   cancel-shared      two tasks of N wait under one name, one gives up, and the grant arrives for the other
 *                      (both dl_cancel_spares_held)
 *
 * A grant that became part of a later tenure, and a name the master only guessed (mxfs_dl_rel_names bit 2, off = 1):
 *   merged-grant       A's grant to N is late.  R's page moves to D, which affirms N's lock while N is still working
 *                      on A's grant.  N must not give A's grant back over the lock D affirmed
 *   old-name           D reads N's lock from the ledger and meets a late copy of a request N made before it; a late
 *                      statement of N's from that time must not end the lock
 *   adopted-renewed    a grant arrives between two tries of N's wait and is kept for it; A affirms the lock to a second
 *                      copy of the request, so the entry gets a new generation.  N then gives the wait up: the lock must
 *                      go back.  It has no switch: the control is a copy of dlm.c without the call of
 *                      dlm_acq_renew_grant (TAUTH_DLM_C, tests/tauth/shared_objs.sh), where N keeps a lock no task has
 *   kept-taken         a grant is kept for a wait of N; another task of N asks for R and gets an answer of its own, so
 *                      the kept grant and that task's lock are one entry.  The wait is given up: the task's lock stays
 *   kept-while-asking  the same with one task: the answer to its first try arrives as it begins the second one.  The
 *                      control of both is a copy of dlm.c without dlm_own_take and the tests of `unclaimed`
 *   kept-gone          a grant is kept for a try of N that has given up; the lock is given back and that release is lost.
 *                      N must send it again, or K never gets R.  Control: a copy of dlm.c in which the kept grant stays
 *                      with the wait after its entry has gone
 *   fresh-id           A grants N's lock a second time under a new record id (its view changed) while the first grant is
 *                      still on its way.  N takes the first one, is done and gives it back by that grant's id: the record
 *                      must go, or no other node gets R any more.  Control: a copy of dlm.c in which the release's ids
 *                      replace the entry's
 *
 * A master's entry whose page has been elsewhere (mxfs_dl_entry_needs_page, off = 0):
 *   dead-grant         A's commit of K's grant lands while D joins and R's page goes to D.  K gives R up and N takes
 *                      it, both at D.  D leaves and hands the page back before A's view changes.  K asks for R again:
 *                      it must wait for N, and must not be answered from A's old entry for it (bit 1 alone)
 *   dead-grant-sweep, dead-grant-check    the same with bit 2 alone, bit 4 alone
 *
 * late_release_test LAP on|off runs one lap; late_release_test.sh runs them all, each in a process of its
 * own.  Exit 0: every check passed.
 */
#define NNODES 5
#include "dlm_mesh.h"

extern int mxfs_dl_rel_superseded;
extern int mxfs_dl_residue_spares_adopted;
extern int mxfs_dl_grant_names_wait;
extern int mxfs_dl_import_keeps_gen;
extern int mxfs_dl_cancel_spares_held;
extern unsigned long long mxfs_dl_drop_lockreq_ino;
extern unsigned int mxfs_dl_inject_residue_delay_ms;

static mxfs_node_id_t v3[3] = { 1000, 2000, 3000 }, v4[4] = { 1000, 2000, 3000, 4000 };

/* the member that masters r under a view, asked of an engine context of its own */
static mxfs_node_id_t master_under(const mxfs_node_id_t *ids, int n, const struct mxfs_resource_id *r)
{
    static struct mxfs_dlm_ctx *c[2];
    int i = n - 3;

    if (!c[i]) {
        c[i] = mxfs_dlm_create(4242);
        mxfs_dlm_set_ledger_geometry(c[i], MXFS_TAUTH_NPAGES, TL_SEED, MXFS_TAUTH_HASH_VERSION);
        mxfs_dlm_update_active_nodes(c[i], ids, n);
    }
    return mxfs_dlm_resource_master(c[i], r);
}

/* an inode mastered by `three` under {A, N, K} and by `four` once D has joined */
static struct mxfs_resource_id pick(mxfs_node_id_t three, mxfs_node_id_t four, uint64_t from)
{
    struct mxfs_resource_id r;

    memset(&r, 0, sizeof(r));
    r.type = MXFS_LTYPE_INODE;
    for (r.ino = from; master_under(v3, 3, &r) != three || master_under(v4, 4, &r) != four; r.ino++)
        ;
    return r;
}

/* the next inode on the page of `r` */
static struct mxfs_resource_id same_page(const struct mxfs_resource_id *r)
{
    struct mxfs_resource_id s = *r;

    for (s.ino++; tl_page(&s) != tl_page(r); s.ino++)
        ;
    return s;
}

/* the LOCK_RELEASEs this node parked never arrive */
static void lose_held_releases(struct vnode *n)
{
    struct vmsg *m, *list;

    mxfs_pal_mutex_lock(n->qlock);
    list = n->held_rel;
    n->held_rel = n->held_rel_tail = NULL;
    mxfs_pal_mutex_unlock(n->qlock);
    while ((m = list) != NULL) {
        list = m->next;
        free(m);
    }
}

/* N takes R in `mode` and gives it back; the release is lost on its way to A */
static void take_and_lose_release(struct vnode *A, struct vnode *N, const struct mxfs_resource_id *R,
                                  uint8_t mode, const char *lap)
{
    uint8_t granted = 0;
    int rc = lock_sync(N, R, mode, &granted);

    CHECK(rc == 0 && granted == mode, "%s N holds R ino=%llu mode=%u rc=%d", lap,
          (unsigned long long)R->ino, granted, rc);
    settle(N);
    tick_hold(N, 1);
    A->hold_releases = 1;
    rc = mxfs_dlm_unlock(N->dlm, R);
    CHECK(rc == 0 && wait_until(&A->hold_releases, 0, 1000), "%s the release call returned rc=%d and "
          "its message is lost", lap, rc);
    lose_held_releases(A);
    CHECK(rel_pending_count(N) == 1 && mxfs_dlm_held_mode(N->dlm, R) == MXFS_LOCK_NL,
          "%s N holds nothing and has one release unacknowledged (%d)", lap, rel_pending_count(N));
}

/* K asks for R exclusive.  want_fault: it is granted while N holds R.  Else: N is asked, K waits, and
 * is granted when N gives R up. */
static void judge(struct vnode *N, struct vnode *K, const struct mxfs_resource_id *R, int want_fault,
                  const char *lap)
{
    int basts = N->basts, done, beside;
    struct lock_job *j;
    uint8_t held = mxfs_dlm_held_mode(N->dlm, R);

    CHECK(held != MXFS_LOCK_NL, "%s N still counts R as its own (mode %u)", lap, held);
    j = lock_async(K, R, MXFS_LOCK_EX, 8);
    done = lock_wait(j, 600);
    beside = done && j->rc == 0 && mxfs_dlm_held_mode(N->dlm, R) != MXFS_LOCK_NL;
    if (want_fault)
        CHECK(beside, "%s CONTROL: K has R exclusive while N holds it (done=%d rc=%d, N was asked %d times)",
              lap, done, done ? j->rc : 0, N->basts - basts);
    else
        CHECK(!done && N->basts > basts, "%s K waits and N was asked for R (done=%d asked=%d)", lap, done,
              N->basts - basts);
    mxfs_dlm_unlock(N->dlm, R);
    CHECK(lock_wait(j, 9000) && j->rc == 0, "%s K has R once N gave it up rc=%d", lap, j->done ? j->rc : -1);
    lock_finish(j);
    mxfs_dlm_unlock(K->dlm, R);
    settle(N);
}

static void lap_lost_release(struct vnode *A, struct vnode *N, struct vnode *K, uint64_t from, uint8_t first,
                             uint8_t second, int sw, int want_fault, const char *lap)
{
    struct mxfs_resource_id R = pick(A->id, A->id, from);
    struct vnode *D;
    uint8_t granted = 0;
    int rc;

    printf("── %s, dl_rel_superseded=%d ──\n", lap, sw);
    mxfs_dl_rel_superseded = sw;
    take_and_lose_release(A, N, &R, first, lap);
    rc = lock_sync(N, &R, second, &granted);
    CHECK(rc == 0 && granted == second, "%s N has R again, mode=%u rc=%d", lap, granted, rc);
    CHECK(rel_pending_count(N) == ((sw & 1) ? 0 : 1), "%s releases of N still to be sent: %d", lap,
          rel_pending_count(N));
    D = node_up(3, 4000, 5000 + from, 4, 1);
    membership(v4, 4);
    mxfs_pal_sleep_ms(1100);            /* past the first re-send interval */
    CHECK(mxfs_dlm_resource_master(N->dlm, &R) == A->id, "%s A is still R's master", lap);
    tick_hold(N, 0);
    mxfs_pal_sleep_ms(200);             /* the tick has sent what it had to send */
    judge(N, K, &R, want_fault, lap);
    node_down(D);
    membership(v3, 3);
    mxfs_pal_sleep_ms(50);
    mxfs_dl_rel_superseded = 15;
}

static void lap_leftover(struct vnode *A, struct vnode *N, struct vnode *K, uint64_t from, int sw,
                         int want_fault, const char *lap)
{
    struct mxfs_resource_id R = pick(A->id, N->id, from), other = same_page(&R);
    struct lock_job *first;
    struct vnode *D;
    uint8_t granted = 0;
    uint64_t t0;
    int rc;

    printf("── %s, dl_residue_spares_adopted=%d ──\n", lap, sw);
    mxfs_dl_residue_spares_adopted = sw;
    take_and_lose_release(A, N, &R, MXFS_LOCK_PR, lap);
    D = node_up(3, 4000, 5000 + from, 4, 1);
    membership(v4, 4);
    mxfs_pal_sleep_ms(50);
    CHECK(mxfs_dlm_resource_master(N->dlm, &R) == N->id, "%s the page has moved to N", lap);
    mxfs_dl_inject_residue_delay_ms = 700;
    /* one task of N makes it read the page and find its own bit on it ... */
    first = lock_async(N, &other, MXFS_LOCK_PR, 8);
    mxfs_pal_sleep_ms(250);
    /* ... and another asks for R before that bit is released */
    t0 = mxfs_pal_time_ms();
    rc = lock_sync(N, &R, MXFS_LOCK_PR, &granted);
    CHECK(rc == 0 && granted == MXFS_LOCK_PR && mxfs_pal_time_ms() - t0 < 300,
          "%s N's second task is granted R in the gap rc=%d after %llu ms", lap, rc,
          (unsigned long long)(mxfs_pal_time_ms() - t0));
    CHECK(!first->done, "%s the first task had not finished the page by then", lap);
    CHECK(lock_wait(first, 6000) && first->rc == 0, "%s the first task has its own inode rc=%d", lap,
          first->done ? first->rc : -1);
    lock_finish(first);
    mxfs_dl_inject_residue_delay_ms = 0;
    if (want_fault) {
        struct lock_job *j;
        int basts = N->basts;

        CHECK(mxfs_dlm_held_mode(N->dlm, &R) == MXFS_LOCK_NL,
              "%s CONTROL: the lock layer has taken back what it had just granted", lap);
        j = lock_async(K, &R, MXFS_LOCK_EX, 8);
        CHECK(lock_wait(j, 1500) && j->rc == 0 && N->basts == basts,
              "%s CONTROL: K has R exclusive and N was never asked rc=%d", lap, j->done ? j->rc : -1);
        lock_finish(j);
        mxfs_dlm_unlock(K->dlm, &R);
        settle(N);
    } else {
        judge(N, K, &R, 0, lap);
    }
    mxfs_dlm_unlock(N->dlm, &other);
    tick_hold(N, 0);
    settle(N);
    node_down(D);
    membership(v3, 3);
    mxfs_pal_sleep_ms(50);
    mxfs_dl_residue_spares_adopted = 3;
}

static void lap_order(struct vnode *A, struct vnode *N, struct vnode *K, uint64_t from, int on)
{
    const char *lap = "order";
    struct mxfs_resource_id R = pick(A->id, A->id, from);
    struct lock_job *j;
    struct vnode *D;

    mxfs_dl_rel_superseded = on ? 15 : 11;
    take_and_lose_release(A, N, &R, MXFS_LOCK_PR, lap);
    /* N learns of D first: it asks A anew, and A answers under its old view.  Then A learns of D and reads
     * its entries again, while that answer is on its way. */
    N->hold_grants = 2;
    j = lock_async(N, &R, MXFS_LOCK_PR, 9);
    CHECK(wait_until(&N->hold_grants, 1, 900), "%s A has granted N's first request", lap);
    D = node_up(3, 4000, 5000 + from, 4, 1);
    mxfs_dlm_update_active_nodes(N->dlm, v4, 4);
    CHECK(wait_until(&N->hold_grants, 0, 900), "%s A has granted what N asked under the new view", lap);
    mxfs_dl_drop_lockreq_ino = R.ino;           /* N's further tries do not reach A */
    mxfs_dlm_update_active_nodes(A->dlm, v4, 4);
    mxfs_dlm_update_active_nodes(K->dlm, v4, 4);
    mxfs_dlm_update_active_nodes(D->dlm, v4, 4);
    memcpy(live_ids, v4, sizeof(v4));
    live_n = 4;
    mxfs_pal_sleep_ms(1100);
    tick_hold(N, 0);
    mxfs_pal_sleep_ms(200);
    CHECK(!j->done && release_held_grants(N) == 2 && lock_wait(j, 1500) && j->rc == 0,
          "%s the grants arrive and N has R rc=%d", lap, j->done ? j->rc : -1);
    lock_finish(j);
    mxfs_dl_drop_lockreq_ino = 0;
    judge(N, K, &R, !on, lap);
    node_down(D);
}

static void lap_mark(struct vnode *A, struct vnode *N, struct vnode *K, uint64_t from, int on)
{
    const char *lap = "mark";
    struct mxfs_resource_id R = pick(A->id, A->id, from);
    uint8_t granted = 0;
    uint64_t mask = 0, bit = 1ULL << N->slot;
    int rc;

    mxfs_dl_rel_superseded = on ? 15 : 7;
    rc = lock_sync(N, &R, MXFS_LOCK_EX, &granted);
    CHECK(rc == 0, "%s N holds R rc=%d", lap, rc);
    settle(N);
    tick_hold(N, 1);
    A->hold_releases = 1;
    rc = mxfs_dlm_unlock_open(N->dlm, &R, 0, MXFS_TAUTH_OPEN_SET);
    CHECK(rc == 0 && wait_until(&A->hold_releases, 0, 1000), "%s N's release with its open mark is lost", lap);
    lose_held_releases(A);
    rc = lock_sync(N, &R, MXFS_LOCK_PR, &granted);
    CHECK(rc == 0 && rel_pending_count(N) == 0, "%s N has R again and sends the old release no more rc=%d", lap, rc);
    rc = mxfs_dlm_unlock(N->dlm, &R);
    tick_hold(N, 0);
    settle(N);
    rc = lock_sync(K, &R, MXFS_LOCK_EX, &granted);
    CHECK(rc == 0 && granted == MXFS_LOCK_EX, "%s K has R rc=%d", lap, rc);
    rc = mxfs_dlm_open_holders(K->dlm, &R, &mask);
    if (on)
        CHECK(rc == 0 && (mask & bit), "%s K sees that N has the file open (rc=%d mask=0x%llx)", lap, rc,
              (unsigned long long)mask);
    else
        CHECK(!(mask & bit), "%s CONTROL: K sees no mark of N's (rc=%d mask=0x%llx)", lap, rc,
              (unsigned long long)mask);
    mxfs_dlm_unlock(K->dlm, &R);
}

static void lap_ack(struct vnode *A, struct vnode *N, struct vnode *K, uint64_t from, uint8_t first, int on,
                    const char *lap)
{
    struct mxfs_resource_id R = pick(A->id, A->id, from);
    struct lock_job *j;
    struct vnode *D;
    uint8_t granted = 0;
    int rc, basts, done;

    mxfs_dl_rel_superseded = on ? 2 : 0;
    rc = lock_sync(N, &R, first, &granted);
    CHECK(rc == 0 && granted == first, "%s N holds R mode=%u rc=%d", lap, granted, rc);
    settle(N);
    tick_hold(N, 1);
    N->drop_rel_acks = 1;
    rc = mxfs_dlm_unlock(N->dlm, &R);
    CHECK(rc == 0 && wait_until(&N->drop_rel_acks, 0, 1000) && rel_pending_count(N) == 1,
          "%s A carried the release out and its acknowledgement is lost", lap);
    rc = lock_sync(N, &R, MXFS_LOCK_PR, &granted);
    CHECK(rc == 0, "%s N has R shared again rc=%d", lap, rc);
    D = node_up(3, 4000, 5000 + from, 4, 1);
    membership(v4, 4);
    mxfs_pal_sleep_ms(1100);
    tick_hold(N, 0);
    mxfs_pal_sleep_ms(200);
    if (on) {
        judge(N, K, &R, 0, lap);
    } else {
        basts = N->basts;
        j = lock_async(K, &R, MXFS_LOCK_EX, 3);
        done = lock_wait(j, 600);
        CHECK(!done || j->rc != 0, "%s CONTROL: K does not get R", lap);
        CHECK(N->basts == basts, "%s CONTROL: and N is not asked for it (%d)", lap, N->basts - basts);
        mxfs_dlm_unlock(N->dlm, &R);
        done = lock_wait(j, 9000);
        CHECK(done && j->rc != 0, "%s CONTROL: K does not get R after N gave it up either rc=%d", lap,
              done ? j->rc : -1);
        lock_finish(j);
    }
    node_down(D);
}

static void lap_leftover_twice(struct vnode *A, struct vnode *N, struct vnode *K, uint64_t from, int on)
{
    static mxfs_node_id_t v5[5] = { 1000, 2000, 3000, 4000, 5000 };
    const char *lap = "leftover-twice";
    struct mxfs_resource_id R, other;
    struct mxfs_dlm_ctx *five = mxfs_dlm_create(4242);
    struct vnode *D, *E;
    uint8_t granted = 0;
    int rc;

    mxfs_dlm_set_ledger_geometry(five, MXFS_TAUTH_NPAGES, TL_SEED, MXFS_TAUTH_HASH_VERSION);
    mxfs_dlm_update_active_nodes(five, v5, 5);
    for (R = pick(A->id, N->id, from); mxfs_dlm_resource_master(five, &R) != N->id;
         R = pick(A->id, N->id, R.ino + 1))
        ;
    other = same_page(&R);
    mxfs_dl_rel_superseded = 0;                 /* the other parts would hide this one */
    mxfs_dl_residue_spares_adopted = on ? 3 : 1;
    take_and_lose_release(A, N, &R, MXFS_LOCK_EX, lap);
    D = node_up(3, 4000, 5000 + from, 4, 1);
    membership(v4, 4);
    mxfs_pal_sleep_ms(50);
    rc = lock_sync(N, &other, MXFS_LOCK_PR, &granted);
    CHECK(rc == 0 && mxfs_dlm_resource_master(N->dlm, &R) == N->id, "%s the page is N's and read rc=%d", lap, rc);
    E = node_up(4, 5000, 6000 + from, 5, 1);
    membership(v5, 5);
    mxfs_pal_sleep_ms(50);
    CHECK(mxfs_dlm_resource_master(N->dlm, &R) == N->id, "%s and stays N's when E joins", lap);
    rc = lock_sync(N, &R, MXFS_LOCK_EX, &granted);
    CHECK(rc == 0 && granted == MXFS_LOCK_EX, "%s N has R again rc=%d", lap, rc);
    mxfs_pal_sleep_ms(1100);
    tick_hold(N, 0);
    mxfs_pal_sleep_ms(200);
    if (on)
        judge(N, K, &R, 0, lap);
    else
        CHECK(mxfs_dlm_held_mode(N->dlm, &R) == MXFS_LOCK_NL,
              "%s CONTROL: the lock layer has taken back what it had just granted", lap);
    mxfs_dlm_unlock(N->dlm, &other);
    node_down(E);
    node_down(D);
}

static void lap_late_grant(struct vnode *A, struct vnode *N, struct vnode *K, uint64_t from, int on)
{
    const char *lap = "late-grant";
    struct mxfs_resource_id R = pick(A->id, A->id, from);
    struct lock_job *first, *k, *second;
    uint8_t granted = 0;
    int rc, done;

    mxfs_dl_grant_names_wait = on ? 3 : 0;
    mxfs_dl_cancel_spares_held = on;
    rc = lock_sync(K, &R, MXFS_LOCK_EX, &granted);
    CHECK(rc == 0, "%s K holds R rc=%d", lap, rc);
    N->hold_grants = 1;
    first = lock_async(N, &R, MXFS_LOCK_EX, 1);
    mxfs_pal_sleep_ms(200);
    k = lock_async(A, &R, MXFS_LOCK_EX, 9);     /* queued behind N */
    mxfs_pal_sleep_ms(200);
    mxfs_dlm_unlock(K->dlm, &R);
    CHECK(wait_until(&N->hold_grants, 0, 600), "%s A has granted N; the message is on its way", lap);
    CHECK(lock_wait(first, 3000) && first->rc != 0, "%s N's first wait ends without it rc=%d", lap,
          first->done ? first->rc : 0);
    lock_finish(first);
    mxfs_dlm_acq_abandon(N->dlm, &R, MXFS_LOCK_EX);
    CHECK(lock_wait(k, 3000) && k->rc == 0, "%s the cancelled grant went to the next in line rc=%d", lap,
          k->done ? k->rc : -1);
    second = lock_async(N, &R, MXFS_LOCK_EX, 9);
    mxfs_pal_sleep_ms(200);
    CHECK(!second->done && release_held_grants(N) == 1, "%s the late grant arrives during N's second wait", lap);
    done = lock_wait(second, 600);
    if (on)
        CHECK(!done, "%s the second wait goes on (done=%d)", lap, done);
    else
        CHECK(done && second->rc == 0 && mxfs_dlm_held_mode(A->dlm, &R) == MXFS_LOCK_EX,
              "%s CONTROL: N has R exclusive beside the node that has it", lap);
    mxfs_dlm_unlock(A->dlm, &R);
    CHECK(lock_wait(second, 9000) && second->rc == 0, "%s N has R once it is given up rc=%d", lap,
          second->done ? second->rc : -1);
    lock_finish(second);
    lock_finish(k);
    mxfs_dlm_unlock(N->dlm, &R);
    settle(N);
}

static int wait_until_zero_ms(volatile unsigned int *v, unsigned int ms)
{
    uint64_t end = mxfs_pal_time_ms() + ms;

    while (*v && mxfs_pal_time_ms() < end)
        mxfs_pal_sleep_ms(1);
    return !*v;
}

static void lap_two_askers(struct vnode *A, struct vnode *N, struct vnode *K, uint64_t from, int on)
{
    const char *lap = "two-askers";
    struct mxfs_resource_id R = pick(A->id, A->id, from);
    struct lock_job *one, *two, *k;
    int done;

    mxfs_dl_grant_names_wait = on ? 3 : 1;
    slow_req_ino = R.ino;
    slow_req_ms = 9000;                 /* until the second task has R: how long that takes is the disk's affair */
    one = lock_async(N, &R, MXFS_LOCK_PR, 9);
    CHECK(wait_until_zero_ms(&slow_req_ms, 1000), "%s the first task's request is on its way", lap);
    two = lock_async(N, &R, MXFS_LOCK_PR, 9);
    CHECK(lock_wait(two, 5000) && two->rc == 0 && !one->done, "%s the second task has R, the first one's request "
          "is still to come rc=%d", lap, two->done ? two->rc : -1);
    slow_req_go = 1;
    /* a dropped answer leaves the task asleep for the second its attempt has */
    CHECK(lock_wait(one, on ? 900 : 300) == on, "%s the first task's answer %s", lap,
          on ? "is taken" : "is dropped (CONTROL)");
    mxfs_dlm_unlock(N->dlm, &R);
    CHECK(mxfs_dlm_held_mode(N->dlm, &R) == MXFS_LOCK_NL, "%s N has given R up", lap);
    k = lock_async(K, &R, MXFS_LOCK_EX, 9);
    done = lock_wait(k, on ? 900 : 250);
    if (on)
        CHECK(done && k->rc == 0, "%s K has R at once rc=%d", lap, done ? k->rc : -1);
    else
        CHECK(!done, "%s CONTROL: K waits for a lock nobody has", lap);
    if (!on) {                          /* N's first task asks again after a second and is granted */
        lock_wait(one, 3000);
        mxfs_dlm_unlock(N->dlm, &R);
        lock_wait(k, 9000);
    }
    lock_finish(one);
    lock_finish(two);
    lock_finish(k);
    mxfs_dlm_unlock(K->dlm, &R);
    settle(N);
}

static void lap_behind_request(struct vnode *A, struct vnode *N, struct vnode *K, uint64_t from, int on)
{
    const char *lap = "behind-request";
    struct mxfs_resource_id R = pick(A->id, A->id, from);
    struct vmsg *m;
    struct vnode *D;
    uint8_t granted = 0;
    int rc = lock_sync(N, &R, MXFS_LOCK_PR, &granted);

    CHECK(rc == 0, "%s N holds R rc=%d", lap, rc);
    settle(N);
    A->hold_releases = 1;
    rc = mxfs_dlm_unlock(N->dlm, &R);
    CHECK(rc == 0 && wait_until(&A->hold_releases, 0, 1000), "%s N's release is on its way", lap);
    rc = lock_sync(N, &R, MXFS_LOCK_PR, &granted);
    CHECK(rc == 0, "%s N's next request went before it and is granted rc=%d", lap, rc);
    D = node_up(3, 4000, 5000 + from, 4, 1);
    membership(v4, 4);
    mxfs_pal_sleep_ms(50);
    while ((m = A->held_rel) != NULL) {
        const struct mxfs_dlm_lock_release *rel = (const struct mxfs_dlm_lock_release *)m->buf;

        A->held_rel = m->next;
        mxfs_dlm_process_remote_release(A->dlm, rel->hdr.sender, rel);
        free(m);
    }
    A->held_rel_tail = NULL;
    judge(N, K, &R, !on, lap);
    node_down(D);
}

static void lap_moved(struct vnode *A, struct vnode *N, struct vnode *K, uint64_t from, int sw, int want_fault,
                      const char *lap)
{
    struct mxfs_resource_id R = pick(A->id, 4000, from);
    struct vnode *D;
    uint8_t granted = 0;
    int rc;

    mxfs_dl_rel_superseded = sw;
    take_and_lose_release(A, N, &R, MXFS_LOCK_PR, lap);
    rc = lock_sync(N, &R, MXFS_LOCK_PR, &granted);
    CHECK(rc == 0, "%s N has R again rc=%d", lap, rc);
    D = node_up(3, 4000, 5000 + from, 4, 1);
    membership(v4, 4);
    mxfs_pal_sleep_ms(1100);
    CHECK(mxfs_dlm_resource_master(N->dlm, &R) == D->id, "%s D is R's master now", lap);
    tick_hold(N, 0);
    mxfs_pal_sleep_ms(400);
    judge(N, K, &R, want_fault, lap);
    node_down(D);
}

static void lap_cancel(struct vnode *A, struct vnode *N, struct vnode *K, uint64_t from, int shared, int on,
                       const char *lap)
{
    struct mxfs_resource_id R = pick(A->id, A->id, from);
    struct lock_job *first, *second = NULL;
    uint8_t granted = 0;
    int rc;

    mxfs_dl_cancel_spares_held = on;
    rc = shared ? lock_sync(K, &R, MXFS_LOCK_EX, &granted) : lock_sync(N, &R, MXFS_LOCK_PR, &granted);
    CHECK(rc == 0, "%s %s holds R rc=%d", lap, shared ? "K" : "N", rc);
    N->hold_grants = 1;
    first = lock_async(N, &R, MXFS_LOCK_EX, 1);
    if (shared) {
        mxfs_pal_sleep_ms(300);
        second = lock_async(N, &R, MXFS_LOCK_EX, 9);
        mxfs_pal_sleep_ms(200);
        mxfs_dlm_unlock(K->dlm, &R);
    }
    CHECK(wait_until(&N->hold_grants, 0, 800), "%s A has granted N; the message is on its way", lap);
    CHECK(lock_wait(first, 3000) && first->rc != 0, "%s the first task's wait ends without it rc=%d", lap,
          first->done ? first->rc : 0);
    lock_finish(first);
    mxfs_dlm_acq_abandon(N->dlm, &R, MXFS_LOCK_EX);
    CHECK(release_held_grants(N) == 1, "%s the grant arrives", lap);
    if (second) {
        CHECK(lock_wait(second, 4000) && second->rc == 0, "%s the second task has R rc=%d", lap,
              second->done ? second->rc : -1);
        lock_finish(second);
    }
    mxfs_pal_sleep_ms(100);
    judge(N, K, &R, !on, lap);
}

extern int mxfs_dl_rel_names;
extern int mxfs_dl_entry_needs_page;
extern unsigned int mxfs_dl_inject_grant_gap_ms, mxfs_dl_inject_timeout_retry_delay_ms, mxfs_dl_inject_pending_gap_ms;
/* the engine's counters; its atomic_t is one int in user mode */
extern struct { int counter; } mxfs_dl_entry_late_freed_n, mxfs_dl_entry_swept_n, mxfs_dl_affirm_refused_n,
    mxfs_dl_grant_merged_n;

static void deliver_grants_fn(void *arg)
{
    release_held_grants(arg);
}

static void lap_merged_grant(struct vnode *A, struct vnode *N, struct vnode *K, uint64_t from, int on)
{
    const char *lap = "merged-grant";
    struct mxfs_resource_id R = pick(A->id, 4000, from);
    int merged = mxfs_dl_grant_merged_n.counter;
    mxfs_thread_t *late;
    struct lock_job *j;
    struct vnode *D;
    uint64_t t0 = mxfs_pal_time_ms();

    mxfs_dl_rel_names = on ? 3 : 1;
    /* N's first attempt times out after a second, and the view changes before its second one: the wait keeps its
     * name.  (An attempt a view change wakes begins a new acquisition.) */
    mxfs_dl_inject_timeout_retry_delay_ms = 600;
    N->hold_grants = 1;
    j = lock_async(N, &R, MXFS_LOCK_PR, 9);     /* an exclusive one is saved by its grant id in the ledger */
    CHECK(wait_until(&N->hold_grants, 0, 900), "%s A has granted N; the message is on its way", lap);
    D = node_up(3, 4000, 5000 + from, 4, 1);
    while (mxfs_pal_time_ms() - t0 < 1250)
        mxfs_pal_sleep_ms(5);
    membership(v4, 4);
    slow_req_ino = R.ino;               /* N's request to D takes its time ... */
    slow_req_ms = 300;
    while (slow_req_ms && mxfs_pal_time_ms() - t0 < 2500)
        mxfs_pal_sleep_ms(5);
    mxfs_dl_inject_timeout_retry_delay_ms = 0;
    CHECK(!slow_req_ms && !j->done && mxfs_dlm_resource_master(N->dlm, &R) == D->id,
          "%s N asks D, R's master now, under the same name", lap);
    mxfs_dl_inject_grant_gap_ms = 700;  /* ... and A's grant is being worked on when D's arrives */
    late = mxfs_pal_thread_create(deliver_grants_fn, N);
    CHECK(lock_wait(j, 650) && j->rc == 0, "%s N has R by D's answer rc=%d", lap, j->done ? j->rc : -1);
    mxfs_pal_thread_join(late);
    settle(N);
    mxfs_pal_sleep_ms(100);
    if (on)
        CHECK(mxfs_dl_grant_merged_n.counter == merged + 1, "%s A's grant is not given back (%d)", lap,
              mxfs_dl_grant_merged_n.counter - merged);
    judge(N, K, &R, !on, lap);
    lock_finish(j);
    node_down(D);
}

static void lap_old_name(struct vnode *A, struct vnode *N, struct vnode *K, uint64_t from, int on)
{
    const char *lap = "old-name";
    struct mxfs_resource_id R = pick(A->id, 4000, from);
    struct mxfs_dlm_lock_release rel;
    struct mxfs_dlm_lock_req req;
    struct vnode *D;
    uint64_t old_name;
    uint8_t granted = 0;
    int rc;

    mxfs_dl_rel_names = on ? 3 : 1;
    rc = lock_sync(N, &R, MXFS_LOCK_PR, &granted);
    CHECK(rc == 0, "%s N holds R rc=%d", lap, rc);
    old_name = N->dlm->acq_seq_next;    /* no acquisition above it has begun */
    mxfs_dlm_unlock(N->dlm, &R);
    settle(N);
    rc = lock_sync(N, &R, MXFS_LOCK_PR, &granted);
    CHECK(rc == 0 && N->dlm->acq_seq_next > old_name, "%s N gave it up and has it again rc=%d", lap, rc);
    D = node_up(3, 4000, 5000 + from, 4, 1);
    membership(v4, 4);
    mxfs_pal_sleep_ms(50);
    CHECK(mxfs_dlm_resource_master(N->dlm, &R) == D->id, "%s D is R's master now", lap);
    /* a late copy of the request for the first of the two */
    memset(&req, 0, sizeof(req));
    req.hdr.sender = N->id;
    req.hdr.target = D->id;
    req.hdr.epoch = N->dlm->current_epoch;
    req.resource = R;
    req.mode = MXFS_LOCK_PR;
    req.acq_seq = old_name;
    req.req_id = 1;
    req.owner_inc = N->inc;
    req.owner_slot = N->slot;
    rc = -EAGAIN;
    for (int i = 0; i < 100 && rc == -EAGAIN; i++) {     /* D has to fetch the page first */
        rc = mxfs_dlm_process_remote_request(D->dlm, N->id, &req);
        mxfs_pal_sleep_ms(20);
    }
    CHECK(rc == 0, "%s D reads N's lock from the ledger and affirms it to the late copy rc=%d", lap, rc);
    mxfs_pal_sleep_ms(50);
    /* and what N stated when it gave the first one up */
    memset(&rel, 0, sizeof(rel));
    rel.hdr = req.hdr;
    rel.resource = R;
    rel.mode = MXFS_LOCK_PR;
    rel.grant_gen = 77;
    rel.rel_id = 1;
    rel.acq_upto = old_name;
    rel.owner_inc = N->inc;
    rel.owner_slot = N->slot;
    mxfs_dlm_process_remote_release(D->dlm, N->id, &rel);
    mxfs_pal_sleep_ms(100);
    judge(N, K, &R, !on, lap);
    node_down(D);
}

static uint32_t gen_held(struct vnode *n, const struct mxfs_resource_id *R)
{
    struct mxfs_lock *lk;
    uint32_t gen = 0;

    mxfs_pal_rwlock_rdlock(n->dlm->table_rwlock);
    for (uint32_t b = 0; b < n->dlm->bucket_count; b++)
        for (lk = n->dlm->buckets[b]; lk; lk = lk->next)
            if (lk->owner == n->id && !memcmp(&lk->resource, R, sizeof(*R)))
                gen = lk->grant_gen;
    mxfs_pal_rwlock_unlock(n->dlm->table_rwlock);
    return gen;
}

static void lap_adopted_renewed(struct vnode *A, struct vnode *N, struct vnode *K, uint64_t from)
{
    const char *lap = "adopted-renewed";
    struct mxfs_resource_id R = pick(A->id, A->id, from);
    uint64_t adopted = N->dlm->acq_grant_adopted;
    struct mxfs_dlm_lock_req req;
    struct lock_job *j;
    uint8_t granted = 0;
    uint32_t gen;
    int rc;

    N->hold_grants = 1;
    j = lock_async(N, &R, MXFS_LOCK_EX, 1);
    CHECK(wait_until(&N->hold_grants, 0, 900), "%s A has granted N; the message is on its way", lap);
    memset(&req, 0, sizeof(req));       /* what a second try under the same name sends */
    req.hdr.sender = N->id;
    req.hdr.target = A->id;
    req.hdr.epoch = N->dlm->current_epoch;
    req.resource = R;
    req.mode = MXFS_LOCK_EX;
    req.acq_seq = N->dlm->acq_seq_next;
    req.req_id = (uint32_t)mxfs_atomic32_get(&N->dlm->req_id_next);
    req.owner_inc = N->inc;
    req.owner_slot = N->slot;
    CHECK(lock_wait(j, 3000) && j->rc != 0, "%s N's try ends without it rc=%d", lap, j->done ? j->rc : 0);
    lock_finish(j);
    CHECK(release_held_grants(N) == 1 && N->dlm->acq_grant_adopted == adopted + 1,
          "%s the grant arrives and is kept for the wait", lap);
    gen = gen_held(N, &R);
    rc = mxfs_dlm_process_remote_request(A->dlm, N->id, &req);
    mxfs_pal_sleep_ms(100);
    CHECK(rc == 0 && gen && gen_held(N, &R) != gen, "%s A affirms it to the second copy: generation %u, now %u rc=%d",
          lap, gen, gen_held(N, &R), rc);
    N->answer_unheld = 1;               /* the transport's answer to a recall of a lock no task has */
    mxfs_dlm_acq_abandon(N->dlm, &R, MXFS_LOCK_EX);
    settle(N);
    CHECK(mxfs_dlm_held_mode(N->dlm, &R) == MXFS_LOCK_NL, "%s N gave the wait up and the lock with it (mode %u)", lap,
          mxfs_dlm_held_mode(N->dlm, &R));
    rc = lock_sync(K, &R, MXFS_LOCK_EX, &granted);
    CHECK(rc == 0, "%s K is granted it rc=%d", lap, rc);
    mxfs_dlm_unlock(K->dlm, &R);
    settle(N);
}

static void lap_kept(struct vnode *A, struct vnode *N, struct vnode *K, uint64_t from, int asking, const char *lap)
{
    struct mxfs_resource_id R = pick(A->id, A->id, from);
    uint64_t adopted = N->dlm->acq_grant_adopted, t0 = mxfs_pal_time_ms();
    struct lock_job *j;
    uint8_t granted = 0;
    int rc;

    N->hold_grants = 1;
    j = lock_async(N, &R, MXFS_LOCK_EX, asking ? 9 : 1);
    CHECK(wait_until(&N->hold_grants, 0, 900), "%s A has granted N; the message is on its way", lap);
    if (asking) {
        mxfs_dl_inject_pending_gap_ms = 400;
        while (mxfs_dl_inject_pending_gap_ms && mxfs_pal_time_ms() - t0 < 2500)
            mxfs_pal_sleep_ms(5);
        mxfs_pal_sleep_ms(50);
        CHECK(!mxfs_dl_inject_pending_gap_ms && !j->done, "%s N begins its second try", lap);
    } else {
        CHECK(lock_wait(j, 3000) && j->rc != 0, "%s the first task's try ends without it rc=%d", lap, j->done ? j->rc : 0);
    }
    CHECK(release_held_grants(N) == 1 && N->dlm->acq_grant_adopted == adopted + 1,
          "%s the grant arrives and is kept for the wait", lap);
    if (asking) {
        CHECK(lock_wait(j, 3000) && j->rc == 0, "%s N has R by the answer to its second try rc=%d", lap,
              j->done ? j->rc : -1);
    } else {
        rc = lock_sync(N, &R, MXFS_LOCK_PR, &granted);
        CHECK(rc == 0, "%s a second task has R by an answer of its own rc=%d", lap, rc);
        mxfs_dlm_acq_abandon(N->dlm, &R, MXFS_LOCK_EX);
    }
    lock_finish(j);
    settle(N);
    judge(N, K, &R, 0, lap);
}

static void lap_kept_gone(struct vnode *A, struct vnode *N, struct vnode *K, uint64_t from)
{
    const char *lap = "kept-gone";
    struct mxfs_resource_id R = pick(A->id, A->id, from);
    uint64_t adopted = N->dlm->acq_grant_adopted;
    uint8_t granted = 0;
    int rc;

    N->hold_grants = 1;
    rc = mxfs_dlm_lock_retries(N->dlm, &R, MXFS_LOCK_EX, MXFS_LKF_NOQUEUE, &granted, 1);
    CHECK(rc != 0 && !N->hold_grants, "%s N's try gives up, its grant is on its way rc=%d", lap, rc);
    CHECK(release_held_grants(N) == 1 && N->dlm->acq_grant_adopted == adopted + 1, "%s it arrives and is kept", lap);
    A->hold_releases = 1;
    rc = mxfs_dlm_unlock(N->dlm, &R);
    CHECK(rc == 0 && wait_until(&A->hold_releases, 0, 1000), "%s N gives R back and the message is lost rc=%d", lap, rc);
    lose_held_releases(A);
    rc = lock_sync(K, &R, MXFS_LOCK_EX, &granted);
    CHECK(rc == 0, "%s N sends it again and K is granted R rc=%d", lap, rc);
    mxfs_dlm_unlock(K->dlm, &R);
    settle(N);
}

/* deliver the GRANT parked first, and only that one */
static int release_oldest_grant(struct vnode *n)
{
    struct vmsg **pp, *m;

    mxfs_pal_mutex_lock(n->qlock);
    for (pp = &n->held_gr; *pp && (*pp)->next; pp = &(*pp)->next)
        ;
    m = *pp;
    *pp = NULL;
    mxfs_pal_mutex_unlock(n->qlock);
    if (!m)
        return 0;
    mxfs_dlm_process_remote_grant(n->dlm, (const struct mxfs_dlm_lock_resp *)m->buf);
    free(m);
    return 1;
}

static void lap_fresh_id(struct vnode *A, struct vnode *N, struct vnode *K, uint64_t from)
{
    const char *lap = "fresh-id";
    struct mxfs_resource_id R = pick(A->id, A->id, from);
    uint64_t t0 = mxfs_pal_time_ms();
    struct mxfs_tauth_entry e;
    struct lock_job *j;
    struct vnode *D;
    uint8_t granted = 0;
    int rc;

    mxfs_dl_inject_timeout_retry_delay_ms = 600;        /* the view changes between two tries: the wait keeps its name */
    N->hold_grants = 1;
    j = lock_async(N, &R, MXFS_LOCK_EX, 9);
    CHECK(wait_until(&N->hold_grants, 0, 900), "%s A has granted N; the message is on its way", lap);
    D = node_up(3, 4000, 5000 + from, 4, 1);
    while (mxfs_pal_time_ms() - t0 < 1250)
        mxfs_pal_sleep_ms(5);
    N->hold_grants = 1;
    membership(v4, 4);
    CHECK(wait_until(&N->hold_grants, 0, 1500), "%s N asks again and A grants it anew", lap);
    mxfs_dl_inject_timeout_retry_delay_ms = 0;
    CHECK(!j->done && release_oldest_grant(N) == 1 && lock_wait(j, 600) && j->rc == 0,
          "%s the first grant arrives and N has R rc=%d", lap, j->done ? j->rc : -1);
    lock_finish(j);
    rc = mxfs_dlm_unlock(N->dlm, &R);
    settle(N);
    CHECK(rc == 0 && release_held_grants(N) == 1, "%s N gives R up, and the second grant arrives rc=%d", lap, rc);
    settle(N);
    rc = probe_lookup(&R, &e);
    CHECK(rc != 0 || e.state != MXFS_TAUTH_ST_ACTIVE || !e.ex_node, "%s the ledger names no holder (rc=%d node=%u)", lap, rc,
          rc ? 0 : e.ex_node);
    rc = lock_sync(K, &R, MXFS_LOCK_EX, &granted);
    CHECK(rc == 0, "%s K is granted R rc=%d", lap, rc);
    mxfs_dlm_unlock(K->dlm, &R);
    settle(N);
    node_down(D);
}

static void lap_dead_grant(struct vnode *A, struct vnode *N, struct vnode *K, uint64_t from, int sw, const char *lap)
{
    struct mxfs_resource_id R = pick(A->id, 4000, from);
    int late = mxfs_dl_entry_late_freed_n.counter, swept = mxfs_dl_entry_swept_n.counter;
    int refused = mxfs_dl_affirm_refused_n.counter;
    struct lock_job *j;
    struct vnode *D;
    uint8_t granted = 0;
    int rc, told;

    printf("── %s, dl_entry_needs_page=%d ──\n", lap, sw);
    mxfs_dl_entry_needs_page = sw;
    A->ledger.commit_return_hold_once_ms = 700;
    j = lock_async(K, &R, MXFS_LOCK_EX, 9);
    CHECK(wait_until((volatile int *)&A->ledger.commit_return_hold_once_ms, 0, 900) && !j->done,
          "%s A has recorded K's grant and not told it yet", lap);
    D = node_up(3, 4000, 5000 + from, 4, 1);
    membership(v4, 4);
    CHECK(lock_wait(j, 3000) && j->rc == 0, "%s K holds R rc=%d", lap, j->done ? j->rc : -1);
    lock_finish(j);
    CHECK(mxfs_dlm_resource_master(K->dlm, &R) == D->id, "%s D is R's master now", lap);
    settle(K);
    mxfs_dlm_unlock(K->dlm, &R);
    settle(K);
    rc = lock_sync(N, &R, MXFS_LOCK_EX, &granted);
    CHECK(rc == 0 && granted == MXFS_LOCK_EX, "%s K gave it up and N holds R exclusive rc=%d", lap, rc);
    settle(N);
    D->dlm->shutting_down = true;
    told = mxfs_dlm_depart_announce(D->dlm, 0);
    mxfs_dlm_handoff_depart(D->dlm);
    mxfs_pal_sleep_ms(200);
    CHECK(told == 3 && mxfs_dlm_resource_master(K->dlm, &R) == A->id &&
          A->dlm->page_state[tl_page(&R)] == DLM_PS_MINE && A->dlm->active_nodes.count == 4,
          "%s D has handed R's page back to A, whose view has not changed (told=%d state=%u count=%d)", lap, told,
          A->dlm->page_state[tl_page(&R)], A->dlm->active_nodes.count);
    judge(N, K, &R, sw == 0, lap);
    late = mxfs_dl_entry_late_freed_n.counter - late;
    swept = mxfs_dl_entry_swept_n.counter - swept;
    refused = mxfs_dl_affirm_refused_n.counter - refused;
    if (sw)
        CHECK((sw & 1) ? late == 1 && !refused : (sw & 2) ? swept >= 1 && !refused : refused == 1,
              "%s the old entry was dropped by the part under test (late=%d swept=%d refused=%d)", lap, late, swept,
              refused);
    mxfs_dl_entry_needs_page = 7;
    node_down(D);
}

int main(int argc, char **argv)
{
    struct vnode *A, *N, *K;
    const char *lap;
    int rc, on, ship;

    if (argc != 3)
        return 2;
    lap = argv[1];
    /* on, off: the corrections by generation, each against its control, which must show the fault.  ship: as on, with
     * the rule by the acquisition's name (mxfs_dl_rel_names), the default.  names: as off, but with that rule: the
     * control's check fails (exit 1) where the rule covers the fault by itself */
    on = !strcmp(argv[2], "on") || !strcmp(argv[2], "ship");
    ship = !strcmp(argv[2], "ship");
    mxfs_dl_rel_names = ship || !strcmp(argv[2], "names") ? 3 : 0;
    tl_mktemp("late_release_test");
    printf("=== late_release_test %s %s file=%s ===\n", lap, argv[2], tl_path);
    format_region(base, uuid);
    dev = mxfs_pal_bdev_open(tl_path);
    if (!dev) { perror("bdev_open"); return 2; }
    rc = mxfs_tauth_ledger_open(&probe, dev, base, MXFS_TAUTH_REGION_BYTES, uuid, 99, 9999, 63);
    if (rc) { printf("probe open rc=%d\n", rc); return 2; }
    A = node_up(0, 1000, 5001, 1, 1);
    N = node_up(1, 2000, 5002, 2, 1);
    K = node_up(2, 3000, 5003, 3, 1);
    membership(v3, 3);
    mxfs_pal_sleep_ms(50);

    mxfs_dl_import_keeps_gen = on;
    if (!strcmp(lap, "mode") || !strncmp(lap, "ack-", 4))
        mxfs_dl_import_keeps_gen = 0;           /* bit 2 alone */

    if (!strcmp(lap, "shared-exclusive"))
        lap_lost_release(A, N, K, 1000, MXFS_LOCK_PR, MXFS_LOCK_EX, on ? 15 : 0, !on, lap);
    else if (!strcmp(lap, "shared-shared"))
        lap_lost_release(A, N, K, 1000, MXFS_LOCK_PR, MXFS_LOCK_PR, on ? 15 : 0, !on, lap);
    else if (!strcmp(lap, "exclusive-again"))
        lap_lost_release(A, N, K, 1000, MXFS_LOCK_EX, MXFS_LOCK_EX, on ? 15 : 0, !on, lap);
    else if (!strcmp(lap, "mode"))
        lap_lost_release(A, N, K, 1000, MXFS_LOCK_PR, MXFS_LOCK_EX, on ? 2 : 0, !on, lap);
    else if (!strcmp(lap, "leftover"))
        lap_leftover(A, N, K, 1000, on ? 3 : 0, !on, lap);
    else if (!strcmp(lap, "order"))
        lap_order(A, N, K, 1000, on);
    else if (!strcmp(lap, "mark"))
        lap_mark(A, N, K, 1000, on);
    else if (!strcmp(lap, "ack-exclusive"))
        lap_ack(A, N, K, 1000, MXFS_LOCK_EX, on, lap);
    else if (!strcmp(lap, "ack-shared"))
        lap_ack(A, N, K, 1000, MXFS_LOCK_PR, on, lap);
    else if (!strcmp(lap, "leftover-twice"))
        lap_leftover_twice(A, N, K, 1000, on);
    else if (!strcmp(lap, "late-grant"))
        lap_late_grant(A, N, K, 1000, on);
    else if (!strcmp(lap, "gen-kept"))
        lap_lost_release(A, N, K, 1000, MXFS_LOCK_PR, MXFS_LOCK_PR, 0, !on, lap);
    else if (!strcmp(lap, "behind-request"))
        lap_behind_request(A, N, K, 1000, on);
    else if (!strcmp(lap, "moved"))
        lap_moved(A, N, K, 1000, on ? 1 : 0, !on, lap);
    else if (!strcmp(lap, "moved-look"))
        lap_moved(A, N, K, 1000, on ? 4 : 0, !on, lap);
    else if (!strcmp(lap, "two-askers"))
        lap_two_askers(A, N, K, 1000, on);
    else if (!strcmp(lap, "cancel-held"))
        lap_cancel(A, N, K, 1000, 0, on, lap);
    else if (!strcmp(lap, "cancel-shared"))
        lap_cancel(A, N, K, 1000, 1, on, lap);
    else if (!strcmp(lap, "merged-grant"))
        lap_merged_grant(A, N, K, 1000, on);
    else if (!strcmp(lap, "old-name"))
        lap_old_name(A, N, K, 1000, on);
    else if (!strcmp(lap, "adopted-renewed"))
        lap_adopted_renewed(A, N, K, 1000);
    else if (!strcmp(lap, "fresh-id"))
        lap_fresh_id(A, N, K, 1000);
    else if (!strcmp(lap, "kept-gone"))
        lap_kept_gone(A, N, K, 1000);
    else if (!strncmp(lap, "kept-", 5))
        lap_kept(A, N, K, 1000, !strcmp(lap, "kept-while-asking"), lap);
    else if (!strcmp(lap, "dead-grant"))
        lap_dead_grant(A, N, K, 1000, ship ? 7 : on ? 1 : 0, lap);
    else if (!strcmp(lap, "dead-grant-sweep"))
        lap_dead_grant(A, N, K, 1000, ship ? 7 : on ? 2 : 0, lap);
    else if (!strcmp(lap, "dead-grant-check"))
        lap_dead_grant(A, N, K, 1000, ship ? 7 : on ? 4 : 0, lap);
    else
        CHECK(0, "no lap is called %s", lap);

    node_down(K);
    node_down(N);
    node_down(A);
    printf("RESULT %s: %d checks failed\n", tl_fails ? "FAIL" : "PASS", tl_fails);
    return tl_fails ? 1 : 0;
}
