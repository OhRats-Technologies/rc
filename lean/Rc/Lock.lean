import Rc.FFI
import Rc.Core
import Rc.WebAuthn

/-!
# Rc.Lock: Self-contained RC Lock authority (replaces LockAuthority + ValidatedLock + PubkeyJoin)

Key simplifications over the legacy model:
- `Member` embeds `(credId, pubkey)` directly, closing the pubkey-join gap by
  construction (no separate `CredStore` or `SnapView` adapter).
- `Cap` semilattice replaces duplicate `Role` enums.
- `ValidSnapshot` bundles structural validity AND `ownerPresent`, making
  ownerless locked snapshots unrepresentable.
- No arbitrary `MAXGEN` cap: generation is unbounded `Nat`.
- Single injective `Rc.encodeTagged` codec for snapshot hashing and signing.
-/
namespace Rc.Lock

/-- Member entry with embedded `(credId, ed25519Pubkey)` pairs. -/
structure Member where
  user : String
  cap : Cap
  creds : List (String × ByteArray)
deriving DecidableEq

/-- API key record (public key only; `expiresAt = none` means never expires). -/
structure ApiKeyRec where
  id : String
  pubkey : ByteArray
  cap : Cap
  expiresAt : Option WallMs
deriving DecidableEq

/-- Self-contained RC Lock authority snapshot. -/
structure Snapshot where
  v : Nat
  workspaceId : String
  members : List Member
  apiKeys : List ApiKeyRec
  mcpHashes : List (String × ByteArray)
  schedules : List (String × ByteArray)
  devices : List String
deriving DecidableEq

/-- Strictly increasing string list (guarantees canonical order + no duplicates). -/
def sortedStrs : List String → Bool
  | [] => true
  | [_] => true
  | a :: b :: rest => decide (a < b) && sortedStrs (b :: rest)

/-- Architectural key/hash length: 32 bytes (Ed25519 pubkey & SHA-256 digest). -/
def hashBytes : Nat := 32

/-- Valid credential pubkey: Ed25519 (32 bytes) or P-256 uncompressed point (65 bytes, `0x04` prefix). -/
def validCredPubkey (pk : ByteArray) : Bool :=
  pk.size = 32 || (pk.size = 65 && pk.data.getD 0 0 = 0x04)

def validSnapshot (s : Snapshot) : Bool :=
  decide (s.v = 1) && decide (0 < s.workspaceId.length) &&
  s.members.all (fun m =>
    decide (0 < m.user.length) &&
    m.creds.all (fun c => decide (0 < c.1.length) && validCredPubkey c.2)) &&
  s.devices.all (fun d => decide (0 < d.length)) &&
  s.apiKeys.all (fun k => decide (0 < k.id.length ∧ k.pubkey.size = hashBytes)) &&
  s.mcpHashes.all (fun p => decide (p.2.size = hashBytes)) &&
  s.schedules.all (fun p => decide (p.2.size = hashBytes)) &&
  sortedStrs (s.members.map Member.user) &&
  sortedStrs (s.apiKeys.map ApiKeyRec.id) &&
  sortedStrs s.devices &&
  sortedStrs (s.mcpHashes.map Prod.fst) &&
  sortedStrs (s.schedules.map Prod.fst)

def isOwnerCap (c : Cap) : Bool := Cap.leB Cap.owner c

def ownerPresent (s : Snapshot) : Bool :=
  s.members.any fun m => isOwnerCap m.cap

def isOwner (s : Snapshot) (user : String) : Bool :=
  s.members.any fun m => decide (m.user = user) && isOwnerCap m.cap

/-- Lookup a credential public key belonging to `user` in `s`. -/
def memberCredPubkey (s : Snapshot) (user credId : String) : Option ByteArray :=
  (s.members.find? fun m => decide (m.user = user)).bind fun m =>
    (m.creds.find? fun c => decide (c.1 = credId)).map Prod.snd

/-- Lookup a credential public key belonging to an owner `user` in `s`. -/
def ownerCredPubkey (s : Snapshot) (user credId : String) : Option ByteArray :=
  (s.members.find? fun m => decide (m.user = user) && isOwnerCap m.cap).bind fun m =>
    (m.creds.find? fun c => decide (c.1 = credId)).map Prod.snd

