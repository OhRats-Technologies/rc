import Rc.Core
import Rc.Http
import Rc.Json
import Rc.Lock
import Rc.LockChain
import Rc.Auth
import Rc.Domain
import Rc.OAuthMcp
import Rc.Flows
import Rc.Tui

/-!
# Rc.ServerTypes: Pure shared server state, fresh-pool draws, and Principal types

Dependency-free of IO handler modules (`ServerRoutes`, `ServerStore`, etc.) so all
server modules can import this without cycles.
-/
namespace Rc.ServerTypes

/-- Fresh CSPRNG hex pool: every secret/identifier draw pops a distinct element.
The IO shell populates `pool` with independent `freshBytes` draws per request. -/
def drawFresh (pool : List String) : String × List String :=
  match pool with
  | x :: xs => (x, xs)
  | [] => ("", [])

theorem drawFresh_not_mem_tail {pool : List String} (h : pool.Nodup) :
    (drawFresh pool).1 ∉ (drawFresh pool).2 := by
  cases pool with
  | nil => intro hm; cases hm
  | cons x xs => exact (List.nodup_cons.mp h).1

theorem drawFresh_pair_distinct {pool : List String} (h : pool.Nodup) (hp : 2 ≤ pool.length) :
    (drawFresh pool).1 ≠ (drawFresh (drawFresh pool).2).1 := by
  cases pool with
  | nil => simp at hp
  | cons x xs =>
      have hx : x ∉ xs := (List.nodup_cons.mp h).1
      cases xs with
      | nil => simp at hp
      | cons y ys =>
          change x ≠ y
          intro heq
          exact hx (by rw [heq]; exact List.mem_cons_self)

private def insertNoDup (x : String) (l : List String) : List String :=
  if l.contains x then l else x :: l

private theorem insertNoDup_nodup {x : String} {l : List String} (hl : l.Nodup) :
    (insertNoDup x l).Nodup := by
  unfold insertNoDup
  split
  · exact hl
  · rename_i hnot
    refine List.nodup_cons.mpr ⟨?_, hl⟩
    intro hx
    exact hnot (by simpa using hx)

/-- De-duplicate a list so output is provably `Nodup` while preserving membership. -/
def dedupStrings (l : List String) : List String :=
  l.foldr insertNoDup []

theorem dedupStrings_nodup (l : List String) : (dedupStrings l).Nodup := by
  unfold dedupStrings
  induction l with
  | nil => exact List.nodup_nil
  | cons x xs ih => exact insertNoDup_nodup ih

/-- Draw two provably distinct secrets (for access/refresh pairs — C5). -/
def drawPair (pool : List String) : (String × String) × List String :=
  let (a, p1) := drawFresh pool
  let (b, p2) := drawFresh p1
  ((a, b), p2)

theorem drawPair_distinct {pool : List String} (h : pool.Nodup) (hp : 2 ≤ pool.length) :
    (drawPair pool).1.1 ≠ (drawPair pool).1.2 := by
  unfold drawPair
  exact drawFresh_pair_distinct h hp

/-- Proof-carrying principal: sum type distinguishes human cookie sessions from
Ed25519 PoP API keys (`session` carries the verified `Session` and raw token). -/
inductive Principal where
  | session (token : String) (sess : Auth.Session)
  | apiKey (key : Auth.ApiKey)

def Principal.userId : Principal → String
  | .session _ s => s.userId
  | .apiKey k => k.userId

/-- Effective capability of principal: human sessions are unscoped (`Cap.owner`
as ceiling, narrowed by workspace role checks at resource boundary); API keys carry their scope cap. -/
def Principal.isHumanSession : Principal → Bool
  | .session .. => true
  | .apiKey _ => false

def Principal.apiCap? : Principal → Option Cap
  | .session .. => none
  | .apiKey k => some k.cap

structure FullState where
  nodeName : String
  publicMode : Bool
  lock : Lock.LockState
  auth : Auth.AuthState
  domain : Domain.DomainState
  oauth : OAuthMcp.OAuthState
  flows : Flows.FlowState
  chains : List LockChain.WorkspaceChain
deriving DecidableEq

def FullState.init (nodeName : String) (publicMode : Bool) : FullState :=
  ⟨nodeName, publicMode, .missing, Auth.AuthState.empty, Domain.DomainState.empty,
    OAuthMcp.OAuthState.empty, Flows.FlowState.empty, []⟩

def findChain (st : FullState) (wsId : String) : Option LockChain.WorkspaceChain :=
  st.chains.find? fun c => decide (c.workspaceId = wsId)

