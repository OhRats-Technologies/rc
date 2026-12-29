import Rc.FFI
import Rc.Effects

/-!
# Generic quota / capacity counters (`Rc.Quota`)

A `Quota` carries its invariant `used ≤ limit` as a field (`leProof`), so
no operation can produce `used > limit`: every branch transports an
existing proof or builds one with `omega`. Operations are total:

- `tryAcquire`: take one unit; `true` iff taken (`used < limit`), else
  quota unchanged and `false`.
- `acquireN`: take `n` atomically; `some` iff `used + n ≤ limit`
  (`acquireN_exact`, `acquireN_limit`, `acquireN_isSome_iff`).
- `release`: give one unit back, floored at zero (`release_floor`).

Multi-quota state is an association list `Counters` of named quotas;
`acquireNamed` / `releaseNamed` act on the first entry with the given
name (later duplicates shadowed). `AllWithin` is the list invariant
`∀ e ∈ cs, e.2.used ≤ e.2.limit`; `named_inv` proves both named
operations preserve it, by cases on whether the head entry is the named
one. `lookupQuota_acquireNamed` / `lookupQuota_releaseNamed` state the
named operations as `Option.map` over the lookup result.

Presets (data, from audits of the Go constants): `apiKeysPerUser = 10`,
`maxPendingImages = 8`. The QR-start-per-minute limit is a time-window
rate, not a capacity counter, and belongs to a `RateLimit` module.

TODO proofs: none — every theorem below is proved.

TODO (non-proof, composition/shim):
- Wire `Counters` into a composition-layer `step`; this module emits no
  `Effect` — admission results are returned to the caller.
- Name uniqueness is the caller's discipline; semantics are first-match.
- POLICY-DECISION-NEEDED: `concurrentProcessesPerDevice`. Go imposes no
  concurrent-process limit today. In `Quota` semantics `limit = 0`
  admits nothing, so the explicit in-core choice is the `unlimitedLimit`
  sentinel (`unlimitedQuota`), not 0. If an external "0 = unlimited"
  config convention is ever adopted, the shim must translate it to
  `unlimitedQuota` before entering the core. Revisit if a real cap is
  ever imposed.
-/

namespace Rc.Quota

/-- A capacity counter; the invariant is a field, not a side condition. -/
structure Quota where
  limit : Nat
  used : Nat
  leProof : used ≤ limit

/-- A fresh quota with nothing used. -/
def mkQuota (limit : Nat) : Quota :=
  ⟨limit, 0, by omega⟩

@[simp] theorem mkQuota_limit (limit : Nat) : (mkQuota limit).limit = limit := rfl
@[simp] theorem mkQuota_used (limit : Nat) : (mkQuota limit).used = 0 := rfl

/-! ## Single-unit operations -/

/-- Take one unit if any capacity remains; at the limit, unchanged. -/
def tryAcquire (q : Quota) : Quota × Bool :=
  if h : q.used < q.limit then
    (⟨q.limit, q.used + 1, by omega⟩, true)
  else
    (q, false)

/-- Give one unit back, saturating at zero. -/
def release (q : Quota) : Quota :=
  if h : q.used = 0 then q
  else ⟨q.limit, q.used - 1, by have hle := q.leProof; omega⟩

/-- Take `n` units atomically; the branch proof is transported. -/
def acquireN (q : Quota) (n : Nat) : Option Quota :=
  if h : q.used + n ≤ q.limit then some ⟨q.limit, q.used + n, h⟩
  else none

/-- Units still available (exact, since `used ≤ limit`). -/
def available (q : Quota) : Nat :=
  q.limit - q.used

/-! ## Single-quota theorems -/

/-- The invariant is the `leProof` field, preserved by construction. -/
theorem quota_inv_preserved_acquire (q : Quota) :
    (tryAcquire q).1.used ≤ (tryAcquire q).1.limit :=
  (tryAcquire q).1.leProof

theorem quota_inv_preserved_release (q : Quota) :
    (release q).used ≤ (release q).limit :=
  (release q).leProof

@[simp] theorem tryAcquire_limit (q : Quota) :
    (tryAcquire q).1.limit = q.limit := by
  unfold tryAcquire; split <;> rfl

theorem tryAcquire_succeeds_of_lt {q : Quota} (h : q.used < q.limit) :
    (tryAcquire q).2 = true := by
  simp [tryAcquire, h]

