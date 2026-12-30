/* rc_crypto_asym.c -- asymmetric native side of Rc.FFI externs
 * (lean/Rc/FFI.lean): Ed25519 verify/sign, ECDSA P-256 verify,
 * X25519 public derivation and agreement. Symmetric/hash/clock/RNG
 * externs live in rc_crypto.c.
 *
 * OpenSSL EVP (libcrypto). Ed25519/X25519 keys use the raw-key forms
 * EVP_PKEY_new_raw_{public,private}_key, present and non-deprecated
 * in OpenSSL 3.x/4.x and LibreSSL (the _ex variants are equivalent;
 * the plain forms were chosen for widest version compatibility).
 *
 * ECDSA P-256 verify is over a PREHASHED digest (the FFI contract:
 * arg2 is already the SHA-256 digest), so it uses the low-level
 * ECDSA_do_verify, declared-but-deprecated in OpenSSL 3.x headers
 * and present in LibreSSL. There is no supported EVP one-shot for
 * prehashed ECDSA; deprecation warnings for this TU are suppressed
 * at compile time (-Wno-deprecated-declarations in build-exe.sh).
 *
 * ABI: pure externs return the BARE result object (ByteArray/Option
 * ctor); the two Bool-returning externs return a plain uint8_t 0/1
 * (Lean's scalar-ABI specialization for Bool -- NOT a boxed object;
 * verified against Lean-generated C declarations). Failure = 0 /
 * none / empty ByteArray.
 * Secret buffers (X25519 scalar keys, shared secrets, Ed25519 seed
 * key material) are cleansed before free where held in our buffers.
 */
#include "rc_internal.h"

#include <string.h>

#include <openssl/crypto.h>
#include <openssl/ec.h>
#include <openssl/ecdsa.h>
#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/obj_mac.h>

static const uint8_t *rc_p(lean_obj_arg a) { return lean_sarray_cptr(a); }
static size_t rc_n(lean_obj_arg a) { return lean_sarray_size(a); }
static lean_obj_res rc_none_bare(void) { return lean_alloc_ctor(0, 0, 0); }
static lean_obj_res rc_some_bytes_bare(const uint8_t * d, size_t n) {
    lean_obj_res o = lean_alloc_ctor(1, 1, 0);
    lean_ctor_set(o, 0, rc_bytes(d, n));
    return o;
}
static lean_obj_res rc_empty(void) { return rc_bytes(NULL, 0); }

/* ---- Ed25519 verify / sign ---- */
uint8_t rc_ffi_ed25519_verify(lean_obj_arg pub, lean_obj_arg msg,
                              lean_obj_arg sig) {
    if (rc_n(pub) != 32 || rc_n(sig) != 64) return 0;
    EVP_PKEY * pkey = EVP_PKEY_new_raw_public_key(EVP_PKEY_ED25519, NULL,
                                                  rc_p(pub), 32);
    EVP_MD_CTX * ctx = EVP_MD_CTX_new();
    int ok = pkey != NULL && ctx != NULL &&
             EVP_DigestVerifyInit(ctx, NULL, NULL, NULL, pkey) == 1 &&
             EVP_DigestVerify(ctx, rc_p(sig), 64, rc_p(msg), rc_n(msg)) == 1;
    EVP_MD_CTX_free(ctx);
    EVP_PKEY_free(pkey);
    if (!ok) ERR_clear_error();
    return ok ? 1 : 0;
}

lean_obj_res rc_ffi_ed25519_sign(lean_obj_arg seed32, lean_obj_arg msg) {
    if (rc_n(seed32) != 32) return rc_none_bare();
    EVP_PKEY * pkey = EVP_PKEY_new_raw_private_key(EVP_PKEY_ED25519, NULL,
                                                   rc_p(seed32), 32);
    EVP_MD_CTX * ctx = EVP_MD_CTX_new();
    unsigned char sigbuf[64];
    size_t siglen = sizeof sigbuf;
    /* One-shot EVP_DigestSign (Update+Final two-step does not survive a
     * length-query Final for EdDSA in OpenSSL; one-shot is the
     * documented Ed25519 form and is verified against RFC 8032). */
    int ok = pkey != NULL && ctx != NULL &&
             EVP_DigestSignInit(ctx, NULL, NULL, NULL, pkey) == 1 &&
             EVP_DigestSign(ctx, sigbuf, &siglen, rc_p(msg), rc_n(msg)) == 1 &&
             siglen == 64;
    EVP_MD_CTX_free(ctx);
    EVP_PKEY_free(pkey);
    if (!ok) {
        ERR_clear_error();
        OPENSSL_cleanse(sigbuf, sizeof sigbuf);
        return rc_none_bare();
    }
    lean_obj_res r = rc_some_bytes_bare(sigbuf, 64);
    OPENSSL_cleanse(sigbuf, sizeof sigbuf);
    return r;
}

