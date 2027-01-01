import Rc.Http
import Rc.ServerTypes
import Rc.Auth

/-!
# Rc.ServerPolicy: Total, exhaustive HTTP authorization table

Every `Http.Route` constructor is listed explicitly in `requirementForRoute`
and `classForRoute` — no wildcard catch-all. Adding a `Route` constructor
without updating this table fails compilation here. For `nodePop`/`mcpBearer`/
`oauthBrowser` the gate passes and the owning handler does the separate
PoP / Bearer / login-redirect check.
-/
namespace Rc.ServerPolicy

/-- `public` healthz; `publicMinimal` minimal-fields-only (status);
`authenticated` any verified Principal; `humanSession` session only;
`stepUpSession` stepped-up session; `execute` stepUp or operator API key;
`nodePop`/`mcpBearer`/`oauthBrowser` gate passes, handler re-checks. -/
inductive AuthRequirement where
  | «public» | publicMinimal | authenticated | humanSession | stepUpSession
  | execute | nodePop | mcpBearer | oauthBrowser
deriving DecidableEq, Repr

inductive RouteClass where
  | page | api | auth | oauth | node | mcp | internal
deriving DecidableEq, Repr

/-- Exhaustive authorization table. Method-sensitive: `apiMe` DELETE, `apiProcesses` POST. -/
def requirementForRoute (m : Http.Method) (r : Http.Route) : AuthRequirement :=
  match r with
  | .tuiFrame | .authLogout | .apiWorkspaces
  | .apiWorkspace _ | .apiWorkspaceMembers _ | .apiDevices | .apiDevice _
  | .apiEvents | .controlPipe _ => .authenticated
  | .index | .pageLogin | .appJs | .pageSignup | .pageDevices | .pageDevice _
  | .pageAccess _ | .pageApi | .pageMcp | .pageAccount | .healthz | .authSetupOptions
  | .authSetupVerify | .authSignupOptions | .authSignupVerify | .authLoginOptions
  | .authLoginVerify | .authQrStart | .authQrPoll | .enrollStart | .enrollPoll
  | .oauthMeta | .oauthProtectedResource | .oauthRegister | .oauthToken
  | .oauthRevoke | .authQrInfo | .notFound => .public
  | .status => .publicMinimal
  | .authQrApprove | .apiTokens | .apiToken _ | .oauthConsentForm
  | .oauthConsentPrepare | .oauthConsentApprove | .oauthConsentCancel
  | .mcpGrant _ | .authStepUpOptions | .authStepUpVerify | .controlClient _
  | .controlAuthOptions | .controlAuthVerify | .controlGrantPrepare | .controlOpen
  | .wsAuthority _ | .wsAuthoritySync _ => .humanSession
  | .enrollApprove | .apiTerminal _ | .deviceUpgrade _ => .stepUpSession
  | .apiMe => if m = .DELETE || m = .PATCH then .humanSession else .authenticated
  | .apiProcesses _ => if m = .POST then .execute else .authenticated
  | .nodeHeartbeat _ | .nodeConnect _ => .nodePop
  | .mcp => .mcpBearer
  | .oauthAuthorize => .oauthBrowser

/-- Authorization requirement for a concrete request (route + method). -/
def requirementFor (req : Http.Request) : AuthRequirement :=
  requirementForRoute req.method (Http.route req)

/-- Exhaustive route classification; no wildcard fallback. -/
def classForRoute (r : Http.Route) : RouteClass :=
  match r with
  | .index | .pageLogin | .appJs | .pageDevices | .pageDevice _ | .pageAccess _
  | .pageApi | .pageMcp | .pageAccount | .pageSignup => .page
  | .tuiFrame | .apiMe | .apiWorkspaces | .apiWorkspace _ | .apiWorkspaceMembers _
  | .apiDevices | .apiDevice _ | .deviceUpgrade _ | .apiProcesses _ | .apiTokens | .apiToken _
  | .apiEvents | .apiTerminal _ | .wsAuthority _ | .wsAuthoritySync _ => .api
  | .authSetupOptions | .authSetupVerify | .authSignupOptions | .authSignupVerify
  | .authLoginOptions | .authLoginVerify | .authLogout | .authQrStart
  | .authQrApprove | .authQrPoll | .enrollStart | .enrollApprove | .enrollPoll
  | .authStepUpOptions | .authStepUpVerify | .controlClient _ | .controlAuthOptions
  | .controlAuthVerify | .controlGrantPrepare | .controlOpen | .authQrInfo | .controlPipe _ => .auth
  | .oauthMeta | .oauthProtectedResource | .oauthRegister | .oauthAuthorize
  | .oauthConsentForm | .oauthConsentPrepare | .oauthConsentApprove
  | .oauthConsentCancel | .oauthToken | .oauthRevoke | .mcpGrant _ => .oauth
  | .nodeHeartbeat _ | .nodeConnect _ => .node
  | .mcp => .mcp
  | .healthz | .status | .notFound => .internal

