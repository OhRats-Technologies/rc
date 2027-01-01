#include "rc_internal.h"
#include <string.h>
/* Windows implementations live in rc_win32.c / rc_win32_pty.c and POSIX
 * PTY spawn lives in rc_pty.c; this TU is POSIX non-PTY process/spawn. */
#if !defined(_WIN32)
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <pthread.h>
#include <unistd.h>
#include <time.h>
/* Process table: pid -> (parent stdin write fd, stdout read fd, stderr
 * read fd, PTY master fd; fds -1 unless open for that slot kind). Unused
 * slots have pid 0 and are matched only for real pids (>= 1).
 * Pipe/master fds are NEVER closed here on reap: Lean owns their lifetime
 * via fdClose -> rc_forget_fd. Because unreaped/unclosed fds stay open in
 * this process, their fd numbers cannot be reused by a later spawn. */
typedef struct {
    pid_t pid;
    int stdin_fd;
    int stdout_fd;
    int stderr_fd;
    int pty_master;
} rc_slot;
static rc_slot *rc_slots = NULL;
static int rc_max_procs = 0;
static pthread_mutex_t rc_slot_mu = PTHREAD_MUTEX_INITIALIZER;

/* Parse a non-negative decimal env value without libc atoi/strtol: glibc
 * 2.38+ headers redirect those to __isoc23_* symbols that the Lean
 * toolchain's older link sysroot cannot resolve (CI link failure). */
static int rc_env_nat(const char *e, int fallback) {
    if (e == NULL || *e == '\0') return fallback;
    int n = 0, digits = 0;
    for (const char *p = e; *p >= '0' && *p <= '9'; p++) {
        if (++digits > 7) return fallback; /* absurd values ignored */
        n = n * 10 + (*p - '0');
    }
    return (digits > 0 && n > 0) ? n : fallback;
}

/* Process table capacity is operator-configurable at the deployment edge
 * (RC_MAX_PROCS env, default 256): the previously hardcoded 64 made bursts
 * of concurrent MCP process_run calls hit spawn_failed. Sized once, lazily,
 * under the slot mutex; calloc failure leaves rc_max_procs == 0 so every
 * lookup misses and spawn fails closed instead of corrupting memory. */
static void rc_slots_init(void) {
    pthread_mutex_lock(&rc_slot_mu);
    if (rc_slots == NULL) {
        int n = rc_env_nat(getenv("RC_MAX_PROCS"), 256);
        rc_slot *t = calloc((size_t)n, sizeof(rc_slot));
        if (t != NULL) { rc_slots = t; rc_max_procs = n; }
    }
    pthread_mutex_unlock(&rc_slot_mu);
}

/* Reserve a free slot atomically (pid := -2) so concurrent spawns from
 * multiple uplink tasks cannot select the same slot across fork(). */
int rc_slot_reserve(void) {
    int idx = -1;
    rc_slots_init();
    pthread_mutex_lock(&rc_slot_mu);
    for (int i = 0; i < rc_max_procs; i++)
        if (rc_slots[i].pid == 0) { idx = i; rc_slots[i].pid = -2; break; }
    pthread_mutex_unlock(&rc_slot_mu);
    return idx;
}
void rc_slot_release_reserved(int idx) {
    rc_slots_init();
    if (idx < 0 || idx >= rc_max_procs) return;
    pthread_mutex_lock(&rc_slot_mu);
    if (rc_slots[idx].pid == -2) rc_slots[idx].pid = 0;
    pthread_mutex_unlock(&rc_slot_mu);
}

