/* rc_shim.h -- C ABI for the Lean @[extern] native shim (POSIX v1).
 *
 * Boundary philosophy (lean/Rc/FFI.lean): OS effects are assumed, never
 * proved in Lean; this file is the native side for spawn/pipes, durability,
 * locking, stat, and sockets. Crypto/clock/RNG/base64 externs (Rc.FFI) are
 * declared at the bottom, implemented in rc_crypto*.c and rc_b64.c.
 *
 * Shim contract (lean/Rc/Runtime.lean): an op acks (true/some) only after
 * its durability/delivery obligation is met; false/none = not done.
 *   fsync_file/dir, rename_atomic, flock_nb -> persist primitives
 *   os_spawn -> option pid only once the child exists in its own session
 *   kill_group/process_wait -> group has been signalled / child reaped
 *
 * Calling convention: every function takes lean_obj_arg (borrowed; this
 * shim NEVER decrefs arguments) and returns lean_obj_res (fresh ref).
 * The Lean side wraps each in IO (Rc.RealFFI); Lean's extern lowering
 * passes a trailing world token which these signatures simply ignore,
 * and takes the C return value directly (no ok/error ctor wrapping).
 *   String       -> lean_string_cstr(arg)
 *   Array String -> lean_array_size + lean_array_uget_borrowed + cstr
 *   ByteArray    -> lean_sarray_cptr / lean_sarray_size
 *                    (lean_byte_array_size returns a boxed Nat, not size_t)
 *   Bool         -> lean_box(0|1)
 *   UInt32       -> lean_box_uint32 / lean_unbox_uint32
 *                    (pid/fd/port/sig/max are UInt32; on 64-bit a small
 *                     Nat boxes identically, so a Nat-typed sibling
 *                     declaration unboxes the same way)
 *   Int32        -> lean_int32_to_int((uint32_t)(int32_t)v);
 *                   input via (int32_t)lean_int32_of_int(arg)
 *   Option T     -> none = lean_alloc_ctor(0,0,0);
 *                   some = lean_alloc_ctor(1,1,0) + lean_ctor_set(r,0,v)
 *   Array UInt32 -> lean_alloc_array(n,n) + lean_array_cptr fill
 *   ByteArray    -> lean_alloc_sarray(1,n,n) + memcpy(lean_sarray_cptr)
 *
 * Exact signatures, matching the landed Rc.RealFFI @[extern] table
 * (extern strings must not be renamed; RealShim notes 3 adaptations):
 *   rc_fsync_file(path:String) : Bool          -- open RDWR, else RDONLY; fsync
 *   rc_fsync_dir(path:String) : Bool           -- open RDONLY; fsync
 *   rc_rename_atomic(old,new:String) : Bool    -- rename(2)
 *   rc_flock_nb(path:String) : Bool            -- singleton lock, see .c
 *   rc_os_spawn(argv:Array String, cwd:String, envAdd:Array String)
 *       : Option UInt32  -- pid (== pgid, child called setsid); none = no
 *                          child started. The child's stdout AND stderr
 *                          both go to the one pipe (per Rc.RealFFI).
 *                          Post-fork chdir/exec failure is not reported
 *                          (child _exit(127)); v1 limitation.
 *                          envAdd "K=V" sets, bare "K" unsets, "=v" skipped.
 *                          Empty cwd skips chdir. Empty argv -> none.
 *   rc_os_stdout_fd(pid:UInt32) : Option UInt32 -- table lookup, none=unknown
 *   rc_os_stdin_fd(pid:UInt32) : Option UInt32  -- table lookup, none=unknown
 *   rc_kill_group(pid:UInt32, sig:Int32) : Bool -- kill(-pid,sig); pid 0 -> false
 *   rc_process_wait(pid:UInt32) : Option Int32  -- blocking waitpid: exit code,
 *                          or -signal; none on ECHILD/other error. Reaps and
 *                          closes the table pipes; a second wait -> none.
 *   rc_stat_snapshot(path:String) : Array UInt32
 *                          -- lstat; [mode, uid, isSymlink, isDir, isFile,
 *                             nlink(u32 trunc), isReparse] (bools 0/1,
 *                             isReparse always 0 on POSIX); #[] on error.
 *                             Exactly Rc.PermissionPolicy.StatSnap order,
 *                             per Rc.RealFFI.decodeStatSnap.
 *   rc_socket_listen(port:UInt32) : Option UInt32 -- AF_INET, INADDR_ANY,
 *                          SO_REUSEADDR, backlog 16; some fd / none on error
 *   rc_socket_accept(fd:UInt32) : Option UInt32   -- one accept()
 *   rc_socket_read(fd,max:UInt32) : Option ByteArray -- ONE recv(); none on
 *                          EOF/error (retry EINTR). ENOTSOCK falls back to
 *                          one read(2): RealShim also reads pipe fds here.
 *   rc_socket_write(fd:UInt32, data:ByteArray) : Bool -- full send loop on
 *                          sockets (MSG_NOSIGNAL where available), full
 *                          write(2) loop on non-sockets (stdin pipes).
 *   rc_fd_close(fd:UInt32) : Bool        -- close(); also drops table entry
 *   rc_os_spawn_pty(argv:Array String, cwd:String, envAdd:Array String,
 *       cols,rows:UInt32) : Option UInt32 -- forkpty; winsize set before
 *                          exec; master fd stored in the spawn table
 *   rc_os_pty_fd(pid:UInt32) : Option UInt32 -- table PTY master fd
 *   rc_pty_resize(pid,cols,rows:UInt32) : Bool -- TIOCSWINSZ on master
 *   rc_sleep_ms(ms:UInt32) : Bool       -- nanosleep, EINTR-resumed
 *   rc_poll_fd(fd,timeoutMs:UInt32) : Option Bool -- poll(2) POLLIN:
 *                          some true=readable, some false=timeout,
 *                          none=error/invalid fd
 *
 * Platform notes for the pty/poll/sleep rows above (canonical
 * signatures; Lean externs in Rc.RealFFI match):
 *   rc_poll_fd Windows: sockets via WSAPoll; pipe read ends via
 *                          PeekNamedPipe (broken pipe = EOF some true);
 *                          a stdin-write synth -> none (POLLERR).
 *   rc_sleep_ms: true iff the interval elapsed (POSIX nanosleep /
 *                          Windows Sleep).
 *   rc_os_spawn_pty Windows: ConPTY; cols/rows 0 may default to 80x24
 *                          there. POSIX forkpty applies the winsize
 *                          verbatim (clamped to 65535 per dimension).
 *   rc_pty_resize: TIOCSWINSZ / ResizePseudoConsole; pid must be a
 *                          live pty child.
 *   rc_os_pty_fd Windows: the pty slot's stdout synth fd; read/write
 *                          on any synth of that slot dispatch by
 *                          direction (read->output pipe, write->input
 *                          pipe), and closing it closes both ends.
 *
 * Windows: real implementations in rc_win32*.c behind this same ABI.
 * HANDLE values are 64-bit but Lean fds are UInt32, so Windows NEVER
 * truncates a handle into an fd: os_stdout_fd/os_stdin_fd return
 * synthetic fds 1000 + slot*2 + (0=stdin, 1=stdout), socket_listen/
 * socket_accept return 2000 + socket-table index, and read/write/
 * close/poll resolve synthetics through the rc_win32*.c tables.
 * POSIX passes real fds through unchanged. Windows signal semantics:
 * kill_group ignores `sig` (TerminateProcess tree, exit code 1) and
 * process_wait returns the raw GetExitCodeProcess code as-is (Windows
 * has no signal-death exit concept; no -signum encoding).
 */
