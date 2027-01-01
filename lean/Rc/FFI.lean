/-!
Axiom/extern boundary for the Lean-native RC runtime.

Everything in this file is *native*, never proved in Lean: cryptographic
primitives whose secret-bearing or hot-path forms must stay in constant-time
native code (OpenSSL EVP), the wall clock, and OS randomness. Every other
module may use these freely but must not introduce new external assumptions.
CI audits this with `#print axioms` per module and rejects `sorry`.

Status (2026-12-28 conversion): the *function* declarations below were
axioms; they are now `@[extern]` defs with fail-closed fallback bodies
(`pure false` / `pure none` / `pure #[]` / `#[]`), implemented in native
code by `lean/shim/rc_crypto.c` (hashes, HKDF, AES-GCM, clock, RNG) and
`lean/shim/rc_crypto_asym.c` (Ed25519, ECDSA P-256, X25519). In the
interpreter/kernel the fallback is what runs; in a native build the
extern string names the C symbol. Fallbacks fail closed (verify → false,
seal/open/sign → none, hashes → empty) so linking without the shim
degrades to errors, never to silent success — the same pattern as
`Rc.RealFFI`. The remaining `axiom`s are *specifications* (Props) about
those native implementations and stay assumed.

Why each family is irreducible here:
- SHA-256/512/1 / HKDF: specified functions; collision resistance is an
  assumption about the algorithm, correctness is pinned by fixtures.
- ECDSA P-256 verification: public-input operation, candidate for a
  proven pure-Lean replacement; until then native. Ed25519 verification
  likewise stays native here (`Rc.Ed25519Verify` is the pure-Lean
  candidate; it takes the SHA-512 digest as an `H` parameter, now
  instantiable with `FFI.sha512`).
- Ed25519 signing: secret-bearing native code for CLI login keygen;
  the Lean core never implements it.
- X25519: *secret* Diffie-Hellman — constant-time native only, forever.
- AES-256-GCM: *secret* key, hot path — native only; we axiomatize the
  AEAD seal/open spec and prove everything about framing above it.
- SHA-1: WebSocket `Sec-WebSocket-Accept` handshake only (SHA-1 is not
  used for any security decision; the digest is a protocol constant).

Extern table (extern strings must not be renamed; C side implements):

| Lean def | C symbol | Contract |
|---|---|---|
| `sha256` | `rc_ffi_sha256` | 32-byte SHA-256 digest |
| `sha512` | `rc_ffi_sha512` | 64-byte SHA-512 digest (Ed25519 `H`) |
| `sha1` | `rc_ffi_sha1` | 20-byte SHA-1 digest (WS accept) |
| `ed25519Verify` | `rc_ffi_ed25519_verify` | pub(32), msg, sig(64) → Bool |
| `ed25519Sign` | `rc_ffi_ed25519_sign` | seed(32), msg → some sig(64) / none |
| `ecdsaP256Verify` | `rc_ffi_ecdsa_p256_verify` | point(0x04‖x‖y), SHA-256 digest, DER sig → Bool |
| `x25519Pub` | `rc_ffi_x25519_pub` | 32-byte scalar → 32-byte public key; `#[]` on bad input |
| `x25519` | `rc_ffi_x25519` | scalar(32), public(32) → shared(32); `#[]` on bad/contributory-zero input |
| `hkdfSha256` | `rc_ffi_hkdf_sha256` | (salt, IKM, info, len) → len bytes (RFC 5869); `#[]` if len > 255·32 |
| `aesGcmSeal` | `rc_ffi_aes_gcm_seal` | key(32), nonce, AAD, pt → some (ct ‖ tag16) / none |
| `aesGcmOpen` | `rc_ffi_aes_gcm_open` | key(32), nonce, AAD, (ct ‖ tag16) → some pt / none |
| `nowMs` | `rc_ffi_now_ms` | IO: ms since Unix epoch (CLOCK_REALTIME) |
| `freshBytes` | `rc_ffi_fresh_bytes` | IO: `n` OS-random bytes; `#[]` on failure |

ABI note: pure externs return the bare result object; the two
`Bool`-returning externs return a plain `uint8_t` 0/1 (Lean's scalar
ABI for `Bool`, verified against generated C — a boxed `false` would
read as nonzero/true); `IO` externs (`nowMs`, `freshBytes`) return
`lean_io_result_mk_ok(...)` — see `lean/shim/rc_internal.h`.
-/

namespace Rc.FFI

/-- SHA-256 digest. Collision resistance is assumed of the algorithm.
Fallback `#[]` is a linker-only placeholder (native impl in the exe). -/
@[extern "rc_ffi_sha256"]
def sha256 (b : ByteArray) : ByteArray :=
  ByteArray.empty

axiom sha256_len (b : ByteArray) : (sha256 b).size = 32

/-- SHA-512 digest (Ed25519 `H(R‖A‖M)`, see `Rc.Ed25519Verify`). -/
@[extern "rc_ffi_sha512"]
def sha512 (b : ByteArray) : ByteArray :=
  ByteArray.empty

axiom sha512_len (b : ByteArray) : (sha512 b).size = 64

/-- SHA-1 digest (WebSocket accept handshake only). -/
@[extern "rc_ffi_sha1"]
def sha1 (b : ByteArray) : ByteArray :=
  ByteArray.empty

axiom sha1_len (b : ByteArray) : (sha1 b).size = 20

/-- Ed25519 signature verification (public inputs only):
`pub` 32 bytes, `msg` arbitrary, `sig` 64 bytes. -/
@[extern "rc_ffi_ed25519_verify"]
def ed25519Verify (pub msg sig : ByteArray) : Bool :=
  false

