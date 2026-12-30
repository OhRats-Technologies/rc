import Rc.OAuthTypes

/-!
# Rc.OAuthMcp: OAuth 2.1 state machine (codes, families, grants, scopes) & gates

Pure state transitions over `OAuthTypes`. State mutations happen only inside the
server's single state mutex with atomic durable persistence before commit.
-/
namespace Rc.OAuthMcp

def findClient (st : OAuthState) (cid : String) : Option OAuthClient :=
  st.clients.find? fun c => decide (c.id = cid)

def redirectAllowed (c : OAuthClient) (uri : String) : Bool :=
  decide (uri ∈ c.redirectUris)

def validClientName (n : String) : Bool :=
  decide (n.length ≤ 64) &&
  !(n.toList.any fun c =>
    decide (c.toNat < 32 || c.toNat = 127 ||
      (0x202A ≤ c.toNat ∧ c.toNat ≤ 0x202E) || (0x2066 ≤ c.toNat ∧ c.toNat ≤ 0x2069) ||
      c.toNat = 0x200E || c.toNat = 0x200F || c.toNat = 0xFEFF))

def registerClient (st : OAuthState) (freshId name : String) (redirectUris : List String) (now : WallMs) :
    Except String (OAuthState × OAuthClient) :=
  if !validClientName name then .error "invalid_client_metadata"
  else if freshId.isEmpty || redirectUris.isEmpty then .error "invalid_redirect_uri"
  else if !redirectUris.all validRedirectUri then .error "invalid_redirect_uri"
  else
    let c : OAuthClient := ⟨"cli-" ++ freshId, name, redirectUris, now⟩
    .ok ({ st with clients := c :: st.clients }, c)

def selectLifetime (pol : OAuthPolicy) (label : String) : Option Nat :=
  let l := if label.isEmpty then pol.defaultLifetimeLabel else label
  (pol.lifetimes.find? fun p => decide (p.1 = l)).map Prod.snd

def putRequest (st : OAuthState) (r : OAuthRequest) : OAuthState :=
  { st with requests := r :: st.requests.filter fun x => decide (x.id ≠ r.id) }

/-- Take (consume by removal) a pending request only if owned by `uid` and unexpired. -/
def takeRequest (st : OAuthState) (reqId uid : String) (now : WallMs) :
    OAuthState × Option OAuthRequest :=
  match st.requests.find? fun r => decide (r.id = reqId ∧ r.userId = uid) with
  | none => (st, none)
  | some r =>
      let rest := st.requests.filter fun x => decide (x.id ≠ reqId)
      if now.ms ≥ r.expiresAt.ms then ({ st with requests := rest }, none)
      else ({ st with requests := rest }, some r)

def grantStatusActive : GrantStatus → Bool
  | .active => true | .revoked => false

def grantActive (gs : List McpGrantRecord) (grantId : String) (now : WallMs) : Bool :=
  match gs.find? fun r => decide (r.grant.id = grantId) with
  | none => false
  | some r => grantStatusActive r.status && Permit.notExpired now r.grant.expiresAt

def grantExpiresOf (gs : List McpGrantRecord) (grantId : String) : Option WallMs :=
  (gs.find? fun r => decide (r.grant.id = grantId)).bind fun r => r.grant.expiresAt

def putGrant (st : OAuthState) (r : McpGrantRecord) : OAuthState :=
  { st with grants := r :: st.grants.filter fun x => decide (x.grant.id ≠ r.grant.id) }

def capExp (base dur : Nat) (maxExp : Option WallMs) : WallMs :=
  match maxExp with
  | some m => ⟨min (base + dur) m.ms⟩
  | none => ⟨base + dur⟩

