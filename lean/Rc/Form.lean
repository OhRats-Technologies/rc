import Rc.Core

/-!
# Rc.Form: RFC 3986 percent-encoding and `application/x-www-form-urlencoded` codec

Pure, total form/query codec. Encoding leaves RFC 3986 unreserved characters intact
and percent-encodes all other UTF-8 bytes with uppercase hex digits. Decoding fails
closed (`none`) on malformed `%` escapes or invalid UTF-8 output.
-/

namespace Rc.Form

/-- Hexadecimal digit value (`0`-`9`, `A`-`F`, `a`-`f`); architectural base-16 fact. -/
def hexVal (c : Char) : Option Nat :=
  if '0' ≤ c ∧ c ≤ '9' then some (c.toNat - '0'.toNat)
  else if 'A' ≤ c ∧ c ≤ 'F' then some (10 + c.toNat - 'A'.toNat)
  else if 'a' ≤ c ∧ c ≤ 'f' then some (10 + c.toNat - 'a'.toNat)
  else none

/-- RFC 3986 unreserved character alphabet. -/
def unreservedAlphabet : String :=
  "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"

def unreservedList : List Char := unreservedAlphabet.toList

/-- Uppercase hex digit character for a nibble (base-16 alphabet). -/
def upperHexChar (n : Nat) : Char :=
  "0123456789ABCDEF".toList.getD (n % 16) '0'

/-- Raw byte decoding of a non-escape, non-`+` character. -/
def charHeadBytes (c : Char) : List UInt8 :=
  if c.toNat < 128 then [c.toNat.toUInt8]
  else (String.ofList [c]).toUTF8.data.toList

/-- Decode form/query component characters (RFC 1866 `+` space and RFC 3986 `%HH`). -/
def urlDecodeBytes : List Char → Option (List UInt8)
  | [] => some []
  | '%' :: h1 :: h2 :: rest =>
      match hexVal h1, hexVal h2 with
      | some x, some y => (urlDecodeBytes rest).map fun bs => (x * 16 + y).toUInt8 :: bs
      | _, _ => none
  | '%' :: _ => none
  | '+' :: rest => (urlDecodeBytes rest).map fun bs => (32 : UInt8) :: bs
  | c :: rest => (urlDecodeBytes rest).map fun bs => charHeadBytes c ++ bs

def urlDecode (s : String) : Option String :=
  urlDecodeBytes s.toList >>= fun bs => String.fromUTF8? (List.toByteArray bs)

/-- Look up an unreserved character by its ASCII code point (no `Char.ofNat` eval). -/
def findUnreserved (n : Nat) : Option Char :=
  unreservedList.find? fun u => decide (u.toNat = n)

/-- Percent-encoding of a single byte as a character list. -/
def encodeByteChars (b : UInt8) : List Char :=
  match findUnreserved b.toNat with
  | some u => [u]
  | none => ['%', upperHexChar (b.toNat / 16), upperHexChar (b.toNat % 16)]

def urlEncodeBytes : List UInt8 → List Char
  | [] => []
  | b :: rest => encodeByteChars b ++ urlEncodeBytes rest

def urlEncode (s : String) : String :=
  String.ofList (urlEncodeBytes s.toUTF8.data.toList)

theorem hexUpperAt_spec (n : Nat) : hexVal (upperHexChar n) = some (n % 16) := by
  have hk : n % 16 < 16 := Nat.mod_lt _ (by decide)
  unfold upperHexChar
  generalize n % 16 = k at hk ⊢
  match k with
  | 0 => rfl | 1 => rfl | 2 => rfl | 3 => rfl
  | 4 => rfl | 5 => rfl | 6 => rfl | 7 => rfl
  | 8 => rfl | 9 => rfl | 10 => rfl | 11 => rfl
  | 12 => rfl | 13 => rfl | 14 => rfl | 15 => rfl
  | m + 16 => omega

theorem upperHexChar_mem_unreserved (n : Nat) : upperHexChar n ∈ unreservedList := by
  have hk : n % 16 < 16 := Nat.mod_lt _ (by decide)
  unfold upperHexChar
  generalize n % 16 = k at hk ⊢
  match k with
  | 0 => decide | 1 => decide | 2 => decide | 3 => decide
  | 4 => decide | 5 => decide | 6 => decide | 7 => decide
  | 8 => decide | 9 => decide | 10 => decide | 11 => decide
  | 12 => decide | 13 => decide | 14 => decide | 15 => decide
  | m + 16 => omega

