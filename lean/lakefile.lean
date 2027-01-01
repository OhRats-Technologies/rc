import Lake
open Lake DSL

package «rc-lean» where

@[default_target]
lean_lib Rc where
  roots := #[`Rc]

/-
Executable entry point: module `Main` (`lean/Main.lean`, sibling agent).

C shim link is NOT wired in Lake yet. Lake 4.36 supports the native route
(custom `target` compiling `shim/rc_shim.c` via `buildLeanO`, referenced
from the exe's `moreLinkObjs`; `extern_lib` is deprecated in 4.36 in favor
of exactly that), but `Main.lean` is sibling-owned and not yet present, so
the exe link cannot be verified end-to-end yet, and an unverified custom
job could break lakefile load for the `Rc` library target above. Until
unification wires that target, link manually (from `lean/`):

  mkdir -p .lake/build/ir
  for f in rc_durability rc_spawn rc_socket; do
    cc -O2 -I"$(lean --print-prefix)/include" -c shim/$f.c \
       -o .lake/build/ir/$f.o
  done
  lake build rc   # fails at final link (undefined rc_*); objects remain
  MACOSX_DEPLOYMENT_TARGET=99.0 \
    ~/.elan/toolchains/*/bin/clang -o .lake/build/bin/rc \
    @.lake/build/bin/rc.rsp \
    .lake/build/ir/rc_durability.o .lake/build/ir/rc_spawn.o \
    .lake/build/ir/rc_socket.o

Verified working at unification (2026-12-28): `rc version`,
`rc run dev -- /bin/echo ...` (spawn/pipe/wait), and
`rc-server-lean` /healthz + /api/v1/status smoke. IO externs must
return lean_io_result_mk_ok-wrapped values (bare boxed values crash
the caller); scalar UInt32/Int32 args arrive UNBOXED from Lean's
extern lowering on both sides of the ABI.
-/
lean_exe «rc» where
  root := `Main

/-- Compiled regression bench (O(N²) ByteArray mask loop gate). Not part of
the default target; build on demand with `lake build rc-bench`. -/
lean_exe «rc-bench» where
  root := `Bench.WsRelayBench

/-- Compiled regression bench (native base64 codec gate). Not part of
the default target; build on demand with `lake build rc-b64-bench`. -/
lean_exe «rc-b64-bench» where
  root := `Bench.Base64Bench
