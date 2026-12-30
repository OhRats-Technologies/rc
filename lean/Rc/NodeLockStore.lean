import Rc.FFI
import Rc.RealFFI
import Rc.Core
import Rc.Json
import Rc.Lock
import Rc.LockChain
import Rc.LockWire

/-!
# Rc.NodeLockStore: Persistent Node-local RC Lock with server-signed sync

- Lock state lives per uplink at `<config>/lock-<deviceId>.json` (0600, atomic).
- A `lock.sync` chain is accepted only with a valid signature from the PINNED
  server Ed25519 key (pinned at enrollment, never overwritten) over the head
  snapshot hash + generation. Without a pin, sync frames are ignored.
- Continuity: a local lock is never replaced — sync applies only the missing
  signed transitions (`drop localGen`) via `Lock.applyTransition`, or TOFU-
  initializes from gen-0 when no local lock exists.
-/
namespace Rc.NodeLockStore

def syncPayload (origin rpId : String) (head : Lock.Snapshot) (gen : Nat) : ByteArray :=
  encodeTagged "rc-lock-sync-v1"
    [origin.toUTF8, rpId.toUTF8, Lock.hash head, encodeNat gen]

def verifySyncSig (serverPub : ByteArray) (origin rpId : String)
    (head : Lock.Snapshot) (gen : Nat) (sig : ByteArray) : Bool :=
  serverPub.size = 32 && FFI.ed25519Verify serverPub (syncPayload origin rpId head gen) sig

def safeDeviceId (d : String) : Bool :=
  !d.isEmpty && d.toList.all (fun c =>
    decide ('0' ≤ c ∧ c ≤ '9') || decide ('A' ≤ c ∧ c ≤ 'Z') ||
    decide ('a' ≤ c ∧ c ≤ 'z') || c == '-' || c == '_')

def lockPath (configDir deviceId : String) : Option String :=
  if safeDeviceId deviceId then some (configDir ++ "/lock-" ++ deviceId ++ ".json") else none

def encPersisted (vs : Lock.ValidSnapshot) (origin rpId : String) (gen : Nat) : Json.Value :=
  .obj [("snap", LockWire.encSnapshot vs.val), ("origin", .str origin),
        ("rpId", .str rpId), ("gen", .num (gen : Int))]

def loadLock (path : String) : IO (Option (Lock.ValidSnapshot × String × String × Nat)) := do
  try
    let raw ← IO.FS.readFile path
    match Json.parse raw with
    | none => pure none
    | some j => pure (LockWire.decodePersistedLock j)
  catch _ => pure none

def saveLock (path : String) (vs : Lock.ValidSnapshot) (origin rpId : String) (gen : Nat) : IO Bool := do
  let suffix := hexEncode (← FFI.freshBytes 8)
  let bytes := (Json.stringify (encPersisted vs origin rpId gen)).toUTF8
  RealFFI.writeAtomicMode path bytes 0o600 suffix

def applySync (cur : Option (Lock.ValidSnapshot × String × String × Nat))
    (chain : LockChain.WorkspaceChain) (selfDevice expectedWs : String) (serverPub : ByteArray) (sig : ByteArray) :
    Except String (Lock.ValidSnapshot × String × String × Nat) :=
  let headState := LockChain.chainHead chain
  match headState with
  | .locked headVs _hOrigin _hRpId gen =>
      if !verifySyncSig serverPub chain.origin chain.rpId headVs.val gen sig then
        .error "lock_sync_bad_signature"
      else
        match cur with
        | none =>
            if !expectedWs.isEmpty && chain.workspaceId ≠ expectedWs then
              .error "lock_sync_workspace_mismatch"
            else match Lock.initializeLock selfDevice .missing chain.initial chain.origin chain.rpId with
            | .error e => .error (toString (repr e))
            | .ok start =>
                match LockChain.foldTransitions start chain.transitions with
                | .locked vs o r g =>
                    if Lock.hash vs.val == Lock.hash headVs.val && g == gen then .ok (vs, o, r, g)
                    else .error "lock_sync_head_mismatch"
                | _ => .error "lock_sync_fold_failed"
        | some (localVs, lOrigin, lRpId, localGen) =>
            if chain.origin ≠ lOrigin || chain.rpId ≠ lRpId then .error "lock_sync_origin_mismatch"
            else if chain.workspaceId ≠ localVs.val.workspaceId then .error "lock_sync_workspace_mismatch"
            else
              let start : Lock.LockState := .locked localVs lOrigin lRpId localGen
              match LockChain.foldTransitions start (chain.transitions.drop localGen) with
              | .locked vs o r g =>
                  if Lock.hash vs.val == Lock.hash headVs.val && g == gen then .ok (vs, o, r, g)
                  else .error "lock_sync_head_mismatch"
              | _ => .error "lock_sync_fold_failed"
  | _ => .error "lock_sync_invalid_chain"

#guard safeDeviceId "dev-abc123"
#guard !safeDeviceId "../etc/passwd"
#guard !safeDeviceId ""

end Rc.NodeLockStore
