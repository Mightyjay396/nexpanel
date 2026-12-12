package main

import (
	"fmt"
	"net"
	"net/http"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

// Custom profile: the DASH buffer is downloaded ahead and played as far behind live, so a source that sends nothing
// for less than the buffer never reaches the viewers; a buffer shorter than the outage freezes the picture
func TestDashBufferRidesOutStall(t *testing.T) {
	if testing.Short() {
		t.Skip("real time")
	}
	for _, c := range []struct {
		buffer int
		frozen bool
	}{{45, false}, {12, true}} {
		t.Run(fmt.Sprintf("buffer%d", c.buffer), func(t *testing.T) {
			testSettings(t, func(s *Settings) {
				s.LatencyProfile, s.DashBuffer, s.Prebuffer, s.StallTimeout = "", c.buffer, 4, 15
				applyProfile(s)
			})
			o := newCencOrigin(t, 1500)
			h := perfChannel(t, o, 9500+int64(c.buffer))
			waitPlaying(t, h, 20*time.Second)
			for end := time.Now().Add(30 * time.Second); time.Now().Before(end); time.Sleep(250 * time.Millisecond) {
				if h.health().readyMs.Load() >= int64(c.buffer-8)*1000 {
					break
				}
			}
			lp := h.lat.Load()
			behind := float64(o.edge())*cencSegS - float64(h.dashPos.Load())/90000
			ready := float64(h.health().readyMs.Load()) / 1000
			if lp.Delay != c.buffer || lp.Ahead != c.buffer || behind < float64(c.buffer)-6 || behind > float64(c.buffer)+3 {
				t.Fatalf("profile %+v, %.1f s behind the edge, want %d", *lp, behind, c.buffer)
			}
			if ready < float64(c.buffer)-8 {
				t.Fatalf("%.1f s ready before the outage, want about %d", ready, c.buffer)
			}
			fails := h.fails.Load()
			from, to := time.Now(), time.Now().Add(25*time.Second)
			o.setHooks(func(string, int64) time.Duration {
				if now := time.Now(); now.Before(to) {
					return to.Sub(now)
				}
				return 0
			}, nil)
			var frozen time.Duration
			last, since := h.dashPos.Load(), time.Now()
			for time.Now().Before(to.Add(10 * time.Second)) {
				time.Sleep(100 * time.Millisecond)
				if p := h.dashPos.Load(); p != last {
					last, since = p, time.Now()
				}
				frozen = max(frozen, time.Since(since))
			}
			t.Logf("buffer %d s: %.1f s behind, %.1f s ready, 25 s outage from %s: picture frozen %.1f s at most, %d failures",
				c.buffer, behind, ready, from.Format("15:04:05"), frozen.Seconds(), h.fails.Load()-fails)
			switch {
			case !c.frozen && (frozen > 4*time.Second || h.fails.Load() != fails):
				t.Fatalf("a %d s buffer did not ride out a 25 s outage: frozen %.1f s, %d failures", c.buffer, frozen.Seconds(), h.fails.Load()-fails)
			case c.frozen && frozen < 8*time.Second:
				t.Fatalf("a %d s buffer hid a 25 s outage (frozen %.1f s): the test does not see outages", c.buffer, frozen.Seconds())
			}
		})
	}
}

// an outage longer than the buffer: once the buffer runs out the channel is asked again every few seconds (backup.go,
// like a source without backup), keeps its position on the last picture, and plays on from where it stopped seconds
// after the source is back
func TestDashBackThroughOutage(t *testing.T) {
	if testing.Short() {
		t.Skip("real time")
	}
	testSettings(t, func(s *Settings) {
		s.LatencyProfile, s.DashBuffer, s.Prebuffer, s.StallTimeout = "", 30, 4, 15
		applyProfile(s)
	})
	o := newCencOrigin(t, 1500)
	h := perfChannel(t, o, 9601)
	ds := waitPlaying(t, h, 20*time.Second)
	for end := time.Now().Add(30 * time.Second); time.Now().Before(end) && h.health().readyMs.Load() < 22000; time.Sleep(250 * time.Millisecond) {
	}
	fails, reb := h.fails.Load(), ds.st.rebuffered.Load()
	to := time.Now().Add(50 * time.Second)
	o.setHooks(func(string, int64) time.Duration {
		if now := time.Now(); now.Before(to) {
			return to.Sub(now)
		}
		return 0
	}, nil)
	last, since := h.dashPos.Load(), time.Now()
	var resumed time.Duration
	for time.Now().Before(to.Add(15 * time.Second)) {
		time.Sleep(100 * time.Millisecond)
		if p := h.dashPos.Load(); p != last {
			if time.Since(since) > 5*time.Second && resumed == 0 && time.Now().After(to) {
				resumed = time.Since(to)
			}
			last, since = p, time.Now()
		}
	}
	t.Logf("50 s outage, 30 s buffer: %d reconnects, %d rebuffers, same session %v, picture back %.1f s after the source",
		h.fails.Load()-fails, ds.st.rebuffered.Load()-reb, h.dash.Load() == ds, resumed.Seconds())
	if resumed == 0 || resumed > 4*time.Second {
		t.Fatalf("picture back %v after the source", resumed)
	}
}

// a video quality change on a playing DASH channel: same session, no restart, the picture goes on (no longer pause
// than between two segments) and the segments come from the new quality from then on
func TestDashLiveQualitySwitch(t *testing.T) {
	if testing.Short() {
		t.Skip("real time")
	}
	o := newCencOrigin(t, 1500)
	o.hi = true
	var hi, lo atomic.Int64
	serve := o.srv.Config.Handler
	o.srv.Config.Handler = http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case strings.HasPrefix(r.URL.Path, "/live/w/") && strings.HasSuffix(r.URL.Path, ".m4s"):
			hi.Add(1)
		case strings.HasPrefix(r.URL.Path, "/live/v/") && strings.HasSuffix(r.URL.Path, ".m4s"):
			lo.Add(1)
		}
		serve.ServeHTTP(w, r)
	})
	h := perfChannel(t, o, 9811)
	ds := waitPlaying(t, h, 20*time.Second)
	frozenFor := func(d time.Duration) time.Duration {
		var most time.Duration
		last, since := h.dashPos.Load(), time.Now()
		for end := time.Now().Add(d); time.Now().Before(end); time.Sleep(50 * time.Millisecond) {
			if p := h.dashPos.Load(); p != last {
				last, since = p, time.Now()
			}
			most = max(most, time.Since(since))
		}
		return most
	}
	before := frozenFor(6 * time.Second)
	if lo.Load() != 0 || hi.Load() == 0 {
		t.Fatalf("best quality first: %d segments in 1080p, %d in 720p", hi.Load(), lo.Load())
	}
	h.mu.Lock()
	c := h.cfg
	h.mu.Unlock()
	c.Tracks.Video = "720"
	fails := h.fails.Load()
	if h.setCfg(c) {
		t.Fatal("a quality change asked for a restart")
	}
	l := ds.line(slot{kind: "video"})
	kept := 0
	for _, pc := range l[nextPiece(l, h.dashPos.Load()):] {
		if pc.rep.id != "w" {
			break
		}
		kept++
	}
	if kept < 3 {
		t.Fatalf("%d downloaded 1080p segments kept ahead of the switch", kept)
	}
	after := frozenFor(10 * time.Second)
	hi1 := hi.Load()
	time.Sleep(4 * time.Second)
	t.Logf("before: longest pause %v; after the switch: %v, %d segments in 720p, 1080p asked after it settled: %d, same session %v, failures %d",
		before.Round(10*time.Millisecond), after.Round(10*time.Millisecond), lo.Load(), hi.Load()-hi1, h.dash.Load() == ds, h.fails.Load()-fails)
	if h.dash.Load() != ds || h.fails.Load() != fails || lo.Load() == 0 || hi.Load() != hi1 || after > before+time.Second {
		t.Fatal("the quality change restarted the channel, paused the picture or kept the old quality")
	}
}

