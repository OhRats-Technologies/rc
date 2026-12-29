import Rc.Effects

/-!
Bounded retry/backoff policy, replacing retry-forever transport loops
(e.g. the unbounded 404/401/transport retry noted in `Rc.NodeLifecycle`).

A `Policy` is only constructed through `mkPolicy`, which validates
`baseMs > 0`, `baseMs ≤ capMs`, `factor ≥ 1`, `1 ≤ maxAttempts ≤ 20`, and
`capMs ≤ 2^62`. The last bound is the UInt64-refinement headroom: Lean
`Nat` is unbounded, so the IO/FFI layer converting delays/deadlines to
`UInt64` milliseconds must additionally keep `now`/`nextAt` in range (or
saturate) so `now + delay` cannot overflow — see TODOs below. Pure
functions here are total on arbitrary `Nat`s regardless.

Attempt counting (0-based): `delayMs p 0 = baseMs` (for validated `p`);
`RetryState.attempt` is the 0-based index of the attempt that just ran.
A transient failure at `attempt < maxAttempts` schedules the next attempt
at `attempt + 1` after `delayMs p attempt`; a transient failure at
`attempt ≥ maxAttempts` is terminal. So `maxAttempts` bounds retries
after the first attempt (`maxAttempts + 1` attempts in total), matching
`shouldRetry p attemptsUsed := attemptsUsed < maxAttempts`.

Composition contract (shim/IO layer, not this pure core):
- `jitter` in `attemptFailed` is sampled by the caller from an FFI random
  source and SHOULD satisfy `jitter < baseMs`; the cap theorem
  (`jittered_le_cap`) holds for any `jitter` because of the outer `min`.
- `OutcomeClass.revoked` means an *authenticated* revocation (410
  tombstone verified by the shim, cf. `Rc.NodeLifecycle` `erasedState`):
  done immediately, never retried. An unauthenticated 410 must not be
  fed as `.revoked`. `.permanent` likewise never retries.
- `tick` is a state no-op: when `isDue` holds the shim fires the next
  attempt; this module only decides scheduling/termination.
- The only emitted effect is `armTimer nextAt` on a transient retry.

TODO proofs: reachable-state invariant and liveness by induction over
step sequences (non-done ⇒ `attempt ≤ maxAttempts`; repeated transient
failure eventually reaches `done`); `terminals stay terminal` is proved
single-step (`done_terminal`) only.
TODO (shim): FFI jitter range/uniformity; UInt64 refinement above
(`now`, `nextAt`, sums); mapping transport outcomes to `OutcomeClass`.
-/
namespace Rc.RetryPolicy

structure Policy where
  baseMs : Nat
  capMs : Nat
  maxAttempts : Nat
  factor : Nat
deriving DecidableEq, Repr

/-- Validation bounds for `mkPolicy`. `capMs ≤ 2^62` leaves headroom for
the `UInt64` deadline refinement at the IO layer (see header). -/
def validParams (baseMs capMs maxAttempts factor : Nat) : Prop :=
  0 < baseMs ∧ baseMs ≤ capMs ∧ 1 ≤ factor ∧
  1 ≤ maxAttempts ∧ maxAttempts ≤ 20 ∧ capMs ≤ 2 ^ 62

instance (baseMs capMs maxAttempts factor : Nat) :
    Decidable (validParams baseMs capMs maxAttempts factor) := by
  unfold validParams
  infer_instance

/-- Validated policy constructor; `none` on any bound violation. -/
def mkPolicy (baseMs capMs maxAttempts factor : Nat) : Option Policy :=
  if validParams baseMs capMs maxAttempts factor then
    some ⟨baseMs, capMs, maxAttempts, factor⟩
  else
    none

/-- Exponential backoff, 0-based `attempt`, capped: `min cap (base * factor^attempt)`. -/
def delayMs (p : Policy) (attempt : Nat) : Nat :=
  min p.capMs (p.baseMs * p.factor ^ attempt)

/-- `attemptsUsed < maxAttempts`, by definition. -/
def shouldRetry (p : Policy) (attemptsUsed : Nat) : Bool :=
  decide (attemptsUsed < p.maxAttempts)

/-- Capped delay plus caller-supplied jitter (IO layer samples it, `< baseMs`). -/
def nextDelayWithJitter (p : Policy) (attempt jitter : Nat) : Nat :=
  min p.capMs (delayMs p attempt + jitter)

