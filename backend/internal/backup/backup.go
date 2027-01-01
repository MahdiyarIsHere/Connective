// Package backup validates and merges offline records for both backends.
package backup

import (
	"encoding/hex"
	"encoding/json"
	"errors"
	"runtime"
	"slices"
	"time"

	"connective/backend/internal/apps"
	"connective/backend/internal/persistence"
	"connective/backend/internal/servers"
	"connective/backend/internal/settings"
	"connective/backend/internal/subscriptions"
)

type Records struct {
	Servers  []*servers.Server             `json:"servers"`
	Subs     []*subscriptions.Subscription `json:"subscriptions"`
	Selected string                        `json:"selectedServer"`
	Settings settings.Settings             `json:"settings"`
}

func validID(id string) bool {
	_, err := hex.DecodeString(id)
	return len(id) == 32 && err == nil
}

// Only portable preferences may be imported. Never accept executable paths,
// update channels, probe URLs or startup behavior from another machine.
func Restore(store *persistence.Store, old Records, raw []byte, mobile bool) (Records, error) {
	var req struct {
		Records
		Platform    string `json:"platform"`
		Replace     bool   `json:"replace"`
		RecordsOnly bool   `json:"recordsOnly"`
		// Link imports use normal identity matching, while retaining this
		// device's settings, selection and measurements. RecordsOnly is
		// reserved for undo, which must preserve exact local record IDs.
		LinkImport bool `json:"linkImport"`
	}
	invalid := errors.New("invalid backup records")
	if json.Unmarshal(raw, &req) != nil || req.Servers == nil || req.Subs == nil || req.Replace && req.RecordsOnly || req.LinkImport && (req.Replace || req.RecordsOnly) {
		return old, invalid
	}
	next := Records{Settings: old.Settings, Servers: []*servers.Server{}, Subs: []*subscriptions.Subscription{}}
	if !req.RecordsOnly && !req.LinkImport {
		st, in := &next.Settings, req.Settings
		st.Theme, st.MTU, st.DomainRules = in.Theme, in.MTU, in.DomainRules
		st.RoutingMode, st.DNSMode = in.RoutingMode, in.DNSMode
		st.LocalDNS, st.RemoteDNS, st.IPStrategy = in.LocalDNS, in.RemoteDNS, in.IPStrategy
		st.Stack, st.LANMode, st.AutoMTU, st.BlockQUIC, st.DNSCacheSec = in.Stack, in.LANMode, in.AutoMTU, in.BlockQUIC, in.DNSCacheSec
		if !mobile {
			st.KillSwitch, st.TunEnabled = in.KillSwitch, in.TunEnabled
		} else {
			st.TunEnabled = true
		}
		if req.Platform == runtime.GOOS {
			st.SplitApps, st.SplitMode = in.SplitApps, in.SplitMode
			norm := apps.NormalizeList(st.SplitApps, settings.MaxSplitApps)
			if mobile {
				norm = apps.NormalizePackageList(st.SplitApps, settings.MaxSplitApps)
			}
			if !slices.Equal(norm, st.SplitApps) {
				return old, invalid
			}
		}
		if err := st.Conflict(); err != nil {
			return old, err
		}
		if err := st.ValidateMTU(); err != nil {
			return old, err
		}
		before := *st
		st.Validate()
		if st.RoutingMode != before.RoutingMode || st.DNSMode != before.DNSMode || st.SplitMode != before.SplitMode {
			return old, invalid
		}
	}
	if !req.Replace {
		next.Servers = slices.Clone(old.Servers)
		next.Subs = slices.Clone(old.Subs)
		next.Selected = old.Selected
	}
	byURL := map[string][]*subscriptions.Subscription{}
	subIDs := map[string]*subscriptions.Subscription{}
	for _, sub := range old.Subs {
		subIDs[sub.ID] = sub
		byURL[sub.URL] = append(byURL[sub.URL], sub)
	}
	mapping := map[string]string{"": ""}
	for _, sub := range req.Subs {
		if sub == nil || subscriptions.Validate(sub) != nil || sub.UpdateInterval < 0 {
			return old, invalid
		}
		if _, exists := mapping[sub.ID]; exists {
			return old, invalid
		}
		id := sub.ID
		// Undo is local. Identical subscriptions and cloned servers are
		// distinct records here, even when their URLs or keys coincide.
		if req.RecordsOnly {
			if existing := subIDs[id]; existing != nil {
				if existing.URL != sub.URL {
					return old, invalid
				}
				mapping[id] = id
				continue
			}
			if !validID(id) {
				return old, invalid
			}
		} else if matches := byURL[sub.URL]; len(matches) > 0 {
			byURL[sub.URL] = matches[1:]
			sub.ID = matches[0].ID
			if !req.Replace {
				mapping[id] = sub.ID
				continue
			}
		} else {
			sub.ID = servers.NewID()
		}
		mapping[id] = sub.ID
		next.Subs = append(next.Subs, sub)
	}
	type identity struct{ sub, key, sni, alpn, fp string }
	key := func(s *servers.Server) identity {
		return identity{s.SubscriptionID, s.Key(), s.SNI, s.ALPN, s.Fingerprint}
	}
	byKey := map[identity][]*servers.Server{}
	serverIDs := map[string]bool{}
	for _, s := range old.Servers {
		serverIDs[s.ID] = true
		k := key(s)
		byKey[k] = append(byKey[k], s)
	}
	ids := map[string]string{}
	for _, s := range req.Servers {
		if s == nil || s.Validate() != nil || s.ID == "" || ids[s.ID] != "" {
			return old, invalid
		}
		id := s.ID
		sid, ok := mapping[s.SubscriptionID]
		if !ok {
			return old, invalid
		}
		s.SubscriptionID = sid
		s.Normalize()
		if req.LinkImport {
			s.LatencyMs, s.RealDelay, s.DownloadBps, s.Health = -1, false, 0, servers.HealthUnknown
			s.LastTest = time.Time{}
		}
		k := key(s)
		if req.RecordsOnly {
			if serverIDs[id] || !validID(id) {
				return old, invalid
			}
			ids[id] = id
		} else if matches := byKey[k]; len(matches) > 0 {
			byKey[k] = matches[1:]
			s.ID = matches[0].ID
			s.CopyTestsFrom(matches[0])
			ids[id] = s.ID
			if !req.Replace {
				continue
			}
		} else {
			s.ID = servers.NewID()
			ids[id] = s.ID
		}
		next.Servers = append(next.Servers, s)
	}
	if next.Selected == "" && !req.LinkImport {
		next.Selected = ids[req.Selected]
	}
	if err := store.Restore(next.Servers, next.Subs, map[string]string{"serverId": next.Selected}, next.Settings); err != nil {
		return old, err
	}
	return next, nil
}
