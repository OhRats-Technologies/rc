import Rc.FFI
import Rc.Effects
/-!
Encrypted control endpoints (`Rc.ControlSession`). Both strict and buffered modes enforce the
frame sequence on *every* frame (fixing the old CLI no-sequence-check bug): `openExact` dispatches
only `seq = recvSeq` after successful AEAD open and increments only then — the Go Node accepted
the sequence pre-auth; here mismatch/failure closes the endpoint, `recvSeq` unchanged. One
`Endpoint` serves both modes (strict = `openExact`, queue untouched); buffered `queue` holds
verified `(seq, pt)` sorted, ≤`window` ahead, decrypted at enqueue. (Sketch said `List Nat`;
seqs alone cannot carry plaintexts out.) Nonce `⟨dirByte,0,0,0⟩ ++ be64 seq`, AAD
`"rc-frame-v1" ++ session ++ newline ++ seq ++ newline ++ dirLabel`; `deriveKey` = HKDF-SHA256
(salt `sha256 challenge`, static‖ephemeral X25519, info, 32).
TODO proofs: unconditional `no_reflection` (needs AEAD-uniqueness axiom absent from `Rc.FFI`;
conditional form proved); AAD injectivity (no UTF-8 append-injectivity in core); `insertQueued`
sortedness + `drainQueue` completeness under sorted invariant; `deriveKey`/X25519 lengths.
-/
namespace Rc.ControlSession
inductive Direction where
  | c2n | n2c
deriving DecidableEq, Repr
def dirByte : Direction → UInt8 | .c2n => 1 | .n2c => 2
def opp : Direction → Direction | .c2n => .n2c | .n2c => .c2n
def dirLabel : Direction → String | .c2n => "c2n" | .n2c => "n2c"
theorem opp_opp (d : Direction) : opp (opp d) = d := by cases d <;> rfl
theorem dirByte_inj {d₁ d₂ : Direction} (h : dirByte d₁ = dirByte d₂) : d₁ = d₂ := by cases d₁ <;> cases d₂ <;> simp [dirByte] at h ⊢
def be64Byte (n i : Nat) : UInt8 := ((n / 256 ^ (7 - i)) % 256).toUInt8
def be64List (n : Nat) : List UInt8 := (List.range 8).map (be64Byte n)
def be64 (n : Nat) : ByteArray := (be64List n).toByteArray
def nonce (d : Direction) (seq : Nat) : ByteArray := [dirByte d, 0, 0, 0].toByteArray ++ be64 seq
def aad (session : String) (seq : Nat) (d : Direction) : ByteArray :=
  ("rc-frame-v1\n" ++ session ++ "\n" ++ toString seq ++ "\n" ++ dirLabel d).toUTF8
theorem be64_size (n : Nat) : (be64 n).size = 8 := by simp [be64, List.size_toByteArray, be64List]
theorem nonce_size (d : Direction) (s : Nat) : (nonce d s).size = 12 := by simp [nonce, ByteArray.size_append, be64_size, List.size_toByteArray]
theorem nonce_data_toList (d : Direction) (s : Nat) : (nonce d s).data.toList = [dirByte d, 0, 0, 0] ++ be64List s := by simp [nonce, be64]
theorem map_eq_apply {f g : Nat → UInt8} {l : List Nat} (h : l.map f = l.map g) : ∀ a ∈ l, f a = g a := by
  induction l with
  | nil => simp
  | cons x xs ih =>
    simp only [List.map_cons, List.cons.injEq] at h
    intro a ha; simp only [List.mem_cons] at ha
    rcases ha with rfl | ha
    · exact h.1
    · exact ih h.2 a ha
