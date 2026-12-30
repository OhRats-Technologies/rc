import Rc.FFI
import Rc.RealFFI
import Rc.Core
import Rc.Json
import Rc.WebAuthn
import Rc.HttpClient
import Rc.WsRelay
import Rc.NodeClient

/-!
# Rc.NodeAgent: Outbound TLS/WebSocket Node agent (`rc run` / background service)

Connects an enrolled computer to its control-plane server over RFC 6455
WebSocket (`/api/v1/node/connect/:deviceId`), keeping the device online and
bridging remote terminal sessions to a local OS PTY. Tears down active PTYs
on disconnect and clears local enrollment on HTTP 410 revocation.
-/
namespace Rc.NodeAgent

structure Enrollment where
  url : String
  deviceId : String
  name : String

def loadEnrollment : IO (Option Enrollment) := do
  let p := (← NodeClient.configDir) ++ "/enrollment.json"
  try
    let raw ← IO.FS.readFile p
    match Json.parse raw with
    | some j =>
        match Json.getStr j "url", Json.getStr j "deviceId" with
        | some u, some id =>
            if u.isEmpty || id.isEmpty then pure none
            else pure (some ⟨u, id, (Json.getStr j "name").getD id⟩)
        | _, _ => pure none
    | none => pure none
  catch _ => pure none

def sendMasked (h : UInt32) (op : WsRelay.WsOpcode) (payload : ByteArray) : IO Bool := do
  let mask ← FFI.freshBytes 4
  RealFFI.tlsWrite h (WsRelay.encodeClientFrame op payload mask)

def readHttpHeader (h : UInt32) : IO (Option (String × ByteArray)) := do
  let rec go (buf : ByteArray) (fuel : Nat) : IO (Option (String × ByteArray)) := do
    match fuel with
    | 0 => pure none
    | k + 1 =>
        match HttpClient.findHdrEnd buf with
        | some idx =>
            let hdr := (String.fromUTF8? (buf.extract 0 idx)).getD ""
            pure (some (hdr, buf.extract (idx + 4) buf.size))
        | none =>
            match ← RealFFI.tlsPoll h 10000 with
            | some true =>
                match ← RealFFI.tlsRead h 4096 with
                | some chunk => if chunk.size == 0 then pure none else go (buf ++ chunk) k
                | none => pure none
            | _ => pure none
  go ByteArray.empty 32

def connectWs (e : Enrollment) : IO (Except String (UInt32 × ByteArray)) := do
  match HttpClient.parseUrl e.url with
  | none => pure (.error s!"invalid URL: {e.url}")
  | some u =>
      match ← RealFFI.tlsConnect u.host u.port.toUInt32 u.useTls with
      | none => pure (.error s!"connect failed: {u.host}:{u.port}")
      | some h =>
          let key := WebAuthn.encodeBase64Std (← FFI.freshBytes 16)
          let hostHdr := if (u.useTls && u.port == 443) || (!u.useTls && u.port == 80) then u.host else s!"{u.host}:{u.port}"
          let req :=
            s!"GET /api/v1/node/connect/{e.deviceId} HTTP/1.1\r\n" ++
            s!"Host: {hostHdr}\r\n" ++
            "Upgrade: websocket\r\n" ++
            "Connection: Upgrade\r\n" ++
            s!"Sec-WebSocket-Key: {key}\r\n" ++
            "Sec-WebSocket-Version: 13\r\n" ++
            "User-Agent: rc-lean\r\n\r\n"
          if !(← RealFFI.tlsWrite h req.toUTF8) then
            let _ ← RealFFI.tlsClose h
            return .error "handshake write failed"
          match ← readHttpHeader h with
          | none =>
              let _ ← RealFFI.tlsClose h
              pure (.error "handshake read failed")
          | some (hdr, rest) =>
              let lines := hdr.splitOn "\r\n"
              let statusLine := lines.headD ""
              if (statusLine.splitOn " 101 ").length ≥ 2 then
                let expected := WsRelay.wsAccept key
                let acceptOk := lines.tail.any fun l =>
                  match l.splitOn ":" with
                  | k :: vs => Http.asciiLower (Http.trimWs k) == "sec-websocket-accept" &&
                               Http.trimWs (String.intercalate ":" vs) == expected
                  | _ => false
                if acceptOk then pure (.ok (h, rest))
                else
                  let _ ← RealFFI.tlsClose h
                  pure (.error "invalid Sec-WebSocket-Accept")
              else if (statusLine.splitOn " 410 ").length ≥ 2 then
                let _ ← RealFFI.tlsClose h
                pure (.error "revoked")
              else
                let _ ← RealFFI.tlsClose h
                pure (.error s!"upgrade rejected: {statusLine}")

structure ActivePty where
  pid : UInt32
  fd : UInt32

def closePty (p : ActivePty) : IO Unit := do
  let _ ← RealFFI.killGroup p.pid 9
  let _ ← RealFFI.processWait p.pid

