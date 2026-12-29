/-
Grant validity predicates for control / MCP / API execution.

Replacement for the Go verifiers in `pkg/node/lock.go` (`VerifyControlProof`),
`pkg/node/lock_extra.go` (`VerifyMcpGrant`) and `pkg/node/hosted_mcp_grant.go`
(`hasGrantScope`). `now` is an explicit `Time` (ms, `Rc.Time`): the pure core
has no clock; the shim supplies `Rc.FFI.nowMs` at the edge.

BUG FIXED vs Go: `VerifyMcpGrant` in `lock_extra.go` unconditionally requires
`mcp:terminal` before `HostedMCP.verify` ever checks the requested operation,
so an observe-only grant can never authorize `process_status`. Here the scope
check is per-operation (`scopeAllows`): observe accepts `mcp:observe` OR
`mcp:terminal`; terminal requires `mcp:terminal`.

Also stricter than Go, deliberately: an MCP grant with `issuedAt = 0` is
rejected (Go accepts issuedAt=0 with expiresAt=0).

Unification mapping (no import of `Rc.LockAuthority`, per swarm contract):
- `MemberView.userId`/`role` ↔ `LockAuthority.Member.user`/`role` (same Role ctors)
- `MemberView.credentials`: `LockAuthority.Member.creds` holds ids only; pubkeys
  must join from the credential store at unification
- `SnapView.members` ↔ `Snapshot.members`; `isOwnerMember` ↔ `LockAuthority.isOwner`
- `SnapView.mcpGrantIndex` ↔ `Snapshot.mcpHashes` (exact type match)
- `SnapView.apiKeys` ↔ `Snapshot.apiKeys.map ApiKeyRec.id` (presence only, TODO)
- `verifyMcpGrant`'s `controlSigningKey` ↔ `signingPubkey` of the control
  grant already verified by `verifyControlProof` (Go
  `control.Grant.SigningPublicKey`); owner-in-snapshot is checked here.
- Canonical grant bytes: Go hashes exact JSON bytes; a deterministic field
  encoding stands in here (TODO pin byte-for-byte at unification).

TODO proofs: none — all named obligations are proved below.

TODO (non-proof, unification):
- Pin `controlGrantBytes`/`mcpGrantBytes` to Go JSON fixtures; Go hex-encodes
  the MCP digest into the signature payload, here raw digest bytes are used.
- Encoding is not proved injective (raw pubkey bytes between `\n` separators);
  the theorems need only determinism.
- API keys: only id presence modelled (`hasApiKey`); full proof-of-possession
  request signing (method/path/timestamp/nonce/body hash) is future work.
- Go `hasGrantScope` accepts a bare `"mcp"` scope for any op; dropped per spec.
- Go control assertions are WebAuthn (ECDSA P-256); abstracted here as
  Ed25519 over `challengeOfGrant` per swarm spec. `Rc.AuthAcceptance` owns
  the real ceremony shape.
-/
import Rc.FFI
import Rc.Effects

namespace Rc.GrantValidity

/-- Member role, local snapshot view. -/
inductive Role where
  | owner
  | operator
  | viewer
deriving DecidableEq, Repr

/-- Roles permitted to hold a control grant. -/
def isControlRole : Role → Bool
  | .owner => true
  | .operator => true
  | .viewer => false

/-- Minimal member view of an RC Lock snapshot. -/
structure MemberView where
  userId : String
  role : Role
  /-- `(credentialId, credential public key)` pairs. -/
  credentials : List (String × ByteArray)

/-- Minimal RC Lock snapshot view needed for grant checks. -/
structure SnapView where
  members : List MemberView
  /-- `(grantId, sha256 of canonical grant bytes)` synced into the lock. -/
  mcpGrantIndex : List (String × ByteArray)
  /-- Known API key ids (TODO: full API key view at unification). -/
  apiKeys : List String

/-- Browser/CLI control grant (Go `protocol.ControlGrant` plus asserted
credential). `expiresAt = 0` means never expires. -/
structure ControlGrant where
  v : Nat
  clientId : String
  userId : String
  issuedAt : Time
  expiresAt : Time
  signingPubkey : ByteArray
  credentialId : String

