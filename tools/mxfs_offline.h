/*
 * MXFS — Multinode XFS
 * Proving that no node can write a device, for the offline tools
 *
 * A tool that rewrites on-disk state must first prove that nothing else is
 * writing it.  "Every node unmounted" is necessary but not sufficient, and a
 * quiet heartbeat table is not proof of exclusion.  Three independent proofs,
 * each failing CLOSED:
 *
 *   LOCAL   the device opened O_EXCL (no local mount, no other opener) —
 *           the caller does that open and passes the descriptor in.
 *   REMOTE  no ACTIVE heartbeat record advances across a recheck window.
 *   LUN     SCSI PERSISTENT RESERVE IN / READ KEYS reports no registrant.  A
 *           registered initiator can write to this LUN right now whatever its
 *           heartbeat says.  A block device that does not answer PR cannot be
 *           proven exclusive, so the proof fails.  A regular file (an image)
 *           has no SCSI target and skips this half, saying so.
 *   DRBD    a /dev/drbdN replica has no SCSI target either: the only writers
 *           it can receive are this host (the LOCAL proof) and the peer, whose
 *           writes arrive over the replication link.  The peer is excluded
 *           when /proc/drbd shows it Secondary, or shows the link down — a
 *           peer write cannot reach this replica then, and the peer cannot
 *           become Primary-and-connected without the link coming back, which a
 *           recheck sees.  A replica that is not itself Primary, or a minor
 *           /proc/drbd does not describe, cannot be proven and fails.
 *
 * Header-only so every tool carries the same proof; chk_mxfs (offline
 * quarantine repair) and mxfs_admin both include it.
 *
 * Copyright (c) 2026
 * SPDX-License-Identifier: GPL-2.0
 */

#ifndef MXFS_TOOLS_OFFLINE_H
#define MXFS_TOOLS_OFFLINE_H

#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <stdbool.h>
#include <string.h>
#include <errno.h>
#include <unistd.h>
#include <fcntl.h>
#include <limits.h>                 /* PATH_MAX */
#include <poll.h>                   /* mxfs_off_run_bounded */
#include <sys/stat.h>
#include <sys/ioctl.h>
#include <sys/sysmacros.h>
#include <sys/wait.h>               /* mxfs_off_run_bounded */
#include <scsi/sg.h>

#include <mxfs/mxfs_super.h>    /* mxfs_rec_phys: where a record-region unit lives */
#include <mxfs/mxfs_offrun.h>   /* the owner record's layout as the module reads it */
#include <stddef.h>             /* offsetof */

/* Heartbeat table layout (dlm/disklock.h) */
#define MXFS_OFF_HB_SLOTS        64
#define MXFS_OFF_HB_RECORD_SIZE  512
#define MXFS_OFF_HB_MAGIC        0x4D584C4B  /* "MXLK" */
#define MXFS_OFF_HB_FLAG_ACTIVE  1

/* A live node rewrites its heartbeat record far more often than this, so a
 * record that has not moved across the window belongs to no running node. */
#define MXFS_OFF_HB_RECHECK_MS   10000

/* READ KEYS answers one key per I_T nexus: 64 nodes on several paths each, as the
 * module reads (v5_mount.c, 256); a longer list is refused, never cut */
#define MXFS_OFF_PR_MAX_KEYS     256

struct mxfs_off_hb_hdr {
    uint32_t magic, flags, node_id, fs_gen;
    uint64_t timestamp_ms, epoch, lock_count;
} __attribute__((packed));

/* Aligned O_DIRECT read of one 512-byte sector: the heartbeat table must be
 * read from the platter, never from this host's page cache. */
static inline int mxfs_off_read_sector_direct(int dfd, uint64_t off,
                                              uint8_t *out512)
{
    uint8_t *buf = NULL;
    uint64_t base = off & ~(uint64_t)4095;
    uint64_t delta = off - base;
    int rc = -1;

    if (posix_memalign((void **)&buf, 4096, 4096) != 0)
        return -1;
    if (pread(dfd, buf, 4096, (off_t)base) == 4096) {
        memcpy(out512, buf + delta, 512);
        rc = 0;
    }
    free(buf);
    return rc;
}

/*
 * PERSISTENT RESERVE IN, service action 0x00 (READ KEYS).  Returns the number
 * of registered keys, or -1 if the command could not be issued / the device
 * does not implement PR (which the caller must treat as "cannot prove").
 */
static inline int mxfs_off_pr_read_keys(int fd, uint64_t *keys, int max,
                                        int *unsupported)
{
    unsigned char cdb[10];
    unsigned char sense[32];
    unsigned char data[8 + MXFS_OFF_PR_MAX_KEYS * 8];
    sg_io_hdr_t io;
    uint32_t list_len;
    int n, i;

    *unsupported = 0;
    memset(cdb, 0, sizeof(cdb));
    cdb[0] = 0x5E;                      /* PERSISTENT RESERVE IN */
    cdb[1] = 0x00;                      /* READ KEYS */
    cdb[7] = (unsigned char)(sizeof(data) >> 8);
    cdb[8] = (unsigned char)(sizeof(data) & 0xFF);

    /* Only a device that SAYS it has no PR is "unsupported": an ioctl a block
     * device does not take (not SCSI), or ILLEGAL REQUEST with INVALID COMMAND
     * OPERATION CODE (ASC 0x20) or INVALID FIELD IN CDB (0x24).  A UNIT
     * ATTENTION (a dm-multipath path's first command, a LUN that grew) or BUSY
     * is reissued; anything else is a failure the caller must treat as "a
     * registered writer cannot be ruled out", never as "none". */
    for (int attempt = 0; ; attempt++) {
        int key, asc;

        memset(&io, 0, sizeof(io));
        memset(sense, 0, sizeof(sense));
        memset(data, 0, sizeof(data));
        io.interface_id = 'S';
        io.dxfer_direction = SG_DXFER_FROM_DEV;
        io.cmd_len = sizeof(cdb);
        io.mx_sb_len = sizeof(sense);
        io.dxfer_len = sizeof(data);
        io.dxferp = data;
        io.cmdp = cdb;
        io.sbp = sense;
        io.timeout = 20000;

        if (ioctl(fd, SG_IO, &io) < 0) {
            if (errno == ENOTTY || errno == EINVAL || errno == EOPNOTSUPP)
                *unsupported = 1;
            return -1;
        }
        if (io.status == 0 && io.host_status == 0 && io.driver_status == 0) {
            /* GOOD with less transferred than the header (a device under
             * queue pressure) is no answer: zeroed data would read as "no
             * keys" */
            if ((int)io.dxfer_len - io.resid < 8)
                return -1;
            break;
        }
        if ((io.status == 0x08 || io.status == 0x28) && attempt < 5) {
            usleep(200000);
            continue;
        }
        if (io.sb_len_wr < 3)
            return -1;
        if ((sense[0] & 0x7f) >= 0x72) {
            key = sense[1] & 0x0f;
            asc = sense[2];
        } else {
            key = sense[2] & 0x0f;
            asc = io.sb_len_wr > 12 ? sense[12] : -1;
        }
        if (key == 0x06 && attempt < 5) {
            usleep(200000);
            continue;
        }
        if (key == 0x05 && (asc == 0x20 || asc == 0x24))
            *unsupported = 1;
        return -1;
    }
    list_len = ((uint32_t)data[4] << 24) | ((uint32_t)data[5] << 16) |
               ((uint32_t)data[6] << 8) | (uint32_t)data[7];
    n = (int)(list_len / 8);
    /* more registrants than the buffer or the caller holds: a key past the cut
     * could be the one that matters, so this is no answer (the module refuses a
     * truncated set the same way, v5_mount.c P-BOOT-READ-KEYS) */
    if (n > max || n > (int)((sizeof(data) - 8) / 8))
        return -1;
    /* every key parsed must have been transferred */
    if (n > (int)((sizeof(data) - 8) / 8))
        n = (int)((sizeof(data) - 8) / 8);
    if ((int)io.dxfer_len - io.resid < 8 + 8 * n)
        return -1;
    for (i = 0; i < n; i++) {
        uint64_t k = 0;
        int b;

        for (b = 0; b < 8; b++)
            k = (k << 8) | data[8 + i * 8 + b];
        keys[i] = k;
    }
    return n;
}

/*
 * THE RUN'S RESERVATION (D-RELEASED-OFFLINE-TOOL-RUN-IN-FLIGHT-ACROSS-THE-RUNEXCL-
 * STAMP-IS-NOT-EXCLUDED, D-RELEASED-CHK-MXFS-WRITES-A-RUNEXCL-VOLUME-IT-ONLY-WARNS-
 * ABOUT, D-RELEASED-MOUNT-IN-FLIGHT-ACROSS-THE-RUNEXCL-STAMP; docs/run-exclusion-
 * format.md).  The claim's mark and looks keep today's writers and mounts apart from
 * a run, but a released (0.90.132 or earlier) tool or mount that read the volume
 * before the run's mark -- or before chk_mxfs -U stamped the format -- writes after
 * it without looking at anything a run writes.  So on a SCSI LUN a run holds, for as
 * long as its mark stands, a PERSISTENT RESERVATION: Write Exclusive - Registrants
 * Only (type 5) under a key of its own, registered through the block layer on the
 * device the tool opened (every path of a multipath map; sd sets APTPL).  A write
 * from an initiator that is not registered -- every released offline tool: none
 * registers -- fails at the target with RESERVATION CONFLICT.  A mount, released or
 * today's, registers, may write its own PR-ledger entry, and its RESERVE of Write
 * Exclusive - All Registrants meets this one: it is refused inside its DLM init,
 * before any heartbeat-slot claim.
 *
 * The key stands only while the mark does: a fresh run registers after its mark has
 * landed and lets the key go before it clears the mark, so a run stopped anywhere
 * leaves a mark alone or a mark with its key -- never a key alone.  The -r that takes
 * a mark over (its owner proven over) preempts the stopped run's key.  The key's top
 * 32 bits read "MXOR" (dlm/scsipr.h MXFS_RUN_KEY_PREFIX): no module key carries it,
 * and a mount past its recheck retires one as it does resize_mxfs's MXRZ keys.
 * MXFS_OFF_RUN_RESERVE=0 is the control: no reservation, as before.
 */
#include <linux/pr.h>
#define MXFS_OFF_RUN_KEY_PREFIX  0x4D584F5200000000ULL      /* "MXOR" */
#define MXFS_OFF_RUN_KEY_MASK    0xFFFFFFFF00000000ULL
/* Write Exclusive - Registrants Only as READ RESERVATION reports it: the SCSI type
 * code.  The block layer's ioctls take their own enum (linux/pr.h
 * PR_WRITE_EXCLUSIVE_REG_ONLY, which is 3, mapped to SCSI 5 by block_pr_type_to_scsi):
 * a read-back is never compared with that enum (lapq_rif3: every run refused its own
 * reservation that way) */
#define MXFS_OFF_SCSI_PR_WE_RO   0x05
/* this run's key while it is registered */
static uint64_t mxfs_off_own_key;
/* a takeover, until it has preempted them: the run keys of the mark it takes over
 * are not counted as writers */
static bool mxfs_off_tolerate_run_keys;

static inline bool mxfs_off_run_key(uint64_t k)
{
    return (k & MXFS_OFF_RUN_KEY_MASK) == MXFS_OFF_RUN_KEY_PREFIX;
}

/* the keys READ KEYS listed, folded to those that can write beside this run: less
 * its own, and in a takeover the stopped run's it is about to preempt */
static inline int mxfs_off_foreign_keys(uint64_t *keys, int n)
{
    int m = 0;

    for (int i = 0; i < n; i++)
        if (!(mxfs_off_own_key && keys[i] == mxfs_off_own_key) &&
            !(mxfs_off_tolerate_run_keys && mxfs_off_run_key(keys[i])))
            keys[m++] = keys[i];
    return m;
}

/* PERSISTENT RESERVE IN, READ RESERVATION: 1 a reservation is held (its key and
 * type out), 0 none, -1 no answer (never read as "none") */
static inline int mxfs_off_pr_read_resv(int fd, uint64_t *key, int *type)
{
    unsigned char cdb[10], sense[32], data[24];
    sg_io_hdr_t io;

    for (int attempt = 0; ; attempt++) {
        int skey, got;
        uint32_t addl;

        memset(cdb, 0, sizeof(cdb));
        cdb[0] = 0x5E;                  /* PERSISTENT RESERVE IN */
        cdb[1] = 0x01;                  /* READ RESERVATION */
        cdb[8] = sizeof(data);
        memset(&io, 0, sizeof(io));
        memset(sense, 0, sizeof(sense));
        memset(data, 0, sizeof(data));
        io.interface_id = 'S';
        io.dxfer_direction = SG_DXFER_FROM_DEV;
        io.cmd_len = sizeof(cdb);
        io.mx_sb_len = sizeof(sense);
        io.dxfer_len = sizeof(data);
        io.dxferp = data;
        io.cmdp = cdb;
        io.sbp = sense;
        io.timeout = 20000;
        if (ioctl(fd, SG_IO, &io) < 0)
            return -1;
        if (io.status == 0 && io.host_status == 0 && io.driver_status == 0) {
            got = (int)io.dxfer_len - io.resid;
            if (got < 8)
                return -1;
            addl = ((uint32_t)data[4] << 24) | ((uint32_t)data[5] << 16) |
                   ((uint32_t)data[6] << 8) | data[7];
            if (addl == 0)
                return 0;
            if (addl < 16 || got < 22)
                return -1;
            *key = 0;
            for (int b = 0; b < 8; b++)
                *key = (*key << 8) | data[8 + b];
            *type = data[21] & 0x0f;
            return 1;
        }
        if ((io.status == 0x08 || io.status == 0x28) && attempt < 5) {
            usleep(200000);
            continue;
        }
        if (io.sb_len_wr < 3)
            return -1;
        skey = (sense[0] & 0x7f) >= 0x72 ? (sense[1] & 0x0f) : (sense[2] & 0x0f);
        if (skey == 0x06 && attempt < 5) {
            usleep(200000);
            continue;
        }
        return -1;
    }
}

/* PERSISTENT RESERVE IN, REPORT CAPABILITIES: is persist through power loss active
 * (PTPL_A, byte 3 bit 0)?  1 active, 0 not, -1 no answer (never read as either).
 * sd sets APTPL on every REGISTER; this is the target confirming it keeps the
 * registrations, and so the run's reservation, across its own restart -- the
 * module refuses to mount on a target that does not (dlm/scsipr.c
 * P303-FENCECAP-NOPERSIST). */
static inline int mxfs_off_pr_ptpl_active(int fd)
{
    unsigned char cdb[10], sense[32], data[8];
    sg_io_hdr_t io;

    for (int attempt = 0; ; attempt++) {
        int skey;

        memset(cdb, 0, sizeof(cdb));
        cdb[0] = 0x5E;                  /* PERSISTENT RESERVE IN */
        cdb[1] = 0x02;                  /* REPORT CAPABILITIES */
        cdb[8] = sizeof(data);
        memset(&io, 0, sizeof(io));
        memset(sense, 0, sizeof(sense));
        memset(data, 0, sizeof(data));
        io.interface_id = 'S';
        io.dxfer_direction = SG_DXFER_FROM_DEV;
        io.cmd_len = sizeof(cdb);
        io.mx_sb_len = sizeof(sense);
        io.dxfer_len = sizeof(data);
        io.dxferp = data;
        io.cmdp = cdb;
        io.sbp = sense;
        io.timeout = 20000;
        if (ioctl(fd, SG_IO, &io) < 0)
            return -1;
        if (io.status == 0 && io.host_status == 0 && io.driver_status == 0) {
            if ((int)io.dxfer_len - io.resid < 4)
                return -1;
            return (data[3] & 0x01) ? 1 : 0;
        }
        if ((io.status == 0x08 || io.status == 0x28) && attempt < 5) {
            usleep(200000);
            continue;
        }
        if (io.sb_len_wr < 3)
            return -1;
        skey = (sense[0] & 0x7f) >= 0x72 ? (sense[1] & 0x0f) : (sense[2] & 0x0f);
        if (skey == 0x06 && attempt < 5) {
            usleep(200000);
            continue;
        }
        return -1;
    }
}

/* PERSISTENT RESERVE OUT, PREEMPT AND ABORT (scsi_type the SCSI code: 5 WE-RO, 7
 * WE-AR) through SG_IO: the block layer's IOC_PR_PREEMPT_ABORT loses its abort on a
 * dm-multipath map (drivers/md/dm.c dm_pr_preempt passes no abort), so a preempted
 * initiator's queued writes would not be aborted.  0 GOOD, -2 no SG_IO here, -1
 * failed (the outcome is read back by the caller) */
static inline int mxfs_off_pr_preempt_abort_sg(int fd, uint64_t ours, uint64_t victim,
                                               int scsi_type)
{
    unsigned char cdb[10], sense[32], data[24];
    sg_io_hdr_t io;

    for (int attempt = 0; ; attempt++) {
        int skey;

        memset(cdb, 0, sizeof(cdb));
        memset(data, 0, sizeof(data));
        cdb[0] = 0x5F;                  /* PERSISTENT RESERVE OUT */
        cdb[1] = 0x05;                  /* PREEMPT AND ABORT */
        cdb[2] = (unsigned char)(scsi_type & 0x0f);     /* LU scope */
        cdb[8] = sizeof(data);
        for (int b = 0; b < 8; b++) {
            data[b] = (unsigned char)(ours >> (56 - 8 * b));
            data[8 + b] = (unsigned char)(victim >> (56 - 8 * b));
        }
        memset(&io, 0, sizeof(io));
        memset(sense, 0, sizeof(sense));
        io.interface_id = 'S';
        io.dxfer_direction = SG_DXFER_TO_DEV;
        io.cmd_len = sizeof(cdb);
        io.mx_sb_len = sizeof(sense);
        io.dxfer_len = sizeof(data);
        io.dxferp = data;
        io.cmdp = cdb;
        io.sbp = sense;
        io.timeout = 20000;
        if (ioctl(fd, SG_IO, &io) < 0)
            return (errno == ENOTTY || errno == EINVAL || errno == EOPNOTSUPP) ? -2 : -1;
        if (io.status == 0 && io.host_status == 0 && io.driver_status == 0)
            return 0;
        if ((io.status == 0x08 || io.status == 0x28) && attempt < 5) {
            usleep(200000);
            continue;
        }
        if (io.sb_len_wr < 3)
            return -1;
        skey = (sense[0] & 0x7f) >= 0x72 ? (sense[1] & 0x0f) : (sense[2] & 0x0f);
        if (skey == 0x06 && attempt < 5) {
            usleep(200000);
            continue;
        }
        return -1;
    }
}

/* is <key> among the registered?  1 yes, 0 no, -1 cannot tell */
static inline int mxfs_off_pr_key_present(int fd, uint64_t key)
{
    uint64_t keys[MXFS_OFF_PR_MAX_KEYS];
    int unsupported = 0;
    int n = mxfs_off_pr_read_keys(fd, keys, MXFS_OFF_PR_MAX_KEYS, &unsupported);

    if (n < 0)
        return -1;
    for (int i = 0; i < n; i++)
        if (keys[i] == key)
            return 1;
    return 0;
}

/*
 * The DRBD minor behind `fd`, or -1 when it is not a DRBD device.  The major
 * comes from /proc/devices ("147 drbd" on Linux), never from a constant.
 */
static inline int mxfs_off_drbd_minor(int fd)
{
    struct stat st;
    FILE *f;
    char line[128];
    int major_nr = -1;

    if (fstat(fd, &st) < 0 || !S_ISBLK(st.st_mode))
        return -1;
    f = fopen("/proc/devices", "re");
    if (!f)
        return -1;
    while (fgets(line, sizeof(line), f)) {
        int m;
        char name[64];

        if (sscanf(line, "%d %63s", &m, name) == 2 && strcmp(name, "drbd") == 0) {
            major_nr = m;
            break;
        }
    }
    fclose(f);
    if (major_nr < 0 || (int)major(st.st_rdev) != major_nr)
        return -1;
    return (int)minor(st.st_rdev);
}

/*
 * minor's line in /proc/drbd (DRBD 8.4: " N: cs:<conn> ro:<local>/<peer>
 * ds:<local>/<peer> <protocol> ..."), each field into its buffer (cs 64, ro 128,
 * ds 64, proto 8).  0 found, -1 not (unreadable, or no such minor).
 */
static inline int mxfs_off_drbd_line(int minor, char *cs, char *ro, char *ds, char *proto)
{
    FILE *f = fopen("/proc/drbd", "re");
    char line[512];
    int found = -1;

    cs[0] = ro[0] = ds[0] = proto[0] = '\0';
    while (f && fgets(line, sizeof(line), f)) {
        int m;

        if (sscanf(line, " %d: cs:%63s ro:%127s ds:%63s %7s", &m, cs, ro, ds,
                   proto) >= 4 && m == minor) {
            found = 0;
            break;
        }
        cs[0] = ro[0] = ds[0] = proto[0] = '\0';
    }
    if (f)
        fclose(f);
    return found;
}

/* one counter of minor's statistics line, the line after its own in DRBD 8.4's
 * /proc/drbd ("    ns:N nr:N dw:N dr:N ... oos:N"): key is "nr:", "oos:" and the
 * like.  Its value, or -1 (no such minor, or no such field) */
static inline long mxfs_off_drbd_counter(int minor, const char *key)
{
    char line[512], *p, *e;
    long id, v = -1;
    bool here = false;
    FILE *f = fopen("/proc/drbd", "re");

    while (f && fgets(line, sizeof(line), f)) {
        p = line;
        while (*p == ' ')
            p++;
        id = strtol(p, &e, 10);
        if (e != p && *e == ':') {
            here = id == minor;
            continue;
        }
        /* the field must start a word: "nr:" is not the tail of another name */
        if (here && (p = strstr(line, key)) && (p == line || p[-1] == ' ' ||
                                                p[-1] == '\t')) {
            v = strtol(p + strlen(key), NULL, 10);
            break;
        }
    }
    if (f)
        fclose(f);
    return v;
}

/*
 * THE DRBD RUN FENCE (D-DRBD-PEER-PROMOTED-DURING-AN-OFFLINE-RUN-IS-NOT-EXCLUDED).
 * On a DRBD replica the looks prove the peer Secondary, but nothing kept it so: a
 * peer promoted between two looks could write through the link onto the replica
 * the run is rewriting.  So a run takes the link down from its own side before its
 * mark (mxfs_off_drbd_fence_take).  Under the fencing policy MeshXFS requires
 * (resource-and-stonith, docs/drbd-setup.md), DRBD 8.4 refuses a Primary's plain
 * disconnect and retries it with the peer's disk Outdated in the same cluster-wide
 * state change (drivers/block/drbd/drbd_nl.c conn_try_disconnect): this replica
 * ends StandAlone, which accepts no connection, and the peer Outdated, which DRBD
 * promotes only with --force.  No write of the peer's can reach this replica until
 * the run reconnects at its end, when the run's writes resync to the peer.  An
 * allow-two-primaries=no setting for the run (the design's first shape) is undone
 * from the peer's side, which this replica adopts unchecked (drbd_receiver.c
 * receive_protocol, P_PROTOCOL_UPDATE).  Measured: lapq_rfn1
 * (tests/drbd_runfence_lap.sh).  MXFS_OFF_DRBD_FENCE=0 is the control.
 *
 * StandAlone refuses only connections that come IN.  Anything on this host that
 * gives the resource a net config again connects it OUT: 'drbdadm adjust' or
 * 'connect' (by hand, by 'systemctl reload drbd', by automation), and mxfs-drbd@'s
 * own boot and guard, whose trigger is exactly the fence's state.  The handshake
 * then makes the peer SyncTarget, which DRBD promotes, and its writes replicate
 * onto the replica the run is rewriting (fresh-context review
 * /mxfs/evidence/review_drbd_runfence_1203.txt, F1).  So the fence is also a BLOCK
 * and a RECORD, both taken around the disconnect and lifted with it:
 *  - the block: a host-local nft table (inet mxfs_runfence_<res>) dropping every
 *    TCP packet to or from the peer on the resource's ports, put in after the
 *    disconnect (before it, the disconnect's own state change could not reach the
 *    peer, and DRBD would run the fence-peer handler on a lost link).  A connect
 *    made on this host during the run then never completes a handshake;
 *  - the record: /var/lib/mxfs/drbd-runfence.<res>, written before the disconnect,
 *    naming the run (its owner record, as the mark carries it: host, boot, pid,
 *    start time).  mxfs-drbd@ leaves a resource alone while it exists, and a
 *    takeover lifts only a fence whose record names a run that is over (a fence
 *    with no record is not a stopped run's: a fence-self exclusion leaves the very
 *    same DRBD state, review F7);
 *  - the epoch: what the state test cannot see.  A fence undone and made again
 *    between two checks reads the same (review F2), so each check also finds this
 *    replica's received-data counter (/proc/drbd nr:, reset by a connect and moved
 *    by every byte the peer sends) as the fence left it, and the run's final
 *    checks find DRBD's generation identifiers unchanged (a resync rotates them).
 * Every write of the run checks the state and the counter first (one read of
 * /proc/drbd), as a SCSI run checks its reservation.  MXFS_OFF_DRBD_FENCE_BLOCK=0
 * is the control for the block and the record: the fence as rfv1/rfv2 measured it.
 */
static bool mxfs_off_drbd_fenced;           /* this run took the link down */
static char mxfs_off_drbd_res[128];         /* the resource it took down */
static long mxfs_off_drbd_nr0 = -1;         /* its nr: counter at the fence; -1 unread */
static char mxfs_off_drbd_gi0[160];         /* its generation identifiers; "" unread */
static char mxfs_off_drbd_res_lifted[128];  /* the resource a takeover's lift used */

/* the fence stands on minor: the link StandAlone, this replica Primary and the
 * peer's disk Outdated.  The state alone: a stopped run's fence reads the same */
static inline bool mxfs_off_drbd_fence_holds(int minor)
{
    char cs[64], ro[128], ds[64], proto[8];
    const char *pd;

    if (mxfs_off_drbd_line(minor, cs, ro, ds, proto) < 0)
        return false;
    pd = strchr(ds, '/');
    return !strcmp(cs, "StandAlone") && !strncmp(ro, "Primary/", 8) && pd &&
           !strcmp(pd + 1, "Outdated");
}

/* THIS run's fence still stands on minor: the state, and nothing received from the
 * peer since the fence was taken (the nr: counter as the fence left it).  A connect
 * resets the counter and every byte of the peer's adds to it, so a fence undone and
 * made again between two checks, with the peer's writes landed in between, fails
 * here though its state reads the same (review F2) */
static inline bool mxfs_off_drbd_fence_ours(int minor)
{
    if (!mxfs_off_drbd_fence_holds(minor))
        return false;
    return mxfs_off_drbd_nr0 < 0 || mxfs_off_drbd_counter(minor, "nr:") == mxfs_off_drbd_nr0;
}

/*
 * The DRBD half of the proof for minor `minor`, read from /proc/drbd (the
 * 8.4 per-minor line " N: cs:<conn> ro:<local>/<peer> ds:<local>/<peer>").
 * 0 = the peer cannot write this replica now; -1 = it can, or it cannot be
 * shown that it cannot.  `quiet` suppresses the success line, for the
 * rechecks a repair makes before each destructive step.
 */
static inline int mxfs_off_drbd_prove(int minor, int quiet)
{
    /* connection states in which no peer write can reach this replica */
    static const char *const link_down[] = {
        "StandAlone", "Disconnecting", "Unconnected", "Timeout", "BrokenPipe",
        "NetworkFailure", "ProtocolError", "TearDown", "WFConnection", NULL
    };
    FILE *f;
    char line[512], cs[64] = "", rl[128] = "", rp[128] = "", ds[64] = "";
    int found = 0, down = 0, i;

    /* a run that took the link down holds the peer out by that fence alone: it
     * must still stand (THE DRBD RUN FENCE) */
    if (mxfs_off_drbd_fenced) {
        if (mxfs_off_drbd_fence_ours(minor))
            return 0;
        fprintf(stderr, "  EXCLUSION LOST: drbd%d is no longer StandAlone with the peer's "
                "disk Outdated and nothing received from it since the fence: this run's "
                "DRBD fence was undone (the link reconnected, the peer's disk is no longer "
                "Outdated, or data from the peer reached this replica).  Refusing.\n",
                minor);
        return -1;
    }
    f = fopen("/proc/drbd", "re");
    if (!f) {
        fprintf(stderr, "  CANNOT PROVE: /proc/drbd is not readable, so the "
                "peer's role is unknown.  Refusing.\n");
        return -1;
    }
    while (fgets(line, sizeof(line), f)) {
        int m;
        char ro[128];

        if (sscanf(line, " %d: cs:%63s ro:%127s ds:%63s", &m, cs, ro, ds) == 4 &&
            m == minor) {
            char *slash = strchr(ro, '/');

            if (!slash)
                break;
            *slash = 0;
            snprintf(rl, sizeof(rl), "%s", ro);
            snprintf(rp, sizeof(rp), "%s", slash + 1);
            found = 1;
            break;
        }
    }
    fclose(f);
    if (!found) {
        fprintf(stderr, "  CANNOT PROVE: /proc/drbd describes no minor %d "
                "(a DRBD 9 /proc/drbd carries no per-minor state).  "
                "Refusing.\n", minor);
        return -1;
    }
    if (strcmp(rl, "Primary") != 0) {
        fprintf(stderr, "  CANNOT PROVE: drbd%d is %s here, not Primary — this "
                "host cannot be the one writer.  Refusing.\n", minor, rl);
        return -1;
    }
    for (i = 0; link_down[i]; i++)
        if (strcmp(cs, link_down[i]) == 0)
            down = 1;
    if (strcmp(rp, "Secondary") == 0) {
        if (!quiet)
            printf("  DRBD: drbd%d cs:%s ro:%s/%s ds:%s — the peer is "
                   "Secondary and cannot write\n", minor, cs, rl, rp, ds);
        return 0;
    }
    if (down) {
        if (!quiet)
            printf("  DRBD: drbd%d cs:%s ro:%s/%s ds:%s — the replication link "
                   "is down: no peer write can reach this replica\n",
                   minor, cs, rl, rp, ds);
        return 0;
    }
    fprintf(stderr, "  PEER CAN WRITE: drbd%d cs:%s ro:%s/%s ds:%s — the link "
            "is up and the peer is %s.\n        Demote it (drbdadm secondary) "
            "or take the link down, then re-run.\n", minor, cs, rl, rp, ds, rp);
    return -1;
}

/* Where heartbeat slot `slot`'s record is: the slot-th 512-byte unit of the
 * disklock region, which on a volume formatted for larger logical blocks
 * (lbs, from the envelope: docs/4kn-support.md) is the first 512 bytes of a
 * block of its own. */
static inline uint64_t mxfs_off_hb_offset(uint64_t disklock_offset, int slot,
                                          uint32_t lbs)
{
    return mxfs_rec_phys(disklock_offset,
                         disklock_offset + (uint64_t)slot * MXFS_OFF_HB_RECORD_SIZE,
                         lbs);
}

/*
 * The REMOTE and LUN proofs.  fd is the caller's O_EXCL descriptor (the LOCAL
 * proof), dfd an O_DIRECT descriptor on the same device, lbs the volume's
 * logical block size (mxfs_super_lbs).  Prints what it proved and every reason
 * it could not; returns 0 only when all proofs hold.
 */
/*
 * The REMOTE half alone: no ACTIVE heartbeat record at `disklock_offset` advances
 * across the recheck window.  0 quiet; -1 a slot is beating (printed).  A dead
 * node's stale ACTIVE record does not advance, so it never refuses.  mkfs_mxfs
 * runs it at its new layout's disklock offset when the device holds no usable
 * envelope (no other place to look).
 */
