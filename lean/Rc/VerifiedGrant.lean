import Rc.GrantValidity
import Rc.Composition
/-!
Proof-carrying verified grants over `Rc.GrantValidity`, linked to the
`Rc.Composition` spawn gate. Actual signatures: `verifyControlProof
(now) (snap) (g) (assertionSig)` — cred pubkey is NOT a parameter, it is
derived inside via `controlCredPubkey snap g`, so `VerifiedControl`
carries `snap` (pubkey supply), no credPubkey field. `verifyMcpGrant
(now) (snap) (controlSigningKey) (g) (sig) (op)`. `verifiedAt` is the
`now` checked, stored so theorems are unconditional (at `verifiedAt`).
Composition mapping: `grantOkB` re-runs `verifyMcpGrant` on
`snapshotToSnapView credPubkeys snap`, hence the hypothesis
`vm.snap = snapshotToSnapView credPubkeys snap` plus `SpawnGateInput`
field matches and `now = vm.verifiedAt`. Device membership, grant/user
match, `execId ≠ ""`, unclaimed execId are caller inputs not entailed by
verification (explicit hypotheses); owner + non-expiry are derived.
Stronger than `≠ .error .grantInvalid`: a true gate spawns (`.ok`).
Theorems: `verifiedControl_notExpired`, `verifiedControl_credPubkey_some`,
`verifiedMcp_notExpired`, `verifiedMcp_terminal_scope`,
`verifiedMcp_observe_scope`, `verified_hash_bound`, `verifiedMcp_grantOkB`,
`verifiedMcp_gateOk`, `verifiedMcp_trySpawn_ne_grantInvalid`.
Axioms: standard Lean + allowlisted `Rc.FFI.sha256`/`ed25519Verify`
inherited via `GrantValidity`; no new axioms, no `sorry`.
TODO proofs: none. TODO (non-proof): holds at `verifiedAt` only —
re-verify at later `now`; `controlSigningKey` provenance not proved
(inherited pubkey-join gap: owner membership + sig checked, key-to-owner
binding is the caller's, via verified control proof); canonical grant
bytes are inherited `GrantValidity` TODOs.
-/
namespace Rc.VerifiedGrant

structure VerifiedControl where
  grant : GrantValidity.ControlGrant
  snap : GrantValidity.SnapView
  verifiedAt : Rc.Time
  assertion : ByteArray
  proof : GrantValidity.verifyControlProof verifiedAt snap grant assertion = true

/-- Wrap an explicit equality proof. -/
noncomputable def mkVerifiedControl {now : Rc.Time} {snap : GrantValidity.SnapView}
    {g : GrantValidity.ControlGrant} {assertion : ByteArray}
    (h : GrantValidity.verifyControlProof now snap g assertion = true) :
    VerifiedControl :=
  ⟨g, snap, now, assertion, h⟩

/-- Option constructor: `some` iff the verifier accepts. -/
noncomputable def verifyControl (now : Rc.Time) (snap : GrantValidity.SnapView)
    (g : GrantValidity.ControlGrant) (assertion : ByteArray) :
    Option VerifiedControl :=
  if h : GrantValidity.verifyControlProof now snap g assertion = true then
    some (mkVerifiedControl h)
  else none

theorem mkVerifiedControl_verifyControl {now : Rc.Time} {snap : GrantValidity.SnapView}
    {g : GrantValidity.ControlGrant} {assertion : ByteArray}
    (h : GrantValidity.verifyControlProof now snap g assertion = true) :
    verifyControl now snap g assertion = some (mkVerifiedControl h) := by
  simp [verifyControl, h]

theorem verifyControl_isSome_iff {now : Rc.Time} {snap : GrantValidity.SnapView}
    {g : GrantValidity.ControlGrant} {assertion : ByteArray} :
    (verifyControl now snap g assertion).isSome = true ↔
      GrantValidity.verifyControlProof now snap g assertion = true := by
  unfold verifyControl
  by_cases h : GrantValidity.verifyControlProof now snap g assertion = true <;>
    simp [h]

theorem verifiedControl_validAt (vc : VerifiedControl) :
    GrantValidity.validAtControl vc.verifiedAt vc.grant = true := by
  have h := vc.proof
  simp only [GrantValidity.verifyControlProof, Bool.and_eq_true] at h
  exact h.1

/-- Not expired at `verifiedAt` (delegates to `validAtControl_expiry`). -/
theorem verifiedControl_notExpired (vc : VerifiedControl) :
    vc.grant.expiresAt = 0 ∨ vc.verifiedAt < vc.grant.expiresAt :=
  GrantValidity.validAtControl_expiry (verifiedControl_validAt vc)

/-- Acceptance implies the snapshot supplied a credential pubkey. -/
theorem verifiedControl_credPubkey_some (vc : VerifiedControl) :
    ∃ pk, GrantValidity.controlCredPubkey vc.snap vc.grant = some pk := by
  have h := vc.proof
  simp only [GrantValidity.verifyControlProof, Bool.and_eq_true] at h
  cases hc : GrantValidity.controlCredPubkey vc.snap vc.grant with
  | none => simp [hc] at h
  | some pk => exact ⟨pk, rfl⟩

structure VerifiedMcp where
  grant : GrantValidity.McpGrant
  snap : GrantValidity.SnapView
  verifiedAt : Rc.Time
  controlSigningKey : ByteArray
  sig : ByteArray
  opScope : GrantValidity.McpOp
  proof : GrantValidity.verifyMcpGrant verifiedAt snap controlSigningKey
    grant sig opScope = true

/-- Wrap an explicit equality proof. -/
noncomputable def mkVerifiedMcp {now : Rc.Time} {snap : GrantValidity.SnapView}
    {key : ByteArray} {g : GrantValidity.McpGrant} {sig : ByteArray}
    {op : GrantValidity.McpOp}
    (h : GrantValidity.verifyMcpGrant now snap key g sig op = true) :
    VerifiedMcp :=
  ⟨g, snap, now, key, sig, op, h⟩

/-- Option constructor: `some` iff the verifier accepts. -/
noncomputable def verifyMcp (now : Rc.Time) (snap : GrantValidity.SnapView)
    (key : ByteArray) (g : GrantValidity.McpGrant) (sig : ByteArray)
    (op : GrantValidity.McpOp) : Option VerifiedMcp :=
  if h : GrantValidity.verifyMcpGrant now snap key g sig op = true then
    some (mkVerifiedMcp h)
  else none

theorem mkVerifiedMcp_verifyMcp {now : Rc.Time} {snap : GrantValidity.SnapView}
    {key : ByteArray} {g : GrantValidity.McpGrant} {sig : ByteArray}
    {op : GrantValidity.McpOp}
    (h : GrantValidity.verifyMcpGrant now snap key g sig op = true) :
    verifyMcp now snap key g sig op = some (mkVerifiedMcp h) := by
  simp [verifyMcp, h]

theorem verifyMcp_isSome_iff {now : Rc.Time} {snap : GrantValidity.SnapView}
    {key : ByteArray} {g : GrantValidity.McpGrant} {sig : ByteArray}
    {op : GrantValidity.McpOp} :
    (verifyMcp now snap key g sig op).isSome = true ↔
      GrantValidity.verifyMcpGrant now snap key g sig op = true := by
  unfold verifyMcp
  by_cases h : GrantValidity.verifyMcpGrant now snap key g sig op = true <;>
    simp [h]

/-- Not expired at `verifiedAt`, via `mcp_expired_never_accepted`. -/
theorem verifiedMcp_notExpired (vm : VerifiedMcp) :
    vm.grant.expiresAt = 0 ∨ vm.verifiedAt < vm.grant.expiresAt := by
  by_cases h0 : vm.grant.expiresAt = 0
  · exact Or.inl h0
  · refine Or.inr ?_
    by_cases hlt : vm.verifiedAt < vm.grant.expiresAt
    · exact hlt
    · exact False.elim (GrantValidity.mcp_expired_never_accepted vm.proof h0
        (Nat.not_lt.mp hlt))

theorem verifiedMcp_owner (vm : VerifiedMcp) :
    GrantValidity.isOwnerMember vm.snap vm.grant.userId = true := by
  have h := vm.proof
  simp only [GrantValidity.verifyMcpGrant, Bool.and_eq_true] at h
  exact h.1.2

theorem verifiedMcp_scopeAllows (vm : VerifiedMcp) :
    GrantValidity.scopeAllows vm.opScope vm.grant.scopes = true := by
  have h := vm.proof
  simp only [GrantValidity.verifyMcpGrant, Bool.and_eq_true] at h
  exact h.1.1.1.2

/-- Terminal verification requires `mcp:terminal`. -/
theorem verifiedMcp_terminal_scope (vm : VerifiedMcp)
    (hop : vm.opScope = .terminal) :
    "mcp:terminal" ∈ vm.grant.scopes := by
  have h := vm.proof
  rw [hop] at h
  exact GrantValidity.terminal_requires_terminal_scope h

/-- Observe verification requires `mcp:observe` or `mcp:terminal`. -/
theorem verifiedMcp_observe_scope (vm : VerifiedMcp)
    (hop : vm.opScope = .observe) :
    "mcp:observe" ∈ vm.grant.scopes ∨ "mcp:terminal" ∈ vm.grant.scopes := by
  have h := verifiedMcp_scopeAllows vm
  rw [hop] at h
  exact GrantValidity.scopeAllows_observe_sound h

/-- The grant digest is bound in the snapshot's MCP index under its id. -/
theorem verified_hash_bound (vm : VerifiedMcp) :
    (vm.grant.id, GrantValidity.mcpGrantHash vm.grant) ∈ vm.snap.mcpGrantIndex :=
  GrantValidity.grant_hash_bound vm.proof

/-- Transport to `Composition.grantOkB` (see header mapping). -/
theorem verifiedMcp_grantOkB {credPubkeys : List (String × ByteArray)}
    {snap : LockAuthority.Snapshot} {now : Rc.Time}
    {inp : Composition.SpawnGateInput} {vm : VerifiedMcp}
    (hSnap : vm.snap = Composition.snapshotToSnapView credPubkeys snap)
    (hNow : now = vm.verifiedAt) (hGrant : inp.grant = vm.grant)
    (hKey : inp.controlSigningKey = vm.controlSigningKey)
    (hSig : inp.sig = vm.sig) (hOp : inp.opScope = vm.opScope)
    (hDevice : inp.deviceId ∈ snap.devices)
    (hGrantId : inp.grantId = inp.grant.id)
    (hUser : inp.userId = inp.grant.userId) (hExec : inp.execId ≠ "") :
    Composition.grantOkB credPubkeys now snap inp = true := by
  have hv : GrantValidity.verifyMcpGrant now
      (Composition.snapshotToSnapView credPubkeys snap)
      inp.controlSigningKey inp.grant inp.sig inp.opScope = true := by
    rw [hNow, hGrant, hKey, hSig, hOp, ← hSnap]
    exact vm.proof
  simp [Composition.grantOkB, hv, hDevice, hGrantId, hUser, hExec]

/-- Matching gate inputs + unclaimed execId ⇒ `gateOk`; owner/non-expiry
are derived from the verified proof. -/
theorem verifiedMcp_gateOk {credPubkeys : List (String × ByteArray)}
    {snap : LockAuthority.Snapshot} {origin rpId : String} {gen : Nat}
    {reg : ReplayRegistry.Registry} {now : Rc.Time}
    {inp : Composition.SpawnGateInput} {vm : VerifiedMcp}
    (hSnap : vm.snap = Composition.snapshotToSnapView credPubkeys snap)
    (hNow : now = vm.verifiedAt) (hGrant : inp.grant = vm.grant)
    (hKey : inp.controlSigningKey = vm.controlSigningKey)
    (hSig : inp.sig = vm.sig) (hOp : inp.opScope = vm.opScope)
    (hDevice : inp.deviceId ∈ snap.devices)
    (hGrantId : inp.grantId = inp.grant.id)
    (hUser : inp.userId = inp.grant.userId) (hExec : inp.execId ≠ "")
    (hNotClaimed : ReplayRegistry.claimedIdB reg.filter inp.execId = false) :
    Composition.gateOk credPubkeys now (.locked snap origin rpId gen) reg inp = true := by
  have howner : LockAuthority.isOwner snap inp.userId = true := by
    have h1 : GrantValidity.isOwnerMember
        (Composition.snapshotToSnapView credPubkeys snap) inp.userId = true := by
      rw [← hSnap, hUser, hGrant]
      exact verifiedMcp_owner vm
    exact Composition.snapshotToSnapView_isOwnerMember_iff.mp h1
  have hexp : Composition.grantExpiredB now inp.grant = false := by
    unfold Composition.grantExpiredB
    rw [hGrant, hNow]
    cases verifiedMcp_notExpired vm with
    | inl h0 => simp [h0]
    | inr hlt => simp [Nat.not_le_of_gt hlt]
  rw [Composition.gateOk_locked_iff]
  exact ⟨⟨⟨howner, hexp⟩,
    verifiedMcp_grantOkB hSnap hNow hGrant hKey hSig hOp hDevice
      hGrantId hUser hExec⟩,
    hNotClaimed⟩

/-- A true gate spawns: unclaimed ⇒ `claim = some` ⇒ `start = ok`. -/
theorem gateOk_trySpawn_ok {snap : LockAuthority.Snapshot}
    {origin rpId : String} {gen : Nat} {reg : ReplayRegistry.Registry}
    {leases : List (String × ExecutionLease.Lease)}
    {credPubkeys : List (String × ByteArray)} {now : Rc.Time}
    {inp : Composition.SpawnGateInput}
    (hg : Composition.gateOk credPubkeys now (.locked snap origin rpId gen)
      reg inp = true) :
    ∃ w' effs, Composition.trySpawn
        ⟨.locked snap origin rpId gen, reg, leases⟩ credPubkeys now inp =
      .ok (w', effs) := by
  have hg2 := Composition.gateOk_locked_iff.mp hg
  have hown := hg2.1.1.1
  have hexp := hg2.1.1.2
  have hgrant := hg2.1.2
  have hclaimed := hg2.2
  have hclaim : ReplayRegistry.claim reg.filter inp.execId =
      some ⟨reg.filter.setBits ++ ReplayRegistry.positions inp.execId⟩ := by
    simp [ReplayRegistry.claim, hclaimed]
  obtain ⟨f', hf'⟩ : ∃ f',
      ReplayRegistry.claim reg.filter inp.execId = some f' := ⟨_, hclaim⟩
  obtain ⟨reg', effs, hstart⟩ : ∃ reg' effs,
      ReplayRegistry.start reg inp.execId inp.grantId inp.group inp.plan =
        .ok (reg', effs) := by
    refine ⟨⟨f', reg.entries ++ [⟨inp.execId, .starting, inp.grantId⟩]⟩,
      [Effect.persistReplay inp.execId (ReplayRegistry.serialize f'),
        Effect.spawn inp.group inp.plan], ?_⟩
    simp [ReplayRegistry.start, hf']
  exact ⟨⟨.locked snap origin rpId gen, reg',
      leases ++ [(inp.execId,
        ExecutionLease.newLease now inp.leaseKind inp.maxRuntimeMs)]⟩,
    effs, by simp [Composition.trySpawn, hown, hexp, hgrant, hclaimed, hstart]⟩

/-- Verified grant + matching gate inputs ⇒ `trySpawn ≠ .error
.grantInvalid` (in fact `.ok`, via `gateOk_trySpawn_ok`). -/
theorem verifiedMcp_trySpawn_ne_grantInvalid
    {credPubkeys : List (String × ByteArray)}
    {snap : LockAuthority.Snapshot} {origin rpId : String} {gen : Nat}
    {reg : ReplayRegistry.Registry}
    {leases : List (String × ExecutionLease.Lease)} {now : Rc.Time}
    {inp : Composition.SpawnGateInput} {vm : VerifiedMcp}
    (hSnap : vm.snap = Composition.snapshotToSnapView credPubkeys snap)
    (hNow : now = vm.verifiedAt) (hGrant : inp.grant = vm.grant)
    (hKey : inp.controlSigningKey = vm.controlSigningKey)
    (hSig : inp.sig = vm.sig) (hOp : inp.opScope = vm.opScope)
    (hDevice : inp.deviceId ∈ snap.devices)
    (hGrantId : inp.grantId = inp.grant.id)
    (hUser : inp.userId = inp.grant.userId) (hExec : inp.execId ≠ "")
    (hNotClaimed : ReplayRegistry.claimedIdB reg.filter inp.execId = false) :
    Composition.trySpawn ⟨.locked snap origin rpId gen, reg, leases⟩
        credPubkeys now inp ≠ .error .grantInvalid := by
  obtain ⟨w', effs, hok⟩ := gateOk_trySpawn_ok
    (verifiedMcp_gateOk hSnap hNow hGrant hKey hSig hOp hDevice
      hGrantId hUser hExec hNotClaimed)
  rw [hok]
  intro h
  cases h

end Rc.VerifiedGrant
