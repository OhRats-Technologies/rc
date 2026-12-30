import Rc.Core
import Rc.Json
import Rc.OAuthMcp
import Rc.LockChain
import Rc.LockWire
import Rc.GrantWire

/-!
# Rc.ServerStoreOAuth: OAuth / RC Lock persistence codecs for `Rc.ServerStore`

Owns the version-2 JSON codecs for `OAuthState` (clients, token families,
authorization requests, MCP grant records), the persisted server RC Lock
(`LockWire.decodePersistedLock` shape), and workspace lock chains.
All decoders are strict: a malformed required field yields `none`.
-/
namespace Rc.ServerStoreOAuth

open Rc.Json

/-! ### Shared helpers -/

def capToNat (c : Cap) : Nat :=
  (if c.observe then 1 else 0) + (if c.terminal then 2 else 0) +
  (if c.manageDevices then 4 else 0) + (if c.manageWorkspaces then 8 else 0) +
  (if c.adminKeys then 16 else 0) + (if c.deleteAccount then 32 else 0) +
  (if c.lockSync then 64 else 0)

def capOfNat (n : Nat) : Cap where
  observe := Nat.testBit n 0
  terminal := Nat.testBit n 1
  manageDevices := Nat.testBit n 2
  manageWorkspaces := Nat.testBit n 3
  adminKeys := Nat.testBit n 4
  deleteAccount := Nat.testBit n 5
  lockSync := Nat.testBit n 6

theorem capOfNat_capToNat (c : Cap) : capOfNat (capToNat c) = c := by
  cases c with | mk b0 b1 b2 b3 b4 b5 b6 =>
    cases b0 <;> cases b1 <;> cases b2 <;> cases b3 <;> cases b4 <;> cases b5 <;> cases b6 <;> rfl

def decStrVal (v : Value) : Option String :=
  match v with | .str s => some s | _ => none

theorem mapM_dec_enc {α β : Type} {enc : β → α} {dec : α → Option β}
    (h : ∀ x, dec (enc x) = some x) (l : List β) : (l.map enc).mapM dec = some l := by
  induction l with
  | nil => rfl
  | cons x xs ih => simp [List.mapM_cons, h x, ih]

/-- Strict list decode: missing/non-array field or any malformed item is `none`. -/
def decListStrict {α : Type} (root : Value) (k : String) (f : Value → Option α) :
    Option (List α) :=
  (getArr root k).bind fun xs => xs.mapM f

/-- Field readers with a strictness flag: in legacy mode a missing field takes
the default, a present-but-malformed field still fails. -/
def natField (strict : Bool) (v : Value) (k : String) (d : Nat) : Option Nat :=
  match lookup v k with
  | some (.num n) => if 0 ≤ n then some n.toNat else none
  | some _ => none
  | none => if strict then none else some d

def boolField (strict : Bool) (v : Value) (k : String) (d : Bool) : Option Bool :=
  match lookup v k with
  | some (.bool b) => some b
  | some _ => none
  | none => if strict then none else some d

def strField (strict : Bool) (v : Value) (k : String) (d : String) : Option String :=
  match lookup v k with
  | some (.str s) => some s
  | some _ => none
  | none => if strict then none else some d

def hexField (strict : Bool) (v : Value) (k : String) : Option ByteArray :=
  match lookup v k with
  | some (.str s) => LockWire.hexDecode s
  | some _ => none
  | none => if strict then none else some ByteArray.empty

def optWallField (strict : Bool) (v : Value) (k : String) : Option (Option WallMs) :=
  match lookup v k with
  | none => if strict then none else some none
  | some val => GrantWire.decOptWall (some val)

/-! ### OAuth clients -/

def encClient (c : OAuthMcp.OAuthClient) : Value :=
  .obj [("id", .str c.id), ("name", .str c.name),
        ("redirectUris", .arr (c.redirectUris.map Value.str)),
        ("createdAt", .num (c.createdAt.ms : Int))]

def decClient (v : Value) : Option OAuthMcp.OAuthClient := do
  let id ← getStr v "id"
  let name ← getStr v "name"
  let uris ← (getArr v "redirectUris").bind fun xs => xs.mapM decStrVal
  let created ← getNat v "createdAt"
  pure ⟨id, name, uris, ⟨created⟩⟩

theorem decClient_encClient (c : OAuthMcp.OAuthClient) :
    decClient (encClient c) = some c := by
  have hu : ((c.redirectUris.map Value.str).mapM decStrVal) = some c.redirectUris :=
    mapM_dec_enc (enc := Value.str) (dec := decStrVal) (fun _ => rfl) _
  simp [decClient, encClient, getStr, getNat, getArr, lookup, Int.natCast_nonneg, hu]

/-! ### OAuth authorization requests -/

