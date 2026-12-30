import Rc.AuthCeremony

/-!
# Rc.AuthControl: Proof-carrying human/step-up session evidence & control-key ceremonies

- `HumanSession` can only be constructed with `Auth.verifySession = some sess`
  (API keys never inhabit `Auth.sessions`, so this proves a human session).
- `StepUpSession` additionally carries `sessionSteppedUp = true` evidence.
- Sensitive pure transitions take these evidence types rather than booleans.
- Control keys are Ed25519 *public* keys registered only after a fresh WebAuthn
  `.stepUp` assertion bound to the initiating session's user.
-/
namespace Rc.AuthControl

structure HumanSession (auth : Auth.AuthState) (now : WallMs) (token : String) where
  sess : Auth.Session
  hValid : Auth.verifySession auth now token = some sess

def HumanSession.userId {auth now token} (hs : HumanSession auth now token) : String := hs.sess.userId

structure StepUpSession (auth : Auth.AuthState) (now : WallMs) (token : String) where
  toHuman : HumanSession auth now token
  hStep : Auth.sessionSteppedUp toHuman.sess now = true

def mkHumanSession (auth : Auth.AuthState) (now : WallMs) (token : String) :
    Option (HumanSession auth now token) :=
  match h : Auth.verifySession auth now token with
  | some s => some ⟨s, h⟩
  | none => none

def mkStepUpSession (auth : Auth.AuthState) (now : WallMs) (token : String) :
    Option (StepUpSession auth now token) := do
  let hs ← mkHumanSession auth now token
  if h : Auth.sessionSteppedUp hs.sess now = true then some ⟨hs, h⟩
  else none

/-- Step-up completion using a fresh WebAuthn assertion over the cookie's session. -/
def finishStepUp (pol : Auth.AuthPolicy) (st : Auth.AuthState) (now : WallMs)
    (exp : WebAuthn.Expect) (tok cid credId : String) (ad cd sig : ByteArray) :
    Except String Auth.AuthState := do
  let hs ← match mkHumanSession st now tok with
    | some h => .ok h
    | none => .error "unauthorized"
  let creds' ← AuthCeremony.verifyUserAssertion st exp now cid credId (some hs.userId) .stepUp ad cd sig
  pure { st with
    creds := creds'
    ceremonies := Auth.consumeCeremony st.ceremonies cid
    sessions := Auth.withSessionStepUp st.sessions tok hs.userId ⟨now.ms + pol.stepUpTtl.ms⟩ }

/-- Begin passkey authorization of an Ed25519 control public key. Binds the WebAuthn
`.stepUp` ceremony user to the session user and binds pubkey + keyId in `controlAuths`. -/
def startControlAuth (pol : Auth.AuthPolicy) (st : Auth.AuthState) (now : WallMs)
    (authzId keyId ceremonyId : String) (challenge : ByteArray) (pk : ByteArray)
    {tok : String} (hs : HumanSession st now tok) : Except String Auth.AuthState :=
  if keyId.isEmpty then .error "invalid_key_id"
  else if pk.size ≠ 32 then .error "invalid_control_pubkey"
  else if st.controlKeys.any (fun c => decide (c.keyId = keyId) && decide (c.userId ≠ hs.userId)) then
    .error "control_key_conflict"
  else
    let ch : Auth.CeremonyState := .active challenge .stepUp (some hs.userId) ⟨now.ms + pol.ceremonyTtl.ms⟩
    let ca : Auth.ControlAuth :=
      ⟨authzId, hs.userId, keyId, pk, ceremonyId, ⟨now.ms + pol.ceremonyTtl.ms⟩⟩
    .ok { st with
      ceremonies := (ceremonyId, ch) :: st.ceremonies
      controlAuths := ca :: st.controlAuths.filter (fun x => !(x.keyId = keyId && x.userId = hs.userId)) }

/-- Complete control-key authorization with a WebAuthn `.stepUp` assertion.
Inserts only the Ed25519 *public* key into `controlKeys` and steps up the session. -/
def finishControlAuth (pol : Auth.AuthPolicy) (st : Auth.AuthState) (now : WallMs)
    (exp : WebAuthn.Expect) (tok authzId cid credId : String) (ad cd sig : ByteArray) :
    Except String Auth.AuthState := do
  let hs ← match mkHumanSession st now tok with
    | some h => .ok h
    | none => .error "unauthorized"
  let some a := st.controlAuths.find? fun a =>
      decide (a.id = authzId ∧ a.ceremonyId = cid ∧ a.userId = hs.userId ∧ now.ms < a.expiresAt.ms)
    | .error "invalid_control_auth"
  let creds' ← AuthCeremony.verifyUserAssertion st exp now cid credId (some a.userId) .stepUp ad cd sig
  let ck : Auth.ControlKey := ⟨a.keyId, a.userId, a.pubkey, ⟨now.ms + pol.controlKeyTtl.ms⟩⟩
  pure { st with
    creds := creds'
    ceremonies := Auth.consumeCeremony st.ceremonies cid
    sessions := Auth.withSessionStepUp st.sessions tok hs.userId ⟨now.ms + pol.stepUpTtl.ms⟩
    controlKeys := ck :: st.controlKeys.filter (fun c => !(c.keyId = a.keyId && c.userId = a.userId))
    controlAuths := st.controlAuths.filter (fun x => x.id ≠ a.id) }

/-- Look up an active (unexpired, well-formed) control key of `uid`. -/
def findActiveControlKey (st : Auth.AuthState) (now : WallMs) (uid keyId : String) :
    Option Auth.ControlKey :=
  st.controlKeys.find? fun c =>
    decide (c.keyId = keyId ∧ c.userId = uid ∧ now.ms < c.expiresAt.ms ∧ c.pubkey.size = 32)

def activeControlKeys (st : Auth.AuthState) (now : WallMs) (uid : String) : List Auth.ControlKey :=
  st.controlKeys.filter fun c =>
    decide (c.userId = uid ∧ now.ms < c.expiresAt.ms ∧ c.pubkey.size = 32)

/-! ### Theorems -/

theorem mkHumanSession_sound {auth now tok ev}
    (_h : mkHumanSession auth now tok = some ev) :
    Auth.verifySession auth now tok = some ev.sess := by
  exact ev.hValid

theorem stepUpSession_is_human_and_stepped {auth now tok}
    (ev : StepUpSession auth now tok) :
    Auth.verifySession auth now tok = some ev.toHuman.sess ∧
      Auth.sessionSteppedUp ev.toHuman.sess now = true :=
  ⟨ev.toHuman.hValid, ev.hStep⟩

theorem startControlAuth_rejects_non_ed25519 {pol : Auth.AuthPolicy} {st : Auth.AuthState}
    {now : WallMs} {authzId keyId cid tok : String} {pk : ByteArray}
    {hs : HumanSession st now tok} (hpk : pk.size ≠ 32) (hne : keyId.isEmpty = false) :
    startControlAuth pol st now authzId keyId cid ByteArray.empty pk hs =
      .error "invalid_control_pubkey" := by
  simp [startControlAuth, hpk, hne]

theorem findActiveControlKey_unexpired {st now uid keyId ck}
    (h : findActiveControlKey st now uid keyId = some ck) :
    ck.userId = uid ∧ ck.keyId = keyId ∧ now.ms < ck.expiresAt.ms := by
  unfold findActiveControlKey at h
  have hp := List.find?_some h
  simp only [decide_eq_true_eq] at hp
  grind

end Rc.AuthControl
