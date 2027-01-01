import Rc.FFI
import Rc.RealFFI
import Rc.Core
import Rc.Http
import Rc.Json
import Rc.ServerRoutes
import Rc.ServerTypes
import Rc.ServerControl
import Rc.WsRelay
import Rc.LiveBridge
import Rc.TerminalGate
import Rc.NonceStore
import Rc.Auth
import Rc.AuthControl
import Rc.NodeFrames
import Rc.NodeUpgrade
import Rc.NodeLockStore
import Rc.LockChain
import Rc.LockWire
import Rc.GrantWire
import Rc.Permit
import Rc.WebAuthn
import Rc.ServerPolicy
import Std.Sync.Mutex

/-!
# Rc.ServerLive: Server identity, Node PoP verification, and live IO handlers

Terminal tickets, Node WS connect with scoped SSE, and server-signed API exec.
 extracted from Rc.Server to keep transport shell under the source-size gate.
-/
namespace Rc.ServerLive

structure ServerIdentity where
  seed : ByteArray
  pubHex : String

def loadOrCreateIdentity (dataDir : String) : IO (Except String ServerIdentity) := do
  let path := dataDir ++ "/server-identity.json"
  match ← RealFFI.statSnap path with
  | none =>
      let seed ← FFI.freshBytes 32
      if seed.size != 32 then
        pure (.error "identity_rng_failed")
      else
        let ident : ServerIdentity := ⟨seed, hexEncode (FFI.ed25519Pub seed)⟩
        let doc := Json.stringify (.obj [("seed", .str (hexEncode seed)), ("pub", .str ident.pubHex)])
        let ok ← RealFFI.writeAtomicMode path doc.toUTF8 0o600 (hexEncode (← FFI.freshBytes 8))
        if ok then pure (.ok ident) else pure (.error "identity_write_failed")
  | some snap =>
      if snap.mode == 4294967295 then
        pure (.error "identity_stat_failed")
      else
        try
          let raw ← IO.FS.readFile path
          match (Json.parse raw).bind (fun j => Json.getStr j "seed") with
          | some seedHex =>
              match ServerWeb.hexDecode seedHex with
              | some seed =>
                  if seed.size = 32 then
                    pure (.ok ⟨seed, hexEncode (FFI.ed25519Pub seed)⟩)
                  else pure (.error "identity_corrupt")
              | none => pure (.error "identity_corrupt")
          | none => pure (.error "identity_corrupt")
        catch _ => pure (.error "identity_read_failed")

def verifyPop (pub : ByteArray) (now : WallMs) (skewMs : Nat) (req : Http.Request)
    (nonceRef : IO.Ref NonceStore.Registry) (scope : String) : IO Bool := do
  match Http.getHeader req "x-rc-timestamp", Http.getHeader req "x-rc-nonce",
        Http.getHeader req "x-rc-signature" with
  | some tsStr, some nonce, some sigHex =>
      match ServerRoutes.parseNatSimple tsStr, ServerWeb.hexDecode sigHex with
      | some ts, some sig =>
          let diff := if now.ms ≥ ts then now.ms - ts else ts - now.ms
          let sigOk := diff ≤ skewMs && !nonce.isEmpty &&
            FFI.ed25519Verify pub
              (Auth.apiPopPayload (Http.methodString req.method) req.path ⟨ts⟩ nonce req.body.toUTF8) sig
          if !sigOk then pure false
          else NonceStore.claimIO nonceRef ts skewMs scope nonce
      | _, _ => pure false
  | _, _, _ => pure false

def tombstoneResponse (ident : ServerIdentity) (deviceId : String) : Http.Response :=
  let sigHex := match FFI.ed25519Sign ident.seed (Permit.tombstoneBytes deviceId) with
    | some sig => hexEncode sig
    | none => ""
  Http.jsonResponse 410 "{\"error\":\"revoked\"}" [("X-RC-Tombstone-Sig", sigHex)]

def writeRespClose (fd : UInt32) (resp : Http.Response) : IO Unit := do
  let _ ← RealFFI.socketWrite fd (Http.serialize resp)
  let _ ← RealFFI.fdClose fd
  pure ()

