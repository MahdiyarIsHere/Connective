package settings

import (
	"fmt"
	"regexp"
	"strings"
)

var domainLabel = regexp.MustCompile(`^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$`)

func (s Settings) checkDomains() error {
	if len(s.DomainRules) > 200 {
		return fmt.Errorf("maximum 200 domain rules")
	}
	if len(s.DomainRules) > 0 && s.SplitMode == SplitOnly {
		return fmt.Errorf("domain rules conflict with app-only routing")
	}
	seen := map[string]bool{}
	for _, rule := range s.DomainRules {
		action, host, ok := strings.Cut(rule, " ")
		if !ok || (action != "proxy" && action != "direct") || len(host) > 253 || !strings.Contains(host, ".") || seen[host] {
			return fmt.Errorf("invalid or duplicate domain rule")
		}
		if action == "direct" && s.KillSwitch {
			return fmt.Errorf("direct domain rules conflict with the kill switch")
		}
		for _, label := range strings.Split(host, ".") {
			if !domainLabel.MatchString(label) {
				return fmt.Errorf("invalid domain label")
			}
		}
		seen[host] = true
	}
	return nil
}
