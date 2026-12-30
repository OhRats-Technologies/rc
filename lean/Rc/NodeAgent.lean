import Rc.FFI
import Rc.RealFFI
import Rc.Core
import Rc.Json
import Rc.WebAuthn
import Rc.HttpClient
import Rc.WsRelay
import Rc.Enrollment
import Rc.NodeClient

/-!
# Rc.NodeAgent: Multi-uplink Ed25519-authenticated TLS/WS Node agent (`rc run`)

Connects an enrolled computer simultaneously to every paired RC server/account
in `~/.config/rc/enrollment.json`, bridging interactive PTY terminals and
exact-argv remote commands, and removing only the revoked uplink on HTTP 410.
-/
namespace Rc.NodeAgent

def hexDecode (s : String) : Option ByteArray :=
  let cs := s.toList
  if cs.length % 2 != 0 then none
  else
    let rec go : List Char → List UInt8 → Option ByteArray
      | [], acc => some acc.reverse.toByteArray
      | a :: b :: rest, acc =>
          match Json.hexDigitVal a, Json.hexDigitVal b with
          | some x, some y => go rest ((x * 16 + y).toUInt8 :: acc)
          | _, _ => none
      | _, _ => none
    go cs []

def popHeaders (e : Enrollment.Entry) : IO String := do
  match hexDecode e.privKeyHex with
  | some seed =>
      if seed.size == 32 then
        let ts ← FFI.nowMs
        let nonce := hexEncode (← FFI.freshBytes 16)
        let path := s!"/api/v1/node/connect/{e.deviceId}"
        let bodyHash := hexEncode (FFI.sha256 ByteArray.empty)
        let msg := s!"GET\n{path}\n{ts}\n{nonce}\n{bodyHash}".toUTF8
        match FFI.ed25519Sign seed msg with
        | some sig =>
            return s!"X-RC-Timestamp: {ts}\r\nX-RC-Nonce: {nonce}\r\nX-RC-Signature: {hexEncode sig}\r\n"
        | none => return ""
      else return ""
  | none => return ""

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

def connectWs (e : Enrollment.Entry) : IO (Except String (UInt32 × ByteArray)) := do
  match HttpClient.parseUrl e.url with
  | none => pure (.error s!"invalid URL: {e.url}")
  | some u =>
      match ← RealFFI.tlsConnect u.host u.port.toUInt32 u.useTls with
      | none => pure (.error s!"connect failed: {u.host}:{u.port}")
      | some h =>
          let key := WebAuthn.encodeBase64Std (← FFI.freshBytes 16)
          let hostHdr := if (u.useTls && u.port == 443) || (!u.useTls && u.port == 80) then u.host else s!"{u.host}:{u.port}"
          let authHdrs ← popHeaders e
          let req :=
            s!"GET /api/v1/node/connect/{e.deviceId} HTTP/1.1\r\n" ++
            s!"Host: {hostHdr}\r\n" ++ authHdrs ++
            "Upgrade: websocket\r\nConnection: Upgrade\r\n" ++
            s!"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\nUser-Agent: rc-lean\r\n\r\n"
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
                else let _ ← RealFFI.tlsClose h; pure (.error "invalid Sec-WebSocket-Accept")
              else if (statusLine.splitOn " 410 ").length ≥ 2 then
                let _ ← RealFFI.tlsClose h; pure (.error "revoked")
              else
                let _ ← RealFFI.tlsClose h; pure (.error s!"upgrade rejected: {statusLine}")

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
      | none => let _ ← RealFFI.killGroup pid 9; let _ ← RealFFI.processWait pid; pure none
      | some fd => pure (some ⟨pid, fd⟩)

def ensurePty (ptyRef : IO.Ref (Option ActivePty)) : IO (Option ActivePty) := do
  match ← ptyRef.get with
  | some p => pure (some p)
  | none => let p? ← spawnShellPty; ptyRef.set p?; pure p?

def runExactArgv (argv : List String) (cwd : String) : IO (Int × String) := do
  if argv.isEmpty then return (-1, "")
  match ← RealFFI.osSpawn argv.toArray cwd #[] with
  | none => pure (-1, "spawn_failed")
  | some pid =>
      let mut out := ByteArray.empty
      if let some fd ← RealFFI.osStdoutFd pid then
        let rec drain (n : Nat) (acc : ByteArray) : IO ByteArray := do
          match n with
          | 0 => pure acc
          | k + 1 =>
              match ← RealFFI.pollFd fd 10000 with
              | some true =>
                  match ← RealFFI.socketRead fd 16384 with
                  | some bs => if bs.size == 0 then pure acc else drain k (acc ++ bs)
                  | none => pure acc
              | _ => pure acc
        out ← drain 256 ByteArray.empty
      let code := (← RealFFI.processWait pid).map (fun c => (c.toInt : Int)) |>.getD (-1)
      pure (code, (String.fromUTF8? out).getD "")

