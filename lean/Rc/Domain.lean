import Rc.Core
import Rc.Replay
import Rc.Journal

/-!
# Rc.Domain: Multi-user `User → Workspace → Device → Process` model

- Every workspace has at least one Owner (`removeMember` refuses removing the last owner).
- Device deletion persists a `Tombstone` before deleting the device row so offline
  Nodes receive `410 Gone` on reconnect while unknown device IDs receive `404`.
- Account deletion removes owned workspaces, cascades out of shared workspaces,
  and preserves surviving historical attribution as `"Deleted account"`.
-/
namespace Rc.Domain

structure Workspace where
  id : String
  name : String
  personal : Bool
  members : List (String × Cap)
deriving DecidableEq, Repr

structure Device where
  id : String
  workspaceId : String
  name : String
  platform : String
  pubkeyEd25519 : ByteArray
  lockGen : Nat
  version : String
deriving DecidableEq

structure Tombstone where
  deviceId : String
  pubkeyEd25519 : ByteArray
deriving DecidableEq

structure ProcessRow where
  id : String
  deviceId : String
  ownerUser : String
  command : String
  state : Replay.ExecState
  exitCode : Option Int
  journal : Journal.Journal
deriving DecidableEq

structure DomainState where
  workspaces : List Workspace
  devices : List Device
  tombstones : List Tombstone
  processes : List ProcessRow
  replay : Replay.Registry
deriving DecidableEq

def DomainState.empty : DomainState :=
  ⟨[], [], [], [], Replay.Registry.empty⟩

def roleIn (ws : Workspace) (userId : String) : Option Cap :=
  (ws.members.find? fun m => decide (m.1 = userId)).map Prod.snd

def isOwnerIn (ws : Workspace) (userId : String) : Bool :=
  match roleIn ws userId with
  | some c => Cap.leB Cap.owner c
  | none => false

def ownerCount (ws : Workspace) : Nat :=
  (ws.members.filter fun m => Cap.leB Cap.owner m.2).length

def createWorkspace (st : DomainState) (wsId name ownerId : String) (personal : Bool) :
    Except String DomainState :=
  if wsId.isEmpty || name.isEmpty || ownerId.isEmpty then .error "invalid_workspace"
  else if st.workspaces.any fun w => decide (w.id = wsId) then .error "duplicate_workspace"
  else
    let ws : Workspace := ⟨wsId, name, personal, [(ownerId, Cap.owner)]⟩
    .ok { st with workspaces := ws :: st.workspaces }

/-- Remove a member; refuses if that would leave the workspace with zero Owners. -/
def removeMember (ws : Workspace) (userId : String) : Except String Workspace :=
  let next := ws.members.filter fun m => decide (m.1 ≠ userId)
  let nextOwners := (next.filter fun m => Cap.leB Cap.owner m.2).length
  if nextOwners = 0 then .error "last_owner_protected"
  else .ok { ws with members := next }

def findWorkspace (st : DomainState) (wsId : String) : Option Workspace :=
  st.workspaces.find? fun w => decide (w.id = wsId)

def findDevice (st : DomainState) (devId : String) : Option Device :=
  st.devices.find? fun d => decide (d.id = devId)

def enrollDevice (st : DomainState) (actor : String) (d : Device) :
    Except String DomainState :=
  match findWorkspace st d.workspaceId with
  | none => .error "workspace_not_found"
  | some ws =>
      match roleIn ws actor with
      | none => .error "not_a_member"
      | some cap =>
          if !Cap.leB Cap.operator cap then .error "insufficient_role"
          else if st.devices.any fun x => decide (x.id = d.id) then .error "duplicate_device"
          else .ok { st with devices := d :: st.devices }

/-- Owner-only device deletion: persists revocation tombstone BEFORE removing row. -/
def deleteDevice (st : DomainState) (actor devId : String) :
    Except String DomainState :=
  match findDevice st devId with
  | none => .error "device_not_found"
  | some d =>
      match findWorkspace st d.workspaceId with
      | none => .error "workspace_not_found"
      | some ws =>
          if !isOwnerIn ws actor then .error "owner_required"
          else
            let tomb : Tombstone := ⟨d.id, d.pubkeyEd25519⟩
            .ok { st with
              tombstones := tomb :: st.tombstones
              devices := st.devices.filter fun x => decide (x.id ≠ devId) }

