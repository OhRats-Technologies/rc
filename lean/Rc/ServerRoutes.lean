import Rc.Core
import Rc.Http
import Rc.Json
import Rc.Lock
import Rc.LockChain
import Rc.Auth
import Rc.AuthControl
import Rc.Domain
import Rc.OAuthMcp
import Rc.Flows
import Rc.Tui
import Rc.ServerWeb
import Rc.ServerAuth
import Rc.ServerFlows
import Rc.ServerOAuth
import Rc.ServerControl
import Rc.ServerPolicy
import Rc.ServerTypes
import Rc.ServerWebJs
import Rc.Turnstile
import Rc.Version
import Rc.WebAuthn
import Rc.GrantWire
import Rc.Permit
import Rc.FFI

/-!
# Rc.ServerRoutes: Complete pure multi-user control-plane dispatcher

Every route passes the `Rc.ServerPolicy` gate first (BigD `safeStep` pattern):
unauthenticated/insufficient-evidence requests never reach a handler.
State is `ServerTypes.FullState`; credentials are drawn independently from the
per-request CSPRNG pool (`ServerTypes.drawFresh`) — never reused across purposes.
-/
namespace Rc.ServerRoutes

abbrev FullState := ServerTypes.FullState

def serverVersion : String := Version.serverVersion

def isLocked : Lock.LockState → Bool
  | .locked .. => true | _ => false

def hexDecode (s : String) : Option ByteArray := ServerWeb.hexDecode s

def parseNatSimple (s : String) : Option Nat :=
  if s.isEmpty then none
  else s.toList.foldl (fun acc c =>
    acc.bind fun n => if '0' ≤ c ∧ c ≤ '9' then some (n * 10 + (c.toNat - '0'.toNat)) else none) (some 0)

def errJson (status : Nat) (msg : String) : Http.Response := ServerWeb.errJson status msg

def safeNext (s : String) : String :=
  if s.startsWith "/" && !s.startsWith "//" &&
     !(s.toList.any fun c => decide (c.toNat ≤ 32 || c.toNat = 127) || c == '\\') then s else ""

def rpIdOfOrigin (origin : String) : String :=
  let rest := match (origin.splitOn "://") with
    | _ :: r :: _ => r
    | _ => origin
  let auth := (rest.splitOn "/").headD ""
  if auth.startsWith "[" then
    String.ofList (((auth.splitOn "]").headD "").toList.drop 1)
  else
    String.ofList (auth.toList.takeWhile (fun c => c ≠ ':'))

def expectOfOrigin (origin : String) : WebAuthn.Expect :=
  ⟨rpIdOfOrigin origin, origin⟩

def denyMsg : ServerPolicy.AuthRequirement → String
  | .stepUpSession => "step_up_required"
  | .humanSession => "human_session_required"
  | .execute => "execute_forbidden"
  | _ => "unauthorized"

def cookieTok (req : Http.Request) : String := (Http.getCookie req "rc_session").getD ""

