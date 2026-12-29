# lean/shim/Makefile -- builds rc shim objects for linking against the
# Lean runtime. Final exe link is a documented template only (lake owns
# the exe objects; this shim does not link a binary by itself).
#
# Split at unification (2026-12-28) to keep every file < 300 lines:
#   rc_durability.c  fsync/rename/flock/stat
#   rc_spawn.c       process table, spawn, kill, wait
#   rc_socket.c      listen/accept/read/write/close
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

SRCS := rc_durability.c rc_spawn.c rc_socket.c
OBJS := rc_durability.o rc_spawn.o rc_socket.o

all: $(OBJS)

%.o: %.c rc_shim.h rc_internal.h
	$(CC) $(CFLAGS) -I$(LEAN_INC) -c $< -o $@

# Placeholder template, matching the manual link recipe documented in
# lean/lakefile.lean (Lake-side wiring via buildLeanO/moreLinkObjs is a
# follow-up there): build the exe objects with lake (the final link is
# expected to fail on undefined rc_* until the shim objects join it),
# then link everything with leanc, which pulls the Lean runtime libs.
exe: $(OBJS)
	@echo "template only -- from lean/, after the sibling-owned lake exe exists:"
	@echo "  cc -O2 -I\"$(LEAN_INC)/lean\" -c shim/rc_durability.c shim/rc_spawn.c shim/rc_socket.c"
	@echo "  lake build rc   # fails at final link (undefined rc_*); objects remain"
	@echo "  leanc -O2 -o .lake/build/bin/rc \\"
	@echo "    \$$(find .lake/build/ir -name '*.o' ! -name 'rc_durability.o' ! -name 'rc_spawn.o' ! -name 'rc_socket.o' | sort) \\"
	@echo "    .lake/build/ir/rc_durability.o .lake/build/ir/rc_spawn.o .lake/build/ir/rc_socket.o"

clean:
	rm -f $(OBJS)

.PHONY: all exe clean
