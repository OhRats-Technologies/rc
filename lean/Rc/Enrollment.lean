/-
Server-side enrollment tokens: `issue` stores only `sha256 tokenBytes`
(hash-only; plaintext bytes are a shim-edge parameter, never a field
here) and `consume` re-hashes, classifies the first hash-matching
token, then checks pubkeys (32 B each) and the device name. Error
precedence token-first: `unknownToken`/`alreadyUsed`/`expired`, then
`badPubkey`, then `invalidName`. Errors return no state, so a failed
attempt leaves the caller's devices unchanged and does not burn the
token. Replaces the Go enrollment-token handler/table.
Local type: `Rc.DeviceRegistry` was absent when written, so
`EnrolledDevice` (abbrev `DeviceRec`) is a minimal local stand-in ↔
registry `DeviceRec{id, workspaceId, identityPub, transportPub,
name, enrolledAt}`; registry-only fields join at unification.
Node-side mapping (docstring only, no import): server `consume`
success ↔ shim delivers `NodeLifecycle.enrollNew (some lockedLock)`
after enrollment+service install; `LocalEnroll` below is the client
primer guarding overwrite of `device.json`/`lock.json`.
TODO proofs: none. TODO (unification/shim): pin token byte encoding;
`issue` assumes caller authorized `ws` + fresh token id (uniqueness
is a theorem hypothesis); name defaulting is the edge caller's job;
distinct-token theorems hypothesize distinct hashes (`sha256`
injectivity is never assumed).
-/
import Rc.FFI
import Rc.Effects
namespace Rc.Enrollment
/-- Hash-only one-time token; `used` flips once, in `consumeTokens`. -/
structure Token where
  id : String
  tokenHash : ByteArray
  workspaceId : String
  createdAt : Time
  expiresAt : Time
  used : Bool
deriving DecidableEq
/-- Enrolled device: only public keys — no secret/plaintext field. -/
structure EnrolledDevice where
  id : String
  workspaceId : String
  identityPub : ByteArray
  transportPub : ByteArray
  name : String
  enrolledAt : Time
deriving DecidableEq
/-- Local stand-in for the registry device record (see header). -/
abbrev DeviceRec := EnrolledDevice
structure State where
  tokens : List Token
  devices : List EnrolledDevice
deriving DecidableEq
def emptyState : State := ⟨[], []⟩
inductive Reject where
  | unknownToken | alreadyUsed | expired | badPubkey | invalidName
deriving DecidableEq, Repr
/-- Bad name chars are C0 controls and DEL. -/
def validDeviceNameChar (c : Char) : Bool := decide (¬ (c.toNat < 32 ∨ c.toNat = 127))
/-- Decidable name validity: nonempty, ≤64 UTF-8 bytes, no controls. -/
def validDeviceName (name : String) : Bool :=
  decide (name ≠ "") && decide (name.toUTF8.size ≤ 64) && name.toList.all validDeviceNameChar
/-- Issue: store only the hash, prepend the token. -/
noncomputable def issue (s : State) (tokenId : String) (now : Time) (ttlMs : Nat)
    (ws : String) (tokenBytes : ByteArray) : State × Token :=
  let t : Token := ⟨tokenId, Rc.FFI.sha256 tokenBytes, ws, now, now + ttlMs, false⟩
  (⟨t :: s.tokens, s.devices⟩, t)
theorem issue_hash_only {s : State} {id : String} {now : Time} {ttlMs : Nat}
    {ws : String} {b : ByteArray} :
    (issue s id now ttlMs ws b).2 = ⟨id, Rc.FFI.sha256 b, ws, now, now + ttlMs, false⟩ ∧
    (issue s id now ttlMs ws b).1 = ⟨(issue s id now ttlMs ws b).2 :: s.tokens, s.devices⟩ := by
  simp [issue]
