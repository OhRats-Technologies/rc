/-!
# Rc.Core: Clock domains, capability semilattice, hex, injective canonical codec

Zero heuristic constants: only architectural/protocol facts (8-byte BE length
prefix, POSIX signal numbers INT=2/TERM=15/KILL=9, base-16 hex alphabet).
All pure arithmetic is over unbounded `Nat`; wire-width bounds enter only at
explicit encoding/FFI boundaries.
-/
namespace Rc

/-! ### Separate clock domains -/

/-- Monotonic milliseconds (deadlines, leases, timeouts; never jumps backward). -/
structure MonoMs where
  ms : Nat
deriving DecidableEq, Repr

/-- Wall-clock milliseconds since Unix epoch (grant windows, calendars). -/
structure WallMs where
  ms : Nat
deriving DecidableEq, Repr

instance : LE MonoMs := ⟨fun a b => a.ms ≤ b.ms⟩
instance : LT MonoMs := ⟨fun a b => a.ms < b.ms⟩
instance : DecidableRel (· ≤ · : MonoMs → MonoMs → Prop) :=
  fun a b => inferInstanceAs (Decidable (a.ms ≤ b.ms))
instance : DecidableRel (· < · : MonoMs → MonoMs → Prop) :=
  fun a b => inferInstanceAs (Decidable (a.ms < b.ms))
instance : HAdd MonoMs MonoMs MonoMs := ⟨fun a b => ⟨a.ms + b.ms⟩⟩
instance : HSub MonoMs MonoMs MonoMs := ⟨fun a b => ⟨a.ms - b.ms⟩⟩
instance : Min MonoMs := ⟨fun a b => ⟨min a.ms b.ms⟩⟩

instance : LE WallMs := ⟨fun a b => a.ms ≤ b.ms⟩
instance : LT WallMs := ⟨fun a b => a.ms < b.ms⟩
instance : DecidableRel (· ≤ · : WallMs → WallMs → Prop) :=
  fun a b => inferInstanceAs (Decidable (a.ms ≤ b.ms))
instance : DecidableRel (· < · : WallMs → WallMs → Prop) :=
  fun a b => inferInstanceAs (Decidable (a.ms < b.ms))
instance : HAdd WallMs WallMs WallMs := ⟨fun a b => ⟨a.ms + b.ms⟩⟩

/-! ### Process streams and POSIX signals -/

/-- Non-PTY output streams (stdout/stderr never coalesce across streams). -/
inductive Stream2 where
  | stdout
  | stderr
deriving DecidableEq, Repr

/-- All stream kinds (`merged` is PTY-only). -/
inductive StreamKind where
  | stdout
  | stderr
  | merged
deriving DecidableEq, Repr

def Stream2.ofKind : StreamKind → Option Stream2
  | .stdout => some .stdout
  | .stderr => some .stderr
  | .merged => none

def Stream2.toKind : Stream2 → StreamKind
  | .stdout => .stdout
  | .stderr => .stderr

theorem Stream2.ofKind_toKind (s : Stream2) : Stream2.ofKind s.toKind = some s := by
  cases s <;> rfl

/-- Termination signals a controller may request (INT/TERM/KILL only). -/
inductive Signal where
  | int
  | term
  | kill
deriving DecidableEq, Repr

/-- POSIX signal numbers (architectural fact). -/
def Signal.posixCode : Signal → Int32
  | .int => 2
  | .term => 15
  | .kill => 9

def Signal.parse? : String → Option Signal
  | "INT" => some .int
  | "TERM" => some .term
  | "KILL" => some .kill
  | _ => none

/-! ### Capability bounded meet-semilattice (replaces 5 duplicate Role enums) -/

/-- Monotone capability set. Narrowing is `meet`; authorization is `req ≤ held`. -/
structure Cap where
  observe : Bool := false
  terminal : Bool := false
  manageDevices : Bool := false
  manageWorkspaces : Bool := false
  adminKeys : Bool := false
  deleteAccount : Bool := false
  lockSync : Bool := false
deriving DecidableEq, Repr

namespace Cap

def bot : Cap := {}

def viewer : Cap := { observe := true }

def operator : Cap := { observe := true, terminal := true, manageDevices := true }

def owner : Cap :=
  { observe := true, terminal := true, manageDevices := true,
    manageWorkspaces := true, adminKeys := true, deleteAccount := true,
    lockSync := true }

def mcpObserve : Cap := { observe := true }
def mcpTerminal : Cap := { observe := true, terminal := true }

def meet (a b : Cap) : Cap where
  observe := a.observe && b.observe
  terminal := a.terminal && b.terminal
  manageDevices := a.manageDevices && b.manageDevices
  manageWorkspaces := a.manageWorkspaces && b.manageWorkspaces
  adminKeys := a.adminKeys && b.adminKeys
  deleteAccount := a.deleteAccount && b.deleteAccount
  lockSync := a.lockSync && b.lockSync

