#!/bin/sh
set -eu

# Axiom / placeholder-proof gate for the Lean-native RC runtime.
# Usage: lean/scripts/check-axioms.sh   (from any directory)
#
# 1. Fail on placeholder proofs in the audited sources:
#    - `sorry` as code in lean/Rc or lean/AxiomCheck.lean (the one
#      exception filtered below is a backticked prose mention
#      (`sorry` in the Rc.FFI docstring), not code);
#    - `^axiom ` declarations anywhere except lean/Rc/FFI.lean
#      (the allowlisted FFI specification axioms live there);
#    - `native_decide` anywhere in lean/Rc.
# 2. Acquire the same cross-process compile guard as build-module.sh
#    (mkdir spin on lean/.lake/compile-guard, ~180s max), then run the
#    serial whole-package build `lake build Rc` (allowed in this one
#    unification gate only) and capture `lake env lean AxiomCheck.lean`.
# 3. Parse every `#print axioms` block and fail if any axiom other
#    than the standard three plus the Rc.FFI spec axioms appears
#    (sorryAx included). Empty AxiomCheck output also fails.
#
# On success prints "check-axioms: ok".

script_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
lean_dir=$(CDPATH='' cd -- "$script_dir/.." && pwd)
repo_root=$(CDPATH='' cd -- "$lean_dir/.." && pwd)
cd "$repo_root"

# (1a) Placeholder-proof grep over the Lean sources under audit.
matches=$(grep -RIn "sorry" lean/Rc lean/Main.lean lean/AxiomCheck.lean || true)
filtered=$(printf '%s\n' "$matches" | grep -v '^lean/Rc/FFI.lean:8:' || true)
if [ -n "$filtered" ]; then
  echo "check-axioms: placeholder proof (sorry) found:" >&2
  printf '%s\n' "$filtered" >&2
  exit 1
fi

# (1b) New axiom declarations are only allowed in Rc/FFI.lean.
axioms=$(grep -RInE "(^|[^A-Za-z0-9_.])axiom " lean/Rc lean/Main.lean lean/AxiomCheck.lean 2>/dev/null | grep -v "^lean/Rc/FFI.lean:" || true)
if [ -n "$axioms" ]; then
  echo "check-axioms: axiom declaration outside lean/Rc/FFI.lean:" >&2
  printf '%s\n' "$axioms" >&2
  exit 1
fi

# (1c) native_decide hides axioms from the kernel audit; ban it.
native_decide=$(grep -RIn "native_decide" lean/Rc lean/Main.lean || true)
if [ -n "$native_decide" ]; then
  echo "check-axioms: native_decide found in lean/Rc:" >&2
  printf '%s\n' "$native_decide" >&2
  exit 1
fi

# (2) Serial unification build under the cross-process compile guard
# (same guard as scripts/build-module.sh; spin max ~180s, then fail loud).
cd "$lean_dir"
mkdir -p .lake
lock=.lake/compile-guard
tmp=""
cleanup() {
  if [ -n "$tmp" ]; then rm -f "$tmp"; fi
  if [ -f "$lock/owner" ] && [ "$(cat "$lock/owner" 2>/dev/null)" = "$$" ]; then
    rm -f "$lock/owner"
    rmdir "$lock" 2>/dev/null || true
  fi
}
trap cleanup EXIT INT TERM
if [ "${RC_SKIP_GUARD:-}" != "1" ]; then
  tries=0
  while ! mkdir "$lock" 2>/dev/null; do
    tries=$((tries + 1))
    if [ "$tries" -gt 90 ]; then
      echo "check-axioms: another Lean compile has held the lock >180s; refusing to parallel-compile (OOM guard). If it is wedged, remove $lock manually after checking ps." >&2
      exit 75
    fi
    sleep 2
  done
  echo "$$" >"$lock/owner"
fi
tmp=$(mktemp "${TMPDIR:-/tmp}/rc-check-axioms.XXXXXX")

if command -v timeout >/dev/null 2>&1; then
  timeout 900 lake build Rc
else
  lake build Rc
fi

if ! lake env lean AxiomCheck.lean >"$tmp" 2>&1; then
  cat "$tmp" >&2
  echo "check-axioms: AxiomCheck.lean failed" >&2
  exit 1
fi

if [ ! -s "$tmp" ]; then
  echo "check-axioms: AxiomCheck.lean produced no output" >&2
  exit 1
fi

cat "$tmp"

# (3) Allowlist audit of every `#print axioms` block in the report.
python3 - "$tmp" <<'PY'
import re
import sys

ALLOWED = {
    "propext",
    "Classical.choice",
    "Quot.sound",
    # Rc.FFI spec axioms (lean/Rc/FFI.lean, namespace Rc.FFI).
    "Rc.FFI.sha256_len",
    "Rc.FFI.sha512_len",
    "Rc.FFI.sha1_len",
    "Rc.FFI.dh_agree",
    "Rc.FFI.aead_auth",
    "Rc.FFI.aead_corr",
    "Rc.FFI.freshBytes_len",
}

text = open(sys.argv[1], encoding="utf-8", errors="replace").read()
blocks = re.findall(
    r"'[^']+' depends on axioms:\s*\[(.*?)\]", text, re.DOTALL
)
saw_clean = "does not depend on any axioms" in text
if not blocks and not saw_clean:
    print("check-axioms: no #print axioms blocks parsed", file=sys.stderr)
    sys.exit(1)

found = set()
for block in blocks:
    for name in block.split(","):
        name = name.strip().strip("'\"")
        if name:
            found.add(name)

offenders = sorted(found - ALLOWED)
if offenders:
    print("check-axioms: non-allowlisted axioms in AxiomCheck report:", file=sys.stderr)
    for name in offenders:
        print(f"  {name}", file=sys.stderr)
    sys.exit(1)
PY

echo "check-axioms: ok"
