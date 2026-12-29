import Rc.UpdateAdmission
import Rc.InstallerAdmission
/-!
Safe relative paths for archive/installer extraction (ZipSlip defence) and
trusted absolute POSIX paths.
`segmentsOf` reuses `Rc.UpdateAdmission.splitOnChar` (exported, kernel
reducible): `segmentsOf "" = [""]`, edge `/` yields empty segments.
`SafeRelPath` is `{s // safeRelPathB s = true}`: nonempty, not absolute,
every segment nonempty and not `.`/`..`/`~` (`~` rejected so a shim can
never read a home shorthand); component theorems unpack the conjunction.
Key lemma `segmentsOf_join` (unconditional) via a `splitStep` fold
invariant, so `safeJoin_no_dotdot` needs only a no-`..` base hypothesis;
`mkSafeJoin` also rejects empty/trailing-slash bases (no seam holes).
`AbsolutePath` is the trusted POSIX analogue (absolute, no `..` segment).
`isWindowsAbs` is Bool-only (drive/UNC) and not in `safeRelPathB`.
TODO shim obligations: backslash separators / drive-relative rejection on
Windows; symlink resolution post-extraction (cf. `Rc.UpdateAdmission`).
-/
namespace Rc.SafePath
open Rc.UpdateAdmission
/-- `/`-segments, reusing the updater's kernel-reducible splitter. -/
def segmentsOf (s : String) : List String := splitOnChar '/' s
theorem segmentsOf_eq_installer_pathSegments (s : String) :
    segmentsOf s = Rc.InstallerAdmission.pathSegments s :=
  rfl
/-- Fold invariant: the stack below the current segments is untouched. -/
theorem foldl_splitStep_cons_append (cs : List Char) (s : List Char)
    (rest : List (List Char)) :
    cs.foldl (splitStep '/') (s :: rest) =
      cs.foldl (splitStep '/') [s] ++ rest := by
  induction cs generalizing s rest with
  | nil => rfl
  | cons c cs ih =>
    by_cases hc : c = '/'
    · subst hc
      simp only [List.foldl_cons]
      have h1 : splitStep '/' (s :: rest) '/' = [] :: s :: rest := by
        simp [splitStep]
      have h2 : splitStep '/' [s] '/' = [] :: [s] := by simp [splitStep]
      rw [h1, h2, ih [] (s :: rest), ih [] [s]]
      simp [List.append_assoc]
    · simp only [List.foldl_cons]
      have h1 : splitStep '/' (s :: rest) c = (c :: s) :: rest := by
        simp [splitStep, hc]
      have h2 : splitStep '/' [s] c = [(c :: s)] := by simp [splitStep, hc]
      rw [h1, h2, ih]
/-- Splitting at an explicit `/` seam: segments concatenate exactly. -/
theorem segmentsOf_join (a b : String) :
    segmentsOf (a ++ "/" ++ b) = segmentsOf a ++ segmentsOf b := by
  have hlist : (a ++ "/" ++ b).toList = a.toList ++ '/' :: b.toList := by
    simp [String.toList_append]
  unfold segmentsOf splitOnChar
  rw [hlist, List.foldl_append]
  simp only [List.foldl_cons]
  have hstep : splitStep '/' (a.toList.foldl (splitStep '/') [[]]) '/' =
      [] :: a.toList.foldl (splitStep '/') [[]] := by simp [splitStep]
  rw [hstep, foldl_splitStep_cons_append, List.reverse_append, List.map_append]
theorem isAbsolutePath_iff_exists_cons (s : String) :
    isAbsolutePath s = true ↔ ∃ cs, s.toList = '/' :: cs := by
  constructor
  · intro h
    cases hl : s.toList with
    | nil => simp [isAbsolutePath, hl] at h
    | cons c cs =>
      rw [isAbsolutePath, hl] at h
      split at h <;> simp_all
  · rintro ⟨cs, hcs⟩
    rw [isAbsolutePath, hcs]
    split <;> simp_all
/-- `isAbsolutePath` is the kernel-reducible form of `startsWith "/"`. -/
theorem isAbsolutePath_iff_startsWith_slash (s : String) :
    isAbsolutePath s = true ↔ s.startsWith "/" := by
  rw [isAbsolutePath_iff_exists_cons, String.startsWith_string_iff]
  constructor
  · rintro ⟨cs, hcs⟩
    exact ⟨cs, by rw [hcs]; rfl⟩
  · rintro ⟨cs, hcs⟩
    exact ⟨cs, hcs.symm⟩
