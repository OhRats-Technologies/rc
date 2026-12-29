#include "rc_internal.h"
#include <string.h>
/* Windows implementations live in rc_win32.c / rc_win32_pty.c; this TU
 * is POSIX-only. */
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
#include <sys/ioctl.h>
#include <termios.h>
#include <time.h>
#if defined(__APPLE__)
#include <util.h>
#elif defined(__linux__)
#include <pty.h>
#endif
#include <arpa/inet.h>
#include <netinet/in.h>
#ifdef MSG_NOSIGNAL
# define RC_SEND_FLAGS MSG_NOSIGNAL
#else
# define RC_SEND_FLAGS 0
#endif
/* Process table: pid -> (parent stdin write fd, stdout read fd,
 * PTY master fd; -1 unless PTY-spawned). Unused slots have pid 0 and
 * are matched by rc_slot_find only for real pids (>= 1). */
#define RC_MAX_PROCS 16
typedef struct { pid_t pid; int stdin_fd; int stdout_fd; int pty_master; } rc_slot;
static rc_slot rc_slots[RC_MAX_PROCS];
static int rc_slot_find(pid_t pid) {
    for (int i = 0; i < RC_MAX_PROCS; i++)
        if (rc_slots[i].pid == pid) return i;
    return -1;
}
static void rc_slot_clear(int idx) {
    if (rc_slots[idx].stdin_fd >= 0) close(rc_slots[idx].stdin_fd);
    if (rc_slots[idx].stdout_fd >= 0) close(rc_slots[idx].stdout_fd);
    if (rc_slots[idx].pty_master >= 0) close(rc_slots[idx].pty_master);
    rc_slots[idx].pid = 0;
    rc_slots[idx].stdin_fd = -1;
    rc_slots[idx].stdout_fd = -1;
    rc_slots[idx].pty_master = -1;
}
void rc_forget_fd(int fd) {
    for (int i = 0; i < RC_MAX_PROCS; i++) {
        if (rc_slots[i].stdin_fd == fd) rc_slots[i].stdin_fd = -1;
        if (rc_slots[i].stdout_fd == fd) rc_slots[i].stdout_fd = -1;
        if (rc_slots[i].pty_master == fd) rc_slots[i].pty_master = -1;
    }
}
static int rc_pipe(int fds[2]) {
#if defined(__linux__)
    return pipe2(fds, O_CLOEXEC);
#else
    /* macOS has no pipe2: pipe + FD_CLOEXEC is the equivalent. */
    if (pipe(fds) != 0) return -1;
    for (int i = 0; i < 2; i++) {
        if (fcntl(fds[i], F_SETFD, FD_CLOEXEC) != 0) {
            close(fds[0]);
            close(fds[1]);
            return -1;
        }
    }
    return 0;
#endif
}
static void rc_close_if(int fd) { if (fd >= 0) close(fd); }
/* One env edit: is_set -> setenv(name, val) with owned name copy to free;
 * otherwise unsetenv(name) with name borrowed from the Lean string. */
typedef struct { char * name; const char * val; int is_set; } rc_env_edit;
static void rc_free_env(rc_env_edit * edits, size_t n) {
    if (edits != NULL)
        for (size_t i = 0; i < n; i++)
            if (edits[i].is_set) free(edits[i].name);
    free(edits);
}
/* Pre-build env edits before fork; child only calls setenv/unsetenv.
 * "K=V" (split first '=') sets, bare "K" unsets, "=v" is skipped.
 * edits may be NULL with *oomOut set when calloc fails. */
