// Debug diagnostics for the Android debug prototype APK.
//
// This file owns everything the on-device investigation needs from the
// Go side: build identification, secret-safe redaction, the log drain
// Kotlin polls, and failure-context formatting. Production behavior is
// untouched: these are additive observations, never alternate logic.
//
// Privacy contract (hard rule): nothing here may emit secrets —
// UUIDs, passwords, keys, tokens, subscription credentials, auth
// headers, raw configs. Metadata (protocol, host, port, display name,
// counts, timings) is safe and is what gets logged.
package mobile

import (
	"encoding/json"
	"fmt"
	"net/url"
	"runtime"
	"strings"
	"time"

	"connective/backend/internal/connection"
	"connective/backend/internal/logging"
	"connective/backend/internal/servers"
)

// Build metadata. Defaults are compiled in; scripts/gen-android-debug-meta.sh
// overwrites the unknowns at build time from git + the toolchain so every
// diagnostics report identifies its exact APK.
var (
	DebugAppVersion  = "6.0.0"
	DebugFlavor      = "android"
	DebugGitCommit   = "unknown"
	DebugBuildTime   = "unknown"
	DebugSingBox     = "1.14.9"
	DebugMinSdk      = 26
	DebugTargetSdk   = 34
	DebugFlutter     = "unknown"
	DebugAndroidGrad = "unknown"
)

// DebugMeta is the JSON object behind engine method "debug.info".
type DebugMeta struct {
	AppVersion  string `json:"appVersion"`
	Flavor      string `json:"flavor"`
	GitCommit   string `json:"gitCommit"`
	BuildTime   string `json:"buildTime"`
	GoVersion   string `json:"goVersion"`
	SingBox     string `json:"singBox"`
	MinSdk      int    `json:"minSdk"`
	TargetSdk   int    `json:"targetSdk"`
	Flutter     string `json:"flutter"`
	AndroidGrad string `json:"androidGradlePlugin"`
}

// DebugInfo returns the build identification object as JSON. Kotlin
// merges it with runtime values (package, versionCode, API level, ABI,
// VPN permission state) for the "debug.info" channel method.
func (e *Engine) DebugInfo() string {
	return mustJSON(DebugMeta{
		AppVersion:  DebugAppVersion,
		Flavor:      DebugFlavor,
		GitCommit:   DebugGitCommit,
		BuildTime:   DebugBuildTime,
		GoVersion:   runtime.Version(),
		SingBox:     DebugSingBox,
		MinSdk:      DebugMinSdk,
		TargetSdk:   DebugTargetSdk,
		Flutter:     DebugFlutter,
		AndroidGrad: DebugAndroidGrad,
	})
}

// debugLogEntry is one drained log line for Kotlin. Level uses the
// logging package numbering (0=DEBUG..3=ERROR); comp is always "Go".
type debugLogEntry struct {
	Ts    int64  `json:"ts"`
	Level int    `json:"level"`
	Comp  string `json:"comp"`
	Msg   string `json:"msg"`
}

// DrainLogs returns engine log entries appended since the last drain
// as a JSON array, oldest first. Kotlin polls this (~500ms while the
// event channel is live) and persists every line to the session file.
// An empty array means nothing new — never an error.
func (e *Engine) DrainLogs() string {
	// Atomic read+advance: Kotlin used to drain from TWO threads
	// (2s background + 500ms poll), and both could read the same
	// cursor window before either advanced it — every line was
	// persisted twice. The mutex makes each batch single-owner;
	// Kotlin now also drains from one owner (bug30).
	e.logCursorMu.Lock()
	defer e.logCursorMu.Unlock()
	entries, cursor := e.log.Since(e.logCursor)
	e.logCursor = cursor
	out := make([]debugLogEntry, 0, len(entries))
	for _, en := range entries {
		out = append(out, debugLogEntry{
			Ts:    en.At.UnixMilli(),
			Level: int(en.Level),
			Comp:  "Go",
			Msg:   en.Message,
		})
	}
	return mustJSON(out)
}

// serverSummary renders safe server metadata for logs: protocol, host,
// port, display name. Never credentials.
func serverSummary(s *servers.Server) string {
	if s == nil {
		return "none"
	}
	return fmt.Sprintf("protocol=%s host=%s port=%d name=%q",
		s.Protocol, s.Address, s.Port, logging.Redact(s.DisplayName()))
}

