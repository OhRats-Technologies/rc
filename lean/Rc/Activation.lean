import Rc.FFI
import Rc.Effects

/-!
Activation journal recovery FSM (fixes the incoherent Windows recovery).
Go bug: `pkg/update/replace_windows.go:recoverPending` (and `Recover-InterruptedActivation`
in `public/install.ps1`) roll the pointer back to `previous` *unconditionally* when a journal
exists, discarding the target digest the journal records. Crash after the stable write (or
after scheduling the post-exit copy) and the stable exe is the new target while recovery
repoints to previous: pointer/stable/dirs disagree, unchecked.

Here version dir, pointer, stable exe, and journal are separate files with no multi-file
atomicity, so a crash may leave any durable subset. `recover` trusts only digests in the
fresh `WorldView`, never the stale/incoherent pointer, phase ordering, or journal snapshot
— except `phase = done` (recovery already completed), which is `noOp`. Rules in order:
(1) done → `noOp`; (2) target dir present with matching digest → `rollForward` (shim
idempotently finishes lagging pointer/stable/post-exit steps — the pointer-old/stable-new
case lands here); (3) else matching previous dir → `restorePrevious` (+ clean mismatched
target dir); (4) else stable digest `= previousDigest` → `restorePrevious` from the stable
copy; (5) else `errorNoPrevious` (preserve state, activate nothing unverified). `rollForward`
cleans all dirs except target+previous; GC (`gcKeep`) keeps exactly current+previous.

TODO integration: shim hashes real dirs/stable to build `WorldView`, executes decisions via per-file atomic writes, recreates a previous dir from stable when rule 4 fires without one.
TODO proofs: exhaustive reachability of (phase, pointer, stable) from the shim write sequence (examples below cover every named crash point on representative worlds).
-/
namespace Rc.Activation

/-- Durable journal progress; `done` = decision executed, journal clear pending. -/
inductive Phase where
  | staged | componentsCommitted | binaryCommitted | done
deriving DecidableEq, Repr

/-- One staged/installed version directory: name + verified content digest. -/
structure VersionDir where
  version : String
  digest : ByteArray
deriving DecidableEq

/-- Durable activation journal. `stableDigest`/`pointerVersion` are
snapshots that may be stale after a crash; `recover` ignores them. -/
structure Journal where
  phase : Phase
  targetVersion : String
  targetDigest : ByteArray
  previousVersion : String
  previousDigest : ByteArray
  stableDigest : Option ByteArray
  pointerVersion : Option String
deriving DecidableEq

/-- Fresh observations: on-disk (name, digest) dirs, stable digest if readable. -/
structure WorldView where
  versionsPresent : List (String × ByteArray)
  stableDigest : Option ByteArray
deriving DecidableEq

/-- Named crash points, plus `recovered` (decision executed, journal done). -/
inductive CrashPoint where
  | crashAfterStaging | crashAfterJournal | crashAfterComponents
  | crashAfterPointerFlip | crashAfterStableWrite
  | crashAfterPostExitCopyScheduled | recovered
deriving DecidableEq, Repr

/-- Journal phase durable at each crash point. Pointer flip and stable/post-exit writes
are all `binaryCommitted`: separate files, any durable subset may survive. -/
def phaseAtCrash : CrashPoint → Phase
  | .crashAfterStaging | .crashAfterJournal => .staged
  | .crashAfterComponents => .componentsCommitted
  | .crashAfterPointerFlip | .crashAfterStableWrite | .crashAfterPostExitCopyScheduled =>
    .binaryCommitted
  | .recovered => .done

/-- Primary decision. Secondary `cleanupOrphan`s come from
`cleanupAfter`/`cleanupDecisions`, keeping the activated version unambiguous. -/
inductive RecoveryDecision where
  | rollForward (version : String) (digest : ByteArray)
  | restorePrevious (version : String) (digest : ByteArray)
  | cleanupOrphan (version : String)
  | noOp
  | errorNoPrevious
deriving DecidableEq

/-- Digest-verified recovery: never activates a (version, digest) pair
not observed matching in `versionsPresent` (or the previous stable digest). -/
def recover (j : Journal) (w : WorldView) : RecoveryDecision :=
  if j.phase = .done then .noOp
  else if (j.targetVersion, j.targetDigest) ∈ w.versionsPresent then
    .rollForward j.targetVersion j.targetDigest
  else if (j.previousVersion, j.previousDigest) ∈ w.versionsPresent then
    .restorePrevious j.previousVersion j.previousDigest
  else if w.stableDigest = some j.previousDigest then
    .restorePrevious j.previousVersion j.previousDigest
  else .errorNoPrevious

