/* rc_win32.c -- Windows process table, pipe spawn, kill-tree, wait.
 * Behind the same 15-symbol ABI as rc_spawn.c (POSIX). fds exposed to
 * Lean are synthetic (see rc_internal.h); exit codes are raw
 * GetExitCodeProcess values. Empty TU off Windows. */
#if defined(_WIN32)
#include "rc_internal.h"
#include <stdlib.h>
#include <string.h>
#include <tlhelp32.h>

#define RC_WIN_MAX_PROCS 16

static rc_win_slot rc_win_slots[RC_WIN_MAX_PROCS];

rc_win_slot *rc_win_slot_table(void) { return rc_win_slots; }

int rc_win_slot_find(DWORD pid) {
    if (pid == 0) return -1;
    for (int i = 0; i < RC_WIN_MAX_PROCS; i++)
        if (rc_win_slots[i].pid == pid) return i;
    return -1;
}
int rc_win_slot_alloc(void) {
    for (int i = 0; i < RC_WIN_MAX_PROCS; i++) {
        rc_win_slot *s = &rc_win_slots[i];
        if (s->pid == 0 && s->hIn == NULL && s->hOut == NULL &&
            s->hProcess == NULL && s->hCon == NULL)
            return i;
    }
    return -1;
}
static void rc_close_handle(HANDLE h) { if (h != NULL) CloseHandle(h); }
void rc_win_slot_release(int idx) {
    rc_win_slot *s = &rc_win_slots[idx];
    if (s->hCon != NULL) ClosePseudoConsole((HPCON)s->hCon);
    rc_close_handle(s->hIn);
    rc_close_handle(s->hOut);
    rc_close_handle(s->hProcess);
    memset(s, 0, sizeof(*s));
}
uint32_t rc_win_pipe_fd(int slot, int which) {
    return RC_WIN_PIPE_BASE + (uint32_t)slot * 2u + (uint32_t)which;
}
/* Synth pipe fds stay valid for IO/close until their handles are closed
 * via rc_win_forget_pipe_fd, even after process reap sets pid = 0. */
static int rc_win_pipe_locate(uint32_t fd, int *slot, int *which) {
    if (fd < RC_WIN_PIPE_BASE || fd >= RC_WIN_PIPE_BASE + RC_WIN_MAX_PROCS * 2u)
        return 0;
    *slot = (int)((fd - RC_WIN_PIPE_BASE) / 2u);
    *which = (int)((fd - RC_WIN_PIPE_BASE) % 2u);
    return rc_win_slots[*slot].pid != 0 ||
           rc_win_slots[*slot].hIn != NULL || rc_win_slots[*slot].hOut != NULL;
}
int rc_win_resolve_pipe_fd(uint32_t fd, HANDLE *out) {
    int slot, which;
    if (!rc_win_pipe_locate(fd, &slot, &which)) return 0;
    HANDLE h = which == 0 ? rc_win_slots[slot].hIn : rc_win_slots[slot].hOut;
    if (h == NULL) return 0;
    *out = h;
    return 1;
}
int rc_win_pty_handle(uint32_t fd, int want_write, HANDLE *out) {
    int slot, which;
    if (!rc_win_pipe_locate(fd, &slot, &which)) return 0;
    if (!rc_win_slots[slot].isPty) return 0;
    *out = want_write ? rc_win_slots[slot].hIn : rc_win_slots[slot].hOut;
    return 1;
}
int rc_win_forget_pipe_fd(uint32_t fd) {
    int slot, which;
    if (!rc_win_pipe_locate(fd, &slot, &which)) return 0;
    HANDLE *field = which == 0 ? &rc_win_slots[slot].hIn : &rc_win_slots[slot].hOut;
    if (*field == NULL) return 0;
    rc_close_handle(*field);
    *field = NULL;
    /* Closing the PTY master synth (stdout end, the rc_os_pty_fd value)
     * closes both directions, like POSIX close(master_fd). */
    if (which == 1 && rc_win_slots[slot].isPty && rc_win_slots[slot].hIn != NULL) {
        rc_close_handle(rc_win_slots[slot].hIn);
        rc_win_slots[slot].hIn = NULL;
    }
    return 1;
}

static void rc_win_close_pipes(HANDLE a, HANDLE b, HANDLE c, HANDLE d) {
    rc_close_handle(a);
    rc_close_handle(b);
    rc_close_handle(c);
    rc_close_handle(d);
}

/* Pipe spawn mirroring POSIX rc_os_spawn: child stdout+stderr -> one
 * pipe, stdin <- pipe, new process group (CREATE_NEW_PROCESS_GROUP is
 * the setsid analogue; kill_group walks the tree explicitly). Only the
 * two child std ends are inheritable; parent ends are made
 * non-inheritable so later children cannot leak them. */
