import Rc.FFI
import Rc.Core
import Rc.Json
import Rc.Enrollment
import Rc.NodeClient
import Rc.Tui

/-!
# Rc.TuiClient: Server API client for the RC TUI Dashboard

Resolves server URL cleanly (`RC_URL` → `session.json` → `enrollment.json` →
`https://rc.ohrats.party`, never defaulting to loopback), fetches real account
computers, runs remote commands, and drives non-blocking Enroll & Login QR flows.
-/
namespace Rc.TuiClient

structure SessionInfo where
  url : String
  token : String
  userId : String

def loadSessionInfo : IO (Option SessionInfo) := do
  let p := (← Enrollment.configDir) ++ "/session.json"
  try
    let raw ← IO.FS.readFile p
    match Json.parse raw with
    | some j =>
        match Json.getStr j "url", Json.getStr j "token" with
        | some u, some t =>
            if u.isEmpty || t.isEmpty then pure none
            else pure (some ⟨Enrollment.stripTrailingSlash u, t, (Json.getStr j "userId").getD "user"⟩)
        | _, _ => pure none
    | none => pure none
  catch _ => pure none

def saveSession (s : SessionInfo) : IO Unit := do
  let dir ← Enrollment.configDir
  Enrollment.ensureDir dir
  let p := dir ++ "/session.json"
  let doc := Json.stringify (.obj [("url", .str (Enrollment.stripTrailingSlash s.url)), ("token", .str s.token), ("userId", .str s.userId)])
  IO.FS.writeFile p doc
  let _ ← IO.Process.output { cmd := "chmod", args := #["600", p] }

def resolveServerUrl (envUrl : String) : IO String := do
  if !envUrl.isEmpty then return Enrollment.stripTrailingSlash envUrl
  if let some s ← loadSessionInfo then return s.url
  let enrs ← Enrollment.loadAll
  if let some e := enrs.head? then return Enrollment.stripTrailingSlash e.url
  pure NodeClient.defaultUrl

def buildComputers (nodeName plat : String) (enrs : List Enrollment.Entry)
    (remote : List Tui.ComputerView) : List Tui.ComputerView :=
  let uplinkSummary :=
    if enrs.isEmpty then "local only · press e to enroll"
    else "uplinks: " ++ String.intercalate ", " (enrs.map fun e => Tui.displayHost e.url)
  let localRow : Tui.ComputerView :=
    match enrs.head? with
    | some e => ⟨e.deviceId, nodeName, plat, true, true, uplinkSummary⟩
    | none => ⟨"local", nodeName, plat, true, true, uplinkSummary⟩
  let localIds := enrs.map (·.deviceId)
  let others := remote.filter fun r => !localIds.contains r.id
  localRow :: others

def fetchRemoteComputers (s : SessionInfo) : IO (Except String (List Tui.ComputerView)) := do
  match ← NodeClient.curlJson "GET" (s.url ++ "/api/v1/devices") "" (some s.token) with
  | .error e => pure (.error e)
  | .ok raw =>
      match Json.parse raw >>= fun j => Json.lookup j "devices" with
      | some (.arr ds) =>
          let host := Tui.displayHost s.url
          let cs := ds.filterMap fun d => do
            let id ← Json.getStr d "id"
            let nm := (Json.getStr d "name").getD id
            let pl := (Json.getStr d "platform").getD "linux"
            let on := (Json.getBool d "online").getD false
            pure ⟨id, nm, pl, on, false, s!"via {host}"⟩
          pure (.ok cs)
      | _ => pure (.error "invalid /api/v1/devices response")

def startEnroll (base name plat : String) : IO (Except String (String × String × String)) := do
  let seed ← FFI.freshBytes 32
  let pub := FFI.ed25519Pub seed
  let body := Json.stringify (.obj [("name", .str name), ("platform", .str plat), ("pubkey", .str (hexEncode pub))])
  match ← NodeClient.curlJson "POST" (base ++ "/api/v1/enroll/start") body with
  | .error e => pure (.error e)
  | .ok raw =>
      match Json.parse raw >>= fun j => Json.getStr j "code" with
      | none => pure (.error "invalid enroll/start response")
      | some code => pure (.ok (code, base ++ "/#enroll=" ++ code, hexEncode seed))

def pollEnroll (base code name seedHex : String) : IO (Except String (Option Enrollment.Entry)) := do
  match ← NodeClient.curlJson "GET" (base ++ "/api/v1/enroll/poll?code=" ++ code) "" with
  | .error e => pure (.error e)
  | .ok raw =>
      match Json.parse raw with
      | none => pure (.ok none)
      | some j =>
          match Json.getStr j "status" with
          | some "approved" =>
              let devId := (Json.getStr j "deviceId").getD ""
              let wsId := (Json.getStr j "workspaceId").getD ""
              if devId.isEmpty then pure (.error "missing deviceId")
              else
                let srvPk := (Json.getStr j "serverPubkey").getD ""
                let entry : Enrollment.Entry := ⟨base, devId, wsId, name, seedHex, srvPk⟩
                let _ ← Enrollment.upsert entry
                pure (.ok (some entry))
          | some "expired" => pure (.error "enrollment code expired")
          | _ => pure (.ok none)

def startLogin (base : String) : IO (Except String (String × String)) := do
  match ← NodeClient.curlJson "POST" (base ++ "/api/v1/auth/qr/start") "{}" with
  | .error e => pure (.error e)
  | .ok raw =>
      match Json.parse raw >>= fun j => Json.getStr j "code" with
      | none => pure (.error "invalid qr/start response")
      | some code => pure (.ok (code, base ++ "/#approve=" ++ code))

def pollLogin (base code : String) : IO (Except String (Option SessionInfo)) := do
  match ← NodeClient.curlJson "GET" (base ++ "/api/v1/auth/qr/poll?code=" ++ code) "" with
  | .error e => pure (.error e)
  | .ok raw =>
      match Json.parse raw with
      | none => pure (.ok none)
      | some j =>
          match Json.getStr j "status" with
          | some "approved" =>
              let tok := (Json.getStr j "token").getD ""
              let uid := (Json.getStr j "userId").getD "user"
              if tok.isEmpty then pure (.error "missing session token")
              else
                let s : SessionInfo := ⟨base, tok, uid⟩
                saveSession s
                pure (.ok (some s))
          | some "expired" => pure (.error "login code expired")
          | _ => pure (.ok none)

def execRemote (s : SessionInfo) (deviceId : String) (argv : List String) :
    IO (Except String (Int × String)) := do
  let body := Json.stringify (.obj [("argv", .arr (argv.map Json.Value.str))])
  match ← NodeClient.curlJson "POST" (s.url ++ "/api/v1/processes/" ++ deviceId) body (some s.token) with
  | .error e => pure (.error e)
  | .ok raw =>
      match Json.parse raw with
      | some j =>
          let code : Int := (Json.getInt j "exitCode").getD (-1)
          let out := (Json.getStr j "stdout").getD ""
          pure (.ok (code, out))
      | none => pure (.ok (0, raw))

end Rc.TuiClient
