import Rc.FFI
import Rc.Effects

/-!
# POSIX shell quoting for system-shell string building

Policy: direct `argv` execution is preferred and quoting is **never**
applied in argv mode (pass the raw argument list). Quoting is legitimate
only when a system-shell *source string* must be built from structured
parts, and then only whole words are quoted (`buildShellCommand` quotes
each argument whole and joins with single spaces). Never quote whole shell
source, operators, or already-quoted text (that would double-quote). This
module is a quoter/unquoter pair for that construction; it is not the
portable RC Shell parser and makes no claim that RC Shell equals a system
shell.

Quoting: wrap the word in single quotes; each embedded `'` becomes the
four-character sequence `'\''` (close quote, escaped quote, reopen quote).
Inside single quotes every other character — including `$`, `` ` ``, `\`,
and whitespace — is literal, so `unquote (quote s) = some s` for **all** `s`.

Unquoting (`lexWords` / `shellUnquoteWord`): a single-word, no-expansion
lexing subset, implemented as one `List.foldl` step machine so the
roundtrip proof is a plain induction. States are unquoted / single /
double, plus escape states for the character after a backslash.

- Unquoted: `\` makes the next character literal; `'...'` / `"..."` enter
  quoted states; unquoted whitespace separates words (`lexWords`); a bare
  `$` rejects (`none`) — no expansion in the quoter contract.
- Single: everything literal until the closing `'`.
- Double: a bare `$` rejects; `\` keeps its special meaning only before
  `$`, `` ` ``, `"`, `\`, newline (yielding that character literally,
  except backslash-newline is a line continuation and yields nothing);
  before any other character the backslash itself is literal.
- Unterminated quote or trailing backslash at end of input: `none`.

Known subset limits (deliberate): glob/tilde/parameter/command expansion
is not performed (`$` outside single quotes is rejected rather than expanded);
a bare backtick outside single quotes is treated literally rather than
rejected (the quoter never emits one outside single quotes); operators
(`|`, `;`, `>`, ...) are ordinary word characters here — this lexer splits
words, it does not parse shell grammar.

TODO proofs:
- `quote_no_unescaped_single`: positional invariant that every `'` in
  `shellQuote s` is a delimiter or part of a `'\''` escape. Replaced this
  round by `unquote_quote_roundtrip` + `quote_length_ge`.
- Lexer completeness: `lexWords` accepts exactly the expansion-free words.
-/
namespace Rc.ShellQuote

/-! ### Lexer state machine (one `foldl` step per character) -/

inductive LexMode where
  | unquoted | single | double | escapeUnquoted | escapeDouble
deriving DecidableEq, Repr

structure LexerState where
  mode : LexMode
  accRev : List Char
  doneRev : List String
  inWord : Bool
  error : Bool
deriving Repr

def isSeparator (c : Char) : Bool :=
  c == ' ' || c == '\t' || c == '\n' || c == '\r'

/-- In double quotes `\` is special only before these characters. -/
def isDoubleEscapeSpecial (c : Char) : Bool :=
  c == '$' || c == '`' || c == '"' || c == '\\' || c == '\n'

/-- One lexer step. `error` is sticky: a rejected `$` (unquoted or in
double quotes) makes `lexFinish` return `none` regardless of the rest. -/
def lexStep (st : LexerState) (c : Char) : LexerState :=
  match st.mode with
  | .single =>
      if c == '\'' then { st with mode := .unquoted }
      else { st with accRev := c :: st.accRev, inWord := true }
  | .double =>
      if c == '"' then { st with mode := .unquoted }
      else if c == '$' then { st with error := true }
      else if c == '\\' then { st with mode := .escapeDouble, inWord := true }
      else { st with accRev := c :: st.accRev, inWord := true }
  | .escapeUnquoted =>
      { st with mode := .unquoted, accRev := c :: st.accRev, inWord := true }
  | .escapeDouble =>
      if isDoubleEscapeSpecial c then
        if c == '\n' then { st with mode := .double }
        else { st with mode := .double, accRev := c :: st.accRev, inWord := true }
      else { st with mode := .double, accRev := c :: '\\' :: st.accRev, inWord := true }
  | .unquoted =>
      if isSeparator c then
        if st.inWord then
          { st with mode := .unquoted, accRev := List.nil, doneRev := String.ofList st.accRev.reverse :: st.doneRev, inWord := false }
        else { st with mode := .unquoted, accRev := List.nil }
      else if c == '\'' then { st with mode := .single, inWord := true }
      else if c == '"' then { st with mode := .double, inWord := true }
      else if c == '$' then { st with error := true }
      else if c == '\\' then { st with mode := .escapeUnquoted, inWord := true }
      else { st with accRev := c :: st.accRev, inWord := true }

