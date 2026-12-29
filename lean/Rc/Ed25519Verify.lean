import Rc.FFI

/-!
Pure-Lean Ed25519 *verification* over `Nat` mod `p = 2^255 - 19`
(RFC 8032 §5.1.7), intended as the eventual replacement for the
`Rc.FFI.ed25519Verify` axiom. Public inputs only, so variable-time
`Nat` arithmetic is acceptable; signing is never done here.

## Equation choice (documented strictness divergence)

Implements the **cofactorless** equation `[S]B = R + [H(R‖A‖M)]A`
with `S < L`, rejection of small-order `A`/`R` (`[8]P = identity`),
and canonical decoding (`y < p`; `x = 0` with sign bit 1, non-residue
`x²`, and zero denominator rejected). It deliberately does **not**
implement the multiplied form `[8][S]B = [8]R + [8][H]A`: that form
accepts `R` shifted by any torsion point `T` with `[8]T = 0` (the
shift vanishes under `[8]·`) — torsion malleability, the crypto-notes
finding this choice responds to. Cofactorless + `S < L` + small-order
rejection is stricter than ZIP-215-style acceptance (small-order
keys/`R`, unreduced `S` permitted there) and matches libsodium-strict
intent, except decoding also rejects non-canonical `y ≥ p` that some
decoders reduce mod `p`. Equivalence with `Rc.FFI.ed25519Verify`
(Go stdlib) is *not* proved — see TODO proofs.

## Hash function is a parameter

`Rc.FFI` exposes only `sha256`; Ed25519 needs SHA-512. No axiom is
added here: `verifyCore pub sig digest` takes `H(R‖A‖M)` as data and
`verify H pub msg sig` takes `H : ByteArray → ByteArray`. FFI
extension needed: add `axiom sha512` (+ length lemma) to `Rc.FFI`,
then pass `Rc.FFI.sha512` as `H`. The RFC vector below supplies the
digest literally, pinning everything except the hash instantiation.

## Performance warning

`Nat` bigint ops mod `p`; scalar multiply = 255 extended-coordinate
doublings/additions (no per-op inversion), decoding = two ~255-bit
`Nat.powMod`s. Native: milliseconds-scale per verify (measured at
build time, see report); kernel `decide` on the RFC vector: well
under a second here. Never use for secrets (data-dependent timing).

TODO proofs:
- General `decode_encode_roundtrip` for all on-curve affine points
  (only the concrete base-point roundtrip is proved here).
- Group-law algebra of the extended formulas and `scalarMul`
  homomorphism/distributivity; completeness (honest signatures verify).
- Primality of `p`, base-point order `= L`, `d` non-square
  (Hisil-formula completeness hypotheses).
- Equivalence with `Rc.FFI.ed25519Verify` once `sha512` lands in FFI.
- `leNat (bytesLE k n) = n` for `n < 256^k` in general.
-/

namespace Rc.Ed25519Verify
/-- Field prime `p = 2^255 - 19`. -/
def p : Nat := 2 ^ 255 - 19

/-- Group order `L = 2^252 + 27742317777372353535851937790883648493`. -/
def L : Nat := 2 ^ 252 + 27742317777372353535851937790883648493

/-- Curve coefficient `d = -121665/121666 mod p`
`= 0x52036cee2b6ffe738cc740797779e89800700a4d4141d8ab75eb4dca135978a3`. -/
def d : Nat :=
  37095705934669439343138083508754565189542113879843219016388785533085940283555

/-- `2d mod p`, precomputed for the addition formula. -/
def d2 : Nat := (2 * d) % p

/-- `√(-1) mod p = 2^((p-1)/4) mod p` (either root works in decode;
pinned by `iConst_sq`). -/
def iConst : Nat :=
  19681161376707505956807079304988542015446066515923890162744021073123829784752

/-! ## Field arithmetic mod `p` (results normalized to `[0, p)`) -/

def fadd (a b : Nat) : Nat := (a + b) % p
def fneg (a : Nat) : Nat := (p - a % p) % p
def fsub (a b : Nat) : Nat := fadd a (fneg b)
def fmul (a b : Nat) : Nat := (a * b) % p

