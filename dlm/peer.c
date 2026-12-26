/*
 * MXFS — Multinode XFS
 * Portable TCP peer connection management
 *
 * Port of kernel/mxfs_peer.c to portable C. Uses PAL TCP APIs,
 * PAL threads for accept and per-peer receive loops, and PAL
 * mutex-serialized sends. Wire protocol is the same mxfs_dlm_msg_hdr
 * framing with NODE_JOIN handshake.
 *
 * Copyright (c) 2026
 * SPDX-License-Identifier: GPL-2.0
 */


#include "peer.h"
#include "dlm_user_compat.h"

#define MXFS_PEER_MAX_MSG_SIZE  8192

/*
 * A peer's socket and the handle of the thread that reads it change together,
 * under the peer's send_lock: whoever replaces a connection finds both, joins
 * the thread and only then closes the socket.  The handle used to be stored
 * after the lock that installed the socket had been dropped.  A setup in the
 * other direction that ran between the two found a socket with no handle,
 * closed it and installed its own, and the late store then wrote over that
 * setup's handle: the thread it had named read the same stream as its twin
 * until the connection ended, returned, and was joined by nobody (an unload
 * listed mxfs_peer_recv_fn created by the accept path, its function returned,
 * after eight nodes had mounted together on TCP).
 *
 * CONTROL BUILD ONLY (MXFS_KCFLAGS=-DMXFS_TEST_PEER_HANDLE_UNLOCKED): the
 * setup as it was, the handle stored outside the lock and the replaced
 * connection taken down once, so that a lap can show its mounts are ones for
 * which that setup loses a thread.  The source is the same, so the srcversion
 * is too: the line P-PEER-RECV-UNLOCKED, once a load, is what names the build.
 */
#ifdef MXFS_TEST_PEER_HANDLE_UNLOCKED
#define MXFS_PEER_HANDLE_LOCKED	0
#else
#define MXFS_PEER_HANDLE_LOCKED	1
#endif

/*
 * TEST ONLY.  Milliseconds an outbound setup waits between the install of
 * its socket and the creation of its receive thread, so that a lap puts the
 * inbound setup inside that window whenever both directions connect
 * (tests/peer_recv_orphan.sh).  0 = no wait.
 */
unsigned int mxfs_peer_recv_start_delay_ms;
module_param_named(peer_recv_start_delay_ms, mxfs_peer_recv_start_delay_ms,
		   uint, 0644);
MODULE_PARM_DESC(peer_recv_start_delay_ms,
		 "TEST ONLY: ms between the install of an outbound peer "
		 "connection's socket and the creation of its receive thread "
		 "(0 = none)");

/* stores of a receive thread's handle over one still stored */
static atomic_t mxfs_peer_recv_overwrites;
/* frames a receive thread refused for a bad magic or a bad length: the
 * stream from that peer was misframed (each refusal disconnects it) */
static atomic_t mxfs_peer_recv_bad_frame_n = ATOMIC_INIT(0);
module_param_named(peer_recv_bad_frame_n, mxfs_peer_recv_bad_frame_n.counter, int, 0444);
MODULE_PARM_DESC(peer_recv_bad_frame_n,
	"lock-network frames this node's receive threads refused for a bad magic or length");
/* connections a setup found installed after its join and took down too */
static atomic_t mxfs_peer_teardown_repeats;

/* ---- Internal helpers ---- */

static struct mxfs_peer *peer_find_locked(struct mxfs_peer_ctx *ctx,
					   mxfs_node_id_t node_id)
{
	int i;

	for (i = 0; i < ctx->peer_count; i++) {
		if (ctx->peers[i].node_id == node_id)
			return &ctx->peers[i];
	}
	return NULL;
}

/*
 * What a connection still held when this node tore it down: bytes received and
 * not yet read (inq), written and not yet acknowledged (outq), and of those never
 * sent (unsent).  A clean departure's last messages -- its releases and its
 * GOODBYE -- are lost if a teardown leaves them in either queue
 * (D-RELALL-PAGE-BATCH-GOODBYE-OVERTAKES-ITS-RELEASES-SURVIVOR-PURGES-THEM, H-RB1).
 * Under peer->send_lock with peer->sock set.
 */
static void peer_log_queued(struct mxfs_peer *peer, const char *tag, int err,
			    const char *why)
{
	uint32_t inq, outq, unsent;

	if (mxfs_pal_tcp_queued(peer->sock, &inq, &outq, &unsent))
		return;
	mxfs_pal_log(MXFS_LOG_WARN,
		     "mxfs: %s node=%u err=%d inq=%u outq=%u unsent=%u -- %s",
		     tag, peer->node_id, err, inq, outq, unsent, why);
}

/*
 * Handle peer disconnect: shutdown socket, set DISCONNECTED, fire callback.
 * Caller must NOT hold peer->send_lock.
 *
 * Bug 80: Use shutdown instead of close.  The socket is NOT freed here
 * because the recv thread may still be unwinding from kernel_recvmsg
 * after getting woken by the shutdown.  The socket will be properly
 * freed by the next connection setup (peer_connect_impl or accept
 * thread) which joins the recv thread first, or during mxfs_peer_shutdown.
 * Keeping peer->sock non-NULL also lets the next connection code know
 * it needs to join the recv thread and free the old socket.
 */
static void peer_handle_disconnect(struct mxfs_peer_ctx *ctx,
				    struct mxfs_peer *peer)
{
	mxfs_node_id_t node = peer->node_id;

	mxfs_pal_mutex_lock(peer->send_lock);
	if (peer->sock) {
		peer_log_queued(peer, "P-PEER-RX-DISCONNECT", 0,
				"the receive thread lost the connection");
		mxfs_pal_tcp_shutdown(peer->sock);
	}
	peer->state = MXFS_CONN_DISCONNECTED;
	mxfs_pal_mutex_unlock(peer->send_lock);

	if (ctx->disconnect_cb)
		ctx->disconnect_cb(ctx->disconnect_cb_data, node);
}

/* ---- Per-peer receive thread ---- */

struct mxfs_recv_data {
	struct mxfs_peer_ctx *ctx;
	mxfs_node_id_t node_id;
};

static void mxfs_peer_recv_fn(void *arg)
{
	struct mxfs_recv_data *rd = arg;
	struct mxfs_peer_ctx *ctx = rd->ctx;
	mxfs_node_id_t node_id = rd->node_id;
	struct mxfs_peer *peer;
	struct mxfs_dlm_msg_hdr hdr;
	uint8_t *msgbuf = NULL;
	int ret;
	bool draining = false;
	uint32_t drained = 0;

	mxfs_pal_free(rd);

	msgbuf = mxfs_pal_alloc(MXFS_PEER_MAX_MSG_SIZE);
	if (!msgbuf) {
		mxfs_pal_log(MXFS_LOG_ERR,
			     "peer: recv thread node %u: out of memory", node_id);
		return;
	}

	mxfs_pal_log(MXFS_LOG_DEBUG,
		     "peer: recv thread started for node %u", node_id);

	while (ctx->running) {
		mxfs_pal_mutex_lock(ctx->peer_lock);
		peer = peer_find_locked(ctx, node_id);
		/* a draining connection is read to its end
		 * (mxfs_peer_send_fail_drain) */
		if (!peer || (peer->state != MXFS_CONN_ACTIVE &&
			      peer->state != MXFS_CONN_DRAINING) || !peer->sock) {
			mxfs_pal_mutex_unlock(ctx->peer_lock);
			break;
		}
		draining = peer->state == MXFS_CONN_DRAINING;
		mxfs_pal_mutex_unlock(ctx->peer_lock);

		/* Read message header */
		ret = mxfs_pal_tcp_recv(peer->sock, &hdr, sizeof(hdr));
		if (ret == -EAGAIN && !draining) {
			/* Receive timeout -- peer may be slow. Loop back. */
			continue;
		}
		if (ret < 0) {
			if (!ctx->running)
				break;
			if (draining)
				mxfs_pal_log(MXFS_LOG_INFO,
					     "mxfs: P-PEER-DRAIN-END node=%u ret=%d drained=%u -- %s; the connection is taken down now",
					     node_id, ret, drained,
					     ret == -EAGAIN ? "nothing more arrived within a receive timeout" :
							      "the end of what the peer sent before it closed");
			else
				mxfs_pal_log(MXFS_LOG_INFO,
					     "peer: node %u disconnected",
					     node_id);
			peer_handle_disconnect(ctx, peer);
			break;
		}

		/* Validate magic */
		if (hdr.magic != MXFS_DLM_MAGIC) {
			atomic_inc_return(&mxfs_peer_recv_bad_frame_n);
			mxfs_pal_log(MXFS_LOG_WARN,
				     "peer: bad magic 0x%08x from node %u",
				     hdr.magic, node_id);
			peer_handle_disconnect(ctx, peer);
			break;
		}

		/* Validate length */
		if (hdr.length < sizeof(hdr) ||
		    hdr.length > MXFS_PEER_MAX_MSG_SIZE) {
			atomic_inc_return(&mxfs_peer_recv_bad_frame_n);
			mxfs_pal_log(MXFS_LOG_WARN,
				     "peer: bad length %u from node %u",
				     hdr.length, node_id);
			peer_handle_disconnect(ctx, peer);
			break;
		}

		/* Copy header into msgbuf, then read remaining payload */
		memcpy(msgbuf, &hdr, sizeof(hdr));

		if (hdr.length > sizeof(hdr)) {
			ret = mxfs_pal_tcp_recv(peer->sock,
						 msgbuf + sizeof(hdr),
						 hdr.length - sizeof(hdr));
			if (ret < 0) {
				if (!ctx->running)
					break;
				mxfs_pal_log(MXFS_LOG_INFO,
					     "peer: node %u disconnected",
					     node_id);
				peer_handle_disconnect(ctx, peer);
				break;
			}
		}

		peer->last_seen = mxfs_pal_time_ms();

		/* Dispatch to message callback */
		if (ctx->msg_cb)
			ctx->msg_cb(ctx->msg_cb_data, hdr.sender,
				    msgbuf, hdr.length);
		if (draining)
			drained++;
	}

	mxfs_pal_free(msgbuf);
	mxfs_pal_log(MXFS_LOG_DEBUG,
		     "peer: recv thread exiting for node %u", node_id);
}

