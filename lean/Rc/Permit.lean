import Rc.FFI
import Rc.Core
import Rc.Lock

/-!
# Rc.Permit: Proof-carrying authority evidence (replaces GrantValidity + VerifiedGrant + Composition gate)

Zero hidden constants: `ClockPolicy` supplies the allowed future clock skew
(no hardcoded `60_000`). Grants use `Option WallMs` for expiry (`none` = no
expiry, no `0` sentinel) and `Cap` for permissions (narrowing = `Cap.meet`).
Verification produces a `Permit` value that downstream transitions consume
directly — zero boolean blindness and zero redundant re-verification.
-/
namespace Rc.Permit

/-- Caller-supplied clock tolerance for `issuedAt` skew. -/
structure ClockPolicy where
  maxFutureSkew : WallMs
deriving DecidableEq, Repr

/-- Browser/CLI control grant signed by a passkey credential in RC Lock. -/
structure ControlGrant where
  v : Nat
  clientId : String
  userId : String
  credentialId : String
  signingPubkey : ByteArray
  cap : Cap
  issuedAt : WallMs
  expiresAt : Option WallMs
deriving DecidableEq

/-- Account-scoped MCP v2 grant signed by an Owner's control key. -/
structure McpGrant where
  v : Nat
  id : String
  userId : String
  audience : String
  cap : Cap
  issuedAt : WallMs
  expiresAt : Option WallMs
deriving DecidableEq

def encOptWall : Option WallMs → ByteArray
  | none => encodeNat 0
  | some t => encodeNat (t.ms + 1)

def controlGrantBytes (g : ControlGrant) : ByteArray :=
  encodeTagged "rc-control-grant-v1"
    [ encodeNat g.v, g.clientId.toUTF8, g.userId.toUTF8, g.credentialId.toUTF8,
      g.signingPubkey, Lock.encCap g.cap, encodeNat g.issuedAt.ms,
      encOptWall g.expiresAt ]

def controlChallenge (g : ControlGrant) : ByteArray :=
  FFI.sha256 (controlGrantBytes g)

def mcpGrantBytes (g : McpGrant) : ByteArray :=
  encodeTagged "rc-mcp-grant-v2"
    [ encodeNat g.v, g.id.toUTF8, g.userId.toUTF8, g.audience.toUTF8,
      Lock.encCap g.cap, encodeNat g.issuedAt.ms, encOptWall g.expiresAt ]

def mcpGrantHash (g : McpGrant) : ByteArray :=
  FFI.sha256 (mcpGrantBytes g)

def mcpSigPayload (g : McpGrant) : ByteArray :=
  encodeTagged "rc-mcp-sig-v2" [mcpGrantHash g]

def tombstoneBytes (deviceId : String) : ByteArray :=
  encodeTagged "rc-tombstone-v1" [deviceId.toUTF8]

/-- Finite expiry check (`none` never expires; `some e` requires `now < e`). -/
def notExpired (now : WallMs) : Option WallMs → Bool
  | none => true
  | some exp => decide (now.ms < exp.ms)

def expiryAfterIssue (issued : WallMs) : Option WallMs → Bool
  | none => true
  | some exp => decide (issued.ms < exp.ms)

def validControlWindow (clk : ClockPolicy) (now : WallMs) (g : ControlGrant) : Bool :=
  decide (g.v = 1) && decide (!g.clientId.isEmpty) && decide (!g.userId.isEmpty) &&
  decide (g.issuedAt.ms ≤ now.ms + clk.maxFutureSkew.ms) &&
  notExpired now g.expiresAt

def validMcpWindow (clk : ClockPolicy) (now : WallMs) (g : McpGrant) : Bool :=
  decide (g.v = 2) && decide (g.audience = "account") &&
  decide (!g.id.isEmpty) && decide (!g.userId.isEmpty) &&
  decide (g.issuedAt.ms ≠ 0) &&
  decide (g.issuedAt.ms ≤ now.ms + clk.maxFutureSkew.ms) &&
  notExpired now g.expiresAt &&
  expiryAfterIssue g.issuedAt g.expiresAt

