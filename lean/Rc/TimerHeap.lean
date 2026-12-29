import Rc.FFI
import Rc.Effects

/-!
Timer heap as a sorted list: pure arming/expiry decisions for composition.
`atMs` is the spec's `at` (`at` cannot be a field name; cf. Scheduler).
`seq` is the caller's insertion counter (tiebreak: equal deadlines FIFO).
`SortedTimers` is `List.Pairwise before`, strict lex order on `(atMs, seq)`.
`insert_preserves_sorted` needs `FreshKey` (no equal `(atMs,seq)` key in the
heap): with a duplicate key the strict conclusion is false for *any*
placement. The caller supplies a fresh `seq` per insertion; see
`insert_preserves_sorted_of_seq_fresh`. `popDue h now` splits the maximal due
prefix `atMs ≤ now`. `cancel` removes all timers with an id (caller-unique).
Theorems: `before_trans`, `before_trichotomy`, `mem_insert`,
`insert_preserves_sorted(+_of_seq_fresh)`, `nextWakeup_is_min`,
`popDue_append`, `popDue_prefix`, `popDue_due_only`,
`popDue_{rest,fired}_preserves_sorted`, `cancel_preserves_sorted`,
`cancel_absent_noop(+_of_not_mem_map)`.
Axioms: standard Lean only. TODO proofs: none.
TODO integration: composition must supply a fresh `seq` per insert; linear list.
-/
namespace Rc.TimerHeap

structure Timer where
  atMs : Time
  seq : Nat
  id : String
deriving DecidableEq, Repr

/-- Timers kept in increasing `(atMs, seq)` order. -/
abbrev Heap := List Timer

/-- Strict lexicographic order on `(atMs, seq)`. -/
def before (a b : Timer) : Prop :=
  a.atMs < b.atMs ∨ (a.atMs = b.atMs ∧ a.seq < b.seq)

instance (a b : Timer) : Decidable (before a b) :=
  inferInstanceAs (Decidable (a.atMs < b.atMs ∨ (a.atMs = b.atMs ∧ a.seq < b.seq)))

/-- The heap invariant: strictly increasing `(atMs, seq)` keys. -/
def SortedTimers (h : Heap) : Prop :=
  List.Pairwise before h

/-- No element of `h` has the same `(atMs, seq)` key as `t`. -/
def FreshKey (t : Timer) (h : Heap) : Prop :=
  ∀ x ∈ h, ¬ (t.atMs = x.atMs ∧ t.seq = x.seq)

/-- Stable sorted insert: `t` goes after any equal-key head (equal keys are
excluded by `FreshKey` in the invariant-preservation theorem). -/
def insert : Heap → Timer → Heap
  | [], t => [t]
  | x :: xs, t => if before t x then t :: x :: xs else x :: insert xs t

/-- The earliest timer, if any. -/
def peekNext (h : Heap) : Option Timer :=
  h.head?

/-- When the composition layer next needs to wake up, if ever. -/
def nextWakeup (h : Heap) : Option Time :=
  (peekNext h).map Timer.atMs

/-- Split off the maximal prefix with `atMs ≤ now`: `(fired, rest)`. -/
def popDue : Heap → Time → List Timer × Heap
  | [], _ => ([], [])
  | x :: xs, now =>
      if x.atMs ≤ now then
        (x :: (popDue xs now).1, (popDue xs now).2)
      else ([], x :: xs)

/-- Remove every timer with this `id`. -/
def cancel (h : Heap) (id : String) : Heap :=
  h.filter fun t => decide (t.id ≠ id)

