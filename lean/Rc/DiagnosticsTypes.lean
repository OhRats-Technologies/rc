import Rc.FFI
import Rc.Effects

/-!
Closed-enum diagnostics that cannot carry plaintext.

Every legacy `err.Error()` diagnostic is replaced by a typed `Outcome`,
a typed `DiagCode`, and a `Field` list whose payloads are only closed
enums and bounded `Nat`s (`counts` components `≤ 256`, `httpStatus ≤ 599`).
There is deliberately no `String`/`ByteArray` payload anywhere in
`Level`, `Platform`, `Backend`, `Outcome`, `DiagCode`, `Field`, or
`Report`: plaintext (commands, cwd, env, stream text, error strings)
is unrepresentable by construction, not filtered after the fact.

`mkReport` is the smart constructor: it returns `none` unless the
field list is at most 16 long, every field is valid, and the report's
`outcome` appears as `Field.outcome`. `Report` itself carries those
three facts as proof fields, so any `Report` value that exists already
satisfies them. `serialize` emits exactly two header pairs (`level`,
`code`) followed by one pair per field, hence at most 18 pairs; the
outcome travels through its `renderField` pair.

The only string literals in this module live in the `render*` /
`serialize` pattern matches below.

`State` is the retained-reports ring buffer: `submit` prepends the new
report and truncates to 256 entries (dropping the oldest), and bumps
the sequence counter by one.

TODO proofs:
- The literal form `∀ p ∈ serialize r, ∃ f ∈ r.fields, p = renderField f`
  is false as stated (the `level`/`code` header pairs are
  counterexamples); `serialize_fields_fixed` proves the corrected form
  with the two header pairs as explicit extra disjuncts.
- No parser/decodability round-trip: `serialize` is one-way here;
  injectivity of the renderings is not proved.
- Ring-buffer FIFO order beyond the length bound (which entry is
  dropped) is not specified/proved; only the bound and seq increase are.
- Assigning `Level`/`DiagCode` at each legacy call site, and the
  upstream `durationBucket` bucketing function, belong to the
  composition layer, not this types module.
-/

namespace Rc.DiagnosticsTypes

/-- Severity of a diagnostic report. -/
inductive Level where
  | debug
  | info
  | warn
  | error
deriving DecidableEq, Repr

/-- Operating-system platform (never CPU architecture). -/
inductive Platform where
  | linux
  | macos
  | windows
deriving DecidableEq, Repr

/-- Process-tree backend used by the Node. -/
inductive Backend where
  | jobObject
  | processGroup
  | conpty
  | pty
  | pipe
deriving DecidableEq, Repr

/-- Closed replacement for every legacy `err.Error()` outcome string.
HTTP status is not an outcome: it travels as `Field.httpStatus`.
`componentReconciled` is the detail-free reconciled variant (no payload). -/
inductive Outcome where
  | ok
  | heartbeatOk
  | heartbeatTransportFailed
  | heartbeatRejected
  | lockStale
  | lockUnauthorized
  | lockBootstrapped
  | lockSyncFailed
  | componentLoadFailed
  | componentReconciled
  | controlFrameRejected
  | executionStartFailed
  | executionExited
  | executionLost
  | nodeShutdown
  | httpCompleted
  | transportFailed
  | timedOut
  | cancelled
deriving DecidableEq, Repr

/-- Category of subsystem reporting. -/
inductive DiagCode where
  | heartbeat
  | lockAuthority
  | componentLifecycle
  | controlFrame
  | execution
  | nodeLifecycle
  | http
  | processSync
deriving DecidableEq, Repr

/-- One typed diagnostic field. Payloads are closed enums or `Nat`s
already bucketed/bounded upstream; `validField` enforces the bounds. -/
inductive Field where
  | platform (p : Platform)
  | backend (b : Backend)
  | counts (attached managed scheduled : Nat)
  | httpStatus (code : Nat)
  | outcome (o : Outcome)
  | durationBucket (bucket : Nat)
deriving DecidableEq, Repr

/-- Per-field validation: `counts` components `≤ 256`, `httpStatus ≤ 599`. -/
def validField : Field → Bool
  | .platform _ => true
  | .backend _ => true
  | .counts a m s => decide (a ≤ 256) && decide (m ≤ 256) && decide (s ≤ 256)
  | .httpStatus n => decide (n ≤ 599)
  | .outcome _ => true
  | .durationBucket _ => true

/-- A diagnostic report. The proof fields are the invariants:
at most 16 fields, all valid, and `outcome` present as a field. -/
structure Report where
  level : Level
  code : DiagCode
  outcome : Outcome
  fields : List Field
  bounded : fields.length ≤ 16
  valid : fields.all validField = true
  outcomeInFields : Field.outcome outcome ∈ fields

/-- Smart constructor: `none` unless every invariant holds. -/
def mkReport (level : Level) (code : DiagCode) (outcome : Outcome)
    (fields : List Field) : Option Report :=
  if h : fields.length ≤ 16 ∧ fields.all validField = true ∧
        Field.outcome outcome ∈ fields then
    some ⟨level, code, outcome, fields, h.1, h.2.1, h.2.2⟩
  else
    none

/-- Retained reports (newest first, capped at 256) plus a sequence counter. -/
structure State where
  retained : List Report
  seq : Nat

/-- Empty initial state. -/
def initState : State := ⟨[], 0⟩

/-- Prepend the report, drop the oldest beyond 256, bump `seq`. -/
def submit (s : State) (r : Report) : State :=
  { retained := (r :: s.retained).take 256, seq := s.seq + 1 }

-- The sole string literals in this module live in these render matches.
def renderLevel : Level → String
  | .debug => "debug"
  | .info => "info"
  | .warn => "warn"
  | .error => "error"

