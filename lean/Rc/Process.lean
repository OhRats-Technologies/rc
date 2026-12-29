import Rc.Core
import Rc.Lease

/-!
# Rc.Process: Typestate process admission & Windows-safe environment

Zero heuristic constants: terminal dimension bounds are supplied by the caller
in `TermBounds` (`minDim ≤ maxDim`, no hardcoded `2..500`).

Typestate `ExecSpec` makes illegal combinations unrepresentable:
- `interactive`: requires a shell/login mode + valid `TermGeometry` + `attached` lease.
- `attachedPipe`: exact argv or shell mode + `attached` lease, no PTY.
- `managed`: exact argv or shell mode + `managed`/`scheduled` lease, no PTY.
All cross-field coherence invariants (`pty_only_attached`, `interactive_argv_rejected`,
`login_requires_pty`, `env_safe`) hold by type construction.
-/
namespace Rc.Process

/-- Caller-supplied terminal dimension bounds (replaces hardcoded `2..500`). -/
structure TermBounds where
  minDim : Nat
  maxDim : Nat
  hOrder : minDim ≤ maxDim
deriving DecidableEq

/-- Validated terminal geometry within `b`. -/
structure TermGeometry (b : TermBounds) where
  cols : Nat
  rows : Nat
  hCols : b.minDim ≤ cols ∧ cols ≤ b.maxDim
  hRows : b.minDim ≤ rows ∧ rows ≤ b.maxDim
deriving DecidableEq

def mkTermGeometry (b : TermBounds) (cols rows : Nat) : Option (TermGeometry b) :=
  if h : (b.minDim ≤ cols ∧ cols ≤ b.maxDim) ∧ (b.minDim ≤ rows ∧ rows ≤ b.maxDim) then
    some ⟨cols, rows, h.1, h.2⟩
  else none

/-! ### Environment safety (valid names + no case-insensitive Windows PATH conflict) -/

structure EnvEntry where
  name : String
  value : Option String -- `none` = unset
deriving DecidableEq, Repr

def asciiUpper (c : Char) : Char :=
  if 'a' ≤ c ∧ c ≤ 'z' then Char.ofNat (c.toNat - 32) else c

def upperString (s : String) : String :=
  String.ofList (s.toList.map asciiUpper)

def validEnvName (s : String) : Bool :=
  !s.isEmpty && !(s.toList.contains '=') && !(s.toList.contains '\x00')

def hasPathConflict (entries : List EnvEntry) : Bool :=
  let pathKeys := (entries.filter fun e => decide (upperString e.name = "PATH")).map EnvEntry.name
  pathKeys.any fun a => pathKeys.any fun b => decide (a ≠ b)

def envSafe (entries : List EnvEntry) : Bool :=
  entries.all (fun e => validEnvName e.name) && !hasPathConflict entries

/-- Environment list guaranteed valid and free of Windows PATH case conflicts. -/
abbrev SafeEnv := { es : List EnvEntry // envSafe es = true }

def mkSafeEnv (es : List EnvEntry) : Option SafeEnv :=
  if h : envSafe es = true then some ⟨es, h⟩ else none

/-! ### Typestate execution modes -/

/-- Modes allowed over pipes (exact argv or non-login shell). -/
inductive PipeMode where
  | argv (args : List String) (hne : args ≠ [])
  | rcShell (source : String)
  | systemShell (shellPath source : String) (hne : shellPath ≠ "")
deriving DecidableEq

/-- Modes allowed for interactive PTY sessions (shell or login shell). -/
inductive InteractiveMode where
  | rcShell (source : String)
  | systemShell (shellPath source : String) (hne : shellPath ≠ "")
  | loginShell (shellPath : String) (hne : shellPath ≠ "")
deriving DecidableEq

/-- Typestate admitted execution specification: illegal combinations cannot
be constructed. -/
inductive ExecSpec (b : TermBounds) where
  | interactive  (mode : InteractiveMode) (pty : TermGeometry b) (cwd : Option String) (env : SafeEnv)
  | attachedPipe (mode : PipeMode) (cwd : Option String) (env : SafeEnv)
  | managed      (mode : PipeMode) (scheduled : Bool) (cwd : Option String) (env : SafeEnv)
deriving DecidableEq

def ExecSpec.leaseKind {b : TermBounds} : ExecSpec b → Lease.Kind
  | .interactive .. => .attached
  | .attachedPipe .. => .attached
  | .managed _ false .. => .managed
  | .managed _ true .. => .scheduled

def ExecSpec.hasPty {b : TermBounds} : ExecSpec b → Bool
  | .interactive .. => true
  | .attachedPipe .. => false
  | .managed .. => false

/-! ### Theorems (immediate by typestate construction) -/

theorem pty_only_attached {b : TermBounds} (spec : ExecSpec b)
    (h : spec.hasPty = true) : spec.leaseKind = .attached := by
  cases spec <;> simp [ExecSpec.hasPty, ExecSpec.leaseKind] at h ⊢

theorem managed_never_pty {b : TermBounds} (m : PipeMode) (s : Bool)
    (cwd : Option String) (env : SafeEnv) :
    (ExecSpec.managed (b := b) m s cwd env).hasPty = false := rfl

theorem execSpec_env_safe {b : TermBounds} (spec : ExecSpec b) :
    match spec with
    | .interactive _ _ _ e => envSafe e.val = true
    | .attachedPipe _ _ e => envSafe e.val = true
    | .managed _ _ _ e => envSafe e.val = true := by
  cases spec <;> exact ‹SafeEnv›.property

end Rc.Process
