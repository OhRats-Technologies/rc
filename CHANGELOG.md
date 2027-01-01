# Changelog

All notable RC changes are recorded here. Published tags are immutable.

## [0.25.6] - 2027-01-01

### Reliability & Node Runtime
- Auto-restart active OS service (`party.ohrats.rc` on macOS, `rc.service` on Linux) after CLI `rc upgrade` replaces the binary on disk so the running daemon never stays stale on an unlinked old binary.
- Made persistent TLS sockets in `lean/shim/rc_tls.c` non-blocking after handshake and added `SSL_peek` handling in `rc_tls_poll` so TLS 1.3 post-handshake records (such as `NewSessionTicket`) and partial records never stall `SSL_read` into a spurious `SO_RCVTIMEO` disconnect.
- Scoped `Rc.LiveMcp.waitForProc` to drain only the awaited process (`drainOneUnlocked`) instead of scanning all tracked processes under `env.mu` every 10ms.
- Added epoch-ms timestamps and explicit disconnect reasons (`ping_timeout`, `tls_read_error`, `tls_eof`, `tx_flush_failed`, etc.) to `Rc.NodeAgent` logs.

## [0.25.5] - 2027-01-01

### Performance & Concurrency
- Eliminated Node WebSocket head-of-line blocking: `Rc.NodeFrames.handleTextMsg` now dispatches blocking tool/exec/upgrade frames (`exec.run`, `process.status`, `process_input`, `process_cancel`, `image.view`, `exec.server`, `node.upgrade`) to background `IO.asTask` workers.
- Added `Rc.NodePty.TxQueue` owned exclusively by the `Rc.NodeAgent.bridgeLoop` thread so OpenSSL `SSL*` reads/writes remain strictly single-threaded while replies flush within <=10ms under load and 250ms when idle.
- Serialized `Rc.LiveMcp.ProcEnv` state mutations with a `Std.Mutex Unit` (releasing the lock during `waitForProc` sleeps) and raised `RC_MAX_PROCS` in `rc_spawn.c` from 16 to 64.
- Added `E2E 4c` to `node-e2e.py` verifying 5 concurrent fast MCP calls complete in <2s while a 3s `process_run` is waiting.

## [0.25.4] - 2027-01-01

### Security & Proven Policy
- Consolidated CSRF `Origin` checks into `Rc.ServerPolicy.originAllowed` (proved) and enforced it on all cookie-authenticated live routes (`/api/v1/events`, `/api/v1/terminal/:id`, `/api/v1/devices/:id/upgrade`, `POST /api/v1/processes/:id`).
- Enforced `POST`-only on `/api/v1/devices/:id/upgrade` (`405` on `GET`).
- Upgraded `/api/v1/enroll/approve` to `.stepUpSession` in `Rc.ServerPolicy` and required a proof-carrying `AuthControl.StepUpSession` witness in `Rc.Flows.approveEnroll`.
- Bounded ephemeral `loginCodes` and `enrollTickets` in `Rc.Flows` (proved `startLoginCode_len_le`, `startEnroll_len_le`) and added exhaustive `Rc.ServerPolicy.persistsState` so public ephemeral flow routes do not stall the global mutex on disk fsyncs.

### Concurrency & Safety
- Fixed PTY master FD leak in `Rc.NodePty.closePty` (`RealFFI.fdClose`).
- Removed unlocked `LiveBridge.sendWsText`; all server-to-Node frames (`lock.sync`, RPCs, terminal frames) now serialize through per-connection `NodeConn.writeMu`.
- Protected all `rc_slots` accesses with `rc_slot_mu` in `rc_spawn.c` and released reserved slots on `cargv` OOM in `rc_pty.c`.

### Usability
- `Rc.ServerControl.handleControlGrantPrepare` now bootstraps gen-0 workspace RC Lock chains on fresh workspaces (`ensureWorkspaceChain`, proved non-overwriting) and returns a passkey-signed authority sync challenge when an existing chain lacks a newly enrolled device or newly authorized browser control key, handled transparently in `/app.js`.
- Upgraded browser terminal output rendering to a VT/CR/BS line-buffer renderer (`termFeed`) supporting carriage-return overwrites, backspace, screen clear, and erase-to-EOL.

## [0.25.3] - 2027-01-01

### Security
- Browser passkey setup and public signup (`doReg` in `/app.js`) now send `clientDataJSON`, fixing `400 missing_webauthn_fields` against strict WebAuthn attestation verification.
- `POST /api/v1/devices/:id/processes` now claims API-key PoP nonces via `NonceStore.claimIO`, closing the replay window on that route.
- `rc_tls.c` guards slot access with mutex-protected reference counting and `shutdown()` on close, eliminating the concurrent close race/UAF window.

### Stability & Performance
- Added bidirectional WebSocket ping/pong liveness timeouts in `Rc.NodeAgent` (20s idle / 15s pong deadline) and `Rc.LiveBridge` (20s idle / 20s pong deadline), plus `SO_KEEPALIVE`, `TCP_NODELAY`, and listen backlog `128` in `rc_socket.c`/`rc_tls.c`, so Nodes recover automatically from macOS sleep/wake and silent NAT/proxy drops.
- Serialized concurrent writes to each Node WebSocket with a per-connection `Std.Mutex`, made `handleNodeConnect` check-and-insert atomic, fixed `broadcastSseTo` to preserve mid-broadcast SSE connects, and made `callNodeRequest` fail fast on Node disconnect.
- `Rc.LiveMcp.runProcessOwned` now persists one atomic replay watermark file per `grantId` (`replay-<sha256>`) instead of an unbounded `replay-proc-*` file per process.

### Web UI
- Added mobile topbar and slide-over sidebar drawer (`<= 760px`), `100dvh` viewport sizing, horizontal scroll wrappers (`.tbl-wrap`), wrapping action bars/forms, and fixed `[data-dev-link]` row pointer cursors.
- Browser terminal now syncs PTY dimensions via `ResizeObserver`/window `resize` and supports clipboard paste.

