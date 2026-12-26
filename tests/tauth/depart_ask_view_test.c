// SPDX-License-Identifier: GPL-2.0
/*
 * depart_ask_view_test.c — a departure's last releases while the members' views differ.
 *
 * Measured on 16 nodes unmounting together (D-16NETMESH-CLUSTER-UNMOUNT-STRANDS-RELEASES-JOURNALS-UNREPLAYED): a
 * leaving node still served the ledger page of a peer's last release.  The member that stays asked it for the page,
 * and it put every ask off, because somebody else's GOODBYE had reached only one of the two and their view cookies
 * differed.  The peer's acknowledgement barrier gave up after 3 s of silence and left unclean.
 *
 * S stays.  P leaves, and serves R's page to the end: its hand-off pass is not run, as on a rig node whose 2 s pass
 * has not reached the page.  Q leaves and holds R.  G has left before them; its GOODBYE has reached P and Q, not S.
 * Q's own release-all and barrier run for real.  Laps, each with the switch under test on and off:
 *   own-view       Q's release is applied within the silence bound (dl_depart_ask_own_view alone; off: Q leaves one
 *                  release behind)
 *   refused-waits  P puts the asks off, and G's GOODBYE reaches S 4.5 s into Q's barrier: Q goes on waiting while S
 *                  answers "not here yet", and leaves nothing (dl_relall_refused_waits alone; off: one left)
 *   many           as refused-waits, with MANY releases on P's pages: once the pages have come, Q's wait is over
 *                  within 3 s (dl_relall_refused_by_page alone; off: 16 a second, more than 8 s)
 *   lost-probe     as many, and S never answers the first three releases that come after the pages: another release of
 *                  each page asks after a second, and the lost ones go again after theirs
 * And what they must not change, with all on:
 *   same-view      G's GOODBYE has reached S too: nothing left, and no ask was sent under another view
 *   other-owner    an ask from a member that is not the page's next owner in P's view is put off, page and authority
 *                  stay as they were
 *   silent         S answers nothing: the barrier still ends on its silence bound
 *   never          S refuses for ever: the wait ends 15 s after the last acknowledgement, before the 30 s ceiling
 *
 * depart_ask_view_test LAP on|off runs one lap; depart_ask_view_test.sh runs them all, each in a process of its own.
 * Exit 0: every check passed.
 */
#define NNODES 4
#include "dlm_mesh.h"
#include "dlm/dlm_user_compat.h"	/* atomic_t, for the counts */

extern int mxfs_dl_depart_ask_own_view;
extern int mxfs_dl_relall_refused_waits;
extern int mxfs_dl_relall_refused_by_page;
extern atomic_t mxfs_dl_depart_ask_own_view_n;

#define MANY 240        /* releases of lap many beside R's */

static mxfs_node_id_t v4[4] = { 1000, 2000, 3000, 4000 }, v3[3] = { 1000, 2000, 3000 };
static struct vnode *S, *P, *Q;

/* one node's view changes: the GOODBYE that changes it has reached nobody else */
static void view_of(struct vnode *n, const mxfs_node_id_t *ids, int k)
{
    mxfs_dlm_update_active_nodes(n->dlm, ids, k);
}

static void begin_departure(struct vnode *n)
{
    n->teardown = 1;
    n->dlm->shutting_down = true;
    mxfs_dlm_depart_announce(n->dlm, 0);
}

/* S takes G out of its view this much later, on a thread of its own */
static unsigned int goodbye_after_ms;
static int lose_n;      /* and loses this many releases from then on */
static void late_goodbye(void *arg)
{
    (void)arg;
    mxfs_pal_sleep_ms(goodbye_after_ms);
    S->hold_releases = lose_n;
    view_of(S, v3, 3);
}

static uint32_t auth_of(uint32_t page, uint32_t *state)
{
    struct mxfs_tauth_page_auth a;

    memset(&a, 0, sizeof(a));
    if (mxfs_tauth_ledger_page_auth(&probe, page, true, &a))
        return 0;
    *state = a.state;
    return a.auth_node;
}

