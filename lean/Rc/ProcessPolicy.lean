import Rc.Effects
import Rc.EnvPolicy
/-!
# Process admission policy
Pure port of `components/process-policy/policy/policy.go` (execute scope,
channel/mode coherence, terminal validation, environment validation, shell
resolution), with Go bugs fixed, not copied:
- Terminal dimensions outside `2..500` are **rejected** (`terminalOutOfRange`),
  never clamped — Go `NormalizeTerminal`/`ValidTerminalDimension` also rejects,
  so admitted ("normalized") geometry equals the request's. No TERM-name field
  exists in this simplified type, so Go's blank-TERM defaulting has no analogue.
- `loginShell` without a terminal is rejected (`loginRequiresPTY`); Go silently
  admitted a login shell over pipes.
- Signals parse by exact uppercase name only (`INT`/`TERM`/`KILL`); anything
  else is `none` (rejected), never a default-to-TERM.
- Payloads (argv elements, shell source) are opaque `String`s: emptiness/NUL/
  grammar belong to the parser/shim layer. `hasCwd` is carried through (the
  shim resolves it). `shellPath` is the caller's *resolution decision* (the
  `RC_SHELL`/system-shell lookup happens outside this pure core; `none` =
  unresolved). Only `systemShell`/`loginShell` need it; portable `rcShell`
  never touches a system shell.
Mode mapping to `Rc.ShellParser.ExecMode`, constructor-for-constructor (this
module keeps its own local `Mode` per the swarm import contract):
`argv args ↔ ExecMode.argv args`; `rcShell source ↔ ExecMode.rcShell script`
(source text pre-parse; the parser yields the `Script`);
`systemShell source ↔ ExecMode.systemShell source`; `loginShell ↔ ExecMode.loginShell`.
Coherence gates, in `validateStart` check order (first failure wins). `Channel`
collapses Go's control/mcp/ssh/schedule, so `nonInteractive` spans managed
(MCP/SSH) and scheduled runs and cannot be pinned to one lifetime; binding an
interactive session to an attached lease is `Rc.ExecutionLease`'s job.

| gate | condition | rejection |
|---|---|---|
| authority | `principalCanExecute = false` | `notAuthorized` |
| geometry | some terminal dimension outside `2..500` | `terminalOutOfRange` |
| PTY | `terminal.isSome ∧ lifetime ≠ attached` | `ptyRequiresAttached` |
| interactive argv | `channel = interactive ∧ mode = argv _` | `interactiveRequiresShell` |
| login PTY | `mode = loginShell ∧ terminal.isNone` | `loginRequiresPTY` |
| environment | `¬EnvPolicy.windowsSafe env` (via `envSafeB`) | `envInvalid` |
| shell resolution | `needsShell mode ∧ shellPath.isNone` | `noShell` |

