import Rc.FFI
import Rc.Effects
/-!
# Total JSON subset parser (`Rc.JsonParse`)
Strict, total, fuel-bounded JSON subset parser (MCP/config/fixture boundaries). Rejects trailing garbage/commas, unescaped control chars (`<0x20`), bad escapes, leading-zero numbers, missing fraction/exponent digits.
Grammar: `null|true|false`, numbers (raw `numV`, full JSON grammar validated then kept raw), strings, arrays, objects; ws is exactly space/tab/LF/CR.
Strings are BMP-only: surrogate halves `D800`–`DFFF` reject (no pair combining v1; astral chars arrive as raw `Char`s). Duplicate keys stay in order in `objectV`; `objLookup` is first-match.
Fuel = depth+length budget (containers/siblings spend, scalars free): `parseValue 0` yields only scalars; `parseJson` uses `length+1`.
TODO proofs: serializer round-trip; `validNumber` iff JSON grammar; `parseJson` completeness at `length+1` on valid inputs; surrogate pairs (v2). TODO integration: wire into `Rc.lean` (not this change).
-/
namespace Rc.JsonParse
inductive Value where
  | nullV | boolV (b : Bool) | numV (raw : String) | stringV (s : String)
  | arrayV (vs : List Value) | objectV (ps : List (String × Value))
deriving Repr
def objLookup : List (String × Value) → String → Option Value
  | [], _ => none | (k, v) :: rest, key => if k == key then some v else objLookup rest key
def isScalar : Value → Bool
  | .nullV => true | .boolV _ => true | .numV _ => true | .stringV _ => true
  | .arrayV _ => false | .objectV _ => false
def isWs (c : Char) : Bool := c == ' ' || c == '\t' || c == '\n' || c == '\r'
/-- Skip JSON whitespace (space/tab/newline/carriage-return only). -/
def skipWs : List Char → List Char
  | [] => [] | c :: cs => if isWs c then skipWs cs else c :: cs
theorem skipWs_length_le (inp : List Char) : (skipWs inp).length ≤ inp.length := by
  induction inp with
  | nil => simp [skipWs]
  | cons c cs ih => by_cases hc : isWs c = true <;> simp [skipWs, hc] <;> omega
def expectLit : List Char → List Char → Option (List Char)
  | [], rest => some rest | _, [] => none
  | c :: cs, x :: xs => if c == x then expectLit cs xs else none
theorem expectLit_length {pat inp rest : List Char}
    (h : expectLit pat inp = some rest) : rest.length + pat.length = inp.length := by
  induction pat generalizing inp rest with
  | nil => simp [expectLit] at h; obtain ⟨rfl⟩ := h; simp
  | cons c cs ih =>
    cases inp with
    | nil => simp [expectLit] at h
    | cons x xs => by_cases hc : (c == x) = true <;> simp [expectLit, hc] at h <;> (try have h1 := ih h) <;> simp <;> omega
def isDigit (c : Char) : Bool := c == '0' || c == '1' || c == '2' || c == '3' || c == '4' || c == '5' || c == '6' || c == '7' || c == '8' || c == '9'
def isDigitNonZero (c : Char) : Bool := c == '1' || c == '2' || c == '3' || c == '4' || c == '5' || c == '6' || c == '7' || c == '8' || c == '9'
def takeWhileP (p : Char → Bool) : List Char → List Char × List Char
  | [] => ([], []) | c :: cs => if p c then let (a, b) := takeWhileP p cs; (c :: a, b) else ([], c :: cs)
theorem takeWhileP_length_le (p : Char → Bool) (inp : List Char) :
    (takeWhileP p inp).2.length ≤ inp.length := by
  induction inp with
  | nil => simp [takeWhileP]
  | cons c cs ih => by_cases hc : p c = true <;> simp [takeWhileP, hc] <;> (try simp_all) <;> omega
def hexVal (c : Char) : Option Nat :=
  if 48 ≤ c.toNat ∧ c.toNat ≤ 57 then some (c.toNat - 48) else if 97 ≤ c.toNat ∧ c.toNat ≤ 102 then some (c.toNat - 87) else if 65 ≤ c.toNat ∧ c.toNat ≤ 70 then some (c.toNat - 55) else none
def parseHex4 : List Char → Option (Nat × List Char)
  | a :: b :: c :: d :: rest =>
    do let va ← hexVal a; let vb ← hexVal b; let vc ← hexVal c; let vd ← hexVal d
       some (va * 4096 + vb * 256 + vc * 16 + vd, rest)
  | _ => none