def handleTerminal (st : ServerTypes.FullState) (hub : LiveBridge.Hub) (ident : ServerIdentity)
    (now : WallMs) (skewMs : Nat) (authPol : Auth.AuthPolicy) (origin : String) (req : Http.Request)
    (devId : String) (fd : UInt32) : IO Unit := do
  let clk : Permit.ClockPolicy := ⟨⟨skewMs⟩⟩
  let pr := ServerTypes.resolvePrincipal authPol st.auth now req
  if !ServerPolicy.originAllowed pr req origin then writeRespClose fd (ServerRoutes.errJson 403 "bad_origin")
  else match pr with
  | some (.session tok sess) =>
      match AuthControl.mkStepUpSession st.auth now tok with
      | none => writeRespClose fd (ServerRoutes.errJson 403 "step_up_required")
      | some _ev =>
          if !Domain.hasDeviceCap st.domain sess.userId devId Cap.operator then
            writeRespClose fd (ServerRoutes.errJson 403 "forbidden")
          else
            match Domain.findDevice st.domain devId with
            | none => writeRespClose fd (ServerRoutes.errJson 404 "unknown_device")
            | some dev =>
                match TerminalGate.openGate devId (← LiveBridge.presenceOf hub devId) with
                | .rejectedOffline => writeRespClose fd (ServerRoutes.errJson 409 "device_offline")
                | .attached node =>
                    let ticket := (Http.queryParam req "ticket").getD ""
                    match ServerControl.parseControlTicket ticket st now clk sess.userId devId with
                    | none => writeRespClose fd (ServerRoutes.errJson 403 "control_grant_invalid")
                    | some (grant, sig) =>
                        match WsRelay.upgradeResponse req with
                        | none => writeRespClose fd (ServerRoutes.errJson 400 "websocket_upgrade_required")
                        | some upg =>
                            if ← RealFFI.socketWrite fd upg then
                              let grantFrame := Json.stringify (.obj [
                                ("type", .str "term.grant"),
                                ("grant", GrantWire.encControlGrant grant),
                                ("sig", .str (hexEncode sig))])
                              let syncFrames := match ServerControl.lockSyncFrame st ident.seed dev.workspaceId with
                                | some f => [f, grantFrame, "{\"type\":\"term.open\"}"]
                                | none => [grantFrame, "{\"type\":\"term.open\"}"]
                              LiveBridge.handleTerminalWs hub node fd sess.userId syncFrames
                            let _ ← RealFFI.fdClose fd
  | _ => writeRespClose fd (ServerRoutes.errJson 401 "unauthorized")

/-- Web-triggered one-click Node update (POST + step-up + Origin gated). -/
def handleDeviceUpgrade (st : ServerTypes.FullState) (hub : LiveBridge.Hub) (ident : ServerIdentity)
    (now : WallMs) (authPol : Auth.AuthPolicy) (origin : String) (req : Http.Request)
    (devId : String) (fd : UInt32) : IO Unit := do
  let pr := ServerTypes.resolvePrincipal authPol st.auth now req
  if req.method ≠ .POST then writeRespClose fd (ServerRoutes.errJson 405 "method_not_allowed")
  else if !ServerPolicy.originAllowed pr req origin then writeRespClose fd (ServerRoutes.errJson 403 "bad_origin")
  else match pr with
  | some (.session tok sess) =>
      match AuthControl.mkStepUpSession st.auth now tok with
      | none => writeRespClose fd (ServerRoutes.errJson 403 "step_up_required")
      | some _ev =>
          if !Domain.hasDeviceCap st.domain sess.userId devId Cap.operator then
            writeRespClose fd (ServerRoutes.errJson 403 "forbidden")
          else
            match TerminalGate.openGate devId (← LiveBridge.presenceOf hub devId) with
            | .rejectedOffline => writeRespClose fd (ServerRoutes.errJson 409 "device_offline")
            | .attached node =>
                let nb ← FFI.freshBytes 16
                if nb.size != 16 then
                  writeRespClose fd (ServerRoutes.errJson 500 "rng_unavailable")
                else
                  let nonce := hexEncode nb
                  let expiresAt := now.ms + 300000
                  match FFI.ed25519Sign ident.seed (NodeUpgrade.upgradePayload devId nonce expiresAt) with
                  | none => writeRespClose fd (ServerRoutes.errJson 500 "signing_failed")
                  | some sig =>
                      let frame := Json.stringify (.obj [
                        ("type", .str "node.upgrade"), ("reqId", .str nonce),
                        ("deviceId", .str devId), ("nonce", .str nonce),
                        ("expiresAt", .num (expiresAt : Int)),
                        ("serverSig", .str (hexEncode sig)),
                        ("serverPubkey", .str ident.pubHex)])
                      match ← LiveBridge.callNodeRequest hub node nonce frame 240000 with
                      | none => writeRespClose fd (ServerRoutes.errJson 504 "node_upgrade_timeout")
                      | some raw =>
                          match (Json.parse raw).bind (fun rj => Json.lookup rj "result") with
                          | some result =>
                              writeRespClose fd (Http.jsonResponse 200 (Json.stringify result))
                          | none =>
                              let err := (Json.parse raw).bind (fun rj => Json.getStr rj "error") |>.getD "node_upgrade_failed"
                              writeRespClose fd (ServerRoutes.errJson 502 err)
  | _ => writeRespClose fd (ServerRoutes.errJson 401 "unauthorized")