/*
 * Start a receive thread for a peer whose socket the caller has just
 * installed, and store its handle.  Called with peer->send_lock held, in the
 * critical section of that install (the control build calls it after the
 * unlock, as the setup did).  The thread's creation returns once the thread
 * has started, before its function takes any lock, so making it under the
 * lock cannot wait on the lock.
 */
static int start_recv_thread(struct mxfs_peer_ctx *ctx, struct mxfs_peer *peer,
			     const char *who)
{
	struct mxfs_recv_data *rd;
	mxfs_thread_t *t;
	uint32_t delay_ms = READ_ONCE(mxfs_peer_recv_start_delay_ms);

	/* the outbound setup's window only: the accept thread serves every
	 * peer, and one that sleeps here answers no other's handshake, so no
	 * inbound setup arrives inside anybody's window */
	if (strcmp(who, "connect") != 0)
		delay_ms = 0;

	if (!MXFS_PEER_HANDLE_LOCKED) {
		static atomic_t named;

		if (atomic_inc_return(&named) == 1)
			mxfs_pal_log(MXFS_LOG_ERR,
				     "P-PEER-RECV-UNLOCKED control build: a "
				     "receive thread's handle is stored outside "
				     "the lock that installed its socket");
	}

	rd = mxfs_pal_alloc(sizeof(*rd));
	if (!rd)
		return -ENOMEM;

	rd->ctx = ctx;
	rd->node_id = peer->node_id;

	if (delay_ms)
		mxfs_pal_sleep_ms(delay_ms);

	t = mxfs_pal_thread_create_rt(mxfs_peer_recv_fn, rd);
	if (!t) {
		mxfs_pal_free(rd);
		return -ENOMEM;
	}

	/*
	 * Instrument: a handle still stored here names a thread nothing will
	 * join once this store has replaced it.  The locked setup takes the
	 * old connection down before it installs, so it finds none.
	 */
	if (peer->recv_thread)
		mxfs_pal_log(MXFS_LOG_ERR,
			     "P-PEER-RECV-OVERWRITE node=%u by=%s "
			     "old_pid=%d new_pid=%d delay_ms=%u n=%d -- a receive "
			     "thread's handle is stored over one still stored; "
			     "nothing joins the thread it named",
			     peer->node_id, who,
			     mxfs_pal_thread_pid(peer->recv_thread),
			     mxfs_pal_thread_pid(t), delay_ms,
			     atomic_inc_return(&mxfs_peer_recv_overwrites));
	peer->recv_thread = t;
	peer->recv_started_ms = mxfs_pal_time_ms();

	return 0;
}

/*
 * Take down whatever connection the peer still has: shut its socket down,
 * join the thread that read it, then close it.  Called and returns with
 * peer->send_lock held, and with ctx->peer_lock held too when the caller
 * says it holds it; both are dropped for the join, so a setup in the other
 * direction can install a connection meanwhile.  That one is taken down as
 * well, until nothing is installed: the caller installs over nothing.  With
 * keep_live a connection that is active is left as it is, for the outbound
 * setup, which gives way to a live inbound one.  The control build takes
 * down what it found once, as the setup did.
 */
static void peer_teardown_locked(struct mxfs_peer_ctx *ctx,
				 struct mxfs_peer *peer, bool peer_lock_held,
				 bool keep_live, const char *who)
{
	int rounds = 0;

	while (peer->sock || peer->recv_thread) {
		mxfs_sock_t *old_sock = peer->sock;
		mxfs_thread_t *old_thread = peer->recv_thread;

		if (keep_live && peer->state == MXFS_CONN_ACTIVE && peer->sock)
			break;
		/*
		 * Instrument.  since_start_ms says how long the thread's
		 * handle had been stored (-1: none was): a connection taken
		 * down with no handle, or with one stored a moment before,
		 * is one whose setup the other direction's met.
		 */
		mxfs_pal_log(MXFS_LOG_INFO,
			     "P-PEER-REPLACED node=%u by=%s inst_by=%s state=%d "
			     "sock=%d thread_pid=%d age_ms=%llu "
			     "since_start_ms=%lld delay_ms=%u",
			     peer->node_id, who,
			     old_sock && peer->installed_by ?
				peer->installed_by : "none",
			     (int)peer->state,
			     old_sock ? 1 : 0, mxfs_pal_thread_pid(old_thread),
			     (unsigned long long)(old_sock && peer->installed_ms ?
				mxfs_pal_time_ms() - peer->installed_ms : 0),
			     old_thread ? (long long)(mxfs_pal_time_ms() -
						      peer->recv_started_ms) : -1LL,
			     READ_ONCE(mxfs_peer_recv_start_delay_ms));
		if (rounds++ > 0) {
			if (!MXFS_PEER_HANDLE_LOCKED)
				break;
			mxfs_pal_log(MXFS_LOG_WARN,
				     "P-PEER-TEARDOWN-REPEAT node=%u by=%s "
				     "round=%d sock=%d thread_pid=%d n=%d -- a "
				     "connection was installed while the one "
				     "before it was being joined; taken down too",
				     peer->node_id, who, rounds,
				     old_sock ? 1 : 0,
				     mxfs_pal_thread_pid(old_thread),
				     atomic_inc_return(&mxfs_peer_teardown_repeats));
		}

		/* Shutdown unblocks a thread waiting in tcp_recv; the socket
		 * is freed only after that thread has been joined. */
		if (old_sock)
			mxfs_pal_tcp_shutdown(old_sock);
		peer->sock = NULL;
		peer->recv_thread = NULL;

		mxfs_pal_mutex_unlock(peer->send_lock);
		if (peer_lock_held)
			mxfs_pal_mutex_unlock(ctx->peer_lock);
		if (old_thread)
			mxfs_pal_thread_join(old_thread);
		if (old_sock)
			mxfs_pal_tcp_close(old_sock);
		if (peer_lock_held)
			mxfs_pal_mutex_lock(ctx->peer_lock);
		mxfs_pal_mutex_lock(peer->send_lock);
	}
}

/* ---- Accept thread ---- */

