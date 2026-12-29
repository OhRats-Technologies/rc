import Rc.UpdateAdmission

/-!
Pure ustar header parser + archive validation (installer / native-download
boundary): archive *parsing decisions* live here in Lean, extraction stays in
the native shim, which feeds `parseTarHeader` one 512-byte block at a time
and applies `toUpdateEntry` before `Rc.UpdateAdmission.entriesSafe`.

Imports `Rc.UpdateAdmission` only (which transitively imports `Rc.FFI` and
`Rc.Effects`); this module itself uses no FFI axioms.

Decisions (per task spec):
- Strict magic: bytes 257..263 must be exactly `"ustar\0"`; the GNU
  `"ustar "` variant is rejected. Version bytes 263..265 are ignored.
- Names (name field 0..100, linkname 157..257, prefix 345..500) are
  printable ASCII (32..126) terminated by NUL or by end-of-field; bytes
  after the first NUL are ignored. Non-ASCII/control bytes → `none`.
- `parseOctal`: leading spaces skipped, then octal digits, then a NUL/space
  terminator ends the field (rest of field ignored). No digits, or a
  non-octal digit before the terminator, → `none`. No overflow cap: `Nat`
  is arbitrary precision and field widths bound values (≤ 8^12).
- Checksum: stored octal value (bytes 148..156) must equal the sum of all
  512 bytes with bytes 148..156 counted as spaces (0x20). Base-256 binary
  numeric fields are rejected (octal only, as specified).
- `toUpdateEntry`: `pathSafe` gate (from `UpdateAdmission`); link types
  `'1'`/`'2'` are flagged `isLink = true` so `entriesSafe` rejects them;
  directory type `'5'` with nonzero size → `none`.

TODO proofs: field-slice characterisation of `parseTarHeader` beyond the
concrete `testBlock` cases (by `decide`); `parseOctal` soundness/completeness
vs. the spec above (examples only).
TODO integration: unsupported typeflags (`'3'`,`'4'`,`'6'`,`'7'`, pax/GNU
extended headers `'x'`/`'L'`/`'g'`) currently pass `toUpdateEntry` as
non-link entries — the shim must extract only regular files/directories, or
a follow-up should reject them here; multi-block archive iteration (skipping
data blocks, longname handling) is shim/follow-up work; directory names with
a trailing `/` are rejected by the `pathSafe` gate as specified (normalize
in the shim if real archives use `dir/`); UTF-8 names are rejected by the
printable-ASCII rule.
-/
namespace Rc.TarParse

/-- One parsed ustar header block. `typeflag` is the raw byte (`'0'` = 48
regular, `'1'`/`'2'` links, `'5'` directory). -/
structure TarEntry where
  name : String
  size : Nat
  mode : Nat
  typeflag : UInt8
  linkname : String
deriving DecidableEq, Repr

/-- Fixed-width field slice: `len` bytes starting at `start`. -/
def sliceBytes (bs : List UInt8) (start len : Nat) : List UInt8 :=
  (bs.drop start).take len

/-- Optional byte at `i` (no proof obligation; `none` past the end). -/
def byteAt (bs : List UInt8) (i : Nat) : Option UInt8 :=
  (bs.drop i).head?

/-- Fold: skip leading spaces, accumulate octal digits, stop at the first
NUL/space once at least one digit was seen. -/
def parseOctalAux : List UInt8 → Nat → Bool → Option Nat
  | [], acc, seen => if seen then some acc else none
  | b :: bs, acc, seen =>
      if b == 0 then (if seen then some acc else none)
      else if b == 32 then
        if seen then some acc else parseOctalAux bs acc false
      else if 48 <= b.toNat && b.toNat <= 55 then
        parseOctalAux bs (acc * 8 + (b.toNat - 48)) true
      else none

/-- Parse a ustar octal numeric field (see module docstring). -/
def parseOctal (bs : List UInt8) : Option Nat :=
  parseOctalAux bs 0 false

