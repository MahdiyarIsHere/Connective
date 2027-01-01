# IPC contract — Flutter ↔ Go (protocol v1)

Transport: newline-delimited JSON frames over a local socket
(`0600` on Linux):
- Linux: `~/.local/share/connective/connectived.sock`;
- Windows: `%LOCALAPPDATA%\Connective\connectived.sock` (Win10 1803+).
`CONNECTIVE_SOCK` overrides the path and `CONNECTIVE_DATA_DIR`
overrides the data dir on every OS (tests, portable installs).

Frame: `{"v":"1","id":"<req id>","type":"<method|event>","payload":{...},"error":"..."}`

- Requests carry `id`; responses echo it (out-of-order arrival is
  fine — clients match by `id`). Version mismatch and unknown
  methods are errors, never silent.
- Handlers run concurrently: a slow call (`connection.connect`,
  `subscriptions.update`) never blocks `ping`/`state.get` behind it.
- The daemon broadcasts events to all clients; slow clients are dropped
  rather than stalling the backend.
- The UI never parses shell output; everything in §5 (commands, selection,
  subscriptions, tests, settings, TUN/connection state, logs, stats,
  errors, events, health) travels as typed frames below.

## Methods (UI → daemon)

| Method | Payload | Result |
|---|---|---|
| `ping` | — | `{"version":"1"}` |
| `state.get` | — | `{state, server, selectedServer, settings, foreignTun, killSwitchActive, protectedRecords, sudoEnabled, sudoStored}`. The connected and selected servers may differ. |
| `connection.connect` | `{serverId?}` | Connect to the specified or previously selected server. Requires a manual selection and a successful outbound probe. |
| `connection.probe` | — | Boolean indicating whether the active session passed a fresh data path check. |
| `connection.disconnect` | — | State. Also releases a desktop kill switch retained after a failed recovery. |
| `servers.list` | — | `[Server]` |
| `servers.select` | `{serverId}` | manual selection |
| `servers.test` | `{serverIds[], mode?, runId?, cellular?, checks?}` | Async. `delay` (default), `download` or `services`. Empty server list selects all. `cellular: true` applies cellular test overrides. A new batch cancels the previous one. Use a unique `runId` per start. |
| `servers.cancelTest` | `{runId?}` | Stops the matching batch and keeps completed measurements. An empty or omitted ID stops the current batch. |
| `servers.add` | `{link}` or `{server}` | Server |
| `servers.import` | `{text}` (manual share links, one per line, up to 4 MiB and 10,000 entries) | `{added,duplicates,invalid}`; saves valid links once and leaves selection unchanged. Deduplication respects `keepDuplicates` and excludes subscription records. |
| `servers.update` | `{server}` | Server (test results preserved for unchanged outbound settings) |
| `servers.edit` | `{server}` | Server — exact alias of `servers.update` (same handler) |
| `servers.remove` | `{id}` | guards: active connection, subscription-owned |
| `servers.duplicate` | `{id}` | Server copy |
| `servers.export` | `{id}` | `{link}` |
| `subscriptions.list` | — | `[Subscription]` |
| `subscriptions.add` | `{name, url, enabled?, updateIntervalMin?, userAgent?}` | Subscription |
| `subscriptions.edit` | `{id, name?, url?, enabled?, updateIntervalMin?, userAgent?}` | Subscription |
| `subscriptions.update` | `{id?}` | `{updated}` — number refreshed. Omit `id` to refresh all enabled subscriptions. |
| `subscriptions.remove` | `{id}` | ok |
| `settings.get` | — | Settings |
| `settings.update` | Settings | Settings |
| `backup.snapshot` | — | `{servers, subscriptions, selectedServer, settings}`. Sensitive records for local Undo or client-side encrypted export. |
| `backup.restore` | Snapshot fields plus `{platform?, replace?, recordsOnly?, linkImport?}` | `true` after offline validation and journaled writes. Merge by default. `recordsOnly` (Undo), `replace` and `linkImport` are mutually exclusive. Link merges servers and subscriptions while keeping local settings, selection and measurements. |
| `keyring.enable` | — | Linux only. Encrypt server and subscription records using a separate key in Secret Service. |
| `logs.get` | `{n?, level?}` — `n` defaults to 200, `n=0` returns none, negative values are rejected and values above 2000 are clamped; `level` is `debug`/`info`/`warn`/`error` or `0..3` | `[Entry]` |
| `logs.clear` | — | ok |
| `stats.get` | — | `{connected, upRate, downRate, upTotal, downTotal, durationMs}` — rates in bytes/s, totals are session traffic; disconnected returns the full shape with `connected:false` and every numeric field zero |
| `apps.list` | — | `[App]` — distinct running programs (`{id, name, count}`, most instances first) for the split-tunnel picker |
| `apps.hosts` | `{app}` | Up to 32 distinct live port-443 hostnames attributed to this executable or Android package on the active TUN. Can be empty. No paths or history. |
| `ui.get` / `ui.update` | — / `{state}` | UI state (collapse maps etc.) |
| `update.check` | — | snapshot; check runs async, result via `event.update` |
| `update.status` | — | `{state, info?, progress, error?, channel, currentVersion, lastCheckUnix}` |
| `update.download` | — | snapshot; download runs async, progress via `event.update` |
| `update.cancel` | — | snapshot after cancelling in-flight work |
| `update.install` | — | snapshot; assembles, spawns the detached installer, moves to `restarting` (close the app to finish); result via `event.update` + boot announcement |
| `update.dismiss` | — | snapshot after hiding the available update |
| `auth.status` | — | `{needed:false, cached:false, mechanism}`. Mechanisms are `direct`, `override`, `uac`, `polkit`, and `sudo`. |
| `auth.remember` | `{password}` | Linux only. Returns `true` after sudo validation and verified storage in the desktop keyring. Never log this frame. |
| `auth.forget` | — | Linux only. Disable automatic use and delete the keyring entry. Returns `true` on success. |
| `auth.set` / `auth.clear` | legacy | Session password submission is rejected. `auth.clear` acknowledges `{cleared:true}`. Use `auth.forget` to delete a saved password. |

