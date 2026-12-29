import Rc.Scheduler
/-!
Total 5-field cron parser producing `Rc.Scheduler.CronExpr` masks.
Layout matched exactly: `CronExpr {minute,hour,dom,month,dow : Nat}` in
that order, each a `Nat` bitmask; `Scheduler.matchesWall` tests membership
via `Nat.testBit mask value`, so bit `v` set iff `v` matches. Ranges:
minute 0–59, hour 0–23, dom 1–31, month 1–12, dow 0–6 (Sunday=0); dow
accepts 0–7, 7 normalized to 0 (`normalizeDow`), bit 7 never set parsed.
Syntax `*`, `*/step`, `a`, `a-b`, `a-b/step`, comma lists; month `jan`–`dec`
and dow `sun`–`sat` names are lower-cased before numeric parsing.
DOM/DOW: `matchesWall` conjunction (dom ∧ dow), unchanged, not Vixie OR.
Theorems `parse_total`, `mask_monotone_bounds`, `parse_star_matches_all`.
TODO proofs: full mask comprehension beyond star; `parseNatTotal`
characterization beyond the ≤10^6 bound. Only standard axioms.
-/
namespace Rc.CronParser
/-- Mask membership, exactly the predicate `Scheduler.matchesWall` uses. -/
def bitSet (mask v : Nat) : Bool := Nat.testBit mask v
def monthNames : List (String × Nat) :=
  [("jan", 1), ("feb", 2), ("mar", 3), ("apr", 4), ("may", 5), ("jun", 6),
   ("jul", 7), ("aug", 8), ("sep", 9), ("oct", 10), ("nov", 11), ("dec", 12)]
/-- Sunday is 0; numeric 7 also means Sunday, normalized later. -/
def dowNames : List (String × Nat) :=
  [("sun", 0), ("mon", 1), ("tue", 2), ("wed", 3), ("thu", 4), ("fri", 5), ("sat", 6)]
def isWs (c : Char) : Bool := c == ' ' || c == '\t' || c == '\n' || c == '\r'
/-- Split on whitespace runs, dropping empty tokens. -/
def splitWsAux : List Char → String → List String → List String
  | [], cur, acc => if cur.isEmpty then acc.reverse else (cur :: acc).reverse
  | c :: cs, cur, acc =>
    if isWs c then splitWsAux cs "" (if cur.isEmpty then acc else cur :: acc)
    else splitWsAux cs (cur.push c) acc
def splitFields (s : String) : List String := splitWsAux s.toList "" []
/-- Split on one separator, keeping empties so `1,,2`, `1-`, `a/` fail. -/
def splitKeepAux (sep : Char) : List Char → String → List String → List String
  | [], cur, acc => (cur :: acc).reverse
  | c :: cs, cur, acc =>
    if c == sep then splitKeepAux sep cs "" (cur :: acc)
    else splitKeepAux sep cs (cur.push c) acc
def splitKeep (sep : Char) (s : String) : List String := splitKeepAux sep s.toList "" []
def lowerStr (s : String) : String := s.toList.foldl (fun acc c => acc.push c.toLower) ""
/-- Digits only, no sign; values above 10^6 are rejected. -/
def parseNatAux : List Char → Nat → Option Nat
  | [], acc => some acc
  | c :: cs, acc =>
    let n := c.toNat
    if 48 ≤ n ∧ n ≤ 57 then
      let acc' := acc * 10 + (n - 48)
      if 1000000 < acc' then none else parseNatAux cs acc'
    else none
def parseNatTotal (s : String) : Option Nat := if s.isEmpty then none else parseNatAux s.toList 0
/-- Names (lower-cased) map before numeric parsing. -/
def parseValue (names : List (String × Nat)) (tok : String) : Option Nat :=
  match names.find? (fun p => p.1 == lowerStr tok) with
  | some p => some p.2
  | none => parseNatTotal tok