static int rc_slot_find_locked(pid_t pid) {
    if (pid <= 0) return -1;
    for (int i = 0; i < rc_max_procs; i++)
        if (rc_slots[i].pid == pid) return i;
    return -1;
}
int rc_slot_free_index(void) {
    int idx = -1;
    rc_slots_init();
    pthread_mutex_lock(&rc_slot_mu);
    for (int i = 0; i < rc_max_procs; i++)
        if (rc_slots[i].pid == 0) { idx = i; break; }
    pthread_mutex_unlock(&rc_slot_mu);
    return idx;
}
void rc_slot_assign(int idx, int pid, int inFd, int outFd, int errFd, int ptyFd) {
    rc_slots_init();
    if (idx < 0 || idx >= rc_max_procs) return;
    pthread_mutex_lock(&rc_slot_mu);
    rc_slots[idx].pid = (pid_t)pid;
    rc_slots[idx].stdin_fd = inFd;
    rc_slots[idx].stdout_fd = outFd;
    rc_slots[idx].stderr_fd = errFd;
    rc_slots[idx].pty_master = ptyFd;
    pthread_mutex_unlock(&rc_slot_mu);
}
int rc_slot_fd_get(int pid, int kind) {
    rc_slots_init();
    pthread_mutex_lock(&rc_slot_mu);
    int idx = rc_slot_find_locked((pid_t)pid);
    int fd = -1;
    if (idx >= 0) {
        switch (kind) {
            case RC_SLOT_STDIN: fd = rc_slots[idx].stdin_fd; break;
            case RC_SLOT_STDOUT: fd = rc_slots[idx].stdout_fd; break;
            case RC_SLOT_STDERR: fd = rc_slots[idx].stderr_fd; break;
            case RC_SLOT_PTY: fd = rc_slots[idx].pty_master; break;
            default: break;
        }
    }
    pthread_mutex_unlock(&rc_slot_mu);
    return fd;
}
static void rc_mark_reaped(pid_t pid) {
    rc_slots_init();
    pthread_mutex_lock(&rc_slot_mu);
    int idx = rc_slot_find_locked(pid);
    if (idx >= 0) rc_slots[idx].pid = 0; /* fds stay open for Lean */
    pthread_mutex_unlock(&rc_slot_mu);
}
void rc_forget_fd(int fd) {
    if (fd < 0) return;
    rc_slots_init();
    pthread_mutex_lock(&rc_slot_mu);
    for (int i = 0; i < rc_max_procs; i++) {
        if (rc_slots[i].stdin_fd == fd) rc_slots[i].stdin_fd = -1;
        if (rc_slots[i].stdout_fd == fd) rc_slots[i].stdout_fd = -1;
        if (rc_slots[i].stderr_fd == fd) rc_slots[i].stderr_fd = -1;
        if (rc_slots[i].pty_master == fd) rc_slots[i].pty_master = -1;
    }
    pthread_mutex_unlock(&rc_slot_mu);
}
static int rc_pipe(int fds[2]) {
    if (pipe(fds) != 0) return -1;
    for (int i = 0; i < 2; i++) {
        if (fcntl(fds[i], F_SETFD, FD_CLOEXEC) != 0) {
            close(fds[0]);
            close(fds[1]);
            return -1;
        }
    }
    return 0;
}
static void rc_close_if(int fd) { if (fd >= 0) close(fd); }
/* Pre-build env edits before fork; child only calls setenv/unsetenv.
 * "K=V" (split first '=') sets, bare "K" unsets, "=v" is skipped.
 * is_set edits own a malloc'd name freed by rc_free_env; bare names are
 * borrowed from the Lean strings. edits may be NULL with *oomOut set. */
