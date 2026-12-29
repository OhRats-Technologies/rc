import Rc.FFI
import Rc.Effects

/-!
Canonical output journal: START-cursor algebra (not the Node end-cursor).
A cursor names the next byte offset to consume; chunk `c` covers `[c.lo, c.hi)`;
`next` is the journal end. Payloads are `List UInt8` (shim converts `ByteArray`
to/from its byte list). Only `Stream2` (stdout/stderr) is stored: `ofKind` maps
PTY `merged` to `none`, so merged can never be stored/coalesced. `Inv` keeps both
`last.hi = next` and `truncatedBefore + totalBytes = next` (or `next = CAP`).

TODO proofs: full `Inv` preservation under `append`; slice-content correctness
of `read` (current results: length/cursor/budget); `CAP` saturation boundary
(appending there: `lo = CAP`, `next = CAP`, terminal); arithmetic/tail clause
equivalence in `Inv`.
-/
namespace Rc.Journal

def CAP : Nat := 2 ^ 64 - 1
def satAdd (a b : Nat) : Nat := if CAP ≤ a then a else min CAP (a + b)

inductive Stream2 where | stdout | stderr
deriving DecidableEq, Repr

def Stream2.ofKind : StreamKind → Option Stream2
  | .stdout => some .stdout | .stderr => some .stderr | .merged => none
def Stream2.toKind : Stream2 → StreamKind
  | .stdout => .stdout | .stderr => .stderr

theorem Stream2.ofKind_toKind (s : Stream2) : Stream2.ofKind s.toKind = some s := by cases s <;> rfl
structure Chunk where
  stream : Stream2
  lo : Nat
  data : List UInt8
deriving DecidableEq, Repr
def Chunk.hi (c : Chunk) : Nat := c.lo + c.data.length

structure Journal where
  chunks : List Chunk
  truncatedBefore : Nat
  next : Nat
  limit : Nat
deriving DecidableEq, Repr

def sumLen (cs : List Chunk) : Nat := (cs.map fun c => c.data.length).sum
def totalBytes (j : Journal) : Nat := sumLen j.chunks
def Contiguous : List Chunk → Prop
  | [] => True | [_] => True | a :: b :: rest => a.hi = b.lo ∧ Contiguous (b :: rest)
def lastChunk : List Chunk → Option Chunk
  | [] => none | [c] => some c | _ :: b :: rest => lastChunk (b :: rest)

/-- Contiguous nonempty chunks `truncatedBefore..next ≤ CAP`; bytes `≤ limit` unless one chunk. -/
def Inv (j : Journal) : Prop :=
  Contiguous j.chunks ∧ (∀ c ∈ j.chunks, c.data ≠ []) ∧
  (match j.chunks with | [] => j.next = j.truncatedBefore | c :: _ => c.lo = j.truncatedBefore) ∧
  (j.truncatedBefore + totalBytes j = j.next ∨ j.next = CAP) ∧ j.truncatedBefore ≤ j.next ∧ j.next ≤ CAP ∧
  (match lastChunk j.chunks with | none => j.next = j.truncatedBefore | some c => c.hi = j.next) ∧
  (totalBytes j ≤ j.limit ∨ j.chunks.length = 1)

def tryMerge (c : Chunk) (s : Stream2) (lo : Nat) (d : List UInt8) : Option Chunk :=
  if c.stream = s ∧ c.hi = lo then some ⟨s, c.lo, c.data ++ d⟩ else none
def attachChunks : List Chunk → Stream2 → Nat → List UInt8 → List Chunk
  | [], s, lo, d => [⟨s, lo, d⟩]
  | c :: cs, s, lo, d =>
    match cs with
    | [] => match tryMerge c s lo d with | some m => [m] | none => [c, ⟨s, lo, d⟩]
    | _ :: _ => c :: attachChunks cs s lo d

theorem attachChunks_sumLen (cs : List Chunk) (s : Stream2) (lo : Nat) (d : List UInt8) :
    sumLen (attachChunks cs s lo d) = sumLen cs + d.length := by
  induction cs with
  | nil => simp [attachChunks, sumLen]
  | cons c cs ih =>
    cases cs with
    | nil => by_cases hm : c.stream = s ∧ c.hi = lo <;> simp [attachChunks, tryMerge, hm, sumLen]
    | cons b rest =>
      have step : attachChunks (c :: b :: rest) s lo d = c :: attachChunks (b :: rest) s lo d := by
        simp [attachChunks]
      rw [step]; simp only [sumLen, List.map_cons, List.sum_cons] at ih ⊢; omega