/-- OR of `2^v` over a list: bit `v` set iff `v` is in the list. -/
def maskOf (vs : List Nat) : Nat := vs.foldl (fun acc v => acc ||| (2 ^ v)) 0
/-- `a, a+step, … ≤ b` (step ≥ 1 is checked by callers). -/
def steppedValues (a b step : Nat) : List Nat :=
  (List.range (b + 1)).filter fun v => decide (a ≤ v ∧ v ≤ b ∧ (v - a) % step = 0)
/-- Sunday normalization: move bit 7 to bit 0, clearing bit 7. -/
def normalizeDow (m : Nat) : Nat := if Nat.testBit m 7 then (m ^^^ (2 ^ 7)) ||| 1 else m
/-- One element: `*`/`*/step`, `a`, `a-b`/`a-b/step`; `a/step` is rejected. -/
def parseBase (base : String) (lo hi : Nat) (names : List (String × Nat))
    (step : Option Nat) : Option Nat :=
  if base == "*" then some (maskOf (steppedValues lo hi (step.getD 1)))
  else match splitKeep '-' base with
    | [tok] => match step with
      | some _ => none
      | none => match parseValue names tok with
        | none => none
        | some v => if lo ≤ v ∧ v ≤ hi then some (maskOf [v]) else none
    | [aTok, bTok] =>
      match parseValue names aTok, parseValue names bTok with
      | some a, some b =>
        if lo ≤ a ∧ a ≤ b ∧ b ≤ hi then some (maskOf (steppedValues a b (step.getD 1))) else none
      | _, _ => none
    | _ => none
/-- One comma element, with optional `/step` (step ≥ 1). -/
def parsePartMask (part : String) (lo hi : Nat) (names : List (String × Nat)) : Option Nat :=
  match splitKeep '/' part with
  | [base] => parseBase base lo hi names none
  | [base, stepStr] => match parseNatTotal stepStr with
    | none => none
    | some step => if 1 ≤ step then parseBase base lo hi names (some step) else none
  | _ => none
/-- Fold comma elements with `|||`; any bad element rejects the field. -/
def parseFieldAux (lo hi : Nat) (names : List (String × Nat)) : List String → Nat → Option Nat
  | [], acc => some acc
  | part :: parts, acc => match parsePartMask part lo hi names with
    | none => none
    | some m => parseFieldAux lo hi names parts (acc ||| m)
def parseField (spec : String) (lo hi : Nat) (names : List (String × Nat)) : Option Nat :=
  parseFieldAux lo hi names (splitKeep ',' spec) 0
/-- Exactly five fields, else `none`; ranges minute 0–59, hour 0–23, dom 1–31, month 1–12, dow 0–7→0. -/
def parseCron (s : String) : Option Scheduler.CronExpr :=
  match splitFields s with
  | [f1, f2, f3, f4, f5] => do
    let minute ← parseField f1 0 59 []
    let hour ← parseField f2 0 23 []
    let dom ← parseField f3 1 31 []
    let month ← parseField f4 1 12 monthNames
    let dowMask ← parseField f5 0 7 dowNames
    pure ⟨minute, hour, dom, month, normalizeDow dowMask⟩
  | _ => none
theorem parse_total (s : String) : ∃ r, parseCron s = r := ⟨parseCron s, rfl⟩
theorem testBit_maskOfFold_of_true {vs : List Nat} {acc v : Nat}
    (h : Nat.testBit acc v = true) :
    Nat.testBit (vs.foldl (fun a x => a ||| (2 ^ x)) acc) v = true := by
  induction vs generalizing acc with
  | nil => exact h
  | cons x xs ih => exact ih (by simp [Nat.testBit_or, h])
theorem testBit_maskOfFold_of_mem {vs : List Nat} {acc v : Nat} (h : v ∈ vs) :
    Nat.testBit (vs.foldl (fun a x => a ||| (2 ^ x)) acc) v = true := by
  induction vs generalizing acc with
  | nil => simp at h
  | cons x xs ih =>
    rcases List.mem_cons.mp h with rfl | hxs
    · exact testBit_maskOfFold_of_true (acc := acc ||| (2 ^ v)) (by simp [Nat.testBit_or, Nat.testBit_two_pow_self])
    · exact ih hxs
