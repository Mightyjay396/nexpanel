package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// srcOf: the source a hub plays (0: the first)
func srcOf(h *Hub) int {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.srcIdx
}

// tsServer: an MPEG-TS source; play(n) says how connection n (1, 2...) goes: bytes per second for how long (then
// nothing, the connection left open), or refuse
type tsPlan struct {
	rate   int           // bytes per second
	for_   time.Duration // then nothing
	refuse bool
}

func tsServer(t *testing.T, plan func(n int) tsPlan) (*httptest.Server, *atomic.Int32) {
	gen := &tsGen{}
	var mu sync.Mutex
	var conns atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		pl := plan(int(conns.Add(1)))
		if pl.refuse {
			http.Error(w, "gone", http.StatusNotFound)
			return
		}
		w.Header().Set("Content-Type", "video/mp2t")
		for t0 := time.Now(); time.Since(t0) < pl.for_ && r.Context().Err() == nil; {
			mu.Lock()
			b := gen.second(pl.rate)
			mu.Unlock()
			for len(b) > 0 && r.Context().Err() == nil { // at its rate, a little at a time
				k := min(len(b), max(188, pl.rate/10/188*188))
				if _, err := w.Write(b[:k]); err != nil {
					return
				}
				w.(http.Flusher).Flush()
				b = b[k:]
				time.Sleep(100 * time.Millisecond)
			}
		}
		<-r.Context().Done()
	}))
	t.Cleanup(srv.Close)
	return srv, &conns
}

// switchedAfter: how long after from the hub plays source idx (fails after limit)
func switchedAfter(t *testing.T, h *Hub, idx int, from time.Time, limit time.Duration) time.Duration {
	for time.Since(from) < limit {
		time.Sleep(200 * time.Millisecond)
		if srcOf(h) == idx && h.status() == "online" {
			return time.Since(from)
		}
	}
	t.Fatalf("still on source %d %s after", srcOf(h)+1, limit)
	return 0
}

// like XC VM's puller: an MPEG-TS source that freezes counts as stalled after 8 s without a byte, is asked again once
// (3 s to bring something), then the backup plays: about 11 s, 2 connections to the frozen source
func TestBackupTSFreeze(t *testing.T) {
	if testing.Short() {
		t.Skip("real time")
	}
	testSettings(t, func(st *Settings) { st.StallTimeout, st.ReconnTries, st.ReconnDelay = 15, 3, 3 })
	var froze atomic.Int64
	bad, conns := tsServer(t, func(n int) tsPlan {
		if n == 1 {
			return tsPlan{rate: 250000, for_: 6 * time.Second}
		}
		return tsPlan{} // asked again: connected, nothing at all
	})
	good := httptest.NewServer(tsSource(t))
	defer good.Close()
	h := getHub(990501, Content{Sources: []string{bad.URL + "/a.ts", good.URL + "/b.ts"}, Enabled: true, AlwaysOn: true})
	defer stopHub(990501, true)
	for t0 := time.Now(); h.status() != "online"; time.Sleep(100 * time.Millisecond) {
		if time.Since(t0) > 10*time.Second {
			t.Fatal("source 1 never played")
		}
	}
	for froze.Load() == 0 {
		if in := h.inAt.Load(); in > 0 && time.Since(time.UnixMilli(in)) > 300*time.Millisecond {
			froze.Store(in)
		}
		time.Sleep(50 * time.Millisecond)
	}
	d := switchedAfter(t, h, 1, time.UnixMilli(froze.Load()), 30*time.Second)
	t.Logf("backup playing %s after the last byte, %d connections to the frozen source", d.Round(100*time.Millisecond), conns.Load())
	if d < 10*time.Second || d > 14*time.Second {
		t.Fatalf("backup after %s, want about 11 s (8 s without a byte + 3 s for the reconnect)", d.Round(time.Second))
	}
	if n := conns.Load(); n != 2 {
		t.Fatalf("%d connections to the frozen source, want 2 (asked again once)", n)
	}
}

