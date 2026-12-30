import Rc.Http
import Rc.Json
import Rc.Form
import Rc.GrantWire
import Rc.LockWire
import Rc.LockChain
import Rc.AuthControl
import Rc.ServerTypes
import Rc.WebPages
/-! # Rc.ServerOAuth: OAuth 2.1/MCP pure HTTP handlers. `pool` = independent CSPRNG hex draws; every secret/id pops a DISTINCT element via `drawFresh (dedupStrings pool)`. -/
namespace Rc.ServerOAuth
open Rc.ServerTypes Rc.Json
private def errResp (status : Nat) (e : String) : Http.Response := Http.jsonResponse status (Json.stringify (.obj [("error", .str e), ("error_description", .str e)]))
private def qs (req : Http.Request) (k : String) : String := (Http.queryParam req k).getD ""
private def isForm (req : Http.Request) : Bool := decide ((((Http.getHeader req "content-type").getD "").splitOn "application/x-www-form-urlencoded").length > 1)
private def htmlEsc (s : String) : String :=
  let esc (c : Char) : String := match c with | '&' => "&amp;" | '<' => "&lt;" | '>' => "&gt;" | '"' => "&quot;" | '\'' => "&#39;" | _ => String.ofList [c]
  String.intercalate "" (s.toList.map esc)
private def hostOfIssuer (iss : String) : String :=
  let rest := match iss.splitOn "://" with | _ :: parts => String.intercalate "://" parts | _ => iss
  let auth := String.ofList (rest.toList.takeWhile fun c => c ≠ '/' && c ≠ '?' && c ≠ '#')
  if auth.startsWith "[" then (auth.splitOn "]").headD "" ++ "]" else String.ofList (auth.toList.takeWhile fun c => c ≠ ':')
private def sessUid : Option Principal → Option String | some (.session _ s) => some s.userId | _ => none
private def ownedWs (st : FullState) (uid : String) : List Domain.Workspace := st.domain.workspaces.filter fun w => Domain.isOwnerIn w uid
private def wsDevices (st : FullState) (wsId : String) : List String := (st.domain.devices.filter fun d => decide (d.workspaceId = wsId)).map Domain.Device.id
private def memberCreds (st : FullState) (u : String) : List (String × ByteArray) :=
  (st.auth.creds.filter fun c => decide (c.userId = u)).map (fun c => (c.credId, c.pubkey)) ++ (st.auth.controlKeys.filter fun c => decide (c.userId = u)).map (fun c => (c.keyId, c.pubkey))
private def headSnap (ch : LockChain.WorkspaceChain) : Lock.Snapshot := match LockChain.chainHead ch with | .locked vs _ _ _ => vs.val | _ => ch.initial
/-- Next snapshot adding `grant` hash to `ws`; existing chain also yields (gen, prevHash), bootstrap (0, ∅) unused. -/
def buildGrantTransition (st : FullState) (grant : Permit.McpGrant) (ws : Domain.Workspace) : Option (Lock.Snapshot × Nat × ByteArray) :=
  match findChain st ws.id with
  | some ch => match LockChain.chainHead ch with
      | .locked vs _ _ gen => some (LockWire.buildSnapshot ws.id ws.members (memberCreds st) (vs.val.mcpHashes ++ [(grant.id, Permit.mcpGrantHash grant)]) (wsDevices st ws.id), gen, Lock.hash vs.val)
      | _ => none
  | none => some (LockWire.buildSnapshot ws.id ws.members (memberCreds st) [(grant.id, Permit.mcpGrantHash grant)] (wsDevices st ws.id), 0, ByteArray.empty)
private def appendAll : LockChain.WorkspaceChain → List Lock.Transition → Option LockChain.WorkspaceChain
  | ch, [] => some ch
  | ch, t :: rest => match LockChain.appendTransition ch t with | .ok ch' => appendAll ch' rest | .error _ => none
