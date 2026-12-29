import Rc.Core
import Rc.Http
import Rc.Json
import Rc.Domain
import Rc.OAuthMcp
import Rc.ServerWebCss
import Rc.ServerWebJs

/-!
# Rc.ServerWeb: Restrained, state-driven TUI-first Browser UI (`--or-*` tokens)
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

def rcMarkSvg (px : Nat) : String :=
  s!"<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 512 512\" width=\"{px}\" height=\"{px}\" role=\"img\" aria-label=\"RC\">" ++
  "<rect width=\"512\" height=\"512\" fill=\"#634936\"/>" ++
  "<rect x=\"64\" y=\"68\" width=\"84\" height=\"24\" fill=\"#F4F3DF\" stroke=\"#1D1D1B\" stroke-width=\"10\"/>" ++
  "<rect x=\"166\" y=\"68\" width=\"84\" height=\"24\" fill=\"#F4F3DF\" stroke=\"#1D1D1B\" stroke-width=\"10\"/>" ++
  "<rect x=\"268\" y=\"68\" width=\"84\" height=\"24\" fill=\"#1D1D1B\"/>" ++
  "<rect x=\"370\" y=\"68\" width=\"78\" height=\"24\" fill=\"#1D1D1B\" opacity=\"0.45\"/>" ++
  "<text x=\"256\" y=\"382\" text-anchor=\"middle\" font-family=\"'JetBrains Mono','SF Mono',ui-monospace,monospace\" " ++
  "font-size=\"292\" font-weight=\"700\" letter-spacing=\"-6\" fill=\"#F4F3DF\" stroke=\"#1D1D1B\" stroke-width=\"22\" " ++
  "paint-order=\"stroke fill\" stroke-linejoin=\"round\">rc</text></svg>"

/-- Exclusive 3-state Browser UI: Setup -> Sign-in -> Flat TUI Workspace. -/
def browserViewerHtml : String :=
  "<!doctype html><html lang=\"en\" class=\"dark\"><head><meta charset=\"utf-8\">" ++
  "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">" ++
  "<title>RC</title><style>" ++ ServerWebCss.stylesheet ++ "</style></head><body>" ++
  -- State 1: First-Instance Setup
  "<main id=\"view-setup\" class=\"auth-shell\" hidden><div class=\"ohrats-grid\"></div>" ++
  "<div class=\"auth-content\"><div class=\"brand\">" ++ rcMarkSvg 32 ++ "<span>RC</span></div>" ++
  "<h1 class=\"auth-title\">Set up RC</h1>" ++
  "<p class=\"meta\">Create the owner passkey for this instance.</p>" ++
  "<form id=\"setupForm\" class=\"auth-form\">" ++
  "<div class=\"field\"><label for=\"setupName\">Display name</label>" ++
  "<input id=\"setupName\" placeholder=\"Owner\" autocomplete=\"username\"></div>" ++
  "<div class=\"field\" id=\"setupTokWrap\" hidden><label for=\"setupTok\">Setup token</label>" ++
  "<input id=\"setupTok\" type=\"password\" autocomplete=\"one-time-code\"></div>" ++
  "<details class=\"tok-opt\" id=\"setupTokOpt\"><summary>Have a setup token?</summary>" ++
  "<div class=\"field\"><label for=\"setupTokOptIn\">Setup token</label>" ++
  "<input id=\"setupTokOptIn\" type=\"password\" autocomplete=\"one-time-code\"></div></details>" ++
  "<button class=\"or-button\" id=\"setupBtn\" type=\"submit\">Create owner passkey</button>" ++
  "<p class=\"err\" id=\"setupErr\"></p></form></div></main>" ++
  -- State 2: Signed Out (Passkey Sign-In)
  "<main id=\"view-login\" class=\"auth-shell\" hidden><div class=\"ohrats-grid\"></div>" ++
  "<div class=\"auth-content\"><div class=\"brand\">" ++ rcMarkSvg 32 ++ "<span>RC</span></div>" ++
  "<h1 class=\"auth-title\">Sign in to RC</h1>" ++
  "<p class=\"meta\">Passkey authentication.</p>" ++
  "<button class=\"or-button\" id=\"loginBtn\" type=\"button\">Sign in with passkey</button>" ++
  "<p class=\"err\" id=\"loginErr\"></p>" ++
  "<div id=\"signupRow\" hidden><button class=\"text-action\" type=\"button\" onclick=\"showView('setup')\">Create an account</button></div>" ++
  "</div></main>" ++
  -- State 3: Authenticated TUI Workspace
  "<main id=\"view-app\" class=\"site-shell\" hidden>" ++
  "<aside class=\"site-sidebar\">" ++
  "<div class=\"site-brand\"><div class=\"brand\">" ++ rcMarkSvg 24 ++ "<span class=\"brand-label\">RC</span></div>" ++
  "<button class=\"icon-btn\" id=\"toggleSide\" aria-label=\"Toggle sidebar\">◧</button></div>" ++
  "<div class=\"sidebar-scroll\"><div class=\"sec-head\"><span>Workspaces</span>" ++
  "<button class=\"icon-btn\" id=\"addWsBtn\" aria-label=\"New workspace\">+</button></div>" ++
  "<div class=\"tree\" id=\"wsTree\"></div></div>" ++
  "<div class=\"sidebar-footer\"><span class=\"footer-user\" id=\"footerUser\"></span>" ++
  "<button class=\"text-action\" id=\"signOutBtn\" type=\"button\" hidden>Sign out</button></div></aside>" ++
  "<section class=\"tui-stage\"><pre id=\"screen\" tabindex=\"0\"></pre>" ++
  "<div class=\"tui-bar\"><div class=\"bar-left\"><span class=\"dot on\" id=\"barDot\"></span>" ++
  "<span id=\"barTarget\">local</span></div>" ++
  "<span class=\"bar-hints\" id=\"barState\">connecting</span></div></section></main>" ++
  "<script>" ++ ServerWebJs.script ++ "</script></body></html>"

end Rc.ServerWeb
