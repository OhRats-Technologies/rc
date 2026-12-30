import Rc.FFI
import Rc.Core
import Rc.Json
import Rc.WebAuthn
import Rc.Permit

/-!
# Rc.OAuthTypes: OAuth 2.1 / PKCE & MCP grant state types and pure validators
-/
namespace Rc.OAuthMcp

def scopeObserve : String := "mcp:observe"
def scopeTerminal : String := "mcp:terminal"

structure OAuthPolicy where
  codeTtl : WallMs
  accessTtl : WallMs
  refreshTtl : WallMs
  issuer : String
  requestTtl : WallMs
  lifetimes : List (String × Nat)
  defaultLifetimeLabel : String
  maxClients : Nat
deriving DecidableEq, Repr

def mcpResource (pol : OAuthPolicy) : String := pol.issuer ++ "/mcp"

structure OAuthClient where
  id : String
  name : String
  redirectUris : List String
  createdAt : WallMs
deriving DecidableEq

structure OAuthRequest where
  id : String
  userId : String
  clientId : String
  redirectUri : String
  state : String
  challenge : String
  resource : String
  scopes : List String
  expiresAt : WallMs
deriving DecidableEq

structure AuthCode where
  userId : String
  clientId : String
  challenge : String
  redirectUri : String
  resource : String
  scope : String
  cap : Cap
  grantId : String
  expiresAt : WallMs
deriving DecidableEq

inductive AuthCodeState where
  | active (c : AuthCode)
  | consumed
deriving DecidableEq

inductive GrantStatus where
  | active | revoked
deriving DecidableEq

structure McpGrantRecord where
  grant : Permit.McpGrant
  controlKey : ByteArray
  sig : ByteArray
  status : GrantStatus
deriving DecidableEq

structure TokenFamily where
  id : String
  userId : String
  clientId : String
  grantId : String
  resource : String
  scope : String
  cap : Cap
  accessHash : ByteArray
  accessExp : WallMs
  refreshHash : ByteArray
  refreshExp : WallMs
  grantExp : Option WallMs
  usedRefreshHashes : List ByteArray
  revoked : Bool
deriving DecidableEq

structure OAuthState where
  clients : List OAuthClient
  codes : List (String × AuthCodeState)
  families : List TokenFamily
  requests : List OAuthRequest
  grants : List McpGrantRecord
deriving DecidableEq

def OAuthState.empty : OAuthState := ⟨[], [], [], [], []⟩

def hashTok (t : String) : ByteArray := FFI.sha256 t.toUTF8

private def splitAux (sep : Char) : List Char → List Char → List (List Char) → List String
  | [], cur, acc => (cur.reverse :: acc).reverse.map String.ofList
  | c :: cs, cur, acc =>
      if c = sep then splitAux sep cs [] (cur.reverse :: acc)
      else splitAux sep cs (c :: cur) acc

private def splitChars (sep : Char) (s : String) : List String :=
  splitAux sep s.toList [] []

private def stripPrefix (pre : String) (s : String) : Option String :=
  let p := pre.toList
  let cs := s.toList
  if p.isPrefixOf cs then some (String.ofList (cs.drop p.length))
  else none

private def noBadUriChars (u : String) : Bool :=
  !(u.toList.any fun c => decide (c.toNat ≤ 32) || (c == '#'))

private def isDigits (s : String) : Bool :=
  !s.isEmpty && s.toList.all (fun c => decide ('0' ≤ c ∧ c ≤ '9'))

private def hostPortMatch (host hp : String) : Bool :=
  decide (hp = host) ||
    match splitChars ':' hp with
    | [h, p] => decide (h = host) && isDigits p
    | _ => false

private def authorityPart (rest : String) : String :=
  String.ofList (rest.toList.takeWhile fun c => c ≠ '/' && c ≠ '?')

/-- Absolute HTTPS URL with non-empty authority, or HTTP loopback only; never
userinfo `@` or fragments. Prevents open redirects and non-loopback cleartext redirects. -/
def validRedirectUri (u : String) : Bool :=
  noBadUriChars u &&
    match stripPrefix "https://" u with
    | some rest =>
        let auth := authorityPart rest
        !auth.isEmpty && !(auth.toList.contains '@')
    | none =>
        match stripPrefix "http://" u with
        | some rest =>
            let auth := authorityPart rest
            !(auth.toList.contains '@') &&
              (hostPortMatch "127.0.0.1" auth || hostPortMatch "localhost" auth || hostPortMatch "[::1]" auth)
        | none => false