theorem parseHex4_length_le {inp : List Char} {n : Nat} {rest : List Char}
    (h : parseHex4 inp = some (n, rest)) : rest.length ≤ inp.length := by
  cases inp with
  | nil => simp [parseHex4] at h
  | cons a cs =>
    cases cs with
    | nil => simp [parseHex4] at h
    | cons b cs =>
      cases cs with
      | nil => simp [parseHex4] at h
      | cons c cs =>
        cases cs with
        | nil => simp [parseHex4] at h
        | cons d rest0 =>
          cases ha : hexVal a <;> cases hb : hexVal b <;> cases hc : hexVal c <;>
            cases hd : hexVal d <;> simp [parseHex4, ha, hb, hc, hd] at h <;> simp_all <;> omega
/-- String body scanner; `acc` is reversed-output chars. Fuel (steps) bounds recursion; the closing quote is free. -/
def parseStringAux : Nat → List Char → List Char → Option (String × List Char)
  | _, acc, '"' :: rest => some (String.ofList acc.reverse, rest)
  | _, _, [] => none
  | 0, _, _ => none
  | fuel + 1, acc, '\\' :: e :: rest =>
    match e with
    | '"' => parseStringAux fuel ('"' :: acc) rest | '\\' => parseStringAux fuel ('\\' :: acc) rest
    | '/' => parseStringAux fuel ('/' :: acc) rest | 'b' => parseStringAux fuel ((Char.ofNat 8) :: acc) rest
    | 'f' => parseStringAux fuel ((Char.ofNat 12) :: acc) rest | 'n' => parseStringAux fuel ('\n' :: acc) rest
    | 'r' => parseStringAux fuel ('\r' :: acc) rest | 't' => parseStringAux fuel ('\t' :: acc) rest
    | 'u' =>
      match parseHex4 rest with
      | none => none
      | some (code, r2) =>
        if 0xD800 ≤ code ∧ code ≤ 0xDFFF then none
        else parseStringAux fuel ((Char.ofNat code) :: acc) r2
    | _ => none
  | fuel + 1, _, '\\' :: [] => none
  | fuel + 1, acc, c :: rest =>
    if c.toNat < 32 then none else parseStringAux fuel (c :: acc) rest
theorem parseStringAux_consumes : ∀ (fuel : Nat) (acc inp : List Char)
    (s : String) (rest : List Char),
    parseStringAux fuel acc inp = some (s, rest) → rest.length ≤ inp.length := by
  intro fuel; induction fuel with
  | zero =>
    intro acc inp s rest h; unfold parseStringAux at h
    split at h <;> (try split at h) <;> (try simp_all) <;> (try omega)
  | succ fuel ih =>
    intro acc inp s rest h; unfold parseStringAux at h
    split at h <;> (try split at h) <;> (try split at h) <;> (try split at h) <;> (try simp_all) <;> (try (have h1 := ih _ _ _ _ (by assumption); have h2 := parseHex4_length_le (by assumption); simp; omega)) <;> (try (have h1 := ih _ _ _ _ (by assumption); simp; omega)) <;> (try omega)
def parseString : List Char → Option (String × List Char)
  | '"' :: rest => parseStringAux (rest.length + 1) [] rest | _ => none
theorem parseString_consumes {inp : List Char} {s : String} {rest : List Char}
    (h : parseString inp = some (s, rest)) : rest.length ≤ inp.length := by
  cases inp with
  | nil => simp [parseString] at h
  | cons c cs =>
    by_cases hc : c = '"'
    · subst hc; simp only [parseString] at h; have := parseStringAux_consumes _ _ _ _ _ h; simp; omega
    · simp [parseString, hc] at h
def isNumChar (c : Char) : Bool := isDigit c || c == '-' || c == '+' || c == '.' || c == 'e' || c == 'E'
def validDigitsAll (cs : List Char) : Bool := match takeWhileP isDigit cs with | (ds, []) => !ds.isEmpty | _ => false
def validExpSign (cs : List Char) : Bool := match cs with | '+' :: r => validDigitsAll r | '-' :: r => validDigitsAll r | _ => validDigitsAll cs
def validExp (cs : List Char) : Bool := match cs with | 'e' :: r => validExpSign r | 'E' :: r => validExpSign r | [] => true | _ :: _ => false
def validFracExp (cs : List Char) : Bool :=
  match cs with
  | '.' :: r => (match takeWhileP isDigit r with | ([], _) => false | (_ :: _, rest) => validExp rest)
  | _ => validExp cs