static inline int mxfs_off_hb_window_quiet(int dfd, uint64_t disklock_offset,
                                           uint32_t lbs)
{
    uint64_t hb_ts[MXFS_OFF_HB_SLOTS], hb_ep[MXFS_OFF_HB_SLOTS];
    int hb_live[MXFS_OFF_HB_SLOTS];
    int slot, moved = 0;

    for (slot = 0; slot < MXFS_OFF_HB_SLOTS; slot++) {
        uint8_t sec[512];
        const struct mxfs_off_hb_hdr *hh = (const void *)sec;

        hb_live[slot] = 0;
        /* a slot that cannot be read is not a quiet one: refuse (code review of mkfs_mxfs's
         * run exclusion, F4 -- a read error used to count as "not live") */
        if (mxfs_off_read_sector_direct(dfd, mxfs_off_hb_offset(disklock_offset,
                                                                slot, lbs),
                                        sec) < 0) {
            fprintf(stderr, "  CANNOT PROVE: heartbeat slot %d could not be read, so a "
                    "node beating there cannot be ruled out.  Refusing.\n", slot);
            return -1;
        }
        if (hh->magic == MXFS_OFF_HB_MAGIC &&
            hh->flags == MXFS_OFF_HB_FLAG_ACTIVE) {
            hb_live[slot] = 1;
            hb_ts[slot] = hh->timestamp_ms;
            hb_ep[slot] = hh->epoch;
        }
    }
    printf("  rechecking heartbeat liveness for %d ms ...\n",
           MXFS_OFF_HB_RECHECK_MS);
    usleep((useconds_t)MXFS_OFF_HB_RECHECK_MS * 1000);
    for (slot = 0; slot < MXFS_OFF_HB_SLOTS; slot++) {
        uint8_t sec[512];
        const struct mxfs_off_hb_hdr *hh = (const void *)sec;

        if (!hb_live[slot])
            continue;
        if (mxfs_off_read_sector_direct(dfd, mxfs_off_hb_offset(disklock_offset,
                                                                slot, lbs),
                                        sec) < 0) {
            fprintf(stderr, "  CANNOT PROVE: heartbeat slot %d could not be read again, so "
                    "whether it advanced cannot be told.  Refusing.\n", slot);
            return -1;
        }
        if (hh->magic == MXFS_OFF_HB_MAGIC &&
            hh->flags == MXFS_OFF_HB_FLAG_ACTIVE &&
            (hh->timestamp_ms != hb_ts[slot] || hh->epoch != hb_ep[slot])) {
            fprintf(stderr, "  LIVE: heartbeat slot %d (node %u) is still "
                    "beating — a node has this\n        filesystem mounted.  "
                    "Unmount everywhere first.\n", slot, hh->node_id);
            moved++;
        }
    }
    if (moved)
        return -1;
    printf("  no heartbeat advanced: no node is mounted\n");
    return 0;
}

static inline int mxfs_off_prove_no_writer(int fd, int dfd,
                                           uint64_t disklock_offset,
                                           uint32_t lbs)
{
    uint64_t keys[MXFS_OFF_PR_MAX_KEYS];
    int nkeys, unsupported, i;
    struct stat st;

    if (mxfs_off_hb_window_quiet(dfd, disklock_offset, lbs) != 0)
        return -1;

    if (fstat(fd, &st) == 0 && S_ISREG(st.st_mode)) {
        printf("  SCSI PR: not applicable to an image file\n");
        return 0;
    }
    /* TEST ONLY: a test harness's own loop device (MXFS_OFF_TEST_LOOP, the same
     * override the run claim honours) is an image on this host, not a LUN */
    if (S_ISBLK(st.st_mode) && major(st.st_rdev) == 7 && getenv("MXFS_OFF_TEST_LOOP")) {
        printf("  SCSI PR: not applicable to a test loop device\n");
        return 0;
    }
    i = mxfs_off_drbd_minor(fd);
    if (i >= 0)
        return mxfs_off_drbd_prove(i, 0);
    nkeys = mxfs_off_pr_read_keys(fd, keys, MXFS_OFF_PR_MAX_KEYS, &unsupported);
    if (unsupported || nkeys < 0) {
        fprintf(stderr,
            "  CANNOT PROVE: this LUN does not answer PERSISTENT RESERVE IN, "
            "so there is no\n        way to show that no initiator can write "
            "to it right now.  A quiet\n        heartbeat table is not proof "
            "of exclusion.  Refusing.\n");
        return -1;
    }
    nkeys = mxfs_off_foreign_keys(keys, nkeys);     /* not this run's own */
    if (nkeys > 0) {
        fprintf(stderr, "  REGISTERED: %d initiator key(s) are still "
                "registered on this LUN and can\n        write to it right "
                "now regardless of their heartbeats:\n", nkeys);
        for (i = 0; i < nkeys; i++)
            fprintf(stderr, "          0x%016llx%s\n", (unsigned long long)keys[i],
                    mxfs_off_run_key(keys[i]) ? "  (an offline run's key: a run is in "
                    "progress, or one stopped -- its mark names the tool; when none runs "
                    "on any node, that tool's takeover removes it: chk_mxfs -y -r for "
                    "chk_mxfs and mxfs_admin, mkfs_mxfs -f again for mkfs_mxfs)" : "");
        fprintf(stderr, "        Fence or deregister them, then re-run.\n");
        return -1;
    }
    printf("  SCSI PR: no registered initiator — nothing can write to this "
           "LUN\n");
    return 0;
}

/*
 * The device-level half again, without the heartbeat window: what a tool that
 * holds the device for a long repair re-proves immediately before each
 * destructive step.  A peer promoted, or an initiator registered, since the
 * full proof is caught here instead of after the write.  0 = still excluded.
 */
static inline int mxfs_off_writer_recheck(int fd)
{
    uint64_t keys[MXFS_OFF_PR_MAX_KEYS];
    struct stat st;
    int m, n, unsupported;

    if (fstat(fd, &st) == 0 && S_ISREG(st.st_mode))
        return 0;
    if (S_ISBLK(st.st_mode) && major(st.st_rdev) == 7 && getenv("MXFS_OFF_TEST_LOOP"))
        return 0;           /* TEST ONLY: a harness's loop device, as above */
    m = mxfs_off_drbd_minor(fd);
    if (m >= 0)
        return mxfs_off_drbd_prove(m, 1);
    n = mxfs_off_pr_read_keys(fd, keys, MXFS_OFF_PR_MAX_KEYS, &unsupported);
    if (n > 0)
        n = mxfs_off_foreign_keys(keys, n);         /* not this run's own */
    if (unsupported || n != 0) {
        fprintf(stderr, "  EXCLUSION LOST: %s\n", unsupported || n < 0 ?
                "the LUN no longer answers PERSISTENT RESERVE IN" :
                "an initiator registered on the LUN during the repair");
        return -1;
    }
    return 0;
}

/* ═══════════════════════════════════════════════════════════════════════════
 * THE OFFLINE RUN CLAIM, shared by every tool that writes a volume offline
 * (resize_mxfs, chk_mxfs's repairs, mxfs_admin).
 *
 * A mount reads the primary superblock (refusing sb_inprogress) BEFORE it
 * claims its heartbeat slot, and reads it again after (the module's
 * resize_mark_recheck, which also compares the envelope's CRC).  So a writer
 * marks the primary superblock FIRST and looks AFTER: either its look sees the
 * mount's slot or PR key, or the mount's second read sees the mark (or the
 * change).  On SCSI the mark is a COMPARE AND WRITE from the image the writer
 * read, so of two offline writers on two nodes only one marks.  Every read here
 * comes off the platter: READ(16) with FUA on SCSI (a plain read on the SCST
 * path can be older than another initiator's last write).  D-RESIZE-MXFS-RACES-
 * A-MOUNT-OR-RESIZE-BEFORE-ITS-IN-PROGRESS-MARK, D-CHK-MXFS-REPAIR-AND-MXFS-
 * ADMIN-WRITE-WITHOUT-THE-OFFLINE-RUN-EXCLUSION.
 * ═══════════════════════════════════════════════════════════════════════════ */
#include <dirent.h>
#include <stdbool.h>
#include <time.h>
#include <sys/file.h>               /* flock */
#include <signal.h>                 /* kill(pid, 0): the owner's liveness */
#include <ctype.h>                  /* the hardware UUID's digits (THIS MACHINE'S BOOTS) */
#include <linux/fs.h>               /* BLKFLSBUF */

static bool mxfs_off_is_blkdev;
/* -1 not tried yet, 1 SG_IO answers (SCSI), 0 it does not: direct I/O */
static int mxfs_off_sg = -1;
/* the target takes the FUA bit on READ(16) / COMPARE AND WRITE (cleared on its
 * first ILLEGAL REQUEST for one) */
static bool mxfs_off_fua_read = true, mxfs_off_fua_caw = true;
/* the volume's logical block size, once its envelope is read */
static uint32_t mxfs_off_lbs;

#define MXFS_OFF_SG_TIMEOUT_MS  20000   /* one command on a path that answers */
#define MXFS_OFF_SG_RETRIES     5       /* a dm-multipath path's first command gets a UA */

/* len bytes at off through this host's descriptor, into an aligned bounce
 * buffer (O_DIRECT on a device) */
static inline int mxfs_off_read_direct(int fd, uint64_t off, void *buf, uint64_t len)
{
    uint8_t *a = NULL;
    uint64_t done = 0;

    if (posix_memalign((void **)&a, 4096, len) != 0)
        return -1;
    while (done < len) {
        ssize_t r = pread(fd, a + done, len - done, (off_t)(off + done));

        if (r <= 0) {
            free(a);
            return -1;
        }
        done += (uint64_t)r;
    }
    memcpy(buf, a, len);
    free(a);
    return 0;
}

/* 0 done, 1 MISCOMPARE, -2 the device does not do it (not SCSI, or ILLEGAL
 * REQUEST), -4 RESERVATION CONFLICT (not executed), -1 any other failure (a short
 * transfer included) */
static inline int mxfs_off_sg_cmd(int fd, unsigned char *cdb, int cdblen, void *buf,
                                  uint32_t len, int dir)
{
    for (int attempt = 0; ; attempt++) {
        sg_io_hdr_t io;
        unsigned char sense[64];
        int key;

        memset(&io, 0, sizeof(io));
        memset(sense, 0, sizeof(sense));
        io.interface_id = 'S';
        io.cmd_len = (unsigned char)cdblen;
        io.cmdp = cdb;
        io.dxferp = buf;
        io.dxfer_len = len;
        io.dxfer_direction = dir;
        io.sbp = sense;
        io.mx_sb_len = sizeof(sense);
        io.timeout = MXFS_OFF_SG_TIMEOUT_MS;
        if (ioctl(fd, SG_IO, &io) < 0) {
            /* never sent: dm-multipath reloading its table (EAGAIN) or holding no
             * path (ENOTCONN) refuses the ioctl before any path sees it */
            if ((errno == EAGAIN || errno == ENOTCONN) && attempt < MXFS_OFF_SG_RETRIES) {
                usleep(200000 << (attempt < 4 ? attempt : 4));
                continue;
            }
            return (errno == ENOTTY || errno == EINVAL || errno == EOPNOTSUPP) ?
                   -2 : -1;
        }
        if (io.status == 0 && io.host_status == 0 && io.driver_status == 0) {
            /* GOOD with less transferred than asked (a device under queue
             * pressure) is no read: the buffer would hand back whatever it
             * held before */
            if (dir == SG_DXFER_FROM_DEV && io.resid != 0)
                return -1;
            return 0;
        }
        /* RESERVATION CONFLICT: a definite refusal -- another initiator holds the
         * LUN; the command was not executed */
        if (io.status == 0x18)
            return -4;
        /* BUSY / TASK SET FULL: the device asks for the command again */
        if ((io.status == 0x08 || io.status == 0x28) && attempt < MXFS_OFF_SG_RETRIES) {
            usleep(200000 << (attempt < 4 ? attempt : 4));
            continue;
        }
        if (io.sb_len_wr < 3)
            return -1;
        key = (sense[0] & 0x7f) >= 0x72 ? (sense[1] & 0x0f) : (sense[2] & 0x0f);
        {
            bool desc = (sense[0] & 0x7f) >= 0x72;
            uint8_t asc = desc ? sense[2] : (io.sb_len_wr > 12 ? sense[12] : 0);
            uint8_t ascq = desc ? sense[3] : (io.sb_len_wr > 13 ? sense[13] : 0);

            /* NOT READY, becoming ready / ALUA state transition: the command was
             * not executed; the device asks for it again */
            if (key == 0x02 && asc == 0x04 && (ascq == 0x01 || ascq == 0x0A) &&
                attempt < MXFS_OFF_SG_RETRIES) {
                usleep(200000 << (attempt < 4 ? attempt : 4));
                continue;
            }
            /* this initiator's reservation or registration preempted or released
             * (2A/03-05): another initiator fenced it -- stop, never reissue */
            if (key == 0x06 && asc == 0x2A && ascq >= 0x03 && ascq <= 0x05)
                return -1;
        }
        if (key == 0x0e)
            return 1;                   /* MISCOMPARE */
        if (key == 0x05)
            return -2;                  /* ILLEGAL REQUEST */
        if (key == 0x06 && attempt < MXFS_OFF_SG_RETRIES) {
            usleep(200000);
            continue;                   /* UNIT ATTENTION: reissue */
        }
        return -1;
    }
}

static inline void mxfs_off_sg_lba_cdb(unsigned char *cdb, uint8_t op, uint64_t lba,
                                       uint32_t blocks, bool fua)
{
    memset(cdb, 0, 16);
    cdb[0] = op;
    cdb[1] = fua ? 0x08 : 0;            /* FUA */
    for (int i = 0; i < 8; i++)
        cdb[2 + i] = (uint8_t)(lba >> (56 - 8 * i));
    cdb[10] = (uint8_t)(blocks >> 24);
    cdb[11] = (uint8_t)(blocks >> 16);
    cdb[12] = (uint8_t)(blocks >> 8);
    cdb[13] = (uint8_t)blocks;
}

/* len bytes at off (both multiples of lbs) from the platter: READ(16) with FUA
 * on SCSI (without the bit on a target that refuses it, as the kernel's read
 * falls back), directly on a device that does not answer SG_IO */
static inline int mxfs_off_plat_read(int fd, uint64_t off, void *buf, uint32_t len,
                                     uint32_t lbs)
{
    if (mxfs_off_is_blkdev && mxfs_off_sg != 0) {
        uint8_t *ab = NULL;
        unsigned char cdb[16];
        int rc;

        if (posix_memalign((void **)&ab, 4096, len) != 0)
            return -1;
        for (;;) {
            memset(ab, 0, len);
            mxfs_off_sg_lba_cdb(cdb, 0x88, off / lbs, len / lbs, mxfs_off_fua_read);
            rc = mxfs_off_sg_cmd(fd, cdb, 16, ab, len, SG_DXFER_FROM_DEV);
            if (rc == 0) {
                mxfs_off_sg = 1;
                memcpy(buf, ab, len);
                free(ab);
                return 0;
            }
            /* ILLEGAL REQUEST on a device that answers SG_IO: the FUA bit */
            if (rc == -2 && mxfs_off_fua_read && mxfs_off_sg != 0) {
                unsigned char tur[6] = {0};         /* TEST UNIT READY */

                if (mxfs_off_sg_cmd(fd, tur, 6, NULL, 0, SG_DXFER_NONE) == 0) {
                    mxfs_off_fua_read = false;
                    continue;
                }
            }
            break;
        }
        free(ab);
        if (rc != -2 || mxfs_off_sg == 1) {
            fprintf(stderr, "platter read of %u bytes at %llu failed\n", len,
                    (unsigned long long)off);
            return -1;
        }
        mxfs_off_sg = 0;
    }
    return mxfs_off_read_direct(fd, off, buf, len);
}

/* Say which read the run's looks used (D-RESIZE-RUN-EXCLUSION-ASSUMES-COHERENT-
 * READS-WHERE-FUA-IS-DECLARED-OFF): READ(16) with FUA, without it (the target
 * refused the bit: the exclusion then rests on the target serving no read from a
 * cache that missed another initiator's write, tools/fua_verify readplain checks
 * it), or a direct read (no SG_IO: not a SCSI device).  And what this host's
 * module declares (fua_disable), where it is loaded: its post-claim look reads
 * with FUA whatever that says (recheck_read_coherent). */
static inline void mxfs_off_look_report(const char *tool, const char *device)
{
    char fd_decl[8] = "-", coh[8] = "-";
    FILE *f;

    if ((f = fopen("/sys/module/mxfs/parameters/fua_disable", "r"))) {
        if (fscanf(f, "%7s", fd_decl) != 1)
            strcpy(fd_decl, "?");
        fclose(f);
    }
    if ((f = fopen("/sys/module/mxfs/parameters/recheck_read_coherent", "r"))) {
        if (fscanf(f, "%7s", coh) != 1)
            strcpy(coh, "?");
        fclose(f);
    }
    printf("%s: %s: the looks read with %s; this host's module fua_disable=%s "
           "recheck_read_coherent=%s%s\n", tool, device,
           !mxfs_off_is_blkdev || mxfs_off_sg == 0 ? "direct reads (no SG_IO)" :
           mxfs_off_fua_read ? "READ(16) FUA" :
           "READ(16) WITHOUT FUA (the target refused the bit)",
           fd_decl, coh, !strcmp(fd_decl, "-") ? " (module not loaded here)" : "");
    if (mxfs_off_is_blkdev && mxfs_off_sg != 0 && !mxfs_off_fua_read)
        printf("%s: %s: without FUA the exclusion rests on this target serving no read "
               "from a cache that missed another initiator's write: prove it with "
               "tools/fua_verify write/readplain from two nodes (docs/iscsi_setup.md)\n",
               tool, device);
    fflush(stdout);
}

/*
 * len bytes at off (both multiples of lbs) as WRITE(16) passthrough: 0 written,
 * -2 the device does not answer SG_IO (the caller writes the ordinary way), -1
 * failed with the outcome unknown.  WHY (D-OFFLINE-TOOL-WRITE-ON-MULTIPATH-
 * OVERTAKEN-BY-A-LATE-REQUEUED-WRITE): an ordinary write through dm-multipath
 * that meets a path failure is requeued onto another path while the original
 * may still be queued at the target on the dead one, and both are accepted under
 * this host's initiator alike; the original executing after a newer write of
 * the same block reverts it.  dm-multipath sends an SG_IO down one path and
 * never clones or requeues it, and sg_io allows the midlayer no retry of a
 * command that was sent (scmd->allowed 0); the only requeues left are of
 * commands the transport never sent (DID_IMM_RETRY, DID_REQUEUE, BUSY).  So a
 * passthrough write executes at most once (iSCSI; unverified for FC), and a
 * failure is an unknown outcome that stops the run.  What a stopped run may still
 * have queued at the target is not aborted by anything here: that is its own
 * record (D-RESIZE-STOPPED-RUN-QUEUED-WRITE-NOT-ABORTED).  FUA as the CAW path
 * does (without the bit, then a cache flush, on a target that refuses it).
 */
static bool mxfs_off_fua_write = true;
/* a caller that keeps what it wrote (resize_mxfs's read-back before 'done') is told
 * of every passthrough write and COMPARE AND WRITE that succeeded */
static void (*mxfs_off_write_note)(uint64_t off, const void *buf, uint64_t len);
static void (*mxfs_off_caw_note)(uint64_t off, const void *buf, uint64_t len);

static inline int mxfs_off_plat_write(int fd, uint64_t off, const void *buf, uint32_t len,
                                      uint32_t lbs)
{
    unsigned char cdb[16];
    uint8_t *data;
    int rc;

    if (!mxfs_off_is_blkdev || mxfs_off_sg != 1 || !lbs || off % lbs || len % lbs)
        return -2;
    if (posix_memalign((void **)&data, 4096, len) != 0)
        return -1;
    memcpy(data, buf, len);
    for (;;) {
        mxfs_off_sg_lba_cdb(cdb, 0x8A, off / lbs, len / lbs, mxfs_off_fua_write);
        rc = mxfs_off_sg_cmd(fd, cdb, 16, data, len, SG_DXFER_TO_DEV);
        if (rc == -2 && mxfs_off_fua_write) {
            mxfs_off_fua_write = false;
            continue;
        }
        break;
    }
    free(data);
    if (rc == 0 && !mxfs_off_fua_write) {
        unsigned char sync[10] = { 0x35 };                  /* SYNCHRONIZE CACHE(10) */

        if (mxfs_off_sg_cmd(fd, sync, 10, NULL, 0, SG_DXFER_NONE) != 0)
            rc = -1;
    }
    /* around this host's page cache: a later buffered read must not see the old */
    (void)ioctl(fd, BLKFLSBUF, 0);
    if (rc == 0 && mxfs_off_write_note)
        mxfs_off_write_note(off, buf, len);
    return rc == 0 ? 0 : rc == -4 ? -4 : -1;
}

/* one logical block at off: compare with cmp, write wr.  0 written, 1 the block
 * was not cmp (nothing written), -2 the device does not answer SG_IO (not SCSI),
 * -3 a SCSI device with no COMPARE AND WRITE, -1 failed with the outcome unknown */
static inline int mxfs_off_plat_caw(int fd, uint64_t off, const void *cmp,
                                    const void *wr, uint32_t lbs)
{
    unsigned char cdb[16];
    uint8_t *data;
    int rc;

    if (!mxfs_off_is_blkdev || mxfs_off_sg == 0)
        return -2;
    if (posix_memalign((void **)&data, 4096, 2 * (size_t)lbs) != 0)
        return -1;
    memcpy(data, cmp, lbs);
    memcpy(data + lbs, wr, lbs);
    for (;;) {
        mxfs_off_sg_lba_cdb(cdb, 0x89, off / lbs, 0, mxfs_off_fua_caw);
        cdb[13] = 1;                                        /* one block */
        rc = mxfs_off_sg_cmd(fd, cdb, 16, data, 2 * lbs, SG_DXFER_TO_DEV);
        if (rc == -2 && mxfs_off_fua_caw) {
            /* a target that refuses the FUA bit on it (the kernel's own CAW
             * falls back the same way): without the bit, then a cache flush */
            mxfs_off_fua_caw = false;
            continue;
        }
        break;
    }
    free(data);
    if (rc == 0 && !mxfs_off_fua_caw) {
        unsigned char sync[10] = { 0x35 };                  /* SYNCHRONIZE CACHE(10) */

        if (mxfs_off_sg_cmd(fd, sync, 10, NULL, 0, SG_DXFER_NONE) != 0)
            rc = -1;
    }
    /* the passthrough write went around this host's page cache: a caller that
     * reads through it must not read back the image from before */
    if (rc == 0 || rc == -1)
        (void)ioctl(fd, BLKFLSBUF, 0);
    if (rc == 0 && mxfs_off_caw_note)
        mxfs_off_caw_note(off, wr, lbs);
    return rc == -2 ? -3 : rc;
}

/* does a SCSI disk sit under this sysfs block directory (itself, a partition's
 * parent, or a device-mapper map's slaves)? */
static inline bool mxfs_off_sysfs_scsi_backed(const char *blkdir, int depth)
{
    char p[1024];
    struct stat st;
    DIR *d;
    struct dirent *e;
    bool found = false;

    if (depth > 6)
        return false;
    snprintf(p, sizeof(p), "%s/device/scsi_disk", blkdir);
    if (stat(p, &st) == 0)
        return true;
    snprintf(p, sizeof(p), "%s/partition", blkdir);
    if (stat(p, &st) == 0) {
        snprintf(p, sizeof(p), "%s/..", blkdir);
        return mxfs_off_sysfs_scsi_backed(p, depth + 1);
    }
    snprintf(p, sizeof(p), "%s/slaves", blkdir);
    d = opendir(p);
    while (d && !found && (e = readdir(d)) != NULL) {
        char q[1024];

        if (e->d_name[0] == '.')
            continue;
        snprintf(q, sizeof(q), "%s/slaves/%s", blkdir, e->d_name);
        found = mxfs_off_sysfs_scsi_backed(q, depth + 1);
    }
    if (d)
        closedir(d);
    return found;
}

/*
 * Before any SG_IO command is trusted: a passthrough CDB addresses the WHOLE
 * LUN, so on a partition, or a device-mapper map that does not start at the
 * LUN's first block, every LBA computed from the device opened would land
 * elsewhere.  LBA 0 through SG_IO must be what the direct read gives.  A device
 * that refuses SG_IO although a SCSI disk sits under it must not be written as
 * if it were not SCSI (its COMPARE AND WRITE keeps two writers apart), and a
 * device that is neither SCSI nor a DRBD replica has no primitive here that
 * keeps a writer on another node out (a loop device included -- it could be an
 * image on shared storage -- but for a test harness's own, MXFS_OFF_TEST_LOOP or
 * RESIZE_MXFS_TEST_LOOP).  mxfs_off_lbs must be set.  0 to go on, -1 refused
 * (the reason printed, prefixed with tool).
 */
static inline int mxfs_off_sg_probe(int fd, const char *tool, const char *device)
{
    uint8_t *a = NULL, *b = NULL;
    int rc = 0;

    if (!mxfs_off_is_blkdev)
        return 0;
    if (mxfs_off_drbd_minor(fd) >= 0) {
        mxfs_off_sg = 0;
        return 0;
    }
    if (posix_memalign((void **)&a, 4096, mxfs_off_lbs) != 0 ||
        posix_memalign((void **)&b, 4096, mxfs_off_lbs) != 0 ||
        mxfs_off_read_direct(fd, 0, a, mxfs_off_lbs) < 0 ||
        mxfs_off_plat_read(fd, 0, b, mxfs_off_lbs, mxfs_off_lbs) < 0) {
        fprintf(stderr, "%s: %s: the device's first block could not be read\n",
                tool, device);
        rc = -1;
    } else if (mxfs_off_sg == 1 && memcmp(a, b, mxfs_off_lbs) != 0) {
        fprintf(stderr, "%s: %s: SCSI passthrough addresses a different block 0 than "
                "this device (a partition, or a device-mapper map that does not start "
                "at the LUN's first block): run it on the whole LUN; nothing has "
                "been written\n", tool, device);
        rc = -3;
    } else if (mxfs_off_sg == 0) {
        struct stat st;
        char dir[64];

        if (fstat(fd, &st) == 0) {
            snprintf(dir, sizeof(dir), "/sys/dev/block/%u:%u", major(st.st_rdev),
                     minor(st.st_rdev));
            if (mxfs_off_sysfs_scsi_backed(dir, 0)) {
                fprintf(stderr, "%s: %s: a SCSI disk sits under this device but it "
                        "refuses SCSI passthrough (a partition or map, or no "
                        "CAP_SYS_RAWIO), so an offline writer on another node could "
                        "not be excluded: run it as root on the whole LUN; nothing "
                        "has been written\n", tool, device);
                rc = -3;
            } else if (major(st.st_rdev) != 7 ||
                       (!getenv("MXFS_OFF_TEST_LOOP") &&
                        !getenv("RESIZE_MXFS_TEST_LOOP"))) {
                fprintf(stderr, "%s: %s: this device answers no SCSI passthrough "
                        "and is not a DRBD replica, so an offline writer on another "
                        "node could not be excluded; refused, nothing has been "
                        "written\n", tool, device);
                rc = -3;
            }
        }
    }
    free(a);
    free(b);
    return rc;
}

/*
 * Writers the heartbeat table cannot show, at the device.  0 none, else the
 * reason in why (refuse):
 *  SCSI: a registered PR key.  A mount registers its key inside its DLM init,
 *    before its slot claim, and a departure that kept its key still lets that
 *    initiator write.  A target with no PR support answers ILLEGAL REQUEST: the
 *    module refuses to mount there, so nothing registered can exist.
 *  DRBD: the replication link up on protocol C, this replica Primary and the
 *    peer Secondary (a Primary peer can mount and write; a link that is down
 *    lets a Primary peer write its own replica: split brain).
 */
/* (1 = a writer is there -- a node mounting or mounted, or a Primary peer: the
 * contention a writer on another node meets; 2 = it cannot be told -- an error;
 * 3 = this device's state cannot exclude a writer -- a DRBD link that is down) */
static inline int mxfs_off_device_writers(int fd, char *why, size_t whylen)
{
    int minor_nr = mxfs_off_is_blkdev ? mxfs_off_drbd_minor(fd) : -1;

    why[0] = 0;
    if (minor_nr >= 0) {
        FILE *f = fopen("/proc/drbd", "re");
        char line[512], cs[64] = "", ro[128] = "", ds[64] = "", proto[8] = "";
        int found = 0;

        while (f && fgets(line, sizeof(line), f)) {
            int m;

            if (sscanf(line, " %d: cs:%63s ro:%127s ds:%63s %7s", &m, cs, ro, ds,
                       proto) >= 4 && m == minor_nr) {
                found = 1;
                break;
            }
        }
        if (f)
            fclose(f);
        if (!found) {
            snprintf(why, whylen, "drbd%d: /proc/drbd describes no such minor, so "
                     "the peer's role cannot be read", minor_nr);
            return 2;
        }
        /* this run's own fence (THE DRBD RUN FENCE): the link down by this run, the
         * peer Outdated -- no peer write can reach this replica, and the peer is not
         * promoted without --force.  Any other down link is what it always was. */
        if (mxfs_off_drbd_fenced) {
            if (mxfs_off_drbd_fence_ours(minor_nr))
                return 0;
            snprintf(why, whylen, "drbd%d cs:%s ro:%s ds:%s nr:%ld (%ld at the fence): this "
                     "run's DRBD fence was undone (the link is no longer StandAlone with "
                     "the peer's disk Outdated, or data from the peer reached this "
                     "replica)", minor_nr, cs, ro, ds, mxfs_off_drbd_counter(minor_nr, "nr:"),
                     mxfs_off_drbd_nr0);
            return 1;
        }
        if (strcmp(cs, "Connected") != 0 || strcmp(proto, "C") != 0 ||
            strncmp(ro, "Primary/", 8) != 0) {
            /* a link that is down (or not synchronous, or this replica not
             * Primary): a peer could be Primary on its own replica, which this
             * node cannot see -- this device's state cannot exclude a writer */
            const char *pdk = strchr(ds, '/');

            /* StandAlone with the peer Outdated and no run's fence here: a disconnect an
             * offline run gave up on that completed after it refused (DRBD run fence
             * re-review F6), or mxfs-drbd@'s exclusion of the peer -- say which command
             * puts it back */
            snprintf(why, whylen, "drbd%d cs:%s ro:%s ds:%s protocol %s: the replication "
                     "link is not Connected on protocol C with this replica Primary, "
                     "so a writer on the peer cannot be ruled out%s", minor_nr, cs, ro, ds,
                     proto[0] ? proto : "?",
                     !strcmp(cs, "StandAlone") && pdk && !strcmp(pdk + 1, "Outdated") ?
                     " (the link is down with the peer's disk Outdated.  If "
                     "/var/lib/mxfs/drbd-runfence.<resource> exists, a stopped offline run's "
                     "fence stands: run that run's takeover (-r), which lifts it, and never "
                     "connect by hand.  Otherwise, when no MeshXFS offline run is running and "
                     "mxfs-drbd@ holds no exclusion of the peer, run 'drbdadm connect' for this "
                     "device's resource on this host)" :
                     !strcmp(cs, "StandAlone") ? " (run 'drbdadm connect' for this device's "
                     "resource on this host once the peer may connect)" : "");
            return 3;
        }
        if (strcmp(ro, "Primary/Secondary") != 0) {
            snprintf(why, whylen, "drbd%d cs:%s ro:%s: the peer is Primary and can "
                     "write (drbdadm secondary on the peer)", minor_nr, cs, ro);
            return 1;
        }
        /* both disks attached and in sync.  The run's fence outdates the peer's disk,
         * and only a disk that is there records it: a Diskless peer keeps the flags it
         * left with, attaches Consistent later and can then be promoted on a replica
         * older than the run, though this replica's fence reads Outdated (review F9) */
        if (strcmp(ds, "UpToDate/UpToDate") != 0) {
            snprintf(why, whylen, "drbd%d cs:%s ro:%s ds:%s: both disks must be attached "
                     "and UpToDate (a peer that is Diskless or not in sync records nothing "
                     "of the outdate the run's fence makes)", minor_nr, cs, ro, ds);
            return 3;
        }
        return 0;
    }
    if (mxfs_off_is_blkdev && mxfs_off_sg == 1) {
        uint64_t keys[MXFS_OFF_PR_MAX_KEYS];
        int unsupported = 0;
        int n = mxfs_off_pr_read_keys(fd, keys, MXFS_OFF_PR_MAX_KEYS, &unsupported);

        if (n < 0 && unsupported)
            return 0;
        if (n < 0) {
            snprintf(why, whylen, "PERSISTENT RESERVE IN (READ KEYS) failed, so a "
                     "registered writer cannot be ruled out");
            return 2;
        }
        n = mxfs_off_foreign_keys(keys, n);     /* not this run's own */
        if (n > 0) {
            size_t l;
            bool runk = false;

            snprintf(why, whylen, "%d registered PR key(s) on the LUN (a node "
                     "mounting, mounted, or departed with its key kept):", n);
            for (int i = 0; i < n && i < 8; i++) {
                l = strlen(why);
                snprintf(why + l, whylen - l, " 0x%016llx", (unsigned long long)keys[i]);
                runk |= mxfs_off_run_key(keys[i]);
            }
            if (runk) {
                l = strlen(why);
                snprintf(why + l, whylen - l, " -- a key reading MXOR is an offline "
                         "run's (chk_mxfs, mxfs_admin, resize_mxfs): one runs on some "
                         "node, or one stopped; its mark names it");
            }
            return 1;
        }
    }
    return 0;
}

/* ─── the mark's owner, and the claim itself ─── */

/* XFS's on-disk superblock ends near 0x130; the owner record sits at the end
 * of the 512-byte sector, inside the image the mark's COMPARE AND WRITE writes,
 * and every sector rebuild that clears the mark zeroes it.  A mark with no
 * owner record is a resize_mxfs run's (it writes none). */