private def activeOnly (st : Auth.AuthState) (p : Principal) : Option Principal :=
  if st.users.any (fun u => decide (u.id = p.userId)) then some p else none

private def hexDecodeBytes (s : String) : Option ByteArray :=
  let hexVal (c : Char) : Option Nat :=
    if '0' ≤ c ∧ c ≤ '9' then some (c.toNat - '0'.toNat)
    else if 'a' ≤ c ∧ c ≤ 'f' then some (10 + c.toNat - 'a'.toNat)
    else if 'A' ≤ c ∧ c ≤ 'F' then some (10 + c.toNat - 'A'.toNat) else none
  let rec go : List Char → List UInt8 → Option ByteArray
    | [], acc => some acc.reverse.toByteArray
    | a :: b :: rest, acc =>
        match hexVal a, hexVal b with
        | some x, some y => go rest ((x * 16 + y).toUInt8 :: acc)
        | _, _ => none
    | _, _ => none
  go s.toList []

private def apiKeyFromHeaders (pol : Auth.AuthPolicy) (st : Auth.AuthState) (now : WallMs)
    (req : Http.Request) : Option Auth.ApiKey := do
  let kid ← Http.getHeader req "x-rc-key-id"
  let tsStr ← Http.getHeader req "x-rc-timestamp"
  let nonce ← Http.getHeader req "x-rc-nonce"
  let sigHex ← Http.getHeader req "x-rc-signature"
  let ts ← tsStr.toNat?
  let sig ← hexDecodeBytes sigHex
  Auth.verifyApiKey pol st now kid (Http.methodString req.method) req.path
    ⟨ts⟩ nonce req.body.toUTF8 sig

/-- Verified principal resolution from cookie session or API-key PoP headers.
Checks user still exists (deleted user's sessions/keys are dead), signs exact
`Http.methodString req.method` and full `req.path` (method + path/query, H1/H5). -/
def resolvePrincipal (pol : Auth.AuthPolicy) (st : Auth.AuthState) (now : WallMs)
    (req : Http.Request) : Option Principal :=
  match Http.getCookie req "rc_session" with
  | some tok =>
      match Auth.verifySession st now tok with
      | some s => activeOnly st (.session tok s)
      | none => none
  | none =>
      match apiKeyFromHeaders pol st now req with
      | some k => activeOnly st (.apiKey k)
      | none => none

/-- TUI frame rows for a specific authenticated user's visible devices only (H2). -/
def tuiForUser (st : FullState) (uid : String) (onlineIds : List String := []) : Tui.TuiState :=
  let devs := (Domain.devicesForUser st.domain uid).map fun d =>
    ⟨d.id, d.name, d.platform, onlineIds.contains d.id, false, "enrolled"⟩
  ⟨st.nodeName, .signedOut st.nodeName, [], devs, 0, [], .none, .normal, ""⟩

/-! ### Theorems -/

theorem methodString_put_is_put : Http.methodString .PUT = "PUT" := rfl

private theorem if_some_eq_some {α : Type} {c : Prop} [Decidable c] {v r : α}
    (h : (if c then some v else none) = some r) : c ∧ v = r := by
  split at h
  · exact ⟨by assumption, Option.some.inj h⟩
  · cases h

private theorem activeOnly_sound {st : Auth.AuthState} {pe r : Principal}
    (h : activeOnly st pe = some r) :
    st.users.any (fun u => decide (u.id = r.userId)) = true := by
  unfold activeOnly at h
  have hp := if_some_eq_some h
  rw [← hp.2]
  exact hp.1

theorem resolvePrincipal_user_active {pol : Auth.AuthPolicy} {st : Auth.AuthState}
    {now : WallMs} {req : Http.Request} {p : Principal}
    (h : resolvePrincipal pol st now req = some p) :
    st.users.any (fun u => decide (u.id = p.userId)) = true := by
  unfold resolvePrincipal at h
  repeat' first | (cases h) | (split at h)
  all_goals first | assumption | exact activeOnly_sound h

theorem resolvePrincipal_none_of_no_auth {pol : Auth.AuthPolicy} {st : Auth.AuthState}
    {now : WallMs} {req : Http.Request}
    (hc : Http.getCookie req "rc_session" = none)
    (h1 : Http.getHeader req "x-rc-key-id" = none)
    (h2 : Http.getHeader req "x-rc-timestamp" = none)
    (h3 : Http.getHeader req "x-rc-nonce" = none)
    (h4 : Http.getHeader req "x-rc-signature" = none) :
    resolvePrincipal pol st now req = none := by
  simp [resolvePrincipal, apiKeyFromHeaders, hc, h1, h2, h3, h4]


end Rc.ServerTypes
