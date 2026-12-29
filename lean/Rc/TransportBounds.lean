import Rc.ProtocolFrames

/-!
Connection-level transport bounds (`Rc.TransportBounds`): the socket/shim boundary
state machine fixing three scouted holes: (1) slow-loris — a peer dripping fragments
under every size cap could hold one assembly open forever; here the first fragment
stamps `pendingSince`, it never moves while pending, and every `Tick`/`FrameReceived`
rechecks `elapsed > assemblyDeadlineMs` and closes, regardless of keepalive/pings;
(2) pre-decoder allocation — `FrameReceived.size` is the raw frame size *before*
decode, capped against `ProtocolFrames.WireLimit` (49152) before the decoder sees
bytes; (3) no idle deadline — Go's keepalive was optional (`0` = none), while
`mkState` rejects `idleTimeoutMs = 0` (direct literals bypass it; the theorems do
not silently assume `0 < idleTimeoutMs`).

Shim contract (normative): the read callback returns at most `WireLimit` (49152)
bytes per raw frame and must never size an allocation from a peer-announced length
beyond that cap; an actually-larger frame is delivered as `FrameReceived` with its
true raw size (or `Closed`) so `step` closes fail-closed — never truncate-and-decode.
Per-frame deadline reassembly regardless of keepalive announcement: arm timers from
`pendingSince + assemblyDeadlineMs` and `lastActivity + idleTimeoutMs`, deliver
`Tick(now)` then even with no traffic, and recheck on every frame as `step` does.
`step` emits no `Effect` (no socket-close in the closed vocabulary): `closed = true`
in the returned state is the instruction — the shim closes the socket, discards the
partial assembly, and stops feeding events (except a confirming `Closed`). Any
accepted frame is peer activity (`lastActivity := now`) but never moves `pendingSince`.

Clock: plain `Nat` ms. `elapsed now base = if base ≤ now then now - base else 0`: a
backward jump reads as elapsed `0`, so no timeout fires on that step (the timeout
theorems are stated via `elapsed`). The shim should feed a monotonic clock.

TODO proofs (not faked): run-level pending bound over an event list (single-step
`pending_bounded_time` proved; folding via `Rc.Step.runEvents` is composition work);
Tick-delivery liveness, shim-reported-size fidelity, monotonic-clock mapping, and
`UInt64` wrap refinement (shim obligations, outside the pure core).
Axiom deps: standard Lean axioms only; no `Rc.FFI` axiom is used.
-/

namespace Rc.TransportBounds

/-- Maximum fragments in one pending message; the 129th closes. The decoder's
`MessageLimit` separately bounds total pending bytes. -/
def MaxFrag : Nat := 128

/-- Bounds state. `pendingSince` stamps the first fragment of the in-progress
message (`none` between messages). -/
structure State where
  pendingSince : Option Rc.Time
  fragCount : Nat
  lastActivity : Rc.Time
  closed : Bool
  idleTimeoutMs : Nat
  assemblyDeadlineMs : Nat
deriving DecidableEq, Repr

