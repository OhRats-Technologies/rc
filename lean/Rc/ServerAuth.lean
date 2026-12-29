import Rc.Core
import Rc.Http
import Rc.Json
import Rc.Auth
import Rc.Domain
import Rc.WebAuthn
import Rc.ServerWeb

/-!
# Rc.ServerAuth: Setup, Public Signup, and Passkey Login HTTP handlers
-/
namespace Rc.ServerAuth

def errJson := ServerWeb.errJson

def finishReg (authPol : Auth.AuthPolicy) (auth : Auth.AuthState) (dom : Domain.DomainState)
    (now : WallMs) (freshHex body : String) (kind : Auth.CeremonyKind) :
    Auth.AuthState × Domain.DomainState × Http.Response :=
  match Json.parse body with
  | none => (auth, dom, errJson 400 "bad_json")
  | some j =>
      let cid := (Json.getStr j "ceremonyId").getD ""
      let name := (Json.getStr j "displayName").getD ""
      let credId := (Json.getStr j "credentialId").getD ""
      let uid := "u-" ++ freshHex
      let res :=
        match Json.getStr j "attestationObject" >>= WebAuthn.decodeBase64 with
        | some att => Auth.finishSetupAttestation authPol auth now cid uid name credId freshHex att kind
        | none =>
            let pk := (Json.getStr j "pubkey").bind ServerWeb.hexDecode |>.getD ByteArray.empty
            let sig := (Json.getStr j "signature").bind ServerWeb.hexDecode |>.getD ByteArray.empty
            Auth.finishSetupOrRegister authPol auth now cid uid name credId freshHex pk sig kind
      match res with
      | .error e => (auth, dom, errJson 401 e)
      | .ok (a', u) =>
          let d' := match Domain.createWorkspace dom ("ws-" ++ u.id) u.displayName u.id true with
            | .ok d => d | .error _ => dom
          let cookie := s!"rc_session={freshHex}; HttpOnly; SameSite=Lax; Path=/"
          (a', d', Http.jsonResponse 200 (Json.stringify (.obj [("userId", .str u.id), ("workspaceId", .str ("ws-" ++ u.id))]))
            [("Set-Cookie", cookie)])

def finishLogin (authPol : Auth.AuthPolicy) (auth : Auth.AuthState)
    (now : WallMs) (freshHex body : String) : Auth.AuthState × Http.Response :=
  match Json.parse body with
  | none => (auth, errJson 400 "bad_json")
  | some j =>
      let cid := (Json.getStr j "ceremonyId").getD ""
      let credId := (Json.getStr j "credentialId").getD ""
      let res :=
        match Json.getStr j "authenticatorData" >>= WebAuthn.decodeBase64,
              Json.getStr j "clientDataJSON" >>= WebAuthn.decodeBase64,
              Json.getStr j "signature" >>= WebAuthn.decodeBase64 with
        | some ad, some cd, some ds =>
            Auth.finishLoginWebAuthn authPol auth now cid credId freshHex ad cd ds
        | _, _, _ =>
            let sig := (Json.getStr j "signature").bind ServerWeb.hexDecode |>.getD ByteArray.empty
            Auth.finishLogin authPol auth now cid credId freshHex sig
      match res with
      | .error e => (auth, errJson 401 e)
      | .ok (a', u) =>
          let cookie := s!"rc_session={freshHex}; HttpOnly; SameSite=Lax; Path=/"
          (a', Http.jsonResponse 200 (Json.stringify (.obj [("userId", .str u.id)])) [("Set-Cookie", cookie)])

def handleTokens (auth : Auth.AuthState) (uid freshHex : String) (isHuman : Bool)
    (req : Http.Request) : Auth.AuthState × Http.Response :=
  if !isHuman then (auth, errJson 403 "human_session_required")
  else if req.method = .POST then
    let pk := (Json.parse req.body >>= fun j => Json.getStr j "pubkey" >>= ServerWeb.hexDecode).getD ByteArray.empty
    if pk.size ≠ 32 then (auth, errJson 400 "invalid_ed25519_pubkey")
    else
      let k : Auth.ApiKey := ⟨"key-" ++ freshHex, uid, pk, Cap.operator, none, false⟩
      ({ auth with apiKeys := k :: auth.apiKeys },
        Http.jsonResponse 201 (Json.stringify (.obj [("id", .str k.id)])))
  else
    let ks := auth.apiKeys.filter fun k => decide (k.userId = uid ∧ !k.revoked)
    let arr := ks.map fun k => Json.Value.obj [("id", .str k.id)]
    (auth, Http.jsonResponse 200 (Json.stringify (.obj [("keys", .arr arr)])))

def handleToken (auth : Auth.AuthState) (uid keyId : String) (isHuman : Bool)
    (req : Http.Request) : Auth.AuthState × Http.Response :=
  if !isHuman then (auth, errJson 403 "human_session_required")
  else if req.method = .DELETE then
    let ks := auth.apiKeys.map fun k => if k.id = keyId ∧ k.userId = uid then { k with revoked := true } else k
    ({ auth with apiKeys := ks }, Http.jsonResponse 200 "{\"revoked\":true}")
  else (auth, errJson 405 "method_not_allowed")

end Rc.ServerAuth
