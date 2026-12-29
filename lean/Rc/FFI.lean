/-!
Axiom boundary for the Lean-native RC runtime.

Everything in this file is *assumed*, never proved in Lean: cryptographic
primitives whose secret-bearing or hot-path forms must stay in constant-time
native code (libsodium / OpenSSL), the wall clock, and OS randomness.
Every other module may use these axioms freely but must not introduce new
ones. CI audits this with `#print axioms` per module and rejects `sorry`.

Why each family is irreducible here:
- SHA-256 / HKDF: specified functions; collision resistance is an assumption
  about the algorithm, correctness is pinned by deterministic fixtures.
- Ed25519 / ECDSA P-256 *verification*: public-input operations, candidates
  for replacement by proven pure-Lean implementations; until then axiomatized.
  Signing never happens in the Lean core for ECDSA (authenticators sign)
  and Ed25519 signing stays native.
- X25519: *secret* Diffie-Hellman — constant-time native only, forever.
- AES-256-GCM: *secret* key, hot path — native only; we axiomatize the
  AEAD seal/open spec and prove everything about framing above it.
-/

namespace Rc.FFI

/-- SHA-256 digest. Collision resistance is assumed of the algorithm. -/
axiom sha256 : ByteArray → ByteArray

axiom sha256_len (b : ByteArray) : (sha256 b).size = 32

/-- Ed25519 signature verification (public inputs only). -/
axiom ed25519Verify : ByteArray → ByteArray → ByteArray → Bool

/-- ECDSA over NIST P-256 verification (public inputs only).
Arguments: uncompressed point bytes (0x04 ‖ x ‖ y), message hash, DER signature. -/
axiom ecdsaP256Verify : ByteArray → ByteArray → ByteArray → Bool

/-- X25519 public key derivation (native, secret scalar). -/
axiom x25519Pub : ByteArray → ByteArray

/-- X25519 agreement (native, secret scalar — never reimplement in Lean). -/
axiom x25519 : ByteArray → ByteArray → ByteArray

axiom dh_agree (a b : ByteArray) :
  x25519 a (x25519Pub b) = x25519 b (x25519Pub a)

/-- HKDF-SHA256 (RFC 5869): salt, IKM, info, length. -/
axiom hkdfSha256 : ByteArray → ByteArray → ByteArray → Nat → ByteArray

/-- AES-256-GCM seal (native, secret key): key, nonce, AAD, plaintext. -/
axiom aesGcmSeal : ByteArray → ByteArray → ByteArray → ByteArray → Option ByteArray

/-- AES-256-GCM open (native, secret key): key, nonce, AAD, ciphertext. -/
axiom aesGcmOpen : ByteArray → ByteArray → ByteArray → ByteArray → Option ByteArray

/-- AEAD authenticity spec: anything that opens was sealed. -/
axiom aead_auth {k n aad ct pt : ByteArray}
    (h : aesGcmOpen k n aad ct = some pt) :
    aesGcmSeal k n aad pt = some ct

/-- AEAD correctness spec: sealing then opening returns the plaintext. -/
axiom aead_corr {k n aad pt ct : ByteArray}
    (h : aesGcmSeal k n aad pt = some ct) :
    aesGcmOpen k n aad ct = some pt

/-- Wall clock in milliseconds since the Unix epoch (environmental input;
may jump backward — consumers must tolerate that). -/
axiom nowMs : IO Nat

/-- Cryptographically random bytes from the OS (native). -/
axiom freshBytes : Nat → IO ByteArray

axiom freshBytes_len (n : Nat) :
  (freshBytes n).map ByteArray.size = pure n

end Rc.FFI
