package main

import (
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// the channel's proxy answers segments 10 s late for 30 s (the manifest still answers), the other proxy of its group
// is fine: the margin to live the channel had is still there afterwards
func TestDashMarginProxyLate(t *testing.T) {
	if testing.Short() {
		t.Skip("real time")
	}
	testSettings(t, func(s *Settings) {
		s.LatencyProfile, s.DashBuffer, s.Prebuffer, s.StallTimeout = "", 60, 10, 15
		applyProfile(s)
	})
	setSwitch(t, true)
	setFailover(t, true)
	o := newCencOrigin(t, 1500)
	var late atomic.Bool
	px := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if late.Load() && strings.HasSuffix(r.URL.Path, ".m4s") {
			select {
			case <-time.After(10 * time.Second):
			case <-r.Context().Done():
				return
			}
		}
		out, _ := http.NewRequestWithContext(r.Context(), r.Method, r.URL.String(), nil)
		resp, err := http.DefaultTransport.RoundTrip(out)
		if err != nil {
			w.WriteHeader(502)
			return
		}
		defer resp.Body.Close()
		w.WriteHeader(resp.StatusCode)
		io.Copy(w, resp.Body)
	}))
	defer px.Close()
	var hits atomic.Int32
	alive := fwdProxy(t, 0, &hits)
	h := getHub(9716, Content{ID: 9716, Sources: []string{o.url()}, Enabled: true, DRMKeys: cencKID + ":" + cencKey, Proxy: px.URL, ProxyAlts: []string{alive}})
	t.Cleanup(func() { stopHub(9716, true) })
	waitPlaying(t, h, 30*time.Second)
	for end := time.Now().Add(40 * time.Second); time.Now().Before(end) && h.health().readyMs.Load() < 45000; time.Sleep(250 * time.Millisecond) {
	}
	time.Sleep(3 * time.Second)
	margin := func() float64 { return float64(h.health().listedMs.Load()) / 1000 }
	before, fails := margin(), h.fails.Load()
	late.Store(true)
	low := before
	for end := time.Now().Add(30 * time.Second); time.Now().Before(end); time.Sleep(250 * time.Millisecond) {
		low = min(low, margin())
	}
	late.Store(false)
	for end := time.Now().Add(40 * time.Second); time.Now().Before(end); time.Sleep(250 * time.Millisecond) {
		low = min(low, margin())
	}
	after := margin()
	st := h.dash.Load().stats()
	t.Logf("margin to live %.1f s before the proxy answered late, lowest %.1f s, %.1f s after; reconnects %d; other proxy asked %d; stats %v", before, low, after, h.fails.Load()-fails, hits.Load(), st)
	if after < before-4 {
		t.Errorf("the margin to live went from %.1f s to %.1f s", before, after)
	}
}

// no byte of any segment for 65 s (the manifest still answers, the buffer runs out), a viewer watching: the channel
// reconnects and goes on where it stopped, with the margin to live it had
func TestDashMarginStallViewer(t *testing.T) {
	if testing.Short() {
		t.Skip("real time")
	}
	testSettings(t, func(s *Settings) {
		s.LatencyProfile, s.DashBuffer, s.Prebuffer, s.StallTimeout = "", 60, 10, 15
		applyProfile(s)
	})
	o := newCencOrigin(t, 1500)
	var until atomic.Int64
	o.setHooks(func(rep string, n int64) time.Duration {
		return time.Until(time.Unix(0, until.Load()))
	}, nil)
	h := perfChannel(t, o, 9718)
	h.viewers.Add(1)
	defer h.viewers.Add(-1)
	waitPlaying(t, h, 30*time.Second)
	for end := time.Now().Add(40 * time.Second); time.Now().Before(end) && h.health().readyMs.Load() < 45000; time.Sleep(250 * time.Millisecond) {
	}
	time.Sleep(3 * time.Second)
	margin := func() float64 { return float64(h.health().listedMs.Load()) / 1000 }
	before, fails := margin(), h.fails.Load()
	until.Store(time.Now().Add(65 * time.Second).UnixNano())
	low := before
	for end := time.Now().Add(110 * time.Second); time.Now().Before(end); time.Sleep(250 * time.Millisecond) {
		low = min(low, margin())
	}
	after := margin()
	t.Logf("margin to live %.1f s before a 65 s stall of the segments, lowest %.1f s, %.1f s after; reconnects %d; stats %v", before, low, after, h.fails.Load()-fails, h.dash.Load().stats())
	if after < before-4 {
		t.Errorf("the margin to live went from %.1f s to %.1f s", before, after)
	}
}

