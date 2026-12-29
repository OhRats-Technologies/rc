/* rc_win32_net.c -- Windows sockets + fd IO behind the rc_socket.c
 * ABI, plus rc_poll_fd (WSAPoll / PeekNamedPipe) and rc_sleep_ms
 * (Sleep). Sockets live in a small table; Lean sees synthetic fds
 * 2000+index (pipes are 1000+slot*2+which, see rc_win32.c). WSAStartup
 * runs once via INIT_ONCE. Empty TU off Windows. */
#if defined(_WIN32)
#include "rc_internal.h"
#include <stdlib.h>
#include <ws2tcpip.h>
#include <string.h>

#define RC_WIN_MAX_SOCKETS 32
#define RC_WIN_SOCKET_BASE 2000u

typedef struct { SOCKET sock; int used; } rc_win_sock;
static rc_win_sock rc_win_socks[RC_WIN_MAX_SOCKETS];

static BOOL rc_win_wsa_init(PINIT_ONCE once, PVOID param, PVOID *ctx) {
    (void)once;
    (void)param;
    (void)ctx;
    WSADATA wsa;
    return WSAStartup(MAKEWORD(2, 2), &wsa) == 0;
}
static int rc_win_wsa_ready(void) {
    static INIT_ONCE once = INIT_ONCE_STATIC_INIT;
    return InitOnceExecuteOnce(&once, rc_win_wsa_init, NULL, NULL) != 0;
}
static int rc_win_socket_alloc(SOCKET s, uint32_t *out_fd) {
    for (int i = 0; i < RC_WIN_MAX_SOCKETS; i++) {
        if (!rc_win_socks[i].used) {
            rc_win_socks[i].sock = s;
            rc_win_socks[i].used = 1;
            *out_fd = RC_WIN_SOCKET_BASE + (uint32_t)i;
            return 1;
        }
    }
    return 0;
}
static int rc_win_socket_resolve(uint32_t fd, SOCKET *out) {
    if (fd < RC_WIN_SOCKET_BASE || fd >= RC_WIN_SOCKET_BASE + RC_WIN_MAX_SOCKETS)
        return 0;
    rc_win_sock *e = &rc_win_socks[fd - RC_WIN_SOCKET_BASE];
    if (!e->used) return 0;
    *out = e->sock;
    return 1;
}
/* Either synth of a pty slot (the rc_os_pty_fd value is the stdout
 * one) resolves by direction, mirroring POSIX single-master-fd IO. */
static int rc_win_pipe_for_io(uint32_t fd, int want_write, HANDLE *out) {
    if (rc_win_pty_handle(fd, want_write, out)) return *out != NULL ? 1 : 0;
    return rc_win_resolve_pipe_fd(fd, out);
}

lean_obj_res rc_socket_listen(uint32_t portArg) {
    if (portArg > 65535u || !rc_win_wsa_ready()) return rc_none();
    SOCKET s = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (s == INVALID_SOCKET) return rc_none();
    int one = 1;
    setsockopt(s, SOL_SOCKET, SO_REUSEADDR, (const char *)&one, sizeof(one));
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_ANY);
    addr.sin_port = htons((uint16_t)portArg);
    uint32_t fd = 0;
    int ok = bind(s, (struct sockaddr *)&addr, sizeof(addr)) == 0 &&
             listen(s, 16) == 0 && rc_win_socket_alloc(s, &fd);
    if (!ok) {
        closesocket(s);
        return rc_none();
    }
    return rc_some_u32(fd);
}

lean_obj_res rc_socket_accept(uint32_t listenArg) {
    if (!rc_win_wsa_ready()) return rc_none();
    SOCKET ls;
    if (!rc_win_socket_resolve(listenArg, &ls)) return rc_none();
    SOCKET c = accept(ls, NULL, NULL);
    if (c == INVALID_SOCKET) return rc_none();
    uint32_t fd = 0;
    if (!rc_win_socket_alloc(c, &fd)) {
        closesocket(c);
        return rc_none();
    }
    return rc_some_u32(fd);
}

