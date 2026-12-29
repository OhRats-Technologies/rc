import Rc.FFI
import Rc.Effects

/-!
Workspace membership FSM (server-side, single workspace): total pure
transitions `Except Reject State` over one workspace's members/invites.
Bug fixed vs the deferred-transaction design: demoting/removing the last
owner could commit a workspace with zero owners. Here that is a proved
precondition — `memberSetRole`/`memberRemove` reject `.lastOwner` when
the target is an owner and `countOwners ≤ 1`, and `last_owner_preserved`
proves any successful demote/remove/leave from an owned state still has
an owner. `workspaceDelete` (owner-only, cascade) is the only transition
reaching zero owners; it marks the workspace deleted, and every
transition rejects a deleted workspace. Invite acceptance is by token
hash (`Rc.FFI.sha256 tokenBytes`); `kind` is carried, not gating.
`setRole`/`removeUser` rewrite only the first entry per user (matching
`roleOf`), keeping owner-count lemmas exact under duplicate entries.
TODO proofs: none. TODO (unification): persist effect on `.ok`; enforce
unique member users; personal-workspace policy.
-/
namespace Rc.WorkspaceMembership
/-- Member role; lattice viewer < operator < owner (see `rank`). -/
inductive Role where | viewer | operator | owner
deriving DecidableEq, Repr
/-- Lattice rank: viewer (0) < operator (1) < owner (2). -/
def rank : Role → Nat | .viewer => 0 | .operator => 1 | .owner => 2
/-- Workspace kind: single-user `personal` or multi-user `shared`. -/
inductive WorkspaceKind where | personal | shared
deriving DecidableEq, Repr
/-- Pending/consumed invitation; only the token sha256 (`hash`) is stored. -/
structure Invite where
  id : String
  hash : ByteArray
  role : Role
  expiresAt : Time
  used : Bool
deriving DecidableEq
/-- State of the single workspace this FSM governs. -/
structure State where
  kind : WorkspaceKind
  deleted : Bool
  members : List (String × Role)
  invites : List Invite
deriving DecidableEq
/-- Transition rejections. -/
inductive Reject where
  | notOwner (actor : String) | workspaceDeleted | inviteExists (id : String)
  | inviteNotFound | inviteUsed | inviteExpired | alreadyMember (user : String)
  | notMember (user : String) | lastOwner
deriving DecidableEq, Repr
def isOwnerRole : Role → Bool | .owner => true | _ => false
/-- Owner entries count (targeted ops affect the first entry per user). -/
def countOwners (members : List (String × Role)) : Nat :=
  (members.filter fun m => isOwnerRole m.2).length
/-- Role of the first entry for `user`, if any. -/
def roleOf (members : List (String × Role)) (user : String) : Option Role :=
  (members.find? fun m => decide (m.1 = user)).map Prod.snd
/-- Set role of the first entry for `user` (no-op if absent). -/
def setRole : List (String × Role) → String → Role → List (String × Role)
  | [], _, _ => [] | (u, r) :: xs, target, newRole =>
      if u = target then (u, newRole) :: xs else (u, r) :: setRole xs target newRole
/-- Remove the first entry for `user` (no-op if absent). -/
def removeUser : List (String × Role) → String → List (String × Role)
  | [], _ => [] | (u, r) :: xs, target => if u = target then xs else (u, r) :: removeUser xs target
theorem countOwners_cons (u : String) (r : Role) (xs : List (String × Role)) :
    countOwners ((u, r) :: xs) = countOwners xs + (if isOwnerRole r then 1 else 0) := by
  cases r <;> simp [countOwners, isOwnerRole]
theorem roleOf_cons {a u : String} {r : Role} {xs : List (String × Role)} :
    roleOf ((a, r) :: xs) u = if a = u then some r else roleOf xs u := by
  by_cases h : a = u <;> simp [roleOf, h]
/-- `setRole` changes owner count by exactly the old→new delta of the target. -/
theorem countOwners_setRole {ms : List (String × Role)} {u : String}
    {old newRole : Role} (h : roleOf ms u = some old) :
    countOwners (setRole ms u newRole) + (if isOwnerRole old then 1 else 0) =
      countOwners ms + (if isOwnerRole newRole then 1 else 0) := by
  induction ms with
  | nil => simp [roleOf] at h
  | cons m xs ih =>
      obtain ⟨a, r⟩ := m
      rw [roleOf_cons] at h
      by_cases hau : a = u
      · rw [ite_eq_left hau] at h; simp only [Option.some.injEq] at h; subst h
        have e1 : setRole ((a, r) :: xs) u newRole = (a, newRole) :: xs := by simp [setRole, hau]
        rw [e1, countOwners_cons, countOwners_cons]; omega
      · rw [ite_eq_right hau] at h
        have ih' := ih h
        have e1 : setRole ((a, r) :: xs) u newRole = (a, r) :: setRole xs u newRole := by simp [setRole, hau]
        rw [e1, countOwners_cons, countOwners_cons]; omega