// a source that stalls but answers again at once stays: no backup
func TestBackupTSReconnectKeeps(t *testing.T) {
	if testing.Short() {
		t.Skip("real time")
	}
	bad, conns := tsServer(t, func(n int) tsPlan {
		if n == 1 {
			return tsPlan{rate: 250000, for_: 5 * time.Second}
		}
		return tsPlan{rate: 250000, for_: time.Hour}
	})
	good := httptest.NewServer(tsSource(t))
	defer good.Close()
	h := getHub(990505, Content{Sources: []string{bad.URL + "/a.ts", good.URL + "/b.ts"}, Enabled: true, AlwaysOn: true})
	defer stopHub(990505, true)
	time.Sleep(25 * time.Second)
	if srcOf(h) != 0 || conns.Load() != 2 {
		t.Fatalf("on source %d with %d connections to source 1, want source 1 asked again once and kept", srcOf(h)+1, conns.Load())
	}
}

// a slow source (bytes still coming, a trickle) never gives way to the backup
func TestBackupTSSlowKeeps(t *testing.T) {
	if testing.Short() {
		t.Skip("real time")
	}
	bad, conns := tsServer(t, func(n int) tsPlan { return tsPlan{rate: 3760, for_: time.Hour} }) // 2 packets every 100 ms
	good := httptest.NewServer(tsSource(t))
	defer good.Close()
	h := getHub(990506, Content{Sources: []string{bad.URL + "/a.ts", good.URL + "/b.ts"}, Enabled: true, AlwaysOn: true})
	defer stopHub(990506, true)
	time.Sleep(25 * time.Second)
	if srcOf(h) != 0 || conns.Load() != 1 {
		t.Fatalf("on source %d with %d connections to the slow source, want it kept", srcOf(h)+1, conns.Load())
	}
}

// hlsServer: an HLS source of 2 s segments, live from start; frozen (its playlist stops moving) from freezeAt; slow:
// the segments after slowAt come in over slowFor (bytes all along)
func hlsServer(t *testing.T, freezeAt, slowAt, slowFor time.Duration) (*httptest.Server, time.Time) {
	gen := &tsGen{}
	var mu sync.Mutex
	segs := map[int][]byte{}
	start := time.Now()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		now := time.Since(start)
		last := int(min(now, freezeAt) / (2 * time.Second))
		if strings.HasSuffix(r.URL.Path, ".m3u8") {
			b := fmt.Sprintf("#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:2\n#EXT-X-MEDIA-SEQUENCE:%d\n", max(0, last-4))
			for n := max(0, last-4); n <= last; n++ {
				b += fmt.Sprintf("#EXTINF:2.0,\nseg%d.ts\n", n)
			}
			w.Header().Set("Content-Type", "application/vnd.apple.mpegurl")
			io.WriteString(w, b)
			return
		}
		var n int
		fmt.Sscanf(strings.TrimPrefix(r.URL.Path, "/seg"), "%d", &n)
		mu.Lock()
		if segs[n] == nil {
			segs[n] = append(gen.second(150000), gen.second(150000)...)
		}
		b := segs[n]
		mu.Unlock()
		w.Header().Set("Content-Type", "video/mp2t")
		if slowFor > 0 && now > slowAt {
			for k := 0; k < 20 && r.Context().Err() == nil; k++ { // in 20 pieces over slowFor
				w.Write(b[len(b)*k/20 : len(b)*(k+1)/20])
				w.(http.Flusher).Flush()
				time.Sleep(slowFor / 20)
			}
			return
		}
		w.Write(b)
	}))
	t.Cleanup(srv.Close)
	return srv, start
}

// an HLS source whose playlist stops moving: stalled 8 s after the next segment was due, asked again (nothing new comes:
// it goes on after the last segment played), then the backup plays; a viewer stays connected
func TestBackupHLSFreeze(t *testing.T) {
	if testing.Short() {
		t.Skip("real time")
	}
	testSettings(t, func(st *Settings) { st.StallTimeout, st.ReconnTries, st.ReconnDelay = 15, 3, 3 })
	hls, start := hlsServer(t, 10*time.Second, time.Hour, 0)
	good := httptest.NewServer(tsSource(t))
	defer good.Close()
	h := getHub(990502, Content{Sources: []string{hls.URL + "/live.m3u8", good.URL + "/b.ts"}, Enabled: true, AlwaysOn: true})
	defer stopHub(990502, true)
	edge := liveEdge(h)
	defer edge.Close()
	vctx, vcancel := context.WithCancel(context.Background())
	defer vcancel()
	var got atomic.Int64
	go func() {
		req, _ := http.NewRequestWithContext(vctx, "GET", edge.URL, nil)
		if resp, err := http.DefaultClient.Do(req); err == nil {
			buf := make([]byte, 64<<10)
			for {
				n, err := resp.Body.Read(buf)
				got.Add(int64(n))
				if err != nil {
					break
				}
			}
			resp.Body.Close()
		}
	}()
	froze := start.Add(10 * time.Second)
	d := switchedAfter(t, h, 1, froze, 40*time.Second)
	t.Logf("backup playing %s after the playlist froze", d.Round(100*time.Millisecond))
	// the last segment comes at ~10 s, the next is due 2 s later, stalled 8 s after that, 3 s for the reconnect
	if d < 11*time.Second || d > 17*time.Second {
		t.Fatalf("backup %s after the playlist froze, want about 13 s", d.Round(time.Second))
	}
	before := got.Load()
	time.Sleep(2 * time.Second)
	if got.Load() <= before {
		t.Fatal("the viewer gets nothing from the backup (cut at the switch?)")
	}
}

