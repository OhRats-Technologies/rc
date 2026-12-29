import Rc.FFI
import Rc.Effects

/-!
Concrete P-256 parameters and verification glue for RC.

Constants are the public SEC 2 / FIPS 186-5 P-256 parameters.
Verification itself stays axiomatized in `Rc.FFI` (`ecdsaP256Verify`,
`ed25519Verify`); everything proven here is about the pure glue around
those calls: the generator really is on the curve (kernel `decide` on
`Nat` literals), a verified COSE key is a valid curve point with the
expected COSE header values, and a verified Ed25519 signature carries
keys/signatures of exactly the required sizes.

`verifyCose` / `verifyEd` return `Bool`, so their soundness theorems
take `... = true` hypotheses; the underlying `validCose` /
`validEdPub` / `validSig` predicates are `Prop`s.

TODO proofs:
- FFI verification correctness w.r.t. the curve equations (axiomatized
  in `Rc.FFI` by design; replace when pure-Lean verifiers land).
- DER well-formedness of ECDSA signatures (enforced inside the native
  verifier, not stated here).
- Byte-exactness of `beList`/`be32Bytes` extraction beyond its size
  (the bytewise values are pinned by construction: shifts +
  `Nat.toUInt8` truncation).
- Primality of `p` and the order of `n` (standard constants; only the
  concrete `decide` identities below are proven).
- Hex decoding / injectivity of `hexEncode` (encode-only here;
  comparisons must use the canonical lowercase output, see below).
-/

namespace Rc.CryptoVerify

/-! ## P-256 parameters (SEC 2 / FIPS 186-5) -/

/-- Field prime `p = 2^256 - 2^224 + 2^192 + 2^96 - 1`. -/
def p : Nat := 2 ^ 256 - 2 ^ 224 + 2 ^ 192 + 2 ^ 96 - 1

/-- Curve coefficient `a = p - 3`. -/
def a : Nat := p - 3

/-- Curve coefficient `b`. -/
def b : Nat := 0x5AC635D8AA3A93E7B3EBBD55769886BC651D06B0CC53B0F63BCE3C3E27D2604B

/-- Generator x-coordinate. -/
def gx : Nat := 0x6B17D1F2E12C4247F8BCE6E563A440F277037D812DEB33A0F4A13945D898C296

/-- Generator y-coordinate. -/
def gy : Nat := 0x4FE342E2FE1A7F9B8EE7EB4A7C0F9E162BCE33576B315ECECBB6406837BF51F5

/-- Group order `n`. -/
def n : Nat := 0xFFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551

theorem p_gt_three : 3 < p := by decide

theorem n_lt_p : n < p := by decide

/-- The curve equation `y² = x³ + a·x + b (mod p)`. -/
def onCurve (x y : Nat) : Prop :=
  (y * y) % p = (x * x * x + a * x + b) % p

instance (x y : Nat) : Decidable (onCurve x y) := Nat.decEq _ _

/-- A point is valid iff both coordinates are in `[0, p)` and on the curve. -/
def pointValid (x y : Nat) : Prop :=
  x < p ∧ y < p ∧ onCurve x y

/-- The generator is on the curve, by kernel `Nat` computation. -/
theorem generator_on_curve : onCurve gx gy := by decide

theorem generator_pointValid : pointValid gx gy := by
  unfold pointValid
  exact ⟨by decide, by decide, generator_on_curve⟩

/-! ## COSE P-256 key glue -/

/-- A COSE ES256 public key: `kty`/`alg`/`crv` are COSE integers
(`alg = -7` is negative, hence `Int`); `x`/`y` are the curve
coordinates as `Nat`, so no sign/truncation question arises for them. -/
structure CoseKey where
  kty : Int
  alg : Int
  crv : Int
  x : Nat
  y : Nat
deriving DecidableEq, Repr

/-- ES256 (kty 2) on P-256 (crv 1), with a valid curve point. -/
def validCose (k : CoseKey) : Prop :=
  k.kty = 2 ∧ k.alg = -7 ∧ k.crv = 1 ∧ k.x < p ∧ k.y < p ∧ onCurve k.x k.y

/-- Alias matching the `coseValid` spelling. -/
abbrev coseValid (k : CoseKey) : Prop := validCose k

instance (k : CoseKey) : Decidable (validCose k) := by
  unfold validCose
  infer_instance

/-- Big-endian 4-byte (32-bit) encoding of the low 32 bits of `n`. -/
def be32 (n : Nat) : ByteArray :=
  List.toByteArray [
    (n >>> 24).toUInt8,
    (n >>> 16).toUInt8,
    (n >>> 8).toUInt8,
    n.toUInt8]

theorem be32_size (n : Nat) : (be32 n).size = 4 := by
  simp [be32]

/-- Big-endian byte list of length `count` (most significant byte first). -/
def beList : Nat → Nat → List UInt8
  | 0, _ => []
  | k + 1, n => (n >>> (8 * k)).toUInt8 :: beList k n

theorem beList_length (k n : Nat) : (beList k n).length = k := by
  induction k generalizing n with
  | zero => rfl
  | succ k ih => simp [beList, ih]

/-- 32-byte big-endian encoding of a P-256 coordinate. NOTE: this, not
the 4-byte `be32` above, is what a SEC 1 uncompressed point needs —
each coordinate is a 32-byte field element, for a 65-byte point total. -/
def be32Bytes (n : Nat) : ByteArray :=
  (beList 32 n).toByteArray