/-- Field inverse `a^(p-2) mod p` (`Nat.powMod`); `finv 0 = 0`, so
callers must exclude zero denominators. -/
def finv (a : Nat) : Nat := Nat.powMod a (p - 2) p

theorem d_correct : (121666 * d) % p = p - 121665 := by decide
theorem iConst_sq : fmul iConst iConst = p - 1 := by decide

/-! ## Little-endian conversion -/

/-- Little-endian value of a byte list (first byte least significant). -/
def leNat : List UInt8 → Nat
  | [] => 0
  | b :: bs => b.toNat + 256 * leNat bs

/-- `count` little-endian bytes of `n` (truncating above `256^count`). -/
def bytesLE : Nat → Nat → List UInt8
  | 0, _ => []
  | k + 1, n => (n % 256).toUInt8 :: bytesLE k (n / 256)

theorem bytesLE_length (k n : Nat) : (bytesLE k n).length = k := by
  induction k generalizing n with
  | zero => rfl
  | succ k ih => simp [bytesLE, ih]

/-! ## Extended coordinates `(X, Y, Z, T)`: `x=X/Z`, `y=Y/Z`, `T=XY/Z` -/

structure Point where
  x : Nat
  y : Nat
  z : Nat
  t : Nat
deriving DecidableEq, Repr

/-- Affine identity `(0, 1)` in extended form. -/
def identityPoint : Point := ⟨0, 1, 1, 0⟩
def fromAffine (x y : Nat) : Point := ⟨x, y, 1, fmul x y⟩

/-- Hisil addition (`add-2008-hwcd`) for twisted Edwards `a = -1`. -/
def addPoint (P Q : Point) : Point :=
  let A := fmul (fsub P.y P.x) (fsub Q.y Q.x)
  let B := fmul (fadd P.y P.x) (fadd Q.y Q.x)
  let C := fmul d2 (fmul P.t Q.t)
  let D := fmul 2 (fmul P.z Q.z)
  let E := fsub B A
  let F := fsub D C
  let G := fadd D C
  let H := fadd B A
  ⟨fmul E F, fmul G H, fmul F G, fmul E H⟩

/-- Hisil doubling (`dbl-2008-hwcd`) for twisted Edwards `a = -1`. -/
def doublePoint (P : Point) : Point :=
  let A := fmul P.x P.x
  let B := fmul P.y P.y
  let C := fmul 2 (fmul P.z P.z)
  let D := fneg A
  let E := fsub (fmul (fadd P.x P.y) (fadd P.x P.y)) (fadd A B)
  let G := fadd D B
  let F := fsub G C
  let H := fsub D B
  ⟨fmul E F, fmul G H, fmul F G, fmul E H⟩

/-- Projective equality: cross-multiplied `X₁Z₂=X₂Z₁ ∧ Y₁Z₂=Y₂Z₁`. -/
def pointEq (P Q : Point) : Bool :=
  (fmul P.x Q.z == fmul Q.x P.z) && (fmul P.y Q.z == fmul Q.y P.z)

/-- Low 255 bits of `n`, most significant first. Scalars `≥ 2^255`
are truncated; `verify` only feeds reduced scalars. -/
def scalarBits (n : Nat) : List Bool :=
  (List.range 255).reverse.map fun i => Nat.testBit n i

/-- Double-and-add fold over a bit list, MSB first (structural). -/
def scalarMulAux : List Bool → Point → Point → Point
  | [], acc, _ => acc
  | b :: bs, acc, P =>
      scalarMulAux bs (if b then addPoint (doublePoint acc) P else doublePoint acc) P

def scalarMul (n : Nat) (P : Point) : Point :=
  scalarMulAux (scalarBits n) identityPoint P

/-- Small order iff `[8]P = identity` (the cofactor is 8). -/
def isSmallOrder (P : Point) : Bool :=
  pointEq (doublePoint (doublePoint (doublePoint P))) identityPoint

