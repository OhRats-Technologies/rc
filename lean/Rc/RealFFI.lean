/-!
# Rc.RealFFI: Native OS extern boundary (C shim in `lean/shim/`)

Zero axioms added; every `@[extern]` has a fail-closed fallback body so
unlinked execution degrades to errors, never silent success.
-/
namespace Rc.RealFFI

structure StatSnap where
  mode : Nat
  uid : Nat
  isSymlink : Bool
  isDir : Bool
  isFile : Bool
  nlink : Nat
  isReparse : Bool
deriving DecidableEq, Repr

@[extern "rc_fsync_file"]
def fsyncFile (path : String) : IO Bool := pure false

@[extern "rc_fsync_dir"]
def fsyncDir (path : String) : IO Bool := pure false

@[extern "rc_rename_atomic"]
def renameAtomic (src dst : String) : IO Bool := pure false

@[extern "rc_write_atomic_mode"]
def writeAtomicMode (dst : String) (data : ByteArray) (mode : UInt32) (suffix : String) : IO Bool := pure false

@[extern "rc_flock_nb"]
def flockNb (path : String) : IO Bool := pure false

@[extern "rc_kill_group"]
def killGroup (pid : UInt32) (sig : Int32) : IO Bool := pure false

@[extern "rc_os_spawn"]
def osSpawn (argv : Array String) (cwd : String) (envAdd : Array String) :
    IO (Option UInt32) := pure none

@[extern "rc_os_stdout_fd"]
def osStdoutFd (pid : UInt32) : IO (Option UInt32) := pure none

@[extern "rc_os_stdin_fd"]
def osStdinFd (pid : UInt32) : IO (Option UInt32) := pure none

@[extern "rc_os_stderr_fd"]
def osStderrFd (pid : UInt32) : IO (Option UInt32) := pure none

@[extern "rc_process_wait"]
def processWait (pid : UInt32) : IO (Option Int32) := pure none

@[extern "rc_process_try_wait"]
def processTryWait (pid : UInt32) : IO (Option Int32) := pure none

@[extern "rc_stat_snapshot"]
def statSnapshot (path : String) : IO (Array UInt32) := pure #[]

@[extern "rc_socket_listen"]
def socketListen (port : UInt32) : IO (Option UInt32) := pure none

@[extern "rc_socket_connect"]
def socketConnect (host : String) (port : UInt32) : IO (Option UInt32) := pure none

@[extern "rc_socket_accept"]
def socketAccept (fd : UInt32) : IO (Option UInt32) := pure none

@[extern "rc_socket_read"]
def socketRead (fd : UInt32) (maxBytes : UInt32) : IO (Option ByteArray) := pure none

@[extern "rc_socket_write"]
def socketWrite (fd : UInt32) (data : ByteArray) : IO Bool := pure false

@[extern "rc_fd_close"]
def fdClose (fd : UInt32) : IO Bool := pure false

@[extern "rc_poll_fd"]
def pollFd (fd : UInt32) (timeoutMs : UInt32) : IO (Option Bool) := pure none

@[extern "rc_os_spawn_pty"]
def osSpawnPty (argv : Array String) (cwd : String) (envAdd : Array String)
    (cols rows : UInt32) : IO (Option UInt32) := pure none

@[extern "rc_os_pty_fd"]
def osPtyFd (pid : UInt32) : IO (Option UInt32) := pure none

@[extern "rc_pty_resize"]
def ptyResize (pid : UInt32) (cols rows : UInt32) : IO Bool := pure false

@[extern "rc_sleep_ms"]
def sleepMs (ms : UInt32) : IO Bool := pure false

@[extern "rc_tty_raw"]
def ttyRaw (enable : Bool) : IO Bool := pure false

@[extern "rc_tty_size"]
def ttySizeRaw : IO (Array UInt32) := pure #[]

@[extern "rc_http_exchange"]
def httpExchange (host : @& String) (port : UInt32) (useTls : Bool) (req : @& ByteArray) : IO (Option ByteArray) := pure none

@[extern "rc_tls_connect"]
def tlsConnect (host : @& String) (port : UInt32) (useTls : Bool) : IO (Option UInt32) := pure none

@[extern "rc_tls_write"]
def tlsWrite (h : UInt32) (data : @& ByteArray) : IO Bool := pure false

@[extern "rc_tls_read"]
def tlsRead (h : UInt32) (maxBytes : UInt32) : IO (Option ByteArray) := pure none

@[extern "rc_tls_poll"]
def tlsPoll (h : UInt32) (timeoutMs : UInt32) : IO (Option Bool) := pure none

@[extern "rc_tls_close"]
def tlsClose (h : UInt32) : IO Bool := pure false

def ttySize : IO (Option (Nat × Nat)) := do
  let a ← ttySizeRaw
  match a.toList with
  | [cols, rows] => pure (some (cols.toNat, rows.toNat))
  | _ => pure none

def decodeStatSnap (a : Array UInt32) : Option StatSnap :=
  match a.toList with
  | [4294967295] => some ⟨4294967295, 0, false, false, false, 0, false⟩
  | [mode, uid, isSymlink, isDir, isFile, nlink, isReparse] =>
      some ⟨mode.toNat, uid.toNat, decide (isSymlink ≠ 0), decide (isDir ≠ 0),
            decide (isFile ≠ 0), nlink.toNat, decide (isReparse ≠ 0)⟩
  | _ => none

def statSnap (path : String) : IO (Option StatSnap) :=
  statSnapshot path >>= fun a => pure (decodeStatSnap a)

end Rc.RealFFI
