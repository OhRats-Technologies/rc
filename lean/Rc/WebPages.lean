import Rc.Core
import Rc.Auth
import Rc.Domain
import Rc.TerminalGate
import Rc.ServerWebCss
import Rc.ServerWebHtml
import Rc.Version

/-!
# Rc.WebPages: Total Lean `PageState` server-rendered Web UI (zero client-side state drift)

Every view (Setup, Sign-In, Signup, Devices, Device Detail, Workspace Access,
API, MCP, Account) is selected by a total Lean sum type `PageState` and rendered
directly from the authoritative `AuthState`, `DomainState`, and live
`TerminalGate.DevicePresence`. Offline devices cannot emit a Terminal button.
-/
namespace Rc.WebPages

def htmlEsc (s : String) : String :=
  String.ofList (s.toList.flatMap fun c =>
    match c with
    | '&' => "&amp;".toList | '<' => "&lt;".toList | '>' => "&gt;".toList
    | '"' => "&quot;".toList | '\'' => "&#39;".toList | _ => [c])

inductive PageState where
  | setup (tokenRequired : Bool)
  | login (publicSignup : Bool)
  | loginNext (publicSignup : Bool) (next : String)
  | signup (siteKey : String)
  | devices (u : Auth.User) (ws : List Domain.Workspace) (ds : List (Domain.Device × TerminalGate.DevicePresence))
  | device (u : Auth.User) (ws : List Domain.Workspace) (ds : List (Domain.Device × TerminalGate.DevicePresence))
      (dev : Domain.Device) (p : TerminalGate.DevicePresence) (origin : String)
  | access (u : Auth.User) (ws : List Domain.Workspace) (ds : List (Domain.Device × TerminalGate.DevicePresence))
      (w : Domain.Workspace) (members : List (String × String × String))
  | api (u : Auth.User) (ws : List Domain.Workspace) (ds : List (Domain.Device × TerminalGate.DevicePresence))
      (keys : List Auth.ApiKey)
  | mcp (u : Auth.User) (ws : List Domain.Workspace) (ds : List (Domain.Device × TerminalGate.DevicePresence)) (origin : String)
  | account (u : Auth.User) (ws : List Domain.Workspace) (ds : List (Domain.Device × TerminalGate.DevicePresence))
  | oauthConsent (u : Auth.User) (reqId clientName redirectUri : String) (scopes : List String) (lifetimes : List (String × Nat))

def isOnline : TerminalGate.DevicePresence → Bool
  | .online _ => true | .offline => false

def renderDeviceTermAction (d : Domain.Device) : TerminalGate.DevicePresence → String
  | .offline => ""
  | .online _ => "<button class=\"or-button\" id=\"openTermBtn\" data-dev=\"" ++ htmlEsc d.id ++ "\">Terminal</button>"

def wsNameOf (ws : List Domain.Workspace) (id : String) : String :=
  (ws.find? fun w => decide (w.id = id)).map (·.name) |>.getD "Personal"

