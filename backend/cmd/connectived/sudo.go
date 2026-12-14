package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"sync"
	"sync/atomic"
	"time"

	"connective/backend/internal/persistence"
	"connective/backend/internal/platform"
)

const sudoBin = "/usr/bin/sudo"
const secretTool = "/usr/bin/secret-tool"

// The local document holds only an opaque Secret Service identifier and
// consent. It is independent of server encryption and portable backups.
type sudoMarker struct {
	ID      string `json:"id"`
	Enabled bool   `json:"enabled"`
}

type sudoPreference struct {
	mu              sync.Mutex
	store           *persistence.Store
	id              string
	enabled, stored atomic.Bool
	run             func(context.Context, []byte, string, ...string) ([]byte, error)
}

func loadSudoPreference(store *persistence.Store) *sudoPreference {
	a := &sudoPreference{store: store, run: runCredentialTool}
	var marker sudoMarker
	if ok, err := store.Load("sudo", &marker); ok && err == nil && marker.ID != "" {
		a.id = marker.ID
		a.stored.Store(true)
		a.enabled.Store(marker.Enabled)
	}
	return a
}

func runCredentialTool(ctx context.Context, input []byte, bin string, args ...string) ([]byte, error) {
	cmd := exec.CommandContext(ctx, bin, args...)
	cmd.Stdin = bytes.NewReader(input)
	var stdout, stderr bytes.Buffer
	cmd.Stdout, cmd.Stderr = &stdout, &stderr
	err := cmd.Run()
	// secret-tool exits 1 without a diagnostic if the entry was already
	// removed (for example, in the desktop password manager).
	if bin == secretTool && args[0] == "clear" && cmd.ProcessState != nil && cmd.ProcessState.ExitCode() == 1 && stderr.Len() == 0 && ctx.Err() == nil {
		err = nil
	}
	return stdout.Bytes(), err
}

func (a *sudoPreference) secret(ctx context.Context, input []byte, args ...string) ([]byte, error) {
	return a.run(ctx, input, secretTool, append(args, "application", "Connective", "purpose", "sudo", "installation", a.id)...)
}

func (a *sudoPreference) mark(enabled, stored bool) error {
	id := a.id
	if !stored {
		id = ""
	}
	if err := a.store.Save("sudo", sudoMarker{ID: id, Enabled: enabled}); err != nil {
		return errors.New("could not update the sudo preference")
	}
	a.id = id
	a.stored.Store(stored)
	a.enabled.Store(enabled)
	return nil
}

func (a *sudoPreference) valid(ctx context.Context, password []byte) bool {
	if len(password) == 0 || len(password) > 1024 || bytes.ContainsAny(password, "\r\n\x00") {
		return false
	}
	line := append(bytes.Clone(password), '\n')
	defer clear(line)
	_, err := a.run(ctx, line, sudoBin, "-S", "-k", "-p", "", "-v")
	return err == nil
}

func (a *sudoPreference) remember(p json.RawMessage) (any, error) {
	defer clear(p)
	var req struct {
		Password string `json:"password"`
	}
	if len(p) > 8192 || json.Unmarshal(p, &req) != nil || req.Password == "" {
		return nil, errors.New("enter a sudo password")
	}
	password := []byte(req.Password)
	defer clear(password)
	req.Password = ""
	a.mu.Lock()
	defer a.mu.Unlock()
	ctx, cancel := context.WithTimeout(context.Background(), 45*time.Second)
	defer cancel()
	if !a.valid(ctx, password) {
		return nil, errors.New("sudo validation failed")
	}
	if a.id == "" {
		a.id = rand.Text()
	}
	// Reserve the identifier first so an interrupted save remains deletable.
	wasStored := a.stored.Load()
	if err := a.mark(false, true); err != nil {
		return nil, err
	}
	if _, err := a.secret(ctx, password, "store", "--label=Connective sudo password"); err != nil {
		if !wasStored && ctx.Err() == nil {
			_ = a.mark(false, false)
		}
		return nil, errors.New("could not save sudo password in desktop keyring")
	}
	check, err := a.secret(ctx, nil, "lookup")
	defer clear(check)
	if err != nil || !bytes.Equal(bytes.TrimSuffix(check, []byte("\n")), password) {
		return nil, errors.New("could not verify desktop keyring entry")
	}
	if err := a.mark(true, true); err != nil {
		return nil, err
	}
	return true, nil
}

func (a *sudoPreference) forget(json.RawMessage) (any, error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if !a.stored.Load() {
		return true, nil
	}
	// Stop using the credential even if deletion needs a second attempt.
	if err := a.mark(false, true); err != nil {
		return nil, err
	}
	ctx, cancel := context.WithTimeout(context.Background(), 45*time.Second)
	defer cancel()
	if _, err := a.secret(ctx, nil, "clear"); err != nil {
		return nil, errors.New("could not delete sudo password from desktop keyring")
	}
	if err := a.mark(false, false); err != nil {
		return nil, err
	}
	return true, nil
}

func (a *sudoPreference) command(helper string, args []string) ([]string, io.Reader) {
	if !a.enabled.Load() {
		return nil, nil
	}
	exe, err := os.Executable()
	if err != nil {
		return nil, nil
	}
	cmd := bundledCommand(filepath.Dir(exe), helper, args)
	if cmd == nil {
		return nil, nil
	}
	return append([]string{"-S", "-k", "-p", "", "--"}, cmd...), a.input()
}

// The installer links /opt/connective/<binary> through current to a version
// directory. Only use saved authorization for the running daemon's bundle.
// Pass the checked targets to sudo so a later switch of current cannot
// redirect the launch while the keyring is being unlocked.
func bundledCommand(dir, helper string, args []string) []string {
	resolved, err := filepath.EvalSymlinks(helper)
	if err != nil || resolved != filepath.Join(dir, platform.HelperExeName()) || len(args) == 0 {
		return nil
	}
	cmd := append([]string{resolved}, args...)
	switch args[0] {
	case "run-core":
		if len(args) < 5 || args[1] != "--pidfile" || args[3] != "--" {
			return nil
		}
		core, err := filepath.EvalSymlinks(args[4])
		if err != nil || core != filepath.Join(dir, platform.CoreExeName()) {
			return nil
		}
		cmd[5] = core
	case "stop-core", "tun-cleanup", "killswitch-on", "killswitch-off":
	default:
		return nil
	}
	return cmd
}

// Wipe the single-use input as exec copies it to the pipe. The manager
// may outlive this operation by many hours.
type sudoInput []byte

func (s *sudoInput) Read(p []byte) (int, error) {
	if len(*s) == 0 {
		return 0, io.EOF
	}
	n := copy(p, *s)
	clear((*s)[:n])
	*s = (*s)[n:]
	return n, nil
}

func (a *sudoPreference) input() io.Reader {
	a.mu.Lock()
	defer a.mu.Unlock()
	if !a.enabled.Load() {
		return nil
	}
	ctx, cancel := context.WithTimeout(context.Background(), 12*time.Second)
	defer cancel()
	raw, err := a.secret(ctx, nil, "lookup")
	defer clear(raw)
	if err != nil {
		return nil
	} // A locked keyring can become available later.
	password := bytes.TrimSuffix(raw, []byte("\n"))
	if !a.valid(ctx, password) {
		// Avoid repeated PAM attempts with a changed login password.
		a.enabled.Store(false)
		_ = a.mark(false, true)
		return nil
	}
	line := sudoInput(append(bytes.Clone(password), '\n'))
	return &line
}
