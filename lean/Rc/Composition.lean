import Rc.FFI
import Rc.Effects
import Rc.LockAuthority
import Rc.GrantValidity
import Rc.ReplayRegistry
import Rc.ExecutionLease
/-!
Global spawn gate: the composition conjunction the audits found missing.
`trySpawn` is the only spawn authorizer here. Reject priority: `notLocked`
(lock is `.locked`) → `notOwner` (`LockAuthority.isOwner` on `inp.userId`;
every MCP spawn, terminal included — `verifyMcpGrant` already demands owner
membership for observe too) → `expired` (`expiresAt ≠ 0 ∧ expiresAt ≤ now`)
→ `grantInvalid` (`grantOkB`: `verifyMcpGrant` — window, per-op scope,
digest bound in lock index, owner member, owner control-key sig — plus
`deviceId ∈ snapshot.devices`, `grantId = grant.id`, `userId = grant.userId`,
`execId ≠ ""`) → `duplicate` (execId unclaimed in the replay filter).
Success calls `ReplayRegistry.start` (effects unchanged: `persistReplay`
before `spawn`) and appends a fresh `ExecutionLease`.

Adapter `snapshotToSnapView`: `mcpGrantIndex := snapshot.mcpHashes` (exact),
`apiKeys` := key ids (presence only), members role-mapped with credentials
joined via an explicit `credPubkeys` map parameter.
PUBKEY-JOIN GAP: `Member.creds` holds ids only; ids absent from the map are
dropped. `verifyMcpGrant` ignores member credentials and takes
`controlSigningKey` explicitly, so this gate does NOT prove that key belongs
to an owner credential — callers must obtain it via `verifyControlProof`
on the joined view (or AuthAcceptance) first.

Theorems: `spawn_implies_gate`, `no_spawn_without_owner`,
`no_spawn_when_claimed`, `no_spawn_when_expired`, `effects_order_preserved`
(head/tail form of `claim_before_spawn`), `spawn_creates_lease`,
`spawn_grant_hash_bound`, `gateOk_locked_iff`,
`snapshotToSnapView_isOwnerMember_iff`, `trySpawn_ok_start` (extraction).
Axiom deps (`#print axioms`, checked after build): only standard Lean axioms
(`propext`, `Quot.sound`, `Classical.choice`) plus allowlisted
`Rc.FFI.sha256` / `Rc.FFI.ed25519Verify` (via replay positions, grant hash,
grant verification); `nowMs`/`freshBytes`/X25519/AES axioms unused (`now`
is explicit). No new axioms, no `sorry`.
TODO proofs: none outstanding.
TODO (non-proof): pubkey-join gap above; device scoping is
`deviceId ∈ snapshot.devices` (v2 grants carry `deviceIds = []`, so
per-grant device restriction is unresolved); lease kind/maxRuntime are
caller-chosen (policy lives above this gate); only the MCP spawn path is
gated — browser/control and scheduler paths need analogous gates;
`persistReplay` durability is the shim's (only ordering proved); empty
`execId` rejects as `grantInvalid`.
-/
namespace Rc.Composition
/-- Why a spawn was refused, in check order. -/
inductive GateReject where
  | notLocked | grantInvalid | notOwner | duplicate | expired
deriving DecidableEq, Repr
/-- Simplified world: lock authority + replay registry + live leases. -/
structure WorldState where
  lock : LockAuthority.LockState
  registry : ReplayRegistry.Registry
  leases : List (String × ExecutionLease.Lease)
deriving DecidableEq
/-- One spawn request. `grantId`/`userId` must match `grant.id`/`grant.userId`
(in `grantOkB`); `sig` is over the grant payload under `controlSigningKey`. -/
structure SpawnGateInput where
  execId : String
  grantId : String
  userId : String
  deviceId : String
  opScope : GrantValidity.McpOp
  grant : GrantValidity.McpGrant
  sig : ByteArray
  controlSigningKey : ByteArray
  group : String
  plan : ByteArray
  leaseKind : ExecutionLease.Lifetime
  maxRuntimeMs : Option Rc.Time
/-- Lock role → grant-view role (same names, distinct types). -/
def roleToGrantRole : LockAuthority.Role → GrantValidity.Role
  | .owner => .owner
  | .operator => .operator
  | .viewer => .viewer
theorem roleToGrantRole_eq_owner {r : LockAuthority.Role} :
    roleToGrantRole r = .owner ↔ r = .owner := by
  cases r <;> simp [roleToGrantRole]
