import Rc.FFI
import Rc.Effects
import Rc.LockAuthority
import Rc.GrantValidity
import Rc.CryptoVerify

/-!
Canonical wire encodings with provable injectivity, replacing the `\n`-joined
`Sprintf` payloads in `pkg/crypto/control.go`, `pkg/crypto/api.go`,
`pkg/node/lock.go`, `pkg/protocol/authority.go` and the api-credential-store
`payload`. Separator-joined encodings are ambiguous (a field containing `\n`
forges field boundaries); here every field is length-prefixed (`be32` count
++ bytes) and every tuple count-prefixed, hence uniquely decodable.

Proofs run on `List UInt8` (`be32L`/`encFieldL`/`encFields`/`encTupleL`) where
take/drop/append lemmas are tractable; `ByteArray` constructors sit at the
boundary via `data.toList` simp lemmas. `ByteArray.ofList` does not exist in
Lean 4.36: the constructor is `List.toByteArray` (inverse by `simp`).
`be32L` reuses `Rc.CryptoVerify.be32`. Lengths in `encTuple_inj` are `< 2^32`
(`be32` wraps above that; the shim must reject such sizes) — `encField_inj`
is unconditional.

Application field order mirrors the replaced Go payload (noted per encoder);
framing differs, so bytes/signatures are NOT Go-interoperable.

TODO proofs: structured injectivity of `snapshotCanonical`, `controlGrantCanonical`,
`mcpGrantCanonical`, `sessionPayloadV1`, `readyPayloadV4`, `frameAAD` (nested
`encTuple`s reduce it to `encTuple_inj` plus scalar decoders for `natBytes`/`roleByte`);
`apiRequestCanonical` injective except method casing (collapsed by design);
`hexEncode` injective (needs a decoder). Fixture pinning: regenerate golden
vectors for every payload before swapping any signer/verifier.
-/
namespace Rc.WireCodec

/-- Big-endian 4-byte length prefix, reusing `Rc.CryptoVerify.be32`. -/
def be32L (n : Nat) : List UInt8 := (Rc.CryptoVerify.be32 n).data.toList

theorem be32L_length (n : Nat) : (be32L n).length = 4 := by
  simp [be32L, Rc.CryptoVerify.be32]

/-- Decode a 4-byte big-endian prefix (0 for malformed lengths). -/
def be32Val : List UInt8 → Nat
  | [a, b, c, d] => a.toNat * 16777216 + b.toNat * 65536 + c.toNat * 256 + d.toNat
  | _ => 0

theorem be32Val_be32L (n : Nat) : be32Val (be32L n) = n % 4294967296 := by
  simp [be32L, Rc.CryptoVerify.be32, be32Val, Nat.shiftRight_eq_div_pow]; omega

/-- `be32` is injective below 2^32 (it wraps above that). -/
theorem be32L_inj {n m : Nat} (hn : n < 4294967296) (hm : m < 4294967296)
    (h : be32L n = be32L m) : n = m := by
  have hv := congrArg be32Val h
  simp only [be32Val_be32L, Nat.mod_eq_of_lt hn, Nat.mod_eq_of_lt hm] at hv
  exact hv

/-- One length-prefixed field, list level. -/
def encFieldL (l : List UInt8) : List UInt8 := be32L l.length ++ l

theorem encFieldL_inj {a b : List UInt8} (h : encFieldL a = encFieldL b) : a = b := by
  exact (List.append_inj h (by simp [be32L_length])).2

/-- Concatenation of length-prefixed fields, list level. -/
def encFields : List (List UInt8) → List UInt8
  | [] => []
  | x :: xs => encFieldL x ++ encFields xs

/-- Count-prefixed tuple encoding, list level (empty tuple = `be32L 0`). -/
def encTupleL (ls : List (List UInt8)) : List UInt8 := be32L ls.length ++ encFields ls

/-- Head decomposition of equal field streams: the 4-byte prefixes agree
first, bounded injectivity gives equal head lengths, then `append_inj`
splits head contents from the remaining stream. -/
theorem encFields_cons_inj {x y : List UInt8} {xs ys : List (List UInt8)}
    (hx : x.length < 4294967296) (hy : y.length < 4294967296)
    (h : encFieldL x ++ encFields xs = encFieldL y ++ encFields ys) :
    x = y ∧ encFields xs = encFields ys := by
  simp only [encFieldL, List.append_assoc] at h
  obtain ⟨hlen, htail⟩ := List.append_inj h (by simp [be32L_length])
  exact List.append_inj htail (be32L_inj hx hy hlen)

