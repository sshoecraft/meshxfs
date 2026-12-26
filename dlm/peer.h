/*
 * MXFS — Multinode XFS
 * Portable TCP peer connection management
 *
 * Manages TCP connections between cluster nodes for DLM lock traffic.
 * Per-peer receive threads handle message framing and dispatch.
 * An accept thread handles inbound connections with NODE_JOIN handshake.
 *
 * Ported from kernel/mxfs_peer.{c,h} — kernel socket API, kthreads,
 * and mutexes replaced with PAL TCP, threading, and mutex APIs.
 *
 * Copyright (c) 2026
 * SPDX-License-Identifier: GPL-2.0
 */

#ifndef MXFS_LIBMXFS_PEER_H
#define MXFS_LIBMXFS_PEER_H

#include "../pal/pal.h"
#include "../include/mxfs/mxfs_common.h"
#include "../include/mxfs/mxfs_dlm.h"
#include "static_peers.h"

/* Connection state for a single peer */
enum mxfs_conn_state {
    MXFS_CONN_DISCONNECTED = 0,
    MXFS_CONN_CONNECTING,
    MXFS_CONN_ACTIVE,
    /* a send failed with the connection closed or reset by the peer
     * (mxfs_peer_send_fail_drain): nothing more is sent, the receive thread
     * reads and dispatches what the peer queued before it closed, and the
     * connection is taken down at the end of that stream */
    MXFS_CONN_DRAINING,
};

/* Per-peer connection state */
struct mxfs_peer {
    mxfs_node_id_t      node_id;
    uint8_t             node_uuid[16];
    char                host[64];
    uint16_t            port;
    mxfs_sock_t         *sock;
    enum mxfs_conn_state state;
    mxfs_mutex_t        *send_lock;
    mxfs_thread_t       *recv_thread;
    uint64_t            last_seen;  /* mxfs_pal_time_ms() */
    /* when sock was installed (mxfs_pal_time_ms()): the line that reports a
     * connection taken down says how old it was, which is how a lap tells a
     * setup that met the other direction's from a reconnect after a drop */
    uint64_t            installed_ms;
    /* when recv_thread was stored */
    uint64_t            recv_started_ms;
    /* which setup installed sock ("accept" or "connect"), for the same line */
    const char          *installed_by;
    /*
     * The connection's TCP acknowledgement state, sampled right after each
     * send that succeeded, under send_lock while the socket cannot go away
     * (mxfs_pal_tcp_ack_state): when (ack_read_ms, 0 = not since the socket
     * was installed), segments unacknowledged, retransmissions of the oldest,
     * ms since the last acknowledgement, and probes sent since it.  A waiter
     * re-sends its request every second, so while it waits the sample is at
     * most about a second old; mxfs_peer_link_down reads it without the
     * socket.
     */
    uint64_t            ack_read_ms;
    uint32_t            ack_unacked;
    uint32_t            ack_retrans;
    uint32_t            ack_last_ms;
    uint32_t            ack_probes;
    /* the liveness profile sock's timers were last set with (1 two-node, 0
     * wider; pal mxfs_pal_tcp_set_liveness), under send_lock: written where
     * sock is installed and by mxfs_peer_liveness_tick */
    int                 liveness_two_node;
};

/* Message received callback */
typedef void (*mxfs_peer_msg_cb)(void *data, mxfs_node_id_t sender,
                                  void *msg, size_t len);

/* Peer disconnected callback */
typedef void (*mxfs_peer_disconnect_cb)(void *data, mxfs_node_id_t node_id);

/* Peer connected callback — fired when an inbound connection is accepted */
typedef void (*mxfs_peer_connect_cb)(void *data, mxfs_node_id_t node_id);

/* Per-mount peer networking context */
struct mxfs_peer_ctx {
    struct mxfs_peer    peers[MXFS_MAX_NODES];
    int                 peer_count;
    mxfs_sock_t         *listen_sock;
    mxfs_thread_t       *accept_thread;
    /* peers=: an inbound connection from an unlisted address is closed
     * before its handshake is read.  count 0 = accept any address. */
    struct mxfs_static_peers static_peers;
    mxfs_node_id_t      local_node_id;
    uint8_t             local_node_uuid[16];
    uint16_t            local_port;
    mxfs_volume_id_t    local_volume_id; /* multi-LUN: reject wrong-volume peers */
    volatile bool       running;
    mxfs_mutex_t        *peer_lock;
    mxfs_sock_t         *pending_sock; /* accept thread's in-progress socket */
    /* the lock network's liveness profile for this mount: 1 while its cluster
     * registers exactly two identities, 0 otherwise (mxfs_peer_set_two_node,
     * from dlm/v5_mount.c's TCP grace checker); a connection set up takes it */
    volatile int        two_node;

