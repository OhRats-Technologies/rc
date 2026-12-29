import Rc.WireCodec
import Rc.LockAuthority
/-!
Persistence codec for the Node-local RC Lock snapshot: the decoding half
missing from `Rc.WireCodec` (encode-only). `decodeField`/`decodeTuple` extend
`encTupleL`/`encTuple`; `decodeSnapshot` reconstructs a `Snapshot` from
`encodeSnapshot := WireCodec.snapshotCanonical`. Roundtrips need the `< 2^32`
count/field-size bounds of `encTupleL_inj`, bundled as `tupleB`/`snapshotBounded`.
Decoders reject short fields, wrong counts/tags, non-UTF8, non-digit/empty
nats, bad role bytes, and (via `rest = []`) trailing bytes.
TODO: decoder soundness (accepted bytes are canonical for the decoded value;
only encode→decode is proved); leading-zero nats accepted; fixture-pin format.
-/
namespace Rc.StateEncode
open Rc.WireCodec
/-! ### Field/tuple decoders (list level, then ByteArray wrappers) -/
/-- Read a `be32`-length-prefixed field; `none` if prefix/declared bytes are short. -/
def decodeFieldL (bs : List UInt8) : Option (List UInt8 × List UInt8) :=
  if 4 ≤ bs.length then
    if be32Val (bs.take 4) ≤ (bs.drop 4).length then
      some ((bs.drop 4).take (be32Val (bs.take 4)), (bs.drop 4).drop (be32Val (bs.take 4)))
    else none
  else none
theorem decodeFieldL_encFieldL_append (l rest : List UInt8) (hl : l.length < 4294967296) :
    decodeFieldL (encFieldL l ++ rest) = some (l, rest) := by
  have h4 : (be32L l.length).length = 4 := be32L_length _
  have hv : be32Val (be32L l.length) = l.length := by
    rw [be32Val_be32L, Nat.mod_eq_of_lt hl]
  simp [decodeFieldL, hv, encFieldL, h4]
/-- Decode `n` consecutive length-prefixed fields, threading the suffix. -/
def decodeTupleFieldsL : Nat → List UInt8 → Option (List (List UInt8) × List UInt8)
  | 0, rest => some ([], rest)
  | n + 1, bs => (decodeFieldL bs).bind fun p =>
      (decodeTupleFieldsL n p.2).map fun q => (p.1 :: q.1, q.2)
theorem decodeTupleFieldsL_encFields (fs : List (List UInt8)) (rest : List UInt8)
    (h : ∀ x ∈ fs, x.length < 4294967296) :
    decodeTupleFieldsL fs.length (encFields fs ++ rest) = some (fs, rest) := by
  induction fs with
  | nil => simp [decodeTupleFieldsL, encFields]
  | cons x xs ih =>
      have hx : x.length < 4294967296 := h x (by simp)
      have hxs : ∀ y ∈ xs, y.length < 4294967296 :=
        fun y hy => h y (List.mem_cons_of_mem x hy)
      have hstream : encFields (x :: xs) ++ rest = encFieldL x ++ (encFields xs ++ rest) := by
        simp [encFields, List.append_assoc]
      simp only [List.length_cons, hstream]
      simp [decodeTupleFieldsL, decodeFieldL_encFieldL_append x _ hx, ih hxs]
/-- Decode a count-prefixed tuple (`be32` count ++ fields). -/
def decodeTupleL (bs : List UInt8) : Option (List (List UInt8) × List UInt8) :=
  if 4 ≤ bs.length then decodeTupleFieldsL (be32Val (bs.take 4)) (bs.drop 4) else none
theorem decodeTupleL_encTupleL (fs : List (List UInt8)) (hlen : fs.length < 4294967296)
    (hbound : ∀ x ∈ fs, x.length < 4294967296) :
    decodeTupleL (encTupleL fs) = some (fs, []) := by
  have h4 : (be32L fs.length).length = 4 := be32L_length _
  have hv : be32Val (be32L fs.length) = fs.length := by
    rw [be32Val_be32L, Nat.mod_eq_of_lt hlen]
  simp [decodeTupleL, hv, encTupleL, h4]
  simpa using decodeTupleFieldsL_encFields fs [] hbound
/-- `decodeFieldL` with the field as a `ByteArray`. -/
def decodeField (bs : List UInt8) : Option (ByteArray × List UInt8) :=
  (decodeFieldL bs).map fun p => (p.1.toByteArray, p.2)