def validUnsigned (cs : List Char) : Bool := match cs with | '0' :: r => validFracExp r | c :: r => isDigitNonZero c && validFracExp (takeWhileP isDigit r).2 | [] => false
def validNumber (cs : List Char) : Bool := match cs with | '-' :: r => validUnsigned r | _ => validUnsigned cs
def parseNumber (inp : List Char) : Option (String × List Char) :=
  let (ds, r) := takeWhileP isNumChar inp
  if validNumber ds then some (String.ofList ds, r) else none
theorem parseNumber_consumes {inp : List Char} {s : String} {rest : List Char}
    (h : parseNumber inp = some (s, rest)) : rest.length ≤ inp.length := by
  unfold parseNumber at h
  cases hspan : takeWhileP isNumChar inp with
  | mk ds r =>
    simp only [hspan] at h; split at h
    · simp at h; obtain ⟨-, rfl⟩ := h; have := takeWhileP_length_le isNumChar inp; rw [hspan] at this; exact this
    · simp at h
def parseScalar (inp : List Char) : Option (Value × List Char) :=
  match skipWs inp with
  | '"' :: _ => match parseString (skipWs inp) with | none => none | some (s, r) => some (Value.stringV s, r)
  | 't' :: _ => match expectLit ['t', 'r', 'u', 'e'] (skipWs inp) with | none => none | some r => some (Value.boolV true, r)
  | 'f' :: _ => match expectLit ['f', 'a', 'l', 's', 'e'] (skipWs inp) with | none => none | some r => some (Value.boolV false, r)
  | 'n' :: _ => match expectLit ['n', 'u', 'l', 'l'] (skipWs inp) with | none => none | some r => some (Value.nullV, r)
  | '-' :: _ => match parseNumber (skipWs inp) with | none => none | some (raw, r) => some (Value.numV raw, r)
  | c :: _ => if isDigit c then match parseNumber (skipWs inp) with | none => none | some (raw, r) => some (Value.numV raw, r) else none
  | [] => none
theorem parseScalar_spec {inp : List Char} {v : Value} {rest : List Char}
    (h : parseScalar inp = some (v, rest)) :
    rest.length ≤ inp.length ∧ isScalar v = true := by
  have hskip := skipWs_length_le inp; unfold parseScalar at h
  split at h <;> (try split at h) <;> (try split at h) <;>
    (try have h1 := parseString_consumes (by assumption)) <;>
    (try have h2 := parseNumber_consumes (by assumption)) <;>
    (try have h3 := expectLit_length (by assumption)) <;>
    simp_all [isScalar] <;> (try omega) <;> (try obtain ⟨rfl, rfl⟩ := h) <;>
    (try simp [isScalar]) <;> (try omega)
mutual
/-- Parse one value. Fuel `0`: scalars only. Fuel `n+1`: containers delegate to the sequence parsers at fuel `n`. -/
def parseValue : Nat → List Char → Option (Value × List Char)
  | 0, inp => parseScalar inp
  | n + 1, inp =>
      match skipWs inp with
      | '[' :: rest => (match parseArraySeq n false rest with | none => none | some (vs, r) => some (Value.arrayV vs, r))
      | '{' :: rest => (match parseObjectSeq n false rest with | none => none | some (ps, r) => some (Value.objectV ps, r))
      | _ => parseScalar inp
/-- After `[` (`needElem=false`) or after `,` (`true`: `]` rejects, so trailing commas reject). Elements parse at `fuel-1`; at fuel `0` only the empty array closes. -/
def parseArraySeq : Nat → Bool → List Char → Option (List Value × List Char)
  | 0, needElem, inp =>
      match skipWs inp with
      | ']' :: rest => if needElem then none else some ([], rest)
      | _ => none
  | m + 1, needElem, inp =>
      match skipWs inp with
      | ']' :: rest => if needElem then none else some ([], rest)
      | _ :: _ => (match parseValue m inp with | none => none | some (v, r1) => (match skipWs r1 with | ',' :: r2 => (match parseArraySeq m true r2 with | none => none | some (vs, r3) => some (v :: vs, r3)) | ']' :: r2 => some ([v], r2) | _ => none))
      | [] => none
