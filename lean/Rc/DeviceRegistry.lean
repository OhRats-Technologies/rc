import Rc.FFI
import Rc.Effects

/-!
Server-side device registry FSM: enrollment, presence, revocation
tombstones, RC Lock advances, rename. Host state only — token checks,
proof-of-possession, and HTTP mapping (401/404/410) are shim work.
No secret fields, by construction: `Device`/`Tombstone` are closed
structures whose only key material is public (`identityPub`,
`transportPub`, `lockHash`). No field can hold a Node private key or a
token, and transitions only update fields listed here.
Enroll semantics (defined here): valid token (param, consumed outside)
and non-tombstoned identity required. Fresh id inserts the candidate
(`revoked := false`, `lastSeen := now`). Existing id requires stored
workspace + identity (identity immutable on re-enroll; `transportPub`
and presence/metadata update) and the monotone lock guard
(`checkLockAdvance`, shared with `lockStateUpdate`): lower generation
is `staleLockState`, never an unconditional overwrite/rollback.
Heartbeat precedence: tombstoned identity → `revoked410` (checked
first); live matching device → `present`, `lastSeen := now`; otherwise
→ `unknownDevice`, distinct from `revoked410` so a generic 404 is never
read as authenticated revocation. A `revoked := true` row likewise
reports `revoked410`. Revoke is atomic in one successor state.
TODO proofs: reachable invariant over transition sequences (unique ids;
no live row with tombstoned identity; stored `revoked = false`), hence
membership/sequence forms of `lock_gen_monotone`. TODO (not here):
`State` serialization and `Effect` payloads for a composed `step`
(direct transitions are authoritative), identity uniqueness across ids,
token/PoP verification, `lockHash` preimage semantics (equality only).
-/
namespace Rc.DeviceRegistry
inductive Role where
  | viewer | operator | owner
deriving DecidableEq, Repr
def canRename : Role → Bool
  | .viewer => false | .operator => true | .owner => true
/-- Presence verdict from `heartbeat` (shim maps to 410 vs 404). -/
inductive Status where
  | present | unknownDevice | revoked410
deriving DecidableEq, Repr
inductive Rejection where
  | invalidToken | tombstonedIdentity | staleLockState | lockConflict
  | unknownDevice | revokedDevice | identityMismatch | workspaceMismatch
  | forbiddenRole | emptyName
deriving DecidableEq, Repr
/-- Device row: public keys + lock hash only, never secrets (docstring). -/
structure Device where
  id : String
  workspaceId : String
  identityPub : ByteArray
  transportPub : ByteArray
  name : String
  platform : String
  version : String
  capabilities : List String
  lockHash : String
  lockGen : Nat
  lastSeen : Rc.Time
  revoked : Bool
deriving DecidableEq
/-- Revoked-device tombstone; sole basis for a later `revoked410`. -/
structure Tombstone where
  identityPub : ByteArray
  revokedAt : Rc.Time
deriving DecidableEq
structure State where
  devices : List Device
  tombstones : List Tombstone
deriving DecidableEq

def findDevice (s : State) (id : String) : Option Device :=
  s.devices.find? fun d => decide (d.id = id)
def isTombstoned (s : State) (pub : ByteArray) : Bool :=
  s.tombstones.any fun t => decide (t.identityPub = pub)
theorem findDevice_id_eq {s : State} {id : String} {d : Device}
    (h : findDevice s id = some d) : d.id = id := by
  simpa [findDevice] using List.find?_some h
theorem isTombstoned_iff {s : State} {pub : ByteArray} :
    isTombstoned s pub = true ↔ ∃ t ∈ s.tombstones, t.identityPub = pub := by
  simp [isTombstoned]
theorem isTombstoned_false_iff {s : State} {pub : ByteArray} :
    isTombstoned s pub = false ↔ ∀ t ∈ s.tombstones, t.identityPub ≠ pub := by
  simp [isTombstoned]
/-- `false` tombstone check from a no-tombstone hypothesis (shorthand). -/
theorem not_tombstoned {s : State} {pub : ByteArray}
    (h : ¬ ∃ t ∈ s.tombstones, t.identityPub = pub) :
    isTombstoned s pub = false :=
  isTombstoned_false_iff.mpr fun t ht heq => h ⟨t, ht, heq⟩

def updateDevice (s : State) (id : String) (f : Device → Device) : State :=
  { s with devices := s.devices.map fun d => if d.id = id then f d else d }