/-- Appending cannot change absoluteness of a nonempty base. -/
theorem isAbsolutePath_append {b t : String} (hb : b ≠ "") :
    isAbsolutePath (b ++ t) = isAbsolutePath b := by
  apply Bool.eq_iff_iff.mpr
  rw [isAbsolutePath_iff_exists_cons, isAbsolutePath_iff_exists_cons]
  have hbne : b.toList ≠ [] := by
    rw [Ne, String.toList_eq_nil_iff]; exact hb
  obtain ⟨c, cs, hc⟩ := List.exists_cons_of_ne_nil hbne
  have hlist : (b ++ t).toList = c :: (cs ++ t.toList) := by
    simp [String.toList_append, hc]
  constructor
  · rintro ⟨ys, hys⟩
    rw [hlist] at hys
    simp only [List.cons.injEq] at hys
    exact ⟨cs, by rw [hc, hys.1]⟩
  · rintro ⟨ys, hys⟩
    rw [hc] at hys
    simp only [List.cons.injEq] at hys
    exact ⟨cs ++ t.toList, by rw [hlist, hys.1]⟩
def noDotDotB (s : String) : Bool :=
  (segmentsOf s).all (fun seg => seg != "..")
theorem noDotDotB_sound {s : String} (h : noDotDotB s = true) :
    ∀ seg ∈ segmentsOf s, seg ≠ ".." := by
  intro seg hseg
  exact bne_iff_ne.mp ((List.all_eq_true.mp h) seg hseg)
theorem not_isEmpty_ne {s : String} (h : s.isEmpty = false) : s ≠ "" := by
  intro he
  subst he
  exact absurd h (by decide)
/-- Shared `isSome` computation for `if h : b = true then some _ else none`. -/
theorem dite_isSome {b : Bool} {α : Type} {t : b = true → Option α}
    {e : ¬b = true → Option α} (ht : ∀ h, (t h).isSome = true)
    (he : ∀ h, (e h).isSome = false) :
    (dite (b = true) t e).isSome = b := by
  by_cases h : b = true
  · rw [dite_eq_left h, ht h, h]
  · rw [dite_eq_right h, he h]
    cases b with
    | false => rfl
    | true => exact absurd rfl h
/-- Safe relative predicate: no empty/`.`/`..`/`~` segments, not absolute. -/
def safeRelPathB (s : String) : Bool :=
  !s.isEmpty && !isAbsolutePath s &&
    (segmentsOf s).all (fun seg => !seg.isEmpty && seg != "." && seg != ".." && seg != "~")
