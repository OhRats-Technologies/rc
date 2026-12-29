import Rc.FFI
import Rc.Effects

/-!
RC Lock snapshot authority: TOFU init + signed transitions of the Node-local
snapshot. Replaces `pkg/node/lock.go`, fixing scouted holes:

- Go `ValidateSnapshot`: only `v == 1` + non-blank workspace (near-empty).
  `validSnapshot` also requires non-empty member/device/API-key ids, strictly
  sorted (duplicate-free) users/API-key ids/device ids/MCP ids/schedule ids,
  32-byte API public keys and grant/schedule hashes; callers also require
  `ownerPresent` and (at init) `selfDevice ∈ devices`.
- Go `BootstrapLock` silently succeeded if a lock existed. Here TOFU is
  once-only: `locked` → `.alreadyInitialized`, `corrupt` refuses too.
- Go `SyncLock` never required the signer to survive as owner in `next`, and
  had no generation bound. Both required here (`generation < MAXGEN`).
- Go verified Ed25519 over `rc-authority-v3\n{gen}\n{prevHash}\n{nextHash}`
  (hex); shape kept in `payload`. Hashes are over `canonicalEncode`, not Go
  JSON — signatures are not Go-interoperable.

`canonicalEncode`: fixed field order, length-prefixed fields, count-prefixed
lists in supplied order (encoder does not sort; `validSnapshot` rejects
unsorted). Signer check = Lean half of Go `VerifyControlProof` (current
owner ∧ `FFI.ed25519Verify signerPubkey payload sig`); pubkey↔credential
binding + passkey proof are composition work (`Rc.AuthAcceptance`).

TODO proofs: `canonicalEncode` injective (length-prefix decoding); hash
equality then conflates snapshots only via assumed SHA-256 collision
resistance. `sortedStrs` ⟺ `List.Pairwise (· < ·)`. Reachable-`locked`⇒valid
invariant over the composed runtime. `payload` agreement with any native
signer — pin by fixture.

TODO (not here): `v = 2` migration; scope vocabulary; per-member credential
existence; `expiresAt` vs `FFI.nowMs` (IO axiom — shim supplies `now`);
origin/RP normalization (`Rc.OriginPolicy`; here only non-empty);
`signerPubkey`↔credential binding and grant freshness; `MAXGEN` value.
-/
namespace Rc.LockAuthority

inductive Role where
  | viewer | operator | owner
deriving DecidableEq, Repr

structure Member where -- user id, role, credential ids
  user : String
  role : Role
  creds : List String
deriving DecidableEq, Repr

structure ApiKeyRec where -- Ed25519 *public* key only; scopes; expiry (ms)
  id : String
  pubkey : ByteArray
  scopes : List String
  expiresAt : Rc.Time
deriving DecidableEq -- no Repr: core has no Repr ByteArray instance

structure Snapshot where -- mcpHashes/schedules: id ↦ SHA-256 of grant/permit material
  v : Nat
  workspaceId : String
  members : List Member
  apiKeys : List ApiKeyRec
  mcpHashes : List (String × ByteArray)
  schedules : List (String × ByteArray)
  devices : List String
deriving DecidableEq

inductive LockState where -- corrupt = unreadable persisted lock: refuse, never overwrite
  | missing
  | locked (snapshot : Snapshot) (origin rpId : String) (generation : Nat)
  | corrupt
deriving DecidableEq

structure Transition where -- next snapshot, prev hash, signer, its pubkey, signature
  next : Snapshot
  prevHash : ByteArray
  signerUser : String
  signerPubkey : ByteArray
  sig : ByteArray
deriving DecidableEq

inductive Rejection where
  | alreadyInitialized | notInitialized | corruptLock | invalidSnapshot
  | invalidOrigin | ownerRequired | selfDeviceMissing | workspaceMismatch
  | staleTransition | generationExhausted | signerNotOwner | signerNotRetained
  | badSignature
deriving DecidableEq, Repr

def MAXGEN : Nat := 1024 * 1024 * 1024 -- transitions require generation < MAXGEN

/-! ### Canonical encoding -/

