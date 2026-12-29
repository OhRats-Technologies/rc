import Rc.FFI
import Rc.Effects

/-!
Retention / sweep policy: pure *decisions* about which stored records a
sweep may delete. Covers execution-history metadata rows, sessions, audit
events and WebAuthn ceremonies — all are just timestamped records here.
The DB/driver deletes themselves happen in the native shim, which
executes the decisions this module computes; nothing here touches
storage, and no record payload is ever inspected (only `id`, `kind`,
timestamps and the terminal flag feed the policy).

Deadline interplay (the load-bearing definition):

  span(record) = if terminal then max ttlMs terminalGraceMs else ttlMs
  deadline     = satAdd createdAt span(record)     (saturating at 2^64-1)

A record is deletable iff `now ≥ deadline`. Consequences:
- Non-terminal records are deleted *only* by TTL; the terminal grace
  never applies to them (not even as a shorter fuse).
- Terminal records get until `created + max(ttl, grace)`: the grace is a
  floor under the TTL for terminal records, never a separate earlier
  deadline, so a terminal record always outlives a non-terminal record
  with the same creation time (`deadline_monotone_terminal`).
- The `DeleteReason` names the binding bound: `.graceExpired` when the
  record is terminal and the grace strictly exceeds the TTL (so grace,
  not TTL, set the deadline), otherwise `.expiredTtl`.

Count cap: after the deadline filter, if more than `maxCount` records
survive, the oldest survivors are dropped from the front of the list.
The input list is assumed oldest-first (shim supplies it ordered by
`createdAt`, tie-broken deterministically); this module does not sort.

`lastUsed` and `kind` are carried on the record for the shim/audit
trail but do not influence the current policy: retention is by creation
time only, one policy for all kinds (per-kind policies and idle-time
expiry from `lastUsed` are future work; see TODOs).

TODO proofs: none — all named obligations are proved below.
TODO (non-proof, unification):
- Shim must supply lists oldest-first and execute deletions
  idempotently; `maxCount = 0` retains nothing (all filtered records
  dropped by the cap phase).
- Per-kind policies (sessions vs audit vs execution metadata) and
  `lastUsed`-based idle expiry are deliberate future extensions.
-/

namespace Rc.RetentionPolicy

/-- Saturation cap `2^64 - 1` (mirrors the other swarm modules). -/
def CAP : Nat := 2 ^ 64 - 1

/-- Saturating addition capped at `CAP`. Once `a ≥ CAP` the result is
`a` itself (mirrors `Rc.Journal.satAdd`), which keeps the unconditional
invariant `a ≤ satAdd a b` (`le_satAdd`) used by `backward_clock_keeps`. -/
def satAdd (a b : Nat) : Nat := if CAP ≤ a then a else min CAP (a + b)

theorem le_satAdd (a b : Nat) : a ≤ satAdd a b := by
  unfold satAdd
  by_cases h : CAP ≤ a <;> simp [h] <;> omega

theorem satAdd_mono_right {a b₁ b₂ : Nat} (h : b₁ ≤ b₂) :
    satAdd a b₁ ≤ satAdd a b₂ := by
  unfold satAdd
  by_cases hc : CAP ≤ a <;> simp [hc] <;> omega

theorem satAdd_le_cap_of_le {a : Nat} (ha : a ≤ CAP) (b : Nat) :
    satAdd a b ≤ CAP := by
  unfold satAdd
  by_cases hc : CAP ≤ a <;> simp [hc] <;> omega

/-- One timestamped stored record (execution-history metadata, session,
audit event, ceremony, …). Retention depends only on `createdAt` and
`terminal`; `lastUsed`/`kind` are payload for the shim (see header). -/
structure Record where
  id : String
  createdAt : Time
  lastUsed : Time
  terminal : Bool
  kind : String
deriving DecidableEq, Repr

