#include "rc_internal.h"
#include <string.h>
#if defined(_WIN32)
lean_obj_res rc_os_spawn(lean_obj_arg a, lean_obj_arg b, lean_obj_arg c) { (void)a; (void)b; (void)c; return rc_none(); }
lean_obj_res rc_os_stdout_fd(uint32_t a) { (void)a; return rc_none(); }
lean_obj_res rc_os_stdin_fd(uint32_t a) { (void)a; return rc_none(); }
lean_obj_res rc_kill_group(uint32_t a, uint32_t b) { (void)a; (void)b; return rc_bool(0); }
lean_obj_res rc_process_wait(uint32_t a) { (void)a; return rc_none(); }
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
/* Process table: pid -> (parent stdin write fd, stdout read fd). */
#define RC_MAX_PROCS 16
typedef struct { pid_t pid; int stdin_fd; int stdout_fd; } rc_slot;
static rc_slot rc_slots[RC_MAX_PROCS];
static int rc_slot_find(pid_t pid) {
    for (int i = 0; i < RC_MAX_PROCS; i++)
        if (rc_slots[i].pid == pid) return i;
    return -1;
}
static void rc_slot_clear(int idx) {
    if (rc_slots[idx].stdin_fd >= 0) close(rc_slots[idx].stdin_fd);
    if (rc_slots[idx].stdout_fd >= 0) close(rc_slots[idx].stdout_fd);
    rc_slots[idx].pid = 0;
    rc_slots[idx].stdin_fd = -1;
    rc_slots[idx].stdout_fd = -1;
}
void rc_forget_fd(int fd) {
    for (int i = 0; i < RC_MAX_PROCS; i++) {
        if (rc_slots[i].stdin_fd == fd) rc_slots[i].stdin_fd = -1;
        if (rc_slots[i].stdout_fd == fd) rc_slots[i].stdout_fd = -1;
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
lean_obj_res rc_os_spawn(lean_obj_arg argv, lean_obj_arg cwd, lean_obj_arg envAdd) {
    if (argv == NULL || lean_array_size(argv) == 0) return rc_none();
    size_t argc = lean_array_size(argv);
    char ** cargv = malloc((argc + 1) * sizeof(char *));
    if (cargv == NULL) return rc_none();
    for (size_t i = 0; i < argc; i++)
        cargv[i] = (char *)lean_string_cstr(lean_array_uget_borrowed(argv, i));
    cargv[argc] = NULL;
    /* Pre-build env edits before fork; child only calls setenv/unsetenv.
     * "K=V" (split first '=') sets, bare "K" unsets, "=v" is skipped. */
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
            for (size_t i = 0; i < nvalid; i++) {
                if (edits[i].is_set) setenv(edits[i].name, edits[i].val, 1);
                else unsetenv(edits[i].name);
            }
            execvp(cargv[0], cargv);
            _exit(127);
        }
        close(inpipe[0]);
        close(outpipe[1]);
        rc_slots[slot].pid = pid;
        rc_slots[slot].stdin_fd = inpipe[1];
        rc_slots[slot].stdout_fd = outpipe[0];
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
/* lstat snapshot in Rc.PermissionPolicy.StatSnap order (bare Array
 * UInt32, empty on error -- NOT Option, per Rc.RealFFI.statSnapshot):
 * [mode, uid, isSymlink, isDir, isFile, nlink, isReparse=0]. */
#endif /* _WIN32 */
