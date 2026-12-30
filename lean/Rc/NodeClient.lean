import Rc.FFI
import Rc.RealFFI
import Rc.Core
import Rc.Json
import Rc.QrEncode
import Rc.HttpClient
import Rc.Enrollment

/-!
# Rc.NodeClient: CLI login/logout, real Node enrollment, device listing, and OS service management
-/
namespace Rc.NodeClient

def defaultUrl : String := "https://rc.ohrats.party"

def configDir : IO String := Enrollment.configDir

def ensureDir (d : String) : IO Unit := Enrollment.ensureDir d

def curlJsonHdr (method url body : String) (extra : List (String × String)) (cookie : Option String := none) : IO (Except String String) := do
  let hdrs := [("Content-Type", "application/json")] ++ extra ++
    match cookie with | some c => [("Cookie", s!"rc_session={c}")] | none => []
  HttpClient.requestText method url body hdrs

def curlJson (method url body : String) (cookie : Option String := none) : IO (Except String String) :=
  curlJsonHdr method url body [] cookie

def printQr (url : String) : IO Unit := do
  match QrEncode.renderHalfBlocks url with
  | some rows => IO.println (String.intercalate "\n" rows ++ "\n")
  | none => pure ()
  IO.println url

def loadSession : IO (Option (String × String)) := do
  let p := (← configDir) ++ "/session.json"
  try
    let raw ← IO.FS.readFile p
    match Json.parse raw with
    | some j =>
        match Json.getStr j "url", Json.getStr j "token" with
        | some u, some t => pure (some (u, t))
        | _, _ => pure none
    | none => pure none
  catch _ => pure none

def stripTrailingSlash (s : String) : String := Enrollment.stripTrailingSlash s

