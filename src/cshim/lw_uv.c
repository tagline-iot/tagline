#include "lw_uv.h"

#include <stdlib.h>
#include <string.h>

#include <uv.h>

struct lw_loop {};

struct lw_tcp {
    uv_tcp_t handle;
    void *data;
    void *read_context;
    lw_tcp_read_cb on_read;
    uint8_t *read_buffer;
    size_t read_capacity;
    void *close_context;
    lw_tcp_close_cb on_closed;
};

struct lw_tcp_listener {
    uv_tcp_t handle;
    void *data;
    void *accept_context;
    lw_tcp_accept_cb on_accept;
    void *close_context;
    lw_tcp_listener_close_cb on_closed;
};

struct lw_write_request {
    uv_write_t request;
    lw_tcp *tcp;
    void *context;
    lw_tcp_done_cb on_done;
    size_t len;
    uint8_t data[];
};

struct lw_timer {
    uv_timer_t handle;
    void *data;
    void *fire_context;
    lw_timer_cb on_fire;
    void *close_context;
    lw_timer_close_cb on_closed;
};

static void tcp_alloc(uv_handle_t *handle, size_t suggested_size, uv_buf_t *buf) {
    struct lw_tcp *tcp = handle->data;
    if (suggested_size > tcp->read_capacity) {
        uint8_t *replacement = realloc(tcp->read_buffer, suggested_size);
        if (replacement == NULL) {
            *buf = uv_buf_init(NULL, 0);
            return;
        }
        tcp->read_buffer = replacement;
        tcp->read_capacity = suggested_size;
    }
    *buf = uv_buf_init((char *)tcp->read_buffer, (unsigned int)tcp->read_capacity);
}

static void tcp_read(uv_stream_t *stream, ssize_t nread, const uv_buf_t *buf) {
    struct lw_tcp *tcp = stream->data;
    (void)buf;
    if (tcp->on_read != NULL) {
        const size_t len = nread > 0 ? (size_t)nread : 0;
        tcp->on_read(tcp->read_context, tcp, tcp->read_buffer, len, (int64_t)nread);
    }
}

static void tcp_write_done(uv_write_t *request, int status) {
    struct lw_write_request *write = request->data;
    if (write->on_done != NULL) {
        write->on_done(write->context, write->tcp, status, write->len);
    }
    free(write);
}

static void tcp_closed(uv_handle_t *handle) {
    struct lw_tcp *tcp = handle->data;
    if (tcp->on_closed != NULL) {
        tcp->on_closed(tcp->close_context, tcp, 0);
    }
    free(tcp->read_buffer);
    free(tcp);
}

static void listener_closed(uv_handle_t *handle) {
    struct lw_tcp_listener *listener = handle->data;
    if (listener->on_closed != NULL) {
        listener->on_closed(listener->close_context, listener, 0);
    }
    free(listener);
}

static void tcp_accept(uv_stream_t *stream, int status) {
    struct lw_tcp_listener *listener = stream->data;
    if (status < 0) {
        listener->on_accept(listener->accept_context, NULL, status);
        return;
    }

    struct lw_tcp *client = calloc(1, sizeof(*client));
    if (client == NULL) {
        listener->on_accept(listener->accept_context, NULL, UV_ENOMEM);
        return;
    }
    const int init_status = uv_tcp_init(stream->loop, &client->handle);
    if (init_status < 0) {
        free(client);
        listener->on_accept(listener->accept_context, NULL, init_status);
        return;
    }
    client->handle.data = client;
    client->data = listener->data;
    const int accept_status = uv_accept(stream, (uv_stream_t *)&client->handle);
    if (accept_status < 0) {
        uv_close((uv_handle_t *)&client->handle, tcp_closed);
        listener->on_accept(listener->accept_context, NULL, accept_status);
        return;
    }
    listener->on_accept(listener->accept_context, client, 0);
}

lw_loop *lw_loop_default(void) {
    return (lw_loop *)uv_default_loop();
}

int lw_loop_run(lw_loop *loop) {
    return uv_run((uv_loop_t *)loop, UV_RUN_DEFAULT);
}

