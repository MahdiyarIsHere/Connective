package backup

import (
	"encoding/json"
	"testing"

	"connective/backend/internal/persistence"
	"connective/backend/internal/servers"
	"connective/backend/internal/subscriptions"
)

func TestUndoRestoresIdenticalCloneAndOwner(t *testing.T) {
	store, err := persistence.New(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	first := subscriptions.Subscription{ID: servers.NewID(), URL: "https://example.com/sub"}
	second := first
	second.ID = servers.NewID()
	kept := servers.Server{ID: servers.NewID(), Address: "example.com", Port: 443, Protocol: servers.ProtocolSocks, SubscriptionID: second.ID}
	removed := kept
	removed.ID, removed.Favorite = servers.NewID(), true
	old := Records{Subs: []*subscriptions.Subscription{&first, &second}, Servers: []*servers.Server{&kept}}
	raw, err := json.Marshal(map[string]any{"servers": []servers.Server{removed}, "subscriptions": []subscriptions.Subscription{second}, "selectedServer": removed.ID, "recordsOnly": true})
	if err != nil {
		t.Fatal(err)
	}
	next, err := Restore(store, old, raw, false)
	if err != nil {
		t.Fatal(err)
	}
	if len(next.Subs) != 2 || len(next.Servers) != 2 || next.Selected != removed.ID || next.Servers[1].SubscriptionID != second.ID || !next.Servers[1].Favorite {
		t.Fatal("lost duplicate, ownership, favorite or selection")
	}
	if _, err = Restore(store, next, raw, false); err == nil {
		t.Fatal("restored a duplicate record ID")
	}
}