theorem bitSet_maskOf_of_mem {vs : List Nat} {v : Nat} (h : v ∈ vs) :
    bitSet (maskOf vs) v = true :=
  testBit_maskOfFold_of_mem h
theorem testBit_maskOfFold_eq_false {vs : List Nat} {acc bound u : Nat}
    (hacc : Nat.testBit acc u = false) (hvs : ∀ v ∈ vs, v ≤ bound) (hu : bound < u) :
    Nat.testBit (vs.foldl (fun a x => a ||| (2 ^ x)) acc) u = false := by
  induction vs generalizing acc with
  | nil => exact hacc
  | cons x xs ih =>
    have hx : x ≤ bound := hvs x (by simp)
    apply ih _ (fun v hv => hvs v (List.mem_cons_of_mem x hv))
    simp [Nat.testBit_or, hacc, Nat.testBit_two_pow_of_ne (show x ≠ u by omega)]
theorem bitSet_maskOf_eq_false_of_forall_le {vs : List Nat} {bound u : Nat}
    (hvs : ∀ v ∈ vs, v ≤ bound) (hu : bound < u) : bitSet (maskOf vs) u = false :=
  testBit_maskOfFold_eq_false (Nat.zero_testBit u) hvs hu
theorem steppedValues_le {a b step v : Nat} (h : v ∈ steppedValues a b step) :
    a ≤ v ∧ v ≤ b ∧ (v - a) % step = 0 := by
  unfold steppedValues at h
  rw [List.mem_filter] at h
  exact of_decide_eq_true h.2
theorem mem_steppedValues {a b step v : Nat} (h1 : a ≤ v) (h2 : v ≤ b)
    (h3 : (v - a) % step = 0) : v ∈ steppedValues a b step := by
  unfold steppedValues
  rw [List.mem_filter]
  exact ⟨List.mem_range.mpr (by omega), by simp [h1, h2, h3]⟩
theorem parseBase_bound {base : String} {lo hi : Nat} {names : List (String × Nat)}
    {step : Option Nat} {m v : Nat} (h : parseBase base lo hi names step = some m)
    (hv : hi < v) : bitSet m v = false := by
  by_cases hstar : base = "*"
  · have hstarB : (base == "*") = true := by simp [hstar]
    simp [parseBase, hstarB] at h
    obtain rfl := h
    exact bitSet_maskOf_eq_false_of_forall_le (fun w hw => (steppedValues_le hw).2.1) hv
  · have hstarB : (base == "*") = false := by simp [hstar]
    cases hsplit : splitKeep '-' base with
    | nil => simp [parseBase, hstarB, hsplit] at h
    | cons tok rest =>
      cases rest with
      | nil =>
        cases step with
        | some s => simp [parseBase, hstarB, hsplit] at h
        | none =>
          cases hval : parseValue names tok with
          | none => simp [parseBase, hstarB, hsplit, hval] at h
          | some val =>
            by_cases hcond : lo ≤ val ∧ val ≤ hi
            · simp [parseBase, hstarB, hsplit, hval, hcond] at h
              obtain rfl := h
              apply bitSet_maskOf_eq_false_of_forall_le (bound := hi) _ hv
              intro w hw
              rw [List.mem_singleton] at hw
              rw [hw]
              exact hcond.2
            · simp [parseBase, hstarB, hsplit, hval, hcond] at h
      | cons tok2 rest2 =>
        cases rest2 with
        | nil =>
          cases haval : parseValue names tok with
          | none => simp [parseBase, hstarB, hsplit, haval] at h
          | some a =>
            cases hbval : parseValue names tok2 with
            | none => simp [parseBase, hstarB, hsplit, haval, hbval] at h
            | some b =>
              by_cases hcond : lo ≤ a ∧ a ≤ b ∧ b ≤ hi
              · simp [parseBase, hstarB, hsplit, haval, hbval, hcond] at h
                obtain rfl := h
                apply bitSet_maskOf_eq_false_of_forall_le (bound := hi) _ hv
                intro w hw
                have hle := (steppedValues_le hw).2.1
                have hle2 : b ≤ hi := hcond.2.2
                omega
              · simp [parseBase, hstarB, hsplit, haval, hbval, hcond] at h
        | cons _ _ => simp [parseBase, hstarB, hsplit] at h
