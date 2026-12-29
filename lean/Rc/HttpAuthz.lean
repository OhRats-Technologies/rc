import Rc.OriginPolicy

/-!
# Pure HTTP authorization core

Replaces scattered string-equality role checks (`role != "owner"` etc.
in `pkg/server/devices.go`, `workspace_access_page.go`, …) and the
fail-open scope table in `pkg/server/api_auth.go` (`apiRequiredScope`).

Deliberate divergences from Go (fixes):

- **Fail-open scopes fixed.** Go `api_auth.go:80-83` rejects an API key
  only when `required != "" && !HasScope(required)`, and unlisted routes
  get `required = ""` (`api_auth.go:125-127`) — any authenticated key,
  even scopeless, passes. Here `requiredScope` is total-default-DENY:
  unknown → `none` → API key denied (`unknown_route_denied`).
- **Missing-origin allow fixed.** Go `sameOriginRequest`
  (`pkg/server/csrf.go:89-91`) allows when both `Sec-Fetch-Site` and
  `Origin` are absent. Here both missing → `false`
  (`no_headers_not_same_origin`). (Go's WebSocket variant already denies.)

Notes / unification TODOs:

- `requiredScope = none` conflates unknown and session-only routes for
  the API-key lookup; `classifyRoute` distinguishes them so sessions can
  still use session-only routes. API keys/nodes always denied there.
- `Principal.devBypass flag` models Go's `cfg.Development` short-circuit
  (`api_auth.go:69-73`) explicitly: honored iff `flag = true`, and only
  on classified routes (unknown denies even dev bypass; mux 404s those).
  Production must never build `devBypass true`.
- Sessions require *both* embedded role and caller `wsRole` (target
  workspace membership) to pass `roleOK` — fail-closed on inconsistent
  caller data. For API keys, `wsRole` is the key owner's membership.
  `node` principals are denied all user HTTP actions here.
- Coarse bits: `control` = `execute` any method; workspace-admin
  subroutes = session-only `manageWorkspaces` any method; exact
  method/step-up checks stay with handlers. `control/authorize/*` and
  `control/clients/*` classify `unknown` (own ceremony handlers).
- Device `DELETE` is owner-only in Go (`devices.go:265`) but
  `manageDevices` needs only operator here (rename is operator);
  reconcile at unification. `POST /api/v1/workspaces` (create) is scoped
  `manageWorkspaces` although no membership exists yet; may special-case.
- `Resource`/`routeResource` is a lookup key only, never authority:
  `wsRole` must come from a membership lookup (device→workspace resolved
  server-side); id segments are wildcards handlers resolve.
- `segments` is a structural split on `/` over chars (`String.splitOn`
  does not kernel-reduce on literals here, blocking concrete route facts).

TODO proofs: completeness of the route table vs the Go mux
(`pkg/server/server.go`) is not proved; the table is total/fail-closed.
-/
namespace Rc.HttpAuthz

/-! ### Roles: lattice `viewer ≤ operator ≤ owner` -/
inductive Role where
  | viewer | operator
  | owner
deriving DecidableEq, Repr
def roleRank : Role → Nat
  | .viewer => 0 | .operator => 1
  | .owner => 2
instance : LE Role where
  le a b := roleRank a ≤ roleRank b
instance : DecidableRel (· ≤ · : Role → Role → Prop) :=
  fun a b => inferInstanceAs (Decidable (roleRank a ≤ roleRank b))
theorem role_le_refl (r : Role) : r ≤ r := Nat.le_refl _
theorem role_le_trans {a b c : Role} (h₁ : a ≤ b) (h₂ : b ≤ c) : a ≤ c :=
  Nat.le_trans h₁ h₂
theorem role_le_antisymm {a b : Role} (h₁ : a ≤ b) (h₂ : b ≤ a) : a = b := by
  have h₁' : roleRank a ≤ roleRank b := h₁
  have h₂' : roleRank b ≤ roleRank a := h₂
  cases a <;> cases b <;> simp [roleRank] at h₁' h₂' ⊢

/-! ### Actions, scopes, minimum roles -/
inductive Scope where
  | read | execute | manageDevices | manageWorkspaces | adminKeys
  | deleteAccount
deriving DecidableEq, Repr
inductive Action where
  | read | execute | manageDevices | manageWorkspaces | adminKeys
  | deleteAccount
deriving DecidableEq, Repr
/-- The API-key scope an action requires. -/
def actionScope : Action → Scope
  | .read => .read | .execute => .execute
  | .manageDevices => .manageDevices | .manageWorkspaces => .manageWorkspaces
  | .adminKeys => .adminKeys | .deleteAccount => .deleteAccount
/-- Minimum workspace role: read=viewer; execute/manageDevices=operator;
manageWorkspaces/adminKeys/deleteAccount=owner. -/
def requiredRole (a : Action) : Role :=
  if a = .read then .viewer
  else if a = .execute || a = .manageDevices then .operator else .owner
def roleOK (role : Role) (a : Action) : Bool :=
  decide (requiredRole a ≤ role)
theorem viewer_roleOK_read : roleOK .viewer .read = true := rfl
theorem operator_not_manageWorkspaces :
    roleOK .operator .manageWorkspaces = false := rfl

/-! ### Principals, resources, core decision -/
inductive Principal where
  | session (user : String) (role : Role) | apiKey (scopes : List Scope)
  | node (deviceId : String) | devBypass (flag : Bool)
deriving DecidableEq, Repr
/-- Caller-built context (workspace, optional device); no authority. -/
structure Resource where
  workspace : String
  device : Option String
deriving DecidableEq, Repr
def scopeHas (scopes : List Scope) (s : Scope) : Bool :=
  scopes.any fun x => decide (x = s)
/-- Scope half: sessions pass, nodes fail, devBypass iff flag. -/
def scopeOK (p : Principal) (a : Action) : Bool :=
  match p with
  | .session _ _ => true
  | .apiKey scopes => scopeHas scopes (actionScope a)
  | .node _ => false
  | .devBypass f => f
/-- Core decision (spec's `decide`): `roleOK ∧ scopeOK`, dev/node cases
explicit. `wsRole` is the caller's membership lookup for the target. -/
def decideAction (p : Principal) (wsRole : Role) (a : Action) : Bool :=
  match p with
  | .devBypass f => f | .node _ => false
  | .session _ sr => roleOK wsRole a && roleOK sr a
  | .apiKey _ => roleOK wsRole a && scopeOK p a
theorem apiKey_empty_scope_denied (r : Role) (a : Action) :
    decideAction (.apiKey []) r a = false := by
  simp [decideAction, scopeOK, scopeHas]
theorem viewer_cannot_execute {p : Principal} (hdev : p ≠ .devBypass true) :
    decideAction p .viewer .execute = false := by
  have hv : roleOK .viewer .execute = false := rfl
  cases p with
  | session u sr => simp [decideAction, hv]
  | apiKey s => simp [decideAction, hv]
  | node d => rfl
  | devBypass f => cases f <;> simp_all [decideAction]
theorem devBypass_only_when_flag (f : Bool) (r : Role) (a : Action) :
    decideAction (.devBypass f) r a = f := rfl
theorem node_denied (d : String) (r : Role) (a : Action) : decideAction (.node d) r a = false := rfl

/-! ### Route classification (total, default DENY) -/
inductive RouteClass where
  | scoped (a : Action) | sessionOnly (a : Action) | unknown
deriving DecidableEq, Repr
inductive RouteKind where
  | me | events | devices | device | deviceProcesses | deviceProcess
  | process | control | workspaces | workspace | workspaceEnrollments
  | workspaceActivity | workspaceAdmin | tokens | token | account
deriving DecidableEq, Repr
/-- Structural split on `/`; leading `/` → leading `""`, trailing `/`
→ trailing `""` (unmatched routes then classify `unknown`). -/
def splitSegsAux : List Char → List Char → List String
  | [], cur => [String.ofList cur.reverse]
  | '/' :: rest, cur => (String.ofList cur.reverse) :: splitSegsAux rest []
  | c :: rest, cur => splitSegsAux rest (c :: cur)
def segments (path : String) : List String := splitSegsAux path.toList []
/-- Best-effort lookup key from the path. Never authority. -/
def routeResource (path : String) : Resource :=
  match segments path with
  | "" :: "api" :: "v1" :: "workspaces" :: ws :: _ => ⟨ws, none⟩
  | "" :: "api" :: "v1" :: "devices" :: d :: _ => ⟨"", some d⟩
  | _ => ⟨"", none⟩
def routeKind (path : String) : Option RouteKind :=
  match segments path with
  | ["", "api", "v1", "me"] => some .me
  | ["", "api", "v1", "events"] => some .events
  | ["", "api", "v1", "devices"] => some .devices
  | ["", "api", "v1", "devices", _, "processes", _] => some .deviceProcess
  | ["", "api", "v1", "devices", _, "processes"] => some .deviceProcesses
  | ["", "api", "v1", "devices", _] => some .device
  | ["", "api", "v1", "processes", _] => some .process
  | ["", "api", "v1", "control", _] => some .control
  | ["", "api", "v1", "control", _, _] => some .control
  | ["", "api", "v1", "workspaces"] => some .workspaces
  | ["", "api", "v1", "workspaces", _, "enrollments"] => some .workspaceEnrollments
  | ["", "api", "v1", "workspaces", _, "activity"] => some .workspaceActivity
  | ["", "api", "v1", "workspaces", _, _] => some .workspaceAdmin
  | ["", "api", "v1", "workspaces", _] => some .workspace
  | ["", "api", "v1", "tokens"] => some .tokens
  | ["", "api", "v1", "tokens", _] => some .token
  | ["", "api", "v1", "account"] => some .account
  | _ => none
def isReadMethod (m : String) : Bool := decide (m = "GET" ∨ m = "HEAD")
def readClass (m : String) : RouteClass :=
  if isReadMethod m then .scoped .read else .unknown
def mutateClass (m : String) (a : Action) : RouteClass :=
  if isReadMethod m then .scoped .read
  else if m == "PATCH" || m == "DELETE" then .scoped a else .unknown
def postClass (m : String) (a : Action) : RouteClass :=
  if isReadMethod m then .scoped .read
  else if m == "POST" then .scoped a else .unknown
def routeClassFor (kind : RouteKind) (method : String) : RouteClass :=
  match kind with
  | .me => readClass method | .events => readClass method
  | .devices => readClass method | .deviceProcess => readClass method
  | .process => readClass method | .workspaceActivity => readClass method
  | .device => mutateClass method .manageDevices
  | .workspace => mutateClass method .manageWorkspaces
  | .deviceProcesses => postClass method .execute
  | .workspaces => postClass method .manageWorkspaces
  | .workspaceEnrollments => postClass method .manageDevices
  | .control => .scoped .execute
  | .workspaceAdmin => .sessionOnly .manageWorkspaces
  | .tokens => .sessionOnly .adminKeys | .token => .sessionOnly .adminKeys
  | .account =>
      if method == "DELETE" then .sessionOnly .deleteAccount else .unknown
def classifyRoute (method path : String) : RouteClass :=
  match routeKind path with
  | none => .unknown
  | some k => routeClassFor k method
/-- Total scope requirement. `none` denies API keys, covering unknown
and session-only routes alike (see `classifyRoute`). -/
def requiredScope (method path : String) : Option Scope :=
  match classifyRoute method path with
  | .scoped a => some (actionScope a)
  | .sessionOnly _ => none | .unknown => none
theorem requiredScope_me : requiredScope "GET" "/api/v1/me" = some .read := rfl
theorem requiredScope_device_patch :
    requiredScope "PATCH" "/api/v1/devices/dev1" = some .manageDevices := rfl
theorem requiredScope_processes_post :
    requiredScope "POST" "/api/v1/devices/dev1/processes" = some .execute := rfl
theorem requiredScope_tokens_none : requiredScope "POST" "/api/v1/tokens" = none := rfl

/-! ### Route-level decision -/
/-- Resolve (method, path), then decide. Unknown denies everyone;
session-only denies API keys and nodes always. -/
def decideRoute (p : Principal) (wsRole : Role) (method path : String) :
    Bool :=
  match classifyRoute method path with
  | .unknown => false
  | .sessionOnly a =>
      match p with
      | .session _ sr => roleOK wsRole a && roleOK sr a
      | .devBypass f => f
      | .apiKey _ => false | .node _ => false
  | .scoped a => decideAction p wsRole a
/-- Fail-open fix for every `none` scope (unknown *and* session-only):
an API key is always denied. -/
theorem unknown_route_denied {method path : String} {scopes : List Scope}
    {wsRole : Role} (h : requiredScope method path = none) :
    decideRoute (.apiKey scopes) wsRole method path = false := by
  cases hc : classifyRoute method path <;> simp_all [decideRoute, requiredScope]
theorem unknown_class_denied {method path : String} {p : Principal}
    {wsRole : Role} (h : classifyRoute method path = .unknown) :
    decideRoute p wsRole method path = false := by
  simp [decideRoute, h]
theorem apiKey_sessionOnly_denied {method path : String} {a : Action}
    {scopes : List Scope} {wsRole : Role}
    (h : classifyRoute method path = .sessionOnly a) :
    decideRoute (.apiKey scopes) wsRole method path = false := by
  simp [decideRoute, h]
theorem apiKey_read_devices_allowed :
    decideRoute (.apiKey [.read]) .viewer "GET" "/api/v1/devices" = true := rfl
theorem session_owner_tokens_allowed :
    decideRoute (.session "u1" .owner) .owner "POST" "/api/v1/tokens" = true := rfl
theorem devBypass_route_only_when_flag (f : Bool) (r : Role) :
    decideRoute (.devBypass f) r "GET" "/api/v1/me" = f := rfl

/-! ### Same-origin requests (fixed fail-open; reuses `OriginPolicy`) -/
/-- An `Origin` header matches iff `Rc.OriginPolicy.parseOrigin`
accepts it (hence valid) and its host equals the request host. -/
def originMatchesHost (origin host : String) : Bool :=
  match Rc.OriginPolicy.parseOrigin origin with
  | some o => decide (o.host = host)
  | none => false
theorem originMatchesHost_sound {origin host : String}
    (h : originMatchesHost origin host = true) :
    ∃ o, Rc.OriginPolicy.parseOrigin origin = some o ∧
      Rc.OriginPolicy.validOrigin o = true ∧ o.host = host := by
  unfold originMatchesHost at h
  cases hp : Rc.OriginPolicy.parseOrigin origin with
  | none => simp [hp] at h
  | some o =>
      simp [hp] at h
      exact ⟨o, rfl, Rc.OriginPolicy.parseOrigin_valid_sound hp, h⟩
/-- FIXED `sameOriginRequest` (`csrf.go:77-93`): non-`same-origin`
fetch site denies; `same-origin` with no `Origin` allows (Go parity);
no fetch site falls back to `Origin`; both missing denies (Go allows). -/
def sameOriginReq (fetchSite origin : Option String) (host : String) :
    Bool :=
  match fetchSite, origin with
  | some s, none => decide (s = "same-origin")
  | some s, some o => decide (s = "same-origin") && originMatchesHost o host
  | none, none => false
  | none, some o => originMatchesHost o host
theorem no_headers_not_same_origin (host : String) : sameOriginReq none none host = false := rfl
theorem sameOrigin_fetchSite_no_origin (host : String) :
    sameOriginReq (some "same-origin") none host = true := rfl
theorem cross_site_denied {s : String} (hs : s ≠ "same-origin")
    (origin : Option String) (host : String) :
    sameOriginReq (some s) origin host = false := by
  cases origin <;> simp [sameOriginReq, hs]
theorem sameOriginReq_origin_sound {o : String} {host : String}
    (h : sameOriginReq none (some o) host = true) :
    ∃ p, Rc.OriginPolicy.parseOrigin o = some p ∧
      Rc.OriginPolicy.validOrigin p = true ∧ p.host = host :=
  originMatchesHost_sound h
end Rc.HttpAuthz
