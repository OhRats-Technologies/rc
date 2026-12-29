import Rc.FFI
import Rc.Effects

/-!
# Durable-store CAS transition core (`Rc.StorageCas`)

Formalizes the revision-checked commit semantics of the WIT
durable-store interface (`bucket` + `put`/`delete` + incrementing
revision) as a total pure transition. The Go implementation's
accidental safety (SQLite `BUSY_SNAPSHOT` surfacing as a retryable
error if two writers raced) is made explicit here: `commit` succeeds
iff the caller's `expectedRev` equals the current revision, and
otherwise returns the current revision as the conflict payload
without producing a new state. Two concurrent commits against the
same expected revision therefore cannot both succeed — the second
one deterministically conflicts, with no database-busy ambiguity.

Boundary encoding (opaque tokens): the native shim's store carries
`ByteArray` keys and values (`Rc.Effect.storePut`). Core `ByteArray`
does have `DecidableEq` (and even `Ord`), but this module deliberately
keeps the *mandated* pure-core row type
`entries : List ((String × String) × String)`: bucket, key, and value
are opaque `String` tokens here, and the shim must encode `ByteArray`
bucket/key/value injectively (e.g. hex) before entering the core and
decode on exit. Equality and ordering in the core are those of the
encoding; injectivity of the encoding is a shim obligation, not
proved here. Values are `String` (not `ByteArray`) for the same
reason: every proof below is about keys, revisions, and change
order, never about value bytes.

State shape: `entries` is an association list, **newest first**.
`put` conses a new entry, so `get` (lookup from the head) returns
the newest write — last-wins falls out of list order. `del` filters
out every entry for the key (tombstone-free, since the core state is
the full association list; a disk-backed shim may store tombstones
instead). Shadowed entries accumulate until deleted or compacted by
the shim — a space TODO at the boundary, not a correctness issue.

TODO proofs:
- Sortedness of `scan` output: `List.mergeSort` is used to sort by
  key, but "output is sorted" needs a merge-sort sortedness lemma
  (permutation + sortedness induction). The scan theorems below
  state only membership properties, which avoid sort-permutation
  pain; sortedness is deferred.
- `scan` deduplication: shadowed entries for a key currently appear
  in `scan` output alongside the live one. A production scan should
  return only live (newest-per-key) entries; that needs a
  dedup/fold lemma over the association list.