/-- First hash-matching token decides; success marks that occurrence. -/
noncomputable def consumeTokens (now : Time) (hash : ByteArray) :
    List Token → Except Reject (List Token × Token)
  | [] => .error .unknownToken
  | t :: ts =>
      if t.tokenHash = hash then
        if t.used then .error .alreadyUsed
        else if now < t.expiresAt then .ok ({ t with used := true } :: ts, t)
        else .error .expired
      else match consumeTokens now hash ts with
        | .error e => .error e
        | .ok p => .ok (t :: p.1, p.2)
/-- Consume: mark used + append device (workspace from token). -/
noncomputable def consume (s : State) (now : Time) (tokenBytes : ByteArray)
    (deviceId : String) (identityPub transportPub : ByteArray) (name : String) :
    Except Reject (State × EnrolledDevice) :=
  match consumeTokens now (Rc.FFI.sha256 tokenBytes) s.tokens with
  | .error e => .error e
  | .ok (newTokens, tok) =>
      if identityPub.size = 32 ∧ transportPub.size = 32 then
        if validDeviceName name then
          let dev : EnrolledDevice := ⟨deviceId, tok.workspaceId, identityPub, transportPub, name, now⟩
          .ok (⟨newTokens, s.devices ++ [dev]⟩, dev)
        else .error .invalidName
      else .error .badPubkey
theorem consumeTokens_unknown_of_forall_ne {now : Time} {hash : ByteArray}
    {toks : List Token} (h : ∀ t ∈ toks, t.tokenHash ≠ hash) :
    consumeTokens now hash toks = .error .unknownToken := by
  revert h; induction toks with
  | nil => simp [consumeTokens]
  | cons t ts ih =>
      intro h
      have ht := h t (by simp)
      simp [consumeTokens, ht, ih (fun x hx => h x (List.mem_cons_of_mem t hx))]
/-- Success split: `toks = pre ++ tok :: suf`, `pre` matched nothing,
new list is the same split with `tok` marked used. -/
theorem consumeTokens_ok_split {now : Time} {hash : ByteArray} {toks newT : List Token}
    {tok : Token} (h : consumeTokens now hash toks = .ok (newT, tok)) :
    ∃ pre suf, toks = pre ++ tok :: suf ∧ newT = pre ++ { tok with used := true } :: suf ∧
      (∀ x ∈ pre, x.tokenHash ≠ hash) ∧ tok.tokenHash = hash ∧ tok.used = false ∧
      now < tok.expiresAt := by
  induction toks generalizing newT tok with
  | nil => simp [consumeTokens] at h
  | cons t ts ih =>
      by_cases hm : t.tokenHash = hash
      · by_cases hu : t.used = false
        · have hnu : ¬ (t.used = true) := by simp [hu]
          by_cases he : now < t.expiresAt
          · simp [consumeTokens, hm, hnu, he] at h
            obtain ⟨rfl, rfl⟩ := h
            exact ⟨[], ts, rfl, by simp [hm], by simp, hm, hu, he⟩
          · simp [consumeTokens, hm, hnu, he] at h
        · have hut : t.used = true := by cases h' : t.used <;> simp [h'] at hu ⊢
          simp [consumeTokens, hm, hut] at h
      · cases hts : consumeTokens now hash ts with
        | error e => simp [consumeTokens, hm, hts] at h
        | ok p =>
            obtain ⟨newT', tok'⟩ := p
            simp [consumeTokens, hm, hts] at h
            obtain ⟨rfl, rfl⟩ := h
            obtain ⟨pre, suf, h1, h2, h3, h4, h5, h6⟩ := ih hts
            refine ⟨t :: pre, suf, by simp [h1], by simp [h2], ?_, h4, h5, h6⟩
            intro x hx; rcases List.mem_cons.mp hx with rfl | hx
            · exact hm
            · exact h3 x hx
theorem consumeTokens_alreadyUsed_split {now : Time} {hash : ByteArray}
    {pre suf : List Token} {tok : Token} (hhash : tok.tokenHash = hash)
    (hpre : ∀ x ∈ pre, x.tokenHash ≠ hash) :
    consumeTokens now hash (pre ++ { tok with used := true } :: suf) = .error .alreadyUsed := by
  revert hpre; induction pre with
  | nil => intro _; simp [consumeTokens, hhash]
  | cons x xs ih =>
      intro hpre
      have hx := hpre x (by simp)
      simp [consumeTokens, hx, ih (fun y hy => hpre y (List.mem_cons_of_mem x hy))]
