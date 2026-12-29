/-
Execution leases: timer-enforced lifetime bounds for one execution
(port of `components/execution-runtime/executionruntime/leases.go`).

Pure core only: every deadline is checked by `onTick` on an explicit
tick event (timer-enforced by construction in the shim, which arms a
timer and delivers `LeaseEvent.tick`); there is no background polling
and no mutable lease state.

Semantics ported from Go:
- `attached` leases are attachable (one writer, held in the single
  `attachment` field); `managed`/`scheduled` never are.
- `detach` by the current holder starts the 60 s reattach grace;
  a non-holder detach is a no-op.
- `maxDeadline` bounds total runtime; `termDeadline` (set by
  `terminate`) bounds the grace after a terminate signal, after which
  `onTick` escalates to `Signal.kill`. Detached/max expiry requests
  `Signal.term`.
- Expiry fires at most once: firing clears every deadline and the
  attachment, so a later tick returns `none`.

`stepLease` emits no effects (always `[]`): a lease carries no
exec/group id. The composition layer maps a returned `Signal` to
`Effect.signalGroup execId sig` and arms `Effect.armTimer` from the
lease's remaining deadlines.

TODO proofs: none.
-/

import Rc.Effects

namespace Rc.ExecutionLease

open Rc

/-- Lifetime class that owns an execution lease. -/
inductive Lifetime where
  | attached
  | managed
  | scheduled
deriving DecidableEq, Repr

/-- Reattach grace after the attached controller detaches, in ms. -/
def REATTACH_GRACE_MS : Nat := 60000

/-- Grace window after a terminate signal, in ms. -/
def TERM_GRACE_MS : Nat := 350

/-- `UInt64` cap. `Time` is unbounded `Nat` here; saturation against
`CAP` only matters at the eventual `UInt64` refinement boundary. -/
def CAP : Nat := 2 ^ 64 - 1

/-- Saturating addition capped at `CAP` (mirrors Go `saturatingAdd`). -/
def satAdd (a b : Time) : Time := min (a + b) CAP

theorem satAdd_le_cap (a b : Time) : satAdd a b ≤ CAP := by
  unfold satAdd
  exact Nat.min_le_right _ _

theorem satAdd_eq_add_of_le {a b : Time} (h : a + b ≤ CAP) :
    satAdd a b = a + b := by
  unfold satAdd
  exact Nat.min_eq_left h

/-- Lease state for one execution. `attachment` is the single current
writer (`Option String` of controller ids); the three deadlines are
the reattach grace, the maximum runtime, and the post-terminate grace. -/
structure Lease where
  kind : Lifetime
  attachment : Option String
  detachedDeadline : Option Time
  maxDeadline : Option Time
  termDeadline : Option Time
  createdAt : Time
deriving DecidableEq, Repr

/-- Fresh lease (mirrors Go `NewLeases`): an attached lease starts
unattached with its reattach grace already running; a maximum runtime,
when given, becomes `maxDeadline`. -/
def newLease (now : Time) (kind : Lifetime) (maxRuntimeMs : Option Time) : Lease where
  kind := kind
  attachment := none
  detachedDeadline := match kind with
    | .attached => some (satAdd now REATTACH_GRACE_MS)
    | _ => none
  maxDeadline := maxRuntimeMs.map (fun d => satAdd now d)
  termDeadline := none
  createdAt := now

/-- Bind a controller as the single writer. Only `attached` leases are
attachable; attaching replaces any stale writer and cancels the
reattach grace. Managed/scheduled leases are never attachable. -/
def attach (l : Lease) (controller : String) : Except String Lease :=
  match l.kind with
  | .attached => .ok { l with attachment := some controller, detachedDeadline := none }
  | .managed => .error "managed_never_attachable"
  | .scheduled => .error "scheduled_never_attachable"

/-- Release the attachment and start the reattach grace. Only the
current holder can detach; anyone else is a no-op. -/
def detach (l : Lease) (controller : String) (now : Time) : Lease :=
  if l.attachment = some controller then
    { l with attachment := none,
             detachedDeadline := some (satAdd now REATTACH_GRACE_MS) }
  else
    l

/-- Start the grace window that follows a terminate signal
(mirrors Go `Terminate`); expiry of `termDeadline` escalates to kill. -/
def terminate (l : Lease) (now : Time) : Lease :=
  { l with termDeadline := some (satAdd now TERM_GRACE_MS) }

theorem terminate_sets_deadline {l : Lease} {now : Time} :
    (terminate l now).termDeadline = some (satAdd now TERM_GRACE_MS) := rfl

