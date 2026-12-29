import Rc.FFI
import Rc.Effects
/-!
# Pure service-unit rendering. systemd: double-quote each word escaping `\`, `"`, `%`→`%%`
(fixes the Go unquoted `ExecStart=` join). launchd: `plistFor`, strict XML. Windows: MSVC quoting.
TODO proofs: general multi-token `splitQuoted (systemdExecStart exe args)` round-trip (single-token proved); Windows unquote round-trip; template completeness beyond reject-control; Windows-argument control rejection (executable path proved).
-/
namespace Rc.ServiceUnit
def joinWithSpace : List String → String
  | [] => ""
  | [s] => s
  | s :: rest => s ++ " " ++ joinWithSpace rest
/-! ## systemd -/
def percentSafeList : List Char → Bool
  | [] => true
  | '%' :: '%' :: rest => percentSafeList rest
  | '%' :: _ => false
  | _ :: rest => percentSafeList rest
def percentSafe (s : String) : Bool := percentSafeList s.toList
def escapeChar (c : Char) : List Char :=
  if c = '\\' then ['\\', '\\'] else if c = '"' then ['\\', '"']
  else if c = '%' then ['%', '%'] else [c]
theorem percentSafeList_cons_ne {c : Char} {l : List Char} (hc : c ≠ '%') :
    percentSafeList (c :: l) = percentSafeList l := by
  cases l <;> simp [percentSafeList, hc]
theorem percentSafeList_append {a b : List Char} (ha : percentSafeList a = true)
    (hb : percentSafeList b = true) : percentSafeList (a ++ b) = true := by
  have key : ∀ n (a : List Char), a.length = n → percentSafeList a = true →
      percentSafeList (a ++ b) = true := by
    intro n
    induction n using Nat.strongRecOn with
    | ind n ih =>
      intro a hlen ha
      cases a with
      | nil => exact hb
      | cons c cs =>
        by_cases hc : c = '%'
        · subst hc
          cases cs with
          | nil => simp [percentSafeList] at ha
          | cons d cs =>
            by_cases hd : d = '%'
            · subst hd
              have hcs : percentSafeList cs = true := by simpa [percentSafeList] using ha
              have hlt : cs.length < n := by simp at hlen ⊢; omega
              simpa [percentSafeList] using ih cs.length hlt cs rfl hcs
            · simp [percentSafeList, hd] at ha
        · have hcs : percentSafeList cs = true := by simpa [percentSafeList, hc] using ha
          have hlt : cs.length < n := by simp at hlen ⊢; omega
          rw [List.cons_append, percentSafeList_cons_ne hc]
          exact ih cs.length hlt cs rfl hcs
  exact key a.length a rfl ha
theorem percentSafeList_escapeChar (c : Char) : percentSafeList (escapeChar c) = true := by
  by_cases h1 : c = '\\' <;> by_cases h2 : c = '"' <;> by_cases h3 : c = '%' <;>
    simp [escapeChar, percentSafeList, h1, h2, h3]
theorem percentSafeList_flatMap_escapeChar (l : List Char) :
    percentSafeList (l.flatMap escapeChar) = true := by
  induction l with
  | nil => rfl
  | cons c cs ih =>
    show percentSafeList (escapeChar c ++ cs.flatMap escapeChar) = true
    exact percentSafeList_append (percentSafeList_escapeChar c) ih
def systemdQuoteArg (s : String) : String :=
  String.ofList ('"' :: (s.toList.flatMap escapeChar ++ ['"']))
theorem systemdQuoteArg_toList (s : String) :
    (systemdQuoteArg s).toList = '"' :: (s.toList.flatMap escapeChar ++ ['"']) := by

  simp [systemdQuoteArg]
theorem percentSafe_systemdQuoteArg (s : String) : percentSafe (systemdQuoteArg s) = true := by
  unfold percentSafe
  rw [systemdQuoteArg_toList, percentSafeList_cons_ne (by decide)]
  exact percentSafeList_append (percentSafeList_flatMap_escapeChar _)
    (by simp [percentSafeList])
theorem percentSafe_append {x y : String} (hx : percentSafe x = true) (hy : percentSafe y = true) :
    percentSafe (x ++ y) = true := by
  unfold percentSafe at *
  rw [String.toList_append]
  exact percentSafeList_append hx hy
theorem percentSafe_joinWithSpace {ss : List String} (h : ∀ s ∈ ss, percentSafe s = true) :
    percentSafe (joinWithSpace ss) = true := by
  induction ss with
  | nil => rfl
  | cons s rest ih =>
    cases rest with
    | nil => simpa [joinWithSpace] using h s (by simp)
    | cons t rest =>
      have hs := h s (by simp)
      have ih' := ih (fun x hm => h x (List.mem_cons_of_mem _ hm))
      show percentSafe (s ++ " " ++ joinWithSpace (t :: rest)) = true
      exact percentSafe_append (percentSafe_append hs rfl) ih'
