package configgen

import "testing"

func TestDomainPrecedence(t *testing.T) {
	for _, route := range []map[string]any{routeConfig(ModeIranDirect, "proxy", "off", nil, "", "proxy-aware", "proxy a.example.org", "direct example.org"), androidRouteConfig(ModeIranDirect, "proxy", "", "proxy-aware", "proxy a.example.org", "direct example.org")} {
		rules := route["rules"].([]any)
		if rules[1].(map[string]any)["action"] != "hijack-dns" || rules[2].(map[string]any)["outbound"] != "proxy" || rules[3].(map[string]any)["domain_suffix"].([]string)[0] != "example.org" || rules[4].(map[string]any)["ip_cidr"] == nil {
			t.Fatalf("wrong precedence: %v", rules)
		}
	}
}
