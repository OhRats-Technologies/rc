import Rc.OriginPolicy

/-!
# URL parsing and canonicalization
Total `parseUrl : String → Option Url` for the `scheme://authority/path?query#fragment`
subset: scheme = text before first `://`, ASCII-lowercased, validated `[a-z][a-z0-9+.-]*`;
host lowercased at parse (stored lowercase, so `=` is host equality); userinfo split at
last `@`; authority ends at first `/`/`?`/`#`; path `""` or from first `/`. Validation
reuses `Rc.OriginPolicy` (`hasBadChar`, `validLabel` per piece in `validHostLocal`,
`parseNatString`, port `≤ 65535`). Percent in path/query: `%`+2hex required — validation
only, no decoding/normalization here. Bracketed hosts stored unbracketed.
`removeDotSegments` (absolute paths only; non-absolute unchanged): `"."` skipped, `".."`
pops last kept segment (never above root), empty segments preserved (final `"."`/`".."`
implies no trailing slash in this subset). `canonicalForSigning` rejects
userinfo/fragment, strips default ports, `""` path → `"/"`, removes dot segments.
TODO proofs: `parseUrl` completeness; `validHostLocal = OriginPolicy.validHost`;
full IPv6 grammar; RFC trailing slash after final `"."`/`".."` segment.
-/

namespace Rc.UrlParse

/-- A parsed URL. `host` is lowercase and unbracketed; `path` is `""` or starts with `/`. -/
structure Url where
  scheme : String
  userinfo : Option String
  host : String
  port : Option Nat
  path : String
  query : Option String
  fragment : Option String
deriving DecidableEq, Repr

/-! ### Character classes, splitting (structural recursion: `decide`-friendly) -/
def lowerAsciiChar (c : Char) : Char :=
  if 65 ≤ c.toNat ∧ c.toNat ≤ 90 then Char.ofNat (c.toNat + 32) else c
def lowerAscii (s : String) : String := String.ofList (s.toList.map lowerAsciiChar)
def isLowerAlpha (c : Char) : Bool :=
  decide ('a'.toNat ≤ c.toNat ∧ c.toNat ≤ 'z'.toNat)
def isHexChar (c : Char) : Bool :=
  OriginPolicy.isDigitChar c || decide (('a'.toNat ≤ c.toNat ∧ c.toNat ≤ 'f'.toNat) ∨
    ('A'.toNat ≤ c.toNat ∧ c.toNat ≤ 'F'.toNat))
/-- Scheme token `[a-z][a-z0-9+.-]*`; expects already-lowercased input. -/
def validScheme (s : String) : Bool :=
  match s.toList with
  | [] => false
  | c :: cs => isLowerAlpha c &&
      cs.all (fun ch => OriginPolicy.isLowerAlnumChar ch || ch == '+' || ch == '-' || ch == '.')

/-- Every `%` must be followed by two hex digits. Validation only, no decoding. -/
def validPercentChars : List Char → Bool
  | [] => true
  | '%' :: a :: b :: cs => isHexChar a && isHexChar b && validPercentChars cs
  | '%' :: _ => false
  | _ :: cs => validPercentChars cs
def validPercentEncoding (s : String) : Bool := validPercentChars s.toList
def splitFirstChar : List Char → Char → List Char × Option (List Char)
  | [], _ => ([], none)
  | c :: cs, d =>
      if c = d then ([], some cs)
      else let r := splitFirstChar cs d; (c :: r.1, r.2)
def splitFirstStr (s : String) (d : Char) : String × Option String :=
  let r := splitFirstChar s.toList d; (String.ofList r.1, r.2.map String.ofList)
def splitSchemeAux (acc : List Char) : List Char → Option (List Char × List Char)
  | [] => none
  | ':' :: '/' :: '/' :: cs => some (acc, cs)
  | c :: cs => splitSchemeAux (acc ++ [c]) cs
def splitScheme (s : String) : Option (String × String) :=
  (splitSchemeAux [] s.toList).map fun p => (String.ofList p.1, String.ofList p.2)
def splitRest (rest : String) : String × String × Option String × Option String :=
  let (beforeFrag, fragment) := splitFirstStr rest '#'
  let (beforeQuery, query) := splitFirstStr beforeFrag '?'
  let (authority, pathPart) := splitFirstStr beforeQuery '/'
  let path := match pathPart with | none => "" | some p => "/" ++ p
  (authority, path, query, fragment)
