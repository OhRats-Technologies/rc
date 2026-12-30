import Rc.Core

/-!
# Rc.NonceStore: Expiry-bounded nonce replay registry for PoP authentication

Pure claim model + atomic `IO.Ref` wrapper. A nonce key is unique per principal
(scope prefix + nonce) and recorded with expiry `now + skew`. An unexpired recorded
nonce can never be claimed again (`claim_replay_rejected` theorem).
-/
namespace Rc.NonceStore

abbrev Registry := List (String × Nat)

def compositeKey (scope nonce : String) : String := scope ++ ":" ++ nonce

def prune (now : Nat) (entries : Registry) : Registry :=
  entries.filter fun e => decide (now < e.2)

/-- Pure claim: returns updated registry iff `nonce` non-empty and `compositeKey` not live. -/
def claim (now skew : Nat) (entries : Registry) (scope nonce : String) : Option Registry :=
  if nonce.isEmpty then none
  else
    let live := prune now entries
    let k := compositeKey scope nonce
    if live.any (fun e => decide (e.1 = k)) then none
    else some ((k, now + skew) :: live)

/-- Atomic IO claim on a shared ref (safe under concurrent connection tasks). -/
def claimIO (ref : IO.Ref Registry) (now skew : Nat) (scope nonce : String) : IO Bool :=
  ref.modifyGet fun entries =>
    match claim now skew entries scope nonce with
    | some entries' => (true, entries')
    | none => (false, entries)

theorem claim_replay_rejected (now skew : Nat) (entries : Registry)
    (scope nonce : String) (exp : Nat)
    (hmem : (compositeKey scope nonce, exp) ∈ entries) (hlive : now < exp) :
    claim now skew entries scope nonce = none := by
  unfold claim
  split
  · rfl
  · have hmemLive : (compositeKey scope nonce, exp) ∈ prune now entries := by
      simp [prune, List.mem_filter, hmem, hlive]
    have hany : (prune now entries).any (fun e => decide (e.1 = compositeKey scope nonce)) = true := by
      refine List.any_eq_true.mpr ⟨(compositeKey scope nonce, exp), hmemLive, ?_⟩
      simp
    simp [hany]

theorem claim_empty_nonce_rejected (now skew : Nat) (entries : Registry) (scope : String) :
    claim now skew entries scope "" = none := rfl

end Rc.NonceStore
