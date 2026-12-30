import Rc.FFI
import Rc.Core
import Rc.Json

/-!
# Rc.WebAuthn: Base64url, CBOR COSE P-256 decoder, and WebAuthn verification

Total, bounded decoders for real browser WebAuthn registration and assertion:
- Base64 & Base64url encode/decode (used by WebAuthn, PKCE S256, WebSocket Accept, `image_view`).
- CBOR decoder for COSE EC2 P-256 public keys (`{1:2, 3:-7, -1:1, -2:x(32), -3:y(32)}` →
  65-byte uncompressed point `0x04 ‖ x ‖ y`).
- Real WebAuthn assertion verification: checks `clientDataJSON` contains the
  base64url `challenge` and verifies `FFI.ecdsaP256Verify pubkey (sha256 (authData ++ sha256 clientDataJSON)) sig`.
-/
namespace Rc.WebAuthn

/-! ### Base64 & Base64url -/

def b64StdChar (n : Nat) : Char :=
  if n < 26 then Char.ofNat (65 + n)
  else if n < 52 then Char.ofNat (97 + (n - 26))
  else if n < 62 then Char.ofNat (48 + (n - 52))
  else if n = 62 then '+' else '/'

def b64UrlChar (n : Nat) : Char :=
  if n = 62 then '-' else if n = 63 then '_' else b64StdChar n

def b64EncAux (alph : Nat → Char) (pad : Bool) : List UInt8 → List Char
  | [] => []
  | [a] =>
      let c1 := alph (a.toNat / 4)
      let c2 := alph ((a.toNat % 4) * 16)
      if pad then [c1, c2, '=', '='] else [c1, c2]
  | [a, b] =>
      let c1 := alph (a.toNat / 4)
      let c2 := alph ((a.toNat % 4) * 16 + b.toNat / 16)
      let c3 := alph ((b.toNat % 16) * 4)
      if pad then [c1, c2, c3, '='] else [c1, c2, c3]
  | a :: b :: c :: rest =>
      alph (a.toNat / 4) ::
      alph ((a.toNat % 4) * 16 + b.toNat / 16) ::
      alph ((b.toNat % 16) * 4 + c.toNat / 64) ::
      alph (c.toNat % 64) ::
      b64EncAux alph pad rest

def encodeBase64Std (bs : ByteArray) : String :=
  String.ofList (b64EncAux b64StdChar true bs.data.toList)

def encodeBase64Url (bs : ByteArray) : String :=
  String.ofList (b64EncAux b64UrlChar false bs.data.toList)

def b64Val (c : Char) : Option Nat :=
  if 'A' ≤ c ∧ c ≤ 'Z' then some (c.toNat - 'A'.toNat)
  else if 'a' ≤ c ∧ c ≤ 'z' then some (26 + c.toNat - 'a'.toNat)
  else if '0' ≤ c ∧ c ≤ '9' then some (52 + c.toNat - '0'.toNat)
  else if c = '+' ∨ c = '-' then some 62
  else if c = '/' ∨ c = '_' then some 63
  else none

def b64DecAux : List Char → Option (List UInt8)
  | [] => some []
  | [a, b] => do
      let v1 ← b64Val a; let v2 ← b64Val b
      some [((v1 * 4 + v2 / 16) % 256).toUInt8]
  | [a, b, c] => do
      let v1 ← b64Val a; let v2 ← b64Val b; let v3 ← b64Val c
      some [((v1 * 4 + v2 / 16) % 256).toUInt8, (((v2 % 16) * 16 + v3 / 4) % 256).toUInt8]
  | a :: b :: c :: d :: rest => do
      let v1 ← b64Val a; let v2 ← b64Val b; let v3 ← b64Val c; let v4 ← b64Val d
      let tl ← b64DecAux rest
      some (((v1 * 4 + v2 / 16) % 256).toUInt8 ::
            (((v2 % 16) * 16 + v3 / 4) % 256).toUInt8 ::
            (((v3 % 4) * 64 + v4) % 256).toUInt8 :: tl)
  | _ => none

def decodeBase64 (s : String) : Option ByteArray :=
  let clean := s.toList.filter fun c => c ≠ '=' && c ≠ '\n' && c ≠ '\r' && c ≠ ' '
  (b64DecAux clean).map List.toByteArray

/-! ### Minimal CBOR decoder for COSE P-256 public keys & attestationObject -/

inductive Cbor where
  | uint (n : Nat)
  | nint (n : Int) -- stores actual negative value `-1 - raw`
  | bytes (b : ByteArray)
  | text (s : String)
  | arr (xs : List Cbor)
  | map (ps : List (Cbor × Cbor))

def readUintBE (bs : ByteArray) (off len : Nat) : Option Nat :=
  if off + len ≤ bs.size then
    some ((List.range len).foldl (fun acc i => acc * 256 + (bs.data.getD (off + i) 0).toNat) 0)
  else none

