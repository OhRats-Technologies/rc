import Rc.Core
import Rc.Http
import Rc.Json
import Rc.ServerTypes
import Rc.OAuthMcp
import Rc.McpRpc
import Rc.McpSchema
import Rc.GrantWire
import Rc.ServerControl
import Rc.LockChain
import Rc.Permit
import Rc.LiveBridge
import Rc.TerminalGate

/-!
# Rc.ServerMcp: Remote MCP (Streamable HTTP) over OAuth Bearer grants

- Strict JSON-RPC 2.0 envelopes (`Rc.McpRpc`): responses echo request `id`,
  notifications get 202, protocol versions are negotiated.
- Unauthenticated calls get 401 + `WWW-Authenticate` resource metadata (RFC 9728);
  insufficient scope gets 403 + `error="insufficient_scope"` so SDK clients upscope.
- Execution is REMOTE ONLY: frames carrying the owner-signed MCP grant are relayed
  to the enrolled Node, which independently verifies RC Lock + grant signature.
  There is no server-local execution branch (`deviceId = "local"` is rejected).
-/
namespace Rc.ServerMcp

def bearerToken (v : String) : Option String :=
  if v.startsWith "Bearer " then
    let tok := Http.trimWs (String.ofList (v.toList.drop 7))
    if tok.isEmpty then none else some tok
  else none

def wwwAuthValue (pol : OAuthMcp.OAuthPolicy) (scope : String) (insufficient : Bool) : String :=
  let base := "Bearer resource_metadata=\"" ++ pol.issuer ++ "/.well-known/oauth-protected-resource\""
  let withErr := if insufficient then
      "Bearer error=\"insufficient_scope\", resource_metadata=\"" ++ pol.issuer ++
        "/.well-known/oauth-protected-resource\""
    else base
  if scope.isEmpty then withErr else withErr ++ ", scope=\"" ++ scope ++ "\""

def unauthorized (pol : OAuthMcp.OAuthPolicy) : Http.Response :=
  Http.jsonResponse 401
    "{\"error\":\"invalid_token\",\"error_description\":\"authentication required\"}"
    [("WWW-Authenticate", wwwAuthValue pol (OAuthMcp.scopeObserve ++ " " ++ OAuthMcp.scopeTerminal) false)]

def insufficientScope (pol : OAuthMcp.OAuthPolicy) (scope : String) : Http.Response :=
  Http.jsonResponse 403
    "{\"error\":\"insufficient_scope\",\"error_description\":\"the MCP access token does not grant the required scope\"}"
    [("WWW-Authenticate", wwwAuthValue pol scope true)]

def toolResult (id : Json.Value) (result : Json.Value) : Http.Response :=
  McpRpc.jsonResponse 200 (McpRpc.rpcSuccessValue id result)

def toolErr (id : Json.Value) (msg : String) : Http.Response :=
  toolResult id (McpRpc.callToolErr msg)

def rpcErr (status : Nat) (id : Json.Value) (code : Int) (msg : String) : Http.Response :=
  McpRpc.jsonResponse status (McpRpc.rpcErrorValue id code msg)

def findGrant (st : ServerTypes.FullState) (grantId : String) : Option OAuthMcp.McpGrantRecord :=
  st.oauth.grants.find? fun r => decide (r.grant.id = grantId)

def headSnapshot (st : ServerTypes.FullState) (wsId : String) : Option Lock.Snapshot :=
  match ServerTypes.findChain st wsId with
  | none => none
  | some c =>
      match LockChain.chainHead c with
      | .locked vs _ _ _ => some vs.val
      | _ => none

/-- Server-side grant re-verification against the current chain head (Node re-verifies). -/
def grantVerified (st : ServerTypes.FullState) (clk : Permit.ClockPolicy) (now : WallMs)
    (rec : OAuthMcp.McpGrantRecord) (wsId deviceId : String) (reqCap : Cap) : Bool :=
  match headSnapshot st wsId with
  | none => false
  | some snap => Permit.verifyMcp clk now snap rec.controlKey rec.grant rec.sig deviceId reqCap

