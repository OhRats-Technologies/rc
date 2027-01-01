import Rc.Core
import Rc.RealFFI
import Rc.GrantWire
import Rc.Enrollment
import Rc.NodeLockStore
import Rc.HttpClient
import Rc.NodeHandshake
import Rc.LogView
import Rc.Version

/-!
# Rc.SysStatus: `rc doctor` (full health checks) and `rc status` (summary).

Replaces the old no-op doctor (which only checked that the state directory
exists). Checks: state dir, enrollment validity, server-key pin, RC Lock
snapshot, Node process liveness (state-lock probe), server TLS reachability,
and log activity. Read-only except the liveness probe, which briefly acquires
`state/run.lock` when no Node holds it (released on exit; a Node starting in
that millisecond window fails once and the service manager restarts it).
-/
namespace Rc.SysStatus

structure Check where
  name : String
  ok : Bool
  detail : String

def trunc (s : String) (n : Nat := 120) : String :=
  if s.length ≤ n then s else (s.take n).toString ++ "…"

/-- Node liveness probe: try to take the singleton state lock. `true` means
no Node holds it (we acquired it; released when this process exits). -/
def nodeRunning (stateDir : String) : IO Bool := do
  let held ← RealFFI.flockNb (stateDir ++ "/run.lock")
  pure (!held)

def collect (stateDir : String) : IO (List Check) := do
  let mut checks : List Check := []
  -- state dir
  let dirOk ← match ← RealFFI.statSnap stateDir with
    | some st => pure st.isDir
    | none => pure false
  checks := ⟨"state-dir", dirOk, stateDir⟩ :: checks
  -- enrollments
  let enrs ← Enrollment.loadAll
  if enrs.isEmpty then
    checks := ⟨"enrollment", false, "none (run `rc enroll`)"⟩ :: checks
  else
    for e in enrs do
      let keyOk := match GrantWire.hexDecode e.privKeyHex with
        | some k => k.size == 32
        | none => false
      let keyStatus := if keyOk then "ok" else "BAD"
      checks := ⟨s!"enrollment:{e.name}", keyOk, s!"{e.deviceId} @ {e.url} key={keyStatus}"⟩ :: checks
      let pinOk := !e.serverPubkeyHex.isEmpty
      checks := ⟨s!"server-pin:{e.name}", pinOk,
        if pinOk then "pinned" else "unpinned (TOFU adopts on next connect)"⟩ :: checks
      -- RC Lock snapshot
      match NodeLockStore.lockPath (← Enrollment.configDir) e.deviceId with
      | none => checks := ⟨s!"lock:{e.name}", false, "unsafe device id"⟩ :: checks
      | some path =>
          match ← NodeLockStore.loadLock path with
          | some (_, _, _, gen) =>
              checks := ⟨s!"lock:{e.name}", true, s!"snapshot gen={gen}"⟩ :: checks
          | none =>
              checks := ⟨s!"lock:{e.name}", true, "no snapshot yet (syncs on connect)"⟩ :: checks
      -- server TLS reachability
      match HttpClient.parseUrl e.url with
      | none => checks := ⟨s!"server:{e.name}", false, s!"bad url {e.url}"⟩ :: checks
      | some u =>
          match ← RealFFI.tlsConnect u.host u.port.toUInt32 u.useTls with
          | some h =>
              let _ ← RealFFI.tlsClose h
              checks := ⟨s!"server:{e.name}", true, s!"{u.host}:{u.port} TLS ok"⟩ :: checks
          | none =>
              checks := ⟨s!"server:{e.name}", false, s!"{u.host}:{u.port} unreachable"⟩ :: checks
  -- node process liveness
  let running ← nodeRunning stateDir
  checks := ⟨"node-process", running,
    if running then "state lock held (node running)"
    else "not running (probe acquired state lock; released on exit)"⟩ :: checks
  -- log activity
  match ← LogView.logFilePath with
  | none => checks := ⟨"log", true, "no file log (journald or RC_LOG_FILE unset)"⟩ :: checks
  | some path =>
      try
        let raw ← IO.FS.readFile path
        let lines := (raw.splitOn "\n").filter (fun l => !l.isEmpty)
        let last := lines.getLast?.getD ""
        checks := ⟨"log", true, s!"{path} last: {trunc (LogView.renderLine last) 100}"⟩ :: checks
      catch _ => checks := ⟨"log", false, s!"cannot read {path}"⟩ :: checks
  pure checks.reverse

def runDoctor (stateDir : String) : IO UInt32 := do
  let checks ← collect stateDir
  let mut failed := 0
  for c in checks do
    if c.ok then IO.println s!"ok   {c.name}: {c.detail}"
    else do
      IO.println s!"FAIL {c.name}: {c.detail}"
      failed := failed + 1
  IO.println s!"doctor: {checks.length} checks, {failed} failed"
  pure (if failed == 0 then 0 else 1)

def runStatus (stateDir : String) : IO UInt32 := do
  let checks ← collect stateDir
  IO.println s!"rc {Version.rcVersion} (lean/native-runtime)"
  for c in checks do
    let mark := if c.ok then "ok  " else "FAIL"
    IO.println s!"{mark} {c.name}: {c.detail}"
  pure 0

end Rc.SysStatus
