/-!
Shared vocabulary for the Lean-native RC runtime: time, stream kinds,
signals, and the closed `Effect` inductive — the *only* way pure module
code (`step : State → Event → State × List Effect`) touches the world.
A thin native shim (C event loop) executes effects in list order;
ordering is load-bearing (e.g. persist-replay precedes spawn).

Each module's *allowed* constructors mirror its old WIT import list:
a module emits only its own effects (Scheduler never emits `spawn`
directly — it emits a trigger intent the composition layer routes
through the ordinary execution runtime).
-/

namespace Rc

/-- Milliseconds since the Unix epoch (or a monotonic deadline instant,
per module). Wall-clock values may jump backward. -/
abbrev Time := Nat

/-- Process output stream identity. `merged` is PTY only; stdout/stderr
must never be merged by the journal/coalescing layers. -/
inductive StreamKind where
  | stdout
  | stderr
  | merged
deriving DecidableEq, Repr

/-- Termination signals a controller may request (INT/TERM/KILL only). -/
inductive Signal where
  | int
  | term
  | kill
deriving DecidableEq, Repr

/-- The closed effect vocabulary. Payloads are opaque bytes at this
layer; each owning module defines its own typed serialization. -/
inductive Effect where
  /-- Durably claim an execution ID in the replay filter (atomic CAS
  commit + fsync by the shim) *before* any spawn of that ID. -/
  | persistReplay (execId : String) (filter : ByteArray)
  /-- Persist an RC Lock snapshot (generation-tagged). -/
  | persistLock (snapshot : ByteArray) (generation : Nat)
  /-- Persist a scheduler cursor *before* emitting its trigger. -/
  | persistScheduler (scheduleId : String) (cursor : ByteArray)
  /-- Start a process group from an opaque spawn plan
  (exact argv / shell source is interpreted by the shim layer). -/
  | spawn (group : String) (plan : ByteArray)
  /-- Signal a whole process group. -/
  | signalGroup (group : String) (sig : Signal)
  /-- Kill a whole process group (tree termination). -/
  | killGroup (group : String)
  /-- Write exact stdin bytes to a process (no implicit newline). -/
  | writeStdin (execId : String) (bytes : ByteArray)
  /-- Resize a PTY (columns, rows). -/
  | resize (execId : String) (cols rows : Nat)
  /-- Send one encrypted control frame (ciphertext only). -/
  | sendFrame (session : String) (ciphertext : ByteArray)
  /-- Arm a one-shot timer at an absolute time. -/
  | armTimer (when : Time)
  /-- Put a key/value into a durable bucket (storage CAS layer
  decides revision conflicts; see `Rc.StorageCas`). -/
  | storePut (bucket : String) (key : ByteArray) (value : ByteArray)
  /-- Emit a diagnostics event. The payload is produced only by
  `Rc.DiagnosticsTypes.serialize`, whose closed enums cannot carry
  command/cwd/env/stream plaintext. -/
  | logDiag (serialized : ByteArray)

end Rc
