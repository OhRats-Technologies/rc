import Rc.FFI
import Rc.RealFFI
import Rc.Core
import Rc.Replay
import Rc.Journal
import Rc.Json
import Rc.Exec
import Rc.WebAuthn
import Std.Sync.Mutex

/-! # Rc.LiveMcp: Node-local managed process engine (owned processes)
Runs on Nodes/local CLI, never the hosted server for remote requests: owner+device
scoped procs, random `proc-` ids, separate stdout/stderr pipes into a bounded
`Rc.Journal`, replay claim persisted (`Exec.persistAtomic`) before spawn. -/
namespace Rc.LiveMcp

structure ProcOwner where
  userId : String
  clientId : String
  grantId : String
deriving DecidableEq

structure LiveProc where
  id : String
  deviceId : String
  owner : ProcOwner
  argv : List String
  pid : UInt32
  inFd : Option UInt32
  outFd : UInt32
  errFd : Option UInt32
  journal : Journal.Journal
  state : Replay.ExecState
  exitCode : Option Int
  signalName : Option String
  idemKey : Option String
  frameNonces : List String
deriving DecidableEq

structure ProcEnv where
  stateDir : String
  journalLimit : Nat
  hLim : 0 < journalLimit
  readChunk : Nat
  regRef : IO.Ref Replay.Registry
  procsRef : IO.Ref (List LiveProc)
  mu : Std.Mutex Unit

def ownsProc (p : LiveProc) (o : ProcOwner) (deviceId : String) : Bool :=
  decide (p.owner = o ∧ p.deviceId = deviceId)

def signalNameOf (code : Int) : String :=
  match code with | -2 => "INT" | -15 => "TERM" | -9 => "KILL" | _ => "TERM"

def stateStr : Replay.ExecState → String
  | .starting => "starting" | .running => "running"
  | .exited => "exited" | .lost => "lost"

def closeProcFds (p : LiveProc) : IO Unit := do
  if p.outFd != 0 then let _ ← RealFFI.fdClose p.outFd
  else pure ()
  match p.errFd with | some fd => let _ ← RealFFI.fdClose fd; pure () | none => pure ()
  match p.inFd with | some fd => let _ ← RealFFI.fdClose fd; pure () | none => pure ()

private def isTerminal (p : LiveProc) : Bool :=
  p.exitCode.isSome || p.signalName.isSome || p.state == .exited || p.state == .lost

private def drainFd (readChunk : Nat) (fd : UInt32) (s : Stream2) (j : Journal.Journal) :
    IO (Journal.Journal × Bool) := do
  match ← RealFFI.pollFd fd 0 with
  | some true =>
      match ← RealFFI.socketRead fd readChunk.toUInt32 with
      | some bs =>
          if bs.size == 0 then pure (j, false) else pure (Journal.append j s bs, true)
      | none => pure (j, false)
  | _ => pure (j, false)

private def drainBoth (env : ProcEnv) (p : LiveProc) : IO (LiveProc × Bool) := do
  let (j1, r1) ← if p.outFd == 0 then pure (p.journal, false)
    else drainFd env.readChunk p.outFd .stdout p.journal
  let (j2, r2) ← match p.errFd with
    | none => pure (j1, false) | some fd => drainFd env.readChunk fd .stderr j1
  pure ({ p with journal := j2 }, r1 || r2)

private def closeZero (p : LiveProc) : IO LiveProc := do
  closeProcFds p
  pure { p with outFd := 0, errFd := none, inFd := none, pid := 0 }

/-- Non-blocking drain; `processTryWait` reaps but does not close pipes, so fds
stay open until terminal and a drain round reads nothing, then close+zero. -/
def drainProc (env : ProcEnv) (p : LiveProc) : IO LiveProc := do
  if p.outFd == 0 && p.errFd.isNone then pure p
  else do
    let (p1, readAny) ← drainBoth env p
    if isTerminal p1 then
      if readAny then pure p1 else closeZero p1
    else do
      match ← RealFFI.processTryWait p.pid with
      | none => pure p1
      | some code => do
          let ci := code.toInt
          let p2 : LiveProc := if 0 ≤ ci then { p1 with state := .exited, exitCode := some ci }
            else { p1 with state := .exited, signalName := some (signalNameOf ci) }
          let (p3, read2) ← drainBoth env p2
          if read2 then pure p3 else closeZero p3

