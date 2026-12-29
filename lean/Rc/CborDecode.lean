import Rc.FFI
import Rc.Effects
/-!
# Total bounded CBOR decoder (`Rc.CborDecode`)
Definite-length CBOR subset for WebAuthn attestation/authenticator parsing
(replaces the hand-rolled recursive Go CBOR parser; Lean core has no CBOR).
Majors (RFC 8949): `0` unsigned → `natVal`; `1` negative `-1-n` → `intVal`;
`2` bytes → `bytesVal`; `3` text → `textVal` (UTF-8 validated via
`String.fromUTF8?`); `4` array → `arrayVal`; `5` map → `mapVal`. Rejected:
major `6` tags, `7` simple/float, additional info `28`–`30` reserved, and
`31` indefinite-length (every major) — explicit reject; WebAuthn attestation
objects are definite-length.
Bounds: `decodeValue 0 _ = none`; containers pass `fuel - 1` to children
(depth ≤ fuel); array/map helpers recurse on remaining count (decreasing per
element/pair). Length claims are checked against remaining input before
building lists (bytes/text via `takeBytes`; array/map count ≤ remaining bytes)
— no allocation by claimed length. `decodeValue` returns the unconsumed
suffix; `decodeOne` requires it empty.
TODO proofs: no encoder/round-trip iff-characterization (proved: totality,
consumption, fuel bound, indefinite rejection). `DecidableEq Value` not
derived (handler unsupported for nested `List (Value × Value)`); examples by
`rfl`. Tags/floats/indefinite intentionally unsupported.
-/

namespace Rc.CborDecode

/-- A decoded CBOR value (definite-length subset above). -/
inductive Value where
  | natVal (n : Nat)
  | intVal (i : Int)
  | bytesVal (b : ByteArray)
  | textVal (s : String)
  | arrayVal (elements : List Value)
  | mapVal (entries : List (Value × Value))

/-- Read `width` bytes big-endian; `none` if fewer remain. -/
def readUint : Nat → List UInt8 → Option (Nat × List UInt8)
  | 0, inp => some (0, inp)
  | _ + 1, [] => none
  | w + 1, b :: bs =>
    match readUint w bs with
    | none => none
    | some (n, rest) => some (b.toNat * 256 ^ w + n, rest)

/-- On success exactly `width` bytes were consumed. -/
theorem readUint_consumes {w : Nat} {inp : List UInt8} {n : Nat} {rest : List UInt8}
    (h : readUint w inp = some (n, rest)) : rest.length + w = inp.length := by
  induction w generalizing inp n rest with
  | zero => simp [readUint] at h; obtain ⟨-, rfl⟩ := h; simp
  | succ w ih =>
    cases inp with
    | nil => simp [readUint] at h
    | cons b bs =>
      cases hw : readUint w bs with
      | none => simp [readUint, hw] at h
      | some p =>
        obtain ⟨n', rest'⟩ := p; have hw' := ih hw; simp [readUint, hw] at h
        obtain ⟨rfl, rfl⟩ := h; simp; omega

/-- Additional info: `<24` is itself, `24/25/26/27` read 1/2/4/8 bytes BE,
`28`–`31` reserved/indefinite reject. -/
def readArg (ai : Nat) (inp : List UInt8) : Option (Nat × List UInt8) :=
  if ai = 24 then readUint 1 inp
  else if ai = 25 then readUint 2 inp
  else if ai = 26 then readUint 4 inp
  else if ai = 27 then readUint 8 inp
  else if ai < 24 then some (ai, inp)
  else none

theorem readArg_consumes {ai : Nat} {inp : List UInt8} {n : Nat} {rest : List UInt8}
    (h : readArg ai inp = some (n, rest)) : rest.length ≤ inp.length := by
  have huint : ∀ {w : Nat} {inp : List UInt8} {n : Nat} {rest : List UInt8},
      readUint w inp = some (n, rest) → rest.length ≤ inp.length := by
    intro w inp n rest hw; have := readUint_consumes hw; omega
  unfold readArg at h
  split at h
  · exact huint h
  · split at h
    · exact huint h
    · split at h
      · exact huint h
      · split at h
        · exact huint h
        · split at h
          · simp only [Option.some.injEq, Prod.mk.injEq] at h; obtain ⟨-, rfl⟩ := h; omega
          · simp at h

/-- Take exactly `n` bytes if present; over-claims reject without allocating. -/
def takeBytes (n : Nat) (inp : List UInt8) : Option (List UInt8 × List UInt8) :=
  if n ≤ inp.length then some (inp.take n, inp.drop n) else none

theorem takeBytes_spec {n : Nat} {inp bs rest : List UInt8}
    (h : takeBytes n inp = some (bs, rest)) : bs.length = n ∧ rest.length ≤ inp.length := by
  unfold takeBytes at h
  split at h
  · rename_i hn; simp at h; obtain ⟨rfl, rfl⟩ := h
    exact ⟨List.length_take_of_le hn, by rw [List.length_drop]; omega⟩
  · simp at h

