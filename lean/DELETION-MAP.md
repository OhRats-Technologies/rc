# RC deletion / supersession map: Go + Wasm → Lean

Branch `lean/native-runtime`, 2026-12-28. Line counts are `wc -l` over the
whole directory (Go tests included unless noted), computed 2026-12-28.
Lean module names are exact from `ls lean/Rc` (70 modules, 18,761 lines).
Proven-module existence ≠ deletion permission: a path is deletable only
when the executable path that exercises its replacement passes its gate.

Totals being replaced: `pkg/`+`cmd/` 47,527 · `components/` 84,604 ·
`wit/` 2,331 · `profiles/` 159 · `scripts/` 2,746 (excl. `__pycache__`).
Kept permanently: `web/` 3,986 (see §5).

## 1. Milestones

| ID | Meaning | Lean modules principally proved |
|---|---|---|
| M1 | Diagnostics / frames / codecs | `DiagnosticsTypes`, `ProtocolFrames`, `WireCodec`, `TransportBounds`, `JsonParse`, `CborDecode`, `Base64`, `UrlParse`, `HttpParse`, `HtmlEscape`, `StateEncode` |
| M2 | Crypto-verify / WebAuthn / sessions | `FFI` (axiom boundary), `CryptoVerify`, `Ed25519Verify`, `DerSigParse`, `AuthAcceptance`, `OriginPolicy`, `ServerSessions` |
| M3 | Lock / grants / authz | `LockAuthority`, `ValidatedLock`, `LockCodec`, `GrantValidity`, `VerifiedGrant`, `HttpAuthz`, `PermissionPolicy`, `AuthzPolicyData`, `WorkspaceMembership`, `Enrollment`, `OAuthLifecycle`, `DeviceRegistry`, `QrPairing` |
| M4 | Journal / replay / leases | `Journal`, `JournalContent`, `ReplayRegistry`, `ExecutionLease`, `McpCursor`, `ProcessPolicy`, `RetentionPolicy`, `NodeLifecycle`, `Composition` (spawn gate) |
| M5 | Process host + shell / scheduler | `Step`, `Runtime` (`ShimOps` spec), `ShellParser`, `ShellLexerComplete`, `ShellQuote`, `ShellChecked`, `ShellExecutor`, `EnvPolicy`, `Scheduler`, `CronParser`, `CalendarProof`, `TimerHeap` |
| M6 | Update / install / service / config | `UpdateAdmission`, `InstallerAdmission`, `TarParse`, `SafePath`, `ServiceUnit`, `Config`, `CliParser`, `Quota`, `RateLimit`, `CircuitBreaker`, `RetryPolicy`, `Activation` |
| M7 | Kernel / components / WIT / profiles deleted | needs M5 + M10 (Lean binary must run everything wasmtime ran) |
| M8 | Server port (design milestone) | realized by M12 below |
| M10 | Executable skeleton (this phase) | Lean `rc` binary: `CliParser` dispatch + `Runtime.drive` over native `RealFFI`/`RealShim` implementing `ShimOps`. ⚠ At the 70-module `ls lean/Rc` taken for this map, no `RealShim`/`RealFFI`/`ServerCore` module existed — `Runtime.ShimOps` was spec-only; RealFFI/shim work is the M10 deliverable landing concurrently |
| M11 | Daemon wiring | Node daemon: `Composition` gate + persisted lock/grants (`ValidatedLock`, `LockCodec`), replay/journal durability in shim, control pipe, `process.sync`→lost |
| M12 | Server handler wiring | `ServerCore` handlers over `ServerSessions`, `HttpAuthz`, `DeviceRegistry`, `WorkspaceMembership`, `OAuthLifecycle`, MCP (`McpCursor`); legacy DB import runbook executed |

## 2. Go packages and commands