/-- Join credential ids to pubkeys; ids missing from the map are dropped
(the pubkey-join gap flagged above). -/
def joinCredPubkeys (credPubkeys : List (String × ByteArray)) (creds : List String) :
    List (String × ByteArray) :=
  creds.filterMap fun cid => (credPubkeys.lookup cid).map fun pk => (cid, pk)
def memberToSnapView (credPubkeys : List (String × ByteArray)) (m : LockAuthority.Member) :
    GrantValidity.MemberView where
  userId := m.user
  role := roleToGrantRole m.role
  credentials := joinCredPubkeys credPubkeys m.creds
/-- `LockAuthority.Snapshot` → `GrantValidity.SnapView` adapter. -/
def snapshotToSnapView (credPubkeys : List (String × ByteArray))
    (s : LockAuthority.Snapshot) : GrantValidity.SnapView where
  members := s.members.map (memberToSnapView credPubkeys)
  mcpGrantIndex := s.mcpHashes
  apiKeys := s.apiKeys.map LockAuthority.ApiKeyRec.id
/-- The adapter preserves owner membership exactly (the pubkey join and
credentials do not affect it). -/
theorem snapshotToSnapView_isOwnerMember_iff
    {credPubkeys : List (String × ByteArray)} {snap : LockAuthority.Snapshot}
    {user : String} :
    GrantValidity.isOwnerMember (snapshotToSnapView credPubkeys snap) user = true ↔
      LockAuthority.isOwner snap user = true := by
  have key : ∀ ms : List LockAuthority.Member,
      (ms.map (memberToSnapView credPubkeys)).any
          (fun m => decide (m.userId = user) && decide (m.role = .owner)) =
        ms.any (fun m => decide (m.user = user ∧ m.role = .owner)) := by
    intro ms
    induction ms with
    | nil => rfl
    | cons m ms ih =>
        obtain ⟨u, r, c⟩ := m
        simp only [List.map_cons, List.any_cons, ih]
        by_cases hu : u = user <;> cases r <;> simp [memberToSnapView, roleToGrantRole, hu]
  unfold GrantValidity.isOwnerMember LockAuthority.isOwner snapshotToSnapView
  rw [key]
/-- Grant expiry at `now` (`expiresAt ≠ 0` and already reached). -/
def grantExpiredB (now : Rc.Time) (g : GrantValidity.McpGrant) : Bool :=
  decide (g.expiresAt ≠ 0 ∧ g.expiresAt ≤ now)
/-- Grant-side conjuncts: full `verifyMcpGrant` against the adapted snapshot,
plus device/grant/user consistency and a nonempty execId. -/
noncomputable def grantOkB (credPubkeys : List (String × ByteArray)) (now : Rc.Time)
    (snap : LockAuthority.Snapshot) (inp : SpawnGateInput) : Bool :=
  GrantValidity.verifyMcpGrant now (snapshotToSnapView credPubkeys snap)
      inp.controlSigningKey inp.grant inp.sig inp.opScope &&
    decide (inp.deviceId ∈ snap.devices) && decide (inp.grantId = inp.grant.id) &&
    decide (inp.userId = inp.grant.userId) && decide (inp.execId ≠ "")
theorem grantOkB_verifyMcpGrant {credPubkeys : List (String × ByteArray)}
    {now : Rc.Time} {snap : LockAuthority.Snapshot} {inp : SpawnGateInput}
    (h : grantOkB credPubkeys now snap inp = true) :
    GrantValidity.verifyMcpGrant now (snapshotToSnapView credPubkeys snap)
      inp.controlSigningKey inp.grant inp.sig inp.opScope = true := by
  simp only [grantOkB, Bool.and_eq_true] at h
  exact h.1.1.1.1
/-- The gate predicate (`canSpawn`): locked ∧ owner ∧ ¬expired ∧ grantOk ∧
execId unclaimed. -/
noncomputable def gateOk (credPubkeys : List (String × ByteArray)) (now : Rc.Time)
    (lock : LockAuthority.LockState) (reg : ReplayRegistry.Registry)
    (inp : SpawnGateInput) : Bool :=
  match lock with
  | .locked snap _ _ _ =>
      LockAuthority.isOwner snap inp.userId && !grantExpiredB now inp.grant &&
        grantOkB credPubkeys now snap inp &&
        !ReplayRegistry.claimedIdB reg.filter inp.execId
  | _ => false
