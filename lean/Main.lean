import Rc.Cli
import Rc.Exec
import Rc.Server
import Rc.RealFFI
import Rc.FFI
import Rc.Lease
import Rc.Qr
import Rc.Tui
import Rc.TuiApp
import Rc.Upgrade
import Rc.Enrollment
import Rc.NodeClient
import Rc.NodeAgent
import Rc.Version

/-!
# Main: Single `rc` native binary (CLI + TUI + QR pair + daemon + `rc serve`)

Operational limits live strictly here at the deployment edge (overridable via
environment variables) and are passed explicitly into the parametric formal core.
-/
namespace RcMain

def versionText : String := Rc.Version.serverVersion ++ " (lean/native-runtime)"

def helpText : String :=
  "rc - remote device control plane\n\n" ++
  "  rc                              open terminal UI\n" ++
  "  rc login [--url URL]            sign in via browser / QR\n" ++
  "  rc logout                       clear CLI session\n" ++
  "  rc devices                      list enrolled computers\n" ++
  "  rc enroll [--url URL] [--name N] enroll this computer\n" ++
  "  rc service install|start|stop|restart|status|uninstall\n" ++
  "  rc restart                      alias for rc service restart\n" ++
  "  rc serve [PORT] [--public]      run server + Web UI + MCP (default :8080)\n" ++
  "  rc run [--state-dir DIR]        run node daemon in foreground\n" ++
  "  rc run DEVICE -- ARGV...        run exact command on device\n" ++
  "  rc pair [--url URL]             print pairing QR + URL\n" ++
  "  rc upgrade [--check]            check or install latest release\n" ++
  "  rc update [--check]             alias for rc upgrade\n" ++
  "  rc doctor [--state-dir DIR]     check local state directory\n" ++
  "  rc version | -v | --help        version or usage\n"

def envNat (name : String) (fallback : Nat) : IO Nat := do
  match ← IO.getEnv name with
  | some s => pure ((Rc.Cli.parseNatOpt s).getD fallback)
  | none => pure fallback

def envStr (name : String) (fallback : String) : IO String := do
  match ← IO.getEnv name with
  | some s => pure (if s.isEmpty then fallback else s)
  | none => pure fallback

def resolveStateDir : Option String → IO String
  | some s => pure s
  | none => do
      let env ← envStr "RC_STATE_DIR" ""
      if !env.isEmpty then pure env else pure ((← Rc.NodeClient.configDir) ++ "/state")

def ensureDir (dir : String) : IO Unit := do
  try IO.FS.createDirAll dir catch _ => pure ()

def runDoctor (stateDir : String) : IO UInt32 := do
  ensureDir stateDir
  match ← Rc.RealFFI.statSnap stateDir with
  | some st =>
      if st.isDir then do
        IO.println s!"doctor: ok (stateDir={stateDir})"
        pure 0
      else do
        IO.eprintln s!"doctor: not a directory: {stateDir}"
        pure 1
  | none => do
      IO.eprintln s!"doctor: cannot stat {stateDir}"
      pure 1

def runPair (urlOpt : Option String) : IO UInt32 :=
  Rc.NodeClient.runPairCode urlOpt