inductive OutcomeClass where
  | transient -- retryable (transport error, 404/401, …): back off, bounded
  | permanent -- never retry
  | revoked -- authenticated 410 tombstone: never retry (NodeLifecycle erase)
deriving DecidableEq, Repr

structure RetryState where
  attempt : Nat
  nextAt : Time
  done : Bool
deriving DecidableEq, Repr

inductive Event where
  | attemptFailed (now : Time) (outcome : OutcomeClass) (jitter : Nat)
  | attemptSucceeded
  | tick (now : Time)
deriving DecidableEq, Repr

/-- The next attempt is due at `now` and the machine is not done. -/
def isDue (s : RetryState) (now : Time) : Bool :=
  !s.done && decide (s.nextAt ≤ now)

/-- One retry step. Transient failure below the bound arms a timer at
`now + jittered delay` and increments `attempt`; every other outcome —
transient at/over the bound, permanent, revoked, success — is terminal
(`done := true`, `attempt`/`nextAt` unchanged). `tick` never changes
state; a `done` state is absorbing. -/
def step (p : Policy) (s : RetryState) : Event → RetryState × List Rc.Effect
  | .attemptFailed now outcome jitter =>
      if s.done then
        (s, [])
      else
        match outcome with
        | .permanent => ({ s with done := true }, [])
        | .revoked => ({ s with done := true }, [])
        | .transient =>
            if s.attempt < p.maxAttempts then
              (⟨s.attempt + 1, now + nextDelayWithJitter p s.attempt jitter, false⟩,
                [Rc.Effect.armTimer (now + nextDelayWithJitter p s.attempt jitter)])
            else
              ({ s with done := true }, [])
  | .attemptSucceeded =>
      if s.done then (s, []) else ({ s with done := true }, [])
  | .tick _ => (s, [])

/-! ### Theorems -/

theorem mkPolicy_some {baseMs capMs maxAttempts factor : Nat}
    (h : validParams baseMs capMs maxAttempts factor) :
    mkPolicy baseMs capMs maxAttempts factor = some ⟨baseMs, capMs, maxAttempts, factor⟩ := by
  simp [mkPolicy, h]

theorem mkPolicy_none_of_invalid {baseMs capMs maxAttempts factor : Nat}
    (h : ¬ validParams baseMs capMs maxAttempts factor) :
    mkPolicy baseMs capMs maxAttempts factor = none := by
  simp [mkPolicy, h]

theorem mkPolicy_spec {baseMs capMs maxAttempts factor : Nat} {p : Policy}
    (h : mkPolicy baseMs capMs maxAttempts factor = some p) :
    p = ⟨baseMs, capMs, maxAttempts, factor⟩ ∧
      validParams baseMs capMs maxAttempts factor := by
  by_cases hv : validParams baseMs capMs maxAttempts factor
  · simp [mkPolicy, hv] at h
    exact ⟨h.symm, hv⟩
  · simp [mkPolicy, hv] at h

theorem delay_le_cap (p : Policy) (attempt : Nat) :
    delayMs p attempt ≤ p.capMs :=
  Nat.min_le_left _ _

theorem jittered_le_cap (p : Policy) (attempt jitter : Nat) :
    nextDelayWithJitter p attempt jitter ≤ p.capMs :=
  Nat.min_le_left _ _

theorem jittered_zero_eq_delay (p : Policy) (attempt : Nat) :
    nextDelayWithJitter p attempt 0 = delayMs p attempt := by
  have hc := delay_le_cap p attempt
  unfold nextDelayWithJitter
  omega

/-- 0-based: attempt 0 waits exactly `baseMs` (needs `baseMs ≤ capMs`). -/
theorem delay_zero_eq_base (p : Policy) (h : p.baseMs ≤ p.capMs) :
    delayMs p 0 = p.baseMs := by
  simp [delayMs, h]

/-- Backoff is non-decreasing in `attempt` when `factor ≥ 1`. -/
theorem delay_monotone (p : Policy) (hf : 1 ≤ p.factor) {a b : Nat} (h : a ≤ b) :
    delayMs p a ≤ delayMs p b := by
  unfold delayMs
  have hpow : p.factor ^ a ≤ p.factor ^ b :=
    Nat.pow_le_pow_right (by omega) h
  have hmul : p.baseMs * p.factor ^ a ≤ p.baseMs * p.factor ^ b :=
    Nat.mul_le_mul (Nat.le_refl _) hpow
  omega