def grantFrameFields (fam : OAuthMcp.TokenFamily) (rec : OAuthMcp.McpGrantRecord)
    (reqId nonce deviceId : String) : List (String × Json.Value) :=
  [ ("ownerUser", .str fam.userId)
  , ("clientId", .str fam.clientId)
  , ("grantId", .str fam.grantId)
  , ("deviceId", .str deviceId)
  , ("grant", GrantWire.encMcpGrant rec.grant)
  , ("controlKey", .str (hexEncode rec.controlKey))
  , ("sig", .str (hexEncode rec.sig))
  , ("nonce", .str nonce)
  , ("reqId", .str reqId) ]

def clampWaitSeconds (args : Json.Value) : Nat :=
  min ((Json.getNat args "waitSeconds").getD 0) 60

def nonEmptyStr (v : Json.Value) (k : String) : Option String :=
  (Json.getStr v k).bind fun s => if s.isEmpty then none else some s

/-- Relay a grant frame to the Node and wrap its structured result (shared by tools). -/
def relayToNode (hub : LiveBridge.Hub) (node : TerminalGate.ConnectedNode)
    (id : Json.Value) (frame : Json.Value) (timeoutMs : Nat) : IO Http.Response := do
  let reqId := (Json.getStr frame "reqId").getD ""
  match ← LiveBridge.callNodeRequest hub node reqId (Json.stringify frame) timeoutMs with
  | none => pure (toolErr id "node_timeout")
  | some raw =>
      pure <| match Json.parse raw with
      | none => toolErr id "invalid_node_response"
      | some j =>
          match Json.getStr j "error" with
          | some e => toolErr id e
          | none =>
              match Json.lookup j "result" with
              | some r@(.obj _) =>
                  let blocks := match Json.lookup j "content" with
                    | some (.arr bs) => bs
                    | _ => [McpRpc.textBlock (Json.stringify r)]
                  toolResult id (McpRpc.callToolOk blocks r)
              | _ => toolErr id "invalid_node_response"

def deviceToolInner (st : ServerTypes.FullState) (hub : LiveBridge.Hub) (now : WallMs)
    (pool : List String) (clk : Permit.ClockPolicy) (identSeed : ByteArray) (fam : OAuthMcp.TokenFamily)
    (id : Json.Value) (tool : String) (args : Json.Value)
    (devId : String) (dev : Domain.Device) (reqCap : Cap) : IO Http.Response := do
  let _ := dev
  match findGrant st fam.grantId with
  | none => pure (toolErr id "grant_not_found")
  | some rec =>
      if rec.status ≠ .active then pure (toolErr id "grant_revoked")
      else if !grantVerified st clk now rec dev.workspaceId devId reqCap then
        pure (toolErr id "grant_not_recognized")
      else
        match TerminalGate.openGate devId (← LiveBridge.presenceOf hub devId) with
        | .rejectedOffline => pure (toolErr id "device_offline")
        | .attached node =>
            let (reqId, pool1) := ServerTypes.drawFresh pool
            let (nonce, _) := ServerTypes.drawFresh pool1
            let base := grantFrameFields fam rec reqId nonce devId
            let (frameType, extra, timeoutMs) : String × List (String × Json.Value) × Nat :=
              if tool == "process_run" then
                ("exec.run",
                 [ ("argv", .arr ((Json.getStrs args "argv").map Json.Value.str))
                 , ("cwd", .str ((Json.getStr args "cwd").getD ""))
                 , ("waitSeconds", .num (clampWaitSeconds args : Int))
                 , ("idempotency_key", .str ((Json.getStr args "idempotency_key").getD "")) ],
                 (clampWaitSeconds args + 15) * 1000)
              else if tool == "process_status" then
                ("process.status",
                 [ ("processId", .str ((Json.getStr args "processId").getD ""))
                 , ("cursor", .num ((Json.getNat args "cursor").getD 0 : Int))
                 , ("maxBytes", .num ((Json.getNat args "maxBytes").getD 65536 : Int))
                 , ("waitSeconds", .num (clampWaitSeconds args : Int)) ],
                 (clampWaitSeconds args + 15) * 1000)
              else if tool == "process_input" then
                ("process_input",
                 [ ("processId", .str ((Json.getStr args "processId").getD ""))
                 , ("data", .str ((Json.getStr args "data").getD ""))
                 , ("encoding", .str ((Json.getStr args "encoding").getD "text"))
                 , ("eof", .bool ((Json.getBool args "eof").getD false)) ],
                 15000)
              else if tool == "process_cancel" then
                ("process_cancel",
                 [ ("processId", .str ((Json.getStr args "processId").getD ""))
                 , ("signal", .str ((Json.getStr args "signal").getD "TERM")) ],
                 15000)
              else
                ("image.view",
                 [ ("path", .str ((Json.getStr args "path").getD "")) ],
                 15000)
            if tool == "process_run" && (Json.getStrs args "argv").isEmpty then
              pure (toolErr id "argv is required")
            else if (tool == "process_status" || tool == "process_input" || tool == "process_cancel") &&
                (nonEmptyStr args "processId").isNone then
              pure (toolErr id "processId is required")
            else if tool == "image_view" && (nonEmptyStr args "path").isNone then
              pure (toolErr id "path is required")
            else
              match ServerControl.lockSyncFrame st identSeed dev.workspaceId with
              | some syncText => let _ ← LiveBridge.sendNodeText hub node.nodeFd syncText; pure ()
              | none => pure ()
              let frame := Json.Value.obj (("type", .str frameType) :: extra ++ base)
              relayToNode hub node id frame timeoutMs