private def approveChains (pol : OAuthMcp.OAuthPolicy) (st : FullState) (uid keyId : String) (pubkey : ByteArray) (g : Permit.McpGrant) : List Domain.Workspace → List LockChain.WorkspaceChain → List ByteArray → Option (List LockChain.WorkspaceChain)
  | [], chains, _ => some chains
  | ws :: rest, chains, sigs => match buildGrantTransition st g ws with
      | none => none
      | some (next, gen, prev) => match chains.find? (fun c => decide (c.workspaceId = ws.id)) with
          | none => if (Lock.mkValidSnapshot next).isSome then approveChains pol st uid keyId pubkey g rest (⟨ws.id, next, pol.issuer, hostOfIssuer pol.issuer, []⟩ :: chains) sigs else none
          | some ch => match sigs with
            | [] => none
            | sig :: sigs' => if FFI.ed25519Verify pubkey (Lock.transitionPayload gen prev (Lock.hash next)) sig then
                match LockChain.appendTransition ch ⟨next, prev, uid, keyId, sig, ByteArray.empty, ByteArray.empty⟩ with
                | .ok ch' => approveChains pol st uid keyId pubkey g rest (chains.map fun c => if c.workspaceId = ws.id then ch' else c) sigs'
                | .error _ => none
              else none
private def tokenResp (now : WallMs) (fam : OAuthMcp.TokenFamily) (atk rt : String) : Http.Response :=
  let expIn : Nat := if fam.accessExp.ms ≥ now.ms then (fam.accessExp.ms - now.ms) / 1000 else 0
  Http.jsonResponse 200 (Json.stringify (.obj [("access_token", .str atk), ("token_type", .str "Bearer"), ("expires_in", .num (expIn : Int)), ("refresh_token", .str rt), ("scope", .str fam.scope)]))
def handleMetadata (pol : OAuthMcp.OAuthPolicy) : Http.Response :=
  Http.jsonResponse 200 (Json.stringify (.obj [("issuer", .str pol.issuer), ("authorization_endpoint", .str (pol.issuer ++ "/oauth/authorize")), ("token_endpoint", .str (pol.issuer ++ "/oauth/token")), ("revocation_endpoint", .str (pol.issuer ++ "/oauth/revoke")), ("registration_endpoint", .str (pol.issuer ++ "/oauth/register")), ("response_types_supported", .arr [.str "code"]), ("grant_types_supported", .arr [.str "authorization_code", .str "refresh_token"]), ("code_challenge_methods_supported", .arr [.str "S256"]), ("token_endpoint_auth_methods_supported", .arr [.str "none"]), ("revocation_endpoint_auth_methods_supported", .arr [.str "none"]), ("scopes_supported", .arr [.str OAuthMcp.scopeObserve, .str OAuthMcp.scopeTerminal]), ("authorization_response_iss_parameter_supported", .bool true)]))
def handleProtectedResource (pol : OAuthMcp.OAuthPolicy) : Http.Response :=
  Http.jsonResponse 200 (Json.stringify (.obj [("resource", .str (OAuthMcp.mcpResource pol)), ("authorization_servers", .arr [.str pol.issuer]), ("scopes_supported", .arr [.str OAuthMcp.scopeObserve, .str OAuthMcp.scopeTerminal]), ("bearer_methods_supported", .arr [.str "header"])]))