#ifndef RC_SHIM_H
#define RC_SHIM_H

#include <stddef.h>
#include <stdint.h>

#if defined(__has_include) && __has_include(<lean/lean.h>)
# include <lean/lean.h>
# define RC_SHIM_HAS_LEAN_H 1
#else
/* Minimal fallback ABI, copied from lean.h (v4.36.0) so this file can be
 * compile-checked with a bare `cc -c` (no -I). 64-bit only. Prefer the
 * real header (Makefile passes -I$(lean prefix)/include): the allocators
 * below replicate lean.h's inline object builders over the exported
 * lean_alloc_object(), and big-Nat unboxing is unsupported here. */
# define RC_SHIM_HAS_LEAN_H 0
typedef struct {
    int      m_rc;
    unsigned m_cs_sz : 16;
    unsigned m_other : 8;
    unsigned m_tag   : 8;
} lean_object;
typedef lean_object * lean_obj_arg;
typedef lean_object * b_lean_obj_arg;
typedef lean_object * lean_obj_res;
typedef lean_object * b_lean_obj_res;
typedef struct {
    lean_object   m_header;
    lean_object * m_objs[];
} lean_ctor_object;
typedef struct {
    lean_object   m_header;
    size_t        m_size;
    size_t        m_capacity;
    lean_object * m_data[];
} lean_array_object;
typedef struct {
    lean_object m_header;
    size_t      m_size;
    size_t      m_capacity;
    uint8_t     m_data[];
} lean_sarray_object;
typedef struct {
    lean_object m_header;
    size_t      m_size;
    size_t      m_capacity;
    size_t      m_length;
    char        m_data[];
} lean_string_object;
_Static_assert(sizeof(void *) == 8, "rc_shim fallback ABI is 64-bit only");
extern lean_object * lean_alloc_object(size_t sz);
static inline lean_object * lean_box(size_t n) {
    return (lean_object *)((n << 1) | 1);
}
static inline size_t lean_unbox(lean_object * o) {
    return (size_t)o >> 1;
}
static inline lean_obj_res lean_alloc_ctor(unsigned tag, unsigned nobj, unsigned ssz) {
    size_t sz = sizeof(lean_ctor_object) + nobj * sizeof(void *) + ssz;
    lean_ctor_object * o = (lean_ctor_object *)lean_alloc_object(sz);
    o->m_header.m_rc = 1;
    o->m_header.m_cs_sz = 0;
    o->m_header.m_other = nobj;
    o->m_header.m_tag = (uint8_t)tag;
    for (unsigned i = 0; i < nobj; i++) o->m_objs[i] = lean_box(0);
    return (lean_object *)o;
}
static inline void lean_ctor_set(b_lean_obj_arg o, unsigned i, lean_obj_arg v) {
    ((lean_ctor_object *)o)->m_objs[i] = v;
}
static inline lean_obj_res lean_alloc_array(size_t size, size_t cap) {
    lean_array_object * o = (lean_array_object *)lean_alloc_object(sizeof(lean_array_object) + cap * sizeof(void *));
    o->m_header.m_rc = 1;
    o->m_header.m_cs_sz = 0;
    o->m_header.m_other = 0;
    o->m_header.m_tag = 246;
    o->m_size = size;
    o->m_capacity = cap;
    return (lean_object *)o;
}
static inline lean_obj_res lean_alloc_sarray(unsigned esz, size_t size, size_t cap) {
    lean_sarray_object * o = (lean_sarray_object *)lean_alloc_object(sizeof(lean_sarray_object) + esz * cap);
    o->m_header.m_rc = 1;
    o->m_header.m_cs_sz = 0;
    o->m_header.m_other = esz;
    o->m_header.m_tag = 248;
    o->m_size = size;
    o->m_capacity = cap;
    return (lean_object *)o;
}
static inline size_t lean_array_size(b_lean_obj_arg o) {
    return ((lean_array_object *)o)->m_size;
}
static inline lean_object ** lean_array_cptr(lean_object * o) {
    return ((lean_array_object *)o)->m_data;
}
static inline b_lean_obj_res lean_array_uget_borrowed(b_lean_obj_arg a, size_t i) {
    return lean_array_cptr(a)[i];
}
static inline size_t lean_sarray_size(b_lean_obj_arg o) {
    return ((lean_sarray_object *)o)->m_size;
}
static inline uint8_t * lean_sarray_cptr(lean_object * o) {
    return ((lean_sarray_object *)o)->m_data;
}
static inline char const * lean_string_cstr(b_lean_obj_arg o) {
    return ((lean_string_object *)o)->m_data;
}
static inline lean_obj_res lean_box_uint32(uint32_t v) {
    return lean_box(v);
}
static inline unsigned lean_unbox_uint32(b_lean_obj_arg o) {
    return (unsigned)lean_unbox(o);
}
static inline lean_obj_res lean_int32_to_int(uint32_t a) {
    return lean_box((size_t)(uint64_t)(int64_t)(int32_t)a);
}
static inline uint32_t lean_int32_of_int(b_lean_obj_arg a) {
    return (uint32_t)(int32_t)lean_unbox(a);
}
#endif

