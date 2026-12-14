# Windows support

Same Connective product, second target: Windows x64 (Windows 10 1809+
/ 11). No fork — one Flutter UI, one Go backend, one update engine.
Linux behavior is untouched; every Windows difference lives behind
`GOOS` build tags or the `platform` package.

## Architecture

```
Flutter UI (shared, incl. Dashboard + flags + update UI)
    ↓  unix socket in %LOCALAPPDATA%\Connective (Win10 1803+)
Go daemon (connectived.exe): shared state machine, selector, updater
    ↓  platform/windows + connective-helper.exe (UAC per action)
sing-box.exe + wintun.dll (bundled beside the core)
    ↓
wintun TUN / route table / adapter DNS / Windows Firewall
```

The division mirrors Linux exactly: sing-box owns the data plane
(wintun adapter, auto_route, DNS servers); Go verifies and cleans up;
privileged steps run in the helper. Generic connection logic contains
no Windows branches except path/exe names via `platform`.

## Build requirements (Windows)

- Go ≥ 1.26, Flutter stable, Visual Studio Build Tools (MSVC),
  Inno Setup 6 (CI installs it if absent), `zip` semantics via
  PowerShell `Compress-Archive`.
- Cross-checks from Linux: `GOOS=windows go build -tags with_utls ./...` and
  `GOOS=windows go vet ./...` (full compile proof from any host);
  CI additionally runs the whole suite natively on `windows-latest`.

## Build process

```powershell
cd backend
go test -tags with_utls ./...
go build -tags with_utls -o C:\dist\connectived.exe .\cmd\connectived
go build -o C:\dist\connective-helper.exe .\cmd\connective-helper
go build -o C:\dist\connective-updater.exe .\cmd\connective-updater
# sing-box.exe (SagerNet release) + wintun.dll (wintun.net) beside them
cd ..\frontend
flutter pub get
flutter build windows --release --build-name 0.3.0-beta.1 --build-number 1
```

The Flutter bundle plus the four binaries assemble into
`stage\versions\<ver>\`, with `stage\updater\` and `stage\current.txt`
alongside; Inno Setup (`packaging/windows/connective.iss`) compiles
`Connective-<ver>-windows-x64-setup.exe`. See `.github/workflows/windows.yml`
for the exact automated sequence.

## TUN

sing-box creates the `connective0` wintun adapter from the generated
config (`interface_name` + `auto_route`, same as Linux).
The daemon verifies appearance by polling `platform.TunExists`
(present **and** admin-enabled — a disabled leftover must not
verify as up); `wintun.dll` must sit next to `sing-box.exe`
or connect fails fast with an actionable error
(`platform.RequireWintun`). Stale adapters are converged by
`helper tun-cleanup` (delete the interface definition, falling back
to re-enable; wintun adapters normally die with the core process,
so there is usually nothing to do). `tun.WindowsManager` exists
with the same enabled-aware semantics but has no production caller.

## Routing

No `ip route` on Windows: `route_windows.go` parses `route print -4`
and performs longest-prefix match with metric tie-break in-process,
mirroring stack selection including sing-box auto_route additions.
`VerifyTUNDefault("connective0", …)` keeps the daemon call shape —
the name resolves to its interface address first.

## DNS

`ResolverSnapshot()` hashes normalized `netsh interface ip show
dnsservers` output (same role as resolv.conf hashing on Linux), so
connect/disconnect prove the system resolver untouched. `sysproxy`
Apply/Restore programs HKCU proxy keys via `reg.exe` (per-user, no
elevation) with snapshot restore.

## Privilege / helper

The app never runs elevated (`asInvoker` manifest). Privileged steps
(TUN-dependent core launch, firewall, stale cleanup) go through
`connective-helper.exe`, elevated per-invocation by a UAC prompt via
PowerShell `Start-Process -FilePath <helper> -ArgumentList <one
pre-quoted string> -Verb RunAs -PassThru; exit $p.ExitCode` — the
helper's exit code always propagates (a swallowed code here once
made killswitch-on fail **open** silently), and arguments are
CommandLineToArgvW-pre-quoted because `Start-Process` never
re-quotes (paths under `C:\Program Files\...` must not split).
The helper's `run-core` **waits** for the core (no detach-and-die:
the daemon supervises the wrapper chain, which stays alive exactly
as long as sing-box) and writes the real core PID to
`core.pid` in the data dir; disconnect stops that PID via the
cmdline-verified `stop-core` instead of orphaning the elevated
core behind the wrapper. `platform.TrustedBinary` enforces
absolute `.exe` paths outside temp/download/`ProgramData`
locations (separator-normalized, UNC refused). Known
simplification vs Linux: no Pdeathsig equivalent in stdlib (job
objects would need x/sys) — orphan protection is Stop +
pidfile `stop-core` with CIM-first identity verification
(the helper holds one process handle through verification, termination and the exit wait), plus a
startup reconcile that stops a stale pidfile core before touching
firewall/TUN state.

## Kill switch

Real egress lockdown through Windows Firewall (helper-executed):
previous **per-profile** policies (domain/private/public) are
snapshotted to `--state`, owned `Connective *` allow
rules (loopback, RFC1918, DHCP, VPN endpoints TCP+UDP), default
flipped to `blockinbound,blockoutbound` on all profiles, and on
off each profile's policy is restored **before** owned-rule
cleanup (so a cleanup failure can never strand the machine under
blockoutbound). Cleanup deletes by owned prefix only — foreign
rules are never touched. A future WFP-callout refinement is
possible; netsh is the honest stdlib-only mechanism today.

## Foreign VPN safety

`OtherTunInterfaces()` enumerates `netsh interface show interface`
(Connected + tunnel-like names, own device excluded, Hyper-V/WSL/
container noise excluded). The daemon treats foreign tunnels as an
**advisory only**: it logs a warning (`state.get` surfaces them as
`foreignTun`) and connects anyway — Connective's TUN can coexist
with another tunnel, and aborting the connect would be worse than
warning. (An earlier revision of this document wrongly claimed
connect aborts; the code has warned-and-continued since the
coexistence fix.)

## Installed layout

```
%ProgramFiles%\Connective\
  versions\0.3.0-beta.1\connective.exe + data\ + *.dll
  versions\0.3.0-beta.1\connectived.exe, connective-helper.exe,
    sing-box.exe, wintun.dll
  updater\connective-updater.exe
  current.txt                     ("0.3.0-beta.1", atomically replaced)
