import Rc.OAuthMcp

/-!
# Rc.OAuthProofs: Security theorems for OAuth codes, refresh rotation, and revocation
-/
namespace Rc.OAuthMcp

/-! ### Guard soundness -/

theorem checkAuthCode_ok_facts {pol : OAuthPolicy} {st : OAuthState} {now : WallMs}
    {cid ruri ver res : String} {ac : AuthCode}
    (h : checkAuthCode pol st now cid ruri ver res ac = .ok ()) :
    ac.clientId = cid ∧ ac.redirectUri = ruri ∧ ac.resource = res ∧
    now.ms < ac.expiresAt.ms ∧ grantActive st.grants ac.grantId now = true ∧
    WebAuthn.verifyPkceS256 ver ac.challenge = true := by
  unfold checkAuthCode at h
  split at h <;> grind

theorem checkRefresh_ok_facts {pol : OAuthPolicy} {st : OAuthState} {now : WallMs}
    {cid res tok : String} {fam : TokenFamily} {users : List String}
    (h : checkRefresh pol st now cid res tok fam users = .ok ()) :
    fam.clientId = cid ∧ fam.resource = res ∧ fam.revoked = false ∧
    users.contains fam.userId = true ∧ grantActive st.grants fam.grantId now = true ∧
    hashTok tok ∉ fam.usedRefreshHashes ∧ now.ms < fam.refreshExp.ms := by
  unfold checkRefresh at h
  split at h <;> grind

/-! ### One-shot authorization codes -/

theorem consumeCode_consumed (cs : List (String × AuthCodeState)) (code : String)
    (p : String × AuthCodeState) (hm : p ∈ consumeCode cs code) (hk : p.1 = code) :
    p.2 = AuthCodeState.consumed := by
  induction cs with
  | nil => simp [consumeCode] at hm
  | cons x xs ih =>
      simp only [consumeCode, List.map_cons, List.mem_cons] at hm
      rcases hm with hx | hrest
      · by_cases hx1 : x.1 = code
        · simp only [hx1, ↓reduceIte] at hx
          subst p
          rfl
        · simp only [hx1, ↓reduceIte] at hx
          subst p
          exact absurd hk hx1
      · exact ih hrest

private theorem exchange_codes_eq {pol : OAuthPolicy} {st : OAuthState} {now : WallMs}
    {code cid ruri ver res fid atok rtok : String} {fam : TokenFamily}
    (h : (exchangeAuthCode pol st now code cid ruri ver res fid atok rtok).2 = .ok fam) :
    (exchangeAuthCode pol st now code cid ruri ver res fid atok rtok).1.codes =
      consumeCode st.codes code := by
  unfold exchangeAuthCode at h ⊢
  split at h <;> grind [exchangeAuthCode]

theorem exchange_code_one_shot {pol : OAuthPolicy} {st : OAuthState} {now : WallMs}
    {code cid ruri ver res fid atok rtok : String} {fam : TokenFamily}
    (h : (exchangeAuthCode pol st now code cid ruri ver res fid atok rtok).2 = .ok fam) :
    ∀ p ∈ (exchangeAuthCode pol st now code cid ruri ver res fid atok rtok).1.codes,
      p.1 = code → p.2 = AuthCodeState.consumed := by
  rw [exchange_codes_eq h]
  exact fun p hm hk => consumeCode_consumed _ _ _ hm hk

theorem exchange_failed_consumes_code {pol : OAuthPolicy} {st : OAuthState} {now : WallMs}
    {code cid ruri ver res fid atok rtok : String} {ac : AuthCode}
    (hexists : (st.codes.find? fun p => decide (p.1 = code)).map Prod.snd = some (.active ac)) :
    ∀ p ∈ (exchangeAuthCode pol st now code cid ruri ver res fid atok rtok).1.codes,
      p.1 = code → p.2 = AuthCodeState.consumed := by
  have hcodes : (exchangeAuthCode pol st now code cid ruri ver res fid atok rtok).1.codes =
      consumeCode st.codes code := by
    unfold exchangeAuthCode
    rw [hexists]
    split <;> grind
  rw [hcodes]
  exact fun p hm hk => consumeCode_consumed _ _ _ hm hk

/-! ### Refresh lifetime & revocation -/

def WithinGrantCap (fam : TokenFamily) (now accTtl refTtl : Nat) : Prop :=
  match fam.grantExp with
  | some e => fam.accessExp.ms ≤ e.ms ∧ fam.refreshExp.ms ≤ e.ms
  | none => fam.accessExp.ms ≤ now + accTtl ∧ fam.refreshExp.ms ≤ now + refTtl

theorem refresh_lifetime_capped {pol : OAuthPolicy} {st : OAuthState} {now : WallMs}
    {cid res tok nAtok nRtok : String} {users : List String} {fam' : TokenFamily}
    (h : (rotateRefreshWithRevoke pol st now cid res tok nAtok nRtok users).2 = .ok fam') :
    WithinGrantCap fam' now.ms pol.accessTtl.ms pol.refreshTtl.ms := by
  grind [rotateRefreshWithRevoke, WithinGrantCap, capExp, Nat.min_le_right]

theorem verifyAccess_mem {st : OAuthState} {now : WallMs} {res tok : String} {f : TokenFamily}
    (hv : verifyAccess st now res tok = some f) : f ∈ st.families ∧ f.revoked = false := by
  unfold verifyAccess at hv
  have hmem := List.mem_of_find?_eq_some hv
  have hp := List.find?_some hv
  refine ⟨hmem, ?_⟩
  simp only [decide_eq_true_eq, Bool.and_eq_true] at hp
  simpa using hp.1.1

theorem revokeGrant_denies_grant_families {st : OAuthState} {now : WallMs}
    {gid uid res tok : String} {f : TokenFamily}
    (hv : verifyAccess (revokeGrant st gid uid) now res tok = some f) : f.grantId ≠ gid := by
  obtain ⟨hmem, hnotrev⟩ := verifyAccess_mem hv
  simp only [revokeGrant] at hmem
  obtain ⟨f0, _, hfeq⟩ := List.mem_map.mp hmem
  by_cases hg : f0.grantId = gid
  · simp only [hg, ↓reduceIte] at hfeq
    subst f
    simp at hnotrev
  · simp only [hg, ↓reduceIte] at hfeq
    subst f
    exact hg

theorem revokeUser_denies_user_tokens {st : OAuthState} {now : WallMs}
    {uid res tok : String} {f : TokenFamily}
    (hv : verifyAccess (revokeUser st uid) now res tok = some f) : f.userId ≠ uid := by
  obtain ⟨hmem, hnotrev⟩ := verifyAccess_mem hv
  simp only [revokeUser] at hmem
  obtain ⟨f0, _, hfeq⟩ := List.mem_map.mp hmem
  by_cases hu : f0.userId = uid
  · simp only [hu, ↓reduceIte] at hfeq
    subst f
    simp at hnotrev
  · simp only [hu, ↓reduceIte] at hfeq
    subst f
    exact hu

end Rc.OAuthMcp
