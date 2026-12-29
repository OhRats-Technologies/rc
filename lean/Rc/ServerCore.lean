import Rc.HttpParse
import Rc.Config

/-!
# Pure HTTP handler core (composition point for the Lean HTTP server)

`handleRequest : ServerConfig → Principal → Role → HttpRequest → ServerResponse`
is a total pure function. The IO shell (`lean/ServerMain.lean`) owns sockets
and byte parsing; this module owns routing decisions, using
`Rc.HttpParse.route` (path → coarse `Route`) and `Rc.HttpAuthz.decideRoute`
(principal/role/method/path → allow/deny). `Rc.AuthzPolicyData.evalPolicy`
is deliberately NOT used: its table is method-less (strongest-classification
rows), so composing it alone would over-permit wrong methods on read kinds
(its own docstring caveat); `decideRoute` already carries the method.

Coverage (honest v1):
- `.Health` → `200 "ok"`.
- `/api/v1/status`: `Rc.HttpParse.Route` has NO status constructor (its
  docstring: outside the enum until unification widens it; currently
  `NotFound`). Adapted here as an explicit path check in the `NotFound`
  arm so the proof obligations stay plain. Body is JSON-ish
  `{"version":...,"setupAuthorized":...,"publicSignup":...}` with
  `version` = `serverVersion` (Go currently reports `pkg/version`
  `0.20.24`; wiring the real version constant is a TODO), `publicSignup`
  = `Rc.Config.publicSignupConfigured`, and `setupAuthorized` mirroring
  Go's silent first-instance check for the candidates this core can see:
  no configured setup token ⇒ authorized; otherwise the
  `X-RC-Setup-Token` request header must equal it. Cookie/`?token=`
  candidates and `setupRequired` (needs a user count) are NOT modeled —
  TODO(unification): user store + widen `Route` with `ApiStatus`.
- Authz-gated routes (`ApiMe`, `ApiDevices`, `ApiDevice`, `ApiProcesses`,
  `ApiEvents`, `ApiTokens`, `ApiControl` — exactly the routes
  `HttpParse.toRouteKind` maps onto `HttpAuthz.RouteKind`): allowed ⇒
  `501 "not yet wired"` (domain handlers are separate modules; composition
  is the next step); denied ⇒ `403 "denied"`. Audit refinement TODO:
  non-members should get `404` (existence leak); that needs the
  membership lookup to distinguish non-member from insufficient role,
  which `decideRoute`'s Bool cannot express — kept `403`, documented.
- Everything else (`PublicPage`, `NodeEnroll`/`NodeHeartbeat`/
  `NodeConnect`, `OAuth*`, `Mcp`, `StaticAsset`) ⇒ `501`: these are owned
  by other domains (pages, signed node PoP, OAuth/MCP grant ceremonies,
  static assets) whose authorization is NOT `HttpAuthz.decideRoute`;
  claiming their checks here would be fake. `NotFound` (other) ⇒ `404`.

Security headers are appended uniformly by `handleRequest` after
`dispatch` returns, so `headers_always_present` holds by construction for
every route. CSP mirrors Go `pkg/server/csrf.go` `defaultCSP` EXCEPT
`connect-src`: Go sends `connect-src 'self' ws: wss:
https://challenges.cloudflare.com`; per audit that is over-broad (any
ws/wss origin), fixed here to `connect-src 'self'` only. HSTS is omitted:
Go sets it only on https requests and this core has no scheme — the TLS
terminator/shim owns it. `Permissions-Policy` kept at Go parity.

Principal wiring is the caller's problem: `handleRequest` takes the
already-resolved `Principal` + target-workspace `wsRole` (from a
membership lookup). The current shell passes a guest session (see
`lean/ServerMain.lean`); cookie/API-key/node authentication extraction
is not wired yet.
-/
namespace Rc.ServerCore

open Rc.HttpParse

structure ServerResponse where
  status : Nat
  headers : List (String × String)
  body : String
deriving DecidableEq, Repr

/-- Placeholder until the real version constant is wired (Go: `0.20.24`). -/
def serverVersion : String := "0.1.0"