def handleRegister (_pol : OAuthMcp.OAuthPolicy) (st : FullState) (pool : List String) (now : WallMs) (req : Http.Request) : FullState × Http.Response :=
  match Json.parse req.body with
  | none => (st, errResp 400 "invalid_client_metadata")
  | some j =>
      let appType := (Json.getStr j "application_type").getD ""
      let authMethod := (Json.getStr j "token_endpoint_auth_method").getD ""
      let urisStrict : Bool := match Json.lookup j "redirect_uris" with | some (.arr xs) => xs.all (fun x => match x with | .str _ => true | _ => false) | _ => false
      if !(appType.isEmpty || appType == "native" || appType == "web") || !(authMethod.isEmpty || authMethod == "none") || !urisStrict then (st, errResp 400 "invalid_client_metadata")
      else
        let (freshId, _) := drawFresh (dedupStrings pool)
        match if _pol.maxClients ≤ st.oauth.clients.length then .error "temporarily_unavailable" else OAuthMcp.registerClient st.oauth freshId ((Json.getStr j "client_name").getD "") (Json.getStrs j "redirect_uris") now with
        | .error e => (st, errResp 400 e)
        | .ok (oauth', cl) => ({ st with oauth := oauth' }, Http.jsonResponse 201 (Json.stringify (.obj [("client_id", .str cl.id), ("client_id_issued_at", .num ((now.ms / 1000 : Nat) : Int)), ("client_name", .str cl.name), ("redirect_uris", .arr (cl.redirectUris.map Value.str)), ("application_type", .str (if appType.isEmpty then "native" else appType)), ("token_endpoint_auth_method", .str "none"), ("grant_types", .arr [.str "authorization_code", .str "refresh_token"]), ("response_types", .arr [.str "code"])])))
def handleAuthorize (pol : OAuthMcp.OAuthPolicy) (st : FullState) (pool : List String) (now : WallMs) (req : Http.Request) (pr : Option Principal) : FullState × Http.Response :=
  let cid := qs req "client_id"; let redir := qs req "redirect_uri"; let state := qs req "state"
  match OAuthMcp.findClient st.oauth cid with
  | none => (st, errResp 400 "invalid_request")
  | some cl =>
      if redir.isEmpty || !OAuthMcp.redirectAllowed cl redir then (st, errResp 400 "invalid_request")
      else
        let rerr : String → Http.Response := fun e => Http.redirectResponse (Form.appendQuery redir [("error", e), ("error_description", e), ("state", state), ("iss", pol.issuer)])
        let resource := qs req "resource"; let rawScopes := OAuthMcp.parseScopeTokens (qs req "scope")
        let offered : Option (List String) := if rawScopes.isEmpty then some [OAuthMcp.scopeObserve, OAuthMcp.scopeTerminal] else OAuthMcp.normalizeScopes rawScopes
        if qs req "response_type" != "code" then (st, rerr "unsupported_response_type")
        else if qs req "code_challenge_method" != "S256" || !OAuthMcp.validPkceChallenge (qs req "code_challenge") then (st, rerr "invalid_request")
        else if !resource.isEmpty && resource != OAuthMcp.mcpResource pol then (st, rerr "invalid_target")
        else match offered with
          | none => (st, rerr "invalid_scope")
          | some scopes => match pr with
              | none => (st, Http.redirectResponse ("/login?next=" ++ Form.urlEncode req.path))
              | some (.apiKey _) => (st, errResp 403 "human_session_required")
              | some (.session _ sess) =>
                  let (rid, _) := drawFresh (dedupStrings pool)
                  let r : OAuthMcp.OAuthRequest := ⟨rid, sess.userId, cid, redir, state, qs req "code_challenge", OAuthMcp.mcpResource pol, scopes, ⟨now.ms + pol.requestTtl.ms⟩⟩
                  ({ st with oauth := OAuthMcp.putRequest st.oauth r }, Http.redirectResponse ("/oauth/consent?id=" ++ rid))
def handleConsentForm (pol : OAuthMcp.OAuthPolicy) (st : FullState) (now : WallMs) (req : Http.Request) (pr : Option Principal) : Http.Response :=
  match sessUid pr with
  | none => errResp 401 "human_session_required"
  | some uid => match st.oauth.requests.find? (fun r => decide (r.id = qs req "id")) with
      | none => errResp 404 "not_found"
      | some r =>
          if r.userId != uid then errResp 403 "forbidden"
          else if now.ms ≥ r.expiresAt.ms then errResp 404 "not_found"
          else match st.auth.users.find? (fun u => decide (u.id = uid)), OAuthMcp.findClient st.oauth r.clientId with
            | some u, some cl =>
                Http.mkResponse 200 [("Content-Type", "text/html; charset=utf-8")]
                  (WebPages.renderDocument (.oauthConsent u r.id cl.name r.redirectUri r.scopes pol.lifetimes) pol.issuer)
            | _, _ => errResp 404 "not_found"
