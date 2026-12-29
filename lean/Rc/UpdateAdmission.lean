import Rc.FFI
import Rc.Effects

/-!
Update / upgrade admission: the single pure predicate replacing the three
divergent updater implementations (fixing `rc update`, which had no gates).
`admit` requires all of: version gate (`current < release`, or `= release`
only when forced or the installed runtime is incomplete); manifest present
with `schema = 1`, expected `profileId`, `minimumUpgrader ≤ current`;
`signatureValid`; `digest.size = 32`.

Major-crossing policy: deliberately *no* special ban — the signed
manifest's `minimumUpgrader` is the gate; which upgraders may cross a major
version is release policy, not an admission rule. "Parse ok" is by type:
callers build `ReleaseInfo` only after `parseSemver` succeeds. Likewise
`signatureValid` is an input field the caller must set from
`Rc.FFI.ed25519Verify` under the pinned release key; admission trusts the
Bool, never sees key bytes. `assetName` is not a gate and must never be
used as a filesystem path by the shim without sanitisation.

`decideUpdate`: same digest as installed is `noopSameDigest` *before* any
other check (must not replace/reactivate/restart the installed component).
Candidate digest ≠ declared digest is `digestMalformed`. Reject precedence:
version (`downgrade`, incl. same-version unforced), manifest missing,
schema, below `minimumUpgrader`, profile, signature, digest.

Archive safety: no absolute paths, no `..` segment, no empty segment
(`a//b`, trailing slash, `""` rejected; `a..b` fine — per-segment), no
links, each entry ≤ 64 MiB, declared total ≤ `maxTotal`. `.` segments are
allowed (shim normalises). Backslash/drive/case-folding/symlink-target
handling is a shim obligation.

TODO proofs: generic `parseSemver` soundness/completeness (concrete cases
below by `decide`); `compareSemver` antisymmetry/transitivity/
characterisation; `rejectReason` completeness. TODO integration:
canonical signed payload for the pinned-key check producing
`signatureValid`; Windows separators in `pathSafe`.
-/
namespace Rc.UpdateAdmission
/-- A parsed semantic version (unbounded `Nat` components). -/
structure Semver where
  major : Nat
  minor : Nat
  patch : Nat
deriving DecidableEq, Repr
/-- Lexicographic comparison on (major, minor, patch). -/
def compareSemver (a b : Semver) : Ordering :=
  if a.major < b.major then .lt
  else if b.major < a.major then .gt
  else if a.minor < b.minor then .lt
  else if b.minor < a.minor then .gt
  else if a.patch < b.patch then .lt
  else if b.patch < a.patch then .gt
  else .eq
instance : LE Semver := ⟨fun a b => compareSemver a b != .gt⟩
instance : LT Semver := ⟨fun a b => compareSemver a b = .lt⟩
instance : DecidableRel (· ≤ · : Semver → Semver → Prop) :=
  fun a b => inferInstanceAs (Decidable (compareSemver a b != .gt))
instance : DecidableRel (· < · : Semver → Semver → Prop) :=
  fun a b => inferInstanceAs (Decidable (compareSemver a b = .lt))
theorem compareSemver_self (a : Semver) : compareSemver a a = .eq := by
  simp [compareSemver]
theorem semver_le_refl (a : Semver) : a ≤ a := by
  show compareSemver a a != .gt
  rw [compareSemver_self]
  decide
/-- Fold step of `splitOnChar` (segments and chars both reversed). -/
def splitStep (sep : Char) (acc : List (List Char)) (c : Char) : List (List Char) :=
  if c = sep then [] :: acc
  else match acc with
    | [] => [[c]]
    | seg :: rest => (c :: seg) :: rest
/-- Split on a separator char. `""` → `[""]`; edge separators yield empty
segments. Total and kernel-reducible (unlike `String.split`/`toNat?`). -/
def splitOnChar (sep : Char) (s : String) : List String :=
  (s.toList.foldl (splitStep sep) [[]]).reverse.map
    (fun seg => String.ofList seg.reverse)
/-- One component: nonempty ASCII digits (leading zeros allowed). -/
def parseNatPart (s : String) : Option Nat :=
  match s.toList with
  | [] => none
  | cs =>
    if cs.all Char.isDigit
    then some (cs.foldl (fun acc c => acc * 10 + (c.toNat - '0'.toNat)) 0)
    else none
/-- Parse `major.minor.patch`: exactly three numeric parts. -/
def parseSemver (s : String) : Option Semver :=
  match splitOnChar '.' s with
  | [a, b, c] =>
    match parseNatPart a, parseNatPart b, parseNatPart c with
    | some major, some minor, some patch => some ⟨major, minor, patch⟩
    | _, _, _ => none
  | _ => none
