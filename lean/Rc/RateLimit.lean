import Rc.Effects

/-!
Token-bucket rate limiter FSM (pure; `now` passed in, no clock effect).

Units: tokens are stored in milli-tokens (`tokensMilli ≤ capacity * 1000`,
the predicate `Inv`). `refillPerMs` is micro-tokens per ms (tokens/ms
×10^6), so `gainedMilli = elapsed * refillPerMs / 1000`, capped at capacity.
Micro- (not milli-) tokens per ms because minute-scale server limits are
below 1 milli-token/ms (30/min = 0.5 milli/ms) and would round to zero at
milli granularity; the sub-milli remainder of each refill is discarded
(TODO fractional carry below). Elapsed is the saturating `now - lastRefill`
and `lastRefill` never moves backward (`max`), so a backward clock adds
nothing (`backward_clock_noop`, under `Inv`).

`tryTake` refills at `now` first, then deducts exactly `cost * 1000` milli
iff affordable; on failure the bucket is exactly the refilled bucket
(`take_fail_unchanged_except_refill`). `tryTakeWhole` is cost 1.
`cost_le_capacity` is the single-take form of the burst bound: no single
admitted take exceeds `capacity`.

Policies are data only; keying buckets per IP/principal and evicting idle
ones are the shim/composition layer's job (cf. Go `ipRateLimiter.hits`).
- `qrStart` (30/min) and `oauthRegistration` (30/min) mirror
  `pkg/server/server.go`: `newIPRateLimiter(30, time.Minute)` for
  `qrStartLim`/`oauthRegLim` (used in `qr_routes.go`/`qr_enroll.go`).
  NOTE the Go limiter is a sliding-window log, not a token bucket: same
  sustained rate and burst capacity, different edge behavior (a token
  bucket refills continuously; a sliding window frees a slot exactly when
  its hit ages past the window).
- `loginAttempts` (5/min) is the design preset; no such limiter exists in
  the Go server today. Its micro/ms rate truncates 83.33…→83 (≈4.98/min).
`Policy.refillPerMs = limit * 10^6 / windowMs` (Nat division; `windowMs = 0`
yields 0 — callers must pass a positive window).

Theorems: `refill_preserves_inv`, `refill_never_exceeds_cap` (unconditional),
`refill_monotone_tokens`, `backward_clock_noop`, `refill_same_time`,
`take_only_if_enough`, `take_fail_unchanged_except_refill`,
`tryTake_preserves_inv`, `cost_le_capacity`, `mkBucket_*`, `wholeTokens_*`.
Axioms: standard Lean only (`propext`/`Quot.sound`/`Classical.choice` subset
via `#print axioms`); no `Rc.FFI` import, no new axioms, no `sorry`.

TODO proofs: sequence burst bound (sum of admitted costs over a step
sequence ≤ capacity + rate·elapsed); fractional-remainder carry across
refills (currently <1 milli-token discarded per refill).
TODO: per-key bucket map/eviction and wiring the presets to routes
(composition layer).
-/
namespace Rc.RateLimit

/-- One token bucket. `refillPerMs` is micro-tokens per ms (see module doc). -/
structure Bucket where
  capacity : Nat
  refillPerMs : Nat
  tokensMilli : Nat
  lastRefill : Time
deriving DecidableEq, Repr

/-- Stored milli-tokens never exceed a full bucket. -/
def Inv (b : Bucket) : Prop := b.tokensMilli ≤ b.capacity * 1000

/-- A sustained-rate policy: `limit` tokens per `windowMs` milliseconds. -/
structure Policy where
  limit : Nat
  windowMs : Nat
deriving DecidableEq, Repr

/-- Micro-tokens per ms (`limit * 10^6 / windowMs`, truncating). -/
def Policy.refillPerMs (p : Policy) : Nat := p.limit * 1000000 / p.windowMs

/-- 5/min login-attempt preset (no Go counterpart today; see module doc). -/
def loginAttempts : Policy := ⟨5, 60000⟩

/-- 30/min, mirroring Go `qrStartLim` in `pkg/server/server.go`. -/
def qrStart : Policy := ⟨30, 60000⟩

/-- 30/min, mirroring Go `oauthRegLim` in `pkg/server/server.go`. -/
def oauthRegistration : Policy := ⟨30, 60000⟩

/-- Fresh full bucket at `now`; `none` iff `capacity = 0`. -/
def mkBucket (capacity refillPerMs : Nat) (now : Time) : Option Bucket :=
  if capacity = 0 then none
  else some ⟨capacity, refillPerMs, capacity * 1000, now⟩