def spawnShellPty : IO (Option ActivePty) := do
  let shell := (← IO.getEnv "SHELL").getD "/bin/sh"
  let sh := if shell.isEmpty then "/bin/sh" else shell
  match ← RealFFI.osSpawnPty #[sh] "" #["TERM=xterm-256color"] 80 24 with
  | none => pure none
  | some pid =>
      match ← RealFFI.osPtyFd pid with
      | none =>
          let _ ← RealFFI.killGroup pid 9
          let _ ← RealFFI.processWait pid
          pure none
      | some fd => pure (some ⟨pid, fd⟩)

def ensurePty (ptyRef : IO.Ref (Option ActivePty)) : IO (Option ActivePty) := do
  match ← ptyRef.get with
  | some p => pure (some p)
  | none =>
      let p? ← spawnShellPty
      ptyRef.set p?
      pure p?

def handleTextMsg (ptyRef : IO.Ref (Option ActivePty)) (txt : String) : IO Unit := do
  match Json.parse txt with
  | none => pure ()
  | some j =>
      match (Json.getStr j "type").getD "" with
      | "term.open" =>
          let _ ← ensurePty ptyRef
      | "term.close" =>
          if let some p ← ptyRef.get then
            closePty p
            ptyRef.set none
      | "input" =>
          let data := (Json.getStr j "data").getD ""
          if !data.isEmpty then
            if let some p ← ensurePty ptyRef then
              let _ ← RealFFI.socketWrite p.fd data.toUTF8
      | "resize" =>
          if let some p ← ptyRef.get then
            let cols := (Json.getNat j "cols").getD 80
            let rows := (Json.getNat j "rows").getD 24
            if cols > 0 && rows > 0 then
              let _ ← RealFFI.ptyResize p.pid cols.toUInt32 rows.toUInt32
      | _ => pure ()

/-- Drain all complete WebSocket frames from `buf`. Returns `(keepAlive, remainingBuf)`. -/
partial def drainFrames (h : UInt32) (ptyRef : IO.Ref (Option ActivePty))
    (buf : ByteArray) : IO (Bool × ByteArray) := do
  match WsRelay.decodeFrame buf with
  | none => pure (true, buf)
  | some (f, rem) =>
      match f.opcode with
      | .close =>
          let _ ← sendMasked h .close ByteArray.empty
          pure (false, ByteArray.empty)
      | .ping =>
          let ok ← sendMasked h .pong f.payload
          if !ok then pure (false, ByteArray.empty) else drainFrames h ptyRef rem
      | .pong => drainFrames h ptyRef rem
      | .text | .binary =>
          handleTextMsg ptyRef ((String.fromUTF8? f.payload).getD "")
          drainFrames h ptyRef rem
      | _ => drainFrames h ptyRef rem

partial def bridgeLoop (h : UInt32) (ptyRef : IO.Ref (Option ActivePty))
    (buf : ByteArray) : IO Unit := do
  let (alive, buf) ← drainFrames h ptyRef buf
  if !alive then return
  if let some p ← ptyRef.get then
    match ← RealFFI.pollFd p.fd 20 with
    | some true =>
        match ← RealFFI.socketRead p.fd 16384 with
        | some bs =>
            if bs.size == 0 then
              closePty p; ptyRef.set none
            else
              let ok ← sendMasked h .text bs
              if !ok then return
        | none => closePty p; ptyRef.set none
    | _ => pure ()
  let pollMs : UInt32 := if (← ptyRef.get).isSome then 20 else 250
  match ← RealFFI.tlsPoll h pollMs with
  | none => return
  | some false => bridgeLoop h ptyRef buf
  | some true =>
      match ← RealFFI.tlsRead h 32768 with
      | none => return
      | some bs =>
          if bs.size == 0 then return
          else bridgeLoop h ptyRef (buf ++ bs)

partial def runLoop (e : Enrollment) : IO UInt32 := do
  IO.println s!"rc-node: connecting {e.name} ({e.deviceId}) to {e.url}"
  match ← connectWs e with
  | .error "revoked" =>
      IO.eprintln "rc-node: device revoked (410 Gone); clearing local enrollment"
      try IO.FS.removeFile ((← NodeClient.configDir) ++ "/enrollment.json") catch _ => pure ()
      pure 0
  | .error err =>
      IO.eprintln s!"rc-node: {err}; retrying in 3s"
      IO.sleep 3000
      runLoop e
  | .ok (h, leftover) =>
      IO.println s!"rc-node: online ({e.deviceId})"
      let ptyRef ← IO.mkRef (none : Option ActivePty)
      try bridgeLoop h ptyRef leftover finally
        if let some p ← ptyRef.get then closePty p
        let _ ← RealFFI.tlsClose h
      IO.eprintln "rc-node: disconnected; reconnecting in 3s"
      IO.sleep 3000
      runLoop e

end Rc.NodeAgent
