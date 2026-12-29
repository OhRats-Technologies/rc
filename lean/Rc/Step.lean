import Rc.Effects

/-!
Generic pure-step composition algebra: the pattern every swarm module
follows, proved once here.

Each module provides:
- a `State` and an `Event` type,
- `step : StepFn State Event`, i.e.
  `State → Event → State × List Effect` (`Rc.Effects`),
- an `Invariant : State → Prop`, and
- a preservation proof `∀ s e, Invariant s → Invariant (step s e).1`.

Then `invariant_preserved` (induction on `Reachable`) gives the invariant
for every reachable state, and `invariant_runEvents` for a whole batch.
The thin native shim executes the emitted `List Effect` left-to-right;
that ordering is load-bearing (persist-before-spawn), so
`runEvents_effects_order` / `runEvents_state_append` pin down exactly how
a batch splits at an append point: effects concatenate in event order,
and the state threaded through is the state the first batch ended in.

No `TODO proofs:` — every theorem below is proved.
-/

namespace Rc.Step

/-- A pure step function: state + event → next state + effects to execute,
in list order, by the native shim. -/
def StepFn (S E : Type) := S → E → S × List Effect

/-- One accumulator step of the left fold in `runEvents`: run the event,
thread the new state, and append its effects after the effects already
accumulated (earlier events' effects execute first). -/
def stepAcc {S E : Type} (f : StepFn S E) (acc : S × List Effect) (e : E) :
    S × List Effect :=
  let r := f acc.1 e
  (r.1, acc.2 ++ r.2)

@[simp] theorem stepAcc_fst {S E : Type} (f : StepFn S E)
    (acc : S × List Effect) (e : E) :
    (stepAcc f acc e).1 = (f acc.1 e).1 :=
  rfl

@[simp] theorem stepAcc_snd {S E : Type} (f : StepFn S E)
    (acc : S × List Effect) (e : E) :
    (stepAcc f acc e).2 = acc.2 ++ (f acc.1 e).2 :=
  rfl

/-- Fold a batch of events through a step function, left to right,
concatenating effects in event order. -/
def runEvents {S E : Type} (f : StepFn S E) (s : S) (evs : List E) :
    S × List Effect :=
  evs.foldl (stepAcc f) (s, [])

/-- States reachable from `init` by finitely many steps of `f`. -/
inductive Reachable {S E : Type} (f : StepFn S E) (init : S) : S → Prop
  | refl : Reachable f init init
  | step {prev s : S} (ev : E) (hprev : Reachable f init prev)
      (hs : (f prev ev).1 = s) : Reachable f init s

/-- One step is reachable. -/
theorem reachable_step {S E : Type} (f : StepFn S E) (s : S) (e : E) :
    Reachable f s (f s e).1 :=
  Reachable.step e Reachable.refl rfl

/-- Reachability is transitive. -/
theorem Reachable.trans {S E : Type} {f : StepFn S E} {a b c : S}
    (h₁ : Reachable f a b) (h₂ : Reachable f b c) : Reachable f a c := by
  induction h₂ with
  | refl => exact h₁
  | step ev _hprev hs ih => exact Reachable.step ev ih hs

/-- If `P` holds initially and is preserved by every single step, it holds
in every reachable state. This is the induction every module reuses. -/
theorem invariant_preserved {S E : Type} {f : StepFn S E} {init : S}
    (P : S → Prop) (hinit : P init)
    (hstep : ∀ s e, P s → P (f s e).1)
    {s : S} (hreach : Reachable f init s) : P s := by
  induction hreach with
  | refl => exact hinit
  | step ev _hprev hs ih =>
    subst hs
    exact hstep _ ev ih

/-- Appending batches folds the concatenated batch. -/
theorem foldl_stepAcc_append {S E : Type} (f : StepFn S E)
    (evs₁ evs₂ : List E) (acc : S × List Effect) :
    (evs₁ ++ evs₂).foldl (stepAcc f) acc
      = evs₂.foldl (stepAcc f) (evs₁.foldl (stepAcc f) acc) := by
  induction evs₁ generalizing acc with
  | nil => rfl
  | cons e evs ih => simp [List.foldl_cons, ih]

/-- The final state of a fold does not depend on effects already
accumulated; only the starting state matters. -/
theorem foldl_stepAcc_state {S E : Type} (f : StepFn S E)
    (evs : List E) (acc : S × List Effect) :
    (evs.foldl (stepAcc f) acc).1
      = (evs.foldl (stepAcc f) (acc.1, [])).1 := by
  induction evs generalizing acc with
  | nil => rfl
  | cons e evs ih =>
    have h₁ := ih (acc := stepAcc f acc e)
    have h₂ := ih (acc := stepAcc f (acc.1, []) e)
    simp only [List.foldl_cons, stepAcc_fst] at h₁ h₂ ⊢
    rw [h₁, h₂]

/-- Effects accumulated before the fold are a prefix of the result:
the fold's own effects keep their internal order after them. -/
theorem foldl_stepAcc_effects {S E : Type} (f : StepFn S E)
    (evs : List E) (acc : S × List Effect) :
    (evs.foldl (stepAcc f) acc).2
      = acc.2 ++ (evs.foldl (stepAcc f) (acc.1, [])).2 := by
  induction evs generalizing acc with
  | nil => simp
  | cons e evs ih =>
    have h₁ := ih (acc := stepAcc f acc e)
    have h₂ := ih (acc := stepAcc f (acc.1, []) e)
    simp only [List.foldl_cons, stepAcc_fst, stepAcc_snd, List.nil_append] at h₁ h₂ ⊢
    rw [h₁, h₂]
    simp [List.append_assoc]

/-- The state after a batch is reachable from the starting state. -/
theorem foldl_stepAcc_reachable {S E : Type} (f : StepFn S E)
    (evs : List E) (acc : S × List Effect) :
    Reachable f acc.1 (evs.foldl (stepAcc f) acc).1 := by
  induction evs generalizing acc with
  | nil => exact Reachable.refl
  | cons e evs ih =>
    simp only [List.foldl_cons]
    have hstep : Reachable f acc.1 (stepAcc f acc e).1 := by
      simp only [stepAcc_fst]
      exact reachable_step f acc.1 e
    exact hstep.trans (ih (acc := stepAcc f acc e))

theorem runEvents_nil {S E : Type} (f : StepFn S E) (s : S) :
    runEvents f s [] = (s, []) :=
  rfl

theorem runEvents_singleton {S E : Type} (f : StepFn S E) (s : S) (e : E) :
    runEvents f s [e] = f s e := by
  simp [runEvents, stepAcc]

/-- State threading for one head event. -/
theorem runEvents_cons_state {S E : Type} (f : StepFn S E) (s : S) (e : E)
    (evs : List E) :
    (runEvents f s (e :: evs)).1 = (runEvents f (f s e).1 evs).1 := by
  unfold runEvents
  simp only [List.foldl_cons]
  exact foldl_stepAcc_state f evs (stepAcc f (s, []) e)

/-- The head event's effects come first, before the rest of the batch. -/
theorem runEvents_cons_effects {S E : Type} (f : StepFn S E) (s : S) (e : E)
    (evs : List E) :
    (runEvents f s (e :: evs)).2
      = (f s e).2 ++ (runEvents f (f s e).1 evs).2 := by
  unfold runEvents
  simp only [List.foldl_cons]
  have h := foldl_stepAcc_effects f evs (stepAcc f (s, []) e)
  simp only [stepAcc_fst, stepAcc_snd, List.nil_append] at h
  exact h

/-- Splitting a batch at an append point threads the state through. -/
theorem runEvents_state_append {S E : Type} (f : StepFn S E) (s : S)
    (evs₁ evs₂ : List E) :
    (runEvents f s (evs₁ ++ evs₂)).1
      = (runEvents f (runEvents f s evs₁).1 evs₂).1 := by
  unfold runEvents
  rw [foldl_stepAcc_append]
  exact foldl_stepAcc_state f evs₂ _

/-- Splitting a batch at an append point concatenates effects in order:
all effects of the first batch precede all effects of the second. -/
theorem runEvents_effects_order {S E : Type} (f : StepFn S E) (s : S)
    (evs₁ evs₂ : List E) :
    (runEvents f s (evs₁ ++ evs₂)).2
      = (runEvents f s evs₁).2
        ++ (runEvents f (runEvents f s evs₁).1 evs₂).2 := by
  unfold runEvents
  rw [foldl_stepAcc_append]
  exact foldl_stepAcc_effects f evs₂ _

/-- Effect counts add across an append split. -/
theorem effects_length_add {S E : Type} (f : StepFn S E) (s : S)
    (evs₁ evs₂ : List E) :
    (runEvents f s (evs₁ ++ evs₂)).2.length
      = (runEvents f s evs₁).2.length
        + (runEvents f (runEvents f s evs₁).1 evs₂).2.length := by
  rw [runEvents_effects_order, List.length_append]

/-- The state after a batch is reachable from the starting state. -/
theorem reachable_runEvents {S E : Type} {f : StepFn S E} {s : S}
    (evs : List E) : Reachable f s (runEvents f s evs).1 := by
  unfold runEvents
  exact foldl_stepAcc_reachable f evs (s, [])

/-- A step-preserved invariant holds after a whole batch of events. -/
theorem invariant_runEvents {S E : Type} {f : StepFn S E} {init : S}
    (P : S → Prop) (hinit : P init)
    (hstep : ∀ s e, P s → P (f s e).1) (evs : List E) :
    P (runEvents f init evs).1 :=
  invariant_preserved P hinit hstep (reachable_runEvents evs)

/-- Map every effect through `g`, preserving order and count.
Purely a list-level transform; `mapStep` lifts it to step functions. -/
def mapEffects (g : Effect → Effect) (effs : List Effect) : List Effect :=
  effs.map g

/-- Keep only effects satisfying `p`, preserving order. -/
def filterEffects (p : Effect → Bool) (effs : List Effect) : List Effect :=
  effs.filter p

@[simp] theorem mapEffects_length (g : Effect → Effect) (effs : List Effect) :
    (mapEffects g effs).length = effs.length := by
  simp [mapEffects]

theorem filterEffects_length_le (p : Effect → Bool) (effs : List Effect) :
    (filterEffects p effs).length ≤ effs.length := by
  induction effs with
  | nil => simp [filterEffects]
  | cons e effs ih =>
    unfold filterEffects at *
    simp only [List.filter_cons]
    split
    · simp only [List.length_cons]
      omega
    · simp only [List.length_cons]
      omega

/-- Lift an effect map to a step function: same state threading,
effects mapped. -/
def mapStep {S E : Type} (g : Effect → Effect) (f : StepFn S E) : StepFn S E :=
  fun s e => let r := f s e; (r.1, mapEffects g r.2)

/-- Lift an effect filter to a step function: same state threading,
effects filtered. -/
def filterStep {S E : Type} (p : Effect → Bool) (f : StepFn S E) : StepFn S E :=
  fun s e => let r := f s e; (r.1, filterEffects p r.2)

@[simp] theorem mapStep_fst {S E : Type} (g : Effect → Effect)
    (f : StepFn S E) (s : S) (e : E) :
    (mapStep g f s e).1 = (f s e).1 :=
  rfl

@[simp] theorem filterStep_fst {S E : Type} (p : Effect → Bool)
    (f : StepFn S E) (s : S) (e : E) :
    (filterStep p f s e).1 = (f s e).1 :=
  rfl

theorem mapStep_length {S E : Type} (g : Effect → Effect) (f : StepFn S E)
    (s : S) (e : E) :
    (mapStep g f s e).2.length = (f s e).2.length := by
  simp [mapStep]

theorem filterStep_length_le {S E : Type} (p : Effect → Bool) (f : StepFn S E)
    (s : S) (e : E) :
    (filterStep p f s e).2.length ≤ (f s e).2.length := by
  have h := filterEffects_length_le p (f s e).2
  simpa [filterStep] using h

end Rc.Step
