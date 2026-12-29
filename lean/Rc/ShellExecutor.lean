import Rc.FFI
import Rc.Effects
import Rc.ShellParser
import Rc.EnvPolicy
/-!
# Portable-shell executor: pure AST → Effect planning
`planCommand` maps a `ShellParser.Command` to `(EvalState × List Effect × Nat)`
over an abstract `HostOracle` (functions-as-data, shim-supplied), never lexing
or re-splitting: expansion yields strings encoded as-is into spawn plans
(`planBytes`; `no_relex`, `planExternal_spawn_decodes`). Simplified semantics:
- No field splitting. Top-level `glob` cross-products `globExpand` (unmatched
  literal); glob in double quotes literal; substitution = oracle bytes as a
  literal string. No `$VAR` parser part yet, so assignments mutate but are not
  consulted in expansion (TODO `$VAR`).
- `cd`/`export`/`unset`/assignment-only mutate state via `EnvPolicy.applyEnv`
  (`Except` → exit 1; `export` w/o `=` no-op, TODO export-existing);
  `echo`/`true`/`false`/`exit` deterministic, spawn nothing (`exit` records
  code only, TODO shim stop; `echo` output is shim-side, no output effect).
- External: lookup failure → 127/no spawn; success → one spawn
  `(path :: args) ++ redirectMarkers`, planned exit 0 (not runtime exit).
  Prefix assignments budget-counted only (TODO shim child-env).
- Redirects: no filesystem `Effect`; markers in spawn plan, shim opens files.
  Parser `2>` unsupported (TODO), so `stderr` markers unreachable today.
- Pipeline: one shared group (`pipeline_one_group`), exit = last stage (no
  pipefail). Chain L-to-R: `&&` iff 0, `||` iff ≠0, `;` always; skipped steps
  keep state/exit. Over-budget → exit 1, no effects (`budget_no_spawn`).
  TODO proofs: byte-efficient codec roundtrip (codec here is unary).
-/
namespace Rc.ShellExecutor
open ShellParser
/-- Host services as functions-as-data (supplied by the shim; not axioms). -/
structure HostOracle where
  expandSubstitution : String → List UInt8
  globExpand : String → List String
  lookupExecutable : String → Option String
/-- Expansion budgets, checked before any dispatch in `planCommandCore`. -/
structure Budget where
  maxWords : Nat
  maxBytes : Nat
deriving DecidableEq, Repr
/-- Planner state; invariant: `lastExit` is the last planned exit code. -/
structure EvalState where
  assignments : EnvPolicy.Env
  cwd : String
  lastExit : Nat
deriving DecidableEq, Repr
/-! ## Argv codec: unary length-prefixed, total decoder -/
def encodeNat (n : Nat) : List UInt8 := List.replicate n 1 ++ [0]
def decodeNat : List UInt8 → Nat × List UInt8
  | [] => (0, [])
  | b :: rest => if b = 0 then (0, rest) else ((decodeNat rest).1 + 1, (decodeNat rest).2)
theorem decodeNat_encodeNat_append (n : Nat) (rest : List UInt8) : decodeNat (encodeNat n ++ rest) = (n, rest) := by
  induction n generalizing rest with
  | zero => simp [encodeNat, decodeNat]
  | succ n ih =>
    have e : encodeNat (n + 1) ++ rest = 1 :: (encodeNat n ++ rest) := by simp [encodeNat, List.replicate_succ]
    rw [e]; simp [decodeNat, ih]
def encodeString (s : String) : List UInt8 :=
  encodeNat s.toList.length ++ s.toList.flatMap (fun c => encodeNat c.toNat)
def decodeChars : Nat → List UInt8 → List Char × List UInt8
  | 0, rest => ([], rest)
  | n + 1, bs => let r := decodeNat bs; let r2 := decodeChars n r.2; (Char.ofNat r.1 :: r2.1, r2.2)
def decodeStringOf (bs : List UInt8) : String × List UInt8 :=
  let r := decodeNat bs; let r2 := decodeChars r.1 r.2; (String.ofList r2.1, r2.2)
def decodeStrings : Nat → List UInt8 → List String × List UInt8
  | 0, rest => ([], rest)
  | n + 1, bs => let r := decodeStringOf bs; let r2 := decodeStrings n r.2; (r.1 :: r2.1, r2.2)
