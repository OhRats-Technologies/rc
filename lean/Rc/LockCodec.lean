import Rc.WireCodec
import Rc.LockAuthority
import Rc.GrantValidity

/-!
Composite-encoder injectivity for `Rc.WireCodec.snapshotCanonical`,
`controlGrantCanonical` and `mcpGrantCanonical`, reducing each nested
`encTuple` via `Rc.WireCodec.encTuple_inj` plus scalar decoders.
Bounds: `encTuple_inj` needs field sizes/counts `< 2^32` (`be32` wraps);
the `*Bounded` predicates bundle them. `validSnapshot` does NOT imply
them (no string/code size or list-length bounds) and sortedness is
unneeded: the encoder preserves list order. TODO: shim rejects
`≥ 2^32` fields/lists; same-pattern session/ready/frameAAD injectivity.
-/
namespace Rc.LockCodec

open Rc.WireCodec

/-- The `< 2^32` side conditions `encTuple_inj` needs, bundled. -/
def TupleBounded (bs : List ByteArray) : Prop :=
  bs.length < 4294967296 ∧ ∀ b ∈ bs, b.size < 4294967296

theorem encTuple_inj_bounded {a b : List ByteArray} (ha : TupleBounded a)
    (hb : TupleBounded b) (h : encTuple a = encTuple b) : a = b :=
  encTuple_inj ha.1 hb.1 ha.2 hb.2 h

theorem tupleBounded_nil : TupleBounded ([] : List ByteArray) := ⟨by simp, by simp⟩

/-- Cons case needs the length bound explicitly: `xs.length < 2^32` alone
does not give `(x :: xs).length < 2^32` at the boundary. -/
theorem tupleBounded_cons {x : ByteArray} {xs : List ByteArray}
    (hx : x.size < 4294967296) (hlen : (x :: xs).length < 4294967296)
    (hxs : TupleBounded xs) : TupleBounded (x :: xs) := by
  refine ⟨hlen, ?_⟩
  intro b hb
  rcases List.mem_cons.mp hb with rfl | hb
  · exact hx
  · exact hxs.2 b hb
theorem tupleBounded_map_code {α : Type} {f : α → ByteArray} {as : List α}
    (hlen : as.length < 4294967296) (h : ∀ x ∈ as, (f x).size < 4294967296) :
    TupleBounded (as.map f) := by
  refine ⟨by simpa using hlen, ?_⟩
  intro x hx
  obtain ⟨y, hy, rfl⟩ := List.mem_map.mp hx
  exact h y hy
/-- `String.toUTF8` is injective (core `LT`s agree enough that strict
monotonicity is the identity proof). -/
theorem strUtf8_injective : Function.Injective String.toUTF8 :=
  Std.injective_of_strictMono fun _x _y hxy => hxy

theorem strUtf8_inj {a b : String} (h : a.toUTF8 = b.toUTF8) : a = b :=
  strUtf8_injective h
/-- Decimal `toString` on `Nat` is injective: `Nat.ofDigitChars` over the
digit list (`Nat.toList_repr`) is a left inverse. -/
theorem nat_toString_inj {a b : Nat} (h : toString a = toString b) : a = b := by
  have hc := congrArg (fun s : String => Nat.ofDigitChars 10 s.toList 0) h
  simpa using hc

theorem natBytes_inj {a b : Nat} (h : natBytes a = natBytes b) : a = b :=
  nat_toString_inj (strUtf8_inj h)
theorem roleByte_size_lt (r : Rc.LockAuthority.Role) :
    (roleByte r).size < 4294967296 := by
  cases r <;> decide
theorem encStrList_inj {a b : List String} (ha_len : a.length < 4294967296)
    (hb_len : b.length < 4294967296) (ha : ∀ s ∈ a, s.toUTF8.size < 4294967296)
    (hb : ∀ s ∈ b, s.toUTF8.size < 4294967296) (h : encStrList a = encStrList b) : a = b := by
  have hmap := encTuple_inj_bounded
    (tupleBounded_map_code ha_len ha) (tupleBounded_map_code hb_len hb) h
  exact map_injective strUtf8_injective hmap