## [0.25.2] - 2026-12-30

### Added
- One-click Node update from the website: the device page shows the node's reported version and an **Update** button when it differs from the server version. Clicking (step-up passkey required) sends a server-signed `node.upgrade` frame; the Node verifies pin + expiry + nonce, self-upgrades through the SHA256SUMS-verified `Rc.Upgrade` path, replies, and exits nonzero so launchd/systemd restarts it on the new binary.
- Nodes report their version on WS connect (`x-rc-version` header), stored on the device record and exposed in the devices API.
- `rc restart` / `rc service restart` bounce the per-user node service (launchd/systemd).

## [0.25.1] - 2026-12-30

### Fixes
- Node lock-sync pin healing: enrollments predating server-key pinning now TOFU-pin the server Ed25519 key from the first signed `lock.sync` frame (persisted durably, never overwrites an existing pin). Previously such nodes stayed ONLINE but silently rejected every grant (`grant_not_recognized`) and never spawned terminal PTYs.
- Web: dialog close buttons use `data-close-dlg` bindings instead of inline `onclick` handlers (blocked by the page CSP).
- Consent page: restored `auth-form` layout, aligned checkbox rows, grouped Approve/Cancel actions.
- CLI: `rc update [--check]` is now an alias for `rc upgrade` (single-binary build has one self-update path).

## [0.25.0] - 2026-12-30

- Restore standard remote MCP: strict JSON-RPC 2.0/Streamable HTTP envelopes
  (id echo, 202 notifications, protocol negotiation), RFC 9728 protected-resource
  and full RFC 8414 authorization-server discovery, form-encoded OAuth 2.1/PKCE
  token endpoint, browser consent with passkey-authorized control keys, exact
  tool `outputSchema`s, and SDK-verified tool results. Gemini/standard MCP
  clients can connect at `https://rc.ohrats.party/mcp` again.
- Credential independence: session tokens, user IDs, workspace IDs, OAuth
  codes, access/refresh tokens, and family IDs are independent CSPRNG draws
  (previously one per-request value seeded several credentials, enabling
  account takeover from a leaked user ID and refresh-token derivation from an
  access token).
- Authorization hardening: exhaustive per-route gate table, capability checks
  on terminal/exec paths, fresh passkey step-up enforced where required,
  API keys rejected from human-only flows, per-process ownership on the Node,
  random process IDs, and replay-resistant PoP nonces for API keys and Nodes.
- Node-local RC Lock enforcement: Nodes verify Owner-signed MCP grants and
  browser control grants against their persisted local lock before executing;
  lock syncs and 410 tombstones require the enrollment-pinned server key;
  heartbeat/connect require signed PoP before existence answers.
- Remove server-local command execution (`deviceId=local`) from HTTP and MCP
  surfaces; separate stdout/stderr process pipes with non-blocking reaping.
- QR sign-in binds polling to an initiator secret and requires confirm +
  passkey step-up on the approving device; sessions are single-use.
- Fail-loud durable state (v2 format, atomic 0600 writes, legacy migration),
  strict JSON parsing (duplicate keys rejected), WebAuthn origin/RP/UV/
  signCount verification, Secure+HSTS cookies, external `/app.js` (CSP without
  `'unsafe-inline'` on scripts), pinned elan toolchain downloads with SHA-256
  verification, and a signed-upgrade flow that refuses downgrades and never
  auto-restarts the service.
- Verification gates: axiom allowlist enforced in `build-exe.sh`, a serial
  mutation net (`lean/scripts/mutation-test.py`), and rewritten E2E suites
  speaking the real OAuth/MCP protocols (official MCP SDK client, real
  NodeAgent WebSocket, restart persistence, signed-tombstone cleanup).
  Explicitly not yet wired: the encrypted browser control pipe (terminal
  relays plaintext over TLS through the hosted server) — see `SECURITY.md`.

## [0.20.24] - 2026-12-28

- Allow same-origin HTML form submissions carrying `Sec-Fetch-Site: same-origin`
  with `Origin: null` under `Referrer-Policy: no-referrer`.
- Fix `gofmt` alignment in `pkg/server/server.go` and passkey algorithm constant
  in `pkg/server/security_hardening_test.go`.

## [0.20.23] - 2026-12-28

- Provision a dedicated personal workspace per account during setup and public
  signup, and scope `/api/v1/events` SSE delivery to workspace members.
- Preserve existing `lock.json` on `lock_bootstrap` frames and clear stale local
  lock state only during explicit `rc enroll`.
- Separate single-use passkey step-up tokens from regular browser sessions
  (schema v7) with atomic consumption and bounded session lifetimes.
- Enforce same-origin checks on cookie-authenticated mutations and browser
  control WebSocket upgrades.
- Preserve shared multi-owner workspaces during account deletion, switch login
  options to discoverable passkeys, validate workspace invite roles, consume
  OAuth consent requests before writing MCP grants, require verification codes
  on QR deny, and bound dynamic OAuth client registration.

## [0.20.22] - 2026-12-28

- Reuse an already-authorized browser Ed25519 control key on `/oauth/authorize`
  approval instead of forcing a local WebAuthn passkey prompt.
- Overwrite stale `lock.json` in `BootstrapLock` when re-enrolling a node to a
  different workspace authority.

## [0.20.21] - 2026-12-27

- Align `GO_VERSION` to `1.27.5` across `release-prebuild.yml`,
  `core-components.yml`, and `full-build.yml` so release binaries and
  components build with the same patched Go toolchain as CI.

## [0.20.20] - 2026-12-27

