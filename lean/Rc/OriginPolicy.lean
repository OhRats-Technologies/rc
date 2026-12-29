import Rc.FFI
import Rc.Effects

/-!
# Origin and RP-ID policy

Replaces the origin / RP-ID logic in `pkg/auth/webauthn/rp.go`
(`normalizeOrigin`, `isLoopback`, `validateRPIDForOrigin`, and the
hand-maintained public-suffix subset).

Design for provability: `parseOriginCandidate` is a purely structural
parser (scheme split, authority character rejection, host/port split,
bracketed `::1`). `parseOrigin` then *filters the candidate through
`validOrigin`*, so `parseOrigin_valid_sound` does not depend on the
candidate parser re-deriving every validator predicate.

Caveats / documented gaps (deliberate, not silently assumed away):

- **Public Suffix List is caller data.** `isRegistrable` takes the
  suffix list as an argument; nothing here claims the list is complete.
  Wildcard/exception PSL rules are unsupported, and `isRegistrable`
  is only the label-count + not-a-public-suffix gate — label validity
  itself is `validHost`, checked separately.
- **No case normalization.** The Go code lowercased scheme/host; here
  uppercase input is simply rejected by the validators (scheme must be
  exactly `"https"`/`"http"`, labels are lowercase-only).
- **IPv6 literals:** only the exact bracketed `[::1]` authority is
  parsed (to the host value `"::1"`); other IPv6 literals are rejected
  by the simple `host[:port]` split. `isLoopbackHost` recognizes
  `"::1"` as a host *value* regardless.
- **Bad-character check is ASCII-only** (code points `≤ 32` or `127`).
  Non-ASCII whitespace/control is rejected downstream by the
  scheme/host/digit validators rather than by `hasBadChar`.
- Port digit strings are parsed into an unbounded `Nat` and only then
  bounded by `validOrigin` (`≤ 65535`); upstream request-size limits
  are the owning boundary for input length (see repo `AGENTS.md`).

TODO proofs: completeness of `parseOrigin` (every textually valid
origin parses to `some`) is **not** proved; only soundness is.
-/

namespace Rc.OriginPolicy

/-- A parsed WebAuthn origin: `scheme://host[:port]`. -/
structure Origin where
  scheme : String
  host : String
  port : Option Nat
deriving DecidableEq, Repr

/-- A WebAuthn RP ID (a registrable domain suffix of the origin host). -/
abbrev RpId := String

/-! ### Character classes -/

def isDigitChar (c : Char) : Bool :=
  decide ('0'.toNat ≤ c.toNat ∧ c.toNat ≤ '9'.toNat)

def isLowerAlnumChar (c : Char) : Bool :=
  decide (('a'.toNat ≤ c.toNat ∧ c.toNat ≤ 'z'.toNat) ∨
    ('0'.toNat ≤ c.toNat ∧ c.toNat ≤ '9'.toNat))

/-- Characters allowed inside a host label (before boundary checks). -/
def isLabelChar (c : Char) : Bool :=
  isLowerAlnumChar c || decide (c = '-')

/-- ASCII whitespace/control characters, rejected anywhere in an origin. -/
def isBadChar (c : Char) : Bool :=
  decide (c.toNat ≤ 32 ∨ c.toNat = 127)

def hasBadChar (s : String) : Bool :=
  s.toList.any isBadChar

/-- Characters that may not appear in the authority component:
`/` (path), `?` (query), `#` (fragment), `@` (userinfo). -/
def isForbiddenAuthorityChar (c : Char) : Bool :=
  decide (c = '/' ∨ c = '?' ∨ c = '#' ∨ c = '@')

/-! ### Decimal parsing -/

def digitVal (c : Char) : Option Nat :=
  if isDigitChar c then some (c.toNat - '0'.toNat) else none

/-- Parse a nonempty string of decimal digits; total, no overflow
(infinite-precision `Nat`), rejects empty/non-digit input. -/
def parseNatChars : List Char → Option Nat
  | [] => none
  | c :: cs =>
      (c :: cs).foldl
        (fun acc ch => acc.bind fun n => (digitVal ch).map fun d => n * 10 + d)
        (some 0)