theorem find?_map_updateId (l : List Device) (id : String) (f : Device → Device)
    (hf : ∀ d, (f d).id = d.id) :
    (l.map fun d => if d.id = id then f d else d).find? (fun d => decide (d.id = id)) =
      (l.find? fun d => decide (d.id = id)).map (fun d => if d.id = id then f d else d) := by
  induction l with
  | nil => rfl
  | cons a l ih =>
    by_cases ha : a.id = id
    · have hfa : (f a).id = id := by rw [hf a]; exact ha
      simp [ha, hfa]
    · simp [ha, ih]
theorem findDevice_updateDevice {s : State} {id : String} {f : Device → Device}
    (hf : ∀ d, (f d).id = d.id) :
    findDevice (updateDevice s id f) id =
      (findDevice s id).map (fun d => if d.id = id then f d else d) :=
  find?_map_updateId s.devices id f hf

/-! ### Lock guard + transitions -/
/-- Monotone lock advance: lower gen stale; equal gen + different hash
conflicts; greater gen, or equal gen/hash replay, accepted. -/
def checkLockAdvance (storedGen : Nat) (storedHash : String)
    (newGen : Nat) (newHash : String) : Except Rejection Unit :=
  if newGen < storedGen then .error .staleLockState
  else if newGen = storedGen ∧ newHash ≠ storedHash then .error .lockConflict
  else .ok ()
theorem checkLockAdvance_ok_gen_le {sg : Nat} {sh : String} {ng : Nat}
    {nh : String} {u : Unit} (h : checkLockAdvance sg sh ng nh = .ok u) :
    sg ≤ ng := by
  by_cases hlt : ng < sg
  · simp [checkLockAdvance, hlt] at h
  · omega
theorem checkLockAdvance_stale {sg : Nat} {sh : String} {ng : Nat} {nh : String}
    (h : ng < sg) : checkLockAdvance sg sh ng nh = .error .staleLockState := by
  simp [checkLockAdvance, h]
theorem checkLockAdvance_conflict {sg : Nat} {sh : String} {ng : Nat} {nh : String}
    (heq : ng = sg) (hne : nh ≠ sh) :
    checkLockAdvance sg sh ng nh = .error .lockConflict := by
  simp [checkLockAdvance, heq, hne]
/-- Re-enrolled row: candidate metadata/transport key/lock state, stored
id/workspace/identity preserved. -/
def reenrollRow (cand : Device) (now : Rc.Time) (d : Device) : Device :=
  { d with transportPub := cand.transportPub, name := cand.name, platform := cand.platform, version := cand.version, capabilities := cand.capabilities, lockHash := cand.lockHash, lockGen := cand.lockGen, lastSeen := now, revoked := false }
def enroll (s : State) (tokenValid : Bool) (now : Rc.Time) (cand : Device) :
    Except Rejection State :=
  if tokenValid = true then
    if isTombstoned s cand.identityPub = true then .error .tombstonedIdentity
    else match findDevice s cand.id with
      | none => .ok { s with devices := { cand with revoked := false, lastSeen := now } :: s.devices }
      | some stored =>
        if cand.workspaceId ≠ stored.workspaceId then .error .workspaceMismatch
        else if cand.identityPub ≠ stored.identityPub then .error .identityMismatch
        else if stored.revoked = true then .error .revokedDevice
        else match checkLockAdvance stored.lockGen stored.lockHash cand.lockGen cand.lockHash with
          | .error e => .error e
          | .ok _ => .ok (updateDevice s cand.id (reenrollRow cand now))
  else .error .invalidToken
def heartbeat (s : State) (now : Rc.Time) (id : String) (identityPub : ByteArray) :
    State × Status :=
  if isTombstoned s identityPub = true then (s, .revoked410)
  else match findDevice s id with
    | none => (s, .unknownDevice)
    | some d =>
      if d.identityPub = identityPub then
        if d.revoked = true then (s, .revoked410)
        else (updateDevice s id fun x => { x with lastSeen := now }, .present)
      else (s, .unknownDevice)
def revoke (s : State) (now : Rc.Time) (id : String) : Except Rejection State :=
  match findDevice s id with
  | none => .error .unknownDevice
  | some stored =>
    .ok { s with devices := s.devices.filter fun d => !(decide (d.id = id)), tombstones := if isTombstoned s stored.identityPub = true then s.tombstones else ⟨stored.identityPub, now⟩ :: s.tombstones }
def lockStateUpdate (s : State) (id : String) (newGen : Nat) (newHash : String) :
    Except Rejection State :=
  match findDevice s id with
  | none => .error .unknownDevice
  | some stored =>
    if stored.revoked = true then .error .revokedDevice
    else match checkLockAdvance stored.lockGen stored.lockHash newGen newHash with
      | .error e => .error e
      | .ok _ => .ok (updateDevice s id fun d => { d with lockGen := newGen, lockHash := newHash })