- Fix the `browser-e2e` terminal stylesheet check in
  `scripts/browser-e2e-terminal.ts` to validate xterm's computed CSS reset
  (`position: absolute`, `opacity: 0`, zero padding/border, and cell-bounded
  dimensions) instead of racing xterm.js `_syncTextArea()` for `0x0`.
- Build only the 5 components used by `scripts/browser-e2e.ts` in the CI
  `browser-e2e` job instead of all monorepo components to speed up CI.

## [0.20.19] - 2026-12-27

- Add phone-approved QR sign-in (`/login`) with a pure Go zero-dependency QR
  encoder (`pkg/qr`), matching confirmation code, mandatory fresh passkey
  step-up on the approving phone, and optional opt-in browser terminal control
  grant authorization so Bluetooth-less desktops can sign in without a local
  passkey.
- Add phone-approved QR device enrollment (`rc enroll --qr`) generating Node keys
  locally, showing a terminal QR code and confirmation code, and completing
  enrollment via a fresh Owner passkey step-up without storing any admin session
  or API key on the target machine.
- Upgrade the auth SQLite schema to v6 with single-use `qr_requests` storing
  only SHA-256 poll-secret hashes (no plaintext session or enrollment tokens),
  and fix the missing `7d` session lifetime in `pkg/auth/session.go`.

## [0.20.18] - 2026-12-04

- Advertise both `mcp:observe` and `mcp:terminal` in the MCP/OAuth 401
  `WWW-Authenticate` challenge so clients that echo the challenge scope (such as
  Claude) are offered Terminal on the consent page. Terminal remains opt-in and
  still requires a fresh passkey ceremony and Owner authority.
- Show "No expiry" instead of "Expires Jan 1, 1970" for until-revoked MCP grants.

## [0.20.17] - 2026-11-30

- Replace `StdoutPipe`/`StderrPipe` with `os.Pipe()` in `pkg/kernel/capi/process.go`
  so `command.Wait()` never closes stdout/stderr before readers drain output,
  fixing the `TestComponentHostExecutionRuntime` race.
- Gate the duplicate `macos-runtime` CI job behind `RC_MACOS_RUNTIME_ENABLED`
  and build both `darwin/arm64` and `darwin/amd64` release assets on a single
  `macos-15` runner to cut GitHub macOS queue wait times.

## [0.20.16] - 2026-11-30

- Update the browser E2E post-logout landing check to match the current
  `.or-hero` layout and heading markup so `v0.20.16` publishes cleanly.

## [0.20.15] - 2026-11-30

- Fix `gofmt` formatting in `pkg/server/server.go` and update the browser E2E
  MCP revocation check to match the current `No MCP clients connected` heading
  so `v0.20.15` publishes cleanly through CI.

## [0.20.14] - 2026-11-30

- Register the Windows background service using a Task Scheduler 1.2 XML
  definition bound to the current user's SID so non-administrators can install
  it, paths with spaces are quoted properly, battery operation is permitted,
  the 72-hour execution timeout is removed (`PT0S`), and failures restart
  automatically.
- Detach the console window (`--background` / `FreeConsole`) and hide child
  process console windows (`HideWindow`) when running as a Windows background
  service.
- Fix Windows `rc service start` / `ServiceRestart` to run the scheduled task
  after ending it, and fix `rc service status` to parse localized CSV task
  states with a `node.lock` fallback.

## [0.20.13] - 2026-11-24

- Replace mutable device online booleans with derived `DevicePresence`
  (`connected`, `heartbeat`, `offline`) backed by live `NodeHub` connections or
  a bounded heartbeat expiry.
- Introduce explicit 3-state RC Lock classification (`synced`, `unbootstrapped`,
  `stale`) and separate `deviceAuthorityStatus` from workspace authority so
  synced device pages never display peer warnings and API/UI/agent clients never
  guess lock state from empty hashes.
- Enforce monotonic `ProcessStatus` transitions (`starting -> running -> exited
  | lost`), wire `process_sync` reconciliation on Node reconnect so ghost
  processes transition to `lost` over SSE, and guard browser terminal events
  against reverting terminal states.
- Add contract tests verifying device-page CLI snippets only reference supported
  `rc` subcommands.

## [0.20.12] - 2026-11-24

- Drive Node online/offline presence solely from the live control WebSocket.
  HTTP heartbeats, `/api/v1/node/self`, and enrollment no longer mark a
  disconnected Node permanently online without an active control channel.
- Add write deadlines to server and Node control-channel sends and close the
  socket when keepalive delivery fails. Enforce a Node-side read deadline once
  server keepalives are observed so half-open connections drop cleanly on both
  ends.
- Clear the HTTP server write deadline on `/api/v1/events` SSE streams and send
  periodic keepalive pings so live presence updates do not drop after 90s.
- Show the `RC Lock out of sync` alert on a device page only when that specific
  Node is out of sync, instead of warning on already-synced peers in the same
  workspace.
- Allow `SYNC DEVICE ACCESS` to trigger `lock_bootstrap` for unbootstrapped
  Nodes and settle cleanly when only offline unbootstrapped Nodes remain,
  eliminating the `RC Lock state is unavailable for synchronization.` error.
- Fix device page CLI quick commands to use `rc shell <device>` and
  `rc shell <device> --command "uname -a"` instead of nonexistent `rc ssh` /
  `rc run` syntax, and allow `rc shell` to accept a positional device name or ID
  without requiring local Node enrollment.

## [0.20.11] - 2026-11-19

- Show RC Lock access state wherever an Owner acts on it. A Node that has not
  accepted the current workspace access now produces a warning on its device
  page and on the workspace access page, plus a dot on the workspace in the
  sidebar. The access page carries the `SYNC DEVICE ACCESS` action in its
  header instead of a small text link inside the members section.
- Sync no longer waits for offline Nodes. Offline Nodes apply the stored
  transition when they reconnect; only online Nodes must accept it before the
  sync reports success.