%LOCALAPPDATA%\Connective\        user data (never touched by install)
```

Activation rewrites `current.txt` (atomic file replace) plus the
`current` symlink; existing Start Menu / desktop shortcuts are
repointed at the new versioned exe by the updater (only links the
installer created — no new icons appear). The updater runs elevated
(Program Files writes), so symlink-based activation remains valid
there too.

## Updater

Same engine: per-platform manifest lookup
(`update-manifest-windows.json`, falling back to
`update-manifest.json`), signed + hashed artifacts, delta/full
selection, staging, health-checked activation, rollback. First
Windows prerelease ships full-only (no same-platform base exists
yet); deltas follow automatically once a base release exists.

## Troubleshooting

- `TUN needs "...wintun.dll"`: reinstall (the installer bundles it).
- UAC prompt declined: connect aborts safely, nothing half-applied.
- Another VPN warning in Logs: advisory only — the connect proceeds.
  If traffic misbehaves with two tunnels up, disconnect the other
  VPN or use proxy-only mode (TUN off).
- Backend log: `%LOCALAPPDATA%\Connective\` + in-app Logs page.

## CI testing notes

Pixel goldens (`golden_test.dart`) are Linux-rendered references and
skip on Windows (font rasterization differs per OS); layout coverage
on Windows comes from the widget tests themselves, which run fully.
The install smoke asserts payload files, `current.txt`, a path
**with spaces**, daemon process + socket presence, and uninstall
data-preservation (sentinel file) — exit codes are checked, not
assumed. Frontend failures are surfaced in the step summary and as
`::error::` annotations. Downloads (sing-box, wintun) are
SHA-256-pinned; the signing key is ACL-restricted and always
deleted (`finally`), and artifact hashes + the `.sig` sidecar are
re-verified before upload. Prerelease tags also build a delta
against the latest stable Windows artifact when one exists.

## Bare-metal VM testing

`scripts/vm/make-vm.sh install <iso>` builds a local KVM Windows
VM from an ISO (Tiny11-style or Win10 images; BIOS boot), and
`tests/windows-e2e.ps1` runs the full proof inside it: install to
the real `C:\Program Files`, launch, daemon IPC over AF_UNIX,
loopback-SS subscription, proxy connect + traffic, **TUN connect
with real wintun traffic**, orphan sweep, kill-switch
lockdown/leak/restore, and uninstall data preservation. The VM
sets `ConsentPromptBehaviorAdmin=0` (admin token already elevated;
the consent *UI* is stock Windows, not app code) — decline-prompt
behaviour itself remains a physical-desktop check.

## Limitations (honest)

- Bare-metal validation beyond the VM (sleep/resume on real
  hardware, Wi-Fi churn, multi-VPN coexistence beyond detection,
  UAC consent-prompt decline) needs a physical Windows host; CI
  covers build, unit/widget tests, installer compile, daemon/IPC
  smoke, and the VM harness covers real TUN/firewall behaviour.
- DACL-granular binary trust and WFP callouts are future refinements;
  location + identity policy + UAC scoping is what ships.
- ARM64: architecture is plumbed (`x86_64`/`aarch64` in provider and
  manifest) but no ARM64 CI build yet.