static void mxfs_peer_accept_fn(void *arg)
{
	struct mxfs_peer_ctx *ctx = arg;
	mxfs_sock_t *newsock;
	struct mxfs_dlm_node_msg join;
	struct mxfs_dlm_node_msg reply;
	struct mxfs_peer *peer;
	mxfs_node_id_t sender;
	int ret, liveness;

	mxfs_pal_log(MXFS_LOG_DEBUG,
		     "peer: accept thread started on port %u",
		     ctx->local_port);

	while (ctx->running) {
		newsock = mxfs_pal_tcp_accept(ctx->listen_sock);
		if (!newsock) {
			if (!ctx->running)
				break;
			/* Accept failed or timeout — retry */
			mxfs_pal_sleep_ms(100);
			continue;
		}

		/* Check running again — shutdown may have fired between
		 * kernel_accept returning and here */
		if (!ctx->running) {
			mxfs_pal_tcp_close(newsock);
			break;
		}

		/* peers= (exclusive): only the listed addresses are the cluster */
		if (mxfs_static_peers_exclusive(&ctx->static_peers)) {
			char from[64] = "";

			if (mxfs_pal_tcp_getpeername(newsock, from, sizeof(from)) < 0 ||
			    !mxfs_static_peers_admit(&ctx->static_peers, from)) {
				mxfs_pal_log(MXFS_LOG_WARN,
					     "mxfs: P-PEERS-REFUSED connection from %s, "
					     "which is not in peers=",
					     from[0] ? from : "(unknown address)");
				mxfs_pal_tcp_close(newsock);
				continue;
			}
		}

		/* the profile the socket is set with, recorded where it is
		 * installed so mxfs_peer_liveness_tick sees a change since */
		liveness = ctx->two_node;
		mxfs_pal_tcp_set_opts(newsock, liveness);

		/* Publish newsock so shutdown can wake us if we block
		 * in the handshake recv below. Without this, the accept
		 * thread can hang forever in tcp_recv on a socket that
		 * the shutdown path doesn't know about. */
		ctx->pending_sock = newsock;

		/* Read NODE_JOIN handshake */
		ret = mxfs_pal_tcp_recv(newsock, &join, sizeof(join));
		if (ret < 0) {
			ctx->pending_sock = NULL;
			if (!ctx->running) {
				mxfs_pal_tcp_close(newsock);
				break;
			}
			mxfs_pal_log(MXFS_LOG_WARN,
				     "peer: handshake read failed: %d", ret);
			mxfs_pal_tcp_close(newsock);
			continue;
		}

		/* Handshake received — clear pending before further processing */
		ctx->pending_sock = NULL;

		if (!ctx->running) {
			mxfs_pal_tcp_close(newsock);
			break;
		}

		if (join.hdr.magic != MXFS_DLM_MAGIC) {
			mxfs_pal_log(MXFS_LOG_WARN,
				     "peer: bad handshake magic 0x%08x",
				     join.hdr.magic);
			mxfs_pal_tcp_close(newsock);
			continue;
		}

		if (join.hdr.type != MXFS_MSG_NODE_JOIN) {
			mxfs_pal_log(MXFS_LOG_WARN,
				     "peer: expected NODE_JOIN, got %u",
				     join.hdr.type);
			mxfs_pal_tcp_close(newsock);
			continue;
		}

		/* A connection for a different volume is closed.  The host's
		 * shared listener already routes every connection to the
		 * mount whose volume its NODE_JOIN names, so in the kernel
		 * this only catches a connector that changed its mind between
		 * the routing peek and this read. */
		if (join.volume_id != 0 &&
		    ctx->local_volume_id != 0 &&
		    join.volume_id != ctx->local_volume_id) {
			mxfs_pal_log(MXFS_LOG_DEBUG,
				     "peer: rejecting node %u "
				     "(volume 0x%llx != ours 0x%llx)",
				     join.hdr.sender,
				     (unsigned long long)join.volume_id,
				     (unsigned long long)ctx->local_volume_id);
			mxfs_pal_tcp_close(newsock);
			continue;
		}

		sender = join.hdr.sender;

		/* Send NODE_JOIN reply */
		memset(&reply, 0, sizeof(reply));
		reply.hdr.magic = MXFS_DLM_MAGIC;
		reply.hdr.version = MXFS_DLM_VERSION;
		reply.hdr.type = MXFS_MSG_NODE_JOIN;
		reply.hdr.length = sizeof(reply);
		reply.hdr.sender = ctx->local_node_id;
		reply.hdr.target = sender;
		reply.port = ctx->local_port;
		reply.volume_id = ctx->local_volume_id;
		memcpy(reply.name, ctx->local_node_uuid,
		       sizeof(ctx->local_node_uuid) < sizeof(reply.name) ?
		       sizeof(ctx->local_node_uuid) : sizeof(reply.name));

		ret = mxfs_pal_tcp_send(newsock, &reply, sizeof(reply));
		if (ret < 0) {
			mxfs_pal_log(MXFS_LOG_WARN,
				     "peer: handshake reply to node %u failed: %d",
				     sender, ret);
			mxfs_pal_tcp_close(newsock);
			continue;
		}

		mxfs_pal_mutex_lock(ctx->peer_lock);

		/* Find or dynamically add this peer */
		peer = peer_find_locked(ctx, sender);
		if (!peer) {
			if (ctx->peer_count >= MXFS_MAX_NODES) {
				mxfs_pal_mutex_unlock(ctx->peer_lock);
				mxfs_pal_log(MXFS_LOG_WARN,
					     "peer: cannot add node %u, max peers reached",
					     sender);
				mxfs_pal_tcp_close(newsock);
				continue;
			}
			peer = &ctx->peers[ctx->peer_count];
			memset(peer, 0, sizeof(*peer));
			peer->node_id = sender;
			peer->port = join.port;
			peer->state = MXFS_CONN_DISCONNECTED;
			peer->send_lock = mxfs_pal_mutex_create();
			ctx->peer_count++;
			mxfs_pal_log(MXFS_LOG_DEBUG,
				     "peer: dynamically added node %u", sender);
		}

		/* Replace any existing connection: its socket is shut down,
		 * the thread that read it joined, and only then is it
		 * closed. */
		mxfs_pal_mutex_lock(peer->send_lock);
		peer_teardown_locked(ctx, peer, true, false, "accept");

		peer->sock = newsock;
		peer->state = MXFS_CONN_ACTIVE;
		peer->last_seen = mxfs_pal_time_ms();
		peer->installed_ms = peer->last_seen;
		peer->installed_by = "accept";
		peer->ack_read_ms = 0;
		peer->liveness_two_node = liveness;

		/* Bug 65: Extract the remote IP from the accepted socket
		 * and store it in the peer entry. Without this, if the
		 * connection drops and outbound fallback reconnection is
		 * attempted, peer->host is empty and the connect call
		 * fails (connects to ":7600"). Always update the host
		 * field to reflect the current IP of this peer. */
		{
			char addr[64];
			if (mxfs_pal_tcp_getpeername(newsock, addr,
						     sizeof(addr)) == 0) {
				snprintf(peer->host, sizeof(peer->host), "%s", addr);
			}
		}

		/* Start recv thread for this peer, its handle stored in the
		 * critical section that installed the socket it reads */
		if (MXFS_PEER_HANDLE_LOCKED) {
			mxfs_pal_mutex_unlock(ctx->peer_lock);
			ret = start_recv_thread(ctx, peer, "accept");
			mxfs_pal_mutex_unlock(peer->send_lock);
		} else {
			mxfs_pal_mutex_unlock(peer->send_lock);
			mxfs_pal_mutex_unlock(ctx->peer_lock);
			ret = start_recv_thread(ctx, peer, "accept");
		}
		if (ret < 0) {
			mxfs_pal_log(MXFS_LOG_ERR,
				     "peer: failed to start recv thread "
				     "for node %u: %d", sender, ret);
			peer_handle_disconnect(ctx, peer);
			continue;
		}

		mxfs_pal_log(MXFS_LOG_DEBUG,
			     "peer: node %u connected (inbound) from %s",
			     sender, peer->host);

		/* Notify mount layer about the new inbound peer so it can
		 * register with lease manager and update DLM active nodes.
		 * This is essential for fallback connections where the
		 * higher-ID node connects to us but we never discovered
		 * it via multicast (asymmetric multicast). */
		if (ctx->connect_cb)
			ctx->connect_cb(ctx->connect_cb_data, sender);
	}

	mxfs_pal_log(MXFS_LOG_DEBUG, "peer: accept thread exiting");
}

/* ---- Public API ---- */

struct mxfs_peer_ctx *mxfs_peer_init(mxfs_node_id_t node_id,
				      const uint8_t *uuid,
				      uint16_t port,
				      mxfs_volume_id_t volume_id)
{
	struct mxfs_peer_ctx *ctx;
	int i;

	ctx = mxfs_pal_alloc(sizeof(*ctx));
	if (!ctx)
		return NULL;

	memset(ctx, 0, sizeof(*ctx));
	ctx->local_node_id = node_id;
	if (uuid)
		memcpy(ctx->local_node_uuid, uuid, 16);
	ctx->local_port = port;
	ctx->local_volume_id = volume_id;
	ctx->running = false;
	ctx->peer_count = 0;
	ctx->listen_sock = NULL;
	ctx->accept_thread = NULL;
	ctx->pending_sock = NULL;

	ctx->peer_lock = mxfs_pal_mutex_create();
	if (!ctx->peer_lock) {
		mxfs_pal_free(ctx);
		return NULL;
	}

	/* Initialize all peer slots */
	for (i = 0; i < MXFS_MAX_NODES; i++) {
		ctx->peers[i].state = MXFS_CONN_DISCONNECTED;
		ctx->peers[i].sock = NULL;
		ctx->peers[i].recv_thread = NULL;
		ctx->peers[i].send_lock = mxfs_pal_mutex_create();
	}

	/*
	 * Listen on the host's shared port, routed by volume: every filesystem
	 * this host mounts listens on the same port, and the connector's first
	 * message, its NODE_JOIN, carries the volume it is for.
	 */
	ctx->listen_sock = mxfs_pal_tcp_listen_keyed(port, &ctx->local_volume_id,
						     offsetof(struct mxfs_dlm_node_msg, volume_id),
						     sizeof(ctx->local_volume_id));
	if (!ctx->listen_sock) {
		mxfs_pal_log(MXFS_LOG_ERR,
			     "peer: listen on port %u failed", port);
		for (i = 0; i < MXFS_MAX_NODES; i++) {
			if (ctx->peers[i].send_lock)
				mxfs_pal_mutex_destroy(ctx->peers[i].send_lock);
		}
		mxfs_pal_mutex_destroy(ctx->peer_lock);
		mxfs_pal_free(ctx);
		return NULL;
	}

	ctx->running = true;

	mxfs_pal_log(MXFS_LOG_DEBUG,
		     "peer: listening on port %u for node %u",
		     port, node_id);
	return ctx;
}

void mxfs_peer_set_static_peers(struct mxfs_peer_ctx *ctx,
				const struct mxfs_static_peers *peers)
{
	if (ctx && mxfs_static_peers_active(peers))
		ctx->static_peers = *peers;
}

int mxfs_peer_start(struct mxfs_peer_ctx *ctx)
{
	if (!ctx || !ctx->running)
		return -EINVAL;

	ctx->accept_thread = mxfs_pal_thread_create_rt(mxfs_peer_accept_fn, ctx);
	if (!ctx->accept_thread) {
		mxfs_pal_log(MXFS_LOG_ERR,
			     "peer: failed to start accept thread");
		return -ENOMEM;
	}

	return 0;
}

/*
 * The transport stops; its context stays.  Every connection is shut down and
 * closed and every thread this layer started (accept, receive) is joined, so
 * nothing it owns runs or reaches the network any more, but its locks and its
 * peer table stay valid: a send or broadcast from a thread the owner has not
 * joined yet finds no connection (-ENOTCONN) instead of freed memory.  The
 * owner frees the context with mxfs_peer_free once no such thread is left.
 *
 * (D-PEER-TRANSPORT-FREED-UNDER-A-SENDING-LOCK-WORKER-UMOUNT-HANGS-ON-FREED-
 * MUTEX) The v5 teardown used to free the context here and then join the
 * workers that process peers' releases and hand-offs; one still sending a
 * release's acknowledgement through it locked a send_lock this function had
 * already kfree'd, slept on it for good, and its unmount never returned.
 */