    mxfs_peer_msg_cb        msg_cb;
    void                    *msg_cb_data;
    mxfs_peer_disconnect_cb disconnect_cb;
    void                    *disconnect_cb_data;
    mxfs_peer_connect_cb    connect_cb;
    void                    *connect_cb_data;
};

/* Lifecycle */
struct mxfs_peer_ctx *mxfs_peer_init(mxfs_node_id_t node_id,
                                      const uint8_t *uuid,
                                      uint16_t port,
                                      mxfs_volume_id_t volume_id);
int  mxfs_peer_start(struct mxfs_peer_ctx *ctx);
/* The transport stops (connections closed, its own threads joined) and the
 * context stays valid: a send from a thread its owner has not joined yet gets
 * -ENOTCONN.  mxfs_peer_free releases it once no such thread is left;
 * mxfs_peer_shutdown is the two together. */
void mxfs_peer_stop(struct mxfs_peer_ctx *ctx);
void mxfs_peer_free(struct mxfs_peer_ctx *ctx);
void mxfs_peer_shutdown(struct mxfs_peer_ctx *ctx);

/* Peer management */
int  mxfs_peer_add(struct mxfs_peer_ctx *ctx, mxfs_node_id_t node_id,
                    const uint8_t *uuid, const char *host, uint16_t port);
int  mxfs_peer_connect(struct mxfs_peer_ctx *ctx, mxfs_node_id_t node_id);
int  mxfs_peer_connect_force(struct mxfs_peer_ctx *ctx, mxfs_node_id_t node_id);
int  mxfs_peer_send(struct mxfs_peer_ctx *ctx, mxfs_node_id_t node_id,
                     const void *msg, size_t len);
int  mxfs_peer_broadcast(struct mxfs_peer_ctx *ctx, const void *msg,
                          size_t len);

/* Query */
struct mxfs_peer *mxfs_peer_find(struct mxfs_peer_ctx *ctx,
                                  mxfs_node_id_t node_id);
bool mxfs_peer_is_connected(struct mxfs_peer_ctx *ctx,
                              mxfs_node_id_t node_id);
/*
 * Has the lock-network link to node_id stopped taking this node's messages?
 * 1 when the peer has no active connection (why "disconnected", *silent_ms
 * since its last message arrived), or when the sample taken after the last
 * send that succeeded showed data outstanding with its oldest segment
 * retransmitted and nothing acknowledged (why "unacked", *silent_ms the time
 * since the last acknowledgement, aged to now: only a send that succeeds
 * takes a new sample, so nothing since has shown the link recovered).  With
 * acq_unconfirmed_reach_probes, also when that sample counted two or more
 * probes since the last acknowledgement (why "probes", *silent_ms the same):
 * this host's stack could not put the data on the wire, or a keepalive went
 * unanswered.  0 when the link was acknowledging at its last sample, or there
 * is none.  When sample is not NULL it is filled with the sample's fields
 * whatever the answer ("un= rt= pr= la_ms= age_ms=", or why there is none),
 * for the line that reports the decision.
 */
int  mxfs_peer_link_down(struct mxfs_peer_ctx *ctx, mxfs_node_id_t node_id,
                         uint64_t *silent_ms, const char **why,
                         char *sample, size_t sample_len);

/*
 * The lock network's liveness profile (pal mxfs_pal_tcp_set_liveness): two_node
 * while the mount's cluster registers exactly two identities.  Connections set
 * up from now on take it; those already up are set again by
 * mxfs_peer_liveness_tick.  Returns true when the profile changed.
 */
bool mxfs_peer_set_two_node(struct mxfs_peer_ctx *ctx, bool two_node);
/*
 * Sets every connection whose timers were set with the other profile again,
 * waiting for nothing: a peer whose send is in progress (its send lock held),
 * or the peer table held, is left for the next call.  Returns how many
 * connections are still on the other profile or could not be looked at;
 * *applied, when not NULL, how many this call set.
 */
int  mxfs_peer_liveness_tick(struct mxfs_peer_ctx *ctx, int *applied);

/* Callback registration */
void mxfs_peer_set_msg_cb(struct mxfs_peer_ctx *ctx,
                            mxfs_peer_msg_cb cb, void *data);
void mxfs_peer_set_disconnect_cb(struct mxfs_peer_ctx *ctx,
                                   mxfs_peer_disconnect_cb cb, void *data);
/* peers=: set before mxfs_peer_start; NULL or empty accepts any address */
void mxfs_peer_set_static_peers(struct mxfs_peer_ctx *ctx,
                                const struct mxfs_static_peers *peers);
void mxfs_peer_set_connect_cb(struct mxfs_peer_ctx *ctx,
                                mxfs_peer_connect_cb cb, void *data);

#endif /* MXFS_LIBMXFS_PEER_H */
