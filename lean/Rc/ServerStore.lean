import Rc.RealFFI
import Rc.FFI
import Rc.Core
import Rc.Json
import Rc.Auth
import Rc.Domain
import Rc.OAuthMcp
import Rc.ServerTypes
import Rc.ServerStoreOAuth

/-!
# Rc.ServerStore: Durable atomic server state persistence under `dataDir`

Version-2 JSON (`"v":2`): nodeName/publicMode, RC Lock, auth (users, creds,
ceremonies, sessions, API keys, control keys), domain (workspaces/devices/
tombstones), OAuth state, workspace chains. Processes/replay/flows are never
persisted. V2 decoding is strict (any malformed field fails); legacy v1 files
migrate with defaults for new fields. Saves use `RealFFI.writeAtomicMode`.
-/
namespace Rc.ServerStore

open Rc.Json
open Rc.ServerStoreOAuth

/-! ### Auth codecs (`*Legacy` decoders default missing fields) -/

def encUser (u : Auth.User) : Value :=
  .obj [("id", .str u.id), ("name", .str u.displayName)]

def decUser (v : Value) : Option Auth.User := do
  let id ← getStr v "id"; let name ← getStr v "name"; pure ⟨id, name⟩

def encCred (c : Auth.PasskeyCred) : Value :=
  .obj [("id", .str c.credId), ("uid", .str c.userId),
        ("pk", .str (hexEncode c.pubkey)), ("sc", .num (c.signCount : Int))]

private def decCredGen (strict : Bool) (v : Value) : Option Auth.PasskeyCred := do
  let id ← getStr v "id"; let uid ← getStr v "uid"
  let pk ← hexField strict v "pk"; let sc ← natField strict v "sc" 0; pure ⟨id, uid, pk, sc⟩

def decCred (v : Value) : Option Auth.PasskeyCred := decCredGen true v
def decCredLegacy (v : Value) : Option Auth.PasskeyCred := decCredGen false v

theorem decCred_encCred (c : Auth.PasskeyCred) : decCred (encCred c) = some c := by
  simp [decCred, decCredGen, encCred, getStr, lookup, hexField, natField, LockWire.hexDecode_hexEncode]

def encSess (s : Auth.Session) : Value :=
  .obj [("th", .str (hexEncode s.tokenHash)), ("uid", .str s.userId),
        ("exp", .num (s.expiresAt.ms : Int)), ("su", GrantWire.encOptWall s.steppedUpUntil)]

private def decSessGen (strict : Bool) (v : Value) : Option Auth.Session := do
  let th ← hexField strict v "th"; let uid ← getStr v "uid"
  let exp ← natField strict v "exp" 0; let su ← optWallField strict v "su"; pure ⟨th, uid, ⟨exp⟩, su⟩

def decSess (v : Value) : Option Auth.Session := decSessGen true v
def decSessLegacy (v : Value) : Option Auth.Session := decSessGen false v

theorem decSess_encSess (s : Auth.Session) : decSess (encSess s) = some s := by
  simp [decSess, decSessGen, encSess, getStr, lookup, hexField, natField, optWallField,
    GrantWire.decOptWall_encOptWall, LockWire.hexDecode_hexEncode]

def encApiKey (k : Auth.ApiKey) : Value :=
  .obj [("id", .str k.id), ("uid", .str k.userId), ("pk", .str (hexEncode k.pubkey)),
        ("cap", .num (capToNat k.cap : Int)), ("exp", GrantWire.encOptWall k.expiresAt), ("rev", .bool k.revoked)]

private def decApiKeyGen (strict : Bool) (v : Value) : Option Auth.ApiKey := do
  let id ← getStr v "id"; let uid ← getStr v "uid"; let pk ← hexField strict v "pk"
  let capN ← natField strict v "cap" 0; let exp ← optWallField strict v "exp"
  let rev ← boolField strict v "rev" false; pure ⟨id, uid, pk, capOfNat capN, exp, rev⟩

def decApiKey (v : Value) : Option Auth.ApiKey := decApiKeyGen true v
def decApiKeyLegacy (v : Value) : Option Auth.ApiKey := decApiKeyGen false v

theorem decApiKey_encApiKey (k : Auth.ApiKey) : decApiKey (encApiKey k) = some k := by
  simp [decApiKey, decApiKeyGen, encApiKey, getStr, lookup, hexField, natField, boolField, optWallField,
    GrantWire.decOptWall_encOptWall, LockWire.hexDecode_hexEncode, capOfNat_capToNat]

