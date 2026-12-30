import Rc.Core
import Rc.Json
import Rc.Permit

/-!
# Rc.GrantWire: JSON wire codecs for RC Lock execution grants
-/

namespace Rc.GrantWire

open Rc.Json

def capBits (c : Cap) : Nat :=
  (if c.observe then 1 else 0) + (if c.terminal then 2 else 0) +
  (if c.manageDevices then 4 else 0) + (if c.manageWorkspaces then 8 else 0) +
  (if c.adminKeys then 16 else 0) + (if c.deleteAccount then 32 else 0) +
  (if c.lockSync then 64 else 0)

def capOfBits (n : Nat) : Cap where
  observe := Nat.testBit n 0
  terminal := Nat.testBit n 1
  manageDevices := Nat.testBit n 2
  manageWorkspaces := Nat.testBit n 3
  adminKeys := Nat.testBit n 4
  deleteAccount := Nat.testBit n 5
  lockSync := Nat.testBit n 6

theorem capOfBits_capBits (c : Cap) : capOfBits (capBits c) = c := by
  cases c with
  | mk b0 b1 b2 b3 b4 b5 b6 =>
    cases b0 <;> cases b1 <;> cases b2 <;> cases b3 <;> cases b4 <;> cases b5 <;> cases b6 <;> rfl

def hexNibble (c : Char) : Option Nat :=
  let n := c.toNat
  if 48 ≤ n ∧ n ≤ 57 then some (n - 48)
  else if 97 ≤ n ∧ n ≤ 102 then some (10 + n - 97)
  else if 65 ≤ n ∧ n ≤ 70 then some (10 + n - 65)
  else none

private theorem hexNibble_hexDigit_of_lt {n : Nat} (h : n < 16) :
    hexNibble (hexDigit n) = some n := by
  have hm : n = 0 ∨ n = 1 ∨ n = 2 ∨ n = 3 ∨ n = 4 ∨ n = 5 ∨ n = 6 ∨ n = 7 ∨
      n = 8 ∨ n = 9 ∨ n = 10 ∨ n = 11 ∨ n = 12 ∨ n = 13 ∨ n = 14 ∨ n = 15 := by omega
  rcases hm with h0|h0|h0|h0|h0|h0|h0|h0|h0|h0|h0|h0|h0|h0|h0|h0 <;>
    simp (discharger := omega) [hexDigit, hexNibble, h0]

def hexDecodeChars : List Char → Option (List UInt8)
  | [] => some []
  | a :: b :: rest => do
    let hi ← hexNibble a
    let lo ← hexNibble b
    let bs ← hexDecodeChars rest
    pure (UInt8.ofNat (hi * 16 + lo) :: bs)
  | [_] => none

def hexDecode (s : String) : Option ByteArray :=
  (hexDecodeChars s.toList).map List.toByteArray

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
  have h : List.toByteArray bs.data.toList = bs := by
    rw [ByteArray.ext_iff]; simp
  simp [hexDecode, hexEncode, String.toList_ofList, hexDecodeChars_hexEncodeChars, h]

def encOptWall : Option WallMs → Value
  | none => .null
  | some t => .num (t.ms : Int)

def decOptWall : Option Value → Option (Option WallMs)
  | none => some none
  | some .null => some none
  | some (.num n) => if 0 ≤ n then some (some ⟨n.toNat⟩) else none
  | some _ => none

theorem decOptWall_encOptWall (o : Option WallMs) :
    decOptWall (some (encOptWall o)) = some o := by
  cases o with
  | none => rfl
  | some t => simp [encOptWall, decOptWall, Int.natCast_nonneg]

def encMcpGrant (g : Permit.McpGrant) : Value :=
  .obj [("v", .num (g.v : Int)), ("id", .str g.id), ("uid", .str g.userId),
        ("aud", .str g.audience), ("cap", .num (capBits g.cap : Int)),
        ("iat", .num (g.issuedAt.ms : Int)), ("exp", encOptWall g.expiresAt)]

def decMcpGrant (j : Value) : Option Permit.McpGrant := do
  let v ← getNat j "v"
  let id ← getStr j "id"
  let uid ← getStr j "uid"
  let aud ← getStr j "aud"
  let capN ← getNat j "cap"
  let iat ← getNat j "iat"
  let exp ← decOptWall (lookup j "exp")
  pure { v := v, id := id, userId := uid, audience := aud, cap := capOfBits capN,
         issuedAt := ⟨iat⟩, expiresAt := exp }

def encControlGrant (g : Permit.ControlGrant) : Value :=
  .obj [("v", .num (g.v : Int)), ("cid", .str g.clientId), ("uid", .str g.userId),
        ("crid", .str g.credentialId), ("pk", .str (hexEncode g.signingPubkey)),
        ("cap", .num (capBits g.cap : Int)), ("iat", .num (g.issuedAt.ms : Int)),
        ("exp", encOptWall g.expiresAt)]

def decControlGrant (j : Value) : Option Permit.ControlGrant := do
  let v ← getNat j "v"
  let cid ← getStr j "cid"
  let uid ← getStr j "uid"
  let crid ← getStr j "crid"
  let pkHex ← getStr j "pk"
  let pk ← hexDecode pkHex
  let capN ← getNat j "cap"
  let iat ← getNat j "iat"
  let exp ← decOptWall (lookup j "exp")
  pure { v := v, clientId := cid, userId := uid, credentialId := crid,
         signingPubkey := pk, cap := capOfBits capN, issuedAt := ⟨iat⟩, expiresAt := exp }

theorem decMcpGrant_encMcpGrant (g : Permit.McpGrant) :
    decMcpGrant (encMcpGrant g) = some g := by
  rcases g with ⟨v, id, uid, aud, cap, ⟨iat⟩, exp⟩
  simp [decMcpGrant, encMcpGrant, getNat, getStr, lookup,
    Int.natCast_nonneg, capOfBits_capBits, decOptWall_encOptWall]

theorem decControlGrant_encControlGrant (g : Permit.ControlGrant) :
    decControlGrant (encControlGrant g) = some g := by
  rcases g with ⟨v, cid, uid, crid, pk, cap, ⟨iat⟩, exp⟩
  simp [decControlGrant, encControlGrant, getNat, getStr, lookup,
    Int.natCast_nonneg, hexDecode_hexEncode, capOfBits_capBits, decOptWall_encOptWall]

end Rc.GrantWire
