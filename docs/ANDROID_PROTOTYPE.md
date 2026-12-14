# Android prototype

Target: Android 8.0+ (API 26+). Version 6.1.0 includes locally signed
APKs on GitHub Releases. No Play infrastructure, no boot
auto-connect (deliberately omitted everywhere: no receiver, no
reconnect-after-reboot, stored `autoConnect` forced off on every
engine open).

## Architecture

```
Flutter UI (presentation only, phone layout)
  ↓ MethodChannel "connective/backend" / EventChannel "connective/events"
MainActivity (consent intent, app inventory, settings intent, full-close)
  ↓ in-process calls
Go mobile engine (backend/mobile, gomobile engine.aar)
  ↓ Controller (StartCore/StopCore/ProtectFd/FetchStats)
ConnectiveVpnService (VpnService + libbox PlatformInterface)
  ↓ PlatformInterface.openTun → Builder.establish() → raw fd
sing-box libbox (libbox.aar, CommandServer.startOrReloadService)
  ↓ uses the fd as its TUN
Android-provided TUN → real proxy traffic
```

Desktop for comparison: Flutter → unix socket → `connectived` →
privileged helper → external `sing-box` binary → self-created
`connective0`. The APK does none of that: no socket, no daemon
process, no helper, no executable `sing-box`, no `connective0`,
no nftables/UAC/sysproxy/pkexec.

### Verified upstream mechanism (not guessed)

Against sing-box **v1.14.1** (`experimental/libbox`) plus the official
`sing-box-for-android` client:

- `CommandServer(handler, platformInterface)` → `start()` →
  `startOrReloadService(configContent, overrideOptions)` /
  `closeService()` / `close()`.
- `PlatformInterface.openTun(TunOptions): Int`: VpnService builds
  `VpnService.Builder` from TunOptions (addresses, DNS when
  `autoRoute`, routes, include/exclude packages), calls `establish()`,
  returns `pfd.fd`. `autoDetectInterfaceControl(fd)` → `protect(fd)`.
- `OverrideOptions.include/excludePackage` are **appended** to the tun
  inbound lists (`daemon/instance.go`), so Kotlin appends our own
  package in include mode (SFA parity) while the engine config stays
  authoritative.
- Tun inbound natively supports `include_package`/`exclude_package`
  (`option/tun.go`); `DNSServerAddress()` derives the TUN gateway when
  `dns_address` is unset, so the builder registers the gateway and
  queries hit the core's hijack-dns rule.
- `LocalDNSTransport{Raw,Lookup,Exchange}` + `ExchangeContext`
  (`Success/RawSuccess/ErrorCode/ErrnoCode/OnCancel`) replaces the
  `local` DNS transport when non-nil (`libbox/config.go`).
- Statistics: `experimental.clash_api` on 127.0.0.1 polled over
  loopback (never routed into the TUN on Android); rates from real
  deltas.
- AAR coordinates (upstream `cmd/internal/build_libbox`): 
  `gomobile bind -o libbox.aar -target android -androidapi 23
  -javapkg=io.nekohasekai -libname=box ./experimental/libbox`.

## Reused code (unchanged)

`servers` (parse/validate/export), `subscriptions` (fetch cap 10 MiB,
plain/base64, userinfo, merge preserving favorites/names/IDs/results),
`selector` (scoring + hysteresis + ShouldSwitch failover),
`connection` (the 13-state machine — same states/events, no second
state machine in Kotlin/Dart), `tester` (TCP + bounded concurrency),
`settings` (validated, with Android guardrails), `persistence`
(same JSON docs/formats, rooted at app-private files dir),
`logging` (levels + redaction), `stats` shapes, outbound generation
(VLESS/VMess/Trojan/Shadowsocks/TLS/Reality/ws/gRPC/h2) via
`outboundFor/tlsConfig/transportConfig`.

## Rewritten / Android-specific

- `backend/mobile`: library engine (no `core`, `ipc`,
  `firewall`, desktop `tun/routing/dns`, elevation, updater). JSON
  `Handle(method, payload)` mirrors the IPC vocabulary minus
  desktop-only methods (`update.*`, `apps.list`, `ui.*`, sysproxy).
