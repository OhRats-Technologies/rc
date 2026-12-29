import Rc.FFI
import Rc.Effects

/-!
Pure capability negotiation for the Lean-native RC runtime. Replaces the
three divergent implementations this branch inherits (`pkg/mesh/capability.go`,
the mesh-policy component, kernel host): a `Requirement` (local) negotiated
against a remote `Advertisement` yields a `Negotiated`, or `none`. Version =
max of the version intersection; features = supported ∩ advertised.

CRITICAL: `Negotiated` has exactly three fields (`id`, `version`, `features`)
— no principal, authority, grant, or peer field (`advertisement_not_authority`).
A peer announcement is a signed, expiring description, never authority
(`AGENTS.md`): negotiation selects a version and features only; the Node
still verifies RC Lock and the operation permit separately.

`negotiate` is validation-free and total; callers gate on `validVersions`,
`validFeatures`, `validRequirement` first (Go: `Validate()` before `Negotiate`).
All theorems below hold unconditionally.

Theorems: `negotiated_version_mem_both`, `negotiated_features_subset`,
`required_satisfied`, `negotiate_none_iff` (both directions),
`negotiate_symmetric_versions` (via `bestVersion_comm`),
`advertisement_not_authority`, `negotiated_subset_both_sides`, and validation
soundness (`validVersions_sound`, `validFeatures_sound`, `validFeatureToken_sound`,
`validAdvertisement_sound`, `validRequirement_sound`, plus `Nodup` extracts).

Axioms: `#print axioms` on every theorem (Lean v4.36.0) reports only subsets
of `propext`, `Quot.sound`, `Classical.choice`; no `Rc.FFI` axioms (no crypto
here) and no new axioms.

TODO proofs: none — every named obligation above is proved.
TODO integration: `id` token validation (Go ≤128, a–z, 0–9, dot, underscore,
hyphen, slash, alphanumeric ends); canonicalising sort/dedup constructors;
feature-token length ≤64; `uint32` version bound — admission/wire layer only.
-/

namespace Rc.CapabilityNegotiation

/-- A peer's signed, expiring announcement of one capability. -/
structure Advertisement where
  id : String
  versions : List Nat
  features : List String
deriving DecidableEq, Repr

/-- Local side: `supported` features usable, `required ⊆ supported` if valid. -/
structure Requirement where
  id : String
  versions : List Nat
  supported : List String
  required : List String
deriving DecidableEq, Repr

/-- Result: NO principal/authority field by type. See `advertisement_not_authority`. -/
structure Negotiated where
  id : String
  version : Nat
  features : List String
deriving DecidableEq, Repr

/-- Version intersection, filtered from the left list. -/
def commonVersions (a b : List Nat) : List Nat := a.filter fun v => b.contains v

/-- Feature intersection, filtered from the supported list. -/
def commonFeatures (supported advertised : List String) : List String :=
  supported.filter fun f => advertised.contains f

/-- Greatest common version, if any. -/
def bestVersion (a b : List Nat) : Option Nat := (commonVersions a b).max?

theorem mem_commonVersions {v : Nat} {a b : List Nat} :
    v ∈ commonVersions a b ↔ v ∈ a ∧ v ∈ b := by simp [commonVersions]

theorem mem_commonFeatures {f : String} {s a : List String} :
    f ∈ commonFeatures s a ↔ f ∈ s ∧ f ∈ a := by simp [commonFeatures]

/-- Max of the version intersection commutes with argument order. -/
theorem bestVersion_comm (a b : List Nat) : bestVersion a b = bestVersion b a := by
  have hmem : ∀ v : Nat, v ∈ commonVersions a b ↔ v ∈ commonVersions b a := by
    intro v; rw [mem_commonVersions, mem_commonVersions]; exact and_comm
  unfold bestVersion
  cases h1 : (commonVersions a b).max? with
  | none =>
      have hnil : commonVersions a b = [] := List.max?_eq_none_iff.mp h1
      have hnil2 : commonVersions b a = [] := by
        cases hb : commonVersions b a with
        | nil => rfl
        | cons x xs =>
            exfalso
            have hx : x ∈ commonVersions a b := (hmem x).mpr (by simp [hb])
            rw [hnil] at hx; simp at hx
      exact (List.max?_eq_none_iff.mpr hnil2).symm
  | some v =>
      exact (List.max?_eq_some_iff.mpr ⟨(hmem v).mp (List.max?_mem h1),
        fun x hx => (List.max?_eq_some_iff.mp h1).2 x ((hmem x).mpr hx)⟩).symm

/-- Feature-token charset: `[a-z0-9-]`. -/
def validFeatureChar (c : Char) : Bool :=
  ('a' ≤ c && c ≤ 'z') || ('0' ≤ c && c ≤ '9') || c == '-'

theorem validFeatureChar_iff (c : Char) :
    validFeatureChar c = true ↔
      ('a' ≤ c ∧ c ≤ 'z') ∨ ('0' ≤ c ∧ c ≤ '9') ∨ c = '-' := by
  simp [validFeatureChar, or_assoc]

