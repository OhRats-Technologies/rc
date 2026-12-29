import Rc.FFI
import Rc.Effects

/-!
At-most-once replay filter + execution registry: port of
`executionruntime/replay.go` + `registry.go` semantics. An ID is claimed
by setting its five domain-separated bit positions (SHA-256 of
`id ‖ domainᵢ`, first 8 bytes big-endian-folded, mod filter size) in a
256 × 4096-byte bitset. Bits are only ever *added* — that monotonicity is
the proof: once claimed, an ID stays claimed (`no_replay_after_claim`),
`start` emits `persistReplay` strictly before `spawn`
(`claim_before_spawn`), and a duplicate gets `Except.error` with no
effects at all (`duplicate_no_effects`). `process.sync` is authoritative
on reconnect: live entries absent from the active set become `lost`
(`sync_absent_lost`); terminal entries absorb sync/complete/fail
(`terminal_absorbing`). Filter state is the abstract `List Nat` of set
positions; `serialize` folds it into the real 131072-byte bitset (flat
position = chunk·32768 + bit, matching Go), proofs are over the list.

TODO proofs:
- `serialize` bit-exactness/size and Go per-chunk layout equality.
- False-positive bound (five positions per ID; fail-closed occupancy).
- `allocate` transition into `allocated` (`start` enters `starting`);
  empty-ID rejection (Go) left to ID generation at composition.
- `persistReplay` durability (CAS + fsync) is the shim's job;
  `claim_before_spawn` proves effect-list ordering only.
-/

namespace Rc.ReplayRegistry

/-- Execution identifier. Generated once per execution, never reused. -/
abbrev ExecId := String

/-- Total filter bits: 256 chunks × 4096 bytes × 8, as in `replay.go`. -/
def totalBits : Nat := 256 * 4096 * 8

/-- Serialized filter size: `totalBits / 8` = 131072 bytes. -/
def numBytes : Nat := 256 * 4096 / 8

/-- Monotone set of claimed bit positions: only ever added to. -/
structure Filter where
  setBits : List Nat
deriving DecidableEq, Repr

/-- One domain-separation byte for position hashing. -/
def domainByte (i : Nat) : ByteArray := ByteArray.mk #[i.toUInt8]

/-- Fold bytes big-endian into a natural number. -/
def natOfBytes (bs : List UInt8) : Nat :=
  bs.foldl (fun acc b => acc * 256 + b.toNat) 0

/-- `domain`-th position of `id`: SHA-256(`id ‖ domain`), first 8 bytes
big-endian, mod filter size — the Go `replayPositions`. -/
noncomputable def positionOf (id : ExecId) (domain : Nat) : Nat :=
  natOfBytes ((Rc.FFI.sha256 (id.toUTF8 ++ domainByte domain)).toList.take 8)
    % totalBits

/-- The five bit positions owned by `id`. -/
noncomputable def positions (id : ExecId) : List Nat :=
  [positionOf id 0, positionOf id 1, positionOf id 2,
   positionOf id 3, positionOf id 4]

theorem positions_length (id : ExecId) : (positions id).length = 5 := rfl

theorem positions_lt_totalBits {id : ExecId} {p : Nat}
    (hp : p ∈ positions id) : p < totalBits := by
  simp [positions] at hp
  rcases hp with rfl | rfl | rfl | rfl | rfl <;>
    (unfold positionOf; exact Nat.mod_lt _ (by decide))

/-- `id` is claimed in `f` iff all five positions are set. False
positives are possible; forgotten claims are not. -/
def claimedId (f : Filter) (id : ExecId) : Prop :=
  ∀ p, p ∈ positions id → p ∈ f.setBits

/-- Decidable form of `claimedId`, used by the total `claim`. -/
noncomputable def claimedIdB (f : Filter) (id : ExecId) : Bool :=
  (positions id).all fun p => decide (p ∈ f.setBits)

theorem claimedIdB_true_iff {f : Filter} {id : ExecId} :
    claimedIdB f id = true ↔ claimedId f id := by
  unfold claimedIdB claimedId
  constructor
  · intro h p hp
    exact of_decide_eq_true ((List.all_eq_true.mp h) p hp)
  · intro h
    rw [List.all_eq_true]
    intro p hp
    exact decide_eq_true (h p hp)

/-- Claim `id`: already claimed → `none` (fail closed); else add its
five positions. Bits are only added. -/
noncomputable def claim (f : Filter) (id : ExecId) : Option Filter :=
  if claimedIdB f id then none
  else some ⟨f.setBits ++ positions id⟩

