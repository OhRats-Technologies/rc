import Rc.FFI
import Rc.RealFFI
import Rc.Core
import Rc.Json
import Rc.HttpClient

/-!
# Rc.Upgrade: Self-updater with SHA-256 verification and atomic binary replacement

Checks GitHub Releases for `OhRats-Technologies/rc`, verifies the downloaded
binary's SHA-256 against `SHA256SUMS` using `Rc.FFI.sha256`, and atomically
replaces the running executable (unlinking first on macOS arm64 so Mach-O
code-signature vnodes are never invalidated in-place).
-/
namespace Rc.Upgrade

def currentVersion : String := "0.23.2"
def defaultRepo : String := "OhRats-Technologies/rc"

def detectAsset : IO (Option String) := do
  let osOut ← IO.Process.output { cmd := "uname", args := #["-s"] }
  let archOut ← IO.Process.output { cmd := "uname", args := #["-m"] }
  let os := osOut.stdout.trimAscii.toString
  let arch := archOut.stdout.trimAscii.toString
  let osTag := match os with
    | "Darwin" => some "darwin"
    | "Linux" => some "linux"
    | _ => none
  let archTag := match arch with
    | "arm64" | "aarch64" => some "arm64"
    | "x86_64" | "amd64" => some "amd64"
    | _ => none
  match osTag, archTag with
  | some o, some a => pure (some s!"rc-{o}-{a}")
  | _, _ => pure none

def fetchText (url : String) : IO (Except String String) :=
  HttpClient.requestText "GET" url "" [("Accept", "application/vnd.github+json")]

def downloadFile (url dst : String) : IO (Except String Unit) := do
  match ← HttpClient.requestRaw "GET" url ByteArray.empty with
  | .error e => pure (.error e)
  | .ok r =>
      if 200 ≤ r.status && r.status < 300 then do
        IO.FS.writeBinFile dst r.body
        pure (.ok ())
      else pure (.error s!"download HTTP {r.status}")

def parseChecksumFor (sumsText asset : String) : Option String :=
  sumsText.splitOn "\n" |>.findSome? fun line =>
    let parts := line.splitOn " " |>.filter (!·.isEmpty)
    match parts with
    | [hash, name] =>
        let clean := if name.startsWith "*" then name.drop 1 else name
        if clean == asset then some hash else none
    | _ => none

def stripV (tag : String) : String :=
  if tag.startsWith "v" then (tag.drop 1).toString else tag

def fetchLatestTag (repo : String) : IO (Except String String) := do
  match ← fetchText s!"https://api.github.com/repos/{repo}/releases/latest" with
  | .error e => pure (.error e)
  | .ok body =>
      match Json.parse body >>= fun j => Json.getStr j "tag_name" with
      | some tag => pure (.ok tag)
      | none => pure (.error "release metadata missing tag_name")

def runUpgrade (checkOnly : Bool) : IO UInt32 := do
  let repo := match ← IO.getEnv "RC_RELEASE_REPO" with
    | some r => if r.isEmpty then defaultRepo else r
    | none => defaultRepo
  match ← fetchLatestTag repo with
  | .error e => do IO.eprintln s!"rc upgrade: {e}"; pure 1
  | .ok tag =>
      let latest := stripV tag
      if latest == currentVersion then do
        IO.println s!"rc is up to date (v{currentVersion})"
        pure 0
      else if checkOnly then do
        IO.println s!"update available: v{currentVersion} -> {tag} (run `rc upgrade`)"
        pure 0
      else
        match ← detectAsset with
        | none => do IO.eprintln "rc upgrade: unsupported platform"; pure 1
        | some asset => do
            let baseUrl := s!"https://github.com/{repo}/releases/download/{tag}"
            match ← fetchText s!"{baseUrl}/SHA256SUMS" with
            | .error e => do IO.eprintln s!"rc upgrade: {e}"; pure 1
            | .ok sums =>
                match parseChecksumFor sums asset with
                | none => do IO.eprintln s!"rc upgrade: no checksum for {asset} in SHA256SUMS"; pure 1
                | some expectedHash => do
                    let exePath ← IO.appPath
                    let tmpPath := exePath.toString ++ ".upgrade.tmp"
                    IO.println s!"downloading {asset} ({tag})..."
                    match ← downloadFile s!"{baseUrl}/{asset}" tmpPath with
                    | .error e => do IO.eprintln s!"rc upgrade: {e}"; pure 1
                    | .ok () => do
                        let bytes ← IO.FS.readBinFile tmpPath
                        let gotHash := hexEncode (FFI.sha256 bytes)
                        if gotHash != expectedHash then do
                          try IO.FS.removeFile tmpPath catch _ => pure ()
                          IO.eprintln s!"rc upgrade: checksum mismatch (expected {expectedHash}, got {gotHash})"
                          pure 1
                        else do
                          let _ ← IO.Process.output { cmd := "chmod", args := #["+x", tmpPath] }
                          let _ ← RealFFI.fsyncFile tmpPath
                          try IO.FS.removeFile exePath catch _ => pure ()
                          let ok ← RealFFI.renameAtomic tmpPath exePath.toString
                          if ok then do
                            IO.println s!"updated rc: v{currentVersion} -> {tag}"
                            let os := (← IO.Process.output { cmd := "uname", args := #["-s"] }).stdout.trimAscii.toString
                            let home := (← IO.getEnv "HOME").getD "."
                            if os == "Darwin" then
                              let plist := home ++ "/Library/LaunchAgents/party.ohrats.rc.plist"
                              if (← IO.Process.output { cmd := "test", args := #["-f", plist] }).exitCode == 0 then
                                let _ ← IO.Process.output { cmd := "launchctl", args := #["unload", plist] }
                                let _ ← IO.Process.output { cmd := "launchctl", args := #["load", "-w", plist] }
                                IO.println "restarted background service"
                            else
                              let _ ← IO.Process.output { cmd := "systemctl", args := #["--user", "try-restart", "rc.service"] }
                            pure 0
                          else do
                            IO.eprintln s!"rc upgrade: failed to replace {exePath}"
                            pure 1

end Rc.Upgrade
