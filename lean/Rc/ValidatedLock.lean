/-
Proof-carrying wrappers over `Rc.LockAuthority` (pkg/node/lock.go replacement).

Thin type-level packaging only: every theorem here delegates to a
`LockAuthority` theorem (`ownerPresent_iff`, `generation_succ`,
`owner_never_lost`, `workspace_immutable`, `applyTransition_eq_ok_iff`)
or is `rfl` after unfolding a definition above. No new proof obligations
are discharged here; this module makes the authority's invariants
available at the type level so composed-runtime code cannot accidentally
thread an unvalidated snapshot, an unverified transition, or a
non-`locked` state into lock-accepting paths.

Exact `LockAuthority` signatures adapted to (verified against source):
- `validSnapshot (s : Snapshot) : Bool` — structural validity only;
  owner/self-device presence are separate caller checks there, and
  `ownerPresent (s : Snapshot) : Bool` here.
- `hash : Snapshot → ByteArray := FFI.sha256 ∘ canonicalEncode`
  (noncomputable; relies on the `FFI.sha256` axiom boundary).
- `applyTransition (st : LockState) (t : Transition) :
  Except Rejection LockState`, `Transition` fields in order:
  `next, prevHash, signerUser, signerPubkey, sig`; success lands on
  `.locked t.next origin rpId (g + 1)`.
- `LockState` constructors: `missing | locked snapshot origin rpId
  generation | corrupt`.

`VerifiedTransition.proof` uses the strong equality form
`applyTransition ... = .ok (.locked next origin rpId (gen + 1))`
rather than `.isOk = true`: it fixes the result state, not merely
existence of one, and is exactly the hypothesis shape the
`LockAuthority` theorems take. `verifiedTransition_isOk` recovers the
`.isOk` form for callers that want it.

TODO (gaps inherited from `LockAuthority`, not widened here):
`canonicalEncode` injective; SHA-256 collision resistance (FFI axiom);
`payload`/native-signer agreement (fixture) and `signerPubkey` ↔ credential
binding (`Rc.AuthAcceptance`); reachable-`locked` ⇒ valid invariant over the
composed runtime. Wire-up: import from the `Rc.lean` root when consumed.
-/
import Rc.LockAuthority
import Rc.FFI
import Rc.Effects

namespace Rc.ValidatedLock

/-! ### Validated snapshots -/