#define MXFS_OFF_SB_INPROGRESS  126
#define MXFS_OFF_SB_CRC_OFF     224
#define MXFS_OFF_OWNER_OFF      384
#define MXFS_OFF_OWNER_MAGIC    "MXOFFRUN"
enum { MXFS_OFF_TOOL_RESIZE = 1, MXFS_OFF_TOOL_CHK = 2, MXFS_OFF_TOOL_ADMIN = 3,
       MXFS_OFF_TOOL_MKFS = 4 };
/* the tool code in the owner record's tool word; the bits above it are the tool's
 * own flags (resize_mxfs RSZ_OWNER_LOOKED: its run passed its second look) */
#define MXFS_OFF_TOOL_MASK      0xffu

struct mxfs_off_owner {
    char     magic[8];
    uint32_t tool;          /* MXFS_OFF_TOOL_* */
    uint32_t pid;
    uint64_t when;          /* seconds since the epoch, the owner's clock */
    char     host[40];      /* its hostname, for the operator and for -D (cut at 40:
                             * host_uuid below is what tells one host from another) */
    uint8_t  host_uuid[16]; /* the owner host's identity (THE HOST IDENTITY A MARK
                             * CARRIES, below): /etc/machine-id with the machine's
                             * hardware UUID folded in when that can be read, the
                             * machine-id alone when it cannot.  Two hosts with one
                             * hostname (clones, containers) differ here, and so do
                             * two machines sharing a machine-id whose hardware UUIDs
                             * differ; all zero when it could not be read */
    uint64_t pidns;         /* the inode of the owner's PID namespace: a pid is
                             * only checkable from the namespace it was taken in */
    uint64_t token;         /* the invocation's own identity, so a resume can
                             * tell the mark its journal names from another's */
    uint8_t  boot[16];      /* the owner host's boot id: with host and pid, what
                             * proves the owner dead on this host (a pid alone
                             * is reused across boots) */
} __attribute__((packed));
/* 384..495: the run generation's own record starts at 496 */
_Static_assert(sizeof(struct mxfs_off_owner) == 112, "owner record is 112 bytes");
/* the module reads this record to name a refused mount's owner (include/mxfs/mxfs_offrun.h):
 * its offsets and codes must stay these, in little-endian order */
_Static_assert(MXFS_OFF_OWNER_OFF == MXFS_OFFRUN_OWNER_OFF &&
               offsetof(struct mxfs_off_owner, tool) == MXFS_OFFRUN_TOOL_OFF &&
               offsetof(struct mxfs_off_owner, pid) == MXFS_OFFRUN_PID_OFF &&
               offsetof(struct mxfs_off_owner, host) == MXFS_OFFRUN_HOST_OFF &&
               sizeof(((struct mxfs_off_owner *)0)->host) == MXFS_OFFRUN_HOST_LEN &&
               (int)MXFS_OFF_TOOL_RESIZE == (int)MXFS_OFFRUN_TOOL_RESIZE &&
               (int)MXFS_OFF_TOOL_CHK == (int)MXFS_OFFRUN_TOOL_CHK &&
               (int)MXFS_OFF_TOOL_ADMIN == (int)MXFS_OFFRUN_TOOL_ADMIN &&
               (int)MXFS_OFF_TOOL_MKFS == (int)MXFS_OFFRUN_TOOL_MKFS,
               "include/mxfs/mxfs_offrun.h disagrees with struct mxfs_off_owner");
_Static_assert(__BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__,
               "the owner record is written in host order and read as little-endian");

/* this host's boot id (/proc/sys/kernel/random/boot_id, its 32 hex digits) */
static inline void mxfs_off_boot_id(uint8_t out[16])
{
    char s[64] = "";
    FILE *f = fopen("/proc/sys/kernel/random/boot_id", "re");
    int n = 0;

    memset(out, 0, 16);
    if (f) {
        if (!fgets(s, sizeof(s), f))
            s[0] = 0;
        fclose(f);
    }
    for (const char *p = s; *p && n < 32; p++) {
        int v = (*p >= '0' && *p <= '9') ? *p - '0' :
                (*p >= 'a' && *p <= 'f') ? *p - 'a' + 10 : -1;

        if (v < 0)
            continue;
        out[n / 2] |= (uint8_t)(n % 2 ? v : v << 4);
        n++;
    }
}

/* the 32 lower-case hex digits of s as 16 bytes, anything else skipped (dashes, the
 * newline); false, out all zero, when s holds fewer */
static inline bool mxfs_off_hex16(const char *s, uint8_t out[16])
{
    int n = 0;

    memset(out, 0, 16);
    for (const char *p = s; *p && n < 32; p++) {
        int v = (*p >= '0' && *p <= '9') ? *p - '0' :
                (*p >= 'a' && *p <= 'f') ? *p - 'a' + 10 : -1;

        if (v < 0)
            continue;
        out[n / 2] |= (uint8_t)(n % 2 ? v : v << 4);
        n++;
    }
    if (n < 32)
        memset(out, 0, 16);
    return n == 32;
}

/* this host's machine-id, the module's host_uuid source (dlm/hostid.h):
 * /etc/machine-id's 32 hex digits; all zero when it cannot be read */
static inline void mxfs_off_machine_id(uint8_t out[16])
{
    char s[64] = "";
    FILE *f = fopen("/etc/machine-id", "re");

    if (f) {
        if (!fgets(s, sizeof(s), f))
            s[0] = 0;
        fclose(f);
    }
    (void)mxfs_off_hex16(s, out);
}

/* this machine's hardware UUID, lower case, into out[37]; false when it cannot
 * be read or is a placeholder */
static inline bool mxfs_off_machine_uuid(char out[37])
{
    char buf[64] = "";
    int n = 0, digits = 0, zeros = 0, fs = 0;
    FILE *f = fopen("/sys/class/dmi/id/product_uuid", "re");

    out[0] = '\0';
    if (!f)
        return false;
    if (!fgets(buf, sizeof(buf), f))
        buf[0] = '\0';
    fclose(f);
    for (int i = 0; buf[i] && buf[i] != '\n' && n < 36; i++) {
        char c = (char)tolower((unsigned char)buf[i]);

        if (!isxdigit((unsigned char)c) && c != '-')
            return false;
        if (c != '-') {
            digits++;
            zeros += c == '0';
            fs += c == 'f';
        }
        out[n++] = c;
    }
    out[n] = '\0';
    if (n != 36 || digits != 32 || zeros == 32 || fs == 32) {
        out[0] = '\0';
        return false;
    }
    return true;
}

/*
 * THE HOST IDENTITY A MARK CARRIES (D-OFFLINE-CLAIM-OWNER-PROOF-PASSES-FOR-A-MEMORY-
 * CLONE, the memory-state clone).  /etc/machine-id alone does not name a machine: a
 * clone that kept it is another machine with the same one, and a clone of a RUNNING
 * machine's memory shares the boot id and the init PID namespace's inode too.  Once
 * such a clone has itself marked, its boot record (THIS MACHINE'S BOOTS, below)
 * lists the shared boot beside the clone's own hardware UUID, so a mark the original
 * then writes read there as "this machine, this boot, listed", and its pid, free in
 * the clone's PID space, as the owner gone: a live run taken over.  So the identity
 * a run writes into its owner record, and the one a reader compares with, is
 *
 *     machine-id XOR scramble(hardware UUID)     the hardware UUID readable
 *     machine-id                                 not readable, or a placeholder
 *
 * where scramble is a fixed one-to-one map of the UUID's 16 bytes that takes zero
 * to zero and nothing else to zero (mxfs_off_hw_scramble).  What follows from that,
 * exactly and not by the odds of a hash:
 *   - two machines sharing a machine-id whose hardware UUIDs differ never carry the
 *     same identity, so each reads the other's mark as another machine's
 *     (MXFS_OFF_OWNER_ELSEWHERE: it cannot be shown stopped; -D is the way on),
 *     with or without a boot record;
 *   - the two forms of ONE machine-id never agree either (the scramble of a
 *     readable UUID is not zero): a mark written where the hardware UUID could be
 *     read is another machine's to a reader that cannot read it, and the reverse.
 *     A mixed pair refuses; it never takes over.
 * A plain XOR of the two would not do: systemd initialises a virtual machine's
 * machine-id FROM its hardware UUID, and the two would cancel to the all-zero
 * "unread" identity on every such machine.  The hardware UUID is the machine's,
 * not the disk's: a hypervisor's clone gets a new one (one that copies it leaves
 * two machines nothing here tells apart; the boot record still tells their boots
 * apart, and a memory-state clone with the same hardware UUID is the stated limit).
 * The reader is the boot record's (mxfs_off_machine_uuid): root-only, so a tool run
 * unprivileged on an image file carries the machine-id alone on both sides, as
 * before.  MXFS_OFF_HOST_HARDWARE=0 is the control: the machine-id alone, written
 * and compared.
 */
static inline bool mxfs_off_host_hw_on(void)
{
    const char *s = getenv("MXFS_OFF_HOST_HARDWARE");

    return !(s && !strcmp(s, "0"));
}

/* one-to-one on 64 bits (each step is: a shift-xor, a multiply by an odd number),
 * and zero stays zero */
static inline uint64_t mxfs_off_mix64(uint64_t x)
{
    x ^= x >> 30;
    x *= 0xbf58476d1ce4e5b9ULL;
    x ^= x >> 27;
    x *= 0x94d049bb133111ebULL;
    x ^= x >> 31;
    return x;
}

/* the hardware UUID's 16 bytes (its 32 hex digits in the order they are printed)
 * through a fixed one-to-one map of 128 bits: each of the four steps changes one
 * half by a one-to-one function of it and the other half, so two UUIDs never give
 * one result, and only the all-zero UUID gives zero.  Bytes in and out are taken
 * most significant first, whatever the machine's byte order. */
static inline void mxfs_off_hw_scramble(const uint8_t in[16], uint8_t out[16])
{
    uint64_t a = 0, b = 0;

    for (int i = 0; i < 8; i++) {
        a = (a << 8) | in[i];
        b = (b << 8) | in[8 + i];
    }
    a = mxfs_off_mix64(a);
    b = mxfs_off_mix64(b ^ a);
    a = mxfs_off_mix64(a ^ b);
    b = mxfs_off_mix64(b ^ a);
    for (int i = 0; i < 8; i++) {
        out[i] = (uint8_t)(a >> (56 - 8 * i));
        out[8 + i] = (uint8_t)(b >> (56 - 8 * i));
    }
}

/* this host's identity (THE HOST IDENTITY A MARK CARRIES); all zero when the
 * machine-id cannot be read (then no mark this host writes can be proven its own) */
static inline void mxfs_off_host_uuid(uint8_t out[16])
{
    static const uint8_t zero[16];
    uint8_t hw[16], sc[16];
    char uuid[37];

    mxfs_off_machine_id(out);
    if (!memcmp(out, zero, 16) || !mxfs_off_host_hw_on() ||
        !mxfs_off_machine_uuid(uuid) || !mxfs_off_hex16(uuid, hw))
        return;
    mxfs_off_hw_scramble(hw, sc);
    for (int i = 0; i < 16; i++)
        out[i] ^= sc[i];
}

/* is this owner record this host's?  Its host identity (never the hostname alone:
 * clones and containers share one), computed here the way its writer computed it,
 * both sides readable.  One comparison, of the one form this reader can compute: a
 * record in the other form (its writer could read the hardware UUID and this
 * reader cannot, or the reverse) is NOT matched against the machine-id it was made
 * from -- that match is the memory-state clone's takeover -- and reads as another
 * machine's. */
static inline bool mxfs_off_owner_this_host(const struct mxfs_off_owner *o)
{
    static const uint8_t zero[16];
    uint8_t hu[16];

    mxfs_off_host_uuid(hu);
    return memcmp(hu, zero, 16) != 0 && memcmp(o->host_uuid, hu, 16) == 0;
}

/* the inode of this process's PID namespace (0 when it cannot be read) */
static inline uint64_t mxfs_off_pidns(void)
{
    struct stat st;

    return stat("/proc/self/ns/pid", &st) == 0 ? (uint64_t)st.st_ino : 0;
}

/* the operator's statement that this host is down for good (chk_mxfs -D <host>):
 * a takeover of a mark that host's run left needs no proof from here */
static const char *mxfs_off_owner_down;

/*
 * THIS MACHINE'S BOOTS (D-OFFLINE-CLAIM-OWNER-PROOF-PASSES-FOR-A-MEMORY-CLONE; the
 * rule was resize_mxfs's own, and is every offline tool's now).  A run records the
 * boot it runs in before it marks (mxfs_off_boot_record), each line "<boot id>
 * <this machine's hardware UUID>".  A mark's run then counts as one of THIS
 * machine's -- an earlier boot of it, or this boot with its pid gone -- only when
 * the mark's boot is listed here beside the hardware UUID this machine reads now
 * (/sys/class/dmi/id/product_uuid).  /etc/machine-id alone cannot tell two machines
 * apart that share it (a clone whose identity was never regenerated: its live run
 * carries another boot id, which read as "an earlier boot of this host"), and a
 * file alone cannot either: two such machines may share it (a network-mounted
 * /var/lib, or MXFS_OFF_BOOT_RECORD on a shared path), or one may carry a copy of
 * the other's taken while that boot ran (a disk cloned live, or a memory-state clone
 * that also shares the boot id).  The hardware UUID is the machine's own, not the
 * disk's: a clone made by the hypervisor gets a new one.  A machine whose UUID
 * cannot be read, or reads as a placeholder (all zeros, all f), never lists a boot:
 * a takeover there needs the operator's statement (-D; mkfs_mxfs -R).  A boot is
 * never recorded by the run that judges a mark, only by a run about to write its
 * own: a clone that listed the shared boot before it judged would vouch for the
 * original's run.  The host identity folds the hardware UUID in too (THE HOST
 * IDENTITY A MARK CARRIES, above), which tells two machines with different UUIDs
 * apart before any boot is looked up; this record is what still stands between two
 * machines whose host identity is one -- the same hardware UUID, or none readable
 * on either -- running different boots.  MXFS_OFF_BOOT_RECORD names another file
 * (test harnesses; RESIZE_MXFS_BOOT_RECORD, its earlier name, is still read).
 */
#define MXFS_OFF_BOOT_RECORD_DEFAULT "/var/lib/mxfs/resize_boots"

static inline const char *mxfs_off_boot_record_path(void)
{
    const char *p = getenv("MXFS_OFF_BOOT_RECORD");

    if (!p)
        p = getenv("RESIZE_MXFS_BOOT_RECORD");
    return p ? p : MXFS_OFF_BOOT_RECORD_DEFAULT;
}

static inline void mxfs_off_boot_hex(const uint8_t b[16], char out[33])
{
    for (int i = 0; i < 16; i++)
        snprintf(out + 2 * i, 3, "%02x", b[i]);
}

/* (this machine's hardware UUID: mxfs_off_machine_uuid, above, beside the host
 * identity that folds it in) */

/* is this boot id listed in this machine's record beside this machine's
 * hardware UUID? */
static inline bool mxfs_off_boot_known(const uint8_t b[16])
{
    char want[33], uuid[37], line[128];
    bool found = false;
    FILE *f;

    if (!mxfs_off_machine_uuid(uuid))
        return false;
    f = fopen(mxfs_off_boot_record_path(), "re");
    if (!f)
        return false;
    mxfs_off_boot_hex(b, want);
    while (!found && fgets(line, sizeof(line), f))
        found = strncmp(line, want, 32) == 0 && line[32] == ' ' &&
                strncmp(line + 33, uuid, 36) == 0 &&
                (line[69] == '\n' || line[69] == '\0');
    fclose(f);
    return found;
}

/* this boot into the record, once, durably, by a run about to mark.  A failure is
 * printed: the run goes on, and a later takeover of it (`finish`) then needs the
 * operator's statement (`flag`) */
static inline void mxfs_off_boot_record(const char *tool, const char *device,
                                        const char *finish, const char *flag)
{
    static const uint8_t zero[16];
    uint8_t b[16];
    char hex[33], uuid[37], line[80];
    const char *path = mxfs_off_boot_record_path();
    int rfd;

    mxfs_off_boot_id(b);
    if (!memcmp(b, zero, 16) || !mxfs_off_machine_uuid(uuid)) {
        fprintf(stderr, "%s: %s: warning: this machine's %s could not be read: should "
                "this run stop, %s of it will need %s\n", tool, device,
                memcmp(b, zero, 16) ? "hardware UUID (/sys/class/dmi/id/product_uuid)" :
                "boot id", finish, flag);
        return;
    }
    if (mxfs_off_boot_known(b))
        return;
    mxfs_off_boot_hex(b, hex);
    snprintf(line, sizeof(line), "%s %s\n", hex, uuid);
    if (!getenv("MXFS_OFF_BOOT_RECORD") && !getenv("RESIZE_MXFS_BOOT_RECORD"))
        (void)mkdir("/var/lib/mxfs", 0755);
    rfd = open(path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0644);
    if (rfd < 0 || write(rfd, line, strlen(line)) != (ssize_t)strlen(line) ||
        fsync(rfd) != 0)
        fprintf(stderr, "%s: %s: warning: this boot could not be recorded in %s (%s): "
                "should this run stop, %s of it will need %s\n", tool, device, path,
                strerror(errno), finish, flag);
    if (rfd >= 0)
        close(rfd);
}

/* Do chk_mxfs, mxfs_admin and mkfs_mxfs marks need their boot listed (THIS
 * MACHINE'S BOOTS)?  On a block device, yes: a LUN is what two machines sharing an
 * identity both reach.  A regular-file image is not shared between machines (the
 * flock this run holds on it is what shows no run of this host alive, and a clone
 * carries its own copy of the file), and an unprivileged user repairing one cannot
 * read the hardware UUID at all, so there the machine identity and boot id decide
 * as before.  MXFS_OFF_BOOT_PROOF=0 is the control: no boot record written or
 * asked for, any other boot under this machine identity reads as an earlier boot of
 * this host.  resize_mxfs always asks (its rule before this one was shared). */
static inline bool mxfs_off_boot_proof(void)
{
    const char *s = getenv("MXFS_OFF_BOOT_PROOF");

    return mxfs_off_is_blkdev && !(s && !strcmp(s, "0"));
}

/*
 * THE OWNER'S START TIME (D-CHK-TAKEOVER-D-ACCEPTED-FOR-THIS-HOST-AND-PID-REUSE-
 * BLOCKS, M5).  A pid alone does not name a process: once the owner has died its
 * pid may be given to a long-lived daemon, and "its pid answers" then refuses every
 * takeover until that daemon ends.  So a run writes its own start time (/proc/
 * self/stat field 22: clock ticks since boot, which no wall-clock step moves) into
 * its owner record, and a pid that answers counts as the owner only while it still
 * carries that start time.
 *
 * Where it is stored: the owner record has no spare byte, so it rides in the
 * record's host[] field, in the 8 bytes at host[32..39], and only when the
 * hostname ends (its NUL) inside host[0..31].  Every reader of host[] reads it as a
 * string (%.40s, strncmp), which stops at that NUL, and every writer zero-fills
 * past it, so no binary that does not know of the start time sees a different
 * record, and a record without one (zero there, or a hostname of 32 characters and
 * more) is judged by its pid alone, as before.  The run's PR key is not computed
 * from host[] (mxfs_off_owner_key).  MXFS_OFF_PID_START=0 is the control: none
 * written, none compared.
 */
static inline bool mxfs_off_pid_start_on(void)
{
    const char *s = getenv("MXFS_OFF_PID_START");

    return !(s && !strcmp(s, "0"));
}

/* a process's start time in clock ticks since boot; 0 when it cannot be read.
 * /proc/<pid>/stat only: it is answered without the process's mmap_lock, so a
 * wedged process cannot hang the reader */
static inline uint64_t mxfs_off_pid_start(uint32_t pid)
{
    char path[64], buf[2048], *p;
    unsigned long long st = 0;
    ssize_t n;
    int fd, field;

    snprintf(path, sizeof(path), "/proc/%u/stat", pid);
    fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0)
        return 0;
    n = read(fd, buf, sizeof(buf) - 1);
    close(fd);
    if (n <= 0)
        return 0;
    buf[n] = '\0';
    /* the command name (field 2) may hold spaces and parentheses: the fields are
     * counted from its last ')' */
    p = strrchr(buf, ')');
    if (!p)
        return 0;
    for (field = 2, p++; *p && field < 22; ) {
        while (*p == ' ')
            p++;
        if (++field == 22)
            break;
        while (*p && *p != ' ')
            p++;
    }
    if (field != 22 || sscanf(p, "%llu", &st) != 1)
        return 0;
    return (uint64_t)st;
}

/* does /proc show THIS PID namespace -- is the process /proc/self names the pid
 * getpid() returns?  A process in a PID namespace of its own under a /proc mounted
 * for another (a container started without its own /proc) reads other processes
 * at its pid numbers: no start time read there is the start time of the pid it was
 * asked for, so none is written and none compared. */
static inline bool mxfs_off_proc_is_ours(void)
{
    char buf[64];
    ssize_t n;
    int fd = open("/proc/self/stat", O_RDONLY | O_CLOEXEC);

    if (fd < 0)
        return false;
    n = read(fd, buf, sizeof(buf) - 1);
    close(fd);
    if (n <= 0)
        return false;
    buf[n] = '\0';
    return strtoul(buf, NULL, 10) == (unsigned long)getpid();
}

/* is that process in this process's time namespace?  Its start time is reported
 * shifted by the reader's namespace offset, so only then do two readings of one
 * process agree.  A kernel without time namespaces has one clock. */
static inline bool mxfs_off_same_timens(uint32_t pid)
{
    struct stat a, b;
    char path[64];

    if (stat("/proc/self/ns/time", &a) != 0)
        return errno == ENOENT;
    snprintf(path, sizeof(path), "/proc/%u/ns/time", pid);
    return stat(path, &b) == 0 && a.st_dev == b.st_dev && a.st_ino == b.st_ino;
}

/* this run's start time into its owner record (after its hostname is in) */
static inline void mxfs_off_owner_start_put(struct mxfs_off_owner *o)
{
    uint64_t st;

    if (!mxfs_off_pid_start_on() || !memchr(o->host, 0, 32) || !mxfs_off_proc_is_ours())
        return;
    st = mxfs_off_pid_start((uint32_t)getpid());
    memcpy(o->host + 32, &st, sizeof(st));
}

/* the start time an owner record carries; 0 none */
static inline uint64_t mxfs_off_owner_start(const struct mxfs_off_owner *o)
{
    uint64_t st = 0;

    if (memchr(o->host, 0, 32))
        memcpy(&st, o->host + 32, sizeof(st));
    return st;
}

/* the owner's pid answers: is it another process now (the owner gone, its pid
 * given out again)?  Only on a proof: a start time in the record, a /proc that
 * shows this PID namespace, the process's start time read in the same time
 * namespace, and the two different.  Anything unread is the owner still running. */
static inline bool mxfs_off_pid_reused(const struct mxfs_off_owner *o)
{
    uint64_t rec = mxfs_off_owner_start(o), now;

    if (!mxfs_off_pid_start_on() || !rec || !mxfs_off_proc_is_ours() ||
        !mxfs_off_same_timens(o->pid))
        return false;
    now = mxfs_off_pid_start(o->pid);
    return now != 0 && now != rec;
}

/*
 * What this host can show of a mark's owner.  listed: the mark's boot must be in
 * this machine's boot record beside its hardware UUID (THIS MACHINE'S BOOTS) to
 * count as a boot of this machine.
 */
enum {
    MXFS_OFF_OWNER_OVER_BOOT     = 1,   /* an earlier boot of this machine: over */
    MXFS_OFF_OWNER_OVER_PID      = 2,   /* this boot, its process gone: over */
    MXFS_OFF_OWNER_ELSEWHERE     = 0,   /* another machine, or an identity unread */
    MXFS_OFF_OWNER_BOOT_UNLISTED = -1,  /* this identity, a boot the record lacks */
    MXFS_OFF_OWNER_HERE_UNLISTED = -2,  /* this identity and boot id, not listed */
    MXFS_OFF_OWNER_OTHER_PIDNS   = -3,  /* this boot, another PID namespace */
    MXFS_OFF_OWNER_RUNNING       = -4,  /* this boot and namespace, its pid answers */
    MXFS_OFF_OWNER_PID_UNREAD    = -5,  /* this boot and namespace, its pid untestable */
};

static inline int mxfs_off_owner_state(const struct mxfs_off_owner *o, bool listed)
{
    uint8_t boot[16];
    static const uint8_t zero[16];
    uint64_t ns = mxfs_off_pidns();

    mxfs_off_boot_id(boot);
    /* a boot id that could not be read (all zeros, either side) proves nothing */
    if (!memcmp(boot, zero, 16) || !memcmp(o->boot, zero, 16))
        return MXFS_OFF_OWNER_ELSEWHERE;
    /* this host by its host identity (THE HOST IDENTITY A MARK CARRIES), not its
     * hostname (clones share one) and not its machine-id alone (clones that kept it
     * share that too): a machine whose hardware UUID differs is another machine,
     * and so is a record in the form this reader cannot compute */
    if (!mxfs_off_owner_this_host(o))
        return MXFS_OFF_OWNER_ELSEWHERE;
    /* this host, an earlier boot: every process of that boot ended with it (code
     * re-review of the claim, N1: a host that panicked mid-repair could not finish
     * its own run after it rebooted) -- but another boot of THIS machine only if
     * this machine's own record lists it: a clone sharing the identity runs its
     * own boots, which only its own copy of the record holds (third review, M1) */
    if (memcmp(o->boot, boot, 16) != 0)
        return !listed || mxfs_off_boot_known(o->boot) ? MXFS_OFF_OWNER_OVER_BOOT :
               MXFS_OFF_OWNER_BOOT_UNLISTED;
    /* this boot too only when listed beside this machine's hardware UUID: a
     * memory-state clone shares the boot id, and the host identity as well where
     * its hardware UUID is the same or neither machine can read one, and its PID
     * space is not this one's */
    if (listed && !mxfs_off_boot_known(o->boot))
        return MXFS_OFF_OWNER_HERE_UNLISTED;
    /* the owner's pid means something here only in the namespace it was taken in */
    if (ns == 0 || o->pidns != ns)
        return MXFS_OFF_OWNER_OTHER_PIDNS;
    if (o->pid <= 1)
        return MXFS_OFF_OWNER_PID_UNREAD;
    if (kill((pid_t)o->pid, 0) == 0)
        return mxfs_off_pid_reused(o) ? MXFS_OFF_OWNER_OVER_PID : MXFS_OFF_OWNER_RUNNING;
    return errno == ESRCH ? MXFS_OFF_OWNER_OVER_PID : MXFS_OFF_OWNER_PID_UNREAD;
}

/* Is the owner of this mark provably dead?  Only as a run of this machine: an
 * earlier boot of it, or this boot with its process gone from its own PID
 * namespace -- on a block device with that boot in this machine's boot record
 * (mxfs_off_boot_proof).  A run that stopped on another host (or in a container
 * whose pids this one cannot see) cannot be told from a live one from here: that
 * takes the operator's statement (-D). */
static inline bool mxfs_off_owner_dead_here(const struct mxfs_off_owner *o)
{
    return mxfs_off_owner_state(o, mxfs_off_boot_proof()) > 0;
}

/* Is the owner provably ALIVE here: this host, this boot, this PID namespace, its
 * pid answering (and still the process that marked)?  Then no statement (-D) may
 * take its mark over (N4).  The boot record is not asked: an unlisted boot must
 * never turn a run alive here into one -D can take over. */
static inline bool mxfs_off_owner_alive_here(const struct mxfs_off_owner *o)
{
    return mxfs_off_owner_state(o, false) == MXFS_OFF_OWNER_RUNNING;
}

/* does the operator's -D name this mark's host? */
static inline bool mxfs_off_owner_down_stated(const struct mxfs_off_owner *o)
{
    return mxfs_off_owner_down && o->host[0] &&
           !strncmp(o->host, mxfs_off_owner_down, sizeof(o->host));
}

/* Is the mark, not shown dead, a run of THIS machine in THIS boot -- in a PID
 * namespace this one cannot test (a container's), or under a pid this user may not
 * signal?  Then -D cannot take it over (D-CHK-TAKEOVER-D-ACCEPTED-FOR-THIS-HOST-
 * AND-PID-REUSE-BLOCKS, M4): a host that is running this command is not down for
 * good, the run may be alive, and the way on is the owner's own namespace.  On a
 * block device the boot must be this machine's by its boot record (a memory-state
 * clone shares the boot id, and its host may truly be down).
 * MXFS_OFF_DOWN_THIS_BOOT=0 is the control: -D is taken on the hostname alone, as
 * before. */
static inline bool mxfs_off_owner_this_boot(const struct mxfs_off_owner *o)
{
    const char *s = getenv("MXFS_OFF_DOWN_THIS_BOOT");
    int st;

    if (s && !strcmp(s, "0"))
        return false;
    st = mxfs_off_owner_state(o, mxfs_off_boot_proof());
    return st == MXFS_OFF_OWNER_OTHER_PIDNS || st == MXFS_OFF_OWNER_RUNNING ||
           st == MXFS_OFF_OWNER_PID_UNREAD;
}

/* why a mark's owner could not be shown stopped, for the refusals */
static inline const char *mxfs_off_owner_why(const struct mxfs_off_owner *o)
{
    switch (mxfs_off_owner_state(o, mxfs_off_boot_proof())) {
    case MXFS_OFF_OWNER_BOOT_UNLISTED:
        return " (it names this machine's identity, but a boot this machine's boot "
               "record does not list beside its hardware UUID: another machine sharing "
               "the identity, a clone, may be running it)";
    case MXFS_OFF_OWNER_HERE_UNLISTED:
        return " (it names this machine's identity and this boot, but this machine's "
               "boot record does not list the boot beside its hardware UUID: a clone "
               "sharing both may be running it)";
    case MXFS_OFF_OWNER_ELSEWHERE: {
        /* this host's own name on a record that is not this host's: say so, or the
         * refusal's "run this on that host" reads as this very machine */
        char hn[64] = "";

        gethostname(hn, sizeof(hn) - 1);
        if (hn[0] && !strncmp(o->host, hn, sizeof(o->host)))
            return " (it carries this host's name but not this machine's host identity: "
                   "another machine with the name -- a clone, a container -- wrote it, or a "
                   "run here for which this machine's hardware UUID was readable when it "
                   "is not for this one, or the reverse)";
        return "";
    }
    default:
        return "";
    }
}

static inline const char *mxfs_off_tool_name(uint32_t t)
{
    return t == MXFS_OFF_TOOL_CHK ? "chk_mxfs" : t == MXFS_OFF_TOOL_ADMIN ?
           "mxfs_admin" : t == MXFS_OFF_TOOL_MKFS ? "mkfs_mxfs" : "resize_mxfs";
}

/* how a stopped run of `tool` is finished, for the remedies these helpers print: chk_mxfs -y
 * -r takes over chk_mxfs and mxfs_admin runs, and a stopped mkfs_mxfs run is finished by
 * running mkfs_mxfs -f again (its own takeover); and the flag that states its host down */
static inline const char *mxfs_off_finish_hint(const char *tool)
{
    return tool && !strcmp(tool, "mkfs.mxfs") ? "run mkfs_mxfs -f again" : "run chk_mxfs -y -r";
}

static inline const char *mxfs_off_down_flag(const char *tool)
{
    return tool && !strcmp(tool, "mkfs.mxfs") ? "-R" : "-D";
}

/* the tool that holds a marked sector (resize_mxfs when no owner record) */
static inline uint32_t mxfs_off_mark_owner(const uint8_t *sec,
                                           struct mxfs_off_owner *out)
{
    struct mxfs_off_owner o;

    memcpy(&o, sec + MXFS_OFF_OWNER_OFF, sizeof(o));
    if (memcmp(o.magic, MXFS_OFF_OWNER_MAGIC, 8) != 0)
        return MXFS_OFF_TOOL_RESIZE;
    if (out)
        *out = o;
    return o.tool & MXFS_OFF_TOOL_MASK;
}

static inline uint32_t mxfs_off_crc32c(uint32_t crc, const void *data, size_t len)
{
    static uint32_t table[256];
    static int ready;
    const uint8_t *p = data;

    if (!ready) {
        for (uint32_t i = 0; i < 256; i++) {
            uint32_t c = i;

            for (int k = 0; k < 8; k++)
                c = (c & 1) ? (c >> 1) ^ 0x82F63B78 : c >> 1;
            table[i] = c;
        }
        ready = 1;
    }
    while (len--)
        crc = table[(crc ^ *p++) & 0xff] ^ (crc >> 8);
    return crc;
}

/* the XFS superblock CRC over the sector (the field zeroed), stored LE */
static inline void mxfs_off_sb_set_crc(uint8_t *sec, uint32_t ss)
{
    uint32_t c;

    memset(sec + MXFS_OFF_SB_CRC_OFF, 0, 4);
    c = ~mxfs_off_crc32c(~0U, sec, ss);
    memcpy(sec + MXFS_OFF_SB_CRC_OFF, &c, 4);
}

