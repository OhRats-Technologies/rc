/* rc_win32_build.c -- UTF-8->wide conversion, quoted command line, and
 * environment-block builders shared by rc_win32.c (pipes) and
 * rc_win32_pty.c (ConPTY). Empty TU off Windows. */
#if defined(_WIN32)
#include "rc_internal.h"
#include <stdlib.h>
#include <string.h>

wchar_t *rc_win_wide(const char *utf8) {
    if (utf8 == NULL) return NULL;
    int need = MultiByteToWideChar(CP_UTF8, 0, utf8, -1, NULL, 0);
    if (need <= 0) return NULL;
    wchar_t *w = malloc((size_t)need * sizeof(wchar_t));
    if (w == NULL) return NULL;
    if (MultiByteToWideChar(CP_UTF8, 0, utf8, -1, w, need) != need) {
        free(w);
        return NULL;
    }
    return w;
}

/* Growable byte buffer for the UTF-8 command line (quoting is ASCII-safe
 * in UTF-8: space/tab/quote/backslash bytes never occur inside a
 * multibyte sequence). */
typedef struct { char *buf; size_t len; size_t cap; } rc_buf;

static int rc_buf_putc(rc_buf *b, char c) {
    if (b->len + 2 > b->cap) {
        size_t ncap = b->cap == 0 ? 64 : b->cap * 2;
        char *nb = realloc(b->buf, ncap);
        if (nb == NULL) return 0;
        b->buf = nb;
        b->cap = ncap;
    }
    b->buf[b->len++] = c;
    b->buf[b->len] = '\0';
    return 1;
}
/* CommandLineToArgv-compatible quoting (MS "Parsing C++ Command-Line
 * Arguments" rules): quote when empty or containing space/tab/quote;
 * backslashes are doubled only before a quote or the closing quote;
 * an embedded quote is emitted as \". */
static int rc_buf_put_quoted(rc_buf *b, const char *arg) {
    int needq = arg[0] == '\0' || strpbrk(arg, " \t\"") != NULL;
    if (needq && !rc_buf_putc(b, '"')) return 0;
    size_t run = 0;
    for (const char *p = arg;; p++) {
        if (*p == '\\') { run++; continue; }
        if (*p == '"' || *p == '\0') {
            size_t emit = (*p == '"') ? run * 2 : (needq ? run * 2 : run);
            for (size_t i = 0; i < emit; i++)
                if (!rc_buf_putc(b, '\\')) return 0;
            if (*p == '\0') break;
            if (!rc_buf_putc(b, '\\')) return 0;
            if (!rc_buf_putc(b, '"')) return 0;
        } else {
            for (size_t i = 0; i < run; i++)
                if (!rc_buf_putc(b, '\\')) return 0;
            if (!rc_buf_putc(b, *p)) return 0;
        }
        run = 0;
    }
    return !needq || rc_buf_putc(b, '"');
}

int rc_win_build_cmdline(lean_obj_arg argv, wchar_t **out) {
    *out = NULL;
    if (argv == NULL || lean_array_size(argv) == 0) return 0;
    rc_buf b = {NULL, 0, 0};
    int ok = 1;
    for (size_t i = 0; i < lean_array_size(argv) && ok; i++) {
        if (i > 0) ok = rc_buf_putc(&b, ' ');
        ok = ok && rc_buf_put_quoted(&b, lean_string_cstr(lean_array_uget_borrowed(argv, i)));
    }
    if (ok) ok = rc_buf_putc(&b, '\0');
    wchar_t *w = ok ? rc_win_wide(b.buf != NULL ? b.buf : "") : NULL;
    free(b.buf);
    *out = w;
    return w != NULL;
}

static wchar_t *rc_wdup(const wchar_t *s) {
    size_t n = (wcslen(s) + 1) * sizeof(wchar_t);
    wchar_t *c = malloc(n);
    if (c != NULL) memcpy(c, s, n);
    return c;
}
static void rc_free_entries(wchar_t **entries, size_t n) {
    if (entries != NULL)
        for (size_t i = 0; i < n; i++) free(entries[i]);
    free(entries);
}

