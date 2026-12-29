import Rc.UpdateAdmission

/-!
Installer admission: the pure specification of the checks the `sh`/`ps1`
installers perform, so the scripts become thin shells that gather inputs
and act on `decideInstall`. Nothing here fetches, writes, or executes.

`admitInstall` is the conjunction of: exact pinned URL (ps1-style
equality, no pattern matching); exactly one manifest asset with the
requested name; valid manifest signature; lock covering exactly
`members` with a lock digest equal to the fetched digest; fetched
size ≤ `maxSize`; fetched digest 32 bytes; no downgrade.
`decideInstall` reports the first failing gate in precedence
urlNotPinned, duplicateAsset, signatureInvalid, lockMismatch,
digestMalformed, oversize, downgrade, else `proceed`; and
`proceed ↔ admitInstall` is proved below.

Signature obligation (installer/shim, not proved here):
`Manifest.signatureValid` mirrors `Rc.UpdateAdmission.ReleaseInfo`:
the caller must set it from `Rc.FFI.ed25519Verify` under the release
key pinned in the installer source. The installer must extract that
public key from pinned source, never from the same JSON/manifest it
verifies; admission trusts only the resulting `Bool`.

`urlPrefixOk` is the looser sh-style check (release prefix, no `..`
segment); `admitInstall` uses the exact pinned gate. Fail-closed edge:
`present = true` with `version = none` fails `downgradeCheck`.

TODO proofs: `urlPinned → urlPrefixOk` (needs a `String.startsWith`
append lemma; that slice-pattern form is not kernel-reducible, which
also blocks `decide` examples for `urlPrefixOk`); `parseSemver`
soundness/completeness, inherited from `Rc.UpdateAdmission`.
-/
namespace Rc.InstallerAdmission

/-- Semantic version, reusing the updater's type and ordering. -/
abbrev Semver := Rc.UpdateAdmission.Semver

/-- The one download origin installers may use. -/
def releaseBase : String :=
  "https://github.com/OhRats-Technologies/rc/releases/download/"

/-- A fetched asset as the installer sees it after download. -/
structure AssetFetch where
  url : String
  size : Nat
  digest : ByteArray
deriving DecidableEq

/-- One pinned checksum entry. -/
structure LockEntry where
  name : String
  digest : ByteArray
deriving DecidableEq

/-- Installed version, if any. Caller invariant: `present = true`
iff `version` is `some`. -/
structure InstalledVersion where
  present : Bool
  version : Option Semver
deriving DecidableEq, Repr

/-- Signed release manifest, reduced to what admission needs. -/
structure Manifest where
  tag : String
  assetNames : List String
  /-- Pinned-key Ed25519 result from the caller via FFI (module
  docstring: key pinned in source, never from this JSON). -/
  signatureValid : Bool
deriving DecidableEq, Repr

/-- Every input installer admission needs, gathered by the shim. -/
structure InstallRequest where
  fetch : AssetFetch
  assetName : String
  manifest : Manifest
  lock : List LockEntry
  members : List String
  installed : InstalledVersion
  candidate : Semver
  maxSize : Nat
deriving DecidableEq

/-- The only URL a given tag/asset pair may be fetched from. -/
def pinnedUrl (tag name : String) : String :=
  releaseBase ++ tag ++ "/" ++ name

/-- Exact pinned-URL equality (ps1 style). -/
def urlPinned (url tag name : String) : Bool :=
  url == pinnedUrl tag name

/-- `/`-segments, reusing the updater's kernel-reducible splitter. -/
def pathSegments (s : String) : List String :=
  Rc.UpdateAdmission.splitOnChar '/' s

/-- Looser sh-style URL check: release prefix and no `..` segment. -/
def urlPrefixOk (url : String) : Bool :=
  url.startsWith releaseBase &&
    (pathSegments url).all (fun seg => seg != "..")

/-- Occurrences of `name` in `assets` (own counter; `List.count` goes
through the `String` `BEq`, which does not reduce nicely). -/
def countOccurrences (name : String) : List String → Nat
  | [] => 0
  | a :: rest => (if a = name then 1 else 0) + countOccurrences name rest

/-- The named asset appears exactly once in the asset list. -/
def exactlyOneAsset (assets : List String) (name : String) : Bool :=
  decide (countOccurrences name assets = 1)

