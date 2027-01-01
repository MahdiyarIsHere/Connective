package stats

import (
	"fmt"
	"net/http"
	"net/http/httptest"
	"slices"
	"testing"
)

func TestAppHosts(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/connections" || r.Header.Get("Authorization") != "Bearer test" {
			t.Error("wrong request")
		}
		fmt.Fprint(w, `{"connections":[
			{"metadata":{"host":"API.Example.COM.","processPath":"C:\\Apps\\Browser.exe (1000)","destinationPort":"443"}},
			{"metadata":{"host":"api.example.com","processPath":"/usr/bin/browser","destinationPort":"443"}},
			{"metadata":{"host":"web.example.com","processPath":"/usr/bin/browser","destinationPort":"80"}},
			{"metadata":{"host":"another.example.com","processPath":"/usr/bin/other","destinationPort":"443"}},
			{"metadata":{"host":"device.local","processPath":"/usr/bin/browser","destinationPort":"443"}},
			{"metadata":{"host":"app.example.com","processPath":"org.Example.App (10021)","destinationPort":"443"}},
			{"metadata":{"host":"10.2.3.4","processPath":"/usr/bin/browser","destinationPort":"443"}}
		]}`)
	}))
	defer srv.Close()
	c := New(0, "test")
	c.BaseURL = srv.URL
	for _, tc := range []struct {
		app      string
		android  bool
		expected []string
	}{
		{"browser", false, []string{"api.example.com"}}, {"org.Example.App", true, []string{"app.example.com"}}, {"org.example.app", true, nil},
	} {
		if got, err := c.AppHosts(t.Context(), tc.app, tc.android); err != nil || !slices.Equal(got, tc.expected) {
			t.Errorf("app %s: %v, %v", tc.app, got, err)
		}
	}
}
