// SPDX-License-Identifier: GPL-2.0
/*
 * stale_image_release_test — a locally mastered release committed after a
 * membership change must reach the platter.
 *
 * Measured on the 4/tcp rig (0.90.17, chk_clean run 20260929T020716Z, the
 * old test1 incarnation's own log in emission order): the last node to
 * unmount became the root inode's page authority by departure handoff (its
 * page image loaded under the two-member generation), a further peer's
 * GOODBYE then moved the page-ownership generation, and its release-all
 * released its own root-inode PR.  The ledger refused that commit because
 * the cached image was loaded under the older generation (gen_refusals=1 in
 * its close statistics, one PR release counted where two had happened),
 * dlm_txn_commit reported -ESTALE, the finalize freed the table entry as
 * "superseded / remastered: the releaser holds nothing", the unlock returned
 * 0, and the node departed as the last member with its PR bit still on the
 * platter.  The next mount's page takeover imported that bit as a GRANTED
 * PR with an UNKNOWN owner (its slot re-occupied by the node's new
 * incarnation), nothing could BAST or retire it, and every mount's EX
 * request on the root inode queued behind it for its whole 60-retry budget.
 *
 * The ledger answers -ESTALE for two different things: a page that is no
 * longer this node's (the remaster the DLM assumes) and a page image loaded
 * under an OLDER ownership generation, which every membership change makes
 * of every page a node keeps.  A grant survives that because its requester
 * re-sends through a path that re-ensures the page; a local release was
 * committed once from the table and dropped.
 *
 * Shape: M masters R and holds PR on it (the image loaded under the view
 * {M, A}); A leaves and the view becomes {M} (the generation moves, every
 * cached page is stale); M unlocks its PR.  Assert: the unlock reports 0,
 * the platter record has no holder, M holds nothing, and the engine counted
 * the stale-image retry it took.  Lap 2 holds the PR through two view
 * changes (B joins, then leaves), so the retry must re-ensure under the
 * latest generation.  Lap 3 is the incident's own order: M's page is
 * imported by a remote holder's grant (the image loaded under the wider
 * view), the peer releases and leaves, and M's own release follows.
 */
#define NNODES 3
#include "dlm_mesh.h"
#include "dlm/dlm_user_compat.h"	/* atomic_t, for the batch's counts */

/* dlm/dlm.c's switches (module parameters in the kernel build) */
extern int mxfs_dl_relall_page_batch;
extern int mxfs_dl_relall_page_batch_pages;
extern int mxfs_dl_rel_pending_fifo;
extern int mxfs_dl_depart_route_around;
extern int mxfs_dl_reclaim_page_batch;
/* and dl_reclaim_batch_stats' counts */
extern atomic_t mxfs_dl_rcb_staged, mxfs_dl_rcb_sync, mxfs_dl_rcb_applied, mxfs_dl_rcb_single,
                mxfs_dl_rcb_own_retry;

static int holders_clean(const struct mxfs_resource_id *R, const char *lap)
{
    struct mxfs_tauth_entry e;
    int rc = probe_lookup(R, &e);

    CHECK(rc == 0 && e.holders == 0 && e.ex_node == 0,
          "%s platter record clean: rc=%d state=%u holders=%#llx ex=%u",
          lap, rc, e.state, (unsigned long long)e.holders, e.ex_node);
    return rc == 0 && e.holders == 0 && e.ex_node == 0;
}

/*
 * The member that masters r under a view, asked of a scratch engine context that
 * routes as the vnodes do (dl_page_master_hrw included: dlm_mesh.h sets it for the
 * whole process).  A lap that needs a page to stay with a member, or to move, across a
 * membership change states that with this, not with page arithmetic true of one mapping
 * only.  One context per view, created once, so a pick does not churn membership.
 */
#define ROUTE_VIEWS 16
static struct { int n; mxfs_node_id_t ids[3]; struct mxfs_dlm_ctx *c; } route_view[ROUTE_VIEWS];

static mxfs_node_id_t master_under(const mxfs_node_id_t *ids, int n, const struct mxfs_resource_id *r)
{
    int i, k;

    for (i = 0; i < ROUTE_VIEWS && route_view[i].c; i++) {
        if (route_view[i].n != n)
            continue;
        for (k = 0; k < n && route_view[i].ids[k] == ids[k]; k++)
            ;
        if (k == n)
            return mxfs_dlm_resource_master(route_view[i].c, r);
    }
    if (i == ROUTE_VIEWS) {
        printf("  FAIL harness: more than %d routing views\n", ROUTE_VIEWS);
        exit(2);
    }
    route_view[i].n = n;
    memcpy(route_view[i].ids, ids, (size_t)n * sizeof(ids[0]));
    route_view[i].c = mxfs_dlm_create(4242);
    mxfs_dlm_set_ledger_geometry(route_view[i].c, MXFS_TAUTH_NPAGES, TL_SEED, MXFS_TAUTH_HASH_VERSION);
    mxfs_dlm_update_active_nodes(route_view[i].c, ids, n);
    return mxfs_dlm_resource_master(route_view[i].c, r);
}

/* laps 7-14: r stays M2's (3300) under {M2, W} and with each third member those laps
 * bring in (3500..4000); under the modulo mapping that is exactly page % 6 == 0 */
static int stays_m2(const struct mxfs_resource_id *r)
{
    mxfs_node_id_t v[3] = { 3300, 3400, 0 };

    if (master_under(v, 2, r) != 3300)
        return 0;
    for (v[2] = 3500; v[2] <= 4000; v[2] += 100)
        if (master_under(v, 3, r) != 3300)
            return 0;
    return 1;
}