def cspValue : String :=
  "default-src 'self'; " ++
  "script-src 'self' https://assets.ohrats.party https://challenges.cloudflare.com; " ++
  "style-src 'self' 'unsafe-inline' https://assets.ohrats.party https://fonts.googleapis.com; " ++
  "font-src 'self' https://fonts.gstatic.com https://assets.ohrats.party data:; " ++
  "img-src 'self' https://assets.ohrats.party data: blob:; " ++
  "connect-src 'self'; " ++
  "frame-src https://challenges.cloudflare.com; " ++
  "frame-ancestors 'none'; base-uri 'self'; object-src 'none'"

def securityHeaders : List (String × String) :=
  [ ("Content-Security-Policy", cspValue)
  , ("X-Frame-Options", "DENY")
  , ("X-Content-Type-Options", "nosniff")
  , ("Referrer-Policy", "no-referrer")
  , ("Permissions-Policy", "camera=(), microphone=(), geolocation=(), payment=(), usb=()") ]

def boolStr : Bool → String
  | true => "true" | false => "false"

/-- Silent first-instance setup check, header candidate only (see header). -/
def setupAuthorized (cfg : Rc.Config.ServerConfig) (req : HttpRequest) : Bool :=
  match cfg.setupToken with
  | none => true
  | some t => decide (getHeader req.headers "X-RC-Setup-Token" = some t)

def statusBody (cfg : Rc.Config.ServerConfig) (req : HttpRequest) : String :=
  "{\"version\":\"" ++ serverVersion ++
  "\",\"setupAuthorized\":" ++ boolStr (setupAuthorized cfg req) ++
  ",\"publicSignup\":" ++ boolStr (Rc.Config.publicSignupConfigured cfg) ++ "}"

/-- Authz-gated arm: `decideRoute` allows ⇒ honest 501, denies ⇒ 403. -/
def gatedResponse (p : Rc.HttpAuthz.Principal) (wsRole : Rc.HttpAuthz.Role)
    (req : HttpRequest) : Nat × List (String × String) × String :=
  if Rc.HttpAuthz.decideRoute p wsRole (Rc.HttpParse.methodName req.method) req.target.path
  then (501, [], "not yet wired") else (403, [], "denied")

/-- Routing without security headers; `handleRequest` appends them. -/
def dispatch (cfg : Rc.Config.ServerConfig) (p : Rc.HttpAuthz.Principal)
    (wsRole : Rc.HttpAuthz.Role) (req : HttpRequest) :
    Nat × List (String × String) × String :=
  match Rc.HttpParse.route req with
  | .Health => (200, [], "ok")
  | .PublicPage _ => (501, [], "not yet wired")
  | .ApiMe => gatedResponse p wsRole req
  | .ApiDevices => gatedResponse p wsRole req
  | .ApiDevice _ => gatedResponse p wsRole req
  | .ApiProcesses _ => gatedResponse p wsRole req
  | .ApiEvents => gatedResponse p wsRole req
  | .ApiTokens => gatedResponse p wsRole req
  | .ApiControl _ => gatedResponse p wsRole req
  | .NodeEnroll => (501, [], "not yet wired")
  | .NodeHeartbeat => (501, [], "not yet wired")
  | .NodeConnect => (501, [], "not yet wired")
  | .OAuthAuthorize => (501, [], "not yet wired")
  | .OAuthToken => (501, [], "not yet wired")
  | .OAuthRegister => (501, [], "not yet wired")
  | .Mcp => (501, [], "not yet wired")
  | .StaticAsset _ => (501, [], "not yet wired")
  | .NotFound =>
      if req.target.path = "/api/v1/status"
      then (200, [("Content-Type", "application/json")], statusBody cfg req)
      else (404, [], "not found")

def handleRequest (cfg : Rc.Config.ServerConfig) (p : Rc.HttpAuthz.Principal)
    (wsRole : Rc.HttpAuthz.Role) (req : HttpRequest) : ServerResponse :=
  let d := dispatch cfg p wsRole req
  ⟨d.1, d.2.1 ++ securityHeaders, d.2.2⟩

/-- Shim-level malformed-request answer, with the same security headers. -/
def badRequest : ServerResponse := ⟨400, securityHeaders, "bad request"⟩

def headersTooLarge : ServerResponse :=
  ⟨431, securityHeaders, "request headers too large"⟩

/-! ### Theorems -/

theorem health_always_200 {cfg : Rc.Config.ServerConfig}
    {p : Rc.HttpAuthz.Principal} {wsRole : Rc.HttpAuthz.Role} {req : HttpRequest}
    (h : Rc.HttpParse.route req = .Health) :
    (handleRequest cfg p wsRole req).status = 200 := by
  simp [handleRequest, dispatch, h]