/-- MCP execution grant (Go `protocol.McpGrantPayload`, display fields
omitted). `expiresAt = 0` means never expires. -/
structure McpGrant where
  v : Nat
  id : String
  userId : String
  deviceIds : List String
  scopes : List String
  issuedAt : Time
  expiresAt : Time
  audience : String

/-- MCP operation classes and their scope requirements. -/
inductive McpOp where
  | observe
  | terminal
deriving DecidableEq, Repr

/-- Allowed future skew of `issuedAt` (Go: `now + 60000`). -/
def clockSkewMs : Time := 60_000

/-- Membership test for scope lists. -/
def hasScope : List String → String → Bool
  | [], _ => false
  | x :: xs, s => decide (x = s) || hasScope xs s

theorem hasScope_iff_mem {s : String} {ss : List String} :
    hasScope ss s = true ↔ s ∈ ss := by
  induction ss with
  | nil => simp [hasScope]
  | cons x xs ih =>
      simp only [hasScope, Bool.or_eq_true, decide_eq_true_eq, List.mem_cons]
      constructor
      · rintro (h | h)
        · exact Or.inl h.symm
        · exact Or.inr (ih.mp h)
      · rintro (h | h)
        · exact Or.inl h.symm
        · exact Or.inr (ih.mpr h)

/-- Per-operation scope closure: observe accepts `mcp:observe` or
`mcp:terminal`; terminal requires `mcp:terminal`. -/
def scopeAllows : McpOp → List String → Bool
  | .terminal, ss => hasScope ss "mcp:terminal"
  | .observe, ss => hasScope ss "mcp:observe" || hasScope ss "mcp:terminal"

/-- Canonical bytes of a control grant (TODO pin to Go JSON bytes). -/
def controlGrantBytes (g : ControlGrant) : ByteArray :=
  "rc-control-grant-v1\n".toUTF8 ++ g.clientId.toUTF8 ++ "\n".toUTF8 ++
  g.userId.toUTF8 ++ "\n".toUTF8 ++ g.credentialId.toUTF8 ++ "\n".toUTF8 ++
  g.signingPubkey ++ "\n".toUTF8 ++ (toString g.v).toUTF8 ++ "\n".toUTF8 ++
  (toString g.issuedAt).toUTF8 ++ "\n".toUTF8 ++ (toString g.expiresAt).toUTF8

/-- Passkey challenge a control assertion must sign. -/
noncomputable def challengeOfGrant (g : ControlGrant) : ByteArray :=
  Rc.FFI.sha256 (controlGrantBytes g)

