import Rc.FFI
import Rc.Effects

/-!
Scheduler evaluator over *instants*, replacing `components/scheduler/schedule/`.
Naming: the prompt's `Occurrence.at`/`matches` are Lean keywords, hence
`Occurrence.atMs` and `matchesWall` here.
- Search/fire key by absolute instants, never wall-time iteration. A fall-back
  repeated wall minute is two instants sharing one wall-based `occID` (as in
  Go); `nextOccurrence` filters `id ≠ last`, `tickOne` won't refire a consumed
  ID — the replay is excluded by construction.
- `CronExpr` bitmasks: minute 0–59, hour 0–23, dom 1–31, month 1–12, dow 0–6
  (Sun=0); wildcard = all field bits (parser's job). `matchesWall` is DOM∧DOW∧…;
  with all-bits wildcards it equals Go `matchesDay`: `dom ∧ (dowAll ∨ dow)`.
- `tickOne` fires for instant `now` (composition wakes at `nextOccurrence`);
  no Go latest-in-`(checked,now]` catch-up here. Advance: cursor→`now`, ID
  consumed first; sole effect `persistScheduler`, occurrence returned
  separately — never `spawn`. Suppressed (`active`/`recovering∧skipMisfire`)
  still consumes (Go engine); disabled/expired/backward: nothing changes.
- `localWall`: `localMs=(t+offsetAt tz t·1000).toNat` (negative clamps to
  epoch; total), division, Hinnant `civil_from_days` (pure Nat, era 146097);
  `dowOfWall` via inverse `days_from_civil` over Int (1970-01-01 Thu = 4).
Theorems: `next_strict`/`nextOccurrence_strict`, `nextOccurrence_id_ne_last`,
`tick_backward_no_change`, `cursor_monotone`, `tick_twice_at_most_once`/
`tick_at_most_once`, `occ_id_deterministic`, `occID_same_wall`,
`nextCursor_checked`, `nextOccurrence_spec`, tick-path characterisations.
Axioms: every theorem depends only on a subset of {`propext`, `Quot.sound`}
(`#print axioms`); no `Classical.choice`, no `Rc.FFI` axiom, none added.
TODO proofs: `daysFromCivilInt (civilFromDays d)=d` generally (samples are
examples); least/no-gap of `nextOccurrence` beyond `FUEL_MINUTES`.
TODO: misfire catch-up, `encodeCursor` decoder, cron-string→mask parsing,
fuel >1yr for sparser schedules (Feb 29). `Tz.transitions` sorted: caller
invariant; `offsetAt` is a total fold regardless.
-/
namespace Rc.Scheduler
structure Wall where
  year : Nat
  month : Nat
  day : Nat
  hour : Nat
  minute : Nat
deriving DecidableEq, Repr
/-- Sorted `(instantMs, offsetSec)` transitions. -/
structure Tz where
  transitions : List (Nat × Int)
deriving DecidableEq, Repr
structure CronExpr where
  minute : Nat
  hour : Nat
  dom : Nat
  month : Nat
  dow : Nat
deriving DecidableEq, Repr
structure Occurrence where
  atMs : Time
  id : String
deriving DecidableEq, Repr
structure Cursor where
  checked : Time
  last : Option String
deriving DecidableEq, Repr
structure ScheduleDef where
  id : String
  expr : CronExpr
  tz : Tz
  enabled : Bool
  skipMisfire : Bool
  expiresAt : Option Time
deriving DecidableEq, Repr
/-- Last transition `≤ t`, default `0`. -/
def offsetAt (tz : Tz) (t : Time) : Int :=
  tz.transitions.foldl (fun acc p => if p.1 ≤ t then p.2 else acc) 0
/-- Hinnant `civil_from_days`, days since 1970-01-01 (pure `Nat`). -/
def civilFromDays (days : Nat) : Nat × Nat × Nat :=
  let z := days + 719468
  let era := z / 146097
  let doe := z % 146097
  let yoe := (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
  let y := yoe + era * 400
  let doy := doe - (365 * yoe + yoe / 4 - yoe / 100)
  let mp := (5 * doy + 2) / 153
  let d := doy - (153 * mp + 2) / 5 + 1
  let m := if mp < 10 then mp + 3 else mp - 9
  let y := if m ≤ 2 then y + 1 else y
  (y, m, d)
/-- Hinnant `days_from_civil` over `Int`. -/
def daysFromCivilInt (y m d : Nat) : Int :=
  let yAdj : Int := if m ≤ 2 then (y : Int) - 1 else (y : Int)
  let era := yAdj / 400
  let yoe := yAdj - era * 400
  let mp : Int := if m > 2 then (m : Int) - 3 else (m : Int) + 9
  let doy := (153 * mp + 2) / 5 + (d : Int) - 1
  let doe := yoe * 365 + yoe / 4 - yoe / 100 + doy
  era * 146097 + doe - 719468
def dowOfWall (w : Wall) : Nat :=
  ((daysFromCivilInt w.year w.month w.day + 4) % 7).toNat
def localWall (tz : Tz) (t : Time) : Wall :=
  let localMs : Nat := ((t : Int) + offsetAt tz t * 1000).toNat
  let days := localMs / 86400000
  let secs := (localMs % 86400000) / 1000
  let (y, m, d) := civilFromDays days
  { year := y, month := m, day := d, hour := secs / 3600, minute := (secs % 3600) / 60 }
def matchesWall (e : CronExpr) (w : Wall) : Bool :=
  Nat.testBit e.minute w.minute && Nat.testBit e.hour w.hour &&
  Nat.testBit e.dom w.day && Nat.testBit e.month w.month &&
  Nat.testBit e.dow (dowOfWall w)
def occurs (e : CronExpr) (tz : Tz) (t : Time) : Bool :=
  (t % 60000 == 0) && matchesWall e (localWall tz t)
def pad2 (n : Nat) : String := if n < 10 then "0" ++ toString n else toString n
/-- Go layout `2006-01-02T15:04` (year unpadded; operative years ≥ 1000). -/
def fmtWall (w : Wall) : String :=
  s!"{w.year}-{pad2 w.month}-{pad2 w.day}T{pad2 w.hour}:{pad2 w.minute}"
def occID (sid : String) (w : Wall) : String := sid ++ ":" ++ fmtWall w
def idNeLast (last : Option String) (id : String) : Bool :=
  match last with
  | none => true
  | some l => decide (id ≠ l)
/-- One leap year's worth of minutes. -/
def FUEL_MINUTES : Nat := 527040
def minuteCandidates (after : Time) : List Time :=
  (List.range FUEL_MINUTES).map fun i => ((after / 60000) + 1) * 60000 + i * 60000
def nextOccurrence (sid : String) (e : CronExpr) (tz : Tz) (after : Time)
    (last : Option String) : Option Occurrence :=
  ((minuteCandidates after).filter fun t =>
    occurs e tz t && idNeLast last (occID sid (localWall tz t))).head?.map
    fun t => { atMs := t, id := occID sid (localWall tz t) }
/-- `"<checked>N"`, or `"<checked>S<last>"` if consumed. -/
def encodeCursorString (c : Cursor) : String :=
  match c.last with
  | none => s!"{c.checked}N"
  | some l => s!"{c.checked}S{l}"
def encodeCursor (c : Cursor) : ByteArray := (encodeCursorString c).toUTF8
def isExpired (d : ScheduleDef) (now : Time) : Bool :=
  match d.expiresAt with
  | none => false
  | some e => decide (e ≤ now)
/-- Advance to `now`; consume `now`'s ID iff it occurs (even if suppressed). -/
def nextCursor (d : ScheduleDef) (c : Cursor) (now : Time) : Cursor :=
  if occurs d.expr d.tz now then
    { checked := now, last := some (occID d.id (localWall d.tz now)) }
  else { checked := now, last := c.last }
def shouldFire (d : ScheduleDef) (c : Cursor) (now : Time) (recovering active : Bool) : Bool :=
  occurs d.expr d.tz now && idNeLast c.last (occID d.id (localWall d.tz now)) &&
  !active && !(recovering && d.skipMisfire)
/-- Sole advance effect is `persistScheduler`; occurrence returned separately. -/
def tickOne (d : ScheduleDef) (c : Cursor) (now : Time) (recovering active : Bool) :
    Cursor × Option Occurrence × List Effect :=
  if now < c.checked then (c, none, [])
  else if d.enabled = false then (c, none, [])
  else if isExpired d now = true then (c, none, [])
  else
    let c' := nextCursor d c now
    let occ : Option Occurrence :=
      if shouldFire d c now recovering active then
        some { atMs := now, id := occID d.id (localWall d.tz now) }
      else none
    (c', occ, [Effect.persistScheduler d.id (encodeCursor c')])