- `GenerateAndroid` sets `auto_route:true`. `openTun` requires IPv4 and
  IPv6 addresses, installs both default routes and registers the TUN DNS
  gateways on API 26+. `protect(fd)` keeps the core's outbound sockets
  from looping back. Other apps still use the VPN when they contact an
  IP shared with the proxy. Subscription refreshes follow VPN routing.
  Before sending a connection check, the service waits for Android to
  report an active VPN with both default routes and DNS. This avoids
  sending the check directly while Android is still applying the routes.
- During a network change the engine reloads libbox while the service
  holds the old TUN descriptor. libbox owns a duplicate. The service
  closes its previous descriptor after `establish()` succeeds. Traffic
  may pause while the replacement starts.
- `backend/internal/apps` (+`_packages` file): package-name identity
  (`NormalizePackageName`) replacing exe basenames.
- `backend/internal/platform` (+`android.go`, `DataDirFor`,
  `IsAndroid`): injected app-private storage; Android constraints.
- Kotlin: `ConnectiveVpnService` (VpnService, openTun, CommandServer,
  clash polling, notification, NetworkCallback, revoke),
  `AndroidLocalDNS` (real system DNS on the underlying network),
  `NetworkMonitor`, `EngineHolder`, `ServiceController`, `MainActivity`
  (channels, consent, full-close). No boot receiver.
- Flutter: `AndroidBridge` (channels, same budgets as socket IPC),
  `BackendClient` abstraction (`AppStore.client` is now the interface;
  desktop still injects `DaemonClient`), platform-aware `main.dart`.
  The phone UI is the Stitch port in `lib/android_new/` (Dashboard
  with robot dial + merged subscription/server panel, Settings with
  routing/DNS/kill-switch/split/MTU/logs, Updates) under a
  route-based Navigator (`/` → `/settings` → `/updates`, no bottom
  bar); every control is wired to `AppStore`/the bridge. Session
  Logs (debug page) and the explicit Close-app path stay reachable
  from Settings/Updates. The pre-port Android pages were removed.
- Updates (Android): `AndroidUpdateService` checks GitHub Releases
  anonymously (stable = latest, beta = newest incl. prereleases),
  hourly in the background while the process lives plus on demand,
  and installs a release's `.apk` asset via the system installer
  (Kotlin `update.installApk` + FileProvider). For releases without an
  APK, the Update button opens the release page.

## Honest limitations (prototype)

- **Lockdown**: For full coverage choose Global, Proxy-aware DNS and
  Split tunneling Off. Remove any explicit direct rules and reconnect.
  Turn on **Reconnect on drop** to retain the VPN routes and retry the
  selected server after three failed health checks or a failed handover.
  While retrying, apps can lose internet access until recovery or manual
  disconnect. With retries off, a failed recovery can remove the VPN.
  VPN revocation or process exit can also remove it.
  In Android VPN settings enable Always-on VPN and **Block connections
  without VPN** for Connective to block traffic while disconnected.
  You may need to reconnect manually to restore internet access.
- **Split tunneling**: only launchable apps listed (no
  `QUERY_ALL_PACKAGES`); any package addable by name. Enforced by the
  VPN builder, not the core.
- **DNS**: real core behavior (DoH-via-proxy / system resolver via
  AndroidLocalDNS on the underlying network). No "leak verified" badge
  beyond real state; API 26–28 lacks raw DNS messages (Lookup path).
- **Stats/health**: foreground UI polls `stats.get` (2 s, real clash
  deltas); background cadence is the engine health interval (default
  30 s, probe + failover). No 1 Hz background polling.
- **No sysproxy, no tray, no desktop window/login integration** —
  hidden, not stubbed. Unknown engine methods error. (Updates are
  the Dart-side GitHub check above, not the desktop signed-manifest
  flow.)

## Build

```bash
# 0. Build identification (git + toolchain -> Kotlin + Go):
./scripts/gen-android-debug-meta.sh

# 1. Native libs (needs Android SDK + NDK + Go + gomobile):
./scripts/build-android-libs.sh
# → frontend/android/app/libs/combined.aar

# 2. Debug APK (needs Flutter stable + Android SDK):
cd frontend
flutter pub get
flutter build apk --debug
# → build/app/outputs/flutter-apk/app-debug.apk
# Install: adb install -r build/app/outputs/flutter-apk/app-debug.apk
```

The default APK under `frontend/android/` is the debug prototype
build (build type debug, `isDebuggable=true`, same applicationId
`com.connective.app`), presented with the real app identity:
label "Connective" and the Connective logo launcher icon.

