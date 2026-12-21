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
typedef struct lw_timer lw_timer;
typedef struct lw_tls_server lw_tls_server;

typedef void (*lw_tcp_accept_cb)(void *context, lw_tcp *client, int status);
typedef void (*lw_tcp_read_cb)(
    void *context,
    lw_tcp *tcp,
    const uint8_t *data,
    size_t len,
    int64_t status);
typedef void (*lw_tcp_done_cb)(void *context, lw_tcp *tcp, int status, size_t len);
typedef void (*lw_tcp_close_cb)(void *context, lw_tcp *tcp, int status);
typedef void (*lw_tcp_listener_close_cb)(void *context, lw_tcp_listener *listener, int status);
typedef void (*lw_timer_cb)(void *context, lw_timer *timer);
typedef void (*lw_tcp_drain_cb)(void *context, lw_tcp *tcp);
typedef void (*lw_tcp_shutdown_cb)(void *context, lw_tcp *tcp, int status);
typedef void (*lw_timer_close_cb)(void *context, lw_timer *timer, int status);

lw_loop *lw_loop_default(void);
int lw_loop_run(lw_loop *loop);
int lw_tls_available(void);

int lw_tcp_listen_ipv4(
    lw_loop *loop,
    const char *address,
    uint16_t port,
    int backlog,
    const char *tls_cert_path,
    const char *tls_key_path,
    void *context,
    lw_tcp_accept_cb on_accept,
    lw_tcp_listener **out_listener);

void lw_tcp_listener_set_data(lw_tcp_listener *listener, void *data);
void *lw_tcp_listener_get_data(lw_tcp_listener *listener);
void lw_tcp_listener_close(
    lw_tcp_listener *listener,
    void *context,
    lw_tcp_listener_close_cb on_closed);

void lw_tcp_set_data(lw_tcp *tcp, void *data);
void *lw_tcp_get_data(lw_tcp *tcp);
/* Writes the peer's IP address as text, NUL-terminated; 0 or a libuv error. */
int lw_tcp_peer_ip(lw_tcp *tcp, char *buffer, size_t capacity);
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

/* Creates a one-shot timer on the same event loop as `tcp`. NULL on failure. */
lw_timer *lw_timer_new_for_tcp(lw_tcp *tcp);
void lw_timer_set_data(lw_timer *timer, void *data);
void *lw_timer_get_data(lw_timer *timer);
/* (Re)starts the timer as a one-shot firing after timeout_ms; calling again
 * while active restarts the countdown. */
int lw_timer_start(lw_timer *timer, void *context, lw_timer_cb on_fire, uint64_t timeout_ms);
/* Idempotent. The timer allocation is released after on_closed returns. */
void lw_timer_close(lw_timer *timer, void *context, lw_timer_close_cb on_closed);

/*
 * TLS server contexts and reporting listeners (Basic Station WSS, D6 in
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
