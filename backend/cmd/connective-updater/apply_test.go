package main

import (
	"archive/zip"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"testing"
	"time"

	"connective/backend/internal/update"
)

// zipTreeFiles zips the files under dir (relative paths) into a temp
// artifact and returns (zipPath, sha256hex).
func zipTreeFiles(t *testing.T, dir string) (string, string) {
	t.Helper()
	zipPath := filepath.Join(t.TempDir(), "full.zip")
	fh, err := os.Create(zipPath)
	if err != nil {
		t.Fatal(err)
	}
	zw := zip.NewWriter(fh)
	err = filepath.WalkDir(dir, func(p string, d os.DirEntry, err error) error {
		if err != nil || d.IsDir() {
			return err
		}
		rel, err := filepath.Rel(dir, p)
		if err != nil {
			return err
		}
		w, err := zw.Create(filepath.ToSlash(rel))
		if err != nil {
			return err
		}
		b, err := os.ReadFile(p)
		if err != nil {
			return err
		}
		_, err = w.Write(b)
		return err
	})
	if err != nil {
		t.Fatal(err)
	}
	if err := zw.Close(); err != nil {
		t.Fatal(err)
	}
	if err := fh.Close(); err != nil {
		t.Fatal(err)
	}
	raw, err := os.ReadFile(zipPath)
	if err != nil {
		t.Fatal(err)
	}
	sum := sha256.Sum256(raw)
	return zipPath, fmt.Sprintf("%x", sum)
}

