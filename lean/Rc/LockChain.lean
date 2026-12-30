import Rc.Lock

/-!
# Rc.LockChain: Event-sourced workspace RC Lock chains

A workspace chain is `(initial gen-0 snapshot, origin, rpId, transitions)`.
Current head is derived by replaying `Lock.applyTransition` from `initial` — no
separate mutable "current snapshot" field that can drift from the signed log.

Offline Nodes catch up from their local generation by applying signed
transitions `drop gen`; every step is verified locally on the Node via
`Lock.applyTransition` (Owner signature, `prevHash`, generation, workspaceId).
-/
namespace Rc.LockChain

structure WorkspaceChain where
  workspaceId : String
  initial : Lock.Snapshot
  origin : String
  rpId : String
  transitions : List Lock.Transition
deriving DecidableEq

def chainStart (c : WorkspaceChain) : Lock.LockState :=
  match Lock.mkValidSnapshot c.initial with
  | some vs =>
      if c.initial.workspaceId = c.workspaceId then .locked vs c.origin c.rpId 0
      else .missing
  | none => .missing

/-- Pure fold of transitions via `Lock.applyTransition`. Chains are only extended
by `appendTransition` after verifying `applyTransition` on the current head, so
every transition in a well-formed chain succeeds. -/
def foldTransitions : Lock.LockState → List Lock.Transition → Lock.LockState
  | st, [] => st
  | st, t :: rest =>
      match Lock.applyTransition st t with
      | .ok next => foldTransitions next rest
      | .error _ => foldTransitions st rest

def chainHead (c : WorkspaceChain) : Lock.LockState :=
  foldTransitions (chainStart c) c.transitions

def headGenOf : Lock.LockState → Option Nat
  | .locked _ _ _ g => some g
  | _ => none

def transitionsAfter (c : WorkspaceChain) (gen : Nat) : List Lock.Transition :=
  c.transitions.drop gen

/-- Append a new Owner-signed transition only if `Lock.applyTransition` accepts it
against the current chain head. -/
def appendTransition (c : WorkspaceChain) (t : Lock.Transition) :
    Except Lock.Rejection WorkspaceChain :=
  match Lock.applyTransition (chainHead c) t with
  | .ok _ => .ok { c with transitions := c.transitions ++ [t] }
  | .error e => .error e

/-! ### Theorems -/

private theorem appendTransition_eq {c c' : WorkspaceChain} {t : Lock.Transition}
    (h : appendTransition c t = .ok c') : c' = { c with transitions := c.transitions ++ [t] } := by
  unfold appendTransition at h
  split at h <;> simp_all

theorem foldTransitions_append (st : Lock.LockState) (xs ys : List Lock.Transition) :
    foldTransitions st (xs ++ ys) = foldTransitions (foldTransitions st xs) ys := by
  induction xs generalizing st with
  | nil => rfl
  | cons x xs ih =>
      simp only [List.cons_append, foldTransitions]
      cases Lock.applyTransition st x with
      | ok next => exact ih next
      | error e => exact ih st

theorem appendTransition_chainHead {c c' : WorkspaceChain} {t : Lock.Transition}
    (h : appendTransition c t = .ok c') :
    chainHead c' = foldTransitions (chainHead c) [t] := by
  have heq := appendTransition_eq h
  subst c'
  exact foldTransitions_append (chainStart c) c.transitions [t]

theorem appendTransition_length {c c' : WorkspaceChain} {t : Lock.Transition}
    (h : appendTransition c t = .ok c') : c'.transitions.length = c.transitions.length + 1 := by
  have heq := appendTransition_eq h
  rw [heq]
  simp

theorem appendTransition_gen_succ {c c' : WorkspaceChain} {t : Lock.Transition}
    {vs : Lock.ValidSnapshot} {o r : String} {g : Nat}
    (h : appendTransition c t = .ok c')
    (hc : chainHead c = .locked vs o r g) : headGenOf (chainHead c') = some (g + 1) := by
  have hstep : ∃ next, Lock.applyTransition (.locked vs o r g) t = .ok next := by
    unfold appendTransition at h
    rw [hc] at h
    split at h <;> simp_all
  obtain ⟨next, hnext⟩ := hstep
  cases next with
  | missing => simp only [Lock.applyTransition] at hnext; grind
  | corrupt => simp only [Lock.applyTransition] at hnext; grind
  | locked vs2 o2 r2 g2 =>
      have hf := Lock.applyTransition_ok_facts hnext
      have hg : g2 = g + 1 := hf.2.2.2.1
      rw [appendTransition_chainHead h, hc]
      simp [foldTransitions, hnext, headGenOf, hg]

end Rc.LockChain