/-- Ed25519 signing (secret-bearing native code; CLI login keygen only —
the Lean core never implements signing). `seed` is the raw 32-byte
private-key seed; `some` 64-byte signature on success, `none` if the
seed is not 32 bytes or the native call fails. -/
@[extern "rc_ffi_ed25519_sign"]
def ed25519Sign (seed32 msg : ByteArray) : Option ByteArray :=
  none

/-- Derive the 32-byte Ed25519 public key from a 32-byte private seed. -/
@[extern "rc_ffi_ed25519_pub"]
def ed25519Pub (seed32 : ByteArray) : ByteArray :=
  ByteArray.empty

/-- ECDSA over NIST P-256 verification (public inputs only).
Arguments: uncompressed point bytes (0x04 ‖ x ‖ y), the SHA-256 digest
of the signed message (prehashed — callers pass `sha256 msg`), DER
signature. Note the digest contract: `Rc.AuthAcceptance.acceptAssertion`
currently passes the concatenated signed bytes; that caller must hash
first (see unification report). -/
@[extern "rc_ffi_ecdsa_p256_verify"]
def ecdsaP256Verify (point digest sig : ByteArray) : Bool :=
  false

/-- X25519 public key derivation (native, secret scalar).
`#[]` unless the input is exactly 32 bytes. -/
@[extern "rc_ffi_x25519_pub"]
def x25519Pub (scalar : ByteArray) : ByteArray :=
  ByteArray.empty

/-- X25519 agreement (native, secret scalar — never reimplement in Lean).
`#[]` unless both inputs are 32 bytes, or the shared secret is the
all-zero contributory failure value. -/
@[extern "rc_ffi_x25519"]
def x25519 (scalar pub : ByteArray) : ByteArray :=
  ByteArray.empty

axiom dh_agree (a b : ByteArray) :
  x25519 a (x25519Pub b) = x25519 b (x25519Pub a)

/-- HKDF-SHA256 (RFC 5869): salt, IKM, info, length.
An empty salt means HashLen zero bytes, per RFC 5869 §2.2; the native
side returns `#[]` for length > 255·32 (the RFC maximum). -/
@[extern "rc_ffi_hkdf_sha256"]
def hkdfSha256 (salt ikm info : ByteArray) (len : Nat) : ByteArray :=
  ByteArray.empty

/-- AES-256-GCM seal (native, secret key): key, nonce, AAD, plaintext.
Output is `ciphertext ‖ tag` (16-byte tag appended); `none` unless the
key is 32 bytes and the nonce is non-empty. -/
@[extern "rc_ffi_aes_gcm_seal"]
def aesGcmSeal (key nonce aad pt : ByteArray) : Option ByteArray :=
  none

/-- AES-256-GCM open (native, secret key): key, nonce, AAD, ciphertext
(`ct ‖ tag` as produced by `aesGcmSeal`); `none` on any failure,
including tag mismatch. -/
@[extern "rc_ffi_aes_gcm_open"]
def aesGcmOpen (key nonce aad ct : ByteArray) : Option ByteArray :=
  none

/-- AEAD authenticity spec: anything that opens was sealed. -/
axiom aead_auth {k n aad ct pt : ByteArray}
    (h : aesGcmOpen k n aad ct = some pt) :
    aesGcmSeal k n aad pt = some ct

/-- AEAD correctness spec: sealing then opening returns the plaintext. -/
axiom aead_corr {k n aad pt ct : ByteArray}
    (h : aesGcmSeal k n aad pt = some ct) :
    aesGcmOpen k n aad ct = some pt

/-- RFC 4648 base64 encode, standard alphabet, `=`-padded (native; hot
byte loop kept in C — the former pure-Lean codec boxed every byte and
recursed ~N/3 deep, wedging multi-MiB image_view replies). Fallback `""`
is a linker-only placeholder (native impl in the exe). -/
@[extern "rc_ffi_base64_encode_std"]
def base64EncodeStd (b : ByteArray) : String :=
  ""

/-- RFC 4648 base64 encode, url-safe alphabet, unpadded (native).
Fallback `""` is a linker-only placeholder. -/
@[extern "rc_ffi_base64_encode_url"]
def base64EncodeUrl (b : ByteArray) : String :=
  ""

/-- Lenient base64 decode (native): accepts both alphabets, ignores `=`,
CR, LF, and space anywhere; `none` on any other invalid char or a
dangling single sextet; 2/3-sextet tails decode to 1/2 bytes. Fallback
`none` is a linker-only placeholder. -/
@[extern "rc_ffi_base64_decode"]
def base64Decode (s : String) : Option ByteArray :=
  none

/-- Wall clock in milliseconds since the Unix epoch (environmental input;
may jump backward — consumers must tolerate that). `CLOCK_REALTIME`
on POSIX. Fallback `pure 0` (linker-only placeholder). -/
@[extern "rc_ffi_now_ms"]
def nowMs : IO Nat :=
  pure 0

/-- Cryptographically random bytes from the OS (native):
`getrandom(2)` on Linux, `arc4random_buf` on macOS/BSD,
`BCryptGenRandom` on Windows. On failure the native side returns `#[]`
(callers' length checks against `freshBytes_len` then fail closed;
the Windows branch may be absent in minimal mingw builds). -/
@[extern "rc_ffi_fresh_bytes"]
def freshBytes (n : Nat) : IO ByteArray :=
  pure ByteArray.empty

axiom freshBytes_len (n : Nat) :
  (freshBytes n).map ByteArray.size = pure n

end Rc.FFI
