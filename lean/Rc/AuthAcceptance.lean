import Rc.FFI
import Rc.Effects

/-!
WebAuthn acceptance predicate + ceremony/session state machine (policy
layer; ECDSA P-256 verification itself is the axiom `FFI.ecdsaP256Verify`).
Pure policy over views of WebAuthn data; serialization is out of scope:
callers supply raw `authDataBytes` and `clientDataHash = sha256(clientDataJSON)`,
so the predicate checks `verify coseKey (authDataBytes ++ clientDataHash) sig`.

Attestation caveat: registration accepts only `fmt = "none"`, which is
unauthenticated — no attestation signature exists to check, so UP/UV are
authenticator-*asserted* only. `acceptRegistration` requires UV, but under
`fmt = "none"` that is not cryptographic proof of user presence/verification.

Any verify attempt burns its ceremony (all entries with its id), success or
fail, so one ceremony yields at most one session and failures cannot be
retried. Only `consumeStepUp` touches `.stepUp` sessions; it never consumes
an ordinary `.session` token.

TODO proofs / wiring (not proved here, not faked):
- Multi-step traces: fold the one-step lemmas over a `step` trace.
- Glue: `verifyAssertion … .2 = true → acceptAssertion … = true` once the
  shim passes the predicate result in instead of an abstract `Bool`.
- Invariant: no duplicate `(kind, userId)` after `issueCeremony`; uniqueness
  of supplied token/ceremony ids is the shim's `FFI.freshBytes` job.
- Persistence + expiry sweep of ceremonies/sessions (shim job; expired
  ceremonies persist until swept) and persisting the new sign-count.
-/

namespace Rc.AuthAcceptance

/-- Which WebAuthn ceremony a challenge was issued for. -/
inductive CeremonyKind where | setup | login | register | signup | stepUp
deriving DecidableEq, Repr
/-- Ordinary login session vs. a short-lived step-up grant. -/
inductive SessionKind where | session | stepUp
deriving DecidableEq, Repr
structure ClientDataView where
  typ : String
  challenge : ByteArray
  origin : String
  crossOrigin : Bool
deriving DecidableEq
/-- View of authenticator data; `credId` rides alongside the
assertion/attestation (`some` matching the stored credential). -/
structure AuthDataView where
  rpIdHash : ByteArray
  signCount : Nat
  flagsUp : Bool
  flagsUv : Bool
  flagsBe : Bool
  flagsBs : Bool
  credId : Option ByteArray
  userHandle : Option ByteArray
deriving DecidableEq

structure StoredCred where
  credId : ByteArray
  coseKey : ByteArray
  signCount : Nat
  backupEligible : Bool
  backupState : Bool
deriving DecidableEq
/-- One pending challenge, bound to a kind and (usually) a user. -/
structure Ceremony where
  id : String
  kind : CeremonyKind
  userId : Option String
  challenge : ByteArray
  rpId : String
  origin : String
  expiresAt : Time
deriving DecidableEq
/-- In-memory state; sessions are `(token id, kind, user id)`. -/
structure State where
  ceremonies : List Ceremony
  sessions : List (String × SessionKind × String)
deriving DecidableEq
/-- A returned user handle must be the expected one (may be omitted
for discoverable-credential logins). -/
def userHandleOk (expected actual : Option ByteArray) : Bool :=
  match actual with
  | none => true
  | some uh => decide (expected = some uh)

/-- Counter check: skipped when both sides are zero, else strictly up. -/
def signCountOk (stored auth : Nat) : Bool :=
  decide ((auth = 0 ∧ stored = 0) ∨ stored < auth)
/-- Assertion acceptance (WebAuthn §7.2 policy subset); signed bytes
are the caller-supplied `authDataBytes ++ clientDataHash`. -/
noncomputable def acceptAssertion (expected : Ceremony) (cred : StoredCred)
    (expectedUserHandle : Option ByteArray) (client : ClientDataView) (authData : AuthDataView)
    (authDataBytes clientDataHash sigBytes : ByteArray) : Bool :=
  decide (client.typ = "webauthn.get")
    && decide (client.challenge = expected.challenge)
    && decide (client.origin = expected.origin)
    && !client.crossOrigin
    && decide (authData.rpIdHash = FFI.sha256 expected.rpId.toUTF8)
    && authData.flagsUp && authData.flagsUv
    && (!authData.flagsBe || authData.flagsBs)
    && decide (authData.credId = some cred.credId)
    && userHandleOk expectedUserHandle authData.userHandle
    && signCountOk cred.signCount authData.signCount
    && FFI.ecdsaP256Verify cred.coseKey (authDataBytes ++ clientDataHash) sigBytes

