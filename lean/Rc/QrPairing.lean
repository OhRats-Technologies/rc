import Rc.FFI
import Rc.Effects

/-!
QR pairing FSM (login + node-enrollment unified): a device shows a
QR code, an authenticated phone/browser approves or denies it, the
device polls then claims the outcome exactly once. TTL 300000 ms.
Fixes: `approve` and `deny` BOTH require an authenticated session AND
a consumed step-up (facts from `Rc.AuthAcceptance` passed as `Bool`s;
no passkey re-verification here). Plaintext code/poll secret are never
stored: `Pairing` has no plain-code field, only `FFI.sha256` digests
(`code_never_stored_plain`). Poll budget: bad secret → attempts+1,
5th bad poll locks `denied`; pending ⇒ attempts < 5
(`PendingAttemptsOk`), also enforced in poll/approve. Poll yields a
word only for a correct secret (else `none`); expiry reported derived.
TODO proofs / wiring (not proved here, not faked):
- Reachable-state fold of `PendingAttemptsOk` over traces (`Rc.Step`).
- Serialization/persistence + HTTP poll mapping (shim; `step` effects
  are `[]`); shim keeps the code exactly 6 chars, poll secret fresh,
  pairing ids unique (`FFI.freshBytes`).
-/

namespace Rc.QrPairing

/-- Login vs. node enrollment: one FSM, kind carried through to `claim`. -/
inductive PairingKind where | login | enroll
deriving DecidableEq, Repr

/-- Lifecycle; `claimed` is terminal single-use success. -/
inductive Status where | pending | approved | denied | expired | claimed
deriving DecidableEq, Repr

/-- One pairing. No plain-code/poll-secret field exists: only digests. -/
structure Pairing where
  id : String
  kind : PairingKind
  codeHash : ByteArray
  pollSecretHash : ByteArray
  createdAt : Time
  expiresAt : Time
  status : Status
  attempts : Nat
  approvedBy : Option String
deriving DecidableEq

structure State where
  pairings : List Pairing
deriving DecidableEq

/-- Pending ⇒ under poll budget (the 5th bad poll locks instead). -/
def PendingAttemptsOk (p : Pairing) : Prop :=
  p.status = .pending → p.attempts < 5

/-- Fresh pending pairing storing only the two `FFI.sha256` digests. -/
noncomputable def newPairing (id : String) (kind : PairingKind)
    (codePlain pollSecretPlain : ByteArray) (now : Time) : Pairing :=
  { id := id, kind := kind, codeHash := FFI.sha256 codePlain,
    pollSecretHash := FFI.sha256 pollSecretPlain, createdAt := now,
    expiresAt := now + 300000, status := .pending, attempts := 0, approvedBy := none }

/-- Poll one pairing. Correct secret: status word (pending/approved
past expiry reports `.expired`), no mutation except locking a corrupt
pending/attempts≥5 pairing. Bad secret: attempts+1, locking to
`.denied` at 5, word `none` (uniform rejection, no existence leak). -/
noncomputable def pollPairing (p : Pairing) (pollSecretPlain : ByteArray) (now : Time) :
    Pairing × Option Status :=
  if decide (FFI.sha256 pollSecretPlain = p.pollSecretHash) then
    match p.status with
    | .pending =>
      if decide (now < p.expiresAt) then
        if decide (p.attempts < 5) then (p, some .pending)
        else ({ p with status := .denied }, some .denied)
      else (p, some .expired)
    | .approved =>
      (p, some (if decide (now < p.expiresAt) then .approved else .expired))
    | .denied => (p, some .denied)
    | .expired => (p, some .expired)
    | .claimed => (p, some .claimed)
  else
    match p.status with
    | .pending =>
      if decide (5 ≤ p.attempts + 1) then
        ({ p with attempts := p.attempts + 1, status := .denied }, none)
      else ({ p with attempts := p.attempts + 1 }, none)
    | _ => (p, none)

