import Rc.FFI
import Rc.RealFFI
import Rc.Core
import Rc.Http
import Rc.Json
import Rc.ServerRoutes
import Rc.ServerStore
import Rc.ServerMcp
import Rc.ServerPolicy
import Rc.ServerTypes
import Rc.ServerLive
import Rc.WsRelay
import Rc.LiveBridge
import Rc.NonceStore
import Rc.Auth
import Rc.Turnstile
import Std.Sync.Mutex

/-!
# Rc.Server: Durable IO server with live MCP execution & RFC 6455 WebSocket relay

Strict request reads (complete headers + Content-Length body or drop), PoP+nonce
Node authentication, signed tombstones, ticket-verified terminals, and a pinned
server identity key persisted 0600 under the data dir. Live handlers: Rc.ServerLive.
-/
namespace Rc.Server

open Rc.ServerLive

def parseContentLength (headersPart : String) : Nat :=
  (headersPart.splitOn "\r\n").foldl (fun acc line =>
    let low := String.ofList (line.toList.map Char.toLower)
    if low.startsWith "content-length:" then
      let v := Http.trimWs (String.ofList (line.toList.drop 15))
      (ServerRoutes.parseNatSimple v).getD acc
    else acc) 0

/-- Read one complete HTTP request. Returns none on timeout/oversize/incomplete
body — partial requests are never parsed (slowloris bound: 64 × 250ms polls). -/
def readFullRequest (fd : UInt32) (maxReqBytes : Nat) : IO (Option ByteArray) := do
  let rec loop (buf : ByteArray) (fuel : Nat) : IO (Option ByteArray) := do
    let s := (String.fromUTF8? buf).getD ""
    let parts := s.splitOn "\r\n\r\n"
    let completeTotal : Option Nat := match parts with
      | hdr :: _ :: _ =>
          let need := parseContentLength hdr
          let headerBytes := hdr.toUTF8.size + 4
          let lowers := (hdr.splitOn "\r\n").map (fun l => String.ofList (l.toList.map Char.toLower))
          let clCount := (lowers.filter (fun l => l.startsWith "content-length:")).length
          let hasTE := lowers.any (fun l => l.startsWith "transfer-encoding:")
          if clCount ≤ 1 && !hasTE && headerBytes ≤ buf.size && need ≤ buf.size - headerBytes then
            some (headerBytes + need)
          else none
      | _ => none
    match completeTotal with
    | some total => return some (buf.extract 0 total)
    | none =>
        if maxReqBytes ≤ buf.size then return none
        else
          match fuel with
          | 0 => return none
          | f + 1 =>
              match ← RealFFI.pollFd fd 250 with
              | some true =>
                  match ← RealFFI.socketRead fd (maxReqBytes - buf.size).toUInt32 with
                  | some chunk =>
                      if chunk.size == 0 then return none else loop (buf ++ chunk) f
                  | none => return none
              | _ => return none
  loop ByteArray.empty 64

def drawPool : IO (List String) := do
  let draws ← (List.range 16).mapM (fun _ => FFI.freshBytes 16)
  pure ((draws.filter (fun b => b.size == 16)).map hexEncode)

def handleHeartbeat (st : ServerTypes.FullState) (ident : ServerIdentity) (now : WallMs)
    (skewMs : Nat) (nonceRef : IO.Ref NonceStore.Registry) (devId : String) (req : Http.Request) :
    IO Http.Response := do
  if (Http.getHeader req "x-rc-timestamp").isNone ||
     (Http.getHeader req "x-rc-nonce").isNone ||
     (Http.getHeader req "x-rc-signature").isNone then
    pure (ServerRoutes.errJson 401 "invalid_node_signature")
  else
  match Domain.checkHeartbeat st.domain devId with
  | .unknown404 => pure (ServerRoutes.errJson 401 "unauthorized")
  | .ok d =>
      if ← verifyPop d.pubkeyEd25519 now skewMs req nonceRef ("node:" ++ devId) then
        pure (Http.jsonResponse 200 "{\"status\":\"ok\"}")
      else pure (ServerRoutes.errJson 401 "invalid_node_signature")
  | .revoked410 t =>
      if ← verifyPop t.pubkeyEd25519 now skewMs req nonceRef ("node:" ++ devId) then
        pure (tombstoneResponse ident devId)
      else pure (ServerRoutes.errJson 401 "invalid_node_signature")

