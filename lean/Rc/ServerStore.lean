import Rc.RealFFI
import Rc.Core
import Rc.Json
import Rc.Auth
import Rc.Domain
import Rc.OAuthMcp
import Rc.ServerRoutes
import Rc.Exec

/-!
# Rc.ServerStore: Durable atomic server state persistence under `dataDir`

Persists only non-plaintext control-plane metadata:
- `Auth`: users, passkey public keys, SHA-256 hashed sessions, Ed25519 API public keys
- `Domain`: workspaces, devices, revocation tombstones
- `OAuth`: registered clients, hashed token families

Never persists live `processes`, `journal` bytes, commands, stdin/stdout,
private keys, or plaintext session/OAuth tokens.
Writes atomically via `tmp → fsync → rename → fsync → dir-fsync`.
-/
namespace Rc.ServerStore

open Rc.Json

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

def encUser (u : Auth.User) : Value :=
  .obj [("id", .str u.id), ("name", .str u.displayName)]

def decUser (v : Value) : Option Auth.User := do
  let id ← getStr v "id"
  let name ← getStr v "name"
  pure ⟨id, name⟩

def encCred (c : Auth.PasskeyCred) : Value :=
  .obj [("id", .str c.credId), ("uid", .str c.userId),
        ("pk", .str (hexEncode c.pubkey)), ("sc", .num c.signCount)]

def decCred (v : Value) : Option Auth.PasskeyCred := do
  let id ← getStr v "id"
  let uid ← getStr v "uid"
  let pk ← getStr v "pk" >>= ServerRoutes.hexDecode
  let sc := (getNat v "sc").getD 0
  pure ⟨id, uid, pk, sc⟩

def encSess (s : Auth.Session) : Value :=
  .obj [("th", .str (hexEncode s.tokenHash)), ("uid", .str s.userId), ("exp", .num s.expiresAt.ms)]

def decSess (v : Value) : Option Auth.Session := do
  let th ← getStr v "th" >>= ServerRoutes.hexDecode
  let uid ← getStr v "uid"
  let exp ← getNat v "exp"
  pure ⟨th, uid, ⟨exp⟩, none⟩

def encApiKey (k : Auth.ApiKey) : Value :=
  .obj [("id", .str k.id), ("uid", .str k.userId), ("pk", .str (hexEncode k.pubkey)),
        ("cap", .num (capToNat k.cap)), ("rev", .bool k.revoked)]

def decApiKey (v : Value) : Option Auth.ApiKey := do
  let id ← getStr v "id"
  let uid ← getStr v "uid"
  let pk ← getStr v "pk" >>= ServerRoutes.hexDecode
  let cap := capOfNat ((getNat v "cap").getD 0)
  let rev := (getBool v "rev").getD false
  pure ⟨id, uid, pk, cap, none, rev⟩

def encWs (w : Domain.Workspace) : Value :=
  let ms := w.members.map fun m => Value.obj [("u", .str m.1), ("c", .num (capToNat m.2))]
  .obj [("id", .str w.id), ("name", .str w.name), ("pers", .bool w.personal), ("ms", .arr ms)]

def decWs (v : Value) : Option Domain.Workspace := do
  let id ← getStr v "id"
  let name ← getStr v "name"
  let pers := (getBool v "pers").getD false
  let ms := match lookup v "ms" with
    | some (.arr xs) => xs.filterMap fun x =>
        (getStr x "u").bind fun u => some (u, capOfNat ((getNat x "c").getD 0))
    | _ => []
  pure ⟨id, name, pers, ms⟩

def encDev (d : Domain.Device) : Value :=
  .obj [("id", .str d.id), ("ws", .str d.workspaceId), ("name", .str d.name),
        ("plat", .str d.platform), ("pk", .str (hexEncode d.pubkeyEd25519)),
        ("gen", .num d.lockGen)]

def decDev (v : Value) : Option Domain.Device := do
  let id ← getStr v "id"
  let ws ← getStr v "ws"
  let name ← getStr v "name"
  let plat := (getStr v "plat").getD "linux"
  let pk := (getStr v "pk" >>= ServerRoutes.hexDecode).getD ByteArray.empty
  let gen := (getNat v "gen").getD 0
  pure ⟨id, ws, name, plat, pk, gen⟩

def encTomb (t : Domain.Tombstone) : Value :=
  .obj [("id", .str t.deviceId), ("pk", .str (hexEncode t.pubkeyEd25519))]