theorem before_trans {a b c : Timer} (hab : before a b) (hbc : before b c) :
    before a c := by
  unfold before at hab hbc ⊢
  rcases hab with h | ⟨h1, h2⟩ <;> rcases hbc with h' | ⟨h1', h2'⟩
  · exact Or.inl (Nat.lt_trans h h')
  · exact Or.inl (Nat.lt_of_lt_of_eq h h1')
  · exact Or.inl (Nat.lt_of_le_of_lt (Nat.le_of_eq h1) h')
  · exact Or.inr ⟨h1.trans h1', Nat.lt_trans h2 h2'⟩

theorem atMs_le_of_before {a b : Timer} (h : before a b) : a.atMs ≤ b.atMs := by
  unfold before at h
  rcases h with h | ⟨h, _⟩
  · exact Nat.le_of_lt h
  · exact Nat.le_of_eq h

theorem before_trichotomy (a b : Timer) :
    before a b ∨ before b a ∨ (a.atMs = b.atMs ∧ a.seq = b.seq) := by
  unfold before
  by_cases hlt : a.atMs < b.atMs
  · exact Or.inl (Or.inl hlt)
  by_cases hgt : b.atMs < a.atMs
  · exact Or.inr (Or.inl (Or.inl hgt))
  have heq : a.atMs = b.atMs :=
    Nat.le_antisymm (Nat.le_of_not_lt hgt) (Nat.le_of_not_lt hlt)
  by_cases hslt : a.seq < b.seq
  · exact Or.inl (Or.inr ⟨heq, hslt⟩)
  by_cases hsgt : b.seq < a.seq
  · exact Or.inr (Or.inl (Or.inr ⟨heq.symm, hsgt⟩))
  have hseq : a.seq = b.seq :=
    Nat.le_antisymm (Nat.le_of_not_lt hsgt) (Nat.le_of_not_lt hslt)
  exact Or.inr (Or.inr ⟨heq, hseq⟩)

/-- Away from `t`'s key, "not `t` before `x`" forces "`x` before `t`". -/
theorem before_of_not_before {t x : Timer} (h : ¬ before t x)
    (hf : ¬ (t.atMs = x.atMs ∧ t.seq = x.seq)) : before x t := by
  rcases before_trichotomy t x with h1 | h1 | h1
  · exact absurd h1 h
  · exact h1
  · exact absurd h1 hf

theorem mem_insert {t y : Timer} {h : Heap} :
    y ∈ insert h t ↔ y = t ∨ y ∈ h := by
  induction h with
  | nil => simp [insert]
  | cons x xs ih =>
    by_cases hb : before t x
    · simp [insert, hb]
    · simp [insert, hb, ih]
      constructor
      · rintro (rfl | rfl | hy)
        · exact Or.inr (Or.inl rfl)
        · exact Or.inl rfl
        · exact Or.inr (Or.inr hy)
      · rintro (rfl | rfl | hy)
        · exact Or.inr (Or.inl rfl)
        · exact Or.inl rfl
        · exact Or.inr (Or.inr hy)

theorem insert_preserves_sorted {h : Heap} {t : Timer}
    (hs : SortedTimers h) (hf : FreshKey t h) :
    SortedTimers (insert h t) := by
  have key : ∀ h : Heap, SortedTimers h → FreshKey t h →
      SortedTimers (insert h t) := by
    intro h
    induction h with
    | nil =>
      intro _ _
      simp [SortedTimers, insert]
    | cons x xs ih =>
      intro hs hf
      have hp : List.Pairwise before (x :: xs) := hs
      rw [List.pairwise_cons] at hp
      obtain ⟨hx, hxs⟩ := hp
      have hpair : List.Pairwise before (x :: xs) := List.Pairwise.cons hx hxs
      have hxsSorted : SortedTimers xs := hxs
      have hfxs : FreshKey t xs :=
        fun y hy => hf y (List.mem_cons_of_mem x hy)
      have hih : List.Pairwise before (insert xs t) := ih hxsSorted hfxs
      by_cases hb : before t x
      · show List.Pairwise before (insert (x :: xs) t)
        simp only [insert, hb]
        refine List.Pairwise.cons ?_ hpair
        intro y hy
        rcases List.mem_cons.mp hy with rfl | hy
        · exact hb
        · exact before_trans hb (hx y hy)
      · have hxt : before x t :=
          before_of_not_before hb (hf x List.mem_cons_self)
        show List.Pairwise before (insert (x :: xs) t)
        simp only [insert, hb]
        refine List.Pairwise.cons ?_ hih
        intro y hy
        rcases mem_insert.mp hy with rfl | hy
        · exact hxt
        · exact hx y hy
  exact key h hs hf

/-- The intended use: a fresh insertion counter (`seq` unused in `h`)
implies `FreshKey`, whatever the deadlines are. -/
theorem insert_preserves_sorted_of_seq_fresh {h : Heap} {t : Timer}
    (hs : SortedTimers h) (hf : ∀ x ∈ h, t.seq ≠ x.seq) :
    SortedTimers (insert h t) := by
  refine insert_preserves_sorted hs ?_
  intro x hx hkey
  exact hf x hx hkey.2

theorem nextWakeup_is_min {h : Heap} {t : Timer}
    (hs : SortedTimers h) (hp : peekNext h = some t) :
    ∀ x ∈ h, t.atMs ≤ x.atMs := by
  cases h with
  | nil => simp [peekNext] at hp
  | cons x xs =>
    have hpair : List.Pairwise before (x :: xs) := hs
    rw [List.pairwise_cons] at hpair
    have hxt : x = t := by simpa [peekNext] using hp
    subst hxt
    intro y hy
    rcases List.mem_cons.mp hy with rfl | hy
    · exact Nat.le_refl _
    · exact atMs_le_of_before (hpair.1 y hy)

theorem popDue_append (h : Heap) (now : Time) :
    (popDue h now).1 ++ (popDue h now).2 = h := by
  induction h with
  | nil => simp [popDue]
  | cons x xs ih =>
    by_cases hx : x.atMs ≤ now <;> simp [popDue, hx, ih]

/-- The fired timers are a prefix of the heap, leaving exactly `rest`. -/
theorem popDue_prefix (h : Heap) (now : Time) :
    (popDue h now).1 <+: h :=
  ⟨(popDue h now).2, popDue_append h now⟩

theorem popDue_due_only {h : Heap} {now : Time} (hs : SortedTimers h) :
    (∀ t ∈ (popDue h now).1, t.atMs ≤ now) ∧
    (∀ t ∈ (popDue h now).2, now < t.atMs) := by
  have key : ∀ h : Heap, SortedTimers h →
      (∀ t ∈ (popDue h now).1, t.atMs ≤ now) ∧
      (∀ t ∈ (popDue h now).2, now < t.atMs) := by
    intro h
    induction h with
    | nil =>
      intro _
      simp [popDue]
    | cons x xs ih =>
      intro hs
      have hp : List.Pairwise before (x :: xs) := hs
      rw [List.pairwise_cons] at hp
      obtain ⟨hx, hxs⟩ := hp
      have hxsSorted : SortedTimers xs := hxs
      by_cases hdue : x.atMs ≤ now
      · have ih' := ih hxsSorted
        simp only [popDue, hdue]
        constructor
        · intro y hy
          rcases List.mem_cons.mp hy with rfl | hy
          · exact hdue
          · exact ih'.1 y hy
        · exact ih'.2
      · simp only [popDue, hdue]
        constructor
        · intro y hy
          simp at hy
        · intro y hy
          rcases List.mem_cons.mp hy with rfl | hy
          · exact Nat.lt_of_not_ge hdue
          · have hxy : x.atMs ≤ y.atMs := atMs_le_of_before (hx y hy)
            exact Nat.lt_of_lt_of_le (Nat.lt_of_not_ge hdue) hxy
  exact key h hs

theorem popDue_rest_preserves_sorted {h : Heap} {now : Time}
    (hs : SortedTimers h) : SortedTimers (popDue h now).2 := by
  have hp : List.Pairwise before ((popDue h now).1 ++ (popDue h now).2) := by
    rw [popDue_append]
    exact hs
  exact (List.pairwise_append.mp hp).2.1

theorem popDue_fired_preserves_sorted {h : Heap} {now : Time}
    (hs : SortedTimers h) : SortedTimers (popDue h now).1 := by
  have hp : List.Pairwise before ((popDue h now).1 ++ (popDue h now).2) := by
    rw [popDue_append]
    exact hs
  exact (List.pairwise_append.mp hp).1

theorem cancel_preserves_sorted {h : Heap} {id : String}
    (hs : SortedTimers h) : SortedTimers (cancel h id) := by
  have hp : List.Pairwise before h := hs
  simpa [SortedTimers, cancel] using hp.filter _

theorem cancel_absent_noop {h : Heap} {id : String}
    (hf : ∀ x ∈ h, x.id ≠ id) : cancel h id = h := by
  unfold cancel
  rw [List.filter_eq_self]
  intro x hx
  simp [hf x hx]

/-- `id` occurring nowhere in `h` (as a timer id) leaves `h` unchanged. -/
theorem cancel_absent_noop_of_not_mem_map {h : Heap} {id : String}
    (hf : id ∉ h.map Timer.id) : cancel h id = h := by
  refine cancel_absent_noop ?_
  intro x hx hxid
  exact hf (List.mem_map.2 ⟨x, hx, hxid⟩)

example : insert [⟨10, 2, "b"⟩] ⟨10, 1, "a"⟩ =
    [⟨10, 1, "a"⟩, ⟨10, 2, "b"⟩] := rfl
example : popDue [⟨1, 0, "a"⟩, ⟨5, 1, "b"⟩] 2 =
    ([⟨1, 0, "a"⟩], [⟨5, 1, "b"⟩]) := rfl
example : cancel [⟨1, 0, "a"⟩, ⟨5, 1, "b"⟩] "a" = [⟨5, 1, "b"⟩] := rfl
example : nextWakeup [⟨5, 1, "b"⟩] = some 5 := rfl

end Rc.TimerHeap
