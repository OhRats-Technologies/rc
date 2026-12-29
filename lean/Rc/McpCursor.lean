import Rc.Journal
/-!
MCP output cursor/coalescing algebra, correct form (fixes scouted C2/C3/C5):
merge-before-encode, start-cursor convention, no cross-stream coalescing.
Adjacent same-stream *contiguous* raw chunks merge first (bytes concatenated);
the text/base64 decision is taken once on merged bytes. Encoding per chunk and
joining payloads is wrong for base64 (per-chunk padding;
`base64_concat_counterexample`) and can split multi-byte UTF-8 across chunks.
Cursors match `Rc.Journal` START convention: chunk covers `[lo, lo+len)`,
`cursorOf c = c.hi`, merged chunk keeps first `lo`/`stream`, cursor = last `hi`.
Only `Stream2` coalesces, never across streams. `readPage` layers encoding on
`Journal.read`, so page `nextCursor`/`more`/`truncatedBefore` are the journal's.
Text decision uses core `String.fromUTF8?`; its byte-roundtrip is not pinned
here and enters `coalesce_preserves_bytes_of_decode` as a hypothesis (likewise
any caller base64 decoder). Bytes are `List UInt8`, as in `Rc.Journal`.
TODO proofs: `base64Decode` + decode∘encode=id (encoder+length proved);
text roundtrip `fromUTF8? bs = some s → s.toUTF8 bytes = bs`; whole-run
merged-segment last cursor (pair/head forms proved).
-/
namespace Rc.McpCursor
/-- Raw pre-encoding chunk (`Journal.Chunk`); `lo` retained for contiguity. -/
abbrev RawChunk := Journal.Chunk
/-- Start-cursor end of a raw chunk; equals `Journal.Chunk.hi`. -/
def cursorOf (c : RawChunk) : Nat := c.lo + c.data.length
theorem cursorOf_eq_hi (c : RawChunk) : cursorOf c = c.hi := rfl
/-- Merge `b :: rest` onto `acc` when same-stream and contiguous. -/
def mergeFrom (acc : RawChunk) : List RawChunk → List RawChunk
  | [] => [acc]
  | b :: rest =>
    if acc.stream = b.stream ∧ acc.hi = b.lo then
      mergeFrom ⟨acc.stream, acc.lo, acc.data ++ b.data⟩ rest
    else acc :: mergeFrom b rest
/-- Coalesce adjacent same-stream contiguous raw chunks. -/
def mergeRaw : List RawChunk → List RawChunk
  | [] => []
  | a :: rest => mergeFrom a rest
theorem mergeFrom_flatMap_data : ∀ (bs : List RawChunk) (acc : RawChunk),
    (mergeFrom acc bs).flatMap (fun c => c.data) = acc.data ++ bs.flatMap (fun c => c.data) := by
  intro bs
  induction bs with
  | nil => intro acc; simp [mergeFrom]
  | cons b rest ih =>
    intro acc
    by_cases h : acc.stream = b.stream ∧ acc.hi = b.lo
    · have step : mergeFrom acc (b :: rest) = mergeFrom ⟨acc.stream, acc.lo, acc.data ++ b.data⟩ rest := by simp [mergeFrom, h]
      rw [step, ih]; simp [List.append_assoc]
    · have step : mergeFrom acc (b :: rest) = acc :: mergeFrom b rest := by simp [mergeFrom, h]
      rw [step]; simp only [List.flatMap_cons]; rw [ih]
/-- Raw-merge byte equality (unconditional: contiguity/same-stream only gate
whether merging fires, so it holds under those hypotheses too). -/
theorem coalesce_preserves_bytes (cs : List RawChunk) :
    (mergeRaw cs).flatMap (fun c => c.data) = cs.flatMap (fun c => c.data) := by
  cases cs with
  | nil => rfl
  | cons a rest =>
    have h : mergeRaw (a :: rest) = mergeFrom a rest := rfl
    rw [h, mergeFrom_flatMap_data]; rfl
