/* Minimal POSIX TCP + OpenSSL TLS client binding for Rc.HttpClient & Rc.NodeAgent. */
#include <lean/lean.h>
#if !defined(_WIN32)
#include <openssl/ssl.h>
#include <openssl/err.h>
#include <openssl/x509v3.h>
#include <arpa/inet.h>
#include <netinet/tcp.h>
#include <sys/types.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <netdb.h>
#include <poll.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
static void ignore_sigpipe(void) {
    static int done = 0;
    if (!done) { signal(SIGPIPE, SIG_IGN); done = 1; }
}
static int tcp_dial(const char *host, uint16_t port) {
    ignore_sigpipe();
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
        fcntl(fd, F_SETFD, FD_CLOEXEC);
        int one = 1;
        setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &one, sizeof(one));
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
#ifdef SO_NOSIGPIPE
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
        struct timeval tv = { 15, 0 };
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
        if (connect(fd, rp->ai_addr, rp->ai_addrlen) == 0) break;
        close(fd); fd = -1;
    }
    freeaddrinfo(res);
    return fd;
}
static int is_ip_literal(const char *host) {
    struct in_addr a4; struct in6_addr a6;
    return inet_pton(AF_INET, host, &a4) == 1 || inet_pton(AF_INET6, host, &a6) == 1;
}
static void tls_cleanup(int fd, SSL *ssl, SSL_CTX *ctx, int shut) {
    if (ssl) { if (shut) SSL_shutdown(ssl); SSL_free(ssl); }
    if (ctx) SSL_CTX_free(ctx);
    if (fd >= 0) close(fd);
}
static int tls_attach(int fd, const char *host, SSL_CTX **out_ctx, SSL **out_ssl) {
    SSL_CTX *ctx = SSL_CTX_new(TLS_client_method());
    if (!ctx) return 0;
    SSL_CTX_set_default_verify_paths(ctx);
    SSL_CTX_set_verify(ctx, SSL_VERIFY_PEER, NULL);
    SSL *ssl = SSL_new(ctx);
    if (!ssl) { SSL_CTX_free(ctx); return 0; }
    int ok = is_ip_literal(host)
        ? X509_VERIFY_PARAM_set1_ip_asc(SSL_get0_param(ssl), host)
        : (SSL_set_tlsext_host_name(ssl, host), SSL_set1_host(ssl, host));
    if (!ok || !SSL_set_fd(ssl, fd) || SSL_connect(ssl) != 1) {
        tls_cleanup(-1, ssl, ctx, 0); return 0;
    }
    *out_ctx = ctx; *out_ssl = ssl;
    return 1;
}
/* 1 only if the requested event fired (poll() reports >0 for HUP/ERR regardless,
 * which spun retry loops forever on dead sockets); HUP=readable for POLLIN. */