/-- Some lock entry for `name` carries exactly this digest. -/
def lockDigestMatches (lock : List LockEntry) (name : String)
    (digest : ByteArray) : Bool :=
  lock.any (fun e => (e.name == name) && decide (e.digest = digest))

/-- The lock covers exactly `members`: every member has a lock entry
with a 32-byte digest, and every lock entry's name is a member. -/
def lockCovers (lock : List LockEntry) (members : List String) : Bool :=
  members.all (fun m =>
    lock.any (fun e => (e.name == m) && decide (e.digest.size = 32))) &&
  lock.all (fun e => decide (e.name ∈ members))

/-- No downgrade: absent install, or `candidate ≥ installed`.
Fail-closed when `present` but the version is unreadable. -/
def downgradeCheck (installed : InstalledVersion) (candidate : Semver) : Bool :=
  if !installed.present then true
  else match installed.version with
    | none => false
    | some v => decide (v ≤ candidate)

theorem countOccurrences_append (name : String) (xs ys : List String) :
    countOccurrences name (xs ++ ys) =
      countOccurrences name xs + countOccurrences name ys := by
  induction xs with
  | nil => simp [countOccurrences]
  | cons a xs ih =>
    simp only [List.cons_append, countOccurrences]
    rw [ih]
    split <;> omega

theorem countOccurrences_eq_zero_of_not_mem {name : String} {xs : List String}
    (h : name ∉ xs) : countOccurrences name xs = 0 := by
  induction xs with
  | nil => rfl
  | cons a xs ih =>
    have ha : a ≠ name := by
      intro he
      subst he
      exact h List.mem_cons_self
    have hxs : name ∉ xs := fun hm => h (List.mem_cons_of_mem a hm)
    simp [countOccurrences, ha, ih hxs]

theorem mem_of_countOccurrences_pos {name : String} {xs : List String}
    (h : 0 < countOccurrences name xs) : name ∈ xs := by
  refine Classical.byContradiction fun hmem => ?_
  have hz := countOccurrences_eq_zero_of_not_mem hmem
  omega

theorem exactlyOne_sound {assets : List String} {name : String}
    (h : exactlyOneAsset assets name = true) :
    name ∈ assets ∧ countOccurrences name assets = 1 := by
  simp only [exactlyOneAsset, decide_eq_true_eq] at h
  exact ⟨mem_of_countOccurrences_pos (by omega), h⟩

/-- Exactly one occurrence over a decomposition: no further occurrence
of `name` sits on either side of the singled-out one. -/
theorem exactlyOne_unique {assets : List String} {name : String}
    {xs ys : List String} (h : exactlyOneAsset assets name = true)
    (hd : assets = xs ++ name :: ys) :
    countOccurrences name xs = 0 ∧ countOccurrences name ys = 0 := by
  simp only [exactlyOneAsset, decide_eq_true_eq] at h
  rw [hd, countOccurrences_append] at h
  have hcons : countOccurrences name (name :: ys) =
      1 + countOccurrences name ys := by
    simp [countOccurrences]
  rw [hcons] at h
  exact ⟨by omega, by omega⟩

theorem lockCovers_sound {lock : List LockEntry} {members : List String}
    (h : lockCovers lock members = true) :
    ∀ m ∈ members, ∃ e ∈ lock, e.name = m ∧ e.digest.size = 32 := by
  intro m hm
  simp only [lockCovers, Bool.and_eq_true, List.all_eq_true, List.any_eq_true,
    decide_eq_true_eq] at h
  obtain ⟨e, he, hname, hsize⟩ := h.1 m hm
  exact ⟨e, he, by simpa using hname, hsize⟩

theorem lockCovers_names_subset {lock : List LockEntry} {members : List String}
    (h : lockCovers lock members = true) :
    ∀ e ∈ lock, e.name ∈ members := by
  intro e he
  simp only [lockCovers, Bool.and_eq_true, List.all_eq_true,
    decide_eq_true_eq] at h
  exact h.2 e he

theorem downgradeCheck_sound {installed : InstalledVersion} {candidate : Semver}
    (h : downgradeCheck installed candidate = true) :
    installed.present = false ∨
      ∃ v, installed.version = some v ∧ v ≤ candidate := by
  cases hpres : installed.present with
  | false => exact Or.inl rfl
  | true =>
    right
    cases hver : installed.version with
    | none => simp [downgradeCheck, hpres, hver] at h
    | some v =>
      simp [downgradeCheck, hpres, hver] at h
      exact ⟨v, rfl, by simpa using h⟩