- Liveness ("a conflicting caller that retries with the returned
  revision eventually succeeds if nobody else commits") is an
  environment/fairness statement, not a pure-state theorem.
- Durability (fsync before the revision bump is acknowledged) and
  compaction of shadowed entries belong to the native shim.
-/

namespace Rc.StorageCas

/-- A durable-store key: `(bucket, key)`. Opaque at this layer;
see the module docstring for the `ByteArray` boundary encoding. -/
abbrev Key := String × String

/-- One stored row: `(key, value)`. -/
abbrev Entry := Key × String

/-- A commit conflict carries the current revision, so the caller
can retry against fresh state. -/
abbrev Conflict := Nat

/-- Pure durable-store state: the current revision plus the
association list of entries, newest first. -/
structure State where
  rev : Nat
  entries : List Entry
deriving DecidableEq, Repr

/-- One change in a commit batch. -/
inductive Change where
  | put (key : Key) (value : String)
  | del (key : Key)
deriving DecidableEq, Repr

/-- The key a change touches (used by the untouched-key lemmas). -/
def Change.key : Change → Key
  | .put k _ => k
  | .del k => k

/-- Newest-first lookup: the first matching entry wins, which is
what makes `put` (cons) last-wins. -/
def lookupEntry : List Entry → Key → Option String
  | [], _ => none
  | (k, v) :: rest, q => if k = q then some v else lookupEntry rest q

/-- Read the live value for a key, if any. -/
def get (s : State) (k : Key) : Option String :=
  lookupEntry s.entries k

/-- Apply one change. `put` conses (newest first); `del` removes
every entry for the key. Revision is untouched — only `commit`
bumps it. -/
def applyChange (s : State) : Change → State
  | .put k v => { s with entries := (k, v) :: s.entries }
  | .del k => { s with entries := s.entries.filter (fun e => !(decide (e.1 = k))) }

/-- Fold a batch of changes left-to-right (later changes win). -/
def applyChanges (s : State) : List Change → State
  | [] => s
  | c :: cs => applyChanges (applyChange s c) cs

/-- Atomic compare-and-swap commit: succeeds iff `expectedRev` is
the current revision, producing the next revision with the batch
applied; otherwise fails carrying the current revision and produces
no new state. -/
def commit (s : State) (expectedRev : Nat) (changes : List Change) :
    Except Conflict State :=
  if expectedRev = s.rev then
    .ok { rev := s.rev + 1, entries := (applyChanges s changes).entries }
  else
    .error s.rev

/-- Cursor predicate for `scan`: `true` compares every key; a
`some a` cursor keeps only keys strictly greater than `a`. -/
def keyGt : Option String → String → Bool
  | none, _ => true
  | some a, k => decide (a < k)

def scanPred (bucket : String) (afterKey : Option String) (e : Entry) : Bool :=
  decide (e.1.1 = bucket) && keyGt afterKey e.1.2

/-- Scan one bucket after an optional cursor, sorted by key and
bounded by `limit`. Sortedness is stated as a TODO above; the
theorems below cover membership only. -/
def scan (s : State) (bucket : String) (afterKey : Option String) (limit : Nat) :
    List Entry :=
  ((s.entries.filter (scanPred bucket afterKey)).mergeSort
    (fun a b => decide (a.1.2 ≤ b.1.2))).take limit

/-! ## Lookup lemmas -/

theorem lookupEntry_filter_ne_self (entries : List Entry) (k : Key) :
    lookupEntry (entries.filter (fun e => !(decide (e.1 = k)))) k = none := by
  induction entries with
  | nil => rfl
  | cons e rest ih =>
    obtain ⟨⟨b, n⟩, v⟩ := e
    by_cases he : (b, n) = k
    · simp [he, ih]
    · simp [he, lookupEntry, ih]

theorem lookupEntry_filter_ne_of_ne (entries : List Entry) {k q : Key}
    (h : q ≠ k) :
    lookupEntry (entries.filter (fun e => !(decide (e.1 = k)))) q
      = lookupEntry entries q := by
  induction entries with
  | nil => rfl
  | cons e rest ih =>
    obtain ⟨⟨b, n⟩, v⟩ := e
    by_cases hdrop : (b, n) = k
    · have hkq : k ≠ q := fun hh => h hh.symm
      simp [hdrop, hkq, lookupEntry, ih]
    · by_cases hqe : (b, n) = q
      · simp [hqe, h, lookupEntry]
      · simp [hdrop, hqe, lookupEntry, ih]

theorem get_apply_put (s : State) (k : Key) (v : String) :
    get (applyChange s (.put k v)) k = some v := by
  simp [get, applyChange, lookupEntry]

theorem get_apply_put_ne {s : State} {k q : Key} (h : k ≠ q) (v : String) :
    get (applyChange s (.put k v)) q = get s q := by
  simp [get, applyChange, lookupEntry, h]

theorem get_apply_del_self (s : State) (k : Key) :
    get (applyChange s (.del k)) k = none :=
  lookupEntry_filter_ne_self s.entries k

theorem get_apply_del_ne {s : State} {k q : Key} (h : q ≠ k) :
    get (applyChange s (.del k)) q = get s q :=
  lookupEntry_filter_ne_of_ne s.entries h

/-- Fold form of "untouched": if no change in the batch touches
`q`, applying the batch does not change what `get q` returns. -/
theorem get_applyChanges_untouched (s : State) (changes : List Change) (q : Key)
    (h : ∀ c ∈ changes, c.key ≠ q) :
    get (applyChanges s changes) q = get s q := by
  induction changes generalizing s with
  | nil => rfl
  | cons c cs ih =>
    have hc : c.key ≠ q := h c (by simp)
    have hcs : ∀ c' ∈ cs, c'.key ≠ q :=
      fun c' hc' => h c' (List.mem_cons_of_mem _ hc')
    simp only [applyChanges]
    rw [ih (applyChange s c) hcs]
    cases c with
    | put k v => exact get_apply_put_ne hc v
    | del k => exact get_apply_del_ne (Ne.symm hc)

/-! ## Commit theorems -/