/-- Retention parameters: time-to-live for every record, the grace
window terminal records are guaranteed, and the maximum number of
records retained after a sweep. -/
structure Policy where
  ttlMs : Nat
  terminalGraceMs : Nat
  maxCount : Nat
deriving DecidableEq, Repr

/-- Why a record was deleted: the binding bound was the plain TTL, or
(for a terminal record whose grace exceeds its TTL) the grace. -/
inductive DeleteReason where
  | expiredTtl
  | graceExpired
deriving DecidableEq, Repr

/-- Per-record sweep decision. -/
inductive Decision where
  | keep
  | deleteExpired
  | deleteGraceExpired
deriving DecidableEq, Repr

/-- Effective lifespan of a record: terminal records live until
`max ttlMs terminalGraceMs`, non-terminal records until `ttlMs`. -/
def spanFor (p : Policy) (terminal : Bool) : Nat :=
  if terminal then max p.ttlMs p.terminalGraceMs else p.ttlMs

/-- Absolute deletion deadline for a record created at `createdAt`. -/
def deadlineAt (p : Policy) (createdAt : Time) (terminal : Bool) : Time :=
  satAdd createdAt (spanFor p terminal)

/-- Absolute deletion deadline of a record. -/
def deadline (p : Policy) (r : Record) : Time :=
  deadlineAt p r.createdAt r.terminal

/-- A record's deadline is never before its creation time (saturation
can only push it later, never earlier — even past the `CAP`). -/
theorem createdAt_le_deadline (p : Policy) (r : Record) :
    r.createdAt ≤ deadline p r := by
  unfold deadline deadlineAt
  exact le_satAdd _ _

/-- Terminal records never expire sooner than non-terminal records
created at the same instant: their span takes the `max` with the TTL. -/
theorem deadlineAt_terminal_ge {p : Policy} {created : Time} :
    deadlineAt p created false ≤ deadlineAt p created true := by
  have h1 : spanFor p false = p.ttlMs := rfl
  have h2 : spanFor p true = max p.ttlMs p.terminalGraceMs := rfl
  unfold deadlineAt
  rw [h1, h2]
  exact satAdd_mono_right (Nat.le_max_left _ _)

/-- `deadline_monotone_terminal`: terminal deadline ≥ non-terminal
deadline for two records created at the same instant. -/
theorem deadline_monotone_terminal {p : Policy} {r₁ r₂ : Record}
    (hc : r₁.createdAt = r₂.createdAt)
    (h₁ : r₁.terminal = true) (h₂ : r₂.terminal = false) :
    deadline p r₂ ≤ deadline p r₁ := by
  unfold deadline
  rw [h₂, h₁, hc]
  exact deadlineAt_terminal_ge

/-- Pure deletion decision for one record at `now`: `none` keeps it;
`some reason` deletes it because `now ≥ deadline` (see header for
which bound the reason names). -/
def deleteReason (p : Policy) (now : Time) (r : Record) : Option DeleteReason :=
  if deadline p r ≤ now then
    some (if r.terminal ∧ p.ttlMs < p.terminalGraceMs
          then .graceExpired else .expiredTtl)
  else
    none

/-- The same decision as a `Decision`. -/
def sweepDecision (p : Policy) (now : Time) (r : Record) : Decision :=
  match deleteReason p now r with
  | none => .keep
  | some .expiredTtl => .deleteExpired
  | some .graceExpired => .deleteGraceExpired

/-- Keep-predicate used by `sweep`'s filter phase. -/
def keepRecord (p : Policy) (now : Time) (r : Record) : Bool :=
  (deleteReason p now r).isNone

theorem deleteReason_eq_none_of_lt {p : Policy} {now : Time} {r : Record}
    (h : now < deadline p r) : deleteReason p now r = none := by
  unfold deleteReason
  exact ite_eq_right (fun hd => Nat.lt_irrefl _ (Nat.lt_of_le_of_lt hd h))