def renderSidebar (u : Auth.User) (ws : List Domain.Workspace)
    (ds : List (Domain.Device × TerminalGate.DevicePresence)) (activeNav activeDev : String) : String :=
  let navCls (k : String) := if activeNav = k && activeDev.isEmpty then "nav-item active" else "nav-item"
  let tree := ws.foldl (fun acc w =>
    let wDevs := ds.filter fun p => decide (p.1.workspaceId = w.id)
    let devRows :=
      if wDevs.isEmpty then "<div class=\"quiet\" style=\"padding-left:24px\">No devices</div>"
      else wDevs.foldl (fun a (d, pres) =>
        let on := isOnline pres
        let act := if activeDev = d.id then " active" else ""
        a ++ "<div class=\"row-wrap\"><a class=\"dev-row" ++ act ++ "\" href=\"/devices/" ++ htmlEsc d.id ++ "\" style=\"text-decoration:none\">" ++
        "<span class=\"dot" ++ (if on then " on" else "") ++ "\"></span><span class=\"dev-name\">" ++ htmlEsc d.name ++ "</span></a>" ++
        "<button class=\"row-more\" data-devm=\"" ++ htmlEsc d.id ++ "\" data-name=\"" ++ htmlEsc d.name ++ "\" data-on=\"" ++ (if on then "1" else "0") ++ "\" aria-label=\"Device actions\">⋯</button></div>") ""
    acc ++ "<div class=\"row-wrap\"><a class=\"ws-row\" href=\"/workspaces/" ++ htmlEsc w.id ++ "/access\" style=\"text-decoration:none\">" ++
    "<span style=\"width:12px;color:var(--or-text-subtle)\">▾</span><span class=\"dev-name\">" ++ htmlEsc w.name ++ "</span></a>" ++
    "<button class=\"row-more\" data-wsm=\"" ++ htmlEsc w.id ++ "\" data-name=\"" ++ htmlEsc w.name ++ "\" aria-label=\"Workspace actions\">⋯</button></div>" ++ devRows) ""
  "<aside class=\"site-sidebar\">" ++
  "<div class=\"site-brand\"><a class=\"brand brand-mark\" href=\"/devices\" style=\"text-decoration:none;color:inherit\">" ++ ServerWebHtml.rcMarkSvg 24 ++ "<span>RC</span></a>" ++
  "<button class=\"icon-btn\" id=\"toggleSide\" aria-label=\"Toggle sidebar\">" ++ ServerWebHtml.icoSidebar ++ "</button></div>" ++
  "<div class=\"sidebar-scroll\"><div><div class=\"sec-head\"><span>Navigation</span></div><div class=\"nav-list\">" ++
  "<a class=\"" ++ navCls "devices" ++ "\" href=\"/devices\" style=\"text-decoration:none\">" ++ ServerWebHtml.icoMonitor ++ "<span class=\"nav-label\">Devices</span></a>" ++
  "<a class=\"" ++ navCls "api" ++ "\" href=\"/api\" style=\"text-decoration:none\">" ++ ServerWebHtml.icoKey ++ "<span class=\"nav-label\">API</span></a>" ++
  "<a class=\"" ++ navCls "mcp" ++ "\" href=\"/integrations/mcp\" style=\"text-decoration:none\">" ++ ServerWebHtml.icoLink ++ "<span class=\"nav-label\">MCP</span></a>" ++
  "</div></div><div class=\"ws-block\"><div class=\"sec-head\"><span>Workspaces</span>" ++
  "<button class=\"icon-btn\" id=\"addWsBtn\" aria-label=\"New workspace\">+</button></div>" ++
  "<div class=\"tree\" id=\"wsTree\">" ++ tree ++ "</div></div></div>" ++
  "<div class=\"sidebar-footer\"><a class=\"acct-btn\" href=\"/account\" style=\"text-decoration:none\">" ++ ServerWebHtml.icoUser ++
  "<span class=\"acct-name\" id=\"footerUser\">" ++ htmlEsc u.displayName ++ "</span></a>" ++
  "<button class=\"icon-btn\" id=\"signOutBtn\" aria-label=\"Sign out\" title=\"Sign out\">" ++ ServerWebHtml.icoSignOut ++ "</button></div></aside>"

def renderShell (u : Auth.User) (ws : List Domain.Workspace)
    (ds : List (Domain.Device × TerminalGate.DevicePresence)) (origin activeNav activeDev body : String) : String :=
  let wsOpts := ws.foldl (fun a w => a ++ "<option value=\"" ++ htmlEsc w.id ++ "\">" ++ htmlEsc w.name ++ "</option>") ""
  "<main class=\"site-shell\"><header class=\"mob-bar\">" ++
  "<button class=\"icon-btn\" id=\"mobMenuBtn\" type=\"button\" aria-label=\"Open navigation\">" ++ ServerWebHtml.icoSidebar ++ "</button>" ++
  "<a class=\"brand\" href=\"/devices\" style=\"text-decoration:none;color:inherit\">" ++ ServerWebHtml.rcMarkSvg 22 ++ "<span>RC</span></a>" ++
  "<span style=\"width:30px\"></span></header>" ++
  "<div class=\"mob-backdrop\" id=\"mobBackdrop\" hidden></div>" ++
  renderSidebar u ws ds activeNav activeDev ++
  "<section class=\"main-stage\"><div class=\"page\" id=\"pageRoot\">" ++ body ++ "</div></section></main>" ++
  ServerWebHtml.dialogs wsOpts (htmlEsc origin)