Stripped-down release APKs (release build type, R8-minified,
split-per-ABI — arm64 ≈85 MB vs ≈272 MB debug universal): rebuild
the AAR first (`scripts/build-android-libs.sh`, which now also
passes `-ldflags="-s -w"` to gomobile), remove the
`integration_test` block from `GeneratedPluginRegistrant.java`
(release classpath lacks that plugin; `pub get` re-adds it), then:

```bash
flutter build apk --release --no-pub --split-per-abi \
  --target-platform android-arm64,android-x64
# → app-arm64-v8a-release.apk / app-x86_64-release.apk
# Release builds require key.properties or CONNECTIVE_UPLOAD_* settings.
```

The 6.1.0 APKs use compressed JNI libraries (`jniLibs.useLegacyPackaging = true`).
For the universal APK, omit `--split-per-abi`, set `ndk.abiFilters` to
`arm64-v8a` and `x86_64` in `defaultConfig`, and set the Gradle property
`disable-abi-filtering=true` so Flutter respects that list. Check the
package with `apksigner verify --print-certs` and `aapt dump badging`.

## Debug diagnostics (debug prototype only)

Every layer records its lifecycle into one session file:

- **Flutter** (`services/debug_log_store.dart`): startup, resume/
  pause, connect/disconnect presses + target, channel calls (method +
  timing + error; never payload values), received states, throttled
  stats, store errors, uncaught UI errors.
- **Kotlin** (`DebugLog.kt` + instrumentation): service create/
  destroy, consent state + result, `openTun` builder config + fd,
  routes/DNS/packages, CommandServer start/stop + errors, network
  changes, protect refusals, stats failures, DNS failures.
- **Go engine** (`mobile/debuglog.go` + milestones):
  `STATE: old -> new` on every machine edge, connect phase timings,
  AUTO/manual decision, per-test results, redacted config summary +
  full redacted JSON at DEBUG, StartCore/verify timings and outcomes,
  failover decisions, subscription fetch results, and `failContext`
  lines (prev/current state, TUN/libbox/verify flags, user vs
  unexpected) on every failure. `Handle` recovers panics into ERROR
  lines.
- **libbox/sing-box**: lifecycle + errors as the API exposes them
  (`startOrReloadService` results, `openTun` throws); sing-box's own
  messages via `writeDebugMessage` → `[libbox]` lines. The API offers
  no separate sing-box log stream — this is stated, not worked around.

Files (app-internal `<filesDir>/debug/`, pulled via `run-as`):

- `connective-session-<yyyyMMdd-HHmmss>.log` — complete session history
- `connective-session.log` — predictable rolling copy of the same lines

The in-app Debug Logs screen (bug icon in the app bar) shows the
live merged stream with severity filter, pause, display-clear and
export-to-Downloads. `debug.info` reports version/commit/build-time/
Go/Flutter/libbox/API/ABI/VPN-prepared state.

Privacy: Go `RedactConfigJSON`/`RedactURL` + `logging.Redact`,
Kotlin `DebugLog.redact`, Flutter payload-values-never. Safe metadata
(protocol/host/port/names/counts/timings) is logged; secrets never.

Collect after a phone session with:

```bash
./scripts/collect-android-debug.sh [output-dir]
# → android-report/{connective-session.log,app-session/,logcat.txt,
#   device-info.txt,build-info.txt,README.txt}
```

Backend checks (run in CI, no device needed):

```bash
cd backend
go build ./... && go test ./...
GOOS=android go build ./mobile/... ./internal/configgen/... \
  ./internal/apps/... ./internal/platform/... ./internal/connection/... \
  ./internal/selector/... ./internal/tester/... ./internal/settings/... \
  ./internal/stats/... ./internal/subscriptions/... ./internal/servers/... \
  ./internal/persistence/... ./internal/logging/... ./internal/monitor/...
```

## What was tested here vs on device

Verified on the build machine (see `scripts/build-android-debug-apk.sh`
for the exact sequence):

- `go build ./...`, `go vet ./...`, `go test ./...` — desktop suites
  untouched and green.
- `GOOS=android go build` of every Android-reused package.
- New Go unit tests (engine lifecycle incl. traffic-verification
  failure ⇒ never-connected, settings guardrails, revoke, Android
  config shape, package validation, redaction contract).
- Upstream libbox API verified against sing-box v1.14.1 source +
  official Android client source (see trail above), then re-verified
  against the ACTUAL built AAR via `javap` (constructor vs factory,
  getter names, missing `dnsSearchDomain` — all fixed).
