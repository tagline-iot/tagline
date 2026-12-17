/*
 * Test-only OpenSSL helpers for the Basic Station transport tests (port of
 * tagline-lns test/basic_station_server/station_tls_fixture.ml): P-256
 * self-signed certificates with chosen validity, and a non-blocking TLS
 * client that a test pumps alongside the libuv loop. Linked into test
 * binaries only.
 */
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#if TAGLINE_HAS_OPENSSL
#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/pem.h>
#include <openssl/rand.h>
#include <openssl/ssl.h>
#include <openssl/x509.h>

static char *bio_take(BIO *bio, size_t *len) {
    char *data = NULL;
    const long n = BIO_get_mem_data(bio, &data);
    char *copy = n > 0 ? malloc((size_t)n) : NULL;
    if (copy != NULL) {
        memcpy(copy, data, (size_t)n);
        *len = (size_t)n;
    }
    return copy;
}

/* A self-signed P-256 certificate (CN=common_name, valid from not_before to
 * not_after, Unix seconds) and its private key, as PEM. Free both with
 * lw_tls_fixture_free. Returns 0 on success. */
int lw_tls_fixture_selfsigned(
    const char *common_name,
    int64_t not_before,
    int64_t not_after,
    char **cert_pem,
    size_t *cert_len,
    char **key_pem,
    size_t *key_len) {
    int status = -1;
    EVP_PKEY *key = EVP_EC_gen("P-256");
    X509 *cert = X509_new();
    BIO *cert_bio = BIO_new(BIO_s_mem());
    BIO *key_bio = BIO_new(BIO_s_mem());
    if (key == NULL || cert == NULL || cert_bio == NULL || key_bio == NULL) goto done;
    X509_set_version(cert, 2);
    unsigned char serial[16];
    if (RAND_bytes(serial, sizeof(serial)) != 1) goto done;
    serial[0] &= 0x7f;
    BIGNUM *bn = BN_bin2bn(serial, sizeof(serial), NULL);
    BN_to_ASN1_INTEGER(bn, X509_get_serialNumber(cert));
    BN_free(bn);
    ASN1_TIME_set(X509_getm_notBefore(cert), (time_t)not_before);
    ASN1_TIME_set(X509_getm_notAfter(cert), (time_t)not_after);
    X509_NAME *name = X509_get_subject_name(cert);
    X509_NAME_add_entry_by_txt(name, "CN", MBSTRING_ASC, (const unsigned char *)common_name, -1, -1, 0);
    X509_set_issuer_name(cert, name);
    X509_set_pubkey(cert, key);
    if (X509_sign(cert, key, EVP_sha256()) <= 0) goto done;
    if (PEM_write_bio_X509(cert_bio, cert) != 1 || PEM_write_bio_PrivateKey(key_bio, key, NULL, NULL, 0, NULL, NULL) != 1)
        goto done;
    *cert_pem = bio_take(cert_bio, cert_len);
    *key_pem = bio_take(key_bio, key_len);
    if (*cert_pem == NULL || *key_pem == NULL) {
        free(*cert_pem);
        free(*key_pem);
        goto done;
    }
    status = 0;
done:
    ERR_clear_error();
    BIO_free(cert_bio);
    BIO_free(key_bio);
    X509_free(cert);
    EVP_PKEY_free(key);
    return status;
}

void lw_tls_fixture_free(void *pointer) {
    free(pointer);
}

/* The DER encoding of the first certificate in pem: length, or -1. When
 * the length exceeds capacity nothing is copied. */
int64_t lw_tls_fixture_der(const char *pem, size_t pem_len, uint8_t *buffer, size_t capacity) {
    BIO *bio = BIO_new_mem_buf(pem, (int)pem_len);
    X509 *cert = bio == NULL ? NULL : PEM_read_bio_X509(bio, NULL, NULL, NULL);
    BIO_free(bio);
    if (cert == NULL) {
        ERR_clear_error();
        return -1;
    }
    const int len = i2d_X509(cert, NULL);
    if (len > 0 && (size_t)len <= capacity) {
        uint8_t *cursor = buffer;
        i2d_X509(cert, &cursor);
    }
    X509_free(cert);
    return len;
}

struct lw_tls_fixture_client {
    SSL_CTX *ctx;
    SSL *ssl;
};

/* A TLS client on a connected, non-blocking socket. With cert_pem and
 * key_pem it presents that certificate. The server certificate is not
 * verified (the tests pin it by comparing DER). */