def decTomb (v : Value) : Option Domain.Tombstone := do
  let id ← getStr v "id"
  let pk := (getStr v "pk" >>= ServerRoutes.hexDecode).getD ByteArray.empty
  pure ⟨id, pk⟩

def encFam (f : OAuthMcp.TokenFamily) : Value :=
  .obj [("id", .str f.id), ("cid", .str f.clientId), ("uid", .str f.userId),
        ("cap", .num (capToNat f.cap)), ("ah", .str (hexEncode f.accessHash)),
        ("ae", .num f.accessExp.ms), ("rh", .str (hexEncode f.refreshHash)),
        ("re", .num f.refreshExp.ms), ("rev", .bool f.revoked),
        ("used", .arr (f.usedRefreshHashes.map fun h => Value.str (hexEncode h)))]

def decFam (v : Value) : Option OAuthMcp.TokenFamily := do
  let id ← getStr v "id"; let cid ← getStr v "cid"; let uid ← getStr v "uid"
  let ah ← getStr v "ah" >>= ServerRoutes.hexDecode
  let ae ← getNat v "ae"
  let rh ← getStr v "rh" >>= ServerRoutes.hexDecode
  let re ← getNat v "re"
  let used := (getStrs v "used").filterMap ServerRoutes.hexDecode
  pure ⟨id, uid, cid, capOfNat ((getNat v "cap").getD 0), ah, ⟨ae⟩, rh, ⟨re⟩, used, (getBool v "rev").getD false⟩

def encodeState (st : ServerRoutes.FullState) : ByteArray :=
  let v : Value := .obj [
    ("v", .num 1),
    ("users", .arr (st.auth.users.map encUser)),
    ("creds", .arr (st.auth.creds.map encCred)),
    ("sessions", .arr (st.auth.sessions.map encSess)),
    ("apiKeys", .arr (st.auth.apiKeys.map encApiKey)),
    ("workspaces", .arr (st.domain.workspaces.map encWs)),
    ("devices", .arr (st.domain.devices.map encDev)),
    ("tombstones", .arr (st.domain.tombstones.map encTomb)),
    ("oauthClients", .arr (st.oauth.clients.map Value.str)),
    ("oauthFamilies", .arr (st.oauth.families.map encFam)) ]
  (Json.stringify v).toUTF8

def decList {α : Type} (root : Value) (k : String) (f : Value → Option α) : List α :=
  match lookup root k with
  | some (.arr xs) => xs.filterMap f
  | _ => []

def decodeState (base : ServerRoutes.FullState) (bs : ByteArray) :
    Option ServerRoutes.FullState := do
  let s ← String.fromUTF8? bs
  let root ← Json.parse s
  let users := decList root "users" decUser
  let creds := decList root "creds" decCred
  let sessions := decList root "sessions" decSess
  let apiKeys := decList root "apiKeys" decApiKey
  let workspaces := decList root "workspaces" decWs
  let devices := decList root "devices" decDev
  let tombstones := decList root "tombstones" decTomb
  let clients := getStrs root "oauthClients"
  let families := decList root "oauthFamilies" decFam
  pure { base with
    auth := ⟨users, creds, [], sessions, apiKeys⟩
    domain := ⟨workspaces, devices, tombstones, [], Replay.Registry.empty⟩
    oauth := ⟨clients, [], families⟩ }

def statePath (dataDir : String) : String := dataDir ++ "/rc-state.json"

def loadState (dataDir : String) (base : ServerRoutes.FullState) : IO ServerRoutes.FullState := do
  try
    let bs ← IO.FS.readBinFile (statePath dataDir)
    pure ((decodeState base bs).getD base)
  catch _ => pure base

def saveState (dataDir : String) (st : ServerRoutes.FullState) : IO Bool := do
  try
    IO.FS.createDirAll dataDir
    let dst := statePath dataDir
    let tmp := dst ++ ".tmp"
    IO.FS.writeBinFile tmp (encodeState st)
    let ok1 ← RealFFI.fsyncFile tmp
    let ok2 ← RealFFI.renameAtomic tmp dst
    let ok3 ← RealFFI.fsyncFile dst
    let ok4 ← RealFFI.fsyncDir dataDir
    pure (ok1 && ok2 && ok3 && ok4)
  catch _ => pure false

end Rc.ServerStore
