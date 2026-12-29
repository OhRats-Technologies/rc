import Rc.HttpAuthz

/-!
# Authorization policy as data

`Rc.HttpAuthz` encodes route → action/role/scope with hand-written
`routeClassFor` branches. This file restates it as an auditable data
table (`rcPolicyTable`) plus a small proved evaluator (`evalPolicy`).
Dependency is only `Rc.HttpAuthz` (transitively `Rc.OriginPolicy`).

## Mapping from `Rc.HttpAuthz` (imported, not copied)

- `Role` is `Rc.HttpAuthz.Role` (`viewer ≤ operator ≤ owner`).
- `read`/`execute`/`manageDevices`/`manageWorkspaces` map 1-1 to
  `HttpAuthz.Action`; `adminKeys` and `deleteAccount` both collapse to
  `PolicyAction.sessionOnly` (both session-only, `requiredRole` owner;
  distinction survives only in route key `tokens`/`token`/`account`).
- Scoped rows: `minRole = HttpAuthz.requiredRole a` and
  `scope = some (scopeName (actionScope a))`; session-only rows:
  `minRole = owner`, `scope = none`. Machine-checked by
  `rowMirrorsHttpAuthz` (see `rcPolicyTable_minRole_scope`).
- Route keys are `HttpAuthz.RouteKind` names in declaration order
  (`routeEnumList`); table order matches. First match wins on
  duplicate keys; `rcPolicyTable_routes_nodup` proves none exist here.

## Caller contract for `evalPolicy table route role callerIsSession scopes`

- `route`: exact pattern key as in a row (e.g. `"devices"`, not a
  concrete path; callers map paths via e.g. `HttpAuthz.routeKind`).
- `role`: *effective* role. HttpAuthz checks sessions against both
  embedded and membership (`wsRole`) roles, API keys against the key
  owner's `wsRole`; caller collapses to one (sessions: lesser role).
- `callerIsSession = true` iff human session (`Principal.session`):
  passes scope half of scoped rows even with `scopes = []`, and only
  sessions pass `scope = none` / `action = sessionOnly` rows.
- `callerIsSession = false` models an API key: scoped rows require
  the exact scope string in `scopes`; session-only rows always deny.
- Nodes/devBypass have no flag here: map node → `false` with scopes
  not satisfying the row (safest `[]`, mirroring `node_denied`);
  never map `devBypass` to `true` in production.

Unknown route denies everyone (`no_row_denies`), preserving
HttpAuthz's fail-closed fix. Acceptance is always by a concrete row
(`eval_sound_table`); duplicates after the first match are inert
(`first_match_shadow`, `first_match_shadow_append`).

## Method dimension: limitation and TODOs

HttpAuthz `routeClassFor` is method-dependent (GET/HEAD → `read`;
specific mutating methods; other methods → `unknown` deny).
`evalPolicy` has no method parameter, so each row carries the
kind's strongest (non-read) classification — the capability ceiling.
Used alone that over-restricts read methods on mutating kinds
(fail-closed) but over-permits wrong methods on read kinds (e.g.
`POST me`, non-DELETE `account`). Compose with HttpAuthz's method
classification; do not replace it. TODO(unify): add (route, method)
keys / a method parameter and prove agreement with `classifyRoute`
for every `routeEnumList` key, then equivalence with `decideRoute`.
TODO: completeness vs the Go mux is inherited unproved from
HttpAuthz; `account` row mirrors DELETE-only classification upstream.
-/
namespace Rc.AuthzPolicyData

open Rc.HttpAuthz (Role)

/-! ### Policy types (data) -/

inductive PolicyAction where
  | read | execute | manageDevices | manageWorkspaces | sessionOnly
deriving DecidableEq, BEq, Repr

/-- One policy row; `scope = none` means session-only. -/
structure PolicyRow where
  route : String
  action : PolicyAction
  minRole : Role
  scope : Option String
deriving DecidableEq, Repr

abbrev PolicyTable := List PolicyRow

/-! ### Scope check and evaluator -/

/-- Scope half: session-only rows require a session caller; scoped
rows pass for sessions (even `scopes = []`) or API-key callers
carrying the exact scope string. See caller contract above. -/
def scopeOk (row : PolicyRow) (callerIsSession : Bool) (scopes : List String) : Bool :=
  (match row.scope with
    | none => callerIsSession
    | some s => callerIsSession || scopes.any fun x => x == s) &&
  (if row.action == .sessionOnly then callerIsSession else true)

/-- Deny-by-default evaluator: first exact `route` match decides;
no row → `false`. See header for caller contract and method caveat. -/
def evalPolicy (table : PolicyTable) (route : String) (role : Role)
    (callerIsSession : Bool) (scopes : List String) : Bool :=
  match table.find? (fun r => r.route == route) with
  | none => false
  | some row => decide (row.minRole ≤ role) && scopeOk row callerIsSession scopes

