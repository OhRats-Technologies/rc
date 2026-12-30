import Rc.FFI
import Rc.RealFFI
import Rc.Core
import Rc.Http
import Rc.WebAuthn

/-!
# Rc.WsRelay: RFC 6455 WebSocket handshake, framing, and control-pipe relay

Architectural protocol constant: RFC 6455 §1.3 GUID
`258EAFA5-E914-47DA-95CA-C5AB0DC85B11`.
-/
namespace Rc.WsRelay

def wsGuid : String := "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

def wsAccept (clientKey : String) : String :=
  WebAuthn.encodeBase64Std (FFI.sha1 (clientKey ++ wsGuid).toUTF8)

def upgradeResponse (req : Http.Request) : Option ByteArray :=
  match Http.getHeader req "sec-websocket-key" with
  | none => none
  | some k =>
      if k.isEmpty then none
      else
        let acc := wsAccept k
        let resp :=
          "HTTP/1.1 101 Switching Protocols\r\n" ++
          "Upgrade: websocket\r\n" ++
          "Connection: Upgrade\r\n" ++
          "Sec-WebSocket-Accept: " ++ acc ++ "\r\n\r\n"
        some resp.toUTF8

inductive WsOpcode where
  | text | binary | close | ping | pong | other (n : Nat)
deriving DecidableEq, Repr

def opcodeOf : Nat → WsOpcode
  | 1 => .text | 2 => .binary | 8 => .close | 9 => .ping | 10 => .pong | n => .other n

def opcodeByte : WsOpcode → UInt8
  | .text => 0x81 | .binary => 0x82 | .close => 0x88 | .ping => 0x89 | .pong => 0x8A
  | .other n => (0x80 ||| (n % 16)).toUInt8

structure WsFrame where
  opcode : WsOpcode
  payload : ByteArray
deriving DecidableEq

/-- Decode one RFC 6455 frame from `bs` (handles unmasked and client-masked frames). -/
def decodeFrame (bs : ByteArray) : Option (WsFrame × ByteArray) :=
  if bs.size < 2 then none
  else
    let b0 := (bs.data.getD 0 0).toNat
    let b1 := (bs.data.getD 1 0).toNat
    let op := opcodeOf (b0 % 16)
    let masked := b1 ≥ 128
    let len0 := b1 % 128
    let (plen, off) :=
      if len0 < 126 then (len0, 2)
      else if len0 = 126 && bs.size ≥ 4 then
        ((bs.data.getD 2 0).toNat * 256 + (bs.data.getD 3 0).toNat, 4)
      else if len0 = 127 && bs.size ≥ 10 then
        let hi := (bs.data.getD 6 0).toNat * 16777216 + (bs.data.getD 7 0).toNat * 65536
        let lo := (bs.data.getD 8 0).toNat * 256 + (bs.data.getD 9 0).toNat
        (hi + lo, 10)
      else (0, bs.size + 1)
    let maskLen := if masked then 4 else 0
    if off + maskLen + plen > bs.size then none
    else
      let raw := bs.extract (off + maskLen) (off + maskLen + plen)
      let payload :=
        if !masked then raw
        else
          let m0 := bs.data.getD off 0
          let m1 := bs.data.getD (off + 1) 0
          let m2 := bs.data.getD (off + 2) 0
          let m3 := bs.data.getD (off + 3) 0
          let arr := (List.range plen).map fun i =>
            let maskByte := match i % 4 with | 0 => m0 | 1 => m1 | 2 => m2 | _ => m3
            raw.data.getD i 0 ^^^ maskByte
          arr.toByteArray
      some (⟨op, payload⟩, bs.extract (off + maskLen + plen) bs.size)

/-- Encode one server-to-client unmasked RFC 6455 frame. -/
def encodeFrame (op : WsOpcode) (payload : ByteArray) : ByteArray :=
  let head : ByteArray :=
    if payload.size < 126 then
      ByteArray.mk #[opcodeByte op, payload.size.toUInt8]
    else
      ByteArray.mk #[opcodeByte op, 126, (payload.size / 256).toUInt8, (payload.size % 256).toUInt8]
  head ++ payload

/-- Encode one client-to-server masked RFC 6455 frame (`MASK = 1`, 4-byte masking key). -/
def encodeClientFrame (op : WsOpcode) (payload mask4 : ByteArray) : ByteArray :=
  let m0 := mask4.data.getD 0 0x37
  let m1 := mask4.data.getD 1 0xfa
  let m2 := mask4.data.getD 2 0x21
  let m3 := mask4.data.getD 3 0x3d
  let head : ByteArray :=
    if payload.size < 126 then
      ByteArray.mk #[opcodeByte op, (0x80 ||| payload.size).toUInt8, m0, m1, m2, m3]
    else
      ByteArray.mk #[opcodeByte op, (0x80 ||| 126).toUInt8,
        (payload.size / 256).toUInt8, (payload.size % 256).toUInt8, m0, m1, m2, m3]
  let masked := ((List.range payload.size).map fun i =>
    let mb := match i % 4 with | 0 => m0 | 1 => m1 | 2 => m2 | _ => m3
    payload.data.getD i 0 ^^^ mb).toByteArray
  head ++ masked

theorem encodeFrame_size_short (op : WsOpcode) (p : ByteArray) (h : p.size < 126) :
    (encodeFrame op p).size = 2 + p.size := by
  simp only [encodeFrame, h, ↓reduceIte, ByteArray.size_append]
  rfl

/-- Run one WebSocket control-pipe connection after sending `101 Switching Protocols`.
Handles RFC 6455 `ping → pong`, `close → close`, and `text` control-frame relay/ack. -/
partial def runWsConn (sessionId : String) (maxFrameBytes : Nat) (fd : UInt32) : IO Unit := do
  match ← RealFFI.socketRead fd maxFrameBytes.toUInt32 with
  | none => pure ()
  | some bs =>
      if bs.size == 0 then pure ()
      else match decodeFrame bs with
        | none => pure ()
        | some (f, _) =>
            match f.opcode with
            | .close =>
                let _ ← RealFFI.socketWrite fd (encodeFrame .close ByteArray.empty)
                pure ()
            | .ping =>
                let _ ← RealFFI.socketWrite fd (encodeFrame .pong f.payload)
                runWsConn sessionId maxFrameBytes fd
            | .text | .binary =>
                let ack := ("{\"type\":\"control.ack\",\"session\":\"" ++ sessionId ++
                  "\",\"bytes\":" ++ toString f.payload.size ++ "}").toUTF8
                let _ ← RealFFI.socketWrite fd (encodeFrame .text ack)
                runWsConn sessionId maxFrameBytes fd
            | _ => runWsConn sessionId maxFrameBytes fd

end Rc.WsRelay
