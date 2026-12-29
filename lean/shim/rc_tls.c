/* Minimal POSIX TCP + OpenSSL TLS client binding for Rc.HttpClient (no curl). */
#include <lean/lean.h>
#include <openssl/ssl.h>
#include <openssl/err.h>
#include <sys/types.h>
#include <sys/socket.h>
#include <netdb.h>
#include <unistd.h>
#include <string.h>
#include <stdlib.h>

static int tcp_dial(const char *host, uint16_t port) {
    struct addrinfo hints, *res = NULL, *rp;
    char port_s[16];
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    snprintf(port_s, sizeof(port_s), "%u", (unsigned)port);
    if (getaddrinfo(host, port_s, &hints, &res) != 0) return -1;
    int fd = -1;
    for (rp = res; rp != NULL; rp = rp->ai_next) {
        fd = socket(rp->ai_family, rp->ai_socktype, rp->ai_protocol);
        if (fd < 0) continue;
        struct timeval tv = { 15, 0 };
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
        if (connect(fd, rp->ai_addr, rp->ai_addrlen) == 0) break;
        close(fd); fd = -1;
    }
    freeaddrinfo(res);
    return fd;
}

static lean_obj_res mk_none_io(void) {
    return lean_io_result_mk_ok(lean_box(0));
}

static lean_obj_res mk_some_bytes_io(const uint8_t *buf, size_t len) {
    lean_object *ba = lean_alloc_sarray(1, len, len);
    if (len > 0) memcpy(lean_sarray_cptr(ba), buf, len);
    lean_object *some = lean_alloc_ctor(1, 1, 0);
    lean_ctor_set(some, 0, ba);
    return lean_io_result_mk_ok(some);
}

lean_obj_res rc_http_exchange(b_lean_obj_arg host_s, uint32_t port, uint8_t use_tls,
                              b_lean_obj_arg req_ba, lean_obj_arg w) {
    (void)w;
    const char *host = lean_string_cstr(host_s);
    const uint8_t *req = lean_sarray_cptr(req_ba);
    size_t req_len = lean_sarray_size(req_ba);
    int fd = tcp_dial(host, (uint16_t)port);
    if (fd < 0) return mk_none_io();

    SSL_CTX *ctx = NULL;
    SSL *ssl = NULL;
    if (use_tls) {
        ctx = SSL_CTX_new(TLS_client_method());
        if (!ctx) { close(fd); return mk_none_io(); }
        SSL_CTX_set_default_verify_paths(ctx);
        ssl = SSL_new(ctx);
        SSL_set_tlsext_host_name(ssl, host);
        SSL_set_fd(ssl, fd);
        if (SSL_connect(ssl) != 1) {
            SSL_free(ssl); SSL_CTX_free(ctx); close(fd); return mk_none_io();
        }
    }

    size_t sent = 0;
    while (sent < req_len) {
        ssize_t n = use_tls ? SSL_write(ssl, req + sent, (int)(req_len - sent))
                            : write(fd, req + sent, req_len - sent);
        if (n <= 0) {
            if (ssl) { SSL_free(ssl); SSL_CTX_free(ctx); }
            close(fd); return mk_none_io();
        }
        sent += (size_t)n;
    }

    size_t cap = 65536, len = 0;
    uint8_t *out = malloc(cap);
    if (!out) {
        if (ssl) { SSL_free(ssl); SSL_CTX_free(ctx); }
        close(fd); return mk_none_io();
    }
    for (;;) {
        if (len + 16384 > cap) {
            if (cap >= 64 * 1024 * 1024) break;
            cap *= 2;
            uint8_t *nb = realloc(out, cap);
            if (!nb) break;
            out = nb;
        }
        ssize_t n = use_tls ? SSL_read(ssl, out + len, 16384)
                            : read(fd, out + len, 16384);
        if (n <= 0) break;
        len += (size_t)n;
    }
    if (ssl) { SSL_shutdown(ssl); SSL_free(ssl); SSL_CTX_free(ctx); }
    close(fd);
    lean_obj_res r = mk_some_bytes_io(out, len);
    free(out);
    return r;
}