/-- A feature token: nonempty, every character in `[a-z0-9-]`. -/
def validFeatureToken (f : String) : Bool := !f.isEmpty && f.toList.all validFeatureChar

theorem validFeatureToken_sound {f : String} (h : validFeatureToken f = true) :
    f ≠ "" ∧ ∀ c ∈ f.toList, validFeatureChar c = true := by
  simp [validFeatureToken, List.all_eq_true] at h; exact h

/-- Versions: strictly sorted (hence unique), ≤16 entries, all nonzero. -/
def validVersions (xs : List Nat) : Bool :=
  decide (List.Pairwise (· < ·) xs ∧ xs.length ≤ 16 ∧ xs.length ≠ 0 ∧ ∀ v ∈ xs, v ≠ 0)

theorem validVersions_sound {xs : List Nat} (h : validVersions xs = true) :
    List.Pairwise (· < ·) xs ∧ xs.length ≤ 16 ∧ xs.length ≠ 0 ∧ ∀ v ∈ xs, v ≠ 0 := by
  simpa [validVersions] using h

theorem validVersions_nodup {xs : List Nat} (h : validVersions xs = true) : xs.Nodup :=
  (validVersions_sound h).1.imp (fun hh heq => by subst heq; exact Std.lt_irrefl hh)

/-- Features: strictly sorted (hence unique), ≤32 entries, valid tokens. -/
def validFeatures (xs : List String) : Bool :=
  decide (List.Pairwise (· < ·) xs ∧ xs.length ≤ 32 ∧ ∀ f ∈ xs, validFeatureToken f = true)

theorem validFeatures_sound {xs : List String} (h : validFeatures xs = true) :
    List.Pairwise (· < ·) xs ∧ xs.length ≤ 32 ∧ ∀ f ∈ xs, validFeatureToken f = true := by
  simpa [validFeatures] using h

theorem validFeatures_nodup {xs : List String} (h : validFeatures xs = true) : xs.Nodup :=
  (validFeatures_sound h).1.imp (fun hh heq => by subst heq; exact Std.lt_irrefl hh)

theorem validFeatures_token {xs : List String} (h : validFeatures xs = true) {f : String}
    (hf : f ∈ xs) : f ≠ "" ∧ ∀ c ∈ f.toList, validFeatureChar c = true :=
  validFeatureToken_sound ((validFeatures_sound h).2.2 f hf)

/-- Decidable subset test for feature lists. -/
def subsetB (xs ys : List String) : Bool := xs.all fun f => ys.contains f

theorem subsetB_iff {xs ys : List String} : subsetB xs ys = true ↔ xs ⊆ ys := by
  simp only [subsetB, List.all_eq_true, List.contains_iff_mem]
  exact ⟨fun h f hf => h f hf, fun h f hf => h hf⟩

/-- Advertisement validation: versions and features. -/
def validAdvertisement (adv : Advertisement) : Bool :=
  validVersions adv.versions && validFeatures adv.features

theorem validAdvertisement_sound {adv : Advertisement} (h : validAdvertisement adv = true) :
    validVersions adv.versions = true ∧ validFeatures adv.features = true := by
  simpa [validAdvertisement] using h

/-- Requirement validation: versions, supported, required, `required ⊆ supported`. -/
def validRequirement (req : Requirement) : Bool :=
  validVersions req.versions && validFeatures req.supported &&
    validFeatures req.required && subsetB req.required req.supported

theorem validRequirement_sound {req : Requirement} (h : validRequirement req = true) :
    validVersions req.versions = true ∧ validFeatures req.supported = true ∧
      validFeatures req.required = true ∧ req.required ⊆ req.supported := by
  simp only [validRequirement, Bool.and_eq_true] at h
  exact ⟨h.1.1.1, h.1.1.2, h.1.2, subsetB_iff.mp h.2⟩

/-- All required features are present in the negotiated intersection. -/
def requiredMet (req : Requirement) (adv : Advertisement) : Bool :=
  subsetB req.required (commonFeatures req.supported adv.features)

theorem requiredMet_iff {req : Requirement} {adv : Advertisement} :
    requiredMet req adv = true ↔ req.required ⊆ commonFeatures req.supported adv.features :=
  subsetB_iff

/-- Pure negotiation. Total and validation-free: callers gate on
`validAdvertisement` / `validRequirement` first. Failure is exactly id
mismatch, empty version intersection, or a missing required feature. -/
def negotiate (req : Requirement) (adv : Advertisement) : Option Negotiated :=
  if req.id = adv.id then
    match bestVersion req.versions adv.versions with
    | none => none
    | some v =>
        if requiredMet req adv then
          some ⟨req.id, v, commonFeatures req.supported adv.features⟩
        else none
  else none