lean_obj_res rc_os_spawn(lean_obj_arg argv, lean_obj_arg cwd, lean_obj_arg envAdd) {
    if (argv == NULL || lean_array_size(argv) == 0) return rc_none();
    int slot = rc_win_slot_alloc();
    if (slot < 0) return rc_none();
    wchar_t *cmdline = NULL;
    wchar_t *env = NULL;
    wchar_t *cwdw = NULL;
    const char *cwd_s = rc_cstr(cwd);
    HANDLE in_r = NULL, in_w = NULL, out_r = NULL, out_w = NULL;
    int ok = rc_win_build_cmdline(argv, &cmdline);
    if (ok) ok = rc_win_build_env(envAdd, &env);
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
    PROCESS_INFORMATION pi;
    memset(&pi, 0, sizeof(pi));
    if (ok) {
        SetHandleInformation(in_w, HANDLE_FLAG_INHERIT, 0);
        SetHandleInformation(out_r, HANDLE_FLAG_INHERIT, 0);
        STARTUPINFOW si;
        memset(&si, 0, sizeof(si));
        si.cb = sizeof(si);
        si.dwFlags = STARTF_USESTDHANDLES;
        si.hStdInput = in_r;
        si.hStdOutput = out_w;
        si.hStdError = out_w;
        ok = CreateProcessW(NULL, cmdline, NULL, NULL, TRUE, CREATE_NEW_PROCESS_GROUP,
                            env, cwdw, &si, &pi);
    }
    rc_win_close_pipes(in_r, NULL, NULL, out_w);
    free(cmdline);
    free(env);
    free(cwdw);
    if (!ok) {
        rc_win_close_pipes(in_w, out_r, NULL, NULL);
        if (pi.hProcess != NULL) rc_close_handle(pi.hProcess);
        if (pi.hThread != NULL) rc_close_handle(pi.hThread);
        return rc_none();
    }
    rc_close_handle(pi.hThread);
    rc_win_slot *s = &rc_win_slots[slot];
    s->pid = pi.dwProcessId;
    s->hProcess = pi.hProcess;
    s->hIn = in_w;
    s->hOut = out_r;
    s->hCon = NULL;
    s->isPty = 0;
    return rc_some_u32(pi.dwProcessId);
}

static lean_obj_res rc_win_slot_fd(uint32_t pidArg, int want_stdout) {
    int idx = rc_win_slot_find(pidArg);
    if (idx < 0) return rc_none();
    HANDLE h = want_stdout ? rc_win_slots[idx].hOut : rc_win_slots[idx].hIn;
    return h == NULL ? rc_none() : rc_some_u32(rc_win_pipe_fd(idx, want_stdout ? 1 : 0));
}
lean_obj_res rc_os_stdout_fd(uint32_t p) { return rc_win_slot_fd(p, 1); }
lean_obj_res rc_os_stdin_fd(uint32_t p) { return rc_win_slot_fd(p, 0); }
/* Windows merges stderr into hOut for non-PTY (si.hStdError = hStdOutput)
 * and into the ConPTY stream for PTY children. Returning none means
 * "stderr merged / not separately readable" to Lean (errFd = none). */
lean_obj_res rc_os_stderr_fd(uint32_t pidArg) { (void)pidArg; return rc_none(); }

/* Tree kill: snapshot the process list, collect every descendant of
 * the root (by parent-pid ancestry), terminate deepest-first, root
 * last. `sig` is ignored on Windows (no signal delivery exists);
 * terminated processes exit with code 1. True iff the root itself
 * was terminated (direct fallback if the snapshot missed it). */
typedef struct { DWORD pid; DWORD ppid; int depth; int targeted; } rc_win_proc;

static int rc_win_depth(const rc_win_proc *procs, size_t n, size_t i) {
    int depth = 0;
    size_t cur = i;
    for (int guard = 0; guard < 64; guard++) {
        DWORD parent = procs[cur].ppid;
        if (parent == 0 || parent == procs[cur].pid) break;
        size_t next = (size_t)-1;
        for (size_t j = 0; j < n; j++)
            if (procs[j].pid == parent) { next = j; break; }
        if (next == (size_t)-1) break;
        cur = next;
        depth++;
    }
    return depth;
}
static int rc_win_reaches(const rc_win_proc *procs, size_t n, size_t i, DWORD root) {
    size_t cur = i;
    for (int guard = 0; guard < 64; guard++) {
        if (procs[cur].pid == root) return 1;
        DWORD parent = procs[cur].ppid;
        if (parent == 0 || parent == procs[cur].pid) return 0;
        size_t next = (size_t)-1;
        for (size_t j = 0; j < n; j++)
            if (procs[j].pid == parent) { next = j; break; }
        if (next == (size_t)-1) return 0;
        cur = next;
    }
    return 0;
}
/* Targeted entries first, deepest (furthest from the root) first
 * within them, so children die before their parents. */
