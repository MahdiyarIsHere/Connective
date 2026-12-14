package persistence

import (
	"bytes"
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"time"
)

const header = "ConnectiveVault1\n"

func (s *Store) Protected() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.key != nil && !s.migrating
}

// The marker contains only a random key identifier. It is committed before
// rewriting data so interrupted migrations can still read either format.
func (s *Store) Unlock(create bool) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.key != nil {
		return s.migrateLocked()
	}
	marker := filepath.Join(s.dir, "keyring.id")
	id, err := os.ReadFile(marker)
	fresh := os.IsNotExist(err)
	if err != nil && !fresh {
		return err
	}
	if fresh {
		for _, doc := range []string{DocServers, DocSubscriptions} {
			raw, e := os.ReadFile(filepath.Join(s.dir, doc+".json"))
			if e != nil && !os.IsNotExist(e) {
				return e
			}
			if bytes.HasPrefix(raw, []byte(header)) {
				return errors.New("missing keyring identifier for protected configuration")
			}
		}
		if !create {
			return nil
		}
		id = make([]byte, 16)
		if _, err = rand.Read(id); err != nil {
			return err
		}
	}
	if len(id) != 16 || runtime.GOOS != "linux" {
		return errors.New("unsupported keyring configuration")
	}
	attrs := []string{"application", "Connective", "vault", fmt.Sprintf("%x", sha256.Sum256(id))}
	ctx, cancel := context.WithTimeout(context.Background(), 45*time.Second)
	defer cancel()
	const tool = "/usr/bin/secret-tool"
	var generated []byte
	if fresh {
		raw := make([]byte, 32)
		generated = raw
		if _, err = rand.Read(raw); err != nil {
			return err
		}
		cmd := exec.CommandContext(ctx, tool, append([]string{"store", "--label=Connective local configuration"}, attrs...)...)
		cmd.Stdin = bytes.NewBufferString(hex.EncodeToString(raw))
		if err = cmd.Run(); err != nil {
			return errors.New("could not store key in Secret Service. Install secret-tool and unlock your keyring")
		}
	}
	output, err := exec.CommandContext(ctx, tool, append([]string{"lookup"}, attrs...)...).Output()
	if err != nil {
		return errors.New("cannot open Connective key. Unlock your desktop keyring")
	}
	key, err := hex.DecodeString(string(bytes.TrimSpace(output)))
	if err != nil || len(key) != 32 || fresh && !bytes.Equal(generated, key) {
		return errors.New("invalid keyring entry")
	}
	if fresh {
		if err = s.writeFileLocked("keyring.id", id); err != nil {
			return err
		}
	}
	if err = s.initKey(key); err != nil {
		return err
	}
	return s.migrateLocked()
}

// Continue a partial migration on the next unlock. Keep using the recovered
// key for new writes, but only report protection once both files are sealed.
func (s *Store) migrateLocked() error {
	s.migrating = true
	for _, doc := range []string{DocServers, DocSubscriptions} {
		raw, err := os.ReadFile(filepath.Join(s.dir, doc+".json"))
		if os.IsNotExist(err) {
			continue
		}
		if err != nil {
			return err
		}
		if bytes.HasPrefix(raw, []byte(header)) {
			continue
		}
		if !json.Valid(raw) {
			return fmt.Errorf("cannot migrate corrupt %s", doc)
		}
		if err = s.writeLocked(doc, s.key.Seal([]byte(header), nil, raw, []byte(doc))); err != nil {
			return err
		}
	}
	s.migrating = false
	return nil
}

func (s *Store) initKey(key []byte) error {
	block, err := aes.NewCipher(key)
	if err != nil {
		return err
	}
	s.key, err = cipher.NewGCMWithRandomNonce(block)
	return err
}
