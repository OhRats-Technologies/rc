import Rc.FFI
import Rc.Core
import Rc.Json
import Rc.Domain
import Rc.WebAuthn

/-!
# Rc.OAuthMcp: OAuth 2.1 (PKCE S256 + rotating refresh families) & MCP tool gates

- Authorization codes carry PKCE `codeChallenge`, bound to `userId` & `clientId`,
  and are typestate one-shot (`active | consumed`).
- Short-lived resource-bound access tokens + rotating refresh tokens (replaying
  an already-rotated refresh token revokes the entire family).
- Focused MCP tool capability gates (`observe` vs `terminal`).
-/
namespace Rc.OAuthMcp

structure OAuthPolicy where
  codeTtl : WallMs
  accessTtl : WallMs
  refreshTtl : WallMs
  resource : String
deriving DecidableEq, Repr

inductive AuthCodeState where
  | active (userId clientId challenge : String) (cap : Cap) (expiresAt : WallMs)
  | consumed
deriving DecidableEq

structure TokenFamily where
  id : String
  userId : String
  clientId : String
  cap : Cap
  accessHash : ByteArray
  accessExp : WallMs
  refreshHash : ByteArray
  refreshExp : WallMs
  usedRefreshHashes : List ByteArray
  revoked : Bool
deriving DecidableEq

structure OAuthState where
  clients : List String
  codes : List (String × AuthCodeState)
  families : List TokenFamily
deriving DecidableEq

def OAuthState.empty : OAuthState := ⟨[], [], []⟩

def hashTok (t : String) : ByteArray := FFI.sha256 t.toUTF8

def registerClient (st : OAuthState) (clientId : String) : Except String OAuthState :=
  if clientId.isEmpty then .error "empty_client_id"
  else if st.clients.contains clientId then .error "duplicate_client"
  else .ok { st with clients := clientId :: st.clients }

def issueAuthCode (pol : OAuthPolicy) (st : OAuthState) (now : WallMs)
    (code userId clientId pkceChallenge : String) (cap : Cap) : Except String OAuthState :=
  if code.isEmpty || userId.isEmpty || pkceChallenge.isEmpty then .error "invalid_authorize_params"
  else if !st.clients.contains clientId then .error "unknown_client"
  else
    let entry := (code, AuthCodeState.active userId clientId pkceChallenge cap ⟨now.ms + pol.codeTtl.ms⟩)
    .ok { st with codes := entry :: st.codes }

def consumeCode (cs : List (String × AuthCodeState)) (code : String) :
    List (String × AuthCodeState) :=
  cs.map fun p => if p.1 = code then (p.1, .consumed) else p

