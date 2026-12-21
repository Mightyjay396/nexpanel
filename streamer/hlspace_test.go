package main

import (
	"fmt"
	"io"
	"math"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// longSegSource: a live HLS source of segDur s segments (3 listed), down = 404 for everything
func longSegSource(segDur int64) (*httptest.Server, *atomic.Bool) {
	const rate = 40000
	probe := &tsGen{}
	probe.second(rate)
	vps := probe.n
	start := time.Now().Add(-3 * time.Duration(segDur) * time.Second)
	down := &atomic.Bool{}
	return httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if down.Load() {
			http.NotFound(w, r)
			return
		}
		live := int64(time.Since(start).Seconds()) / segDur
		if strings.HasSuffix(r.URL.Path, ".m3u8") {
			var b strings.Builder
			fmt.Fprintf(&b, "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:%d\n#EXT-X-MEDIA-SEQUENCE:%d\n", segDur, live-3)
			for n := live - 3; n < live; n++ {
				fmt.Fprintf(&b, "#EXTINF:%d.0,\nseg%d.ts\n", segDur, n)
			}
			w.Write([]byte(b.String()))
			return
		}
		n, _ := strconv.ParseInt(strings.TrimSuffix(strings.TrimPrefix(r.URL.Path, "/seg"), ".ts"), 10, 64)
		g := &tsGen{n: n * segDur * vps, pts: n * segDur * 90000}
		var b []byte
		for i := int64(0); i < segDur; i++ {
			b = append(b, g.second(rate)...)
		}
		w.Header().Set("Content-Type", "video/mp2t")
		w.Write(b)
	})), down
}

// pcrSeg: d seconds of TS from media time start (s), a PCR every 40 ms followed by per-1 plain packets
func pcrSeg(start, d float64, per int) []byte {
	var b []byte
	for t := 0.0; t < d-1e-9; t += 0.04 {
		v := int64(math.Round((start+t)*90000)) & (1<<33 - 1)
		p := make([]byte, 188)
		p[0], p[1], p[2], p[3], p[4], p[5] = 0x47, 0x01, 0x00, 0x30, 7, 0x10
		p[6], p[7], p[8], p[9], p[10] = byte(v>>25), byte(v>>17), byte(v>>9), byte(v>>1), byte(v<<7)|0x7E
		b = append(b, p...)
		for i := 1; i < per; i++ {
			q := make([]byte, 188)
			q[0], q[1], q[2], q[3] = 0x47, 0x01, 0x00, 0x10
			b = append(b, q...)
		}
	}
	return b
}

type paceRec struct {
	mu  sync.Mutex
	t0  time.Time
	got []struct {
		at, pm float64
		n      int
		disc   bool
	}
}

func (r *paceRec) out(c paceChunk) {
	r.mu.Lock()
	r.got = append(r.got, struct {
		at, pm float64
		n      int
		disc   bool
	}{time.Since(r.t0).Seconds(), c.pm, len(c.b), c.disc})
	r.mu.Unlock()
}

func (r *paceRec) wait(t *testing.T, bytes int, limit time.Duration) {
	for end := time.Now().Add(limit); time.Now().Before(end); time.Sleep(20 * time.Millisecond) {
		r.mu.Lock()
		n := 0
		for _, g := range r.got {
			n += g.n
		}
		r.mu.Unlock()
		if n >= bytes {
			return
		}
	}
	t.Fatalf("not everything went out within %s", limit)
}

// gaps: the longest wait between two writes among those of media time in [from, to)
func (r *paceRec) maxGap(from, to float64) float64 {
	r.mu.Lock()
	defer r.mu.Unlock()
	g, last := 0.0, -1.0
	for _, c := range r.got {
		if c.pm < from || c.pm >= to {
			continue
		}
		if last >= 0 {
			g = math.Max(g, c.at-last)
		}
		last = c.at
	}
	return g
}

// atPm: when the write of media time pm went out
func (r *paceRec) atPm(pm float64) float64 {
	r.mu.Lock()
	defer r.mu.Unlock()
	for _, c := range r.got {
		if c.pm >= pm-1e-6 {
			return c.at
		}
	}
	return -1
}