def readArg (bs : ByteArray) (off : Nat) (ai : Nat) : Option (Nat × Nat) :=
  if ai < 24 then some (ai, off)
  else if ai = 24 then (readUintBE bs off 1).map fun n => (n, off + 1)
  else if ai = 25 then (readUintBE bs off 2).map fun n => (n, off + 2)
  else if ai = 26 then (readUintBE bs off 4).map fun n => (n, off + 4)
  else none

mutual
def decCbor : Nat → ByteArray → Nat → Option (Cbor × Nat)
  | 0, _, _ => none
  | fuel + 1, bs, off =>
      if off ≥ bs.size then none
      else
        let hdr := (bs.data.getD off 0).toNat
        let major := hdr / 32
        let ai := hdr % 32
        match readArg bs (off + 1) ai with
        | none => none
        | some (arg, pos) =>
            match major with
            | 0 => some (.uint arg, pos)
            | 1 => some (.nint (-1 - (arg : Int)), pos)
            | 2 => if pos + arg ≤ bs.size then some (.bytes (bs.extract pos (pos + arg)), pos + arg) else none
            | 3 => if pos + arg ≤ bs.size then
                     (String.fromUTF8? (bs.extract pos (pos + arg))).map fun s => (.text s, pos + arg)
                   else none
            | 4 => (decCborList fuel bs pos arg).map fun (xs, p') => (.arr xs, p')
            | 5 => (decCborPairs fuel bs pos arg).map fun (ps, p') => (.map ps, p')
            | _ => none

def decCborList : Nat → ByteArray → Nat → Nat → Option (List Cbor × Nat)
  | _, _, pos, 0 => some ([], pos)
  | 0, _, _, _ => none
  | fuel + 1, bs, pos, n + 1 =>
      (decCbor fuel bs pos).bind fun (v, p1) =>
        (decCborList fuel bs p1 n).map fun (vs, p2) => (v :: vs, p2)

def decCborPairs : Nat → ByteArray → Nat → Nat → Option (List (Cbor × Cbor) × Nat)
  | _, _, pos, 0 => some ([], pos)
  | 0, _, _, _ => none
  | fuel + 1, bs, pos, n + 1 =>
      (decCbor fuel bs pos).bind fun (k, p1) =>
        (decCbor fuel bs p1).bind fun (v, p2) =>
          (decCborPairs fuel bs p2 n).map fun (ps, p3) => ((k, v) :: ps, p3)
end

def parseCbor (bs : ByteArray) : Option Cbor :=
  (decCbor (bs.size + 4) bs 0).map Prod.fst

def cborLookupInt (ps : List (Cbor × Cbor)) (target : Int) : Option Cbor :=
  (ps.find? fun p =>
    match p.1 with
    | .uint n => decide ((n : Int) = target)
    | .nint n => decide (n = target)
    | _ => false).map Prod.snd

def cborLookupText (ps : List (Cbor × Cbor)) (target : String) : Option Cbor :=
  (ps.find? fun p => match p.1 with | .text s => decide (s = target) | _ => false).map Prod.snd

