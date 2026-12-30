import Rc.Core
import Rc.Http
import Rc.Json
import Rc.Lock
import Rc.Auth
import Rc.Domain
import Rc.OAuthMcp
import Rc.Flows
import Rc.Tui
import Rc.ServerWeb
import Rc.ServerAuth
import Rc.ServerFlows

/-!
# Rc.ServerRoutes: Complete pure multi-user control-plane dispatcher

Wires Passkey setup/login/logout, multi-user `User → Workspace → Device → Process`,
Ed25519 API key PoP, Node 410 tombstone reconciliation, OAuth 2.1 token rotation,
live MCP tools, and the shared 2D cell-grid TUI + static browser viewer.
-/
namespace Rc.ServerRoutes

def serverVersion : String := "rc-lean 0.23.2"

structure FullState where
  nodeName : String
  publicMode : Bool
  lock : Lock.LockState
  auth : Auth.AuthState
  domain : Domain.DomainState
  oauth : OAuthMcp.OAuthState
  flows : Flows.FlowState

def FullState.init (nodeName : String) (publicMode : Bool) : FullState :=
  ⟨nodeName, publicMode, .missing, Auth.AuthState.empty, Domain.DomainState.empty, OAuthMcp.OAuthState.empty, Flows.FlowState.empty⟩

def isLocked : Lock.LockState → Bool
  | .locked .. => true | _ => false

def hexDecode (s : String) : Option ByteArray := ServerWeb.hexDecode s

def parseNatSimple (s : String) : Option Nat :=
  if s.isEmpty then none
  else s.toList.foldl (fun acc c =>
    acc.bind fun n => if '0' ≤ c ∧ c ≤ '9' then some (n * 10 + (c.toNat - '0'.toNat)) else none) (some 0)

def resolveUser (pol : Auth.AuthPolicy) (st : FullState) (now : WallMs)
    (req : Http.Request) : Option (String × Bool) :=
  match Http.getCookie req "rc_session" with
  | some tok => (Auth.verifySession st.auth now tok).map fun s => (s.userId, true)
  | none =>
      match Http.getHeader req "x-rc-key-id", Http.getHeader req "x-rc-timestamp",
            Http.getHeader req "x-rc-nonce", Http.getHeader req "x-rc-signature" with
      | some kid, some tsStr, some nonce, some sigHex =>
          (parseNatSimple tsStr).bind fun ts =>
            (hexDecode sigHex).bind fun sig =>
              let mStr := match req.method with | .GET => "GET" | .POST => "POST" | .PATCH => "PATCH" | .DELETE => "DELETE" | .OPTIONS => "OPTIONS" | _ => "GET"
              (Auth.verifyApiKey pol st.auth now kid mStr req.path ⟨ts⟩ nonce req.body.toUTF8 sig).map fun k => (k.userId, false)
      | _, _, _, _ => none

def errJson (status : Nat) (msg : String) : Http.Response := ServerWeb.errJson status msg

def tuiOfState (st : FullState) (onlineIds : List String := []) : Tui.TuiState :=
  let devs := ⟨"local", st.nodeName, "local", true, true⟩ ::
    st.domain.devices.map fun d => ⟨d.id, d.name, d.platform, onlineIds.contains d.id, false⟩
  let rows := st.domain.processes.map fun p =>
    let ps := match p.state with
      | .starting | .running => Tui.ProcStatus.running
      | .exited => Tui.ProcStatus.exited (p.exitCode.getD 0)
      | .lost => Tui.ProcStatus.lost
    ⟨p.id, p.command, 0, ps, p.journal.totalBytes, []⟩
  ⟨st.nodeName, st.publicMode, isLocked st.lock, devs, "local", rows, 0, .none, .normal, ""⟩