theorem claim_none_iff {f : Filter} {id : ExecId} :
    claim f id = none ↔ claimedId f id := by
  by_cases hb : claimedIdB f id = true
  · have hc : claimedId f id := claimedIdB_true_iff.mp hb
    simp [claim, hb, hc]
  · have hc : ¬ claimedId f id :=
      fun h => hb (claimedIdB_true_iff.mpr h)
    simp [claim, hb, hc]

theorem claim_some_setBits {f g : Filter} {id : ExecId}
    (h : claim f id = some g) :
    g.setBits = f.setBits ++ positions id := by
  by_cases hb : claimedIdB f id = true
  · simp [claim, hb] at h
  · simp [claim, hb] at h
    exact congrArg Filter.setBits h.symm

/-- A successful claim claims the ID it claimed. -/
theorem claim_claims {f g : Filter} {id : ExecId}
    (h : claim f id = some g) : claimedId g id := by
  intro p hp
  rw [claim_some_setBits h]
  exact List.mem_append_right _ hp

/-- No replay after a claim: claiming any ID cannot unclaim `target`. -/
theorem no_replay_after_claim {f g : Filter} {target other : ExecId}
    (hclaim : claim f other = some g) (h : claimedId f target) :
    claimedId g target := by
  intro p hp
  rw [claim_some_setBits hclaim]
  exact List.mem_append_left _ (h p hp)

/-- Set one bit; out-of-range positions are ignored. -/
def setBit (bs : ByteArray) (pos : Nat) : ByteArray :=
  let idx := pos / 8
  if h : idx < bs.size then
    bs.set idx (((bs.data.getD idx 0).toNat ||| (1 <<< (pos % 8))).toUInt8) h
  else
    bs

/-- Serialize to the 131072-byte bitset, folding `setBit` over positions. -/
def serialize (f : Filter) : ByteArray :=
  f.setBits.foldl setBit (ByteArray.mk (Array.replicate numBytes 0))

/-- Lifecycle of one execution. `exited` and `lost` are terminal. -/
inductive ExecState where
  | allocated | starting | running | exited | lost
deriving DecidableEq, Repr

/-- One entry; `grantId` ties it to its permitting authority. No
execution content (command, cwd, streams) is kept. -/
structure Entry where
  id : ExecId
  state : ExecState
  grantId : String
deriving DecidableEq, Repr

/-- The execution registry: replay filter plus live/history entries. -/
structure Registry where
  filter : Filter
  entries : List Entry
deriving DecidableEq, Repr