/-- `removeUser` drops exactly the target entry's owner contribution. -/
theorem countOwners_removeUser {ms : List (String × Role)} {u : String} {old : Role}
    (h : roleOf ms u = some old) :
    countOwners (removeUser ms u) + (if isOwnerRole old then 1 else 0) = countOwners ms := by
  induction ms with
  | nil => simp [roleOf] at h
  | cons m xs ih =>
      obtain ⟨a, r⟩ := m
      rw [roleOf_cons] at h
      by_cases hau : a = u
      · rw [ite_eq_left hau] at h; simp only [Option.some.injEq] at h; subst h
        have e1 : removeUser ((a, r) :: xs) u = xs := by simp [removeUser, hau]
        rw [e1, countOwners_cons]
      · rw [ite_eq_right hau] at h
        have ih' := ih h
        have e1 : removeUser ((a, r) :: xs) u = (a, r) :: removeUser xs u := by simp [removeUser, hau]
        rw [e1, countOwners_cons, countOwners_cons]; omega
/-- First invite whose stored token hash equals `hash`. -/
def findInviteByHash (invs : List Invite) (hash : ByteArray) : Option Invite :=
  invs.find? fun i => decide (i.hash = hash)
/-- Mark the first invite with token hash `hash` used (no-op if absent). -/
def markUsedByHash : List Invite → ByteArray → List Invite
  | [], _ => [] | i :: xs, hash =>
      if i.hash = hash then { i with used := true } :: xs else i :: markUsedByHash xs hash
theorem findInviteByHash_cons {i : Invite} {xs : List Invite} {hash : ByteArray} :
    findInviteByHash (i :: xs) hash = if i.hash = hash then some i else findInviteByHash xs hash := by
  by_cases hh : i.hash = hash <;> simp [findInviteByHash, hh]
/-- After marking, the invite found by that hash is the used copy. -/
theorem findInviteByHash_markUsed {invs : List Invite} {hash : ByteArray} {inv : Invite}
    (h : findInviteByHash invs hash = some inv) :
    findInviteByHash (markUsedByHash invs hash) hash = some { inv with used := true } := by
  induction invs with
  | nil => simp [findInviteByHash] at h
  | cons i xs ih =>
      by_cases hh : i.hash = hash
      · rw [findInviteByHash_cons, ite_eq_left hh] at h
        simp only [Option.some.injEq] at h; subst h
        simp [markUsedByHash, hh, findInviteByHash_cons]
      · rw [findInviteByHash_cons, ite_eq_right hh] at h
        have h1 := ih h
        simpa [markUsedByHash, hh, findInviteByHash_cons] using h1
/-- Owner-only invite creation; `tokenHash` is sha256 of the shown token.
Duplicate invite id or token hash is rejected. -/
def inviteCreate (s : State) (actor : String) (invId : String)
    (tokenHash : ByteArray) (role : Role) (expiresAt : Time) : Except Reject State :=
  if roleOf s.members actor = some .owner then
    if s.deleted = true then .error .workspaceDeleted
    else if s.invites.any (fun i => decide (i.id = invId) ||
        decide (i.hash = tokenHash)) = true then .error (.inviteExists invId)
    else .ok { s with invites := { id := invId, hash := tokenHash, role := role, expiresAt := expiresAt, used := false } :: s.invites }
  else .error (.notOwner actor)
/-- Accept by token: stored hash must equal `Rc.FFI.sha256 tokenBytes`;
unused and unexpired checked (in that order), then marked used + member added. -/
noncomputable def inviteAccept (s : State) (user : String) (tokenBytes : ByteArray) (now : Time) :
    Except Reject State :=
  if s.deleted = true then .error .workspaceDeleted
  else match findInviteByHash s.invites (Rc.FFI.sha256 tokenBytes) with
    | none => .error .inviteNotFound
    | some inv =>
        if inv.used = true then .error .inviteUsed
        else if now < inv.expiresAt then
          if roleOf s.members user ≠ none then .error (.alreadyMember user)
          else .ok { s with members := (user, inv.role) :: s.members, invites := markUsedByHash s.invites (Rc.FFI.sha256 tokenBytes) }
        else .error .inviteExpired
