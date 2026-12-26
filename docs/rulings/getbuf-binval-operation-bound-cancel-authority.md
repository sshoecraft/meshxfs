<!-- Design consult (gpt-6-astra), D-GETBUF-BINVAL-SITES-CAPTURE-AN-UNREAD-UNTYPED-CANCEL-SURVIVOR-REFUSES-SLICE: CANCEL authority for blocks freed through xfs_trans_get_buf; operation-bound binding accepted, generic declared owner rejected -->
# CANCEL authority for a block the freeing path never read

## The question

Five `xfs_trans_binval` callers take the block with `xfs_trans_get_buf`, so the buf log item is
fresh and untyped, and the buffer is unread when it is not cached:

| | caller | what the caller holds |
|---|---|---|
| a | `xfs_symlink_remote_truncate` | the symlink inode's ILOCK_EXCL and its inactivation certificate; the range from `xfs_bmapi_read` of its data fork |
| b | `xfs_attr3_node_inactive` (child blocks) | the inode's ILOCK_EXCL and certificate; each child was read typed and verified just before, then released |
| c | `xfs_attr3_root_inactive` (root block) | as b |
| d | `xfs_alloc_ag_vextent_small`, a block popped off the AGFL for user data | the AGF buffer in the transaction and the AG grant |
| e | the dirshard locator holder's single data block | the holder's and the parent's ILOCK_EXCL |

The CANCEL capture (`mxfs_auth_classify`) needs a BLFT and, on the inode arm, an owner derived from
the block's own verified header, so each of these fails closed (class NONE, INCOMPLETE) and a
survivor refuses the transaction and the slice.

## Ruling

A CANCEL needs three things, and the manifest check at replay supplies only the first:

1. **Tenure**: the token names a grant the victim held at death.
2. **Binding**: that resource has authority over this exact physical range.
3. **Ordering**: ownership transfer and reuse cannot expose the block to an older replay.

- **A generic declared owner is rejected.** "A held certificate plus a caller-supplied owner"
  proves tenure, not the binding; a stale pointer passes it.
- **An operation-bound binding is accepted.** The freeing operation records producer-side state for
  the exact range it retires: the owning resource, the evidence source, the operation's scope.
  The capture consumes it only for that range, in that transaction, as the item's first capture.
  It is not a saved buffer pointer and not an old transaction's token. Per caller:
  - a: the protected mapping from the symlink inode's data fork.
  - b, c: the owner and range evidence of the verified read, saved before the buffer is released
    (or the verified buffer invalidated while still held).
  - d: the exact block the AGFL pop returned, under the matching AGF and that AG's grant. Holding
    the AGF is a serialization witness, not a membership proof, so `AG(agno)` guarded only by
    AGF presence is too broad. This is a CANCEL-only disposition authority: no AG-family BLFT is
    manufactured for the old payload, and if replay checks class against BLFT it needs a narrow
    exception for this shape.
  - e: the holder's own certificate (the parent's cannot substitute), and the block's format and
    sharing rules established first.
- **Header corroboration.** When a verified header is available, its owner must equal the owner
  the operation names; a mismatch fails closed, and never falls back to the declared owner.
  Cached bytes that were not verified under the expected type are not evidence.
- **First capture stands.** The binding never overwrites a capture already taken in the window,
  never upgrades an INCOMPLETE capture, and never carries a token across a roll.
- **Rolls (b, c).** DURABLE_EX at each binval is necessary, not sufficient: the binding stays valid
  across a roll only while the operation keeps its exclusion over the range. A tenure that changes
  between the proof and the invalidation voids the saved binding.
- **Provenance.** No replayer flag is required for a correctly bound token. If one is added, every
  possible replayer must understand it before any producer emits it.
- **Replay keeps its whole-transaction gate**: a valid CANCEL token never lets another unadmitted
  item's transaction contribute cancellation effects.
- **Cross-slice ordering is not repaired by a CANCEL**: a CANCEL in one slice cancels nothing in
  another slice, so free, AGFL visibility, pop and reuse must already be recovery-ordered.

## Verification bar

Same-build control and fix laps on the rig, plus these negative tests: a wrong owner while both
inode grants are held; a wrong block while the correct AGF is held; a binding reused across grant
loss and reacquisition during a roll; crashes across free, AGFL visibility, pop, CANCEL and
user-data reuse.
