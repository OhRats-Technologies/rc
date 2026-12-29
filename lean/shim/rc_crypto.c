/* rc_crypto.c -- native side of Rc.FFI externs (lean/Rc/FFI.lean):
 * hashes, HKDF-SHA256, AES-256-GCM, wall clock, OS randomness.
 * Asymmetric primitives (Ed25519/ECDSA/X25519) live in rc_crypto_asym.c.
 *
 * OpenSSL EVP throughout (libcrypto). One-shot EVP_Digest for hashes;
 * HKDF is manual RFC 5869 over HMAC-SHA256 (avoids EVP_KDF version
 * differences between OpenSSL 3.x and LibreSSL); AES-256-GCM via
 * EVP_CIPHER_CTX. Seal output is ciphertext||tag(16) (see FFI.lean).
 *
 * ABI (see rc_internal.h): pure externs return the BARE result object
 * (ByteArray / Option ctor); IO externs (now_ms, fresh_bytes) return
 * lean_io_result_mk_ok(...). Arguments are never decrefed here.
 * Secret-bearing buffers are cleansed before free.
 *
 * Failure contract: bad lengths/params -> empty ByteArray (hashes,
 * hkdf) or none Option (AEAD) or empty `#[]` (fresh_bytes), never a
 * silently plausible wrong value. EVP error queue is cleared.
 */
#include "rc_internal.h"

#include <limits.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include <openssl/crypto.h>
#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/hmac.h>
#include <openssl/rand.h>

#if defined(_WIN32) && defined(__has_include) && __has_include(<bcrypt.h>)
# define RC_CRYPTO_HAVE_BCRYPT 1
# include <bcrypt.h> /* mingw/zig-cc headers; link needs -lbcrypt */
#else
# define RC_CRYPTO_HAVE_BCRYPT 0
#endif
#if !defined(_WIN32) && (defined(__APPLE__) || defined(__OpenBSD__) || \
                         defined(__NetBSD__) || defined(__FreeBSD__))
# define RC_CRYPTO_HAVE_ARC4RANDOM 1
#else
# define RC_CRYPTO_HAVE_ARC4RANDOM 0
#endif
#if !defined(_WIN32) && !RC_CRYPTO_HAVE_ARC4RANDOM && defined(__linux__)
# define RC_CRYPTO_HAVE_GETRANDOM 1
# include <errno.h>
# include <sys/random.h>
#else
# define RC_CRYPTO_HAVE_GETRANDOM 0
#endif

/* ---- small helpers ---- */
static const uint8_t *rc_p(lean_obj_arg a) { return lean_sarray_cptr(a); }
static size_t rc_n(lean_obj_arg a) { return lean_sarray_size(a); }
static lean_obj_res rc_none_bare(void) { return lean_alloc_ctor(0, 0, 0); }
static lean_obj_res rc_some_bytes_bare(const uint8_t * d, size_t n) {
    lean_obj_res o = lean_alloc_ctor(1, 1, 0);
    lean_ctor_set(o, 0, rc_bytes(d, n));
    return o;
}
/* Nat args (lengths) arrive as boxed small Nats; anything not a scalar
 * box is a big Nat, which no length here may be (callers use small
 * lengths): fail closed. */
static int rc_nat_small(lean_obj_arg a, uint64_t * out) {
    if (a == NULL || (((size_t)a) & 1) == 0) return 0;
    *out = (uint64_t)lean_unbox(a);
    return 1;
}
static lean_obj_res rc_empty(void) { return rc_bytes(NULL, 0); }

/* ---- hashes: SHA-256 / SHA-512 / SHA-1 (EVP_Digest one-shot) ---- */
static lean_obj_res rc_digest(lean_obj_arg data, const EVP_MD * md, size_t want) {
    unsigned char buf[EVP_MAX_MD_SIZE];
    unsigned int len = 0;
    if (EVP_Digest(rc_p(data), rc_n(data), buf, &len, md, NULL) != 1 ||
        len != want) {
        ERR_clear_error();
        return rc_empty();
    }
    return rc_bytes(buf, len);
}
lean_obj_res rc_ffi_sha256(lean_obj_arg b) { return rc_digest(b, EVP_sha256(), 32); }
lean_obj_res rc_ffi_sha512(lean_obj_arg b) { return rc_digest(b, EVP_sha512(), 64); }
lean_obj_res rc_ffi_sha1(lean_obj_arg b) { return rc_digest(b, EVP_sha1(), 20); }

