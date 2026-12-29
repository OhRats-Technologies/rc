<p align="center">
  <a href="https://rc.ohrats.party">
    <img src="assets/header.svg" alt="RC" width="100%" />
  </a>
</p>

[![release](https://img.shields.io/github/v/release/OhRats-Technologies/rc?sort=semver&logo=github)](https://github.com/OhRats-Technologies/rc/releases/latest)
[![CI](https://img.shields.io/github/actions/workflow/status/OhRats-Technologies/rc/ci.yml?branch=main&label=CI&logo=github)](https://github.com/OhRats-Technologies/rc/actions/workflows/ci.yml)
[![license](https://img.shields.io/badge/license-AGPL--3.0-green.svg)](LICENSE)
[![website](https://img.shields.io/badge/website-rc.ohrats.party-purple.svg)](https://rc.ohrats.party)
[![support](https://img.shields.io/badge/sponsor-Open%20Collective-blue.svg)](https://opencollective.com/ohrats)

Secure remote control for macOS, Linux, and Windows through the browser, CLI,
API, and MCP. OpenSSH compatibility is advertised only where the target Node
supports it.

## Install

```sh
curl -fsSL https://rc.ohrats.party/install.sh | sh
```

The single `rc` binary is built from the proven Lean core in `lean/`
(server mode included):

```sh
rc version
rc run dev -- uname -a   # local exec path (gated spawn wiring in progress)
rc serve [PORT]          # HTTP server (same binary)
```

Build from source (Lean 4.36 via elan, see `lean/lean-toolchain`):

```sh
bun install --frozen-lockfile && bun run build   # web client + rc binary
sh lean/scripts/smoke.sh                          # version/exec/serve smoke
```

Licensed under the [GNU AGPL v3](LICENSE).
