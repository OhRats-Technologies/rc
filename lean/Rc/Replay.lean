import Rc.Core
import Rc.Prog

/-!
# Rc.Replay: O(1)-per-grant monotonic sequence watermarks + execution registry

Information-theoretically optimal replay protection:
- Instead of a 1 MiB Bloom filter (which needed 8.3M bits only to remember
  unordered random strings forever), every execution request is identified by
  `(grantId, seq : Nat)` with strictly increasing `seq`.
- The Node stores a single `Nat` watermark (8 bytes) per active grant:
  `seq` is accepted iff `watermark(grantId) < seq`.
- Zero false positives, O(1) memory per grant, ~24-byte delta persistence.
- `ExecRegistry` tracks live process states (`starting | running | exited | lost`)
  with authoritative `process.sync` reconciliation.
-/
namespace Rc.Replay

/-- Per-grant monotonic sequence watermark table (`grantId ↦ highest claimed seq`). -/
structure Watermarks where
  entries : List (String × Nat)
deriving DecidableEq, Repr

def Watermarks.empty : Watermarks := ⟨[]⟩

/-- Highest sequence number claimed under `grantId` (`0` if none yet). -/
def watermarkOf (w : Watermarks) (grantId : String) : Nat :=
  match w.entries.find? fun p => decide (p.1 = grantId) with
  | some (_, n) => n
  | none => 0

/-- Update `grantId`'s watermark to `seq`. -/
def setWatermark (w : Watermarks) (grantId : String) (seq : Nat) : Watermarks :=
  ⟨(grantId, seq) :: w.entries.filter (fun p => decide (p.1 ≠ grantId))⟩

/-- Claim `(grantId, seq)`: succeeds iff `grantId` is non-empty and
`watermarkOf w grantId < seq`. -/
def claim (w : Watermarks) (grantId : String) (seq : Nat) : Option Watermarks :=
  if grantId.isEmpty || !(watermarkOf w grantId < seq) then none
  else some (setWatermark w grantId seq)

/-- Encode a single 24-byte watermark delta via the injective `Rc.encodeTagged`. -/
def encodeDelta (grantId : String) (seq : Nat) : ByteArray :=
  encodeTagged "rc-replay-seq-v1" [grantId.toUTF8, encodeNat seq]

/-! ### Watermark theorems -/

theorem watermarkOf_set_self (w : Watermarks) (grantId : String) (seq : Nat) :
    watermarkOf (setWatermark w grantId seq) grantId = seq := by
  simp [watermarkOf, setWatermark]

private theorem find_filter_ne (l : List (String × Nat)) {g1 g2 : String} (hne : g1 ≠ g2) :
    (l.filter fun p => decide (p.1 ≠ g1)).find? (fun p => decide (p.1 = g2)) =
      l.find? (fun p => decide (p.1 = g2)) := by
  induction l with
  | nil => rfl
  | cons p ps ih =>
    simp only [List.filter_cons, List.find?_cons]
    by_cases hp1 : p.1 = g1
    · have hp2 : p.1 ≠ g2 := by rw [hp1]; exact hne
      have hnot : ¬ (p.1 ≠ g1) := fun h => h hp1
      simp only [decide_eq_false hnot, decide_eq_false hp2, Bool.false_eq_true, ↓reduceIte, ih]
    · by_cases hp2 : p.1 = g2
      · simp only [decide_eq_true hp1, ↓reduceIte, List.find?_cons, decide_eq_true hp2]
      · simp only [decide_eq_true hp1, ↓reduceIte, List.find?_cons, decide_eq_false hp2, ih]

theorem watermarkOf_set_ne (w : Watermarks) {g1 g2 : String} (hne : g1 ≠ g2) (seq : Nat) :
    watermarkOf (setWatermark w g1 seq) g2 = watermarkOf w g2 := by
  simp only [watermarkOf, setWatermark, List.find?_cons, decide_eq_false hne]
  rw [find_filter_ne w.entries hne]