static inline bool mxfs_off_sb_crc_ok(const uint8_t *sec, uint32_t ss)
{
    uint8_t tmp[4096];
    uint32_t stored, c;

    if (ss > sizeof(tmp))
        return false;
    memcpy(tmp, sec, ss);
    memcpy(&stored, tmp + MXFS_OFF_SB_CRC_OFF, 4);
    memset(tmp + MXFS_OFF_SB_CRC_OFF, 0, 4);
    c = ~mxfs_off_crc32c(~0U, tmp, ss);
    return c == stored;
}

/* The run generation, in the last 16 bytes of the 512-byte sector: every
 * offline run that ends (a release, a resize's commit) moves it on, and every
 * mark carries it unchanged, so it only grows.  Without it a run that changed
 * no superblock field would leave the sector byte for byte as it found it, and
 * a writer whose snapshot predates that whole run would pass its COMPARE AND
 * WRITE over everything the run wrote (ABA).  The kernel's post-claim recheck
 * compares the tail too, so a mount that read the superblock before such a run
 * refuses after it. */
#define MXFS_OFF_GEN_OFF        496
#define MXFS_OFF_GEN_MAGIC      "MXOFFGEN"
struct mxfs_off_gen {
    char     magic[8];
    uint64_t gen;
} __attribute__((packed));

static inline uint64_t mxfs_off_gen_of(const uint8_t *sec)
{
    struct mxfs_off_gen g;

    memcpy(&g, sec + MXFS_OFF_GEN_OFF, sizeof(g));
    return memcmp(g.magic, MXFS_OFF_GEN_MAGIC, 8) == 0 ? g.gen : 0;
}

static inline void mxfs_off_gen_set(uint8_t *sec, uint64_t gen)
{
    struct mxfs_off_gen g;

    memcpy(g.magic, MXFS_OFF_GEN_MAGIC, 8);
    g.gen = gen;
    memcpy(sec + MXFS_OFF_GEN_OFF, &g, sizeof(g));
}

/* THE RUN'S RESERVATION (above), its key: computed from the owner record its mark
 * carries, so the -r that takes a stopped run's mark over knows the key to
 * preempt.  Only the fields a run keeps through its own mark's updates count (not
 * its time, nor the tool word's flags). */
static inline uint64_t mxfs_off_owner_key(const struct mxfs_off_owner *o)
{
    uint32_t pid = o->pid, h;
    uint64_t pidns = o->pidns, token = o->token;
    uint8_t hu[16], boot[16];

    memcpy(hu, o->host_uuid, 16);
    memcpy(boot, o->boot, 16);
    h = mxfs_off_crc32c(~0U, &pid, sizeof(pid));
    h = mxfs_off_crc32c(h, hu, sizeof(hu));
    h = mxfs_off_crc32c(h, &pidns, sizeof(pidns));
    h = mxfs_off_crc32c(h, &token, sizeof(token));
    h = mxfs_off_crc32c(h, boot, sizeof(boot));
    h = ~h;
    return MXFS_OFF_RUN_KEY_PREFIX | (h ? h : 1);
}

/* does this run hold a reservation?  A SCSI LUN (not a DRBD replica, an image or
 * a harness's loop), unless MXFS_OFF_RUN_RESERVE=0 (the control) */
static inline bool mxfs_off_resv_wanted(int fd)
{
    const char *s = getenv("MXFS_OFF_RUN_RESERVE");

    if (s && !strcmp(s, "0"))
        return false;
    return mxfs_off_is_blkdev && mxfs_off_sg == 1 && mxfs_off_drbd_minor(fd) < 0;
}

/* this run's key let go: the reservation released, the key unregistered (every
 * path), and READ KEYS showing it gone.  0 gone (or none held); -1 still
 * registered or unknown (printed: the caller keeps its mark) */
static inline int mxfs_off_resv_drop(int fd, const char *tool, const char *device)
{
    struct pr_reservation rsv;
    struct pr_registration reg;
    int still;

    if (!mxfs_off_own_key)
        return 0;
    memset(&rsv, 0, sizeof(rsv));
    rsv.key = mxfs_off_own_key;
    rsv.type = PR_WRITE_EXCLUSIVE_REG_ONLY;
    (void)ioctl(fd, IOC_PR_RELEASE, &rsv);      /* none held, or not ours: nothing */
    /* The release posts RESERVATIONS RELEASED to every other registrant's nexus,
     * this run's other paths included.  On a multipath map the unregister then meets
     * that unit attention on one path; sd does not reissue a PR command on one (6.8),
     * so that path fails, and dm puts the key back on every path it had removed it from
     * (dm_pr_register's undo): a finished run kept its key and its mark (tka2a, test29,
     * 'PR command failed: 2 ... Reservations released').  The failed command consumed
     * the unit attention, so the unregister is made again, at most 3 times, while READ
     * KEYS still shows the key. */
    for (int attempt = 0; attempt < 3; attempt++) {
        memset(&reg, 0, sizeof(reg));
        reg.old_key = mxfs_off_own_key;
        (void)ioctl(fd, IOC_PR_REGISTER, &reg); /* the outcome is read below */
        still = mxfs_off_pr_key_present(fd, mxfs_off_own_key);
        if (still <= 0)
            break;
    }
    if (still == 0) {
        mxfs_off_own_key = 0;
        return 0;
    }
    fprintf(stderr, "%s: %s: this run's PR key 0x%016llx could not be let go (%s); the "
            "volume stays marked in progress: when no offline writer runs on any node, "
            "%s on this host\n", tool, device,
            (unsigned long long)mxfs_off_own_key,
            still < 0 ? "READ KEYS failed" : "still registered", mxfs_off_finish_hint(tool));
    return -1;
}

/*
 * THE TAKEOVER RETIRES THE STOPPED RUN'S COMMANDS (D-RESIZE-STOPPED-RUN-QUEUED-WRITE-
 * NOT-ABORTED, D-CHK-ADMIN-MPATH-WRITE-LATE-REQUEUE; docs/rulings/retirement-witness-
 * routes-lu-reset-early-preempt-or-refuse.md).
 *
 * A run stopped with an accepted write still pending at the target -- its host
 * crashed and rebooted mid-run, or its path stopped answering -- leaves that write
 * free to execute after the takeover's newer write of the same block.  A PREEMPT AND
 * ABORT of the stopped run's key retires it, but only on a target that says so, and
 * only when the preempt names the nexus the write came in on.  When the stopped run
 * ran on THIS host its key sits on this host's own nexuses, and the takeover before
 * this one re-keyed them to the new run's key (one REGISTER through dm): that takes
 * the stopped key out of the table without preempting or aborting anything, and the
 * new run then writes through the very nexus whose old command may still be pending.
 * A session reinstatement after the host's reboot does not settle it: a session gone
 * is not the target's work stopped.
 *
 * So a takeover works path by path (every SCSI disk path of the map, by passthrough)
 * and retires each nexus's commands with a PREEMPT AND ABORT issued from ANOTHER one:
 *   1. the target's retirement class on every path: page 0xC9 stating PA_NEXUS (a
 *      PREEMPT AND ABORT completes GOOD only after every command of every session of
 *      each preempted nexus is retired), the same page and the same logical unit on
 *      every path, no LIO evidence -- as the module reads it before a kind-32 fence;
 *   2. path Y re-keys to a temporary run key (REGISTER AND IGNORE EXISTING KEY; a
 *      reservation Y holds stays held, so no writer outside the registrants gets in
 *      at any point);
 *   3. from Y, PREEMPT AND ABORT every other run key: every other nexus registered
 *      under one -- this host's other paths included -- loses its registration, and
 *      its commands are retired before the GOOD;
 *   4. path Z re-keys to this run's key and, from Z, PREEMPT AND ABORT the temporary
 *      key: Y's commands retired the same way, and a reservation Y held moves to this
 *      run's key;
 *   5. this run's key registered on every other path, and READ KEYS shows it once a
 *      path and nothing else;
 *   6. once the reservation is read back (mxfs_off_resv_take): the class read again,
 *      the same page required, and the unit attentions the preempts posted consumed on
 *      every path by TEST UNIT READY, so the run's first write is not the command that
 *      meets one (the writes stop on REGISTRATIONS PREEMPTED, mxfs_off_sg_cmd).
 * Every nexus that could hold a stopped run's command is preempted with abort from a
 * different nexus before this run writes.
 *
 * REFUSED: a path that cannot be listed or opened, more than MXFS_OFF_TK_MAX_PATHS, a
 * target that does not state PA_NEXUS on every path (LIO picks the commands a PREEMPT
 * AND ABORT aborts by the reservation holder's key; most targets state nothing),
 * another initiator's key registered (a node mounting), or ONE path whose own nexus is
 * registered: no host can preempt its only nexus from itself.  That run is taken over
 * from another host (whose preempt of this host's key retires them) or with a second
 * path.  A takeover that fails part way leaves the run keys it set registered, so the
 * next takeover preempts them with abort in turn: unregistering a nexus whose old
 * commands were never retired would leave nothing for a later preempt to name.
 * MXFS_OFF_TAKEOVER_PREEMPT=0 is the control: the re-key, as before.
 *
 * The page's layout is the module's (pal/pal.h MXFS_RETIRE_*); the two must agree.
 */
#define MXFS_OFF_TK_MAX_PATHS    8
#define MXFS_OFF_TK_TIMEOUT_MS   5000    /* one INQUIRY or TEST UNIT READY on a path:
                                          * the module's pr_retire_class_timeout_ms */
#define MXFS_OFF_TK_IDENT_MAX    256
#define MXFS_OFF_RETIRE_PAGE     0xC9
#define MXFS_OFF_RETIRE_TOKEN    "MXFS-RETIRE-V1"
#define MXFS_OFF_RETIRE_LEN      53
#define MXFS_OFF_RETIRE_PA_NEXUS 0x01
#define MXFS_OFF_RETIRE_LUR_ALL  0x02
#define MXFS_OFF_PR_OUT_REGISTER         0x00
#define MXFS_OFF_PR_OUT_PREEMPT_ABORT    0x05
#define MXFS_OFF_PR_OUT_REGISTER_IGNORE  0x06

struct mxfs_off_tk_path {
    char    name[32];               /* the disk, sdX */
    int     fd;
    int     page_rc;                /* 0 read; -EOPNOTSUPP no page; else unread */
    uint8_t caps;
    bool    lio;
    bool    same_lu;
    char    vendor[9], model[17], build[33];
};

struct mxfs_off_tk {
    int     n;
    bool    have_page0;
    uint8_t page0[MXFS_OFF_RETIRE_LEN];     /* the page as the first path gave it */
    struct mxfs_off_tk_path p[MXFS_OFF_TK_MAX_PATHS];
};

static inline bool mxfs_off_takeover_preempt_on(void)
{
    const char *s = getenv("MXFS_OFF_TAKEOVER_PREEMPT");

    return !(s && !strcmp(s, "0"));
}

static inline void mxfs_off_tk_close(struct mxfs_off_tk *t)
{
    for (int i = 0; i < t->n; i++) {
        if (t->p[i].fd >= 0)
            close(t->p[i].fd);
        t->p[i].fd = -1;
    }
}

/* the SCSI disks under one sysfs block directory: itself, or a device-mapper map's
 * slaves, recursively.  0 listed; -1 a component that is neither (a partition, a
 * loop), or more than MXFS_OFF_TK_MAX_PATHS */
static inline int mxfs_off_tk_collect(const char *blkdir, struct mxfs_off_tk *t,
                                      int depth)
{
    /* realpath's buffer must be PATH_MAX: a fortified build (-D_FORTIFY_SOURCE, the
     * distributions' default) aborts in __realpath_chk on anything smaller, which
     * ended every takeover with the preempt on at its first path (otl6f: "buffer
     * overflow detected", rc 134) */
    char p[1024], real[PATH_MAX];
    struct stat st;
    DIR *d;
    struct dirent *e;
    bool slaves = false;
    int rc = 0;

    if (depth > 6)
        return -1;
    snprintf(p, sizeof(p), "%s/slaves", blkdir);
    d = opendir(p);
    while (d && rc == 0 && (e = readdir(d)) != NULL) {
        char q[1024];

        if (e->d_name[0] == '.')
            continue;
        slaves = true;
        snprintf(q, sizeof(q), "%s/slaves/%s", blkdir, e->d_name);
        rc = mxfs_off_tk_collect(q, t, depth + 1);
    }
    if (d)
        closedir(d);
    if (slaves || rc)
        return rc;
    snprintf(p, sizeof(p), "%s/device/scsi_disk", blkdir);
    if (stat(p, &st) != 0 || t->n >= MXFS_OFF_TK_MAX_PATHS || !realpath(blkdir, real))
        return -1;
    {
        const char *b = strrchr(real, '/');

        snprintf(t->p[t->n].name, sizeof(t->p[t->n].name), "%.31s", b ? b + 1 : real);
    }
    t->p[t->n].fd = -1;
    t->n++;
    return 0;
}

/* an INQUIRY text field: trailing blanks dropped, anything unprintable shown as '?' */
static inline void mxfs_off_tk_field(char *out, size_t sz, const uint8_t *in, size_t n)
{
    size_t k = n < sz - 1 ? n : sz - 1;

    memcpy(out, in, k);
    out[k] = '\0';
    while (k > 0 && (out[k - 1] == ' ' || out[k - 1] == '\0'))
        out[--k] = '\0';
    for (size_t i = 0; i < k; i++)
        if ((unsigned char)out[i] < 0x20 || (unsigned char)out[i] > 0x7e)
            out[i] = '?';
}

/* INQUIRY on one path, bounded, no retry (INQUIRY never reports a unit attention):
 * the bytes transferred, -EOPNOTSUPP ILLEGAL REQUEST (no such page), -EIO else */
static inline int mxfs_off_tk_inquiry(int fd, bool evpd, uint8_t page, uint8_t *buf,
                                      uint32_t len)
{
    unsigned char cdb[6] = { 0x12, (unsigned char)(evpd ? 1 : 0), page,
                             (unsigned char)(len >> 8), (unsigned char)len, 0 };
    unsigned char sense[32];
    sg_io_hdr_t io;

    memset(buf, 0, len);
    memset(sense, 0, sizeof(sense));
    memset(&io, 0, sizeof(io));
    io.interface_id = 'S';
    io.dxfer_direction = SG_DXFER_FROM_DEV;
    io.cmd_len = sizeof(cdb);
    io.cmdp = cdb;
    io.dxfer_len = len;
    io.dxferp = buf;
    io.sbp = sense;
    io.mx_sb_len = sizeof(sense);
    io.timeout = MXFS_OFF_TK_TIMEOUT_MS;
    if (ioctl(fd, SG_IO, &io) < 0)
        return -EIO;
    if (io.status == 0x02 && io.sb_len_wr > 2 &&
        ((sense[0] & 0x7f) >= 0x72 ? (sense[1] & 0x0f) : (sense[2] & 0x0f)) == 0x05)
        return -EOPNOTSUPP;
    if (io.status != 0 || io.host_status != 0 || io.driver_status != 0 ||
        io.resid < 0 || (uint32_t)io.resid > len)
        return -EIO;
    return (int)(len - (uint32_t)io.resid);
}

/* step 1 (and 6): the retirement class on every path, one P-RETIRE-CLASS line a
 * path.  The bits every path states; 0 when any path is LIO, unread, of another
 * unit, without the page, or answering a page other than the first path's -- and on
 * a second read, other than the first read's */
static inline uint8_t mxfs_off_tk_class(struct mxfs_off_tk *t, const char *tool,
                                        const char *device, const char *phase)
{
    uint8_t std[96], vpd[512], page[MXFS_OFF_RETIRE_LEN];
    uint8_t ident0[MXFS_OFF_TK_IDENT_MAX], ident[MXFS_OFF_TK_IDENT_MAX];
    uint8_t caps = MXFS_OFF_RETIRE_PA_NEXUS | MXFS_OFF_RETIRE_LUR_ALL;
    int ilen0 = 0, nread = 0;
    bool bad = false;

    for (int i = 0; i < t->n; i++) {
        struct mxfs_off_tk_path *pp = &t->p[i];
        int ilen = 0, got;

        pp->lio = false;
        pp->caps = 0;
        pp->vendor[0] = pp->model[0] = pp->build[0] = '\0';
        if (mxfs_off_tk_inquiry(pp->fd, false, 0, std, sizeof(std)) >= 32) {
            mxfs_off_tk_field(pp->vendor, sizeof(pp->vendor), std + 8, 8);
            mxfs_off_tk_field(pp->model, sizeof(pp->model), std + 16, 16);
        } else {
            bad = true;
        }
        if (!strcmp(pp->vendor, "LIO-ORG") || !strcmp(pp->model, "IBLOCK") ||
            !strcmp(pp->model, "FILEIO") || !strncmp(pp->model, "RAMDISK", 7))
            pp->lio = true;
        /* the unit's designators (association: the logical unit), and LIO's NAA OUI */
        got = mxfs_off_tk_inquiry(pp->fd, true, 0x83, vpd, sizeof(vpd));
        if (got >= 4) {
            uint32_t plen = ((uint32_t)vpd[2] << 8) | vpd[3];

            if (plen + 4 > (uint32_t)got)
                plen = (uint32_t)got - 4;
            for (uint32_t off = 4; off + 4 <= plen + 4; ) {
                const uint8_t *dd = vpd + off;
                uint32_t dl = 4 + (uint32_t)dd[3];

                if (off + dl > plen + 4)
                    break;
                if ((dd[1] & 0x30) == 0) {
                    if (ilen + (int)dl <= MXFS_OFF_TK_IDENT_MAX) {
                        memcpy(ident + ilen, dd, dl);
                        ilen += (int)dl;
                    }
                    if ((dd[1] & 0x0f) == 3 && dd[3] >= 4 &&
                        ((dd[4] >> 4) == 5 || (dd[4] >> 4) == 6) &&
                        ((((uint32_t)(dd[4] & 0x0f)) << 20) | ((uint32_t)dd[5] << 12) |
                         ((uint32_t)dd[6] << 4) | (uint32_t)(dd[7] >> 4)) == 0x001405)
                        pp->lio = true;
                }
                off += dl;
            }
        }
        if (i == 0) {
            ilen0 = ilen;
            memcpy(ident0, ident, (size_t)ilen);
        }
        pp->same_lu = ilen > 0 && ilen == ilen0 && !memcmp(ident, ident0, (size_t)ilen);
        got = mxfs_off_tk_inquiry(pp->fd, true, MXFS_OFF_RETIRE_PAGE, page, sizeof(page));
        if (got < 0) {
            pp->page_rc = got;
        } else if (got < 21 || page[1] != MXFS_OFF_RETIRE_PAGE ||
                   (((uint32_t)page[2] << 8) | page[3]) < 17 ||
                   memcmp(&page[4], MXFS_OFF_RETIRE_TOKEN, sizeof(MXFS_OFF_RETIRE_TOKEN))) {
            pp->page_rc = -EOPNOTSUPP;
        } else {
            pp->page_rc = 0;
            pp->caps = page[20];
            memcpy(pp->build, &page[21], sizeof(pp->build) - 1);
            pp->build[sizeof(pp->build) - 1] = '\0';
            if (!t->have_page0) {
                memcpy(t->page0, page, sizeof(page));
                t->have_page0 = true;
            } else if (memcmp(page, t->page0, sizeof(page)) != 0) {
                bad = true;
            }
            nread++;
        }
        if (pp->page_rc != 0 || pp->lio || !pp->same_lu)
            bad = true;
        caps &= pp->caps;
        printf("%s: %s: P-RETIRE-CLASS phase=%s path=%s vendor=%s model=%s page=%s "
               "caps=0x%02x lio=%d same_lu=%d build=%s\n", tool, device, phase, pp->name,
               pp->vendor[0] ? pp->vendor : "-", pp->model[0] ? pp->model : "-",
               pp->page_rc == 0 ? "read" : pp->page_rc == -EOPNOTSUPP ? "none" : "unread",
               pp->caps, pp->lio, pp->same_lu, pp->build[0] ? pp->build : "-");
    }
    if (bad || nread != t->n)
        caps = 0;
    return caps;
}

/* PERSISTENT RESERVE OUT on one path by passthrough: sa MXFS_OFF_PR_OUT_*, type the
 * SCSI type code (a preempt's), APTPL set on a registration as sd sets it.  A UNIT
 * ATTENTION (this takeover's own preempts post them) and BUSY are reissued: the
 * command was not executed.  0 GOOD, -4 RESERVATION CONFLICT, -1 anything else */
static inline int mxfs_off_tk_pr_out(int fd, int sa, int type, uint64_t reskey,
                                     uint64_t sakey)
{
    unsigned char cdb[10], sense[32], data[24];
    sg_io_hdr_t io;

    for (int attempt = 0; ; attempt++) {
        int skey;

        memset(cdb, 0, sizeof(cdb));
        memset(data, 0, sizeof(data));
        cdb[0] = 0x5F;                  /* PERSISTENT RESERVE OUT */
        cdb[1] = (unsigned char)(sa & 0x1f);
        cdb[2] = (unsigned char)(type & 0x0f);     /* LU scope */
        cdb[8] = sizeof(data);
        for (int b = 0; b < 8; b++) {
            data[b] = (unsigned char)(reskey >> (56 - 8 * b));
            data[8 + b] = (unsigned char)(sakey >> (56 - 8 * b));
        }
        if (sa == MXFS_OFF_PR_OUT_REGISTER || sa == MXFS_OFF_PR_OUT_REGISTER_IGNORE)
            data[20] = 0x01;            /* APTPL */
        memset(&io, 0, sizeof(io));
        memset(sense, 0, sizeof(sense));
        io.interface_id = 'S';
        io.dxfer_direction = SG_DXFER_TO_DEV;
        io.cmd_len = sizeof(cdb);
        io.mx_sb_len = sizeof(sense);
        io.dxfer_len = sizeof(data);
        io.dxferp = data;
        io.cmdp = cdb;
        io.sbp = sense;
        io.timeout = 20000;
        if (ioctl(fd, SG_IO, &io) < 0)
            return -1;
        if (io.status == 0 && io.host_status == 0 && io.driver_status == 0)
            return 0;
        if (io.status == 0x18)
            return -4;
        if ((io.status == 0x08 || io.status == 0x28) && attempt < 8) {
            usleep(200000);
            continue;
        }
        if (io.sb_len_wr < 3)
            return -1;
        skey = (sense[0] & 0x7f) >= 0x72 ? (sense[1] & 0x0f) : (sense[2] & 0x0f);
        if (skey == 0x06 && attempt < 8)
            continue;
        return -1;
    }
}

/* step 6: TEST UNIT READY on every path until it answers GOOD, each unit attention
 * consumed (at most 8 a path; NOT READY waited on).  0 every path GOOD; -1 not
 * (printed) */
static inline int mxfs_off_tk_ua_drain(struct mxfs_off_tk *t, const char *tool,
                                       const char *device)
{
    for (int i = 0; i < t->n; i++) {
        int uas = 0;
        bool good = false;

        for (int attempt = 0; attempt < 8 && !good; attempt++) {
            unsigned char cdb[6] = { 0x00, 0, 0, 0, 0, 0 };     /* TEST UNIT READY */
            unsigned char sense[32];
            sg_io_hdr_t io;
            int skey;

            memset(&io, 0, sizeof(io));
            memset(sense, 0, sizeof(sense));
            io.interface_id = 'S';
            io.dxfer_direction = SG_DXFER_NONE;
            io.cmd_len = sizeof(cdb);
            io.cmdp = cdb;
            io.sbp = sense;
            io.mx_sb_len = sizeof(sense);
            io.timeout = MXFS_OFF_TK_TIMEOUT_MS;
            if (ioctl(t->p[i].fd, SG_IO, &io) < 0)
                break;
            if (io.status == 0 && io.host_status == 0 && io.driver_status == 0) {
                good = true;
                break;
            }
            if (io.sb_len_wr < 3)
                break;
            skey = (sense[0] & 0x7f) >= 0x72 ? (sense[1] & 0x0f) : (sense[2] & 0x0f);
            if (skey == 0x06) {
                uas++;
                continue;
            }
            if (skey != 0x02)
                break;
            usleep(200000);
        }
        if (!good) {
            fprintf(stderr, "%s: %s: path %s did not answer TEST UNIT READY with GOOD after "
                    "the takeover (%d unit attention%s consumed)\n", tool, device,
                    t->p[i].name, uas, uas == 1 ? "" : "s");
            return -1;
        }
        printf("%s: %s: P-TAKEOVER-UA path=%s consumed=%d\n", tool, device, t->p[i].name,
               uas);
    }
    return 0;
}

/* READ KEYS through one path, then: is every key k, and are there exactly n?
 * 1 yes, 0 no, -1 cannot tell */
static inline int mxfs_off_tk_keys_are(int fd, uint64_t k, int n)
{
    uint64_t keys[MXFS_OFF_PR_MAX_KEYS];
    int unsupported = 0, m = mxfs_off_pr_read_keys(fd, keys, MXFS_OFF_PR_MAX_KEYS,
                                                   &unsupported);

    if (m < 0)
        return -1;
    if (m != n)
        return 0;
    for (int i = 0; i < m; i++)
        if (keys[i] != k)
            return 0;
    return 1;
}

/* a key a stopped offline run may have written under: a run key, or one the caller
 * names (also: NULL, or resize_mxfs's short-lived settle keys) */
static inline bool mxfs_off_tk_stopped(uint64_t k, bool (*also)(uint64_t))
{
    return mxfs_off_run_key(k) || (also && also(k));
}

/* READ KEYS through one path: no such key registered?  1 none, 0 one is, -1 cannot
 * tell */
static inline int mxfs_off_tk_no_run_key(int fd, bool (*also)(uint64_t))
{
    uint64_t keys[MXFS_OFF_PR_MAX_KEYS];
    int unsupported = 0, m = mxfs_off_pr_read_keys(fd, keys, MXFS_OFF_PR_MAX_KEYS,
                                                   &unsupported);

    if (m < 0)
        return -1;
    for (int i = 0; i < m; i++)
        if (mxfs_off_tk_stopped(keys[i], also))
            return 0;
    return 1;
}

/*
 * Steps 1-5 of THE TAKEOVER RETIRES THE STOPPED RUN'S COMMANDS.  key: this run's.
 * The paths are left open in *t for step 6.  0 this run's key registered on every
 * path and no other key left; -1 refused or failed; -2 another initiator registered
 * (a node mounting).  Printed.
 *
 * let_go: the same retirement, ending with nothing of this run's registered
 * (mxfs_off_takeover_retire_release, below): key is a run-tagged key used only for
 * the preempts, unregistered on the one path that holds it once every other nexus's
 * commands have been retired from another path.  Keys that are not run keys (the
 * PR keys of heartbeat claims a stopped run left, which the caller settles next) are
 * left registered rather than refused, and are not preempted here.  also (let_go
 * only, may be NULL): further keys a stopped run may have written under, preempted
 * with abort as run keys are.
 */
static inline int mxfs_off_takeover_retire(int fd, const char *tool, const char *device,
                                           uint64_t key, struct mxfs_off_tk *t,
                                           bool let_go, bool (*also)(uint64_t))
{
    char blkdir[64];
    struct stat st;
    uint64_t keys[MXFS_OFF_PR_MAX_KEYS], kt;
    int n, unsupported = 0, rc, step = 0;
    uint8_t caps;

    memset(t, 0, sizeof(*t));
    if (fstat(fd, &st) < 0 || !S_ISBLK(st.st_mode)) {
        fprintf(stderr, "%s: %s: refused: the takeover needs the LUN's block device\n",
                tool, device);
        return -1;
    }
    snprintf(blkdir, sizeof(blkdir), "/sys/dev/block/%u:%u", major(st.st_rdev),
             minor(st.st_rdev));
    if (mxfs_off_tk_collect(blkdir, t, 0) != 0 || t->n == 0) {
        fprintf(stderr, "%s: %s: refused: the takeover could not list the device's paths "
                "(each must be a SCSI disk, at most %d), so the stopped run's commands "
                "could not be retired; its mark and key stay, nothing has been written\n",
                tool, device, MXFS_OFF_TK_MAX_PATHS);
        mxfs_off_tk_close(t);
        return -1;
    }
    for (int i = 0; i < t->n; i++) {
        char dev[64];

        snprintf(dev, sizeof(dev), "/dev/%s", t->p[i].name);
        t->p[i].fd = open(dev, O_RDWR | O_CLOEXEC);
        if (t->p[i].fd < 0) {
            fprintf(stderr, "%s: %s: refused: the takeover could not open path %s (%s); "
                    "nothing has been written\n", tool, device, dev, strerror(errno));
            mxfs_off_tk_close(t);
            return -1;
        }
    }
    caps = mxfs_off_tk_class(t, tool, device, "takeover-pre");
    if (!(caps & MXFS_OFF_RETIRE_PA_NEXUS)) {
        fprintf(stderr, "%s: %s: refused: the target does not state on every path (page "
                "0xC9, PA_NEXUS) that a PREEMPT AND ABORT retires every command of the "
                "nexus it preempts (lines above), so the stopped run's queued writes could "
                "not be proven retired; its mark and key stay, nothing has been written\n",
                tool, device);
        mxfs_off_tk_close(t);
        return -1;
    }
    n = mxfs_off_pr_read_keys(t->p[0].fd, keys, MXFS_OFF_PR_MAX_KEYS, &unsupported);
    if (n < 0) {
        fprintf(stderr, "%s: %s: refused: READ KEYS failed before the takeover; nothing "
                "has been written\n", tool, device);
        mxfs_off_tk_close(t);
        return -1;
    }
    for (int i = 0; i < n && !let_go; i++)
        if (!mxfs_off_run_key(keys[i])) {
            fprintf(stderr, "%s: %s: refused: another initiator is registered (key "
                    "0x%016llx: a node mounting or mounted); nothing has been written\n",
                    tool, device, (unsigned long long)keys[i]);
            mxfs_off_tk_close(t);
            return -2;
        }
    kt = MXFS_OFF_RUN_KEY_PREFIX | ((key ^ 0x5A5A5A5AULL) & 0xFFFFFFFFULL);
    if (kt == MXFS_OFF_RUN_KEY_PREFIX)
        kt |= 1;

    if (t->n == 1) {
        /* one nexus: it may preempt other hosts' keys, never its own registration */
        bool have = false;

        for (int i = 0; i < n; i++)
            have |= keys[i] == key;
        rc = have ? 0 : mxfs_off_tk_pr_out(t->p[0].fd, MXFS_OFF_PR_OUT_REGISTER, 0, 0, key);
        if (rc == -4) {
            fprintf(stderr, "%s: %s: refused: this host's only path to the LUN is itself "
                    "registered (the stopped run ran here), and a PREEMPT AND ABORT from that "
                    "nexus cannot retire its own commands; take the run over from another "
                    "host, whose preempt of this host's key retires them, or with a second "
                    "path; the mark and key stay, nothing has been written\n", tool, device);
            mxfs_off_tk_close(t);
            return -1;
        }
        for (int i = 0; rc == 0 && i < n; i++) {
            bool dup = false;

            for (int j = 0; j < i; j++)
                dup |= keys[j] == keys[i];
            if (dup || keys[i] == key || (let_go && !mxfs_off_tk_stopped(keys[i], also)))
                continue;
            step = 1;
            /* only the preempt's own GOOD says this key's nexuses were retired: a key
             * that reads gone after a lost answer may have been removed by anything */
            rc = mxfs_off_tk_pr_out(t->p[0].fd, MXFS_OFF_PR_OUT_PREEMPT_ABORT,
                                    MXFS_OFF_SCSI_PR_WE_RO, key, keys[i]);
            if (rc == 0)
                printf("%s: %s: P-TAKEOVER-PREEMPT key=0x%016llx from=%s: its nexuses' "
                       "commands retired before the GOOD (PA_NEXUS)\n", tool, device,
                       (unsigned long long)keys[i], t->p[0].name);
        }
        if (rc == 0 && let_go) {
            /* this nexus held nothing before, so no stopped run's command waits on
             * it: its preempting key goes by a plain unregister */
            step = 2;
            rc = mxfs_off_tk_pr_out(t->p[0].fd, MXFS_OFF_PR_OUT_REGISTER, 0, key, 0);
            if (rc == 0 && mxfs_off_tk_no_run_key(t->p[0].fd, also) == 1)
                return 0;
            rc = rc ? rc : -1;
        } else if (rc == 0) {
            step = 2;
            if (mxfs_off_tk_keys_are(t->p[0].fd, key, 1) == 1)
                return 0;
            rc = -1;
        }
        /* This nexus held no key before (its REGISTER was not refused), so no stopped
         * run's command can be waiting on it: this run's key goes, read back.  A nexus
         * READ KEYS cannot show holding this run's key is left alone -- it may still
         * hold the stopped run's, which only a preempt may remove. */
        if (mxfs_off_pr_key_present(t->p[0].fd, key) == 1 &&
            (mxfs_off_tk_pr_out(t->p[0].fd, MXFS_OFF_PR_OUT_REGISTER, 0, key, 0) != 0 ||
             mxfs_off_pr_key_present(t->p[0].fd, key) != 0))
            fprintf(stderr, "%s: %s: this run's PR key 0x%016llx could not be let go after "
                    "the failed takeover (still registered or unread)\n", tool, device,
                    (unsigned long long)key);
        fprintf(stderr, "%s: %s: refused: the takeover stopped at step %d (rc %d); the "
                "stopped run's mark stays, nothing has been written\n", tool, device, step,
                rc);
        mxfs_off_tk_close(t);
        return -1;
    }

    /* 2: path Y to the temporary key */
    rc = mxfs_off_tk_pr_out(t->p[0].fd, MXFS_OFF_PR_OUT_REGISTER_IGNORE, 0, 0, kt);
    if (rc != 0)
        goto failed;
    step = 1;
    /* 3: from Y, every other run key (this run's own too, should one stand) */
    n = mxfs_off_pr_read_keys(t->p[0].fd, keys, MXFS_OFF_PR_MAX_KEYS, &unsupported);
    if (n < 0)
        goto failed;
    for (int i = 0; i < n; i++) {
        bool dup = false;

        for (int j = 0; j < i; j++)
            dup |= keys[j] == keys[i];
        if (dup || keys[i] == kt || (let_go && !mxfs_off_tk_stopped(keys[i], also)))
            continue;
        if (!mxfs_off_tk_stopped(keys[i], let_go ? also : NULL)) {
            fprintf(stderr, "%s: %s: another initiator registered during the takeover "
                    "(key 0x%016llx)\n", tool, device, (unsigned long long)keys[i]);
            rc = -2;
            goto failed;
        }
        /* only the preempt's own GOOD says this key's nexuses were retired */
        rc = mxfs_off_tk_pr_out(t->p[0].fd, MXFS_OFF_PR_OUT_PREEMPT_ABORT,
                                MXFS_OFF_SCSI_PR_WE_RO, kt, keys[i]);
        if (rc != 0)
            goto failed;
        printf("%s: %s: P-TAKEOVER-PREEMPT key=0x%016llx from=%s: its nexuses' commands "
               "retired before the GOOD (PA_NEXUS)\n", tool, device,
               (unsigned long long)keys[i], t->p[0].name);
    }
    step = 2;
    /* 4: path Z to this run's key, and from Z the temporary key */
    rc = mxfs_off_tk_pr_out(t->p[1].fd, MXFS_OFF_PR_OUT_REGISTER_IGNORE, 0, 0, key);
    if (rc != 0)
        goto failed;
    step = 3;
    rc = mxfs_off_tk_pr_out(t->p[1].fd, MXFS_OFF_PR_OUT_PREEMPT_ABORT,
                            MXFS_OFF_SCSI_PR_WE_RO, key, kt);
    if (rc != 0)
        goto failed;
    printf("%s: %s: P-TAKEOVER-PREEMPT key=0x%016llx from=%s: path %s's commands retired "
           "before the GOOD (PA_NEXUS)\n", tool, device, (unsigned long long)kt,
           t->p[1].name, t->p[0].name);
    step = 4;
    if (let_go) {
        /* every other nexus's commands were retired from Y (step 3), and Y's from Z
         * (step 4); Z's registration is only this call's, made after its own retirement
         * at step 3, so it goes by a plain unregister -- and with it the reservation
         * the preempts moved to it */
        rc = mxfs_off_tk_pr_out(t->p[1].fd, MXFS_OFF_PR_OUT_REGISTER, 0, key, 0);
        if (rc != 0)
            goto failed;
        step = 5;
        if (mxfs_off_tk_no_run_key(t->p[1].fd, also) != 1)
            goto failed;
        return 0;
    }
    /* 5: this run's key on every other path, then nothing else registered */
    for (int i = 0; i < t->n; i++) {
        if (i == 1)
            continue;
        rc = mxfs_off_tk_pr_out(t->p[i].fd, MXFS_OFF_PR_OUT_REGISTER_IGNORE, 0, 0, key);
        if (rc != 0)
            goto failed;
    }
    step = 5;
    if (mxfs_off_tk_keys_are(t->p[1].fd, key, t->n) != 1)
        goto failed;
    return 0;

failed:
    fprintf(stderr, "%s: %s: refused: the takeover stopped at step %d (rc %d); the run "
            "keys it set stay registered so that the next takeover preempts them with "
            "abort; the stopped run's mark stays, nothing has been written\n", tool, device,
            step, rc);
    mxfs_off_tk_close(t);
    return rc == -2 ? -2 : -1;
}