/-! ### HttpAuthz mirror (machine-checked) -/

/-- Collapsed mapping: `sessionOnly` has no single HttpAuthz action. -/
def httpAction : PolicyAction → Option Rc.HttpAuthz.Action
  | .read => some .read | .execute => some .execute
  | .manageDevices => some .manageDevices
  | .manageWorkspaces => some .manageWorkspaces
  | .sessionOnly => none

def scopeName : Rc.HttpAuthz.Scope → String
  | .read => "read" | .execute => "execute"
  | .manageDevices => "manageDevices"
  | .manageWorkspaces => "manageWorkspaces"
  | .adminKeys => "adminKeys" | .deleteAccount => "deleteAccount"

/-- Row mirrors HttpAuthz iff minRole/scope match `requiredRole` /
`actionScope`, or it is collapsed session-only (`owner`, `none`). -/
def rowMirrorsHttpAuthz (row : PolicyRow) : Bool :=
  match httpAction row.action with
  | none => decide (row.minRole = .owner ∧ row.scope = none)
  | some a => decide (row.minRole = Rc.HttpAuthz.requiredRole a ∧
      row.scope = some (scopeName (Rc.HttpAuthz.actionScope a)))

/-! ### The policy table

One row per `RouteKind`, declaration order, strongest (non-read)
classification per kind (method caveat in header). -/

def routeEnumList : List String :=
  ["me", "events", "devices", "device", "deviceProcesses", "deviceProcess",
   "process", "control", "workspaces", "workspace", "workspaceEnrollments",
   "workspaceActivity", "workspaceAdmin", "tokens", "token", "account"]

def rcPolicyTable : PolicyTable :=
  [ { route := "me", action := .read, minRole := .viewer, scope := some "read" }
  , { route := "events", action := .read, minRole := .viewer, scope := some "read" }
  , { route := "devices", action := .read, minRole := .viewer, scope := some "read" }
  , { route := "device", action := .manageDevices, minRole := .operator, scope := some "manageDevices" }
  , { route := "deviceProcesses", action := .execute, minRole := .operator, scope := some "execute" }
  , { route := "deviceProcess", action := .read, minRole := .viewer, scope := some "read" }
  , { route := "process", action := .read, minRole := .viewer, scope := some "read" }
  , { route := "control", action := .execute, minRole := .operator, scope := some "execute" }
  , { route := "workspaces", action := .manageWorkspaces, minRole := .owner, scope := some "manageWorkspaces" }
  , { route := "workspace", action := .manageWorkspaces, minRole := .owner, scope := some "manageWorkspaces" }
  , { route := "workspaceEnrollments", action := .manageDevices, minRole := .operator, scope := some "manageDevices" }
  , { route := "workspaceActivity", action := .read, minRole := .viewer, scope := some "read" }
  , { route := "workspaceAdmin", action := .sessionOnly, minRole := .owner, scope := none }
  , { route := "tokens", action := .sessionOnly, minRole := .owner, scope := none }
  , { route := "token", action := .sessionOnly, minRole := .owner, scope := none }
  , { route := "account", action := .sessionOnly, minRole := .owner, scope := none } ]

theorem rcPolicyTable_all_mirrors : rcPolicyTable.all rowMirrorsHttpAuthz = true := rfl

theorem rcPolicyTable_row_mirrors {row : PolicyRow} (h : row ∈ rcPolicyTable) :
    rowMirrorsHttpAuthz row = true :=
  List.all_eq_true.mp rcPolicyTable_all_mirrors row h

theorem rcPolicyTable_minRole_scope {row : PolicyRow} {a : Rc.HttpAuthz.Action}
    (h : row ∈ rcPolicyTable) (ha : httpAction row.action = some a) :
    row.minRole = Rc.HttpAuthz.requiredRole a ∧
      row.scope = some (scopeName (Rc.HttpAuthz.actionScope a)) := by
  have hm := rcPolicyTable_row_mirrors h
  unfold rowMirrorsHttpAuthz at hm
  rw [ha] at hm
  exact of_decide_eq_true hm

theorem rcPolicyTable_sessionOnly_rows {row : PolicyRow}
    (h : row ∈ rcPolicyTable) (ha : httpAction row.action = none) :
    row.minRole = .owner ∧ row.scope = none := by
  have hm := rcPolicyTable_row_mirrors h
  unfold rowMirrorsHttpAuthz at hm
  rw [ha] at hm
  exact of_decide_eq_true hm

theorem rcPolicyTable_routes_nodup : (rcPolicyTable.map PolicyRow.route).Nodup := by decide

/-! ### Evaluator theorems -/