/-- `List.map f` injectivity from pointwise injectivity on the elements
actually present (record codes are injective only under their bounds). -/
theorem map_inj_on {α : Type} {f : α → ByteArray} {as bs : List α}
    (hinj : ∀ x ∈ as, ∀ y ∈ bs, f x = f y → x = y) (h : as.map f = bs.map f) : as = bs := by
  induction as generalizing bs with
  | nil => cases bs with
    | nil => rfl
    | cons y ys => simp at h
  | cons x xs ih => cases bs with
    | nil => simp at h
    | cons y ys =>
        simp only [List.map_cons, List.cons.injEq] at h
        obtain ⟨hxy, htail⟩ := h
        have hx : x = y := hinj x (by simp) y (by simp) hxy
        have hxs : xs = ys := ih
          (fun u hu v hv => hinj u (List.mem_cons.mpr (Or.inr hu)) v
            (List.mem_cons.mpr (Or.inr hv))) htail
        rw [hx, hxs]

/-- Bounds for one `memberCode`: field sizes, inner creds tuple, composite. -/
def MemberBounded (m : Rc.LockAuthority.Member) : Prop :=
  m.user.toUTF8.size < 4294967296 ∧ (encStrList m.creds).size < 4294967296 ∧
  m.creds.length < 4294967296 ∧ (∀ c ∈ m.creds, c.toUTF8.size < 4294967296) ∧
  (memberCode m).size < 4294967296

theorem memberCode_inj {m₁ m₂ : Rc.LockAuthority.Member}
    (h₁ : MemberBounded m₁) (h₂ : MemberBounded m₂)
    (h : memberCode m₁ = memberCode m₂) : m₁ = m₂ := by
  obtain ⟨h₁u, h₁c, h₁cl, h₁cs, -⟩ := h₁
  obtain ⟨h₂u, h₂c, h₂cl, h₂cs, -⟩ := h₂
  have hb₁ := tupleBounded_cons h₁u (by simp) (tupleBounded_cons (roleByte_size_lt m₁.role)
    (by simp) (tupleBounded_cons h₁c (by simp) tupleBounded_nil))
  have hb₂ := tupleBounded_cons h₂u (by simp) (tupleBounded_cons (roleByte_size_lt m₂.role)
    (by simp) (tupleBounded_cons h₂c (by simp) tupleBounded_nil))
  have hf := encTuple_inj_bounded hb₁ hb₂ h
  simp only [List.cons.injEq] at hf
  obtain ⟨hu, hr, hc, -⟩ := hf
  have huser : m₁.user = m₂.user := strUtf8_inj hu
  have hrole : m₁.role = m₂.role := roleByte_inj hr
  have hcreds : m₁.creds = m₂.creds := encStrList_inj h₁cl h₂cl h₁cs h₂cs hc
  cases m₁; cases m₂
  simp only [Rc.LockAuthority.Member.mk.injEq]
  exact ⟨huser, hrole, hcreds⟩
/-- Bounds for one `apiKeyCode` (four fields + inner scopes tuple). -/
def ApiKeyBounded (k : Rc.LockAuthority.ApiKeyRec) : Prop :=
  k.id.toUTF8.size < 4294967296 ∧ k.pubkey.size < 4294967296 ∧
  (encStrList k.scopes).size < 4294967296 ∧ (natBytes k.expiresAt).size < 4294967296 ∧
  k.scopes.length < 4294967296 ∧ (∀ s ∈ k.scopes, s.toUTF8.size < 4294967296) ∧ (apiKeyCode k).size < 4294967296

