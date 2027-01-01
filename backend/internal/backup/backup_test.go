package backup

import (
	"encoding/json"
	"testing"
	"time"

	"connective/backend/internal/persistence"
	"connective/backend/internal/servers"
	"connective/backend/internal/settings"
	"connective/backend/internal/subscriptions"
)

func TestLinkMergeKeepsLocalState(t *testing.T) {
	store, err := persistence.New(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	owner := &subscriptions.Subscription{ID: servers.NewID(), URL: "https://example.com/sub", Name: "mine"}
	local := &servers.Server{Address: "one.example", Port: 443, Protocol: servers.ProtocolSocks, SubscriptionID: owner.ID, LatencyMs: 31, RealDelay: true, Favorite: true}
	local.Normalize()
	st := settings.Defaults()
	st.PerAppServers = true
	st.AppRoutes = []settings.AppRoute{{App: "browser", ServerID: local.ID}}
	old := Records{Servers: []*servers.Server{local}, Subs: []*subscriptions.Subscription{owner}, Selected: local.ID, Settings: st}
	remote := *local
	remote.SubscriptionID, remote.ID, remote.Favorite = "source", "same", false
	remote.LatencyMs, remote.Health, remote.LastTest, remote.DownloadBps = 1, servers.HealthHealthy, time.Now(), 100
	added := remote
	added.ID, added.Address = "new", "two.example"
	input := map[string]any{"linkImport": true, "servers": []servers.Server{remote, added}, "subscriptions": []subscriptions.Subscription{{ID: "source", URL: owner.URL, Name: "theirs"}}, "selectedServer": added.ID, "settings": map[string]any{"theme": "light"}}
	raw, _ := json.Marshal(input)
	next, err := Restore(store, old, raw, true)
	if err != nil {
		t.Fatal(err)
	}
	if len(next.Servers) != 2 || len(next.Subs) != 1 || next.Subs[0] != owner || next.Servers[0] != local || local.LatencyMs != 31 || !local.Favorite || next.Selected != local.ID || next.Settings.Theme != st.Theme || next.Settings.AppRoutes[0].ServerID != local.ID {
		t.Fatal("changed local state")
	}
	s := next.Servers[1]
	if s.ID == added.ID || s.SubscriptionID != owner.ID || s.RealDelay || s.LatencyMs != -1 || s.Health != servers.HealthUnknown || !s.LastTest.IsZero() || s.DownloadBps != 0 {
		t.Fatal("wrong owner or imported remote test results")
	}
	next.Selected = ""
	again, err := Restore(store, next, raw, false)
	if err != nil || len(again.Servers) != 2 || again.Selected != "" {
		t.Fatal("repeat import changed selection or duplicated records", err)
	}
	input["replace"] = true
	raw, _ = json.Marshal(input)
	if _, err = Restore(store, next, raw, false); err == nil {
		t.Fatal("accepted destructive link import")
	}
}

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