// an HLS segment that comes slowly (12 s for a 2 s segment, bytes all along) does not give way to the backup
func TestBackupHLSSlowSegmentKeeps(t *testing.T) {
	if testing.Short() {
		t.Skip("real time")
	}
	testSettings(t, func(st *Settings) { st.StallTimeout, st.ReconnTries, st.ReconnDelay = 15, 3, 3 })
	hls, _ := hlsServer(t, time.Hour, 6*time.Second, 12*time.Second)
	good := httptest.NewServer(tsSource(t))
	defer good.Close()
	h := getHub(990507, Content{Sources: []string{hls.URL + "/live.m3u8", good.URL + "/b.ts"}, Enabled: true, AlwaysOn: true})
	defer stopHub(990507, true)
	for t0 := time.Now(); time.Since(t0) < 30*time.Second; time.Sleep(200 * time.Millisecond) {
		if srcOf(h) != 0 {
			t.Fatalf("went to the backup after %s on slow segments", time.Since(t0).Round(time.Second))
		}
	}
}

// outage lines: while the source gives nothing, one line per period (failed requests, reconnections, last error, proxy),
// one more when it answers again; a proxy is shown by its name in Proxies
func TestOutageLines(t *testing.T) {
	if testing.Short() {
		t.Skip("real time")
	}
	lines := captureEvents(t, 990503)
	oldEvery := outageEvery
	outageEvery = 2 * time.Second
	defer func() { outageEvery = oldEvery }()
	testSettings(t, func(st *Settings) { st.StallTimeout, st.ReconnTries, st.ReconnDelay = 3, 3, 1 })
	var down atomic.Bool
	src := tsSource(t)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if down.Load() {
			http.Error(w, "bad gateway", http.StatusBadGateway)
			return
		}
		src.ServeHTTP(w, r)
	}))
	defer srv.Close()
	h := getHub(990503, Content{Sources: []string{srv.URL + "/a.ts"}, Enabled: true, AlwaysOn: true})
	defer stopHub(990503, true)
	for t0 := time.Now(); h.status() != "online"; time.Sleep(200 * time.Millisecond) {
		if time.Since(t0) > 15*time.Second {
			t.Fatal("never online")
		}
	}
	down.Store(true)
	h.lastData.Store(0)
	srv.CloseClientConnections()
	time.Sleep(9 * time.Second)
	down.Store(false)
	time.Sleep(6 * time.Second)
	got := lines()
	t.Logf("lines:\n%s", got)
	if !strings.Contains(got, "still not answering after") || !strings.Contains(got, "failed attempts), last error") || !strings.Contains(got, "via direct") {
		t.Fatal("no outage line with its attempts and proxy")
	}
	if !strings.Contains(got, "last error: HTTP 502,") {
		t.Fatal("the outage line does not give the last error")
	}
	if !strings.Contains(got, "answers again after") {
		t.Fatal("no line when the source answers again")
	}
	sum := sha256.Sum256([]byte("http://user:pw@10.0.0.9:3128"))
	testSettings(t, func(st *Settings) { st.ProxyNames = map[string]string{hex.EncodeToString(sum[:8]): "Telus-03"} })
	if l := proxyLabel("http://user:pw@10.0.0.9:3128"); l != "proxy Telus-03" {
		t.Fatalf("proxyLabel = %q, want its name", l)
	}
	if l := proxyLabel("http://other:3128"); l != "a proxy" {
		t.Fatalf("proxyLabel of an unknown proxy = %q (its address must not show)", l)
	}
}