theorem decodeChars_encode (cs : List Char) (rest : List UInt8) :
    decodeChars cs.length (cs.flatMap (fun c => encodeNat c.toNat) ++ rest) = (cs, rest) := by
  induction cs generalizing rest with
  | nil => simp [decodeChars]
  | cons c cs ih => simp [List.append_assoc, decodeChars, decodeNat_encodeNat_append, ih]
theorem decodeStringOf_encodeString (s : String) (rest : List UInt8) : decodeStringOf (encodeString s ++ rest) = (s, rest) := by
  simp [decodeStringOf, encodeString, List.append_assoc, decodeNat_encodeNat_append, decodeChars_encode]
theorem decodeStrings_encode (xs : List String) (rest : List UInt8) : decodeStrings xs.length (xs.flatMap encodeString ++ rest) = (xs, rest) := by
  induction xs generalizing rest with
  | nil => simp [decodeStrings]
  | cons x xs ih => simp [List.append_assoc, decodeStrings, decodeStringOf_encodeString, ih]
/-- Encode argv: element count, then per-string char count and unary codes. -/
def encodeArgv (xs : List String) : List UInt8 := encodeNat xs.length ++ xs.flatMap encodeString
/-- Total decoder; truncated input yields what was recoverable. -/
def decodeArgv (bs : List UInt8) : List String := (decodeStrings (decodeNat bs).1 (decodeNat bs).2).1
theorem decode_encode_argv (xs : List String) : decodeArgv (encodeArgv xs) = xs := by
  simpa [decodeArgv, encodeArgv, decodeNat_encodeNat_append] using congrArg Prod.fst (decodeStrings_encode xs [])
/-- Spawn plan bytes: expanded argv ++ redirect markers, length-prefixed. -/
def planBytes (argv markers : List String) : ByteArray := ⟨(encodeArgv (argv ++ markers)).toArray⟩
def decodePlan (b : ByteArray) : List String := decodeArgv b.data.toList
/-- **No re-lexing:** spawn plan bytes decode to exactly the expanded list. -/
theorem no_relex (argv markers : List String) : decodePlan (planBytes argv markers) = argv ++ markers := by
  simp [decodePlan, planBytes, decode_encode_argv]
/-! ## Word expansion (no re-lexing, no field splitting) -/
def bytesToString (bs : List UInt8) : String := String.ofList (bs.map (fun b => Char.ofNat b.toNat))
mutual
/-- One part, concatenating. Nested glob = literal; substitution = the
oracle's bytes as a literal string (never reparsed). -/
def expandPartConcat (oracle : HostOracle) : WordPart → String
  | .literal t => t
  | .singleQuoted t => t
  | .doubleQuoted parts => expandPartsConcat oracle parts
  | .substitution src => bytesToString (oracle.expandSubstitution src)
  | .glob pat => pat
def expandPartsConcat (oracle : HostOracle) : List WordPart → String
  | [] => ""
  | p :: ps => expandPartConcat oracle p ++ expandPartsConcat oracle ps
end
theorem expand_substitution_literal (oracle : HostOracle) (src : String) :
    expandPartConcat oracle (.substitution src) = bytesToString (oracle.expandSubstitution src) := rfl
/-- One word: cross-product over top-level globs; `_st` unused (no `$VAR`). -/
def expandWord (oracle : HostOracle) (_st : EvalState) (w : Word) : List String :=
  w.foldl (fun acc part => match part with
    | .glob pat =>
      let ms := if (oracle.globExpand pat).isEmpty then [pat] else oracle.globExpand pat
      acc.flatMap (fun pre => ms.map (fun m => pre ++ m))
    | _ => acc.map (fun pre => pre ++ expandPartConcat oracle part)) [""]
def expandWordToString (oracle : HostOracle) (st : EvalState) (w : Word) : String :=
  String.intercalate " " (expandWord oracle st w)
def expandedWords (oracle : HostOracle) (st : EvalState) (cmd : Command) : List String :=
  cmd.words.flatMap (expandWord oracle st)
/-- Redirects as markers for the shim (no filesystem `Effect` constructor). -/
def streamTag : RedirectStream → String
  | .stdout => "stdout" | .stderr => "stderr" | .stdin => "stdin"
def redirectMarker (r : Redirect) (target : String) : String :=
  streamTag r.stream ++ (if r.append then ">>" else ">") ++ target
