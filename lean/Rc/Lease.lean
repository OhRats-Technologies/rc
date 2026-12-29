import Rc.Core

/-!
# Rc.Lease: Typestate execution leases with parametric policy

Zero magic constants: `LeasePolicy` supplies `reattachGrace`, `termGrace`,
and optional `maxRuntime` in `MonoMs` (no hardcoded `60000`, `350`, or `CAP`).

Typestate sum type makes illegal states unrepresentable:
- `managed` / `scheduled` have no `attachment` or `graceAt` fields.
- `terminating` has only `killAt`.
- `closed` has zero deadlines and zero attachment.
-/
namespace Rc.Lease

/-- Caller-supplied monotonic grace and runtime bounds. -/
structure LeasePolicy where
  reattachGrace : MonoMs
  termGrace : MonoMs
  maxRuntime : Option MonoMs
deriving DecidableEq, Repr

/-- Lifetime class when creating a lease. -/
inductive Kind where
  | attached
  | managed
  | scheduled
deriving DecidableEq, Repr

/-- Exact reachable lease states. -/
inductive Lease where
  | attached    (holder : String) (maxAt : Option MonoMs)
  | detached    (graceAt : MonoMs) (maxAt : Option MonoMs)
  | managed     (scheduled : Bool) (maxAt : Option MonoMs)
  | terminating (killAt : MonoMs)
  | closed
deriving DecidableEq, Repr

def create (pol : LeasePolicy) (now : MonoMs) (k : Kind) : Lease :=
  let maxAt := pol.maxRuntime.map fun d => now + d
  match k with
  | .attached => .detached (now + pol.reattachGrace) maxAt
  | .managed => .managed false maxAt
  | .scheduled => .managed true maxAt

def isActive : Lease → Bool
  | .closed => false
  | _ => true

def minOpt (a b : Option MonoMs) : Option MonoMs :=
  match a, b with
  | none, x => x
  | x, none => x
  | some x, some y => some (min x y)

/-- Next deadline that will fire a signal, if any. -/
def nextDeadline : Lease → Option MonoMs
  | .attached _ maxAt => maxAt
  | .detached graceAt maxAt => minOpt (some graceAt) maxAt
  | .managed _ maxAt => maxAt
  | .terminating killAt => some killAt
  | .closed => none

def due (d : Option MonoMs) (now : MonoMs) : Bool :=
  match d with
  | some t => decide (t ≤ now)
  | none => false

/-- Attach a single writer. Only `attached`/`detached` leases are attachable;
reattaching cancels the detach grace automatically by constructor change. -/
def attach (l : Lease) (controller : String) : Except String Lease :=
  match l with
  | .attached _ maxAt => .ok (.attached controller maxAt)
  | .detached _ maxAt => .ok (.attached controller maxAt)
  | .managed false _ => .error "managed_never_attachable"
  | .managed true _ => .error "scheduled_never_attachable"
  | .terminating _ => .error "terminating_not_attachable"
  | .closed => .error "closed_not_attachable"

/-- Detach by current holder starts the reattach grace; non-holders are a no-op. -/
def detach (pol : LeasePolicy) (l : Lease) (controller : String) (now : MonoMs) : Lease :=
  match l with
  | .attached holder maxAt =>
      if holder = controller then .detached (now + pol.reattachGrace) maxAt else l
  | _ => l

/-- Request termination: enters `terminating` with `now + pol.termGrace`. -/
def terminate (pol : LeasePolicy) (l : Lease) (now : MonoMs) : Lease :=
  match l with
  | .closed => .closed
  | .terminating _ => l
  | _ => .terminating (now + pol.termGrace)

/-- Advance lease to monotonic time `now`. Returns `(nextLease, signal?)`.
- Active deadline expiry emits `some .term` and enters `.terminating`.
- `terminating` deadline expiry emits `some .kill` and enters `.closed`.
- `closed` is terminal and never fires again. -/
def onTick (pol : LeasePolicy) (l : Lease) (now : MonoMs) : Lease × Option Signal :=
  match l with
  | .attached _ maxAt =>
      if due maxAt now then (.terminating (now + pol.termGrace), some .term) else (l, none)
  | .detached graceAt maxAt =>
      if decide (graceAt ≤ now) || due maxAt now then
        (.terminating (now + pol.termGrace), some .term)
      else (l, none)
  | .managed _ maxAt =>
      if due maxAt now then (.terminating (now + pol.termGrace), some .term) else (l, none)
  | .terminating killAt =>
      if decide (killAt ≤ now) then (.closed, some .kill) else (l, none)
  | .closed => (.closed, none)

/-! ### Theorems -/

theorem single_writer {l l' : Lease} {c : String}
    (h : attach l c = .ok l') :
    ∃ maxAt, l' = .attached c maxAt := by
  cases l with
  | attached _ maxAt => simp [attach] at h; exact ⟨maxAt, h.symm⟩
  | detached _ maxAt => simp [attach] at h; exact ⟨maxAt, h.symm⟩
  | managed s _ => cases s <;> simp [attach] at h
  | terminating _ => simp [attach] at h
  | closed => simp [attach] at h

theorem managed_never_attachable (s : Bool) (maxAt : Option MonoMs) (c : String) :
    (attach (.managed s maxAt) c).isOk = false := by
  cases s <;> rfl

theorem closed_terminal (pol : LeasePolicy) (now : MonoMs) :
    onTick pol .closed now = (.closed, none) := rfl

/-- Kill escalation is terminal: once `kill` fires, no later tick ever fires. -/
theorem kill_fires_at_most_once (pol : LeasePolicy) {l : Lease} {now now2 : MonoMs}
    (h : (onTick pol l now).2 = some .kill) :
    (onTick pol (onTick pol l now).1 now2).2 = none := by
  cases l with
  | attached _ maxAt =>
      simp only [onTick] at h; split at h <;> cases h
  | detached graceAt maxAt =>
      simp only [onTick] at h; split at h <;> cases h
  | managed _ maxAt =>
      simp only [onTick] at h; split at h <;> cases h
  | terminating killAt =>
      simp only [onTick] at h
      split at h
      · rename_i hdue; simp [onTick, hdue]
      · cases h
  | closed => simp [onTick] at h

theorem detach_nonholder_noop (pol : LeasePolicy) {h c : String}
    {maxAt : Option MonoMs} {now : MonoMs} (hne : h ≠ c) :
    detach pol (.attached h maxAt) c now = .attached h maxAt := by
  simp [detach, hne]

end Rc.Lease