/-- Dirs to delete after the primary decision. `rollForward` keeps target (new current)
and previous (rollback); `restorePrevious` deletes only a mismatched target dir. -/
def cleanupAfter (j : Journal) (w : WorldView) (dec : RecoveryDecision) : List String :=
  match dec with
  | .rollForward _ _ => (w.versionsPresent.map Prod.fst).filter
      (fun v => decide (v ≠ j.targetVersion ∧ v ≠ j.previousVersion))
  | .restorePrevious _ _ =>
      if w.versionsPresent.any (fun p => decide (p.1 = j.targetVersion ∧ p.2 ≠ j.targetDigest))
      then [j.targetVersion] else []
  | .cleanupOrphan v => [v]
  | .noOp => []
  | .errorNoPrevious => []

/-- Same cleanups as decisions, for shims executing a decision list. -/
def cleanupDecisions (j : Journal) (w : WorldView) (dec : RecoveryDecision) :
    List RecoveryDecision :=
  (cleanupAfter j w dec).map RecoveryDecision.cleanupOrphan

/-- GC retention: keep exactly `current` and `previous` version names. -/
def gcKeep (current previous : String) (allVersions : List String) : List String :=
  allVersions.filter (fun v => decide (v = current ∨ v = previous))

/-- WorldView pairs materialised as named version dirs. -/
def versionDirs (w : WorldView) : List VersionDir :=
  w.versionsPresent.map (fun p => ⟨p.1, p.2⟩)

theorem mem_versionDirs {w : WorldView} {vd : VersionDir} :
    vd ∈ versionDirs w ↔ (vd.version, vd.digest) ∈ w.versionsPresent := by
  constructor
  · intro h; obtain ⟨p, hp, rfl⟩ := List.mem_map.mp h; exact hp
  · intro h; exact List.mem_map.mpr ⟨(vd.version, vd.digest), h, rfl⟩

/-- Classification: every outcome is done-noOp, a digest-matching
roll-forward, a digest-matching restore (dir or stable), or error. -/
theorem recover_preserves_previous_availability {j : Journal} {w : WorldView} :
    (j.phase = .done ∧ recover j w = .noOp) ∨
    (recover j w = .rollForward j.targetVersion j.targetDigest ∧
      (j.targetVersion, j.targetDigest) ∈ w.versionsPresent) ∨
    (recover j w = .restorePrevious j.previousVersion j.previousDigest ∧
      ((j.previousVersion, j.previousDigest) ∈ w.versionsPresent ∨
        w.stableDigest = some j.previousDigest)) ∨
    recover j w = .errorNoPrevious := by
  by_cases hd : j.phase = .done
  · exact Or.inl ⟨hd, by simp [recover, hd]⟩
  by_cases ht : (j.targetVersion, j.targetDigest) ∈ w.versionsPresent
  · exact Or.inr (Or.inl ⟨by simp [recover, hd, ht], ht⟩)
  by_cases hp : (j.previousVersion, j.previousDigest) ∈ w.versionsPresent
  · exact Or.inr (Or.inr (Or.inl ⟨by simp [recover, hd, ht, hp], Or.inl hp⟩))
  by_cases hs : w.stableDigest = some j.previousDigest
  · exact Or.inr (Or.inr (Or.inl ⟨by simp [recover, hd, ht, hp, hs], Or.inr hs⟩))
  · exact Or.inr (Or.inr (Or.inr (by simp [recover, hd, ht, hp, hs])))

/-- `rollForward` only names a pair observed digest-matching on disk. -/
theorem recover_never_activates_mismatched {j : Journal} {w : WorldView}
    {v : String} {d : ByteArray} (h : recover j w = .rollForward v d) :
    (v, d) ∈ w.versionsPresent := by
  rcases recover_preserves_previous_availability (j := j) (w := w) with
    ⟨-, hno⟩ | ⟨hfw, hmem⟩ | ⟨hr, -⟩ | herr
  · rw [hno] at h; cases h
  · rw [hfw] at h; injection h with hv hd; subst hv; subst hd; exact hmem
  · rw [hr] at h; cases h
  · rw [herr] at h; cases h