/-- Approve: session + consumed step-up + correct code + pending +
unexpired + budget left, all required; else unchanged/rejected. -/
noncomputable def approvePairing (p : Pairing) (codePlain : ByteArray)
    (sessionOk stepupConsumed : Bool) (approver : String) (now : Time) : Pairing × Bool :=
  if sessionOk && stepupConsumed && decide (FFI.sha256 codePlain = p.codeHash)
      && decide (p.status = .pending) && decide (now < p.expiresAt)
      && decide (p.attempts < 5) then
    ({ p with status := .approved, approvedBy := some approver }, true)
  else (p, false)

/-- Deny: session AND consumed step-up both required (the fix). -/
def denyPairing (p : Pairing) (sessionOk stepupConsumed : Bool) (now : Time) : Pairing × Bool :=
  if sessionOk && stepupConsumed && decide (p.status = .pending)
      && decide (now < p.expiresAt) then
    ({ p with status := .denied }, true)
  else (p, false)

/-- Claim: approved + unexpired → `.claimed` (single-use); else reject. -/
def claimPairing (p : Pairing) (now : Time) : Pairing × Bool :=
  if decide (p.status = .approved) && decide (now < p.expiresAt) then
    ({ p with status := .claimed }, true)
  else (p, false)

def findPairing (s : State) (id : String) : Option Pairing :=
  s.pairings.find? (fun p => decide (p.id = id))

/-- Replace every pairing with this id by `f p`. -/
def updatePairing (s : State) (id : String) (f : Pairing → Pairing) : State where
  pairings := s.pairings.map (fun p => if p.id = id then f p else p)

/-- Insert fresh pending pairing, replacing any same-id entry. -/
noncomputable def start (s : State) (id : String) (kind : PairingKind)
    (codePlain pollSecretPlain : ByteArray) (now : Time) : State where
  pairings := newPairing id kind codePlain pollSecretPlain now
    :: s.pairings.filter (fun p => decide (p.id ≠ id))
noncomputable def poll (s : State) (id : String) (pollSecretPlain : ByteArray) (now : Time) :
    State × Option Status :=
  match findPairing s id with
  | none => (s, none)
  | some p => let r := pollPairing p pollSecretPlain now
    (updatePairing s id (fun _ => r.1), r.2)
noncomputable def approve (s : State) (id : String) (codePlain : ByteArray)
    (sessionOk stepupConsumed : Bool) (approver : String) (now : Time) : State × Bool :=
  match findPairing s id with
  | none => (s, false)
  | some p => let r := approvePairing p codePlain sessionOk stepupConsumed approver now
    (updatePairing s id (fun _ => r.1), r.2)
def deny (s : State) (id : String) (sessionOk stepupConsumed : Bool) (now : Time) : State × Bool :=
  match findPairing s id with
  | none => (s, false)
  | some p => let r := denyPairing p sessionOk stepupConsumed now
    (updatePairing s id (fun _ => r.1), r.2)
def claim (s : State) (id : String) (now : Time) : State × Bool :=
  match findPairing s id with
  | none => (s, false)
  | some p => let r := claimPairing p now
    (updatePairing s id (fun _ => r.1), r.2)

/-- Pending pairings past expiry become `.expired`; nothing else moves. -/
def expireSweep (s : State) (now : Time) : State where
  pairings := s.pairings.map (fun p =>
    if decide (p.status = .pending) && decide (p.expiresAt ≤ now) then
      { p with status := .expired } else p)
/-- Events mirroring the operations; `sessionOk`/`stepupConsumed` are
`Rc.AuthAcceptance` facts, `approver` the session's user id. The shim
reads poll words/claim results from the named operations; `step`
threads state mutation only (persistence effects are a TODO above). -/
inductive Event where
  | start (id : String) (kind : PairingKind) (codePlain pollSecretPlain : ByteArray) (now : Time)
  | poll (id : String) (pollSecretPlain : ByteArray) (now : Time)
  | approve (id : String) (codePlain : ByteArray) (sessionOk stepupConsumed : Bool) (approver : String) (now : Time)
  | deny (id : String) (sessionOk stepupConsumed : Bool) (now : Time)
  | claim (id : String) (now : Time)
  | expireSweep (now : Time)
