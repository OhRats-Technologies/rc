import Rc.FFI
import Rc.Core
import Rc.WebAuthn

/-!
# Rc.Auth: Multi-user Passkey/WebAuthn state, hashed sessions, Ed25519 PoP API keys

- Passkeys are the human credential; WebAuthn ceremony verification lives in
  `Rc.AuthCeremony` and requires origin/RP/UP/UV/challenge binding.
- Sessions store `sha256 token` only; tokens are always independent CSPRNG draws.
- API keys store Ed25519 public keys only and sign exact method/path/ts/nonce/body.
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
  allowOpenSetup : Bool
  turnstileSecret : Option String
  turnstileSiteKey : Option String
  controlKeyTtl : WallMs
deriving DecidableEq, Repr

inductive CeremonyKind where
  | setup | register | login | stepUp
deriving DecidableEq, Repr

structure PasskeyCred where
  credId : String
  userId : String
  pubkey : ByteArray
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

structure ControlKey where
  keyId : String
  userId : String
  pubkey : ByteArray
  expiresAt : WallMs
deriving DecidableEq

structure ControlAuth where
  id : String
  userId : String
  keyId : String
  pubkey : ByteArray
  ceremonyId : String
  expiresAt : WallMs
deriving DecidableEq

structure AuthState where
  users : List User
  creds : List PasskeyCred
  ceremonies : List (String × CeremonyState)
  sessions : List Session
  apiKeys : List ApiKey
  controlKeys : List ControlKey
  controlAuths : List ControlAuth
deriving DecidableEq

def AuthState.empty : AuthState := ⟨[], [], [], [], [], [], []⟩

def hashToken (token : String) : ByteArray := FFI.sha256 token.toUTF8

/-- Constant-time hash comparison: fixed 32-byte SHA-256 digest XOR fold with no early exit. -/
def ctHashEq (a b : ByteArray) : Bool :=
  let ha := FFI.sha256 a
  let hb := FFI.sha256 b
  (List.range 32).foldl (fun acc i =>
    acc ||| ((ha.data.getD i 0 ^^^ hb.data.getD i 0).toNat)) 0 == 0

def validPasskeyPubkey (pk : ByteArray) : Bool :=
  decide (pk.size = 32) || (decide (pk.size = 65) && decide (pk.data.getD 0 0 = 0x04))

def pruneCeremonies (now : WallMs) (cs : List (String × CeremonyState)) : List (String × CeremonyState) :=
  cs.filter fun p => match p.2 with
    | .active _ _ _ exp => decide (now.ms < exp.ms)
    | .consumed => false

def startCeremony (pol : AuthPolicy) (st : AuthState) (now : WallMs)
    (cid : String) (challenge : ByteArray) (kind : CeremonyKind)
    (userId : Option String) (providedSetupToken : Option String) :
    Except String AuthState :=
  let st := { st with ceremonies := pruneCeremonies now st.ceremonies }
  match kind with
  | .setup =>
      if !st.users.isEmpty then .error "setup_already_complete"
      else
        match pol.setupToken, providedSetupToken with
        | some expected, some provided =>
            if ctHashEq expected.toUTF8 provided.toUTF8 then
              .ok { st with ceremonies := (cid, .active challenge .setup none ⟨now.ms + pol.ceremonyTtl.ms⟩) :: st.ceremonies }
            else .error "setup_token_invalid"
        | none, _ =>
            if pol.allowOpenSetup then
              .ok { st with ceremonies := (cid, .active challenge .setup none ⟨now.ms + pol.ceremonyTtl.ms⟩) :: st.ceremonies }
            else .error "setup_token_required"
        | some _, none => .error "setup_token_invalid"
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

def withSessionStepUp (ss : List Session) (token userId : String) (untilMs : WallMs) : List Session :=
  let th := hashToken token
  ss.map fun s => if s.tokenHash = th ∧ s.userId = userId then { s with steppedUpUntil := some untilMs } else s

/-- Resolve a cookie session token (hashes input, checks expiry). Only human flows mint `Session`. -/
def verifySession (st : AuthState) (now : WallMs) (token : String) : Option Session :=
  let h := hashToken token
  st.sessions.find? fun s => decide (s.tokenHash = h ∧ now.ms < s.expiresAt.ms)

def sessionSteppedUp (s : Session) (now : WallMs) : Bool :=
  match s.steppedUpUntil with
  | some e => now.ms < e.ms
  | none => false

def logoutSession (st : AuthState) (token : String) : AuthState :=
  let h := hashToken token
  { st with sessions := st.sessions.filter fun s => decide (s.tokenHash ≠ h) }

/-- Canonical Ed25519 API-key proof-of-possession payload (exact method/path/ts/nonce/body hash). -/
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

private theorem foldl_const_zero (l : List Nat) :
    l.foldl (fun acc _ => acc) 0 = 0 := by
  induction l with
  | nil => rfl
  | cons _ t ih => exact ih

theorem ctHashEq_refl (a : ByteArray) : ctHashEq a a = true := by
  simp [ctHashEq] <;> exact foldl_const_zero (List.range 32)

theorem setup_rejected_when_users_exist {pol : AuthPolicy} {st : AuthState}
    {now : WallMs} {cid : String} {chal : ByteArray} {tok : Option String}
    (h : st.users ≠ []) :
    startCeremony pol st now cid chal .setup none tok = .error "setup_already_complete" := by
  cases hu : st.users with
  | nil => exact absurd hu h
  | cons _ _ => simp [startCeremony, hu]

theorem setup_needs_token_or_policy {pol : AuthPolicy} {st : AuthState}
    {now : WallMs} {cid : String} {chal : ByteArray}
    (hempty : st.users = []) (hpol : pol.allowOpenSetup = false)
    (hst : pol.setupToken = none) :
    startCeremony pol st now cid chal .setup none none = .error "setup_token_required" := by
  simp [startCeremony, hempty, hpol, hst]

theorem expired_session_never_verified {st : AuthState} {now : WallMs} {tok : String}
    {s : Session} (hv : verifySession st now tok = some s) :
    now.ms < s.expiresAt.ms := by
  unfold verifySession at hv
  have hpred := List.find?_some hv
  simp only [decide_eq_true_eq] at hpred
  exact hpred.2

theorem sessionSteppedUp_false_when_none (s : Session) (now : WallMs)
    (h : s.steppedUpUntil = none) : sessionSteppedUp s now = false := by
  simp [sessionSteppedUp, h]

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