| Path | Lines | Lean replacement module(s) | Disposition |
|---|---:|---|---|
| `pkg/context` | 576 | `Effects`, `Step` (service-locator concept dropped; no 1:1 module) | **DELETE NOW** — 0 importers outside itself (grep-verified) |
| `pkg/apiclient` (bearer branch) | 584 total | `HttpAuthz`, `GrantValidity`, `ControlSession` | **Bearer DELETE NOW**: `CredentialBearer` (`auth.go:26,32,53`) + `client.go:138-139` `Authorization: Bearer …`; 0 external users. Rest KEEP-TEMPORARY → DELETE-AT-M11 (importers: `pkg/cli/{remote_shell,devices,login}`, `pkg/node/{qr_enroll,auth,enrollment}`) |
| `pkg/diagnostics` | 115 | `DiagnosticsTypes` | DELETE-AT-M11 (importers `pkg/cli/run.go`, `pkg/cli/logs.go`; logic proven at M1, CLI replaced at M11) |
| `pkg/protocol` | 907 | `ProtocolFrames`, `WireCodec`, `TransportBounds`, `ControlSession` | DELETE-AT-M11 (daemon must speak the wire before Go frames go) |
| `pkg/crypto` | 666 | `FFI` + `CryptoVerify`, `Ed25519Verify`, `DerSigParse` | DELETE-AT-M10 (gate: RealFFI crypto ops in skeleton) |
| `pkg/mesh` | 1,351 | `CapabilityNegotiation`, `WireCodec` | DELETE-AT-M7 (only importer: `tests/integration/domains_keys_mesh_test.go`) |
| `pkg/qr` | 847 | `QrPairing`, `Enrollment` | DELETE-AT-M12 (importers: `pkg/server/qr_{enroll,routes}.go`, `pkg/cli/enroll.go`) |
| `pkg/version` | 194 | `UpdateAdmission` (downgrade rules), `Config` | DELETE-AT-M6 |
| `pkg/update` | 1,545 | `UpdateAdmission`, `InstallerAdmission`, `TarParse`, `SafePath` | DELETE-AT-M6 (gate: Lean-binary `rc update`/`rc upgrade` smoke incl. same-digest no-restart) |
| `pkg/auth` | 8,802 | `AuthAcceptance`, `ServerSessions`, `OriginPolicy`, `OAuthLifecycle`, `Enrollment`, `WorkspaceMembership`, `HttpAuthz`, `CborDecode`, `CryptoVerify` | KEEP-TEMPORARY → DELETE-AT-M12. Sub-row: `pkg/auth/webauthn` 2,364 → `CborDecode`, `DerSigParse`, `CryptoVerify`, `Ed25519Verify` |
| `pkg/auth/legacy_*` | 1,280 | none (one-time DB import, then dead) | KEEP-TEMPORARY → DELETE-AT-M12, only after import runbook (§6) |
| `pkg/cli` | 1,882 | `CliParser`, `Config`, `ServiceUnit`, `Enrollment`, `DeviceRegistry`, `ShellExecutor` | KEEP-TEMPORARY → DELETE-AT-M11 |
| `cmd/rc` | 17 | M10 Lean executable entry (`Runtime.drive` + RealFFI) | DELETE-AT-M10 (replaced by Lean `rc`, not merely removed) |
| `pkg/kernel` | 8,441 | `Runtime`, `Step`, `Effects`, `Composition`, `StorageCas` | KEEP-TEMPORARY → DELETE-AT-M7 · of which `pkg/kernel/capi` 7,689 (wasmtime C host incl. `callbacks.c`) → no replacement, deleted |
| `pkg/node` | 3,733 | `Composition`, `Runtime`, `LockAuthority`+`ValidatedLock`, `ReplayRegistry`, `Journal`, `ControlSession`, `NodeLifecycle` | KEEP-TEMPORARY → DELETE-AT-M11 (§4) |
| `pkg/platform` | 2,143 | `Runtime.ShimOps` (RealFFI, M10/M11) + `ServiceUnit`, `SafePath`, `Config` | KEEP-TEMPORARY → DELETE-AT-M11 (§4) |
| `pkg/server` | 15,603 (10,325 non-test) | `ServerSessions`, `HttpAuthz`, `AuthAcceptance`, `OAuthLifecycle`, `McpCursor`, `HttpParse`, `HtmlEscape`, `DeviceRegistry`, `WorkspaceMembership` | KEEP-TEMPORARY → DELETE-AT-M12 (§4) |
| `cmd/rc-server` | 121 | M12 `ServerCore` entry | DELETE-AT-M12 |