/-- Fold: printable ASCII until NUL or end-of-field. -/
def parseNameAux : List UInt8 → List Char → Option String
  | [], acc => some (String.ofList acc.reverse)
  | b :: bs, acc =>
      if b == 0 then some (String.ofList acc.reverse)
      else if 32 <= b.toNat && b.toNat <= 126 then
        parseNameAux bs (Char.ofNat b.toNat :: acc)
      else none

/-- Parse a NUL-terminated printable-ASCII name field. -/
def parseNameField (bs : List UInt8) : Option String :=
  parseNameAux bs []

/-- The strict ustar magic: `"ustar\0"` (version bytes not included). -/
def ustarMagic : List UInt8 := [117, 115, 116, 97, 114, 0]

/-- True iff bytes 257..263 are exactly `"ustar\0"`. -/
def magicOk (bs : List UInt8) : Bool :=
  decide (sliceBytes bs 257 6 = ustarMagic)

/-- Sum of all bytes with the checksum field (148 ≤ i < 156) counted as
spaces (0x20), by index replacement. -/
def checksumSumAux : List UInt8 → Nat → Nat → Nat
  | [], _, acc => acc
  | b :: bs, i, acc =>
      checksumSumAux bs (i + 1)
        (acc + (if 148 <= i ∧ i < 156 then 32 else b.toNat))

/-- The ustar checksum sum over a block. -/
def checksumSum (bs : List UInt8) : Nat :=
  checksumSumAux bs 0 0

/-- True iff the stored octal checksum (bytes 148..156) parses and equals
`checksumSum bs`. -/
def checksumValid (bs : List UInt8) : Bool :=
  match parseOctal (sliceBytes bs 148 8) with
  | some stored => decide (stored = checksumSum bs)
  | none => false

/-- Parse one 512-byte ustar header block. Length, checksum, and magic are
checked before any field is trusted. Prefix (345..500) is joined verbatim:
nonempty prefix yields `prefix ++ "/" ++ name`. -/
def parseTarHeader (bs : List UInt8) : Option TarEntry :=
  if bs.length = 512 then
    if checksumValid bs then
      if magicOk bs then
        match parseNameField (sliceBytes bs 0 100),
              parseOctal (sliceBytes bs 100 8),
              parseOctal (sliceBytes bs 124 12),
              byteAt bs 156,
              parseNameField (sliceBytes bs 157 100),
              parseNameField (sliceBytes bs 345 155) with
        | some rawName, some mode, some size, some typeflag,
            some linkname, some pfx =>
          some ⟨if pfx.isEmpty then rawName
                else pfx ++ "/" ++ rawName,
                size, mode, typeflag, linkname⟩
        | _, _, _, _, _, _ => none
      else none
    else none
  else none

/-- Link typeflags: `'1'` (hard link, 49) and `'2'` (symlink, 50). -/
def isLinkType (typeflag : UInt8) : Bool :=
  typeflag == 49 || typeflag == 50

/-- Convert to an `UpdateAdmission.Entry`: directory (`'5'`) with nonzero
size is rejected, unsafe paths are rejected by the `pathSafe` gate, and
link types are flagged `isLink = true` (so `entriesSafe` rejects them). -/
def toUpdateEntry (e : TarEntry) : Option Rc.UpdateAdmission.Entry :=
  if e.typeflag = 53 ∧ e.size ≠ 0 then none
  else if Rc.UpdateAdmission.pathSafe e.name then
    some ⟨e.name, e.size, isLinkType e.typeflag⟩
  else none

/-- `n` zero bytes (test-fixture helper). -/
def zeroBytes (n : Nat) : List UInt8 := List.replicate n 0

/-- An `n`-byte octal field of value 0: `n-1` ASCII `'0'` digits + NUL. -/
def octalZeroField (n : Nat) : List UInt8 :=
  List.replicate (n - 1) 48 ++ [0]

/-- Replace bytes `[start, start + repl.length)` of `bs` by `repl`. -/
def replaceRange (bs : List UInt8) (start : Nat) (repl : List UInt8) :
    List UInt8 :=
  bs.take start ++ repl ++ bs.drop (start + repl.length)

/-- ASCII byte for an octal digit value 0..7 (48 for anything else). -/
def octDigitByte : Nat → UInt8
  | 0 => 48
  | 1 => 49
  | 2 => 50
  | 3 => 51
  | 4 => 52
  | 5 => 53
  | 6 => 54
  | 7 => 55
  | _ => 48