- Deleting a device from the browser now syncs the surviving Nodes from the
  same session, because removing a Node changes the workspace RC Lock.
- MCP refusals name the Node and the fix, instead of
  `MCP grant is not synchronized with this Node`.
- `rc status` prints an `RC Lock` line. `rc doctor` checks the lock with RC and
  fails when the Node is out of sync. The Node logs successful lock applies.
- Keep idle control channels open. Proxies closed idle WebSockets after about two
  minutes, so Nodes reconnected roughly every 125 seconds. The server and Node now
  send keepalive messages every 25 seconds. The server closes a Node that
  announces keepalive support and then sends nothing for 90 seconds.
- Log control-channel connects and closes on the server, with duration and
  close reason. The Node logs the duration of each closed channel.
- Sync waits on the server, not in the browser. `POST .../authority/sync`
  returns after online Nodes acknowledge the new lock, or after 10 seconds, and
  reports the settled state. The browser no longer polls the authority endpoint.
- A sync that a Node does not accept names that Node, and the alert updates
  without a reload. The server logs each sync with the Nodes still pending.

## [0.20.10] - 2026-11-15

- Authenticate the CLI release lookup when `RC_RELEASE_TOKEN` or
  `GITHUB_TOKEN` is set. `rc repair` and `rc upgrade` resolved the release
  document anonymously, so a rate-limited IP failed the command. The token is
  sent only to the release API request, never to asset downloads.

## [0.20.9] - 2026-11-15

- Run interactive sessions on a real PTY. The Node spawned every process with
  pipes and ignored the requested terminal, so a login shell ran
  non-interactively: no prompt, no echo, no line editing, and an apparently
  empty browser terminal. Interactive requests now allocate a pseudo-terminal,
  forward window resizes to it, and pass input through without rewriting it.
  Windows keeps the pipe path, which has no PTY backend here.
- Resolve the login shell by checking that the configured shell exists. A Node
  can inherit `SHELL` from its parent environment pointing at a path that is
  not present in its guest, which failed the whole start with "process could
  not be started".
- Assert in the browser E2E that the shell sees a terminal on stdin, so a
  pipe-backed regression cannot pass again.

## [0.20.8] - 2026-11-15

- Link the terminal stylesheet on the process page. The client entry imports
  `xterm.css`, which the bundler emits as `process-terminal.css`, but the page
  never referenced it. xterm then rendered unstyled: the helper textarea
  covered the viewport and the screen had no size, so a live PTY showed an
  empty box instead of output.
- Replace decorative `·` separators in metadata with spacing. Metadata rows
  now lay out as separate items, and qualifiers read as parentheses.
- Give the control transport indicator the shared status treatment instead of
  inheriting body typography, and report `E2EE WEBSOCKET` when connected.

## [0.20.7] - 2026-11-15

- Replace the WebRTC DataChannel control transport with an authenticated
  WebSocket pipe carrying the existing end-to-end encrypted control frames.
  The server relays ciphertext only and never holds session keys.
- Remove ICE/STUN/TURN negotiation, the `transport-webrtc` component from the
  core profile, and the pion WebRTC dependency. The `transport-webrtc`
  component sources remain for the immutable v0.19.2 legacy bundle only.
- Send control pipe frames as WebSocket text frames. The server relayed them
  as binary, which the browser receives as a Blob and rejects as an invalid
  control frame; the CLI now sends text as well.
- Browser control uses `GET /api/v1/control/pipe/{session}`; the CLI dials the
  same pipe with its signed API key. Node sessions emit `control.frame` over
  the authenticated Node WebSocket.
- Accept a device display name as the third `install.sh` argument (or
  `RC_DEVICE_NAME`) and pass it to `rc enroll --name`. Enrollment previously
  fell back to the OS hostname, so machines enrolled under names such as
  `localhost` or `ferpc`. Generated enrollment commands now include a
  `device-name` placeholder.
- Add `rc device rename <device-id> <name>` over `PATCH /api/v1/devices/:id`.
- Add an Android (Termux) target to the enrollment page. It serves
  `/android-enroll.sh`, which installs a Debian arm64 rootfs under proot and
  enrolls `rc` inside it, because the native kernel links Wasmtime through cgo
  and RC has no Android service manager.
- Pin the runtime image builder to Go 1.26.11 and strip LLVM LTO bitcode
  (`.llvmbc`/`.llvmcmd`) from wasmtime-go's static archive before linking.
  Go 1.26.11+ rejects those sections in linker inputs, which broke image
  builds from 2026-11-09 onward, while 1.26.5 is affected by GO-2026-6859
  and a `crypto/x509` advisory. CI moves to Go 1.27.4, which is patched for
  both, and strips the archive on the jobs that link `cmd/rc`.
- Stop API key creation from failing when a Node is offline. Credential
  creation now defers offline Nodes the same way MCP does; the key was already
  created server-side while the dialog reported a lock sync timeout.

## [0.20.6] - 2026-11-09

- Add a standard MCP Streamable HTTP JSON-RPC surface with `initialize`,
  `server/discover`, `notifications/initialized`, `ping`, `tools/list`, and
  `tools/call` in addition to the legacy tool method aliases.
- Publish exact tool input/output schemas, structured results, ordered
  stdout/stderr chunks, truncation cursors, typed process input/EOF/cancel
  operations, and the narrow image-view visual primitive.
- Require explicit MCP OAuth consent with observe/terminal scopes. Terminal
  consent requires a fresh passkey step-up; access tokens remain short-lived,
  resource-bound, and refresh tokens rotate with scopes preserved.
- Add RFC 7009 token revocation that revokes the access/refresh token family.
- Add passkey-authorized control clients, Owner-signed MCP grants, canonical
  workspace authority snapshots, signed authority transitions, offline delivery,
  Node lock bootstrap/reconciliation, and RC Lock verification for MCP process
  and image tools executed on the selected Node.
