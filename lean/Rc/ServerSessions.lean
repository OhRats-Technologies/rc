import Rc.AuthAcceptance

/-!
Server-side session store FSM (complementing `Rc.AuthAcceptance`; replaces
Go `pkg/auth/session.go`). Fixes two Go gaps: no rotation on login
(a pre-login token stayed valid; `loginWithRotation` revokes the presented
hash) and new step-ups leaving prior step-ups live (`issue` of `.stepUp`
drops the user's prior `.stepUp` records). `pruneExpired` is a real
transition here (Go's was dead in prod); the shim must schedule it.

Boundary: token generation/hashing stay at the IO/shim layer — `raw ←
FFI.freshBytes 32`; pass `tokenHash := FFI.sha256 raw` and `now`
(`FFI.nowMs`) in as parameters. Only the hash is stored, never plaintext.
Fresh-hash distinctness is an FFI/shim assumption, stated as hypothesis
`newHash ≠ oldHash` where needed. Glue TODO: `AuthAcceptance` yields its
token as a `String`; the shim hashes its bytes before calling
`issue`/`loginWithRotation`.

TODO proofs/wiring (not faked): multi-step trace folding; lookup
determinism under duplicate hashes (shim-maintained `NoDup` invariant;
`issue`/`consumeStepUp`/`revoke` filter by hash); variable session
lifetimes (Go `1h`/`1d`/`7d` — here `SESSION_TTL` 30d is fixed, the Go
default/max); persistence, periodic `pruneExpired` scheduling, and
DB-atomic consume (pure here; Go analog `DELETE … RETURNING`).
-/

namespace Rc.ServerSessions

/-- Ordinary session lifetime: 30 days in milliseconds (Go default/max). -/
def SESSION_TTL : Nat := 30 * 24 * 60 * 60 * 1000
/-- Step-up lifetime: 5 minutes in milliseconds (Go `StepUpSessionLifetime`). -/
def STEPUP_TTL : Nat := 5 * 60 * 1000
/-- Lifetime by session kind. -/
def ttlFor : Rc.AuthAcceptance.SessionKind → Nat
  | .session => SESSION_TTL
  | .stepUp => STEPUP_TTL
/-- One stored session; only `tokenHash` is stored, never plaintext. -/
structure Record where
  tokenHash : ByteArray
  userId : String
  kind : Rc.AuthAcceptance.SessionKind
  issuedAt : Time
  expiresAt : Time
deriving DecidableEq

/-- The whole store: a list of records (shim persists it, hash only). -/
structure State where
  records : List Record
deriving DecidableEq

/-- Build the record for a freshly generated token hash at `now`. -/
def makeRecord (now : Time) (userId : String) (kind : Rc.AuthAcceptance.SessionKind)
    (tokenHash : ByteArray) : Record :=
  { tokenHash := tokenHash, userId := userId, kind := kind,
    issuedAt := now, expiresAt := now + ttlFor kind }

/-- Hash, expected kind, and expiry (`now < expiresAt`) must all hold. -/
def recordMatches (now : Time) (kind : Rc.AuthAcceptance.SessionKind) (tokenHash : ByteArray) (r : Record) : Bool :=
  decide (r.tokenHash = tokenHash) && decide (r.kind = kind) && decide (now < r.expiresAt)

/-- Resolve a hash to its user iff a record matches `kind` and is unexpired. -/
def lookup (s : State) (now : Time) (kind : Rc.AuthAcceptance.SessionKind) (tokenHash : ByteArray) : Option String :=
  (s.records.find? (recordMatches now kind tokenHash)).map Record.userId

/-- Drop every record with this hash (all duplicates included). -/
def dropHash (records : List Record) (tokenHash : ByteArray) : List Record :=
  records.filter (fun r => decide (r.tokenHash ≠ tokenHash))

/-- Drop every `.stepUp` record of one user. -/
def dropStepUpsFor (records : List Record) (userId : String) : List Record :=
  records.filter (fun r => !(decide (r.kind = Rc.AuthAcceptance.SessionKind.stepUp)
    && decide (r.userId = userId)))

/-- Issue by `kind` from a fresh hash; same-hash records drop, and issuing
`.stepUp` drops the user's prior `.stepUp` records. -/
def issue (s : State) (now : Time) (userId : String) (kind : Rc.AuthAcceptance.SessionKind)
    (tokenHash : ByteArray) : State :=
  let newRec := makeRecord now userId kind tokenHash
  match kind with
  | .session => { records := newRec :: dropHash s.records tokenHash }
  | .stepUp => { records := newRec :: dropHash (dropStepUpsFor s.records userId) tokenHash }

/-- Issue an ordinary session (30-day TTL via `makeRecord`). -/
def issueSession (s : State) (now : Time) (userId : String) (tokenHash : ByteArray) : State :=
  issue s now userId .session tokenHash

/-- Issue a step-up session; revokes the user's prior step-up records. -/
def issueStepUp (s : State) (now : Time) (userId : String) (tokenHash : ByteArray) : State :=
  issue s now userId .stepUp tokenHash

/-- Revoke one token hash (logout; idempotent). -/
def revoke (s : State) (tokenHash : ByteArray) : State :=
  { records := dropHash s.records tokenHash }

/-- Revoke every record of a user (account deletion / lockout). -/
def revokeAll (s : State) (userId : String) : State :=
  { s with records := s.records.filter (fun r => decide (r.userId ≠ userId)) }

/-- Login with rotation (fixation fix): revoke the presented hash if given
(whatever user it named), then issue a fresh `.session` for `userId`. -/
def loginWithRotation (s : State) (now : Time) (userId : String) (newHash : ByteArray)
    (presented : Option ByteArray) : State :=
  match presented with
  | none => issue s now userId .session newHash
  | some old => issue (revoke s old) now userId .session newHash

/-- Atomically consume a step-up token: iff a `.stepUp` record matches and
is unexpired, remove all records with that hash and return its user, else
`(s, none)`. `.session` records are never consumed; expired step-ups are
left for `pruneExpired`. -/
def consumeStepUp (s : State) (now : Time) (tokenHash : ByteArray) : State × Option String :=
  match s.records.find? (recordMatches now Rc.AuthAcceptance.SessionKind.stepUp tokenHash) with
  | none => (s, none)
  | some r => ({ records := dropHash s.records tokenHash }, some r.userId)

/-- Keep only unexpired records; the shim must call this periodically. -/
def pruneExpired (s : State) (now : Time) : State :=
  { s with records := s.records.filter (fun r => decide (now < r.expiresAt)) }

section Helpers

private theorem recordMatches_iff {now : Time} {kind : Rc.AuthAcceptance.SessionKind}
    {tokenHash : ByteArray} {r : Record} :
    recordMatches now kind tokenHash r = true ↔
      r.tokenHash = tokenHash ∧ r.kind = kind ∧ now < r.expiresAt := by
  simp [recordMatches, and_assoc]
private theorem mem_dropHash {records : List Record} {tokenHash : ByteArray} {r : Record} :
    r ∈ dropHash records tokenHash ↔ r ∈ records ∧ r.tokenHash ≠ tokenHash := by
  simp [dropHash]
private theorem mem_dropStepUpsFor {records : List Record} {userId : String} {r : Record} :
    r ∈ dropStepUpsFor records userId ↔
      r ∈ records ∧ ¬ (r.kind = Rc.AuthAcceptance.SessionKind.stepUp ∧ r.userId = userId) := by
  simp only [dropStepUpsFor, List.mem_filter]
  constructor
  · intro h
    refine ⟨h.1, ?_⟩
    intro hcon
    have hh := h.2
    simp [hcon.1, hcon.2] at hh
  · intro h
    refine ⟨h.1, ?_⟩
    by_cases hA : r.kind = Rc.AuthAcceptance.SessionKind.stepUp
    · have hB : r.userId ≠ userId := fun hb => h.2 ⟨hA, hb⟩
      simp [hA, hB]
    · simp [hA]

private theorem mem_issue_session {s : State} {now : Time} {userId : String} {tokenHash : ByteArray}
    {r : Record} :
    r ∈ (issue s now userId Rc.AuthAcceptance.SessionKind.session tokenHash).records ↔
      r = makeRecord now userId Rc.AuthAcceptance.SessionKind.session tokenHash ∨
        (r ∈ s.records ∧ r.tokenHash ≠ tokenHash) := by
  simp [issue, mem_dropHash]

private theorem mem_issue_stepUp {s : State} {now : Time} {userId : String} {tokenHash : ByteArray}
    {r : Record} :
    r ∈ (issue s now userId Rc.AuthAcceptance.SessionKind.stepUp tokenHash).records ↔
      r = makeRecord now userId Rc.AuthAcceptance.SessionKind.stepUp tokenHash ∨
        (r ∈ s.records ∧ r.tokenHash ≠ tokenHash ∧
          ¬ (r.kind = Rc.AuthAcceptance.SessionKind.stepUp ∧ r.userId = userId)) := by
  have heq : (issue s now userId Rc.AuthAcceptance.SessionKind.stepUp tokenHash).records =
      makeRecord now userId Rc.AuthAcceptance.SessionKind.stepUp tokenHash ::
        dropHash (dropStepUpsFor s.records userId) tokenHash := rfl
  rw [heq]
  simp only [List.mem_cons, mem_dropHash, mem_dropStepUpsFor]
  constructor
  · intro hh
    cases hh with
    | inl h => exact Or.inl h
    | inr hh => exact Or.inr ⟨hh.1.1, hh.2, hh.1.2⟩
  · intro hh
    cases hh with
    | inl h => exact Or.inl h
    | inr hh => exact Or.inr ⟨⟨hh.1, hh.2.2⟩, hh.2.1⟩

private theorem ttlFor_pos (kind : Rc.AuthAcceptance.SessionKind) : 0 < ttlFor kind := by
  cases kind <;> simp [ttlFor, SESSION_TTL, STEPUP_TTL]

/-- `lookup` fails iff no record matches hash, kind, and expiry. -/
theorem lookup_none_iff (s : State) (now : Time) (kind : Rc.AuthAcceptance.SessionKind)
    (tokenHash : ByteArray) :
    lookup s now kind tokenHash = none ↔
      ∀ r ∈ s.records, ¬ (r.tokenHash = tokenHash ∧ r.kind = kind ∧ now < r.expiresAt) := by
  constructor
  · intro h r hr hcon
    have hm : recordMatches now kind tokenHash r = true := recordMatches_iff.mpr hcon
    exact List.find?_eq_none.mp (Option.map_eq_none_iff.mp h) r hr hm
  · intro h
    simp only [lookup, Option.map_eq_none_iff, List.find?_eq_none]
    intro r hr hm
    exact h r hr (recordMatches_iff.mp hm)

end Helpers

/-- The step-up TTL is strictly shorter than the session TTL. -/
theorem stepup_ttl_lt_session : STEPUP_TTL < SESSION_TTL := by
  simp [STEPUP_TTL, SESSION_TTL]

/-- A freshly issued token validates immediately under its own kind. -/
theorem issued_token_validates (s : State) (now : Time) (userId : String)
    (kind : Rc.AuthAcceptance.SessionKind) (tokenHash : ByteArray) :
    lookup (issue s now userId kind tokenHash) now kind tokenHash = some userId := by
  have hpos : 0 < ttlFor kind := ttlFor_pos kind
  have hm : recordMatches now kind tokenHash (makeRecord now userId kind tokenHash) = true := by
    simp only [recordMatches, Bool.and_eq_true, decide_eq_true_eq]
    exact ⟨⟨rfl, rfl⟩, by show now < now + ttlFor kind; exact Nat.lt_add_of_pos_right hpos⟩
  cases kind <;> simp [issue, lookup, hm] <;> rfl

/-- Rotation kills the presented token under every kind. Needs the fresh
hash ≠ the presented one (the `FFI.freshBytes` assumption, as hypothesis). -/
theorem rotation_kills_presented (s : State) (now : Time) (userId : String)
    (newHash oldHash : ByteArray) (hne : newHash ≠ oldHash)
    (kind : Rc.AuthAcceptance.SessionKind) :
    lookup (loginWithRotation s now userId newHash (some oldHash)) now kind oldHash = none := by
  rw [lookup_none_iff]
  intro r hr hcon
  have hmem : r ∈ (issue (revoke s oldHash) now userId Rc.AuthAcceptance.SessionKind.session newHash).records := hr
  rw [mem_issue_session] at hmem
  cases hmem with
  | inl hnew => exact hne (by rw [← hcon.1, hnew]; rfl)
  | inr hold =>
    have hxne : r.tokenHash ≠ oldHash := (mem_dropHash.mp hold.1).2
    exact hxne hcon.1

/-- Step-up tokens are single-use: a second consume fails, changing nothing. -/
theorem stepup_single_use (s : State) (now : Time) (tokenHash : ByteArray) :
    consumeStepUp (consumeStepUp s now tokenHash).1 now tokenHash =
      ((consumeStepUp s now tokenHash).1, none) := by
  cases hf : s.records.find? (recordMatches now Rc.AuthAcceptance.SessionKind.stepUp tokenHash) with
  | none => simp [consumeStepUp, hf]
  | some r =>
    have h1 : consumeStepUp s now tokenHash =
        ({ records := dropHash s.records tokenHash }, some r.userId) := by
      simp [consumeStepUp, hf]
    have hnone : (dropHash s.records tokenHash).find?
        (recordMatches now Rc.AuthAcceptance.SessionKind.stepUp tokenHash) = none := by
      rw [List.find?_eq_none]
      intro x hx hm
      exact (mem_dropHash.mp hx).2 (recordMatches_iff.mp hm).1
    rw [h1]
    simp [consumeStepUp, hnone]

/-- Kind confusion rejected: a hash whose records are all `.session` never
validates as `.stepUp`, by `lookup` or by `consumeStepUp`. -/
theorem kind_confusion_rejected (s : State) (now : Time) (tokenHash : ByteArray)
    (hkind : ∀ r ∈ s.records, r.tokenHash = tokenHash →
      r.kind = Rc.AuthAcceptance.SessionKind.session) :
    lookup s now Rc.AuthAcceptance.SessionKind.stepUp tokenHash = none ∧
      (consumeStepUp s now tokenHash).2 = none := by
  have hnone : s.records.find? (recordMatches now Rc.AuthAcceptance.SessionKind.stepUp tokenHash) = none := by
    rw [List.find?_eq_none]
    intro r hr hm
    have hcon := recordMatches_iff.mp hm
    have hsk : r.kind = Rc.AuthAcceptance.SessionKind.session := hkind r hr hcon.1
    rw [hsk] at hcon
    have hne : Rc.AuthAcceptance.SessionKind.session ≠ Rc.AuthAcceptance.SessionKind.stepUp := by decide
    exact hne hcon.2.1
  exact ⟨by simp [lookup, hnone], by simp [consumeStepUp, hnone]⟩

/-- Expired rejected: all records with this hash expired ⇒ `lookup` fails. -/
theorem expired_rejected (s : State) (now : Time) (kind : Rc.AuthAcceptance.SessionKind)
    (tokenHash : ByteArray)
    (hexp : ∀ r ∈ s.records, r.tokenHash = tokenHash → r.expiresAt ≤ now) :
    lookup s now kind tokenHash = none := by
  rw [lookup_none_iff]
  intro r hr hcon
  have hle : r.expiresAt ≤ now := hexp r hr hcon.1
  have hlt : now < r.expiresAt := hcon.2.2
  exact Nat.lt_irrefl _ (Nat.lt_of_le_of_lt hle hlt)

/-- Prune removes expired only: a record survives iff present and unexpired. -/
theorem prune_removes_expired_only (s : State) (now : Time) (r : Record) :
    r ∈ (pruneExpired s now).records ↔ r ∈ s.records ∧ now < r.expiresAt := by
  simp [pruneExpired]

/-- Issuing `.stepUp` revokes prior step-ups: survivors carry the new hash. -/
theorem issue_stepup_revokes_prior (s : State) (now : Time) (userId : String)
    (tokenHash : ByteArray) (r : Record)
    (hr : r ∈ (issue s now userId Rc.AuthAcceptance.SessionKind.stepUp tokenHash).records)
    (hk : r.kind = Rc.AuthAcceptance.SessionKind.stepUp) (hu : r.userId = userId) :
    r.tokenHash = tokenHash := by
  rw [mem_issue_stepUp] at hr
  cases hr with
  | inl hnew => rw [hnew]; rfl
  | inr hold => exact absurd ⟨hk, hu⟩ hold.2.2

/-- `revokeAll` leaves no record of the user. -/
theorem revokeAll_removes_user (s : State) (userId : String) (r : Record)
    (hr : r ∈ (revokeAll s userId).records) : r.userId ≠ userId := by
  simpa using (List.mem_filter.mp hr).2

end Rc.ServerSessions
