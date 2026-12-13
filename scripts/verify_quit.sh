#!/usr/bin/env bash
# Verify BUG 2: closing/terminating the desktop app fully quits the
# tunnel and the daemon, in every connection phase.
#
# Scenarios (each uses an isolated data dir, loopback sing-box servers and
# a local 204 probe — nothing touches the system network):
#   1. disconnected  + SIGTERM to the frontend
#   2. connected     + SIGTERM to the frontend
#   3. connecting    + SIGKILL to the frontend
#   4. disconnected  + SIGKILL to the frontend (last-client safety net)
#   5. connected with the kill switch ON + SIGTERM (cleanup is recorded)
#
# The app is the real Linux bundle; the daemon is the real connectived.
# Privileged helpers are replaced by a recording fake via
# CONNECTIVE_HELPER_RUNNER so the kill-switch scenario needs no root.
#
# Usage: scripts/verify_quit.sh [--no-build]
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUNDLE="$ROOT/frontend/build/linux/x64/debug/bundle"
APP="$BUNDLE/connective"
DAEMON="$BUNDLE/connectived"
IPC="$ROOT/tests/e2e-lab/e2e_ipc.py"
WORK="${CONNECTIVE_VERIFY_DIR:-/tmp/opencode/connective-verify-quit}"
export DISPLAY="${DISPLAY:-:0}"

BUILD=1
[ "${1:-}" = "--no-build" ] && BUILD=0

PASS=0
FAIL=0
PIDS=()
APP_PID=""
DPID=""

say()  { printf '%s\n' "$*"; }
ok()   { PASS=$((PASS + 1)); say "  PASS: $*"; }
bad()  { FAIL=$((FAIL + 1)); say "  FAIL: $*"; }

cleanup() {
  for p in "${PIDS[@]:-}"; do
    [ -n "$p" ] && kill -9 "$p" 2>/dev/null || true
  done
}
trap cleanup EXIT

track() { PIDS+=("$1"); }

free_ports() { # count -> one port per line
  python3 - "$1" <<'PY'
import random, socket, sys
n = int(sys.argv[1])
held = []
socks = []
tries = 0
while len(held) < n and tries < 4000:
    tries += 1
    p = random.randint(20000, 29999)
    if p in held:
        continue
    s = socket.socket()
    try:
        s.bind(("127.0.0.1", p))
    except OSError:
        s.close()
        continue
    held.append(p)
    socks.append(s)
for s in socks:
    s.close()
print("\n".join(str(p) for p in held))
PY
}

wait_socket() { # dir [tries]
  local dir="$1" n="${2:-100}"
  for _ in $(seq 1 "$n"); do
    [ -S "$dir/connectived.sock" ] && return 0
    sleep 0.1
  done
  return 1
}

wait_gone() { # pid timeout-seconds
  local pid="$1" secs="$2"
  local n=$((secs * 10))
  for _ in $(seq 1 "$n"); do
    kill -0 "$pid" 2>/dev/null || return 0
    sleep 0.1
  done
  return 1
}

start_app() { # dir [extra env pairs via exported vars]
  local dir="$1"
  env DISPLAY="$DISPLAY" GDK_BACKEND=x11 CONNECTIVE_DATA_DIR="$dir" \
    "$APP" >"$dir/app.log" 2>&1 &
  APP_PID=$!
  track "$APP_PID"
  if ! wait_socket "$dir"; then
    bad "daemon socket never appeared ($dir)"
    return 1
  fi
  DPID="$(cat "$dir/connectived.sock.pid" 2>/dev/null || true)"
  [ -n "$DPID" ] && track "$DPID"
  sleep 0.7
  return 0
}

ipc() { # method [json]
  CONNECTIVE_SOCK="$1" python3 "$IPC" "$2" "${3:-}" 2>/dev/null
}

dump_core_logs() { # sock
  ipc "$1" logs.get '{"minLevel":0}' | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit()
for e in data:
    m = e.get("message", "")
    if "core:" in m or "ERROR" in m or "error" in m.lower():
        print(m)
' 2>/dev/null | tail -30
}

write_settings() { # dir core mixed clash probe tun kill
  cat >"$1/settings.json" <<EOF
{"autoConnect":false,"autoMode":false,"routingMode":"global","dnsMode":"system",
 "tunEnabled":$6,"killSwitch":$7,"mixedPort":$3,"testTimeoutMs":5000,
 "updateOnStart":false,"theme":"light","urlTestIntervalMin":0,
 "connectionTestUrl":"http://127.0.0.1:$5/generate_204","clashApiPort":$4,
 "corePath":"$2","helperPath":"$HELPER","mtu":9000,"testConcurrency":4,
 "healthIntervalSec":30,"updateChannel":"stable","updateAutoCheck":false,
 "splitMode":"off","splitApps":[]}
EOF
}