theorem nextCursor_checked (d : ScheduleDef) (c : Cursor) (now : Time) :
    (nextCursor d c now).checked = now := by
  cases h : occurs d.expr d.tz now <;> simp [nextCursor, h]
theorem nextOccurrence_spec {sid : String} {e : CronExpr} {tz : Tz} {after : Time}
    {last : Option String} {occ : Occurrence}
    (h : nextOccurrence sid e tz after last = some occ) :
    occ.atMs ∈ minuteCandidates after ∧ occurs e tz occ.atMs = true ∧
    idNeLast last occ.id = true ∧ occ.id = occID sid (localWall tz occ.atMs) := by
  unfold nextOccurrence at h
  rw [Option.map_eq_some_iff] at h
  obtain ⟨t, ht, rfl⟩ := h
  rw [List.head?_eq_some_iff] at ht
  obtain ⟨ys, hys⟩ := ht
  have hmem : t ∈ (minuteCandidates after).filter
      (fun t => occurs e tz t && idNeLast last (occID sid (localWall tz t))) := by
    rw [hys]; simp
  rw [List.mem_filter] at hmem
  refine ⟨hmem.1, ?_, ?_, rfl⟩ <;> simp_all [Bool.and_eq_true]
theorem next_strict {sid : String} {e : CronExpr} {tz : Tz} {after : Time}
    {last : Option String} {occ : Occurrence}
    (h : nextOccurrence sid e tz after last = some occ) : after < occ.atMs := by
  have hs := (nextOccurrence_spec h).1
  unfold minuteCandidates at hs
  rw [List.mem_map] at hs
  obtain ⟨i, _, heq⟩ := hs
  have hm : after % 60000 < 60000 := Nat.mod_lt after (by decide)
  have hstart : after < (after / 60000 + 1) * 60000 := by
    calc after = 60000 * (after / 60000) + after % 60000 :=
          (Nat.div_add_mod after 60000).symm
      _ < 60000 * (after / 60000) + 60000 := Nat.add_lt_add_left hm _
      _ = (after / 60000) * 60000 + 60000 := by rw [Nat.mul_comm 60000 (after / 60000)]
      _ = (after / 60000 + 1) * 60000 := by rw [Nat.add_mul, Nat.one_mul]
  rw [← heq]
  exact Nat.lt_of_lt_of_le hstart (Nat.le_add_right _ _)