def encControlKey (k : Auth.ControlKey) : Value :=
  .obj [("id", .str k.keyId), ("uid", .str k.userId), ("pk", .str (hexEncode k.pubkey)), ("exp", .num (k.expiresAt.ms : Int))]

def decControlKey (v : Value) : Option Auth.ControlKey := do
  let id ← getStr v "id"; let uid ← getStr v "uid"
  let pk ← LockWire.hexDecode (← getStr v "pk"); let exp ← getNat v "exp"; pure ⟨id, uid, pk, ⟨exp⟩⟩

theorem decControlKey_encControlKey (k : Auth.ControlKey) : decControlKey (encControlKey k) = some k := by
  simp [decControlKey, encControlKey, getStr, getNat, lookup, LockWire.hexDecode_hexEncode]

def encControlAuth (a : Auth.ControlAuth) : Value :=
  .obj [("id", .str a.id), ("uid", .str a.userId), ("kid", .str a.keyId),
        ("pk", .str (hexEncode a.pubkey)), ("cer", .str a.ceremonyId), ("exp", .num (a.expiresAt.ms : Int))]

def decControlAuth (v : Value) : Option Auth.ControlAuth := do
  let id ← getStr v "id"; let uid ← getStr v "uid"; let kid ← getStr v "kid"
  let pk ← LockWire.hexDecode (← getStr v "pk"); let cer ← getStr v "cer"
  let exp ← getNat v "exp"; pure ⟨id, uid, kid, pk, cer, ⟨exp⟩⟩

theorem decControlAuth_encControlAuth (a : Auth.ControlAuth) : decControlAuth (encControlAuth a) = some a := by
  simp [decControlAuth, encControlAuth, getStr, getNat, lookup, LockWire.hexDecode_hexEncode]

def encCeremonyKind : Auth.CeremonyKind → String
  | .setup => "setup" | .register => "register" | .login => "login" | .stepUp => "stepUp"

def decCeremonyKind : String → Option Auth.CeremonyKind
  | "setup" => some .setup | "register" => some .register
  | "login" => some .login | "stepUp" => some .stepUp | _ => none

def encCeremonyState : Auth.CeremonyState → Value
  | .active chal kind uid exp => .obj [("st", .str "active"), ("chal", .str (hexEncode chal)),
      ("kind", .str (encCeremonyKind kind)),
      ("uid", match uid with | none => .null | some u => .str u), ("exp", .num (exp.ms : Int))]
  | .consumed => .obj [("st", .str "consumed")]

def decCeremonyState (v : Value) : Option Auth.CeremonyState := do
  let st ← getStr v "st"
  match st with
  | "consumed" => some .consumed
  | "active" => do
      let chal ← LockWire.hexDecode (← getStr v "chal"); let kind ← decCeremonyKind (← getStr v "kind")
      let uid ← match lookup v "uid" with | some .null => some none | some (.str u) => some (some u) | _ => none
      let exp ← getNat v "exp"; pure (.active chal kind uid ⟨exp⟩)
  | _ => none

def encCeremony (p : String × Auth.CeremonyState) : Value :=
  .obj [("id", .str p.1), ("state", encCeremonyState p.2)]

def decCeremony (v : Value) : Option (String × Auth.CeremonyState) := do
  let id ← getStr v "id"; let st ← decCeremonyState (← lookup v "state"); pure (id, st)

theorem decCeremony_encCeremony (p : String × Auth.CeremonyState) : decCeremony (encCeremony p) = some p := by
  rcases p with ⟨id, st⟩
  cases st with
  | consumed => simp [decCeremony, encCeremony, decCeremonyState, encCeremonyState, getStr, lookup]
  | active chal kind uid exp =>
      cases kind <;> cases uid <;>
        simp [decCeremony, encCeremony, decCeremonyState, encCeremonyState, encCeremonyKind, decCeremonyKind,
          getStr, getNat, lookup, LockWire.hexDecode_hexEncode]

/-! ### Domain codecs -/

def encMemberEntry (m : String × Cap) : Value :=
  .obj [("u", .str m.1), ("c", .num (capToNat m.2 : Int))]

private def decMemberGen (strict : Bool) (x : Value) : Option (String × Cap) := do
  let u ← getStr x "u"; let c ← natField strict x "c" 0; pure (u, capOfNat c)

theorem decMemberGen_encMemberEntry (m : String × Cap) :
    decMemberGen true (encMemberEntry m) = some m := by
  simp [decMemberGen, encMemberEntry, getStr, lookup, natField, capOfNat_capToNat]