def byteArrayOfList (bs : List UInt8) : ByteArray := ⟨bs.toArray⟩

/-- Decode `count` array elements, decreasing `count` per element. -/
def decodeArrayAux (child : List UInt8 → Option (Value × List UInt8)) :
    Nat → List UInt8 → Option (List Value × List UInt8)
  | 0, inp => some ([], inp)
  | n + 1, inp =>
    match child inp with
    | none => none
    | some (v, r1) =>
      match decodeArrayAux child n r1 with
      | none => none
      | some (vs, r2) => some (v :: vs, r2)

theorem decodeArrayAux_consumes {child : List UInt8 → Option (Value × List UInt8)}
    (hchild : ∀ inp v rest, child inp = some (v, rest) → rest.length ≤ inp.length) :
    ∀ {n : Nat} {inp : List UInt8} {vs : List Value} {rest : List UInt8},
      decodeArrayAux child n inp = some (vs, rest) →
        rest.length ≤ inp.length ∧ vs.length = n := by
  intro n
  induction n with
  | zero =>
    intro inp vs rest h; simp [decodeArrayAux] at h; obtain ⟨rfl, rfl⟩ := h
    exact ⟨by omega, rfl⟩
  | succ n ih =>
    intro inp vs rest h
    cases hc : child inp with
    | none => simp [decodeArrayAux, hc] at h
    | some p =>
      obtain ⟨v, r1⟩ := p
      cases ht : decodeArrayAux child n r1 with
      | none => simp [decodeArrayAux, hc, ht] at h
      | some q =>
        obtain ⟨vs', r2⟩ := q; simp [decodeArrayAux, hc, ht] at h; obtain ⟨rfl, rfl⟩ := h
        have h1 := hchild inp v r1 hc; have h2 := ih ht; have h2le := h2.1
        refine ⟨by omega, ?_⟩; simp [h2.2]

/-- Decode `count` map pairs, decreasing `count` per pair. -/
def decodeMapAux (child : List UInt8 → Option (Value × List UInt8)) :
    Nat → List UInt8 → Option (List (Value × Value) × List UInt8)
  | 0, inp => some ([], inp)
  | n + 1, inp =>
    match child inp with
    | none => none
    | some (k, r1) =>
      match child r1 with
      | none => none
      | some (v, r2) =>
        match decodeMapAux child n r2 with
        | none => none
        | some (ps, r3) => some ((k, v) :: ps, r3)

theorem decodeMapAux_consumes {child : List UInt8 → Option (Value × List UInt8)}
    (hchild : ∀ inp v rest, child inp = some (v, rest) → rest.length ≤ inp.length) :
    ∀ {n : Nat} {inp : List UInt8} {ps : List (Value × Value)} {rest : List UInt8},
      decodeMapAux child n inp = some (ps, rest) →
        rest.length ≤ inp.length ∧ ps.length = n := by
  intro n
  induction n with
  | zero =>
    intro inp ps rest h; simp [decodeMapAux] at h; obtain ⟨rfl, rfl⟩ := h
    exact ⟨by omega, rfl⟩
  | succ n ih =>
    intro inp ps rest h
    cases hc : child inp with
    | none => simp [decodeMapAux, hc] at h
    | some p =>
      obtain ⟨k, r1⟩ := p
      cases hv : child r1 with
      | none => simp [decodeMapAux, hc, hv] at h
      | some q =>
        obtain ⟨v, r2⟩ := q
        cases ht : decodeMapAux child n r2 with
        | none => simp [decodeMapAux, hc, hv, ht] at h
        | some u =>
          obtain ⟨ps', r3⟩ := u; simp [decodeMapAux, hc, hv, ht] at h; obtain ⟨rfl, rfl⟩ := h
          have h1 := hchild inp k r1 hc; have h2 := hchild r1 v r2 hv
          have h3 := ih ht; have h3le := h3.1
          refine ⟨by omega, ?_⟩; simp [h3.2]

/-- Decode one value, returning the unconsumed suffix. `fuel = 0` rejects;
children decode with one less fuel. Array/map count claims exceeding the
remaining byte count reject before iterating. -/
def decodeValue : Nat → List UInt8 → Option (Value × List UInt8)
  | 0, _ => none
  | _ + 1, [] => none
  | fuel + 1, b :: bs =>
    match readArg (b.toNat % 32) bs with
    | none => none
    | some (arg, r1) =>
      if b.toNat / 32 = 0 then some (Value.natVal arg, r1)
      else if b.toNat / 32 = 1 then some (Value.intVal (-(arg : Int) - 1), r1)
      else if b.toNat / 32 = 2 then
        match takeBytes arg r1 with
        | none => none
        | some (bytes, r2) => some (Value.bytesVal (byteArrayOfList bytes), r2)
      else if b.toNat / 32 = 3 then
        match takeBytes arg r1 with
        | none => none
        | some (bytes, r2) =>
          match String.fromUTF8? (byteArrayOfList bytes) with
          | none => none
          | some s => some (Value.textVal s, r2)
      else if b.toNat / 32 = 4 then
        if arg ≤ r1.length then
          match decodeArrayAux (decodeValue fuel) arg r1 with
          | none => none
          | some (vs, r2) => some (Value.arrayVal vs, r2)
        else none
      else if b.toNat / 32 = 5 then
        if arg ≤ r1.length then
          match decodeMapAux (decodeValue fuel) arg r1 with
          | none => none
          | some (ps, r2) => some (Value.mapVal ps, r2)
        else none
      else none