def join (a b : Cap) : Cap where
  observe := a.observe || b.observe
  terminal := a.terminal || b.terminal
  manageDevices := a.manageDevices || b.manageDevices
  manageWorkspaces := a.manageWorkspaces || b.manageWorkspaces
  adminKeys := a.adminKeys || b.adminKeys
  deleteAccount := a.deleteAccount || b.deleteAccount
  lockSync := a.lockSync || b.lockSync

/-- `a ≤ b` iff every bit set in `a` is set in `b`. -/
def leB (a b : Cap) : Bool :=
  (!a.observe || b.observe) &&
  (!a.terminal || b.terminal) &&
  (!a.manageDevices || b.manageDevices) &&
  (!a.manageWorkspaces || b.manageWorkspaces) &&
  (!a.adminKeys || b.adminKeys) &&
  (!a.deleteAccount || b.deleteAccount) &&
  (!a.lockSync || b.lockSync)

def Le (a b : Cap) : Prop := leB a b = true

theorem le_refl (a : Cap) : Le a a := by
  cases a; simp [Le, leB]

theorem le_trans {a b c : Cap} (h1 : Le a b) (h2 : Le b c) : Le a c := by
  cases a; cases b; cases c
  simp only [Le, leB, Bool.and_eq_true, Bool.or_eq_true, Bool.not_eq_true'] at h1 h2 ⊢
  grind

/-- Grant narrowing law: intersecting with any grant never widens authority. -/
theorem meet_le_left (a b : Cap) : Le (meet a b) a := by
  cases a; cases b
  simp only [Le, leB, meet, Bool.and_eq_true, Bool.or_eq_true, Bool.not_eq_true']
  grind

theorem meet_le_right (a b : Cap) : Le (meet a b) b := by
  cases a; cases b
  simp only [Le, leB, meet, Bool.and_eq_true, Bool.or_eq_true, Bool.not_eq_true']
  grind

theorem viewer_le_operator : Le viewer operator := rfl
theorem operator_le_owner : Le operator owner := rfl
theorem mcpObserve_le_mcpTerminal : Le mcpObserve mcpTerminal := rfl

end Cap

/-! ### Canonical lowercase hex (single implementation) -/

def hexDigit (n : Nat) : Char :=
  match n % 16 with
  | 0 => '0' | 1 => '1' | 2 => '2' | 3 => '3' | 4 => '4' | 5 => '5'
  | 6 => '6' | 7 => '7' | 8 => '8' | 9 => '9' | 10 => 'a' | 11 => 'b'
  | 12 => 'c' | 13 => 'd' | 14 => 'e' | _ => 'f'

def hexEncodeChars : List UInt8 → List Char
  | [] => []
  | b :: rest => hexDigit (b.toNat / 16) :: hexDigit (b.toNat % 16) :: hexEncodeChars rest

def hexEncode (bs : ByteArray) : String :=
  String.ofList (hexEncodeChars bs.data.toList)

theorem hexEncodeChars_length (l : List UInt8) :
    (hexEncodeChars l).length = 2 * l.length := by
  induction l with
  | nil => rfl
  | cons _ _ ih => simp [hexEncodeChars, ih]; omega

/-! ### Single provably injective canonical codec (8-byte BE length-prefixed) -/

def be64Byte (n i : Nat) : UInt8 := ((n / 256 ^ (7 - i)) % 256).toUInt8

def be64List (n : Nat) : List UInt8 := (List.range 8).map (be64Byte n)

def be64 (n : Nat) : ByteArray := (be64List n).toByteArray

theorem be64List_length (n : Nat) : (be64List n).length = 8 := by
  simp [be64List]

theorem be64_size (n : Nat) : (be64 n).size = 8 := by
  simp [be64, List.size_toByteArray, be64List]

private theorem eq_of_digits_eq (m : Nat) : ∀ a b : Nat,
    a < 256 ^ m → b < 256 ^ m →
    (∀ k, k < m → (a / 256 ^ k) % 256 = (b / 256 ^ k) % 256) → a = b := by
  induction m with
  | zero => intro a b ha hb _; omega
  | succ m ih =>
    intro a b ha hb hdig
    have h0 := hdig 0 (Nat.zero_lt_succ m); simp at h0
    have hpow : (256 : Nat) ^ (m + 1) = 256 ^ m * 256 := Nat.pow_succ _ _
    rw [hpow] at ha hb
    have hdiv : a / 256 = b / 256 := by
      apply ih <;> try omega
      intro k hk
      rw [Nat.div_div_eq_div_mul, Nat.div_div_eq_div_mul, ← Nat.pow_succ']
      exact hdig (k + 1) (by omega)
    have ha' := (Nat.div_add_mod a 256).symm
    have hb' := (Nat.div_add_mod b 256).symm
    omega

theorem be64List_inj {a b : Nat} (ha : a < 2 ^ 64) (hb : b < 2 ^ 64)
    (h : be64List a = be64List b) : a = b := by
  have hbound : (256 : Nat) ^ 8 = 2 ^ 64 := by decide
  apply eq_of_digits_eq 8 a b (by omega) (by omega)
  intro k hk
  have hmem : 7 - k ∈ List.range 8 := List.mem_range.mpr (by omega)
  have hidx := congrArg (fun l => l.getD (7 - k) 0) h
  have hget : ∀ n, (be64List n).getD (7 - k) 0 = be64Byte n (7 - k) := by
    intro n
    simp only [be64List, List.getD_eq_getElem?_getD, List.getElem?_map,
      List.getElem?_range (by omega : 7 - k < 8), Option.map_some, Option.getD_some]
  rw [hget a, hget b] at hidx
  have hnat := congrArg UInt8.toNat hidx
  simp only [be64Byte] at hnat
  rw [show 7 - (7 - k) = k by omega] at hnat
  simpa [Nat.mod_mod] using hnat

/-- Encode one byte atom as `be64 len ++ bytes`. -/
def encodeAtom (b : List UInt8) : List UInt8 := be64List b.length ++ b

/-- Prefix-free injectivity of `encodeAtom`: unambiguous concatenation. -/
theorem encodeAtom_prefix_inj {a b r1 r2 : List UInt8}
    (ha : a.length < 2 ^ 64) (hb : b.length < 2 ^ 64)
    (h : encodeAtom a ++ r1 = encodeAtom b ++ r2) : a = b ∧ r1 = r2 := by
  unfold encodeAtom at h
  rw [List.append_assoc, List.append_assoc] at h
  have hlen := List.append_inj_left h (by rw [be64List_length, be64List_length])
  have hrest := List.append_inj_right h (by rw [be64List_length, be64List_length])
  have hleq : a.length = b.length := be64List_inj ha hb hlen
  exact ⟨List.append_inj_left hrest hleq, List.append_inj_right hrest hleq⟩

/-- Encode a list of atoms with a leading count prefix. -/
def encodeAtoms : List (List UInt8) → List UInt8
  | [] => []
  | x :: xs => encodeAtom x ++ encodeAtoms xs

def encodeTagged (tag : String) (fields : List ByteArray) : ByteArray :=
  let atoms := tag.toUTF8.data.toList :: fields.map (fun b => b.data.toList)
  (be64List atoms.length ++ encodeAtoms atoms).toByteArray

/-- Encoding a `Nat` canonically as 8-byte big-endian. -/
def encodeNat (n : Nat) : ByteArray := be64 n

/-- Domain-separated tagged encodings with distinct tags never collide. -/
theorem encodeTagged_tag_inj {t1 t2 : String} {f1 f2 : List ByteArray}
    (ht1 : t1.toUTF8.size < 2 ^ 64) (ht2 : t2.toUTF8.size < 2 ^ 64)
    (h : encodeTagged t1 f1 = encodeTagged t2 f2) : t1.toUTF8 = t2.toUTF8 := by
  have hl : (be64List (f1.length + 1) ++
      encodeAtoms (t1.toUTF8.data.toList :: f1.map (fun b => b.data.toList))) =
    (be64List (f2.length + 1) ++
      encodeAtoms (t2.toUTF8.data.toList :: f2.map (fun b => b.data.toList))) := by
    have h' := congrArg (fun x : ByteArray => x.data.toList) h
    simpa [encodeTagged] using h'
  have hrest := List.append_inj_right hl (by rw [be64List_length, be64List_length])
  simp only [encodeAtoms] at hrest
  have ⟨hteq, _⟩ := encodeAtom_prefix_inj ht1 ht2 hrest
  exact ByteArray.ext (Array.ext' hteq)

/-- O(1) bounds-checked byte read with default.
`ByteArray.data` converts the whole packed buffer to a boxed `Array UInt8`
(linear copy) on EVERY access, so a per-byte `data` projection read inside an N-iteration
loop is O(N²) — the 2027-01-01 fermac outage (2h47m 100% CPU wedge in
`WsRelay.encodeClientFrame`). Hot loops must use this (extern
`lean_byte_array_fget`) or `ByteArray.get!`/`uget` instead. -/
def byteAt (bs : ByteArray) (i : Nat) (d : UInt8 := 0) : UInt8 :=
  if h : i < bs.size then bs.get i h else d

end Rc
