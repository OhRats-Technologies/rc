import Rc.FFI
import Rc.RealFFI
import Rc.Core
import Rc.Json
import Rc.Http
import Rc.Version
import Rc.HttpClient

/-!
# Rc.Upgrade: Self-updater pinned to official releases

Checks GitHub Releases for `OhRats-Technologies/rc` over HTTPS (no environment
override), refuses downgrades and incomparable versions, stages to a random
sibling path, verifies `SHA256SUMS` SHA-256 and `rc version` self-check, then
atomically renames over the executable without removing it first, then restarts
an active OS service (`party.ohrats.rc` / `rc.service`) if one is running.
-/
namespace Rc.Upgrade

def currentVersion : String := Version.rcVersion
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

def isLowerHexDigit (c : Char) : Bool :=
  let n := c.toNat
  (48 ≤ n && n ≤ 57) || (97 ≤ n && n ≤ 102)

def isHex64 (s : String) : Bool :=
  s.toList.length == 64 && s.toList.all isLowerHexDigit

theorem isHex64_empty_false : isHex64 "" = false := by rfl

theorem isHex64_length_eq (s : String) (h : isHex64 s = true) : s.toList.length = 64 := by
  simp [isHex64] at h
  exact h.1

def parseChecksumFor (sumsText asset : String) : Option String :=
  sumsText.splitOn "\n" |>.findSome? fun line =>
    let parts := line.splitOn " " |>.filter (!·.isEmpty)
    match parts with
    | [hash, name] =>
        let clean := if name.startsWith "*" then (name.drop 1).toString else name
        if clean == asset && isHex64 hash then some hash else none
    | _ => none

def stripV (tag : String) : String :=
  if tag.startsWith "v" then (tag.drop 1).toString else tag

def parseDigits (s : String) : Option Nat :=
  if s.isEmpty then none
  else
    s.toList.foldl (fun acc c =>
      match acc with
      | none => none
      | some n =>
          if '0' ≤ c ∧ c ≤ '9' then some (n * 10 + (c.toNat - '0'.toNat)) else none) (some 0)

def versionParts (v : String) : Option (Nat × Nat × Nat) :=
  match (stripV v).splitOn "." with
  | [a, b, c] => do pure (← parseDigits a, ← parseDigits b, ← parseDigits c)
  | [a, b] => do pure (← parseDigits a, ← parseDigits b, 0)
  | [a] => do pure (← parseDigits a, 0, 0)
  | _ => none

def natTripleGt (c cur : Nat × Nat × Nat) : Bool :=
  c.1 > cur.1 || (c.1 == cur.1 && (c.2.1 > cur.2.1 || (c.2.1 == cur.2.1 && c.2.2 > cur.2.2)))

theorem natTripleGt_irrefl (t : Nat × Nat × Nat) : natTripleGt t t = false := by
  simp [natTripleGt]

def versionGt (candidate current : String) : Bool :=
  match versionParts candidate, versionParts current with
  | some c, some cur => natTripleGt c cur
  | _, _ => false

def versionLt (candidate current : String) : Bool := versionGt current candidate

def versionEq (a b : String) : Bool :=
  match versionParts a, versionParts b with
  | some pa, some pb => pa == pb
  | _, _ => false

theorem versionGt_irrefl (v : String) : versionGt v v = false := by
  unfold versionGt
  cases versionParts v <;> simp [natTripleGt]

theorem versionLt_irrefl (v : String) : versionLt v v = false := versionGt_irrefl v

def fetchLatestTag (repo : String) : IO (Except String String) := do
  match ← fetchText s!"https://api.github.com/repos/{repo}/releases/latest" with
  | .error e => pure (.error e)
  | .ok body =>
      match Json.parse body >>= fun j => Json.getStr j "tag_name" with
      | some tag => pure (.ok tag)
      | none => pure (.error "release metadata missing tag_name")