lean_obj_res rc_fsync_file(lean_obj_arg path);
lean_obj_res rc_fsync_dir(lean_obj_arg path);
lean_obj_res rc_rename_atomic(lean_obj_arg oldPath, lean_obj_arg newPath);
lean_obj_res rc_flock_nb(lean_obj_arg path);
lean_obj_res rc_os_spawn(lean_obj_arg argv, lean_obj_arg cwd, lean_obj_arg envAdd);
lean_obj_res rc_os_stdout_fd(uint32_t pid);
lean_obj_res rc_os_stdin_fd(uint32_t pid);
lean_obj_res rc_kill_group(uint32_t pid, uint32_t sig);
lean_obj_res rc_process_wait(uint32_t pid);
lean_obj_res rc_stat_snapshot(lean_obj_arg path);
lean_obj_res rc_socket_listen(uint32_t port);
lean_obj_res rc_socket_accept(uint32_t listenFd);
lean_obj_res rc_socket_read(uint32_t fd, uint32_t maxBytes);
lean_obj_res rc_socket_write(uint32_t fd, lean_obj_arg data);
lean_obj_res rc_fd_close(uint32_t fd);
lean_obj_res rc_os_spawn_pty(lean_obj_arg argv, lean_obj_arg cwd, lean_obj_arg envAdd,
                             uint32_t cols, uint32_t rows);
