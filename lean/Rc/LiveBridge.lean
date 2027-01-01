import Rc.FFI
import Rc.RealFFI
import Rc.Core
import Rc.Json
import Rc.WsRelay
import Rc.Domain
import Rc.ServerRoutes
import Rc.TerminalGate
import Std.Sync.Mutex

/-!
# Rc.LiveBridge: Concurrent per-user SSE `/api/v1/events`, Node WebSocket transport, PTY Terminal & generic RPC

SSE clients are scoped by user id: `broadcastSseTo` writes only to clients
whose uid is in the recipient list and removes dead fds atomically. A Node
device id may be connected only once at a time (atomic check-and-insert).
Writes to a Node socket are serialized by a per-connection mutex; `nodeLoop`
enforces WS ping/pong liveness so half-open sockets are evicted promptly.
-/
namespace Rc.LiveBridge

structure NodeConn where
  deviceId : String
  fd : UInt32
  writeMu : Std.Mutex Unit

structure Hub where
  sseClients : IO.Ref (List (String × UInt32))
  nodeConns : IO.Ref (List NodeConn)
  termClients : IO.Ref (List (String × String × UInt32))
  rpcWaiters : IO.Ref (List (String × IO.Ref (Option String)))

def Hub.init : IO Hub := do
  pure ⟨← IO.mkRef [], ← IO.mkRef [], ← IO.mkRef [], ← IO.mkRef []⟩

def writeNodeBytes (hub : Hub) (fd : UInt32) (bs : ByteArray) : IO Bool := do
  match (← hub.nodeConns.get).find? fun c => c.fd == fd with
  | some c => c.writeMu.atomically fun _ => RealFFI.socketWrite fd bs
  | none => RealFFI.socketWrite fd bs

def sendWsText (fd : UInt32) (txt : String) : IO Bool :=
  RealFFI.socketWrite fd (WsRelay.encodeFrame .text txt.toUTF8)

def sendNodeText (hub : Hub) (fd : UInt32) (txt : String) : IO Bool :=
  writeNodeBytes hub fd (WsRelay.encodeFrame .text txt.toUTF8)

def broadcastSseTo (hub : Hub) (uids : List String) (eventType jsonPayload : String) : IO Unit := do
  let msg := (s!"event: {eventType}\ndata: {jsonPayload}\n\n").toUTF8
  let fds ← hub.sseClients.get
  let mut dead : List UInt32 := []
  for (uid, fd) in fds do
    if uids.any fun u => u == uid then
      if !(← RealFFI.socketWrite fd msg) then dead := fd :: dead
  if !dead.isEmpty then
    hub.sseClients.modify (·.filter fun p => !dead.contains p.2)

partial def sseLoop (fd : UInt32) (validate : IO Bool) : IO Unit := do
  if !(← validate) then pure ()
  else match ← RealFFI.pollFd fd 15000 with
  | some true =>
      match ← RealFFI.socketRead fd 64 with
      | none => pure ()
      | some bs => if bs.size == 0 then pure () else sseLoop fd validate
  | _ =>
      let alive ← RealFFI.socketWrite fd ": ping\n\n".toUTF8
      if alive then sseLoop fd validate else pure ()

def serveSse (hub : Hub) (uid : String) (fd : UInt32) (validate : IO Bool) : IO Unit := do
  let hdr := "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-store\r\nConnection: keep-alive\r\n\r\n: connected\n\n"
  let ok ← RealFFI.socketWrite fd hdr.toUTF8
  if !ok then return
  hub.sseClients.modify ((uid, fd) :: ·)
  try sseLoop fd validate finally
    hub.sseClients.modify (·.filter fun p => p.2 != fd)

def tryDeliverRpc (hub : Hub) (payload : ByteArray) : IO Bool := do
  match String.fromUTF8? payload >>= Json.parse with
  | none => pure false
  | some j =>
      match Json.getStr j "reqId" with
      | none => pure false
      | some rid =>
          let ws ← hub.rpcWaiters.get
          match ws.find? fun p => p.1 == rid with
          | none => pure false
          | some (_, ref) =>
              ref.set (some ((String.fromUTF8? payload).getD ""))
              pure true