def splitLastAt (auth : String) : Option String × String :=
  match splitFirstChar auth.toList.reverse '@' with
  | (hostRev, userRev) =>
      (userRev.map fun u => String.ofList u.reverse, String.ofList hostRev.reverse)
def validHostLocal (host : String) : Bool :=
  decide (host = "::1") || (host.toList.splitOn '.').all
    fun seg => OriginPolicy.validLabel (String.ofList seg)
def validBracketHost (h : String) : Bool :=
  !h.isEmpty &&
    h.toList.all (fun c => OriginPolicy.isDigitChar c ||
      decide ('a'.toNat ≤ c.toNat ∧ c.toNat ≤ 'f'.toNat) || c == ':' || c == '.') &&
    decide (':' ∈ h.toList)
def parsePortStr (s : String) : Option Nat :=
  (OriginPolicy.parseNatString s).bind fun n => if n ≤ 65535 then some n else none
def parseHostPort (hp : String) : Option (String × Option Nat) :=
  match hp.toList with
  | '[' :: cs =>
      match splitFirstChar cs ']' with
      | (_, none) => none
      | (inside, some after) =>
          let host := lowerAscii (String.ofList inside)
          if validBracketHost host then
            match after with
            | [] => some (host, none)
            | ':' :: portCs => (parsePortStr (String.ofList portCs)).map fun n => (host, some n)
            | _ :: _ => none
          else none
  | _ =>
      let (hostRaw, portStr) := splitFirstStr hp ':'
      let host := lowerAscii hostRaw
      if validHostLocal host then
        match portStr with
        | none => some (host, none)
        | some ps => (parsePortStr ps).map fun n => (host, some n)
      else none
def parseAuthority (auth : String) : Option (Option String × String × Option Nat) :=
  let (userinfo, hostport) := splitLastAt auth; (parseHostPort hostport).map fun hp => (userinfo, hp.1, hp.2)
/-- Total URL parser for the documented subset; `none` on any violation. -/
def parseUrl (s : String) : Option Url :=
  if OriginPolicy.hasBadChar s then none
  else match splitScheme s with
  | none => none
  | some (schemeRaw, rest) =>
      let scheme := lowerAscii schemeRaw
      if !validScheme scheme then none
      else
        let (authority, path, query, fragment) := splitRest rest
        let queryOk := match query with | none => true | some q => validPercentEncoding q
        if !(validPercentEncoding path && queryOk) then none
        else (parseAuthority authority).map fun (userinfo, host, port) =>
          { scheme, userinfo, host, port, path, query, fragment }
example : parseUrl "https://github.com/OhRats-Technologies/rc/releases/download/v1.2.3/rc.tar.gz" =
    some ⟨"https", none, "github.com", none, "/OhRats-Technologies/rc/releases/download/v1.2.3/rc.tar.gz", none, none⟩ := by decide
example : parseUrl "https://user:pass@EXAMPLE.com:8443/a/b?x=1#frag" =
    some ⟨"https", some "user:pass", "example.com", some 8443, "/a/b", some "x=1", some "frag"⟩ := by decide
example : parseUrl "http://exa mple/" = none := by decide
example : parseUrl "https://[::1]:8443/x" = some ⟨"https", none, "::1", some 8443, "/x", none, none⟩ := by decide

/-! ### Origin policy -/
def effectivePort (u : Url) : Option Nat := u.port.or (OriginPolicy.defaultPort u.scheme)
def isHttps (u : Url) : Bool := decide (u.scheme = "https")
def authorityHasUserinfo (u : Url) : Bool := u.userinfo.isSome
/-- Scheme, host, and effective port (scheme defaults 443/80) all equal. -/
def sameOriginUrl (a b : Url) : Bool :=
  decide (a.scheme = b.scheme ∧ a.host = b.host ∧ effectivePort a = effectivePort b)
theorem sameOrigin_refl (u : Url) : sameOriginUrl u u = true := by simp [sameOriginUrl]

/-! ### Dot-segment removal (absolute paths) -/
abbrev Seg := List Char
def cleanSeg (s : Seg) : Prop := s ≠ ['.'] ∧ s ≠ ['.','.']
/-- Fold path segments: skip `"."`, pop on `".."`, keep everything else. -/
def foldSegs : List Seg → List Seg → List Seg
  | [], acc => acc
  | seg :: rest, acc =>
      if seg = ['.'] then foldSegs rest acc
      else if seg = ['.','.'] then foldSegs rest acc.dropLast
      else foldSegs rest (acc ++ [seg])