lean_obj_res rc_os_pty_fd(uint32_t pid);
lean_obj_res rc_pty_resize(uint32_t pid, uint32_t cols, uint32_t rows);
lean_obj_res rc_sleep_ms(uint32_t ms);
lean_obj_res rc_poll_fd(uint32_t fd, uint32_t timeoutMs);

/* Crypto externs (Rc.FFI @[extern] table; rc_crypto.c / rc_crypto_asym.c
 * over OpenSSL EVP/libcrypto, rc_b64.c for base64; link -lcrypto).
 * ABI: PURE externs return the bare result (ByteArray / Option ctor /
 * String); PURE Bool externs return plain uint8_t 0/1 (scalar ABI, NOT
 * a boxed object); IO externs return lean_io_result_mk_ok(...).
 * See FFI.lean for the per-function contracts (failure = empty/none/"").
 *   rc_ffi_sha256(b:ByteArray) : ByteArray            -- 32 bytes
 *   rc_ffi_sha512(b:ByteArray) : ByteArray            -- 64 bytes
 *   rc_ffi_sha1(b:ByteArray) : ByteArray              -- 20 bytes
 *   rc_ffi_ed25519_verify(pub,msg,sig:ByteArray) : Bool
 *   rc_ffi_ed25519_sign(seed32,msg:ByteArray) : Option ByteArray
 *   rc_ffi_ecdsa_p256_verify(point,digest,sig:ByteArray) : Bool
 *       -- point 0x04||x||y (65), digest = SHA-256 of message, DER sig
 *   rc_ffi_x25519_pub(scalar:ByteArray) : ByteArray   -- 32 -> 32
 *   rc_ffi_x25519(scalar,pub:ByteArray) : ByteArray   -- 32,32 -> 32
 *   rc_ffi_hkdf_sha256(salt,ikm,info:ByteArray, len:Nat) : ByteArray
 *   rc_ffi_aes_gcm_seal(key,nonce,aad,pt:ByteArray) : Option ByteArray
 *       -- some(ct||tag16) / none; key must be 32 bytes
 *   rc_ffi_aes_gcm_open(key,nonce,aad,ct:ByteArray) : Option ByteArray
 *   rc_ffi_now_ms(void) : IO Nat                      -- via io_result
 *   rc_ffi_fresh_bytes(n:Nat) : IO ByteArray          -- via io_result
 *   rc_ffi_base64_encode_std/url(b:ByteArray) : String -- RFC 4648 std/url
 *   rc_ffi_base64_decode(s:String) : Option ByteArray  -- lenient
 */
lean_obj_res rc_ffi_sha256(lean_obj_arg b);
lean_obj_res rc_ffi_sha512(lean_obj_arg b);
lean_obj_res rc_ffi_sha1(lean_obj_arg b);
uint8_t rc_ffi_ed25519_verify(lean_obj_arg pub, lean_obj_arg msg,
                              lean_obj_arg sig);
lean_obj_res rc_ffi_ed25519_sign(lean_obj_arg seed32, lean_obj_arg msg);
uint8_t rc_ffi_ecdsa_p256_verify(lean_obj_arg point, lean_obj_arg digest,
                                 lean_obj_arg sig);
lean_obj_res rc_ffi_x25519_pub(lean_obj_arg scalar);
lean_obj_res rc_ffi_x25519(lean_obj_arg scalar, lean_obj_arg pub);
lean_obj_res rc_ffi_hkdf_sha256(lean_obj_arg salt, lean_obj_arg ikm,
                                lean_obj_arg info, lean_obj_arg len);
lean_obj_res rc_ffi_aes_gcm_seal(lean_obj_arg key, lean_obj_arg nonce,
                                 lean_obj_arg aad, lean_obj_arg pt);
lean_obj_res rc_ffi_aes_gcm_open(lean_obj_arg key, lean_obj_arg nonce,
                                 lean_obj_arg aad, lean_obj_arg ct);
lean_obj_res rc_ffi_now_ms(void);
lean_obj_res rc_ffi_fresh_bytes(lean_obj_arg n);
lean_obj_res rc_ffi_base64_encode_std(lean_obj_arg b);
lean_obj_res rc_ffi_base64_encode_url(lean_obj_arg b);
lean_obj_res rc_ffi_base64_decode(lean_obj_arg s);

#endif /* RC_SHIM_H */