/-- After `{` (`needElem=false`) or after `,` (`true`: `}` rejects). Members parse at `fuel-1`; at fuel `0` only the empty object closes. -/
def parseObjectSeq : Nat → Bool → List Char → Option (List (String × Value) × List Char)
  | 0, needElem, inp =>
      match skipWs inp with
      | '}' :: rest => if needElem then none else some ([], rest)
      | _ => none
  | m + 1, needElem, inp =>
      match skipWs inp with
      | '}' :: rest => if needElem then none else some ([], rest)
      | _ :: _ => (match parseString (skipWs inp) with | none => none | some (key, r1) => (match skipWs r1 with | ':' :: r2 => (match parseValue m r2 with | none => none | some (v, r3) => (match skipWs r3 with | ',' :: r4 => (match parseObjectSeq m true r4 with | none => none | some (ps, r5) => some ((key, v) :: ps, r5)) | '}' :: r4 => some ([(key, v)], r4) | _ => none)) | _ => none))
      | [] => none
end
/-- Parse a whole JSON text: one value plus optional trailing whitespace; trailing non-whitespace rejects. Fuel is `length + 1`. -/
def parseJson (s : String) : Option Value :=
  match parseValue (s.toList.length + 1) s.toList with
  | none => none | some (v, rest) => if skipWs rest = [] then some v else none
/-- Totality: parsing always yields a definite `none`/`some` answer. -/
theorem parse_total (fuel : Nat) (inp : List Char) :
    parseValue fuel inp = none ∨ ∃ v rest, parseValue fuel inp = some (v, rest) := by
  cases h : parseValue fuel inp with | none => exact Or.inl rfl | some p => obtain ⟨v, rest⟩ := p; exact Or.inr ⟨v, rest, rfl⟩
/-- At fuel `0` only scalars can succeed. -/
theorem depth_bounded {inp : List Char} {v : Value} {rest : List Char}
    (h : parseValue 0 inp = some (v, rest)) : isScalar v = true :=
  (parseScalar_spec h).2
