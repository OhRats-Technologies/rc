# lean/shim/Makefile -- builds rc shim objects for linking against the
# Lean runtime. Final exe link is a documented template only (lake owns
# the exe objects; this shim does not link a binary by itself).
#
# Split at unification (2026-12-28) to keep every file < 300 lines:
#   rc_durability.c  fsync/rename/atomic-write/flock/stat
#   rc_spawn.c       process table, non-PTY spawn, kill, wait
#   rc_pty.c         POSIX PTY spawn/resize
#   rc_socket.c      listen/accept/read/write/close
#   rc_crypto.c      Rc.FFI hashes/HKDF/AES-GCM/clock/RNG (OpenSSL EVP)
#   rc_crypto_asym.c Rc.FFI Ed25519/ECDSA/X25519 (OpenSSL EVP)
#   rc_internal.h    shared Lean-ABI helpers + rc_forget_fd decl
#
# Toolchain discovery, in order:
#   1. `lean --print-prefix` (elan shim on PATH)
#   2. first ~/.elan/toolchains/*/ directory
# Override either with: make LEAN_PREFIX=/path/to/toolchain

CC      ?= cc
CFLAGS  ?= -O2 -Wall -Wextra

LEAN_PREFIX ?= $(shell lean --print-prefix 2>/dev/null)
ifeq ($(LEAN_PREFIX),)
LEAN_PREFIX := $(firstword $(wildcard $(HOME)/.elan/toolchains/*/))
endif
LEAN_INC := $(LEAN_PREFIX)/include

SRCS := rc_durability.c rc_spawn.c rc_pty.c rc_socket.c rc_tty.c rc_crypto.c rc_crypto_asym.c rc_tls.c
OBJS := rc_durability.o rc_spawn.o rc_pty.o rc_socket.o rc_tty.o rc_crypto.o rc_crypto_asym.o rc_tls.o
# Crypto objects need OpenSSL libcrypto at final link (EVP). On macOS
# that is Homebrew (-I/-L /opt/homebrew/...); see scripts/build-exe.sh.
LDLIBS := -lssl -lcrypto

# Windows link: use these objects INSTEAD of the POSIX sources above --
# their `_WIN32` branches are stubs, and linking both sets defines the
# same rc_* symbols (duplicate-symbol errors). Build under a Windows
# toolchain with `make winobjs`, then link WIN_OBJS in place of OBJS.
WIN_SRCS := rc_win32.c rc_win32_build.c rc_win32_dur.c rc_win32_net.c rc_win32_pty.c
WIN_OBJS := rc_win32.o rc_win32_build.o rc_win32_dur.o rc_win32_net.o rc_win32_pty.o

all: $(OBJS)

winobjs: $(WIN_OBJS)

%.o: %.c rc_shim.h rc_internal.h
	$(CC) $(CFLAGS) -I$(LEAN_INC) -c $< -o $@

# Crypto objects additionally need OpenSSL headers (system on Linux;
# probe Homebrew/MacPorts prefixes on macOS, whose SDK ships none).
OSSL_PREFIX := $(strip $(foreach d,/opt/homebrew /usr/local /opt/local,$(if $(wildcard $d/include/openssl/evp.h),$d)))
OPENSSL_CFLAGS := $(if $(OSSL_PREFIX),-I$(OSSL_PREFIX)/include)
rc_crypto.o rc_crypto_asym.o:
	$(CC) $(CFLAGS) -Wno-deprecated-declarations $(OPENSSL_CFLAGS) -I$(LEAN_INC) -c $(@:.o=.c) -o $@

# Placeholder template, matching the manual link recipe documented in
# lean/lakefile.lean (Lake-side wiring via buildLeanO/moreLinkObjs is a
# follow-up there): build the exe objects with lake (the final link is
# expected to fail on undefined rc_* until the shim objects join it),
# then link everything with leanc, which pulls the Lean runtime libs.
exe: $(OBJS)
	@echo "template only -- from lean/, after the sibling-owned lake exe exists:"
	@echo "  cc -O2 -I\"$(LEAN_INC)/lean\" -c shim/rc_durability.c shim/rc_spawn.c shim/rc_pty.c shim/rc_socket.c shim/rc_crypto.c shim/rc_crypto_asym.c   # crypto needs OpenSSL headers + $(LDLIBS) at link"
	@echo "  lake build rc   # fails at final link (undefined rc_*); objects remain"
	@echo "  leanc -O2 -o .lake/build/bin/rc \\"
	@echo "    \$$(find .lake/build/ir -name '*.o' ! -name 'rc_durability.o' ! -name 'rc_spawn.o' ! -name 'rc_pty.o' ! -name 'rc_socket.o' ! -name 'rc_crypto.o' ! -name 'rc_crypto_asym.o' | sort) \\"
	@echo "    .lake/build/ir/rc_durability.o .lake/build/ir/rc_spawn.o .lake/build/ir/rc_pty.o .lake/build/ir/rc_socket.o .lake/build/ir/rc_crypto.o .lake/build/ir/rc_crypto_asym.o $(LDLIBS)"

clean:
	rm -f $(OBJS) $(WIN_OBJS)

.PHONY: all exe clean winobjs