## 3. Wasm components, WIT, profiles

`NOW*` = delete now **in the same change** that strips the component from
`profiles/*-smoke.toml` and passes `scripts/validate-profiles.py` +
`scripts/check-components.sh`. `(legacy)` = member of the v0.19.2 legacy
bundle (§6): deletion also gated on that decision.

| Path | Lines | Lean replacement | Disposition |
|---|---:|---|---|
| `components/fixture-broken` | 625 | — (test fixture) | DELETE NOW* |
| `components/fixture-collision` | 556 | — | DELETE NOW* |
| `components/fixture-consumer` | 644 | — | DELETE NOW* |
| `components/fixture-limit` | 561 | — | DELETE NOW* |
| `components/fixture-provider` | 672 | — | DELETE NOW* |
| `components/fixture-provider-v2` | 635 | — | DELETE NOW* |
| `components/fixture-trap` | 552 | — | DELETE NOW* |
| `components/api-credential-fixture` | 2,783 | — | DELETE NOW* |
| `components/artifact-cache-fixture-consumer` | 926 | — | DELETE NOW* |
| `components/artifact-cache-fixture-mesh-adapter` | 779 | — | DELETE NOW* |
| `components/artifact-cache-fixture-provider-v2` | 772 | — | DELETE NOW* |
| `components/events-fixture` | 2,134 | — | DELETE NOW* |
| `components/identity-fixture` | 2,091 | — | DELETE NOW* |
| `components/key-custody-fixture` | 1,058 | — | DELETE NOW* |
| `components/mesh-policy-fixture` | 1,759 | — | DELETE NOW* |
| `components/storage-fixture` | 1,271 | — | DELETE NOW* |
| `components/webauthn-fixture` | 1,078 | — | DELETE NOW* |
| `components/websocket-fixture-provider` | 1,681 | — | DELETE NOW* |
| `components/websocket-fixture-test` | 1,232 | — | DELETE NOW* |
| `components/http-stream-fixture` | 1,138 | — | DELETE NOW* |
| `components/transport-test` | 906 | `ProtocolFrames`, `TransportBounds` | DELETE NOW* (test harness) |
| `components/call-context-consumer` | 641 | `Step` (context threading) | DELETE NOW* |
| `components/transport-webrtc` | 1,059 | none — AGENTS.md forbids WebRTC/ICE in control path; encrypted WS (`ControlSession`) is the only transport | **DECISION NOW**: DELETE NOW iff legacy bridge dropped (§6), else KEEP-TEMPORARY → DELETE-AT-M7 |
| `components/api-credential-store` | 3,165 | `GrantValidity`, `StorageCas` | DELETE-AT-M7 |
| `components/artifact-cache-local` | 917 | none (updater fetch is direct: `UpdateAdmission`) | DELETE-AT-M7 |
| `components/artifact-cache-mesh` | 921 | `CapabilityNegotiation` | DELETE-AT-M7 |
| `components/crypto-control` | 1,578 | `CryptoVerify`, `Ed25519Verify`, `FFI` | DELETE-AT-M7 |
| `components/diagnostics-cli` | 1,240 | `DiagnosticsTypes` | DELETE-AT-M7 (legacy) |
| `components/diagnostics-mesh` | 978 | `DiagnosticsTypes`, `CapabilityNegotiation` | DELETE-AT-M7 |
| `components/diagnostics-reporter` | 790 | `DiagnosticsTypes` | DELETE-AT-M7 (legacy) |
| `components/diagnostics-store` | 1,147 | `DiagnosticsTypes`, `StorageCas` | DELETE-AT-M7 (legacy) |
| `components/diagnostics-ui` | 1,113 | `DiagnosticsTypes` + M12 server pages | DELETE-AT-M12 |
| `components/events-store` | 3,469 | `StorageCas`, `JournalContent` (SSE `/api/v1/events` is server-side) | DELETE-AT-M12 |
| `components/execution-runtime` | 5,322 | `Composition`, `ReplayRegistry`, `ExecutionLease`, `Journal` | DELETE-AT-M7 (gate M5+M11 smoke) |
| `components/github-source` | 1,256 | `UpdateAdmission`, `InstallerAdmission` | DELETE-AT-M7 (legacy) |
| `components/http-source` | 972 | `UpdateAdmission`, `HttpParse` | DELETE-AT-M7 (legacy) |
| `components/http-stream-finite` | 823 | `HttpParse`, `TransportBounds` | DELETE-AT-M7 |
| `components/identity-http` | 4,208 | `AuthAcceptance`, `OriginPolicy`, `ServerSessions`, `HttpAuthz` | DELETE-AT-M12 |
| `components/identity-store` | 4,980 | `ServerSessions`, `AuthAcceptance`, `StorageCas` | DELETE-AT-M12 |
| `components/key-custody-local` | 1,384 | `FFI` (native custody in shim; X25519/AES never in Lean) | DELETE-AT-M7 |
| `components/local-source` | 844 | `UpdateAdmission` | DELETE-AT-M7 (legacy) |
| `components/mesh-policy` | 2,331 | `CapabilityNegotiation`, `PermissionPolicy` | DELETE-AT-M7 |
| `components/oci-source` | 1,363 | `UpdateAdmission`, `TarParse` | DELETE-AT-M7 (legacy) |
| `components/package-manager` | 4,494 | `StorageCas` (`component-store.installed` reporting only; `rc add/install` already out of scope per `docs/GO-MIGRATION-STATUS.md`) | DELETE-AT-M7 (legacy) |
| `components/process-policy` | 1,470 | `ProcessPolicy` | DELETE-AT-M7 (legacy) |
| `components/scheduler` | 4,506 | `Scheduler`, `CronParser`, `CalendarProof`, `TimerHeap` | DELETE-AT-M7 (gate M5) |
| `components/updater` | 1,215 | `UpdateAdmission`, `InstallerAdmission`, `TarParse` | DELETE-AT-M6 |
| `components/webauthn-es256` | 2,708 | `CryptoVerify`, `DerSigParse`, `CborDecode` | DELETE-AT-M7 |
| `components/webui-app` | 1,440 | `web/` TS (kept, §5) + M12 server HTML | DELETE-AT-M12 |
| `components/webui-shell` | 4,417 | `web/` TS (kept, §5) + M12 server HTML | DELETE-AT-M12 |
| `wit/plugin.wit` | 295 | `Effects`, `Step`, `Runtime` (closed effect vocabulary replaces WIT imports) | DELETE-AT-M7 |
| `wit/*-worlds.wit`, `wit/devices.wit`, `wit/http-stream.wit`, `wit/websocket-plugin.wit` (16 files) | 261 | per-domain modules in §2/§3 | DELETE-AT-M7 |
| `wit/deps/` | 1,775 | — (dependency worlds, generated) | DELETE-AT-M7 |
| `profiles/` (18 files) | 159 | none — single Lean binary has no component profiles; `Config` | DELETE-AT-M7 (`core.toml`); `*-smoke.toml` fixture entries removed with NOW* deletions |

