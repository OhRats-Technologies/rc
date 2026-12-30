import Rc.Core

/-!
# Rc.Journal: Canonical run-length ByteArray journal (replaces Journal + McpCursor)

Key improvements:
- Stores `ByteArray` chunks (zero boxed `List UInt8`) with cached `totalBytes`.
- Maintains canonical run-length form on write (adjacent chunks always have
  distinct streams), so MCP reads need zero redundant `mergeRaw` pass.
- Zero `CAP = 2^64 - 1` or `satAdd` pollution: unbounded `Nat` cursors in the
  pure core.
- Parametric `limit : Nat` with `0 < limit` proof (no hardcoded `262144`).
-/
namespace Rc.Journal

structure Chunk where
  stream : Stream2
  lo : Nat
  data : ByteArray
deriving DecidableEq

def Chunk.hi (c : Chunk) : Nat := c.lo + c.data.size

/-- Rolling output journal with caller-chosen positive byte budget `limit`. -/
structure Journal where
  chunks : List Chunk
  truncatedBefore : Nat
  next : Nat
  totalBytes : Nat
  limit : Nat
  hLimitPos : 0 < limit
deriving DecidableEq

def empty (limit : Nat) (hPos : 0 < limit) : Journal :=
  ⟨[], 0, 0, 0, limit, hPos⟩

def sumBytes : List Chunk → Nat
  | [] => 0
  | c :: cs => c.data.size + sumBytes cs

/-- Canonical run invariant: adjacent chunks never share the same stream. -/
def Alternating : List Chunk → Prop
  | [] => True
  | [_] => True
  | a :: b :: rest => a.stream ≠ b.stream ∧ Alternating (b :: rest)

/-- Contiguous offsets: each chunk ends where the next begins. -/
def Contiguous : List Chunk → Prop
  | [] => True
  | [_] => True
  | a :: b :: rest => a.hi = b.lo ∧ Contiguous (b :: rest)

/-- Attach `d` onto the tail, coalescing ONLY if same-stream and contiguous. -/
def attachTail : List Chunk → Stream2 → Nat → ByteArray → List Chunk
  | [], s, lo, d => [⟨s, lo, d⟩]
  | [c], s, lo, d =>
      if c.stream = s ∧ c.hi = lo then [⟨s, c.lo, c.data ++ d⟩]
      else [c, ⟨s, lo, d⟩]
  | c :: b :: rest, s, lo, d => c :: attachTail (b :: rest) s lo d

theorem attachTail_sumBytes (cs : List Chunk) (s : Stream2) (lo : Nat) (d : ByteArray) :
    sumBytes (attachTail cs s lo d) = sumBytes cs + d.size := by
  induction cs with
  | nil => simp [attachTail, sumBytes]
  | cons c cs ih =>
    cases cs with
    | nil =>
      by_cases hm : c.stream = s ∧ c.hi = lo
      · simp [attachTail, hm, sumBytes, ByteArray.size_append]
      · simp [attachTail, hm, sumBytes]
    | cons b rest =>
      simp only [attachTail, sumBytes] at ih ⊢
      omega

/-- Evict front bytes until `sumBytes ≤ lim` (uses cached `curTotal` for O(k) work). -/
def evictFront : List Chunk → Nat → Nat → Nat → List Chunk × Nat × Nat
  | [], tb, _, _ => ([], tb, 0)
  | c :: rest, tb, curTotal, lim =>
      if curTotal ≤ lim then (c :: rest, tb, curTotal)
      else
        let excess := curTotal - lim
        if c.data.size ≤ excess then
          evictFront rest (tb + c.data.size) (curTotal - c.data.size) lim
        else
          let tail := c.data.extract excess c.data.size
          (⟨c.stream, c.lo + excess, tail⟩ :: rest, tb + excess, curTotal - excess)

theorem evictFront_bounded (cs : List Chunk) (tb curTotal lim : Nat)
    (hcur : curTotal = sumBytes cs) :
    let r := evictFront cs tb curTotal lim
    sumBytes r.1 ≤ lim ∧ r.2.2 = sumBytes r.1 ∧ tb + curTotal = r.2.1 + r.2.2 := by
  induction cs generalizing tb curTotal with
  | nil =>
    simp [evictFront, sumBytes] at hcur ⊢
    omega
  | cons c rest ih =>
    simp only [evictFront]
    by_cases hle : curTotal ≤ lim
    · simp only [hle, ↓reduceIte]
      exact ⟨by omega, hcur, trivial⟩
    · simp only [hle, ↓reduceIte]
      have hsum : sumBytes (c :: rest) = c.data.size + sumBytes rest := rfl
      by_cases hdrop : c.data.size ≤ curTotal - lim
      · simp only [hdrop, ↓reduceIte]
        have ih' := ih (tb + c.data.size) (curTotal - c.data.size) (by omega)
        refine ⟨ih'.1, ih'.2.1, ?_⟩
        omega
      · simp only [hdrop, ↓reduceIte]
        have hex : curTotal - lim < c.data.size := by omega
        have htail : (c.data.extract (curTotal - lim) c.data.size).size =
            c.data.size - (curTotal - lim) := by
          simp [ByteArray.size_extract]
        simp only [sumBytes, htail]
        refine ⟨by omega, by omega, by omega⟩