/-- A policy as a fresh full bucket at `now` (`none` iff `limit = 0`). -/
def Policy.mkBucket (p : Policy) (now : Time) : Option Bucket :=
  Rc.RateLimit.mkBucket p.limit p.refillPerMs now

/-- Whole tokens currently stored (milli-tokens ÷ 1000, truncating). -/
def wholeTokens (b : Bucket) : Nat := b.tokensMilli / 1000

/-- Advance the bucket to `now`: saturating elapsed, milli-token gain capped
at capacity; `lastRefill` moves to `max lastRefill now` (never backward). -/
def refill (b : Bucket) (now : Time) : Bucket :=
  let gainedMilli := (now - b.lastRefill) * b.refillPerMs / 1000
  { b with tokensMilli := min (b.capacity * 1000) (b.tokensMilli + gainedMilli),
           lastRefill := max b.lastRefill now }

/-- Refill at `now`, then deduct `cost` whole tokens iff affordable. -/
def tryTake (b : Bucket) (now : Time) (cost : Nat) : Bucket × Bool :=
  let r := refill b now
  if cost * 1000 ≤ r.tokensMilli then
    ({ r with tokensMilli := r.tokensMilli - cost * 1000 }, true)
  else
    (r, false)

/-- `tryTake` for exactly one token. -/
def tryTakeWhole (b : Bucket) (now : Time) : Bucket × Bool := tryTake b now 1

theorem mkBucket_zero (rate : Nat) (now : Time) : mkBucket 0 rate now = none := rfl

theorem mkBucket_pos {cap : Nat} (h : cap ≠ 0) (rate : Nat) (now : Time) :
    mkBucket cap rate now = some ⟨cap, rate, cap * 1000, now⟩ := by
  simp [mkBucket, h]

theorem mkBucket_inv {cap rate : Nat} {now : Time} {b : Bucket}
    (h : mkBucket cap rate now = some b) : Inv b := by
  by_cases hc : cap = 0
  · simp [mkBucket, hc] at h
  · rw [mkBucket_pos hc rate now] at h
    injection h with h'
    subst h'
    exact Nat.le_refl _

theorem refill_capacity (b : Bucket) (now : Time) :
    (refill b now).capacity = b.capacity := rfl

theorem refill_refillPerMs (b : Bucket) (now : Time) :
    (refill b now).refillPerMs = b.refillPerMs := rfl

theorem refill_lastRefill (b : Bucket) (now : Time) :
    (refill b now).lastRefill = max b.lastRefill now := rfl

theorem refill_lastRefill_ge (b : Bucket) (now : Time) :
    b.lastRefill ≤ (refill b now).lastRefill := Nat.le_max_left _ _

/-- Unconditional: a refill (even of a malformed bucket) lands ≤ capacity. -/
theorem refill_never_exceeds_cap (b : Bucket) (now : Time) :
    (refill b now).tokensMilli ≤ (refill b now).capacity * 1000 :=
  Nat.min_le_left _ _

theorem refill_preserves_inv (b : Bucket) (now : Time) (_hinv : Inv b) :
    Inv (refill b now) :=
  refill_never_exceeds_cap b now

theorem refill_monotone_tokens (b : Bucket) (now : Time) (hinv : Inv b) :
    b.tokensMilli ≤ (refill b now).tokensMilli := by
  have h : (refill b now).tokensMilli =
      min (b.capacity * 1000)
        (b.tokensMilli + (now - b.lastRefill) * b.refillPerMs / 1000) := rfl
  rw [h]
  exact Nat.le_min.mpr ⟨hinv, Nat.le_add_right _ _⟩

/-- Backward (or equal) clock: refill is the identity on `Inv` buckets.
Without `Inv` the cap `min` could shrink an over-full bucket, hence the hyp. -/
theorem backward_clock_noop (b : Bucket) (now : Time) (h : now ≤ b.lastRefill)
    (hinv : Inv b) : refill b now = b := by
  obtain ⟨cap, rate, toks, last⟩ := b
  have hinv' : toks ≤ cap * 1000 := hinv
  have hle : now ≤ last := h
  have hsub : now - last = 0 := Nat.sub_eq_zero_of_le hle
  have hmax : max last now = last := Nat.max_eq_left hle
  have hmin : min (cap * 1000) toks = toks := Nat.min_eq_right hinv'
  simp [refill, hsub, hmax, hmin]

