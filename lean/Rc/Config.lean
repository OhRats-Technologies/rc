import Rc.OriginPolicy

/-!
# Server configuration: bad states unrepresentable (constructor-enforced)

Replaces env-derived Go server settings (mode switches, setup-token checks,
`PUBLIC_URL` RP capture, Turnstile gating, `DATA_DIR`). Rules enforced by
`mkServerConfig`, the only constructor path here (besides `toProdConfig`):

- **Mode is an explicit tag, never inferred.** `DevMode` is a required
  argument; no default, no environment access in this pure module.
  Audit: `dev_mode_explicit` (stored mode = exact explicit passthrough).
- **Prod ⇒ nonempty setup token** (`prod_requires_token`); `ProdConfig`
  carries `mode = prod`, hence `prod_never_dev` by construction.
- **Signup ⇒ Turnstile keys present and nonempty**
  (`signup_requires_turnstile`, `signup_configured_of_some`).
- **Configured `publicUrl` pins RP resolution** (`rp_from_publicUrl_ignores_host`):
  hosts ignored, removing Host-spoof RP capture. URL must parse via
  `OriginPolicy.parseOrigin`, be scheme `https`, satisfy `validOrigin`
  (`validPublicUrl_sound`). Forwarded host honored only under `trustProxy`.
- **`dataDir`: nonempty, no `..` segment, `/`-absolute on unix.**
No `Repr` derived (secrets must not leak via printing). Imports sibling
`Rc.OriginPolicy` by task instruction (cf. `Rc.HttpAuthz`).

TODO (not faked): `validHost ⇒ host ≠ ""` (core cannot simp/decide `String.splitOn ""`) ·
concrete-URL completeness / `decide` examples over `parseOrigin` (inherits `OriginPolicy`
TODO; `splitOn` not kernel-reducible) · windows absolute form is shim-enforced ·
`hasDotDotSegment` char-scan vs `splitOn` equivalence unproved (scan chosen for kernel
reducibility) · raw literals by future importers could bypass `mkServerConfig` (close at
unification) · env→`DevMode` parsing belongs to `EnvPolicy`/shim · shim log-redaction.
-/
namespace Rc.Config
/-- Deployment mode: explicit input only, never a default. -/
inductive DevMode where
  | prod
  | devInsecure
deriving DecidableEq, Repr
/-- OS path model selecting the `dataDir` absoluteness rule. -/
inductive PathOs where
  | unix
  | windows
deriving DecidableEq, Repr
/-- Server settings; construct via `mkServerConfig`. No `Repr`. -/
structure ServerConfig where
  mode : DevMode
  setupToken : Option String
  publicUrl : Option String
  trustProxy : Bool
  publicSignupEnabled : Bool
  turnstileSiteKey : Option String
  turnstileSecret : Option String
  dataDir : String
deriving DecidableEq
def isNonempty (s : String) : Bool := decide (s ≠ "")
theorem isNonempty_iff {s : String} : isNonempty s = true ↔ s ≠ "" := by
  simp [isNonempty]
/-- `some` carrying a nonempty string. -/
def isSomeNonempty : Option String → Bool
  | none => false
  | some s => isNonempty s
theorem isSomeNonempty_iff {o : Option String} :
    isSomeNonempty o = true ↔ ∃ s, o = some s ∧ s ≠ "" := by
  cases o with
  | none => simp [isSomeNonempty]
  | some s => simp [isSomeNonempty, isNonempty]