Linux defaults to polkit. Only the bundled helper and bundled core can
use remembered sudo authorization. The daemon retrieves the password on
demand and sends it to sudo on stdin. A failed lookup falls back to polkit.
Failed validation disables reuse. `sudoStored` indicates that a keyring
entry may still need deletion even when `sudoEnabled` is false. Windows
uses per-action UAC.

`settings.domainRules` accepts up to 200 ordered `proxy example.com` or
`direct example.com` suffixes. App exclusions and DNS interception take
precedence. The first match wins before Iran Direct and the default route.
App-only routing rejects domain rules. The kill switch rejects direct rules.
`settings.perAppServers` enables up to 32 `appRoutes` entries of the form
`{app, serverId}`. Use desktop executable IDs or exact Android package names.
Assignments require TUN, an inactive kill switch and split mode off or bypass.
Bypassed apps cannot be assigned. Existing DNS, LAN and domain policies take
priority. A missing assigned server blocks the next connection until repaired
or disabled. Unidentified traffic retains the default route.

`services` requires 1–8 `checks` of the form `{url, marker?}`. Each server
requests the specified HTTP(S) pages without following redirects. A `matched`
result requires verified HTTPS, HTTP 200 and the expected text within the
first 128 KiB. A generic reply does not verify app functionality. Checks leave
the active connection, selection and ordinary server health unchanged.

Desktop `logRetention` supports `session` (memory only), `small` (128 KiB),
and the default 1 MiB history.

Subscription writes use `updateIntervalMin` (0 for the daily default, or
1–525600 minutes). Returned records use `updateInterval` in nanoseconds.
`settings.subRoute` accepts an empty string for automatic routing, `direct`
or `vpn`. A VPN-only refresh requires a connected session and never falls
back to a direct request.

## Events (daemon → UI)

| Event | Payload |
|---|---|
| `event.state` | `{from, to, reason, server, killSwitchActive?}` — every state-machine edge; the desktop reports whether firewall protection is still active. |
| `event.servers` | `[Server]` — list changed (refresh/test result) |
| `event.subscriptions` | `[Subscription]` — metadata changed |
| `event.stats` | traffic tick (1 Hz while connected) |
| `event.log` | single log Entry (viewer tail) |
| `event.health` | `{serverId, latencyMs, health, downloadBps, runId}` — `downloadBps` is bytes per second, 0 for untested and -1 for failed. |
| `event.service` | `{runId, serverId, checks: [{state, status?, ms}]}` in request order. Omits URLs, markers and response bodies. |
| `event.testSnapshot` | `{runId, servers}` — final list when a delay or download batch changed health. Ignore snapshots from superseded runs. |
| `event.testsDone` | `{runId}` — completion or cancellation of the current batch. Superseded batches may omit this event. |
| `event.update` | update `Status` snapshot — every state/progress edge |

## Types

`Server`, `Subscription`, `Traffic`, `Settings` mirror
`backend/internal/{servers,subscriptions,settings}` JSON exactly; the Dart
models in `frontend/lib/models/` are field-for-field copies of those
shapes (see `daemon_client.dart`).
