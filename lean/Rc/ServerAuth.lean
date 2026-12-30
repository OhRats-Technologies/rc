import Rc.Core
import Rc.Http
import Rc.Json
import Rc.Auth
import Rc.AuthCeremony
import Rc.AuthControl
import Rc.Domain
import Rc.WebAuthn
import Rc.ServerWeb
import Rc.ServerTypes
import Rc.Turnstile

/-!
# Rc.ServerAuth: WebAuthn-only setup/signup/login, step-up, control-key, API-key handlers
Pure handlers; no raw-signature fallback. Sessions mint only via `Rc.AuthCeremony` /
`Rc.AuthControl`. Turnstile siteverify is IO in the `Server.lean` shell, passed in as a proof.
-/
namespace Rc.ServerAuth

def errJson := ServerWeb.errJson

/-! ### Fresh-identifier draws -/

/-- Draw three independent identifiers (user suffix, session token, workspace
suffix) from the de-duplicated fresh pool. -/
def registrationIds (pool : List String) : String × String × String :=
  let (a, p1) := ServerTypes.drawFresh (ServerTypes.dedupStrings pool)
  let (b, p2) := ServerTypes.drawFresh p1
  let (c, _) := ServerTypes.drawFresh p2
  (a, b, c)

private theorem registrationIds_cons3 {pool : List String} {x y z : String}
    {zs : List String}
    (h : ServerTypes.dedupStrings pool = x :: y :: z :: zs) :
    registrationIds pool = (x, y, z) := by
  simp [registrationIds, h, ServerTypes.drawFresh]

private theorem registrationIds_triple_ne {pool : List String}
    (hlen : 3 ≤ (ServerTypes.dedupStrings pool).length) :
    (registrationIds pool).1 ≠ (registrationIds pool).2.1 ∧
      (registrationIds pool).2.1 ≠ (registrationIds pool).2.2 ∧
      (registrationIds pool).1 ≠ (registrationIds pool).2.2 := by
  cases hq : ServerTypes.dedupStrings pool with
  | nil => simp [hq] at hlen
  | cons x xs =>
      cases xs with
      | nil => simp [hq] at hlen
      | cons y ys =>
          cases ys with
          | nil => simp [hq] at hlen
          | cons z zs =>
              rw [registrationIds_cons3 hq]
              have hnd := ServerTypes.dedupStrings_nodup pool
              rw [hq] at hnd
              have hx : x ∉ (y :: z :: zs) := (List.nodup_cons.mp hnd).1
              have hy : y ∉ (z :: zs) := (List.nodup_cons.mp (List.nodup_cons.mp hnd).2).1
              refine ⟨?_, ?_, ?_⟩
              · intro heq
                change x = y at heq
                exact hx (by rw [heq]; exact List.mem_cons_self)
              · intro heq
                change y = z at heq
                exact hy (by rw [heq]; exact List.mem_cons_self)
              · intro heq
                change x = z at heq
                exact hx (by rw [heq]; exact List.mem_cons_of_mem y List.mem_cons_self)

theorem registrationIds_user_ne_session {pool : List String}
    (hlen : 3 ≤ (ServerTypes.dedupStrings pool).length) :
    (registrationIds pool).1 ≠ (registrationIds pool).2.1 :=
  (registrationIds_triple_ne hlen).1

theorem registrationIds_session_ne_workspace {pool : List String}
    (hlen : 3 ≤ (ServerTypes.dedupStrings pool).length) :
    (registrationIds pool).2.1 ≠ (registrationIds pool).2.2 :=
  (registrationIds_triple_ne hlen).2.1

theorem registrationIds_user_ne_workspace {pool : List String}
    (hlen : 3 ≤ (ServerTypes.dedupStrings pool).length) :
    (registrationIds pool).1 ≠ (registrationIds pool).2.2 :=
  (registrationIds_triple_ne hlen).2.2

/-! ### Session cookies -/

def sessionCookieHeader (tok : String) (secure : Bool) : String :=
  "rc_session=" ++ tok ++ "; HttpOnly; SameSite=Lax; Path=/" ++ (if secure then "; Secure" else "")

def clearCookieHeader (secure : Bool) : String :=
  "rc_session=; HttpOnly; SameSite=Lax; Path=/; Max-Age=0" ++ (if secure then "; Secure" else "")

theorem sessionCookieHeader_startsWith_value (tok : String) (secure : Bool) :
    (sessionCookieHeader tok secure).startsWith ("rc_session=" ++ tok) = true := by
  unfold sessionCookieHeader
  rw [String.startsWith_string_iff]
  simp only [String.toList_append]
  exact List.IsPrefix.trans (List.prefix_append _ _) (List.prefix_append _ _)

/-! ### Body field helpers -/

private def b64Field (j : Json.Value) (k : String) : Option ByteArray :=
  Json.getStr j k >>= WebAuthn.decodeBase64

private def strField (j : Json.Value) (k : String) : String :=
  (Json.getStr j k).getD ""

/-! ### Setup / public-signup registration -/

