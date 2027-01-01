import Rc.FFI
import Rc.RealFFI
import Rc.Core
import Rc.Json
import Rc.WsRelay
import Rc.Enrollment
import Rc.NodeClient
import Rc.Permit
import Rc.LiveMcp
import Rc.NodeLockStore
import Rc.NodeFrames
import Rc.NodePty
import Rc.NodeHandshake
import Rc.NonceStore

/-!
# Rc.NodeAgent: Multi-uplink Ed25519-authenticated TLS/WS Node agent (`rc run`)

Transport + supervision only; verified frame handling lives in `Rc.NodeFrames`,
the upgrade handshake in `Rc.NodeHandshake`.

Diagnostics (2027-01-01 fermac outage follow-up):
- All lifecycle lines go to stderr: stdout is block-buffered when launchd /
  systemd redirect it to a log file, which hid `connecting`/`online` for hours.
- `RC_SLOW_OP_MS` (default 200, 0=off): any single ws_encode / ws_decode /
  tls_write op over the threshold is logged with byte counts — catches O(N²)
  regressions (the outage root cause) before they wedge a Node for hours.
- `RC_WATCHDOG_MS` (default 15000, 0=off): `supervise` exits nonzero (the
  service manager restarts the daemon) if a connected bridgeLoop stops
  ticking, logging the exact phase and queue depths.
- Ping/pong deadlines use the MONOTONIC clock (`IO.monoMsNow`); the previous
  wall-clock deadlines could stall forever on a backward clock step because
  Nat subtraction truncates.
-/
namespace Rc.NodeAgent

open Rc.NodeFrames

/-- Per-uplink diagnostics shared between the bridgeLoop task and `supervise`. -/
structure NodeDiag where
  wd : IO.Ref (Nat × String × Nat × Nat) -- lastTickMono, phase, txQueued, inFlight
  conn : IO.Ref Bool
  slowMs : Nat

private def tick (d : NodeDiag) (phase : String) (tx : NodePty.TxQueue) : IO Unit := do
  let now ← IO.monoMsNow
  let q := (← tx.frames.get).length
  let inf ← tx.inFlight.get
  d.wd.set (now, phase, q, inf)

private def sendMasked (h : UInt32) (op : WsRelay.WsOpcode) (payload : ByteArray)
    (slowMs : Nat) : IO Bool := do
  let mask ← FFI.freshBytes 4
  let t0 ← IO.monoMsNow
  let frame := WsRelay.encodeClientFrame op payload mask
  let t1 ← IO.monoMsNow
  if slowMs > 0 && t1 - t0 > slowMs then
    IO.eprintln s!"slow op=ws_encode bytes={payload.size} ms={t1 - t0}"
  let ok ← RealFFI.tlsWrite h frame
  let t2 ← IO.monoMsNow
  if slowMs > 0 && t2 - t1 > slowMs then
    IO.eprintln s!"slow op=tls_write bytes={frame.size} ms={t2 - t1}"
  pure ok

partial def drainFrames (ctx : NodeFrames.NodeCtx) (tx : NodePty.TxQueue)
    (h : UInt32) (buf : ByteArray) (slowMs : Nat) : IO (Bool × ByteArray) := do
  if WsRelay.frameBufferTooLarge buf then
    let _ ← sendMasked h .close ByteArray.empty slowMs
    pure (false, ByteArray.empty)
  else
    let t0 ← IO.monoMsNow
    let decoded := WsRelay.decodeFrame buf
    let t1 ← IO.monoMsNow
    if slowMs > 0 && t1 - t0 > slowMs then
      IO.eprintln s!"slow op=ws_decode bytes={buf.size} ms={t1 - t0}"
    match decoded with
    | none => pure (true, buf)
    | some (f, rem) =>
        match f.opcode with
        | .close =>
            let _ ← sendMasked h .close ByteArray.empty slowMs
            pure (false, ByteArray.empty)
        | .ping =>
            let ok ← sendMasked h .pong f.payload slowMs
            if !ok then pure (false, ByteArray.empty) else drainFrames ctx tx h rem slowMs
        | .pong => drainFrames ctx tx h rem slowMs
        | .text | .binary =>
            NodeFrames.handleTextMsg ctx tx ((String.fromUTF8? f.payload).getD "")
            drainFrames ctx tx h rem slowMs
        | _ => drainFrames ctx tx h rem slowMs

private def flushTx (tx : NodePty.TxQueue) (h : UInt32) (slowMs : Nat) : IO Bool := do
  let pending ← tx.drain
  for bs in pending do
    if !(← sendMasked h .text bs slowMs) then return false
  pure true

