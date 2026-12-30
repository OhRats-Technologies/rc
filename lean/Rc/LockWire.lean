import Rc.Core
import Rc.Json
import Rc.Lock

/-!
# Rc.LockWire: Canonical snapshot builder and JSON codecs for RC Lock
-/

namespace Rc.LockWire

open Rc.Json

def capBits (c : Cap) : Nat :=
  (if c.observe then 1 else 0) + (if c.terminal then 2 else 0) +
  (if c.manageDevices then 4 else 0) + (if c.manageWorkspaces then 8 else 0) +
  (if c.adminKeys then 16 else 0) + (if c.deleteAccount then 32 else 0) + (if c.lockSync then 64 else 0)
def capOfBits (n : Nat) : Cap :=
  { observe := Nat.testBit n 0, terminal := Nat.testBit n 1
    manageDevices := Nat.testBit n 2, manageWorkspaces := Nat.testBit n 3
    adminKeys := Nat.testBit n 4, deleteAccount := Nat.testBit n 5, lockSync := Nat.testBit n 6 }
theorem capOfBits_capBits (c : Cap) : capOfBits (capBits c) = c := by
  cases c with | mk b0 b1 b2 b3 b4 b5 b6 =>
    cases b0 <;> cases b1 <;> cases b2 <;> cases b3 <;> cases b4 <;> cases b5 <;> cases b6 <;> rfl

def hexNibble (c : Char) : Option Nat :=
  let n := c.toNat
  if 48 ≤ n ∧ n ≤ 57 then some (n - 48)
  else if 97 ≤ n ∧ n ≤ 102 then some (10 + n - 97)
  else if 65 ≤ n ∧ n ≤ 70 then some (10 + n - 65) else none
private theorem hexNibble_hexDigit_of_lt {n : Nat} (h : n < 16) : hexNibble (hexDigit n) = some n := by
  have hm : n = 0 ∨ n = 1 ∨ n = 2 ∨ n = 3 ∨ n = 4 ∨ n = 5 ∨ n = 6 ∨ n = 7 ∨
      n = 8 ∨ n = 9 ∨ n = 10 ∨ n = 11 ∨ n = 12 ∨ n = 13 ∨ n = 14 ∨ n = 15 := by omega
  rcases hm with h0|h0|h0|h0|h0|h0|h0|h0|h0|h0|h0|h0|h0|h0|h0|h0 <;>
    simp (discharger := omega) [hexDigit, hexNibble, h0]
def hexDecodeChars : List Char → Option (List UInt8)
  | [] => some []
  | a :: b :: rest =>
    (hexNibble a).bind fun hi => (hexNibble b).bind fun lo =>
      (hexDecodeChars rest).map fun tl => UInt8.ofNat (hi * 16 + lo) :: tl
  | [_] => none
def hexDecode (s : String) : Option ByteArray := (hexDecodeChars s.toList).map List.toByteArray
private theorem hexDecodeChars_hexEncodeChars (l : List UInt8) :
    hexDecodeChars (hexEncodeChars l) = some l := by
  induction l with
  | nil => rfl
  | cons b rest ih =>
    have hb : b.toNat < 256 := by have h := UInt8.toNat_lt b; omega
    have hdiv : b.toNat / 16 < 16 := by omega
    have hmod : b.toNat % 16 < 16 := by omega
    have hbyte : UInt8.ofNat (b.toNat / 16) * 16 + UInt8.ofNat (b.toNat % 16) = b := by
      apply UInt8.toNat.inj
      simp [show (2 : Nat) ^ 8 = 256 by decide] <;> omega
    simp [hexEncodeChars, hexDecodeChars, hexNibble_hexDigit_of_lt hdiv,
      hexNibble_hexDigit_of_lt hmod, ih, hbyte]

theorem hexDecode_hexEncode (bs : ByteArray) : hexDecode (hexEncode bs) = some bs := by
  have h : List.toByteArray bs.data.toList = bs := by rw [ByteArray.ext_iff]; simp
  simp [hexDecode, hexEncode, String.toList_ofList, hexDecodeChars_hexEncodeChars, h]

