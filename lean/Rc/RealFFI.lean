import Rc.PermissionPolicy

/-!
OS extern boundary for the executable — the *only* file allowed to declare
new `@[extern]` functions (extension of the `Rc.FFI` axiom-only rule in
`lean/README.md`: this module adds externs, not axioms; it declares zero
`axiom`s). Pure-core modules must not import it; `Main`/composition wires
these operations into `Rc.Runtime.ShimOps` at the shell layer.

Each declaration has a fail-closed fallback body (`pure false` / `pure none`
/ `pure #[]`). In the interpreter and kernel, the fallback is what runs;
in a native build, Lake/leanc compiles the module C code to call the C
symbol of the same name, implemented in `lean/shim/rc_shim.c` (sibling
agent, same table — do not rename the extern strings). The table:

| Lean def | C symbol | Contract |
|---|---|---|
| `fsyncFile` | `rc_fsync_file` | `true` iff the file was fsynced |
| `fsyncDir` | `rc_fsync_dir` | `true` iff the directory was fsynced |
| `renameAtomic` | `rc_rename_atomic` | `true` iff `src` was atomically renamed to `dst` |
| `flockNb` | `rc_flock_nb` | `true` iff an exclusive non-blocking `flock` was acquired on `path` |
| `killGroup` | `rc_kill_group` | signal `sig` delivered to the process group led by `pid` |
| `osSpawn` | `rc_os_spawn` | `setsid`, `execvp(argv[0])`, child stdout/stderr→pipe, stdin←pipe; `some pid` on success |
| `osStdoutFd` | `rc_os_stdout_fd` | parent-side read fd for the child's stdout pipe |
| `osStdinFd` | `rc_os_stdin_fd` | parent-side write fd for the child's stdin pipe |
| `processWait` | `rc_process_wait` | exit code, or `-signum` if the child was signaled |
| `statSnapshot` | `rc_stat_snapshot` | raw 7-word `fstat` snapshot (below); `#[]` on error |
| `socketListen` | `rc_socket_listen` | listening fd on `port` |
| `socketAccept` | `rc_socket_accept` | accepted fd from listening fd |
| `socketRead` | `rc_socket_read` | up to `maxBytes` bytes read from `fd` |
| `socketWrite` | `rc_socket_write` | `true` iff `data` was written to `fd` |
| `fdClose` | `rc_fd_close` | `true` iff `fd` was closed |

Import exception (deliberate): imports `Rc.PermissionPolicy` solely to
reuse its `StatSnap` type for the typed wrapper below, rather than
duplicating the struct. `statSnapshot` layout, in order:
`[mode, uid, isSymlink (0/1), isDir, isFile, nlink, isReparse]` — exactly
the `StatSnap` field order.

Honest scope: no theorem in this file speaks about the C implementations;
the fallback bodies always fail closed, so accidentally linking without
the shim degrades to errors, never to silent success.
-/

namespace Rc.RealFFI

/-- Fsync a regular file by path. `true` iff the fsync succeeded. -/
@[extern "rc_fsync_file"]
def fsyncFile (path : String) : IO Bool :=
  pure false

/-- Fsync a directory by path (durability of a rename/creation inside it).
`true` iff the fsync succeeded. -/
@[extern "rc_fsync_dir"]
def fsyncDir (path : String) : IO Bool :=
  pure false

/-- Atomically rename `src` to `dst` (same filesystem). `true` iff done. -/
@[extern "rc_rename_atomic"]
def renameAtomic (src dst : String) : IO Bool :=
  pure false

/-- Try to acquire an exclusive `flock` on `path` without blocking.
`true` iff the lock was acquired exclusively. -/
@[extern "rc_flock_nb"]
def flockNb (path : String) : IO Bool :=
  pure false

/-- Send signal `sig` (raw OS signal number) to the whole process group
whose leader is `pid`. `true` iff the signal was delivered. -/
@[extern "rc_kill_group"]
def killGroup (pid : UInt32) (sig : Int32) : IO Bool :=
  pure false

