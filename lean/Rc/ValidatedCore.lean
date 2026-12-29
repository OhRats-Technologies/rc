import Rc.FFI
import Rc.Effects
import Rc.CryptoVerify

/-!
Validated subtype constructors for the RC Lean runtime. Bad states are
unrepresentable as `Subtype`s: invalid ports, empty/bad-char IDs,
uppercase/wrong-length hex digests, empty intervals, generations at/past
the bound, over-cap bytes, and zero segment numbers cannot be built.
Smart constructors are total `Option` functions, so downstream code reads
invariants off constructor fields (`x.property`) instead of re-checking.
Alignments: `GenBounded` bound `1073741824` is `LockAuthority.MAXGEN`
(`1024*1024*1024`, duplicated here per the swarm no-sibling-imports rule);
`SegSeq` starts at `1` as in `ControlSession`; `HexDigest64` is
lowercase-only so uppercase fails closed vs `CryptoVerify.hexEncode`.

TODO proofs: unify `1073741824` with `LockAuthority.MAXGEN` at composition
time; hex decoding/injectivity of `hexEncode` (inherited TODO there);
no `Char`-alphanumeric characterization of `isIdChar` beyond its ranges;
no wall-clock wrap bound on `Interval` endpoints (raw Nat `Time`).
-/

namespace Rc.ValidatedCore

/-! ## NonEmptyId: nonempty `[A-Za-z0-9_-]` strings -/
/-- One ID char (`A`–`Z`, `a`–`z`, `0`–`9`, `_`, `-`) as a total Bool. -/
abbrev isIdChar (c : Char) : Bool :=
  decide (('A'.toNat ≤ c.toNat ∧ c.toNat ≤ 'Z'.toNat) ∨
    ('a'.toNat ≤ c.toNat ∧ c.toNat ≤ 'z'.toNat) ∨
    ('0'.toNat ≤ c.toNat ∧ c.toNat ≤ '9'.toNat) ∨ c = '_' ∨ c = '-')
/-- Every character of `s` is an ID character. -/
abbrev validIdChars (s : String) : Prop := ∀ c ∈ s.toList, isIdChar c = true
theorem validIdChars_iff_all (s : String) :
    validIdChars s ↔ s.toList.all isIdChar = true := List.all_eq_true.symm