## 4. Scripts, packaging, installers, web

| Path | Lines | Lean replacement | Disposition |
|---|---:|---|---|
| `scripts/{build-component,check-component,check-components,check-component-boundaries,check-diagnostics-capabilities,validate-components,validate-profiles,assemble-profile,profile-components,release-component,package-fixture-server,smoke-wasmtime-cache}.*` (12 files) | 814 | none (component build/validation machinery) | DELETE-AT-M7 |
| `packaging/build-core-bundle.sh` | 60 | `UpdateAdmission` bundle rules in Lean binary | DELETE-AT-M7 |
| `packaging/build-legacy-core-bundle.sh` | 43 | — (v0.19.2 bridge, §6) | DECISION NOW with `transport-webrtc` |
| `packaging/rc-upgrade.json` | 4 | `UpdateAdmission` | DELETE-AT-M6 |
| `scripts/{affected-units,test-affected-units}` | 303 | retarget to Lean modules | KEEP-TEMPORARY → retarget at M10 |
| `scripts/{check-source-size,check-version,check-doc-links,check-shared-assets,find-compatible-workflow-run}` (5 files) | 229 | — | KEEP |
| `scripts/{browser-e2e*,identity-http-e2e,webview-smoke,smoke-install,smoke-container,copy-installers}` + `windows-*.ps1`, `repair-windows-service.ps1`, `test-windows-installer-path.ps1` | 1,400 | — (e2e/smoke harnesses stay; they test the Lean binary/server after M10/M12) | KEEP |
| `public/{install.sh,android-enroll.sh,install.ps1}` | 710 (in `public/`) | `InstallerAdmission.decideInstall` spec | KEEP as thin shells: gather pinned URL/manifest/digest inputs, delegate admission to `rc` logic; no policy in shell |
| `web/` (`client/` 1,981 TS + CSS/assets) | 3,986 | state machines mirrored in Lean (`ControlSession`, `AuthAcceptance`, `ServerSessions`, `QrPairing`, `McpCursor`) | **KEEP permanently** (§5) |

