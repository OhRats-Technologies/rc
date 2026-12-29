import Rc.Runtime
import Rc.RealFFI
import Rc.ReplayRegistry
import Rc.LockAuthority
import Rc.ShellExecutor
import Rc.CryptoVerify

/-!
Concrete `Rc.Runtime.ShimOps` over the sibling-owned `Rc.RealFFI` native
boundary: durable persist (tmp write → fsync → atomic rename → dir fsync),
process spawn/signal/kill via a pid table, stdin/control writes via sockets,
record-only timers, stderr diagnostics. This module adds no axioms; the only
assumed/native surface is `Rc.RealFFI` (plus `Rc.FFI` axioms inherited via
imports, unused by the theorems here).

`Rc.RealFFI` SIGNATURES (confirmed against the landed sibling file,
2026-12-28; three adaptations from the original task table noted):
- `fsyncFile : String → IO Bool`, `fsyncDir : String → IO Bool`
- `renameAtomic : String → String → IO Bool`
- `killGroup : UInt32 → Int32 → IO Bool` (pid, raw signal number as
  `Int32` — so `sigCode` below returns `Int32`, not `Nat`)
- `osSpawn : Array String → String → Array String → IO (Option UInt32)`
  (argv, cwd, env additions; `some` = pid — `Array`, not `List`)
- `osStdinFd : UInt32 → IO (Option UInt32)` (pid → child stdin fd)
- `socketRead : UInt32 → UInt32 → IO (Option ByteArray)` (fd, maxBytes —
  2-arg as landed, not the 3-arg sketch in the task table)
- `socketWrite : UInt32 → ByteArray → IO Bool`
Unused here (no op needs them yet): `flockNb`, `osStdoutFd`, `processWait`,
`statSnapshot`, `socketListen`, `socketAccept`, `fdClose`.

Persist notes:
- Payloads are `ByteArray` (e.g. `ReplayRegistry.serialize` bitsets, lock
  `canonicalEncode` snapshots from `LockAuthority.applyWithEffect`), so the
  tmp file is written with core `IO.FS.writeBinFile` — `IO.FS.writeFile` is
  `String`-only in core and would corrupt/fail on binary payloads.
- Order per `Rc.Runtime` contract: write tmp → `fsyncFile` tmp → rename →
  `fsyncFile` final → `fsyncDir`; ack iff every step returns `true`
  (any `IO` exception → `false`, fail closed).
- `storePut` keys: `String.fromUTF8?` of the key bytes, falling back to
  `Rc.CryptoVerify.hexEncode`. Caveat (v1): the two namespaces can collide
  (UTF-8 key `"abcd"` vs binary key `[0xab, 0xcd]`); prefixing is TODO.
