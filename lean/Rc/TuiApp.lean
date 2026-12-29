import Rc.FFI
import Rc.RealFFI
import Rc.Core
import Rc.Prog
import Rc.Replay
import Rc.Lease
import Rc.Journal
import Rc.WebAuthn
import Rc.Qr
import Rc.TuiModal
import Rc.Tui
import Rc.Exec

/-!
# Rc.TuiApp: Interactive live terminal TUI over `Rc.Tui` + `Rc.Exec` (`Prog`)

- Enters alternate screen + raw TTY mode when stdin/stdout is a TTY.
- Polls stdin and active child stdout pipes at 30ms cadence: live output streams
  into each session's `Rc.Journal` and renders in real time.
- Supports `/` inline slash-command autocomplete, `Ctrl-P` Command Palette,
  `Tab`/`d` searchable Computers picker, and `p` Pair modal with real ISO QR +
  OSC-52 clipboard copy (`c`).
-/
namespace Rc.TuiApp

structure LiveSession where
  execId : String
  command : String
  handle : Prog.ProcHandle
  lease : Lease.Lease
  journal : Journal.Journal
  status : Tui.ProcStatus

structure AppEnv where
  stateDir : String
  nodeName : String
  pairUrl : String
  policy : Lease.LeasePolicy
  journalLimit : Nat
  hLim : 0 < journalLimit
  readChunk : Nat

def toProcRow (s : LiveSession) : Tui.ProcRow :=
  let bs := Exec.flattenJournal s.journal
  let text := (String.fromUTF8? bs).getD (hexEncode bs)
  let lines := if text.isEmpty then [] else (text.replace "\r" "").splitOn "\n"
  ⟨s.execId, s.command, s.handle.pid.toNat, s.status, bs.size, lines⟩

def drainSession (env : AppEnv) (s : LiveSession) : IO LiveSession := do
  match s.status with
  | .running =>
      match ← RealFFI.pollFd s.handle.outFd 0 with
      | some true =>
          match ← RealFFI.socketRead s.handle.outFd env.readChunk.toUInt32 with
          | none =>
              match ← RealFFI.processWait s.handle.pid with
              | some code => pure { s with status := .exited code.toInt, lease := .closed }
              | none => pure { s with status := .lost, lease := .closed }
          | some bs =>
              if bs.size == 0 then
                match ← RealFFI.processWait s.handle.pid with
                | some code => pure { s with status := .exited code.toInt, lease := .closed }
                | none => pure { s with status := .lost, lease := .closed }
              else
                pure { s with journal := Journal.append s.journal .stdout bs }
      | _ => pure s
  | _ => pure s

def drainAll (env : AppEnv) (ref : IO.Ref (List LiveSession)) : IO Unit := do
  let ss ← ref.get
  let ss' ← ss.mapM (drainSession env)
  ref.set ss'

