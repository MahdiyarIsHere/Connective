//go:build !windows

package platform

import (
	"slices"
	"testing"
)

func TestHelperRunnerOverride(t *testing.T) {
	t.Setenv("CONNECTIVE_HELPER_RUNNER", "")
	if HelperRunnerOverride() != nil || !slices.Equal(HelperRunner(), []string{"/usr/bin/pkexec"}) {
		t.Fatal("expected system polkit runner")
	}
	t.Setenv("CONNECTIVE_HELPER_RUNNER", "sudo -n")
	if r := HelperRunnerOverride(); !slices.Equal(r, []string{"sudo", "-n"}) {
		t.Fatalf("got %v", r)
	}
}