/* ---- HKDF-SHA256 manual (RFC 5869 extract+expand over HMAC()) ---- */
lean_obj_res rc_ffi_hkdf_sha256(lean_obj_arg salt, lean_obj_arg ikm,
                                lean_obj_arg info, lean_obj_arg lenArg) {
    uint64_t want64;
    if (!rc_nat_small(lenArg, &want64)) return rc_empty();
    if (want64 == 0 || want64 > 255u * 32u) return rc_empty(); /* RFC max */
    size_t sl = rc_n(salt), il = rc_n(ikm), infl = rc_n(info);
    if (sl > (size_t)INT_MAX || il > (size_t)INT_MAX || infl > (size_t)INT_MAX)
        return rc_empty();
    static const unsigned char zeros32[32] = {0};
    unsigned char prk[EVP_MAX_MD_SIZE];
    unsigned int prklen = 0;
    if (HMAC(EVP_sha256(), sl ? rc_p(salt) : zeros32, (int)(sl ? sl : 32),
             rc_p(ikm), il, prk, &prklen) == NULL || prklen != 32) {
        ERR_clear_error();
        return rc_empty();
    }
    size_t want = (size_t)want64;
    unsigned char * out = (unsigned char *)malloc(want);
    unsigned char * msg = (unsigned char *)malloc(32 + infl + 1);
    if (out == NULL || msg == NULL) {
        OPENSSL_cleanse(prk, sizeof prk);
        free(out); free(msg);
        return rc_empty();
    }
    size_t done = 0;
    unsigned int counter = 1;
    int ok = 1;
    /* T(i) = HMAC(PRK, T(i-1) || info || i); T(0) is empty, and for
     * i > 1 the previous block is the last 32 bytes already in `out`. */
    while (done < want) {
        size_t prev = counter > 1 ? 32 : 0;
        if (prev) memcpy(msg, out + done - 32, 32);
        if (infl) memcpy(msg + prev, rc_p(info), infl);
        msg[prev + infl] = (unsigned char)counter;
        unsigned char t[EVP_MAX_MD_SIZE];
        unsigned int tlen = 0;
        if (HMAC(EVP_sha256(), prk, 32, msg, prev + infl + 1, t, &tlen) == NULL ||
            tlen != 32) {
            ok = 0;
            break;
        }
        size_t take = want - done < 32 ? want - done : 32;
        memcpy(out + done, t, take);
        OPENSSL_cleanse(t, sizeof t);
        done += take;
        counter++;
    }
    OPENSSL_cleanse(prk, sizeof prk);
    OPENSSL_cleanse(msg, 32 + infl + 1);
    free(msg);
    if (!ok) {
        ERR_clear_error();
        OPENSSL_cleanse(out, want);
        free(out);
        return rc_empty();
    }
    lean_obj_res r = rc_bytes(out, want);
    OPENSSL_cleanse(out, want);
    free(out);
    return r;
}

/* ---- AES-256-GCM seal/open. Seal output: ct || tag(16). ---- */
static lean_obj_res rc_aes_gcm(int enc, lean_obj_arg key, lean_obj_arg nonce,
                               lean_obj_arg aad, lean_obj_arg input) {
    size_t kl = rc_n(key), nl = rc_n(nonce), al = rc_n(aad), isl = rc_n(input);
    if (kl != 32 || nl == 0) return rc_none_bare();
    if (!enc && isl < 16) return rc_none_bare(); /* need at least the tag */
    if (nl > (size_t)INT_MAX || al > (size_t)INT_MAX || isl > (size_t)INT_MAX)
        return rc_none_bare();
    size_t inlen = enc ? isl : isl - 16;
    const uint8_t * intag = enc ? NULL : rc_p(input) + inlen;
    EVP_CIPHER_CTX * ctx = EVP_CIPHER_CTX_new();
    unsigned char * out = (unsigned char *)malloc(inlen + 16);
    if (ctx == NULL || out == NULL) {
        ERR_clear_error();
        EVP_CIPHER_CTX_free(ctx); free(out);
        return rc_none_bare();
    }
    int len1 = 0, len2 = 0;
    size_t total = 0;
    int ok = (enc ? EVP_EncryptInit_ex(ctx, EVP_aes_256_gcm(), NULL, NULL, NULL)
                  : EVP_DecryptInit_ex(ctx, EVP_aes_256_gcm(), NULL, NULL, NULL)) == 1 &&
               EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_GCM_SET_IVLEN, (int)nl, NULL) == 1 &&
               (enc ? EVP_EncryptInit_ex(ctx, NULL, NULL, rc_p(key), rc_p(nonce))
                    : EVP_DecryptInit_ex(ctx, NULL, NULL, rc_p(key), rc_p(nonce))) == 1;
    if (ok && al > 0) {
        int aadlen = 0; /* separate counter: len1 must stay 0 for empty pt */
        ok = (enc ? EVP_EncryptUpdate(ctx, NULL, &aadlen, rc_p(aad), (int)al)
                  : EVP_DecryptUpdate(ctx, NULL, &aadlen, rc_p(aad), (int)al)) == 1;
    }
    if (ok && inlen > 0)
        ok = (enc ? EVP_EncryptUpdate(ctx, out, &len1, rc_p(input), (int)inlen)
                  : EVP_DecryptUpdate(ctx, out, &len1, rc_p(input), (int)inlen)) == 1;
    if (ok && !enc)
        ok = EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_GCM_SET_TAG, 16, (void *)intag) == 1;
    if (ok)
        ok = (enc ? EVP_EncryptFinal_ex(ctx, out + len1, &len2)
                  : EVP_DecryptFinal_ex(ctx, out + len1, &len2)) == 1;
    if (ok) {
        total = (size_t)(len1 + len2);
        if (enc)
            ok = EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_GCM_GET_TAG, 16,
                                     out + total) == 1;
    }
    EVP_CIPHER_CTX_free(ctx);
    if (!ok) {
        ERR_clear_error();
        OPENSSL_cleanse(out, inlen + 16);
        free(out);
        return rc_none_bare();
    }
    lean_obj_res r = rc_some_bytes_bare(out, enc ? total + 16 : total);
    OPENSSL_cleanse(out, inlen + 16);
    free(out);
    return r;
}
lean_obj_res rc_ffi_aes_gcm_seal(lean_obj_arg k, lean_obj_arg n,
                                 lean_obj_arg aad, lean_obj_arg pt) {
    return rc_aes_gcm(1, k, n, aad, pt);
}
lean_obj_res rc_ffi_aes_gcm_open(lean_obj_arg k, lean_obj_arg n,
                                 lean_obj_arg aad, lean_obj_arg ct) {
    return rc_aes_gcm(0, k, n, aad, ct);
}

