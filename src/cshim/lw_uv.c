#include "lw_uv.h"

#include <limits.h>
#include <stdlib.h>
#include <string.h>

#include <uv.h>
#if TAGLINE_HAS_OPENSSL
#include <openssl/err.h>
#include <openssl/pem.h>
#include <openssl/ssl.h>
#include <openssl/x509.h>
#include <openssl/x509v3.h>
#endif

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
    int report_errors;
    void *drain_context;
    lw_tcp_drain_cb on_drain;
    uv_shutdown_t shutdown_request;
    int shutdown_state; /* 0 none, 1 waiting for TLS output, 2 issued */
    void *shutdown_context;
    lw_tcp_shutdown_cb on_shutdown;
#if TAGLINE_HAS_OPENSSL
    SSL *ssl;
    uint8_t *tls_output;
    size_t tls_output_len;
    size_t tls_output_capacity;
    int tls_write_busy;
#endif
};

struct lw_tcp_listener {
    uv_tcp_t handle;
    void *data;
    void *accept_context;
    lw_tcp_accept_cb on_accept;
    void *close_context;
    lw_tcp_listener_close_cb on_closed;
    int report_errors;
#if TAGLINE_HAS_OPENSSL
    SSL_CTX *ssl_ctx;
#endif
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

int lw_tls_available(void) {
    return TAGLINE_HAS_OPENSSL;
}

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

#if TAGLINE_HAS_OPENSSL
static int tls_append_output(struct lw_tcp *tcp) {
    uint8_t buffer[16384];
    while (BIO_pending(SSL_get_wbio(tcp->ssl)) > 0) {
        const int len = BIO_read(SSL_get_wbio(tcp->ssl), buffer, sizeof(buffer));
        if (len <= 0) return UV_EIO;
        if (tcp->tls_output_len + (size_t)len > tcp->tls_output_capacity) {
            size_t capacity = tcp->tls_output_capacity == 0 ? 16384 : tcp->tls_output_capacity;
            while (capacity < tcp->tls_output_len + (size_t)len) capacity *= 2;
            uint8_t *replacement = realloc(tcp->tls_output, capacity);
            if (replacement == NULL) return UV_ENOMEM;
            tcp->tls_output = replacement;
            tcp->tls_output_capacity = capacity;
        }
        memcpy(tcp->tls_output + tcp->tls_output_len, buffer, (size_t)len);
        tcp->tls_output_len += (size_t)len;
    }
    return 0;
}
#endif

#if TAGLINE_HAS_OPENSSL
static void tcp_flush_tls(struct lw_tcp *tcp);
#endif

/* A failure on a reporting connection goes to the owner, which closes. */
static void tcp_fail(struct lw_tcp *tcp, int64_t status) {
    if (tcp->report_errors) {
        if (tcp->on_read != NULL) tcp->on_read(tcp->read_context, tcp, NULL, 0, status);
        uv_read_stop((uv_stream_t *)&tcp->handle);
        return;
    }
    lw_tcp_close(tcp, NULL, NULL);
}

#if TAGLINE_HAS_OPENSSL
/* Hands buffered plaintext to the owner until OpenSSL needs more input or
 * the owner pauses (lw_tcp_read_stop) or closes the connection. */
static void tls_deliver(struct lw_tcp *tcp) {
    uint8_t plaintext[16384];
    for (;;) {
        if (uv_is_closing((uv_handle_t *)&tcp->handle) || !uv_is_active((uv_handle_t *)&tcp->handle)) return;
        const int len = SSL_read(tcp->ssl, plaintext, sizeof(plaintext));
        if (len > 0) {
            if (tcp->on_read != NULL) tcp->on_read(tcp->read_context, tcp, plaintext, (size_t)len, len);
            continue;
        }
        const int error = SSL_get_error(tcp->ssl, len);
        /* Post-handshake records may produce output (for example a
         * KeyUpdate response or an alert). */
        if (tls_append_output(tcp) == 0) tcp_flush_tls(tcp);
        if (error == SSL_ERROR_WANT_READ || error == SSL_ERROR_WANT_WRITE) return;
        ERR_clear_error();
        tcp_fail(tcp, error == SSL_ERROR_ZERO_RETURN ? UV_EOF : UV_EPROTO);
        return;
    }
}
#endif

static void tcp_read(uv_stream_t *stream, ssize_t nread, const uv_buf_t *buf) {
    struct lw_tcp *tcp = stream->data;
    (void)buf;
#if TAGLINE_HAS_OPENSSL
    if (tcp->ssl != NULL && nread < 0) {
        /* EOF or a read error during the handshake must release the TLS
         * connection through the normal libuv close callback. */
        tcp_fail(tcp, nread);
        return;
    }
    if (tcp->ssl != NULL && nread > 0) {
        if (BIO_write(SSL_get_rbio(tcp->ssl), tcp->read_buffer, (int)nread) <= 0) {
            tcp_fail(tcp, UV_ENOMEM);
            return;
        }
        if (SSL_is_init_finished(tcp->ssl) == 0) {
            const int result = SSL_do_handshake(tcp->ssl);
            if (result <= 0) {
                const int error = SSL_get_error(tcp->ssl, result);
                if (error != SSL_ERROR_WANT_READ && error != SSL_ERROR_WANT_WRITE) {
                    ERR_clear_error();
                    /* Send the alert before reporting. */
                    if (tls_append_output(tcp) == 0) tcp_flush_tls(tcp);
                    tcp_fail(tcp, UV_EPROTO);
                    return;
                }
            }
        }
        if (tls_append_output(tcp) != 0) {
            tcp_fail(tcp, UV_ENOMEM);
            return;
        }
        tcp_flush_tls(tcp);
        if (SSL_is_init_finished(tcp->ssl) == 0) return;
        tls_deliver(tcp);
        return;
    }
#else
    if (nread < 0) {
        lw_tcp_close(tcp, NULL, NULL);
        return;
    }
#endif
#if TAGLINE_HAS_OPENSSL
    if (tcp->ssl == NULL && tcp->on_read != NULL) {
#else
    if (tcp->on_read != NULL) {
#endif
        const size_t len = nread > 0 ? (size_t)nread : 0;
        tcp->on_read(tcp->read_context, tcp, tcp->read_buffer, len, (int64_t)nread);
    }
}

static void tcp_after_write(struct lw_tcp *tcp);

static void tcp_write_done(uv_write_t *request, int status) {
    struct lw_write_request *write = request->data;
    struct lw_tcp *tcp = write->tcp;
    if (write->on_done != NULL) {
        write->on_done(write->context, write->tcp, status, write->len);
    }
    free(write);
#if TAGLINE_HAS_OPENSSL
    tcp->tls_write_busy = 0;
    tcp_flush_tls(tcp);
#endif
    tcp_after_write(tcp);
}

#if TAGLINE_HAS_OPENSSL
static void tcp_flush_tls(struct lw_tcp *tcp) {
    if (tcp->tls_write_busy || tcp->tls_output_len == 0 || uv_is_closing((uv_handle_t *)&tcp->handle)) return;
    struct lw_write_request *write = malloc(sizeof(*write) + tcp->tls_output_len);
    if (write == NULL) {
        lw_tcp_close(tcp, NULL, NULL);
        return;
    }
    write->tcp = tcp;
    write->context = NULL;
    write->on_done = NULL;
    write->len = tcp->tls_output_len;
    memcpy(write->data, tcp->tls_output, tcp->tls_output_len);
    write->request.data = write;
    const uv_buf_t buffer = uv_buf_init((char *)write->data, (unsigned int)write->len);
    const int status = uv_write(&write->request, (uv_stream_t *)&tcp->handle, &buffer, 1, tcp_write_done);
    if (status < 0) {
        free(write);
        lw_tcp_close(tcp, NULL, NULL);
        return;
    }
    tcp->tls_output_len = 0;
    tcp->tls_write_busy = 1;
}
#endif

static void tcp_closed(uv_handle_t *handle) {
    struct lw_tcp *tcp = handle->data;
    if (tcp->on_closed != NULL) {
        tcp->on_closed(tcp->close_context, tcp, 0);
    }
    free(tcp->read_buffer);
#if TAGLINE_HAS_OPENSSL
    if (tcp->ssl != NULL) SSL_free(tcp->ssl);
    free(tcp->tls_output);
#endif
    free(tcp);
}

static void listener_closed(uv_handle_t *handle) {
    struct lw_tcp_listener *listener = handle->data;
    if (listener->on_closed != NULL) {
        listener->on_closed(listener->close_context, listener, 0);
    }
#if TAGLINE_HAS_OPENSSL
    if (listener->ssl_ctx != NULL) SSL_CTX_free(listener->ssl_ctx);
#endif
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
    client->report_errors = listener->report_errors;
#if TAGLINE_HAS_OPENSSL
    if (listener->ssl_ctx != NULL) {
        client->ssl = SSL_new(listener->ssl_ctx);
        if (client->ssl == NULL) {
            uv_close((uv_handle_t *)&client->handle, tcp_closed);
            listener->on_accept(listener->accept_context, NULL, UV_EPROTO);
            return;
        }
        BIO *read_bio = BIO_new(BIO_s_mem());
        BIO *write_bio = BIO_new(BIO_s_mem());
        if (read_bio == NULL || write_bio == NULL) {
            BIO_free(read_bio);
            BIO_free(write_bio);
            SSL_free(client->ssl);
            client->ssl = NULL;
            uv_close((uv_handle_t *)&client->handle, tcp_closed);
            listener->on_accept(listener->accept_context, NULL, UV_ENOMEM);
            return;
        }
        SSL_set_accept_state(client->ssl);
        SSL_set_bio(client->ssl, read_bio, write_bio);
    }
#endif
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
    const char *tls_cert_path,
    const char *tls_key_path,
    void *context,
    lw_tcp_accept_cb on_accept,
    lw_tcp_listener **out_listener) {
#if !TAGLINE_HAS_OPENSSL
    if (tls_cert_path != NULL || tls_key_path != NULL) return UV_ENOTSUP;
#endif
    struct lw_tcp_listener *listener = calloc(1, sizeof(*listener));
    if (listener == NULL) return UV_ENOMEM;

    int status = uv_tcp_init((uv_loop_t *)loop, &listener->handle);
    if (status < 0) goto fail;
    listener->handle.data = listener;
    listener->accept_context = context;
    listener->on_accept = on_accept;
#if TAGLINE_HAS_OPENSSL
    if (tls_cert_path != NULL && tls_key_path != NULL) {
        listener->ssl_ctx = SSL_CTX_new(TLS_server_method());
        if (listener->ssl_ctx == NULL ||
            SSL_CTX_use_certificate_file(listener->ssl_ctx, tls_cert_path, SSL_FILETYPE_PEM) != 1 ||
            SSL_CTX_use_PrivateKey_file(listener->ssl_ctx, tls_key_path, SSL_FILETYPE_PEM) != 1 ||
            SSL_CTX_check_private_key(listener->ssl_ctx) != 1) {
            if (listener->handle.loop != NULL) {
                uv_close((uv_handle_t *)&listener->handle, listener_closed);
            } else {
                if (listener->ssl_ctx != NULL) SSL_CTX_free(listener->ssl_ctx);
            listener->ssl_ctx = NULL;
                free(listener);
            }
            return UV_EINVAL;
        }
    }
#endif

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
#if TAGLINE_HAS_OPENSSL
    if (listener->ssl_ctx != NULL) {
        SSL_CTX_free(listener->ssl_ctx);
        listener->ssl_ctx = NULL;
    }
#endif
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

int lw_tcp_peer_ip(lw_tcp *tcp, char *buffer, size_t capacity) {
    struct sockaddr_storage address;
    int length = sizeof(address);
    int status = uv_tcp_getpeername(&tcp->handle, (struct sockaddr *)&address, &length);
    if (status != 0) return status;
    if (address.ss_family == AF_INET6) return uv_ip6_name((const struct sockaddr_in6 *)&address, buffer, capacity);
    if (address.ss_family == AF_INET) return uv_ip4_name((const struct sockaddr_in *)&address, buffer, capacity);
    return UV_EAFNOSUPPORT;
}

int lw_tcp_read_start(lw_tcp *tcp, void *context, lw_tcp_read_cb on_read) {
    tcp->read_context = context;
    tcp->on_read = on_read;
    const int status = uv_read_start((uv_stream_t *)&tcp->handle, tcp_alloc, tcp_read);
#if TAGLINE_HAS_OPENSSL
    /* Resuming a reporting TLS connection delivers plaintext that was
     * decrypted before it paused. This may call on_read before returning. */
    if (status == 0 && tcp->report_errors && tcp->ssl != NULL && SSL_is_init_finished(tcp->ssl)) tls_deliver(tcp);
#endif
    return status;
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
#if TAGLINE_HAS_OPENSSL
    if (tcp->ssl != NULL) {
        size_t offset = 0;
        while (offset < len) {
            const size_t remaining = len - offset;
            const int chunk = remaining > INT_MAX ? INT_MAX : (int)remaining;
            const int written = SSL_write(tcp->ssl, (const uint8_t *)data + offset, chunk);
            if (written <= 0) {
                const int error = SSL_get_error(tcp->ssl, written);
                if (error == SSL_ERROR_WANT_READ || error == SSL_ERROR_WANT_WRITE) return UV_EAGAIN;
                return UV_EPIPE;
            }
            offset += (size_t)written;
        }
        if (tls_append_output(tcp) != 0) return UV_ENOMEM;
        tcp_flush_tls(tcp);
        if (on_done != NULL) on_done(context, tcp, 0, len);
        return 0;
    }
#endif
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

/* ------------------------------------------------------------------ */
/* TLS server contexts and reporting listeners (Basic Station WSS).    */

struct lw_tls_server {
#if TAGLINE_HAS_OPENSSL
    SSL_CTX *ctx;
#else
    int unused;
#endif
};

#if TAGLINE_HAS_OPENSSL
static int load_ca(SSL_CTX *ctx, const char *pem, size_t len) {
    BIO *bio = BIO_new_mem_buf(pem, (int)len);
    if (bio == NULL) return 0;
    X509_STORE *store = SSL_CTX_get_cert_store(ctx);
    int added = 0;
    for (;;) {
        X509 *cert = PEM_read_bio_X509(bio, NULL, NULL, NULL);
        if (cert == NULL) break;
        if (X509_STORE_add_cert(store, cert) == 1) added++;
        X509_free(cert);
    }
    ERR_clear_error();
    BIO_free(bio);
    return added;
}

static int use_chain(SSL_CTX *ctx, const char *pem, size_t len) {
    BIO *bio = BIO_new_mem_buf(pem, (int)len);
    if (bio == NULL) return 0;
    X509 *leaf = PEM_read_bio_X509(bio, NULL, NULL, NULL);
    int ok = leaf != NULL && SSL_CTX_use_certificate(ctx, leaf) == 1;
    X509_free(leaf);
    while (ok) {
        X509 *extra = PEM_read_bio_X509(bio, NULL, NULL, NULL);
        if (extra == NULL) break;
        if (SSL_CTX_add_extra_chain_cert(ctx, extra) != 1) {
            X509_free(extra);
            ok = 0;
        }
    }
    ERR_clear_error();
    BIO_free(bio);
    return ok;
}

static int use_key(SSL_CTX *ctx, const char *pem, size_t len) {
    BIO *bio = BIO_new_mem_buf(pem, (int)len);
    if (bio == NULL) return 0;
    EVP_PKEY *key = PEM_read_bio_PrivateKey(bio, NULL, NULL, NULL);
    const int ok = key != NULL && SSL_CTX_use_PrivateKey(ctx, key) == 1 && SSL_CTX_check_private_key(ctx) == 1;
    EVP_PKEY_free(key);
    ERR_clear_error();
    BIO_free(bio);
    return ok;
}
#endif

int lw_tls_server_new(
    const char *cert_pem,
    size_t cert_len,
    const char *key_pem,
    size_t key_len,
    const char *client_ca_pem,
    size_t client_ca_len,
    int64_t verify_time,
    lw_tls_server **out_server) {
#if TAGLINE_HAS_OPENSSL
    if (cert_len > INT_MAX || key_len > INT_MAX || client_ca_len > INT_MAX) return UV_EINVAL;
    struct lw_tls_server *server = calloc(1, sizeof(*server));
    if (server == NULL) return UV_ENOMEM;
    server->ctx = SSL_CTX_new(TLS_server_method());
    if (server->ctx == NULL) goto fail;
    if (SSL_CTX_set_min_proto_version(server->ctx, TLS1_2_VERSION) != 1 ||
        SSL_CTX_set_max_proto_version(server->ctx, TLS1_3_VERSION) != 1)
        goto fail;
    SSL_CTX_set_options(server->ctx, SSL_OP_NO_RENEGOTIATION | SSL_OP_NO_TICKET);
    SSL_CTX_set_max_early_data(server->ctx, 0);
    SSL_CTX_set_session_cache_mode(server->ctx, SSL_SESS_CACHE_OFF);
    if (!use_chain(server->ctx, cert_pem, cert_len) || !use_key(server->ctx, key_pem, key_len)) goto fail;
    if (client_ca_pem != NULL) {
        if (load_ca(server->ctx, client_ca_pem, client_ca_len) == 0) goto fail;
        SSL_CTX_set_verify(server->ctx, SSL_VERIFY_PEER | SSL_VERIFY_FAIL_IF_NO_PEER_CERT, NULL);
        if (verify_time != 0) X509_VERIFY_PARAM_set_time(SSL_CTX_get0_param(server->ctx), (time_t)verify_time);
    }
    *out_server = server;
    return 0;
fail:
    ERR_clear_error();
    if (server->ctx != NULL) SSL_CTX_free(server->ctx);
    free(server);
    return UV_EINVAL;
#else
    (void)cert_pem; (void)cert_len; (void)key_pem; (void)key_len;
    (void)client_ca_pem; (void)client_ca_len; (void)verify_time; (void)out_server;
    return UV_ENOTSUP;
#endif
}

int lw_tls_pem_certificate_count(const char *pem, size_t len) {
#if TAGLINE_HAS_OPENSSL
    if (len > INT_MAX) return UV_EINVAL;
    BIO *bio = BIO_new_mem_buf(pem, (int)len);
    if (bio == NULL) return UV_ENOMEM;
    int count = 0;
    for (;;) {
        X509 *cert = PEM_read_bio_X509(bio, NULL, NULL, NULL);
        if (cert == NULL) break;
        count++;
        X509_free(cert);
    }
    unsigned long failure = ERR_peek_last_error();
    if (failure != 0 && ERR_GET_REASON(failure) != PEM_R_NO_START_LINE) count = UV_EINVAL;
    ERR_clear_error();
    BIO_free(bio);
    return count;
#else
    (void)pem; (void)len;
    return UV_ENOTSUP;
#endif
}

int lw_tls_server_matches_host(lw_tls_server *server, const char *host) {
#if TAGLINE_HAS_OPENSSL
    X509 *leaf = SSL_CTX_get0_certificate(server->ctx);
    if (leaf == NULL) return 0;
    struct sockaddr_storage address;
    if (uv_ip4_addr(host, 0, (struct sockaddr_in *)&address) == 0 ||
        uv_ip6_addr(host, 0, (struct sockaddr_in6 *)&address) == 0)
        return X509_check_ip_asc(leaf, host, 0) == 1;
    return X509_check_host(leaf, host, 0,
        X509_CHECK_FLAG_NEVER_CHECK_SUBJECT | X509_CHECK_FLAG_NO_PARTIAL_WILDCARDS, NULL) == 1;
#else
    (void)server; (void)host;
    return 0;
#endif
}

void lw_tls_server_free(lw_tls_server *server) {
    if (server == NULL) return;
#if TAGLINE_HAS_OPENSSL
    SSL_CTX_free(server->ctx);
#endif
    free(server);
}

int lw_tcp_listen(
    lw_loop *loop,
    const char *address,
    uint16_t port,
    int backlog,
    lw_tls_server *tls,
    void *context,
    lw_tcp_accept_cb on_accept,
    lw_tcp_listener **out_listener) {
#if !TAGLINE_HAS_OPENSSL
    if (tls != NULL) return UV_ENOTSUP;
#endif
    struct sockaddr_storage addr;
    int status = uv_ip4_addr(address, port, (struct sockaddr_in *)&addr);
    if (status < 0) status = uv_ip6_addr(address, port, (struct sockaddr_in6 *)&addr);
    if (status < 0) return status;
    struct lw_tcp_listener *listener = calloc(1, sizeof(*listener));
    if (listener == NULL) return UV_ENOMEM;
    status = uv_tcp_init((uv_loop_t *)loop, &listener->handle);
    if (status < 0) {
        free(listener);
        return status;
    }
    listener->handle.data = listener;
    listener->accept_context = context;
    listener->on_accept = on_accept;
    listener->report_errors = 1;
#if TAGLINE_HAS_OPENSSL
    if (tls != NULL) {
        SSL_CTX_up_ref(tls->ctx);
        listener->ssl_ctx = tls->ctx;
    }
#endif
    status = uv_tcp_bind(&listener->handle, (const struct sockaddr *)&addr, 0);
    if (status == 0) status = uv_listen((uv_stream_t *)&listener->handle, backlog, tcp_accept);
    if (status < 0) {
        /* listener_closed releases the context reference. */
        uv_close((uv_handle_t *)&listener->handle, listener_closed);
        return status;
    }
    *out_listener = listener;
    return 0;
}

int lw_tcp_listener_port(lw_tcp_listener *listener) {
    struct sockaddr_storage address;
    int length = sizeof(address);
    const int status = uv_tcp_getsockname(&listener->handle, (struct sockaddr *)&address, &length);
    if (status != 0) return status;
    if (address.ss_family == AF_INET) return ntohs(((struct sockaddr_in *)&address)->sin_port);
    if (address.ss_family == AF_INET6) return ntohs(((struct sockaddr_in6 *)&address)->sin6_port);
    return UV_EAFNOSUPPORT;
}

int64_t lw_tcp_peer_certificate_der(lw_tcp *tcp, uint8_t *buffer, size_t capacity) {
#if TAGLINE_HAS_OPENSSL
    if (tcp->ssl == NULL) return 0;
    X509 *peer = SSL_get1_peer_certificate(tcp->ssl);
    if (peer == NULL) return 0;
    const int len = i2d_X509(peer, NULL);
    if (len > 0 && (size_t)len <= capacity) {
        uint8_t *cursor = buffer;
        i2d_X509(peer, &cursor);
    }
    X509_free(peer);
    return len < 0 ? UV_EPROTO : len;
#else
    (void)tcp; (void)buffer; (void)capacity;
    return 0;
#endif
}

void lw_tcp_on_drain(lw_tcp *tcp, void *context, lw_tcp_drain_cb on_drain) {
    tcp->drain_context = context;
    tcp->on_drain = on_drain;
}

size_t lw_tcp_unflushed(lw_tcp *tcp) {
    size_t pending = uv_stream_get_write_queue_size((uv_stream_t *)&tcp->handle);
#if TAGLINE_HAS_OPENSSL
    pending += tcp->tls_output_len;
    if (tcp->tls_write_busy) pending += 1;
#endif
    return pending;
}

static void tcp_shutdown_done(uv_shutdown_t *request, int status) {
    struct lw_tcp *tcp = request->data;
    if (tcp->on_shutdown != NULL) tcp->on_shutdown(tcp->shutdown_context, tcp, status);
}

static void tcp_issue_shutdown(struct lw_tcp *tcp) {
    tcp->shutdown_state = 2;
    tcp->shutdown_request.data = tcp;
    const int status = uv_shutdown(&tcp->shutdown_request, (uv_stream_t *)&tcp->handle, tcp_shutdown_done);
    if (status < 0 && tcp->on_shutdown != NULL) tcp->on_shutdown(tcp->shutdown_context, tcp, status);
}

static void tcp_after_write(struct lw_tcp *tcp) {
    if (uv_is_closing((uv_handle_t *)&tcp->handle)) return;
#if TAGLINE_HAS_OPENSSL
    /* A deferred shutdown queues behind the TLS write just started. */
    if (tcp->shutdown_state == 1) tcp_issue_shutdown(tcp);
#endif
    if (tcp->on_drain != NULL && lw_tcp_unflushed(tcp) == 0) tcp->on_drain(tcp->drain_context, tcp);
}

int lw_tcp_shutdown(lw_tcp *tcp, void *context, lw_tcp_shutdown_cb on_done) {
    if (tcp->shutdown_state != 0 || uv_is_closing((uv_handle_t *)&tcp->handle)) return UV_EALREADY;
    tcp->shutdown_context = context;
    tcp->on_shutdown = on_done;
#if TAGLINE_HAS_OPENSSL
    if (tcp->ssl != NULL) {
        if (SSL_is_init_finished(tcp->ssl)) (void)SSL_shutdown(tcp->ssl);
        ERR_clear_error();
        if (tls_append_output(tcp) != 0) return UV_ENOMEM;
        tcp_flush_tls(tcp);
        if (tcp->tls_output_len != 0) {
            /* tcp_flush_tls could not start: a TLS write is in flight. */
            tcp->shutdown_state = 1;
            return 0;
        }
    }
#endif
    tcp_issue_shutdown(tcp);
    return 0;
}