/-- `restorePrevious` only names the journal's previous pair, backed by
a matching previous dir or by the stable exe digest. -/
theorem recover_restorePrevious_matches {j : Journal} {w : WorldView}
    {v : String} {d : ByteArray} (h : recover j w = .restorePrevious v d) :
    v = j.previousVersion ∧ d = j.previousDigest ∧
      ((v, d) ∈ w.versionsPresent ∨ w.stableDigest = some d) := by
  rcases recover_preserves_previous_availability (j := j) (w := w) with
    ⟨-, hno⟩ | ⟨hfw, -⟩ | ⟨hr, hmem⟩ | herr
  · rw [hno] at h; cases h
  · rw [hfw] at h; cases h
  · rw [hr] at h; injection h with hv hd; subst hv; subst hd; exact ⟨rfl, rfl, hmem⟩
  · rw [herr] at h; cases h

/-- `errorNoPrevious` only when nothing verifies: not done, no matching
target, no matching previous, stable is not the previous digest. -/
theorem recover_errorNoPrevious_sound {j : Journal} {w : WorldView}
    (h : recover j w = .errorNoPrevious) :
    j.phase ≠ .done ∧ (j.targetVersion, j.targetDigest) ∉ w.versionsPresent ∧
    (j.previousVersion, j.previousDigest) ∉ w.versionsPresent ∧
    w.stableDigest ≠ some j.previousDigest := by
  by_cases hd : j.phase = .done
  · rw [show recover j w = .noOp from by simp [recover, hd]] at h; cases h
  by_cases ht : (j.targetVersion, j.targetDigest) ∈ w.versionsPresent
  · rw [show recover j w = .rollForward j.targetVersion j.targetDigest from
      by simp [recover, hd, ht]] at h; cases h
  by_cases hp : (j.previousVersion, j.previousDigest) ∈ w.versionsPresent
  · rw [show recover j w = .restorePrevious j.previousVersion j.previousDigest from
      by simp [recover, hd, ht, hp]] at h; cases h
  by_cases hs : w.stableDigest = some j.previousDigest
  · rw [show recover j w = .restorePrevious j.previousVersion j.previousDigest from
      by simp [recover, hd, ht, hp, hs]] at h; cases h
  · exact ⟨hd, ht, hp, hs⟩

/-- A completed (`done`) journal is a no-op in every world. -/
theorem done_phase_noop {j : Journal} {w : WorldView} (h : j.phase = .done) :
    recover j w = .noOp := by simp [recover, h]

theorem cleanupAfter_rollForward_keeps {j : Journal} {w : WorldView}
    {v : String} {d : ByteArray} {x : String}
    (hx : x ∈ cleanupAfter j w (.rollForward v d)) :
    x ≠ j.targetVersion ∧ x ≠ j.previousVersion := by
  simp only [cleanupAfter, List.mem_filter, List.mem_map, decide_eq_true_eq] at hx
  obtain ⟨⟨_, -, rfl⟩, h1, h2⟩ := hx; exact ⟨h1, h2⟩

theorem gcKeep_exact {current previous v : String} {allVersions : List String} :
    v ∈ gcKeep current previous allVersions ↔
      v ∈ allVersions ∧ (v = current ∨ v = previous) := by simp [gcKeep]

theorem gc_keeps_current_and_previous {current previous : String}
    {allVersions : List String} (hc : current ∈ allVersions)
    (hp : previous ∈ allVersions) :
    current ∈ gcKeep current previous allVersions ∧
    previous ∈ gcKeep current previous allVersions :=
  ⟨gcKeep_exact.mpr ⟨hc, Or.inl rfl⟩, gcKeep_exact.mpr ⟨hp, Or.inr rfl⟩⟩

theorem gcKeep_only {current previous v : String} {allVersions : List String}
    (h : v ∈ gcKeep current previous allVersions) : v = current ∨ v = previous :=
  (gcKeep_exact.mp h).2

theorem phaseAtCrash_matrix :
    phaseAtCrash .crashAfterStaging = .staged ∧ phaseAtCrash .crashAfterJournal = .staged ∧
    phaseAtCrash .crashAfterComponents = .componentsCommitted ∧
    phaseAtCrash .crashAfterPointerFlip = .binaryCommitted ∧
    phaseAtCrash .crashAfterStableWrite = .binaryCommitted ∧
    phaseAtCrash .crashAfterPostExitCopyScheduled = .binaryCommitted ∧
    phaseAtCrash .recovered = .done := by decide