theorem mergeFrom_head : ∀ (bs : List RawChunk) (acc c : RawChunk) (cs : List RawChunk),
    mergeFrom acc bs = c :: cs → c.stream = acc.stream ∧ c.lo = acc.lo := by
  intro bs
  induction bs with
  | nil =>
    intro acc c cs h
    have hstep : mergeFrom acc [] = [acc] := rfl
    rw [hstep] at h
    have h1 : acc = c := by simp only [List.cons.injEq] at h; exact h.1
    exact ⟨by rw [← h1], by rw [← h1]⟩
  | cons b rest ih =>
    intro acc c cs h
    by_cases hm : acc.stream = b.stream ∧ acc.hi = b.lo
    · have step : mergeFrom acc (b :: rest) = mergeFrom ⟨acc.stream, acc.lo, acc.data ++ b.data⟩ rest := by simp [mergeFrom, hm]
      rw [step] at h
      obtain ⟨h1, h2⟩ := ih _ _ _ h
      exact ⟨h1, h2⟩
    · have step : mergeFrom acc (b :: rest) = acc :: mergeFrom b rest := by simp [mergeFrom, hm]
      rw [step] at h
      have h1 : acc = c := by simp only [List.cons.injEq] at h; exact h.1
      exact ⟨by rw [← h1], by rw [← h1]⟩
