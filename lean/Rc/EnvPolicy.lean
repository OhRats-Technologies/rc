import Rc.FFI
import Rc.Effects

/-!
# Portable environment policy

Pure replacement for the old Go `execution_shell` env handling. Fixes:
(1) *unset was silently dropped* — `value = none` now removes the name;
(2) *name validation was absent* — invalid names fail with `InvalidEntry`
carrying the entry index; (3) *Windows `PATH`/`Path` conflict unchecked* —
distinct names both lowercasing to `"path"` are rejected by `windowsSafe`.

Semantics: left-to-right. Set = remove existing, then append at end.
Unset = remove (no-op if absent). Values unvalidated; only names are.
No length bound here; capacity is the shim's serialized-frame boundary.

TODO proofs: multi-entry `applyEnv_order` (only single-entry/`removeName`
sublist form proved); index correctness beyond first entry; completeness
of `hasPathConflict` (soundness is proved).
-/
namespace Rc.EnvPolicy
open scoped List
/-- One env change: set `name` to `value`, or unset it if `none`. -/
structure EnvEntry where
  name : String
  value : Option String
deriving DecidableEq, Repr

/-- Ordered environment (association list). -/
abbrev Env := List (String × String)

/-- A rejected entry: position in the entry list, and its name. -/
structure InvalidEntry where
  index : Nat
  name : String
deriving DecidableEq, Repr

/-! ## Name validity -/
/-- ASCII `[A-Za-z0-9_]` membership for one character. -/
def isNameChar (c : Char) : Bool :=
  (65 ≤ c.toNat && c.toNat ≤ 90) || (97 ≤ c.toNat && c.toNat ≤ 122) ||
  (48 ≤ c.toNat && c.toNat ≤ 57) || (c.toNat == 95)

/-- Computable name check (over `n.toList`, so it kernel-computes). -/
def validNameB (n : String) : Bool :=
  !(n.toList.isEmpty) && !(n.toList.contains '=') &&
    !(n.toList.contains '\x00') && n.toList.all isNameChar

/-- Valid name: nonempty, no `'='`, no NUL (via `n.toList` membership),
and every character in `[A-Za-z0-9_]`. -/
def validName (n : String) : Prop :=
  n ≠ "" ∧ ¬n.contains '=' ∧ ¬('\x00' ∈ n.toList) ∧
    ∀ c ∈ n.toList, isNameChar c = true

theorem isNameChar_equals : isNameChar '=' = false := rfl

theorem validName_iff {n : String} : validName n ↔ validNameB n = true := by
  simp [validName, validNameB]
  constructor
  · rintro ⟨a, b, c, d⟩
    exact And.intro (And.intro (And.intro a b) c) d
  · rintro ⟨⟨⟨a, b⟩, c⟩, d⟩
    exact And.intro a (And.intro b (And.intro c d))

/-- Any name containing `'='` is not a valid name. -/
theorem not_validName_of_mem_equals {n : String}
    (h : '=' ∈ n.toList) : ¬validName n := by
  intro hv
  have hall := hv.2.2.2 '=' h
  rw [isNameChar_equals] at hall
  exact Bool.false_ne_true hall

/-- Any name containing `'='` fails the computable check. -/
theorem validNameB_eq_false_of_mem_equals {n : String}
    (h : '=' ∈ n.toList) : validNameB n = false := by
  by_cases hb : validNameB n = true
  · exact absurd (validName_iff.mpr hb) (not_validName_of_mem_equals h)
  · simp only [Bool.not_eq_true] at hb
    exact hb

/-! ## ASCII lowercasing -/

theorem charOfNat_toNat_of_lt {n : Nat} (h : n < 0xd800) :
    (Char.ofNat n).toNat = n := by
  have hv : n.isValidChar := Or.inl h
  simp [Char.ofNat, Char.ofNatAux, hv]

/-- ASCII-only char lowercasing: `A`–`Z` → `a`–`z`, else unchanged. -/
def lowerAsciiChar (c : Char) : Char :=
  if 65 ≤ c.toNat ∧ c.toNat ≤ 90 then Char.ofNat (c.toNat + 32) else c

theorem lowerAsciiChar_of_upper {c : Char}
    (h1 : 65 ≤ c.toNat) (h2 : c.toNat ≤ 90) :
    lowerAsciiChar c = Char.ofNat (c.toNat + 32) := by
  simp [lowerAsciiChar, h1, h2]

theorem lowerAsciiChar_of_not_upper {c : Char}
    (h : ¬(65 ≤ c.toNat ∧ c.toNat ≤ 90)) : lowerAsciiChar c = c := by
  simp [lowerAsciiChar, h]