theorem sortedStrs_cons_iff (x : String) (l : List String) :
    Lock.sortedStrs (x :: l) = true ↔ Lock.sortedStrs l = true ∧ ∀ y ∈ l, x < y := by
  induction l generalizing x with
  | nil => simp [Lock.sortedStrs]
  | cons a rest ih =>
    simp only [Lock.sortedStrs, Bool.and_eq_true, decide_eq_true_eq]
    constructor
    · rintro ⟨hxa, hs⟩
      refine ⟨hs, fun y hy => ?_⟩
      rcases List.mem_cons.mp hy with rfl | hy'
      · exact hxa
      · exact Std.lt_trans hxa (((ih a).mp hs).2 y hy')
    · rintro ⟨hs, hax⟩; exact ⟨hax a (by simp), hs⟩
private theorem sortedMap_cons_iff {α : Type} (key : α → String) (x : α) (l : List α) :
    Lock.sortedStrs ((x :: l).map key) = true ↔
      Lock.sortedStrs (l.map key) = true ∧ ∀ y ∈ l, key x < key y := by
  rw [List.map_cons, sortedStrs_cons_iff, List.forall_mem_map]
def insertBy {α : Type} (key : α → String) (x : α) : List α → List α
  | [] => [x]
  | a :: rest =>
    if key x < key a then x :: a :: rest
    else if key a < key x then a :: insertBy key x rest else a :: rest
def sortUniqBy {α : Type} (key : α → String) : List α → List α
  | [] => []
  | x :: xs => insertBy key x (sortUniqBy key xs)
private theorem mem_insertBy_imp {α : Type} {key : α → String} {x y : α} {l : List α}
    (h : y ∈ insertBy key x l) : y = x ∨ y ∈ l := by
  induction l with
  | nil => simp_all [insertBy]
  | cons a rest ih =>
    by_cases h1 : key x < key a
    · simp [insertBy, h1] at h ⊢ <;> grind
    · by_cases h2 : key a < key x <;> simp [insertBy, h1, h2] at h ⊢ <;> grind
private theorem insertBy_keys_sorted {α : Type} (key : α → String) (x : α) (l : List α)
    (hl : Lock.sortedStrs (l.map key) = true) :
    Lock.sortedStrs ((insertBy key x l).map key) = true := by
  induction l with
  | nil => simp [insertBy, Lock.sortedStrs]
  | cons a rest ih =>
    have hl' := (sortedMap_cons_iff key a rest).mp hl
    by_cases h1 : key x < key a
    · simp only [insertBy, ite_eq_left h1]
      refine (sortedMap_cons_iff key x (a :: rest)).mpr ⟨hl, fun y hy => ?_⟩
      rcases List.mem_cons.mp hy with rfl | hy'
      · exact h1
      · exact Std.lt_trans h1 (hl'.2 y hy')
    · by_cases h2 : key a < key x
      · simp only [insertBy, ite_eq_right h1, ite_eq_left h2]
        refine (sortedMap_cons_iff key a (insertBy key x rest)).mpr ⟨ih hl'.1, fun y hy => ?_⟩
        rcases mem_insertBy_imp hy with rfl | hy'
        · exact h2
        · exact hl'.2 y hy'
      · simp only [insertBy, ite_eq_right h1, ite_eq_right h2]; exact hl
private theorem insertBy_key_mem {α : Type} (key : α → String) (x : α) (l : List α) (k : String) :
    k ∈ (insertBy key x l).map key ↔ k = key x ∨ k ∈ l.map key := by
  induction l with
  | nil => simp [insertBy]
  | cons a rest ih =>
    by_cases h1 : key x < key a
    · simp [insertBy, h1]
    · by_cases h2 : key a < key x
      · simp [insertBy, h1, h2, ih] <;> grind
      · have heq : key x = key a := Std.eq_of_not_lt_of_not_gt h1 h2
        simp [insertBy, heq] <;> grind
private theorem sortUniqBy_keys_sorted {α : Type} (key : α → String) (xs : List α) :
    Lock.sortedStrs ((sortUniqBy key xs).map key) = true := by
  induction xs with
  | nil => rfl
  | cons x xs ih => exact insertBy_keys_sorted key x (sortUniqBy key xs) ih
private theorem sortUniqBy_key_mem {α : Type} (key : α → String) (xs : List α) (k : String) :
    k ∈ (sortUniqBy key xs).map key ↔ k ∈ xs.map key := by
  induction xs with
  | nil => simp [sortUniqBy]
  | cons x xs ih => simp [sortUniqBy, insertBy_key_mem, ih] <;> grind
private theorem mem_sortUniqBy_imp {α : Type} {key : α → String} {x : α} {l : List α}
    (h : x ∈ sortUniqBy key l) : x ∈ l := by
  induction l with
  | nil => simp [sortUniqBy] at h
  | cons a rest ih =>
    have h0 : x ∈ insertBy key a (sortUniqBy key rest) := h
    rcases mem_insertBy_imp h0 with rfl | h'
    · exact List.mem_cons.mpr (Or.inl rfl)
    · exact List.mem_cons.mpr (Or.inr (ih h'))

def sortUniqStrs (xs : List String) : List String := sortUniqBy id xs
def sortUniqPairs (xs : List (String × ByteArray)) : List (String × ByteArray) := sortUniqBy Prod.fst xs

theorem sortUniqStrs_mem (xs : List String) (x : String) : x ∈ sortUniqStrs xs ↔ x ∈ xs := by
  simpa [sortUniqStrs] using sortUniqBy_key_mem id xs x
theorem sortUniqStrs_sorted (xs : List String) : Lock.sortedStrs (sortUniqStrs xs) = true := by simpa [sortUniqStrs] using sortUniqBy_keys_sorted id xs
theorem sortUniqPairs_keys_sorted (xs : List (String × ByteArray)) :
    Lock.sortedStrs ((sortUniqPairs xs).map Prod.fst) = true := sortUniqBy_keys_sorted Prod.fst xs
theorem sortUniqPairs_keys_mem (xs : List (String × ByteArray)) (k : String) :
    k ∈ (sortUniqPairs xs).map Prod.fst ↔ k ∈ xs.map Prod.fst := sortUniqBy_key_mem Prod.fst xs k
private theorem sortUniqPairs_subset {xs : List (String × ByteArray)} {p : String × ByteArray}
    (h : p ∈ sortUniqPairs xs) : p ∈ xs := mem_sortUniqBy_imp h

def buildSnapshot (workspaceId : String) (members : List (String × Cap))
    (memberCreds : String → List (String × ByteArray)) (mcpPairs : List (String × ByteArray))
    (devices : List String) : Lock.Snapshot :=
  let us := sortUniqStrs (members.map Prod.fst)
  { v := 1, workspaceId := workspaceId, apiKeys := [], schedules := [],
    members := us.map (fun u => Lock.Member.mk u
      (((members.find? fun m => decide (m.1 = u)).map Prod.snd).getD Cap.bot) (sortUniqPairs (memberCreds u))),
    mcpHashes := sortUniqPairs mcpPairs, devices := sortUniqStrs devices }

section BuildSnapshotLemmas
variable (ws : String) (members : List (String × Cap)) (memberCreds : String → List (String × ByteArray))
  (mcpPairs : List (String × ByteArray)) (devices : List String)

theorem buildSnapshot_members_user :
    (buildSnapshot ws members memberCreds mcpPairs devices).members.map Lock.Member.user =
      sortUniqStrs (members.map Prod.fst) := by
  simp [buildSnapshot, Function.comp_def]
theorem buildSnapshot_members_sorted :
    Lock.sortedStrs ((buildSnapshot ws members memberCreds mcpPairs devices).members.map Lock.Member.user) = true := by
  rw [buildSnapshot_members_user]; exact sortUniqStrs_sorted _
theorem buildSnapshot_devices_sorted :
    Lock.sortedStrs (buildSnapshot ws members memberCreds mcpPairs devices).devices = true := sortUniqStrs_sorted devices
theorem buildSnapshot_mcp_sorted :
    Lock.sortedStrs ((buildSnapshot ws members memberCreds mcpPairs devices).mcpHashes.map Prod.fst) = true := sortUniqPairs_keys_sorted mcpPairs

theorem buildSnapshot_valid
    (hWs : 0 < ws.length) (hMem : ∀ u ∈ members.map Prod.fst, 0 < u.length)
    (hCreds : ∀ u c, c ∈ memberCreds u → 0 < c.1.length ∧ Lock.validCredPubkey c.2)
    (hMcp : ∀ p ∈ mcpPairs, p.2.size = 32) (hDev : ∀ d ∈ devices, 0 < d.length) :
    Lock.validSnapshot (buildSnapshot ws members memberCreds mcpPairs devices) = true := by
  have h1 : (buildSnapshot ws members memberCreds mcpPairs devices).members.all
      (fun m => decide (0 < m.user.length) && m.creds.all (fun c => decide (0 < c.1.length) && Lock.validCredPubkey c.2)) = true := by
    rw [List.all_eq_true]; intro m hm
    simp only [buildSnapshot, List.mem_map] at hm; obtain ⟨u, hu, rfl⟩ := hm
    have hu' : u ∈ members.map Prod.fst := (sortUniqStrs_mem _ _).mp hu
    simp only [Bool.and_eq_true, decide_eq_true_eq, List.all_eq_true]
    exact ⟨hMem u hu', fun c hc => hCreds u c (sortUniqPairs_subset hc)⟩
  have h2 : (buildSnapshot ws members memberCreds mcpPairs devices).devices.all (fun d => decide (0 < d.length)) = true := by
    rw [List.all_eq_true]; intro d hd
    simp only [buildSnapshot] at hd
    exact decide_eq_true (hDev d ((sortUniqStrs_mem _ _).mp hd))
  have h3 : (buildSnapshot ws members memberCreds mcpPairs devices).mcpHashes.all (fun p => decide (p.2.size = Lock.hashBytes)) = true := by
    rw [List.all_eq_true]; intro p hp
    simp only [buildSnapshot] at hp
    exact decide_eq_true (hMcp p (sortUniqPairs_subset hp))
  have hs1 := buildSnapshot_members_sorted ws members memberCreds mcpPairs devices
  have hs2 := buildSnapshot_devices_sorted ws members memberCreds mcpPairs devices
  have hs3 := buildSnapshot_mcp_sorted ws members memberCreds mcpPairs devices
  simp only [Lock.validSnapshot, h1, h2, h3, hs1, hs2, hs3]
  simp [buildSnapshot, hWs, Lock.sortedStrs]

theorem buildSnapshot_mkValid
    (hWs : 0 < ws.length) (hMem : ∀ u ∈ members.map Prod.fst, 0 < u.length)
    (hCreds : ∀ u c, c ∈ memberCreds u → 0 < c.1.length ∧ Lock.validCredPubkey c.2)
    (hMcp : ∀ p ∈ mcpPairs, p.2.size = 32) (hDev : ∀ d ∈ devices, 0 < d.length)
    (hOwner : Lock.ownerPresent (buildSnapshot ws members memberCreds mcpPairs devices) = true) :
    ∃ vs, Lock.mkValidSnapshot (buildSnapshot ws members memberCreds mcpPairs devices) = some vs := by
  have hv := buildSnapshot_valid ws members memberCreds mcpPairs devices hWs hMem hCreds hMcp hDev
  simp [Lock.mkValidSnapshot, hv, hOwner]
end BuildSnapshotLemmas

private theorem mapM_dec_enc {α β : Type} {enc : β → α} {dec : α → Option β}
    (h : ∀ x, dec (enc x) = some x) (l : List β) : (l.map enc).mapM dec = some l := by
  induction l with
  | nil => rfl
  | cons x xs ih => simp [List.mapM_cons, h x, ih]

def encCredPair (p : String × ByteArray) : Value := .obj [("id", .str p.1), ("pk", .str (hexEncode p.2))]
def decCredPair (v : Value) : Option (String × ByteArray) := do
  let id ← getStr v "id"
  let pk ← hexDecode (← getStr v "pk")
  pure (id, pk)
theorem decCredPair_encCredPair (p : String × ByteArray) : decCredPair (encCredPair p) = some p := by simp [decCredPair, encCredPair, getStr, lookup, hexDecode_hexEncode]
def encMcpPair (p : String × ByteArray) : Value := .obj [("id", .str p.1), ("h", .str (hexEncode p.2))]
def decMcpPair (v : Value) : Option (String × ByteArray) := do
  let id ← getStr v "id"
  let h ← hexDecode (← getStr v "h")
  pure (id, h)
theorem decMcpPair_encMcpPair (p : String × ByteArray) : decMcpPair (encMcpPair p) = some p := by simp [decMcpPair, encMcpPair, getStr, lookup, hexDecode_hexEncode]

def encMember (m : Lock.Member) : Value :=
  .obj [("user", .str m.user), ("cap", .num (capBits m.cap : Int)), ("creds", .arr (m.creds.map encCredPair))]
def decMember (v : Value) : Option Lock.Member := do
  let user ← getStr v "user"
  let capN ← getNat v "cap"
  let creds ← (← getArr v "creds").mapM decCredPair
  pure { user := user, cap := capOfBits capN, creds := creds }
def decStrVal (v : Value) : Option String := match v with | .str s => some s | _ => none
def encSnapshot (s : Lock.Snapshot) : Value :=
  .obj [("v", .num (s.v : Int)), ("ws", .str s.workspaceId), ("members", .arr (s.members.map encMember)),
        ("devices", .arr (s.devices.map Value.str)), ("mcp", .arr (s.mcpHashes.map encMcpPair))]
def decSnapshot (j : Value) : Option Lock.Snapshot := do
  let v ← getNat j "v"
  if v = 1 then
    let ws ← getStr j "ws"
    let members ← (← getArr j "members").mapM decMember
    let devices ← (← getArr j "devices").mapM decStrVal
    let mcpHashes ← (← getArr j "mcp").mapM decMcpPair
    pure { v := v, workspaceId := ws, members := members, apiKeys := [], mcpHashes := mcpHashes, schedules := [], devices := devices }
  else none
def encTransition (t : Lock.Transition) : Value :=
  .obj [("next", encSnapshot t.next), ("prevHash", .str (hexEncode t.prevHash)),
        ("signerUser", .str t.signerUser), ("signerCredId", .str t.signerCredId), ("sig", .str (hexEncode t.sig)),
        ("authData", .str (hexEncode t.authData)), ("clientDataJson", .str (hexEncode t.clientDataJson))]
def decTransition (j : Value) : Option Lock.Transition := do
  let next ← decSnapshot (← lookup j "next")
  let prevHash ← hexDecode (← getStr j "prevHash")
  let signerUser ← getStr j "signerUser"
  let signerCredId ← getStr j "signerCredId"
  let sig ← hexDecode (← getStr j "sig")
  let authData ← hexDecode ((getStr j "authData").getD "")
  let clientDataJson ← hexDecode ((getStr j "clientDataJson").getD "")
  pure { next := next, prevHash := prevHash, signerUser := signerUser, signerCredId := signerCredId, sig := sig, authData := authData, clientDataJson := clientDataJson }
def decodePersistedLock (j : Value) : Option (Lock.ValidSnapshot × String × String × Nat) := do
  let s ← decSnapshot (← lookup j "snap")
  let origin ← getStr j "origin"
  let rpId ← getStr j "rpId"
  let gen ← getNat j "gen"
  if origin.isEmpty || rpId.isEmpty then none
  else do
    let vs ← Lock.mkValidSnapshot s
    pure (vs, origin, rpId, gen)

theorem decMember_encMember (m : Lock.Member) : decMember (encMember m) = some m := by
  have hc : (m.creds.map encCredPair).mapM decCredPair = some m.creds := mapM_dec_enc (enc := encCredPair) (dec := decCredPair) decCredPair_encCredPair m.creds
  simp [decMember, encMember, getStr, getNat, getArr, lookup, Int.natCast_nonneg, capOfBits_capBits, hc]
theorem decSnapshot_encSnapshot (s : Lock.Snapshot) (hv : s.v = 1)
    (hak : s.apiKeys = []) (hsch : s.schedules = []) : decSnapshot (encSnapshot s) = some s := by
  rcases s with ⟨v, ws, mems, ak, mcp, sch, dev⟩
  subst hv; subst hak; subst hsch
  have hm : ((mems.map encMember).mapM decMember) = some mems := mapM_dec_enc (enc := encMember) (dec := decMember) decMember_encMember mems
  have hd : ((dev.map Value.str).mapM decStrVal) = some dev := mapM_dec_enc (enc := Value.str) (dec := decStrVal) (fun _ => rfl) dev
  have hk : ((mcp.map encMcpPair).mapM decMcpPair) = some mcp := mapM_dec_enc (enc := encMcpPair) (dec := decMcpPair) decMcpPair_encMcpPair mcp
  simp [decSnapshot, encSnapshot, getNat, getStr, getArr, lookup, hm, hd, hk]

end Rc.LockWire
