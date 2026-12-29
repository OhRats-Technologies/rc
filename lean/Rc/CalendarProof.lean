/-!
CalendarProof: Hinnant civil-calendar inverse (Int-generalised).

Replicates `Rc.Scheduler`'s stages (Nat `civilFromDays`, Int
`daysFromCivilInt`, used by `localWall`/`dowOfWall`) as named defs
with the same constants; no Scheduler import (standalone core).
Scheduler only feeds `days + 719468 ≥ 0`; here Int floor division
makes every `z : Int` work. Correction: forward roundtrip needs
`d ≤ daysInMonth y m` (bare `d ≤ 31` fails, e.g. 2023-02-31).
Theorems: `yoe_recover`, `civil_roundtrip`,
`daysFromCivil_civilFromDays`, `month_lengths`, `month_length_dec`,
`feb29_valid_iff_isLeap`, `feb29_2024_gap`, `doe_bounds`, `yoe_le_399`.
Axioms: standard only; no new axioms.
-/
namespace Rc.CalendarProof

/-- Gregorian leap year: divisible by 4 and not by 100, or by 400. -/
def isLeap (y : Int) : Prop := (y % 4 = 0 ∧ y % 100 ≠ 0) ∨ y % 400 = 0
instance (y : Int) : Decidable (isLeap y) :=
  inferInstanceAs (Decidable ((y % 4 = 0 ∧ y % 100 ≠ 0) ∨ y % 400 = 0))
/-- Month length table (February via `isLeap`); default 31. -/
def daysInMonth (y : Int) (m : Nat) : Nat :=
  if m = 2 then (if isLeap y then 29 else 28) else if m = 4 ∨ m = 6 ∨ m = 9 ∨ m = 11 then 30 else 31
/-- A date `y-m-d` that exists in the Gregorian calendar. -/
def validDate (y : Int) (m d : Nat) : Prop := 1 ≤ m ∧ m ≤ 12 ∧ 1 ≤ d ∧ d ≤ daysInMonth y m

/-- Hinnant stage: year shifted so the year starts in March. -/
def adjYear (y : Int) (m : Nat) : Int := if m ≤ 2 then y - 1 else y
def eraOfAdjYear (yAdj : Int) : Int := yAdj / 400
def yoeOfAdjYear (yAdj : Int) : Int := yAdj - eraOfAdjYear yAdj * 400
/-- Month index from March: Mar=0, …, Jan=10, Feb=11. -/
def mpOfMonth (m : Nat) : Int := if 2 < m then (m : Int) - 3 else (m : Int) + 9
def doyOfDate (mp : Int) (d : Nat) : Int := (153 * mp + 2) / 5 + (d : Int) - 1
def doeOfDate (yoe doy : Int) : Int := 365 * yoe + yoe / 4 - yoe / 100 + doy
/-- Hinnant `days_from_civil` over `Int`: days since 1970-01-01. -/
def daysFromCivil (y : Int) (m d : Nat) : Int :=
  eraOfAdjYear (adjYear y m) * 146097 + doeOfDate (yoeOfAdjYear (adjYear y m)) (doyOfDate (mpOfMonth m) d) - 719468