/-- Principal is a human session whose very session is the stepped-up one. -/
def steppedPrincipal (p : Option ServerTypes.Principal)
    (stepUp : Option Auth.Session) (now : WallMs) : Bool :=
  match p, stepUp with
  | some (.session _ ps), some s => decide (ps = s) && Auth.sessionSteppedUp s now
  | _, _ => false

def satisfies (r : AuthRequirement) (p : Option ServerTypes.Principal)
    (stepUp : Option Auth.Session) (now : WallMs) : Bool :=
  match r with
  | .public | .publicMinimal | .nodePop | .mcpBearer | .oauthBrowser => true
  | .authenticated => p.isSome
  | .humanSession => match p with | some (.session _ _) => true | _ => false
  | .stepUpSession => steppedPrincipal p stepUp now
  | .execute =>
      steppedPrincipal p stepUp now ||
      (match p with | some (.apiKey k) => Cap.leB Cap.operator k.cap | _ => false)

def gateAllows (req : Http.Request) (p : Option ServerTypes.Principal)
    (stepUp : Option Auth.Session) (now : WallMs) : Bool :=
  satisfies (requirementFor req) p stepUp now

/-- Single-source CSRF Origin check for cookie-authenticated routes (both pure dispatch and live IO). -/
def originAllowed (p : Option ServerTypes.Principal) (req : Http.Request) (expectedOrigin : String) : Bool :=
  match p with
  | some (.session _ _) => match Http.getHeader req "origin" with
      | none => true
      | some o => decide (o = expectedOrigin)
  | _ => true

/-- Exhaustive persistence predicate: skip disk fsyncs on read-only, live, or ephemeral-flow routes. -/
def persistsState (m : Http.Method) (r : Http.Route) : Bool :=
  if m = .GET || m = .OPTIONS then false
  else match r with
    | .authSetupOptions | .authSetupVerify | .authSignupOptions | .authSignupVerify
    | .authLoginOptions | .authLoginVerify | .authLogout | .authStepUpOptions | .authStepUpVerify
    | .controlAuthOptions | .controlAuthVerify | .controlGrantPrepare | .authQrApprove | .enrollApprove
    | .apiMe | .apiWorkspaces | .apiWorkspace _ | .apiWorkspaceMembers _ | .apiDevices | .apiDevice _
    | .apiTokens | .apiToken _ | .oauthRegister | .oauthAuthorize | .oauthConsentApprove
    | .oauthConsentCancel | .oauthToken | .oauthRevoke | .mcpGrant _ | .wsAuthoritySync _ => true
    | .index | .pageLogin | .appJs | .pageDevices | .pageDevice _ | .pageAccess _ | .pageApi
    | .pageMcp | .pageAccount | .pageSignup | .tuiFrame | .healthz | .status | .authQrStart
    | .authQrInfo | .authQrPoll | .enrollStart | .enrollPoll | .controlClient _ | .controlOpen
    | .apiProcesses _ | .apiEvents | .apiTerminal _ | .deviceUpgrade _ | .nodeHeartbeat _
    | .nodeConnect _ | .controlPipe _ | .oauthMeta | .oauthProtectedResource
    | .oauthConsentForm | .oauthConsentPrepare | .wsAuthority _ | .mcp | .notFound => false

/-- 401 for missing auth, 403 for insufficient step-up/execute/human authority. -/
def denyStatus (r : AuthRequirement) : Nat :=
  match r with | .stepUpSession | .execute | .humanSession => 403 | _ => 401

/-! ### Theorems: both directions (BigD `offered_exactly_when_possible` model) -/

theorem gate_iff_satisfies (req : Http.Request) (p : Option ServerTypes.Principal)
    (stepUp : Option Auth.Session) (now : WallMs) :
    gateAllows req p stepUp now = satisfies (requirementFor req) p stepUp now := rfl

theorem satisfies_public (p : Option ServerTypes.Principal) (s : Option Auth.Session) (now : WallMs) : satisfies .public p s now = true := rfl
theorem satisfies_publicMinimal (p : Option ServerTypes.Principal) (s : Option Auth.Session) (now : WallMs) : satisfies .publicMinimal p s now = true := rfl
theorem satisfies_nodePop (p : Option ServerTypes.Principal) (s : Option Auth.Session) (now : WallMs) : satisfies .nodePop p s now = true := rfl
theorem satisfies_mcpBearer (p : Option ServerTypes.Principal) (s : Option Auth.Session) (now : WallMs) : satisfies .mcpBearer p s now = true := rfl
theorem satisfies_oauthBrowser (p : Option ServerTypes.Principal) (s : Option Auth.Session) (now : WallMs) : satisfies .oauthBrowser p s now = true := rfl
theorem satisfies_authenticated_iff (p : Option ServerTypes.Principal) (s : Option Auth.Session) (now : WallMs) : satisfies .authenticated p s now = p.isSome := rfl