theorem eq_of_digits_eq (m : Nat) : ∀ a b : Nat, a < 256 ^ m → b < 256 ^ m →
    (∀ k, k < m → (a / 256 ^ k) % 256 = (b / 256 ^ k) % 256) → a = b := by
  induction m with
  | zero => intro a b ha hb _; omega
  | succ m ih =>
    intro a b ha hb hdig
    have h0 := hdig 0 (Nat.zero_lt_succ m); simp at h0
    have hpow : (256 : Nat) ^ (m + 1) = 256 ^ m * 256 := Nat.pow_succ _ _; rw [hpow] at ha hb
    have hdiv : a / 256 = b / 256 := by
      apply ih <;> try omega
      intro k hk; rw [Nat.div_div_eq_div_mul, Nat.div_div_eq_div_mul, ← Nat.pow_succ']; exact hdig (k + 1) (by omega)
    have ha' := (Nat.div_add_mod a 256).symm; have hb' := (Nat.div_add_mod b 256).symm; omega
theorem be64_inj {a b : Nat} (ha : a < 2 ^ 64) (hb : b < 2 ^ 64) (h : be64 a = be64 b) : a = b := by
  have hlist : be64List a = be64List b := by
    have h' := congrArg (fun x : ByteArray => x.data.toList) h; simpa [be64] using h'
  have hbound : (256 : Nat) ^ 8 = 2 ^ 64 := by decide
  apply eq_of_digits_eq 8 a b <;> try omega
  intro k hk
  have hmem : 7 - k ∈ List.range 8 := List.mem_range.mpr (by omega); have hbyte := map_eq_apply (l := List.range 8) (by simpa [be64List] using hlist) (7 - k) hmem
  have hnat := congrArg UInt8.toNat hbyte; simp only [be64Byte] at hnat; rw [show 7 - (7 - k) = k by omega] at hnat; simpa using hnat
theorem nonce_dir_disjoint (a b : Nat) : nonce .c2n a ≠ nonce .n2c b := by
  intro h; have hlist := congrArg (fun x : ByteArray => x.data.toList) h; rw [nonce_data_toList, nonce_data_toList] at hlist
  have hhead := congrArg List.head? hlist; simp [dirByte] at hhead
theorem nonce_opp_ne (d : Direction) (s t : Nat) : nonce (opp d) s ≠ nonce d t := by
  cases d
  · exact fun h => nonce_dir_disjoint t s h.symm
  · exact nonce_dir_disjoint s t
theorem nonce_seq_inj {d : Direction} {s₁ s₂ : Nat} (h₁ : s₁ < 2 ^ 64) (h₂ : s₂ < 2 ^ 64) (h : nonce d s₁ = nonce d s₂) : s₁ = s₂ := by
  have hlist := congrArg (fun x : ByteArray => x.data.toList) h; rw [nonce_data_toList, nonce_data_toList] at hlist
  have hdrop := congrArg (List.drop 4) hlist; simp at hdrop; apply be64_inj h₁ h₂; simp [be64, hdrop]
theorem nonce_unique {d₁ d₂ : Direction} {s₁ s₂ : Nat} (h₁ : s₁ < 2 ^ 64) (h₂ : s₂ < 2 ^ 64) (h : nonce d₁ s₁ = nonce d₂ s₂) : d₁ = d₂ ∧ s₁ = s₂ := by
  have hlist := congrArg (fun x : ByteArray => x.data.toList) h; rw [nonce_data_toList, nonce_data_toList] at hlist
  have hhead := congrArg List.head? hlist; simp at hhead; have hd : d₁ = d₂ := dirByte_inj hhead; subst hd; exact ⟨rfl, nonce_seq_inj h₁ h₂ h⟩
-- One endpoint, both modes: `sendDir` = sending role (receives in `opp sendDir`), seqs from 1; buffered `queue` = verified `(seq, pt)` sorted by seq; strict (`openExact`) leaves it `[]`.
structure Endpoint where
  key : ByteArray
  session : String
  sendDir : Direction
  sendSeq : Nat
  recvSeq : Nat
  closed : Bool
  queue : List (Nat × ByteArray)
def newEndpoint (key : ByteArray) (session : String) (sendDir : Direction) : Endpoint := { key := key, session := session, sendDir := sendDir, sendSeq := 1, recvSeq := 1, closed := false, queue := [] }
def maxSeq : Nat := 2 ^ 64 - 1 -- last usable seq; sealing beyond it would wrap the nonce
-- Seal in own direction; `none` (unchanged) if closed/wrong dir/seq 0/wrap guard/AEAD fail.
noncomputable def sealFrame (ep : Endpoint) (d : Direction) (pt : ByteArray) : Option (Endpoint × ByteArray) :=
  if ep.closed then none
  else if d ≠ ep.sendDir then none
  else if ep.sendSeq = 0 ∨ maxSeq ≤ ep.sendSeq then none
  else match FFI.aesGcmSeal ep.key (nonce d ep.sendSeq) (aad ep.session ep.sendSeq d) pt with
    | none => none | some ct => some ({ ep with sendSeq := ep.sendSeq + 1 }, ct)
-- Strict receive: exact next seq, authenticated first; mismatch/failure closes, seq unchanged.
noncomputable def openExact (ep : Endpoint) (seq : Nat) (ct : ByteArray) : Endpoint × List ByteArray :=
  if ep.closed then (ep, [])
  else if seq = ep.recvSeq then
    match FFI.aesGcmOpen ep.key (nonce (opp ep.sendDir) ep.recvSeq) (aad ep.session ep.recvSeq (opp ep.sendDir)) ct with
    | none => ({ ep with closed := true }, []) | some pt => ({ ep with recvSeq := ep.recvSeq + 1 }, [pt])
  else ({ ep with closed := true }, [])
def insertQueued : List (Nat × ByteArray) → Nat → ByteArray → List (Nat × ByteArray)
  | [], s, pt => [(s, pt)]
  | (s', pt') :: rest, s, pt => if s < s' then (s, pt) :: (s', pt') :: rest else (s', pt') :: insertQueued rest s pt
-- Drain the sorted queue prefix once `expected - 1` has dispatched.
def drainQueue (expected : Nat) : List (Nat × ByteArray) → List (Nat × ByteArray) × List ByteArray × Nat
  | [] => ([], [], expected)
  | (s, pt) :: rest => if s = expected then (let (q', pts, next) := drainQueue (expected + 1) rest; (q', pt :: pts, next)) else ((s, pt) :: rest, [], expected)
def window : Nat := 64 -- how far ahead of `recvSeq` a buffered frame may be
-- Buffered receive: stale/queued dropped unchanged; exact seq dispatches + drains prefix; within-`window` frames verified+queued; further/AEAD-fail closes, seq unchanged.
noncomputable def openBuffered (ep : Endpoint) (seq : Nat) (ct : ByteArray) : Endpoint × List ByteArray :=
  if ep.closed then (ep, [])
  else if seq < ep.recvSeq ∨ seq ∈ ep.queue.map Prod.fst then (ep, [])
  else if seq = ep.recvSeq then
    match FFI.aesGcmOpen ep.key (nonce (opp ep.sendDir) seq) (aad ep.session seq (opp ep.sendDir)) ct with
    | none => ({ ep with closed := true }, []) | some pt => let (q', pts, next) := drainQueue (ep.recvSeq + 1) ep.queue; ({ ep with recvSeq := next, queue := q' }, pt :: pts)
  else if seq ≤ ep.recvSeq + window then
    match FFI.aesGcmOpen ep.key (nonce (opp ep.sendDir) seq) (aad ep.session seq (opp ep.sendDir)) ct with
    | none => ({ ep with closed := true }, []) | some pt => ({ ep with queue := insertQueued ep.queue seq pt }, [])
  else ({ ep with closed := true }, [])