/-- Bounded retention: keep every non-terminal process plus the newest 100 terminal ones. -/
private def pruneTerminal (ps : List LiveProc) : List LiveProc :=
  let rec go (acc : List LiveProc) (termLeft : Nat) : List LiveProc → List LiveProc
    | [] => acc.reverse
    | p :: rest =>
        if isTerminal p then
          if termLeft == 0 then go acc 0 rest else go (p :: acc) (termLeft - 1) rest
        else go (p :: acc) termLeft rest
  go [] 100 ps

private def drainAllUnlocked (env : ProcEnv) : IO Unit := do
  let ps ← env.procsRef.get
  env.procsRef.set (pruneTerminal (← ps.mapM (drainProc env)))

def drainAll (env : ProcEnv) : IO Unit :=
  env.mu.atomically fun _ => drainAllUnlocked env

def runProcessOwned (env : ProcEnv) (owner : ProcOwner) (deviceId : String)
    (argv : List String) (cwd : String) (idemKey : Option String) : IO (Except String LiveProc) := do
  if argv.isEmpty then pure (.error "empty_argv")
  else if deviceId.isEmpty then pure (.error "empty_device_id")
  else env.mu.atomically fun _ => do
    let kNorm := idemKey.bind fun s => if s.isEmpty then none else some s
    let existing ←
      match kNorm with
      | none => pure none
      | some k => do
          let ps ← env.procsRef.get
          pure (ps.find? fun p => ownsProc p owner deviceId && p.idemKey == some k)
    match existing with
    | some p => pure (.ok p)
    | none => do
        let reg ← env.regRef.get
        let now ← FFI.nowMs
        let seq := max 1 (max now (Replay.watermarkOf reg.watermarks owner.grantId + 1))
        let execId := "proc-" ++ hexEncode (← FFI.freshBytes 16)
        let grantKey := hexEncode (FFI.sha256 owner.grantId.toUTF8)
        let persisted ← Exec.persistAtomic env.stateDir "replay" grantKey (Replay.encodeDelta owner.grantId seq)
        if !persisted then pure (.error "persist_failed")
        else do
          match ← RealFFI.osSpawn argv.toArray cwd #[] with
          | none => pure (.error "spawn_failed")
          | some pid => do
              match ← RealFFI.osStdoutFd pid with
              | none => do
                  let _ ← RealFFI.killGroup pid 9
                  pure (.error "spawn_failed")
              | some outFd => do
                  let errFd ← RealFFI.osStderrFd pid
                  let inFd ← RealFFI.osStdinFd pid
                  env.regRef.set { reg with watermarks := Replay.setWatermark reg.watermarks owner.grantId seq }
                  let lp : LiveProc := ⟨execId, deviceId, owner, argv, pid, inFd, outFd, errFd,
                    Journal.empty env.journalLimit env.hLim, .running, none, none, kNorm, []⟩
                  env.procsRef.modify fun xs => pruneTerminal (lp :: xs)
                  pure (.ok lp)

private def findOwned (env : ProcEnv) (o : ProcOwner) (deviceId procId : String) : IO (Option LiveProc) := do
  let ps ← env.procsRef.get
  pure (ps.find? fun p => ownsProc p o deviceId && decide (p.id = procId))

private def recordNonce (env : ProcEnv) (procId nonce : String) : IO Unit :=
  env.procsRef.modify fun xs => xs.map fun x =>
    if x.id = procId then { x with frameNonces := nonce :: x.frameNonces } else x

private def drainOneUnlocked (env : ProcEnv) (o : ProcOwner) (deviceId procId : String) : IO Bool := do
  let ps ← env.procsRef.get
  let mut done := true
  let mut out : List LiveProc := []
  for p in ps do
    if ownsProc p o deviceId && decide (p.id = procId) then
      let p' ← drainProc env p
      done := isTerminal p'
      out := p' :: out
    else out := p :: out
  env.procsRef.set out.reverse
  pure done

def waitForProc (env : ProcEnv) (o : ProcOwner) (deviceId procId : String)
    (waitMs : Nat) : IO Unit := do
  if waitMs == 0 then pure ()
  else do
    let start ← FFI.nowMs
    let rec loop (fuel : Nat) : IO Unit := do
      match fuel with
      | 0 => pure ()
      | f + 1 => do
          let done ← env.mu.atomically fun _ => drainOneUnlocked env o deviceId procId
          if done then pure ()
          else do
                let now ← FFI.nowMs
                if now - start ≥ waitMs then pure ()
                else do
                  let _ ← RealFFI.sleepMs 10
                  loop f
    loop (waitMs / 10 + 1)