private def ownedRequest (st : FullState) (now : WallMs) (uid rid : String) : Except String OAuthMcp.OAuthRequest :=
  match st.oauth.requests.find? (fun r => decide (r.id = rid ∧ r.userId = uid)) with
  | none => if st.oauth.requests.any (fun r => decide (r.id = rid)) then .error "forbidden" else .error "invalid_request"
  | some r => if now.ms ≥ r.expiresAt.ms then .error "invalid_request" else .ok r
def handleConsentPrepare (pol : OAuthMcp.OAuthPolicy) (st : FullState) (pool : List String) (now : WallMs) (req : Http.Request) (pr : Option Principal) : FullState × Http.Response :=
  match sessUid pr with
  | none => (st, errResp 401 "human_session_required")
  | some uid => match Json.parse req.body with
      | none => (st, errResp 400 "invalid_request")
      | some j => match ownedRequest st now uid ((Json.getStr j "requestId").getD "") with
          | .error e => (st, errResp (if e == "forbidden" then 403 else 400) e)
          | .ok r =>
              let audOk : Bool := match Json.getStr j "audience" with | some a => decide (a = "account") | none => true
              let rawSel := Json.getStrs j "scopes"
              let sel : Option (List String) := if rawSel.isEmpty then some [OAuthMcp.scopeObserve] else OAuthMcp.normalizeScopes rawSel
              match sel with
              | none => (st, errResp 400 "invalid_scope")
              | some sel =>
                  if !audOk then (st, errResp 400 "invalid_request")
                  else if !sel.all (fun s => r.scopes.contains s) then (st, errResp 400 "invalid_scope")
                  else match OAuthMcp.selectLifetime pol ((Json.getStr j "lifetime").getD "") with
                    | none => (st, errResp 400 "invalid_request")
                    | some lifeMs =>
                        let owned := ownedWs st uid; let ctrlId := (Json.getStr j "controlClientId").getD ""
                        if (sel.contains OAuthMcp.scopeTerminal) && owned.isEmpty then (st, errResp 403 "owner_required")
                        else match AuthControl.findActiveControlKey st.auth now uid ctrlId with
                          | none => (st, errResp 400 "control_key_required")
                          | some _ =>
                              let (gid, _) := drawFresh (dedupStrings pool)
                              let g : Permit.McpGrant := ⟨2, gid, uid, "account", OAuthMcp.capOfScopes sel, now, some ⟨now.ms + lifeMs⟩⟩
                              if !owned.all (fun ws => (buildGrantTransition st g ws).isSome) then (st, errResp 400 "invalid_lock_chain")
                              else
                                let payloads := owned.filterMap fun ws => match findChain st ws.id with | none => none | some _ => (buildGrantTransition st g ws).map fun t => hexEncode (Lock.transitionPayload t.2.1 t.2.2 (Lock.hash t.1))
                                (st, Http.jsonResponse 200 (Json.stringify (.obj [("grant", GrantWire.encMcpGrant g), ("signaturePayload", .str (hexEncode (Permit.mcpSigPayload g))), ("transitionPayloads", .arr (payloads.map Value.str)), ("grantId", .str gid), ("expiresAt", .num ((now.ms + lifeMs : Nat) : Int))])))