def issueAuthCode (pol : OAuthPolicy) (st : OAuthState) (now : WallMs) (codeTok : String)
    (c : AuthCode) : Except String OAuthState :=
  if codeTok.isEmpty || c.userId.isEmpty || c.clientId.isEmpty || c.challenge.isEmpty then
    .error "invalid_authorize_params"
  else if c.resource ≠ mcpResource pol then .error "invalid_target"
  else if (findClient st c.clientId).isNone then .error "unknown_client"
  else if !decide (c.cap = Cap.mcpObserve ∨ c.cap = Cap.mcpTerminal) then .error "invalid_scope"
  else
    let c' := { c with expiresAt := ⟨now.ms + pol.codeTtl.ms⟩ }
    .ok { st with codes := (codeTok, .active c') :: st.codes }

def consumeCode (cs : List (String × AuthCodeState)) (code : String) :
    List (String × AuthCodeState) :=
  cs.map fun p => if p.1 = code then (p.1, .consumed) else p

/-- Pure guard for authorization-code exchange. -/
def checkAuthCode (pol : OAuthPolicy) (st : OAuthState) (now : WallMs)
    (clientId redirectUri verifier resource : String) (ac : AuthCode) : Except String Unit :=
  if ac.clientId ≠ clientId then .error "invalid_grant"
  else if ac.redirectUri ≠ redirectUri then .error "invalid_grant"
  else if ac.resource ≠ resource || resource ≠ mcpResource pol then .error "invalid_target"
  else if ac.expiresAt.ms ≤ now.ms then .error "invalid_grant"
  else if !grantActive st.grants ac.grantId now then .error "invalid_grant"
  else if !WebAuthn.verifyPkceS256 verifier ac.challenge then .error "invalid_grant"
  else .ok ()

def exchangeAuthCode (pol : OAuthPolicy) (st : OAuthState) (now : WallMs)
    (code clientId redirectUri verifier resource famId accessTok refreshTok : String) :
    OAuthState × Except String TokenFamily :=
  match (st.codes.find? fun p => decide (p.1 = code)).map Prod.snd with
  | some (.active ac) =>
      match checkAuthCode pol st now clientId redirectUri verifier resource ac with
      | .error e => ({ st with codes := consumeCode st.codes code }, .error e)
      | .ok _ =>
          let ge := grantExpiresOf st.grants ac.grantId
          let fam : TokenFamily :=
            ⟨famId, ac.userId, clientId, ac.grantId, ac.resource, ac.scope, ac.cap,
              hashTok accessTok, capExp now.ms pol.accessTtl.ms ge,
              hashTok refreshTok, capExp now.ms pol.refreshTtl.ms ge, ge,
              [], false⟩
          let st' : OAuthState := { st with
            codes := consumeCode st.codes code
            families := fam :: st.families }
          (st', .ok fam)
  | _ => (st, .error "invalid_grant")

def revokeFamily (st : OAuthState) (famId : String) : OAuthState :=
  { st with families := st.families.map fun f =>
      if f.id = famId then { f with revoked := true } else f }

inductive RefreshError where
  | invalidGrant | invalidClient | invalidTarget
  | familyRevoked | grantOrUserRevoked | reuseDetected
deriving DecidableEq, Repr

def refreshErrorWire : RefreshError → String
  | .invalidClient => "invalid_client"
  | .invalidTarget => "invalid_target"
  | _ => "invalid_grant"

def revokeOnRefreshError : RefreshError → Bool
  | .familyRevoked | .grantOrUserRevoked | .reuseDetected => true
  | _ => false

/-- Pure refresh guard (`fam` found by presented refresh hash). -/
def checkRefresh (pol : OAuthPolicy) (st : OAuthState) (now : WallMs)
    (clientId resource presentedRefresh : String) (fam : TokenFamily)
    (activeUsers : List String) : Except RefreshError Unit :=
  let h := hashTok presentedRefresh
  if decide (h ∈ fam.usedRefreshHashes) then .error .reuseDetected
  else if fam.clientId ≠ clientId then .error .invalidClient
  else if fam.resource ≠ resource || resource ≠ mcpResource pol then .error .invalidTarget
  else if fam.revoked then .error .familyRevoked
  else if !(activeUsers.contains fam.userId) || !grantActive st.grants fam.grantId now then
    .error .grantOrUserRevoked
  else if fam.refreshExp.ms ≤ now.ms then .error .invalidGrant
  else .ok ()

def rotateRefreshWithRevoke (pol : OAuthPolicy) (st : OAuthState) (now : WallMs)
    (clientId resource presentedRefresh newAccess newRefresh : String)
    (activeUsers : List String) : OAuthState × Except String TokenFamily :=
  let h := hashTok presentedRefresh
  match st.families.find? fun f => decide (f.refreshHash = h ∨ h ∈ f.usedRefreshHashes) with
  | none => (st, .error "invalid_grant")
  | some fam =>
      match checkRefresh pol st now clientId resource presentedRefresh fam activeUsers with
      | .error e =>
          let st' := if revokeOnRefreshError e then revokeFamily st fam.id else st
          (st', .error (refreshErrorWire e))
      | .ok _ =>
          let updated : TokenFamily :=
            { fam with
              accessHash := hashTok newAccess
              accessExp := capExp now.ms pol.accessTtl.ms fam.grantExp
              refreshHash := hashTok newRefresh
              refreshExp := capExp now.ms pol.refreshTtl.ms fam.grantExp
              usedRefreshHashes := fam.refreshHash :: fam.usedRefreshHashes }
          let st' : OAuthState :=
            { st with families := st.families.map fun f => if f.id = fam.id then updated else f }
          (st', .ok updated)

/-- RFC 7009 revocation by token value + client_id (idempotent for unknown tokens). -/
def revokeToken (st : OAuthState) (clientId token : String) : OAuthState :=
  let h := hashTok token
  { st with families := st.families.map fun f =>
      if f.clientId = clientId && (f.accessHash = h || f.refreshHash = h) then { f with revoked := true } else f }

def revokeGrant (st : OAuthState) (grantId userId : String) : OAuthState :=
  let grants' := st.grants.map fun r =>
    if r.grant.id = grantId && r.grant.userId = userId then { r with status := .revoked } else r
  let fams' := st.families.map fun f =>
    if f.grantId = grantId then { f with revoked := true } else f
  { st with grants := grants', families := fams' }

def revokeUser (st : OAuthState) (userId : String) : OAuthState :=
  let grants' := st.grants.map fun r =>
    if r.grant.userId = userId then { r with status := .revoked } else r
  let fams' := st.families.map fun f =>
    if f.userId = userId then { f with revoked := true } else f
  { st with grants := grants', families := fams' }

def verifyAccess (st : OAuthState) (now : WallMs) (resource accessTok : String) : Option TokenFamily :=
  let h := hashTok accessTok
  st.families.find? fun f =>
    decide (!f.revoked ∧ f.accessHash = h ∧ now.ms < f.accessExp.ms ∧ f.resource = resource) &&
    grantActive st.grants f.grantId now

/-! ### Core Theorems -/

theorem expired_access_rejected {st : OAuthState} {now : WallMs} {res tok : String}
    {f : TokenFamily} (hv : verifyAccess st now res tok = some f) :
    f.revoked = false ∧ now.ms < f.accessExp.ms ∧ f.resource = res := by
  unfold verifyAccess at hv
  have hpred := List.find?_some hv
  simp only [decide_eq_true_eq, Bool.and_eq_true] at hpred
  grind

theorem verifyAccess_resource_bound {st : OAuthState} {now : WallMs} {res tok : String}
    {f : TokenFamily} (hv : verifyAccess st now res tok = some f) : f.resource = res :=
  (expired_access_rejected hv).2.2

theorem verifyAccess_grant_active {st : OAuthState} {now : WallMs} {res tok : String}
    {f : TokenFamily} (hv : verifyAccess st now res tok = some f) :
    grantActive st.grants f.grantId now = true := by
  unfold verifyAccess at hv
  have hpred := List.find?_some hv
  simp only [decide_eq_true_eq, Bool.and_eq_true] at hpred
  exact hpred.2

end Rc.OAuthMcp