`authorizeAccess` (holder coherence for a started process; execute scope is
`validateStart`'s first gate, composition applies both):
attached + `holder = some caller` → ok; attached + otherwise → `staleWriter`;
managed/scheduled → ok (no single attached writer exists to match).
TODO unification/proofs: split `Channel` into control/mcp/ssh/schedule to
recover Go `ValidateChannel`'s exact table; TERM-name field with Go defaulting;
specific-rejection (precedence) lemmas beyond the Ok-implications proved here.
-/
namespace Rc.ProcessPolicy
/-- Execution mode (opaque payloads; mapping in module docstring). -/
inductive Mode where
  | argv (args : List String) | rcShell (source : String)
  | systemShell (source : String) | loginShell
deriving DecidableEq, Repr
/-- Lease class: attached (browser/CLI), managed (MCP/SSH), scheduled. -/
inductive Lifetime where
  | attached | managed | scheduled
deriving DecidableEq, Repr
/-- Admission channel, collapsed from Go's control/mcp/ssh/schedule. -/
inductive Channel where
  | interactive | nonInteractive
deriving DecidableEq, Repr
/-- Start request. `terminal = some (cols, rows)` requests a PTY. -/
structure StartRequest where
  mode : Mode
  lifetime : Lifetime
  channel : Channel
  terminal : Option (Nat × Nat)
  hasCwd : Bool
  env : List Rc.EnvPolicy.EnvEntry
  principalCanExecute : Bool
deriving DecidableEq, Repr
/-- Admitted start: the request plus the shell-resolution decision.
`terminal` is normalized = unchanged (out-of-range is rejected). -/
structure ValidatedStart extends StartRequest where
  shellPath : Option String
deriving DecidableEq, Repr
/-- Admission/access rejections. -/
inductive Reject where
  | notAuthorized | terminalOutOfRange | ptyRequiresAttached
  | interactiveRequiresShell | loginRequiresPTY | envInvalid
  | noShell | staleWriter
deriving DecidableEq, Repr
/-- One terminal dimension in `2..500` (Go `ValidTerminalDimension`). -/
def validDimension (n : Nat) : Bool := decide (2 ≤ n ∧ n ≤ 500)
/-- `none`, or both dimensions in range. -/
def terminalInRange : Option (Nat × Nat) → Bool
  | none => true
  | some (cols, rows) => validDimension cols && validDimension rows
/-- Any shell mode (`rcShell`/`systemShell`/`loginShell`), not argv. -/
def isShellMode : Mode → Bool
  | .argv _ => false
  | _ => true
/-- True for `loginShell` only. -/
def isLogin : Mode → Bool
  | .loginShell => true
  | _ => false
/-- Needs a resolved native shell binary: `systemShell`/`loginShell` only. -/
def needsShell : Mode → Bool
  | .systemShell _ => true
  | .loginShell => true
  | _ => false
/-- Computable `Rc.EnvPolicy.windowsSafe`: all names valid, no PATH conflict. -/
def envSafeB (entries : List Rc.EnvPolicy.EnvEntry) : Bool :=
  entries.all (fun e => Rc.EnvPolicy.validNameB e.name) &&
    !(Rc.EnvPolicy.hasPathConflict entries)
theorem envSafeB_iff_windowsSafe {entries : List Rc.EnvPolicy.EnvEntry} :
    envSafeB entries = true ↔ Rc.EnvPolicy.windowsSafe entries := by
  simp [envSafeB, Rc.EnvPolicy.windowsSafe, Rc.EnvPolicy.validName_iff,
    List.all_eq_true]
/-- PTY requested on a non-attached lifetime (MCP/scheduled PTY). -/
def ptyOnNonAttached (r : StartRequest) : Bool :=
  r.terminal.isSome && decide (r.lifetime ≠ Lifetime.attached)
/-- Interactive channel driven by exact argv (a shell mode is required). -/
def interactiveArgv (r : StartRequest) : Bool :=
  decide (r.channel = Channel.interactive) && !(isShellMode r.mode)
/-- Login shell requested without a PTY (the silent pipe downgrade). -/
def loginWithoutPty (r : StartRequest) : Bool :=
  isLogin r.mode && r.terminal.isNone
/-- A shell mode whose resolved shell binary is missing. -/
def missingShell (shellPath : Option String) (r : StartRequest) : Bool :=
  needsShell r.mode && shellPath.isNone
/-- Admit a start request; checks in module-docstring table order. -/
def validateStart (shellPath : Option String) (r : StartRequest) :
    Except Reject ValidatedStart :=
  if r.principalCanExecute = false then .error Reject.notAuthorized
  else if terminalInRange r.terminal = false then .error Reject.terminalOutOfRange
  else if ptyOnNonAttached r = true then .error Reject.ptyRequiresAttached
  else if interactiveArgv r = true then .error Reject.interactiveRequiresShell
  else if loginWithoutPty r = true then .error Reject.loginRequiresPTY
  else if envSafeB r.env = false then .error Reject.envInvalid
  else if missingShell shellPath r = true then .error Reject.noShell
  else .ok { toStartRequest := r, shellPath := shellPath }
/-- **No spawn without execute authority:** admitted ⇒ principal can execute. -/
theorem no_spawn_without_canExecute {shellPath : Option String}
    {r : StartRequest} {v : ValidatedStart}
    (h : validateStart shellPath r = .ok v) : r.principalCanExecute = true := by
  by_cases h1 : r.principalCanExecute = false
  · simp [validateStart, h1] at h
  · simpa using h1
/-- **PTY only on attached:** admitted PTY request ⇒ `lifetime = attached`. -/
theorem pty_only_attached {shellPath : Option String} {r : StartRequest}
    {v : ValidatedStart} (h : validateStart shellPath r = .ok v)
    (hterm : r.terminal.isSome = true) : r.lifetime = Lifetime.attached := by
  by_cases hlt : r.lifetime = Lifetime.attached
  · exact hlt
  · exfalso
    by_cases h1 : r.principalCanExecute = false
    · simp [validateStart, h1] at h
    · by_cases h2 : terminalInRange r.terminal = false
      · simp [validateStart, h1, h2] at h
      · have h3 : ptyOnNonAttached r = true := by simp [ptyOnNonAttached, hterm, hlt]
        simp [validateStart, h1, h2, h3] at h
/-- **Interactive requires a shell mode:** interactive argv is never admitted. -/
theorem interactive_argv_rejected {shellPath : Option String} {r : StartRequest}
    (h : interactiveArgv r = true) :
    ∀ v : ValidatedStart, validateStart shellPath r ≠ .ok v := by
  intro v hv
  by_cases h1 : r.principalCanExecute = false
  · simp [validateStart, h1] at hv
  · by_cases h2 : terminalInRange r.terminal = false
    · simp [validateStart, h1, h2] at hv
    · by_cases h3 : ptyOnNonAttached r = true
      · simp [validateStart, h1, h2, h3] at hv
      · simp [validateStart, h1, h2, h3, h] at hv
/-- **Login requires a PTY:** admitted `loginShell` ⇒ terminal present. -/
theorem login_requires_pty {shellPath : Option String} {r : StartRequest}
    {v : ValidatedStart} (h : validateStart shellPath r = .ok v)
    (hmode : r.mode = Mode.loginShell) :
    ∃ cols rows : Nat, r.terminal = some (cols, rows) := by
  cases ht : r.terminal with
  | none =>
    exfalso
    by_cases h1 : r.principalCanExecute = false
    · simp [validateStart, h1] at h
    · by_cases h2 : terminalInRange r.terminal = false
      · simp [validateStart, h1, h2] at h
      · by_cases h3 : ptyOnNonAttached r = true
        · simp [validateStart, h1, h2, h3] at h
        · by_cases h4 : interactiveArgv r = true
          · simp [validateStart, h1, h2, h3, h4] at h
          · simp [validateStart, h1, h3, h4, loginWithoutPty, isLogin, hmode, ht, terminalInRange] at h
  | some p =>
    obtain ⟨cols, rows⟩ := p
    exact ⟨cols, rows, rfl⟩
/-- **Validated env is safe:** admitted env satisfies `windowsSafe`. -/
theorem validated_env_safe {shellPath : Option String} {r : StartRequest}
    {v : ValidatedStart} (h : validateStart shellPath r = .ok v) :
    Rc.EnvPolicy.windowsSafe v.env := by
  by_cases h1 : r.principalCanExecute = false
  · simp [validateStart, h1] at h
  · by_cases h2 : terminalInRange r.terminal = false
    · simp [validateStart, h1, h2] at h
    · by_cases h3 : ptyOnNonAttached r = true
      · simp [validateStart, h1, h2, h3] at h
      · by_cases h4 : interactiveArgv r = true
        · simp [validateStart, h1, h2, h3, h4] at h
        · by_cases h5 : loginWithoutPty r = true
          · simp [validateStart, h1, h2, h3, h4, h5] at h
          · by_cases h6 : envSafeB r.env = false
            · simp [validateStart, h1, h2, h3, h4, h5, h6] at h
            · by_cases h7 : missingShell shellPath r = true
              · simp [validateStart, h1, h2, h3, h4, h5, h6, h7] at h
              · have henv : envSafeB r.env = true := by simpa using h6
                simp [validateStart, h1, h2, h3, h4, h5, h6, h7] at h
                rw [← h]
                exact envSafeB_iff_windowsSafe.mp henv
/-- Parse a signal name. Exact uppercase only; anything else is `none`. -/
def parseSignal (s : String) : Option Rc.Signal :=
  if s = "INT" then some Rc.Signal.int
  else if s = "TERM" then some Rc.Signal.term
  else if s = "KILL" then some Rc.Signal.kill
  else none
/-- Authorize a signal name: parsed signal, or `none` (reject). -/
def authorizeSignal (s : String) : Option Rc.Signal := parseSignal s
theorem parseSignal_int : parseSignal "INT" = some Rc.Signal.int := by simp [parseSignal]
theorem parseSignal_term : parseSignal "TERM" = some Rc.Signal.term := by simp [parseSignal]
theorem parseSignal_kill : parseSignal "KILL" = some Rc.Signal.kill := by simp [parseSignal]
/-- **Unknown signals rejected:** accepted ⇒ `s ∈ ["INT","TERM","KILL"]`. -/
theorem unknown_signal_rejected {s : String} {sig : Rc.Signal}
    (h : parseSignal s = some sig) : s ∈ ["INT", "TERM", "KILL"] := by
  by_cases h1 : s = "INT"
  · simp [h1]
  · by_cases h2 : s = "TERM"
    · simp [h2]
    · by_cases h3 : s = "KILL"
      · simp [h3]
      · simp [parseSignal, h1, h2, h3] at h
theorem authorizeSignal_unknown_rejected {s : String} {sig : Rc.Signal}
    (h : authorizeSignal s = some sig) : s ∈ ["INT", "TERM", "KILL"] :=
  unknown_signal_rejected h
/-- Lowercase names are rejected (exact uppercase only). -/
theorem authorizeSignal_lowercase_rejected : authorizeSignal "term" = none := by
  simp [authorizeSignal, parseSignal]
/-- Holder check for a started process (module-docstring access table). -/
def authorizeAccess (lifetime : Lifetime) (holder : Option String)
    (caller : String) : Except Reject Unit :=
  match lifetime with
  | .attached => if holder = some caller then .ok () else .error Reject.staleWriter
  | .managed => .ok ()
  | .scheduled => .ok ()
theorem authorizeAccess_attached_holder {caller : String} :
    authorizeAccess Lifetime.attached (some caller) caller = .ok () := by
  simp [authorizeAccess]
theorem authorizeAccess_attached_stale {holder : Option String} {caller : String}
    (h : holder ≠ some caller) :
    authorizeAccess Lifetime.attached holder caller = .error Reject.staleWriter := by
  simp [authorizeAccess, h]
theorem authorizeAccess_managed_ok {holder : Option String} {caller : String} :
    authorizeAccess Lifetime.managed holder caller = .ok () := rfl
theorem authorizeAccess_scheduled_ok {holder : Option String} {caller : String} :
    authorizeAccess Lifetime.scheduled holder caller = .ok () := rfl
end Rc.ProcessPolicy