// a DASH source whose segments stop coming: the outage lines count the failed segment requests, one line when it is back
func TestOutageLinesDash(t *testing.T) {
	if testing.Short() {
		t.Skip("real time")
	}
	lines := captureEvents(t, 990504)
	old := outageEvery
	outageEvery = 3 * time.Second
	defer func() { outageEvery = old }()
	testSettings(t, func(st *Settings) { st.DashDelay, st.Prebuffer, st.StallTimeout = 12, 4, 5 })
	s := &ssaiSrc{ast: time.Now().Truncate(time.Second).Add(-56 * time.Second), adFrom: 1e9, adTo: 1e9, hits: map[string]int{}, stallFrom: 66, stallTo: 90}
	srv := httptest.NewServer(s)
	defer srv.Close()
	getHub(990504, Content{Sources: []string{srv.URL + "/live.mpd"}, Enabled: true, AlwaysOn: true})
	defer stopHub(990504, true)
	for s.now() < 104 {
		time.Sleep(500 * time.Millisecond)
	}
	got := lines()
	t.Logf("lines:\n%s", got)
	if !strings.Contains(got, "still not answering after") || !strings.Contains(got, "failed segment requests") {
		t.Fatal("no outage line with the failed segment requests")
	}
	if !strings.Contains(got, "answers again after") {
		t.Fatal("no line when the source answers again")
	}
}

// a channel that came out of an outage at the live edge, with a long buffer (24 s): the picture comes back once the
// prebuffer + resumeAhead are there, not after the whole buffer is rebuilt
func TestDashResumeSoon(t *testing.T) {
	if testing.Short() {
		t.Skip("real time")
	}
	s := &ssaiSrc{ast: time.Now().Truncate(time.Second).Add(-56 * time.Second), adFrom: 1e9, adTo: 1e9, hits: map[string]int{}, stallFrom: 70, stallTo: 76}
	srv := httptest.NewServer(s)
	defer srv.Close()
	h := testHub()
	testSettings(t, func(st *Settings) { st.DashDelay, st.Prebuffer, st.StallTimeout = 24, 4, 8 })
	c := Content{ID: 1, Sources: []string{srv.URL + "/live.mpd"}, Enabled: true}
	run := func(until float64) {
		ctx, cancel := context.WithCancel(context.Background())
		done := make(chan struct{})
		go func() {
			defer close(done)
			for ctx.Err() == nil {
				h.pullDASH(ctx, c.Sources[0], "", &c, func() {})
				sleepCtx(ctx, 500*time.Millisecond)
			}
		}()
		var last int64
		var frozeAt float64
		for s.now() < until {
			time.Sleep(250 * time.Millisecond)
			if p := h.dashPos.Load(); p != last {
				if frozeAt > 0 && s.now()-frozeAt > 3 {
					t.Logf("output moved again %.1f s after it stopped", s.now()-frozeAt)
				}
				last, frozeAt = p, 0
			} else if frozeAt == 0 {
				frozeAt = s.now()
			}
		}
		cancel()
		<-done
	}
	run(62)
	if o := h.dout; o != nil {
		o.pos = int64(s.now()+1) * 90000 // the margin lost: at the live edge
		h.dashPos.Store(o.pos)
	}
	run(100)
	after := s.now() - float64(h.dashPos.Load())/90000
	t.Logf("margin to live after the stall %.1f s (prebuffer 4 s + resumeAhead 8 s, the buffer is 24 s)", after)
	if after > 16 {
		t.Fatalf("margin %.1f s after the stall: the output waited for the whole buffer", after)
	}
	if after < 5 {
		t.Fatalf("margin %.1f s after the stall, want ~8 (resumeAhead)", after)
	}
}

// captureEvents: the channel's log lines sent to the panel, joined
func captureEvents(t *testing.T, id int64) func() string {
	var mu sync.Mutex
	var lines []string
	panel := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/internal/stream_event" {
			var ev struct {
				ID      int64  `json:"id"`
				Message string `json:"message"`
			}
			json.NewDecoder(r.Body).Decode(&ev)
			if ev.ID == id {
				mu.Lock()
				lines = append(lines, ev.Message)
				mu.Unlock()
			}
		}
		io.WriteString(w, "{}")
	}))
	old := panelURL
	panelURL = panel.URL
	t.Cleanup(func() { panelURL = old; panel.Close() })
	return func() string {
		mu.Lock()
		defer mu.Unlock()
		return strings.Join(lines, "\n")
	}
}