def renameWorkspace (st : DomainState) (actor wsId newName : String) :
    Except String DomainState :=
  if newName.isEmpty then .error "invalid_name"
  else match findWorkspace st wsId with
  | none => .error "workspace_not_found"
  | some ws =>
      if !isOwnerIn ws actor then .error "owner_required"
      else .ok { st with workspaces := st.workspaces.map fun w =>
        if w.id = wsId then { w with name := newName } else w }

def deleteWorkspace (st : DomainState) (actor wsId : String) :
    Except String DomainState :=
  match findWorkspace st wsId with
  | none => .error "workspace_not_found"
  | some ws =>
      if !isOwnerIn ws actor then .error "owner_required"
      else
        let removedDevs := st.devices.filter fun d => decide (d.workspaceId = wsId)
        let newTombs := removedDevs.map fun d => ⟨d.id, d.pubkeyEd25519⟩
        .ok { st with
          workspaces := st.workspaces.filter fun w => decide (w.id ≠ wsId)
          devices := st.devices.filter fun d => decide (d.workspaceId ≠ wsId)
          tombstones := newTombs ++ st.tombstones }

def renameDevice (st : DomainState) (actor devId newName : String) :
    Except String DomainState :=
  if newName.isEmpty then .error "invalid_name"
  else match findDevice st devId with
  | none => .error "device_not_found"
  | some d =>
      match findWorkspace st d.workspaceId with
      | none => .error "workspace_not_found"
      | some ws =>
          match roleIn ws actor with
          | some cap =>
              if !Cap.leB Cap.operator cap then .error "insufficient_role"
              else .ok { st with devices := st.devices.map fun x =>
                if x.id = devId then { x with name := newName } else x }
          | none => .error "not_a_member"

def upsertMember (st : DomainState) (actor wsId targetUser : String) (role : Cap) :
    Except String DomainState :=
  if targetUser.isEmpty then .error "invalid_user"
  else match findWorkspace st wsId with
  | none => .error "workspace_not_found"
  | some ws =>
      if !isOwnerIn ws actor then .error "owner_required"
      else
        let rest := ws.members.filter fun m => decide (m.1 ≠ targetUser)
        let ws' := { ws with members := (targetUser, role) :: rest }
        .ok { st with workspaces := st.workspaces.map fun w => if w.id = wsId then ws' else w }

def removeMemberFromWs (st : DomainState) (actor wsId targetUser : String) :
    Except String DomainState :=
  match findWorkspace st wsId with
  | none => .error "workspace_not_found"
  | some ws =>
      if !isOwnerIn ws actor && actor ≠ targetUser then .error "owner_required"
      else match removeMember ws targetUser with
      | .error e => .error e
      | .ok ws' => .ok { st with workspaces := st.workspaces.map fun w => if w.id = wsId then ws' else w }

/-- Node heartbeat status: `200` enrolled, `410` tombstoned, `404` unknown. -/
inductive HeartbeatVerdict where
  | ok (d : Device)
  | revoked410 (t : Tombstone)
  | unknown404
deriving DecidableEq

def checkHeartbeat (st : DomainState) (devId : String) : HeartbeatVerdict :=
  match findDevice st devId with
  | some d => .ok d
  | none =>
      match st.tombstones.find? fun t => decide (t.deviceId = devId) with
      | some t => .revoked410 t
      | none => .unknown404