theorem negotiate_eq_some_iff {req : Requirement} {adv : Advertisement} {n : Negotiated} :
    negotiate req adv = some n ↔
      req.id = adv.id ∧ ∃ v, bestVersion req.versions adv.versions = some v ∧
        requiredMet req adv = true ∧
        n = ⟨req.id, v, commonFeatures req.supported adv.features⟩ := by
  constructor
  · intro h
    by_cases hid : req.id = adv.id
    · cases hb : bestVersion req.versions adv.versions with
      | none => simp [negotiate, hid, hb] at h
      | some v =>
          by_cases hreq : requiredMet req adv = true
          · simp [negotiate, hid, hb, hreq] at h
            exact ⟨hid, v, rfl, hreq, by rw [hid]; exact h.symm⟩
          · simp [negotiate, hid, hb, hreq] at h
    · simp [negotiate, hid] at h
  · rintro ⟨hid, v, hb, hreq, rfl⟩
    simp [negotiate, hid, hb, hreq]

theorem negotiated_version_mem_both {req : Requirement} {adv : Advertisement} {n : Negotiated}
    (h : negotiate req adv = some n) :
    n.version ∈ req.versions ∧ n.version ∈ adv.versions := by
  obtain ⟨-, v, hb, -, rfl⟩ := negotiate_eq_some_iff.mp h
  have hv : v ∈ commonVersions req.versions adv.versions :=
    List.max?_mem (show (commonVersions req.versions adv.versions).max? = some v from hb)
  exact mem_commonVersions.mp hv

theorem negotiated_features_subset {req : Requirement} {adv : Advertisement} {n : Negotiated}
    (h : negotiate req adv = some n) :
    n.features ⊆ req.supported ∧ n.features ⊆ adv.features := by
  obtain ⟨-, -, -, -, rfl⟩ := negotiate_eq_some_iff.mp h
  exact ⟨fun f hf => (mem_commonFeatures.mp hf).1, fun f hf => (mem_commonFeatures.mp hf).2⟩

theorem required_satisfied {req : Requirement} {adv : Advertisement} {n : Negotiated}
    (h : negotiate req adv = some n) : req.required ⊆ n.features := by
  obtain ⟨-, -, -, hreq, rfl⟩ := negotiate_eq_some_iff.mp h
  exact requiredMet_iff.mp hreq

theorem negotiated_subset_both_sides {req : Requirement} {adv : Advertisement} {n : Negotiated}
    (h : negotiate req adv = some n) :
    n.version ∈ req.versions ∧ n.version ∈ adv.versions ∧
      n.features ⊆ req.supported ∧ n.features ⊆ adv.features :=
  ⟨(negotiated_version_mem_both h).1, (negotiated_version_mem_both h).2,
    (negotiated_features_subset h).1, (negotiated_features_subset h).2⟩

theorem negotiate_none_iff {req : Requirement} {adv : Advertisement} :
    negotiate req adv = none ↔
      req.id ≠ adv.id ∨ commonVersions req.versions adv.versions = [] ∨
        ¬ req.required ⊆ commonFeatures req.supported adv.features := by
  constructor
  · intro h
    by_cases hid : req.id = adv.id
    · cases hb : bestVersion req.versions adv.versions with
      | none =>
          refine Or.inr (Or.inl ?_)
          have hb' : (commonVersions req.versions adv.versions).max? = none := hb
          exact List.max?_eq_none_iff.mp hb'
      | some v =>
          by_cases hreq : requiredMet req adv = true
          · exfalso
            have hsome : negotiate req adv =
                some ⟨req.id, v, commonFeatures req.supported adv.features⟩ :=
              negotiate_eq_some_iff.mpr ⟨hid, v, hb, hreq, rfl⟩
            rw [hsome] at h; simp at h
          · exact Or.inr (Or.inr (fun hsub => hreq (requiredMet_iff.mpr hsub)))
    · exact Or.inl hid
  · rintro (hid | hcommon | hreqsub)
    · simp [negotiate, hid]
    · have hb : bestVersion req.versions adv.versions = none :=
        List.max?_eq_none_iff.mpr hcommon
      by_cases hid : req.id = adv.id <;> simp [negotiate, hid, hb]
    · have hreq : requiredMet req adv ≠ true := fun hr => hreqsub (requiredMet_iff.mp hr)
      by_cases hid : req.id = adv.id <;> cases hb : bestVersion req.versions adv.versions <;>
        simp [negotiate, hid, hb, hreq]

/-- The negotiated version is the max common version in either order. -/
theorem negotiate_symmetric_versions {req : Requirement} {adv : Advertisement} {n : Negotiated}
    (h : negotiate req adv = some n) :
    bestVersion adv.versions req.versions = some n.version := by
  obtain ⟨-, v, hb, -, rfl⟩ := negotiate_eq_some_iff.mp h
  show bestVersion adv.versions req.versions = some v
  rw [bestVersion_comm]; exact hb

/-- Type-level absence of authority: every `Negotiated` is exactly an
`id`, a `version`, and a `features` list — no authority component exists. -/
theorem advertisement_not_authority (n : Negotiated) :
    ∃ id version features, n = ⟨id, version, features⟩ :=
  ⟨n.id, n.version, n.features, by cases n; rfl⟩

end Rc.CapabilityNegotiation
