#include "rc_internal.h"
#include <string.h>
#if defined(_WIN32)
lean_obj_res rc_fsync_file(lean_obj_arg a) { (void)a; return rc_bool(0); }
lean_obj_res rc_fsync_dir(lean_obj_arg a) { (void)a; return rc_bool(0); }
lean_obj_res rc_rename_atomic(lean_obj_arg a, lean_obj_arg b) { (void)a; (void)b; return rc_bool(0); }
lean_obj_res rc_flock_nb(lean_obj_arg a) { (void)a; return rc_bool(0); }
lean_obj_res rc_stat_snapshot(lean_obj_arg a) { (void)a; return lean_alloc_array(0, 0); }
#else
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
/* Per-process singleton lock: fd + path kept for process life by design.
 * Same path again -> true while held; different path while held -> false. */
static int rc_flock_fd = -1;
static char * rc_flock_path = NULL;
lean_obj_res rc_flock_nb(lean_obj_arg path) {
    const char * p = rc_cstr(path);
    if (rc_flock_fd >= 0) return rc_bool(strcmp(p, rc_flock_path) == 0);
    int fd = open(p, O_CREAT | O_RDWR, 0600);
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
    if (lstat(rc_cstr(path), &st) != 0) return lean_io_result_mk_ok(rc_u32_array(vals, 0));
    vals[0] = (uint32_t)st.st_mode;
    vals[1] = (uint32_t)st.st_uid;
    vals[2] = S_ISLNK(st.st_mode) ? 1 : 0;
    vals[3] = S_ISDIR(st.st_mode) ? 1 : 0;
    vals[4] = S_ISREG(st.st_mode) ? 1 : 0;
    vals[5] = (uint32_t)st.st_nlink;
    vals[6] = 0;
    return lean_io_result_mk_ok(rc_u32_array(vals, 7));
}
/* Sockets (IPv4 only in v1) + fd IO. */
#endif /* _WIN32 */