/-- `decodeTupleL` with the fields as `ByteArray`s. -/
def decodeTuple (bs : List UInt8) : Option (List ByteArray × List UInt8) :=
  (decodeTupleL bs).map fun p => (p.1.map List.toByteArray, p.2)
theorem toByteArray_data_toList (b : ByteArray) : List.toByteArray b.data.toList = b :=
  byteArray_eq_of_data_toList_eq (by simp)
/-- Tuple roundtrip at list-field level packaged as ByteArrays: the
`decodeTuple (encTupleL fs)` form (list-level twin: `decodeTupleL_encTupleL`). -/
theorem decodeTuple_encodeTuple (fs : List (List UInt8)) (hlen : fs.length < 4294967296)
    (hbound : ∀ x ∈ fs, x.length < 4294967296) :
    decodeTuple (encTupleL fs) = some (fs.map List.toByteArray, []) := by
  unfold decodeTuple; rw [decodeTupleL_encTupleL fs hlen hbound]; simp
/-- Same roundtrip for `WireCodec.encTuple` on `ByteArray` fields. -/
theorem decodeTuple_encodeTuple_bytes (bs : List ByteArray) (hlen : bs.length < 4294967296)
    (hsize : ∀ b ∈ bs, b.size < 4294967296) :
    decodeTuple (encTuple bs).data.toList = some (bs, []) := by
  have hlen' : (bs.map fun b => b.data.toList).length < 4294967296 := by simpa using hlen
  have hbound' : ∀ l ∈ bs.map (fun b => b.data.toList), l.length < 4294967296 := by
    intro l hl; obtain ⟨b, hb, rfl⟩ := List.mem_map.mp hl
    rw [data_toList_length]; exact hsize b hb
  rw [encTuple_data_toList, decodeTuple_encodeTuple _ hlen' hbound']
  simp [List.map_map, Function.comp_def, toByteArray_data_toList]
/-- Decode a whole tuple, rejecting trailing bytes. -/
def decTupleExact (b : ByteArray) : Option (List ByteArray) :=
  (decodeTuple b.data.toList).bind fun p => if p.2 = [] then some p.1 else none
theorem decTupleExact_encTuple (bs : List ByteArray) (hlen : bs.length < 4294967296)
    (hsize : ∀ b ∈ bs, b.size < 4294967296) :
    decTupleExact (encTuple bs) = some bs := by
  simp [decTupleExact, decodeTuple_encodeTuple_bytes bs hlen hsize]
/-- The `< 2^32` hypotheses of `encTuple` roundtrips, bundled. -/
def tupleB (bs : List ByteArray) : Prop :=
  bs.length < 4294967296 ∧ ∀ b ∈ bs, b.size < 4294967296
theorem mapM_map_decode {α β γ : Type} (dec : β → Option γ) (enc : α → β) (out : α → γ)
    (xs : List α) (h : ∀ a ∈ xs, dec (enc a) = some (out a)) :
    (xs.map enc).mapM dec = some (xs.map out) := by
  induction xs with
  | nil => simp
  | cons a xs ih =>
      simp only [List.map_cons, List.mapM_cons]
      rw [h a (by simp), ih (fun b hb => h b (List.mem_cons_of_mem a hb))]; simp
/-- Decode a tuple of same-typed fields (`dec` per field). -/
def decListOf {α : Type} (dec : ByteArray → Option α) (b : ByteArray) : Option (List α) :=
  (decTupleExact b).bind fun fs => fs.mapM dec
theorem decListOf_encTuple_map {α : Type} (dec : ByteArray → Option α) (enc : α → ByteArray)
    (xs : List α) (hb : tupleB (xs.map enc)) (hdec : ∀ a ∈ xs, dec (enc a) = some a) :
    decListOf dec (encTuple (xs.map enc)) = some xs := by
  unfold decListOf; rw [decTupleExact_encTuple _ hb.1 hb.2]
  simpa using mapM_map_decode dec enc id xs hdec
/-! ### Scalar field decoders (inverse of `WireCodec` scalar encoders) -/
theorem fromUTF8?_toUTF8 (s : String) : String.fromUTF8? s.toUTF8 = some s := by
  have hv : s.toByteArray.IsValidUTF8 := ⟨s.toList, String.utf8Encode_toList.symm⟩
  simp [String.fromUTF8?, String.toUTF8, hv]
