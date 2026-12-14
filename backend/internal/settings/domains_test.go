package settings

import "testing"

func TestDomainConflicts(t *testing.T) {
	s := Settings{DomainRules: []string{"proxy a.example.org", "direct example.org"}}
	if err := s.Conflict(); err != nil {
		t.Fatal(err)
	}
	s.KillSwitch = true
	if s.Conflict() == nil {
		t.Fatal("accepted direct with kill switch")
	}
	s.KillSwitch = false
	for _, value := range []string{"direct .org", "proxy EXAMPLE.com", "proxy a..com", "unknown example.org", "proxy *", "direct a.example.org"} {
		s.DomainRules[1] = value
		if s.Conflict() == nil {
			t.Fatalf("accepted %q", value)
		}
	}
}