theorem sh_prefix_implies_https {url : String}
    (h : urlPrefixOk url = true) :
    url.startsWith releaseBase = true := by
  simp only [urlPrefixOk, Bool.and_eq_true] at h
  exact h.1

/-- First failing installer gate (module-docstring precedence). -/
inductive RejectReason where
  | urlNotPinned | duplicateAsset | lockMismatch | downgrade | oversize
  | digestMalformed | signatureInvalid
deriving DecidableEq, Repr

inductive InstallDecision where
  | proceed
  | reject (reason : RejectReason)
deriving DecidableEq, Repr

/-- The single installer admission predicate (conjunction of gates). -/
def admitInstall (r : InstallRequest) : Bool :=
  urlPinned r.fetch.url r.manifest.tag r.assetName &&
  exactlyOneAsset r.manifest.assetNames r.assetName &&
  r.manifest.signatureValid &&
  lockCovers r.lock r.members &&
  lockDigestMatches r.lock r.assetName r.fetch.digest &&
  decide (r.fetch.size ≤ r.maxSize) &&
  decide (r.fetch.digest.size = 32) &&
  downgradeCheck r.installed r.candidate

/-- Decision procedure with the documented reject precedence. -/
def decideInstall (r : InstallRequest) : InstallDecision :=
  if !urlPinned r.fetch.url r.manifest.tag r.assetName then .reject .urlNotPinned
  else if !exactlyOneAsset r.manifest.assetNames r.assetName then .reject .duplicateAsset
  else if !r.manifest.signatureValid then .reject .signatureInvalid
  else if !lockCovers r.lock r.members ||
      !lockDigestMatches r.lock r.assetName r.fetch.digest then .reject .lockMismatch
  else if !decide (r.fetch.digest.size = 32) then .reject .digestMalformed
  else if !decide (r.fetch.size ≤ r.maxSize) then .reject .oversize
  else if !downgradeCheck r.installed r.candidate then .reject .downgrade
  else .proceed

theorem admit_requires_exact_url {r : InstallRequest}
    (h : admitInstall r = true) :
    urlPinned r.fetch.url r.manifest.tag r.assetName = true := by
  simp only [admitInstall, Bool.and_eq_true] at h
  exact h.1.1.1.1.1.1.1

theorem admit_no_downgrade {r : InstallRequest}
    (h : admitInstall r = true) :
    r.installed.present = false ∨
      ∃ v, r.installed.version = some v ∧ v ≤ r.candidate := by
  simp only [admitInstall, Bool.and_eq_true] at h
  exact downgradeCheck_sound h.2

theorem admit_signatureValid {r : InstallRequest}
    (h : admitInstall r = true) : r.manifest.signatureValid = true := by
  simp only [admitInstall, Bool.and_eq_true] at h
  exact h.1.1.1.1.1.2

theorem admit_digest_size {r : InstallRequest}
    (h : admitInstall r = true) : r.fetch.digest.size = 32 := by
  simp only [admitInstall, Bool.and_eq_true, decide_eq_true_eq] at h
  exact h.1.2

theorem decideInstall_proceed_iff_admit {r : InstallRequest} :
    decideInstall r = .proceed ↔ admitInstall r = true := by
  constructor
  · intro h
    simp_all [decideInstall, admitInstall]
    split at h <;> (try simp at h)
    split at h <;> (try simp at h)
    split at h <;> (try simp at h)
    split at h <;> (try simp at h)
    split at h <;> (try simp at h)
    split at h <;> (try simp at h)
    simp_all
  · intro h
    simp_all [decideInstall, admitInstall]

theorem urlPinned_examples :
    urlPinned (pinnedUrl "v1.2.3" "rc.tar.gz") "v1.2.3" "rc.tar.gz" = true ∧
    urlPinned (pinnedUrl "v9.9.9" "rc.tar.gz") "v1.2.3" "rc.tar.gz" = false ∧
    urlPinned "https://example.com/rc.tar.gz" "v1.2.3" "rc.tar.gz" = false := by
  decide

end Rc.InstallerAdmission
