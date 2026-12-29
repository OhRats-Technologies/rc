import Rc.FFI
import Rc.Core
import Rc.WebAuthn

/-!
# Rc.Auth: Multi-user Passkey/WebAuthn ceremonies, hashed sessions, Ed25519 PoP API keys

- Passkeys are the human credential (no email/password or recovery flow).
- First-instance setup requires `users = []` and matching `setupToken` (when configured).
- Ceremonies are typestate (`active | consumed`): one-shot, never replayable.
- Sessions store `sha256 token` only (never plaintext tokens).
- API keys store Ed25519 public keys only; each request signs
  `encodeTagged "rc-api-pop-v1" [method, path, timestamp, nonce, sha256 body]`.
- Zero heuristic constants: `AuthPolicy` supplies all TTLs and skew bounds.
-/
namespace Rc.Auth

structure AuthPolicy where
  ceremonyTtl : WallMs
  sessionTtl : WallMs
  stepUpTtl : WallMs
  apiSkew : WallMs
  setupToken : Option String
  publicSignup : Bool
deriving DecidableEq, Repr

inductive CeremonyKind where
  | setup | register | login | stepUp
deriving DecidableEq, Repr

structure PasskeyCred where
  credId : String
  userId : String
  pubkey : ByteArray -- Ed25519 or P-256 public key (never private)
  signCount : Nat
deriving DecidableEq

structure User where
  id : String
  displayName : String
deriving DecidableEq, Repr

inductive CeremonyState where
  | active (challenge : ByteArray) (kind : CeremonyKind) (userId : Option String) (expiresAt : WallMs)
  | consumed
deriving DecidableEq

structure Session where
  tokenHash : ByteArray
  userId : String
  expiresAt : WallMs
  steppedUpUntil : Option WallMs
deriving DecidableEq

structure ApiKey where
  id : String
  userId : String
  pubkey : ByteArray
  cap : Cap
  expiresAt : Option WallMs
  revoked : Bool
deriving DecidableEq

structure AuthState where
  users : List User
  creds : List PasskeyCred
  ceremonies : List (String × CeremonyState)
  sessions : List Session
  apiKeys : List ApiKey
deriving DecidableEq

def AuthState.empty : AuthState := ⟨[], [], [], [], []⟩

def hashToken (token : String) : ByteArray := FFI.sha256 token.toUTF8

/-- Issue a one-shot ceremony. `setup` is allowed only when `users = []` and
`setupToken` matches; `register` requires `publicSignup = true`. -/
def startCeremony (pol : AuthPolicy) (st : AuthState) (now : WallMs)
    (cid : String) (challenge : ByteArray) (kind : CeremonyKind)
    (userId : Option String) (providedSetupToken : Option String) :
    Except String AuthState :=
  match kind with
  | .setup =>
      if !st.users.isEmpty then .error "setup_already_complete"
      else if pol.setupToken.isSome && pol.setupToken ≠ providedSetupToken then
        .error "setup_token_invalid"
      else
        .ok { st with ceremonies := (cid, .active challenge .setup none ⟨now.ms + pol.ceremonyTtl.ms⟩) :: st.ceremonies }
  | .register =>
      if !pol.publicSignup then .error "public_signup_disabled"
      else
        .ok { st with ceremonies := (cid, .active challenge .register none ⟨now.ms + pol.ceremonyTtl.ms⟩) :: st.ceremonies }
  | .login =>
      .ok { st with ceremonies := (cid, .active challenge .login userId ⟨now.ms + pol.ceremonyTtl.ms⟩) :: st.ceremonies }
  | .stepUp =>
      match userId with
      | none => .error "user_required"
      | some u =>
          .ok { st with ceremonies := (cid, .active challenge .stepUp (some u) ⟨now.ms + pol.ceremonyTtl.ms⟩) :: st.ceremonies }

def consumeCeremony (cs : List (String × CeremonyState)) (cid : String) :
    List (String × CeremonyState) :=
  cs.map fun p => if p.1 = cid then (p.1, .consumed) else p

/-- Architectural public key sizes: 32-byte Ed25519 or 65-byte uncompressed P-256 (`0x04 ‖ x ‖ y`). -/
def validPasskeyPubkey (pk : ByteArray) : Bool :=
  decide (pk.size = 32) || (decide (pk.size = 65) && decide (pk.data.getD 0 0 = 0x04))