theorem be32Bytes_size (n : Nat) : (be32Bytes n).size = 32 := by
  simp [be32Bytes, beList_length]

/-- Uncompressed point encoding `0x04 ‖ x ‖ y` for `Rc.FFI.ecdsaP256Verify`. -/
def uncompressed (k : CoseKey) : ByteArray :=
  [0x04].toByteArray ++ be32Bytes k.x ++ be32Bytes k.y

theorem uncompressed_size (k : CoseKey) : (uncompressed k).size = 65 := by
  simp [uncompressed, be32Bytes_size]

/-- COSE validity plus native ECDSA P-256 verification. -/
noncomputable def verifyCose (k : CoseKey) (msgHash sig : ByteArray) : Bool :=
  decide (validCose k) &&
    Rc.FFI.ecdsaP256Verify (uncompressed k) msgHash sig

theorem verifyCose_sound_point {k : CoseKey} {msgHash sig : ByteArray}
    (h : verifyCose k msgHash sig = true) : pointValid k.x k.y := by
  unfold verifyCose at h
  rw [Bool.and_eq_true] at h
  have hv : validCose k := of_decide_eq_true h.1
  obtain ⟨_, _, _, hx, hy, hon⟩ := hv
  exact ⟨hx, hy, hon⟩

theorem verifyCose_sound_verify {k : CoseKey} {msgHash sig : ByteArray}
    (h : verifyCose k msgHash sig = true) :
    Rc.FFI.ecdsaP256Verify (uncompressed k) msgHash sig = true := by
  unfold verifyCose at h
  rw [Bool.and_eq_true] at h
  exact h.2

/-! ## Ed25519 glue -/

def validEdPub (pub : ByteArray) : Prop := pub.size = 32

def validSig (sig : ByteArray) : Prop := sig.size = 64

/-- Alias matching the `validEdSig` spelling. -/
abbrev validEdSig (sig : ByteArray) : Prop := validSig sig

instance (pub : ByteArray) : Decidable (validEdPub pub) := Nat.decEq _ _

instance (sig : ByteArray) : Decidable (validSig sig) := Nat.decEq _ _

/-- Exact Ed25519 public-key/signature sizes plus native verification. -/
noncomputable def verifyEd (pub msg sig : ByteArray) : Bool :=
  decide (validEdPub pub ∧ validSig sig) &&
    Rc.FFI.ed25519Verify pub msg sig

theorem verifyEd_sound_sizes {pub msg sig : ByteArray}
    (h : verifyEd pub msg sig = true) :
    pub.size = 32 ∧ sig.size = 64 := by
  unfold verifyEd at h
  rw [Bool.and_eq_true] at h
  have hv : validEdPub pub ∧ validSig sig := of_decide_eq_true h.1
  exact hv

theorem verifyEd_sound_verify {pub msg sig : ByteArray}
    (h : verifyEd pub msg sig = true) :
    Rc.FFI.ed25519Verify pub msg sig = true := by
  unfold verifyEd at h
  rw [Bool.and_eq_true] at h
  exact h.2

/-! ## Lowercase hex encoding of digests -/

/-- One hex digit, lowercase. Out-of-range inputs (never produced by
the `/16`, `%16` callers) map to `'0'` so the function stays total. -/
def hexDigit : Nat → Char
  | 0 => '0'
  | 1 => '1'
  | 2 => '2'
  | 3 => '3'
  | 4 => '4'
  | 5 => '5'
  | 6 => '6'
  | 7 => '7'
  | 8 => '8'
  | 9 => '9'
  | 10 => 'a'
  | 11 => 'b'
  | 12 => 'c'
  | 13 => 'd'
  | 14 => 'e'
  | 15 => 'f'
  | _ => '0'

def hexEncodeChars : List UInt8 → List Char
  | [] => []
  | byte :: rest =>
      hexDigit (byte.toNat / 16) :: hexDigit (byte.toNat % 16) ::
        hexEncodeChars rest

theorem hexEncodeChars_length (l : List UInt8) :
    (hexEncodeChars l).length = l.length * 2 := by
  induction l with
  | nil => rfl
  | cons byte rest ih =>
      simp only [hexEncodeChars, List.length_cons, ih]
      omega

/-- Lowercase hex encoding. Snapshot/hash string comparisons must use
this canonical form: a stored or fixture digest spelled with uppercase
`A`–`F` does not string-equal this output, so it fails closed rather
than passing through an ad-hoc case-insensitive compare (the
uppercase-reject fix). Comparison boundaries should normalize-or-reject
non-lowercase input explicitly, e.g. by comparing against `hexEncode`
output as here. -/
def hexEncode (bs : ByteArray) : String :=
  String.ofList (hexEncodeChars bs.data.toList)

theorem hexEncode_length (bs : ByteArray) :
    (hexEncode bs).length = bs.size * 2 := by
  unfold hexEncode
  rw [String.length_ofList, hexEncodeChars_length, Array.length_toList]
  simp [ByteArray.size_data]

/-- Lowercase hex SHA-256 digest (64 chars, by `Rc.FFI.sha256_len`). -/
noncomputable def sha256Hex (bs : ByteArray) : String :=
  hexEncode (Rc.FFI.sha256 bs)

theorem sha256Hex_length (bs : ByteArray) : (sha256Hex bs).length = 64 := by
  unfold sha256Hex
  rw [hexEncode_length, Rc.FFI.sha256_len]

end Rc.CryptoVerify