start_ss() { # dir port
  cat >"$1/ss.json" <<EOF
{"log":{"level":"warning"},"dns":{"servers":[{"tag":"local-dns","type":"local"}],"final":"local-dns"},
 "inbounds":[{"type":"shadowsocks","tag":"ss-in","listen":"127.0.0.1","listen_port":$2,
 "method":"aes-128-gcm","password":"connective-e2e-test"}],
 "outbounds":[{"type":"direct","tag":"direct"}],"route":{"final":"direct"}}
EOF
  "$SINGBOX" run -c "$1/ss.json" >"$1/ss.log" 2>&1 &
  track "$!"
}

start_probe() { # dir port
  python3 - "$2" >"$1/probe.log" 2>&1 <<'PY' &
import http.server, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(204)
        self.end_headers()
    def log_message(self, *a):
        pass
http.server.HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
PY
  track "$!"
}

add_ss_server() { # sock port name -> id on stdout
  local b64 link out
  b64="$(printf 'aes-128-gcm:connective-e2e-test' | base64 -w0)"
  link="ss://$b64@127.0.0.1:$2#$3"
  out="$(CONNECTIVE_SOCK="$1" python3 "$IPC" servers.add "{\"link\":\"$link\"}")"
  printf '%s' "$out" | python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])'
}

core_gone() { # dir
  ! pgrep -f "sing-box run -c $1/core.json" >/dev/null 2>&1
}

# --- build / prerequisites ------------------------------------------------
if [ "$BUILD" = 1 ] && { [ ! -x "$APP" ] || [ ! -x "$DAEMON" ]; }; then
  say "Building debug bundle and daemon…"
  ( cd "$ROOT/frontend" && PATH="$HOME/flutter/bin:$PATH" flutter build linux --debug --no-pub >/dev/null )
  ( cd "$ROOT/backend" && go build -tags with_utls -o "$DAEMON" ./cmd/connectived )
fi
[ -x "$APP" ]    || { say "missing app: $APP"; exit 1; }
[ -x "$DAEMON" ] || { say "missing daemon: $DAEMON"; exit 1; }
[ -f "$IPC" ]    || { say "missing IPC helper: $IPC"; exit 1; }
[ -n "${DISPLAY:-}" ] || { say "no DISPLAY; run under a desktop session or Xvfb"; exit 1; }

LABBIN="$HOME/.local/share/connective/lab-bin"
HELPER="$LABBIN/connective-helper"
SINGBOX="$LABBIN/sing-box-1.14.1-linux-amd64/sing-box"
[ -x "$SINGBOX" ] || SINGBOX="$(command -v sing-box || true)"
[ -x "$HELPER" ]  || HELPER="$BUNDLE/connective-helper"

mkdir -p "$WORK"

# Recording fake helper: runs the core unprivileged, acks system calls.
FAKE="$WORK/fake-helper.sh"
cat >"$FAKE" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FAKE_LOG"
shift || true            # helper binary path injected by the runner
cmd="${1:-}"; shift || true
case "$cmd" in
  run-core)
    shift || true        # --
    exec "$@" ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$FAKE"

say "== BUG 2 quit verification =="
say "app:    $APP"
say "daemon: $DAEMON"
say "work:   $WORK"
say

# --- 1. disconnected + SIGTERM -------------------------------------------
APP_PID=""; DPID=""
say "[1/5] disconnected + SIGTERM"
D="$WORK/disconnected"
rm -rf "$D"; mkdir -p "$D"
if start_app "$D"; then
  kill -TERM "$APP_PID" 2>/dev/null
  if wait_gone "$APP_PID" 10 && wait_gone "$DPID" 10; then
    if [ ! -e "$D/connectived.sock" ] && [ ! -e "$D/connectived.sock.pid" ]; then
      ok "frontend + daemon exited, endpoint removed"
    else
      bad "endpoint left behind"
    fi
  else
    bad "frontend or daemon still alive after SIGTERM"
  fi
fi
say

# --- 2. connected + SIGTERM ----------------------------------------------
APP_PID=""; DPID=""
say "[2/5] connected + SIGTERM"
D="$WORK/connected"
rm -rf "$D"; mkdir -p "$D"
if [ -x "$SINGBOX" ]; then
  read -r SS MIXED CLASH PROBE < <(free_ports 4 | paste -sd' ' -)
  start_ss "$D" "$SS"
  start_probe "$D" "$PROBE"
  write_settings "$D" "$SINGBOX" "$MIXED" "$CLASH" "$PROBE" false false
  sleep 0.5
  if start_app "$D"; then
    SID="$(add_ss_server "$D/connectived.sock" "$SS" T1)"
    RES="$(ipc "$D/connectived.sock" connection.connect "{\"serverId\":\"$SID\"}")"
    if printf '%s' "$RES" | grep -q '"connected"'; then
      kill -TERM "$APP_PID" 2>/dev/null
      if wait_gone "$APP_PID" 10 && wait_gone "$DPID" 10 && core_gone "$D"; then
        ok "connected tunnel + core + daemon exited"
      else
        bad "daemon/core survived a connected quit"
      fi
    else
      bad "could not reach connected state: $RES"
      say "  daemon log:"
      dump_core_logs "$D/connectived.sock" | sed 's/^/    /'
      say "  clash port $CLASH holders: $(ss -ltnp 2>/dev/null | grep ":$CLASH " || echo none)"
      say "  mixed port $MIXED holders: $(ss -ltnp 2>/dev/null | grep ":$MIXED " || echo none)"
    fi
  fi
