import Rc.Core
import Rc.Lock
import Rc.Permit
import Rc.Prog

/-!
# Rc.Lifecycle: Typestate Node lifecycle driven by proof-carrying Permits

Replaces `NodeLifecycle.lean`.
- `NodeState` is a 4-constructor sum type (`unbootstrapped | locked |
  revokedPending | erased`): `enrollment` and `service` are derived
  projections, never orthogonal booleans that can drift out of sync.
- Erase on 410 requires a proof-carrying `Permit.tombstone` (no raw `Bool`!).
- Generic 404 / 401 / transport failure is a provable no-op on locked Nodes.
-/
namespace Rc.Lifecycle

/-- Exact reachable Node lifecycle states. -/
inductive NodeState where
  | unbootstrapped
  | locked         (snap : Lock.ValidSnapshot) (origin rpId : String) (gen : Nat)
  | revokedPending (snap : Lock.ValidSnapshot) (origin rpId : String) (gen : Nat)
  | erased
deriving DecidableEq

/-- Derived enrollment projection (true iff locked or awaiting authentic 410). -/
def isEnrolled : NodeState → Bool
  | .locked .. => true
  | .revokedPending .. => true
  | .unbootstrapped => false
  | .erased => false

/-- Typed lifecycle events. -/
inductive Event (clk : Permit.ClockPolicy) (now : WallMs) where
  | lockSync   (t : Lock.Transition)
  | status410Authentic (deviceId : String) (serverPubkey sig : ByteArray)
      (h : FFI.ed25519Verify serverPubkey (Permit.tombstoneBytes deviceId) sig = true)
  | status410Unauthenticated
  | status404Unknown
  | status401AuthFail
  | transportError
  | localUninstall
  | enrollNew  (selfDevice : String) (snap : Lock.Snapshot) (origin rpId : String)

/-- Pure lifecycle transition returning a causal `Prog NodeState`. -/
def step {clk : Permit.ClockPolicy} {now : WallMs} (s : NodeState) :
    Event clk now → Prog.Prog NodeState
  | .lockSync t =>
      match s with
      | .locked cur origin rpId g =>
          match Lock.applyTransition (.locked cur origin rpId g) t with
          | .ok (.locked nextVs o r g') =>
              .step (.persistLock (Lock.canonicalEncode nextVs.val) g') fun ok =>
                if ok then .ret (.locked nextVs o r g') else .ret s
          | _ => .ret s
      | _ => .ret s
  | .status410Authentic .. =>
      .step .eraseNode fun _ => .ret .erased
  | .status410Unauthenticated =>
      match s with
      | .locked snap o r g => .ret (.revokedPending snap o r g)
      | _ => .ret s
  | .status404Unknown => .ret s
  | .status401AuthFail => .ret s
  | .transportError => .ret s
  | .localUninstall =>
      .step .eraseNode fun _ => .ret .unbootstrapped
  | .enrollNew selfDevice snap origin rpId =>
      match s with
      | .unbootstrapped | .erased =>
          match Lock.initializeLock selfDevice .missing snap origin rpId with
          | .ok (.locked vs o r g) =>
              .step (.persistLock (Lock.canonicalEncode vs.val) g) fun ok =>
                if ok then .ret (.locked vs o r g) else .ret s
          | _ => .ret s
      | _ => .ret s

/-! ### Theorems -/

/-- Generic 404/401/transport error never erases or mutates a Node. -/
theorem unknown_preserves_state {clk : Permit.ClockPolicy} {now : WallMs}
    (s : NodeState) :
    step (clk := clk) (now := now) s .status404Unknown = .ret s ∧
    step (clk := clk) (now := now) s .status401AuthFail = .ret s ∧
    step (clk := clk) (now := now) s .transportError = .ret s :=
  ⟨rfl, rfl, rfl⟩

/-- Unauthenticated 410 preserves enrollment and lock snapshot. -/
theorem unauthenticated_410_preserves_lock {clk : Permit.ClockPolicy} {now : WallMs}
    (snap : Lock.ValidSnapshot) (o r : String) (g : Nat) :
    step (clk := clk) (now := now) (.locked snap o r g) .status410Unauthenticated =
      .ret (.revokedPending snap o r g) := rfl

/-- Fresh TOFU enrollment never overwrites an existing lock. -/
theorem enroll_never_overwrites_locked {clk : Permit.ClockPolicy} {now : WallMs}
    (snap : Lock.ValidSnapshot) (o r : String) (g : Nat)
    (dev : String) (s2 : Lock.Snapshot) (o2 r2 : String) :
    step (clk := clk) (now := now) (.locked snap o r g) (.enrollNew dev s2 o2 r2) =
      .ret (.locked snap o r g) := rfl

/-- Failed `persistLock` leaves locked state completely unchanged. -/
theorem lockSync_persist_fail_unchanged {W : Type}
    (exec : ∀ {β}, Prog.Op β → W → W × β)
    {clk : Permit.ClockPolicy} {now : WallMs}
    (cur : Lock.ValidSnapshot) (o r : String) (g : Nat) (t : Lock.Transition)
    (w : W) (hfail : ∀ b n, (exec (.persistLock b n) w).2 = false) :
    (Prog.interpPure exec (step (clk := clk) (now := now) (.locked cur o r g) (.lockSync t)) w).2 =
      .locked cur o r g := by
  simp only [step]
  cases htr : Lock.applyTransition (.locked cur o r g) t with
  | error _ => rfl
  | ok st =>
    cases st with
    | missing => rfl
    | corrupt => rfl
    | locked nextVs o' r' g' =>
      simp only [Prog.interpPure]
      have hf := hfail (Lock.canonicalEncode nextVs.val) g'
      rw [hf]
      rfl

end Rc.Lifecycle