// a scheduled restart starts a DASH / ClearKey channel over: a new session, new connections to the source and the init
// segments asked again; the viewers stay on it
func TestScheduledRestartFreshDash(t *testing.T) {
	if testing.Short() {
		t.Skip("real time")
	}
	o := newCencOrigin(t, 1500)
	var conns, inits atomic.Int64
	o.srv.Config.ConnState = func(_ net.Conn, s http.ConnState) {
		if s == http.StateNew {
			conns.Add(1)
		}
	}
	serve := o.srv.Config.Handler
	o.srv.Config.Handler = http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if strings.HasSuffix(r.URL.Path, "/init.mp4") {
			inits.Add(1)
		}
		serve.ServeHTTP(w, r)
	})
	h := perfChannel(t, o, 9801)
	ds := waitPlaying(t, h, 20*time.Second)
	time.Sleep(3 * time.Second)
	c0, i0, cl := conns.Load(), inits.Load(), chanClient("", h.id)
	if restartRunning([]int64{h.id}) != 1 {
		t.Fatal("the running channel was not restarted")
	}
	deadline := time.Now().Add(20 * time.Second)
	for time.Now().Before(deadline) && (h.dash.Load() == nil || h.dash.Load() == ds) {
		time.Sleep(100 * time.Millisecond)
	}
	ds2 := waitPlaying(t, h, 20*time.Second)
	t.Logf("restart: new session %v, %d new connections, %d init segments asked again, new client %v",
		ds2 != ds, conns.Load()-c0, inits.Load()-i0, chanClient("", h.id) != cl)
	if ds2 == ds || conns.Load() == c0 || inits.Load() == i0 || chanClient("", h.id) == cl {
		t.Fatal("the scheduled restart reused the old session, connections or init segments")
	}
}