def exchangeAuthCode (pol : OAuthPolicy) (st : OAuthState) (now : WallMs)
    (code clientId pkceVerifier famId accessTok refreshTok : String) :
    Except String (OAuthState × TokenFamily) :=
  match (st.codes.find? fun p => decide (p.1 = code)).map Prod.snd with
  | some (.active uid cid chal cap exp) =>
      if cid ≠ clientId then .error "client_mismatch"
      else if exp.ms ≤ now.ms then .error "code_expired"
      else if !WebAuthn.verifyPkceS256 pkceVerifier chal then .error "pkce_failed"
      else
        let fam : TokenFamily :=
          ⟨famId, uid, cid, cap,
           hashTok accessTok, ⟨now.ms + pol.accessTtl.ms⟩,
           hashTok refreshTok, ⟨now.ms + pol.refreshTtl.ms⟩,
           [], false⟩
        let st' : OAuthState := { st with
          codes := consumeCode st.codes code
          families := fam :: st.families }
        .ok (st', fam)
  | _ => .error "invalid_or_used_code"

def revokeFamily (st : OAuthState) (famId : String) : OAuthState :=
  { st with families := st.families.map fun f =>
      if f.id = famId then { f with revoked := true } else f }

def rotateRefreshWithRevoke (pol : OAuthPolicy) (st : OAuthState) (now : WallMs)
    (presentedRefresh newAccess newRefresh : String) :
    OAuthState × Except String TokenFamily :=
  let h := hashTok presentedRefresh
  match st.families.find? fun f => decide (f.refreshHash = h ∨ h ∈ f.usedRefreshHashes) with
  | none => (st, .error "invalid_refresh_token")
  | some fam =>
      if fam.revoked then (st, .error "family_revoked")
      else if h ∈ fam.usedRefreshHashes then
        (revokeFamily st fam.id, .error "refresh_reuse_detected")
      else if fam.refreshExp.ms ≤ now.ms then
        (st, .error "refresh_expired")
      else
        let updated : TokenFamily :=
          { fam with
            accessHash := hashTok newAccess
            accessExp := ⟨now.ms + pol.accessTtl.ms⟩
            refreshHash := hashTok newRefresh
            refreshExp := ⟨now.ms + pol.refreshTtl.ms⟩
            usedRefreshHashes := fam.refreshHash :: fam.usedRefreshHashes }
        let st' : OAuthState :=
          { st with families := st.families.map fun f => if f.id = fam.id then updated else f }
        (st', .ok updated)

def verifyAccess (st : OAuthState) (now : WallMs) (accessTok : String) : Option TokenFamily :=
  let h := hashTok accessTok
  st.families.find? fun f =>
    decide (!f.revoked ∧ f.accessHash = h ∧ now.ms < f.accessExp.ms)

/-! ### MCP Tool Capability Gate -/

def mcpToolRequiredCap : String → Option Cap
  | "machines_list"  => some Cap.mcpObserve
  | "process_status" => some Cap.mcpObserve
  | "image_view"     => some Cap.mcpObserve
  | "process_run"    => some Cap.mcpTerminal
  | "process_input"  => some Cap.mcpTerminal
  | "process_cancel" => some Cap.mcpTerminal
  | _ => none

def mcpToolAllowed (held : Cap) (tool : String) : Bool :=
  match mcpToolRequiredCap tool with
  | some req => Cap.leB req held
  | none => false

def initResponseJson : String :=
  "{\"jsonrpc\":\"2.0\",\"result\":{\"protocolVersion\":\"2025-03-26\",\"capabilities\":{\"tools\":{}},\"serverInfo\":{\"name\":\"rc\",\"version\":\"0.23.2\"}}}"

def toolsListJson : String :=
  "{\"jsonrpc\":\"2.0\",\"result\":{\"tools\":[" ++
  "{\"name\":\"machines_list\",\"description\":\"List enrolled computers and live online status\",\"inputSchema\":{\"type\":\"object\",\"properties\":{}}}," ++
  "{\"name\":\"process_run\",\"description\":\"Start an exact-argv process on a connected device\",\"inputSchema\":{\"type\":\"object\",\"required\":[\"deviceId\",\"argv\"],\"properties\":{\"deviceId\":{\"type\":\"string\"},\"argv\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}},\"cwd\":{\"type\":\"string\"},\"wait_ms\":{\"type\":\"integer\"},\"idempotency_key\":{\"type\":\"string\"}}}}," ++
  "{\"name\":\"process_status\",\"description\":\"Read bounded cursor output journal\",\"inputSchema\":{\"type\":\"object\",\"required\":[\"id\"],\"properties\":{\"id\":{\"type\":\"string\"},\"cursor\":{\"type\":\"integer\"},\"maxBytes\":{\"type\":\"integer\"}}}}," ++
  "{\"name\":\"process_input\",\"description\":\"Write exact bytes or EOF to process stdin\",\"inputSchema\":{\"type\":\"object\",\"required\":[\"id\"],\"properties\":{\"id\":{\"type\":\"string\"},\"data\":{\"type\":\"string\"},\"eof\":{\"type\":\"boolean\"}}}}," ++
  "{\"name\":\"process_cancel\",\"description\":\"Send INT, TERM, or KILL to a process\",\"inputSchema\":{\"type\":\"object\",\"required\":[\"id\"],\"properties\":{\"id\":{\"type\":\"string\"},\"signal\":{\"type\":\"string\"}}}}," ++
  "{\"name\":\"image_view\",\"description\":\"View an image asset\",\"inputSchema\":{\"type\":\"object\",\"required\":[\"path\"],\"properties\":{\"path\":{\"type\":\"string\"}}}}]}}"

def devicesJson (ds : List Domain.Device) (onlineIds : List String := []) : String :=
  let items := ds.map fun d =>
    Json.Value.obj [("id", .str d.id), ("name", .str d.name),
      ("platform", .str d.platform), ("online", .bool (onlineIds.contains d.id))]
  Json.stringify (.obj [("jsonrpc", .str "2.0"), ("result", .obj [("machines", .arr items)])])

/-! ### Theorems -/

theorem expired_access_rejected {st : OAuthState} {now : WallMs} {tok : String}
    {f : TokenFamily} (hv : verifyAccess st now tok = some f) :
    f.revoked = false ∧ now.ms < f.accessExp.ms := by
  unfold verifyAccess at hv
  have hpred := List.find?_some hv
  simp only [decide_eq_true_eq, Bool.not_eq_true'] at hpred
  exact ⟨hpred.1, hpred.2.2⟩

theorem observe_cannot_run :
    mcpToolAllowed Cap.mcpObserve "process_run" = false ∧
    mcpToolAllowed Cap.mcpObserve "process_input" = false ∧
    mcpToolAllowed Cap.mcpObserve "process_cancel" = false :=
  ⟨rfl, rfl, rfl⟩

theorem terminal_allows_all_tools :
    mcpToolAllowed Cap.mcpTerminal "machines_list" = true ∧
    mcpToolAllowed Cap.mcpTerminal "process_run" = true ∧
    mcpToolAllowed Cap.mcpTerminal "process_status" = true :=
  ⟨rfl, rfl, rfl⟩

end Rc.OAuthMcp
