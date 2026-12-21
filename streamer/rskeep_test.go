package main

import (
	"io"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"
	"time"
)

// a restreamer line (another panel or proxy pulling a channel) on an HLS source with 8 s segments sent as they come
// (read in real time off): between two segments it gets a null packet each second, so it does not drop the channel as
// dead; a viewer gets none; once the channel is lost here the null packets stop (the restreamer goes to its backup)
func TestRestreamerLongSegmentsKeepalive(t *testing.T) {
	if testing.Short() {
		t.Skip("real time")
	}
	off := false
	testSettings(t, func(s *Settings) {
		s.StallTimeout, s.ReconnDelay, s.ReconnTries, s.Prebuffer, s.HLSNative = 4, 1, 3, 1, &off
	})
	const segDur = 8
	src, down := longSegSource(segDur)
	defer src.Close()
	h := getHub(990440, Content{ID: 990440, Sources: []string{src.URL + "/live.m3u8"}, Enabled: true, AlwaysOn: true})
	defer stopHub(990440, true)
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
	watch := func(url string) *reader {
		resp, _ := edgeFirst(t, url)
		t.Cleanup(func() { resp.Body.Close() })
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
					rd.maxGapMs.Store(now - last) // after the prebuffer
				}
				rd.pkts.Add(1)
				if b[1]&0x1F == 0x1F && b[2] == 0xFF {
					rd.nulls.Add(1)
				}
			}
		}()
		return rd
	}
	rsEdge, viewEdge := edge(true), edge(false)
	defer rsEdge.Close()
	defer viewEdge.Close()
	rs, viewer := watch(rsEdge.URL), watch(viewEdge.URL)
	time.Sleep(30 * time.Second)
	if st := h.status(); st != "online" {
		t.Fatalf("the channel went %s", st)
	}
	if g := viewer.maxGapMs.Load(); g < 3000 {
		t.Fatalf("the source's data should come %d s apart, the viewer waited at most %d ms", segDur, g)
	}
	if viewer.nulls.Load() != 0 || viewer.pkts.Load() < 1000 {
		t.Fatalf("viewer: %d packets, %d null ones", viewer.pkts.Load(), viewer.nulls.Load())
	}
	if g := rs.maxGapMs.Load(); g > 1600 || rs.nulls.Load() < 10 || rs.pkts.Load() < 1000 {
		t.Fatalf("restreamer: waited up to %d ms without a byte, %d packets, %d null ones", g, rs.pkts.Load(), rs.nulls.Load())
	}
	t.Logf("30 s, segments %d s apart: viewer waited up to %d ms (no null packet), restreamer at most %d ms (%d null packets)",
		segDur, viewer.maxGapMs.Load(), rs.maxGapMs.Load(), rs.nulls.Load())
	// the source is lost: once the channel no longer plays here, no more null packets
	down.Store(true)
	t0 := time.Now()
	for h.status() == "online" && time.Since(t0) < 60*time.Second {
		time.Sleep(200 * time.Millisecond)
	}
	if st := h.status(); st == "online" {
		t.Fatal("the source is gone for a minute: the channel still online")
	}
	n := rs.nulls.Load()
	time.Sleep(3 * time.Second)
	if d := rs.nulls.Load() - n; d > 0 {
		t.Fatalf("the channel is %s here: the restreamer still got %d null packets", h.status(), d)
	}
	t.Logf("source down: channel %s after %s, no more null packets", h.status(), time.Since(t0).Round(time.Second))
}