theorem satisfies_humanSession_iff (p : Option ServerTypes.Principal)
    (s : Option Auth.Session) (now : WallMs) :
    satisfies .humanSession p s now = true ↔ ∃ tok sess, p = some (.session tok sess) := by
  cases p with
  | none => simp [satisfies]
  | some pr =>
      cases pr with
      | session tok sess => simp [satisfies]
      | apiKey k => simp [satisfies]

theorem steppedPrincipal_iff (p : Option ServerTypes.Principal)
    (s : Option Auth.Session) (now : WallMs) :
    steppedPrincipal p s now = true ↔
      ∃ tok sess, p = some (.session tok sess) ∧ s = some sess ∧
        Auth.sessionSteppedUp sess now = true := by
  cases p with
  | none => cases s <;> simp [steppedPrincipal]
  | some pr =>
      cases pr with
      | apiKey k => cases s <;> simp [steppedPrincipal]
      | session tok ps =>
          cases s with
          | none => simp [steppedPrincipal]
          | some ss =>
              simp only [steppedPrincipal, Bool.and_eq_true, decide_eq_true_eq]
              constructor
              · intro h
                exact ⟨tok, ps, rfl, congrArg some h.1.symm, by rw [h.1]; exact h.2⟩
              · rintro ⟨tok', sess, hp, hs, hstep⟩
                simp only [Option.some.injEq, ServerTypes.Principal.session.injEq] at hp hs
                obtain ⟨_, rfl⟩ := hp
                obtain rfl := hs
                exact ⟨rfl, hstep⟩

theorem satisfies_stepUpSession_iff (p : Option ServerTypes.Principal)
    (s : Option Auth.Session) (now : WallMs) :
    satisfies .stepUpSession p s now = true ↔
      ∃ tok sess, p = some (.session tok sess) ∧ s = some sess ∧
        Auth.sessionSteppedUp sess now = true :=
  steppedPrincipal_iff p s now

theorem satisfies_execute_iff (p : Option ServerTypes.Principal)
    (s : Option Auth.Session) (now : WallMs) :
    satisfies .execute p s now = true ↔
      (∃ tok sess, p = some (.session tok sess) ∧ s = some sess ∧
        Auth.sessionSteppedUp sess now = true) ∨
      (∃ k, p = some (.apiKey k) ∧ Cap.leB Cap.operator k.cap = true) := by
  simp only [satisfies, Bool.or_eq_true]
  constructor
  · intro h
    rcases h with h | h
    · exact Or.inl ((steppedPrincipal_iff p s now).mp h)
    · right
      cases p with
      | none => simp at h
      | some pr =>
          cases pr with
          | session tok sess => simp at h
          | apiKey k => exact ⟨k, rfl, h⟩
  · intro h
    rcases h with h | h
    · exact Or.inl ((steppedPrincipal_iff p s now).mpr h)
    · right
      obtain ⟨k, rfl, hk⟩ := h
      exact hk

/-- Anonymous satisfies no credentialed requirement (anonymous-no-tools analog). -/
theorem satisfies_none_none (r : AuthRequirement) (now : WallMs)
    (h : r = .authenticated ∨ r = .humanSession ∨ r = .stepUpSession ∨ r = .execute) :
    satisfies r none none now = false := by
  rcases h with rfl | rfl | rfl | rfl <;> rfl

theorem satisfies_authenticated_none (s : Option Auth.Session) (now : WallMs) : satisfies .authenticated none s now = false := rfl
theorem satisfies_humanSession_none (s : Option Auth.Session) (now : WallMs) : satisfies .humanSession none s now = false := rfl
theorem satisfies_stepUpSession_none (s : Option Auth.Session) (now : WallMs) : satisfies .stepUpSession none s now = false := rfl
theorem satisfies_execute_none (now : WallMs) : satisfies .execute none (@none Auth.Session) now = false := rfl
theorem satisfies_humanSession_apiKey (k : Auth.ApiKey) (s : Option Auth.Session) (now : WallMs) : satisfies .humanSession (some (.apiKey k)) s now = false := rfl

theorem satisfies_stepUpSession_apiKey (k : Auth.ApiKey) (s : Option Auth.Session) (now : WallMs) : satisfies .stepUpSession (some (.apiKey k)) s now = false := by
  cases s <;> rfl

