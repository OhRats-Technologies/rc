#!/bin/sh
# Build + link a compiled regression bench together with the C shim objects.
# Usage: lean/scripts/build-bench.sh <exe-name>     (from any directory)
#
# Lake cannot link the shim yet (see the note in lean/lakefile.lean), so
# `lake build <exe>` fails at its final link (expected) but leaves the
# response file behind; we then link manually with the shim objects,
# exactly like build-exe.sh does for the `rc` exe. Shim objects are
# compiled on demand with the same recipe as build-exe.sh.
set -eu

script_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
lean_dir=$(CDPATH='' cd -- "$script_dir/.." && pwd)
exe=${1:?usage: build-bench.sh <exe-name>}
cd "$lean_dir"

prefix=$(lean --print-prefix)
mkdir -p .lake/build/ir
for f in rc_durability rc_spawn rc_pty rc_socket rc_tty rc_b64; do
  if [ ! -f ".lake/build/ir/$f.o" ]; then
    cc -O2 -I"$prefix/include" -c "shim/$f.c" -o ".lake/build/ir/$f.o"
  fi
done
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
  if [ ! -f ".lake/build/ir/$f.o" ]; then
    cc -O2 -Wno-deprecated-declarations $ossl_inc -I"$prefix/include" \
      -c "shim/$f.c" -o ".lake/build/ir/$f.o"
  fi
done

set +e
lake build "$exe"
set -e
rsp=".lake/build/bin/$exe.rsp"
if [ ! -f "$rsp" ]; then
  echo "build-bench: lake produced no $rsp; see lake output above" >&2
  exit 1
fi

extra_libs=""
if [ "$(uname -s)" = "Linux" ]; then
  extra_libs="-lutil"
fi

MACOSX_DEPLOYMENT_TARGET=99.0 "$prefix/bin/clang" \
  -o ".lake/build/bin/$exe" "@$rsp" \
  .lake/build/ir/rc_durability.o .lake/build/ir/rc_spawn.o \
  .lake/build/ir/rc_pty.o .lake/build/ir/rc_socket.o .lake/build/ir/rc_tty.o \
  .lake/build/ir/rc_crypto.o .lake/build/ir/rc_crypto_asym.o \
  .lake/build/ir/rc_tls.o .lake/build/ir/rc_b64.o \
  $ossl_lib -lssl -lcrypto $extra_libs

echo "build-bench: built .lake/build/bin/$exe"
