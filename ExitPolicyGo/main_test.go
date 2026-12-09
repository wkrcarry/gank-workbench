package main

import (
	"bytes"
	"encoding/json"
	"strings"
	"testing"

	"workbench.local/exitpolicyhelper/internal/exitpolicy"
)

func TestPolicyBridge(t *testing.T) {
	old := observation{IP: "8.8.8.8", Country: "US", Region: "Massachusetts", City: "Boston", Timezone: "America/New_York"}
	moved := observation{IP: "8.8.4.4", Country: "US", Region: "New York", City: "New York", Timezone: old.Timezone}
	missingCity := old
	missingCity.City = ""
	for _, tc := range []struct {
		name, scope string
		anchor      *observation
		current     observation
		want        exitpolicy.State
	}{
		{"first city", "city", nil, old, exitpolicy.Passed},
		{"same city", "city", &old, old, exitpolicy.Passed},
		{"moved in same time zone", "city", &old, moved, exitpolicy.Failed},
		{"changed IP", "fixed", &old, moved, exitpolicy.Failed},
		{"same country", "country", &old, moved, exitpolicy.Passed},
		{"different state", "region", &old, moved, exitpolicy.Failed},
		{"old city remains unbound", "city", &missingCity, old, exitpolicy.Unknown},
		{"new city missing", "city", nil, missingCity, exitpolicy.Unknown},
		{"mainland geo", "any", nil, observation{IP: old.IP, Country: "CN"}, exitpolicy.Failed},
		{"unknown country", "any", nil, observation{IP: old.IP}, exitpolicy.Unknown},
	} {
		t.Run(tc.name, func(t *testing.T) {
			got, message := evaluate(request{Operation: "evaluate", Scope: tc.scope, Anchor: tc.anchor, Observation: tc.current})
			if got != tc.want {
				t.Fatalf("got %s (%s), want %s", got, message, tc.want)
			}
		})
	}
}

func TestIPPreflight(t *testing.T) {
	for _, tc := range []struct {
		ip   string
		want exitpolicy.State
	}{
		{"1.1.1.1", exitpolicy.Passed},
		{"223.5.5.5", exitpolicy.Failed},
		{"192.0.2.1", exitpolicy.Unknown},
		{"192.168.0.1", exitpolicy.Unknown},
		{"", exitpolicy.Unknown},
		{"::ffff:8.8.8.8", exitpolicy.Unknown},
	} {
		got, message := evaluate(request{Operation: "ip", Observation: observation{IP: tc.ip}})
		if got != tc.want {
			t.Errorf("preflight(%s) = %s (%s), want %s", tc.ip, got, message, tc.want)
		}
	}
}

func TestMalformedRequestFailsClosed(t *testing.T) {
	for _, data := range []string{"{", "{}", "null", `{"operation":"unsupported"}`, strings.Repeat(" ", 16385)} {
		var out bytes.Buffer
		if err := run(strings.NewReader(data), &out); err != nil {
			t.Fatal(err)
		}
		var reply response
		if err := json.Unmarshal(out.Bytes(), &reply); err != nil || reply.State != exitpolicy.Unknown {
			t.Fatalf("invalid reply: %q", out.String())
		}
	}
}