/-- Extract 65-byte uncompressed P-256 point (`0x04 ‖ x ‖ y`) from a COSE EC2 key map. -/
def extractCoseP256 (c : Cbor) : Option ByteArray :=
  match c with
  | .map ps =>
      match cborLookupInt ps (-2), cborLookupInt ps (-3) with
      | some (.bytes x), some (.bytes y) =>
          if x.size = 32 ∧ y.size = 32 then
            some (ByteArray.mk #[0x04] ++ x ++ y)
          else none
      | _, _ => none
  | _ => none

def extractAuthData (attObj : ByteArray) : Option ByteArray := do
  let root ← parseCbor attObj
  match root with
  | .map ps => match cborLookupText ps "authData" with | some (.bytes b) => some b | _ => none
  | _ => none

/-- Extract `(credId, pubkey65)` from WebAuthn CBOR `attestationObject`. -/
def extractAttestationKey (attObj : ByteArray) : Option (ByteArray × ByteArray) := do
  let authData ← extractAuthData attObj
  -- authData layout: rpIdHash(32) + flags(1) + signCount(4) + aaguid(16) + credIdLen(2) + credId + coseKey
  if authData.size < 55 then none
  else do
    let credLen ← readUintBE authData 53 2
    let keyOff := 55 + credLen
    if keyOff ≥ authData.size then none
    else do
      let credId := authData.extract 55 keyOff
      let cose ← parseCbor (authData.extract keyOff authData.size)
      let pk ← extractCoseP256 cose
      some (credId, pk)

/-! ### Full WebAuthn origin / RP ID / UP / UV / challenge binding -/

structure Expect where
  rpId : String
  origin : String
deriving DecidableEq, Repr

/-- Pure `clientDataJSON` field checks: exact ceremony type, expected origin,
expected base64url challenge, and not a cross-origin ceremony. -/
def clientFieldsOk (expectedType : String) (exp : Expect) (expectedChal : String)
    (t : Option String) (o : Option String) (c : Option String) (co : Bool) : Bool :=
  decide (t = some expectedType) && decide (o = some exp.origin) &&
  decide (c = some expectedChal) && !co

def clientDataValid (expectedType : String) (exp : Expect) (challenge : ByteArray)
    (clientDataJson : ByteArray) : Bool :=
  match String.fromUTF8? clientDataJson >>= Json.parse with
  | none => false
  | some j =>
      clientFieldsOk expectedType exp (encodeBase64Url challenge)
        (Json.getStr j "type") (Json.getStr j "origin") (Json.getStr j "challenge")
        ((Json.getBool j "crossOrigin").getD false)

/-- UP (bit 0) and UV (bit 2) always required; AT (bit 6) additionally required on registration. -/
def flagsValid (forReg : Bool) (flags : Nat) : Bool :=
  Nat.testBit flags 0 && Nat.testBit flags 2 && (!forReg || Nat.testBit flags 6)

/-- Check `authData` RP ID hash and flags, returning the authenticator `signCount`. -/
def authDataCheck (exp : Expect) (forReg : Bool) (authData : ByteArray) : Option Nat :=
  if authData.size < 37 then none
  else if authData.extract 0 32 != FFI.sha256 exp.rpId.toUTF8 then none
  else
    let flags := (authData.data.getD 32 0).toNat
    if !flagsValid forReg flags then none
    else readUintBE authData 33 4

/-- Verify a full WebAuthn assertion (clientData type/origin/challenge, RP ID hash,
UP + UV flags, and P-256 ECDSA or Ed25519 signature over the authenticator-signed data). -/
def verifyAssertionFull (exp : Expect) (pubkey challenge authData clientDataJson sig : ByteArray) : Bool :=
  if !clientDataValid "webauthn.get" exp challenge clientDataJson then false
  else
    match authDataCheck exp false authData with
    | none => false
    | some _ =>
        let signed := authData ++ FFI.sha256 clientDataJson
        if pubkey.size = 65 && pubkey.data.getD 0 0 = 0x04 then
          FFI.ecdsaP256Verify pubkey (FFI.sha256 signed) sig
        else if pubkey.size = 32 then FFI.ed25519Verify pubkey signed sig
        else false

/-- Verify a full WebAuthn registration attestation's `clientDataJSON` and `authData`
fields, returning `(attestedCredId, pk65)` on success. Callers must also bind the
presented credential ID to `attestedCredId` and enforce credential-ID uniqueness. -/
def verifyRegistration (exp : Expect) (challenge : ByteArray)
    (attObj clientDataJson : ByteArray) : Option (ByteArray × ByteArray) := do
  if !clientDataValid "webauthn.create" exp challenge clientDataJson then none
  else
    let authData ← extractAuthData attObj
    let _ ← authDataCheck exp true authData
    extractAttestationKey attObj

/-! ### Theorems -/

theorem clientFieldsOk_type {expectedType : String} {exp : Expect} {chal : String}
    {t o c : Option String} {co : Bool}
    (h : clientFieldsOk expectedType exp chal t o c co = true) : t = some expectedType := by
  simp only [clientFieldsOk, Bool.and_eq_true, decide_eq_true_eq] at h
  grind

theorem clientFieldsOk_origin {expectedType : String} {exp : Expect} {chal : String}
    {t o c : Option String} {co : Bool}
    (h : clientFieldsOk expectedType exp chal t o c co = true) : o = some exp.origin := by
  simp only [clientFieldsOk, Bool.and_eq_true, decide_eq_true_eq] at h
  grind

theorem clientFieldsOk_challenge {expectedType : String} {exp : Expect} {chal : String}
    {t o c : Option String} {co : Bool}
    (h : clientFieldsOk expectedType exp chal t o c co = true) : c = some chal := by
  simp only [clientFieldsOk, Bool.and_eq_true, decide_eq_true_eq] at h
  grind

theorem flagsValid_uv {forReg : Bool} {flags : Nat}
    (h : flagsValid forReg flags = true) : Nat.testBit flags 2 = true := by
  simp only [flagsValid, Bool.and_eq_true] at h
  grind

theorem missing_uv_flags_rejected (forReg : Bool) (flags : Nat)
    (h : Nat.testBit flags 2 = false) : flagsValid forReg flags = false := by
  simp [flagsValid, h]

theorem verifyAssertionFull_binds_clientData {exp : Expect} {pk chal ad cd sig : ByteArray}
    (h : verifyAssertionFull exp pk chal ad cd sig = true) :
    clientDataValid "webauthn.get" exp chal cd = true := by
  unfold verifyAssertionFull at h
  split at h <;> simp_all

/-- PKCE S256 verification: `base64url(sha256(verifier)) = challenge`. -/
def verifyPkceS256 (verifier challenge : String) : Bool :=
  let okChar (c : Char) : Bool :=
    decide ('0' ≤ c ∧ c ≤ '9') || decide ('A' ≤ c ∧ c ≤ 'Z') || decide ('a' ≤ c ∧ c ≤ 'z') ||
    c == '-' || c == '.' || c == '_' || c == '~'
  decide (43 ≤ verifier.length ∧ verifier.length ≤ 128) && verifier.toList.all okChar &&
  decide (encodeBase64Url (FFI.sha256 verifier.toUTF8) = challenge)

end Rc.WebAuthn
