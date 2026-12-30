import Rc.FFI
import Rc.RealFFI
import Rc.Core
import Rc.Http
import Rc.Json
import Rc.ServerRoutes
import Rc.ServerStore
import Rc.LiveMcp
import Rc.WsRelay
import Rc.LiveBridge
import Rc.ServerMcp

/-!
# Rc.Server: Durable IO server with live MCP execution & RFC 6455 WebSocket relay
-/
namespace Rc.Server

def parseContentLength (headersPart : String) : Nat :=
  (headersPart.splitOn "\r\n").foldl (fun acc line =>
    let low := String.ofList (line.toList.map Char.toLower)
    if low.startsWith "content-length:" then
      let v := Http.trimWs (String.ofList (line.toList.drop 15))
      (ServerRoutes.parseNatSimple v).getD acc
    else acc) 0

def readFullRequest (fd : UInt32) (maxReqBytes : Nat) : IO (Option ByteArray) := do
  let rec loop (buf : ByteArray) (fuel : Nat) : IO (Option ByteArray) := do
    if buf.size ≥ maxReqBytes then return some buf
    match fuel with
    | 0 => return if buf.isEmpty then none else some buf
    | f + 1 =>
        let s := (String.fromUTF8? buf).getD ""
        let parts := s.splitOn "\r\n\r\n"
        if parts.length ≥ 2 then
          let hdr := parts.head!
          let need := parseContentLength hdr
          let bodyBytes := buf.size - min buf.size (hdr.toUTF8.size + 4)
          if bodyBytes ≥ need then return some buf
        match ← RealFFI.pollFd fd 1000 with
        | some true =>
            match ← RealFFI.socketRead fd (maxReqBytes - buf.size).toUInt32 with
            | some chunk =>
                if chunk.size == 0 then return if buf.isEmpty then none else some buf
                else loop (buf ++ chunk) f
            | none => return if buf.isEmpty then none else some buf
        | _ => return if buf.isEmpty then none else some buf
  loop ByteArray.empty 64