def encWs (w : Domain.Workspace) : Value :=
  .obj [("id", .str w.id), ("name", .str w.name), ("pers", .bool w.personal),
        ("ms", .arr (w.members.map encMemberEntry))]

private def decWsGen (strict : Bool) (v : Value) : Option Domain.Workspace := do
  let id ← getStr v "id"; let name ← getStr v "name"; let pers ← boolField strict v "pers" false
  let ms ← match lookup v "ms" with
    | none => if strict then none else some []
    | some (.arr xs) => xs.mapM (decMemberGen strict)
    | some _ => none
  pure ⟨id, name, pers, ms⟩

def decWs (v : Value) : Option Domain.Workspace := decWsGen true v
def decWsLegacy (v : Value) : Option Domain.Workspace := decWsGen false v

theorem decWs_encWs (w : Domain.Workspace) : decWs (encWs w) = some w := by
  have hm : (w.members.map encMemberEntry).mapM (decMemberGen true) = some w.members :=
    mapM_dec_enc (enc := encMemberEntry) (dec := decMemberGen true) decMemberGen_encMemberEntry _
  simp [decWs, decWsGen, encWs, getStr, lookup, boolField, hm]

def encDev (d : Domain.Device) : Value :=
  .obj [("id", .str d.id), ("ws", .str d.workspaceId), ("name", .str d.name),
        ("plat", .str d.platform), ("pk", .str (hexEncode d.pubkeyEd25519)), ("gen", .num (d.lockGen : Int)),
        ("ver", .str d.version)]

private def decDevGen (strict : Bool) (v : Value) : Option Domain.Device := do
  let id ← getStr v "id"; let ws ← getStr v "ws"; let name ← getStr v "name"
  let plat ← strField strict v "plat" "linux"; let pk ← hexField strict v "pk"
  let gen ← natField strict v "gen" 0; let ver ← strField strict v "ver" ""; pure ⟨id, ws, name, plat, pk, gen, ver⟩

def decDev (v : Value) : Option Domain.Device := decDevGen true v
def decDevLegacy (v : Value) : Option Domain.Device := decDevGen false v

theorem decDev_encDev (d : Domain.Device) : decDev (encDev d) = some d := by
  simp [decDev, decDevGen, encDev, getStr, lookup, strField, hexField, natField, LockWire.hexDecode_hexEncode]

def encTomb (t : Domain.Tombstone) : Value :=
  .obj [("id", .str t.deviceId), ("pk", .str (hexEncode t.pubkeyEd25519))]

private def decTombGen (strict : Bool) (v : Value) : Option Domain.Tombstone := do
  let id ← getStr v "id"; let pk ← hexField strict v "pk"; pure ⟨id, pk⟩

def decTomb (v : Value) : Option Domain.Tombstone := decTombGen true v
def decTombLegacy (v : Value) : Option Domain.Tombstone := decTombGen false v

theorem decTomb_encTomb (t : Domain.Tombstone) : decTomb (encTomb t) = some t := by
  simp [decTomb, decTombGen, encTomb, getStr, lookup, hexField, LockWire.hexDecode_hexEncode]

/-! ### Whole-state encode/decode -/

def encAuth (a : Auth.AuthState) : Value :=
  .obj [("users", .arr (a.users.map encUser)), ("creds", .arr (a.creds.map encCred)),
        ("ceremonies", .arr (a.ceremonies.map encCeremony)), ("sessions", .arr (a.sessions.map encSess)),
        ("apiKeys", .arr (a.apiKeys.map encApiKey)), ("controlKeys", .arr (a.controlKeys.map encControlKey)),
        ("controlAuths", .arr (a.controlAuths.map encControlAuth))]

private def decAuth (v : Value) : Option Auth.AuthState := do
  let users ← decListStrict v "users" decUser; let creds ← decListStrict v "creds" decCred
  let ceremonies ← decListStrict v "ceremonies" decCeremony; let sessions ← decListStrict v "sessions" decSess
  let apiKeys ← decListStrict v "apiKeys" decApiKey; let controlKeys ← decListStrict v "controlKeys" decControlKey
  let controlAuths ← decListStrict v "controlAuths" decControlAuth
  pure ⟨users, creds, ceremonies, sessions, apiKeys, controlKeys, controlAuths⟩

private def decDomain (v : Value) : Option Domain.DomainState := do
  let workspaces ← decListStrict v "workspaces" decWs; let devices ← decListStrict v "devices" decDev
  let tombstones ← decListStrict v "tombstones" decTomb
  pure ⟨workspaces, devices, tombstones, [], Replay.Registry.empty⟩