## 5. Safe NOW vs. must-not-delete

**Safe NOW** (each behind its §7 gate):

1. `pkg/context` (576) — zero importers, verified by grep over all `*.go`.
2. `pkg/apiclient` bearer branch — zero external users of `CredentialBearer`;
   signed Ed25519 API-key path untouched. (MCP OAuth bearer tokens are a
   separate short-lived resource-bound credential — do not touch.)
3. 20 `*fixture*` components (22,947 lines) + `transport-test` +
   `call-context-consumer`, with smoke-profile entries stripped same-change.
4. `transport-webrtc` legacy bridge — **decision point only**: delete now
   iff the v0.19.2 bridge (§6) is formally dropped; otherwise keep-temporary.

**Must NOT be deleted until replacements are wired:**

- `pkg/server` (+ `cmd/rc-server`, `pkg/auth`) — until M12 `ServerCore`
  handlers are wired and identity/MCP/browser e2e pass against the Lean server.
- `pkg/node` execution (`execution*.go`, `hosted_mcp*.go`, `journal.go`,
  `lock.go`) — until M11 RealShim+`Composition` daemon path is smoke-tested:
  enroll → lock install → `process_run` → output drain → cancel → reconnect
  `process.sync` marks absent IDs `lost`.
- `pkg/platform` — until RealFFI implements `ShimOps` OS ops: durable
  state-dir resolution, `stat`, run-lock `flock`, process spawn/signal/kill,
  service install (systemd/launchd/Scheduled Task), security descriptors.
- `pkg/kernel`/`pkg/kernel/capi` — until M7 gate + `components.db` audit (§6).
- Legacy-bundle components — until the v0.19.2 bridge decision (§6).

**TS/browser stays:** `web/` is kept; only its state machines are mirrored
in Lean. Server-rendered HTML remains server-owned (M12), JS only enhances.
**Installers** become thin shells delegating to `rc` logic whose pure spec
already exists (`InstallerAdmission`); shell-side remains input gathering.

## 6. Risks per deletion

