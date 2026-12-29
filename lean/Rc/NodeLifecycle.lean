import Rc.Effects
import Rc.LockAuthority

/-!
Node connect/reconnect lifecycle: the erase transitions `Rc.LockAuthority`
intentionally lacks. `applyTransition`/`initializeLock` never produce
`missing` and never clear enrollment — a lock can only be erased here, by an
authenticated server tombstone (410) or an explicit local uninstall. This
fixes the Go failure mode where a generic 404 (unknown device: server/DB
mistake) could erase a locked Node.

Composition contract (decoupled — this module never re-verifies crypto):
- `lockSyncApplied (some newLock)`: `newLock` MUST be the exact success
  output of `LockAuthority.applyTransition`/`applyWithEffect` on the current
  lock. Shape is re-checked defense-in-depth: only a `.locked` result, only
  in phase `.locked`, is accepted; anything else is a no-op. The accepted
  effect `persistLock (canonicalEncode snap) gen` coincides with
  `applyWithEffect`'s for genuine transitions
  (`lockSyncApplied_matches_applyWithEffect`).
- `enrollNew (some newLock)`: `newLock` MUST be a success output of
  `LockAuthority.initializeLock` (fresh TOFU); accepted only from
  `unbootstrapped`/`erased` with lock `.missing` — never overwrites a lock.
- `status410TombstoneAuthenticated b`: `b` MUST be the shim's Ed25519
  tombstone-verification result. Unauthenticated 410 never erases: from
  `locked` it moves to `revokedPending` (suspicion noted; lock/enrollment/
  service preserved, lock sync frozen).
- `helloSent gen hash`: outbound only, a step no-op; the shim builds the
  payload from the current lock (`generationOf`/`hash`).

Shim obligations (NOT in the `Rc.Effect` vocabulary — deliberately no local
effect type and no `logDiag` abuse): on entering `erasedState`
(authenticated 410) or `uninstalledState` (`localUninstall`) the shim MUST
clear `device.json` + `lock.json`, uninstall the background service, tear
down remote processes, and stop/exit. The Lean-side guarantee is the state
transition itself (theorems below). Symmetrically, `enrollNew` is delivered
only after enrollment + service installation succeeded (its accepted branch
sets `enrollment := true`, `service := true`). Retry-forever on
404/401/transportError is the transport loop outside this pure core.

TODO proofs: reachable-state invariant by induction over step sequences
(phase↔lock/enrollment/service consistency, e.g. `locked` ⇒ enrollment ∧
service ∧ `lockIsLocked`); `helloSent` payload agreement with
`generationOf`/`hash` of the current lock; multi-step `revokedPending` exit
classification. TODO (not here): tombstone payload/signature format and its
Ed25519 verification (shim, via `Rc.FFI`); service-manager/OS calls;
`initializeLock` success characterization (no iff theorem in LockAuthority).
-/
namespace Rc.NodeLifecycle

open Rc.LockAuthority (LockState)

/-- Lifecycle phase tag. The snapshot itself lives in `State.lock`;
`locked` here is the phase in which lock sync is accepted. -/
inductive NodePhase where
  | unbootstrapped
  | locked
  | revokedPending -- unauthenticated 410 seen; preserved, awaiting authentic tombstone
  | erased -- authenticated tombstone processed (or post-erase terminal state)
deriving DecidableEq, Repr

/-- Node-local lifecycle state. `enrollment` = device enrollment present
(`device.json`); `service` = background service installed. -/
structure State where
  lock : LockState
  enrollment : Bool
  service : Bool
  phase : NodePhase
deriving DecidableEq

/-- Post-410-authenticated state: lock missing, enrollment/service cleared. -/
def erasedState : State := ⟨.missing, false, false, .erased⟩

/-- Post-local-uninstall state: lock missing, enrollment/service cleared,
back to pristine `unbootstrapped` (distinct from server-revoked `erased`). -/
def uninstalledState : State := ⟨.missing, false, false, .unbootstrapped⟩

def lockIsLocked : LockState → Bool
  | .locked _ _ _ _ => true
  | _ => false

inductive Event where
  | helloSent (generation : Nat) (lockHash : ByteArray)
  | lockSyncApplied (newLock : Option LockState) -- `some` = LockAuthority success output
  | status410TombstoneAuthenticated (authenticated : Bool) -- shim-verified tombstone signature
  | status404Unknown -- generic unknown-device: NEVER erases (server/DB mistake)
  | status401AuthFail
  | transportError
  | localUninstall
  | enrollNew (newLock : Option LockState) -- `some` = fresh-TOFU success output
