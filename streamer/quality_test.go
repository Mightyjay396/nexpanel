package main

import (
	"net/http/httptest"
	"testing"
	"time"
)

func TestTSQuality(t *testing.T) {
	h, c := &Hub{}, &conn{}
	m := newTSQuality(h, httptest.NewRequest("GET", "/", nil))
	m.sent(h, c, 188*1000) // inside the first window: nothing measured yet
	if c.q.Load() != 0 {
		t.Fatal("measured too early")
	}
	m.t0 = time.Now().Add(-qWindow)
	h.bytesIn.Add(2_000_000)
	m.sent(h, c, 1_000_000-188*1000)
	if q := c.q.Load(); q != 50 {
		t.Fatalf("half of the channel: %d", q)
	}
	m.t0 = time.Now().Add(-qWindow)
	h.bytesIn.Add(1_000_000)
	m.sent(h, c, 3_000_000) // catching up (prebuffer): capped
	if q := c.q.Load(); q != 75 {
		t.Fatalf("smoothed: %d", q)
	}
	m.t0 = time.Now().Add(-qWindow)
	m.sent(h, c, 10) // nothing produced (channel paused): kept
	if q := c.q.Load(); q != 75 {
		t.Fatalf("paused channel: %d", q)
	}
}

func TestHLSQuality(t *testing.T) {
	c := &conn{}
	var m hlsQuality
	m.fetched(c, 4)
	m.t0 = time.Now().Add(-20 * time.Second)
	m.fetched(c, 6) // 10 s of video in 20 s
	if q := c.q.Load(); q != 50 {
		t.Fatalf("slow player: %d", q)
	}
	m.t0 = time.Now().Add(-16 * time.Second)
	m.fetched(c, 24)
	if q := c.q.Load(); q != 75 {
		t.Fatalf("smoothed: %d", q)
	}
}
