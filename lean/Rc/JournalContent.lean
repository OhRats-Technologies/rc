import Rc.Journal
/-! Slice-content correctness for `Rc.Journal.read`; saturation edge of `append`/`Inv`.
`globalData j` starts at cursor `j.truncatedBefore`, so `read` drops `start - truncatedBefore`, not `start`.
`Inv` is not preserved by `append` at/over `CAP` (last chunk ends past `CAP = next`); corrected `InvSat`
uses `last.hi = truncatedBefore + totalBytes` and `truncatedBefore ≤ next ∨ next = CAP`, preserved from
`Inv` (and from `InvSat` with `next ≠ CAP`), for `0 < limit`. Not from saturated `InvSat`. -/
namespace Rc.JournalContent
open Rc.Journal
def dataOfChunks (cs : List Chunk) : List UInt8 := cs.flatMap Chunk.data
def globalData (j : Journal) : List UInt8 := dataOfChunks j.chunks
def InvSat (j : Journal) : Prop :=
  Contiguous j.chunks ∧ (∀ c ∈ j.chunks, c.data ≠ []) ∧
  (match j.chunks with | [] => j.next = j.truncatedBefore | c :: _ => c.lo = j.truncatedBefore) ∧
  (j.truncatedBefore + totalBytes j = j.next ∨ j.next = CAP) ∧
  (j.truncatedBefore ≤ j.next ∨ j.next = CAP) ∧ j.next ≤ CAP ∧
  (match lastChunk j.chunks with | none => j.next = j.truncatedBefore | some c => c.hi = j.truncatedBefore + totalBytes j) ∧
  (totalBytes j ≤ j.limit ∨ j.chunks.length = 1)
theorem drop_ne_nil_of_lt {l : List UInt8} {k : Nat} (h : k < l.length) : l.drop k ≠ [] := by
  intro hbad; have hlen := congrArg List.length hbad; simp [List.length_drop] at hlen; omega
theorem take_drop_append_split (X Y : List UInt8) (t r : Nat) (ht : t ≤ X.length) (hr : t < X.length → r = 0) :
    (X ++ Y).take (t + r) = X.take t ++ Y.take r := by
  by_cases h : t = X.length
  · rw [h]; simp [List.take_append, List.take_of_length_le (Nat.le_add_right X.length r), List.take_length]
  · have hr0 : r = 0 := hr (by omega); simp [hr0, List.take_append, Nat.sub_eq_zero_of_le ht]
