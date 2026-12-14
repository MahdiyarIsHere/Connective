#!/usr/bin/env bash
# Assemble a complete Linux release bundle for Connective.
#
# The Flutter release build only ships the desktop shell (`connective`).
# A fresh install also needs the Go daemon, the privileged helper, the
# updater, and the sing-box core, all of which the daemon resolves next
# to its own executable. Without them the app builds fine but cannot
# connect, so this script stages them into the bundle.
#
# Steps:
#   1. flutter build linux --release
#   2. go build connectived / connective-helper / connective-updater
#   3. stage sing-box (local lab copy, else the pinned release tarball)
#   4. copy everything into the bundle and make it executable
#   5. verify all five binaries are present and executable
#
# Idempotent. No network access except a sing-box download when no local
# copy is available.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
FRONTEND="$ROOT/frontend"
BACKEND="$ROOT/backend"
BUNDLE="$FRONTEND/build/linux/x64/release/bundle"

# Pins from the single source of truth (.github/versions.env).
SINGBOX_VERSION="1.14.9"
SINGBOX_SHA256=""
# shellcheck disable=SC1091
if [ -f "$ROOT/.github/versions.env" ]; then
  . "$ROOT/.github/versions.env"
  SINGBOX_VERSION="${SINGBOX_VERSION:-1.14.9}"
  SINGBOX_SHA256="${SINGBOX_LINUX_SHA256:-}"
fi
SINGBOX_ARCH="linux-amd64"
SINGBOX_LOCAL="$HOME/.local/share/connective/lab-bin/sing-box-${SINGBOX_VERSION}-${SINGBOX_ARCH}/sing-box"
SINGBOX_URL="https://github.com/SagerNet/sing-box/releases/download/v${SINGBOX_VERSION}/sing-box-${SINGBOX_VERSION}-${SINGBOX_ARCH}.tar.gz"

TMP_DIR=""
cleanup() {
  if [ -n "$TMP_DIR" ] && [ -d "$TMP_DIR" ]; then
    rm -rf "$TMP_DIR"
  fi
}
trap cleanup EXIT

# 1. Flutter desktop build -------------------------------------------------
if command -v flutter >/dev/null 2>&1; then
  FLUTTER="$(command -v flutter)"
elif [ -x "$HOME/flutter/bin/flutter" ]; then
  FLUTTER="$HOME/flutter/bin/flutter"
else
  echo "error: flutter not found on PATH or at $HOME/flutter/bin/flutter" >&2
  exit 1
fi

echo "== 1/5 flutter build linux --release =="
(cd "$FRONTEND" && "$FLUTTER" build linux --release)

# 2. Go binaries -----------------------------------------------------------
echo "== 2/5 go build backend binaries =="
mkdir -p "$BUNDLE"
(cd "$BACKEND" \
  && go build -tags with_utls -o "$BUNDLE/connectived" ./cmd/connectived \
  && go build -o "$BUNDLE/connective-helper" ./cmd/connective-helper \
  && go build -o "$BUNDLE/connective-updater" ./cmd/connective-updater)

# 3. sing-box --------------------------------------------------------------
echo "== 3/5 stage sing-box ${SINGBOX_VERSION} (${SINGBOX_ARCH}) =="
if [ -x "$SINGBOX_LOCAL" ]; then
  # A local copy is trusted only after a VERSION check (presence/
  # executability alone staged wrong-version cores silently).
  _sb_ver="$("$SINGBOX_LOCAL" version 2>/dev/null | head -1)"
  case "$_sb_ver" in
    *"${SINGBOX_VERSION}"*) ;;
    *) echo "error: local sing-box at $SINGBOX_LOCAL reports '$_sb_ver', want pinned ${SINGBOX_VERSION}; refusing to stage it" >&2; exit 1 ;;
  esac
  echo "using local copy: $SINGBOX_LOCAL ($_sb_ver)"
  cp -f "$SINGBOX_LOCAL" "$BUNDLE/sing-box"
else
  echo "local copy not found; downloading $SINGBOX_URL"
  TMP_DIR="$(mktemp -d)"
  curl -fsSL -o "$TMP_DIR/sing-box.tar.gz" "$SINGBOX_URL"
  if [ -n "$SINGBOX_SHA256" ]; then
    echo "$SINGBOX_SHA256  $TMP_DIR/sing-box.tar.gz" | sha256sum -c - \
      || { echo "error: sing-box tarball sha256 mismatch" >&2; exit 1; }
  else
    echo "warning: no SINGBOX_LINUX_SHA256 pin available; skipping tarball verification" >&2
  fi
  mkdir -p "$TMP_DIR/extract"
  tar -xzf "$TMP_DIR/sing-box.tar.gz" -C "$TMP_DIR/extract" --strip-components=1
  cp -f "$TMP_DIR/extract/sing-box" "$BUNDLE/sing-box"
fi

# 4. permissions -----------------------------------------------------------
echo "== 4/5 chmod 755 staged binaries =="
chmod 755 \
  "$BUNDLE/connectived" \
  "$BUNDLE/connective-helper" \
  "$BUNDLE/connective-updater" \
  "$BUNDLE/sing-box"

# 5. self-check ------------------------------------------------------------
echo "== 5/5 verify bundle =="
missing=0
for name in connective connectived connective-helper connective-updater sing-box; do
  path="$BUNDLE/$name"
  if [ -x "$path" ]; then
    echo "ok: $path"
  else
    echo "MISSING or not executable: $path" >&2
    missing=1
  fi
done

if [ "$missing" -ne 0 ]; then
  echo "error: bundle is incomplete: $BUNDLE" >&2
  exit 1
fi

echo "bundle ready: $BUNDLE"