/-- Owner-only: revoke (drop) the invite with this id. -/
def inviteRevoke (s : State) (actor : String) (invId : String) : Except Reject State :=
  if roleOf s.members actor = some .owner then
    if s.deleted = true then .error .workspaceDeleted
    else if s.invites.any (fun i => decide (i.id = invId)) = true then
      .ok { s with invites := s.invites.filter (fun i => decide (i.id ≠ invId)) }
    else .error .inviteNotFound
  else .error (.notOwner actor)
/-- Owner-only: add a member who is not already a member. -/
def memberAdd (s : State) (actor user : String) (role : Role) : Except Reject State :=
  if roleOf s.members actor = some .owner then
    if s.deleted = true then .error .workspaceDeleted
    else if roleOf s.members user ≠ none then .error (.alreadyMember user)
    else .ok { s with members := (user, role) :: s.members }
  else .error (.notOwner actor)
/-- Owner-only role change; demoting an owner at `countOwners ≤ 1` rejects. -/
def memberSetRole (s : State) (actor user : String) (newRole : Role) : Except Reject State :=
  if roleOf s.members actor = some .owner then
    if s.deleted = true then .error .workspaceDeleted
    else match roleOf s.members user with
      | none => .error (.notMember user)
      | some old =>
          if old = .owner ∧ newRole ≠ .owner ∧ countOwners s.members ≤ 1 then
            .error .lastOwner
          else .ok { s with members := setRole s.members user newRole }
  else .error (.notOwner actor)
/-- Remove by owner or self (leave); removing an owner at `≤ 1` rejects. -/
def memberRemove (s : State) (actor user : String) : Except Reject State :=
  if roleOf s.members actor = some .owner ∨ actor = user then
    if s.deleted = true then .error .workspaceDeleted
    else match roleOf s.members user with
      | none => .error (.notMember user)
      | some old =>
          if old = .owner ∧ countOwners s.members ≤ 1 then .error .lastOwner
          else .ok { s with members := removeUser s.members user }
  else .error (.notOwner actor)
/-- Owner-only delete; `cascade` also clears members/invites. Either way
the workspace is marked deleted (all transitions then reject). -/
def workspaceDelete (s : State) (actor : String) (cascade : Bool) : Except Reject State :=
  if roleOf s.members actor = some .owner then
    if s.deleted = true then .error .workspaceDeleted
    else .ok { s with deleted := true, members := if cascade then [] else s.members, invites := if cascade then [] else s.invites }
  else .error (.notOwner actor)