/-- A snapshot guaranteed structurally valid and having at least one Owner. -/
abbrev ValidSnapshot := { s : Snapshot // validSnapshot s = true ∧ ownerPresent s = true }

def mkValidSnapshot (s : Snapshot) : Option ValidSnapshot :=
  if h : validSnapshot s = true ∧ ownerPresent s = true then some ⟨s, h⟩ else none

/-- Canonical encoding via the single injective `Rc.encodeTagged` codec. -/
def encCap (c : Cap) : ByteArray :=
  let bit (b : Bool) (n : Nat) : Nat := if b then n else 0
  encodeNat (bit c.observe 1 + bit c.terminal 2 + bit c.manageDevices 4 +
    bit c.manageWorkspaces 8 + bit c.adminKeys 16 + bit c.deleteAccount 32 +
    bit c.lockSync 64)

def encPair (p : String × ByteArray) : ByteArray :=
  encodeTagged "pair" [p.1.toUTF8, p.2]

def encMember (m : Member) : ByteArray :=
  encodeTagged "member" ([m.user.toUTF8, encCap m.cap] ++ m.creds.map encPair)

def encApiKey (k : ApiKeyRec) : ByteArray :=
  let exp := match k.expiresAt with | none => encodeNat 0 | some t => encodeNat (t.ms + 1)
  encodeTagged "apikey" [k.id.toUTF8, k.pubkey, encCap k.cap, exp]

def canonicalEncode (s : Snapshot) : ByteArray :=
  encodeTagged "rc-lock-snapshot-v1"
    [ encodeNat s.v
    , s.workspaceId.toUTF8
    , encodeTagged "members" (s.members.map encMember)
    , encodeTagged "apikeys" (s.apiKeys.map encApiKey)
    , encodeTagged "mcp" (s.mcpHashes.map encPair)
    , encodeTagged "sched" (s.schedules.map encPair)
    , encodeTagged "devices" (s.devices.map String.toUTF8) ]

def hash (s : Snapshot) : ByteArray := FFI.sha256 (canonicalEncode s)

def transitionPayload (gen : Nat) (prevHash nextHash : ByteArray) : ByteArray :=
  encodeTagged "rc-authority-v3" [encodeNat gen, prevHash, nextHash]

/-- Node-local RC Lock state. `locked` carries a `ValidSnapshot` by type. -/
inductive LockState where
  | missing
  | locked (snap : ValidSnapshot) (origin rpId : String) (gen : Nat)
  | corrupt
deriving DecidableEq

/-- Signed transition referencing a credential ID inside the current snapshot. -/
structure Transition where
  next : Snapshot
  prevHash : ByteArray
  signerUser : String
  signerCredId : String
  sig : ByteArray
  authData : ByteArray
  clientDataJson : ByteArray
deriving DecidableEq

def transitionChallenge (gen : Nat) (prevHash nextHash : ByteArray) : ByteArray :=
  FFI.sha256 (transitionPayload gen prevHash nextHash)

def verifyTransitionSig (origin rpId : String) (cur : Snapshot) (t : Transition) (gen : Nat) (pk : ByteArray) : Bool :=
  if !t.authData.isEmpty then
    WebAuthn.verifyAssertionFull { rpId := rpId, origin := origin } pk
      (transitionChallenge gen (hash cur) (hash t.next)) t.authData t.clientDataJson t.sig
  else
    pk.size = 32 && FFI.ed25519Verify pk (transitionPayload gen (hash cur) (hash t.next)) t.sig

inductive Rejection where
  | alreadyInitialized | notInitialized | corruptLock | invalidSnapshot
  | invalidOrigin | selfDeviceMissing | workspaceMismatch
  | staleTransition | signerNotOwner | signerNotRetained | badSignature
deriving DecidableEq, Repr

/-- TOFU initialization: succeeds only from `missing`, never overwrites. -/
def initializeLock (selfDevice : String) (st : LockState) (s : Snapshot)
    (origin rpId : String) : Except Rejection LockState :=
  match st with
  | .locked _ _ _ _ => .error .alreadyInitialized
  | .corrupt => .error .corruptLock
  | .missing =>
    match mkValidSnapshot s with
    | none => .error .invalidSnapshot
    | some vs =>
      if !s.devices.contains selfDevice then .error .selfDeviceMissing
      else if origin.isEmpty || rpId.isEmpty then .error .invalidOrigin
      else .ok (.locked vs origin rpId 0)

/-- Signed transition: verifies signer is an owner in `cur` AND `next`,
resolves the signing key *from `cur`*, and verifies the transition signature
(WebAuthn assertion when `authData` present, else Ed25519) over the tagged
transition payload. Generation increments by 1 (unbounded `Nat`). -/
def applyTransition (st : LockState) (t : Transition) : Except Rejection LockState :=
  match st with
  | .missing => .error .notInitialized
  | .corrupt => .error .corruptLock
  | .locked cur origin rpId g =>
    if t.next.workspaceId ≠ cur.val.workspaceId then .error .workspaceMismatch
    else if t.prevHash ≠ hash cur.val then .error .staleTransition
    else match mkValidSnapshot t.next with
      | none => .error .invalidSnapshot
      | some nextVs =>
        if !isOwner cur.val t.signerUser then .error .signerNotOwner
        else if !isOwner t.next t.signerUser then .error .signerNotRetained
        else match ownerCredPubkey cur.val t.signerUser t.signerCredId with
          | none => .error .badSignature
          | some pk =>
            if verifyTransitionSig origin rpId cur.val t g pk then
              .ok (.locked nextVs origin rpId (g + 1))
            else .error .badSignature

/-! ### Theorems -/

theorem tofu_once (selfDevice : String) (s : Snapshot) (origin rpId : String)
    (cur : ValidSnapshot) (co cr : String) (g : Nat) :
    initializeLock selfDevice (.locked cur co cr g) s origin rpId =
      .error .alreadyInitialized := rfl

theorem validSnapshot_has_owner (vs : ValidSnapshot) :
    ∃ m ∈ vs.val.members, isOwnerCap m.cap = true := by
  have h := vs.property.2
  simp [ownerPresent] at h
  exact h

theorem applyTransition_ok_facts {cur nextVs : ValidSnapshot} {origin origin' rpId rpId' : String}
    {g g' : Nat} {t : Transition}
    (h : applyTransition (.locked cur origin rpId g) t =
      .ok (.locked nextVs origin' rpId' g')) :
    nextVs.val = t.next ∧
    t.next.workspaceId = cur.val.workspaceId ∧
    t.prevHash = hash cur.val ∧
    g' = g + 1 ∧
    origin' = origin ∧
    rpId' = rpId ∧
    isOwner cur.val t.signerUser = true ∧
    isOwner t.next t.signerUser = true ∧
    ∃ pk, ownerCredPubkey cur.val t.signerUser t.signerCredId = some pk ∧
      verifyTransitionSig origin rpId cur.val t g pk = true := by
  simp only [applyTransition] at h
  by_cases hws : t.next.workspaceId ≠ cur.val.workspaceId
  · simp [hws] at h
  have hws' : t.next.workspaceId = cur.val.workspaceId := Decidable.of_not_not hws
  by_cases hprev : t.prevHash ≠ hash cur.val
  · simp [hws, hprev] at h
  have hprev' : t.prevHash = hash cur.val := Decidable.of_not_not hprev
  cases hmk : mkValidSnapshot t.next with
  | none => simp [hws, hprev, hmk] at h
  | some nvs =>
    have hnval : nvs.val = t.next := by
      unfold mkValidSnapshot at hmk
      split at hmk
      · injection hmk with heq; subst heq; rfl
      · cases hmk
    by_cases ho1 : isOwner cur.val t.signerUser = true
    · by_cases ho2 : isOwner t.next t.signerUser = true
      · cases hpk : ownerCredPubkey cur.val t.signerUser t.signerCredId with
        | none => simp [hws, hprev, hmk, ho1, ho2, hpk] at h
        | some pk =>
          by_cases hsig : verifyTransitionSig origin rpId cur.val t g pk = true
          · simp [hws, hprev, hmk, ho1, ho2, hpk, hsig] at h
            obtain ⟨rfl, rfl, rfl, rfl⟩ := h
            exact ⟨hnval, hws', hprev', rfl, rfl, rfl, ho1, ho2, pk, rfl, hsig⟩
          · simp [hws, hprev, hmk, ho1, ho2, hpk, hsig] at h
      · simp [hws, hprev, hmk, ho1, ho2] at h
    · simp [hws, hprev, hmk, ho1] at h

theorem passkey_transition_requires_assertion {origin rpId : String} {cur : Snapshot}
    {t : Transition} {gen : Nat} {pk : ByteArray}
    (hempty : t.authData.isEmpty = true) (hsize : pk.size = 65) :
    verifyTransitionSig origin rpId cur t gen pk = false := by
  simp [verifyTransitionSig, hempty, hsize]

theorem generation_monotone {cur nextVs : ValidSnapshot} {o o' r r' : String}
    {g g' : Nat} {t : Transition}
    (h : applyTransition (.locked cur o r g) t = .ok (.locked nextVs o' r' g')) :
    g < g' := by
  have hf := applyTransition_ok_facts h
  omega

theorem workspace_immutable {cur nextVs : ValidSnapshot} {o o' r r' : String}
    {g g' : Nat} {t : Transition}
    (h : applyTransition (.locked cur o r g) t = .ok (.locked nextVs o' r' g')) :
    nextVs.val.workspaceId = cur.val.workspaceId := by
  have hf := applyTransition_ok_facts h
  rw [hf.1]; exact hf.2.1

theorem stale_rejected {cur : ValidSnapshot} {o r : String} {g : Nat} {t : Transition}
    (hws : t.next.workspaceId = cur.val.workspaceId)
    (hprev : t.prevHash ≠ hash cur.val) :
    applyTransition (.locked cur o r g) t = .error .staleTransition := by
  simp [applyTransition, hws, hprev]

end Rc.Lock
