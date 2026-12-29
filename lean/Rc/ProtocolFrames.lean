/-
ProtocolFrames: JSON-wire fragmentation/reassembly replacing
`pkg/protocol/frames.go`. V1 wire model: a message is a `ByteArray` of
at most `MessageLimit` bytes; `encode` splits it into ordered
`Fragment`s {payload ≤ `FragmentBytes`, last : Bool} (true only on the
final fragment). No message ID in v1: boundaries are the `last` flag
plus decoder resets (splice-safe hygiene, not interleaving detection).
Splitting is on raw bytes — UTF-8 boundary handling is a shim/client
concern; only the reassembled bytes are guaranteed valid UTF-8.

Go bug fixed: Go `Accept` retained `pending` when `json.Unmarshal`
failed, poisoning the next message with stale bytes. Here *every*
error path (oversize, overflow, `acceptError` parse failure) resets it.

Theorems: `decoder_pending_bound`, `encode_fragments_bounded`,
`encode_decode_roundtrip` (full: fold `accept` via `decodeAll` over
`encode m` from the empty decoder returns exactly `m`),
`error_resets_pending` (+ `acceptError_resets`, `accept_overWire_resets`,
`accept_overflow_resets`).
Axiom deps: standard Lean axioms only (`propext`, `Quot.sound`,
`Classical.choice`) where any; no `Rc.FFI` axiom is used.

TODO proofs (not faked): stream-level `decodeAll` over concatenated
messages (here: exactly one message, stops at completion/error); JSON
serialization of `Fragment` in the shim + serialized-size proof vs
`WireLimit` (here wire size = `payload.size`); structural lemmas
(nonempty fragments; `last` exactly on final) not needed above.
-/
import Rc.Effects

namespace Rc.ProtocolFrames

/-- Byte-size limits: one wire frame, one encoded fragment, one message. -/
def WireLimit : Nat := 49152
def FragmentBytes : Nat := 8192
def MessageLimit : Nat := 1048576

/-- One wire fragment: a byte payload and whether it ends the message. -/
structure Fragment where
  payload : ByteArray
  last : Bool
deriving DecidableEq

/-- Reassembly state. Invariant: `pending.size ≤ MessageLimit`. -/
structure Decoder where
  pending : ByteArray

/-- The fresh decoder: nothing pending. -/
def Decoder.empty : Decoder := ⟨ByteArray.empty⟩

/-- Outcome of one `accept` step. Only `incomplete` carries retained
bytes; `complete` and `error` always carry the empty decoder. -/
inductive AcceptResult where
  | incomplete (d : Decoder)
  | complete (d : Decoder) (message : ByteArray)
  | error (d : Decoder)

/-- The decoder state after an `accept` step, whatever the outcome. -/
def AcceptResult.decoder : AcceptResult → Decoder
  | .incomplete d => d
  | .complete d _ => d
  | .error d => d

/-- Feed one fragment: oversize or message-overflow → error + pending
RESET; else append (empty non-last allowed), `last` completes + RESET. -/
def accept (d : Decoder) (f : Fragment) : AcceptResult :=
  if f.payload.size > WireLimit then
    .error Decoder.empty
  else if d.pending.size + f.payload.size > MessageLimit then
    .error Decoder.empty
  else if f.last then
    .complete Decoder.empty (d.pending ++ f.payload)
  else
    .incomplete ⟨d.pending ++ f.payload⟩

/-- Wire parse-failure path (invalid JSON in Go): pending RESET — the
fix for the Go bug where a failed unmarshal retained stale bytes. -/
def acceptError (_d : Decoder) : AcceptResult :=
  .error Decoder.empty

/-- Split a message into ≤`FragmentBytes` fragments on raw bytes. -/
def encodeAux (m : ByteArray) : List Fragment :=
  if _h : m.size ≤ FragmentBytes then
    [{ payload := m, last := true }]
  else
    { payload := m.extract 0 FragmentBytes, last := false } ::
      encodeAux (m.extract FragmentBytes m.size)
termination_by m.size
decreasing_by
  have hpos : 0 < FragmentBytes := by decide
  simp only [ByteArray.size_extract, Nat.min_self]
  omega

/-- Encode as ordered fragments, or `none` if over `MessageLimit`. -/
def encode (m : ByteArray) : Option (List Fragment) :=
  if m.size > MessageLimit then none else some (encodeAux m)

/-- Fold `accept` over fragments, decoding exactly one message: stops
at first completion (returns it) or first error (flagged `true`). -/
def decodeAll : Decoder → List Fragment → Decoder × Option ByteArray × Bool
  | d, [] => (d, none, false)
  | d, f :: fs =>
      match accept d f with
      | .incomplete d' => decodeAll d' fs
      | .complete d' msg => (d', some msg, false)
      | .error d' => (d', none, true)