def dispatchAndPersist (dataDir : String) (mutex : Std.Mutex ServerTypes.FullState) (hub : LiveBridge.Hub)
    (apiNonceRef : IO.Ref NonceStore.Registry)
    (authPol : Auth.AuthPolicy) (oauthPol : OAuthMcp.OAuthPolicy) (now : WallMs)
    (pool : List String) (chal : ByteArray) (req : Http.Request) (cols rows : Nat)
    (ident : ServerIdentity) (fd : UInt32) : IO Unit := do
  let st0 ← mutex.atomically fun r => r.get
  let apiOk : Bool ← match ServerTypes.resolvePrincipal authPol st0.auth now req with
    | some (.apiKey k) =>
        match Http.getHeader req "x-rc-timestamp", Http.getHeader req "x-rc-nonce" with
        | some tsStr, some nonce =>
            match ServerRoutes.parseNatSimple tsStr with
            | some ts => NonceStore.claimIO apiNonceRef ts authPol.apiSkew.ms ("api:" ++ k.id) nonce
            | none => pure false
        | _, _ => pure false
    | _ => pure true
  if !apiOk then
    let _ ← RealFFI.socketWrite fd (Http.serialize (ServerRoutes.errJson 401 "unauthorized"))
    let _ ← RealFFI.fdClose fd
    return ()
  let turnstileProof : Option Turnstile.TurnstileProof ←
    if (Http.route req) == .authSignupVerify && authPol.turnstileSecret.isSome then
      let tok := (Json.parse req.body >>= fun j => Json.getStr j "turnstileToken").getD ""
      let ipParts := ((Http.getHeader req "x-forwarded-for").getD "").splitOn ","
      let ip := Http.trimWs (match ipParts with | [] => "" | h :: _ => h)
      Turnstile.verifyTurnstile (authPol.turnstileSecret.getD "") tok ip
    else pure none
  let onIds ← LiveBridge.onlineIds hub
  let resp ← mutex.atomically fun ref => do
    let cur ← ref.get
    let (nxt, r) := ServerRoutes.dispatch cur authPol oauthPol now pool chal req cols rows onIds ident.pubHex turnstileProof
    ref.set nxt
    if req.method ≠ .GET && req.method ≠ .OPTIONS then
      let ok ← ServerStore.saveState dataDir nxt
      if !ok then IO.eprintln "rc serve: warning: state persist failed"
    pure r
  let _ ← RealFFI.socketWrite fd (Http.serialize resp)
  let _ ← RealFFI.fdClose fd
  pure ()

def handleConn (dataDir : String) (mutex : Std.Mutex ServerTypes.FullState)
    (hub : LiveBridge.Hub) (ident : ServerIdentity)
    (apiNonceRef nodeNonceRef : IO.Ref NonceStore.Registry)
    (authPol : Auth.AuthPolicy) (oauthPol : OAuthMcp.OAuthPolicy)
    (maxReqBytes cols rows clockSkewMs : Nat) (fd : UInt32) : IO Unit := do
  match ← readFullRequest fd maxReqBytes with
  | none => let _ ← RealFFI.fdClose fd; pure ()
  | some bs =>
      let st ← mutex.atomically fun r => r.get
      let now : WallMs := ⟨← FFI.nowMs⟩
      let chal ← FFI.freshBytes 32
      let pool ← drawPool
      if pool.isEmpty then
        let _ ← RealFFI.socketWrite fd (Http.serialize (ServerRoutes.errJson 500 "rng_unavailable"))
        let _ ← RealFFI.fdClose fd
      else match String.fromUTF8? bs >>= Http.parseRequest with
      | none =>
          let _ ← RealFFI.socketWrite fd (Http.serialize (ServerRoutes.errJson 400 "bad_request"))
          let _ ← RealFFI.fdClose fd
      | some req =>
          match Http.route req with
          | .apiEvents =>
              match ServerTypes.resolvePrincipal authPol st.auth now req with
              | some (.session tok sess) =>
                  let validate : IO Bool := do
                    let cur ← mutex.atomically fun r => r.get
                    let now2 : WallMs := ⟨← FFI.nowMs⟩
                    match Auth.verifySession cur.auth now2 tok with
                    | some sess2 => pure (cur.auth.users.any (fun u => decide (u.id = sess2.userId)))
                    | none => pure false
                  LiveBridge.serveSse hub sess.userId fd validate
                  let _ ← RealFFI.fdClose fd
              | _ =>
                  let _ ← RealFFI.socketWrite fd (Http.serialize (ServerRoutes.errJson 401 "unauthorized"))
                  let _ ← RealFFI.fdClose fd
          | .apiTerminal devId =>
              handleTerminal st hub ident now clockSkewMs authPol req devId fd
          | .deviceUpgrade devId =>
              handleDeviceUpgrade st hub ident now authPol req devId fd
          | .nodeHeartbeat devId =>
              let resp ← handleHeartbeat st ident now clockSkewMs nodeNonceRef devId req
              let _ ← RealFFI.socketWrite fd (Http.serialize resp)
              let _ ← RealFFI.fdClose fd
          | .nodeConnect devId =>
              handleNodeConnect st hub ident mutex now clockSkewMs nodeNonceRef authPol req devId fd
          | .controlPipe _ =>
              let _ ← RealFFI.socketWrite fd (Http.serialize (ServerRoutes.errJson 404 "not_found"))
              let _ ← RealFFI.fdClose fd
          | .mcp =>
              let resp ← ServerMcp.handleLiveMcp st hub oauthPol now pool clockSkewMs ident.seed req
              let _ ← RealFFI.socketWrite fd (Http.serialize resp)
              let _ ← RealFFI.fdClose fd
          | .apiProcesses devId =>
              if req.method = .POST then
                handleApiProcesses st hub ident now clockSkewMs authPol apiNonceRef req devId pool fd
              else
                dispatchAndPersist dataDir mutex hub apiNonceRef authPol oauthPol now pool chal req cols rows ident fd
          | _ =>
              dispatchAndPersist dataDir mutex hub apiNonceRef authPol oauthPol now pool chal req cols rows ident fd

