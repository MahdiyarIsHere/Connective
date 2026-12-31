package servers

import (
	"strings"
	"testing"
)

func TestManualLinks(t *testing.T) {
	const link = "trojan://secret@example.com:443?sni=one#United Kingdom"
	owner, err := ParseShareLink(link)
	if err != nil {
		t.Fatal(err)
	}
	owner.SubscriptionID = "provider"
	text := "\ufeff# ignore " + link + "\r\n " + link + "  " + link + "\n" +
		strings.Replace(link, "one", "two", 1) + "\rhttps://example.com/feed\nss://\nbad\n\n"
	batch, err := ParseManualLinks(text)
	if err != nil {
		t.Fatal(err)
	}
	rows, result := batch.AppendTo([]*Server{owner}, false)
	if result != (ImportResult{Added: 2, Duplicates: 1, Invalid: 3}) || len(rows) != 3 ||
		rows[1].SubscriptionID != "" || rows[1].DisplayName() != "United Kingdom" || rows[2].SNI != "two" {
		t.Fatalf("unexpected import: %+v", result)
	}
	_, result = batch.AppendTo(rows, false)
	if result.Duplicates != 3 || result.Added != 0 {
		t.Fatalf("repeat import: %+v", result)
	}
	rows, result = batch.AppendTo(nil, true)
	if result.Added != 3 || rows[0].ID == rows[1].ID {
		t.Fatalf("keep duplicates: %+v", result)
	}
	for _, oversized := range []string{strings.Repeat("a", 4<<20+1), strings.Repeat("bad\n", 10001)} {
		if _, err := ParseManualLinks(oversized); err == nil {
			t.Fatal("accepted oversized import")
		}
	}
}
