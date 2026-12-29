#!/bin/sh
set -eu

# Axiom / placeholder-proof gate for the Lean-native RC runtime.
# Usage: lean/scripts/check-axioms.sh   (from any directory)
#
# 1. Fail if a bare placeholder proof (`sorry` as code) appears in
#    lean/Rc or lean/AxiomCheck.lean. This is a plain grep for the word;
#    the one exception filtered below is a backticked prose mention
#    (`` `sorry` `` in the Rc.FFI docstring), which is documentation
#    about this very check, not code.
# 2. Build Rc, run AxiomCheck.lean, print its #print axioms report,
#    and fail if the report names the placeholder axiom sorryAx.

script_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
lean_dir=$(CDPATH='' cd -- "$script_dir/.." && pwd)
repo_root=$(CDPATH='' cd -- "$lean_dir/.." && pwd)
cd "$repo_root"

# (1) Placeholder-proof grep over the Lean sources under audit.
matches=$(grep -RIn "sorry" lean/Rc lean/AxiomCheck.lean || true)
filtered=$(printf '%s\n' "$matches" | grep -v '`sorry`' || true)
if [ -n "$filtered" ]; then
  echo "check-axioms: placeholder proof found:" >&2
  printf '%s\n' "$filtered" >&2
  exit 1
fi

# (2) Build, capture the axiom report, print it, reject sorryAx.
cd "$lean_dir"
lake build Rc

if ! output=$(lake env lean AxiomCheck.lean 2>&1); then
  printf '%s\n' "$output" >&2
  echo "check-axioms: AxiomCheck.lean failed" >&2
  exit 1
fi

printf '%s\n' "$output"

case "$output" in
  *sorryAx*)
    echo "check-axioms: sorryAx found in axiom report" >&2
    exit 1
    ;;
esac

echo "check-axioms: ok"
