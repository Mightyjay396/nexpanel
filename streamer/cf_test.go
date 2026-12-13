package main

import (
	"net/http/httptest"
	"testing"
)

// Settings > Integrations > Trusted proxies: like Nginx set_real_ip_from + real_ip_header (recursive)
func TestTrustedProxyRealIP(t *testing.T) {
	n := parseNets(cfDefault)
	cfNets.Store(&n)
	setMu.Lock()
	old := set
	setMu.Unlock()
	defer func() { setMu.Lock(); set = old; setMu.Unlock() }()
	use := func(cf bool, list, hdr string) {
		setMu.Lock()
		set.Cloudflare, set.TrustedProxies, set.RealIPHeader, set.trustNets = cf, list, hdr, trustList(list)
		setMu.Unlock()
	}
	try := func(name, peer string, h map[string]string, want string) {
		t.Helper()
		r := httptest.NewRequest("GET", "/live/u/p/1.ts", nil)
		r.RemoteAddr = peer + ":40000"
		for k, v := range h {
			r.Header.Set(k, v)
		}
		if got := clientIP(r); got != want {
			t.Errorf("%s: got %s, want %s", name, got, want)
		}
	}
	xff := func(v string) map[string]string { return map[string]string{"X-Forwarded-For": v} }

	use(false, "", "auto")
	try("no trusted proxy: the sender", "10.0.0.5", xff("8.8.8.8"), "10.0.0.5")

	use(false, "10.0.0.5\n192.168.1.0/24", "auto")
	try("trusted proxy, X-Forwarded-For", "10.0.0.5", xff("8.8.8.8"), "8.8.8.8")
	try("trusted CIDR", "192.168.1.77", xff("8.8.8.8"), "8.8.8.8")
	try("not trusted: header ignored", "10.0.0.6", xff("8.8.8.8"), "10.0.0.6")
	try("viewer's own fake address skipped", "10.0.0.5", xff("1.1.1.1, 8.8.8.8"), "8.8.8.8")
	try("two proxies in a row", "10.0.0.5", xff("8.8.8.8, 192.168.1.9"), "8.8.8.8")
	try("Cloudflare then the proxy", "10.0.0.5", xff("8.8.8.8, 172.70.1.1"), "8.8.8.8")
	try("only Cloudflare in the list: CF-Connecting-IP", "10.0.0.5", map[string]string{"X-Forwarded-For": "172.70.1.1", "CF-Connecting-IP": "9.9.9.9"}, "9.9.9.9")
	try("X-Real-IP only", "10.0.0.5", map[string]string{"X-Real-IP": "8.8.4.4"}, "8.8.4.4")
	try("address with a port", "10.0.0.5", xff("8.8.8.8:51000"), "8.8.8.8")
	try("IPv6", "10.0.0.5", xff("[2001:db8::7]:443"), "2001:db8::7")
	try("garbage: the proxy", "10.0.0.5", xff("unknown"), "10.0.0.5")
	try("no header: the proxy", "10.0.0.5", nil, "10.0.0.5")

	use(false, "10.0.0.5", "X-Real-IP")
	try("chosen header only", "10.0.0.5", map[string]string{"X-Forwarded-For": "8.8.8.8", "X-Real-IP": "4.4.4.4"}, "4.4.4.4")
	use(false, "10.0.0.5", "X-Client-IP")
	try("custom header", "10.0.0.5", map[string]string{"X-Client-IP": "5.6.7.8"}, "5.6.7.8")

	use(true, "", "auto")
	try("Cloudflare direct (unchanged)", "172.70.1.1", map[string]string{"CF-Connecting-IP": "9.9.9.9"}, "9.9.9.9")
	try("CF-Connecting-IP from elsewhere ignored", "10.0.0.5", map[string]string{"CF-Connecting-IP": "9.9.9.9"}, "10.0.0.5")
}
