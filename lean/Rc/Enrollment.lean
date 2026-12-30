import Rc.FFI
import Rc.RealFFI
import Rc.Json
import Rc.Core

/-!
# Rc.Enrollment: Multi-server / multi-account uplink store (`~/.config/rc/enrollment.json`)

- `https://` always; `http://` only for loopback (`127.0.0.1`, `localhost`, `[::1]`).
- `serverPubkeyHex` pins the server's Ed25519 tombstone-signing key on first
  authenticated connect (TOFU) and never overwrites an existing pin.
- Atomic `O_EXCL` 0600 temp write + fsync + rename + dir fsync (no symlink pre-plant,
  private permissions from creation).
-/
namespace Rc.Enrollment

structure Entry where
  url : String
  deviceId : String
  workspaceId : String
  name : String
  privKeyHex : String
  serverPubkeyHex : String := ""
deriving DecidableEq, Repr

def stripTrailingSlash (s : String) : String :=
  if s.endsWith "/" then (s.dropEnd 1).toString else s

private def loopbackAuth (auth : String) : Bool :=
  let hs := hostOf auth
  hs = "127.0.0.1" || hs = "localhost" || hs = "[::1]"
where
  hostOf (a : String) : String :=
    if a.startsWith "[" then
      let l := a.toList.takeWhile (fun c => c ≠ ']')
      String.ofList (l ++ [']'])
    else String.ofList (a.toList.takeWhile (fun c => c ≠ ':'))

private def cleanAuthority (u : String) : Bool :=
  !(u.toList.any (fun c => c.toNat ≤ 32 || c == '@'))

/-- Allow `https://<authority>` (no userinfo, non-empty host) or `http://<loopback-authority>`. -/
def validNodeUrl (u : String) : Bool :=
  cleanAuthority u &&
    if u.startsWith "https://" then
      let rest := (u.drop 8).toString
      let auth := String.ofList (rest.toList.takeWhile (fun c => c ≠ '/' && c ≠ '?'))
      !auth.isEmpty
    else if u.startsWith "http://" then
      let rest := (u.drop 7).toString
      let auth := String.ofList (rest.toList.takeWhile (fun c => c ≠ '/' && c ≠ '?'))
      loopbackAuth auth
    else false

/-- Pin server public key once (TOFU); an already-pinned key is never overwritten. -/
def pinServerKey (e : Entry) (pkHex : String) : Entry :=
  if e.serverPubkeyHex.isEmpty then { e with serverPubkeyHex := pkHex } else e

def configDir : IO String := do
  match ← IO.getEnv "RC_CONFIG_DIR" with
  | some d => if !d.isEmpty then return d
  | none => pure ()
  let home := (← IO.getEnv "HOME").getD "."
  pure (home ++ "/.config/rc")

def ensureDir (d : String) : IO Unit := do
  try IO.FS.createDirAll d catch _ => pure ()

def enrollmentPath : IO String := do
  pure ((← configDir) ++ "/enrollment.json")

def parseEntry (j : Json.Value) : Option Entry := do
  let u ← Json.getStr j "url"
  let id ← Json.getStr j "deviceId"
  if !validNodeUrl u || id.isEmpty then none
  else
    pure ⟨stripTrailingSlash u, id, (Json.getStr j "workspaceId").getD "",
      (Json.getStr j "name").getD id, (Json.getStr j "key").getD "",
      (Json.getStr j "serverPubkey").getD ""⟩

def encEntry (e : Entry) : Json.Value :=
  .obj [
    ("url", .str (stripTrailingSlash e.url)),
    ("deviceId", .str e.deviceId),
    ("workspaceId", .str e.workspaceId),
    ("name", .str e.name),
    ("key", .str e.privKeyHex),
    ("serverPubkey", .str e.serverPubkeyHex) ]

def parseDoc (raw : String) : List Entry :=
  match Json.parse raw with
  | none => []
  | some j =>
      match Json.lookup j "enrollments" with
      | some (.arr xs) => xs.filterMap parseEntry
      | _ => match parseEntry j with
             | some e => [e]
             | none => []

def loadAll : IO (List Entry) := do
  try
    let raw ← IO.FS.readFile (← enrollmentPath)
    pure (parseDoc raw)
  catch _ => pure []

def saveAll (es : List Entry) : IO Bool := do
  let dir ← configDir
  ensureDir dir
  let path := dir ++ "/enrollment.json"
  if es.isEmpty then
    try IO.FS.removeFile path catch _ => pure ()
    pure true
  else
    let suffix := hexEncode (← FFI.freshBytes 8)
    let doc := Json.stringify (.obj [("enrollments", .arr (es.map encEntry))])
    RealFFI.writeAtomicMode path doc.toUTF8 0o600 suffix

def sameKey (a b : Entry) : Bool :=
  stripTrailingSlash a.url == stripTrailingSlash b.url && a.deviceId == b.deviceId

def upsert (e : Entry) : IO (List Entry) := do
  if !validNodeUrl e.url then return ← loadAll
  let norm := { e with url := stripTrailingSlash e.url }
  let cur ← loadAll
  let rest := cur.filter fun x => !sameKey x norm
  let next := rest ++ [norm]
  let _ ← saveAll next
  pure next

def remove (url deviceId : String) : IO (List Entry) := do
  let u := stripTrailingSlash url
  let cur ← loadAll
  let next := cur.filter fun x => !(stripTrailingSlash x.url == u && x.deviceId == deviceId)
  let _ ← saveAll next
  pure next

/-- Pin `serverPubkeyHex` for a specific uplink in durable storage (never overwrites). -/
def pinUplinkServerKey (url deviceId pkHex : String) : IO (List Entry) := do
  if pkHex.isEmpty then return ← loadAll
  let cur ← loadAll
  let next := cur.map fun e =>
    if e.url = stripTrailingSlash url && e.deviceId = deviceId then pinServerKey e pkHex else e
  if next ≠ cur then let _ ← saveAll next
  pure next


/-! ### Theorems -/

theorem pinServerKey_never_overwrites (e : Entry) (pk : String)
    (h : e.serverPubkeyHex.isEmpty = false) : pinServerKey e pk = e := by
  simp [pinServerKey, h]

theorem pinServerKey_pins_when_empty (e : Entry) (pk : String)
    (h : e.serverPubkeyHex.isEmpty = true) :
    (pinServerKey e pk).serverPubkeyHex = pk := by
  simp [pinServerKey, h]

#guard validNodeUrl "https://rc.ohrats.party"
#guard validNodeUrl "http://127.0.0.1:8080"
#guard validNodeUrl "http://localhost:8080"
#guard !validNodeUrl "http://192.168.1.50:8080"
#guard !validNodeUrl "http://127.0.0.1.evil.com"

end Rc.Enrollment
