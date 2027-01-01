import Rc.Core
import Rc.Http
import Rc.Json
import Rc.Auth
import Rc.AuthControl
import Rc.Domain
import Rc.Flows
import Rc.TerminalGate
import Rc.ServerWeb
import Rc.WebPages
import Rc.ServerTypes
import Rc.OAuthMcp

/-!
# Rc.ServerFlows: Route handlers for Workspace/Device/Account lifecycle, QR/CLI login,
real Node enrollment, and Public Signup.

QR login: initiator receives an independent `pollSecret` (only its SHA-256 hash is
stored); approving requires a proof-carrying `AuthControl.StepUpSession`. The polled
session token is single-use and only released to the secret holder.
-/
namespace Rc.ServerFlows

def errJson := ServerWeb.errJson

/-- QR login code lifetime (deployment-edge bound, milliseconds). -/
def qrLoginTtlMs : Nat := 300000

/-- Enrollment ticket lifetime (deployment-edge bound, milliseconds). -/
def enrollTtlMs : Nat := 600000
def maxPendingFlows : Nat := 256

def requestBaseUrl (req : Http.Request) (fallback : String) : String :=
  Flows.resolveConfiguredOrigin fallback (Http.getHeader req "host") (Http.getHeader req "x-forwarded-proto")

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