theorem readGo_content (cs : List Chunk) (o s b : Nat) :
    Contiguous cs → (∀ c cs', cs = c :: cs' → c.lo = o) →
    dataOfChunks (readGo cs s b).1 = ((dataOfChunks cs).drop (s - o)).take (readGo cs s b).2 := by
  induction cs generalizing o s b with
  | nil => intro _ _; simp [readGo, dataOfChunks]
  | cons c cs ih =>
    intro hcont hhead; have hc : c.lo = o := hhead c cs rfl
    have htail : Contiguous cs ∧ ∀ d ds, cs = d :: ds → d.lo = c.hi := by
      cases cs with
      | nil => exact ⟨trivial, fun d ds h => by simp at h⟩
      | cons d ds => exact ⟨hcont.2, fun x xs h => by injection h with h1 h2; subst h1; subst h2; exact hcont.1.symm⟩
    by_cases hb : b = 0
    · subst hb; simp [readGo, dataOfChunks]
    by_cases hskip : c.hi ≤ s
    · have step : readGo (c :: cs) s b = readGo cs s b := by simp [readGo, hb, hskip]
      rw [step, ih c.hi s b htail.1 htail.2]
      have hkle : c.data.length ≤ s - c.lo := by have h2 := hskip; simp only [Chunk.hi] at h2; omega
      simp only [dataOfChunks, List.flatMap_cons]
      rw [List.drop_append, show c.data.drop (s - o) = [] by rw [← hc]; exact List.drop_eq_nil_of_le hkle, show s - o - c.data.length = s - c.hi by rw [← hc]; simp only [Chunk.hi]; omega]; simp
    by_cases hzero : min (c.hi - max s c.lo) b = 0
    · have step : readGo (c :: cs) s b = readGo cs s b := by simp [readGo, hb, hskip, hzero]
      have hbpos : 0 < b := Nat.pos_of_ne_zero hb; have havail : c.hi - max s c.lo = 0 := by omega
      have hlen0 : c.data.length = 0 := by simp only [Chunk.hi] at havail hskip; omega
      have hdata : c.data = [] := List.eq_nil_of_length_eq_zero hlen0
      rw [step, ih c.hi s b htail.1 htail.2]; simp only [dataOfChunks, List.flatMap_cons, hdata, List.nil_append]; rw [show s - o = s - c.hi by simp [Chunk.hi, hlen0, hc]]
    · generalize ht : min (c.hi - max s c.lo) b = t
      have hmaxle : max s c.lo ≤ c.hi := by have h2 := hskip; simp only [Chunk.hi] at h2 ⊢; omega
      have ht_le : t ≤ c.hi - max s c.lo := by rw [← ht]; exact Nat.min_le_left _ _
      have hslice_len : (sliceChunk c s t).data.length = t := sliceChunk_data_length ht_le
      have hsliced_hi_le : (sliceChunk c s t).hi ≤ c.hi := by show max s c.lo + (sliceChunk c s t).data.length ≤ c.hi; rw [hslice_len]; omega
      have step : readGo (c :: cs) s b = (sliceChunk c s t :: (readGo cs (sliceChunk c s t).hi (b - t)).1, t + (readGo cs (sliceChunk c s t).hi (b - t)).2) := by simp [readGo, hb, hskip, hzero, ← ht]
      have hih := ih c.hi (sliceChunk c s t).hi (b - t) htail.1 htail.2
      rw [Nat.sub_eq_zero_of_le hsliced_hi_le] at hih; simp only [List.drop_zero] at hih
      have hk_eq : s - o = max s c.lo - c.lo := by rw [hc]; omega
      have hk_le : s - o ≤ c.data.length := by rw [hk_eq]; simp only [Chunk.hi] at hmaxle; omega
      have hXlen : (c.data.drop (s - o)).length = c.hi - max s c.lo := by rw [List.length_drop, hk_eq]; simp only [Chunk.hi]; omega
      have hsplit : t ≤ (c.data.drop (s - o)).length := by rw [hXlen]; exact ht_le
      have hrest0 : t < (c.data.drop (s - o)).length → (readGo cs (sliceChunk c s t).hi (b - t)).2 = 0 := by
        intro hlt; rw [hXlen] at hlt; have htb : t = b := by omega
        have hspec := (readGo_spec cs (sliceChunk c s t).hi (b - t)).1; omega
      rw [step]; simp only [dataOfChunks, List.flatMap_cons] at hih ⊢; rw [hih, List.drop_append_of_le_length hk_le, take_drop_append_split _ _ _ _ hsplit hrest0]; congr 1; simp [sliceChunk, ← hk_eq]
theorem read_content_eq_slice {j : Journal} (hj : Inv j) (cur maxBytes : Nat) :
    dataOfChunks (read j cur maxBytes).chunks =
      ((globalData j).drop (max cur j.truncatedBefore - j.truncatedBefore)).take ((read j cur maxBytes).nextCursor - max cur j.truncatedBefore) := by
  obtain ⟨hcont, -, hhead, -⟩ := hj
  have hhead' : ∀ c cs', j.chunks = c :: cs' → c.lo = j.truncatedBefore := by intro c cs' hcs; rw [hcs] at hhead; exact hhead
  have h := readGo_content j.chunks j.truncatedBefore (max cur j.truncatedBefore) maxBytes hcont hhead'
  rw [show (read j cur maxBytes).chunks = (readGo j.chunks (max cur j.truncatedBefore) maxBytes).1 from rfl, show (read j cur maxBytes).nextCursor = max cur j.truncatedBefore + (readGo j.chunks (max cur j.truncatedBefore) maxBytes).2 from rfl]; simpa [globalData] using h
theorem lastChunk_some_of_ne_nil : ∀ {cs : List Chunk}, cs ≠ [] → ∃ c, lastChunk cs = some c := by
  intro cs; induction cs with
  | nil => intro h; simp at h
  | cons c cs ih => cases cs with
    | nil => intro _; exact ⟨c, rfl⟩
    | cons d ds => intro _; obtain ⟨x, hx⟩ := ih (by simp); exact ⟨x, hx⟩