private theorem unreservedList_props {u : Char} (hu : u ∈ unreservedList) :
    u.toNat < 128 ∧ u ≠ '%' ∧ u ≠ '+' := by
  have hall : unreservedList.all
      (fun c => decide (c.toNat < 128 ∧ c ≠ '%' ∧ c ≠ '+')) = true := by decide
  exact of_decide_eq_true ((List.all_eq_true.mp hall) u hu)

private theorem findUnreserved_spec {n : Nat} {u : Char} (h : findUnreserved n = some u) :
    u ∈ unreservedList ∧ u.toNat = n := by
  unfold findUnreserved at h
  have hp := List.find?_some h
  simp only [decide_eq_true_eq] at hp
  exact ⟨List.mem_of_find?_eq_some h, hp⟩

private theorem u8_of_codepoint {b : UInt8} {n : Nat} (hn : n = b.toNat) : n.toUInt8 = b := by
  apply UInt8.toNat.inj
  simp [hn]

private theorem decode_encodeByteChars_append (b : UInt8) (cs : List Char) (ys : List UInt8)
    (h : urlDecodeBytes cs = some ys) :
    urlDecodeBytes (encodeByteChars b ++ cs) = some (b :: ys) := by
  have hb256 : b.toNat < 256 := b.toNat_lt_size
  cases hfind : findUnreserved b.toNat with
  | some u =>
      have ⟨huMem, huNat⟩ := findUnreserved_spec hfind
      have ⟨hult, hupct, _⟩ := unreservedList_props huMem
      simp only [encodeByteChars, hfind]
      simp [urlDecodeBytes, hupct, charHeadBytes, hult, u8_of_codepoint huNat, h]
  | none =>
      have hd16 : b.toNat / 16 % 16 = b.toNat / 16 := Nat.mod_eq_of_lt (by omega)
      have hdiv : b.toNat / 16 * 16 + b.toNat % 16 = b.toNat := by omega
      simp only [encodeByteChars, hfind]
      simp only [List.cons_append, urlDecodeBytes]
      rw [hexUpperAt_spec (b.toNat / 16), hd16, hexUpperAt_spec (b.toNat % 16)]
      simp [h, hdiv, u8_of_codepoint (b := b) rfl]

/-- Percent-decoding inverts percent-encoding on every byte list. -/
theorem urlDecodeBytes_encodeBytes (bs : List UInt8) :
    urlDecodeBytes (urlEncodeBytes bs) = some bs := by
  induction bs with
  | nil => rfl
  | cons b rest ih =>
      exact decode_encodeByteChars_append b (urlEncodeBytes rest) rest ih

/-- Every character emitted by `urlEncodeBytes` is `%` or an RFC 3986 unreserved char. -/
theorem urlEncodeChars_safe (bs : List UInt8) (c : Char) (h : c ∈ urlEncodeBytes bs) :
    c = '%' ∨ c ∈ ("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~").toList := by
  induction bs with
  | nil => simp [urlEncodeBytes] at h
  | cons b rest ih =>
      rw [urlEncodeBytes, List.mem_append] at h
      rcases h with hc | hc
      · simp only [encodeByteChars] at hc
        cases hfind : findUnreserved b.toNat with
        | some u =>
            simp only [hfind, List.mem_singleton] at hc
            subst hc
            exact Or.inr (findUnreserved_spec hfind).1
        | none =>
            simp only [hfind, List.mem_cons, List.not_mem_nil, or_false] at hc
            rcases hc with h1 | h2 | h3
            · exact Or.inl h1
            · exact Or.inr (by rw [h2]; exact upperHexChar_mem_unreserved _)
            · exact Or.inr (by rw [h3]; exact upperHexChar_mem_unreserved _)
      · exact ih hc