def parseNatString (s : String) : Option Nat :=
  parseNatChars s.toList

/-! ### Suffix matching on chars -/

/-- `pat` is a suffix of `xs`, as a length check plus a drop equality. -/
def endsWithChars (pat xs : List Char) : Bool :=
  decide (pat.length ≤ xs.length ∧ xs.drop (xs.length - pat.length) = pat)

def endsWithStr (s suffix : String) : Bool :=
  endsWithChars suffix.toList s.toList

theorem endsWithChars_iff {pat xs : List Char} :
    endsWithChars pat xs = true ↔ ∃ pre, pre ++ pat = xs := by
  constructor
  · intro h
    simp [endsWithChars] at h
    obtain ⟨-, hdrop⟩ := h
    refine ⟨xs.take (xs.length - pat.length), ?_⟩
    have h := List.take_append_drop (xs.length - pat.length) xs
    rw [hdrop] at h
    exact h
  · rintro ⟨pre, rfl⟩
    simp [endsWithChars, List.length_append]

/-! ### Host validation -/

/-- One DNS label: 1–63 chars of `[a-z0-9-]`, starting and ending
alphanumeric (mirrors `validDomainLabel` in `rp.go`). -/
def validLabel (label : String) : Bool :=
  decide (0 < label.toList.length ∧ label.toList.length ≤ 63) &&
  label.toList.all isLabelChar &&
  (match label.toList.head? with
   | some c => isLowerAlnumChar c
   | none => false) &&
  (match label.toList.getLast? with
   | some c => isLowerAlnumChar c
   | none => false)

/-- A host is valid iff every dot-separated label is valid; the bare
IPv6 loopback `"::1"` is the one special case (its `:` is not a label
char). Empty labels (leading/trailing/double dots, empty host) fail
because `""` is not a valid label. -/
def validHost (host : String) : Bool :=
  decide (host = "::1") || (host.splitOn ".").all validLabel

def labelCount (host : String) : Nat :=
  (host.splitOn ".").length

/-! ### Loopback hosts -/

/-- `localhost`, `::1`, or a dotted quad in `127.0.0.0/8`
(each part a decimal `≤ 255`, first part `127`). -/
def isLoopbackHost (host : String) : Bool :=
  decide (host = "localhost" ∨ host = "::1") ||
  (match (host.splitOn ".").mapM parseNatString with
   | some [a, b, c, d] =>
       decide (a ≤ 255 ∧ a = 127 ∧ b ≤ 255 ∧ c ≤ 255 ∧ d ≤ 255)
   | _ => false)

/-! ### Origin validity -/

def validPort (port : Option Nat) : Bool :=
  match port with
  | none => true
  | some n => decide (n ≤ 65535)

/-- HTTPS anywhere, or HTTP on a loopback host; valid host labels;
port `≤ 65535` when present. -/
def validOrigin (o : Origin) : Bool :=
  (decide (o.scheme = "https") ||
    (decide (o.scheme = "http") && isLoopbackHost o.host)) &&
  validHost o.host && validPort o.port

theorem validOrigin_scheme {o : Origin} (h : validOrigin o = true) :
    o.scheme = "https" ∨ (o.scheme = "http" ∧ isLoopbackHost o.host = true) := by
  simp [validOrigin] at h
  obtain ⟨⟨hs, -⟩, -⟩ := h
  exact hs

theorem validOrigin_components {o : Origin} (h : validOrigin o = true) :
    validHost o.host = true ∧ validPort o.port = true := by
  simp [validOrigin] at h
  obtain ⟨⟨-, hh⟩, hp⟩ := h
  exact ⟨hh, hp⟩

/-! ### Default-port normalization -/

def defaultPort (scheme : String) : Option Nat :=
  match scheme with
  | "https" => some 443
  | "http" => some 80
  | _ => none

/-- Strip the scheme's default port, if present. -/
def normalizeOriginPort (o : Origin) : Origin :=
  if o.port.isSome && o.port == defaultPort o.scheme
  then { o with port := none }
  else o