partial def acceptLoop (dataDir : String) (mutex : Std.Mutex ServerTypes.FullState)
    (hub : LiveBridge.Hub) (ident : ServerIdentity)
    (apiNonceRef nodeNonceRef : IO.Ref NonceStore.Registry)
    (authPol : Auth.AuthPolicy) (oauthPol : OAuthMcp.OAuthPolicy)
    (maxReqBytes cols rows clockSkewMs : Nat) (lfd : UInt32) : IO UInt32 := do
  match ← RealFFI.socketAccept lfd with
  | none => acceptLoop dataDir mutex hub ident apiNonceRef nodeNonceRef authPol oauthPol maxReqBytes cols rows clockSkewMs lfd
  | some cfd => do
      let _ ← IO.asTask (prio := .dedicated)
        (handleConn dataDir mutex hub ident apiNonceRef nodeNonceRef authPol oauthPol maxReqBytes cols rows clockSkewMs cfd)
      acceptLoop dataDir mutex hub ident apiNonceRef nodeNonceRef authPol oauthPol maxReqBytes cols rows clockSkewMs lfd

def serve (port maxReqBytes cols rows : Nat) (dataDir nodeName : String) (publicMode : Bool)
    (authPol : Auth.AuthPolicy) (oauthPol : OAuthMcp.OAuthPolicy) (clockSkewMs : Nat)
    (journalLimit : Nat) (_hLim : 0 < journalLimit) : IO UInt32 := do
  match ← RealFFI.socketListen port.toUInt32 with
  | none => do
      IO.eprintln s!"rc serve: failed to bind port {port}"
      pure 1
  | some lfd => do
      try IO.FS.createDirAll dataDir catch _ => pure ()
      let identRes ← loadOrCreateIdentity dataDir
      match identRes with
      | .error e =>
          IO.eprintln s!"rc serve: refusing to start with invalid server identity: {e}"
          let _ ← RealFFI.fdClose lfd
          pure 1
      | .ok ident =>
      let base := ServerTypes.FullState.init nodeName publicMode
      match ← ServerStore.loadState dataDir base with
      | .error e =>
          IO.eprintln s!"rc serve: refusing to start with corrupt state: {e}"
          let _ ← RealFFI.fdClose lfd
          pure 1
      | .ok init => do
          let mutex ← Std.Mutex.new init
          let hub ← LiveBridge.Hub.init
          let apiNonceRef ← IO.mkRef ([] : NonceStore.Registry)
          let nodeNonceRef ← IO.mkRef ([] : NonceStore.Registry)
          IO.println s!"rc-lean listening on :{port} (node={nodeName}, public={publicMode}, data={dataDir})"
          acceptLoop dataDir mutex hub ident apiNonceRef nodeNonceRef authPol oauthPol maxReqBytes cols rows clockSkewMs lfd

end Rc.Server
