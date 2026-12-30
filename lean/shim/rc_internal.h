#pragma once
/* Shared helpers for the rc shim split (durability/spawn/socket).
   Split from the former single rc_shim.c at unification to keep
   every maintained file < 300 lines (repo rule). */
#include "rc_shim.h"
#include <string.h>

/* IO externs must return lean_io_result (see lean.h lean_io_result_mk_ok);
   bare boxed values crash the caller (fault address 0x3 = boxed true). */
static inline lean_obj_res rc_bool(int b) { return lean_io_result_mk_ok(lean_box(b ? 1 : 0)); }
static inline lean_obj_res rc_none(void) { return lean_io_result_mk_ok(lean_alloc_ctor(0, 0, 0)); }
static inline lean_obj_res rc_some(lean_obj_arg v) {
    lean_obj_res r = lean_alloc_ctor(1, 1, 0);
    lean_ctor_set(r, 0, v);
    return lean_io_result_mk_ok(r);
}
static inline lean_obj_res rc_some_u32(uint32_t v) { return rc_some(lean_box_uint32(v)); }
static inline lean_obj_res rc_some_bool(int b) { return rc_some(lean_box(b ? 1 : 0)); }
static inline uint32_t rc_u32(lean_obj_arg a) { return a == NULL ? 0 : (uint32_t)lean_unbox_uint32(a); }
static inline int rc_int(lean_obj_arg a) {
    uint32_t v = rc_u32(a);
    return v <= 0x7fffffffu ? (int)v : -1;
}
static inline int32_t rc_i32(lean_obj_arg a) {
    return a == NULL ? 0 : (int32_t)lean_int32_of_int(a);
}
static inline const char * rc_cstr(lean_obj_arg a) { return a == NULL ? "" : lean_string_cstr(a); }
static inline lean_obj_res rc_bytes(const uint8_t * data, size_t n) {
    lean_obj_res r = lean_alloc_sarray(1, n, n);
    if (n > 0) memcpy(lean_sarray_cptr(r), data, n);
    return r;
}
static inline lean_obj_res rc_u32_array(const uint32_t * vals, size_t n) {
    lean_obj_res r = lean_alloc_array(n, n);
    for (size_t i = 0; i < n; i++) lean_array_cptr(r)[i] = lean_box_uint32(vals[i]);
    return r;
}
/* Durability: file via RDWR (fallback RDONLY), dir via RDONLY. */

/* Spawn-table hook used by rc_fd_close (defined in rc_spawn.c). */
void rc_forget_fd(int fd);

/* Process/durability externs added after rc_shim.h froze (declared here
 * to keep rc_shim.h under the 300-line gate). Pipe/master fd lifetime
 * belongs to Lean fdClose; reaping never closes or clears pipe fds. */
lean_obj_res rc_os_stderr_fd(uint32_t pid);
lean_obj_res rc_process_try_wait(uint32_t pid);
lean_obj_res rc_write_atomic_mode(lean_obj_arg dstArg, lean_obj_arg dataArg,
                                  uint32_t modeArg, lean_obj_arg suffixArg);

#if !defined(_WIN32)
/* POSIX process-slot table lives in rc_spawn.c; rc_pty.c shares it and
 * the pre-fork env builders through these helpers. */
typedef struct { char * name; const char * val; int is_set; } rc_env_edit;
rc_env_edit * rc_build_env(lean_obj_arg envAdd, size_t * nvalidOut, int * oomOut);
void rc_free_env(rc_env_edit * edits, size_t n);
void rc_apply_env(rc_env_edit * edits, size_t nvalid);
#define RC_SLOT_STDIN 0
#define RC_SLOT_STDOUT 1
#define RC_SLOT_STDERR 2
#define RC_SLOT_PTY 3
int rc_slot_free_index(void); /* free slot index or -1 */
int rc_slot_reserve(void); /* atomic reserve (pid=-2) or -1 */
void rc_slot_release_reserved(int idx);
void rc_slot_assign(int idx, int pid, int inFd, int outFd, int errFd, int ptyFd);
int rc_slot_fd_get(int pid, int kind); /* raw fd or -1 */
#endif

#if defined(_WIN32)
/* Windows shared state for rc_win32*.c: the process slot table and the
 * UTF-8->wide / cmdline / environment builders. winsock2.h MUST precede
 * windows.h; WIN32_LEAN_AND_MEAN keeps windows.h from pulling winsock.h.
 * _WIN32_WINNT 0x0A00 (Win10) gates ConPTY + FileAttributeTagInfo. */
# ifndef WIN32_LEAN_AND_MEAN
#  define WIN32_LEAN_AND_MEAN 1
# endif
# ifndef _WIN32_WINNT
#  define _WIN32_WINNT 0x0A00
# endif
# include <winsock2.h>
# include <windows.h>

/* One spawned child. pid==0 marks a free slot. hCon is an HPCON stored
 * as HANDLE (cast at ConPTY call sites) so this header needs no ConPTY
 * typedefs; non-NULL only for rc_os_spawn_pty slots. */
typedef struct {
    DWORD pid;
    HANDLE hProcess;
    HANDLE hIn;   /* parent write end: stdin pipe / ConPTY input */
    HANDLE hOut;  /* parent read end: stdout pipe / ConPTY output */
    HANDLE hCon;
    int isPty;
} rc_win_slot;

/* Synthetic-fd namespace (fd is UInt32 in Lean, a HANDLE is 64-bit):
 * pipe fds are 1000 + slot*2 + (0=hIn, 1=hOut); socket fds (rc_win32_net.c)
 * are 2000 + socket-table index. rc_socket_read/write/close, rc_poll_fd
 * and rc_fd_close resolve synthetics through these helpers. */
#define RC_WIN_PIPE_BASE 1000u /* synthetic pipe fds: base + slot*2 + which */
rc_win_slot *rc_win_slot_table(void); /* rc_win32.c storage, for pty resize */
int rc_win_slot_find(DWORD pid);
int rc_win_slot_alloc(void); /* free index or -1; fields filled by caller */
void rc_win_slot_release(int idx); /* closes conpty/pipes/process, zeroes */
uint32_t rc_win_pipe_fd(int slot, int which);
int rc_win_resolve_pipe_fd(uint32_t fd, HANDLE *out); /* 1 = pipe synth fd */
/* PTY dispatch: either synth of a pty slot resolves by direction
 * (want_write -> hIn, else hOut), mirroring POSIX single-master-fd IO.
 * Returns 1 for pty slots (*out may be NULL if that end was closed). */
int rc_win_pty_handle(uint32_t fd, int want_write, HANDLE *out);
/* close+clear pipe end(s) by synth fd (works after reap too, while slot
 * hIn/hOut remain non-NULL); 1 if found. Reaped slots close hProcess (and
 * hCon) but leave hIn/hOut to this path so Lean can drain and close them. */
int rc_win_forget_pipe_fd(uint32_t fd);

/* rc_win32_build.c */
wchar_t *rc_win_wide(const char *utf8); /* malloc'd, caller frees; NULL on OOM/error */
int rc_win_build_cmdline(lean_obj_arg argv, wchar_t **out); /* quoted wide cmdline */
int rc_win_build_env(lean_obj_arg envAdd, wchar_t **out); /* double-null env block */
#endif /* _WIN32 */