void mxfs_peer_stop(struct mxfs_peer_ctx *ctx)
{
	int i;

	if (!ctx)
		return;

	ctx->running = false;

	/* Phase 0: shutdown ALL peer sockets BEFORE joining the accept thread.
	 *
	 * With 3+ nodes, the accept thread may be in mxfs_pal_thread_join()
	 * joining an old recv thread (when replacing a reconnected peer at
	 * line ~293 of the accept loop).  That old recv thread is blocked in
	 * mxfs_pal_tcp_recv() on the OLD socket.  If we try to join the
	 * accept thread first (before shutting down peer sockets), the
	 * accept thread hangs waiting for the recv thread, which hangs
	 * waiting for data on a socket nobody ever shuts down.
	 *
	 * Fix: shut down all peer sockets first so any recv thread blocked
	 * in tcp_recv will wake up and exit.  Then the accept thread (which
	 * may be joining one of those recv threads) can proceed and exit
	 * when it checks running==false. */
	for (i = 0; i < ctx->peer_count; i++) {
		struct mxfs_peer *peer = &ctx->peers[i];

		mxfs_pal_mutex_lock(peer->send_lock);
		if (peer->sock) {
			peer_log_queued(peer, "P-PEER-STOP-SHUT", 0,
					"this node's peer layer stops: the connection is shut down "
					"with these bytes queued");
			mxfs_pal_tcp_shutdown(peer->sock);
		}
		mxfs_pal_mutex_unlock(peer->send_lock);
	}

	/* Shutdown the listen socket to wake the accept thread blocked
	 * in kernel_accept.  We must NOT free the socket yet because
	 * the accept thread still references it.  The shutdown unblocks
	 * kernel_accept so the thread can notice running==false and exit. */
	if (ctx->listen_sock)
		mxfs_pal_tcp_shutdown(ctx->listen_sock);

	/* Shutdown the pending socket if the accept thread is blocked
	 * in tcp_recv reading a NODE_JOIN handshake from a newly
	 * accepted connection.  With 3+ nodes, inbound connections
	 * arrive frequently and the accept thread spends significant
	 * time blocked here.  Without this, the accept thread hangs
	 * forever because nobody else knows about this socket. */
	if (ctx->pending_sock)
		mxfs_pal_tcp_shutdown(ctx->pending_sock);

	/* Join the accept thread — it will exit after seeing running==false.
	 * Safe now because all recv threads have been woken (Phase 0). */
	if (ctx->accept_thread) {
		mxfs_pal_thread_join(ctx->accept_thread);
		ctx->accept_thread = NULL;
	}

	/* Now safe to close and free the listen socket */
	if (ctx->listen_sock) {
		mxfs_pal_tcp_close(ctx->listen_sock);
		ctx->listen_sock = NULL;
	}

	/* Phase 1 (already done in Phase 0 above): peer sockets are shut down.
	 *
	 * Phase 2: join recv threads, then close+free sockets.
	 * Some recv threads may have already been joined by the accept thread
	 * during replacement — their recv_thread pointer is NULL. */
	for (i = 0; i < ctx->peer_count; i++) {
		struct mxfs_peer *peer = &ctx->peers[i];

		if (peer->recv_thread) {
			mxfs_pal_thread_join(peer->recv_thread);
			peer->recv_thread = NULL;
		}

		mxfs_pal_mutex_lock(peer->send_lock);
		if (peer->sock) {
			/* a close with received bytes unread resets the connection,
			 * and a reset discards what is still unsent */
			peer_log_queued(peer, "P-PEER-STOP-CLOSE", 0,
					"the connection is closed with these bytes queued; unsent "
					"bytes never reach the peer if inq is not 0");
			mxfs_pal_tcp_close(peer->sock);
			peer->sock = NULL;
		}
		mxfs_pal_mutex_unlock(peer->send_lock);

		peer->state = MXFS_CONN_DISCONNECTED;
	}
}

/* After mxfs_peer_stop, once no thread that can send through ctx is left. */
void mxfs_peer_free(struct mxfs_peer_ctx *ctx)
{
	int i;

	if (!ctx)
		return;

	/* Clean up mutexes */
	for (i = 0; i < MXFS_MAX_NODES; i++) {
		if (ctx->peers[i].send_lock) {
			mxfs_pal_mutex_destroy(ctx->peers[i].send_lock);
			ctx->peers[i].send_lock = NULL;
		}
	}

	mxfs_pal_mutex_destroy(ctx->peer_lock);
	mxfs_pal_free(ctx);

	mxfs_pal_log(MXFS_LOG_DEBUG, "peer: shutdown complete");
}

/* For an owner with no thread of its own that can still send through ctx. */
void mxfs_peer_shutdown(struct mxfs_peer_ctx *ctx)
{
	mxfs_peer_stop(ctx);
	mxfs_peer_free(ctx);
}

int mxfs_peer_add(struct mxfs_peer_ctx *ctx, mxfs_node_id_t node_id,
		   const uint8_t *uuid, const char *host, uint16_t port)
{
	struct mxfs_peer *peer;
	int i;

	if (!ctx || !host)
		return -EINVAL;

	mxfs_pal_mutex_lock(ctx->peer_lock);

	if (ctx->peer_count >= MXFS_MAX_NODES) {
		mxfs_pal_mutex_unlock(ctx->peer_lock);
		mxfs_pal_log(MXFS_LOG_ERR,
			     "peer: cannot add node %u, max peers reached",
			     node_id);
		return -ENOSPC;
	}

	/* Check for duplicate */
	for (i = 0; i < ctx->peer_count; i++) {
		if (ctx->peers[i].node_id == node_id) {
			mxfs_pal_mutex_unlock(ctx->peer_lock);
			mxfs_pal_log(MXFS_LOG_DEBUG,
				     "peer: node %u already registered", node_id);
			return -EEXIST;
		}
	}

	peer = &ctx->peers[ctx->peer_count];
	memset(peer, 0, sizeof(*peer));
	peer->node_id = node_id;
	if (uuid)
		memcpy(peer->node_uuid, uuid, 16);
	snprintf(peer->host, sizeof(peer->host), "%s", host);
	peer->port = port;
	peer->sock = NULL;
	peer->state = MXFS_CONN_DISCONNECTED;
	peer->recv_thread = NULL;
	peer->last_seen = 0;
	peer->ack_read_ms = 0;
	peer->send_lock = mxfs_pal_mutex_create();

	ctx->peer_count++;

	mxfs_pal_mutex_unlock(ctx->peer_lock);

	mxfs_pal_log(MXFS_LOG_DEBUG,
		     "peer: added node %u at %s:%u", node_id, host, port);
	return 0;
}

/*
 * peer_connect_impl — shared implementation for peer connect.
 * If skip_id_check is true, bypass the lower-ID-initiates rule
 * (used as a fallback when multicast is asymmetric).
 */
