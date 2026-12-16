package main

import (
	"context"
	"errors"
	"fmt"
	"sync/atomic"
	"time"
)

// Backup sources, like XC VM's puller (nothing for 8 s = stalled; the source is asked again, then the next one), and
// only once it is sure: nothing came for backupStall past when something was due (a slow download still brings bytes:
// not stalled) and the viewers' buffer is empty (DASH: under backupMargin ready ahead of the output; the other kinds pass
// the source on as it comes). The source is then asked again at once and has reconnectWait to bring media, else the
// next source plays (connected then, like XC VM). A DASH channel without backup is asked again the same way, every
// 0.5 s while nothing comes (dashQuickFor at most), instead of waiting on a segment for a minute.
const (
	backupStall   = 8 * time.Second
	reconnectWait = 3 * time.Second
	backupMargin  = 5 * time.Second
	dashQuickFor  = 10 * time.Minute
	retryMax      = 8 * time.Second // the longest wait between attempts dashQuickFor after the source last gave media
	// dashRetryFirst: a DASH channel without backup whose manifest still answers gives the stalled segment's own retry
	// (on a fresh connection, by another proxy of its group) that long more before it asks the whole source again:
	// players never restart for one segment
	dashRetryFirst = 4 * time.Second
)

var errStalled = errors.New("stalled") // the cause of a pull stallWatch ended

// stallWatch ends the pull once its source is stalled (a channel with backups, or a DASH one without that played), or
// once a reconnect brought nothing within quick (0: not a reconnect); why says which
func (h *Hub) stallWatch(ctx context.Context, cut context.CancelCauseFunc, quick time.Duration, single bool, why *atomic.Pointer[string]) {
	start := time.Now()
	h.dueAt.Store(0)
	t := time.NewTicker(250 * time.Millisecond)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
		if single && h.kind.Load() != "dash" {
			continue // alone, MPEG-TS and HLS keep the stall timeout and the reconnect attempts of the settings
		}
		now := time.Now()
		in := time.UnixMilli(h.inAt.Load())
		got := in.After(start)
		if quick > 0 && !got {
			if now.Sub(start) >= quick {
				msg := fmt.Sprintf("nothing %d s after reconnecting", int(quick/time.Second))
				why.Store(&msg)
				cut(errStalled)
				return
			}
			continue
		}
		if single && !got {
			continue // a channel without backup: its first connection takes the time it needs
		}
		ref := start
		if got {
			ref = in
		}
		if due := time.UnixMilli(h.dueAt.Load()); due.After(ref) {
			ref = due
		}
		quiet := now.Sub(ref)
		if quiet >= backupStall && h.bufferEmpty() && (!single || quiet >= backupStall+dashRetryFirst || !h.manifestAnswers()) {
			msg := fmt.Sprintf("nothing received for %d s", int(now.Sub(ref)/time.Second))
			why.Store(&msg)
			cut(errStalled)
			return
		}
	}
}

// manifestAnswers: the DASH source's manifest came within backupStall (the source answers, only segments are stuck)
func (h *Hub) manifestAnswers() bool {
	ds := h.dash.Load()
	if ds == nil {
		return false
	}
	ds.mu.Lock()
	defer ds.mu.Unlock()
	return time.Since(ds.fetched) < backupStall
}

// bufferEmpty: what the viewers have ahead runs out (DASH: under backupMargin ready ahead of the output)
func (h *Hub) bufferEmpty() bool {
	if h.kind.Load() != "dash" {
		return true
	}
	return time.Duration(h.health().readyMs.Load())*time.Millisecond < backupMargin
}

// hlsResume: the last segment an HLS pull played, to go on from it when it reconnects
type hlsResume struct {
	src string
	seq int64
	at  time.Time
}

// blameProxy: a reconnect that did not even get the manifest in its seconds counts as a failure of its proxy (a proxy
// that hangs gives no error to fail over on; 3 in a row set it aside, pathhealth.go) and the next attempt goes by
// another of its group; "" without a group
func (d *dashSession) blameProxy() string {
	p := d.primaryPath()
	if len(d.pathsOf()) < 2 {
		return ""
	}
	if pathOf(p).fail() {
		streamEvent(d.c.ID, "warning", "a source proxy does not answer: its channels go by the other proxies of its group for 5 min")
	}
	return p
}
