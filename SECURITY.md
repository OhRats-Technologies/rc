# Security

## Reporting a vulnerability

Do not publish exploit details, credentials, private keys, terminal output, or customer data in a public issue. Use GitHub private vulnerability reporting when available, or contact the repository owners through an established private channel. Include the affected version, surface, prerequisites, impact, and a minimal reproduction that uses disposable credentials and machines.

Preserve relevant logs and artifacts, but redact setup tokens, enrollment tokens, browser cookies, API secrets, CLI/Node state, OAuth codes, command content, and process output.

## Supported versions

Only the newest published release is supported. Security fixes move forward to a new immutable tag; published tags are not rewritten.

## Security model (Lean runtime, v0.25.0)

- Human accounts use passkeys only. Every HTTP WebAuthn ceremony requires
  `clientDataJSON` type/origin/challenge binding, RP-ID hash, UP+UV flags, and
  authenticator signCount clone checks. Registration additionally binds the
  presented credential ID to the attested credential ID and rejects duplicates.
- Sessions store only SHA-256 token hashes. Session tokens, user IDs, workspace
  IDs, OAuth access/refresh tokens, family IDs, and codes are independent CSPRNG
  draws — no credential is derived from another identifier.
- Every route is gated before handling by an exhaustive authorization table
  (`Rc.ServerPolicy`): public vs authenticated principal vs human session vs
  fresh passkey step-up vs execute vs Node PoP vs MCP Bearer. API keys can never
  satisfy human-session or step-up requirements.
- CLI/API Ed25519 PoP signatures cover exact method, path/query, timestamp,
  nonce, and body hash, with an expiry-bounded nonce registry — replays are
  rejected. The same construction authenticates Node heartbeat/connect.
- MCP is standard Streamable HTTP + OAuth 2.1 (PKCE S256, dynamic registration,
  RFC 9728/8414 discovery, form-encoded token endpoint, rotating refresh tokens
  with reuse revocation and an absolute grant-lifetime cap). Terminal grants are
  Owner-signed, passkey-consented, and verified again on the Node against its
  local RC Lock snapshot (owner role, control key, grant hash, scope, expiry)
  before any process starts. There is no server-local execution path.
- Browser terminal opens require a fresh passkey step-up, an operator-or-owner
  workspace role, and a browser-signed control grant verified against the
  workspace RC Lock chain; the Node re-verifies that grant locally before
  spawning a PTY. Terminal bytes then relay between browser and Node through
  the server over TLS — the hosted relay sees terminal plaintext (see below).
- HTTP API/CLI exact-argv exec requires a stepped-up session (or an
  operator-capable API key), operator workspace role, and a frame signed by the
  enrollment-pinned server identity key, verified on the Node before spawning.
- Node enrollment pins the server Ed25519 key at enrollment time (never
  overwritten). Lock syncs are accepted only with that key's signature, and a
  410 revocation removes the uplink only with a signed tombstone.
- Device deletion records a revocation tombstone before removing the device row.
- Public signup is off by default (`RC_PUBLIC_SIGNUP=1` enables it) and, when a
  Turnstile secret is configured, signup requires a verified Turnstile proof.
  First-instance setup is fail-closed unless `RC_SETUP_TOKEN` matches or the
  deployment explicitly sets `RC_ALLOW_OPEN_SETUP=1`.
- Cookies are `HttpOnly; SameSite=Lax` (plus `Secure` on HTTPS origins).
  Security headers include CSP (`script-src 'self'` — no `'unsafe-inline'`),
  frame denial, MIME-sniffing denial, no-referrer, restrictive permissions
  policy, and HSTS. Private responses default to `Cache-Control: no-store`.
- Server state (`/data/rc-state.json`, `/data/server-identity.json`) is written
  atomically with mode `0600` via exclusive-create temp files, and corrupt
  state fails server startup loudly instead of resetting to setup.

## Proven vs not proven / not wired