theorem closed_terminal {ep : Endpoint} (hc : ep.closed = true) (d : Direction) (pt : ByteArray) (seq : Nat) (ct : ByteArray) : sealFrame ep d pt = none ∧ openExact ep seq ct = (ep, []) ∧ openBuffered ep seq ct = (ep, []) := by
  simp [sealFrame, openExact, openBuffered, hc]
theorem seal_spec {ep : Endpoint} {d : Direction} {pt : ByteArray} {ep' : Endpoint} {ct : ByteArray} (h : sealFrame ep d pt = some (ep', ct)) :
    d = ep.sendDir ∧ ep'.sendSeq = ep.sendSeq + 1 ∧ ep'.closed = ep.closed ∧
    FFI.aesGcmSeal ep.key (nonce d ep.sendSeq) (aad ep.session ep.sendSeq d) pt = some ct := by
  by_cases h₁ : ep.closed = true
  · simp [sealFrame, h₁] at h
  · by_cases h₂ : d = ep.sendDir
    · subst h₂; by_cases h₃ : ep.sendSeq = 0 ∨ maxSeq ≤ ep.sendSeq
      · simp [sealFrame, h₁, h₃] at h
      · cases hseal : FFI.aesGcmSeal ep.key (nonce ep.sendDir ep.sendSeq) (aad ep.session ep.sendSeq ep.sendDir) pt with
        | none => unfold sealFrame at h; rw [ite_eq_right h₁, ite_eq_right (not_not_intro rfl), ite_eq_right h₃, hseal] at h; simp at h
        | some ct' =>
          unfold sealFrame at h; rw [ite_eq_right h₁, ite_eq_right (not_not_intro rfl), ite_eq_right h₃, hseal] at h
          simp only [Option.some.injEq, Prod.mk.injEq] at h; obtain ⟨h₁', h₂'⟩ := h; subst h₁'; subst h₂'; exact ⟨rfl, rfl, rfl, rfl⟩
    · simp [sealFrame, h₁, h₂] at h
