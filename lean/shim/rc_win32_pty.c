/* rc_win32_pty.c -- Windows ConPTY spawn/resize behind the
 * rc_os_spawn_pty / rc_pty_resize ABI (POSIX twin in rc_spawn.c).
 * The child gets a pseudo-console whose input/output are anonymous
 * pipes; the parent keeps in_w/out_r in the slot table, so socket
 * read/write/close/poll and process_wait work unchanged (stdin and
 * stdout synthetics resolve to the pipe handles). Closing the slot
 * (wait) closes the pseudo-console. Empty TU off Windows. */
#if defined(_WIN32)
#include "rc_internal.h"
#include <stdlib.h>
#include <string.h>

static void rc_pty_close_handle(HANDLE h) { if (h != NULL) CloseHandle(h); }

static int rc_pty_make_attr_list(LPPROC_THREAD_ATTRIBUTE_LIST *out, HPCON hcon) {
    SIZE_T needed = 0;
    /* First call sizes the buffer (returns FALSE by design). */
    (void)InitializeProcThreadAttributeList(NULL, 1, 0, &needed);
    LPPROC_THREAD_ATTRIBUTE_LIST attrs = malloc(needed);
    if (attrs == NULL) return 0;
    if (!InitializeProcThreadAttributeList(attrs, 1, 0, &needed)) {
        free(attrs);
        return 0;
    }
    if (!UpdateProcThreadAttribute(attrs, 0, PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE,
                                   &hcon, sizeof(hcon), NULL, NULL)) {
        DeleteProcThreadAttributeList(attrs);
        free(attrs);
        return 0;
    }
    *out = attrs;
    return 1;
}

lean_obj_res rc_os_spawn_pty(lean_obj_arg argv, lean_obj_arg cwd, lean_obj_arg envAdd,
                             uint32_t cols, uint32_t rows) {
    if (argv == NULL || lean_array_size(argv) == 0) return rc_none();
    int slot = rc_win_slot_alloc();
    if (slot < 0) return rc_none();
    COORD size;
    size.X = (SHORT)(cols == 0 ? 80u : (cols > 32767u ? 32767u : cols));
    size.Y = (SHORT)(rows == 0 ? 24u : (rows > 32767u ? 32767u : rows));
    wchar_t *cmdline = NULL;
    wchar_t *env = NULL;
    wchar_t *cwdw = NULL;
    LPPROC_THREAD_ATTRIBUTE_LIST attrs = NULL;
    HPCON hcon = NULL;
    HANDLE in_r = NULL, in_w = NULL, out_r = NULL, out_w = NULL;
    PROCESS_INFORMATION pi;
    memset(&pi, 0, sizeof(pi));
    int ok = rc_win_build_cmdline(argv, &cmdline);
    if (ok) ok = rc_win_build_env(envAdd, &env);
    const char *cwd_s = rc_cstr(cwd);
    if (ok && cwd_s[0] != '\0') {
        cwdw = rc_win_wide(cwd_s);
        ok = cwdw != NULL;
    }
    SECURITY_ATTRIBUTES sa;
    if (ok) {
        memset(&sa, 0, sizeof(sa));
        sa.nLength = sizeof(sa);
        sa.bInheritHandle = TRUE;
        ok = CreatePipe(&in_r, &in_w, &sa, 0) && CreatePipe(&out_r, &out_w, &sa, 0);
    }
    if (ok) ok = CreatePseudoConsole(size, in_r, out_w, 0, &hcon) == S_OK;
    if (ok) ok = rc_pty_make_attr_list(&attrs, hcon);
    if (ok) {
        STARTUPINFOEXW siex;
        memset(&siex, 0, sizeof(siex));
        siex.StartupInfo.cb = sizeof(siex);
        siex.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
        siex.StartupInfo.hStdInput = in_r;
        siex.StartupInfo.hStdOutput = out_w;
        siex.StartupInfo.hStdError = out_w;
        siex.lpAttributeList = attrs;
        ok = CreateProcessW(NULL, cmdline, NULL, NULL, TRUE,
                            EXTENDED_STARTUPINFO_PRESENT | CREATE_NEW_PROCESS_GROUP,
                            env, cwdw, &siex.StartupInfo, &pi) != 0;
    }
    /* The pseudo-console owns the child ends now; the parent closes
     * its copies of in_r/out_w on both outcomes (MS sample pattern). */
    rc_pty_close_handle(in_r);
    rc_pty_close_handle(out_w);
    if (attrs != NULL) {
        DeleteProcThreadAttributeList(attrs);
        free(attrs);
    }
    free(cmdline);
    free(env);
    free(cwdw);
    if (!ok) {
        if (hcon != NULL) ClosePseudoConsole(hcon);
        rc_pty_close_handle(in_w);
        rc_pty_close_handle(out_r);
        if (pi.hProcess != NULL) rc_pty_close_handle(pi.hProcess);
        if (pi.hThread != NULL) rc_pty_close_handle(pi.hThread);
        return rc_none();
    }
    rc_pty_close_handle(pi.hThread);
    rc_win_slot *s = &rc_win_slot_table()[slot];
    s->pid = pi.dwProcessId;
    s->hProcess = pi.hProcess;
    s->hIn = in_w;
    s->hOut = out_r;
    s->hCon = (HANDLE)hcon;
    s->isPty = 1;
    return rc_some_u32(pi.dwProcessId);
}

/* POSIX returns the single master fd; Windows returns the pty slot's
 * stdout synth fd, and rc_win_pty_handle dispatch in rc_win32_net.c
 * routes reads to hOut and writes to hIn for any synth of this slot,
 * so the one returned fd works for both directions. */
lean_obj_res rc_os_pty_fd(uint32_t pidArg) {
    int idx = rc_win_slot_find(pidArg);
    if (idx < 0 || !rc_win_slot_table()[idx].isPty) return rc_none();
    return rc_some_u32(rc_win_pipe_fd(idx, 1));
}

lean_obj_res rc_pty_resize(uint32_t pidArg, uint32_t cols, uint32_t rows) {
    if (pidArg == 0 || cols == 0 || rows == 0 || cols > 32767u || rows > 32767u)
        return rc_bool(0);
    int idx = rc_win_slot_find(pidArg);
    if (idx < 0) return rc_bool(0);
    rc_win_slot *s = &rc_win_slot_table()[idx];
    if (!s->isPty || s->hCon == NULL) return rc_bool(0);
    COORD size;
    size.X = (SHORT)cols;
    size.Y = (SHORT)rows;
    return rc_bool(ResizePseudoConsole((HPCON)s->hCon, size) == S_OK);
}
#endif /* _WIN32 */
