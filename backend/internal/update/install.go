package update

import (
	"archive/zip"
	"context"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"time"
)

// openZip opens a full-artifact bundle (a zip of the target tree).
func openZip(src string) (*zip.ReadCloser, error) {
	zr, err := zip.OpenReader(src)
	if err != nil {
		return nil, fmt.Errorf("update: bad full artifact: %w", err)
	}
	return zr, nil
}

// Versioned layout (target model; coexists with the RPM, see
// docs/UPDATE_ARCHITECTURE.md):
//
//	<root>/
//	  versions/0.2.0/…   installed trees (never mutated in place)
//	  versions/0.2.1/…
//	  current -> versions/0.2.1   (atomic symlink swap = activation)
//	  previous -> versions/0.2.0  (rollback anchor)
//	  staging/…                   scratch space, wiped per run
//
// All paths stay confined under Root. The running application never
// overwrites itself: assembly happens in staging/, activation is a
// rename, and the old tree is retained until the new one passes health.
type Installer struct {
	// Root confines every write (production: versioned dir; tests: temp).
	Root string
	// HealthTimeout bounds the new version's startup signal.
	HealthTimeout time.Duration
	// DeltaBase is the install root the delta overlay reads its base
	// tree from, when that differs from Root (production assembles in
	// a stage root that has no `current` link of its own). Empty =
	// use Root.
	DeltaBase string
	// DeltaFrom is the version the delta was built from; a base tree
	// at any other version must never be overlaid (the result would
	// be neither version). Empty = no check.
	DeltaFrom string
}

func (in *Installer) healthTimeout() time.Duration {
	if in.HealthTimeout > 0 {
		return in.HealthTimeout
	}
	return 60 * time.Second
}

func (in *Installer) versionsDir() string { return filepath.Join(in.Root, "versions") }
func (in *Installer) stagingDir() string  { return filepath.Join(in.Root, "staging") }
func (in *Installer) currentLink() string { return filepath.Join(in.Root, "current") }
func (in *Installer) prevLink() string    { return filepath.Join(in.Root, "previous") }