def dispatch (st : FullState) (authPol : Auth.AuthPolicy) (oauthPol : OAuthMcp.OAuthPolicy)
    (now : WallMs) (freshHex : String) (freshChal : ByteArray)
    (req : Http.Request) (cols rows : Nat) (onlineIds : List String := []) : FullState × Http.Response :=
  match Http.route req with
  | .index | .pageDevices | .pageDevice _ | .pageAccess _ | .pageApi | .pageMcp | .pageAccount | .pageSignup =>
      let uid := (resolveUser authPol st now req).map Prod.fst
      let origin := ServerFlows.requestBaseUrl req oauthPol.resource
      (st, ServerFlows.renderHtmlPage authPol st.auth st.domain uid (Http.route req) origin onlineIds)
  | .tuiFrame =>
      (st, Http.mkResponse 200 [("Content-Type", "text/plain; charset=utf-8")]
        (Tui.renderAnsi (tuiOfState st onlineIds) cols rows))
  | .healthz =>
      (st, Http.mkResponse 200 [("Content-Type", "text/plain")] "ok")
  | .status =>
      let body := Json.stringify (.obj [
        ("version", .str serverVersion),
        ("public", .bool st.publicMode),
        ("publicSignup", .bool authPol.publicSignup),
        ("setupTokenRequired", .bool authPol.setupToken.isSome),
        ("setupRequired", .bool st.auth.users.isEmpty),
        ("users", .num st.auth.users.length),
        ("locked", .bool (isLocked st.lock))])
      (st, Http.jsonResponse 200 body)
  | .authSetupOptions =>
      let tok := Http.getHeader req "x-rc-setup-token"
      match Auth.startCeremony authPol st.auth now freshHex freshChal .setup none tok with
      | .error e => (st, errJson 403 e)
      | .ok a' =>
          let body := Json.stringify (.obj [("ceremonyId", .str freshHex), ("challenge", .str (hexEncode freshChal))])
          ({ st with auth := a' }, Http.jsonResponse 200 body)
  | .authSetupVerify =>
      let (a', d', r) := ServerAuth.finishReg authPol st.auth st.domain now freshHex req.body .setup
      ({ st with auth := a', domain := d' }, r)
  | .authSignupOptions =>
      match Auth.startCeremony authPol st.auth now freshHex freshChal .register none none with
      | .error e => (st, errJson 403 e)
      | .ok a' =>
          let body := Json.stringify (.obj [("ceremonyId", .str freshHex), ("challenge", .str (hexEncode freshChal))])
          ({ st with auth := a' }, Http.jsonResponse 200 body)
  | .authSignupVerify =>
      let (a', d', r) := ServerAuth.finishReg authPol st.auth st.domain now freshHex req.body .register
      ({ st with auth := a', domain := d' }, r)
  | .authQrStart =>
      let (fl', r) := ServerFlows.handleQrStart st.flows now freshHex (ServerFlows.requestBaseUrl req oauthPol.resource); ({ st with flows := fl' }, r)
  | .authQrApprove =>
      match resolveUser authPol st now req with
      | none => (st, errJson 401 "unauthorized")
      | some (uid, _) => let (a', fl', r) := ServerFlows.handleQrApprove authPol st.auth st.flows now uid freshHex req; ({ st with auth := a', flows := fl' }, r)
  | .authQrPoll =>
      let (fl', r) := ServerFlows.handleQrPoll st.flows now req; ({ st with flows := fl' }, r)
  | .enrollStart =>
      let (fl', r) := ServerFlows.handleEnrollStart st.flows now freshHex (ServerFlows.requestBaseUrl req oauthPol.resource) req; ({ st with flows := fl' }, r)
  | .enrollApprove =>
      match resolveUser authPol st now req with
      | none => (st, errJson 401 "unauthorized")
      | some (uid, _) => let (d', fl', r) := ServerFlows.handleEnrollApprove st.domain st.flows now uid freshHex req; ({ st with domain := d', flows := fl' }, r)
  | .enrollPoll => (st, ServerFlows.handleEnrollPoll st.flows now req)
  | .apiEvents | .apiTerminal _ | .nodeConnect _ => (st, errJson 400 "handled_in_server_io")
  | .authLoginOptions =>
      match Auth.startCeremony authPol st.auth now freshHex freshChal .login none none with
      | .error e => (st, errJson 400 e)
      | .ok a' =>
          let body := Json.stringify (.obj [("ceremonyId", .str freshHex), ("challenge", .str (hexEncode freshChal))])
          ({ st with auth := a' }, Http.jsonResponse 200 body)
  | .authLoginVerify =>
      let (a', r) := ServerAuth.finishLogin authPol st.auth now freshHex req.body
      ({ st with auth := a' }, r)
  | .authLogout =>
      let a' := match Http.getCookie req "rc_session" with
        | some tok => Auth.logoutSession st.auth tok | none => st.auth
      ({ st with auth := a' }, Http.jsonResponse 200 "{\"ok\":true}"
        [("Set-Cookie", "rc_session=; Max-Age=0; HttpOnly; SameSite=Lax; Path=/")])
  | .apiMe =>
      match resolveUser authPol st now req with
      | none => (st, errJson 401 "unauthorized")
      | some (uid, isHuman) =>
          if req.method = .DELETE then
            if !isHuman then (st, errJson 403 "human_session_required")
            else
              let a' := { st.auth with
                users := st.auth.users.filter fun u => decide (u.id ≠ uid)
                creds := st.auth.creds.filter fun c => decide (c.userId ≠ uid)
                apiKeys := st.auth.apiKeys.filter fun k => decide (k.userId ≠ uid)
                sessions := st.auth.sessions.filter fun s => decide (s.userId ≠ uid) }
              let d' := Domain.deleteAccount st.domain uid
              ({ st with auth := a', domain := d' }, Http.jsonResponse 200 "{\"deleted\":true}")
          else if req.method = .PATCH then
            let name := (Json.parse req.body >>= fun j => Json.getStr j "displayName").getD ""
            if name.isEmpty then (st, errJson 400 "invalid_name")
            else
              let a' := { st.auth with users := st.auth.users.map fun u => if u.id = uid then { u with displayName := name } else u }
              ({ st with auth := a' }, Http.jsonResponse 200 (Json.stringify (.obj [("userId", .str uid), ("displayName", .str name)])))
          else
            let dn := (st.auth.users.find? fun u => decide (u.id = uid)).map (·.displayName) |>.getD uid
            (st, Http.jsonResponse 200 (Json.stringify (.obj [("userId", .str uid), ("displayName", .str dn)])))
  | .apiWorkspaces =>
      match resolveUser authPol st now req with
      | none => (st, errJson 401 "unauthorized")
      | some (uid, _) =>
          if req.method = .POST then
            let name := (Json.parse req.body >>= fun j => Json.getStr j "name").getD ""
            match Domain.createWorkspace st.domain ("ws-" ++ freshHex) name uid false with
            | .error e => (st, errJson 400 e)
            | .ok d' => ({ st with domain := d' }, Http.jsonResponse 201 (Json.stringify (.obj [("id", .str ("ws-" ++ freshHex))])))
          else
            let mine := st.domain.workspaces.filter fun w => (Domain.roleIn w uid).isSome
            let arr := mine.map fun w => Json.Value.obj [("id", .str w.id), ("name", .str w.name)]
            (st, Http.jsonResponse 200 (Json.stringify (.obj [("workspaces", .arr arr)])))
  | .apiWorkspace wsId =>
      match resolveUser authPol st now req with
      | none => (st, errJson 401 "unauthorized")
      | some (uid, _) =>
          let (d', r) := ServerFlows.handleWorkspace st.domain uid wsId req
          ({ st with domain := d' }, r)
  | .apiWorkspaceMembers wsId =>
      match resolveUser authPol st now req with
      | none => (st, errJson 401 "unauthorized")
      | some (uid, _) =>
          let (d', r) := ServerFlows.handleWorkspaceMembers st.auth st.domain uid wsId req
          ({ st with domain := d' }, r)
  | .apiDevices =>
      match resolveUser authPol st now req with
      | none => (st, errJson 401 "unauthorized")
      | some (uid, _) =>
          if req.method = .POST then
            match Json.parse req.body with
            | none => (st, errJson 400 "bad_json")
            | some j =>
                let wsId := (Json.getStr j "workspaceId").getD ""
                let name := (Json.getStr j "name").getD "node"
                let plat := (Json.getStr j "platform").getD "linux"
                let pk := (Json.getStr j "pubkey").bind hexDecode |>.getD ByteArray.empty
                let dev : Domain.Device := ⟨"dev-" ++ freshHex, wsId, name, plat, pk, 0⟩
                match Domain.enrollDevice st.domain uid dev with
                | .error e => (st, errJson 403 e)
                | .ok d' => ({ st with domain := d' }, Http.jsonResponse 201 (Json.stringify (.obj [("id", .str dev.id)])))
          else
            let ds := Domain.devicesForUser st.domain uid
            let arr := ds.map fun d => Json.Value.obj [
              ("id", .str d.id), ("workspaceId", .str d.workspaceId),
              ("name", .str d.name), ("platform", .str d.platform), ("online", .bool (onlineIds.contains d.id))]
            (st, Http.jsonResponse 200 (Json.stringify (.obj [("devices", .arr arr)])))
  | .apiDevice devId =>
      match resolveUser authPol st now req with
      | none => (st, errJson 401 "unauthorized")
      | some (uid, _) =>
          if req.method = .PATCH then
            let name := (Json.parse req.body >>= fun j => Json.getStr j "name").getD ""
            match Domain.renameDevice st.domain uid devId name with
            | .error e => (st, errJson 403 e)
            | .ok d' => ({ st with domain := d' }, Http.jsonResponse 200 (Json.stringify (.obj [("id", .str devId), ("name", .str name)])))
          else if req.method = .DELETE then
            match Domain.deleteDevice st.domain uid devId with
            | .error e => (st, errJson 403 e)
            | .ok d' => ({ st with domain := d' }, Http.jsonResponse 200 "{\"deleted\":true}")
          else (st, errJson 405 "method_not_allowed")
  | .apiProcesses devId =>
      match resolveUser authPol st now req with
      | none => (st, errJson 401 "unauthorized")
      | some _ =>
          let arr := (st.domain.processes.filter fun p => decide (p.deviceId = devId)).map fun p =>
            Json.Value.obj [("id", .str p.id), ("command", .str p.command)]
          (st, Http.jsonResponse 200 (Json.stringify (.obj [("device", .str devId), ("processes", .arr arr)])))
  | .apiTokens =>
      match resolveUser authPol st now req with
      | none => (st, errJson 401 "unauthorized")
      | some (uid, isHuman) =>
          let (a', r) := ServerAuth.handleTokens st.auth uid freshHex isHuman req; ({ st with auth := a' }, r)
  | .apiToken keyId =>
      match resolveUser authPol st now req with
      | none => (st, errJson 401 "unauthorized")
      | some (uid, isHuman) =>
          let (a', r) := ServerAuth.handleToken st.auth uid keyId isHuman req; ({ st with auth := a' }, r)
  | .nodeHeartbeat devId =>
      match Domain.checkHeartbeat st.domain devId with
      | .ok _ => (st, Http.jsonResponse 200 "{\"status\":\"ok\"}")
      | .revoked410 _ => (st, errJson 410 "device_revoked")
      | .unknown404 => (st, errJson 404 "unknown_device")
  | .controlPipe _ => (st, errJson 400 "websocket_upgrade_required")
  | .oauthMeta =>
      (st, Http.jsonResponse 200 (Json.stringify (.obj [
        ("issuer", .str oauthPol.resource),
        ("authorization_endpoint", .str (oauthPol.resource ++ "/oauth/authorize")),
        ("token_endpoint", .str (oauthPol.resource ++ "/oauth/token")),
        ("registration_endpoint", .str (oauthPol.resource ++ "/oauth/register"))])))
  | .oauthRegister =>
      match OAuthMcp.registerClient st.oauth ("cli-" ++ freshHex) with
      | .error e => (st, errJson 400 e)
      | .ok o' => ({ st with oauth := o' }, Http.jsonResponse 201 (Json.stringify (.obj [("client_id", .str ("cli-" ++ freshHex))])))
  | .oauthAuthorize =>
      match resolveUser authPol st now req with
      | none => (st, errJson 401 "unauthorized")
      | some (uid, _) =>
          match Json.parse req.body with
          | none => (st, errJson 400 "bad_json")
          | some j =>
              let cid := (Json.getStr j "client_id").getD ""
              let chal := (Json.getStr j "code_challenge").getD ""
              let scope := (Json.getStr j "scope").getD "mcp:observe"
              let cap := if scope = "mcp:terminal" then Cap.mcpTerminal else Cap.mcpObserve
              match OAuthMcp.issueAuthCode oauthPol st.oauth now ("code-" ++ freshHex) uid cid chal cap with
              | .error e => (st, errJson 400 e)
              | .ok o' => ({ st with oauth := o' }, Http.jsonResponse 200 (Json.stringify (.obj [("code", .str ("code-" ++ freshHex))])))
  | .oauthToken =>
      let (o', r) := ServerWeb.handleOAuthToken oauthPol st.oauth now freshHex req.body
      ({ st with oauth := o' }, r)
  | .oauthRevoke =>
      let famId := (Json.parse req.body >>= fun j => Json.getStr j "family_id").getD ""
      ({ st with oauth := OAuthMcp.revokeFamily st.oauth famId }, Http.jsonResponse 200 "{\"revoked\":true}")
  | .mcp => (st, errJson 400 "handled_in_server_io")
  | .notFound => (st, errJson 404 "not_found")

/-! ### Theorems -/

theorem healthz_200 (st : FullState) (ap : Auth.AuthPolicy) (op : OAuthMcp.OAuthPolicy)
    (now : WallMs) (fh : String) (fc : ByteArray) (c r : Nat) :
    (dispatch st ap op now fh fc ⟨.GET, "/healthz", [], ""⟩ c r).2.status = 200 := rfl

theorem unknown_404 (st : FullState) (ap : Auth.AuthPolicy) (op : OAuthMcp.OAuthPolicy)
    (now : WallMs) (fh : String) (fc : ByteArray) (c r : Nat) :
    (dispatch st ap op now fh fc ⟨.GET, "/nope", [], ""⟩ c r).2.status = 404 := rfl

theorem unauthenticated_me_401 (st : FullState) (ap : Auth.AuthPolicy) (op : OAuthMcp.OAuthPolicy)
    (now : WallMs) (fh : String) (fc : ByteArray) (c r : Nat) :
    (dispatch st ap op now fh fc ⟨.GET, "/api/v1/me", [], ""⟩ c r).2.status = 401 := rfl

end Rc.ServerRoutes
