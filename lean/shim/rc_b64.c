/* rc_b64.c -- native side of the Rc.FFI base64 externs (lean/Rc/FFI.lean):
 * RFC 4648 encode (standard alphabet with '=' padding; url-safe alphabet
 * unpadded) and lenient decode (both alphabets accepted; '=', CR, LF, and
 * space ignored anywhere). Pure externs return the BARE result object;
 * arguments are never decref'd here (see rc_internal.h).
 *
 * Why native: the previous pure-Lean codec boxed every byte and char
 * (`bs.data.toList`, `String.ofList` over a non-tail-recursive cons loop
 * ~N/3 deep). Multi-MiB payloads (image_view replies, base64 process
 * chunks) took seconds, churned hundreds of MB, and risked stack
 * overflow -- part of the 2027-01-01 fermac wedge. This file is O(N)
 * with no per-byte allocation.
 *
 * Failure contract: encode always succeeds (empty input -> "");
 * decode returns none on any char outside both alphabets (after the
 * ignored set) or a dangling single sextet, never a silently plausible
 * wrong value. Mirrors the former Lean semantics exactly, including
 * 2/3-sextet tails decoding to 1/2 bytes.
 */
#include "rc_internal.h"

#include <stdint.h>
#include <stdlib.h>
#include <string.h>

static const uint8_t *rc_p(lean_obj_arg a) { return lean_sarray_cptr(a); }
static size_t rc_n(lean_obj_arg a) { return lean_sarray_size(a); }
static lean_obj_res rc_none_bare(void) { return lean_alloc_ctor(0, 0, 0); }
static lean_obj_res rc_some_bytes_bare(const uint8_t * d, size_t n) {
    lean_obj_res o = lean_alloc_ctor(1, 1, 0);
    lean_ctor_set(o, 0, rc_bytes(d, n));
    return o;
}

static const char RC_B64_STD[] =
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
static const char RC_B64_URL[] =
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";

static lean_obj_res rc_b64_encode(lean_obj_arg b, const char * alpha, int pad) {
    size_t n = rc_n(b);
    const uint8_t * src = rc_p(b);
    /* out length is 4*ceil(n/3); refuse inputs whose output could
     * overflow size_t (unreachable in practice, but fail closed). */
    if (n > SIZE_MAX / 4) return lean_mk_string("");
    size_t cap = 4 * ((n + 2) / 3);
    char * out = (char *)malloc(cap == 0 ? 1 : cap);
    if (out == NULL) return lean_mk_string("");
    size_t o = 0, i = 0;
    while (i + 3 <= n) {
        uint32_t v = ((uint32_t)src[i] << 16) | ((uint32_t)src[i + 1] << 8) |
                     (uint32_t)src[i + 2];
        out[o++] = alpha[(v >> 18) & 63];
        out[o++] = alpha[(v >> 12) & 63];
        out[o++] = alpha[(v >> 6) & 63];
        out[o++] = alpha[v & 63];
        i += 3;
    }
    size_t rem = n - i;
    if (rem == 1) {
        uint32_t v = (uint32_t)src[i] << 16;
        out[o++] = alpha[(v >> 18) & 63];
        out[o++] = alpha[(v >> 12) & 63];
        if (pad) { out[o++] = '='; out[o++] = '='; }
    } else if (rem == 2) {
        uint32_t v = ((uint32_t)src[i] << 16) | ((uint32_t)src[i + 1] << 8);
        out[o++] = alpha[(v >> 18) & 63];
        out[o++] = alpha[(v >> 12) & 63];
        out[o++] = alpha[(v >> 6) & 63];
        if (pad) out[o++] = '=';
    }
    lean_obj_res r = lean_mk_string_unchecked(out, o, o);
    free(out);
    return r;
}

lean_obj_res rc_ffi_base64_encode_std(lean_obj_arg b) {
    return rc_b64_encode(b, RC_B64_STD, 1);
}

lean_obj_res rc_ffi_base64_encode_url(lean_obj_arg b) {
    return rc_b64_encode(b, RC_B64_URL, 0);
}

static int rc_b64_val(uint8_t c) {
    if (c >= 'A' && c <= 'Z') return c - 'A';
    if (c >= 'a' && c <= 'z') return c - 'a' + 26;
    if (c >= '0' && c <= '9') return c - '0' + 52;
    if (c == '+' || c == '-') return 62;
    if (c == '/' || c == '_') return 63;
    return -1;
}

lean_obj_res rc_ffi_base64_decode(lean_obj_arg s) {
    /* String byte length via strlen on the NUL-terminated data, the same
     * pattern every other shim String consumer uses (lean_string_size is
     * not the byte length). Cross-check against lean_string_len (the
     * string's own length metadata): a mismatch means an embedded NUL or
     * multibyte UTF-8, which the former Lean codec rejected via b64Val --
     * fail closed with none, never a silently truncated decode. */
    const char * cs = lean_string_cstr(s);
    size_t n = strlen(cs);
    if (lean_string_len(s) != n) return rc_none_bare();
    /* output is at most 3*ceil(valid/4) <= 3*ceil(n/4) bytes */
    size_t cap = (n / 4) * 3 + 3;
    uint8_t * out = (uint8_t *)malloc(cap);
    if (out == NULL) return rc_none_bare();
    uint8_t grp[4];
    int g = 0;
    size_t o = 0;
    for (size_t i = 0; i < n; i++) {
        uint8_t c = (uint8_t)cs[i];
        if (c == '=' || c == '\n' || c == '\r' || c == ' ') continue;
        int v = rc_b64_val(c);
        if (v < 0) { free(out); return rc_none_bare(); }
        grp[g++] = (uint8_t)v;
        if (g == 4) {
            out[o++] = (uint8_t)((grp[0] << 2) | (grp[1] >> 4));
            out[o++] = (uint8_t)((grp[1] << 4) | (grp[2] >> 2));
            out[o++] = (uint8_t)((grp[2] << 6) | grp[3]);
            g = 0;
        }
    }
    if (g == 1) { free(out); return rc_none_bare(); }
    if (g >= 2) out[o++] = (uint8_t)((grp[0] << 2) | (grp[1] >> 4));
    if (g == 3) out[o++] = (uint8_t)((grp[1] << 4) | (grp[2] >> 2));
    lean_obj_res r = rc_some_bytes_bare(out, o);
    free(out);
    return r;
}