static int peer_connect_impl(struct mxfs_peer_ctx *ctx,
			      mxfs_node_id_t node_id,
			      bool skip_id_check)
{
	struct mxfs_peer *peer;
	mxfs_sock_t *sock;
	struct mxfs_dlm_node_msg join;
	struct mxfs_dlm_node_msg reply;
	int ret, liveness;

	if (!ctx)
		return -EINVAL;

	/*
	 * Lower-ID-initiates convention: only the node with the lower
	 * node_id initiates the outbound connection. Skip when caller
	 * requests force mode (asymmetric multicast fallback).
	 */
	if (!skip_id_check && ctx->local_node_id >= node_id)
		return 0;

	mxfs_pal_mutex_lock(ctx->peer_lock);
	peer = peer_find_locked(ctx, node_id);
	if (!peer) {
		mxfs_pal_mutex_unlock(ctx->peer_lock);
		mxfs_pal_log(MXFS_LOG_ERR,
			     "peer: cannot connect to unknown node %u", node_id);
		return -ENOENT;
	}
	mxfs_pal_mutex_unlock(ctx->peer_lock);

	mxfs_pal_mutex_lock(peer->send_lock);

	/* Already connected */
	if (peer->state == MXFS_CONN_ACTIVE && peer->sock) {
		mxfs_pal_mutex_unlock(peer->send_lock);
		return 0;
	}
	/* Its receive thread is still reading what the peer sent before it
	 * closed (mxfs_peer_send_fail_drain); taking it down now would throw
	 * that away.  The drain ends at the end of that stream, and the next
	 * discovery connects. */
	if (peer->state == MXFS_CONN_DRAINING && peer->sock) {
		mxfs_pal_mutex_unlock(peer->send_lock);
		mxfs_pal_log(MXFS_LOG_DEBUG,
			     "peer: node %u connection is draining, connect deferred",
			     node_id);
		return -EAGAIN;
	}

	/*
	 * Take the stale connection down: shut its socket down, join the
	 * thread that read it, then free it.  The lock is dropped for the
	 * join, so the accept thread may have accepted a new inbound
	 * connection from this peer meanwhile, installed its socket and
	 * started its recv thread (Bug 80).  A live one is kept and the
	 * outbound connect skipped; one that has already ended is taken
	 * down like the first.
	 */
	peer->state = MXFS_CONN_CONNECTING;
	peer_teardown_locked(ctx, peer, false, true, "connect");
	if (peer->state == MXFS_CONN_ACTIVE && peer->sock) {
		mxfs_pal_mutex_unlock(peer->send_lock);
		mxfs_pal_log(MXFS_LOG_DEBUG,
			     "peer: node %u already reconnected (inbound) "
			     "while joining old thread, skipping outbound connect",
			     node_id);
		return 0;
	}
	mxfs_pal_mutex_unlock(peer->send_lock);

	mxfs_pal_log(MXFS_LOG_DEBUG,
		     "peer: %sconnecting to node %u at %s:%u",
		     skip_id_check ? "fallback " : "",
		     node_id, peer->host, peer->port);

	/* Create TCP connection */
	sock = mxfs_pal_tcp_connect(peer->host, peer->port);
	if (!sock) {
		mxfs_pal_log(MXFS_LOG_WARN,
			     "mxfs: connection to cluster node %u failed "
			     "(will retry on next discovery)", node_id);
		mxfs_pal_mutex_lock(peer->send_lock);
		peer->state = MXFS_CONN_DISCONNECTED;
		mxfs_pal_mutex_unlock(peer->send_lock);
		return -ECONNREFUSED;
	}

	/* the profile the socket is set with, recorded where it is installed so
	 * mxfs_peer_liveness_tick sees a change since */
	liveness = ctx->two_node;
	mxfs_pal_tcp_set_opts(sock, liveness);

	/* Send NODE_JOIN handshake */
	memset(&join, 0, sizeof(join));
	join.hdr.magic = MXFS_DLM_MAGIC;
	join.hdr.version = MXFS_DLM_VERSION;
	join.hdr.type = MXFS_MSG_NODE_JOIN;
	join.hdr.length = sizeof(join);
	join.hdr.sender = ctx->local_node_id;
	join.hdr.target = node_id;
	join.port = ctx->local_port;
	join.volume_id = ctx->local_volume_id;
	memcpy(join.name, ctx->local_node_uuid,
	       sizeof(ctx->local_node_uuid) < sizeof(join.name) ?
	       sizeof(ctx->local_node_uuid) : sizeof(join.name));

	ret = mxfs_pal_tcp_send(sock, &join, sizeof(join));
	if (ret < 0) {
		mxfs_pal_log(MXFS_LOG_ERR,
			     "peer: handshake write to node %u failed: %d",
			     node_id, ret);
		mxfs_pal_tcp_close(sock);
		mxfs_pal_mutex_lock(peer->send_lock);
		peer->state = MXFS_CONN_DISCONNECTED;
		mxfs_pal_mutex_unlock(peer->send_lock);
		return ret;
	}

	/* Read NODE_JOIN reply */
	ret = mxfs_pal_tcp_recv(sock, &reply, sizeof(reply));
	if (ret < 0) {
		/*
		 * A reset here is the peer's host refusing the connection, not a
		 * failure of this join.  The host routes every connection on its
		 * shared port to the mount whose volume the NODE_JOIN names, and
		 * one for a volume none of its mounts listens for (yet) is closed
		 * with the NODE_JOIN still unread, which resets it ('a connection
		 * for no filesystem mounted here; closed', debug level there).
		 * Two hosts starting their mounts of a volume at once meet that
		 * whenever the first connect beats the peer's listener (physical
		 * DRBD pair, 0.90.116: this read failed -104 and the join was
		 * installed 0.1 ms later).  The next discovery retries it, as for
		 * any connection that does not complete.
		 */
		if (ret == -ECONNRESET)
			mxfs_pal_log(MXFS_LOG_INFO,
				     "peer: node %u reset the handshake: its host has "
				     "no mount of this volume listening yet (or the "
				     "connection was lost); retrying on the next "
				     "discovery", node_id);
		else
			mxfs_pal_log(MXFS_LOG_ERR,
				     "peer: handshake reply from node %u failed: %d",
				     node_id, ret);
		mxfs_pal_tcp_close(sock);
		mxfs_pal_mutex_lock(peer->send_lock);
		peer->state = MXFS_CONN_DISCONNECTED;
		mxfs_pal_mutex_unlock(peer->send_lock);
		return ret;
	}

	if (reply.hdr.magic != MXFS_DLM_MAGIC ||
	    reply.hdr.type != MXFS_MSG_NODE_JOIN) {
		mxfs_pal_log(MXFS_LOG_WARN,
			     "peer: bad handshake reply from node %u", node_id);
		mxfs_pal_tcp_close(sock);
		mxfs_pal_mutex_lock(peer->send_lock);
		peer->state = MXFS_CONN_DISCONNECTED;
		mxfs_pal_mutex_unlock(peer->send_lock);
		return -EPROTO;
	}

	/* The reply must come from the mount of our volume: a peer whose
	 * module predates routed listeners may still hand this connection to
	 * another filesystem's accept loop. */
	if (reply.volume_id != 0 &&
	    ctx->local_volume_id != 0 &&
	    reply.volume_id != ctx->local_volume_id) {
		mxfs_pal_log(MXFS_LOG_DEBUG,
			     "peer: reply from node %u is for volume 0x%llx "
			     "(ours 0x%llx), retrying",
			     node_id,
			     (unsigned long long)reply.volume_id,
			     (unsigned long long)ctx->local_volume_id);
		mxfs_pal_tcp_close(sock);
		mxfs_pal_mutex_lock(peer->send_lock);
		peer->state = MXFS_CONN_DISCONNECTED;
		mxfs_pal_mutex_unlock(peer->send_lock);
		return -EAGAIN;
	}

	mxfs_pal_mutex_lock(peer->send_lock);

	/* An inbound connection the accept thread installed during the
	 * handshake and which has ended since left its socket and its
	 * thread's handle behind: taken down before this one is installed,
	 * or the install would write over both. */
	if (MXFS_PEER_HANDLE_LOCKED)
		peer_teardown_locked(ctx, peer, false, true, "connect-install");

	/* Bug 80: Check again before installing the new socket.  The accept
	 * thread may have accepted an inbound connection from this peer
	 * during the handshake (which runs without locks).  If the accept
	 * thread already installed a socket and started a recv thread,
	 * we must discard our outbound socket to avoid overwriting the
	 * accept thread's state (which would leak its socket and orphan
	 * its recv thread, leading to a use-after-free crash). */
	if (peer->state == MXFS_CONN_ACTIVE && peer->sock) {
		mxfs_pal_mutex_unlock(peer->send_lock);
		mxfs_pal_log(MXFS_LOG_DEBUG,
			     "peer: node %u already reconnected (inbound) "
			     "during outbound handshake, discarding outbound",
			     node_id);
		mxfs_pal_tcp_close(sock);
		return 0;
	}

	peer->sock = sock;
	peer->state = MXFS_CONN_ACTIVE;
	peer->last_seen = mxfs_pal_time_ms();
	peer->installed_ms = peer->last_seen;
	peer->installed_by = "connect";
	peer->ack_read_ms = 0;
	peer->liveness_two_node = liveness;

	/* Start recv thread for this peer, its handle stored in the
	 * critical section that installed the socket it reads */
	if (MXFS_PEER_HANDLE_LOCKED) {
		ret = start_recv_thread(ctx, peer, "connect");
		mxfs_pal_mutex_unlock(peer->send_lock);
	} else {
		mxfs_pal_mutex_unlock(peer->send_lock);
		ret = start_recv_thread(ctx, peer, "connect");
	}
	if (ret < 0) {
		mxfs_pal_log(MXFS_LOG_ERR,
			     "peer: failed to start recv thread "
			     "for node %u: %d", node_id, ret);
		peer_handle_disconnect(ctx, peer);
		return ret;
	}

	mxfs_pal_log(MXFS_LOG_DEBUG,
		     "peer: connected to node %u at %s:%u",
		     node_id, peer->host, peer->port);

	/*  (16/tcp join-storm false death, instrumented
	 * PROVEN live): connect_cb fired ONLY from the accept path, so an
	 * OUTBOUND reconnect — the announce-driven ensure-connected heal
	 * after a duplicate-connection flap — restored the peer silently.
	 * The mount layer's 40 s suspect timer was never cancelled and
	 * v5_tcp_death_worker_fn then declared a peer with a live ESTAB
	 * socket dead (ss -tn proved ESTAB on test3/test8 → test16 WHILE
	 * P164 rejected its announces): lock-table purge → phantom PR at
	 * the master → root-ino EX starved 120 s → 15-node -110 cascade.
	 * Fire the same callback the accept path fires; the mount layer's
	 * handler is direction-agnostic (P164-gates, cancels the pending
	 * death, re-registers the lease, refreshes membership). */
	if (ctx->connect_cb)
		ctx->connect_cb(ctx->connect_cb_data, node_id);
	return 0;
}

int mxfs_peer_connect(struct mxfs_peer_ctx *ctx, mxfs_node_id_t node_id)
{
	return peer_connect_impl(ctx, node_id, false);
}

int mxfs_peer_connect_force(struct mxfs_peer_ctx *ctx, mxfs_node_id_t node_id)
{
	return peer_connect_impl(ctx, node_id, true);
}

/*
 * The acknowledgement sample mxfs_peer_link_down reads, taken after a send that
 * succeeded: send_lock is held and the socket was just used, so it cannot be
 * closed under the read.  A failed read leaves the last sample as it was.
 * Taken only while the DLM's acq_unconfirmed_reach, its one reader, is on
 * (dlm/dlm.c), so with it 0 a send is the code it always was.
 */
extern int mxfs_acq_unconfirmed_reach;

/*
 * D-PARTITION-SURVIVOR-LOOKUP-FAILS-EIO-AT-20S-WHILE-THE-CUT-OFF-MASTER-IS-LIVE,
 * H-UCL2.  The 'unacked' test below needs segments in flight and the oldest
 * retransmitted.  A segment this host's own stack refused to send — a local
 * firewall dropping it at OUTPUT, as the rig's partition cut does on one node —
 * is never counted in flight and never retransmitted by the RTO timer: it waits
 * in the write queue under the zero-window probe timer, which counts probes
 * instead (tcp_send_probe0), and any acknowledgement clears that count
 * (tcp_ack).  So on that node the link read as up for the whole cut, and the
 * early leave failed its operations at 20 s (lapq_pse1: the hold-back engaged
 * on the node whose segments left and were dropped by its peer, and never on
 * the node that dropped its own).  With this on, two or more probes since the
 * last acknowledgement also read as down.  A live peer with a closed receive
 * window acknowledges every window probe, so its count never passes one; a
 * keepalive that goes unanswered counts here too.  0 (the default) = the
 * 'unacked' test alone, the control.
 */
static int mxfs_acq_unconfirmed_reach_probes;
module_param_named(acq_unconfirmed_reach_probes, mxfs_acq_unconfirmed_reach_probes, int, 0644);
MODULE_PARM_DESC(acq_unconfirmed_reach_probes,
	"acq_unconfirmed_reach also reads a link as down when two or more TCP probes have gone out since its last acknowledgement: 0 (default) = segments in flight and retransmitted only, the control; 1 = that, or the probes");

static void peer_sample_ack_locked(struct mxfs_peer *peer)
{
	uint32_t un = 0, rt = 0, la = 0, pr = 0;

	if (!peer->sock ||
	    mxfs_pal_tcp_ack_state(peer->sock, &un, &rt, &la, &pr) != 0)
		return;
	peer->ack_unacked = un;
	peer->ack_retrans = rt;
	peer->ack_last_ms = la;
	peer->ack_probes = pr;
	peer->ack_read_ms = mxfs_pal_time_ms();
}

