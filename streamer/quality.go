package main

import (
	"context"
	"net"
	"net/http"
	"sync"
	"time"
)

// Live Connections > the square in front of each viewer (like XUI): the share of the channel a viewer receives in
// time, measured over qWindow and smoothed. 100 % = it keeps up; a slow network receives less (and falls behind).
const qWindow = 15 * time.Second

func (c *conn) quality(p int64) {
	p = max(1, min(100, p))
	if o := int64(c.q.Load()); o > 0 {
		p = (o + p + 1) / 2
	}
	c.q.Store(int32(p))
}

// live MPEG-TS: bytes the viewer received (acknowledged by its device, so not what waits in the socket buffers; bytes
// written where the system does not say) against bytes the channel received meanwhile (a viewer too slow skips ahead)
type tsQuality struct {
	t0             time.Time
	in0, got, ack0 int64
	sock           net.Conn
}

type viewerConnKey struct{}

// the viewer's socket, for its acknowledged bytes
func viewerConnCtx(ctx context.Context, c net.Conn) context.Context {
	return context.WithValue(ctx, viewerConnKey{}, c)
}

func newTSQuality(h *Hub, r *http.Request) *tsQuality {
	m := &tsQuality{t0: time.Now(), in0: h.bytesIn.Load(), ack0: -1}
	if c, ok := r.Context().Value(viewerConnKey{}).(net.Conn); ok {
		if a, ok := tcpAcked(c); ok {
			m.sock, m.ack0 = c, a
		}
	}
	return m
}

func (m *tsQuality) sent(h *Hub, c *conn, n int) {
	m.got += int64(n)
	if time.Since(m.t0) < qWindow {
		return
	}
	got, ack := m.got, int64(-1)
	if m.sock != nil {
		if a, ok := tcpAcked(m.sock); ok {
			got, ack = a-m.ack0, a
		}
	}
	in := h.bytesIn.Load()
	if p := in - m.in0; p > 188*500 {
		c.quality(got * 100 / p)
	}
	m.t0, m.in0, m.got, m.ack0 = time.Now(), in, 0, ack
	if ack < 0 {
		m.sock = nil
	}
}

// HLS: seconds of video the player fetched against the seconds that went by
type hlsQuality struct {
	mu  sync.Mutex
	t0  time.Time
	got float64
}

func (m *hlsQuality) fetched(c *conn, d float64) {
	m.mu.Lock()
	defer m.mu.Unlock()
	now := time.Now()
	if m.t0.IsZero() {
		m.t0 = now
	}
	m.got += d
	if el := now.Sub(m.t0).Seconds(); el >= qWindow.Seconds() {
		c.quality(int64(m.got*100/el + 0.5))
		m.t0, m.got = now, 0
	}
}