/-- Adding a member never decreases the owner count. -/
theorem owner_count_monotone_on_add {s s' : State} {actor user : String} {role : Role}
    (h : memberAdd s actor user role = .ok s') : countOwners s.members ≤ countOwners s'.members := by
  by_cases hown : roleOf s.members actor = some .owner <;>
    by_cases hdel : s.deleted = true <;> simp [memberAdd, hown, hdel] at h
  by_cases hmem : roleOf s.members user = none
  · simp [hmem] at h; subst h
    show countOwners s.members ≤ countOwners ((user, role) :: s.members); rw [countOwners_cons]; omega
  · simp [hmem] at h
/-- Successful role changes preserve ≥1 owner (given ≥1 before). -/
theorem last_owner_preserved_setRole {s s' : State} {actor user : String} {newRole : Role}
    (hpre : 1 ≤ countOwners s.members) (h : memberSetRole s actor user newRole = .ok s') :
    1 ≤ countOwners s'.members := by
  by_cases hown : roleOf s.members actor = some .owner <;>
    by_cases hdel : s.deleted = true <;> simp [memberSetRole, hown, hdel] at h
  cases hrole : roleOf s.members user with
  | none => simp [hrole] at h
  | some old =>
      by_cases hguard : old = .owner ∧ newRole ≠ .owner ∧ countOwners s.members ≤ 1 <;>
        simp [hrole, hguard] at h
      subst h; have hcount := countOwners_setRole (newRole := newRole) hrole
      show 1 ≤ countOwners (setRole s.members user newRole)
      cases old <;> cases newRole <;> simp [isOwnerRole] at hcount <;> simp at hguard <;> omega
/-- Successful removals/leaves preserve ≥1 owner (given ≥1 before). -/
theorem last_owner_preserved_remove {s s' : State} {actor user : String}
    (hpre : 1 ≤ countOwners s.members) (h : memberRemove s actor user = .ok s') :
    1 ≤ countOwners s'.members := by
  by_cases hown : roleOf s.members actor = some .owner ∨ actor = user <;>
    by_cases hdel : s.deleted = true <;> simp [memberRemove, hown, hdel] at h
  cases hrole : roleOf s.members user with
  | none => simp [hrole] at h
  | some old =>
      by_cases hguard : old = .owner ∧ countOwners s.members ≤ 1 <;> simp [hrole, hguard] at h
      subst h; have hcount := countOwners_removeUser hrole
      show 1 ≤ countOwners (removeUser s.members user)
      cases old <;> simp [isOwnerRole] at hcount <;> simp at hguard <;> omega
/-- `last_owner_preserved`: successful demote/remove/leave keep ≥1 owner. -/
theorem last_owner_preserved {s : State} (hpre : 1 ≤ countOwners s.members) :
    (∀ {actor user : String} {newRole : Role} {s' : State},
        memberSetRole s actor user newRole = .ok s' → 1 ≤ countOwners s'.members) ∧
    (∀ {actor user : String} {s' : State}, memberRemove s actor user = .ok s' → 1 ≤ countOwners s'.members) :=
  ⟨fun h => last_owner_preserved_setRole hpre h, fun h => last_owner_preserved_remove hpre h⟩
/-- Demoting the sole owner is rejected outright. -/
theorem demote_last_owner_rejected {s : State} {actor user : String} {newRole : Role}
    (hown : roleOf s.members actor = some .owner) (hdel : ¬ s.deleted = true)
    (hrole : roleOf s.members user = some .owner)
    (hcount : countOwners s.members ≤ 1) (hnew : newRole ≠ .owner) :
    memberSetRole s actor user newRole = .error .lastOwner := by
  simp [memberSetRole, hown, hdel, hrole, hcount, hnew]
/-- Success shape of `inviteAccept`: not deleted, invite marked used,
member prepended with the invite's role. -/
theorem inviteAccept_ok_spec {s s' : State} {user : String} {tokenBytes : ByteArray} {now : Time}
    (h : inviteAccept s user tokenBytes now = .ok s') :
    (¬ s'.deleted = true) ∧ s'.invites = markUsedByHash s.invites (Rc.FFI.sha256 tokenBytes) ∧
    ∃ inv, findInviteByHash s.invites (Rc.FFI.sha256 tokenBytes) = some inv ∧
      (¬ inv.used = true) ∧ s'.members = (user, inv.role) :: s.members := by
  by_cases hdel : s.deleted = true <;> simp [inviteAccept, hdel] at h
  cases hfind : findInviteByHash s.invites (Rc.FFI.sha256 tokenBytes) with
  | none => simp [hfind] at h
  | some inv =>
      by_cases hused : inv.used = true <;> by_cases hexp : now < inv.expiresAt <;>
        by_cases hmem : roleOf s.members user = none <;> simp [hfind, hused, hexp, hmem] at h
      subst h
      exact ⟨by simp, rfl, inv, rfl, hused, rfl⟩
/-- `invite_single_use`: second acceptance of the same token always fails. -/
theorem invite_single_use {s s' : State} {user user2 : String} {tokenBytes : ByteArray} {now now2 : Time}
    (h1 : inviteAccept s user tokenBytes now = .ok s') :
    inviteAccept s' user2 tokenBytes now2 = .error .inviteUsed := by
  obtain ⟨hdel, hinvites, inv, hfind, -, -⟩ := inviteAccept_ok_spec h1
  have hfind' : findInviteByHash s'.invites (Rc.FFI.sha256 tokenBytes) = some { inv with used := true } := by
    rw [hinvites]; exact findInviteByHash_markUsed hfind
  simp [inviteAccept, hdel, hfind']
/-- An unused invite past expiry is rejected. -/
theorem expired_invite_rejected {s : State} {user : String} {tokenBytes : ByteArray} {now : Time} {inv : Invite}
    (hdel : ¬ s.deleted = true)
    (hfind : findInviteByHash s.invites (Rc.FFI.sha256 tokenBytes) = some inv)
    (hused : inv.used = false) (hexp : ¬ now < inv.expiresAt) :
    inviteAccept s user tokenBytes now = .error .inviteExpired := by
  simp [inviteAccept, hdel, hfind, hused, hexp]
/-- Only an owner may create invites: non-owner actors are rejected. -/
theorem nonowner_cannot_invite {s : State} {actor invId : String}
    {tokenHash : ByteArray} {role : Role} {expiresAt : Time}
    (hactor : ¬ roleOf s.members actor = some .owner) :
    inviteCreate s actor invId tokenHash role expiresAt = .error (.notOwner actor) := by
  simp [inviteCreate, hactor]
end Rc.WorkspaceMembership