def sliceChunk (c : Chunk) (s takeLen : Nat) : Chunk :=
  ⟨c.stream, max s c.lo, (c.data.drop (max s c.lo - c.lo)).take takeLen⟩

theorem sliceChunk_data_length {c : Chunk} {s takeLen : Nat} (h : takeLen ≤ c.hi - max s c.lo) :
    (sliceChunk c s takeLen).data.length = takeLen := by
  have hlen : (c.data.drop (max s c.lo - c.lo)).length = c.hi - max s c.lo := by
    simp [Chunk.hi, List.length_drop]; omega
  simp [sliceChunk, List.length_take, hlen, Nat.min_eq_left h]

/-- Read worker from START cursor `s`, ≤ `b` bytes: exact slices + consumed. -/
def readGo : List Chunk → Nat → Nat → List Chunk × Nat
  | [], _, _ => ([], 0)
  | c :: cs, s, b =>
    if b = 0 then ([], 0)
    else if c.hi ≤ s then readGo cs s b
    else if min (c.hi - max s c.lo) b = 0 then readGo cs s b
    else
      let takeLen := min (c.hi - max s c.lo) b; let sliced := sliceChunk c s takeLen
      let rest := readGo cs sliced.hi (b - takeLen); (sliced :: rest.1, takeLen + rest.2)

theorem readGo_spec (cs : List Chunk) (s b : Nat) :
    (readGo cs s b).2 ≤ b ∧ sumLen (readGo cs s b).1 = (readGo cs s b).2 := by
  induction cs generalizing s b with
  | nil => simp [readGo, sumLen]
  | cons c cs ih =>
    by_cases hb : b = 0
    · simp [readGo, hb, sumLen]
    by_cases hskip : c.hi ≤ s
    · simp [readGo, hb, hskip, ih s b]
    by_cases hzero : min (c.hi - max s c.lo) b = 0
    · simp [readGo, hb, hskip, hzero, ih s b]
    · have hslice : (sliceChunk c s (min (c.hi - max s c.lo) b)).data.length
          = min (c.hi - max s c.lo) b :=
        sliceChunk_data_length (Nat.min_le_left _ _)
      have ih' := ih (sliceChunk c s (min (c.hi - max s c.lo) b)).hi (b - min (c.hi - max s c.lo) b)
      have step : readGo (c :: cs) s b
          = (sliceChunk c s (min (c.hi - max s c.lo) b)
              :: (readGo cs (sliceChunk c s (min (c.hi - max s c.lo) b)).hi (b - min (c.hi - max s c.lo) b)).1,
             min (c.hi - max s c.lo) b + (readGo cs (sliceChunk c s (min (c.hi - max s c.lo) b)).hi (b - min (c.hi - max s c.lo) b)).2) := by
        simp [readGo, hb, hskip, hzero]
      rw [step]; simp only [sumLen, List.map_cons, List.sum_cons, hslice] at ih' ⊢; omega

theorem readGo_first_lo {c0 : Chunk} {cs : List Chunk} {s b : Nat} {c : Chunk} {rest : List Chunk}
    (hlo : c0.lo ≤ s) (hhi : s < c0.hi) (hres : (readGo (c0 :: cs) s b).1 = c :: rest) :
    c.lo = max s c0.lo := by
  by_cases hb : b = 0
  · simp [readGo, hb] at hres
  by_cases hzero : min (c0.hi - max s c0.lo) b = 0
  · exfalso
    have hpos1 : 0 < c0.hi - max s c0.lo := by omega
    have : 0 < min (c0.hi - max s c0.lo) b := by
      have hpos2 : 0 < b := Nat.pos_of_ne_zero hb; omega
    omega
  · have hskip : ¬ c0.hi ≤ s := by omega
    have step := congrArg Prod.fst (show readGo (c0 :: cs) s b
        = (sliceChunk c0 s (min (c0.hi - max s c0.lo) b)
            :: (readGo cs (sliceChunk c0 s (min (c0.hi - max s c0.lo) b)).hi (b - min (c0.hi - max s c0.lo) b)).1,
           min (c0.hi - max s c0.lo) b + (readGo cs (sliceChunk c0 s (min (c0.hi - max s c0.lo) b)).hi (b - min (c0.hi - max s c0.lo) b)).2) from by
          simp [readGo, hb, hskip, hzero])
    simp only [] at step
    rw [step] at hres; injection hres with h1; rw [← h1]; rfl

