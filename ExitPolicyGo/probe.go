package main

import (
	"crypto/tls"
	"crypto/x509"
	_ "embed"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/netip"
	"net/url"
	"strconv"
	"strings"
	"time"
	"unicode"

	"workbench.local/exitpolicyhelper/internal/exitpolicy"
)

// Optional trust for a local integration-test origin. Only test callers put
// this in their private stdin request. No environment override or CA file is read.
type probeFixture struct {
	CA   string `json:"ca"`
	Fast bool   `json:"fast"`
}

func probe(req request) response {
	proxy, err := url.Parse(req.Proxy)
	if err != nil || proxy.Scheme != "http" || proxy.Hostname() == "" || proxy.User != nil ||
		(proxy.Path != "" && proxy.Path != "/") || proxy.RawQuery != "" || proxy.ForceQuery || proxy.Fragment != "" {
		return unknown("需要带端口且无需认证的 HTTP 代理。")
	}
	port, err := strconv.ParseUint(proxy.Port(), 10, 16)
	if err != nil || port == 0 {
		return unknown("代理端口无效。")
	}
	switch req.Scope {
	case "country", "fixed", "region", "city", "any":
	default:
		return unknown("无法识别出口范围。")
	}
	// Explicit ProxyURL applies even to loopback. Never use ProxyFromEnvironment.
	transport := &http.Transport{Proxy: http.ProxyURL(proxy), MaxResponseHeaderBytes: 32768}
	defer transport.CloseIdleConnections()
	client := &http.Client{Transport: transport, Timeout: 5 * time.Second,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	if f := req.Fixture; f != nil {
		roots := x509.NewCertPool()
		if !roots.AppendCertsFromPEM([]byte(f.CA)) {
			return unknown("无法读取测试证书。")
		}
		transport.TLSClientConfig = &tls.Config{RootCAs: roots, MinVersion: tls.VersionTLS12}
		if f.Fast {
			client.Timeout = time.Second
		}
	}
	return observe(req, func(endpoint string) ([]byte, error) { return fetch(client, endpoint) })
}

func fetch(client *http.Client, endpoint string) ([]byte, error) {
	req, err := http.NewRequest(http.MethodGet, endpoint, nil)
	if err != nil {
		return nil, err
	}
	// IP.SB asks API clients to identify themselves with their own User-Agent.
	req.Header.Set("User-Agent", "Gank-Workbench")
	r, err := client.Do(req)
	if err != nil {
		return nil, err
	}
	defer r.Body.Close()
	if r.StatusCode != http.StatusOK {
		if r.StatusCode == http.StatusTooManyRequests {
			return nil, &rateLimit{provider: r.Request.URL.Hostname(), retry: r.Header.Get("Retry-After")}
		}
		return nil, fmt.Errorf("HTTP %d", r.StatusCode)
	}
	const limit = 32768
	b, err := io.ReadAll(io.LimitReader(r.Body, limit+1))
	if len(b) > limit {
		return nil, errors.New("响应过大")
	}
	return b, err
}

type rateLimit struct{ provider, retry string }

func (e *rateLimit) Error() string { return e.provider + " 当前限流。" }

func unavailable(err error) response {
	var limit *rateLimit
	if errors.As(err, &limit) {
		return response{State: exitpolicy.Unknown, Message: limit.Error(), Provider: limit.provider, RetryAfter: limit.retry}
	}
	return unknown("通过指定代理未能取得一致的出口证据。")
}

func unknown(message string) response { return response{State: exitpolicy.Unknown, Message: message} }

// ISO 3166 alpha-2 codes from the public-domain IANA tzdb iso3166.tab.
const countries = " AD AE AF AG AI AL AM AO AQ AR AS AT AU AW AX AZ BA BB BD BE BF BG BH BI BJ BL BM BN BO BQ BR BS BT BV BW BY BZ CA CC CD CF CG CH CI CK CL CM CN CO CR CU CV CW CX CY CZ DE DJ DK DM DO DZ EC EE EG EH ER ES ET FI FJ FK FM FO FR GA GB GD GE GF GG GH GI GL GM GN GP GQ GR GS GT GU GW GY HK HM HN HR HT HU ID IE IL IM IN IO IQ IR IS IT JE JM JO JP KE KG KH KI KM KN KP KR KW KY KZ LA LB LC LI LK LR LS LT LU LV LY MA MC MD ME MF MG MH MK ML MM MN MO MP MQ MR MS MT MU MV MW MX MY MZ NA NC NE NF NG NI NL NO NP NR NU NZ OM PA PE PF PG PH PK PL PM PN PR PS PT PW PY QA RE RO RS RU RW SA SB SC SD SE SG SH SI SJ SK SL SM SN SO SR SS ST SV SX SY SZ TC TD TF TG TH TJ TK TL TM TN TO TR TT TV TW TZ UA UG UM US UY UZ VA VC VE VG VI VN VU WF WS YE YT ZA ZM ZW "

func validPlace(s string) bool { return len(s) <= 240 && strings.IndexFunc(s, unicode.IsControl) < 0 }

// Public-domain IANA 2026c zone names and links, from Go 1.27.5 lib/time/zoneinfo.zip.
// Compare the same identifiers on both hosts regardless of their installed tzdata.
//
//go:embed timezones.txt
var zoneNames string

var timezones = func() map[string]string {
	zones := make(map[string]string)
	for _, line := range strings.Split(zoneNames, "\n") {
		fields := strings.Fields(line)
		if len(fields) > 0 {
			zones[fields[0]] = fields[len(fields)-1]
		}
	}
	return zones
}()

func validated(req request) response {
	sample := req.Observation
	sample.Country = strings.ToUpper(strings.TrimSpace(sample.Country))
	if state, msg := exitpolicy.CheckExitIP(sample.IP); state != exitpolicy.Passed {
		return response{State: state, Message: msg}
	}
	if len(sample.Country) != 2 || !strings.Contains(countries, " "+sample.Country+" ") {
		return unknown("无法确认出口国家或地区。")
	}
	req.Operation, req.Observation = "evaluate", sample
	state, msg := evaluate(req)
	if state != exitpolicy.Passed {
		return response{State: state, Message: msg}
	}
	if !validPlace(sample.Region) || !validPlace(sample.City) {
		return unknown("位置服务返回的地名无效。")
	}
	sample.Timezone = timezones[sample.Timezone]
	if sample.Timezone == "" {
		return unknown("无法确认出口的 IANA 时区。")
	}
	sample.City = strings.Join(strings.Fields(sample.City), " ")
	sample.Region = strings.Join(strings.Fields(sample.Region), " ")
	return response{State: exitpolicy.Passed, Observation: &sample}
}

func observe(req request, get func(string) ([]byte, error)) response {
	ip := req.Observation.IP
	if req.Operation != "locate" {
		ip = ""
		for _, endpoint := range []string{"https://ipv4.icanhazip.com/", "https://api.ipify.org/"} {
			data, err := get(endpoint)
			if err != nil {
				return unavailable(err)
			}
			addr, err := netip.ParseAddr(strings.TrimSpace(string(data)))
			if err != nil || !addr.Is4() {
				return unknown("出口检测未返回有效的 IPv4 地址。")
			}
			if ip != "" && ip != addr.String() {
				return response{State: exitpolicy.Failed, Message: "两家检测服务看到不同的出口 IPv4。"}
			}
			ip = addr.String()
		}
	}
	if state, msg := exitpolicy.CheckExitIP(ip); state != exitpolicy.Passed {
		return response{State: state, Message: msg}
	}
	if req.Operation == "measure" {
		return response{State: exitpolicy.Passed, Observation: &observation{IP: ip}}
	}
	var first *observation
	for index, endpoint := range []string{"https://ipwho.is/" + ip + "?fields=success,ip,country_code,region,city,timezone.id", "https://api.ip.sb/geoip/" + ip} {
		data, err := get(endpoint)
		if err != nil {
			return unavailable(err)
		}
		var fields struct {
			IP           string
			Country      string `json:"country_code"`
			Region, City json.RawMessage
			Timezone     json.RawMessage
			Success      *bool
			Error        bool
		}
		if json.Unmarshal(data, &fields) != nil || fields.Error || (index == 0 && fields.Success == nil) || (fields.Success != nil && !*fields.Success) {
			return unknown("位置服务未能提供有效的查询结果。")
		}
		if fields.IP != ip {
			return unknown("位置服务返回的 IP 与当前代理出口不一致。")
		}
		sample := observation{IP: ip, Country: fields.Country}
		_ = json.Unmarshal(fields.City, &sample.City)
		_ = json.Unmarshal(fields.Region, &sample.Region)
		if json.Unmarshal(fields.Timezone, &sample.Timezone) != nil {
			var zone struct{ ID string }
			_ = json.Unmarshal(fields.Timezone, &zone)
			sample.Timezone = zone.ID
		}
		req.Observation = sample
		reply := validated(request{Scope: "any", Observation: sample})
		if reply.State != exitpolicy.Passed {
			return reply
		}
		if first == nil {
			first = reply.Observation
			continue
		}
		if first.Country != reply.Observation.Country || first.Timezone != reply.Observation.Timezone {
			return response{State: exitpolicy.Failed, Message: "两家位置服务报告的出口国家或时区不一致。"}
		}
	}
	req.Observation = *first
	return validated(req)
}
