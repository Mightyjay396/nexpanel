package main

import (
	"bufio"
	"net"
	"net/http"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

// Cloudflare edge ranges (refreshed daily from cloudflare.com/ips)
var cfDefault = []string{"173.245.48.0/20", "103.21.244.0/22", "103.22.200.0/22", "103.31.4.0/22", "141.101.64.0/18", "108.162.192.0/18",
	"190.93.240.0/20", "188.114.96.0/20", "197.234.240.0/22", "198.41.128.0/17", "162.158.0.0/15", "104.16.0.0/13", "104.24.0.0/14",
	"172.64.0.0/13", "131.0.72.0/22", "2400:cb00::/32", "2606:4700::/32", "2803:f800::/32", "2405:b500::/32", "2405:8100::/32",
	"2a06:98c0::/29", "2c0f:f248::/32"}

var cfNets atomic.Pointer[[]*net.IPNet]

func parseNets(list []string) []*net.IPNet {
	out := []*net.IPNet{}
	for _, c := range list {
		if _, n, err := net.ParseCIDR(strings.TrimSpace(c)); err == nil {
			out = append(out, n)
		}
	}
	return out
}

func cfLoop() {
	n := parseNets(cfDefault)
	cfNets.Store(&n)
	for {
		var list []string
		for _, u := range []string{"https://www.cloudflare.com/ips-v4", "https://www.cloudflare.com/ips-v6"} {
			if resp, err := panelClient.Get(u); err == nil {
				sc := bufio.NewScanner(resp.Body)
				for sc.Scan() {
					list = append(list, sc.Text())
				}
				resp.Body.Close()
			}
		}
		if p := parseNets(list); len(p) > 10 {
			cfNets.Store(&p)
		}
		time.Sleep(24 * time.Hour)
	}
}

func fromCloudflare(ip string) bool { return fromCloudflareIP(net.ParseIP(ip)) }

func fromCloudflareIP(a net.IP) bool { return a != nil && inNets(a, *cfNets.Load()) }

func inNets(a net.IP, nets []*net.IPNet) bool {
	for _, n := range nets {
		if n.Contains(a) {
			return true
		}
	}
	return false
}

// trustList: Settings > Integrations > Trusted proxies, one IP or CIDR per line (or comma-separated)
func trustList(list string) []*net.IPNet {
	var out []*net.IPNet
	for _, e := range strings.FieldsFunc(list, func(c rune) bool { return c == ',' || c == ';' || c == ' ' || c == '\t' || c == '\r' || c == '\n' }) {
		if a := net.ParseIP(e); a != nil {
			bits := 128
			if a.To4() != nil {
				bits = 32
			}
			out = append(out, &net.IPNet{IP: a, Mask: net.CIDRMask(bits, bits)})
		} else if _, n, err := net.ParseCIDR(e); err == nil {
			out = append(out, n)
		}
	}
	return out
}

// hdrIP: one address of a forwarded header: 1.2.3.4, 1.2.3.4:5678, [2001:db8::1]:443, "2001:db8::1"
func hdrIP(v string) net.IP {
	v = strings.Trim(strings.TrimSpace(v), `"`)
	if a := net.ParseIP(v); a != nil {
		return a
	}
	if h, _, err := net.SplitHostPort(v); err == nil {
		return net.ParseIP(h)
	}
	return nil
}

// fwdHeader: the viewer in a header set by a trusted proxy. A list (X-Forwarded-For) is read from the right, past
// the trusted proxies and Cloudflare, so an address written by the viewer itself is never taken. hop: only proxies
// in it (the farthest one is given).
func fwdHeader(r *http.Request, name string, trusted []*net.IPNet) (ip string, hop bool) {
	vals := r.Header.Values(name)
	var far net.IP
	for i := len(vals) - 1; i >= 0; i-- {
		parts := strings.Split(vals[i], ",")
		for j := len(parts) - 1; j >= 0; j-- {
			a := hdrIP(parts[j])
			switch {
			case a == nil && far == nil:
				return "", false
			case a == nil:
				return far.String(), true
			case !inNets(a, trusted) && !fromCloudflareIP(a):
				return a.String(), false
			}
			far = a
		}
	}
	if far == nil {
		return "", false
	}
	return far.String(), true
}

// realIP: the request comes from a trusted proxy: the viewer from its header ("auto": X-Forwarded-For, else
// X-Real-IP, CF-Connecting-IP, True-Client-IP); none: the proxy itself
func realIP(r *http.Request, s *Settings) string {
	if h := strings.TrimSpace(s.RealIPHeader); h != "" && !strings.EqualFold(h, "auto") {
		ip, _ := fwdHeader(r, h, s.trustNets)
		return ip
	}
	for _, h := range []string{"X-Forwarded-For", "X-Real-IP", "CF-Connecting-IP", "True-Client-IP"} {
		if ip, hop := fwdHeader(r, h, s.trustNets); ip != "" && !hop {
			return ip
		}
	}
	return ""
}

// clientIP: real viewer address (CF-Connecting-IP only when the request really comes from Cloudflare, the
// forwarded header only when it comes from one of Settings > Integrations > Trusted proxies)
func clientIP(r *http.Request) string {
	if h, ok := r.Context().Value(relayKey{}).(relayHit); ok {
		return h.ip
	}
	ip, _, _ := net.SplitHostPort(r.RemoteAddr)
	if v := r.Header.Get("X-Np-Viewer"); v != "" && net.ParseIP(v) != nil && gatewayOf(r) > 0 {
		return v
	}
	s := cfg()
	if !s.Cloudflare && len(s.trustNets) == 0 {
		return ip
	}
	a := net.ParseIP(ip)
	if s.Cloudflare && fromCloudflareIP(a) {
		if v := hdrIP(r.Header.Get("CF-Connecting-IP")); v != nil {
			return v.String()
		}
	}
	if a != nil && inNets(a, s.trustNets) {
		if v := realIP(r, &s); v != "" {
			return v
		}
	}
	return ip
}

// the forwarding headers a request came with (Settings > Integrations > Check)
func fwdNames(h http.Header) string {
	var out []string
	for _, k := range []string{"X-Forwarded-For", "X-Real-IP", "CF-Connecting-IP", "True-Client-IP", "Forwarded"} {
		if h.Get(k) != "" {
			out = append(out, k)
		}
	}
	return strings.Join(out, ", ")
}

// simple per-IP request limiter for stream/API endpoints
type floodEntry struct {
	n     int
	reset time.Time
}

var (
	floodMu   sync.Mutex
	floodHits = map[string]*floodEntry{}
)

// IPs a restreamer line played from in the last hour: no anti-flood limit for them (Settings > Restreamers)
var (
	rsMu  sync.Mutex
	rsIPs = map[string]time.Time{}
)

func noteRestreamer(ip string) {
	rsMu.Lock()
	defer rsMu.Unlock()
	now := time.Now()
	if len(rsIPs) > 5000 {
		for k, t := range rsIPs {
			if now.After(t) {
				delete(rsIPs, k)
			}
		}
	}
	rsIPs[ip] = now.Add(time.Hour)
}

func restreamerIP(ip string) bool {
	rsMu.Lock()
	defer rsMu.Unlock()
	t, ok := rsIPs[ip]
	return ok && time.Now().Before(t)
}

func floodOK(ip string) bool {
	s := cfg()
	if s.FloodLimit <= 0 || ipIn(ip, s.FloodExclude) || s.RsNoFlood && restreamerIP(ip) {
		return true
	}
	now := time.Now()
	floodMu.Lock()
	defer floodMu.Unlock()
	e := floodHits[ip]
	if e == nil || now.After(e.reset) {
		e = &floodEntry{reset: now.Add(time.Duration(max(1, s.FloodSeconds)) * time.Second)}
		floodHits[ip] = e
	}
	e.n++
	return e.n <= s.FloodLimit
}

func floodJanitor() {
	for range time.Tick(time.Minute) {
		now := time.Now()
		floodMu.Lock()
		for k, e := range floodHits {
			if now.After(e.reset) {
				delete(floodHits, k)
			}
		}
		floodMu.Unlock()
	}
}
