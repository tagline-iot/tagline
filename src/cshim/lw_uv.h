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
