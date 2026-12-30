#!/bin/sh
# Enroll an Android device in RC through Termux and proot.
#
# The native RC kernel links Wasmtime through cgo and RC has no Android
# service manager, so rc runs as a Linux/arm64 binary inside a Debian rootfs
# under Termux proot. Run this from Termux:
#
#   sh -c "$(curl -fsSL <server>/android-enroll.sh)" -- <token> <server> <name>
#
# Requires Termux with proot. Idempotent: reuses an existing rootfs and skips
# enrollment when a device identity already exists.
set -eu
umask 077

TOKEN="${1:-${RC_ENROLL_TOKEN:-}}"
SERVER="${2:-${RC_URL:-}}"
NAME="${3:-${RC_DEVICE_NAME:-}}"
[ -n "$TOKEN" ] || { echo "enrollment token required" >&2; exit 1; }
[ -n "$SERVER" ] || { echo "server URL required" >&2; exit 1; }

PREFIX="${PREFIX:-/data/data/com.termux/files/usr}"
ROOTFS="${RC_ANDROID_ROOTFS:-$HOME/debian}"
ARCH=$(uname -m)
case "$ARCH" in
  aarch64|arm64) RC_ARCH=arm64 ;;
  x86_64|amd64) RC_ARCH=amd64 ;;
  *) echo "unsupported architecture: $ARCH" >&2; exit 1 ;;
esac

say() { printf '%s\n' "$*" >&2; }

command -v proot >/dev/null 2>&1 || {
  say "proot is required: pkg install proot"
  exit 1
}

# proot needs the glibc loader shim; without it every guest execve fails ENOENT
# because Android has no /lib/ld-linux-* at the guest path.
LOADER="$PREFIX/libexec/proot/loader"
[ -f "$LOADER" ] || { say "missing proot loader: $LOADER" >&2; exit 1; }

PROOT_ARGS="-r $ROOTFS -b /dev -b /proc -b /sys -b /sdcard -w /root"

if [ ! -x "$ROOTFS/bin/sh" ]; then
  if command -v proot-distro >/dev/null 2>&1; then
    say "installing Debian $RC_ARCH with proot-distro"
    proot-distro install debian >&2
    ROOTFS="${RC_ANDROID_ROOTFS:-$PREFIX/var/lib/proot-distro/installed-rootfs/debian}"
    PROOT_ARGS="-r $ROOTFS -b /dev -b /proc -b /sys -b /sdcard -w /root"
  else
    say "unpacking Debian $RC_ARCH rootfs into $ROOTFS"
    mkdir -p "$ROOTFS"
    ROOTFS_URL="${RC_ANDROID_ROOTFS_URL:-}"
    [ -n "$ROOTFS_URL" ] || {
      say "no rootfs found and no RC_ANDROID_ROOTFS_URL set."
      say "Either install proot-distro (pkg install proot-distro) or point"
      say "RC_ANDROID_ROOTFS_URL at a Debian $RC_ARCH rootfs tarball."
      exit 1
    }
    if [ -n "${RC_ANDROID_ROOTFS_SHA256:-}" ]; then
      ROOTFS_TAR=$(mktemp "${TMPDIR:-$PREFIX/tmp}/rc-rootfs.XXXXXX")
      trap 'rm -f "$ROOTFS_TAR"' EXIT HUP INT TERM
      curl -fsSL -o "$ROOTFS_TAR" "$ROOTFS_URL" || { say "could not fetch $ROOTFS_URL"; exit 1; }
      if command -v sha256sum >/dev/null 2>&1; then ACTUAL_SHA=$(sha256sum "$ROOTFS_TAR" | awk '{print $1}');
      else ACTUAL_SHA=$(shasum -a 256 "$ROOTFS_TAR" | awk '{print $1}'); fi
      [ "$ACTUAL_SHA" = "$RC_ANDROID_ROOTFS_SHA256" ] || { say "rootfs checksum mismatch (expected $RC_ANDROID_ROOTFS_SHA256, got $ACTUAL_SHA)"; exit 1; }
      tar -xzf "$ROOTFS_TAR" -C "$ROOTFS" || { say "could not unpack rootfs"; exit 1; }
      rm -f "$ROOTFS_TAR"; trap - EXIT HUP INT TERM
    else
      curl -fsSL "$ROOTFS_URL" | tar -xz -C "$ROOTFS" || {
        say "could not fetch $ROOTFS_URL (set RC_ANDROID_ROOTFS_SHA256 to verify)"
        exit 1
      }
    fi
  fi
fi

# guest runs a command inside the rootfs. Defined after rootfs resolution so
# PROOT_ARGS reflects a rootfs installed by proot-distro above.
guest() { PROOT_LOADER="$LOADER" HOME=/root proot $PROOT_ARGS "$@"; }

