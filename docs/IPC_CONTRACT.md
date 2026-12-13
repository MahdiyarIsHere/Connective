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
| `state.get` | — | `{state, server, auto, selectedServer, settings, foreignTun}` (`server` = connected server, `selectedServer` = manual selection, may differ) |
| `connection.connect` | `{serverId?}` (empty = AUTO) | state; only reported after an outbound probe succeeds through the core. A dead server returns an error and leaves the state `disconnected`; AUTO tries the next candidate |
| `connection.disconnect` | — | state |
| `servers.list` | — | `[Server]` |
| `servers.select` | `{serverId}` (`"auto"` = AUTO) | selection |
| `servers.test` | `{serverIds[], mode?, runId?}` | Async. `delay` (default) or `download`. Empty list selects all. A new request cancels the previous batch. |
| `servers.cancelTest` | — | Stops the batch and keeps completed measurements. |
| `servers.add` | `{link}` or `{server}` | Server |
| `servers.update` | `{server}` | Server (test results preserved for unchanged outbound settings) |
| `servers.edit` | `{server}` | Server — exact alias of `servers.update` (same handler) |
| `servers.remove` | `{id}` | guards: active connection, subscription-owned |
| `servers.duplicate` | `{id}` | Server copy |
| `servers.export` | `{id}` | `{link}` |
| `subscriptions.list` | — | `[Subscription]` |
| `subscriptions.add` | `{name, url}` | Subscription |
| `subscriptions.edit` | `{id, name?, url?, enabled?, updateIntervalMin?}` | Subscription |
| `subscriptions.update` | `{id}` | `{servers, traffic}` |
| `subscriptions.remove` | `{id}` | ok |
| `settings.get` | — | Settings |
| `settings.update` | Settings | Settings |
| `logs.get` | `{n?, level?}` — `n` defaults to 200, `n=0` returns none, negative values are rejected and values above 2000 are clamped; `level` is `debug`/`info`/`warn`/`error` or `0..3` | `[Entry]` |
| `logs.clear` | — | ok |
| `stats.get` | — | `{connected, upRate, downRate, upTotal, downTotal, durationMs}` — rates in bytes/s, totals are session traffic; disconnected returns the full shape with `connected:false` and every numeric field zero |
| `apps.list` | — | `[App]` — distinct running programs (`{id, name, count}`, most instances first) for the split-tunnel picker |
| `ui.get` / `ui.update` | — / `{state}` | UI state (collapse maps etc.) |
| `update.check` | — | snapshot; check runs async, result via `event.update` |
| `update.status` | — | `{state, info?, progress, error?, channel, currentVersion, lastCheckUnix}` |
| `update.download` | — | snapshot; download runs async, progress via `event.update` |
| `update.cancel` | — | snapshot after cancelling in-flight work |
| `update.install` | — | snapshot; assembles, spawns the detached installer, moves to `restarting` (close the app to finish); result via `event.update` + boot announcement |
| `update.dismiss` | — | snapshot after hiding the available update |
| `auth.status` | — | `{needed, cached, mechanism}` — whether privileged ops need a session password (Linux desktop) and whether one is cached. `mechanism`: `direct` (already privileged), `override` (`CONNECTIVE_HELPER_RUNNER` set), `uac` (Windows), `sudo` (Linux session password) |
| `auth.set` | `{password}` | `{ok:true}` — validates the password against sudo (`sudo -S -k -p '' -v`) and caches it in daemon memory for the session; `auth: password rejected` on a wrong password. Never logged, never persisted |
| `auth.clear` | — | `{cleared:true}` — drops the cached session password |

Session elevation (Linux desktop): privileged helper operations
(TUN bring-up, kill switch, TUN cleanup) run through `sudo -S` with
the cached session password. With no cached password they fail with
the marker error `auth: elevation password required`; the UI maps that
to its password popup and retries after a successful `auth.set`. A
cached password that sudo starts rejecting mid-session is dropped and
the next privileged call returns the marker again, so the UI re-asks.
Windows never uses this flow: UAC elevates per action.

Phase-1 daemon implements: `ping`, `state.get`, `settings.get`,
`settings.update`, `logs.get`. Remaining handlers land with their
subsystems in phase 2; the names are frozen now so the UI can be built
against them.

## Events (daemon → UI)

| Event | Payload |
|---|---|
| `event.state` | `{from, to, reason, server}` — every state-machine edge |
| `event.servers` | `[Server]` — list changed (refresh/test result) |
| `event.subscriptions` | `[Subscription]` — metadata changed |
| `event.stats` | traffic tick (1 Hz while connected) |
| `event.log` | single log Entry (viewer tail) |
| `event.health` | `{serverId, latencyMs, health, downloadBps, runId}` — `downloadBps` is bytes per second, 0 for untested and -1 for failed. |
| `event.testsDone` | `{runId}` — sent after the final server snapshot on completion or cancellation. |
| `event.update` | update `Status` snapshot — every state/progress edge |

## Types

`Server`, `Subscription`, `Traffic`, `Settings` mirror
`backend/internal/{servers,subscriptions,settings}` JSON exactly; the Dart
models in `frontend/lib/models/` are field-for-field copies of those
shapes (see `daemon_client.dart`).