def renderLogin (pubSignup : Bool) (next : Option String) : String :=
  let su := if pubSignup then "<a class=\"text-action\" href=\"/signup\" style=\"text-decoration:none\">Create an account</a>" else ""
  let nxt := match next with
    | none => ""
    | some n => "<input type=\"hidden\" name=\"next\" data-next=\"" ++ htmlEsc n ++ "\" value=\"" ++ htmlEsc n ++ "\">"
  "<main class=\"auth-shell\"><div class=\"ohrats-grid\"></div><div class=\"auth-content\">" ++
  "<div class=\"brand\">" ++ ServerWebHtml.rcMarkSvg 32 ++ "<span>RC</span></div>" ++
  "<h1 class=\"auth-title\">Sign in to RC</h1><p class=\"meta\">Passkey authentication.</p>" ++
  "<button class=\"or-button full\" id=\"loginBtn\" type=\"button\">Sign in with passkey</button>" ++
  "<div style=\"display:flex;gap:16px;align-items:center\"><button class=\"text-action\" id=\"qrLoginBtn\" type=\"button\">Sign in with phone (QR)</button>" ++ su ++ "</div>" ++
  "<div class=\"qr-box\" id=\"qrBox\" hidden><div id=\"qrSvg\"></div><p class=\"meta\">Scan with your phone to sign in without Bluetooth.</p></div>" ++
  nxt ++ "<p class=\"err\" id=\"loginErr\"></p></div></main>"