/-- Sanctioned constructor: `idleTimeoutMs = 0` (Go's "no keepalive") is
unrepresentable; supply a positive finite deadline or do not construct. -/
def mkState (now idleTimeoutMs assemblyDeadlineMs : Nat) (_h : 0 < idleTimeoutMs) : State where
  pendingSince := none
  fragCount := 0
  lastActivity := now
  closed := false
  idleTimeoutMs := idleTimeoutMs
  assemblyDeadlineMs := assemblyDeadlineMs

/-- Option constructor for unchecked durations: `none` iff `idleTimeoutMs = 0`. -/
def mkStateOpt (now idleTimeoutMs assemblyDeadlineMs : Nat) : Option State :=
  if h : 0 < idleTimeoutMs then some (mkState now idleTimeoutMs assemblyDeadlineMs h) else none

theorem mkStateOpt_idle_zero (now assemblyDeadlineMs : Nat) :
    mkStateOpt now 0 assemblyDeadlineMs = none := by simp [mkStateOpt]

theorem mkState_idle_pos (now idleTimeoutMs assemblyDeadlineMs : Nat) (h : 0 < idleTimeoutMs) :
    0 < (mkState now idleTimeoutMs assemblyDeadlineMs h).idleTimeoutMs ∧
      (mkState now idleTimeoutMs assemblyDeadlineMs h).pendingSince = none ∧
        (mkState now idleTimeoutMs assemblyDeadlineMs h).closed = false :=
  ⟨h, rfl, rfl⟩

theorem mkStateOpt_pos (now idleTimeoutMs assemblyDeadlineMs : Nat) (h : 0 < idleTimeoutMs) :
    ∃ s, mkStateOpt now idleTimeoutMs assemblyDeadlineMs = some s ∧ 0 < s.idleTimeoutMs := by
  simp [mkStateOpt, h, mkState]

/-- Socket/shim-boundary events; `frameReceived.size` is raw bytes before decode. -/
inductive Event where
  | frameReceived (now : Rc.Time) (size : Nat)
  | tick (now : Rc.Time)
  | messageCompleted (now : Rc.Time)
  | closed
deriving DecidableEq, Repr

/-- Guarded elapsed: a backward jump (`now < base`) reads as `0`. -/
def elapsed (now base : Rc.Time) : Nat :=
  if base ≤ now then now - base else 0

theorem elapsed_of_le {now base : Rc.Time} (h : base ≤ now) :
    elapsed now base = now - base := by simp [elapsed, h]

theorem elapsed_of_lt {now base : Rc.Time} (h : now < base) :
    elapsed now base = 0 := by simp [elapsed, Nat.not_le.mpr h]

/-- Guarded elapsed equals saturating `Nat` subtraction; the guard makes the
backward-clock case explicit at use sites. -/
theorem elapsed_eq_sub (now base : Rc.Time) : elapsed now base = now - base := by
  by_cases h : base ≤ now
  · simp [elapsed, h]
  · have hlt : now < base := Nat.lt_of_not_ge h
    simp [elapsed, h, Nat.sub_eq_zero_of_le (Nat.le_of_lt hlt)]

/-- Assembly deadline passed: a message has been pending too long. -/
def assemblyExpired (s : State) (now : Rc.Time) : Bool :=
  match s.pendingSince with
  | none => false
  | some t0 => decide (s.assemblyDeadlineMs < elapsed now t0)

/-- Idle deadline passed: no peer activity within `idleTimeoutMs`. -/
def idleExpired (s : State) (now : Rc.Time) : Bool :=
  decide (s.idleTimeoutMs < elapsed now s.lastActivity)

/-- Either deadline passed at `now`. -/
def timedOut (s : State) (now : Rc.Time) : Bool :=
  assemblyExpired s now || idleExpired s now

theorem assemblyExpired_of_gt {s : State} {now t0 : Rc.Time} (hp : s.pendingSince = some t0)
    (h : s.assemblyDeadlineMs < elapsed now t0) : assemblyExpired s now = true := by
  simp [assemblyExpired, hp, h]

theorem idleExpired_of_gt {s : State} {now : Rc.Time}
    (h : s.idleTimeoutMs < elapsed now s.lastActivity) : idleExpired s now = true := by
  simp [idleExpired, h]

theorem assemblyExpired_of_backward {s : State} {now t0 : Rc.Time}
    (hp : s.pendingSince = some t0) (h : now < t0) : assemblyExpired s now = false := by
  simp [assemblyExpired, hp, elapsed_of_lt h]

theorem idleExpired_of_backward {s : State} {now : Rc.Time} (h : now < s.lastActivity) :
    idleExpired s now = false := by
  simp [idleExpired, elapsed_of_lt h]

/-- Fail-closed transition: only `closed` flips; the shim acts on it. -/
def close (s : State) : State := { s with closed := true }

/-- Accept an in-bounds frame: stamp `pendingSince` iff unset (never move it),
bump the fragment count, record activity. -/
def acceptFrame (s : State) (now : Rc.Time) : State :=
  { s with pendingSince := s.pendingSince.or (some now), fragCount := s.fragCount + 1, lastActivity := now }

/-- Complete a message: reset the assembly and stamp activity. -/
def completeMessage (s : State) (now : Rc.Time) : State :=
  { s with pendingSince := none, fragCount := 0, lastActivity := now }

/-- Pure transition; closed is terminal, checked first in every arm. Frame:
oversize (`size > WireLimit`), then timeout (against the *old* stamps, before
refresh), then fragment count, else accept. Tick: close iff timed out, else
unchanged (a tick is not peer activity). Completion: close iff already timed
out (a late/spurious completion must not resurrect), else reset. -/
def stepState (s : State) : Event → State
  | .frameReceived now size =>
      if s.closed then s
      else if ProtocolFrames.WireLimit < size then close s
      else if timedOut s now then close s
      else if MaxFrag < s.fragCount + 1 then close s
      else acceptFrame s now
  | .tick now =>
      if s.closed then s
      else if timedOut s now then close s else s
  | .messageCompleted now =>
      if s.closed then s
      else if timedOut s now then close s else completeMessage s now
  | .closed =>
      if s.closed then s else close s

/-- Swarm-contract step. Always `[]`: `closed = true` signals the shim. -/
def step (s : State) (e : Event) : State × List Rc.Effect :=
  (stepState s e, [])

/-- Closed is terminal: every event returns the state unchanged. -/
theorem closed_terminal {s : State} (hc : s.closed = true) (e : Event) :
    step s e = (s, []) := by
  cases e <;> simp [step, stepState, hc]

/-- Oversize raw frame closes fail-closed, before decode. -/
theorem oversize_closes {s : State} {now : Rc.Time} {size : Nat}
    (h : ProtocolFrames.WireLimit < size) :
    (step s (.frameReceived now size)).1.closed = true := by
  by_cases hc : s.closed = true
  · simp [step, stepState, hc]
  · simp [step, stepState, hc, h, close]

/-- Single-step pending bound: pending since `t0`, a tick after the assembly
deadline (guarded `elapsed`) closes; already-closed states stay closed. -/
theorem pending_bounded_time {s : State} {t0 now : Rc.Time} (hp : s.pendingSince = some t0)
    (hdead : s.assemblyDeadlineMs < elapsed now t0) :
    (step s (.tick now)).1.closed = true := by
  have ht : timedOut s now = true := by simp [timedOut, assemblyExpired_of_gt hp hdead]
  by_cases hc : s.closed = true
  · simp [step, stepState, hc]
  · simp [step, stepState, hc, ht, close]

/-- `pending_bounded_time` with raw saturating subtraction. -/
theorem pending_bounded_time_sub {s : State} {t0 now : Rc.Time} (hp : s.pendingSince = some t0)
    (hdead : s.assemblyDeadlineMs < now - t0) : (step s (.tick now)).1.closed = true :=
  pending_bounded_time hp (by rwa [elapsed_eq_sub])

/-- Idle bound on tick via guarded `elapsed` (backward clock ⇒ vacuous). -/
theorem idle_closes {s : State} {now : Rc.Time}
    (h : s.idleTimeoutMs < elapsed now s.lastActivity) :
    (step s (.tick now)).1.closed = true := by
  have ht : timedOut s now = true := by simp [timedOut, idleExpired_of_gt h]
  by_cases hc : s.closed = true
  · simp [step, stepState, hc]
  · simp [step, stepState, hc, ht, close]

/-- Assembly deadline rechecked on frame arrival: a late frame closes. -/
theorem frame_after_assembly_deadline_closes {s : State} {t0 now : Rc.Time} {size : Nat}
    (hp : s.pendingSince = some t0) (hdead : s.assemblyDeadlineMs < elapsed now t0) :
    (step s (.frameReceived now size)).1.closed = true := by
  have ht : timedOut s now = true := by simp [timedOut, assemblyExpired_of_gt hp hdead]
  by_cases hc : s.closed = true
  · simp [step, stepState, hc]
  · by_cases hsize : ProtocolFrames.WireLimit < size
    · simp [step, stepState, hc, hsize, close]
    · simp [step, stepState, hc, hsize, ht, close]

/-- A frame within size/deadline bounds but one past `MaxFrag` closes. -/
theorem fragcount_exceed_closes {s : State} {now : Rc.Time} {size : Nat}
    (hc : s.closed = false) (hsize : size ≤ ProtocolFrames.WireLimit)
    (ht : timedOut s now = false) (hf : MaxFrag < s.fragCount + 1) :
    (step s (.frameReceived now size)).1.closed = true := by
  have hnot : ¬ ProtocolFrames.WireLimit < size := by omega
  simp [step, stepState, hc, hnot, ht, hf, close]

/-- Accept path: in-bounds frame on a live, in-deadline connection stamps
`pendingSince` iff unset, increments fragments, records activity, no close. -/
theorem frameReceived_accepted {s : State} {now : Rc.Time} {size : Nat}
    (hc : s.closed = false) (hsize : size ≤ ProtocolFrames.WireLimit)
    (ht : timedOut s now = false) (hf : ¬ MaxFrag < s.fragCount + 1) :
    (step s (.frameReceived now size)).1.closed = false ∧
      (step s (.frameReceived now size)).1.pendingSince = s.pendingSince.or (some now) ∧
        (step s (.frameReceived now size)).1.fragCount = s.fragCount + 1 ∧
          (step s (.frameReceived now size)).1.lastActivity = now := by
  have hnot : ¬ ProtocolFrames.WireLimit < size := by omega
  simp [step, stepState, hc, hnot, ht, hf, acceptFrame]

/-- Boundary: exactly `WireLimit` bytes is accepted, not oversize. -/
theorem frame_at_limit_accepted {s : State} {now : Rc.Time}
    (hc : s.closed = false) (ht : timedOut s now = false) (hf : ¬ MaxFrag < s.fragCount + 1) :
    (step s (.frameReceived now ProtocolFrames.WireLimit)).1.closed = false :=
  (frameReceived_accepted hc (Nat.le_refl _) ht hf).1

/-- First fragment of a message stamps `pendingSince := now`. -/
theorem first_frame_sets_pending {s : State} {now : Rc.Time} {size : Nat}
    (hc : s.closed = false) (hsize : size ≤ ProtocolFrames.WireLimit)
    (ht : timedOut s now = false) (hf : ¬ MaxFrag < s.fragCount + 1)
    (hp : s.pendingSince = none) :
    (step s (.frameReceived now size)).1.pendingSince = some now := by
  have h := (frameReceived_accepted hc hsize ht hf).2.1
  rwa [hp] at h

/-- Completion within both deadlines resets assembly and stamps activity. -/
theorem messageCompleted_resets {s : State} {now : Rc.Time}
    (hc : s.closed = false) (ht : timedOut s now = false) :
    (step s (.messageCompleted now)).1.pendingSince = none ∧
      (step s (.messageCompleted now)).1.fragCount = 0 ∧
        (step s (.messageCompleted now)).1.lastActivity = now ∧
          (step s (.messageCompleted now)).1.closed = false := by
  simp [step, stepState, hc, ht, completeMessage]

theorem fragcount_resets_on_complete {s : State} {now : Rc.Time}
    (hc : s.closed = false) (ht : timedOut s now = false) :
    (step s (.messageCompleted now)).1.fragCount = 0 :=
  (messageCompleted_resets hc ht).2.1

/-- A tick inside both deadlines changes nothing. -/
theorem tick_within_bounds_unchanged {s : State} {now : Rc.Time}
    (hc : s.closed = false) (ht : timedOut s now = false) :
    step s (.tick now) = (s, []) := by
  simp [step, stepState, hc, ht]

/-- The shim/peer `Closed` event closes from any live state. -/
theorem closed_event_closes {s : State} : (step s .closed).1.closed = true := by
  by_cases hc : s.closed = true
  · simp [step, stepState, hc]
  · simp [step, stepState, hc, close]

end Rc.TransportBounds