def renderPlatform : Platform → String
  | .linux => "linux"
  | .macos => "macos"
  | .windows => "windows"

def renderBackend : Backend → String
  | .jobObject => "job_object"
  | .processGroup => "process_group"
  | .conpty => "conpty"
  | .pty => "pty"
  | .pipe => "pipe"

def renderOutcome : Outcome → String
  | .ok => "ok"
  | .heartbeatOk => "heartbeat_ok"
  | .heartbeatTransportFailed => "heartbeat_transport_failed"
  | .heartbeatRejected => "heartbeat_rejected"
  | .lockStale => "lock_stale"
  | .lockUnauthorized => "lock_unauthorized"
  | .lockBootstrapped => "lock_bootstrapped"
  | .lockSyncFailed => "lock_sync_failed"
  | .componentLoadFailed => "component_load_failed"
  | .componentReconciled => "component_reconciled"
  | .controlFrameRejected => "control_frame_rejected"
  | .executionStartFailed => "execution_start_failed"
  | .executionExited => "execution_exited"
  | .executionLost => "execution_lost"
  | .nodeShutdown => "node_shutdown"
  | .httpCompleted => "http_completed"
  | .transportFailed => "transport_failed"
  | .timedOut => "timed_out"
  | .cancelled => "cancelled"

def renderDiagCode : DiagCode → String
  | .heartbeat => "heartbeat"
  | .lockAuthority => "lock"
  | .componentLifecycle => "component"
  | .controlFrame => "control_frame"
  | .execution => "execution"
  | .nodeLifecycle => "node"
  | .http => "http"
  | .processSync => "process_sync"

def renderField : Field → String × String
  | .platform p => ("platform", renderPlatform p)
  | .backend b => ("backend", renderBackend b)
  | .counts a m s =>
      ("counts", toString a ++ "," ++ toString m ++ "," ++ toString s)
  | .httpStatus n => ("http_status", toString n)
  | .outcome o => ("outcome", renderOutcome o)
  | .durationBucket n => ("duration_bucket", toString n)

/-- Serialize by pattern match only: two header pairs, then field pairs. -/
def serialize (r : Report) : List (String × String) :=
  ("level", renderLevel r.level) :: ("code", renderDiagCode r.code) ::
    r.fields.map renderField

theorem validField_counts_iff {a m s : Nat} :
    validField (.counts a m s) = true ↔ a ≤ 256 ∧ m ≤ 256 ∧ s ≤ 256 := by
  simp [validField, and_assoc]

theorem validField_httpStatus_iff {n : Nat} :
    validField (.httpStatus n) = true ↔ n ≤ 599 := by
  simp [validField]

theorem report_counts_le {r : Report} {a m s : Nat}
    (h : Field.counts a m s ∈ r.fields) : a ≤ 256 ∧ m ≤ 256 ∧ s ≤ 256 := by
  have hv : validField (Field.counts a m s) = true :=
    List.all_eq_true.mp r.valid _ h
  exact validField_counts_iff.mp hv

theorem report_httpStatus_le {r : Report} {n : Nat}
    (h : Field.httpStatus n ∈ r.fields) : n ≤ 599 := by
  have hv : validField (Field.httpStatus n) = true :=
    List.all_eq_true.mp r.valid _ h
  exact validField_httpStatus_iff.mp hv

/-- At most 18 pairs: 2 headers + at most 16 fields. -/
theorem serialize_bounded (r : Report) : (serialize r).length ≤ 18 := by
  have hb := r.bounded
  simp [serialize]
  omega

/-- Every serialized pair is a field pair or one of the two fixed headers. -/
theorem serialize_fields_fixed {r : Report} {p : String × String}
    (hp : p ∈ serialize r) :
    (∃ f ∈ r.fields, p = renderField f) ∨
      p = ("level", renderLevel r.level) ∨
      p = ("code", renderDiagCode r.code) := by
  unfold serialize at hp
  rw [List.mem_cons] at hp
  rcases hp with rfl | hp
  · exact Or.inr (Or.inl rfl)
  rw [List.mem_cons] at hp
  rcases hp with rfl | hp
  · exact Or.inr (Or.inr rfl)
  obtain ⟨f, hfm, hfp⟩ := List.mem_map.mp hp
  exact Or.inl ⟨f, hfm, hfp.symm⟩

/-- No arbitrary keys: every key is from the fixed table. By construction
the values are renderings of closed enums or validated `Nat`s only. -/
theorem no_plaintext_in_diagnostics {r : Report} {p : String × String}
    (hp : p ∈ serialize r) :
    p.1 ∈ ["level", "code", "platform", "backend", "counts",
      "http_status", "outcome", "duration_bucket"] := by
  rcases serialize_fields_fixed hp with ⟨f, _, rfl⟩ | rfl | rfl
  · cases f <;> simp [renderField]
  · simp
  · simp

/-- The report outcome survives serialization as its field pair. -/
theorem serialize_outcome_mem (r : Report) :
    ("outcome", renderOutcome r.outcome) ∈ serialize r := by
  simp only [serialize, List.mem_cons, List.mem_map]
  exact Or.inr (Or.inr ⟨Field.outcome r.outcome, r.outcomeInFields, rfl⟩)

/-- The ring buffer never exceeds 256 retained reports after a submit. -/
theorem submit_preserves_bound (s : State) (r : Report) :
    (submit s r).retained.length ≤ 256 := by
  have h : (submit s r).retained = (r :: s.retained).take 256 := rfl
  rw [h]
  exact List.length_take_le _ _

/-- The sequence counter strictly increases on every submit. -/
theorem submit_seq_increases (s : State) (r : Report) :
    s.seq < (submit s r).seq := by
  have h : (submit s r).seq = s.seq + 1 := rfl
  omega

end Rc.DiagnosticsTypes