// the link carries the channel at 0.7x real speed for 100 s (one segment after the other), then recovers; a viewer
// watches: the margin to live is still there afterwards
func TestDashMarginSlowLink(t *testing.T) {
	if testing.Short() {
		t.Skip("real time")
	}
	testSettings(t, func(s *Settings) {
		s.LatencyProfile, s.DashBuffer, s.Prebuffer, s.StallTimeout = "", 60, 10, 15
		applyProfile(s)
	})
	o := newCencOrigin(t, 1500)
	var slow atomic.Bool
	var mu sync.Mutex
	var next time.Time
	o.setHooks(func(rep string, n int64) time.Duration {
		if !slow.Load() {
			return 0
		}
		mu.Lock()
		defer mu.Unlock()
		now := time.Now()
		next = maxTime(next, now).Add(1371 * time.Millisecond) // video + audio share it
		return next.Sub(now)
	}, nil)
	h := perfChannel(t, o, 9719)
	h.viewers.Add(1)
	defer h.viewers.Add(-1)
	waitPlaying(t, h, 30*time.Second)
	for end := time.Now().Add(40 * time.Second); time.Now().Before(end) && h.health().readyMs.Load() < 45000; time.Sleep(250 * time.Millisecond) {
	}
	time.Sleep(3 * time.Second)
	margin := func() float64 { return float64(h.health().listedMs.Load()) / 1000 }
	ready := func() float64 { return float64(h.health().readyMs.Load()) / 1000 }
	before, fails := margin(), h.fails.Load()
	slow.Store(true)
	low, lowR := before, ready()
	for end := time.Now().Add(150 * time.Second); time.Now().Before(end); time.Sleep(250 * time.Millisecond) {
		low, lowR = min(low, margin()), min(lowR, ready())
	}
	slow.Store(false)
	for end := time.Now().Add(50 * time.Second); time.Now().Before(end); time.Sleep(250 * time.Millisecond) {
		low = min(low, margin())
	}
	after := margin()
	t.Logf("margin to live %.1f s before 150 s at 0.7x, lowest %.1f s (ready lowest %.1f s), %.1f s after; reconnects %d; stats %v", before, low, lowR, after, h.fails.Load()-fails, h.dash.Load().stats())
	if after < before-4 {
		t.Errorf("the margin to live went from %.1f s to %.1f s", before, after)
	}
}

func maxTime(a, b time.Time) time.Time {
	if a.After(b) {
		return a
	}
	return b
}

// a margin to live that falls in one step, or by what moved the output ahead (holes closed, rebuffers, jumps,
// restarts), is told; a source that stops publishing (the margin falls with the clock) is not
func TestMarginWatchTells(t *testing.T) {
	line := func(end int64) []piece { return []piece{{start: end - 2*90000, end: end}} }
	var m marginWatch
	m.watch(9720, line(100*90000), piece{start: 50 * 90000})
	m.at = time.Now().Add(-2 * time.Second)
	m.watch(9720, line(100*90000), piece{start: 52 * 90000}) // source quiet 2 s: 2 s less
	if !m.log.IsZero() {
		t.Fatal("a quiet source told as a fall")
	}
	m.at = time.Now().Add(-2 * time.Second)
	m.watch(9720, line(102*90000), piece{start: 84 * 90000}) // the output 32 s further in 2 s
	if m.log.IsZero() {
		t.Fatal("a jump of the output not told")
	}
	m.log = time.Time{}
	m.ahead(moveRebuffer, 8*90000)
	m.ahead(moveHole, -5*90000) // a source going back: not a move ahead
	m.at = time.Now().Add(-2 * time.Second)
	m.watch(9720, line(104*90000), piece{start: 94 * 90000}) // 2 s of real time, 10 s further: 8 s by a rebuffer
	if m.log.IsZero() || m.told[moveRebuffer] != 8*90000 || m.moves[moveHole].Load() != 0 {
		t.Fatalf("a fall by a rebuffer not told: %v", m.stats())
	}
	if st := m.stats(); st["rebuffers"] != 8.0 || st["holes"] != 0.0 {
		t.Fatalf("stats %v", st)
	}
}