def runLogin (urlOpt : Option String) : IO UInt32 := do
  let envUrl := (← IO.getEnv "RC_URL").getD ""
  let base := stripTrailingSlash (match urlOpt with
    | some u => u | none => if envUrl.isEmpty then defaultUrl else envUrl)
  match ← curlJson "POST" (base ++ "/api/v1/auth/qr/start") "{}" with
  | .error e => do IO.eprintln s!"rc login: {e}"; pure 1
  | .ok raw =>
      match Json.parse raw >>= fun j => do
        let code ← Json.getStr j "code"
        let url ← Json.getStr j "url"
        let pollSecret ← (Json.getStr j "pollSecret").filter (fun s => !s.isEmpty)
        pure (code, url, pollSecret) with
      | none => do IO.eprintln "rc login: invalid server response"; pure 1
      | some (code, _, pollSecret) => do
          let url := base ++ "/#approve=" ++ code
          IO.println "Scan or open in your browser to sign in:\n"
          printQr url
          let rec poll (n : Nat) : IO UInt32 := do
            match n with
            | 0 => do IO.eprintln "rc login: timed out"; pure 1
            | k + 1 =>
                IO.sleep 2000
                match ← curlJsonHdr "GET" (base ++ "/api/v1/auth/qr/poll?code=" ++ code) "" [("X-RC-Poll-Secret", pollSecret)] with
                | .ok resp =>
                    match Json.parse resp >>= fun j => Json.getStr j "status" with
                    | some "approved" =>
                        let j := (Json.parse resp).getD (.obj [])
                        let tok := (Json.getStr j "token").getD ""
                        let uid := (Json.getStr j "userId").getD ""
                        let dir ← configDir
                        ensureDir dir
                        let doc := Json.stringify (.obj [("url", .str base), ("token", .str tok), ("userId", .str uid)])
                        IO.FS.writeFile (dir ++ "/session.json") doc
                        let _ ← IO.Process.output { cmd := "chmod", args := #["600", dir ++ "/session.json"] }
                        IO.println s!"Logged in ({uid})"
                        pure 0
                    | some "denied" => do IO.eprintln "rc login: poll secret rejected"; pure 1
                    | some "expired" => do IO.eprintln "rc login: code expired"; pure 1
                    | _ => poll k
                | .error e =>
                    if e == "HTTP 401" || e == "HTTP 403" then do IO.eprintln "rc login: poll secret rejected"; pure 1
                    else poll k
          poll 150


def runPairCode (urlOpt : Option String) : IO UInt32 := do
  let envUrl := (← IO.getEnv "RC_URL").getD ""
  let base := stripTrailingSlash (match urlOpt with
    | some u => u | none => if envUrl.isEmpty then defaultUrl else envUrl)
  match ← curlJson "POST" (base ++ "/api/v1/auth/qr/start") "{}" with
  | .error e => do IO.eprintln s!"rc pair: {e}"; pure 1
  | .ok raw =>
      match Json.parse raw >>= fun j => do
        let code ← Json.getStr j "code"
        let url ← Json.getStr j "url"
        pure (code, url) with
      | none => do IO.eprintln "rc pair: invalid server response"; pure 1
      | some (code, url) => do
          IO.println "Open in your browser and approve this sign-in:\n"
          printQr url
          IO.println s!"code: {code}"
          pure 0

def runLogout : IO UInt32 := do
  if let some (base, tok) ← loadSession then
    let _ ← curlJson "POST" (base ++ "/api/v1/auth/logout") "{}" (some tok)
  try IO.FS.removeFile ((← configDir) ++ "/session.json") catch _ => pure ()
  IO.println "Logged out"
  pure 0

def runDevices : IO UInt32 := do
  match ← loadSession with
  | none => do IO.eprintln "rc devices: not logged in (run `rc login`)"; pure 1
  | some (base, tok) =>
      match ← curlJson "GET" (base ++ "/api/v1/devices") "" (some tok) with
      | .error e => do IO.eprintln s!"rc devices: {e}"; pure 1
      | .ok raw =>
          match Json.parse raw >>= fun j => Json.lookup j "devices" with
          | some (.arr ds) =>
              if ds.isEmpty then IO.println "No devices enrolled."
              else
                IO.println "ID\tNAME\tPLATFORM\tSTATUS"
                for d in ds do
                  let id := (Json.getStr d "id").getD ""
                  let nm := (Json.getStr d "name").getD ""
                  let pl := (Json.getStr d "platform").getD ""
                  let on := if (Json.getBool d "online").getD false then "online" else "offline"
                  IO.println s!"{id}\t{nm}\t{pl}\t{on}"
              pure 0
          | _ => do IO.eprintln "rc devices: bad response"; pure 1

def detectPlatform : IO String := do
  let os := (← IO.Process.output { cmd := "uname", args := #["-s"] }).stdout.trimAscii.toString
  let arch := (← IO.Process.output { cmd := "uname", args := #["-m"] }).stdout.trimAscii.toString
  let osN := if os == "Darwin" then "macOS" else os
  let archN := if arch == "x86_64" then "amd64" else if arch == "aarch64" then "arm64" else arch
  pure s!"{osN} / {archN}"

def runEnroll (urlOpt nameOpt : Option String) (fallbackHost : String) : IO UInt32 := do
  let envUrl := (← IO.getEnv "RC_URL").getD ""
  let base := stripTrailingSlash (match urlOpt with
    | some u => u | none => if envUrl.isEmpty then defaultUrl else envUrl)
  let name := nameOpt.getD fallbackHost
  let plat ← detectPlatform
  let seed ← FFI.freshBytes 32
  let pub := FFI.ed25519Pub seed
  let reqBody := Json.stringify (.obj [("name", .str name), ("platform", .str plat), ("pubkey", .str (hexEncode pub))])
  match ← curlJson "POST" (base ++ "/api/v1/enroll/start") reqBody with
  | .error e => do IO.eprintln s!"rc enroll: {e}"; pure 1
  | .ok raw =>
      match Json.parse raw >>= fun j => do
        let code ← Json.getStr j "code"
        let url ← Json.getStr j "url"
        pure (code, url) with
      | none => do IO.eprintln "rc enroll: invalid server response"; pure 1
      | some (code, _) => do
          let url := base ++ "/#enroll=" ++ code
          IO.println s!"Approve enrollment for '{name}' in your browser:\n"
          printQr url
          let rec poll (n : Nat) : IO UInt32 := do
            match n with
            | 0 => do IO.eprintln "rc enroll: timed out"; pure 1
            | k + 1 =>
                IO.sleep 2000
                match ← curlJson "GET" (base ++ "/api/v1/enroll/poll?code=" ++ code) "" with
                | .ok resp =>
                    match Json.parse resp >>= fun j => Json.getStr j "status" with
                    | some "approved" =>
                        let j := (Json.parse resp).getD (.obj [])
                        let devId := (Json.getStr j "deviceId").getD ""
                        let wsId := (Json.getStr j "workspaceId").getD ""
                        let srvPk := (Json.getStr j "serverPubkey").getD ""
                        if devId.isEmpty then do IO.eprintln "rc enroll: missing deviceId"; pure 1
                        else
                          let cand : Enrollment.Entry := ⟨base, devId, wsId, name, hexEncode seed, ""⟩
                          let cur ← Enrollment.loadAll
                          let existingPk := (cur.find? (fun x => Enrollment.sameKey x cand)).map (·.serverPubkeyHex) |>.getD ""
                          if !existingPk.isEmpty && !srvPk.isEmpty && srvPk != existingPk then
                            do IO.eprintln "rc enroll: server public key changed; refusing to overwrite pin"; pure 1
                          else
                            let entry := Enrollment.pinServerKey ⟨base, devId, wsId, name, hexEncode seed, existingPk⟩ srvPk
                            let all ← Enrollment.upsert entry
                            IO.println s!"Enrolled {name} ({devId}) on {base} ({all.length} uplink(s))."
                            if srvPk.isEmpty && existingPk.isEmpty then
                              IO.println "warning: server did not provide a signing key; remote exec stays disabled until you re-enroll"
                            if all.length > 1 then
                              IO.println "Restart `rc service stop && rc service start` (or `rc run`) to connect the new uplink."
                            else
                              IO.println "Run `rc service install` (or `rc run`) to connect."
                            pure 0
                    | some "expired" => do IO.eprintln "rc enroll: expired"; pure 1
                    | _ => poll k
                | .error _ => poll k
          poll 300

def runService (action : String) : IO UInt32 := do
  let os := (← IO.Process.output { cmd := "uname", args := #["-s"] }).stdout.trimAscii.toString
  let home := (← IO.getEnv "HOME").getD "."
  let exe := (← IO.appPath).toString
  if os == "Darwin" then
    let plistDir := home ++ "/Library/LaunchAgents"
    let plist := plistDir ++ "/party.ohrats.rc.plist"
    match action with
    | "install" =>
        ensureDir plistDir
        let logDir := home ++ "/Library/Logs"
        ensureDir logDir
        let logPath := logDir ++ "/rc.log"
        let pathEnv := (← IO.getEnv "PATH").getD "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        let xml := "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n" ++
          "<plist version=\"1.0\"><dict><key>Label</key><string>party.ohrats.rc</string>" ++
          s!"<key>ProgramArguments</key><array><string>{exe}</string><string>run</string></array>" ++
          s!"<key>EnvironmentVariables</key><dict><key>PATH</key><string>{pathEnv}</string></dict>" ++
          s!"<key>StandardOutPath</key><string>{logPath}</string>" ++
          s!"<key>StandardErrorPath</key><string>{logPath}</string>" ++
          "<key>RunAtLoad</key><true/><key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict></dict></plist>\n"
        let _ ← IO.Process.output { cmd := "launchctl", args := #["unload", plist] }
        IO.FS.writeFile plist xml
        let r ← IO.Process.output { cmd := "launchctl", args := #["load", "-w", plist] }
        if r.exitCode != 0 then do IO.eprintln s!"rc service: launchctl failed: {r.stderr}"; pure 1
        else do IO.println s!"Installed and started launchd agent: {plist}"; pure 0
    | "start" => let _ ← IO.Process.output { cmd := "launchctl", args := #["load", "-w", plist] }; IO.println "Started"; pure 0
    | "stop" => let _ ← IO.Process.output { cmd := "launchctl", args := #["unload", plist] }; IO.println "Stopped"; pure 0
    | "restart" =>
        let _ ← IO.Process.output { cmd := "launchctl", args := #["unload", plist] }
        let r ← IO.Process.output { cmd := "launchctl", args := #["load", "-w", plist] }
        if r.exitCode != 0 then do IO.eprintln s!"rc service: launchctl failed: {r.stderr} (run `rc service install` first)"; pure 1
        else do IO.println "Restarted"; pure 0
    | "uninstall" =>
        let _ ← IO.Process.output { cmd := "launchctl", args := #["unload", plist] }
        try IO.FS.removeFile plist catch _ => pure ()
        IO.println "Uninstalled"
        pure 0
    | _ =>
        let out ← IO.Process.output { cmd := "launchctl", args := #["list", "party.ohrats.rc"] }
        IO.println (if out.exitCode == 0 then "running" else "stopped")
        pure 0
  else
    let unitDir := home ++ "/.config/systemd/user"
    let unit := unitDir ++ "/rc.service"
    match action with
    | "install" =>
        ensureDir unitDir
        let txt := s!"[Unit]\nDescription=RC Node\n[Service]\nExecStart=\"{exe}\" run\nRestart=on-failure\nRestartSec=3\n[Install]\nWantedBy=default.target\n"
        IO.FS.writeFile unit txt
        let _ ← IO.Process.output { cmd := "systemctl", args := #["--user", "daemon-reload"] }
        let _ ← IO.Process.output { cmd := "systemctl", args := #["--user", "enable", "--now", "rc.service"] }
        IO.println s!"Installed and started systemd user unit: {unit}"
        pure 0
    | "start" => let _ ← IO.Process.output { cmd := "systemctl", args := #["--user", "start", "rc.service"] }; IO.println "Started"; pure 0
    | "stop" => let _ ← IO.Process.output { cmd := "systemctl", args := #["--user", "stop", "rc.service"] }; IO.println "Stopped"; pure 0
    | "restart" =>
        let r ← IO.Process.output { cmd := "systemctl", args := #["--user", "restart", "rc.service"] }
        if r.exitCode != 0 then do IO.eprintln s!"rc service: systemctl failed: {r.stderr} (run `rc service install` first)"; pure 1
        else do IO.println "Restarted"; pure 0
    | "uninstall" =>
        let _ ← IO.Process.output { cmd := "systemctl", args := #["--user", "disable", "--now", "rc.service"] }
        try IO.FS.removeFile unit catch _ => pure ()
        IO.println "Uninstalled"
        pure 0
    | _ =>
        let out ← IO.Process.output { cmd := "systemctl", args := #["--user", "is-active", "rc.service"] }
        IO.println out.stdout.trimAscii.toString
        pure 0

def runRemoteExec (device : String) (argv : List String) : IO (Option UInt32) := do
  if device == "local" then return none
  match ← loadSession with
  | none => do IO.eprintln "rc run: not logged in (run `rc login`)"; return some 1
  | some (base, tok) =>
      let body := Json.stringify (.obj [("argv", .arr (argv.map Json.Value.str))])
      match ← curlJson "POST" (base ++ "/api/v1/processes/" ++ device) body (some tok) with
      | .error e => do IO.eprintln s!"rc run: {e}"; pure (some 1)
      | .ok raw =>
          match Json.parse raw with
          | some j =>
              let out := (Json.getStr j "stdout").getD ""
              if !out.isEmpty then IO.print out
              let code := (Json.getInt j "exitCode").getD (-1)
              pure (some (if code < 0 then 1 else code.toNat.toUInt32))
          | none => do IO.println raw; pure (some 0)

end Rc.NodeClient