/* Environment block: start from GetEnvironmentStringsW(), then apply
 * envAdd edits ("K=V" sets, bare "K" deletes, "=v" skipped; matching is
 * case-insensitive per Windows env semantics). Manual edits (never
 * SetEnvironmentVariable) keep the whole block under our control.
 * Output is a malloc'd double-null-terminated wide block; NULL on OOM. */
int rc_win_build_env(lean_obj_arg envAdd, wchar_t **out) {
    *out = NULL;
    size_t n = 0, cap = 0;
    wchar_t **entries = NULL;
    int oom = 0;
    wchar_t *src = GetEnvironmentStringsW();
    if (src != NULL) {
        for (const wchar_t *p = src; *p != L'\0'; p += wcslen(p) + 1) {
            wchar_t *copy = rc_wdup(p);
            if (copy == NULL) { oom = 1; break; }
            if (n == cap) {
                size_t ncap = cap == 0 ? 16 : cap * 2;
                wchar_t **ne = realloc(entries, ncap * sizeof(wchar_t *));
                if (ne == NULL) { free(copy); oom = 1; break; }
                entries = ne;
                cap = ncap;
            }
            entries[n++] = copy;
        }
        FreeEnvironmentStringsW(src);
    }
    size_t nenv = envAdd == NULL ? 0 : lean_array_size(envAdd);
    for (size_t i = 0; i < nenv && !oom; i++) {
        const char *s = lean_string_cstr(lean_array_uget_borrowed(envAdd, i));
        const char *eq = strchr(s, '=');
        if (eq == s) continue; /* "=v" skipped, matching POSIX side */
        size_t klen = eq != NULL ? (size_t)(eq - s) : strlen(s);
        char *kname = malloc(klen + 1);
        if (kname == NULL) { oom = 1; break; }
        memcpy(kname, s, klen);
        kname[klen] = '\0';
        wchar_t *wname = rc_win_wide(kname);
        free(kname);
        if (wname == NULL) { oom = 1; break; }
        size_t wlen = wcslen(wname);
        size_t hit = (size_t)-1;
        for (size_t j = 0; j < n; j++)
            if (_wcsnicmp(entries[j], wname, wlen) == 0 && entries[j][wlen] == L'=') { hit = j; break; }
        if (eq != NULL) {
            wchar_t *wval = rc_win_wide(eq + 1);
            if (wval == NULL) { free(wname); oom = 1; break; }
            size_t need = wlen + 1 + wcslen(wval) + 1;
            wchar_t *entry = malloc(need * sizeof(wchar_t));
            if (entry == NULL) { free(wname); free(wval); oom = 1; break; }
            memcpy(entry, wname, wlen * sizeof(wchar_t));
            entry[wlen] = L'=';
            memcpy(entry + wlen + 1, wval, (wcslen(wval) + 1) * sizeof(wchar_t));
            free(wval);
            if (hit != (size_t)-1) {
                free(entries[hit]);
                entries[hit] = entry;
            } else {
                if (n == cap) {
                    size_t ncap = cap == 0 ? 16 : cap * 2;
                    wchar_t **ne = realloc(entries, ncap * sizeof(wchar_t *));
                    if (ne == NULL) { free(entry); free(wname); oom = 1; break; }
                    entries = ne;
                    cap = ncap;
                }
                entries[n++] = entry;
            }
        } else if (hit != (size_t)-1) { /* bare "K" deletes */
            free(entries[hit]);
            memmove(&entries[hit], &entries[hit + 1], (n - hit - 1) * sizeof(wchar_t *));
            n--;
        }
        free(wname);
    }
    if (oom) { rc_free_entries(entries, n); return 0; }
    size_t total = 1; /* final extra NUL */
    for (size_t i = 0; i < n; i++) total += wcslen(entries[i]) + 1;
    wchar_t *block = malloc(total * sizeof(wchar_t));
    if (block == NULL) { rc_free_entries(entries, n); return 0; }
    wchar_t *dst = block;
    for (size_t i = 0; i < n; i++) {
        size_t len = wcslen(entries[i]) + 1;
        memcpy(dst, entries[i], len * sizeof(wchar_t));
        dst += len;
    }
    *dst = L'\0';
    rc_free_entries(entries, n);
    *out = block;
    return 1;
}
#endif /* _WIN32 */