/-- The first merged chunk keeps the first chunk's `lo`. -/
theorem merged_lo_first {a : RawChunk} {cs : List RawChunk} {c : RawChunk} {rest : List RawChunk}
    (h : mergeRaw (a :: cs) = c :: rest) : c.lo = a.lo := by
  have h' : mergeFrom a cs = c :: rest := h
  exact (mergeFrom_head cs a c rest h').2
/-- Different streams are never merged: head chunk emitted intact. -/
theorem no_cross_stream_merge {a b : RawChunk} {rest : List RawChunk} (hne : a.stream ≠ b.stream) :
    mergeFrom a (b :: rest) = a :: mergeFrom b rest := by simp [mergeFrom, hne]
/-- One merge step: `lo` is first's, cursor is second's `hi`. -/
theorem merged_pair {a b : RawChunk} (h : a.stream = b.stream ∧ a.hi = b.lo) :
    (⟨a.stream, a.lo, a.data ++ b.data⟩ : RawChunk).lo = a.lo ∧
    cursorOf ⟨a.stream, a.lo, a.data ++ b.data⟩ = cursorOf b := by
  have hhi : a.lo + a.data.length = b.lo := h.2
  refine ⟨rfl, ?_⟩
  simp only [cursorOf, List.length_append]
  omega
theorem mergeFrom_length_le : ∀ (bs : List RawChunk) (acc : RawChunk),
    (mergeFrom acc bs).length ≤ bs.length + 1 := by
  intro bs
  induction bs with
  | nil => intro acc; simp [mergeFrom]
  | cons b rest ih =>
    intro acc
    by_cases h : acc.stream = b.stream ∧ acc.hi = b.lo
    · have step : mergeFrom acc (b :: rest) = mergeFrom ⟨acc.stream, acc.lo, acc.data ++ b.data⟩ rest := by simp [mergeFrom, h]
      rw [step]; have h1 := ih ⟨acc.stream, acc.lo, acc.data ++ b.data⟩; simp at h1 ⊢; omega
    · have step : mergeFrom acc (b :: rest) = acc :: mergeFrom b rest := by simp [mergeFrom, h]
      rw [step]; have h1 := ih b; simp at h1 ⊢; omega
theorem mergeRaw_length_le (cs : List RawChunk) : (mergeRaw cs).length ≤ cs.length := by
  cases cs with
  | nil => simp [mergeRaw]
  | cons a rest =>
    have h : mergeRaw (a :: rest) = mergeFrom a rest := rfl
    rw [h]; have h1 := mergeFrom_length_le rest a; simp at h1 ⊢; omega
/-- Base64 alphabet index → char (indices ≥64 (only `/` fall-through) unused
by the encoder, which feeds only `< 64`). -/
def b64Char (n : Nat) : Char :=
  if n < 26 then Char.ofNat (65 + n)
  else if n < 52 then Char.ofNat (97 + (n - 26))
  else if n < 62 then Char.ofNat (48 + (n - 52))
  else if n = 62 then '+' else '/'
def b64Quad3 (a b c : UInt8) : List Char :=
  [b64Char (a.toNat / 4), b64Char ((a.toNat % 4) * 16 + b.toNat / 16),
   b64Char ((b.toNat % 16) * 4 + c.toNat / 64), b64Char (c.toNat % 64)]
def b64Quad2 (a b : UInt8) : List Char :=
  [b64Char (a.toNat / 4), b64Char ((a.toNat % 4) * 16 + b.toNat / 16), b64Char ((b.toNat % 16) * 4), '=']
def b64Quad1 (a : UInt8) : List Char :=
  [b64Char (a.toNat / 4), b64Char ((a.toNat % 4) * 16), '=', '=']
/-- Grouped-by-3 encoder with explicit fuel (proof-friendly). -/
def b64CharsGo : Nat → List UInt8 → List Char
  | 0, _ => []
  | _ + 1, [] => []
  | _ + 1, [a] => b64Quad1 a
  | _ + 1, a :: b :: [] => b64Quad2 a b
  | fuel + 1, a :: b :: c :: rest => b64Quad3 a b c ++ b64CharsGo fuel rest
def b64Chars (bs : List UInt8) : List Char := b64CharsGo bs.length bs
/-- Standard padded base64 encoding. -/
def base64Encode (bs : List UInt8) : String := String.ofList (b64Chars bs)
theorem b64CharsGo_length : ∀ (fuel : Nat) (bs : List UInt8),
    bs.length ≤ fuel → (b64CharsGo fuel bs).length = ((bs.length + 2) / 3) * 4 := by
  intro fuel
  induction fuel with
  | zero =>
    intro bs h
    cases bs with
    | nil => simp [b64CharsGo]
    | cons a bs => simp at h
  | succ fuel ih =>
    intro bs hlen
    cases bs with
    | nil => simp [b64CharsGo]
    | cons a bs =>
      cases bs with
      | nil => simp [b64CharsGo, b64Quad1]
      | cons b bs =>
        cases bs with
        | nil => simp [b64CharsGo, b64Quad2]
        | cons c rest =>
          have ih' := ih rest (by simp at hlen ⊢; omega)
          have step : b64CharsGo (fuel + 1) (a :: b :: c :: rest) = b64Quad3 a b c ++ b64CharsGo fuel rest := by simp [b64CharsGo]
          rw [step]
          simp only [List.length_append, b64Quad3, ih']
          simp
          omega
theorem base64Encode_length (bs : List UInt8) :
    (base64Encode bs).length = ((bs.length + 2) / 3) * 4 := by
  have h := b64CharsGo_length bs.length bs (Nat.le_refl _)
  simp [base64Encode, b64Chars, h]
/-- Go bug in miniature: padding is per-encoding, so joining per-chunk
encodings ≠ encoding joined bytes. Merge raw first, encode once. -/
theorem base64_concat_counterexample :
    base64Encode [0x61] ++ base64Encode [0x62] ≠ base64Encode [0x61, 0x62] := by decide
inductive Encoding where | text | base64
deriving DecidableEq, Repr
structure McpChunk where
  stream : Journal.Stream2
  lo : Nat
  encoding : Encoding
  payload : String
deriving DecidableEq, Repr
/-- Core UTF-8 decode used for the text/base64 decision. -/
def utf8Decode (bs : List UInt8) : Option String := String.fromUTF8? ⟨bs.toArray⟩
/-- Encode one (already merged) raw chunk: text iff valid UTF-8. -/
def encodeChunk (c : RawChunk) : McpChunk :=
  match utf8Decode c.data with
  | some s => ⟨c.stream, c.lo, .text, s⟩
  | none => ⟨c.stream, c.lo, .base64, base64Encode c.data⟩
/-- Merge raw bytes first, then encode each merged chunk once. -/
def encodeChunks (cs : List Journal.Chunk) : List McpChunk := (mergeRaw cs).map encodeChunk
theorem encodeChunk_lo (c : RawChunk) : (encodeChunk c).lo = c.lo := by
  cases h : utf8Decode c.data <;> simp [encodeChunk, h]
theorem encodeChunk_stream (c : RawChunk) : (encodeChunk c).stream = c.stream := by
  cases h : utf8Decode c.data <;> simp [encodeChunk, h]
theorem encodeChunk_text {c : RawChunk} {s : String} (h : utf8Decode c.data = some s) :
    (encodeChunk c).encoding = .text ∧ (encodeChunk c).payload = s := by simp [encodeChunk, h]
theorem encodeChunk_base64 {c : RawChunk} (h : utf8Decode c.data = none) :
    (encodeChunk c).encoding = .base64 ∧ (encodeChunk c).payload = base64Encode c.data := by
  simp [encodeChunk, h]
theorem encodeChunks_length_le (cs : List Journal.Chunk) : (encodeChunks cs).length ≤ cs.length := by
  have h := mergeRaw_length_le cs
  simpa [encodeChunks] using h
/-- Payload-level preservation under a caller decoder inverting `encodeChunk`
(text-roundtrip/base64-decode hypotheses live in `hdec`). -/
theorem coalesce_preserves_bytes_of_decode {decode : McpChunk → List UInt8}
    (hdec : ∀ c, decode (encodeChunk c) = c.data) (cs : List Journal.Chunk) :
    ((encodeChunks cs).map decode).flatten = cs.flatMap (fun c => c.data) := by
  have hmap : (encodeChunks cs).map decode = (mergeRaw cs).map (fun c => c.data) := by
    simp [encodeChunks, List.map_map, hdec]
  have hflat : ∀ l : List RawChunk, (l.map (fun c => c.data)).flatten = l.flatMap (fun c => c.data) := by
    intro l
    induction l with
    | nil => rfl
    | cons a l ih => simp [ih]
  rw [hmap, hflat]
  exact coalesce_preserves_bytes cs
structure Page where
  chunks : List McpChunk
  nextCursor : Nat
  more : Bool
  truncatedBefore : Nat
deriving DecidableEq, Repr
/-- One MCP output page: `Journal.read` plus merge-then-encode. -/
def readPage (j : Journal.Journal) (cursor maxBytes : Nat) : Page :=
  let r := Journal.read j cursor maxBytes
  ⟨encodeChunks r.chunks, r.nextCursor, r.more, r.truncatedBefore⟩
theorem readPage_truncatedBefore (j : Journal.Journal) (cursor maxBytes : Nat) :
    (readPage j cursor maxBytes).truncatedBefore = j.truncatedBefore := rfl
theorem readPage_nextCursor (j : Journal.Journal) (cursor maxBytes : Nat) :
    (readPage j cursor maxBytes).nextCursor = (Journal.read j cursor maxBytes).nextCursor := rfl
theorem page_nextCursor_monotone {j : Journal.Journal} {cursor maxBytes : Nat}
    (hne : (readPage j cursor maxBytes).chunks ≠ []) :
    max cursor (readPage j cursor maxBytes).truncatedBefore ≤ (readPage j cursor maxBytes).nextCursor := by
  have hJ : (Journal.read j cursor maxBytes).chunks ≠ [] := by
    intro hempty
    apply hne
    simp [readPage, encodeChunks, mergeRaw, hempty]
  have hs := Journal.read_nextCursor_correct (j := j) (cursor := cursor) (maxBytes := maxBytes) hJ
  have hnc2 : (readPage j cursor maxBytes).nextCursor
      = max cursor j.truncatedBefore + (Journal.readGo j.chunks (max cursor j.truncatedBefore) maxBytes).2 := rfl
  rw [readPage_truncatedBefore, hnc2]
  omega
/-- `structuredContent` keys: required ⊆ actual ⊆ declared. (Extra error
fields = caller includes them in `declared`.) -/
def validateStructured (declared required actual : List String) : Bool :=
  decide ((∀ f ∈ required, f ∈ actual) ∧ (∀ f ∈ actual, f ∈ declared))
theorem validateStructured_iff {declared required actual : List String} :
    validateStructured declared required actual = true ↔
    (∀ f ∈ required, f ∈ actual) ∧ (∀ f ∈ actual, f ∈ declared) := by simp [validateStructured]
end Rc.McpCursor