def handleConsentApprove (pol : OAuthMcp.OAuthPolicy) (st : FullState) (pool : List String) (now : WallMs) (req : Http.Request) (pr : Option Principal) : FullState × Http.Response :=
  match sessUid pr with
  | none => (st, errResp 401 "human_session_required")
  | some uid => match Json.parse req.body with
      | none => (st, errResp 400 "invalid_request")
      | some j => match ownedRequest st now uid ((Json.getStr j "requestId").getD "") with
          | .error e => (st, errResp (if e == "forbidden" then 403 else 400) e)
          | .ok r => match Json.lookup j "grant" with
              | none => (st, errResp 400 "invalid_grant")
              | some gj => match GrantWire.decMcpGrant gj with
                  | none => (st, errResp 400 "invalid_grant")
                  | some g =>
                      let sel : List String := if g.cap.terminal then [OAuthMcp.scopeObserve, OAuthMcp.scopeTerminal] else [OAuthMcp.scopeObserve]
                      let lifeMs : Nat := match g.expiresAt with | some e => e.ms - g.issuedAt.ms | none => 0
                      let expOk : Bool := match g.expiresAt with | some e => decide (e.ms = g.issuedAt.ms + lifeMs) | none => false
                      let grantOk : Bool := decide (g.v = 2) && decide (!g.id.isEmpty) && decide (g.userId = r.userId) && decide (g.audience = "account") && decide (g.cap = OAuthMcp.capOfScopes sel) && decide (g.issuedAt.ms ≠ 0) && decide (g.issuedAt.ms ≤ now.ms) && decide (r.expiresAt.ms ≤ g.issuedAt.ms + pol.requestTtl.ms) && decide (0 < lifeMs) && expOk && (pol.lifetimes.any fun p => decide (p.2 = lifeMs)) && sel.all (fun s => r.scopes.contains s) && Permit.notExpired now g.expiresAt
                      let scopesOk : Bool := match Json.lookup j "scopes" with | none => true | some _ => let raw := Json.getStrs j "scopes"; decide ((if raw.isEmpty then [OAuthMcp.scopeObserve] else (OAuthMcp.normalizeScopes raw).getD []) = sel)
                      let lifeOk : Bool := match Json.lookup j "lifetime" with | none => true | some _ => decide (OAuthMcp.selectLifetime pol ((Json.getStr j "lifetime").getD "") = some lifeMs)
                      let ctrlId := (Json.getStr j "controlClientId").getD ""
                      let sigs : Option (List ByteArray) := (Json.getStrs j "transitionSignatures").mapM GrantWire.hexDecode
                      let owned := ownedWs st uid
                      if !grantOk || !scopesOk || !lifeOk then (st, errResp 400 "invalid_grant")
                      else if (sel.contains OAuthMcp.scopeTerminal) && owned.isEmpty then (st, errResp 403 "owner_required")
                      else match AuthControl.findActiveControlKey st.auth now uid ctrlId with
                        | none => (st, errResp 400 "control_key_required")
                        | some ctrl => match GrantWire.hexDecode ((Json.getStr j "signature").getD ""), sigs with
                            | none, _ => (st, errResp 400 "invalid_grant")
                            | _, none => (st, errResp 400 "invalid_grant")
                            | some sig, some tsigs =>
                                if !FFI.ed25519Verify ctrl.pubkey (Permit.mcpSigPayload g) sig then (st, errResp 400 "invalid_grant")
                                else match approveChains pol st uid ctrlId ctrl.pubkey g owned st.chains tsigs with
                                  | none => (st, errResp 400 "invalid_lock_chain")
                                  | some newChains =>
                                      let (oauth1, _) := OAuthMcp.takeRequest st.oauth r.id uid now
                                      let oauth2 := OAuthMcp.putGrant oauth1 ⟨g, ctrl.pubkey, sig, .active⟩
                                      let (codeTok, _) := drawFresh (dedupStrings pool)
                                      let ac : OAuthMcp.AuthCode := ⟨uid, r.clientId, r.challenge, r.redirectUri, r.resource, OAuthMcp.scopesToString sel, OAuthMcp.capOfScopes sel, g.id, ⟨0⟩⟩
                                      match OAuthMcp.issueAuthCode pol oauth2 now codeTok ac with
                                      | .error e => (st, errResp 400 e)
                                      | .ok oauth3 =>
                                          let redir := Form.appendQuery r.redirectUri [("code", codeTok), ("state", r.state), ("iss", pol.issuer)]
                                          ({ st with oauth := oauth3, chains := newChains }, Http.jsonResponse 200 (Json.stringify (.obj [("redirect", .str redir)])))