int main(int argc, char **argv)
{
    struct mxfs_resource_id R, more[MANY];
    struct mxfs_tauth_entry e;
    int nmore = 0, npages = 0, i, k, bad = 0;
    mxfs_thread_t *late = NULL;
    uint32_t page, state = 0, auth;
    uint8_t granted = 0;
    struct vnode *G;
    const char *lap;
    int rc, on, left, served, many;
    uint64_t t0, ms;

    if (argc != 3)
        return 2;
    lap = argv[1];
    on = !strcmp(argv[2], "on");
    many = !strcmp(lap, "many") || !strcmp(lap, "lost-probe");
    tl_mktemp("depart_ask_view_test");
    printf("=== depart_ask_view_test %s %s file=%s ===\n", lap, argv[2], tl_path);
    format_region(base, uuid);
    dev = mxfs_pal_bdev_open(tl_path);
    if (!dev) { perror("bdev_open"); return 2; }
    rc = mxfs_tauth_ledger_open(&probe, dev, base, MXFS_TAUTH_REGION_BYTES, uuid, 99, 9999, 63);
    if (rc) { printf("probe open rc=%d\n", rc); return 2; }
    S = node_up(0, 1000, 5001, 1, 1);
    P = node_up(1, 2000, 5002, 2, 1);
    Q = node_up(2, 3000, 5003, 3, 1);
    G = node_up(3, 4000, 5004, 4, 1);
    membership(v4, 4);
    mxfs_pal_sleep_ms(50);

    mxfs_dl_depart_ask_own_view = !strcmp(lap, "own-view") ? on :
                                  !strcmp(lap, "refused-waits") || !strcmp(lap, "never") || many ? 0 : 1;
    mxfs_dl_relall_refused_waits = !strcmp(lap, "own-view") ? 0 : !strcmp(lap, "refused-waits") ? on : 1;
    mxfs_dl_relall_refused_by_page = !strcmp(lap, "many") ? on : 1;

    R = res_mastered_by(P, P->id, 1000);
    page = tl_page(&R);
    rc = lock_sync(Q, &R, MXFS_LOCK_EX, &granted);
    CHECK(rc == 0 && granted == MXFS_LOCK_EX && P->dlm->page_state[page] == DLM_PS_MINE,
          "%s Q holds R ino=%llu, P serves its page %u rc=%d", lap, (unsigned long long)R.ino, page, rc);
    if (many) {
        for (nmore = 0, more[0] = R; nmore < MANY; nmore++) {
            more[nmore] = res_mastered_by(P, P->id, more[nmore ? nmore - 1 : 0].ino + 1);
            rc = lock_sync(Q, &more[nmore], MXFS_LOCK_EX, &granted);
            bad += rc != 0 || granted != MXFS_LOCK_EX;
            for (k = 0; k < nmore && tl_page(&more[k]) != tl_page(&more[nmore]); k++)
                ;
            npages += k == nmore;
        }
        CHECK(!bad, "%s Q holds %d more, on %d of P's pages (%d refused)", lap, nmore, npages, bad);
    }
    settle(Q);

    begin_departure(G);
    mxfs_dlm_release_all(G->dlm);
    mxfs_dlm_handoff_depart(G->dlm);
    mxfs_pal_sleep_ms(100);
    node_down(G);
    view_of(P, v3, 3);
    view_of(Q, v3, 3);
    if (!strcmp(lap, "same-view"))
        view_of(S, v3, 3);
    CHECK(mxfs_dlm_resource_master(P->dlm, &R) == P->id && P->dlm->page_state[page] == DLM_PS_MINE,
          "%s R's page is still P's", lap);

    begin_departure(P);
    if (!strcmp(lap, "other-owner")) {
        struct mxfs_dlm_page_handoff m;

        /* Q stays in this lap; the ask comes from the one of S and Q that P's view does not name */
        mxfs_node_id_t owner, other;
        struct mxfs_dlm_ctx *c = mxfs_dlm_create(4242);
        mxfs_node_id_t sq[2] = { S->id, Q->id };

        mxfs_dlm_set_ledger_geometry(c, MXFS_TAUTH_NPAGES, TL_SEED, MXFS_TAUTH_HASH_VERSION);
        mxfs_dlm_update_active_nodes(c, sq, 2);
        owner = mxfs_dlm_resource_master(c, &R);
        mxfs_dlm_destroy(c);
        other = owner == S->id ? Q->id : S->id;
        memset(&m, 0, sizeof(m));
        m.hdr.sender = other;
        m.page = page;
        m.kind = MXFS_HANDOFF_FREEZE_REQ;
        m.target_node = other;
        m.target_inc = node_by_id(other)->inc;
        m.config_id = P->dlm->my_view_hash + 1;
        mxfs_dlm_process_page_handoff(P->dlm, other, &m);
        auth = auth_of(page, &state);
        CHECK(auth == P->id && state == MXFS_TAUTH_PG_ACTIVE && P->dlm->page_state[page] == DLM_PS_MINE,
              "%s an ask from the member that is not next in line moves nothing (auth=%u state=%u)", lap, auth, state);
        m.hdr.sender = m.target_node = owner;
        m.target_inc = node_by_id(owner)->inc;
        mxfs_dlm_process_page_handoff(P->dlm, owner, &m);
        mxfs_pal_sleep_ms(100);
        auth = auth_of(page, &state);
        CHECK(auth == owner && state == MXFS_TAUTH_PG_ACTIVE, "%s the same ask from the next in line moves it (auth=%u state=%u)",
              lap, auth, state);
        goto out;
    }
    mxfs_pal_sleep_ms(100);
    if (!strcmp(lap, "refused-waits") || many) {
        goodbye_after_ms = many ? 2000 : 4500;
        lose_n = !strcmp(lap, "lost-probe") ? 3 : 0;
        late = mxfs_pal_thread_create(late_goodbye, NULL);
    }
    if (!strcmp(lap, "silent"))
        S->hold_releases = 1000;
    begin_departure(Q);
    /* a node that leaves has stopped its own re-send thread by then: only the barrier re-sends */
    if (nmore)
        tick_hold(Q, 1);
    mxfs_pal_sleep_ms(50);
    t0 = mxfs_pal_time_ms();
    mxfs_dlm_release_all(Q->dlm);
    ms = mxfs_pal_time_ms() - t0;
    left = Q->dlm->relall_left;
    served = atomic_read(&mxfs_dl_depart_ask_own_view_n);
    printf("  %s %s: left=%d after %llu ms, refusals=%llu, probes=%llu, asks served under another view=%d\n", lap, argv[2],
           left, (unsigned long long)ms, (unsigned long long)Q->dlm->rel_refusals, (unsigned long long)Q->dlm->rel_probes,
           served);
    if (late)
        mxfs_pal_thread_join(late);

    if (!strcmp(lap, "own-view")) {
        if (on)
            CHECK(left == 0 && ms < 3000 && served >= 1, "%s Q leaves nothing (left=%d ms=%llu served=%d)", lap, left,
                  (unsigned long long)ms, served);
        else
            CHECK(left == 1 && ms >= 3000 && served == 0, "%s control: Q leaves its release behind (left=%d ms=%llu served=%d)",
                  lap, left, (unsigned long long)ms, served);
    } else if (!strcmp(lap, "refused-waits")) {
        if (on)
            CHECK(left == 0 && ms > 4000 && ms < 8000, "%s Q waits for the page and leaves nothing (left=%d ms=%llu)", lap,
                  left, (unsigned long long)ms);
        else
            CHECK(left == 1 && ms >= 3000 && ms < 4500, "%s control: Q gives up on a master that answers (left=%d ms=%llu)",
                  lap, left, (unsigned long long)ms);
    } else if (!strcmp(lap, "many")) {
        if (on)
            CHECK(left == 0 && ms > 2000 && ms < 5000, "%s Q leaves nothing, soon after its pages came (left=%d ms=%llu)",
                  lap, left, (unsigned long long)ms);
        else
            CHECK(ms > 10000, "%s control: 16 releases a second (left=%d ms=%llu)", lap, left, (unsigned long long)ms);
    } else if (!strcmp(lap, "lost-probe")) {
        CHECK(left == 0 && ms > 2000 && ms < 7000 && S->hold_releases == 0, "%s Q leaves nothing (left=%d ms=%llu lost=%d)", lap,
              left, (unsigned long long)ms, lose_n - S->hold_releases);
    } else if (!strcmp(lap, "same-view")) {
        CHECK(left == 0 && ms < 3000 && served == 0, "%s Q leaves nothing (left=%d ms=%llu served=%d)", lap, left,
              (unsigned long long)ms, served);
    } else if (!strcmp(lap, "silent")) {
        CHECK(left == 1 && ms >= 3000 && ms < 4500 && !Q->dlm->rel_refusals,
              "%s the silence bound ends the wait (left=%d ms=%llu refusals=%llu)", lap, left, (unsigned long long)ms,
              (unsigned long long)Q->dlm->rel_refusals);
    } else if (!strcmp(lap, "never")) {
        CHECK(left == 1 && ms >= 15000 && ms < 17000 && Q->dlm->rel_refusals,
              "%s the wait ends 15 s after the last acknowledgement (left=%d ms=%llu refusals=%llu)", lap, left,
              (unsigned long long)ms, (unsigned long long)Q->dlm->rel_refusals);
    } else {
        CHECK(0, "no lap is called %s", lap);
    }

    /* nothing of Q's is left on the platter, and S may have R */
    for (i = bad = 0; left == 0 && i < nmore; i++) {
        rc = probe_lookup(&more[i], &e);
        bad += !rc && (e.holders || e.ex_node);
    }
    CHECK(!bad, "%s no record of the %d others names a holder (%d do)", lap, nmore, bad);
    if (left == 0) {
        rc = probe_lookup(&R, &e);
        CHECK(rc != 0 || (e.holders == 0 && e.ex_node == 0), "%s R's record names no holder (rc=%d ex=%u holders=%#llx)", lap,
              rc, rc ? 0 : e.ex_node, rc ? 0 : (unsigned long long)e.holders);
        rc = lock_sync(S, &R, MXFS_LOCK_EX, &granted);
        CHECK(rc == 0 && granted == MXFS_LOCK_EX, "%s S is granted R rc=%d", lap, rc);
        auth = auth_of(page, &state);
        CHECK(auth == S->id && state == MXFS_TAUTH_PG_ACTIVE, "%s and serves its page (auth=%u state=%u)", lap, auth, state);
    }
out:
    node_down(Q);
    node_down(P);
    node_down(S);
    mxfs_tauth_ledger_close(&probe);
    mxfs_pal_bdev_close(dev);
    unlink(tl_path);
    printf("RESULT %s: %d checks failed\n", tl_fails ? "FAIL" : "PASS", tl_fails);
    return tl_fails ? 1 : 0;
}
