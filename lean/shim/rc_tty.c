#include "rc_internal.h"
#if !defined(_WIN32)
#include <sys/ioctl.h>
#include <termios.h>
#include <unistd.h>

static struct termios rc_orig_termios;
static int rc_raw_active = 0;

lean_obj_res rc_tty_raw(uint8_t enable) {
    if (enable) {
        if (!isatty(STDIN_FILENO)) return rc_bool(0);
        if (!rc_raw_active) {
            if (tcgetattr(STDIN_FILENO, &rc_orig_termios) != 0) return rc_bool(0);
        }
        struct termios raw = rc_orig_termios;
        cfmakeraw(&raw);
        raw.c_oflag |= (OPOST | ONLCR);
        if (tcsetattr(STDIN_FILENO, TCSAFLUSH, &raw) != 0) return rc_bool(0);
        rc_raw_active = 1;
        return rc_bool(1);
    } else {
        if (rc_raw_active) {
            tcsetattr(STDIN_FILENO, TCSAFLUSH, &rc_orig_termios);
            rc_raw_active = 0;
        }
        return rc_bool(1);
    }
}

lean_obj_res rc_tty_size(void) {
    struct winsize ws;
    if (!isatty(STDOUT_FILENO) || ioctl(STDOUT_FILENO, TIOCGWINSZ, &ws) != 0 ||
        ws.ws_col == 0 || ws.ws_row == 0) {
        return lean_io_result_mk_ok(lean_mk_empty_array());
    }
    lean_object * arr = lean_alloc_array(2, 2);
    lean_array_set_core(arr, 0, lean_box_uint32((uint32_t)ws.ws_col));
    lean_array_set_core(arr, 1, lean_box_uint32((uint32_t)ws.ws_row));
    return lean_io_result_mk_ok(arr);
}
#else
lean_obj_res rc_tty_raw(uint8_t enable) { (void)enable; return rc_bool(0); }
lean_obj_res rc_tty_size(void) { return lean_io_result_mk_ok(lean_mk_empty_array()); }
#endif