theorem lowerAsciiChar_idempotent (c : Char) :
    lowerAsciiChar (lowerAsciiChar c) = lowerAsciiChar c := by
  by_cases h : 65 ≤ c.toNat ∧ c.toNat ≤ 90
  · have h1 : lowerAsciiChar c = Char.ofNat (c.toNat + 32) :=
      lowerAsciiChar_of_upper h.1 h.2
    have ht : (lowerAsciiChar c).toNat = c.toNat + 32 := by
      rw [h1]
      exact charOfNat_toNat_of_lt (by omega)
    have hnot : ¬(65 ≤ (lowerAsciiChar c).toNat ∧
        (lowerAsciiChar c).toNat ≤ 90) := by omega
    rw [lowerAsciiChar_of_not_upper hnot]
  · rw [lowerAsciiChar_of_not_upper h, lowerAsciiChar_of_not_upper h]

/-- ASCII-only string lowercasing. -/
def lowerAscii (s : String) : String :=
  String.ofList (s.toList.map lowerAsciiChar)

theorem lowerAscii_idempotent (s : String) :
    lowerAscii (lowerAscii s) = lowerAscii s := by
  rw [← String.toList_inj]
  simp [lowerAscii, List.map_map, lowerAsciiChar_idempotent]

/-- `"PATH"` lowercases to `"path"` (by kernel computation). -/
theorem lowerAscii_path : lowerAscii "PATH" = "path" := rfl

/-! ## Applying entries -/

/-- Remove every entry named `name`, preserving others' order. -/
def removeName (name : String) : Env → Env
  | [] => []
  | (k, v) :: rest =>
    if k = name then removeName name rest else (k, v) :: removeName name rest

/-- Apply one validated entry: unset removes; set removes then appends. -/
def applyOne (env : Env) (e : EnvEntry) : Env :=
  match e.value with
  | none => removeName e.name env
  | some v => removeName e.name env ++ [(e.name, v)]

/-- Fold entries left-to-right; first invalid name reported by index. -/
def applyEnvAux (idx : Nat) (env : Env) :
    List EnvEntry → Except InvalidEntry Env
  | [] => .ok env
  | e :: rest =>
    if validNameB e.name = true then
      applyEnvAux (idx + 1) (applyOne env e) rest
    else
      .error ⟨idx, e.name⟩

/-- Apply `entries` to `base` in order; first invalid name aborts. -/
def applyEnv (base : Env) (entries : List EnvEntry) :
    Except InvalidEntry Env :=
  applyEnvAux 0 base entries

/-- Apply entries onto the empty environment. -/
def cleanEnv (entries : List EnvEntry) : Except InvalidEntry Env :=
  applyEnv [] entries

theorem removeName_fst_ne {name : String} {env : Env} {p : String × String}
    (h : p ∈ removeName name env) : p.1 ≠ name := by
  induction env with
  | nil => simp [removeName] at h
  | cons hd tl ih =>
    obtain ⟨k, v⟩ := hd
    by_cases hk : k = name
    · simp [removeName, hk] at h
      exact ih h
    · simp [removeName, hk] at h
      rcases h with rfl | h
      · exact hk
      · exact ih h

/-- After removal no value for `name` remains (the Go unset fix). -/
theorem removeName_not_mem {name : String} {env : Env} (v : String) :
    (name, v) ∉ removeName name env :=
  fun h => removeName_fst_ne h rfl

/-- Removal preserves the relative order of untouched entries. -/
theorem removeName_sublist (name : String) (env : Env) :
    removeName name env <+ env := by
  induction env with
  | nil => simp [removeName]
  | cons hd tl ih =>
    obtain ⟨k, v⟩ := hd
    by_cases hk : k = name
    · simp [removeName, hk]
      exact List.Sublist.cons _ ih
    · simp [removeName, hk]
      exact ih

theorem applyEnv_single_unset {base : Env} {name : String}
    (hv : validNameB name = true) :
    applyEnv base [⟨name, none⟩] = .ok (removeName name base) := by
  simp [applyEnv, applyEnvAux, applyOne, hv]

theorem applyEnv_single_set {base : Env} {name val : String}
    (hv : validNameB name = true) :
    applyEnv base [⟨name, some val⟩] =
      .ok (removeName name base ++ [(name, val)]) := by
  simp [applyEnv, applyEnvAux, applyOne, hv]

/-- **Unset removes:** a single unset entry succeeds (valid name) and
the name is absent from the result. -/
theorem unset_removes {base : Env} {name : String}
    (hv : validNameB name = true) :
    ∃ result, applyEnv base [⟨name, none⟩] = .ok result ∧
      ∀ v, (name, v) ∉ result :=
  ⟨removeName name base, applyEnv_single_unset hv, fun v =>
    removeName_not_mem v⟩