/-- Accept iff no sticky error and the final mode is unquoted (any other
mode means an unterminated quote or a trailing backslash). -/
def lexFinish (st : LexerState) : Option (List String) :=
  if st.error then none
  else match st.mode with
    | .unquoted =>
        some (st.doneRev.reverse ++
          (if st.inWord then [String.ofList st.accRev.reverse] else []))
    | _ => none

def initialLexer (done : List String) : LexerState :=
  ⟨.unquoted, [], done, false, false⟩

def lexFrom (st : LexerState) (cs : List Char) : Option (List String) :=
  lexFinish (cs.foldl lexStep st)

/-- Split a shell source string into words under the subset above. -/
def lexWords (s : String) : Option (List String) :=
  lexFrom (initialLexer []) s.toList

/-- Lex exactly one word; `none` unless the input is a single shell word. -/
def shellUnquoteWord (s : String) : Option String :=
  match lexWords s with
  | some [w] => some w
  | _ => none

/-! ### Quoting -/

/-- Body encoding of one character inside single quotes: `'` becomes
`' \ ' '` (close, escaped quote, reopen); everything else is literal. -/
def quoteBodyChar (c : Char) : List Char :=
  if c == '\'' then ['\'', '\\', '\'', '\''] else [c]

def quoteWordChars (cs : List Char) : List Char :=
  '\'' :: (cs.flatMap quoteBodyChar ++ ['\''])

/-- Quote one whole word for inclusion in a system-shell source string.
Never use in argv mode; never apply to already-quoted text. -/
def shellQuote (s : String) : String :=
  String.ofList (quoteWordChars s.toList)

/-! ### Building a system-shell command string from structured words -/

def buildShellCommandCharsGo : Bool → List String → List Char
  | _, [] => []
  | first, s :: ss =>
      (if first then [] else [' ']) ++ quoteWordChars s.toList ++
        buildShellCommandCharsGo false ss

def buildShellCommandChars (args : List String) : List Char :=
  buildShellCommandCharsGo true args

/-- Join whole-word-quoted arguments with single spaces. This is the only
legitimate quoting site: structured parts in, system-shell source out. -/
def buildShellCommand (args : List String) : String :=
  String.ofList (buildShellCommandChars args)

/-! ### Core proof: lexing a quoted body in single-quote state

Processing the encoded body of `cs` starting inside single quotes pushes
exactly `cs` (reversed accumulator) and returns to single-quote state.
Induction on `cs`, generalizing the accumulator; the `'\''` encoding is a
four-step closed computation (close, escape-introduce, escaped quote,
reopen). -/

theorem foldl_quoteBody_single (cs : List Char) (acc : List Char) (done : List String) :
    (cs.flatMap quoteBodyChar).foldl lexStep ⟨.single, acc, done, true, false⟩
      = ⟨.single, cs.reverse ++ acc, done, true, false⟩ := by
  induction cs generalizing acc with
  | nil => simp
  | cons c cs ih =>
      have hhead : (quoteBodyChar c).foldl lexStep ⟨.single, acc, done, true, false⟩
          = ⟨.single, c :: acc, done, true, false⟩ := by
        by_cases hb : (c == '\'')
        · have hc : c = '\'' := by simpa using hb
          subst hc
          simp [quoteBodyChar, lexStep, isSeparator]
        · simp [quoteBodyChar, lexStep, hb]
      simp only [List.flatMap_cons, List.foldl_append, hhead, ih]
      simp [List.reverse_cons, List.append_assoc]

theorem foldl_quoteWordChars (cs : List Char) (done : List String) :
    (quoteWordChars cs).foldl lexStep (initialLexer done)
      = ⟨.unquoted, cs.reverse, done, true, false⟩ := by
  have hopen : lexStep (initialLexer done) '\''
      = ⟨.single, [], done, true, false⟩ := by
    simp [initialLexer, lexStep, isSeparator]
  unfold quoteWordChars
  simp only [List.foldl_cons]
  rw [hopen, List.foldl_append, foldl_quoteBody_single]
  simp [lexStep]

theorem lexStep_space_initial (done : List String) :
    lexStep (initialLexer done) ' ' = initialLexer done := by
  simp [initialLexer, lexStep, isSeparator]

theorem lexStep_space_word (cs : List Char) (done : List String) :
    lexStep ⟨.unquoted, cs.reverse, done, true, false⟩ ' '
      = initialLexer (String.ofList cs :: done) := by
  simp [lexStep, isSeparator, initialLexer]

/-! ### Multi-word roundtrip, generalizing the finished-words accumulator -/

