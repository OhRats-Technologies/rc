import Rc.Core

/-!
# Rc.Prog: Typed causal interaction trees (replaces Effects + Step + Runtime)

Every side-effecting transition returns a finite `Prog α` tree over typed OS
primitives `Op : Type → Type`. Because each `Op` returns its concrete result
(`Bool`, `Option ProcHandle`, `Option ByteArray`, `Option Int32`), causal
dependencies like persist-before-spawn are structural data dependencies rather
than string-matching hacks over flat `List Effect`s, and failed effects never
advance pure state.

Both the native `IO` runtime (`interpIO`) and the pure verification model
(`interpPure`) execute the exact same `Prog` terms.
-/
namespace Rc.Prog

/-- Live OS process handle returned by `Op.spawn`. -/
structure ProcHandle where
  pid : UInt32
  outFd : UInt32
  inFd : Option UInt32
  pty : Bool
deriving DecidableEq, Repr

/-- Typed spawn plan (exact argv, cwd, env, optional PTY geometry). -/
structure SpawnPlan where
  argv : List String
  cwd : String
  env : List (String × String)
  pty : Option (Nat × Nat)
deriving DecidableEq, Repr

/-- Primitive OS operations indexed by their return type. -/
inductive Op : Type → Type where
  | claimReplay (execId : String) (delta : ByteArray) : Op Bool
  | persistLock (canonical : ByteArray) (gen : Nat)   : Op Bool
  | spawn       (plan : SpawnPlan)                    : Op (Option ProcHandle)
  | signalTree  (h : ProcHandle) (sig : Signal)       : Op Bool
  | killTree    (h : ProcHandle)                      : Op Bool
  | writeStdin  (h : ProcHandle) (bytes : ByteArray)  : Op Bool
  | readOutput  (h : ProcHandle) (maxBytes : Nat)     : Op (Option ByteArray)
  | ptyResize   (h : ProcHandle) (cols rows : Nat)    : Op Bool
  | waitProc    (h : ProcHandle)                      : Op (Option Int32)
  | closeFd     (fd : UInt32)                         : Op Bool
  | sendFrame   (session : String) (ct : ByteArray)   : Op Bool
  | closeConn   (session : String)                    : Op Unit
  | armTimer    (atMs : MonoMs)                       : Op Unit
  | eraseNode                                         : Op Unit
  | logDiag     (payload : ByteArray)                 : Op Unit

/-- Finite causal interaction tree over `Op`. -/
inductive Prog (α : Type) : Type 1 where
  | ret  (a : α) : Prog α
  | step {β : Type} (op : Op β) (k : β → Prog α) : Prog α

def act {β : Type} (op : Op β) : Prog β :=
  Prog.step op Prog.ret

def bindProg {α β : Type} : Prog α → (α → Prog β) → Prog β
  | .ret a, f => f a
  | .step op k, f => .step op (fun r => bindProg (k r) f)

def mapProg {α β : Type} (f : α → β) (p : Prog α) : Prog β :=
  bindProg p (fun a => .ret (f a))

instance : Monad Prog where
  pure := Prog.ret
  bind := bindProg
  map := mapProg

/-- Native IO interpreter: executes `Prog` step-by-step against `RealFFI`. -/
def interpIO {α : Type} (exec : ∀ {β : Type}, Op β → IO β) : Prog α → IO α
  | .ret a => pure a
  | .step op k => do
      let r ← exec op
      interpIO exec (k r)

/-- Pure world interpreter for proofs and deterministic simulation. -/
def interpPure {W α : Type} (exec : ∀ {β : Type}, Op β → W → W × β) :
    Prog α → W → W × α
  | .ret a, w => (w, a)
  | .step op k, w =>
      let (w', r) := exec op w
      interpPure exec (k r) w'

/-! ### Structural causal safety theorems -/

/-- No branch of `p` ever invokes `Op.spawn`. -/
def NoSpawn {α : Type} : Prog α → Prop
  | .ret _ => True
  | .step (.spawn _) _ => False
  | .step _ k => ∀ r, NoSpawn (k r)

/-- Every `Op.spawn` in `p` occurs strictly inside the `true` branch of
`Op.claimReplay execId _`, and the `false` branch never spawns. -/
def SpawnGuardedBy {α : Type} (execId : String) : Prog α → Prop
  | .ret _ => True
  | .step (.claimReplay id _) k =>
      if id = execId then NoSpawn (k false)
      else ∀ r, SpawnGuardedBy execId (k r)
  | .step (.spawn _) _ => False
  | .step _ k => ∀ r, SpawnGuardedBy execId (k r)

/-- Canonical guarded-spawn combinator: persist replay claim first; only if
the OS acknowledges durability (`true`) does `spawn` execute. -/
def guardedSpawn {α : Type} (execId : String) (delta : ByteArray)
    (plan : SpawnPlan) (onPersistFail : α) (onSpawnFail : α)
    (onSpawned : ProcHandle → α) : Prog α :=
  .step (.claimReplay execId delta) fun ok =>
    if ok then
      .step (.spawn plan) fun
        | none => .ret onSpawnFail
        | some h => .ret (onSpawned h)
    else
      .ret onPersistFail

/-- `guardedSpawn` structurally enforces persist-before-spawn. -/
theorem guardedSpawn_causal {α : Type} (execId : String) (delta : ByteArray)
    (plan : SpawnPlan) (onPersistFail onSpawnFail : α)
    (onSpawned : ProcHandle → α) :
    SpawnGuardedBy execId
      (guardedSpawn execId delta plan onPersistFail onSpawnFail onSpawned) := by
  simp [guardedSpawn, SpawnGuardedBy, NoSpawn]

/-- If `claimReplay` returns `false`, `guardedSpawn` returns `onPersistFail`
without touching `spawn` or advancing caller state. -/
theorem guardedSpawn_persist_fail_aborts {W α : Type}
    (exec : ∀ {β : Type}, Op β → W → W × β)
    (execId : String) (delta : ByteArray) (plan : SpawnPlan)
    (onPersistFail onSpawnFail : α) (onSpawned : ProcHandle → α)
    (w w1 : W) (hfail : exec (.claimReplay execId delta) w = (w1, false)) :
    interpPure exec
      (guardedSpawn execId delta plan onPersistFail onSpawnFail onSpawned) w =
      (w1, onPersistFail) := by
  simp [guardedSpawn, interpPure, hfail]

/-- If `claimReplay` returns `true` and `spawn` returns `some h`, `guardedSpawn`
threads the world through persist then spawn and returns `onSpawned h`. -/
theorem guardedSpawn_ok {W α : Type}
    (exec : ∀ {β : Type}, Op β → W → W × β)
    (execId : String) (delta : ByteArray) (plan : SpawnPlan)
    (onPersistFail onSpawnFail : α) (onSpawned : ProcHandle → α)
    (w w1 w2 : W) (h : ProcHandle)
    (h1 : exec (.claimReplay execId delta) w = (w1, true))
    (h2 : exec (.spawn plan) w1 = (w2, some h)) :
    interpPure exec
      (guardedSpawn execId delta plan onPersistFail onSpawnFail onSpawned) w =
      (w2, onSpawned h) := by
  simp [guardedSpawn, interpPure, h1, h2]

end Rc.Prog