theorem nextOccurrence_strict {sid : String} {e : CronExpr} {tz : Tz} {after : Time}
    {last : Option String} {occ : Occurrence}
    (h : nextOccurrence sid e tz after last = some occ) : after < occ.atMs :=
  next_strict h
/-- Returned ID ≠ consumed `last`: excludes the fall-back replay instant. -/
theorem nextOccurrence_id_ne_last {sid : String} {e : CronExpr} {tz : Tz}
    {after : Time} {l : String} {occ : Occurrence}
    (h : nextOccurrence sid e tz after (some l) = some occ) : occ.id ≠ l := by
  have hs := (nextOccurrence_spec h).2.2.1
  simpa [idNeLast] using hs
theorem tick_backward_no_change (d : ScheduleDef) (c : Cursor) (now : Time)
    (recovering active : Bool) (h : now < c.checked) :
    tickOne d c now recovering active = (c, none, []) := by
  simp [tickOne, h]
theorem tickOne_disabled (d : ScheduleDef) (c : Cursor) (now : Time)
    (recovering active : Bool) (hb : ¬now < c.checked) (hd : d.enabled = false) :
    tickOne d c now recovering active = (c, none, []) := by
  simp [tickOne, hb, hd]
theorem tickOne_expired (d : ScheduleDef) (c : Cursor) (now : Time)
    (recovering active : Bool) (hb : ¬now < c.checked) (he : d.enabled = true)
    (hx : isExpired d now = true) :
    tickOne d c now recovering active = (c, none, []) := by
  simp [tickOne, hb, he, hx]
theorem tickOne_advance (d : ScheduleDef) (c : Cursor) (now : Time)
    (recovering active : Bool) (hb : ¬now < c.checked) (he : d.enabled = true)
    (hx : ¬isExpired d now = true) :
    tickOne d c now recovering active =
      (nextCursor d c now,
       if shouldFire d c now recovering active then
         some { atMs := now, id := occID d.id (localWall d.tz now) } else none,
       [Effect.persistScheduler d.id (encodeCursor (nextCursor d c now))]) := by
  simp [tickOne, hb, he, hx]