/-- A uniquely-matching unused unexpired token consumes. -/
theorem consumeTokens_ok_of_unique {now : Time} {hash : ByteArray} {toks : List Token}
    {t : Token} (ht : t ∈ toks) (hh : t.tokenHash = hash) (hused : t.used = false)
    (hexp : now < t.expiresAt) (huniq : ∀ x ∈ toks, x.tokenHash = hash → x = t) :
    ∃ newT, consumeTokens now hash toks = .ok (newT, t) := by
  revert ht huniq; induction toks with
  | nil => intro ht _; simp at ht
  | cons x xs ih =>
      intro ht huniq
      by_cases hx : x.tokenHash = hash
      · have hxt : x = t := huniq x (by simp) hx
        subst hxt
        exact ⟨{ x with used := true } :: xs, by simp [consumeTokens, hx, hused, hexp]⟩
      · have ht' : t ∈ xs := by
          rcases List.mem_cons.mp ht with h | h
          · subst h; exact absurd hh hx
          · exact h
        obtain ⟨newT', hrec⟩ := ih ht' (fun y hy hhy => huniq y (List.mem_cons_of_mem x hy) hhy)
        exact ⟨x :: newT', by simp [consumeTokens, hx, hrec]⟩
/-- Full characterization of a successful `consume`. -/
theorem consume_ok_spec {s s1 : State} {now : Time} {bytes : ByteArray} {devId : String}
    {ip tp : ByteArray} {name : String} {d : EnrolledDevice}
    (h : consume s now bytes devId ip tp name = .ok (s1, d)) :
    ∃ tok newT, consumeTokens now (Rc.FFI.sha256 bytes) s.tokens = .ok (newT, tok) ∧
      s1 = ⟨newT, s.devices ++ [d]⟩ ∧ d = ⟨devId, tok.workspaceId, ip, tp, name, now⟩ ∧
      ip.size = 32 ∧ tp.size = 32 ∧ validDeviceName name = true := by
  cases hct : consumeTokens now (Rc.FFI.sha256 bytes) s.tokens with
  | error e => simp [consume, hct] at h
  | ok p =>
      obtain ⟨newT, tok⟩ := p
      by_cases hpub : ip.size = 32 ∧ tp.size = 32
      · by_cases hname : validDeviceName name = true
        · simp [consume, hct, hpub, hname] at h
          obtain ⟨rfl, rfl⟩ := h
          exact ⟨tok, newT, rfl, rfl, rfl, hpub.1, hpub.2, hname⟩
        · simp [consume, hct, hpub, hname] at h
      · simp [consume, hct, hpub] at h
/-- Single use: a consumed token is `alreadyUsed` on any retry. -/
theorem token_single_use {s s1 : State} {now : Time} {bytes : ByteArray}
    {devId devId2 : String} {ip tp ip2 tp2 : ByteArray} {name name2 : String}
    {d1 : EnrolledDevice} (h1 : consume s now bytes devId ip tp name = .ok (s1, d1)) :
    consume s1 now bytes devId2 ip2 tp2 name2 = .error .alreadyUsed := by
  obtain ⟨tok, newT, hct, rfl, _, _, _, _⟩ := consume_ok_spec h1
  obtain ⟨pre, suf, _, hnew, hpre, htokhash, _, _⟩ := consumeTokens_ok_split hct
  have h2 : consumeTokens now (Rc.FFI.sha256 bytes) (pre ++ { tok with used := true } :: suf) =
      .error .alreadyUsed := consumeTokens_alreadyUsed_split htokhash hpre
  rw [← hnew] at h2
  simp [consume, h2]