/-- One produced fragment always fits in one wire frame. -/
private theorem fragmentBytes_le_wireLimit : FragmentBytes ≤ WireLimit := by decide

/-- Size of the first `FragmentBytes` bytes of a message longer than that. -/
private theorem extract_head_size {m : ByteArray} (h : FragmentBytes < m.size) :
    (m.extract 0 FragmentBytes).size = FragmentBytes := by
  simp [ByteArray.size_extract, Nat.min_eq_left (Nat.le_of_lt h)]

/-- Size of everything after the first `FragmentBytes` bytes. -/
private theorem extract_tail_size {m : ByteArray} (_h : FragmentBytes < m.size) :
    (m.extract FragmentBytes m.size).size = m.size - FragmentBytes := by
  simp [ByteArray.size_extract]

/-- Head and tail fragments reassemble to the whole message. -/
private theorem extract_head_append_tail {m : ByteArray}
    (h : FragmentBytes ≤ m.size) :
    m.extract 0 FragmentBytes ++ m.extract FragmentBytes m.size = m :=
  (ByteArray.extract_eq_extract_append_extract FragmentBytes
    (Nat.zero_le _) h).symm.trans ByteArray.extract_zero_size

/-- `accept` preserves the pending bound (retained branch is guarded). -/
theorem decoder_pending_bound (d : Decoder) (f : Fragment)
    (_hd : d.pending.size ≤ MessageLimit) :
    (accept d f).decoder.pending.size ≤ MessageLimit := by
  by_cases h1 : f.payload.size > WireLimit
  · simp [accept, h1, AcceptResult.decoder, Decoder.empty]
  · by_cases h2 : d.pending.size + f.payload.size > MessageLimit
    · simp [accept, h1, h2, AcceptResult.decoder, Decoder.empty]
    · by_cases h3 : f.last = true
      · simp [accept, h1, h2, h3, AcceptResult.decoder, Decoder.empty]
      · have hle : d.pending.size + f.payload.size ≤ MessageLimit :=
          Nat.le_of_not_gt h2
        simp only [accept, ite_eq_right h1, ite_eq_right h2, ite_eq_right h3,
          AcceptResult.decoder]
        show (d.pending ++ f.payload).size ≤ MessageLimit
        rw [ByteArray.size_append]
        exact hle