theorem parsePartMask_bound {part : String} {lo hi : Nat} {names : List (String × Nat)}
    {m v : Nat} (h : parsePartMask part lo hi names = some m) (hv : hi < v) :
    bitSet m v = false := by
  cases hsplit : splitKeep '/' part with
  | nil => simp [parsePartMask, hsplit] at h
  | cons base rest =>
    cases rest with
    | nil =>
      simp [parsePartMask, hsplit] at h
      exact parseBase_bound h hv
    | cons stepStr rest2 =>
      cases rest2 with
      | nil =>
        cases hstepv : parseNatTotal stepStr with
        | none => simp [parsePartMask, hsplit, hstepv] at h
        | some step =>
          by_cases hs1 : 1 ≤ step
          · simp [parsePartMask, hsplit, hstepv, hs1] at h
            exact parseBase_bound h hv
          · simp [parsePartMask, hsplit, hstepv, hs1] at h
      | cons _ _ => simp [parsePartMask, hsplit] at h
theorem parseFieldAux_bound {lo hi : Nat} {names : List (String × Nat)}
    {parts : List String} {acc m v : Nat}
    (h : parseFieldAux lo hi names parts acc = some m)
    (hacc : ∀ u, hi < u → bitSet acc u = false) (hv : hi < v) : bitSet m v = false := by
  induction parts generalizing acc with
  | nil =>
    simp [parseFieldAux] at h
    obtain rfl := h
    exact hacc v hv
  | cons part parts ih =>
    cases hm : parsePartMask part lo hi names with
    | none => simp [parseFieldAux, hm] at h
    | some pm =>
      simp [parseFieldAux, hm] at h
      exact ih h (fun u hu => by
        have h1 : Nat.testBit acc u = false := hacc u hu
        have h2 : Nat.testBit pm u = false := parsePartMask_bound hm hu
        simp [bitSet, Nat.testBit_or, h1, h2])
/-- A successfully parsed field sets no bit above its declared maximum. -/
theorem mask_monotone_bounds {spec : String} {lo hi : Nat} {names : List (String × Nat)}
    {mask v : Nat} (h : parseField spec lo hi names = some mask) (hv : hi < v) :
    bitSet mask v = false :=
  parseFieldAux_bound h (fun u _ => Nat.zero_testBit u) hv
theorem splitKeep_comma_star : splitKeep ',' "*" = ["*"] := by decide
theorem splitKeep_slash_star : splitKeep '/' "*" = ["*"] := by decide
theorem parsePartMask_star (lo hi : Nat) (names : List (String × Nat)) :
    parsePartMask "*" lo hi names = some (maskOf (steppedValues lo hi 1)) := by
  simp [parsePartMask, splitKeep_slash_star, parseBase]
theorem parseField_star_some (lo hi : Nat) (names : List (String × Nat)) :
    parseField "*" lo hi names = some (maskOf (steppedValues lo hi 1)) := by
  simp [parseField, splitKeep_comma_star, parseFieldAux, parsePartMask_star]
/-- Star membership: every value in `[lo, hi]` has its bit set. -/
theorem parseField_star_bitSet {lo hi v : Nat} {names : List (String × Nat)}
    (hlo : lo ≤ v) (hhi : v ≤ hi) :
    ∃ mask, parseField "*" lo hi names = some mask ∧ bitSet mask v = true :=
  ⟨_, parseField_star_some lo hi names,
   bitSet_maskOf_of_mem (mem_steppedValues hlo hhi (Nat.mod_one _))⟩