/-- A unique expired matching token is never accepted. -/
theorem expired_token_rejected {s s1 : State} {now : Time} {bytes : ByteArray}
    {devId : String} {ip tp : ByteArray} {name : String} {d : EnrolledDevice} {t : Token}
    (ht : t ∈ s.tokens) (hh : t.tokenHash = Rc.FFI.sha256 bytes)
    (huniq : ∀ x ∈ s.tokens, x.tokenHash = Rc.FFI.sha256 bytes → x = t)
    (hexp : ¬ now < t.expiresAt) (h : consume s now bytes devId ip tp name = .ok (s1, d)) :
    False := by
  obtain ⟨tok, _, hct, _, _, _, _, _⟩ := consume_ok_spec h
  obtain ⟨pre, suf, htoks, _, _, htokhash, _, htokexp⟩ := consumeTokens_ok_split hct
  have htokmem : tok ∈ s.tokens := by rw [htoks]; simp
  have htok : tok = t := huniq tok htokmem htokhash
  subst htok; exact hexp htokexp
/-- No hash match: `unknownToken`; error carries no state, so the
caller's device list is unchanged by definition. -/
theorem wrong_token_rejected {s : State} {now : Time} {bytes : ByteArray}
    {devId : String} {ip tp : ByteArray} {name : String}
    (hwrong : ∀ t ∈ s.tokens, t.tokenHash ≠ Rc.FFI.sha256 bytes) :
    consume s now bytes devId ip tp name = .error .unknownToken := by
  have h := consumeTokens_unknown_of_forall_ne (now := now) hwrong
  simp [consume, h]
/-- No secrets: by construction `EnrolledDevice` has no secret field
and neither transition takes a secret parameter (bytes are hashed,
pubkeys are public); as a theorem the produced fields are exactly
the supplied public values, bound to the matched token's workspace. -/
theorem device_contains_no_secrets {s s1 : State} {now : Time} {bytes : ByteArray}
    {devId : String} {ip tp : ByteArray} {name : String} {d : EnrolledDevice}
    (h : consume s now bytes devId ip tp name = .ok (s1, d)) :
    ∃ tok : Token, tok.tokenHash = Rc.FFI.sha256 bytes ∧ d.workspaceId = tok.workspaceId ∧
      d.id = devId ∧ d.identityPub = ip ∧ d.transportPub = tp ∧ d.name = name ∧
      d.enrolledAt = now ∧ ip.size = 32 ∧ tp.size = 32 ∧ validDeviceName name = true := by
  obtain ⟨tok, _, hct, _, rfl, hip, htp, hname⟩ := consume_ok_spec h
  obtain ⟨_, _, _, _, _, htokhash, _, _⟩ := consumeTokens_ok_split hct
  exact ⟨tok, htokhash, rfl, rfl, rfl, rfl, rfl, rfl, hip, htp, hname⟩