/-- Whether a deadline has been reached at `now`. -/
def due (deadline : Option Time) (now : Time) : Bool :=
  match deadline with
  | some d => decide (d ≤ now)
  | none => false

/-- Whether any lease deadline has passed at `now`. -/
def expired (l : Lease) (now : Time) : Bool :=
  due l.detachedDeadline now || due l.maxDeadline now || due l.termDeadline now

/-- The fired state: no attachment and no deadlines, so expiry can
never fire twice. -/
def cleared (l : Lease) : Lease :=
  { l with attachment := none, detachedDeadline := none,
           maxDeadline := none, termDeadline := none }

/-- Advance the lease to time `now`, returning the new state and any
signal the composition layer must deliver. Detached/max-deadline
expiry requests `term`; term-grace expiry escalates to `kill`.
Either firing clears all deadlines and the attachment. -/
def onTick (l : Lease) (now : Time) : Lease × Option Signal :=
  if due l.detachedDeadline now || due l.maxDeadline now then
    (cleared l, some .term)
  else if due l.termDeadline now then
    (cleared l, some .kill)
  else
    (l, none)

/-- Events driving a lease. -/
inductive LeaseEvent where
  | tick (now : Time)
  | attach (controller : String)
  | detach (controller : String) (now : Time)
deriving DecidableEq, Repr

/-- Step wrapper. Emits no effects: the lease has no exec/group id, so
the composition layer maps a returned `Signal` to
`Effect.signalGroup execId sig` and arms timers from the deadlines.
A failed attach is a no-op here; callers needing the error use
`attach` directly. -/
def stepLease (l : Lease) (e : LeaseEvent) : Lease × Option Signal × List Effect :=
  match e with
  | .tick now =>
      let (l', sig) := onTick l now
      (l', sig, [])
  | .attach controller =>
      match attach l controller with
      | .ok l' => (l', none, [])
      | .error _ => (l, none, [])
  | .detach controller now => (detach l controller now, none, [])

theorem single_writer {l l' : Lease} {c : String}
    (h : attach l c = .ok l') : l'.attachment = some c := by
  obtain ⟨kind, att, det, maxd, termd, created⟩ := l
  cases kind <;> simp [attach] at h
  subst h
  rfl

theorem managed_never_attachable {l : Lease} (h : l.kind = .managed) (c : String) :
    attach l c = .error "managed_never_attachable" := by
  obtain ⟨kind, att, det, maxd, termd, created⟩ := l
  change kind = Lifetime.managed at h
  subst h
  rfl

theorem scheduled_never_attachable {l : Lease} (h : l.kind = .scheduled) (c : String) :
    attach l c = .error "scheduled_never_attachable" := by
  obtain ⟨kind, att, det, maxd, termd, created⟩ := l
  change kind = Lifetime.scheduled at h
  subst h
  rfl

theorem reattach_cancels_grace {l l' : Lease} {c : String}
    (h : attach l c = .ok l') : l'.detachedDeadline = none := by
  obtain ⟨kind, att, det, maxd, termd, created⟩ := l
  cases kind <;> simp [attach] at h
  subst h
  rfl

theorem detach_nonholder_noop {l : Lease} {c : String} {now : Time}
    (h : l.attachment ≠ some c) : detach l c now = l := by
  simp [detach, h]

theorem detach_sets_grace {l : Lease} {c : String} {now : Time}
    (h : l.attachment = some c) :
    (detach l c now).detachedDeadline = some (satAdd now REATTACH_GRACE_MS) := by
  simp [detach, h]

theorem onTick_cleared (l : Lease) (now : Time) :
    onTick (cleared l) now = (cleared l, none) := by
  simp [onTick, cleared, due]

theorem expiry_fires_once {l : Lease} {now : Time} {sig : Signal}
    (h : (onTick l now).2 = some sig) (now2 : Time) :
    (onTick (onTick l now).1 now2).2 = none := by
  by_cases h1 : (due l.detachedDeadline now || due l.maxDeadline now) = true
  · have hf : (onTick l now).1 = cleared l := by simp [onTick, h1]
    rw [hf, onTick_cleared]
  · by_cases h2 : due l.termDeadline now = true
    · have hf : (onTick l now).1 = cleared l := by simp [onTick, h1, h2]
      rw [hf, onTick_cleared]
    · simp [onTick, h1, h2] at h

theorem onTick_of_not_expired {l : Lease} {now : Time}
    (h : expired l now = false) : onTick l now = (l, none) := by
  simp only [expired, Bool.or_eq_false_iff] at h
  obtain ⟨h12, h3⟩ := h
  obtain ⟨h1, h2⟩ := h12
  simp [onTick, h1, h2, h3]

end Rc.ExecutionLease