theorem apiKeyCode_inj {k₁ k₂ : Rc.LockAuthority.ApiKeyRec}
    (h₁ : ApiKeyBounded k₁) (h₂ : ApiKeyBounded k₂)
    (h : apiKeyCode k₁ = apiKeyCode k₂) : k₁ = k₂ := by
  obtain ⟨h₁i, h₁p, h₁s, h₁e, h₁sl, h₁ss, -⟩ := h₁
  obtain ⟨h₂i, h₂p, h₂s, h₂e, h₂sl, h₂ss, -⟩ := h₂
  have hb₁ := tupleBounded_cons h₁i (by simp) (tupleBounded_cons h₁p (by simp)
    (tupleBounded_cons h₁s (by simp) (tupleBounded_cons h₁e (by simp) tupleBounded_nil)))
  have hb₂ := tupleBounded_cons h₂i (by simp) (tupleBounded_cons h₂p (by simp)
    (tupleBounded_cons h₂s (by simp) (tupleBounded_cons h₂e (by simp) tupleBounded_nil)))
  have hf := encTuple_inj_bounded hb₁ hb₂ h
  simp only [List.cons.injEq] at hf
  obtain ⟨hi, hp, hs, he, -⟩ := hf
  have hid : k₁.id = k₂.id := strUtf8_inj hi
  have hscopes : k₁.scopes = k₂.scopes := encStrList_inj h₁sl h₂sl h₁ss h₂ss hs
  have hexp : k₁.expiresAt = k₂.expiresAt := natBytes_inj he
  cases k₁; cases k₂
  simp only [Rc.LockAuthority.ApiKeyRec.mk.injEq]
  exact ⟨hid, hp, hscopes, hexp⟩

/-- Bounds for one `pairCode` (mcpHashes/schedules entries). -/
def PairBounded (p : String × ByteArray) : Prop :=
  p.1.toUTF8.size < 4294967296 ∧ p.2.size < 4294967296 ∧ (pairCode p).size < 4294967296

theorem pairCode_inj {p q : String × ByteArray}
    (hp : PairBounded p) (hq : PairBounded q) (h : pairCode p = pairCode q) : p = q := by
  obtain ⟨h₁₁, h₁₂, -⟩ := hp
  obtain ⟨h₂₁, h₂₂, -⟩ := hq
  have hb₁ := tupleBounded_cons h₁₁ (by simp) (tupleBounded_cons h₁₂ (by simp) tupleBounded_nil)
  have hb₂ := tupleBounded_cons h₂₁ (by simp) (tupleBounded_cons h₂₂ (by simp) tupleBounded_nil)
  have hf := encTuple_inj_bounded hb₁ hb₂ h
  simp only [List.cons.injEq] at hf
  obtain ⟨h₁, h₂, -⟩ := hf
  have hf1 : p.1 = q.1 := strUtf8_inj h₁
  cases p; cases q
  simp only [Prod.mk.injEq]
  exact ⟨hf1, h₂⟩
/-- All bounds `snapshotCanonical` injectivity needs: outer field sizes
(incl. each composite list-code field), list lengths, per-record bounds. -/
def SnapshotBounded (s : Rc.LockAuthority.Snapshot) : Prop :=
  (natBytes s.v).size < 4294967296 ∧ s.workspaceId.toUTF8.size < 4294967296 ∧
  (encTuple (s.members.map memberCode)).size < 4294967296 ∧ (encTuple (s.apiKeys.map apiKeyCode)).size < 4294967296 ∧
  (encTuple (s.mcpHashes.map pairCode)).size < 4294967296 ∧ (encTuple (s.schedules.map pairCode)).size < 4294967296 ∧
  (encTuple (s.devices.map String.toUTF8)).size < 4294967296 ∧
  s.members.length < 4294967296 ∧ (∀ m ∈ s.members, MemberBounded m) ∧ s.apiKeys.length < 4294967296 ∧
  (∀ k ∈ s.apiKeys, ApiKeyBounded k) ∧ s.mcpHashes.length < 4294967296 ∧ (∀ p ∈ s.mcpHashes, PairBounded p) ∧
  s.schedules.length < 4294967296 ∧ (∀ p ∈ s.schedules, PairBounded p) ∧ s.devices.length < 4294967296 ∧
  (∀ d ∈ s.devices, d.toUTF8.size < 4294967296)


