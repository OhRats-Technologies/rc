#include "rc_internal.h"
#include <string.h>
/* Windows implementations live in rc_win32_dur.c; this TU is POSIX-only. */
#if !defined(_WIN32)
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#ifdef MSG_NOSIGNAL
# define RC_SEND_FLAGS MSG_NOSIGNAL
#else
# define RC_SEND_FLAGS 0
#endif
static int rc_fsync_path(const char * path, int is_dir) {
    int fd;
    if (is_dir) {
#ifdef O_DIRECTORY
        fd = open(path, O_RDONLY | O_DIRECTORY);
#else
        fd = open(path, O_RDONLY);
#endif
    } else {
        fd = open(path, O_RDWR);
        if (fd < 0) fd = open(path, O_RDONLY);
    }
    if (fd < 0) return 0;
    int ok = fsync(fd) == 0;
    close(fd);
    return ok;
}
lean_obj_res rc_fsync_file(lean_obj_arg p) { return rc_bool(rc_fsync_path(rc_cstr(p), 0)); }
lean_obj_res rc_fsync_dir(lean_obj_arg p) { return rc_bool(rc_fsync_path(rc_cstr(p), 1)); }
lean_obj_res rc_rename_atomic(lean_obj_arg oArg, lean_obj_arg nArg) {
    const char * o = rc_cstr(oArg);
    const char * n = rc_cstr(nArg);
    if (o[0] == '\0' || n[0] == '\0') return rc_bool(0);
    return rc_bool(rename(o, n) == 0);
}
/* Best-effort fsync of the parent directory of dst after a rename. */
static void rc_fsync_parent_dir(const char * dst) {
    const char * slash = strrchr(dst, '/');
    size_t plen = slash == NULL ? 1 : (slash == dst ? 1 : (size_t)(slash - dst));
    char * dir = malloc(plen + 1);
    if (dir == NULL) return;
    if (slash == NULL) dir[0] = '.';
    else memcpy(dir, dst, plen);
    dir[plen] = '\0';
    (void)rc_fsync_path(dir, 1);
    free(dir);
}
/* Atomic private write: exclusive temp dst+".tmp."+suffix (O_EXCL defeats
 * pre-planted symlinks/files), full write loop, explicit fchmod (never
 * relies on umask), fsync, close, atomic rename over dst (never unlinks
 * dst first), then best-effort parent directory fsync. */
lean_obj_res rc_write_atomic_mode(lean_obj_arg dstArg, lean_obj_arg dataArg,
                                  uint32_t modeArg, lean_obj_arg suffixArg) {
    const char * dst = rc_cstr(dstArg);
    const char * suffix = rc_cstr(suffixArg);
    if (dst[0] == '\0') return rc_bool(0);
    size_t dlen = strlen(dst), slen = strlen(suffix), mlen = 5; /* ".tmp." */
    if (dlen > (size_t)-1 - mlen - slen - 1) return rc_bool(0);
    char * tmp = malloc(dlen + mlen + slen + 1);
    if (tmp == NULL) return rc_bool(0);
    memcpy(tmp, dst, dlen);
    memcpy(tmp + dlen, ".tmp.", mlen);
    memcpy(tmp + dlen + mlen, suffix, slen + 1);

    int fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, (mode_t)modeArg);
    if (fd < 0) { free(tmp); return rc_bool(0); }
    const uint8_t * data = dataArg == NULL ? NULL : lean_sarray_cptr(dataArg);
    size_t n = dataArg == NULL ? 0 : lean_sarray_size(dataArg);
    size_t off = 0;
    while (off < n) {
        ssize_t w = write(fd, data + off, n - off);
        if (w < 0 && errno == EINTR) continue;
        if (w <= 0) goto fail;
        off += (size_t)w;
    }
    int rc;
    do { rc = fchmod(fd, (mode_t)modeArg); } while (rc != 0 && errno == EINTR);
    if (rc != 0) goto fail;
    do { rc = fsync(fd); } while (rc != 0 && errno == EINTR);
    if (rc != 0) goto fail;
    int cres = close(fd);
    fd = -1; /* close(2) outcome already committed; never retry close */
    if (cres != 0) goto fail;
    if (rename(tmp, dst) != 0) goto fail;
    free(tmp);
    rc_fsync_parent_dir(dst);
    return rc_bool(1);
fail:
    if (fd >= 0) close(fd);
    unlink(tmp);
    free(tmp);
    return rc_bool(0);
}
/* Per-process singleton lock: fd + path kept for process life by design.
 * Same path again -> true while held; different path while held -> false. */
static int rc_flock_fd = -1;
static char * rc_flock_path = NULL;
lean_obj_res rc_flock_nb(lean_obj_arg path) {
    const char * p = rc_cstr(path);
    if (rc_flock_fd >= 0) return rc_bool(strcmp(p, rc_flock_path) == 0);
    int fd = open(p, O_CREAT | O_RDWR | O_CLOEXEC, 0600);
    if (fd < 0) return rc_bool(0);
    while (flock(fd, LOCK_EX | LOCK_NB) != 0) {
        if (errno != EINTR) { close(fd); return rc_bool(0); }
    }
    char * copy = strdup(p);
    if (copy == NULL) { close(fd); return rc_bool(0); }
    rc_flock_fd = fd;
    rc_flock_path = copy;
    return rc_bool(1);
}
lean_obj_res rc_stat_snapshot(lean_obj_arg path) {
    struct stat st;
    uint32_t vals[7] = {0, 0, 0, 0, 0, 0, 0};
    if (lstat(rc_cstr(path), &st) != 0) {
        if (errno == ENOENT) return lean_io_result_mk_ok(rc_u32_array(vals, 0));
        vals[0] = 0xFFFFFFFFu; /* present-but-unreadable sentinel (not ENOENT) */
        return lean_io_result_mk_ok(rc_u32_array(vals, 1));
    }
    vals[0] = (uint32_t)st.st_mode;
    vals[1] = (uint32_t)st.st_uid;
    vals[2] = S_ISLNK(st.st_mode) ? 1 : 0;
    vals[3] = S_ISDIR(st.st_mode) ? 1 : 0;
    vals[4] = S_ISREG(st.st_mode) ? 1 : 0;
    vals[5] = (uint32_t)st.st_nlink;
    vals[6] = 0;
    return lean_io_result_mk_ok(rc_u32_array(vals, 7));
}
#endif /* !_WIN32 */