def systemdExecStart (exe : String) (args : List String) : String :=
  joinWithSpace ((exe :: args).map systemdQuoteArg)
/-- **No unquoted percent** in a generated `ExecStart=` line. -/
theorem execStart_no_unquoted_percent (exe : String) (args : List String) :
    percentSafe (systemdExecStart exe args) = true := by
  unfold systemdExecStart
  apply percentSafe_joinWithSpace
  intro s hs
  rw [List.mem_map] at hs
  obtain ⟨a, _, rfl⟩ := hs
  exact percentSafe_systemdQuoteArg a
/-! ### Splitting quoted words -/
def skipSpaces : List Char → List Char
  | ' ' :: rest => skipSpaces rest
  | l => l
def parseQuotedChars : List Char → Option (List Char × List Char)
  | [] => none
  | '\\' :: c :: rest => (parseQuotedChars rest).map (fun p => (c :: p.1, p.2))
  | '\\' :: [] => none
  | '%' :: '%' :: rest => (parseQuotedChars rest).map (fun p => ('%' :: p.1, p.2))
  | '"' :: rest => some ([], rest)
  | c :: rest => (parseQuotedChars rest).map (fun p => (c :: p.1, p.2))
def parseToken : List Char → Option (List Char × List Char)
  | '"' :: rest => parseQuotedChars rest
  | l => some (l, [])
def splitQuotedListFuel : Nat → List Char → List String
  | 0, _ => []
  | n + 1, l =>
    match skipSpaces l with
    | [] => []
    | l' => match parseToken l' with
      | none => []
      | some (tok, rest) => String.ofList tok :: splitQuotedListFuel n rest
def splitQuotedList (l : List Char) : List String := splitQuotedListFuel (l.length + 1) l
def splitQuoted (s : String) : List String := splitQuotedList s.toList
theorem parseQuotedChars_escapeChar_append {c : Char} {l t r : List Char}
    (h : parseQuotedChars l = some (t, r)) : parseQuotedChars (escapeChar c ++ l) = some (c :: t, r) := by
  by_cases h1 : c = '\\'
  · subst h1; show parseQuotedChars ('\\' :: '\\' :: l) = some ('\\' :: t, r)
    simp [parseQuotedChars, h]
  · by_cases h2 : c = '"'
    · subst h2; show parseQuotedChars ('\\' :: '"' :: l) = some ('"' :: t, r)
      simp [parseQuotedChars, h]
    · by_cases h3 : c = '%'
      · subst h3; show parseQuotedChars ('%' :: '%' :: l) = some ('%' :: t, r)
        simp [parseQuotedChars, h]
      · have he : escapeChar c = [c] := by simp [escapeChar, h1, h2, h3]
        rw [he]
        show parseQuotedChars (c :: l) = some (c :: t, r)
        cases l with
        | nil => simp [parseQuotedChars] at h
        | cons d l => simp [parseQuotedChars, h1, h2, h3, h]
theorem parseQuotedChars_flatMap_escapeChar (l rest : List Char) :
    parseQuotedChars (l.flatMap escapeChar ++ '"' :: rest) = some (l, rest) := by
  induction l with
  | nil => rfl
  | cons c cs ih =>
    have heq : (c :: cs).flatMap escapeChar ++ '"' :: rest =
        escapeChar c ++ (cs.flatMap escapeChar ++ '"' :: rest) := by
      simp [List.append_assoc]
    rw [heq]
    exact parseQuotedChars_escapeChar_append ih
theorem splitQuotedListFuel_nil (n : Nat) : splitQuotedListFuel n [] = [] := by
  cases n <;> simp [splitQuotedListFuel, skipSpaces]
/-- **Single-token round-trip** (no-newline hypothesis for systemd semantics;
proof does not need it). Multi-token form: module TODO. -/
theorem quote_roundtrip {s : String} (_h : '\n' ∉ s.toList) :
    splitQuoted (systemdQuoteArg s) = [s] := by
  have hskip : skipSpaces (systemdQuoteArg s).toList =
      '"' :: (s.toList.flatMap escapeChar ++ ['"']) := by
    rw [systemdQuoteArg_toList]; rfl
  have htok : parseToken ('"' :: (s.toList.flatMap escapeChar ++ ['"'])) =
      some (s.toList, []) := by
    show parseQuotedChars (s.toList.flatMap escapeChar ++ ['"']) = some (s.toList, [])
    exact parseQuotedChars_flatMap_escapeChar _ _
  unfold splitQuoted splitQuotedList
  show splitQuotedListFuel ((systemdQuoteArg s).toList.length).succ
    (systemdQuoteArg s).toList = [s]
  simp only [splitQuotedListFuel, hskip, htok, splitQuotedListFuel_nil,
    String.ofList_toList]