deriving DecidableEq

/-- One lifecycle step. Emits `persistLock` exactly when a `.locked` result
is adopted (sync or enroll); every other branch emits `[]` — clearing
enrollment/uninstalling the service are shim obligations (see header). -/
def step (s : State) : Event → State × List Rc.Effect
  | .helloSent _ _ => (s, [])
  | .lockSyncApplied newLock =>
      match s.phase, newLock with
      | .locked, some (.locked snap origin rpId gen) =>
          ({ s with lock := .locked snap origin rpId gen, phase := .locked },
            [.persistLock (LockAuthority.canonicalEncode snap) gen])
      | _, _ => (s, [])
  | .status410TombstoneAuthenticated authenticated =>
      if authenticated then
        (erasedState, [])
      else
        match s.phase with
        | .locked => ({ s with phase := .revokedPending }, [])
        | _ => (s, [])
  | .status404Unknown => (s, [])
  | .status401AuthFail => (s, [])
  | .transportError => (s, [])
  | .localUninstall => (uninstalledState, [])
  | .enrollNew newLock =>
      match s.phase, s.lock, newLock with
      | .erased, .missing, some (.locked snap origin rpId gen) =>
          (⟨.locked snap origin rpId gen, true, true, .locked⟩,
            [.persistLock (LockAuthority.canonicalEncode snap) gen])
      | .unbootstrapped, .missing, some (.locked snap origin rpId gen) =>
          (⟨.locked snap origin rpId gen, true, true, .locked⟩,
            [.persistLock (LockAuthority.canonicalEncode snap) gen])
      | _, _, _ => (s, [])

/-! ### Theorems -/

theorem helloSent_noop (s : State) (g : Nat) (h : ByteArray) :
    step s (.helloSent g h) = (s, []) := rfl

/-- Authenticated 410 is the server-driven erase path: lock missing,
enrollment and service cleared, phase `erased`. -/
theorem status410_authenticated_erases (s : State) :
    step s (.status410TombstoneAuthenticated true) = (erasedState, []) := by
  simp [step]

/-- Unauthenticated 410 never erases anything (spoofed/stale tombstone):
lock, enrollment, and service are all preserved in every phase. -/
theorem status410_unauthenticated_preserves (s : State) :
    (step s (.status410TombstoneAuthenticated false)).1.lock = s.lock ∧
    (step s (.status410TombstoneAuthenticated false)).1.enrollment = s.enrollment ∧
    (step s (.status410TombstoneAuthenticated false)).1.service = s.service := by
  cases hphase : s.phase <;> simp [step, hphase]

/-- 404/401/transport failure: exact no-op — lock (and everything) preserved,
so the transport loop retries forever against a locked Node. -/
theorem unknown_preserves_lock (s : State) {ev : Event}
    (h : ev = .status404Unknown ∨ ev = .status401AuthFail ∨ ev = .transportError) :
    (step s ev).1.lock = s.lock ∧ (step s ev).1 = s ∧ (step s ev).2 = [] := by
  rcases h with rfl | rfl | rfl <;> simp [step]

/-- Enrollment can only go true → false via an (authenticated, in the
effective case) 410 or a local uninstall. Every other event preserves or
sets enrollment. -/
theorem erase_only_on_410_or_uninstall (s : State) (ev : Event)
    (h1 : s.enrollment = true) (h2 : (step s ev).1.enrollment = false) :
    (∃ b, ev = .status410TombstoneAuthenticated b) ∨ ev = .localUninstall := by
  cases ev with
  | helloSent _ _ => simp [step, h1] at h2
  | lockSyncApplied newLock =>
      cases newLock with
      | none => simp [step, h1] at h2
      | some newLock =>
          cases newLock with
          | locked snap origin rpId gen =>
              cases hphase : s.phase <;> simp [step, hphase, h1] at h2
          | missing => simp [step, h1] at h2
          | corrupt => simp [step, h1] at h2
  | status410TombstoneAuthenticated authenticated =>
      exact Or.inl ⟨authenticated, rfl⟩
  | status404Unknown => simp [step, h1] at h2
  | status401AuthFail => simp [step, h1] at h2
  | transportError => simp [step, h1] at h2
  | localUninstall => exact Or.inr rfl
  | enrollNew newLock =>
      cases newLock with
      | none => simp [step, h1] at h2
      | some newLock =>
          cases newLock <;> cases hphase : s.phase <;> cases hlock : s.lock <;>
            simp [step, hphase, hlock, h1] at h2

