package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"strings"
	"time"
)

// outageEvery: during an outage, one line in the channel's logs this often (then sparser, outageGap: a dead channel does
// not fill the logs)
var outageEvery = 30 * time.Second

// outageGap: the least time between two lines after the outage lasted d: outageEvery for 5 min, 5 min for an hour, then hourly
func outageGap(d time.Duration) time.Duration {
	switch {
	case d <= 5*time.Minute:
		return 0
	case d <= time.Hour:
		return 5 * time.Minute
	}
	return time.Hour
}

// outageWatch: while the source gives nothing (attempts failing, or a DASH source without a new segment), one line every
// outageEvery in the channel's logs: for how long, the failed requests and reconnections meanwhile, the last error and the
// proxy; one more line when it answers again
func (h *Hub) outageWatch(ctx context.Context) {
	t := time.NewTicker(outageEvery)
	defer t.Stop()
	var from, logged time.Time
	var ds *dashSession
	var ok0, req0, fails, recs, reqAll, recAll int64
	rec0 := h.reconns.Load()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
		now := time.Now()
		if cur := h.dash.Load(); cur != ds {
			ds, ok0, req0 = cur, 0, 0
		}
		var ok, req int64
		via, last := "", ""
		if p := h.via.Load(); p != nil {
			via = *p
		}
		if ds != nil {
			ok, req = ds.st.segOK.Load(), ds.st.reqFailed.Load()
			if f := ds.st.lastFail.Load(); f != nil && req > req0 {
				via, last = f.via, f.err
			}
		}
		rec := h.reconns.Load()
		h.mu.Lock()
		failing := !h.failFrom.IsZero()
		if last == "" {
			last = h.lastErr
		}
		name := h.cfg.srcName(h.srcIdx)
		h.mu.Unlock()
		down := failing || ds != nil && ok == ok0 || ds == nil && now.Unix()-h.lastData.Load() >= int64(outageEvery/time.Second)
		fails, recs = fails+req-req0, recs+rec-rec0
		reqAll, recAll = reqAll+req-req0, recAll+rec-rec0
		ok0, req0, rec0 = ok, req, rec
		if !down {
			if !from.IsZero() {
				streamEvent(h.id, "info", fmt.Sprintf("%s answers again after %s (%s meanwhile)", name, now.Sub(from).Round(time.Second), tally(recAll, reqAll, ds != nil)))
			}
			from, fails, recs, reqAll, recAll = time.Time{}, 0, 0, 0, 0
			continue
		}
		if from.IsZero() {
			from, logged = now.Add(-outageEvery), time.Time{}
		}
		if now.Sub(logged) < outageGap(now.Sub(from)) {
			continue
		}
		if last == "" {
			last = "nothing came"
		}
		since := from
		if logged.After(from) {
			since = logged
		}
		streamEvent(h.id, "warning", fmt.Sprintf("%s still not answering after %s (last %s: %s), last error: %s, via %s", name, now.Sub(from).Round(time.Second),
			now.Sub(since).Round(time.Second), tally(recs, fails, ds != nil), redact(strings.TrimPrefix(last, name+": ")), proxyLabel(via)))
		logged, fails, recs = now, 0, 0
	}
}

// tally: "2 failed attempts" (+ ", 31 failed segment requests" for a DASH source)
func tally(attempts, reqs int64, dash bool) string {
	s := fmt.Sprintf("%d failed attempts", attempts)
	if dash {
		s += fmt.Sprintf(", %d failed segment requests", reqs)
	}
	return s
}

// proxyLabel: the proxy's name in Proxies (the panel sends the names by a hash of their address), "direct" without one
func proxyLabel(p string) string {
	switch {
	case p == "":
		return "direct"
	case strings.HasPrefix(p, linkProxy):
		return "the link to the other server"
	}
	sum := sha256.Sum256([]byte(p))
	if n := cfg().ProxyNames[hex.EncodeToString(sum[:8])]; n != "" {
		return "proxy " + n
	}
	return "a proxy"
}
