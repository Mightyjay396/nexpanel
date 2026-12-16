package main

import (
	"context"
	"math"
	"net/http"
	"net/http/httptest"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

const ckKeys = "00112233445566778899aabbccddeeff"

// a source answering every request after `wait` (headers + body at the end: nothing comes before)
func slowSource(t *testing.T, wait time.Duration, hits *atomic.Int32) *httptest.Server {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits.Add(1)
		select {
		case <-time.After(wait):
		case <-r.Context().Done():
			return
		}
		w.Write([]byte(strings.Repeat("s", 100<<10)))
	}))
	t.Cleanup(srv.Close)
	return srv
}

func setHedge(v *bool) {
	setMu.Lock()
	set.HedgeClearKey = v
	setMu.Unlock()
}

// a segment that nothing answers for `slow` is asked twice, ClearKey included unless Settings turns it off
func TestHedgeClearKeyOption(t *testing.T) {
	var hits atomic.Int32
	srv := slowSource(t, 300*time.Millisecond, &hits)
	on, off := true, false
	defer setHedge(nil)
	for _, c := range []struct {
		name  string
		keys  string
		hedge *bool
		want  int32
	}{
		{"clearkey, setting absent (on by default)", ckKeys, nil, 2},
		{"clearkey, setting off", ckKeys, &off, 1},
		{"clearkey, setting on", ckKeys, &on, 2},
		{"no keys", "", nil, 2},
	} {
		setHedge(c.hedge)
		hits.Store(0)
		ds := newDashSession(srv.URL+"/live.mpd", Content{ID: 1, DRMKeys: c.keys})
		b, err := ds.hedged(context.Background(), srv.URL+"/1.m4s", "", 5*time.Second, 50*time.Millisecond, nil)
		if err != nil || len(b) != 100<<10 {
			t.Fatalf("%s: got %d bytes %v", c.name, len(b), err)
		}
		time.Sleep(100 * time.Millisecond)
		if n := hits.Load(); n != c.want {
			t.Fatalf("%s: %d requests, want %d", c.name, n, c.want)
		}
	}
}

// read ahead with time to spare: a slow segment is not asked twice; once a player waits for it, it is
func TestHedgeOnlyWhenAtRisk(t *testing.T) {
	var hits atomic.Int32
	srv := slowSource(t, 400*time.Millisecond, &hits)
	ds := newDashSession(srv.URL+"/live.mpd", Content{ID: 2, DRMKeys: ckKeys})
	e := ds.start(srv.URL+"/ahead.m4s", "", nil, 10*time.Second, 50*time.Millisecond, 20*time.Second)
	<-e.done
	if e.err != nil || hits.Load() != 1 || ds.st.hedged.Load() != 0 {
		t.Fatalf("read ahead: err %v, %d requests, %d duplicates", e.err, hits.Load(), ds.st.hedged.Load())
	}
	// read ahead, then the player asks for it while it is still stuck: the duplicate leaves at once
	var n atomic.Int32
	stuck := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if n.Add(1) == 1 {
			select {
			case <-time.After(3 * time.Second):
			case <-r.Context().Done():
				return
			}
		}
		w.Write([]byte("segment"))
	}))
	defer stuck.Close()
	ds.start(stuck.URL+"/2.m4s", "", nil, 10*time.Second, 50*time.Millisecond, 20*time.Second)
	time.Sleep(200 * time.Millisecond)
	t0 := time.Now()
	b, err := ds.load(context.Background(), stuck.URL+"/2.m4s", "", nil, 10*time.Second, 50*time.Millisecond)
	if err != nil || string(b) != "segment" || time.Since(t0) > time.Second || n.Load() != 2 {
		t.Fatalf("player waiting: %q %v after %v, %d requests", b, err, time.Since(t0), n.Load())
	}
}

// slow but on time (bytes flowing, about to end): never asked twice
func TestHedgeNotForTimelyDownload(t *testing.T) {
	var hits atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits.Add(1)
		w.Header().Set("Content-Length", "1000")
		for i := 0; i < 10; i++ {
			w.Write([]byte(strings.Repeat("x", 100)))
			w.(http.Flusher).Flush()
			time.Sleep(20 * time.Millisecond)
		}
	}))
	defer srv.Close()
	ds := newDashSession(srv.URL+"/live.mpd", Content{ID: 3, DRMKeys: ckKeys})
	b, err := ds.hedged(context.Background(), srv.URL+"/1.m4s", "", 5*time.Second, 150*time.Millisecond, nil)
	if err != nil || len(b) != 1000 || hits.Load() != 1 || ds.st.hedged.Load() != 0 {
		t.Fatalf("got %d %v, %d requests, %d duplicates", len(b), err, hits.Load(), ds.st.hedged.Load())
	}
}

