package main

import (
	"testing"
	"time"
)

// the production settings (60 s delay, 10 s prebuffer): an outage longer than what is ready ahead (the read-ahead
// runs out, the channel reconnects) must not leave the channel with less margin to live than before once the source
// is back: like a player, the position stays where it stopped (latency grows by what the viewers waited)
func TestDashMarginAfterOutage(t *testing.T) {
	if testing.Short() {
		t.Skip("real time")
	}
	testSettings(t, func(s *Settings) {
		s.LatencyProfile, s.DashBuffer, s.Prebuffer, s.StallTimeout = "", 60, 10, 15
		applyProfile(s)
	})
	o := newCencOrigin(t, 1500)
	h := perfChannel(t, o, 9701)
	waitPlaying(t, h, 20*time.Second)
	for end := time.Now().Add(40 * time.Second); time.Now().Before(end) && h.health().readyMs.Load() < 44000; time.Sleep(250 * time.Millisecond) {
	}
	listed := func() float64 { return float64(h.health().listedMs.Load()) / 1000 }
	before, fails := listed(), h.fails.Load()
	to := time.Now().Add(62 * time.Second)
	o.setHooks(func(string, int64) time.Duration {
		if now := time.Now(); now.Before(to) {
			return to.Sub(now)
		}
		return 0
	}, nil)
	for time.Now().Before(to.Add(45 * time.Second)) {
		time.Sleep(time.Second)
	}
	after := listed()
	t.Logf("margin to live %.1f s before a 62 s outage, %.1f s 45 s after it; %d reconnects; ready %.1f s",
		before, after, h.fails.Load()-fails, float64(h.health().readyMs.Load())/1000)
	if after < before-4 {
		t.Errorf("the outage ate the margin to live: %.1f s -> %.1f s", before, after)
	}
}
