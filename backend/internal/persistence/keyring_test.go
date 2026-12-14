package persistence

import (
	"bytes"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestInterruptedKeyringMigration(t *testing.T) {
	dir := t.TempDir()
	s, _ := New(dir)
	if err := s.Save(DocServers, "original"); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(dir, "subscriptions.json")
	if err := os.WriteFile(path, []byte("invalid"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := s.initKey(make([]byte, 32)); err != nil {
		t.Fatal(err)
	}
	if s.migrateLocked() == nil || s.Protected() {
		t.Fatal("reported partial migration as complete")
	}
	if err := os.WriteFile(path, []byte(`"repaired"`), 0600); err != nil {
		t.Fatal(err)
	}
	if err := s.Unlock(true); err != nil || !s.Protected() {
		t.Fatal("migration did not resume", err)
	}
	for doc, want := range map[string]string{DocServers: "original", DocSubscriptions: "repaired"} {
		var got string
		if _, err := s.Load(doc, &got); err != nil || got != want {
			t.Fatal(doc, err)
		}
		raw, _ := os.ReadFile(filepath.Join(dir, doc+".json"))
		if !bytes.HasPrefix(raw, []byte(header)) {
			t.Fatal("plaintext document", doc)
		}
	}
}

func TestProtectedDocuments(t *testing.T) {
	dir := t.TempDir()
	s, _ := New(dir)
	if err := s.initKey(make([]byte, 32)); err != nil {
		t.Fatal(err)
	}
	if err := s.Save(DocServers, "test secret"); err != nil {
		t.Fatal(err)
	}
	raw, _ := os.ReadFile(filepath.Join(dir, "servers.json"))
	if strings.Contains(string(raw), "test secret") {
		t.Fatal("plaintext on disk")
	}
	var out string
	if _, err := s.Load(DocServers, &out); err != nil || out != "test secret" {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "subscriptions.json"), raw, 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := s.Load(DocSubscriptions, &out); err == nil {
		t.Fatal("allowed document substitution")
	}
	locked, _ := New(dir)
	if locked.Unlock(false) == nil {
		t.Fatal("missing vault marker did not block startup")
	}
}