abbrev NonEmptyId := {s : String // s ≠ "" ∧ validIdChars s}
def mkNonEmptyId (s : String) : Option NonEmptyId :=
  if h : s ≠ "" ∧ validIdChars s then some ⟨s, h⟩ else none
theorem nonEmptyId_ne (x : NonEmptyId) : x.val ≠ "" := x.property.1
theorem nonEmptyId_chars (x : NonEmptyId) : validIdChars x.val := x.property.2
theorem mkNonEmptyId_sound {s : String} {x : NonEmptyId}
    (h : mkNonEmptyId s = some x) : x.val = s ∧ s ≠ "" ∧ validIdChars s := by
  unfold mkNonEmptyId at h; split at h
  · rename_i hv; injection h with hx; subst hx; exact ⟨rfl, hv⟩
  · simp at h
theorem mkNonEmptyId_isSome_iff (s : String) :
    (mkNonEmptyId s).isSome = true ↔ s ≠ "" ∧ validIdChars s := by
  by_cases h : s ≠ "" ∧ validIdChars s <;> simp [mkNonEmptyId, h]
example : (mkNonEmptyId "").isSome = false := rfl
example : (mkNonEmptyId "dev-1_X").isSome = true := rfl
example : (mkNonEmptyId "a b").isSome = false := rfl

/-! ## Port: `1 ≤ n ≤ 65535` -/
abbrev Port := {n : Nat // 1 ≤ n ∧ n ≤ 65535}
def mkPort (n : Nat) : Option Port :=
  if h : 1 ≤ n ∧ n ≤ 65535 then some ⟨n, h⟩ else none
theorem port_bounds (p : Port) : 1 ≤ p.val ∧ p.val ≤ 65535 := p.property
theorem mkPort_sound {n : Nat} {p : Port} (h : mkPort n = some p) :
    p.val = n ∧ 1 ≤ n ∧ n ≤ 65535 := by
  unfold mkPort at h; split at h
  · rename_i hv; injection h with hp; subst hp; exact ⟨rfl, hv⟩
  · simp at h
theorem mkPort_isSome_iff (n : Nat) :
    (mkPort n).isSome = true ↔ 1 ≤ n ∧ n ≤ 65535 := by
  by_cases h : 1 ≤ n ∧ n ≤ 65535 <;> simp [mkPort, h]
/-- The valid port `n`, or `dflt` when `n` is not a port. -/
def portOrDefault (n : Nat) (dflt : Port) : Port := (mkPort n).getD dflt
theorem portOrDefault_of_valid {n : Nat} (hv : 1 ≤ n ∧ n ≤ 65535)
    (dflt : Port) : (portOrDefault n dflt).val = n := by
  simp [portOrDefault, mkPort, hv]
theorem portOrDefault_of_invalid {n : Nat} (hv : ¬ (1 ≤ n ∧ n ≤ 65535))
    (dflt : Port) : (portOrDefault n dflt).val = dflt.val := by
  simp [portOrDefault, mkPort, hv]
example : mkPort 0 = none := rfl
example : mkPort 65535 = some ⟨65535, by decide⟩ := rfl
example : (portOrDefault 0 ⟨443, by decide⟩).val = 443 := rfl
example : (portOrDefault 80 ⟨443, by decide⟩).val = 80 := rfl

/-! ## HexDigest64: 64 lowercase hex chars -/
/-- A lowercase hex char: `0`–`9` or `a`–`f` (code-point ranges). -/
abbrev isHexChar (c : Char) : Prop :=
  ('0'.toNat ≤ c.toNat ∧ c.toNat ≤ '9'.toNat) ∨
  ('a'.toNat ≤ c.toNat ∧ c.toNat ≤ 'f'.toNat)
theorem hexDigit_isHex {n : Nat} (hn : n < 16) :
    isHexChar (CryptoVerify.hexDigit n) := by
  have h : n = 0 ∨ n = 1 ∨ n = 2 ∨ n = 3 ∨ n = 4 ∨ n = 5 ∨ n = 6 ∨ n = 7 ∨
      n = 8 ∨ n = 9 ∨ n = 10 ∨ n = 11 ∨ n = 12 ∨ n = 13 ∨ n = 14 ∨ n = 15 := by
    omega
  rcases h with rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl |
    rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl <;> decide
theorem hexEncodeChars_isHex (l : List UInt8) (c : Char)
    (h : c ∈ CryptoVerify.hexEncodeChars l) : isHexChar c := by
  have hb : ∀ byte : UInt8, byte.toNat < 256 := fun byte => by
    have hlt := UInt8.toNat_lt byte; omega
  induction l with
  | nil => simp [CryptoVerify.hexEncodeChars] at h
  | cons byte rest ih =>
      simp only [CryptoVerify.hexEncodeChars, List.mem_cons] at h
      rcases h with rfl | rfl | h
      · exact hexDigit_isHex (by have := hb byte; omega)
      · exact hexDigit_isHex (by omega)
      · exact ih h
/-- `CryptoVerify.hexEncode` output is all lowercase hex chars. -/
theorem hexEncode_isHex (bs : ByteArray) :
    ∀ c ∈ (CryptoVerify.hexEncode bs).toList, isHexChar c := by
  intro c hc; unfold CryptoVerify.hexEncode at hc
  rw [String.toList_ofList] at hc; exact hexEncodeChars_isHex _ c hc
abbrev HexDigest64 :=
  {s : String // s.length = 64 ∧ ∀ c ∈ s.toList, isHexChar c}
def mkHexDigest (s : String) : Option HexDigest64 :=
  if h : s.length = 64 ∧ ∀ c ∈ s.toList, isHexChar c then some ⟨s, h⟩ else none
theorem hexDigest_length (h : HexDigest64) : h.val.length = 64 := h.property.1
theorem hexDigest_chars (h : HexDigest64) :
    ∀ c ∈ h.val.toList, isHexChar c := h.property.2
/-- No uppercase-hex letter (`A`–`F`) occurs in a digest: the predicate
admits only `0`–`9`/`a`–`f`, ranges disjoint from `A`–`F` by code point. -/
theorem hexDigest_no_uppercase_range (h : HexDigest64) {c : Char}
    (hc : 'A'.toNat ≤ c.toNat ∧ c.toNat ≤ 'F'.toNat) : c ∉ h.val.toList := by
  intro hmem; have hhex := h.property.2 c hmem
  change (65 : Nat) ≤ c.toNat ∧ c.toNat ≤ 70 at hc
  change ((48 : Nat) ≤ c.toNat ∧ c.toNat ≤ 57) ∨
    ((97 : Nat) ≤ c.toNat ∧ c.toNat ≤ 102) at hhex
  rcases hhex with ⟨h1, h2⟩ | ⟨h1, h2⟩ <;> omega
theorem hexDigest_no_uppercase (h : HexDigest64) : 'A' ∉ h.val.toList :=
  hexDigest_no_uppercase_range h (by decide)
theorem mkHexDigest_sound {s : String} {h : HexDigest64}
    (hdig : mkHexDigest s = some h) :
    h.val = s ∧ s.length = 64 ∧ ∀ c ∈ s.toList, isHexChar c := by
  unfold mkHexDigest at hdig; split at hdig
  · rename_i hv; injection hdig with hx; subst hx; exact ⟨rfl, hv⟩
  · simp at hdig
theorem mkHexDigest_isSome_iff (s : String) :
    (mkHexDigest s).isSome = true ↔ s.length = 64 ∧ ∀ c ∈ s.toList, isHexChar c := by
  by_cases h : s.length = 64 ∧ ∀ c ∈ s.toList, isHexChar c <;> simp [mkHexDigest, h]
/-- SHA-256 of `bs` as a `HexDigest64`: `FFI.sha256_len` (32 bytes) via
`CryptoVerify.hexEncode_length` gives 64 chars; `hexEncode_isHex` the rest. -/
noncomputable def hexDigestOfSha256 (bs : ByteArray) : HexDigest64 :=
  ⟨CryptoVerify.hexEncode (Rc.FFI.sha256 bs), by
    refine ⟨?_, hexEncode_isHex _⟩
    rw [CryptoVerify.hexEncode_length, Rc.FFI.sha256_len]⟩
theorem hexDigestOfSha256_val (bs : ByteArray) :
    (hexDigestOfSha256 bs).val = CryptoVerify.hexEncode (Rc.FFI.sha256 bs) := rfl
example : (mkHexDigest "").isSome = false := rfl
example : (mkHexDigest (String.ofList (List.replicate 64 'a'))).isSome = true := rfl
example : (mkHexDigest (String.ofList (List.replicate 64 'A'))).isSome = false := rfl

/-! ## Interval: `lo < hi` by construction -/
/-- A nonempty time interval; `lo < hi` is a field, so empty/reversed
intervals are unrepresentable. -/
structure Interval where
  lo : Time
  hi : Time
  lo_lt_hi : lo < hi
def mkInterval (lo hi : Time) : Option Interval :=
  if h : lo < hi then some ⟨lo, hi, h⟩ else none
theorem interval_bounds (i : Interval) : i.lo < i.hi := i.lo_lt_hi
theorem mkInterval_sound {lo hi : Time} {i : Interval}
    (h : mkInterval lo hi = some i) : i.lo = lo ∧ i.hi = hi ∧ lo < hi := by
  unfold mkInterval at h; split at h
  · rename_i hv; injection h with hi_eq; subst hi_eq; exact ⟨rfl, rfl, hv⟩
  · simp at h
theorem mkInterval_isSome_iff (lo hi : Time) :
    (mkInterval lo hi).isSome = true ↔ lo < hi := by
  by_cases h : lo < hi <;> simp [mkInterval, h]
/-- Midpoint `(lo + hi) / 2` (Nat division; total). Bounds are proved for
plain `Nat`s (`omega` does not see `Time`-typed atoms), then applied. -/
def midPoint (i : Interval) : Time := (i.lo + i.hi) / 2
theorem midPoint_bounds_nat {lo hi : Nat} (h : lo < hi) :
    lo ≤ (lo + hi) / 2 ∧ (lo + hi) / 2 < hi := by omega
theorem midPoint_bounds (i : Interval) :
    i.lo ≤ midPoint i ∧ midPoint i < i.hi :=
  midPoint_bounds_nat i.lo_lt_hi
example : (mkInterval 10 2).isSome = false := rfl
example : midPoint ⟨2, 10, by decide⟩ = 6 := rfl

/-! ## GenBounded: generation `< 1073741824` (= `MAXGEN`) -/
abbrev GenBounded := {g : Nat // g < 1073741824}
def mkGen (g : Nat) : Option GenBounded :=
  if h : g < 1073741824 then some ⟨g, h⟩ else none
theorem gen_lt_bound (g : GenBounded) : g.val < 1073741824 := g.property
theorem mkGen_sound {g : Nat} {x : GenBounded} (h : mkGen g = some x) :
    x.val = g ∧ g < 1073741824 := by
  unfold mkGen at h; split at h
  · rename_i hv; injection h with hx; subst hx; exact ⟨rfl, hv⟩
  · simp at h
theorem mkGen_isSome_iff (g : Nat) :
    (mkGen g).isSome = true ↔ g < 1073741824 := by
  by_cases h : g < 1073741824 <;> simp [mkGen, h]
/-- Checked successor: `none` at the boundary instead of wrapping. -/
def succGen (g : GenBounded) : Option GenBounded := mkGen (g.val + 1)
theorem succGen_sound {g x : GenBounded} (h : succGen g = some x) :
    x.val = g.val + 1 ∧ x.val < 1073741824 := by
  unfold succGen at h; obtain ⟨h1, h2⟩ := mkGen_sound h
  exact ⟨h1, by rw [h1]; exact h2⟩
theorem succGen_isSome_iff (g : GenBounded) :
    (succGen g).isSome = true ↔ g.val + 1 < 1073741824 := by
  unfold succGen; exact mkGen_isSome_iff _
/-- At `MAXGEN - 1` there is no successor: exhaustion, never wraparound. -/
theorem succ_none_at_boundary {g : GenBounded}
    (h : g.val = 1073741824 - 1) : succGen g = none := by
  unfold succGen mkGen
  rw [dite_eq_right (by omega : ¬ (g.val + 1 < 1073741824))]
example : succGen ⟨1073741823, by decide⟩ = none := succ_none_at_boundary rfl
example : (succGen ⟨1073741822, by decide⟩).isSome = true := rfl
example : (mkGen 1073741824).isSome = false := rfl

/-! ## BoundedBytes: byte arrays of size `≤ cap` -/
abbrev BoundedBytes (cap : Nat) := {b : ByteArray // b.size ≤ cap}
def mkBoundedBytes (cap : Nat) (b : ByteArray) : Option (BoundedBytes cap) :=
  if h : b.size ≤ cap then some ⟨b, h⟩ else none
theorem boundedBytes_size_le {cap : Nat} (x : BoundedBytes cap) :
    x.val.size ≤ cap := x.property
theorem mkBoundedBytes_sound {cap : Nat} {b : ByteArray} {x : BoundedBytes cap}
    (h : mkBoundedBytes cap b = some x) : x.val = b ∧ b.size ≤ cap := by
  unfold mkBoundedBytes at h; split at h
  · rename_i hv; injection h with hx; subst hx; exact ⟨rfl, hv⟩
  · simp at h
theorem mkBoundedBytes_isSome_iff (cap : Nat) (b : ByteArray) :
    (mkBoundedBytes cap b).isSome = true ↔ b.size ≤ cap := by
  by_cases h : b.size ≤ cap <;> simp [mkBoundedBytes, h]
def emptyBoundedBytes (cap : Nat) : BoundedBytes cap := ⟨ByteArray.empty, by simp⟩
/-- Append `extra` iff the result still fits under `cap`. -/
def checkedAppend (cap : Nat) (x : BoundedBytes cap) (extra : ByteArray) :
    Option (BoundedBytes cap) :=
  mkBoundedBytes cap (x.val ++ extra)
theorem checkedAppend_sound {cap : Nat} {x : BoundedBytes cap}
    {extra : ByteArray} {y : BoundedBytes cap}
    (h : checkedAppend cap x extra = some y) :
    y.val = x.val ++ extra ∧ y.val.size ≤ cap := by
  unfold checkedAppend at h; obtain ⟨h1, h2⟩ := mkBoundedBytes_sound h
  exact ⟨h1, by rw [h1]; exact h2⟩
theorem checkedAppend_size_le {cap : Nat} {x : BoundedBytes cap}
    {extra : ByteArray} {y : BoundedBytes cap}
    (h : checkedAppend cap x extra = some y) : y.val.size ≤ cap :=
  (checkedAppend_sound h).2
theorem checkedAppend_isSome_iff (cap : Nat) (x : BoundedBytes cap)
    (extra : ByteArray) :
    (checkedAppend cap x extra).isSome = true ↔ x.val.size + extra.size ≤ cap := by
  unfold checkedAppend; rw [mkBoundedBytes_isSome_iff]; simp
example : (checkedAppend 3 ⟨[97, 98].toByteArray, by decide⟩
    [99].toByteArray).isSome = true := rfl
example : (checkedAppend 2 ⟨[97].toByteArray, by decide⟩
    [98, 99].toByteArray).isSome = false := rfl

/-! ## SegSeq: start-at-1 sequence numbers (`0 < n`) -/
abbrev SegSeq := {n : Nat // 0 < n}
def startSeg : SegSeq := ⟨1, by decide⟩
def mkSeg (n : Nat) : Option SegSeq :=
  if h : 0 < n then some ⟨n, h⟩ else none
theorem segSeq_pos (s : SegSeq) : 0 < s.val := s.property
theorem mkSeg_sound {n : Nat} {x : SegSeq} (h : mkSeg n = some x) :
    x.val = n ∧ 0 < n := by
  unfold mkSeg at h; split at h
  · rename_i hv; injection h with hx; subst hx; exact ⟨rfl, hv⟩
  · simp at h
theorem mkSeg_isSome_iff (n : Nat) : (mkSeg n).isSome = true ↔ 0 < n := by
  by_cases h : 0 < n <;> simp [mkSeg, h]
/-- Next sequence number; positivity preserved by construction. -/
def nextSeg (s : SegSeq) : SegSeq := ⟨s.val + 1, by omega⟩
theorem nextSeg_val (s : SegSeq) : (nextSeg s).val = s.val + 1 := rfl
theorem nextSeg_pos (s : SegSeq) : 0 < (nextSeg s).val := (nextSeg s).property
theorem nextSeg_gt (s : SegSeq) : s.val < (nextSeg s).val := by
  rw [nextSeg_val]; omega
example : startSeg.val = 1 := rfl
example : (nextSeg startSeg).val = 2 := rfl
example : (mkSeg 0).isSome = false := rfl

end Rc.ValidatedCore
