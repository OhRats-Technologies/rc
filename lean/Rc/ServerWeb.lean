import Rc.Core
import Rc.Http
import Rc.Json
import Rc.Domain
import Rc.OAuthMcp
import Rc.ServerWebHtml
import Rc.ServerWebTermJs
import Rc.ServerWebJs

/-!
# Rc.ServerWeb: OhRats Control Plane Browser UI + OAuth token helper
-/
namespace Rc.ServerWeb

def errJson (status : Nat) (msg : String) : Http.Response :=
  Http.jsonResponse status (Json.stringify (.obj [("error", .str msg)]))

def hexDecodeNibble (c : Char) : Option Nat :=
  if '0' ≤ c ∧ c ≤ '9' then some (c.toNat - '0'.toNat)
  else if 'a' ≤ c ∧ c ≤ 'f' then some (10 + c.toNat - 'a'.toNat)
  else if 'A' ≤ c ∧ c ≤ 'F' then some (10 + c.toNat - 'A'.toNat)
  else none

def hexDecodeChars : List Char → Option (List UInt8)
  | [] => some []
  | a :: b :: rest =>
      (hexDecodeNibble a).bind fun hi =>
        (hexDecodeNibble b).bind fun lo =>
          (hexDecodeChars rest).map fun tl => ((hi * 16 + lo).toUInt8) :: tl
  | _ => none

def hexDecode (s : String) : Option ByteArray :=
  (hexDecodeChars s.toList).map List.toByteArray

def handleOAuthToken (oauthPol : OAuthMcp.OAuthPolicy) (oauth : OAuthMcp.OAuthState)
    (now : WallMs) (freshHex : String) (body : String) :
    OAuthMcp.OAuthState × Http.Response :=
  match Json.parse body with
  | none => (oauth, errJson 400 "bad_json")
  | some j =>
      let gt := (Json.getStr j "grant_type").getD "refresh_token"
      if gt = "authorization_code" then
        let code := (Json.getStr j "code").getD ""
        let cid := (Json.getStr j "client_id").getD ""
        let ver := (Json.getStr j "code_verifier").getD ""
        match OAuthMcp.exchangeAuthCode oauthPol oauth now code cid ver
            ("fam-" ++ freshHex) ("at-" ++ freshHex) ("rt-" ++ freshHex) with
        | .error e => (oauth, errJson 400 e)
        | .ok (o', _) =>
            (o', Http.jsonResponse 200 (Json.stringify (.obj [
              ("access_token", .str ("at-" ++ freshHex)),
              ("refresh_token", .str ("rt-" ++ freshHex)),
              ("token_type", .str "Bearer")])))
      else
        let refTok := (Json.getStr j "refresh_token").getD ""
        let (o', res) := OAuthMcp.rotateRefreshWithRevoke oauthPol oauth now refTok
          ("at-" ++ freshHex) ("rt-" ++ freshHex)
        match res with
        | .error e => (o', errJson 400 e)
        | .ok _ => (o', Http.jsonResponse 200 (Json.stringify (.obj [
            ("access_token", .str ("at-" ++ freshHex)),
            ("refresh_token", .str ("rt-" ++ freshHex))])))

def browserViewerHtml : String :=
  ServerWebHtml.document (ServerWebTermJs.script ++ ServerWebJs.script)

end Rc.ServerWeb
