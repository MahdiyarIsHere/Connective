package persistence

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
)

const journal = "restore.pending"

var restoreDocs = [...]string{DocServers, DocSubscriptions, DocSelection, DocSettings}

// Roll back an interrupted restore before loading any configuration. The
// daemon calls this after it owns the instance lock. Raw snapshots retain
// the keyring encryption of the original records.
func (s *Store) RecoverRestore() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.recoverLocked()
}

func (s *Store) recoverLocked() error {
	path := filepath.Join(s.dir, journal+".json")
	raw, err := os.ReadFile(path)
	if os.IsNotExist(err) {
		return nil
	}
	if err != nil {
		return err
	}
	var prev map[string][]byte
	if err = json.Unmarshal(raw, &prev); err != nil {
		return err
	}
	for _, doc := range restoreDocs {
		if _, ok := prev[doc]; !ok {
			return errors.New("incomplete restore journal")
		}
	}
	for _, doc := range restoreDocs {
		if prev[doc] == nil {
			if err = os.Remove(filepath.Join(s.dir, doc+".json")); err != nil && !os.IsNotExist(err) {
				return err
			}
		} else if err = s.writeLocked(doc, prev[doc]); err != nil {
			return err
		}
	}
	return os.Remove(path)
}

func (s *Store) Restore(servers, subs, selection, settings any) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	path := filepath.Join(s.dir, journal+".json")
	if _, err := os.Stat(path); !os.IsNotExist(err) {
		return errors.New("pending restore requires restart")
	}
	prev := map[string][]byte{}
	for _, doc := range restoreDocs {
		raw, err := os.ReadFile(filepath.Join(s.dir, doc+".json"))
		if err != nil && !os.IsNotExist(err) {
			return err
		}
		prev[doc] = raw
	}
	if err := s.saveLocked(journal, prev); err != nil {
		return err
	}
	values := []any{servers, subs, selection, settings}
	for i, doc := range restoreDocs {
		if err := s.saveLocked(doc, values[i]); err != nil {
			return errors.Join(err, s.recoverLocked())
		}
	}
	if err := os.Remove(path); err != nil {
		return errors.Join(err, s.recoverLocked())
	}
	return nil
}