theorem seal_increments_by_one {ep ep' : Endpoint} {d : Direction} {pt ct : ByteArray} (h : sealFrame ep d pt = some (ep', ct)) : ep'.sendSeq = ep.sendSeq + 1 := (seal_spec h).2.1
theorem seal_wrong_dir_none {ep : Endpoint} {d : Direction} {pt : ByteArray} (hd : d ≠ ep.sendDir) : sealFrame ep d pt = none := by by_cases hc : ep.closed = true <;> simp [sealFrame, hc, hd]
theorem seal_wrap_guard_none {ep : Endpoint} {pt : ByteArray} (h : ep.sendSeq = 0 ∨ maxSeq ≤ ep.sendSeq) : sealFrame ep ep.sendDir pt = none := by by_cases hc : ep.closed = true <;> simp [sealFrame, hc, h]
theorem open_exact_success {ep : Endpoint} {seq : Nat} {ct pt : ByteArray} (hc : ep.closed = false) (hs : seq = ep.recvSeq) (hopen : FFI.aesGcmOpen ep.key (nonce (opp ep.sendDir) ep.recvSeq) (aad ep.session ep.recvSeq (opp ep.sendDir)) ct = some pt) :
    openExact ep seq ct = ({ ep with recvSeq := ep.recvSeq + 1 }, [pt]) := by subst hs; simp [openExact, hc, hopen]
theorem open_exact_increments_by_one {ep : Endpoint} {seq : Nat} {ct pt : ByteArray} (hc : ep.closed = false) (hs : seq = ep.recvSeq) (hopen : FFI.aesGcmOpen ep.key (nonce (opp ep.sendDir) ep.recvSeq) (aad ep.session ep.recvSeq (opp ep.sendDir)) ct = some pt) :
    (openExact ep seq ct).1.recvSeq = ep.recvSeq + 1 ∧ (openExact ep seq ct).2 = [pt] := by rw [open_exact_success hc hs hopen]; exact ⟨rfl, rfl⟩
theorem open_exact_mismatch_closes {ep : Endpoint} {seq : Nat} {ct : ByteArray} (hc : ep.closed = false) (hs : seq ≠ ep.recvSeq) : openExact ep seq ct = ({ ep with closed := true }, []) := by simp [openExact, hc, hs]
theorem open_exact_auth_fail_closes {ep : Endpoint} {ct : ByteArray} (hc : ep.closed = false) (hopen : FFI.aesGcmOpen ep.key (nonce (opp ep.sendDir) ep.recvSeq) (aad ep.session ep.recvSeq (opp ep.sendDir)) ct = none) :
    openExact ep ep.recvSeq ct = ({ ep with closed := true }, []) := by simp [openExact, hc, hopen]