/-- Signed release manifest. -/
structure Manifest where
  profileId : String
  minimumUpgrader : Semver
  schema : Nat
deriving DecidableEq, Repr
/-- Everything admission needs about a candidate release. -/
structure ReleaseInfo where
  version : Semver
  assetName : String
  digest : ByteArray
  /-- Pinned-key Ed25519 result, computed by the caller via FFI. -/
  signatureValid : Bool
  manifest : Option Manifest
deriving DecidableEq
/-- Upgrade, or same-version only when forced / runtime incomplete. -/
def versionGate (current release : Semver) (force runtimeComplete : Bool) : Bool :=
  decide (current < release) ||
    (decide (current = release) && (force || !runtimeComplete))
/-- The single admission predicate (see module docstring). -/
def admit (current : Semver) (force runtimeComplete : Bool)
    (info : ReleaseInfo) (profileIdExpected : String) : Bool :=
  versionGate current info.version force runtimeComplete &&
    (match info.manifest with
     | none => false
     | some m =>
       decide (m.schema = 1) &&
         decide (m.minimumUpgrader ≤ current) &&
         decide (m.profileId = profileIdExpected)) &&
    info.signatureValid &&
    decide (info.digest.size = 32)
inductive RejectReason where
  | downgrade | manifestMissing | manifestSchema | belowMinimumUpgrader
  | profileMismatch | signatureInvalid | digestMalformed
deriving DecidableEq, Repr
inductive AdmitDecision where
  | proceed (to : Semver)
  | noopSameDigest
  | reject (reason : RejectReason)
deriving DecidableEq, Repr
/-- First failing gate, in documented precedence; falls through to
`digestMalformed` (the last gate) when all named gates pass. -/
def rejectReason (current : Semver) (force runtimeComplete : Bool)
    (info : ReleaseInfo) (profileIdExpected : String) : RejectReason :=
  if !versionGate current info.version force runtimeComplete
  then .downgrade
  else match info.manifest with
    | none => .manifestMissing
    | some m =>
      if m.schema != 1 then .manifestSchema
      else if !decide (m.minimumUpgrader ≤ current) then .belowMinimumUpgrader
      else if m.profileId != profileIdExpected then .profileMismatch
      else if !info.signatureValid then .signatureInvalid
      else .digestMalformed
/-- Decision procedure: same-digest noop before any other check. -/
def decideUpdate (current : Semver) (installedDigest candidateDigest : ByteArray)
    (force runtimeComplete : Bool) (info : ReleaseInfo)
    (profileIdExpected : String) : AdmitDecision :=
  if candidateDigest = installedDigest then .noopSameDigest
  else if candidateDigest != info.digest then .reject .digestMalformed
  else if admit current force runtimeComplete info profileIdExpected
    then .proceed info.version
  else .reject (rejectReason current force runtimeComplete info profileIdExpected)
/-- One archive entry as declared by the candidate archive. -/
structure Entry where
  path : String
  size : Nat
  isLink : Bool
deriving DecidableEq, Repr
/-- Per-entry size ceiling: 64 MiB. -/
def maxEntrySize : Nat := 64 * 1024 * 1024
def isAbsolutePath (p : String) : Bool :=
  match p.toList with
  | '/' :: _ => true
  | _ => false
/-- Safe relative path: not absolute; every `/`-segment nonempty and not
`..`. (Link rejection lives in `entriesSafe`.) -/
def pathSafe (p : String) : Bool :=
  !isAbsolutePath p &&
    (splitOnChar '/' p).all (fun seg => !seg.isEmpty && seg != "..")
def totalSize : List Entry → Nat
  | [] => 0
  | e :: rest => e.size + totalSize rest
/-- All entries safe, each ≤ 64 MiB, declared total ≤ `maxTotal`. -/
def entriesSafe (entries : List Entry) (maxTotal : Nat) : Bool :=
  entries.all (fun e =>
    pathSafe e.path && !e.isLink && decide (e.size ≤ maxEntrySize)) &&
    decide (totalSize entries ≤ maxTotal)
theorem no_downgrade {current : Semver} {force runtimeComplete : Bool}
    {info : ReleaseInfo} {profileIdExpected : String}
    (h : admit current force runtimeComplete info profileIdExpected = true) :
    current ≤ info.version := by
  simp only [admit, Bool.and_eq_true] at h
  obtain ⟨⟨⟨hv, -⟩, -⟩, -⟩ := h
  simp only [versionGate, Bool.or_eq_true, Bool.and_eq_true,
    decide_eq_true_eq] at hv
  rcases hv with hlt | ⟨heq, -⟩
  · have hc : compareSemver current info.version = .lt := hlt
    show compareSemver current info.version != .gt
    rw [hc]
    decide
  · subst heq
    exact semver_le_refl _
