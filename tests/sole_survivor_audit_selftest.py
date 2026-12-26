#!/usr/bin/env python3
"""tests/sole_survivor_audit_selftest.py -- tools/sole_survivor_audit.py sees every form of a single-node guard.

WHY.  The guard census (criterion guard_census, tests/criteria/sole_survivor_sites.json) counted a guard only when
the predicate's line was followed by an exit, so a condition spanning lines (mxfs_dir_bmbt_invalidate_stale), a
negated guard over peer-only work, an else-branch skipped, and a predicate reached through a wrapper or a cached
local were all invisible: 'new=0' did not mean every guard of the class had been judged
(D-GUARD-CENSUS-MISSES-MULTI-LINE-AND-INVERTED-SINGLE-NODE-GUARDS).

One fixture function per form, in a scratch tree (xfs/fixture_guards.c), run through the real script twice:
MXFS_GUARD_FORMS=0 (the old line matcher, the control) must MISS every new form, and the default must find each
one with its shape, count each skip, and not count the forms where being alone skips nothing.  The real
mxfs_dir_bmbt_invalidate_stale condition is copied from xfs/xfs_mxfs_ag_meta.c as it stood on 2026-11-25.
Prints PASS/FAIL per check and 'RESULT: PASS|FAIL sole_survivor_audit_selftest'.  Runs in about 1 s.
"""
import csv
import io
import os
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
AUDIT = os.path.join(HERE, "..", "tools", "sole_survivor_audit.py")

FIXTURE = r'''
/* fixtures for tests/sole_survivor_audit_selftest.py; never built */
static int fx_peer_work(void);

/* the real condition of mxfs_dir_bmbt_invalidate_stale (xfs/xfs_mxfs_ag_meta.c:749-751) */
void
fx_bmbt_multiline(struct xfs_inode *dp, xfs_daddr_t d, int len)
{
	struct xfs_mount	*mp;

	if (!dp)
		return;
	mp = dp->i_mount;
	if (!mp->m_mxfs_dlm || mxfs_v5_dlm_is_single_node(mp->m_mxfs_dlm) ||
	    !S_ISDIR(VFS_I(dp)->i_mode) || dp->i_dlm_dir_gen == 0)
		return;
	fx_peer_work();
}

void
fx_pred_mid_condition(struct mxfs_v5_dlm *dlm, int a, int b)
{
	if (a &&
	    mxfs_v5_dlm_is_single_node(dlm) &&
	    b)
		return;
	fx_peer_work();
}

void
fx_neg_block(struct mxfs_v5_dlm *dlm)
{
	if (!mxfs_v5_dlm_is_single_node(dlm)) {
		fx_peer_work();
	}
}

void
fx_neg_block_multiline(struct xfs_mount *mp)
{
	if (mp->m_mxfs_dlm &&
	    !mxfs_v5_dlm_is_single_node(mp->m_mxfs_dlm)) {
		fx_peer_work();
		fx_peer_work();
	}
}

void
fx_pos_else(struct mxfs_v5_dlm *dlm, int *x)
{
	if (mxfs_v5_dlm_is_single_node(dlm))
		*x = 1;
	else
		fx_peer_work();
}

static bool
fx_alone(struct xfs_mount *mp)
{
	return mp->m_mxfs_dlm && mxfs_v5_dlm_is_single_node(mp->m_mxfs_dlm);
}

void
fx_wrapper_guard(struct xfs_mount *mp)
{
	if (fx_alone(mp))
		return;
	fx_peer_work();
}

void
fx_cached_local(struct mxfs_v5_dlm *dlm)
{
	bool alone = mxfs_v5_dlm_is_single_node(dlm);

	fx_peer_work();
	if (alone)
		return;
	fx_peer_work();
}

void
fx_ever_multi_neg_exit(struct mxfs_v5_dlm *ctx)
{
	if (!ctx->ever_multi)
		return;
	fx_peer_work();
}

void
fx_sole_survivor_neg_block(struct mxfs_v5_dlm *dlm)
{
	if (!mxfs_v5_dlm_sole_survivor(dlm)) {
		fx_peer_work();
	}
}

void
fx_mixed(struct mxfs_v5_dlm *a, struct mxfs_v5_dlm *b)
{
	if (mxfs_v5_dlm_is_single_node(a) || !mxfs_v5_dlm_is_single_node(b))
		return;
}

void
fx_old_form(struct mxfs_v5_dlm *dlm)
{
	if (mxfs_v5_dlm_is_single_node(dlm))
		return;
	fx_peer_work();
}

void
fx_comment_only(struct mxfs_v5_dlm *dlm)
{
	/* if (mxfs_v5_dlm_is_single_node(dlm)) return; -- prose, not code */
	fx_peer_work();
}
'''