def handleDeviceTool (st : ServerTypes.FullState) (hub : LiveBridge.Hub) (now : WallMs)
    (pool : List String) (clk : Permit.ClockPolicy) (identSeed : ByteArray) (fam : OAuthMcp.TokenFamily)
    (id : Json.Value) (tool : String) (args : Json.Value) : IO Http.Response := do
  match nonEmptyStr args "deviceId" with
  | none => pure (toolErr id "deviceId is required")
  | some devId =>
      if devId == "local" then
        pure (toolErr id "deviceId must be an enrolled device")
      else
        match Domain.findDevice st.domain devId with
        | none => pure (toolErr id "unknown_device")
        | some dev =>
            let reqCap := if tool == "process_status" then Cap.mcpObserve else Cap.mcpTerminal
            if tool == "machines_list" || tool == "process_status" then
              if !Domain.hasDeviceCap st.domain fam.userId devId Cap.mcpObserve then
                pure (toolErr id "forbidden_device")
              else deviceToolInner st hub now pool clk identSeed fam id tool args devId dev reqCap
            else if !Domain.isOwnerOfDevice st.domain fam.userId devId then
              pure (toolErr id "forbidden_device")
            else deviceToolInner st hub now pool clk identSeed fam id tool args devId dev reqCap

def handleToolCall (st : ServerTypes.FullState) (hub : LiveBridge.Hub)
    (oauthPol : OAuthMcp.OAuthPolicy) (now : WallMs) (pool : List String)
    (clk : Permit.ClockPolicy) (identSeed : ByteArray) (fam : OAuthMcp.TokenFamily)
    (id : Json.Value) (params : Json.Value) : IO Http.Response := do
  let _ := oauthPol
  match nonEmptyStr params "name" with
  | none => pure (rpcErr 200 id (-32602) "Invalid params: missing tool name")
  | some tool =>
      match McpSchema.toolRequiresTerminal tool with
      | none => pure (rpcErr 200 id (-32602) ("Tool is not available: " ++ tool))
      | some needsTerminal =>
          if !OAuthMcp.mcpToolAllowed fam.cap tool then
            pure (insufficientScope oauthPol
              (if needsTerminal then OAuthMcp.scopeTerminal else OAuthMcp.scopeObserve))
          else
            let args := (Json.lookup params "arguments").getD (.obj [])
            match tool with
            | "machines_list" =>
                let onIds ← LiveBridge.onlineIds hub
                let items := (Domain.devicesForUser st.domain fam.userId).map fun d =>
                  Json.Value.obj [("id", .str d.id), ("name", .str d.name),
                    ("workspaceId", .str d.workspaceId), ("platform", .str d.platform),
                    ("online", .bool (onIds.contains d.id))]
                let structured := Json.Value.obj [("machines", .arr items)]
                pure (toolResult id (McpRpc.callToolTextOk (Json.stringify structured) structured))
            | "process_run" | "process_status" | "process_input" | "process_cancel" | "image_view" =>
                handleDeviceTool st hub now pool clk identSeed fam id tool args
            | _ => pure (rpcErr 200 id (-32602) ("Tool is not available: " ++ tool))