func TestOutageGap(t *testing.T) {
	for _, c := range []struct{ d, want time.Duration }{{time.Minute, 0}, {5 * time.Minute, 0}, {6 * time.Minute, 5 * time.Minute}, {2 * time.Hour, time.Hour}} {
		if g := outageGap(c.d); g != c.want {
			t.Fatalf("outageGap(%s) = %s, want %s", c.d, g, c.want)
		}
	}
}

// a DASH channel without backup whose source stops answering (its requests hang for good) for 30 s: once its buffer runs
// out it is asked again every few seconds, so it plays again seconds after the source is back (not a minute later)
func TestDashAloneBackFast(t *testing.T) {
	if testing.Short() {
		t.Skip("real time")
	}
	testSettings(t, func(st *Settings) { st.DashDelay, st.Prebuffer, st.StallTimeout = 12, 4, 15 })
	s := &ssaiSrc{ast: time.Now().Truncate(time.Second).Add(-56 * time.Second), adFrom: 1e9, adTo: 1e9, hits: map[string]int{}, stallFrom: 66, stallTo: 96, stallDead: true}
	srv := httptest.NewServer(s)
	defer srv.Close()
	h := getHub(990508, Content{Sources: []string{srv.URL + "/live.mpd"}, Enabled: true, AlwaysOn: true})
	defer stopHub(990508, true)
	for s.now() < 96 {
		time.Sleep(250 * time.Millisecond)
	}
	at := h.dashPos.Load()
	for s.now() < 130 {
		time.Sleep(250 * time.Millisecond)
		if p := h.dashPos.Load(); p > at+90000 && h.status() == "online" {
			d := s.now() - 96
			t.Logf("playing again %.1f s after the source answered again", d)
			if d > 12 {
				t.Fatalf("playing again %.1f s after the source came back, want within seconds", d)
			}
			return
		}
	}
	t.Fatal("not playing 34 s after the source came back")
}

// a DASH channel without backup whose proxy hangs (no error to fail over on): a reconnect that does not even get the
// manifest has the next one go by another proxy of its group: playing again within seconds of running dry
func TestDashQuickDeadProxy(t *testing.T) {
	if testing.Short() {
		t.Skip("real time")
	}
	testSettings(t, func(st *Settings) { st.DashDelay, st.Prebuffer, st.StallTimeout = 12, 4, 15 })
	setSwitch(t, false)
	setFailover(t, true)
	s := &ssaiSrc{ast: time.Now().Truncate(time.Second).Add(-56 * time.Second), adFrom: 1e9, adTo: 1e9, hits: map[string]int{}}
	srv := httptest.NewServer(s)
	defer srv.Close()
	var hang atomic.Bool
	var hits atomic.Int32
	hung := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if hang.Load() {
			<-r.Context().Done()
			return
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
	defer hung.Close()
	alive := fwdProxy(t, 0, &hits)
	h := getHub(990509, Content{ID: 990509, Sources: []string{srv.URL + "/live.mpd"}, Enabled: true, AlwaysOn: true, Proxy: hung.URL, ProxyAlts: []string{alive}})
	defer stopHub(990509, true)
	for s.now() < 80 {
		time.Sleep(250 * time.Millisecond)
	}
	if hits.Load() != 0 {
		t.Fatalf("the other proxy asked %d times before the channel's own failed", hits.Load())
	}
	hang.Store(true)
	var dry time.Time
	var dryPos int64
	last, lastAt := h.dashPos.Load(), time.Now()
	for t0 := time.Now(); time.Since(t0) < 90*time.Second; time.Sleep(200 * time.Millisecond) {
		p := h.dashPos.Load()
		if p != last {
			last, lastAt = p, time.Now()
		}
		if dry.IsZero() && time.Since(lastAt) > 2*time.Second {
			dry, dryPos = lastAt, p
		}
		if !dry.IsZero() && p > dryPos+270000 && h.status() == "online" {
			d := time.Since(dry) - 3*time.Second
			t.Logf("proxy hung: ran dry %.1f s in, playing by the other proxy %.1f s after running dry (set aside %v)", dry.Sub(t0).Seconds(), d.Seconds(), pathOf(hung.URL).excluded())
			if hits.Load() == 0 || d > 10*time.Second {
				t.Fatalf("other proxy asked %d, hung one set aside %v, back after %v", hits.Load(), pathOf(hung.URL).excluded(), d)
			}
			return
		}
	}
	t.Fatalf("not playing 90 s after the proxy hung (other proxy asked %d)", hits.Load())
}