/-- Member's effective capability for a grant: `member.cap ⊓ grant.cap`. -/
def memberCap (s : Lock.Snapshot) (user : String) : Option Cap :=
  (s.members.find? fun m => decide (m.user = user)).map Lock.Member.cap

/-- Public key `controlKey` belongs to `user`'s credential set inside lock snapshot `s`.
Control keys are Ed25519 only (32 bytes); passkey (65-byte P-256) creds never satisfy this. -/
def memberHasControlKey (s : Lock.Snapshot) (user : String) (controlKey : ByteArray) : Bool :=
  match s.members.find? fun m => decide (m.user = user) with
  | some m => m.creds.any fun c => decide (c.2 = controlKey ∧ c.2.size = 32)
  | none => false

/-- Verify a ControlGrant against a locked snapshot (key resolved inside `s`). -/
def verifyControl (clk : ClockPolicy) (now : WallMs) (s : Lock.Snapshot)
    (g : ControlGrant) (sig : ByteArray) (reqCap : Cap) : Bool :=
  validControlWindow clk now g &&
  match memberCap s g.userId, Lock.memberCredPubkey s g.userId g.credentialId with
  | some mcap, some pk =>
      Cap.leB reqCap (Cap.meet mcap g.cap) &&
      FFI.ed25519Verify pk (controlChallenge g) sig
  | _, _ => false

/-- Verify an MCP grant against a locked snapshot + verified control signing key. -/
def verifyMcp (clk : ClockPolicy) (now : WallMs) (s : Lock.Snapshot)
    (controlKey : ByteArray) (g : McpGrant) (sig : ByteArray)
    (deviceId : String) (reqCap : Cap) : Bool :=
  validMcpWindow clk now g &&
  Lock.isOwner s g.userId &&
  memberHasControlKey s g.userId controlKey &&
  Cap.leB reqCap g.cap &&
  decide (deviceId ∈ s.devices) &&
  decide ((g.id, mcpGrantHash g) ∈ s.mcpHashes) &&
  FFI.ed25519Verify controlKey (mcpSigPayload g) sig

/-- Verify local operator/owner execution against a locked snapshot. -/
def verifyLocalOp (s : Lock.Snapshot) (userId deviceId : String) (reqCap : Cap) : Bool :=
  decide (deviceId ∈ s.devices) &&
  match memberCap s userId with
  | some mcap => Cap.leB reqCap mcap
  | none => false

/-- Actions authorized by a proof-carrying `Permit`. -/
inductive Action where
  | exec (deviceId : String) (cap : Cap)
  | erase (deviceId : String)
deriving DecidableEq

/-- Proof-carrying authority evidence: can only be constructed by passing
the corresponding cryptographic/lock verification. -/
inductive Permit (snap : Lock.ValidSnapshot) (clk : ClockPolicy) (now : WallMs) :
    Action → Type where
  | mcpExec (g : McpGrant) (controlKey sig : ByteArray) (deviceId : String) (reqCap : Cap)
      (h : verifyMcp clk now snap.val controlKey g sig deviceId reqCap = true) :
      Permit snap clk now (.exec deviceId reqCap)
  | controlExec (g : ControlGrant) (sig : ByteArray) (deviceId : String) (reqCap : Cap)
      (hdev : deviceId ∈ snap.val.devices)
      (h : verifyControl clk now snap.val g sig reqCap = true) :
      Permit snap clk now (.exec deviceId reqCap)
  | localExec (userId deviceId : String) (reqCap : Cap)
      (h : verifyLocalOp snap.val userId deviceId reqCap = true) :
      Permit snap clk now (.exec deviceId reqCap)
  | tombstone (deviceId : String) (serverPubkey sig : ByteArray)
      (h : FFI.ed25519Verify serverPubkey (tombstoneBytes deviceId) sig = true) :
      Permit snap clk now (.erase deviceId)

