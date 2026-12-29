import Rc.FFI
import Rc.Effects

/-!
# HTML escaping

Port of Go's `html.EscapeString` table, which the server-rendered
pages rely on for hand-built strings. Matched exactly: `&`→`&amp;`,
`<`→`&lt;`, `>`→`&gt;`, `"`→`&#34;`, `'`→`&#39;` (Go uses the numeric
forms for quotes, not `&quot;`/`&apos;`).

Escaping is defined on `List Char` (`l.flatMap escapeChar`) and
`escapeHtml` is a thin `String` wrapper, so safety theorems are list
inductions. `unescapeChars` is likewise defined on `List Char` by
prefix patterns for the five entities, making the round-trip a
single induction. `unescapeHtml` recognizes exactly those five;
unknown or incomplete `&`-sequences are left verbatim (the `&` is
emitted and scanning continues after it).

TODO proofs:
- `escape_no_raw_amp_except_entity` in scanner/index form ("every
  `&` in the output begins one of the five entities at its index")
  is **not** proved; proved instead are raw-char exclusion and the
  round-trip. The index form is omitted, not faked.
- Browser HTML parsing is not modeled; theorems are about char lists.
-/

namespace Rc.HtmlEscape

/-- The five characters Go's `html.EscapeString` replaces. -/
def isSpecial (c : Char) : Bool :=
  decide (c = '&' ∨ c = '<' ∨ c = '>' ∨ c = '"' ∨ c = '\'')

/-- One character's replacement: the Go entity, or the char itself. -/
def escapeChar (c : Char) : List Char :=
  if c = '&' then ['&', 'a', 'm', 'p', ';']
  else if c = '<' then ['&', 'l', 't', ';']
  else if c = '>' then ['&', 'g', 't', ';']
  else if c = '"' then ['&', '#', '3', '4', ';']
  else if c = '\'' then ['&', '#', '3', '9', ';']
  else [c]

def escapeChars (l : List Char) : List Char := l.flatMap escapeChar

/-- Escape a string, exactly as Go's `html.EscapeString`. -/
def escapeHtml (s : String) : String := String.ofList (escapeChars s.toList)

theorem escapeChar_amp : escapeChar '&' = ['&', 'a', 'm', 'p', ';'] := rfl
theorem escapeChar_lt : escapeChar '<' = ['&', 'l', 't', ';'] := rfl
theorem escapeChar_gt : escapeChar '>' = ['&', 'g', 't', ';'] := rfl
theorem escapeChar_dquote : escapeChar '"' = ['&', '#', '3', '4', ';'] := rfl
theorem escapeChar_squote : escapeChar '\'' = ['&', '#', '3', '9', ';'] := rfl

theorem escapeChar_of_not_special {c : Char} (h : isSpecial c = false) :
    escapeChar c = [c] := by
  simp [isSpecial] at h
  simp [escapeChar, h.1, h.2.1, h.2.2.1, h.2.2.2.1, h.2.2.2.2]

/-- No replaced character emits a raw `<`, `>`, `"` or `'` (entities
contain only `&`, `#`, digits, letters and `;`). -/
theorem escapeChar_not_special {c d : Char}
    (hd : d = '<' ∨ d = '>' ∨ d = '"' ∨ d = '\'') (h : d ∈ escapeChar c) : False := by
  by_cases h1 : c = '&'
  · subst h1; rw [escapeChar_amp] at h; rcases hd with rfl | rfl | rfl | rfl <;> simp at h
  by_cases h2 : c = '<'
  · subst h2; rw [escapeChar_lt] at h; rcases hd with rfl | rfl | rfl | rfl <;> simp at h
  by_cases h3 : c = '>'
  · subst h3; simp [escapeChar, h1, h2] at h; rcases hd with rfl | rfl | rfl | rfl <;> simp at h
  by_cases h4 : c = '"'
  · subst h4; simp [escapeChar, h1, h2, h3] at h; rcases hd with rfl | rfl | rfl | rfl <;> simp at h
  by_cases h5 : c = '\''
  · subst h5; simp [escapeChar, h1, h2, h3, h4] at h; rcases hd with rfl | rfl | rfl | rfl <;> simp at h
  · have he : escapeChar c = [c] := by simp [escapeChar, h1, h2, h3, h4, h5]
    rw [he] at h; simp at h
    rcases hd with rfl | rfl | rfl | rfl
    · exact h2 h.symm
    · exact h3 h.symm
    · exact h4 h.symm
    · exact h5 h.symm

theorem escapeChars_not_special {l : List Char} {d : Char}
    (hd : d = '<' ∨ d = '>' ∨ d = '"' ∨ d = '\'') : d ∉ escapeChars l := by
  intro h
  rw [escapeChars, List.mem_flatMap] at h
  obtain ⟨a, -, ha⟩ := h
  exact escapeChar_not_special hd ha

/-- String form of `escapeChars_not_special`. -/
theorem escape_no_special_char {s : String} {c : Char}
    (hc : c = '<' ∨ c = '>' ∨ c = '"' ∨ c = '\'') : c ∉ (escapeHtml s).toList := by
  intro h
  exact escapeChars_not_special hc (by simpa [escapeHtml] using h)

theorem escape_no_raw_lt (s : String) (c : Char) :
    c ∈ (escapeHtml s).toList → c ≠ '<' :=
  fun h heq => escape_no_special_char (Or.inl heq) h
theorem escape_no_raw_gt (s : String) (c : Char) :
    c ∈ (escapeHtml s).toList → c ≠ '>' :=
  fun h heq => escape_no_special_char (Or.inr (Or.inl heq)) h
theorem escape_no_raw_dquote (s : String) (c : Char) :
    c ∈ (escapeHtml s).toList → c ≠ '"' :=
  fun h heq => escape_no_special_char (Or.inr (Or.inr (Or.inl heq))) h
theorem escape_no_raw_squote (s : String) (c : Char) :
    c ∈ (escapeHtml s).toList → c ≠ '\'' :=
  fun h heq => escape_no_special_char (Or.inr (Or.inr (Or.inr heq))) h

/-- One input char becomes 1–5 chars (`&`, `&#34;`, `&#39;` longest). -/
theorem escapeChar_length_bounds (c : Char) :
    1 ≤ (escapeChar c).length ∧ (escapeChar c).length ≤ 5 := by
  by_cases h1 : c = '&'
  · subst h1; simp [escapeChar]
  by_cases h2 : c = '<'
  · subst h2; simp [escapeChar, h1]
  by_cases h3 : c = '>'
  · subst h3; simp [escapeChar, h1, h2]
  by_cases h4 : c = '"'
  · subst h4; simp [escapeChar, h1, h2, h3]
  by_cases h5 : c = '\''
  · subst h5; simp [escapeChar, h1, h2, h3, h4]
  · simp [escapeChar, h1, h2, h3, h4, h5]

theorem escapeChars_length_ge (l : List Char) : l.length ≤ (escapeChars l).length := by
  induction l with
  | nil => simp [escapeChars]
  | cons a l ih =>
      have ha := (escapeChar_length_bounds a).1
      have happend : escapeChars (a :: l) = escapeChar a ++ escapeChars l := rfl
      rw [happend]; simp only [List.length_cons, List.length_append]; omega

theorem escapeChars_length_le (l : List Char) : (escapeChars l).length ≤ 5 * l.length := by
  induction l with
  | nil => simp [escapeChars]
  | cons a l ih =>
      have ha := (escapeChar_length_bounds a).2
      have happend : escapeChars (a :: l) = escapeChar a ++ escapeChars l := rfl
      rw [happend]; simp only [List.length_cons, List.length_append]; omega

theorem escape_length_ge (s : String) : s.length ≤ (escapeHtml s).length := by
  rw [← String.length_toList (s := s), ← String.length_toList (s := escapeHtml s)]
  simp only [escapeHtml, String.toList_ofList]
  exact escapeChars_length_ge s.toList

theorem escape_length_le (s : String) : (escapeHtml s).length ≤ 5 * s.length := by
  rw [← String.length_toList (s := s), ← String.length_toList (s := escapeHtml s)]
  simp only [escapeHtml, String.toList_ofList]
  exact escapeChars_length_le s.toList

theorem escapeChars_of_safe {l : List Char}
    (h : ∀ c ∈ l, isSpecial c = false) : escapeChars l = l := by
  induction l with
  | nil => rfl
  | cons a l ih =>
      have ha : isSpecial a = false := h a (by simp)
      have hl : ∀ c ∈ l, isSpecial c = false := fun c hc => h c (List.mem_cons_of_mem a hc)
      show escapeChar a ++ escapeChars l = a :: l
      rw [escapeChar_of_not_special ha, ih hl]; rfl

/-- Identity on strings with none of the five specials. (Not
idempotent in general: re-escaping `&amp;` would escape its `&`.) -/
theorem escape_idempotent_on_safe (s : String)
    (h : ∀ c ∈ s.toList, isSpecial c = false) : escapeHtml s = s := by
  simp [escapeHtml, escapeChars_of_safe h]

/-- Attribute escaping is the same function: it covers both quotes. -/
def escapeAttr (s : String) : String := escapeHtml s

theorem escapeAttr_eq (s : String) : escapeAttr s = escapeHtml s := rfl

/-- Only sanctioned attribute interpolation: always double-quoted.
Unquoted/single-quoted interpolation is banned by policy. -/
def attrValue (s : String) : String := "\"" ++ escapeHtml s ++ "\""

/-- The two delimiters are exactly the `"` chars `attrValue` adds. -/
theorem attrValue_toList (s : String) :
    (attrValue s).toList = '"' :: (escapeHtml s).toList ++ ['"'] := by
  simp [attrValue]

/-- No raw `"` inside the quoted value: it cannot break out. -/
theorem attrValue_no_raw_quote (s : String) (c : Char) :
    c ∈ (escapeHtml s).toList → c ≠ '"' :=
  escape_no_raw_dquote s c

/-- Replace the five entities, scanning left to right; unknown or
incomplete `&`-sequences are left verbatim. -/
def unescapeChars : List Char → List Char
  | '&' :: 'a' :: 'm' :: 'p' :: ';' :: rest => '&' :: unescapeChars rest
  | '&' :: 'l' :: 't' :: ';' :: rest => '<' :: unescapeChars rest
  | '&' :: 'g' :: 't' :: ';' :: rest => '>' :: unescapeChars rest
  | '&' :: '#' :: '3' :: '4' :: ';' :: rest => '"' :: unescapeChars rest
  | '&' :: '#' :: '3' :: '9' :: ';' :: rest => '\'' :: unescapeChars rest
  | c :: rest => c :: unescapeChars rest
  | [] => []

/-- Unescape a string: the five entities above, nothing else. -/
def unescapeHtml (s : String) : String := String.ofList (unescapeChars s.toList)

theorem unescapeChars_amp (r : List Char) :
    unescapeChars ('&' :: 'a' :: 'm' :: 'p' :: ';' :: r) = '&' :: unescapeChars r := rfl
theorem unescapeChars_lt (r : List Char) :
    unescapeChars ('&' :: 'l' :: 't' :: ';' :: r) = '<' :: unescapeChars r := rfl
theorem unescapeChars_gt (r : List Char) :
    unescapeChars ('&' :: 'g' :: 't' :: ';' :: r) = '>' :: unescapeChars r := rfl
theorem unescapeChars_dquote (r : List Char) :
    unescapeChars ('&' :: '#' :: '3' :: '4' :: ';' :: r) = '"' :: unescapeChars r := rfl
theorem unescapeChars_squote (r : List Char) :
    unescapeChars ('&' :: '#' :: '3' :: '9' :: ';' :: r) = '\'' :: unescapeChars r := rfl

/-- A non-`&` head is never part of an entity (match needs up to
four lookahead chars to decide). -/
theorem unescapeChars_cons_of_ne_amp {a : Char} (h : a ≠ '&') (r : List Char) :
    unescapeChars (a :: r) = a :: unescapeChars r := by
  cases r with
  | nil => simp [unescapeChars]
  | cons b r =>
    cases r with
    | nil => simp [unescapeChars]
    | cons c r =>
      cases r with
      | nil => simp [unescapeChars]
      | cons d r =>
        cases r with
        | nil => simp [unescapeChars, h]
        | cons e r => simp [unescapeChars, h]

/-- Unescaping consumes exactly one escaped char's output. -/
theorem unescapeChars_escapeChar_append (a : Char) (r : List Char) :
    unescapeChars (escapeChar a ++ r) = a :: unescapeChars r := by
  by_cases h1 : a = '&'
  · subst h1; rw [escapeChar_amp]; exact unescapeChars_amp r
  by_cases h2 : a = '<'
  · subst h2; rw [escapeChar_lt]; exact unescapeChars_lt r
  by_cases h3 : a = '>'
  · subst h3; rw [escapeChar_gt]; exact unescapeChars_gt r
  by_cases h4 : a = '"'
  · subst h4; rw [escapeChar_dquote]; exact unescapeChars_dquote r
  by_cases h5 : a = '\''
  · subst h5; rw [escapeChar_squote]; exact unescapeChars_squote r
  · have he : escapeChar a = [a] := by simp [escapeChar, h1, h2, h3, h4, h5]
    rw [he]; simp only [List.singleton_append]; exact unescapeChars_cons_of_ne_amp h1 r

theorem unescapeChars_escapeChars (l : List Char) : unescapeChars (escapeChars l) = l := by
  induction l with
  | nil => rfl
  | cons a l ih =>
      show unescapeChars (escapeChar a ++ escapeChars l) = a :: l
      rw [unescapeChars_escapeChar_append, ih]

theorem unescape_escape_roundtrip (s : String) : unescapeHtml (escapeHtml s) = s := by
  simp [unescapeHtml, escapeHtml, unescapeChars_escapeChars]

theorem escapeHtml_example :
    escapeHtml "<a href=\"x\">&'" = "&lt;a href=&#34;x&#34;&gt;&amp;&#39;" := by decide

theorem unescapeHtml_example :
    unescapeHtml "&lt;a href=&#34;x&#34;&gt;&amp;&#39;" = "<a href=\"x\">&'" := by decide

/-- Unknown entities and an incomplete trailing entity are verbatim. -/
theorem unescapeHtml_unknown_verbatim :
    unescapeHtml "&unknown; &amp" = "&unknown; &amp" := by decide

theorem attrValue_example : attrValue "a\"b&<" = "\"a&#34;b&amp;&lt;\"" := by decide

end Rc.HtmlEscape
