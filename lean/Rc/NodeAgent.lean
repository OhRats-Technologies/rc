import Rc.FFI
import Rc.RealFFI
import Rc.Core
import Rc.Json
import Rc.WebAuthn
import Rc.HttpClient
import Rc.WsRelay
import Rc.Enrollment
import Rc.NodeClient
import Rc.Auth
import Rc.Permit
import Rc.LiveMcp
import Rc.NodeLockStore
import Rc.NodeFrames
import Rc.Version
import Rc.NonceStore

/-!
# Rc.NodeAgent: Multi-uplink Ed25519-authenticated TLS/WS Node agent (`rc run`)

Transport + supervision only; verified frame handling lives in `Rc.NodeFrames`.
-/
namespace Rc.NodeAgent

open Rc.NodeFrames

def hexDecode (s : String) : Option ByteArray := GrantWire.hexDecode s

def clockSkewMs : IO Nat := do
  match ← IO.getEnv "RC_CLOCK_SKEW_MS" with
  | some s =>
      let ds := s.toList.filter (fun c => '0' ≤ c && c ≤ '9')
      if ds.isEmpty then pure 60000
      else pure (ds.foldl (fun acc c => acc * 10 + (c.toNat - '0'.toNat)) 0)
  | none => pure 60000

def popHeaders (e : Enrollment.Entry) : IO String := do
  match hexDecode e.privKeyHex with
  | some seed =>
      if seed.size == 32 then
        let ts ← FFI.nowMs
        let nonce := hexEncode (← FFI.freshBytes 16)
        let path := s!"/api/v1/node/connect/{e.deviceId}"
        let msg := Auth.apiPopPayload "GET" path ⟨ts⟩ nonce ByteArray.empty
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

private def headerVal (hdr name : String) : Option String :=
  (hdr.splitOn "\r\n").findSome? fun line =>
    match line.splitOn ":" with
    | k :: vs => if Http.asciiLower (Http.trimWs k) == name then some (Http.trimWs (String.intercalate ":" vs)) else none
    | _ => none

/-- A 410 is honored only with a valid tombstone signature from the pinned server key. -/
def tombstoneSigOk (e : Enrollment.Entry) (hdr : String) : Bool :=
  match hexDecode e.serverPubkeyHex, (headerVal hdr "x-rc-tombstone-sig").bind hexDecode with
  | some pk, some sig =>
      pk.size = 32 && FFI.ed25519Verify pk (Permit.tombstoneBytes e.deviceId) sig
  | _, _ => false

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
            s!"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\nUser-Agent: rc-lean\r\n" ++
            s!"X-RC-Version: {Version.rcVersion}\r\n\r\n"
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
                let _ ← RealFFI.tlsClose h
                if tombstoneSigOk e hdr then pure (.error "revoked")
                else pure (.error "revoked_unverified_410_ignored")
              else
                let _ ← RealFFI.tlsClose h; pure (.error s!"upgrade rejected: {statusLine}")

partial def drainFrames (ctx : NodeFrames.NodeCtx) (tx : NodePty.TxQueue)
    (h : UInt32) (buf : ByteArray) : IO (Bool × ByteArray) := do
  if WsRelay.frameBufferTooLarge buf then
    let _ ← sendMasked h .close ByteArray.empty
    pure (false, ByteArray.empty)
  else match WsRelay.decodeFrame buf with
  | none => pure (true, buf)
  | some (f, rem) =>
      match f.opcode with
      | .close => let _ ← sendMasked h .close ByteArray.empty; pure (false, ByteArray.empty)
      | .ping =>
          let ok ← sendMasked h .pong f.payload
          if !ok then pure (false, ByteArray.empty) else drainFrames ctx tx h rem
      | .pong => drainFrames ctx tx h rem
      | .text | .binary =>
          NodeFrames.handleTextMsg ctx tx ((String.fromUTF8? f.payload).getD "")
          drainFrames ctx tx h rem
      | _ => drainFrames ctx tx h rem

private def flushTx (tx : NodePty.TxQueue) (h : UInt32) : IO Bool := do
  let pending ← tx.drain
  for bs in pending do
    if !(← sendMasked h .text bs) then return false
  pure true