def authorizeMcp (snap : Lock.ValidSnapshot) (clk : ClockPolicy) (now : WallMs)
    (controlKey : ByteArray) (g : McpGrant) (sig : ByteArray)
    (deviceId : String) (reqCap : Cap) :
    Option (Permit snap clk now (.exec deviceId reqCap)) :=
  if h : verifyMcp clk now snap.val controlKey g sig deviceId reqCap = true then
    some (.mcpExec g controlKey sig deviceId reqCap h)
  else none

def authorizeControl (snap : Lock.ValidSnapshot) (clk : ClockPolicy) (now : WallMs)
    (g : ControlGrant) (sig : ByteArray)
    (deviceId : String) (reqCap : Cap) :
    Option (Permit snap clk now (.exec deviceId reqCap)) :=
  if hdev : deviceId ∈ snap.val.devices then
    if h : verifyControl clk now snap.val g sig reqCap = true then
      some (.controlExec g sig deviceId reqCap hdev h)
    else none
  else none

def authorizeLocal (snap : Lock.ValidSnapshot) (clk : ClockPolicy) (now : WallMs)
    (userId deviceId : String) (reqCap : Cap) :
    Option (Permit snap clk now (.exec deviceId reqCap)) :=
  if h : verifyLocalOp snap.val userId deviceId reqCap = true then
    some (.localExec userId deviceId reqCap h)
  else none

def authorizeTombstone (snap : Lock.ValidSnapshot) (clk : ClockPolicy) (now : WallMs)
    (deviceId : String) (serverPubkey sig : ByteArray) :
    Option (Permit snap clk now (.erase deviceId)) :=
  if h : FFI.ed25519Verify serverPubkey (tombstoneBytes deviceId) sig = true then
    some (.tombstone deviceId serverPubkey sig h)
  else none

/-! ### Theorems -/

theorem expired_not_accepted {now exp : WallMs} (h : exp.ms ≤ now.ms) :
    notExpired now (some exp) = false := by
  simp [notExpired]; omega

theorem mcp_expired_never_verified {clk : ClockPolicy} {now exp : WallMs}
    {s : Lock.Snapshot} {k sig : ByteArray} {g : McpGrant} {dev : String} {c : Cap}
    (hexp : g.expiresAt = some exp) (hle : exp.ms ≤ now.ms) :
    verifyMcp clk now s k g sig dev c = false := by
  simp [verifyMcp, validMcpWindow, hexp, expired_not_accepted hle]

theorem control_expired_never_verified {clk : ClockPolicy} {now exp : WallMs}
    {s : Lock.Snapshot} {sig : ByteArray} {g : ControlGrant} {c : Cap}
    (hexp : g.expiresAt = some exp) (hle : exp.ms ≤ now.ms) :
    verifyControl clk now s g sig c = false := by
  simp [verifyControl, validControlWindow, hexp, expired_not_accepted hle]

theorem mcp_requires_owner {clk : ClockPolicy} {now : WallMs}
    {s : Lock.Snapshot} {k sig : ByteArray} {g : McpGrant} {dev : String} {c : Cap}
    (h : verifyMcp clk now s k g sig dev c = true) :
    Lock.isOwner s g.userId = true := by
  simp only [verifyMcp, Bool.and_eq_true] at h
  grind

theorem memberHasControlKey_size {s : Lock.Snapshot} {user : String} {k : ByteArray}
    (h : memberHasControlKey s user k = true) : k.size = 32 := by
  unfold memberHasControlKey at h
  cases hfind : (s.members.find? fun m => decide (m.user = user)) with
  | none => simp [hfind] at h
  | some m =>
    simp only [hfind, List.any_eq_true, decide_eq_true_eq] at h
    obtain ⟨c, -, hc1, hc2⟩ := h
    rw [← hc1]; exact hc2

