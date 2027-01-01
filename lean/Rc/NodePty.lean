import Rc.RealFFI
import Rc.Core
import Rc.FFI
import Rc.Json
import Rc.WsRelay
import Rc.GrantWire
import Rc.Lock
import Rc.Permit
import Rc.Enrollment

/-! # Rc.NodePty: Node-local PTY ownership + grant revalidation
Single-owner PTY per Node; the stored control grant is re-verified against the
current local RC Lock on every use, and revoked grants kill the PTY. -/
namespace Rc.NodePty

abbrev LockRef := IO.Ref (Option (Lock.ValidSnapshot × String × String × Nat))

structure ActivePty where
  pid : UInt32
  fd : UInt32
  ownerUser : String

def closePty (p : ActivePty) : IO Unit := do
  let _ ← RealFFI.killGroup p.pid 9
  let _ ← RealFFI.processTryWait p.pid
  let _ ← RealFFI.fdClose p.fd
  pure ()

def spawnShellPty (ownerUser : String) : IO (Option ActivePty) := do
  let shell := (← IO.getEnv "SHELL").getD "/bin/sh"
  let sh := if shell.isEmpty then "/bin/sh" else shell
  match ← RealFFI.osSpawnPty #[sh] "" #["TERM=xterm-256color"] 80 24 with
  | none => pure none
  | some pid =>
      match ← RealFFI.osPtyFd pid with
      | none => let _ ← RealFFI.killGroup pid 9; let _ ← RealFFI.processWait pid; pure none
      | some fd => pure (some ⟨pid, fd, ownerUser⟩)

def ensurePtyFor (ptyRef : IO.Ref (Option ActivePty)) (uid : String) : IO (Option ActivePty) := do
  match ← ptyRef.get with
  | some p => if p.ownerUser == uid then pure (some p) else pure none
  | none => let p? ← spawnShellPty uid; ptyRef.set p?; pure p?

abbrev PtyGrantRef := IO.Ref (Option (Permit.ControlGrant × ByteArray))

def handleTermGrant (e : Enrollment.Entry) (lockRef : LockRef) (ptyGrantRef : PtyGrantRef)
    (clk : Permit.ClockPolicy) (j : Json.Value) : IO Unit := do
  let now : WallMs := ⟨← FFI.nowMs⟩
  match ← lockRef.get, (Json.lookup j "grant").bind GrantWire.decControlGrant,
        (Json.getStr j "sig").bind GrantWire.hexDecode with
  | some (vs, _, _, _), some grant, some sig =>
      if Permit.verifyControl clk now vs.val grant sig Cap.mcpTerminal &&
         decide (e.deviceId ∈ vs.val.devices) then
        ptyGrantRef.set (some (grant, sig))
      else pure ()
  | _, _, _ => pure ()

/-- Re-verify the stored PTY grant against the current local lock; on failure
clear grant state and kill the PTY. Returns the grant when still valid. -/
def revalidatePty (e : Enrollment.Entry) (lockRef : LockRef) (ptyRef : IO.Ref (Option ActivePty))
    (ptyGrantRef : PtyGrantRef) (clk : Permit.ClockPolicy) : IO (Option Permit.ControlGrant) := do
  let now : WallMs := ⟨← FFI.nowMs⟩
  match ← ptyGrantRef.get, ← lockRef.get with
  | some (grant, sig), some (vs, _, _, _) =>
      if Permit.verifyControl clk now vs.val grant sig Cap.mcpTerminal &&
         decide (e.deviceId ∈ vs.val.devices) then
        pure (some grant)
      else do
        ptyGrantRef.set none
        match ← ptyRef.get with
        | some p => closePty p
        | none => pure ()
        ptyRef.set none
        pure none
  | _, _ => pure none


/-- Outbound WebSocket frame queue owned by the single `NodeAgent.bridgeLoop`
TLS thread, so background worker tasks never touch OpenSSL `SSL*` concurrently.
Frames are PREPENDED (O(1)) and reversed once in `drain` to restore FIFO
order — the previous `· ++ [bs]` append was O(K) per enqueue, quadratic under
bursts of concurrent MCP clients. -/
structure TxQueue where
  frames : IO.Ref (List ByteArray)
  inFlight : IO.Ref Nat

def TxQueue.init : IO TxQueue := do
  pure ⟨← IO.mkRef [], ← IO.mkRef 0⟩

def TxQueue.enqueueText (q : TxQueue) (txt : String) : IO Unit :=
  q.frames.modify (txt.toUTF8 :: ·)

def TxQueue.drain (q : TxQueue) : IO (List ByteArray) :=
  q.frames.modifyGet fun xs => (xs.reverse, [])

def TxQueue.spawnWorker (q : TxQueue) (act : IO Unit) : IO Unit := do
  q.inFlight.modify (· + 1)
  let _ ← IO.asTask (prio := .dedicated) do
    try act finally q.inFlight.modify (· - 1)
  pure ()

def sendJson (tx : TxQueue) (v : Json.Value) : IO Unit :=
  tx.enqueueText (Json.stringify v)

def replyErr (tx : TxQueue) (typ reqId err : String) : IO Unit :=
  sendJson tx (.obj [("type", .str typ), ("reqId", .str reqId), ("error", .str err)])

def replyResult (tx : TxQueue) (typ reqId : String) (result : Json.Value) : IO Unit :=
  sendJson tx (.obj [("type", .str typ), ("reqId", .str reqId), ("result", result)])


/-- Effective server pin: the durably pinned key, or — only when storage had
none — the frame-carried key from the configured server (TOFU, persisted via
`pinUplinkServerKey`, which never overwrites). `none` = no usable pin. -/
def effectiveServerPin (e : Enrollment.Entry) (j : Json.Value) : IO (Option ByteArray) := do
  if e.serverPubkeyHex.isEmpty then
    match (Json.getStr j "serverPubkey").bind GrantWire.hexDecode with
    | some pk =>
        if pk.size == 32 then do
          let _ ← Enrollment.pinUplinkServerKey e.url e.deviceId (hexEncode pk)
          pure (some pk)
        else pure none
    | none => pure none
  else match GrantWire.hexDecode e.serverPubkeyHex with
    | some pk => pure (if pk.size == 32 then some pk else none)
    | none => pure none


end Rc.NodePty