def expandedRedirectMarkers (oracle : HostOracle) (st : EvalState) (cmd : Command) : List String :=
  cmd.redirects.map (fun r => redirectMarker r (expandWordToString oracle st r.target))
def expandedAssignmentValues (oracle : HostOracle) (st : EvalState) (cmd : Command) : List String :=
  cmd.assignments.map (fun a => expandWordToString oracle st a.2)
def allExpanded (oracle : HostOracle) (st : EvalState) (cmd : Command) : List String :=
  expandedWords oracle st cmd ++ expandedRedirectMarkers oracle st cmd ++ expandedAssignmentValues oracle st cmd
def expandedSize (xs : List String) : Nat := xs.foldl (fun acc s => acc + s.toList.length + 1) 0
/-! ## Builtins and external dispatch (exit travels in `lastExit`) -/
def applyEntries (st : EvalState) (entries : List EnvPolicy.EnvEntry) : EvalState × List Effect :=
  match EnvPolicy.applyEnv st.assignments entries with
  | .ok env => ({ st with assignments := env, lastExit := 0 }, [])
  | .error _ => ({ st with lastExit := 1 }, [])
theorem applyEntries_effects (st : EvalState) (entries : List EnvPolicy.EnvEntry) : (applyEntries st entries).2 = [] := by unfold applyEntries; split <;> rfl
def planCd (st : EvalState) (args : List String) : EvalState × List Effect :=
  match args with
  | [dir] => ({ st with cwd := dir, lastExit := 0 }, [])
  | _ => ({ st with lastExit := 1 }, [])
theorem planCd_effects (st : EvalState) (args : List String) : (planCd st args).2 = [] := by unfold planCd; split <;> rfl
def splitEqAux : List Char → List Char → Option (String × String)
  | [], _ => none
  | '=' :: rest, acc => some (String.ofList acc.reverse, String.ofList rest)
  | c :: rest, acc => splitEqAux rest (c :: acc)
def splitEq (s : String) : Option (String × String) := splitEqAux s.toList []
def exportEntry (s : String) : Option EnvPolicy.EnvEntry := (splitEq s).map (fun p => ⟨p.1, some p.2⟩)
def planExport (st : EvalState) (args : List String) : EvalState × List Effect :=
  applyEntries st (args.filterMap exportEntry)
def planUnset (st : EvalState) (args : List String) : EvalState × List Effect :=
  applyEntries st (args.map (fun n => ⟨n, none⟩))
theorem planExport_effects (st : EvalState) (args : List String) : (planExport st args).2 = [] := applyEntries_effects _ _
theorem planUnset_effects (st : EvalState) (args : List String) : (planUnset st args).2 = [] := applyEntries_effects _ _
def parseExit (s : String) : Nat :=
  s.toList.foldl (fun acc c => if 48 ≤ c.toNat ∧ c.toNat ≤ 57 then acc * 10 + (c.toNat - 48) else acc) 0
def planExit (st : EvalState) (args : List String) : EvalState × List Effect :=
  match args with
  | [] => (st, [])
  | a :: _ => ({ st with lastExit := parseExit a }, [])
theorem planExit_effects (st : EvalState) (args : List String) : (planExit st args).2 = [] := by unfold planExit; split <;> rfl
/-- External: unknown executable → 127; else one spawn in `group`. -/
def planExternal (oracle : HostOracle) (group : String) (st : EvalState)
    (name : String) (args markers : List String) : EvalState × List Effect :=
  match oracle.lookupExecutable name with
  | none => ({ st with lastExit := 127 }, [])
  | some path => ({ st with lastExit := 0 }, [Effect.spawn group (planBytes (path :: args) markers)])
theorem planExternal_spawn_group {oracle : HostOracle} {group : String} {st : EvalState} {name : String}
    {args markers : List String} {g : String} {plan : ByteArray}
    (h : Effect.spawn g plan ∈ (planExternal oracle group st name args markers).2) : g = group := by
  cases hl : oracle.lookupExecutable name with
  | none => simp [planExternal, hl] at h
  | some path => simp [planExternal, hl] at h; exact h.1