def decString (b : ByteArray) : Option String := String.fromUTF8? b
theorem decString_toUTF8 (s : String) : decString s.toUTF8 = some s := fromUTF8?_toUTF8 s
/-- `toUTF8` unfolds to `toByteArray` under `simp`, so this form matches goals. -/
theorem decString_toByteArray (s : String) : decString s.toByteArray = some s := decString_toUTF8 s
def decRole (b : ByteArray) : Option Rc.LockAuthority.Role :=
  match b.data.toList with
  | [0] => some .viewer
  | [1] => some .operator
  | [2] => some .owner
  | _ => none
theorem decRole_roleByte (r : Rc.LockAuthority.Role) : decRole (roleByte r) = some r := by
  cases r <;> simp [decRole, roleByte]
/-- Decimal fold for `natBytes` fields (own parser: core `repr`/`toNat?`
roundtrip lemmas live in `Std`, not imported here). Empty handled by `decNat`. -/
def parseNatAux : Nat → List Char → Option Nat
  | acc, [] => some acc
  | acc, c :: cs => if c.isDigit then parseNatAux (acc * 10 + (c.toNat - 48)) cs else none
theorem parseNatAux_eq (l : List Char) (acc : Nat) (h : ∀ c ∈ l, c.isDigit = true) :
    parseNatAux acc l = some (Nat.ofDigitChars 10 l acc) := by
  induction l generalizing acc with
  | nil => simp [parseNatAux, Nat.ofDigitChars_nil]
  | cons c cs ih =>
      have hc : c.isDigit = true := h c (by simp)
      have hcs : ∀ x ∈ cs, x.isDigit = true :=
        fun x hx => h x (List.mem_cons_of_mem c hx)
      have h0 : ('0' : Char).toNat = 48 := rfl
      simp only [parseNatAux, ite_eq_left hc]
      rw [ih _ hcs, Nat.ofDigitChars_cons, h0, Nat.mul_comm acc 10]
/-- Inverse of `WireCodec.natBytes`: valid UTF-8, non-empty, all digits. -/
def decNat (b : ByteArray) : Option Nat :=
  (String.fromUTF8? b).bind fun s => match s.toList with
    | [] => none
    | cs => parseNatAux 0 cs
theorem decNat_natBytes (n : Nat) : decNat (natBytes n) = some n := by
  have hrepr : toString n = n.repr := by simp
  have hdig : ∀ c ∈ Nat.toDigits 10 n, c.isDigit = true :=
    fun c hc => Nat.isDigit_of_mem_toDigits (by decide) (by decide) hc
  have hne : Nat.toDigits 10 n ≠ [] := by
    intro hnil; have hpos := Nat.length_toDigits_pos (b := 10) (n := n)
    rw [hnil] at hpos; simp at hpos
  unfold decNat natBytes
  rw [fromUTF8?_toUTF8]
  simp only [Option.bind_some]
  show (match (toString n).toList with | [] => none | cs => parseNatAux 0 cs) = some n
  rw [hrepr, Nat.toList_repr]
  cases htd : Nat.toDigits 10 n with
  | nil => rw [htd] at hne; exact (hne rfl).elim
  | cons c cs =>
      show parseNatAux 0 (c :: cs) = some n
      have h := parseNatAux_eq (c :: cs) 0 (by rw [← htd]; exact hdig)
      rw [h, ← htd, Nat.ofDigitChars_ten_toDigits]
/-- A string list (`WireCodec.encStrList`) decoded; also the `encTuple` form. -/
def decStrList (b : ByteArray) : Option (List String) := decListOf decString b
theorem decStrList_encTuple_map (ss : List String) (hb : tupleB (ss.map String.toUTF8)) :
    decStrList (encTuple (ss.map String.toUTF8)) = some ss :=
  decListOf_encTuple_map decString String.toUTF8 ss hb (fun s _ => decString_toUTF8 s)
theorem decStrList_encStrList (ss : List String) (hb : tupleB (ss.map String.toUTF8)) :
    decStrList (encStrList ss) = some ss :=
  decStrList_encTuple_map ss hb
/-! ### Structured snapshot fields -/
def decMember (b : ByteArray) : Option Rc.LockAuthority.Member :=
  (decTupleExact b).bind fun fs => match fs with
    | [u, r, cs] => (decString u).bind fun user => (decRole r).bind fun role =>
        (decStrList cs).map fun creds => ⟨user, role, creds⟩
    | _ => none
