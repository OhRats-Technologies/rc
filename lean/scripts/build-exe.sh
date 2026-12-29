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

prefix=$(lean --print-prefix)
mkdir -p .lake/build/ir .lake/build/bin
for f in rc_durability rc_spawn rc_socket; do
  cc -O2 -I"$prefix/include" -c "shim/$f.c" -o ".lake/build/ir/$f.o"
done

set +e
timeout 900 lake build rc
link_status=$?
set -e
if [ ! -f .lake/build/bin/rc.rsp ]; then
  echo "build-exe: lake produced no rc.rsp (build status $link_status); see lake output above" >&2
  exit 1
fi
# Any failure other than the expected undefined rc_* link errors is real:
# re-check by looking for non-linker errors is left to the log; the
# clang link below fails loud if objects are missing.

MACOSX_DEPLOYMENT_TARGET=99.0 "$prefix/bin/clang" \
  -o .lake/build/bin/rc @.lake/build/bin/rc.rsp \
  .lake/build/ir/rc_durability.o .lake/build/ir/rc_spawn.o \
  .lake/build/ir/rc_socket.o

mkdir -p ../dist
cp .lake/build/bin/rc ../dist/rc
cp .lake/build/bin/rc ../dist/rc-server
echo "build-exe: built dist/rc (+ dist/rc-server copy, same binary)"
