#!/bin/sh
# Regenerate lean/fixtures/vectors.json from lean/GenVectors.lean.
# Single timed process; never a whole-package build. See lean/README.md
# compile discipline. GenVectors.lean ends with `#eval main`, so plain
# `lake env lean GenVectors.lean` prints the JSON (do not add --run).
set -eu

script_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
lean_dir=$(CDPATH='' cd -- "$script_dir/.." && pwd)
cd "$lean_dir"

mkdir -p fixtures
timeout 240 lake env lean GenVectors.lean > fixtures/vectors.json
echo "gen-vectors: ok fixtures/vectors.json"