int main(void)
{
    struct mxfs_resource_id R;
    struct mxfs_tauth_entry e;
    mxfs_node_id_t ids[NNODES];
    struct vnode *M, *A, *B = NULL;
    uint8_t granted = 0;
    uint64_t gr0, sr0;
    int rc;

    tl_mktemp("stale_image_release_test");
    printf("=== stale_image_release_test file=%s ===\n", tl_path);
    format_region(base, uuid);
    dev = mxfs_pal_bdev_open(tl_path);
    if (!dev) { perror("bdev_open"); return 2; }
    rc = mxfs_tauth_ledger_open(&probe, dev, base, MXFS_TAUTH_REGION_BYTES, uuid, 99, 9999, 63);
    if (rc) { printf("probe open rc=%d\n", rc); return 2; }

    M = node_up(0, 1000, 5000, 1, 1);
    A = node_up(1, 2000, 5001, 2, 1);
    ids[0] = M->id; ids[1] = A->id;
    membership(ids, 2);
    mxfs_pal_sleep_ms(50);
    /* a resource M masters under {M, A}; the view {M} maps every page to M
     * and {M, B} sorts M first exactly as {M, A} did, so R stays M's */
    R = res_mastered_by(M, M->id, 128);
    printf("  R ino=%llu master=%u\n", (unsigned long long)R.ino, M->id);

    /* ── lap 1: one view change between the grant and the release ── */
    rc = lock_sync(M, &R, MXFS_LOCK_PR, &granted);
    CHECK(rc == 0 && granted == MXFS_LOCK_PR, "lap1 M PR rc=%d granted=%u", rc, granted);
    settle(M);
    rc = probe_lookup(&R, &e);
    CHECK(rc == 0 && e.holders == (1ULL << M->slot),
          "lap1 the grant is on the platter: rc=%d holders=%#llx", rc,
          (unsigned long long)e.holders);
    node_down(A);                       /* A leaves; the view is now {M} */
    A = NULL;
    membership(ids, 1);
    mxfs_pal_sleep_ms(30);
    gr0 = M->ledger.gen_refusals;
    sr0 = M->dlm->ledger_stale_image_retries;
    rc = mxfs_dlm_unlock(M->dlm, &R);
    CHECK(rc == 0, "lap1 M unlock rc=%d", rc);
    settle(M);
    holders_clean(&R, "lap1");
    CHECK(mxfs_dlm_held_mode(M->dlm, &R) == MXFS_LOCK_NL, "lap1 M holds nothing (%u)",
          mxfs_dlm_held_mode(M->dlm, &R));
    CHECK(M->ledger.gen_refusals == gr0 + 1,
          "lap1 the first commit was refused for the stale image (gen_refusals +%llu)",
          (unsigned long long)(M->ledger.gen_refusals - gr0));
    CHECK(M->dlm->ledger_stale_image_retries == sr0 + 1,
          "lap1 the commit re-read the page under the moved generation and retried (+%llu)",
          (unsigned long long)(M->dlm->ledger_stale_image_retries - sr0));
    CHECK(mxfs_dlm_page_pending_count(M->dlm, tl_page(&R)) == 0,
          "lap1 no in-flight entry on M's page (%d)",
          mxfs_dlm_page_pending_count(M->dlm, tl_page(&R)));

    /* ── lap 2: two view changes (B joins and leaves) before the release ── */
    if (!tl_fails) {
        rc = lock_sync(M, &R, MXFS_LOCK_PR, &granted);
        CHECK(rc == 0 && granted == MXFS_LOCK_PR, "lap2 M PR rc=%d", rc);
        settle(M);
        B = node_up(2, 3000, 5002, 3, 1);
        ids[0] = M->id; ids[1] = B->id;
        membership(ids, 2);
        mxfs_pal_sleep_ms(30);
        CHECK(mxfs_dlm_resource_master(M->dlm, &R) == M->id, "lap2 R still mastered by M under {M, B}");
        node_down(B);
        B = NULL;
        membership(ids, 1);
        mxfs_pal_sleep_ms(30);
        sr0 = M->dlm->ledger_stale_image_retries;
        rc = mxfs_dlm_unlock(M->dlm, &R);
        CHECK(rc == 0, "lap2 M unlock rc=%d", rc);
        settle(M);
        holders_clean(&R, "lap2");
        CHECK(mxfs_dlm_held_mode(M->dlm, &R) == MXFS_LOCK_NL, "lap2 M holds nothing");
        CHECK(M->dlm->ledger_stale_image_retries == sr0 + 1,
              "lap2 one re-read under the latest generation (+%llu)",
              (unsigned long long)(M->dlm->ledger_stale_image_retries - sr0));
    }

    /* ── lap 3: the incident's order — a remote PR is granted and released
     * (the image loaded under {M, B}), B leaves, then M's own release ── */
    if (!tl_fails) {
        B = node_up(2, 3000, 5003, 3, 1);
        ids[0] = M->id; ids[1] = B->id;
        membership(ids, 2);
        mxfs_pal_sleep_ms(50);
        rc = lock_sync(M, &R, MXFS_LOCK_PR, &granted);
        CHECK(rc == 0 && granted == MXFS_LOCK_PR, "lap3 M PR rc=%d", rc);
        rc = lock_sync(B, &R, MXFS_LOCK_PR, &granted);
        CHECK(rc == 0 && granted == MXFS_LOCK_PR, "lap3 B PR rc=%d", rc);
        settle(M);
        rc = probe_lookup(&R, &e);
        CHECK(rc == 0 && e.holders == ((1ULL << M->slot) | (1ULL << B->slot)),
              "lap3 both PRs on the platter: holders=%#llx", (unsigned long long)e.holders);
        mxfs_dlm_release_all(B->dlm);   /* B's clean departure releases its PR */
        settle(M);
        rc = probe_lookup(&R, &e);
        CHECK(rc == 0 && e.holders == (1ULL << M->slot),
              "lap3 B's release retired: holders=%#llx", (unsigned long long)e.holders);
        node_down(B);
        B = NULL;
        membership(ids, 1);
        mxfs_pal_sleep_ms(30);
        mxfs_dlm_release_all(M->dlm);   /* the last member's own release-all */
        settle(M);
        holders_clean(&R, "lap3");
        CHECK(mxfs_dlm_held_mode(M->dlm, &R) == MXFS_LOCK_NL, "lap3 M holds nothing");
    }

    printf("  INFO gen_refusals=%llu stale_image_retries=%llu releases_pr=%llu commits=%llu\n",
           (unsigned long long)M->ledger.gen_refusals,
           (unsigned long long)M->dlm->ledger_stale_image_retries,
           (unsigned long long)M->ledger.releases_pr,
           (unsigned long long)M->ledger.commits);
    if (B)
        node_down(B);
    if (A)
        node_down(A);
    B = A = NULL;

    /*
     * ── laps 4-8: a record whose holder has left for good ──
     *
     * The other way a record outlives its mount: the release never reached
     * the platter at all.  Measured on the 4/tcp rig (0.90.18,
     * tests/quiesce_remount_access.sh): a clean four-way unmount left 39
     * exclusive inode records behind, the next era's master of one page
     * imported one of them as a live holder, and a stat of that inode from
     * another node was still waiting when it was killed at 30 s.  The holder
     * is in nobody's view, so nothing can ask it to let go and no departure
     * will ever name it; the heartbeat table is the only record of how its
     * tenancy ended.
     *
     *   4  control, the engine with no oracle: the next era's request waits
     *      behind the departed holder for its whole budget and fails, and
     *      the record still names the holder
     *   5  with the oracle the same record is retired at the page import and
     *      the request is granted at once; the platter names the new holder
     *   6  members that are there are never asked about: a contended grant
     *      between two live members reads the table not once
     *   7  a holder whose slot is still ACTIVE is kept (the request waits),
     *      a failed table read keeps it too, and the release tick retires it
     *      once the slot shows its release stamp; the waiter is granted
     *   8  a shared-holder bit on a slot with no tenant is retired the same
     *      way, by the slot alone
     *
     * ── laps 9-11: a shared bit on a slot a later tenant holds ──
     *
     * Such a bit cannot be retired by the slot (it may be the tenant's own),
     * so the tenant has to answer for it, and the master can only ask a node
     * it can name.  Measured on the 4/tcp rig (0.90.21, lap v21c_lap5 of
     * tests/quiesce_remount_access.sh): a page imported during a four-way
     * mount carried a bit a departed incarnation had left on slot 1; the
     * oracle's table read showed the slot's new tenant, the monitor's
     * tracking had not sampled the claim yet, and the bit was installed with
     * no owner.  Here the tracking stays blind for the whole lap, which is
     * that instant held still.
     *
     *   9  control, an oracle that names no tenant (the engine as it was):
     *      the bit is installed with no owner, nobody is notified, and the
     *      request waits its whole budget and fails
     *  10  the release tick, with the oracle naming the tenant: the entry
     *      lap 9 left gets its owner, the tenant answers the notification
     *      for a grant it does not hold, and the request is granted
     *  11  the page import: the bit is installed under the tenant's identity
     *      and the request is granted at once
     */
    if (!tl_fails) {
        struct vnode *H, *M2, *W, *X;
        struct mxfs_resource_id R4, R7, R8, R9, R11;
        struct lock_job *j;
        uint64_t t0, wall, ret0, err0, att0, res0;
        int reads0, basts0;

        /* era 1: H holds EX on a resource M masters; every member then
         * leaves and H's release never reaches the platter */
        H = node_up(1, 2100, 6001, 2, 1);
        ids[0] = M->id; ids[1] = H->id;
        membership(ids, 2);
        mxfs_pal_sleep_ms(50);
        R4 = res_mastered_by(M, M->id, 200000);
        rc = lock_sync(H, &R4, MXFS_LOCK_EX, &granted);
        CHECK(rc == 0 && granted == MXFS_LOCK_EX, "lap4 H holds EX on R4 ino=%llu (master M) rc=%d",
              (unsigned long long)R4.ino, rc);
        settle(M);
        rc = probe_lookup(&R4, &e);
        CHECK(rc == 0 && e.state == MXFS_TAUTH_ST_ACTIVE && e.ex_node == 2100 &&
              e.ex_inc == 6001 && e.ex_slot == 2,
              "lap4 the platter names H: rc=%d state=%u ex=%u/%llu slot=%u", rc, e.state,
              e.ex_node, (unsigned long long)e.ex_inc, e.ex_slot);
        node_down(H);
        node_down(M);
        H = M = NULL;
        vhb_set(1, VHB_RELEASED, 1000, 5000, 1);
        vhb_set(2, VHB_RELEASED, 2100, 6001, 1);

        /* lap 4: era 2 with no oracle */
        vhb_oracle = 0;
        M2 = node_up(0, 3100, 7001, 1, 1);
        W = node_up(1, 3200, 7002, 2, 1);
        vhb_set(1, VHB_ACTIVE, 3100, 7001, 1);
        vhb_set(2, VHB_ACTIVE, 3200, 7002, 1);
        ids[0] = M2->id; ids[1] = W->id;
        membership(ids, 2);
        mxfs_pal_sleep_ms(50);
        rc = mxfs_dlm_handoff_takeover(M2->dlm, 1000, 5000);
        CHECK(rc > 0, "lap4 era 2 takes the departed authority's pages over rc=%d", rc);
        settle(M2);
        j = lock_async(W, &R4, MXFS_LOCK_EX, 2);
        CHECK(!lock_wait(j, 1500),
              "lap4 control: with no oracle the EX waits behind the departed holder");
        CHECK(lock_wait(j, 10000) && j->rc != 0,
              "lap4 control: and fails when its budget is spent rc=%d wall=%llums", j->rc,
              (unsigned long long)(j->t1 - j->t0));
        lock_finish(j);
        rc = probe_lookup(&R4, &e);
        CHECK(rc == 0 && e.state == MXFS_TAUTH_ST_ACTIVE && e.ex_node == 2100,
              "lap4 control: the record still names H (ex=%u)", e.ex_node);
        node_down(W);
        node_down(M2);
        vhb_set(1, VHB_RELEASED, 3100, 7001, 1);
        vhb_set(2, VHB_RELEASED, 3200, 7002, 1);

        /* lap 5: era 3 with the oracle */
        vhb_oracle = 1;
        M2 = node_up(0, 3300, 7003, 1, 1);
        W = node_up(1, 3400, 7004, 2, 1);
        vhb_set(1, VHB_ACTIVE, 3300, 7003, 1);
        vhb_set(2, VHB_ACTIVE, 3400, 7004, 1);
        ids[0] = M2->id; ids[1] = W->id;
        membership(ids, 2);
        mxfs_pal_sleep_ms(50);
        rc = mxfs_dlm_handoff_takeover(M2->dlm, 3100, 7001);
        rc += mxfs_dlm_handoff_takeover(M2->dlm, 3200, 7002);
        CHECK(rc > 0, "lap5 era 3 takes the departed authorities' pages over rc=%d", rc);
        settle(M2);
        t0 = mxfs_pal_time_ms();
        rc = lock_sync(W, &R4, MXFS_LOCK_EX, &granted);
        wall = mxfs_pal_time_ms() - t0;
        CHECK(rc == 0 && granted == MXFS_LOCK_EX && wall < 1000,
              "lap5 the EX is granted at once rc=%d granted=%u wall=%llums", rc, granted,
              (unsigned long long)wall);
        rc = probe_lookup(&R4, &e);
        CHECK(rc == 0 && e.state == MXFS_TAUTH_ST_ACTIVE && e.ex_node == 3400 &&
              e.ex_inc == 7004,
              "lap5 the platter names the new holder: ex=%u/%llu", e.ex_node,
              (unsigned long long)e.ex_inc);
        CHECK(M2->dlm->ledger_settled_retired + W->dlm->ledger_settled_retired == 1 &&
              M2->ledger.retired_named + W->ledger.retired_named == 1,
              "lap5 one holder retired by name (engine %llu+%llu ledger %llu+%llu)",
              (unsigned long long)M2->dlm->ledger_settled_retired,
              (unsigned long long)W->dlm->ledger_settled_retired,
              (unsigned long long)M2->ledger.retired_named,
              (unsigned long long)W->ledger.retired_named);

        /* lap 6: two live members contend; nobody reads the table */
        reads0 = vhb_reads;
        W->auto_release = 1;
        rc = lock_sync(M2, &R4, MXFS_LOCK_EX, &granted);
        CHECK(rc == 0 && granted == MXFS_LOCK_EX, "lap6 M2 takes R4 from W by notification rc=%d",
              rc);
        W->auto_release = 0;
        rc = mxfs_dlm_unlock(M2->dlm, &R4);
        settle(M2);
        CHECK(rc == 0 && vhb_reads == reads0,
              "lap6 the table was not read for members that are there (reads +%d)",
              vhb_reads - reads0);

        /* lap 7: X holds EX on a page M2 masters under both views, says
         * goodbye and is still finishing its unmount: its slot is ACTIVE */
        X = node_up(2, 3500, 7005, 3, 1);
        vhb_set(3, VHB_ACTIVE, 3500, 7005, 1);
        ids[0] = M2->id; ids[1] = W->id; ids[2] = X->id;
        membership(ids, 3);
        mxfs_pal_sleep_ms(50);
        R7 = res_mastered_by(M2, M2->id, 300000);
        while (!stays_m2(&R7))
            R7 = res_mastered_by(M2, M2->id, R7.ino + 1);
        rc = lock_sync(X, &R7, MXFS_LOCK_EX, &granted);
        CHECK(rc == 0 && granted == MXFS_LOCK_EX, "lap7 X holds EX on R7 ino=%llu page=%u rc=%d",
              (unsigned long long)R7.ino, tl_page(&R7), rc);
        settle(M2);
        node_down(X);
        membership(ids, 2);
        mxfs_pal_sleep_ms(50);
        CHECK(mxfs_dlm_resource_master(M2->dlm, &R7) == M2->id, "lap7 R7 is still M2's under {M2, W}");
        ret0 = M2->dlm->ledger_settled_retired;
        err0 = M2->dlm->ledger_settled_errors;
        j = lock_async(W, &R7, MXFS_LOCK_EX, 12);
        CHECK(!lock_wait(j, 2500),
              "lap7 the holder's slot is ACTIVE: the record is kept and the EX waits");
        rc = probe_lookup(&R7, &e);
        CHECK(rc == 0 && e.state == MXFS_TAUTH_ST_ACTIVE && e.ex_node == 3500 &&
              M2->dlm->ledger_settled_retired == ret0,
              "lap7 the record still names X and nothing was retired (ex=%u kept=%llu)",
              e.ex_node, (unsigned long long)M2->dlm->ledger_settled_kept);
        vhb_fail = 1;                   /* the next read of the table fails */
        vhb_set(3, VHB_RELEASED, 3500, 7005, 1);
        CHECK(lock_wait(j, 5000) && j->rc == 0 && j->granted == MXFS_LOCK_EX,
              "lap7 granted once the slot shows X's release stamp rc=%d wall=%llums", j->rc,
              (unsigned long long)(j->t1 - j->t0));
        lock_finish(j);
        CHECK(M2->dlm->ledger_settled_errors == err0 + 1 &&
              M2->dlm->ledger_settled_retired == ret0 + 1,
              "lap7 one failed read kept it, the next retired it (errors +%llu retired +%llu)",
              (unsigned long long)(M2->dlm->ledger_settled_errors - err0),
              (unsigned long long)(M2->dlm->ledger_settled_retired - ret0));
        rc = probe_lookup(&R7, &e);
        CHECK(rc == 0 && e.ex_node == 3400, "lap7 the platter names W (ex=%u)", e.ex_node);
        mxfs_dlm_unlock(W->dlm, &R7);
        settle(M2);

        /* lap 8: a shared bit on a slot that is left with no tenant */
        X = node_up(2, 3600, 7006, 3, 1);
        vhb_set(3, VHB_ACTIVE, 3600, 7006, 1);
        ids[0] = M2->id; ids[1] = W->id; ids[2] = X->id;
        membership(ids, 3);
        mxfs_pal_sleep_ms(50);
        R8 = res_mastered_by(M2, M2->id, R7.ino + 1);
        while (!stays_m2(&R8))
            R8 = res_mastered_by(M2, M2->id, R8.ino + 1);
        rc = lock_sync(X, &R8, MXFS_LOCK_PR, &granted);
        CHECK(rc == 0 && granted == MXFS_LOCK_PR, "lap8 X holds PR on R8 ino=%llu rc=%d",
              (unsigned long long)R8.ino, rc);
        settle(M2);
        rc = probe_lookup(&R8, &e);
        CHECK(rc == 0 && e.holders == (1ULL << 3), "lap8 the platter carries slot 3's bit (%#llx)",
              (unsigned long long)e.holders);
        node_down(X);
        membership(ids, 2);
        mxfs_pal_sleep_ms(50);
        vhb_set(3, VHB_RELEASED, 3600, 7006, 1);
        ret0 = M2->dlm->ledger_settled_retired;
        t0 = mxfs_pal_time_ms();
        rc = lock_sync(W, &R8, MXFS_LOCK_EX, &granted);
        wall = mxfs_pal_time_ms() - t0;
        CHECK(rc == 0 && granted == MXFS_LOCK_EX && wall < 1000,
              "lap8 the EX is granted at once rc=%d wall=%llums", rc, (unsigned long long)wall);
        rc = probe_lookup(&R8, &e);
        CHECK(rc == 0 && e.holders == 0 && e.ex_node == 3400 &&
              M2->dlm->ledger_settled_retired == ret0 + 1,
              "lap8 the bit is gone and W holds (holders=%#llx ex=%u retired +%llu)",
              (unsigned long long)e.holders, e.ex_node,
              (unsigned long long)(M2->dlm->ledger_settled_retired - ret0));
        mxfs_dlm_unlock(W->dlm, &R8);
        settle(M2);

        /* lap 9: X holds PR on R9 and leaves with the bit on the platter; a
         * later tenant claims slot 3 and joins, and no tracking has sampled
         * the claim.  Control: the oracle names no tenant. */
        X = node_up(2, 3700, 7007, 3, 1);
        vhb_set(3, VHB_ACTIVE, 3700, 7007, 1);
        ids[0] = M2->id; ids[1] = W->id; ids[2] = X->id;
        membership(ids, 3);
        mxfs_pal_sleep_ms(50);
        R9 = res_mastered_by(M2, M2->id, R8.ino + 1);
        while (!stays_m2(&R9))
            R9 = res_mastered_by(M2, M2->id, R9.ino + 1);
        rc = lock_sync(X, &R9, MXFS_LOCK_PR, &granted);
        CHECK(rc == 0 && granted == MXFS_LOCK_PR, "lap9 X holds PR on R9 ino=%llu page=%u rc=%d",
              (unsigned long long)R9.ino, tl_page(&R9), rc);
        settle(M2);
        rc = probe_lookup(&R9, &e);
        CHECK(rc == 0 && e.holders == (1ULL << 3), "lap9 the platter carries slot 3's bit (%#llx)",
              (unsigned long long)e.holders);
        node_down(X);
        membership(ids, 2);
        mxfs_pal_sleep_ms(50);
        vhb_set(3, VHB_ACTIVE, 3800, 7008, 1);
        vslot_blind = 1ULL << 3;
        vhb_name_tenant = 0;
        X = node_up(2, 3800, 7008, 3, 1);
        X->nak_unheld = 1;
        ids[2] = X->id;
        membership(ids, 3);
        mxfs_pal_sleep_ms(50);
        CHECK(mxfs_dlm_resource_master(M2->dlm, &R9) == M2->id, "lap9 R9 is still M2's under {M2, W, X}");
        att0 = M2->dlm->ledger_tenant_attributed;
        j = lock_async(W, &R9, MXFS_LOCK_EX, 2);
        CHECK(!lock_wait(j, 1500),
              "lap9 control: the bit has no owner and the EX waits behind it");
        CHECK(lock_wait(j, 10000) && j->rc != 0,
              "lap9 control: and fails when its budget is spent rc=%d wall=%llums", j->rc,
              (unsigned long long)(j->t1 - j->t0));
        lock_finish(j);
        rc = probe_lookup(&R9, &e);
        CHECK(rc == 0 && e.holders == (1ULL << 3) && X->basts == 0 &&
              M2->dlm->ledger_tenant_attributed == att0,
              "lap9 control: the bit is still there and nobody was asked "
              "(holders=%#llx basts=%d attributed +%llu)",
              (unsigned long long)e.holders, X->basts,
              (unsigned long long)(M2->dlm->ledger_tenant_attributed - att0));

        /* lap 10: the oracle names the tenant; the release tick gives the
         * entry lap 9 installed its owner, with the tracking still blind */
        vhb_name_tenant = 1;
        j = lock_async(W, &R9, MXFS_LOCK_EX, 12);
        CHECK(lock_wait(j, 5000) && j->rc == 0 && j->granted == MXFS_LOCK_EX,
              "lap10 granted once the tick named the tenant rc=%d wall=%llums", j->rc,
              (unsigned long long)(j->t1 - j->t0));
        lock_finish(j);
        rc = probe_lookup(&R9, &e);
        CHECK(rc == 0 && e.holders == 0 && e.ex_node == 3400 && X->basts > 0 &&
              M2->dlm->ledger_tenant_attributed == att0 + 1,
              "lap10 the tenant answered for the bit and W holds "
              "(holders=%#llx ex=%u basts=%d attributed +%llu)",
              (unsigned long long)e.holders, e.ex_node, X->basts,
              (unsigned long long)(M2->dlm->ledger_tenant_attributed - att0));
        mxfs_dlm_unlock(W->dlm, &R9);
        settle(M2);

        /* lap 11: the same residue met at a page import */
        vslot_blind = 0;
        R11 = res_mastered_by(M2, M2->id, R9.ino + 1);
        while (!stays_m2(&R11) || tl_page(&R11) == tl_page(&R9))
            R11 = res_mastered_by(M2, M2->id, R11.ino + 1);
        rc = lock_sync(X, &R11, MXFS_LOCK_PR, &granted);
        CHECK(rc == 0 && granted == MXFS_LOCK_PR, "lap11 X holds PR on R11 ino=%llu page=%u rc=%d",
              (unsigned long long)R11.ino, tl_page(&R11), rc);
        settle(M2);
        rc = probe_lookup(&R11, &e);
        CHECK(rc == 0 && e.holders == (1ULL << 3), "lap11 the platter carries slot 3's bit (%#llx)",
              (unsigned long long)e.holders);
        node_down(X);
        membership(ids, 2);
        mxfs_pal_sleep_ms(50);
        vhb_set(3, VHB_ACTIVE, 3900, 7009, 1);
        vslot_blind = 1ULL << 3;
        X = node_up(2, 3900, 7009, 3, 1);
        X->nak_unheld = 1;
        ids[2] = X->id;
        membership(ids, 3);
        mxfs_pal_sleep_ms(50);
        CHECK(mxfs_dlm_resource_master(M2->dlm, &R11) == M2->id, "lap11 R11 is still M2's under {M2, W, X}");
        att0 = M2->dlm->ledger_tenant_attributed;
        res0 = M2->dlm->ledger_imports_resolved;
        basts0 = X->basts;
        t0 = mxfs_pal_time_ms();
        rc = lock_sync(W, &R11, MXFS_LOCK_EX, &granted);
        wall = mxfs_pal_time_ms() - t0;
        CHECK(rc == 0 && granted == MXFS_LOCK_EX && wall < 1000,
              "lap11 the EX is granted at once rc=%d wall=%llums", rc, (unsigned long long)wall);
        rc = probe_lookup(&R11, &e);
        CHECK(rc == 0 && e.holders == 0 && e.ex_node == 3400 && X->basts > basts0,
              "lap11 the tenant answered for the bit and W holds (holders=%#llx ex=%u basts +%d)",
              (unsigned long long)e.holders, e.ex_node, X->basts - basts0);
        CHECK(M2->dlm->ledger_tenant_attributed == att0 + 1 &&
              M2->dlm->ledger_imports_resolved == res0,
              "lap11 the bit was named at its import and never stood with no owner "
              "(attributed +%llu, named later +%llu)",
              (unsigned long long)(M2->dlm->ledger_tenant_attributed - att0),
              (unsigned long long)(M2->dlm->ledger_imports_resolved - res0));
        mxfs_dlm_unlock(W->dlm, &R11);
        settle(M2);
        vslot_blind = 0;

        /*
         * laps 12-14: the named tenant has to ANSWER.  Measured on the rig
         * (0.90.22 before this, v22a_inj6 and v22b_lap2): the bit was named
         * for its slot's tenant and stood all the same, because a tenant
         * that is still mounting parks the notification and a mounted one
         * finds nothing to release.
         *
         *  12  control, a tenant with no handler: the request waits its
         *      whole budget behind the named bit and fails
         *  13  the lock layer answers on receipt: granted within one
         *      notification
         *  14  that answer cannot take away a grant the master made: sent
         *      against a real grant it changes nothing
         */
        {
            struct mxfs_resource_id R12, R13, R14;
            struct mxfs_dlm_lock_release rel;

            R12 = res_mastered_by(M2, M2->id, R11.ino + 1);
            while (!stays_m2(&R12) || tl_page(&R12) == tl_page(&R11) ||
                   tl_page(&R12) == tl_page(&R9))
                R12 = res_mastered_by(M2, M2->id, R12.ino + 1);
            rc = lock_sync(X, &R12, MXFS_LOCK_PR, &granted);
            CHECK(rc == 0 && granted == MXFS_LOCK_PR, "lap12 X holds PR on R12 ino=%llu page=%u rc=%d",
                  (unsigned long long)R12.ino, tl_page(&R12), rc);
            settle(M2);
            /* a second bit of the same kind, for the lap that answers: the
             * control leaves its own wait queued on R12 */
            R13 = res_mastered_by(M2, M2->id, R12.ino + 1);
            while (!stays_m2(&R13) || tl_page(&R13) == tl_page(&R12))
                R13 = res_mastered_by(M2, M2->id, R13.ino + 1);
            rc = lock_sync(X, &R13, MXFS_LOCK_PR, &granted);
            CHECK(rc == 0 && granted == MXFS_LOCK_PR, "lap13 X holds PR on R13 ino=%llu page=%u rc=%d",
                  (unsigned long long)R13.ino, tl_page(&R13), rc);
            settle(M2);
            node_down(X);
            membership(ids, 2);
            mxfs_pal_sleep_ms(50);
            vhb_set(3, VHB_ACTIVE, 4000, 7010, 1);
            X = node_up(2, 4000, 7010, 3, 1);       /* no handler of any kind */
            ids[2] = X->id;
            membership(ids, 3);
            mxfs_pal_sleep_ms(50);
            j = lock_async(W, &R12, MXFS_LOCK_EX, 2);
            CHECK(!lock_wait(j, 1500), "lap12 control: the EX waits behind the named bit");
            CHECK(lock_wait(j, 10000) && j->rc != 0,
                  "lap12 control: and fails when its budget is spent rc=%d wall=%llums", j->rc,
                  (unsigned long long)(j->t1 - j->t0));
            lock_finish(j);
            rc = probe_lookup(&R12, &e);
            CHECK(rc == 0 && e.holders == (1ULL << 3) && X->basts > 0 && X->answered == 0,
                  "lap12 control: the tenant was notified and the bit still stands "
                  "(holders=%#llx basts=%d)", (unsigned long long)e.holders, X->basts);

            X->answer_unheld = 1;
            t0 = mxfs_pal_time_ms();
            rc = lock_sync(W, &R13, MXFS_LOCK_EX, &granted);
            wall = mxfs_pal_time_ms() - t0;
            CHECK(rc == 0 && granted == MXFS_LOCK_EX && wall < 1000,
                  "lap13 granted once the lock layer answered rc=%d wall=%llums", rc,
                  (unsigned long long)wall);
            rc = probe_lookup(&R13, &e);
            CHECK(rc == 0 && e.holders == 0 && e.ex_node == 3400 && X->answered > 0 &&
                  X->dlm->unheld_answers > 0,
                  "lap13 the bit is gone and W holds (holders=%#llx ex=%u answered=%d)",
                  (unsigned long long)e.holders, e.ex_node, X->answered);
            mxfs_dlm_unlock(W->dlm, &R13);
            settle(M2);

            R14 = res_mastered_by(M2, M2->id, R13.ino + 1);
            while (!stays_m2(&R14))
                R14 = res_mastered_by(M2, M2->id, R14.ino + 1);
            rc = lock_sync(X, &R14, MXFS_LOCK_PR, &granted);
            CHECK(rc == 0 && granted == MXFS_LOCK_PR, "lap14 X holds a PR the master granted rc=%d", rc);
            settle(M2);
            CHECK(mxfs_dlm_answer_unheld(X->dlm, &R14, M2->id) == -EBUSY,
                  "lap14 the lock layer does not answer for a grant its table records");
            memset(&rel, 0, sizeof(rel));
            rel.hdr.magic = MXFS_DLM_MAGIC;
            rel.hdr.version = MXFS_DLM_VERSION;
            rel.hdr.type = MXFS_MSG_LOCK_RELEASE;
            rel.hdr.length = sizeof(rel);
            rel.hdr.sender = X->id;
            rel.hdr.target = M2->id;
            rel.resource = R14;
            rel.grant_gen = MXFS_DLM_GEN_UNHELD;
            rel.owner_inc = X->inc;
            rel.owner_slot = X->slot;
            vsend(X->dlm, M2->id, &rel, sizeof(rel));   /* an answer that crossed the grant */
            mxfs_pal_sleep_ms(200);
            settle(M2);
            rc = probe_lookup(&R14, &e);
            CHECK(rc == 0 && e.holders == (1ULL << 3) &&
                  mxfs_dlm_held_mode(X->dlm, &R14) == MXFS_LOCK_PR,
                  "lap14 the master's grant stands (holders=%#llx, X holds %u)",
                  (unsigned long long)e.holders, mxfs_dlm_held_mode(X->dlm, &R14));
            rc = mxfs_dlm_unlock(X->dlm, &R14);
            settle(M2);
            rc = probe_lookup(&R14, &e);
            CHECK(e.holders == 0, "lap14 and X's own release retires it (holders=%#llx)",
                  (unsigned long long)e.holders);
        }
        node_down(X);
        printf("  INFO settled: judgements=%llu retired=%llu kept=%llu errors=%llu table_reads=%d\n",
               (unsigned long long)M2->dlm->ledger_settled_judgements,
               (unsigned long long)M2->dlm->ledger_settled_retired,
               (unsigned long long)M2->dlm->ledger_settled_kept,
               (unsigned long long)M2->dlm->ledger_settled_errors, vhb_reads);
        node_down(W);
        node_down(M2);
    }

    /*
     * ── laps 15-17: a clean departure's release-all, by page and in send
     * order (D-CLEAN-UNMOUNT-RELEASES-EVERY-GRANT-ONE-AT-A-TIME-61S-FOR-96K) ──
     *
     * 15  control (dl_relall_page_batch=0): M3 holds EX on 12 resources of one
     *     page it masters, PR on a 13th there that P holds PR on too, EX on a
     *     14th there that P waits for, EX on 6 resources of 6 other pages it
     *     masters, and PR on one resource P masters.  After its release-all no
     *     record names M3, P's PR stands, P's wait is granted, M3 holds
     *     nothing, and M3 committed once for each of its 20 local releases.
     * 16  the same with dl_relall_page_batch=1: the same end state, in one
     *     commit for the 13 releases of the shared page that have no waiter,
     *     one for the 14th with its waiter's grant (the walk's), and one for
     *     each other page: 8.
     * 16b the same with dl_relall_page_batch_pages=1 too: the same end state
     *     and the same 8 page transitions, the batch's 7 pages written as ONE
     *     store commit (page_batches +1; 0 in laps 15 and 16).
     * 17  dl_rel_pending_fifo=1: M3's PR on 40 resources P masters, released
     *     by its release-all: every release acknowledged, each acknowledgement
     *     found its record first, and the list is empty with its tail back at
     *     its head; then releases recorded in both orders alternately, all
     *     acknowledged, leave the list the same.
     */
    if (!tl_fails) {
        int arm;

        vhb_oracle = 0;
        vocc_on = 0;
        for (arm = 0; arm < 3 && !tl_fails; arm++) {
            struct vnode *M3, *P;
            struct mxfs_resource_id S[14], O[6], Rr;
            struct lock_job *j;
            const char *lap = arm == 2 ? "lap16b" : arm ? "lap16" : "lap15";
            uint32_t pg, opg[6];
            uint64_t ino, c0, dc, b0, db;
            int k, i, n, clean = 1, held = 0;

            M3 = node_up(0, 4100 + arm, 8100 + arm, 1, 1);
            P = node_up(1, 4200 + arm, 8200 + arm, 2, 1);
            ids[0] = M3->id; ids[1] = P->id;
            membership(ids, 2);
            mxfs_pal_sleep_ms(50);
            S[0] = res_mastered_by(M3, M3->id, 900000 + 100000 * (uint64_t)arm);
            pg = tl_page(&S[0]);
            for (n = 1, ino = S[0].ino + 1; n < 14; ino++) {
                struct mxfs_resource_id r = S[0];

                r.ino = ino;
                if (tl_page(&r) == pg)
                    S[n++] = r;
            }
            for (k = 0, ino = S[13].ino + 1; k < 6; k++) {
                for (;;) {
                    int seen;

                    O[k] = res_mastered_by(M3, M3->id, ino);
                    ino = O[k].ino + 1;
                    opg[k] = tl_page(&O[k]);
                    seen = opg[k] == pg;
                    for (i = 0; i < k; i++)
                        if (opg[i] == opg[k])
                            seen = 1;
                    if (!seen)
                        break;
                }
            }
            Rr = res_mastered_by(M3, P->id, 990000 + 100000 * (uint64_t)arm);
            printf("  %s page=%u S0..S13 ino=%llu..%llu Rr ino=%llu\n", lap, pg,
                   (unsigned long long)S[0].ino, (unsigned long long)S[13].ino,
                   (unsigned long long)Rr.ino);

            for (k = 0; k < 12; k++) {
                rc = lock_sync(M3, &S[k], MXFS_LOCK_EX, &granted);
                CHECK(rc == 0 && granted == MXFS_LOCK_EX, "%s M3 EX on S%d rc=%d", lap, k, rc);
            }
            rc = lock_sync(M3, &S[12], MXFS_LOCK_PR, &granted);
            CHECK(rc == 0 && granted == MXFS_LOCK_PR, "%s M3 PR on S12 rc=%d", lap, rc);
            rc = lock_sync(P, &S[12], MXFS_LOCK_PR, &granted);
            CHECK(rc == 0 && granted == MXFS_LOCK_PR, "%s P PR on S12 rc=%d", lap, rc);
            rc = lock_sync(M3, &S[13], MXFS_LOCK_EX, &granted);
            CHECK(rc == 0 && granted == MXFS_LOCK_EX, "%s M3 EX on S13 rc=%d", lap, rc);
            for (k = 0; k < 6; k++) {
                rc = lock_sync(M3, &O[k], MXFS_LOCK_EX, &granted);
                CHECK(rc == 0 && granted == MXFS_LOCK_EX, "%s M3 EX on O%d rc=%d", lap, k, rc);
            }
            rc = lock_sync(M3, &Rr, MXFS_LOCK_PR, &granted);
            CHECK(rc == 0 && granted == MXFS_LOCK_PR, "%s M3 PR on Rr (master P) rc=%d", lap, rc);
            settle(M3);
            j = lock_async(P, &S[13], MXFS_LOCK_EX, 40);
            mxfs_pal_sleep_ms(300);
            CHECK(!j->done, "%s P waits behind M3's EX on S13 (done=%d)", lap, j->done);

            mxfs_dl_relall_page_batch = arm != 0;
            mxfs_dl_relall_page_batch_pages = arm == 2;
            c0 = M3->ledger.commits;
            b0 = M3->ledger.page_batches;
            mxfs_dlm_release_all(M3->dlm);
            dc = M3->ledger.commits - c0;
            db = M3->ledger.page_batches - b0;
            mxfs_dl_relall_page_batch = 0;
            mxfs_dl_relall_page_batch_pages = 0;
            CHECK(lock_wait(j, 5000) && j->rc == 0 && j->granted == MXFS_LOCK_EX,
                  "%s P's wait on S13 granted by the release-all (done=%d rc=%d granted=%u)",
                  lap, j->done, j->rc, j->granted);
            lock_finish(j);
            settle(M3);

            for (k = 0; k < 21; k++) {
                const struct mxfs_resource_id *x = k < 14 ? &S[k] : k < 20 ? &O[k - 14] : &Rr;

                rc = probe_lookup(x, &e);
                if (rc || e.ex_node == M3->id || (e.holders & (1ULL << M3->slot))) {
                    clean = 0;
                    printf("  %s record of ino=%llu still names M3: rc=%d state=%u "
                           "holders=%#llx ex=%u\n", lap, (unsigned long long)x->ino, rc,
                           e.state, (unsigned long long)e.holders, e.ex_node);
                }
                if (mxfs_dlm_held_mode(M3->dlm, x) != MXFS_LOCK_NL)
                    held++;
            }
            CHECK(clean, "%s no record names M3 after its release-all", lap);
            CHECK(held == 0, "%s M3 holds nothing (%d still held)", lap, held);
            rc = probe_lookup(&S[12], &e);
            CHECK(rc == 0 && e.holders == (1ULL << P->slot) && e.ex_node == 0,
                  "%s P's PR on S12 stands alone (holders=%#llx ex=%u)", lap,
                  (unsigned long long)e.holders, e.ex_node);
            rc = probe_lookup(&S[13], &e);
            CHECK(rc == 0 && e.ex_node == P->id && e.holders == 0,
                  "%s the platter names P the holder of S13 (ex=%u holders=%#llx)", lap,
                  e.ex_node, (unsigned long long)e.holders);
            if (arm == 0)
                CHECK(dc == 20, "%s one commit a local release (commits +%llu)", lap,
                      (unsigned long long)dc);
            else
                CHECK(dc == 8, "%s one commit for the shared page's 13, one for S13 with "
                      "P's grant, one for each other page (commits +%llu)", lap,
                      (unsigned long long)dc);
            CHECK(db == (arm == 2 ? 1u : 0u), "%s multi-page store commits +%llu (want %d)",
                  lap, (unsigned long long)db, arm == 2);
            mxfs_dlm_unlock(P->dlm, &S[13]);
            mxfs_dlm_unlock(P->dlm, &S[12]);
            settle(M3);
            node_down(P);
            node_down(M3);
        }

        if (!tl_fails) {
            struct vnode *M3, *P;
            struct mxfs_resource_id Q[40];
            uint64_t ino;
            int k, clean = 1;

            M3 = node_up(0, 4300, 8300, 1, 1);
            P = node_up(1, 4400, 8400, 2, 1);
            ids[0] = M3->id; ids[1] = P->id;
            membership(ids, 2);
            mxfs_pal_sleep_ms(50);
            for (k = 0, ino = 1200000; k < 40; k++) {
                Q[k] = res_mastered_by(M3, P->id, ino);
                ino = Q[k].ino + 1;
                rc = lock_sync(M3, &Q[k], MXFS_LOCK_PR, &granted);
                CHECK(rc == 0 && granted == MXFS_LOCK_PR, "lap17 M3 PR on Q%d rc=%d", k, rc);
            }
            settle(M3);
            mxfs_dl_rel_pending_fifo = 1;
            mxfs_dlm_release_all(M3->dlm);
            settle(M3);
            for (k = 0; k < 40; k++) {
                rc = probe_lookup(&Q[k], &e);
                if (rc || (e.holders & (1ULL << M3->slot)))
                    clean = 0;
            }
            CHECK(clean, "lap17 every release reached P's records");
            mxfs_pal_mutex_lock(M3->dlm->rel_lock);
            CHECK(M3->dlm->rel_pending == NULL && M3->dlm->rel_pending_len == 0 &&
                  M3->dlm->rel_pending_tailp == &M3->dlm->rel_pending,
                  "lap17 the list is empty and its tail is its head (len=%u)",
                  M3->dlm->rel_pending_len);
            CHECK(M3->dlm->rel_ack_searches >= 40 &&
                  M3->dlm->rel_ack_steps == M3->dlm->rel_ack_searches,
                  "lap17 each acknowledgement found its record first (searches=%llu steps=%llu)",
                  (unsigned long long)M3->dlm->rel_ack_searches,
                  (unsigned long long)M3->dlm->rel_ack_steps);
            mxfs_pal_mutex_unlock(M3->dlm->rel_lock);

            /* releases recorded at the head and the tail alternately */
            for (k = 0; k < 20; k++) {
                rc = lock_sync(M3, &Q[k], MXFS_LOCK_PR, &granted);
                CHECK(rc == 0 && granted == MXFS_LOCK_PR, "lap17 M3 PR again on Q%d rc=%d", k, rc);
            }
            settle(M3);
            for (k = 0; k < 20; k++) {
                mxfs_dl_rel_pending_fifo = k & 1;
                rc = mxfs_dlm_unlock(M3->dlm, &Q[k]);
                CHECK(rc == 0, "lap17 unlock Q%d rc=%d", k, rc);
            }
            mxfs_dl_rel_pending_fifo = 0;
            settle(M3);
            mxfs_pal_mutex_lock(M3->dlm->rel_lock);
            CHECK(M3->dlm->rel_pending == NULL && M3->dlm->rel_pending_len == 0 &&
                  M3->dlm->rel_pending_tailp == &M3->dlm->rel_pending,
                  "lap17 after both orders the list is empty and its tail is its head (len=%u)",
                  M3->dlm->rel_pending_len);
            mxfs_pal_mutex_unlock(M3->dlm->rel_lock);
            node_down(P);
            node_down(M3);
        }
    }

    /*
     * ── laps 18-19: a departing master's page, asked for by the peer that
     * masters it without it (dl_depart_route_around,
     * D-SURVIVOR-LOCK-REQS-TO-A-DEPARTING-MASTER-WAIT-OUT-ITS-TEARDOWN) ──
     *
     * D masters a page.  It holds EX on Q0-Q2 and Q5 there and PR on Q3,
     * which S holds PR on too.  S queues an EX on Q5 behind D's while D is
     * still mounted.  D's teardown begins (its receive path drops requests,
     * as the mount layer's quiesce does), S asks for EX on Q4 of the same
     * page, then D reaches the point where it announces.
     * 18  control (dl_depart_route_around=0): nothing is announced; both of
     *     S's requests are still waiting 1.5 s later, and are granted only
     *     once D's release-all, hand-off pass and GOODBYE (S's view becomes
     *     {S}) have run.
     * 19  dl_depart_route_around=1: D announces; S wakes both requests and
     *     masters the page without D, asks D for it, and D releases its five
     *     grants there (promoting S's queued EX on Q5) and hands the page
     *     over.  S's EX on Q4 is granted within 1 s, before D's release-all
     *     has run, and so is its queued EX on Q5: the grant D's release
     *     promoted, imported with the page, answers it once.  After D's
     *     release-all, hand-off pass and GOODBYE no record names D, S's PR on
     *     Q3 stands alone, the platter names S the holder of Q4 and Q5, and
     *     S's releases leave the records clean.
     */
    if (!tl_fails) {
        int arm;

        vhb_oracle = 0;
        vocc_on = 0;
        for (arm = 0; arm < 2 && !tl_fails; arm++) {
            struct vnode *D, *S;
            struct mxfs_resource_id Q[6];
            struct lock_job *j, *jq;
            const char *lap = arm ? "lap19" : "lap18";
            mxfs_node_id_t did;
            uint16_t dslot;
            uint32_t pg;
            uint64_t ino, ta, d_asks, d_rel;
            int k, n, told, d_drops, clean = 1;

            D = node_up(0, 4500 + arm, 8500 + arm, 1, 1);
            S = node_up(1, 4600 + arm, 8600 + arm, 2, 1);
            did = D->id;
            dslot = D->slot;
            ids[0] = D->id; ids[1] = S->id;
            membership(ids, 2);
            mxfs_pal_sleep_ms(50);
            Q[0] = res_mastered_by(D, D->id, 1300000 + 100000 * (uint64_t)arm);
            pg = tl_page(&Q[0]);
            for (n = 1, ino = Q[0].ino + 1; n < 6; ino++) {
                struct mxfs_resource_id r = Q[0];

                r.ino = ino;
                if (tl_page(&r) == pg)
                    Q[n++] = r;
            }
            printf("  %s page=%u Q0..Q5 ino=%llu..%llu\n", lap, pg,
                   (unsigned long long)Q[0].ino, (unsigned long long)Q[5].ino);
            for (k = 0; k < 3; k++) {
                rc = lock_sync(D, &Q[k], MXFS_LOCK_EX, &granted);
                CHECK(rc == 0 && granted == MXFS_LOCK_EX, "%s D EX on Q%d rc=%d", lap, k, rc);
            }
            rc = lock_sync(D, &Q[3], MXFS_LOCK_PR, &granted);
            CHECK(rc == 0 && granted == MXFS_LOCK_PR, "%s D PR on Q3 rc=%d", lap, rc);
            rc = lock_sync(S, &Q[3], MXFS_LOCK_PR, &granted);
            CHECK(rc == 0 && granted == MXFS_LOCK_PR, "%s S PR on Q3 rc=%d", lap, rc);
            rc = lock_sync(D, &Q[5], MXFS_LOCK_EX, &granted);
            CHECK(rc == 0 && granted == MXFS_LOCK_EX, "%s D EX on Q5 rc=%d", lap, rc);
            settle(D);
            jq = lock_async(S, &Q[5], MXFS_LOCK_EX, 40);
            mxfs_pal_sleep_ms(300);
            CHECK(!jq->done, "%s S's EX on Q5 waits behind D's (done=%d)", lap, jq->done);

            D->teardown = 1;            /* D's teardown begins */
            j = lock_async(S, &Q[4], MXFS_LOCK_EX, 40);
            mxfs_pal_sleep_ms(200);
            CHECK(!j->done, "%s S's EX on Q4, sent after D's teardown began, waits (done=%d)",
                  lap, j->done);
            mxfs_dl_depart_route_around = arm;
            D->dlm->shutting_down = true;
            ta = mxfs_pal_time_ms();
            told = mxfs_dlm_depart_announce(D->dlm, 200);
            CHECK(told == arm, "%s the announcement told %d peer(s)", lap, told);
            if (!arm) {
                mxfs_pal_sleep_ms(1500);
                CHECK(!j->done && !jq->done,
                      "%s control: both of S's requests still wait for D's teardown (done=%d/%d)",
                      lap, j->done, jq->done);
            } else {
                CHECK(lock_wait(j, 1000) && j->rc == 0 && j->granted == MXFS_LOCK_EX,
                      "%s S's EX on Q4 granted within 1 s of the announcement "
                      "(done=%d rc=%d granted=%u ms=%llu)", lap, j->done, j->rc, j->granted,
                      (unsigned long long)(j->done ? j->t1 - ta : 0));
                CHECK(lock_wait(jq, 2000) && jq->rc == 0 && jq->granted == MXFS_LOCK_EX,
                      "%s S's EX on Q5, queued at D before its teardown, granted "
                      "(done=%d rc=%d granted=%u ms=%llu)", lap, jq->done, jq->rc, jq->granted,
                      (unsigned long long)(jq->done ? jq->t1 - ta : 0));
                CHECK(D->dlm->depart_asks_served >= 1 && D->dlm->depart_ask_released == 5 &&
                      D->dlm->depart_ask_release_fail == 0,
                      "%s D served the ask with its five grants on the page released first "
                      "(asks=%llu released=%llu fail=%llu)", lap,
                      (unsigned long long)D->dlm->depart_asks_served,
                      (unsigned long long)D->dlm->depart_ask_released,
                      (unsigned long long)D->dlm->depart_ask_release_fail);
                CHECK(S->dlm->route_rx == 1 && S->dlm->route_woken >= 2,
                      "%s S took the announcement and woke both requests (rx=%llu woken=%llu)",
                      lap, (unsigned long long)S->dlm->route_rx,
                      (unsigned long long)S->dlm->route_woken);
                CHECK(S->dlm->page_state && S->dlm->page_state[pg] == DLM_PS_MINE,
                      "%s the page is S's (state=%u)", lap,
                      S->dlm->page_state ? S->dlm->page_state[pg] : 255);
                rc = probe_lookup(&Q[0], &e);
                CHECK(rc == 0 && e.ex_node != did,
                      "%s D's EX on Q0 was released before the hand-off (ex=%u)", lap, e.ex_node);
            }

            /* the rest of D's teardown, then its GOODBYE: S's view is {S} */
            mxfs_dlm_release_all(D->dlm);
            mxfs_dlm_handoff_depart(D->dlm);
            settle(S);
            d_asks = D->dlm->depart_asks_served;
            d_rel = D->dlm->depart_ask_released;
            d_drops = D->teardown_drops;
            node_down(D);
            ids[0] = S->id;
            membership(ids, 1);
            CHECK(lock_wait(j, 5000) && j->rc == 0 && j->granted == MXFS_LOCK_EX,
                  "%s S holds EX on Q4 once D has gone (done=%d rc=%d granted=%u)", lap, j->done,
                  j->rc, j->granted);
            CHECK(lock_wait(jq, 5000) && jq->rc == 0 && jq->granted == MXFS_LOCK_EX,
                  "%s S holds EX on Q5 once D has gone (done=%d rc=%d granted=%u)", lap,
                  jq->done, jq->rc, jq->granted);
            lock_finish(j);
            lock_finish(jq);
            settle(S);
            for (k = 0; k < 6; k++) {
                rc = probe_lookup(&Q[k], &e);
                if (rc || e.ex_node == did || (e.holders & (1ULL << dslot))) {
                    clean = 0;
                    printf("  %s record of Q%d names D: rc=%d state=%u holders=%#llx ex=%u\n",
                           lap, k, rc, e.state, (unsigned long long)e.holders, e.ex_node);
                }
            }
            CHECK(clean, "%s no record names D", lap);
            rc = probe_lookup(&Q[3], &e);
            CHECK(rc == 0 && e.holders == (1ULL << S->slot) && e.ex_node == 0,
                  "%s S's PR on Q3 stands alone (holders=%#llx ex=%u)", lap,
                  (unsigned long long)e.holders, e.ex_node);
            for (k = 4; k < 6; k++) {
                rc = probe_lookup(&Q[k], &e);
                CHECK(rc == 0 && e.ex_node == S->id && e.holders == 0,
                      "%s the platter names S the holder of Q%d (ex=%u holders=%#llx)", lap, k,
                      e.ex_node, (unsigned long long)e.holders);
            }
            CHECK(mxfs_dlm_held_mode(S->dlm, &Q[3]) == MXFS_LOCK_PR &&
                  mxfs_dlm_held_mode(S->dlm, &Q[4]) == MXFS_LOCK_EX &&
                  mxfs_dlm_held_mode(S->dlm, &Q[5]) == MXFS_LOCK_EX,
                  "%s S holds PR on Q3 and EX on Q4 and Q5 (%u %u %u)", lap,
                  mxfs_dlm_held_mode(S->dlm, &Q[3]), mxfs_dlm_held_mode(S->dlm, &Q[4]),
                  mxfs_dlm_held_mode(S->dlm, &Q[5]));
            for (k = 3; k < 6; k++) {
                rc = mxfs_dlm_unlock(S->dlm, &Q[k]);
                CHECK(rc == 0, "%s S unlock Q%d rc=%d", lap, k, rc);
            }
            settle(S);
            for (k = 3; k < 6; k++)
                holders_clean(&Q[k], lap);
            printf("  INFO %s D asks=%llu released=%llu teardown_drops=%d S rx=%llu woken=%llu "
                   "unsent=%llu\n", lap, (unsigned long long)d_asks,
                   (unsigned long long)d_rel, d_drops,
                   (unsigned long long)S->dlm->route_rx,
                   (unsigned long long)S->dlm->route_woken,
                   (unsigned long long)S->dlm->route_unsent);
            node_down(S);
            mxfs_dl_depart_route_around = 0;
        }
    }

    /*
     * ── laps 20-21: three members, one announced: a survivor's own page stays
     * where its requests are routed (dl_depart_route_around) ──
     *
     * A, B and D are members, in that order.  A masters page P under the full
     * view (P % 3 == 0) while the view without D maps it to B (P % 2 == 1).  A
     * takes EX on R0 there.  D's teardown begins and D announces; then a
     * hand-off scan runs on A (handoff_scan set by hand, as a stale target, a
     * relay activation or an on-demand takeover sets it during a real
     * departure), and A asks for EX on R1, a second resource of P.
     * 20  control (dl_depart_route_around=0): nothing is announced, the scan
     *     finds nothing to move, A keeps P and R1 is granted at once.
     * 21  dl_depart_route_around=1: D announces to both.  Requests for P still
     *     route to A, since only D's pages move, so the scan must leave P with
     *     A as well: A keeps P, B is handed nothing, R1 is granted within 1 s.
     * Then D's release-all, hand-off pass and GOODBYE (the view becomes
     * {A, B}), A's releases, and the records clean.
     */
    /* the scenario needs a page of A's that the view without D gives to B, a page moving
     * between two members that stay: rendezvous mastership (dl_page_master_hrw) never does
     * that, so under it these laps cannot be built and are skipped, saying so */
    if (!tl_fails && mxfs_dl_page_master_hrw)
        printf("  SKIP lap20 lap21: under rendezvous mastership no page of A's moves to B "
               "when D leaves; the laps' page cannot exist\n");
    if (!tl_fails && !mxfs_dl_page_master_hrw) {
        int arm;

        for (arm = 0; arm < 2 && !tl_fails; arm++) {
            struct vnode *A, *B, *D;
            struct mxfs_resource_id R[2];
            struct lock_job *j;
            const char *lap = arm ? "lap21" : "lap20";
            uint32_t pg;
            uint64_t ino, ta;
            int k, told, b_frozen0;

            A = node_up(0, 4700 + arm, 8700 + arm, 1, 1);
            B = node_up(1, 4800 + arm, 8800 + arm, 2, 1);
            D = node_up(2, 4900 + arm, 8900 + arm, 3, 1);
            ids[0] = A->id; ids[1] = B->id; ids[2] = D->id;
            membership(ids, 3);
            mxfs_pal_sleep_ms(50);
            /* P: A's under {A, B, D}, B's under {A, B} */
            ino = 1500000 + 100000 * (uint64_t)arm;
            for (;;) {
                R[0] = res_mastered_by(A, A->id, ino);
                pg = tl_page(&R[0]);
                if (pg % 2 == 1)
                    break;
                ino = R[0].ino + 1;
            }
            for (ino = R[0].ino + 1; ; ino++) {
                R[1] = R[0];
                R[1].ino = ino;
                if (tl_page(&R[1]) == pg)
                    break;
            }
            printf("  %s page=%u R0=%llu R1=%llu\n", lap, pg,
                   (unsigned long long)R[0].ino, (unsigned long long)R[1].ino);
            rc = lock_sync(A, &R[0], MXFS_LOCK_EX, &granted);
            CHECK(rc == 0 && granted == MXFS_LOCK_EX, "%s A EX on R0 rc=%d", lap, rc);
            CHECK(A->dlm->page_state && A->dlm->page_state[pg] == DLM_PS_MINE,
                  "%s the page is A's before the departure (state=%u)", lap,
                  A->dlm->page_state ? A->dlm->page_state[pg] : 255);
            settle(A);
            b_frozen0 = B->handoff_rx[MXFS_HANDOFF_FROZEN];

            D->teardown = 1;            /* D's teardown begins */
            mxfs_dl_depart_route_around = arm;
            D->dlm->shutting_down = true;
            told = mxfs_dlm_depart_announce(D->dlm, 0);
            CHECK(told == 2 * arm, "%s the announcement told %d peer(s)", lap, told);
            mxfs_pal_sleep_ms(100);     /* the announcement is taken */
            A->dlm->handoff_scan = true;
            mxfs_pal_sleep_ms(400);     /* ~20 ticks: the scan has run */
            ta = mxfs_pal_time_ms();
            j = lock_async(A, &R[1], MXFS_LOCK_EX, 40);
            CHECK(lock_wait(j, 1000) && j->rc == 0 && j->granted == MXFS_LOCK_EX,
                  "%s A's EX on R1 granted within 1 s (done=%d rc=%d granted=%u ms=%llu)", lap,
                  j->done, j->rc, j->granted, (unsigned long long)(j->done ? j->t1 - ta : 0));
            CHECK(A->dlm->page_state[pg] == DLM_PS_MINE,
                  "%s A kept the page through the scan (state=%u)", lap, A->dlm->page_state[pg]);
            CHECK(B->handoff_rx[MXFS_HANDOFF_FROZEN] == b_frozen0 &&
                  (!B->dlm->page_state || B->dlm->page_state[pg] != DLM_PS_MINE),
                  "%s B was handed nothing (frozen_rx %d->%d state=%u)", lap, b_frozen0,
                  B->handoff_rx[MXFS_HANDOFF_FROZEN],
                  B->dlm->page_state ? B->dlm->page_state[pg] : 255);

            /* the rest of D's teardown, then its GOODBYE: the view is {A, B} */
            mxfs_dlm_release_all(D->dlm);
            mxfs_dlm_handoff_depart(D->dlm);
            settle(A);
            node_down(D);
            ids[0] = A->id; ids[1] = B->id;
            membership(ids, 2);
            CHECK(lock_wait(j, 5000) && j->rc == 0 && j->granted == MXFS_LOCK_EX,
                  "%s A holds EX on R1 once D has gone (done=%d rc=%d)", lap, j->done, j->rc);
            lock_finish(j);
            settle(A);
            for (k = 0; k < 2; k++) {
                rc = mxfs_dlm_unlock(A->dlm, &R[k]);
                CHECK(rc == 0, "%s A unlock R%d rc=%d", lap, k, rc);
            }
            settle(A);
            for (k = 0; k < 2; k++)
                holders_clean(&R[k], lap);
            node_down(B);
            node_down(A);
            mxfs_dl_depart_route_around = 0;
        }
    }

    /*
     * ── laps 22-23: three members, one announced: a page of the departing
     * node that nobody has touched yet, asked of the bootstrap node by the
     * survivor that owns it without the departing node (dl_depart_route_around) ──
     *
     * A (the bootstrap node: the lowest slot), B and D are members.  Page P is
     * D's under the full view (P % 3 == 2) and B's under the view without D
     * (P % 2 == 1), and UNOWNED on the platter.  D's teardown begins and D
     * announces; B asks for EX on R, a resource of P.
     * 22  control (dl_depart_route_around=0): B's request goes to D, which
     *     drops it; it still waits 1.5 s later, and is granted once D's
     *     GOODBYE has made P B's under the view.
     * 23  dl_depart_route_around=1: B routes R to itself and asks the
     *     bootstrap node for the UNOWNED page; A gives it to B, P's owner
     *     without D (where its requests are routed), and R is granted within
     *     1 s with no ask deferred.
     */
    if (!tl_fails) {
        int arm;

        for (arm = 0; arm < 2 && !tl_fails; arm++) {
            struct vnode *A, *B, *D;
            struct mxfs_resource_id R;
            struct lock_job *j;
            const char *lap = arm ? "lap23" : "lap22";
            uint32_t pg;
            uint64_t ino, ta, a_defers0;
            int told;

            A = node_up(0, 5100 + arm, 9100 + arm, 1, 1);
            B = node_up(1, 5200 + arm, 9200 + arm, 2, 1);
            D = node_up(2, 5300 + arm, 9300 + arm, 3, 1);
            ids[0] = A->id; ids[1] = B->id; ids[2] = D->id;
            membership(ids, 3);
            mxfs_pal_sleep_ms(50);
            /* P: D's under {A, B, D}, B's under {A, B} (asked of the routing, so it
             * holds under either mapping; under the modulo one that is P % 2 == 1) */
            ino = 1700000 + 100000 * (uint64_t)arm;
            for (;;) {
                mxfs_node_id_t ab[2] = { A->id, B->id };

                R = res_mastered_by(A, D->id, ino);
                pg = tl_page(&R);
                if (master_under(ab, 2, &R) == B->id)
                    break;
                ino = R.ino + 1;
            }
            printf("  %s page=%u R=%llu\n", lap, pg, (unsigned long long)R.ino);
            a_defers0 = A->dlm->handoff_defers;

            D->teardown = 1;            /* D's teardown begins */
            mxfs_dl_depart_route_around = arm;
            D->dlm->shutting_down = true;
            told = mxfs_dlm_depart_announce(D->dlm, 0);
            CHECK(told == 2 * arm, "%s the announcement told %d peer(s)", lap, told);
            mxfs_pal_sleep_ms(100);     /* the announcement is taken */
            ta = mxfs_pal_time_ms();
            j = lock_async(B, &R, MXFS_LOCK_EX, 40);
            if (!arm) {
                mxfs_pal_sleep_ms(1500);
                CHECK(!j->done, "%s control: B's request still waits for D's teardown (done=%d)",
                      lap, j->done);
            } else {
                CHECK(lock_wait(j, 1000) && j->rc == 0 && j->granted == MXFS_LOCK_EX,
                      "%s B's EX on R granted within 1 s (done=%d rc=%d granted=%u ms=%llu)", lap,
                      j->done, j->rc, j->granted,
                      (unsigned long long)(j->done ? j->t1 - ta : 0));
                CHECK(B->dlm->page_state && B->dlm->page_state[pg] == DLM_PS_MINE,
                      "%s the page is B's (state=%u)", lap,
                      B->dlm->page_state ? B->dlm->page_state[pg] : 255);
                CHECK(A->dlm->handoff_defers == a_defers0,
                      "%s A deferred no ask (defers %llu->%llu)", lap,
                      (unsigned long long)a_defers0,
                      (unsigned long long)A->dlm->handoff_defers);
            }

            /* the rest of D's teardown, then its GOODBYE: the view is {A, B} */
            mxfs_dlm_release_all(D->dlm);
            mxfs_dlm_handoff_depart(D->dlm);
            settle(A);
            node_down(D);
            ids[0] = A->id; ids[1] = B->id;
            membership(ids, 2);
            CHECK(lock_wait(j, 5000) && j->rc == 0 && j->granted == MXFS_LOCK_EX,
                  "%s B holds EX on R once D has gone (done=%d rc=%d)", lap, j->done, j->rc);
            lock_finish(j);
            settle(A);
            rc = mxfs_dlm_unlock(B->dlm, &R);
            CHECK(rc == 0, "%s B unlock R rc=%d", lap, rc);
            settle(A);
            holders_clean(&R, lap);
            node_down(B);
            node_down(A);
            mxfs_dl_depart_route_around = 0;
        }
    }
    /*
     * ── laps 24-26: inode reclaim's releases staged and committed a ledger
     * page at a time (dl_reclaim_page_batch,
     * D-2NETMESH-CONCURRENT-UNTAR-UNDER-SHARED-PARENT-OVER-450S-VS-XFS-9S-0-90-132) ──
     *
     * 24  the single way (no batch, the switch's control): M holds EX on 10
     *     resources of one page it masters; each release commits once (+10)
     *     and no record names M after.
     * 25  the same 10 offered to a batch: each is staged and nothing is
     *     committed until the flush, which commits all 10 in ONE transition:
     *     the same end state, staged +10 applied +10.
     * 26  with the 10 staged, P asks EX on S3 and M itself asks EX on S5 again
     *     (an inode instantiated again after its reclaim): neither is answered
     *     before the flush and both are granted after it; S3's release went
     *     the single way with P's grant (single +1) and the other 9 in one page
     *     commit (applied +9); M's acquire met its own staged release
     *     (own_retry rose).  Then a resource P waits on behind M's EX and one P
     *     masters are offered to a batch: neither is staged (sync +2), both
     *     are released and P's wait is granted.
     */
    if (!tl_fails) {
        int arm;

        vhb_oracle = 0;
        vocc_on = 0;
        for (arm = 0; arm < 3 && !tl_fails; arm++) {
            struct vnode *M4, *P;
            struct mxfs_resource_id S[10], Wr, Rp;
            struct mxfs_dlm_relbatch *rb;
            struct lock_job *jp = NULL, *jm = NULL, *jw;
            const char *lap = arm == 0 ? "lap24" : arm == 1 ? "lap25" : "lap26";
            uint32_t pg;
            uint64_t ino, c0, dc;
            int k, n, clean = 1, held = 0;
            int staged0, applied0, single0, sync0, retry0;

            M4 = node_up(0, 5400 + arm, 9400 + arm, 1, 1);
            P = node_up(1, 5500 + arm, 9500 + arm, 2, 1);
            ids[0] = M4->id; ids[1] = P->id;
            membership(ids, 2);
            mxfs_pal_sleep_ms(50);
            S[0] = res_mastered_by(M4, M4->id, 2400000 + 100000 * (uint64_t)arm);
            pg = tl_page(&S[0]);
            for (n = 1, ino = S[0].ino + 1; n < 10; ino++) {
                struct mxfs_resource_id r = S[0];

                r.ino = ino;
                if (tl_page(&r) == pg)
                    S[n++] = r;
            }
            printf("  %s page=%u S0..S9 ino=%llu..%llu\n", lap, pg,
                   (unsigned long long)S[0].ino, (unsigned long long)S[9].ino);
            for (k = 0; k < 10; k++) {
                rc = lock_sync(M4, &S[k], MXFS_LOCK_EX, &granted);
                CHECK(rc == 0 && granted == MXFS_LOCK_EX, "%s M EX on S%d rc=%d", lap, k, rc);
            }
            settle(M4);
            staged0 = atomic_read(&mxfs_dl_rcb_staged);
            applied0 = atomic_read(&mxfs_dl_rcb_applied);
            single0 = atomic_read(&mxfs_dl_rcb_single);
            sync0 = atomic_read(&mxfs_dl_rcb_sync);
            retry0 = atomic_read(&mxfs_dl_rcb_own_retry);

            mxfs_dl_reclaim_page_batch = arm > 0;
            rb = mxfs_dlm_relbatch_begin(M4->dlm);
            CHECK(arm == 0 ? rb == NULL : rb != NULL, "%s batch %s with the switch at %d", lap,
                  rb ? "opened" : "not opened", mxfs_dl_reclaim_page_batch);
            c0 = M4->ledger.commits;
            for (k = 0; k < 10; k++) {
                rc = mxfs_dlm_unlock_batched(M4->dlm, rb, &S[k], MXFS_TAUTH_OPEN_NONE);
                CHECK(rc == 0, "%s release of S%d rc=%d", lap, k, rc);
            }
            if (arm > 0) {
                CHECK(M4->ledger.commits == c0, "%s nothing committed while staged (+%llu)",
                      lap, (unsigned long long)(M4->ledger.commits - c0));
                CHECK(atomic_read(&mxfs_dl_rcb_staged) - staged0 == 10, "%s staged +%d", lap,
                      atomic_read(&mxfs_dl_rcb_staged) - staged0);
            }
            if (arm == 2) {
                jp = lock_async(P, &S[3], MXFS_LOCK_EX, 40);
                jm = lock_async(M4, &S[5], MXFS_LOCK_EX, 200);
                mxfs_pal_sleep_ms(300);
                CHECK(!jp->done && !jm->done,
                      "%s P's EX on S3 and M's own EX on S5 wait for the flush (done=%d/%d)",
                      lap, jp->done, jm->done);
            }
            mxfs_dlm_relbatch_end(M4->dlm, rb);
            mxfs_dl_reclaim_page_batch = 0;
            if (arm == 2) {
                CHECK(lock_wait(jp, 5000) && jp->rc == 0 && jp->granted == MXFS_LOCK_EX,
                      "%s P's EX on S3 granted after the flush (done=%d rc=%d)", lap,
                      jp->done, jp->rc);
                CHECK(lock_wait(jm, 5000) && jm->rc == 0 && jm->granted == MXFS_LOCK_EX,
                      "%s M's own EX on S5 granted after the flush (done=%d rc=%d)", lap,
                      jm->done, jm->rc);
                lock_finish(jp);
                lock_finish(jm);
            }
            settle(M4);
            dc = M4->ledger.commits - c0;

            for (k = 0; k < 10; k++) {
                bool p3 = arm == 2 && k == 3, m5 = arm == 2 && k == 5;

                rc = probe_lookup(&S[k], &e);
                if (rc || (m5 ? e.ex_node != M4->id :
                           (e.ex_node == M4->id || (e.holders & (1ULL << M4->slot)))) ||
                    (p3 && e.ex_node != P->id)) {
                    clean = 0;
                    printf("  %s record of S%d ino=%llu: rc=%d state=%u holders=%#llx ex=%u\n",
                           lap, k, (unsigned long long)S[k].ino, rc, e.state,
                           (unsigned long long)e.holders, e.ex_node);
                }
                if (!m5 && mxfs_dlm_held_mode(M4->dlm, &S[k]) != MXFS_LOCK_NL)
                    held++;
            }
            CHECK(clean, "%s every record as expected after the releases", lap);
            CHECK(held == 0, "%s M holds nothing it released (%d still held)", lap, held);
            if (arm == 0)
                CHECK(dc == 10, "%s one commit a release (commits +%llu)", lap,
                      (unsigned long long)dc);
            if (arm == 1) {
                CHECK(dc == 1, "%s the page's 10 releases in one commit (commits +%llu)", lap,
                      (unsigned long long)dc);
                CHECK(atomic_read(&mxfs_dl_rcb_applied) - applied0 == 10 &&
                      atomic_read(&mxfs_dl_rcb_single) == single0,
                      "%s applied +%d single +%d", lap,
                      atomic_read(&mxfs_dl_rcb_applied) - applied0,
                      atomic_read(&mxfs_dl_rcb_single) - single0);
            }
            if (arm == 2) {
                CHECK(atomic_read(&mxfs_dl_rcb_applied) - applied0 == 9 &&
                      atomic_read(&mxfs_dl_rcb_single) - single0 == 1,
                      "%s applied +%d single +%d (commits +%llu)", lap,
                      atomic_read(&mxfs_dl_rcb_applied) - applied0,
                      atomic_read(&mxfs_dl_rcb_single) - single0, (unsigned long long)dc);
                CHECK(atomic_read(&mxfs_dl_rcb_own_retry) > retry0,
                      "%s M's acquire met its own staged release (own_retry +%d)", lap,
                      atomic_read(&mxfs_dl_rcb_own_retry) - retry0);
                rc = mxfs_dlm_unlock(P->dlm, &S[3]);
                CHECK(rc == 0, "%s P unlock S3 rc=%d", lap, rc);
                rc = mxfs_dlm_unlock(M4->dlm, &S[5]);
                CHECK(rc == 0, "%s M unlock S5 rc=%d", lap, rc);
                settle(M4);

                /* not staged: a waiter behind the grant, another master */
                Wr = res_mastered_by(M4, M4->id, S[9].ino + 1000);
                Rp = res_mastered_by(M4, P->id, S[9].ino + 2000);
                rc = lock_sync(M4, &Wr, MXFS_LOCK_EX, &granted);
                CHECK(rc == 0 && granted == MXFS_LOCK_EX, "%s M EX on W rc=%d", lap, rc);
                rc = lock_sync(M4, &Rp, MXFS_LOCK_PR, &granted);
                CHECK(rc == 0 && granted == MXFS_LOCK_PR, "%s M PR on Rp (master P) rc=%d",
                      lap, rc);
                settle(M4);
                jw = lock_async(P, &Wr, MXFS_LOCK_EX, 40);
                mxfs_pal_sleep_ms(300);
                CHECK(!jw->done, "%s P waits behind M's EX on W (done=%d)", lap, jw->done);
                sync0 = atomic_read(&mxfs_dl_rcb_sync);
                staged0 = atomic_read(&mxfs_dl_rcb_staged);
                mxfs_dl_reclaim_page_batch = 1;
                rb = mxfs_dlm_relbatch_begin(M4->dlm);
                rc = mxfs_dlm_unlock_batched(M4->dlm, rb, &Wr, MXFS_TAUTH_OPEN_NONE);
                CHECK(rc == 0, "%s release of W rc=%d", lap, rc);
                rc = mxfs_dlm_unlock_batched(M4->dlm, rb, &Rp, MXFS_TAUTH_OPEN_NONE);
                CHECK(rc == 0, "%s release of Rp rc=%d", lap, rc);
                mxfs_dlm_relbatch_end(M4->dlm, rb);
                mxfs_dl_reclaim_page_batch = 0;
                CHECK(atomic_read(&mxfs_dl_rcb_sync) - sync0 == 2 &&
                      atomic_read(&mxfs_dl_rcb_staged) == staged0,
                      "%s neither staged: sync +%d staged +%d", lap,
                      atomic_read(&mxfs_dl_rcb_sync) - sync0,
                      atomic_read(&mxfs_dl_rcb_staged) - staged0);
                CHECK(lock_wait(jw, 5000) && jw->rc == 0 && jw->granted == MXFS_LOCK_EX,
                      "%s P's wait on W granted (done=%d rc=%d)", lap, jw->done, jw->rc);
                lock_finish(jw);
                settle(M4);
                rc = probe_lookup(&Rp, &e);
                CHECK(rc == 0 && !(e.holders & (1ULL << M4->slot)),
                      "%s M's PR on Rp left P's record (holders=%#llx)", lap,
                      (unsigned long long)e.holders);
                CHECK(mxfs_dlm_held_mode(M4->dlm, &Wr) == MXFS_LOCK_NL &&
                      mxfs_dlm_held_mode(M4->dlm, &Rp) == MXFS_LOCK_NL,
                      "%s M holds neither", lap);
                rc = mxfs_dlm_unlock(P->dlm, &Wr);
                CHECK(rc == 0, "%s P unlock W rc=%d", lap, rc);
                settle(M4);
            }
            node_down(P);
            node_down(M4);
        }
    }

    /*
     * ── laps 27-28: the master commits a peer's run of releases on one page
     * as one transition (lock_rx_release_batch,
     * mxfs_dlm_process_remote_release_batch; D-CLEAN-UNMOUNT-RELEASES-EVERY-
     * GRANT-ONE-AT-A-TIME-61S-FOR-96K, the 2026-11-09 consult's S-B) ──
     *
     *   27  P holds EX on ten resources M masters on one page and releases
     *       them; M parks the ten LOCK_RELEASEs and hands them over as one run.
     *       Every one applied in ONE commit, every record clean, P holds
     *       nothing and has no release awaiting its acknowledgement.
     *   28  the same, with a third node B's EX request queued at M behind P's
     *       grant on S4 (a remote request queues a waiting entry; the master's
     *       own request retries instead, and then S4's release is batched like
     *       the rest) and a re-sent copy of S2's release behind the ten: S4
     *       goes through the single path (its release promotes B's waiter in
     *       the same transition), the copy finds no record and is
     *       acknowledged, the other nine are one commit; B's wait is granted
     *       and S4's record names B.
     */
    if (!tl_fails) {
        int arm;

        vhb_oracle = 0;
        vocc_on = 0;
        for (arm = 0; arm < 2 && !tl_fails; arm++) {
            struct vnode *M5, *P, *B5 = NULL;
            struct mxfs_resource_id S[10];
            struct lock_job *jw = NULL;
            const char *lap = arm == 0 ? "lap27" : "lap28";
            uint32_t pg;
            uint64_t ino, c0, dc;
            int k, n, nrel = 0, nruns = 0, applied, clean = 1, want = arm == 0 ? 10 : 11;

            M5 = node_up(0, 5600 + arm, 9600 + arm, 1, 1);
            P = node_up(1, 5700 + arm, 9700 + arm, 2, 1);
            ids[0] = M5->id; ids[1] = P->id;
            if (arm == 1) {
                B5 = node_up(2, 5800 + arm, 9800 + arm, 3, 1);
                ids[2] = B5->id;
            }
            membership(ids, arm == 1 ? 3 : 2);
            mxfs_pal_sleep_ms(50);
            S[0] = res_mastered_by(M5, M5->id, 2700000 + 100000 * (uint64_t)arm);
            pg = tl_page(&S[0]);
            for (n = 1, ino = S[0].ino + 1; n < 10; ino++) {
                struct mxfs_resource_id r = S[0];

                r.ino = ino;
                if (tl_page(&r) == pg)
                    S[n++] = r;
            }
            printf("  %s page=%u S0..S9 ino=%llu..%llu\n", lap, pg,
                   (unsigned long long)S[0].ino, (unsigned long long)S[9].ino);
            for (k = 0; k < 10; k++) {
                rc = lock_sync(P, &S[k], MXFS_LOCK_EX, &granted);
                CHECK(rc == 0 && granted == MXFS_LOCK_EX, "%s P EX on S%d rc=%d", lap, k, rc);
            }
            settle(M5);
            if (arm == 1) {
                jw = lock_async(B5, &S[4], MXFS_LOCK_EX, 200);
                mxfs_pal_sleep_ms(300);
                CHECK(!jw->done, "%s B waits behind P's EX on S4 (done=%d)", lap, jw->done);
            }
            tick_hold(P, 1);            /* no re-send slips past the park */
            M5->hold_releases = 10;
            for (k = 0; k < 10; k++) {
                rc = mxfs_dlm_unlock(P->dlm, &S[k]);
                CHECK(rc == 0, "%s P unlock S%d rc=%d", lap, k, rc);
            }
            for (k = 0; k < 200 && M5->hold_releases > 0; k++)
                mxfs_pal_sleep_ms(5);
            CHECK(M5->hold_releases == 0, "%s M parked the ten releases (%d left)", lap,
                  M5->hold_releases);
            if (arm == 1) {
                /* a re-send of S2's release behind the ten */
                struct vmsg *src, *cp = calloc(1, sizeof(*cp));

                mxfs_pal_mutex_lock(M5->qlock);
                for (src = M5->held_rel; src; src = src->next)
                    if (((const struct mxfs_dlm_lock_release *)src->buf)->resource.ino == S[2].ino)
                        break;
                if (src && cp) {
                    memcpy(cp, src, sizeof(*cp));
                    cp->next = NULL;
                    M5->held_rel_tail->next = cp;
                    M5->held_rel_tail = cp;
                    cp = NULL;
                }
                mxfs_pal_mutex_unlock(M5->qlock);
                CHECK(cp == NULL, "%s the copy of S2's release appended", lap);
                free(cp);
            }
            c0 = M5->ledger.commits;
            applied = release_held_releases_batch(M5, &nrel, &nruns);
            tick_hold(P, 0);
            CHECK(nrel == want && nruns == 1, "%s one run of %d releases (%d in %d runs)", lap,
                  want, nrel, nruns);
            /* lap 28: the nine without a waiter; the copy is not one of the ten */
            CHECK(applied == (arm == 0 ? 10 : 9), "%s the batch applied %d (want %d)", lap,
                  applied, arm == 0 ? 10 : 9);
            if (arm == 1) {
                CHECK(lock_wait(jw, 5000) && jw->rc == 0 && jw->granted == MXFS_LOCK_EX,
                      "%s B's wait on S4 granted (done=%d rc=%d)", lap, jw->done, jw->rc);
                lock_finish(jw);
            }
            settle(M5);
            dc = M5->ledger.commits - c0;
            CHECK(dc == (arm == 0 ? 1 : 2), "%s commits +%llu (want %d)", lap,
                  (unsigned long long)dc, arm == 0 ? 1 : 2);
            for (k = 0; k < 10; k++) {
                bool m4 = arm == 1 && k == 4;

                rc = probe_lookup(&S[k], &e);
                if (rc || e.ex_node == P->id || (e.holders & (1ULL << P->slot)) ||
                    (m4 && e.ex_node != B5->id)) {
                    clean = 0;
                    printf("  %s record of S%d ino=%llu: rc=%d state=%u holders=%#llx ex=%u\n",
                           lap, k, (unsigned long long)S[k].ino, rc, e.state,
                           (unsigned long long)e.holders, e.ex_node);
                }
                if (mxfs_dlm_held_mode(P->dlm, &S[k]) != MXFS_LOCK_NL)
                    clean = 0;
            }
            CHECK(clean, "%s every record as expected and P holds nothing", lap);
            CHECK(rel_pending_count(P) == 0, "%s every release of P's acknowledged (%d pending)",
                  lap, rel_pending_count(P));
            if (arm == 1) {
                rc = mxfs_dlm_unlock(B5->dlm, &S[4]);
                CHECK(rc == 0, "%s B unlock S4 rc=%d", lap, rc);
                settle(M5);
                node_down(B5);
            }
            node_down(P);
            node_down(M5);
        }
    }

    /*
     * ── lap 30: a run that spans pages (dl_rrel_batch_pages) ──
     *
     * P holds EX on twenty resources M masters, five on each of four ledger
     * pages, and releases them in an order that interleaves the pages; M hands
     * the twenty over as ONE run.  Every release applied, one transition per
     * page (four page commits, written as one store commit by
     * mxfs_tauth_ledger_commit_pages), every record clean, every release of P's
     * acknowledged.
     */
    if (!tl_fails) {
        struct vnode *M6, *P;
        struct mxfs_resource_id T[20];
        uint32_t pgs[4];
        uint64_t ino, c0, dc;
        int k, q, n, nrel = 0, nruns = 0, applied, clean = 1;

        M6 = node_up(0, 5900, 9900, 1, 1);
        P = node_up(1, 6000, 10000, 2, 1);
        ids[0] = M6->id; ids[1] = P->id;
        membership(ids, 2);
        mxfs_pal_sleep_ms(50);
        /* five resources on each of four distinct pages M masters */
        for (q = 0, ino = 2900000; q < 4; q++) {
            struct mxfs_resource_id r0;
            bool fresh;

            do {
                struct mxfs_tauth_page_auth pa;

                r0 = res_mastered_by(M6, M6->id, ino);
                ino = r0.ino + 1;
                fresh = true;
                for (k = 0; k < q; k++)
                    if (tl_page(&r0) == pgs[k])
                        fresh = false;
                /* a page an earlier lap's node still holds the authority of
                 * (gone without a departure, in nobody's view) parks every
                 * request on it: only pages still UNOWNED on the platter */
                memset(&pa, 0, sizeof(pa));
                if (fresh && (mxfs_tauth_ledger_page_auth(&probe, tl_page(&r0), true, &pa) ||
                              pa.state != MXFS_TAUTH_PG_UNOWNED))
                    fresh = false;
            } while (!fresh);
            pgs[q] = tl_page(&r0);
            T[q] = r0;          /* T[q + 4 * j]: page q, j-th */
            for (n = 1; n < 5; ino++) {
                struct mxfs_resource_id r = r0;

                r.ino = ino;
                if (tl_page(&r) == pgs[q])
                    T[q + 4 * n++] = r;
            }
            ino = T[q + 16].ino + 1;
        }
        printf("  lap30 pages=%u,%u,%u,%u\n", pgs[0], pgs[1], pgs[2], pgs[3]);
        for (k = 0; k < 20; k++) {
            rc = lock_sync(P, &T[k], MXFS_LOCK_EX, &granted);
            CHECK(rc == 0 && granted == MXFS_LOCK_EX, "lap30 P EX on T%d rc=%d", k, rc);
        }
        settle(M6);
        for (k = 0, n = 0; k < 20; k++)
            if (mxfs_dlm_held_mode(P->dlm, &T[k]) == MXFS_LOCK_EX)
                n++;
        CHECK(n == 20, "lap30 P holds all twenty before the releases (%d)", n);
        tick_hold(P, 1);
        M6->hold_releases = 20;
        for (k = 0; k < 20; k++) {     /* page 0,1,2,3,0,1,... interleaved */
            rc = mxfs_dlm_unlock(P->dlm, &T[k]);
            CHECK(rc == 0, "lap30 P unlock T%d rc=%d", k, rc);
        }
        for (k = 0; k < 200 && M6->hold_releases > 0; k++)
            mxfs_pal_sleep_ms(5);
        CHECK(M6->hold_releases == 0, "lap30 M parked the twenty releases (%d left)",
              M6->hold_releases);
        c0 = M6->ledger.commits;
        mxfs_dl_rrel_batch_pages = 1;
        applied = release_held_releases_batch(M6, &nrel, &nruns);
        mxfs_dl_rrel_batch_pages = 0;
        tick_hold(P, 0);
        settle(M6);
        dc = M6->ledger.commits - c0;
        CHECK(nrel == 20 && nruns == 1, "lap30 one run of 20 across four pages (%d in %d runs)",
              nrel, nruns);
        CHECK(applied == 20, "lap30 the batch applied %d (want 20)", applied);
        CHECK(dc == 4, "lap30 one transition per page: commits +%llu (want 4)",
              (unsigned long long)dc);
        for (k = 0; k < 20; k++) {
            rc = probe_lookup(&T[k], &e);
            if (rc || e.ex_node == P->id || (e.holders & (1ULL << P->slot)) ||
                mxfs_dlm_held_mode(P->dlm, &T[k]) != MXFS_LOCK_NL) {
                clean = 0;
                printf("  lap30 record of T%d ino=%llu: rc=%d state=%u holders=%#llx ex=%u\n",
                       k, (unsigned long long)T[k].ino, rc, e.state,
                       (unsigned long long)e.holders, e.ex_node);
            }
        }
        CHECK(clean, "lap30 every record clean and P holds nothing");
        CHECK(rel_pending_count(P) == 0, "lap30 every release of P's acknowledged (%d pending)",
              rel_pending_count(P));
        node_down(P);
        node_down(M6);
    }

    if (M)
        node_down(M);
    mxfs_tauth_ledger_close(&probe);
    mxfs_pal_bdev_close(dev);
    unlink(tl_path);
    printf("=== stale_image_release_test RESULT %s fails=%d ===\n",
           tl_fails ? "FAIL" : "PASS", tl_fails);
    return tl_fails ? 1 : 0;
}
