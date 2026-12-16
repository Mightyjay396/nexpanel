package main

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

// the channel's own threshold: its 95th percentile once it has 20 downloads, between 0.5 s and the fixed one
func TestSlowLearned(t *testing.T) {
	d := newDashSession("http://x/live.mpd", Content{ID: 1})
	fixed := 3 * time.Second
	for i := 0; i < 19; i++ {
		d.lat.add(200 * time.Millisecond)
	}
	if s := d.slowFor(fixed); s != fixed {
		t.Fatalf("19 samples: %v, want the fixed %v", s, fixed)
	}
	d.lat.add(200 * time.Millisecond)
	if s := d.slowFor(fixed); s != slowFloor {
		t.Fatalf("fast channel: %v, want the floor %v", s, slowFloor)
	}
	for i := 0; i < latN; i++ {
		d.lat.add(time.Duration(10+i) * 20 * time.Millisecond) // 200 ms .. 1.46 s
	}
	if s := d.slowFor(fixed); s < 1300*time.Millisecond || s > 1460*time.Millisecond {
		t.Fatalf("p95 of 200 ms..1.46 s = %v", s)
	}
	for i := 0; i < latN; i++ {
		d.lat.add(5 * time.Second)
	}
	if s := d.slowFor(fixed); s != fixed {
		t.Fatalf("slow channel: %v, never later than the fixed %v", s, fixed)
	}
}

// a channel whose segments come in 0.2 s: a stuck segment gets its duplicate after 0.5 s, not 3 s
func TestHedgeUsesLearnedSlow(t *testing.T) {
	var n atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if n.Add(1) == 1 {
			select {
			case <-time.After(5 * time.Second):
			case <-r.Context().Done():
				return
			}
		}
		w.Write([]byte("seg"))
	}))
	defer srv.Close()
	d := newDashSession(srv.URL+"/live.mpd", Content{ID: 2, DRMKeys: ckKeys})
	for i := 0; i < latN; i++ {
		d.lat.add(200 * time.Millisecond)
	}
	t0 := time.Now()
	b, err := d.hedged(context.Background(), srv.URL+"/1.m4s", "", 10*time.Second, 3*time.Second, nil)
	if err != nil || string(b) != "seg" || time.Since(t0) > 1500*time.Millisecond || n.Load() != 2 {
		t.Fatalf("%q %v after %v, %d requests", b, err, time.Since(t0), n.Load())
	}
}

// the retries spread out (x 0.5 to 1.5) and the source's Retry-After is never shortened
func TestBackoffJitter(t *testing.T) {
	seen := map[time.Duration]bool{}
	for i := 0; i < 200; i++ {
		w := backoffJitter(2, errors.New("reset"))
		if w < time.Second || w > 3*time.Second {
			t.Fatalf("try 2 (2 s): %v", w)
		}
		seen[w] = true
		if r := backoffJitter(0, &statusErr{code: 503, wait: 4 * time.Second}); r < 4*time.Second || r > 4800*time.Millisecond {
			t.Fatalf("Retry-After 4 s: %v", r)
		}
	}
	if len(seen) < 50 {
		t.Fatalf("only %d different waits", len(seen))
	}
}

func cached(d *dashSession, k string, size int, used, need time.Duration) {
	e := &segEntry{done: make(chan struct{}), urgent: make(chan struct{}), at: time.Now(), data: make([]byte, size)}
	if used > 0 {
		e.used = time.Now().Add(-used)
	}
	e.need.Store(time.Now().Add(need).UnixNano())
	close(e.done)
	d.cache[k] = e
}

