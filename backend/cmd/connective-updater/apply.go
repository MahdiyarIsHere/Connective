package main

import (
	"archive/zip"
	"crypto/sha256"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"time"

	"connective/backend/internal/update"
)

// errUpdaterCancelled: the user withdrew the pending contract
// (daemon Cancel removes pending.json). Returned WITHOUT writing a
// result.json: a cancel must not announce as an install failure at
// next boot, and the daemon already knows it cancelled.
var errUpdaterCancelled = fmt.Errorf("update cancelled by user")

// appNames are the processes that must be gone before activation
// (the updater itself is connective-updater and never matches).
func appNames() []string {
	if isWindows() {
		return []string{"connective.exe", "connectived.exe"}
	}
	return []string{"connective", "connectived"}
}

// requiredTreeFiles must exist in an assembled tree before it may be
// activated (guards against truncated/corrupt assemblies bricking the
// next start; content was hash-verified at download).
func requiredTreeFiles() []string {
	return update.RequiredTreeFiles()
}

func runApply(fs *flag.FlagSet, args []string) error {
	root := fs.String("install-root", "", "versioned install root")
	version := fs.String("version", "", "target version (must be assembled)")
	staged := fs.String("staged-dir", "", "assembled versions/<ver> tree to promote (daemon staging)")
	launch := fs.String("launch", "", "new binary to launch after activation")
	health := fs.Duration("health-timeout", 60*time.Second, "new-version health deadline")
	resultFile := fs.String("result-file", "", "report path (JSON) for the next app boot")
	waitTO := fs.Duration("wait-timeout", 15*time.Minute, "how long to wait for the app to close")
	pendingFile := fs.String("pending-file", "", "daemon pending contract; its disappearance = user cancel")
	artifact := fs.String("artifact", "", "download-verified artifact zip to re-verify the staged tree against")
	artifactSHA := fs.String("artifact-sha256", "", "expected SHA256 of the artifact zip")
	artifactKind := fs.String("artifact-kind", "", "artifact kind: full|delta")
	// Defined BEFORE parsing: a flag parse failure must still report
	// through result.json, otherwise the boot sees "pending with no
	// result" and silently clears it — the failure vanishes.
	fail := func(err error) error {
		if *resultFile != "" {
			_ = update.WriteResult(*resultFile, *version, false, err.Error(), "")
		}
		return err
	}
	if err := fs.Parse(args); err != nil {
		return fail(err)
	}
	if *root == "" || *version == "" {
		return fail(fmt.Errorf("install-root and version are required"))
	}
	in := &update.Installer{Root: *root, HealthTimeout: *health}

	// cancelled reports the user withdrew the contract (daemon
	// Cancel removes pending.json). Checked during the app-close
	// wait and at every phase boundary: previously Cancel only
	// removed the file and the detached updater activated anyway.
	cancelled := func() bool {
		if *pendingFile == "" {
			return false
		}
		_, err := os.Stat(*pendingFile)
		return os.IsNotExist(err)
	}
	if cancelled() {
		return errUpdaterCancelled
	}

	// 1. The app must be closed: locked files (Windows) and the live
	// tree cannot be replaced underneath it. The wait runs in a
	// goroutine so a cancel landing mid-wait (up to 15 minutes)
	// aborts promptly instead of only after the app closes.
	waitDone := make(chan error, 1)
	go func() { waitDone <- waitExit(appNames(), *waitTO) }()
waitLoop:
	for {
		select {
		case err := <-waitDone:
			if err != nil {
				return fail(fmt.Errorf("app did not close for install: %w", err))
			}
			break waitLoop
		case <-time.After(2 * time.Second):
			if cancelled() {
				return errUpdaterCancelled
			}
		}
	}
	if cancelled() {
		return errUpdaterCancelled
	}
	// 2. Promote the daemon-staged tree into the install root (the
	// daemon cannot write here itself). Already-in-place trees and
	// older contracts without a staged dir skip straight through.
	if *staged != "" {
		// Re-verify BEFORE promoting as the elevated user: the
		// staged tree sat in a user-writable data dir across the
		// app-close window; promote only content cryptographically
		// tied to the download-verified artifact.
		if *artifact == "" || *artifactSHA == "" {
			return fail(fmt.Errorf("refusing to promote staged tree without artifact verification inputs"))
		}
		if err := verifyStagedTree(*staged, *artifact, *artifactSHA, *artifactKind); err != nil {
			return fail(fmt.Errorf("staged tree verification: %w", err))
		}
		if cancelled() {
			return errUpdaterCancelled
		}
		if err := update.PromoteStaged(*staged, *root, *version); err != nil {
			return fail(err)
		}
		// The copy is in place now: drop the daemon's staging copy so
		// successful updates do not accumulate full trees under the
		// data dir (nothing else ever cleaned it).
		defer os.RemoveAll(*staged)
	}
	// 2. Sanity: never activate a partial tree.
	if err := checkTree(*root, *version); err != nil {
		return fail(err)
	}
	// 3. Atomic activation (+ Windows pointer/shortcuts). Windows
	// current.txt flips FIRST (it is the authoritative pointer
	// there); symlink activation is best-effort on Windows (may
	// lack symlink privilege). A shortcut-rewrite failure after
	// activation must NOT poison the result: the update HAS
	// activated — report success and warn, or the next boot
	// announces failure for a working new version.
	// Capture the outgoing version BEFORE flipping current.txt:
	// Activate derives the rollback anchor from the current symlink
	// or ReadCurrentTxt, but on a symlink-less Windows install the
	// pointer is already OUR target by the time Activate runs, so
	// the anchor was silently lost (prev="") and Rollback had
	// nothing distinct to roll back to.
	var preFlipPrev string
	if isWindows() {
		preFlipPrev = update.ReadCurrentTxt(*root)
		if err := update.WriteCurrentTxt(*root, *version); err != nil {
			return fail(err)
		}
	}
	prev, err := in.Activate(*version)
	if err != nil {
		return fail(err)
	}
	if isWindows() && preFlipPrev != "" && preFlipPrev != *version {
		_ = update.WritePreviousTxt(*root, preFlipPrev)
		if prev == "" {
			prev = preFlipPrev
		}
	}
	if isWindows() {
		if err := rewriteShortcuts(*root, *version); err != nil {
			fmt.Fprintf(os.Stderr, "warning: shortcut rewrite failed after activation: %v\n", err)
		}
	}
	fmt.Printf("activated %s (previous %s)\n", *version, prev)

	// 4. Health before reporting success: smoke-run the new tree's
	// daemon (see smoke_unix.go). A tree that cannot start rolls back
	// to the previous version HERE — after activation the broken build
	// may never boot far enough to roll itself back, and a success
	// result written before the check would announce "updated" for a
	// dead install.
	if err := smokeCheck(*root, *version); err != nil {
		if _, rerr := in.Rollback(); rerr != nil {
			return fail(fmt.Errorf("health check failed: %v (rollback also failed: %v)", err, rerr))
		}
		return fail(fmt.Errorf("health check failed, rolled back: %w", err))
	}
	// 4b. Self-update the updater binary: the daemon spawns
	// <root>/updater/connective-updater(.exe) — without copying the
	// new tree's updater there, every future update keeps running
	// the ORIGINAL updater forever (its own copy in versions/<ver>
	// is never the spawned one). Failure is non-fatal: the update
	// itself activated and passed health; log loudly.
	if err := selfUpdateUpdater(*root, *version); err != nil {
		fmt.Fprintf(os.Stderr, "warning: updater self-update failed (next update will reuse this updater): %v\n", err)
	}
	// 5. Optional launch + health (tests/future). Production never
	// launches the GUI from this privileged process (no elevated GUI,
	// no display assumptions); the daemon smoke above is the gate.
	if *launch != "" {
		if err := launchAndCheck(in, *launch, *version); err != nil {
			return fail(err)
		}
	}
	if err := update.WriteResult(*resultFile, *version, true, "", prev); *resultFile != "" && err != nil {
		return fmt.Errorf("report result: %w", err)
	}
	return nil
}

