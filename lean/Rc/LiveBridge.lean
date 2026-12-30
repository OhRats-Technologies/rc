import Rc.FFI
import Rc.RealFFI
import Rc.Core
import Rc.Json
import Rc.WsRelay
import Rc.Domain
import Rc.ServerRoutes
import Rc.TerminalGate

/-!
# Rc.LiveBridge: Concurrent SSE `/api/v1/events`, Node WebSocket transport, PTY Terminal & Remote Exec RPC
-/
namespace Rc.LiveBridge

structure Hub where
  sseClients : IO.Ref (List UInt32)
  nodeConns : IO.Ref (List (String × UInt32))
  termClients : IO.Ref (List (String × UInt32))
  rpcWaiters : IO.Ref (List (String × IO.Ref (Option String)))

def Hub.init : IO Hub := do
  pure ⟨← IO.mkRef [], ← IO.mkRef [], ← IO.mkRef [], ← IO.mkRef []⟩

def broadcastSse (hub : Hub) (eventType jsonPayload : String) : IO Unit := do
  let msg := (s!"event: {eventType}\ndata: {jsonPayload}\n\n").toUTF8
  let fds ← hub.sseClients.get
  let mut alive : List UInt32 := []
  for fd in fds do
    let ok ← RealFFI.socketWrite fd msg
    if ok then alive := fd :: alive
  hub.sseClients.set alive

partial def sseLoop (fd : UInt32) : IO Unit := do
  match ← RealFFI.pollFd fd 15000 with
  | some true =>
      match ← RealFFI.socketRead fd 64 with
      | none => pure ()
      | some bs => if bs.size == 0 then pure () else sseLoop fd
  | _ =>
      let alive ← RealFFI.socketWrite fd ": ping\n\n".toUTF8
      if alive then sseLoop fd else pure ()

def serveSse (hub : Hub) (fd : UInt32) : IO Unit := do
  let hdr := "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-store\r\nConnection: keep-alive\r\n\r\n: connected\n\n"
  let ok ← RealFFI.socketWrite fd hdr.toUTF8
  if !ok then return
  hub.sseClients.modify (fd :: ·)
  try sseLoop fd finally
    hub.sseClients.modify (·.filter fun x => x != fd)

def sendWsText (fd : UInt32) (txt : String) : IO Bool :=
  RealFFI.socketWrite fd (WsRelay.encodeFrame .text txt.toUTF8)

def tryDeliverRpc (hub : Hub) (payload : ByteArray) : IO Bool := do
  match String.fromUTF8? payload >>= Json.parse with
  | some j =>
      if (Json.getStr j "type") == some "exec.result" then
        if let some rid := Json.getStr j "reqId" then
          let ws ← hub.rpcWaiters.get
          if let some (_, ref) := ws.find? fun p => p.1 == rid then
            ref.set (some ((String.fromUTF8? payload).getD ""))
          return true
      pure false
  | none => pure false

partial def dispatchNodeFrames (hub : Hub) (devId : String) (fd : UInt32) (bs : ByteArray) : IO (Bool × ByteArray) := do
  match WsRelay.decodeFrame bs with
  | none => pure (true, bs)
  | some (f, rem) =>
      match f.opcode with
      | .close =>
          let _ ← RealFFI.socketWrite fd (WsRelay.encodeFrame .close ByteArray.empty)
          pure (false, ByteArray.empty)
      | .ping =>
          let _ ← RealFFI.socketWrite fd (WsRelay.encodeFrame .pong f.payload)
          dispatchNodeFrames hub devId fd rem
      | .pong => dispatchNodeFrames hub devId fd rem
      | _ =>
          if !(← tryDeliverRpc hub f.payload) then
            let frame := WsRelay.encodeFrame .text f.payload
            for (tid, cfd) in ← hub.termClients.get do
              if tid == devId then let _ ← RealFFI.socketWrite cfd frame
          dispatchNodeFrames hub devId fd rem

partial def nodeLoop (hub : Hub) (devId : String) (fd : UInt32) (buf : ByteArray := ByteArray.empty) : IO Unit := do
  match ← RealFFI.pollFd fd 30000 with
  | some true =>
      match ← RealFFI.socketRead fd 65536 with
      | none => pure ()
      | some bs =>
          if bs.size == 0 then pure ()
          else
            let (alive, rem) ← dispatchNodeFrames hub devId fd (buf ++ bs)
            if alive then nodeLoop hub devId fd rem
  | _ =>
      let ok ← RealFFI.socketWrite fd (WsRelay.encodeFrame .ping ByteArray.empty)
      if ok then nodeLoop hub devId fd buf else pure ()