/-- `snapshotCanonical` is injective on bounded snapshots (any list order;
in particular on `validSnapshot` ones, whose sortedness is not needed). -/
theorem snapshotCanonical_inj {a b : Rc.LockAuthority.Snapshot}
    (ha : SnapshotBounded a) (hb : SnapshotBounded b)
    (h : snapshotCanonical a = snapshotCanonical b) : a = b := by
  obtain ⟨hav, haws, hamc, hakc, hmcc, hasc, hadc, haml, hamb, hakl, hakb,
    hmcl, hmcb, hasl, hasb, hadl, hadb⟩ := ha
  obtain ⟨hbv, hbws, hbmc, hbkc, hbcc, hbsc, hbdc, hbml, hbmbb, hbkl, hbkbb,
    hbcl, hbcb, hbsl, hbsbb, hbdl, hbdb⟩ := hb
  unfold snapshotCanonical at h
  have hba := tupleBounded_cons (by decide : ("rc-lock-snapshot-v1".toUTF8).size < 4294967296)
    (by simp) (tupleBounded_cons hav (by simp) (tupleBounded_cons haws (by simp)
      (tupleBounded_cons hamc (by simp) (tupleBounded_cons hakc (by simp)
        (tupleBounded_cons hmcc (by simp) (tupleBounded_cons hasc (by simp)
          (tupleBounded_cons hadc (by simp) tupleBounded_nil)))))))
  have hbb := tupleBounded_cons (by decide : ("rc-lock-snapshot-v1".toUTF8).size < 4294967296)
    (by simp) (tupleBounded_cons hbv (by simp) (tupleBounded_cons hbws (by simp)
      (tupleBounded_cons hbmc (by simp) (tupleBounded_cons hbkc (by simp)
        (tupleBounded_cons hbcc (by simp) (tupleBounded_cons hbsc (by simp)
          (tupleBounded_cons hbdc (by simp) tupleBounded_nil)))))))
  have hf := encTuple_inj_bounded hba hbb h
  simp only [List.cons.injEq] at hf
  obtain ⟨-, hvb, hwsb, hmb, hkb, hmcpb, hschb, hdevb, -⟩ := hf
  have hv : a.v = b.v := natBytes_inj hvb
  have hws : a.workspaceId = b.workspaceId := strUtf8_inj hwsb
  have hmem : a.members = b.members := map_inj_on
    (fun m hm m' hm' hc => memberCode_inj (hamb m hm) (hbmbb m' hm') hc)
    (encTuple_inj_bounded (tupleBounded_map_code haml (fun m hm => (hamb m hm).2.2.2.2))
      (tupleBounded_map_code hbml (fun m hm => (hbmbb m hm).2.2.2.2)) hmb)
  have hapi : a.apiKeys = b.apiKeys := map_inj_on
    (fun k hk k' hk' hc => apiKeyCode_inj (hakb k hk) (hbkbb k' hk') hc)
    (encTuple_inj_bounded (tupleBounded_map_code hakl (fun k hk => (hakb k hk).2.2.2.2.2.2))
      (tupleBounded_map_code hbkl (fun k hk => (hbkbb k hk).2.2.2.2.2.2)) hkb)
  have hmcp : a.mcpHashes = b.mcpHashes := map_inj_on
    (fun p hp p' hp' hc => pairCode_inj (hmcb p hp) (hbcb p' hp') hc)
    (encTuple_inj_bounded (tupleBounded_map_code hmcl (fun p hp => (hmcb p hp).2.2))
      (tupleBounded_map_code hbcl (fun p hp => (hbcb p hp).2.2)) hmcpb)
  have hsch : a.schedules = b.schedules := map_inj_on
    (fun p hp p' hp' hc => pairCode_inj (hasb p hp) (hbsbb p' hp') hc)
    (encTuple_inj_bounded (tupleBounded_map_code hasl (fun p hp => (hasb p hp).2.2))
      (tupleBounded_map_code hbsl (fun p hp => (hbsbb p hp).2.2)) hschb)
  have hdevc : encStrList a.devices = encStrList b.devices := hdevb
  have hdev : a.devices = b.devices := encStrList_inj hadl hbdl hadb hbdb hdevc
  cases a; cases b
  simp only [Rc.LockAuthority.Snapshot.mk.injEq]
  exact ⟨hv, hws, hmem, hapi, hmcp, hsch, hdev⟩