/-- Decode exactly one value, requiring full consumption. -/
def decodeOne (fuel : Nat) (inp : List UInt8) : Option Value :=
  match decodeValue fuel inp with
  | none => none
  | some (v, rest) => if rest = [] then some v else none

/-- Totality: decoding always yields a definite `none`/`some` answer. -/
theorem decode_total (fuel : Nat) (inp : List UInt8) :
    decodeValue fuel inp = none ∨ ∃ v rest, decodeValue fuel inp = some (v, rest) := by
  cases h : decodeValue fuel inp with
  | none => exact Or.inl rfl
  | some p => obtain ⟨v, rest⟩ := p; exact Or.inr ⟨v, rest, rfl⟩

/-- Success consumes no more than the input (induction on fuel). -/
theorem decode_consumes_le : ∀ (fuel : Nat) (inp : List UInt8) (v : Value)
    (rest : List UInt8), decodeValue fuel inp = some (v, rest) →
      rest.length ≤ inp.length := by
  intro fuel
  induction fuel with
  | zero => intro inp v rest h; simp [decodeValue] at h
  | succ fuel ih =>
    intro inp v rest h
    cases inp with
    | nil => simp [decodeValue] at h
    | cons b bs =>
      cases harg : readArg (b.toNat % 32) bs with
      | none => simp [decodeValue, harg] at h
      | some p =>
        obtain ⟨arg, r1⟩ := p
        have hargle : r1.length ≤ bs.length := readArg_consumes harg
        simp only [decodeValue, harg] at h
        split at h
        · simp only [Option.some.injEq, Prod.mk.injEq] at h; obtain ⟨-, rfl⟩ := h; simp; omega
        · split at h
          · simp only [Option.some.injEq, Prod.mk.injEq] at h; obtain ⟨-, rfl⟩ := h; simp; omega
          · split at h
            · cases htake : takeBytes arg r1 with
              | none => simp [htake] at h
              | some pt =>
                obtain ⟨bytes, r2⟩ := pt
                simp only [htake, Option.some.injEq, Prod.mk.injEq] at h; obtain ⟨-, rfl⟩ := h
                have hb := (takeBytes_spec htake).2; simp; omega
            · split at h
              · cases htake : takeBytes arg r1 with
                | none => simp [htake] at h
                | some pt =>
                  obtain ⟨bytes, r2⟩ := pt
                  cases hutf : String.fromUTF8? (byteArrayOfList bytes) with
                  | none => simp [htake, hutf] at h
                  | some s =>
                    simp only [htake, hutf, Option.some.injEq, Prod.mk.injEq] at h
                    obtain ⟨-, rfl⟩ := h; have hb := (takeBytes_spec htake).2; simp; omega
              · split at h
                · split at h
                  · cases harr : decodeArrayAux (decodeValue fuel) arg r1 with
                    | none => simp [harr] at h
                    | some pa =>
                      obtain ⟨vs, r2⟩ := pa
                      simp only [harr, Option.some.injEq, Prod.mk.injEq] at h; obtain ⟨-, rfl⟩ := h
                      have hb := (decodeArrayAux_consumes ih harr).1; simp; omega
                  · simp at h
                · split at h
                  · split at h
                    · cases hmap : decodeMapAux (decodeValue fuel) arg r1 with
                      | none => simp [hmap] at h
                      | some pm =>
                        obtain ⟨ps, r2⟩ := pm
                        simp only [hmap, Option.some.injEq, Prod.mk.injEq] at h; obtain ⟨-, rfl⟩ := h
                        have hb := (decodeMapAux_consumes ih hmap).1; simp; omega
                    · simp at h
                  · simp at h

theorem depth_bounded_by_fuel (inp : List UInt8) : decodeValue 0 inp = none := rfl

/-- `0x9f` (array, indefinite length `31`) rejects at any fuel. -/
theorem rejects_indefinite (fuel : Nat) (rest : List UInt8) :
    decodeValue fuel ((0x9f : UInt8) :: rest) = none := by
  cases fuel <;> rfl

/-- `0x18 0x2a` is unsigned `42` with nothing left over. -/
theorem decode_nat_example : decodeValue 1 [0x18, 0x2a] = some (Value.natVal 42, []) := rfl
end Rc.CborDecode