theorem decMember_memberCode (m : Rc.LockAuthority.Member)
    (hf : tupleB [m.user.toUTF8, roleByte m.role, encStrList m.creds])
    (hc : tupleB (m.creds.map String.toUTF8)) :
    decMember (memberCode m) = some m := by
  unfold decMember memberCode
  rw [decTupleExact_encTuple _ hf.1 hf.2]
  simp [decString_toByteArray m.user, decRole_roleByte m.role, decStrList_encStrList m.creds hc]
def decApiKey (b : ByteArray) : Option Rc.LockAuthority.ApiKeyRec :=
  (decTupleExact b).bind fun fs => match fs with
    | [i, pk, sc, ex] => (decString i).bind fun id => (decStrList sc).bind fun scopes =>
        (decNat ex).map fun expiresAt => ⟨id, pk, scopes, expiresAt⟩
    | _ => none
theorem decApiKey_apiKeyCode (k : Rc.LockAuthority.ApiKeyRec)
    (hf : tupleB [k.id.toUTF8, k.pubkey, encStrList k.scopes, natBytes k.expiresAt])
    (hs : tupleB (k.scopes.map String.toUTF8)) :
    decApiKey (apiKeyCode k) = some k := by
  unfold decApiKey apiKeyCode
  rw [decTupleExact_encTuple _ hf.1 hf.2]
  simp [decString_toByteArray k.id, decNat_natBytes k.expiresAt, decStrList_encStrList k.scopes hs]
def decPair (b : ByteArray) : Option (String × ByteArray) :=
  (decTupleExact b).bind fun fs => match fs with
    | [sB, vB] => (decString sB).map fun s => (s, vB)
    | _ => none
theorem decPair_pairCode (p : String × ByteArray)
    (hf : tupleB [p.1.toUTF8, p.2]) :
    decPair (pairCode p) = some p := by
  unfold decPair pairCode
  rw [decTupleExact_encTuple _ hf.1 hf.2]
  simp [decString_toByteArray p.1]
def decMembers (b : ByteArray) : Option (List Rc.LockAuthority.Member) :=
  decListOf decMember b
def decApiKeys (b : ByteArray) : Option (List Rc.LockAuthority.ApiKeyRec) :=
  decListOf decApiKey b
def decPairs (b : ByteArray) : Option (List (String × ByteArray)) :=
  decListOf decPair b
theorem decMembers_encTuple (s : Rc.LockAuthority.Snapshot)
    (hb : tupleB (s.members.map memberCode))
    (hf : ∀ m ∈ s.members, tupleB [m.user.toUTF8, roleByte m.role, encStrList m.creds])
    (hc : ∀ m ∈ s.members, tupleB (m.creds.map String.toUTF8)) :
    decMembers (encTuple (s.members.map memberCode)) = some s.members :=
  decListOf_encTuple_map decMember memberCode s.members hb
    (fun m hm => decMember_memberCode m (hf m hm) (hc m hm))
theorem decApiKeys_encTuple (s : Rc.LockAuthority.Snapshot)
    (hb : tupleB (s.apiKeys.map apiKeyCode))
    (hf : ∀ k ∈ s.apiKeys, tupleB [k.id.toUTF8, k.pubkey, encStrList k.scopes, natBytes k.expiresAt])
    (hs : ∀ k ∈ s.apiKeys, tupleB (k.scopes.map String.toUTF8)) :
    decApiKeys (encTuple (s.apiKeys.map apiKeyCode)) = some s.apiKeys :=
  decListOf_encTuple_map decApiKey apiKeyCode s.apiKeys hb
    (fun k hk => decApiKey_apiKeyCode k (hf k hk) (hs k hk))
theorem decPairs_encTuple_map (xs : List (String × ByteArray))
    (hb : tupleB (xs.map pairCode))
    (hf : ∀ p ∈ xs, tupleB [p.1.toUTF8, p.2]) :
    decPairs (encTuple (xs.map pairCode)) = some xs :=
  decListOf_encTuple_map decPair pairCode xs hb
    (fun p hp => decPair_pairCode p (hf p hp))
