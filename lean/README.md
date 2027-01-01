# RC Lean runtime (branch `lean/native-runtime`)

Proven pure core for RC, replacing the Go + Wasmtime/WIT component system.
Functional core / imperative shell: each module is a total pure transition
`step : State → Event → State × List Effect` (`Rc.Effects`), executed in
order by a thin native shim. Old code is deleted only behind the milestone
gate that proves its replacement (see repo `ROADMAP.md`, Lean section).

## Conventions (swarm contract)

- Modules live in `lean/Rc/<Module>.lean`, namespace `Rc.<Module>`.
- Import **only** `Rc.FFI` and `Rc.Effects` (plus Lean core/Std). Do not
  import sibling swarm modules — unification wires composition later.
- **No `sorry`. No new axioms.** Axioms exist only in `Rc.FFI`
  (`sha256`, `ed25519Verify`, `ecdsaP256Verify`, `x25519*`, `hkdfSha256`,
  `aesGcm*`, `nowMs`, `freshBytes`). If a proof needs an assumption outside
  that list, state it as a hypothesis of the theorem instead.
- Every maintained file **< 300 lines** (repo rule).
- Total functions only in the pure core (`Option`/`Except` results, fuel
  where recursion is over input). No `partial def`.
- Theorems must actually be proved (`by induction`, `simp`, `omega`,
  `decide` on `Nat` goals). If a named obligation from the design is too
  hard this round, omit the theorem and list it in the module docstring
  under `TODO proofs:` — never fake it.
- Verify your file compiles before finishing:
  `cd lean && lake build Rc.<Module>` (first build fetches the toolchain
  via elan from `lean-toolchain`; `lake env lean Rc/<Module>.lean` also works).
- `#print axioms <theorem>` output belongs in your final report: every
  theorem must depend only on the standard Lean axioms
  (`propext`, `Quot.sound`, `Classical.choice`) plus `Rc.FFI` axioms
  already in the allowlist.

## Module map (original scout-synthesis design names, 2026-12-28 — historical)

Several modules below were renamed or merged during implementation; the
authoritative module list is the set of files under `lean/Rc/` (umbrella:
`lean/Rc.lean`). This table is kept as design history, not a build manifest.

| Module | Replaces | Key theorems |
|---|---|---|
| `DiagnosticsTypes` | diagnostics WIT + stores | `no_plaintext_in_diagnostics` (by type construction) |
| `ProtocolFrames` | `pkg/protocol` frames | `fragment_roundtrip`, `reassembly_bounded` |
| `CapabilityNegotiation` | mesh negotiation ×3 | `negotiated_subset_both_sides`, `advertisement_not_authority` |
| `Scheduler` | scheduler component | `nextOccurrence_strict`, `tick_at_most_once`, DST via instants |
| `LockAuthority` | RC Lock (`pkg/node/lock.go`) | `lock_tofu_once`, `generation_monotone`, `owner_never_lost` |
| `GrantValidity` | MCP/control/API grants | `expired_grant_never_accepted`, `grant_narrowing_only` |
| `AuthAcceptance` | WebAuthn ceremony/session layer | one session per ceremony, kind separation |
| `OriginPolicy` | RP/origin validation | origin normalization is total + decidable |
| `ExecutionLease` | component leases | `single_writer`, `managed_never_attachable` |
| `Journal` | output journals ×2 | `cursor_monotone`, `read_exact`, `bounded` |
| `ReplayRegistry` | replay filter + registry | `no_replay_after_persist`, `claim_before_spawn`, `sync_absent_becomes_lost` |
| `ControlSession` | control pipe endpoints | `nonce_unique`, `no_replay_dispatch`, `closed_terminal` |
| `UpdateAdmission` | updater/installers | `no_downgrade`, `same_digest_no_restart`, `archive_paths_safe` |
| `ShellParser` | deleted Rust shell (greenfield) | `parser_total`, `rcshell_never_system_shell` |
| `EnvPolicy` | environment handling | unset semantics, Windows PATH conflict |
| `CryptoVerify` | P-256 params + verify glue | generator on-curve by `decide` |
| `CborDecode` | WebAuthn CBOR parsing | total bounded decoder |
| `StorageCas` | durable-store CAS | `commit_increments_rev`, `conflict_unchanged` |

## Compile & memory discipline (MANDATORY — swarm OOM incident 2026-12-28)

A 20+-agent swarm running parallel `lake build`s OOMed a 16 GB machine
(Terminal footprint 77 GB; one stuck `lean` compile). These rules are
not advisory:

- **Never run `lake build` (whole package) during a swarm.** Compile
  exactly one file with the wrapper: `lean/scripts/build-module.sh Rc.<Module>`.
  The wrapper takes a cross-process lock (one compile at a time on the
  machine, all agents included) and hard-kills after 240 s.
- **Never run two Lean compiles concurrently**, foreground or background.
  If the lock is held, the wrapper waits/fails — do not bypass it with a
  bare `lake env lean` on a second file.
- **No heavy `decide` on large computations** (big `Fin`/Nat enumerations,
  long example evaluations) without a small-input sanity check first.
  Prefer `rfl` on tiny examples; if a compile exceeds ~4 minutes it is
  wrong, not slow — kill it, simplify the proof/example, retry once.
- **Unification (serial builds) is the only phase allowed to build the
  whole `Rc` root**, and then only via `scripts/build-module.sh` per
  module in sequence, or `check-axioms.sh` (which is sequential). This
  was added after the incident; do not regress it.