/-- Registration acceptance; `fmt = "none"` only, hence
unauthenticated (see module caveat) and no signature to verify. -/
noncomputable def acceptRegistration (expected : Ceremony) (expectedUserHandle : Option ByteArray)
    (client : ClientDataView) (authData : AuthDataView)
    (attestationFmt : String) : Bool :=
  decide (client.typ = "webauthn.create")
    && decide (client.challenge = expected.challenge)
    && decide (client.origin = expected.origin)
    && !client.crossOrigin
    && decide (authData.rpIdHash = FFI.sha256 expected.rpId.toUTF8)
    && authData.flagsUp && authData.flagsUv
    && (!authData.flagsBe || authData.flagsBs)
    && authData.credId.isSome
    && userHandleOk expectedUserHandle authData.userHandle
    && decide (attestationFmt = "none")

def findCeremony (s : State) (id : String) : Option Ceremony :=
  s.ceremonies.find? (fun c => decide (c.id = id))
/-- Issue a ceremony, replacing any pending one with same `(kind, userId)`. -/
def issueCeremony (s : State) (c : Ceremony) : State :=
  { s with ceremonies := c :: s.ceremonies.filter (fun x => decide (x.kind ≠ c.kind ∨ x.userId ≠ c.userId)) }

/-- `login` (binding optional: discoverable credentials) or `stepUp`
(binding required) accept assertions; other kinds never do. -/
def assertionBindingOk (kind : CeremonyKind) (ceremonyUser : Option String) (userId : String) : Bool :=
  match kind, ceremonyUser with
  | .login, none => true
  | .login, some u => decide (u = userId)
  | .stepUp, some u => decide (u = userId)
  | _, _ => false
/-- `setup`/`register`/`signup` accept registrations; `register`
requires a bound existing user, `setup`/`signup` may be unbound. -/
def registrationBindingOk (kind : CeremonyKind) (ceremonyUser : Option String) (userId : String) : Bool :=
  match kind, ceremonyUser with
  | .setup, none => true
  | .setup, some u => decide (u = userId)
  | .register, some u => decide (u = userId)
  | .signup, none => true
  | .signup, some u => decide (u = userId)
  | _, _ => false
def assertionSessionKind : CeremonyKind → SessionKind
  | .stepUp => .stepUp
  | _ => .session
/-- Generic verification: burns the ceremony on any attempt; issues a
session iff `accept`, unexpired (`now < expiresAt`), and binding holds. -/
def verifyCeremony (s : State) (id : String) (accept : Bool) (now : Time) (userId token : String)
    (binding : CeremonyKind → Option String → String → Bool) (sessionKind : CeremonyKind → SessionKind) : State × Bool :=
  match findCeremony s id with
  | none => (s, false)
  | some c =>
    if accept && decide (now < c.expiresAt) && binding c.kind c.userId userId then
      ({ s with ceremonies := s.ceremonies.filter (fun x => decide (x.id ≠ id)),
                sessions := (token, sessionKind c.kind, userId) :: s.sessions }, true)
    else
      ({ s with ceremonies := s.ceremonies.filter (fun x => decide (x.id ≠ id)) }, false)

def verifyAssertion (s : State) (id : String) (accept : Bool) (now : Time) (userId token : String) : State × Bool :=
  verifyCeremony s id accept now userId token assertionBindingOk assertionSessionKind

def verifyRegistration (s : State) (id : String) (accept : Bool) (now : Time) (userId token : String) : State × Bool :=
  verifyCeremony s id accept now userId token registrationBindingOk (fun _ => .session)

/-- Consume a `.stepUp` session token (single use); never `.session`. -/
def consumeStepUp (s : State) (token : String) : State × Bool :=
  match s.sessions.find? (fun x => decide (x.1 = token)) with
  | none => (s, false)
  | some sess =>
    if decide (sess.2.1 = SessionKind.stepUp) then
      ({ s with sessions := s.sessions.filter (fun x => decide (x.1 ≠ token)) }, true)
    else (s, false)
section Core
variable {s : State} {id : String} {accept : Bool} {now : Time} {userId token : String} {c : Ceremony}
variable {binding : CeremonyKind → Option String → String → Bool} {sessionKind : CeremonyKind → SessionKind}

private theorem verifyCeremony_none (h : findCeremony s id = none) :
    verifyCeremony s id accept now userId token binding sessionKind = (s, false) := by
  simp [verifyCeremony, h]

private theorem verifyCeremony_some_ok (h : findCeremony s id = some c)
    (hok : (accept && decide (now < c.expiresAt) && binding c.kind c.userId userId) = true) :
    verifyCeremony s id accept now userId token binding sessionKind =
      ({ s with ceremonies := s.ceremonies.filter (fun x => decide (x.id ≠ id)),
                sessions := (token, sessionKind c.kind, userId) :: s.sessions }, true) := by
  simp [verifyCeremony, h, hok]

private theorem verifyCeremony_some_not_ok (h : findCeremony s id = some c)
    (hok : ¬ ((accept && decide (now < c.expiresAt) && binding c.kind c.userId userId) = true)) :
    verifyCeremony s id accept now userId token binding sessionKind =
      ({ s with ceremonies := s.ceremonies.filter (fun x => decide (x.id ≠ id)) }, false) := by
  simp [verifyCeremony, h, hok]

