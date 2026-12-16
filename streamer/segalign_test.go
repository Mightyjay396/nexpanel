package main

import (
	"context"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// one request that gives nothing (no byte for segIdle) while the others come is asked again, like a player's HTTP stack
// after a read timeout: it plays, nothing skipped, no reconnect, and the connection that works is kept
func TestDashStuckRequestRetried(t *testing.T) {
	if testing.Short() {
		t.Skip("real time")
	}
	off := false
	setHedge(&off)
	t.Cleanup(func() { setHedge(nil) })
	testSettings(t, func(s *Settings) {
		s.LatencyProfile, s.DashBuffer, s.Prebuffer, s.StallTimeout = "", 30, 4, 15
		applyProfile(s)
		s.HedgeClearKey = &off
	})
	o := newCencOrigin(t, 1500)
	var mu sync.Mutex
	asks := map[int64]int{}
	target := o.edge() + 6
	o.setHooks(func(rep string, n int64) time.Duration {
		if rep != "v" {
			return 0
		}
		mu.Lock()
		defer mu.Unlock()
		asks[n]++
		if n == target && asks[n] == 1 {
			return time.Minute // the first request for it never answers
		}
		return 0
	}, nil)
	h := perfChannel(t, o, 9711)
	ds := waitPlaying(t, h, 20*time.Second)
	fails := h.fails.Load()
	asked := func() int {
		mu.Lock()
		defer mu.Unlock()
		return asks[target]
	}
	for end := time.Now().Add(40 * time.Second); time.Now().Before(end) && asked() < 2; time.Sleep(250 * time.Millisecond) {
	}
	time.Sleep(2 * time.Second)
	st := ds.stats()
	t.Logf("segment %d asked %d times; stats %v; reconnects %d", target, asked(), st, h.fails.Load()-fails)
	if asked() < 2 {
		t.Fatalf("the stuck segment was not asked again (%d requests)", asked())
	}
	if st["renewed"].(int64) != 0 {
		t.Errorf("the working connection was replaced for one starved request: %v", st)
	}
	if st["skipped"].(int64) != 0 || h.fails.Load() != fails || h.dash.Load() != ds {
		t.Errorf("a stuck request cost more than its retry: skipped %v, reconnects %d", st["skipped"], h.fails.Load()-fails)
	}
}

// the connection to the source stuck (no byte for any segment for 12 s, the manifest still answers): the next requests
// take a fresh connection (OkHttp's degraded connection), the buffer covers it, no reconnect of the channel
func TestDashStuckConnRenewed(t *testing.T) {
	if testing.Short() {
		t.Skip("real time")
	}
	off := false
	setHedge(&off)
	t.Cleanup(func() { setHedge(nil) })
	testSettings(t, func(s *Settings) {
		s.LatencyProfile, s.DashBuffer, s.Prebuffer, s.StallTimeout = "", 30, 4, 15
		applyProfile(s)
		s.HedgeClearKey = &off
	})
	o := newCencOrigin(t, 1500)
	var until atomic.Int64
	o.setHooks(func(rep string, n int64) time.Duration {
		if d := time.Until(time.Unix(0, until.Load())); d > 0 {
			return time.Minute // asked while it is stuck: never answers
		}
		return 0
	}, nil)
	h := perfChannel(t, o, 9714)
	ds := waitPlaying(t, h, 20*time.Second)
	for end := time.Now().Add(20 * time.Second); time.Now().Before(end) && h.health().readyMs.Load() < 20000; time.Sleep(250 * time.Millisecond) {
	}
	fails, pos := h.fails.Load(), h.dashPos.Load()
	until.Store(time.Now().Add(12 * time.Second).UnixNano())
	time.Sleep(25 * time.Second)
	st := ds.stats()
	played := float64(h.dashPos.Load()-pos) / 90000
	t.Logf("stuck 12 s: stats %v; reconnects %d; %.1f s played over the 25 s", st, h.fails.Load()-fails, played)
	if st["renewed"].(int64) < 1 || st["retried"].(int64) < 1 {
		t.Errorf("no fresh connection after the stuck one: %v", st)
	}
	if st["skipped"].(int64) != 0 || h.fails.Load() != fails || h.dash.Load() != ds || played < 22 {
		t.Errorf("a stuck connection cost more than its retry: skipped %v, reconnects %d, %.1f s played", st["skipped"], h.fails.Load()-fails, played)
	}
}

// a reconnect to the same source goes on with the segments already downloaded (a player keeps its buffer through a
// network error): none of them is asked again
func TestDashReconnectKeepsSegments(t *testing.T) {
	if testing.Short() {
		t.Skip("real time")
	}
	testSettings(t, func(s *Settings) {
		s.LatencyProfile, s.DashBuffer, s.Prebuffer, s.StallTimeout = "", 30, 4, 15
		applyProfile(s)
	})
	o := newCencOrigin(t, 1500)
	var mu sync.Mutex
	first := map[int64]time.Time{}
	again := map[int64]int{}
	o.setHooks(func(rep string, n int64) time.Duration {
		if rep == "v" {
			mu.Lock()
			if _, ok := first[n]; ok {
				again[n]++
			} else {
				first[n] = time.Now()
			}
			mu.Unlock()
		}
		return 0
	}, nil)
	h := testHub()
	h.id = 9712
	c := Content{ID: 9712, Sources: []string{o.url()}, Enabled: true, DRMKeys: cencKID + ":" + cencKey}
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
	for end := time.Now().Add(30 * time.Second); time.Now().Before(end) && h.health().readyMs.Load() < 20000; time.Sleep(250 * time.Millisecond) {
	}
	time.Sleep(3 * time.Second) // the read-ahead downloaded well before the reconnect
	ready := h.health().readyMs.Load()
	cut := time.Now()
	cancel()
	<-done
	ctx, cancel = context.WithCancel(context.Background())
	defer cancel()
	done = make(chan struct{})
	go run(ctx, done)
	time.Sleep(8 * time.Second)
	cancel()
	<-done
	mu.Lock()
	defer mu.Unlock()
	had, asked := 0, 0
	for n, at := range first {
		if cut.Sub(at) > 2*time.Second { // downloaded well before the reconnect (a local origin answers at once)
			had++
			asked += again[n]
		}
	}
	t.Logf("%.1f s ready at the reconnect, %d segments had, %d of them asked again", float64(ready)/1000, had, asked)
	if had < 5 {
		t.Fatalf("only %d segments downloaded before the reconnect", had)
	}
	if asked > 0 {
		t.Errorf("the reconnect asked %d segments already downloaded again", asked)
	}
}

// while less than half the buffer is ready, the channel downloads 2 video segments at a time, in play order (players
// download one at a time): the next one to play is not sharing the link with the whole read-ahead
func TestDashNarrowUnderHalf(t *testing.T) {
	if testing.Short() {
		t.Skip("real time")
	}
	off := false
	setHedge(&off)
	t.Cleanup(func() { setHedge(nil) })
	testSettings(t, func(s *Settings) {
		s.LatencyProfile, s.DashBuffer, s.Prebuffer, s.StallTimeout = "", 30, 4, 15
		applyProfile(s)
		s.HedgeClearKey = &off
	})
	o := newCencOrigin(t, 1500)
	var cur, peak atomic.Int32
	var hub atomic.Pointer[Hub]
	o.setHooks(func(rep string, n int64) time.Duration {
		if rep == "v" {
			c := cur.Add(1)
			// while clearly under half of the ~25 s listed (the health figure lags a segment)
			if h := hub.Load(); h == nil || h.health().readyMs.Load() < 10000 {
				for p := peak.Load(); c > p && !peak.CompareAndSwap(p, c); p = peak.Load() {
				}
			}
			time.AfterFunc(700*time.Millisecond, func() { cur.Add(-1) })
			return 700 * time.Millisecond
		}
		return 0
	}, nil)
	t0 := time.Now()
	h := perfChannel(t, o, 9713)
	hub.Store(h)
	var half time.Duration
	for end := time.Now().Add(20 * time.Second); time.Now().Before(end) && half == 0; time.Sleep(50 * time.Millisecond) {
		if h.health().readyMs.Load() >= 10000 {
			half = time.Since(t0)
		}
	}
	t.Logf("at most %d video segments downloading at once under half the buffer; 10 s ready %.1f s after the start (0.7 s a segment)", peak.Load(), half.Seconds())
	if peak.Load() > 2 {
		t.Errorf("%d video downloads at once under half a buffer, want 2", peak.Load())
	}
	// 2 at a time, the next asked as soon as one ends: ~5.5 s of media per second, the output takes 1
	if half == 0 || half > 6*time.Second {
		t.Errorf("10 s ready after %v: the read-ahead waits for the output instead of asking the next segment", half)
	}
}

// a segment late past its time (the output waits for it, the viewers see the picture held) does not eat the margin to
// live: like a player after a rebuffer, the channel goes on from where it stopped, its margin grows by the wait
func TestDashRebufferKeepsMargin(t *testing.T) {
	if testing.Short() {
		t.Skip("real time")
	}
	testSettings(t, func(s *Settings) {
		s.LatencyProfile, s.DashBuffer, s.Prebuffer, s.StallTimeout = "", 60, 10, 15
		applyProfile(s)
	})
	o := newCencOrigin(t, 1500)
	var held, until atomic.Int64 // the video segment that comes late, and when it comes
	held.Store(-1)
	o.setHooks(func(rep string, n int64) time.Duration {
		if rep == "v" && n == held.Load() {
			return time.Until(time.Unix(0, until.Load()))
		}
		return 0
	}, nil)
	h := perfChannel(t, o, 9715)
	ds := waitPlaying(t, h, 30*time.Second)
	for end := time.Now().Add(30 * time.Second); time.Now().Before(end) && h.health().readyMs.Load() < 40000; time.Sleep(250 * time.Millisecond) {
	}
	margin := func() float64 { return float64(h.health().listedMs.Load()) / 1000 }
	time.Sleep(3 * time.Second)
	before := margin()
	for k := 0; k < 3; k++ {
		// the segment ~8 s after the output
		var at int64 = -1
		for _, pc := range ds.line(slot{kind: "video"}) {
			if pc.start > h.dashPos.Load()+8*90000 {
				// it comes 12 s after the output reaches it: past the 10 s prebuffer the viewers hold, they see the picture held (the origin numbers segments by their time)
				until.Store(time.Now().Add(time.Duration(pc.start-h.dashPos.Load())*time.Second/90000 + 12*time.Second).UnixNano())
				held.Store(pc.seg.t / pc.seg.d)
				at = pc.start
				ds.mu.Lock()
				key := srcKey(pc.rep.segURL(pc.seg)) + "#" + pc.seg.rng
				delete(ds.cache, key) // downloaded ahead: as if it had not come yet
				ds.mu.Unlock()
				break
			}
		}
		if at < 0 {
			t.Fatal("no segment ahead of the output")
		}
		time.Sleep(time.Until(time.Unix(0, until.Load())) + 8*time.Second)
		held.Store(-1)
	}
	time.Sleep(5 * time.Second)
	after := margin()
	t.Logf("margin to live %.1f s before 3 late segments (12 s each), %.1f s after; rebuffered %d; %v", before, after, ds.st.rebuffered.Load(), ds.stats())
	if ds.st.rebuffered.Load() < 3 {
		t.Fatalf("the output did not wait for the late segments (rebuffered %d)", ds.st.rebuffered.Load())
	}
	if after < before-2 {
		t.Errorf("each late segment ate the margin to live: %.1f s -> %.1f s", before, after)
	}
}