static rc_env_edit * rc_build_env(lean_obj_arg envAdd, size_t * nvalidOut, int * oomOut) {
    size_t nenv = envAdd == NULL ? 0 : lean_array_size(envAdd);
    rc_env_edit * edits = calloc(nenv + 1, sizeof(rc_env_edit));
    size_t nvalid = 0;
    int oom = edits == NULL;
    for (size_t i = 0; i < nenv && !oom; i++) {
        const char * s = lean_string_cstr(lean_array_uget_borrowed(envAdd, i));
        const char * eq = strchr(s, '=');
        if (eq == s) continue;
        if (eq != NULL) {
            size_t klen = (size_t)(eq - s);
            edits[nvalid].name = malloc(klen + 1);
            if (edits[nvalid].name == NULL) { oom = 1; break; }
            memcpy(edits[nvalid].name, s, klen);
            edits[nvalid].name[klen] = '\0';
            edits[nvalid].val = eq + 1;
            edits[nvalid].is_set = 1;
        } else {
            edits[nvalid].name = (char *)s;
        }
        nvalid++;
    }
    *nvalidOut = nvalid;
    *oomOut = oom;
    return edits;
}
static void rc_apply_env(rc_env_edit * edits, size_t nvalid) {
    for (size_t i = 0; i < nvalid; i++) {
        if (edits[i].is_set) setenv(edits[i].name, edits[i].val, 1);
        else unsetenv(edits[i].name);
    }
}
lean_obj_res rc_os_spawn(lean_obj_arg argv, lean_obj_arg cwd, lean_obj_arg envAdd) {
    if (argv == NULL || lean_array_size(argv) == 0) return rc_none();
    size_t argc = lean_array_size(argv);
    char ** cargv = malloc((argc + 1) * sizeof(char *));
    if (cargv == NULL) return rc_none();
    for (size_t i = 0; i < argc; i++)
        cargv[i] = (char *)lean_string_cstr(lean_array_uget_borrowed(argv, i));
    cargv[argc] = NULL;
    size_t nvalid = 0;
    int oom = 0;
    rc_env_edit * edits = rc_build_env(envAdd, &nvalid, &oom);
    int slot = -1;
    for (int i = 0; i < RC_MAX_PROCS && !oom; i++)
        if (rc_slots[i].pid == 0) { slot = i; break; }
    int inpipe[2] = {-1, -1};
    int outpipe[2] = {-1, -1};
    if (!oom && (slot < 0 || rc_pipe(inpipe) != 0)) oom = 1;
    if (!oom && rc_pipe(outpipe) != 0) oom = 1;
    if (!oom) {
        const char * cwd_s = rc_cstr(cwd);
        pid_t pid = fork();
        if (pid < 0) goto fail;
        if (pid == 0) {
            signal(SIGPIPE, SIG_DFL);
            if (setsid() < 0) _exit(127);
            if (dup2(inpipe[0], STDIN_FILENO) < 0) _exit(127);
            if (dup2(outpipe[1], STDOUT_FILENO) < 0) _exit(127);
            if (dup2(outpipe[1], STDERR_FILENO) < 0) _exit(127);
            int fds[4] = {inpipe[0], inpipe[1], outpipe[0], outpipe[1]};
            for (int i = 0; i < 4; i++)
                if (fds[i] > STDERR_FILENO) close(fds[i]);
            if (cwd_s[0] != '\0' && chdir(cwd_s) != 0) _exit(127);
            rc_apply_env(edits, nvalid);
            execvp(cargv[0], cargv);
            _exit(127);
        }
        close(inpipe[0]);
        close(outpipe[1]);
        rc_slots[slot].pid = pid;
        rc_slots[slot].stdin_fd = inpipe[1];
        rc_slots[slot].stdout_fd = outpipe[0];
        rc_slots[slot].pty_master = -1;
        rc_free_env(edits, nvalid);
        free(cargv);
        return rc_some_u32((uint32_t)pid);
    }
fail:
    rc_close_if(inpipe[0]);
    rc_close_if(inpipe[1]);
    rc_close_if(outpipe[0]);
    rc_close_if(outpipe[1]);
    rc_free_env(edits, nvalid);
    free(cargv);
    return rc_none();
}
static lean_obj_res rc_slot_fd(uint32_t pidArg, int want_stdout) {
    int idx = rc_slot_find((pid_t)pidArg);
    if (idx < 0) return rc_none();
    int fd = want_stdout ? rc_slots[idx].stdout_fd : rc_slots[idx].stdin_fd;
    return fd < 0 ? rc_none() : rc_some_u32((uint32_t)fd);
}
lean_obj_res rc_os_stdout_fd(uint32_t p) { return rc_slot_fd(p, 1); }
lean_obj_res rc_os_stdin_fd(uint32_t p) { return rc_slot_fd(p, 0); }
lean_obj_res rc_kill_group(uint32_t pidArg, uint32_t sigArg) {
    pid_t pid = (pid_t)pidArg;
    if (pid <= 0) return rc_bool(0);
    return rc_bool(kill(-pid, (int)(int32_t)sigArg) == 0);
}
lean_obj_res rc_process_wait(uint32_t pidArg) {
    pid_t pid = (pid_t)pidArg;
    if (pid <= 0) return rc_none();
    int status = 0;
    pid_t r;
    do { r = waitpid(pid, &status, 0); } while (r < 0 && errno == EINTR);
    int idx = rc_slot_find(pid);
    if (idx >= 0) rc_slot_clear(idx);
    if (r < 0) return rc_none(); /* ECHILD etc: already reaped/unknown */
    if (WIFEXITED(status))
        return rc_some(lean_int32_to_int((uint32_t)(int32_t)WEXITSTATUS(status)));
    if (WIFSIGNALED(status))
        return rc_some(lean_int32_to_int((uint32_t)(int32_t)(-WTERMSIG(status))));
    return rc_none();
}
#if defined(__APPLE__) || defined(__linux__)
/* PTY spawn via forkpty (macOS <util.h>, Linux <pty.h>): forkpty does
 * setsid + controlling-tty setup (login_tty) and wires the slave to
 * stdin/stdout/stderr; winsize is set before exec. The master fd is
 * stored in the spawn table (pty_master) for os_pty_fd/resize; the
 * pipe fds stay -1 so os_stdin_fd/os_stdout_fd honestly return none
 * for PTY children (callers read/write the master instead). Other
 * platforms: stubs below (no forkpty header on this build). */