// checkTree verifies the assembled version dir holds the required
// executables (present + executable on unix).
func checkTree(root, version string) error {
	dir, err := (&update.Installer{Root: root}).VersionDir(version)
	if err != nil {
		return err
	}
	for _, name := range requiredTreeFiles() {
		p := filepath.Join(dir, name)
		st, err := os.Stat(p)
		if err != nil || st.IsDir() {
			return fmt.Errorf("update: assembled %s missing %s", version, name)
		}
		if !isWindows() && st.Mode().Perm()&0o111 == 0 {
			return fmt.Errorf("update: assembled %s not executable: %s", version, name)
		}
	}
	return nil
}

func isWindows() bool { return runtime.GOOS == "windows" }

// verifyStagedTree re-verifies the daemon-assembled staged tree
// against the download-verified artifact zip: the zip hash must
// match wantSHA, and every zip file entry must exist in the staged
// tree as a REGULAR file (never a symlink) with identical content.
// For full artifacts the staged tree must contain NOTHING beyond
// the zip's files (extra files = tampering); for deltas only the
// entries the delta carries are checked (the rest of the tree is
// the already-installed base).
func verifyStagedTree(stagedDir, artifactPath, wantSHA, kind string) error {
	if err := update.VerifySHA256(artifactPath, wantSHA); err != nil {
		return err
	}
	zr, err := zip.OpenReader(artifactPath)
	if err != nil {
		return fmt.Errorf("open artifact: %w", err)
	}
	defer zr.Close()
	var strip string
	if kind == update.ArtifactFull {
		strip = update.FullZipPrefix(zr.File)
	}
	zipFiles := map[string]bool{}
	for _, f := range zr.File {
		if kind == update.ArtifactDelta && f.Name == update.DeltaListingName {
			continue // The applier consumes this metadata without extracting it.
		}
		name, err := update.StagedZipName(f.Name, strip)
		if err != nil {
			return err
		}
		if name == "" && f.FileInfo().IsDir() {
			continue
		}
		rel := filepath.Clean(name)
		if rel == "." || !filepath.IsLocal(rel) {
			return fmt.Errorf("unsafe artifact entry %q", f.Name)
		}
		if f.FileInfo().IsDir() {
			continue
		}
		zipFiles[rel] = true
		target := filepath.Join(stagedDir, rel)
		st, err := os.Lstat(target)
		if err != nil {
			return fmt.Errorf("staged tree missing %s: %w", rel, err)
		}
		if st.Mode()&os.ModeSymlink != 0 || !st.Mode().IsRegular() {
			return fmt.Errorf("staged %s is not a regular file", rel)
		}
		rc, err := f.Open()
		if err != nil {
			return err
		}
		want, err := hashStream(rc)
		_ = rc.Close()
		if err != nil {
			return err
		}
		got, err := hashFile(target)
		if err != nil {
			return err
		}
		if want != got {
			return fmt.Errorf("staged %s content does not match artifact", rel)
		}
	}
	if kind == update.ArtifactFull {
		err := filepath.WalkDir(stagedDir, func(p string, d os.DirEntry, err error) error {
			if err != nil {
				return err
			}
			if d.IsDir() {
				return nil
			}
			rel, err := filepath.Rel(stagedDir, p)
			if err != nil {
				return err
			}
			if d.Type()&os.ModeSymlink != 0 {
				return fmt.Errorf("staged %s is a symlink", rel)
			}
			if !zipFiles[rel] {
				return fmt.Errorf("staged %s not present in artifact (possible tampering)", rel)
			}
			return nil
		})
		if err != nil {
			return err
		}
	}
	return nil
}