private theorem safe_no_delims {c : Char}
    (hc : c = '%' ∨ c ∈ ("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~").toList) :
    c ≠ '\r' ∧ c ≠ '\n' ∧ c ≠ '&' ∧ c ≠ '=' ∧ c ≠ '#' ∧ c ≠ '?' := by
  rcases hc with h | h
  · subst h; decide
  · have h' : c ∈ unreservedList := h
    have hall : unreservedList.all (fun u =>
        u != '\r' && u != '\n' && u != '&' && u != '=' && u != '#' && u != '?') = true := by decide
    have hok := (List.all_eq_true.mp hall) c h'
    simp only [Bool.and_eq_true, bne_iff_ne] at hok
    grind

/-- URL-encoded output contains no query, form, or HTTP-header delimiters. -/
theorem urlEncode_no_delims (s : String) (c : Char) (h : c ∈ (urlEncode s).toList) :
    c ≠ '\r' ∧ c ≠ '\n' ∧ c ≠ '&' ∧ c ≠ '=' ∧ c ≠ '#' ∧ c ≠ '?' := by
  rw [urlEncode, String.toList_ofList] at h
  exact safe_no_delims (urlEncodeChars_safe _ c h)

/-- Decode one `k=v` form segment on the first `=`; fail closed on any bad escape. -/
def decodePair (seg : String) : Option (String × String) :=
  match seg.splitOn "=" with
  | k :: rest =>
      match urlDecode k, urlDecode (String.intercalate "=" rest) with
      | some kd, some vd => some (kd, vd)
      | _, _ => none
  | [] => none

/-- Parse `application/x-www-form-urlencoded` input; any invalid escape fails the whole parse. -/
def parseForm (s : String) : Option (List (String × String)) :=
  if s.isEmpty then some []
  else ((s.splitOn "&").filter fun seg => !seg.isEmpty).mapM decodePair

/-- First value associated with `k`, if present. -/
def param : List (String × String) → String → Option String
  | [], _ => none
  | p :: rest, k => if p.1 = k then some p.2 else param rest k

/-- All values associated with `k` in order. -/
def paramsAll (ps : List (String × String)) (k : String) : List String :=
  (ps.filter fun p => decide (p.1 = k)).map Prod.snd

/-- Separator needed between `base` and a non-empty encoded query. -/
def querySeparator (base : String) : String :=
  if !base.toList.contains '?' then "?"
  else
    match base.toList.getLast? with
    | some c => if c = '?' || c = '&' then "" else "&"
    | none => "?"

def encodePair (kv : String × String) : String :=
  urlEncode kv.1 ++ "=" ++ urlEncode kv.2

/-- Append form-encoded query parameters to `base`, reusing an existing query string. -/
def appendQuery (base : String) (kv : List (String × String)) : String :=
  match kv with
  | [] => base
  | _ => base ++ querySeparator base ++ String.intercalate "&" (kv.map encodePair)

theorem appendQuery_nil (base : String) : appendQuery base [] = base := rfl

theorem appendQuery_startsWith (base : String) (kv : List (String × String)) :
    (appendQuery base kv).startsWith base = true := by
  cases kv with
  | nil => simp [appendQuery, String.startsWith_string_iff]
  | cons _ _ =>
      simp only [appendQuery, String.startsWith_string_iff, String.toList_append, List.append_assoc]
      exact List.prefix_append _ _

theorem urlDecode_plus_space : urlDecode "a+b" = some "a b" := rfl

theorem urlDecode_pct2B_plus : urlDecode "%2B" = some "+" := rfl

#guard urlDecode (urlEncode "hello world!+&=/é") == some "hello world!+&=/é"

#guard parseForm "client_id=abc&redirect_uri=https%3A%2F%2Fexample.com%2Fcb%3Fa%3D1&bare" ==
  some [("client_id", "abc"), ("redirect_uri", "https://example.com/cb?a=1"), ("bare", "")]

#guard parseForm "a=%ZZ" == none
#guard parseForm "a=%2" == none

#guard appendQuery "/oauth/authorize?client_id=x" [("scope", "mcp")] ==
  "/oauth/authorize?client_id=x&scope=mcp"

#guard appendQuery "/oauth/authorize" [("redirect_uri", "https://a.b/c?d=1")] ==
  "/oauth/authorize?redirect_uri=https%3A%2F%2Fa.b%2Fc%3Fd%3D1"

end Rc.Form
