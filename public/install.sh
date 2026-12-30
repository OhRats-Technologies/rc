#!/bin/sh
# RC installer (Lean binary releases): downloads the single `rc`
# executable for this OS/arch from the latest GitHub release, verifies
# it against the release SHA256SUMS, and installs it to BIN_DIR.
# Server mode is the same binary: `rc serve [PORT]`.
set -eu
umask 077

HOME_DIR="${HOME:-}"
test -n "$HOME_DIR" || { echo "HOME is required" >&2; exit 1; }
BIN_DIR="${RC_INSTALL_BIN_DIR:-$HOME_DIR/.local/bin}"
API="${RC_RELEASE_API:-https://api.github.com/repos/OhRats-Technologies/rc/releases/latest}"

OS=$(uname -s | tr '[:upper:]' '[:lower:]')
ARCH=$(uname -m)
case "$ARCH" in
  x86_64|amd64) ARCH=amd64 ;;
  arm64|aarch64) ARCH=arm64 ;;
  *) echo "unsupported architecture: $ARCH" >&2; exit 1 ;;
esac
case "$OS" in
  linux|darwin) ;;
  *) echo "unsupported operating system: $OS" >&2; exit 1 ;;
esac
ASSET="rc-${OS}-${ARCH}.tar.gz"

TMPDIR_PATH=$(mktemp -d "${TMPDIR:-/tmp}/rc-install.XXXXXX")
trap 'rm -rf "$TMPDIR_PATH"' EXIT HUP INT TERM

download() {
  url=$1; out=$2
  case "$url" in
    https://*) ;;
    *) echo "refusing non-https download: $url" >&2; exit 1 ;;
  esac
  curl -fsSL -o "$out" "$url"
}

download "$API" "$TMPDIR_PATH/release.json"
asset_url=$(grep -o "\"browser_download_url\": \"[^\"]*${ASSET}\"" "$TMPDIR_PATH/release.json" | head -1 | sed 's/.*: "//; s/"$//')
sums_url=$(grep -o "\"browser_download_url\": \"[^\"]*SHA256SUMS\"" "$TMPDIR_PATH/release.json" | head -1 | sed 's/.*: "//; s/"$//')
test -n "$asset_url" || { echo "release asset $ASSET not found" >&2; exit 1; }
test -n "$sums_url" || { echo "release SHA256SUMS not found" >&2; exit 1; }

download "$asset_url" "$TMPDIR_PATH/$ASSET"
download "$sums_url" "$TMPDIR_PATH/SHA256SUMS"
expected=$(awk -v a="$ASSET" '$2 == a {print $1}' "$TMPDIR_PATH/SHA256SUMS")
test -n "$expected" || { echo "no checksum entry for $ASSET" >&2; exit 1; }
if command -v sha256sum >/dev/null 2>&1; then
  actual=$(sha256sum "$TMPDIR_PATH/$ASSET" | awk '{print $1}')
else
  actual=$(shasum -a 256 "$TMPDIR_PATH/$ASSET" | awk '{print $1}')
fi
[ "$expected" = "$actual" ] || { echo "checksum mismatch for $ASSET" >&2; exit 1; }

mkdir -p "$BIN_DIR"
if [ -x "$BIN_DIR/rc" ]; then
  cp "$BIN_DIR/rc" "$BIN_DIR/rc.bak"
fi
tar -xzf "$TMPDIR_PATH/$ASSET" -C "$TMPDIR_PATH"
test -f "$TMPDIR_PATH/rc" || { echo "archive does not contain rc binary" >&2; exit 1; }
install -m 0755 "$TMPDIR_PATH/rc" "$BIN_DIR/rc.tmp.$$"
rm -f "$BIN_DIR/rc"
mv -f "$BIN_DIR/rc.tmp.$$" "$BIN_DIR/rc"

"$BIN_DIR/rc" version >/dev/null || { echo "installed binary failed self-test" >&2; exit 1; }
echo "installed $BIN_DIR/rc ($("$BIN_DIR/rc" version))"
echo "tui:     rc"
echo "server:  rc serve 8080"
echo "upgrade: rc upgrade"
