#!/bin/sh
# Build the single `rc` executable (CLI + server mode in one binary:
# `rc serve` runs the HTTP server). Run ONE instance per machine at a
# time outside CI (see lean/README.md compile discipline).
#
# Steps: compile the C shim objects, `lake build rc` (expected to fail
# ONLY at final link with undefined rc_* symbols — Lake does not link
# the shim yet), then link with the toolchain clang using Lake's own
# response file plus the shim objects.
set -eu

script_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
lean_dir=$(CDPATH='' cd -- "$script_dir/.." && pwd)
cd "$lean_dir"

# Hold the cross-process compile guard for the WHOLE build (gate +
# lake build rc + link) so no parallel Lean compile can interleave.
# check-axioms.sh is told to skip its own guard via RC_SKIP_GUARD=1.
mkdir -p .lake
lock=.lake/compile-guard
tries=0
while ! mkdir "$lock" 2>/dev/null; do
  tries=$((tries + 1))
  if [ "$tries" -gt 90 ]; then
    echo "build-exe: another Lean compile has held the lock >180s; refusing to parallel-compile (OOM guard)." >&2
    exit 75
  fi
  sleep 2
done
echo "$$" >"$lock/owner"
cleanup() {
  if [ -f "$lock/owner" ] && [ "$(cat "$lock/owner" 2>/dev/null)" = "$$" ]; then
    rm -f "$lock/owner"
    rmdir "$lock" 2>/dev/null || true
  fi
}
trap cleanup EXIT INT TERM

# Axiom/proof gate (fatal): refuse to build on sorry, stray axioms,
# native_decide, or non-allowlisted axioms in the AxiomCheck report.
RC_SKIP_GUARD=1 sh scripts/check-axioms.sh
( cd .. && sh scripts/check-bytearray-access.sh && sh scripts/check-source-size.sh )

prefix=$(lean --print-prefix)
mkdir -p .lake/build/ir .lake/build/bin
for f in rc_durability rc_spawn rc_pty rc_socket rc_tty rc_b64; do
  cc -O2 -I"$prefix/include" -c "shim/$f.c" -o ".lake/build/ir/$f.o"
done
# Crypto shim (Rc.FFI externs) needs OpenSSL libcrypto headers/libs:
# system paths on Linux; on macOS the SDK ships neither, so probe the
# usual Homebrew/MacPorts prefixes (/opt/homebrew, /usr/local, /opt/local).
ossl_inc=""
ossl_lib=""
for d in /opt/homebrew/opt/openssl@3 /usr/local/opt/openssl@3 /opt/homebrew /usr/local /opt/local; do
  if [ -f "$d/include/openssl/evp.h" ]; then
    ossl_inc="-I$d/include"
    ossl_lib="-L$d/lib"
    break
  fi
done
for f in rc_crypto rc_crypto_asym rc_tls; do
  # -Wno-deprecated-declarations: rc_crypto_asym.c uses low-level
  # ECDSA_do_verify (prehashed P-256 verify; no EVP one-shot exists).
  cc -O2 -Wno-deprecated-declarations $ossl_inc -I"$prefix/include" \
    -c "shim/$f.c" -o ".lake/build/ir/$f.o"
done

rm -f .lake/build/bin/rc.rsp
set +e
if command -v timeout >/dev/null 2>&1; then
  timeout 900 lake build rc
  link_status=$?
else
  lake build rc
  link_status=$?
fi
set -e
if [ ! -f .lake/build/bin/rc.rsp ]; then
  echo "build-exe: lake produced no rc.rsp (build status $link_status); see lake output above" >&2
  exit 1
fi
# Any failure other than the expected undefined rc_* link errors is real:
# re-check by looking for non-linker errors is left to the log; the
# clang link below fails loud if objects are missing.

extra_libs=""
if [ "$(uname -s)" = "Linux" ]; then
  extra_libs="-lutil"
fi

MACOSX_DEPLOYMENT_TARGET=99.0 "$prefix/bin/clang" \
  -o .lake/build/bin/rc @.lake/build/bin/rc.rsp \
  .lake/build/ir/rc_durability.o .lake/build/ir/rc_spawn.o \
  .lake/build/ir/rc_pty.o .lake/build/ir/rc_socket.o .lake/build/ir/rc_tty.o \
  .lake/build/ir/rc_crypto.o .lake/build/ir/rc_crypto_asym.o \
  .lake/build/ir/rc_tls.o .lake/build/ir/rc_b64.o \
  $ossl_lib -lssl -lcrypto $extra_libs

mkdir -p ../dist
rm -f ../dist/rc ../dist/rc-server
cp .lake/build/bin/rc ../dist/rc
cp .lake/build/bin/rc ../dist/rc-server
echo "build-exe: built dist/rc (+ dist/rc-server copy, same binary)"