/-- Account deletion cascade: deletes workspaces owned by `userId`, removes
membership from shared workspaces, preserves process attribution as `"Deleted account"`. -/
def deleteAccount (st : DomainState) (userId : String) : DomainState :=
  let removedWsIds := (st.workspaces.filter fun w => isOwnerIn w userId).map Workspace.id
  let keptWs := (st.workspaces.filter fun w => !isOwnerIn w userId).map fun w =>
    { w with members := w.members.filter fun m => decide (m.1 ≠ userId) }
  let removedDevs := st.devices.filter fun d => removedWsIds.contains d.workspaceId
  let newTombs := removedDevs.map fun d => ⟨d.id, d.pubkeyEd25519⟩
  let keptDevs := st.devices.filter fun d => !removedWsIds.contains d.workspaceId
  let updatedProcs := st.processes.map fun p =>
    if p.ownerUser = userId then { p with ownerUser := "Deleted account" } else p
  { st with
    workspaces := keptWs
    devices := keptDevs
    tombstones := newTombs ++ st.tombstones
    processes := updatedProcs }

def devicesForUser (st : DomainState) (userId : String) : List Device :=
  let wsIds := (st.workspaces.filter fun w => (roleIn w userId).isSome).map Workspace.id
  st.devices.filter fun d => wsIds.contains d.workspaceId

/-- Pure capability gate on a device's workspace role (`Cap.leB req roleCap`). -/
def hasDeviceCap (st : DomainState) (uid devId : String) (req : Cap) : Bool :=
  match findDevice st devId with
  | none => false
  | some d =>
      match findWorkspace st d.workspaceId with
      | none => false
      | some ws => (roleIn ws uid).any fun c => Cap.leB req c

def isOwnerOfDevice (st : DomainState) (uid devId : String) : Bool :=
  hasDeviceCap st uid devId Cap.owner

theorem hasDeviceCap_sound {st : DomainState} {uid devId : String} {req : Cap}
    (h : hasDeviceCap st uid devId req = true) :
    ∃ d ws c, findDevice st devId = some d ∧ findWorkspace st d.workspaceId = some ws ∧
      roleIn ws uid = some c ∧ Cap.leB req c = true := by
  unfold hasDeviceCap at h
  cases hd : findDevice st devId with
  | none => simp [hd] at h
  | some d =>
      cases hw : findWorkspace st d.workspaceId with
      | none => simp [hd, hw] at h
      | some ws =>
          cases hr : roleIn ws uid with
          | none => simp [hd, hw, hr] at h
          | some c =>
              simp only [hd, hw, hr, Option.any_some] at h
              exact ⟨d, ws, c, by simp, by simp [hw], by simp [hr], h⟩

/-! ### Theorems -/

theorem removeMember_preserves_owner {ws ws' : Workspace} {u : String}
    (h : removeMember ws u = .ok ws') : 0 < ownerCount ws' := by
  simp only [removeMember] at h
  split at h
  · cases h
  · rename_i hne
    injection h with heq; subst heq
    exact Nat.pos_of_ne_zero hne

theorem deleteDevice_creates_tombstone {st st' : DomainState} {actor devId : String}
    (h : deleteDevice st actor devId = .ok st') :
    ∃ t ∈ st'.tombstones, t.deviceId = devId := by
  unfold deleteDevice at h
  cases hd : findDevice st devId with
  | none => simp [hd] at h
  | some d =>
    simp only [hd] at h
    cases hw : findWorkspace st d.workspaceId with
    | none => simp [hw] at h
    | some ws =>
      simp only [hw] at h
      split at h
      · cases h
      · injection h with heq; subst heq
        have hid : d.id = devId := by
          unfold findDevice at hd
          have hpred := List.find?_some hd
          exact of_decide_eq_true hpred
        exact ⟨⟨d.id, d.pubkeyEd25519⟩, List.mem_cons_self, hid⟩

theorem unknown_device_returns_404 {st : DomainState} {devId : String}
    (hdev : findDevice st devId = none)
    (htomb : ∀ t ∈ st.tombstones, t.deviceId ≠ devId) :
    checkHeartbeat st devId = .unknown404 := by
  unfold checkHeartbeat
  rw [hdev]
  have hf : (st.tombstones.find? fun t => decide (t.deviceId = devId)) = none := by
    rw [List.find?_eq_none]
    intro t ht
    simp [htomb t ht]
  simp [hf]

end Rc.Domain