/-- Append bytes for `stream` (`stdout`/`stderr` only), evicting oldest bytes
to stay within `j.limit`. -/
def append (j : Journal) (s : Stream2) (d : ByteArray) : Journal :=
  if d.size = 0 then j
  else
    let cs := attachTail j.chunks s j.next d
    let newTotal := j.totalBytes + d.size
    let (cs', tb', tot') := evictFront cs j.truncatedBefore newTotal j.limit
    ⟨cs', tb', j.next + d.size, tot', j.limit, j.hLimitPos⟩

/-- Slice a chunk from START cursor `s`, up to `takeLen` bytes. -/
def sliceChunk (c : Chunk) (s takeLen : Nat) : Chunk :=
  let start := max s c.lo
  let off := start - c.lo
  ⟨c.stream, start, c.data.extract off (off + takeLen)⟩

def readGo : List Chunk → Nat → Nat → List Chunk × Nat
  | [], _, _ => ([], 0)
  | c :: cs, s, budget =>
      if budget = 0 then ([], 0)
      else if c.hi ≤ s then readGo cs s budget
      else
        let avail := c.hi - max s c.lo
        let takeLen := min avail budget
        if takeLen = 0 then readGo cs s budget
        else
          let sliced := sliceChunk c s takeLen
          let rest := readGo cs sliced.hi (budget - takeLen)
          (sliced :: rest.1, takeLen + rest.2)

structure ReadResult where
  chunks : List Chunk
  nextCursor : Nat
  more : Bool
  truncatedBefore : Nat
deriving DecidableEq

/-- Read from START cursor `cursor`, up to `maxBytes` bytes. Clamps stale
cursors `< truncatedBefore` and reports the gap via `truncatedBefore`. -/
def read (j : Journal) (cursor maxBytes : Nat) : ReadResult :=
  let start := max cursor j.truncatedBefore
  let (cs, consumed) := readGo j.chunks start maxBytes
  ⟨cs, start + consumed, decide (start + consumed < j.next), j.truncatedBefore⟩

/-! ### Theorems -/

theorem append_next_monotone (j : Journal) (s : Stream2) (d : ByteArray) :
    j.next ≤ (append j s d).next := by
  unfold append
  split <;> simp <;> omega

theorem bounded_after_append (j : Journal) (s : Stream2) (d : ByteArray)
    (htot : j.totalBytes = sumBytes j.chunks) (hbd : sumBytes j.chunks ≤ j.limit) :
    sumBytes (append j s d).chunks ≤ j.limit := by
  unfold append
  split
  · exact hbd
  · have hsum : j.totalBytes + d.size = sumBytes (attachTail j.chunks s j.next d) := by
      rw [attachTail_sumBytes, htot]
    exact (evictFront_bounded _ j.truncatedBefore (j.totalBytes + d.size) j.limit hsum).1

theorem readGo_budget (cs : List Chunk) (s budget : Nat) :
    (readGo cs s budget).2 ≤ budget := by
  induction cs generalizing s budget with
  | nil => simp [readGo]
  | cons c cs ih =>
    simp only [readGo]
    split
    · omega
    · split
      · exact ih s budget
      · split
        · exact ih s budget
        · have h1 := ih (sliceChunk c s (min (c.hi - max s c.lo) budget)).hi
            (budget - min (c.hi - max s c.lo) budget)
          omega

theorem read_respects_budget (j : Journal) (cursor maxBytes : Nat) :
    (read j cursor maxBytes).nextCursor - max cursor j.truncatedBefore ≤ maxBytes := by
  have h := readGo_budget j.chunks (max cursor j.truncatedBefore) maxBytes
  simp only [read]
  omega

theorem cursor_monotone (j : Journal) (cursor maxBytes : Nat) :
    max cursor j.truncatedBefore ≤ (read j cursor maxBytes).nextCursor := by
  simp [read]

end Rc.Journal