- **Legacy DB import (`pkg/auth/legacy_*`, 1,280 lines).** Carries MCP client
  registrations + Owner-signed grants across the account-store migration
  (OAuth tokens/codes intentionally not imported — hash encoding differs).
  Deleting before the import has run against a production snapshot silently
  strands MCP clients/grants. Gate: runbook executed on a prod-snapshot copy,
  counts reconciled, then DELETE-AT-M12.
- **`components.db` / rc-domain keys audit (before M7).** Kernel storage path
  is `<data>/components.db` (`pkg/kernel/component_host.go:21`); the capi
  SQLite durable store (`domain_keys.go`, `domain_api*.go`,
  `domain_identity*.go`, `domain_mesh*.go`, `domain_events*.go`,
  `domain_session.go`) holds key-custody/identity/mesh/session rows there.
  Audit every table/namespace in a real `components.db` for rc-domain keys
  with no Lean replacement before deleting `pkg/kernel` or the bundle.
- **v0.19.2 legacy bundle bridge.** `packaging/build-legacy-core-bundle.sh`
  emits an exact 10-member set (`diagnostics-cli`, `diagnostics-reporter`,
  `diagnostics-store`, `github-source`, `http-source`, `local-source`,
  `oci-source`, `package-manager`, `process-policy`, `transport-webrtc`)
  that v0.19.2 validates member-for-member. Deleting any member or the
  bundle script breaks upgrades *from* 0.19.2. Gate: explicit support-window
  decision + raised `minimumUpgrader` floor + upgrade-from-0.19.2 smoke.
- **Composition pubkey-join gap.** `Composition.snapshotToSnapView` joins
  member credential IDs via a caller-supplied map; IDs absent from the map
  are dropped, and `verifyMcpGrant` does not itself prove the control
  signing key belongs to an Owner credential. M11 wiring must obtain the
  key through `verifyControlProof` (`VerifiedGrant`) first — deleting
  `pkg/node/lock.go` before that join is wired in the daemon reopens it.
- **`ShimOps` is spec-only today.** `Runtime` proves ordering/abort
  sequencing over injected ops; no theorem speaks about a real shim.
  M10/M11 gates must smoke-test the *native* ops (fsync-before-ack,
  kill-group verified-empty, exact-bytes stdin), not just the model.

## 7. Verification gate per milestone

Lean gate (all milestones): `lean/scripts/build-module.sh Rc.<Module>` per
touched module (serial, 240 s lock — never parallel `lake build` during
swarm work, per `lean/README.md`); at unification, `lean/scripts/check-axioms.sh`
(sequential whole-`Rc` build; rejects `sorryAx`, allowlist = standard axioms
+ `Rc.FFI` axioms only). Go side stays green (`go test ./...` for affected
packages) until the milestone that deletes it.

| Milestone | Extra gate beyond Lean compile |
|---|---|
| NOW items (§5) | `grep` importer proof re-run; `validate-profiles.py` + `check-components.sh` (until M7); `go build ./...` |
| M1–M6 | module theorems build; deterministic wire/crypto fixtures match Go values (frames, CBOR, grant bytes) |
| M6 | Lean-binary `rc update`/`rc upgrade` smoke: happy path, same-digest no-restart, downgrade rejected, digest mismatch rejected |
| M7 | `smoke-container.sh`; Lean binary loads/runs with zero wasmtime/component artifacts; `components.db` audit signed off |
| M10 | serial `lake build` of executable; `rc version|status|doctor` smoke on Linux/macOS (+Windows for control plane) |
| M11 | daemon smoke: enroll → RC Lock install → spawn rejected pre-lock/expired/replayed → run → stdin exact bytes → cancel INT/TERM/KILL → reconnect sync→lost; scheduler trigger through ordinary runtime |
| M12 | `scripts/browser-e2e*.ts`, `identity-http-e2e.ts`, MCP e2e (register→PKCE→consent→lock sync→`process_run`→revoke) green against Lean server; legacy-import runbook on snapshot copy |