def formatStatusObj (p : LiveProc) (cursor maxBytes : Nat) : Json.Value :=
  let rr := Journal.read p.journal cursor maxBytes
  let chunkVals := rr.chunks.map fun c =>
    let streamName := match c.stream with | .stdout => "stdout" | .stderr => "stderr"
    match String.fromUTF8? c.data with
    | some s => Json.Value.obj [("stream", .str streamName), ("cursor", .num c.lo),
        ("encoding", .str "text"), ("data", .str s)]
    | none => Json.Value.obj [("stream", .str streamName), ("cursor", .num c.lo),
        ("encoding", .str "base64"),
        ("data", .str (WebAuthn.encodeBase64Std c.data))]
  let base : List (String × Json.Value) := [("processId", .str p.id), ("deviceId", .str p.deviceId),
    ("status", .str (stateStr p.state)), ("chunks", .arr chunkVals), ("nextCursor", .num rr.nextCursor),
    ("outputPending", .bool rr.more), ("truncatedBeforeCursor", .num rr.truncatedBefore) ]
  let withExit := match p.exitCode with | none => base | some c => base ++ [("exitCode", .num c)]
  match p.signalName with | none => .obj withExit | some s => .obj (withExit ++ [("signal", .str s)])

def readStatusOwned (env : ProcEnv) (o : ProcOwner) (deviceId procId : String)
    (cursor maxBytes : Nat) : IO (Except String Json.Value) :=
  env.mu.atomically fun _ => do
    drainAllUnlocked env
    match ← findOwned env o deviceId procId with
    | none => pure (.error "unknown_process")
    | some p => pure (.ok (formatStatusObj p cursor maxBytes))

def writeInputOwned (env : ProcEnv) (o : ProcOwner) (deviceId procId : String)
    (data : ByteArray) (eof : Bool) (nonce : String) : IO (Except String Nat) :=
  env.mu.atomically fun _ => do
  match ← findOwned env o deviceId procId with
  | none => pure (.error "unknown_process")
  | some p => do
      if nonce.isEmpty || p.frameNonces.contains nonce then
        pure (.error "replayed_frame")
      else do
        recordNonce env procId nonce
        if data.size == 0 && !eof then pure (.error "empty_input")
        else if data.size != 0 && p.inFd.isNone then pure (.error "stdin_closed")
        else do
          let ok ←
            match p.inFd with
            | none => pure true
            | some fd =>
                if data.size == 0 then pure true else RealFFI.socketWrite fd data
          if !ok then pure (.error "write_failed")
          else do
            if eof then
              match p.inFd with
              | some fd => do
                  let _ ← RealFFI.fdClose fd
                  env.procsRef.modify fun xs => xs.map fun x =>
                    if x.id = procId then { x with inFd := none } else x
              | none => pure ()
            else pure ()
            pure (.ok data.size)

def cancelOwned (env : ProcEnv) (o : ProcOwner) (deviceId procId sigName nonce : String) :
    IO (Except String Unit) := do
  match Signal.parse? sigName with
  | none => pure (.error "invalid_signal")
  | some sig => env.mu.atomically fun _ => do
      match ← findOwned env o deviceId procId with
      | none => pure (.error "unknown_process")
      | some p => do
          if isTerminal p then pure (.error "process_finished")
          else if nonce.isEmpty || p.frameNonces.contains nonce then
            pure (.error "replayed_frame")
          else do
            recordNonce env procId nonce
            let ok ← RealFFI.killGroup p.pid sig.posixCode
            if ok then pure (.ok ()) else pure (.error "signal_failed")

theorem ownsProc_refl (p : LiveProc) :
    ownsProc p p.owner p.deviceId = true := by
  simp [ownsProc]

theorem ownsProc_wrong_user_false {p : LiveProc} {o : ProcOwner} {d : String}
    (h : p.owner.userId ≠ o.userId) : ownsProc p o d = false := by
  unfold ownsProc
  rw [decide_eq_false_iff_not]
  rintro ⟨h1, -⟩
  exact h (congrArg ProcOwner.userId h1)

theorem formatStatusObj_fields (p : LiveProc) (cursor maxBytes : Nat) :
    Json.getStr (formatStatusObj p cursor maxBytes) "processId" = some p.id ∧
    Json.getStr (formatStatusObj p cursor maxBytes) "deviceId" = some p.deviceId ∧
    Json.getStr (formatStatusObj p cursor maxBytes) "status" =
      some (stateStr p.state) := by
  cases h1 : p.exitCode <;> cases h2 : p.signalName <;>
    simp [formatStatusObj, h1, h2, Json.getStr, Json.lookup]

theorem signalNameOf_term : signalNameOf (-15) = "TERM" := rfl

end Rc.LiveMcp