static int wait_fd(int fd, short ev, int ms) {
    struct pollfd pfd = { fd, ev, 0 }; int r;
    do { pfd.revents = 0; r = poll(&pfd, 1, ms); } while (r < 0 && errno == EINTR);
    if (r <= 0) return r;
    if (pfd.revents & (POLLERR | POLLNVAL)) return -1;
    if ((pfd.revents & ev) || ((ev & POLLIN) && (pfd.revents & POLLHUP))) return 1;
    return 0;
}
static int write_all_stream(int fd, SSL *ssl, const uint8_t *buf, size_t len) {
    size_t sent = 0;
    while (sent < len) {
        ssize_t n;
        if (ssl) {
            n = SSL_write(ssl, buf + sent, (int)(len - sent));
            if (n <= 0) {
                int err = SSL_get_error(ssl, (int)n);
                if (err == SSL_ERROR_WANT_READ && wait_fd(fd, POLLIN, 15000) > 0) continue;
                if (err == SSL_ERROR_WANT_WRITE && wait_fd(fd, POLLOUT, 15000) > 0) continue;
                return 0;
            }
        } else {
            n = write(fd, buf + sent, len - sent);
            if (n < 0 && errno == EINTR) continue;
            if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) && wait_fd(fd, POLLOUT, 15000) > 0) continue;
            if (n <= 0) return 0;
        }
        sent += (size_t)n;
    }
    return 1;
}
static lean_obj_res mk_none_io(void) { return lean_io_result_mk_ok(lean_box(0)); }
static lean_obj_res mk_some_bool_io(int b) {
    lean_object *some = lean_alloc_ctor(1, 1, 0); lean_ctor_set(some, 0, lean_box(b ? 1 : 0));
    return lean_io_result_mk_ok(some);
}
static lean_obj_res mk_some_bytes_io(const uint8_t *buf, size_t len) {
    lean_object *ba = lean_alloc_sarray(1, len, len);
    if (len > 0) memcpy(lean_sarray_cptr(ba), buf, len);
    lean_object *some = lean_alloc_ctor(1, 1, 0); lean_ctor_set(some, 0, ba);
    return lean_io_result_mk_ok(some);
}
lean_obj_res rc_http_exchange(b_lean_obj_arg host_s, uint32_t port, uint8_t use_tls,
                              b_lean_obj_arg req_ba, lean_obj_arg w) {
    (void)w;
    const char *host = lean_string_cstr(host_s);
    int fd = tcp_dial(host, (uint16_t)port);
    if (fd < 0) return mk_none_io();
    SSL_CTX *ctx = NULL; SSL *ssl = NULL;
    if (use_tls && !tls_attach(fd, host, &ctx, &ssl)) { close(fd); return mk_none_io(); }
    if (!write_all_stream(fd, ssl, lean_sarray_cptr(req_ba), lean_sarray_size(req_ba))) {
        tls_cleanup(fd, ssl, ctx, 0); return mk_none_io();
    }
    size_t cap = 65536, len = 0;
    uint8_t *out = malloc(cap);
    if (!out) { tls_cleanup(fd, ssl, ctx, 0); return mk_none_io(); }
    int failed = 0;
    for (;;) {
        if (len + 16384 > cap) {
            if (cap >= 64 * 1024 * 1024) break;
            cap *= 2;
            uint8_t *nb = realloc(out, cap);
            if (!nb) { failed = 1; break; }
            out = nb;
        }
        ssize_t n;
        if (ssl) {
            n = SSL_read(ssl, out + len, 16384);
            if (n <= 0) {
                int err = SSL_get_error(ssl, (int)n);
                if (err == SSL_ERROR_WANT_READ || err == SSL_ERROR_WANT_WRITE) continue;
                if (err != SSL_ERROR_ZERO_RETURN && len == 0) failed = 1;
                break;
            }
        } else {
            n = read(fd, out + len, 16384);
            if (n < 0 && errno == EINTR) continue;
            if (n < 0) { failed = 1; break; }
            if (n == 0) break;
        }
        len += (size_t)n;
    }
    tls_cleanup(fd, ssl, ctx, 1);
    if (failed) { free(out); return mk_none_io(); }
    lean_obj_res r = mk_some_bytes_io(out, len);
    free(out);
    return r;
}
#define RC_TLS_SLOTS 32
typedef struct { int used; int closing; int refcnt; int fd; SSL_CTX *ctx; SSL *ssl; } rc_tls_slot;
static rc_tls_slot g_tls_slots[RC_TLS_SLOTS];
static pthread_mutex_t g_tls_mu = PTHREAD_MUTEX_INITIALIZER;
static void rc_tls_free_inner(rc_tls_slot s) { tls_cleanup(s.fd, s.ssl, s.ctx, 1); }
static rc_tls_slot *rc_tls_acquire(uint32_t h) {
    pthread_mutex_lock(&g_tls_mu);
    rc_tls_slot *s = (h < RC_TLS_SLOTS && g_tls_slots[h].used && !g_tls_slots[h].closing) ? &g_tls_slots[h] : NULL;
    if (s) s->refcnt++;
    pthread_mutex_unlock(&g_tls_mu);
    return s;
}
static void rc_tls_release(uint32_t h) {
    rc_tls_slot dead = {0}; int do_free = 0;
    pthread_mutex_lock(&g_tls_mu);
    if (h < RC_TLS_SLOTS && g_tls_slots[h].used && --g_tls_slots[h].refcnt <= 0 && g_tls_slots[h].closing) {
        dead = g_tls_slots[h]; memset(&g_tls_slots[h], 0, sizeof(g_tls_slots[h])); do_free = 1;
    }
    pthread_mutex_unlock(&g_tls_mu);
    if (do_free) rc_tls_free_inner(dead);
}
lean_obj_res rc_tls_connect(b_lean_obj_arg host_s, uint32_t port, uint8_t use_tls, lean_obj_arg w) {
    (void)w;
    const char *host = lean_string_cstr(host_s);
    int fd = tcp_dial(host, (uint16_t)port);
    if (fd < 0) return mk_none_io();
    SSL_CTX *ctx = NULL; SSL *ssl = NULL;
    if (use_tls && !tls_attach(fd, host, &ctx, &ssl)) { close(fd); return mk_none_io(); }
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl >= 0) fcntl(fd, F_SETFL, fl | O_NONBLOCK);
    pthread_mutex_lock(&g_tls_mu);
    int slot = -1;
    for (int i = 0; i < RC_TLS_SLOTS; i++) if (!g_tls_slots[i].used) { slot = i; break; }
    if (slot >= 0) {
        g_tls_slots[slot] = (rc_tls_slot){ 1, 0, 0, fd, ctx, ssl };
    }
    pthread_mutex_unlock(&g_tls_mu);
    if (slot < 0) { tls_cleanup(fd, ssl, ctx, 0); return mk_none_io(); }
    lean_object *some = lean_alloc_ctor(1, 1, 0);
    lean_ctor_set(some, 0, lean_box_uint32((uint32_t)slot));
    return lean_io_result_mk_ok(some);
}
lean_obj_res rc_tls_write(uint32_t h, b_lean_obj_arg data_ba, lean_obj_arg w) {
    (void)w;
    rc_tls_slot *s = rc_tls_acquire(h);
    if (!s) return lean_io_result_mk_ok(lean_box(0));
    int ok = write_all_stream(s->fd, s->ssl, lean_sarray_cptr(data_ba), lean_sarray_size(data_ba));
    rc_tls_release(h);
    return lean_io_result_mk_ok(lean_box(ok ? 1 : 0));
}
lean_obj_res rc_tls_read(uint32_t h, uint32_t max_bytes, lean_obj_arg w) {
    (void)w;
    rc_tls_slot *s = rc_tls_acquire(h);
    if (!s) return mk_none_io();
    size_t cap = max_bytes == 0 ? 1 : (max_bytes > 65536 ? 65536 : max_bytes);
    uint8_t *buf = malloc(cap);
    if (!buf) { rc_tls_release(h); return mk_none_io(); }
    ssize_t n;
    for (;;) {
        if (s->ssl) {
            n = SSL_read(s->ssl, buf, (int)cap);
            if (n <= 0) {
                int err = SSL_get_error(s->ssl, (int)n);
                if (err == SSL_ERROR_WANT_READ && wait_fd(s->fd, POLLIN, 10000) > 0) continue;
                if (err == SSL_ERROR_WANT_WRITE && wait_fd(s->fd, POLLOUT, 10000) > 0) continue;
                if (err == SSL_ERROR_ZERO_RETURN) { n = 0; break; }
                free(buf); rc_tls_release(h); return mk_none_io();
            }
            break;
        } else {
            n = read(s->fd, buf, cap);
            if (n < 0 && errno == EINTR) continue;
            if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) && wait_fd(s->fd, POLLIN, 10000) > 0) continue;
            if (n < 0) { free(buf); rc_tls_release(h); return mk_none_io(); }
            break;
        }
    }
    lean_obj_res r = mk_some_bytes_io(buf, (size_t)n);
    free(buf); rc_tls_release(h);
    return r;
}
lean_obj_res rc_tls_poll(uint32_t h, uint32_t timeout_ms, lean_obj_arg w) {
    (void)w;
    rc_tls_slot *s = rc_tls_acquire(h);
    if (!s) return mk_none_io();
    if (s->ssl && SSL_pending(s->ssl) > 0) { rc_tls_release(h); return mk_some_bool_io(1); }
    struct pollfd pfd = { s->fd, POLLIN, 0 };
    int t = timeout_ms > 2147483647u ? 2147483647 : (int)timeout_ms;
    int r;
    do { pfd.revents = 0; r = poll(&pfd, 1, t); } while (r < 0 && errno == EINTR);
    if (r < 0) { rc_tls_release(h); return mk_none_io(); }
    if (r == 0) { rc_tls_release(h); return mk_some_bool_io(0); }
    if ((pfd.revents & (POLLIN | POLLHUP)) != 0) {
        if (s->ssl) {
            char peek_b;
            int pr = SSL_peek(s->ssl, &peek_b, 1);
            if (pr <= 0) {
                int err = SSL_get_error(s->ssl, pr);
                rc_tls_release(h);
                if (err == SSL_ERROR_WANT_READ || err == SSL_ERROR_WANT_WRITE) return mk_some_bool_io(0);
                if (err == SSL_ERROR_ZERO_RETURN) return mk_some_bool_io(1);
                return mk_none_io();
            }
        }
        rc_tls_release(h);
        return mk_some_bool_io(1);
    }
    rc_tls_release(h);
    return mk_none_io();
}
lean_obj_res rc_tls_close(uint32_t h, lean_obj_arg w) {
    (void)w;
    rc_tls_slot dead = {0};
    int do_free = 0, fd_to_shut = -1;
    pthread_mutex_lock(&g_tls_mu);
    if (h >= RC_TLS_SLOTS || !g_tls_slots[h].used || g_tls_slots[h].closing) {
        pthread_mutex_unlock(&g_tls_mu);
        return lean_io_result_mk_ok(lean_box(0));
    }
    g_tls_slots[h].closing = 1;
    fd_to_shut = g_tls_slots[h].fd;
    if (g_tls_slots[h].refcnt <= 0) {
        dead = g_tls_slots[h];
        memset(&g_tls_slots[h], 0, sizeof(g_tls_slots[h]));
        do_free = 1;
    }
    pthread_mutex_unlock(&g_tls_mu);
    if (do_free) rc_tls_free_inner(dead);
    else if (fd_to_shut >= 0) shutdown(fd_to_shut, SHUT_RDWR);
    return lean_io_result_mk_ok(lean_box(1));
}
#endif