/-- Finish a `.setup`/`.register` attestation ceremony. `pubkey`/`signature`/
`turnstileToken` body fields are ignored (proof is passed in by the shell);
a `.register` with configured secret and no verified proof is rejected first. -/
def finishReg (authPol : Auth.AuthPolicy) (auth : Auth.AuthState)
    (dom : Domain.DomainState) (now : WallMs) (pool : List String) (body : String)
    (kind : Auth.CeremonyKind) (exp : WebAuthn.Expect)
    (turnstile : Option Turnstile.TurnstileProof) (secureCookie : Bool) :
    Auth.AuthState × Domain.DomainState × Http.Response :=
  match Json.parse body with
  | none => (auth, dom, errJson 400 "bad_json")
  | some j =>
      let turnstileOk := match turnstile with
        | some p => p.verified
        | none => false
      if kind = .register && !turnstileOk then
        (auth, dom, errJson 400 "turnstile_required")
      else
        let ids := registrationIds pool
        let uid := "u-" ++ ids.1
        let sessionToken := ids.2.1
        let wsHex := ids.2.2
        match b64Field j "attestationObject", b64Field j "clientDataJSON" with
        | some att, some cd =>
            match AuthCeremony.finishSetupAttestation authPol auth now
                (strField j "ceremonyId") uid (strField j "displayName")
                (strField j "credentialId") sessionToken att cd exp kind with
            | .error e => (auth, dom, errJson 401 e)
            | .ok (a', u) =>
                let d' := match Domain.createWorkspace dom ("ws-" ++ wsHex)
                    u.displayName u.id true with
                  | .ok d => d | .error _ => dom
                (a', d', Http.jsonResponse 200
                  (Json.stringify (.obj [("userId", .str u.id),
                    ("workspaceId", .str ("ws-" ++ wsHex))]))
                  [("Set-Cookie", sessionCookieHeader sessionToken secureCookie)])
        | _, _ => (auth, dom, errJson 400 "missing_webauthn_fields")

/-! ### Passkey login -/

def finishLogin (authPol : Auth.AuthPolicy) (auth : Auth.AuthState) (now : WallMs)
    (exp : WebAuthn.Expect) (sessionToken body : String) (secureCookie : Bool) :
    Auth.AuthState × Http.Response :=
  match Json.parse body with
  | none => (auth, errJson 400 "bad_json")
  | some j =>
      match b64Field j "authenticatorData", b64Field j "clientDataJSON",
            b64Field j "signature" with
      | some ad, some cd, some ds =>
          match AuthCeremony.finishLoginWebAuthn authPol auth now exp
              (strField j "ceremonyId") (strField j "credentialId")
              sessionToken ad cd ds with
          | .error e => (auth, errJson 401 e)
          | .ok (a', u) =>
              (a', Http.jsonResponse 200
                (Json.stringify (.obj [("userId", .str u.id)]))
                [("Set-Cookie", sessionCookieHeader sessionToken secureCookie)])
      | _, _, _ => (auth, errJson 400 "missing_webauthn_fields")

/-! ### Step-up (fresh passkey assertion over the cookie session) -/

def startStepUp (authPol : Auth.AuthPolicy) (auth : Auth.AuthState) (now : WallMs)
    (ceremonyId : String) (chal : ByteArray) (tok : String) :
    Auth.AuthState × Http.Response :=
  match AuthControl.mkHumanSession auth now tok with
  | none => (auth, errJson 401 "unauthorized")
  | some hs =>
      match Auth.startCeremony authPol auth now ceremonyId chal .stepUp
          (some hs.userId) none with
      | .error e => (auth, errJson 401 e)
      | .ok a' =>
          (a', Http.jsonResponse 200 (Json.stringify (.obj [
            ("ceremonyId", .str ceremonyId),
            ("challenge", .str (hexEncode chal))])))

def finishStepUpHttp (authPol : Auth.AuthPolicy) (auth : Auth.AuthState)
    (now : WallMs) (exp : WebAuthn.Expect) (tok body : String) :
    Auth.AuthState × Http.Response :=
  match Json.parse body with
  | none => (auth, errJson 400 "bad_json")
  | some j =>
      match b64Field j "authenticatorData", b64Field j "clientDataJSON",
            b64Field j "signature" with
      | some ad, some cd, some ds =>
          match AuthControl.finishStepUp authPol auth now exp tok
              (strField j "ceremonyId") (strField j "credentialId") ad cd ds with
          | .error e => (auth, errJson 401 e)
          | .ok a' => (a', Http.jsonResponse 200 "{\"steppedUp\":true}")
      | _, _, _ => (auth, errJson 400 "missing_webauthn_fields")

/-! ### Control-key authorization ceremonies -/