- Revalidate durable MCP grants and current workspace membership on every MCP
  request; machine listing is scoped to membership and Terminal operations
  require current Owner access.
- Store browser control identities per account and reject cross-account
  control-client key reuse.
- Add durable OAuth consent requests and schema-1 migration for per-code scopes.
- Add an authenticated MCP connections page with grant revocation and authority sync.

## [0.20.5] - 2026-11-06

- Fix 0.20.2 upgrade compatibility: rc-kernel-* archives now contain an rc-kernel binary, and the release workflow checks their contents.
- Persist accounts, workspaces, devices, and device revocations in the server database; enrolled devices survive restarts.
- Import relay-era and Rust-era databases once at startup; unrecognized databases are refused.
- Return 410 Gone to a Node whose device was removed, so it clears its enrollment.
- Accept passkeys registered by the Rust-era server on sign-in and step-up.

## [0.20.4] - 2026-11-06

- Harden POSIX installer with umask 077 and explicit component directory/file permissions (0700/0600).
- Add platform.ProtectPrivatePath validation to atomic directory operations.
- Fix Windows installer recovery journal $previous variable initialization.

## [0.20.3] - 2026-11-06

- Complete architectural simplification to a unified native Go core with direct
  WebRTC end-to-end encrypted DataChannels.
- Implement native exact argv and login shell execution manager; delete the in-house
  Wasm shell re-implementation and deprecated first-party Wasm crypto/store micro-components.
- Remove container OpenSSH gateway and helper; remote terminals use E2EE WebRTC.
- Standardize on strict Version-2 account-wide MCP grants and delete legacy v1 grant paths.
- Streamline wire framing with binary frame envelopes and wire native execution to MCP.
- Eliminate execution-history database retention in favor of strictly ephemeral in-memory state.

## [0.20.2] - 2026-10-23

- Remove aggregate journal reservations and fixed execution-count quotas that
  rejected new MCP processes after earlier executions completed. Preserve
  rolling per-process output journals, authorization, and duplicate-ID rejection.
- Report bounded, user/grant-scoped startup failure categories instead of a
  generic unavailable-process error. Never retain execution plaintext.
- Accept long opaque MCP OAuth state within the HTTP request budget.
- Update Rustls, Quinn, WebPKI, root certificates, Tokio, and Wasmtime to address the
  newly published dependency security advisories.
- Requires native kernel 0.1.3 and execution-runtime component 0.1.1.

## [0.20.1] - 2026-09-28

- Run the Windows Node through an embedded native windowless supervisor.
- Support `rc logs` and `rc logs --follow` on Windows with bounded, rotating
  local service logs that remain readable across Node restarts.
- Recover failed Windows Nodes automatically and terminate their whole process
  tree on stop or supervisor termination; preserve clean exits without retrying.
- Add native regression coverage for windowless execution, log capture,
  recovery, and process-tree cleanup. Requires native kernel 0.1.2.

## [0.20.0] - 2026-09-28

- Authorize MCP access to current and future account machines with an explicit
  version-2 grant; retain the exact device scope of existing connections.
- Complete MCP consent while devices are offline and durably deliver signed
  RC Lock updates on reconnect, including intermediate acknowledged states.
- Keep Terminal limited to current Owners and require the grant in each Node's
  local lock. Older Nodes request an upgrade for account-wide grants.
- Add the Windows installation directory to PATH and repair legacy Task Scheduler
  ownership, preserving enrollment and limited per-user background execution.
- Document native Windows development dependencies and permission repair.

## [0.19.9] - 2026-09-27

- Register the Windows background service with an explicit current-user logon
  trigger and limited interactive token, without administrator privileges.
- Keep the per-user service running on battery power and remove the default
  three-day Task Scheduler execution limit.
- Apply Windows installer directory permissions without requesting audit ACL
  privileges, including in Windows PowerShell 5.1.
- Fail installation when enrollment or service registration fails instead of
  printing a misleading success message; retain a newly enrolled identity.
- Run Windows installer ACL and service registration checks under an actual
  non-administrator account, plus service/browser conformance in a logged-in session.
- Add platform-specific enrollment commands, the public PowerShell installer
  endpoint, and Windows setup instructions to the website.

## [0.19.8] - 2026-09-27

- Update Rustls to 0.23.45 to fix RUSTSEC-2026-0285.
- Keep Windows process pipes responsive with bounded background I/O, preserving
  separate binary streams, stdin EOF, and backpressure.
- Complete the ConPTY startup handshake without requiring an attached terminal
  and close terminal handles without blocking the execution runtime.
- Drain native process output before reporting exit and let output polling
  proceed while process input is backpressured.
- Fix PowerShell installer GitHub requests, verified asset paths, and atomic
  activation replacement.
- Package Windows binaries with a static C runtime so a separate Visual C++
  runtime installation is unnecessary.
- Preserve the component directory when installing a per-user background service.
- Restore native Windows runtime CI and add a focused Windows validation mode.
- Exercise binary streaming and interactive terminals through the component
  runtime, and smoke test published installers on Linux, macOS, and Windows.
- Update the browser landing-page assertion to match the current MCP messaging.

### Validation