theorem scalarMulAux_indep_false :
    ∀ (bs : List Bool) (acc P Q : Point), (∀ b ∈ bs, b = false) →
      scalarMulAux bs acc P = scalarMulAux bs acc Q := by
  intro bs
  induction bs with
  | nil => intro acc P Q _; rfl
  | cons b bs ih =>
      intro acc P Q h
      have hb : b = false := h b (by simp)
      have hbs : ∀ x ∈ bs, x = false := fun x hx => h x (by simp [hx])
      subst hb
      simp only [scalarMulAux]
      exact ih _ _ _ hbs

theorem scalarBits_zero_false {b : Bool} (hb : b ∈ scalarBits 0) : b = false := by
  simp [scalarBits] at hb
  obtain ⟨i, _, rfl⟩ := hb
  simp
set_option maxRecDepth 100000 in
theorem scalarMul_zero (P : Point) :
    pointEq (scalarMul 0 P) identityPoint = true := by
  have h := scalarMulAux_indep_false (scalarBits 0) identityPoint P identityPoint
    (fun b hb => scalarBits_zero_false hb)
  unfold scalarMul
  rw [h]
  decide

/-! ## Affine on-curve check: `-x² + y² = 1 + d·x²y² (mod p)` -/

def onCurveAffine (x y : Nat) : Bool :=
  let x2 := fmul x x
  let y2 := fmul y y
  fadd y2 (fneg (fadd x2 (fadd 1 (fmul d (fmul x2 y2))))) == 0

/-! ## Point decoding (RFC 8032 §5.1.3, strict) -/

/-- Decode 32 LE bytes: mask sign bit out of `y`, recover
`x² = (y²-1)/(d·y²+1)`, `x = (x²)^((p+3)/8)` with `√(-1)`
correction, choose root by sign bit, check the curve equation. -/
def decodePointBytes (l : List UInt8) : Option Point :=
  if l.length != 32 then none
  else
    let n := leNat l
    let y := n % 2 ^ 255
    let sign := if Nat.testBit n 255 then 1 else 0
    let y2 := fmul y y
    let den := fadd (fmul d y2) 1
    let xx := fmul (fsub y2 1) (finv den)
    let x0 := Nat.powMod xx ((p + 3) / 8) p
    let x1 := if fmul x0 x0 == xx then x0 else fmul x0 iConst
    let x := if x1 % 2 != sign then (p - x1) % p else x1
    if p ≤ y then none
    else if den == 0 then none
    else if fmul x1 x1 != xx then none
    else if x1 == 0 && sign == 1 then none
    else if !onCurveAffine x y then none
    else some (fromAffine x y)

/-- Decode a 32-byte point encoding. -/
def decodePoint (bs : ByteArray) : Option Point :=
  if bs.size != 32 then none
  else decodePointBytes bs.data.toList

/-! ## Point encoding (RFC 8032 §5.1.2) -/

/-- `y` little-endian, sign of `x` in the top bit; one inversion. -/
def encodePoint (P : Point) : ByteArray :=
  let zInv := finv P.z
  let xn := fmul P.x zInv
  let yn := fmul P.y zInv
  (bytesLE 32 (yn + (xn % 2) * 2 ^ 255)).toByteArray

theorem encodePoint_size (P : Point) : (encodePoint P).size = 32 := by
  simp [encodePoint, bytesLE_length]
/-! ## Base point `B` -/

def baseX : Nat :=
  15112221349535400772501151409588531511454012693041857206046113283949847762202
def baseY : Nat :=
  46316835694926478169428394003475163141307993866256225615783033603165251855960
def basePoint : Point := fromAffine baseX baseY
theorem base_on_curve : onCurveAffine baseX baseY = true := by decide
set_option maxRecDepth 100000 in
/-- Concrete decode∘encode roundtrip for `B` (general case: TODO). -/
theorem decode_encode_base :
    decodePoint (encodePoint basePoint) = some basePoint := by decide

/-! ## Verification -/

/-- First 32 bytes of a signature (the `R` encoding). -/
def rBytesOf (sig : ByteArray) : ByteArray :=
  (sig.data.toList.take 32).toByteArray