def startControlAuthHttp (authPol : Auth.AuthPolicy) (auth : Auth.AuthState)
    (now : WallMs) (authzId ceremonyId : String) (chal : ByteArray)
    (tok body : String) : Auth.AuthState × Http.Response :=
  match Json.parse body with
  | none => (auth, errJson 400 "bad_json")
  | some j =>
      match AuthControl.mkHumanSession auth now tok with
      | none => (auth, errJson 401 "unauthorized")
      | some hs =>
          match Json.getStr j "keyId",
                Json.getStr j "pubkey" >>= ServerWeb.hexDecode with
          | some keyId, some pk =>
              match AuthControl.startControlAuth authPol auth now authzId keyId
                  ceremonyId chal pk hs with
              | .error e => (auth, errJson 400 e)
              | .ok a' =>
                  (a', Http.jsonResponse 200 (Json.stringify (.obj [
                    ("authorizationId", .str authzId),
                    ("ceremonyId", .str ceremonyId),
                    ("keyId", .str keyId),
                    ("challenge", .str (hexEncode chal))])))
          | _, _ => (auth, errJson 400 "missing_fields")

def finishControlAuthHttp (authPol : Auth.AuthPolicy) (auth : Auth.AuthState)
    (now : WallMs) (exp : WebAuthn.Expect) (tok body : String) :
    Auth.AuthState × Http.Response :=
  match Json.parse body with
  | none => (auth, errJson 400 "bad_json")
  | some j =>
      match b64Field j "authenticatorData", b64Field j "clientDataJSON",
            b64Field j "signature" with
      | some ad, some cd, some ds =>
          match AuthControl.finishControlAuth authPol auth now exp tok
              (strField j "authorizationId") (strField j "ceremonyId")
              (strField j "credentialId") ad cd ds with
          | .error e => (auth, errJson 401 e)
          | .ok a' => (a', Http.jsonResponse 200 "{\"authorized\":true}")
      | _, _, _ => (auth, errJson 400 "missing_webauthn_fields")

def controlClientStatus (auth : Auth.AuthState) (now : WallMs)
    (tok keyId : String) : Http.Response :=
  match AuthControl.mkHumanSession auth now tok with
  | none => errJson 401 "unauthorized"
  | some hs =>
      match AuthControl.findActiveControlKey auth now hs.userId keyId with
      | some ck =>
          Http.jsonResponse 200 (Json.stringify (.obj [
            ("authorized", .bool true),
            ("expiresAt", .num (ck.expiresAt.ms : Int))]))
      | none =>
          Http.jsonResponse 200 (Json.stringify (.obj [
            ("authorized", .bool false), ("expiresAt", .num 0)]))

/-! ### API keys (human-session principals only) -/

/-- API-key list/create. `keyId` is the shell's fresh draw used as the new key
id suffix on POST. POST additionally requires step-up evidence at the dispatch
boundary in the caller; this handler itself refuses API-key principals. -/
def handleTokens (auth : Auth.AuthState) (pr : ServerTypes.Principal)
    (keyId : String) (req : Http.Request) : Auth.AuthState × Http.Response :=
  match pr with
  | .apiKey _ => (auth, errJson 403 "human_session_required")
  | .session _ sess =>
      if req.method = .POST then
        let pk := (Json.parse req.body >>= fun j =>
          Json.getStr j "pubkey" >>= ServerWeb.hexDecode).getD ByteArray.empty
        if pk.size ≠ 32 then (auth, errJson 400 "invalid_ed25519_pubkey")
        else
          let k : Auth.ApiKey := ⟨"key-" ++ keyId, sess.userId, pk, Cap.operator, none, false⟩
          ({ auth with apiKeys := k :: auth.apiKeys },
            Http.jsonResponse 201 (Json.stringify (.obj [("id", .str k.id)])))
      else
        let ks := auth.apiKeys.filter fun k => decide (k.userId = sess.userId ∧ !k.revoked)
        let arr := ks.map fun k => Json.Value.obj [("id", .str k.id)]
        (auth, Http.jsonResponse 200 (Json.stringify (.obj [("keys", .arr arr)])))

def handleToken (auth : Auth.AuthState) (pr : ServerTypes.Principal)
    (keyId : String) (req : Http.Request) : Auth.AuthState × Http.Response :=
  match pr with
  | .apiKey _ => (auth, errJson 403 "human_session_required")
  | .session _ sess =>
      if req.method = .DELETE then
        let ks := auth.apiKeys.map fun k =>
          if k.id = keyId ∧ k.userId = sess.userId then { k with revoked := true } else k
        ({ auth with apiKeys := ks }, Http.jsonResponse 200 "{\"revoked\":true}")
      else (auth, errJson 405 "method_not_allowed")

/-! ### Theorems -/

theorem apiKey_cannot_mint {auth : Auth.AuthState} {k : Auth.ApiKey}
    {keyId : String} {req : Http.Request} :
    (handleTokens auth (.apiKey k) keyId req).2.status = 403 := by
  simp [handleTokens, errJson, ServerWeb.errJson, Http.jsonResponse, Http.mkResponse]

theorem apiKey_cannot_revoke {auth : Auth.AuthState} {k : Auth.ApiKey}
    {keyId : String} {req : Http.Request} :
    (handleToken auth (.apiKey k) keyId req).2.status = 403 := by
  simp [handleToken, errJson, ServerWeb.errJson, Http.jsonResponse, Http.mkResponse]

end Rc.ServerAuth
