/-
Circuit breaker for upstream calls (Node reconnect, release fetch).

Pure finite-state machine: `step : State → Policy → Event → State × Decision`.
`now` is an explicit `Time` (ms, `Rc.Time`); the pure core has no clock,
so the shim supplies the current instant on `callRequest`/`callFailure`.

States:
- `closed {failures}`: calls allowed. Each failure increments the
  consecutive-failure counter; reaching `threshold` opens the breaker.
  A success resets the counter to `0`.
- `open {until}`: calls rejected fast until `until`. The first request
  at or after `until` is admitted as the single half-open probe.
- `halfOpen {probeInFlight}`: at most one probe in flight. A probe
  success closes the breaker; a probe failure reopens it for a full
  cooldown.

Decision for `callSuccess`/`callFailure` is `allowCall`: those events
report the outcome of an already-admitted call, so there is nothing to
reject. Stale outcomes arriving while `open` (no call should be in
flight) are ignored and leave the state unchanged.

TODO proofs: none — all named obligations are proved below.

TODO (non-proof, unification):
- `halfOpen` rejection carries `retryAt = now`: no instant is known at
  which the in-flight probe will resolve, so callers must not spin on
  it; they should wait for the probe outcome / back off themselves.
- Breaker state is ephemeral caller-owned state; nothing here persists
  it across a Node/RC restart.
-/
import Rc.Effects

namespace Rc.CircuitBreaker

/-- Breaker state. -/
inductive State where
  | closed (failures : Nat)
  | open (openUntil : Time)
  | halfOpen (probeInFlight : Bool)
deriving DecidableEq, Repr

/-- Breaker policy. Positivity is carried as proof fields, so a
`Policy` value can never have a zero threshold or cooldown. -/
structure Policy where
  threshold : Nat
  cooldownMs : Nat
  threshold_pos : 0 < threshold
  cooldown_pos : 0 < cooldownMs

/-- Build a policy, rejecting a zero threshold or cooldown. -/
def mkPolicy (threshold cooldownMs : Nat) : Option Policy :=
  if h1 : 0 < threshold then
    if h2 : 0 < cooldownMs then
      some ⟨threshold, cooldownMs, h1, h2⟩
    else
      none
  else
    none

theorem mkPolicy_isSome_iff {threshold cooldownMs : Nat} :
    (mkPolicy threshold cooldownMs).isSome ↔ 0 < threshold ∧ 0 < cooldownMs := by
  unfold mkPolicy
  by_cases h1 : 0 < threshold <;> by_cases h2 : 0 < cooldownMs <;>
    simp [h1, h2]

/-- Events arriving at the breaker. `callRequest` asks permission
before an upstream call; `callSuccess`/`callFailure` report the
outcome of an admitted call at instant `now`. -/
inductive Event where
  | callRequest (now : Time)
  | callSuccess
  | callFailure (now : Time)
deriving DecidableEq, Repr

/-- Permission decision for an upstream call. `rejectFast` carries
the instant at which a retry may be admitted (for an in-flight
half-open probe there is no such known instant; see module TODO). -/
inductive Decision where
  | allowCall
  | rejectFast (retryAt : Time)
deriving DecidableEq, Repr

/-- Pure breaker transition. -/
def step : State → Policy → Event → State × Decision
  | .closed failures, _, .callRequest _ =>
      (.closed failures, .allowCall)
  | .closed _, _, .callSuccess =>
      (.closed 0, .allowCall)
  | .closed failures, policy, .callFailure now =>
      if failures + 1 ≥ policy.threshold then
        (.open (now + policy.cooldownMs), .allowCall)
      else
        (.closed (failures + 1), .allowCall)
  | .open openUntil, _, .callRequest now =>
      if now < openUntil then
        (.open openUntil, .rejectFast openUntil)
      else
        (.halfOpen true, .allowCall)
  | .open openUntil, _, .callSuccess =>
      (.open openUntil, .allowCall)
  | .open openUntil, _, .callFailure _ =>
      (.open openUntil, .allowCall)
  | .halfOpen probeInFlight, _, .callRequest now =>
      if probeInFlight then
        (.halfOpen true, .rejectFast now)
      else
        (.halfOpen true, .allowCall)
  | .halfOpen _, _, .callSuccess =>
      (.closed 0, .allowCall)
  | .halfOpen _, policy, .callFailure now =>
      (.open (now + policy.cooldownMs), .allowCall)

/-- While open and before `until`, a request is rejected fast at
`until` and the state is unchanged. -/
theorem open_rejects_before_until {policy : Policy} {openUntil now : Time}
    (h : now < openUntil) :
    step (.open openUntil) policy (.callRequest now) =
      (.open openUntil, .rejectFast openUntil) := by
  simp [step, h]

/-- Single-probe guarantee: while a half-open probe is in flight, a
second request is rejected and no second probe is admitted. -/
theorem halfOpen_single_probe {policy : Policy} {now : Time} :
    step (.halfOpen true) policy (.callRequest now) =
      (.halfOpen true, .rejectFast now) := by
  simp [step]

/-- A success while closed resets the consecutive-failure counter. -/
theorem closed_success_resets {policy : Policy} {failures : Nat} :
    step (.closed failures) policy .callSuccess =
      (.closed 0, .allowCall) := by
  simp [step]

/-- The failure that takes the counter to the threshold opens the
breaker until `now + cooldownMs`. -/
theorem threshold_opens {policy : Policy} {failures : Nat} {now : Time}
    (hfail : failures = policy.threshold - 1) :
    step (.closed failures) policy (.callFailure now) =
      (.open (now + policy.cooldownMs), .allowCall) := by
  have hge : failures + 1 ≥ policy.threshold := by
    have ht := policy.threshold_pos
    omega
  simp [step, hge]

/-- Once the cooldown has elapsed (`now ≥ openUntil`), the next request
is admitted as the half-open probe. -/
theorem cooldown_elapsed_allows_probe {policy : Policy} {openUntil now : Time}
    (h : now ≥ openUntil) :
    step (.open openUntil) policy (.callRequest now) =
      (.halfOpen true, .allowCall) := by
  have hnot : ¬ now < openUntil := Nat.not_lt.mpr h
  simp [step, hnot]

/-- A successful half-open probe closes the breaker with a reset
counter. -/
theorem after_probe_success_closed {policy : Policy} :
    step (.halfOpen true) policy .callSuccess =
      (.closed 0, .allowCall) := by
  simp [step]

/-- A failure below the threshold only increments the counter. -/
theorem closed_failure_below_threshold {policy : Policy} {failures : Nat}
    {now : Time} (h : failures + 1 < policy.threshold) :
    step (.closed failures) policy (.callFailure now) =
      (.closed (failures + 1), .allowCall) := by
  have hnot : ¬ failures + 1 ≥ policy.threshold := by omega
  simp [step, hnot]

/-- A failed half-open probe reopens the breaker for a full
cooldown from the failure instant. -/
theorem halfOpen_failure_reopens {policy : Policy} {now : Time} :
    step (.halfOpen true) policy (.callFailure now) =
      (.open (now + policy.cooldownMs), .allowCall) := by
  simp [step]

/-- While closed, requests are admitted and the counter is untouched. -/
theorem closed_request_allows {policy : Policy} {failures : Nat} {now : Time} :
    step (.closed failures) policy (.callRequest now) =
      (.closed failures, .allowCall) := by
  simp [step]

end Rc.CircuitBreaker
