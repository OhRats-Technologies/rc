import Rc.Core
import Rc.RealFFI
import Rc.NodeHandshake

/-!
# Rc.LogView: `rc logs` — tail the active Node log with rendered timestamps.

Log source resolution: `RC_LOG_FILE` env wins; on macOS the launchd agent
writes `~/Library/Logs/rc.log` (see `Rc.NodeClient.runService`); on Linux the
systemd unit logs to the journal, so `rc logs` shells out to
`journalctl --user -u rc.service`. v0.25.6+ lifecycle lines carry a
`@{unix_ms}` prefix which is rendered as UTC ISO-8601 here.
-/
namespace Rc.LogView

def pad2 (n : Nat) : String :=
  let s := toString n
  if s.length < 2 then "0" ++ s else s

/-- Days since epoch → (year, month, day), Howard Hinnant's civil_from_days,
restructured to stay in `Nat` (no negative intermediates). -/
def civilFromDays (z0 : Nat) : Nat × Nat × Nat :=
  let z := z0 + 719468
  let era := z / 146097
  let doe := z % 146097
  let yoe := (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
  let y := yoe + era * 400
  let doy := doe - (365 * yoe + yoe / 4 - yoe / 100)
  let mp := (5 * doy + 2) / 153
  let d := doy - (153 * mp + 2) / 5 + 1
  let m := if mp < 10 then mp + 3 else mp - 9
  (if m ≤ 2 then y + 1 else y, m, d)

/-- Render unix milliseconds as `YYYY-MM-DDTHH:MM:SSZ`. -/
def renderMs (ms : Nat) : String :=
  let days := ms / 86400000
  let sod := (ms / 1000) % 86400
  let (y, m, d) := civilFromDays days
  s!"{y}-{pad2 m}-{pad2 d}T{pad2 (sod / 3600)}:{pad2 ((sod / 60) % 60)}:{pad2 (sod % 60)}Z"

/-- Replace a `@{digits}` timestamp prefix with rendered UTC time. -/
def renderLine (l : String) : String :=
  let cs := l.toList
  let rec findAt : List Char → Nat → Option Nat
    | [], _ => none
    | c :: rest, i => if c == '@' then some i else findAt rest (i + 1)
  match findAt cs 0 with
  | none => l
  | some i =>
      let (digs, after) := (cs.drop (i + 1)).span (fun c => '0' ≤ c && c ≤ '9')
      if digs.isEmpty then l
      else
        match (String.ofList digs).toNat? with
        | none => l
        | some ms =>
            if after.head? == some ':' then
              String.ofList (cs.take i) ++ renderMs ms ++ String.ofList after
            else l

/-- Active log file path: `RC_LOG_FILE` env, else the macOS launchd path.
`none` on Linux (journald) or when the file does not exist. -/
def logFilePath : IO (Option String) := do
  match ← IO.getEnv "RC_LOG_FILE" with
  | some p => if p.isEmpty then pure none else pure (some p)
  | none =>
      let os := (← IO.Process.output { cmd := "uname", args := #["-s"] }).stdout.trimAscii.toString
      if os == "Darwin" then
        let home := (← IO.getEnv "HOME").getD "."
        let p := home ++ "/Library/Logs/rc.log"
        match ← RealFFI.statSnap p with
        | some st => pure (if st.isFile then some p else none)
        | none => pure none
      else pure none

private def listStartsWith : List Char → List Char → Bool
  | _, [] => true
  | [], _ :: _ => false
  | h :: hs, n :: ns => h == n && listStartsWith hs ns

private def containsSubstr (hay needle : String) : Bool :=
  let nn := needle.toList
  if nn.isEmpty then true
  else
    let rec go : List Char → Bool
      | [] => false
      | h :: hs => listStartsWith (h :: hs) nn || go hs
    go hay.toList

private def filterGrep (grep : Option String) (lines : List String) : List String :=
  match grep with
  | none => lines
  | some g => if g.isEmpty then lines else lines.filter (fun l => containsSubstr l g)

/-- `rc logs [-n N] [--grep SUBSTR]`: tail the active Node log. -/
def runLogs (n : Option Nat) (grep : Option String) : IO UInt32 := do
  let count := (n.getD 40)
  let count := max 1 count
  match ← logFilePath with
  | some path =>
      try
        let raw ← IO.FS.readFile path
        let lines := filterGrep grep (raw.splitOn "\n") |>.filter (fun l => !l.isEmpty)
        let tail := lines.drop (lines.length - min count lines.length)
        for l in tail do IO.println (renderLine l)
        pure 0
      catch _ => do
        IO.eprintln s!"rc logs: cannot read {path}"
        pure 1
  | none =>
      -- Linux: the systemd user unit logs to the journal.
      let os := (← IO.Process.output { cmd := "uname", args := #["-s"] }).stdout.trimAscii.toString
      if os == "Darwin" then
        IO.eprintln "rc logs: no log file (set RC_LOG_FILE or run `rc service install`)"
        pure 1
      else
        try
          let out ← IO.Process.output {
            cmd := "journalctl"
            args := #["--user", "-u", "rc.service", "-n", toString count, "--no-pager"] }
          if out.exitCode != 0 then
            IO.eprintln "rc logs: journalctl failed (is the user unit installed?)"
            pure 1
          else
            let lines := filterGrep grep (out.stdout.splitOn "\n") |>.filter (fun l => !l.isEmpty)
            for l in lines do IO.println (renderLine l)
            pure 0
        catch _ => do
          IO.eprintln "rc logs: journalctl unavailable; set RC_LOG_FILE to a log file"
          pure 1

end Rc.LogView
