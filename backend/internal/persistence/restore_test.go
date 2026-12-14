package persistence

import "testing"

func TestRestoreRollback(t *testing.T) {
	s, _ := New(t.TempDir())
	if err := s.Save(DocServers, "original"); err != nil {
		t.Fatal(err)
	}
	if err := s.Restore("changed", "added", make(chan int), nil); err == nil {
		t.Fatal("expected marshal error")
	}
	var out string
	if _, err := s.Load(DocServers, &out); err != nil || out != "original" {
		t.Fatal("original lost", err)
	}
	if exists, err := s.Load(DocSubscriptions, &out); err != nil || exists {
		t.Fatal("new records left behind", err)
	}
}

func TestRestoreCrashRecovery(t *testing.T) {
	s, _ := New(t.TempDir())
	if err := s.Save(journal, map[string][]byte{DocServers: []byte(`"original"`), DocSubscriptions: nil, DocSelection: nil, DocSettings: nil}); err != nil {
		t.Fatal(err)
	}
	if err := s.Save(DocServers, "changed"); err != nil {
		t.Fatal(err)
	}
	if err := s.RecoverRestore(); err != nil {
		t.Fatal(err)
	}
	var out string
	if _, err := s.Load(DocServers, &out); err != nil || out != "original" {
		t.Fatal("original lost", err)
	}
}
