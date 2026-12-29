import Rc.McpCursor
/-!
Canonical base64 (std, padded) and base64url (padding optional) codecs.

Completes the decoder omitted from `Rc.McpCursor`, whose encoder is the
reference here (std `+`/`/` alphabet, `=` padding): `encodeStd_eq_mcp`
proves this module's std encoder is exactly `McpCursor.base64Encode`.
Encoder/decoder are structured at the 6-bit-index level: `idx1/2/3`
slice bytes into indices `< 64`, the char tables invert on `Fin 64` by
`decide`, and group round-trips are `omega`.

Strictness (documented divergence from Go's `encoding/base64`):
`StdEncoding` is lenient about unused trailing bits in a final quantum;
here they MUST be zero (e.g. `"YR=="` is rejected). Std decoding requires
canonical padding (`=` only completing the final group, length `% 4 = 0`);
URL decoding accepts padded or unpadded forms (final 2/3-char partial
group → 1/2 bytes, trailing bits still zero) and rejects `+`/`/`.
Length `% 4 = 1` is always rejected. TODO: re-encode identity
`encode (decode s) = s` for accepted `s` is not proved.
-/
namespace Rc.Base64

/-- Std index of a char (`+` = 62, `/` = 63); `none` outside the alphabet. -/
def charValStd (c : Char) : Option Nat :=
  let n := c.toNat
  if 65 ≤ n ∧ n ≤ 90 then some (n - 65) else if 97 ≤ n ∧ n ≤ 122 then some (n - 71)
  else if 48 ≤ n ∧ n ≤ 57 then some (n + 4) else if c = '+' then some 62
  else if c = '/' then some 63 else none
/-- URL index of a char (`-` = 62, `_` = 63); `+`/`/` are rejected. -/
def charValUrl (c : Char) : Option Nat :=
  let n := c.toNat
  if 65 ≤ n ∧ n ≤ 90 then some (n - 65) else if 97 ≤ n ∧ n ≤ 122 then some (n - 71)
  else if 48 ≤ n ∧ n ≤ 57 then some (n + 4) else if c = '-' then some 62
  else if c = '_' then some 63 else none
/-- URL index → char (inputs `≥ 64` unused by the encoder). -/
def valToCharUrl (n : Nat) : Char :=
  if n < 26 then Char.ofNat (65 + n) else if n < 52 then Char.ofNat (97 + (n - 26))
  else if n < 62 then Char.ofNat (48 + (n - 52)) else if n = 62 then '-' else '_'
theorem charValStd_b64Char_fin : ∀ i : Fin 64, charValStd (Rc.McpCursor.b64Char i.val) = some i.val := by decide
theorem charValStd_b64Char {n : Nat} (hn : n < 64) : charValStd (Rc.McpCursor.b64Char n) = some n := charValStd_b64Char_fin ⟨n, hn⟩
theorem charValUrl_valToCharUrl_fin : ∀ i : Fin 64, charValUrl (valToCharUrl i.val) = some i.val := by decide
theorem charValUrl_valToCharUrl {n : Nat} (hn : n < 64) : charValUrl (valToCharUrl n) = some n := charValUrl_valToCharUrl_fin ⟨n, hn⟩
theorem b64Char_ne_eq_fin : ∀ i : Fin 64, Rc.McpCursor.b64Char i.val ≠ '=' := by decide
theorem b64Char_ne_eq {n : Nat} (hn : n < 64) : Rc.McpCursor.b64Char n ≠ '=' := b64Char_ne_eq_fin ⟨n, hn⟩
theorem valToCharUrl_ne_eq_fin : ∀ i : Fin 64, valToCharUrl i.val ≠ '=' := by decide
theorem valToCharUrl_ne_eq {n : Nat} (hn : n < 64) : valToCharUrl n ≠ '=' := valToCharUrl_ne_eq_fin ⟨n, hn⟩

/-- 6-bit indices for a 1-byte final group (low 4 bits of 2nd index are 0). -/
def idx1 (a : UInt8) : List Nat := [a.toNat / 4, (a.toNat % 4) * 16]
/-- 6-bit indices for a 2-byte final group (low 2 bits of 3rd index are 0). -/
def idx2 (a b : UInt8) : List Nat := [a.toNat / 4, (a.toNat % 4) * 16 + b.toNat / 16, (b.toNat % 16) * 4]
/-- 6-bit indices for a full 3-byte group. -/
def idx3 (a b c : UInt8) : List Nat := [a.toNat / 4, (a.toNat % 4) * 16 + b.toNat / 16, (b.toNat % 16) * 4 + c.toNat / 64, c.toNat % 64]
def quad1 (f : Nat → Char) (pad : Bool) (a : UInt8) : List Char := (idx1 a).map f ++ (if pad then ['=', '='] else [])
def quad2 (f : Nat → Char) (pad : Bool) (a b : UInt8) : List Char := (idx2 a b).map f ++ (if pad then ['='] else [])
def quad3 (f : Nat → Char) (a b c : UInt8) : List Char := (idx3 a b c).map f
/-- Grouped-by-3 encoder with explicit fuel (`pad` = std padded form). -/
def charsGo (f : Nat → Char) (pad : Bool) : Nat → List UInt8 → List Char
  | 0, _ => []
  | _ + 1, [] => []
  | _ + 1, [a] => quad1 f pad a
  | _ + 1, a :: b :: [] => quad2 f pad a b
  | fuel + 1, a :: b :: c :: rest => quad3 f a b c ++ charsGo f pad fuel rest
def encodeChars (f : Nat → Char) (pad : Bool) (bs : List UInt8) : List Char := charsGo f pad bs.length bs
/-- Standard padded base64 (proved equal to `McpCursor.base64Encode` below). -/
def encodeStd (bs : List UInt8) : String := String.ofList (encodeChars Rc.McpCursor.b64Char true bs)
/-- Base64url WITHOUT padding. -/
def encodeUrl (bs : List UInt8) : String := String.ofList (encodeChars valToCharUrl false bs)
theorem charsGo_nil (f : Nat → Char) (pad : Bool) : ∀ fuel, charsGo f pad fuel [] = [] := by intro fuel; cases fuel <;> rfl
/-- Std chars equal McpCursor's grouped encoder, fuel-inductively. -/
theorem charsGo_b64Char_true : ∀ (fuel : Nat) (bs : List UInt8), charsGo Rc.McpCursor.b64Char true fuel bs = Rc.McpCursor.b64CharsGo fuel bs := by
  intro fuel
  induction fuel with
  | zero => intro bs; cases bs <;> simp [charsGo, Rc.McpCursor.b64CharsGo]
  | succ fuel ih =>
    intro bs
    cases bs with
    | nil => simp [charsGo, Rc.McpCursor.b64CharsGo]
    | cons a bs =>
      cases bs with
      | nil => simp [charsGo, Rc.McpCursor.b64CharsGo, quad1, idx1, Rc.McpCursor.b64Quad1]
      | cons b bs =>
        cases bs with
        | nil => simp [charsGo, Rc.McpCursor.b64CharsGo, quad2, idx2, Rc.McpCursor.b64Quad2]
        | cons c rest =>
          have s1 : charsGo Rc.McpCursor.b64Char true (fuel + 1) (a :: b :: c :: rest) = quad3 Rc.McpCursor.b64Char a b c ++ charsGo Rc.McpCursor.b64Char true fuel rest := by simp [charsGo]
          have s2 : Rc.McpCursor.b64CharsGo (fuel + 1) (a :: b :: c :: rest) = Rc.McpCursor.b64Quad3 a b c ++ Rc.McpCursor.b64CharsGo fuel rest := by simp [Rc.McpCursor.b64CharsGo]
          rw [s1, s2, ih]; congr 1
theorem encodeStd_eq_mcp (bs : List UInt8) : encodeStd bs = Rc.McpCursor.base64Encode bs := by
  simp [encodeStd, encodeChars, Rc.McpCursor.base64Encode, Rc.McpCursor.b64Chars, charsGo_b64Char_true]
theorem encode_length (bs : List UInt8) : (encodeStd bs).length = ((bs.length + 2) / 3) * 4 := by
  rw [encodeStd_eq_mcp]; exact Rc.McpCursor.base64Encode_length bs
theorem charsGo_ne_nil (f : Nat → Char) (pad : Bool) : ∀ (fuel : Nat) (bs : List UInt8), bs ≠ [] → bs.length ≤ fuel → charsGo f pad fuel bs ≠ [] := by
  intro fuel
  induction fuel with
  | zero => intro bs hne h; simp at h; exact absurd h hne
  | succ fuel _ih =>
    intro bs hne _
    cases bs with
    | nil => exact absurd rfl hne
    | cons a bs =>
      cases bs with
      | nil => by_cases hp : pad <;> simp [charsGo, quad1, idx1, hp]
      | cons b bs =>
        cases bs with
        | nil => by_cases hp : pad <;> simp [charsGo, quad2, idx2, hp]
        | cons c rest => simp [charsGo, quad3, idx3]
theorem charsGo_length_ge4 (f : Nat → Char) : ∀ (fuel : Nat) (bs : List UInt8), bs ≠ [] → bs.length ≤ fuel → 4 ≤ (charsGo f true fuel bs).length := by
  intro fuel
  induction fuel with
  | zero => intro bs hne h; simp at h; exact absurd h hne
  | succ fuel _ih =>
    intro bs hne _
    cases bs with
    | nil => exact absurd rfl hne
    | cons a bs =>
      cases bs with
      | nil => simp [charsGo, quad1, idx1]
      | cons b bs =>
        cases bs with
        | nil => simp [charsGo, quad2, idx2]
        | cons c rest =>
          have step : charsGo f true (fuel + 1) (a :: b :: c :: rest) = quad3 f a b c ++ charsGo f true fuel rest := by simp [charsGo]
          rw [step]; simp [quad3, idx3]
/-- Nat → byte (wraps mod 256; group lemmas show the wrap never fires). -/
def byte (n : Nat) : UInt8 := ⟨n % 256, Nat.mod_lt _ (by decide)⟩
theorem toNat_lt256 (a : UInt8) : a.toNat < 256 := UInt8.toNat_lt a
theorem byte_eq {n : Nat} {a : UInt8} (h : n = a.toNat) : byte n = a := by
  apply UInt8.toNat_inj.mp
  show n % 256 = a.toNat
  rw [h]; exact Nat.mod_eq_of_lt (toNat_lt256 a)

/-- Full 4-char group → 3 bytes; any char outside the alphabet rejects. -/
def decodeFull (v : Char → Option Nat) (x y z w : Char) : Option (List UInt8) :=
  match v x, v y, v z, v w with
  | some i, some j, some k, some l => some [byte (i * 4 + j / 16), byte ((j % 16) * 16 + k / 4), byte ((k % 4) * 64 + l)]
  | _, _, _, _ => none
/-- 2 chars → 1 byte, requiring zero trailing bits (`j % 16 = 0`). -/
def decodePartial2 (v : Char → Option Nat) (x y : Char) : Option (List UInt8) :=
  match v x, v y with
  | some i, some j => if j % 16 = 0 then some [byte (i * 4 + j / 16)] else none
  | _, _ => none
/-- 3 chars → 2 bytes, requiring zero trailing bits (`k % 4 = 0`). -/
def decodePartial3 (v : Char → Option Nat) (x y z : Char) : Option (List UInt8) :=
  match v x, v y, v z with
  | some i, some j, some k => if k % 4 = 0 then some [byte (i * 4 + j / 16), byte ((j % 16) * 16 + k / 4)] else none
  | _, _, _ => none
/-- Final 4-char group: `xy==` (1 byte), `xyz=` (2 bytes), or full. -/
def decodeFinal (v : Char → Option Nat) (x y z w : Char) : Option (List UInt8) :=
  if w = '=' then (if z = '=' then decodePartial2 v x y else decodePartial3 v x y z)
  else decodeFull v x y z w
/-- Std decoder: padding only in the final group; lengths 1–3 mod 4 reject. -/
def decodeStdGo (v : Char → Option Nat) : List Char → Option (List UInt8)
  | [] => some []
  | x :: y :: z :: w :: rest =>
      if rest = [] then decodeFinal v x y z w
      else (decodeFull v x y z w).bind fun bs => (decodeStdGo v rest).map fun more => bs ++ more
  | _ => none
/-- URL decoder: padded final group, or unpadded final 2/3-char partial group. -/
def decodeUrlGo (v : Char → Option Nat) : List Char → Option (List UInt8)
  | [] => some []
  | [x, y] => decodePartial2 v x y
  | [x, y, z] => decodePartial3 v x y z
  | x :: y :: z :: w :: rest =>
      if rest = [] then decodeFinal v x y z w
      else (decodeFull v x y z w).bind fun bs => (decodeUrlGo v rest).map fun more => bs ++ more
  | _ => none
/-- Strict canonical std base64 decode. -/
def decodeStd (s : String) : Option (List UInt8) := decodeStdGo charValStd s.toList
/-- Base64url decode (padding optional, trailing bits must be zero). -/
def decodeUrl (s : String) : Option (List UInt8) := decodeUrlGo charValUrl s.toList

theorem decodeFull_enc3 {v : Char → Option Nat} {f : Nat → Char} (hInv : ∀ n, n < 64 → v (f n) = some n) (a b c : UInt8) :
    decodeFull v (f (a.toNat / 4)) (f ((a.toNat % 4) * 16 + b.toNat / 16)) (f ((b.toNat % 16) * 4 + c.toNat / 64)) (f (c.toNat % 64)) = some [a, b, c] := by
  have ha := toNat_lt256 a; have hb := toNat_lt256 b; have hc := toNat_lt256 c
  have h0 : a.toNat / 4 < 64 := by omega
  have h1 : (a.toNat % 4) * 16 + b.toNat / 16 < 64 := by omega
  have h2 : (b.toNat % 16) * 4 + c.toNat / 64 < 64 := by omega
  have h3 : c.toNat % 64 < 64 := by omega
  have e0 : byte (a.toNat / 4 * 4 + ((a.toNat % 4) * 16 + b.toNat / 16) / 16) = a := byte_eq (by omega)
  have e1 : byte (b.toNat / 16 % 16 * 16 + ((b.toNat % 16) * 4 + c.toNat / 64) / 4) = b := byte_eq (by omega)
  have e2 : byte (c.toNat / 64 % 4 * 64 + c.toNat % 64) = c := byte_eq (by omega)
  simp [decodeFull, hInv _ h0, hInv _ h1, hInv _ h2, hInv _ h3, e0, e1, e2]
theorem decodeFinal_enc3 {v : Char → Option Nat} {f : Nat → Char} (hInv : ∀ n, n < 64 → v (f n) = some n) (hNe : ∀ n, n < 64 → f n ≠ '=') (a b c : UInt8) :
    decodeFinal v (f (a.toNat / 4)) (f ((a.toNat % 4) * 16 + b.toNat / 16)) (f ((b.toNat % 16) * 4 + c.toNat / 64)) (f (c.toNat % 64)) = some [a, b, c] := by
  have h3 : c.toNat % 64 < 64 := by have hc := toNat_lt256 c; omega
  simp [decodeFinal, hNe _ h3, decodeFull_enc3 hInv a b c]
theorem decodePartial2_enc1 {v : Char → Option Nat} {f : Nat → Char} (hInv : ∀ n, n < 64 → v (f n) = some n) (a : UInt8) :
    decodePartial2 v (f (a.toNat / 4)) (f ((a.toNat % 4) * 16)) = some [a] := by
  have ha := toNat_lt256 a
  have h0 : a.toNat / 4 < 64 := by omega
  have h1 : (a.toNat % 4) * 16 < 64 := by omega
  have ht : ((a.toNat % 4) * 16) % 16 = 0 := by omega
  have e0 : byte (a.toNat / 4 * 4 + a.toNat % 4) = a := byte_eq (by omega)
  simp [decodePartial2, hInv _ h0, hInv _ h1, ht, e0]
theorem decodeFinal_enc1 {v : Char → Option Nat} {f : Nat → Char} (hInv : ∀ n, n < 64 → v (f n) = some n) (a : UInt8) :
    decodeFinal v (f (a.toNat / 4)) (f ((a.toNat % 4) * 16)) '=' '=' = some [a] := by
  simp [decodeFinal, decodePartial2_enc1 hInv a]
theorem decodePartial3_enc2 {v : Char → Option Nat} {f : Nat → Char} (hInv : ∀ n, n < 64 → v (f n) = some n) (a b : UInt8) :
    decodePartial3 v (f (a.toNat / 4)) (f ((a.toNat % 4) * 16 + b.toNat / 16)) (f ((b.toNat % 16) * 4)) = some [a, b] := by
  have ha := toNat_lt256 a; have hb := toNat_lt256 b
  have h0 : a.toNat / 4 < 64 := by omega
  have h1 : (a.toNat % 4) * 16 + b.toNat / 16 < 64 := by omega
  have h2 : (b.toNat % 16) * 4 < 64 := by omega
  have ht : ((b.toNat % 16) * 4) % 4 = 0 := by omega
  have e0 : byte (a.toNat / 4 * 4 + ((a.toNat % 4) * 16 + b.toNat / 16) / 16) = a := byte_eq (by omega)
  have e1 : byte (b.toNat / 16 % 16 * 16 + b.toNat % 16) = b := byte_eq (by omega)
  simp [decodePartial3, hInv _ h0, hInv _ h1, hInv _ h2, ht, e0, e1]
theorem decodeFinal_enc2 {v : Char → Option Nat} {f : Nat → Char} (hInv : ∀ n, n < 64 → v (f n) = some n) (hNe : ∀ n, n < 64 → f n ≠ '=') (a b : UInt8) :
    decodeFinal v (f (a.toNat / 4)) (f ((a.toNat % 4) * 16 + b.toNat / 16)) (f ((b.toNat % 16) * 4)) '=' = some [a, b] := by
  have h2 : (b.toNat % 16) * 4 < 64 := by have hb := toNat_lt256 b; omega
  simp [decodeFinal, hNe _ h2, decodePartial3_enc2 hInv a b]
theorem decodeStdGo_quad3_append {v : Char → Option Nat} {f : Nat → Char} (hInv : ∀ n, n < 64 → v (f n) = some n) (a b c : UInt8) {cs : List Char} (hcs : 4 ≤ cs.length) :
    decodeStdGo v (quad3 f a b c ++ cs) = (decodeStdGo v cs).map (fun more => [a, b, c] ++ more) := by
  cases cs with
  | nil => simp at hcs
  | cons w cs => cases cs with
    | nil => simp at hcs
    | cons x cs => cases cs with
      | nil => simp at hcs
      | cons y cs => cases cs with
        | nil => simp at hcs
        | cons z cs => simp [quad3, idx3, decodeStdGo, decodeFull_enc3 hInv a b c]
theorem decodeUrlGo_quad3_append {v : Char → Option Nat} {f : Nat → Char} (hInv : ∀ n, n < 64 → v (f n) = some n) (a b c : UInt8) {cs : List Char} (hcs : cs ≠ []) :
    decodeUrlGo v (quad3 f a b c ++ cs) = (decodeUrlGo v cs).map (fun more => [a, b, c] ++ more) := by
  cases cs with
  | nil => exact absurd rfl hcs
  | cons w cs => simp [quad3, idx3, decodeUrlGo, decodeFull_enc3 hInv a b c]
theorem decodeStdGo_charsGo {v : Char → Option Nat} {f : Nat → Char} (hInv : ∀ n, n < 64 → v (f n) = some n) (hNe : ∀ n, n < 64 → f n ≠ '=') :
    ∀ (fuel : Nat) (bs : List UInt8), bs.length ≤ fuel → decodeStdGo v (charsGo f true fuel bs) = some bs := by
  intro fuel
  induction fuel with
  | zero =>
    intro bs h; cases bs with
    | nil => rfl
    | cons a bs => simp at h
  | succ fuel ih =>
    intro bs hlen
    cases bs with
    | nil => simp [charsGo, decodeStdGo]
    | cons a bs =>
      cases bs with
      | nil => simp [charsGo, quad1, idx1, decodeStdGo, decodeFinal_enc1 hInv a]
      | cons b bs =>
        cases bs with
        | nil => simp [charsGo, quad2, idx2, decodeStdGo, decodeFinal_enc2 hInv hNe a b]
        | cons c rest =>
          simp only [charsGo]
          cases rest with
          | nil => simp [charsGo_nil, quad3, idx3, decodeStdGo, decodeFinal_enc3 hInv hNe a b c]
          | cons d rest =>
            have hlen' : (d :: rest).length ≤ fuel := by simp at hlen ⊢; omega
            have hge4 : 4 ≤ (charsGo f true fuel (d :: rest)).length := charsGo_length_ge4 f fuel (d :: rest) (by simp) hlen'
            rw [decodeStdGo_quad3_append hInv a b c hge4, ih (d :: rest) hlen']; simp
theorem decodeUrlGo_charsGo {v : Char → Option Nat} {f : Nat → Char} (hInv : ∀ n, n < 64 → v (f n) = some n) (hNe : ∀ n, n < 64 → f n ≠ '=') :
    ∀ (fuel : Nat) (bs : List UInt8), bs.length ≤ fuel → decodeUrlGo v (charsGo f false fuel bs) = some bs := by
  intro fuel
  induction fuel with
  | zero =>
    intro bs h; cases bs with
    | nil => rfl
    | cons a bs => simp at h
  | succ fuel ih =>
    intro bs hlen
    cases bs with
    | nil => simp [charsGo, decodeUrlGo]
    | cons a bs =>
      cases bs with
      | nil => simp [charsGo, quad1, idx1, decodeUrlGo, decodePartial2_enc1 hInv a]
      | cons b bs =>
        cases bs with
        | nil => simp [charsGo, quad2, idx2, decodeUrlGo, decodePartial3_enc2 hInv a b]
        | cons c rest =>
          simp only [charsGo]
          cases rest with
          | nil => simp [charsGo_nil, quad3, idx3, decodeUrlGo, decodeFinal_enc3 hInv hNe a b c]
          | cons d rest =>
            have hlen' : (d :: rest).length ≤ fuel := by simp at hlen ⊢; omega
            have hne : charsGo f false fuel (d :: rest) ≠ [] := charsGo_ne_nil f false fuel (d :: rest) (by simp) hlen'
            rw [decodeUrlGo_quad3_append hInv a b c hne, ih (d :: rest) hlen']; simp
/-- Std round-trip for all byte strings. -/
theorem decode_encode_std (bs : List UInt8) : decodeStd (encodeStd bs) = some bs := by
  have h := decodeStdGo_charsGo (v := charValStd) (f := Rc.McpCursor.b64Char) (fun n hn => charValStd_b64Char hn) (fun n hn => b64Char_ne_eq hn) bs.length bs (Nat.le_refl _)
  simpa [decodeStd, encodeStd, encodeChars] using h
/-- URL round-trip for all byte strings. -/
theorem decodeUrl_encodeUrl (bs : List UInt8) : decodeUrl (encodeUrl bs) = some bs := by
  have h := decodeUrlGo_charsGo (v := charValUrl) (f := valToCharUrl) (fun n hn => charValUrl_valToCharUrl hn) (fun n hn => valToCharUrl_ne_eq hn) bs.length bs (Nat.le_refl _)
  simpa [decodeUrl, encodeUrl, encodeChars] using h
/-- Bad/missing padding and length `% 4 = 1` reject in std form; URL accepts
unpadded `"YQ"`/`"YWI"` and padded forms, rejects std-only `+`/`/`. -/
theorem rejects_bad_padding :
    decodeStd "YQ" = none ∧ decodeStd "YQ=" = none ∧ decodeStd "YQ===" = none ∧ decodeStd "Y" = none ∧ decodeUrl "Y" = none ∧
    decodeStd "YQ==YQ==" = none ∧ decodeStd "====" = none ∧ decodeStd "/w==" = some [255] ∧ decodeUrl "/w==" = none ∧ decodeUrl "+w==" = none ∧
    decodeUrl "YQ" = some [97] ∧ decodeUrl "YQ==" = some [97] ∧ decodeUrl "YWI" = some [97, 98] ∧ decodeUrl "_w" = some [255] := by decide
/-- Non-zero trailing bits reject in BOTH alphabets (canonical forms accept). -/
theorem rejects_noncanonical_trailing_bits :
    decodeStd "YR==" = none ∧ decodeUrl "YR" = none ∧ decodeStd "YWJ=" = none ∧ decodeUrl "YWJ" = none ∧
    decodeStd "YQ==" = some [97] ∧ decodeStd "YWI=" = some [97, 98] ∧ decodeUrl "YWI" = some [97, 98] := by decide
end Rc.Base64