/-! ### Whole-snapshot codec -/
/-- Sufficient `< 2^32` bounds at every nesting level of `snapshotCanonical`. -/
def snapshotBounded (s : Rc.LockAuthority.Snapshot) : Prop :=
  tupleB ["rc-lock-snapshot-v1".toUTF8, natBytes s.v, s.workspaceId.toUTF8,
    encTuple (s.members.map memberCode), encTuple (s.apiKeys.map apiKeyCode),
    encTuple (s.mcpHashes.map pairCode), encTuple (s.schedules.map pairCode),
    encTuple (s.devices.map String.toUTF8)] ∧
  tupleB (s.members.map memberCode) ∧ (∀ m ∈ s.members, tupleB [m.user.toUTF8, roleByte m.role, encStrList m.creds]) ∧
  (∀ m ∈ s.members, tupleB (m.creds.map String.toUTF8)) ∧ tupleB (s.apiKeys.map apiKeyCode) ∧
  (∀ k ∈ s.apiKeys, tupleB [k.id.toUTF8, k.pubkey, encStrList k.scopes, natBytes k.expiresAt]) ∧
  (∀ k ∈ s.apiKeys, tupleB (k.scopes.map String.toUTF8)) ∧ tupleB (s.mcpHashes.map pairCode) ∧
  (∀ p ∈ s.mcpHashes, tupleB [p.1.toUTF8, p.2]) ∧ tupleB (s.schedules.map pairCode) ∧
  (∀ p ∈ s.schedules, tupleB [p.1.toUTF8, p.2]) ∧ tupleB (s.devices.map String.toUTF8)
def encodeSnapshot := Rc.WireCodec.snapshotCanonical
/-- Decode a snapshot from its canonical bytes (list form); rejects trailing
bytes, a wrong domain tag, and any malformed nested field. -/
def decodeSnapshot (bs : List UInt8) : Option Rc.LockAuthority.Snapshot :=
  (decodeTuple bs).bind fun p => if p.2 = [] then
    match p.1 with
    | [tag, vB, wsB, memB, keyB, mcpB, schB, devB] =>
        if tag = "rc-lock-snapshot-v1".toUTF8 then
          (decNat vB).bind fun v => (decString wsB).bind fun ws =>
          (decMembers memB).bind fun members => (decApiKeys keyB).bind fun apiKeys =>
          (decPairs mcpB).bind fun mcpHashes => (decPairs schB).bind fun schedules =>
          (decStrList devB).map fun devices => ⟨v, ws, members, apiKeys, mcpHashes, schedules, devices⟩
        else none
    | _ => none
  else none
theorem decode_encode_snapshot (s : Rc.LockAuthority.Snapshot) (h : snapshotBounded s) :
    decodeSnapshot (encodeSnapshot s).data.toList = some s := by
  obtain ⟨htop, hmL, hmM, hmC, hkL, hkK, hkS, hmcpL, hmcpP, hschL, hschP, hdev⟩ := h
  unfold decodeSnapshot encodeSnapshot snapshotCanonical
  rw [decodeTuple_encodeTuple_bytes _ htop.1 htop.2]
  simp [decNat_natBytes s.v, decString_toByteArray s.workspaceId,
    decMembers_encTuple s hmL hmM hmC, decApiKeys_encTuple s hkL hkK hkS,
    decPairs_encTuple_map s.mcpHashes hmcpL hmcpP,
    decPairs_encTuple_map s.schedules hschL hschP,
    decStrList_encTuple_map s.devices hdev]
/-! ### Versioned state file + migration -/
/-- On-disk state envelope: format version plus opaque payload bytes
(for the lock snapshot, `encodeSnapshot s` bytes). -/
structure StateFile where
  version : Nat
  payload : List UInt8
deriving DecidableEq, Repr
/-- Migrate to current format version `2`. `v1 → v2` is an *identity payload
transform* (placeholder: layouts not yet distinguished — pin the migration by
fixture before trusting it with real `v1` files). `v2` unchanged; else `none`. -/
def migrate (f : StateFile) : Option StateFile :=
  if f.version = 1 then some ⟨2, f.payload⟩
  else if f.version = 2 then some f
  else none
theorem migrate_v1 (p : List UInt8) : migrate ⟨1, p⟩ = some ⟨2, p⟩ := by simp [migrate]
theorem migrate_idempotent_at_v2 (f : StateFile) (h : f.version = 2) :
    migrate f = some f := by
  simp [migrate, h]
theorem migrate_never_downgrades (f g : StateFile) (h : migrate f = some g) :
    f.version ≤ g.version := by
  unfold migrate at h
  split at h
  · simp at h; subst h; show f.version ≤ 2; omega
  · split at h
    · simp at h; subst h; omega
    · simp at h
end Rc.StateEncode