/-- Canonical bytes of an MCP grant (TODO pin to Go JSON bytes). -/
def mcpGrantBytes (g : McpGrant) : ByteArray :=
  "rc-mcp-grant-v2\n".toUTF8 ++ g.id.toUTF8 ++ "\n".toUTF8 ++
  g.userId.toUTF8 ++ "\n".toUTF8 ++ g.audience.toUTF8 ++ "\n".toUTF8 ++
  (toString g.v).toUTF8 ++ "\n".toUTF8 ++ (toString g.issuedAt).toUTF8 ++
  "\n".toUTF8 ++ (toString g.expiresAt).toUTF8 ++ "\n".toUTF8 ++
  (g.deviceIds.foldl (fun acc s => acc ++ s.toUTF8 ++ "\n".toUTF8) ⟨#[]⟩) ++
  (g.scopes.foldl (fun acc s => acc ++ s.toUTF8 ++ "\n".toUTF8) ⟨#[]⟩)

/-- Grant digest synced into RC Lock's MCP grant index. -/
noncomputable def mcpGrantHash (g : McpGrant) : ByteArray :=
  Rc.FFI.sha256 (mcpGrantBytes g)

/-- Message the owner's control key signs for an MCP grant (Go:
`"rc-mcp-grant-v2\n" ++ hex(hash)`; raw digest bytes here). -/
noncomputable def mcpSigPayload (g : McpGrant) : ByteArray :=
  "rc-mcp-grant-v2\n".toUTF8 ++ mcpGrantHash g

/-- Control validity window: v1, nonempty ids, issued at most
`clockSkewMs` in the future, not expired (`expiresAt = 0`: never). -/
def validAtControl (now : Time) (g : ControlGrant) : Bool :=
  decide (g.v = 1) && decide (g.clientId ≠ "") && decide (g.userId ≠ "") &&
  decide (g.issuedAt ≤ now + clockSkewMs) &&
  decide (g.expiresAt = 0 ∨ now < g.expiresAt)

/-- MCP validity window, stricter than Go: v2, `audience = "account"`,
no device ids, nonempty id/user, `issuedAt = 0` rejected, same
skew/expiry window, finite expiry after issuance. -/
def validAtMcp (now : Time) (g : McpGrant) : Bool :=
  decide (g.v = 2) && decide (g.audience = "account") &&
  decide (g.deviceIds = []) && decide (g.id ≠ "") &&
  decide (g.userId ≠ "") && decide (g.issuedAt ≠ 0) &&
  decide (g.issuedAt ≤ now + clockSkewMs) &&
  decide (g.expiresAt = 0 ∨ now < g.expiresAt) &&
  decide (g.expiresAt = 0 ∨ g.issuedAt < g.expiresAt)

/-- Credential pubkey for a control grant: key under `g.credentialId`
of the grant user's owner/operator member entry. -/
def controlCredPubkey (snap : SnapView) (g : ControlGrant) : Option ByteArray :=
  ((snap.members.find? fun m =>
      decide (m.userId = g.userId) && isControlRole m.role).bind
    fun m => (m.credentials.find? fun c => decide (c.1 = g.credentialId)).map Prod.snd)

/-- Verify a control proof: owner/operator member lookup, Ed25519
assertion over the grant challenge, and the validity window. -/
noncomputable def verifyControlProof (now : Time) (snap : SnapView)
    (g : ControlGrant) (assertionSig : ByteArray) : Bool :=
  validAtControl now g &&
  ((controlCredPubkey snap g).map
    (fun pubkey => Rc.FFI.ed25519Verify pubkey (challengeOfGrant g) assertionSig)).getD false

/-- Whether `userId` is a current owner member of the snapshot. -/
def isOwnerMember (snap : SnapView) (userId : String) : Bool :=
  snap.members.any fun m =>
    decide (m.userId = userId) && decide (m.role = .owner)

/-- Whether an API key id is in the snapshot (presence only; see TODO). -/
def hasApiKey (snap : SnapView) (keyId : String) : Bool :=
  snap.apiKeys.contains keyId

/-- Verify an MCP grant for an operation: validity window, per-op scope,
digest bound in the lock index under the grant id, owner membership,
owner control-key signature over `mcpSigPayload`. -/
noncomputable def verifyMcpGrant (now : Time) (snap : SnapView)
    (controlSigningKey : ByteArray) (g : McpGrant) (sig : ByteArray)
    (op : McpOp) : Bool :=
  validAtMcp now g && scopeAllows op g.scopes &&
  decide ((g.id, mcpGrantHash g) ∈ snap.mcpGrantIndex) &&
  isOwnerMember snap g.userId &&
  Rc.FFI.ed25519Verify controlSigningKey (mcpSigPayload g) sig

theorem validAtControl_expiry {now : Time} {g : ControlGrant}
    (h : validAtControl now g = true) :
    g.expiresAt = 0 ∨ now < g.expiresAt := by
  simp only [validAtControl, Bool.and_eq_true, decide_eq_true_eq] at h
  exact h.2

/-- An accepted control proof is never expired (contrapositive form). -/
theorem expired_never_accepted {now : Time} {snap : SnapView}
    {g : ControlGrant} {sig : ByteArray}
    (h : verifyControlProof now snap g sig = true)
    (hexp : g.expiresAt ≠ 0) (hnow : g.expiresAt ≤ now) : False := by
  have hv : validAtControl now g = true := by
    simp only [verifyControlProof, Bool.and_eq_true] at h
    exact h.1
  cases validAtControl_expiry hv with
  | inl h0 => exact hexp h0
  | inr hlt => exact Nat.lt_irrefl now (Nat.lt_of_lt_of_le hlt hnow)

/-- Alias under the module-map name. -/
theorem expired_grant_never_accepted {now : Time} {snap : SnapView}
    {g : ControlGrant} {sig : ByteArray}
    (h : verifyControlProof now snap g sig = true)
    (hexp : g.expiresAt ≠ 0) (hnow : g.expiresAt ≤ now) : False :=
  expired_never_accepted h hexp hnow

/-- Terminal operations require `mcp:terminal`; observe-only grants
are never accepted for them. -/
theorem terminal_requires_terminal_scope {now : Time} {snap : SnapView}
    {key : ByteArray} {g : McpGrant} {sig : ByteArray}
    (h : verifyMcpGrant now snap key g sig .terminal = true) :
    "mcp:terminal" ∈ g.scopes := by
  have hs : scopeAllows .terminal g.scopes = true := by
    simp only [verifyMcpGrant, Bool.and_eq_true] at h
    exact h.1.1.1.2
  exact hasScope_iff_mem.mp hs

/-- Observe accepts any grant carrying `mcp:terminal` — the case the Go
verifier's unconditional terminal requirement broke observe for. -/
theorem observe_accepts_terminal_grant {ss : List String}
    (h : "mcp:terminal" ∈ ss) : scopeAllows .observe ss = true := by
  simp [scopeAllows, hasScope_iff_mem.mpr h]

/-- Corollary: terminal acceptance implies observe scope validity. -/
theorem observe_of_terminal_verified {now : Time} {snap : SnapView}
    {key : ByteArray} {g : McpGrant} {sig : ByteArray}
    (h : verifyMcpGrant now snap key g sig .terminal = true) :
    scopeAllows .observe g.scopes = true :=
  observe_accepts_terminal_grant (terminal_requires_terminal_scope h)

/-- Observe acceptance implies one of the two named scopes. -/
theorem scopeAllows_observe_sound {ss : List String}
    (h : scopeAllows .observe ss = true) :
    "mcp:observe" ∈ ss ∨ "mcp:terminal" ∈ ss := by
  simp only [scopeAllows, Bool.or_eq_true] at h
  cases h with
  | inl h => exact Or.inl (hasScope_iff_mem.mp h)
  | inr h => exact Or.inr (hasScope_iff_mem.mp h)

/-- An accepted MCP grant's digest is bound in the lock index under
exactly its grant id. -/
theorem grant_hash_bound {now : Time} {snap : SnapView}
    {key : ByteArray} {g : McpGrant} {sig : ByteArray} {op : McpOp}
    (h : verifyMcpGrant now snap key g sig op = true) :
    (g.id, mcpGrantHash g) ∈ snap.mcpGrantIndex := by
  simp only [verifyMcpGrant, Bool.and_eq_true, decide_eq_true_eq] at h
  exact h.1.1.2

/-- MCP analogue of `expired_never_accepted`. -/
theorem mcp_expired_never_accepted {now : Time} {snap : SnapView}
    {key : ByteArray} {g : McpGrant} {sig : ByteArray} {op : McpOp}
    (h : verifyMcpGrant now snap key g sig op = true)
    (hexp : g.expiresAt ≠ 0) (hnow : g.expiresAt ≤ now) : False := by
  have hv : validAtMcp now g = true := by
    simp only [verifyMcpGrant, Bool.and_eq_true] at h
    exact h.1.1.1.1
  simp only [validAtMcp, Bool.and_eq_true, decide_eq_true_eq] at hv
  cases hv.1.2 with
  | inl h0 => exact hexp h0
  | inr hlt => exact Nat.lt_irrefl now (Nat.lt_of_lt_of_le hlt hnow)

end Rc.GrantValidity