theorem cursor_monotone (d : ScheduleDef) (c : Cursor) (now : Time)
    (recovering active : Bool) :
    c.checked ≤ (tickOne d c now recovering active).1.checked := by
  by_cases hb : now < c.checked
  · simp [tick_backward_no_change d c now recovering active hb]
  by_cases hd : d.enabled = false
  · simp [tickOne_disabled d c now recovering active hb hd]
  · have he : d.enabled = true := by cases h : d.enabled <;> simp_all
    by_cases hx : isExpired d now = true
    · simp [tickOne_expired d c now recovering active hb he hx]
    · have hc : (tickOne d c now recovering active).1 = nextCursor d c now := by
        rw [tickOne_advance d c now recovering active hb he hx]
      rw [hc, nextCursor_checked]; exact Nat.le_of_not_lt hb
theorem shouldFire_nextCursor (d : ScheduleDef) (c : Cursor) (now : Time)
    (recovering active : Bool) :
    shouldFire d (nextCursor d c now) now recovering active = false := by
  by_cases hocc : occurs d.expr d.tz now = true
  · have hl : (nextCursor d c now).last = some (occID d.id (localWall d.tz now)) := by
      simp [nextCursor, hocc]
    simp [shouldFire, hl, hocc, idNeLast]
  · have hf : occurs d.expr d.tz now = false := by
      cases h : occurs d.expr d.tz now <;> simp_all
    simp [shouldFire, hf]
theorem tickOne_nextCursor_snd_none (d : ScheduleDef) (c : Cursor) (now : Time)
    (recovering active : Bool) (he : d.enabled = true) (hx : ¬isExpired d now = true) :
    (tickOne d (nextCursor d c now) now recovering active).2.1 = none := by
  have hb : ¬now < (nextCursor d c now).checked := by
    rw [nextCursor_checked]; exact Nat.lt_irrefl _
  rw [tickOne_advance d (nextCursor d c now) now recovering active hb he hx]
  simp [shouldFire_nextCursor]
theorem tick_twice_at_most_once (d : ScheduleDef) (c : Cursor) (now : Time)
    (recovering active : Bool) :
    (tickOne d (tickOne d c now recovering active).1 now recovering active).2.1 = none := by
  by_cases hb : now < c.checked
  · simp [tick_backward_no_change d c now recovering active hb]
  by_cases hd : d.enabled = false
  · simp [tickOne_disabled d c now recovering active hb hd]
  · have he : d.enabled = true := by cases h : d.enabled <;> simp_all
    by_cases hx : isExpired d now = true
    · simp [tickOne_expired d c now recovering active hb he hx]
    · have hc : (tickOne d c now recovering active).1 = nextCursor d c now := by
        rw [tickOne_advance d c now recovering active hb he hx]
      rw [hc]; exact tickOne_nextCursor_snd_none d c now recovering active he hx
theorem tick_at_most_once (d : ScheduleDef) (c : Cursor) (now : Time)
    (recovering active : Bool) :
    (tickOne d (tickOne d c now recovering active).1 now recovering active).2.1 = none :=
  tick_twice_at_most_once d c now recovering active
theorem occ_id_deterministic (sid : String) (w : Wall) :
    occID sid w = sid ++ ":" ++ fmtWall w := rfl
/-- Equal wall minutes (fall-back instants) get equal IDs; `last` prevents refire. -/
theorem occID_same_wall {sid : String} {w₁ w₂ : Wall} (h : w₁ = w₂) :
    occID sid w₁ = occID sid w₂ := by rw [h]
example : localWall ⟨[]⟩ 0 = ⟨1970, 1, 1, 0, 0⟩ := rfl
example : localWall ⟨[]⟩ 1767225600000 = ⟨2026, 1, 1, 0, 0⟩ := rfl
/-- 2026-11-01 01:30 at 05:30Z (−4h) and 06:30Z (−5h): same wall, same ID. -/
example :
    localWall ⟨[(0, -14400), (1793512800000, -18000)]⟩ 1793511000000 = ⟨2026, 11, 1, 1, 30⟩ ∧
    localWall ⟨[(0, -14400), (1793512800000, -18000)]⟩ 1793514600000 = ⟨2026, 11, 1, 1, 30⟩ := by
  decide
end Rc.Scheduler