/* Connect to host:port via getaddrinfo; first working address wins,
 * registered in the synthetic-fd socket table (POSIX twin). */
lean_obj_res rc_socket_connect(lean_obj_arg hostArg, uint32_t portArg) {
    const char *host = rc_cstr(hostArg);
    if (hostArg == NULL || portArg > 65535u || !rc_win_wsa_ready()) return rc_none();
    char portStr[8];
    _snprintf_s(portStr, sizeof(portStr), _TRUNCATE, "%u", (unsigned)portArg);
    ADDRINFOA hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    ADDRINFOA *res = NULL;
    if (getaddrinfo(host, portStr, &hints, &res) != 0) return rc_none();
    SOCKET s = INVALID_SOCKET;
    uint32_t fd = 0;
    for (ADDRINFOA *p = res; p != NULL; p = p->ai_next) {
        s = socket(p->ai_family, p->ai_socktype, p->ai_protocol);
        if (s == INVALID_SOCKET) continue;
        if (connect(s, p->ai_addr, (int)p->ai_addrlen) == 0 &&
            rc_win_socket_alloc(s, &fd))
            break;
        closesocket(s);
        s = INVALID_SOCKET;
    }
    freeaddrinfo(res);
    return s == INVALID_SOCKET ? rc_none() : rc_some_u32(fd);
}

/* ONE recv for sockets (POSIX parity); ONE ReadFile for pipes. EOF,
 * zero bytes, or any error -> none. */
lean_obj_res rc_socket_read(uint32_t fdArg, uint32_t maxArg) {
    if (maxArg == 0) return rc_none();
    uint8_t *buf = malloc(maxArg);
    if (buf == NULL) return rc_none();
    DWORD nread = 0;
    int ok = 0;
    SOCKET s;
    HANDLE pipe;
    if (rc_win_socket_resolve(fdArg, &s)) {
        int want = maxArg > 0x7fffffffu ? 0x7fffffff : (int)maxArg;
        int n;
        do {
            n = recv(s, (char *)buf, want, 0);
        } while (n == SOCKET_ERROR && WSAGetLastError() == WSAEINTR);
        ok = n > 0;
        nread = ok ? (DWORD)n : 0;
    } else if (rc_win_pipe_for_io(fdArg, 0, &pipe)) {
        ok = ReadFile(pipe, buf, maxArg, &nread, NULL) != 0 && nread > 0;
    }
    if (!ok) {
        free(buf);
        return rc_none();
    }
    lean_obj_res r = rc_some(rc_bytes(buf, (size_t)nread));
    free(buf);
    return r;
}

static int rc_win_send_all(SOCKET s, const uint8_t *data, size_t n) {
    size_t off = 0;
    while (off < n) {
        size_t left = n - off;
        int chunk = left > 0x7fffffffu ? 0x7fffffff : (int)left;
        int sent = send(s, (const char *)data + off, chunk, 0);
        if (sent == SOCKET_ERROR) {
            if (WSAGetLastError() == WSAEINTR) continue;
            return 0;
        }
        if (sent == 0) return 0;
        off += (size_t)sent;
    }
    return 1;
}
static int rc_win_writefile_all(HANDLE h, const uint8_t *data, size_t n) {
    size_t off = 0;
    while (off < n) {
        size_t left = n - off;
        DWORD chunk = left > 0x100000u ? 0x100000u : (DWORD)left;
        DWORD written = 0;
        if (!WriteFile(h, data + off, chunk, &written, NULL)) return 0;
        if (written == 0) return 0;
        off += written;
    }
    return 1;
}
/* Dispatch mirrors POSIX: sockets take the send loop, pipe fds the
 * write loop (child stdin). Real fds never reach here on Windows. */