def handleConn (dataDir : String) (ref : IO.Ref ServerRoutes.FullState)
    (hub : LiveBridge.Hub) (procEnv : LiveMcp.ProcEnv) (authPol : Auth.AuthPolicy)
    (oauthPol : OAuthMcp.OAuthPolicy) (maxReqBytes cols rows : Nat) (fd : UInt32) : IO Unit := do
  match ← readFullRequest fd maxReqBytes with
  | none => let _ ← RealFFI.fdClose fd; pure ()
  | some bs =>
      let st ← ref.get
      let now : WallMs := ⟨← FFI.nowMs⟩
      let chal ← FFI.freshBytes 32
      let freshHex := hexEncode (← FFI.freshBytes 16)
      match String.fromUTF8? bs >>= Http.parseRequest with
      | none =>
          let _ ← RealFFI.socketWrite fd (Http.serialize (ServerRoutes.errJson 400 "bad_request"))
          let _ ← RealFFI.fdClose fd
      | some req =>
          match Http.route req with
          | .apiEvents =>
              match ServerRoutes.resolveUser authPol st now req with
              | none =>
                  let _ ← RealFFI.socketWrite fd (Http.serialize (ServerRoutes.errJson 401 "unauthorized"))
                  let _ ← RealFFI.fdClose fd
              | some _ =>
                  LiveBridge.serveSse hub fd
                  let _ ← RealFFI.fdClose fd
          | .apiTerminal devId =>
              match ServerRoutes.resolveUser authPol st now req with
              | none =>
                  let _ ← RealFFI.socketWrite fd (Http.serialize (ServerRoutes.errJson 401 "unauthorized"))
                  let _ ← RealFFI.fdClose fd
              | some (uid, _) =>
                  let allowed := match Domain.findDevice st.domain devId with
                    | some d => (Domain.devicesForUser st.domain uid).any fun x => decide (x.id = d.id)
                    | none => false
                  if !allowed then
                    let _ ← RealFFI.socketWrite fd (Http.serialize (ServerRoutes.errJson 403 "forbidden"))
                    let _ ← RealFFI.fdClose fd
                  else match TerminalGate.openGate devId (← LiveBridge.presenceOf hub devId) with
                  | .rejectedOffline =>
                      let _ ← RealFFI.socketWrite fd (Http.serialize (ServerRoutes.errJson 409 "device_offline"))
                      let _ ← RealFFI.fdClose fd
                  | .attached node =>
                      match WsRelay.upgradeResponse req with
                      | some upg =>
                          if ← RealFFI.socketWrite fd upg then LiveBridge.handleTerminalWs hub node fd
                          let _ ← RealFFI.fdClose fd
                      | none =>
                          let _ ← RealFFI.socketWrite fd (Http.serialize (ServerRoutes.errJson 400 "websocket_upgrade_required"))
                          let _ ← RealFFI.fdClose fd
          | .nodeConnect devId =>
              match Domain.checkHeartbeat st.domain devId with
              | .revoked410 t =>
                  if !ServerMcp.verifyNodePop t.pubkeyEd25519 devId now req then
                    let _ ← RealFFI.socketWrite fd (Http.serialize (ServerRoutes.errJson 401 "invalid_node_signature"))
                    let _ ← RealFFI.fdClose fd
                  else
                    let _ ← RealFFI.socketWrite fd (Http.serialize (ServerRoutes.errJson 410 "revoked"))
                    let _ ← RealFFI.fdClose fd
              | .unknown404 =>
                  let _ ← RealFFI.socketWrite fd (Http.serialize (ServerRoutes.errJson 404 "unknown_device"))
                  let _ ← RealFFI.fdClose fd
              | .ok d =>
                  if !ServerMcp.verifyNodePop d.pubkeyEd25519 devId now req then
                    let _ ← RealFFI.socketWrite fd (Http.serialize (ServerRoutes.errJson 401 "invalid_node_signature"))
                    let _ ← RealFFI.fdClose fd
                  else match WsRelay.upgradeResponse req with
                  | some upg =>
                      if ← RealFFI.socketWrite fd upg then LiveBridge.handleNodeConnect hub devId fd
                      let _ ← RealFFI.fdClose fd
                  | none =>
                      let _ ← RealFFI.socketWrite fd (Http.serialize (ServerRoutes.errJson 400 "websocket_upgrade_required"))
                      let _ ← RealFFI.fdClose fd
          | .controlPipe sid =>
              match WsRelay.upgradeResponse req with
              | some upg =>
                  let ok ← RealFFI.socketWrite fd upg
                  if ok then WsRelay.runWsConn sid maxReqBytes fd
                  let _ ← RealFFI.fdClose fd
              | none =>
                  let _ ← RealFFI.socketWrite fd (Http.serialize (ServerRoutes.errJson 400 "missing_websocket_key"))
                  let _ ← RealFFI.fdClose fd
          | .mcp =>
              let onIds ← LiveBridge.onlineIds hub
              let resp ← ServerMcp.handleLiveMcp st hub procEnv onIds now freshHex req
              let _ ← RealFFI.socketWrite fd (Http.serialize resp)
              let _ ← RealFFI.fdClose fd
          | .apiProcesses dev =>
              if req.method = .POST then
                match ServerRoutes.resolveUser authPol st now req with
                | none =>
                    let _ ← RealFFI.socketWrite fd (Http.serialize (ServerRoutes.errJson 401 "unauthorized"))
                    let _ ← RealFFI.fdClose fd
                | some (uid, _) =>
                    let argv := (Json.parse req.body).map (fun j => Json.getStrs j "argv") |>.getD []
                    let cwd := (Json.parse req.body >>= fun j => Json.getStr j "cwd").getD ""
                    let resp ← if dev != "local" then
                      let allowed := match Domain.findDevice st.domain dev with
                        | some d => (Domain.devicesForUser st.domain uid).any fun x => decide (x.id = d.id)
                        | none => false
                      if !allowed then pure (ServerRoutes.errJson 403 "forbidden")
                      else match TerminalGate.openGate dev (← LiveBridge.presenceOf hub dev) with
                      | .rejectedOffline => pure (ServerRoutes.errJson 409 "device_offline")
                      | .attached node =>
                          match ← LiveBridge.callNodeExec hub node freshHex argv cwd 15000 with
                          | none => pure (ServerRoutes.errJson 504 "node_exec_timeout")
                          | some raw => pure (Http.jsonResponse 200 raw)
                    else match ← LiveMcp.runProcess procEnv dev argv cwd with
                      | .error e => pure (ServerRoutes.errJson 400 e)
                      | .ok lp => pure (Http.jsonResponse 201 (Json.stringify (.obj [
                          ("id", .str lp.id), ("pid", .num lp.handle.pid.toNat)])))
                    let _ ← RealFFI.socketWrite fd (Http.serialize resp)
                    let _ ← RealFFI.fdClose fd
              else
                let onIds ← LiveBridge.onlineIds hub
                let (st', resp) := ServerRoutes.dispatch st authPol oauthPol now freshHex chal req cols rows onIds
                ref.set st'
                let _ ← RealFFI.socketWrite fd (Http.serialize resp)
                let _ ← RealFFI.fdClose fd
          | _ =>
              let onIds ← LiveBridge.onlineIds hub
              let (st', resp) ← ref.modifyGet fun cur =>
                let (nxt, r) := ServerRoutes.dispatch cur authPol oauthPol now freshHex chal req cols rows onIds
                ((nxt, r), nxt)
              if req.method ≠ .GET && req.method ≠ .OPTIONS then
                let _ ← ServerStore.saveState dataDir st'
              let _ ← RealFFI.socketWrite fd (Http.serialize resp)
              let _ ← RealFFI.fdClose fd

partial def acceptLoop (dataDir : String) (ref : IO.Ref ServerRoutes.FullState)
    (hub : LiveBridge.Hub) (procEnv : LiveMcp.ProcEnv) (authPol : Auth.AuthPolicy)
    (oauthPol : OAuthMcp.OAuthPolicy) (maxReqBytes cols rows : Nat) (lfd : UInt32) : IO UInt32 := do
  match ← RealFFI.socketAccept lfd with
  | none => acceptLoop dataDir ref hub procEnv authPol oauthPol maxReqBytes cols rows lfd
  | some cfd => do
      let _ ← IO.asTask (prio := .dedicated) (handleConn dataDir ref hub procEnv authPol oauthPol maxReqBytes cols rows cfd)
      acceptLoop dataDir ref hub procEnv authPol oauthPol maxReqBytes cols rows lfd

def serve (port maxReqBytes cols rows : Nat) (dataDir nodeName : String) (publicMode : Bool)
    (authPol : Auth.AuthPolicy) (oauthPol : OAuthMcp.OAuthPolicy)
    (journalLimit : Nat) (hLim : 0 < journalLimit) : IO UInt32 := do
  match ← RealFFI.socketListen port.toUInt32 with
  | none => do
      IO.eprintln s!"rc serve: failed to bind port {port}"
      pure 1
  | some lfd => do
      try IO.FS.createDirAll dataDir catch _ => pure ()
      let assetsDir := dataDir ++ "/assets"
      try IO.FS.createDirAll assetsDir catch _ => pure ()
      let init ← ServerStore.loadState dataDir (ServerRoutes.FullState.init nodeName publicMode)
      let ref ← IO.mkRef init
      let hub ← LiveBridge.Hub.init
      let regRef ← IO.mkRef Replay.Registry.empty
      let procsRef ← IO.mkRef ([] : List LiveMcp.LiveProc)
      let procEnv : LiveMcp.ProcEnv := ⟨dataDir, assetsDir, journalLimit, hLim, 65536, regRef, procsRef⟩
      IO.println s!"rc-lean listening on :{port} (node={nodeName}, public={publicMode}, data={dataDir})"
      acceptLoop dataDir ref hub procEnv authPol oauthPol maxReqBytes cols rows lfd

end Rc.Server
