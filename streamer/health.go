package main

import (
	"fmt"
	"log"
	"math"
	"strings"
	"sync/atomic"
	"time"
)

// Buffer Health Manager: per DASH channel, what is really ready ahead of the output (seconds of media whose video and
// audio segments are downloaded), how fast that grows, what is late or missing, and a state with hysteresis.
// Settings > dash_buffer_health: "observe" (default: measured and shown only), "on" (it also steers the read-ahead and
// the priority of the next segments), "off". Computed by the channel's pull goroutine: no goroutine, no lock of its own.

type bhState int32

const (
	bhHealthy bhState = iota
	bhGood
	bhWarning
	bhCritical
	bhSourceDown
)

var bhNames = [...]string{"HEALTHY", "GOOD", "WARNING", "CRITICAL", "SOURCE_DOWN"}

func (s bhState) String() string { return bhNames[s] }

// dwell before a better state is believed (worse ones apply at once, except a dip from HEALTHY)
const (
	bhUpDwell   = 5 * time.Second
	bhDownDwell = 3 * time.Second
	bhTauWindow = 20 * time.Second
)

type health struct {
	// shown in the stats (atomics: read by /stats while the pull writes)
	state    atomic.Int32
	readyMs  atomic.Int64 // contiguous media ready ahead of the output
	readyB   atomic.Int64
	inflight atomic.Int32
	missing  atomic.Int32
	listedMs atomic.Int64 // media listed by the source ahead of the output
	tteMs    atomic.Int64 // time to empty at the current fill rate (-1: not emptying)
	tauX100  atomic.Int64 // fill rate: media seconds made ready per second (100 = real time)
	since    atomic.Int64 // state since (unix ms)
	changes  atomic.Int64
	// pull goroutine only
	up, down time.Time // since when every measurement was better / worse than the state
	best     bhState   // the worst of the better measurements since up
	samples  [32]struct {
		at  time.Time
		end int64
	}
	ns int
}

func newHealth() *health {
	h := &health{}
	h.tteMs.Store(-1)
	h.tauX100.Store(100)
	h.since.Store(time.Now().UnixMilli())
	return h
}

func bhMode() string {
	switch m := cfg().BufferHealth; m {
	case "on", "off":
		return m
	}
	return "observe"
}

func (h *health) get() bhState { return bhState(h.state.Load()) }

// view: what the pull measured this turn
type bhView struct {
	ready, listed, sd, low, high time.Duration
	readyEnd                     int64 // 90 kHz, end of the contiguous ready media
	readyB                       int64
	inflight, missing            int
	headLate, sourceDown         bool
	slow                         bool // the channel's downloads take most of a segment's duration
}

// update: new measurement -> fill rate, time to empty, state (with hysteresis)
func (h *health) update(v bhView, now time.Time) bhState {
	h.readyMs.Store(v.ready.Milliseconds())
	h.readyB.Store(v.readyB)
	h.inflight.Store(int32(v.inflight))
	h.missing.Store(int32(v.missing))
	h.listedMs.Store(v.listed.Milliseconds())
	// fill rate over the last bhTauWindow: how fast the end of the ready media moves (1 = as fast as it plays)
	h.samples[h.ns%len(h.samples)] = struct {
		at  time.Time
		end int64
	}{now, v.readyEnd}
	h.ns++
	tau := 1.0
	for k := 1; k < min(h.ns, len(h.samples)); k++ {
		old := h.samples[(h.ns-1-k)%len(h.samples)]
		if el := now.Sub(old.at); el >= bhTauWindow || k == min(h.ns, len(h.samples))-1 {
			if el > 2*time.Second {
				tau = float64(v.readyEnd-old.end) / 90000 / el.Seconds()
			}
			break
		}
	}
	h.tauX100.Store(int64(math.Round(tau * 100)))
	tte := time.Duration(-1)
	if tau < 0.98 {
		tte = time.Duration(float64(v.ready) / (1 - math.Max(tau, 0)))
	}
	h.tteMs.Store(tte.Milliseconds())

	var want bhState
	switch {
	case v.sourceDown:
		want = bhSourceDown
	case v.headLate || v.ready < v.sd:
		want = bhCritical
	case v.ready < v.low || tte >= 0 && tte < v.low:
		want = bhWarning
	case v.ready < v.high-v.sd-v.sd/2 || v.slow:
		want = bhGood
	default:
		want = bhHealthy
	}
	cur := h.get()
	switch {
	case want > cur: // worse: at once (a small dip from HEALTHY must last a moment)
		h.up = time.Time{}
		if h.down.IsZero() {
			h.down = now
		}
		if cur != bhHealthy || want > bhGood || now.Sub(h.down) >= bhDownDwell {
			h.set(want, now)
		}
	case want < cur: // better: once every measurement for the dwell was, to the worst of them
		h.down = time.Time{}
		if h.up.IsZero() {
			h.up, h.best = now, want
		}
		h.best = max(h.best, want)
		dwell := bhUpDwell
		if cur == bhCritical {
			dwell = bhDownDwell
		}
		if now.Sub(h.up) >= dwell {
			h.set(h.best, now)
		}
	default:
		h.up, h.down = time.Time{}, time.Time{}
	}
	return h.get()
}

