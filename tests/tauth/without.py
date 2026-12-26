#!/usr/bin/env python3
"""without.py NAME IN OUT -- the control of a correction that has no switch: IN (dlm/dlm.c) with that one taken out.

A text that is no longer found ends the run (exit 3): a control must not silently become the source under test."""
import sys
TAKE_OUT = {
    # a release is listed after the lock table has been let go
    'list-first': [("\t\tif (first)\n\t\t\tfirst = dlm_rel_pending_add(",
                    "\t\tmxfs_pal_rwlock_unlock(ctx->table_rwlock);\n\t\tdlm_inject_gap(&mxfs_dl_inject_rel_gap_ms);\n"
                    "\t\tmxfs_pal_rwlock_wrlock(ctx->table_rwlock);\n\t\tif (first)\n\t\t\tfirst = dlm_rel_pending_add(")],
    # a cancellation ends the entries of older names too
    # (at the master), and does not wait for a release of the resource (at its sender)
    'cancel-own': [("(lk->acq_seq >= msg->acq_seq ||", "(true ||"),
                   ("later = READ_ONCE(mxfs_dl_rel_names) && dlm_rel_on_list(ctx, resource, 0);", "later = false;")],
    # a cancellation goes out before a listed release of the resource
    'cancel-first': [("later = READ_ONCE(mxfs_dl_rel_names) && dlm_rel_on_list(ctx, resource, 0);", "later = false;")],
    # what was noted for the acquisition before stays on an entry that gets a new name
    'flag-kept': [("\tif (lk->acq_seq != req->acq_seq) {\n", "\tif (0) {\n")],
    # a node's own release is carried out although it has left the list
    'own-listed': [("\t\tif (!listed) {\n", "\t\tif (0 && !listed) {\n")],
    # a release's first send does not look whether it is still listed
    'first-send': [("\tif (one.gone)\n\t\treturn 0;\n", "")],
    # what is kept for a dead master's successor is waited for at the departure
    'depart-kept': [("\tlast = start;\n\tdlm_rel_drop_kept(ctx);\n", "\tlast = start;\n\tif (0) dlm_rel_drop_kept(ctx);\n")],
    # ... and takes every place of a pass of the tick
    'kept-first': [("\t\tif (pr->kept && ++nkept > MXFS_DLM_RELEASE_RESEND_BATCH / 4)\n", "\t\tif (0 && ++nkept)\n")],
    # a release that meets a page read under a passed view is acknowledged; a refused mark write counts as no record
    'view': [("\tif (!found && dlm_ledger_active(ctx) && !dlm_page_read_under(", "\tif (0 && !dlm_page_read_under("),
             ("\tif (rc == -EPERM || rc == -ESTALE)\n\t\trc = -EAGAIN;\n", "\tif (rc == -EPERM)\n\t\trc = -ESTALE;\n")],
    # a master's own refused release is not kept
    'own-mark': [("\t\t\t\t\t    lk->open_op != MXFS_TAUTH_OPEN_NONE &&\n", "\t\t\t\t\t    0 &&\n")],
    # a master's release of its own leaves the listed ones, and their open mark, where they are
    'leftover-mark': [("\tif (master == ctx->local_node && found_holder && ctx->rel_lock &&\n", "\tif (0 && found_holder && ctx->rel_lock &&\n")],
    # a refused run of releases leaves its page marked as read
    'batch-read': [("\t\t\t    ctx->page_import_gen[s->page[p]] == ctx->ledger_gen)", "\t\t\t    0)")],
    # the orphan answer looks at the table and ends the waits in two steps
    'nak-hold': [("\tfloor = dlm_acq_nak_floor(ctx, resource, &acq_ended);\n\tmxfs_pal_rwlock_unlock(ctx->table_rwlock);\n"
                  "\tdlm_inject_gap(&mxfs_dl_inject_nak_gap_ms);\n",
                  "\tmxfs_pal_rwlock_unlock(ctx->table_rwlock);\n\tdlm_inject_gap(&mxfs_dl_inject_nak_gap_ms);\n"
                  "\tfloor = dlm_acq_nak_floor(ctx, resource, &acq_ended);\n")],
    # the release tick gives no kept grant back
    'idle-tick': [("\t\t\tdlm_acq_idle_tick(ctx, now);\n", "\t\t\t;\n")],
    # the names of ended tenures are not remembered
    'ended-name': [("\t\twanted = ctx->acq_ended[i] != name;\n", "\t\twanted = true;\n")],
    # a refused grant makes the task that waits ask again under a new name
    'keep-waiting': [("\t\t\t\t/* A task of this node that waits for the resource goes on waiting:\n",
                      "\t\t\t\t(void)pending_signal_resource(ctx, resource, MXFS_LOCK_NL, MXFS_ERR_REMASTER, 0, 0);\n"
                      "\t\t\t\t/* A task of this node that waits for the resource goes on waiting:\n")],
    # a wait older than an ended acquisition keeps its name when a grant for that one is refused
    'rename-older': [("\t\t\t\tdlm_acq_rename_older(ctx, resource, resp->acq_seq);\n", "\t\t\t\t;\n")],
    # another master's status ends the wait for a grant this node is writing
    'attach-status': [("if (ret == MXFS_DLM_RETRY || ret == -ETIMEDOUT || ret >= 0)",
                       "if (ret == MXFS_DLM_RETRY || ret == -ETIMEDOUT || ret == 0)")],
    # a release's record ids replace the entry's
    'record-id': [("\tif (rel->grant_seq64 && !found->grant_seq) {", "\tif (rel->grant_seq64) {"),
                  ("\tif (rel->lineage && !found->lineage)", "\tif (rel->lineage)")],
}
name, src, out = sys.argv[1:4]
s = open(src, encoding='utf-8').read()
for old, new in TAKE_OUT[name]:
    if s.count(old) != 1:
        sys.exit(print(f'without.py: {name}: found {s.count(old)} times: {old[:70]!r}', file=sys.stderr) or 3)
    s = s.replace(old, new)
open(out, 'w', encoding='utf-8').write(s)