/-- Front eviction (fuel): drop/slice front by the excess; lone chunk keeps
its `lim` tail (`lim = 0`: kept whole). Preserves `tb + total`. -/
def evictGo : Nat → List Chunk → Nat → Nat → List Chunk × Nat
  | 0, cs, tb, _ => (cs, tb)
  | fuel + 1, cs, tb, lim =>
    if sumLen cs ≤ lim then (cs, tb)
    else match cs with
    | [] => (cs, tb)
    | [c] =>
      if lim = 0 then (cs, tb)
      else let dropN := c.data.length - lim; ([⟨c.stream, c.lo + dropN, c.data.drop dropN⟩], tb + dropN)
    | c :: d :: rest =>
      let excess := sumLen (c :: d :: rest) - lim
      if c.data.length ≤ excess then evictGo fuel (d :: rest) (tb + c.data.length) lim
      else (⟨c.stream, c.lo + excess, c.data.drop excess⟩ :: d :: rest, tb + excess)

theorem evictGo_spec : ∀ (fuel : Nat) (cs : List Chunk) (tb lim : Nat),
    cs.length ≤ fuel → 0 < lim → tb + sumLen cs = (evictGo fuel cs tb lim).2 + sumLen (evictGo fuel cs tb lim).1
    ∧ sumLen (evictGo fuel cs tb lim).1 ≤ lim := by
  intro fuel
  induction fuel with
  | zero =>
    intro cs tb lim hlen _; cases cs with
    | nil => simp [evictGo, sumLen]
    | cons c cs => simp at hlen
  | succ fuel ih =>
    intro cs tb lim hlen hlim
    by_cases hle : sumLen cs ≤ lim
    · simp [evictGo, hle]
    cases cs with
    | nil => simp [sumLen] at hle
    | cons c cs =>
      cases cs with
      | nil =>
        have hlim0 : lim ≠ 0 := by omega
        have hgt : lim < c.data.length := by
          have hle' := hle; simp [sumLen] at hle'; omega
        have step : evictGo (fuel + 1) [c] tb lim
            = ([⟨c.stream, c.lo + (c.data.length - lim), c.data.drop (c.data.length - lim)⟩],
               tb + (c.data.length - lim)) := by
          simp [evictGo, hle, hlim0]
        rw [step]; simp only [sumLen, List.map_cons, List.map_nil, List.sum_cons, List.sum_nil, List.length_drop]; omega
      | cons d rest =>
        by_cases hdrop : c.data.length ≤ sumLen (c :: d :: rest) - lim
        · have ih' := ih (d :: rest) (tb + c.data.length) lim (by simp at hlen ⊢; omega) hlim
          have step : evictGo (fuel + 1) (c :: d :: rest) tb lim
              = evictGo fuel (d :: rest) (tb + c.data.length) lim := by
            simp [evictGo, hle, hdrop]
          rw [step]; simp only [sumLen, List.map_cons, List.sum_cons] at ih' ⊢; omega
        · have step : evictGo (fuel + 1) (c :: d :: rest) tb lim
              = (⟨c.stream, c.lo + (sumLen (c :: d :: rest) - lim),
                    c.data.drop (sumLen (c :: d :: rest) - lim)⟩ :: d :: rest,
                 tb + (sumLen (c :: d :: rest) - lim)) := by
            simp [evictGo, hle, hdrop]
          rw [step]
          have hsum : sumLen (c :: d :: rest) = c.data.length + sumLen (d :: rest) := by simp [sumLen]
          have hsum2 : sumLen (d :: rest) = d.data.length + (rest.map fun c => c.data.length).sum := by simp [sumLen]
          simp only [hsum] at hdrop ⊢; simp only [sumLen, List.map_cons, List.sum_cons, List.length_drop]
          constructor <;> omega

def append (j : Journal) (s : Stream2) (d : List UInt8) : Journal :=
  if d = [] then j
  else
    let attached := attachChunks j.chunks s j.next d
    let evicted := evictGo attached.length attached j.truncatedBefore j.limit
    ⟨evicted.1, evicted.2, satAdd j.next d.length, j.limit⟩

structure ReadResult where
  chunks : List Chunk
  nextCursor : Nat
  more : Bool
  truncatedBefore : Nat
deriving DecidableEq, Repr

def read (j : Journal) (cursor maxBytes : Nat) : ReadResult :=
  let start := max cursor j.truncatedBefore
  let r := readGo j.chunks start maxBytes
  ⟨r.1, start + r.2, decide (start + r.2 < j.next), j.truncatedBefore⟩

theorem append_empty (j : Journal) (s : Stream2) : append j s [] = j := by simp [append]