/-- `sweep_never_deletes_young`: a record whose deadline is still in
the future is always kept by the deadline decision. (The count-cap
phase of `sweep` may still drop it as one of the oldest when over
capacity; see `mem_sweep_of_keep` for the within-cap statement.) -/
theorem sweep_never_deletes_young {p : Policy} {now : Time} {r : Record}
    (h : now < deadline p r) :
    deleteReason p now r = none ∧ sweepDecision p now r = .keep := by
  have h1 := deleteReason_eq_none_of_lt h
  exact ⟨h1, by simp [sweepDecision, h1]⟩

/-- `backward_clock_keeps`: if the clock jumps backward to before the
record was created, the record is kept — its deadline is at or after
its creation time, hence still in the future. -/
theorem backward_clock_keeps {p : Policy} {now : Time} {r : Record}
    (h : now < r.createdAt) :
    deleteReason p now r = none ∧ sweepDecision p now r = .keep :=
  sweep_never_deletes_young (Nat.lt_of_lt_of_le h (createdAt_le_deadline p r))

/-- Count-cap phase: drop the oldest (front) records beyond the cap.
The list is assumed oldest-first (see header). -/
def capList (maxCount : Nat) (l : List Record) : List Record :=
  l.drop (l.length - maxCount)

theorem capList_length_le (n : Nat) (l : List Record) :
    (capList n l).length ≤ n := by
  unfold capList
  rw [List.length_drop]
  omega

theorem capList_eq_self_of_length_le {n : Nat} {l : List Record}
    (h : l.length ≤ n) : capList n l = l := by
  unfold capList
  have h0 : l.length - n = 0 := by omega
  rw [h0, List.drop_zero]

theorem filter_eq_self_of_forall {α : Type} {p : α → Bool} {l : List α}
    (h : ∀ x ∈ l, p x = true) : l.filter p = l := by
  induction l with
  | nil => rfl
  | cons x xs ih =>
      have hx : p x = true := h x List.mem_cons_self
      have hxs : xs.filter p = xs :=
        ih (fun y hy => h y (List.mem_cons_of_mem x hy))
      simp [hx, hxs]

/-- One full sweep at `now`: deadline-filter, then count-cap. -/
def sweep (p : Policy) (now : Time) (l : List Record) : List Record :=
  capList p.maxCount (l.filter (keepRecord p now))

/-- `sweep_respects_maxcount`: a sweep never leaves more than
`maxCount` records (unconditionally, including `maxCount = 0`). -/
theorem sweep_respects_maxcount {p : Policy} {now : Time} {l : List Record} :
    (sweep p now l).length ≤ p.maxCount :=
  capList_length_le _ _

/-- `sweep_idempotent`: sweeping an already-swept list at the same
`now` changes nothing — the deadline filter is the identity on
survivors, and survivors already satisfy the count cap. -/
theorem sweep_idempotent {p : Policy} {now : Time} {l : List Record} :
    sweep p now (sweep p now l) = sweep p now l := by
  unfold sweep
  have hmem : ∀ r ∈ capList p.maxCount (l.filter (keepRecord p now)),
      keepRecord p now r = true := by
    intro r hr
    have hr' : r ∈ l.filter (keepRecord p now) := List.mem_of_mem_drop hr
    exact (List.mem_filter.mp hr').2
  rw [filter_eq_self_of_forall hmem]
  exact capList_eq_self_of_length_le (capList_length_le _ _)

/-- A kept record present in the input survives the whole sweep when
the deadline-filtered list is already within the count cap. -/
theorem mem_sweep_of_keep {p : Policy} {now : Time} {l : List Record} {r : Record}
    (hkeep : keepRecord p now r = true) (hr : r ∈ l)
    (hcap : (l.filter (keepRecord p now)).length ≤ p.maxCount) :
    r ∈ sweep p now l := by
  unfold sweep
  rw [capList_eq_self_of_length_le hcap]
  exact List.mem_filter.mpr ⟨hr, hkeep⟩

end Rc.RetentionPolicy