func (h *health) set(s bhState, now time.Time) {
	h.up, h.down = time.Time{}, time.Time{}
	h.state.Store(int32(s))
	h.since.Store(now.UnixMilli())
	h.changes.Add(1)
}

func (h *health) stats() map[string]any {
	return map[string]any{"state": h.get().String(), "ready_s": float64(h.readyMs.Load()/100) / 10, "ready_mb": float64(h.readyB.Load()>>17) / 8,
		"inflight": h.inflight.Load(), "missing": h.missing.Load(), "listed_s": float64(h.listedMs.Load()/100) / 10,
		"tte_s": tteS(h.tteMs.Load()), "fill_rate": float64(h.tauX100.Load()) / 100, "state_since": h.since.Load() / 1000,
		"changes": h.changes.Load(), "mode": bhMode()}
}

// observe (pull goroutine, as the lead piece pc leaves): measures the lead pieces from pc up to the horizon and
// updates the state. Full = everything the source lists within the read-ahead window is ready.
func (p *dashPull) observe(lead []piece, pc piece, win, prebuf time.Duration) bhState {
	hl := p.h.health()
	ds := p.ds
	i := nextPiece(lead, pc.start)
	if bhMode() == "off" || i >= len(lead) {
		return hl.get()
	}
	now := time.Now()
	sd := time.Duration(lead[i].end-lead[i].start) * time.Second / 90000
	v := bhView{sd: max(sd, 500*time.Millisecond), high: win}
	v.low = max(3*v.sd, prebuf)
	v.listed = time.Duration(lead[len(lead)-1].end-lead[i].start) * time.Second / 90000
	horizon := lead[i].start + int64(win/time.Millisecond)*90
	lines := make([][]piece, len(p.slots))
	next := make([]int, len(p.slots))
	for k := 1; k < len(p.slots); k++ {
		lines[k] = ds.line(p.slots[k])
		next[k] = nextPiece(lines[k], lead[i].start)
	}
	// arriving: the tail the source just listed (not requested yet, or requested less than 2 segments ago, nothing
	// older missing before it); the buffer is full when all but that is ready
	contiguous, tail := true, true
	var arriving time.Duration
	miss, had := "", ""
	v.readyEnd = lead[i].start
	ds.mu.Lock()
	gen, refusals, refits := ds.gen, ds.refusals, ds.refits
	for n := i; n < len(lead) && n < i+aheadMax && lead[n].start < horizon; n++ {
		st, b, at := ds.readyLocked(lead[n])
		vst := st
		for k := 1; k < len(p.slots); k++ {
			for al := lines[k]; next[k] < len(al) && al[next[k]].start < lead[n].end; next[k]++ {
				ast, ab, aat := ds.readyLocked(al[next[k]])
				if ast < st || ast == st && aat.Before(at) {
					st, at = ast, aat
				}
				b += ab
			}
		}
		dur := time.Duration(lead[n].end-lead[n].start) * time.Second / 90000
		switch st {
		case segReady:
			if contiguous {
				v.ready += dur
				v.readyEnd, v.readyB = lead[n].end, v.readyB+b
				had = repLabel(lead[n].rep)
			} else {
				tail = false
			}
			continue
		case segInflight:
			v.inflight++
			tail = tail && now.Sub(at) < 2*v.sd
		case segFailed:
			v.missing++
			tail = false
		}
		if contiguous {
			what := repLabel(lead[n].rep)
			if vst == segReady {
				what = "audio"
			}
			miss = what + " " + [...]string{"not asked yet", "failed", "downloading"}[st]
			if lead[n].fill {
				miss += " (the programme under an ad break)"
			}
		}
		contiguous = false
		if tail {
			arriving += dur
		}
	}
	edgeAt, fetched := ds.edgeAt, ds.fetched
	ds.mu.Unlock()
	v.high = max(min(win, v.listed-arriving), v.sd)
	if o := p.o; o != nil && !o.paceWall.IsZero() && v.ready == 0 {
		v.headLate = now.After(o.due(lead[i].start + o.off).Add(-500 * time.Millisecond))
	}
	stall := time.Duration(cfg().StallTimeout) * time.Second
	v.sourceDown = ds.isLive() && v.ready == 0 && (now.Sub(edgeAt) > stall || now.Sub(fetched) > stall)
	if p95, ok := ds.lat.p95(); ok {
		v.slow = p95 > 3*v.sd/4
	}
	prev, prevAt := time.Duration(hl.readyMs.Load())*time.Millisecond, hl.lastAt()
	st := hl.update(v, now)
	sw := ds.abrSwitches.Load()
	jumped := p.observed && time.Duration(lead[i].start-p.obsPos)*time.Second/90000 > now.Sub(prevAt)+2*v.sd // the output moved on past it
	if prevAt.IsZero() || jumped || now.Sub(p.fellLog) < time.Minute || ds.ctx.Err() != nil {
	} else if why := fellWhy(prev, v.ready, now.Sub(prevAt), v.sd, map[string]bool{
		"new connection to the source": !p.observed, "quality changed": sw != p.obsSw, "new manifest": gen != p.obsGen,
		"ad break refused": refusals != p.obsRefusals, "the programme under an ad break moved to its real time": refits != p.obsRefits,
	}); why != "" {
		p.fellLog = now
		m := why + ": first missing " + miss
		if had != "" {
			m += ", the ready ones " + had
		}
		log.Printf("stream %d: %s", p.h.id, m)
		streamEvent(p.h.id, "warning", m)
	}
	p.observed, p.obsSw, p.obsGen, p.obsPos, p.obsRefusals, p.obsRefits = true, sw, gen, lead[i].start, refusals, refits
	if cfg().LatencyProfile == "auto" {
		autoFor(p.h.id).note(st, now)
	}
	return st
}

