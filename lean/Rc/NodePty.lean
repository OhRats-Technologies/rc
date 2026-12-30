import Rc.RealFFI
import Rc.Core
import Rc.FFI
import Rc.Json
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


end Rc.NodePty