Lean theorems cover the pure core: credential independence helpers, ceremony
soundness (assertion verification, signCount), OAuth code/refresh guards,
one-shot codes, grant-lifetime caps, revocation denial, RC Lock transition
validity, replay rejection, and per-route authorization gates. The axiom gate
(`lean/scripts/check-axioms.sh`) fails the build on any axiom outside the
allowlist in `Rc.FFI`, and `lean/scripts/mutation-test.py` verifies the proofs
catch deliberately broken rules.

Explicitly **not** proven or **not yet wired** — do not rely on these yet:

- The encrypted browser/CLI control pipe (`Rc.Control` X25519/HKDF/AES-GCM
  primitives) is **not wired** to any transport; `/api/v1/control/pipe/*`
  returns 404. Browser terminal plaintext therefore transits hosted RC memory
  (over TLS) exactly like MCP/SSH-style relays. Treat hosted terminal/MCP
  command and output text as server-visible; it is never persisted to disk.
- API/CLI exec trusts the enrollment-pinned server endpoint signature in
  addition to server-side session checks; only MCP exec carries an independent
  Owner-signed grant the Node verifies without trusting the server.
- Initial RC Lock snapshots are created at MCP consent from server-side
  workspace state and delivered under the pinned server signature; a Node
  enrolling against a malicious endpoint can pin that endpoint's key. Pin via
  the browser enrollment flow from a trusted origin.
- `rc upgrade` verifies SHA-256 checksums downloaded from the same GitHub
  release origin as the binary; there is no offline release-signing key yet.
- There is no per-IP rate limiter; protections are bounded request reads,
  bounded journals/rings, and authentication gates. Put additional limits in
  your reverse proxy if exposed to hostile traffic.
- No SSH gateway is implemented in the Lean binary.

## Secrets and local state

The server data directory uses owner-only permissions. The server identity seed
(`/data/server-identity.json`) is a high-value secret: anyone holding it can
sign lock syncs, tombstones, and API exec frames for every enrolled Node.
Client state lives in `~/.config/rc/` (`enrollment.json` including the Node
Ed25519 private seed, per-device `lock-<deviceId>.json`, and CLI
`session.json`), all written `0600`. Never sync them through consumer cloud
storage, paste them into support channels, or include them in diagnostics.

API secrets are shown once. The `rcsk_...` value contains a private key; rotate it immediately if copied to an untrusted machine or log. A server backup contains passkey and authorization records and the server identity seed, but not Node private identity keys.

## Deployment requirements

- Use HTTPS for every non-localhost deployment and keep the public URL stable
  (`RC_PUBLIC_URL` / `COOLIFY_URL`). When an HTTPS public URL is configured it
  always wins over `Host`/`X-Forwarded-Proto` headers for generated links.
- Generate a high-entropy `RC_SETUP_TOKEN`; avoid retaining it in shell history.
  Leave `RC_ALLOW_OPEN_SETUP` unset in production.
- Set `RC_TURNSTILE_SECRET_KEY` and `RC_TURNSTILE_SITE_KEY` before enabling
  public signup.
- Restrict access to the data volume and container environment.
- Keep host time synchronized because signed requests have a bounded
  acceptance window (`RC_CLOCK_SKEW_MS`, default 60 s).
- Keep tested backups and verify restores in isolation (restores must include
  `server-identity.json` or Nodes must re-enroll).
- Monitor failed authentication, replay conflicts, and unexpected restarts.
- Revoke credentials and device records before forensic re-enrollment after compromise.

## Cryptographic changes

Changes to domains, canonical request payloads, grants, key derivation, nonces, counters, or serialization require deterministic fixtures, positive/negative cross-component tests, and replay tests. Never reuse a key/nonce pair or silently downgrade to plaintext or a hosted fallback.

CI builds the Lean core behind the axiom gate and runs the full user-journey
and Node E2E suites (official MCP SDK client, real NodeAgent WebSocket, restart
persistence, signed-tombstone cleanup). Keep `bun.lock` committed; the MCP SDK
devDependency is pinned by the lockfile.
