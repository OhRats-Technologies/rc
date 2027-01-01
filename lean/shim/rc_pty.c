/* POSIX PTY spawn / master lookup / resize (split from rc_spawn.c to
 * keep every shim TU under the 300-line gate). Shares the process slot
 * table and pre-fork env helpers with rc_spawn.c; Windows ConPTY lives
 * in rc_win32_pty.c. PTY stderr goes to the master (slot stderr_fd = -1). */
#include "rc_internal.h"
#if !defined(_WIN32)
#include <fcntl.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <termios.h>
#include <unistd.h>
#if defined(__APPLE__)
#include <util.h>
#elif defined(__linux__)
#include <pty.h>
#endif

#if defined(__APPLE__) || defined(__linux__)
/* forkpty does setsid + controlling-tty setup (login_tty) and wires the
 * slave to stdin/stdout/stderr; winsize is set before exec. The master fd
 * is stored in the slot (pty_master) for os_pty_fd/resize; pipe fds stay
 * -1 so os_stdin_fd/os_stdout_fd/os_stderr_fd return none for PTY
 * children (callers read/write the master instead). */
static unsigned short rc_win_dim(uint32_t v) {
    return (unsigned short)(v > 65535u ? 65535u : v);
}
lean_obj_res rc_os_spawn_pty(lean_obj_arg argv, lean_obj_arg cwd, lean_obj_arg envAdd, uint32_t colsArg, uint32_t rowsArg) {
    if (argv == NULL || lean_array_size(argv) == 0) return rc_none();
    int slot = rc_slot_reserve();
    if (slot < 0) return rc_none();
    size_t argc = lean_array_size(argv);
    char ** cargv = malloc((argc + 1) * sizeof(char *));
    if (cargv == NULL) { rc_slot_release_reserved(slot); return rc_none(); }
    for (size_t i = 0; i < argc; i++)
        cargv[i] = (char *)lean_string_cstr(lean_array_uget_borrowed(argv, i));
    cargv[argc] = NULL;
    size_t nvalid = 0;
    int oom = 0;
    rc_env_edit * edits = rc_build_env(envAdd, &nvalid, &oom);
    if (oom) { rc_slot_release_reserved(slot); rc_free_env(edits, nvalid); free(cargv); return rc_none(); }
    struct winsize ws;
    memset(&ws, 0, sizeof(ws));
    ws.ws_col = rc_win_dim(colsArg);
    ws.ws_row = rc_win_dim(rowsArg);
    const char * cwd_s = rc_cstr(cwd);
    int master = -1;
    pid_t pid = forkpty(&master, NULL, NULL, &ws);
    if (pid < 0) { rc_slot_release_reserved(slot); rc_free_env(edits, nvalid); free(cargv); return rc_none(); }
    if (pid == 0) {
        signal(SIGPIPE, SIG_DFL);
        if (master > STDERR_FILENO) close(master);
        if (cwd_s[0] != '\0' && chdir(cwd_s) != 0) _exit(127);
        rc_apply_env(edits, nvalid);
        execvp(cargv[0], cargv);
        _exit(127);
    }
    if (master >= 0) fcntl(master, F_SETFD, FD_CLOEXEC);
    rc_slot_assign(slot, (int)pid, -1, -1, -1, master);
    rc_free_env(edits, nvalid);
    free(cargv);
    return rc_some_u32((uint32_t)pid);
}
lean_obj_res rc_os_pty_fd(uint32_t pidArg) {
    int fd = rc_slot_fd_get((int)(int32_t)pidArg, RC_SLOT_PTY);
    return fd < 0 ? rc_none() : rc_some_u32((uint32_t)fd);
}
lean_obj_res rc_pty_resize(uint32_t pidArg, uint32_t colsArg, uint32_t rowsArg) {
    int fd = rc_slot_fd_get((int)(int32_t)pidArg, RC_SLOT_PTY);
    if (fd < 0) return rc_bool(0);
    struct winsize ws;
    memset(&ws, 0, sizeof(ws));
    ws.ws_col = rc_win_dim(colsArg);
    ws.ws_row = rc_win_dim(rowsArg);
    return rc_bool(ioctl(fd, TIOCSWINSZ, &ws) == 0);
}
#else
/* Platforms without forkpty headers on this build: honest stubs. */
lean_obj_res rc_os_spawn_pty(lean_obj_arg a, lean_obj_arg b, lean_obj_arg c, uint32_t d, uint32_t e) { (void)a; (void)b; (void)c; (void)d; (void)e; return rc_none(); }
lean_obj_res rc_os_pty_fd(uint32_t a) { (void)a; return rc_none(); }
lean_obj_res rc_pty_resize(uint32_t a, uint32_t b, uint32_t c) { (void)a; (void)b; (void)c; return rc_bool(0); }
#endif /* __APPLE__ || __linux__ */
#endif /* !_WIN32 */
