#pragma once

#include <stddef.h>
#include <stdint.h>

/*
 * Small ownership-safe subset of libuv for the Zig HTTP server.  libuv
 * handles, requests, and allocator callbacks stay in lw_uv.c; consumers only
 * receive opaque pointers whose lifetime ends in the close callback.
 */
typedef struct lw_loop lw_loop;
typedef struct lw_tcp lw_tcp;
typedef struct lw_tcp_listener lw_tcp_listener;
typedef struct lw_tls_server lw_tls_server;
struct sockaddr;

typedef void (*lw_tcp_accept_cb)(void *context, lw_tcp *client, int status);
typedef void (*lw_tcp_pending_cb)(void *context, lw_tcp_listener *listener, int status);
typedef void (*lw_tcp_connect_cb)(void *context, lw_tcp *tcp, int status);
typedef void (*lw_tcp_read_cb)(
    void *context,
    lw_tcp *tcp,
    const uint8_t *data,
    size_t len,
    int64_t status);
typedef void (*lw_tcp_done_cb)(void *context, lw_tcp *tcp, int status, size_t len);
typedef void (*lw_tcp_close_cb)(void *context, lw_tcp *tcp, int status);
typedef void (*lw_tcp_listener_close_cb)(void *context, lw_tcp_listener *listener, int status);
typedef void (*lw_tcp_drain_cb)(void *context, lw_tcp *tcp);
typedef void (*lw_tcp_shutdown_cb)(void *context, lw_tcp *tcp, int status);

int lw_tls_available(void);

void lw_tcp_listener_close(
    lw_tcp_listener *listener,
    void *context,
    lw_tcp_listener_close_cb on_closed);

/* Writes the peer's IP address as text, NUL-terminated; 0 or a libuv error. */
int lw_tcp_peer_ip(lw_tcp *tcp, char *buffer, size_t capacity);
/* An unconnected plaintext connection on loop, for lw_tcp_connect or
 * lw_tcp_bind; release it with lw_tcp_close. */
int lw_tcp_open(lw_loop *loop, lw_tcp **out);
int lw_tcp_bind(lw_tcp *tcp, const struct sockaddr *address);
/* on_connected runs once with the connect status (UV_ECANCELED when the
 * connection is closed first); on an error return it does not run. */
int lw_tcp_connect(lw_tcp *tcp, const struct sockaddr *address, void *context, lw_tcp_connect_cb on_connected);
/* The bound port, or a negative libuv error. */
int lw_tcp_local_port(lw_tcp *tcp);
/* The descriptor, still owned by the connection, or a negative libuv error. */
int lw_tcp_fileno(lw_tcp *tcp);
/* Writes what the socket takes now: the byte count, UV_EAGAIN, or a libuv
 * error; UV_EINVAL on a TLS connection. */
int lw_tcp_try_write(lw_tcp *tcp, const void *data, size_t len);
int lw_tcp_read_start(lw_tcp *tcp, void *context, lw_tcp_read_cb on_read);
int lw_tcp_read_stop(lw_tcp *tcp);

/* Copies data and releases the copy after libuv completes the write. */
int lw_tcp_write_copy(
    lw_tcp *tcp,
    const void *data,
    size_t len,
    void *context,
    lw_tcp_done_cb on_done);

/* Idempotent. The tcp allocation is released after on_closed returns. */
void lw_tcp_close(lw_tcp *tcp, void *context, lw_tcp_close_cb on_closed);

/* The event loop the connection runs on. */
lw_loop *lw_tcp_loop(lw_tcp *tcp);

/*
 * TLS server contexts and their listeners (Basic Station WSS, D6 in
 * tagline/docs/lns-port/PORTING.md).
 *
 * lw_tls_server_new builds a TLS 1.2-1.3 server context from in-memory PEM,
 * with renegotiation disabled and no early data. With client_ca_pem, a
 * client certificate chaining to those anchors is required. verify_time,
 * when nonzero, replaces the current time for certificate validation (Unix
 * seconds, tests only). Returns 0, UV_EINVAL for unusable material or
 * UV_ENOTSUP without OpenSSL. The listener keeps its own reference, so the
 * caller may free the context after lw_tcp_listen.
 */
int lw_tls_server_new(
    const char *cert_pem,
    size_t cert_len,
    const char *key_pem,
    size_t key_len,
    const char *client_ca_pem,
    size_t client_ca_len,
    int64_t verify_time,
    lw_tls_server **out_server);
void lw_tls_server_free(lw_tls_server *server);
/* Count PEM certificates, or return a negative libuv error. */
int lw_tls_pem_certificate_count(const char *pem, size_t len);
/* Match the leaf certificate's DNS or IP subject alternative name. */
int lw_tls_server_matches_host(lw_tls_server *server, const char *host);

/*
 * Listens on an IPv4 or IPv6 literal. Accepted connections report failures
 * through their read callback instead of closing themselves: status UV_EOF
 * for end of stream (including a TLS close_notify), UV_EPROTO for a TLS
 * failure, or the libuv error. The owner then calls lw_tcp_close. tls may
 * be NULL for plaintext.
 */
int lw_tcp_listen(
    lw_loop *loop,
    const char *address,
    uint16_t port,
    int backlog,
    lw_tls_server *tls,
    void *context,
    lw_tcp_accept_cb on_accept,
    lw_tcp_listener **out_listener);
/* As lw_tcp_listen, but a client is only announced: on_pending runs with
 * status 0, and the listener stops polling until lw_tcp_listener_accept
 * takes the client, so a full server leaves clients in the backlog. */
int lw_tcp_listen_deferred(
    lw_loop *loop,
    const char *address,
    uint16_t port,
    int backlog,
    lw_tls_server *tls,
    void *context,
    lw_tcp_pending_cb on_pending,
    lw_tcp_listener **out_listener);
/* Takes the client lw_tcp_listen_deferred announced, with TLS when the
 * listener has it. */
int lw_tcp_listener_accept(lw_tcp_listener *listener, lw_tcp **out);
/* The bound port, or a negative libuv error. */
int lw_tcp_listener_port(lw_tcp_listener *listener);

/*
 * The verified peer certificate's DER encoding. Returns its length (which
 * may exceed capacity: nothing is copied then), 0 without a peer
 * certificate, or a negative libuv error.
 */
int64_t lw_tcp_peer_certificate_der(lw_tcp *tcp, uint8_t *buffer, size_t capacity);

/* Called whenever all written bytes (TLS records included) have been handed
 * to the kernel. */
void lw_tcp_on_drain(lw_tcp *tcp, void *context, lw_tcp_drain_cb on_drain);
/* Bytes accepted by lw_tcp_write_copy and not yet handed to the kernel. */
size_t lw_tcp_unflushed(lw_tcp *tcp);

/* Ends the write side: a TLS close_notify, then a TCP shutdown after the
 * queued output. on_done runs once with the shutdown status. */
int lw_tcp_shutdown(lw_tcp *tcp, void *context, lw_tcp_shutdown_cb on_done);