/* ---- wall clock: IO Nat, ms since Unix epoch ---- */
lean_obj_res rc_ffi_now_ms(void) {
    uint64_t ms = 0;
#if defined(_WIN32)
    FILETIME ft;
    GetSystemTimeAsFileTime(&ft);
    uint64_t t = ((uint64_t)ft.dwHighDateTime << 32) | ft.dwLowDateTime;
    const uint64_t epoch = 116444736000000000ULL; /* 1601 -> 1970, 100ns */
    if (t >= epoch) ms = (t - epoch) / 10000ULL;
#else
    struct timespec ts;
    if (clock_gettime(CLOCK_REALTIME, &ts) == 0)
        ms = (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)(ts.tv_nsec / 1000000);
#endif
    return lean_io_result_mk_ok(lean_box((size_t)ms));
}

/* ---- OS randomness: IO ByteArray. Empty on any failure (the
 * freshBytes_len axiom then fails observably; callers check size). ---- */
static int rc_fill_random(unsigned char * buf, size_t n) {
#if RC_CRYPTO_HAVE_BCRYPT
    if (n > 0x7fffffffUL) return 0;
    return BCryptGenRandom(NULL, buf, (ULONG)n,
                           BCRYPT_USE_SYSTEM_PREFERRED_RNG) == 0;
#elif defined(_WIN32)
    (void)buf; (void)n;
    return 0; /* no bcrypt.h (minimal mingw): fail closed, see FFI.lean */
#elif RC_CRYPTO_HAVE_ARC4RANDOM
    arc4random_buf(buf, n);
    return 1;
#elif RC_CRYPTO_HAVE_GETRANDOM
    size_t done = 0;
    while (done < n) {
        ssize_t r = getrandom(buf + done, n - done, 0);
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) return 0;
        done += (size_t)r;
    }
    return 1;
#else
    if (n > (size_t)INT_MAX) return 0;
    return RAND_bytes(buf, (int)n) == 1;
#endif
}
lean_obj_res rc_ffi_fresh_bytes(lean_obj_arg nArg) {
    uint64_t want64;
    if (!rc_nat_small(nArg, &want64))
        return lean_io_result_mk_ok(rc_empty());
    if (want64 == 0) return lean_io_result_mk_ok(rc_empty());
#if SIZE_MAX < UINT64_MAX
    if (want64 > (uint64_t)SIZE_MAX) return lean_io_result_mk_ok(rc_empty());
#endif
    size_t want = (size_t)want64;
    unsigned char * buf = (unsigned char *)malloc(want);
    if (buf == NULL) return lean_io_result_mk_ok(rc_empty());
    if (!rc_fill_random(buf, want)) {
        OPENSSL_cleanse(buf, want);
        free(buf);
        ERR_clear_error();
        return lean_io_result_mk_ok(rc_empty());
    }
    lean_obj_res r = lean_io_result_mk_ok(rc_bytes(buf, want));
    OPENSSL_cleanse(buf, want);
    free(buf);
    return r;
}