// applyTree builds a fake assembled tree for version v.
func applyTree(t *testing.T, root, v string) {
	t.Helper()
	dir := filepath.Join(root, "versions", v)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	for _, n := range []string{"connective", "connectived", "connective-helper", "connective-updater", "sing-box"} {
		if err := os.WriteFile(filepath.Join(dir, n), []byte("x"), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	if isWindows() {
		for _, n := range []string{"connective.exe", "connectived.exe", "connective-helper.exe", "connective-updater.exe", "sing-box.exe", "wintun.dll"} {
			if err := os.WriteFile(filepath.Join(dir, n), []byte("x"), 0o755); err != nil {
				t.Fatal(err)
			}
		}
	}
}

// stubSmoke replaces the production daemon smoke check; err is what
// the stub reports (nil = healthy new tree).
func stubSmoke(t *testing.T, err error) {
	t.Helper()
	old := smokeCheck
	smokeCheck = func(string, string) error { return err }
	t.Cleanup(func() { smokeCheck = old })
}

// Full apply: no app running → activate + result ok + pointer flipped.
func TestApplyActivatesAndReports(t *testing.T) {
	stubSmoke(t, nil)
	oldWait := waitExit
	waitExit = func([]string, time.Duration) error { return nil }
	defer func() { waitExit = oldWait }()
	root := t.TempDir()
	applyTree(t, root, "9.9.9")
	res := filepath.Join(t.TempDir(), "result.json")
	err := run([]string{"apply", "--install-root", root, "--version", "9.9.9",
		"--result-file", res, "--wait-timeout", "5s"})
	if err != nil {
		t.Fatal(err)
	}
	in := &update.Installer{Root: root}
	if got := in.Current(); got != "9.9.9" {
		t.Fatalf("current = %q", got)
	}
	raw, err := os.ReadFile(res)
	if err != nil {
		t.Fatal(err)
	}
	var r struct {
		Version string `json:"version"`
		OK      bool   `json:"ok"`
	}
	if err := json.Unmarshal(raw, &r); err != nil {
		t.Fatal(err)
	}
	if !r.OK || r.Version != "9.9.9" {
		t.Fatalf("result = %s", string(raw))
	}
}

// Staged promotion: the updater copies the daemon-staged tree into
// the install root before activation (the daemon cannot write there).
func TestApplyPromotesStaged(t *testing.T) {
	stubSmoke(t, nil)
	oldWait := waitExit
	waitExit = func([]string, time.Duration) error { return nil }
	defer func() { waitExit = oldWait }()
	staged := filepath.Join(t.TempDir(), "versions", "9.9.9")
	applyTree(t, filepath.Dir(filepath.Dir(staged)), "9.9.9")
	zipPath, zipSHA := zipTreeFiles(t, staged)
	root := t.TempDir()
	res := filepath.Join(t.TempDir(), "result.json")
	err := run([]string{"apply", "--install-root", root, "--version", "9.9.9",
		"--staged-dir", staged, "--result-file", res, "--wait-timeout", "5s",
		"--artifact", zipPath, "--artifact-sha256", zipSHA, "--artifact-kind", "full"})
	if err != nil {
		t.Fatal(err)
	}
	in := &update.Installer{Root: root}
	if got := in.Current(); got != "9.9.9" {
		t.Fatalf("current = %q", got)
	}
	raw, err := os.ReadFile(res)
	if err != nil {
		t.Fatal(err)
	}
	var r struct {
		Version string `json:"version"`
		OK      bool   `json:"ok"`
	}
	if err := json.Unmarshal(raw, &r); err != nil {
		t.Fatal(err)
	}
	if !r.OK || r.Version != "9.9.9" {
		t.Fatalf("result = %s", string(raw))
	}
}

// Linux full releases through 6.1.0 wrapped the tree in a version
// directory. Verification must use the same paths as assembly.
func TestVerifyAssembledFullArchive(t *testing.T) {
	for _, layout := range []string{"flat", "versioned"} {
		t.Run(layout, func(t *testing.T) {
			root := t.TempDir()
			applyTree(t, root, "6.1.0")
			src := filepath.Join(root, "versions", "6.1.0")
			if layout == "versioned" {
				src = filepath.Dir(src)
			}
			archive, digest := zipTreeFiles(t, src)
			in := update.Installer{Root: t.TempDir()}
			staged, err := in.Assemble(t.Context(), "6.1.0", archive, update.ArtifactFull, nil)
			if err != nil {
				t.Fatal(err)
			}
			verify := func() error { return verifyStagedTree(staged, archive, digest, update.ArtifactFull) }
			if err := verify(); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(filepath.Join(staged, "connective-helper"), []byte("changed"), 0o755); err != nil {
				t.Fatal(err)
			}
			if verify() == nil {
				t.Fatal("accepted changed helper")
			}
		})
	}
}

func TestVerifySingleDirectoryDeltaKeepsDirectory(t *testing.T) {
	staged := t.TempDir()
	data := filepath.Join(staged, "data")
	if err := os.Mkdir(data, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(data, "icudtl.dat"), []byte("data"), 0o644); err != nil {
		t.Fatal(err)
	}
	archive, digest := zipTreeFiles(t, staged)
	if err := verifyStagedTree(staged, archive, digest, update.ArtifactDelta); err != nil {
		t.Fatal(err)
	}
	// Generated deltas also carry a file listing consumed during assembly.
	listing := filepath.Join(staged, update.DeltaListingName)
	if err := os.WriteFile(listing, []byte("data/icudtl.dat\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	archive, digest = zipTreeFiles(t, staged)
	if err := os.Remove(listing); err != nil {
		t.Fatal(err)
	}
	if err := verifyStagedTree(staged, archive, digest, update.ArtifactDelta); err != nil {
		t.Fatal(err)
	}
}

// A staged tree tampered with after download (content swapped
// during the app-close window) must be refused before promotion.
func TestApplyRejectsTamperedStagedTree(t *testing.T) {
	stubSmoke(t, nil)
	oldWait := waitExit
	waitExit = func([]string, time.Duration) error { return nil }
	defer func() { waitExit = oldWait }()
	staged := filepath.Join(t.TempDir(), "versions", "9.9.9")
	applyTree(t, filepath.Dir(filepath.Dir(staged)), "9.9.9")
	zipPath, zipSHA := zipTreeFiles(t, staged)
	// Tamper AFTER the artifact was verified/zipped.
	if err := os.WriteFile(filepath.Join(staged, "connectived"), []byte("evil"), 0o755); err != nil {
		t.Fatal(err)
	}
	root := t.TempDir()
	res := filepath.Join(t.TempDir(), "result.json")
	err := run([]string{"apply", "--install-root", root, "--version", "9.9.9",
		"--staged-dir", staged, "--result-file", res, "--wait-timeout", "5s",
		"--artifact", zipPath, "--artifact-sha256", zipSHA, "--artifact-kind", "full"})
	if err == nil {
		t.Fatal("tampered staged tree must be refused")
	}
	if _, serr := os.Stat(filepath.Join(root, "versions", "9.9.9")); !os.IsNotExist(serr) {
		t.Fatalf("tampered tree must not be promoted (stat err=%v)", serr)
	}
}

// A withdrawn pending contract (user pressed Cancel while the
// updater waits) must abort the apply without writing a result.
func TestApplyAbortsOnCancelledPending(t *testing.T) {
	stubSmoke(t, nil)
	oldWait := waitExit
	waitExit = func([]string, time.Duration) error { return nil }
	defer func() { waitExit = oldWait }()
	root := t.TempDir()
	applyTree(t, root, "9.9.9")
	pending := filepath.Join(t.TempDir(), "pending.json") // never created = cancelled
	res := filepath.Join(t.TempDir(), "result.json")
	err := run([]string{"apply", "--install-root", root, "--version", "9.9.9",
		"--result-file", res, "--wait-timeout", "5s", "--pending-file", pending})
	if !errors.Is(err, errUpdaterCancelled) {
		t.Fatalf("cancelled apply err = %v, want errUpdaterCancelled", err)
	}
	if _, serr := os.Stat(res); !os.IsNotExist(serr) {
		t.Fatal("cancelled apply must not write a result")
	}
	in := &update.Installer{Root: root}
	if got := in.Current(); got != "" {
		t.Fatalf("cancelled apply must not activate, current=%q", got)
	}
}

// Missing tree must fail with a failed result (never a silent hang).
func TestApplyMissingTreeFails(t *testing.T) {
	stubSmoke(t, nil)
	oldWait := waitExit
	waitExit = func([]string, time.Duration) error { return nil }
	defer func() { waitExit = oldWait }()
	root := t.TempDir()
	res := filepath.Join(t.TempDir(), "result.json")
	err := run([]string{"apply", "--install-root", root, "--version", "9.9.9",
		"--result-file", res, "--wait-timeout", "1s"})
	if err == nil {
		t.Fatal("expected error for missing tree")
	}
	raw, err := os.ReadFile(res)
	if err != nil {
		t.Fatal(err)
	}
	var r struct {
		OK    bool   `json:"ok"`
		Error string `json:"error"`
	}
	if err := json.Unmarshal(raw, &r); err != nil {
		t.Fatal(err)
	}
	if r.OK || r.Error == "" {
		t.Fatalf("result = %s", string(raw))
	}
}

// A new tree that fails the health smoke must roll back to the
// previous version and report failure — never a success announcement
// for a build that cannot start.
func TestApplySmokeFailureRollsBack(t *testing.T) {
	stubSmoke(t, errSmokeBoom)
	oldWait := waitExit
	waitExit = func([]string, time.Duration) error { return nil }
	defer func() { waitExit = oldWait }()
	root := t.TempDir()
	applyTree(t, root, "1.0.0")
	applyTree(t, root, "9.9.9")
	in := &update.Installer{Root: root}
	if _, err := in.Activate("1.0.0"); err != nil {
		t.Fatal(err)
	}
	res := filepath.Join(t.TempDir(), "result.json")
	err := run([]string{"apply", "--install-root", root, "--version", "9.9.9",
		"--result-file", res, "--wait-timeout", "5s"})
	if err == nil {
		t.Fatal("expected health-check failure")
	}
	if got := in.Current(); got != "1.0.0" {
		t.Fatalf("current after smoke rollback = %q, want 1.0.0", got)
	}
	raw, rerr := os.ReadFile(res)
	if rerr != nil {
		t.Fatal(rerr)
	}
	var r struct {
		OK bool `json:"ok"`
	}
	if err := json.Unmarshal(raw, &r); err != nil {
		t.Fatal(err)
	}
	if r.OK {
		t.Fatalf("failed health check must not report ok: %s", string(raw))
	}
}

var errSmokeBoom = errors.New("smoke: new connectived exited early")

// waitForNames honors scripted aliveness and times out honestly.
func TestWaitForNames(t *testing.T) {
	calls := 0
	err := waitForNames(func([]string) bool {
		calls++
		return calls < 2
	}, []string{"x"}, 10*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	if calls != 2 {
		t.Fatalf("calls = %d", calls)
	}
	err = waitForNames(func([]string) bool { return true }, []string{"x"}, 10*time.Millisecond)
	if err == nil {
		t.Fatal("expected timeout")
	}
}