def spawnCommand (env : AppEnv) (regRef : IO.Ref Replay.Registry)
    (sessRef : IO.Ref (List LiveSession)) (cmd : String) : IO String := do
  let argv := Exec.splitWords cmd
  if argv.isEmpty then pure "empty command"
  else do
    let now ← FFI.nowMs
    let seq := max 1 now
    let reg ← regRef.get
    let plan : Prog.SpawnPlan := ⟨argv, "", [], none⟩
    let exec : ∀ {β : Type}, Prog.Op β → IO β := Exec.execOpIO env.stateDir
    match ← Prog.interpIO exec (Replay.startProg reg "tui" seq plan) with
    | .error msg => pure s!"error: {msg}"
    | .ok (reg', h) => do
        regRef.set reg'
        match h.inFd with
        | some fd => let _ ← Prog.interpIO exec (Prog.act (.closeFd fd))
        | none => pure ()
        let lease := Lease.create env.policy ⟨now⟩ .managed
        let j := Journal.empty env.journalLimit env.hLim
        let eid := Replay.execIdOf "tui" seq
        sessRef.modify (· ++ [⟨eid, cmd, h, lease, j, .running⟩])
        pure s!"started {eid} (pid {h.pid})"

def stopSelected (env : AppEnv) (sessRef : IO.Ref (List LiveSession)) (idx : Nat) : IO String := do
  let ss ← sessRef.get
  match ss[idx]? with
  | none => pure "no session selected"
  | some s =>
      match s.status with
      | .running =>
          let exec : ∀ {β : Type}, Prog.Op β → IO β := Exec.execOpIO env.stateDir
          let _ ← Prog.interpIO exec (Prog.act (.signalTree s.handle .term))
          pure s!"sent SIGTERM to {s.execId}"
      | _ => pure s!"{s.execId} already stopped"

def shutdownSessions (env : AppEnv) (sessRef : IO.Ref (List LiveSession)) : IO Unit := do
  let exec : ∀ {β : Type}, Prog.Op β → IO β := Exec.execOpIO env.stateDir
  for s in ← sessRef.get do
    if s.status == .running then
      let _ ← Prog.interpIO exec (Prog.act (.killTree s.handle))
      let _ ← Prog.interpIO exec (Prog.act (.waitProc s.handle))

def mkPairUri (baseUrl : String) : IO String := do
  let edPub ← FFI.freshBytes 32
  let xPub ← FFI.freshBytes 32
  let nonce ← FFI.freshBytes 16
  pure (Qr.formatUri ⟨baseUrl, edPub, xPub, nonce, Cap.operator⟩)

def copyOsc52 (text : String) : IO Unit := do
  let b64 := WebAuthn.encodeBase64Url text.toUTF8
  let out ← IO.getStdout
  out.write ("\x1b]52;c;" ++ b64 ++ "\x07").toUTF8
  out.flush

def writeScreen (s : String) : IO Unit := do
  let out ← IO.getStdout
  out.write ("\x1b[?2026h\x1b[H" ++ s ++ "\x1b[J\x1b[?2026l").toUTF8
  out.flush

def runSlashCmd (env : AppEnv) (sessRef : IO.Ref (List LiveSession))
    (st : Tui.TuiState) (cmd : String) : IO (Option Tui.TuiState) := do
  let st := Tui.stepTui (Tui.stepTui st .closeCompose) .closeOverlay
  match cmd with
  | "/devices" => pure (some (Tui.stepTui st .openDevices))
  | "/pair" => do
      let uri ← mkPairUri env.pairUrl
      pure (some (Tui.stepTui st (.togglePair uri)))
  | "/stop" => do
      let msg ← stopSelected env sessRef st.selected
      pure (some (Tui.stepTui st (.setStatus msg)))
  | "/clear" => do
      sessRef.modify (·.filter fun s => decide (s.status = .running))
      pure (some (Tui.stepTui st (.setStatus "cleared exited sessions")))
  | "/help" => pure (some (Tui.stepTui st .toggleHelp))
  | "/quit" => pure none
  | other => pure (some (Tui.stepTui st (.setStatus s!"unknown command: {other}")))

def isArrowDown (bs : ByteArray) : Bool :=
  bs.size ≥ 3 && bs.data.getD 0 0 == 27 && bs.data.getD 2 0 == 'B'.toNat.toUInt8

def isArrowUp (bs : ByteArray) : Bool :=
  bs.size ≥ 3 && bs.data.getD 0 0 == 27 && bs.data.getD 2 0 == 'A'.toNat.toUInt8

partial def eventLoop (env : AppEnv) (regRef : IO.Ref Replay.Registry)
    (sessRef : IO.Ref (List LiveSession)) (lastRef : IO.Ref String)
    (st : Tui.TuiState) : IO Unit := do
  drainAll env sessRef
  let rows := (← sessRef.get).map toProcRow
  let st := Tui.stepTui st (.setProcs rows)
  let (cols, rowsN) := (← RealFFI.ttySize).getD (100, 28)
  let frame := Tui.renderAnsi st cols rowsN
  if frame != (← lastRef.get) then do
    lastRef.set frame
    writeScreen frame
  match ← RealFFI.pollFd 0 30 with
  | some true =>
      match ← RealFFI.socketRead 0 16 with
      | none => pure ()
      | some bs =>
          if bs.size == 0 then pure ()
          else
            let b0 := bs.data.getD 0 0
            if b0 == 3 then pure () -- Ctrl-C
            else match st.overlay with
            | .pair uri =>
                if b0 == 27 && bs.size == 1 then
                  eventLoop env regRef sessRef lastRef (Tui.stepTui st .closeOverlay)
                else if b0 == 'c'.toNat.toUInt8 then do
                  copyOsc52 uri
                  eventLoop env regRef sessRef lastRef (Tui.stepTui st (.setStatus "copied pair URL"))
                else eventLoop env regRef sessRef lastRef st
            | .help =>
                if (b0 == 27 && bs.size == 1) || b0 == '?'.toNat.toUInt8 || b0 == 'q'.toNat.toUInt8 then
                  eventLoop env regRef sessRef lastRef (Tui.stepTui st .closeOverlay)
                else eventLoop env regRef sessRef lastRef st
            | .devices q cur =>
                if b0 == 27 && bs.size == 1 then eventLoop env regRef sessRef lastRef (Tui.stepTui st .closeOverlay)
                else if isArrowDown bs || b0 == 14 then eventLoop env regRef sessRef lastRef (Tui.stepTui st .overlayDown)
                else if isArrowUp bs || b0 == 16 then eventLoop env regRef sessRef lastRef (Tui.stepTui st .overlayUp)
                else if b0 == 13 || b0 == 10 then
                  match (TuiModal.filterDevices st.devices q)[cur]? with
                  | some d => eventLoop env regRef sessRef lastRef (Tui.stepTui (Tui.stepTui st (.selectTarget d.id)) (.setStatus s!"target: {d.name}"))
                  | none => eventLoop env regRef sessRef lastRef (Tui.stepTui st .closeOverlay)
                else if b0 == 127 || b0 == 8 then eventLoop env regRef sessRef lastRef (Tui.stepTui st .overlayBack)
                else if 32 ≤ b0.toNat && b0.toNat < 127 then eventLoop env regRef sessRef lastRef (Tui.stepTui st (.overlayType (Char.ofNat b0.toNat)))
                else eventLoop env regRef sessRef lastRef st
            | .palette q cur =>
                if b0 == 27 && bs.size == 1 then eventLoop env regRef sessRef lastRef (Tui.stepTui st .closeOverlay)
                else if isArrowDown bs || b0 == 14 then eventLoop env regRef sessRef lastRef (Tui.stepTui st .overlayDown)
                else if isArrowUp bs || b0 == 16 then eventLoop env regRef sessRef lastRef (Tui.stepTui st .overlayUp)
                else if b0 == 13 || b0 == 10 then
                  match (TuiModal.filterSlash q)[cur]? with
                  | some sc => match ← runSlashCmd env sessRef st sc.cmd with
                      | some st' => eventLoop env regRef sessRef lastRef st'
                      | none => pure ()
                  | none => eventLoop env regRef sessRef lastRef (Tui.stepTui st .closeOverlay)
                else if b0 == 127 || b0 == 8 then eventLoop env regRef sessRef lastRef (Tui.stepTui st .overlayBack)
                else if 32 ≤ b0.toNat && b0.toNat < 127 then eventLoop env regRef sessRef lastRef (Tui.stepTui st (.overlayType (Char.ofNat b0.toNat)))
                else eventLoop env regRef sessRef lastRef st
            | .none =>
                match st.inputMode with
                | .compose buf idx =>
                    if b0 == 27 && bs.size == 1 then
                      eventLoop env regRef sessRef lastRef (Tui.stepTui st .closeCompose)
                    else if isArrowDown bs then
                      eventLoop env regRef sessRef lastRef (Tui.stepTui st .slashDown)
                    else if isArrowUp bs then
                      eventLoop env regRef sessRef lastRef (Tui.stepTui st .slashUp)
                    else if b0 == 13 || b0 == 10 then
                      if buf.startsWith "/" then
                        let ms := TuiModal.filterSlash buf
                        let chosen := (ms[idx]?).map (·.cmd) |>.getD buf
                        match ← runSlashCmd env sessRef st chosen with
                        | some st' => eventLoop env regRef sessRef lastRef st'
                        | none => pure ()
                      else do
                        let msg ← spawnCommand env regRef sessRef buf
                        let st' := Tui.stepTui (Tui.stepTui st .closeCompose) (.setStatus msg)
                        eventLoop env regRef sessRef lastRef st'
                    else if b0 == 127 || b0 == 8 then
                      eventLoop env regRef sessRef lastRef (Tui.stepTui st .backspace)
                    else if 32 ≤ b0.toNat && b0.toNat < 127 then
                      eventLoop env regRef sessRef lastRef (Tui.stepTui st (.typeChar (Char.ofNat b0.toNat)))
                    else eventLoop env regRef sessRef lastRef st
                | .normal =>
                    if b0 == 'q'.toNat.toUInt8 then pure ()
                    else if b0 == 16 then -- Ctrl-P
                      eventLoop env regRef sessRef lastRef (Tui.stepTui st .openPalette)
                    else if b0 == 9 || b0 == 'd'.toNat.toUInt8 then -- Tab or d
                      eventLoop env regRef sessRef lastRef (Tui.stepTui st .openDevices)
                    else if b0 == '/'.toNat.toUInt8 then
                      eventLoop env regRef sessRef lastRef (Tui.stepTui st (.openCompose "/"))
                    else if b0 == 'n'.toNat.toUInt8 || b0 == ':'.toNat.toUInt8 then
                      eventLoop env regRef sessRef lastRef (Tui.stepTui st (.openCompose ""))
                    else if b0 == 'j'.toNat.toUInt8 || isArrowDown bs then
                      eventLoop env regRef sessRef lastRef (Tui.stepTui st .nextProc)
                    else if b0 == 'k'.toNat.toUInt8 || isArrowUp bs then
                      eventLoop env regRef sessRef lastRef (Tui.stepTui st .prevProc)
                    else if b0 == '?'.toNat.toUInt8 then
                      eventLoop env regRef sessRef lastRef (Tui.stepTui st .toggleHelp)
                    else if b0 == 'p'.toNat.toUInt8 then do
                      let uri ← mkPairUri env.pairUrl
                      eventLoop env regRef sessRef lastRef (Tui.stepTui st (.togglePair uri))
                    else if b0 == 'x'.toNat.toUInt8 then do
                      let msg ← stopSelected env sessRef st.selected
                      eventLoop env regRef sessRef lastRef (Tui.stepTui st (.setStatus msg))
                    else eventLoop env regRef sessRef lastRef st
  | _ => eventLoop env regRef sessRef lastRef st

def run (env : AppEnv) : IO UInt32 := do
  let devs : List TuiModal.DeviceView := [⟨"local", env.nodeName, "local", true, true⟩]
  let init : Tui.TuiState := ⟨env.nodeName, false, false, devs, "local", [], 0, .none, .normal, ""⟩
  let rawOk ← RealFFI.ttyRaw true
  if !rawOk then do
    IO.println (Tui.renderAnsi init 100 28)
    pure 0
  else do
    let out ← IO.getStdout
    out.write "\x1b[?1049h\x1b[?25l\x1b[2J\x1b[H".toUTF8
    out.flush
    let regRef ← IO.mkRef Replay.Registry.empty
    let sessRef ← IO.mkRef ([] : List LiveSession)
    let lastRef ← IO.mkRef ""
    try
      eventLoop env regRef sessRef lastRef init
    finally
      shutdownSessions env sessRef
      out.write "\x1b[?25h\x1b[?1049l\x1b[0m".toUTF8
      out.flush
      let _ ← RealFFI.ttyRaw false
    pure 0

end Rc.TuiApp
