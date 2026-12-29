import Rc.FFI
import Rc.RealFFI
import Rc.Core
import Rc.Prog
import Rc.Replay
import Rc.Lease
import Rc.Journal

/-!
# Rc.Exec: Unified `Prog` interpreter + gated exec + interactive daemon

Single execution engine shared by `rc run DEVICE -- ARGV...` and `rc run`
(daemon). Every spawn flows through `Prog.guardedSpawn` and `interpIO` over
`Rc.RealFFI` — zero bypassed shims, zero 1 MiB Bloom filter allocations.
-/
namespace Rc.Exec

def keySafe (k : String) : Bool :=
  !k.isEmpty && !(k.toList.contains '/') && !(k.toList.contains '\\')

/-- Durable atomic write: tmp → fsync → rename → fsync final → fsync dir. -/
def persistAtomic (stateDir bucket key : String) (payload : ByteArray) : IO Bool :=
  if !(keySafe bucket && keySafe key) then pure false
  else do
    let dst := s!"{stateDir}/{bucket}-{key}"
    let tmp := dst ++ ".tmp"
    try
      IO.FS.writeBinFile tmp payload
      let ok1 ← RealFFI.fsyncFile tmp
      let ok2 ← RealFFI.renameAtomic tmp dst
      let ok3 ← RealFFI.fsyncFile dst
      let ok4 ← RealFFI.fsyncDir stateDir
      pure (ok1 && ok2 && ok3 && ok4)
    catch _ => pure false

/-- Concrete `Prog.Op` interpreter backed by `Rc.RealFFI`. -/
def execOpIO (stateDir : String) : ∀ {β : Type}, Prog.Op β → IO β
  | _, .claimReplay execId delta => persistAtomic stateDir "replay" execId delta
  | _, .persistLock canonical gen => persistAtomic stateDir "lock" (toString gen) canonical
  | _, .spawn plan => do
      let envArr := (plan.env.map fun p => p.1 ++ "=" ++ p.2).toArray
      match plan.pty with
      | some (cols, rows) =>
          match ← RealFFI.osSpawnPty plan.argv.toArray plan.cwd envArr
              cols.toUInt32 rows.toUInt32 with
          | none => pure none
          | some pid =>
              match ← RealFFI.osPtyFd pid with
              | none => let _ ← RealFFI.killGroup pid 9; pure none
              | some fd => pure (some ⟨pid, fd, some fd, true⟩)
      | none =>
          match ← RealFFI.osSpawn plan.argv.toArray plan.cwd envArr with
          | none => pure none
          | some pid =>
              match ← RealFFI.osStdoutFd pid with
              | none => let _ ← RealFFI.killGroup pid 9; pure none
              | some outFd =>
                  let inFd ← RealFFI.osStdinFd pid
                  pure (some ⟨pid, outFd, inFd, false⟩)
  | _, .signalTree h sig => RealFFI.killGroup h.pid sig.posixCode
  | _, .killTree h => RealFFI.killGroup h.pid Signal.kill.posixCode
  | _, .writeStdin h bytes =>
      match h.inFd with
      | some fd => RealFFI.socketWrite fd bytes
      | none => pure false
  | _, .readOutput h maxBytes => RealFFI.socketRead h.outFd maxBytes.toUInt32
  | _, .ptyResize h cols rows => RealFFI.ptyResize h.pid cols.toUInt32 rows.toUInt32
  | _, .waitProc h => RealFFI.processWait h.pid
  | _, .closeFd fd => RealFFI.fdClose fd
  | _, .sendFrame _ _ => pure false
  | _, .closeConn _ => pure ()
  | _, .armTimer _ => pure ()
  | _, .eraseNode => pure ()
  | _, .logDiag bs => do
      try IO.eprintln ((String.fromUTF8? bs).getD (hexEncode bs)) catch _ => pure ()

def exitCodeToUInt32 (code : Int32) : UInt32 :=
  if 0 ≤ code then UInt32.ofNat code.toInt.toNat
  else UInt32.ofNat (128 + Int.natAbs code.toInt)

/-- Pump child stdout until EOF (`readChunk` supplied by caller). -/
partial def pumpStdout (exec : ∀ {β}, Prog.Op β → IO β) (h : Prog.ProcHandle)
    (readChunk : Nat) : IO Bool := do
  match ← Prog.interpIO exec (Prog.act (.readOutput h readChunk)) with
  | none => do
      try (← IO.getStdout).flush catch _ => pure ()
      pure true
  | some bs =>
      if bs.size == 0 then do
        try (← IO.getStdout).flush catch _ => pure ()
        pure true
      else do
        try (← IO.getStdout).write bs catch _ => return false
        pumpStdout exec h readChunk

