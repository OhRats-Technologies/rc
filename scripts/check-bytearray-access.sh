#!/bin/sh
# Regression gate: forbid `ByteArray.data` projection reads (`.data.getD`,
# `.data[...]`) in maintained Lean sources. In Lean 4, `ByteArray.data`
# copies the whole packed buffer into a boxed Array on EVERY access, so any
# per-byte use inside a loop is O(N^2) — the 2027-01-01 fermac outage
# (2h47m 100% CPU wedge in WsRelay.encodeClientFrame). Use `Rc.byteAt`,
# `ByteArray.get!`/`uget`, or a single up-front conversion instead.
set -eu

cd "$(dirname "$0")/.."

hits="$(
  grep -rn -E '\.data\.(getD|get!|\[)' lean/Rc lean/Main.lean lean/Bench 2>/dev/null \
    | grep -v '\.lake' || true
)"

if [ -n "$hits" ]; then
  echo "ByteArray.data projection reads are O(N) copies per access — forbidden in loops:" >&2
  printf '%s\n' "$hits" >&2
  exit 1
fi

echo "bytearray-access gate: ok (no .data projection reads)"
