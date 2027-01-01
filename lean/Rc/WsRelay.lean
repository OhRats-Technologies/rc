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
    else some ((byteAt bs 2).toNat * 256 + (byteAt bs 3).toNat, 4)
  else if bs.size < 10 then none
  else
    let bytes := (List.range 8).map fun i => byteAt bs (2 + i)
    some (beVal bytes, 10)

/-- Defensive cap on buffered incomplete-frame bytes in relay loops: a peer
claiming a giant payload length and trickling bytes must not grow memory
without bound. 4 MiB comfortably exceeds any legitimate RC frame. -/
def frameBufferTooLarge (buf : ByteArray) : Bool := 4194304 < buf.size

/-- RFC 6455 §5.3 masking byte for position `i` (4-byte key cycle). -/
def maskByte (m0 m1 m2 m3 : UInt8) (i : Nat) (b : UInt8) : UInt8 :=
  b ^^^ (match i % 4 with | 0 => m0 | 1 => m1 | 2 => m2 | _ => m3)

/-- O(N) mask/unmask (XOR is symmetric): one linear `Array.mapIdx` pass plus
the two one-time `ByteArray.data`/`mk` conversions. The previous
`List.range N |>.map` with per-byte `data` projection reads was O(N²) because
`ByteArray.data` copies the whole buffer per access — the 2027-01-01 outage. -/
def maskBytes (bs : ByteArray) (m0 m1 m2 m3 : UInt8) : ByteArray :=
  ByteArray.mk (bs.data.mapIdx (maskByte m0 m1 m2 m3))

theorem maskBytes_size (bs : ByteArray) (m0 m1 m2 m3 : UInt8) :
    (maskBytes bs m0 m1 m2 m3).size = bs.size := by
  unfold maskBytes
  change (bs.data.mapIdx (maskByte m0 m1 m2 m3)).size = bs.data.size
  simp [Array.size_mapIdx]

def decodeFrame (bs : ByteArray) : Option (WsFrame × ByteArray) :=
  if bs.size < 2 then none
  else
    let b0 := (byteAt bs 0).toNat
    let b1 := (byteAt bs 1).toNat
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
              let m0 := byteAt bs off
              let m1 := byteAt bs (off + 1)
              let m2 := byteAt bs (off + 2)
              let m3 := byteAt bs (off + 3)
              maskBytes raw m0 m1 m2 m3
          some (⟨op, payload⟩, bs.extract (off + maskLen + plen) bs.size)

def encodeFrame (op : WsOpcode) (payload : ByteArray) : ByteArray :=
  encodeLen payload.size (opcodeByte op) 0 ++ payload

def encodeClientFrame (op : WsOpcode) (payload mask4 : ByteArray) : ByteArray :=
  let m0 := byteAt mask4 0 0x37
  let m1 := byteAt mask4 1 0xfa
  let m2 := byteAt mask4 2 0x21
  let m3 := byteAt mask4 3 0x3d
  encodeLen payload.size (opcodeByte op) 0x80 ++ (ByteArray.mk #[m0, m1, m2, m3] ++ maskBytes payload m0 m1 m2 m3)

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
  rw [ByteArray.size_append, ByteArray.size_append, encodeLen_size, h4, maskBytes_size]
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
