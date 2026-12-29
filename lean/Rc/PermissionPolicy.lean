import Rc.FFI
import Rc.Effects

/-!
# Permission policy over shim-fetched stat snapshots

Pure decision core porting the deleted strict Windows validator and unix
validator: decision/proofs here, stat fetching in the native shim.

Shim obligations (NOT proved here): unix — open `O_NOFOLLOW|O_CLOEXEC`,
`fstat` the open fd (never path-`stat` after open: TOCTOU symlink swap),
fill `StatSnap` from that one `fstat`; the same opened file is then used
for I/O. Windows — no-follow/reparse-safe open, read the security
descriptor from that handle, enumerate **all** DACL ACEs into
`WinSnap.aces` (fixing the old ACE0-only bug); `daclProtected` is
`SE_DACL_PROTECTED` read back. Snapshot/judgment atomicity is the shim's.

Unix read = write: `unixValidForRead`/`unixValidForWrite` are the same
predicate; access mode is the shim's open flag (`O_RDONLY` vs
`O_WRONLY|O_RDWR`), not a different judgment (`unixValidForRead_eq_write`).

TODO proofs: completeness (only soundness projections proved);
`maskWithinGeneric` subset spelling vs Go `mask &^ GENERIC_ALL == 0` for
32-bit masks (`Nat` has no complement); windows segment split on `\`
only (mixed `/` relies on `absolutePathOk` rejecting `C:/…`); full
`absolutePathOk` soundness characterization.
-/

namespace Rc.PermissionPolicy

/-! ## Snapshot types (shim-filled, Lean-judged) -/

/-- Unix snapshot from one `fstat` of the opened (no-follow) fd; only
mode bits `0o77` are judged. `isReparse` unused on unix (shared type). -/
structure StatSnap where
  mode : Nat
  uid : Nat
  isSymlink : Bool
  isDir : Bool
  isFile : Bool
  nlink : Nat
  isReparse : Bool
deriving DecidableEq, Repr

/-- One DACL access-control entry, as enumerated by the shim. -/
structure Ace where
  sid : String
  mask : Nat
  inherited : Bool
  allow : Bool
deriving DecidableEq, Repr

/-- Windows snapshot read back from the opened handle's descriptor;
`daclProtected` is `SE_DACL_PROTECTED` (name avoids the keyword). -/
structure WinSnap where
  ownerSid : String
  isSymlink : Bool
  isReparse : Bool
  daclProtected : Bool
  aces : List Ace
deriving DecidableEq, Repr

/-- Target OS for path-shape judgments. -/
inductive PathOs where
  | unix
  | windows
deriving DecidableEq, Repr

/-! ## Unix validity -/

/-- Hard-link condition: when required, regular files have `nlink = 1`
(directories exempt; their link count is structurally ≥ 2). -/
def hardlinkOk (snap : StatSnap) (requireHardlinkFree : Bool) : Bool :=
  !requireHardlinkFree || !snap.isFile || decide (snap.nlink = 1)

/-- Private-valid iff not a symlink, file-or-dir, no group/other bits,
owned by `expectedUid`, and `hardlinkOk`. -/
def unixValidPrivate (snap : StatSnap) (expectedUid : Nat)
    (requireHardlinkFree : Bool) : Bool :=
  !snap.isSymlink && (snap.isFile || snap.isDir) &&
  decide (snap.mode &&& 0o77 = 0) && decide (snap.uid = expectedUid) &&
  hardlinkOk snap requireHardlinkFree

/-- Read uses the identical predicate as write (module docstring). -/
def unixValidForRead (snap : StatSnap) (expectedUid : Nat)
    (requireHardlinkFree : Bool) : Bool :=
  unixValidPrivate snap expectedUid requireHardlinkFree

/-- Write uses the identical predicate as read. -/
def unixValidForWrite (snap : StatSnap) (expectedUid : Nat)
    (requireHardlinkFree : Bool) : Bool :=
  unixValidPrivate snap expectedUid requireHardlinkFree

theorem unixValidForRead_eq_write (snap : StatSnap) (expectedUid : Nat)
    (requireHardlinkFree : Bool) :
    unixValidForRead snap expectedUid requireHardlinkFree =
      unixValidForWrite snap expectedUid requireHardlinkFree := rfl

theorem unixValid_no_group_other {snap : StatSnap} {expectedUid : Nat} {requireHardlinkFree : Bool}
    (h : unixValidPrivate snap expectedUid requireHardlinkFree = true) :
    snap.mode &&& 0o77 = 0 := by
  simp only [unixValidPrivate, Bool.and_eq_true, decide_eq_true_eq,
    Bool.not_eq_true'] at h
  exact h.1.1.2

theorem unixValid_not_symlink {snap : StatSnap} {expectedUid : Nat} {requireHardlinkFree : Bool}
    (h : unixValidPrivate snap expectedUid requireHardlinkFree = true) :
    snap.isSymlink = false := by
  simp only [unixValidPrivate, Bool.and_eq_true, decide_eq_true_eq,
    Bool.not_eq_true'] at h
  exact h.1.1.1.1

theorem unixValid_requires_owner_match {snap : StatSnap} {expectedUid : Nat} {requireHardlinkFree : Bool}
    (h : unixValidPrivate snap expectedUid requireHardlinkFree = true) :
    snap.uid = expectedUid := by
  simp only [unixValidPrivate, Bool.and_eq_true, decide_eq_true_eq,
    Bool.not_eq_true'] at h
  exact h.1.2

theorem unixValid_hardlink_free_when_required {snap : StatSnap} {expectedUid : Nat}
    {requireHardlinkFree : Bool}
    (h : unixValidPrivate snap expectedUid requireHardlinkFree = true)
    (hreq : requireHardlinkFree = true) (hfile : snap.isFile = true) :
    snap.nlink = 1 := by
  simp only [unixValidPrivate, Bool.and_eq_true] at h
  have hh : hardlinkOk snap requireHardlinkFree = true := h.2
  simp [hardlinkOk, hreq, hfile] at hh
  exact hh

/-! ## Windows validity -/

/-- `GENERIC_ALL` bits (generic read/write/execute union, `0x1FFFFF`). -/
def GENERIC_MASK : Nat := 0x1FFFFF

/-- Subset spelling of `mask &&& ~GENERIC_MASK = 0` (no `Nat` complement). -/
def maskWithinGeneric (mask : Nat) : Bool :=
  decide (mask &&& GENERIC_MASK = mask)

theorem maskWithinGeneric_iff_subset {mask : Nat} :
    maskWithinGeneric mask = true ↔ mask &&& GENERIC_MASK = mask := by
  simp [maskWithinGeneric]

/-- The single strict ACE: allows exactly `sid`, generic-only mask, not inherited. -/
def strictAceOk (ace : Ace) (sid : String) : Bool :=
  ace.allow && decide (ace.sid = sid) && maskWithinGeneric ace.mask &&
  !ace.inherited

/-- Strict-private-valid: not symlink/reparse, DACL protected, owner is
`currentUserSid`, and **exactly one** ACE satisfying `strictAceOk`. -/
def windowsValidPrivate (snap : WinSnap) (currentUserSid : String) : Bool :=
  !snap.isSymlink && !snap.isReparse && snap.daclProtected &&
  decide (snap.ownerSid = currentUserSid) &&
  (match snap.aces with
   | [ace] => strictAceOk ace currentUserSid
   | _ => false)

/-- Lenient ACE for migration: allows exactly `sid` (mask/inherited free). -/
def lenientAceOk (ace : Ace) (sid : String) : Bool :=
  ace.allow && decide (ace.sid = sid)

/-- Migration gate: strict's symlink/reparse/protected/owner checks, but
any positive number of ACEs provided **every** ACE allows only
`currentUserSid`. Grandfathers DACLs while tightening to strict. -/
def windowsValidLenient (snap : WinSnap) (currentUserSid : String) : Bool :=
  !snap.isSymlink && !snap.isReparse && snap.daclProtected &&
  decide (snap.ownerSid = currentUserSid) &&
  decide (0 < snap.aces.length) &&
  snap.aces.all (fun ace => lenientAceOk ace currentUserSid)

theorem winValid_requires_owner_match {snap : WinSnap} {sid : String}
    (h : windowsValidPrivate snap sid = true) : snap.ownerSid = sid := by
  simp only [windowsValidPrivate, Bool.and_eq_true, decide_eq_true_eq,
    Bool.not_eq_true'] at h
  exact h.1.2

theorem winValid_single_ace {snap : WinSnap} {sid : String}
    (h : windowsValidPrivate snap sid = true) :
    ∃ ace : Ace, snap.aces = [ace] ∧ snap.aces.length = 1 ∧
      snap.aces.head? = some ace ∧ ace.allow = true ∧ ace.sid = sid ∧
      maskWithinGeneric ace.mask = true ∧ ace.inherited = false := by
  simp only [windowsValidPrivate, Bool.and_eq_true, decide_eq_true_eq,
    Bool.not_eq_true'] at h
  have hmatch : (match snap.aces with
      | [ace] => strictAceOk ace sid
      | _ => false) = true := h.2
  cases haces : snap.aces with
  | nil =>
      rw [haces] at hmatch
      simp at hmatch
  | cons a rest =>
      cases rest with
      | nil =>
          rw [haces] at hmatch
          have hstrict : strictAceOk a sid = true := hmatch
          simp only [strictAceOk, Bool.and_eq_true, decide_eq_true_eq,
            Bool.not_eq_true'] at hstrict
          exact ⟨a, rfl, by simp, by simp,
            hstrict.1.1.1, hstrict.1.1.2, hstrict.1.2, hstrict.2⟩
      | cons b rest' =>
          rw [haces] at hmatch
          simp at hmatch

theorem winValid_mask_subset {snap : WinSnap} {sid : String}
    (h : windowsValidPrivate snap sid = true) :
    ∃ ace : Ace, snap.aces = [ace] ∧ ace.mask &&& GENERIC_MASK = ace.mask := by
  obtain ⟨ace, hac, -, -, -, -, hmask, -⟩ := winValid_single_ace h
  exact ⟨ace, hac, maskWithinGeneric_iff_subset.mp hmask⟩

/-- Strict implies lenient: the one strict ACE allows only `sid`. -/
theorem winStrict_implies_lenient {snap : WinSnap} {sid : String}
    (h : windowsValidPrivate snap sid = true) :
    windowsValidLenient snap sid = true := by
  obtain ⟨ace, hac, -, -, hallow, hasid, -, -⟩ := winValid_single_ace h
  simp only [windowsValidPrivate, Bool.and_eq_true, decide_eq_true_eq,
    Bool.not_eq_true'] at h
  simp [windowsValidLenient, lenientAceOk, hac, h.1.1.1.1, h.1.1.1.2,
    h.1.1.2, h.1.2, hallow, hasid]

/-! ## Path shape policy -/

/-- Fold step of `splitOnChar` (segments and chars both reversed). -/
def splitStep (sep : Char) (acc : List (List Char)) (c : Char) :
    List (List Char) :=
  if c = sep then [] :: acc
  else match acc with
    | [] => [[c]]
    | seg :: rest => (c :: seg) :: rest

/-- Kernel-reducible char split (unlike `String.splitOn` under `decide`). -/
def splitOnChar (sep : Char) (s : String) : List String :=
  (s.toList.foldl (splitStep sep) [[]]).reverse.map
    (fun seg => String.ofList seg.reverse)

/-- Segments for the OS: `/`-separated unix, `\`-separated windows. -/
def pathSegments (path : String) (os : PathOs) : List String :=
  match os with
  | .unix => splitOnChar '/' path
  | .windows => splitOnChar '\\' path

/-- No `..` segment (`a..b` fine, `a/../b` not). -/
def noDotDotSegment (path : String) (os : PathOs) : Bool :=
  (pathSegments path os).all (fun seg => decide (seg ≠ ".."))

theorem noDotDotSegment_sound {path : String} {os : PathOs}
    (h : noDotDotSegment path os = true) :
    ∀ seg ∈ pathSegments path os, seg ≠ ".." := by
  simp [noDotDotSegment] at h
  exact h

/-- ASCII drive letter for windows paths. -/
def isDriveLetter (c : Char) : Bool :=
  decide ((65 ≤ c.toNat ∧ c.toNat ≤ 90) ∨ (97 ≤ c.toNat ∧ c.toNat ≤ 122))

/-- Absolute shape: unix starts `/`; windows is `<letter>:\…` (char 0
letter, char 1 `:`, char 2 `\`). Drive-relative, root-relative, UNC rejected. -/
def absolutePathOk (path : String) (os : PathOs) : Bool :=
  match os with
  | .unix =>
      match path.toList with
      | '/' :: _ => true
      | _ => false
  | .windows =>
      match path.toList with
      | c :: ':' :: '\\' :: _ => isDriveLetter c
      | _ => false

/-- Full path policy: absolute for the OS and no `..` segment. -/
def pathPolicy (path : String) (os : PathOs) : Bool :=
  absolutePathOk path os && noDotDotSegment path os

theorem pathPolicy_absolute {path : String} {os : PathOs}
    (h : pathPolicy path os = true) : absolutePathOk path os = true := by
  simp [pathPolicy] at h
  exact h.1

theorem pathPolicy_noDotDot {path : String} {os : PathOs}
    (h : pathPolicy path os = true) : noDotDotSegment path os = true := by
  simp [pathPolicy] at h
  exact h.2

example : absolutePathOk "/etc/rc" .unix = true := rfl
example : absolutePathOk "C:\\Users\\rc" .windows = true := rfl
example : absolutePathOk "C:rel" .windows = false := rfl
example : noDotDotSegment "a/b/../c" .unix = false := by decide
example : noDotDotSegment "C:\\a\\..\\b" .windows = false := by decide
example : pathPolicy "/a/b" .unix = true := by decide

end Rc.PermissionPolicy
