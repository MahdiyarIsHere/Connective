#!/bin/sh
# Build the Android native library for the Connective prototype.
#
# Produces:
#   frontend/android/app/libs/combined.aar — Connective Go mobile
#   engine (connective.mobile) + sing-box data plane (connective.libbox)
#   bound together in ONE gomobile invocation.
#
# Single-AAR is load-bearing, not cosmetic: each `gomobile bind`
# embeds its own Go runtime and go.Seq JNI bridge. Two separately-bound
# AARs in one process both export Java_go_Seq_*; the second library
# loaded hijacks the shared bridge and the next Go<->Kotlin call aborts
# with `JNI DETECTED ERROR ... NULL jclass` (2026-10-02 on-device
# crash in Mobile.open). One bind == one runtime == one bridge.
#
# Prerequisites: Go >= 1.26, Android SDK (platform 34, build-tools),
# Android NDK (r26+), JDK 17. ANDROID_HOME (or ANDROID_SDK_ROOT) and
# ANDROID_NDK_HOME must be set.
#
# The bound packages and their pinned versions live in
# android-bind/go.mod (connective/backend/mobile via replace to
# ../backend, plus github.com/sagernet/sing-box/experimental/libbox).
# SINGBOX_VERSION here must match the require line there.
#
# Verified API basis: sing-box v1.14.1 experimental/libbox
# (CommandServer + PlatformInterface.openTun + OverrideOptions +
# TunOptions include/exclude_package). See docs/ANDROID_PROTOTYPE.md
# for the exact upstream mechanism and verification trail.
set -eu

SINGBOX_VERSION="${SINGBOX_VERSION:-1.14.9}"
SINGBOX_VERSION="v${SINGBOX_VERSION#v}"
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LIBS="$REPO_ROOT/frontend/android/app/libs"
BIND="$REPO_ROOT/android-bind"
WORK="${WORK_DIR:-$(mktemp -d -p "$HOME/work-tmp" 2>/dev/null || mktemp -d)}"

: "${ANDROID_HOME:=${ANDROID_SDK_ROOT:?set ANDROID_HOME or ANDROID_SDK_ROOT}}"
: "${ANDROID_NDK_HOME:?set ANDROID_NDK_HOME}"

# Large link work dirs must not land on small tmpfs (/tmp).
export GOTMPDIR="$WORK/gotmp"
export TMPDIR="$WORK/gotmp"
mkdir -p "$GOTMPDIR" "$LIBS"
echo "work dir: $WORK"

# The pinned sing-box version is declared in exactly one place
# (android-bind/go.mod); fail here rather than binding a mix.
grep -q "github.com/sagernet/sing-box $SINGBOX_VERSION" "$BIND/go.mod" \
  || { echo "SINGBOX_VERSION=$SINGBOX_VERSION mismatches android-bind/go.mod" >&2; exit 1; }

# gomobile compiles generated Java with `-source 1.8` on the JDK's
# javac, which cannot read v65 (Java 21) classes. If an android-36
# platform jar is ever present it must be hidden during binds; the
# v61 android-34 jar suffices for the generated bindings (they touch
# only android.content.Context).
HIDDEN36=""
if [ -d "$ANDROID_HOME/platforms/android-36" ]; then
  HIDDEN36="$ANDROID_HOME/platforms/android-36.hidden-$$"
  mv "$ANDROID_HOME/platforms/android-36" "$HIDDEN36"
  trap 'mv "$HIDDEN36" "$ANDROID_HOME/platforms/android-36" 2>/dev/null || true' EXIT
fi

# NDK sanity beyond presence: a real NDK root carries source.properties.
[ -f "$ANDROID_NDK_HOME/source.properties" ] \
  || { echo "ANDROID_NDK_HOME=$ANDROID_NDK_HOME is not an NDK root (no source.properties)" >&2; exit 1; }

# --- gomobile ---
# Pinned to the x/mobile version in android-bind/go.mod (was @latest:
# a floating toolchain made local binds drift from CI binds). A CACHED
# gomobile is verified against the pin before use — presence alone
# used to be trusted, so stale/drifted installs silently bound AARs.
GOMOBILE_PIN="v0.0.0-20260908204917-8b95e45f8d3e"
export PATH="$PATH:$(go env GOPATH)/bin"
_mobile_tool_ver() {
  # `gomobile version` probes the current module and can report
  # "unknown" outside it. Read the installed binary's build info.
  tool_path="$(command -v "$1")" || return 0
  go version -m "$tool_path" | awk '$1 == "mod" && $2 == "golang.org/x/mobile" { print $3 }'
}
for tool in gomobile gobind; do
  if [ "$(_mobile_tool_ver "$tool")" != "$GOMOBILE_PIN" ]; then
    echo "installing $tool $GOMOBILE_PIN (cached version mismatch or missing)..."
    go install "golang.org/x/mobile/cmd/$tool@$GOMOBILE_PIN"
    [ "$(_mobile_tool_ver "$tool")" = "$GOMOBILE_PIN" ] \
      || { echo "$tool pin verification failed after install" >&2; exit 1; }
  fi
