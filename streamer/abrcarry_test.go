package main

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"
)

// panelEvents: the stream events the engine sends, as the panel gets them
func panelEvents(t *testing.T) func() []string {
	var mu sync.Mutex
	var got []string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/internal/stream_event" {
			var ev struct{ Message string }
			json.NewDecoder(r.Body).Decode(&ev)
			mu.Lock()
			got = append(got, ev.Message)
			mu.Unlock()
		}
		w.Write([]byte("{}"))
	}))
	old := panelURL
	panelURL = srv.URL
	t.Cleanup(func() { panelURL = old; srv.Close() })
	return func() []string { mu.Lock(); defer mu.Unlock(); return append([]string(nil), got...) }
}

func TestFellWhy(t *testing.T) {
	s := time.Second
	if m := fellWhy(30*s, 26*s, 2*s, 2*s, nil); m != "" {
		t.Fatalf("fell with the clock: %q", m)
	}
	if m := fellWhy(16*s, 0, 2*s, 2*s, map[string]bool{"quality changed": true}); !strings.Contains(m, "16.0 s to 0.0 s in 2.0 s") || !strings.Contains(m, "(quality changed)") {
		t.Fatalf("16 s gone in 2 s after a switch: %q", m)
	}
	if m := fellWhy(21*s, 2*s, 1*s, 2*s, map[string]bool{"new connection to the source": true, "new manifest": true, "quality changed": false}); !strings.Contains(m, "(new connection to the source, new manifest)") {
		t.Fatalf("at a reconnect: %q", m)
	}
}

