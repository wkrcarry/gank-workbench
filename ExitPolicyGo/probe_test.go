package main

import (
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"workbench.local/exitpolicyhelper/internal/exitpolicy"
)

func TestIndependentSources(t *testing.T) {
	base := map[string]string{"ip": "1.1.1.1", "country_code": "US", "timezone": "America/Indiana/Indianapolis", "region": "Indiana", "city": "Indianapolis"}
	for _, tc := range []struct {
		name, field, value string
		state              exitpolicy.State
	}{
		{"agreement", "", "", exitpolicy.Passed}, {"alias", "timezone", "America/Indianapolis", exitpolicy.Passed},
		{"changed IP", "echo", "8.8.8.8", exitpolicy.Failed}, {"country conflict", "country_code", "CA", exitpolicy.Failed},
		{"disallowed country", "country_code", "CN", exitpolicy.Failed}, {"different zone", "timezone", "America/New_York", exitpolicy.Failed},
		{"invalid country", "country_code", "AA", exitpolicy.Unknown}, {"invalid zone", "timezone", "Local", exitpolicy.Unknown},
		{"location mismatch", "ip", "8.8.8.8", exitpolicy.Unknown}, {"source error", "error", "", exitpolicy.Unknown},
	} {
		t.Run(tc.name, func(t *testing.T) {
			reply := observe(request{Scope: "city"}, func(endpoint string) ([]byte, error) {
				if strings.Contains(endpoint, "icanhazip") {
					return []byte("1.1.1.1"), nil
				}
				if strings.Contains(endpoint, "ipify") {
					if tc.field == "echo" {
						return []byte(tc.value), nil
					}
					return []byte("1.1.1.1"), nil
				}
				fields := map[string]any{"success": true}
				for k, v := range base {
					fields[k] = v
				}
				if strings.Contains(endpoint, "api.ip.sb") {
					if tc.field == "error" {
						return nil, errors.New("service unavailable")
					}
					if tc.field != "" {
						fields[tc.field] = tc.value
					}
				}
				return json.Marshal(fields)
			})
			if reply.State != tc.state {
				t.Fatal(reply)
			}
		})
	}
}
func TestProbeUsesOnlyConfiguredProxy(t *testing.T) {
	var requests []string
	done := make(chan string, 4)
	proxy := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		done <- r.Method + " " + r.Host
		http.Error(w, "closed", http.StatusForbidden)
	}))
	defer proxy.Close()
	t.Setenv("NO_PROXY", "*")
	r := probe(request{Proxy: proxy.URL, Scope: "country"})
	close(done)
	for name := range done {
		requests = append(requests, name)
	}
	if r.State != exitpolicy.Unknown || strings.Join(requests, ",") != "CONNECT ipv4.icanhazip.com:443" {
		t.Fatal(r, requests)
	}
	for _, proxy := range []string{"", "https://host:3128", "http://u:p@host:80", "http://host", "http://host:0", "http://host:3128/path"} {
		if probe(request{Proxy: proxy, Scope: "any"}).State != exitpolicy.Unknown {
			t.Fatal(proxy)
		}
	}
}

func TestFetchIdentifiesWorkbench(t *testing.T) {
	s := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.UserAgent() != "Gank-Workbench" {
			http.Error(w, "unidentified client", http.StatusForbidden)
		}
	}))
	defer s.Close()
	if _, err := fetch(s.Client(), s.URL); err != nil {
		t.Fatal(err)
	}
}

func TestFetchRejectsOversizeBody(t *testing.T) {
	s := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { _, _ = w.Write([]byte(strings.Repeat("x", 32769))) }))
	defer s.Close()
	if _, err := fetch(s.Client(), s.URL); err == nil {
		t.Fatal("oversize response accepted")
	}
}
