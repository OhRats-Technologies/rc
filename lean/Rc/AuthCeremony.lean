import Rc.Auth

/-!
# Rc.AuthCeremony: Full WebAuthn ceremony completion with clone-counter tracking

Only entry points for minting human sessions on passkey setup/signup/login.
Every path verifies `clientDataJSON` (type/origin/challenge) and `authData`
(RP ID hash, UP/UV flags, signCount clone check) via `Rc.WebAuthn`.
-/
namespace Rc.AuthCeremony

def bumpCredSignCount (creds : List Auth.PasskeyCred) (credId : String) (n : Nat) : List Auth.PasskeyCred :=
  creds.map fun c => if c.credId = credId then { c with signCount := max c.signCount n } else c

/-- Spec WebAuthn signCount clone check: enforced only when both counts are non-zero. -/
def signCountFresh (stored presented : Nat) : Bool :=
  !(stored > 0 && presented > 0 && presented ≤ stored)

/-- Shared full WebAuthn assertion verification for an existing user credential
(`expectedUser` pins both ceremony userId and credential userId). -/
def verifyUserAssertion (st : Auth.AuthState) (exp : WebAuthn.Expect) (now : WallMs)
    (cid credId : String) (expectedUser : Option String) (kind : Auth.CeremonyKind)
    (authData clientDataJson derSig : ByteArray) : Except String (List Auth.PasskeyCred) :=
  match (st.ceremonies.find? fun p => decide (p.1 = cid)).map Prod.snd with
  | some (.active chal ckind cu expMs) =>
      if ckind ≠ kind then .error "ceremony_kind_mismatch"
      else if expMs.ms ≤ now.ms then .error "ceremony_expired"
      else if cu ≠ expectedUser then .error "user_mismatch"
      else
        match st.creds.find? fun c => decide (c.credId = credId) with
        | none => .error "unknown_credential"
        | some cred =>
            if expectedUser.isSome && expectedUser ≠ some cred.userId then .error "user_mismatch"
            else match WebAuthn.authDataCheck exp false authData with
            | none => .error "invalid_auth_data"
            | some cnt =>
                if !signCountFresh cred.signCount cnt then .error "clone_detected"
                else if !WebAuthn.verifyAssertionFull exp cred.pubkey chal authData clientDataJson derSig then
                  .error "bad_webauthn_signature"
                else .ok (bumpCredSignCount st.creds credId cnt)
  | _ => .error "ceremony_not_active"