/-- Combined consumption bound, by induction on fuel: the value parser and both sequence parsers at fuel `n+1` only call fuel-`n` parsers. -/
theorem parse_consumes_all : ∀ fuel : Nat,
    (∀ (inp : List Char) (v : Value) (rest : List Char), parseValue fuel inp = some (v, rest) → rest.length ≤ inp.length) ∧
    (∀ (needElem : Bool) (inp : List Char) (vs : List Value) (rest : List Char), parseArraySeq fuel needElem inp = some (vs, rest) → rest.length ≤ inp.length) ∧
    (∀ (needElem : Bool) (inp : List Char) (ps : List (String × Value)) (rest : List Char), parseObjectSeq fuel needElem inp = some (ps, rest) → rest.length ≤ inp.length) := by
  intro fuel; induction fuel with
  | zero =>
    refine ⟨?_, ?_, ?_⟩
    · intro inp v rest h; exact (parseScalar_spec h).1
    · intro needElem inp vs rest h; have hskip := skipWs_length_le inp; simp only [parseArraySeq] at h; split at h <;> (try split at h) <;> simp_all <;> omega
    · intro needElem inp ps rest h; have hskip := skipWs_length_le inp; simp only [parseObjectSeq] at h; split at h <;> (try split at h) <;> simp_all <;> omega
  | succ n ih =>
    obtain ⟨ihPV, ihA, ihO⟩ := ih; refine ⟨?_, ?_, ?_⟩
    · intro inp v rest h
      have hskip := skipWs_length_le inp
      cases hws : skipWs inp with
      | nil => simp [parseValue, hws] at h; exact (parseScalar_spec h).1
      | cons c cs =>
        by_cases hcA : c = '['
        · subst hcA; simp only [parseValue, hws] at h
          cases hseq : parseArraySeq n false cs with
          | none => simp [hseq] at h
          | some p => obtain ⟨vs, r⟩ := p; simp [hseq] at h; obtain ⟨rfl, rfl⟩ := h; have h1 := ihA false cs vs r hseq; rw [hws] at hskip; simp at hskip ⊢; omega
        · by_cases hcO : c = '{'
          · subst hcO; simp only [parseValue, hws] at h
            cases hseq : parseObjectSeq n false cs with
            | none => simp [hseq] at h
            | some p => obtain ⟨ps, r⟩ := p; simp [hseq] at h; obtain ⟨rfl, rfl⟩ := h; have h1 := ihO false cs ps r hseq; rw [hws] at hskip; simp at hskip ⊢; omega
          · simp [parseValue, hws, hcA, hcO] at h; exact (parseScalar_spec h).1
    · intro needElem inp vs rest h
      have hskip := skipWs_length_le inp
      cases hws : skipWs inp with
      | nil => simp [parseArraySeq, hws] at h
      | cons c cs =>
        by_cases hc : c = ']'
        · subst hc; cases needElem with
          | false => simp [parseArraySeq, hws] at h; obtain ⟨rfl, rfl⟩ := h; rw [hws] at hskip; simp at hskip ⊢; omega
          | true => simp [parseArraySeq, hws] at h
        · simp [parseArraySeq, hws, hc] at h
          cases hpv : parseValue n inp with
          | none => simp [hpv] at h
          | some p =>
            obtain ⟨v, r1⟩ := p; simp [hpv] at h; have hv := ihPV inp v r1 hpv; have hs1 := skipWs_length_le r1
            cases hws1 : skipWs r1 with
            | nil => simp [hws1] at h
            | cons c2 cs2 =>
              by_cases hcom : c2 = ','
              · subst hcom; simp [hws1] at h
                cases hseq : parseArraySeq n true cs2 with
                | none => simp [hseq] at h
                | some p => obtain ⟨vs', r3⟩ := p; simp [hseq] at h; obtain ⟨rfl, rfl⟩ := h; have h1 := ihA true cs2 vs' r3 hseq; rw [hws1] at hs1; simp at hs1 ⊢; omega
              · by_cases hclose : c2 = ']'
                · subst hclose; simp [hws1] at h; obtain ⟨rfl, rfl⟩ := h; rw [hws1] at hs1; simp at hs1 ⊢; omega
                · simp [hws1, hcom, hclose] at h
    · intro needElem inp ps rest h
      have hskip := skipWs_length_le inp
      cases hws : skipWs inp with
      | nil => simp [parseObjectSeq, hws] at h
      | cons c cs =>
        by_cases hc : c = '}'
        · subst hc; cases needElem with
          | false => simp [parseObjectSeq, hws] at h; obtain ⟨rfl, rfl⟩ := h; rw [hws] at hskip; simp at hskip ⊢; omega
          | true => simp [parseObjectSeq, hws] at h
        · simp [parseObjectSeq, hws, hc] at h
          cases hkey : parseString (c :: cs) with
          | none => simp [hws, hkey] at h
          | some p =>
            obtain ⟨key, r1⟩ := p; simp [hws, hkey] at h; have hk := parseString_consumes hkey; have hs1 := skipWs_length_le r1
            cases hws1 : skipWs r1 with
            | nil => simp [hws1] at h
            | cons c2 cs2 =>
              by_cases hcolon : c2 = ':'
              · subst hcolon; simp [hws1] at h
                cases hpv : parseValue n cs2 with
                | none => simp [hpv] at h
                | some p =>
                  obtain ⟨v, r3⟩ := p; simp [hpv] at h; have hv := ihPV cs2 v r3 hpv; have hs3 := skipWs_length_le r3
                  cases hws3 : skipWs r3 with
                  | nil => simp [hws3] at h
                  | cons c3 cs3 =>
                    by_cases hcom : c3 = ','
                    · subst hcom; simp [hws3] at h
                      cases hseq : parseObjectSeq n true cs3 with
                      | none => simp [hseq] at h
                      | some p => obtain ⟨ps', r5⟩ := p; simp [hseq] at h; obtain ⟨rfl, rfl⟩ := h; rw [hws1] at hs1; rw [hws3] at hs3; rw [hws] at hskip; simp at hk hs1 hs3 hskip ⊢; have h2 := ihO true cs3 ps' r5 hseq; omega
                    · by_cases hclose : c3 = '}'
                      · subst hclose; simp [hws3] at h; obtain ⟨rfl, rfl⟩ := h; rw [hws1] at hs1; rw [hws3] at hs3; rw [hws] at hskip; simp at hk hs1 hs3 hskip ⊢; omega
                      · simp [hws3, hcom, hclose] at h
              · simp [hws1, hcolon] at h
theorem consumes_le (fuel : Nat) (inp : List Char) (v : Value) (rest : List Char) (h : parseValue fuel inp = some (v, rest)) : rest.length ≤ inp.length :=
  (parse_consumes_all fuel).1 inp v rest h
end Rc.JsonParse
