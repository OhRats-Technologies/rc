import Rc.Core

/-!
# Rc.Diagnostics: Closed-enum plaintext-free diagnostics with parametric limits

Replaces `DiagnosticsTypes.lean`.
- Zero `String` or `ByteArray` payloads anywhere in `Field` or `Report`:
  plaintext (commands, cwd, env, streams, tokens) is unrepresentable by type.
- Zero heuristic constants: `DiagLimits` supplies `maxFields`, `maxRetained`,
  and `maxCount` (no hardcoded `16`, `256`, `599` in theorems).
-/
namespace Rc.Diagnostics

structure DiagLimits where
  maxFields : Nat
  maxRetained : Nat
  maxCount : Nat
deriving DecidableEq, Repr

inductive Level where | debug | info | warn | error
deriving DecidableEq, Repr

inductive Platform where | linux | macos | windows
deriving DecidableEq, Repr

inductive Backend where | jobObject | processGroup | conpty | pty | pipe
deriving DecidableEq, Repr

inductive Outcome where
  | ok | heartbeatOk | heartbeatFailed | lockStale | lockUnauthorized
  | lockBootstrapped | lockSyncFailed | controlFrameRejected
  | executionStartFailed | executionExited | executionLost
  | nodeShutdown | httpCompleted | transportFailed | timedOut | cancelled
deriving DecidableEq, Repr

inductive DiagCode where
  | heartbeat | lockAuthority | controlFrame | execution | nodeLifecycle | http | processSync
deriving DecidableEq, Repr

inductive Field where
  | platform (p : Platform)
  | backend (b : Backend)
  | counts (attached managed scheduled : Nat)
  | httpStatus (code : Nat)
  | outcome (o : Outcome)
  | durationBucket (bucket : Nat)
deriving DecidableEq, Repr

/-- Architectural HTTP status code upper bound (RFC 9110: 100..599). -/
def maxHttpStatus : Nat := 599

def validField (lim : DiagLimits) : Field → Bool
  | .counts a m s => decide (a ≤ lim.maxCount ∧ m ≤ lim.maxCount ∧ s ≤ lim.maxCount)
  | .httpStatus n => decide (n ≤ maxHttpStatus)
  | _ => true

structure Report (lim : DiagLimits) where
  level : Level
  code : DiagCode
  outcome : Outcome
  fields : List Field
  hBounded : fields.length ≤ lim.maxFields
  hValid : fields.all (validField lim) = true
  hOutcome : Field.outcome outcome ∈ fields

def mkReport (lim : DiagLimits) (level : Level) (code : DiagCode)
    (outcome : Outcome) (fields : List Field) : Option (Report lim) :=
  if h : fields.length ≤ lim.maxFields ∧ fields.all (validField lim) = true ∧
      Field.outcome outcome ∈ fields then
    some ⟨level, code, outcome, fields, h.1, h.2.1, h.2.2⟩
  else none

structure Ring (lim : DiagLimits) where
  retained : List (Report lim)
  seq : Nat

def Ring.empty (lim : DiagLimits) : Ring lim := ⟨[], 0⟩

def Ring.submit {lim : DiagLimits} (st : Ring lim) (r : Report lim) : Ring lim :=
  ⟨(r :: st.retained).take lim.maxRetained, st.seq + 1⟩

def renderLevel : Level → String
  | .debug => "debug" | .info => "info" | .warn => "warn" | .error => "error"

def renderPlatform : Platform → String
  | .linux => "linux" | .macos => "macos" | .windows => "windows"

def renderBackend : Backend → String
  | .jobObject => "job_object" | .processGroup => "process_group"
  | .conpty => "conpty" | .pty => "pty" | .pipe => "pipe"

def renderOutcome : Outcome → String
  | .ok => "ok" | .heartbeatOk => "heartbeat_ok" | .heartbeatFailed => "heartbeat_failed"
  | .lockStale => "lock_stale" | .lockUnauthorized => "lock_unauthorized"
  | .lockBootstrapped => "lock_bootstrapped" | .lockSyncFailed => "lock_sync_failed"
  | .controlFrameRejected => "control_frame_rejected"
  | .executionStartFailed => "execution_start_failed"
  | .executionExited => "execution_exited" | .executionLost => "execution_lost"
  | .nodeShutdown => "node_shutdown" | .httpCompleted => "http_completed"
  | .transportFailed => "transport_failed" | .timedOut => "timed_out"
  | .cancelled => "cancelled"

def renderCode : DiagCode → String
  | .heartbeat => "heartbeat" | .lockAuthority => "lock"
  | .controlFrame => "control_frame" | .execution => "execution"
  | .nodeLifecycle => "node" | .http => "http" | .processSync => "process_sync"

def renderField : Field → String × String
  | .platform p => ("platform", renderPlatform p)
  | .backend b => ("backend", renderBackend b)
  | .counts a m s => ("counts", s!"{a},{m},{s}")
  | .httpStatus n => ("http_status", toString n)
  | .outcome o => ("outcome", renderOutcome o)
  | .durationBucket n => ("duration_bucket", toString n)

def serialize {lim : DiagLimits} (r : Report lim) : List (String × String) :=
  ("level", renderLevel r.level) :: ("code", renderCode r.code) :: r.fields.map renderField

/-! ### Theorems -/

theorem serialize_bounded {lim : DiagLimits} (r : Report lim) :
    (serialize r).length ≤ lim.maxFields + 2 := by
  have hb := r.hBounded
  simp [serialize]
  omega

theorem no_arbitrary_keys {lim : DiagLimits} (r : Report lim) {p : String × String}
    (hp : p ∈ serialize r) :
    p.1 ∈ ["level", "code", "platform", "backend", "counts",
      "http_status", "outcome", "duration_bucket"] := by
  simp only [serialize, List.mem_cons, List.mem_map] at hp
  rcases hp with rfl | rfl | ⟨f, -, rfl⟩
  · simp
  · simp
  · cases f <;> simp [renderField]

theorem ring_bounded {lim : DiagLimits} (st : Ring lim) (r : Report lim) :
    (st.submit r).retained.length ≤ lim.maxRetained :=
  List.length_take_le _ _

theorem ring_seq_monotone {lim : DiagLimits} (st : Ring lim) (r : Report lim) :
    st.seq < (st.submit r).seq := by
  simp [Ring.submit]

end Rc.Diagnostics
