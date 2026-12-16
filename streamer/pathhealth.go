package main

import (
	"context"
	"errors"
	"net"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

// proxy paths of a source: its proxy and the others of its proxy group (from the panel; none without a group). Like ExoPlayer and
// dash.js with several CDNs: a path that keeps failing is set aside pathExclude, its channels go by the others meanwhile (no
// restart), and the duplicate of a late segment leaves by another path. A source that refuses another exit (401 / 403 by
// another path) keeps its own proxy only. Settings > dash_proxy_switch (off by default): off, every channel stays on its
// own proxy (retries and duplicates included), like 1.2.144. Settings > dash_proxy_failover (on by default): like dash.js /
// Shaka base URL failover, a proxy that fails (unreachable, or it cannot reach the source) gives way to the others of its
// group, set aside 5 min; a slow proxy keeps its channels and their duplicates.
const (
	pathFails   = 3               // late / failed in a row on a path before it is set aside
	pathExclude = 5 * time.Minute // ExoPlayer's exclusion of a failing base URL
)

type pathState struct {
	mu       sync.Mutex
	bad      int
	out      time.Time // set aside until
	ewma     float64   // seconds per download, recent
	inflight atomic.Int32
}

var paths sync.Map // proxy URL ("" = direct) -> *pathState

func pathOf(p string) *pathState {
	if s, ok := paths.Load(p); ok {
		return s.(*pathState)
	}
	s, _ := paths.LoadOrStore(p, &pathState{})
	return s.(*pathState)
}

func (s *pathState) ok(took time.Duration) {
	s.mu.Lock()
	s.bad = 0
	if t := took.Seconds(); s.ewma == 0 {
		s.ewma = t
	} else {
		s.ewma = 0.8*s.ewma + 0.2*t
	}
	s.mu.Unlock()
}

// fail: late (beaten by another path, past its deadline) or the connection broke; the source's own refusals do not count
func (s *pathState) fail() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.bad++; s.bad >= pathFails && !time.Now().Before(s.out) {
		s.out, s.bad = time.Now().Add(pathExclude), 0
		return true
	}
	return false
}

func (s *pathState) excluded() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return time.Now().Before(s.out)
}

// load: what choosing this path costs now (downloads in flight first, then its recent speed)
func (s *pathState) load() float64 {
	s.mu.Lock()
	e := s.ewma
	s.mu.Unlock()
	return float64(s.inflight.Load()) + e/100
}

// pathsOf: the channel's own proxy then the others of its group (current list: the panel may change it while it plays)
func (d *dashSession) pathsOf() []string {
	ps := []string{d.c.Proxy}
	if d.alts == nil || !cfg().ProxySwitch && !cfg().ProxyFailover || d.altRefused.Load() || d.c.Proxy == "" {
		return ps
	}
	for _, a := range d.alts() {
		if a != "" && a != d.c.Proxy {
			ps = append(ps, a)
		}
	}
	return ps
}

// bestPath: the least loaded path that is not set aside, other than `not`; "", false when there is none
func bestPath(ps []string, not string) (string, bool) {
	best, ok, low := "", false, 0.0
	for _, p := range ps {
		if p == not {
			continue
		}
		s := pathOf(p)
		if s.excluded() {
			continue
		}
		if l := s.load(); !ok || l < low {
			best, ok, low = p, true, l
		}
	}
	return best, ok
}

// primaryPath: the channel's own proxy, unless it is set aside (then the least loaded of its group)
func (d *dashSession) primaryPath() string {
	ps := d.pathsOf()
	if d.pin != "" && slices.Contains(ps, d.pin) && !pathOf(d.pin).excluded() {
		return d.pin
	}
	if len(ps) == 1 || !pathOf(ps[0]).excluded() {
		return ps[0]
	}
	if p, ok := bestPath(ps[1:], ""); ok {
		return p
	}
	return ps[0]
}

// hedgePath: another path for the duplicate (the same one when the channel has no group)
func (d *dashSession) hedgePath(primary string) string {
	if !cfg().ProxySwitch {
		return primary // failover only: a duplicate is about lateness, it stays on the channel's path
	}
	if p, ok := bestPath(d.pathsOf(), primary); ok {
		return p
	}
	return primary
}

// via: one request by path p, counted in its load while it runs
func (d *dashSession) via(p string, f func() ([]byte, error)) ([]byte, error) {
	s := pathOf(p)
	s.inflight.Add(1)
	defer s.inflight.Add(-1)
	return f()
}

// pathResult: what a download by path p says about it
func (d *dashSession) pathResult(p string, err error, took time.Duration) {
	switch {
	case err == nil:
		pathOf(p).ok(took)
	case p != d.c.Proxy && (httpCode(err) == 401 || httpCode(err) == 403):
		d.altRefused.Store(true) // the source wants its own exit (address-bound links): no other path for this channel
	// a stuck connection is the channel's own (a fresh one is opened, unstick): not its proxy failing for every channel
	case errors.Is(err, errLate) || httpCode(err) == 0 && !errors.Is(err, context.Canceled) && !errors.Is(err, errNoKey) && !errors.Is(err, errConnStuck):
		sw := cfg().ProxySwitch
		if !sw && !proxyDown(err) {
			return // failover only: late or slow is not a failure of the proxy
		}
		if len(d.pathsOf()) > 1 && pathOf(p).fail() { // nothing to set aside for when the channel has a single path
			msg := "a source proxy keeps answering late: its channels go by the other proxies of its group for 5 min"
			if !sw {
				msg = "a source proxy cannot reach the source (" + shortErr(err).Error() + "): its channels go by the other proxies of its group for 5 min"
			}
			streamEvent(d.c.ID, "warning", msg)
		}
	}
}

// proxyDown: the proxy itself failed, not the source being slow: it cannot be reached (proxyconnect), or it answers the
// tunnel request with 502 / 503 / 504 (it could not reach the source: a WARP tunnel without Internet)
func proxyDown(err error) bool {
	if err == nil || httpCode(err) != 0 {
		return false
	}
	var oe *net.OpError
	if errors.As(err, &oe) && oe.Op == "proxyconnect" {
		return true
	}
	s := err.Error()
	return strings.HasSuffix(s, "Bad Gateway") || strings.HasSuffix(s, "Service Unavailable") || strings.HasSuffix(s, "Gateway Timeout")
}

// errLate: beaten by the same request on another path
var errLate = errors.New("beaten by another path")