def handleTextMsg (h : UInt32) (ptyRef : IO.Ref (Option ActivePty)) (txt : String) : IO Unit := do
  match Json.parse txt with
  | none => pure ()
  | some j =>
      match (Json.getStr j "type").getD "" with
      | "term.open" => let _ ← ensurePty ptyRef
      | "term.close" =>
          if let some p ← ptyRef.get then closePty p; ptyRef.set none
      | "input" =>
          let data := (Json.getStr j "data").getD ""
          if !data.isEmpty then
            if let some p ← ensurePty ptyRef then let _ ← RealFFI.socketWrite p.fd data.toUTF8
      | "resize" =>
          if let some p ← ptyRef.get then
            let cols := (Json.getNat j "cols").getD 80
            let rows := (Json.getNat j "rows").getD 24
            if cols > 0 && rows > 0 then let _ ← RealFFI.ptyResize p.pid cols.toUInt32 rows.toUInt32
      | "exec.run" =>
          let reqId := (Json.getStr j "reqId").getD ""
          let argv := Json.getStrs j "argv"
          let cwd := (Json.getStr j "cwd").getD ""
          let (code, stdout) ← runExactArgv argv cwd
          let resp := Json.stringify (.obj [
            ("type", .str "exec.result"), ("reqId", .str reqId),
            ("exitCode", .num code), ("stdout", .str stdout)])
          let _ ← sendMasked h .text resp.toUTF8
      | _ => pure ()

partial def drainFrames (h : UInt32) (ptyRef : IO.Ref (Option ActivePty))
    (buf : ByteArray) : IO (Bool × ByteArray) := do
  match WsRelay.decodeFrame buf with
  | none => pure (true, buf)
  | some (f, rem) =>
      match f.opcode with
      | .close => let _ ← sendMasked h .close ByteArray.empty; pure (false, ByteArray.empty)
      | .ping =>
          let ok ← sendMasked h .pong f.payload
          if !ok then pure (false, ByteArray.empty) else drainFrames h ptyRef rem
      | .pong => drainFrames h ptyRef rem
      | .text | .binary =>
          handleTextMsg h ptyRef ((String.fromUTF8? f.payload).getD "")
          drainFrames h ptyRef rem
      | _ => drainFrames h ptyRef rem

partial def bridgeLoop (h : UInt32) (ptyRef : IO.Ref (Option ActivePty)) (buf : ByteArray) : IO Unit := do
  let (alive, buf) ← drainFrames h ptyRef buf
  if !alive then return
  if let some p ← ptyRef.get then
    match ← RealFFI.pollFd p.fd 20 with
    | some true =>
        match ← RealFFI.socketRead p.fd 16384 with
        | some bs =>
            if bs.size == 0 then closePty p; ptyRef.set none
            else if !(← sendMasked h .text bs) then return
        | none => closePty p; ptyRef.set none
    | _ => pure ()
  let pollMs : UInt32 := if (← ptyRef.get).isSome then 20 else 250
  match ← RealFFI.tlsPoll h pollMs with
  | none => return
  | some false => bridgeLoop h ptyRef buf
  | some true =>
      match ← RealFFI.tlsRead h 32768 with
      | none => return
      | some bs => if bs.size == 0 then return else bridgeLoop h ptyRef (buf ++ bs)

partial def runLoop (e : Enrollment.Entry) (revokedFlag : IO.Ref Bool) : IO Unit := do
  IO.println s!"rc-node [{e.name}/{e.deviceId}]: connecting to {e.url}"
  match ← connectWs e with
  | .error "revoked" =>
      IO.eprintln s!"rc-node [{e.name}/{e.deviceId}]: revoked (410 Gone); removing uplink"
      revokedFlag.set true
  | .error err =>
      IO.eprintln s!"rc-node [{e.name}/{e.deviceId}]: {err}; retrying in 3s"
      IO.sleep 3000; runLoop e revokedFlag
  | .ok (h, leftover) =>
      IO.println s!"rc-node [{e.name}/{e.deviceId}]: online"
      let ptyRef ← IO.mkRef (none : Option ActivePty)
      try bridgeLoop h ptyRef leftover finally
        if let some p ← ptyRef.get then closePty p
        let _ ← RealFFI.tlsClose h
      IO.eprintln s!"rc-node [{e.name}/{e.deviceId}]: disconnected; reconnecting in 3s"
      IO.sleep 3000; runLoop e revokedFlag

/-- Run one concurrent dedicated task per enrolled server/account uplink.
Each task owns its own single-writer `revokedFlag` so the supervisor thread
processes 410 revocations serially with zero shared-ref write races. -/
partial def runAll (es : List Enrollment.Entry) : IO UInt32 := do
  let mut items : List (Enrollment.Entry × IO.Ref Bool × IO.Ref Bool × Task (Except IO.Error Unit)) := []
  for e in es do
    let revFlag ← IO.mkRef false
    let handledFlag ← IO.mkRef false
    let t ← IO.asTask (prio := .dedicated) (runLoop e revFlag)
    items := (e, revFlag, handledFlag, t) :: items
  let rec supervise : IO UInt32 := do
    let mut anyAlive := false
    for (e, revFlag, handledFlag, t) in items do
      if (← revFlag.get) && !(← handledFlag.get) then
        let _ ← Enrollment.remove e.url e.deviceId
        handledFlag.set true
      if !(← IO.hasFinished t) then anyAlive := true
    if !anyAlive then pure 0
    else
      IO.sleep 250
      supervise
  supervise

end Rc.NodeAgent