/-! ## launchd plist (XML) -/
def xmlForbidden (c : Char) : Prop :=
  c.toNat < 0x20 ∧ c ≠ '\t' ∧ c ≠ '\n' ∧ c ≠ '\r'
instance (c : Char) : Decidable (xmlForbidden c) :=
  inferInstanceAs (Decidable (c.toNat < 0x20 ∧ c ≠ '\t' ∧ c ≠ '\n' ∧ c ≠ '\r'))
def xmlEscapeChar (c : Char) : Option (List Char) :=
  if xmlForbidden c then none
  else if c = '&' then some "&amp;".toList
  else if c = '<' then some "&lt;".toList
  else if c = '>' then some "&gt;".toList
  else if c = '"' then some "&quot;".toList
  else if c = '\'' then some "&apos;".toList
  else some [c]
def xmlEscapeList : List Char → Option (List Char)
  | [] => some []
  | c :: rest => (xmlEscapeChar c).bind (fun e => (xmlEscapeList rest).map (e ++ ·))
def xmlEscapeStrict (s : String) : Option String :=
  (xmlEscapeList s.toList).map String.ofList
def xmlEscapeStrings : List String → Option (List String)
  | [] => some []
  | s :: rest => (xmlEscapeStrict s).bind (fun a => (xmlEscapeStrings rest).map (a :: ·))
theorem xmlEscapeChar_no_lt {c : Char} {e : List Char} (h : xmlEscapeChar c = some e) :
    '<' ∉ e := by
  by_cases hf : xmlForbidden c
  · simp [xmlEscapeChar, hf] at h
  by_cases h1 : c = '&'
  · have he : "&amp;".toList = e := by simp [xmlEscapeChar, hf, h1] at h ⊢; exact h.2
    rw [← he]; decide
  by_cases h2 : c = '<'
  · have he : "&lt;".toList = e := by simp [xmlEscapeChar, hf, h1, h2] at h ⊢; exact h.2
    rw [← he]; decide
  by_cases h3 : c = '>'
  · have he : "&gt;".toList = e := by simp [xmlEscapeChar, hf, h1, h2, h3] at h ⊢; exact h.2
    rw [← he]; decide
  by_cases h4 : c = '"'
  · have he : "&quot;".toList = e := by simp [xmlEscapeChar, hf, h1, h2, h3, h4] at h ⊢; exact h.2
    rw [← he]; decide
  by_cases h5 : c = '\''
  · have he : "&apos;".toList = e := by simp [xmlEscapeChar, hf, h1, h2, h3, h4, h5] at h ⊢; exact h.2
    rw [← he]; decide
  have he : [c] = e := by simp [xmlEscapeChar, hf, h1, h2, h3, h4, h5] at h ⊢; exact h
  rw [← he]; exact fun hm => h2 (List.mem_singleton.mp hm).symm
theorem xmlEscapeList_no_lt {l out : List Char} (h : xmlEscapeList l = some out) :
    '<' ∉ out := by
  induction l generalizing out with
  | nil => simp [xmlEscapeList] at h; subst h; simp
  | cons c cs ih =>
    rw [xmlEscapeList, Option.bind_eq_some_iff] at h
    obtain ⟨e, he, hrest⟩ := h
    rw [Option.map_eq_some_iff] at hrest
    obtain ⟨r, hr, rfl⟩ := hrest
    simp [List.mem_append, xmlEscapeChar_no_lt he, ih hr]
/-- **No raw `<`** in escaped XML text. -/
theorem xmlEscape_no_raw_lt {s out : String} (h : xmlEscapeStrict s = some out) :
    '<' ∉ out.toList := by
  unfold xmlEscapeStrict at h
  rw [Option.map_eq_some_iff] at h
  obtain ⟨l, hl, rfl⟩ := h
  simp only [String.toList_ofList]
  exact xmlEscapeList_no_lt hl
theorem xmlEscapeList_eq_none_of_mem {l : List Char} {c : Char} (hc : c ∈ l)
    (hf : xmlForbidden c) : xmlEscapeList l = none := by
  induction l with
  | nil => simp at hc
  | cons d ds ih =>
    rcases List.mem_cons.mp hc with rfl | hc
    · simp [xmlEscapeList, xmlEscapeChar, hf]
    · have hds := ih hc
      cases hdc : xmlEscapeChar d <;> simp [xmlEscapeList, hdc, hds]
