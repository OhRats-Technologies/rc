import Rc.FFI
import Rc.RealFFI
import Rc.Core
import Rc.Json
import Rc.WsRelay
import Rc.Domain
import Rc.ServerRoutes

/-!
# Rc.LiveBridge: Concurrent SSE `/api/v1/events`, Node WebSocket transport, and Interactive PTY Terminal Bridge
-/
namespace Rc.LiveBridge

structure Hub where
  sseClients : IO.Ref (List UInt32)
  nodeConns : IO.Ref (List (String × UInt32))
  termClients : IO.Ref (List (String × UInt32))

def Hub.init : IO Hub := do
  pure ⟨← IO.mkRef [], ← IO.mkRef [], ← IO.mkRef []⟩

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

partial def nodeLoop (hub : Hub) (devId : String) (fd : UInt32) : IO Unit := do
  match ← RealFFI.pollFd fd 30000 with
  | some true =>
      match ← RealFFI.socketRead fd 65536 with
      | none => pure ()
      | some bs =>
          if bs.size == 0 then pure ()
          else match WsRelay.decodeFrame bs with
          | none => pure ()
          | some (f, _) =>
              match f.opcode with
              | .close => let _ ← RealFFI.socketWrite fd (WsRelay.encodeFrame .close ByteArray.empty)
              | .ping =>
                  let _ ← RealFFI.socketWrite fd (WsRelay.encodeFrame .pong f.payload)
                  nodeLoop hub devId fd
              | _ =>
                  let frame := WsRelay.encodeFrame .text f.payload
                  for (tid, cfd) in ← hub.termClients.get do
                    if tid == devId then let _ ← RealFFI.socketWrite cfd frame
                  nodeLoop hub devId fd
  | _ =>
      let ok ← RealFFI.socketWrite fd (WsRelay.encodeFrame .ping ByteArray.empty)
      if ok then nodeLoop hub devId fd else pure ()

def handleNodeConnect (hub : Hub) (stRef : IO.Ref ServerRoutes.FullState)
    (devId : String) (fd : UInt32) : IO Unit := do
  stRef.modify fun s => { s with domain := Domain.setDeviceOnline s.domain devId true }
  hub.nodeConns.modify fun xs => (devId, fd) :: xs.filter fun p => p.1 != devId
  broadcastSse hub "device.online" (Json.stringify (.obj [("deviceId", .str devId)]))
  try nodeLoop hub devId fd finally
    hub.nodeConns.modify (·.filter fun p => p.2 != fd)
    stRef.modify fun s => { s with domain := Domain.setDeviceOnline s.domain devId false }
    broadcastSse hub "device.offline" (Json.stringify (.obj [("deviceId", .str devId)]))

def handleWsPtyInput (fd ptyFd : UInt32) (bs : ByteArray) : IO Bool := do
  if bs.size == 0 then return false
  match WsRelay.decodeFrame bs with
  | none => pure true
  | some (f, _) =>
      match f.opcode with
      | .close => pure false
      | .ping => let _ ← RealFFI.socketWrite fd (WsRelay.encodeFrame .pong f.payload); pure true
      | _ =>
          let txt := (String.fromUTF8? f.payload).getD ""
          match Json.parse txt with
          | some j =>
              if (Json.getStr j "type") == some "resize" then
                let c := (Json.getNat j "cols").getD 80
                let r := (Json.getNat j "rows").getD 24
                let _ ← RealFFI.ptyResize ptyFd c.toUInt32 r.toUInt32
              else if let some d := Json.getStr j "data" then
                let _ ← RealFFI.socketWrite ptyFd d.toUTF8
          | none => let _ ← RealFFI.socketWrite ptyFd f.payload
          pure true

partial def ptyLoop (fd ptyFd : UInt32) : IO Unit := do
  let mut keep := true
  match ← RealFFI.pollFd ptyFd 15 with
  | some true =>
      match ← RealFFI.socketRead ptyFd 16384 with
      | none => keep := false
      | some outBs =>
          if outBs.size == 0 then keep := false
          else keep ← RealFFI.socketWrite fd (WsRelay.encodeFrame .text outBs)
  | _ => pure ()
  if keep then
    match ← RealFFI.pollFd fd 15 with
    | some true =>
        match ← RealFFI.socketRead fd 16384 with
        | none => keep := false
        | some inBs => keep ← handleWsPtyInput fd ptyFd inBs
    | _ => pure ()
  if keep then ptyLoop fd ptyFd

def runLocalPtyWs (fd : UInt32) : IO Unit := do
  let shell := (← IO.getEnv "SHELL").getD "/bin/sh"
  match ← RealFFI.osSpawnPty #[shell] "" #["TERM=xterm-256color"] 80 24 with
  | none => let _ ← sendWsText fd "Failed to spawn PTY\r\n"
  | some pid =>
      match ← RealFFI.osPtyFd pid with
      | none => let _ ← RealFFI.killGroup pid 9
      | some ptyFd =>
          try ptyLoop fd ptyFd finally
            let _ ← RealFFI.killGroup pid 15
            let _ ← RealFFI.processWait pid
            let _ ← RealFFI.fdClose ptyFd

partial def termLoop (fd nodeFd : UInt32) : IO Unit := do
  match ← RealFFI.pollFd fd 30000 with
  | some true =>
      match ← RealFFI.socketRead fd 16384 with
      | none => pure ()
      | some bs =>
          if bs.size == 0 then pure ()
          else match WsRelay.decodeFrame bs with
          | none => pure ()
          | some (f, _) =>
              match f.opcode with
              | .close => pure ()
              | .ping =>
                  let _ ← RealFFI.socketWrite fd (WsRelay.encodeFrame .pong f.payload)
                  termLoop fd nodeFd
              | _ =>
                  let ok ← RealFFI.socketWrite nodeFd (WsRelay.encodeFrame .text f.payload)
                  if ok then termLoop fd nodeFd
  | _ =>
      let ok ← RealFFI.socketWrite fd (WsRelay.encodeFrame .ping ByteArray.empty)
      if ok then termLoop fd nodeFd

def handleTerminalWs (hub : Hub) (devId : String) (fd : UInt32) : IO Unit := do
  match (← hub.nodeConns.get).find? fun p => p.1 == devId with
  | none => runLocalPtyWs fd
  | some (_, nodeFd) =>
      hub.termClients.modify ((devId, fd) :: ·)
      let _ ← sendWsText nodeFd "{\"type\":\"term.open\"}"
      try termLoop fd nodeFd finally
        hub.termClients.modify (·.filter fun p => p.2 != fd)

end Rc.LiveBridge
