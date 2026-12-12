package main

import (
	"io"
	"sync/atomic"
	"time"
)

// an HLS pull that plays: a request with no answer for hlsFirstByte (hls.js, Shaka: 10 s), or no byte for hlsIdle once
// it answered (ExoPlayer, XC VM: 8 s), is cut and asked again; a slow one that keeps bringing bytes is never cut.
// Opening the channel keeps the usual timeouts (a provider starting its channel on demand can take a while)
const (
	hlsFirstByte = 10 * time.Second
	hlsIdle      = segIdle
)

// idleBody: every byte read gives the request d more (its timer cancels it)
type idleBody struct {
	io.ReadCloser
	t      *time.Timer
	d      time.Duration
	flowed *atomic.Bool
}

func (b idleBody) Read(p []byte) (int, error) {
	n, err := b.ReadCloser.Read(p)
	if n > 0 {
		b.flowed.Store(true)
		b.t.Reset(b.d)
	}
	return n, err
}

// hlsPaths: the proxy paths of an HLS pull (pathhealth.go), like the DASH sessions: its proxy, or once a request failed
// by it (unreachable, or nothing came) another of its group, which the pull keeps for pathExclude; a proxy beaten that
// way (another brought the answer) counts as failing: 3 times and it is set aside 5 min for every channel
type hlsPaths struct {
	id         int64
	own        string
	alts       []string
	avoid      atomic.Pointer[avoided]
	altRefused atomic.Bool
}

type avoided struct {
	p      string
	at     time.Time
	blamed atomic.Bool
}

func (hp *hlsPaths) list() []string {
	ps := []string{hp.own}
	if hp.own == "" || hp.altRefused.Load() || !cfg().ProxySwitch && !cfg().ProxyFailover {
		return ps
	}
	for _, a := range hp.alts {
		if a != "" && a != hp.own {
			ps = append(ps, a)
		}
	}
	return ps
}

func (hp *hlsPaths) pick() string {
	ps := hp.list()
	if a := hp.avoid.Load(); a != nil && time.Since(a.at) < pathExclude {
		if p, ok := bestPath(ps, a.p); ok {
			return p
		}
	}
	if len(ps) == 1 || !pathOf(ps[0]).excluded() {
		return ps[0]
	}
	if p, ok := bestPath(ps[1:], ""); ok {
		return p
	}
	return ps[0]
}

// result: what a request by path p says about it (silent: cut for bringing nothing)
func (hp *hlsPaths) result(p string, err error, took time.Duration, silent bool) {
	switch {
	case err == nil:
		pathOf(p).ok(took)
		if a := hp.avoid.Load(); a != nil && a.p != p && a.blamed.CompareAndSwap(false, true) && pathOf(a.p).fail() {
			streamEvent(hp.id, "warning", "a source proxy brings nothing where another of its group answers: its channels go by the others for 5 min")
		}
	case p != hp.own && (httpCode(err) == 401 || httpCode(err) == 403):
		hp.altRefused.Store(true) // the source wants its own exit: no other path for this channel
		hp.avoid.Store(nil)
	case len(hp.list()) > 1 && (silent || proxyDown(err)):
		a := &avoided{p: p, at: time.Now()}
		if proxyDown(err) {
			a.blamed.Store(true)
			if pathOf(p).fail() {
				streamEvent(hp.id, "warning", "a source proxy cannot reach the source ("+shortErr(err).Error()+"): its channels go by the other proxies of its group for 5 min")
			}
		}
		hp.avoid.Store(a)
	}
}
