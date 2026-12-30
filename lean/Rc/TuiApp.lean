import Rc.Core
import Rc.Prog
import Rc.Replay
import Rc.Lease
import Rc.Journal
import Rc.Exec
import Rc.RealFFI
import Rc.FFI
import Rc.WebAuthn
import Rc.Enrollment
import Rc.NodeClient
import Rc.TuiModal
import Rc.Tui
import Rc.TuiClient

/-!
# Rc.TuiApp: Interactive native-TTY loop for the RC Control-Plane TUI Dashboard
-/
namespace Rc.TuiApp

open Rc.Tui
open Rc.TuiModal

structure AppEnv where
  stateDir : String
  nodeName : String
  envUrl : String
  policy : Lease.LeasePolicy
  journalLimit : Nat
  hLim : 0 < journalLimit
  readChunk : Nat

structure LiveRun where
  execId : String
  deviceId : String
  command : String
  handle : Prog.ProcHandle
  stdoutFd : Option UInt32
  journal : Journal.Journal
  status : RunStatus

inductive ActiveFlow where
  | none
  | enroll (base code url seedHex : String) (nextPollMs : Nat)
  | login (base code url : String) (nextPollMs : Nat)

def splitCmd (line : String) : List String :=
  (line.splitOn " ").filter fun s => !s.isEmpty

def tailLines (bs : ByteArray) (maxLines : Nat) : List String :=
  let s := (String.fromUTF8? bs).getD ""
  let ls := (s.splitOn "\n").filter fun l => !l.isEmpty
  if ls.length > maxLines then ls.drop (ls.length - maxLines) else ls

def runToView (r : LiveRun) : CmdRun :=
  let bs := r.journal.chunks.foldl (fun acc c => acc ++ c.data) ByteArray.empty
  ⟨r.execId, r.deviceId, r.command, r.handle.pid.toNat, r.status, r.journal.totalBytes, tailLines bs 40⟩

def osc52Copy (text : String) : IO Unit := do
  let b64 := WebAuthn.encodeBase64Std text.toUTF8
  IO.print s!"\x1b]52;c;{b64}\x07"
  (← IO.getStdout).flush

def drainLive (env : AppEnv) (runs : List LiveRun) : IO (List LiveRun) := do
  let mut out : List LiveRun := []
  for r in runs do
    if r.status != .running then out := r :: out
    else
      let mut j := r.journal
      let mut st := r.status
      if let some fd := r.stdoutFd then
        match ← RealFFI.pollFd fd 0 with
        | some true =>
            match ← RealFFI.socketRead fd env.readChunk.toUInt32 with
            | some bs =>
                if bs.size > 0 then j := Journal.append j .stdout bs
                else
                  let code := (← RealFFI.processWait r.handle.pid).map (fun c => (c.toInt : Int)) |>.getD 0
                  st := .exited code
            | none =>
                let code := (← RealFFI.processWait r.handle.pid).map (fun c => (c.toInt : Int)) |>.getD 0
                st := .exited code
        | _ => pure ()
      out := { r with journal := j, status := st } :: out
  pure out.reverse

def spawnLocal (env : AppEnv) (devId cmd : String) (seq : Nat) : IO (Option LiveRun) := do
  let argv := splitCmd cmd
  if argv.isEmpty then return none
  let plan : Prog.SpawnPlan := ⟨argv, "", [], none⟩
  let exec : ∀ {β : Type}, Prog.Op β → IO β := Exec.execOpIO env.stateDir
  match ← Prog.interpIO exec (Replay.startProg Replay.Registry.empty "tui" seq plan) with
  | .ok (_, h) =>
      let fd ← RealFFI.osStdoutFd h.pid
      pure (some ⟨s!"tui-{seq}", devId, cmd, h, fd, Journal.empty env.journalLimit env.hLim, .running⟩)
  | .error _ => pure none

