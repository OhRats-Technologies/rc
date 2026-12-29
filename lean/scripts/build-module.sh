#!/bin/sh
# Single-module Lean compile with swarm memory discipline.
#
# Usage: lean/scripts/build-module.sh Rc.<ModuleName>
#
# Why: on 2026-12-28 a parallel-agent swarm running concurrent
# `lake build`s OOMed a 16 GB machine (77 GB footprint from one stuck
# `lean` process). This wrapper enforces, machine-wide across agents:
#   1. at most ONE Lean compile at a time (lock dir under lean/.lake),
#   2. a hard 240 s timeout (a compile that long is wrong, not slow),
#   3. single-FILE compilation (`lake env lean <file>`), never the
#      whole-package parallel `lake build` graph.
# Unification may still use `lake build Rc` serially, one phase at a
# time; swarm/build agents must use this script. See lean/README.md.
set -eu

mod="${1:-}"
if [ -z "$mod" ]; then
  echo "usage: build-module.sh Rc.<ModuleName>" >&2
  exit 2
fi

# Resolve lean/ (parent of scripts/) regardless of caller cwd.
script_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
lean_dir=$(CDPATH='' cd -- "$script_dir/.." && pwd)
cd "$lean_dir"

file=$(printf '%s' "$mod" | tr '.' '/').lean
if [ ! -f "$file" ]; then
  echo "build-module: no such file: $file" >&2
  exit 2
fi

# Cross-process compile lock: spin briefly, then fail loud (do not bypass).
mkdir -p .lake
lock=.lake/compile-guard
tries=0
while ! mkdir "$lock" 2>/dev/null; do
  tries=$((tries + 1))
  if [ "$tries" -gt 60 ]; then
    echo "build-module: another Lean compile has held the lock >120s; refusing to parallel-compile (OOM guard). If it is wedged, remove $lock manually after checking ps." >&2
    exit 75
  fi
  sleep 2
done
trap 'rmdir "$lock" 2>/dev/null || true' EXIT INT TERM

echo "build-module: compiling $file (timeout 240s, exclusive lock)..."
timeout -k 10 240 lake env lean "$file"
echo "build-module: ok $mod"
