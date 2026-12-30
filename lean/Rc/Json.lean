/-!
# Rc.Json: Total JSON parser and serializer (bounded recursion, zero axioms)
-/
namespace Rc.Json

inductive Value where
  | null
  | bool (b : Bool)
  | num (n : Int)
  | str (s : String)
  | arr (xs : List Value)
  | obj (ps : List (String × Value))
deriving Repr

private def hexNibbleChar (n : Nat) : Char :=
  if n < 10 then Char.ofNat (48 + n) else Char.ofNat (87 + n)

private def ctrlEscape (c : Char) : List Char :=
  ['\\', 'u', '0', '0', hexNibbleChar (c.toNat / 16), hexNibbleChar (c.toNat % 16)]

def escChars : List Char → List Char
  | [] => []
  | '"' :: cs => '\\' :: '"' :: escChars cs
  | '\\' :: cs => '\\' :: '\\' :: escChars cs
  | '\n' :: cs => '\\' :: 'n' :: escChars cs
  | '\r' :: cs => '\\' :: 'r' :: escChars cs
  | '\t' :: cs => '\\' :: 't' :: escChars cs
  | c :: cs =>
      if c.toNat < 32 then ctrlEscape c ++ escChars cs else c :: escChars cs

def quote (s : String) : String :=
  "\"" ++ String.ofList (escChars s.toList) ++ "\""

mutual
def stringify : Value → String
  | .null => "null"
  | .bool true => "true"
  | .bool false => "false"
  | .num n => toString n
  | .str s => quote s
  | .arr xs => "[" ++ String.intercalate "," (stringifyList xs) ++ "]"
  | .obj ps => "{" ++ String.intercalate "," (stringifyPairs ps) ++ "}"

def stringifyList : List Value → List String
  | [] => []
  | x :: xs => stringify x :: stringifyList xs

def stringifyPairs : List (String × Value) → List String
  | [] => []
  | (k, v) :: ps => (quote k ++ ":" ++ stringify v) :: stringifyPairs ps
end

def skipWs : List Char → List Char
  | ' ' :: cs | '\t' :: cs | '\n' :: cs | '\r' :: cs => skipWs cs
  | cs => cs

def hexDigitVal (c : Char) : Option Nat :=
  if '0' ≤ c ∧ c ≤ '9' then some (c.toNat - '0'.toNat)
  else if 'a' ≤ c ∧ c ≤ 'f' then some (10 + c.toNat - 'a'.toNat)
  else if 'A' ≤ c ∧ c ≤ 'F' then some (10 + c.toNat - 'A'.toNat)
  else none

private def hex4 (h1 h2 h3 h4 : Char) : Option Nat := do
  let a ← hexDigitVal h1; let b ← hexDigitVal h2
  let c ← hexDigitVal h3; let d ← hexDigitVal h4
  pure (a * 4096 + b * 256 + c * 16 + d)

def parseStrAux : List Char → List Char → Option (String × List Char)
  | [], _ => none
  | '"' :: rest, acc => some (String.ofList acc.reverse, rest)
  | '\\' :: 'u' :: h1 :: h2 :: h3 :: h4 :: rest, acc =>
      match hex4 h1 h2 h3 h4 with
      | some cp =>
          if 0xD800 ≤ cp ∧ cp < 0xDC00 then
            match rest with
            | '\\' :: 'u' :: l1 :: l2 :: l3 :: l4 :: r2 =>
                match hex4 l1 l2 l3 l4 with
                | some lo =>
                    if 0xDC00 ≤ lo ∧ lo < 0xE000 then
                      let full := 0x10000 + (cp - 0xD800) * 0x400 + (lo - 0xDC00)
                      parseStrAux r2 (Char.ofNat full :: acc)
                    else none
                | none => none
            | _ => none
          else if 0xDC00 ≤ cp ∧ cp < 0xE000 then none
          else parseStrAux rest (Char.ofNat cp :: acc)
      | none => none
  | '\\' :: c :: rest, acc =>
      match c with
      | 'n' => parseStrAux rest ('\n' :: acc)
      | 'r' => parseStrAux rest ('\r' :: acc)
      | 't' => parseStrAux rest ('\t' :: acc)
      | '"' => parseStrAux rest ('"' :: acc)
      | '\\' => parseStrAux rest ('\\' :: acc)
      | '/' => parseStrAux rest ('/' :: acc)
      | 'b' => parseStrAux rest (Char.ofNat 8 :: acc)
      | 'f' => parseStrAux rest (Char.ofNat 12 :: acc)
      | _ => none
  | c :: rest, acc =>
      if c.toNat < 32 then none else parseStrAux rest (c :: acc)

