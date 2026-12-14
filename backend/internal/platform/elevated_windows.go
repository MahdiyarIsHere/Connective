package platform

import (
	"context"
	"fmt"
	"os"
	"strings"
)

// IsElevated reports whether the process runs with administrative
// rights. `fltmc` (filter-manager control) succeeds only elevated and
// needs no arguments; anything else — including its absence — reads as
// non-elevated (fail safe: we prompt rather than assume).
func IsElevated() bool {
	out, err := OsRunner{}.Run(context.Background(), "fltmc")
	if err != nil {
		return false
	}
	return !strings.Contains(out, "Access is denied")
}

// HelperRunner returns the elevation prefix. There is no pkexec/sudo
// on Windows: elevation goes through a UAC prompt via PowerShell's
// Start-Process -Verb RunAs -Wait, which shows the standard consent UI
// for the exact helper binary and arguments (never a shell string).
// Tests override via CONNECTIVE_HELPER_RUNNER (split on spaces).
func HelperRunner() []string {
	if v := os.Getenv("CONNECTIVE_HELPER_RUNNER"); v != "" {
		return splitFields(v)
	}
	// Placeholder elements replaced per-invocation by ElevateCommand.
	return []string{"powershell", "-NoProfile", "-Command"}
}

// HelperRunnerOverride returns the explicit CONNECTIVE_HELPER_RUNNER
// prefix, or nil for the normal per-action UAC flow on Windows.
func HelperRunnerOverride() []string {
	if v := os.Getenv("CONNECTIVE_HELPER_RUNNER"); v != "" {
		return splitFields(v)
	}
	return nil
}

// psQuote single-quotes one PowerShell argument (a PowerShell string
// literal: embedded quotes are doubled, nothing else is escaped).
func psQuote(s string) string {
	return "'" + strings.ReplaceAll(s, "'", "''") + "'"
}

// winQuote quotes one argument for a Windows command line using
// CommandLineToArgvW rules. Start-Process joins -ArgumentList elements
// with bare spaces WITHOUT re-quoting, so each element must be
// pre-quoted or a path with spaces ("C:\Program Files\...") splits
// into two argv entries. Same helper as internal/update's spawn path.
func winQuote(s string) string {
	if s != "" && !strings.ContainsAny(s, " \t\"") {
		return s
	}
	var b strings.Builder
	b.WriteByte('"')
	var slashes int
	flush := func(n int) { b.WriteString(strings.Repeat(`\`, n)) }
	for i := 0; i < len(s); i++ {
		switch s[i] {
		case '\\':
			slashes++
		case '"':
			flush(slashes*2 + 1)
			b.WriteByte('"')
			slashes = 0
		default:
			flush(slashes)
			slashes = 0
			b.WriteByte(s[i])
		}
	}
	flush(slashes * 2)
	b.WriteByte('"')
	return b.String()
}

// ElevateCommand builds the PowerShell elevation invocation for an
// already-validated helper path and argument list.
//
// Binding rules that make this correct (Start-Process): -FilePath is
// the only positional parameter — the helper path must be bound by
// name; -ArgumentList must receive ONE pre-quoted (CommandLineToArgvW)
// string because Start-Process joins elements with spaces without
// re-quoting; and the child's exit code must be propagated explicitly
// (exit $p.ExitCode) or powershell exits 0 even when the helper
// failed — which previously made killswitch-on look successful while
// nothing was applied (silent fail-open).
func ElevateCommand(helper string, args []string) (string, []string) {
	ps := fmt.Sprintf("$p = Start-Process -FilePath %s", psQuote(helper))
	if len(args) > 0 {
		quoted := make([]string, 0, len(args))
		for _, a := range args {
			quoted = append(quoted, winQuote(a))
		}
		ps += fmt.Sprintf(" -ArgumentList %s", psQuote(strings.Join(quoted, " ")))
	}
	ps += " -Verb RunAs -PassThru -WindowStyle Hidden; $p.WaitForExit(); exit $p.ExitCode"
	return "powershell", []string{"-NoProfile", "-NonInteractive", "-WindowStyle", "Hidden", "-Command", ps}
}

// HelperExeName is the helper binary filename.
func HelperExeName() string { return "connective-helper.exe" }

// CoreExeName is the core binary filename.
func CoreExeName() string { return "sing-box.exe" }