partial def dispatchNodeFrames (hub : Hub) (devId : String) (fd : UInt32) (bs : ByteArray) : IO (Bool × ByteArray) := do
  if WsRelay.frameBufferTooLarge bs then
    let _ ← writeNodeBytes hub fd (WsRelay.encodeFrame .close ByteArray.empty)
    pure (false, ByteArray.empty)
  else match WsRelay.decodeFrame bs with
  | none => pure (true, bs)
  | some (f, rem) =>
      match f.opcode with
      | .close =>
          let _ ← writeNodeBytes hub fd (WsRelay.encodeFrame .close ByteArray.empty)
          pure (false, ByteArray.empty)
      | .ping =>
          let ok ← writeNodeBytes hub fd (WsRelay.encodeFrame .pong f.payload)
          if !ok then pure (false, ByteArray.empty) else dispatchNodeFrames hub devId fd rem
      | .pong => dispatchNodeFrames hub devId fd rem
      | _ =>
          if !(← tryDeliverRpc hub f.payload) then
            let frame := WsRelay.encodeFrame .text f.payload
            match (← hub.termClients.get).find? (fun p : String × String × UInt32 => p.1 == devId) with
            | some (_, _, cfd) => let _ ← RealFFI.socketWrite cfd frame; pure ()
            | none => pure ()
          dispatchNodeFrames hub devId fd rem

partial def nodeLoop (hub : Hub) (devId : String) (fd : UInt32)
    (buf : ByteArray := ByteArray.empty) (awaitingPong : Bool := false) : IO Unit := do
  match ← RealFFI.pollFd fd 20000 with
  | some true =>
      match ← RealFFI.socketRead fd 65536 with
      | none => pure ()
      | some bs =>
          if bs.size == 0 then pure ()
          else
            let (alive, rem) ← dispatchNodeFrames hub devId fd (buf ++ bs)
            if alive then nodeLoop hub devId fd rem false
  | some false =>
      if awaitingPong then pure ()
      else
        let ok ← writeNodeBytes hub fd (WsRelay.encodeFrame .ping ByteArray.empty)
        if ok then nodeLoop hub devId fd buf true else pure ()
  | none => pure ()

def onlineIds (hub : Hub) : IO (List String) := do
  pure ((← hub.nodeConns.get).map (·.deviceId))

def nodeConnected (hub : Hub) (devId : String) : IO Bool := do
  pure ((← hub.nodeConns.get).any fun c => c.deviceId == devId)

def nodeFdActive (hub : Hub) (devId : String) (fd : UInt32) : IO Bool := do
  pure ((← hub.nodeConns.get).any fun c => c.deviceId == devId && c.fd == fd)

def handleNodeConnect (hub : Hub) (devId : String) (fd : UInt32)
    (onEvent : String → String → IO Unit) : IO Bool := do
  let wmu ← Std.Mutex.new ()
  let inserted ← hub.nodeConns.modifyGet fun conns =>
    if conns.any fun c => c.deviceId == devId then (false, conns)
    else (true, ⟨devId, fd, wmu⟩ :: conns)
  if !inserted then
    let _ ← RealFFI.socketWrite fd (WsRelay.encodeFrame .close ByteArray.empty)
    return false
  onEvent "device.online" (Json.stringify (.obj [("deviceId", .str devId)]))
  try nodeLoop hub devId fd ByteArray.empty false finally
    let wasActive ← hub.nodeConns.modifyGet fun xs =>
      let still := xs.any fun c => c.deviceId == devId && c.fd == fd
      (still, xs.filter fun c => c.fd != fd)
    if wasActive then
      onEvent "device.offline" (Json.stringify (.obj [("deviceId", .str devId)]))
  pure true

partial def dispatchTermFrames (hub : Hub) (fd nodeFd : UInt32) (bs : ByteArray) : IO (Bool × ByteArray) := do
  if WsRelay.frameBufferTooLarge bs then
    let _ ← RealFFI.socketWrite fd (WsRelay.encodeFrame .close ByteArray.empty)
    pure (false, ByteArray.empty)
  else match WsRelay.decodeFrame bs with
  | none => pure (true, bs)
  | some (f, rem) =>
      match f.opcode with
      | .close =>
          let _ ← RealFFI.socketWrite fd (WsRelay.encodeFrame .close ByteArray.empty)
          pure (false, ByteArray.empty)
      | .ping =>
          let _ ← RealFFI.socketWrite fd (WsRelay.encodeFrame .pong f.payload)
          dispatchTermFrames hub fd nodeFd rem
      | .pong => dispatchTermFrames hub fd nodeFd rem
      | _ =>
          let ok ← writeNodeBytes hub nodeFd (WsRelay.encodeFrame .text f.payload)
          if !ok then pure (false, ByteArray.empty) else dispatchTermFrames hub fd nodeFd rem