/-- A lock-sync result can never erase a locked Node: phase stays `locked`,
enrollment is preserved, and the lock stays `.locked` (adopted new snapshot
or previous one) whatever `Option`/`LockState` was supplied. -/
theorem locked_never_erased_by_sync (s : State) (hs : s.phase = .locked)
    (hlock : lockIsLocked s.lock = true) (newLock : Option LockState) :
    (step s (.lockSyncApplied newLock)).1.phase = .locked ∧
    (step s (.lockSyncApplied newLock)).1.enrollment = s.enrollment ∧
    lockIsLocked (step s (.lockSyncApplied newLock)).1.lock = true := by
  cases newLock with
  | none => simp [step, hs, hlock]
  | some newLock =>
      cases newLock with
      | locked snap origin rpId gen => simp [step, hs, lockIsLocked]
      | missing => simp [step, hs, hlock]
      | corrupt => simp [step, hs, hlock]

/-- Accepted sync adopts exactly the supplied `.locked` snapshot at phase
`locked`, emitting the same `persistLock` effect `applyWithEffect` emits
for a genuine transition (see next theorem). -/
theorem lockSyncApplied_accepted (s : State) (hs : s.phase = .locked)
    (snap : LockAuthority.Snapshot) (origin rpId : String) (gen : Nat) :
    step s (.lockSyncApplied (some (.locked snap origin rpId gen))) =
      ({ s with lock := .locked snap origin rpId gen, phase := .locked },
        [.persistLock (LockAuthority.canonicalEncode snap) gen]) := by
  simp [step, hs]

/-- The decoupled contract is faithful: when `newLock` is the genuine
`applyTransition` success on the current lock, this step's effect equals
`applyWithEffect`'s (`persistLock` of `t.next` at `g+1`), and the adopted
state is `applyWithEffect`'s state with enrollment/service preserved. -/
theorem lockSyncApplied_matches_applyWithEffect
    (enrollment service : Bool) (cur : LockAuthority.Snapshot)
    (origin rpId : String) (g : Nat) (t : LockAuthority.Transition)
    (h : LockAuthority.applyTransition (.locked cur origin rpId g) t =
      .ok (.locked t.next origin rpId (g + 1))) :
    step ⟨.locked cur origin rpId g, enrollment, service, .locked⟩
        (.lockSyncApplied (some (.locked t.next origin rpId (g + 1)))) =
      (⟨.locked t.next origin rpId (g + 1), enrollment, service, .locked⟩,
        (LockAuthority.applyWithEffect (.locked cur origin rpId g) t).2) := by
  rw [LockAuthority.applyWithEffect_success h]
  simp [step]

/-- `enrollNew` is a no-op in `locked`/`revokedPending`: fresh TOFU can
never overwrite an existing lock (mirrors `LockAuthority` TOFU-once). -/
theorem enrollNew_never_overwrites_locked (s : State)
    (h : s.phase = .locked ∨ s.phase = .revokedPending)
    (newLock : Option LockState) :
    step s (.enrollNew newLock) = (s, []) := by
  cases newLock with
  | none => simp [step]
  | some newLock =>
      cases newLock with
      | locked snap origin rpId gen =>
          rcases h with h | h <;> simp [step, h]
      | missing => simp [step]
      | corrupt => simp [step]

/-- `erased` is terminal except for `enrollNew` (fresh enrollment) and
`localUninstall` (back to pristine `unbootstrapped`): no other event —
including any lock-sync or unauthenticated 410 — leaves `erased`. -/
theorem erased_terminal_except_enroll (s : State) (hs : s.phase = .erased)
    (ev : Event) (h : (step s ev).1.phase ≠ .erased) :
    (∃ newLock, ev = .enrollNew newLock) ∨ ev = .localUninstall := by
  cases ev with
  | helloSent _ _ => simp [step, hs] at h
  | lockSyncApplied newLock =>
      cases newLock with
      | none => simp [step, hs] at h
      | some newLock =>
          cases newLock <;> simp [step, hs] at h
  | status410TombstoneAuthenticated authenticated =>
      cases authenticated with
      | true => simp [step, erasedState] at h
      | false => simp [step, hs] at h
  | status404Unknown => simp [step, hs] at h
  | status401AuthFail => simp [step, hs] at h
  | transportError => simp [step, hs] at h
  | localUninstall => exact Or.inr rfl
  | enrollNew newLock => exact Or.inl ⟨newLock, rfl⟩

end Rc.NodeLifecycle