theorem normalize_idempotent (o : Origin) :
    normalizeOriginPort (normalizeOriginPort o) = normalizeOriginPort o := by
  by_cases h : (o.port.isSome && o.port == defaultPort o.scheme) = true
  · simp [normalizeOriginPort, h]
  · simp [normalizeOriginPort, h]

/-! ### RP-ID matching and registrability -/

/-- An RP ID matches an origin when the host equals it or is a proper
subdomain of it (`host` ends with `"." ++ rp`). -/
def rpIdMatchesOrigin (rp : RpId) (o : Origin) : Bool :=
  decide (o.host = rp) || endsWithStr o.host ("." ++ rp)

theorem rpId_suffix_sound {rp : RpId} {o : Origin}
    (h : rpIdMatchesOrigin rp o = true) :
    o.host = rp ∨ endsWithStr o.host ("." ++ rp) = true := by
  simp [rpIdMatchesOrigin] at h
  exact h

theorem rpIdMatchesOrigin_of {rp : RpId} {o : Origin}
    (h : o.host = rp ∨ endsWithStr o.host ("." ++ rp) = true) :
    rpIdMatchesOrigin rp o = true := by
  simp [rpIdMatchesOrigin]
  exact h

/-- Registrable iff at least two labels and not itself a public
suffix under the caller-supplied `suffixes` list (data, not a complete
PSL). The second clause is what prevents registering *on* a public
suffix such as `co.uk`. -/
def isRegistrable (rp : RpId) (suffixes : List String) : Bool :=
  decide (2 ≤ labelCount rp) &&
  !(suffixes.any fun s => decide (rp = s ∨ endsWithStr rp ("." ++ s)))

theorem isRegistrable_sound {rp : RpId} {suffixes : List String}
    (h : isRegistrable rp suffixes = true) :
    2 ≤ labelCount rp ∧
      ∀ s ∈ suffixes, rp ≠ s ∧ endsWithStr rp ("." ++ s) = false := by
  simp [isRegistrable] at h
  exact h

/-! ### Parsing -/

/-- Structural `host[:port]` split (plus exact `[::1]`), with no
validity judgment — the judgment is `validOrigin`'s, in `parseOrigin`. -/
def parseAuthorityCandidate (scheme authority : String) : Option Origin :=
  if authority == "[::1]" then
    some ⟨scheme, "::1", none⟩
  else if authority.toList.take 5 == "[::1]".toList then
    match authority.toList.drop 5 with
    | ':' :: portChars =>
        (parseNatChars portChars).map fun n => ⟨scheme, "::1", some n⟩
    | _ => none
  else
    match authority.splitOn ":" with
    | [host] =>
        if host.isEmpty then none else some ⟨scheme, host, none⟩
    | [host, portStr] =>
        if host.isEmpty then none
        else (parseNatString portStr).map fun n => ⟨scheme, host, some n⟩
    | _ => none

/-- Structural parse only: reject bad chars anywhere, require exactly
one `://`, and forbid userinfo/path/query/fragment chars in the
authority. -/
def parseOriginCandidate (s : String) : Option Origin :=
  if hasBadChar s then none
  else
    match s.splitOn "://" with
    | [scheme, authority] =>
        if authority.toList.any isForbiddenAuthorityChar then none
        else parseAuthorityCandidate scheme authority
    | _ => none

/-- Total origin parser. Sound by construction: the structural
candidate must also pass `validOrigin` to survive. -/
def parseOrigin (s : String) : Option Origin :=
  match parseOriginCandidate s with
  | none => none
  | some o => if validOrigin o then some o else none

theorem parseOrigin_valid_sound {s : String} {o : Origin}
    (h : parseOrigin s = some o) : validOrigin o = true := by
  cases hc : parseOriginCandidate s with
  | none => simp [parseOrigin, hc] at h
  | some x =>
      simp only [parseOrigin, hc] at h
      by_cases hv : validOrigin x = true
      · rw [ite_eq_left hv] at h
        injection h with hx
        subst hx
        exact hv
      · rw [ite_eq_right hv] at h
        simp at h

end Rc.OriginPolicy
