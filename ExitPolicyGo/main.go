// This helper embeds the unmodified country.go, policy.go and data from
// sweetcornna/Super-Cage v0.1.38 (16de33bee979943fcb327803849a418ee00540af).
package main

import (
	"encoding/json"
	"io"
	"os"
	"strings"

	"workbench.local/exitpolicyhelper/internal/exitpolicy"
)

type observation struct {
	IP       string `json:"ip"`
	Country  string `json:"country"`
	Region   string `json:"region"`
	City     string `json:"city"`
	Timezone string `json:"timezone"`
}

func (o observation) location() exitpolicy.Location {
	return exitpolicy.Location{
		IP: o.IP, CountryCode: strings.ToUpper(strings.TrimSpace(o.Country)),
		Region: strings.Join(strings.Fields(o.Region), " "), City: strings.Join(strings.Fields(o.City), " "),
		Timezone: o.Timezone,
	}
}

type request struct {
	Operation   string        `json:"operation"`
	Scope       string        `json:"scope"`
	Anchor      *observation  `json:"anchor"`
	Observation observation   `json:"observation"`
	Proxy       string        `json:"proxy,omitempty"`
	Fixture     *probeFixture `json:"fixture,omitempty"`
}

type response struct {
	State       exitpolicy.State `json:"state"`
	Message     string           `json:"message"`
	Observation *observation     `json:"observation,omitempty"`
	Provider    string           `json:"provider,omitempty"`
	RetryAfter  string           `json:"retry_after,omitempty"`
}

func evaluate(req request) (exitpolicy.State, string) {
	if req.Operation != "ip" && req.Operation != "evaluate" {
		return exitpolicy.Unknown, "无法识别出口规则操作"
	}
	current := req.Observation.location()
	state, reason := exitpolicy.CheckExitIP(current.IP)
	if req.Operation == "ip" || state != exitpolicy.Passed {
		return state, reason
	}
	var policy exitpolicy.Policy
	switch req.Scope {
	case "fixed":
		policy.Mode = "static"
	case "country", "region", "city", "any":
		policy.Mode, policy.Scope = "dynamic", req.Scope
	default:
		return exitpolicy.Unknown, "无法识别出口范围"
	}
	if req.Anchor == nil {
		policy = policy.BindMissing(current)
	} else {
		// Reconstruct the saved anchor without filling its missing fields
		// from a later observation. Rebinding is a separate host operation.
		anchor := req.Anchor.location()
		if policy.Mode == "static" {
			policy.IP = anchor.IP
		} else if policy.Scope != "any" {
			policy.CountryCode = anchor.CountryCode
			if policy.Scope == "region" || policy.Scope == "city" {
				policy.Region = anchor.Region
			}
			if policy.Scope == "city" {
				policy.City = anchor.City
			}
		}
	}
	return policy.Evaluate(current.IP, &current)
}

func run(input io.Reader, output io.Writer) error {
	const maxInput = 16384
	reply := response{State: exitpolicy.Unknown, Message: "出口规则请求格式无效"}
	data, err := io.ReadAll(io.LimitReader(input, maxInput+1))
	var req request
	if err == nil && len(data) <= maxInput && json.Unmarshal(data, &req) == nil {
		switch req.Operation {
		case "observe", "measure", "locate":
			reply = probe(req)
		case "validate":
			reply = validated(req)
		default:
			reply.State, reply.Message = evaluate(req)
		}
	}
	return json.NewEncoder(output).Encode(reply)
}

func main() {
	if err := run(os.Stdin, os.Stdout); err != nil {
		os.Exit(1)
	}
}