static unsigned short rc_win_dim(uint32_t v) {
    return (unsigned short)(v > 65535u ? 65535u : v);
}
lean_obj_res rc_os_spawn_pty(lean_obj_arg argv, lean_obj_arg cwd, lean_obj_arg envAdd, uint32_t colsArg, uint32_t rowsArg) {
    if (argv == NULL || lean_array_size(argv) == 0) return rc_none();
    size_t argc = lean_array_size(argv);
    char ** cargv = malloc((argc + 1) * sizeof(char *));
    if (cargv == NULL) return rc_none();
    for (size_t i = 0; i < argc; i++)
        cargv[i] = (char *)lean_string_cstr(lean_array_uget_borrowed(argv, i));
    cargv[argc] = NULL;
    size_t nvalid = 0;
    int oom = 0;
    rc_env_edit * edits = rc_build_env(envAdd, &nvalid, &oom);
    int slot = -1;
    for (int i = 0; i < RC_MAX_PROCS && !oom; i++)
        if (rc_slots[i].pid == 0) { slot = i; break; }
    if (oom || slot < 0) { rc_free_env(edits, nvalid); free(cargv); return rc_none(); }
    struct winsize ws;
    memset(&ws, 0, sizeof(ws));
    ws.ws_col = rc_win_dim(colsArg);
    ws.ws_row = rc_win_dim(rowsArg);
    const char * cwd_s = rc_cstr(cwd);
    int master = -1;
    pid_t pid = forkpty(&master, NULL, NULL, &ws);
    if (pid < 0) { rc_free_env(edits, nvalid); free(cargv); return rc_none(); }
    if (pid == 0) {
        signal(SIGPIPE, SIG_DFL);
        if (master > STDERR_FILENO) close(master);
        if (cwd_s[0] != '\0' && chdir(cwd_s) != 0) _exit(127);
        rc_apply_env(edits, nvalid);
        execvp(cargv[0], cargv);
        _exit(127);
    }
    if (master >= 0) fcntl(master, F_SETFD, FD_CLOEXEC);
    rc_slots[slot].pid = pid;
    rc_slots[slot].stdin_fd = -1;
    rc_slots[slot].stdout_fd = -1;
    rc_slots[slot].pty_master = master;
    rc_free_env(edits, nvalid);
    free(cargv);
    return rc_some_u32((uint32_t)pid);
}
lean_obj_res rc_os_pty_fd(uint32_t pidArg) {
    int idx = rc_slot_find((pid_t)pidArg);
    if (idx < 0 || rc_slots[idx].pty_master < 0) return rc_none();
    return rc_some_u32((uint32_t)rc_slots[idx].pty_master);
}
lean_obj_res rc_pty_resize(uint32_t pidArg, uint32_t colsArg, uint32_t rowsArg) {
    int idx = rc_slot_find((pid_t)pidArg);
    if (idx < 0 || rc_slots[idx].pty_master < 0) return rc_bool(0);
    struct winsize ws;
    memset(&ws, 0, sizeof(ws));
    ws.ws_col = rc_win_dim(colsArg);
    ws.ws_row = rc_win_dim(rowsArg);
    return rc_bool(ioctl(rc_slots[idx].pty_master, TIOCSWINSZ, &ws) == 0);
}
#else
lean_obj_res rc_os_spawn_pty(lean_obj_arg a, lean_obj_arg b, lean_obj_arg c, uint32_t d, uint32_t e) { (void)a; (void)b; (void)c; (void)d; (void)e; return rc_none(); }
lean_obj_res rc_os_pty_fd(uint32_t a) { (void)a; return rc_none(); }
lean_obj_res rc_pty_resize(uint32_t a, uint32_t b, uint32_t c) { (void)a; (void)b; (void)c; return rc_bool(0); }
#endif /* __APPLE__ || __linux__ */
/* Sleep: nanosleep resumed on EINTR with the remaining interval. */
lean_obj_res rc_sleep_ms(uint32_t msArg) {
    if (msArg == 0) return rc_bool(1);
    struct timespec req;
    req.tv_sec = (time_t)(msArg / 1000u);
    req.tv_nsec = (long)(msArg % 1000u) * 1000000L;
    while (nanosleep(&req, &req) != 0) {
        if (errno != EINTR) return rc_bool(0);
    }
    return rc_bool(1);
}
/* lstat snapshot in Rc.PermissionPolicy.StatSnap order (bare Array
 * UInt32, empty on error -- NOT Option, per Rc.RealFFI.statSnapshot):
 * [mode, uid, isSymlink, isDir, isFile, nlink, isReparse=0]. */
#endif /* !_WIN32 */