def encodeState (st : ServerTypes.FullState) : ByteArray :=
  let v : Value := .obj [
    ("v", .num 2), ("nodeName", .str st.nodeName), ("publicMode", .bool st.publicMode),
    ("lock", encLockState st.lock), ("auth", encAuth st.auth),
    ("domain", .obj [("workspaces", .arr (st.domain.workspaces.map encWs)),
                     ("devices", .arr (st.domain.devices.map encDev)),
                     ("tombstones", .arr (st.domain.tombstones.map encTomb))]),
    ("oauth", encOAuthState st.oauth), ("chains", .arr (st.chains.map encChain)) ]
  (Json.stringify v).toUTF8

private def decLegacyClient (v : Value) : Option OAuthMcp.OAuthClient :=
  match v with | .str id => some ⟨id, "", [], ⟨0⟩⟩ | _ => none

/-- Legacy v1: flat auth/domain/oauthClients/oauthFamilies only; new fields
default empty, lock missing, node identity from `base`, flows/codes empty. -/
private def decodeLegacy (base : ServerTypes.FullState) (root : Value) : Option ServerTypes.FullState := do
  let users ← decListStrict root "users" decUser; let creds ← decListStrict root "creds" decCredLegacy
  let sessions ← decListStrict root "sessions" decSessLegacy; let apiKeys ← decListStrict root "apiKeys" decApiKeyLegacy
  let workspaces ← decListStrict root "workspaces" decWsLegacy; let devices ← decListStrict root "devices" decDevLegacy
  let tombstones ← decListStrict root "tombstones" decTombLegacy
  let clients ← (getArr root "oauthClients").bind fun xs => xs.mapM decLegacyClient
  let families ← decListStrict root "oauthFamilies" decFamLegacy
  pure ⟨base.nodeName, base.publicMode, .missing, ⟨users, creds, [], sessions, apiKeys, [], []⟩,
    ⟨workspaces, devices, tombstones, [], Replay.Registry.empty⟩, ⟨clients, [], families, [], []⟩,
    Flows.FlowState.empty, []⟩

private def decodeV2 (root : Value) : Option ServerTypes.FullState := do
  let nodeName ← getStr root "nodeName"; let publicMode ← getBool root "publicMode"
  let lock ← match lookup root "lock" with | none => none | some lv => decPersistedLock lv
  let auth ← decAuth (← lookup root "auth"); let domain ← decDomain (← lookup root "domain")
  let oauth ← decOAuthState (← lookup root "oauth"); let chains ← decListStrict root "chains" decChain
  pure ⟨nodeName, publicMode, lock, auth, domain, oauth, Flows.FlowState.empty, chains⟩

/-- Base-aware strict decode (legacy node identity comes from `base`). -/
def decodeStateBase (base : ServerTypes.FullState) (bs : ByteArray) : Option ServerTypes.FullState := do
  let s ← String.fromUTF8? bs; let root ← Json.parse s
  match lookup root "v" with
  | none => decodeLegacy base root
  | some (.num 1) => decodeLegacy base root
  | some (.num 2) => decodeV2 root
  | some _ => none

/-- Strict decode with no base (legacy files get empty node identity). -/
def decodeState (bs : ByteArray) : Option ServerTypes.FullState :=
  decodeStateBase (ServerTypes.FullState.init "" false) bs

theorem decodeState_none_on_garbage : decodeState "not json".toUTF8 = none := by
  decide

/-! ### Durable load/save -/

def statePath (dataDir : String) : String := dataDir ++ "/rc-state.json"

/-- Missing file yields `base`; existing-but-corrupt fails loud (no silent reset). -/
def loadState (dataDir : String) (base : ServerTypes.FullState) : IO (Except String ServerTypes.FullState) := do
  let path := statePath dataDir
  match ← RealFFI.statSnap path with
  | none => pure (.ok base)
  | some _ =>
      try
        let bs ← IO.FS.readBinFile path
        pure (match decodeStateBase base bs with | some st => .ok st | none => .error ("corrupt_state: " ++ path))
      catch _ => pure (.error ("corrupt_state: " ++ path))

/-- Atomic save via `writeAtomicMode` with random temp suffix, mode 0600. -/
def saveState (dataDir : String) (st : ServerTypes.FullState) : IO Bool := do
  try
    IO.FS.createDirAll dataDir
    let raw ← FFI.freshBytes 8
    RealFFI.writeAtomicMode (statePath dataDir) (encodeState st) (0o600 : UInt32) (hexEncode raw)
  catch _ => pure false

end Rc.ServerStore