/*
 * THE TAKEOVER RETIRES THE STOPPED RUN'S COMMANDS, for a caller that must work
 * without a registration of its own before it takes its reservation (resize_mxfs -r:
 * its settle of stale heartbeat claims registers and drops a short-lived key of its
 * own, which this host's nexus cannot do while it holds a run key).  Steps 1-4 as
 * above with tmpkey (a run-tagged key) in place of the run's, then tmpkey let go on
 * the one path holding it, no run key left, and the preempts' unit attentions consumed
 * on every path (the settle's PR commands go through dm, which undoes a REGISTER on
 * every path when one path meets a unit attention).  Never a plain unregister of a
 * stopped run's key: that takes the key out of the table without retiring its
 * nexus's commands, and leaves a later preempt nothing to name.  0 done; -1 refused
 * or failed (printed; the stopped run's mark stays and nothing has been written).
 */
static inline int mxfs_off_takeover_retire_release(int fd, const char *tool,
                                                   const char *device, uint64_t tmpkey,
                                                   bool (*also)(uint64_t))
{
    struct mxfs_off_tk tk;
    int rc;

    rc = mxfs_off_takeover_retire(fd, tool, device, tmpkey, &tk, true, also);
    if (rc != 0)
        return -1;
    rc = mxfs_off_tk_ua_drain(&tk, tool, device);
    if (rc == 0)
        printf("%s: %s: P-TAKEOVER-RETIRED paths=%d: every nexus that could hold the "
               "stopped run's commands was preempted with abort from another path, on a "
               "target stating PA_NEXUS on every path (page 0xC9, build %s); no run key "
               "left registered\n", tool, device, tk.n,
               tk.p[0].build[0] ? tk.p[0].build : "-");
    mxfs_off_tk_close(&tk);
    fflush(stdout);
    return rc;
}

/*
 * With this run's key registered (mxfs_off_own_key = key): Write Exclusive -
 * Registrants Only under it (a preempt of the holder may already have handed it over),
 * read back, no key but this run's registered, and a target that persists PR state.
 * 0 held; -2 another initiator holds a reservation or has registered (a node mounting:
 * contention); -1 failed.  On -1/-2 this run's key is let go.  Printed.
 */
static inline int mxfs_off_resv_hold(int fd, const char *tool, const char *device,
                                     uint64_t key)
{
    uint64_t keys[MXFS_OFF_PR_MAX_KEYS], hk = 0;
    struct pr_reservation rsv;
    int n, unsupported = 0, ht = 0, rc = 0, rr;

    rr = mxfs_off_pr_read_resv(fd, &hk, &ht);
    if (rr == 0) {
        memset(&rsv, 0, sizeof(rsv));
        rsv.key = key;
        rsv.type = PR_WRITE_EXCLUSIVE_REG_ONLY;
        rc = ioctl(fd, IOC_PR_RESERVE, &rsv);
        rr = mxfs_off_pr_read_resv(fd, &hk, &ht);
    }
    if (rr != 1 || hk != key || ht != MXFS_OFF_SCSI_PR_WE_RO) {
        if (rr == 1)
            fprintf(stderr, "%s: %s: refused: the LUN's reservation is held by key "
                    "0x%016llx (type %d; this run's key 0x%016llx, RESERVE rc %d): a "
                    "node is mounting or mounted, or another offline run holds it\n",
                    tool, device, (unsigned long long)hk, ht, (unsigned long long)key,
                    rc);
        else
            fprintf(stderr, "%s: %s: refused: this run's reservation (Write Exclusive - "
                    "Registrants Only) could not be taken or read back\n", tool, device);
        if (mxfs_off_resv_drop(fd, tool, device) != 0)
            return -1;
        return rr == 1 ? -2 : -1;
    }
    /* nothing but this run registered: a node that registered since the look is
     * mounting (its RESERVE will meet this one; this run gives way) */
    n = mxfs_off_pr_read_keys(fd, keys, MXFS_OFF_PR_MAX_KEYS, &unsupported);
    if (n > 0)
        n = mxfs_off_foreign_keys(keys, n);
    if (n != 0) {
        fprintf(stderr, "%s: %s: refused: %s while this run took its reservation\n",
                tool, device, n < 0 ? "READ KEYS failed" :
                "another initiator registered (a node mounting)");
        if (mxfs_off_resv_drop(fd, tool, device) != 0)
            return -1;
        return n < 0 ? -1 : -2;
    }
    /* A target that does not persist PR state through its own restart drops this
     * reservation there, and an unregistered writer's write lands until the run's
     * next check (D-OFFLINE-RUN-RESERVATION-DROPPED-BY-THE-TARGET-UNTIL-THE-NEXT-CHECK).
     * The module will not mount on such a target; no run takes one either.
     * MXFS_OFF_RESV_PTPL_REQUIRED=0 is the control. */
    {
        const char *pq = getenv("MXFS_OFF_RESV_PTPL_REQUIRED");
        /* TEST ONLY: MXFS_OFF_TEST_PTPL_A=0 answers as a target that does not
         * persist would (the lab's target always confirms: the run's own REGISTER
         * sets APTPL last) */
        const char *pt = getenv("MXFS_OFF_TEST_PTPL_A");
        int pa = mxfs_off_pr_ptpl_active(fd);

        if (pt && !strcmp(pt, "0") && pa == 1) {
            fprintf(stderr, "%s: %s: TEST: the target's PTPL_A answered as 0 "
                    "(MXFS_OFF_TEST_PTPL_A)\n", tool, device);
            pa = 0;
        }

        if (pa != 1 && !(pq && !strcmp(pq, "0"))) {
            fprintf(stderr, "%s: %s: refused: the target %s that it keeps persistent "
                    "reservations through its own restart (REPORT CAPABILITIES PTPL_A%s), "
                    "so a restart would drop this run's reservation and let an "
                    "unregistered writer in; nothing has been written by the reservation\n",
                    tool, device, pa == 0 ? "does not confirm" : "could not be asked",
                    pa == 0 ? "=0" : " unread");
            if (mxfs_off_resv_drop(fd, tool, device) != 0)
                return -1;
            return -1;
        }
        if (pa != 1)
            printf("%s: %s: CONTROL: the target's PTPL_A %s, the run goes on "
                   "(MXFS_OFF_RESV_PTPL_REQUIRED=0)\n", tool, device,
                   pa == 0 ? "is 0" : "is unread");
    }
    printf("%s: %s: holding the LUN's reservation (Write Exclusive - Registrants Only, key "
           "0x%016llx): no initiator but this run's can write until it ends\n", tool,
           device, (unsigned long long)key);
    fflush(stdout);
    return 0;
}

/*
 * Take this run's reservation (THE RUN'S RESERVATION, above).  mine is the owner
 * record of the mark this run holds or is about to write; takeover: the mark is a
 * stopped run's, proven over, whose run keys (and those of any earlier taker that
 * stopped) are preempted, their queued tasks aborted.  This host's initiator may
 * hold one of them (the run ran here): the registration moves to this run's key.
 * Then Write Exclusive - Registrants Only under this run's key (a preempt of the
 * holder hands it over), read back, and no key but this run's registered.
 * 0 held, or none wanted; -2 another initiator holds a reservation or has
 * registered (a node mounting: contention); -1 failed.  On -1/-2 nothing of this
 * run's stays registered unless said.  Printed.
 */
static inline int mxfs_off_resv_take(int fd, const char *tool, const char *device,
                                     const struct mxfs_off_owner *mine, bool takeover)
{
    uint64_t key, keys[MXFS_OFF_PR_MAX_KEYS];
    struct pr_registration reg;
    int n, unsupported = 0, rc, have;

    if (!mxfs_off_resv_wanted(fd))
        return 0;
    key = mxfs_off_owner_key(mine);
    /* THE TAKEOVER RETIRES THE STOPPED RUN'S COMMANDS (above): every nexus preempted
     * with abort from another before this run writes; the class read again and the
     * preempts' unit attentions consumed once the reservation is read back */
    if (takeover && mxfs_off_takeover_preempt_on()) {
        struct mxfs_off_tk tk;
        uint8_t caps;

        rc = mxfs_off_takeover_retire(fd, tool, device, key, &tk, false, NULL);
        if (rc != 0)
            return rc;
        mxfs_off_own_key = key;
        mxfs_off_tolerate_run_keys = false;
        rc = mxfs_off_resv_hold(fd, tool, device, key);
        if (rc == 0) {
            caps = mxfs_off_tk_class(&tk, tool, device, "takeover-post");
            if (!(caps & MXFS_OFF_RETIRE_PA_NEXUS)) {
                fprintf(stderr, "%s: %s: refused: the target's retirement class changed "
                        "during the takeover (lines above); this run's key is let go, the "
                        "stopped run's mark stays\n", tool, device);
                rc = -1;
            } else if (mxfs_off_tk_ua_drain(&tk, tool, device) != 0) {
                rc = -1;
            }
            if (rc != 0)
                (void)mxfs_off_resv_drop(fd, tool, device);
            else
                printf("%s: %s: takeover: every nexus that could hold the stopped run's "
                       "commands was preempted with abort from another path, on a target "
                       "stating PA_NEXUS on all %d path%s (page 0xC9, build %s)\n", tool,
                       device, tk.n, tk.n == 1 ? "" : "s",
                       tk.p[0].build[0] ? tk.p[0].build : "-");
        }
        mxfs_off_tk_close(&tk);
        fflush(stdout);
        return rc;
    }
    n = mxfs_off_pr_read_keys(fd, keys, MXFS_OFF_PR_MAX_KEYS, &unsupported);
    if (n < 0) {
        fprintf(stderr, "%s: %s: refused: READ KEYS failed before this run's PR key "
                "could be registered; nothing has been written by the reservation\n",
                tool, device);
        return -1;
    }
    memset(&reg, 0, sizeof(reg));
    reg.new_key = key;
    /*
     * Already registered under this run's key (the removal of an unmarked run key,
     * mxfs_off_clear_unmarked_run_resv, registered it and made it the holder): no second
     * REGISTER.  A plain REGISTER from a nexus that holds a registration conflicts, and
     * through dm-multipath the first path's conflict makes dm roll back with an
     * unregister on every path, which drops the reservation it just took and refuses the
     * run (dm.c dm_pr_register; fresh-context review of the linger key, T1).
     */
    rc = 1;
    for (int i = 0; i < n; i++)
        if (keys[i] == key)
            rc = 0;
    if (rc)
        rc = ioctl(fd, IOC_PR_REGISTER, &reg);
    /* a takeover on the stopped run's host: its key on this host's nexus */
    for (int i = 0; rc != 0 && takeover && i < n; i++) {
        if (!mxfs_off_run_key(keys[i]) || keys[i] == key)
            continue;
        reg.old_key = keys[i];
        rc = ioctl(fd, IOC_PR_REGISTER, &reg);
    }
    have = mxfs_off_pr_key_present(fd, key);
    if (have != 1) {
        if (have < 0) {
            /* it may have been registered: let it go, verified */
            mxfs_off_own_key = key;
            if (mxfs_off_resv_drop(fd, tool, device) != 0)
                return -1;
        }
        fprintf(stderr, "%s: %s: refused: registering this run's PR key 0x%016llx failed "
                "(rc %d%s%s): this host's initiator may already hold a registration (a "
                "mount, or a key an interrupted tool left); nothing has been written by "
                "the reservation\n", tool, device, (unsigned long long)key, rc,
                rc < 0 ? ": " : "", rc < 0 ? strerror(errno) : "");
        return -1;
    }
    mxfs_off_own_key = key;
    if (takeover) {
        n = mxfs_off_pr_read_keys(fd, keys, MXFS_OFF_PR_MAX_KEYS, &unsupported);
        for (int i = 0; n > 0 && i < n; i++) {
            struct pr_preempt pre;
            bool dup = false;

            if (!mxfs_off_run_key(keys[i]) || keys[i] == key)
                continue;
            for (int j = 0; j < i; j++)
                dup |= keys[j] == keys[i];
            if (dup)
                continue;               /* one preempt removes every nexus's */
            bool aborted = true;

            rc = mxfs_off_pr_preempt_abort_sg(fd, key, keys[i], MXFS_OFF_SCSI_PR_WE_RO);
            if (rc == -2) {
                /* no SG_IO here: the block layer's, whose abort a multipath map drops */
                memset(&pre, 0, sizeof(pre));
                pre.old_key = key;
                pre.new_key = keys[i];
                pre.type = PR_WRITE_EXCLUSIVE_REG_ONLY;
                rc = ioctl(fd, IOC_PR_PREEMPT_ABORT, &pre);
                aborted = false;
            }
            if (mxfs_off_pr_key_present(fd, keys[i]) != 0) {
                fprintf(stderr, "%s: %s: refused: the stopped run's PR key 0x%016llx "
                        "could not be preempted (rc %d)\n", tool, device,
                        (unsigned long long)keys[i], rc);
                (void)mxfs_off_resv_drop(fd, tool, device);
                return -1;
            }
            printf("%s: %s: the stopped run's PR key 0x%016llx preempted (%s): its "
                   "initiator excluded\n", tool, device, (unsigned long long)keys[i],
                   aborted ? "PREEMPT AND ABORT by SCSI passthrough: its queued writes "
                   "aborted" : "the block layer's PREEMPT AND ABORT, whose abort a "
                   "multipath map does not pass on");
        }
        if (n < 0) {
            fprintf(stderr, "%s: %s: refused: READ KEYS failed in the takeover\n", tool,
                    device);
            (void)mxfs_off_resv_drop(fd, tool, device);
            return -1;
        }
        mxfs_off_tolerate_run_keys = false;
    }
    return mxfs_off_resv_hold(fd, tool, device, key);
}

/* TEST ONLY: MXFS_OFF_TEST_HOLD=<stage>:<seconds>[,<stage>:<seconds>...] pauses the
 * run once at each named stage of its claim, holding a window open for a lap to act
 * in: pretake (the claim about to be taken, nothing marked or reserved: with the
 * early take of an explicit repair or admin change, before any read a change is
 * decided from; without it (MXFS_OFF_EARLY_TAKE=0), after all of them -- the window an
 * unregistered writer's write lands in unseen), reserved (a fresh run that reserves first:
 * its reservation held, the mark not yet written -- a run stopped here leaves the unmarked
 * run key that THE RESERVATION BEFORE THE MARK's removal is for), marked (the mark just landed, the second look not yet made: what another node
 * does now is what that look meets), claimed (the claim taken -- the mark set and
 * the run's reservation held -- nothing else of the run written), midwrite (inside
 * the run's first write under the claim, after that write found the mark still this
 * run's and before it writes: a stall there is one no check of the stalled process
 * can see past), prerelease (the run's writes done, its reservation and mark still
 * held).  Unset: nothing. */
static inline void mxfs_off_test_hold(const char *tool, const char *stage)
{
    const char *s = getenv("MXFS_OFF_TEST_HOLD");
    size_t l = strlen(stage);

    while (s && *s) {
        if (strncmp(s, stage, l) == 0 && s[l] == ':') {
            fprintf(stderr, "%s: TEST HOLD at %s for %d s (MXFS_OFF_TEST_HOLD)\n", tool,
                    stage, atoi(s + l + 1));
            sleep((unsigned)atoi(s + l + 1));
            fprintf(stderr, "%s: TEST HOLD at %s over\n", tool, stage);
            return;
        }
        s = strchr(s, ',');
        if (s)
            s++;
    }
}

/* still this run's reservation?  0 yes (or none held for it); -1 gone or unread
 * (printed): the run stops with its mark kept */
static inline int mxfs_off_resv_check(int fd, const char *tool, const char *device)
{
    uint64_t hk = 0;
    int ht = 0, rr;

    if (!mxfs_off_own_key)
        return 0;
    rr = mxfs_off_pr_read_resv(fd, &hk, &ht);
    if (rr == 1 && hk == mxfs_off_own_key && ht == MXFS_OFF_SCSI_PR_WE_RO)
        return 0;
    fprintf(stderr, "%s: %s: this run's reservation is %s; stopping with the volume "
            "marked in progress\n", tool, device,
            rr < 0 ? "unreadable (READ RESERVATION failed)" :
            rr == 0 ? "gone (the target dropped it, or a PR CLEAR removed it)" :
            "held by another key now");
    return -1;
}

/*
 * argv's exit status, with what it printed in out when out is not NULL; 124 when
 * it is still running at bound_s, killed and not waited for (a command stuck in
 * the kernel never dies); -1 when it could not be started.  The command runs in a
 * process group of its own and the bound kills the whole group: drbdadm forks
 * drbdsetup, which makes the netlink request, and a child outlives its parent's
 * SIGKILL -- a disconnect killed at its bound could then complete after the tool
 * had refused and exited, leaving the link down unsaid (review F6).  A request
 * already in the kernel still completes; the caller reads the state it left.
 */
static inline int mxfs_off_run_bounded(char *const argv[], int bound_s, char *out,
                                       size_t outlen)
{
    int pfd[2] = { -1, -1 }, status;
    size_t used = 0;
    time_t end = time(NULL) + bound_s;
    pid_t pid, w;

    if (out) {
        out[0] = '\0';
        if (pipe(pfd) < 0)
            return -1;
    }
    pid = fork();
    if (pid < 0) {
        if (out) {
            close(pfd[0]);
            close(pfd[1]);
        }
        return -1;
    }
    if (pid == 0) {
        int nul = open("/dev/null", O_RDWR);

        (void)setpgid(0, 0);
        if (nul >= 0)
            dup2(nul, 0);
        if (out) {
            dup2(pfd[1], 1);
            dup2(pfd[1], 2);
            close(pfd[0]);
            close(pfd[1]);
        } else if (nul >= 0) {
            dup2(nul, 1);
            dup2(nul, 2);
        }
        execvp(argv[0], argv);
        _exit(127);
    }
    /* the parent sets it too, so the group exists whichever runs first */
    (void)setpgid(pid, pid);
    if (out) {
        close(pfd[1]);
        while (used < outlen - 1) {
            struct pollfd p = { .fd = pfd[0], .events = POLLIN };
            int left = (int)(end - time(NULL));
            ssize_t n;

            if (left <= 0 || poll(&p, 1, left * 1000) <= 0)
                break;
            n = read(pfd[0], out + used, outlen - 1 - used);
            if (n <= 0)
                break;
            used += (size_t)n;
        }
        out[used] = '\0';
        close(pfd[0]);
    }
    for (;;) {
        w = waitpid(pid, &status, WNOHANG);
        if (w == pid)
            return WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
        if (w < 0)
            return -1;
        if (time(NULL) >= end) {
            if (kill(-pid, SIGKILL) != 0)
                kill(pid, SIGKILL);
            return 124;
        }
        usleep(100000);
    }
}

static inline void mxfs_off_trim_end(char *s)
{
    size_t n = strlen(s);

    while (n && (s[n - 1] == '\n' || s[n - 1] == '\r' || s[n - 1] == ' '))
        s[--n] = '\0';
}

/* one drbdadm command is bounded by DRBD's own state-change timeout (6 s) and its
 * retries; a connection is retried every connect-int (10 s) */
#define MXFS_OFF_DRBD_CMD_S      30
#define MXFS_OFF_DRBD_CONNECT_S  30

/* `drbdadm <what> <res>`, trimmed; "" when drbdadm fails (a resource that is down) */
static inline void mxfs_off_drbd_query(const char *what, const char *res, char *out,
                                       size_t len)
{
    char *argv[] = { "drbdadm", (char *)what, (char *)res, NULL };

    if (mxfs_off_run_bounded(argv, MXFS_OFF_DRBD_CMD_S, out, len) != 0)
        out[0] = '\0';
    mxfs_off_trim_end(out);
}

/* The DRBD resource whose device is rdev: 0 named in res, -1 none drbdadm knows */
static inline int mxfs_off_drbd_resource_of(dev_t rdev, char *res, size_t len)
{
    char names[4096], dev[PATH_MAX], *tok, *save = NULL;
    char *argv[] = { "drbdadm", "sh-resources", NULL };
    struct stat st;

    res[0] = '\0';
    if (mxfs_off_run_bounded(argv, MXFS_OFF_DRBD_CMD_S, names, sizeof(names)) != 0)
        return -1;
    for (tok = strtok_r(names, " \t\n", &save); tok; tok = strtok_r(NULL, " \t\n", &save)) {
        mxfs_off_drbd_query("sh-dev", tok, dev, sizeof(dev));
        if (dev[0] && !stat(dev, &st) && S_ISBLK(st.st_mode) && st.st_rdev == rdev) {
            snprintf(res, len, "%s", tok);
            return 0;
        }
    }
    return -1;
}

/* does this run fence a DRBD link?  Any DRBD replica, unless MXFS_OFF_DRBD_FENCE=0
 * (the control: the looks alone, as before) */
static inline bool mxfs_off_drbd_fence_wanted(int fd)
{
    const char *s = getenv("MXFS_OFF_DRBD_FENCE");

    if (s && !strcmp(s, "0"))
        return false;
    return mxfs_off_is_blkdev && mxfs_off_drbd_minor(fd) >= 0;
}

/* a resync whose out-of-sync count does not fall for this long is not one */
#define MXFS_OFF_DRBD_STALL_S    30

/* minor's out-of-sync KiB (the oos: field on the line after its own in DRBD 8.4's
 * /proc/drbd), or -1 */
static inline long mxfs_off_drbd_oos(int minor)
{
    return mxfs_off_drbd_counter(minor, "oos:");
}

/* how far mxfs_off_drbd_reconnect waits */
#define MXFS_OFF_DRBD_LINKED  1     /* Connected or resyncing: the peer no longer Outdated */
#define MXFS_OFF_DRBD_SYNCED  2     /* Connected with the resync finished */

static inline bool mxfs_off_drbd_cs_syncing(const char *cs)
{
    return !strncmp(cs, "Sync", 4) || !strncmp(cs, "PausedSync", 10) ||
           !strncmp(cs, "StartingSync", 12) || !strcmp(cs, "WFBitMapS") ||
           !strcmp(cs, "WFBitMapT") || !strcmp(cs, "WFSyncUUID");
}

/*
 * drbdadm connect on res, then wait up to MXFS_OFF_DRBD_CONNECT_S for the link
 * (want MXFS_OFF_DRBD_LINKED: Connected, or a resync begun, which makes the peer
 * SyncTarget instead of Outdated and lets it be promoted again), or for the resync
 * of this replica's writes to finish (MXFS_OFF_DRBD_SYNCED), as long as it keeps
 * moving (MXFS_OFF_DRBD_STALL_S).  0 when it got there; otherwise -1, or drbdadm's
 * status when the connect itself failed.  cs gets the last connection state read
 * (WFConnection: this side waits for a peer that is away).
 */
static inline int mxfs_off_drbd_reconnect(int minor, const char *res, int want,
                                          char *cs, char *out, size_t outlen)
{
    char ro[128], ds[64], proto[8];
    char *argv[] = { "drbdadm", "connect", (char *)res, NULL };
    time_t end;
    long oos, last_oos = -1;
    int rc;

    rc = mxfs_off_run_bounded(argv, MXFS_OFF_DRBD_CMD_S, out, outlen);
    mxfs_off_trim_end(out);
    end = time(NULL) + MXFS_OFF_DRBD_CONNECT_S;
    for (;;) {
        if (mxfs_off_drbd_line(minor, cs, ro, ds, proto) == 0) {
            if (!strcmp(cs, "Connected"))
                return 0;
            if (mxfs_off_drbd_cs_syncing(cs)) {
                if (want == MXFS_OFF_DRBD_LINKED)
                    return 0;
                /* the wait goes on while the out-of-sync count falls */
                oos = mxfs_off_drbd_oos(minor);
                if (oos >= 0 && (last_oos < 0 || oos < last_oos)) {
                    last_oos = oos;
                    end = time(NULL) + MXFS_OFF_DRBD_STALL_S;
                }
            }
        }
        if (time(NULL) >= end)
            return rc == 0 ? -1 : rc;
        usleep(250000);
    }
}

/* a read-only drbdadm or nft command reads a config file, a table or a device's
 * identifiers and answers in milliseconds; 5 s is five-fold room on a loaded host (a
 * state change has MXFS_OFF_DRBD_CMD_S) */
#define MXFS_OFF_DRBD_QUERY_S    5

/* connection states a link passes through on its way to Connected, StandAlone or
 * WFConnection: never an end state to judge (review F11) */
static inline bool mxfs_off_drbd_cs_transient(const char *cs)
{
    static const char *const t[] = {
        "Disconnecting", "Unconnected", "WFReportParams", "NetworkFailure",
        "BrokenPipe", "Timeout", "TearDown", "ProtocolError", NULL
    };

    for (int i = 0; t[i]; i++)
        if (!strcmp(cs, t[i]))
            return true;
    return false;
}

/* minor's connection state once it leaves the transient states, read for up to
 * bound_s; cs gets the last state read ("" when the minor is not described) */
static inline void mxfs_off_drbd_settle(int minor, int bound_s, char *cs)
{
    char ro[128], ds[64], proto[8];
    time_t end = time(NULL) + bound_s;

    for (;;) {
        if (mxfs_off_drbd_line(minor, cs, ro, ds, proto) < 0)
            cs[0] = '\0';
        if (!mxfs_off_drbd_cs_transient(cs) || time(NULL) >= end)
            return;
        usleep(250000);
    }
}

/* the block and the record of the run fence (THE DRBD RUN FENCE, above) are taken:
 * MXFS_OFF_DRBD_FENCE_BLOCK=0 is the control, the disconnect alone as lapq_rfv1 and
 * lapq_rfv2 measured it */
static inline bool mxfs_off_drbd_block_wanted(void)
{
    const char *s = getenv("MXFS_OFF_DRBD_FENCE_BLOCK");

    return !(s && !strcmp(s, "0"));
}

#define MXFS_OFF_DRBD_STATE_DIR  "/var/lib/mxfs"

/* the nft table of res's block: "mxfs_runfence_" and res, any character but a letter,
 * a digit or '_' made '_' (mxfs-drbd@'s own isolation is the table mxfs_fence_<res>,
 * which this one never touches) */
static inline void mxfs_off_drbd_table(const char *res, char *out, size_t len)
{
    size_t n = (size_t)snprintf(out, len, "mxfs_runfence_");

    for (const char *p = res; *p && n + 1 < len; p++)
        out[n++] = (isalnum((unsigned char)*p) || *p == '_') ? *p : '_';
    out[n < len ? n : len - 1] = '\0';
}

/* the record's path for res; false when res cannot name a file (a '/' in it) */
static inline bool mxfs_off_drbd_rec_path(const char *res, char *out, size_t len)
{
    if (!res[0] || strchr(res, '/'))
        return false;
    snprintf(out, len, "%s/drbd-runfence.%s", MXFS_OFF_DRBD_STATE_DIR, res);
    return true;
}

/* a run fence's record, as /var/lib/mxfs/drbd-runfence.<res> holds it */
struct mxfs_off_drbd_rec {
    char res[128];
    int  minor;
    char tool[32];
    char device[256];
    char peer[64];
    int  lport, pport;          /* this host's and the peer's DRBD ports */
    struct mxfs_off_owner owner;
    bool owner_ok;              /* the owner record was read whole */
};

/* this process as an owner record, as the claim's mark names its run (host, boot,
 * PID namespace, pid and start time); the tool code and token are not used here */
static inline void mxfs_off_drbd_owner_fill(struct mxfs_off_owner *o)
{
    char hn[64] = "";

    memset(o, 0, sizeof(*o));
    memcpy(o->magic, MXFS_OFF_OWNER_MAGIC, 8);
    o->pid = (uint32_t)getpid();
    o->when = (uint64_t)time(NULL);
    gethostname(hn, sizeof(hn) - 1);
    memcpy(o->host, hn, sizeof(o->host));
    mxfs_off_owner_start_put(o);
    mxfs_off_host_uuid(o->host_uuid);
    o->pidns = mxfs_off_pidns();
    mxfs_off_boot_id(o->boot);
}

/* fsync a directory, so a rename or unlink in it is durable */
static inline int mxfs_off_fsync_dir(const char *dir)
{
    int dfd = open(dir, O_RDONLY | O_DIRECTORY | O_CLOEXEC), rc;

    if (dfd < 0)
        return -1;
    rc = fsync(dfd);
    close(dfd);
    return rc;
}

/* write rec durably: a temporary file fsynced, renamed over the record, the directory
 * fsynced.  0 written; -1 not (errno) */