theorem mcp_control_key_in_snapshot {clk : ClockPolicy} {now : WallMs}
    {s : Lock.Snapshot} {k sig : ByteArray} {g : McpGrant} {dev : String} {c : Cap}
    (h : verifyMcp clk now s k g sig dev c = true) :
    ∃ m ∈ s.members, m.user = g.userId ∧ ∃ cid, (cid, k) ∈ m.creds ∧ k.size = 32 := by
  have hk : memberHasControlKey s g.userId k = true := by
    simp only [verifyMcp, Bool.and_eq_true] at h
    grind
  unfold memberHasControlKey at hk
  cases hm : s.members.find? (fun m => decide (m.user = g.userId)) with
  | none => simp [hm] at hk
  | some m =>
      simp only [hm] at hk
      have hmem : m ∈ s.members := List.mem_of_find?_eq_some hm
      have huser : m.user = g.userId := by
        have hp := List.find?_some hm
        simpa using hp
      obtain ⟨cred, hcmem, hcpred⟩ := List.any_eq_true.mp hk
      simp only [decide_eq_true_eq] at hcpred
      refine ⟨m, hmem, huser, cred.1, ?_, ?_⟩
      · rw [← hcpred.1]; exact hcmem
      · rw [← hcpred.1]; exact hcpred.2

theorem mcp_control_key_bound {clk : ClockPolicy} {now : WallMs}
    {s : Lock.Snapshot} {k sig : ByteArray} {g : McpGrant} {dev : String} {c : Cap}
    (h : verifyMcp clk now s k g sig dev c = true) :
    memberHasControlKey s g.userId k = true ∧ k.size = 32 := by
  have hk : memberHasControlKey s g.userId k = true := by
    simp only [verifyMcp, Bool.and_eq_true] at h
    grind
  exact ⟨hk, memberHasControlKey_size hk⟩

theorem mcp_device_member {clk : ClockPolicy} {now : WallMs}
    {s : Lock.Snapshot} {k sig : ByteArray} {g : McpGrant} {dev : String} {c : Cap}
    (h : verifyMcp clk now s k g sig dev c = true) :
    dev ∈ s.devices := by
  simp only [verifyMcp, Bool.and_eq_true, decide_eq_true_eq] at h
  grind

theorem mcp_hash_bound {clk : ClockPolicy} {now : WallMs}
    {s : Lock.Snapshot} {k sig : ByteArray} {g : McpGrant} {dev : String} {c : Cap}
    (h : verifyMcp clk now s k g sig dev c = true) :
    (g.id, mcpGrantHash g) ∈ s.mcpHashes := by
  simp only [verifyMcp, Bool.and_eq_true, decide_eq_true_eq] at h ⊢
  grind

theorem mcp_terminal_allows_observe {clk : ClockPolicy} {now : WallMs}
    {s : Lock.Snapshot} {k sig : ByteArray} {g : McpGrant} {dev : String}
    (h : verifyMcp clk now s k g sig dev Cap.mcpTerminal = true) :
    Cap.Le Cap.mcpObserve g.cap := by
  have hg : Cap.leB Cap.mcpTerminal g.cap = true := by
    simp only [verifyMcp, Bool.and_eq_true] at h
    grind
  exact Cap.le_trans Cap.mcpObserve_le_mcpTerminal hg

/-- Grant narrowing: verified control capability never exceeds member capability. -/
theorem control_narrowing_only {mcap gcap reqCap : Cap}
    (h : Cap.Le reqCap (Cap.meet mcap gcap)) :
    Cap.Le reqCap mcap ∧ Cap.Le reqCap gcap :=
  ⟨Cap.le_trans h (Cap.meet_le_left mcap gcap),
   Cap.le_trans h (Cap.meet_le_right mcap gcap)⟩

end Rc.Permit