def SafeRelPath := {s : String // safeRelPathB s = true}
def mkSafeRelPath (s : String) : Option SafeRelPath :=
  if h : safeRelPathB s = true then some ⟨s, h⟩ else none
theorem mkSafeRelPath_isSome (s : String) :
    (mkSafeRelPath s).isSome = safeRelPathB s :=
  dite_isSome (fun _ => rfl) (fun _ => rfl)
theorem safeRel_segments (r : SafeRelPath) :
    ∀ seg ∈ segmentsOf r.1, seg ≠ "" ∧ seg ≠ "." ∧ seg ≠ ".." ∧ seg ≠ "~" := by
  have h := r.2
  simp only [safeRelPathB, Bool.and_eq_true, List.all_eq_true] at h
  intro seg hseg
  obtain ⟨⟨⟨h1, h2⟩, h3⟩, h4⟩ := h.2 seg hseg
  rw [Bool.not_eq_true'] at h1
  exact ⟨not_isEmpty_ne h1, bne_iff_ne.mp h2, bne_iff_ne.mp h3, bne_iff_ne.mp h4⟩
theorem safeRel_no_dotdot (r : SafeRelPath) :
    ∀ seg ∈ segmentsOf r.1, seg ≠ ".." :=
  fun seg hseg => (safeRel_segments r seg hseg).2.2.1
/-- A safe relative path is never absolute. -/
theorem safeRel_ne_abs (r : SafeRelPath) : isAbsolutePath r.1 = false := by
  have h := r.2
  simp only [safeRelPathB, Bool.and_eq_true] at h
  have h1 := h.1.2
  rwa [Bool.not_eq_true'] at h1
theorem safeRel_nonempty (r : SafeRelPath) : r.1 ≠ "" := by
  have h := r.2
  simp only [safeRelPathB, Bool.and_eq_true] at h
  have h1 := h.1.1
  rw [Bool.not_eq_true'] at h1
  exact not_isEmpty_ne h1
/-- Join a base and a validated relative path with one `/` seam. -/
def safeJoin (base : String) (r : SafeRelPath) : String :=
  base ++ "/" ++ r.1
theorem safeJoin_segments (b : String) (r : SafeRelPath) :
    segmentsOf (safeJoin b r) = segmentsOf b ++ segmentsOf r.1 :=
  segmentsOf_join b r.1
/-- The relative part's segments all survive the join verbatim. -/
theorem safeJoin_rel_segments_subset (b : String) (r : SafeRelPath) :
    ∀ seg ∈ segmentsOf r.1, seg ∈ segmentsOf (safeJoin b r) := by
  intro seg hseg
  rw [safeJoin_segments]
  exact List.mem_append_right _ hseg
/-- Joining introduces no `..` beyond those already in the base. -/
theorem safeJoin_no_dotdot {b : String}
    (hb : ∀ seg ∈ segmentsOf b, seg ≠ "..") (r : SafeRelPath) :
    ∀ seg ∈ segmentsOf (safeJoin b r), seg ≠ ".." := by
  intro seg hseg
  rw [safeJoin_segments] at hseg
  rcases List.mem_append.mp hseg with hseg | hseg
  · exact hb seg hseg
  · exact safeRel_no_dotdot r seg hseg
/-- For a nonempty base, the join is absolute iff the base is. -/
theorem safeJoin_not_absolute {b : String} (hb : b ≠ "") (r : SafeRelPath) :
    isAbsolutePath (safeJoin b r) = isAbsolutePath b := by
  have e : safeJoin b r = b ++ ("/" ++ r.1) := by
    simp [safeJoin, String.append_assoc]
  rw [e]
  exact isAbsolutePath_append hb
theorem safeJoin_startsWith_slash_iff {b : String} (hb : b ≠ "")
    (r : SafeRelPath) :
    (safeJoin b r).startsWith "/" ↔ b.startsWith "/" := by
  have h1 := isAbsolutePath_iff_startsWith_slash (safeJoin b r)
  have h2 := isAbsolutePath_iff_startsWith_slash b
  rw [safeJoin_not_absolute hb] at h1
  exact h1.symm.trans h2
/-- Last char is `/` (Bool form; `reverse` head). -/
def hasTrailingSlashB (s : String) : Bool :=
  match s.toList.reverse with
  | '/' :: _ => true
  | _ => false
/-- Checked-join base condition: nonempty, no trailing `/`. -/
def baseOkB (b : String) : Bool :=
  !b.isEmpty && !hasTrailingSlashB b
/-- Checked join: `none` unless base nonempty, no trailing `/`. -/
def mkSafeJoin (b : String) (r : SafeRelPath) : Option String :=
  if _h : baseOkB b = true then some (safeJoin b r) else none
theorem mkSafeJoin_isSome (b : String) (r : SafeRelPath) :
    (mkSafeJoin b r).isSome = baseOkB b :=
  dite_isSome (fun _ => rfl) (fun _ => rfl)
theorem mkSafeJoin_some_segments {b : String} {r : SafeRelPath} {out : String}
    (h : mkSafeJoin b r = some out) :
    segmentsOf out = segmentsOf b ++ segmentsOf r.1 ∧ baseOkB b = true := by
  by_cases hb : baseOkB b = true
  · unfold mkSafeJoin at h
    rw [dite_eq_left hb] at h
    injection h with h'
    subst h'
    exact ⟨safeJoin_segments b r, hb⟩
  · unfold mkSafeJoin at h
    rw [dite_eq_right hb] at h
    cases h
theorem mkSafeJoin_some_no_dotdot {b : String} {r : SafeRelPath} {out : String}
    (hb : ∀ seg ∈ segmentsOf b, seg ≠ "..") (h : mkSafeJoin b r = some out) :
    ∀ seg ∈ segmentsOf out, seg ≠ ".." := by
  intro seg hseg
  rw [(mkSafeJoin_some_segments h).1] at hseg
  rcases List.mem_append.mp hseg with hseg | hseg
  · exact hb seg hseg
  · exact safeRel_no_dotdot r seg hseg
/-- Trusted absolute POSIX predicate: absolute, no `..` segment. -/
def absPathB (s : String) : Bool :=
  isAbsolutePath s && noDotDotB s
def AbsolutePath := {s : String // absPathB s = true}
def mkAbsolutePath (s : String) : Option AbsolutePath :=
  if h : absPathB s = true then some ⟨s, h⟩ else none
theorem mkAbsolutePath_isSome (s : String) :
    (mkAbsolutePath s).isSome = absPathB s :=
  dite_isSome (fun _ => rfl) (fun _ => rfl)
theorem abs_isAbsolute (a : AbsolutePath) : isAbsolutePath a.1 = true := by
  have h := a.2
  simp only [absPathB, Bool.and_eq_true] at h
  exact h.1
theorem abs_no_dotdot (a : AbsolutePath) :
    ∀ seg ∈ segmentsOf a.1, seg ≠ ".." := by
  have h := a.2
  simp only [absPathB, Bool.and_eq_true] at h
  exact noDotDotB_sound h.2
theorem abs_nonempty (a : AbsolutePath) : a.1 ≠ "" := by
  intro he
  have h := abs_isAbsolute a
  rw [he] at h
  exact absurd h (by decide)
theorem abs_join_isAbsolute (a : AbsolutePath) (r : SafeRelPath) :
    isAbsolutePath (safeJoin a.1 r) = true := by
  rw [safeJoin_not_absolute (abs_nonempty a)]
  exact abs_isAbsolute a
theorem abs_join_no_dotdot (a : AbsolutePath) (r : SafeRelPath) :
    ∀ seg ∈ segmentsOf (safeJoin a.1 r), seg ≠ ".." :=
  safeJoin_no_dotdot (abs_no_dotdot a) r
/-- Windows absolute (Bool only): drive `C:` (alpha letter) or `\\` UNC. -/
def isWindowsAbs (s : String) : Bool :=
  match s.toList with
  | c :: ':' :: _ => c.isAlpha
  | '\\' :: '\\' :: _ => true
  | _ => false
/-- ZipSlip defence: every declared entry must validate as safe relative. -/
def validateEntries (entries : List String) : Bool :=
  entries.all (fun p => (mkSafeRelPath p).isSome)
theorem validateEntries_sound {entries : List String}
    (h : validateEntries entries = true) :
    ∀ p ∈ entries, safeRelPathB p = true := by
  intro p hp
  have hall := (List.all_eq_true.mp h) p hp
  rwa [mkSafeRelPath_isSome] at hall
theorem validateEntries_exists_safeRel {entries : List String}
    (h : validateEntries entries = true) :
    ∀ p ∈ entries, ∃ r : SafeRelPath, r.1 = p := by
  intro p hp
  exact ⟨⟨p, validateEntries_sound h p hp⟩, rfl⟩
theorem validateEntries_no_dotdot {entries : List String}
    (h : validateEntries entries = true) :
    ∀ p ∈ entries, ∀ seg ∈ segmentsOf p, seg ≠ ".." := by
  intro p hp seg hseg
  obtain ⟨r, rfl⟩ := validateEntries_exists_safeRel h p hp
  exact safeRel_no_dotdot r seg hseg
theorem safeRelPath_examples :
    (mkSafeRelPath "../etc").isSome = false ∧
    (mkSafeRelPath "a/b.txt").isSome = true ∧
    (mkSafeRelPath "/abs").isSome = false ∧
    (mkSafeRelPath "a//b").isSome = false ∧
    (mkSafeRelPath "a/./b").isSome = false ∧
    (mkSafeRelPath "").isSome = false ∧
    (mkSafeRelPath "~/.ssh").isSome = false ∧
    (mkSafeRelPath "a/~/b").isSome = false ∧
    (mkSafeRelPath "a..b/c").isSome = true ∧
    segmentsOf "" = [""] ∧ segmentsOf "a//b" = ["a", "", "b"] := by
  decide
theorem windows_and_base_examples :
    isWindowsAbs "C:\\foo" = true ∧ isWindowsAbs "C:/foo" = true ∧
    isWindowsAbs "\\\\server\\share" = true ∧ isWindowsAbs "/posix" = false ∧
    isWindowsAbs "rel/path" = false ∧ isWindowsAbs "1:x" = false ∧
    isWindowsAbs "C" = false ∧ isWindowsAbs "" = false ∧
    hasTrailingSlashB "a/" = true ∧ hasTrailingSlashB "a/b" = false ∧
    hasTrailingSlashB "" = false ∧ baseOkB "/srv/data" = true ∧
    baseOkB "/srv/data/" = false ∧ baseOkB "" = false := by
  decide
end Rc.SafePath