partial def termLoop (hub : Hub) (fd nodeFd : UInt32) (buf : ByteArray := ByteArray.empty) : IO Unit := do
  match ← RealFFI.pollFd fd 30000 with
  | some true =>
      match ← RealFFI.socketRead fd 16384 with
      | none => pure ()
      | some bs =>
          if bs.size == 0 then pure ()
          else
            let (alive, rem) ← dispatchTermFrames hub fd nodeFd (buf ++ bs)
            if alive then termLoop hub fd nodeFd rem
  | some false =>
      let ok ← RealFFI.socketWrite fd (WsRelay.encodeFrame .ping ByteArray.empty)
      if ok then termLoop hub fd nodeFd buf
  | none => pure ()

def presenceOf (hub : Hub) (devId : String) : IO TerminalGate.DevicePresence := do
  match (← hub.nodeConns.get).find? fun c => c.deviceId == devId with
  | none => pure .offline
  | some c => pure (.online c.fd)

/-- Accepts ONLY a proof-carrying `TerminalGate.ConnectedNode` witness:
calling this for an offline device is a Lean compile-time type error.
`firstFrames` (e.g. `lock.sync`, then `term.grant`, then `term.open` JSON text
frames) are sent to the Node first, in order; on exit `term.close` is always
sent (the Node ignores it if no PTY is open). -/
def handleTerminalWs (hub : Hub) (node : TerminalGate.ConnectedNode) (fd : UInt32) (uid : String) (firstFrames : List String) : IO Unit := do
  hub.termClients.modify (· ++ [(node.deviceId, uid, fd)])
  for f in firstFrames do let _ ← sendNodeText hub node.nodeFd f
  try termLoop hub fd node.nodeFd ByteArray.empty finally
    hub.termClients.modify (·.filter fun p => p.2.2 != fd)
    let _ ← sendNodeText hub node.nodeFd "{\"type\":\"term.close\"}"

/-- Send a pre-built request frame to a proof-carrying online `ConnectedNode`
and await the raw response text correlated by `reqId`, via generic RPC.
Fails fast if the Node disconnects while waiting. -/
def callNodeRequest (hub : Hub) (node : TerminalGate.ConnectedNode) (reqId : String)
    (frameJson : String) (timeoutMs : Nat := 15000) : IO (Option String) := do
  let resRef ← IO.mkRef (none : Option String)
  hub.rpcWaiters.modify ((reqId, resRef) :: ·)
  let ok ← sendNodeText hub node.nodeFd frameJson
  if !ok then
    hub.rpcWaiters.modify (·.filter fun p => p.1 != reqId)
    return none
  let steps := max 1 (timeoutMs / 25)
  let rec wait (n : Nat) : IO (Option String) := do
    match ← resRef.get with
    | some r => pure (some r)
    | none =>
        if !(← nodeFdActive hub node.deviceId node.nodeFd) then pure none
        else match n with
        | 0 => pure none
        | k + 1 => IO.sleep 25; wait k
  let out ← wait steps
  hub.rpcWaiters.modify (·.filter fun p => p.1 != reqId)
  pure out

/-- Backward-compat wrapper: execute exact `argv` on a proof-carrying online
`ConnectedNode` via WS RPC, building the `exec.run` frame for `callNodeRequest`. -/
def callNodeExec (hub : Hub) (node : TerminalGate.ConnectedNode) (reqId : String)
    (argv : List String) (cwd : String) (timeoutMs : Nat := 15000) : IO (Option String) :=
  callNodeRequest hub node reqId
    (Json.stringify (.obj [
      ("type", .str "exec.run"), ("reqId", .str reqId),
      ("argv", .arr (argv.map Json.Value.str)), ("cwd", .str cwd)]))
    timeoutMs

end Rc.LiveBridge
