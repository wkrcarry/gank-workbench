package exitpolicy

import "net/netip"

// CheckExitIP runs before a lookup, when no country evidence exists yet.
// A pass here only authorizes the caller to query for location. Evaluate
// subsequently requires real country evidence before it releases traffic.
func CheckExitIP(ip string) (State, string) {
	address, err := netip.ParseAddr(ip)
	state, message := CheckExitCountry(ip, nil)
	if err != nil || !address.Is4() || !address.IsGlobalUnicast() || address.IsPrivate() || mainlandListError != nil {
		return state, message
	}
	if state == Failed {
		return state, message
	}
	// IsGlobalUnicast includes several special-use assignments which do not
	// identify publicly routable client egress. Keep the workbench check here.
	for _, prefix := range specialIPv4 {
		if prefix.Contains(address) {
			if address == pcpAnycast || address == turnAnycast {
				break
			}
			return Unknown, "未取得有效的公网 IPv4 出口，外网保持关闭"
		}
	}
	return Passed, "出口 IP 已通过预检，仍需核验国家或地区"
}

var pcpAnycast = netip.MustParseAddr("192.0.0.9")
var turnAnycast = netip.MustParseAddr("192.0.0.10")
var specialIPv4 = []netip.Prefix{
	netip.MustParsePrefix("0.0.0.0/8"),
	netip.MustParsePrefix("100.64.0.0/10"),
	netip.MustParsePrefix("192.0.0.0/24"),
	netip.MustParsePrefix("192.0.2.0/24"),
	netip.MustParsePrefix("192.88.99.0/24"),
	netip.MustParsePrefix("198.18.0.0/15"),
	netip.MustParsePrefix("198.51.100.0/24"),
	netip.MustParsePrefix("203.0.113.0/24"),
	netip.MustParsePrefix("240.0.0.0/4"),
}
