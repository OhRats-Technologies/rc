import Rc.ShellParser
import Rc.ShellLexerComplete

/-!
Checked shell parsing: `parseScript` flushes unterminated word-internal
quotes/substitutions leniently (proved counterexamples in
`Rc.ShellLexerComplete`). `parseChecked` gates its result with the strict
`Rc.ShellLexerComplete.balancedWords` checker, so every accepted script is balanced by
construction. The executor/composition layer must use `parseChecked`,
never bare `parseScript`.
-/

namespace Rc.ShellChecked

open Rc.ShellParser

/-- Parse, then reject unless every word token is balanced. The error
constructor reused for unbalanced words is `unterminatedSubstitution`
(closest existing case; see `Rc.ShellLexerComplete` counterexamples). -/
def parseChecked (toks : List Token) : Except ParseError Script :=
  match parseScript toks with
  | .error e => .error e
  | .ok s => if Rc.ShellLexerComplete.balancedWords toks then .ok s else .error .unterminatedSubstitution

theorem parseChecked_ok_balanced {toks : List Token} {s : Script}
    (h : parseChecked toks = .ok s) :
    Rc.ShellLexerComplete.balancedWords toks = true ∧ parseScript toks = .ok s := by
  unfold parseChecked at h
  cases hs : parseScript toks with
  | error e => rw [hs] at h; exact absurd h (by simp)
  | ok s' =>
    rw [hs] at h
    by_cases hb : Rc.ShellLexerComplete.balancedWords toks = true
    · simp [hb] at h
      refine ⟨hb, ?_⟩
      simp [hs, h]
    · simp [hb] at h

theorem parseChecked_of_balanced {toks : List Token}
    (hb : Rc.ShellLexerComplete.balancedWords toks = true) :
    parseChecked toks = parseScript toks := by
  unfold parseChecked
  cases hs : parseScript toks with
  | error e => rfl
  | ok s => simp [hs, hb]

theorem parseChecked_rejects_unbalanced_quote :
    parseChecked [Token.word "'echo"] = .error .unterminatedSubstitution := by
  have h1 := Rc.ShellLexerComplete.parseScript_ok_unbalanced_quote.1
  have h2 := Rc.ShellLexerComplete.parseScript_ok_unbalanced_quote.2
  unfold parseChecked
  rw [h1]
  simp [h2]

theorem parseChecked_rejects_unbalanced_subst :
    parseChecked [Token.word "$(echo"] = .error .unterminatedSubstitution := by
  have h1 := Rc.ShellLexerComplete.parseScript_ok_unbalanced_subst_word.1
  have h2 := Rc.ShellLexerComplete.parseScript_ok_unbalanced_subst_word.2
  unfold parseChecked
  rw [h1]
  simp [h2]

end Rc.ShellChecked