def refreshData (env : AppEnv) (plat : String) (st : TuiState) :
    IO (TuiState × Option TuiClient.SessionInfo) := do
  let enrs ← Enrollment.loadAll
  let uplinks := enrs.map fun e => (⟨e.url, e.deviceId, e.name⟩ : UplinkView)
  let sess? ← TuiClient.loadSessionInfo
  let baseUrl ← TuiClient.resolveServerUrl env.envUrl
  match sess? with
  | none =>
      let cs := TuiClient.buildComputers env.nodeName plat enrs []
      let st' := { st with auth := .signedOut baseUrl, uplinks := uplinks, computers := cs, selected := clampIndex cs.length st.selected }
      pure (st', none)
  | some s =>
      match ← TuiClient.fetchRemoteComputers s with
      | .ok remote =>
          let cs := TuiClient.buildComputers env.nodeName plat enrs remote
          let st' := { st with auth := .signedIn s.url s.userId, uplinks := uplinks, computers := cs, selected := clampIndex cs.length st.selected, statusMsg := "synced" }
          pure (st', some s)
      | .error e =>
          let cs := TuiClient.buildComputers env.nodeName plat enrs []
          let st' := { st with auth := .signedIn s.url s.userId, uplinks := uplinks, computers := cs, selected := clampIndex cs.length st.selected, statusMsg := s!"sync: {e}" }
          pure (st', some s)

partial def run (env : AppEnv) : IO UInt32 := do
  let plat ← NodeClient.detectPlatform
  let baseUrl ← TuiClient.resolveServerUrl env.envUrl
  let init0 : TuiState := ⟨env.nodeName, .signedOut baseUrl, [], [], 0, [], .none, .normal, ""⟩
  let (initSt, initSess) ← refreshData env plat init0
  let stRef ← IO.mkRef initSt
  let sessRef ← IO.mkRef initSess
  let liveRef ← IO.mkRef ([] : List LiveRun)
  let remRef ← IO.mkRef ([] : List CmdRun)
  let flowRef ← IO.mkRef ActiveFlow.none
  let seqRef ← IO.mkRef (1 : Nat)
  let lastFrameRef ← IO.mkRef ""
  let isRaw ← RealFFI.ttyRaw true
  if isRaw then
    IO.print "\x1b[?1049h\x1b[?25l"
    (← IO.getStdout).flush
  try
    let rec loop : IO UInt32 := do
      let lives ← drainLive env (← liveRef.get)
      liveRef.set lives
      let rems ← remRef.get
      let st ← stRef.get
      let allRuns := lives.map runToView ++ rems
      let st := { st with runs := allRuns }
      stRef.set st
      -- Poll active enroll/login QR flow non-blockingly every 2s
      let now ← FFI.nowMs
      match ← flowRef.get with
      | .enroll base code url seed nextMs =>
          if now ≥ nextMs then
            match ← TuiClient.pollEnroll base code env.nodeName seed with
            | .ok (some e) =>
                flowRef.set .none
                let (st', s') ← refreshData env plat (stepTui st (.setOverlayPhase (.enroll (.approved s!"Enrolled {e.name} ({e.deviceId})"))))
                stRef.set st'; sessRef.set s'
            | .ok none => flowRef.set (.enroll base code url seed (now + 2000))
            | .error err =>
                flowRef.set .none
                stRef.set (stepTui st (.setOverlayPhase (.enroll (.failed err))))
      | .login base code url nextMs =>
          if now ≥ nextMs then
            match ← TuiClient.pollLogin base code with
            | .ok (some s) =>
                flowRef.set .none
                let (st', s') ← refreshData env plat (stepTui st (.setOverlayPhase (.login (.approved s!"Signed in as {s.userId}"))))
                stRef.set st'; sessRef.set s'
            | .ok none => flowRef.set (.login base code url (now + 2000))
            | .error err =>
                flowRef.set .none
                stRef.set (stepTui st (.setOverlayPhase (.login (.failed err))))
      | .none => pure ()
      let (cols, rows) := (← RealFFI.ttySize).getD (100, 30)
      let frame := renderAnsi (← stRef.get) cols rows
      if frame != (← lastFrameRef.get) then
        IO.print frame; (← IO.getStdout).flush; lastFrameRef.set frame
      if !isRaw then return 0
      match ← RealFFI.pollFd 0 30 with
      | some true =>
          match ← RealFFI.socketRead 0 16 with
          | some bs =>
              if bs.size == 0 then return 0
              let b0 := bs.data.getD 0 0
              let st ← stRef.get
              match st.inputMode with
              | .command buf =>
                  if b0 == 27 then stRef.set (stepTui st .closeCommand); loop
                  else if b0 == 13 || b0 == 10 then
                    stRef.set (stepTui st .closeCommand)
                    let cmd := buf.trimAscii.toString
                    if !cmd.isEmpty then
                      let n ← seqRef.get; seqRef.set (n + 1)
                      match selectedComputer st with
                      | some c =>
                          if c.isLocal then
                            if let some lr ← spawnLocal env c.id cmd n then
                              liveRef.set (lr :: (← liveRef.get))
                          else
                            match ← sessRef.get with
                            | none => stRef.set (stepTui (← stRef.get) (.setStatus "sign in first (press l)"))
                            | some s =>
                                match ← TuiClient.execRemote s c.id (splitCmd cmd) with
                                | .ok (code, out) =>
                                    let rr : CmdRun := ⟨s!"rem-{n}", c.id, cmd, 0, .exited code, out.toUTF8.size, tailLines out.toUTF8 40⟩
                                    remRef.set (rr :: (← remRef.get))
                                | .error err =>
                                    let rr : CmdRun := ⟨s!"rem-{n}", c.id, cmd, 0, .failed err, 0, []⟩
                                    remRef.set (rr :: (← remRef.get))
                      | none => pure ()
                    loop
                  else if b0 == 127 || b0 == 8 then stRef.set (stepTui st .backspace); loop
                  else if b0 ≥ 32 && b0 < 127 then stRef.set (stepTui st (.typeChar (Char.ofNat b0.toNat))); loop
                  else loop
              | .normal =>
                  if st.overlay != .none then
                    if b0 == 27 || b0 == 'q'.toNat.toUInt8 then
                      flowRef.set .none; stRef.set (stepTui st .closeOverlay); loop
                    else if b0 == 'c'.toNat.toUInt8 then
                      match st.overlay with
                      | .enroll (.waiting _ u) | .login (.waiting _ u) =>
                          osc52Copy u; stRef.set (stepTui st (.setStatus "copied URL"))
                      | _ => pure ()
                      loop
                    else loop
                  else if b0 == 3 || b0 == 'q'.toNat.toUInt8 then pure 0
                  else if b0 == 27 && bs.size ≥ 3 && bs.data.getD 1 0 == 91 then
                    let k := bs.data.getD 2 0
                    if k == 65 then stRef.set (stepTui st .prevComputer)
                    else if k == 66 then stRef.set (stepTui st .nextComputer)
                    loop
                  else if b0 == 'j'.toNat.toUInt8 then stRef.set (stepTui st .nextComputer); loop
                  else if b0 == 'k'.toNat.toUInt8 then stRef.set (stepTui st .prevComputer); loop
                  else if b0 == 13 || b0 == 10 || b0 == ':'.toNat.toUInt8 then
                    stRef.set (stepTui st .openCommand); loop
                  else if b0 == 'r'.toNat.toUInt8 then
                    let (st', s') ← refreshData env plat st
                    stRef.set st'; sessRef.set s'; loop
                  else if b0 == 'e'.toNat.toUInt8 then
                    let base ← TuiClient.resolveServerUrl env.envUrl
                    stRef.set (stepTui st .openEnroll)
                    match ← TuiClient.startEnroll base env.nodeName plat with
                    | .ok (code, url, seed) =>
                        flowRef.set (.enroll base code url seed (now + 2000))
                        stRef.set (stepTui (← stRef.get) (.setOverlayPhase (.enroll (.waiting code url))))
                    | .error err =>
                        stRef.set (stepTui (← stRef.get) (.setOverlayPhase (.enroll (.failed err))))
                    loop
                  else if b0 == 'l'.toNat.toUInt8 then
                    let base ← TuiClient.resolveServerUrl env.envUrl
                    stRef.set (stepTui st .openLogin)
                    match ← TuiClient.startLogin base with
                    | .ok (code, url) =>
                        flowRef.set (.login base code url (now + 2000))
                        stRef.set (stepTui (← stRef.get) (.setOverlayPhase (.login (.waiting code url))))
                    | .error err =>
                        stRef.set (stepTui (← stRef.get) (.setOverlayPhase (.login (.failed err))))
                    loop
                  else if b0 == 'x'.toNat.toUInt8 then
                    if let some c := selectedComputer st then
                      for r in ← liveRef.get do
                        if r.deviceId == c.id && r.status == .running then
                          let _ ← RealFFI.killGroup r.handle.pid 15
                    loop
                  else if b0 == 'c'.toNat.toUInt8 then
                    liveRef.modify (·.filter fun r => r.status == .running)
                    remRef.set []; loop
                  else if b0 == '?'.toNat.toUInt8 then stRef.set (stepTui st .toggleHelp); loop
                  else loop
          | none => pure 0
      | _ => loop
    loop
  finally
    for r in ← liveRef.get do
      if r.status == .running then let _ ← RealFFI.killGroup r.handle.pid 9
    if isRaw then
      IO.print "\x1b[?25h\x1b[?1049l"; (← IO.getStdout).flush
      let _ ← RealFFI.ttyRaw false

end Rc.TuiApp
