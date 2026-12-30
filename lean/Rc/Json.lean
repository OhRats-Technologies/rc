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

def escChars : List Char → List Char
  | [] => []
  | '"' :: cs => '\\' :: '"' :: escChars cs
  | '\\' :: cs => '\\' :: '\\' :: escChars cs
  | '\n' :: cs => '\\' :: 'n' :: escChars cs
  | '\r' :: cs => '\\' :: 'r' :: escChars cs
  | '\t' :: cs => '\\' :: 't' :: escChars cs
  | c :: cs => c :: escChars cs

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

def parseStrAux : List Char → List Char → Option (String × List Char)
  | [], _ => none
  | '"' :: rest, acc => some (String.ofList acc.reverse, rest)
  | '\\' :: 'u' :: h1 :: h2 :: h3 :: h4 :: rest, acc =>
      match hexDigitVal h1, hexDigitVal h2, hexDigitVal h3, hexDigitVal h4 with
      | some a, some b, some c, some d =>
          let cp := a * 4096 + b * 256 + c * 16 + d
          parseStrAux rest (Char.ofNat cp :: acc)
      | _, _, _, _ => none
  | '\\' :: c :: rest, acc =>
      let ch := match c with
        | 'n' => '\n' | 'r' => '\r' | 't' => '\t' | '"' => '"' | '\\' => '\\'
        | '/' => '/' | 'b' => Char.ofNat 8 | 'f' => Char.ofNat 12 | _ => c
      parseStrAux rest (ch :: acc)
  | c :: rest, acc => parseStrAux rest (c :: acc)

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
          | r2 => (parseObj fuel r2).map fun (ps, rest) => (.obj ps, rest)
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

def parseObj : Nat → List Char → Option (List (String × Value) × List Char)
  | 0, _ => none
  | fuel + 1, cs =>
      (parseStr (skipWs cs)).bind fun (k, r) =>
        match skipWs r with
        | ':' :: r2 =>
            (parseVal fuel r2).bind fun (v, r3) =>
              match skipWs r3 with
              | ',' :: r4 => (parseObj fuel r4).map fun (ps, r5) => ((k, v) :: ps, r5)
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

end Rc.Json
