import Rc.Core
import Rc.Lock
import Rc.WebAuthn
import Rc.QrEncode

/-!
# Rc.Qr: Pairing URI model (`#pair=...` fragment) and compact terminal block matrix
-/
namespace Rc.Qr

structure PairUri where
  baseUrl : String
  nodeEd25519 : ByteArray
  nodeX25519 : ByteArray
  nonce : ByteArray
  cap : Cap
deriving DecidableEq

def capMask (c : Cap) : Nat :=
  (if c.observe then 1 else 0) +
  (if c.terminal then 2 else 0) +
  (if c.manageDevices then 4 else 0) +
  (if c.manageWorkspaces then 8 else 0) +
  (if c.adminKeys then 16 else 0) +
  (if c.deleteAccount then 32 else 0) +
  (if c.lockSync then 64 else 0)

def narrowPair (parent : Cap) (u : PairUri) : PairUri :=
  { u with cap := Cap.meet parent u.cap }

theorem narrowPair_never_widens (parent : Cap) (u : PairUri) :
    Cap.Le (narrowPair parent u).cap parent ∧ Cap.Le (narrowPair parent u).cap u.cap :=
  ⟨Cap.meet_le_left parent u.cap, Cap.meet_le_right parent u.cap⟩

def fragmentOf (u : PairUri) : String :=
  "pair=" ++ WebAuthn.encodeBase64Url u.nodeEd25519 ++ "." ++
  WebAuthn.encodeBase64Url u.nodeX25519 ++ "." ++
  WebAuthn.encodeBase64Url u.nonce ++ "." ++ toString (capMask u.cap)

def formatUri (u : PairUri) : String :=
  u.baseUrl ++ "#" ++ fragmentOf u

def httpPart (uri : String) : String :=
  String.ofList (uri.toList.takeWhile fun c => c ≠ '#')

theorem httpPart_formatUri_no_secret (u : PairUri)
    (hNoHash : ∀ c ∈ u.baseUrl.toList, c ≠ '#') :
    httpPart (formatUri u) = u.baseUrl := by
  have htake : ∀ (a b : List Char), (∀ c ∈ a, c ≠ '#') →
      (a ++ '#' :: b).takeWhile (fun c => decide (c ≠ '#')) = a := by
    intro a b ha
    induction a with
    | nil => rfl
    | cons x xs ih =>
      have hx : x ≠ '#' := ha x List.mem_cons_self
      have hxs : ∀ c ∈ xs, c ≠ '#' := fun c hc => ha c (List.mem_cons_of_mem _ hc)
      simp only [List.cons_append, List.takeWhile_cons, decide_eq_true hx, ↓reduceIte, ih hxs]
  unfold httpPart formatUri
  have hl : (u.baseUrl ++ "#" ++ fragmentOf u).toList =
      u.baseUrl.toList ++ '#' :: (fragmentOf u).toList := by
    simp [String.toList_append]
  rw [hl, htake _ _ hNoHash]
  exact String.ofList_toList

def renderPairCard (u : PairUri) : String :=
  let uri := formatUri u
  let qr := match QrEncode.renderHalfBlocks uri with
    | some rows => String.intercalate "\n" rows ++ "\n\n"
    | none => ""
  qr ++ "Pair URL:\n" ++ uri ++ "\n"

end Rc.Qr