-- Length-prefixed fields "{size}:{bytes}\n": concatenation stays unambiguous.
def encField (b : ByteArray) : ByteArray :=
  (toString b.size).toUTF8 ++ ":".toUTF8 ++ b ++ "\n".toUTF8
def encStr (s : String) : ByteArray := encField s.toUTF8
def encNat (n : Nat) : ByteArray := encField (toString n).toUTF8

def roleTag : Role → String
  | .viewer => "viewer" | .operator => "operator" | .owner => "owner"

def encMember (m : Member) : ByteArray :=
  encStr m.user ++ encStr (roleTag m.role) ++ encNat m.creds.length ++
  m.creds.foldl (fun acc c => acc ++ encStr c) ByteArray.empty
def encApiKey (k : ApiKeyRec) : ByteArray :=
  encStr k.id ++ encField k.pubkey ++ encNat k.scopes.length ++
  k.scopes.foldl (fun acc s => acc ++ encStr s) ByteArray.empty ++ encNat k.expiresAt
def encPair (p : String × ByteArray) : ByteArray := encStr p.1 ++ encField p.2

/-- Count-prefixed list encoding, items in supplied order. -/
def encList {α : Type} (enc : α → ByteArray) (l : List α) : ByteArray :=
  encNat l.length ++ l.foldl (fun acc x => acc ++ enc x) ByteArray.empty

/-- Deterministic snapshot encoding: fields in declaration order. Lists use
supplied order; valid snapshots supply them sorted (see `validSnapshot`). -/
def canonicalEncode (s : Snapshot) : ByteArray :=
  encNat s.v ++ encStr s.workspaceId ++ encList encMember s.members ++
  encList encApiKey s.apiKeys ++ encList encPair s.mcpHashes ++
  encList encPair s.schedules ++ encList encStr s.devices

/-- Snapshot hash chaining transitions: `FFI.sha256 ∘ canonicalEncode`. -/
noncomputable def hash : Snapshot → ByteArray := FFI.sha256 ∘ canonicalEncode

def hexDigit : Nat → Char
  | 0 => '0' | 1 => '1' | 2 => '2' | 3 => '3' | 4 => '4' | 5 => '5' | 6 => '6' | 7 => '7'
  | 8 => '8' | 9 => '9' | 10 => 'a' | 11 => 'b' | 12 => 'c' | 13 => 'd' | 14 => 'e' | 15 => 'f'
  | _ => '0'
def hexByte (b : UInt8) : String := s!"{hexDigit (b.toNat / 16)}{hexDigit (b.toNat % 16)}"
def hexEncode (b : ByteArray) : String :=
  b.data.toList.foldl (fun acc byte => acc ++ hexByte byte) ""

-- Payload mirroring Go's rc-authority-v3 format; binds gen + both snapshots.
def payload (generation : Nat) (prevHash nextHash : ByteArray) : ByteArray :=
  s!"rc-authority-v3\n{generation}\n{hexEncode prevHash}\n{hexEncode nextHash}".toUTF8

/-! ### Snapshot validity -/

def sortedStrs : List String → Bool -- strictly increasing ⟹ duplicate-free
  | [] => true | [_] => true
  | a :: b :: rest => decide (a < b) && sortedStrs (b :: rest)