def dispatch (st : FullState) (authPol : Auth.AuthPolicy) (oauthPol : OAuthMcp.OAuthPolicy)
    (now : WallMs) (pool : List String) (freshChal : ByteArray)
    (req : Http.Request) (cols rows : Nat) (onlineIds : List String := [])
    (serverPubkeyHex : String := "") (turnstile : Option Turnstile.TurnstileProof := none)
    (clockSkewMs : Nat := 60000) : FullState × Http.Response :=
  let pr := ServerTypes.resolvePrincipal authPol st.auth now req
  let stepUpSess : Option Auth.Session := match pr with
    | some (.session _ s) => if Auth.sessionSteppedUp s now then some s else none
    | _ => none
  let requirement := ServerPolicy.requirementFor req
  let origin := ServerFlows.requestBaseUrl req oauthPol.issuer
  if !ServerPolicy.originAllowed pr req origin then
    (st, errJson 403 "bad_origin")
  else if !ServerPolicy.satisfies requirement pr stepUpSess now then
    (st, errJson (ServerPolicy.denyStatus requirement) (denyMsg requirement))
  else
    let clk : Permit.ClockPolicy := ⟨⟨clockSkewMs⟩⟩
    let exp := expectOfOrigin origin
    let secureCookie := origin.startsWith "https://"
    let tok := cookieTok req
    let uidOpt := pr.map ServerTypes.Principal.userId
    match Http.route req with
    | .index | .pageLogin | .pageDevices | .pageDevice _ | .pageAccess _ | .pageApi | .pageMcp | .pageAccount | .pageSignup =>
        (st, ServerFlows.renderHtmlPage authPol st.auth st.domain uidOpt (Http.route req) origin onlineIds
          (safeNext ((Http.queryParam req "next").getD "")))
    | .appJs =>
        (st, Http.mkResponse 200 [("Content-Type", "application/javascript"), ("Cache-Control", "no-store")] ServerWebJs.script)
    | .tuiFrame =>
        (st, Http.mkResponse 200 [("Content-Type", "text/plain; charset=utf-8")]
          (Tui.renderAnsi (ServerTypes.tuiForUser st (uidOpt.getD "") onlineIds) cols rows))
    | .healthz => (st, Http.mkResponse 200 [("Content-Type", "text/plain")] "ok")
    | .status =>
        (st, Http.jsonResponse 200 (Json.stringify (.obj [
          ("version", .str serverVersion), ("publicSignup", .bool authPol.publicSignup)])))
    | .authSetupOptions | .authSignupOptions | .authLoginOptions =>
        let (cid, _) := ServerTypes.drawFresh (ServerTypes.dedupStrings pool)
        let kind := match Http.route req with
          | .authSetupOptions => Auth.CeremonyKind.setup
          | .authSignupOptions => Auth.CeremonyKind.register
          | _ => Auth.CeremonyKind.login
        match Auth.startCeremony authPol st.auth now cid freshChal kind none
            (Http.getHeader req "x-rc-setup-token") with
        | .error e => (st, errJson 403 e)
        | .ok a' =>
            ({ st with auth := a' }, Http.jsonResponse 200 (Json.stringify (.obj [
              ("ceremonyId", .str cid), ("challenge", .str (hexEncode freshChal))])))
    | .authSetupVerify | .authSignupVerify =>
        let kind := if (Http.route req) == .authSetupVerify then Auth.CeremonyKind.setup else Auth.CeremonyKind.register
        let (a', d', r) := ServerAuth.finishReg authPol st.auth st.domain now pool req.body kind exp turnstile secureCookie
        ({ st with auth := a', domain := d' }, r)
    | .authLoginVerify =>
        let (stk, _) := ServerTypes.drawFresh (ServerTypes.dedupStrings pool)
        let (a', r) := ServerAuth.finishLogin authPol st.auth now exp stk req.body secureCookie
        ({ st with auth := a' }, r)
    | .authLogout =>
        if req.method ≠ .POST then (st, errJson 405 "method_not_allowed")
        else let a' := Auth.logoutSession st.auth tok
        ({ st with auth := a' }, Http.jsonResponse 200 "{\"ok\":true}"
          [("Set-Cookie", ServerAuth.clearCookieHeader secureCookie)])
    | .authStepUpOptions =>
        let (cid, _) := ServerTypes.drawFresh (ServerTypes.dedupStrings pool)
        let (a', r) := ServerAuth.startStepUp authPol st.auth now cid freshChal tok
        ({ st with auth := a' }, r)
    | .authStepUpVerify =>
        let (a', r) := ServerAuth.finishStepUpHttp authPol st.auth now exp tok req.body
        ({ st with auth := a' }, r)
    | .controlAuthOptions =>
        let pool' := ServerTypes.dedupStrings pool
        let (azid, p1) := ServerTypes.drawFresh pool'
        let (cid, _) := ServerTypes.drawFresh p1
        let (a', r) := ServerAuth.startControlAuthHttp authPol st.auth now azid cid freshChal tok req.body
        ({ st with auth := a' }, r)
    | .controlAuthVerify =>
        let (a', r) := ServerAuth.finishControlAuthHttp authPol st.auth now exp tok req.body
        ({ st with auth := a' }, r)
    | .controlClient keyId =>
        (st, ServerAuth.controlClientStatus st.auth now tok keyId)
    | .controlGrantPrepare =>
        match AuthControl.mkStepUpSession st.auth now tok with
        | none => (st, errJson 403 "step_up_required")
        | some ev => ServerControl.handleControlGrantPrepare st authPol now origin req tok ev
    | .controlOpen =>
        match AuthControl.mkStepUpSession st.auth now tok with
        | none => (st, errJson 403 "step_up_required")
        | some ev => (st, ServerControl.handleControlOpen st now clk req tok ev)
    | .mcpGrant gid => ServerOAuth.handleGrantDelete st now req pr gid
    | .authQrStart =>
        let (fl', r) := ServerFlows.handleQrStart st.flows now pool origin req
        ({ st with flows := fl' }, r)
    | .authQrInfo => (st, ServerFlows.handleQrInfo st.flows now req)
    | .authQrApprove =>
        match AuthControl.mkStepUpSession st.auth now tok with
        | none => (st, errJson 403 "step_up_required")
        | some ev =>
            let (a', fl', r) := ServerFlows.handleQrApprove authPol st.auth st.flows now pool req tok ev
            ({ st with auth := a', flows := fl' }, r)
    | .authQrPoll =>
        let (fl', r) := ServerFlows.handleQrPoll st.flows now req secureCookie
        ({ st with flows := fl' }, r)
    | .enrollStart =>
        let (fl', r) := ServerFlows.handleEnrollStart st.flows now pool origin req
        ({ st with flows := fl' }, r)
    | .enrollApprove =>
        match AuthControl.mkStepUpSession st.auth now tok with
        | none => (st, errJson 403 "step_up_required")
        | some ev =>
            let (d', fl', r) := ServerFlows.handleEnrollApprove st.domain st.flows now pool tok ev req
            ({ st with domain := d', flows := fl' }, r)
    | .enrollPoll => (st, ServerFlows.handleEnrollPoll st.flows now req serverPubkeyHex)
    | .apiMe =>
        match pr with
        | none => (st, errJson 401 "unauthorized")
        | some p => ServerFlows.handleApiMe st p req
    | .apiWorkspaces =>
        match pr with
        | none => (st, errJson 401 "unauthorized")
        | some p => ServerFlows.handleApiWorkspaces st p pool req
    | .apiWorkspace wsId =>
        let (d', r) := ServerFlows.handleWorkspace st.domain (uidOpt.getD "") wsId req
        ({ st with domain := d' }, r)
    | .apiWorkspaceMembers wsId =>
        let (d', r) := ServerFlows.handleWorkspaceMembers st.auth st.domain (uidOpt.getD "") wsId req
        ({ st with domain := d' }, r)
    | .apiDevices =>
        match pr with
        | none => (st, errJson 401 "unauthorized")
        | some p => ServerFlows.handleApiDevices st p pool onlineIds req
    | .apiDevice devId =>
        match pr with
        | none => (st, errJson 401 "unauthorized")
        | some p => ServerFlows.handleApiDevice st p devId req
    | .apiProcesses devId =>
        match pr with
        | none => (st, errJson 401 "unauthorized")
        | some p =>
            if !Domain.hasDeviceCap st.domain p.userId devId Cap.mcpObserve then
              (st, errJson 403 "forbidden")
            else
              let arr := (st.domain.processes.filter fun prc => decide (prc.deviceId = devId)).map fun prc =>
                Json.Value.obj [("id", .str prc.id), ("command", .str prc.command)]
              (st, Http.jsonResponse 200 (Json.stringify (.obj [("device", .str devId), ("processes", .arr arr)])))
    | .apiTokens =>
        match pr with
        | none => (st, errJson 401 "unauthorized")
        | some p =>
            if req.method = .POST && stepUpSess.isNone then (st, errJson 403 "step_up_required")
            else
              let (keyHex, _) := ServerTypes.drawFresh (ServerTypes.dedupStrings pool)
              let (a', r) := ServerAuth.handleTokens st.auth p keyHex req
              ({ st with auth := a' }, r)
    | .apiToken keyId =>
        match pr with
        | none => (st, errJson 401 "unauthorized")
        | some p =>
            let (a', r) := ServerAuth.handleToken st.auth p keyId req
            ({ st with auth := a' }, r)
    | .oauthMeta => (st, ServerOAuth.handleMetadata oauthPol)
    | .oauthProtectedResource => (st, ServerOAuth.handleProtectedResource oauthPol)
    | .oauthRegister => ServerOAuth.handleRegister oauthPol st pool now req
    | .oauthAuthorize => ServerOAuth.handleAuthorize oauthPol st pool now req pr
    | .oauthConsentForm => (st, ServerOAuth.handleConsentForm oauthPol st now req pr)
    | .oauthConsentPrepare => ServerOAuth.handleConsentPrepare oauthPol st pool now req pr
    | .oauthConsentApprove => ServerOAuth.handleConsentApprove oauthPol st pool now req pr
    | .oauthConsentCancel => ServerOAuth.handleConsentCancel oauthPol st now req pr
    | .oauthToken => ServerOAuth.handleToken oauthPol st pool now req (st.auth.users.map (·.id))
    | .oauthRevoke => ServerOAuth.handleRevoke st req
    | .wsAuthority wsId => (st, ServerOAuth.handleWsAuthority st now req pr wsId onlineIds)
    | .wsAuthoritySync wsId => ServerOAuth.handleWsAuthoritySync st now req pr wsId
    | .nodeHeartbeat _ | .nodeConnect _ | .apiEvents | .apiTerminal _ | .mcp =>
        (st, errJson 409 "handled_by_live_io")
    | .controlPipe _ => (st, errJson 404 "not_found")
    | .deviceUpgrade _ => (st, errJson 404 "not_found")
    | .notFound => (st, errJson 404 "not_found")

/-! ### Theorems -/

theorem healthz_200 (st : FullState) (ap : Auth.AuthPolicy) (op : OAuthMcp.OAuthPolicy)
    (now : WallMs) (pool : List String) (fc : ByteArray) (c r : Nat) :
    (dispatch st ap op now pool fc ⟨.GET, "/healthz", [], ""⟩ c r).2.status = 200 := by
  have hr : Http.route (⟨.GET, "/healthz", [], ""⟩ : Http.Request) = .healthz := rfl
  simp [dispatch, hr, ServerPolicy.pin_healthz_public, ServerPolicy.satisfies_public, Http.mkResponse] <;> rfl

theorem unknown_404 (st : FullState) (ap : Auth.AuthPolicy) (op : OAuthMcp.OAuthPolicy)
    (now : WallMs) (pool : List String) (fc : ByteArray) (c r : Nat) :
    (dispatch st ap op now pool fc ⟨.GET, "/nope", [], ""⟩ c r).2.status = 404 := by
  have hreq : ServerPolicy.requirementFor (⟨.GET, "/nope", [], ""⟩ : Http.Request) = .public := rfl
  have hr : Http.route (⟨.GET, "/nope", [], ""⟩ : Http.Request) = .notFound := rfl
  simp [dispatch, hreq, hr, ServerPolicy.satisfies_public, errJson, ServerWeb.errJson, Http.jsonResponse, Http.mkResponse] <;> rfl

theorem unauthenticated_tui_401 (st : FullState) (ap : Auth.AuthPolicy) (op : OAuthMcp.OAuthPolicy)
    (now : WallMs) (pool : List String) (fc : ByteArray) (c r : Nat) :
    (dispatch st ap op now pool fc ⟨.GET, "/api/v1/tui", [], ""⟩ c r).2.status = 401 := by
  have hpr : ServerTypes.resolvePrincipal ap st.auth now (⟨.GET, "/api/v1/tui", [], ""⟩ : Http.Request) = none :=
    ServerTypes.resolvePrincipal_none_of_no_auth rfl rfl rfl rfl rfl
  simp [dispatch, hpr, ServerPolicy.originAllowed, ServerPolicy.pin_tuiFrame_authenticated, ServerPolicy.satisfies_authenticated_none, ServerPolicy.denyStatus_authenticated_401, errJson, ServerWeb.errJson, Http.jsonResponse, Http.mkResponse]

theorem unauthenticated_me_401 (st : FullState) (ap : Auth.AuthPolicy) (op : OAuthMcp.OAuthPolicy)
    (now : WallMs) (pool : List String) (fc : ByteArray) (c r : Nat) :
    (dispatch st ap op now pool fc ⟨.GET, "/api/v1/me", [], ""⟩ c r).2.status = 401 := by
  have hpr : ServerTypes.resolvePrincipal ap st.auth now (⟨.GET, "/api/v1/me", [], ""⟩ : Http.Request) = none :=
    ServerTypes.resolvePrincipal_none_of_no_auth rfl rfl rfl rfl rfl
  simp [dispatch, hpr, ServerPolicy.originAllowed, ServerPolicy.pin_apiMe_GET_authenticated, ServerPolicy.satisfies_authenticated_none, ServerPolicy.denyStatus_authenticated_401, errJson, ServerWeb.errJson, Http.jsonResponse, Http.mkResponse]

end Rc.ServerRoutes