theorem tryAcquire_used_of_succeeds {q : Quota}
    (h : (tryAcquire q).2 = true) :
    (tryAcquire q).1.used = q.used + 1 := by
  by_cases hlt : q.used < q.limit
  · simp [tryAcquire, hlt]
  · simp [tryAcquire, hlt] at h

/-- At the limit, acquisition fails — by definition of the branch. -/
theorem acquire_false_at_limit {q : Quota} (h : q.used = q.limit) :
    (tryAcquire q).2 = false := by
  have hnot : ¬ q.used < q.limit := by omega
  simp [tryAcquire, hnot]

@[simp] theorem release_limit (q : Quota) : (release q).limit = q.limit := by
  unfold release; split <;> rfl

/-- Releasing an empty quota is a no-op on `used` (the floor). -/
theorem release_floor {q : Quota} (h : q.used = 0) :
    (release q).used = q.used := by
  simp [release, h]

/-- A successful batch acquisition: `used` grows by exactly `n` and the
limit is unchanged (one induction-free case split on the branch). -/
theorem acquireN_spec {q q' : Quota} {n : Nat}
    (h : acquireN q n = some q') :
    q'.used = q.used + n ∧ q'.limit = q.limit := by
  by_cases hc : q.used + n ≤ q.limit
  · simp [acquireN, hc] at h
    rw [← h]; exact ⟨rfl, rfl⟩
  · simp [acquireN, hc] at h

theorem acquireN_exact {q q' : Quota} {n : Nat}
    (h : acquireN q n = some q') : q'.used = q.used + n :=
  (acquireN_spec h).1

theorem acquireN_limit {q q' : Quota} {n : Nat}
    (h : acquireN q n = some q') : q'.limit = q.limit :=
  (acquireN_spec h).2

theorem acquireN_isSome_iff {q : Quota} {n : Nat} :
    (acquireN q n).isSome ↔ q.used + n ≤ q.limit := by
  by_cases hc : q.used + n ≤ q.limit <;> simp [acquireN, hc]

/-- `available` and `used` exactly partition `limit`. -/
theorem available_correct (q : Quota) :
    available q + q.used = q.limit := by
  have h := q.leProof; unfold available; omega

/-! ## Multi-quota state: named counters -/

/-- Named quotas as an association list; lookup is first-match. -/
abbrev Counters := List (String × Quota)

/-- The first quota registered under `name`, if any. -/
def lookupQuota : Counters → String → Option Quota
  | [], _ => none
  | (n, q) :: rest, target =>
    if n = target then some q else lookupQuota rest target

/-- Take one unit from the first quota named `name` (missing name or a
quota at its limit: list unchanged, `false`). -/
def acquireNamed : Counters → String → Counters × Bool
  | [], _ => ([], false)
  | (n, q) :: rest, target =>
    if n = target then
      ((n, (tryAcquire q).1) :: rest, (tryAcquire q).2)
    else
      ((n, q) :: (acquireNamed rest target).1, (acquireNamed rest target).2)

/-- Give one unit back to the first quota named `name`, floored at zero
by `release` (missing name: list unchanged). -/
def releaseNamed : Counters → String → Counters
  | [], _ => []
  | (n, q) :: rest, target =>
    if n = target then (n, release q) :: rest
    else (n, q) :: releaseNamed rest target

/-- The list invariant: every named quota is within its limit. -/
def AllWithin (cs : Counters) : Prop :=
  ∀ e ∈ cs, e.2.used ≤ e.2.limit

theorem allWithin_cons {n : String} {q : Quota} {cs : Counters} :
    AllWithin ((n, q) :: cs) ↔ q.used ≤ q.limit ∧ AllWithin cs := by
  constructor
  · intro h
    exact ⟨h (n, q) (by simp), fun e he => h e (List.mem_cons_of_mem _ he)⟩
  · intro h e he
    rw [List.mem_cons] at he
    cases he with
    | inl he => subst he; exact h.1
    | inr he => exact h.2 e he

theorem allWithin_acquireNamed {cs : Counters} {name : String}
    (h : AllWithin cs) : AllWithin (acquireNamed cs name).1 := by
  induction cs with
  | nil => simp [acquireNamed, AllWithin]
  | cons e rest ih =>
    obtain ⟨n, q⟩ := e
    rw [allWithin_cons] at h
    by_cases hn : n = name
    · have hdef : acquireNamed ((n, q) :: rest) name
          = ((n, (tryAcquire q).1) :: rest, (tryAcquire q).2) := by
        simp [acquireNamed, hn]
      rw [hdef]; show AllWithin ((n, (tryAcquire q).1) :: rest)
      rw [allWithin_cons]
      exact ⟨quota_inv_preserved_acquire q, h.2⟩
    · have hdef : acquireNamed ((n, q) :: rest) name
          = ((n, q) :: (acquireNamed rest name).1,
            (acquireNamed rest name).2) := by
        simp [acquireNamed, hn]
      rw [hdef]; show AllWithin ((n, q) :: (acquireNamed rest name).1)
      rw [allWithin_cons]
      exact ⟨h.1, ih h.2⟩

theorem allWithin_releaseNamed {cs : Counters} {name : String}
    (h : AllWithin cs) : AllWithin (releaseNamed cs name) := by
  induction cs with
  | nil => simp [releaseNamed, AllWithin]
  | cons e rest ih =>
    obtain ⟨n, q⟩ := e
    rw [allWithin_cons] at h
    by_cases hn : n = name
    · have hdef : releaseNamed ((n, q) :: rest) name
          = (n, release q) :: rest := by
        simp [releaseNamed, hn]
      rw [hdef, allWithin_cons]
      exact ⟨quota_inv_preserved_release q, h.2⟩
    · have hdef : releaseNamed ((n, q) :: rest) name
          = (n, q) :: releaseNamed rest name := by
        simp [releaseNamed, hn]
      rw [hdef, allWithin_cons]
      exact ⟨h.1, ih h.2⟩

/-- Both named operations preserve `AllWithin`, given it initially. -/
theorem named_inv {cs : Counters} {name : String} (h : AllWithin cs) :
    AllWithin (acquireNamed cs name).1 ∧ AllWithin (releaseNamed cs name) :=
  ⟨allWithin_acquireNamed h, allWithin_releaseNamed h⟩

/-- `acquireNamed` is `Option.map` of the attempted acquisition over the
lookup result (missing name: `none`; at-limit quota: unchanged). -/
theorem lookupQuota_acquireNamed (cs : Counters) (name : String) :
    lookupQuota (acquireNamed cs name).1 name
      = (lookupQuota cs name).map (fun q => (tryAcquire q).1) := by
  induction cs with
  | nil => rfl
  | cons e rest ih =>
    obtain ⟨n, q⟩ := e
    by_cases hn : n = name <;> simp [lookupQuota, acquireNamed, hn, ih]

theorem lookupQuota_releaseNamed (cs : Counters) (name : String) :
    lookupQuota (releaseNamed cs name) name
      = (lookupQuota cs name).map release := by
  induction cs with
  | nil => rfl
  | cons e rest ih =>
    obtain ⟨n, q⟩ := e
    by_cases hn : n = name <;> simp [lookupQuota, releaseNamed, hn, ih]

/-! ## Presets (data)

From audits of the Go constants. `concurrentProcessesPerDevice` is
POLICY-DECISION-NEEDED (see module docstring): the honest in-core
encoding of Go's "no limit" is the `unlimitedLimit` sentinel — a
`Quota` with `limit = 0` would admit nothing. -/

/-- At most this many API keys per user. -/
def apiKeysPerUser : Nat := 10

/-- At most this many pending images. -/
def maxPendingImages : Nat := 8

/-- Sentinel limit for an unlimited quota: `2^64 - 1`. -/
def unlimitedLimit : Nat := 2 ^ 64 - 1

/-- POLICY-DECISION-NEEDED: Go has no concurrent-process limit today;
the explicit policy choice is the unlimited sentinel, not `0`. -/
def concurrentProcessesPerDevice : Nat := unlimitedLimit

/-- The unlimited quota: sentinel limit, nothing used. -/
def unlimitedQuota : Quota := mkQuota unlimitedLimit

theorem unlimitedLimit_pos : 0 < unlimitedLimit := by decide

/-- A sentinel-limit quota never rejects while `used < unlimitedLimit`. -/
theorem unlimited_never_rejects {q : Quota}
    (hlim : q.limit = unlimitedLimit) (hused : q.used < unlimitedLimit) :
    (tryAcquire q).2 = true :=
  tryAcquire_succeeds_of_lt (by omega)

theorem unlimitedQuota_tryAcquire_succeeds :
    (tryAcquire unlimitedQuota).2 = true :=
  unlimited_never_rejects rfl unlimitedLimit_pos

end Rc.Quota