-- Crash-point matrix fixtures: previous 1.0.0, target 2.0.0.
def dPrev : ByteArray := ⟨#[1, 0, 1]⟩
def dTarget : ByteArray := ⟨#[2, 0, 2]⟩
def dWrong : ByteArray := ⟨#[9, 9, 9]⟩

/-- Base journal (field order as declared): binary committed, pointer at previous. -/
def exJournal : Journal := ⟨.binaryCommitted, "2.0.0", dTarget, "1.0.0", dPrev,
  some dPrev, some "1.0.0"⟩

/-- Verified target+previous dirs, stable already the new target, one stray dir. -/
def exWorld : WorldView := ⟨[("2.0.0", dTarget), ("1.0.0", dPrev), ("0.9.0", dWrong)],
  some dTarget⟩

/-- Target dir digest-mismatched; previous verified; stable is previous. -/
def exWorldMismatched : WorldView := ⟨[("2.0.0", dWrong), ("1.0.0", dPrev)], some dPrev⟩

/-- Go incoherent case fixed: crash after stable write, pointer still old,
stable digest already new target → roll forward (Go would repoint to previous). -/
theorem crashAfterStableWrite_rollsForward_despite_old_pointer :
    recover exJournal exWorld = .rollForward "2.0.0" dTarget := by decide

/-- Mismatched target never activates: restore the verified previous. -/
theorem mismatched_target_restores_previous :
    recover { exJournal with phase := .componentsCommitted } exWorldMismatched =
    .restorePrevious "1.0.0" dPrev := by decide

/-- …and the mismatched target dir is the orphan to clean up. -/
theorem mismatched_target_cleanup_orphan :
    cleanupDecisions { exJournal with phase := .componentsCommitted } exWorldMismatched
      (.restorePrevious "1.0.0" dPrev) = [.cleanupOrphan "2.0.0"] := by decide

/-- Crash after staging, target dir absent: restore previous. -/
theorem crashAfterStaging_restores_previous_when_target_absent :
    recover { exJournal with phase := .staged }
      ⟨[("1.0.0", dPrev)], some dPrev⟩ = .restorePrevious "1.0.0" dPrev := by decide

/-- Crash after journal write, target dir verified: roll forward. -/
theorem crashAfterJournal_rollsForward_when_target_verified :
    recover { exJournal with phase := .staged } ⟨exWorld.versionsPresent, some dPrev⟩ =
    .rollForward "2.0.0" dTarget := by decide

/-- Crash after pointer flip, stable lagging: roll forward, shim finishes stable. -/
theorem crashAfterPointerFlip_rollsForward_when_stable_lags :
    recover { exJournal with pointerVersion := some "2.0.0" }
      ⟨exWorld.versionsPresent, some dPrev⟩ = .rollForward "2.0.0" dTarget := by decide

/-- Crash after post-exit copy scheduled (stable unreadable): roll forward, shim reschedules copy. -/
theorem crashAfterPostExitCopyScheduled_rollsForward :
    recover { exJournal with pointerVersion := some "2.0.0" }
      ⟨exWorld.versionsPresent, none⟩ = .rollForward "2.0.0" dTarget := by decide

/-- Fallback: previous dir gone, stable exe hashes to previous digest. -/
theorem stable_previous_fallback_restores_without_previous_dir :
    recover exJournal ⟨[("2.0.0", dWrong)], some dPrev⟩ =
    .restorePrevious "1.0.0" dPrev := by decide

/-- Nothing verified: error, never a guessed activation. -/
theorem no_verified_previous_is_error :
    recover exJournal ⟨[("2.0.0", dWrong)], some dTarget⟩ = .errorNoPrevious ∧
    recover exJournal ⟨[], none⟩ = .errorNoPrevious := by decide

/-- Roll-forward cleanup deletes strays only, keeping target+previous. -/
theorem rollForward_cleanup_keeps_target_and_previous :
    cleanupAfter exJournal exWorld (.rollForward "2.0.0" dTarget) = ["0.9.0"] := by decide

/-- GC keeps exactly current+previous, in on-disk order. -/
theorem gcKeep_example :
    gcKeep "2.0.0" "1.0.0" ["2.0.0", "1.0.0", "0.9.0", "0.8.0"] =
    ["2.0.0", "1.0.0"] := by decide
end Rc.Activation
