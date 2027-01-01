import Rc.FFI
import Rc.RealFFI
import Rc.Core
import Rc.GrantWire
import Rc.WebAuthn
import Rc.HttpClient
import Rc.WsRelay
import Rc.Enrollment
import Rc.Auth
import Rc.Permit
import Rc.Version

/-!
# Rc.NodeHandshake: Node→server TLS + WebSocket upgrade handshake (`rc run`)

Ed25519 proof-of-possession headers, bounded header read, and tombstone (410)
verification against the pinned server key. Rejected upgrades now capture a
bounded slice of the HTTP error body so logs say WHY (clock skew vs unknown
device vs bad signature) instead of only `401 Unauthorized`.
-/
namespace Rc.NodeHandshake

def hexDecode (s : String) : Option ByteArray := GrantWire.hexDecode s

/-- Env-overridable Nat at the deployment edge (digit filter, like the
pre-existing `RC_CLOCK_SKEW_MS` parsing). -/
def envNat (name : String) (fallback : Nat) : IO Nat := do
  match ← IO.getEnv name with
  | some s =>
      let ds := s.toList.filter (fun c => '0' ≤ c && c ≤ '9')
      if ds.isEmpty then pure fallback
      else pure (ds.foldl (fun acc c => acc * 10 + (c.toNat - '0'.toNat)) 0)
  | none => pure fallback

def clockSkewMs : IO Nat := envNat "RC_CLOCK_SKEW_MS" 60000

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

private def headerVal (hdr name : String) : Option String :=
  (hdr.splitOn "\r\n").findSome? fun line =>
    match line.splitOn ":" with
    | k :: vs => if Http.asciiLower (Http.trimWs k) == name then some (Http.trimWs (String.intercalate ":" vs)) else none
    | [] => none

/-- A 410 is honored only with a valid tombstone signature from the pinned server key. -/
def tombstoneSigOk (e : Enrollment.Entry) (hdr : String) : Bool :=
  match hexDecode e.serverPubkeyHex, (headerVal hdr "x-rc-tombstone-sig").bind hexDecode with
  | some pk, some sig =>
      pk.size = 32 && FFI.ed25519Verify pk (Permit.tombstoneBytes e.deviceId) sig
  | _, _ => false

/-- Bounded capture of the HTTP error body on a rejected upgrade so logs say
WHY (clock skew / unknown device / bad signature), not just the status line.
Cap and wait are operator-tunable (`RC_DIAG_BODY_BYTES` / `RC_DIAG_BODY_MS`);
0 cap disables. Bytes already read past the header (`rest`) are used first. -/
private def readErrorBody (h : UInt32) (rest : ByteArray) : IO String := do
  let cap ← envNat "RC_DIAG_BODY_BYTES" 256
  if cap == 0 then pure ""
  else
    let waitMs ← envNat "RC_DIAG_BODY_MS" 500
    let bs ← if rest.size > 0 then pure rest
      else match ← RealFFI.tlsPoll h (min waitMs 60000).toUInt32 with
        | some true =>
            match ← RealFFI.tlsRead h (min cap 65536).toUInt32 with
            | some b => pure b
            | none => pure ByteArray.empty
        | _ => pure ByteArray.empty
    if bs.size == 0 then pure ""
    else
      let txt := (String.fromUTF8? (bs.extract 0 (min bs.size cap))).getD ""
      pure (if txt.isEmpty then "" else s!" body={txt}")

private def readHttpHeader (h : UInt32) : IO (Option (String × ByteArray)) := do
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
                  | [] => false
                if acceptOk then pure (.ok (h, rest))
                else let _ ← RealFFI.tlsClose h; pure (.error "invalid Sec-WebSocket-Accept")
              else if (statusLine.splitOn " 410 ").length ≥ 2 then
                let _ ← RealFFI.tlsClose h
                if tombstoneSigOk e hdr then pure (.error "revoked")
                else pure (.error "revoked_unverified_410_ignored")
              else
                let body ← readErrorBody h rest
                let _ ← RealFFI.tlsClose h
                pure (.error s!"upgrade rejected: {statusLine}{body}")

end Rc.NodeHandshake
