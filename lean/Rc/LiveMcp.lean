import Rc.FFI
import Rc.RealFFI
import Rc.Core
import Rc.Prog
import Rc.Replay
import Rc.Journal
import Rc.Json
import Rc.Exec
import Rc.WebAuthn

/-!
# Rc.LiveMcp: Real live process execution for MCP & HTTP process endpoints

Zero placeholders: every MCP tool executes against real OS process trees via
`Replay.startProg` + `Prog.interpIO` (`Exec.execOpIO`) and `Rc.Journal`:
- `process_run`    → causal claim + spawn, returns real `execId` + `pid`
- `process_status` → non-blocking pipe drain into `Journal` + reap on EOF + `Journal.read`
- `process_input`  → exact bytes via `writeStdin` (no implicit newline) or EOF via `closeFd`
- `process_cancel` → `INT`/`TERM`/`KILL` via `signalTree`
- `image_view`     → path-confined file read + base64 encoding
-/
namespace Rc.LiveMcp

structure LiveProc where
  id : String
  deviceId : String
  command : String
  handle : Prog.ProcHandle
  journal : Journal.Journal
  state : Replay.ExecState
  exitCode : Option Int

structure ProcEnv where
  stateDir : String
  assetsDir : String
  journalLimit : Nat
  hLim : 0 < journalLimit
  readChunk : Nat
  regRef : IO.Ref Replay.Registry
  procsRef : IO.Ref (List LiveProc)

def drainProc (env : ProcEnv) (p : LiveProc) : IO LiveProc := do
  match p.state with
  | .starting | .running =>
      match ← RealFFI.pollFd p.handle.outFd 0 with
      | some true =>
          match ← RealFFI.socketRead p.handle.outFd env.readChunk.toUInt32 with
          | none =>
              match ← RealFFI.processWait p.handle.pid with
              | some code => pure { p with state := .exited, exitCode := some code.toInt }
              | none => pure { p with state := .lost }
          | some bs =>
              if bs.size == 0 then
                match ← RealFFI.processWait p.handle.pid with
                | some code => pure { p with state := .exited, exitCode := some code.toInt }
                | none => pure { p with state := .lost }
              else
                pure { p with state := .running, journal := Journal.append p.journal .stdout bs }
      | _ => pure p
  | _ => pure p

def drainAll (env : ProcEnv) : IO Unit := do
  let ps ← env.procsRef.get
  let ps' ← ps.mapM (drainProc env)
  env.procsRef.set ps'

def stateStr : Replay.ExecState → String
  | .starting => "starting" | .running => "running" | .exited => "exited" | .lost => "lost"

def runProcess (env : ProcEnv) (deviceId : String) (argv : List String)
    (cwd : String) : IO (Except String LiveProc) := do
  if argv.isEmpty then pure (.error "empty_argv")
  else do
    let now ← FFI.nowMs
    let reg ← env.regRef.get
    let seq := max 1 (max now (Replay.watermarkOf reg.watermarks "mcp" + 1))
    let plan : Prog.SpawnPlan := ⟨argv, cwd, [], none⟩
    let exec : ∀ {β : Type}, Prog.Op β → IO β := Exec.execOpIO env.stateDir
    match ← Prog.interpIO exec (Replay.startProg reg "mcp" seq plan) with
    | .error msg => pure (.error msg)
    | .ok (reg', h) => do
        env.regRef.set reg'
        let id := Replay.execIdOf "mcp" seq
        let cmd := String.intercalate " " argv
        let lp : LiveProc := ⟨id, deviceId, cmd, h, Journal.empty env.journalLimit env.hLim, .running, none⟩
        env.procsRef.modify (lp :: ·)
        pure (.ok lp)

def readStatusJson (env : ProcEnv) (execId : String) (cursor maxBytes : Nat) : IO (Option String) := do
  drainAll env
  let ps ← env.procsRef.get
  match ps.find? fun p => decide (p.id = execId) with
  | none => pure none
  | some p =>
      let rr := Journal.read p.journal cursor (max 1 maxBytes)
      let chunkVals := rr.chunks.map fun c =>
        let streamName := match c.stream with | .stdout => "stdout" | .stderr => "stderr"
        match String.fromUTF8? c.data with
        | some s => Json.Value.obj [("stream", .str streamName), ("encoding", .str "text"), ("data", .str s)]
        | none => Json.Value.obj [("stream", .str streamName), ("encoding", .str "base64"),
            ("data", .str (WebAuthn.encodeBase64Std c.data))]
      let ecVal := match p.exitCode with | none => Json.Value.null | some c => .num c
      let res := Json.Value.obj [
        ("id", .str p.id),
        ("deviceId", .str p.deviceId),
        ("state", .str (stateStr p.state)),
        ("exitCode", ecVal),
        ("chunks", .arr chunkVals),
        ("nextCursor", .num rr.nextCursor),
        ("more", .bool rr.more),
        ("truncatedBefore", .num rr.truncatedBefore) ]
      pure (some (Json.stringify (.obj [("jsonrpc", .str "2.0"), ("result", res)])))

def writeInput (env : ProcEnv) (execId : String) (data : String) (eof : Bool) : IO (Except String Unit) := do
  let ps ← env.procsRef.get
  match ps.find? fun p => decide (p.id = execId) with
  | none => pure (.error "unknown_process")
  | some p =>
      let exec : ∀ {β : Type}, Prog.Op β → IO β := Exec.execOpIO env.stateDir
      if !data.isEmpty then
        let ok ← Prog.interpIO exec (Prog.act (.writeStdin p.handle data.toUTF8))
        if !ok then return .error "write_failed"
      if eof then
        match p.handle.inFd with
        | some fd =>
            let _ ← Prog.interpIO exec (Prog.act (.closeFd fd))
            env.procsRef.modify fun xs => xs.map fun x =>
              if x.id = execId then { x with handle := { x.handle with inFd := none } } else x
        | none => pure ()
      pure (.ok ())

def cancelProc (env : ProcEnv) (execId sigName : String) : IO (Except String Unit) := do
  match Signal.parse? sigName with
  | none => pure (.error "invalid_signal")
  | some sig =>
      let ps ← env.procsRef.get
      match ps.find? fun p => decide (p.id = execId) with
      | none => pure (.error "unknown_process")
      | some p =>
          let exec : ∀ {β : Type}, Prog.Op β → IO β := Exec.execOpIO env.stateDir
          let ok ← Prog.interpIO exec (Prog.act (.signalTree p.handle sig))
          if ok then pure (.ok ()) else pure (.error "signal_failed")

def viewImage (env : ProcEnv) (relPath : String) : IO (Except String String) := do
  if relPath.isEmpty || relPath.startsWith "/" || relPath.toList.contains '\\' ||
     (relPath.splitOn "/").any (fun s => s == ".." || s == "." || s.isEmpty) then
    pure (.error "invalid_path")
  else
    try
      let bs ← IO.FS.readBinFile (env.assetsDir ++ "/" ++ relPath)
      let res := Json.Value.obj [
        ("path", .str relPath),
        ("bytes", .num bs.size),
        ("base64", .str (WebAuthn.encodeBase64Std bs)) ]
      pure (.ok (Json.stringify (.obj [("jsonrpc", .str "2.0"), ("result", res)])))
    catch _ => pure (.error "not_found")

end Rc.LiveMcp