theorem no_row_denies {table : PolicyTable} {route : String}
    (h : route ∉ table.map PolicyRow.route) (role : Role)
    (callerIsSession : Bool) (scopes : List String) :
    evalPolicy table route role callerIsSession scopes = false := by
  have hfind : table.find? (fun r => r.route == route) = none := by
    rw [List.find?_eq_none]
    intro row hrow htrue
    exact h (List.mem_map.mpr ⟨row, hrow, eq_of_beq htrue⟩)
  simp [evalPolicy, hfind]

theorem eval_sound_table {table : PolicyTable} {route : String} {role : Role}
    {callerIsSession : Bool} {scopes : List String}
    (h : evalPolicy table route role callerIsSession scopes = true) :
    ∃ row ∈ table, row.route = route ∧ row.minRole ≤ role ∧
      scopeOk row callerIsSession scopes = true := by
  cases hf : table.find? (fun r => r.route == route) with
  | none => simp [evalPolicy, hf] at h
  | some row =>
      have hmem : row ∈ table := List.mem_of_find?_eq_some hf
      have hpred : (row.route == route) = true := by simpa using List.find?_some hf
      have hroute : row.route = route := eq_of_beq hpred
      have hboth : decide (row.minRole ≤ role) &&
          scopeOk row callerIsSession scopes = true := by
        simpa [evalPolicy, hf] using h
      have hparts : decide (row.minRole ≤ role) = true ∧
          scopeOk row callerIsSession scopes = true := by simpa using hboth
      exact ⟨row, hmem, hroute, of_decide_eq_true hparts.1, hparts.2⟩

/-- First match wins: a later duplicate row for the same route is
shadowed by the first row for that route. -/
theorem first_match_shadow (r₁ r₂ : PolicyRow) (rest : PolicyTable)
    (role : Role) (callerIsSession : Bool) (scopes : List String) :
    evalPolicy (r₁ :: r₂ :: rest) r₁.route role callerIsSession scopes =
      evalPolicy (r₁ :: rest) r₁.route role callerIsSession scopes := by
  simp [evalPolicy]

/-- Append form: if `table` already matches `route`, appending rows
(including duplicates for `route`) cannot change its decision. -/
theorem first_match_shadow_append {table rest : PolicyTable} {route : String}
    (h : ∃ row ∈ table, row.route = route) (role : Role)
    (callerIsSession : Bool) (scopes : List String) :
    evalPolicy (table ++ rest) route role callerIsSession scopes =
      evalPolicy table route role callerIsSession scopes := by
  obtain ⟨row, hrow, hroute⟩ := h
  have htrue : (fun r : PolicyRow => r.route == route) row = true := by simp [hroute]
  have hne : table.find? (fun r => r.route == route) ≠ none := by
    intro hnone
    rw [List.find?_eq_none] at hnone
    exact hnone row hrow htrue
  unfold evalPolicy
  rw [List.find?_append]
  cases hf : table.find? (fun r => r.route == route) with
  | none => exact absurd hf hne
  | some r => simp

/-! ### Completeness over route keys -/

def routeCovered (r : String) : Bool := rcPolicyTable.any fun row => row.route == r

theorem routeEnumList_all_covered : routeEnumList.all routeCovered = true := rfl

/-- Every `RouteKind` key has a row; via decidable `all`/`any` check
converted to ∀∃ form (∀ over `String` is not decidable). -/
theorem table_complete_routes :
    ∀ r ∈ routeEnumList, ∃ row ∈ rcPolicyTable, row.route = r := by
  intro r hr
  have hcov : routeCovered r = true := List.all_eq_true.mp routeEnumList_all_covered r hr
  have hcov' : rcPolicyTable.any (fun row => row.route == r) = true := hcov
  obtain ⟨row, hmem, hrow⟩ := List.any_eq_true.mp hcov'
  exact ⟨row, hmem, eq_of_beq hrow⟩

/-! ### Spot checks (examples, not HttpAuthz equivalence) -/

theorem eval_me_apiKey_read : evalPolicy rcPolicyTable "me" .viewer false ["read"] = true := rfl
theorem eval_me_apiKey_noScope_denied : evalPolicy rcPolicyTable "me" .viewer false [] = false := rfl
theorem eval_me_session_noScopes_passes : evalPolicy rcPolicyTable "me" .viewer true [] = true := rfl
theorem eval_control_viewer_denied : evalPolicy rcPolicyTable "control" .viewer false ["execute"] = false := rfl
theorem eval_tokens_apiKey_denied : evalPolicy rcPolicyTable "tokens" .owner false ["adminKeys"] = false := rfl
theorem eval_tokens_session_owner : evalPolicy rcPolicyTable "tokens" .owner true [] = true := rfl

/-- Concrete duplicate shadow example: first `me` row decides. -/
example : evalPolicy
    [{ route := "me", action := .read, minRole := .viewer, scope := some "read" },
     { route := "me", action := .sessionOnly, minRole := .owner, scope := none }]
    "me" .viewer false ["read"] = true := by decide

end Rc.AuthzPolicyData
