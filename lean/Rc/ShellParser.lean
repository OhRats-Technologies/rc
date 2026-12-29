import Rc.FFI
import Rc.Effects

/-!
Portable RC Shell parser (greenfield). `ExecMode` has four distinct
constructors and `SpawnPlan` has no shell-spawn constructor: RC Shell
plans only per-command argv/builtin spawns, never a system shell.
Simplifications: lexer keeps quote chars in `word` tokens (parser strips
them); `$(...)` lexes as tokens, source rebuilt with normalized spacing
(adjacency around `$(...)` lost; TODO spans); no escapes/subshells/`+=`;
unterminated quotes/substitutions flush leniently (TODO `ParseError`).
Heredocs are rejected, never parsed as redirects.
TODO proofs: lexer completeness at `fuel = input.length`; round-trip
lexer→parser semantics; substitution source fidelity. -/
namespace Rc.ShellParser

inductive WordPart where
  | literal (text : String) | singleQuoted (text : String) | doubleQuoted (parts : List WordPart)
  | substitution (source : String) | glob (pattern : String)
deriving Repr
abbrev Word := List WordPart
inductive RedirectStream where
  | stdout | stderr | stdin
deriving DecidableEq, Repr
structure Redirect where
  stream : RedirectStream
  append : Bool
  target : Word
deriving Repr
structure Command where
  words : List Word
  redirects : List Redirect
  assignments : List (String × Word)
deriving Repr
abbrev Pipeline := List Command
inductive ChainOp where
  | afterNone | and | or
deriving DecidableEq, Repr
structure ChainStep where
  pipe : Pipeline
  op : ChainOp
deriving Repr
structure Script where
  steps : List ChainStep
deriving Repr
/-- Four distinct modes; `rcShell` is never `systemShell`. -/
inductive ExecMode where
  | argv (args : List String) | rcShell (script : Script)
  | systemShell (source : String) | loginShell
deriving Repr
/-- Spawn plans: argv/builtin per-command spawns only, no shell spawn. -/
inductive SpawnPlan where
  | argvSpawns (commands : List Command) | builtinSpawns (commands : List Command)
deriving Repr
inductive SpawnKind where
  | argvSpawns | builtinSpawns
deriving DecidableEq, Repr
def SpawnKindOf : SpawnPlan → SpawnKind | .argvSpawns _ => .argvSpawns | .builtinSpawns _ => .builtinSpawns
def planRcShell (script : Script) : SpawnPlan := .argvSpawns (script.steps.flatMap fun step => step.pipe)
inductive Token where
  | word (text : String) | pipe | and | or | semi | gt | gtgt | lt
  | dollarParenOpen | dollarParenClose | lparen | rparen | heredocStart
deriving DecidableEq, Repr
inductive ParseError where
  | unsupportedHeredoc | unexpectedToken | unexpectedEnd
  | missingRedirectTarget | unterminatedSubstitution | emptyCommand
deriving DecidableEq, Repr

-- Lexer: fuel-recursive, total. Quote chars stay in word tokens.
def isSpaceChar (c : Char) : Bool := c == ' ' || c == '\t' || c == '\n' || c == '\r'
def isWordDelimiter (c : Char) : Bool := isSpaceChar c || c == '|' || c == ';' || c == '>' || c == '<' || c == '(' || c == ')'
def scanWordAux : Nat → Option Char → List Char → String → String × List Char
  | 0, _, chars, acc => (acc, chars)
  | _, _, [], acc => (acc, [])
  | fuel + 1, some q, c :: rest, acc =>
      if c == q then scanWordAux fuel none rest (acc.push c) else scanWordAux fuel (some q) rest (acc.push c)
  | fuel + 1, none, c :: rest, acc =>
      if isWordDelimiter c then (acc, c :: rest)
      else if c == '\'' || c == '"' then scanWordAux fuel (some c) rest (acc.push c)
      else if c == '$' then match rest with | '(' :: _ => (acc, c :: rest) | _ => scanWordAux fuel none rest (acc.push c)
      else if c == '&' then match rest with | '&' :: _ => (acc, c :: rest) | _ => scanWordAux fuel none rest (acc.push c)
      else scanWordAux fuel none rest (acc.push c)