theorem lexFinish_foldl_buildGo (args : List String) (first : Bool) (done : List String) :
    lexFinish ((buildShellCommandCharsGo first args).foldl lexStep (initialLexer done))
      = some (done.reverse ++ args) := by
  induction args generalizing first done with
  | nil => simp [buildShellCommandCharsGo, initialLexer, lexFinish]
  | cons s ss ih =>
      have hprefix : ((if first then [] else [' ']) ++ quoteWordChars s.toList).foldl
            lexStep (initialLexer done)
          = ⟨.unquoted, s.toList.reverse, done, true, false⟩ := by
        cases first <;> simp [lexStep_space_initial, foldl_quoteWordChars]
      cases ss with
      | nil =>
          have hchars : buildShellCommandCharsGo first [s]
              = (if first then [] else [' ']) ++ quoteWordChars s.toList := by
            simp [buildShellCommandCharsGo]
          rw [hchars, hprefix]
          simp [lexFinish]
      | cons t ss =>
          have hfold : (buildShellCommandCharsGo first (s :: t :: ss)).foldl
                lexStep (initialLexer done)
              = (buildShellCommandCharsGo true (t :: ss)).foldl
                lexStep (initialLexer (s :: done)) := by
            have h1 : buildShellCommandCharsGo first (s :: t :: ss)
                = ((if first then [] else [' ']) ++ quoteWordChars s.toList) ++
                    (' ' :: buildShellCommandCharsGo true (t :: ss)) := by
              simp [buildShellCommandCharsGo, List.append_assoc]
            rw [h1, List.foldl_append, hprefix, List.foldl_cons, lexStep_space_word]
            simp
          rw [hfold, ih]
          simp [List.reverse_cons, List.append_assoc]

theorem buildCommand_words_roundtrip (args : List String) :
    lexWords (buildShellCommand args) = some args := by
  have h := lexFinish_foldl_buildGo args true []
  simpa [lexWords, lexFrom, buildShellCommand, buildShellCommandChars] using h

theorem lexWords_shellQuote (s : String) :
    lexWords (shellQuote s) = some [s] := by
  have h := buildCommand_words_roundtrip [s]
  have heq : buildShellCommand [s] = shellQuote s := by
    simp [buildShellCommand, shellQuote, buildShellCommandChars, buildShellCommandCharsGo]
  rwa [heq] at h

/-- Core roundtrip for **all** strings, including `$`, backslashes,
quotes, and whitespace: `$` is safe because quoting puts it in single
quotes, where the lexer takes everything literally. -/
theorem unquote_quote_roundtrip (s : String) :
    shellUnquoteWord (shellQuote s) = some s := by
  simp [shellUnquoteWord, lexWords_shellQuote]

/-! ### Length -/

theorem quoteBodyChar_length_ge (c : Char) : 1 ≤ (quoteBodyChar c).length := by
  unfold quoteBodyChar
  split <;> simp

theorem flatMap_quoteBodyChar_length_ge (cs : List Char) :
    cs.length ≤ (cs.flatMap quoteBodyChar).length := by
  induction cs with
  | nil => simp
  | cons c cs ih =>
      have h := quoteBodyChar_length_ge c
      simp only [List.flatMap_cons, List.length_append, List.length_cons]
      omega

theorem quote_length_ge (s : String) :
    s.toList.length + 2 ≤ (shellQuote s).toList.length := by
  have h := flatMap_quoteBodyChar_length_ge s.toList
  simp [shellQuote, quoteWordChars, List.length_append] at h ⊢
  omega

/-! ### Worked examples (checked by computation) -/

theorem quote_empty : shellQuote "" = "''" := by decide
theorem quote_space : shellQuote "a b" = "'a b'" := by decide
theorem quote_single_quote : shellQuote "a'b" = "'a'\\''b'" := by decide
theorem unquote_single_quote : shellUnquoteWord "'a'\\''b'" = some "a'b" := by decide
theorem unquote_unterminated : shellUnquoteWord "'unterminated" = none := by decide
theorem unquote_dollar_in_single : shellUnquoteWord "'$HOME'" = some "$HOME" := by decide
theorem unquote_dollar_unquoted_rejected : shellUnquoteWord "$HOME" = none := by decide
theorem unquote_dollar_in_double_rejected : shellUnquoteWord "\"$HOME\"" = none := by decide
theorem unquote_escaped_dollar_in_double : shellUnquoteWord "\"\\$\"" = some "$" := by decide
theorem unquote_escaped_space_unquoted : shellUnquoteWord "a\\ b" = some "a b" := by decide
theorem unquote_double_backslash_nonspecial :
    shellUnquoteWord "\"a\\nb\"" = some "a\\nb" := by decide
theorem lexWords_two_words : lexWords "'a b' 'c'" = some ["a b", "c"] := by decide
theorem build_two_words : buildShellCommand ["a b", "c"] = "'a b' 'c'" := by decide

end Rc.ShellQuote