else
  bad "sing-box not found; cannot run the connected scenario"
fi
say

# --- 3. connecting + SIGKILL ---------------------------------------------
APP_PID=""; DPID=""
say "[3/5] connecting + SIGKILL"
D="$WORK/connecting"
rm -rf "$D"; mkdir -p "$D"
if [ -x "$SINGBOX" ]; then
  read -r MIXED CLASH PROBE < <(free_ports 3 | paste -sd' ' -)
  start_probe "$D" "$PROBE"
  write_settings "$D" "$SINGBOX" "$MIXED" "$CLASH" "$PROBE" false false
  sleep 0.5
  if start_app "$D"; then
    # A non-routable endpoint keeps the machine in "connecting" until
    # the probe times out; kill the UI inside that window.
    B64="$(printf 'aes-128-gcm:connective-e2e-test' | base64 -w0)"
    LINK="ss://$B64@10.255.255.1:443#hang"
    ADD="$(CONNECTIVE_SOCK="$D/connectived.sock" python3 "$IPC" servers.add "{\"link\":\"$LINK\"}")"
    SID="$(printf '%s' "$ADD" | python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])')"
    ( CONNECTIVE_SOCK="$D/connectived.sock" python3 "$IPC" connection.connect "{\"serverId\":\"$SID\"}" >"$D/connect.out" 2>&1 ) &
    track "$!"
    sleep 0.8
    kill -9 "$APP_PID" 2>/dev/null
    if wait_gone "$DPID" 12 && core_gone "$D"; then
      ok "daemon + core exited after frontend SIGKILL while connecting"
    else
      bad "daemon/core survived a killed UI while connecting"
    fi
  fi
else
  bad "sing-box not found; cannot run the connecting scenario"
fi
say

# --- 4. disconnected + SIGKILL (last-client safety net) ------------------
APP_PID=""; DPID=""
say "[4/5] disconnected + SIGKILL"
D="$WORK/crash"
rm -rf "$D"; mkdir -p "$D"
if start_app "$D"; then
  kill -9 "$APP_PID" 2>/dev/null
  if wait_gone "$DPID" 10; then
    ok "daemon exited on the last-client grace after a crashed UI"
  else
    bad "daemon outlived a crashed UI"
  fi
fi
say

# --- 5. kill switch ON + SIGTERM -----------------------------------------
APP_PID=""; DPID=""
say "[5/5] kill switch ON + SIGTERM"
D="$WORK/killswitch"
rm -rf "$D"; mkdir -p "$D"
if [ -x "$SINGBOX" ]; then
  read -r SS MIXED CLASH PROBE < <(free_ports 4 | paste -sd' ' -)
  start_ss "$D" "$SS"
  start_probe "$D" "$PROBE"
  write_settings "$D" "$SINGBOX" "$MIXED" "$CLASH" "$PROBE" false true
  export FAKE_LOG="$D/helper.log"
  : >"$FAKE_LOG"
  export CONNECTIVE_HELPER_RUNNER="$FAKE"
  sleep 0.5
  start_app "$D" || true
  unset CONNECTIVE_HELPER_RUNNER
  if [ -n "$DPID" ] && kill -0 "$DPID" 2>/dev/null; then
    SID="$(add_ss_server "$D/connectived.sock" "$SS" T1)"
    RES="$(ipc "$D/connectived.sock" connection.connect "{\"serverId\":\"$SID\"}")"
    if printf '%s' "$RES" | grep -q '"connected"'; then
      kill -TERM "$APP_PID" 2>/dev/null
      if wait_gone "$APP_PID" 10 && wait_gone "$DPID" 10 && core_gone "$D"; then
        if grep -q 'killswitch-off' "$FAKE_LOG"; then
          ok "kill switch cleaned up on quit"
        else
          bad "quit did not run killswitch-off: $(cat "$FAKE_LOG" 2>/dev/null)"
        fi
      else
        bad "daemon/core survived a kill-switch quit"
      fi
    else
      bad "could not connect with kill switch ON: $RES"
      say "  daemon log:"
      dump_core_logs "$D/connectived.sock" | sed 's/^/    /'
    fi
  else
    bad "daemon did not start with the fake helper"
  fi
else
  bad "sing-box not found; cannot run the kill-switch scenario"
fi
say

say "== result: $PASS passed, $FAIL failed =="
[ "$FAIL" -eq 0 ]