lean_obj_res rc_ffi_ed25519_pub(lean_obj_arg seed32) {
    if (rc_n(seed32) != 32) return rc_empty();
    EVP_PKEY * pkey = EVP_PKEY_new_raw_private_key(EVP_PKEY_ED25519, NULL,
                                                   rc_p(seed32), 32);
    unsigned char pub[32];
    size_t publen = sizeof pub;
    int ok = pkey != NULL &&
             EVP_PKEY_get_raw_public_key(pkey, pub, &publen) == 1 &&
             publen == 32;
    EVP_PKEY_free(pkey);
    if (!ok) { ERR_clear_error(); return rc_empty(); }
    return rc_bytes(pub, 32);
}

/* ---- ECDSA P-256 verify over a prehashed digest (DER signature) ---- */
uint8_t rc_ffi_ecdsa_p256_verify(lean_obj_arg point, lean_obj_arg digest,
                                 lean_obj_arg sig) {
    size_t pl = rc_n(point), dl = rc_n(digest), sl = rc_n(sig);
    if (pl != 65 || rc_p(point)[0] != 0x04 || dl == 0 || dl > 0x7fffffffUL ||
        sl == 0 || sl > 0x7fffffffUL)
        return 0;
    EC_GROUP * group = EC_GROUP_new_by_curve_name(NID_X9_62_prime256v1);
    EC_POINT * pt = group ? EC_POINT_new(group) : NULL;
    EC_KEY * key = EC_KEY_new();
    ECDSA_SIG * esig = NULL;
    int ok = group != NULL && pt != NULL && key != NULL &&
             EC_POINT_oct2point(group, pt, rc_p(point), pl, NULL) == 1 &&
             EC_KEY_set_group(key, group) == 1 &&
             EC_KEY_set_public_key(key, pt) == 1;
    if (ok) {
        const unsigned char * sp = rc_p(sig);
        esig = d2i_ECDSA_SIG(NULL, &sp, (long)sl);
        /* reject trailing garbage after the DER signature */
        ok = esig != NULL && (size_t)(sp - rc_p(sig)) == sl &&
             ECDSA_do_verify(rc_p(digest), (int)dl, esig, key) == 1;
    }
    ECDSA_SIG_free(esig);
    EC_KEY_free(key);
    EC_POINT_free(pt);
    EC_GROUP_free(group);
    if (!ok) ERR_clear_error();
    return ok ? 1 : 0;
}

/* ---- X25519: public derivation + agreement (secret scalars) ---- */
lean_obj_res rc_ffi_x25519_pub(lean_obj_arg scalar) {
    if (rc_n(scalar) != 32) return rc_empty();
    EVP_PKEY * pkey = EVP_PKEY_new_raw_private_key(EVP_PKEY_X25519, NULL,
                                                   rc_p(scalar), 32);
    unsigned char out[32];
    size_t olen = sizeof out;
    int ok = pkey != NULL &&
             EVP_PKEY_get_raw_public_key(pkey, out, &olen) == 1 && olen == 32;
    EVP_PKEY_free(pkey);
    if (!ok) {
        ERR_clear_error();
        OPENSSL_cleanse(out, sizeof out);
        return rc_empty();
    }
    lean_obj_res r = rc_bytes(out, 32);
    OPENSSL_cleanse(out, sizeof out);
    return r;
}

lean_obj_res rc_ffi_x25519(lean_obj_arg scalar, lean_obj_arg pub) {
    if (rc_n(scalar) != 32 || rc_n(pub) != 32) return rc_empty();
    EVP_PKEY * priv = EVP_PKEY_new_raw_private_key(EVP_PKEY_X25519, NULL,
                                                   rc_p(scalar), 32);
    EVP_PKEY * peer = EVP_PKEY_new_raw_public_key(EVP_PKEY_X25519, NULL,
                                                  rc_p(pub), 32);
    EVP_PKEY_CTX * ctx = priv ? EVP_PKEY_CTX_new(priv, NULL) : NULL;
    size_t olen = 0;
    int ok = priv != NULL && peer != NULL && ctx != NULL &&
             EVP_PKEY_derive_init(ctx) == 1 &&
             EVP_PKEY_derive_set_peer(ctx, peer) == 1 &&
             EVP_PKEY_derive(ctx, NULL, &olen) == 1 && olen == 32;
    unsigned char out[32];
    memset(out, 0, sizeof out);
    if (ok) ok = EVP_PKEY_derive(ctx, out, &olen) == 1 && olen == 32;
    EVP_PKEY_CTX_free(ctx);
    EVP_PKEY_free(peer);
    EVP_PKEY_free(priv);
    if (!ok) {
        ERR_clear_error();
        OPENSSL_cleanse(out, sizeof out);
        return rc_empty();
    }
    /* Contributory-behaviour check (RFC 7748 §6.1): an all-zero shared
     * secret (low-order peer public key) is a failure, never usable. */
    unsigned char acc = 0;
    for (size_t i = 0; i < sizeof out; i++) acc |= out[i];
    if (acc == 0) {
        OPENSSL_cleanse(out, sizeof out);
        return rc_empty();
    }
    lean_obj_res r = rc_bytes(out, 32);
    OPENSSL_cleanse(out, sizeof out);
    return r;
}