theorem gateOk_locked_iff {credPubkeys : List (String × ByteArray)} {now : Rc.Time}
    {snap : LockAuthority.Snapshot} {origin rpId : String} {gen : Nat}
    {reg : ReplayRegistry.Registry} {inp : SpawnGateInput} :
    gateOk credPubkeys now (.locked snap origin rpId gen) reg inp = true ↔
      ((LockAuthority.isOwner snap inp.userId = true ∧
          grantExpiredB now inp.grant = false) ∧
        grantOkB credPubkeys now snap inp = true) ∧
        ReplayRegistry.claimedIdB reg.filter inp.execId = false := by
  simp [gateOk]
/-- Gated spawn: all gate conjuncts, then `ReplayRegistry.start` (claim,
`persistReplay`, `spawn`) plus a fresh lease. Effects are exactly the
registry's — ordering preserved by construction. -/
noncomputable def trySpawn (w : WorldState) (credPubkeys : List (String × ByteArray))
    (now : Rc.Time) (inp : SpawnGateInput) :
    Except GateReject (WorldState × List Effect) :=
  match w.lock with
  | .locked snap _ _ _ =>
      if LockAuthority.isOwner snap inp.userId = false then .error .notOwner
      else if grantExpiredB now inp.grant = true then .error .expired
      else if grantOkB credPubkeys now snap inp = false then .error .grantInvalid
      else if ReplayRegistry.claimedIdB w.registry.filter inp.execId = true then
        .error .duplicate
      else match ReplayRegistry.start w.registry inp.execId inp.grantId
            inp.group inp.plan with
        | .error _ => .error .duplicate
        | .ok (reg', effects) =>
            .ok (⟨w.lock, reg', w.leases ++ [(inp.execId,
                    ExecutionLease.newLease now inp.leaseKind inp.maxRuntimeMs)]⟩,
                 effects)
  | _ => .error .notLocked