theorem encTupleL_length_eq {a b : List (List UInt8)}
    (ha : a.length < 4294967296) (hb : b.length < 4294967296)
    (h : encTupleL a = encTupleL b) : a.length = b.length := by
  have h' : be32L a.length ++ encFields a = be32L b.length ++ encFields b := h
  exact be32L_inj ha hb (List.append_inj h' (by simp [be32L_length])).1

/-- List-level tuple injectivity, by peeling head fields (bounded). -/
theorem encTupleL_inj {a b : List (List UInt8)}
    (ha_len : a.length < 4294967296) (hb_len : b.length < 4294967296)
    (ha : ∀ x ∈ a, x.length < 4294967296) (hb : ∀ x ∈ b, x.length < 4294967296)
    (h : encTupleL a = encTupleL b) : a = b := by
  have aux : ∀ a b : List (List UInt8), a.length < 4294967296 →
      b.length < 4294967296 → (∀ x ∈ a, x.length < 4294967296) →
      (∀ x ∈ b, x.length < 4294967296) → encTupleL a = encTupleL b → a = b := by
    intro a; induction a with
    | nil =>
        intro b _ hb_len _ hb h; cases b with
        | nil => rfl
        | cons y ys => have hlen := encTupleL_length_eq (by simp) hb_len h; simp at hlen
    | cons x xs ih =>
        intro b ha_len hb_len ha hb h; cases b with
        | nil => have hlen := encTupleL_length_eq ha_len (by simp) h; simp at hlen
        | cons y ys =>
            have hlen := encTupleL_length_eq ha_len hb_len h
            simp only [List.length_cons] at hlen ha_len hb_len
            have h' : be32L (x :: xs).length ++ encFields (x :: xs) =
                be32L (y :: ys).length ++ encFields (y :: ys) := h
            have htail := (List.append_inj h' (by simp [be32L_length])).2
            simp only [encFields] at htail
            obtain ⟨hxy, hfields⟩ :=
              encFields_cons_inj (ha x (by simp)) (hb y (by simp)) htail
            have hxslen : xs.length = ys.length := by omega
            have htuples : encTupleL xs = encTupleL ys := by
              simp [encTupleL, hxslen, hfields]
            have hxs : xs = ys := ih ys (by omega) (by omega)
              (fun z hz => ha z (List.mem_cons.mpr (Or.inr hz)))
              (fun z hz => hb z (List.mem_cons.mpr (Or.inr hz))) htuples
            rw [hxy, hxs]
  exact aux a b ha_len hb_len ha hb h

theorem byteArray_eq_of_data_toList_eq {a b : ByteArray}
    (h : a.data.toList = b.data.toList) : a = b := by
  cases a with | mk da => cases b with | mk db => cases da; cases db; simp_all

theorem data_toList_length (b : ByteArray) : b.data.toList.length = b.size := by simp [ByteArray.size_data]

/-- Length-prefixed field: `be32` byte-count prefix ++ bytes. -/
def encField (b : ByteArray) : ByteArray := Rc.CryptoVerify.be32 b.size ++ b

theorem encField_data_toList (b : ByteArray) :
    (encField b).data.toList = encFieldL b.data.toList := by
  simp [encField, encFieldL, be32L]

/-- `encField` is injective, unconditionally (fixed 4-byte prefix first). -/
theorem encField_inj {a b : ByteArray} (h : encField a = encField b) : a = b := by
  have hl := congrArg (fun x : ByteArray => x.data.toList) h
  simp only [encField_data_toList] at hl
  exact byteArray_eq_of_data_toList_eq (encFieldL_inj hl)

/-- Count-prefixed tuple: `be32` field-count prefix ++ concat of `encField`s
(the empty tuple is the 4-byte zero prefix). -/
def encTuple (bs : List ByteArray) : ByteArray :=
  Rc.CryptoVerify.be32 bs.length ++
    bs.foldl (fun acc b => acc ++ encField b) ByteArray.empty

theorem encTuple_empty : encTuple [] = List.toByteArray [0, 0, 0, 0] := by decide
theorem encTuple_data_toList (bs : List ByteArray) :
    (encTuple bs).data.toList = encTupleL (bs.map fun b => b.data.toList) := by
  have aux : ∀ (bs : List ByteArray) (acc : ByteArray),
      (bs.foldl (fun acc b => acc ++ encField b) acc).data.toList =
        acc.data.toList ++ encFields (bs.map fun b => b.data.toList) := by
    intro bs; induction bs with
    | nil => intro acc; simp [encFields]
    | cons b bs ih =>
        intro acc
        simp [List.foldl_cons, ih, encField_data_toList, encFields, List.append_assoc]
  simp [encTuple, encTupleL, be32L, aux]

theorem map_injective {α β : Type} {f : α → β} (hf : Function.Injective f) :
    Function.Injective (List.map f) := by
  intro a b h; induction a generalizing b with
  | nil => cases b with | nil => rfl | cons y ys => simp at h
  | cons x xs ih =>
      cases b with
      | nil => simp at h
      | cons y ys =>
          simp only [List.map_cons, List.cons.injEq] at h
          obtain ⟨h1, h2⟩ := h; rw [hf h1, ih h2]

/-- Tuple injectivity at the `ByteArray` level (bounded, see docstring). -/
theorem encTuple_inj {a b : List ByteArray}
    (ha_len : a.length < 4294967296) (hb_len : b.length < 4294967296)
    (ha : ∀ x ∈ a, x.size < 4294967296) (hb : ∀ x ∈ b, x.size < 4294967296)
    (h : encTuple a = encTuple b) : a = b := by
  have hl : encTupleL (a.map fun b => b.data.toList) =
      encTupleL (b.map fun b => b.data.toList) := by
    have hc := congrArg (fun x : ByteArray => x.data.toList) h
    simpa only [encTuple_data_toList] using hc
  have hba : ∀ l ∈ a.map (fun b => b.data.toList), l.length < 4294967296 := by
    intro l hl'; obtain ⟨x, hx, rfl⟩ := List.mem_map.mp hl'
    rw [data_toList_length]; exact ha x hx
  have hbb : ∀ l ∈ b.map (fun b => b.data.toList), l.length < 4294967296 := by
    intro l hl'; obtain ⟨x, hx, rfl⟩ := List.mem_map.mp hl'
    rw [data_toList_length]; exact hb x hx
  have hmap := encTupleL_inj (by simpa using ha_len) (by simpa using hb_len) hba hbb hl
  exact map_injective (fun x y hxy => byteArray_eq_of_data_toList_eq hxy) hmap

/-- Decimal string bytes for a Nat (mirrors Go `%d` / `encNat` contents). -/
def natBytes (n : Nat) : ByteArray := (toString n).toUTF8

/-- A string list as one count-prefixed tuple field. -/
def encStrList (ss : List String) : ByteArray := encTuple (ss.map String.toUTF8)

/-- ASCII-only uppercasing (Go `asciiUpper`): `a`–`z` shift, rest passes. -/
def upperByte (b : UInt8) : UInt8 :=
  if 97 ≤ b.toNat ∧ b.toNat ≤ 122 then (b.toNat - 32).toUInt8 else b

def asciiUpperBytes (b : ByteArray) : ByteArray :=
  List.toByteArray (b.data.toList.map upperByte)

def roleByte : Rc.LockAuthority.Role → ByteArray
  | .viewer => List.toByteArray [0]
  | .operator => List.toByteArray [1]
  | .owner => List.toByteArray [2]

theorem roleByte_inj {a b : Rc.LockAuthority.Role} (h : roleByte a = roleByte b) : a = b := by
  cases a <;> cases b <;> simp [roleByte] at h ⊢

/-- Snapshot fields, in `Rc.LockAuthority.canonicalEncode` order (`v`, `workspaceId`,
members, apiKeys, mcpHashes, schedules, devices) after a domain tag; lists keep
supplied (`validSnapshot`-sorted) order. -/
def memberCode (m : Rc.LockAuthority.Member) : ByteArray :=
  encTuple [m.user.toUTF8, roleByte m.role, encStrList m.creds]
def apiKeyCode (k : Rc.LockAuthority.ApiKeyRec) : ByteArray :=
  encTuple [k.id.toUTF8, k.pubkey, encStrList k.scopes, natBytes k.expiresAt]

def pairCode (p : String × ByteArray) : ByteArray := encTuple [p.1.toUTF8, p.2]

def snapshotCanonical (s : Rc.LockAuthority.Snapshot) : ByteArray :=
  encTuple ["rc-lock-snapshot-v1".toUTF8, natBytes s.v, s.workspaceId.toUTF8,
    encTuple (s.members.map memberCode), encTuple (s.apiKeys.map apiKeyCode),
    encTuple (s.mcpHashes.map pairCode), encTuple (s.schedules.map pairCode),
    encTuple (s.devices.map String.toUTF8)]

/-- GrantValidity order: `clientId, userId, credentialId, signingPubkey, v,
issuedAt, expiresAt` after the `rc-control-grant-v1` tag. -/
def controlGrantCanonical (g : Rc.GrantValidity.ControlGrant) : ByteArray :=
  encTuple ["rc-control-grant-v1".toUTF8, g.clientId.toUTF8, g.userId.toUTF8,
    g.credentialId.toUTF8, g.signingPubkey, natBytes g.v,
    natBytes g.issuedAt, natBytes g.expiresAt]

/-- GrantValidity v2 order: `id, userId, audience, v, issuedAt, expiresAt,
deviceIds, scopes` after the `rc-mcp-grant-v2` tag. -/
def mcpGrantCanonical (g : Rc.GrantValidity.McpGrant) : ByteArray :=
  encTuple ["rc-mcp-grant-v2".toUTF8, g.id.toUTF8, g.userId.toUTF8,
    g.audience.toUTF8, natBytes g.v, natBytes g.issuedAt, natBytes g.expiresAt,
    encStrList g.deviceIds, encStrList g.scopes]

/-- Go `SessionPayload` order after `rc-session-v1`. -/
def sessionPayloadV1 (challenge deviceID clientID publicKey : String) : ByteArray :=
  encTuple ["rc-session-v1".toUTF8, challenge.toUTF8, deviceID.toUTF8, clientID.toUTF8, publicKey.toUTF8]

/-- Go `ReadyPayload` order after `rc-ready-v4`. -/
def readyPayloadV4 (challenge deviceID clientID publicKey transportKey
    ephemeralKey sessionID : String) : ByteArray :=
  encTuple ["rc-ready-v4".toUTF8, challenge.toUTF8, deviceID.toUTF8,
    clientID.toUTF8, publicKey.toUTF8, transportKey.toUTF8,
    ephemeralKey.toUTF8, sessionID.toUTF8]

/-- Go `FrameAAD` order after `rc-frame-v1` (sequence in decimal). -/
def frameAAD (sessionID : String) (sequence : Nat) (direction : String) : ByteArray :=
  encTuple ["rc-frame-v1".toUTF8, sessionID.toUTF8, natBytes sequence, direction.toUTF8]

/-- Credential-store/`ApiPayload` order after `rc-api-v1`: `keyID, timestamp
(decimal), nonce, method (ASCII-uppercased), pathRawQuery, hex(sha256(body))`. -/
noncomputable def apiRequestCanonical (keyID : String) (timestamp : Nat)
    (nonce method pathRawQuery : String) (body : ByteArray) : ByteArray :=
  encTuple ["rc-api-v1".toUTF8, keyID.toUTF8, natBytes timestamp, nonce.toUTF8,
    asciiUpperBytes method.toUTF8, pathRawQuery.toUTF8,
    (Rc.CryptoVerify.hexEncode (Rc.FFI.sha256 body)).toUTF8]

theorem asciiUpperBytes_get : asciiUpperBytes "get".toUTF8 = "GET".toUTF8 := by decide
theorem asciiUpperBytes_GET : asciiUpperBytes "GET".toUTF8 = "GET".toUTF8 := by decide

/-- Method casing cannot vary the canonical request (decide example). -/
theorem apiCanonical_method_upper {keyID nonce path : String}
    {timestamp : Nat} {body : ByteArray} :
    apiRequestCanonical keyID timestamp nonce "get" path body =
      apiRequestCanonical keyID timestamp nonce "GET" path body := by
  unfold apiRequestCanonical
  rw [asciiUpperBytes_get, asciiUpperBytes_GET]

theorem hexDigit_lowercase (n : Nat) :
    ('0' ≤ Rc.CryptoVerify.hexDigit n ∧ Rc.CryptoVerify.hexDigit n ≤ '9') ∨
    ('a' ≤ Rc.CryptoVerify.hexDigit n ∧ Rc.CryptoVerify.hexDigit n ≤ 'f') := by
  unfold Rc.CryptoVerify.hexDigit; split <;> simp_all

theorem hexEncodeChars_lowercase {c : Char} {l : List UInt8}
    (h : c ∈ Rc.CryptoVerify.hexEncodeChars l) :
    ('0' ≤ c ∧ c ≤ '9') ∨ ('a' ≤ c ∧ c ≤ 'f') := by
  induction l with
  | nil => simp [Rc.CryptoVerify.hexEncodeChars] at h
  | cons byte rest ih =>
      simp only [Rc.CryptoVerify.hexEncodeChars, List.mem_cons] at h
      rcases h with rfl | rfl | h
      · exact hexDigit_lowercase _
      · exact hexDigit_lowercase _
      · exact ih h

/-- Every character of `Rc.CryptoVerify.hexEncode b` lies in `0-9a-f`. -/
theorem hexEncode_lowercase {b : ByteArray} {c : Char}
    (h : c ∈ (Rc.CryptoVerify.hexEncode b).toList) :
    ('0' ≤ c ∧ c ≤ '9') ∨ ('a' ≤ c ∧ c ≤ 'f') := by
  apply hexEncodeChars_lowercase
  simpa [Rc.CryptoVerify.hexEncode] using h

end Rc.WireCodec