// past segCacheMax (down to 80 %): the played segments go first (oldest first), then the ones that play last; a download in
// progress is neither counted nor removed
func TestSegCacheCap(t *testing.T) {
	mb := 1 << 20
	sweep := func(d *dashSession) {
		d.mu.Lock()
		d.sweepLocked(time.Now())
		d.mu.Unlock()
	}
	d := newDashSession("http://x/live.mpd", Content{ID: 3})
	for i := 0; i < 100; i++ {
		cached(d, fmt.Sprintf("played-%03d", i), mb, time.Duration(100-i)*100*time.Millisecond, 0)
	}
	for i := 0; i < 150; i++ {
		cached(d, fmt.Sprintf("ahead-%03d", i), mb, 0, time.Duration(i+1)*200*time.Millisecond)
	}
	d.cache["downloading"] = &segEntry{done: make(chan struct{}), urgent: make(chan struct{}), at: time.Now()}
	sweep(d)
	if got := d.cacheBytes.Load(); got > segCacheMax()*4/5 || got < segCacheMax()*4/5-int64(mb) {
		t.Fatalf("kept %d MB, cap %d MB", got>>20, segCacheMax()>>20)
	}
	// 250 MB -> 153 MB: the 97 played longest ago go, the 3 just played and everything ahead stay
	for i := 0; i < 100; i++ {
		if (d.cache[fmt.Sprintf("played-%03d", i)] != nil) != (i >= 97) {
			t.Fatalf("played-%03d kept %v", i, d.cache[fmt.Sprintf("played-%03d", i)] != nil)
		}
	}
	if len(d.cache) != 3+150+1 || d.cache["downloading"] == nil || d.st.evicted.Load() != 97 {
		t.Fatalf("%d entries, evicted %d", len(d.cache), d.st.evicted.Load())
	}
	// nothing played: the ones that play last go
	d = newDashSession("http://x/live.mpd", Content{ID: 4})
	for i := 0; i < 250; i++ {
		cached(d, fmt.Sprintf("ahead-%03d", i), mb, 0, time.Duration(i+1)*200*time.Millisecond)
	}
	sweep(d)
	for i := 0; i < 250; i++ {
		if (d.cache[fmt.Sprintf("ahead-%03d", i)] != nil) != (i < 153) {
			t.Fatalf("ahead-%03d kept %v", i, d.cache[fmt.Sprintf("ahead-%03d", i)] != nil)
		}
	}
}

// the cache is cleaned without any new segment, and emptied when the channel stops
func TestSweeper(t *testing.T) {
	d := newDashSession("http://x/live.mpd", Content{ID: 4})
	cached(d, "played-long-ago", 1<<20, 20*time.Second, 0)
	cached(d, "played-now", 1<<20, time.Second, 0)
	old := &segEntry{done: make(chan struct{}), urgent: make(chan struct{}), at: time.Now().Add(-2 * time.Minute)}
	d.cache["stuck-download"] = old
	ctx, cancel := context.WithCancel(context.Background())
	go d.sweeper(ctx)
	time.Sleep(5500 * time.Millisecond)
	d.mu.Lock()
	n, keep := len(d.cache), d.cache["played-now"] != nil
	d.mu.Unlock()
	if n != 1 || !keep || d.cacheBytes.Load() != 1<<20 {
		t.Fatalf("after a sweep: %d entries (played-now kept %v), %d bytes", n, keep, d.cacheBytes.Load())
	}
	cancel()
	time.Sleep(100 * time.Millisecond)
	d.mu.Lock()
	n = len(d.cache)
	d.mu.Unlock()
	if n != 0 || d.cacheBytes.Load() != 0 {
		t.Fatalf("channel stopped: %d entries left", n)
	}
}

// a channel reading ahead from a fast source for a long time: RAM stays under the cap and the map does not grow
func TestSegCacheBounded(t *testing.T) {
	seg := strings.Repeat("s", 1<<20)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { w.Write([]byte(seg)) }))
	defer srv.Close()
	d := newDashSession(srv.URL+"/live.mpd", Content{ID: 5})
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	d.ctx = ctx
	for i := 0; i < 400; i++ {
		e := d.start(srv.URL+"/"+strings.Repeat("n", i%7)+string(rune('A'+i%50))+strings.Repeat("z", i/50)+".m4s", "", nil, 10*time.Second, time.Second, 20*time.Second)
		<-e.done
		if b := d.cacheBytes.Load(); b > segCacheMax() {
			t.Fatalf("segment %d: %d MB kept", i, b>>20)
		}
	}
	d.mu.Lock()
	n := len(d.cache)
	d.mu.Unlock()
	if int64(n) > segCacheMax()>>20+1 {
		t.Fatalf("%d segments of 1 MB kept", n)
	}
}