theorem last_hi_eq_head_add (cs : List Chunk) :
    Contiguous cs → ∀ {c cs' l}, cs = c :: cs' → lastChunk cs = some l → l.hi = c.lo + sumLen cs := by
  induction cs with
  | nil => intro _ c cs' l h; simp at h
  | cons c cs ih =>
    intro hcont c0 cs0 l hcs hl; injection hcs with h1 h2; subst h1; subst h2
    cases cs with
    | nil => simp [lastChunk, sumLen, Chunk.hi] at hl ⊢; rw [← hl]
    | cons d ds =>
      have ih' := ih hcont.2 rfl hl; have h1 := hcont.1; simp only [Chunk.hi, sumLen, List.map_cons, List.sum_cons] at ih' h1 ⊢; omega
theorem inv_truncated_add_total {j : Journal} (hj : Inv j) : j.truncatedBefore + totalBytes j = j.next := by
  obtain ⟨hcont, -, hhead, -, -, -, hlast, -⟩ := hj
  cases hch : j.chunks with
  | nil => rw [hch] at hhead; simp [totalBytes, sumLen, hch] at hhead ⊢; omega
  | cons c cs =>
    rw [hch] at hcont hhead; obtain ⟨l, hl⟩ := lastChunk_some_of_ne_nil (show j.chunks ≠ [] by simp [hch])
    have hl' : lastChunk (c :: cs) = some l := by simpa [hch] using hl
    have hlast_hi : l.hi = j.next := by rw [hch, hl'] at hlast; exact hlast
    have htile := last_hi_eq_head_add (c :: cs) hcont rfl hl'; have hclo : c.lo = j.truncatedBefore := hhead
    simp only [totalBytes, hch] at htile ⊢; omega
theorem attachChunks_struct (cs : List Chunk) (s : Stream2) (lo : Nat) (d : List UInt8) :
    Contiguous cs → (∀ c ∈ cs, c.data ≠ []) → (cs = [] ∨ (lastChunk cs).map Chunk.hi = some lo) → d ≠ [] →
    attachChunks cs s lo d ≠ [] ∧ Contiguous (attachChunks cs s lo d) ∧ (∀ c ∈ attachChunks cs s lo d, c.data ≠ []) ∧
    (lastChunk (attachChunks cs s lo d)).map Chunk.hi = some (lo + d.length) ∧ dataOfChunks (attachChunks cs s lo d) = dataOfChunks cs ++ d ∧
    (∀ c cs', cs = c :: cs' → ∃ c' rest, attachChunks cs s lo d = c' :: rest ∧ c'.lo = c.lo) := by
  induction cs with
  | nil =>
    intro _ _ _ hd
    refine ⟨by simp [attachChunks], trivial, (by intro x hx; simp [attachChunks] at hx; subst hx; exact hd), by simp [attachChunks, lastChunk, Chunk.hi], by simp [attachChunks, dataOfChunks], (by intro x xs hx; simp at hx)⟩
  | cons c cs ih =>
    intro hcont hdata hlast hd; cases cs with
    | nil =>
      have hc_hi : c.hi = lo := by simpa [lastChunk] using hlast.resolve_left (by simp)
      have hc_hi' : c.lo + c.data.length = lo := hc_hi
      by_cases hm : c.stream = s ∧ c.hi = lo
      · have hattach : attachChunks [c] s lo d = [⟨s, c.lo, c.data ++ d⟩] := (by simp [attachChunks, tryMerge, hm]); rw [hattach]
        refine ⟨by simp, trivial, ?_, ?_, by simp [dataOfChunks], ?_⟩
        · intro x hx; rw [List.mem_singleton] at hx; subst hx; show c.data ++ d ≠ []; intro hbad; exact hd (List.append_eq_nil_iff.mp hbad).2
        · simp [lastChunk, Chunk.hi, List.length_append]; omega
        · intro x xs hx; injection hx with h1 h2; subst h1; subst h2; exact ⟨⟨s, c.lo, c.data ++ d⟩, [], rfl, rfl⟩
      · have hattach : attachChunks [c] s lo d = [c, ⟨s, lo, d⟩] := (by simp [attachChunks, tryMerge, hm]); rw [hattach]
        refine ⟨by simp, ⟨hc_hi, trivial⟩, ?_, by simp [lastChunk, Chunk.hi], by simp [dataOfChunks], ?_⟩
        · intro x hx; simp at hx; rcases hx with hxh | hxh
          · rw [hxh]; exact hdata c (by simp)
          · rw [hxh]; exact hd
        · intro x xs hx; injection hx with h1 h2; subst h1; subst h2; exact ⟨c, [⟨s, lo, d⟩], rfl, rfl⟩
    | cons e es =>
      have hstep : attachChunks (c :: e :: es) s lo d = c :: attachChunks (e :: es) s lo d := by simp [attachChunks]
      have hlast_tail : (e :: es) = [] ∨ (lastChunk (e :: es)).map Chunk.hi = some lo := Or.inr (by simpa [lastChunk] using hlast.resolve_left (by simp))
      obtain ⟨hne, hcontA, hdataA, hlastA, hcontentA, hheadA⟩ := ih hcont.2 (fun x hx => hdata x (List.mem_cons_of_mem c hx)) hlast_tail hd
      obtain ⟨x, xs, hxA, hxlo⟩ := hheadA e es rfl; rw [hstep]; refine ⟨by simp, ?_, ?_, ?_, ?_, ?_⟩
      · rw [hxA]; exact ⟨by rw [hxlo]; exact hcont.1, by rw [← hxA]; exact hcontA⟩
      · intro y hy; simp at hy; rcases hy with hyh | hy
        · rw [hyh]; exact hdata c (by simp)
        · exact hdataA y hy
      · have hlastcons : lastChunk (c :: attachChunks (e :: es) s lo d) = lastChunk (attachChunks (e :: es) s lo d) := by rw [hxA]; simp [lastChunk]
        rw [hlastcons]; exact hlastA
      · rw [show dataOfChunks (c :: attachChunks (e :: es) s lo d) = c.data ++ dataOfChunks (attachChunks (e :: es) s lo d) from rfl, hcontentA, show dataOfChunks (c :: e :: es) = c.data ++ dataOfChunks (e :: es) from rfl]; simp [List.append_assoc]
      · intro y ys hy; injection hy with h1 h2; subst h1; subst h2; exact ⟨c, attachChunks (e :: es) s lo d, rfl, rfl⟩
theorem evictGo_struct (fuel : Nat) :
    ∀ (cs : List Chunk) (tb lim : Nat), cs.length ≤ fuel → 0 < lim → Contiguous cs → (∀ c cs', cs = c :: cs' → c.lo = tb) → (∀ c ∈ cs, c.data ≠ []) →
    ((evictGo fuel cs tb lim).1 = [] ↔ cs = []) ∧ Contiguous (evictGo fuel cs tb lim).1 ∧
    (∀ c cs', (evictGo fuel cs tb lim).1 = c :: cs' → c.lo = (evictGo fuel cs tb lim).2) ∧ (∀ c ∈ (evictGo fuel cs tb lim).1, c.data ≠ []) ∧
    (lastChunk (evictGo fuel cs tb lim).1).map Chunk.hi = (lastChunk cs).map Chunk.hi ∧
    (∀ c, (evictGo fuel cs tb lim).1 = [c] → c.data = (dataOfChunks cs).drop (sumLen cs - lim)) := by
  induction fuel with
  | zero =>
    intro cs tb lim hlen _ _ _ _; cases cs with
    | nil =>
      refine ⟨by simp [evictGo], trivial, (by intro x xs hx; simp [evictGo] at hx), (by intro x hx; simp [evictGo] at hx), by simp [evictGo, lastChunk], (by intro x hx; simp [evictGo] at hx)⟩
    | cons c cs => simp at hlen
  | succ fuel ih =>
    intro cs tb lim hlen hlim hcont hhead hdata; by_cases hle : sumLen cs ≤ lim
    · have hstep : evictGo (fuel + 1) cs tb lim = (cs, tb) := (by simp [evictGo, hle]); rw [hstep]
      refine ⟨Iff.rfl, hcont, fun x xs hx => hhead x xs hx, hdata, rfl, ?_⟩; intro x hx; subst hx; simp [dataOfChunks, Nat.sub_eq_zero_of_le hle]
    cases cs with
    | nil => simp [sumLen] at hle
    | cons c cs =>
      cases cs with
      | nil =>
        have hc : c.lo = tb := hhead c [] rfl; have hgt : lim < c.data.length := by simp [sumLen] at hle; omega
        have hstep : evictGo (fuel + 1) [c] tb lim = ([⟨c.stream, c.lo + (c.data.length - lim), c.data.drop (c.data.length - lim)⟩], tb + (c.data.length - lim)) := by simp [evictGo, hle, show lim ≠ 0 by omega]
        rw [hstep]; refine ⟨by simp, trivial, ?_, ?_, ?_, ?_⟩
        · intro x xs hx; injection hx with h1 h2; subst h1; subst h2; show c.lo + (c.data.length - lim) = tb + (c.data.length - lim); rw [hc]
        · intro x hx; simp at hx; subst hx; show c.data.drop (c.data.length - lim) ≠ []; exact drop_ne_nil_of_lt (by omega)
        · have hhi : (⟨c.stream, c.lo + (c.data.length - lim), c.data.drop (c.data.length - lim)⟩ : Chunk).hi = c.hi := by simp only [Chunk.hi, List.length_drop]; omega
          show Option.map Chunk.hi (some ⟨c.stream, c.lo + (c.data.length - lim), c.data.drop (c.data.length - lim)⟩) = Option.map Chunk.hi (some c); simp [hhi]
        · intro x hx; injection hx with h1; subst h1; simp [dataOfChunks, sumLen]
      | cons e es =>
        have hc : c.lo = tb := hhead c (e :: es) rfl; by_cases hdrop : c.data.length ≤ sumLen (c :: e :: es) - lim
        · have hhead_tail : ∀ x xs, (e :: es) = x :: xs → x.lo = tb + c.data.length := by intro x xs hx; injection hx with h1 h2; subst h1; subst h2; have h1 : c.hi = e.lo := hcont.1; simp only [Chunk.hi] at h1; omega
          obtain ⟨he1, hc1, hh1, hd1, hl1, hs1⟩ := ih (e :: es) (tb + c.data.length) lim (by simp at hlen ⊢; omega) hlim hcont.2 hhead_tail (fun x hx => hdata x (List.mem_cons_of_mem c hx))
          have hstep : evictGo (fuel + 1) (c :: e :: es) tb lim = evictGo fuel (e :: es) (tb + c.data.length) lim := by simp [evictGo, hle, hdrop]
          rw [hstep]; refine ⟨by simp [he1], hc1, hh1, hd1, hl1, ?_⟩
          intro x hx; rw [hs1 x hx, show dataOfChunks (c :: e :: es) = c.data ++ dataOfChunks (e :: es) from rfl, List.drop_append, List.drop_eq_nil_of_le hdrop, show (sumLen (c :: e :: es) - lim) - c.data.length = sumLen (e :: es) - lim by simp [sumLen]; omega]; simp
        · have hlt : sumLen (c :: e :: es) - lim < c.data.length := by omega
          have hstep : evictGo (fuel + 1) (c :: e :: es) tb lim = (⟨c.stream, c.lo + (sumLen (c :: e :: es) - lim), c.data.drop (sumLen (c :: e :: es) - lim)⟩ :: e :: es, tb + (sumLen (c :: e :: es) - lim)) := by simp [evictGo, hle, hdrop]
          rw [hstep]; refine ⟨by simp, ?_, ?_, ?_, rfl, ?_⟩
          · refine ⟨?_, hcont.2⟩; have h1 : c.hi = e.lo := hcont.1; simp only [Chunk.hi] at h1; simp only [Chunk.hi, List.length_drop]; omega
          · intro x xs hx; injection hx with h1 h2; subst h1; subst h2; show c.lo + (sumLen (c :: e :: es) - lim) = tb + (sumLen (c :: e :: es) - lim); rw [hc]
          · intro x hx; simp at hx; rcases hx with hxh | hxh | hxh
            · rw [hxh]; show c.data.drop (sumLen (c :: e :: es) - lim) ≠ []; exact drop_ne_nil_of_lt hlt
            · rw [hxh]; exact hdata e (by simp)
            · exact hdata x (by simp [hxh])
          · intro x hx; simp at hx
theorem invSat_of_inv {j : Journal} (hj : Inv j) : InvSat j := by
  have hsum := inv_truncated_add_total hj; obtain ⟨hcont, hdata, hhead, -, htb, hcaple, hlast, hbound⟩ := hj
  refine ⟨hcont, hdata, hhead, Or.inl hsum, Or.inl htb, hcaple, ?_, hbound⟩; cases hch : j.chunks with
  | nil => simp [hch, lastChunk] at hlast ⊢; exact hlast
  | cons c cs =>
    obtain ⟨l, hl⟩ := lastChunk_some_of_ne_nil (show j.chunks ≠ [] by simp [hch])
    have hl' : lastChunk (c :: cs) = some l := by simpa [hch] using hl
    have hlast_hi : l.hi = j.next := by rw [hch, hl'] at hlast; exact hlast
    rw [hl']; show l.hi = j.truncatedBefore + totalBytes j; omega
theorem inv_of_invSat_of_next_ne_cap {j : Journal} (hj : InvSat j) (hcap : j.next ≠ CAP) : Inv j := by
  obtain ⟨hcont, hdata, hhead, harm, htb, hcaple, hlast, hbound⟩ := hj
  have hsum : j.truncatedBefore + totalBytes j = j.next := harm.resolve_right hcap
  refine ⟨hcont, hdata, hhead, Or.inl hsum, htb.resolve_right hcap, hcaple, ?_, hbound⟩; cases hl : lastChunk j.chunks with
  | none => rw [hl] at hlast; exact hlast
  | some c => rw [hl] at hlast; have hlast' : c.hi = j.truncatedBefore + totalBytes j := hlast; omega
theorem inv_lastChunk_map_hi {j : Journal} (hj : Inv j) : j.chunks = [] ∨ (lastChunk j.chunks).map Chunk.hi = some j.next := by
  obtain ⟨_, _, _, _, _, _, hlast, _⟩ := hj; cases hch : j.chunks with
  | nil => exact Or.inl rfl
  | cons c cs =>
    refine Or.inr ?_; obtain ⟨l, hl⟩ := lastChunk_some_of_ne_nil (show j.chunks ≠ [] by simp [hch])
    have hl' : lastChunk (c :: cs) = some l := (by simpa [hch] using hl); have hlhi : l.hi = j.next := (by rw [hch, hl'] at hlast; exact hlast)
    rw [hl']; simp [hlhi]
theorem attach_head_lo_tb_of_inv {j : Journal} {s : Stream2} {d : List UInt8} (hj : Inv j) (hd : d ≠ []) :
    ∀ x xs, attachChunks j.chunks s j.next d = x :: xs → x.lo = j.truncatedBefore := by
  have hsum := inv_truncated_add_total hj; have hlastmap := inv_lastChunk_map_hi hj
  obtain ⟨hcont, hdata, hhead, -, -, -, -, -⟩ := hj
  intro x xs hx; cases hch : j.chunks with
  | nil =>
    have hattach_nil : attachChunks j.chunks s j.next d = [⟨s, j.next, d⟩] := by rw [hch]; simp [attachChunks]
    rw [hattach_nil] at hx; injection hx with h1 h2; subst h1; show j.next = j.truncatedBefore; simp [totalBytes, sumLen, hch] at hsum; omega
  | cons c cs =>
    obtain ⟨y, ys, hyattach, hylo⟩ := (attachChunks_struct j.chunks s j.next d hcont hdata hlastmap hd).2.2.2.2.2 c cs hch
    rw [hyattach] at hx; injection hx with h1 h2; subst h1; rw [hylo]; rw [hch] at hhead; exact hhead
theorem append_invSat_of_inv {j : Journal} {s : Stream2} {d : List UInt8} (hj : Inv j) (hlim : 0 < j.limit) : InvSat (append j s d) := by
  by_cases hd : d = []
  · subst hd; simpa [append] using invSat_of_inv hj
  have hsum := inv_truncated_add_total hj; have hattach_last := inv_lastChunk_map_hi hj; have hattach_head_tb := attach_head_lo_tb_of_inv (s := s) hj hd
  obtain ⟨hcont, hdata, hhead, -, htb, hcaple, hlast, -⟩ := hj
  obtain ⟨hattach_ne, hattach_contig, hattach_data, hattach_last_hi, -, -⟩ := attachChunks_struct j.chunks s j.next d hcont hdata hattach_last hd
  obtain ⟨hev_empty, hev_contig, hev_head, hev_data, hev_last, -⟩ := evictGo_struct (attachChunks j.chunks s j.next d).length (attachChunks j.chunks s j.next d) j.truncatedBefore j.limit (Nat.le_refl _) hlim hattach_contig hattach_head_tb hattach_data
  have hev_spec := evictGo_spec (attachChunks j.chunks s j.next d).length (attachChunks j.chunks s j.next d) j.truncatedBefore j.limit (Nat.le_refl _) hlim
  have hsum_attach := attachChunks_sumLen j.chunks s j.next d
  generalize hE : evictGo (attachChunks j.chunks s j.next d).length (attachChunks j.chunks s j.next d) j.truncatedBefore j.limit = E
  rw [hE] at hev_empty hev_contig hev_head hev_data hev_last hev_spec
  have htbsum : E.2 + sumLen E.1 = j.next + d.length := by simp only [totalBytes] at hsum; omega
  have hsat_cases : satAdd j.next d.length = CAP ∨ satAdd j.next d.length = j.next + d.length := by
    by_cases hc : CAP ≤ j.next
    · exact Or.inl (by simp [satAdd, show j.next = CAP by omega])
    by_cases hle : CAP ≤ j.next + d.length
    · exact Or.inl (by simp [satAdd, hc, Nat.min_eq_left hle])
    · exact Or.inr (by simp [satAdd, hc, Nat.min_eq_right (by omega : j.next + d.length ≤ CAP)])
  have hnext_le : satAdd j.next d.length ≤ CAP := by
    by_cases hc : CAP ≤ j.next
    · simp [satAdd, hc]; exact hcaple
    · simp [satAdd, hc]; omega
  have hres_ne : E.1 ≠ [] := by intro hbad; exact hattach_ne (hev_empty.mp hbad)
  have happ : append j s d = ⟨E.1, E.2, satAdd j.next d.length, j.limit⟩ := by simp [append, hd, hE]
  rw [happ]; refine ⟨hev_contig, hev_data, ?_, ?_, ?_, hnext_le, ?_, Or.inl hev_spec.2⟩
  · obtain ⟨x, xs, hx⟩ := List.exists_cons_of_ne_nil hres_ne; rw [hx]; exact hev_head x xs hx
  · rcases hsat_cases with h | h
    · exact Or.inr h
    · exact Or.inl (by rw [h]; exact htbsum)
  · rcases hsat_cases with h | h
    · exact Or.inr h
    · refine Or.inl ?_; show E.2 ≤ satAdd j.next d.length; rw [h]; omega
  · obtain ⟨l, hl⟩ := lastChunk_some_of_ne_nil hres_ne; rw [hl]
    have hlast_world : l.hi = j.next + d.length := by rw [hl, hattach_last_hi] at hev_last; simpa using hev_last
    show l.hi = E.2 + sumLen E.1; omega
theorem append_preserves_invSat {j : Journal} {s : Stream2} {d : List UInt8} (hj : InvSat j) (hnext : j.next ≠ CAP) (hlim : 0 < j.limit) : InvSat (append j s d) := append_invSat_of_inv (inv_of_invSat_of_next_ne_cap hj hnext) hlim
theorem append_inv_or_saturated {j : Journal} {s : Stream2} {d : List UInt8} (hj : Inv j) (hlim : 0 < j.limit) :
    Inv (append j s d) ∨ (append j s d).next = CAP ∨ d = [] := by
  by_cases hd : d = []
  · exact Or.inr (Or.inr hd)
  by_cases hc : (append j s d).next = CAP
  · exact Or.inr (Or.inl hc)
  · exact Or.inl (inv_of_invSat_of_next_ne_cap (append_invSat_of_inv hj hlim) hc)
def capJournal : Journal := ⟨[⟨Stream2.stdout, CAP - 1, [1]⟩], CAP - 1, CAP, 10⟩
theorem inv_capJournal : Inv capJournal := by
  have hcap : 1 ≤ CAP := by decide
  refine ⟨trivial, by simp [capJournal], rfl, Or.inl ?_, ?_, Nat.le_refl _, ?_, by simp [capJournal, totalBytes, sumLen]⟩ <;> simp [capJournal, totalBytes, sumLen, lastChunk, Chunk.hi] <;> omega
theorem append_capJournal_eq : append capJournal Stream2.stderr [2] = ⟨[⟨Stream2.stdout, CAP - 1, [1]⟩, ⟨Stream2.stderr, CAP, [2]⟩], CAP - 1, CAP, 10⟩ := by decide
theorem not_inv_append_capJournal : ¬ Inv (append capJournal Stream2.stderr [2]) := by
  intro h; obtain ⟨_, _, _, _, _, _, hlast, _⟩ := h; rw [append_capJournal_eq] at hlast; simp [lastChunk, Chunk.hi] at hlast
theorem append_singleton_bound {j : Journal} {s : Stream2} {d : List UInt8} (hj : Inv j) (hd : d ≠ []) (hlim : 0 < j.limit)
    (h1 : (append j s d).chunks.length = 1) :
    ∃ c, (append j s d).chunks = [c] ∧ c.data.length ≤ j.limit ∧
      c.data = (globalData j ++ d).drop (totalBytes j + d.length - j.limit) ∧ c.data.length = min j.limit (totalBytes j + d.length) := by
  obtain ⟨c, hc⟩ := List.length_eq_one_iff.mp h1; have hsum := inv_truncated_add_total hj
  have hattach_last := inv_lastChunk_map_hi hj; have hattach_head_tb := attach_head_lo_tb_of_inv (s := s) hj hd
  obtain ⟨hcont, hdata, hhead, -, -, -, hlast, -⟩ := hj
  obtain ⟨-, hattach_contig, hattach_data, -, hattach_content, -⟩ := attachChunks_struct j.chunks s j.next d hcont hdata hattach_last hd
  obtain ⟨-, -, -, -, -, hev_single⟩ := evictGo_struct (attachChunks j.chunks s j.next d).length (attachChunks j.chunks s j.next d) j.truncatedBefore j.limit (Nat.le_refl _) hlim hattach_contig hattach_head_tb hattach_data
  have happ_chunks : (append j s d).chunks = (evictGo (attachChunks j.chunks s j.next d).length (attachChunks j.chunks s j.next d) j.truncatedBefore j.limit).1 := by simp [append, hd]
  have hdata := hev_single c (by rw [← happ_chunks]; exact hc); rw [hattach_content] at hdata
  have hsum_attach : sumLen (attachChunks j.chunks s j.next d) = totalBytes j + d.length := by simp [totalBytes, attachChunks_sumLen]
  rw [hsum_attach] at hdata; have hgloblen : (dataOfChunks j.chunks).length = totalBytes j := by simp [dataOfChunks, totalBytes, sumLen, List.length_flatMap]
  refine ⟨c, hc, ?_, hdata, ?_⟩
  · rw [hdata, List.length_drop, List.length_append, hgloblen]; omega
  · rw [hdata, List.length_drop, List.length_append, hgloblen]; omega
theorem append_singleton_empty_bound {s : Stream2} {d : List UInt8} {limit : Nat} (hd : d ≠ []) (hlim : 0 < limit) :
    ∃ c, (append ⟨[], 0, 0, limit⟩ s d).chunks = [c] ∧ c.data = d.drop (d.length - limit) ∧ c.data.length ≤ limit := by
  have hinv : Inv (⟨[], 0, 0, limit⟩ : Journal) := by refine ⟨trivial, by simp, rfl, Or.inl ?_, by simp, by simp, rfl, Or.inl ?_⟩ <;> simp [totalBytes, sumLen]
  have hlen : (append ⟨[], 0, 0, limit⟩ s d).chunks.length = 1 := by by_cases hle : d.length ≤ limit <;> simp [append, hd, attachChunks, evictGo, sumLen, hle, show limit ≠ 0 by omega]
  obtain ⟨c, hc, hle, hdata, -⟩ := append_singleton_bound hinv hd hlim hlen
  refine ⟨c, hc, ?_, hle⟩; simpa [globalData, dataOfChunks, totalBytes, sumLen] using hdata
end Rc.JournalContent