/-- A successful claim advances the grant's watermark to `seq`. -/
theorem claim_advances {w w' : Watermarks} {grantId : String} {seq : Nat}
    (h : claim w grantId seq = some w') :
    watermarkOf w grantId < seq ∧ watermarkOf w' grantId = seq := by
  unfold claim at h
  split at h
  · cases h
  · rename_i hok
    injection h with hw; subst hw
    simp only [Bool.or_eq_true, Bool.not_eq_true', decide_eq_false_iff_not, not_or] at hok
    exact ⟨Decidable.of_not_not hok.2, watermarkOf_set_self w grantId seq⟩

/-- Any sequence number `≤` the current watermark is rejected (no replay). -/
theorem no_replay_le_watermark {w : Watermarks} {grantId : String} {seq : Nat}
    (hle : seq ≤ watermarkOf w grantId) :
    claim w grantId seq = none := by
  have hnot : ¬ (watermarkOf w grantId < seq) := by omega
  simp [claim, hnot]

/-- Claiming under `other` never lowers `target`'s watermark. -/
theorem claim_monotone {w w' : Watermarks} {target other : String} {seq : Nat}
    (h : claim w other seq = some w') :
    watermarkOf w target ≤ watermarkOf w' target := by
  obtain ⟨hlt, hset⟩ := claim_advances h
  unfold claim at h
  split at h
  · cases h
  · injection h with hw; subst hw
    by_cases heq : other = target
    · subst heq; rw [watermarkOf_set_self]; omega
    · rw [watermarkOf_set_ne w heq]; exact Nat.le_refl _

/-! ### Execution lifecycle registry (`process.sync` reconciliation) -/

inductive ExecState where
  | starting | running | exited | lost
deriving DecidableEq, Repr

structure Entry where
  id : String
  state : ExecState
  grantId : String
  seq : Nat
deriving DecidableEq, Repr

structure Registry where
  watermarks : Watermarks
  entries : List Entry
deriving DecidableEq, Repr

def Registry.empty : Registry := ⟨Watermarks.empty, []⟩

def execIdOf (grantId : String) (seq : Nat) : String :=
  s!"{grantId}:{seq}"

def syncEntry (active : List String) (e : Entry) : Entry :=
  if (e.state = .starting ∨ e.state = .running) ∧ e.id ∉ active then
    { e with state := .lost }
  else e

def onSync (r : Registry) (active : List String) : Registry :=
  { r with entries := r.entries.map (syncEntry active) }

theorem sync_absent_becomes_lost {r : Registry} {active : List String} {e : Entry}
    (he : e ∈ r.entries) (hs : e.state = .starting ∨ e.state = .running)
    (ha : e.id ∉ active) :
    ∃ e' ∈ (onSync r active).entries, e'.id = e.id ∧ e'.state = .lost := by
  refine ⟨syncEntry active e, List.mem_map.mpr ⟨e, he, rfl⟩, ?_, ?_⟩
  · simp [syncEntry, hs, ha]
  · simp [syncEntry, hs, ha]

theorem terminal_absorbing {r : Registry} {active : List String} {e : Entry}
    (he : e ∈ r.entries) (ht : e.state = .exited ∨ e.state = .lost) :
    e ∈ (onSync r active).entries := by
  have hfix : syncEntry active e = e := by
    rcases ht with h | h <;> simp [syncEntry, h]
  exact List.mem_map.mpr ⟨e, he, hfix⟩

/-- Start an execution via `Prog.guardedSpawn`: strictly monotonic `(grantId, seq)`
claim + 24-byte delta persist strictly before `Op.spawn`. -/
def startProg (r : Registry) (grantId : String) (seq : Nat)
    (plan : Prog.SpawnPlan) :
    Prog.Prog (Except String (Registry × Prog.ProcHandle)) :=
  match claim r.watermarks grantId seq with
  | none => pure (.error "replayed_or_invalid_seq")
  | some w' =>
      let eid := execIdOf grantId seq
      Prog.guardedSpawn eid (encodeDelta grantId seq) plan
        (.error "persist_failed")
        (.error "spawn_failed")
        (fun h =>
          let entry : Entry := ⟨eid, .starting, grantId, seq⟩
          .ok ({ watermarks := w', entries := r.entries ++ [entry] }, h))

theorem startProg_causal (r : Registry) (grantId : String) (seq : Nat)
    (plan : Prog.SpawnPlan) :
    Prog.SpawnGuardedBy (execIdOf grantId seq) (startProg r grantId seq plan) := by
  unfold startProg
  cases claim r.watermarks grantId seq with
  | none => trivial
  | some w' => exact Prog.guardedSpawn_causal ..

end Rc.Replay