/-- Successful `trySpawn` is exactly a successful registry `start` plus a
fresh lease appended and the lock untouched. -/
theorem trySpawn_ok_start {w : WorldState} {credPubkeys : List (String × ByteArray)}
    {now : Rc.Time} {inp : SpawnGateInput} {w' : WorldState} {effs : List Effect}
    (h : trySpawn w credPubkeys now inp = .ok (w', effs)) :
    ∃ reg', ReplayRegistry.start w.registry inp.execId inp.grantId inp.group
        inp.plan = .ok (reg', effs) ∧ w'.registry = reg' ∧ w'.lock = w.lock ∧
      (inp.execId, ExecutionLease.newLease now inp.leaseKind inp.maxRuntimeMs) ∈
        w'.leases := by
  obtain ⟨lock, reg, leases⟩ := w
  cases lock with
  | missing => simp [trySpawn] at h
  | corrupt => simp [trySpawn] at h
  | locked snap origin rpId gen =>
    cases hown : LockAuthority.isOwner snap inp.userId <;>
      cases hexp : grantExpiredB now inp.grant <;>
      cases hgr : grantOkB credPubkeys now snap inp <;>
      cases hcl : ReplayRegistry.claimedIdB reg.filter inp.execId <;>
      simp [trySpawn, hown, hexp, hgr, hcl] at h
    cases hs : ReplayRegistry.start reg inp.execId inp.grantId inp.group inp.plan with
    | error e => simp [hs] at h
    | ok val =>
        obtain ⟨reg', effs'⟩ := val
        simp [hs] at h
        obtain ⟨rfl, rfl⟩ := h
        exact ⟨reg', rfl, rfl, rfl, by simp⟩
/-- Any successful spawn passed the whole gate. -/
theorem spawn_implies_gate {w : WorldState} {credPubkeys : List (String × ByteArray)}
    {now : Rc.Time} {inp : SpawnGateInput} {w' : WorldState} {effs : List Effect}
    (h : trySpawn w credPubkeys now inp = .ok (w', effs)) :
    gateOk credPubkeys now w.lock w.registry inp = true := by
  obtain ⟨lock, reg, leases⟩ := w
  cases lock with
  | missing => simp [trySpawn] at h
  | corrupt => simp [trySpawn] at h
  | locked snap origin rpId gen =>
    cases hown : LockAuthority.isOwner snap inp.userId <;>
      cases hexp : grantExpiredB now inp.grant <;>
      cases hgr : grantOkB credPubkeys now snap inp <;>
      cases hcl : ReplayRegistry.claimedIdB reg.filter inp.execId <;>
      simp [trySpawn, gateOk, hown, hexp, hgr, hcl] at h ⊢
/-- No spawn without a current Owner (any op; terminal a fortiori). -/
theorem no_spawn_without_owner {snap : LockAuthority.Snapshot}
    {origin rpId : String} {gen : Nat} {reg : ReplayRegistry.Registry}
    {leases : List (String × ExecutionLease.Lease)}
    {credPubkeys : List (String × ByteArray)} {now : Rc.Time} {inp : SpawnGateInput}
    (hown : LockAuthority.isOwner snap inp.userId = false)
    {w' : WorldState} {effs : List Effect}
    (h : trySpawn ⟨.locked snap origin rpId gen, reg, leases⟩ credPubkeys now inp =
        .ok (w', effs)) : False := by
  have hg := spawn_implies_gate h
  simp [gateOk, hown] at hg
/-- No spawn for an execId already claimed in the replay filter. -/
theorem no_spawn_when_claimed {w : WorldState}
    {credPubkeys : List (String × ByteArray)} {now : Rc.Time} {inp : SpawnGateInput}
    (hc : ReplayRegistry.claimedId w.registry.filter inp.execId)
    {w' : WorldState} {effs : List Effect}
    (h : trySpawn w credPubkeys now inp = .ok (w', effs)) : False := by
  have hg := spawn_implies_gate h
  have hcl : ReplayRegistry.claimedIdB w.registry.filter inp.execId = true :=
    ReplayRegistry.claimedIdB_true_iff.mpr hc
  obtain ⟨lock, reg, leases⟩ := w
  cases lock <;> simp [gateOk, hcl] at hg
/-- No spawn under an expired grant (`expiresAt ≠ 0`, reached at `now`). -/
theorem no_spawn_when_expired {w : WorldState}
    {credPubkeys : List (String × ByteArray)} {now : Rc.Time} {inp : SpawnGateInput}
    (hexp : inp.grant.expiresAt ≠ 0 ∧ inp.grant.expiresAt ≤ now)
    {w' : WorldState} {effs : List Effect}
    (h : trySpawn w credPubkeys now inp = .ok (w', effs)) : False := by
  have hg := spawn_implies_gate h
  have hexpB : grantExpiredB now inp.grant = true := by
    simp only [grantExpiredB]
    exact decide_eq_true hexp
  obtain ⟨lock, reg, leases⟩ := w
  cases lock <;> simp [gateOk, hexpB] at hg
/-- Effect ordering preserved: this execId's replay persist (claimed filter)
heads the effects; the spawn follows in the tail (`claim_before_spawn`
transported through `trySpawn`). -/
theorem effects_order_preserved {w : WorldState}
    {credPubkeys : List (String × ByteArray)} {now : Rc.Time}
    {inp : SpawnGateInput} {w' : WorldState} {effs : List Effect}
    (h : trySpawn w credPubkeys now inp = .ok (w', effs)) :
    effs.head? = some (Effect.persistReplay inp.execId
        (ReplayRegistry.serialize w'.registry.filter)) ∧
      Effect.spawn inp.group inp.plan ∈ effs.tail := by
  obtain ⟨reg', hs, hreg, -, -⟩ := trySpawn_ok_start h
  rw [hreg]
  exact ReplayRegistry.claim_before_spawn hs
/-- A successful spawn installs a fresh lease for its execId. -/
theorem spawn_creates_lease {w : WorldState}
    {credPubkeys : List (String × ByteArray)} {now : Rc.Time}
    {inp : SpawnGateInput} {w' : WorldState} {effs : List Effect}
    (h : trySpawn w credPubkeys now inp = .ok (w', effs)) :
    (inp.execId, ExecutionLease.newLease now inp.leaseKind inp.maxRuntimeMs) ∈
      w'.leases := by
  obtain ⟨-, -, -, -, hlease⟩ := trySpawn_ok_start h
  exact hlease
/-- A successful spawn's grant digest is bound in the lock snapshot's MCP
hash index under the grant id. -/
theorem spawn_grant_hash_bound {snap : LockAuthority.Snapshot}
    {origin rpId : String} {gen : Nat} {reg : ReplayRegistry.Registry}
    {leases : List (String × ExecutionLease.Lease)}
    {credPubkeys : List (String × ByteArray)} {now : Rc.Time}
    {inp : SpawnGateInput} {w' : WorldState} {effs : List Effect}
    (h : trySpawn ⟨.locked snap origin rpId gen, reg, leases⟩ credPubkeys now inp =
        .ok (w', effs)) :
    (inp.grant.id, GrantValidity.mcpGrantHash inp.grant) ∈ snap.mcpHashes := by
  have hg : gateOk credPubkeys now (.locked snap origin rpId gen) reg inp = true :=
    spawn_implies_gate h
  have hgrant : grantOkB credPubkeys now snap inp = true :=
    (gateOk_locked_iff.mp hg).1.2
  exact GrantValidity.grant_hash_bound (grantOkB_verifyMcpGrant hgrant)
end Rc.Composition