static inline int mxfs_off_drbd_rec_write(const struct mxfs_off_drbd_rec *r)
{
    char path[PATH_MAX], tmp[PATH_MAX + 8], buf[2048], hex[2 * sizeof(r->owner) + 1];
    const uint8_t *ob = (const uint8_t *)&r->owner;
    uint8_t boot[16];
    int fd, n;
    ssize_t w;

    if (!mxfs_off_drbd_rec_path(r->res, path, sizeof(path))) {
        errno = EINVAL;
        return -1;
    }
    if (mkdir(MXFS_OFF_DRBD_STATE_DIR, 0755) != 0 && errno != EEXIST)
        return -1;
    for (size_t i = 0; i < sizeof(r->owner); i++)
        snprintf(hex + 2 * i, 3, "%02x", ob[i]);
    memcpy(boot, r->owner.boot, 16);
    n = snprintf(buf, sizeof(buf),
                 "# an offline MeshXFS run holds DRBD resource %s's link down (the run's\n"
                 "# DRBD fence, tools/mxfs_offline.h); the run lifts it when it ends, and a\n"
                 "# takeover of a stopped run (chk_mxfs -y -r, mkfs_mxfs -f, resize_mxfs -r)\n"
                 "# lifts a stopped run's.  mxfs-drbd@ leaves the resource alone meanwhile.\n"
                 "res=%s\nminor=%d\ntool=%s\ndevice=%s\npeer=%s\nports=%d,%d\npid=%u\n"
                 "boot=%02x%02x%02x%02x%02x%02x%02x%02x%02x%02x%02x%02x%02x%02x%02x%02x\n"
                 "owner=%s\n",
                 r->res, r->res, r->minor, r->tool, r->device, r->peer, r->lport, r->pport,
                 r->owner.pid, boot[0], boot[1], boot[2], boot[3], boot[4], boot[5], boot[6],
                 boot[7], boot[8], boot[9], boot[10], boot[11], boot[12], boot[13], boot[14],
                 boot[15], hex);
    if (n < 0 || (size_t)n >= sizeof(buf)) {
        errno = ENAMETOOLONG;
        return -1;
    }
    snprintf(tmp, sizeof(tmp), "%s.tmp", path);
    fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (fd < 0)
        return -1;
    w = write(fd, buf, (size_t)n);
    if (w != n || fsync(fd) != 0) {
        int e = w != n && w >= 0 ? EIO : errno;

        close(fd);
        unlink(tmp);
        errno = e;
        return -1;
    }
    close(fd);
    if (rename(tmp, path) != 0) {
        int e = errno;

        unlink(tmp);
        errno = e;
        return -1;
    }
    return mxfs_off_fsync_dir(MXFS_OFF_DRBD_STATE_DIR);
}

/* res's record: 0 read into r, 1 none, -1 one that cannot be read (printed by the
 * caller: an unreadable record is never taken as absent) */
static inline int mxfs_off_drbd_rec_read(const char *res, struct mxfs_off_drbd_rec *r)
{
    char path[PATH_MAX], line[1024];
    FILE *f;
    bool any = false;

    memset(r, 0, sizeof(*r));
    r->minor = -1;
    if (!mxfs_off_drbd_rec_path(res, path, sizeof(path)))
        return -1;
    f = fopen(path, "re");
    if (!f)
        return errno == ENOENT ? 1 : -1;
    while (fgets(line, sizeof(line), f)) {
        char *v = strchr(line, '=');

        if (line[0] == '#' || !v)
            continue;
        *v++ = '\0';
        mxfs_off_trim_end(v);
        any = true;
        if (!strcmp(line, "res"))
            snprintf(r->res, sizeof(r->res), "%s", v);
        else if (!strcmp(line, "minor"))
            r->minor = atoi(v);
        else if (!strcmp(line, "tool"))
            snprintf(r->tool, sizeof(r->tool), "%s", v);
        else if (!strcmp(line, "device"))
            snprintf(r->device, sizeof(r->device), "%s", v);
        else if (!strcmp(line, "peer"))
            snprintf(r->peer, sizeof(r->peer), "%s", v);
        else if (!strcmp(line, "ports"))
            (void)sscanf(v, "%d,%d", &r->lport, &r->pport);
        else if (!strcmp(line, "owner") && strlen(v) == 2 * sizeof(r->owner)) {
            uint8_t *ob = (uint8_t *)&r->owner;
            size_t i;

            for (i = 0; i < sizeof(r->owner); i++) {
                unsigned int b;

                if (sscanf(v + 2 * i, "%2x", &b) != 1)
                    break;
                ob[i] = (uint8_t)b;
            }
            r->owner_ok = i == sizeof(r->owner) &&
                          !memcmp(r->owner.magic, MXFS_OFF_OWNER_MAGIC, 8);
        }
    }
    fclose(f);
    return any && !strcmp(r->res, res) ? 0 : -1;
}

/* res's record removed, durably.  0 gone (or never there); -1 not */
static inline int mxfs_off_drbd_rec_remove(const char *res)
{
    char path[PATH_MAX];

    if (!mxfs_off_drbd_rec_path(res, path, sizeof(path)))
        return -1;
    if (unlink(path) != 0 && errno != ENOENT)
        return -1;
    return mxfs_off_fsync_dir(MXFS_OFF_DRBD_STATE_DIR) == 0 || errno == ENOENT ? 0 : -1;
}

/*
 * res's endpoints from `drbdadm dump res`: exactly two "on <host> { ... address [ipv4]
 * A.B.C.D:PORT; ... }" sections, one of them this host's (its nodename, as DRBD itself
 * matches it).  Braces are counted, so an address after a nested volume section is
 * still its host's.  0 found (peer's address, both ports); -1 not (why says what)
 */
static inline int mxfs_off_drbd_endpoints(const char *res, char *peer, size_t plen,
                                          int *lport, int *pport, char *why, size_t wlen)
{
    static char out[32768];
    char *argv[] = { "drbdadm", "dump", (char *)res, NULL };
    char hn[256] = "", hosts[2][256], addrs[2][64], cur[256] = "", *line, *save = NULL;
    int ports[2] = { 0, 0 }, n = 0, depth = 0, on_depth = -1, me = -1;

    peer[0] = '\0';
    if (mxfs_off_run_bounded(argv, MXFS_OFF_DRBD_QUERY_S, out, sizeof(out)) != 0) {
        snprintf(why, wlen, "'drbdadm dump %s' failed", res);
        return -1;
    }
    gethostname(hn, sizeof(hn) - 1);
    for (line = strtok_r(out, "\n", &save); line; line = strtok_r(NULL, "\n", &save)) {
        int opens = 0, closes = 0;

        while (*line == ' ' || *line == '\t')
            line++;
        if (line[0] == '#')
            continue;
        for (const char *p = line; *p; p++) {
            opens += *p == '{';
            closes += *p == '}';
        }
        if (!strncmp(line, "on ", 3) && opens == 1 && closes == 0 && !cur[0]) {
            size_t k = 0;
            const char *p = line + 3;

            while (*p == ' ')
                p++;
            while (*p && *p != ' ' && *p != '{' && k + 1 < sizeof(cur))
                cur[k++] = *p++;
            cur[k] = '\0';
            on_depth = depth;
        } else if (cur[0] && !strncmp(line, "address", 7)) {
            char a[64];
            int p, got;
            const char *q = line + 7;

            while (*q == ' ' || *q == '\t')
                q++;
            if (!strncmp(q, "ipv4", 4))
                q += 4;
            while (*q == ' ' || *q == '\t')
                q++;
            got = sscanf(q, "%63[0-9.]:%d", a, &p);
            if (got != 2 || n >= 2) {
                snprintf(why, wlen, "'drbdadm dump %s' names %s: not two IPv4 endpoints",
                         res, got != 2 ? "an address that is not IPv4" : "more than two hosts");
                return -1;
            }
            snprintf(hosts[n], sizeof(hosts[n]), "%s", cur);
            snprintf(addrs[n], sizeof(addrs[n]), "%s", a);
            ports[n] = p;
            if (!strcmp(cur, hn))
                me = me < 0 ? n : 2;
            n++;
        }
        depth += opens - closes;
        if (cur[0] && depth <= on_depth)
            cur[0] = '\0';
    }
    if (n != 2 || me < 0 || me > 1) {
        snprintf(why, wlen, "'drbdadm dump %s' does not name exactly two IPv4 endpoints with "
                 "this host (%s) as one of them", res, hn);
        return -1;
    }
    snprintf(peer, plen, "%s", addrs[1 - me]);
    *lport = ports[me];
    *pport = ports[1 - me];
    return 0;
}

/* put in res's block: every TCP packet to or from peer on either DRBD port dropped
 * (this host's port carries the peer's connections in, the peer's ours out).  0 in;
 * -1 not (nft's answer in out) */
static inline int mxfs_off_drbd_block(const char *res, const char *peer, int lport,
                                      int pport, char *out, size_t outlen)
{
    char table[192], path[PATH_MAX], ports[64], rules[2048];
    char *add[] = { "nft", "-f", path, NULL };
    char *list[] = { "nft", "list", "table", "inet", table, NULL };
    int fd, n, rc;

    mxfs_off_drbd_table(res, table, sizeof(table));
    if (lport == pport)
        snprintf(ports, sizeof(ports), "%d", lport);
    else
        snprintf(ports, sizeof(ports), "{ %d, %d }", lport, pport);
    n = snprintf(rules, sizeof(rules),
                 "table inet %s {\n"
                 "  chain input {\n"
                 "    type filter hook input priority -300; policy accept;\n"
                 "    ip saddr %s tcp sport %s drop\n"
                 "    ip saddr %s tcp dport %s drop\n"
                 "  }\n"
                 "  chain output {\n"
                 "    type filter hook output priority -300; policy accept;\n"
                 "    ip daddr %s tcp dport %s drop\n"
                 "    ip daddr %s tcp sport %s drop\n"
                 "  }\n"
                 "}\n", table, peer, ports, peer, ports, peer, ports, peer, ports);
    if (n < 0 || (size_t)n >= sizeof(rules))
        return -1;
    snprintf(path, sizeof(path), "%s/drbd-runfence.%s.nft", MXFS_OFF_DRBD_STATE_DIR, res);
    fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
    if (fd < 0)
        return -1;
    if (write(fd, rules, (size_t)n) != n) {
        close(fd);
        unlink(path);
        return -1;
    }
    close(fd);
    rc = mxfs_off_run_bounded(add, MXFS_OFF_DRBD_QUERY_S, out, outlen);
    mxfs_off_trim_end(out);
    unlink(path);
    if (rc != 0)
        return -1;
    /* in only if nft lists it */
    return mxfs_off_run_bounded(list, MXFS_OFF_DRBD_QUERY_S, NULL, 0) == 0 ? 0 : -1;
}

/* res's block taken out.  0 out (or never in); -1 still listed */
static inline int mxfs_off_drbd_unblock(const char *res)
{
    char table[192];
    char *del[] = { "nft", "delete", "table", "inet", table, NULL };
    char *list[] = { "nft", "list", "table", "inet", table, NULL };

    mxfs_off_drbd_table(res, table, sizeof(table));
    if (mxfs_off_run_bounded(list, MXFS_OFF_DRBD_QUERY_S, NULL, 0) != 0)
        return 0;
    (void)mxfs_off_run_bounded(del, MXFS_OFF_DRBD_QUERY_S, NULL, 0);
    return mxfs_off_run_bounded(list, MXFS_OFF_DRBD_QUERY_S, NULL, 0) != 0 ? 0 : -1;
}

/* res's generation identifiers (`drbdadm get-gi res`: current, bitmap and the two
 * history UUIDs, the flags after them dropped), into out; "" when unread.  A
 * handshake's resync rotates them (drbd_gen_and_send_sync_uuid; a peer's data lost
 * rotates the current one), so a fence undone and made again between two checks
 * leaves them changed */
static inline void mxfs_off_drbd_gi(const char *res, char *out, size_t len)
{
    char buf[512], *p;
    char *argv[] = { "drbdadm", "get-gi", (char *)res, NULL };
    int fields = 0;

    out[0] = '\0';
    if (mxfs_off_run_bounded(argv, MXFS_OFF_DRBD_QUERY_S, buf, sizeof(buf)) != 0)
        return;
    mxfs_off_trim_end(buf);
    for (p = buf; *p; p++) {
        if (*p == ':' && ++fields == 4)
            break;
        if (!isxdigit((unsigned char)*p) && *p != ':')
            return;                 /* not the identifiers: unread */
    }
    if (fields < 3)
        return;
    *p = '\0';
    /* four 64-bit identifiers and three colons are 67 characters: anything longer
     * than out is not them, and stays unread */
    if (strlen(buf) >= len)
        return;
    memcpy(out, buf, strlen(buf) + 1);
}

/* is the owner of a fence record a run that is over -- an earlier boot of this host,
 * or this boot with its process gone (the proof a mark's owner gets)?  1 over, 0
 * running, -1 cannot be told from here */
static inline int mxfs_off_drbd_rec_owner_over(const struct mxfs_off_drbd_rec *r)
{
    int st;

    if (!r->owner_ok)
        return -1;
    st = mxfs_off_owner_state(&r->owner, false);
    return st > 0 ? 1 : st == MXFS_OFF_OWNER_RUNNING ? 0 : -1;
}

/*
 * Take this run's DRBD fence (THE DRBD RUN FENCE, above), after the first look has
 * shown the link Connected on protocol C, this replica Primary, the peer Secondary
 * and both disks UpToDate.
 *
 * `keep`: a run's mark stands on the volume whatever this call achieves -- a
 * takeover's (the stopped run's mark, whose fence the takeover lifted so its look
 * could see the peer), or the stopped run's fence made again after a takeover's look
 * refused.  A failure then never puts the link back: whatever down it reached is
 * kept, blocked whenever the link is StandAlone (a disconnect from a resync leaves
 * the peer Inconsistent, not Outdated: not promoted without --force, but a connect
 * would finish the resync and make it promotable), and the record stays, naming this
 * run, for the next takeover to lift once this run is over (review F13).  A record
 * that cannot be written does not stop it: the link goes down unblocked.
 *
 * Without `keep` the state is read again right before the disconnect: a peer that
 * detached, or fell out of sync, since the look records nothing of the outdate the
 * fence makes (review F9); what is left of that window is drbdadm's own exec.
 *
 * 0 held, or none wanted; -1 not (printed), with the link put back if this call took
 * it down and no mark stands.
 */
static inline int mxfs_off_drbd_fence_take(int fd, const char *tool, const char *device,
                                           bool keep)
{
    char out[1024], nout[512] = "", cs[64] = "", ro[128] = "", ds[64] = "", proto[8] = "";
    char cs2[64] = "", why[512];
    char *argv[] = { "drbdadm", "disconnect", mxfs_off_drbd_res, NULL };
    struct mxfs_off_drbd_rec r;
    struct stat st;
    bool block = mxfs_off_drbd_block_wanted();
    bool blocked = false, recorded = false;
    bool degraded = false;      /* keep: the block or the record could not be had */
    const char *pd;
    int minor, rc;

    memset(&r, 0, sizeof(r));
    if (mxfs_off_drbd_fenced || !mxfs_off_drbd_fence_wanted(fd))
        return 0;
    minor = mxfs_off_drbd_minor(fd);
    if (fstat(fd, &st) < 0 ||
        mxfs_off_drbd_resource_of(st.st_rdev, mxfs_off_drbd_res,
                                  sizeof(mxfs_off_drbd_res)) < 0) {
        /* a run whose mark stands goes on with the name its takeover's lift just used:
         * refusing here would leave the link up over the stopped run's mark (re-review
         * 2, F13 path 3) */
        if (keep && mxfs_off_drbd_res_lifted[0]) {
            snprintf(mxfs_off_drbd_res, sizeof(mxfs_off_drbd_res), "%s",
                     mxfs_off_drbd_res_lifted);
            fprintf(stderr, "%s: %s: drbdadm names no resource for drbd%d now; using %s, the "
                    "resource the takeover's lift used\n", tool, device, minor,
                    mxfs_off_drbd_res);
            degraded = true;
        } else {
            fprintf(stderr, "%s: %s: refused: no DRBD resource drbdadm knows names drbd%d, so "
                    "the replication link cannot be taken down for the run and the peer "
                    "could be promoted beside it; nothing has been written\n", tool, device,
                    minor);
            return -1;
        }
    }
    if (block) {
        /* a record there already is another run's fence on this resource, running or
         * stopped: a stopped run's is lifted by its takeover (or, the volume unmarked,
         * by the next run's look: mxfs_off_drbd_fence_inherit), never taken over here.
         * A run whose mark stands goes on whatever the record says -- its takeover's
         * lift proved the stopped run over, and a record that lift could not remove is
         * that run's -- and writes its own over it, or none when it is unreadable */
        rc = mxfs_off_drbd_rec_read(mxfs_off_drbd_res, &r);
        if (keep && rc != 1) {
            fprintf(stderr, "%s: %s: %s/drbd-runfence.%s %s; the link is taken down for the "
                    "run's mark %s\n", tool, device, MXFS_OFF_DRBD_STATE_DIR,
                    mxfs_off_drbd_res, rc < 0 ? "cannot be read" : "is still there",
                    rc < 0 ? "without the block or the record" : "and the record rewritten");
            if (rc < 0) {
                block = false;
                degraded = true;
            }
            rc = 1;
        }
        if (rc != 1) {
            if (rc < 0)
                fprintf(stderr, "%s: %s: refused: %s/drbd-runfence.%s cannot be read, so "
                        "whether another offline run holds resource %s's link down cannot "
                        "be told; nothing has been written\n", tool, device,
                        MXFS_OFF_DRBD_STATE_DIR, mxfs_off_drbd_res, mxfs_off_drbd_res);
            else
                fprintf(stderr, "%s: %s: refused: %s/drbd-runfence.%s names another offline "
                        "run's DRBD fence on this resource (%s pid %u on %s), %s; nothing "
                        "has been written\n", tool, device, MXFS_OFF_DRBD_STATE_DIR,
                        mxfs_off_drbd_res, r.tool, r.owner.pid, r.device,
                        mxfs_off_drbd_rec_owner_over(&r) == 0 ? "RUNNING" :
                        "stopped: its takeover lifts it");
            return -1;
        }
        memset(&r, 0, sizeof(r));
        snprintf(r.res, sizeof(r.res), "%s", mxfs_off_drbd_res);
        r.minor = minor;
        snprintf(r.tool, sizeof(r.tool), "%s", tool);
        snprintf(r.device, sizeof(r.device), "%s", device);
        if (mxfs_off_drbd_endpoints(mxfs_off_drbd_res, r.peer, sizeof(r.peer), &r.lport,
                                    &r.pport, why, sizeof(why)) != 0) {
            if (!keep) {
                fprintf(stderr, "%s: %s: refused: %s, so the run fence's block of the peer "
                        "cannot be made; nothing has been written\n", tool, device, why);
                return -1;
            }
            fprintf(stderr, "%s: %s: %s, so the peer cannot be blocked: the link is taken "
                    "down for the run's mark without the block or the record\n", tool,
                    device, why);
            block = false;
            degraded = true;
        } else {
            mxfs_off_drbd_owner_fill(&r.owner);
            r.owner_ok = true;
            if (mxfs_off_drbd_rec_write(&r) != 0) {
                if (!keep) {
                    fprintf(stderr, "%s: %s: refused: the run fence's record "
                            "%s/drbd-runfence.%s could not be written (%s); nothing has been "
                            "written\n", tool, device, MXFS_OFF_DRBD_STATE_DIR,
                            mxfs_off_drbd_res, strerror(errno));
                    return -1;
                }
                fprintf(stderr, "%s: %s: the run fence's record %s/drbd-runfence.%s could not "
                        "be written (%s): the link is taken down for the run's mark without "
                        "the block or the record\n", tool, device, MXFS_OFF_DRBD_STATE_DIR,
                        mxfs_off_drbd_res, strerror(errno));
                block = false;
                degraded = true;
            } else {
                recorded = true;
            }
        }
    }
    /* the state again right before the disconnect: the look's reading holds only
     * until something changes, and a peer that detached or fell out of sync since
     * records nothing of the outdate (review F9).  A run whose mark stands fences
     * whatever it finds */
    if (keep && (mxfs_off_drbd_line(minor, cs, ro, ds, proto) < 0 ||
                 strcmp(ds, "UpToDate/UpToDate") != 0))
        /* fenced anyway -- the link down is better than up over the stopped run's mark --
         * but a peer that is not in sync with this replica records nothing of the
         * outdate (re-review 2, F9) */
        fprintf(stderr, "%s: %s: drbd%d reads cs:%s ro:%s ds:%s before the takeover's "
                "fence: a peer disk that is not UpToDate records nothing of the outdate; "
                "keep the peer Secondary until a takeover finishes\n", tool, device, minor,
                cs, ro, ds);
    if (!keep && (mxfs_off_drbd_line(minor, cs, ro, ds, proto) < 0 ||
                  strcmp(cs, "Connected") != 0 || strcmp(ro, "Primary/Secondary") != 0 ||
                  strcmp(ds, "UpToDate/UpToDate") != 0)) {
        fprintf(stderr, "%s: %s: refused: drbd%d now reads cs:%s ro:%s ds:%s, no longer "
                "Connected with the peer Secondary and both disks UpToDate as the look saw "
                "it: the run fence would not outdate a peer that is not in sync with this "
                "replica; nothing has been written\n", tool, device, minor, cs, ro, ds);
        if (recorded)
            (void)mxfs_off_drbd_rec_remove(mxfs_off_drbd_res);
        return -1;
    }
    rc = mxfs_off_run_bounded(argv, MXFS_OFF_DRBD_CMD_S, out, sizeof(out));
    mxfs_off_trim_end(out);
    /* killed at its bound, the request may still finish in the kernel: it is judged by
     * the state it settles in, never by one read (review F6) */
    if (rc == 124)
        mxfs_off_drbd_settle(minor, MXFS_OFF_DRBD_CMD_S, cs2);
    /* the block goes in only once the disconnect is done: before it the disconnect's
     * own state change could not reach the peer */
    if (block && (rc == 0 || rc == 124) && mxfs_off_drbd_fence_holds(minor))
        blocked = mxfs_off_drbd_block(mxfs_off_drbd_res, r.peer, r.lport, r.pport, nout,
                                      sizeof(nout)) == 0;
    /* the state read again with the block in: a connect made between the disconnect
     * and the block shows here */
    if ((rc == 0 || rc == 124) && (blocked || !block) && mxfs_off_drbd_fence_holds(minor)) {
        if (degraded) {
            /* the takeover does not write behind a link that is down but neither blocked
             * nor recorded: a reconnect from this host would undo it unseen until the next
             * check (re-review 2).  The link stays down over the stopped run's mark */
            fprintf(stderr, "%s: %s: the link is down for the run's mark (drbd%d StandAlone, "
                    "the peer's disk Outdated), but without the block or the record the "
                    "takeover does not write: fix what is printed above and run it again.  "
                    "Do not connect resource %s meanwhile; nothing has been written\n", tool,
                    device, minor, mxfs_off_drbd_res);
            return -1;
        }
        mxfs_off_drbd_fenced = true;
        mxfs_off_drbd_nr0 = mxfs_off_drbd_counter(minor, "nr:");
        mxfs_off_drbd_gi(mxfs_off_drbd_res, mxfs_off_drbd_gi0, sizeof(mxfs_off_drbd_gi0));
        printf("  DRBD: resource %s's link taken down for the run (drbd%d StandAlone, "
               "the peer's disk Outdated): no peer write can reach this replica, and the "
               "peer is not promoted without --force until the run reconnects it\n",
               mxfs_off_drbd_res, minor);
        if (block)
            printf("  DRBD: the peer %s blocked on ports %d/%d for the run (nft table inet "
                   "mxfs_runfence_*), and %s/drbd-runfence.%s names it: a connect on this "
                   "host completes no handshake, and mxfs-drbd@ leaves %s alone (nr:%ld, "
                   "generation %s)\n", r.peer, r.lport, r.pport, MXFS_OFF_DRBD_STATE_DIR,
                   mxfs_off_drbd_res, mxfs_off_drbd_res, mxfs_off_drbd_nr0,
                   mxfs_off_drbd_gi0[0] ? mxfs_off_drbd_gi0 : "unread");
        fflush(stdout);
        return 0;
    }
    (void)mxfs_off_drbd_line(minor, cs, ro, ds, proto);
    pd = strchr(ds, '/');
    pd = pd ? pd + 1 : "?";
    if (keep) {
        /* a mark stands: nothing is put back, and a StandAlone link is blocked whatever
         * the peer's disk reads.  The record (when written) stays, naming this run */
        if (block && !blocked && !strcmp(cs, "StandAlone"))
            blocked = mxfs_off_drbd_block(mxfs_off_drbd_res, r.peer, r.lport, r.pport, nout,
                                          sizeof(nout)) == 0;
        fprintf(stderr, "%s: %s: the DRBD fence over the run's mark on %s was not completed "
                "(drbdadm disconnect %s (rc %d%s%s); drbd%d cs:%s ro:%s ds:%s): %s\n", tool,
                device, mxfs_off_drbd_res, rc == 0 ? "went through" : rc == 124 ?
                "was killed at its bound" : "failed", rc, out[0] ? ": " : "", out, minor,
                cs, ro, ds,
                !strcmp(cs, "StandAlone") ?
                    (blocked && (!strcmp(pd, "Outdated") || !strcmp(pd, "Inconsistent")) ?
                         "the link is kept down and the peer blocked, the record kept: the "
                         "peer cannot connect, and is not promoted without --force while its "
                         "disk is not UpToDate" :
                     blocked ? "the link is kept down and the peer blocked, the record kept, "
                               "but this node cannot see the peer's disk refuse a promotion: "
                               "keep the peer Secondary until a takeover finishes" :
                     "the link is kept down, but the peer is not blocked: do not connect "
                     "the resource, and keep the peer Secondary, until a takeover finishes") :
                mxfs_off_drbd_cs_transient(cs) ?
                    "the disconnect may still complete, leaving the link down unblocked: do "
                    "not connect the resource, and keep the peer Secondary, until a takeover "
                    "finishes" :
                    "the link is UP: the peer can be promoted and write onto the volume the "
                    "stopped run left -- keep it Secondary until a takeover finishes");
        return -1;
    }
    if (mxfs_off_drbd_cs_transient(cs)) {
        /* the disconnect did not settle in its bound (a stalled backing disk holds DRBD's
         * receiver): it may still complete after this run has gone, leaving the link
         * StandAlone with the peer Outdated (review F6).  Nothing is put back on a link
         * still on its way down */
        fprintf(stderr, "%s: %s: refused: drbdadm disconnect %s did not settle within %d s "
                "(drbd%d cs:%s ro:%s ds:%s): it may still complete; nothing has been written.  "
                "When 'drbdadm cstate %s' reads StandAlone, run 'drbdadm connect %s' on this "
                "host\n", tool, device, mxfs_off_drbd_res, 2 * MXFS_OFF_DRBD_CMD_S, minor, cs,
                ro, ds, mxfs_off_drbd_res, mxfs_off_drbd_res);
        if (recorded)
            (void)mxfs_off_drbd_rec_remove(mxfs_off_drbd_res);
        return -1;
    }
    /* the block is blamed only when the fence it was to complete stood: a link that went
     * down with the peer's disk not Outdated is the fencing policy's (review O1) */
    if (block && (rc == 0 || rc == 124) && !blocked && !strcmp(cs, "StandAlone") &&
        !strcmp(pd, "Outdated"))
        fprintf(stderr, "%s: %s: refused: the link is down, but the run fence's block of "
                "the peer %s could not be put in (nft: %s): a connect on this host would "
                "let the peer be promoted beside the run; nothing has been written\n",
                tool, device, r.peer, nout[0] ? nout : "no answer (is nftables installed?)");
    else
        fprintf(stderr, "%s: %s: refused: drbdadm disconnect %s %s (rc %d%s%s), and drbd%d "
                "reads cs:%s ro:%s ds:%s, not StandAlone with the peer's disk Outdated: "
                "the peer could still be promoted (MeshXFS requires 'fencing "
                "resource-and-stonith', which outdates the peer when its Primary "
                "disconnects); nothing has been written\n", tool, device,
                mxfs_off_drbd_res, rc == 0 ? "went through" : rc == 124 ?
                "was killed at its bound" : "failed", rc, out[0] ? ": " : "", out, minor,
                cs, ro, ds);
    if (blocked)
        (void)mxfs_off_drbd_unblock(mxfs_off_drbd_res);
    if (!strcmp(cs, "StandAlone") &&
        mxfs_off_drbd_reconnect(minor, mxfs_off_drbd_res, MXFS_OFF_DRBD_LINKED, cs2, out,
                                sizeof(out)) != 0) {
        if (!strcmp(cs2, "WFConnection"))
            fprintf(stderr, "%s: %s: the link is armed again (drbd%d cs:WFConnection): the "
                    "peer did not answer, and stays Outdated until it connects\n", tool,
                    device, minor);
        else
            fprintf(stderr, "%s: %s: the link could not be put back (drbdadm connect %s: "
                    "%s; drbd%d cs:%s); run 'drbdadm connect %s' on this host\n", tool,
                    device, mxfs_off_drbd_res, out[0] ? out : "no answer", minor,
                    cs2[0] ? cs2 : "?", mxfs_off_drbd_res);
    }
    /* nothing of the run's stands: its record goes */
    if (recorded)
        (void)mxfs_off_drbd_rec_remove(mxfs_off_drbd_res);
    return -1;
}

/* still this run's DRBD fence?  The state and the received-data counter, one read of
 * /proc/drbd: cheap enough for every write.  0 yes (or none taken); -1 undone
 * (printed): the run stops with its mark kept */
static inline int mxfs_off_drbd_fence_check(int fd, const char *tool, const char *device)
{
    char cs[64], ro[128], ds[64], proto[8];
    int minor;

    if (!mxfs_off_drbd_fenced)
        return 0;
    minor = mxfs_off_drbd_minor(fd);
    if (minor >= 0 && mxfs_off_drbd_fence_ours(minor))
        return 0;
    (void)mxfs_off_drbd_line(minor, cs, ro, ds, proto);
    fprintf(stderr, "%s: %s: this run's DRBD fence on %s was undone (drbd%d cs:%s ro:%s "
            "ds:%s nr:%ld, %ld at the fence: the link reconnected, the peer's disk is no "
            "longer Outdated, or data from the peer reached this replica); stopping with "
            "the volume marked in progress\n", tool, device, mxfs_off_drbd_res, minor, cs,
            ro, ds, minor >= 0 ? mxfs_off_drbd_counter(minor, "nr:") : -1L,
            mxfs_off_drbd_nr0);
    return -1;
}

/* the run's final check of its fence (before its mark is cleared): mxfs_off_drbd_fence_check,
 * and DRBD's generation identifiers as the fence left them -- a handshake's resync
 * rotates them, whatever the counters read since (review F2).  0 yes (or none taken);
 * -1 undone (printed) */
static inline int mxfs_off_drbd_fence_check_full(int fd, const char *tool, const char *device)
{
    char gi[160];

    if (mxfs_off_drbd_fence_check(fd, tool, device) != 0)
        return -1;
    if (!mxfs_off_drbd_fenced || !mxfs_off_drbd_gi0[0])
        return 0;
    mxfs_off_drbd_gi(mxfs_off_drbd_res, gi, sizeof(gi));
    if (!strcmp(gi, mxfs_off_drbd_gi0))
        return 0;
    fprintf(stderr, "%s: %s: this run's DRBD fence on %s did not last: DRBD's generation "
            "identifiers are %s, %s at the fence (a handshake resynced the replica since); "
            "stopping with the volume marked in progress\n", tool, device, mxfs_off_drbd_res,
            gi[0] ? gi : "unreadable", mxfs_off_drbd_gi0);
    return -1;
}

/* this run's DRBD fence lifted: the block out, the link reconnecting, the run's
 * writes resyncing to the peer, the record gone.  Success is judged from a settled
 * state only (review F11): Connected or a resync begun is the link back; WFConnection
 * is the link armed with the peer away, which stays Outdated until it connects; any
 * other end state (StandAlone after a failed handshake: a split brain, a protocol
 * mismatch) is the link NOT back.  0 lifted (or none held); 1 armed -- not success: a
 * caller told success would go on to promote a peer that cannot be (DRBD run fence
 * re-review F11), so every tool exits non-zero on it, with this text; -1 not (printed:
 * the operator reconnects) */
