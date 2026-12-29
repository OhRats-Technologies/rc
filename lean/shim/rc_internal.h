#pragma once
/* Shared helpers for the rc shim split (durability/spawn/socket).
   Split from the former single rc_shim.c at unification to keep
   every maintained file < 300 lines (repo rule). */
#include "rc_shim.h"
#include <string.h>

/* IO externs must return lean_io_result (see lean.h lean_io_result_mk_ok);
   bare boxed values crash the caller (fault address 0x3 = boxed true). */
static inline lean_obj_res rc_bool(int b) { return lean_io_result_mk_ok(lean_box(b ? 1 : 0)); }
static inline lean_obj_res rc_none(void) { return lean_io_result_mk_ok(lean_alloc_ctor(0, 0, 0)); }
static inline lean_obj_res rc_some(lean_obj_arg v) {
    lean_obj_res r = lean_alloc_ctor(1, 1, 0);
    lean_ctor_set(r, 0, v);
    return lean_io_result_mk_ok(r);
}
static inline lean_obj_res rc_some_u32(uint32_t v) { return rc_some(lean_box_uint32(v)); }
static inline uint32_t rc_u32(lean_obj_arg a) { return a == NULL ? 0 : (uint32_t)lean_unbox_uint32(a); }
static inline int rc_int(lean_obj_arg a) {
    uint32_t v = rc_u32(a);
    return v <= 0x7fffffffu ? (int)v : -1;
}
static inline int32_t rc_i32(lean_obj_arg a) {
    return a == NULL ? 0 : (int32_t)lean_int32_of_int(a);
}
static inline const char * rc_cstr(lean_obj_arg a) { return a == NULL ? "" : lean_string_cstr(a); }
static inline lean_obj_res rc_bytes(const uint8_t * data, size_t n) {
    lean_obj_res r = lean_alloc_sarray(1, n, n);
    if (n > 0) memcpy(lean_sarray_cptr(r), data, n);
    return r;
}
static inline lean_obj_res rc_u32_array(const uint32_t * vals, size_t n) {
    lean_obj_res r = lean_alloc_array(n, n);
    for (size_t i = 0; i < n; i++) lean_array_cptr(r)[i] = lean_box_uint32(vals[i]);
    return r;
}
/* Durability: file via RDWR (fallback RDONLY), dir via RDONLY. */

/* Spawn-table hook used by rc_fd_close (defined in rc_spawn.c). */
void rc_forget_fd(int fd);