partial def bridgeLoop (ctx : NodeFrames.NodeCtx) (tx : NodePty.TxQueue)
    (h : UInt32) (buf : ByteArray) (lastRxMs : Nat) (pingSentAt : Option Nat) : IO String := do
  let ptyRef := ctx.2.2.2.1
  if !(← flushTx tx h) then return "tx_flush_failed"
  let (alive, buf) ← drainFrames ctx tx h buf
  if !alive then return "ws_closed_or_oversize"
  if !(← flushTx tx h) then return "tx_flush_failed"
  if let some p ← ptyRef.get then
    match ← RealFFI.pollFd p.fd 10 with
    | some true =>
        match ← RealFFI.socketRead p.fd 16384 with
        | some bs =>
            if bs.size == 0 then closePty p; ptyRef.set none
            else if !(← sendMasked h .text bs) then return "pty_tx_failed"
        | none => closePty p; ptyRef.set none
    | _ => pure ()
  let queued := !(← tx.frames.get).isEmpty
  let busy := (← tx.inFlight.get) > 0 || (← ptyRef.get).isSome
  let pollMs : UInt32 := if queued then 0 else if busy then 10 else 250
  match ← RealFFI.tlsPoll h pollMs with
  | none => return "tls_poll_error"
  | some false =>
      let now ← FFI.nowMs
      match pingSentAt with
      | some t =>
          if now - t ≥ 15000 then return "ping_timeout"
          else bridgeLoop ctx tx h buf lastRxMs pingSentAt
      | none =>
          if now - lastRxMs ≥ 20000 then
            if !(← sendMasked h .ping ByteArray.empty) then return "ping_write_failed"
            else bridgeLoop ctx tx h buf lastRxMs (some now)
          else bridgeLoop ctx tx h buf lastRxMs none
  | some true =>
      match ← RealFFI.tlsRead h 32768 with
      | none => return "tls_read_error"
      | some bs =>
          if bs.size == 0 then return "tls_eof"
          else
            let now ← FFI.nowMs
            bridgeLoop ctx tx h (buf ++ bs) now none

partial def runLoop (e : Enrollment.Entry) (revokedFlag : IO.Ref Bool)
    (env : LiveMcp.ProcEnv) (lockRef : LockRef) (nonceRef : IO.Ref NonceStore.Registry) : IO Unit := do
  IO.println s!"rc-node [{e.name}/{e.deviceId}] @{← FFI.nowMs}: connecting to {e.url}"
  match ← connectWs e with
  | .error "revoked" =>
      IO.eprintln s!"rc-node [{e.name}/{e.deviceId}] @{← FFI.nowMs}: revoked (410 Gone, signed tombstone); removing uplink"
      revokedFlag.set true
  | .error err =>
      IO.eprintln s!"rc-node [{e.name}/{e.deviceId}] @{← FFI.nowMs}: {err}; retrying in 3s"
      IO.sleep 3000; runLoop e revokedFlag env lockRef nonceRef
  | .ok (h, leftover) =>
      let initMs ← FFI.nowMs
      IO.println s!"rc-node [{e.name}/{e.deviceId}] @{initMs}: online"
      let ptyRef ← IO.mkRef (none : Option ActivePty)
      let ptyGrantRef : NodeFrames.PtyGrantRef ← IO.mkRef none
      let clk : Permit.ClockPolicy := ⟨⟨← clockSkewMs⟩⟩
      let ctx := (e, env, lockRef, ptyRef, ptyGrantRef, clk, nonceRef)
      let tx ← NodePty.TxQueue.init
      let reason ← try bridgeLoop ctx tx h leftover initMs none finally
        if let some p ← ptyRef.get then closePty p
        let _ ← RealFFI.tlsClose h
      IO.eprintln s!"rc-node [{e.name}/{e.deviceId}] @{← FFI.nowMs}: disconnected ({reason}); reconnecting in 3s"
      IO.sleep 3000; runLoop e revokedFlag env lockRef nonceRef

partial def runAll (es : List Enrollment.Entry) : IO UInt32 := do
  let mut items : List (Enrollment.Entry × IO.Ref Bool × IO.Ref Bool × Task (Except IO.Error Unit)) := []
  for e in es do
    let revFlag ← IO.mkRef false
    let handledFlag ← IO.mkRef false
    let env ← mkProcEnv
    let lockRef : LockRef ← IO.mkRef none
    let nonceRef ← IO.mkRef ([] : NonceStore.Registry)
    match NodeLockStore.lockPath (← Enrollment.configDir) e.deviceId with
    | some path =>
        match ← NodeLockStore.loadLock path with
        | some loaded => lockRef.set (some loaded)
        | none => pure ()
    | none => pure ()
    let t ← IO.asTask (prio := .dedicated) (runLoop e revFlag env lockRef nonceRef)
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