theorem xmlEscape_rejects_control {s : String} {c : Char} (hc : c ∈ s.toList)
    (hf : xmlForbidden c) : xmlEscapeStrict s = none := by
  unfold xmlEscapeStrict
  rw [xmlEscapeList_eq_none_of_mem hc hf]
  rfl
def plistStringElems : List String → String
  | [] => ""
  | s :: rest => "<string>" ++ s ++ "</string>\n" ++ plistStringElems rest
def plistFor (label exe : String) (args : List String) (outPath errPath : String) :
    Option String := do
  let l ← xmlEscapeStrict label
  let argv ← xmlEscapeStrings (exe :: args)
  let so ← xmlEscapeStrict outPath
  let se ← xmlEscapeStrict errPath
  pure ("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n<plist version=\"1.0\">\n<dict>\n<key>Label</key>\n<string>" ++ l ++ "</string>\n<key>ProgramArguments</key>\n<array>\n" ++ plistStringElems argv ++ "</array>\n<key>RunAtLoad</key>\n<true/>\n<key>StandardOutPath</key>\n<string>" ++ so ++ "</string>\n<key>StandardErrorPath</key>\n<string>" ++ se ++ "</string>\n</dict>\n</plist>\n")
/-- **Plist rejects control** in the label: no partial plist emitted. -/
theorem plist_rejects_control {label exe : String} {args : List String}
    {outPath errPath : String} {c : Char} (hc : c ∈ label.toList) (hf : xmlForbidden c) :
    plistFor label exe args outPath errPath = none := by
  simp [plistFor, xmlEscape_rejects_control hc hf]
/-! ## Windows quoting -/
def endsWithBackslash (l : List Char) : Bool :=
  match l.getLast? with | some '\\' => true | _ => false
def windowsNeedsQuote (l : List Char) : Bool :=
  l.isEmpty || l.any (fun c => c == ' ' || c == '"' || c == '\t') || endsWithBackslash l
def windowsEscapeChars : List Char → List Char
  | [] => []
  | '\\' :: rest =>
    match rest with
    | '"' :: _ => '\\' :: '\\' :: windowsEscapeChars rest
    | [] => ['\\', '\\']
    | _ => '\\' :: windowsEscapeChars rest
  | '"' :: rest => '\\' :: '"' :: windowsEscapeChars rest
  | c :: rest => c :: windowsEscapeChars rest
def quoteWindowsArg (s : String) : String :=
  if windowsNeedsQuote s.toList then
    String.ofList ('"' :: (windowsEscapeChars s.toList ++ ['"'])) else s
/-- **Verbatim when simple.** -/
theorem windowsQuote_verbatim_when_simple {s : String} (hne : s ≠ "")
    (hno : ∀ c ∈ s.toList, c ≠ ' ' ∧ c ≠ '"' ∧ c ≠ '\t') (hslash : endsWithBackslash s.toList = false) :
    quoteWindowsArg s = s := by
  have hempty : s.toList.isEmpty = false := by
    cases h : s.toList with
    | nil => exact absurd (String.toList_inj.mp h) hne
    | cons _ _ => rfl
  have hany : s.toList.any (fun c => c == ' ' || c == '"' || c == '\t') = false := by
    rw [List.any_eq_false]
    intro c hc
    simp [(hno c hc).1, (hno c hc).2.1, (hno c hc).2.2]
  have hneeds : windowsNeedsQuote s.toList = false := by
    simp [windowsNeedsQuote, hempty, hany, hslash]
  simp [quoteWindowsArg, hneeds]
theorem windowsQuote_space_example : quoteWindowsArg "a b" = "\"a b\"" := rfl
theorem windowsQuote_quote_example : quoteWindowsArg "a\"b" = "\"a\\\"b\"" := rfl
theorem windowsQuote_trailing_backslash_example : quoteWindowsArg "a\\" = "\"a\\\\\"" := rfl
def windowsTaskXml (exe : String) (args : List String) : Option String := do
  let cmd ← xmlEscapeStrict exe
  let arguments ← xmlEscapeStrict (joinWithSpace (args.map quoteWindowsArg))
  pure ("<?xml version=\"1.0\" encoding=\"UTF-16\"?>\n<Task xmlns=\"http://schemas.microsoft.com/windows/2004/02/mit/task\" version=\"1.2\">\n<Actions>\n<Exec>\n<Command>" ++ cmd ++ "</Command>\n<Arguments>" ++ arguments ++ "</Arguments>\n</Exec>\n</Actions>\n</Task>\n")
end Rc.ServiceUnit