- Bucket/key strings containing `/` or `\` (or empty) are rejected `false`
  rather than sanitized, so a key can never escape `stateDir`.

Spawn/signal notes:
- Plan decoding is primary `Rc.ShellExecutor.decodeArgv` over the plan
  bytes; empty decode falls back to the plan's UTF-8 text as a single
  `argv[0]`; non-UTF-8 non-codec plans yield no spawn (`none`).
- `killGroup` on an unknown group is `false` (fail closed); after a
  successful kill the pid entry is dropped (pid-reuse hazard). V1 gap vs
  the `Rc.Runtime` contract: no bounded ESRCH recheck loop is done here —
  the `RealFFI.killGroup` ack is taken as delivered+empty (TODO shim retry).

Stubbed/recorded v1 limits (honest, not silently satisfied):
- `resize` always `false` (no PTY in v1; `runEffects` will abort on resize).
- `armTimer` only records the instant in an `IO.Ref`; no OS timer is armed
  and nothing fires yet (composition must not rely on timer events in v1).
- `sendFrame` writes ciphertext raw via `socketWrite`; framing/queueing is
  the session layer's (`sessionFd` provider's) job, not added here.

TODO proofs: none for `IO` behavior (`IO` is opaque; ordering is by
construction in the `do` blocks). Pure helpers are pinned by `rfl` theorems.
-/
namespace Rc.RealShim

/-- POSIX signal number for a pure-core `Signal` (INT=2, TERM=15, KILL=9),
as the `Int32` `Rc.RealFFI.killGroup` expects. -/
def sigCode : Rc.Signal → Int32
  | .int => 2
  | .term => 15
  | .kill => 9

theorem sigCode_int : sigCode .int = 2 := rfl
theorem sigCode_term : sigCode .term = 15 := rfl
theorem sigCode_kill : sigCode .kill = 9 := rfl

/-- Final durable path for a bucket/key payload under `stateDir`. -/
def persistPath (stateDir bucket key : String) : String :=
  stateDir ++ "/" ++ bucket ++ "-" ++ key

/-- Tmp path written (and fsynced) before the atomic rename. -/
def tmpPath (stateDir bucket key : String) : String :=
  persistPath stateDir bucket key ++ ".tmp"

theorem persistPath_eq (d b k : String) :
    persistPath d b k = d ++ "/" ++ b ++ "-" ++ k := rfl

/-- `persistPath` starts with `stateDir ++ "/"`. Core `String.startsWith` is
opaque iterator machinery (not kernel-reducible by `rfl`/`decide`), so the
prefix is pinned here in its `List.take` characterization instead. -/
theorem persistPath_startsWith_example :
    (persistPath "/data" "replay" "e1").toList.take 6 = "/data/".toList := rfl

/-- A bucket/key usable as one path component: non-empty, no separators. -/
def keySafe (k : String) : Bool :=
  !k.isEmpty && !(k.toList.contains '/') && !(k.toList.contains '\\')

/-- `storePut` key bytes as a path component: UTF-8 if valid, else hex. -/
def storeKeyString (key : ByteArray) : String :=
  (String.fromUTF8? key).getD (Rc.CryptoVerify.hexEncode key)

/-- Decode a spawn plan to argv: `ShellExecutor` unary codec first, then
(plan UTF-8 as a single `argv[0]`) fallback; `[]` = nothing spawnable. -/
def decodeSpawnArgv (plan : ByteArray) : List String :=
  match Rc.ShellExecutor.decodeArgv plan.data.toList with
  | [] =>
      match String.fromUTF8? plan with
      | some s => if s.isEmpty then [] else [s]
      | none => []
  | argv => argv

/-- Durably persist `payload` at `persistPath stateDir bucket key`:
tmp write → fsync tmp → atomic rename → fsync final → fsync dir.
Ack iff all steps succeed; exceptions and unsafe keys are `false`. -/
def persistBytes (stateDir bucket key : String) (payload : ByteArray) : IO Bool :=
  if !(keySafe bucket && keySafe key) then
    pure false
  else do
    try
      IO.FS.writeBinFile (tmpPath stateDir bucket key) payload
      let okTmp ← Rc.RealFFI.fsyncFile (tmpPath stateDir bucket key)
      let okRen ← Rc.RealFFI.renameAtomic (tmpPath stateDir bucket key)
        (persistPath stateDir bucket key)
      let okFin ← Rc.RealFFI.fsyncFile (persistPath stateDir bucket key)
      let okDir ← Rc.RealFFI.fsyncDir stateDir
      pure (okTmp && okRen && okFin && okDir)
    catch _ =>
      pure false

/-- One stdin chunk as text (event-source shape for `Rc.Runtime.drive`):
read fd 0, max 65536 bytes; invalid UTF-8 or EOF/read failure → `none`. -/
def stdinEventSource : IO (Option String) := do
  match ← Rc.RealFFI.socketRead 0 65536 with
  | none => pure none
  | some bs => pure (String.fromUTF8? bs)

/-- Build the real shim ops closing over `stateDir`, a session-id → control
fd resolver, an `IO.Ref` pid table (group string → pid), and an `IO.Ref`
record of armed timer instants (see module docstring for v1 limits). -/
def mkRealShimOps (stateDir : String)
    (sessionFd : String → IO (Option UInt32)) : IO Rc.Runtime.ShimOps := do
  let pidRef ← IO.mkRef ([] : List (String × UInt32))
  let timerRef ← IO.mkRef ([] : List Rc.Time)
  let lookupPid (group : String) : IO (Option UInt32) := do
    let t ← pidRef.get
    pure ((t.find? fun e => e.1 == group).map Prod.snd)
  pure {
    persistReplay := fun execId filt =>
      persistBytes stateDir "replay" execId filt
    persistLock := fun snap gen =>
      persistBytes stateDir "lock" (toString gen) snap
    persistScheduler := fun sid cur =>
      persistBytes stateDir "scheduler" sid cur
    spawnGroup := fun group plan => do
      match decodeSpawnArgv plan with
      | [] => pure none
      | argv => do
        match ← Rc.RealFFI.osSpawn argv.toArray "" #[] with
        | none => pure none
        | some pid => do
          pidRef.modify fun t => (group, pid) :: t.filter (fun e => e.1 != group)
          pure (some group)
    signalGroup := fun group sig => do
      match ← lookupPid group with
      | none => pure false
      | some pid => Rc.RealFFI.killGroup pid (sigCode sig)
    killGroup := fun group => do
      match ← lookupPid group with
      | none => pure false
      | some pid => do
        let ok ← Rc.RealFFI.killGroup pid (sigCode .kill)
        if ok then pidRef.modify (fun t => t.filter (fun e => e.1 != group))
        pure ok
    writeStdin := fun execId bytes => do
      match ← lookupPid execId with
      | none => pure false
      | some pid => do
        match ← Rc.RealFFI.osStdinFd pid with
        | none => pure false
        | some fd => Rc.RealFFI.socketWrite fd bytes
    resize := fun _ _ _ => pure false -- no PTY in v1 (documented stub)
    sendFrame := fun session ct => do
      match ← sessionFd session with
      | none => pure false
      | some fd => Rc.RealFFI.socketWrite fd ct
    armTimer := fun t => do
      timerRef.modify fun ts => ts ++ [t] -- record-only v1 (documented)
      pure true
    storePut := fun bucket key val =>
      persistBytes stateDir bucket (storeKeyString key) val
    logDiag := fun bs => do
      try
        IO.eprintln ((String.fromUTF8? bs).getD (Rc.CryptoVerify.hexEncode bs))
        pure true
      catch
        | _ => pure false
  }

end Rc.RealShim
