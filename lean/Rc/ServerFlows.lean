import Rc.Core
import Rc.Http
import Rc.Json
import Rc.Auth
import Rc.Domain
import Rc.Flows
import Rc.TerminalGate
import Rc.ServerWeb
import Rc.WebPages

/-!
# Rc.ServerFlows: Route handlers for Workspace/Device/Account lifecycle, QR/CLI login,
real Node enrollment, and Public Signup.
-/
namespace Rc.ServerFlows

def errJson := ServerWeb.errJson

def requestBaseUrl (req : Http.Request) (fallback : String) : String :=
  Flows.resolveOrigin (Http.getHeader req "host") (Http.getHeader req "x-forwarded-proto") fallback

def roleName (c : Cap) : String :=
  if Cap.leB Cap.owner c then "owner"
  else if Cap.leB Cap.operator c then "operator"
  else "viewer"

def parseRole (s : String) : Cap :=
  match s with
  | "owner" => Cap.owner
  | "operator" => Cap.operator
  | _ => Cap.viewer

def handleWorkspace (dom : Domain.DomainState) (uid wsId : String)
    (req : Http.Request) : Domain.DomainState × Http.Response :=
  if req.method = .PATCH then
    let name := (Json.parse req.body >>= fun j => Json.getStr j "name").getD ""
    match Domain.renameWorkspace dom uid wsId name with
    | .error e => (dom, errJson 400 e)
    | .ok d' => (d', Http.jsonResponse 200 (Json.stringify (.obj [("id", .str wsId), ("name", .str name)])))
  else if req.method = .DELETE then
    match Domain.deleteWorkspace dom uid wsId with
    | .error e => (dom, errJson 403 e)
    | .ok d' => (d', Http.jsonResponse 200 "{\"deleted\":true}")
  else (dom, errJson 405 "method_not_allowed")

def handleWorkspaceMembers (auth : Auth.AuthState) (dom : Domain.DomainState)
    (uid wsId : String) (req : Http.Request) : Domain.DomainState × Http.Response :=
  match Domain.findWorkspace dom wsId with
  | none => (dom, errJson 404 "workspace_not_found")
  | some ws =>
      if (Domain.roleIn ws uid).isNone then (dom, errJson 403 "not_a_member")
      else if req.method = .GET then
        let arr := ws.members.map fun m =>
          let dn := (auth.users.find? fun u => decide (u.id = m.1)).map (·.displayName) |>.getD m.1
          Json.Value.obj [("userId", .str m.1), ("displayName", .str dn), ("role", .str (roleName m.2))]
        (dom, Http.jsonResponse 200 (Json.stringify (.obj [("workspaceId", .str wsId), ("members", .arr arr)])))
      else if req.method = .POST then
        match Json.parse req.body with
        | none => (dom, errJson 400 "bad_json")
        | some j =>
            let target := (Json.getStr j "userId").getD ""
            let role := parseRole ((Json.getStr j "role").getD "operator")
            match Domain.upsertMember dom uid wsId target role with
            | .error e => (dom, errJson 403 e)
            | .ok d' => (d', Http.jsonResponse 200 "{\"ok\":true}")
      else if req.method = .DELETE then
        let target := (Json.parse req.body >>= fun j => Json.getStr j "userId").getD ""
        match Domain.removeMemberFromWs dom uid wsId target with
        | .error e => (dom, errJson 400 e)
        | .ok d' => (d', Http.jsonResponse 200 "{\"removed\":true}")
      else (dom, errJson 405 "method_not_allowed")