static inline int mxfs_off_drbd_fence_drop(int fd, const char *tool, const char *device)
{
    char out[1024] = "", cs[64] = "", table[192];
    int minor, rc;

    if (!mxfs_off_drbd_fenced)
        return 0;
    minor = mxfs_off_drbd_minor(fd);
    mxfs_off_drbd_table(mxfs_off_drbd_res, table, sizeof(table));
    /* the block out first: the reconnect's handshake needs it gone.  One that will not
     * come out keeps its record too (mxfs-drbd@ would fight a link it cannot connect) */
    if (mxfs_off_drbd_block_wanted() && mxfs_off_drbd_unblock(mxfs_off_drbd_res) != 0) {
        fprintf(stderr, "%s: %s: the run fence's block of resource %s's peer could not be "
                "taken out: run 'nft delete table inet %s', 'rm %s/drbd-runfence.%s' and "
                "'drbdadm connect %s' on this host\n", tool, device, mxfs_off_drbd_res,
                table, MXFS_OFF_DRBD_STATE_DIR, mxfs_off_drbd_res, mxfs_off_drbd_res);
        return -1;
    }
    /* the reconnect waits for the run's writes to finish resyncing, while the resync
     * keeps moving (MXFS_OFF_DRBD_STALL_S): a tool that returned at the resync's start
     * left the next run's look refusing on a link still SyncSource -- lapq_rsz1's
     * rsz1rf2, a resize right after its lap's format, refused on cs:SyncSource */
    rc = mxfs_off_drbd_reconnect(minor, mxfs_off_drbd_res, MXFS_OFF_DRBD_SYNCED, cs, out,
                                 sizeof(out));
    if (rc != 0 && mxfs_off_drbd_cs_transient(cs))
        mxfs_off_drbd_settle(minor, MXFS_OFF_DRBD_CONNECT_S, cs);
    /* the run is over: its record goes, whatever the link does now */
    mxfs_off_drbd_fenced = false;
    (void)mxfs_off_drbd_rec_remove(mxfs_off_drbd_res);
    if (rc == 0 || !strcmp(cs, "Connected") || mxfs_off_drbd_cs_syncing(cs)) {
        printf("  DRBD: resource %s's link put back (drbd%d cs:%s): %s\n",
               mxfs_off_drbd_res, minor, cs, !strcmp(cs, "Connected") ?
               "the run's writes are resynced to the peer" :
               "the run's writes are still resyncing to the peer (the resync stopped "
               "moving within the wait)");
        fflush(stdout);
        return 0;
    }
    if (!strcmp(cs, "WFConnection")) {
        fprintf(stderr, "%s: %s: resource %s's link is armed but not back (drbd%d "
                "cs:WFConnection): the peer did not answer within %d s.  It stays Outdated, "
                "and cannot be promoted, until it connects; this replica's writes resync to "
                "it then.  The run exits non-zero: the volume is not replicated yet\n", tool,
                device, mxfs_off_drbd_res, minor, MXFS_OFF_DRBD_CONNECT_S);
        return 1;
    }
    fprintf(stderr, "%s: %s: resource %s's link could not be put back after the run "
            "(drbdadm connect: %s; drbd%d cs:%s): run 'drbdadm connect %s' on this host\n",
            tool, device, mxfs_off_drbd_res, out[0] ? out : "no answer", minor,
            cs[0] ? cs : "?", mxfs_off_drbd_res);
    return -1;
}

/*
 * Before a run's look on DRBD: a stopped run's fence on the resource is lifted, so the
 * look sees the peer as it is, and the run then takes its own fence like a fresh run's.
 * A stopped run's fence is one whose record (THE DRBD RUN FENCE) names a run that is
 * over -- an earlier boot of this host, or its process gone.  A fence with no record
 * is not lifted (review F7): a fence-self exclusion leaves the very same DRBD state,
 * and a takeover's connect would cut across it.  A record naming a run that is still
 * running refuses.  `takeover` is a -r run of a marked volume; a fresh run (its volume
 * unmarked) lifts a stopped run's record too -- a run that died between its fence and
 * its mark, or between its mark's clear and the reconnect (review F14) -- and, finding
 * no record, leaves the state to its look.  If the reconnect fails, the stopped run's
 * fence is made again before the refusal (review F13): the link down, the block in,
 * the record kept, so a peer that comes back cannot resync and be promoted onto the
 * stopped run's half-done volume.  The peer could have been promoted only with
 * --force; DRBD's split-brain handshake then refuses the connection (after-sb
 * disconnect), and the look refuses on the down link.  0 nothing to lift, or lifted;
 * -1 not (printed).
 */
static inline int mxfs_off_drbd_fence_inherit(int fd, const char *tool, const char *device,
                                              bool takeover)
{
    char out[1024], cs[64], res[128], table[192];
    char *argv[] = { "drbdadm", "disconnect", res, NULL };
    struct mxfs_off_drbd_rec r;
    struct stat st;
    int minor, rc, over;

    /* this run's own fence already (a claim taken again): nothing to lift */
    if (mxfs_off_drbd_fenced || !mxfs_off_drbd_fence_wanted(fd))
        return 0;
    minor = mxfs_off_drbd_minor(fd);
    if (fstat(fd, &st) < 0 || mxfs_off_drbd_resource_of(st.st_rdev, res, sizeof(res)) < 0) {
        if (!mxfs_off_drbd_fence_holds(minor))
            return 0;
        fprintf(stderr, "%s: %s: refused: drbd%d is StandAlone with the peer Outdated (a "
                "stopped run's fence) and no resource drbdadm knows names it; nothing has "
                "been written\n", tool, device, minor);
        return -1;
    }
    if (!mxfs_off_drbd_block_wanted()) {
        /* the control: a stopped run's fence told from the state alone, as rfv1 and rfv2
         * measured it */
        if (!takeover || !mxfs_off_drbd_fence_holds(minor))
            return 0;
        printf("  DRBD: resource %s is StandAlone with the peer's disk Outdated: the "
               "stopped run's fence; reconnecting before the look\n", res);
        fflush(stdout);
        if (mxfs_off_drbd_reconnect(minor, res, MXFS_OFF_DRBD_SYNCED, cs, out,
                                    sizeof(out)) != 0) {
            fprintf(stderr, "%s: %s: refused: the stopped run's DRBD fence could not be "
                    "lifted (drbdadm connect %s: %s; drbd%d cs:%s): the peer must be up and "
                    "connected for the takeover to see its role; nothing has been written\n",
                    tool, device, res, out[0] ? out : "no answer", minor, cs);
            return -1;
        }
        return 0;
    }
    rc = mxfs_off_drbd_rec_read(res, &r);
    if (rc < 0) {
        fprintf(stderr, "%s: %s: refused: %s/drbd-runfence.%s cannot be read, so whether an "
                "offline run holds resource %s's link down cannot be told; nothing has been "
                "written\n", tool, device, MXFS_OFF_DRBD_STATE_DIR, res, res);
        return -1;
    }
    if (rc == 1) {
        if (!takeover || !mxfs_off_drbd_fence_holds(minor))
            return 0;
        fprintf(stderr, "%s: %s: refused: drbd%d is StandAlone with the peer's disk Outdated, "
                "and no offline run's fence record (%s/drbd-runfence.%s) names it: mxfs-drbd@ "
                "holds the peer excluded, or a run of an earlier build took the link down.  "
                "It is not lifted here.  When mxfs-drbd@ holds no exclusion of the peer "
                "(no %s/drbd-inhibit.%s.json) and no offline run is running, run 'drbdadm "
                "connect %s' and run this again; nothing has been written\n", tool, device,
                minor, MXFS_OFF_DRBD_STATE_DIR, res, MXFS_OFF_DRBD_STATE_DIR, res, res);
        return -1;
    }
    over = mxfs_off_drbd_rec_owner_over(&r);
    if (over <= 0) {
        fprintf(stderr, "%s: %s: refused: resource %s's link is held down by an offline run "
                "(%s pid %u on %s, %s/drbd-runfence.%s) that %s; nothing has been written\n",
                tool, device, res, r.tool, r.owner.pid, r.device, MXFS_OFF_DRBD_STATE_DIR,
                res, over == 0 ? "is RUNNING on this host" :
                "cannot be shown stopped from here (another PID namespace, or its identity "
                "unread)");
        return -1;
    }
    printf("  DRBD: resource %s's link was taken down by a run that is over (%s pid %u on "
           "%s): its block out, reconnecting before the look\n", res, r.tool, r.owner.pid,
           r.device);
    fflush(stdout);
    /* the name the takeover's own fence falls back on (mxfs_off_drbd_fence_take, keep) */
    snprintf(mxfs_off_drbd_res_lifted, sizeof(mxfs_off_drbd_res_lifted), "%s", res);
    mxfs_off_drbd_table(res, table, sizeof(table));
    if (mxfs_off_drbd_unblock(res) != 0) {
        fprintf(stderr, "%s: %s: refused: the stopped run's block (nft table inet %s) could "
                "not be taken out; nothing has been written\n", tool, device, table);
        return -1;
    }
    if (mxfs_off_drbd_reconnect(minor, res, MXFS_OFF_DRBD_SYNCED, cs, out,
                                sizeof(out)) != 0) {
        char out2[256] = "", cs3[64] = "", ro[128] = "", ds[64] = "", proto[8] = "";
        bool down, made = false;
        int drc;

        /* the stopped run's fence made again: down, blocked, its record kept.  A
         * disconnect killed at its bound is judged by the state it settles in (review F6),
         * and a StandAlone link is blocked whatever the peer's disk reads: one the peer
         * resynced to before the disconnect is Inconsistent, not Outdated -- not promoted
         * without --force, but a connect would finish the resync (review F13) */
        drc = mxfs_off_run_bounded(argv, MXFS_OFF_DRBD_CMD_S, out2, sizeof(out2));
        if (drc == 124)
            mxfs_off_drbd_settle(minor, MXFS_OFF_DRBD_CMD_S, cs3);
        (void)mxfs_off_drbd_line(minor, cs3, ro, ds, proto);
        down = !strcmp(cs3, "StandAlone");
        if (down)
            made = mxfs_off_drbd_block(res, r.peer, r.lport, r.pport, out2,
                                       sizeof(out2)) == 0;
        fprintf(stderr, "%s: %s: refused: the stopped run's DRBD fence could not be lifted "
                "(drbdadm connect %s: %s; drbd%d cs:%s): the peer must be up and connected "
                "for the run to see its role; %s (drbd%d cs:%s ro:%s ds:%s); nothing has been "
                "written\n", tool, device, res, out[0] ? out : "no answer", minor, cs,
                made && mxfs_off_drbd_fence_holds(minor) ?
                    "the stopped run's fence is made again (the link down, the peer "
                    "blocked, its record kept)" :
                made ? "the link is down and the peer blocked, its record kept; the peer's "
                       "disk is not Outdated, but it is not promoted without --force while "
                       "it is not UpToDate" :
                down ? "the link is down, but the peer could NOT be blocked: do not connect "
                       "the resource, and keep the peer Secondary, until a takeover finishes" :
                       "the stopped run's fence could NOT be made again: until a takeover "
                       "finishes, a peer that connects resyncs and can be promoted onto the "
                       "stopped run's volume -- keep it Secondary",
                minor, cs3, ro, ds);
        return -1;
    }
    (void)mxfs_off_drbd_rec_remove(res);
    return 0;
}

struct mxfs_off_claim {
    int         fd;             /* the caller's descriptor: the writes */
    int         dfd;            /* O_DIRECT on the same device: every read */
    const char *tool, *device;
    uint32_t    toolcode;
    bool        takeover;       /* -r: the mark found is a dead run of ours */
    uint64_t    sb_off, dl_off;
    uint32_t    ss;
    uint64_t    gen0;           /* the run generation the sector carried */
    uint64_t    token;          /* the caller's run identity for the owner record */
    bool        snapped, held, refused, wrote;
    bool        write_failed;   /* a write of this run failed: the release keeps the mark */
    uint8_t     sb0[4096] __attribute__((aligned(4096)));   /* the sb sector as first read */
    uint8_t     mark[4096] __attribute__((aligned(4096)));  /* as marked by this run */
    uint8_t     env0[4096] __attribute__((aligned(4096)));
    uint8_t     slots0[MXFS_OFF_HB_SLOTS * MXFS_OFF_HB_RECORD_SIZE];
};

/* Before a COMPARE AND WRITE of the superblock sector: no page of the caller's
 * may hold an older image of it.  At 512-byte sectors the sector shares its
 * 4 KiB block with AG 0's AGF, AGI and AGFL; a buffered write of one of those
 * dirties the page with the sector as it then read, and the flush that follows
 * a passthrough write would write that page back over the new sector.  So the
 * caller's dirty pages go out first, and the cache is dropped. */
static inline int mxfs_off_claim_settle(struct mxfs_off_claim *c)
{
    const char *s = getenv("MXFS_OFF_CLAIM_SETTLE");

    if (s && !strcmp(s, "0"))
        return 0;               /* the control: no flush before the CAW */
    /* a write-back error is the run's earlier writes failing (a reservation a
     * mounting node took refuses them): never dropped (code review of the claim,
     * F2) -- the caller stops with its mark kept */
    if (fsync(c->fd) != 0) {
        fprintf(stderr, "%s: %s: writing back this run's earlier writes failed: %s; "
                "stopping with the volume marked\n", c->tool, c->device, strerror(errno));
        return -1;
    }
    if (mxfs_off_is_blkdev)
        (void)ioctl(c->fd, BLKFLSBUF, 0);
    return 0;
}

/* the 64 heartbeat records, each its slot's first 512 bytes */
static inline int mxfs_off_read_slots(struct mxfs_off_claim *c, uint8_t *out)
{
    uint8_t *blk = NULL;

    if (posix_memalign((void **)&blk, 4096, mxfs_off_lbs) != 0)
        return -1;
    for (int i = 0; i < MXFS_OFF_HB_SLOTS; i++) {
        uint64_t off = mxfs_off_hb_offset(c->dl_off, i, mxfs_off_lbs);

        if (mxfs_off_plat_read(c->dfd, off - off % mxfs_off_lbs, blk, mxfs_off_lbs,
                               mxfs_off_lbs) < 0) {
            free(blk);
            return -1;
        }
        memcpy(out + (size_t)i * MXFS_OFF_HB_RECORD_SIZE, blk + off % mxfs_off_lbs,
               MXFS_OFF_HB_RECORD_SIZE);
    }
    free(blk);
    return 0;
}

/* mkfs_mxfs: the run replaces the volume, so its format is not checked */
static bool mxfs_off_format_any;

/* 0 the volume may be written; -1 its format is newer than this tool (flags it
 * does not know, a later envelope version), printed. */
static inline int mxfs_off_format_check(const struct mxfs_ondisk_super *e,
                                        const char *tool, const char *device)
{
    if (e->flags & ~MXFS_FORMAT_F_KNOWN) {
        fprintf(stderr, "%s: %s: refused: the envelope carries flags 0x%x this tool "
                "does not know; it is older than the format.  Nothing has been "
                "written.\n", tool, device, e->flags & ~MXFS_FORMAT_F_KNOWN);
        return -1;
    }
    if (e->version > MXFS_FORMAT_VERSION) {
        fprintf(stderr, "%s: %s: refused: envelope version %u is newer than this tool "
                "(%u); it is older than the format.  Nothing has been written.\n",
                tool, device, e->version, MXFS_FORMAT_VERSION);
        return -1;
    }
    return 0;
}

static inline bool mxfs_off_format_ok(const struct mxfs_ondisk_super *e,
                                      const char *tool, const char *device)
{
    return mxfs_off_format_check(e, tool, device) == 0;
}

/*
 * The snapshot a writer's decisions are made from, taken before it reads what
 * it will change: the envelope, the primary superblock sector, the heartbeat
 * table.  A foreign mark refuses (-2) -- another offline writer's run, live or
 * dead, which this one cannot tell apart; with takeover, a mark owned by this
 * tool (or, for chk_mxfs, by mxfs_admin) is accepted as the dead run to finish.
 * -1 refused for another reason (a format newer than this tool:
 * mxfs_off_format_check); 0 snapped.  Every refusal is printed.
 */
static inline int mxfs_off_claim_snapshot(struct mxfs_off_claim *c, int fd,
                                          const char *tool, uint32_t toolcode,
                                          const char *device, bool takeover)
{
    const struct mxfs_ondisk_super *e = (const void *)c->env0;
    struct stat st;
    uint8_t hdr[4096] __attribute__((aligned(4096)));

    memset(c, 0, sizeof(*c));
    c->fd = fd;
    c->tool = tool;
    c->toolcode = toolcode;
    c->device = device;
    c->takeover = takeover;
    mxfs_off_is_blkdev = fstat(fd, &st) == 0 && S_ISBLK(st.st_mode);
    /* every look reads the platter through a descriptor of its own: the
     * caller's may be buffered (chk_mxfs, mxfs_admin), and its page cache keeps
     * the image from before another node's write (measured offline: a chk_mxfs
     * repair's look through it passed over a resize that had just committed).
     * A regular file whose filesystem has no direct I/O shares one page cache
     * across descriptors, so the caller's serves. */
    c->dfd = open(device, O_RDONLY | O_DIRECT);
    if (c->dfd < 0) {
        if (mxfs_off_is_blkdev) {
            fprintf(stderr, "%s: %s: cannot open it O_DIRECT for the claim's reads: "
                    "%s\n", tool, device, strerror(errno));
            return -1;
        }
        c->dfd = fd;
    }
    /* the envelope's own fields name the logical block (read it whole first,
     * directly: its first block is the same through either path) */
    if (mxfs_off_read_direct(c->dfd, 0, c->env0, 4096) < 0 ||
        e->magic != MXFS_FORMAT_MAGIC) {
        fprintf(stderr, "%s: %s: no MXFS envelope could be read\n", tool, device);
        return -1;
    }
    mxfs_off_lbs = mxfs_super_lbs(e);
    {
        int prc = mxfs_off_sg_probe(c->dfd, tool, device);

        if (prc < 0)
            return prc;         /* -3: a device no writer can be claimed on */
    }
    if (mxfs_off_plat_read(c->dfd, 0, c->env0, 4096, mxfs_off_lbs) < 0)
        return -1;
    c->sb_off = e->xfs_data_offset;
    c->dl_off = e->disklock_offset;
    if (mxfs_off_plat_read(c->dfd, c->sb_off, hdr, 4096, mxfs_off_lbs) < 0)
        return -1;
    c->ss = ((uint32_t)hdr[102] << 8) | hdr[103];       /* sb_sectsize, BE16 */
    /* magic and sector size only: the mark's COMPARE AND WRITE compares bytes,
     * not validity, and a writer that repairs the superblock's own CRC (chk_mxfs)
     * must be able to claim a volume whose CRC is bad */
    if (c->ss != mxfs_off_lbs ||
        (((uint32_t)hdr[0] << 24) | ((uint32_t)hdr[1] << 16) |
         ((uint32_t)hdr[2] << 8) | hdr[3]) != 0x4D585342) {   /* 'MXSB' */
        fprintf(stderr, "%s: %s: no primary superblock of the envelope's sector size at "
                "its data offset; nothing has been written\n", tool, device);
        return -1;
    }
    memcpy(c->sb0, hdr, c->ss);
    c->gen0 = mxfs_off_gen_of(c->sb0);
    /* an image file has no COMPARE AND WRITE and O_EXCL means nothing on it:
     * two writers on this host are kept apart by flock (another host cannot see
     * a file this one opened, short of shared storage, which the loop-device
     * refusal covers) */
    if (!mxfs_off_is_blkdev && flock(fd, LOCK_EX | LOCK_NB) < 0) {
        fprintf(stderr, "%s: %s: another process holds this image (flock: %s); "
                "nothing has been written\n", tool, device, strerror(errno));
        return -2;
    }
    if (c->sb0[MXFS_OFF_SB_INPROGRESS]) {
        struct mxfs_off_owner o;
        uint32_t own = mxfs_off_mark_owner(c->sb0, &o);
        bool ours = own == toolcode ||
                    (toolcode == MXFS_OFF_TOOL_CHK && own == MXFS_OFF_TOOL_ADMIN);

        if (!(takeover && ours)) {
            fprintf(stderr, "%s: %s: the primary superblock is marked in progress by "
                    "%s%s%.40s%s: that run is in progress on some node, or stopped "
                    "before it finished.  Nothing has been written.  When none runs on "
                    "any node, %s.\n", tool, device, mxfs_off_tool_name(own),
                    own == MXFS_OFF_TOOL_RESIZE ? "" : " (host ",
                    own == MXFS_OFF_TOOL_RESIZE ? "" : o.host,
                    own == MXFS_OFF_TOOL_RESIZE ? "" : ")",
                    own == MXFS_OFF_TOOL_RESIZE ? "run resize_mxfs -r to finish it" :
                    own == MXFS_OFF_TOOL_MKFS ? "run mkfs_mxfs -f again on the host that "
                    "ran it (or with -R <host> if that host is down for good)" :
                    "run chk_mxfs -y -r to finish it");
            return -2;
        }
        /* a takeover proves the owner gone (code review of the claim, F1: an
         * operator's -r alone took over a LIVE run on another node, and the two
         * repairs interleaved): a run of this machine in an earlier boot, or in this
         * boot with its process gone (mxfs_off_owner_dead_here), or the operator's
         * statement that its host is down for good (-D <host>, mxfs_off_owner_down)
         * -- never taken for a run of this machine in this boot.
         * MXFS_OFF_TAKEOVER_PROOF=0 is the control. */
        {
            const char *pc = getenv("MXFS_OFF_TAKEOVER_PROOF");
            bool proof_off = pc && !strcmp(pc, "0");

            if (!proof_off && mxfs_off_owner_alive_here(&o)) {
                fprintf(stderr, "%s: %s: the mark is a %s run's that is RUNNING on this host "
                        "(pid %u): it is never taken over.  Nothing has been written.\n",
                        tool, device, mxfs_off_tool_name(own), o.pid);
                return -2;
            }
            if (!proof_off && !mxfs_off_owner_dead_here(&o)) {
                if (mxfs_off_owner_this_boot(&o)) {
                    fprintf(stderr, "%s: %s: the mark is a %s run's (pid %u) of THIS "
                            "machine in THIS boot, whose process cannot be tested from here "
                            "(another PID namespace, a container's): it cannot be shown "
                            "stopped and may be alive, and %s cannot state a running host "
                            "down for good.  Nothing has been written.  Run this from that "
                            "namespace once no %s runs there.\n", tool, device,
                            mxfs_off_tool_name(own), o.pid, mxfs_off_down_flag(tool),
                            mxfs_off_tool_name(own));
                    return -2;
                }
                if (!mxfs_off_owner_down_stated(&o)) {
                    fprintf(stderr, "%s: %s: the mark is a %s run's (pid %u on host %.40s), "
                            "which cannot be shown stopped from here%s: it may still be "
                            "running.  Nothing has been written.  Run this on that host "
                            "once no %s runs there, or, if that host is down for good, "
                            "state it with %s %.40s.\n", tool, device,
                            mxfs_off_tool_name(own), o.pid, o.host, mxfs_off_owner_why(&o),
                            mxfs_off_tool_name(own), mxfs_off_down_flag(tool), o.host);
                    return -2;
                }
            }
        }
    }
    if (!mxfs_off_format_any && mxfs_off_format_check(e, tool, device))
        return -1;
    if (mxfs_off_read_slots(c, c->slots0) < 0)
        return -1;
    c->snapped = true;
    return 0;
}

/* THE RESTORE'S RETRY.  A run whose second look refuses puts the primary
 * superblock back from its mark by COMPARE AND WRITE, its own key already let go.
 * A node mounting at that moment holds the LUN's reservation from its RESERVE to
 * its unwind, and the restore meets RESERVATION CONFLICT: the run's own mark was
 * left standing, so every mount refused until an operator ran chk_mxfs -y -r
 * (D-CHK-POST-LOOK-RESTORE-REFUSED-LEAVES-OWN-MARK-A-EXITS-0).  Such a mount meets
 * the mark at its post-claim recheck and lets the reservation go within a bounded
 * time: from its registration to its unregistration 126 to 1251 ms in six rig
 * laps (lapq_cpl1, 2026-11-27, the mounting node's own kernel log), so the
 * restore is tried again every 250 ms for twice the longest, 2500 ms, while the
 * answer is still a reservation conflict.  A mount held longer (a node mounted,
 * not mounting) still leaves the mark, and the caller's exit names it.
 * MXFS_OFF_RESTORE_RETRY_MS overrides the bound; 0 is the control (one try). */
#define MXFS_OFF_RESTORE_RETRY_MS 2500
#define MXFS_OFF_RESTORE_POLL_MS  250