/-- Spawn plan decodes to resolved path ++ expanded args ++ markers. -/
theorem planExternal_spawn_decodes {oracle : HostOracle} {group : String} {st : EvalState} {name : String}
    {args markers : List String} {path : String} (h : oracle.lookupExecutable name = some path) :
    ∃ plan, Effect.spawn group plan ∈ (planExternal oracle group st name args markers).2 ∧ decodePlan plan = (path :: args) ++ markers := by
  refine ⟨planBytes (path :: args) markers, ?_, no_relex _ _⟩
  simp [planExternal, h]
/-- Dispatch on expanded name; builtins spawn nothing, `echo` drops its args
(output is shim-side; no output `Effect` exists). -/
def planNamed (oracle : HostOracle) (group : String) (st : EvalState)
    (name : String) (args markers : List String) : EvalState × List Effect :=
  if name = "cd" then planCd st args
  else if name = "export" then planExport st args
  else if name = "unset" then planUnset st args
  else if name = "echo" then ({ st with lastExit := 0 }, [])
  else if name = "true" then ({ st with lastExit := 0 }, [])
  else if name = "false" then ({ st with lastExit := 1 }, [])
  else if name = "exit" then planExit st args
  else planExternal oracle group st name args markers
theorem planNamed_spawn_group {oracle : HostOracle} {group : String} {st : EvalState} {name : String}
    {args markers : List String} {g : String} {plan : ByteArray}
    (h : Effect.spawn g plan ∈ (planNamed oracle group st name args markers).2) : g = group := by
  by_cases hcd : name = "cd"
  · subst hcd; simp [planNamed, planCd_effects] at h
  · by_cases hexp : name = "export"
    · subst hexp; simp [planNamed, planExport_effects] at h
    · by_cases hunset : name = "unset"
      · subst hunset; simp [planNamed, planUnset_effects] at h
      · by_cases hecho : name = "echo"
        · subst hecho; simp [planNamed] at h
        · by_cases htrue : name = "true"
          · subst htrue; simp [planNamed] at h
          · by_cases hfalse : name = "false"
            · subst hfalse; simp [planNamed] at h
            · by_cases hexit : name = "exit"
              · subst hexit; simp [planNamed, planExit_effects] at h
              · have heff : (planNamed oracle group st name args markers).2 =
                    (planExternal oracle group st name args markers).2 := by
                  simp [planNamed, hcd, hexp, hunset, hecho, htrue, hfalse, hexit]
                rw [heff] at h; exact planExternal_spawn_group h
/-- Assignment-only command (no words): assignments mutate the state env. -/
def planAssignmentOnly (oracle : HostOracle) (st : EvalState) (cmd : Command) : EvalState × List Effect :=
  applyEntries st (cmd.assignments.map (fun a => (⟨a.1, some (expandWordToString oracle st a.2)⟩ : EnvPolicy.EnvEntry)))
theorem planAssignmentOnly_effects (oracle : HostOracle) (st : EvalState) (cmd : Command) : (planAssignmentOnly oracle st cmd).2 = [] := applyEntries_effects _ _
/-! ## Command, pipeline, chain planning -/
/-- Core: `(state, effects)`; exit code is `state.lastExit` by construction. -/
def planCommandCore (oracle : HostOracle) (budget : Budget) (group : String)
    (st : EvalState) (cmd : Command) : EvalState × List Effect :=
  if budget.maxWords < (allExpanded oracle st cmd).length ∨ budget.maxBytes < expandedSize (allExpanded oracle st cmd) then
    ({ st with lastExit := 1 }, [])
  else match expandedWords oracle st cmd with
    | [] => planAssignmentOnly oracle st cmd
    | name :: args => planNamed oracle group st name args (expandedRedirectMarkers oracle st cmd)
/-- Plan one command: `(newState, effects, exit)`, `exit = newState.lastExit`. -/
def planCommand (oracle : HostOracle) (budget : Budget) (group : String)
    (st : EvalState) (cmd : Command) : EvalState × List Effect × Nat :=
  let r := planCommandCore oracle budget group st cmd; (r.1, r.2, r.1.lastExit)
theorem planCommand_lastExit (oracle : HostOracle) (budget : Budget) (group : String) (st : EvalState) (cmd : Command) :
    (planCommand oracle budget group st cmd).1.lastExit = (planCommand oracle budget group st cmd).2.2 := rfl
