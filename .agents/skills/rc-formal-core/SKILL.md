---
name: rc-formal-core
description: Design and proof discipline for the RC Lean 4 formal core. Load before creating or modifying any module in lean/Rc/ or lean/Main.lean.
---

# RC Formal Core Discipline

Derived from Water's theorem/philosophy discipline (`~/Projects/water/docs/PHILOSOPHY.md`):
measure the true information barrier first, prove what is impossible before searching
for what is optimal, and choose representations where storage, proof, and execution
are the same algebra.

## 1. Zero Heuristic Constants

Before introducing ANY numeric literal in `lean/Rc/`, classify it:
- **Architectural / protocol fact**: SHA-256 (32 B), SHA-512 (64 B), SHA-1 (20 B),
  Ed25519 pubkey (32 B) / sig (64 B), AES-256-GCM key (32 B) / nonce (12 B),
  RFC 6455 WS GUID, POSIX signal numbers (`INT=2`, `TERM=15`, `KILL=9`), HTTP status codes.
  Allowed as named constants.
- **Everything else** (buffer limits, reattach/term grace windows, clock skew,
  fragment/wire/message limits, reorder windows, generation caps, terminal geometry
  bounds, retry counts, diagnostic retention limits): **MUST NOT** be hardcoded in
  core definitions or theorems. Pass them in a proof-carrying `Config` / `Policy`
  record (e.g., `0 < limit`, `fragmentBytes ≤ wireLimit`, `minDim ≤ maxDim`) and
  quantify theorems over all valid configs.

Never duplicate `CAP = 2^64 - 1` or `satAdd` inside pure mathematical modules.
Use unbounded `Nat` in the pure core; check wire width at the FFI/codec edge.

## 2. Separate Clock Domains

- `MonoMs`: monotonic milliseconds for deadlines, leases, idle/assembly timeouts.
  Monotonicity eliminates backward-clock hacks and makes timeout liveness provable.
- `WallMs`: wall-clock milliseconds strictly for human-facing grant windows
  (`issuedAt`, `expiresAt`) and calendar scheduling.

## 3. Typestate Sum Types (Illegal States Unrepresentable)

Never use flat records with `closed : Bool`, `phase : Phase`, or mutually exclusive
`Option` fields when a sum type captures the exact reachable states:
- `Lease`: `attached | detached | managed | terminating | closed`
- `ExecSpec`: `interactive | attachedPipe | managed`
- `NodeState`: `unbootstrapped | locked | revokedPending | erased`
- `Session`: `open ActiveEndpoint | closed`

## 4. Single Authority Semilattice + Proof-Carrying `Permit`

- One `Cap` bounded meet-semilattice (`a ⊓ b ≤ a`). Never duplicate `Role` enums.
- Embed credential public keys directly inside `Lock.Member` so the lock snapshot
  is a self-contained root of trust (no separate `CredStore` / `PubkeyJoin` gap).
- Verify once into a `Permit` evidence term and pass `Permit` to state transitions.
  Never pass `authenticated : Bool` or `principalCanExecute : Bool` into core steps.

## 5. Causal Effect Trees (`Prog`)

Model side-effecting transitions as finite typed `Prog α` trees over `Op : Type → Type`:
- Persist-before-spawn is a monadic data dependency proved by structural induction.
- Failed effects never advance pure state.
- `interpIO` (native `RealFFI`) and `interpPure` (proofs/tests) execute the exact
  same `Prog` terms. Never bypass `Prog` with ad-hoc `RealFFI` calls.

## 6. Optimal Information & Single Injective Codec

- **Replay**: exact expiry-bounded claim set (`prune now` drops entries already
  rejected by the expiry gate) with small delta persistence — zero false positives,
  no 1 MiB Bloom filter re-serialization.
- **Journal**: canonical run-length `ByteArray` chunks with cached `totalBytes`
  (adjacent chunks always have distinct streams; $O(1)$ amortized append/evict;
  no boxed `List UInt8`, no redundant read-time `mergeRaw`).
- **Wire/Hash**: one tagged length-prefixed `CanonicalCodec` with a single
  `encode_injective` theorem used by all signed/hashed objects.

## 7. Build, Completeness & Pre-Merge Discipline

- Keep every maintained `.lean` file **< 300 lines** (`scripts/check-source-size.sh`).
- Zero `sorry`, zero new axioms outside `Rc.FFI`, zero stubs (`501`, `not yet wired`, in-memory-only server state).
- **Feature-parity before deletion:** never delete an existing domain module until its clean replacement is implemented, wired end-to-end (including durable persistence across restarts), compiled, axiom-audited, and smoke-tested.
- **No UI/CLI slop copy:** keep terminal and web copy terse and factual; never repeat technical disclaimers in headings or chrome.
- **2D Cell Grid for TUI:** render into a bounds-safe `Rc.Grid` (`x < cols ∧ y < rows`) with run-length SGR escapes and synchronized output (`\x1b[?2026h`…`\x1b[?2026l`), never raw ANSI string concatenation.
- Compile one module at a time during parallel work (`lean/scripts/build-module.sh Rc.<Module>`).
- Before merge: run `lean/scripts/check-axioms.sh`, `scripts/check-source-size.sh`, `lean/scripts/build-exe.sh`, `lean/scripts/smoke.sh`, `lean/scripts/user-journeys.py`, AND `lean/scripts/node-e2e.py` (real outbound NodeAgent Ed25519 PoP + PTY + remote exec + restart persistence + 410 cleanup + `node --check` on live served JS).
- Before reporting a release or deploy complete: actively watch `gh run list`, verify `gh release view <tag>` has all assets live, verify `rc upgrade --check` resolves the new release, and verify `ssh coolify` is running the exact pushed commit healthy. Never ship gaps or hand back "next steps" you can finish immediately.