def handleConsentCancel (pol : OAuthMcp.OAuthPolicy) (st : FullState) (now : WallMs) (req : Http.Request) (pr : Option Principal) : FullState × Http.Response :=
  if req.method ≠ .POST then (st, errResp 405 "method_not_allowed")
  else match sessUid pr with
  | none => (st, errResp 401 "human_session_required")
  | some uid =>
      let jid := match Json.parse req.body with | some j => ((Json.getStr j "requestId").or (Json.getStr j "request_id")).getD "" | none => ""
      let rid := ([qs req "id", qs req "request_id", jid].find? fun s => !s.isEmpty).getD ""
      let (oauth', taken) := OAuthMcp.takeRequest st.oauth rid uid now
      match taken with
      | none => ({ st with oauth := oauth' }, errResp 400 "invalid_request")
      | some r =>
          let redir := Form.appendQuery r.redirectUri [("error", "access_denied"), ("error_description", "access_denied"), ("state", r.state), ("iss", pol.issuer)]
          ({ st with oauth := oauth' }, Http.jsonResponse 200 (Json.stringify (.obj [("redirect", .str redir)])))
def handleToken (pol : OAuthMcp.OAuthPolicy) (st : FullState) (pool : List String) (now : WallMs) (req : Http.Request) (activeUsers : List String) : FullState × Http.Response :=
  if !isForm req then (st, errResp 400 "invalid_request")
  else match Form.parseForm req.body with
    | none => (st, errResp 400 "invalid_request")
    | some ps =>
        let p (k : String) : String := (Form.param ps k).getD ""
        let clientId := p "client_id"
        if clientId.isEmpty then (st, errResp 400 "invalid_client")
        else if p "grant_type" == "authorization_code" then
          let dp := dedupStrings pool; let (famId, p1) := drawFresh dp; let (atk, p2) := drawFresh p1; let (rt, _) := drawFresh p2
          match OAuthMcp.exchangeAuthCode pol st.oauth now (p "code") clientId (p "redirect_uri") (p "code_verifier") (p "resource") famId atk rt with
          | (oauth', .error e) => ({ st with oauth := oauth' }, errResp 400 e)
          | (oauth', .ok fam) => ({ st with oauth := oauth' }, tokenResp now fam atk rt)
        else if p "grant_type" == "refresh_token" then
          let dp := dedupStrings pool; let (atk, p1) := drawFresh dp; let (rt, _) := drawFresh p1
          let (oauth', res) := OAuthMcp.rotateRefreshWithRevoke pol st.oauth now clientId (p "resource") (p "refresh_token") atk rt activeUsers
          match res with
          | .error e => ({ st with oauth := oauth' }, errResp 400 e)
          | .ok fam => ({ st with oauth := oauth' }, tokenResp now fam atk rt)
        else (st, errResp 400 "unsupported_grant_type")
def handleRevoke (st : FullState) (req : Http.Request) : FullState × Http.Response :=
  let formPs := (Form.parseForm req.body).getD []
  let fromJson (k : String) : String := match Json.parse req.body with | some j => (Json.getStr j k).getD "" | none => ""
  let token := let f := (Form.param formPs "token").getD ""; if !f.isEmpty then f else fromJson "token"
  let client := let fl := (Form.param formPs "client_id").getD ""; if !fl.isEmpty then fl else fromJson "client_id"
  let st' := if token.isEmpty || client.isEmpty then st else { st with oauth := OAuthMcp.revokeToken st.oauth client token }
  (st', Http.jsonResponse 200 (Json.stringify (.obj [("revoked", .bool true)])))
def handleGrantDelete (st : FullState) (_now : WallMs) (_req : Http.Request) (pr : Option Principal) (grantId : String) : FullState × Http.Response :=
  match sessUid pr with
  | none => (st, errResp 401 "human_session_required")
  | some uid =>
      -- Revocation stops new tokens; hash leaves chains only via a later passkey-signed snapshot synced by handleWsAuthoritySync (Node also needs unexpired+valid grant).
      let oauth' := OAuthMcp.revokeGrant st.oauth grantId uid
      ({ st with oauth := oauth' }, Http.jsonResponse 200 (Json.stringify (.obj [("revoked", .bool true), ("workspaceIds", .arr ((ownedWs st uid).map (fun w => Value.str w.id)))])))
def handleWsAuthority (st : FullState) (_now : WallMs) (_req : Http.Request) (pr : Option Principal) (wsId : String) (onlineIds : List String) : Http.Response :=
  match sessUid pr with
  | none => errResp 403 "forbidden"
  | some uid =>
      let member : Bool := match Domain.findWorkspace st.domain wsId with | some ws => (Domain.roleIn ws uid).isSome | none => false
      if !member then errResp 403 "forbidden"
      else match findChain st wsId with
        | none => errResp 404 "not_found"
        | some ch =>
            let hs := headSnap ch; let gen := (LockChain.headGenOf (LockChain.chainHead ch)).getD 0
            let parents : List Json.Value := if ch.transitions.isEmpty then [] else
              let parentSnap := match LockChain.foldTransitions (LockChain.chainStart ch) (ch.transitions.take (ch.transitions.length - 1)) with | .locked vs _ _ _ => vs.val | _ => ch.initial
              [.obj [("hash", .str (hexEncode (Lock.hash parentSnap))), ("generation", .num ((gen - 1 : Nat) : Int))]]
            let devs := (st.domain.devices.filter fun d => decide (d.workspaceId = wsId)).map fun d => Json.Value.obj [("id", .str d.id), ("name", .str d.name), ("online", .bool (onlineIds.contains d.id))]
            Http.jsonResponse 200 (Json.stringify (.obj [("hash", .str (hexEncode (Lock.hash hs))), ("generation", .num (gen : Int)), ("parents", .arr parents), ("devices", .arr devs)]))
def handleWsAuthoritySync (st : FullState) (_now : WallMs) (req : Http.Request) (pr : Option Principal) (wsId : String) : FullState × Http.Response :=
  match sessUid pr with
  | none => (st, errResp 403 "forbidden")
  | some uid =>
      let domOwner : Bool := match Domain.findWorkspace st.domain wsId with | some ws => Domain.isOwnerIn ws uid | none => false
      let chainOwner : Bool := match findChain st wsId with | some ch => Lock.isOwner (headSnap ch) uid | none => false
      if !domOwner && !chainOwner then (st, errResp 403 "forbidden")
      else match Json.parse req.body with
        | none => (st, errResp 400 "invalid_request")
        | some j => match ((Json.getArr j "transitions").getD []).mapM LockWire.decTransition with
            | none => (st, errResp 400 "invalid_request")
            | some transitions =>
                let base : Option LockChain.WorkspaceChain := match findChain st wsId with
                  | some ch => some ch
                  | none => match Json.lookup j "initial" with
                      | none => none
                      | some ij => match LockWire.decSnapshot ij with
                          | none => none
                          | some init =>
                              let origin := (Json.getStr j "origin").getD ""; let rpId := (Json.getStr j "rpId").getD ""
                              if decide (init.workspaceId = wsId) && Lock.isOwner init uid && !origin.isEmpty && !rpId.isEmpty && (Lock.mkValidSnapshot init).isSome then some ⟨wsId, init, origin, rpId, []⟩ else none
                match base with
                | none => (st, errResp 400 "invalid_lock_chain")
                | some ch => match appendAll ch transitions with
                    | none => (st, errResp 400 "invalid_lock_chain")
                    | some ch' =>
                        let chains' := if (findChain st wsId).isSome then st.chains.map (fun c => if c.workspaceId = wsId then ch' else c) else ch' :: st.chains
                        ({ st with chains := chains' }, Http.jsonResponse 200 (Json.stringify (.obj [("hash", .str (hexEncode (Lock.hash (headSnap ch')))), ("generation", .num (((LockChain.headGenOf (LockChain.chainHead ch')).getD 0 : Nat) : Int))])))
end Rc.ServerOAuth