/-- Spawn `argv[0]` via `execvp` in a new session (`setsid`), in directory
`cwd`, with `envAdd` extra `KEY=VALUE` environment entries. The child's
stdout/stderr go to a pipe and its stdin comes from a pipe (see
`osStdoutFd`/`osStdinFd`). Returns the child pid; `none` on failure
(including empty `argv`, which the C side must reject before forking). -/
@[extern "rc_os_spawn"]
def osSpawn (argv : Array String) (cwd : String) (envAdd : Array String) :
    IO (Option UInt32) :=
  pure none

/-- Parent-side fd reading the stdout pipe of child `pid`. -/
@[extern "rc_os_stdout_fd"]
def osStdoutFd (pid : UInt32) : IO (Option UInt32) :=
  pure none

/-- Parent-side fd writing to the stdin pipe of child `pid`. -/
@[extern "rc_os_stdin_fd"]
def osStdinFd (pid : UInt32) : IO (Option UInt32) :=
  pure none

/-- Wait for child `pid`: `some` exit code, or `some (-signum)` if the
child was killed by a signal; `none` on error (e.g. not waitable). -/
@[extern "rc_process_wait"]
def processWait (pid : UInt32) : IO (Option Int32) :=
  pure none

/-- Raw `fstat`-style snapshot of `path` as seven words:
`[mode, uid, isSymlink (0/1), isDir, isFile, nlink, isReparse]`.
Empty array on any error. Prefer `statSnap` below. -/
@[extern "rc_stat_snapshot"]
def statSnapshot (path : String) : IO (Array UInt32) :=
  pure #[]

/-- Bind/listen on `port`; `some` listening fd, `none` on error. -/
@[extern "rc_socket_listen"]
def socketListen (port : UInt32) : IO (Option UInt32) :=
  pure none

/-- Accept one connection on listening fd; `some` accepted fd. -/
@[extern "rc_socket_accept"]
def socketAccept (fd : UInt32) : IO (Option UInt32) :=
  pure none

/-- Read up to `maxBytes` bytes from `fd`; `none` on error. -/
@[extern "rc_socket_read"]
def socketRead (fd : UInt32) (maxBytes : UInt32) : IO (Option ByteArray) :=
  pure none

/-- Write all of `data` to `fd`. `true` iff written. -/
@[extern "rc_socket_write"]
def socketWrite (fd : UInt32) (data : ByteArray) : IO Bool :=
  pure false

/-- Close `fd`. `true` iff closed. -/
@[extern "rc_fd_close"]
def fdClose (fd : UInt32) : IO Bool :=
  pure false

/-! ## Typed stat wrapper -/

/-- Decode a raw `statSnapshot` array into `Rc.PermissionPolicy.StatSnap`:
exactly seven words, in field order (`mode`, `uid`, `isSymlink`, `isDir`,
`isFile`, `nlink`, `isReparse`); flag words are nonzero = `true`.
Any other length (including the empty error array) is `none`. -/
def decodeStatSnap (a : Array UInt32) : Option Rc.PermissionPolicy.StatSnap :=
  match a.toList with
  | [mode, uid, isSymlink, isDir, isFile, nlink, isReparse] =>
    some { mode := mode.toNat, uid := uid.toNat, isSymlink := decide (isSymlink ≠ 0), isDir := decide (isDir ≠ 0), isFile := decide (isFile ≠ 0), nlink := nlink.toNat, isReparse := decide (isReparse ≠ 0) }
  | _ => none

/-- Typed snapshot of `path`: `rc_stat_snapshot` decoded via
`decodeStatSnap`; `none` on error or malformed snapshot. -/
def statSnap (path : String) : IO (Option Rc.PermissionPolicy.StatSnap) :=
  statSnapshot path >>= fun a => pure (decodeStatSnap a)

-- Small-input sanity checks for the pure decoder (kernel-reducible).
example : decodeStatSnap #[0o600, 1000, 0, 0, 1, 1, 0] = some { mode := 0o600, uid := 1000, isSymlink := false, isDir := false, isFile := true, nlink := 1, isReparse := false } := rfl

example : decodeStatSnap #[0o755, 0, 1, 0, 0, 1, 1] = some { mode := 0o755, uid := 0, isSymlink := true, isDir := false, isFile := false, nlink := 1, isReparse := true } := rfl

example : decodeStatSnap #[] = none := rfl

example : decodeStatSnap #[0o600, 1000] = none := rfl

end Rc.RealFFI
