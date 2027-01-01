#include "rc_internal.h"
#include <string.h>
/* rc_some_bool (Option Bool box) comes from rc_internal.h. */
/* Windows implementations live in rc_win32_net.c; this TU is POSIX-only. */
#if !defined(_WIN32)
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#ifdef MSG_NOSIGNAL
# define RC_SEND_FLAGS MSG_NOSIGNAL
#else
# define RC_SEND_FLAGS 0
#endif
lean_obj_res rc_socket_listen(uint32_t portArg) {
    signal(SIGPIPE, SIG_IGN);
    uint32_t port = portArg;
    if (port > 65535u) return rc_none();
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return rc_none();
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
#ifdef SO_NOSIGPIPE
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_ANY);
    addr.sin_port = htons((uint16_t)port);
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) { close(fd); return rc_none(); }
    if (listen(fd, 128) != 0) { close(fd); return rc_none(); }
    fcntl(fd, F_SETFD, FD_CLOEXEC);
    return rc_some_u32((uint32_t)fd);
}
lean_obj_res rc_socket_accept(uint32_t listenArg) {
    int fd = (int)listenArg;
    if (fd < 0) return rc_none();
    int c = accept(fd, NULL, NULL);
    if (c < 0) return rc_none(); /* EINTR is none in v1; caller retries */
    fcntl(c, F_SETFD, FD_CLOEXEC);
    int one = 1;
    setsockopt(c, SOL_SOCKET, SO_KEEPALIVE, &one, sizeof(one));
    setsockopt(c, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
#ifdef SO_NOSIGPIPE
    setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
    return rc_some_u32((uint32_t)c);
}
/* Option ByteArray: ONE recv, no loop; EINTR/EOF/error -> none. On a
 * non-socket fd (pipe/file) recv fails ENOTSOCK: fall back to one
 * read(2) so RealShim can use this on child stdout pipes and fd 0. */
lean_obj_res rc_socket_read(uint32_t fdArg, uint32_t maxArg) {
    int fd = (int)fdArg;
    uint32_t max = maxArg;
    if (fd < 0 || max == 0) return rc_none();
    uint8_t * buf = malloc(max);
    if (buf == NULL) return rc_none();
    ssize_t n;
    do {
        n = recv(fd, buf, max, 0);
        if (n < 0 && (errno == ENOTSOCK || errno == EINVAL || errno == ENOTCONN))
            n = read(fd, buf, max);
    } while (n < 0 && errno == EINTR);
    if (n <= 0) { free(buf); return rc_none(); }
    lean_obj_res r = rc_some(rc_bytes(buf, (size_t)n));
    free(buf);
    return r;
}
/* Full-write loop; EINTR retries, zero-progress or error -> false. */
static int rc_write_all(int fd, const uint8_t * data, size_t n, int use_send) {
    size_t off = 0;
    while (off < n) {
        ssize_t w = use_send ? send(fd, data + off, n - off, RC_SEND_FLAGS)
                             : write(fd, data + off, n - off);
        if (w < 0) {
            if (errno == EINTR) continue;
            return 0;
        }
        if (w == 0) return 0;
        off += (size_t)w;
    }
    return 1;
}
/* RealShim writes via socketWrite to BOTH control sockets and child
 * stdin pipes; send(2) on a pipe fails ENOTSOCK, so dispatch on the
 * fd kind: sockets take the send loop, everything else write(2). */
static int rc_is_socket(int fd) {
    int type = 0;
    socklen_t len = sizeof(type);
    return getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &len) == 0;
}
lean_obj_res rc_socket_write(uint32_t fdArg, lean_obj_arg dataArg) {
    int fd = (int)fdArg;
    if (fd < 0 || dataArg == NULL) return rc_bool(0);
    const uint8_t * data = lean_sarray_cptr(dataArg);
    size_t n = lean_sarray_size(dataArg);
    return rc_bool(rc_write_all(fd, data, n, rc_is_socket(fd)));
}
/* Option Bool poll: some true iff readable (POLLIN, or POLLHUP meaning
 * EOF pending a read), some false on timeout, none on error/invalid fd.
 * EINTR retries with the full timeout (v1; bounded by caller). */
lean_obj_res rc_poll_fd(uint32_t fdArg, uint32_t timeoutArg) {
    int fd = (int)fdArg;
    if (fd < 0) return rc_none();
    struct pollfd pfd;
    pfd.fd = fd;
    pfd.events = POLLIN;
    pfd.revents = 0;
    int timeout = timeoutArg > 2147483647u ? 2147483647 : (int)timeoutArg;
    int r;
    do {
        pfd.revents = 0;
        r = poll(&pfd, 1, timeout);
    } while (r < 0 && errno == EINTR);
    if (r < 0) return rc_none();
    if (r == 0) return rc_some_bool(0);
    if ((pfd.revents & (POLLIN | POLLHUP)) != 0) return rc_some_bool(1);
    return rc_none(); /* POLLERR/POLLNVAL/other: error, not readable */
}
/* Connect to host:port via getaddrinfo; first working address wins. */
lean_obj_res rc_socket_connect(lean_obj_arg hostArg, uint32_t portArg) {
    const char *host = rc_cstr(hostArg);
    if (hostArg == NULL || portArg > 65535u) return rc_none();
    char portStr[8];
    snprintf(portStr, sizeof(portStr), "%u", (unsigned)portArg);
    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    struct addrinfo *res = NULL;
    if (getaddrinfo(host, portStr, &hints, &res) != 0) return rc_none();
    int fd = -1;
    for (struct addrinfo *p = res; p != NULL; p = p->ai_next) {
        fd = socket(p->ai_family, p->ai_socktype, p->ai_protocol);
        if (fd < 0) continue;
        if (connect(fd, p->ai_addr, p->ai_addrlen) == 0) {
            int one = 1;
            fcntl(fd, F_SETFD, FD_CLOEXEC);
            setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &one, sizeof(one));
            setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
            break;
        }
        close(fd);
        fd = -1;
    }
    freeaddrinfo(res);
    return fd < 0 ? rc_none() : rc_some_u32((uint32_t)fd);
}
lean_obj_res rc_fd_close(uint32_t fdArg) {
    int fd = (int)fdArg;
    if (fd < 0) return rc_bool(0);
    rc_forget_fd(fd);
    return rc_bool(close(fd) == 0);
}
#endif /* !_WIN32 */
