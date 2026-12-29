import Rc.CryptoVerify

/-!
Strict DER ECDSA parsing for WebAuthn ES256 (`CryptoVerify`'s DER TODO):
`SEQUENCE` (`0x30`) of exactly two minimal positive `INTEGER`s (`0x02`),
all lengths exact (no trailing bytes), length bytes short-form only
(`≥ 0x80` rejected; valid P-256 DER here is ≤ 72 bytes). INTEGER content:
first byte `< 0x80`, or `0x00` with second byte `≥ 0x80` (non-minimal
leading `0x00` and negative first byte `≥ 0x80` rejected); single `0x00`
is DER zero. `parseDerSigBytes` is the `ByteArray` boundary.

TODO proofs: parse-ok plus input ≤ 142 bytes does *not* imply
`r < 2^256` (33-byte integer starting `0x01` fits in 72 bytes, yet
`≥ 2^256`); proved: `parse_rng_lt`, `parse_ok_len_le`, `validEs256Sig_lt`.
`encodeDerSig` correct only for `r, s < 256^32` (fuel-32 `bytesBE`).
-/
namespace Rc.DerSigParse

def beNat : List UInt8 → Nat
  | [] => 0
  | b :: bs => b.toNat * 256 ^ bs.length + beNat bs

theorem beNat_append (xs ys : List UInt8) :
    beNat (xs ++ ys) = beNat xs * 256 ^ ys.length + beNat ys := by
  induction xs with
  | nil => simp [beNat]
  | cons b xs ih =>
      simp only [beNat, List.cons_append, List.length_append, ih, Nat.pow_add,
        Nat.add_mul, Nat.mul_assoc, Nat.add_assoc]

theorem beNat_lt_pow (bs : List UInt8) : beNat bs < 2 ^ (8 * bs.length) := by
  have aux : ∀ bs : List UInt8, beNat bs < 256 ^ bs.length := by
    intro bs
    induction bs with
    | nil => simp [beNat]
    | cons b bs ih =>
        have hb : b.toNat ≤ 255 := by have h := UInt8.toNat_lt b; omega
        simp only [beNat, List.length_cons, Nat.pow_succ]
        have hle : (b.toNat + 1) * 256 ^ bs.length ≤ 256 * 256 ^ bs.length :=
          Nat.mul_le_mul_right _ (by omega)
        rw [Nat.add_mul, Nat.one_mul, Nat.mul_comm 256 (256 ^ bs.length)] at hle
        omega
  rw [show (2 : Nat) ^ (8 * bs.length) = 256 ^ bs.length by rw [Nat.pow_mul]]
  exact aux bs

theorem toUInt8_toNat_of_lt {n : Nat} (h : n < 256) : n.toUInt8.toNat = n := by
  simp [Nat.toUInt8, h]

def validIntBytes : List UInt8 → Bool
  | [] => false
  | [b] => b.toNat < 128
  | b :: c :: _ => (b.toNat < 128 ∧ b.toNat ≠ 0) ∨ (b.toNat = 0 ∧ 128 ≤ c.toNat)

def parseInt : List UInt8 → Option (Nat × List UInt8)
  | tag :: lenB :: rest =>
      if tag == 0x02 then
        if lenB.toNat == 0 || 128 ≤ lenB.toNat || rest.length < lenB.toNat then
          none
        else if validIntBytes (rest.take lenB.toNat) then
          some (beNat (rest.take lenB.toNat), rest.drop lenB.toNat)
        else none
      else none
  | _ => none

theorem parseInt_some_spec {bs : List UInt8} {v : Nat} {leftover : List UInt8}
    (h : parseInt bs = some (v, leftover)) :
    ∃ (intBytes : List UInt8) (lenB : UInt8),
      bs = 0x02 :: lenB :: (intBytes ++ leftover) ∧
      intBytes.length ≤ bs.length ∧ v = beNat intBytes := by
  cases bs with
  | nil => simp [parseInt] at h
  | cons tag bs =>
    cases bs with
    | nil => simp [parseInt] at h
    | cons lenB rest =>
      simp only [parseInt] at h
      split at h
      · split at h
        · simp at h
        · split at h
          · rename_i htag hlen hvalid
            simp at hlen
            obtain ⟨⟨-, -⟩, hlenle⟩ := hlen
            simp at h
            obtain ⟨hv, hleft⟩ := h
            have htag2 : tag = 0x02 := by simpa using htag
            have hrest : rest = rest.take lenB.toNat ++ leftover := by rw [← hleft]; exact (List.take_append_drop lenB.toNat rest).symm
            have htake : (rest.take lenB.toNat).length = lenB.toNat := List.length_take_of_le hlenle
            refine ⟨rest.take lenB.toNat, lenB, ?_, ?_, hv.symm⟩
            · simp only [htag2, List.cons.injEq, true_and]; exact hrest
            · rw [htake]; simp only [List.length_cons]; omega
          · simp at h
      · simp at h

def parseDerSig : List UInt8 → Option (Nat × Nat)
  | tag :: lenB :: rest =>
      if tag == 0x30 then
        if lenB.toNat < 128 && lenB.toNat == rest.length then
          match parseInt rest with
          | some (r, rest1) =>
              match parseInt rest1 with
              | some (s, rest2) => if rest2 = [] then some (r, s) else none
              | none => none
          | none => none
        else none
      else none
  | _ => none

def parseDerSigBytes (bs : ByteArray) : Option (Nat × Nat) :=
  parseDerSig bs.data.toList

theorem parse_total (bs : List UInt8) :
    parseDerSig bs = none ∨ ∃ r s, parseDerSig bs = some (r, s) := by
  cases h : parseDerSig bs with
  | none => exact Or.inl rfl
  | some p =>
    obtain ⟨r, s⟩ := p
    exact Or.inr ⟨r, s, rfl⟩

theorem parse_rng_lt {bs : List UInt8} {r s : Nat}
    (h : parseDerSig bs = some (r, s)) :
    r < 2 ^ (8 * bs.length) ∧ s < 2 ^ (8 * bs.length) := by
  cases bs with
  | nil => simp [parseDerSig] at h
  | cons tag bs =>
    cases bs with
    | nil => simp [parseDerSig] at h
    | cons lenB rest =>
      simp only [parseDerSig] at h
      split at h
      · split at h
        · cases h1 : parseInt rest with
          | none => simp [h1] at h
          | some p =>
            obtain ⟨r', rest1⟩ := p
            cases h2 : parseInt rest1 with
            | none => simp [h1, h2] at h
            | some p =>
              obtain ⟨s', rest2⟩ := p
              simp only [h1, h2] at h
              by_cases hrest2 : rest2 = []
              · rw [ite_eq_left hrest2] at h
                simp at h
                obtain ⟨rfl, rfl⟩ := h
                obtain ⟨rBytes, _, hrest, hrlen, hrval⟩ := parseInt_some_spec h1
                obtain ⟨sBytes, _, _, hslen, hsval⟩ := parseInt_some_spec h2
                have hrest1le : rest1.length ≤ rest.length := by rw [hrest]; simp only [List.length_cons, List.length_append]; omega
                have hbs : (tag :: lenB :: rest).length = rest.length + 2 := by simp
                have hrb : r' < 2 ^ (8 * (tag :: lenB :: rest).length) := by
                  rw [hrval]; exact Nat.lt_of_lt_of_le (beNat_lt_pow rBytes) (Nat.pow_le_pow_right (by decide) (by omega))
                have hsb : s' < 2 ^ (8 * (tag :: lenB :: rest).length) := by
                  rw [hsval]; exact Nat.lt_of_lt_of_le (beNat_lt_pow sBytes) (Nat.pow_le_pow_right (by decide) (by omega))
                exact ⟨hrb, hsb⟩
              · rw [ite_eq_right hrest2] at h; simp at h
        · simp at h
      · simp at h

theorem parse_ok_len_le {bs : List UInt8} {r s : Nat}
    (h : parseDerSig bs = some (r, s)) (hlen : bs.length ≤ 32) :
    r < 2 ^ 256 ∧ s < 2 ^ 256 := by
  obtain ⟨hr, hs⟩ := parse_rng_lt h
  have hmono : (2 : Nat) ^ (8 * bs.length) ≤ 2 ^ 256 := Nat.pow_le_pow_right (by decide) (by omega)
  exact ⟨Nat.lt_of_lt_of_le hr hmono, Nat.lt_of_lt_of_le hs hmono⟩

def validEs256Sig (r s : Nat) : Prop :=
  1 ≤ r ∧ r < Rc.CryptoVerify.n ∧ 1 ≤ s ∧ s < Rc.CryptoVerify.n

instance (r s : Nat) : Decidable (validEs256Sig r s) := by unfold validEs256Sig; infer_instance

theorem validEs256Sig_lt {r s : Nat} (h : validEs256Sig r s) :
    r < 2 ^ 256 ∧ s < 2 ^ 256 := by
  have hn : Rc.CryptoVerify.n < 2 ^ 256 := by decide
  exact ⟨Nat.lt_trans h.2.1 hn, Nat.lt_trans h.2.2.2 hn⟩

def bytesBEAux : Nat → Nat → List UInt8
  | 0, _ => []
  | fuel + 1, n =>
      if n < 256 then [n.toUInt8]
      else bytesBEAux fuel (n / 256) ++ [(n % 256).toUInt8]

def bytesBE (n : Nat) : List UInt8 := bytesBEAux 32 n

theorem bytesBEAux_length_le (fuel n : Nat) :
    (bytesBEAux fuel n).length ≤ fuel := by
  induction fuel generalizing n with
  | zero => simp [bytesBEAux]
  | succ fuel ih =>
      unfold bytesBEAux
      split
      · simp
      · simp only [List.length_append, List.length_cons, List.length_nil]; have h := ih (n / 256); omega

theorem bytesBEAux_spec (fuel : Nat) :
    ∀ n, n < 256 ^ fuel → beNat (bytesBEAux fuel n) = n ∧
      (0 < n → ∀ {b : UInt8} {bs : List UInt8},
        bytesBEAux fuel n = b :: bs → b.toNat ≠ 0) := by
  induction fuel with
  | zero =>
      intro n h
      simp at h
      refine ⟨by simp [bytesBEAux, beNat, h], by intro h0 b bs _; omega⟩
  | succ fuel ih =>
      intro n h
      by_cases hn : n < 256
      · have haux : bytesBEAux (fuel + 1) n = [n.toUInt8] := by simp [bytesBEAux, hn]
        rw [haux]
        refine ⟨by simp [beNat, toUInt8_toNat_of_lt hn], ?_⟩
        intro h0 b bs hBE
        simp at hBE
        obtain ⟨rfl, -⟩ := hBE
        rw [toUInt8_toNat_of_lt hn]; omega
      · have haux : bytesBEAux (fuel + 1) n = bytesBEAux fuel (n / 256) ++ [(n % 256).toUInt8] := by
          simp [bytesBEAux, hn]
        have hdiv : n / 256 < 256 ^ fuel := by
          rw [Nat.div_lt_iff_lt_mul (by decide : (0 : Nat) < 256)]; rwa [Nat.pow_succ] at h
        have hlow : ((n % 256).toUInt8).toNat = n % 256 := toUInt8_toNat_of_lt (Nat.mod_lt n (by decide))
        obtain ⟨ihbeNat, ihhead⟩ := ih (n / 256) hdiv
        rw [haux]
        refine ⟨?_, ?_⟩
        · rw [beNat_append, ihbeNat]
          simp only [beNat, List.length_cons, List.length_nil, Nat.pow_zero, hlow, Nat.mul_one, Nat.add_zero]
          rw [Nat.mul_comm (n / 256) 256]; exact Nat.div_add_mod n 256
        · intro h0 b bs hBE
          have hdivpos : 0 < n / 256 := Nat.div_pos (by omega) (by decide)
          cases h1 : bytesBEAux fuel (n / 256) with
          | nil => rw [h1] at ihbeNat; simp [beNat] at ihbeNat; omega
          | cons b1 bs1 =>
              rw [h1] at hBE; simp at hBE; obtain ⟨rfl, -⟩ := hBE
              exact ihhead hdivpos h1

def encodeIntBytes (n : Nat) : List UInt8 :=
  match bytesBE n with
  | [] => [0x00]
  | b :: bs => if 128 ≤ b.toNat then 0x00 :: b :: bs else b :: bs

theorem encodeIntBytes_spec {n : Nat} (h0 : 0 < n) (h : n < 256 ^ 32) :
    validIntBytes (encodeIntBytes n) = true ∧ beNat (encodeIntBytes n) = n ∧
    (encodeIntBytes n).length ≤ 33 ∧ 1 ≤ (encodeIntBytes n).length := by
  obtain ⟨hbeNat, hhead⟩ := bytesBEAux_spec 32 n h
  have hne : bytesBE n ≠ [] := by
    intro hh; rw [show bytesBEAux 32 n = [] from hh] at hbeNat; simp [beNat] at hbeNat; omega
  obtain ⟨b, bs, hBE⟩ := List.exists_cons_of_ne_nil hne
  have hheadb : b.toNat ≠ 0 := hhead h0 hBE
  have hbeNatBE : beNat (b :: bs) = n := by rw [← hBE]; exact hbeNat
  have hlenBE : bs.length ≤ 31 := by
    have hl : (bytesBE n).length ≤ 32 := bytesBEAux_length_le 32 n
    rw [hBE] at hl; simp only [List.length_cons] at hl; omega
  by_cases h128 : 128 ≤ b.toNat
  · have henc : encodeIntBytes n = 0x00 :: b :: bs := by simp [encodeIntBytes, hBE, h128]
    rw [henc]
    refine ⟨by simp [validIntBytes, h128], by simpa [beNat] using hbeNatBE,
      by simp only [List.length_cons]; omega, by simp⟩
  · have henc : encodeIntBytes n = b :: bs := by simp [encodeIntBytes, hBE, h128]
    rw [henc]
    have hlt : b.toNat < 128 := by omega
    refine ⟨?_, hbeNatBE, by simp only [List.length_cons]; omega, by simp⟩
    cases bs with
    | nil => simp [validIntBytes, hlt]
    | cons c cs => simp [validIntBytes, hlt, hheadb]

theorem parseInt_encode {n : Nat} {rest : List UInt8}
    (h0 : 0 < n) (h : n < 256 ^ 32) :
    parseInt (0x02 :: (encodeIntBytes n).length.toUInt8
      :: (encodeIntBytes n ++ rest)) = some (n, rest) := by
  obtain ⟨hvalid, hbeNat, hlen33, hlenpos⟩ := encodeIntBytes_spec h0 h
  have hlenB : ((encodeIntBytes n).length.toUInt8).toNat = (encodeIntBytes n).length := toUInt8_toNat_of_lt (by omega)
  have hne0 : (encodeIntBytes n).length ≠ 0 := by omega
  have hlt128 : (encodeIntBytes n).length < 128 := by omega
  simp [parseInt, hlenB, hvalid, hbeNat, hne0, hlt128]

def encodeDerSig (r s : Nat) : List UInt8 :=
  0x30 :: ((encodeIntBytes r).length + (encodeIntBytes s).length + 4).toUInt8
    :: (0x02 :: (encodeIntBytes r).length.toUInt8 :: encodeIntBytes r
      ++ 0x02 :: (encodeIntBytes s).length.toUInt8 :: encodeIntBytes s)

theorem parse_encodeDerSig {r s : Nat}
    (hr0 : 0 < r) (hr : r < 256 ^ 32) (hs0 : 0 < s) (hs : s < 256 ^ 32) :
    parseDerSig (encodeDerSig r s) = some (r, s) := by
  obtain ⟨_, _, hrlen33, _⟩ := encodeIntBytes_spec hr0 hr
  obtain ⟨_, _, hslen33, _⟩ := encodeIntBytes_spec hs0 hs
  have hrp := parseInt_encode (n := r)
    (rest := 0x02 :: (encodeIntBytes s).length.toUInt8 :: encodeIntBytes s) hr0 hr
  have hsp : parseInt (0x02 :: (encodeIntBytes s).length.toUInt8
      :: encodeIntBytes s) = some (s, []) := by
    simpa using parseInt_encode (n := s) (rest := []) hs0 hs
  simp [encodeDerSig, parseDerSig, hrp, hsp]
  omega

theorem rejects_nonminimal : parseDerSig [0x30, 0x07, 0x02, 0x02, 0x00, 0x01, 0x02, 0x01, 0x02] = none := by decide

example : parseDerSig [0x30, 0x06, 0x02, 0x01, 0x01, 0x02, 0x01, 0x02] = some (1, 2) := by decide
example : parseDerSig [0x30, 0x06, 0x02, 0x01, 0x80, 0x02, 0x01, 0x02] = none := by decide
example : parseDerSig [0x30, 0x06, 0x02, 0x05, 0x01, 0x02, 0x01, 0x02] = none := by decide
example : parseDerSig ([0x30, 0x06, 0x02, 0x01, 0x01, 0x02, 0x01, 0x02] ++ [0x00]) = none := by decide

end Rc.DerSigParse
