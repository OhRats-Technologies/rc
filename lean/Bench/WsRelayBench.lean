import Rc.WsRelay

/-!
# Bench.WsRelayBench: regression gate for the O(N²) ByteArray.data mask loop.

Masks + unmasks a 1 MiB frame through the real `WsRelay.encodeClientFrame` /
`decodeFrame` path (compiled) and fails if the round trip takes ≥ 50 ms.
Before the 2027-01-01 fix, per-byte `data` projection reads copied the whole buffer per
byte (O(N²)); a 1 MiB frame took minutes of 100% CPU. Build + run from `lean/`:

  lake build rc-bench && .lake/build/bin/rc-bench
-/

open Rc WsRelay

def main : IO UInt32 := do
  let n := 1048576 -- 1 MiB
  let payload := ByteArray.mk (Array.replicate n (65 : UInt8))
  let mask := ByteArray.mk #[(1 : UInt8), 2, 3, 4]
  let t0 ← IO.monoMsNow
  let framed := encodeClientFrame .binary payload mask
  let t1 ← IO.monoMsNow
  let ok ← match decodeFrame framed with
    | some (f, rest) => pure (f.opcode == .binary && f.payload == payload && rest.size == 0)
    | none => pure false
  let t2 ← IO.monoMsNow
  let encMs := t1 - t0
  let totalMs := t2 - t0
  IO.println s!"bench: 1MiB mask={encMs}ms roundtrip={totalMs}ms ok={ok}"
  if !ok then do IO.eprintln "bench: FAIL roundtrip mismatch"; pure 1
  else if totalMs ≥ 50 then do
    IO.eprintln s!"bench: FAIL {totalMs}ms ≥ 50ms (O(N²) regression?)"
    pure 1
  else do IO.println "bench: ok"; pure 0
