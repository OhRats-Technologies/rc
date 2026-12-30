import Rc.FFI
import Rc.Core
import Rc.Http
import Rc.Json
import Rc.ServerRoutes
import Rc.LiveMcp
import Rc.LiveBridge
import Rc.TerminalGate

/-!
# Rc.ServerMcp: Node Ed25519 PoP verifier & live MCP remote-device dispatcher
-/
namespace Rc.ServerMcp

def verifyNodePop (pk : ByteArray) (devId : String) (now : WallMs) (req : Http.Request) : Bool :=
  if pk.size != 32 then false
  else
    match Http.getHeader req "x-rc-timestamp", Http.getHeader req "x-rc-nonce",
          Http.getHeader req "x-rc-signature" with
    | some tsStr, some nonce, some sigHex =>
        if nonce.isEmpty then false
        else match ServerRoutes.parseNatSimple tsStr, ServerRoutes.hexDecode sigHex with
        | some ts, some sig =>
            let diff := if now.ms ≥ ts then now.ms - ts else ts - now.ms
            if diff > 60000 then false
            else
              let bodyHash := hexEncode (FFI.sha256 ByteArray.empty)
              let msg := s!"GET\n/api/v1/node/connect/{devId}\n{ts}\n{nonce}\n{bodyHash}".toUTF8
              FFI.ed25519Verify pk msg sig
        | _, _ => false
    | _, _, _ => false

def handleLiveMcp (st : ServerRoutes.FullState) (hub : LiveBridge.Hub) (procEnv : LiveMcp.ProcEnv)
    (onlineIds : List String) (now : WallMs) (freshHex : String) (req : Http.Request) : IO Http.Response := do
  if req.method ≠ .POST then pure (ServerRoutes.errJson 405 "method_not_allowed")
  else
    let (held, callerUid) : Cap × Option String :=
      match Http.getHeader req "authorization" with
      | some v =>
          if v.startsWith "Bearer " then
            let tok := Http.trimWs (String.ofList (v.toList.drop 7))
            match OAuthMcp.verifyAccess st.oauth now tok with
            | some f => (f.cap, some f.userId)
            | none => (Cap.bot, none)
          else if st.publicMode then (Cap.mcpObserve, none) else (Cap.bot, none)
      | none => if st.publicMode then (Cap.mcpObserve, none) else (Cap.bot, none)
    match Json.parse req.body with
    | none => pure (Http.jsonResponse 200 OAuthMcp.toolsListJson)
    | some j =>
        let meth := (Json.getStr j "method").getD "tools/list"
        if meth = "initialize" then
          pure (Http.jsonResponse 200 OAuthMcp.initResponseJson)
        else if meth = "tools/list" then
          pure (Http.jsonResponse 200 OAuthMcp.toolsListJson)
        else if meth = "tools/call" then
          let params := (Json.lookup j "params").getD (.obj [])
          let tool := (Json.getStr params "name").getD ""
          let args := (Json.lookup params "arguments").getD (.obj [])
          if !OAuthMcp.mcpToolAllowed held tool then
            pure (ServerRoutes.errJson 403 "insufficient_scope")
          else if tool = "machines_list" then
            let visible := match callerUid with
              | some uid => Domain.devicesForUser st.domain uid
              | none => st.domain.devices
            pure (Http.jsonResponse 200 (OAuthMcp.devicesJson visible onlineIds))
          else if tool = "process_run" then
            let dev := (Json.getStr args "deviceId").getD "local"
            let argv := Json.getStrs args "argv"
            let cwd := (Json.getStr args "cwd").getD ""
            let idem := Json.getStr args "idempotency_key"
            let waitMs := (Json.getNat args "wait_ms").getD 0
            if dev != "local" then
              let allowed := match callerUid, Domain.findDevice st.domain dev with
                | some uid, some d => (Domain.devicesForUser st.domain uid).any fun x => decide (x.id = d.id)
                | _, _ => false
              if !allowed then pure (ServerRoutes.errJson 403 "forbidden")
              else match TerminalGate.openGate dev (← LiveBridge.presenceOf hub dev) with
              | .rejectedOffline => pure (ServerRoutes.errJson 409 "device_offline")
              | .attached node =>
                  match ← LiveBridge.callNodeExec hub node freshHex argv cwd (max 10000 waitMs) with
                  | none => pure (ServerRoutes.errJson 504 "node_exec_timeout")
                  | some raw =>
                      let rj := (Json.parse raw).getD (.obj [])
                      let code := (Json.getInt rj "exitCode").getD (-1)
                      let stdout := (Json.getStr rj "stdout").getD ""
                      let body := Json.stringify (.obj [
                        ("jsonrpc", .str "2.0"),
                        ("result", .obj [("id", .str freshHex), ("deviceId", .str dev), ("state", .str "exited"),
                          ("exitCode", .num code), ("stdout", .str stdout)])])
                      pure (Http.jsonResponse 200 body)
            else match ← LiveMcp.runProcess procEnv dev argv cwd idem with
            | .error e => pure (ServerRoutes.errJson 400 e)
            | .ok lp =>
                if waitMs > 0 then
                  LiveMcp.waitForProc procEnv lp.id waitMs
                  match ← LiveMcp.readStatusJson procEnv lp.id 0 65536 with
                  | some body => pure (Http.jsonResponse 200 body)
                  | none => pure (ServerRoutes.errJson 500 "process_vanished")
                else
                  let body := Json.stringify (.obj [
                    ("jsonrpc", .str "2.0"),
                    ("result", .obj [("id", .str lp.id), ("pid", .num lp.handle.pid.toNat), ("state", .str "running")])])
                  pure (Http.jsonResponse 200 body)
          else if tool = "process_status" then
            let id := (Json.getStr args "id").getD ""
            let cur := (Json.getNat args "cursor").getD 0
            let maxB := (Json.getNat args "maxBytes").getD 65536
            match ← LiveMcp.readStatusJson procEnv id cur maxB with
            | none => pure (ServerRoutes.errJson 404 "unknown_process")
            | some body => pure (Http.jsonResponse 200 body)
          else if tool = "process_input" then
            let id := (Json.getStr args "id").getD ""
            let data := (Json.getStr args "data").getD ""
            let eof := (Json.getBool args "eof").getD false
            match ← LiveMcp.writeInput procEnv id data eof with
            | .error e => pure (ServerRoutes.errJson 400 e)
            | .ok _ => pure (Http.jsonResponse 200 "{\"jsonrpc\":\"2.0\",\"result\":{\"ok\":true}}")
          else if tool = "process_cancel" then
            let id := (Json.getStr args "id").getD ""
            let sig := (Json.getStr args "signal").getD "TERM"
            match ← LiveMcp.cancelProc procEnv id sig with
            | .error e => pure (ServerRoutes.errJson 400 e)
            | .ok _ => pure (Http.jsonResponse 200 "{\"jsonrpc\":\"2.0\",\"result\":{\"ok\":true}}")
          else if tool = "image_view" then
            let path := (Json.getStr args "path").getD ""
            match ← LiveMcp.viewImage procEnv path with
            | .error e => pure (ServerRoutes.errJson 404 e)
            | .ok body => pure (Http.jsonResponse 200 body)
          else pure (ServerRoutes.errJson 400 "unknown_tool")
        else pure (ServerRoutes.errJson 400 "unknown_mcp_method")

end Rc.ServerMcp