theorem parseCron_star :
    parseCron " * * * * *" = some ⟨maskOf (steppedValues 0 59 1), maskOf (steppedValues 0 23 1),
      maskOf (steppedValues 1 31 1), maskOf (steppedValues 1 12 1), normalizeDow (maskOf (steppedValues 0 7 1))⟩ := by
  decide
/-- The all-stars expression's minute mask has every bit 0–59 set. -/
theorem parse_star_matches_all {v : Nat} (hv : v < 60) :
    bitSet (((parseCron " * * * * *").map Scheduler.CronExpr.minute).getD 0) v = true := by
  rw [parseCron_star]
  simp only [Option.map_some, Option.getD_some]
  exact bitSet_maskOf_of_mem (mem_steppedValues (Nat.zero_le v) (by omega) (Nat.mod_one _))
/-- Field extraction helpers for the concrete examples below. -/
def minuteOf (s : String) : Option Nat := (parseCron s).map Scheduler.CronExpr.minute
def monthOf (s : String) : Option Nat := (parseCron s).map Scheduler.CronExpr.month
def dowOf (s : String) : Option Nat := (parseCron s).map Scheduler.CronExpr.dow
example : parseCron "* * * * * *" = none := by decide
example : parseCron "61 * * * *" = none := by decide
example : parseCron "a b c d e" = none := by decide
example : parseCron "*/0 * * * *" = none := by decide
example : parseCron "20-10 * * * *" = none := by decide
example : parseCron "* * * * 8" = none := by decide
example : bitSet ((dowOf "0 0 * * sun").getD 99) 0 = true := by decide
example : (dowOf "0 0 * * sun").getD 99 = 1 := by decide
example : bitSet ((dowOf "0 0 * * 7").getD 99) 0 = true := by decide
example : bitSet ((dowOf "0 0 * * 7").getD 99) 7 = false := by decide
example : bitSet ((minuteOf "*/15 * * * *").getD 99) 0 = true := by decide
example : bitSet ((minuteOf "*/15 * * * *").getD 99) 15 = true := by decide
example : bitSet ((minuteOf "*/15 * * * *").getD 99) 30 = true := by decide
example : bitSet ((minuteOf "*/15 * * * *").getD 99) 45 = true := by decide
example : bitSet ((minuteOf "*/15 * * * *").getD 99) 1 = false := by decide
example : bitSet ((minuteOf "*/15 * * * *").getD 99) 16 = false := by decide
example : bitSet ((minuteOf "10-20/5 * * * *").getD 99) 10 = true := by decide
example : bitSet ((minuteOf "10-20/5 * * * *").getD 99) 15 = true := by decide
example : bitSet ((minuteOf "10-20/5 * * * *").getD 99) 20 = true := by decide
example : bitSet ((minuteOf "10-20/5 * * * *").getD 99) 11 = false := by decide
example : bitSet ((minuteOf "10-20/5 * * * *").getD 99) 21 = false := by decide
example : bitSet ((monthOf "0 9 * JAN-MAR mon-fri").getD 99) 2 = true := by decide
example : bitSet ((dowOf "0 9 * JAN-MAR mon-fri").getD 99) 5 = true := by decide
example : bitSet ((dowOf "0 9 * JAN-MAR mon-fri").getD 99) 6 = false := by decide
/-- DOM∧DOW conjunction (`matchesWall` unchanged): 2026-01-01 Thu, 2026-01-04 Sun, so `0 0 1 * sun` matches neither. -/
example : Scheduler.matchesWall ((parseCron "0 0 1 * sun").getD ⟨0, 0, 0, 0, 0⟩) ⟨2026, 1, 1, 0, 0⟩ = false ∧
  Scheduler.matchesWall ((parseCron "0 0 1 * sun").getD ⟨0, 0, 0, 0, 0⟩) ⟨2026, 1, 4, 0, 0⟩ = false := by decide
end Rc.CronParser