def handleQrStart (fl : Flows.FlowState) (now : WallMs) (freshCode baseUrl : String) :
    Flows.FlowState × Http.Response :=
  let fl' := Flows.startLoginCode fl now ⟨300000⟩ freshCode
  let url := baseUrl ++ "/#approve=" ++ freshCode
  let svg := Flows.renderQrSvg url
  let body := Json.stringify (.obj [("code", .str freshCode), ("url", .str url), ("svg", .str svg)])
  (fl', Http.jsonResponse 200 body)

def handleQrApprove (pol : Auth.AuthPolicy) (auth : Auth.AuthState) (fl : Flows.FlowState)
    (now : WallMs) (uid freshTok : String) (req : Http.Request) :
    Auth.AuthState × Flows.FlowState × Http.Response :=
  let code := (Json.parse req.body >>= fun j => Json.getStr j "code").getD ""
  match Flows.approveLoginCode pol auth fl now code uid freshTok with
  | .error e => (auth, fl, errJson 400 e)
  | .ok (a', fl') => (a', fl', Http.jsonResponse 200 "{\"approved\":true}")

def handleQrPoll (fl : Flows.FlowState) (now : WallMs) (req : Http.Request) :
    Flows.FlowState × Http.Response :=
  let code := (Http.queryParam req "code").getD ""
  match Flows.pollLoginCode fl now code with
  | (fl', .pending) => (fl', Http.jsonResponse 200 "{\"status\":\"pending\"}")
  | (fl', .expired) => (fl', Http.jsonResponse 200 "{\"status\":\"expired\"}")
  | (fl', .approved uid tok) =>
      let cookie := s!"rc_session={tok}; HttpOnly; SameSite=Lax; Path=/"
      let body := Json.stringify (.obj [("status", .str "approved"), ("userId", .str uid), ("token", .str tok)])
      (fl', Http.jsonResponse 200 body [("Set-Cookie", cookie)])

def handleEnrollStart (fl : Flows.FlowState) (now : WallMs) (freshCode baseUrl : String)
    (req : Http.Request) : Flows.FlowState × Http.Response :=
  match Json.parse req.body with
  | none => (fl, errJson 400 "bad_json")
  | some j =>
      let name := (Json.getStr j "name").getD "node"
      let plat := (Json.getStr j "platform").getD "Linux / amd64"
      let pk := (Json.getStr j "pubkey" >>= ServerWeb.hexDecode).getD ByteArray.empty
      match Flows.startEnroll fl now ⟨600000⟩ freshCode name plat pk with
      | .error e => (fl, errJson 400 e)
      | .ok fl' =>
          let url := baseUrl ++ "/#enroll=" ++ freshCode
          let body := Json.stringify (.obj [("code", .str freshCode), ("url", .str url)])
          (fl', Http.jsonResponse 200 body)

def handleEnrollApprove (dom : Domain.DomainState) (fl : Flows.FlowState) (now : WallMs)
    (uid freshHex : String) (req : Http.Request) :
    Domain.DomainState × Flows.FlowState × Http.Response :=
  match Json.parse req.body with
  | none => (dom, fl, errJson 400 "bad_json")
  | some j =>
      let code := (Json.getStr j "code").getD ""
      let wsId := (Json.getStr j "workspaceId").getD ""
      match Flows.approveEnroll dom fl now code uid wsId ("dev-" ++ freshHex) with
      | .error e => (dom, fl, errJson 400 e)
      | .ok (d', fl', dev) =>
          (d', fl', Http.jsonResponse 200 (Json.stringify (.obj [("deviceId", .str dev.id), ("name", .str dev.name)])))

def handleEnrollPoll (fl : Flows.FlowState) (now : WallMs) (req : Http.Request) : Http.Response :=
  let code := (Http.queryParam req "code").getD ""
  match fl.enrollTickets.find? fun t => decide (t.code = code) with
  | none => Http.jsonResponse 200 "{\"status\":\"expired\"}"
  | some tk =>
      if tk.expiresAt.ms ≤ now.ms then Http.jsonResponse 200 "{\"status\":\"expired\"}"
      else match tk.status with
      | .pending => Http.jsonResponse 200 (Json.stringify (.obj [("status", .str "pending"), ("name", .str tk.name), ("platform", .str tk.platform)]))
      | .approved devId wsId =>
          Http.jsonResponse 200 (Json.stringify (.obj [("status", .str "approved"), ("deviceId", .str devId), ("workspaceId", .str wsId)]))

def renderHtmlPage (authPol : Auth.AuthPolicy) (auth : Auth.AuthState) (dom : Domain.DomainState)
    (userOpt : Option String) (route : Http.Route) (origin : String) (onlineIds : List String) : Http.Response :=
  let presenceOf (id : String) : TerminalGate.DevicePresence :=
    if onlineIds.contains id then .online 0 else .offline
  let ps : WebPages.PageState :=
    if auth.users.isEmpty then .setup authPol.setupToken.isSome
    else match route with
    | .pageSignup => if authPol.publicSignup then .signup else .login false
    | _ => match userOpt.bind fun uid => auth.users.find? fun u => decide (u.id = uid) with
      | none => .login authPol.publicSignup
      | some u =>
          let ws := dom.workspaces.filter fun w => (Domain.roleIn w u.id).isSome
          let ds := (Domain.devicesForUser dom u.id).map fun d => (d, presenceOf d.id)
          match route with
          | .pageDevice devId =>
              match ds.find? fun p => decide (p.1.id = devId) with
              | some (d, pr) => .device u ws ds d pr origin
              | none => .devices u ws ds
          | .pageAccess wsId =>
              match ws.find? fun w => decide (w.id = wsId) with
              | some w =>
                  let ms := w.members.map fun m =>
                    let dn := (auth.users.find? fun x => decide (x.id = m.1)).map (·.displayName) |>.getD m.1
                    (m.1, dn, roleName m.2)
                  .access u ws ds w ms
              | none => .devices u ws ds
          | .pageApi =>
              let ks := auth.apiKeys.filter fun k => decide (k.userId = u.id ∧ !k.revoked)
              .api u ws ds ks
          | .pageMcp => .mcp u ws ds origin
          | .pageAccount => .account u ws ds
          | _ => .devices u ws ds
  Http.mkResponse 200 [("Content-Type", "text/html; charset=utf-8")] (WebPages.renderDocument ps origin)

end Rc.ServerFlows