def onlineIds (hub : Hub) : IO (List String) := do
  pure ((← hub.nodeConns.get).map Prod.fst)

def handleNodeConnect (hub : Hub) (devId : String) (fd : UInt32) : IO Unit := do
  hub.nodeConns.modify fun xs => (devId, fd) :: xs.filter fun p => p.1 != devId
  broadcastSse hub "device.online" (Json.stringify (.obj [("deviceId", .str devId)]))
  try nodeLoop hub devId fd ByteArray.empty finally
    let wasActive ← hub.nodeConns.modifyGet fun xs =>
      let still := xs.any fun p => p.1 == devId && p.2 == fd
      (still, xs.filter fun p => p.2 != fd)
    if wasActive then
      broadcastSse hub "device.offline" (Json.stringify (.obj [("deviceId", .str devId)]))

partial def dispatchTermFrames (fd nodeFd : UInt32) (bs : ByteArray) : IO (Bool × ByteArray) := do
  match WsRelay.decodeFrame bs with
  | none => pure (true, bs)
  | some (f, rem) =>
      match f.opcode with
      | .close =>
          let _ ← RealFFI.socketWrite fd (WsRelay.encodeFrame .close ByteArray.empty)
          pure (false, ByteArray.empty)
      | .ping =>
          let _ ← RealFFI.socketWrite fd (WsRelay.encodeFrame .pong f.payload)
          dispatchTermFrames fd nodeFd rem
      | .pong => dispatchTermFrames fd nodeFd rem
      | _ =>
          let ok ← RealFFI.socketWrite nodeFd (WsRelay.encodeFrame .text f.payload)
          if !ok then pure (false, ByteArray.empty) else dispatchTermFrames fd nodeFd rem

partial def termLoop (fd nodeFd : UInt32) (buf : ByteArray := ByteArray.empty) : IO Unit := do
  match ← RealFFI.pollFd fd 30000 with
  | some true =>
      match ← RealFFI.socketRead fd 16384 with
      | none => pure ()
      | some bs =>
          if bs.size == 0 then pure ()
          else
            let (alive, rem) ← dispatchTermFrames fd nodeFd (buf ++ bs)
            if alive then termLoop fd nodeFd rem
  | _ =>
      let ok ← RealFFI.socketWrite fd (WsRelay.encodeFrame .ping ByteArray.empty)
      if ok then termLoop fd nodeFd buf

def presenceOf (hub : Hub) (devId : String) : IO TerminalGate.DevicePresence := do
  match (← hub.nodeConns.get).find? fun p => p.1 == devId with
  | none => pure .offline
  | some (_, nodeFd) => pure (.online nodeFd)

/-- Accepts ONLY a proof-carrying `TerminalGate.ConnectedNode` witness:
calling this for an offline device is a Lean compile-time type error. -/
def handleTerminalWs (hub : Hub) (node : TerminalGate.ConnectedNode) (fd : UInt32) : IO Unit := do
  hub.termClients.modify ((node.deviceId, fd) :: ·)
  let _ ← sendWsText node.nodeFd "{\"type\":\"term.open\"}"
  try termLoop fd node.nodeFd ByteArray.empty finally
    hub.termClients.modify (·.filter fun p => p.2 != fd)
    let _ ← sendWsText node.nodeFd "{\"type\":\"term.close\"}"

/-- Execute exact `argv` on a proof-carrying online `ConnectedNode` via WS RPC. -/
def callNodeExec (hub : Hub) (node : TerminalGate.ConnectedNode) (reqId : String)
    (argv : List String) (cwd : String) (timeoutMs : Nat := 15000) : IO (Option String) := do
  let resRef ← IO.mkRef (none : Option String)
  hub.rpcWaiters.modify ((reqId, resRef) :: ·)
  let req := Json.stringify (.obj [
    ("type", .str "exec.run"), ("reqId", .str reqId),
    ("argv", .arr (argv.map Json.Value.str)), ("cwd", .str cwd)])
  let ok ← sendWsText node.nodeFd req
  if !ok then
    hub.rpcWaiters.modify (·.filter fun p => p.1 != reqId)
    return none
  let steps := max 1 (timeoutMs / 25)
  let rec wait (n : Nat) : IO (Option String) := do
    match ← resRef.get with
    | some r => pure (some r)
    | none =>
        match n with
        | 0 => pure none
        | k + 1 => IO.sleep 25; wait k
  let out ← wait steps
  hub.rpcWaiters.modify (·.filter fun p => p.1 != reqId)
  pure out

end Rc.LiveBridge