rc_env_edit * rc_build_env(lean_obj_arg envAdd, size_t * nvalidOut, int * oomOut) {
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
void rc_free_env(rc_env_edit * edits, size_t n) {
    if (edits != NULL)
        for (size_t i = 0; i < n; i++)
            if (edits[i].is_set) free(edits[i].name);
    free(edits);
}
void rc_apply_env(rc_env_edit * edits, size_t nvalid) {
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
    int slot = rc_slot_reserve();
    if (slot < 0) oom = 1;
    int inpipe[2] = {-1, -1};
    int outpipe[2] = {-1, -1};
    int errpipe[2] = {-1, -1};
    if (!oom && rc_pipe(inpipe) != 0) oom = 1;
    if (!oom && rc_pipe(outpipe) != 0) oom = 1;
    if (!oom && rc_pipe(errpipe) != 0) oom = 1;
    if (!oom) {
        const char * cwd_s = rc_cstr(cwd);
        pid_t pid = fork();
        if (pid < 0) goto fail;
        if (pid == 0) {
            signal(SIGPIPE, SIG_DFL);
            if (setsid() < 0) _exit(127);
            if (dup2(inpipe[0], STDIN_FILENO) < 0) _exit(127);
            if (dup2(outpipe[1], STDOUT_FILENO) < 0) _exit(127);
            if (dup2(errpipe[1], STDERR_FILENO) < 0) _exit(127);
            int fds[6] = {inpipe[0], inpipe[1], outpipe[0], outpipe[1],
                          errpipe[0], errpipe[1]};
            for (int i = 0; i < 6; i++)
                if (fds[i] > STDERR_FILENO) close(fds[i]);
            if (cwd_s[0] != '\0' && chdir(cwd_s) != 0) _exit(127);
            rc_apply_env(edits, nvalid);
            execvp(cargv[0], cargv);
            _exit(127);
        }
        close(inpipe[0]);
        close(outpipe[1]);
        close(errpipe[1]);
        rc_slot_assign(slot, (int)pid, inpipe[1], outpipe[0], errpipe[0], -1);
        rc_free_env(edits, nvalid);
        free(cargv);
        return rc_some_u32((uint32_t)pid);
    }
fail:
    rc_slot_release_reserved(slot);
    rc_close_if(inpipe[0]);
    rc_close_if(inpipe[1]);
    rc_close_if(outpipe[0]);
    rc_close_if(outpipe[1]);
    rc_close_if(errpipe[0]);
    rc_close_if(errpipe[1]);
    rc_free_env(edits, nvalid);
    free(cargv);
    return rc_none();
}
static lean_obj_res rc_slot_fd_opt(uint32_t pidArg, int kind) {
    int fd = rc_slot_fd_get((int)(int32_t)pidArg, kind);
    return fd < 0 ? rc_none() : rc_some_u32((uint32_t)fd);
}
lean_obj_res rc_os_stdout_fd(uint32_t p) { return rc_slot_fd_opt(p, RC_SLOT_STDOUT); }
lean_obj_res rc_os_stdin_fd(uint32_t p) { return rc_slot_fd_opt(p, RC_SLOT_STDIN); }
lean_obj_res rc_os_stderr_fd(uint32_t p) { return rc_slot_fd_opt(p, RC_SLOT_STDERR); }
lean_obj_res rc_kill_group(uint32_t pidArg, uint32_t sigArg) {
    pid_t pid = (pid_t)pidArg;
    if (pid <= 0) return rc_bool(0);
    return rc_bool(kill(-pid, (int)(int32_t)sigArg) == 0);
}
static lean_obj_res rc_wait_status(int status) {
    return rc_some(lean_int32_to_int((uint32_t)(int32_t)(WIFEXITED(status) ? WEXITSTATUS(status) : -WTERMSIG(status))));
}
lean_obj_res rc_process_wait(uint32_t pidArg) {
    pid_t pid = (pid_t)pidArg;
    if (pid <= 0) return rc_none();
    int status = 0;
    pid_t r;
    do { r = waitpid(pid, &status, 0); } while (r < 0 && errno == EINTR);
    if (r != pid) return rc_none(); /* ECHILD etc: already reaped/unknown */
    rc_mark_reaped(pid);
    return rc_wait_status(status);
}
lean_obj_res rc_process_try_wait(uint32_t pidArg) {
    pid_t pid = (pid_t)pidArg;
    if (pid <= 0) return rc_none();
    int status = 0;
    pid_t r;
    do { r = waitpid(pid, &status, WNOHANG); } while (r < 0 && errno == EINTR);
    if (r == 0) return rc_none(); /* still running: slot + fds untouched */
    if (r != pid) return rc_none();
    rc_mark_reaped(pid);
    return rc_wait_status(status);
}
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
#endif /* !_WIN32 */