def handleQrStart (fl : Flows.FlowState) (now : WallMs) (poolIn : List String)
    (baseUrl : String) (req : Http.Request) : Flows.FlowState × Http.Response :=
  let pool := ServerTypes.dedupStrings poolIn
  let (code, pool1) := ServerTypes.drawFresh pool
  let (pollSecret, _) := ServerTypes.drawFresh pool1
  let j := (Json.parse req.body).getD (.obj [])
  let label := (Json.getStr j "label").getD "CLI sign-in"
  let controlKeyId := (Json.getStr j "controlClientId").getD ""
  let controlPubkey := ((Json.getStr j "controlPubkey").bind ServerWeb.hexDecode).getD ByteArray.empty
  let fl' := Flows.startLoginCode fl now ⟨qrLoginTtlMs⟩ maxPendingFlows code (Auth.hashToken pollSecret)
    label controlKeyId controlPubkey
  let url := baseUrl ++ "/#approve=" ++ code
  let svg := Flows.renderQrSvg url
  let body := Json.stringify (.obj [("code", .str code), ("url", .str url), ("svg", .str svg),
    ("pollSecret", .str pollSecret), ("label", .str label)])
  (fl', Http.jsonResponse 200 body)

def handleQrInfo (fl : Flows.FlowState) (now : WallMs) (req : Http.Request) : Http.Response :=
  let code := (Http.queryParam req "code").getD ""
  match fl.loginCodes.find? fun c => decide (c.code = code) with
  | none => Http.jsonResponse 200 "{\"status\":\"expired\"}"
  | some lc =>
      if lc.expiresAt.ms ≤ now.ms then Http.jsonResponse 200 "{\"status\":\"expired\"}"
      else
        let st := match lc.status with
          | .pending => "pending"
          | .approved .. => "approved"
          | .consumed => "expired"
        Http.jsonResponse 200 (Json.stringify (.obj [("status", .str st), ("label", .str lc.label)]))

def handleQrApprove (pol : Auth.AuthPolicy) (auth : Auth.AuthState) (fl : Flows.FlowState)
    (now : WallMs) (pool : List String) (req : Http.Request) (tok : String)
    (ev : AuthControl.StepUpSession auth now tok) :
    Auth.AuthState × Flows.FlowState × Http.Response :=
  let code := (Json.parse req.body >>= fun j => Json.getStr j "code").getD ""
  let (sessionTok, _) := ServerTypes.drawFresh (ServerTypes.dedupStrings pool)
  match Flows.approveLoginCode pol auth fl now code sessionTok tok ev with
  | .error e => (auth, fl, errJson 400 e)
  | .ok (a', fl') =>
      (a', fl', Http.jsonResponse 200 (Json.stringify (.obj [
        ("approved", .bool true), ("userId", .str ev.toHuman.sess.userId)])))

def handleQrPoll (fl : Flows.FlowState) (now : WallMs) (req : Http.Request)
    (cookieSecure : Bool) : Flows.FlowState × Http.Response :=
  let code := (Http.queryParam req "code").getD ""
  let secret := (Http.getHeader req "x-rc-poll-secret").getD ""
  match Flows.pollLoginCode fl now code secret with
  | (fl', .pending) => (fl', Http.jsonResponse 200 "{\"status\":\"pending\"}")
  | (fl', .expired) => (fl', Http.jsonResponse 200 "{\"status\":\"expired\"}")
  | (fl', .denied) => (fl', Http.jsonResponse 401 "{\"status\":\"denied\"}")
  | (fl', .approved uid tok) =>
      let cookie := "rc_session=" ++ tok ++ "; HttpOnly; SameSite=Lax; Path=/" ++
        (if cookieSecure then "; Secure" else "")
      let body := Json.stringify (.obj [("status", .str "approved"), ("userId", .str uid), ("token", .str tok)])
      (fl', Http.jsonResponse 200 body [("Set-Cookie", cookie)])

def handleEnrollStart (fl : Flows.FlowState) (now : WallMs) (poolIn : List String)
    (baseUrl : String) (req : Http.Request) : Flows.FlowState × Http.Response :=
  match Json.parse req.body with
  | none => (fl, errJson 400 "bad_json")
  | some j =>
      let name := (Json.getStr j "name").getD "node"
      let plat := (Json.getStr j "platform").getD "Linux / amd64"
      let pk := (Json.getStr j "pubkey" >>= ServerWeb.hexDecode).getD ByteArray.empty
      let (code, _) := ServerTypes.drawFresh (ServerTypes.dedupStrings poolIn)
      match Flows.startEnroll fl now ⟨enrollTtlMs⟩ maxPendingFlows code name plat pk with
      | .error e => (fl, errJson 400 e)
      | .ok fl' =>
          let url := baseUrl ++ "/#enroll=" ++ code
          let body := Json.stringify (.obj [("code", .str code), ("url", .str url)])
          (fl', Http.jsonResponse 200 body)

def handleEnrollApprove {auth : Auth.AuthState} (dom : Domain.DomainState) (fl : Flows.FlowState) (now : WallMs)
    (pool : List String) (tok : String) (ev : AuthControl.StepUpSession auth now tok) (req : Http.Request) :
    Domain.DomainState × Flows.FlowState × Http.Response :=
  match Json.parse req.body with
  | none => (dom, fl, errJson 400 "bad_json")
  | some j =>
      let code := (Json.getStr j "code").getD ""
      let wsId := (Json.getStr j "workspaceId").getD ""
      let (freshHex, _) := ServerTypes.drawFresh (ServerTypes.dedupStrings pool)
      match Flows.approveEnroll dom fl now code tok wsId ("dev-" ++ freshHex) ev with
      | .error e => (dom, fl, errJson 400 e)
      | .ok (d', fl', dev) =>
          (d', fl', Http.jsonResponse 200 (Json.stringify (.obj [("deviceId", .str dev.id), ("name", .str dev.name)])))

def handleEnrollPoll (fl : Flows.FlowState) (now : WallMs) (req : Http.Request)
    (serverPubkeyHex : String := "") : Http.Response :=
  let code := (Http.queryParam req "code").getD ""
  match fl.enrollTickets.find? fun t => decide (t.code = code) with
  | none => Http.jsonResponse 200 "{\"status\":\"expired\"}"
  | some tk =>
      if tk.expiresAt.ms ≤ now.ms then Http.jsonResponse 200 "{\"status\":\"expired\"}"
      else match tk.status with
      | .pending => Http.jsonResponse 200 (Json.stringify (.obj [("status", .str "pending"), ("name", .str tk.name), ("platform", .str tk.platform)]))
      | .approved devId wsId =>
          let base : List (String × Json.Value) := [("status", .str "approved"), ("deviceId", .str devId), ("workspaceId", .str wsId)]
          let fields := if serverPubkeyHex.isEmpty then base else base ++ [("serverPubkey", .str serverPubkeyHex)]
          Http.jsonResponse 200 (Json.stringify (.obj fields))

def renderHtmlPage (authPol : Auth.AuthPolicy) (auth : Auth.AuthState) (dom : Domain.DomainState)
    (userOpt : Option String) (route : Http.Route) (origin : String) (onlineIds : List String)
    (next : String := "") : Http.Response :=
  let presenceOf (id : String) : TerminalGate.DevicePresence :=
    if onlineIds.contains id then .online 0 else .offline
  let ps : WebPages.PageState :=
    if auth.users.isEmpty then .setup authPol.setupToken.isSome
    else match route with
    | .pageSignup => if authPol.publicSignup then .signup (authPol.turnstileSiteKey.getD "") else .loginNext authPol.publicSignup next
    | .pageLogin => .loginNext authPol.publicSignup next
    | _ => match userOpt.bind fun uid => auth.users.find? fun u => decide (u.id = uid) with
      | none => .loginNext authPol.publicSignup next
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

def handleApiMe (st : ServerTypes.FullState) (pr : ServerTypes.Principal) (req : Http.Request) :
    ServerTypes.FullState × Http.Response :=
  let uid := pr.userId
  if req.method = .DELETE then
    if !pr.isHumanSession then (st, errJson 403 "human_session_required")
    else
      let a' := { st.auth with
        users := st.auth.users.filter fun u => decide (u.id ≠ uid)
        creds := st.auth.creds.filter fun c => decide (c.userId ≠ uid)
        apiKeys := st.auth.apiKeys.filter fun k => decide (k.userId ≠ uid)
        sessions := st.auth.sessions.filter fun s => decide (s.userId ≠ uid)
        controlKeys := st.auth.controlKeys.filter fun c => decide (c.userId ≠ uid)
        controlAuths := st.auth.controlAuths.filter fun c => decide (c.userId ≠ uid) }
      let d' := Domain.deleteAccount st.domain uid
      let o' := OAuthMcp.revokeUser st.oauth uid
      ({ st with auth := a', domain := d', oauth := o' }, Http.jsonResponse 200 "{\"deleted\":true}")
  else if req.method = .PATCH then
    let name := (Json.parse req.body >>= fun j => Json.getStr j "displayName").getD ""
    if name.isEmpty then (st, errJson 400 "invalid_name")
    else
      let a' := { st.auth with users := st.auth.users.map fun u => if u.id = uid then { u with displayName := name } else u }
      ({ st with auth := a' }, Http.jsonResponse 200 (Json.stringify (.obj [("userId", .str uid), ("displayName", .str name)])))
  else
    let dn := (st.auth.users.find? fun u => decide (u.id = uid)).map (·.displayName) |>.getD uid
    (st, Http.jsonResponse 200 (Json.stringify (.obj [("userId", .str uid), ("displayName", .str dn)])))

def handleApiWorkspaces (st : ServerTypes.FullState) (pr : ServerTypes.Principal)
    (pool : List String) (req : Http.Request) : ServerTypes.FullState × Http.Response :=
  if req.method = .POST then
    let name := (Json.parse req.body >>= fun j => Json.getStr j "name").getD ""
    let (wsHex, _) := ServerTypes.drawFresh (ServerTypes.dedupStrings pool)
    match Domain.createWorkspace st.domain ("ws-" ++ wsHex) name pr.userId false with
    | .error e => (st, errJson 400 e)
    | .ok d' => ({ st with domain := d' }, Http.jsonResponse 201 (Json.stringify (.obj [("id", .str ("ws-" ++ wsHex))])))
  else
    let mine := st.domain.workspaces.filter fun w => (Domain.roleIn w pr.userId).isSome
    let arr := mine.map fun w => Json.Value.obj [("id", .str w.id), ("name", .str w.name)]
    (st, Http.jsonResponse 200 (Json.stringify (.obj [("workspaces", .arr arr)])))

def handleApiDevices (st : ServerTypes.FullState) (pr : ServerTypes.Principal)
    (pool : List String) (onlineIds : List String) (req : Http.Request) :
    ServerTypes.FullState × Http.Response :=
  if req.method = .POST then
    match Json.parse req.body with
    | none => (st, errJson 400 "bad_json")
    | some j =>
        let wsId := (Json.getStr j "workspaceId").getD ""
        let name := (Json.getStr j "name").getD "node"
        let plat := (Json.getStr j "platform").getD "linux"
        let pk := (Json.getStr j "pubkey").bind ServerWeb.hexDecode |>.getD ByteArray.empty
        let (devHex, _) := ServerTypes.drawFresh (ServerTypes.dedupStrings pool)
        let dev : Domain.Device := ⟨"dev-" ++ devHex, wsId, name, plat, pk, 0, ""⟩
        match Domain.enrollDevice st.domain pr.userId dev with
        | .error e => (st, errJson 403 e)
        | .ok d' => ({ st with domain := d' }, Http.jsonResponse 201 (Json.stringify (.obj [("id", .str dev.id)])))
  else
    let ds := Domain.devicesForUser st.domain pr.userId
    let arr := ds.map fun d => Json.Value.obj [
      ("id", .str d.id), ("workspaceId", .str d.workspaceId),
      ("name", .str d.name), ("platform", .str d.platform), ("version", .str d.version),
      ("online", .bool (onlineIds.contains d.id))]
    (st, Http.jsonResponse 200 (Json.stringify (.obj [("devices", .arr arr)])))

def handleApiDevice (st : ServerTypes.FullState) (pr : ServerTypes.Principal)
    (devId : String) (req : Http.Request) : ServerTypes.FullState × Http.Response :=
  if req.method = .PATCH then
    let name := (Json.parse req.body >>= fun j => Json.getStr j "name").getD ""
    match Domain.renameDevice st.domain pr.userId devId name with
    | .error e => (st, errJson 403 e)
    | .ok d' => ({ st with domain := d' }, Http.jsonResponse 200 (Json.stringify (.obj [("id", .str devId), ("name", .str name)])))
  else if req.method = .DELETE then
    match Domain.deleteDevice st.domain pr.userId devId with
    | .error e => (st, errJson 403 e)
    | .ok d' => ({ st with domain := d' }, Http.jsonResponse 200 "{\"deleted\":true}")
  else (st, errJson 405 "method_not_allowed")

end Rc.ServerFlows