/-- A snapshot carrying its `LockAuthority.validSnapshot` proof. -/
abbrev ValidSnapshot : Type :=
  {s : LockAuthority.Snapshot // LockAuthority.validSnapshot s = true}

/-- Package a snapshot iff `LockAuthority.validSnapshot` accepts it. -/
def mkValidSnapshot (s : LockAuthority.Snapshot) : Option ValidSnapshot :=
  if h : LockAuthority.validSnapshot s = true then some ⟨s, h⟩ else none

theorem validSnapshot_val (v : ValidSnapshot) :
    LockAuthority.validSnapshot v.val = true :=
  v.property

theorem mkValidSnapshot_of_valid {s : LockAuthority.Snapshot}
    (h : LockAuthority.validSnapshot s = true) :
    mkValidSnapshot s = some ⟨s, h⟩ := by
  simp [mkValidSnapshot, h]

theorem mkValidSnapshot_val_of_some {s : LockAuthority.Snapshot}
    {v : ValidSnapshot} (h : mkValidSnapshot s = some v) :
    v.val = s ∧ LockAuthority.validSnapshot s = true := by
  by_cases hv : LockAuthority.validSnapshot s = true
  · have hsome : mkValidSnapshot s = some ⟨s, hv⟩ := mkValidSnapshot_of_valid hv
    rw [hsome] at h
    have hval : v.val = s := by
      have := congrArg (Option.map Subtype.val) h
      simpa using this.symm
    exact ⟨hval, hv⟩
  · simp [mkValidSnapshot, hv] at h

theorem mkValidSnapshot_eq_none_iff {s : LockAuthority.Snapshot} :
    mkValidSnapshot s = none ↔ LockAuthority.validSnapshot s ≠ true := by
  constructor
  · intro h hvalid
    rw [mkValidSnapshot_of_valid hvalid] at h
    cases h
  · intro hne
    simp [mkValidSnapshot, hne]

/-- Owner presence in a validated snapshot yields an owner member
(delegates to `LockAuthority.ownerPresent_iff`). -/
theorem validSnapshot_hasOwner (v : ValidSnapshot)
    (h : LockAuthority.ownerPresent v.val = true) :
    ∃ m ∈ v.val.members, m.role = LockAuthority.Role.owner :=
  (LockAuthority.ownerPresent_iff v.val).mp h

/-- Alias of `validSnapshot_hasOwner` under the `ownerPresent` naming. -/
theorem validSnapshot_ownerPresent (v : ValidSnapshot)
    (h : LockAuthority.ownerPresent v.val = true) :
    ∃ m ∈ v.val.members, m.role = LockAuthority.Role.owner :=
  validSnapshot_hasOwner v h

theorem mkValidSnapshot_hasOwner {s : LockAuthority.Snapshot}
    {v : ValidSnapshot} (h : mkValidSnapshot s = some v)
    (howner : LockAuthority.ownerPresent s = true) :
    ∃ m ∈ s.members, m.role = LockAuthority.Role.owner := by
  obtain ⟨hval, _⟩ := mkValidSnapshot_val_of_some h
  rw [← hval]
  exact validSnapshot_hasOwner v (hval ▸ howner)

/-- Determinism of `LockAuthority.hash` (`FFI.sha256 ∘ canonicalEncode`):
equal snapshots hash equally — `rfl` after substitution, by congruence. -/
theorem snapshot_hash_deterministic {s t : LockAuthority.Snapshot}
    (h : s = t) : LockAuthority.hash s = LockAuthority.hash t := by
  subst h
  rfl

/-- Hash of a validated snapshot, as a function of its validated value. -/
noncomputable def ValidSnapshot.hash (v : ValidSnapshot) : ByteArray :=
  LockAuthority.hash v.val

theorem validSnapshot_hash_deterministic {a b : ValidSnapshot}
    (h : a.val = b.val) :
    ValidSnapshot.hash a = ValidSnapshot.hash b := by
  unfold ValidSnapshot.hash
  rw [h]

/-! ### Verified transitions -/

/-- A signed transition together with its `applyTransition` success proof.

Fields mirror `LockAuthority.Transition` (`next prevHash signerUser
signerPubkey sig`) plus the `locked` pre-state (`prev origin rpId gen`);
`proof` is over the transition assembled from those fields, in the exact
success form `LockAuthority.applyTransition_eq_ok_iff` characterises. -/
structure VerifiedTransition where
  prev : LockAuthority.Snapshot
  next : LockAuthority.Snapshot
  origin : String
  rpId : String
  gen : Nat
  prevHash : ByteArray
  signerUser : String
  signerPubkey : ByteArray
  sig : ByteArray
  proof : LockAuthority.applyTransition
      (.locked prev origin rpId gen)
      ⟨next, prevHash, signerUser, signerPubkey, sig⟩ =
    .ok (.locked next origin rpId (gen + 1))
deriving DecidableEq

/-- The `LockAuthority.Transition` this verified transition carries. -/
def VerifiedTransition.transition (vt : VerifiedTransition) :
    LockAuthority.Transition :=
  ⟨vt.next, vt.prevHash, vt.signerUser, vt.signerPubkey, vt.sig⟩

/-- The `LockState` a successful `applyTransition` lands on. -/
def VerifiedTransition.result (vt : VerifiedTransition) :
    LockAuthority.LockState :=
  .locked vt.next vt.origin vt.rpId (vt.gen + 1)

/-- Generation of `VerifiedTransition.result`. -/
def VerifiedTransition.resultGen (vt : VerifiedTransition) : Nat :=
  LockAuthority.generationOf vt.result

theorem VerifiedTransition.result_eq (vt : VerifiedTransition) :
    vt.result = .locked vt.next vt.origin vt.rpId (vt.gen + 1) :=
  rfl

theorem verifiedTransition_proof_transition (vt : VerifiedTransition) :
    LockAuthority.applyTransition
        (.locked vt.prev vt.origin vt.rpId vt.gen) vt.transition =
      .ok vt.result :=
  vt.proof

/-- The `.isOk` form of `VerifiedTransition.proof`. -/
theorem verifiedTransition_isOk (vt : VerifiedTransition) :
    (LockAuthority.applyTransition
      (.locked vt.prev vt.origin vt.rpId vt.gen) vt.transition).isOk = true := by
  simp [VerifiedTransition.transition, vt.proof, Except.isOk, Except.toBool]

/-- Package an exact-success `applyTransition` result (result state already
`.locked t.next origin rpId (gen + 1)`). -/
def mkVerifiedTransition {prev : LockAuthority.Snapshot}
    {origin rpId : String} {gen : Nat} {t : LockAuthority.Transition}
    (h : LockAuthority.applyTransition (.locked prev origin rpId gen) t =
      .ok (.locked t.next origin rpId (gen + 1))) : VerifiedTransition :=
  ⟨prev, t.next, origin, rpId, gen,
    t.prevHash, t.signerUser, t.signerPubkey, t.sig, h⟩

/-- Package any `.ok (.locked ...)` `applyTransition` result; the iff splits
the result back to the exact form `VerifiedTransition.proof` requires. -/
noncomputable def mkVerifiedTransitionOfOk
    {prev s' : LockAuthority.Snapshot} {origin origin' rpId rpId' : String}
    {gen gen' : Nat} {t : LockAuthority.Transition}
    (h : LockAuthority.applyTransition (.locked prev origin rpId gen) t =
      .ok (.locked s' origin' rpId' gen')) : VerifiedTransition := by
  obtain ⟨_, _, _, _, _, _, _, _, hst'⟩ :=
    LockAuthority.applyTransition_eq_ok_iff.mp h
  cases hst'
  exact ⟨prev, t.next, origin, rpId, gen,
    t.prevHash, t.signerUser, t.signerPubkey, t.sig, h⟩

/-- Result generation is `gen + 1` (via `LockAuthority.generation_succ`). -/
theorem verifiedTransition_gen_succ (vt : VerifiedTransition) :
    vt.resultGen = vt.gen + 1 :=
  LockAuthority.generation_succ vt.proof

/-- The next snapshot retains an owner (via `LockAuthority.owner_never_lost`). -/
theorem verifiedTransition_owner_retained (vt : VerifiedTransition) :
    LockAuthority.ownerPresent vt.next = true :=
  LockAuthority.owner_never_lost vt.proof

theorem verifiedTransition_hasOwner (vt : VerifiedTransition) :
    ∃ m ∈ vt.next.members, m.role = LockAuthority.Role.owner :=
  (LockAuthority.ownerPresent_iff vt.next).mp
    (verifiedTransition_owner_retained vt)

/-- Workspace is immutable across the transition
(via `LockAuthority.workspace_immutable`). -/
theorem verifiedTransition_workspace (vt : VerifiedTransition) :
    vt.next.workspaceId = vt.prev.workspaceId :=
  LockAuthority.workspace_immutable vt.proof

/-- The next snapshot is structurally valid
(via `LockAuthority.applyTransition_eq_ok_iff`). -/
theorem verifiedTransition_validNext (vt : VerifiedTransition) :
    LockAuthority.validSnapshot vt.next = true :=
  (LockAuthority.applyTransition_eq_ok_iff.mp vt.proof).2.2.2.1

/-- `next` as a `ValidSnapshot`: verified transitions land on validated snapshots. -/
def VerifiedTransition.nextValidSnapshot (vt : VerifiedTransition) :
    ValidSnapshot :=
  ⟨vt.next, verifiedTransition_validNext vt⟩

/-- Signer is an owner of `prev` and is retained in `next`
(via `LockAuthority.applyTransition_eq_ok_iff`). -/
theorem verifiedTransition_signer_owner_prev (vt : VerifiedTransition) :
    LockAuthority.isOwner vt.prev vt.signerUser = true :=
  (LockAuthority.applyTransition_eq_ok_iff.mp vt.proof).2.2.2.2.2.1

theorem verifiedTransition_signer_owner_next (vt : VerifiedTransition) :
    LockAuthority.isOwner vt.next vt.signerUser = true :=
  (LockAuthority.applyTransition_eq_ok_iff.mp vt.proof).2.2.2.2.2.2.1

/-! ### Locked states -/

/-- A `LockState` known to be `locked` (not `missing`, not `corrupt`). -/
abbrev LockedState : Type :=
  {st : LockAuthority.LockState //
    ∃ s origin rpId gen, st = .locked s origin rpId gen}

theorem lockedState_eq_locked (ls : LockedState) :
    ∃ s origin rpId gen, ls.val = .locked s origin rpId gen :=
  ls.property

/-- Package a `locked` state. -/
def mkLockedState (s : LockAuthority.Snapshot) (origin rpId : String)
    (gen : Nat) : LockedState :=
  ⟨.locked s origin rpId gen, s, origin, rpId, gen, rfl⟩

theorem mkLockedState_val (s : LockAuthority.Snapshot) (origin rpId : String)
    (gen : Nat) :
    (mkLockedState s origin rpId gen).val = .locked s origin rpId gen :=
  rfl

theorem lockedState_not_missing (ls : LockedState) :
    ls.val ≠ .missing := by
  obtain ⟨s, origin, rpId, gen, hst⟩ := ls.property
  rw [hst]
  exact LockAuthority.LockState.noConfusion

theorem lockedState_not_corrupt (ls : LockedState) :
    ls.val ≠ .corrupt := by
  obtain ⟨s, origin, rpId, gen, hst⟩ := ls.property
  rw [hst]
  exact LockAuthority.LockState.noConfusion

theorem lockedState_generationOf_eq (ls : LockedState) :
    ∃ s origin rpId gen, ls.val = .locked s origin rpId gen ∧
      LockAuthority.generationOf ls.val = gen := by
  obtain ⟨s, origin, rpId, gen, hst⟩ := ls.property
  refine ⟨s, origin, rpId, gen, hst, ?_⟩
  rw [hst]
  rfl

/-- The result of a verified transition, as a `LockedState`. -/
def VerifiedTransition.resultLockedState (vt : VerifiedTransition) :
    LockedState :=
  ⟨.locked vt.next vt.origin vt.rpId (vt.gen + 1),
    vt.next, vt.origin, vt.rpId, vt.gen + 1, rfl⟩

theorem verifiedTransition_resultLockedState_val
    (vt : VerifiedTransition) :
    vt.resultLockedState.val = vt.result :=
  rfl

end Rc.ValidatedLock
