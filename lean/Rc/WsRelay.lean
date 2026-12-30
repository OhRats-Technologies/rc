import Rc.FFI
import Rc.Core
import Rc.Http
import Rc.WebAuthn

/-!
# Rc.WsRelay: RFC 6455 WebSocket handshake and framing codec

Architectural protocol constant: RFC 6455 §1.3 GUID
`258EAFA5-E914-47DA-95CA-C5AB0DC85B11`.
Length encodings (RFC 6455 §5.2): 7-bit `< 126`, 16-bit `< 65536`, 64-bit BE otherwise.
No stub relay loops live here; callers own authenticated session handling.
-/
namespace Rc.WsRelay

def wsGuid : String := "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

def wsAccept (clientKey : String) : String :=
  WebAuthn.encodeBase64Std (FFI.sha1 (clientKey ++ wsGuid).toUTF8)

def upgradeResponse (req : Http.Request) (extra : List (String × String) := []) : Option ByteArray :=
  if req.method ≠ .GET then none
  else
    match Http.getHeader req "sec-websocket-key" with
    | none => none
    | some k =>
        if k.isEmpty then none
        else
          let acc := wsAccept k
          let base := "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" ++
            "Sec-WebSocket-Accept: " ++ acc ++ "\r\n"
          let extraStr := (extra.map fun h => h.1 ++ ": " ++ h.2 ++ "\r\n").foldl (· ++ ·) ""
          some (base.toUTF8 ++ (extraStr ++ "\r\n").toUTF8)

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

private def beBytes (n bytes : Nat) : List UInt8 :=
  (List.range bytes).map fun i => ((n / 256 ^ (bytes - 1 - i)) % 256).toUInt8

private def beVal : List UInt8 → Nat
  | [] => 0
  | b :: bs => b.toNat * 256 ^ bs.length + beVal bs

def lenHeaderSize (n : Nat) : Nat :=
  if n < 126 then 2 else if n < 65536 then 4 else 10

/-- Encode an RFC 6455 frame header: `b0` opcode/FIN byte, `maskB1` mask bit (`0x80` client, `0` server). -/
def encodeLen (n : Nat) (b0 maskB1 : UInt8) : ByteArray :=
  if n < 126 then ByteArray.mk #[b0, maskB1 ||| n.toUInt8]
  else if n < 65536 then
    ByteArray.mk #[b0, maskB1 ||| 126, (n / 256).toUInt8, (n % 256).toUInt8]
  else
    (ByteArray.mk #[b0, maskB1 ||| 127]) ++ (beBytes n 8).toByteArray

private def parseLen (bs : ByteArray) (len0 : Nat) : Option (Nat × Nat) :=
  if len0 < 126 then some (len0, 2)
  else if len0 = 126 then
    if bs.size < 4 then none
    else some ((bs.data.getD 2 0).toNat * 256 + (bs.data.getD 3 0).toNat, 4)
  else if bs.size < 10 then none
  else
    let bytes := (List.range 8).map fun i => bs.data.getD (2 + i) 0
    some (beVal bytes, 10)

/-- Defensive cap on buffered incomplete-frame bytes in relay loops: a peer
claiming a giant payload length and trickling bytes must not grow memory
without bound. 4 MiB comfortably exceeds any legitimate RC frame. -/
def frameBufferTooLarge (buf : ByteArray) : Bool := 4194304 < buf.size

def decodeFrame (bs : ByteArray) : Option (WsFrame × ByteArray) :=
  if bs.size < 2 then none
  else
    let b0 := (bs.data.getD 0 0).toNat
    let b1 := (bs.data.getD 1 0).toNat
    let op := opcodeOf (b0 % 16)
    let masked := b1 ≥ 128
    match parseLen bs (b1 % 128) with
    | none => none
    | some (plen, off) =>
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
              ((List.range plen).map fun i =>
                let mb := match i % 4 with | 0 => m0 | 1 => m1 | 2 => m2 | _ => m3
                raw.data.getD i 0 ^^^ mb).toByteArray
          some (⟨op, payload⟩, bs.extract (off + maskLen + plen) bs.size)

def encodeFrame (op : WsOpcode) (payload : ByteArray) : ByteArray :=
  encodeLen payload.size (opcodeByte op) 0 ++ payload

def encodeClientFrame (op : WsOpcode) (payload mask4 : ByteArray) : ByteArray :=
  let m0 := mask4.data.getD 0 0x37
  let m1 := mask4.data.getD 1 0xfa
  let m2 := mask4.data.getD 2 0x21
  let m3 := mask4.data.getD 3 0x3d
  let masked := ((List.range payload.size).map fun i =>
    let mb := match i % 4 with | 0 => m0 | 1 => m1 | 2 => m2 | _ => m3
    payload.data.getD i 0 ^^^ mb).toByteArray
  encodeLen payload.size (opcodeByte op) 0x80 ++ (ByteArray.mk #[m0, m1, m2, m3] ++ masked)

theorem encodeLen_size (n : Nat) (b0 maskB1 : UInt8) :
    (encodeLen n b0 maskB1).size = lenHeaderSize n := by
  unfold encodeLen lenHeaderSize
  split
  · rfl
  · split
    · rfl
    · simp [ByteArray.size_append, beBytes]
      rfl

theorem encodeFrame_size (op : WsOpcode) (p : ByteArray) :
    (encodeFrame op p).size = lenHeaderSize p.size + p.size := by
  unfold encodeFrame
  rw [ByteArray.size_append, encodeLen_size]

theorem encodeClientFrame_size (op : WsOpcode) (p mask : ByteArray) :
    (encodeClientFrame op p mask).size = lenHeaderSize p.size + 4 + p.size := by
  have h4 : ∀ (a b c d : UInt8), (ByteArray.mk #[a, b, c, d]).size = 4 := fun _ _ _ _ => rfl
  unfold encodeClientFrame
  rw [ByteArray.size_append, ByteArray.size_append, encodeLen_size, h4]
  simp [List.size_toByteArray]
  omega

theorem upgradeResponse_not_get (req : Http.Request) (extra : List (String × String))
    (h : req.method ≠ .GET) : upgradeResponse req extra = none := by
  simp [upgradeResponse, h]

#guard (match decodeFrame (encodeFrame .binary (ByteArray.mk (Array.replicate 70000 65))) with
  | some (f, rest) => f.opcode == .binary && f.payload.size == 70000 && rest.size == 0
  | none => false)
#guard (match decodeFrame (encodeClientFrame .binary (ByteArray.mk (Array.replicate 200 90))
    (ByteArray.mk #[(1:UInt8), (2:UInt8), (3:UInt8), (4:UInt8)])) with
  | some (f, rest) => f.opcode == .binary && f.payload.size == 200 && f.payload.data.all (· == 90) && rest.size == 0
  | none => false)

end Rc.WsRelay