const (
	segPending = iota // not requested yet
	segFailed         // its download failed (refused, late, broken)
	segInflight
	segReady
)

// readyLocked (d.mu held): whether a piece's segment is downloaded, in flight (since when), failed or not requested,
// and its size
func (d *dashSession) readyLocked(pc piece) (int, int64, time.Time) {
	k := pc.rep.segKey(pc.seg)
	e, ok := d.cache[k]
	if !ok {
		if _, f := d.failed[k]; f {
			return segFailed, 0, time.Time{}
		}
		return segPending, 0, time.Time{}
	}
	select {
	case <-e.done:
		if e.err != nil {
			return segFailed, 0, e.at
		}
		return segReady, int64(len(e.data)), e.at
	default:
		return segInflight, 0, e.at
	}
}

// steer (bhMode "on"): a full buffer pauses the read-ahead until it goes down a segment (LoadControl); a buffer
// running low gives the next 2 segments missing the reserved download places (their duplicate policy unchanged)
func (p *dashPull) steer(lead []piece, pc piece, st bhState, win time.Duration) {
	hl := p.h.health()
	i := nextPiece(lead, pc.start)
	ready := time.Duration(hl.readyMs.Load()) * time.Millisecond
	if i < len(lead) {
		p.readyEnd = lead[i].start + int64(ready/time.Millisecond)*90
	}
	if bhMode() != "on" || i >= len(lead) {
		p.pause = false
		return
	}
	sd := time.Duration(lead[i].end-lead[i].start) * time.Second / 90000
	high := min(win, time.Duration(hl.listedMs.Load())*time.Millisecond)
	switch {
	case st == bhHealthy && ready >= high-sd/2:
		p.pause = true
	case st >= bhWarning || ready < high-sd:
		p.pause = false
	}
	if st < bhWarning {
		return
	}
	n := 0
	for k := i; k < len(lead) && n < 2; k++ {
		if p.ds.urge(lead[k]) {
			n++
		}
	}
}

// urge: a segment not downloaded yet is wanted now (false when it is there already)
func (d *dashSession) urge(pc piece) bool {
	d.mu.Lock()
	e, ok := d.cache[pc.rep.segKey(pc.seg)]
	d.mu.Unlock()
	if !ok {
		return false
	}
	select {
	case <-e.done:
		return false
	default:
		e.rush()
		return true
	}
}

func tteS(ms int64) float64 {
	if ms < 0 {
		return -1
	}
	return float64(ms/100) / 10
}

// lastAt: when the last measure was made (pull goroutine)
func (h *health) lastAt() time.Time {
	if h.ns == 0 {
		return time.Time{}
	}
	return h.samples[(h.ns-1)%len(h.samples)].at
}

// fellWhy: the ready media fell faster than it plays (by more than the time gone plus 2 segments, 4 s at least), and
// what changed since the last measure; "" when it did not. A buffer emptied at once, not by the clock, is told with it
func fellWhy(prev, ready, el, sd time.Duration, changed map[string]bool) string {
	if drop := prev - ready; drop < 4*time.Second || drop <= el+2*sd {
		return ""
	}
	var c []string
	for _, k := range []string{"new connection to the source", "quality changed", "new manifest", "ad break refused", "the programme under an ad break moved to its real time"} {
		if changed[k] {
			c = append(c, k)
		}
	}
	if len(c) == 0 {
		c = append(c, "nothing else changed")
	}
	return fmt.Sprintf("ready buffer fell from %.1f s to %.1f s in %.1f s, faster than it plays (%s)", prev.Seconds(), ready.Seconds(), el.Seconds(), strings.Join(c, ", "))
}

func repLabel(r *dashRep) string {
	if r == nil {
		return "?"
	}
	if r.height > 0 {
		return qLabel(r)
	}
	return r.id
}