def handleNodeConnect (st : ServerTypes.FullState) (hub : LiveBridge.Hub) (ident : ServerIdentity)
    (mutex : Std.Mutex ServerTypes.FullState)
    (now : WallMs) (skewMs : Nat) (nonceRef : IO.Ref NonceStore.Registry)
    (_authPol : Auth.AuthPolicy) (req : Http.Request) (devId : String) (fd : UInt32) : IO Unit := do
  match Domain.checkHeartbeat st.domain devId with
  | .unknown404 => writeRespClose fd (ServerRoutes.errJson 401 "unauthorized")
  | .revoked410 t =>
      if ← verifyPop t.pubkeyEd25519 now skewMs req nonceRef ("node:" ++ devId) then
        writeRespClose fd (tombstoneResponse ident devId)
      else writeRespClose fd (ServerRoutes.errJson 401 "invalid_node_signature")
  | .ok d =>
      if !(← verifyPop d.pubkeyEd25519 now skewMs req nonceRef ("node:" ++ devId)) then
        writeRespClose fd (ServerRoutes.errJson 401 "invalid_node_signature")
      else
        do
          let rawVer := (Http.getHeader req "x-rc-version").getD ""
          let verOk : Bool := !rawVer.isEmpty && rawVer.length ≤ 32 &&
            rawVer.toList.all (fun c => decide ('0' ≤ c && c ≤ '9') || decide ('A' ≤ c && c ≤ 'Z') ||
              decide ('a' ≤ c && c ≤ 'z') || c == '.' || c == '-')
          if verOk then
            let _ ← mutex.atomically fun r => r.modify fun cur =>
              { cur with domain := { cur.domain with devices := cur.domain.devices.map fun dv =>
                  if dv.id == devId then { dv with version := rawVer } else dv } }
          match WsRelay.upgradeResponse req with
        | none => writeRespClose fd (ServerRoutes.errJson 400 "websocket_upgrade_required")
        | some upg =>
            if ← RealFFI.socketWrite fd upg then
              let initFs := match ServerControl.lockSyncFrame st ident.seed d.workspaceId with
                | some f => [f] | none => []
              let _ ← LiveBridge.handleNodeConnect hub devId fd
                (fun ev payload => do
                  let cur ← mutex.atomically fun r => r.get
                  let memberUids := match Domain.findWorkspace cur.domain d.workspaceId with
                    | some ws => ws.members.map Prod.fst
                    | none => []
                  LiveBridge.broadcastSseTo hub memberUids ev payload) initFs
            let _ ← RealFFI.fdClose fd
            pure ()

def chunkText (c : Json.Value) : String :=
  let data := (Json.getStr c "data").getD ""
  if (Json.getStr c "encoding").getD "text" == "base64" then
    match WebAuthn.decodeBase64 data with
    | some bs => (String.fromUTF8? bs).getD ""
    | none => ""
  else data