/-- **Set is present:** a single set entry succeeds (valid name) and
`(name, val)` is in the result. -/
theorem set_present {base : Env} {name val : String}
    (hv : validNameB name = true) :
    ∃ result, applyEnv base [⟨name, some val⟩] = .ok result ∧
      (name, val) ∈ result :=
  ⟨removeName name base ++ [(name, val)], applyEnv_single_set hv, by simp⟩

/-- **Order (single-entry case):** the untouched prefix is a sublist of
the base (relative order preserved, no entry named `name`), and the
set entry is appended last. Multi-entry form: see module TODO. -/
theorem applyEnv_order {base : Env} {name val : String}
    (hv : validNameB name = true) :
    ∃ pfx, applyEnv base [⟨name, some val⟩] =
        .ok (pfx ++ [(name, val)]) ∧
      pfx <+ base ∧ ∀ p ∈ pfx, p.1 ≠ name :=
  ⟨removeName name base, applyEnv_single_set hv, removeName_sublist _ _,
    fun _ hp => removeName_fst_ne hp⟩

/-- **Invalid name rejected** at index 0 for a single entry. -/
theorem invalid_name_rejected {base : Env} {e : EnvEntry}
    (h : validNameB e.name = false) :
    applyEnv base [e] = .error ⟨0, e.name⟩ := by
  simp [applyEnv, applyEnvAux, h]

/-- An entry whose name contains `'='` is rejected. -/
theorem invalid_equals_rejected {base : Env} {name : String}
    (hm : '=' ∈ name.toList) (value : Option String) :
    applyEnv base [⟨name, value⟩] = .error ⟨0, name⟩ :=
  invalid_name_rejected (validNameB_eq_false_of_mem_equals hm)

/-- The literal case `A=B` is rejected. -/
theorem invalid_equals_name_rejected {base : Env} (value : Option String) :
    applyEnv base [⟨"A=B", value⟩] = .error ⟨0, "A=B"⟩ :=
  invalid_equals_rejected (name := "A=B") (by decide) value

/-! ## Windows `PATH`/`Path` conflict -/

/-- Conflict pair: both names lower to `"path"`, originals differ.
Duplicate occurrences of the same spelling are not a conflict. -/
def isPathConflictPair (a b : EnvEntry) : Bool :=
  decide (lowerAscii a.name = "path" ∧ lowerAscii b.name = "path" ∧
    a.name ≠ b.name)

/-- Pairwise scan for a conflict pair anywhere in the list. -/
def hasPathConflict : List EnvEntry → Bool
  | [] => false
  | e :: rest => (rest.any (isPathConflictPair e)) || hasPathConflict rest

/-- Propositional conflict spec. -/
def pathConflict (entries : List EnvEntry) : Prop :=
  ∃ a ∈ entries, ∃ b ∈ entries, a.name ≠ b.name ∧
    lowerAscii a.name = "path" ∧ lowerAscii b.name = "path"

theorem isPathConflictPair_iff {a b : EnvEntry} :
    isPathConflictPair a b = true ↔
      lowerAscii a.name = "path" ∧ lowerAscii b.name = "path" ∧
        a.name ≠ b.name := by
  simp [isPathConflictPair]

/-- **Soundness:** a reported conflict really is two distinct-named
`"path"` entries in the list. -/
theorem pathConflict_sound {entries : List EnvEntry}
    (h : hasPathConflict entries = true) : pathConflict entries := by
  induction entries with
  | nil => simp [hasPathConflict] at h
  | cons e rest ih =>
    have h' : (rest.any (isPathConflictPair e) ||
        hasPathConflict rest) = true := by
      simpa [hasPathConflict] using h
    rcases Bool.or_eq_true_iff.mp h' with hmem | hrest
    · rw [List.any_eq_true] at hmem
      obtain ⟨other, hmem, hpair⟩ := hmem
      obtain ⟨h1, h2, hne⟩ := isPathConflictPair_iff.mp hpair
      exact ⟨e, List.mem_cons_self, other,
        List.mem_cons_of_mem e hmem, hne, h1, h2⟩
    · obtain ⟨a, ha, b, hb, hne, h1, h2⟩ := ih hrest
      exact ⟨a, List.mem_cons_of_mem e ha, b,
        List.mem_cons_of_mem e hb, hne, h1, h2⟩

/-- Safe for Windows: all names valid and no `PATH`/`Path` pair.
(`hasPathConflict = false`, i.e. not `true`.) -/
def windowsSafe (entries : List EnvEntry) : Prop :=
  (∀ e ∈ entries, validName e.name) ∧ hasPathConflict entries = false
end Rc.EnvPolicy