static int rc_win_proc_cmp(const void *a, const void *b) {
    const rc_win_proc *pa = a;
    const rc_win_proc *pb = b;
    if (pa->targeted != pb->targeted) return pa->targeted ? -1 : 1;
    if (pa->depth != pb->depth) return pa->depth > pb->depth ? -1 : 1;
    return 0;
}
static int rc_win_terminate_one(DWORD pid) {
    HANDLE h = OpenProcess(PROCESS_TERMINATE, FALSE, pid);
    if (h == NULL) return 0;
    int ok = TerminateProcess(h, 1) != 0;
    CloseHandle(h);
    return ok;
}
lean_obj_res rc_kill_group(uint32_t pidArg, uint32_t sigArg) {
    (void)sigArg; /* signals do not exist on Windows; see header note */
    DWORD root = pidArg;
    if (root == 0) return rc_bool(0);
    int root_done = 0;
    HANDLE snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    if (snap != INVALID_HANDLE_VALUE) {
        PROCESSENTRY32W pe;
        memset(&pe, 0, sizeof(pe));
        pe.dwSize = sizeof(pe);
        size_t cap = 0, n = 0;
        rc_win_proc *procs = NULL;
        int oom = 0;
        if (Process32FirstW(snap, &pe)) {
            do {
                if (n == cap) {
                    size_t ncap = cap == 0 ? 64 : cap * 2;
                    rc_win_proc *np = realloc(procs, ncap * sizeof(rc_win_proc));
                    if (np == NULL) { oom = 1; break; }
                    procs = np;
                    cap = ncap;
                }
                procs[n].pid = pe.th32ProcessID;
                procs[n].ppid = pe.th32ParentProcessID;
                procs[n].depth = 0;
                procs[n].targeted = 0;
                n++;
            } while (Process32NextW(snap, &pe));
        }
        CloseHandle(snap);
        if (!oom) {
            for (size_t i = 0; i < n; i++) {
                procs[i].depth = rc_win_depth(procs, n, i);
                procs[i].targeted = rc_win_reaches(procs, n, i, root);
            }
            qsort(procs, n, sizeof(rc_win_proc), rc_win_proc_cmp);
            for (size_t i = 0; i < n; i++) {
                if (!procs[i].targeted) continue;
                int done = rc_win_terminate_one(procs[i].pid);
                if (done && procs[i].pid == root) root_done = 1;
            }
        }
        free(procs);
    }
    if (!root_done) root_done = rc_win_terminate_one(root);
    return rc_bool(root_done);
}

/* Wait on the stored process handle (INFINITE or 0 = non-blocking); returns
 * the raw GetExitCodeProcess value (no signal encoding on Windows). On reap
 * closes ONLY hProcess (and the PTY's hCon) and marks pid=0; hIn/hOut stay
 * open so Lean can still drain output and close them via fdClose ->
 * rc_win_forget_pipe_fd (rc_win_pipe_locate resolves them by handle != NULL,
 * and rc_win_slot_alloc will not reuse the slot until both are NULL).
 * On timeout (try_wait, child running) or wait error: returns none, leaves
 * slot, process handle, and pipe handles completely untouched. */
static lean_obj_res rc_win_wait(uint32_t pidArg, DWORD timeoutMs) {
    if (pidArg == 0) return rc_none();
    int idx = rc_win_slot_find((DWORD)pidArg);
    if (idx < 0 || rc_win_slots[idx].hProcess == NULL) return rc_none();
    HANDLE hproc = rc_win_slots[idx].hProcess;
    if (WaitForSingleObject(hproc, timeoutMs) != WAIT_OBJECT_0) return rc_none();
    DWORD code = 0;
    if (!GetExitCodeProcess(hproc, &code)) return rc_none();
    rc_win_slot *s = &rc_win_slots[idx];
    if (s->hCon != NULL) { ClosePseudoConsole((HPCON)s->hCon); s->hCon = NULL; }
    rc_close_handle(s->hProcess);
    s->hProcess = NULL;
    s->pid = 0;
    return rc_some(lean_int32_to_int((uint32_t)(int32_t)code));
}
lean_obj_res rc_process_wait(uint32_t pidArg) { return rc_win_wait(pidArg, INFINITE); }
lean_obj_res rc_process_try_wait(uint32_t pidArg) { return rc_win_wait(pidArg, 0); }
#endif /* _WIN32 */