theorem satisfies_execute_bot_apiKey (k : Auth.ApiKey) (s : Option Auth.Session)
    (now : WallMs) (hk : k.cap = Cap.bot) :
    satisfies .execute (some (.apiKey k)) s now = false := by
  cases s <;> simp [satisfies, steppedPrincipal, hk, Cap.leB, Cap.operator, Cap.bot]

theorem denyStatus_stepUp_403 : denyStatus .stepUpSession = 403 := rfl
theorem denyStatus_execute_403 : denyStatus .execute = 403 := rfl
theorem denyStatus_humanSession_403 : denyStatus .humanSession = 403 := rfl
theorem denyStatus_authenticated_401 : denyStatus .authenticated = 401 := rfl

/-! ### Table pinning on concrete requests (paths verified against `Http.route`) -/

theorem pin_tuiFrame_authenticated : requirementFor ⟨.GET, "/api/v1/tui", [], ""⟩ = .authenticated := rfl
theorem pin_apiTerminal_stepUpSession : requirementFor ⟨.GET, "/api/v1/terminal/dev1", [], ""⟩ = .stepUpSession := rfl
theorem pin_nodeHeartbeat_nodePop : requirementFor ⟨.POST, "/api/v1/node/heartbeat/dev1", [], ""⟩ = .nodePop := rfl
theorem pin_nodeConnect_nodePop : requirementFor ⟨.POST, "/api/v1/node/connect/dev1", [], ""⟩ = .nodePop := rfl
theorem pin_controlPipe_authenticated : requirementForRoute .GET (.controlPipe "s1") = .authenticated := rfl
theorem pin_mcp_mcpBearer : requirementFor ⟨.POST, "/mcp", [], ""⟩ = .mcpBearer := rfl
theorem pin_oauthAuthorize_oauthBrowser : requirementFor ⟨.GET, "/oauth/authorize", [], ""⟩ = .oauthBrowser := rfl
theorem pin_apiProcesses_GET_authenticated : requirementFor ⟨.GET, "/api/v1/processes/dev1", [], ""⟩ = .authenticated := rfl
theorem pin_apiProcesses_POST_execute : requirementFor ⟨.POST, "/api/v1/processes/dev1", [], ""⟩ = .execute := rfl
theorem pin_apiMe_DELETE_humanSession : requirementFor ⟨.DELETE, "/api/v1/me", [], ""⟩ = .humanSession := rfl
theorem pin_apiMe_GET_authenticated : requirementFor ⟨.GET, "/api/v1/me", [], ""⟩ = .authenticated := rfl
theorem pin_healthz_public : requirementFor ⟨.GET, "/healthz", [], ""⟩ = .public := rfl
theorem pin_status_publicMinimal : requirementFor ⟨.GET, "/api/v1/status", [], ""⟩ = .publicMinimal := rfl
theorem pin_oauthRevoke_public : requirementFor ⟨.POST, "/oauth/revoke", [], ""⟩ = .public := rfl
theorem pin_authQrApprove_humanSession : requirementFor ⟨.POST, "/api/v1/auth/qr/approve", [], ""⟩ = .humanSession := rfl
theorem pin_apiTokens_POST_humanSession : requirementFor ⟨.POST, "/api/v1/tokens", [], ""⟩ = .humanSession := rfl
theorem pin_class_tuiFrame_api : classForRoute .tuiFrame = .api := rfl
theorem pin_class_mcp : classForRoute .mcp = .mcp := rfl
theorem pin_class_nodeConnect : classForRoute (.nodeConnect "dev1") = .node := rfl
theorem pin_class_healthz_internal : classForRoute .healthz = .internal := rfl

theorem pin_enrollApprove_stepUpSession : requirementFor ⟨.POST, "/api/v1/enroll/approve", [], ""⟩ = .stepUpSession := rfl
theorem originAllowed_session_mismatch {tok : String} {sess : Auth.Session} {req : Http.Request} {orig o : String}
    (h : Http.getHeader req "origin" = some o) (hne : o ≠ orig) :
    originAllowed (some (.session tok sess)) req orig = false := by
  simp [originAllowed, h, hne]
theorem originAllowed_apiKey (k : Auth.ApiKey) (req : Http.Request) (orig : String) :
    originAllowed (some (.apiKey k)) req orig = true := rfl
theorem persistsState_get_false (r : Http.Route) : persistsState .GET r = false := rfl
theorem persistsState_qrStart_false : persistsState .POST .authQrStart = false := rfl
theorem persistsState_enrollStart_false : persistsState .POST .enrollStart = false := rfl

end Rc.ServerPolicy
