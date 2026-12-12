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

// with a backup source a stalled source counts as down once clearly late; alone it keeps the stall timeout
func TestStallWith(t *testing.T) {
	one := &Hub{cfg: Content{Sources: []string{"http://a/1.ts"}}}
	two := &Hub{cfg: Content{Sources: []string{"http://a/1.ts", "http://b/2.ts"}}}
	for _, c := range []struct {
		h             *Hub
		base, seg, fl time.Duration
		want          time.Duration
	}{
		{one, 19 * time.Second, 4 * time.Second, 6 * time.Second, 19 * time.Second},
		{two, 19 * time.Second, 4 * time.Second, 6 * time.Second, 10 * time.Second},
		{two, 19 * time.Second, time.Second, 6 * time.Second, 6 * time.Second},
		{two, 25 * time.Second, 2 * time.Second, 8 * time.Second, 8 * time.Second},
		{two, 7 * time.Second, 6 * time.Second, 6 * time.Second, 7 * time.Second},
	} {
		if got := c.h.stallWith(c.base, c.seg, c.fl); got != c.want {
			t.Fatalf("stallWith(%s, %s, %s) with %d sources = %s, want %s", c.base, c.seg, c.fl, len(c.h.cfg.Sources), got, c.want)
		}
	}
}

// the production settings (3 attempts, 15 s stall): an MPEG-TS source that freezes gives way to the backup in
// seconds (before: 3 stalls of 15 s, about 2 min), with a single connection to it
func TestBackupFastOnTSFreeze(t *testing.T) {
	if testing.Short() {
		t.Skip("real time")
	}
	testSettings(t, func(st *Settings) { st.StallTimeout, st.ReconnTries, st.ReconnDelay = 15, 3, 3 })
	gen := &tsGen{}
	var conns atomic.Int32
	quit := make(chan struct{})
	frozeAt := make(chan time.Time, 1)
	flaky := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if conns.Add(1) > 1 {
			<-r.Context().Done() // asked again: nothing at all
			return
		}
		w.Header().Set("Content-Type", "video/mp2t")
		for t0 := time.Now(); time.Since(t0) < 6*time.Second && r.Context().Err() == nil; {
			w.Write(gen.second(250000))
			w.(http.Flusher).Flush()
			time.Sleep(time.Second)
		}
		frozeAt <- time.Now()
		select {
		case <-r.Context().Done():
		case <-quit:
		}
	}))
	defer flaky.Close()
	defer close(quit)
	good := httptest.NewServer(tsSource(t))
	defer good.Close()
	h := getHub(990501, Content{Sources: []string{flaky.URL + "/a.ts", good.URL + "/b.ts"}, Enabled: true, AlwaysOn: true})
	defer stopHub(990501, true)
	var froze time.Time
	select {
	case froze = <-frozeAt:
	case <-time.After(20 * time.Second):
		t.Fatal("source 1 never played")
	}
	for time.Since(froze) < 30*time.Second {
		time.Sleep(250 * time.Millisecond)
		h.mu.Lock()
		idx := h.srcIdx
		h.mu.Unlock()
		if idx == 1 && h.status() == "online" {
			d := time.Since(froze)
			if d > 12*time.Second {
				t.Fatalf("backup playing %s after the freeze, want about 8 s", d.Round(time.Second))
			}
			if n := conns.Load(); n != 1 {
				t.Fatalf("%d connections to the frozen source, want 1 (no retry on it first)", n)
			}
			t.Logf("backup playing %s after the freeze", d.Round(100*time.Millisecond))
			return
		}
	}
	t.Fatal("still on the frozen source 30 s after it froze")
}

// an HLS source (2 s segments) whose playlist stops moving: the backup plays within seconds; a viewer stays connected
func TestBackupFastOnHLSFreeze(t *testing.T) {
	if testing.Short() {
		t.Skip("real time")
	}
	testSettings(t, func(st *Settings) { st.StallTimeout, st.ReconnTries, st.ReconnDelay = 15, 3, 3 })
	gen := &tsGen{}
	var mu sync.Mutex
	segs := map[int][]byte{}
	start := time.Now()
	var frozen atomic.Int64 // unix ms when the playlist stopped moving
	hls := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		now := time.Since(start)
		if f := frozen.Load(); f == 0 && now > 10*time.Second {
			frozen.Store(time.Now().UnixMilli())
		}
		last := int(min(now, 10*time.Second) / (2 * time.Second))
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
		w.Write(b)
	}))
	defer hls.Close()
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
	for time.Since(start) < 45*time.Second {
		time.Sleep(250 * time.Millisecond)
		h.mu.Lock()
		idx := h.srcIdx
		h.mu.Unlock()
		f := frozen.Load()
		if idx == 1 && h.status() == "online" && f > 0 {
			d := time.Since(time.UnixMilli(f))
			if d > 12*time.Second {
				t.Fatalf("backup playing %s after the playlist froze, want about 6-8 s", d.Round(time.Second))
			}
			before := got.Load()
			time.Sleep(2 * time.Second)
			if got.Load() <= before {
				t.Fatal("the viewer gets nothing from the backup (cut at the switch?)")
			}
			t.Logf("backup playing %s after the playlist froze, the viewer kept its connection", d.Round(100*time.Millisecond))
			return
		}
	}
	t.Fatalf("still on the frozen HLS source (source %d)", h.srcIdx+1)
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