def rename (s : State) (role : Role) (id : String) (newName : String) :
    Except Rejection State :=
  if canRename role = false then .error .forbiddenRole
  else if newName = "" then .error .emptyName
  else match findDevice s id with
    | none => .error .unknownDevice
    | some stored =>
      if stored.revoked = true then .error .revokedDevice
      else .ok (updateDevice s id fun d => { d with name := newName })

/-! ### Theorems -/

/-- A tombstoned identity never re-enrolls, whatever the token outcome. -/
theorem revoked_stays_revoked {s : State} {cand : Device} {tokenValid : Bool} {now : Rc.Time}
    (h : ∃ t ∈ s.tombstones, t.identityPub = cand.identityPub) :
    ∀ s', enroll s tokenValid now cand ≠ .ok s' := by
  intro s' hok
  cases tokenValid with
  | false => simp [enroll] at hok
  | true =>
    have htomb : isTombstoned s cand.identityPub = true := isTombstoned_iff.mpr h
    simp [enroll, htomb] at hok
theorem heartbeat_tombstoned {s : State} {now : Rc.Time} {id : String} {pub : ByteArray}
    (h : ∃ t ∈ s.tombstones, t.identityPub = pub) :
    (heartbeat s now id pub).2 = .revoked410 ∧ (heartbeat s now id pub).2 ≠ .unknownDevice := by
  have htomb : isTombstoned s pub = true := isTombstoned_iff.mpr h
  constructor <;> simp [heartbeat, htomb]

/-- Unknown is distinct from revoked: no row + no tombstone ⇒ exactly
`unknownDevice`, never `revoked410`. -/
theorem unknown_distinct_from_revoked {s : State} {now : Rc.Time} {id : String} {pub : ByteArray}
    (hno : ∀ d ∈ s.devices, d.id ≠ id)
    (hnt : ¬ ∃ t ∈ s.tombstones, t.identityPub = pub) :
    (heartbeat s now id pub).2 = .unknownDevice ∧ (heartbeat s now id pub).2 ≠ .revoked410 := by
  have hfind : findDevice s id = none := by
    rw [findDevice, List.find?_eq_none]; intro d hd; simp [hno d hd]
  constructor <;> simp [heartbeat, not_tombstoned hnt, hfind]
theorem heartbeat_present {s : State} {now : Rc.Time} {id : String} {pub : ByteArray} {d : Device}
    (hfind : findDevice s id = some d) (hpub : d.identityPub = pub) (hrev : d.revoked = false)
    (hnt : ¬ ∃ t ∈ s.tombstones, t.identityPub = pub) :
    heartbeat s now id pub = (updateDevice s id fun x => { x with lastSeen := now }, .present) ∧
      findDevice (updateDevice s id fun x => { x with lastSeen := now }) id = some { d with lastSeen := now } := by
  refine ⟨by simp [heartbeat, not_tombstoned hnt, hfind, hpub, hrev], ?_⟩
  rw [findDevice_updateDevice (f := fun x => { x with lastSeen := now}) (fun x => rfl), hfind]
  simp [findDevice_id_eq hfind]