/*
 * D-PEER-SEND-RETRY-THAT-SUCCEEDS-RESENDS-AND-TEARS-THE-CONNECTION-DOWN.
 * mxfs_pal_tcp_send returns 0 once the whole message is in the socket, in both
 * PALs, never the length.  The retry in mxfs_peer_send took a retry as
 * delivered only when it returned the length, so a retry that succeeded was
 * sent again on each remaining retry, and after the third the send fell
 * through with ret 0 into the hard-error branch: 'communication with node N
 * lost (err 0)', the socket shut down, the peer marked DISCONNECTED and
 * disconnect_cb fired, with the message delivered up to three times.
 * 1 (the default) = a retry that returns 0 is delivered, and the send returns 0
 * on the live connection; 0 = the length test, the control.
 * Same-build A/B, lapq_tsr1 (2/net/mesh/direct, build D90E5589F5AB0287B0B9D98,
 * one injected first-send failure under a 40 s load): at 0, 3 of 3 laps put the
 * message on the wire three times and tore the live connection down (the peer
 * saw a disconnect; one lap's slowest operation was 12.4 s); at 1, 3 of 3 laps
 * delivered it once and kept the connection.
 */
static int mxfs_peer_send_retry_ok = 1;
module_param_named(peer_send_retry_ok, mxfs_peer_send_retry_ok, int, 0644);
MODULE_PARM_DESC(peer_send_retry_ok,
	"take a lock-network send retry that returns 0 as delivered: 1 (default) = a return of 0 is delivered; 0 = only a return equal to the length, as before (the control)");

/*
 * D-SURVIVOR-SEND-FAILURE-DECLARES-A-DEPARTING-PEER-DEAD-WHILE-ITS-GOODBYE-DRAINS.
 * A send that fails because the peer closed or reset the connection (EPIPE,
 * ECONNRESET) used to shut the whole socket down at once and fire the
 * disconnect callback.  Whatever the peer had sent before it closed and this
 * node had not read yet was thrown away with it.  For a node in its own clean
 * unmount that is its last releases and its GOODBYE: lapq_sgd9 (2026-11-08)
 * measured inq=1,854,280 and 1,449,528 bytes unread at the failed send, no
 * GOODBYE was ever processed, the callback's TCP grace declared the departing
 * node dead, and its key was PREEMPTed while it wrote its unmount record.
 * Linux hands a reader the data queued on a socket even after the peer's FIN or
 * RST, so with this switch the connection goes to MXFS_CONN_DRAINING instead:
 * sends to it fail at once (-ENOTCONN), the receive thread goes on reading and
 * dispatching what is queued, and the connection is taken down -- the
 * disconnect callback fired -- where the reader meets the end of that stream,
 * after any GOODBYE in it has been processed.  A reader that waits a whole
 * receive timeout for more ends it there too, so a peer that is gone is still
 * found.  The connect path leaves a draining connection alone.  A broken
 * stream (-EPROTO, part of a message in the socket) is torn down as before.
 * 1 (default) = so; 0 = torn down at the failed send, as before (control).
 */
static int mxfs_peer_send_fail_drain = 1;
module_param_named(peer_send_fail_drain, mxfs_peer_send_fail_drain, int, 0644);
MODULE_PARM_DESC(peer_send_fail_drain,
	"a send that fails with the connection closed or reset by the peer leaves the receive side reading what the peer queued, and the connection is taken down at the end of that stream (1, default); 0 = torn down at the failed send, as before (control)");

/*
 * The injector that runs the retry on a live connection: while
 * dbg_peer_send_fail_n is above 0, a send of a message whose header type is
 * dbg_peer_send_fail_type (any type when that is 0) takes one from it, skips
 * its first mxfs_pal_tcp_send -- nothing of the message reaches the socket --
 * and takes -ETIMEDOUT as that send's result, as seven 5 s send timeouts in a
 * row would give.  Arm with 1 for one shot.  Each injected send logs one
 * P-PSR-INJECT line: how many retries put the message on the wire, and how the
 * send ended (delivered, kept the connection, or tore it down).
 */
static int mxfs_dbg_peer_send_fail_type;
module_param_named(dbg_peer_send_fail_type, mxfs_dbg_peer_send_fail_type, int, 0644);
MODULE_PARM_DESC(dbg_peer_send_fail_type,
	"the lock message type the send injectors (dbg_peer_send_fail_n, dbg_peer_send_partial_n) act on (0 = any type)");
static atomic_t mxfs_dbg_peer_send_fail_n = ATOMIC_INIT(0);
module_param_named(dbg_peer_send_fail_n, mxfs_dbg_peer_send_fail_n.counter, int, 0644);
MODULE_PARM_DESC(dbg_peer_send_fail_n,
	"sends left whose first attempt is failed with -ETIMEDOUT before it reaches the socket (0 = off)");
/* every retry that put a whole message on the wire */
static atomic_t mxfs_peer_send_retry_copies_n = ATOMIC_INIT(0);
module_param_named(peer_send_retry_copies_n, mxfs_peer_send_retry_copies_n.counter, int, 0444);
MODULE_PARM_DESC(peer_send_retry_copies_n,
	"lock-network send retries that put the whole message on the wire");
/* sends whose retries had delivered the message and which then tore the
 * connection down in the hard-error branch */
static atomic_t mxfs_peer_send_retry_teardown_n = ATOMIC_INIT(0);
module_param_named(peer_send_retry_teardown_n, mxfs_peer_send_retry_teardown_n.counter, int, 0444);
MODULE_PARM_DESC(peer_send_retry_teardown_n,
	"lock-network sends torn down in the hard-error branch after a retry had delivered the message");

/*
 * The second injector (D-TCP-SEND-RETURNS-MID-MESSAGE-SO-THE-RETRY-MISFRAMES-
 * THE-LOCK-STREAM): while dbg_peer_send_partial_n is above 0, a send of a
 * message of the type dbg_peer_send_fail_type names takes one from it and has
 * the PAL put only dbg_peer_send_partial_bytes of it in the socket and then
 * take a full socket's send timeout seven times (mxfs_pal_tcp_inject_partial).
 * With the PAL's tcp_send_whole_msg 0 the send then returns from the middle of
 * the message and the retry below sends it again behind the fragment.  8 bytes
 * (the header's magic, version and type) make the header the peer then reads
 * take its length from the resent message's magic, which it refuses before
 * dispatching anything.  Each injected send logs one P-PSM-INJECT line.
 */
static atomic_t mxfs_dbg_peer_send_partial_n = ATOMIC_INIT(0);
module_param_named(dbg_peer_send_partial_n, mxfs_dbg_peer_send_partial_n.counter, int, 0644);
MODULE_PARM_DESC(dbg_peer_send_partial_n,
	"sends left whose message the PAL cuts after dbg_peer_send_partial_bytes and then times out seven times (0 = off)");
static int mxfs_dbg_peer_send_partial_bytes = 8;
module_param_named(dbg_peer_send_partial_bytes, mxfs_dbg_peer_send_partial_bytes, int, 0644);
MODULE_PARM_DESC(dbg_peer_send_partial_bytes,
	"bytes of the message a dbg_peer_send_partial_n send puts in the socket before its timeouts (default 8)");
/*
 * The record's other half: a send can also end mid-message on a HARD error
 * (kernel_sendmsg's -ERESTARTSYS/-EINTR with a signal pending on the sending
 * task, which is any task whose file operation sends its own lock message).
 * The timeouts above never reach that path, so tcp_send_whole_msg's -EPROTO
 * (and this layer's P-PSM-BROKEN-STREAM teardown) was untested.  1 = the cut
 * send meets one hard error after its fragment instead of the seven timeouts
 * (mxfs_pal_tcp_inject_partial_hard); 0 (default) = the timeouts.
 */
static int mxfs_dbg_peer_send_partial_hard;
module_param_named(dbg_peer_send_partial_hard, mxfs_dbg_peer_send_partial_hard, int, 0644);
MODULE_PARM_DESC(dbg_peer_send_partial_hard,
	"a dbg_peer_send_partial_n send meets one hard error (-EINTR) after its fragment instead of seven send timeouts (1); 0 = the timeouts (default)");

/*
 * D-TEARDOWN-REQUEST-BACKLOG-DRAINS-AT-8MS-AN-ITEM-AFTER-THE-TRANSPORT-STOPS.
 * mxfs_peer_stop clears running and shuts every connection down, but a
 * connection's state reads ACTIVE until its receive thread is joined, which
 * waits for whatever that thread is processing (a peer's GOODBYE waits for
 * this node's request workers to drain the peer's backlog).  A send in that
 * window met the shut-down socket (-EPIPE) and went through the three retries
 * below, 200 + 500 + 1000 ms, before failing: lapq_tdc5 line 5 lap 2 measured
 * the first send after the stop failing 1.7 s later.  Nothing sent through a
 * stopped transport can arrive.  1 (default) = a send through a stopped
 * transport fails at once with -ENOTCONN, and a retry finding it stopped ends
 * there; 0 = only the connection's state is tested, as before (the control).
 */
static int mxfs_peer_send_stopped_fail_fast = 1;
module_param_named(peer_send_stopped_fail_fast, mxfs_peer_send_stopped_fail_fast, int, 0644);
MODULE_PARM_DESC(peer_send_stopped_fail_fast,
	"a lock-network send through a transport this node has stopped fails at once with -ENOTCONN (1, default); 0 = retried while the connection still reads ACTIVE, as before (control)");
static atomic_t mxfs_peer_send_stopped_n = ATOMIC_INIT(0);
module_param_named(peer_send_stopped_n, mxfs_peer_send_stopped_n.counter, int, 0444);
MODULE_PARM_DESC(peer_send_stopped_n,
	"lock-network sends failed at once because this node's transport had stopped (peer_send_stopped_fail_fast)");

static bool peer_send_stopped(struct mxfs_peer_ctx *ctx)
{
	if (READ_ONCE(ctx->running) || !READ_ONCE(mxfs_peer_send_stopped_fail_fast))
		return false;
	/* atomic_inc_return, not atomic_inc: the user-mode compat layer has only
	 * the former, and dlm/ must build there too */
	(void)atomic_inc_return(&mxfs_peer_send_stopped_n);
	return true;
}