func hashStream(r io.Reader) (string, error) {
	h := sha256.New()
	if _, err := io.Copy(h, r); err != nil {
		return "", err
	}
	return fmt.Sprintf("%x", h.Sum(nil)), nil
}

func hashFile(path string) (string, error) {
	f, err := os.Open(path)
	if err != nil {
		return "", err
	}
	defer f.Close()
	return hashStream(f)
}

// updaterExeName is this platform's updater binary filename.
func updaterExeName() string {
	if isWindows() {
		return "connective-updater.exe"
	}
	return "connective-updater"
}

// selfUpdateUpdater copies the new tree's updater binary into
// <root>/updater/, where the daemon spawns it from. On Windows the
// running executable cannot be overwritten, so it is renamed aside
// first (the OS allows renaming a running exe), the new binary is
// put in place, and the aside copy is removed; on failure the aside
// copy is renamed back. On unix a tmp+rename replaces atomically.
func selfUpdateUpdater(root, version string) error {
	in := &update.Installer{Root: root}
	dir, err := in.VersionDir(version)
	if err != nil {
		return err
	}
	name := updaterExeName()
	src := filepath.Join(dir, name)
	dst := filepath.Join(root, "updater", name)
	if st, err := os.Stat(src); err != nil || st.IsDir() {
		return fmt.Errorf("new tree updater binary missing: %v", err)
	}
	if resolvedSrc, err := filepath.EvalSymlinks(src); err == nil {
		if resolvedDst, err := filepath.EvalSymlinks(dst); err == nil && resolvedSrc == resolvedDst {
			return nil // already the spawned binary (same-tree run)
		}
	}
	data, err := os.ReadFile(src)
	if err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(dst), 0o755); err != nil {
		return err
	}
	tmp := dst + ".new"
	if err := os.WriteFile(tmp, data, 0o755); err != nil {
		return err
	}
	cleanupTmp := func() { _ = os.Remove(tmp) }
	if !isWindows() {
		if err := os.Rename(tmp, dst); err != nil {
			cleanupTmp()
			return err
		}
		return nil
	}
	old := dst + ".old"
	_ = os.Remove(old)
	moved := false
	if _, err := os.Stat(dst); err == nil {
		if err := os.Rename(dst, old); err != nil {
			cleanupTmp()
			return fmt.Errorf("rename running updater aside: %w", err)
		}
		moved = true
	}
	if err := os.Rename(tmp, dst); err != nil {
		cleanupTmp()
		if moved {
			_ = os.Rename(old, dst) // restore the working updater
		}
		return fmt.Errorf("install new updater: %w", err)
	}
	if moved {
		_ = os.Remove(old)
	}
	return nil
}