lean_obj_res rc_socket_write(uint32_t fdArg, lean_obj_arg dataArg) {
    if (dataArg == NULL) return rc_bool(0);
    const uint8_t *data = lean_sarray_cptr(dataArg);
    size_t n = lean_sarray_size(dataArg);
    SOCKET s;
    HANDLE pipe;
    if (rc_win_socket_resolve(fdArg, &s))
        return rc_bool(rc_win_wsa_ready() && rc_win_send_all(s, data, n));
    if (rc_win_pipe_for_io(fdArg, 1, &pipe))
        return rc_bool(rc_win_writefile_all(pipe, data, n));
    return rc_bool(0);
}

lean_obj_res rc_fd_close(uint32_t fdArg) {
    SOCKET s;
    if (rc_win_socket_resolve(fdArg, &s)) {
        rc_win_socks[fdArg - RC_WIN_SOCKET_BASE].used = 0;
        return rc_bool(closesocket(s) == 0);
    }
    return rc_bool(rc_win_forget_pipe_fd(fdArg));
}

/* Option Bool, matching the POSIX side: some true iff readable
 * (POLLIN, or POLLHUP meaning EOF pending a read), some false on
 * timeout, none on error/invalid fd. Timeout clamps to INT_MAX ms
 * like POSIX (no infinite special case). Sockets: WSAPoll(POLLIN).
 * Pipes have no waitable handle (anonymous pipes), so the read end
 * is PeekNamedPipe-polled on a 2 ms tick; a broken pipe is the EOF
 * (HUP) case -> some true. A stdin-write synth is none, mirroring
 * POLLERR on a POSIX write end. EINTR-equivalent (WSAEINTR) retries
 * with the full timeout, like POSIX. */
lean_obj_res rc_poll_fd(uint32_t fdArg, uint32_t timeoutArg) {
    int timeout = timeoutArg > 2147483647u ? 2147483647 : (int)timeoutArg;
    SOCKET s;
    if (rc_win_socket_resolve(fdArg, &s)) {
        if (!rc_win_wsa_ready()) return rc_none();
        WSAPOLLFD pfd;
        memset(&pfd, 0, sizeof(pfd));
        pfd.fd = s;
        pfd.events = POLLIN;
        int r;
        do {
            pfd.revents = 0;
            r = WSAPoll(&pfd, 1, timeout);
        } while (r == SOCKET_ERROR && WSAGetLastError() == WSAEINTR);
        if (r == SOCKET_ERROR) return rc_none();
        if (r == 0) return rc_some_bool(0);
        if ((pfd.revents & (POLLIN | POLLHUP)) != 0) return rc_some_bool(1);
        return rc_none(); /* POLLERR/POLLNVAL/other: error, not readable */
    }
    HANDLE pipe;
    if (rc_win_pty_handle(fdArg, 0, &pipe)) {
        if (pipe == NULL) return rc_none();
    } else if (!rc_win_resolve_pipe_fd(fdArg, &pipe)) {
        return rc_none();
    } else if ((fdArg - RC_WIN_PIPE_BASE) % 2u == 0u) {
        return rc_none(); /* stdin-write synth: POLLERR analogue */
    }
    ULONGLONG deadline = GetTickCount64() + (ULONGLONG)timeout;
    for (;;) {
        DWORD avail = 0;
        if (PeekNamedPipe(pipe, NULL, 0, NULL, &avail, NULL)) {
            if (avail > 0) return rc_some_bool(1);
        } else if (GetLastError() == ERROR_BROKEN_PIPE) {
            return rc_some_bool(1); /* EOF pending, the POLLHUP case */
        } else {
            return rc_none();
        }
        if (GetTickCount64() >= deadline) return rc_some_bool(0);
        Sleep(2);
    }
}

lean_obj_res rc_sleep_ms(uint32_t ms) {
    Sleep(ms);
    return rc_bool(1);
}
#endif /* _WIN32 */
