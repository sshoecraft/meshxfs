/*
 * MXFS — host and boot identity (docs/whole-cluster-restart.md §1).
 *
 * Nothing in MXFS's identity model tied a SCSI PR registration to a HOST or a
 * BOOT: node_id is per mount context, the epoch per slot claim, the PR key
 * was the node_id.  After a whole-cluster power loss every rebooted host's own
 * predecessor key survives on its I_T nexus (PTPL) and the mount is refused
 * (P305-PR-PREDECESSOR-KEY-PRESENT) because a same-nexus successor cannot tell
 * "a previous boot of this machine" (dead by construction) from "this same
 * boot" (may still issue I/O).  These two identities are what lets it tell.
 *
 *   host_uuid  stable across boots of the same install: /etc/machine-id,
 *              falling back to a hash of the iSCSI initiator name.  If
 *              neither exists the host identity is INVALID and automatic
 *              self-succession stays refused.  Read ONCE, at the module's
 *              first mount, never at module load: a module loaded from an
 *              initramfs runs before the root filesystem is mounted, and an
 *              Ubuntu initramfs carries neither file (open-iscsi's hook copies
 *              the initiator name to /etc/initiatorname.iscsi), so a load-time
 *              read latched INVALID and every mount that needs a PR key was
 *              refused until the module was reloaded.  An initramfs carrying
 *              only the initiator name would instead latch a different source
 *              than the same host's next boot reads from its root.
 *   boot_uuid  immutable for the kernel boot: /proc/sys/kernel/random/boot_id
 *              (the kernel's sysctl_bootid is file-static; the proc file is
 *              the only stable per-boot source).  Read ONCE per module load
 *              (again at the first mount only if that read failed) and never
 *              regenerated per mount attempt (ruling: the boot identity must
 *              not be minted per attempt).
 *
 * Both are written only before the first mount context exists: at module load,
 * and at the first mount under hostid's own lock, which a concurrent first
 * mount waits on.  Every reader runs inside a mount context, so none can see
 * an identity half-written.
 *
 * Portable: reads go through mxfs_pal_read_file, so the same code serves the
 * kernel module and the user-mode tools (chk_mxfs prints what a record
 * carries and can compare it to the host it runs on).
 */
#ifndef MXFS_HOSTID_H
#define MXFS_HOSTID_H

#include "../pal/pal.h"

#define MXFS_HOSTID_SRC_MACHINE_ID   1
#define MXFS_HOSTID_SRC_INITIATOR    2

struct mxfs_host_identity {
    uint8_t     host_uuid[16];
    uint8_t     boot_uuid[16];
    bool        host_valid;
    bool        boot_valid;
    int         host_src;           /* MXFS_HOSTID_SRC_* or 0 */
    bool        initialised;        /* the module-load read has run */
};

/* Module load: read the boot identity and create the lock the first mount's
 * read takes; the host identity is not read here (see host_uuid above), only
 * probed for the P-HOSTID-LOAD line, which records whether the root filesystem
 * was there when the module loaded.  Idempotent.  Returns 0 when the boot
 * identity is valid, -ENOENT or -ENOMEM otherwise. */
int mxfs_host_identity_init(void);
/* Every mount, before anything reads the identity: the first call reads the
 * host identity (and the boot identity if the load-time read failed) and the
 * result stands for the life of the module; later calls only report it.
 * Returns 0 when BOTH are valid, -ENOENT otherwise; the caller decides what a
 * missing identity means (the PR key setup refuses to register). */
int mxfs_host_identity_complete(void);
/* Module exit, after the last unmount. */
void mxfs_host_identity_exit(void);
const struct mxfs_host_identity *mxfs_host_identity(void);

/* "xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx" into out[37]. */
void mxfs_uuid_format(const uint8_t u[16], char out[37]);
/* Parse the same text form (or 32 bare hex digits) into u[16]; -EINVAL. */
int mxfs_uuid_parse(const char *s, size_t len, uint8_t u[16]);

#endif /* MXFS_HOSTID_H */