/-- Core burn-on-fail: no ceremony with the attempted id remains. -/
private theorem verifyCeremony_burns :
    ∀ x ∈ (verifyCeremony s id accept now userId token binding sessionKind).1.ceremonies, x.id ≠ id := by
  intro x hx
  cases hf : findCeremony s id with
  | none =>
    rw [verifyCeremony_none hf] at hx
    have hnone := List.find?_eq_none.mp hf x hx
    simp at hnone
    exact hnone
  | some cer =>
    by_cases hok : (accept && decide (now < cer.expiresAt) && binding cer.kind cer.userId userId) = true
    · rw [verifyCeremony_some_ok hf hok] at hx
      have h2 := (List.mem_filter.mp hx).2
      simpa using h2
    · rw [verifyCeremony_some_not_ok hf hok] at hx
      have h2 := (List.mem_filter.mp hx).2
      simpa using h2

/-- Core expiry: a found ceremony past its deadline never verifies. -/
private theorem verifyCeremony_expired (h : findCeremony s id = some c) (hexp : c.expiresAt ≤ now) :
    (verifyCeremony s id accept now userId token binding sessionKind).2 = false := by
  by_cases hok : (accept && decide (now < c.expiresAt) && binding c.kind c.userId userId) = true
  · simp only [Bool.and_eq_true, decide_eq_true_eq] at hok
    exact absurd hok.1.2 (fun hlt => Nat.lt_irrefl _ (Nat.lt_of_le_of_lt hexp hlt))
  · rw [verifyCeremony_some_not_ok h hok]

/-- Core one-shot: a second verify with the same id is a no-op failure. -/
private theorem verifyCeremony_second_fails :
    verifyCeremony (verifyCeremony s id accept now userId token binding sessionKind).1
        id accept now userId token binding sessionKind
      = ((verifyCeremony s id accept now userId token binding sessionKind).1, false) := by
  have hnone : findCeremony (verifyCeremony s id accept now userId token binding sessionKind).1 id = none := by
    rw [findCeremony, List.find?_eq_none]
    intro x hx
    simp [verifyCeremony_burns x hx]
  exact verifyCeremony_none hnone

end Core

/-- Burn-on-fail: an assertion verify attempt removes the ceremony
regardless of `accept`, so it cannot be retried. -/
theorem burn_on_fail (s : State) (id : String) (accept : Bool) (now : Time) (userId token : String) :
    ∀ c ∈ (verifyAssertion s id accept now userId token).1.ceremonies, c.id ≠ id :=
  verifyCeremony_burns

/-- An expired assertion ceremony never yields a session. -/
theorem expired_never_accepted (s : State) (id : String) (accept : Bool) (now : Time) (userId token : String) (c : Ceremony)
    (h : findCeremony s id = some c) (hexp : c.expiresAt ≤ now) :
    (verifyAssertion s id accept now userId token).2 = false :=
  verifyCeremony_expired h hexp

/-- One session per ceremony: repeating assertion verify with the
same id fails and changes nothing. -/
theorem ceremony_yields_at_most_one_session (s : State) (id : String)
    (accept : Bool) (now : Time) (userId token : String) :
    verifyAssertion (verifyAssertion s id accept now userId token).1 id accept now userId token
      = ((verifyAssertion s id accept now userId token).1, false) :=
  verifyCeremony_second_fails

/-- One session per ceremony (registration; same core transition). -/
theorem registration_ceremony_yields_at_most_one_session (s : State) (id : String)
    (accept : Bool) (now : Time) (userId token : String) :
    verifyRegistration (verifyRegistration s id accept now userId token).1 id accept now userId token
      = ((verifyRegistration s id accept now userId token).1, false) :=
  verifyCeremony_second_fails

/-- Kind separation: an ordinary `.session` token is never consumed
as a step-up grant. -/
theorem stepup_kind_disjoint (s : State) (token user : String)
    (h : s.sessions.find? (fun x => decide (x.1 = token)) = some (token, SessionKind.session, user)) :
    consumeStepUp s token = (s, false) := by
  simp [consumeStepUp, h]

/-- Converse: successful step-up consumption found a `.stepUp` session. -/
theorem consumeStepUp_only_stepUp (s : State) (token : String)
    (h : (consumeStepUp s token).2 = true) :
    ∃ sess ∈ s.sessions, sess.1 = token ∧ sess.2.1 = SessionKind.stepUp := by
  cases hf : s.sessions.find? (fun x => decide (x.1 = token)) with
  | none => simp [consumeStepUp, hf] at h
  | some sess =>
    have hmem : sess ∈ s.sessions := List.mem_of_find?_eq_some hf
    have htoken : sess.1 = token := by simpa using List.find?_some hf
    by_cases hk : sess.2.1 = SessionKind.stepUp
    · exact ⟨sess, hmem, htoken, hk⟩
    · have hkf : decide (sess.2.1 = SessionKind.stepUp) = false := by simp [hk]
      simp [consumeStepUp, hf, hkf] at h

end Rc.AuthAcceptance