def encRequest (r : OAuthMcp.OAuthRequest) : Value :=
  .obj [("id", .str r.id), ("userId", .str r.userId), ("clientId", .str r.clientId),
        ("redirectUri", .str r.redirectUri), ("state", .str r.state),
        ("challenge", .str r.challenge), ("resource", .str r.resource),
        ("scopes", .arr (r.scopes.map Value.str)), ("expiresAt", .num (r.expiresAt.ms : Int))]

def decRequest (v : Value) : Option OAuthMcp.OAuthRequest := do
  let id ← getStr v "id"; let uid ← getStr v "userId"; let cid ← getStr v "clientId"
  let uri ← getStr v "redirectUri"; let st ← getStr v "state"; let chal ← getStr v "challenge"
  let res ← getStr v "resource"
  let scopes ← (getArr v "scopes").bind fun xs => xs.mapM decStrVal
  let exp ← getNat v "expiresAt"
  pure ⟨id, uid, cid, uri, st, chal, res, scopes, ⟨exp⟩⟩

theorem decRequest_encRequest (r : OAuthMcp.OAuthRequest) :
    decRequest (encRequest r) = some r := by
  have hs : ((r.scopes.map Value.str).mapM decStrVal) = some r.scopes :=
    mapM_dec_enc (enc := Value.str) (dec := decStrVal) (fun _ => rfl) _
  simp [decRequest, encRequest, getStr, getNat, getArr, lookup, Int.natCast_nonneg, hs]

/-! ### Token families (v2 carries grant binding; legacy defaults it) -/

def encFam (f : OAuthMcp.TokenFamily) : Value :=
  .obj [("id", .str f.id), ("uid", .str f.userId), ("cid", .str f.clientId),
        ("gid", .str f.grantId), ("resource", .str f.resource), ("scope", .str f.scope),
        ("cap", .num (capToNat f.cap : Int)), ("ah", .str (hexEncode f.accessHash)),
        ("ae", .num (f.accessExp.ms : Int)), ("rh", .str (hexEncode f.refreshHash)),
        ("re", .num (f.refreshExp.ms : Int)), ("gexp", GrantWire.encOptWall f.grantExp),
        ("rev", .bool f.revoked),
        ("used", .arr (f.usedRefreshHashes.map fun h => Value.str (hexEncode h)))]

def decFamGen (strict : Bool) (v : Value) : Option OAuthMcp.TokenFamily := do
  let id ← getStr v "id"; let uid ← getStr v "uid"; let cid ← getStr v "cid"
  let gid ← strField strict v "gid" ""
  let res ← strField strict v "resource" ""
  let scope ← strField strict v "scope" ""
  let ah ← hexField strict v "ah"
  let ae ← natField strict v "ae" 0
  let rh ← hexField strict v "rh"
  let re ← natField strict v "re" 0
  let gexp ← optWallField strict v "gexp"
  let capN ← natField strict v "cap" 0
  let used ← match lookup v "used" with
    | none => if strict then none else some []
    | some (.arr xs) => xs.mapM fun x => match x with
        | .str s => LockWire.hexDecode s | _ => none
    | some _ => none
  let rev ← boolField strict v "rev" false
  pure ⟨id, uid, cid, gid, res, scope, capOfNat capN, ah, ⟨ae⟩, rh, ⟨re⟩, gexp, used, rev⟩

def decFam (v : Value) : Option OAuthMcp.TokenFamily := decFamGen true v

/-- Legacy v1 families lack `gid`/`resource`/`scope`/`gexp`; default them. -/
def decFamLegacy (v : Value) : Option OAuthMcp.TokenFamily := decFamGen false v

theorem decFam_encFam (f : OAuthMcp.TokenFamily) : decFam (encFam f) = some f := by
  have hused : ((f.usedRefreshHashes.map fun h => Value.str (hexEncode h)).mapM
      (fun x => match x with | .str s => LockWire.hexDecode s | _ => none)) =
      some f.usedRefreshHashes := by
    refine mapM_dec_enc (enc := fun h => (Value.str (hexEncode h) : Value))
      (dec := fun x => match x with | .str s => LockWire.hexDecode s | _ => none) ?_ _
    intro h; simp [LockWire.hexDecode_hexEncode]
  rcases f with ⟨id, uid, cid, gid, res, scope, cap, ah, ae, rh, re, gexp, used, rev⟩
  simp [decFam, decFamGen, encFam, getStr, lookup, hexField, natField, boolField, strField,
    optWallField, GrantWire.decOptWall_encOptWall, LockWire.hexDecode_hexEncode,
    capOfNat_capToNat, hused]

/-! ### MCP grant records -/

def grantStatusStr : OAuthMcp.GrantStatus → String
  | .active => "active" | .revoked => "revoked"

def encGrantRecord (r : OAuthMcp.McpGrantRecord) : Value :=
  .obj [("grant", GrantWire.encMcpGrant r.grant),
        ("controlKey", .str (hexEncode r.controlKey)),
        ("sig", .str (hexEncode r.sig)), ("status", .str (grantStatusStr r.status))]