/-- Download, hash-verify, self-test, and atomically rename staged binary. -/
def stageAndReplace (asset baseUrl expectedHash latest : String) : IO (Except String Unit) := do
  let exePath ← IO.appPath
  let rb ← FFI.freshBytes 16
  if rb.size != 16 then return .error "randomness source unavailable"
  let tmpPath := exePath.toString ++ ".new-" ++ hexEncode rb
  let cleanup : IO Unit := do try IO.FS.removeFile tmpPath catch _ => pure ()
  try
    match ← HttpClient.requestRaw "GET" s!"{baseUrl}/{asset}" ByteArray.empty with
    | .error e => return .error e
    | .ok r =>
        if !(200 ≤ r.status && r.status < 300) then return .error s!"download HTTP {r.status}"
        IO.FS.writeBinFile tmpPath r.body
        let ch ← IO.Process.output { cmd := "chmod", args := #["0755", tmpPath] }
        if ch.exitCode != 0 then
          cleanup
          return .error "failed to chmod staged binary"
        let fsyncOk ← RealFFI.fsyncFile tmpPath
        if !fsyncOk then
          cleanup
          return .error "failed to fsync staged binary"
        let staged ← IO.FS.readBinFile tmpPath
        let gotHash := hexEncode (FFI.sha256 staged)
        if Http.asciiLower gotHash != Http.asciiLower expectedHash then
          cleanup
          return .error s!"checksum mismatch (expected {expectedHash}, got {gotHash})"
        let chk? ← try
            let out ← IO.Process.output { cmd := tmpPath, args := #["version"] }
            pure (some out)
          catch _ => pure none
        match chk? with
        | some out =>
            if out.exitCode != 0 || !out.stdout.startsWith ("rc-lean " ++ latest) then
              cleanup
              return .error "staged binary failed self-check"
        | none =>
            cleanup
            return .error "staged binary failed self-check"
        let ok ← RealFFI.renameAtomic tmpPath exePath.toString
        if ok then
          let exeDir := match exePath.toString.splitOn "/" with
            | [] => "."
            | parts => String.intercalate "/" parts.dropLast
          let _ ← RealFFI.fsyncDir (if exeDir.isEmpty then "/" else exeDir)
          pure (.ok ())
        else
          cleanup
          return .error s!"failed to replace {exePath}"
  catch e =>
    cleanup
    pure (.error e.toString)

private def restartActiveService : IO Bool := do
  let os := (← IO.Process.output { cmd := "uname", args := #["-s"] }).stdout.trimAscii.toString
  if os == "Darwin" then
    let st ← IO.Process.output { cmd := "launchctl", args := #["list", "party.ohrats.rc"] }
    if st.exitCode != 0 then return false
    let home := (← IO.getEnv "HOME").getD "."
    let plist := home ++ "/Library/LaunchAgents/party.ohrats.rc.plist"
    let _ ← IO.Process.output { cmd := "launchctl", args := #["unload", plist] }
    let r ← IO.Process.output { cmd := "launchctl", args := #["load", "-w", plist] }
    return r.exitCode == 0
  else if os == "Linux" then
    let st ← IO.Process.output { cmd := "systemctl", args := #["--user", "is-active", "--quiet", "rc.service"] }
    if st.exitCode != 0 then return false
    let r ← IO.Process.output { cmd := "systemctl", args := #["--user", "restart", "rc.service"] }
    return r.exitCode == 0
  else
    return false

def runInstall (latest tag : String) : IO UInt32 := do
  match ← detectAsset with
  | none => do IO.eprintln "rc upgrade: unsupported platform"; pure 1
  | some asset => do
      let baseUrl := s!"https://github.com/{defaultRepo}/releases/download/{tag}"
      match ← fetchText s!"{baseUrl}/SHA256SUMS" with
      | .error e => do IO.eprintln s!"rc upgrade: {e}"; pure 1
      | .ok sums =>
          match parseChecksumFor sums asset with
          | none => do IO.eprintln s!"rc upgrade: no valid checksum for {asset} in SHA256SUMS"; pure 1
          | some expectedHash => do
              IO.println s!"downloading {asset} ({tag})..."
              match ← stageAndReplace asset baseUrl expectedHash latest with
              | .error e => do IO.eprintln s!"rc upgrade: {e}"; pure 1
              | .ok () => do
                  let restarted ← restartActiveService
                  if restarted then
                    IO.println s!"updated rc: v{currentVersion} -> {tag} (restarted rc service)"
                  else
                    IO.println s!"updated rc: v{currentVersion} -> {tag} (restart rc to run the new version)"
                  pure 0

def runUpgrade (checkOnly : Bool) : IO UInt32 := do
  match ← fetchLatestTag defaultRepo with
  | .error e => do IO.eprintln s!"rc upgrade: {e}"; pure 1
  | .ok tag =>
      let latest := stripV tag
      if versionGt latest currentVersion then
        if checkOnly then do
          IO.println s!"update available: v{currentVersion} -> {tag} (run `rc upgrade`)"
          pure 0
        else runInstall latest tag
      else if versionEq latest currentVersion || latest == currentVersion then do
        IO.println s!"rc is up to date (v{currentVersion})"
        pure 0
      else if versionLt latest currentVersion then do
        IO.eprintln s!"rc upgrade: refusing downgrade (v{currentVersion} -> {tag})"
        pure 1
      else do
        IO.eprintln s!"rc upgrade: refusing unrecognized version {tag}"
        pure 1

/-- Programmatic latest-release upgrade for the Node `node.upgrade` frame:
returns the resulting version. `Except` (not exit codes) so the Node agent
can reply to the server before restarting itself on the new binary. -/
def upgradeToLatest : IO (Except String String) := do
  match ← fetchLatestTag defaultRepo with
  | .error e => pure (.error e)
  | .ok tag =>
      let latest := stripV tag
      if versionGt latest currentVersion then
        match ← detectAsset with
        | none => pure (.error "unsupported platform")
        | some asset =>
            let baseUrl := s!"https://github.com/{defaultRepo}/releases/download/{tag}"
            match ← fetchText s!"{baseUrl}/SHA256SUMS" with
            | .error e => pure (.error e)
            | .ok sums =>
                match parseChecksumFor sums asset with
                | none => pure (.error "no valid checksum for asset in SHA256SUMS")
                | some expectedHash =>
                    match ← stageAndReplace asset baseUrl expectedHash latest with
                    | .error e => pure (.error e)
                    | .ok () => pure (.ok latest)
      else if versionEq latest currentVersion || latest == currentVersion then
        pure (.ok currentVersion)
      else pure (.error "refusing downgrade or unrecognized latest version")

end Rc.Upgrade
