import Rc.WebAuthn

/-!
# Bench.Base64Bench: regression gate for the native RFC 4648 base64 codec.

Known-answer vectors plus an 8 MiB encode→decode roundtrip through the real
`WebAuthn.encodeBase64Std` / `encodeBase64Url` / `decodeBase64` path (compiled,
C shim linked). Fails on any vector mismatch, roundtrip mismatch, rejected
valid input, accepted invalid input, or an 8 MiB roundtrip ≥ 500 ms. The former
pure-Lean codec boxed every byte (`bs.data.toList` + a non-tail-recursive cons
loop ~N/3 deep), taking seconds and risking stack overflow on multi-MiB
image_view payloads. Build + run from `lean/`:

  lake build rc-b64-bench && .lake/build/bin/rc-b64-bench
-/

open Rc WebAuthn

def checkVec (input std url : String) : Bool :=
  encodeBase64Std input.toUTF8 == std &&
  encodeBase64Url input.toUTF8 == url &&
  decodeBase64 std == some input.toUTF8 &&
  decodeBase64 url == some input.toUTF8

def main : IO UInt32 := do
  -- RFC 4648 §10 vectors (std padded; url unpadded)
  let vectors : List (String × String × String) := [
    ("", "", ""),
    ("f", "Zg==", "Zg"),
    ("fo", "Zm8=", "Zm8"),
    ("foo", "Zm9v", "Zm9v"),
    ("foob", "Zm9vYg==", "Zm9vYg"),
    ("fooba", "Zm9vYmE=", "Zm9vYmE"),
    ("foobar", "Zm9vYmFy", "Zm9vYmFy")]
  let vecsOk := vectors.all fun (input, std, url) => checkVec input std url
  -- high-bit vector: std '+'/'/' vs url '-'/'_' (2 bytes -> 3 chars + pad)
  let hi := ByteArray.mk #[(0xfb : UInt8), 0xff]
  let hiOk := encodeBase64Std hi == "+/8=" && encodeBase64Url hi == "-_8" &&
    decodeBase64 "+/8=" == some hi && decodeBase64 "-_8" == some hi
  -- every byte value 0..255 roundtrips
  let allBytes := ByteArray.mk ((Array.range 256).map fun i => UInt8.ofNat (i % 256))
  let allOk := decodeBase64 (encodeBase64Std allBytes) == some allBytes &&
    decodeBase64 (encodeBase64Url allBytes) == some allBytes
  -- lenient decode: ignored chars anywhere, both alphabets mixed
  let lenientOk := decodeBase64 "Zm9v\nYmFy " == some ("foobar".toUTF8) &&
    decodeBase64 "Zm9v YmFy" == some ("foobar".toUTF8) &&
    decodeBase64 "+/8=" == decodeBase64 "-_8"
  -- invalid input rejected: bad char, dangling single sextet
  let rejOk := (decodeBase64 "Zm9v!").isNone && (decodeBase64 "Z").isNone &&
    (decodeBase64 "Zm9vYmFyZ").isNone
  if !vecsOk || !hiOk || !allOk || !lenientOk || !rejOk then
    IO.eprintln s!"bench: FAIL vectors vecs={vecsOk} hi={hiOk} all={allOk} lenient={lenientOk} rej={rejOk}"
    pure 1
  else do
    let n := 8388608 -- 8 MiB (the image_view size cap)
    let payload := ByteArray.mk (Array.replicate n (65 : UInt8))
    let t0 ← IO.monoMsNow
    let b64 := encodeBase64Std payload
    let t1 ← IO.monoMsNow
    let back := decodeBase64 b64
    let t2 ← IO.monoMsNow
    let rtOk := back == some payload
    let encMs := t1 - t0
    let totalMs := t2 - t0
    IO.println s!"bench: 8MiB b64 encode={encMs}ms roundtrip={totalMs}ms ok={rtOk}"
    if !rtOk then do IO.eprintln "bench: FAIL roundtrip mismatch"; pure 1
    else if totalMs ≥ 500 then do
      IO.eprintln s!"bench: FAIL {totalMs}ms ≥ 500ms (boxed-list regression?)"
      pure 1
    else do IO.println "bench: ok"; pure 0