int lw_tcp_listen_ipv4(
    lw_loop *loop,
    const char *address,
    uint16_t port,
    int backlog,
    void *context,
    lw_tcp_accept_cb on_accept,
    lw_tcp_listener **out_listener) {
    struct lw_tcp_listener *listener = calloc(1, sizeof(*listener));
    if (listener == NULL) return UV_ENOMEM;

    int status = uv_tcp_init((uv_loop_t *)loop, &listener->handle);
    if (status < 0) goto fail;
    listener->handle.data = listener;
    listener->accept_context = context;
    listener->on_accept = on_accept;

    struct sockaddr_in addr;
    status = uv_ip4_addr(address, port, &addr);
    if (status < 0) goto fail;
    status = uv_tcp_bind(&listener->handle, (const struct sockaddr *)&addr, 0);
    if (status < 0) goto fail;
    status = uv_listen((uv_stream_t *)&listener->handle, backlog, tcp_accept);
    if (status < 0) goto fail;
    *out_listener = listener;
    return 0;

fail:
    if (!uv_is_closing((uv_handle_t *)&listener->handle) && listener->handle.loop != NULL) {
        uv_close((uv_handle_t *)&listener->handle, listener_closed);
    } else {
        free(listener);
    }
    return status;
}

void lw_tcp_listener_set_data(lw_tcp_listener *listener, void *data) {
    listener->data = data;
}

void *lw_tcp_listener_get_data(lw_tcp_listener *listener) {
    return listener->data;
}

void lw_tcp_listener_close(lw_tcp_listener *listener, void *context, lw_tcp_listener_close_cb on_closed) {
    if (listener == NULL || uv_is_closing((uv_handle_t *)&listener->handle)) return;
    listener->close_context = context;
    listener->on_closed = on_closed;
    uv_close((uv_handle_t *)&listener->handle, listener_closed);
}

void lw_tcp_set_data(lw_tcp *tcp, void *data) {
    tcp->data = data;
}

void *lw_tcp_get_data(lw_tcp *tcp) {
    return tcp->data;
}

int lw_tcp_read_start(lw_tcp *tcp, void *context, lw_tcp_read_cb on_read) {
    tcp->read_context = context;
    tcp->on_read = on_read;
    return uv_read_start((uv_stream_t *)&tcp->handle, tcp_alloc, tcp_read);
}

int lw_tcp_read_stop(lw_tcp *tcp) {
    return uv_read_stop((uv_stream_t *)&tcp->handle);
}

int lw_tcp_write_copy(
    lw_tcp *tcp,
    const void *data,
    size_t len,
    void *context,
    lw_tcp_done_cb on_done) {
    struct lw_write_request *write = malloc(sizeof(*write) + len);
    if (write == NULL) return UV_ENOMEM;
    write->tcp = tcp;
    write->context = context;
    write->on_done = on_done;
    write->len = len;
    if (len > 0) memcpy(write->data, data, len);
    write->request.data = write;
    uv_buf_t buffer = uv_buf_init((char *)write->data, (unsigned int)len);
    const int status = uv_write(&write->request, (uv_stream_t *)&tcp->handle, &buffer, 1, tcp_write_done);
    if (status < 0) free(write);
    return status;
}

void lw_tcp_close(lw_tcp *tcp, void *context, lw_tcp_close_cb on_closed) {
    if (tcp == NULL || uv_is_closing((uv_handle_t *)&tcp->handle)) return;
    tcp->close_context = context;
    tcp->on_closed = on_closed;
    uv_close((uv_handle_t *)&tcp->handle, tcp_closed);
}

static void timer_fire(uv_timer_t *handle) {
    struct lw_timer *timer = handle->data;
    if (timer->on_fire != NULL) {
        timer->on_fire(timer->fire_context, timer);
    }
}

static void timer_closed(uv_handle_t *handle) {
    struct lw_timer *timer = handle->data;
    if (timer->on_closed != NULL) {
        timer->on_closed(timer->close_context, timer, 0);
    }
    free(timer);
}

lw_timer *lw_timer_new_for_tcp(lw_tcp *tcp) {
    if (tcp == NULL) return NULL;
    struct lw_timer *timer = calloc(1, sizeof(*timer));
    if (timer == NULL) return NULL;
    const int status = uv_timer_init(tcp->handle.loop, &timer->handle);
    if (status < 0) {
        free(timer);
        return NULL;
    }
    timer->handle.data = timer;
    return timer;
}

void lw_timer_set_data(lw_timer *timer, void *data) {
    timer->data = data;
}

void *lw_timer_get_data(lw_timer *timer) {
    return timer->data;
}

int lw_timer_start(lw_timer *timer, void *context, lw_timer_cb on_fire, uint64_t timeout_ms) {
    timer->fire_context = context;
    timer->on_fire = on_fire;
    /* uv_timer_start on an already-active timer restarts the countdown. */
    return uv_timer_start(&timer->handle, timer_fire, timeout_ms, 0);
}

void lw_timer_close(lw_timer *timer, void *context, lw_timer_close_cb on_closed) {
    if (timer == NULL || uv_is_closing((uv_handle_t *)&timer->handle)) return;
    timer->close_context = context;
    timer->on_closed = on_closed;
    uv_close((uv_handle_t *)&timer->handle, timer_closed);
}
