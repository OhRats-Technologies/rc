import Rc.FFI
import Rc.Effects
/-!
OAuth 2.0 authorization-code + token lifecycle FSM (`Rc.OAuthLifecycle`): pure transitions over `State {codes, families}`; secrets enter only as caller-supplied verifier/new-hash params, hashes stored.
BUG FIXED vs Go — immortal refresh: the Go refresh path omitted any check that the underlying MCP grant was still live, so refresh tokens rotated forever. Here `refreshRecord`/`refresh` take an explicit `grantLive : Bool` and `grantLive = false` never rotates (never bumps generation). Composition MUST compute `grantLive` from the current MCP grant record (present, unexpired, unrevoked, current Owner authority, in RC Lock) immediately before calling `refresh`; no sibling import (swarm contract), the `Bool` is the seam. Cascade-revoke on grant death (`revokeByGrant`, `revokeFamily … true`) is the second defence, killing access tokens promptly too.
Resource-bound fix: `exchangeCode` requires the `resource` parameter to equal stored `AuthCode.resource` exactly (RFC 8707); empty/missing/different is `.resourceMismatch`, never a wildcard, so codes must be issued with a concrete stored resource.
TODO proofs: SHA-256 collision resistance (`Rc.FFI.sha256` equality ⇒ secret equality) is assumed of the algorithm, not provable here; theorems are about the digest predicates.
TODO (unification): derive `grantLive` from grant record/RC Lock; mint secrets via `Rc.FFI.freshBytes` in the shim; list uniqueness/freshness of hashes/ids is a caller invariant; wire encodings, HTTP/RFC 7009 surface, `State` persistence and cascade triggers live at composition/shim. `introspect` checks family revocation/expiry only (per spec signature) — composition must cascade-revoke on grant death.
-/
namespace Rc.OAuthLifecycle
/-- Access lifetime 15m in ms (`Rc.Time`). -/ def accessLifetimeMs : Time := 15 * 60 * 1000
/-- Refresh lifetime 30d in ms; renewed on each rotation. -/ def refreshLifetimeMs : Time := 30 * 24 * 60 * 60 * 1000
/-- Sentinel "no previous refresh hash yet" (generation 0). -/ def emptyHash : ByteArray := ⟨#[]⟩
/-- Stored authorization code (hash only, never plaintext). -/ structure AuthCode where
  codeHash : ByteArray
  clientId : String
  userId : String
  redirectUri : String
  resource : String
  scopes : List String
  codeChallenge : ByteArray
  expiresAt : Time
  used : Bool
/-- Refresh-token family; `prevRefreshHash` kept one generation for reuse detection. -/ structure TokenFamily where
  id : String
  grantId : String
  clientId : String
  userId : String
  scopes : List String
  accessHash : ByteArray
  refreshHash : ByteArray
  prevRefreshHash : ByteArray
  accessExp : Time
  refreshExp : Time
  revoked : Bool
  generation : Nat
/-- Failures; `.grantDead` is the immortal-refresh fix, `.reuseDetected` accompanies revocation. -/ inductive Err where
  | codeNotFound | codeUsed | codeExpired | pkceMismatch | redirectMismatch | resourceMismatch
  | exchangeRejected | refreshNotFound | refreshMismatch | refreshExpired | refreshRejected
  | familyRevoked | grantDead | reuseDetected
deriving DecidableEq, Repr
/-- Lifecycle state. -/ structure State where
  codes : List AuthCode
  families : List TokenFamily
/-- Family from a successful exchange: access 15m, refresh 30d, generation 0. -/
def newFamily (now : Time) (c : AuthCode) (fid gid : String) (accessHash refreshHash : ByteArray) : TokenFamily :=
  { id := fid, grantId := gid, clientId := c.clientId, userId := c.userId, scopes := c.scopes,
    accessHash := accessHash, refreshHash := refreshHash, prevRefreshHash := emptyHash,
    accessExp := now + accessLifetimeMs, refreshExp := now + refreshLifetimeMs, revoked := false, generation := 0 }