/-- Start at-most-once: claim first; on success persist the claimed
filter *before* spawning, entry enters `starting`; duplicate →
`Except.error` with no effects. -/
noncomputable def start (r : Registry) (id grantId group : String)
    (plan : ByteArray) :
    Except String (Registry × List Effect) :=
  match claim r.filter id with
  | none => Except.error "duplicate_never_spawns"
  | some f' =>
      Except.ok
        ({ r with filter := f',
                  entries := r.entries ++
                    [{ id := id, state := .starting, grantId := grantId }] },
         [Effect.persistReplay id (serialize f'),
          Effect.spawn group plan])

/-- Claim-before-spawn: successful `start` head is this ID's replay
persist (with the claimed filter); the spawn is in the tail. -/
theorem claim_before_spawn {r : Registry} {id grantId group : String}
    {plan : ByteArray} {r' : Registry} {effects : List Effect}
    (h : start r id grantId group plan = Except.ok (r', effects)) :
    effects.head?
      = some (Effect.persistReplay id (serialize r'.filter))
    ∧ Effect.spawn group plan ∈ effects.tail := by
  unfold start at h
  cases hc : claim r.filter id with
  | none => simp [hc] at h
  | some f' =>
      simp [hc] at h
      obtain ⟨rfl, rfl⟩ := h
      simp

/-- Duplicate IDs never spawn: claimed ID → exactly the
`duplicate_never_spawns` error, and no `ok` (hence no effects). -/
theorem duplicate_no_effects {r : Registry} {id grantId group : String}
    {plan : ByteArray} (hclaimed : claimedId r.filter id) :
    start r id grantId group plan = Except.error "duplicate_never_spawns"
    ∧ ∀ (r' : Registry) (effects : List Effect),
        start r id grantId group plan ≠ Except.ok (r', effects) := by
  have hnone : claim r.filter id = none := claim_none_iff.mpr hclaimed
  have herr : start r id grantId group plan
      = Except.error "duplicate_never_spawns" := by
    simp [start, hnone]
  refine ⟨herr, ?_⟩
  intro r' effects hok
  rw [herr] at hok
  cases hok

/-- Non-terminal → `exited`; terminal entries are absorbing. -/
def completeEntry (id : ExecId) (e : Entry) : Entry :=
  if e.id = id ∧ e.state ≠ .exited ∧ e.state ≠ .lost then
    { e with state := .exited }
  else
    e

/-- Non-terminal → `lost`; terminal entries (incl. `exited`) absorb. -/
def failEntry (id : ExecId) (e : Entry) : Entry :=
  if e.id = id ∧ e.state ≠ .exited ∧ e.state ≠ .lost then
    { e with state := .lost }
  else
    e

theorem completeEntry_terminal {id : ExecId} {e : Entry}
    (h : e.state = .exited ∨ e.state = .lost) :
    completeEntry id e = e := by
  rcases h with h | h <;> simp [completeEntry, h]

theorem failEntry_terminal {id : ExecId} {e : Entry}
    (h : e.state = .exited ∨ e.state = .lost) :
    failEntry id e = e := by
  rcases h with h | h <;> simp [failEntry, h]

/-- Mark `id` exited (if an entry for it is still non-terminal). -/
def complete (r : Registry) (id : ExecId) : Registry :=
  { r with entries := r.entries.map (completeEntry id) }

/-- Mark `id` lost/exited-failed (if still non-terminal). -/
def fail (r : Registry) (id : ExecId) : Registry :=
  { r with entries := r.entries.map (failEntry id) }

/-- Under `process.sync`: live entry absent from active set → `lost`. -/
def syncEntry (active : List ExecId) (e : Entry) : Entry :=
  if (e.state = .starting ∨ e.state = .running) ∧ e.id ∉ active then
    { e with state := .lost }
  else
    e

/-- Reconcile against the Node's authoritative active set. -/
def onSync (r : Registry) (active : List ExecId) : Registry :=
  { r with entries := r.entries.map (syncEntry active) }

theorem syncEntry_absent_lost {active : List ExecId} {e : Entry}
    (hs : e.state = .starting ∨ e.state = .running)
    (ha : e.id ∉ active) :
    syncEntry active e = { e with state := .lost } := by
  simp [syncEntry, hs, ha]

/-- Sync-absent becomes lost: `starting` entry absent from the Node's
active set is `lost` after `onSync`. -/
theorem sync_absent_lost {r : Registry} {active : List ExecId} {e : Entry}
    (he : e ∈ r.entries) (hs : e.state = .starting)
    (ha : e.id ∉ active) :
    ∃ e', e' ∈ (onSync r active).entries ∧ e'.id = e.id
      ∧ e'.state = .lost := by
  refine ⟨syncEntry active e, ?_, ?_, ?_⟩
  · show syncEntry active e ∈ r.entries.map (syncEntry active)
    exact List.mem_map.mpr ⟨e, he, rfl⟩
  · rw [syncEntry_absent_lost (Or.inl hs) ha]
  · rw [syncEntry_absent_lost (Or.inl hs) ha]

theorem syncEntry_terminal {active : List ExecId} {e : Entry}
    (h : e.state = .exited ∨ e.state = .lost) :
    syncEntry active e = e := by
  have hcond : ¬ ((e.state = .starting ∨ e.state = .running)
      ∧ e.id ∉ active) := by
    rintro ⟨hs, -⟩
    rcases hs with hs | hs <;> rcases h with ht | ht <;>
      rw [ht] at hs <;> cases hs
  simp [syncEntry, hcond]

/-- Terminal states absorb under sync: `exited`/`lost` survives `onSync`. -/
theorem terminal_absorbing {r : Registry} {active : List ExecId}
    {e : Entry} (he : e ∈ r.entries)
    (h : e.state = .exited ∨ e.state = .lost) :
    ∃ e', e' ∈ (onSync r active).entries ∧ e' = e := by
  refine ⟨e, ?_, rfl⟩
  show e ∈ r.entries.map (syncEntry active)
  exact List.mem_map.mpr ⟨e, he, syncEntry_terminal h⟩

/-- Design-name alias for `no_replay_after_claim`. -/
theorem no_replay_after_persist {f g : Filter} {target other : ExecId}
    (hclaim : claim f other = some g) (h : claimedId f target) :
    claimedId g target :=
  no_replay_after_claim hclaim h

/-- Design-name alias for `sync_absent_lost` (starting case). -/
theorem sync_absent_becomes_lost {r : Registry} {active : List ExecId} {e : Entry}
    (he : e ∈ r.entries) (hs : e.state = .starting) (ha : e.id ∉ active) :
    ∃ e', e' ∈ (onSync r active).entries ∧ e'.id = e.id ∧ e'.state = .lost :=
  sync_absent_lost he hs ha

end Rc.ReplayRegistry
