---
name: lean-swarm-compile
description: Compile discipline for parallel Lean swarm agents in this repo — one locked, timed-out single-file compile at a time; never parallel or whole-package lake builds. Use whenever running lean/lake during multi-agent work on lean/.
---

# Lean swarm compile discipline

Origin: 2026-12-28, a 20+-agent swarm running concurrent `lake build`s
OOMed a 16 GB machine (77 GB Terminal footprint; one stuck `lean`
compile from a `decide`-heavy agent). Rules (also in `lean/README.md`
and root `AGENTS.md`):

1. Compile exactly one file at a time via `lean/scripts/build-module.sh Rc.<Module>`
   — it holds a cross-process lock (`.lake/compile-guard`) so no two
   agents compile concurrently, and hard-kills after 240 s.
2. Never run whole-package `lake build` during a swarm. Whole-root
   builds happen only serially at unification (`check-axioms.sh`).
3. A compile exceeding ~4 minutes is wrong, not slow: kill it,
   simplify the proof/example, retry once. No heavy `decide` over
   large enumerations without a small-input sanity check first.
4. If the lock is held >120 s, fail loud — do not bypass with a bare
   `lake env lean`. Check `ps` for a wedged `lean` PID and kill only
   that PID (never the terminal/session hosting the swarm).