/-- Issue a code (prepend; hash freshness is the caller's invariant). -/ def issueCode (s : State) (c : AuthCode) : State := { s with codes := c :: s.codes }
/-- Drop every code with this hash (exchange consumes the code). -/ def removeCode (h : ByteArray) (codes : List AuthCode) : List AuthCode :=
  codes.filter fun c => !decide (c.codeHash = h)
def findCode (codes : List AuthCode) (h : ByteArray) : Option AuthCode :=
  codes.find? fun c => decide (c.codeHash = h)
def findFamilyByRefresh (p : ByteArray) (fams : List TokenFamily) : Option TokenFamily :=
  fams.find? fun f => decide (f.refreshHash = p)
def findFamilyByPrevRefresh (p : ByteArray) (fams : List TokenFamily) : Option TokenFamily :=
  fams.find? fun f => decide (f.prevRefreshHash = p)
def findFamilyByAccess (p : ByteArray) (fams : List TokenFamily) : Option TokenFamily :=
  fams.find? fun f => decide (f.accessHash = p)
def findFamilyById (fid : String) (fams : List TokenFamily) : Option TokenFamily :=
  fams.find? fun f => decide (f.id = fid)
/-- Replace family with same `id` (recursive, for proofs). -/ def replaceFamily (g : TokenFamily) : List TokenFamily → List TokenFamily
  | [] => []
  | x :: xs => (if decide (x.id = g.id) then g else x) :: replaceFamily g xs
theorem find_mem_true {α : Type} {p : α → Bool} {l : List α} {a : α}
    (h : List.find? p l = some a) : a ∈ l ∧ p a = true := by
  induction l with
  | nil => simp at h
  | cons x xs ih =>
      rw [List.find?_cons] at h
      by_cases hx : p x = true
      · rw [hx] at h; simp only [Option.some.injEq] at h; subst h
        exact ⟨List.mem_cons_self, hx⟩
      · have hx' : p x = false := by cases hp : p x with | false => rfl | true => exact absurd hp hx
        rw [hx'] at h; obtain ⟨hm, ht⟩ := ih h
        exact ⟨List.mem_cons_of_mem x hm, ht⟩
theorem find_filter_not_none {α : Type} {p : α → Bool} (l : List α) :
    List.find? p (l.filter fun x => !p x) = none := by
  induction l with
  | nil => rfl
  | cons x xs ih =>
      by_cases hx : p x = true
      · simp [hx]
      · have hx' : p x = false := by cases hp : p x with | false => rfl | true => exact absurd hp hx
        simp [hx', ih]
theorem findCode_removeCode (h : ByteArray) (codes : List AuthCode) :
    findCode (removeCode h codes) h = none := by
  simp only [findCode, removeCode]
  exact find_filter_not_none codes
theorem mem_replaceFamily {f g : TokenFamily} {fams : List TokenFamily}
    (hg : g.id = f.id) (hf : f ∈ fams) : g ∈ replaceFamily g fams := by
  induction fams with
  | nil => simp at hf
  | cons x xs ih =>
      by_cases hx : x.id = g.id
      · simp [replaceFamily, hx]
      · have hf' : f ∈ xs := by
          cases List.mem_cons.mp hf with
          | inl h => exfalso; apply hx; rw [← h]; exact hg.symm
          | inr h => exact h
        simp [replaceFamily, hx, ih hf']
theorem findFamilyByPrevRefresh_mem {p : ByteArray} {fams : List TokenFamily} {f : TokenFamily}
    (h : findFamilyByPrevRefresh p fams = some f) : f ∈ fams := by
  unfold findFamilyByPrevRefresh at h
  exact (find_mem_true h).1
theorem findFamilyByPrevRefresh_eq {p : ByteArray} {fams : List TokenFamily} {f : TokenFamily}
    (h : findFamilyByPrevRefresh p fams = some f) : f.prevRefreshHash = p := by
  unfold findFamilyByPrevRefresh at h
  exact of_decide_eq_true (find_mem_true h).2
/-- Exchange guard: unused ∧ unexpired ∧ PKCE `sha256 verifier = challenge` ∧ redirect ∧ resource. -/
noncomputable def codeOkB (now : Time) (c : AuthCode) (verifier : ByteArray) (redirectUri resource : String) : Bool :=
  !c.used && decide (now < c.expiresAt) && decide (Rc.FFI.sha256 verifier = c.codeChallenge) &&
  decide (redirectUri = c.redirectUri) && decide (resource = c.resource)
/-- Specific exchange failure (`.exchangeRejected` unreachable). -/
noncomputable def codeErr (now : Time) (c : AuthCode) (verifier : ByteArray) (redirectUri resource : String) : Err :=
  if c.used then .codeUsed else if decide (c.expiresAt ≤ now) then .codeExpired
  else if decide (Rc.FFI.sha256 verifier ≠ c.codeChallenge) then .pkceMismatch
  else if decide (redirectUri ≠ c.redirectUri) then .redirectMismatch
  else if decide (resource ≠ c.resource) then .resourceMismatch else .exchangeRejected
/-- Exchange: success removes the code and creates a family (access 15m / refresh 30d). -/
noncomputable def exchangeCode (s : State) (now : Time) (presentedHash verifier : ByteArray)
    (redirectUri resource : String) (familyId grantId : String) (accessHash refreshHash : ByteArray) :
    Except Err (State × TokenFamily) :=
  match findCode s.codes presentedHash with
  | none => .error .codeNotFound
  | some c =>
      if codeOkB now c verifier redirectUri resource then
        let fam := newFamily now c familyId grantId accessHash refreshHash
        .ok ({ codes := removeCode presentedHash s.codes, families := fam :: s.families }, fam)
      else .error (codeErr now c verifier redirectUri resource)
/-- Single use: consumed code is gone, identical second exchange is `.codeNotFound`. -/
theorem code_single_use {s s' : State} {now : Time} {hcode verifier : ByteArray}
    {redirect resource fid gid : String} {ah rh : ByteArray} {fam : TokenFamily}
    (hok : exchangeCode s now hcode verifier redirect resource fid gid ah rh = .ok (s', fam)) :
    exchangeCode s' now hcode verifier redirect resource fid gid ah rh = .error .codeNotFound := by
  unfold exchangeCode at hok ⊢
  cases hc : findCode s.codes hcode with
  | none => simp [hc] at hok
  | some c =>
      by_cases hb : codeOkB now c verifier redirect resource = true
      · simp [hc, hb] at hok; obtain ⟨h1, -⟩ := hok; subst h1; simp [findCode_removeCode]
      · simp [hc, hb] at hok
/-- Successful exchange guarantees: unused, unexpired, PKCE, redirect, exact resource equality. -/
theorem exchange_ok_conditions {s s' : State} {now : Time} {hcode verifier : ByteArray}
    {redirect resource fid gid : String} {ah rh : ByteArray} {fam : TokenFamily} {c : AuthCode}
    (hfind : findCode s.codes hcode = some c)
    (hok : exchangeCode s now hcode verifier redirect resource fid gid ah rh = .ok (s', fam)) :
    resource = c.resource ∧ redirect = c.redirectUri ∧ Rc.FFI.sha256 verifier = c.codeChallenge ∧
    now < c.expiresAt ∧ c.used = false := by
  by_cases hb : codeOkB now c verifier redirect resource = true
  · simp only [codeOkB, Bool.and_eq_true, decide_eq_true_eq] at hb
    have hu : c.used = false := by
      cases hcu : c.used with
      | false => rfl
      | true => simp [hcu] at hb
    exact ⟨hb.2, hb.1.2, hb.1.1.2, hb.1.1.1.2, hu⟩
  · simp [exchangeCode, hfind, hb] at hok
/-- Rotate both hashes; previous refresh kept, generation +1, refresh renewed to `now + 30d`. -/ def rotateFamily (now : Time) (f : TokenFamily) (newAccess newRefresh : ByteArray) : TokenFamily :=
  { f with accessHash := newAccess, refreshHash := newRefresh, prevRefreshHash := f.refreshHash,
           accessExp := now + accessLifetimeMs, refreshExp := now + refreshLifetimeMs,
           generation := f.generation + 1 }
/-- Reuse: presented = rotated-out previous hash (generation-0 sentinel never counts). -/ def isReuseB (f : TokenFamily) (presented : ByteArray) : Bool :=
  decide (presented = f.prevRefreshHash) && !decide (f.prevRefreshHash = emptyHash)
/-- Rotation guard (revocation/reuse handled first): hash match ∧ unexpired ∧ `grantLive`. -/ def canRotateB (now : Time) (grantLive : Bool) (f : TokenFamily) (presented : ByteArray) : Bool :=
  decide (presented = f.refreshHash) && decide (now < f.refreshExp) && grantLive
/-- Specific refresh failure (`.refreshRejected` unreachable). -/ def refreshErr (now : Time) (grantLive : Bool) (f : TokenFamily) (presented : ByteArray) : Err :=
  if f.revoked then .familyRevoked else if isReuseB f presented then .reuseDetected
  else if decide (presented ≠ f.refreshHash) then .refreshMismatch
  else if decide (f.refreshExp ≤ now) then .refreshExpired
  else if !grantLive then .grantDead else .refreshRejected
/-- Record refresh: replacement family (unchanged except reuse-revocation) × result.
`grantLive` is the composition-supplied live-grant hypothesis (see header). -/
def refreshRecord (now : Time) (grantLive : Bool) (f : TokenFamily) (presented newAccess newRefresh : ByteArray) :
    TokenFamily × Except Err TokenFamily :=
  if f.revoked then (f, .error .familyRevoked)
  else if isReuseB f presented then ({ f with revoked := true }, .error .reuseDetected)
  else if canRotateB now grantLive f presented then
    let f' := rotateFamily now f newAccess newRefresh
    (f', .ok f')
  else (f, .error (refreshErr now grantLive f presented))
theorem refreshRecord_id {now : Time} {grantLive : Bool} {f : TokenFamily} {p na nr : ByteArray} :
    (refreshRecord now grantLive f p na nr).1.id = f.id := by
  by_cases h1 : f.revoked = true <;> by_cases h2 : isReuseB f p = true <;>
    by_cases h3 : canRotateB now grantLive f p = true <;> simp [refreshRecord, h1, h2, h3, rotateFamily]
/-- Immortal-refresh fix (record): `grantLive = false` never yields `.ok`. -/
theorem refreshRecord_false_not_ok {now : Time} {f f' : TokenFamily} {p na nr : ByteArray} :
    (refreshRecord now false f p na nr).2 ≠ .ok f' := by
  intro h
  by_cases h1 : f.revoked = true <;> by_cases h2 : isReuseB f p = true <;>
    by_cases h3 : canRotateB now false f p = true <;> simp_all [refreshRecord, canRotateB]
/-- `grantLive = false` leaves generation unchanged (no rotation). -/
theorem refreshRecord_false_generation {now : Time} {f : TokenFamily} {p na nr : ByteArray} :
    (refreshRecord now false f p na nr).1.generation = f.generation := by
  by_cases h1 : f.revoked = true <;> by_cases h2 : isReuseB f p = true <;>
    by_cases h3 : canRotateB now false f p = true <;> simp_all [refreshRecord, canRotateB]
/-- Rotation advances generation, renews expiries, and witnesses `grantLive = true`. -/
theorem rotation_advances_generation {now : Time} {grantLive : Bool} {f f' : TokenFamily} {p na nr : ByteArray}
    (h : (refreshRecord now grantLive f p na nr).2 = .ok f') :
    f'.generation = f.generation + 1 ∧ f'.prevRefreshHash = f.refreshHash ∧ f'.refreshHash = nr ∧
    f'.accessHash = na ∧ f'.accessExp = now + accessLifetimeMs ∧ f'.refreshExp = now + refreshLifetimeMs ∧
    f'.revoked = f.revoked ∧ grantLive = true := by
  by_cases h1 : f.revoked = true
  · simp [refreshRecord, h1] at h
  · by_cases h2 : isReuseB f p = true
    · simp [refreshRecord, h1, h2] at h
    · by_cases h3 : canRotateB now grantLive f p = true
      · have hf' : f' = rotateFamily now f na nr := by simpa [refreshRecord, h1, h2, h3] using h.symm
        subst hf'
        have hgl : grantLive = true := by
          simp only [canRotateB, Bool.and_eq_true] at h3
          exact h3.2
        exact ⟨rfl, rfl, rfl, rfl, rfl, rfl, rfl, hgl⟩
      · simp [refreshRecord, h1, h2, h3] at h
/-- Reuse (record): previous-generation token ⇒ revoked family + `.reuseDetected`, no rotation. -/
theorem refreshRecord_reuse {now : Time} {grantLive : Bool} {f : TokenFamily} {p na nr : ByteArray}
    (hrev : f.revoked = false) (hreuse : isReuseB f p = true) :
    refreshRecord now grantLive f p na nr = ({ f with revoked := true }, .error .reuseDetected) := by
  simp [refreshRecord, hrev, hreuse]
/-- Apply a record refresh to state (replace by family id). -/
def refreshFound (s : State) (now : Time) (grantLive : Bool) (f : TokenFamily) (p na nr : ByteArray) :
    State × Except Err TokenFamily :=
  let r := refreshRecord now grantLive f p na nr
  ({ s with families := replaceFamily r.1 s.families }, r.2)
/-- State refresh: current hash first, then previous hash (reuse); `grantLive=false` never `.ok`.
Composition derives `grantLive` from the live MCP grant record in RC Lock. -/
def refresh (s : State) (now : Time) (grantLive : Bool) (presented newAccess newRefresh : ByteArray) :
    State × Except Err TokenFamily :=
  match findFamilyByRefresh presented s.families with
  | some f => refreshFound s now grantLive f presented newAccess newRefresh
  | none => match findFamilyByPrevRefresh presented s.families with
      | some f => refreshFound s now grantLive f presented newAccess newRefresh
      | none => (s, .error .refreshNotFound)
/-- Immortal-refresh fix (state): a dead grant never rotates. -/
theorem refresh_requires_live_grant {s : State} {now : Time} {p na nr : ByteArray} {f' : TokenFamily} :
    (refresh s now false p na nr).2 ≠ .ok f' := by
  intro h
  unfold refresh at h
  cases hc1 : findFamilyByRefresh p s.families with
  | some f => simp [hc1, refreshFound] at h; exact refreshRecord_false_not_ok h
  | none =>
      cases hc2 : findFamilyByPrevRefresh p s.families with
      | some f => simp [hc1, hc2, refreshFound] at h; exact refreshRecord_false_not_ok h
      | none => simp [hc1, hc2] at h
/-- Reuse (state): previous-generation hash revokes the family and returns `.reuseDetected`. -/
theorem reuse_revokes_family {s : State} {now : Time} {grantLive : Bool} {p na nr : ByteArray} {f : TokenFamily}
    (hcurr : findFamilyByRefresh p s.families = none) (hprev : findFamilyByPrevRefresh p s.families = some f)
    (hrev : f.revoked = false) (hprevne : f.prevRefreshHash ≠ emptyHash) :
    ∃ f', f' ∈ (refresh s now grantLive p na nr).1.families ∧ f'.id = f.id ∧ f'.revoked = true ∧
      (refresh s now grantLive p na nr).2 = .error .reuseDetected := by
  have heq : f.prevRefreshHash = p := findFamilyByPrevRefresh_eq hprev
  have hreuse : isReuseB f p = true := by
    have hpne : p ≠ emptyHash := by rw [← heq]; exact hprevne
    simp [isReuseB, heq, hpne]
  have hrec := refreshRecord_reuse (now := now) (grantLive := grantLive) (f := f) (p := p) (na := na) (nr := nr) hrev hreuse
  refine ⟨{ f with revoked := true }, ?_, rfl, rfl, ?_⟩
  · have hstate : (refresh s now grantLive p na nr).1.families = replaceFamily { f with revoked := true } s.families := by
      simp [refresh, hcurr, hprev, refreshFound, hrec]
    have hg : ({ f with revoked := true } : TokenFamily).id = f.id := rfl
    rw [hstate]; exact mem_replaceFamily hg (findFamilyByPrevRefresh_mem hprev)
  · simp [refresh, hcurr, hprev, refreshFound, hrec]
/-- Revoke every family satisfying a predicate. -/
def revokeWhere (pred : TokenFamily → Bool) (s : State) : State :=
  { s with families := s.families.map fun f => if pred f then { f with revoked := true } else f }
/-- RFC 7009-style revocation of one family by id. -/
def revokeById (s : State) (fid : String) : State := revokeWhere (fun f => decide (f.id = fid)) s
/-- Grant-revoke cascade: revoke every family bound to `gid` (composition trigger on grant death). -/
def revokeByGrant (s : State) (gid : String) : State := revokeWhere (fun f => decide (f.grantId = gid)) s
/-- Revoke a family; `cascadeGrant = true` (grant-revocation path) revokes its whole grant. -/
def revokeFamily (s : State) (fid : String) (cascadeGrant : Bool) : State :=
  match findFamilyById fid s.families with
  | some f => if cascadeGrant then revokeByGrant s f.grantId else revokeById s fid
  | none => s
/-- RFC 7009 revocation by presented access (first) or refresh hash: revokes the owning family. -/
def revokeToken (s : State) (presentedHash : ByteArray) : State :=
  match findFamilyByAccess presentedHash s.families with
  | some f => revokeById s f.id
  | none => match findFamilyByRefresh presentedHash s.families with
      | some f => revokeById s f.id
      | none => s
/-- Record introspection: hash matches ∧ ¬revoked ∧ unexpired. -/
def introspectFamily (now : Time) (f : TokenFamily) (presented : ByteArray) : Bool :=
  decide (presented = f.accessHash) && !f.revoked && decide (now < f.accessExp)
/-- State introspection: `¬revoked ∧ now < accessExp` for the owning family, else false. -/
def introspect (s : State) (now : Time) (presented : ByteArray) : Bool :=
  match findFamilyByAccess presented s.families with
  | some f => introspectFamily now f presented
  | none => false
/-- An expired access token is never active. -/ theorem expired_access_rejected {s : State} {now : Time} {h : ByteArray} {f : TokenFamily}
    (hf : findFamilyByAccess h s.families = some f) (hexp : f.accessExp ≤ now) :
    introspect s now h = false := by
  have hlt : ¬ now < f.accessExp := Nat.not_lt.mpr hexp
  simp [introspect, hf, introspectFamily, hlt]
end Rc.OAuthLifecycle
