/-!
# Rc.TerminalGate: Typestate gate making offline-device terminals unrepresentable

Replaces boolean `online : Bool` checks with a phase-indexed `DevicePresence`
sum type and a proof-carrying `ConnectedNode` witness. `LiveBridge.handleTerminalWs`
accepts ONLY a `ConnectedNode`, making it a compile-time error to open a terminal
for an offline device or fall back to a server-local shell.
-/
namespace Rc.TerminalGate

inductive DevicePresence where
  | offline
  | online (nodeFd : UInt32)
deriving DecidableEq, Repr

/-- Proof-carrying handle to a live connected Node socket.
Cannot be constructed for an offline device. -/
structure ConnectedNode where
  deviceId : String
  nodeFd : UInt32
  presence : DevicePresence
  hOnline : presence = .online nodeFd
deriving DecidableEq

inductive TerminalGateResult where
  | rejectedOffline
  | attached (node : ConnectedNode)
deriving DecidableEq

def openGate (deviceId : String) : (p : DevicePresence) → TerminalGateResult
  | .offline => .rejectedOffline
  | .online fd => .attached ⟨deviceId, fd, .online fd, rfl⟩

/-- Typestate guarantee: an offline device can NEVER attach a terminal. -/
theorem offline_never_attaches (devId : String) :
    openGate devId .offline = .rejectedOffline := rfl

/-- Soundness: any `attached` witness carries a live `nodeFd` from an `.online` presence. -/
theorem attached_implies_online {devId : String} {p : DevicePresence} {n : ConnectedNode}
    (h : openGate devId p = .attached n) : p = .online n.nodeFd := by
  cases p with
  | offline => simp [openGate] at h
  | online fd =>
      simp only [openGate, TerminalGateResult.attached.injEq] at h
      subst h
      rfl

end Rc.TerminalGate