/-- A successful commit pins down the resulting state and the
expected revision: this is the rewrite rule every other commit
theorem is proved from. -/
theorem commit_ok_eq {s s' : State} {expectedRev : Nat} {changes : List Change}
    (h : commit s expectedRev changes = .ok s') :
    s' = { rev := s.rev + 1, entries := (applyChanges s changes).entries }
      ∧ expectedRev = s.rev := by
  by_cases he : expectedRev = s.rev
  · have hs' : s' = { rev := s.rev + 1, entries := (applyChanges s changes).entries } := by
      simpa [commit, he] using h.symm
    exact ⟨hs', he⟩
  · simp [commit, he] at h

theorem commit_increments_rev {s s' : State} {expectedRev : Nat}
    {changes : List Change} (h : commit s expectedRev changes = .ok s') :
    s'.rev = s.rev + 1 := by
  obtain ⟨hs', -⟩ := commit_ok_eq h
  have hr := congrArg State.rev hs'
  simpa using hr

/-- Conflict is definitional "no state produced": a commit either
fails with the *current* revision or it does not fail with it. -/
theorem commit_conflict_unchanged {s : State} {expectedRev : Nat}
    {changes : List Change} :
    commit s expectedRev changes = .error s.rev ↔ expectedRev ≠ s.rev := by
  by_cases he : expectedRev = s.rev <;> simp [commit, he]

/-- Predicate form: success is *exactly* revision agreement. -/
theorem commit_isOk_iff {s : State} {expectedRev : Nat} {changes : List Change} :
    (commit s expectedRev changes).isOk ↔ expectedRev = s.rev := by
  by_cases he : expectedRev = s.rev <;> simp [commit, he, Except.isOk, Except.toBool]

/-- The conflict payload is the current revision, and the expected
revision genuinely disagreed — callers can retry with `r`. -/
theorem commit_error_rev {s : State} {expectedRev : Nat} {changes : List Change}
    {r : Conflict} (h : commit s expectedRev changes = .error r) :
    r = s.rev ∧ expectedRev ≠ s.rev := by
  by_cases he : expectedRev = s.rev
  · simp [commit, he] at h
  · have hr : s.rev = r := by simpa [commit, he] using h
    exact ⟨hr.symm, he⟩

theorem get_after_put {s : State} {expectedRev : Nat} (h : expectedRev = s.rev)
    (k : Key) (v : String) :
    ∃ s', commit s expectedRev [.put k v] = .ok s' ∧ get s' k = some v := by
  refine ⟨{ rev := s.rev + 1, entries := (applyChanges s [.put k v]).entries },
    ?_, ?_⟩
  · simp [commit, h]
  · simp [get, applyChanges, applyChange, lookupEntry]

theorem get_after_commit_untouched {s s' : State} {expectedRev : Nat}
    {changes : List Change} {q : Key}
    (hc : commit s expectedRev changes = .ok s')
    (h : ∀ c ∈ changes, c.key ≠ q) :
    get s' q = get s q := by
  obtain ⟨hs', -⟩ := commit_ok_eq hc
  rw [hs']
  exact get_applyChanges_untouched s changes q h

/-! ## Scan theorems -/

theorem scanPred_of_mem_scan {s : State} {bucket : String}
    {afterKey : Option String} {limit : Nat} {e : Entry}
    (h : e ∈ scan s bucket afterKey limit) :
    scanPred bucket afterKey e = true := by
  unfold scan at h
  have h1 := List.mem_of_mem_take h
  rw [List.mem_mergeSort] at h1
  rw [List.mem_filter] at h1
  exact h1.2

theorem scan_bucket_only {s : State} {bucket : String}
    {afterKey : Option String} {limit : Nat} {e : Entry}
    (h : e ∈ scan s bucket afterKey limit) :
    e.1.1 = bucket := by
  have hp := scanPred_of_mem_scan h
  simp [scanPred] at hp
  exact hp.1

theorem scan_keys_gt_after {s : State} {bucket : String} {limit : Nat}
    {a : String} {e : Entry}
    (h : e ∈ scan s bucket (some a) limit) :
    a < e.1.2 := by
  have hp := scanPred_of_mem_scan h
  simp [scanPred, keyGt] at hp
  exact hp.2

end Rc.StorageCas