static bool peer_send_inject_take(atomic_t *shots, const void *msg, size_t len)
{
	const struct mxfs_dlm_msg_hdr *h = msg;
	int want = READ_ONCE(mxfs_dbg_peer_send_fail_type);

	if (atomic_read(shots) <= 0)
		return false;
	if (want != 0 && (len < sizeof(*h) || h->type != (uint16_t)want))
		return false;
	return atomic_dec_if_positive(shots) >= 0;
}

static void peer_send_psm_report(mxfs_node_id_t node_id, const void *msg,
				 size_t len, int bytes, int hard, int ret)
{
	const struct mxfs_dlm_msg_hdr *h = msg;

	mxfs_pal_log(MXFS_LOG_WARN,
		     "mxfs: P-PSM-INJECT node=%u type=%u len=%u bytes=%d hard=%d ret=%d outcome=%s -- the send put part of the message in the socket and then met %s",
		     node_id, len >= sizeof(*h) ? (unsigned int)h->type : 0u,
		     (unsigned int)len, bytes, hard, ret,
		     ret == 0 ? "completed" :
		     ret == -EPROTO ? "broken-stream" : "returned-mid-message",
		     hard ? "one hard error" : "a full socket's send timeouts");
}

static void peer_send_inject_report(mxfs_node_id_t node_id, const void *msg,
				    size_t len, int copies, const char *outcome,
				    int ret)
{
	const struct mxfs_dlm_msg_hdr *h = msg;

	mxfs_pal_log(MXFS_LOG_WARN,
		     "mxfs: P-PSR-INJECT node=%u type=%u len=%u copies=%d outcome=%s ret=%d retry_ok=%d -- the first send was failed before it reached the socket",
		     node_id, len >= sizeof(*h) ? (unsigned int)h->type : 0u,
		     (unsigned int)len, copies, outcome, ret,
		     READ_ONCE(mxfs_peer_send_retry_ok));
}

int mxfs_peer_send(struct mxfs_peer_ctx *ctx, mxfs_node_id_t node_id,
		    const void *msg, size_t len)
{
	struct mxfs_peer *peer;
	bool injected = false;
	int partial_bytes = 0;
	int partial_hard = 0;
	int copies = 0;
	int ret;

	if (!ctx || !msg || len == 0)
		return -EINVAL;

	mxfs_pal_mutex_lock(ctx->peer_lock);
	peer = peer_find_locked(ctx, node_id);
	mxfs_pal_mutex_unlock(ctx->peer_lock);

	if (!peer)
		return -ENOENT;

	mxfs_pal_mutex_lock(peer->send_lock);

	if (peer->state != MXFS_CONN_ACTIVE || !peer->sock || peer_send_stopped(ctx)) {
		mxfs_pal_mutex_unlock(peer->send_lock);
		return -ENOTCONN;
	}

	if (unlikely(atomic_read(&mxfs_dbg_peer_send_fail_n) > 0))
		injected = peer_send_inject_take(&mxfs_dbg_peer_send_fail_n, msg, len);
	if (!injected && unlikely(atomic_read(&mxfs_dbg_peer_send_partial_n) > 0) &&
	    peer_send_inject_take(&mxfs_dbg_peer_send_partial_n, msg, len)) {
		partial_bytes = READ_ONCE(mxfs_dbg_peer_send_partial_bytes);
		if (partial_bytes < 1)
			partial_bytes = 1;
		partial_hard = READ_ONCE(mxfs_dbg_peer_send_partial_hard) > 0;
		if (partial_hard)
			mxfs_pal_tcp_inject_partial_hard(peer->sock, (uint32_t)partial_bytes);
		else
			mxfs_pal_tcp_inject_partial(peer->sock, (uint32_t)partial_bytes);
	}
	if (injected)
		ret = -ETIMEDOUT;
	else
		ret = mxfs_pal_tcp_send(peer->sock, msg, (uint32_t)len);
	if (partial_bytes)
		peer_send_psm_report(node_id, msg, len, partial_bytes, partial_hard, ret);
	if (ret < 0) {
		/* Bug 83: quick retries for transient TCP hiccups.
		 * Old code: 5 retries, 3.2s total, held send_lock across sleeps.
		 * New code: 3 retries, 1.7s total, drops send_lock during sleep.
		 * -EPROTO (tcp_send_whole_msg) is a stream broken mid-message:
		 * sending the message again would put it behind the fragment,
		 * so it skips the retries and tears the connection down. */
		/* the instrument: a first send that failed with this node's
		 * transport already stopped, and how long its retries took */
		bool stopped0 = !READ_ONCE(ctx->running);
		uint64_t t_fail = mxfs_pal_time_ms();
		int first_ret = ret;

		if (stopped0)
			mxfs_pal_log(MXFS_LOG_WARN,
				     "mxfs: P-PEER-SEND-STOPPED-FAIL node=%u ret=%d state=%d fail_fast=%d -- a send failed through a transport this node has stopped; its retries follow unless fail_fast",
				     node_id, ret, (int)peer->state,
				     READ_ONCE(mxfs_peer_send_stopped_fail_fast));
		if (stopped0 && peer_send_stopped(ctx)) {
			mxfs_pal_mutex_unlock(peer->send_lock);
			return -ENOTCONN;
		}
		if (ret != -EPROTO) {
			int retry;
			int retry_delays[] = {200, 500, 1000};
			for (retry = 0; retry < 3; retry++) {
				mxfs_pal_mutex_unlock(peer->send_lock);
				mxfs_pal_sleep_ms(retry_delays[retry]);
				mxfs_pal_mutex_lock(peer->send_lock);
				if (peer->state != MXFS_CONN_ACTIVE || !peer->sock ||
				    peer_send_stopped(ctx)) {
					mxfs_pal_mutex_unlock(peer->send_lock);
					if (stopped0)
						mxfs_pal_log(MXFS_LOG_WARN,
							     "mxfs: P-PEER-SEND-STOPPED-RETRIES node=%u retries=%d ms=%llu ret=%d -- the retries ended on a connection that no longer reads ACTIVE",
							     node_id, retry + 1,
							     (unsigned long long)(mxfs_pal_time_ms() - t_fail),
							     -ENOTCONN);
					if (injected)
						peer_send_inject_report(node_id, msg, len,
									copies, "not-connected",
									-ENOTCONN);
					return -ENOTCONN;
				}
				ret = mxfs_pal_tcp_send(peer->sock, msg, (uint32_t)len);
				if (ret == -EPROTO)
					break;
				if (ret == 0) {
					/* the whole message is on the wire */
					copies++;
					atomic_inc_return(&mxfs_peer_send_retry_copies_n);
				}
				if (ret == (int)len ||
				    (ret == 0 && READ_ONCE(mxfs_peer_send_retry_ok) > 0)) {
					mxfs_pal_mutex_unlock(peer->send_lock);
					/*
					 * Instrument (D-2TCP-RENAME-OF-OWN-JUST-CREATED-FILE-
					 * RETURNS-ENOENT): the send lock was dropped across the
					 * sleeps above, so another thread's message may have gone
					 * out ahead of this one, and a first try that timed out
					 * may already have put a copy on the wire.  Name the
					 * message so a late or duplicated delivery can be matched
					 * to what the receiver applied.
					 */
					if (len >= sizeof(struct mxfs_dlm_msg_hdr)) {
						const struct mxfs_dlm_msg_hdr *rh = msg;

						mxfs_pal_log(MXFS_LOG_WARN,
							     "mxfs: P-PEER-SEND-RETRY-OK node=%u type=%u len=%zu first_ret=%d retries=%d copies=%d ms=%llu realms=%llu -- a send delivered only on a retry; the send lock was released between tries",
							     node_id, rh->type, len, first_ret, retry + 1, copies,
							     (unsigned long long)(mxfs_pal_time_ms() - t_fail),
							     (unsigned long long)mxfs_pal_time_real_ms());
					}
					if (injected)
						peer_send_inject_report(node_id, msg, len,
									copies, "delivered", 0);
					return 0;
				}
			}
		}
		if (stopped0)
			mxfs_pal_log(MXFS_LOG_WARN,
				     "mxfs: P-PEER-SEND-STOPPED-RETRIES node=%u retries=3 ms=%llu ret=%d -- every retry failed on a connection still reading ACTIVE",
				     node_id,
				     (unsigned long long)(mxfs_pal_time_ms() - t_fail), ret);
		/*
		 * FLAP FIX — do NOT tear down the socket on a
		 * TRANSIENT send failure (sndtimeo / EAGAIN = the peer's receiver is
		 * slow / its socket buffer is full under the 8-node create storm, NOT a
		 * dead peer).  The OLD code shut the socket down + fired disconnect_cb
		 * on ANY exhausted-retry error, which (a) DROPS every DLM grant/release/
		 * BAST message buffered in that socket — fire-and-forget, never
		 * retransmitted — directly causing the dir_reuse readdir=799 durable
		 * single-dirent loss (PROVEN the loss correlates 1:1 with a
		 * ~500ms "TCP peer disconnected/reconnected (transient flap absorbed)"),
		 * and (b) churns the membership SUSPECT machinery.  A genuinely DEAD
		 * peer is still caught promptly by TCP keepalive (~19s) and the UDP
		 * lease (~75s), both well under the DLM lock-wait timeout, and by a hard
		 * socket error below.  So on a transient timeout keep the connection up
		 * and return an error; the DLM caller retries on the SAME live socket
		 * (its bytes are still buffered in TCP and reach the peer once it
		 * drains).  Only a HARD error (peer reset/closed the connection) is a
		 * real break that must tear down + reconnect.
		 */
		if (ret == -ETIMEDOUT || ret == -EAGAIN || ret == -EWOULDBLOCK) {
			mxfs_pal_mutex_unlock(peer->send_lock);
			mxfs_pal_log(MXFS_LOG_WARN,
				     "mxfs: send to node %u timed out (slow peer under "
				     "load) -- keeping connection, caller will retry "
				     "(keepalive/lease detect true death)", node_id);
			if (injected)
				peer_send_inject_report(node_id, msg, len, copies,
							"kept-connection", ret);
			return -EAGAIN;
		}

		/* The peer closed or reset the connection: read what it sent
		 * first (mxfs_peer_send_fail_drain). */
		if ((ret == -EPIPE || ret == -ECONNRESET) &&
		    READ_ONCE(mxfs_peer_send_fail_drain)) {
			if (injected)
				peer_send_inject_report(node_id, msg, len, copies,
							"draining", ret);
			/* logged whether or not the queue sizes can be read
			 * (peer_log_queued prints nothing when they cannot:
			 * lapq_sgd10 line 11 drained 16,834 messages with no line
			 * saying the drain began) */
			mxfs_pal_log(MXFS_LOG_WARN,
				     "mxfs: P-PEER-SEND-FAIL-DRAIN node=%u err=%d copies=%d -- the peer closed the connection; nothing more is sent, what it sent before it closed is read and dispatched, and the connection is taken down at the end of that stream",
				     node_id, ret, copies);
			peer_log_queued(peer, "P-PEER-SEND-FAIL-DRAIN-QUEUED", ret,
					"the connection's queues as the drain began");
			peer->state = MXFS_CONN_DRAINING;
			mxfs_pal_mutex_unlock(peer->send_lock);
			return -ENOTCONN;
		}

		/* Hard error (ECONNRESET/EPIPE/ENOTCONN/...) — real break, disconnect. */
		if (ret == -EPROTO)
			mxfs_pal_log(MXFS_LOG_WARN,
				     "mxfs: P-PSM-BROKEN-STREAM node=%u len=%u copies=%d -- a send failed with part of the message in the socket; the connection is torn down instead of the message being sent again behind the fragment",
				     node_id, (unsigned int)len, copies);
		if (copies > 0)
			atomic_inc_return(&mxfs_peer_send_retry_teardown_n);
		if (injected)
			peer_send_inject_report(node_id, msg, len, copies,
						"teardown", ret);
		mxfs_pal_log(MXFS_LOG_WARN,
			     "mxfs: communication with node %u lost (err %d) "
			     "(node will be reconnected automatically if still "
			     "available)", node_id, ret);
		peer_log_queued(peer, "P-PEER-SEND-TEARDOWN", ret,
				"a failed send tears the connection down; inq is what this node "
				"received from the peer and its receive thread has not read, "
				"which it will not read now");
		mxfs_pal_tcp_shutdown(peer->sock);
		peer->state = MXFS_CONN_DISCONNECTED;
		mxfs_pal_mutex_unlock(peer->send_lock);

		if (ctx->disconnect_cb)
			ctx->disconnect_cb(ctx->disconnect_cb_data, node_id);

		return -ENOTCONN;
	}

	if (mxfs_acq_unconfirmed_reach > 0)
		peer_sample_ack_locked(peer);
	mxfs_pal_mutex_unlock(peer->send_lock);
	return 0;
}