def renderBody (origin : String) : PageState → String
  | .setup tokReq =>
      let tokField := if tokReq then
        "<div class=\"field\"><label for=\"setupTok\">Setup token</label><input id=\"setupTok\" type=\"password\" required></div>"
      else "<details class=\"tok-opt\"><summary>Have a setup token?</summary><div class=\"field\"><label for=\"setupTok\">Setup token</label><input id=\"setupTok\" type=\"password\"></div></details>"
      "<main class=\"auth-shell\"><div class=\"ohrats-grid\"></div><div class=\"auth-content\">" ++
      "<div class=\"brand\">" ++ ServerWebHtml.rcMarkSvg 32 ++ "<span>RC</span></div>" ++
      "<h1 class=\"auth-title\">Set up RC</h1><p class=\"meta\">Create the owner passkey for this instance.</p>" ++
      "<form id=\"setupForm\" class=\"auth-form\"><div class=\"field\"><label for=\"setupName\">Display name</label>" ++
      "<input id=\"setupName\" placeholder=\"Owner\" autocomplete=\"username\"></div>" ++ tokField ++
      "<button class=\"or-button full\" id=\"setupBtn\" type=\"submit\">Create owner passkey</button>" ++
      "<p class=\"err\" id=\"setupErr\"></p></form></div></main>"
  | .login pubSignup => renderLogin pubSignup none
  | .loginNext pubSignup next => renderLogin pubSignup (some next)
  | .signup siteKey =>
      let widget := if siteKey.isEmpty then ""
        else "<div class=\"cf-turnstile\" data-sitekey=\"" ++ htmlEsc siteKey ++ "\"></div>" ++
          "<script src=\"https://challenges.cloudflare.com/turnstile/v0/api.js\" async defer></script>"
      "<main class=\"auth-shell\"><div class=\"ohrats-grid\"></div><div class=\"auth-content\">" ++
      "<div class=\"brand\">" ++ ServerWebHtml.rcMarkSvg 32 ++ "<span>RC</span></div>" ++
      "<h1 class=\"auth-title\">Create account</h1><p class=\"meta\">Register with a passkey.</p>" ++
      "<form id=\"signupForm\" class=\"auth-form\"><div class=\"field\"><label for=\"signupName\">Display name</label>" ++
      "<input id=\"signupName\" placeholder=\"Your name\" required></div>" ++ widget ++
      "<button class=\"or-button full\" id=\"signupBtn\" type=\"submit\">Create passkey account</button>" ++
      "<a class=\"text-action\" href=\"/\" style=\"text-decoration:none\">Back to sign in</a>" ++
      "<p class=\"err\" id=\"signupErr\"></p></form></div></main>"
  | .devices u ws ds =>
      let onCnt := (ds.filter fun p => isOnline p.2).length
      let offCnt := ds.length - onCnt
      let rows := if ds.isEmpty then
        "<tr><td colspan=\"3\" class=\"meta\" style=\"padding:28px 16px\">No devices enrolled yet. Click <strong>Enroll device</strong> or run <code>rc enroll</code>.</td></tr>"
      else ds.foldl (fun a (d, p) =>
        let on := isOnline p
        a ++ "<tr data-dev-link=\"" ++ htmlEsc d.id ++ "\"><td><strong>" ++ htmlEsc d.name ++
        "</strong><span class=\"sub-txt\">" ++ htmlEsc (wsNameOf ws d.workspaceId) ++ "</span></td>" ++
        "<td><span class=\"plat-badge\">" ++ htmlEsc d.platform ++ "</span></td>" ++
        "<td><span class=\"stat-pill" ++ (if on then " on" else "") ++ "\"><span class=\"dot" ++ (if on then " on" else "") ++ "\"></span>" ++
        (if on then "ONLINE" else "OFFLINE") ++ "</span></td></tr>") ""
      let body := "<div class=\"page-head\"><div><h1 class=\"page-title\">Devices</h1></div>" ++
        "<div class=\"head-actions\"><button class=\"or-button\" id=\"enrollOpenBtn\">Enroll device</button></div></div>" ++
        "<div class=\"metrics\"><div class=\"metric\"><span class=\"metric-k\">Nodes</span><span class=\"metric-v\">" ++ toString ds.length ++ "</span></div>" ++
        "<div class=\"metric\"><span class=\"metric-k\">Online</span><span class=\"metric-v pos\">" ++ toString onCnt ++ "</span></div>" ++
        "<div class=\"metric\"><span class=\"metric-k\">Offline</span><span class=\"metric-v\">" ++ toString offCnt ++ "</span></div>" ++
        "<div class=\"metric\"><span class=\"metric-k\">Workspaces</span><span class=\"metric-v\">" ++ toString ws.length ++ "</span></div></div>" ++
        "<div class=\"tbl-wrap\"><table class=\"tbl\"><thead><tr><th>Node</th><th>Platform</th><th>Status</th></tr></thead><tbody>" ++ rows ++ "</tbody></table></div>"
      renderShell u ws ds origin "devices" "" body
  | .device u ws ds d p devOrigin =>
      let on := isOnline p
      let verMismatch := decide (!d.version.isEmpty && d.version != Version.rcVersion)
      let upBtn := if on && verMismatch then
        "<button class=\"or-button\" id=\"upgradeNodeBtn\" data-dev=\"" ++ htmlEsc d.id ++ "\" data-name=\"" ++ htmlEsc d.name ++ "\">Update</button>"
        else ""
      let cliSec := if on then
        "<div class=\"section\"><h2>Run command</h2><pre class=\"code-box\">rc run " ++ htmlEsc d.id ++ " -- uname -a</pre>" ++
        "<p class=\"meta\">Use Terminal above for a live shell, or run commands from any CLI signed in to " ++ htmlEsc devOrigin ++ ".</p></div>"
      else
        "<div class=\"section\"><h2>Reconnect this device</h2><pre class=\"code-box\">rc service start\n# or foreground:\nrc run</pre>" ++
        "<p class=\"meta\">Already enrolled as " ++ htmlEsc d.id ++ ". Use Enroll device only to register a separate computer.</p></div>"
      let body := "<div class=\"page-head\"><div><p class=\"eyebrow\">Device · " ++ htmlEsc (wsNameOf ws d.workspaceId) ++ "</p>" ++
        "<h1 class=\"page-title\">" ++ htmlEsc d.name ++ "</h1></div><div class=\"head-actions\">" ++
        "<span class=\"stat-pill" ++ (if on then " on" else "") ++ "\"><span class=\"dot" ++ (if on then " on" else "") ++ "\"></span>" ++
        (if on then "ONLINE" else "OFFLINE") ++ "</span>" ++ renderDeviceTermAction d p ++ upBtn ++
        "<button class=\"or-button danger\" id=\"delDevBtn\" data-dev=\"" ++ htmlEsc d.id ++ "\">Delete</button></div></div>" ++
        "<div id=\"termMount\"></div>" ++
        "<div class=\"section\"><h2>Identity</h2><p class=\"mono\">ID: " ++ htmlEsc d.id ++ " &nbsp;·&nbsp; Platform: " ++ htmlEsc d.platform ++
        (if verMismatch then " &nbsp;·&nbsp; Version: " ++ htmlEsc d.version ++ " (latest: " ++ htmlEsc Version.rcVersion ++ ")" else "") ++ "</p></div>" ++
        cliSec
      renderShell u ws ds devOrigin "devices" d.id body
  | .access u ws ds w mems =>
      let rows := mems.foldl (fun a (uid, dn, role) =>
        a ++ "<tr><td><strong>" ++ htmlEsc dn ++ "</strong><span class=\"sub-txt mono\">" ++ htmlEsc uid ++ "</span></td>" ++
        "<td><span class=\"plat-badge\">" ++ htmlEsc role ++ "</span></td>" ++
        "<td style=\"text-align:right\"><button class=\"text-action\" data-rmm=\"" ++ htmlEsc uid ++ "\" data-ws=\"" ++ htmlEsc w.id ++ "\">Remove</button></td></tr>") ""
      let body := "<div class=\"page-head\"><div><p class=\"eyebrow\">Workspace / Access</p><h1 class=\"page-title\">" ++ htmlEsc w.name ++ "</h1></div></div>" ++
        "<form id=\"addMemForm\" data-ws=\"" ++ htmlEsc w.id ++ "\" class=\"add-mem-form\">" ++
        "<div class=\"field\" style=\"flex:1\"><label>User ID</label><input id=\"memUid\" placeholder=\"u-...\" required></div>" ++
        "<div class=\"field\" style=\"width:130px\"><label>Role</label><select id=\"memRole\"><option value=\"operator\">operator</option><option value=\"viewer\">viewer</option><option value=\"owner\">owner</option></select></div>" ++
        "<button class=\"or-button\" type=\"submit\">Add</button></form><p class=\"err\" id=\"memErr\"></p>" ++
        "<div class=\"tbl-wrap\"><table class=\"tbl\"><thead><tr><th>Member</th><th>Role</th><th></th></tr></thead><tbody>" ++ rows ++ "</tbody></table></div>"
      renderShell u ws ds origin "devices" "" body
  | .api u ws ds keys =>
      let rows := if keys.isEmpty then "<tr><td colspan=\"2\" class=\"meta\">No API keys registered.</td></tr>"
        else keys.foldl (fun a k => a ++ "<tr><td class=\"mono\">" ++ htmlEsc k.id ++ "</td><td style=\"text-align:right\"><button class=\"text-action\" data-rev=\"" ++ htmlEsc k.id ++ "\">Revoke</button></td></tr>") ""
      let body := "<div class=\"page-head\"><div><h1 class=\"page-title\">API</h1></div><div class=\"head-actions\"><button class=\"or-button\" id=\"newKeyBtn\">+ New key</button></div></div>" ++
        "<p class=\"meta\">Ed25519 proof-of-possession keys. Private keys are generated in your browser and never stored on RC.</p>" ++
        "<div id=\"newKeyBox\" hidden class=\"section\"><h2>One-time private key (copy now)</h2><pre class=\"code-box\" id=\"newKeyTxt\"></pre></div>" ++
        "<div class=\"tbl-wrap\"><table class=\"tbl\"><thead><tr><th>Key ID</th><th></th></tr></thead><tbody>" ++ rows ++ "</tbody></table></div>"
      renderShell u ws ds origin "api" "" body
  | .mcp u ws ds mcpOrigin =>
      let body := "<div class=\"page-head\"><div><h1 class=\"page-title\">MCP</h1></div></div>" ++
        "<p class=\"meta\">Remote Model Context Protocol endpoint with OAuth 2.1 PKCE and passkey-backed execution grants.</p>" ++
        "<div class=\"section\"><h2>Endpoint</h2><pre class=\"code-box\">" ++ htmlEsc (mcpOrigin ++ "/mcp") ++ "</pre></div>" ++
        "<div class=\"section\"><h2>Tools</h2><div class=\"tbl-wrap\"><table class=\"tbl\"><tbody>" ++
        "<tr><td class=\"mono\">machines_list</td><td class=\"meta\">List enrolled computers (observe)</td></tr>" ++
        "<tr><td class=\"mono\">process_run</td><td class=\"meta\">Start process with wait_ms &amp; idempotency_key (terminal; Owner passkey grant required)</td></tr>" ++
        "<tr><td class=\"mono\">process_status</td><td class=\"meta\">Read bounded cursor output journal</td></tr>" ++
        "<tr><td class=\"mono\">process_input</td><td class=\"meta\">Write exact bytes or EOF</td></tr>" ++
        "<tr><td class=\"mono\">process_cancel</td><td class=\"meta\">Send INT, TERM, or KILL</td></tr>" ++
        "<tr><td class=\"mono\">image_view</td><td class=\"meta\">View an image asset (terminal)</td></tr></tbody></table></div></div>"
      renderShell u ws ds mcpOrigin "mcp" "" body
  | .account u ws ds =>
      let body := "<div class=\"page-head\"><div><p class=\"eyebrow\">Account</p>" ++
        "<h1 class=\"page-title\" id=\"acctTitle\" style=\"cursor:text\" title=\"Click to rename\">" ++ htmlEsc u.displayName ++ "</h1></div></div>" ++
        "<div class=\"section\"><h2>Identity</h2><p class=\"mono\">User ID: " ++ htmlEsc u.id ++ "</p></div>" ++
        "<div class=\"section\"><h2>Danger zone</h2><p class=\"meta\">Deleting your account removes owned workspaces and enrolled devices.</p>" ++
        "<div><button class=\"or-button danger\" id=\"openDelAcct\">Delete account</button></div></div>"
      renderShell u ws ds origin "" "" body
  | .oauthConsent _u reqId clientName redirectUri scopes lifetimes =>
      let obsChk := if scopes.contains "mcp:observe" || scopes.contains "observe" then " checked" else ""
      let ltOpts := lifetimes.foldl (fun a p => a ++ "<option value=\"" ++ htmlEsc p.1 ++ "\">" ++ htmlEsc p.1 ++ "</option>") ""
      "<main class=\"auth-shell\" data-mcp-request=\"" ++ htmlEsc reqId ++ "\"><div class=\"ohrats-grid\"></div><div class=\"auth-content\">" ++
      "<div class=\"brand\">" ++ ServerWebHtml.rcMarkSvg 32 ++ "<span>RC</span></div>" ++
      "<h1 class=\"auth-title\">Allow " ++ htmlEsc clientName ++ " to access RC MCP</h1>" ++
      "<p class=\"meta\">It will send you to <span class=\"mono\">" ++ htmlEsc redirectUri ++ "</span></p>" ++
      "<p class=\"meta\">Review the access this client is requesting, then approve or cancel.</p>" ++
      "<form class=\"auth-form\" data-mcp-form method=\"post\" action=\"/oauth/authorize/approve\">" ++
      "<input type=\"hidden\" name=\"request_id\" value=\"" ++ htmlEsc reqId ++ "\">" ++
      "<div class=\"field\"><label class=\"check-label\"><input type=\"checkbox\" name=\"scope\" value=\"mcp:observe\"" ++ obsChk ++ "><span>Observe — list machines and read process output</span></label></div>" ++
      "<div class=\"field\"><label class=\"check-label\"><input type=\"checkbox\" name=\"scope\" value=\"mcp:terminal\"><span>Terminal — run and control processes (requires an Owner passkey grant)</span></label></div>" ++
      "<div class=\"field\"><label for=\"mcpLifetime\">Grant lifetime</label><select name=\"lifetime\" id=\"mcpLifetime\">" ++ ltOpts ++ "</select></div>" ++
      "<div class=\"form-actions\"><button class=\"or-button full\" type=\"submit\">Approve</button>" ++
      "<button class=\"or-button ghost\" type=\"button\" data-mcp-cancel>Cancel</button></div>" ++
      "<p class=\"err\" data-mcp-error></p></form></div></main>"

def renderDocument (ps : PageState) (origin : String := "https://rc.ohrats.party") : String :=
  "<!doctype html><html lang=\"en\" class=\"dark\"><head><meta charset=\"utf-8\">" ++
  "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\"><title>RC</title>" ++
  "<style>" ++ ServerWebCss.stylesheet ++ "</style></head><body>" ++
  renderBody origin ps ++ "<script src=\"/app.js\" defer></script></body></html>"

/-! ### Theorems -/

/-- Offline devices can NEVER render an active Terminal button in server-rendered HTML. -/
theorem offline_page_no_terminal_btn (d : Domain.Device) :
    renderDeviceTermAction d .offline = "" := rfl

/- Documents load `/app.js` as an external script (CSP forbids inline scripts). -/
#guard ((renderDocument (.loginNext true "/devices") "https://x").splitOn "<script src=\"/app.js\"").length == 2
/- The login-next page carries the escaped post-login destination. -/
#guard ((renderBody "https://x" (.loginNext true "/devices?a\"b")).splitOn "data-next=\"/devices?a&quot;b\"").length == 2

end Rc.WebPages