static inline long mxfs_off_mono_ms(void)
{
    struct timespec ts;

    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (long)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static inline int mxfs_off_restore_retry(struct mxfs_off_claim *c, const uint8_t *back,
                                         int rc)
{
    const char *e = getenv("MXFS_OFF_RESTORE_RETRY_MS");
    long bound = e ? strtol(e, NULL, 10) : MXFS_OFF_RESTORE_RETRY_MS;
    long t0 = mxfs_off_mono_ms(), waited = 0;
    int tries = 0;

    while (rc == -4 && waited < bound) {
        usleep((useconds_t)MXFS_OFF_RESTORE_POLL_MS * 1000);
        rc = mxfs_off_plat_caw(c->fd, c->sb_off, c->mark, back, c->ss);
        tries++;
        waited = mxfs_off_mono_ms() - t0;
    }
    if (tries)
        fprintf(stderr, "%s: %s: the restore met a node's reservation (a node mounting); "
                "tried again %d time(s) over %ld ms (bound %ld ms): %s\n", c->tool,
                c->device, tries, waited, bound,
                rc == -4 ? "the reservation still stands" : "the reservation was gone");
    return rc;
}

/*
 * THE RESERVATION BEFORE THE MARK (D-OFFLINE-RUN-PRE-RESERVATION-WINDOWS-UNSEEN-OUTSIDE-
 * SB-AND-ENVELOPE, window 1).  A fresh run used to mark the superblock and then take
 * its reservation, so between the two an unregistered writer (a released offline tool
 * on another host) could write anywhere outside the superblock and the envelope, which
 * the second look re-reads, and the run would not see it.  With the reservation first,
 * no unregistered initiator can write from before the mark to the run's end.
 * MXFS_OFF_RESERVE_FIRST=0 is the control: the mark first, as before.
 *
 * Its cost is one state that could not exist before: a run stopped between its
 * RESERVE and its mark leaves its key holding Write Exclusive - Registrants Only over
 * an unmarked superblock (every end lets the key go before the mark).  A later run
 * meets it here, and a mount meets it in the module (dlm/v5_mount.c
 * v5_tool_reservation_refuses, tool_resv_unmarked_ms): each waits, reads the
 * reservation and the superblock again, and when the same run key still holds the LUN
 * unmarked, removes it with PREEMPT AND ABORT.  The wait is for liveness only.  A run
 * still live there has written nothing; its mark's COMPARE AND WRITE then fails at the
 * target and it refuses.  If its mark landed just before the preempt, this run's own
 * mark (a COMPARE AND WRITE from the unmarked sector it read) miscompares and this run
 * refuses.  MXFS_OFF_UNMARKED_WAIT_MS sets the wait (default 2000); 0 is the control:
 * no removal, the run refuses on the key as before.
 */
#define MXFS_OFF_UNMARKED_WAIT_MS 2000

static inline bool mxfs_off_reserve_first(void)
{
    const char *s = getenv("MXFS_OFF_RESERVE_FIRST");

    return !(s && !strcmp(s, "0"));
}

/* 0: no unmarked run key holds the LUN (any longer); -1: one could not be removed
 * (printed; nothing of this run's stays registered) */
static inline int mxfs_off_clear_unmarked_run_resv(struct mxfs_off_claim *c,
                                                   const struct mxfs_off_owner *mine)
{
    uint8_t cur[4096] __attribute__((aligned(4096)));
    const char *w = getenv("MXFS_OFF_UNMARKED_WAIT_MS");
    long wait_ms = w ? strtol(w, NULL, 10) : MXFS_OFF_UNMARKED_WAIT_MS;
    uint64_t hk = 0, hk2 = 0, key;
    struct pr_registration reg;
    int ht = 0, ht2 = 0, rr, rc;
    bool aborted = true;

    if (wait_ms <= 0 || !mxfs_off_resv_wanted(c->fd))
        return 0;
    rr = mxfs_off_pr_read_resv(c->fd, &hk, &ht);
    if (rr != 1 || !mxfs_off_run_key(hk) || ht != MXFS_OFF_SCSI_PR_WE_RO)
        return 0;               /* none, or not this state: the checks below decide */
    if (mxfs_off_plat_read(c->dfd, c->sb_off, cur, c->ss, c->ss) < 0 ||
        cur[MXFS_OFF_SB_INPROGRESS])
        return 0;               /* marked (a run in progress) or unread: as before */
    printf("%s: %s: an offline run's key 0x%016llx holds the LUN's reservation but the "
           "superblock is not marked (a run between its reservation and its mark, or one "
           "stopped there); reading both again in %ld ms\n", c->tool, c->device,
           (unsigned long long)hk, wait_ms);
    fflush(stdout);
    usleep((useconds_t)wait_ms * 1000);
    rr = mxfs_off_pr_read_resv(c->fd, &hk2, &ht2);
    if (rr == 0)
        return 0;               /* it went: the run refused or ended */
    if (rr != 1 || hk2 != hk || ht2 != ht ||
        mxfs_off_plat_read(c->dfd, c->sb_off, cur, c->ss, c->ss) < 0 ||
        cur[MXFS_OFF_SB_INPROGRESS])
        return 0;               /* changed (the run is live): the checks below refuse */
    key = mxfs_off_owner_key(mine);
    memset(&reg, 0, sizeof(reg));
    reg.new_key = key;
    (void)ioctl(c->fd, IOC_PR_REGISTER, &reg);  /* the outcome is read below */
    /*
     * THIS HOST'S OWN NEXUS HOLDS THE UNMARKED KEY.  A run of this host stopped between
     * its reservation and its mark (or the host crashed there and its initiator logged
     * in again with the same ISID, which keeps the registration): the plain REGISTER
     * above conflicts, because this nexus is already registered under that key, and no
     * other host can be asked to remove it.  Before the reservation came first, the same
     * stop left a mark and a key, which -r finishes; here there is no mark, so -r is what
     * says the earlier run on this host has stopped.  This run holds the device O_EXCL,
     * so no other process of this host has it open; the operator's -r covers what O_EXCL
     * cannot see (another OS behind the same initiator).  The registration moves from
     * the stopped run's key to this run's (REGISTER with the old key: a compare and
     * swap on this nexus only, refused on a nexus that does not hold it), which keeps the
     * reservation and makes this run its holder.  Without -r the run refuses and says so.
     */
    if (mxfs_off_pr_key_present(c->fd, key) != 1 && mxfs_off_pr_key_present(c->fd, hk) == 1) {
        if (!c->takeover || !mxfs_off_is_blkdev) {
            fprintf(stderr, "%s: %s: refused: the unmarked run key 0x%016llx is registered "
                    "on this host's own initiator (a run of this host stopped between its "
                    "reservation and its mark); when no offline run is live on this host, "
                    "chk_mxfs -y -r on this host removes that key; nothing has been "
                    "written\n",
                    c->tool, c->device, (unsigned long long)hk);
            return -1;
        }
        reg.old_key = hk;
        reg.new_key = key;
        (void)ioctl(c->fd, IOC_PR_REGISTER, &reg);  /* the outcome is read below */
        if (mxfs_off_pr_key_present(c->fd, key) == 1) {
            printf("%s: %s: -r: this host's initiator held the unmarked run key 0x%016llx; "
                   "its registration moved to this run's key 0x%016llx (this run holds the "
                   "device O_EXCL)\n", c->tool, c->device, (unsigned long long)hk,
                   (unsigned long long)key);
            fflush(stdout);
        }
    }
    if (mxfs_off_pr_key_present(c->fd, key) != 1) {
        fprintf(stderr, "%s: %s: refused: registering this run's PR key 0x%016llx, to "
                "remove the unmarked run key 0x%016llx, failed\n", c->tool, c->device,
                (unsigned long long)key, (unsigned long long)hk);
        mxfs_off_own_key = key;
        (void)mxfs_off_resv_drop(c->fd, c->tool, c->device);
        return -1;
    }
    mxfs_off_own_key = key;
    rc = mxfs_off_pr_key_present(c->fd, hk);
    if (rc == 0) {
        /* the swap above moved the only registration of that key: nothing to preempt;
         * the reservation stays, now under this run's key (read back by resv_take) */
        return 0;
    }
    rc = mxfs_off_pr_preempt_abort_sg(c->fd, key, hk, MXFS_OFF_SCSI_PR_WE_RO);
    if (rc == -2) {
        struct pr_preempt pre;

        memset(&pre, 0, sizeof(pre));
        pre.old_key = key;
        pre.new_key = hk;
        pre.type = PR_WRITE_EXCLUSIVE_REG_ONLY;
        rc = ioctl(c->fd, IOC_PR_PREEMPT_ABORT, &pre);
        aborted = false;
    }
    if (mxfs_off_pr_key_present(c->fd, hk) != 0) {
        fprintf(stderr, "%s: %s: refused: the unmarked run key 0x%016llx could not be "
                "preempted (rc %d)\n", c->tool, c->device, (unsigned long long)hk, rc);
        (void)mxfs_off_resv_drop(c->fd, c->tool, c->device);
        return -1;
    }
    printf("%s: %s: the unmarked run key 0x%016llx held the LUN through the wait: "
           "preempted (%s)\n", c->tool, c->device, (unsigned long long)hk,
           aborted ? "PREEMPT AND ABORT by SCSI passthrough" :
           "the block layer's PREEMPT AND ABORT, whose abort a multipath map does not "
           "pass on");
    fflush(stdout);
    return 0;
}

/* mark (or move a dead run's mark on), then look again.  0 held; -1 refused;
 * -2 another writer holds or just took it (the contention a boot-time check on
 * many nodes meets).  Every outcome is printed. */
static inline bool mxfs_off_claim_still_held(struct mxfs_off_claim *c);

static inline int mxfs_off_claim_take(struct mxfs_off_claim *c)
{
    uint8_t cur[4096] __attribute__((aligned(4096)));
    uint8_t now[MXFS_OFF_HB_SLOTS * MXFS_OFF_HB_RECORD_SIZE];
    uint8_t env[4096] __attribute__((aligned(4096)));
    struct mxfs_off_owner o;
    char why[1024], hn[64] = "";
    int rc, n = 0;
    /* a takeover of a stopped run's mark: its run keys are the ones this run
     * preempts, not writers it refuses on (THE RUN'S RESERVATION) */
    bool tk = c->takeover && c->sb0[MXFS_OFF_SB_INPROGRESS];
    bool settle_late;           /* the takeover's settle, after its reservation */
    /* a fresh run's reservation comes before its mark (THE RESERVATION BEFORE THE
     * MARK, above) */
    bool rfirst = !tk && mxfs_off_reserve_first();

    if (!c->snapped || c->refused)
        return -1;
    mxfs_off_test_hold(c->tool, "pretake");
    /* this run's owner record, which its key is computed from (built here, before
     * the checks, so the removal of an unmarked run key below can register it) */
    memset(&o, 0, sizeof(o));
    memcpy(o.magic, MXFS_OFF_OWNER_MAGIC, 8);
    o.tool = c->toolcode;
    o.pid = (uint32_t)getpid();
    o.when = (uint64_t)time(NULL);
    gethostname(hn, sizeof(hn) - 1);
    memcpy(o.host, hn, sizeof(o.host));
    mxfs_off_owner_start_put(&o);       /* THE OWNER'S START TIME */
    mxfs_off_host_uuid(o.host_uuid);
    o.pidns = mxfs_off_pidns();
    o.token = c->token;
    mxfs_off_boot_id(o.boot);
    if (rfirst && mxfs_off_clear_unmarked_run_resv(c, &o) != 0) {
        c->refused = true;
        return -1;              /* not marked: nothing of the claim written */
    }
    /* a takeover on DRBD lifts the stopped run's fence first, so its look sees the
     * peer as it is; a fresh run lifts a stopped run's fence that left no mark (THE
     * DRBD RUN FENCE) */
    if (mxfs_off_drbd_fence_inherit(c->fd, c->tool, c->device, tk) != 0) {
        c->refused = true;
        return -1;              /* not moved on: nothing of the claim written */
    }
    mxfs_off_tolerate_run_keys = tk;
    n = mxfs_off_device_writers(c->fd, why, sizeof(why));
    if (n != 0) {
        mxfs_off_tolerate_run_keys = false;
        fprintf(stderr, "%s: %s: refused: %s; nothing has been written\n", c->tool,
                c->device, why);
        /* an unmarked run key this run removed above: its own key let go */
        (void)mxfs_off_resv_drop(c->fd, c->tool, c->device);
        /* a takeover's mark stands (the stopped run's): its fence is made again, as
         * this run's, so a peer that connected for the look cannot resync and be
         * promoted onto that run's half-done volume; it stays for the next takeover,
         * which lifts it once this run is over (review F13) */
        if (tk && mxfs_off_drbd_fence_wanted(c->fd) && mxfs_off_drbd_block_wanted()) {
            printf("  DRBD: the stopped run's mark stands; making its fence again\n");
            fflush(stdout);
            if (mxfs_off_drbd_fence_take(c->fd, c->tool, c->device, true) != 0)
                fprintf(stderr, "%s: %s: the stopped run's DRBD fence could NOT be made "
                        "again in full (above): until a takeover finishes, keep the peer "
                        "Secondary\n", c->tool, c->device);
        }
        c->refused = true;
        /* a node mounted is the contention case; a device that cannot exclude a
         * writer is -3; a read that failed is -1 */
        return n == 1 ? -2 : n == 3 ? -3 : -1;
    }
    /* THE DRBD RUN FENCE, before the mark: the peer, just seen Secondary, outdated
     * and its link down for the whole run.  Every refusal below that leaves no mark
     * puts the link back (mxfs_off_drbd_fence_drop); one that may leave the mark keeps
     * the fence with it, and the takeover lifts both. */
    /* a takeover's fence keeps whatever down it reaches: the stopped run's mark stands
     * either way (review F13) */
    if (mxfs_off_drbd_fence_take(c->fd, c->tool, c->device, tk) != 0) {
        mxfs_off_tolerate_run_keys = false;
        (void)mxfs_off_resv_drop(c->fd, c->tool, c->device);
        c->refused = true;
        return -1;              /* not marked by this run: nothing of the claim written */
    }
    /* the mark: the snapshot's sector with sb_inprogress set (a dead run's
     * moved on, 1..255) and this run's owner record */
    memcpy(c->mark, c->sb0, c->ss);
    c->mark[MXFS_OFF_SB_INPROGRESS] = c->sb0[MXFS_OFF_SB_INPROGRESS] ?
        (uint8_t)(c->sb0[MXFS_OFF_SB_INPROGRESS] == 255 ? 1 :
                  c->sb0[MXFS_OFF_SB_INPROGRESS] + 1) : 1;
    /* the owner record; the run generation (its own record at the sector's
     * end) is carried as the snapshot had it */
    memcpy(c->mark + MXFS_OFF_OWNER_OFF, &o, sizeof(o));
    mxfs_off_sb_set_crc(c->mark, c->ss);
    /* A takeover settles AFTER it holds the reservation (below), not here.  The
     * settle is an fsync of the block device, which sends the target a cache
     * flush, and a stopped run's reservation that still stands refuses a flush from
     * an initiator that is not registered: taken over from another host (-D: the
     * run's host down for good) the settle failed 'Invalid exchange' before the
     * preempt that would have removed that reservation, and the mark could be
     * finished from no host but the one stated down (measured: lapq_cto3, B's
     * chk_mxfs -y -r with the owner proof off against a run holding its
     * reservation on A, rc 8).  On the run's own host the nexus is the registered
     * one, which is why the same-host takeover never met it.
     * MXFS_OFF_TAKEOVER_SETTLE_LATE=0 is the control: the settle first, as before. */
    {
        const char *sl = getenv("MXFS_OFF_TAKEOVER_SETTLE_LATE");

        settle_late = tk && !(sl && !strcmp(sl, "0"));
    }
    /* a fresh run that reserves first settles under its reservation (below): a
     * flush from an unregistered initiator is refused while any reservation stands */
    if (!settle_late && !rfirst && mxfs_off_claim_settle(c) != 0) {
        mxfs_off_tolerate_run_keys = false;
        (void)mxfs_off_drbd_fence_drop(c->fd, c->tool, c->device);
        c->refused = true;
        return -1;              /* not marked: nothing of the claim written */
    }
    /* this boot in this machine's record before the mark names it (THIS MACHINE'S
     * BOOTS): the takeover that finishes this run, should it stop, asks for it */
    if (mxfs_off_boot_proof())
        mxfs_off_boot_record(c->tool, c->device,
                             c->toolcode == MXFS_OFF_TOOL_MKFS ? "mkfs_mxfs -f" :
                             "chk_mxfs -y -r", mxfs_off_down_flag(c->tool));
    /* a takeover holds the reservation BEFORE it moves the mark on: the stopped
     * run's reservation refuses this run's write until its key is preempted, and
     * the sector is marked throughout, so a key never stands without a mark */
    if (tk) {
        rc = mxfs_off_resv_take(c->fd, c->tool, c->device, &o, true);
        mxfs_off_tolerate_run_keys = false;
        if (rc != 0) {
            fprintf(stderr, "%s: %s: refused: the stopped run's mark was not taken over; "
                    "nothing has been written\n", c->tool, c->device);
            /* the stopped run's mark stands, and with it a fence: kept */
            c->refused = true;
            return rc == -2 ? -2 : -1;
        }
        /* the takeover's settle, under its own reservation now.  One that fails
         * lets this run's key go: the sector is still the stopped run's mark (and
         * this run's DRBD fence stays with it) */
        if (settle_late && mxfs_off_claim_settle(c) != 0) {
            (void)mxfs_off_resv_drop(c->fd, c->tool, c->device);
            c->refused = true;
            return -1;
        }
    } else if (rfirst) {
        /* THE RESERVATION BEFORE THE MARK: held, read back and alone before the
         * mark is written; a refusal here has written nothing */
        rc = mxfs_off_resv_take(c->fd, c->tool, c->device, &o, false);
        if (rc != 0) {
            mxfs_off_tolerate_run_keys = false;
            fprintf(stderr, "%s: %s: refused: this run's reservation could not be held "
                    "(above); nothing has been written\n", c->tool, c->device);
            (void)mxfs_off_drbd_fence_drop(c->fd, c->tool, c->device);
            c->refused = true;
            return rc == -2 ? -2 : -1;
        }
        if (mxfs_off_claim_settle(c) != 0) {
            mxfs_off_tolerate_run_keys = false;
            (void)mxfs_off_resv_drop(c->fd, c->tool, c->device);
            (void)mxfs_off_drbd_fence_drop(c->fd, c->tool, c->device);
            c->refused = true;
            return -1;          /* not marked: nothing of the claim written */
        }
        mxfs_off_test_hold(c->tool, "reserved");
    }
    mxfs_off_tolerate_run_keys = false;
    rc = mxfs_off_plat_caw(c->fd, c->sb_off, c->sb0, c->mark, c->ss);
    if (rc == -4) {
        /* RESERVATION CONFLICT: a node holds the LUN (mounting or mounted); the
         * mark was not written -- contention, as a node found in the look is (code
         * review of the claim, F12), not a refusal */
        fprintf(stderr, "%s: %s: refused: a node holds the LUN's reservation (it is "
                "mounting or mounted); nothing has been written\n", c->tool, c->device);
        (void)mxfs_off_resv_drop(c->fd, c->tool, c->device);
        (void)mxfs_off_drbd_fence_drop(c->fd, c->tool, c->device);
        c->refused = true;
        return -2;
    }
    if (rc == -1 && mxfs_off_plat_read(c->dfd, c->sb_off, cur, c->ss, c->ss) == 0)
        rc = memcmp(cur, c->mark, c->ss) == 0 ? 0 : memcmp(cur, c->sb0, c->ss) == 0 ? -4 : -1;
    if (rc == -2) {
        /* not SCSI (DRBD with its peer Secondary, a regular file, a harness's
         * loop): the sector read again must still be the snapshot's */
        if (mxfs_off_plat_read(c->dfd, c->sb_off, cur, c->ss, c->ss) < 0 ||
            memcmp(cur, c->sb0, c->ss) != 0)
            rc = 1;
        else
            rc = pwrite(c->fd, c->mark, c->ss, (off_t)c->sb_off) == (ssize_t)c->ss &&
                 fsync(c->fd) == 0 ? 0 : -1;
    }
    if (rc != 0) {
        fprintf(stderr, "%s: %s: %s\n", c->tool, c->device,
                rc == 1 ? "the primary superblock changed since this run read it (an "
                          "offline writer on another node marked it, or a node wrote "
                          "it); nothing has been written" :
                rc == -3 ? "the target has no COMPARE AND WRITE, so an offline writer "
                           "on another node could not be excluded; refused, nothing "
                           "has been written" :
                rc == -4 ? "marking the primary superblock failed and it reads "
                           "unmarked; nothing has been written" :
                           "marking the primary superblock failed and its state is "
                           "unknown: the mark MAY be set; when no offline writer runs "
                           "on any node, see the remedy below");
        if (rc != 1 && rc != -3 && rc != -4)
            fprintf(stderr, "%s: %s: remedy: %s\n", c->tool, c->device,
                    mxfs_off_finish_hint(c->tool));
        /* a takeover's key let go: the sector is marked either way (the stopped
         * run's mark, or this one's) */
        (void)mxfs_off_resv_drop(c->fd, c->tool, c->device);
        /* the DRBD fence goes only where no mark of a run stands (a fresh run's
         * mark not written); one that may stand keeps it, for the takeover */
        if (!tk && (rc == 1 || rc == -3 || rc == -4))
            (void)mxfs_off_drbd_fence_drop(c->fd, c->tool, c->device);
        c->refused = true;
        return rc == 1 ? -2 : rc == -3 ? -3 : -1;
    }
    c->held = true;
    mxfs_off_test_hold(c->tool, "marked");
    /* the second look: slots and envelope byte for byte as snapped, no writer.
     * n = 1: another node mounted, or wrote (contention); n = 2: a read failed.
     * A fresh run with the mark first (MXFS_OFF_RESERVE_FIRST=0) takes its
     * reservation now, its mark standing */
    n = 0;
    if (!tk && !rfirst &&
        (rc = mxfs_off_resv_take(c->fd, c->tool, c->device, &o, false)) != 0) {
        snprintf(why, sizeof(why), "this run's reservation could not be held (above)");
        n = rc == -2 ? 1 : 2;
    } else if (!mxfs_off_claim_still_held(c)) {
        /* an unregistered writer (a released tool) rewrote the sector between the
         * mark and the reservation: the key must not stay without the mark (code
         * review R2) */
        snprintf(why, sizeof(why), "the primary superblock changed after this run "
                 "marked it (a writer that takes no claim rewrote it)");
        n = 1;
    } else if (mxfs_off_read_slots(c, now) < 0) {
        snprintf(why, sizeof(why), "the heartbeat table could not be read again");
        n = 2;
    } else if (memcmp(now, c->slots0, sizeof(now)) != 0) {
        snprintf(why, sizeof(why), "the heartbeat table changed since this run read "
                 "it (a node mounted or unmounted)");
        n = 1;
    } else if ((n = mxfs_off_device_writers(c->fd, why, sizeof(why))) != 0) {
        /* 1 a writer, 2 cannot tell */
    } else if (mxfs_off_plat_read(c->dfd, 0, env, 4096, mxfs_off_lbs) < 0) {
        snprintf(why, sizeof(why), "the envelope could not be read again");
        n = 2;
    } else if (memcmp(env, c->env0, 4096) != 0) {
        snprintf(why, sizeof(why), "the envelope changed since this run read it");
        n = 1;
    }
    if (n) {
        uint8_t back[4096] __attribute__((aligned(4096)));
        int kind = n;

        memcpy(back, c->sb0, c->ss);
        /* the key goes before the mark does (THE RUN'S RESERVATION): one that
         * cannot be let go keeps the mark */
        if (mxfs_off_resv_drop(c->fd, c->tool, c->device) != 0) {
            fprintf(stderr, "%s: %s: refused: %s; the mark stays with this run's key: "
                    "when no offline writer runs on any node, %s on this host\n", c->tool,
                    c->device, why, mxfs_off_finish_hint(c->tool));
            c->held = false;
            c->refused = true;
            return -1;
        }
        /* nothing of the run's but its mark is written yet: no write-back to lose */
        (void)mxfs_off_claim_settle(c);
        rc = mxfs_off_plat_caw(c->fd, c->sb_off, c->mark, back, c->ss);
        if (rc == -4)
            rc = mxfs_off_restore_retry(c, back, rc);
        /* no COMPARE AND WRITE on DRBD: under this run's fence the replica has one
         * writer, so the mark goes back by a read, a compare and a plain write; a fence
         * undone keeps the mark, and with it the fence (review F5) */
        if (rc == -2 && mxfs_off_drbd_fenced &&
            mxfs_off_drbd_fence_ours(mxfs_off_drbd_minor(c->fd))) {
            uint8_t cur[4096] __attribute__((aligned(4096)));

            if (mxfs_off_plat_read(c->dfd, c->sb_off, cur, c->ss, c->ss) != 0)
                rc = -1;
            else if (memcmp(cur, c->mark, c->ss) != 0)
                rc = 1;
            else
                rc = pwrite(c->fd, back, c->ss, (off_t)c->sb_off) == (ssize_t)c->ss &&
                     fsync(c->fd) == 0 ? 0 : -1;
        }
        /* a fresh run's mark gone: its DRBD fence goes too; a mark that stays (or a
         * takeover's, put back as the stopped run's) keeps it */
        if (!tk && (rc == 0 || rc == 1))
            (void)mxfs_off_drbd_fence_drop(c->fd, c->tool, c->device);
        fprintf(stderr, "%s: %s: refused: %s; %s\n", c->tool, c->device, why,
                rc == 0 ? "the mark is cleared, nothing else was written" :
                rc == 1 ? "the superblock was rewritten since the mark (by the node "
                          "now mounted), nothing else was written" :
                rc == -2 && mxfs_off_drbd_fenced ?
                           "the mark stays, and this run's DRBD fence with it (the fence "
                           "was undone, so no write here is the only one): when no "
                           "offline writer runs on any node, run the takeover on this "
                           "host (chk_mxfs -y -r, or mkfs_mxfs -f for a format)" :
                rc == -2 ? "the mark stays (no COMPARE AND WRITE here): the node now "
                           "mounted clears it with its next superblock write" :
                           c->toolcode == MXFS_OFF_TOOL_MKFS ?
                           "the mark could NOT be cleared: when no node has the volume "
                           "mounted and no offline writer runs, run mkfs_mxfs -f again" :
                           "the mark could NOT be cleared: when no node has the "
                           "volume mounted and no offline writer runs, run chk_mxfs "
                           "-y -r");
        c->held = false;
        c->refused = true;
        return kind == 1 ? -2 : kind == 3 ? -3 : -1;
    }
    mxfs_off_look_report(c->tool, c->device);
    mxfs_off_test_hold(c->tool, "claimed");
    return 0;
}

/* is the primary superblock sector still this run's mark? */
static inline bool mxfs_off_claim_still_held(struct mxfs_off_claim *c)
{
    uint8_t cur[4096] __attribute__((aligned(4096)));

    return c->held && mxfs_off_plat_read(c->dfd, c->sb_off, cur, c->ss, c->ss) == 0 &&
           memcmp(cur, c->mark, c->ss) == 0;
}

/*
 * A claim write's bytes on a SCSI LUN, executed at most once
 * (D-CHK-ADMIN-MPATH-WRITE-LATE-REQUEUE): chk_mxfs's repairs and mxfs_admin's
 * changes used to go out as ordinary writes, which dm-multipath requeues onto
 * another path after a path failure while the original can still be queued at
 * the target on the failed one; the original executing after a newer write of
 * the same block (a repair writing an AGF twice, a heartbeat record, a later
 * run's write) reverts it.  Whole logical blocks go out as passthrough WRITE(16)
 * with FUA, 64 KiB a command, as resize_mxfs's (mxfs_off_plat_write, which also
 * drops this host's page cache of them, so the tool's buffered reads see them);
 * a block the range covers only in part is read first (READ(16) FUA) and the
 * bytes laid over it.  Returns as mxfs_off_plat_write: 0 written; -2 not a SCSI
 * LUN here, or the control (the caller writes the ordinary way); -4 RESERVATION
 * CONFLICT (that command not executed); -1 failed, its outcome unknown (the run
 * stops, and nothing is rewritten the ordinary way).
 * MXFS_OFF_SG_WRITES=0 is the control: the ordinary write, as before.
 */
static inline int mxfs_off_plat_write_span(int fd, uint64_t off, const void *buf, size_t len)
{
    const uint32_t lbs = mxfs_off_lbs;
    const char *ctl = getenv("MXFS_OFF_SG_WRITES");
    uint64_t pos, end = off + len, bend;
    uint8_t *win = NULL;
    int rc = 0;

    if ((ctl && !strcmp(ctl, "0")) || !mxfs_off_is_blkdev || mxfs_off_sg != 1 || !lbs ||
        65536 % lbs)
        return -2;
    if (len == 0)
        return 0;
    if (posix_memalign((void **)&win, 4096, 65536) != 0)
        return -1;
    bend = (end + lbs - 1) / lbs * lbs;
    for (pos = off / lbs * lbs; pos < end && rc == 0; ) {
        uint64_t wend = pos + 65536 < bend ? pos + 65536 : bend;
        uint64_t lo = off > pos ? off : pos, hi = end < wend ? end : wend;

        if ((lo != pos || hi != wend) &&
            mxfs_off_plat_read(fd, pos, win, (uint32_t)(wend - pos), lbs) != 0) {
            rc = -1;
            break;
        }
        memcpy(win + (lo - pos), (const uint8_t *)buf + (lo - off), (size_t)(hi - lo));
        rc = mxfs_off_plat_write(fd, pos, win, (uint32_t)(wend - pos), lbs);
        pos = wend;
    }
    free(win);
    return rc;
}

/* the plain part of a claim write: by passthrough on a SCSI LUN (above), else the
 * ordinary way.  0 written; -1 not (said) */
static inline int mxfs_off_claim_plain(struct mxfs_off_claim *c, const void *b, size_t n,
                                       uint64_t o)
{
    int rc = mxfs_off_plat_write_span(c->fd, o, b, n);

    if (rc == -2)
        return pwrite(c->fd, b, n, (off_t)o) == (ssize_t)n ? 0 : -1;
    if (rc != 0)
        fprintf(stderr, "%s: %s: the passthrough write of %zu bytes at offset %llu %s\n",
                c->tool, c->device, n, (unsigned long long)o,
                rc == -4 ? "met RESERVATION CONFLICT: it was not made" :
                           "failed, its outcome unknown; nothing more is written");
    return rc == 0 ? 0 : -1;
}

/*
 * A write while the claim is held.  A write that covers the primary superblock
 * sector keeps the mark (sb_inprogress and the owner record put back into the
 * caller's image, its CRC recomputed) and lands by COMPARE AND WRITE from this
 * run's mark on SCSI; the rest of the write is a plain one (mxfs_off_claim_plain:
 * passthrough on a SCSI LUN).  0 written.
 */
static inline int mxfs_off_claim_write(struct mxfs_off_claim *c, const void *buf,
                                       size_t len, uint64_t off)
{
    const uint8_t *b = buf;

    if (!c->held)
        return -1;
    /* every write first finds the mark still this run's: where the mark had no
     * COMPARE AND WRITE (a non-SCSI device) two writers may both have marked,
     * and the one whose mark was overwritten stops before its next write */
    if (!mxfs_off_claim_still_held(c)) {
        fprintf(stderr, "%s: %s: the primary superblock is no longer this run's mark "
                "(another offline writer took it); stopping\n", c->tool, c->device);
        c->held = false;
        (void)mxfs_off_resv_drop(c->fd, c->tool, c->device);   /* no key without a mark */
        return -2;
    }
    /* and its reservation still this run's (THE RUN'S RESERVATION): one the target
     * dropped excludes nobody, so the run stops with its mark kept */
    if (mxfs_off_resv_check(c->fd, c->tool, c->device) != 0) {
        c->write_failed = true;
        return -1;
    }
    /* and on DRBD its fence still this run's (THE DRBD RUN FENCE): one undone lets
     * the peer's writes reach this replica, so the run stops with its mark kept
     * rather than write on blind until its release (review F1) */
    if (mxfs_off_drbd_fence_check(c->fd, c->tool, c->device) != 0) {
        c->write_failed = true;
        return -1;
    }
    {
        static bool stalled;        /* TEST ONLY: the first write, once */

        if (!stalled) {
            stalled = true;
            mxfs_off_test_hold(c->tool, "midwrite");
        }
    }
    if (off < c->sb_off + c->ss && off + len > c->sb_off) {
        uint8_t sec[4096] __attribute__((aligned(4096)));
        size_t pre, take;
        int rc;

        if (off > c->sb_off || off + len < c->sb_off + c->ss) {
            /* a partial write of the sector: onto the marked image */
            memcpy(sec, c->mark, c->ss);
            pre = off > c->sb_off ? (size_t)(off - c->sb_off) : 0;
            take = len - (off < c->sb_off ? (size_t)(c->sb_off - off) : 0);
            if (take > c->ss - pre)
                take = c->ss - pre;
            memcpy(sec + pre, b + (off < c->sb_off ? c->sb_off - off : 0), take);
        } else {
            memcpy(sec, b + (c->sb_off - off), c->ss);
        }
        sec[MXFS_OFF_SB_INPROGRESS] = c->mark[MXFS_OFF_SB_INPROGRESS];
        /* the owner record and the run generation, bytes 384..511 */
        memcpy(sec + MXFS_OFF_OWNER_OFF, c->mark + MXFS_OFF_OWNER_OFF,
               512 - MXFS_OFF_OWNER_OFF);
        mxfs_off_sb_set_crc(sec, c->ss);
        if (mxfs_off_claim_settle(c) != 0) {
            c->write_failed = true;
            return -1;              /* the mark stays: the run's writes did not all land */
        }
        rc = mxfs_off_plat_caw(c->fd, c->sb_off, c->mark, sec, c->ss);
        if (rc == -2)               /* not SCSI: still ours was checked above */
            rc = pwrite(c->fd, sec, c->ss, (off_t)c->sb_off) == (ssize_t)c->ss &&
                 fsync(c->fd) == 0 ? 0 : -1;
        if (rc == -1) {
            /* a write whose outcome is unknown: the platter says which */
            uint8_t cur[4096] __attribute__((aligned(4096)));

            if (mxfs_off_plat_read(c->dfd, c->sb_off, cur, c->ss, c->ss) == 0)
                rc = memcmp(cur, sec, c->ss) == 0 ? 0 :
                     memcmp(cur, c->mark, c->ss) == 0 ? -1 : 1;
        }
        if (rc == 1) {
            fprintf(stderr, "%s: %s: the primary superblock is no longer this run's "
                    "mark (another offline writer took it); stopping\n", c->tool,
                    c->device);
            c->held = false;
            (void)mxfs_off_resv_drop(c->fd, c->tool, c->device);   /* no key without a mark */
            return -2;
        }
        if (rc != 0) {
            /* not written, and the sector still this run's mark.  If the run
             * wrote before, the release keeps the mark (F3): a part-repaired
             * volume must not become mountable */
            fprintf(stderr, "%s: %s: the superblock write failed (the mark is still "
                    "this run's)\n", c->tool, c->device);
            if (c->wrote)
                c->write_failed = true;
            return -1;
        }
        memcpy(c->mark, sec, c->ss);
        c->wrote = true;
        /* the parts of the write before and after the sector */
        if (off < c->sb_off &&
            mxfs_off_claim_plain(c, b, (size_t)(c->sb_off - off), off) != 0) {
            c->write_failed = true;
            return -1;
        }
        if (off + len > c->sb_off + c->ss) {
            size_t skip = (size_t)(c->sb_off + c->ss - off);

            if (mxfs_off_claim_plain(c, b + skip, len - skip, off + skip) != 0) {
                c->write_failed = true;
                return -1;
            }
        }
        return 0;
    }
    if (mxfs_off_claim_plain(c, buf, len, off) != 0) {
        /* a passthrough write whose outcome is unknown may have landed, so even a
         * first write keeps the mark: a part-written volume must not become
         * mountable */
        if (c->wrote || (mxfs_off_is_blkdev && mxfs_off_sg == 1))
            c->write_failed = true;
        return -1;
    }
    c->wrote = true;
    return 0;
}

/* the mark cleared, from this run's mark: sb_inprogress 0, the owner record
 * gone, the run generation (MXOFFGEN, the sector's last 16 bytes) moved on */
static inline int mxfs_off_claim_release(struct mxfs_off_claim *c)
{
    uint8_t sec[4096] __attribute__((aligned(4096)));
    int rc;

    if (!c->held) {
        /* a claim that ended without its mark (another writer rewrote the sector,
         * or a takeover moved it on -- which preempted this key already): no key
         * stands without a mark (THE RUN'S RESERVATION; code review R2) */
        uint8_t cur[4096] __attribute__((aligned(4096)));

        if (!mxfs_off_own_key)
            return 0;
        /* a run that stopped with its mark kept (a failed write) keeps its key */
        if (c->ss && mxfs_off_plat_read(c->dfd, c->sb_off, cur, c->ss, c->ss) == 0 &&
            memcmp(cur, c->mark, c->ss) == 0)
            return 0;
        return mxfs_off_resv_drop(c->fd, c->tool, c->device) == 0 ? 0 : -1;
    }
    if (fcntl(c->fd, F_GETFD) < 0) {
        /* a caller defect: its descriptor closed while the claim was held */
        fprintf(stderr, "%s: %s: the claim's descriptor was closed before its "
                "release; the volume stays marked in progress: run chk_mxfs -y -r\n",
                c->tool, c->device);
        c->held = false;
        return -1;
    }
    /* a run whose writes did not all land keeps the volume marked (code review of
     * the claim, F2/F3): a part-repaired volume must not become mountable; this
     * run's own takeover finishes it */
    if (c->write_failed || mxfs_off_claim_settle(c) != 0) {
        fprintf(stderr, "%s: %s: a write of this run failed after it had written: the "
                "volume stays marked in progress.  When no offline writer runs on any "
                "node, run chk_mxfs -y -r on this host to finish it\n", c->tool,
                c->device);
        c->held = false;
        return -1;
    }
    mxfs_off_test_hold(c->tool, "prerelease");
    /* the reservation is asked once more after the run's last write
     * (D-OFFLINE-RUN-RESERVATION-DROPPED-BY-THE-TARGET-UNTIL-THE-NEXT-CHECK): each
     * write found it held before it wrote, and nothing found it held afterwards.
     * One the target dropped, or a PR CLEAR removed, since the last write's check
     * excluded no unregistered writer while that write landed, and the release then
     * cleared the mark over a run that cannot say its writes were made alone.  The
     * mark is kept instead, as after a failed write: this host's chk_mxfs -y -r
     * checks the volume again and finishes it.  This narrows the unseen window to
     * the instants between a check and the write behind it; it does not close it.
     * MXFS_OFF_RELEASE_RESV_CHECK=0 is the control: the release as before. */
    {
        const char *rs = getenv("MXFS_OFF_RELEASE_RESV_CHECK");

        if (!(rs && !strcmp(rs, "0")) &&
            mxfs_off_resv_check(c->fd, c->tool, c->device) != 0) {
            fprintf(stderr, "%s: %s: this run's reservation did not last to its end, so "
                    "another writer may have written beside it: the volume stays marked "
                    "in progress.  When no offline writer runs on any node, %s on this "
                    "host to check it again and finish it\n", c->tool, c->device,
                    mxfs_off_finish_hint(c->tool));
            c->held = false;
            return -1;
        }
    }
    /* the DRBD fence, likewise, must have lasted to the run's end: one undone (the
     * link reconnected, the peer no longer Outdated, its data received, the
     * generation identifiers moved) let the peer write beside the run, and the mark
     * stays for the takeover to check the volume again */
    if (mxfs_off_drbd_fence_check_full(c->fd, c->tool, c->device) != 0) {
        fprintf(stderr, "%s: %s: the volume stays marked in progress.  When no offline "
                "writer runs on any node, %s on this host to check it again and finish "
                "it\n", c->tool, c->device, mxfs_off_finish_hint(c->tool));
        c->held = false;
        return -1;
    }
    /* the run's key goes before its mark (THE RUN'S RESERVATION): a key that
     * cannot be let go keeps the mark, so no key stands without one */
    if (mxfs_off_resv_drop(c->fd, c->tool, c->device) != 0) {
        c->held = false;
        return -1;
    }
    memcpy(sec, c->mark, c->ss);
    sec[MXFS_OFF_SB_INPROGRESS] = 0;
    memset(sec + MXFS_OFF_OWNER_OFF, 0, sizeof(struct mxfs_off_owner));
    {
        const char *g = getenv("MXFS_OFF_CLAIM_GEN");

        if (g && !strcmp(g, "0"))
            /* the control: the generation left as the snapshot found it */
            memcpy(sec + MXFS_OFF_GEN_OFF, c->sb0 + MXFS_OFF_GEN_OFF,
                   sizeof(struct mxfs_off_gen));
        else
            mxfs_off_gen_set(sec, c->gen0 + 1);
    }
    mxfs_off_sb_set_crc(sec, c->ss);
    rc = mxfs_off_plat_caw(c->fd, c->sb_off, c->mark, sec, c->ss);
    if (rc == -2)
        rc = mxfs_off_claim_still_held(c) &&
             pwrite(c->fd, sec, c->ss, (off_t)c->sb_off) == (ssize_t)c->ss &&
             fsync(c->fd) == 0 ? 0 : 1;
    if (rc == -1 && mxfs_off_claim_still_held(c) == false) {
        uint8_t cur[4096] __attribute__((aligned(4096)));

        if (mxfs_off_plat_read(c->dfd, c->sb_off, cur, c->ss, c->ss) == 0 &&
            memcmp(cur, sec, c->ss) == 0)
            rc = 0;
    }
    c->held = false;
    if (rc != 0) {
        fprintf(stderr, "%s: %s: clearing this run's mark failed: the volume stays "
                "marked in progress; when no offline writer runs on any node, run "
                "chk_mxfs -y -r\n", c->tool, c->device);
        return -1;
    }
    /* the mark cleared: the DRBD link back, the run's writes resyncing to the peer */
    return mxfs_off_drbd_fence_drop(c->fd, c->tool, c->device) == 0 ? 0 : -1;
}

#endif /* MXFS_TOOLS_OFFLINE_H */