-- Structural validity (fix for Go's near-empty check); owner/self-device
-- presence are caller checks, not folded in here.
def validSnapshot (s : Snapshot) : Bool :=
  decide (s.v = 1) && decide (0 < s.workspaceId.length) &&
  s.members.all (fun m => decide (0 < m.user.length)) &&
  s.devices.all (fun d => decide (0 < d.length)) &&
  s.apiKeys.all (fun k => decide (0 < k.id.length ∧ k.pubkey.size = 32)) &&
  s.mcpHashes.all (fun p => decide (p.2.size = 32)) &&
  s.schedules.all (fun p => decide (p.2.size = 32)) &&
  sortedStrs (s.members.map Member.user) && sortedStrs (s.apiKeys.map ApiKeyRec.id) &&
  sortedStrs s.devices && sortedStrs (s.mcpHashes.map Prod.fst) &&
  sortedStrs (s.schedules.map Prod.fst)

def ownerPresent (s : Snapshot) : Bool := -- some member is owner (via List.any)
  s.members.any (fun m => decide (m.role = Role.owner))

theorem ownerPresent_iff (s : Snapshot) :
    ownerPresent s = true ↔ ∃ m ∈ s.members, m.role = Role.owner := by
  simp [ownerPresent]

def isOwner (s : Snapshot) (user : String) : Bool := -- user ∈ s with owner role
  s.members.any (fun m => decide (m.user = user ∧ m.role = Role.owner))

/-! ### TOFU initialization -/

-- TOFU init: only on `missing`, valid snapshot with owner + this device +
-- non-empty origin/RP. Existing locks never overwritten. Gen starts at 0.
def initializeLock (selfDevice : String) (st : LockState) (s : Snapshot)
    (origin rpId : String) : Except Rejection LockState :=
  match st with
  | .locked _ _ _ _ => .error .alreadyInitialized
  | .corrupt => .error .corruptLock
  | .missing =>
    if validSnapshot s = true then
    if ownerPresent s = true then
    if s.devices.contains selfDevice = true then
    if origin ≠ "" ∧ rpId ≠ "" then .ok (.locked s origin rpId 0)
    else .error .invalidOrigin
    else .error .selfDeviceMissing
    else .error .ownerRequired
    else .error .invalidSnapshot

theorem tofu_once (selfDevice : String) (s : Snapshot) (origin rpId : String)
    (cur : Snapshot) (curOrigin curRpId : String) (gen : Nat) :
    initializeLock selfDevice (.locked cur curOrigin curRpId gen) s origin rpId =
      .error .alreadyInitialized := by simp [initializeLock]
theorem lock_tofu_once (selfDevice : String) (s : Snapshot) (origin rpId : String)
    (cur : Snapshot) (curOrigin curRpId : String) (gen : Nat) :
    initializeLock selfDevice (.locked cur curOrigin curRpId gen) s origin rpId =
      .error .alreadyInitialized :=
  tofu_once selfDevice s origin rpId cur curOrigin curRpId gen

/-! ### Signed transitions -/

-- Signed transition, checks in order: same workspace; prevHash = current
-- hash (anti-stale); gen < MAXGEN; valid next with owner; signer owner in
-- current *and* retained in next; Ed25519 valid over payload. Gen +1.
noncomputable def applyTransition (st : LockState) (t : Transition) : Except Rejection LockState :=
  match st with
  | .missing => .error .notInitialized
  | .corrupt => .error .corruptLock
  | .locked s origin rpId g =>
    if t.next.workspaceId = s.workspaceId then
    if t.prevHash = hash s then
    if g < MAXGEN then
    if validSnapshot t.next = true then
    if ownerPresent t.next = true then
    if isOwner s t.signerUser = true then
    if isOwner t.next t.signerUser = true then
    if FFI.ed25519Verify t.signerPubkey (payload g (hash s) (hash t.next)) t.sig = true then
      .ok (.locked t.next origin rpId (g + 1))
    else .error .badSignature
    else .error .signerNotRetained
    else .error .signerNotOwner
    else .error .ownerRequired
    else .error .invalidSnapshot
    else .error .generationExhausted
    else .error .staleTransition
    else .error .workspaceMismatch

def generationOf : LockState → Nat -- missing/corrupt report 0 (effect tagging only)
  | .locked _ _ _ g => g
  | _ => 0

-- Effect wrapper: success ↦ (newState, [persistLock (encode next) (g+1)]);
-- rejection ↦ unchanged state, no effects (reason discarded by signature —
-- callers needing it use `applyTransition` directly).
noncomputable def applyWithEffect (st : LockState) (t : Transition) : LockState × List Rc.Effect :=
  match applyTransition st t with
  | .ok st' => (st', [.persistLock (canonicalEncode t.next) (generationOf st')])
  | .error _ => (st, [])

/-! ### Theorems -/

-- Success ⟺ all preconditions, landing on `next` at gen g+1, same origin/RP.
theorem applyTransition_eq_ok_iff {s : Snapshot} {origin rpId : String} {g : Nat}
    {t : Transition} {st' : LockState} :
    applyTransition (.locked s origin rpId g) t = .ok st' ↔
      t.next.workspaceId = s.workspaceId ∧ t.prevHash = hash s ∧ g < MAXGEN ∧
      validSnapshot t.next = true ∧ ownerPresent t.next = true ∧
      isOwner s t.signerUser = true ∧ isOwner t.next t.signerUser = true ∧
      FFI.ed25519Verify t.signerPubkey (payload g (hash s) (hash t.next)) t.sig = true ∧
      st' = .locked t.next origin rpId (g + 1) := by
  constructor
  · intro h
    simp only [applyTransition] at h
    split at h <;> (try split at h) <;> (try split at h) <;> (try split at h) <;>
      (try split at h) <;> (try split at h) <;> (try split at h) <;> (try split at h) <;>
      (try simp at h) <;> simp_all
  · rintro ⟨hws, hprev, hgen, hvalid, howner, hsigner, hretain, hsig, rfl⟩
    simp [applyTransition, hws, hprev, hgen, hvalid, howner, hsigner, hretain, hsig]

theorem generation_succ {s : Snapshot} {origin rpId : String} {g : Nat} {t : Transition}
    {s' : Snapshot} {origin' rpId' : String} {g' : Nat}
    (h : applyTransition (.locked s origin rpId g) t = .ok (.locked s' origin' rpId' g')) :
    g' = g + 1 := by
  rw [applyTransition_eq_ok_iff] at h
  obtain ⟨_, _, _, _, _, _, _, _, hst'⟩ := h
  cases hst'; rfl
theorem generation_monotone {s : Snapshot} {origin rpId : String} {g : Nat} {t : Transition}
    {s' : Snapshot} {origin' rpId' : String} {g' : Nat}
    (h : applyTransition (.locked s origin rpId g) t = .ok (.locked s' origin' rpId' g')) :
    g < g' := by have hsucc := generation_succ h; omega
theorem workspace_immutable {s : Snapshot} {origin rpId : String} {g : Nat} {t : Transition}
    {s' : Snapshot} {origin' rpId' : String} {g' : Nat}
    (h : applyTransition (.locked s origin rpId g) t = .ok (.locked s' origin' rpId' g')) :
    s'.workspaceId = s.workspaceId := by
  rw [applyTransition_eq_ok_iff] at h
  obtain ⟨hws, _, _, _, _, _, _, _, hst'⟩ := h
  cases hst'; exact hws
theorem owner_never_lost {s : Snapshot} {origin rpId : String} {g : Nat} {t : Transition}
    {st' : LockState} (h : applyTransition (.locked s origin rpId g) t = .ok st') :
    ownerPresent t.next = true := by
  rw [applyTransition_eq_ok_iff] at h; exact h.2.2.2.2.1
theorem stale_rejected {s : Snapshot} {origin rpId : String} {g : Nat} {t : Transition}
    (hws : t.next.workspaceId = s.workspaceId) (hprev : t.prevHash ≠ hash s) :
    applyTransition (.locked s origin rpId g) t = .error .staleTransition := by
  simp [applyTransition, hws, hprev]

theorem applyWithEffect_success {s : Snapshot} {origin rpId : String} {g : Nat} {t : Transition}
    (h : applyTransition (.locked s origin rpId g) t = .ok (.locked t.next origin rpId (g + 1))) :
    applyWithEffect (.locked s origin rpId g) t =
      (.locked t.next origin rpId (g + 1),
        [Rc.Effect.persistLock (canonicalEncode t.next) (g + 1)]) := by
  simp [applyWithEffect, h, generationOf]
theorem applyWithEffect_failure {st : LockState} {t : Transition} {e : Rejection}
    (h : applyTransition st t = .error e) :
    applyWithEffect st t = (st, []) := by
  simp [applyWithEffect, h]

end Rc.LockAuthority

-- `initialize` is a Lean keyword, so the spec-named entry point is this alias.
abbrev Rc.LockAuthority.initialize := Rc.LockAuthority.initializeLock
