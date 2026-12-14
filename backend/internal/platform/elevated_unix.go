//go:build !windows

package platform

import "os"

// IsElevated reports whether the process runs privileged (root).
func IsElevated() bool { return os.Geteuid() == 0 }

// HelperRunner returns the elevation prefix. Default is pkexec
// (interactive polkit prompt). Tests override via
// CONNECTIVE_HELPER_RUNNER, e.g. "sudo -n", after caching credentials.
func HelperRunner() []string {
	if r := HelperRunnerOverride(); len(r) > 0 {
		return r
	}
	return []string{"/usr/bin/pkexec"}
}

// HelperRunnerOverride returns the explicit CONNECTIVE_HELPER_RUNNER
// prefix, or nil for the normal flow (polkit on Linux,
// per-action UAC on Windows). Tests set it to a non-interactive runner
// ("sudo -n") so helper calls never block on a prompt.
func HelperRunnerOverride() []string {
	if v := os.Getenv("CONNECTIVE_HELPER_RUNNER"); v != "" {
		return splitFields(v)
	}
	return nil
}

// HelperExeName is the helper binary filename.
func HelperExeName() string { return "connective-helper" }

// CoreExeName is the core binary filename.
func CoreExeName() string { return "sing-box" }