/-- Every error outcome of `accept` carries the empty decoder. -/
theorem error_resets_pending (d : Decoder) (f : Fragment) (d' : Decoder)
    (h : accept d f = .error d') : d'.pending = ByteArray.empty := by
  by_cases h1 : f.payload.size > WireLimit
  · simp only [accept, ite_eq_left h1] at h
    injection h with h'
    subst h'
    rfl
  · by_cases h2 : d.pending.size + f.payload.size > MessageLimit
    · simp only [accept, ite_eq_right h1, ite_eq_left h2] at h
      injection h with h'
      subst h'
      rfl
    · by_cases h3 : f.last = true
      · simp [accept, h1, h2, h3] at h
      · simp [accept, h1, h2, h3] at h

/-- The parse-failure event always resets pending. -/
theorem acceptError_resets (d : Decoder) :
    acceptError d = .error Decoder.empty ∧
      (acceptError d).decoder.pending = ByteArray.empty := by
  simp [acceptError, AcceptResult.decoder, Decoder.empty]

/-- An oversize fragment is rejected and resets pending. -/
theorem accept_overWire_resets (d : Decoder) (f : Fragment)
    (h : WireLimit < f.payload.size) :
    accept d f = .error Decoder.empty := by
  simp [accept, h]

/-- A fragment overflowing `MessageLimit` is rejected, pending reset. -/
theorem accept_overflow_resets (d : Decoder) (f : Fragment)
    (h1 : f.payload.size ≤ WireLimit)
    (h2 : MessageLimit < d.pending.size + f.payload.size) :
    accept d f = .error Decoder.empty := by
  simp [accept, Nat.not_lt.mpr h1, h2]

/-- Every fragment from `encodeAux` is at most `FragmentBytes` bytes. -/
theorem encodeAux_fragments_bounded (m : ByteArray) (f : Fragment)
    (hf : f ∈ encodeAux m) : f.payload.size ≤ FragmentBytes := by
  induction m using encodeAux.induct with
  | case1 m hle =>
      rw [encodeAux.eq_1, dite_eq_left hle] at hf
      simp only [List.mem_singleton] at hf
      subst hf
      exact hle
  | case2 m hgt ih =>
      have hlt : FragmentBytes < m.size := Nat.lt_of_not_ge hgt
      rw [encodeAux.eq_1, dite_eq_right hgt] at hf
      simp only [List.mem_cons] at hf
      cases hf with
      | inl hf =>
          subst hf
          show (m.extract 0 FragmentBytes).size ≤ FragmentBytes
          rw [extract_head_size hlt]
          omega
      | inr hf => exact ih hf

/-- Every fragment from `encode` is at most `FragmentBytes` bytes. -/
theorem encode_fragments_bounded (m : ByteArray) (fs : List Fragment)
    (f : Fragment) (h : encode m = some fs) (hf : f ∈ fs) :
    f.payload.size ≤ FragmentBytes := by
  by_cases hgt : m.size > MessageLimit
  · simp [encode, hgt] at h
  · simp only [encode, ite_eq_right hgt, Option.some.injEq] at h
    subst h
    exact encodeAux_fragments_bounded m f hf

/-- Generalized roundtrip: from any pending prefix `p` with
`p.size + m.size ≤ MessageLimit`, decoding `encodeAux m` yields `p ++ m`. -/
theorem decodeAll_encodeAux (p m : ByteArray)
    (h : p.size + m.size ≤ MessageLimit) :
    decodeAll ⟨p⟩ (encodeAux m) =
      (Decoder.empty, some (p ++ m), false) := by
  induction m using encodeAux.induct generalizing p with
  | case1 m hle =>
      have hwire : m.size ≤ WireLimit := by
        have h2 := fragmentBytes_le_wireLimit
        omega
      have henc : encodeAux m = [⟨m, true⟩] := by
        rw [encodeAux.eq_1, dite_eq_left hle]
      have hacc : accept ⟨p⟩ ⟨m, true⟩ =
          .complete Decoder.empty (p ++ m) := by
        simp [accept, Nat.not_lt.mpr hwire, Nat.not_lt.mpr h]
      rw [henc, decodeAll, hacc]
  | case2 m hgt ih =>
      have hlt : FragmentBytes < m.size := Nat.lt_of_not_ge hgt
      have hhead : (m.extract 0 FragmentBytes).size = FragmentBytes :=
        extract_head_size hlt
      have htail : (m.extract FragmentBytes m.size).size =
          m.size - FragmentBytes := extract_tail_size hlt
      have hsplit := extract_head_append_tail (Nat.le_of_lt hlt)
      have hwire : (m.extract 0 FragmentBytes).size ≤ WireLimit := by
        rw [hhead]; exact fragmentBytes_le_wireLimit
      have hfit : p.size + (m.extract 0 FragmentBytes).size ≤
          MessageLimit := by
        rw [hhead]; omega
      have henc : encodeAux m =
          ⟨m.extract 0 FragmentBytes, false⟩ ::
            encodeAux (m.extract FragmentBytes m.size) := by
        rw [encodeAux.eq_1, dite_eq_right hgt]
      have hmin : min FragmentBytes m.size = FragmentBytes :=
        Nat.min_eq_left (Nat.le_of_lt hlt)
      have hfit' : p.size + FragmentBytes ≤ MessageLimit := by omega
      have hacc : accept ⟨p⟩ ⟨m.extract 0 FragmentBytes, false⟩ =
          .incomplete ⟨p ++ m.extract 0 FragmentBytes⟩ := by
        simp [accept, hmin, Nat.not_lt.mpr fragmentBytes_le_wireLimit,
          Nat.not_lt.mpr hfit']
      have hbound : (p ++ m.extract 0 FragmentBytes).size +
          (m.extract FragmentBytes m.size).size ≤ MessageLimit := by
        simp only [ByteArray.size_append]
        rw [hhead, htail]
        omega
      have ih' := ih (p ++ m.extract 0 FragmentBytes) hbound
      rw [henc, decodeAll, hacc]
      show decodeAll ⟨p ++ m.extract 0 FragmentBytes⟩
          (encodeAux (m.extract FragmentBytes m.size)) =
        (Decoder.empty, some (p ++ m), false)
      rw [ih', ByteArray.append_assoc, hsplit]

/-- Full roundtrip: folding `accept` over `encode m` from the empty
decoder completes with exactly `m`, no error, nothing pending. -/
theorem encode_decode_roundtrip (m : ByteArray)
    (h : m.size ≤ MessageLimit) :
    ∃ fs, encode m = some fs ∧
      decodeAll Decoder.empty fs = (Decoder.empty, some m, false) := by
  refine ⟨encodeAux m, ?_, ?_⟩
  · simp [encode, Nat.not_lt.mpr h]
  · show decodeAll ⟨ByteArray.empty⟩ (encodeAux m) =
      (Decoder.empty, some m, false)
    have hall := decodeAll_encodeAux ByteArray.empty m (by simpa using h)
    rw [hall]
    simp [Decoder.empty]

end Rc.ProtocolFrames