theorem foldSegs_of_clean {segs : List Seg} (h : ∀ s ∈ segs, cleanSeg s) (acc : List Seg) :
    foldSegs segs acc = acc ++ segs := by
  induction segs generalizing acc with
  | nil => simp [foldSegs]
  | cons seg rest ih =>
      have hseg := h seg (by simp)
      have hrest : ∀ s ∈ rest, cleanSeg s := fun s hs => h s (by simp [hs])
      simp only [foldSegs, ite_eq_right hseg.1, ite_eq_right hseg.2]
      rw [ih hrest]; simp [List.append_assoc]
/-- Fold invariant: output segments are clean and slash-free, provided the
accumulator is clean/slash-free and the input segments are slash-free. -/
theorem foldSegs_spec {segs acc : List Seg} {s : Seg} (hacc : ∀ t ∈ acc, cleanSeg t ∧ '/' ∉ t)
    (hsegs : ∀ t ∈ segs, '/' ∉ t) (hs : s ∈ foldSegs segs acc) : cleanSeg s ∧ '/' ∉ s := by
  induction segs generalizing acc with
  | nil => exact hacc s hs
  | cons seg rest ih =>
      simp only [foldSegs] at hs
      have hrest : ∀ t ∈ rest, '/' ∉ t := fun t ht => hsegs t (by simp [ht])
      by_cases h1 : seg = ['.']
      · simp only [h1, ↓reduceIte] at hs; exact ih hacc hrest hs
      by_cases h2 : seg = ['.','.']
      · simp only [h2, ↓reduceIte] at hs
        exact ih (fun t ht => hacc t (List.dropLast_subset acc ht)) hrest hs
      · simp only [h1, h2, ↓reduceIte] at hs
        refine ih ?_ hrest hs
        intro t ht; simp at ht
        rcases ht with ht | rfl
        · exact hacc t ht
        · exact ⟨⟨h1, h2⟩, hsegs _ (by simp)⟩

/-- Pieces produced by `List.splitOn '/'` contain no `/`. -/
theorem mem_splitOn_no_slash : ∀ {xs : List Char} {l : List Char}, l ∈ xs.splitOn '/' → '/' ∉ l := by
  intro xs
  induction xs with
  | nil => intro l hl; simp at hl; subst hl; simp
  | cons x xs ih =>
      intro l hl
      rw [List.splitOn_cons_eq_ite_modifyHead] at hl
      by_cases hx : x = '/'
      · subst hx; simp at hl
        rcases hl with rfl | hl
        · simp
        · exact ih hl
      · have hbeq : (x == '/') = false := by simp [hx]
        simp only [hbeq, Bool.false_eq_true, ite_false] at hl
        obtain ⟨y, ys, hy⟩ : ∃ y ys, xs.splitOn '/' = y :: ys := by
          cases h : xs.splitOn '/' with
          | nil => exact absurd h (List.splitOn_ne_nil '/' xs)
          | cons y ys => exact ⟨y, ys, rfl⟩
        rw [hy] at hl
        simp only [List.modifyHead_cons] at hl
        simp at hl
        rcases hl with rfl | hl
        · simp only [List.mem_cons, not_or]
          exact ⟨fun h => hx h.symm, ih (by rw [hy]; simp)⟩
        · exact ih (by rw [hy]; simp [hl])
/-- RFC 3986 dot-segment removal, simplified subset: absolute paths only
(non-absolute input unchanged); see module docstring for the trailing-slash rule. -/
def removeDotSegments (p : String) : String :=
  if p.toList.head? = some '/' then
    String.ofList ('/' :: List.intercalate ['/'] (foldSegs ((p.toList.drop 1).splitOn '/') []))
  else p
theorem removeDotSegments_of_cons {q : String} {cs : List Char} (h : q.toList = '/' :: cs) :
    removeDotSegments q = String.ofList ('/' :: List.intercalate ['/'] (foldSegs (cs.splitOn '/') [])) := by
  simp [removeDotSegments, h]
example : removeDotSegments "/a/b/../c" = "/a/c" := by decide
example : removeDotSegments "/a/./b" = "/a/b" := by decide

theorem dotSegSetup {p : String} (h : p.toList.head? = some '/') :
    ∃ segs, removeDotSegments p = String.ofList ('/' :: List.intercalate ['/'] segs) ∧ (∀ s ∈ segs, cleanSeg s) ∧ (∀ s ∈ segs, '/' ∉ s) := by
  cases hpl : p.toList with
  | nil => simp [hpl] at h
  | cons c cs =>
      simp [hpl] at h; subst h
      exact ⟨foldSegs (cs.splitOn '/') [], removeDotSegments_of_cons hpl,
        fun s hs => (foldSegs_spec (by simp) (fun t ht => mem_splitOn_no_slash ht) hs).1,
        fun s hs => (foldSegs_spec (by simp) (fun t ht => mem_splitOn_no_slash ht) hs).2⟩