/-- The 8-byte checksum field encoding `n`: six octal digits, NUL, space. -/
def chksumField (n : Nat) : List UInt8 :=
  [octDigitByte ((n / 32768) % 8), octDigitByte ((n / 4096) % 8),
   octDigitByte ((n / 512) % 8), octDigitByte ((n / 64) % 8),
   octDigitByte ((n / 8) % 8), octDigitByte (n % 8), 0, 32]

/-- A concrete 512-byte header shape: name `"a"`, mode 0644, size 0,
typeflag `'0'`, magic `"ustar\0"`, with the checksum field left as spaces
(as counted by `checksumSum`). -/
def testBlockBase : List UInt8 :=
  ([97] ++ zeroBytes 99) ++          -- 0..100   name "a"
  [48, 48, 48, 48, 54, 52, 52, 0] ++  -- 100..108 mode 0644 (= 420)
  octalZeroField 8 ++                 -- 108..116 uid 0
  octalZeroField 8 ++                 -- 116..124 gid 0
  octalZeroField 12 ++                -- 124..136 size 0
  octalZeroField 12 ++                -- 136..148 mtime 0
  List.replicate 8 32 ++              -- 148..156 chksum (spaces placeholder)
  [48] ++                             -- 156      typeflag '0'
  zeroBytes 100 ++                    -- 157..257 linkname ""
  [117, 115, 116, 97, 114, 0] ++      -- 257..263 magic "ustar\0"
  [48, 48] ++                         -- 263..265 version "00"
  zeroBytes 32 ++ zeroBytes 32 ++     -- uname, gname
  octalZeroField 8 ++                 -- devmajor 0
  octalZeroField 8 ++                 -- devminor 0
  zeroBytes 155 ++                    -- 345..500 prefix ""
  zeroBytes 12                        -- 500..512 padding

/-- `testBlockBase` with its real checksum field filled in. The checksum
sum is unaffected by the replacement (those bytes count as spaces), so
`checksumValid testBlock` holds. -/
def testBlock : List UInt8 :=
  replaceRange testBlockBase 148 (chksumField (checksumSum testBlockBase))

theorem parse_total (bs : List UInt8) :
    (∃ e, parseTarHeader bs = some e) ∨ parseTarHeader bs = none := by
  cases h : parseTarHeader bs with
  | none => exact Or.inr rfl
  | some e => exact Or.inl ⟨e, rfl⟩

theorem parse_requires_512 (bs : List UInt8) (h : bs.length ≠ 512) :
    parseTarHeader bs = none := by
  simp [parseTarHeader, h]

theorem parse_octal_examples :
    parseOctal [48, 48, 48, 48, 54, 52, 52, 0] = some 420 ∧
    parseOctal [32, 32, 48, 48, 55, 0] = some 7 ∧
    parseOctal [49, 50, 32, 99] = some 10 ∧
    parseOctal ([] : List UInt8) = none ∧
    parseOctal [0] = none ∧
    parseOctal [32, 32] = none ∧
    parseOctal [56] = none ∧
    parseOctal [49, 56] = none := by
  decide

set_option maxRecDepth 8192 in
theorem checksum_self_example :
    parseTarHeader testBlock = some ⟨"a", 0, 420, 48, ""⟩ ∧
      checksumValid testBlock := by
  decide

set_option maxRecDepth 8192 in
theorem bad_checksum_rejected :
    parseTarHeader (List.set testBlock 0 98) = none := by
  decide

theorem toUpdateEntry_links_flagged (e : TarEntry) (h : e.typeflag = 50)
    (hp : Rc.UpdateAdmission.pathSafe e.name = true) :
    toUpdateEntry e = some ⟨e.name, e.size, true⟩ := by
  simp [toUpdateEntry, isLinkType, h, hp]

theorem toUpdateEntry_dir_size_rejected (e : TarEntry)
    (h : e.typeflag = 53) (hs : e.size ≠ 0) :
    toUpdateEntry e = none := by
  simp [toUpdateEntry, h, hs]

end Rc.TarParse