/-- With `validSnapshot` hypotheses (unused: injectivity needs bounded, not
sorted, snapshots — and validity does not imply the bounds). -/
theorem snapshotCanonical_inj_of_valid {a b : Rc.LockAuthority.Snapshot}
    (_ha : Rc.LockAuthority.validSnapshot a = true) (_hb : Rc.LockAuthority.validSnapshot b = true)
    (haB : SnapshotBounded a) (hbB : SnapshotBounded b)
    (h : snapshotCanonical a = snapshotCanonical b) : a = b :=
  snapshotCanonical_inj haB hbB h
/-- Bounds for `controlGrantCanonical`'s seven non-tag fields. -/
def ControlGrantBounded (g : Rc.GrantValidity.ControlGrant) : Prop :=
  g.clientId.toUTF8.size < 4294967296 ∧ g.userId.toUTF8.size < 4294967296 ∧
  g.credentialId.toUTF8.size < 4294967296 ∧ g.signingPubkey.size < 4294967296 ∧
  (natBytes g.v).size < 4294967296 ∧ (natBytes g.issuedAt).size < 4294967296 ∧ (natBytes g.expiresAt).size < 4294967296

theorem controlGrantCanonical_inj {g₁ g₂ : Rc.GrantValidity.ControlGrant}
    (h₁ : ControlGrantBounded g₁) (h₂ : ControlGrantBounded g₂)
    (h : controlGrantCanonical g₁ = controlGrantCanonical g₂) : g₁ = g₂ := by
  obtain ⟨hc₁, hu₁, hcr₁, hp₁, hv₁, hi₁, he₁⟩ := h₁
  obtain ⟨hc₂, hu₂, hcr₂, hp₂, hv₂, hi₂, he₂⟩ := h₂
  have hb₁ := tupleBounded_cons (by decide : ("rc-control-grant-v1".toUTF8).size < 4294967296)
    (by simp) (tupleBounded_cons hc₁ (by simp) (tupleBounded_cons hu₁ (by simp)
      (tupleBounded_cons hcr₁ (by simp) (tupleBounded_cons hp₁ (by simp)
        (tupleBounded_cons hv₁ (by simp) (tupleBounded_cons hi₁ (by simp)
          (tupleBounded_cons he₁ (by simp) tupleBounded_nil)))))))
  have hb₂ := tupleBounded_cons (by decide : ("rc-control-grant-v1".toUTF8).size < 4294967296)
    (by simp) (tupleBounded_cons hc₂ (by simp) (tupleBounded_cons hu₂ (by simp)
      (tupleBounded_cons hcr₂ (by simp) (tupleBounded_cons hp₂ (by simp)
        (tupleBounded_cons hv₂ (by simp) (tupleBounded_cons hi₂ (by simp)
          (tupleBounded_cons he₂ (by simp) tupleBounded_nil)))))))
  have hf := encTuple_inj_bounded hb₁ hb₂ h
  simp only [List.cons.injEq] at hf
  obtain ⟨-, hcb, hub, hcrb, hpb, hvb, hib, heb, -⟩ := hf
  have hclient : g₁.clientId = g₂.clientId := strUtf8_inj hcb
  have huser : g₁.userId = g₂.userId := strUtf8_inj hub
  have hcred : g₁.credentialId = g₂.credentialId := strUtf8_inj hcrb
  have hv : g₁.v = g₂.v := natBytes_inj hvb
  have hissued : g₁.issuedAt = g₂.issuedAt := natBytes_inj hib
  have hexp : g₁.expiresAt = g₂.expiresAt := natBytes_inj heb
  cases g₁; cases g₂
  simp only [Rc.GrantValidity.ControlGrant.mk.injEq]
  exact ⟨hv, hclient, huser, hissued, hexp, hpb, hcred⟩