/-- Segment split on `/` or `\` by structural recursion (kernel-reducible). -/
def splitSegmentsGo : List Char → List Char → List (List Char) → List (List Char)
  | [], cur, acc => cur.reverse :: acc
  | c :: cs, cur, acc =>
      if c = '/' || c = '\\' then splitSegmentsGo cs [] (cur.reverse :: acc)
      else splitSegmentsGo cs (c :: cur) acc
/-- True iff some segment is exactly `..`. -/
def hasDotDotSegment (s : String) : Bool :=
  (splitSegmentsGo s.toList [] []).any fun seg => decide (seg = ['.', '.'])
theorem hasDotDotSegment_rejects_parent : hasDotDotSegment "/data/../etc" = true := by decide
theorem hasDotDotSegment_windows_sep : hasDotDotSegment "..\\data" = true := by decide
/-- `dataDir` rule: nonempty, no `..` segment, `/`-absolute on unix. -/
def validDataDir (os : PathOs) (s : String) : Bool :=
  isNonempty s && !hasDotDotSegment s &&
    (match os with
     | .unix => decide (s.toList.head? = some '/')
     | .windows => true)
theorem validDataDir_nonempty {os : PathOs} {s : String}
    (h : validDataDir os s = true) : s ≠ "" := by
  simp [validDataDir, isNonempty] at h; exact h.1.1
theorem validDataDir_unix_absolute {s : String}
    (h : validDataDir .unix s = true) : s.toList.head? = some '/' := by
  simp [validDataDir] at h; exact h.2
example : validDataDir .unix "/data" = true := by decide
example : validDataDir .unix "relative/path" = false := by decide
/-- Configured public URL: parses, scheme exactly `https`, `validOrigin`. -/
def validPublicUrl (s : String) : Bool :=
  match OriginPolicy.parseOrigin s with
  | some o => decide (o.scheme = "https") && OriginPolicy.validOrigin o
  | none => false
theorem validPublicUrl_sound {s : String} (h : validPublicUrl s = true) :
    ∃ o, OriginPolicy.parseOrigin s = some o ∧ o.scheme = "https" ∧
      OriginPolicy.validOrigin o = true := by
  cases hp : OriginPolicy.parseOrigin s with
  | none => simp [validPublicUrl, hp] at h
  | some o => simp [validPublicUrl, hp] at h; exact ⟨o, rfl, by simpa using h.1, h.2⟩
/-- Prod requires a nonempty setup token; dev does not (still explicit). -/
def prodTokenOk (mode : DevMode) (setupToken : Option String) : Bool :=
  match mode with
  | .prod => isSomeNonempty setupToken
  | .devInsecure => true
/-- Enabled signup requires both Turnstile keys present and nonempty. -/
def signupOk (publicSignupEnabled : Bool) (turnstileSiteKey turnstileSecret : Option String) : Bool :=
  if publicSignupEnabled then isSomeNonempty turnstileSiteKey && isSomeNonempty turnstileSecret
  else true
/-- Absent public URL is fine; a present one must be `validPublicUrl`. -/
def publicUrlOk : Option String → Bool
  | none => true
  | some u => validPublicUrl u
/-- Build a config iff all rules hold; `mode`/`os` required, no defaults. -/
def mkServerConfig (mode : DevMode) (os : PathOs)
    (setupToken publicUrl : Option String) (trustProxy publicSignupEnabled : Bool)
    (turnstileSiteKey turnstileSecret : Option String) (dataDir : String) : Option ServerConfig :=
  if prodTokenOk mode setupToken &&
      signupOk publicSignupEnabled turnstileSiteKey turnstileSecret &&
      publicUrlOk publicUrl && validDataDir os dataDir then
    some ⟨mode, setupToken, publicUrl, trustProxy, publicSignupEnabled,
      turnstileSiteKey, turnstileSecret, dataDir⟩
  else none
/-- Master soundness: on success, fields are exact input passthroughs
and every validation predicate holds. -/
theorem mkServerConfig_sound {mode : DevMode} {os : PathOs}
    {setupToken publicUrl : Option String} {trustProxy publicSignupEnabled : Bool}
    {turnstileSiteKey turnstileSecret : Option String} {dataDir : String} {c : ServerConfig}
    (h : mkServerConfig mode os setupToken publicUrl trustProxy publicSignupEnabled
      turnstileSiteKey turnstileSecret dataDir = some c) :
    c.mode = mode ∧ c.setupToken = setupToken ∧ c.publicUrl = publicUrl ∧ c.trustProxy = trustProxy ∧
    c.publicSignupEnabled = publicSignupEnabled ∧ c.turnstileSiteKey = turnstileSiteKey ∧
    c.turnstileSecret = turnstileSecret ∧ c.dataDir = dataDir ∧ prodTokenOk mode setupToken = true ∧
    signupOk publicSignupEnabled turnstileSiteKey turnstileSecret = true ∧
    publicUrlOk publicUrl = true ∧ validDataDir os dataDir = true := by
  by_cases hc : (prodTokenOk mode setupToken &&
      signupOk publicSignupEnabled turnstileSiteKey turnstileSecret &&
      publicUrlOk publicUrl && validDataDir os dataDir) = true
  · have hceq : mkServerConfig mode os setupToken publicUrl trustProxy
        publicSignupEnabled turnstileSiteKey turnstileSecret dataDir =
        some ⟨mode, setupToken, publicUrl, trustProxy, publicSignupEnabled,
          turnstileSiteKey, turnstileSecret, dataDir⟩ := by
      simp [mkServerConfig, hc]
    rw [hceq] at h
    injection h with hc'
    subst hc'
    simp only [Bool.and_eq_true] at hc
    obtain ⟨⟨⟨h1, h2⟩, h3⟩, h4⟩ := hc
    exact ⟨rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, h1, h2, h3, h4⟩
  · simp [mkServerConfig, hc] at h
/-- Converse: all predicates holding implies successful construction. -/
theorem mkServerConfig_some_of {mode : DevMode} {os : PathOs}
    {setupToken publicUrl : Option String} {trustProxy publicSignupEnabled : Bool} {turnstileSiteKey turnstileSecret : Option String} {dataDir : String}
    (hprod : prodTokenOk mode setupToken = true)
    (hsignup : signupOk publicSignupEnabled turnstileSiteKey turnstileSecret = true)
    (hurl : publicUrlOk publicUrl = true) (hdir : validDataDir os dataDir = true) :
    mkServerConfig mode os setupToken publicUrl trustProxy publicSignupEnabled
      turnstileSiteKey turnstileSecret dataDir =
    some ⟨mode, setupToken, publicUrl, trustProxy, publicSignupEnabled,
      turnstileSiteKey, turnstileSecret, dataDir⟩ := by
  simp [mkServerConfig, hprod, hsignup, hurl, hdir]
/-- A `ServerConfig` carrying its proof of prod mode. -/
structure ProdConfig extends ServerConfig where
  mode_prod : mode = DevMode.prod
/-- A prod config can never be the dev tag — by the carried proof. -/
theorem prod_never_dev : ∀ c : ProdConfig, c.mode ≠ DevMode.devInsecure := by
  intro c hdev; rw [c.mode_prod] at hdev; exact absurd hdev (by decide)
/-- Wrap an already-prod config; the proof argument is the only way in. -/
def toProdConfig (c : ServerConfig) (h : c.mode = DevMode.prod) : ProdConfig := ⟨c, h⟩
/-- Signup actually configured: flag on, both keys present nonempty. -/
def publicSignupConfigured (c : ServerConfig) : Bool :=
  c.publicSignupEnabled && isSomeNonempty c.turnstileSiteKey && isSomeNonempty c.turnstileSecret
theorem publicSignupConfigured_sound {c : ServerConfig}
    (h : publicSignupConfigured c = true) :
    c.publicSignupEnabled = true ∧ (∃ s, c.turnstileSiteKey = some s ∧ s ≠ "") ∧
    (∃ s, c.turnstileSecret = some s ∧ s ≠ "") := by
  simp only [publicSignupConfigured, Bool.and_eq_true] at h
  obtain ⟨⟨hen, hk⟩, hs⟩ := h
  exact ⟨hen, isSomeNonempty_iff.mp hk, isSomeNonempty_iff.mp hs⟩
/-- Audit: stored mode is exactly the explicit `mode` input (no path here
manufactures `devInsecure`/`prod` from anything else). -/
theorem dev_mode_explicit {mode : DevMode} {os : PathOs}
    {setupToken publicUrl : Option String} {trustProxy publicSignupEnabled : Bool} {turnstileSiteKey turnstileSecret : Option String} {dataDir : String} {c : ServerConfig}
    (h : mkServerConfig mode os setupToken publicUrl trustProxy publicSignupEnabled
      turnstileSiteKey turnstileSecret dataDir = some c) : c.mode = mode :=
  (mkServerConfig_sound h).1
/-- General form: prod with no setup token never constructs. -/
theorem prod_requires_token {os : PathOs} {publicUrl : Option String}
    {trustProxy publicSignupEnabled : Bool}
    {turnstileSiteKey turnstileSecret : Option String} {dataDir : String} :
    mkServerConfig .prod os none publicUrl trustProxy publicSignupEnabled
      turnstileSiteKey turnstileSecret dataDir = none := by
  simp [mkServerConfig, prodTokenOk, isSomeNonempty]
/-- General form: enabled signup with no site key never constructs. -/
theorem signup_requires_turnstile {mode : DevMode} {os : PathOs}
    {setupToken publicUrl : Option String} {trustProxy : Bool}
    {turnstileSecret : Option String} {dataDir : String} :
    mkServerConfig mode os setupToken publicUrl trustProxy true none
      turnstileSecret dataDir = none := by
  simp [mkServerConfig, signupOk, isSomeNonempty]
/-- General form: enabled signup with no secret never constructs. -/
theorem signup_requires_turnstile_secret {mode : DevMode} {os : PathOs}
    {setupToken publicUrl : Option String} {trustProxy : Bool}
    {turnstileSiteKey : Option String} {dataDir : String} :
    mkServerConfig mode os setupToken publicUrl trustProxy true turnstileSiteKey
      none dataDir = none := by
  simp [mkServerConfig, signupOk, isSomeNonempty]
/-- Success form: an enabled constructed config is signup-configured. -/
theorem signup_configured_of_some {mode : DevMode} {os : PathOs}
    {setupToken publicUrl : Option String} {trustProxy publicSignupEnabled : Bool} {turnstileSiteKey turnstileSecret : Option String} {dataDir : String} {c : ServerConfig}
    (h : mkServerConfig mode os setupToken publicUrl trustProxy publicSignupEnabled
      turnstileSiteKey turnstileSecret dataDir = some c)
    (hen : c.publicSignupEnabled = true) : publicSignupConfigured c = true := by
  obtain ⟨-, -, -, -, hflag, hkey, hsecret, -, -, hsignup, -, -⟩ := mkServerConfig_sound h
  rw [← hflag, ← hkey, ← hsecret] at hsignup
  simp [signupOk, hen] at hsignup
  obtain ⟨hk, hs⟩ := hsignup
  simp [publicSignupConfigured, hen, hk, hs]
/-- Success form: a configured public URL is a valid https origin. -/
theorem publicUrl_https_of_mkServerConfig_some {mode : DevMode} {os : PathOs}
    {setupToken publicUrl : Option String} {trustProxy publicSignupEnabled : Bool} {turnstileSiteKey turnstileSecret : Option String} {dataDir : String} {c : ServerConfig} {u : String}
    (h : mkServerConfig mode os setupToken publicUrl trustProxy publicSignupEnabled
      turnstileSiteKey turnstileSecret dataDir = some c) (hu : c.publicUrl = some u) :
    ∃ o, OriginPolicy.parseOrigin u = some o ∧ o.scheme = "https" ∧
      OriginPolicy.validOrigin o = true := by
  obtain ⟨-, -, hurlfield, -, -, -, -, -, -, -, hurlok, -⟩ := mkServerConfig_sound h
  have hinput : publicUrl = some u := by rw [← hurlfield]; exact hu
  rw [hinput] at hurlok
  exact validPublicUrl_sound hurlok
/-- Resolve the WebAuthn RP origin. Configured `publicUrl` wins outright (hosts
ignored — the spoof fix); else forwarded host iff `trustProxy`, else request host. -/
def rpResolution (c : ServerConfig) (requestHost : String) (forwardedHost : Option String) :
    Option OriginPolicy.Origin :=
  match c.publicUrl with
  | some u => OriginPolicy.parseOrigin u
  | none => if c.trustProxy then
      (forwardedHost.map OriginPolicy.parseOrigin).getD (OriginPolicy.parseOrigin requestHost)
    else OriginPolicy.parseOrigin requestHost
/-- With a public URL, resolution ignores both host arguments. -/
theorem rp_from_publicUrl_ignores_host {c : ServerConfig} {u : String}
    {requestHost : String} {forwardedHost : Option String} (hu : c.publicUrl = some u) :
    rpResolution c requestHost forwardedHost = OriginPolicy.parseOrigin u := by
  simp [rpResolution, hu]
theorem rp_uses_forwardedHost_when_trusted {c : ServerConfig} {fh requestHost : String}
    {forwardedHost : Option String} (hu : c.publicUrl = none)
    (ht : c.trustProxy = true) (hf : forwardedHost = some fh) :
    rpResolution c requestHost forwardedHost = OriginPolicy.parseOrigin fh := by
  simp [rpResolution, hu, ht, hf]
theorem rp_falls_back_to_requestHost_when_no_forwarded {c : ServerConfig}
    {requestHost : String} {forwardedHost : Option String}
    (hu : c.publicUrl = none) (ht : c.trustProxy = true) (hf : forwardedHost = none) :
    rpResolution c requestHost forwardedHost = OriginPolicy.parseOrigin requestHost := by
  simp [rpResolution, hu, ht, hf]
theorem rp_ignores_forwardedHost_when_untrusted {c : ServerConfig}
    {requestHost : String} {forwardedHost : Option String}
    (hu : c.publicUrl = none) (ht : c.trustProxy = false) :
    rpResolution c requestHost forwardedHost = OriginPolicy.parseOrigin requestHost := by
  simp [rpResolution, hu, ht]
/-- Any resolved origin is valid. -/
theorem rpResolution_sound {c : ServerConfig} {requestHost : String}
    {forwardedHost : Option String} {o : OriginPolicy.Origin}
    (h : rpResolution c requestHost forwardedHost = some o) :
    OriginPolicy.validOrigin o = true := by
  cases hu : c.publicUrl with
  | some u => rw [rp_from_publicUrl_ignores_host hu] at h; exact OriginPolicy.parseOrigin_valid_sound h
  | none =>
      cases ht : c.trustProxy with
      | false => rw [rp_ignores_forwardedHost_when_untrusted hu ht] at h; exact OriginPolicy.parseOrigin_valid_sound h
      | true =>
          cases hf : forwardedHost with
          | some fh => rw [rp_uses_forwardedHost_when_trusted hu ht hf] at h; exact OriginPolicy.parseOrigin_valid_sound h
          | none => rw [rp_falls_back_to_requestHost_when_no_forwarded hu ht hf] at h; exact OriginPolicy.parseOrigin_valid_sound h
/-- Capstone: constructed config + public URL resolves (any hosts) to
that URL's https origin. -/
theorem rpResolution_https_of_mkServerConfig_some {mode : DevMode} {os : PathOs}
    {setupToken publicUrl : Option String} {trustProxy publicSignupEnabled : Bool} {turnstileSiteKey turnstileSecret : Option String} {dataDir : String} {c : ServerConfig} {u requestHost : String} {forwardedHost : Option String}
    (h : mkServerConfig mode os setupToken publicUrl trustProxy publicSignupEnabled
      turnstileSiteKey turnstileSecret dataDir = some c) (hu : c.publicUrl = some u) :
    ∃ o, rpResolution c requestHost forwardedHost = some o ∧ o.scheme = "https" ∧
      OriginPolicy.validOrigin o = true := by
  obtain ⟨o, ho, hscheme, hvalid⟩ := publicUrl_https_of_mkServerConfig_some h hu
  exact ⟨o, by rw [rp_from_publicUrl_ignores_host hu, ho], hscheme, hvalid⟩
/-! Concrete kernel-decidable checks (no `parseOrigin`: `splitOn` is not
kernel-reducible, see module TODO). -/
example : mkServerConfig .prod .unix (some "t") none false false none none "/d" =
    some ⟨.prod, some "t", none, false, false, none, none, "/d"⟩ := by decide
example : mkServerConfig .prod .unix none none false false none none "/d" = none := by decide
example : mkServerConfig .devInsecure .unix none none false false none none "/d" =
    some ⟨.devInsecure, none, none, false, false, none, none, "/d"⟩ := by decide
example : mkServerConfig .devInsecure .unix none none false true none none "/d" = none := by decide
example : mkServerConfig .devInsecure .unix none none false true (some "k") (some "s") "/d" =
    some ⟨.devInsecure, none, none, false, true, some "k", some "s", "/d"⟩ := by decide
example : mkServerConfig .devInsecure .unix none none false false none none "rel" = none := by decide
end Rc.Config