// the start beyond the reserve goes out at once, then at the pace it plays; a segment coming late but within the
// reserve changes nothing
func TestHLSPacerSteady(t *testing.T) {
	rec := &paceRec{t0: time.Now()}
	p := newHLSPacer(rec.out, 1, 2)
	p.reserve = 1
	total := 0
	push := func(k int) {
		b := pcrSeg(float64(k), 1, 3)
		total += len(b)
		p.push(b, time.Second, false)
	}
	for k := 0; k < 3; k++ {
		push(k)
	}
	for k := 3; k < 8; k++ {
		at := float64(k) - 2.5 // 0.5 s before it plays
		if k == 5 {
			at += 0.4 // late, within the reserve
		}
		time.Sleep(time.Until(rec.t0.Add(secs(at))))
		push(k)
	}
	rec.wait(t, total, 8*time.Second)
	p.close()
	if a := rec.atPm(1.9); a > 0.1 {
		t.Fatalf("the start beyond the reserve went out after %.2f s", a)
	}
	for _, pm := range []float64{3, 4, 5.5, 7.5} {
		if a := rec.atPm(pm); math.Abs(a-(pm-2)) > 0.15 {
			t.Fatalf("media %.1f s went out at %.2f s, %.2f s expected", pm, a, pm-2)
		}
	}
	if g := rec.maxGap(2, 7.96); g > 0.12 {
		t.Fatalf("a %.2f s wait between two writes", g)
	}
	t.Logf("2 s at once, then 6 s of media over %.2f s, longest wait %.0f ms", rec.atPm(7.96)-rec.atPm(2), 1000*rec.maxGap(2, 7.96))
}

// the source came later than the reserve: what it then brings goes out at 1.5x until on time again, not at once
func TestHLSPacerCatchup(t *testing.T) {
	rec := &paceRec{t0: time.Now()}
	p := newHLSPacer(rec.out, 1, 0)
	p.reserve = 1
	b := pcrSeg(0, 1, 3)
	total := len(b)
	p.push(b, time.Second, false)
	time.Sleep(time.Until(rec.t0.Add(2 * time.Second)))
	for k := 1; k < 4; k++ {
		b := pcrSeg(float64(k), 1, 3)
		total += len(b)
		p.push(b, time.Second, false)
	}
	rec.wait(t, total, 6*time.Second)
	p.close()
	for _, c := range []struct{ pm, at float64 }{{1, 2}, {2.5, 3}, {3.96, 3.97}} {
		if a := rec.atPm(c.pm); math.Abs(a-c.at) > 0.2 {
			t.Fatalf("media %.2f s went out at %.2f s, %.2f s expected (1.5x)", c.pm, a, c.at)
		}
	}
	t.Logf("1 s late: 3 s of media went out over %.2f s (1.5x)", rec.atPm(3.96)-rec.atPm(1))
}

// the source's clock jumps (an hour back, then on): no pause and no rush
func TestHLSPacerClockJump(t *testing.T) {
	rec := &paceRec{t0: time.Now()}
	p := newHLSPacer(rec.out, 1, 0)
	p.reserve = 2 // 4 s pushed at once: within the reserve and two segments (no catch-up)
	total := 0
	for i, s := range []float64{3600, 3601, 5, 6} {
		b := pcrSeg(s, 1, 3)
		total += len(b)
		p.push(b, time.Second, i == 2)
	}
	rec.wait(t, total, 6*time.Second)
	p.close()
	span := rec.atPm(3.9) - rec.atPm(0)
	if g := rec.maxGap(0, 4); g > 0.12 || math.Abs(span-3.9) > 0.2 {
		t.Fatalf("4 s of media with two clock jumps: longest wait %.2f s, %.2f s for 3.9 s", g, span)
	}
	rec.mu.Lock()
	discs := 0
	for _, g := range rec.got {
		if g.disc {
			discs++
		}
	}
	rec.mu.Unlock()
	if discs != 1 {
		t.Fatalf("the source's discontinuity passed on %d times", discs)
	}
	t.Logf("clock jumps: 3.9 s of media over %.2f s, longest wait %.0f ms", span, 1000*rec.maxGap(0, 4))
}