// VersionDir returns the tree path for v (confined, no traversal).
func (in *Installer) VersionDir(v string) (string, error) {
	if _, err := ParseVersion(v); err != nil {
		return "", err
	}
	if strings.ContainsAny(v, `/\`) {
		return "", fmt.Errorf("update: unsafe version %q", v)
	}
	return filepath.Join(in.versionsDir(), v), nil
}

// RequiredTreeFiles lists the executables every assembled version
// tree must contain before it may be activated. Shared with the
// updater binary's own post-assembly check (cmd/connective-updater).
func RequiredTreeFiles() []string {
	if runtime.GOOS == "windows" {
		return []string{"connective.exe", "connectived.exe", "connective-helper.exe", "connective-updater.exe", "sing-box.exe", "wintun.dll"}
	}
	return []string{"connective", "connectived", "connective-helper", "connective-updater", "sing-box"}
}

// treeComplete reports whether dir holds every required executable.
func treeComplete(dir string) bool {
	for _, name := range RequiredTreeFiles() {
		st, err := os.Stat(filepath.Join(dir, name))
		if err != nil || st.IsDir() {
			return false
		}
		if runtime.GOOS != "windows" && st.Mode().Perm()&0o111 == 0 {
			return false
		}
	}
	return true
}

// Assemble builds versions/<target> in staging then renames it into
// place: full artifacts are verified zips unpacked whole; deltas are
// applied over a copy of the current tree via applier. The live `current`
// link is untouched until Activate.
func (in *Installer) Assemble(ctx context.Context, target string, stagedArtifact string, kind string, applier DeltaApplier) (string, error) {
	dir, err := in.VersionDir(target)
	if err != nil {
		return "", err
	}
	if _, err := os.Lstat(dir); err == nil {
		if treeComplete(dir) {
			// Idempotent retry: a complete tree is a finished
			// assembly (e.g. app restarted between stage and close).
			return dir, nil
		}
		// Incomplete leftover from a failed apply (e.g. promoted
		// before the updater-binary packaging fix): presence alone
		// must not short-circuit assembly forever. Discard and
		// rebuild from the artifact.
		if err := os.RemoveAll(dir); err != nil {
			return "", fmt.Errorf("update: discard incomplete tree: %w", err)
		}
	}
	staging, err := os.MkdirTemp(in.stagingDir(), "assemble-*")
	if err != nil {
		if merr := os.MkdirAll(in.stagingDir(), 0o700); merr != nil {
			return "", merr
		}
		staging, err = os.MkdirTemp(in.stagingDir(), "assemble-*")
		if err != nil {
			return "", err
		}
	}
	defer os.RemoveAll(staging)
	build := filepath.Join(staging, "tree")
	switch kind {
	case ArtifactFull:
		if err := unzipAll(ctx, stagedArtifact, build); err != nil {
			return "", err
		}
	case ArtifactDelta:
		baseRoot := in.Root
		if in.DeltaBase != "" {
			baseRoot = in.DeltaBase
		}
		curTree, cerr := os.Readlink(filepath.Join(baseRoot, "current"))
		if cerr != nil {
			// Windows installs address trees via current.txt (the
			// symlink is best-effort there): fall back to the
			// pointer file instead of refusing the delta.
			if ver := ReadCurrentTxt(baseRoot); ver != "" {
				curTree = filepath.Join("versions", ver)
			} else {
				return "", fmt.Errorf("update: delta needs a current install: %w", cerr)
			}
		}
		if !filepath.IsAbs(curTree) {
			curTree = filepath.Join(baseRoot, curTree)
		}
		// Overlaying the wrong base silently yields a hybrid tree;
		// refuse and let the caller fall back to the full artifact.
		if in.DeltaFrom != "" && filepath.Base(filepath.Clean(curTree)) != in.DeltaFrom {
			return "", fmt.Errorf("update: delta base %s != installed %s",
				in.DeltaFrom, filepath.Base(filepath.Clean(curTree)))
		}
		if applier == nil {
			applier = ZipOverlayApplier{}
		}
		if err := applier.Apply(ctx, curTree, stagedArtifact, build); err != nil {
			return "", err
		}
	default:
		return "", fmt.Errorf("update: unknown artifact kind %q", kind)
	}
	if err := ctx.Err(); err != nil {
		return "", err
	}
	if err := os.MkdirAll(in.versionsDir(), 0o755); err != nil {
		return "", err
	}
	if err := os.Rename(build, dir); err != nil {
		return "", fmt.Errorf("update: stage target: %w", err)
	}
	return dir, nil
}

// PromoteStaged copies an assembled versions/<ver> tree from a staging
// directory (writable by the unprivileged daemon) into the install
// root (writable by the elevated updater), so activation can proceed.
// Idempotent for COMPLETE destination trees; an incomplete leftover
// is discarded and re-promoted instead of kept forever.
func PromoteStaged(stagedVerDir, root, ver string) error {
	if _, err := ParseVersion(ver); err != nil {
		return err
	}
	if strings.ContainsAny(ver, `/\`) {
		return fmt.Errorf("update: unsafe version %q", ver)
	}
	st, err := os.Stat(stagedVerDir)
	if err != nil || !st.IsDir() {
		return fmt.Errorf("update: staged tree %s missing", stagedVerDir)
	}
	in := &Installer{Root: root}
	dest, err := in.VersionDir(ver)
	if err != nil {
		return err
	}
	if cleanPath(stagedVerDir) == cleanPath(dest) {
		return nil
	}
	if _, err := os.Lstat(dest); err == nil {
		if treeComplete(dest) {
			return nil
		}
		// An incomplete destination (interrupted earlier promote,
		// truncated copy) must not be kept forever: presence alone
		// used to short-circuit every retry with a broken tree.
		// Discard and re-promote from the staged copy below.
		if err := os.RemoveAll(dest); err != nil {
			return fmt.Errorf("update: discard incomplete promoted tree: %w", err)
		}
	}
	if err := os.MkdirAll(in.versionsDir(), 0o755); err != nil {
		return err
	}
	tmp, err := os.MkdirTemp(in.versionsDir(), "promote-*")
	if err != nil {
		return err
	}
	defer os.RemoveAll(tmp)
	build := filepath.Join(tmp, "tree")
	if err := CopyTree(stagedVerDir, build); err != nil {
		return fmt.Errorf("update: promote %s: %w", ver, err)
	}
	if err := os.Rename(build, dest); err != nil {
		return fmt.Errorf("update: promote %s: %w", ver, err)
	}
	return nil
}

func cleanPath(p string) string { return filepath.Clean(p) }

// Activate atomically points `current` at versions/<target>, anchoring
// the old tree in `previous` for rollback. Returns the previous version
// ("" when none). On unix the final switch is an atomic rename; on
// Windows rename cannot replace an existing link, so the stale link is
// removed first — a documented microsecond window during which the app
// is always closed (the updater owns activation, never a live app).
func (in *Installer) Activate(target string) (string, error) {
	dir, err := in.VersionDir(target)
	if err != nil {
		return "", err
	}
	if st, err := os.Stat(dir); err != nil || !st.IsDir() {
		return "", fmt.Errorf("update: version %s not assembled", target)
	}
	// On Windows the symlink is best-effort decoration: directory
	// symlink creation needs SeCreateSymbolicLinkPrivilege, and
	// current.txt is the authoritative pointer (written by the
	// updater apply path). A symlink failure there must not fail an
	// otherwise-valid update whose pointer already flipped.
	tolerate := runtime.GOOS == "windows"
	var prev string
	if cur, err := os.Readlink(in.currentLink()); err == nil {
		if filepath.Base(cur) == target {
			// Same-version reinstall: anchoring `previous` at the
			// target itself would make Rollback a no-op that still
			// reports success. Keep whatever rollback anchor already
			// exists (if any) and report it as the previous version.
			if anchor, err := os.Readlink(in.prevLink()); err == nil {
				prev = filepath.Base(anchor)
			} else if v := ReadPreviousTxt(in.Root); v != "" {
				prev = v
			}
		} else {
			prev = filepath.Base(cur)
			_ = os.Remove(in.prevLink())
			if err := os.Symlink(cur, in.prevLink()); err != nil && !tolerate {
				return "", fmt.Errorf("update: anchor rollback: %w", err)
			}
		}
	} else if v := ReadCurrentTxt(in.Root); v != "" && v != target {
		prev = v
	}
	// Persist the anchor as previous.txt too: on Windows the symlink
	// above is best-effort (no SeCreateSymbolicLinkPrivilege) and
	// previous.txt is the only rollback record. Written on unix as
	// well so both shapes stay in lockstep.
	if prev != "" {
		_ = WritePreviousTxt(in.Root, prev)
	}
	next := filepath.Join("versions", target)
	tmp := filepath.Join(in.Root, ".current.tmp")
	_ = os.Remove(tmp)
	if err := os.Symlink(next, tmp); err != nil {
		if tolerate {
			return prev, nil
		}
		return "", err
	}
	if err := replaceLink(tmp, in.currentLink()); err != nil {
		os.Remove(tmp)
		if tolerate {
			return prev, nil
		}
		return "", fmt.Errorf("update: activate: %w", err)
	}
	in.pruneVersions(target, prev)
	return prev, nil
}

// pruneVersions removes superseded version trees after a successful
// activation, keeping the new current and the rollback anchor. Without
// it every update retains a full tree forever (~100+ MB each). Only
// trees strictly older than the rollback anchor are removed — newer
// assembled trees awaiting activation are never touched — and only
// final-release-shaped names (digits and dots): prerelease trees and
// manually-placed directories (backups) under versions/ are left
// alone. With no anchor there is nothing provably superseded, so
// nothing is pruned. Best-effort: failures never fail an
// otherwise-good activation.
func (in *Installer) pruneVersions(keepCurrent, keepPrev string) {
	if keepPrev == "" {
		return
	}
	anchor, err := ParseVersion(keepPrev)
	if err != nil {
		return
	}
	entries, err := os.ReadDir(in.versionsDir())
	if err != nil {
		return
	}
	for _, e := range entries {
		name := e.Name()
		if name == keepCurrent || name == keepPrev || !e.IsDir() || !looksLikeFinalVersion(name) {
			continue
		}
		v, err := ParseVersion(name)
		if err != nil || v.Compare(anchor) >= 0 {
			continue
		}
		_ = os.RemoveAll(filepath.Join(in.versionsDir(), name))
	}
}

// looksLikeFinalVersion reports whether name is a plain dotted-numeric
// version ("6.0", "6.0.1") with no prerelease suffix or other decoration.
func looksLikeFinalVersion(name string) bool {
	if name == "" {
		return false
	}
	for _, r := range name {
		if (r < '0' || r > '9') && r != '.' {
			return false
		}
	}
	_, err := ParseVersion(name)
	return err == nil
}

// Rollback re-points `current` at the anchored previous tree. The
// anchor resolves from the `previous` symlink when present, else
// from previous.txt (the only anchor a privilege-less Windows
// install ever gets — rollback used to be impossible there). On
// Windows a failed symlink swap still succeeds by flipping
// current.txt, the authoritative pointer there.
func (in *Installer) Rollback() (string, error) {
	var prevVer, prevTarget string
	if prev, err := os.Readlink(in.prevLink()); err == nil {
		prevVer = filepath.Base(prev)
		prevTarget = prev
	} else if v := ReadPreviousTxt(in.Root); v != "" {
		prevVer = v
		prevTarget = filepath.Join("versions", v)
	} else {
		return "", fmt.Errorf("update: nothing to roll back to: %w", err)
	}
	// Refuse the anchor==current no-op (via symlink or pointer).
	curVer := ""
	if cur, err := os.Readlink(in.currentLink()); err == nil {
		curVer = filepath.Base(cur)
	} else if v := ReadCurrentTxt(in.Root); v != "" {
		curVer = v
	}
	if curVer != "" && curVer == prevVer {
		return "", fmt.Errorf("update: rollback anchor is the current version (%s); nothing distinct to roll back to", prevVer)
	}
	if dir, err := in.VersionDir(prevVer); err != nil {
		return "", err
	} else if st, err := os.Stat(dir); err != nil || !st.IsDir() {
		return "", fmt.Errorf("update: rollback tree %s missing", prevVer)
	}
	isWindows := runtime.GOOS == "windows"
	tmp := filepath.Join(in.Root, ".current.tmp")
	_ = os.Remove(tmp)
	if err := os.Symlink(prevTarget, tmp); err != nil {
		if isWindows {
			if werr := WriteCurrentTxt(in.Root, prevVer); werr != nil {
				return "", fmt.Errorf("update: rollback pointer: %w", werr)
			}
			return prevVer, nil
		}
		return "", err
	}
	if err := replaceLink(tmp, in.currentLink()); err != nil {
		os.Remove(tmp)
		if isWindows {
			if werr := WriteCurrentTxt(in.Root, prevVer); werr != nil {
				return "", fmt.Errorf("update: rollback pointer: %w", werr)
			}
			return prevVer, nil
		}
		return "", fmt.Errorf("update: rollback: %w", err)
	}
	// Keep the Windows pointer in lockstep: current.txt naming the
	// rolled-back-from version while the symlink/tree is the old one
	// is exactly the divergence rollback exists to prevent.
	if isWindows {
		_ = WriteCurrentTxt(in.Root, prevVer)
	}
	return prevVer, nil
}

// Current resolves the active version ("" when unset).
func (in *Installer) Current() string {
	cur, err := os.Readlink(in.currentLink())
	if err != nil {
		return ""
	}
	return filepath.Base(cur)
}

// AwaitHealthy polls ready until true or the timeout. ready must be a
// LOCAL signal (file, socket, exit code) — never the network.
func (in *Installer) AwaitHealthy(ctx context.Context, ready func() bool) error {
	deadline := time.Now().Add(in.healthTimeout())
	for {
		if ready() {
			return nil
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(500 * time.Millisecond):
		}
		if time.Now().After(deadline) {
			return fmt.Errorf("update: new version failed health check")
		}
	}
}

func unzipAll(ctx context.Context, src, dst string) error {
	// Reuse the delta overlay machinery with an empty base.
	if err := os.MkdirAll(dst, 0o755); err != nil {
		return err
	}
	z, err := openZip(src)
	if err != nil {
		return err
	}
	defer z.Close()
	strip := FullZipPrefix(z.File)
	budget := newUnzipBudget()
	for _, f := range z.File {
		// Per-member cancellation: a large artifact must abandon
		// promptly when the user cancels, not after the last entry.
		if err := ctx.Err(); err != nil {
			return err
		}
		if err := unzipOneStripBudgeted(f, dst, strip, budget); err != nil {
			return err
		}
	}
	return nil
}

// FullZipPrefix returns the directory to strip during both extraction
// and staged verification of a full ZIP. Older Linux archives put all
// members under one version directory, including a directory entry for
// that wrapper. Flat archives and delta overlays keep their original paths.
func FullZipPrefix(files []*zip.File) string {
	var top string
	for _, f := range files {
		name := strings.TrimSuffix(f.Name, "/")
		if name == "" {
			continue
		}
		if i := strings.Index(name, "/"); i >= 0 {
			seg := name[:i]
			if top == "" {
				top = seg
			} else if top != seg {
				return "" // multiple roots: not the single-folder case
			}
			continue
		}
		if f.FileInfo().IsDir() {
			if top == "" {
				top = name
			} else if top != name {
				return ""
			}
			continue
		}
		return "" // a file at root: flat layout
	}
	return top
}

// StagedZipName maps a ZIP member to its path in the assembled tree.
// An empty name represents the wrapper directory itself.
func StagedZipName(name, strip string) (string, error) {
	if strip == "" {
		return name, nil
	}
	if !filepath.IsLocal(strip) || !strings.HasPrefix(name, strip+"/") {
		return "", fmt.Errorf("update: member %q outside top folder", name)
	}
	return strings.TrimPrefix(name, strip+"/"), nil
}

// unzipOneStripBudgeted shares one extraction budget across a whole
// artifact so a many-small-files bomb cannot evade per-file limits.
func unzipOneStripBudgeted(f *zip.File, outDir, strip string, budget *unzipBudget) error {
	name, err := StagedZipName(f.Name, strip)
	if err != nil || (name == "" && f.FileInfo().IsDir()) {
		return err
	}
	f2 := *f
	f2.Name = name
	return unzipOneBudgeted(&f2, outDir, budget)
}