- [Full Linux, macOS, and Windows CI](https://github.com/OhRats-Technologies/rc/actions/runs/36293667602) passed.
- [Published release installer checks](https://github.com/OhRats-Technologies/rc/actions/runs/36294229706) passed installation, reinstallation, repair, and doctor on all three operating systems.
- Native Windows coverage includes per-user service enrollment and restart, passkey authorization, and encrypted browser terminal execution.

## [0.19.7] - 2026-09-13

- Correct MCP cancellation schemas and improve execution error references and shell parser diagnostics.
- Add Linux service log following and live local process inspection.
- Temporarily make Windows runtime CI opt-in while retaining Windows release binaries.

- Grant the execution runtime its declared environment capability so typed
  native login-shell requests can resolve and start the configured shell.
- Validate configured shell executables and report bounded, non-sensitive
  startup failures through encrypted terminal control and lifecycle metadata.
- Make `rc doctor` exercise a real login-shell PTY with replay-safe probe IDs,
  preventing a release from passing while browser and CLI terminals exit 127.
- Repair empty Windows DACLs by restoring protected user access before
  normalizing ownership.
- Handshake Windows execution launch gates before assignment release so a
  helper cannot miss a named event under load.

## [0.19.6] - 2026-08-30

- Make reinstall-with-token safe and idempotent when a default enrollment already exists.
- Show separate full-width commands for new installations and already-installed Nodes.
- Clarify default enrollment ownership and explicit state-directory isolation.

## [0.19.5] - 2026-08-30

- Repair native upgrades as one compatible kernel/core-profile unit and validate
  required execution, scheduler, policy, and transport services before activation.
- Add release upgrader compatibility metadata and actionable bootstrap guidance
  for native profile migrations.
- Make `rc repair` fail when core files parse but required runtime services are
  unavailable.

## [0.19.4] - 2026-08-30

### Added

- Added the normative portable execution-runtime architecture, exact argv and
  typed shell intents, explicit execution lifetimes, and Node-owned output
  journals.
- Added the Bun-derived portable RC Shell, first-party execution-runtime and
  scheduler components, and their versioned WIT contracts.
- Added native Windows process, ConPTY, Job Object, platform-directory, ACL,
  run-lock, per-user service, installer, updater, and release foundations.

### Changed

- Migrated browser, CLI, and MCP execution requests to typed execution modes;
  browser and CLI process traffic remains on encrypted WebRTC DataChannels.
- Added Windows AMD64 release archives containing `rc.exe` and
  `rc-kernel.exe`, with verified PowerShell installation and side-by-side
  activation.

### Fixed

- Statically linked the Windows WebAuthn OpenSSL dependency so native CI and
  release builds do not depend on a machine-global OpenSSL installation.
- Applied the pinned Rust 1.98 formatter to the new kernel and shell sources.

## [0.19.3] - 2026-08-29

### Fixed

- Split release core assets into a current twelve-component profile bundle and
  the exact ten-member compatibility bundle required by the immutable v0.19.2
  updater.
- Made the installer accept the published v0.19.2 legacy bundle when no current
  profile asset exists, while current releases retain profile-lock and digest
  validation.
- Made current native updaters prefer the profile asset and accept the legacy
  format only as an upgrade bridge.

### Validation

- Reproduced the `invalid core bundle members` failure against the real v0.19.2
  GitHub release and verified the updated installer succeeds with its ten
  published components.
- Verified the current kernel validates both the twelve-component profile and
  the ten-component legacy bridge; Node-required process and WebRTC providers
  remain active in the bridge graph.

## [0.19.2] - 2026-08-28

### Changed

- Updated the external Loom coordination state-root documentation and released
  the exact commit deployed by the production control plane.

## [0.19.1] - 2026-08-28

### Changed

- Included the typed device, workspace, event, identity, SSH, WebSocket, and
  streaming HTTP component foundations merged with the Node policy migration.
- Stabilized the finite HTTP stream runtime smoke used by release validation.

## [0.19.0] - 2026-08-28

### Changed

- Moved Node command/access/PTY/signal/resource policy into the independently
  versioned `process-policy` WebAssembly component.
- Moved WebRTC ICE filtering, direct/STUN/TURN attempt sequencing, timeouts, and
  route classification into the independently versioned `transport-webrtc`
  component. Browser and CLI control execute the Node-signed attempt plan.
- Made the component kernel the only Node startup path and fail closed when a
  required policy component is missing or unhealthy.

### Validation

- Added component contract coverage, live transport-policy replacement, failed
  replacement rollback, and affected-build tests alongside the existing
  process, direct WebRTC, browser, CLI, MCP, service, and container suites.

## [0.18.3] - 2026-08-28

### Fixed

- Split browser control ICE into three deterministic stages: host-only LAN WebRTC, STUN-assisted direct WebRTC, then TURN relay only if both direct stages fail.
- Kept the Node ICE agent flexible during TURN fallback. The browser alone is relay-only on the fallback attempt, restoring the working Cloudflare TURN path while still guaranteeing that the selected browser route traverses TURN.
- Reduced the first direct ICE checklist to local host candidates only. This avoids burying the viable LAN pair under the Mac Node's many physical, bridge, tunnel, IPv4, IPv6, and server-reflexive candidates.
- Reduced ICE-gathering waits for the staged attempts so a blocked STUN server does not delay the LAN path or TURN fallback unnecessarily.

### Validation

- Reproduced the failure in the real authenticated Chrome terminal using a persistent CDP connection, then proved the same Chrome mDNS host candidate connects directly to a local `webrtc-rs` peer over UDP.
- Added browser tests for host-only, STUN-only, and TURN-relay configurations and exercised the full virtual-passkey browser topology over a direct non-TURN candidate pair.

## [0.18.2] - 2026-08-28

### Fixed

- Made direct and relay WebRTC attempts explicit end-to-end. The browser now tells the control plane which ICE mode it is attempting; direct signaling strips TURN URLs before the offer reaches the Node, while relay fallback marks the Node ICE agent relay-only.
- Prevented a direct browser attempt from receiving a Node answer polluted with TURN candidates. This keeps the first ICE checklist small and ensures TURN cannot participate until the direct DataChannel attempt has actually failed.

### Validation

- Added server coverage for TURN filtering and Node coverage for relay-only ICE policy selection.
- Retained browser tests that require the first attempt to exclude TURN and the fallback attempt to use relay-only policy.

## [0.18.1] - 2026-08-28

### Changed

- Running `rc` without a command now prints the complete top-level help instead of a short banner. Native, kernel, and active WebAssembly component commands are grouped by account, remote control, Node, OpenSSH, components, diagnostics, platform, kernel, and extension surfaces.
- Added top-level `rc help COMPONENT_COMMAND` dispatch so dynamically registered component commands have the same discoverable help flow as native commands.

### Fixed

- Made the first browser WebRTC attempt genuinely direct by excluding TURN URLs while retaining host and STUN candidates. TURN is now used only by a relay-only second attempt after direct WebRTC fails, rather than being allowed to win the first ICE race.
- Read the browser-selected ICE candidate pair from transport statistics before falling back to nominated-pair discovery, so the terminal reports the actual direct or relayed route.

### Validation

- Added browser coverage that advertises an unreachable TURN server and requires encrypted terminal control to succeed over a non-relay candidate pair.
- Exercised the same direct-first flow from a secure HTTPS origin with a virtual passkey, separately enrolled Node, RC Lock synchronization, and a non-relay UDP DataChannel.

## [0.18.0] - 2026-08-28

### Added

- Added the first dogfoodable WebAssembly component runtime: the native RC release installs `rc-kernel` plus package-manager, local/HTTP/GitHub/OCI source, and diagnostics components. The existing Node remains native while its product domains move behind WIT.
- Added component-provided `rc add`, `remove`, `install`, `list`, `outdated`, `update`, `doctor`, `logs`, and `report` commands. Unknown top-level commands are dispatched to active Wasm components without adding them to the native CLI parser.
- Added a portable core-component release bundle and independent native-kernel release assets so Wasm is built once rather than once per operating system.
- Added `process_input`, completing the focused MCP process harness: discover machines, start a process, read incremental output, write exact stdin/EOF, and cancel it.
- Added signed RC Lock device directories, realm-scoped peer identities, signed topology and service advertisements, replay-protected opaque envelopes, content-addressed state digests, and deterministic transitive route calculation to the inactive mesh substrate.
- Added signed, versioned peer capability announcements and deterministic bilateral negotiation of the highest compatible version and shared feature set. Capability claims describe available behavior but never grant execution authority.
- Added a SQLite schema v1-to-v2 migration that records the execution-retention policy and reconciles process rows that could not survive a server restart.

### Changed

- `rc update` now updates managed Wasm components. `rc upgrade` updates the native RC platform and refreshes its core component bundle while preserving locally managed component overrides.
- New installs bootstrap the component runtime automatically after installing the native `rc` binary.
- Replaced MCP's ambiguous `timeoutSeconds` and byte `offset` descriptors with `waitSeconds` and an absolute `cursor`; the old argument names remain accepted for rolling compatibility but are no longer advertised.
- Changed MCP process output to ordered `stdout`/`stderr` chunks with `nextCursor`, `outputPending`, and `truncatedBeforeCursor`. The server keeps a rolling 256 KiB of the newest output and returns at most 64 KiB per status call instead of freezing once the first buffer fills.
- Removed arbitrary `minLength`/`maxLength` constraints from MCP string schemas. RC now enforces the real 2 MiB JSON-RPC request limit, 1 MiB Node control-message limit, and 128 KiB decoded stdin chunk limit at their transport boundaries.
- Kept live MCP process state until exit, loss, or explicit cancellation. Capacity exhaustion rejects a new process instead of silently evicting an active one.
- Made hosted SSH/MCP process ownership derive from the process manager's relay identity and terminate hosted processes when their Node transport disappears.
- Distributed pinned Node Ed25519 and X25519 public keys through Owner-authorized RC Lock snapshots. Existing pre-mesh locks bootstrap only the local identity until a current signed device directory is accepted.

### Security

- Kept all MCP command, stdin, stdout, and stderr plaintext memory-only and grant-bound; `process_input` and `process_cancel` re-check the originating grant, current process state, and current Owner role before reaching a Node.
- Bound mesh replay identifiers to their source peer, filtered topology edges to trusted realm peers, and rejected duplicate/self neighbor advertisements.

### Compatibility

- The production browser/CLI control path remains direct/TURN WebRTC. RC 0.18 ships the reviewed authority, topology, and lifecycle substrate but does not yet enable peer listeners, automatic discovery, root tunnelling, offline enrollment forwarding, or artifact caching.

## [0.17.2] - 2026-08-28

### Fixed

- Restored the exact pre-rewrite landing page and structured documentation render output instead of approximating their HTML, navigation, copy, footer, catalog, or article layout.
- Made browser WebRTC retries prefer TURN relay candidates when TURN is available, retained direct/STUN fallback when it is not, and gave the DataChannel enough time to open on slower networks.
- Versioned every RC-owned JavaScript and stylesheet URL with a new browser revision so an already-open browser cannot reuse a still-fresh entry bundle from the previous deployment after navigation.
- Added a persistent-Chrome end-to-end test that creates a virtual passkey, enrolls a real RC Node, executes a command over the encrypted browser WebRTC DataChannel, validates output, logs out, and checks the signed-out landing and docs.

## [0.17.1] - 2026-08-28

### Fixed

- Restored the indexed public landing page at signed-out `/` while keeping `/login` as the explicit passkey sign-in route.
- Accepted browser same-origin fetch metadata for form submissions that intentionally omit `Origin` and `Referer`, so sign-out revokes the session and clears its cookie instead of returning `invalid request origin`.
- Kept usable WebRTC offers when ICE gathering reaches its deadline with candidates already present, increased the gathering window, and rejected only candidate-free offers across browser, CLI, Node, and server peers.

### Validation

- Exercised a disposable production-equivalent topology with a real headless Chrome virtual passkey, a separately enrolled RC Node, a direct browser WebRTC DataChannel, terminal command/output round-trip, session revocation, landing-page return, and signed-out route protection.

## [0.17.0] - 2026-08-27

### Added

- Added `rc-context`, a typed runtime context with service leases, reverse-order synchronous/asynchronous effect cleanup, dependency-driven component activation, realm inheritance/isolation, and rollback-safe component replacement.
- Added `rc-mesh`, the realm-isolated mesh substrate for bounded opaque envelopes, cost-ordered route-provider failover, coordinator-role policy, revocation-freshness leases, and transport-independent encrypted frames.
- Decoupled CLI control encryption from WebRTC through `EncryptedFrameTransport`; WebRTC remains the only active browser/CLI transport while authenticated QUIC routing is developed behind the same authority boundary.
- Added exact MCP output schemas and the grant-bound `process_cancel` tool for INT, TERM, or KILL requests against active MCP processes.
- Added deterministic RS256 WebAuthn assertion coverage alongside the existing real-authenticator ES256 tests.

### Changed

- Disabled durable execution history by default. RC retains process rows only while they are needed for authorization, at-most-once execution, and reconnect reconciliation, then removes them after broadcasting the live final event.
- Kept final process metadata in a bounded five-minute in-memory cache so API/detail clients can observe completion without creating durable history.
- Made process and presence events live-only by default. `RC_EXECUTION_HISTORY=metadata` explicitly enables bounded lifecycle metadata retention; command text and process streams are never persisted.
- Reworked Node connection cleanup around owned effect scopes so secure sinks and control sessions unwind in reverse acquisition order.
- Replaced Node-side OpenSSL/WebAuthn verification with ring-based ES256 and RS256 verification, removed release-only vendored OpenSSL, and reduced duplicate or unused HTTP/runtime dependencies.

### Fixed

- Completed and reconciled hosted SSH/MCP process rows on exit or disconnect instead of leaving stale active metadata.
- Removed completed rows from the default device process list while preserving live terminal completion state and avoiding post-exit resync errors.
- Rechecked current Owner authority before MCP execution or cancellation and kept execution-capable grants out of RC Lock after demotion.

## [0.16.2] - 2026-08-27

### Fixed

- Made macOS service restart verification fail explicitly when a separately running `rc run` process keeps the singleton lock, instead of reporting a successful update while launchd repeatedly exits.
- Suppressed noisy `launchctl print` errors while probing whether the per-user service is already loaded.

### Changed

- Cross-build the Intel macOS release archive on the standard Apple Silicon `macos-15` runner, eliminating the dedicated Intel runner bottleneck while preserving the exact `x86_64-apple-darwin` artifact.
- Build vendored OpenSSL only for release archives; normal development and CI builds use the platform OpenSSL, removing most of the cold workspace-check cost while keeping shipped binaries self-contained.

## [0.16.1] - 2026-08-27

### Fixed

- Added `curl` to the production runtime image so Coolify's configured HTTP health check can mark the Rust server healthy instead of rolling back to the v0.15 container.
- Added a CI runtime-image assertion for `curl` so the production health-check dependency cannot regress silently.
- Refreshed the lockfile from yanked `chacha20` 0.10.1 to 0.10.2 so RustSec audit remains clean.
- Fixed first-instance setup authorization so the hashed setup cookie is accepted instead of being hashed a second time and rejected.
- Redirected `/login` to first-instance setup when no user exists and replaced the terse `409 no passkeys registered` response with an actionable authentication error for direct API callers.
- Imported Node Ed25519 identities as raw base64url keys in the browser, preventing intermittent terminal handshake `atob` failures.
- Kept terminal client and transport errors visible across live resyncs with an explicit dismiss action.
- Added the standard copy affordance to one-time device enrollment commands.

## [0.16.0] - 2026-08-27

### Breaking

- Replaced the Bun/TypeScript server and Go agent with a Rust server, Node runtime, and unified `rc` executable.
- Introduced the versioned `rc-v2.sqlite3` schema. v0.15 `rc.db`, passkeys, authority records, and agent state are not imported; operators must perform fresh setup and re-enroll Nodes.
- Removed the hosted browser/CLI WebSocket control fallback. Human terminal control is WebRTC-only.

### Added

- Passkey setup, login, registration, step-up, account lifecycle, workspace roles, invites, device enrollment, revocation, process metadata, and activity in the Rust server.
- Direct encrypted WebRTC control for browser and CLI clients, including process lifecycle reconciliation and RC Lock authority.
- Signed Node HTTP, proof-of-possession API/CLI clients, replay protection, scoped authority grants, and deterministic crypto fixtures.
- OpenSSH compatibility through `rc ssh-proxy`, registered SSH keys, and an isolated container SSH gateway.
- MCP OAuth 2.0 authorization code flow with PKCE, scoped grants, revocation, and bounded command tools.
- Verified self-install/update archives for macOS and Linux on arm64 and amd64.
- launchd and systemd user-service integration.
- Strict Rust/TypeScript CI, production-image validation, and operator/developer/security/release runbooks.

### Fixed

- Preserved remote CLI argument boundaries with safe shell quoting.
- Persisted the originating server URL in self-hosted enrollment commands.
- Rejected legacy/unversioned databases with an actionable error instead of partially opening them.
- Enforced private data-directory and SQLite file permissions, including the v0.16 container database name.
- Rejected invalid passkey origins before creating a database and explained the DNS/localhost requirement.
- Replaced poisonable runtime mutexes and removed panic-prone serialization and process-pipe assumptions.
- Hardened SSH key parsing, relay framing, process failure persistence, and helper EOF handling.
- Pinned the container user to UID/GID 10001 and added boot/restart health, permission, and host-key persistence checks.
- Made unified CLI/Node release artifacts self-contained by statically vendoring the OpenSSL dependency required by upstream WebAuthn COSE verification; HTTP remains Rustls-only.
- Added semantic main landmarks across authentication, setup, CLI authorization, OAuth consent, and error pages; improved responsive smoke coverage, documentation routing, and singular access labels.