theorem refill_same_time (b : Bucket) (now : Time) :
    refill (refill b now) now = refill b now := by
  apply backward_clock_noop
  · rw [refill_lastRefill]; exact Nat.le_max_right _ _
  · exact refill_never_exceeds_cap b now

/-- Admitted take: cost was affordable post-refill and exactly `cost*1000`
milli-tokens were deducted from the refilled bucket. -/
theorem take_only_if_enough {b : Bucket} {now : Time} {cost : Nat}
    (h : (tryTake b now cost).2 = true) :
    cost * 1000 ≤ (refill b now).tokensMilli ∧
    (tryTake b now cost).1.tokensMilli =
      (refill b now).tokensMilli - cost * 1000 := by
  by_cases hc : cost * 1000 ≤ (refill b now).tokensMilli
  · simp [tryTake, hc]
  · simp [tryTake, hc] at h

/-- Rejected take: the resulting bucket is exactly the refilled bucket. -/
theorem take_fail_unchanged_except_refill {b : Bucket} {now : Time} {cost : Nat}
    (h : (tryTake b now cost).2 = false) :
    (tryTake b now cost).1 = refill b now := by
  by_cases hc : cost * 1000 ≤ (refill b now).tokensMilli
  · simp [tryTake, hc] at h
  · simp [tryTake, hc]

theorem tryTake_capacity (b : Bucket) (now : Time) (cost : Nat) :
    (tryTake b now cost).1.capacity = b.capacity := by
  by_cases hc : cost * 1000 ≤ (refill b now).tokensMilli <;>
    simp [tryTake, hc, refill_capacity]

theorem tryTake_preserves_inv {b : Bucket} {now : Time} {cost : Nat}
    (hinv : Inv b) : Inv (tryTake b now cost).1 := by
  by_cases hc : cost * 1000 ≤ (refill b now).tokensMilli
  · have ht := take_only_if_enough (b := b) (now := now) (cost := cost)
      (by simp [tryTake, hc])
    have hcap := refill_never_exceeds_cap b now
    rw [refill_capacity] at hcap
    show (tryTake b now cost).1.tokensMilli ≤ (tryTake b now cost).1.capacity * 1000
    rw [tryTake_capacity, ht.2]
    omega
  · have hf : (tryTake b now cost).1 = refill b now :=
      take_fail_unchanged_except_refill (by simp [tryTake, hc])
    rw [hf]; exact refill_preserves_inv b now hinv

/-- Burst bound, single-take form: an admitted take costs ≤ capacity.
(Holds unconditionally: the refilled bucket never exceeds capacity.) -/
theorem cost_le_capacity {b : Bucket} {now : Time} {cost : Nat}
    (h : (tryTake b now cost).2 = true) : cost ≤ b.capacity := by
  have ht := take_only_if_enough h
  have hcap := refill_never_exceeds_cap b now
  rw [refill_capacity] at hcap
  omega

theorem tryTakeWhole_eq (b : Bucket) (now : Time) :
    tryTakeWhole b now = tryTake b now 1 := rfl

theorem tryTakeWhole_cost_le_capacity {b : Bucket} {now : Time}
    (h : (tryTakeWhole b now).2 = true) : 1 ≤ b.capacity :=
  cost_le_capacity h

theorem tryTake_zero_cost (b : Bucket) (now : Time) :
    tryTake b now 0 = (refill b now, true) := by
  simp [tryTake]

theorem wholeTokens_le_capacity {b : Bucket} (hinv : Inv b) :
    wholeTokens b ≤ b.capacity := by
  have hinv' : b.tokensMilli ≤ b.capacity * 1000 := hinv
  unfold wholeTokens
  omega

-- Preset rates (micro-tokens per ms; see module doc for the Go mapping).
example : qrStart.refillPerMs = 500 := rfl
example : oauthRegistration.refillPerMs = 500 := rfl
example : loginAttempts.refillPerMs = 83 := rfl

-- 30/min bucket, empty at t=0: after 2s it holds exactly 1 token.
example : (refill ⟨30, 500, 0, 0⟩ 2000).tokensMilli = 1000 := rfl

-- Full 5-bucket cannot pay 6 at the same instant; backwards clock is a noop.
example : tryTake ⟨5, 83, 5000, 0⟩ 0 6 = (⟨5, 83, 5000, 0⟩, false) := rfl
example : refill ⟨5, 83, 4000, 100⟩ 50 = ⟨5, 83, 4000, 100⟩ := rfl

end Rc.RateLimit