/-- Stack (`true` = `$(`) balances parens; `<<` is `heredocStart`. -/
def tokenizeAux : Nat → List Bool → List Char → List Token
  | 0, _, _ => []
  | _, _, [] => []
  | fuel + 1, stack, c :: rest =>
      if isSpaceChar c then tokenizeAux fuel stack rest
      else if c == '|' then match rest with | '|' :: r2 => Token.or :: tokenizeAux fuel stack r2 | _ => Token.pipe :: tokenizeAux fuel stack rest
      else if c == '&' then match rest with | '&' :: r2 => Token.and :: tokenizeAux fuel stack r2 | _ => Token.word "&" :: tokenizeAux fuel stack rest
      else if c == ';' then Token.semi :: tokenizeAux fuel stack rest
      else if c == '>' then match rest with | '>' :: r2 => Token.gtgt :: tokenizeAux fuel stack r2 | _ => Token.gt :: tokenizeAux fuel stack rest
      else if c == '<' then match rest with | '<' :: r2 => Token.heredocStart :: tokenizeAux fuel stack r2 | _ => Token.lt :: tokenizeAux fuel stack rest
      else if c == '$' then
        match rest with
        | '(' :: r2 => Token.dollarParenOpen :: tokenizeAux fuel (true :: stack) r2
        | _ => let (w, r') := scanWordAux (fuel + 1) none (c :: rest) ""; Token.word w :: tokenizeAux fuel stack r'
      else if c == '(' then Token.lparen :: tokenizeAux fuel (false :: stack) rest
      else if c == ')' then
        match stack with | true :: r => Token.dollarParenClose :: tokenizeAux fuel r rest | false :: r => Token.rparen :: tokenizeAux fuel r rest | [] => Token.rparen :: tokenizeAux fuel stack rest
      else let (w, r') := scanWordAux (fuel + 1) none (c :: rest) ""; Token.word w :: tokenizeAux fuel stack r'
def tokenize (fuel : Nat) (input : List Char) : List Token := tokenizeAux fuel [] input
theorem lexer_total : ∀ (fuel : Nat) (input : List Char), ∃ toks : List Token, tokenize fuel input = toks :=
  fun fuel input => ⟨tokenize fuel input, rfl⟩

-- Word parser: fuel pass over chars, stripping quotes (fuel = length+1).
def isGlobChar (c : Char) : Bool := c == '*' || c == '?' || c == '['
def classifyLiteral (text : String) : WordPart := if text.toList.any isGlobChar then .glob text else .literal text
def pushLiteral (parts : List WordPart) (text : String) : List WordPart := if text.isEmpty then parts else classifyLiteral text :: parts
inductive WordScanMode where
  | normal | single | double | substTop | substDouble
deriving Repr
def flushWordParts (mode : WordScanMode) (buf : String) (parts dparts : List WordPart) (sbuf : String) : List WordPart :=
  match mode with
  | .normal => (pushLiteral parts buf).reverse
  | .single => (.singleQuoted buf :: parts).reverse
  | .double => (.doubleQuoted (pushLiteral dparts buf).reverse :: parts).reverse
  | .substTop => (.substitution sbuf :: parts).reverse
  | .substDouble => (.doubleQuoted (.substitution sbuf :: dparts).reverse :: parts).reverse
def parseWordPartsAux : Nat → WordScanMode → Nat → String → List WordPart → List WordPart → String → List Char → List WordPart
  | _, mode, _, buf, parts, dparts, sbuf, [] => flushWordParts mode buf parts dparts sbuf
  | 0, mode, _, buf, parts, dparts, sbuf, _ :: _ => flushWordParts mode buf parts dparts sbuf
  | fuel + 1, mode, depth, buf, parts, dparts, sbuf, c :: rest =>
      match mode, c, rest with
      | .normal, '$', '(' :: r2 => parseWordPartsAux fuel .substTop 1 "" (pushLiteral parts buf) dparts "" r2
      | .normal, '\'', _ => parseWordPartsAux fuel .single depth "" (pushLiteral parts buf) dparts "" rest
      | .normal, '"', _ => parseWordPartsAux fuel .double depth "" (pushLiteral parts buf) [] "" rest
      | .normal, _, _ => parseWordPartsAux fuel .normal depth (buf.push c) parts dparts sbuf rest
      | .single, '\'', _ => parseWordPartsAux fuel .normal depth "" (.singleQuoted buf :: parts) dparts "" rest
      | .single, _, _ => parseWordPartsAux fuel .single depth (buf.push c) parts dparts sbuf rest
      | .double, '$', '(' :: r2 => parseWordPartsAux fuel .substDouble 1 "" parts (pushLiteral dparts buf) "" r2
      | .double, '"', _ => parseWordPartsAux fuel .normal depth "" (.doubleQuoted (pushLiteral dparts buf).reverse :: parts) [] "" rest
      | .double, _, _ => parseWordPartsAux fuel .double depth (buf.push c) parts dparts sbuf rest
      | .substTop, '$', '(' :: r2 => parseWordPartsAux fuel .substTop (depth + 1) buf parts dparts (sbuf ++ "$(") r2
      | .substTop, '(', _ => parseWordPartsAux fuel .substTop (depth + 1) buf parts dparts (sbuf.push '(') rest
      | .substTop, ')', _ => if depth ≤ 1 then parseWordPartsAux fuel .normal 0 "" (.substitution sbuf :: parts) dparts "" rest else parseWordPartsAux fuel .substTop (depth - 1) buf parts dparts (sbuf.push ')') rest
      | .substTop, _, _ => parseWordPartsAux fuel .substTop depth buf parts dparts (sbuf.push c) rest
      | .substDouble, '$', '(' :: r2 => parseWordPartsAux fuel .substDouble (depth + 1) buf parts dparts (sbuf ++ "$(") r2
      | .substDouble, '(', _ => parseWordPartsAux fuel .substDouble (depth + 1) buf parts dparts (sbuf.push '(') rest
      | .substDouble, ')', _ => if depth ≤ 1 then parseWordPartsAux fuel .double 0 "" parts (.substitution sbuf :: dparts) "" rest else parseWordPartsAux fuel .substDouble (depth - 1) buf parts dparts (sbuf.push ')') rest
      | .substDouble, _, _ => parseWordPartsAux fuel .substDouble depth buf parts dparts (sbuf.push c) rest
def parseWordParts (text : String) : Word := parseWordPartsAux (text.toList.length + 1) .normal 0 "" [] [] "" text.toList

-- Assignment prefix NAME=word, checked on raw chars before any quote.
def isAssignNameChar (c : Char) : Bool := c.isAlphanum || c == '_'
def validAssignName : List Char → Bool | [] => false | c :: rest => (c.isAlpha || c == '_') && rest.all isAssignNameChar
def splitAssignAux : List Char → List Char → Option (List Char × List Char)
  | [], _ => none
  | '=' :: rest, acc => if validAssignName acc.reverse then some (acc.reverse, rest) else none
  | c :: rest, acc => if isAssignNameChar c then splitAssignAux rest (c :: acc) else none
def splitAssignment (text : String) : Option (String × String) :=
  match splitAssignAux text.toList [] with | some (name, rhs) => some (String.ofList name, String.ofList rhs) | none => none

-- Token parser: `List.foldl` state machine (structural, total, sticky errors).
structure ParserState where
  steps : List ChainStep
  pipeline : List Command
  words : List Word
  redirects : List Redirect
  assignments : List (String × Word)
  pendingOp : ChainOp
  pendingRedirect : Option (RedirectStream × Bool)
  wordParts : Word
  wordStarted : Bool
  wordAssign : Option String
  wordIsTarget : Bool
  inSubst : Bool
  substDepth : Nat
  substBuf : String
  error : Option ParseError
deriving Repr
def initialState : ParserState :=
  { steps := [], pipeline := [], words := [], redirects := [], assignments := [],
    pendingOp := .afterNone, pendingRedirect := none, wordParts := [],
    wordStarted := false, wordAssign := none, wordIsTarget := false,
    inSubst := false, substDepth := 0, substBuf := "", error := none }
def clearWord (st : ParserState) : ParserState := { st with wordParts := [], wordStarted := false, wordAssign := none, wordIsTarget := false }
def beginWord (st : ParserState) (parts : Word) (assign : Option String) (isTarget : Bool) : ParserState := { st with wordParts := parts, wordStarted := true, wordAssign := assign, wordIsTarget := isTarget }
def currentCommand (st : ParserState) : Command := { words := st.words, redirects := st.redirects, assignments := st.assignments }
def cmdEmpty (st : ParserState) : Bool := st.words.isEmpty && st.redirects.isEmpty && st.assignments.isEmpty
def finishWord (st : ParserState) : ParserState :=
  match st.error with
  | some _ => st
  | none =>
      if st.wordStarted then
        if st.inSubst then { st with error := some .unterminatedSubstitution }
        else if st.wordIsTarget then
          match st.pendingRedirect with
          | some (stream, append) => { clearWord st with redirects := st.redirects ++ [{ stream := stream, append := append, target := st.wordParts }], pendingRedirect := none }
          | none => { st with error := some .missingRedirectTarget }
        else match st.wordAssign with
          | some name => { clearWord st with assignments := st.assignments ++ [(name, st.wordParts)] }
          | none => { clearWord st with words := st.words ++ [st.wordParts] }
      else st
def finishCommand (st : ParserState) : ParserState :=
  match st.error with
  | some _ => st
  | none =>
      let st1 := finishWord st
      match st1.error with
      | some _ => st1
      | none =>
          if st1.pendingRedirect.isSome then { st1 with error := some .missingRedirectTarget }
          else if cmdEmpty st1 then { st1 with error := some .emptyCommand }
          else { st1 with pipeline := st1.pipeline ++ [currentCommand st1], words := [], redirects := [], assignments := [] }
def finishPipeline (st : ParserState) (nextOp : ChainOp) : ParserState :=
  let st1 := finishCommand st
  match st1.error with | some _ => st1 | none => { st1 with steps := st1.steps ++ [{ pipe := st1.pipeline, op := st1.pendingOp }], pipeline := [], pendingOp := nextOp }
def startRedirect (st : ParserState) (stream : RedirectStream) (append : Bool) : ParserState :=
  let st1 := finishWord st
  match st1.error with | some _ => st1 | none => if st1.pendingRedirect.isSome then { st1 with error := some .missingRedirectTarget } else { st1 with pendingRedirect := some (stream, append) }
def appendSubstWord (buf text : String) : String := if buf.isEmpty then text else buf ++ " " ++ text
def stepToken (st : ParserState) (tok : Token) : ParserState :=
  match st.error with
  | some _ => st
  | none =>
      if st.inSubst then
        match tok with
        | .word w => { st with substBuf := appendSubstWord st.substBuf w }
        | .dollarParenOpen => { st with substDepth := st.substDepth + 1, substBuf := st.substBuf ++ "$(" }
        | .lparen => { st with substDepth := st.substDepth + 1, substBuf := st.substBuf ++ "(" }
        | .dollarParenClose => if st.substDepth ≤ 1 then { st with inSubst := false, substDepth := 0, wordParts := st.wordParts ++ [.substitution st.substBuf], substBuf := "" } else { st with substDepth := st.substDepth - 1, substBuf := st.substBuf ++ ")" }
        | .rparen => { st with substDepth := st.substDepth - 1, substBuf := st.substBuf ++ ")" }
        | .pipe => { st with substBuf := st.substBuf ++ "|" }
        | .and => { st with substBuf := st.substBuf ++ "&&" }
        | .or => { st with substBuf := st.substBuf ++ "||" }
        | .semi => { st with substBuf := st.substBuf ++ ";" }
        | .gt => { st with substBuf := st.substBuf ++ ">" }
        | .gtgt => { st with substBuf := st.substBuf ++ ">>" }
        | .lt => { st with substBuf := st.substBuf ++ "<" }
        | .heredocStart => { st with substBuf := st.substBuf ++ "<<" }
      else
        match tok with
        | .word w =>
            let st1 := finishWord st
            if st1.pendingRedirect.isSome then beginWord st1 (parseWordParts w) none true
            else if st1.words.isEmpty then
              match splitAssignment w with
              | some (name, rhs) => beginWord st1 (parseWordParts rhs) (some name) false
              | none => beginWord st1 (parseWordParts w) none false
            else beginWord st1 (parseWordParts w) none false
        | .pipe => finishCommand st
        | .and => finishPipeline st .and
        | .or => finishPipeline st .or
        | .semi => finishPipeline st .afterNone
        | .gt => startRedirect st .stdout false
        | .gtgt => startRedirect st .stdout true
        | .lt => startRedirect st .stdin false
        | .heredocStart => { st with error := some .unsupportedHeredoc }
        | .dollarParenOpen => let st1 := if st.wordStarted then st else beginWord st [] none st.pendingRedirect.isSome; { st1 with inSubst := true, substDepth := 1, substBuf := "" }
        | .dollarParenClose => { st with error := some .unexpectedToken }
        | .lparen => { st with error := some .unexpectedToken }
        | .rparen => { st with error := some .unexpectedToken }
def finalize (st : ParserState) : Except ParseError Script :=
  match st.error with
  | some e => .error e
  | none =>
      let st1 := finishWord st
      match st1.error with
      | some e => .error e
      | none =>
          if st1.pendingRedirect.isSome then .error .missingRedirectTarget
          else if cmdEmpty st1 && st1.pipeline.isEmpty then
            if st1.pendingOp = .afterNone then .ok { steps := st1.steps } else .error .unexpectedEnd
          else if cmdEmpty st1 then .error .unexpectedEnd
          else .ok { steps := st1.steps ++ [{ pipe := st1.pipeline ++ [currentCommand st1], op := st1.pendingOp }] }
def parseScript (toks : List Token) : Except ParseError Script := finalize (toks.foldl stepToken initialState)
theorem parser_total : ∀ toks : List Token, ∃ result : Except ParseError Script, parseScript toks = result :=
  fun toks => ⟨parseScript toks, rfl⟩
theorem spawnPlan_kind_cases (plan : SpawnPlan) : SpawnKindOf plan = .argvSpawns ∨ SpawnKindOf plan = .builtinSpawns := by
  cases plan <;> simp [SpawnKindOf]
/-- No shell kind exists, so "never shells" is this positive disjunction. -/
theorem parse_never_shells : ∀ (script : Script) (plan : SpawnPlan), planRcShell script = plan →
    ∀ kind : SpawnKind, SpawnKindOf plan = kind → kind = .argvSpawns ∨ kind = .builtinSpawns := by
  intro _script plan _hplan kind hkind; have hcases := spawnPlan_kind_cases plan; rw [hkind] at hcases; exact hcases
theorem mode_constructors_disjoint : ∀ (s : Script) (t : String), ExecMode.rcShell s ≠ ExecMode.systemShell t := by intro s t; simp
theorem rcshell_never_system_shell : ∀ (s : Script) (t : String), ExecMode.rcShell s ≠ ExecMode.systemShell t := mode_constructors_disjoint
theorem finalize_foldl_error : ∀ (toks : List Token) (st : ParserState) (e : ParseError),
    st.error = some e → finalize (toks.foldl stepToken st) = .error e := by
  intro toks; induction toks with
  | nil => intro st e h; simp [finalize, h]
  | cons tok toks ih => intro st e h; simp only [List.foldl_cons]; exact ih _ _ (by simp [stepToken, h])
theorem heredoc_rejected : parseScript [Token.heredocStart] = .error .unsupportedHeredoc := by
  unfold parseScript; simp only [List.foldl_cons, List.foldl_nil]; exact finalize_foldl_error [] _ _ rfl
end Rc.ShellParser