noncomputable def step (s : State) (e : Event) : State × List Effect :=
  match e with
  | .start id kind c ps now => (start s id kind c ps now, [])
  | .poll id ps now => ((poll s id ps now).1, [])
  | .approve id c so su a now => ((approve s id c so su a now).1, [])
  | .deny id so su now => ((deny s id so su now).1, [])
  | .claim id now => ((claim s id now).1, [])
  | .expireSweep now => (expireSweep s now, [])
section PairingTheorems
variable {p : Pairing} {codePlain pollSecretPlain : ByteArray}
variable {sessionOk stepupConsumed : Bool} {approver : String} {now now2 : Time}

/-- Approval found session + step-up + code + pending + unexpired +
budget in the pre-state; in particular step-up is required. -/
theorem approve_requires_stepup
    (h : (approvePairing p codePlain sessionOk stepupConsumed approver now).2 = true) :
    sessionOk = true ∧ stepupConsumed = true ∧ FFI.sha256 codePlain = p.codeHash
      ∧ p.status = .pending ∧ now < p.expiresAt ∧ p.attempts < 5 := by
  by_cases hc : (sessionOk && stepupConsumed
      && decide (FFI.sha256 codePlain = p.codeHash) && decide (p.status = .pending)
      && decide (now < p.expiresAt) && decide (p.attempts < 5)) = true
  · simp only [Bool.and_eq_true, decide_eq_true_eq] at hc
    exact ⟨hc.1.1.1.1.1, hc.1.1.1.1.2, hc.1.1.1.2, hc.1.1.2, hc.1.2, hc.2⟩
  · have e : approvePairing p codePlain sessionOk stepupConsumed approver now
        = (p, false) := by simp [approvePairing, hc]
    rw [e] at h; simp at h

/-- Denial likewise requires BOTH session and consumed step-up. -/
theorem deny_requires_stepup
    (h : (denyPairing p sessionOk stepupConsumed now).2 = true) :
    sessionOk = true ∧ stepupConsumed = true ∧ p.status = .pending
      ∧ now < p.expiresAt := by
  by_cases hc : (sessionOk && stepupConsumed && decide (p.status = .pending)
      && decide (now < p.expiresAt)) = true
  · simp only [Bool.and_eq_true, decide_eq_true_eq] at hc
    exact ⟨hc.1.1.1, hc.1.1.2, hc.1.2, hc.2⟩
  · have e : denyPairing p sessionOk stepupConsumed now = (p, false) := by
      simp [denyPairing, hc]
    rw [e] at h; simp at h

/-- An expired pairing is never approved, with any facts. -/
theorem expired_never_approved (hexp : p.expiresAt ≤ now) :
    (approvePairing p codePlain sessionOk stepupConsumed approver now).2 = false := by
  cases hb : (approvePairing p codePlain sessionOk stepupConsumed approver now).2 with
  | false => rfl
  | true =>
    have hlt : now < p.expiresAt := (approve_requires_stepup hb).2.2.2.2.1
    exact absurd hlt (fun h => Nat.lt_irrefl _ (Nat.lt_of_le_of_lt hexp h))

/-- An exhausted pairing (attempts ≥ 5) is never approved. -/
theorem approve_rejected_when_exhausted (ha : 5 ≤ p.attempts) :
    (approvePairing p codePlain sessionOk stepupConsumed approver now).2 = false := by
  cases hb : (approvePairing p codePlain sessionOk stepupConsumed approver now).2 with
  | false => rfl
  | true =>
    exfalso
    have hlt : p.attempts < 5 := (approve_requires_stepup hb).2.2.2.2.2
    omega

