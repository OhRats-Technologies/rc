import Rc.RealFFI
import Rc.Json

/-!
# Rc.Enrollment: Multi-server / multi-account uplink store (`~/.config/rc/enrollment.json`)

Backwards-compatible with legacy single-object `enrollment.json`. Supports
pairing one computer simultaneously onto multiple RC servers and/or multiple
accounts without overwriting earlier uplinks. Atomic `chmod 600` + `fsync` +
`rename`; removes `enrollment.json` when the last uplink is revoked (410).
-/
namespace Rc.Enrollment

structure Entry where
  url : String
  deviceId : String
  workspaceId : String
  name : String
  privKeyHex : String
deriving DecidableEq, Repr

def stripTrailingSlash (s : String) : String :=
  if s.endsWith "/" then (s.dropEnd 1).toString else s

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
  if u.isEmpty || id.isEmpty then none
  else
    pure ⟨stripTrailingSlash u, id, (Json.getStr j "workspaceId").getD "",
      (Json.getStr j "name").getD id, (Json.getStr j "key").getD ""⟩

def encEntry (e : Entry) : Json.Value :=
  .obj [
    ("url", .str (stripTrailingSlash e.url)),
    ("deviceId", .str e.deviceId),
    ("workspaceId", .str e.workspaceId),
    ("name", .str e.name),
    ("key", .str e.privKeyHex) ]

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

def saveAll (es : List Entry) : IO Unit := do
  let dir ← configDir
  let path := dir ++ "/enrollment.json"
  if es.isEmpty then
    try IO.FS.removeFile path catch _ => pure ()
  else
    ensureDir dir
    let tmp := path ++ ".tmp"
    let doc := Json.stringify (.obj [("enrollments", .arr (es.map encEntry))])
    IO.FS.writeFile tmp doc
    let _ ← IO.Process.output { cmd := "chmod", args := #["600", tmp] }
    let _ ← RealFFI.fsyncFile tmp
    let _ ← RealFFI.renameAtomic tmp path
    let _ ← RealFFI.fsyncDir dir

def sameKey (a b : Entry) : Bool :=
  stripTrailingSlash a.url == stripTrailingSlash b.url && a.deviceId == b.deviceId

def upsert (e : Entry) : IO (List Entry) := do
  let norm := { e with url := stripTrailingSlash e.url }
  let cur ← loadAll
  let rest := cur.filter fun x => !sameKey x norm
  let next := rest ++ [norm]
  saveAll next
  pure next

def remove (url deviceId : String) : IO (List Entry) := do
  let u := stripTrailingSlash url
  let cur ← loadAll
  let next := cur.filter fun x => !(stripTrailingSlash x.url == u && x.deviceId == deviceId)
  saveAll next
  pure next

end Rc.Enrollment