theorem duplicate_never_dispatches {ep : Endpoint} {seq : Nat} {ct : ByteArray} (h : seq < ep.recvSeq) :
    (openExact ep seq ct).2 = [] ∧ openBuffered ep seq ct = (ep, []) := by
  have hdup : seq < ep.recvSeq ∨ seq ∈ ep.queue.map Prod.fst := Or.inl h; have hs : seq ≠ ep.recvSeq := by omega
  constructor
  · by_cases hc : ep.closed = true <;> simp [openExact, hc, hs]
  · unfold openBuffered; by_cases hc : ep.closed = true
    · rw [ite_eq_left hc]
    · rw [ite_eq_right hc, ite_eq_left hdup]
theorem buffered_queued_duplicate_dropped {ep : Endpoint} {seq : Nat} {ct : ByteArray}
    (h : seq ∈ ep.queue.map Prod.fst) : openBuffered ep seq ct = (ep, []) := by
  have hdup : seq < ep.recvSeq ∨ seq ∈ ep.queue.map Prod.fst := Or.inr h; unfold openBuffered; by_cases hc : ep.closed = true
  · rw [ite_eq_left hc]
  · rw [ite_eq_right hc, ite_eq_left hdup]
theorem buffered_future_enqueues {ep : Endpoint} {seq : Nat} {ct pt : ByteArray} (hc : ep.closed = false) (hlo : ep.recvSeq < seq) (hhi : seq ≤ ep.recvSeq + window) (hnotin : seq ∉ ep.queue.map Prod.fst) (hopen : FFI.aesGcmOpen ep.key (nonce (opp ep.sendDir) seq) (aad ep.session seq (opp ep.sendDir)) ct = some pt) :
    openBuffered ep seq ct = ({ ep with queue := insertQueued ep.queue seq pt }, []) := by
  have h1 : ¬(seq < ep.recvSeq ∨ seq ∈ ep.queue.map Prod.fst) := by simp only [not_or]; exact ⟨by omega, hnotin⟩
  have hc' : ¬ep.closed = true := by simp [hc]
  have h2 : seq ≠ ep.recvSeq := by omega
  unfold openBuffered; rw [ite_eq_right hc', ite_eq_right h1, ite_eq_right h2, ite_eq_left hhi]; simp only [hopen]
theorem buffered_too_far_closes {ep : Endpoint} {seq : Nat} {ct : ByteArray} (h : ep.recvSeq + window < seq) (hnotin : seq ∉ ep.queue.map Prod.fst) :
    (openBuffered ep seq ct).1.closed = true ∧ (openBuffered ep seq ct).2 = [] ∧
    (openBuffered ep seq ct).1.recvSeq = ep.recvSeq := by
  have h1 : ¬(seq ≤ ep.recvSeq + window) := by omega
  have h2 : seq ≠ ep.recvSeq := by omega
  have h3 : ¬(seq < ep.recvSeq ∨ seq ∈ ep.queue.map Prod.fst) := by simp only [not_or]; exact ⟨by omega, hnotin⟩
  by_cases hc : ep.closed = true
  · simp [openBuffered, hc]
  · unfold openBuffered; rw [ite_eq_right hc, ite_eq_right h3, ite_eq_right h2, ite_eq_right h1]; exact ⟨rfl, rfl, rfl⟩
theorem buffered_in_order_dispatch {ep : Endpoint} {ct pt : ByteArray} (hc : ep.closed = false) (hnotin : ep.recvSeq ∉ ep.queue.map Prod.fst) (hopen : FFI.aesGcmOpen ep.key (nonce (opp ep.sendDir) ep.recvSeq) (aad ep.session ep.recvSeq (opp ep.sendDir)) ct = some pt) :
    openBuffered ep ep.recvSeq ct =
      (let (q', pts, next) := drainQueue (ep.recvSeq + 1) ep.queue; ({ ep with recvSeq := next, queue := q' }, pt :: pts)) := by
  have h1 : ¬(ep.recvSeq < ep.recvSeq ∨ ep.recvSeq ∈ ep.queue.map Prod.fst) := by simp only [not_or]; exact ⟨by omega, hnotin⟩
  have hc' : ¬ep.closed = true := by simp [hc]
  unfold openBuffered; rw [ite_eq_right hc', ite_eq_right h1, ite_eq_left rfl]; simp only [hopen]
theorem drainQueue_next_eq (expected : Nat) : ∀ q : List (Nat × ByteArray), (drainQueue expected q).2.2 = expected + (drainQueue expected q).2.1.length := by
  intro q; induction q generalizing expected with
  | nil => simp [drainQueue]
  | cons x xs ih =>
    obtain ⟨s, pt⟩ := x; by_cases hs : s = expected
    · have h1 := ih (expected := expected + 1); have e1 : (drainQueue expected ((s, pt) :: xs)).2.2 = (drainQueue (expected + 1) xs).2.2 := by simp [drainQueue, hs]
      have e2 : (drainQueue expected ((s, pt) :: xs)).2.1 = pt :: (drainQueue (expected + 1) xs).2.1 := by simp [drainQueue, hs]
      rw [e1, e2, List.length_cons]; omega
    · simp [drainQueue, hs]
-- Sealed frame opens at matching peer (same key/session, opposite dirs, recvSeq = sendSeq).
theorem seal_open_roundtrip {cep nep : Endpoint} {pt ct : ByteArray} {cep' : Endpoint} (hkey : nep.key = cep.key) (hsess : nep.session = cep.session) (hdir : nep.sendDir = opp cep.sendDir) (hseq : nep.recvSeq = cep.sendSeq) (hn : nep.closed = false) (hseal : sealFrame cep cep.sendDir pt = some (cep', ct)) :
    openExact nep cep.sendSeq ct = ({ nep with recvSeq := nep.recvSeq + 1 }, [pt]) := by
  obtain ⟨_, _, _, hsealed⟩ := seal_spec hseal; have h2 := FFI.aead_corr hsealed
  have hopen : FFI.aesGcmOpen nep.key (nonce (opp nep.sendDir) nep.recvSeq) (aad nep.session nep.recvSeq (opp nep.sendDir)) ct = some pt := by
    rw [hkey, hsess, hseq, hdir, opp_opp]; exact h2
  exact open_exact_success hn hseq.symm hopen
