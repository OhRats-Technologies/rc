/* rc_win32_dur.c -- Windows durability primitives behind the
 * rc_durability.c ABI: FlushFileBuffers fsync, MoveFileExW atomic
 * rename, share=0 singleton flock, and the 7-word stat snapshot.
 * Empty TU off Windows. */
#if defined(_WIN32)
#include "rc_internal.h"
#include <stdlib.h>
#include <string.h>

static int rc_win_flush(const char *path, DWORD access, DWORD flags) {
    wchar_t *w = rc_win_wide(path);
    if (w == NULL) return 0;
    HANDLE h = CreateFileW(w, access, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                           NULL, OPEN_EXISTING, flags, NULL);
    free(w);
    if (h == INVALID_HANDLE_VALUE) return 0;
    int ok = FlushFileBuffers(h) != 0;
    CloseHandle(h);
    return ok;
}
lean_obj_res rc_fsync_file(lean_obj_arg arg) {
    /* RDWR first (mirrors POSIX open RDWR, fallback RDONLY). */
    if (rc_win_flush(rc_cstr(arg), GENERIC_READ | GENERIC_WRITE, FILE_ATTRIBUTE_NORMAL))
        return rc_bool(1);
    return rc_bool(rc_win_flush(rc_cstr(arg), GENERIC_READ, FILE_ATTRIBUTE_NORMAL));
}
lean_obj_res rc_fsync_dir(lean_obj_arg arg) {
    /* BACKUP_SEMANTICS is required to open a directory handle. */
    return rc_bool(rc_win_flush(rc_cstr(arg), GENERIC_READ, FILE_FLAG_BACKUP_SEMANTICS));
}

lean_obj_res rc_rename_atomic(lean_obj_arg oldArg, lean_obj_arg newArg) {
    const char *o = rc_cstr(oldArg);
    const char *n = rc_cstr(newArg);
    if (o[0] == '\0' || n[0] == '\0') return rc_bool(0);
    wchar_t *wo = rc_win_wide(o);
    wchar_t *wn = rc_win_wide(n);
    int ok = wo != NULL && wn != NULL &&
             MoveFileExW(wo, wn, MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH) != 0;
    free(wo);
    free(wn);
    return rc_bool(ok);
}

/* Atomic private write parity: CREATE_NEW gives exclusive creation of
 * dst+".tmp."+suffix (fails on any pre-existing file/symlink, so a
 * pre-planted link cannot redirect the write), full WriteFile loop,
 * FlushFileBuffers, then atomic MoveFileExW replace with
 * MOVEFILE_WRITE_THROUGH (never deletes dst first; write-through flushes
 * the directory metadata change, and FlushFileBuffers on a directory
 * handle is unsupported on NTFS anyway). POSIX mode has no NTFS ACL
 * equivalent; when no write bit is set we also set FILE_ATTRIBUTE_READONLY
 * on the temp file before rename. Any failure unlinks tmp and returns 0. */
lean_obj_res rc_write_atomic_mode(lean_obj_arg dstArg, lean_obj_arg dataArg,
                                  uint32_t modeArg, lean_obj_arg suffixArg) {
    const char *dst = rc_cstr(dstArg);
    const char *suffix = rc_cstr(suffixArg);
    if (dst[0] == '\0') return rc_bool(0);
    size_t dlen = strlen(dst), slen = strlen(suffix), mlen = 5; /* ".tmp." */
    if (dlen > (size_t)-1 - mlen - slen - 1) return rc_bool(0);
    char *tmp = malloc(dlen + mlen + slen + 1);
    if (tmp == NULL) return rc_bool(0);
    memcpy(tmp, dst, dlen);
    memcpy(tmp + dlen, ".tmp.", mlen);
    memcpy(tmp + dlen + mlen, suffix, slen + 1);
    wchar_t *wtmp = rc_win_wide(tmp);
    wchar_t *wdst = rc_win_wide(dst);
    free(tmp);
    if (wtmp == NULL || wdst == NULL) { free(wtmp); free(wdst); return rc_bool(0); }

    HANDLE h = CreateFileW(wtmp, GENERIC_WRITE, 0, NULL, CREATE_NEW,
                           FILE_ATTRIBUTE_NORMAL, NULL);
    int ok = h != INVALID_HANDLE_VALUE;
    const uint8_t *data = dataArg == NULL ? NULL : lean_sarray_cptr(dataArg);
    size_t n = dataArg == NULL ? 0 : lean_sarray_size(dataArg), off = 0;
    while (ok && off < n) {
        size_t left = n - off;
        DWORD chunk = left > 0x100000u ? 0x100000u : (DWORD)left;
        DWORD written = 0;
        if (!WriteFile(h, data + off, chunk, &written, NULL) || written == 0) {
            ok = 0;
            break;
        }
        off += (size_t)written;
    }
    if (ok) ok = FlushFileBuffers(h) != 0;
    if (h != INVALID_HANDLE_VALUE) CloseHandle(h);
    if (ok && (modeArg & 0222u) == 0)
        (void)SetFileAttributesW(wtmp, FILE_ATTRIBUTE_READONLY);
    if (ok) {
        ok = MoveFileExW(wtmp, wdst, MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH) != 0;
        if (!ok) (void)SetFileAttributesW(wtmp, FILE_ATTRIBUTE_NORMAL);
    }
    if (!ok) (void)DeleteFileW(wtmp);
    free(wtmp);
    free(wdst);
    return rc_bool(ok);
}