// segments without PCR: each spread over its duration; closing sends what is held at once
func TestHLSPacerLinearAndClose(t *testing.T) {
	rec := &paceRec{t0: time.Now()}
	p := newHLSPacer(rec.out, 1, 0)
	p.reserve = 2
	g := &tsGen{}
	total := 0
	for k := 0; k < 4; k++ {
		b := g.second(40000)
		b = b[:len(b)/188*188]
		total += len(b)
		p.push(b, time.Second, false)
	}
	time.Sleep(2 * time.Second)
	if a := rec.atPm(1.5); math.Abs(a-1.5) > 0.15 {
		t.Fatalf("media 1.5 s (no PCR) went out at %.2f s", a)
	}
	if gp := rec.maxGap(0, 1.9); gp > 0.15 {
		t.Fatalf("a %.2f s wait between two writes (no PCR)", gp)
	}
	t0 := time.Now()
	p.close()
	rec.wait(t, total, 100*time.Millisecond)
	t.Logf("no PCR: 0.1 s steps; close sent the 2 s held in %s", time.Since(t0).Round(time.Millisecond))
}

// a channel with an HLS source of 8 s segments: a viewer and a restreamer get it without a pause, no null packet
func TestHLSNativeSteadyOutput(t *testing.T) {
	if testing.Short() {
		t.Skip("real time")
	}
	testSettings(t, func(s *Settings) { s.StallTimeout, s.ReconnDelay, s.ReconnTries, s.Prebuffer = 4, 1, 3, 1 })
	src, _ := longSegSource(8)
	defer src.Close()
	h := getHub(990450, Content{ID: 990450, Sources: []string{src.URL + "/live.m3u8"}, Enabled: true, AlwaysOn: true})
	defer stopHub(990450, true)
	edge := func(rs bool) *httptest.Server {
		return httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if !waitFirst(r, h, nil) {
				http.Error(w, "unavailable", 503)
				return
			}
			w.WriteHeader(200)
			pumpTS(w, r, h, nil, &tsHand{c: &conn{rs: rs, kill: make(chan struct{})}})
		}))
	}
	type reader struct{ nulls, pkts, maxGapMs, lastMs atomic.Int64 }
	watch := func(url string) (*reader, io.Closer) {
		resp, _ := edgeFirst(t, url)
		rd := &reader{}
		t0 := time.Now()
		go func() {
			b := make([]byte, 188)
			for {
				if _, err := io.ReadFull(resp.Body, b); err != nil {
					return
				}
				now := time.Since(t0).Milliseconds()
				if last := rd.lastMs.Swap(now); now > 3000 && now-last > rd.maxGapMs.Load() {
					rd.maxGapMs.Store(now - last)
				}
				rd.pkts.Add(1)
				if b[1]&0x1F == 0x1F && b[2] == 0xFF {
					rd.nulls.Add(1)
				}
			}
		}()
		return rd, resp.Body
	}
	rsEdge, viewEdge := edge(true), edge(false)
	defer rsEdge.Close()
	defer viewEdge.Close()
	rs, rsBody := watch(rsEdge.URL)
	defer rsBody.Close() // before the edges close: they wait for their viewers
	viewer, viewBody := watch(viewEdge.URL)
	defer viewBody.Close()
	time.Sleep(30 * time.Second)
	if st := h.status(); st != "online" {
		t.Fatalf("the channel went %s", st)
	}
	st := h.stats(0)
	if _, ok := st["hls_native"]; !ok {
		t.Fatal("the channel is not read at native speed")
	}
	for name, rd := range map[string]*reader{"viewer": viewer, "restreamer": rs} {
		if g := rd.maxGapMs.Load(); g > 600 || rd.nulls.Load() != 0 || rd.pkts.Load() < 1000 {
			t.Fatalf("%s: waited up to %d ms, %d packets, %d null ones", name, g, rd.pkts.Load(), rd.nulls.Load())
		}
	}
	t.Logf("30 s, source segments 8 s apart: viewer waited at most %d ms, restreamer %d ms, no null packet; %v",
		viewer.maxGapMs.Load(), rs.maxGapMs.Load(), st["hls_native"])
}