// secretKeys are sing-box config keys whose values must never reach
// logs, matched case-insensitively on the exact key name.
var secretKeys = map[string]bool{
	"uuid": true, "password": true, "token": true, "secret": true,
	"private_key": true, "privatekey": true, "psk": true,
	"access_token": true, "auth": true, "authorization": true,
	"client_id": true, "client_secret": true,
}

// RedactConfigJSON parses generated sing-box JSON and masks secret
// values recursively, returning pretty JSON safe for diagnostics. If
// parsing fails it returns a non-empty placeholder describing the
// shape — never the raw bytes (they contain secrets by construction).
func RedactConfigJSON(raw []byte) string {
	var v any
	if err := json.Unmarshal(raw, &v); err != nil {
		return fmt.Sprintf("<unparsable config, %d bytes>", len(raw))
	}
	mask(v)
	out, err := json.MarshalIndent(v, "", "  ")
	if err != nil {
		return "<config redact marshal failed>"
	}
	return string(out)
}

func mask(v any) {
	switch t := v.(type) {
	case map[string]any:
		for k, val := range t {
			if secretKeys[strings.ToLower(k)] {
				t[k] = "REDACTED"
				continue
			}
			mask(val)
		}
	case []any:
		for _, val := range t {
			mask(val)
		}
	}
}

// configSummary returns one safe line describing a generated config:
// outbound count by type, TUN/DNS/split posture. Full (redacted) JSON
// is logged separately at DEBUG.
func configSummary(raw []byte) string {
	var cfg struct {
		Outbounds []struct {
			Type string `json:"type"`
		} `json:"outbounds"`
		Inbounds []struct {
			Type string `json:"type"`
			Tag  string `json:"tag"`
		} `json:"inbounds"`
		DNS struct {
			Final string `json:"final"`
		} `json:"dns"`
		Route struct {
			Final string `json:"final"`
		} `json:"route"`
	}
	if err := json.Unmarshal(raw, &cfg); err != nil {
		return fmt.Sprintf("<unparsable config, %d bytes>", len(raw))
	}
	types := map[string]int{}
	for _, o := range cfg.Outbounds {
		types[o.Type]++
	}
	inb := []string{}
	for _, i := range cfg.Inbounds {
		inb = append(inb, i.Type+"/"+i.Tag)
	}
	return fmt.Sprintf("bytes=%d outbounds=%v inbounds=%v dnsFinal=%s routeFinal=%s",
		len(raw), types, inb, cfg.DNS.Final, cfg.Route.Final)
}

// RedactURL keeps scheme://host for subscription/endpoint URLs and
// drops userinfo, path, query and fragment (where tokens live).
// Unparseable input yields a fixed placeholder, never the raw string.
func RedactURL(raw string) string {
	u, err := url.Parse(raw)
	if err != nil || u.Host == "" {
		return "<unparseable-url>"
	}
	if u.Scheme == "" {
		return "<url-without-scheme>"
	}
	return fmt.Sprintf("%s://%s/...", u.Scheme, u.Host)
}

// failContext formats the aggressive failure record the debug build
// requires: previous/current state, TUN/libbox/verification flags,
// and whether a human asked for this.
// prevStateOf reads the last state-machine edge safely: the health
// loop also drives transitions, while failContext runs under connMu.
func (e *Engine) prevStateOf() connection.State {
	if v, ok := e.prevState.Load().(connection.State); ok {
		return v
	}
	return connection.StDisconnected
}

func (e *Engine) failContext(op string, err error, userInitiated bool) string {
	return fmt.Sprintf("op=%s prevState=%s state=%s tunEstablished=%v libboxRunning=%v verifySucceeded=%v userInitiated=%v err=%v",
		op, e.prevStateOf(), e.machine.State(), e.tunEstablished, e.libboxRunning,
		e.verifySucceeded, userInitiated, err)
}

// stateLine formats machine transitions exactly as the diagnostics
// viewer shows them: "STATE: old -> new (reason)".
func stateLine(ev connection.Event) string {
	if ev.Server != "" {
		return fmt.Sprintf("STATE: %s -> %s reason=%q server=%s",
			ev.From, ev.To, ev.Reason, ev.Server)
	}
	return fmt.Sprintf("STATE: %s -> %s reason=%q", ev.From, ev.To, ev.Reason)
}

// since formats a duration in ms for log lines.
func since(t time.Time) int64 { return time.Since(t).Milliseconds() }