def handleApiProcesses (st : ServerTypes.FullState) (hub : LiveBridge.Hub) (ident : ServerIdentity)
    (now : WallMs) (_skewMs : Nat) (authPol : Auth.AuthPolicy) (origin : String)
    (apiNonceRef : IO.Ref NonceStore.Registry) (req : Http.Request)
    (devId : String) (pool : List String) (fd : UInt32) : IO Unit := do
  let pr := ServerTypes.resolvePrincipal authPol st.auth now req
  if !ServerPolicy.originAllowed pr req origin then writeRespClose fd (ServerRoutes.errJson 403 "bad_origin")
  else do
  let apiNonceOk : Bool ← match pr with
    | some (.apiKey k) =>
        match Http.getHeader req "x-rc-timestamp", Http.getHeader req "x-rc-nonce" with
        | some tsStr, some nonce =>
            match ServerRoutes.parseNatSimple tsStr with
            | some ts => NonceStore.claimIO apiNonceRef ts authPol.apiSkew.ms ("api:" ++ k.id) nonce
            | none => pure false
        | _, _ => pure false
    | _ => pure true
  let stepUpSess : Option Auth.Session := match pr with
    | some (.session _ s) => if Auth.sessionSteppedUp s now then some s else none
    | _ => none
  if !apiNonceOk then
    writeRespClose fd (ServerRoutes.errJson 401 "unauthorized")
  else if !ServerPolicy.satisfies .execute pr stepUpSess now then
    writeRespClose fd (ServerRoutes.errJson
      (if pr.isNone then 401 else 403)
      (if pr.isNone then "unauthorized" else "execute_forbidden"))
  else if devId == "local" then
    writeRespClose fd (ServerRoutes.errJson 403 "local_execution_disabled")
  else
    match pr with
    | none => writeRespClose fd (ServerRoutes.errJson 401 "unauthorized")
    | some p =>
        if !Domain.hasDeviceCap st.domain p.userId devId Cap.operator then
          writeRespClose fd (ServerRoutes.errJson 403 "forbidden")
        else
          match TerminalGate.openGate devId (← LiveBridge.presenceOf hub devId) with
          | .rejectedOffline => writeRespClose fd (ServerRoutes.errJson 409 "device_offline")
          | .attached node =>
              let j := (Json.parse req.body).getD (.obj [])
              let argv := Json.getStrs j "argv"
              let cwd := (Json.getStr j "cwd").getD ""
              if argv.isEmpty then
                writeRespClose fd (ServerRoutes.errJson 400 "empty_argv")
              else
                let pool' := ServerTypes.dedupStrings pool
                let (reqId, p1) := ServerTypes.drawFresh pool'
                let (nonce, _) := ServerTypes.drawFresh p1
                let waitSeconds : Nat := match Json.getNat j "waitSeconds" with | some w => min w 60 | none => 15
                match FFI.ed25519Sign ident.seed (NodeFrames.serverExecPayload devId nonce p.userId (now.ms + 120000) argv cwd) with
                | none => writeRespClose fd (ServerRoutes.errJson 500 "signing_failed")
                | some sig =>
                    let frame := Json.stringify (.obj [
                      ("type", .str "exec.server"), ("reqId", .str reqId),
                      ("deviceId", .str devId), ("argv", .arr (argv.map Json.Value.str)),
                      ("cwd", .str cwd), ("nonce", .str nonce),
                      ("ownerUser", .str p.userId),
                      ("expiresAt", .num ((now.ms + 120000 : Nat) : Int)),
                      ("waitSeconds", .num (waitSeconds : Int)),
                      ("serverSig", .str (hexEncode sig)),
                      ("serverPubkey", .str ident.pubHex)])
                    match ← LiveBridge.callNodeRequest hub node reqId frame ((waitSeconds + 15) * 1000) with
                    | none => writeRespClose fd (ServerRoutes.errJson 504 "node_exec_timeout")
                    | some raw =>
                        match (Json.parse raw).bind (fun rj => Json.lookup rj "result") with
                        | none => writeRespClose fd (ServerRoutes.errJson 502 "invalid_node_response")
                        | some result =>
                            let stdout := ((Json.getArr result "chunks").getD []).foldl
                              (fun acc c => if (Json.getStr c "stream").getD "" == "stdout" then acc ++ chunkText c else acc) ""
                            let code := (Json.getInt result "exitCode").getD (-1)
                            writeRespClose fd (Http.jsonResponse 200 (Json.stringify (.obj [
                              ("exitCode", .num code), ("stdout", .str stdout)])))

end Rc.ServerLive