/-- Complete browser WebAuthn registration with full clientData/authData checks
and credential ID match + uniqueness. Session is fresh-stepped-up. -/
def finishSetupAttestation (pol : Auth.AuthPolicy) (st : Auth.AuthState) (now : WallMs)
    (cid newUserId displayName credId sessionToken : String)
    (attestationObj clientDataJson : ByteArray) (exp : WebAuthn.Expect) (expectedKind : Auth.CeremonyKind) :
    Except String (Auth.AuthState × Auth.User) :=
  match (st.ceremonies.find? fun p => decide (p.1 = cid)).map Prod.snd with
  | some (.active chal kind _ expMs) =>
      if kind ≠ expectedKind then .error "ceremony_kind_mismatch"
      else if expMs.ms ≤ now.ms then .error "ceremony_expired"
      else if kind = .setup && !st.users.isEmpty then .error "setup_already_complete"
      else if displayName.isEmpty || credId.isEmpty || newUserId.isEmpty then .error "invalid_credential"
      else if st.creds.any (fun c => decide (c.credId = credId)) then .error "duplicate_credential"
      else match WebAuthn.verifyRegistration exp chal attestationObj clientDataJson with
        | none => .error "invalid_attestation"
        | some (attestedCredId, pk65) =>
            if WebAuthn.encodeBase64Url attestedCredId ≠ credId then .error "credential_id_mismatch"
            else if !Auth.validPasskeyPubkey pk65 then .error "invalid_credential"
            else
              let u : Auth.User := ⟨newUserId, displayName⟩
              let c : Auth.PasskeyCred := ⟨credId, newUserId, pk65, 1⟩
              let sess : Auth.Session := ⟨Auth.hashToken sessionToken, newUserId, ⟨now.ms + pol.sessionTtl.ms⟩,
                some ⟨now.ms + pol.stepUpTtl.ms⟩⟩
              let st' : Auth.AuthState := { st with
                users := u :: st.users
                creds := c :: st.creds
                ceremonies := Auth.consumeCeremony st.ceremonies cid
                sessions := sess :: st.sessions }
              .ok (st', u)
  | _ => .error "ceremony_not_active"

/-- Complete browser WebAuthn assertion login (fresh UV passkey → `steppedUpUntil`). -/
def finishLoginWebAuthn (pol : Auth.AuthPolicy) (st : Auth.AuthState) (now : WallMs)
    (exp : WebAuthn.Expect) (cid credId sessionToken : String)
    (authData clientDataJson derSig : ByteArray) :
    Except String (Auth.AuthState × Auth.User) :=
  match verifyUserAssertion st exp now cid credId none .login authData clientDataJson derSig with
  | .error e => .error e
  | .ok creds' =>
      match st.creds.find? fun c => decide (c.credId = credId) with
      | none => .error "unknown_credential"
      | some cred =>
          match st.users.find? fun u => decide (u.id = cred.userId) with
          | none => .error "unknown_user"
          | some u =>
              let sess : Auth.Session := ⟨Auth.hashToken sessionToken, u.id, ⟨now.ms + pol.sessionTtl.ms⟩,
                some ⟨now.ms + pol.stepUpTtl.ms⟩⟩
              let st' : Auth.AuthState := { st with
                creds := creds'
                ceremonies := Auth.consumeCeremony st.ceremonies cid
                sessions := sess :: st.sessions }
              .ok (st', u)

/-! ### Theorems -/

theorem signCount_replay_rejected {stored n : Nat} (h : stored > 0) (hn : 0 < n) (hle : n ≤ stored) :
    signCountFresh stored n = false := by
  simp [signCountFresh, h, hn, hle]

theorem verifyUserAssertion_sound {st : Auth.AuthState} {exp : WebAuthn.Expect} {now : WallMs}
    {cid credId : String} {expectedUser : Option String} {kind : Auth.CeremonyKind}
    {ad cd sig : ByteArray} {creds' : List Auth.PasskeyCred}
    (h : verifyUserAssertion st exp now cid credId expectedUser kind ad cd sig = .ok creds') :
    ∃ pk chal, WebAuthn.verifyAssertionFull exp pk chal ad cd sig = true := by
  unfold verifyUserAssertion at h
  split at h <;> grind

theorem login_sound {pol : Auth.AuthPolicy} {st st' : Auth.AuthState} {now : WallMs}
    {exp : WebAuthn.Expect} {cid credId tok : String} {ad cd sig : ByteArray} {u : Auth.User}
    (h : finishLoginWebAuthn pol st now exp cid credId tok ad cd sig = .ok (st', u)) :
    ∃ pk chal, WebAuthn.verifyAssertionFull exp pk chal ad cd sig = true := by
  unfold finishLoginWebAuthn at h
  cases hv : verifyUserAssertion st exp now cid credId none .login ad cd sig with
  | error e => simp [hv] at h
  | ok creds' => exact verifyUserAssertion_sound hv

theorem withSessionStepUp_mem (ss : List Auth.Session) (tok uid : String) (exp : WallMs)
    (s : Auth.Session) (hs : s ∈ ss) (ht : s.tokenHash = Auth.hashToken tok) (hu : s.userId = uid) :
    ∃ s' ∈ Auth.withSessionStepUp ss tok uid exp,
      s'.tokenHash = s.tokenHash ∧ s'.userId = uid ∧ s'.steppedUpUntil = some exp := by
  refine ⟨{ s with steppedUpUntil := some exp }, ?_, rfl, hu, rfl⟩
  refine List.mem_map.mpr ⟨s, hs, ?_⟩
  simp [ht, hu]

end Rc.AuthCeremony