# function -> (shape the new audit must give, counted, whether the old matcher counted it)
WANT = {
    "fx_bmbt_multiline": ("pos-exit", True, False),
    "fx_pred_mid_condition": ("pos-exit", True, False),
    "fx_neg_block": ("neg-block", True, False),
    "fx_neg_block_multiline": ("neg-block", True, False),
    "fx_pos_else": ("pos-else", True, False),
    "fx_wrapper_guard": ("pos-exit", True, False),
    "fx_cached_local": ("pos-exit", True, False),
    "fx_ever_multi_neg_exit": ("neg-exit", False, False),
    "fx_sole_survivor_neg_block": ("neg-block", True, False),
    "fx_mixed": ("mixed", True, False),
    "fx_old_form": ("pos-exit", True, True),
}


def run(root, forms, all_rows):
    env = dict(os.environ, MXFS_GUARD_FORMS=forms)
    cmd = [sys.executable, AUDIT, "--root", root, "--csv"] + (["--all"] if all_rows else [])
    out = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=30)
    return list(csv.DictReader(io.StringIO(out.stdout)))


def main():
    fails = 0

    def ok(what, got, want):
        nonlocal fails
        if got == want:
            print("  PASS %s (%s)" % (what, got))
        else:
            print("  FAIL %s got=%s want=%s" % (what, got, want))
            fails += 1

    with tempfile.TemporaryDirectory(prefix="ssa_selftest.") as root:
        os.makedirs(os.path.join(root, "xfs"))
        with open(os.path.join(root, "xfs", "fixture_guards.c"), "w") as f:
            f.write(FIXTURE)
        new_all = run(root, "1", True)
        new_guards = {r["function"] for r in run(root, "1", False)}
        old_guards = {r["function"] for r in run(root, "0", False)}
        shapes = {}
        for r in new_all:
            shapes.setdefault(r["function"], set()).add(r["exit"] or "uncounted:" + r["shape"])
        all_shapes = {}
        for r in new_all:
            all_shapes.setdefault(r["function"], []).append(r)
        for fn, (shape, counted, old_counted) in WANT.items():
            print("=== %s" % fn)
            found = [r for r in all_shapes.get(fn, [])]
            # the shape is the first word of the text column's prefix in --all rows
            got_shapes = {(r["exit"] or "") for r in found}
            if counted:
                ok("%s: the new audit counts it as %s" % (fn, shape), shape in got_shapes, True)
            else:
                ok("%s: the new audit lists it and does not count it" % fn,
                   bool(found) and fn not in new_guards, True)
            ok("%s: the old line matcher %s it" % (fn, "counts" if old_counted else "misses"),
               fn in old_guards, old_counted)
        print("=== fx_comment_only")
        ok("fx_comment_only: a predicate in a comment is no guard (new)", "fx_comment_only" in new_guards, False)
        ok("fx_comment_only: (old)", "fx_comment_only" in old_guards, False)
    if fails:
        print("RESULT: FAIL sole_survivor_audit_selftest fails=%d" % fails)
        return 1
    print("RESULT: PASS sole_survivor_audit_selftest")
    return 0


if __name__ == "__main__":
    sys.exit(main())