- Kotlin: full compile check with kotlinc (first against verified API
  stubs, then against the real libbox/engine AAR classes + real
  flutter.jar + API-34 android.jar) — zero errors. Caught and fixed 3
  real bugs that would have failed the Gradle build.
- `flutter analyze` — zero errors/warnings (infos only, pre-existing).
- `flutter test` — all runnable tests pass, incl. the new
  `android_bridge_test` and `debug_log_store_test`. Four lab tests
  (app/dashboard/golden/store-connect) fail identically on the clean
  tree — they need live lab backend binaries, unrelated to Android.
- `flutter build apk --debug` succeeds; APK statically verified
  (section below).

Verified inside the APK without a device (static):

- Package `com.connective.app`, `versionCode 1`,
  `versionName 6.0.0`, minSdk 26, targetSdk 34, label
  "Connective" with the Connective logo launcher icon
  (`packaging/icons/connective.jpg` rendered into every mipmap
  density + adaptive-icon foreground; the build is still the
  debuggable debug build type, so `run-as` log pull works).
- Native libs for arm64-v8a + x86_64: flutter engine + ONE Go
  runtime (`libgojni.so` from combined.aar: engine + libbox).
- Dex contains `com.connective.app.*`, `connective.mobile.*`,
  `connective.libbox.*`.
- Manifest: MainActivity + VpnService + standard providers; NO boot
  receiver; v2 signature present (installable on API 26+).

Requires physical Android testing (only a real device proves these):

- VPN consent flow, TUN establishment, libbox start, outbound
  connection, real traffic + verification success path, displayed
  state vs reality, backgrounding survival, revoke handling,
  disconnect/close teardown, reboot-no-autoconnect, and the full
  diagnostics collection loop. The phone procedure is in the
  implementation report, not here.

## Device findings (2026-10-01, Redmi 2209116AG, Android 13, arm64)

Two launch crashes found and fixed on hardware, both invisible to
host-side checks:

1. `UnsatisfiedLinkError: cannot locate symbol "stderr"` from
   `libconnective.so` at first engine call. Cause: the locally
   assembled NDK linked with `-nostdlib` and dropped `-lc`, producing
   a .so with no DT_NEEDED — and Android's linker, unlike desktop
   Linux, does not fall back to global scope for data symbols.
   Fix: stub system libs + keep `-lc -ldl -lm` so DT_NEEDED is real
   (`scripts/make-fake-ndk.sh`); regression gate added to
   `scripts/build-android-libs.sh` (fails the build if any shipped
   .so lacks DT_NEEDED libc/libdl).
2. `IllegalArgumentException` from `StandardMessageCodec`: the
   channel layer returned raw `org.json.JSONObject` for nested
   payloads, which the codec rejects. Fix: deep-convert to
   Map/List in `MainActivity.fromJson`.

Verified on device after the fixes: app launches and stays alive
across minutes, backgrounding, reopen (same PID), and force-stop →
relaunch; engine opens in ~45ms; channels round-trip; session logs
persist and pull cleanly via `scripts/collect-android-debug.sh`.
VPN connect itself still needs a real server in the UI — that step
is intentionally left to phone testing with live credentials.

## Device findings (2026-10-02: dual gomobile runtime crash)

A third launch crash, also invisible to host-side checks:
`JNI DETECTED ERROR ... NULL jclass` in `Mobile.open`
(`EngineHolder.ensure`), killing the process on activity recreation.
Cause: the APK shipped TWO separately-bound AARs (`libbox.aar` +
`engine.aar`), i.e. two Go runtimes each exporting `Java_go_Seq_*`.
Whichever `.so` loads second hijacks the shared go.Seq JNI bridge and
the next Go↔Kotlin call aborts. The first `Mobile.open` succeeded
(before libbox loaded); the second — and any `Controller` callback
such as `StartCore` after both loaded — crashed. The old "two
runtimes coexist, method resolution spans loaded libs" assumption was
wrong: gomobile runtimes are not composable in one process.
Fix: ONE `gomobile bind` of both packages (`-javapkg=connective` →
`connective.mobile` + `connective.libbox`) into `combined.aar`
(`android-bind/` module pins both requirements; the build fails if
the AAR ever contains anything but one `.so` per ABI and one
`go/Seq`). The old AAR merge fixup (renaming `.so`, stripping `go/*`)
is deleted — it papered over the duplicate classes while leaving the
rival native runtimes in place.