theorem append_next_monotone {j : Journal} {s : Stream2} {d : List UInt8}
    (hd : d ≠ []) : j.next ≤ (append j s d).next := by
  have hlen : 0 < d.length := by
    cases d with | nil => exact absurd rfl hd | cons _ _ => simp
  by_cases hcap : CAP ≤ j.next <;> simp [append, hd, satAdd, hcap] <;> omega

theorem read_nextCursor_correct {j : Journal} {cursor maxBytes : Nat}
    (_h : (read j cursor maxBytes).chunks ≠ []) :
    sumLen (read j cursor maxBytes).chunks
      = (read j cursor maxBytes).nextCursor - max cursor j.truncatedBefore := by
  have hs := readGo_spec j.chunks (max cursor j.truncatedBefore) maxBytes
  simp only [read] at hs ⊢; omega

theorem read_respects_budget {j : Journal} {cursor maxBytes : Nat} :
    sumLen (read j cursor maxBytes).chunks ≤ maxBytes := by
  have hs := readGo_spec j.chunks (max cursor j.truncatedBefore) maxBytes
  simp only [read] at hs ⊢; omega

theorem bounded_after_append {j : Journal} {s : Stream2} {d : List UInt8}
    (hj : Inv j) (hlim : 0 < j.limit) :
    totalBytes (append j s d) ≤ j.limit ∨ (append j s d).chunks.length = 1 := by
  obtain ⟨_, _, _, _, _, _, _, hbound⟩ := hj
  by_cases hd : d = []
  · subst hd; simpa [append] using hbound
  · left
    have hev := evictGo_spec (attachChunks j.chunks s j.next d).length (attachChunks j.chunks s j.next d)
      j.truncatedBefore j.limit (Nat.le_refl _) hlim
    simp [append, hd, totalBytes]; exact hev.2

theorem no_cross_stream_coalesce {c : Chunk} {s : Stream2} {lo : Nat}
    {d : List UInt8} {m : Chunk} (h : tryMerge c s lo d = some m) :
    m.stream = c.stream ∧ m.stream = s := by
  by_cases hm : c.stream = s ∧ c.hi = lo
  · have hstep : tryMerge c s lo d = some ⟨s, c.lo, c.data ++ d⟩ := by simp [tryMerge, hm]
    rw [hstep] at h; injection h with h1; subst h1; simp [hm.1]
  · simp [tryMerge, hm] at h

theorem tryMerge_none_of_stream_ne {c : Chunk} {s : Stream2} {lo : Nat} {d : List UInt8}
    (h : c.stream ≠ s) : tryMerge c s lo d = none := by simp [tryMerge, h]

/-- Cursor `< truncatedBefore` is clamped and signalled: result reports
`truncatedBefore`, and (for nonempty results) its first chunk starts there. -/
theorem gap_signaled {j : Journal} {cursor maxBytes : Nat}
    (hj : Inv j) (hgap : cursor < j.truncatedBefore)
    (hne : (read j cursor maxBytes).chunks ≠ []) :
    (read j cursor maxBytes).truncatedBefore = j.truncatedBefore ∧
    ∃ c cs, (read j cursor maxBytes).chunks = c :: cs ∧ c.lo = j.truncatedBefore := by
  obtain ⟨_, hdata, hhead, _, _, _, _, _⟩ := hj
  have hjne : j.chunks ≠ [] := by
    intro hempty; apply hne; simp [read, hempty, readGo]
  obtain ⟨c0, cs0, hchunks⟩ := List.exists_cons_of_ne_nil hjne
  obtain ⟨c, rest, hresult⟩ := List.exists_cons_of_ne_nil hne
  have hc0lo : c0.lo = j.truncatedBefore := by rw [hchunks] at hhead; exact hhead
  have hc0data : c0.data ≠ [] := hdata c0 (by rw [hchunks]; simp)
  have hstart : max cursor j.truncatedBefore = j.truncatedBefore := by omega
  have hres1 : (readGo (c0 :: cs0) j.truncatedBefore maxBytes).1 = c :: rest := by
    have h1 : (readGo j.chunks (max cursor j.truncatedBefore) maxBytes).1 = c :: rest := by
      simpa [read] using hresult
    rw [hchunks, hstart] at h1; exact h1
  have hfirst := readGo_first_lo (c0 := c0) (cs := cs0) (s := j.truncatedBefore) (b := maxBytes)
    (c := c) (rest := rest) (by omega) (by
      simp only [Chunk.hi, hc0lo]
      have : 0 < c0.data.length := by
        cases h : c0.data with | nil => simp [h] at hc0data | cons _ _ => simp
      omega) hres1
  refine ⟨by simp [read], c, rest, hresult, ?_⟩; rw [hfirst, hc0lo]; simp

end Rc.Journal