-- Session key: HKDF-SHA256 (salt `sha256 challenge`) over static‖ephemeral X25519, 32 bytes.
noncomputable def deriveKey (privStatic peerStaticPub privEphem peerEphemPub challenge info : ByteArray) : ByteArray :=
  FFI.hkdfSha256 (FFI.sha256 challenge) (FFI.x25519 privStatic peerStaticPub ++ FFI.x25519 privEphem peerEphemPub) info 32
-- Client and node derive the same key, by `FFI.dh_agree` on each leg.
theorem key_agreement (cs ns ce ne chal info : ByteArray) : deriveKey cs (FFI.x25519Pub ns) ce (FFI.x25519Pub ne) chal info = deriveKey ns (FFI.x25519Pub cs) ne (FFI.x25519Pub ce) chal info := by
  simp only [deriveKey]; rw [FFI.dh_agree cs ns, FFI.dh_agree ce ne]
-- Conditional no-reflection given AEAD-uniqueness `huniq`; see module TODO.
theorem no_reflection {k : ByteArray} {sess : String} {d : Direction} {seq : Nat} {pt ct pt' : ByteArray} (_hseal : FFI.aesGcmSeal k (nonce d seq) (aad sess seq d) pt = some ct)
    (huniq : ∀ (n' aad' pt'' : ByteArray), FFI.aesGcmSeal k n' aad' pt'' = some ct → n' = nonce d seq)
    (hopen : FFI.aesGcmOpen k (nonce (opp d) seq) (aad sess seq (opp d)) ct = some pt') : False := by
  have hsealed := FFI.aead_auth hopen; exact nonce_opp_ne d seq seq (huniq _ _ _ hsealed)
end Rc.ControlSession