done

# --- combined.aar (ONE bind: engine + libbox, ONE Go runtime) ---
# -javapkg=connective keeps the engine at its existing Java package
# (connective.mobile — no Kotlin changes there) and places libbox at
# connective.libbox (Kotlin imports updated accordingly).
# NOTE: -ldflags=-checklinkname=0 is required with Go >= 1.26 toolchains:
# libbox intentionally overrides os.checkPidfdOnce via //go:linkname
# (pidfd_android.go: pidfd is unreliable in the app sandbox, see
# SagerNet/sing-box#3233) and the Go 1.26 linker blocks std linknames
# by default. This preserves upstream behavior exactly; it does not
# weaken anything else.
# -s -w strips the Go symbol table + DWARF from libgojni.so (the
# single biggest size win for the shipped APKs; Go panic stacks keep
# function names via the pclntab but lose file/line detail).
cd "$BIND"
gomobile bind -v \
  -o "$LIBS/combined.aar" \
  -target android/arm64,android/amd64 \
  -androidapi 26 \
  -javapkg=connective \
  -ldflags="-checklinkname=0 -s -w" \
  -tags "with_gvisor,with_quic,with_dhcp,with_wireguard,with_utls,with_acme,with_clash_api" \
  connective/backend/mobile github.com/sagernet/sing-box/experimental/libbox

# Drop superseded two-AAR outputs so a stale libbox.aar/engine.aar can
# never be packaged alongside (or instead of) the combined AAR.
rm -f "$LIBS/libbox.aar" "$LIBS/engine.aar" \
  "$LIBS/libbox-sources.jar" "$LIBS/engine-sources.jar"

# --- gates ---
# 1. Single-runtime gate (the 2026-10-02 crash): exactly one native
# library per ABI (no second libgojni/libconnective that would carry a
# rival go.Seq), and exactly one go/Seq class tree.
for abi in arm64-v8a x86_64; do
  n=$(unzip -Z1 "$LIBS/combined.aar" | grep -c "^jni/$abi/.*\.so$" || true)
  [ "$n" = "1" ] || { echo "REGRESSION: combined.aar has $n .so files for $abi (want exactly 1)" >&2; exit 1; }
done
_tmpclasses="$(mktemp -d)"
unzip -q -o "$LIBS/combined.aar" classes.jar -d "$_tmpclasses"
nseq=$(unzip -Z1 "$_tmpclasses/classes.jar" | grep -c "^go/Seq" || true)
[ "$nseq" -ge 1 ] || { echo "REGRESSION: combined.aar classes.jar lacks go/Seq" >&2; exit 1; }
[ "$(unzip -Z1 "$_tmpclasses/classes.jar" | grep "^connective/mobile/Mobile.class" || true)" != "" ] \
  || { echo "REGRESSION: connective/mobile/Mobile.class missing" >&2; exit 1; }
[ "$(unzip -Z1 "$_tmpclasses/classes.jar" | grep "^connective/libbox/Libbox.class" || true)" != "" ] \
  || { echo "REGRESSION: connective/libbox/Libbox.class missing" >&2; exit 1; }
rm -rf "$_tmpclasses"
echo "single-runtime gate passed (one .so per ABI, one go/Seq, both Java packages present)."

# 2. Regression gate for the 2026-10-01 on-device crash
# (UnsatisfiedLinkError: cannot locate symbol "stderr"): every shipped
# .so MUST carry DT_NEEDED entries for the system libraries, otherwise
# Android's linker does not fall back to global scope the way desktop
# Linux does — dlopen fails even for libc data symbols. Fail loudly
# here instead of shipping an APK that dies on launch.
for _lib in $(unzip -Z1 "$LIBS/combined.aar" | grep "^jni/.*/.*\.so$"); do
  _tmp="$(mktemp)"
  unzip -p "$LIBS/combined.aar" "$_lib" > "$_tmp"
  for _need in libc.so libdl.so; do
    if ! readelf -d "$_tmp" 2>/dev/null | grep -q "Shared library: \[$_need\]"; then
      echo "REGRESSION: combined.aar $_lib lacks DT_NEEDED $_need (dlopen would fail on device)" >&2
      rm -f "$_tmp"
      exit 1
    fi
  done
  rm -f "$_tmp"
done
echo "DT_NEEDED gate passed (libc+libdl present in all shipped .so files)."

echo "built:"
ls -la "$LIBS"/*.aar