/-- Bounds for `mcpGrantCanonical`'s eight non-tag fields (+ inner lists). -/
def McpGrantBounded (g : Rc.GrantValidity.McpGrant) : Prop :=
  g.id.toUTF8.size < 4294967296 ∧ g.userId.toUTF8.size < 4294967296 ∧ g.audience.toUTF8.size < 4294967296 ∧
  (natBytes g.v).size < 4294967296 ∧ (natBytes g.issuedAt).size < 4294967296 ∧ (natBytes g.expiresAt).size < 4294967296 ∧
  (encStrList g.deviceIds).size < 4294967296 ∧ (encStrList g.scopes).size < 4294967296 ∧ g.deviceIds.length < 4294967296 ∧
  (∀ d ∈ g.deviceIds, d.toUTF8.size < 4294967296) ∧ g.scopes.length < 4294967296 ∧ (∀ s ∈ g.scopes, s.toUTF8.size < 4294967296)


theorem mcpGrantCanonical_inj {g₁ g₂ : Rc.GrantValidity.McpGrant}
    (h₁ : McpGrantBounded g₁) (h₂ : McpGrantBounded g₂)
    (h : mcpGrantCanonical g₁ = mcpGrantCanonical g₂) : g₁ = g₂ := by
  obtain ⟨hi₁, hu₁, hau₁, hv₁, his₁, he₁, hd₁, hs₁, hdl₁, hds₁, hsl₁, hss₁⟩ := h₁
  obtain ⟨hi₂, hu₂, hau₂, hv₂, his₂, he₂, hd₂, hs₂, hdl₂, hds₂, hsl₂, hss₂⟩ := h₂
  have hb₁ := tupleBounded_cons (by decide : ("rc-mcp-grant-v2".toUTF8).size < 4294967296)
    (by simp) (tupleBounded_cons hi₁ (by simp) (tupleBounded_cons hu₁ (by simp)
      (tupleBounded_cons hau₁ (by simp) (tupleBounded_cons hv₁ (by simp)
        (tupleBounded_cons his₁ (by simp) (tupleBounded_cons he₁ (by simp)
          (tupleBounded_cons hd₁ (by simp) (tupleBounded_cons hs₁ (by simp)
            tupleBounded_nil))))))))
  have hb₂ := tupleBounded_cons (by decide : ("rc-mcp-grant-v2".toUTF8).size < 4294967296)
    (by simp) (tupleBounded_cons hi₂ (by simp) (tupleBounded_cons hu₂ (by simp)
      (tupleBounded_cons hau₂ (by simp) (tupleBounded_cons hv₂ (by simp)
        (tupleBounded_cons his₂ (by simp) (tupleBounded_cons he₂ (by simp)
          (tupleBounded_cons hd₂ (by simp) (tupleBounded_cons hs₂ (by simp)
            tupleBounded_nil))))))))
  have hf := encTuple_inj_bounded hb₁ hb₂ h
  simp only [List.cons.injEq] at hf
  obtain ⟨-, hib, hub, hab, hvb, hisb, heb, hdb, hsb, -⟩ := hf
  have hid : g₁.id = g₂.id := strUtf8_inj hib
  have huser : g₁.userId = g₂.userId := strUtf8_inj hub
  have haud : g₁.audience = g₂.audience := strUtf8_inj hab
  have hv : g₁.v = g₂.v := natBytes_inj hvb
  have hissued : g₁.issuedAt = g₂.issuedAt := natBytes_inj hisb
  have hexp : g₁.expiresAt = g₂.expiresAt := natBytes_inj heb
  have hdev : g₁.deviceIds = g₂.deviceIds := encStrList_inj hdl₁ hdl₂ hds₁ hds₂ hdb
  have hscopes : g₁.scopes = g₂.scopes := encStrList_inj hsl₁ hsl₂ hss₁ hss₂ hsb
  cases g₁; cases g₂
  simp only [Rc.GrantValidity.McpGrant.mk.injEq]
  exact ⟨hv, hid, huser, hdev, hscopes, hissued, hexp, haud⟩

end Rc.LockCodec
