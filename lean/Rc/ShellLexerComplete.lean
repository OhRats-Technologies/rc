import Rc.ShellParser

/-!
Lexer completeness + balance characterization for `Rc.ShellParser` (its TODOs).
`ShellParser.tokenize` has no fuel-exhausted result constructor: fuel `0` just
truncates, so completeness is equality with fuel-free-interface `tokenizeFree`
(bound `inp.length` internally): `tokenize_complete` for any `fuel ≥ inp.length`,
plus the `fuel = length` case. Proof: structural `scanWordFree` agrees with
`scanWordAux` at sufficient fuel; length-bounded `tokenizeFreeAux` agrees with
`tokenizeAux` at equal fuel and is stable across fuels `≥ inp.length`.
Balance: `balancedWords` is the strict checker (token parens nested, word
quotes/`$(...)` balanced) the parser should enforce. It does not: word-internal
unterminated quotes/substitutions flush leniently in `flushWordParts`
(counterexamples below); token-level `$(` is rejected via parser `inSubst`.
Other ShellParser TODOs (round-trip semantics beyond `echo hi`, substitution
source fidelity/spans) are unchanged.
-/
namespace Rc.ShellLexerComplete
open ShellParser
/-- Fuel-free word scan: same branches as `scanWordAux`, structural on chars. -/
def scanWordFree : Option Char → List Char → String → String × List Char
  | _, [], acc => (acc, [])
  | some q, c :: rest, acc =>
      if c == q then scanWordFree none rest (acc.push c)
      else scanWordFree (some q) rest (acc.push c)
  | none, c :: rest, acc =>
      if isWordDelimiter c then (acc, c :: rest)
      else if c == '\'' || c == '"' then scanWordFree (some c) rest (acc.push c)
      else if c == '$' then match rest with | '(' :: _ => (acc, c :: rest) | _ => scanWordFree none rest (acc.push c)
      else if c == '&' then match rest with | '&' :: _ => (acc, c :: rest) | _ => scanWordFree none rest (acc.push c)
      else scanWordFree none rest (acc.push c)