def eraOfDays (z : Int) : Int := (z + 719468) / 146097
def doeOfDays (z : Int) : Int := (z + 719468) % 146097
def yoeOfDoe (doe : Int) : Int := (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
def doyOfDoeYoe (doe yoe : Int) : Int := doe - (365 * yoe + yoe / 4 - yoe / 100)
def doyOfDays (z : Int) : Int := doyOfDoeYoe (doeOfDays z) (yoeOfDoe (doeOfDays z))
def mpOfDoy (doy : Int) : Int := (5 * doy + 2) / 153
def dayOfDoy (doy : Int) : Int := doy - (153 * mpOfDoy doy + 2) / 5 + 1
def monthOfMp (mp : Int) : Int := if mp < 10 then mp + 3 else mp - 9
/-- Hinnant `civil_from_days` over `Int` (floor era division). -/
def civilFromDays (z : Int) : Int × Nat × Nat :=
  let m := monthOfMp (mpOfDoy (doyOfDays z))
  (if m ≤ 2 then yoeOfDoe (doeOfDays z) + eraOfDays z * 400 + 1 else yoeOfDoe (doeOfDays z) + eraOfDays z * 400,
   m.toNat, (dayOfDoy (doyOfDays z)).toNat)

theorem doe_bounds (z : Int) : 0 ≤ doeOfDays z ∧ doeOfDays z < 146097 := by unfold doeOfDays; omega
theorem yoe_le_399 {doe : Int} (_h0 : 0 ≤ doe) (_h1 : doe ≤ 146096) :
    0 ≤ yoeOfDoe doe ∧ yoeOfDoe doe ≤ 399 := by unfold yoeOfDoe; omega
theorem yoeOfAdjYear_bounds (yAdj : Int) : 0 ≤ yoeOfAdjYear yAdj ∧ yoeOfAdjYear yAdj < 400 := by
  unfold yoeOfAdjYear eraOfAdjYear; omega

/-- Hard inversion: Hinnant's `yoe` formula recovers `yoe` from `doe`.
Bare `doy ≤ 365` is false (e.g. `yoe=398, doy=365` gives 399); equality
only in the leap-adjusted case. Proof: `omega` on each division
identity separately, then assembled by `omega`. -/
theorem yoe_recover {yoe doy doe : Int} (_h1 : 0 ≤ yoe) (_h2 : yoe ≤ 399) (_h3 : 0 ≤ doy)
    (h4 : doy ≤ 364 ∨ (doy = 365 ∧ yoe % 4 = 3 ∧ yoe ≠ 99 ∧ yoe ≠ 199 ∧ yoe ≠ 299))
    (hdoe : doe = doeOfDate yoe doy) : yoeOfDoe doe = yoe := by
  have hdoe' : doe = 365 * yoe + yoe / 4 - yoe / 100 + doy := hdoe
  unfold yoeOfDoe
  rcases h4 with ht | ⟨rfl, ha4, ha99, ha199, ha299⟩
  · have hg : doe / 36524 = yoe / 100 := by omega
    have hh : doe / 146096 = 0 := by omega
    have hf1 : yoe / 4 ≤ doe / 1460 := by omega
    have hf2 : doe / 1460 ≤ yoe / 4 + 1 := by omega
    by_cases ht0 : doy = 0
    · have hf : doe / 1460 = yoe / 4 := by omega
      omega
    · omega
  · have hf : doe / 1460 = yoe / 4 + 1 := by omega
    by_cases ha399 : yoe = 399
    · subst ha399; omega
    · have hg : doe / 36524 = yoe / 100 := by omega
      have hh : doe / 146096 = 0 := by omega
      omega

/-- Reverse `doy` bounds from `doe` alone (converse direction). -/
theorem doyOfDays_bounds (z : Int) : 0 ≤ doyOfDays z ∧ doyOfDays z ≤ 365 := by
  have h0 : 0 ≤ doeOfDays z := (doe_bounds z).1
  have h1 : doeOfDays z ≤ 146096 := by have h := (doe_bounds z).2; omega
  have hA : yoeOfDoe (doeOfDays z) / 4 ≤ doeOfDays z / 1460 ∧ doeOfDays z / 1460 ≤ yoeOfDoe (doeOfDays z) / 4 + 1 := by
    unfold yoeOfDoe; omega
  have hB : doeOfDays z / 36524 - doeOfDays z / 146096 = yoeOfDoe (doeOfDays z) / 100 := by
    by_cases htop : doeOfDays z = 146096
    · rw [htop]; rfl
    · unfold yoeOfDoe; omega
  unfold doyOfDays doyOfDoeYoe yoeOfDoe at *
  omega

theorem mpOfDoy_bounds {doy : Int} (_h0 : 0 ≤ doy) (_h1 : doy ≤ 365) : 0 ≤ mpOfDoy doy ∧ mpOfDoy doy ≤ 11 := by
  unfold mpOfDoy; omega
theorem dayOfDoy_bounds {doy : Int} (_h0 : 0 ≤ doy) (_h1 : doy ≤ 365) : 1 ≤ dayOfDoy doy ∧ dayOfDoy doy ≤ 31 := by
  unfold dayOfDoy mpOfDoy; omega
theorem monthOfMp_bounds {mp : Int} (_h0 : 0 ≤ mp) (_h1 : mp ≤ 11) : 1 ≤ monthOfMp mp ∧ monthOfMp mp ≤ 12 := by
  unfold monthOfMp; omega
theorem mpOfMonth_monthOfMp {mp : Int} (_h0 : 0 ≤ mp) (_h1 : mp ≤ 11) : mpOfMonth (monthOfMp mp).toNat = mp := by
  unfold mpOfMonth monthOfMp; omega

/-- Forward roundtrip given month-stage recoveries (`hmp`, `hm`) and the leap-adjusted `doy` condition. -/
theorem civil_roundtrip_of {y : Int} {m d : Nat} (hm1 : 1 ≤ m) (hm12 : m ≤ 12) (hd1 : 1 ≤ d)
    (hmp : mpOfDoy (doyOfDate (mpOfMonth m) d) = mpOfMonth m) (hm : monthOfMp (mpOfMonth m) = (m : Int))
    (hdoy : doyOfDate (mpOfMonth m) d ≤ 364
      ∨ (doyOfDate (mpOfMonth m) d = 365 ∧ yoeOfAdjYear (adjYear y m) % 4 = 3
         ∧ yoeOfAdjYear (adjYear y m) ≠ 99 ∧ yoeOfAdjYear (adjYear y m) ≠ 199
         ∧ yoeOfAdjYear (adjYear y m) ≠ 299)) :
    civilFromDays (daysFromCivil y m d) = (y, m, d) := by
  let yoe := yoeOfAdjYear (adjYear y m)
  let doy := doyOfDate (mpOfMonth m) d
  let doe := doeOfDate yoe doy
  have hdoy' : doy ≤ 364 ∨ (doy = 365 ∧ yoe % 4 = 3 ∧ yoe ≠ 99 ∧ yoe ≠ 199 ∧ yoe ≠ 299) := hdoy
  have hmp' : mpOfDoy doy = mpOfMonth m := hmp
  have hyoeB : 0 ≤ yoe ∧ yoe < 400 := yoeOfAdjYear_bounds _
  have hdoyEq : doy = (153 * mpOfMonth m + 2) / 5 + (d : Int) - 1 := rfl
  have hmp0 : 0 ≤ mpOfMonth m := by unfold mpOfMonth; omega
  have hdoy0 : 0 ≤ doy := by omega
  have hdoy365 : doy ≤ 365 := by omega
  have hdoeEq : doe = 365 * yoe + yoe / 4 - yoe / 100 + doy := rfl
  have hdoeB : 0 ≤ doe ∧ doe < 146097 := by omega
  have hdays : daysFromCivil y m d = eraOfAdjYear (adjYear y m) * 146097 + doe - 719468 := rfl
  have heraZ : eraOfDays (daysFromCivil y m d) = eraOfAdjYear (adjYear y m) := by unfold eraOfDays; omega
  have hdoeZ : doeOfDays (daysFromCivil y m d) = doe := by unfold doeOfDays; omega
  have hyoeZ : yoeOfDoe (doeOfDays (daysFromCivil y m d)) = yoe := by
    rw [hdoeZ]; exact yoe_recover hyoeB.1 (by omega) hdoy0 hdoy' rfl
  have hdoyZ : doyOfDays (daysFromCivil y m d) = doy := by
    unfold doyOfDays doyOfDoeYoe; rw [hyoeZ, hdoeZ]; omega
  have hdayDate : dayOfDoy doy = (d : Int) := by
    have hdayEq : dayOfDoy doy = doy - (153 * mpOfMonth m + 2) / 5 + 1 := by unfold dayOfDoy; rw [hmp']
    rw [hdayEq]; omega
  have hsum : yoe + eraOfAdjYear (adjYear y m) * 400 = adjYear y m := by
    have h : yoe = adjYear y m - eraOfAdjYear (adjYear y m) * 400 := rfl
    omega
  have hmNat : ((m : Int).toNat : Nat) = m := by simp
  unfold civilFromDays
  simp only [heraZ, hyoeZ, hdoyZ, hmp', hm, hdayDate, hmNat]
  by_cases hm2 : m ≤ 2
  · have hm2Int : (m : Int) ≤ 2 := by omega
    have hadjEq : adjYear y m = y - 1 := by simp [adjYear, hm2]
    have hsum' : yoe + eraOfAdjYear (y - 1) * 400 = y - 1 := by rw [← hadjEq]; exact hsum
    simp [hm2Int, hadjEq]; omega
  · have hm2Int : ¬(m : Int) ≤ 2 := by omega
    have hadjEq : adjYear y m = y := by simp [adjYear, hm2]
    have hsum' : yoe + eraOfAdjYear y * 400 = y := by rw [← hadjEq]; exact hsum
    simp [hm2Int, hadjEq]; omega

/-- Forward roundtrip for valid dates (`d ≤ daysInMonth y m`; bare `d ≤ 31` is false). -/
theorem civil_roundtrip {y : Int} {m d : Nat} (hm1 : 1 ≤ m) (hm12 : m ≤ 12) (hd1 : 1 ≤ d) (hd : d ≤ daysInMonth y m) :
    civilFromDays (daysFromCivil y m d) = (y, m, d) := by
  have hmp : mpOfDoy (doyOfDate (mpOfMonth m) d) = mpOfMonth m := by
    by_cases hFeb : m = 2
    · subst hFeb
      by_cases hLeap : isLeap y <;> simp [daysInMonth, hLeap] at hd <;> (unfold mpOfDoy doyOfDate mpOfMonth; omega)
    by_cases h30 : m = 4 ∨ m = 6 ∨ m = 9 ∨ m = 11
    · rcases h30 with rfl | rfl | rfl | rfl <;> simp [daysInMonth] at hd <;> (unfold mpOfDoy doyOfDate mpOfMonth; omega)
    · simp only [not_or] at h30
      obtain ⟨h4, h6, h9, h11⟩ := h30
      have hd31 : d ≤ 31 := by simpa [daysInMonth, hFeb, h4, h6, h9, h11] using hd
      have hcases : m = 1 ∨ m = 3 ∨ m = 5 ∨ m = 7 ∨ m = 8 ∨ m = 10 ∨ m = 12 := by omega
      rcases hcases with rfl | rfl | rfl | rfl | rfl | rfl | rfl <;> (unfold mpOfDoy doyOfDate mpOfMonth; omega)
  have hm : monthOfMp (mpOfMonth m) = (m : Int) := by unfold monthOfMp mpOfMonth; omega
  have hdoy : doyOfDate (mpOfMonth m) d ≤ 364 ∨ (doyOfDate (mpOfMonth m) d = 365
      ∧ yoeOfAdjYear (adjYear y m) % 4 = 3 ∧ yoeOfAdjYear (adjYear y m) ≠ 99
      ∧ yoeOfAdjYear (adjYear y m) ≠ 199 ∧ yoeOfAdjYear (adjYear y m) ≠ 299) := by
    by_cases hFeb : m = 2
    · subst hFeb
      by_cases hLeap : isLeap y
      · have hd29 : d ≤ 29 := by simpa [daysInMonth, hLeap] using hd
        by_cases hd29eq : d = 29
        · have hLeap' : (y % 4 = 0 ∧ y % 100 ≠ 0) ∨ y % 400 = 0 := hLeap
          have hy4 : yoeOfAdjYear (adjYear y 2) % 4 = 3 := by show yoeOfAdjYear (y - 1) % 4 = 3; unfold yoeOfAdjYear eraOfAdjYear; omega
          have hy99 : yoeOfAdjYear (adjYear y 2) ≠ 99 := by show yoeOfAdjYear (y - 1) ≠ 99; unfold yoeOfAdjYear eraOfAdjYear; omega
          have hy199 : yoeOfAdjYear (adjYear y 2) ≠ 199 := by show yoeOfAdjYear (y - 1) ≠ 199; unfold yoeOfAdjYear eraOfAdjYear; omega
          have hy299 : yoeOfAdjYear (adjYear y 2) ≠ 299 := by show yoeOfAdjYear (y - 1) ≠ 299; unfold yoeOfAdjYear eraOfAdjYear; omega
          exact Or.inr ⟨by unfold doyOfDate mpOfMonth; omega, hy4, hy99, hy199, hy299⟩
        · refine Or.inl ?_
          have hd28 : d ≤ 28 := by omega
          unfold doyOfDate mpOfMonth; omega
      · have hd28 : d ≤ 28 := by simpa [daysInMonth, hLeap] using hd
        refine Or.inl ?_
        unfold doyOfDate mpOfMonth; omega
    · refine Or.inl ?_
      have hmp10 : mpOfMonth m ≤ 10 := by unfold mpOfMonth; omega
      have hd31 : d ≤ 31 := by by_cases h30 : m = 4 ∨ m = 6 ∨ m = 9 ∨ m = 11 <;> simp [daysInMonth, hFeb, h30] at hd <;> omega
      unfold doyOfDate; omega
  exact civil_roundtrip_of hm1 hm12 hd1 hmp hm hdoy

/-- Converse roundtrip for all `z : Int` (incl. negative days): no validity needed. -/
theorem daysFromCivil_civilFromDays (z : Int) :
    daysFromCivil (civilFromDays z).1 (civilFromDays z).2.1 (civilFromDays z).2.2 = z := by
  let doe := doeOfDays z
  let yoe := yoeOfDoe (doeOfDays z)
  let doy := doyOfDays z
  let mp := mpOfDoy doy
  let Y := (civilFromDays z).1
  let M := (civilFromDays z).2.1
  let D := (civilFromDays z).2.2
  have hb : 0 ≤ doe ∧ doe < 146097 := doe_bounds z
  have hyoeB : 0 ≤ yoe ∧ yoe ≤ 399 := yoe_le_399 hb.1 (by omega)
  have hdoyB : 0 ≤ doy ∧ doy ≤ 365 := doyOfDays_bounds z
  have hmpB : 0 ≤ mp ∧ mp ≤ 11 := mpOfDoy_bounds hdoyB.1 hdoyB.2
  have hdayB : 1 ≤ dayOfDoy doy ∧ dayOfDoy doy ≤ 31 := dayOfDoy_bounds hdoyB.1 hdoyB.2
  have hmonthB : 1 ≤ monthOfMp mp ∧ monthOfMp mp ≤ 12 := monthOfMp_bounds hmpB.1 hmpB.2
  have hY : Y = (if monthOfMp mp ≤ 2 then yoe + eraOfDays z * 400 + 1 else yoe + eraOfDays z * 400) := rfl
  have hM : M = (monthOfMp mp).toNat := rfl
  have hD : D = (dayOfDoy doy).toNat := rfl
  show daysFromCivil Y M D = z
  have hadj : adjYear Y M = yoe + eraOfDays z * 400 := by
    rw [hY, hM]
    by_cases hm2 : monthOfMp mp ≤ 2
    · have hm2Nat : (monthOfMp mp).toNat ≤ 2 := by omega
      unfold adjYear; rw [ite_eq_left hm2, ite_eq_left hm2Nat]; omega
    · have hm2Nat : ¬(monthOfMp mp).toNat ≤ 2 := by omega
      unfold adjYear; rw [ite_eq_right hm2, ite_eq_right hm2Nat]
  have heraAdj : eraOfAdjYear (adjYear Y M) = eraOfDays z := by rw [hadj]; unfold eraOfAdjYear; omega
  have hyoeAdj : yoeOfAdjYear (adjYear Y M) = yoe := by rw [hadj]; unfold yoeOfAdjYear eraOfAdjYear; omega
  have hmpM : mpOfMonth (monthOfMp mp).toNat = mp := mpOfMonth_monthOfMp hmpB.1 hmpB.2
  have hdoyDate : doyOfDate (mpOfMonth M) D = doy := by
    rw [hM, hD]
    have hcast : ((dayOfDoy doy).toNat : Int) = dayOfDoy doy := by omega
    have hdayEq : dayOfDoy doy = doy - (153 * mp + 2) / 5 + 1 := rfl
    rw [hmpM]; unfold doyOfDate; rw [hcast, hdayEq]; omega
  have hdoeDate : doeOfDate (yoeOfAdjYear (adjYear Y M)) (doyOfDate (mpOfMonth M) D) = doe := by
    rw [hyoeAdj, hdoyDate]
    have hdoyEq : doy = doe - (365 * yoe + yoe / 4 - yoe / 100) := rfl
    unfold doeOfDate; omega
  unfold daysFromCivil
  rw [heraAdj, hdoeDate]
  have hdecomp : eraOfDays z * 146097 + doe = z + 719468 := by
    show eraOfDays z * 146097 + (z + 719468) % 146097 = z + 719468; unfold eraOfDays; omega
  omega

/-- February length: 29 iff leap (adjusted year changes Feb→Mar). -/
theorem feb_length (y : Int) : daysFromCivil y 3 1 - daysFromCivil y 2 1 = (daysInMonth y 2 : Int) := by
  have e3 : adjYear y 3 = y := rfl
  have e2 : adjYear y 2 = y - 1 := rfl
  by_cases hLeap : isLeap y
  · have hdim : daysInMonth y 2 = 29 := by simp [daysInMonth, hLeap]
    have hLeap' : (y % 4 = 0 ∧ y % 100 ≠ 0) ∨ y % 400 = 0 := hLeap
    rw [hdim]; unfold daysFromCivil; rw [e3, e2]
    simp only [eraOfAdjYear, yoeOfAdjYear, mpOfMonth, doyOfDate, doeOfDate]
    rcases hLeap' with ⟨h4, h100⟩ | h400 <;> omega
  · have hdim : daysInMonth y 2 = 28 := by simp [daysInMonth, hLeap]
    have h400 : y % 400 ≠ 0 := fun h => hLeap (Or.inr h)
    have h44 : y % 4 = 0 → y % 100 = 0 := by
      intro h4; by_cases h100 : y % 100 = 0
      · exact h100
      · exfalso; exact hLeap (Or.inl ⟨h4, h100⟩)
    rw [hdim]; unfold daysFromCivil; rw [e3, e2]
    simp only [eraOfAdjYear, yoeOfAdjYear, mpOfMonth, doyOfDate, doeOfDate]; omega

/-- Month lengths for `m ≤ 11`: next month's 1st minus this month's 1st. -/
theorem month_lengths {y : Int} {m : Nat} (hm1 : 1 ≤ m) (hm12 : m ≤ 11) :
    daysFromCivil y (m + 1) 1 - daysFromCivil y m 1 = (daysInMonth y m : Int) := by
  by_cases hFeb : m = 2
  · subst hFeb; exact feb_length y
  · have hcases : m = 1 ∨ m = 3 ∨ m = 4 ∨ m = 5 ∨ m = 6 ∨ m = 7 ∨ m = 8 ∨ m = 9 ∨ m = 10 ∨ m = 11 := by omega
    rcases hcases with rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl <;>
      (unfold daysFromCivil; simp [eraOfAdjYear, yoeOfAdjYear, mpOfMonth, doyOfDate, doeOfDate, adjYear, daysInMonth]; omega)

/-- December length: Dec 1 → next Jan 1 is 31 days (same adjusted year). -/
theorem month_length_dec (y : Int) : daysFromCivil (y + 1) 1 1 - daysFromCivil y 12 1 = 31 := by
  unfold daysFromCivil; simp only [eraOfAdjYear, yoeOfAdjYear, mpOfMonth, doyOfDate, doeOfDate, adjYear]; omega

/-- Feb 29 exists iff the year is leap. -/
theorem feb29_valid_iff_isLeap (y : Int) : validDate y 2 29 ↔ isLeap y := by
  unfold validDate; by_cases h : isLeap y <;> simp [daysInMonth, h]

/-- 2024 is leap: Feb 28 → Mar 1 spans Feb 29 (concrete `decide`). -/
theorem feb29_2024_gap : daysFromCivil 2024 3 1 - daysFromCivil 2024 2 28 = 2 := by decide

example : civilFromDays (daysFromCivil 2024 2 29) = (2024, 2, 29) := by decide
example : civilFromDays 0 = (1970, 1, 1) := rfl
end Rc.CalendarProof