/-- **Budget:** over `maxWords`/`maxBytes` → no effects, exit 1. -/
theorem budget_no_spawn {oracle : HostOracle} {budget : Budget} {group : String} {st : EvalState} {cmd : Command}
    (h : budget.maxWords < (allExpanded oracle st cmd).length ∨ budget.maxBytes < expandedSize (allExpanded oracle st cmd)) :
    (planCommand oracle budget group st cmd).2.1 = [] ∧ (planCommand oracle budget group st cmd).2.2 = 1 := by
  simp [planCommand, planCommandCore, h]
theorem planCommand_spawn_group {oracle : HostOracle} {budget : Budget} {group : String} {st : EvalState} {cmd : Command} {g : String} {plan : ByteArray}
    (h : Effect.spawn g plan ∈ (planCommand oracle budget group st cmd).2.1) : g = group := by
  have hc : Effect.spawn g plan ∈ (planCommandCore oracle budget group st cmd).2 := h
  unfold planCommandCore at hc; split at hc
  · simp at hc
  · split at hc
    · simp [planAssignmentOnly_effects] at hc
    · exact planNamed_spawn_group hc
/-- Pipeline: stages thread state, all sharing the one caller `group` id. -/
def planPipeline (oracle : HostOracle) (budget : Budget) (group : String) :
    EvalState → Pipeline → EvalState × List Effect × Nat
  | st, [] => (st, [], st.lastExit)
  | st, cmd :: rest =>
    let r1 := planCommand oracle budget group st cmd
    let r2 := planPipeline oracle budget group r1.1 rest
    (r2.1, r1.2.1 ++ r2.2.1, r2.2.2)
theorem planPipeline_lastExit (oracle : HostOracle) (budget : Budget) (group : String) (st : EvalState) (pipe : Pipeline) :
    (planPipeline oracle budget group st pipe).1.lastExit = (planPipeline oracle budget group st pipe).2.2 := by
  induction pipe generalizing st with
  | nil => rfl
  | cons cmd rest ih => simp only [planPipeline]; exact ih _
/-- **Pipeline:** every spawn effect carries exactly the shared group id. -/
theorem pipeline_one_group {oracle : HostOracle} {budget : Budget} {group : String}
    {st : EvalState} {pipe : Pipeline} {g : String} {plan : ByteArray}
    (h : Effect.spawn g plan ∈ (planPipeline oracle budget group st pipe).2.1) : g = group := by
  induction pipe generalizing st with
  | nil => simp [planPipeline] at h
  | cons cmd rest ih =>
    simp only [planPipeline] at h
    rcases List.mem_append.mp h with h1 | h2
    · exact planCommand_spawn_group h1
    · exact ih h2
/-- Chain gate from the previous step's `lastExit`. -/
def shouldRun : ChainOp → Nat → Bool
  | .afterNone, _ => true
  | .and, last => last == 0
  | .or, last => !(last == 0)
/-- Chain steps L-to-R; skipped steps keep state and exit untouched. -/
def planScript (oracle : HostOracle) (budget : Budget) (group : String) :
    EvalState → List ChainStep → EvalState × List Effect × Nat
  | st, [] => (st, [], st.lastExit)
  | st, step :: rest =>
    if shouldRun step.op st.lastExit then
      let r1 := planPipeline oracle budget group st step.pipe
      let r2 := planScript oracle budget group r1.1 rest
      (r2.1, r1.2.1 ++ r2.2.1, r2.2.2)
    else planScript oracle budget group st rest
/-- **Chain:** a lone `&&` step after failure is skipped, state untouched. -/
theorem and_skips_on_failure {oracle : HostOracle} {budget : Budget} {group : String} {st : EvalState} {pipe : Pipeline}
    (h : st.lastExit ≠ 0) : planScript oracle budget group st [⟨pipe, ChainOp.and⟩] = (st, [], st.lastExit) := by
  have hrun : shouldRun ChainOp.and st.lastExit = false := by
    cases hlast : st.lastExit with
    | zero => exact absurd hlast h
    | succ n => rfl
  simp [planScript, hrun]
theorem semi_always_runs {oracle : HostOracle} {budget : Budget} {group : String} {st : EvalState} {pipe : Pipeline} :
    planScript oracle budget group st [⟨pipe, ChainOp.afterNone⟩] = planPipeline oracle budget group st pipe := by
  have hpipe := planPipeline_lastExit oracle budget group st pipe
  simp [planScript, shouldRun, hpipe]
end Rc.ShellExecutor