theorem unknown_route_404 {cfg : Rc.Config.ServerConfig}
    {p : Rc.HttpAuthz.Principal} {wsRole : Rc.HttpAuthz.Role} {req : HttpRequest}
    (h : Rc.HttpParse.route req = .NotFound)
    (hpath : req.target.path ≠ "/api/v1/status") :
    (handleRequest cfg p wsRole req).status = 404 := by
  simp [handleRequest, dispatch, h, hpath]

theorem status_route_200 {cfg : Rc.Config.ServerConfig}
    {p : Rc.HttpAuthz.Principal} {wsRole : Rc.HttpAuthz.Role} {req : HttpRequest}
    (h : Rc.HttpParse.route req = .NotFound)
    (hpath : req.target.path = "/api/v1/status") :
    (handleRequest cfg p wsRole req).status = 200 := by
  simp [handleRequest, dispatch, h, hpath]

/-- Every required security header is present on every response, by
construction: `handleRequest` appends `securityHeaders` after dispatch. -/
theorem headers_always_present {cfg : Rc.Config.ServerConfig}
    {p : Rc.HttpAuthz.Principal} {wsRole : Rc.HttpAuthz.Role} {req : HttpRequest}
    {h : String × String} (hh : h ∈ securityHeaders) :
    h ∈ (handleRequest cfg p wsRole req).headers :=
  List.mem_append_right _ hh

theorem gated_denied_403 {p : Rc.HttpAuthz.Principal} {wsRole : Rc.HttpAuthz.Role}
    {req : HttpRequest}
    (h : Rc.HttpAuthz.decideRoute p wsRole (Rc.HttpParse.methodName req.method)
      req.target.path = false) :
    (gatedResponse p wsRole req).1 = 403 := by
  simp [gatedResponse, h]

theorem apiMe_denied_403 {cfg : Rc.Config.ServerConfig}
    {p : Rc.HttpAuthz.Principal} {wsRole : Rc.HttpAuthz.Role} {req : HttpRequest}
    (hroute : Rc.HttpParse.route req = .ApiMe)
    (h : Rc.HttpAuthz.decideRoute p wsRole (Rc.HttpParse.methodName req.method)
      req.target.path = false) :
    (handleRequest cfg p wsRole req).status = 403 := by
  simp [handleRequest, dispatch, hroute, gatedResponse, h]

/-- Denied gated requests never fall through to the 501 arm. -/
theorem denied_never_501 {cfg : Rc.Config.ServerConfig}
    {p : Rc.HttpAuthz.Principal} {wsRole : Rc.HttpAuthz.Role} {req : HttpRequest}
    (hroute : Rc.HttpParse.route req = .ApiMe)
    (h : Rc.HttpAuthz.decideRoute p wsRole (Rc.HttpParse.methodName req.method)
      req.target.path = false) :
    (handleRequest cfg p wsRole req).status ≠ 501 := by
  rw [apiMe_denied_403 hroute h]
  decide

/-! ### Concrete spot checks -/

theorem health_example (cfg : Rc.Config.ServerConfig) (p : Rc.HttpAuthz.Principal)
    (wsRole : Rc.HttpAuthz.Role) :
    (handleRequest cfg p wsRole ⟨.GET, ⟨"/healthz", []⟩, [], 0⟩).status = 200 := rfl

theorem unknown_example (cfg : Rc.Config.ServerConfig) (p : Rc.HttpAuthz.Principal)
    (wsRole : Rc.HttpAuthz.Role) :
    (handleRequest cfg p wsRole
      ⟨.GET, ⟨"/definitely/not/a/route", []⟩, [], 0⟩).status = 404 := rfl

theorem status_example (cfg : Rc.Config.ServerConfig) (p : Rc.HttpAuthz.Principal)
    (wsRole : Rc.HttpAuthz.Role) :
    (handleRequest cfg p wsRole ⟨.GET, ⟨"/api/v1/status", []⟩, [], 0⟩).status = 200 := rfl

/-- A node principal is denied a user read route (403, never 501). -/
theorem denied_never_501_spot (cfg : Rc.Config.ServerConfig) (wsRole : Rc.HttpAuthz.Role) :
    (handleRequest cfg (.node "dev1") wsRole
      ⟨.GET, ⟨"/api/v1/devices", []⟩, [], 0⟩).status = 403 := rfl

end Rc.ServerCore