/* Per-process singleton lock, same semantics as the POSIX side:
 * same path again -> true while held; different path -> false.
 * The handle stays open for process life by design; share mode 0
 * makes a second process's open fail immediately (non-blocking). */
static HANDLE rc_win_flock_handle = NULL;
static char *rc_win_flock_path = NULL;
lean_obj_res rc_flock_nb(lean_obj_arg arg) {
    const char *p = rc_cstr(arg);
    if (rc_win_flock_handle != NULL) return rc_bool(strcmp(p, rc_win_flock_path) == 0);
    wchar_t *w = rc_win_wide(p);
    if (w == NULL) return rc_bool(0);
    HANDLE h = CreateFileW(w, GENERIC_READ | GENERIC_WRITE, 0, NULL, OPEN_ALWAYS,
                           FILE_ATTRIBUTE_NORMAL, NULL);
    free(w);
    if (h == INVALID_HANDLE_VALUE) return rc_bool(0);
    size_t len = strlen(p) + 1;
    char *copy = malloc(len);
    if (copy == NULL) { CloseHandle(h); return rc_bool(0); }
    memcpy(copy, p, len);
    rc_win_flock_handle = h;
    rc_win_flock_path = copy;
    return rc_bool(1);
}

/* StatSnap order: [mode, uid, isSymlink, isDir, isFile, nlink, isReparse].
 * Opened with OPEN_REPARSE_POINT so links are not followed (lstat
 * analogue) and BACKUP_SEMANTICS for directories. Tag info (Win10+)
 * distinguishes symlink vs mount-point junctions; if the tag query
 * fails, fall back to the reparse attribute bit alone (any reparse
 * point counts as symlink-like except a reparse directory junction,
 * which keeps isDir from the attribute bit). Windows has no uid/mode
 * bits: uid=0, mode = S_IFTYPE | (readonly ? 0444 : 0666), plus 0111
 * for directories. */
lean_obj_res rc_stat_snapshot(lean_obj_arg arg) {
    uint32_t vals[7] = {0, 0, 0, 0, 0, 0, 0};
    wchar_t *w = rc_win_wide(rc_cstr(arg));
    if (w == NULL) return lean_io_result_mk_ok(rc_u32_array(vals, 0));
    HANDLE h = CreateFileW(w, FILE_READ_ATTRIBUTES,
                           FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL,
                           OPEN_EXISTING,
                           FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT, NULL);
    free(w);
    if (h == INVALID_HANDLE_VALUE) return lean_io_result_mk_ok(rc_u32_array(vals, 0));
    BY_HANDLE_FILE_INFORMATION info;
    memset(&info, 0, sizeof(info));
    int ok = GetFileInformationByHandle(h, &info) != 0;
    FILE_ATTRIBUTE_TAG_INFO tag;
    memset(&tag, 0, sizeof(tag));
    int have_tag = ok && GetFileInformationByHandleEx(h, FileAttributeTagInfo, &tag,
                                                      sizeof(tag)) != 0;
    CloseHandle(h);
    if (!ok) return lean_io_result_mk_ok(rc_u32_array(vals, 0));
    DWORD attrs = info.dwFileAttributes;
    int is_dir = (attrs & FILE_ATTRIBUTE_DIRECTORY) != 0;
    int is_reparse = (attrs & FILE_ATTRIBUTE_REPARSE_POINT) != 0;
    int is_symlink = 0;
    if (have_tag) {
        is_symlink = tag.ReparseTag == IO_REPARSE_TAG_SYMLINK ||
                     tag.ReparseTag == IO_REPARSE_TAG_MOUNT_POINT;
    } else if (is_reparse) {
        is_symlink = !is_dir;
    }
    uint32_t perm = (attrs & FILE_ATTRIBUTE_READONLY) != 0 ? 0444u : 0666u;
    if (is_dir) perm |= 0111u;
    vals[0] = (is_dir ? 0040000u : 0100000u) | perm;
    vals[1] = 0;
    vals[2] = is_symlink ? 1 : 0;
    vals[3] = is_dir ? 1 : 0;
    vals[4] = (!is_dir && !is_symlink) ? 1 : 0;
    vals[5] = info.nNumberOfLinks;
    vals[6] = is_reparse ? 1 : 0;
    return lean_io_result_mk_ok(rc_u32_array(vals, 7));
}
#endif /* _WIN32 */