/-- Length-bounded clone of `tokenizeAux` with `scanWordFree` scans. The bound
is structural; `tokenizeFree` below supplies `inp.length`, no external fuel. -/
def tokenizeFreeAux : Nat → List Bool → List Char → List Token
  | 0, _, _ => []
  | _, _, [] => []
  | fuel + 1, stack, c :: rest =>
      if isSpaceChar c then tokenizeFreeAux fuel stack rest
      else if c == '|' then match rest with | '|' :: r2 => Token.or :: tokenizeFreeAux fuel stack r2 | _ => Token.pipe :: tokenizeFreeAux fuel stack rest
      else if c == '&' then match rest with | '&' :: r2 => Token.and :: tokenizeFreeAux fuel stack r2 | _ => Token.word "&" :: tokenizeFreeAux fuel stack rest
      else if c == ';' then Token.semi :: tokenizeFreeAux fuel stack rest
      else if c == '>' then match rest with | '>' :: r2 => Token.gtgt :: tokenizeFreeAux fuel stack r2 | _ => Token.gt :: tokenizeFreeAux fuel stack rest
      else if c == '<' then match rest with | '<' :: r2 => Token.heredocStart :: tokenizeFreeAux fuel stack r2 | _ => Token.lt :: tokenizeFreeAux fuel stack rest
      else if c == '$' then
        match rest with
        | '(' :: r2 => Token.dollarParenOpen :: tokenizeFreeAux fuel (true :: stack) r2
        | _ => let (w, r') := scanWordFree none (c :: rest) ""; Token.word w :: tokenizeFreeAux fuel stack r'
      else if c == '(' then Token.lparen :: tokenizeFreeAux fuel (false :: stack) rest
      else if c == ')' then
        match stack with | true :: r => Token.dollarParenClose :: tokenizeFreeAux fuel r rest | false :: r => Token.rparen :: tokenizeFreeAux fuel r rest | [] => Token.rparen :: tokenizeFreeAux fuel stack rest
      else let (w, r') := scanWordFree none (c :: rest) ""; Token.word w :: tokenizeFreeAux fuel stack r'
theorem scanWordFree_remainder_length_le : ∀ (q : Option Char) (cs : List Char) (acc : String),
    (scanWordFree q cs acc).2.length ≤ cs.length := by
  intro q cs
  induction cs generalizing q with
  | nil => intro acc; simp [scanWordFree]
  | cons c rest ih =>
    intro acc
    cases q with
    | none =>
      simp only [scanWordFree]
      split
      · simp
      · split
        · exact Nat.le_succ_of_le (ih _ _)
        · split
          · split
            · simp
            · exact Nat.le_succ_of_le (ih _ _)
          · split
            · split
              · simp
              · exact Nat.le_succ_of_le (ih _ _)
            · exact Nat.le_succ_of_le (ih _ _)
    | some q =>
      simp only [scanWordFree]
      split
      · exact Nat.le_succ_of_le (ih _ _)
      · exact Nat.le_succ_of_le (ih _ _)
theorem scanWordFree_none_cons_length_le_rest {c : Char} {rest : List Char} (acc : String)
    (hdel : isWordDelimiter c = false)
    (hdollar : ¬ (c = '$' ∧ ∃ r, rest = '(' :: r))
    (hamp : ¬ (c = '&' ∧ ∃ r, rest = '&' :: r)) :
    (scanWordFree none (c :: rest) acc).2.length ≤ rest.length := by
  simp only [scanWordFree]
  split
  · exfalso; simp_all
  · split
    · exact scanWordFree_remainder_length_le _ _ _
    · split
      · split
        · exact absurd ⟨by simp_all, ⟨_, rfl⟩⟩ hdollar
        · exact scanWordFree_remainder_length_le _ _ _
      · split
        · split
          · exact absurd ⟨by simp_all, ⟨_, rfl⟩⟩ hamp
          · exact scanWordFree_remainder_length_le _ _ _
        · exact scanWordFree_remainder_length_le _ _ _
theorem scanWordAux_eq_scanWordFree : ∀ (f : Nat) (q : Option Char) (cs : List Char) (acc : String),
    cs.length ≤ f → scanWordAux f q cs acc = scanWordFree q cs acc := by
  intro f q cs
  induction cs generalizing f q with
  | nil => intro acc _; cases f <;> simp [scanWordAux, scanWordFree]
  | cons c rest ih =>
    intro acc h
    cases f with
    | zero => simp only [List.length_cons] at h; omega
    | succ f =>
      have hr : rest.length ≤ f := by simp only [List.length_cons] at h; omega
      cases q with
      | none =>
        simp only [scanWordAux, scanWordFree]
        split
        · rfl
        · split
          · exact ih f _ _ hr
          · split
            · split
              · rfl
              · split
                · exfalso; simp_all
                · exact ih f _ _ hr
            · split
              · split
                · rfl
                · split
                  · exfalso; simp_all
                  · exact ih f _ _ hr
              · exact ih f _ _ hr
      | some qq =>
        simp only [scanWordAux, scanWordFree]
        split <;> exact ih f _ _ hr
theorem tokenizeAux_eq_tokenizeFreeAux : ∀ (fuel : Nat) (stack : List Bool) (inp : List Char),
    inp.length ≤ fuel → tokenizeAux fuel stack inp = tokenizeFreeAux fuel stack inp := by
  intro fuel
  induction fuel with
  | zero =>
    intro stack inp h
    cases inp with
    | nil => rfl
    | cons c rest => simp only [List.length_cons] at h; omega
  | succ fuel ih =>
    intro stack inp h
    cases inp with
    | nil => simp [tokenizeAux, tokenizeFreeAux]
    | cons c rest =>
      have hrest : rest.length ≤ fuel := by simp only [List.length_cons] at h; omega
      have hscan : scanWordAux (fuel + 1) none (c :: rest) "" = scanWordFree none (c :: rest) "" :=
        scanWordAux_eq_scanWordFree _ _ _ _ h
      simp only [tokenizeAux, tokenizeFreeAux, hscan]
      (try split) <;> (try split) <;> (try split) <;> (try split) <;> (try split) <;> (try split) <;> (try split) <;> (try split) <;> (try split) <;> (try split) <;> (try split) <;> (try split) <;> (try split) <;> (try split) <;> (try split)
      all_goals
        solve
        | simp_all
        | exact ih _ _ hrest
        | (congr 1
           apply ih
           solve
           | omega
           | (simp only [List.length_cons] at hrest; omega)
           | (refine Nat.le_trans (scanWordFree_none_cons_length_le_rest (c := c) "" ?_ ?_ ?_) hrest <;> simp_all [isWordDelimiter, isSpaceChar]))
        | (simp_all
           congr 1
           apply ih
           solve
           | omega
           | (simp only [List.length_cons] at hrest; omega)
           | (refine Nat.le_trans (scanWordFree_none_cons_length_le_rest (c := c) "" ?_ ?_ ?_) hrest <;> simp_all [isWordDelimiter, isSpaceChar]))
theorem tokenizeFreeAux_stable : ∀ (fuel fuel' : Nat) (stack : List Bool) (inp : List Char),
    inp.length ≤ fuel → inp.length ≤ fuel' →
    tokenizeFreeAux fuel stack inp = tokenizeFreeAux fuel' stack inp := by
  intro fuel
  induction fuel with
  | zero =>
    intro fuel' stack inp h _
    cases inp with
    | nil => cases fuel' <;> simp [tokenizeFreeAux]
    | cons c rest => simp only [List.length_cons] at h; omega
  | succ fuel ih =>
    intro fuel' stack inp hf hg
    cases fuel' with
    | zero =>
      cases inp with
      | nil => simp [tokenizeFreeAux]
      | cons c rest => simp only [List.length_cons] at hg; omega
    | succ fuel' =>
      cases inp with
      | nil => simp [tokenizeFreeAux]
      | cons c rest =>
        have hf' : rest.length ≤ fuel := by simp only [List.length_cons] at hf; omega
        have hg' : rest.length ≤ fuel' := by simp only [List.length_cons] at hg; omega
        simp only [tokenizeFreeAux]
        (try split) <;> (try split) <;> (try split) <;> (try split) <;> (try split) <;> (try split) <;> (try split) <;> (try split) <;> (try split) <;> (try split) <;> (try split) <;> (try split) <;> (try split) <;> (try split) <;> (try split)
        all_goals
          solve
          | simp_all
          | exact ih _ _ _ hf' hg'
          | (congr 1
             apply ih
             all_goals
               solve
               | omega
               | assumption
               | (simp only [List.length_cons] at hf' hg'; omega)
               | (refine Nat.le_trans (scanWordFree_none_cons_length_le_rest (c := c) "" ?_ ?_ ?_) ?_ <;>
                    solve
                    | assumption
                    | simp_all [isWordDelimiter, isSpaceChar]))
          | (simp_all
             congr 1
             apply ih
             all_goals
               solve
               | omega
               | assumption
               | (simp only [List.length_cons] at hf' hg'; omega)
               | (refine Nat.le_trans (scanWordFree_none_cons_length_le_rest (c := c) "" ?_ ?_ ?_) ?_ <;>
                    solve
                    | assumption
                    | simp_all [isWordDelimiter, isSpaceChar]))
/-- Fuel-free-interface lexer: no caller fuel; bound is `inp.length`. -/
def tokenizeFree (inp : List Char) : List Token := tokenizeFreeAux inp.length [] inp
theorem tokenize_complete : ∀ (fuel : Nat) (inp : List Char), inp.length ≤ fuel →
    tokenize fuel inp = tokenizeFree inp := by
  intro fuel inp h
  unfold tokenize tokenizeFree
  exact (tokenizeAux_eq_tokenizeFreeAux fuel [] inp h).trans
    (tokenizeFreeAux_stable fuel inp.length [] inp h (by omega))
theorem tokenize_length_complete : ∀ inp : List Char, tokenize inp.length inp = tokenizeFree inp :=
  fun inp => tokenize_complete _ inp (by omega)
theorem tokenize_eq_of_fuel_ge : ∀ (fuel fuel' : Nat) (inp : List Char),
    inp.length ≤ fuel → inp.length ≤ fuel' → tokenize fuel inp = tokenize fuel' inp := by
  intro fuel fuel' inp hf hf'
  rw [tokenize_complete fuel inp hf, tokenize_complete fuel' inp hf']
/-- One checker step: state `(quote, `$(` depth, prevWasDollar, stillOk)`. -/
def wordBalanceStep (st : Option Char × Nat × Bool × Bool) (c : Char) : Option Char × Nat × Bool × Bool :=
  match st with
  | (some q, d, _, ok) => (if c == q then none else some q, d, false, ok)
  | (none, d, true, ok) =>
      if c == '(' then (none, d + 1, false, ok)
      else if c == '\'' || c == '"' then (some c, d, false, ok)
      else if c == ')' then (none, if d == 0 then d else d - 1, false, ok && !(d == 0))
      else if c == '$' then (none, d, true, ok)
      else (none, d, false, ok)
  | (none, d, false, ok) =>
      if c == '\'' || c == '"' then (some c, d, false, ok)
      else if c == ')' then (none, if d == 0 then d else d - 1, false, ok && !(d == 0))
      else if c == '$' then (none, d, true, ok)
      else (none, d, false, ok)
/-- Balanced iff fold ends unquoted, at depth 0, never poisoned by a stray `)`.
Inside a quote only the closing quote matters (no nested-subst tracking). -/
def wordBalanced (text : String) : Bool :=
  match text.toList.foldl wordBalanceStep (none, 0, false, true) with
  | (none, 0, _, true) => true
  | _ => false
def tokenParenStep : Option (List Bool) → Token → Option (List Bool)
  | none, _ => none
  | some stack, .dollarParenOpen => some (true :: stack)
  | some stack, .lparen => some (false :: stack)
  | some (true :: stack), .dollarParenClose => some stack
  | some (false :: stack), .rparen => some stack
  | some _, .dollarParenClose => none
  | some _, .rparen => none
  | some stack, _ => some stack
/-- Strict checker the parser should enforce: token parens properly nested and
every word token's quotes/`$(...)` balanced. The current parser does NOT. -/
def balancedWords (toks : List Token) : Bool :=
  (match toks.foldl tokenParenStep (some []) with | some [] => true | _ => false) &&
  toks.all (fun t => match t with | .word w => wordBalanced w | _ => true)
theorem parseScript_ok_unbalanced_quote :
    parseScript [Token.word "'echo"] = .ok { steps := [{ pipe := [{ words := [[WordPart.singleQuoted "echo"]], redirects := [], assignments := [] }], op := ChainOp.afterNone }] } ∧ balancedWords [Token.word "'echo"] = false := ⟨rfl, rfl⟩
theorem parseScript_ok_unbalanced_subst_word :
    parseScript [Token.word "$(echo"] = .ok { steps := [{ pipe := [{ words := [[WordPart.substitution "echo"]], redirects := [], assignments := [] }], op := ChainOp.afterNone }] } ∧ balancedWords [Token.word "$(echo"] = false := ⟨rfl, rfl⟩
/-- Token-level `$(` IS rejected (parser `inSubst` + `finishWord`); only
word-internal quotes/substitutions flush leniently via `flushWordParts`. -/
theorem parseScript_rejects_unterminated_token_subst :
    parseScript [Token.dollarParenOpen] = .error .unterminatedSubstitution ∧ balancedWords [Token.dollarParenOpen] = false := ⟨rfl, rfl⟩
theorem echo_hi_tokenize : tokenize "echo hi".toList.length "echo hi".toList =
    [Token.word "echo", Token.word "hi"] := rfl
/-- Lexer→parser round-trip at `fuel = length`: one command, words echo/hi. -/
theorem echo_hi_roundtrip :
    parseScript (tokenize "echo hi".toList.length "echo hi".toList) = .ok { steps := [{ pipe := [{ words := [[WordPart.literal "echo"], [WordPart.literal "hi"]], redirects := [], assignments := [] }], op := ChainOp.afterNone }] } := rfl
end Rc.ShellLexerComplete