struct lw_tls_fixture_client *lw_tls_fixture_client_new(
    int fd,
    const char *cert_pem,
    size_t cert_len,
    const char *key_pem,
    size_t key_len) {
    struct lw_tls_fixture_client *client = calloc(1, sizeof(*client));
    if (client == NULL) return NULL;
    client->ctx = SSL_CTX_new(TLS_client_method());
    if (client->ctx == NULL) goto fail;
    SSL_CTX_set_verify(client->ctx, SSL_VERIFY_NONE, NULL);
    if (cert_pem != NULL) {
        BIO *cert_bio = BIO_new_mem_buf(cert_pem, (int)cert_len);
        BIO *key_bio = BIO_new_mem_buf(key_pem, (int)key_len);
        X509 *cert = cert_bio == NULL ? NULL : PEM_read_bio_X509(cert_bio, NULL, NULL, NULL);
        EVP_PKEY *key = key_bio == NULL ? NULL : PEM_read_bio_PrivateKey(key_bio, NULL, NULL, NULL);
        const int ok = cert != NULL && key != NULL && SSL_CTX_use_certificate(client->ctx, cert) == 1 &&
                       SSL_CTX_use_PrivateKey(client->ctx, key) == 1;
        X509_free(cert);
        EVP_PKEY_free(key);
        BIO_free(cert_bio);
        BIO_free(key_bio);
        if (!ok) goto fail;
    }
    client->ssl = SSL_new(client->ctx);
    if (client->ssl == NULL || SSL_set_fd(client->ssl, fd) != 1) goto fail;
    SSL_set_connect_state(client->ssl);
    return client;
fail:
    ERR_clear_error();
    if (client->ssl != NULL) SSL_free(client->ssl);
    if (client->ctx != NULL) SSL_CTX_free(client->ctx);
    free(client);
    return NULL;
}

void lw_tls_fixture_client_free(struct lw_tls_fixture_client *client) {
    if (client == NULL) return;
    SSL_free(client->ssl);
    SSL_CTX_free(client->ctx);
    free(client);
}

/* 1 when the handshake finished, 0 to retry later, -1 on failure. */
int lw_tls_fixture_client_handshake(struct lw_tls_fixture_client *client) {
    const int result = SSL_do_handshake(client->ssl);
    if (result == 1) return 1;
    const int error = SSL_get_error(client->ssl, result);
    ERR_clear_error();
    return error == SSL_ERROR_WANT_READ || error == SSL_ERROR_WANT_WRITE ? 0 : -1;
}

/* Bytes written, 0 to retry later, -1 on failure. */
int64_t lw_tls_fixture_client_write(struct lw_tls_fixture_client *client, const void *data, size_t len) {
    if (len == 0) return 0;
    const int result = SSL_write(client->ssl, data, (int)len);
    if (result > 0) return result;
    const int error = SSL_get_error(client->ssl, result);
    ERR_clear_error();
    return error == SSL_ERROR_WANT_READ || error == SSL_ERROR_WANT_WRITE ? 0 : -1;
}

/* Bytes read, 0 to retry later, -1 at end of stream (close_notify or TCP
 * EOF), -2 on failure. */
int64_t lw_tls_fixture_client_read(struct lw_tls_fixture_client *client, void *buffer, size_t capacity) {
    const int result = SSL_read(client->ssl, buffer, (int)capacity);
    if (result > 0) return result;
    const int error = SSL_get_error(client->ssl, result);
    ERR_clear_error();
    if (error == SSL_ERROR_WANT_READ || error == SSL_ERROR_WANT_WRITE) return 0;
    if (error == SSL_ERROR_ZERO_RETURN) return -1;
    if (error == SSL_ERROR_SYSCALL && result == 0) return -1;
    return -2;
}

#else
/* Without OpenSSL every helper fails; the TLS tests skip themselves. */
struct lw_tls_fixture_client;
int lw_tls_fixture_selfsigned(const char *a, int64_t b, int64_t c, char **d, size_t *e, char **f, size_t *g) {
    (void)a; (void)b; (void)c; (void)d; (void)e; (void)f; (void)g;
    return -1;
}
void lw_tls_fixture_free(void *pointer) { free(pointer); }
int64_t lw_tls_fixture_der(const char *a, size_t b, uint8_t *c, size_t d) {
    (void)a; (void)b; (void)c; (void)d;
    return -1;
}
struct lw_tls_fixture_client *lw_tls_fixture_client_new(int a, const char *b, size_t c, const char *d, size_t e) {
    (void)a; (void)b; (void)c; (void)d; (void)e;
    return NULL;
}
void lw_tls_fixture_client_free(struct lw_tls_fixture_client *client) { (void)client; }
int lw_tls_fixture_client_handshake(struct lw_tls_fixture_client *client) { (void)client; return -1; }
int64_t lw_tls_fixture_client_write(struct lw_tls_fixture_client *a, const void *b, size_t c) { (void)a; (void)b; (void)c; return -1; }
int64_t lw_tls_fixture_client_read(struct lw_tls_fixture_client *a, void *b, size_t c) { (void)a; (void)b; (void)c; return -2; }
#endif