def parseStr : List Char → Option (String × List Char)
  | '"' :: rest => parseStrAux rest []
  | _ => none

def parseNatDigits (cs : List Char) (acc : Nat) : Nat × List Char :=
  match cs with
  | c :: rest =>
      if '0' ≤ c ∧ c ≤ '9' then parseNatDigits rest (acc * 10 + (c.toNat - '0'.toNat))
      else (acc, c :: rest)
  | [] => (acc, [])

def parseInt : List Char → Option (Int × List Char)
  | '-' :: c :: rest =>
      if '0' ≤ c ∧ c ≤ '9' then
        let (n, r) := parseNatDigits rest (c.toNat - '0'.toNat)
        some (-(n : Int), r)
      else none
  | c :: rest =>
      if '0' ≤ c ∧ c ≤ '9' then
        let (n, r) := parseNatDigits rest (c.toNat - '0'.toNat)
        some ((n : Int), r)
      else none
  | _ => none

mutual
def parseVal : Nat → List Char → Option (Value × List Char)
  | 0, _ => none
  | fuel + 1, cs =>
      match skipWs cs with
      | 'n' :: 'u' :: 'l' :: 'l' :: r => some (.null, r)
      | 't' :: 'r' :: 'u' :: 'e' :: r => some (.bool true, r)
      | 'f' :: 'a' :: 'l' :: 's' :: 'e' :: r => some (.bool false, r)
      | '"' :: r => (parseStrAux r []).map fun (s, rest) => (.str s, rest)
      | '[' :: r =>
          match skipWs r with
          | ']' :: r2 => some (.arr [], r2)
          | r2 => (parseArr fuel r2).map fun (xs, rest) => (.arr xs, rest)
      | '{' :: r =>
          match skipWs r with
          | '}' :: r2 => some (.obj [], r2)
          | r2 => (parseObj fuel [] r2).map fun (ps, rest) => (.obj ps, rest)
      | c :: r => (parseInt (c :: r)).map fun (n, rest) => (.num n, rest)
      | [] => none

def parseArr : Nat → List Char → Option (List Value × List Char)
  | 0, _ => none
  | fuel + 1, cs =>
      (parseVal fuel cs).bind fun (v, r) =>
        match skipWs r with
        | ',' :: r2 => (parseArr fuel r2).map fun (vs, r3) => (v :: vs, r3)
        | ']' :: r2 => some ([v], r2)
        | _ => none

def parseObj : Nat → List String → List Char → Option (List (String × Value) × List Char)
  | 0, _, _ => none
  | fuel + 1, seen, cs =>
      (parseStr (skipWs cs)).bind fun (k, r) =>
        if k ∈ seen then none
        else match skipWs r with
        | ':' :: r2 =>
            (parseVal fuel r2).bind fun (v, r3) =>
              match skipWs r3 with
              | ',' :: r4 => (parseObj fuel (k :: seen) r4).map fun (ps, r5) => ((k, v) :: ps, r5)
              | '}' :: r4 => some ([(k, v)], r4)
              | _ => none
        | _ => none
end

def parse (s : String) : Option Value :=
  (parseVal (s.length + 2) s.toList).bind fun (v, rest) =>
    if (skipWs rest).isEmpty then some v else none

def lookup : Value → String → Option Value
  | .obj ps, k => (ps.find? fun p => decide (p.1 = k)).map Prod.snd
  | _, _ => none

def getStr (v : Value) (k : String) : Option String :=
  match lookup v k with | some (.str s) => some s | _ => none

def getNat (v : Value) (k : String) : Option Nat :=
  match lookup v k with
  | some (.num n) => if 0 ≤ n then some n.toNat else none
  | _ => none

def getInt (v : Value) (k : String) : Option Int :=
  match lookup v k with | some (.num n) => some n | _ => none

def getBool (v : Value) (k : String) : Option Bool :=
  match lookup v k with | some (.bool b) => some b | _ => none

def getStrs (v : Value) (k : String) : List String :=
  match lookup v k with
  | some (.arr xs) => xs.filterMap fun x => match x with | .str s => some s | _ => none
  | _ => []

def getArr (v : Value) (k : String) : Option (List Value) :=
  match lookup v k with | some (.arr xs) => some xs | _ => none

/-! ### Strictness theorems -/

theorem parseObj_rejects_duplicate_keys :
    parseObj 10 [] ['"', 'a', '"', ':', '1', ',', '"', 'a', '"', ':', '2', '}'] = none := rfl

theorem parseObj_accepts_single_key :
    parseObj 10 [] ['"', 'a', '"', ':', '1', '}'] = some ([("a", Value.num 1)], []) := rfl

end Rc.Json