/-- Two distinct tokens (distinct hashes) enroll two distinct devices. -/
theorem consume_twice_distinct_devices {s s1 : State} {now : Time} {b1 b2 : ByteArray}
    {devId1 devId2 : String} {ip1 tp1 ip2 tp2 : ByteArray} {name1 name2 : String}
    {d1 : EnrolledDevice} {t2 : Token}
    (h1 : consume s now b1 devId1 ip1 tp1 name1 = .ok (s1, d1))
    (ht2 : t2 ∈ s.tokens) (hh2 : t2.tokenHash = Rc.FFI.sha256 b2) (hu2 : t2.used = false)
    (he2 : now < t2.expiresAt) (huniq2 : ∀ x ∈ s.tokens, x.tokenHash = Rc.FFI.sha256 b2 → x = t2)
    (hdist : Rc.FFI.sha256 b1 ≠ Rc.FFI.sha256 b2)
    (hpub2 : ip2.size = 32 ∧ tp2.size = 32) (hname2 : validDeviceName name2 = true)
    (hid : devId1 ≠ devId2) :
    ∃ s2 d2, consume s1 now b2 devId2 ip2 tp2 name2 = .ok (s2, d2) ∧
      s2.devices = s.devices ++ [d1, d2] ∧ d2.id = devId2 ∧ d2.workspaceId = t2.workspaceId ∧
      d1.id ≠ d2.id := by
  obtain ⟨tok1, newT1, hct1, rfl, hd1, _, _, _⟩ := consume_ok_spec h1
  obtain ⟨pre, suf, htoks, hs1toks, _, htok1hash, _, _⟩ := consumeTokens_ok_split hct1
  have ht2new : t2 ∈ newT1 := by
    have ht2s : t2 ∈ pre ++ tok1 :: suf := htoks ▸ ht2
    rw [List.mem_append] at ht2s
    rw [hs1toks, List.mem_append]
    rcases ht2s with h | h
    · exact Or.inl h
    · rcases List.mem_cons.mp h with h | h
      · subst h; exact (hdist (htok1hash.symm.trans hh2)).elim
      · exact Or.inr (List.mem_cons_of_mem _ h)
  have huniq2new : ∀ x ∈ newT1, x.tokenHash = Rc.FFI.sha256 b2 → x = t2 := by
    intro x hx hxhash
    rw [hs1toks, List.mem_append] at hx
    rcases hx with hx | hx
    · apply huniq2 x _ hxhash
      rw [htoks, List.mem_append]; exact Or.inl hx
    · rcases List.mem_cons.mp hx with rfl | hx
      · simp at hxhash; exact (hdist (htok1hash.symm.trans hxhash)).elim
      · apply huniq2 x _ hxhash
        rw [htoks, List.mem_append]; exact Or.inr (List.mem_cons_of_mem _ hx)
  obtain ⟨newT2, hct2⟩ := consumeTokens_ok_of_unique ht2new hh2 hu2 he2 huniq2new
  refine ⟨⟨newT2, s.devices ++ [d1, ⟨devId2, t2.workspaceId, ip2, tp2, name2, now⟩]⟩,
    ⟨devId2, t2.workspaceId, ip2, tp2, name2, now⟩, ?_, by simp, rfl, rfl, ?_⟩
  · simp [consume, hct2, hpub2, hname2, List.append_assoc]
  · rw [hd1]; exact hid
theorem validDeviceNameChar_iff {c : Char} :
    validDeviceNameChar c = true ↔ ¬ (c.toNat < 32 ∨ c.toNat = 127) := by
  simp [validDeviceNameChar]
theorem validDeviceName_sound {n : String} (h : validDeviceName n = true) :
    n ≠ "" ∧ n.toUTF8.size ≤ 64 ∧ ∀ c ∈ n.toList, validDeviceNameChar c = true := by
  simpa [validDeviceName, List.all_eq_true, and_assoc] using h
theorem validDeviceName_control_false : validDeviceName "a\nb" = false := by decide
/-- Client primer state (see header mapping); server `State` above
never reads or writes it. -/
structure LocalEnroll where
  hasDeviceJson : Bool
  hasLock : Bool
deriving DecidableEq, Repr
inductive LocalEnrollEvent where
  | enrollFinished (userConfirmedErase : Bool)
deriving DecidableEq, Repr
/-- Overwrite of existing local enrollment requires confirmation. -/
def enrollStep (s : LocalEnroll) : LocalEnrollEvent → LocalEnroll
  | .enrollFinished c => if (s.hasDeviceJson || s.hasLock) && !c then s else ⟨true, true⟩
theorem enrollStep_cases (s : LocalEnroll) (ev : LocalEnrollEvent) :
    enrollStep s ev = s ∨ enrollStep s ev = ⟨true, true⟩ := by
  cases ev with
  | enrollFinished c =>
      by_cases h : ((s.hasDeviceJson || s.hasLock) && !c) = true <;> simp [enrollStep, h]
theorem enrollFinished_confirmed_sets_both (s : LocalEnroll) :
    enrollStep s (.enrollFinished true) = ⟨true, true⟩ := by simp [enrollStep]
theorem enrollFinished_unconfirmed_preserves_existing {s : LocalEnroll}
    (h : (s.hasDeviceJson || s.hasLock) = true) :
    enrollStep s (.enrollFinished false) = s := by simp [enrollStep, h]
end Rc.Enrollment