theorem normalize_idempotent {p : String} (h : p.toList.head? = some '/') :
    removeDotSegments (removeDotSegments p) = removeDotSegments p := by
  obtain ⟨segs, h1, hclean, hnoslash⟩ := dotSegSetup h
  have hq : (removeDotSegments p).toList = '/' :: List.intercalate ['/'] segs := by
    rw [h1]; simp
  have hinter : List.intercalate ['/'] (foldSegs ((List.intercalate ['/'] segs).splitOn '/') []) =
      List.intercalate ['/'] segs := by
    cases segs with
    | nil => simp [foldSegs]
    | cons s ss =>
        rw [List.splitOn_intercalate '/' hnoslash (by simp), foldSegs_of_clean hclean]; simp
  rw [removeDotSegments_of_cons hq, hinter]; exact h1.symm
def pathSegments (p : String) : List String := (p.toList.splitOn '/').map String.ofList
theorem normalize_no_dotdot {p : String} (h : p.toList.head? = some '/') :
    ∀ s ∈ pathSegments (removeDotSegments p), s ≠ ".." ∧ s ≠ "." := by
  obtain ⟨segs, h1, hclean, hnoslash⟩ := dotSegSetup h
  have key : ∀ seg ∈ ([] :: (List.intercalate ['/'] segs).splitOn '/'),
      seg = [] ∨ cleanSeg seg := by
    intro seg hseg
    cases segs with
    | nil =>
        simp only [List.intercalate_nil, List.splitOn_nil, List.mem_cons] at hseg
        rcases hseg with rfl | hseg
        · exact Or.inl rfl
        · simp at hseg; exact Or.inl hseg
    | cons x xs =>
        rw [List.splitOn_intercalate '/' hnoslash (by simp)] at hseg
        simp only [List.mem_cons] at hseg
        rcases hseg with rfl | rfl | hseg
        · exact Or.inl rfl
        · exact Or.inr (hclean _ (by simp))
        · exact Or.inr (hclean _ (by simp [hseg]))
  rw [h1]; intro s hs
  simp only [pathSegments, String.toList_ofList] at hs
  have hsplit : ('/' :: List.intercalate ['/'] segs).splitOn '/' =
      [] :: (List.intercalate ['/'] segs).splitOn '/' := by
    rw [List.splitOn_cons_eq_ite_modifyHead]; simp
  rw [hsplit] at hs
  obtain ⟨seg, hseg, rfl⟩ := List.mem_map.mp hs
  rcases key seg hseg with rfl | hc
  · simp
  · constructor <;> intro heq <;> have h2 := congrArg String.toList heq <;> simp at h2
    · exact hc.2 h2
    · exact hc.1 h2

/-! ### Canonical form for signing -/
def canonicalHost (h : String) : String := if ':' ∈ h.toList then "[" ++ h ++ "]" else h
/-- `scheme://host[:nonDefaultPort]path[?query]`, path `""` as `"/"`, dot
segments removed. Rejects userinfo and fragment (never in a signed target). -/
def canonicalForSigning (u : Url) : Option String :=
  match u.userinfo, u.fragment with
  | some _, _ => none
  | _, some _ => none
  | none, none =>
      let path := if u.path = "" then "/" else removeDotSegments u.path
      let portStr := match u.port with
        | none => ""
        | some n => if some n = OriginPolicy.defaultPort u.scheme then "" else ":" ++ toString n
      let queryStr := match u.query with | none => "" | some q => "?" ++ q
      some (u.scheme ++ "://" ++ canonicalHost u.host ++ portStr ++ path ++ queryStr)
theorem canonical_rejects_userinfo {u : Url} (h : u.userinfo.isSome) : canonicalForSigning u = none := by
  cases hu : u.userinfo with
  | none => simp [hu] at h
  | some ui => cases u.fragment <;> simp [canonicalForSigning, hu]
example : canonicalForSigning ⟨"https", none, "example.com", some 443, "", none, none⟩ =
    some "https://example.com/" := by decide
example : canonicalForSigning ⟨"http", none, "::1", some 8080, "/a/../b", some "q=1", none⟩ =
    some "http://[::1]:8080/b?q=1" := by decide
end Rc.UrlParse