theorem revoke_removes_device_keeps_tombstone {s s' : State} {now : Rc.Time} {id : String} {stored : Device}
    (h : revoke s now id = .ok s') (hfind : findDevice s id = some stored)
    (hnt : ¬ ∃ t ∈ s.tombstones, t.identityPub = stored.identityPub) :
    (∀ d ∈ s'.devices, d.id ≠ id) ∧
      (∃ t ∈ s'.tombstones, t.identityPub = stored.identityPub ∧ t.revokedAt = now) ∧
      (∀ t ∈ s.tombstones, t ∈ s'.tombstones) ∧
      (∀ d ∈ s.devices, d.id ≠ id → d ∈ s'.devices) := by
  have hs' : s' = { s with devices := s.devices.filter fun d => !(decide (d.id = id)), tombstones := ⟨stored.identityPub, now⟩ :: s.tombstones } := by
    have hh := h; simp [revoke, hfind, not_tombstoned hnt] at hh; exact hh.symm
  rw [hs']
  refine ⟨?_, ⟨⟨stored.identityPub, now⟩, by simp, rfl, rfl⟩, ?_, ?_⟩
  · intro d hd; simpa using (List.mem_filter.mp hd).2
  · intro t ht; simp [ht]
  · intro d hd hid; simp [List.mem_filter, hd, hid]

/-- Stored lock generation never decreases under `lockStateUpdate`. -/
theorem lock_gen_monotone {s s' : State} {id : String} {newGen : Nat} {newHash : String} {stored updated : Device}
    (h : lockStateUpdate s id newGen newHash = .ok s')
    (hfind : findDevice s id = some stored) (hfind' : findDevice s' id = some updated) :
    stored.lockGen ≤ updated.lockGen ∧ updated.lockGen = newGen ∧ stored.lockGen ≤ newGen := by
  by_cases hrev : stored.revoked = true
  · simp [lockStateUpdate, hfind, hrev] at h
  · cases hcheck : checkLockAdvance stored.lockGen stored.lockHash newGen newHash with
    | error e => simp [lockStateUpdate, hfind, hrev, hcheck] at h
    | ok u =>
      have hle : stored.lockGen ≤ newGen := checkLockAdvance_ok_gen_le hcheck
      have hs' : s' = updateDevice s id (fun d => { d with lockGen := newGen, lockHash := newHash }) := by
        have hh := h; simp [lockStateUpdate, hfind, hrev, hcheck] at hh; exact hh.symm
      have hupd : updated = { stored with lockGen := newGen, lockHash := newHash } := by
        rw [hs', findDevice_updateDevice (f := fun d => { d with lockGen := newGen, lockHash := newHash}) (fun d => rfl), hfind] at hfind'
        simp [findDevice_id_eq hfind] at hfind'
        rw [hfind'.symm, findDevice_id_eq hfind]
      have hgen : updated.lockGen = newGen := by rw [hupd]
      exact ⟨by omega, hgen, hle⟩

/-- Re-enrollment: transport key/metadata update, workspace/identity
preserved, lock generation never decreases (anti-rollback). -/
theorem enroll_reenroll_updates {s s' : State} {tokenValid : Bool} {now : Rc.Time} {cand : Device} {stored updated : Device}
    (h : enroll s tokenValid now cand = .ok s')
    (hfind : findDevice s cand.id = some stored) (hfind' : findDevice s' cand.id = some updated) :
    updated.transportPub = cand.transportPub ∧ updated.identityPub = stored.identityPub ∧
      updated.workspaceId = stored.workspaceId ∧ updated.lockGen = cand.lockGen ∧
      stored.lockGen ≤ cand.lockGen := by
  by_cases htok : tokenValid = true
  · by_cases htomb : isTombstoned s cand.identityPub = true
    · simp [enroll, htok, htomb] at h
    · by_cases hws : cand.workspaceId = stored.workspaceId
      · by_cases hid : cand.identityPub = stored.identityPub
        · have htombS : ¬ isTombstoned s stored.identityPub = true := by rw [← hid]; exact htomb
          by_cases hrev : stored.revoked = true
          · simp [enroll, htok, htombS, hfind, hws, hid, hrev] at h
          · cases hcheck : checkLockAdvance stored.lockGen stored.lockHash cand.lockGen cand.lockHash with
            | error e => simp [enroll, htok, htombS, hfind, hws, hid, hrev, hcheck] at h
            | ok u =>
              have hle : stored.lockGen ≤ cand.lockGen := checkLockAdvance_ok_gen_le hcheck
              have hs' : s' = updateDevice s cand.id (reenrollRow cand now) := by
                have hh := h; simp [enroll, htok, htombS, hfind, hws, hid, hrev, hcheck] at hh; exact hh.symm
              have hupd : updated = reenrollRow cand now stored := by
                rw [hs', findDevice_updateDevice (f := reenrollRow cand now) (fun d => rfl), hfind] at hfind'
                simp [findDevice_id_eq hfind] at hfind'; exact hfind'.symm
              refine ⟨?_, ?_, ?_, ?_, hle⟩ <;> simp [hupd, reenrollRow]
        · simp [enroll, htok, htomb, hfind, hws, hid] at h
      · simp [enroll, htok, htomb, hfind, hws] at h
  · simp [enroll, htok] at h

theorem enroll_reenroll_stale_rejected {s : State} {cand : Device} {now : Rc.Time} {stored : Device}
    (hnt : ¬ ∃ t ∈ s.tombstones, t.identityPub = cand.identityPub)
    (hfind : findDevice s cand.id = some stored)
    (hws : cand.workspaceId = stored.workspaceId) (hid : cand.identityPub = stored.identityPub)
    (hrev : stored.revoked = false) (hlt : cand.lockGen < stored.lockGen) :
    enroll s true now cand = .error .staleLockState := by
  have htombS : isTombstoned s stored.identityPub = false := by
    rw [← hid]; exact not_tombstoned hnt
  simp [enroll, htombS, hfind, hws, hid, hrev, checkLockAdvance_stale hlt]

theorem rename_viewer_forbidden {s : State} {id : String} {newName : String} :
    rename s .viewer id newName = .error .forbiddenRole := by
  simp [rename, canRename]
end Rc.DeviceRegistry