theorem admit_requires_manifest {current : Semver} {force runtimeComplete : Bool}
    {info : ReleaseInfo} {profileIdExpected : String}
    (h : admit current force runtimeComplete info profileIdExpected = true) :
    ∃ m, info.manifest = some m := by
  cases hm : info.manifest with
  | none => simp [admit, hm] at h
  | some m => exact ⟨m, rfl⟩
theorem admit_signatureValid {current : Semver} {force runtimeComplete : Bool}
    {info : ReleaseInfo} {profileIdExpected : String}
    (h : admit current force runtimeComplete info profileIdExpected = true) :
    info.signatureValid = true := by
  simp only [admit, Bool.and_eq_true] at h
  obtain ⟨⟨-, hs⟩, -⟩ := h
  exact hs
theorem admit_digest_size {current : Semver} {force runtimeComplete : Bool}
    {info : ReleaseInfo} {profileIdExpected : String}
    (h : admit current force runtimeComplete info profileIdExpected = true) :
    info.digest.size = 32 := by
  simp only [admit, Bool.and_eq_true, decide_eq_true_eq] at h
  obtain ⟨-, hd⟩ := h
  exact hd
theorem same_digest_noop {current : Semver}
    {installedDigest candidateDigest : ByteArray} {force runtimeComplete : Bool}
    {info : ReleaseInfo} {profileIdExpected : String}
    (h : candidateDigest = installedDigest) :
    decideUpdate current installedDigest candidateDigest force
      runtimeComplete info profileIdExpected = .noopSameDigest := by
  simp [decideUpdate, h]
theorem decideUpdate_proceed_no_downgrade {current : Semver}
    {installedDigest candidateDigest : ByteArray} {force runtimeComplete : Bool}
    {info : ReleaseInfo} {profileIdExpected : String} {to : Semver}
    (h : decideUpdate current installedDigest candidateDigest force
      runtimeComplete info profileIdExpected = .proceed to) :
    current ≤ info.version ∧ to = info.version := by
  unfold decideUpdate at h
  split at h
  · simp at h
  · split at h
    · simp at h
    · split at h
      · rename_i hadmit
        simp at h
        exact ⟨no_downgrade hadmit, h.symm⟩
      · simp at h
theorem entriesSafe_sound {entries : List Entry} {maxTotal : Nat}
    (h : entriesSafe entries maxTotal = true) :
    ∀ e ∈ entries, pathSafe e.path := by
  intro e he
  simp only [entriesSafe, Bool.and_eq_true] at h
  have he' := (List.all_eq_true.mp h.1) e he
  simp only [Bool.and_eq_true] at he'
  obtain ⟨⟨hp, -⟩, -⟩ := he'
  exact hp
theorem entriesSafe_no_links {entries : List Entry} {maxTotal : Nat}
    (h : entriesSafe entries maxTotal = true) :
    ∀ e ∈ entries, e.isLink = false := by
  intro e he
  simp only [entriesSafe, Bool.and_eq_true] at h
  have he' := (List.all_eq_true.mp h.1) e he
  simp only [Bool.and_eq_true] at he'
  obtain ⟨⟨-, hl⟩, -⟩ := he'
  simpa using hl
theorem entriesSafe_total_le {entries : List Entry} {maxTotal : Nat}
    (h : entriesSafe entries maxTotal = true) : totalSize entries ≤ maxTotal := by
  simp only [entriesSafe, Bool.and_eq_true, decide_eq_true_eq] at h
  exact h.2
theorem semver_parse_rejects :
    parseSemver "" = none ∧ parseSemver "1.2" = none ∧
    parseSemver "1.2.3.4" = none ∧ parseSemver "1..3" = none ∧
    parseSemver ".1.2" = none ∧ parseSemver "1.2." = none ∧
    parseSemver "a.2.3" = none ∧ parseSemver "1.2.x" = none ∧
    parseSemver "-1.2.3" = none ∧ parseSemver "1.2.3 " = none ∧
    parseSemver " 1.2.3" = none ∧ parseSemver "1. 2.3" = none := by
  decide
theorem semver_parse_accepts :
    parseSemver "1.2.3" = some ⟨1, 2, 3⟩ ∧ parseSemver "0.0.0" = some ⟨0, 0, 0⟩ ∧
    parseSemver "10.20.300" = some ⟨10, 20, 300⟩ ∧
    parseSemver "01.02.003" = some ⟨1, 2, 3⟩ := by
  decide
theorem pathSafe_examples :
    pathSafe "a/b" = true ∧ pathSafe "a..b/c" = true ∧
    pathSafe "/a" = false ∧ pathSafe "../a" = false ∧
    pathSafe "a/../b" = false ∧ pathSafe "a//b" = false ∧
    pathSafe "a/b/" = false ∧ pathSafe "" = false := by
  decide
end Rc.UpdateAdmission