partial def bridgeLoop (ctx : NodeFrames.NodeCtx) (tx : NodePty.TxQueue)
    (h : UInt32) (buf : ByteArray) (lastRxMs : Nat) (pingSentAt : Option Nat)
    (d : NodeDiag) : IO String := do
  let ptyRef := ctx.2.2.2.1
  let slowMs := d.slowMs
  tick d "flushTx" tx
  if !(← flushTx tx h slowMs) then return "tx_flush_failed"
  tick d "drainFrames" tx
  let (alive, buf) ← drainFrames ctx tx h buf slowMs
  if !alive then return "ws_closed_or_oversize"
  if !(← flushTx tx h slowMs) then return "tx_flush_failed"
  if let some p ← ptyRef.get then
    match ← RealFFI.pollFd p.fd 10 with
    | some true =>
        match ← RealFFI.socketRead p.fd 16384 with
        | some bs =>
            if bs.size == 0 then closePty p; ptyRef.set none
            else if !(← sendMasked h .text bs slowMs) then return "pty_tx_failed"
        | none => closePty p; ptyRef.set none
    | _ => pure ()
  let queued := !(← tx.frames.get).isEmpty
  let busy := (← tx.inFlight.get) > 0 || (← ptyRef.get).isSome
  let pollMs : UInt32 := if queued then 0 else if busy then 10 else 250
  tick d "tlsPoll" tx
  match ← RealFFI.tlsPoll h pollMs with
  | none => return "tls_poll_error"
  | some false =>
      let now ← IO.monoMsNow
      match pingSentAt with
      | some t =>
          if now - t ≥ 15000 then return "ping_timeout"
          else bridgeLoop ctx tx h buf lastRxMs pingSentAt d
      | none =>
          if now - lastRxMs ≥ 20000 then
            if !(← sendMasked h .ping ByteArray.empty slowMs) then return "ping_write_failed"
            else bridgeLoop ctx tx h buf lastRxMs (some now) d
          else bridgeLoop ctx tx h buf lastRxMs none d
  | some true =>
      tick d "tlsRead" tx
      match ← RealFFI.tlsRead h 32768 with
      | none => return "tls_read_error"
      | some bs =>
          if bs.size == 0 then return "tls_eof"
          else
            let now ← IO.monoMsNow
            bridgeLoop ctx tx h (buf ++ bs) now none d

partial def runLoop (e : Enrollment.Entry) (revokedFlag : IO.Ref Bool)
    (env : LiveMcp.ProcEnv) (lockRef : LockRef) (nonceRef : IO.Ref NonceStore.Registry)
    (d : NodeDiag) : IO Unit := do
  IO.eprintln s!"rc-node [{e.name}/{e.deviceId}] @{← FFI.nowMs}: connecting to {e.url}"
  match ← NodeHandshake.connectWs e with
  | .error "revoked" =>
      IO.eprintln s!"rc-node [{e.name}/{e.deviceId}] @{← FFI.nowMs}: revoked (410 Gone, signed tombstone); removing uplink"
      revokedFlag.set true
  | .error err =>
      IO.eprintln s!"rc-node [{e.name}/{e.deviceId}] @{← FFI.nowMs}: {err}; retrying in 3s"
      IO.sleep 3000; runLoop e revokedFlag env lockRef nonceRef d
  | .ok (h, leftover) =>
      let initMs ← IO.monoMsNow
      d.conn.set true
      d.wd.set (initMs, "connect", 0, 0)
      IO.eprintln s!"rc-node [{e.name}/{e.deviceId}] @{← FFI.nowMs}: online"
      let ptyRef ← IO.mkRef (none : Option ActivePty)
      let ptyGrantRef : NodeFrames.PtyGrantRef ← IO.mkRef none
      let clk : Permit.ClockPolicy := ⟨⟨← NodeHandshake.clockSkewMs⟩⟩
      let ctx := (e, env, lockRef, ptyRef, ptyGrantRef, clk, nonceRef)
      let tx ← NodePty.TxQueue.init
      let reason ← try bridgeLoop ctx tx h leftover initMs none d finally
        d.conn.set false
        if let some p ← ptyRef.get then closePty p
        let _ ← RealFFI.tlsClose h
      IO.eprintln s!"rc-node [{e.name}/{e.deviceId}] @{← FFI.nowMs}: disconnected ({reason}); reconnecting in 3s"
      IO.sleep 3000; runLoop e revokedFlag env lockRef nonceRef d

partial def runAll (es : List Enrollment.Entry) : IO UInt32 := do
  let slowMs ← NodeHandshake.envNat "RC_SLOW_OP_MS" 200
  let watchdogMs ← NodeHandshake.envNat "RC_WATCHDOG_MS" 15000
  let mut items : List (Enrollment.Entry × IO.Ref Bool × IO.Ref Bool ×
    Task (Except IO.Error Unit) × NodeDiag) := []
  for e in es do
    let revFlag ← IO.mkRef false
    let handledFlag ← IO.mkRef false
    let env ← mkProcEnv
    let lockRef : LockRef ← IO.mkRef none
    let nonceRef : IO.Ref NonceStore.Registry ← IO.mkRef ([] : NonceStore.Registry)
    let diag : NodeDiag := ⟨← IO.mkRef (0, "init", 0, 0), ← IO.mkRef false, slowMs⟩
    match NodeLockStore.lockPath (← Enrollment.configDir) e.deviceId with
    | some path =>
        match ← NodeLockStore.loadLock path with
        | some loaded => lockRef.set (some loaded)
        | none => pure ()
    | none => pure ()
    let t ← IO.asTask (prio := .dedicated) (runLoop e revFlag env lockRef nonceRef diag)
    items := (e, revFlag, handledFlag, t, diag) :: items
  let rec supervise : IO UInt32 := do
    let mut anyAlive := false
    for (e, revFlag, handledFlag, t, diag) in items do
      if (← revFlag.get) && !(← handledFlag.get) then
        let _ ← Enrollment.remove e.url e.deviceId
        handledFlag.set true
      if !(← IO.hasFinished t) then anyAlive := true
      if watchdogMs > 0 && (← diag.conn.get) then
        let (lastTick, phase, q, inf) ← diag.wd.get
        let now ← IO.monoMsNow
        if now - lastTick > watchdogMs then
          IO.eprintln s!"watchdog: bridgeLoop stalled {now - lastTick}ms phase={phase} tx_q={q} in_flight={inf} device={e.deviceId}; exiting nonzero for service restart"
          return 1
    if !anyAlive then pure 0
    else
      IO.sleep 250
      supervise
  supervise

end Rc.NodeAgent
