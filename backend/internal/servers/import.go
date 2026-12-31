package servers

import (
	"fmt"
	"regexp"
	"strings"
)

// ImportResult deliberately excludes links and parser errors: both can
// contain passwords. A batch may contain both valid and invalid entries.
type ImportResult struct {
	Added      int `json:"added"`
	Duplicates int `json:"duplicates"`
	Invalid    int `json:"invalid"`
}

type ManualLinks struct {
	rows    []*Server
	invalid int
}

// Preserve spaces in remarks while accepting several links on one line.
var nextLink = regexp.MustCompile(`[ \t]+([a-zA-Z][a-zA-Z0-9+.-]*://)`)

func ParseManualLinks(text string) (ManualLinks, error) {
	var batch ManualLinks
	if len(text) > 4<<20 {
		return batch, fmt.Errorf("server import exceeds 4 MiB")
	}
	text = strings.ReplaceAll(strings.TrimPrefix(text, "\uFEFF"), "\r", "\n")
	for line := range strings.SplitSeq(text, "\n") {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		for link := range strings.SplitSeq(nextLink.ReplaceAllString(line, "\n$1"), "\n") {
			if len(batch.rows)+batch.invalid >= 10000 {
				return ManualLinks{}, fmt.Errorf("server import exceeds 10000 links")
			}
			row, err := ParseShareLink(link)
			if err != nil {
				batch.invalid++
				continue
			}
			batch.rows = append(batch.rows, row)
		}
	}
	return batch, nil
}

// AppendTo runs under the server list lock after parsing. Compare the full
// outbound, including TLS settings, only against other manual servers.
func (b ManualLinks) AppendTo(existing []*Server, keepDuplicates bool) ([]*Server, ImportResult) {
	result := ImportResult{Invalid: b.invalid}
	seen := make(map[[4]string]bool)
	if !keepDuplicates {
		for _, s := range existing {
			if s.SubscriptionID == "" {
				seen[s.outboundKey()] = true
			}
		}
	}
	for _, s := range b.rows {
		if !keepDuplicates {
			k := s.outboundKey()
			if seen[k] {
				result.Duplicates++
				continue
			}
			seen[k] = true
		}
		existing = append(existing, s)
		result.Added++
	}
	return existing, result
}