theorem shouldRetry_true_of_lt (p : Policy) {attemptsUsed : Nat}
    (h : attemptsUsed < p.maxAttempts) :
    shouldRetry p attemptsUsed = true := by
  simp [shouldRetry, h]

theorem shouldRetry_false_of_ge (p : Policy) {attemptsUsed : Nat}
    (h : p.maxAttempts ≤ attemptsUsed) :
    shouldRetry p attemptsUsed = false := by
  simp [shouldRetry, show ¬ attemptsUsed < p.maxAttempts by omega]

theorem tick_noop (p : Policy) (s : RetryState) (now : Time) :
    step p s (.tick now) = (s, []) :=
  rfl

theorem not_due_before_nextAt {s : RetryState} {now : Time} (h : now < s.nextAt) :
    isDue s now = false := by
  have hle : decide (s.nextAt ≤ now) = false :=
    decide_eq_false_iff_not.mpr (Nat.not_le.mpr h)
  simp [isDue, hle]

theorem due_at_nextAt {s : RetryState} (hd : s.done = false) :
    isDue s s.nextAt = true := by
  simp [isDue, hd]

theorem attemptSucceeded_terminal (p : Policy) (s : RetryState) :
    (step p s .attemptSucceeded).1.done = true ∧
    (step p s .attemptSucceeded).1.attempt = s.attempt ∧
    (step p s .attemptSucceeded).1.nextAt = s.nextAt ∧
    (step p s .attemptSucceeded).2 = [] := by
  cases hd : s.done <;> simp [step, hd]

/-- Permanent and revoked outcomes never retry: terminal immediately,
`attempt`/`nextAt` untouched, no timer armed. -/
theorem permanent_never_retries (p : Policy) (s : RetryState) (now jitter : Nat)
    {outcome : OutcomeClass} (h : outcome = .permanent ∨ outcome = .revoked) :
    (step p s (.attemptFailed now outcome jitter)).1.done = true ∧
    (step p s (.attemptFailed now outcome jitter)).1.attempt = s.attempt ∧
    (step p s (.attemptFailed now outcome jitter)).1.nextAt = s.nextAt ∧
    (step p s (.attemptFailed now outcome jitter)).2 = [] := by
  rcases h with rfl | rfl <;> cases hd : s.done <;> simp [step, hd]

theorem transient_retries_of_lt (p : Policy) (s : RetryState) (now jitter : Nat)
    (hd : s.done = false) (hlt : s.attempt < p.maxAttempts) :
    step p s (.attemptFailed now .transient jitter) =
      (⟨s.attempt + 1, now + nextDelayWithJitter p s.attempt jitter, false⟩,
        [Rc.Effect.armTimer (now + nextDelayWithJitter p s.attempt jitter)]) := by
  simp [step, hd, hlt]

/-- A scheduled retry never lands past `now + capMs` (jitter included). -/
theorem transient_nextAt_le (p : Policy) (s : RetryState) (now jitter : Nat)
    (hd : s.done = false) (hlt : s.attempt < p.maxAttempts) :
    (step p s (.attemptFailed now .transient jitter)).1.nextAt ≤ now + p.capMs := by
  rw [transient_retries_of_lt p s now jitter hd hlt]
  exact Nat.add_le_add_left (jittered_le_cap p s.attempt jitter) now

/-- Bounded: at/over `maxAttempts`, `shouldRetry` is false and a transient
failure is terminal with `attempt` unchanged and no timer armed. -/
theorem retry_bounded (p : Policy) (s : RetryState) (now jitter : Nat)
    (h : p.maxAttempts ≤ s.attempt) :
    shouldRetry p s.attempt = false ∧
    (step p s (.attemptFailed now .transient jitter)).1.done = true ∧
    (step p s (.attemptFailed now .transient jitter)).1.attempt = s.attempt ∧
    (step p s (.attemptFailed now .transient jitter)).2 = [] := by
  have hnot : ¬ s.attempt < p.maxAttempts := by omega
  refine ⟨shouldRetry_false_of_ge p h, ?_, ?_, ?_⟩ <;>
    cases hd : s.done <;> simp [step, hd, hnot]

/-- A `done` state is absorbing for every event. -/
theorem done_terminal (p : Policy) (s : RetryState) (hd : s.done = true) (ev : Event) :
    (step p s ev).1.done = true ∧
    (step p s ev).1.attempt = s.attempt ∧
    (step p s ev).1.nextAt = s.nextAt ∧
    (step p s ev).2 = [] := by
  cases ev <;> simp [step, hd]

end Rc.RetryPolicy
