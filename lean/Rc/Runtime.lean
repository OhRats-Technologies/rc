import Rc.Step

/-!
All-Lean runtime glue: effect interpreter + event-loop shape over injected
shim operations. Shim ops are *parameters* (data in `ShimOps`), never axioms:
this module adds no axioms. The pure core emits `List Effect` (`Rc.Effects`);
`runEffects` executes them strictly in list order in `IO`, and the
persist-before-spawn enforcement lives here in the `IO` sequencing itself
(not merely in effect-list order): a `persistReplay` acked `false` is NOT
durable, is recorded, and its dependent `spawn` (group string = execId)
aborts instead of executing. `runEffectsModel` is the pure mirror over
abstract ack results; `model_effects_in_order` and
`model_spawn_after_failed_persist_aborts` pin that sequencing logic.
`driveModel` pins the pure event loop against `Rc.Step.runEvents`;
the `IO` `drive` fuses step + `runEffects` by construction. Honest scope:
no theorem here speaks about a real shim implementation (`IO` is opaque).

Shim contract (ack = true/`some` obligation / false consequence):
- persistReplay: atomic claim + fsync of replay filter before ack; false = not durable → id recorded failed, dependent spawn aborts, unrelated effects continue.
- persistLock: temp fsync + atomic rename + dir fsync before ack; false aborts batch here.
- persistScheduler: cursor fsync before ack (before any trigger); false aborts batch here.
- spawnGroup: group created atomically, `some` iff group exists, `none` = no partial group; failure aborts at spawn.
- signalGroup: signal delivered to whole live group before ack; false aborts batch.
- killGroup: kill tree, verify group empty (reap/poll to ESRCH) before ack; shim retries bounded internally, still-nonempty ⇒ false ⇒ batch abort ⇒ loop `aborted` ⇒ composition marks lost via next step/sync event, never silently continues.
- writeStdin: all bytes accepted by pipe before ack (exact bytes, no newline); false aborts, accepted prefix may be consumed — recovery via lost/sync event, not blind resend.
- resize: winsize applied before ack; false aborts batch.
- sendFrame: ciphertext framed+queued on control pipe before ack, plaintext never crosses; false aborts batch.
- armTimer: one-shot timer armed for absolute time before ack, firing is idempotent step event; false aborts batch.
- storePut: durable put fsynced before ack (CAS conflicts are the storage layer's); false aborts batch, retry is a later step.
- logDiag: best-effort sink; ack ignored by interpreter, never aborts execution work.

TODO proofs:
- `IO` sequencing equivalence (`runEffects` vs model) unstated: `IO` is opaque, would need a Hoare spec per op; ordering is by construction.
- `driveModel` abstracts effect execution as completing; fused abort-aware pure loop (thread model acks across steps, truncate on abort) is TODO — `IO` `drive` performs that fusion.
- Non-persist `IO` failures (`spawnGroup = none`, other Bool `false`) have no pure-model counterpart; model abstracts them as succeeding.
- `killGroup` bounded-retry policy and lost-marking live in shim/composition, unmodelled.
- Production fuel = ∞ is the caller re-invoking fuel-bounded `drive` (termination by fuel).
-/
namespace Rc.Runtime

/-- Native shim operations, injected as data. Ack `true`/`some` only after
the durability obligation in the module docstring is met. -/
structure ShimOps where
  persistReplay : String → ByteArray → IO Bool
  persistLock : ByteArray → Nat → IO Bool
  persistScheduler : String → ByteArray → IO Bool
  spawnGroup : String → ByteArray → IO (Option String)
  signalGroup : String → Signal → IO Bool
  killGroup : String → IO Bool
  writeStdin : String → ByteArray → IO Bool
  resize : String → Nat → Nat → IO Bool
  sendFrame : String → ByteArray → IO Bool
  armTimer : Time → IO Bool
  storePut : String → ByteArray → ByteArray → IO Bool
  logDiag : ByteArray → IO Bool

/-- Batch outcome. `abortedAt i eff`: that effect was NOT executed and no
later effect was either (`i` zero-based). -/
inductive RunOutcome where
  | completed
  | abortedAt (idx : Int) (eff : Effect)

/-- Next abstract ack from a persist-aligned list; exhausted = `false`
(fail closed: unrecorded persist is never durable). -/
def nextAck : List Bool → Bool × List Bool
  | [] => (false, [])
  | b :: bs => (b, bs)

/-- Pure interpreter with executed accumulator; acks consumed in order by
`persist*` effects only. `persistReplay` false records `failed` and
continues; a `spawn` in `failed` but not `acked` aborts unexecuted.
`persistLock`/`persistScheduler` false aborts here. Others assumed ok. -/
def runEffectsModelAux (acks : List Bool) (idx : Nat) (acked failed : List String)
    (executed : List Effect) : List Effect → List Effect × RunOutcome × List Bool
  | [] => (executed, .completed, acks)
  | eff :: rest =>
    match eff with
    | .persistReplay id _ =>
      if (nextAck acks).1 then runEffectsModelAux (nextAck acks).2 (idx + 1) (id :: acked) failed (executed ++ [eff]) rest
      else runEffectsModelAux (nextAck acks).2 (idx + 1) acked (id :: failed) (executed ++ [eff]) rest
    | .persistLock _ _ =>
      if (nextAck acks).1 then runEffectsModelAux (nextAck acks).2 (idx + 1) acked failed (executed ++ [eff]) rest
      else (executed, .abortedAt ↑idx eff, (nextAck acks).2)
    | .persistScheduler _ _ =>
      if (nextAck acks).1 then runEffectsModelAux (nextAck acks).2 (idx + 1) acked failed (executed ++ [eff]) rest
      else (executed, .abortedAt ↑idx eff, (nextAck acks).2)
    | .spawn group _ =>
      if group ∈ failed ∧ group ∉ acked then (executed, .abortedAt ↑idx eff, acks)
      else runEffectsModelAux acks (idx + 1) acked failed (executed ++ [eff]) rest
    | _ => runEffectsModelAux acks (idx + 1) acked failed (executed ++ [eff]) rest

/-- Pure model of `runEffects`: (executed prefix, outcome), in order. -/
def runEffectsModel (effs : List Effect) (acks : List Bool) :
    List Effect × RunOutcome :=
  let r := runEffectsModelAux acks 0 [] [] [] effs
  (r.1, r.2.1)

theorem runEffectsModelAux_prefix (acks : List Bool) (idx : Nat)
    (acked failed : List String) (executed : List Effect) (effs : List Effect) :
    (runEffectsModelAux acks idx acked failed executed effs).1
      <+: executed ++ effs := by
  induction effs generalizing acks idx acked failed executed with
  | nil => simp [runEffectsModelAux]
  | cons eff rest ih =>
    have cont : ∀ (a : List Bool) (ac fa : List String) (e : Effect),
        (runEffectsModelAux a (idx + 1) ac fa (executed ++ [e]) rest).1
          <+: executed ++ e :: rest := by
      intro a ac fa e
      simpa [List.append_assoc] using
        ih (acks := a) (idx := idx + 1) (acked := ac) (failed := fa)
          (executed := executed ++ [e])
    cases eff with
    | persistReplay id filt =>
      simp only [runEffectsModelAux]; split <;> exact cont _ _ _ _
    | persistLock snap gen =>
      simp only [runEffectsModelAux]; split
      · exact cont _ _ _ _
      · exact ⟨_, rfl⟩
    | persistScheduler sid cur =>
      simp only [runEffectsModelAux]; split
      · exact cont _ _ _ _
      · exact ⟨_, rfl⟩
    | spawn group plan =>
      simp only [runEffectsModelAux]; split
      · exact ⟨_, rfl⟩
      · exact cont _ _ _ _
    | signalGroup g sig => simp only [runEffectsModelAux]; exact cont _ _ _ _
    | killGroup g => simp only [runEffectsModelAux]; exact cont _ _ _ _
    | writeStdin id bs => simp only [runEffectsModelAux]; exact cont _ _ _ _
    | resize id c r => simp only [runEffectsModelAux]; exact cont _ _ _ _
    | sendFrame sess ct => simp only [runEffectsModelAux]; exact cont _ _ _ _
    | armTimer t => simp only [runEffectsModelAux]; exact cont _ _ _ _
    | storePut b k v => simp only [runEffectsModelAux]; exact cont _ _ _ _
    | logDiag bs => simp only [runEffectsModelAux]; exact cont _ _ _ _

/-- Effects execute in order: executed list is always a batch prefix. -/
theorem model_effects_in_order (effs : List Effect) (acks : List Bool) :
    (runEffectsModel effs acks).1 <+: effs := by
  have h := runEffectsModelAux_prefix acks 0 [] [] [] effs
  simpa [runEffectsModel] using h

/-- Spawn-after-failed-persist aborts: ack false = NOT durable, so the
dependent spawn (group = execId) is refused; only the persist executed. -/
theorem model_spawn_after_failed_persist_aborts {id : String} {filt plan : ByteArray}
    {rest : List Effect} {acks : List Bool} :
    runEffectsModel (Effect.persistReplay id filt :: Effect.spawn id plan :: rest)
        (false :: acks)
      = ([Effect.persistReplay id filt], RunOutcome.abortedAt 1 (Effect.spawn id plan)) := by
  simp [runEffectsModel, runEffectsModelAux, nextAck]

/-- Acked persist, then spawn proceeds: ReplayRegistry.start shape completes. -/
theorem model_spawn_after_acked_persist_completes {id : String}
    {filt plan : ByteArray} {acks : List Bool} :
    runEffectsModel [Effect.persistReplay id filt, Effect.spawn id plan] (true :: acks)
      = ([Effect.persistReplay id filt, Effect.spawn id plan], RunOutcome.completed) := by
  simp [runEffectsModel, runEffectsModelAux, nextAck]

/-- `IO` interpreter: fold in order threading acked/failed replay ids.
`persistReplay` false defers to the spawn gate; `persistLock`/
`persistScheduler` false, `spawnGroup` none, other Bool false abort here;
`logDiag` ack ignored. -/
def runEffectsAux (ops : ShimOps) : Nat → List String → List String →
    List Effect → IO RunOutcome
  | _, _, _, [] => pure .completed
  | idx, acked, failed, eff :: rest =>
    match eff with
    | .persistReplay id filt =>
      ops.persistReplay id filt >>= fun ack => if ack then runEffectsAux ops (idx + 1) (id :: acked) failed rest else runEffectsAux ops (idx + 1) acked (id :: failed) rest
    | .persistLock snap gen =>
      ops.persistLock snap gen >>= fun ack => if ack then runEffectsAux ops (idx + 1) acked failed rest else pure (.abortedAt ↑idx eff)
    | .persistScheduler sid cur =>
      ops.persistScheduler sid cur >>= fun ack => if ack then runEffectsAux ops (idx + 1) acked failed rest else pure (.abortedAt ↑idx eff)
    | .spawn group plan =>
      if group ∈ failed ∧ group ∉ acked then pure (.abortedAt ↑idx eff)
      else ops.spawnGroup group plan >>= fun h => match h with
        | none => pure (.abortedAt ↑idx eff)
        | some _ => runEffectsAux ops (idx + 1) acked failed rest
    | .signalGroup group sig =>
      ops.signalGroup group sig >>= fun ack => if ack then runEffectsAux ops (idx + 1) acked failed rest else pure (.abortedAt ↑idx eff)
    | .killGroup group =>
      ops.killGroup group >>= fun ack => if ack then runEffectsAux ops (idx + 1) acked failed rest else pure (.abortedAt ↑idx eff)
    | .writeStdin execId bytes =>
      ops.writeStdin execId bytes >>= fun ack => if ack then runEffectsAux ops (idx + 1) acked failed rest else pure (.abortedAt ↑idx eff)
    | .resize execId cols rows =>
      ops.resize execId cols rows >>= fun ack => if ack then runEffectsAux ops (idx + 1) acked failed rest else pure (.abortedAt ↑idx eff)
    | .sendFrame sess ct =>
      ops.sendFrame sess ct >>= fun ack => if ack then runEffectsAux ops (idx + 1) acked failed rest else pure (.abortedAt ↑idx eff)
    | .armTimer t =>
      ops.armTimer t >>= fun ack => if ack then runEffectsAux ops (idx + 1) acked failed rest else pure (.abortedAt ↑idx eff)
    | .storePut bucket key val =>
      ops.storePut bucket key val >>= fun ack => if ack then runEffectsAux ops (idx + 1) acked failed rest else pure (.abortedAt ↑idx eff)
    | .logDiag bs =>
      ops.logDiag bs >>= fun _ => runEffectsAux ops (idx + 1) acked failed rest

/-- Execute a batch of effects in order via the injected shim. -/
def runEffects (ops : ShimOps) (effs : List Effect) : IO RunOutcome :=
  runEffectsAux ops 0 [] [] effs

/-- Event-loop state: pure state plus steps executed. -/
structure LoopState (S : Type) where
  state : S
  steps : Nat
deriving Repr

/-- Why the loop stopped: drained, fuel exhausted, or effect abort (loop
state already includes the aborting step; see `drive`). -/
inductive LoopOutcome (S : Type) where
  | drained (ls : LoopState S)
  | fuelExhausted (ls : LoopState S)
  | aborted (ls : LoopState S) (idx : Int) (eff : Effect)

/-- Next-event source, injected as data: `none` = drained/closed. -/
abbrev EventSource (E : Type) := IO (Option E)

def driveAux {S E : Type} (f : Rc.Step.StepFn S E) (ops : ShimOps)
    (src : EventSource E) : Nat → LoopState S → IO (LoopOutcome S)
  | 0, ls => pure (.fuelExhausted ls)
  | fuel + 1, ls =>
    src >>= fun ev =>
      match ev with
      | none => pure (.drained ls)
      | some e =>
        let r := f ls.state e
        runEffects ops r.2 >>= fun out =>
          match out with
          | .completed => driveAux f ops src fuel ⟨r.1, ls.steps + 1⟩
          | .abortedAt idx eff => pure (.aborted ⟨r.1, ls.steps + 1⟩ idx eff)

/-- Fuel-bounded event loop: pull event, apply pure step, execute its
effects in order, repeat. Terminates by fuel; production fuel = ∞ is the
caller re-invoking `drive`. On abort the step's transition stands/counted. -/
def drive {S E : Type} (f : Rc.Step.StepFn S E) (init : S) (ops : ShimOps)
    (src : EventSource E) (fuel : Nat) : IO (LoopOutcome S) :=
  driveAux f ops src fuel ⟨init, 0⟩

/-- Pure event-loop model: at most `fuel` events, state threaded, effects
concatenated in event order. Abstracts effect execution as completing. -/
def driveModel {S E : Type} (f : Rc.Step.StepFn S E) (s : S) (evs : List E)
    (fuel : Nat) : LoopState S × List Effect :=
  match fuel, evs with
  | _, [] => (⟨s, 0⟩, [])
  | 0, _ :: _ => (⟨s, 0⟩, [])
  | fuel + 1, e :: evs =>
    let rest := driveModel f (f s e).1 evs fuel
    (⟨rest.1.state, rest.1.steps + 1⟩, (f s e).2 ++ rest.2)
termination_by fuel

/-- The pure loop executes at most `fuel` steps. -/
theorem driveModel_steps_le_fuel {S E : Type} (f : Rc.Step.StepFn S E) (s : S)
    (evs : List E) (fuel : Nat) :
    (driveModel f s evs fuel).1.steps ≤ fuel := by
  induction fuel generalizing s evs with
  | zero => cases evs <;> simp [driveModel]
  | succ n ih =>
    cases evs with
    | nil => simp [driveModel]
    | cons e evs =>
      have h := ih (s := (f s e).1) (evs := evs)
      simp only [driveModel]
      omega

/-- With fuel for the whole batch, `driveModel` is exactly
`Rc.Step.runEvents`: same state, same effects in order (via
`runEvents_effects_order` at the head split), steps = batch length. -/
theorem driveModel_eq_runEvents {S E : Type} (f : Rc.Step.StepFn S E) (s : S)
    (evs : List E) {fuel : Nat} (hfuel : evs.length ≤ fuel) :
    (driveModel f s evs fuel).1.state = (Rc.Step.runEvents f s evs).1
    ∧ (driveModel f s evs fuel).2 = (Rc.Step.runEvents f s evs).2
    ∧ (driveModel f s evs fuel).1.steps = evs.length := by
  induction evs generalizing s fuel with
  | nil => cases fuel <;> simp [driveModel, Rc.Step.runEvents]
  | cons e evs ih =>
    cases fuel with
    | zero => simp at hfuel
    | succ n =>
      have hlen : evs.length ≤ n := by simpa using hfuel
      obtain ⟨hs, he, hn⟩ := ih (s := (f s e).1) (fuel := n) hlen
      have hord := Rc.Step.runEvents_effects_order f s [e] evs
      rw [Rc.Step.runEvents_singleton] at hord
      refine ⟨?_, ?_, ?_⟩
      · simp [driveModel, Rc.Step.runEvents_cons_state, hs]
      · simp only [driveModel]
        rw [he]
        exact hord.symm
      · simp [driveModel, hn]

end Rc.Runtime