/-- Run one command through `Replay.startProg` (causal claim-before-spawn). -/
def runOne (stateDir device : String) (argv : List String) (readChunk : Nat) : IO UInt32 := do
  let now ← FFI.nowMs
  let seq := max 1 now
  let plan : Prog.SpawnPlan := ⟨argv, "", [], none⟩
  let exec : ∀ {β : Type}, Prog.Op β → IO β := execOpIO stateDir
  let res ← Prog.interpIO exec (Replay.startProg Replay.Registry.empty s!"cli-{device}" seq plan)
  match res with
  | .error msg => do
      IO.eprintln s!"rc: {msg}"
      pure 1
  | .ok (_, h) => do
      match h.inFd with
      | some fd => let _ ← Prog.interpIO exec (Prog.act (.closeFd fd))
      | none => pure ()
      let ok ← pumpStdout exec h readChunk
      if !ok then do
        let _ ← Prog.interpIO exec (Prog.act (.killTree h))
        let _ ← Prog.interpIO exec (Prog.act (.waitProc h))
        pure 1
      else
        match ← Prog.interpIO exec (Prog.act (.waitProc h)) with
        | none => pure 1
        | some code => pure (exitCodeToUInt32 code)

/-- Interactive daemon entry over `Lease` + `Journal` + `Prog`. -/
structure DaemonEntry where
  execId : String
  handle : Prog.ProcHandle
  lease : Lease.Lease
  journal : Journal.Journal

def splitWords (s : String) : List String :=
  (s.replace "\r" "" |>.replace "\t" " " |>.splitOn " ").filter (!·.isEmpty)

def flattenJournal (j : Journal.Journal) : ByteArray :=
  j.chunks.foldl (fun acc c => acc ++ c.data) ByteArray.empty

partial def daemonLoop (stateDir : String) (pol : Lease.LeasePolicy)
    (journalLimit : Nat) (hLim : 0 < journalLimit) (readChunk : Nat)
    (ref : IO.Ref (List DaemonEntry)) : IO UInt32 := do
  let exec : ∀ {β : Type}, Prog.Op β → IO β := execOpIO stateDir
  let stdin ← IO.getStdin
  let line ← stdin.getLine
  if line.isEmpty then do
    for e in ← ref.get do
      if Lease.isActive e.lease then
        let _ ← Prog.interpIO exec (Prog.act (.killTree e.handle))
        let _ ← Prog.interpIO exec (Prog.act (.waitProc e.handle))
    pure 0
  else
    let now : MonoMs := ⟨← FFI.nowMs⟩
    let words := splitWords (line.replace "\n" "")
    match words with
    | [] => daemonLoop stateDir pol journalLimit hLim readChunk ref
    | ["quit"] => do
        for e in ← ref.get do
          if Lease.isActive e.lease then
            let _ ← Prog.interpIO exec (Prog.act (.killTree e.handle))
            let _ ← Prog.interpIO exec (Prog.act (.waitProc e.handle))
        pure 0
    | ["ping"] => do
        IO.println "pong"
        daemonLoop stateDir pol journalLimit hLim readChunk ref
    | ["status"] => do
        let active := (← ref.get).filter fun e => Lease.isActive e.lease
        if active.isEmpty then IO.println "running none"
        else for e in active do IO.println s!"running {e.execId} {e.handle.pid}"
        daemonLoop stateDir pol journalLimit hLim readChunk ref
    | "start" :: id :: argv =>
        if argv.isEmpty then do
          IO.println "error missing-arg"
          daemonLoop stateDir pol journalLimit hLim readChunk ref
        else do
          let plan : Prog.SpawnPlan := ⟨argv, stateDir, [], none⟩
          let seq := max 1 now.ms
          let r ← Prog.interpIO exec (Replay.startProg Replay.Registry.empty s!"daemon-{id}" seq plan)
          match r with
          | .error _ => IO.println "error spawn-failed"
          | .ok (_, h) => do
              let lease := Lease.create pol now .managed
              ref.modify (· ++ [⟨id, h, lease, Journal.empty journalLimit hLim⟩])
              IO.println s!"started {id} {h.pid}"
          daemonLoop stateDir pol journalLimit hLim readChunk ref
    | ["stop", id] => do
        let entries ← ref.get
        match entries.find? fun e => e.execId == id with
        | none => IO.println "error unknown-exec"
        | some e => do
            let _ ← Prog.interpIO exec (Prog.act (.signalTree e.handle .term))
            ref.set (entries.map fun x =>
              if x.execId == id then { x with lease := Lease.terminate pol x.lease now } else x)
            IO.println s!"stopping {id}"
        daemonLoop stateDir pol journalLimit hLim readChunk ref
    | ["output", id] => do
        let entries ← ref.get
        match entries.find? fun e => e.execId == id with
        | none => IO.println "error unknown-exec"
        | some e => do
            let bs := flattenJournal e.journal
            IO.println s!"output {id} {bs.size}"
            IO.println ((String.fromUTF8? bs).getD (hexEncode bs))
            IO.println s!"output-end {id}"
        daemonLoop stateDir pol journalLimit hLim readChunk ref
    | _ => do
        IO.println "error unknown-command"
        daemonLoop stateDir pol journalLimit hLim readChunk ref

end Rc.Exec