int mxfs_peer_broadcast(struct mxfs_peer_ctx *ctx, const void *msg,
			 size_t len)
{
	int i;
	int sent = 0;
	int errors = 0;

	if (!ctx || !msg || len == 0)
		return -EINVAL;

	mxfs_pal_mutex_lock(ctx->peer_lock);

	for (i = 0; i < ctx->peer_count; i++) {
		struct mxfs_peer *peer = &ctx->peers[i];

		if (peer->state != MXFS_CONN_ACTIVE || !peer->sock)
			continue;

		mxfs_pal_mutex_unlock(ctx->peer_lock);

		if (mxfs_peer_send(ctx, peer->node_id, msg, len) == 0)
			sent++;
		else
			errors++;

		mxfs_pal_mutex_lock(ctx->peer_lock);
	}

	mxfs_pal_mutex_unlock(ctx->peer_lock);

	return sent > 0 ? 0 : (errors > 0 ? -EIO : -ENOENT);
}

struct mxfs_peer *mxfs_peer_find(struct mxfs_peer_ctx *ctx,
				  mxfs_node_id_t node_id)
{
	struct mxfs_peer *peer;

	if (!ctx)
		return NULL;

	mxfs_pal_mutex_lock(ctx->peer_lock);
	peer = peer_find_locked(ctx, node_id);
	mxfs_pal_mutex_unlock(ctx->peer_lock);

	return peer;
}

bool mxfs_peer_is_connected(struct mxfs_peer_ctx *ctx,
			      mxfs_node_id_t node_id)
{
	struct mxfs_peer *peer;
	bool connected;

	if (!ctx)
		return false;

	mxfs_pal_mutex_lock(ctx->peer_lock);
	peer = peer_find_locked(ctx, node_id);
	connected = peer && peer->state == MXFS_CONN_ACTIVE && peer->sock;
	mxfs_pal_mutex_unlock(ctx->peer_lock);

	return connected;
}

bool mxfs_peer_set_two_node(struct mxfs_peer_ctx *ctx, bool two_node)
{
	int want = two_node ? 1 : 0;

	if (!ctx || ctx->two_node == want)
		return false;
	ctx->two_node = want;
	return true;
}

/*
 * Called on every pass of the TCP grace checker (dlm/v5_mount.c), which must
 * never wait here: a send can hold its peer's send lock for its 5 s send
 * timeout, and the accept thread holds the peer table while it joins a replaced
 * connection's receive thread.  So both are tried, never waited for, and a
 * connection not looked at is counted as still to do.  With both held the
 * socket can be neither installed nor taken down (the connect path installs
 * under the send lock, the teardowns run under one or both).  A socket set up
 * while the profile changed carries the profile it was set with
 * (liveness_two_node), so a later pass finds it.
 */
int mxfs_peer_liveness_tick(struct mxfs_peer_ctx *ctx, int *applied)
{
	int i, left = 0, set = 0, want;

	if (applied)
		*applied = 0;
	if (!ctx || !ctx->peer_lock)
		return 0;
	want = ctx->two_node;
	if (!mxfs_pal_mutex_trylock(ctx->peer_lock))
		return 1;
	for (i = 0; i < ctx->peer_count; i++) {
		struct mxfs_peer *peer = &ctx->peers[i];

		if (!peer->send_lock)
			continue;
		if (!mxfs_pal_mutex_trylock(peer->send_lock)) {
			left++;
			continue;
		}
		if (peer->sock && peer->state == MXFS_CONN_ACTIVE &&
		    peer->liveness_two_node != want) {
			mxfs_pal_tcp_set_liveness(peer->sock, want);
			peer->liveness_two_node = want;
			set++;
		}
		mxfs_pal_mutex_unlock(peer->send_lock);
	}
	mxfs_pal_mutex_unlock(ctx->peer_lock);
	if (applied)
		*applied = set;
	return left;
}

int mxfs_peer_link_down(struct mxfs_peer_ctx *ctx, mxfs_node_id_t node_id,
			uint64_t *silent_ms, const char **why,
			char *sample, size_t sample_len)
{
	struct mxfs_peer *peer;
	uint64_t now = mxfs_pal_time_ms(), at, seen;
	int down = 0;

	if (silent_ms)
		*silent_ms = 0;
	if (why)
		*why = "";
	if (sample && sample_len)
		sample[0] = '\0';
	if (!ctx)
		return 0;
	mxfs_pal_mutex_lock(ctx->peer_lock);
	peer = peer_find_locked(ctx, node_id);
	if (!peer) {
		if (sample && sample_len)
			snprintf(sample, sample_len, "no-peer");
	} else if (peer->state != MXFS_CONN_ACTIVE || !peer->sock) {
		seen = peer->last_seen;
		down = 1;
		if (silent_ms)
			*silent_ms = (seen && now > seen) ? now - seen : now;
		if (why)
			*why = "disconnected";
		if (sample && sample_len)
			snprintf(sample, sample_len, "state=%d seen_ms=%llu",
				 (int)peer->state,
				 (unsigned long long)((seen && now > seen) ? now - seen : now));
	} else {
		at = peer->ack_read_ms;
		if (sample && sample_len) {
			if (at && now >= at)
				snprintf(sample, sample_len,
					 "un=%u rt=%u pr=%u la_ms=%u age_ms=%llu",
					 peer->ack_unacked, peer->ack_retrans,
					 peer->ack_probes, peer->ack_last_ms,
					 (unsigned long long)(now - at));
			else
				snprintf(sample, sample_len, "no-sample");
		}
		if (at && now >= at && peer->ack_unacked > 0 &&
		    peer->ack_retrans > 0) {
			down = 1;
			if (silent_ms)
				*silent_ms = (uint64_t)peer->ack_last_ms + (now - at);
			if (why)
				*why = "unacked";
		} else if (at && now >= at && peer->ack_probes >= 2 &&
			   READ_ONCE(mxfs_acq_unconfirmed_reach_probes) > 0) {
			down = 1;
			if (silent_ms)
				*silent_ms = (uint64_t)peer->ack_last_ms + (now - at);
			if (why)
				*why = "probes";
		}
	}
	mxfs_pal_mutex_unlock(ctx->peer_lock);
	return down;
}

void mxfs_peer_set_msg_cb(struct mxfs_peer_ctx *ctx,
			    mxfs_peer_msg_cb cb, void *data)
{
	if (!ctx)
		return;
	ctx->msg_cb = cb;
	ctx->msg_cb_data = data;
}

void mxfs_peer_set_disconnect_cb(struct mxfs_peer_ctx *ctx,
				   mxfs_peer_disconnect_cb cb, void *data)
{
	if (!ctx)
		return;
	ctx->disconnect_cb = cb;
	ctx->disconnect_cb_data = data;
}

void mxfs_peer_set_connect_cb(struct mxfs_peer_ctx *ctx,
				mxfs_peer_connect_cb cb, void *data)
{
	if (!ctx)
		return;
	ctx->connect_cb = cb;
	ctx->connect_cb_data = data;
}