def handleLiveMcp (st : ServerTypes.FullState) (hub : LiveBridge.Hub)
    (oauthPol : OAuthMcp.OAuthPolicy) (now : WallMs) (poolIn : List String)
    (clockSkewMs : Nat) (identSeed : ByteArray) (req : Http.Request) : IO Http.Response := do
    let pool := ServerTypes.dedupStrings poolIn
    let resource := OAuthMcp.mcpResource oauthPol
    let authTok : Option String :=
      (Http.getHeader req "authorization").bind bearerToken
    match authTok.bind (OAuthMcp.verifyAccess st.oauth now resource) with
    | none => pure (unauthorized oauthPol)
    | some fam =>
        if req.method ≠ .POST then pure McpRpc.methodNotAllowed
        else
        let clk : Permit.ClockPolicy := ⟨⟨clockSkewMs⟩⟩
        match McpRpc.parseEnvelope req.body with
        | .error "parse_error" => pure (rpcErr 400 .null (-32700) "Parse error")
        | .error _ => pure (rpcErr 400 .null (-32600) "Invalid Request")
        | .ok (.notification _ _) => pure McpRpc.notificationAccepted
        | .ok (.request id meth params) =>
            if meth ≠ "initialize" &&
               !McpRpc.validateProtocolHeader (Http.getHeader req "mcp-protocol-version") false then
              pure (rpcErr 400 id (-32022) "Unsupported protocol version")
            else if meth = "initialize" then
              let clientV := (Json.getStr params "protocolVersion").getD ""
              pure (toolResult id (McpRpc.initializeResult (McpRpc.negotiateVersion clientV)))
            else if meth = "ping" then
              pure (toolResult id McpRpc.pingResult)
            else if meth = "server/discover" then
              pure (toolResult id (McpRpc.discoverResult McpRpc.supportedVersions))
            else if meth = "tools/list" then
              pure (toolResult id (McpSchema.toolsListValue (fam.cap.terminal)))
            else if meth = "tools/call" then
              handleToolCall st hub oauthPol now pool clk identSeed fam id params
            else
              pure (rpcErr 200 id (-32601) "Method not found")


/-! ### Theorems -/

theorem unauthorized_status (pol : OAuthMcp.OAuthPolicy) : (unauthorized pol).status = 401 := rfl

theorem unauthorized_header (pol : OAuthMcp.OAuthPolicy) :
    ("WWW-Authenticate", wwwAuthValue pol (OAuthMcp.scopeObserve ++ " " ++ OAuthMcp.scopeTerminal) false) ∈
      (unauthorized pol).headers := by
  simp [unauthorized, Http.jsonResponse, Http.mkResponse]

theorem insufficientScope_status (pol : OAuthMcp.OAuthPolicy) (s : String) :
    (insufficientScope pol s).status = 403 := rfl

theorem wwwAuthValue_shape (pol : OAuthMcp.OAuthPolicy) :
    wwwAuthValue pol OAuthMcp.scopeObserve false =
      "Bearer resource_metadata=\"" ++ pol.issuer ++
        "/.well-known/oauth-protected-resource\", scope=\"mcp:observe\"" := by
  simp [wwwAuthValue, OAuthMcp.scopeObserve, String.append_assoc]

#guard (bearerToken "Bearer abc123") == some "abc123"
#guard (bearerToken "bearer abc123") == none
#guard (bearerToken "Bearer ") == none
#guard (bearerToken "Basic abc") == none

end Rc.ServerMcp