/-- Verify passkey assertion signature: Ed25519 (32 B key) or WebAuthn ECDSA P-256
(65 B uncompressed point over `sha256 signedData`). -/
def verifyPasskeySig (pk signedData sig : ByteArray) : Bool :=
  if pk.size = 32 then FFI.ed25519Verify pk signedData sig
  else if pk.size = 65 && pk.data.getD 0 0 = 0x04 then
    FFI.ecdsaP256Verify pk (FFI.sha256 signedData) sig
  else false

/-- Complete a ceremony: verifies active + kind match + unexpired + signature
over the challenge (Ed25519 or WebAuthn P-256), marks the ceremony `.consumed`,
and issues a hashed session. -/
def finishSetupOrRegister (pol : AuthPolicy) (st : AuthState) (now : WallMs)
    (cid newUserId displayName credId sessionToken : String)
    (pubkey sig : ByteArray) (expectedKind : CeremonyKind) :
    Except String (AuthState × User) :=
  match (st.ceremonies.find? fun p => decide (p.1 = cid)).map Prod.snd with
  | some (.active chal kind _ exp) =>
      if kind ≠ expectedKind then .error "ceremony_kind_mismatch"
      else if exp.ms ≤ now.ms then .error "ceremony_expired"
      else if displayName.isEmpty || credId.isEmpty || !validPasskeyPubkey pubkey then .error "invalid_credential"
      else if !verifyPasskeySig pubkey chal sig then .error "bad_signature"
      else
        let u : User := ⟨newUserId, displayName⟩
        let c : PasskeyCred := ⟨credId, newUserId, pubkey, 1⟩
        let sess : Session := ⟨hashToken sessionToken, newUserId, ⟨now.ms + pol.sessionTtl.ms⟩, some ⟨now.ms + pol.stepUpTtl.ms⟩⟩
        let st' : AuthState := { st with
          users := u :: st.users
          creds := c :: st.creds
          ceremonies := consumeCeremony st.ceremonies cid
          sessions := sess :: st.sessions }
        .ok (st', u)
  | _ => .error "ceremony_not_active"

/-- Complete browser WebAuthn registration from CBOR `attestationObject`. -/
def finishSetupAttestation (pol : AuthPolicy) (st : AuthState) (now : WallMs)
    (cid newUserId displayName credId sessionToken : String)
    (attestationObj : ByteArray) (expectedKind : CeremonyKind) :
    Except String (AuthState × User) :=
  match (st.ceremonies.find? fun p => decide (p.1 = cid)).map Prod.snd with
  | some (.active _ kind _ exp) =>
      if kind ≠ expectedKind then .error "ceremony_kind_mismatch"
      else if exp.ms ≤ now.ms then .error "ceremony_expired"
      else if displayName.isEmpty || credId.isEmpty then .error "invalid_credential"
      else match WebAuthn.extractAttestationKey attestationObj with
        | none => .error "invalid_attestation_cbor"
        | some (_, pk65) =>
            let u : User := ⟨newUserId, displayName⟩
            let c : PasskeyCred := ⟨credId, newUserId, pk65, 1⟩
            let sess : Session := ⟨hashToken sessionToken, newUserId, ⟨now.ms + pol.sessionTtl.ms⟩, some ⟨now.ms + pol.stepUpTtl.ms⟩⟩
            let st' : AuthState := { st with
              users := u :: st.users
              creds := c :: st.creds
              ceremonies := consumeCeremony st.ceremonies cid
              sessions := sess :: st.sessions }
            .ok (st', u)
  | _ => .error "ceremony_not_active"

/-- Complete browser WebAuthn P-256 assertion login. -/
def finishLoginWebAuthn (pol : AuthPolicy) (st : AuthState) (now : WallMs)
    (cid credId sessionToken : String) (authData clientDataJson derSig : ByteArray) :
    Except String (AuthState × User) :=
  match (st.ceremonies.find? fun p => decide (p.1 = cid)).map Prod.snd with
  | some (.active chal .login _ exp) =>
      if exp.ms ≤ now.ms then .error "ceremony_expired"
      else match st.creds.find? fun c => decide (c.credId = credId) with
        | none => .error "unknown_credential"
        | some cred =>
            if !WebAuthn.verifyWebAuthnAssertion cred.pubkey chal authData clientDataJson derSig then
              .error "bad_webauthn_signature"
            else match st.users.find? fun u => decide (u.id = cred.userId) with
              | none => .error "unknown_user"
              | some u =>
                  let sess : Session := ⟨hashToken sessionToken, u.id, ⟨now.ms + pol.sessionTtl.ms⟩, none⟩
                  let st' : AuthState := { st with
                    ceremonies := consumeCeremony st.ceremonies cid
                    sessions := sess :: st.sessions }
                  .ok (st', u)
  | _ => .error "ceremony_not_active"

def finishLogin (pol : AuthPolicy) (st : AuthState) (now : WallMs)
    (cid credId sessionToken : String) (sig : ByteArray) :
    Except String (AuthState × User) :=
  match (st.ceremonies.find? fun p => decide (p.1 = cid)).map Prod.snd with
  | some (.active chal .login _ exp) =>
      if exp.ms ≤ now.ms then .error "ceremony_expired"
      else match st.creds.find? fun c => decide (c.credId = credId) with
        | none => .error "unknown_credential"
        | some cred =>
            if !verifyPasskeySig cred.pubkey chal sig then .error "bad_signature"
            else match st.users.find? fun u => decide (u.id = cred.userId) with
              | none => .error "unknown_user"
              | some u =>
                  let sess : Session := ⟨hashToken sessionToken, u.id, ⟨now.ms + pol.sessionTtl.ms⟩, none⟩
                  let st' : AuthState := { st with
                    ceremonies := consumeCeremony st.ceremonies cid
                    sessions := sess :: st.sessions }
                  .ok (st', u)
  | _ => .error "ceremony_not_active"

/-- Resolve a cookie session token (hashes input, checks expiry). -/
def verifySession (st : AuthState) (now : WallMs) (token : String) : Option Session :=
  let h := hashToken token
  st.sessions.find? fun s => decide (s.tokenHash = h ∧ now.ms < s.expiresAt.ms)

def logoutSession (st : AuthState) (token : String) : AuthState :=
  let h := hashToken token
  { st with sessions := st.sessions.filter fun s => decide (s.tokenHash ≠ h) }

/-- Canonical Ed25519 API-key proof-of-possession payload. -/
def apiPopPayload (method path : String) (ts : WallMs) (nonce : String)
    (body : ByteArray) : ByteArray :=
  encodeTagged "rc-api-pop-v1"
    [method.toUTF8, path.toUTF8, encodeNat ts.ms, nonce.toUTF8, FFI.sha256 body]

def verifyApiKey (pol : AuthPolicy) (st : AuthState) (now : WallMs)
    (keyId method path : String) (ts : WallMs) (nonce : String)
    (body sig : ByteArray) : Option ApiKey :=
  match st.apiKeys.find? fun k => decide (k.id = keyId) with
  | none => none
  | some k =>
      let notExp := match k.expiresAt with | none => true | some e => decide (now.ms < e.ms)
      let skewOk := decide (ts.ms ≤ now.ms + pol.apiSkew.ms ∧ now.ms ≤ ts.ms + pol.apiSkew.ms)
      if !k.revoked && notExp && skewOk &&
         FFI.ed25519Verify k.pubkey (apiPopPayload method path ts nonce body) sig then
        some k
      else none

/-! ### Theorems -/

theorem setup_rejected_when_users_exist {pol : AuthPolicy} {st : AuthState}
    {now : WallMs} {cid : String} {chal : ByteArray} {tok : Option String}
    (h : st.users ≠ []) :
    startCeremony pol st now cid chal .setup none tok = .error "setup_already_complete" := by
  cases hu : st.users with
  | nil => exact absurd hu h
  | cons _ _ => simp [startCeremony, hu]

theorem expired_session_never_verified {st : AuthState} {now : WallMs} {tok : String}
    {s : Session} (hv : verifySession st now tok = some s) :
    now.ms < s.expiresAt.ms := by
  unfold verifySession at hv
  have hpred := List.find?_some hv
  simp only [decide_eq_true_eq] at hpred
  exact hpred.2

theorem revoked_apikey_never_verified {pol : AuthPolicy} {st : AuthState}
    {now ts : WallMs} {kid m p n : String} {b sig : ByteArray} {k : ApiKey}
    (hv : verifyApiKey pol st now kid m p ts n b sig = some k) :
    k.revoked = false := by
  unfold verifyApiKey at hv
  cases hf : st.apiKeys.find? fun x => decide (x.id = kid) with
  | none => simp [hf] at hv
  | some k0 =>
    simp only [hf] at hv
    by_cases hr : k0.revoked = true
    · simp [hr] at hv
    · have hrf : k0.revoked = false := Bool.eq_false_iff.mpr hr
      cases he : k0.expiresAt with
      | none => simp [he] at hv; rcases hv with ⟨-, rfl⟩; exact hrf
      | some e => simp [he] at hv; rcases hv with ⟨-, rfl⟩; exact hrf

end Rc.Auth