def resolveHostName : IO String := do
  match ← IO.getEnv "RC_NODE_NAME" with
  | some s => if !s.isEmpty then return s
  | none => pure ()
  try
    let out ← IO.Process.output { cmd := "hostname", args := #["-s"] }
    let h := out.stdout.trimAscii.toString
    if !h.isEmpty then return h
  catch _ => pure ()
  envStr "HOSTNAME" "local"

def runTui (stateDir : String) : IO UInt32 := do
  ensureDir stateDir
  let nodeName ← resolveHostName
  let envUrl ← envStr "RC_URL" ""
  let reattachMs ← envNat "RC_REATTACH_GRACE_MS" 60000
  let termMs ← envNat "RC_TERM_GRACE_MS" 350
  let maxRunMs ← envNat "RC_MAX_RUNTIME_MS" 1800000
  let journalLim ← envNat "RC_JOURNAL_LIMIT" 262144
  let readChunk ← envNat "RC_READ_CHUNK" 65536
  let pol : Rc.Lease.LeasePolicy := ⟨⟨reattachMs⟩, ⟨termMs⟩, some ⟨maxRunMs⟩⟩
  let lim := max 1 journalLim
  Rc.TuiApp.run ⟨stateDir, nodeName, envUrl, pol, lim, Nat.le_max_left 1 journalLim, readChunk⟩

def dispatch : Rc.Cli.Command → IO UInt32
  | .version => do IO.println versionText; pure 0
  | .help => do IO.print helpText; pure 0
  | .serve portOpt publicMode => do
      let port ← match portOpt with
        | some p => pure p
        | none => do
            let p1 ← envNat "RC_PORT" 0
            if p1 > 0 then pure p1 else envNat "PORT" 8080
      let maxReq ← envNat "RC_MAX_REQ_BYTES" 65536
      let cols ← envNat "RC_TUI_COLS" 100
      let rows ← envNat "RC_TUI_ROWS" 28
      let nodeName ← resolveHostName
      let setupTok ← IO.getEnv "RC_SETUP_TOKEN"
      let pubSignup := (← IO.getEnv "RC_PUBLIC_SIGNUP") == some "1"
      let cerTtl ← envNat "RC_CEREMONY_TTL_MS" 300000
      let sessTtl ← envNat "RC_SESSION_TTL_MS" 2592000000
      let stepTtl ← envNat "RC_STEPUP_TTL_MS" 600000
      let apiSkew ← envNat "RC_API_SKEW_MS" 60000
      let accessTtl ← envNat "RC_OAUTH_ACCESS_TTL_MS" 3600000
      let refreshTtl ← envNat "RC_OAUTH_REFRESH_TTL_MS" 2592000000
      let coolUrl ← envStr "COOLIFY_URL" ""
      let resUrl ← envStr "RC_PUBLIC_URL" (if !coolUrl.isEmpty then coolUrl else s!"http://127.0.0.1:{port}")
      let dataDir ← envStr "RC_DATA_DIR" ".rc-data"
      let journalLim ← envNat "RC_JOURNAL_LIMIT" 262144
      let lim := max 1 journalLim
      let allowOpenSetup := (← IO.getEnv "RC_ALLOW_OPEN_SETUP") == some "1"
      let turnstileSecret ← IO.getEnv "RC_TURNSTILE_SECRET_KEY"
      let turnstileSiteKey ← IO.getEnv "RC_TURNSTILE_SITE_KEY"
      let controlKeyTtl ← envNat "RC_CONTROL_KEY_TTL_MS" 2592000000
      let requestTtl ← envNat "RC_OAUTH_REQUEST_TTL_MS" 300000
      let clockSkew ← envNat "RC_CLOCK_SKEW_MS" apiSkew
      let issuer := if resUrl.endsWith "/" then (resUrl.dropEnd 1).toString else resUrl
      if pubSignup && turnstileSecret.isNone then
        IO.eprintln "warning: RC_PUBLIC_SIGNUP=1 without RC_TURNSTILE_SECRET_KEY; signup registration will be rejected"
      let authPol : Rc.Auth.AuthPolicy :=
        { ceremonyTtl := ⟨cerTtl⟩, sessionTtl := ⟨sessTtl⟩, stepUpTtl := ⟨stepTtl⟩,
          apiSkew := ⟨apiSkew⟩, setupToken := setupTok, publicSignup := pubSignup,
          allowOpenSetup := allowOpenSetup, turnstileSecret := turnstileSecret,
          turnstileSiteKey := turnstileSiteKey, controlKeyTtl := ⟨controlKeyTtl⟩ }
      let oauthPol : Rc.OAuthMcp.OAuthPolicy :=
        { codeTtl := ⟨cerTtl⟩, accessTtl := ⟨accessTtl⟩, refreshTtl := ⟨refreshTtl⟩,
          issuer := issuer, requestTtl := ⟨requestTtl⟩,
          lifetimes := [("1h", 3600000), ("1d", 86400000), ("7d", 604800000),
                        ("30d", 2592000000), ("90d", 7776000000), ("180d", 15552000000),
                        ("1y", 31536000000)],
          defaultLifetimeLabel := "30d", maxClients := 1000 }
      Rc.Server.serve port maxReq cols rows dataDir nodeName publicMode authPol oauthPol clockSkew lim (Nat.le_max_left 1 journalLim)
  | .execRun device argv => do
      if device == "local" then do
        let stateDir ← resolveStateDir none
        ensureDir stateDir
        let readChunk ← envNat "RC_READ_CHUNK" 65536
        Rc.Exec.runOne stateDir device argv readChunk
      else match ← Rc.NodeClient.runRemoteExec device argv with
        | some rc => pure rc
        | none => do IO.eprintln "rc run: not logged in (run `rc login`)"; pure 1
  | .daemon stateDirOpt => do
      let stateDir ← resolveStateDir stateDirOpt
      ensureDir stateDir
      let locked ← Rc.RealFFI.flockNb (stateDir ++ "/run.lock")
      if !locked then do
        IO.eprintln s!"rc: run: could not acquire lock {stateDir}/run.lock"
        pure 1
      else do
        let enrs ← Rc.Enrollment.loadAll
        if !enrs.isEmpty then
          Rc.NodeAgent.runAll enrs
        else
            let reattachMs ← envNat "RC_REATTACH_GRACE_MS" 60000
            let termMs ← envNat "RC_TERM_GRACE_MS" 350
            let maxRunMs ← envNat "RC_MAX_RUNTIME_MS" 1800000
            let journalLim ← envNat "RC_JOURNAL_LIMIT" 262144
            let readChunk ← envNat "RC_READ_CHUNK" 65536
            let pol : Rc.Lease.LeasePolicy :=
              ⟨⟨reattachMs⟩, ⟨termMs⟩, some ⟨maxRunMs⟩⟩
            let lim := max 1 journalLim
            let ref ← IO.mkRef ([] : List Rc.Exec.DaemonEntry)
            IO.println "rc-daemon ready"
            Rc.Exec.daemonLoop stateDir pol lim (Nat.le_max_left 1 journalLim) readChunk ref
  | .pair urlOpt => runPair urlOpt
  | .tui stateDirOpt => do
      let stateDir ← resolveStateDir stateDirOpt
      runTui stateDir
  | .doctor stateDirOpt => do
      let stateDir ← resolveStateDir stateDirOpt
      runDoctor stateDir
  | .upgrade checkOnly => Rc.Upgrade.runUpgrade checkOnly
  | .login urlOpt => Rc.NodeClient.runLogin urlOpt
  | .logout => Rc.NodeClient.runLogout
  | .devices => Rc.NodeClient.runDevices
  | .enroll urlOpt nameOpt => do
      let host ← resolveHostName
      Rc.NodeClient.runEnroll urlOpt nameOpt host
  | .service act => Rc.NodeClient.runService act

end RcMain

def main (args : List String) : IO UInt32 :=
  match Rc.Cli.parseArgs args with
  | .error e => do IO.eprintln (Rc.Cli.parseErrorText e); pure 1
  | .ok cmd => RcMain.dispatch cmd