# A slim rootfs ships no CA bundle, so TLS to the RC server fails.
if [ ! -s "$ROOTFS/etc/ssl/certs/ca-certificates.crt" ]; then
  mkdir -p "$ROOTFS/etc/ssl/certs"
  for bundle in "$PREFIX/etc/tls/cert.pem" /system/etc/security/cacerts/*; do
    [ -f "$bundle" ] || continue
    cat "$bundle" >> "$ROOTFS/etc/ssl/certs/ca-certificates.crt" 2>/dev/null || true
  done
fi

# Always refresh the rc binary to the latest checksum-verified release.
if true; then
  # Resolve the latest release once so archive and SHA256SUMS share the same tag.
  LATEST_URL=$(curl -fsSL -o /dev/null -w '%{url_effective}' \
    https://github.com/OhRats-Technologies/rc/releases/latest) || {
    say "could not resolve latest RC release"
    exit 1
  }
  case "$LATEST_URL" in
    https://github.com/OhRats-Technologies/rc/releases/tag/*) ;;
    *) say "unexpected release URL: $LATEST_URL"; exit 1 ;;
  esac
  TAG=${LATEST_URL##*/}
  case "$TAG" in
    v*.*.*) ;;
    *) say "invalid release tag: $TAG"; exit 1 ;;
  esac
  case "$TAG" in
    *[!0123456789v.]*) say "unsafe release tag: $TAG"; exit 1 ;;
  esac
  REL_BASE="https://github.com/OhRats-Technologies/rc/releases/download/$TAG"
  ARCHIVE_ASSET="rc-linux-$RC_ARCH.tar.gz"
  RAW_ASSET="rc-linux-$RC_ARCH"
  TMP_DL=$(mktemp -d "${TMPDIR:-$PREFIX/tmp}/rc-android-dl.XXXXXX")
  trap 'rm -rf "$TMP_DL"' EXIT HUP INT TERM

  sha256_file() {
    if command -v sha256sum >/dev/null 2>&1; then
      sha256sum "$1" | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
      shasum -a 256 "$1" | awk '{print $1}'
    else
      say "sha256sum or shasum is required to verify downloads"
      exit 1
    fi
  }

  checksum_for() {
    awk -v a="$1" '{
      name = $2
      if (substr(name, 1, 1) == "*") name = substr(name, 2)
      if (name == a) print $1
    }' "$2" | head -1 | tr '[:upper:]' '[:lower:]'
  }

  verify_entry() {
    file=$1
    asset=$2
    [ -f "$file" ] || { say "missing downloaded file for $asset"; exit 1; }
    expected=$(checksum_for "$asset" "$TMP_DL/SHA256SUMS")
    case "$expected" in
      *[!0-9a-f]*|"") say "missing or invalid SHA256SUMS entry for $asset"; exit 1 ;;
    esac
    [ "${#expected}" -eq 64 ] || { say "bad checksum length for $asset"; exit 1; }
    actual=$(sha256_file "$file")
    [ "$expected" = "$actual" ] || {
      say "checksum mismatch for $asset (expected $expected, got $actual)"
      exit 1
    }
  }

  say "installing rc $RC_ARCH ($TAG, checksum-verified)"
  curl -fsSL -o "$TMP_DL/SHA256SUMS" "$REL_BASE/SHA256SUMS" || {
    say "could not fetch SHA256SUMS for $TAG"
    exit 1
  }
  curl -fsSL -o "$TMP_DL/$ARCHIVE_ASSET" "$REL_BASE/$ARCHIVE_ASSET" || {
    say "could not fetch $ARCHIVE_ASSET for $TAG"
    exit 1
  }
  verify_entry "$TMP_DL/$ARCHIVE_ASSET" "$ARCHIVE_ASSET"
  mkdir -p "$TMP_DL/extract"
  tar -xzf "$TMP_DL/$ARCHIVE_ASSET" -C "$TMP_DL/extract" || {
    say "could not extract $ARCHIVE_ASSET"
    exit 1
  }
  [ -f "$TMP_DL/extract/rc" ] || { say "archive does not contain rc binary"; exit 1; }
  if [ -n "$(checksum_for "$RAW_ASSET" "$TMP_DL/SHA256SUMS")" ]; then
    verify_entry "$TMP_DL/extract/rc" "$RAW_ASSET"
  fi
  chmod 0755 "$TMP_DL/extract/rc"
  mkdir -p "$ROOTFS/root"
  cp "$TMP_DL/extract/rc" "$ROOTFS/root/.rc.install.tmp"
  chmod 0755 "$ROOTFS/root/.rc.install.tmp"
  mv -f "$ROOTFS/root/.rc.install.tmp" "$ROOTFS/root/rc"
fi

if [ -s "$ROOTFS/root/.config/rc/device.json" ]; then
  say "enrollment: unchanged (this rootfs already has a device identity)"
else
  ENROLL_ARGS="$TOKEN --url $SERVER"
  [ -n "$NAME" ] && ENROLL_ARGS="$ENROLL_ARGS --name $NAME"
  # shellcheck disable=SC2086
  guest /root/rc enroll $ENROLL_ARGS
fi

say "starting the RC node"
guest /root/rc status