// about 10 % of the bytes: after the starting allowance, a channel whose source is always slow gets no duplicate per segment
func TestHedgeBudget(t *testing.T) {
	var hits atomic.Int32
	srv := slowSource(t, 60*time.Millisecond, &hits)
	ds := newDashSession(srv.URL+"/live.mpd", Content{ID: 4, DRMKeys: ckKeys})
	for i := 0; i < 40; i++ {
		if _, err := ds.hedged(context.Background(), srv.URL+"/s.m4s", "", 5*time.Second, 10*time.Millisecond, nil); err != nil {
			t.Fatal(err)
		}
	}
	// 4 MB at start, 1 MB per duplicate whose size is not known yet, 50 KB earned per 100 KB segment (half)
	if h := ds.st.hedged.Load(); h != 5 {
		t.Fatalf("%d duplicates for 40 segments, want 5", h)
	}
	ds.hedgeMu.Lock()
	ds.hedgeBytes = hedgeBurst * 3
	ds.hedgeMu.Unlock()
	ds.hedgeEarn(0)
	if ds.hedgeBytes != hedgeBurst {
		t.Fatalf("saved up %d, cap %d", ds.hedgeBytes, hedgeBurst)
	}
}

// never piles up: one duplicate in flight per channel, hedgeMax on the server, every place given back, no goroutine left
func TestHedgeNeverPilesUp(t *testing.T) {
	var hits atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits.Add(1)
		select {
		case <-time.After(400 * time.Millisecond):
		case <-r.Context().Done():
			return
		}
		w.Write([]byte("seg"))
	}))
	defer srv.Close()
	base := runtime.NumGoroutine()
	// one channel, 10 segments at once: a single duplicate
	ds := newDashSession(srv.URL+"/live.mpd", Content{ID: 5, DRMKeys: ckKeys})
	var wg sync.WaitGroup
	for i := 0; i < 10; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			ds.hedged(context.Background(), srv.URL+"/one.m4s", "", 5*time.Second, 30*time.Millisecond, nil)
		}(i)
	}
	wg.Wait()
	if h := ds.st.hedged.Load(); h != 1 {
		t.Fatalf("one channel: %d duplicates in flight, want 1", h)
	}
	// more channels than hedgeMax at once: at most hedgeMax duplicates on the server
	var total atomic.Int64
	for i := 0; i < hedgeMax+30; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			d := newDashSession(srv.URL+"/live.mpd", Content{ID: int64(100 + i), DRMKeys: ckKeys})
			d.hedged(context.Background(), srv.URL+"/many.m4s", "", 5*time.Second, 30*time.Millisecond, nil)
			total.Add(d.st.hedged.Load())
		}(i)
	}
	wg.Wait()
	if total.Load() != hedgeMax {
		t.Fatalf("%d channels: %d duplicates, want hedgeMax %d", hedgeMax+30, total.Load(), hedgeMax)
	}
	time.Sleep(300 * time.Millisecond)
	if len(hedgeSlots) != 0 {
		t.Fatalf("%d server places not given back", len(hedgeSlots))
	}
	// the pooled keep-alive connections closed: what is left would be a leak
	client("").CloseIdleConnections()
	hedgeClient("").CloseIdleConnections()
	srv.CloseClientConnections()
	time.Sleep(300 * time.Millisecond)
	if g := runtime.NumGoroutine(); g > base+10 {
		t.Fatalf("goroutines %d -> %d", base, g)
	}
}

// a channel reading 30 s ahead from a slow source (2 s per segment): only the segments about to play are duplicated, the
// old way (every segment slower than 1.5 s) asked nearly all of them twice
func TestHedgeReadAheadOnlyAtRisk(t *testing.T) {
	var hits atomic.Int32
	srv := slowSource(t, 2*time.Second, &hits)
	ds := newDashSession(srv.URL+"/live.mpd", Content{ID: 6, DRMKeys: ckKeys})
	rep := &dashRep{kind: "video", ts: 90000, mediaTpl: "$Number$.m4s", base: srv.URL + "/", initURL: "i.mp4"}
	var lead []piece
	for k := int64(0); k < 15; k++ {
		lead = append(lead, piece{rep: rep, seg: dashSeg{t: k * 180000, d: 180000, num: k}, start: k * 180000, end: (k + 1) * 180000})
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	ds.ctx = ctx
	p := &dashPull{h: testHub(), ds: ds, slots: []slot{{kind: "video"}}}
	p.h.health().readyMs.Store(30000) // a full buffer: not the 2 at a time under half
	p.ahead(lead, 0, 30*time.Second, math.MaxInt64)
	for end := time.Now().Add(8 * time.Second); time.Now().Before(end); time.Sleep(100 * time.Millisecond) {
		ds.mu.Lock()
		left := 0
		for k, e := range ds.cache {
			if strings.Contains(k, ".m4s#") {
				select {
				case <-e.done:
				default:
					left++
				}
			}
		}
		ds.mu.Unlock()
		if left == 0 {
			break
		}
	}
	// init + 15 segments; 8 downloads at a time in any order: the ones playing in the first seconds may be duplicated
	if h, n := ds.st.hedged.Load(), hits.Load(); h < 1 || h > 3 || n != 16+int32(h) {
		t.Fatalf("15 segments read ahead: %d duplicates, %d requests (want 1 to 3, 16 + duplicates)", h, n)
	}
}
