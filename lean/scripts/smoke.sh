#!/bin/sh
# End-to-end smoke for the Lean `rc` binary: version, execRun spawn
# path, serve health/status. Usage: smoke.sh [path-to-rc] [port]
set -eu

script_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
repo_root=$(CDPATH='' cd -- "$script_dir/../.." && pwd)
bin="${1:-$repo_root/lean/.lake/build/bin/rc}"
port="${2:-18099}"

"$bin" version | grep -q "rc-lean"
"$bin" run local -- /bin/echo smoke-ok | grep -q smoke-ok
"$bin" frobnicate 2>/dev/null && { echo "smoke: unknown command must fail" >&2; exit 1; } || true

"$bin" serve "$port" >/tmp/rc-smoke-server.log 2>&1 &
srv_pid=$!
trap 'kill "$srv_pid" 2>/dev/null || true' EXIT INT TERM
sleep 2
curl -fsS "http://127.0.0.1:$port/healthz" | grep -q ok
curl -fsS "http://127.0.0.1:$port/api/v1/status" | grep -q '"version"'
code=$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$port/nope")
[ "$code" = 404 ]
kill "$srv_pid" 2>/dev/null || true
trap - EXIT INT TERM
echo "smoke: ok"