/-- Pure core with digest `H(R‖A‖M)` supplied: `S < L`, `A`/`R`
decode and are not small-order, cofactorless `[S]B = R + [H]A`. -/
def verifyCore (pub sig digest : ByteArray) : Bool :=
  if pub.size != 32 || sig.size != 64 || digest.size != 64 then false
  else
    let sigList := sig.data.toList
    match decodePoint pub, decodePointBytes (sigList.take 32) with
    | some A, some R =>
        let S := leNat (sigList.drop 32)
        let h := leNat digest.data.toList % L
        decide (S < L) && !isSmallOrder A && !isSmallOrder R &&
          pointEq (scalarMul S basePoint) (addPoint R (scalarMul h A))
    | _, _ => false

/-- Full verification with hash `H` (instantiate with the future
`Rc.FFI.sha512`; see module docstring). -/
def verify (H : ByteArray → ByteArray) (pub msg sig : ByteArray) : Bool :=
  verifyCore pub sig (H (rBytesOf sig ++ pub ++ msg))

theorem verifyCore_sound_sizes {pub sig digest : ByteArray}
    (h : verifyCore pub sig digest = true) :
    pub.size = 32 ∧ sig.size = 64 ∧ digest.size = 64 := by
  unfold verifyCore at h
  by_cases hs : pub.size != 32 || sig.size != 64 || digest.size != 64
  · rw [ite_eq_left hs] at h
    exact absurd h (by decide)
  · rw [ite_eq_right hs] at h
    simp at hs
    omega

/-! ## RFC 8032 TEST 1 (empty message) — concrete example.
Digest supplied literally, so no hash axiom is involved. Proved by
kernel `decide` (fast here); switching to `native_decide` would add
Lean's `ofReduceBool` axiom to this theorem alone — do not, unless
reported. -/

def testPub : ByteArray := ⟨#[0xd7, 0x5a, 0x98, 0x01, 0x82, 0xb1, 0x0a, 0xb7, 0xd5, 0x4b, 0xfe, 0xd3, 0xc9, 0x64, 0x07, 0x3a, 0x0e, 0xe1, 0x72, 0xf3, 0xda, 0xa6, 0x23, 0x25, 0xaf, 0x02, 0x1a, 0x68, 0xf7, 0x07, 0x51, 0x1a]⟩
def testSig : ByteArray := ⟨#[0xe5, 0x56, 0x43, 0x00, 0xc3, 0x60, 0xac, 0x72, 0x90, 0x86, 0xe2, 0xcc, 0x80, 0x6e, 0x82, 0x8a, 0x84, 0x87, 0x7f, 0x1e, 0xb8, 0xe5, 0xd9, 0x74, 0xd8, 0x73, 0xe0, 0x65, 0x22, 0x49, 0x01, 0x55, 0x5f, 0xb8, 0x82, 0x15, 0x90, 0xa3, 0x3b, 0xac, 0xc6, 0x1e, 0x39, 0x70, 0x1c, 0xf9, 0xb4, 0x6b, 0xd2, 0x5b, 0xf5, 0xf0, 0x59, 0x5b, 0xbe, 0x24, 0x65, 0x51, 0x41, 0x43, 0x8e, 0x7a, 0x10, 0x0b]⟩
/-- `SHA512(R‖A‖"")` for TEST 1 (hash supplied as data). -/
def testDigest : ByteArray := ⟨#[0x27, 0x71, 0x06, 0x2b, 0x6b, 0x53, 0x6f, 0xe7, 0xff, 0xbd, 0xda, 0x03, 0x20, 0xc3, 0x82, 0x7b, 0x03, 0x5d, 0xf1, 0x0d, 0x28, 0x4d, 0xf3, 0xf0, 0x82, 0x22, 0xf0, 0x4d, 0xbc, 0xa7, 0xa4, 0xc2, 0x0e, 0xf1, 0x5b, 0xdc, 0x98, 0x8a, 0x22, 0xc7, 0x20, 0x74, 0x11, 0x37, 0x7c, 0x33, 0xf2, 0xac, 0x09, 0xb1, 0xe8, 0x6a, 0x04, 0x62, 0x34, 0x28, 0x37, 0x68, 0xee, 0x7b, 0xa0, 0x3c, 0x0e, 0x9f]⟩

set_option maxRecDepth 100000 in
theorem rfc8032_test1 : verifyCore testPub testSig testDigest = true := by decide
end Rc.Ed25519Verify