// the link slows down (0.8 Mb/s), adaptive quality goes down, then the source reconnects with ~20 s ready: the
// segments downloaded in 720p before play as they are (like a player's buffer), the lower quality only after them.
// Before, the last quality applied from the start: those segments were asked again in 360p, the buffer fell from
// 21 s to 2 s and the picture stopped. A ready buffer falling at once (here the downloads lost) is told with its cause
func TestDashReconnectKeepsLoweredBuffer(t *testing.T) {
	if testing.Short() {
		t.Skip("real time")
	}
	testSettings(t, func(s *Settings) {
		s.LatencyProfile, s.DashBuffer, s.Prebuffer, s.StallTimeout = "", 60, 10, 15
		applyProfile(s)
	})
	events := panelEvents(t)
	o := newCencOrigin(t, 4000)
	lo, _ := cencFixture(t, 400)
	mid, _ := cencFixture(t, 1500)
	o.ladder = []*ladderRep{{"l", 400, 640, 360, lo}, {"m", 1500, 960, 540, mid}, {"h", 4000, 1280, 720, o.v}}
	var link linkLimit
	serve := o.srv.Config.Handler
	o.srv.Config.Handler = http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !strings.HasSuffix(r.URL.Path, ".m4s") {
			serve.ServeHTTP(w, r)
			return
		}
		rec := httptest.NewRecorder()
		serve.ServeHTTP(rec, r)
		time.Sleep(20 * time.Millisecond)
		for k, v := range rec.Header() {
			w.Header()[k] = v
		}
		w.WriteHeader(rec.Code)
		link.write(w, rec.Body.Bytes())
	})
	link.kbps.Store(20000)
	h := testHub()
	h.id = 9893
	c := Content{ID: 9893, Sources: []string{o.url()}, Enabled: true, DRMKeys: cencKID + ":" + cencKey}
	c.Tracks.Adaptive = true
	h.cfg = c
	run := func(ctx context.Context, done chan struct{}) {
		defer close(done)
		for ctx.Err() == nil {
			h.pullDASH(ctx, c.Sources[0], "", &c, func() {})
			sleepCtx(ctx, 500*time.Millisecond)
		}
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go run(ctx, done)
	for end := time.Now().Add(90 * time.Second); time.Now().Before(end) && h.health().readyMs.Load() < 40000; time.Sleep(250 * time.Millisecond) {
	}
	link.kbps.Store(800)
	var ds *dashSession
	for end := time.Now().Add(60 * time.Second); time.Now().Before(end); time.Sleep(100 * time.Millisecond) {
		if ds = h.dash.Load(); ds != nil && ds.abrSwitches.Load() > 0 {
			break
		}
	}
	if ds == nil || ds.abrSwitches.Load() == 0 {
		cancel()
		<-done
		t.Fatalf("no step down (ready %d ms)", h.health().readyMs.Load())
	}
	time.Sleep(2 * time.Second)
	before, rb0 := h.health().readyMs.Load(), h.margin.moves[moveRebuffer].Load()
	cut := time.Now()
	cancel()
	<-done
	ctx, cancel = context.WithCancel(context.Background())
	defer cancel()
	done = make(chan struct{})
	go run(ctx, done)
	last, since := h.dashPos.Load(), time.Now()
	var most time.Duration
	least := int64(1 << 40)
	watch := func(d time.Duration) {
		for end := time.Now().Add(d); time.Now().Before(end); time.Sleep(100 * time.Millisecond) {
			if p := h.dashPos.Load(); p != last {
				last, since = p, time.Now()
			}
			most = max(most, time.Since(since))
			if time.Since(cut) > 3*time.Second {
				least = min(least, h.health().readyMs.Load())
			}
		}
	}
	keep, kept := 0, 0 // the pieces before the step to the lower quality, ready in 720p right after the reconnect
	dbg := func(when string) {
		nds := h.dash.Load()
		if nds == nil {
			return
		}
		l := nds.line(slot{kind: "video"})
		i := nextPiece(l, h.dashPos.Load())
		nds.mu.Lock()
		var b strings.Builder
		from := int64(1 << 62)
		if len(nds.steps) > 0 {
			from = nds.steps[len(nds.steps)-1].from
		}
		for _, pc := range l[i:min(len(l), i+14)] {
			st, _, _ := nds.readyLocked(pc)
			if when == "0.3s" && pc.start < from {
				keep++
				if pc.rep.id == "h" && st == segReady {
					kept++
				}
			}
			b.WriteString(pc.rep.id + "/" + []string{"P", "F", "I", "R"}[st] + " ")
		}
		t.Logf("%s after the reconnect, ahead of the output: %s", when, b.String())
		nds.mu.Unlock()
	}
	time.Sleep(300 * time.Millisecond)
	dbg("0.3s")
	watch(2 * time.Second)
	dbg("2.3s")
	watch(18 * time.Second)
	fell := 0
	for _, e := range events() {
		if strings.Contains(e, "faster than it plays") {
			fell++
		}
	}
	rebuf := float64(h.margin.moves[moveRebuffer].Load()-rb0) / 90000
	t.Logf("%.1f s ready at the reconnect, lowest after %.1f s, output ran dry %.1f s (longest gap between pieces %v), in 720p before the step %d of %d ready, fell events %d",
		float64(before)/1000, float64(least)/1000, rebuf, most.Round(100*time.Millisecond), kept, keep, fell)
	if kept < keep-1 || least < before/2 || rebuf > 0 {
		t.Fatal("the reconnect did not keep what was downloaded in the higher quality")
	}
	if fell != 0 {
		t.Fatalf("a buffer kept told as fallen: %v", events())
	}
	// the downloads ahead lost at once (nothing else changing): told, with what is missing
	nds := h.dash.Load()
	nds.mu.Lock()
	for k, e := range nds.cache {
		select {
		case <-e.done:
			if e.rep.Load() != nil {
				delete(nds.cache, k)
			}
		default:
		}
	}
	nds.mu.Unlock()
	watch(5 * time.Second)
	var msg string
	for _, e := range events() {
		if strings.Contains(e, "faster than it plays") {
			msg = e
		}
	}
	t.Logf("told: %s", msg)
	if !strings.Contains(msg, "(nothing else changed): first missing ") {
		t.Fatalf("a buffer lost at once not told: %v", events())
	}
}