/-- First claim of an approved, unexpired pairing succeeds. -/
theorem claimPairing_approved (hp : p.status = .approved)
    (hnow : now < p.expiresAt) :
    claimPairing p now = ({ p with status := .claimed }, true) := by
  simp [claimPairing, hp, hnow]

/-- Single-use: after a successful claim any second claim, at any
clock, is rejected and changes nothing. -/
theorem claim_single_use (hp : p.status = .approved) (hnow : now < p.expiresAt) :
    claimPairing (claimPairing p now).1 now2 = ((claimPairing p now).1, false) := by
  rw [claimPairing_approved hp hnow]
  simp [claimPairing]

/-- The 5th bad poll (attempts = 4) increments to 5 and locks. -/
theorem bad_poll_locks_after_5 (hp : p.status = .pending) (ha : p.attempts = 4)
    (hbad : FFI.sha256 pollSecretPlain ≠ p.pollSecretHash) :
    (pollPairing p pollSecretPlain now).1.attempts = 5
      ∧ (pollPairing p pollSecretPlain now).1.status = .denied := by
  have h1 : decide (FFI.sha256 pollSecretPlain = p.pollSecretHash) = false := by
    simp [hbad]
  simp [pollPairing, h1, hp, ha]

private theorem claimPairing_id (q : Pairing) (t : Time) :
    (claimPairing q t).1.id = q.id := by unfold claimPairing; split <;> rfl
end PairingTheorems
section StateTheorems
variable {s : State} {id : String} {p : Pairing} {kind : PairingKind}
variable {codePlain pollSecretPlain : ByteArray} {now now2 : Time}

private theorem find?_map_update (l : List Pairing) (uid : String)
    (f : Pairing → Pairing) {q : Pairing} (hfp : (f q).id = q.id)
    (h : l.find? (fun x => decide (x.id = uid)) = some q) :
    (l.map (fun x => if x.id = uid then f x else x)).find?
        (fun x => decide (x.id = uid)) = some (f q) := by
  induction l with
  | nil => simp at h
  | cons a l ih =>
    by_cases ha : a.id = uid
    · have hq : q = a := by
        simp [List.find?, ha] at h
        exact h.symm
      subst hq
      simp [ha, hfp]
    · have h2 : l.find? (fun x => decide (x.id = uid)) = some q := by
        simpa [List.find?, ha] using h
      simpa [List.find?, ha] using ih h2

private theorem claim_some {q : Pairing} (h : findPairing s id = some q) :
    claim s id now = (updatePairing s id (fun _ => (claimPairing q now).1),
      (claimPairing q now).2) := by
  simp [claim, h]

/-- State-level single-use: a second claim of the same id is rejected. -/
theorem claim_single_use_state (hfind : findPairing s id = some p)
    (hp : p.status = .approved) (hnow : now < p.expiresAt) :
    (claim (claim s id now).1 id now2).2 = false := by
  have hfind1 : findPairing (claim s id now).1 id = some (claimPairing p now).1 := by
    have e1 : (claim s id now).1 = updatePairing s id (fun _ => (claimPairing p now).1) := by
      simp [claim, hfind]
    rw [e1]
    exact find?_map_update s.pairings id (fun _ => (claimPairing p now).1)
      (claimPairing_id p now) hfind
  simp [claim_some hfind1, claim_single_use hp hnow (now2 := now2)]

/-- The plaintext code is never stored: the only entry `start` can
add under this id carries `FFI.sha256` applications as its hashes. -/
theorem code_never_stored_plain
    (hp : p ∈ (start s id kind codePlain pollSecretPlain now).pairings)
    (hid : p.id = id) :
    p.codeHash = FFI.sha256 codePlain
      ∧ p.pollSecretHash = FFI.sha256 pollSecretPlain := by
  simp only [start, List.mem_cons, List.mem_filter, decide_eq_true_eq] at hp
  cases hp with
  | inl h => rw [h]; exact ⟨rfl, rfl⟩
  | inr h => exact absurd hid h.2
end StateTheorems

end Rc.QrPairing