private def b64UrlCharOk (c : Char) : Bool :=
  decide ('0' ≤ c ∧ c ≤ '9') || decide ('A' ≤ c ∧ c ≤ 'Z') ||
  decide ('a' ≤ c ∧ c ≤ 'z') || c == '-' || c == '_'

/-- RFC 7636 PKCE code challenge: 43..128 base64url chars (protocol bounds). -/
def validPkceChallenge (s : String) : Bool :=
  decide (43 ≤ s.length ∧ s.length ≤ 128) && s.toList.all b64UrlCharOk

def parseScopeTokens (raw : String) : List String :=
  (splitChars ' ' raw).filter fun s => !s.isEmpty

def normalizeScopes (tokens : List String) : Option (List String) :=
  if !tokens.all (fun s => s == scopeObserve || s == scopeTerminal) then none
  else if tokens.contains scopeTerminal then some [scopeObserve, scopeTerminal]
  else some [scopeObserve]

def scopesToString (scopes : List String) : String :=
  String.intercalate " " scopes

def capOfScopes (scopes : List String) : Cap :=
  if scopes.contains scopeTerminal then Cap.mcpTerminal else Cap.mcpObserve

def mcpToolRequiredCap : String → Option Cap
  | "machines_list"  => some Cap.mcpObserve
  | "process_status" => some Cap.mcpObserve
  | "image_view"     => some Cap.mcpTerminal
  | "process_run"    => some Cap.mcpTerminal
  | "process_input"  => some Cap.mcpTerminal
  | "process_cancel" => some Cap.mcpTerminal
  | _ => none

def mcpToolAllowed (held : Cap) (tool : String) : Bool :=
  match mcpToolRequiredCap tool with
  | some req => Cap.leB req held
  | none => false

/-! ### Pure validator & tool-gate theorems -/

theorem observe_cannot_run :
    mcpToolAllowed Cap.mcpObserve "process_run" = false ∧
    mcpToolAllowed Cap.mcpObserve "process_input" = false ∧
    mcpToolAllowed Cap.mcpObserve "process_cancel" = false ∧
    mcpToolAllowed Cap.mcpObserve "image_view" = false :=
  ⟨rfl, rfl, rfl, rfl⟩

theorem terminal_allows_all_tools :
    mcpToolAllowed Cap.mcpTerminal "machines_list" = true ∧
    mcpToolAllowed Cap.mcpTerminal "process_run" = true ∧
    mcpToolAllowed Cap.mcpTerminal "process_status" = true ∧
    mcpToolAllowed Cap.mcpTerminal "image_view" = true :=
  ⟨rfl, rfl, rfl, rfl⟩

theorem anonymous_no_tools (tool : String) : mcpToolAllowed Cap.bot tool = false := by
  have hreq : ∀ {req : Cap}, mcpToolRequiredCap tool = some req → req.observe = true := by
    intro req hr
    unfold mcpToolRequiredCap at hr
    split at hr <;> cases hr <;> rfl
  unfold mcpToolAllowed
  cases h : mcpToolRequiredCap tool with
  | none => rfl
  | some req =>
      have ho := hreq h
      simp [Cap.leB, Cap.bot, ho]

theorem normalizeScopes_shape {tokens : List String} {out : List String}
    (h : normalizeScopes tokens = some out) :
    out = [scopeObserve] ∨ out = [scopeObserve, scopeTerminal] := by
  unfold normalizeScopes at h
  split at h
  · cases h
  · split at h
    · cases h; exact Or.inr rfl
    · cases h; exact Or.inl rfl

theorem fragment_redirect_rejected (u : String) (h : u.toList.contains '#' = true) :
    validRedirectUri u = false := by
  have hmem : '#' ∈ u.toList := by simpa using h
  have hany : u.toList.any (fun c => decide (c.toNat ≤ 32) || (c == '#')) = true := by
    refine List.any_eq_true.mpr ⟨'#', hmem, ?_⟩
    simp
  simp [validRedirectUri, noBadUriChars, hany]

#guard validRedirectUri "https://example.com/cb"
#guard validRedirectUri "http://127.0.0.1:8787/cb"
#guard !validRedirectUri "http://example.com/cb"
#guard !validRedirectUri "https://127.0.0.1@evil.com/cb"
#guard !validRedirectUri "https://example.com/cb#frag"
#guard validPkceChallenge "0123456789abcdefghijklmnopqrstuvwxyzABCDEFG"

end Rc.OAuthMcp