def decGrantRecord (v : Value) : Option OAuthMcp.McpGrantRecord := do
  let g ← GrantWire.decMcpGrant (← lookup v "grant")
  let ck ← LockWire.hexDecode (← getStr v "controlKey")
  let sig ← LockWire.hexDecode (← getStr v "sig")
  let st ← getStr v "status"
  let status ← match st with
    | "active" => some OAuthMcp.GrantStatus.active
    | "revoked" => some OAuthMcp.GrantStatus.revoked
    | _ => none
  pure ⟨g, ck, sig, status⟩

theorem decGrantRecord_encGrantRecord (r : OAuthMcp.McpGrantRecord) :
    decGrantRecord (encGrantRecord r) = some r := by
  rcases r with ⟨g, ck, sig, st⟩
  cases st <;>
    simp [decGrantRecord, encGrantRecord, grantStatusStr, getStr, lookup,
      GrantWire.decMcpGrant_encMcpGrant, LockWire.hexDecode_hexEncode]

/-! ### Whole OAuth state (authorization codes are transient, not persisted) -/

def encOAuthState (st : OAuthMcp.OAuthState) : Value :=
  .obj [("clients", .arr (st.clients.map encClient)),
        ("families", .arr (st.families.map encFam)),
        ("requests", .arr (st.requests.map encRequest)),
        ("grants", .arr (st.grants.map encGrantRecord))]

def decOAuthState (v : Value) : Option OAuthMcp.OAuthState := do
  let clients ← decListStrict v "clients" decClient
  let families ← decListStrict v "families" decFam
  let requests ← decListStrict v "requests" decRequest
  let grants ← decListStrict v "grants" decGrantRecord
  pure ⟨clients, [], families, requests, grants⟩

/-! ### Persisted server RC Lock -/

/-- Encodes a validated locked snapshot in the `LockWire.decodePersistedLock`
shape `{snap, origin, rpId, gen}`. -/
def encPersistedLock (vs : Lock.ValidSnapshot) (origin rpId : String) (gen : Nat) : Value :=
  .obj [("snap", LockWire.encSnapshot vs.val), ("origin", .str origin),
        ("rpId", .str rpId), ("gen", .num (gen : Int))]

/-- `.missing` (and `.corrupt`, which is never persisted) encode as `null`. -/
def encLockState : Lock.LockState → Value
  | .locked vs o r g => encPersistedLock vs o r g
  | _ => .null

/-- `null`/missing decodes to `.missing`; anything else must decode strictly. -/
def decPersistedLock (j : Value) : Option Lock.LockState :=
  match j with
  | .null => some .missing
  | _ => (LockWire.decodePersistedLock j).map fun (vs, o, r, g) => .locked vs o r g

theorem decPersistedLock_encPersistedLock (vs : Lock.ValidSnapshot) (o r : String) (g : Nat)
    (hv : vs.val.v = 1) (hak : vs.val.apiKeys = []) (hsch : vs.val.schedules = [])
    (ho : o ≠ "") (hr : r ≠ "") :
    decPersistedLock (encPersistedLock vs o r g) = some (.locked vs o r g) := by
  obtain ⟨s, hs⟩ := vs
  have hsnap : LockWire.decSnapshot (LockWire.encSnapshot s) = some s :=
    LockWire.decSnapshot_encSnapshot s hv hak hsch
  have hmk : Lock.mkValidSnapshot s = some ⟨s, hs⟩ := by
    simp [Lock.mkValidSnapshot, hs]
  simp [decPersistedLock, encPersistedLock, LockWire.decodePersistedLock, getStr, getNat,
    lookup, hsnap, hmk, ho, hr]

/-! ### Workspace lock chains -/

def encChain (c : LockChain.WorkspaceChain) : Value :=
  .obj [("workspaceId", .str c.workspaceId), ("initial", LockWire.encSnapshot c.initial),
        ("origin", .str c.origin), ("rpId", .str c.rpId),
        ("transitions", .arr (c.transitions.map LockWire.encTransition))]

def decChain (j : Value) : Option LockChain.WorkspaceChain := do
  let ws ← getStr j "workspaceId"
  let initial ← LockWire.decSnapshot (← lookup j "initial")
  let origin ← getStr j "origin"
  let rpId ← getStr j "rpId"
  let transitions ← (getArr j "transitions").bind fun xs => xs.mapM LockWire.decTransition
  pure ⟨ws, initial, origin, rpId, transitions⟩

/- Chain roundtrip (`decChain ∘ encChain = id`) is not provable until
`LockWire.encTransition`/`decTransition` also carry `Transition.authData` and
`Transition.clientDataJson` (currently dropped by that codec). -/

end Rc.ServerStoreOAuth
