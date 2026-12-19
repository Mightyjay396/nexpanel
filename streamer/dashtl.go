package main

import (
	"context"
	"crypto/tls"
	"errors"
	"fmt"
	"io"
	"maps"
	"math"
	"net"
	"net/http"
	"net/url"
	"slices"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

// DASH live played the way the big open-source players do it (Shaka, dash.js, ExoPlayer): every Period — the
// programme and each SSAI ad break — sits on one presentation timeline and each output track is followed
// across periods; segments download ahead and in parallel, are asked again until their deadline (a second
// request by another proxy of its group for a segment at risk of coming too late, half the bytes at most) and
// are checked complete; the TS output keeps continuous
// timestamps and counters, also across a reconnect.

// piece: one media segment placed on the presentation timeline (90 kHz), cut at its period end
type piece struct {
	rep        *dashRep
	seg        dashSeg
	start, end int64
	fill       bool // the programme under a refused ad break
}

func (r *dashRep) at90(t int64) int64 {
	return int64(math.Round(r.pstart*90000)) + to90k(t-r.pto, r.ts)
}

// sample90: presentation time (90 kHz) of a time of the track (its timescale may differ from the MPD's)
func (r *dashRep) sample90(tr *mp4Track, t int64) int64 {
	pto := r.pto
	if tr.timescale != r.ts && r.ts > 0 {
		pto = pto * int64(tr.timescale) / int64(r.ts)
	}
	return int64(math.Round(r.pstart*90000)) + to90k(t-pto, tr.timescale)
}

// slot: one output track followed across periods (the admin's video quality, an audio or subtitle track)
type slot struct{ kind, id string }

func (s slot) key() string { return s.kind + ":" + s.id }

// video: the quality asked now (changed live, without a restart), else the channel's setting
func (d *dashSession) video() string {
	if q := d.vq.Load(); q != nil {
		return *q
	}
	return d.c.Tracks.Video
}

// setVideo: another quality from the first segment not downloaded after pos on (what is downloaded plays, Shaka's
// clearBuffer false), in the same session: the output goes on at its key frame (new picture settings sent with it,
// same clock and audio), the way players switch quality
func (d *dashSession) setVideo(q string, pos int64) {
	d.mu.Lock()
	from := pos
	if l := d.lines[slot{kind: "video"}.key()]; len(l) > 0 {
		from = d.firstNotReadyLocked(l, nextPiece(l, pos), false)
	}
	d.vqPrev, d.vqFrom = d.video(), from
	d.vq.Store(&q)
	d.steps = nil
	clear(d.lines)
	d.mu.Unlock()
}

func (d *dashSession) pick(reps []*dashRep, s slot) *dashRep {
	switch s.kind {
	case "video":
		if s.id != "" {
			return selVideo(reps, s.id) // one of the qualities offered to restreamers
		}
		return selVideo(reps, d.video())
	case "audio":
		return matchID(hlsAudio(reps), audioIDs, s.id, true)
	}
	return matchID(hlsText(reps), textIDs, s.id, false)
}

// matchID: the same track in another period (an ad break often has fewer languages / another codec)
func matchID(rs []*dashRep, ids func([]*dashRep) []string, id string, loose bool) *dashRep {
	if len(rs) == 0 {
		return nil
	}
	l := ids(rs)
	lang, rest, _ := strings.Cut(id, ":")
	fam, _, _ := strings.Cut(rest, ":")
	var sameLang, sameFam *dashRep
	for i, x := range l {
		if x == id {
			return rs[i]
		}
		xl, xr, _ := strings.Cut(x, ":")
		xf, _, _ := strings.Cut(xr, ":")
		switch {
		case xl == lang && xf == fam && sameLang == nil:
			sameLang = rs[i]
		case xl == lang && sameLang == nil:
			sameLang = rs[i]
		case xf == fam && sameFam == nil:
			sameFam = rs[i]
		}
	}
	switch {
	case sameLang != nil:
		return sameLang
	case !loose:
		return nil
	case sameFam != nil:
		return sameFam
	}
	return rs[0]
}

// refPeriod: the period the track choice is made on (the programme: the one with the most tracks, the latest on a tie)
func (d *dashSession) refPeriod() []*dashRep {
	d.mu.Lock()
	defer d.mu.Unlock()
	var best []*dashRep
	for _, p := range d.periods {
		if len(p.reps) >= len(best) {
			best = p.reps
		}
	}
	return best
}

func chosenIDs(ids, want []string, firstIfNone bool) []string {
	var out []string
	for _, id := range ids {
		if len(want) == 0 && !firstIfNone || wanted(want, id) {
			out = append(out, id)
		}
	}
	if len(out) == 0 && firstIfNone && len(ids) > 0 {
		out = ids[:1]
	}
	return out
}

// tsSlots: what the TS output carries (quality + audio tracks of the Map tab), video first
func (d *dashSession) tsSlots() []slot {
	reps := d.refPeriod()
	var out []slot
	if selVideo(reps, d.video()) != nil {
		out = append(out, slot{kind: "video"})
	}
	for _, id := range chosenIDs(audioIDs(hlsAudio(reps)), d.c.Tracks.Audio, true) {
		out = append(out, slot{kind: "audio", id: id})
	}
	return out
}

// rsSlots: the video qualities a restreamer line gets with "every quality for restreamers": the channel's ladder up to
// its own quality (the ones it can decrypt: their init is read first, a master is read once), highest first
func (d *dashSession) rsSlots() []slot {
	reps := d.refPeriod()
	top := selVideo(reps, d.video())
	if top == nil {
		return nil
	}
	l := ladderOf(reps, top)
	if !d.keys.empty() {
		ctx, cancel := context.WithTimeout(d.ctx, 5*time.Second)
		defer cancel()
		l = slices.DeleteFunc(l, func(r *dashRep) bool {
			if r == top {
				return false
			}
			tracks, err := d.initTracks(ctx, r)
			if err != nil {
				return true
			}
			for _, tr := range tracks {
				if tr.enc != nil && d.keys.key(tr.enc.kid) == nil {
					return true
				}
			}
			return false
		})
	}
	v := hlsVideo(reps)
	ids := qualityIDs(dashQualities(v))
	var out []slot
	for i := len(l) - 1; i >= 0; i-- {
		if j := slices.Index(v, l[i]); j >= 0 {
			out = append(out, slot{kind: "video", id: ids[j]})
		}
	}
	return out
}

// hlsSlots: the HLS renditions (TS tracks + the chosen subtitles)
func (d *dashSession) hlsSlots() []slot {
	out := d.tsSlots()
	for _, id := range chosenIDs(textIDs(hlsText(d.refPeriod())), d.c.Tracks.Subs, false) {
		out = append(out, slot{kind: "text", id: id})
	}
	return out
}

// line: the pieces of one slot over every period of the current manifest (built once per refresh)
func (d *dashSession) line(s slot) []piece {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.linesGen != d.gen {
		clear(d.lines)
		d.linesGen = d.gen
	}
	if l, ok := d.lines[s.key()]; ok {
		return l
	}
	var l []piece
	for pi, p := range d.periods {
		r := d.pick(p.reps, s)
		if r == nil {
			continue
		}
		pst, end := int64(math.Round(p.start*90000)), int64(math.MaxInt64)
		if !math.IsInf(p.end, 1) {
			end = int64(math.Round(p.end * 90000))
		}
		segs, fill := r.segs, false
		if _, ok := d.refused[p.start]; ok && len(r.segs) > 0 {
			last := r.segs[len(r.segs)-1]
			if c := d.under(s, pi, pst, min(end, r.at90(last.t)+to90k(last.d, r.ts))); c != nil {
				r, segs, fill = c, c.segs, true
			}
		}
		var lad []*dashRep
		var prev, top *dashRep
		if s.kind == "video" && s.id == "" && !fill {
			if len(d.steps) > 0 {
				lad = d.ladderLocked(p.reps, r) // adaptive quality: the quality asked for each time
			}
			if prev = selVideo(p.reps, d.vqPrev); prev == r || d.vqFrom == 0 {
				prev = nil
			}
		}
		if s.kind == "video" && s.id != "" && !fill {
			if top = selVideo(p.reps, d.video()); top != nil {
				lad = d.ladderLocked(p.reps, top)
			}
		}
		for _, sg := range segs {
			r, sg := r, sg
			if t := r.at90(sg.t); prev != nil && t < d.vqFrom {
				if ps, ok := prev.segAt(t); ok {
					r, sg = prev, ps // downloaded before the quality changed
				}
			} else if top != nil {
				r, sg = d.capLocked(lad, top, r, sg)
			} else if lad != nil {
				r, sg = d.mixLocked(lad, r, sg)
			}
			st := max(r.at90(sg.t), pst) // what a segment holds before its period start is not shown (MSE append window)
			en := min(st+to90k(sg.d, r.ts), end)
			n := len(l)
			if en-st < 90 || n > 0 && st < l[n-1].start+90 {
				continue // nothing left before the period end, or not after the previous piece
			}
			if n > 0 && st < l[n-1].end {
				l[n-1].end = st // the previous period runs over this one: it stops where this one starts
			}
			l = append(l, piece{r, sg, st, en, fill})
		}
	}
	d.lines[s.key()] = l
	return l
}

// under: the programme's own segments for a refused ad break [pst, end) (90 kHz). The broadcast under the ad stays
// on the content server, numbered on (as XC VM plays it): the programme's representation (most time listed) goes
// on over the break with its init, keys and tracks, so nothing switches for the viewers. Called with d.mu held.
func (d *dashSession) under(s slot, pi int, pst, end int64) *dashRep {
	tot := map[string]int64{} // outside this break: a long break may list more time than the programme around it
	for j, p := range d.periods {
		if r := d.pick(p.reps, s); j != pi && r != nil && r.ts > 0 {
			for _, sg := range r.segs {
				tot[r.initKey()] += to90k(sg.d, r.ts)
			}
		}
	}
	dom, most := "", int64(0)
	for u, v := range tot {
		if v > most {
			dom, most = u, v
		}
	}
	var c *dashRep
	for j := pi - 1; j >= 0 && c == nil; j-- {
		if r := d.pick(d.periods[j].reps, s); r != nil && len(r.segs) > 0 && r.initKey() == dom {
			c = r
		}
	}
	for j := pi + 1; j < len(d.periods) && c == nil; j++ {
		if r := d.pick(d.periods[j].reps, s); r != nil && len(r.segs) > 0 && r.initKey() == dom {
			c = r
		}
	}
	if ad := d.pick(d.periods[pi].reps, s); c == nil || c.mediaTpl == "" || ad != nil && ad.initKey() == dom {
		return nil
	}
	step := usualDur(c.segs)
	d90 := to90k(step, c.ts)
	if d90 <= 0 {
		return nil
	}
	cp := *c
	cp.pstart, cp.pend = d.periods[pi].start, d.periods[pi].end
	cp.pto = c.pto + int64(math.Round((cp.pstart-c.pstart)*float64(c.ts))) // same clock as the programme
	cp.segs = nil
	known := d.fillReal[dom]
	add := func(sg dashSeg) bool {
		st := c.at90(sg.t)
		if st >= end || len(cp.segs) >= 4000 {
			return false
		}
		if st+to90k(sg.d, c.ts) > pst && sg.num >= 0 {
			cp.segs = append(cp.segs, sg)
		}
		return true
	}
	if c.pstart <= d.periods[pi].start {
		// on from the programme before the break: each number after the other, at the real time learned for it
		// when it played (the encoder cuts short segments at each splice), else one usual duration on
		a := c.segs[len(c.segs)-1] // from its last segment: it may run over the splice (the rest of it plays first)
		for n, t := a.num, a.t; ; n++ {
			sg := dashSeg{t: t, d: step, num: n}
			if k, ok := known[n]; ok {
				sg = k
			}
			if !add(sg) {
				break
			}
			t = sg.t + sg.d
		}
	} else {
		b := c.segs[0] // the programme after the break, counted back
		for k := floorDiv(pst-c.at90(b.t), d90); add(dashSeg{t: b.t + k*step, d: step, num: b.num + k}); k++ {
		}
	}
	if len(cp.segs) == 0 {
		return nil
	}
	return &cp
}

// realFill: a piece of programme under a refused break on the real time of its samples; what differs from the
// computed time is learned for the pieces after it (their lines are built again)
func (p *dashPull) realFill(pc piece, tr *mp4Track, ss []mp4Sample) piece {
	if !pc.fill || len(ss) == 0 || tr.timescale == 0 {
		return pc
	}
	r := pc.rep
	last := ss[len(ss)-1]
	t, e := ss[0].dts, last.dts+int64(last.dur)
	if tr.timescale != r.ts {
		t, e = t*int64(r.ts)/int64(tr.timescale), e*int64(r.ts)/int64(tr.timescale)
	}
	if tol := int64(r.ts) / 50; max(t-pc.seg.t, pc.seg.t-t) <= tol && max(e-t-pc.seg.d, pc.seg.d-e+t) <= tol {
		return pc // as computed (20 ms)
	}
	p.ds.learnFill(r, dashSeg{t: t, d: e - t, num: pc.seg.num})
	pst, pend := int64(math.Round(r.pstart*90000)), int64(math.MaxInt64)
	if !math.IsInf(r.pend, 1) {
		pend = int64(math.Round(r.pend * 90000))
	}
	pc.seg.t, pc.seg.d = t, e-t
	pc.start, pc.end = max(r.at90(t), pst), min(r.at90(e), pend)
	return pc
}

func (d *dashSession) learnFill(r *dashRep, sg dashSeg) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.fillReal == nil || len(d.fillReal) > 64 {
		d.fillReal = map[string]map[int64]dashSeg{}
	}
	m := d.fillReal[r.initKey()]
	if m == nil || len(m) > 4000 {
		m = map[int64]dashSeg{}
		d.fillReal[r.initKey()] = m
	}
	m[sg.num] = sg
	d.refits++
	clear(d.lines)
}

// usualDur: the most common segment duration of a representation
func usualDur(segs []dashSeg) int64 {
	n := map[int64]int{}
	best := int64(0)
	for _, sg := range segs {
		if n[sg.d]++; n[sg.d] > n[best] {
			best = sg.d
		}
	}
	return best
}

func floorDiv(a, b int64) int64 {
	q := a / b
	if a%b != 0 && (a < 0) != (b < 0) {
		q--
	}
	return q
}

// filled: the programme stands in at pos (its ad break is refused, maybe marked by the read-ahead meanwhile)
func (d *dashSession) filled(s slot, pos int64) bool {
	l := d.line(s)
	j := nextPiece(l, pos)
	return j < len(l) && l[j].fill
}

// refusing: the read-ahead of this piece (or its init) is being refused
func (d *dashSession) refusing(pc piece) bool {
	d.mu.Lock()
	defer d.mu.Unlock()
	if e, ok := d.inits[pc.rep.initKey()]; ok && e.err != nil {
		return true
	}
	e, ok := d.cache[pc.rep.segKey(pc.seg)]
	return ok && e.fails.Load() >= 2
}

// answeredNo: the source answers this piece (or its init) with an error (HTTP status, missing key): waiting for it
// does not help, unlike a slow connection or one that times out
func (d *dashSession) answeredNo(pc piece) bool {
	no := func(err error) bool { return err != nil && (httpCode(err) != 0 || hardErr(err)) }
	d.mu.Lock()
	defer d.mu.Unlock()
	if e, ok := d.inits[pc.rep.initKey()]; ok && no(e.err) {
		return true
	}
	e, ok := d.cache[pc.rep.segKey(pc.seg)]
	if !ok || e.fails.Load() < 2 {
		return false
	}
	v, _ := e.lastErr.Load().(errVal)
	return no(v.error)
}

// markRefused: the ad server refuses the ad break of r: from now on the programme under it plays (true the first
// time, for an ad break only: a short closed period with another after it, or a new open one in its first 3 min)
func (d *dashSession) markRefused(r *dashRep) bool {
	d.mu.Lock()
	defer d.mu.Unlock()
	if _, ok := d.refused[r.pstart]; ok {
		return false
	}
	i := -1
	for k, p := range d.periods {
		if p.start == r.pstart {
			i = k
		}
	}
	if i <= 0 && (i < 0 || len(d.periods) < 2) {
		return false
	}
	p := d.periods[i]
	if math.IsInf(p.end, 1) {
		if len(r.segs) == 0 || float64(r.at90(r.segs[len(r.segs)-1].t))/90000-p.start > 180 {
			return false
		}
	} else if p.end-p.start > 180 || i == len(d.periods)-1 {
		return false
	}
	if d.refused == nil {
		d.refused = map[float64]time.Time{}
	}
	for k := range d.refused {
		if k < d.periods[0].start {
			delete(d.refused, k) // gone from the manifest
		}
	}
	d.refused[p.start] = time.Now()
	d.refusals++
	clear(d.lines)
	return true
}

// nextPiece: index of the piece holding pos (or the first one after it)
func nextPiece(l []piece, pos int64) int {
	return sort.Search(len(l), func(i int) bool { return l[i].end > pos+90 })
}

func (d *dashSession) waitUpdate(ctx context.Context, most time.Duration) {
	d.mu.Lock()
	ch := d.upd
	d.mu.Unlock()
	t := time.NewTimer(most)
	defer t.Stop()
	select {
	case <-ch:
	case <-t.C:
	case <-ctx.Done():
	}
}

// keepFresh reads the manifest again in the background on its own rhythm (minimumUpdatePeriod, 2-10 s):
// downloads never wait for it
func (d *dashSession) keepFresh(ctx context.Context, errs *errBox) {
	fails := 0
	for {
		wait := d.updateEvery()
		if fails > 0 && fails <= 3 {
			wait = time.Second // like dash.js: a manifest that failed is asked again soon (3 times), then at its pace
		}
		t := time.NewTimer(wait)
		select {
		case <-ctx.Done():
			t.Stop()
			return
		case <-t.C:
		}
		err := d.refresh(ctx)
		errs.set(err)
		if err != nil {
			fails++
		} else {
			fails = 0
		}
	}
}

type errBox struct {
	mu  sync.Mutex
	err error
}

func (e *errBox) set(err error) { e.mu.Lock(); e.err = err; e.mu.Unlock() }
func (e *errBox) get() error    { e.mu.Lock(); defer e.mu.Unlock(); return e.err }

func (d *dashSession) isLive() bool {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.live
}

func (d *dashSession) edgeMoved() time.Time {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.edgeAt
}

func (d *dashSession) stats() map[string]any {
	slow, _ := d.lat.p95()
	p50, _ := d.lat.pct(50)
	d.mu.Lock()
	inflight := 0
	for _, e := range d.cache {
		select {
		case <-e.done:
		default:
			inflight++
		}
	}
	d.mu.Unlock()
	return map[string]any{"retried": d.st.retried.Load(), "hedged": d.st.hedged.Load(), "skipped": d.st.skipped.Load(), "held": d.st.held.Load(), "filled": d.st.filled.Load(),
		"silence_ms": d.st.silenceMs.Load(), "periods": d.st.periods.Load(), "evicted": d.st.evicted.Load(),
		"rebuffered": d.st.rebuffered.Load(), "renewed": d.st.renewed.Load(),
		"cache_mb": d.cacheBytes.Load() >> 20, "p95_ms": slow.Milliseconds(), "p50_ms": p50.Milliseconds(),
		"seg_ok": d.st.segOK.Load(), "seg_failed": d.st.segFailed.Load(), "bytes_in": d.st.bytesIn.Load(), "inflight": int64(inflight)}
}

// ---- downloads ----

const (
	segIdle  = 8 * time.Second // no answer / no byte for that long: the connection is stuck
	aheadMax = 90              // lead segments downloaded ahead at most (the gap to the live edge)
)

var segSlots = make(chan struct{}, 384) // media downloads in flight on the whole server

var errCut = errors.New("segment cut short")

// errConnStuck: a request its own quiet timer cut (nothing for segIdle): a stuck connection, asked again on a fresh one
// (OkHttp, ExoPlayer's HTTP stack: a read timeout is a load error and the HTTP/2 connection is not reused)
var errConnStuck = errors.New("no byte for 8 s (connection stuck)")

func stuckErr(parent context.Context, stuck *atomic.Bool, err error) error {
	if stuck.Load() && parent.Err() == nil {
		return errConnStuck
	}
	return shortErr(err)
}

// segTimes: how long a segment may take in all (asked again meanwhile), and when a second request starts
func segTimes(dur float64) (budget, slow time.Duration) {
	if dur <= 0 {
		dur = 4
	}
	sec := func(f float64) time.Duration { return time.Duration(f * float64(time.Second)) }
	return sec(math.Min(math.Max(4*dur, 8), 20)), sec(math.Min(math.Max(0.75*dur, 1.5), 4))
}

// load: one file of the source, downloaded once (the TS pull, the read-ahead and the HLS viewers share it)
func (d *dashSession) load(ctx context.Context, u, rng string, rep *dashRep, budget, slow time.Duration) ([]byte, error) {
	e, err := d.entry(ctx, u, rng, rep, budget, slow)
	if err != nil {
		return nil, err
	}
	return e.data, nil
}

// entry: the downloaded segment (shared; its data is read-only for the caller)
func (d *dashSession) entry(ctx context.Context, u, rng string, rep *dashRep, budget, slow time.Duration) (*segEntry, error) {
	e := d.start(u, rng, rep, budget, slow, 0)
	select {
	case <-e.done:
	default:
		if err := e.dead(); err != nil {
			return nil, err
		}
	}
	select {
	case <-e.done:
		d.mu.Lock()
		e.used = time.Now()
		d.mu.Unlock()
		if e.err != nil {
			return nil, e.err
		}
		return e, nil
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

// playIn: how long before it plays (0: a player waits for it now)
// rep: the quality of a video segment (its download measures the bandwidth), set before the download starts
func (d *dashSession) start(u, rng string, rep *dashRep, budget, slow, playIn time.Duration) *segEntry {
	k := srcKey(u) + "#" + rng
	video := rep != nil && rep.kind == "video"
	d.mu.Lock()
	defer d.mu.Unlock()
	if e, ok := d.cache[k]; ok {
		if video && e.rep.Load() == nil {
			e.rep.Store(rep)
		}
		if playIn <= 0 {
			e.wake()
		}
		if p := e.src.Load(); p == nil || *p != u {
			e.src.Store(&u)
		}
		if playIn > 0 && !e.used.IsZero() {
			// played, and listed again further on (an ad server serves the same ad file in each break): it plays again
			// then, so the sweep keeps it for that time instead of letting it go 15 s after the first time
			now := time.Now()
			e.used, e.again = time.Time{}, now
			e.need.Store(now.Add(playIn).UnixNano())
		}
		return e
	}
	e := &segEntry{done: make(chan struct{}), at: time.Now(), urgent: make(chan struct{}), rushC: make(chan struct{})}
	e.src.Store(&u)
	if video {
		e.rep.Store(rep)
	}
	delete(d.failed, k)
	e.need.Store(e.at.Add(playIn).UnixNano())
	if playIn <= 0 {
		e.wake()
	}
	d.sweepLocked(e.at)
	d.cache[k] = e
	ectx, stop := context.WithCancel(d.ctx)
	e.stop = stop
	go func() {
		data, err := d.download(ectx, u, rng, time.Now().Add(budget), slow, e)
		stop()
		e.data, e.err = data, err
		dropped := err != nil && e.dropped.Load()
		if err == nil {
			d.st.segOK.Add(1)
			d.st.bytesIn.Add(int64(len(data)))
			d.srcRefused.clear()
		} else if d.ctx.Err() == nil && !dropped {
			d.st.segFailed.Add(1)
			d.srcRefused.note(err)
		}
		if dropped {
			d.mu.Lock()
			if d.cache[k] == e {
				delete(d.cache, k) // let go by adaptive quality: no failure, asked again if wanted
			}
			d.mu.Unlock()
		} else if err != nil {
			d.mu.Lock()
			if d.cache[k] == e {
				delete(d.cache, k)
				if d.failed == nil {
					d.failed = map[string]time.Time{}
				}
				d.failed[k] = time.Now() // shown as missing by the buffer health until asked again
				if r := e.rep.Load(); r != nil && d.ctx.Err() == nil {
					d.vfailLocked(r)
				}
			}
			d.mu.Unlock()
		}
		close(e.done)
		select {
		case d.segDone <- struct{}{}: // a place freed: the read-ahead may take the next one (topUp)
		default:
		}
	}()
	return e
}

// segCacheMax: RAM of one channel's segments at most (192 MB per 30 s of read-ahead: a 4K channel fits)
func segCacheMax() int64 { return max(192<<20, int64(192<<20)*int64(aheadWin())/int64(readAhead)) }

// sweepLocked (d.mu held): a played segment goes after usedKeep, any segment after the read-ahead + 45 s (what was downloaded
// ahead stays until played); past segCacheMax the played ones go first (oldest first), then the ones that play last.
// A segment still downloading holds no data: not counted, removed only by time (its download ends with its deadline)
func (d *dashSession) sweepLocked(now time.Time) {
	keep := max(readAhead, aheadWin()) + 45*time.Second
	played := d.keepPlayed(now)
	d.sweepRendLocked(now, played)
	type held struct {
		k string
		e *segEntry
		n int64
	}
	var done []held
	var total int64
	ahead := time.Duration(d.capMs.Load()) * time.Millisecond
	for k, at := range d.failed {
		if now.Sub(at) > time.Minute {
			delete(d.failed, k)
		}
	}
	for k, v := range d.cache {
		born := v.at
		if v.again.After(born) {
			born = v.again
		}
		if !v.used.IsZero() && now.Sub(v.used) > played && !v.needAt().After(now) || now.Sub(born) > max(keep, played) {
			delete(d.cache, k)
			continue
		}
		select {
		case <-v.done:
			// read-ahead cut by the memory manager: what plays beyond the new window goes, downloaded again in time
			if ahead > 0 && v.used.IsZero() && v.err == nil && v.needAt().After(now.Add(ahead+4*time.Second)) {
				delete(d.cache, k)
				continue
			}
			done = append(done, held{k, v, int64(len(v.data))})
			total += int64(len(v.data))
		default:
		}
	}
	if total > segCacheMax() {
		slices.SortFunc(done, func(a, b held) int {
			if ap, bp := !a.e.used.IsZero(), !b.e.used.IsZero(); ap != bp {
				if ap {
					return -1
				}
				return 1
			} else if ap {
				return a.e.used.Compare(b.e.used)
			}
			return b.e.needAt().Compare(a.e.needAt())
		})
		for _, x := range done {
			if total <= segCacheMax()*4/5 {
				break
			}
			delete(d.cache, x.k)
			total -= x.n
			d.st.evicted.Add(1)
		}
	}
	d.cacheBytes.Store(total)
}

// sweeper: the cache is cleaned every 5 s even when nothing new is downloaded, and emptied when the channel stops
func (d *dashSession) sweeper(ctx context.Context) {
	t := time.NewTicker(5 * time.Second)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			d.mu.Lock()
			d.parting = d.keptLocked() // the next connection to the source goes on with them (goodSegs)
			clear(d.cache)
			clear(d.rend)
			d.cacheBytes.Store(0)
			d.rendN.Store(0)
			d.mu.Unlock()
			return
		case now := <-t.C:
			d.mu.Lock()
			d.sweepLocked(now)
			d.mu.Unlock()
		}
	}
}

// latRing: the last latN download times of a channel; its 95th percentile is the channel's own "slow" (Tail at Scale)
const (
	latN      = 64
	latMin    = 20                     // samples before it is trusted (the fixed threshold until then)
	slowFloor = 500 * time.Millisecond // never sooner: a hiccup on a fast source is not worth a duplicate
)

type latRing struct {
	mu sync.Mutex
	v  [latN]time.Duration
	n  int
}

func (l *latRing) add(t time.Duration) {
	l.mu.Lock()
	l.v[l.n%latN] = t
	l.n++
	l.mu.Unlock()
}

func (l *latRing) p95() (time.Duration, bool) { return l.pct(95) }

// pct: the p-th percentile of the recent download times (false until latMin samples)
func (l *latRing) pct(p int) (time.Duration, bool) {
	l.mu.Lock()
	k := min(l.n, latN)
	s := append([]time.Duration(nil), l.v[:k]...)
	l.mu.Unlock()
	if k < latMin {
		return 0, false
	}
	slices.Sort(s)
	return s[max((k*p+99)/100-1, 0)], true
}

// slowFor: the channel's usual 95th percentile, between slowFloor and the fixed threshold (0.75 x the segment, which
// stays the latest a duplicate can leave and still be in time)
func (d *dashSession) slowFor(fixed time.Duration) time.Duration {
	p, ok := d.lat.p95()
	if !ok {
		return fixed
	}
	return min(max(p, slowFloor), fixed)
}

// warm starts the download of a piece (and of its init segment) without waiting for it
func (d *dashSession) warm(p piece, budget, playIn time.Duration) {
	d.mu.Lock()
	_, ok := d.inits[p.rep.initKey()]
	d.mu.Unlock()
	if !ok {
		go func() {
			if _, err := d.initTracks(d.ctx, p.rep); err != nil && d.ctx.Err() == nil && !p.fill {
				d.markRefused(p.rep) // an ad break the ad server refuses: the programme under it is downloaded ahead instead
			}
		}()
	}
	_, slow := segTimes(float64(p.seg.d) / float64(max(p.rep.ts, 1)))
	d.start(p.rep.segURL(p.seg), p.seg.rng, p.rep, budget, slow, playIn)
}

func dashDelay() int { return max(cfg().DashDelay, 2) }

// errQueuedLate: a download whose deadline passed while it waited for a place is dropped (the segment is stale)
var errQueuedLate = fmt.Errorf("queued past its deadline: %w", context.DeadlineExceeded)

// download asks again until `by`: network trouble always, a refused / missing segment once the channel played
// (the CDN edge often publishes a segment after the manifest lists it; XUI asks 55 s)
func (d *dashSession) download(ctx context.Context, u, rng string, by time.Time, slow time.Duration, e *segEntry) ([]byte, error) {
	late := time.NewTimer(time.Until(by))
	defer late.Stop()
	// first try in order, a few at a time per channel, so the next segment to play is not stuck behind the
	// read-ahead; a segment asked again does not hold that place while it waits (or it could block the channel)
	slots, urgent := d.slots, false
	select {
	case d.slots <- struct{}{}:
	case <-e.urgent: // a player waits for it
		urgent = true
	case <-e.rushC: // the buffer runs low (health manager)
		urgent = true
	case <-ctx.Done():
		return nil, ctx.Err()
	case <-late.C:
		return nil, errQueuedLate
	}
	if urgent { // the 2 reserved places as well: the next segment to play is never stuck behind the read-ahead
		lane := d.uslots
		select {
		case d.slots <- struct{}{}:
		case lane <- struct{}{}:
			slots = lane
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-late.C:
			return nil, errQueuedLate
		}
	}
	held := true
	defer func() {
		if held {
			<-slots
		}
	}()
	var lastPath string
	var lastErr error
	netFail := false
	for try := 0; ; try++ {
		// one place of the server per attempt: a segment waiting before its next try does not hold one
		select {
		case segSlots <- struct{}{}:
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-late.C:
			return nil, errQueuedLate
		}
		// asked again after a network failure: by another proxy of the group when there is one (dash.js / Shaka base URL failover)
		primary := d.primaryPath()
		if try > 0 && (netFail && cfg().ProxySwitch || proxyDown(lastErr)) {
			if p, ok := bestPath(d.pathsOf(), lastPath); ok {
				primary = p
			}
		}
		lastPath = primary
		if p := e.src.Load(); p != nil {
			u = *p
		}
		b, err := d.hedgedVia(ctx, primary, u, rng, max(time.Until(by), 3*time.Second), slow, e)
		<-segSlots
		if held {
			held = false
			<-slots
		}
		if err == nil {
			return b, nil
		}
		e.fail(err)
		if r := e.rep.Load(); r != nil && httpCode(err) != 0 {
			// a quality its server refuses is set aside by adaptive quality at once, not after all the retries
			// (Shaka disables a stream on an HTTP error for a while)
			d.mu.Lock()
			d.vfailLocked(r)
			d.mu.Unlock()
		}
		if !errors.Is(err, context.Canceled) { // let go (a duplicate won, the channel stops): not the source failing
			d.st.reqFailed.Add(1)
			d.st.lastFail.Store(&reqFail{primary, err.Error()})
		}
		lastErr, netFail = err, httpCode(err) == 0
		if !d.again(err) {
			return nil, err
		}
		left := time.Until(by)
		wait := backoffJitter(min(try, 3)+1, err) // Shaka: 1 s x 2, fuzz 0.5
		// network trouble while a player waits for it: asked again about every second, like a rebuffering player, and
		// at once when a player starts waiting (not at the end of a long backoff: the picture stays frozen meanwhile)
		var wake <-chan struct{}
		if netFail {
			select {
			case <-e.urgent:
				wait = min(wait, backoffJitter(1, err))
			default:
				wake = e.urgent
			}
		}
		if ctx.Err() != nil || left < wait+500*time.Millisecond {
			return nil, err
		}
		d.st.retried.Add(1)
		t := time.NewTimer(wait)
		select {
		case <-ctx.Done():
		case <-t.C:
		case <-wake:
		}
		t.Stop()
	}
}

// vfailLocked (d.mu held): a video quality failed now (failedLately)
func (d *dashSession) vfailLocked(r *dashRep) {
	if d.vfail == nil {
		d.vfail = map[string]time.Time{}
	}
	d.vfail[r.key] = time.Now()
}

func (d *dashSession) again(err error) bool {
	if errors.Is(err, errNoKey) {
		return false
	}
	if transient(err) {
		return true
	}
	switch httpCode(err) {
	case 403, 404, 410, 412:
		return d.played.Load()
	}
	return false
}

// hedged: when the answer risks coming too late (it plays soon and the download in progress will not make it, or nothing
// comes), the same request goes out once more on another connection; the first complete answer wins, the other is cancelled.
// It can never pile up: one duplicate at a time per channel, at most half the channel's bytes (+ a small burst), hedgeMax
// on the server, never queued (no place: no duplicate). ClearKey channels: Settings > dash_hedge_clearkey (on by default)
func (d *dashSession) hedged(ctx context.Context, u, rng string, limit, slow time.Duration, e *segEntry) ([]byte, error) {
	return d.hedgedVia(ctx, d.primaryPath(), u, rng, limit, slow, e)
}

func (d *dashSession) hedgedVia(ctx context.Context, primary, u, rng string, limit, slow time.Duration, e *segEntry) ([]byte, error) {
	ctx, cancel := context.WithTimeout(ctx, limit)
	defer cancel()
	t0 := time.Now()
	var bw *bwEst
	var seen, in *atomic.Int64
	if e != nil {
		seen, in = &e.got, d.srcIn
		if e.rep.Load() != nil {
			bw = &d.bw
		}
	}
	if !d.keys.empty() && !cfg().hedgeClearKey() {
		b, err := d.via(primary, func() ([]byte, error) {
			return d.fetch(ctx, chanClient(primary, d.c.ID), u, rng, &fetchProgress{bw: bw, seen: seen, in: in})
		})
		d.pathResult(primary, err, time.Since(t0))
		d.unstick(primary, err)
		return b, err
	}
	type res struct {
		b     []byte
		err   error
		hedge bool
	}
	ch := make(chan res, 2)
	pr := &fetchProgress{bw: bw, seen: seen, in: in}
	go func() {
		b, err := d.via(primary, func() ([]byte, error) { return d.fetch(ctx, chanClient(primary, d.c.ID), u, rng, pr) })
		ch <- res{b, err, false}
	}()
	var hp string
	var ht0 time.Time
	slow = d.slowFor(slow)
	timer := time.NewTimer(time.Until(e.hedgeAt(t0, slow)))
	defer timer.Stop()
	var wake <-chan struct{}
	if e != nil {
		wake = e.urgent
	}
	running, second := 1, false
	var first error
	for {
		select {
		case r := <-ch:
			running--
			p, took := primary, time.Since(t0)
			if r.hedge {
				p, took = hp, time.Since(ht0)
			}
			if r.err == nil {
				d.pathResult(p, nil, took)
				if r.hedge && hp != primary {
					d.pathResult(primary, errLate, 0) // its own proxy was beaten by another one
				}
				d.hedgeEarn(len(r.b))
				d.lat.add(time.Since(t0))
				return r.b, nil
			}
			d.pathResult(p, r.err, 0)
			if !r.hedge {
				d.unstick(primary, r.err)
			}
			if first == nil {
				first = r.err
			}
			if running == 0 {
				return nil, first
			}
		case <-wake: // downloaded ahead, now a player waits for it
			wake = nil
			if !second {
				timer.Reset(max(slow-time.Since(t0), 0))
			}
		case <-timer.C:
			if second {
				continue
			}
			est := pr.total.Load()
			if est <= 0 {
				est = 1 << 20
			}
			if !pr.late(t0, e.needAt(), slow) || !d.takeHedge(est) {
				timer.Reset(hedgeRecheck)
				continue
			}
			second = true
			running++
			d.st.hedged.Add(1)
			hp, ht0 = d.hedgePath(primary), time.Now()
			go func() {
				defer d.hedgeDone()
				b, err := d.via(hp, func() ([]byte, error) {
					return d.fetch(ctx, hedgeClient(hp), u, rng, &fetchProgress{bw: bw, seen: seen, in: in})
				})
				ch <- res{b, err, true}
			}()
		}
	}
}

// unstick: a stuck connection of the channel (errConnStuck) is not asked again: the next requests take a fresh one
// while the old one finishes (OkHttp's degraded HTTP/2 connection); renewTunnel paces it per channel and path. Not
// when other bytes came to the channel within the last 4 s: the connection works, a busy link starved this request
func (d *dashSession) unstick(path string, err error) {
	if !errors.Is(err, errConnStuck) {
		return
	}
	if d.srcIn != nil && time.Since(time.UnixMilli(d.srcIn.Load())) < segIdle/2 {
		return
	}
	if renewTunnel(path, d.c.ID) {
		d.st.renewed.Add(1)
		streamEvent(d.c.ID, "info", "no byte for 8 s on the connection to the source: the next requests take a fresh one")
	}
}

// fetchProgress: the first request of a segment as it comes (to tell a slow but timely download from a late one)
type fetchProgress struct {
	got, total, last atomic.Int64  // bytes received, Content-Length (-1: not given), when the last byte came
	bw               *bwEst        // a video download: its bytes feed the channel's bandwidth as they come
	seen             *atomic.Int64 // the segment's bytes received so far, all its requests together
	in               *atomic.Int64 // a media segment: when its bytes come (Hub.inAt)
	first            func()        // its first byte came (set by fetch when bw is)
}

// late: nothing came yet, nothing for `slow` (1 s at least), or at its pace it still needs more than `slow` and ends after
// the segment must play (+ slow of margin); a download about to end is never asked twice
func (p *fetchProgress) late(t0, need time.Time, slow time.Duration) bool {
	now := time.Now()
	got, total := p.got.Load(), p.total.Load()
	if got == 0 || now.Sub(time.Unix(0, p.last.Load())) > max(slow, time.Second) {
		return true
	}
	if total <= 0 {
		return false
	}
	left := time.Duration(float64(now.Sub(t0)) * float64(total-got) / float64(got))
	return left > slow && now.Add(left).After(need.Add(slow))
}

const (
	hedgeRatio   = 2       // duplicates may use 1/hedgeRatio of the bytes the channel downloads (half)
	hedgeBurst   = 8 << 20 // what a channel may save up for duplicates (about 2 segments of 1080p)
	hedgeStart   = 4 << 20 // a channel starting may duplicate one segment at once
	hedgeMax     = 64      // duplicates in flight on the whole server
	hedgeRecheck = time.Second
)

var hedgeSlots = make(chan struct{}, hedgeMax)

func (d *dashSession) hedgeEarn(n int) {
	d.hedgeMu.Lock()
	d.hedgeBytes = min(d.hedgeBytes+int64(n)/hedgeRatio, hedgeBurst)
	d.hedgeMu.Unlock()
}

// takeHedge: a duplicate of about est bytes, if the channel has none in flight, has saved enough and the server has a place
func (d *dashSession) takeHedge(est int64) bool {
	if !d.hedging.CompareAndSwap(false, true) {
		return false
	}
	d.hedgeMu.Lock()
	ok := d.hedgeBytes >= est
	if ok {
		d.hedgeBytes -= est
	}
	d.hedgeMu.Unlock()
	if ok {
		select {
		case hedgeSlots <- struct{}{}:
			return true
		default:
			d.hedgeMu.Lock()
			d.hedgeBytes += est
			d.hedgeMu.Unlock()
		}
	}
	d.hedging.Store(false)
	return false
}

func (d *dashSession) hedgeDone() {
	<-hedgeSlots
	d.hedging.Store(false)
}

func (d *dashSession) fetch(ctx context.Context, cl *http.Client, u, rng string, pr *fetchProgress) ([]byte, error) {
	req, err := newUpstreamReq("GET", u, &d.c)
	if err != nil {
		return nil, err
	}
	if pr != nil && pr.bw != nil {
		// the bandwidth: what the video requests bring in together while bytes come; the wait for the first byte apart
		pr.bw.begin()
		var flowed atomic.Bool
		pr.first = func() {
			if flowed.CompareAndSwap(false, true) {
				pr.bw.first()
			}
		}
		defer func() { pr.bw.end(flowed.Load()) }()
	}
	if rng != "" {
		req.Header.Set("Range", "bytes="+rng)
	}
	parent := ctx
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	var stuck atomic.Bool
	quiet := time.AfterFunc(segIdle, func() { stuck.Store(true); cancel() })
	defer quiet.Stop()
	resp, err := cl.Do(req.WithContext(ctx))
	if err != nil {
		return nil, stuckErr(parent, &stuck, err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 && resp.StatusCode != 206 {
		return nil, newStatusErr(resp)
	}
	if pr != nil {
		pr.total.Store(resp.ContentLength)
	}
	b, err := readQuiet(resp, 64<<20, quiet, pr)
	if err != nil {
		return nil, stuckErr(parent, &stuck, err)
	}
	if !isoComplete(b) {
		return nil, errCut
	}
	return b, nil
}

// readQuiet reads the body; every byte received gives the connection segIdle more
func readQuiet(resp *http.Response, limit int64, quiet *time.Timer, pr *fetchProgress) ([]byte, error) {
	n := resp.ContentLength
	buf := make([]byte, 0, max(min(n, limit), 64<<10))
	for {
		if n >= 0 && int64(len(buf)) >= n {
			break
		}
		if len(buf) == cap(buf) {
			buf = slices.Grow(buf, max(len(buf), 64<<10))
		}
		k, err := resp.Body.Read(buf[len(buf):cap(buf)])
		buf = buf[:len(buf)+k]
		if k > 0 {
			quiet.Reset(segIdle)
			if pr != nil {
				pr.got.Store(int64(len(buf)))
				pr.last.Store(time.Now().UnixNano())
				if pr.seen != nil {
					pr.seen.Add(int64(k))
				}
				if pr.in != nil {
					pr.in.Store(time.Now().UnixMilli())
				}
				if pr.bw != nil {
					pr.first()
					pr.bw.add(k)
				}
			}
		}
		if int64(len(buf)) > limit {
			return nil, errors.New("segment too large")
		}
		if err == io.EOF {
			break
		}
		if err != nil {
			return nil, err
		}
	}
	if n >= 0 && int64(len(buf)) != n {
		return nil, errCut
	}
	return buf, nil
}

// isoComplete: an MP4 answer whose boxes add up exactly; a cut one is asked again (other formats are not checked)
func isoComplete(b []byte) bool {
	if len(b) < 8 {
		return len(b) > 0 && !isoStart(b)
	}
	if !isoStart(b) {
		return true
	}
	for pos := 0; pos < len(b); {
		if len(b)-pos < 8 {
			return false
		}
		size := int(u32(b, pos))
		switch size {
		case 0:
			return true
		case 1:
			if len(b)-pos < 16 {
				return false
			}
			s64 := u64(b, pos+8)
			if s64 < 16 || s64 > uint64(len(b)-pos) {
				return false
			}
			size = int(s64)
		}
		if size < 8 || size > len(b)-pos {
			return false
		}
		pos += size
	}
	return true
}

func isoStart(b []byte) bool {
	if len(b) < 8 {
		return false
	}
	switch string(b[4:8]) {
	case "ftyp", "styp", "moof", "sidx", "emsg", "prft", "moov", "free", "mdat", "uuid", "skip":
		return true
	}
	return false
}

func u64(b []byte, i int) uint64 { return uint64(u32(b, i))<<32 | uint64(u32(b, i+4)) }

var (
	hedgeMu  sync.Mutex
	hedgeCls = map[string]*http.Client{}
)

// hedgeClient: HTTP/1.1 on its own connections, so a stuck HTTP/2 connection cannot hold the second request too
func hedgeClient(proxy string) *http.Client {
	if strings.HasPrefix(proxy, linkProxy) {
		return client(proxy)
	}
	hedgeMu.Lock()
	defer hedgeMu.Unlock()
	if c, ok := hedgeCls[proxy]; ok {
		return c
	}
	tr := &http.Transport{
		DialContext:           (&net.Dialer{Timeout: 10 * time.Second, KeepAlive: 15 * time.Second, Control: guardDial}).DialContext,
		TLSNextProto:          map[string]func(string, *tls.Conn) http.RoundTripper{},
		MaxIdleConnsPerHost:   4,
		MaxConnsPerHost:       8, // never more connections than that to one source through one proxy
		IdleConnTimeout:       60 * time.Second,
		ResponseHeaderTimeout: 20 * time.Second,
		TLSHandshakeTimeout:   10 * time.Second,
		DisableCompression:    true,
	}
	if proxy != "" {
		if u, err := url.Parse(proxy); err == nil {
			tr.Proxy = http.ProxyURL(u)
		}
	}
	c := &http.Client{Transport: tr}
	hedgeCls[proxy] = c
	return c
}

// ---- silence for a missing audio piece (AAC-LC frames, as hls.js does) ----

func silentAAC(asc []byte) (frame []byte, rate int) {
	if len(asc) < 2 {
		return nil, 0
	}
	aot, fi, ch := int(asc[0]>>3), int(asc[0]&7)<<1|int(asc[1]>>7), int(asc[1]>>3)&15
	if aot != 2 && aot != 5 && aot != 29 || fi >= len(aacRates) {
		return nil, 0
	}
	switch ch {
	case 1:
		frame = []byte{0x00, 0xc8, 0x00, 0x80, 0x23, 0x80}
	case 2:
		frame = []byte{0x21, 0x00, 0x49, 0x90, 0x02, 0x19, 0x00, 0x23, 0x80}
	case 3:
		frame = []byte{0x00, 0xc8, 0x00, 0x80, 0x20, 0x84, 0x01, 0x26, 0x40, 0x08, 0x64, 0x00, 0x8e}
	case 4:
		frame = []byte{0x00, 0xc8, 0x00, 0x80, 0x20, 0x84, 0x01, 0x26, 0x40, 0x08, 0x64, 0x00, 0x80, 0x2c, 0x80, 0x08, 0x02, 0x38}
	case 5:
		frame = []byte{0x00, 0xc8, 0x00, 0x80, 0x20, 0x84, 0x01, 0x26, 0x40, 0x08, 0x64, 0x00, 0x82, 0x30, 0x04, 0x99, 0x00, 0x21, 0x90, 0x02, 0x38}
	case 6:
		frame = []byte{0x00, 0xc8, 0x00, 0x80, 0x20, 0x84, 0x01, 0x26, 0x40, 0x08, 0x64, 0x00, 0x82, 0x30, 0x04, 0x99, 0x00, 0x21, 0x90, 0x02, 0x00, 0xb2, 0x00, 0x20, 0x08, 0xe0}
	default:
		return nil, 0
	}
	return frame, aacRates[fi]
}

// silence: AAC frames covering [from, to) of the output timeline
func silence(st *tsStream, from, to int64) ([]muxSample, int64) {
	frame, rate := silentAAC(st.tr.asc)
	if frame == nil || st.tr.codec != "aac" {
		return nil, from
	}
	data := append(adtsHeader(st.tr.asc, len(frame)), frame...)
	var out []muxSample
	t := from
	for k := int64(1); ; k++ {
		next := from + k*1024*90000/int64(rate)
		if next > to+(next-t)/2 {
			break
		}
		out = append(out, muxSample{st: st, pts: t, dts: t, data: data, key: true})
		t = next
	}
	return out, t
}

// ---- TS output of the hub ----

// dashOut: the TS output of a DASH channel, kept by the hub across reconnects so viewers get one continuous
// stream (same continuity counters, timestamps that never go back)
type dashOut struct {
	src      string
	mux      *tsMuxer
	sig      string        // codecs of the muxed streams
	pos      int64         // source time (90 kHz) reached by the lead track
	apos     []int64       // source time reached per audio slot
	off      int64         // output time = source time + off
	outEnd   int64         // output time reached by the lead track
	aEnd     []int64       // output time reached per audio slot
	held     [][]muxSample // audio past the lead piece end: sent with the next piece (tight A/V interleave)
	lastV    int64         // last video DTS written
	paceWall time.Time     // pacing: output time paceOut goes out at paceWall (real speed after the prebuffer)
	paceOut  int64
	lastKey  []byte // last key frame sent (Annex B, parameter sets in): the frozen picture of a held ad break
	vSeg     string // segment (URL # range) of the last video piece
	started  bool
	streams  []*tsStream // per slot, as the last connection set them up (the held picture of a reconnect)
	video    bool        // the lead track is video (else the audio of a radio)
	realAt   time.Time   // the programme last went out
}

const unset = math.MinInt64

type dashPull struct {
	h                  *Hub
	ds                 *dashSession
	lat                latProfile // delay, prebuffer, read-ahead of this pull (latency.go)
	src                string
	slots              []slot // [0] leads: the video (or the audio of a radio)
	o                  *dashOut
	streams            []*tsStream // per slot, nil when not carried
	onData             func()
	first              bool
	placedOne          bool // a piece of this connection placed on the output already
	resumed            bool // the channel's output was playing when this connection opened (a reconnect)
	dry                bool // the piece being fetched was late before it was asked for: the viewers ran dry
	refused            int
	lastOK             time.Time
	skipLog            time.Time
	holdSince, holdLog time.Time // ad break held (frozen picture + silence) since
	fillLog, lateOK    time.Time
	rebufLog           time.Time
	period             float64 // start of the period playing (counts programme / ad switches)
	inPeriod           bool
	errs               errBox
	deadline           time.Time // the lead piece being sent is given up past this (its audio too)
	// buffer health (health.go): end of the media ready ahead, read-ahead paused while the buffer is full
	readyEnd int64
	pause    bool
	// adaptive quality (abr.go): last change, "one quality" told
	abrAt   time.Time
	abrOne  bool
	abrFell bool // the last change went down
	// a ready buffer falling faster than it plays (health.go fellWhy): what this pull saw at its last measure
	observed               bool
	obsSw                  int64
	obsGen                 int
	obsPos                 int64
	obsRefusals, obsRefits int
	fellLog                time.Time
	// the lead piece being sent and the read-ahead window, for topUp (another goroutine); aheadMu: one ahead at a time
	curPos, curWin atomic.Int64
	aheadMu        sync.Mutex
}

// topUp: under half a buffer the read-ahead keeps its 2 downloads going, the next one asked as soon as one ends (a
// player asks its next segment when the last one came), not only when the output moves on
func (p *dashPull) topUp(ctx context.Context) {
	for {
		select {
		case <-ctx.Done():
			return
		case <-p.ds.segDone:
		}
		win := time.Duration(p.curWin.Load())
		lead := p.ds.line(p.slots[0])
		if win <= 0 || len(lead) == 0 {
			continue
		}
		if i := nextPiece(lead, p.curPos.Load()); i < len(lead) && p.underHalf(lead, i, win) {
			p.ahead(lead, i, win, math.MaxInt64)
		}
	}
}

// segCarry: how long the segments of a connection that ended wait for the next one to the same source
const segCarry = 2 * time.Minute

// at: where src redirected the manifest just now (a script source), asked first, src once it fails
func (h *Hub) pullDASH(ctx context.Context, src, at string, c *Content, onData func()) error {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	ds := newDashSession(src, *c)
	if at != src {
		ds.mpdAt = at
	}
	ds.ctx, ds.onKID, ds.srcRefused, ds.srcIn = ctx, h.noteKID, &h.refused, &h.inAt
	segs := h.dsegs
	h.dsegs = nil
	if h.dinitSrc == src {
		maps.Copy(ds.inits, h.dinits) // a reconnect: the inits already had are not asked again
		if time.Since(h.dsegAt) < segCarry {
			maps.Copy(ds.cache, segs) // and the segments downloaded ahead play from here, like a player's buffer
		}
		if c.Tracks.Adaptive {
			ds.resume(h.abrLast)
		}
	}
	defer func() {
		h.dinits, h.dinitSrc, h.abrLast = ds.goodInits(), src, ds.carry()
		h.dsegs, h.dsegAt = ds.goodSegs(), time.Now()
	}()
	ds.alts = func() []string {
		h.mu.Lock()
		defer h.mu.Unlock()
		return h.cfg.srcCfg(src).ProxyAlts // this source's backups (its own proxy setting, else the channel's)
	}
	go ds.sweeper(ctx)
	bridged := h.bridge(ctx) // a reconnect: the viewers keep the picture while the manifest is asked again
	defer bridged()
	if h.mpdMiss != "" {
		if alt, ok := bestPath(ds.pathsOf(), h.mpdMiss); ok {
			ds.pin = alt // the last reconnect got nothing by that proxy: this one goes by another of the group
		}
	}
	if err := ds.refresh(ctx); err != nil {
		if errors.Is(context.Cause(ctx), errStalled) {
			h.mpdMiss = ds.blameProxy()
		}
		return err
	}
	h.mpdMiss = ""
	h.dash.Store(ds)
	defer h.dash.CompareAndSwap(ds, nil)
	p := &dashPull{h: h, ds: ds, src: src, slots: ds.tsSlots(), onData: onData, first: true, lastOK: time.Now()}
	if o := h.dout; o != nil && o.started {
		ds.played.Store(true)    // a reconnect: the channel played, a late segment is worth asking again
		p.o, p.resumed = o, true // and the output goes on at its pace
	}
	if len(p.slots) == 0 {
		return errors.New("no playable video/audio in the manifest (H.264/H.265 + AAC/AC-3/E-AC-3/MP3)")
	}
	if ds.isLive() {
		go ds.keepFresh(ctx, &p.errs)
	}
	bridged() // the new connection takes the output over
	return p.run(ctx)
}

// bridge: while a DASH channel reconnects (a new connection to its source, its manifest asked again, the wait before
// the next attempt) its viewers keep the last picture and silence, as while it waits for a late segment: they are not
// cut and it stays online, at most the stall time since the programme last went out (a channel really down goes
// quiet). Runs while no pull writes; stop hands the output over
func (h *Hub) bridge(ctx context.Context) (stop func()) {
	o := h.dout
	stall := time.Duration(cfg().StallTimeout) * time.Second
	if lp := h.lat.Load(); lp != nil {
		stall = dryHold(stall, time.Duration(lp.Delay)*time.Second)
	}
	if o == nil || !o.started || o.paceWall.IsZero() || time.Since(o.realAt) >= stall {
		return func() {}
	}
	bctx, cancel := context.WithCancel(ctx)
	done := make(chan struct{})
	go func() {
		defer close(done)
		t := time.NewTicker(250 * time.Millisecond)
		defer t.Stop()
		for time.Since(o.realAt) < stall {
			select {
			case <-bctx.Done():
				return
			case <-t.C:
			}
			if time.Until(o.due(o.outEnd)) < time.Second { // what the viewers hold runs out: one second more of the picture
				o.still(h, o.streams)
			}
		}
	}()
	var once sync.Once
	return func() { once.Do(func() { cancel(); <-done }) }
}

// run: like XUI (ffmpeg -re on mpdproxy with a 60 s delay), the output goes to the viewers at real speed, a
// prebuffer ahead, while the gap up to the live edge downloads in the background: a slow or missing segment,
// a manifest or init hiccup shorter than the delay never reaches the viewers
func (p *dashPull) run(ctx context.Context) error {
	ds := p.ds
	stall := time.Duration(cfg().StallTimeout) * time.Second
	p.lat = latencyFor(p.h.id) // latency.go: the settings, a profile, or auto's level for this channel
	lp := p.lat
	p.h.lat.Store(&lp)
	delay := time.Duration(max(p.lat.Delay, 2)) * time.Second
	ds.delayS.Store(int32(delay / time.Second))
	go p.topUp(ctx)
	prebuf := min(max(time.Duration(p.lat.Prebuf)*time.Second, 2*time.Second), max(delay-2*time.Second, 2*time.Second))
	grace := min(max(prebuf/2, 3*time.Second), 8*time.Second)
	pos := int64(unset)
	for ctx.Err() == nil {
		lead := ds.line(p.slots[0])
		if pos == unset {
			pos = p.startPos(lead)
			if p.resumed && ds.resumeFrom(lead, nextPiece(lead, pos)) {
				lead = ds.line(p.slots[0])
			}
		}
		i := nextPiece(lead, pos)
		if i >= len(lead) {
			if !ds.isLive() {
				return errors.New("source ended")
			}
			if time.Since(ds.edgeMoved()) > stall+10*time.Second {
				if err := p.errs.get(); err != nil {
					return err
				}
				return errors.New("no new segments (stalled)")
			}
			ds.waitUpdate(ctx, time.Second)
			continue
		}
		pc := lead[i]
		win := p.window(delay)
		p.curPos.Store(pc.start)
		p.curWin.Store(int64(win))
		stopAt := int64(math.MaxInt64)
		if p.pause {
			stopAt = p.readyEnd // buffer full (health manager on): no new download until it goes down a segment
		}
		p.ahead(lead, i, win, stopAt)
		// the margin to live grew past maxBehind (outages): if the output runs dry, it goes on near live instead
		jump := int64(unset)
		if ds.isLive() && time.Duration(lead[len(lead)-1].end-pc.start)*time.Second/90000 > maxBehind(delay) {
			if to := p.livePos(lead); to > pc.start {
				jump = to
			}
		}
		t0 := time.Now()
		tr, ss, err := p.fetch(ctx, pc, delay, prebuf, grace, stall, jump != unset)
		if errors.Is(err, errBehind) {
			streamEvent(p.h.id, "warning", fmt.Sprintf("output ran dry %.0f s behind live (outages): it goes on %d s behind live",
				float64(lead[len(lead)-1].end-pc.start)/90000, int(delay/time.Second)))
			p.h.margin.ahead(moveJump, jump-pc.start)
			pos = jump
			continue
		}
		if ctx.Err() != nil {
			return nil // the pull ends (a reconnect): its downloads cancelled are not the buffer's health
		}
		// buffer health, measured as the piece leaves (the low point of the cycle): what is ready behind it
		st := p.observe(ds.line(p.slots[0]), pc, win, prebuf)
		p.steer(ds.line(p.slots[0]), pc, st, win)
		p.adapt(ds.line(p.slots[0]), pc, st, win)
		p.renew(st, pc)
		if err == nil && p.streams == nil {
			if err := p.setup(ctx, pc, tr); err != nil {
				return err
			}
		}
		if err != nil {
			if ctx.Err() != nil {
				return nil
			}
			if errors.Is(err, errSegLate) && !p.dry && !pc.fill && !adBreak(lead, i) && !ds.answeredNo(pc) {
				p.dry = true // like a player: a late piece is waited for (the viewers rebuffer), not given up
				continue
			}
			hold := p.holdAd(lead, i, err)
			if hold && !pc.fill && (ds.markRefused(pc.rep) || ds.filled(p.slots[0], pc.start)) {
				if time.Since(p.fillLog) > time.Minute {
					p.fillLog = time.Now()
					streamEvent(p.h.id, "warning", fmt.Sprintf("ad break refused (%s): the programme under it plays instead", shortErr(err)))
				}
				p.lateOK = time.Now().Add(grace) // the break used the wait: the programme gets a moment of its own
				continue                         // the same time again, from the programme
			}
			if hold {
				// an ad break the ad server refuses: like XUI, it goes by in real time as a frozen picture with
				// silence, so the viewers stay, the delay is kept and the programme follows at its time
				if p.holdSince.IsZero() {
					p.holdSince = time.Now()
				}
				if time.Since(p.holdLog) > time.Minute {
					p.holdLog = time.Now()
					streamEvent(p.h.id, "warning", fmt.Sprintf("ad break unavailable (%s): frozen picture and silence until the programme", shortErr(err)))
				}
				ds.st.held.Add(1)
				p.h.markHeld(pc.start, pc.end)
				p.place(pc)
				if o := p.o; !o.paceWall.IsZero() {
					sleepCtx(ctx, time.Until(o.due(pc.start+o.off))) // at its time, like any piece
					if ctx.Err() != nil {
						return nil
					}
				}
				batch := p.frozen(pc)
				for k := 1; k < len(p.slots); k++ {
					if p.streams[k] != nil {
						batch = p.audio(ctx, k, pc, batch)
					}
				}
				p.emit(pc, batch)
				pos = pc.end
				continue
			}
			e := p.failed(pc, err, dryHold(stall, delay), i >= len(lead)-3, adBreak(lead, i))
			if errors.Is(e, errJump) {
				pos = periodAfter(lead, i)
				p.h.margin.ahead(moveJump, pos-pc.start)
				continue
			}
			if e != nil {
				return e
			}
			if o := p.o; o != nil && !o.paceWall.IsZero() {
				// a hole goes by in real time: skipping faster would eat the margin to live
				sleepCtx(ctx, time.Until(t0.Add(time.Duration(pc.end-pc.start)*time.Second/90000)))
			}
			pos = pc.end
			continue
		}
		if pc.fill {
			at := pc.start
			if pc = p.realFill(pc, tr, ss); pc.end <= at {
				pos = lead[i].end // nothing of it inside the break
				continue
			}
		}
		if p.o.paceWall.IsZero() {
			p.place(pc)
			p.o.anchor(pc.start+p.o.off, prebuf)
		}
		if p.dry {
			// like a player after a rebuffer: on from here with a fresh prebuffer, once the prebuffer + resumeAhead are there
			p.dry = false
			ds.st.rebuffered.Add(1)
			p.regain(ctx, pc, min(delay, prebuf+resumeAhead))
			p.placed(pc)
			was := p.o.outAt(time.Now())
			p.o.anchor(pc.start+p.o.off, prebuf)
			p.h.margin.ahead(moveRebuffer, p.o.outAt(time.Now())-was)
		}
		if pc.rep.pstart != p.period || !p.inPeriod {
			if p.inPeriod {
				ds.st.periods.Add(1)
			}
			p.period, p.inPeriod = pc.rep.pstart, true
		}
		batch := p.video(pc, tr, ss)
		for k := 1; k < len(p.slots); k++ {
			if p.streams[k] != nil {
				batch = p.audio(ctx, k, pc, batch)
			}
		}
		p.holdSince = time.Time{}
		if pc.fill {
			ds.st.filled.Add(1)
		}
		p.emit(pc, batch)
		p.h.margin.watch(p.h.id, lead, pc)
		pos = pc.end
	}
	return nil
}

// emit: the piece's TS goes to the viewers
func (p *dashPull) emit(pc piece, batch []muxSample) {
	p.deadline = time.Time{}
	p.o.pos, p.o.src = pc.end, p.src
	t0 := time.Now()
	p.o.mux.write(batch)
	p.h.cpuIn.Add(int64(time.Since(t0)))
	if out := p.o.mux.take(); len(out) > 0 {
		p.h.feed(out)
		p.o.mux.recycle(out)
		p.h.dashPos.Store(pc.end)
		p.h.markPlays(p.o)
		p.lastOK = time.Now()
		p.o.realAt = p.lastOK
		p.ds.played.Store(true)
		if p.first {
			p.first = false
			p.onData()
		}
	}
}

// holdAd: piece i cannot be read and is an ad (a short period with one after it, or the newest period of a
// multi-period manifest refused with a server error), while the channel plays: held at most maxHold
func (p *dashPull) holdAd(l []piece, i int, err error) bool {
	if p.first || p.o == nil || p.streams == nil {
		return false
	}
	if !p.holdSince.IsZero() && time.Since(p.holdSince) > maxHold {
		return false
	}
	if adBreak(l, i) {
		return true // any refusal inside an ad break (its init or a segment, 401 / 403 / 5xx / timeout)
	}
	r := l[i].rep
	if !(errors.Is(err, errInit) || errors.Is(err, errDead) || hardErr(err)) || !math.IsInf(r.pend, 1) ||
		float64(l[i].start)/90000-r.pstart > 180 { // past 3 min it is not an ad: the source is failing
		return false
	}
	for j := i - 1; j >= 0; j-- {
		if l[j].rep.pstart != r.pstart {
			return true
		}
	}
	return false
}

const maxHold = 10 * time.Minute

// frozen: the last picture again, once a second over the piece (a held ad break): players keep showing it
// and their clock goes on
func (p *dashPull) frozen(pc piece) []muxSample {
	o := p.o
	start, end := pc.start+o.off, pc.end+o.off
	if p.slots[0].kind != "video" || o.lastKey == nil {
		o.outEnd = end
		return nil
	}
	var b []muxSample
	for t := start; t < end; t += 90000 {
		if o.lastV != unset && t <= o.lastV {
			continue
		}
		b = append(b, muxSample{st: p.streams[0], pts: t, dts: t, data: o.lastKey, key: true})
		o.lastV = t
	}
	o.outEnd = end
	return b
}

// fetch: the samples of the lead piece, then a wait until it is due; once the output is paced, a piece not
// there at its time (+ grace, taken from the viewers' prebuffer) is given up so the stream goes on. A piece late
// before it is even asked for (a stall, a reconnect: the viewers ran dry) is not given up for it: like a player
// rebuffering, it is waited for (the channel's buffer, the stall timeout at least: no restart of the channel, which
// would ask the manifest, init and keys again) and the output goes on from it (p.dry); past maxBehind (far: a jump is
// possible) errBehind
func (p *dashPull) fetch(ctx context.Context, pc piece, delay, prebuf, grace, stall time.Duration, far bool) (*mp4Track, []mp4Sample, error) {
	o := p.o
	p.deadline = time.Time{}
	if o == nil || o.paceWall.IsZero() {
		return p.ds.samples(ctx, pc.rep, pc.seg)
	}
	p.placed(pc)
	at := pc.start + o.off
	due := o.due(at)
	// the viewers hold prebuf ahead: a piece may come that much late (minus a margin) before it is given up
	deadline := due.Add(max(prebuf-time.Second, grace))
	if p.lateOK.After(deadline) {
		deadline = p.lateOK
	}
	if at >= o.paceOut && time.Now().After(deadline) {
		if far {
			return nil, nil, errBehind
		}
		p.dry = true
	}
	if at < o.paceOut || p.dry {
		// filling the prebuffer (nobody waits on it yet) or rebuffering: as long as the source takes, up to the stall
		// timeout (a rebuffer: the buffer's length, see dryHold); a rebuffer shows the last picture meanwhile (that
		// long at most: a channel really down goes quiet, so viewers and the panels relaying it see it)
		hold := stall
		if p.dry {
			hold = dryHold(stall, delay)
		}
		end := p.lastOK.Add(hold)
		for {
			by := time.Now().Add(time.Second)
			if end.Before(by) {
				by = end
			}
			sctx, cancel := context.WithDeadline(ctx, by)
			tr, ss, err := p.ds.samples(sctx, pc.rep, pc.seg)
			waited := sctx.Err() != nil
			cancel()
			if err == nil || ctx.Err() != nil || !time.Now().Before(end) || !waited && (httpCode(err) != 0 || hardErr(err)) {
				return tr, ss, err // there, or the source answers no: waiting does not help
			}
			if !waited {
				sleepCtx(ctx, time.Until(by)) // a download that gave up (network trouble): asked again, a second later
			}
			if p.dry && time.Since(o.realAt) < hold {
				p.still()
			}
		}
	}
	p.deadline = deadline
	sctx, cancel := context.WithDeadline(ctx, p.deadline)
	defer cancel()
	tr, ss, err := p.ds.samples(sctx, pc.rep, pc.seg)
	if err != nil {
		if ctx.Err() == nil && sctx.Err() != nil {
			err = fmt.Errorf("%w (%w)", errSegLate, err)
		}
		return nil, nil, err
	}
	sleepCtx(ctx, time.Until(due))
	return tr, ss, nil
}

var errSegLate = errors.New("segment late")

// dryHold: how long a DASH channel waits for its source on the last picture before it restarts: the buffer's length
// (its live delay), like a player rebuffering on its position, and the stall timeout at least
func dryHold(stall, delay time.Duration) time.Duration { return max(stall, delay) }

// errBehind: the output ran dry with the margin to live past maxBehind (a stuck position cannot hold the channel
// either: the margin grows past it while it waits)
var errBehind = errors.New("too far behind live")

// maxBehind: the margin to live a channel may reach through outages (it keeps where it stopped, like a player)
func maxBehind(delay time.Duration) time.Duration { return delay + max(delay, 30*time.Second) }

// regainMax: the longest a dry output holds to rebuild its margin to live
const regainMax = 30 * time.Second

// resumeAhead: the margin to live a dry output waits for beyond the viewers' prebuffer before it plays again: the picture
// comes back seconds after the source, not once the whole buffer (dash_buffer_s, up to regainMax) is published again
const resumeAhead = 8 * time.Second

// regain: the output ran dry with less margin to live than its target (a channel that came out of an outage at the
// live edge, where every hiccup reaches the viewers): like a player rebuffering, the picture holds (frozen, with
// silence: players keep the connection and their clock) until the source has published the margin again, at most
// regainMax; nothing of the programme is lost
func (p *dashPull) regain(ctx context.Context, pc piece, target time.Duration) {
	o, ds := p.o, p.ds
	behind := func() time.Duration {
		l := ds.line(p.slots[0])
		if len(l) == 0 {
			return target
		}
		return time.Duration(l[len(l)-1].end-pc.start) * time.Second / 90000
	}
	if !ds.isLive() || target-behind() < 2*time.Second || p.slots[0].kind == "video" && o.lastKey == nil {
		return
	}
	if time.Since(p.rebufLog) > time.Minute {
		p.rebufLog = time.Now()
		streamEvent(p.h.id, "warning", fmt.Sprintf("output ran dry %.0f s behind live: picture held until the source has %d s ahead again (nothing skipped)",
			behind().Seconds(), int(target/time.Second)))
	}
	for start := time.Now(); behind() < target && time.Since(start) < min(target, regainMax) && ctx.Err() == nil; {
		p.still()
		sleepCtx(ctx, time.Second)
	}
	p.lastOK = time.Now()
}

func (p *dashPull) still() {
	sts := p.streams
	if sts == nil {
		sts = p.o.streams
	}
	if len(sts) == len(p.slots) {
		p.o.still(p.h, sts)
	}
}

// markPlays: the output goes out a prebuffer ahead of real time: the viewers have picture until then
func (h *Hub) markPlays(o *dashOut) {
	if !o.paceWall.IsZero() {
		h.playsUntil.Store(o.due(o.outEnd).UnixMilli())
	}
}

// still: one second more of the last picture (and silence) at the end of the output: the viewers keep a picture,
// their clock and their connection while the output waits
func (o *dashOut) still(h *Hub, sts []*tsStream) {
	if o.mux == nil || len(o.aEnd) != len(sts) || len(o.held) != len(sts) {
		return
	}
	from, end := o.outEnd, o.outEnd+90000
	var batch []muxSample
	if o.video {
		if o.lastKey == nil || sts[0] == nil {
			return
		}
		if o.lastV == unset || from > o.lastV {
			batch = append(batch, muxSample{st: sts[0], pts: from, dts: from, data: o.lastKey, key: true})
			o.lastV = from
		}
	}
	o.outEnd = end
	for k, st := range sts {
		if st == nil || k == 0 && o.video {
			continue
		}
		batch = append(batch, o.held[k]...)
		o.held[k] = nil
		a := o.aEnd[k]
		if a == unset {
			a = from
		}
		if fill, t := silence(st, a, end); len(fill) > 0 {
			batch = append(batch, fill...)
			o.aEnd[k] = t
		}
	}
	o.mux.write(batch)
	if out := o.mux.take(); len(out) > 0 {
		h.feed(out)
		o.mux.recycle(out)
	}
	h.markPlays(o)
}

// renew: the buffer empties while downloads are in progress (the channel's connection to the source slows down:
// congestion, a proxy exit going bad): new requests take a fresh one while the old one finishes what it carries, so
// the buffer fills again without anything being cut. Not for an ad break the ad server refuses (held, or the programme under it)
func (p *dashPull) renew(st bhState, pc piece) {
	hl := p.h.health()
	if st < bhWarning || st == bhSourceDown || bhMode() == "off" || !p.ds.played.Load() || hl.tauX100.Load() >= 90 ||
		hl.inflight.Load() == 0 || pc.fill || !p.holdSince.IsZero() {
		return
	}
	if renewTunnel(p.ds.primaryPath(), p.ds.c.ID) {
		p.ds.st.renewed.Add(1)
		streamEvent(p.h.id, "warning", fmt.Sprintf("buffer emptying (%.1f s ready, filling at %.2fx): new tunnel to the source, the old one finishes its downloads",
			float64(hl.readyMs.Load())/1000, float64(hl.tauX100.Load())/100))
	}
}

// marginWatch: what moved the output ahead of real time (the margin to live it eats), kept on the hub across
// reconnects: holes in the source closed, rebuffers that restart with a fresh prebuffer, jumps (a refused start, an
// output past maxBehind), restarts at the live delay. A fall of the margin by one of them or in one step (not a source
// that stops publishing: that one falls with the clock) is told with what moved, once a minute at most
type marginWatch struct {
	edge, pos int64
	at, log   time.Time
	moves     [4]atomic.Int64 // 90 kHz, by moveNames
	told      [4]int64
}

var moveNames = [4]string{"holes", "rebuffers", "jumps", "restarts"}

const (
	moveHole = iota
	moveRebuffer
	moveJump
	moveRestart
)

// ahead: the output went d (90 kHz) further than real time
func (m *marginWatch) ahead(kind int, d int64) {
	if d > 0 {
		m.moves[kind].Add(d)
	}
}

func (m *marginWatch) stats() map[string]any {
	r := map[string]any{}
	for k, n := range moveNames {
		r[n] = math.Round(float64(m.moves[k].Load())/9000) / 10
	}
	return r
}

// watch: a piece went out (lead: the line it came from)
func (m *marginWatch) watch(id int64, lead []piece, pc piece) {
	edge := lead[len(lead)-1].end
	if !m.at.IsZero() {
		was, now, wall := m.edge-m.pos, edge-pc.start, time.Since(m.at).Seconds()
		step := float64(pc.start-m.pos)/90000 - wall // ahead of real time since the last piece
		var by []string
		moved := int64(0)
		for k, n := range moveNames {
			if d := m.moves[k].Load() - m.told[k]; d >= 90000 {
				by = append(by, fmt.Sprintf("%s %.0f s", n, float64(d)/90000))
				moved += d
			}
		}
		if was-now > 4*90000 && (step > 6 || moved >= 6*90000) && time.Since(m.log) > time.Minute {
			m.log = time.Now()
			why := "output " + fmt.Sprintf("%+.0f s", step) + " ahead of real time in one step"
			if len(by) > 0 {
				why = "output moved ahead by " + strings.Join(by, ", ")
			}
			streamEvent(id, "info", fmt.Sprintf("margin to live fell from %.0f s to %.0f s (%s; source edge %+.0f s in %.0f s)",
				float64(was)/90000, float64(now)/90000, why, float64(edge-m.edge)/90000, wall))
			for k := range m.told {
				m.told[k] = m.moves[k].Load()
			}
		}
	}
	m.edge, m.pos, m.at = edge, pc.start, time.Now()
}

// anchor: the output time `at` goes out prebuf ahead of real time from now on
func (o *dashOut) anchor(at int64, prebuf time.Duration) {
	o.paceWall, o.paceOut = time.Now(), at+int64(prebuf/time.Millisecond)*90
}

// outAt: the output time due at t
func (o *dashOut) outAt(t time.Time) int64 {
	return o.paceOut + int64(t.Sub(o.paceWall)/time.Millisecond)*90
}

func (o *dashOut) due(at int64) time.Time {
	return o.paceWall.Add(time.Duration(at-o.paceOut) * time.Second / 90000)
}

// startPos: where the previous connection to this source stopped (nothing repeated, nothing lost), else
// the delay behind the live edge (at least 3 segments)
func (p *dashPull) startPos(lead []piece) int64 {
	o := p.h.dout
	if len(lead) == 0 {
		return 0
	}
	if o != nil && o.src == p.src && o.pos >= lead[0].start && o.pos <= lead[len(lead)-1].end+30*90000 {
		return o.pos
	}
	if o != nil {
		for k := range o.apos {
			o.apos[k] = unset
		}
	}
	if !p.ds.isLive() {
		return lead[0].start - 90
	}
	return p.livePos(lead)
}

// livePos: the delay behind the live edge (at least 3 segments)
func (p *dashPull) livePos(lead []piece) int64 {
	k := nextPiece(lead, lead[len(lead)-1].end-int64(max(p.lat.Delay, 2))*90000)
	lo := 0
	if len(lead) > 4 {
		lo = 1 // not the oldest segment of the window: it is the first to leave the CDN
	}
	k = max(lo, min(k, len(lead)-3))
	// not in an ad break (it may be refused and nothing played yet to hold): in the programme before it,
	// which keeps the delay, then the break plays or is held like any other
	if adBreak(lead, k) {
		j := k
		for j > lo && lead[j-1].rep.pstart == lead[k].rep.pstart {
			j--
		}
		k = max(lo, j-2) // two pieces before the break
	}
	return lead[k].start - 90
}

// ahead: the gap up to the live edge downloads in the background, in play order (each lead piece, then the
// audio under it), up to stopAt (90 kHz)
func (p *dashPull) ahead(lead []piece, i int, win time.Duration, stopAt int64) {
	p.aheadMu.Lock()
	defer p.aheadMu.Unlock()
	budget := win + 15*time.Second
	// the buffer under half: 2 video downloads at a time, in play order (players download one at a time): the next
	// segment to play gets the link, not an eighth of it
	narrow, busy := p.underHalf(lead, i, win), 0
	horizon := lead[i].start + int64(win/time.Millisecond)*90
	lines := make([][]piece, len(p.slots))
	next := make([]int, len(p.slots))
	for k := 1; k < len(p.slots); k++ {
		lines[k] = p.ds.line(p.slots[k])
		next[k] = nextPiece(lines[k], lead[i].start)
	}
	for n := i; n < len(lead) && n < i+aheadMax && lead[n].start < horizon; n++ {
		if lead[n].start >= stopAt {
			break
		}
		if !lead[n].fill && p.ds.refusing(lead[n]) && p.ds.markRefused(lead[n].rep) {
			return // an ad break the ad server refuses, seen ahead: the programme under it is downloaded instead
		}
		if narrow {
			if st := p.ds.state(lead[n]); st != segReady {
				if st != segInflight && busy >= aheadLow {
					break
				}
				busy++
			}
		}
		in := time.Duration(lead[n].start-lead[i].start) * time.Millisecond / 90 // plays in (90 kHz clock)
		p.ds.warm(lead[n], budget, in)
		p.underAhead(lead, n, budget, in)
		for k := 1; k < len(p.slots); k++ {
			for al := lines[k]; next[k] < len(al) && al[next[k]].start < lead[n].end; next[k]++ {
				p.ds.warm(al[next[k]], budget, in)
				p.underAhead(al, next[k], budget, in)
			}
		}
	}
}

// underAhead: the programme under a refused break goes on its real time as soon as a segment of it is downloaded,
// not when it plays: its segments may be shorter than computed (cut at the splice, 1.93 s ones), so the break lists
// more of them then. The segment after the last one computed is downloaded with the break: once the time is
// learned it is in the break, else the buffer falls at once down to the end of the break while it comes
func (p *dashPull) underAhead(l []piece, n int, budget, in time.Duration) {
	pc := l[n]
	if !pc.fill || pc.seg.rng != "" {
		return
	}
	if n+1 == len(l) || !l[n+1].fill {
		nx := pc
		nx.seg = dashSeg{t: pc.seg.t + pc.seg.d, d: pc.seg.d, num: pc.seg.num + 1}
		nx.start, nx.end = pc.end, pc.end+(pc.end-pc.start)
		p.ds.warm(nx, budget, in+time.Duration(pc.end-pc.start)*time.Millisecond/90)
	}
	if p.ds.state(pc) != segReady {
		return
	}
	tracks, err := p.ds.initTracks(p.ds.ctx, pc.rep)
	if err != nil {
		return
	}
	p.ds.mu.Lock()
	e := p.ds.cache[pc.rep.segKey(pc.seg)]
	p.ds.mu.Unlock()
	if e == nil {
		return
	}
	if tr, ss, err := e.decode(tracks, p.ds.keys); err == nil {
		p.realFill(pc, tr, ss)
	}
}

// aheadLow: video downloads at once while narrow (ahead)
const aheadLow = 2

// underHalf: less than half the buffer (the admin's, or what the source lists if less) is ready; nothing measured
// yet (the first segments) counts as empty
func (p *dashPull) underHalf(lead []piece, i int, win time.Duration) bool {
	hl := p.h.health()
	full := min(win, time.Duration(lead[len(lead)-1].end-lead[i].start)*time.Second/90000)
	return full > 0 && time.Duration(hl.readyMs.Load())*time.Millisecond < full/2
}

func (d *dashSession) state(pc piece) int {
	d.mu.Lock()
	defer d.mu.Unlock()
	st, _, _ := d.readyLocked(pc)
	return st
}

// window: what is downloaded ahead now, the profile's read-ahead (the delay) or less when the memory manager caps it
func (p *dashPull) window(delay time.Duration) time.Duration {
	w := min(delay, readAhead)
	if p.lat.Ahead > 0 {
		w = min(delay, time.Duration(p.lat.Ahead)*time.Second)
	}
	c := p.h.aheadCap()
	p.ds.capMs.Store(c.Milliseconds())
	if c > 0 {
		w = min(w, c)
	}
	return w
}

// failed: a lead piece could not be had in time; skipped, unless the channel is clearly down
var errJump = errors.New("start further")

// readAhead: the read-ahead when none is set, and the unit of the segment cache (RAM: ~1 MB/s per 1080p channel);
// usedKeep: a played segment stays for HLS viewers
const (
	readAhead = 30 * time.Second
	usedKeep  = 15 * time.Second
)

var errInit = errors.New("init")

// adBreak: piece i is in a short period with another one after it (SSAI ads: periods of a few seconds to a few minutes)
func adBreak(l []piece, i int) bool {
	r := l[i].rep
	if math.IsInf(r.pend, 1) || r.pend-r.pstart > 180 {
		return false
	}
	for j := i + 1; j < len(l); j++ {
		if l[j].rep.pstart != r.pstart {
			return true
		}
	}
	return false
}

// periodAfter: where to start when piece i cannot play before anything played: the next period, else near live
func periodAfter(l []piece, i int) int64 {
	for j := i + 1; j < len(l); j++ {
		if l[j].rep.pstart != l[i].rep.pstart {
			return l[j].start
		}
	}
	if j := max(len(l)-3, i+1); j < len(l) {
		return l[j].start
	}
	return l[i].end
}

// cold: nothing played on the channel yet (a first connection, not a reconnect: that one keeps where it stopped)
func (p *dashPull) cold() bool { return p.first && !p.resumed }

func (p *dashPull) failed(pc piece, err error, stall time.Duration, nearLive, ad bool) error {
	if errors.Is(err, errNoKey) && p.first {
		return err
	}
	if p.cold() && ad {
		return errJump // a refused ad break before anything played says nothing about the channel: the programme after it
	}
	if hardErr(err) {
		p.refused++
		if p.cold() {
			// nothing played yet: an older period may be gone from the CDN (an ad, a purge), the next one is tried;
			// still refused near the live edge = the channel is down, no need to wait
			if nearLive && p.refused >= 2 || p.refused >= 6 {
				return fmt.Errorf("video segment: %w", err)
			}
			return errJump
		}
	}
	if p.first && p.refused >= 2 || time.Since(p.lastOK) > stall {
		return fmt.Errorf("video segment: %w", err)
	}
	p.ds.st.skipped.Add(1)
	if time.Since(p.skipLog) > time.Minute {
		p.skipLog = time.Now()
		streamEvent(p.h.id, "warning", fmt.Sprintf("segment skipped (%s)", shortErr(err)))
	}
	return nil
}

// setup: the TS streams, from the first piece that plays; the hub's previous muxer is kept when the tracks are the same
func (p *dashPull) setup(ctx context.Context, pc piece, lead *mp4Track) error {
	if !tsSupported(lead.codec) {
		return fmt.Errorf("%s codec %s cannot be carried in MPEG-TS", p.slots[0].kind, lead.codec)
	}
	trs := []*mp4Track{lead}
	carried := []int{0}
	for k := 1; k < len(p.slots); k++ {
		al := p.ds.line(p.slots[k])
		j := nextPiece(al, pc.start)
		if j >= len(al) {
			continue
		}
		tracks, err := p.ds.initTracks(ctx, al[j].rep)
		if err != nil {
			continue
		}
		for _, t := range tracks {
			if tsSupported(t.codec) {
				trs = append(trs, t)
				carried = append(carried, k)
			}
			break
		}
	}
	var sig []string
	for _, t := range trs {
		sig = append(sig, t.codec+"/"+t.kind)
	}
	o := p.h.dout
	if o == nil {
		o = &dashOut{lastV: unset}
		p.h.dout = o
	}
	if s := strings.Join(sig, ","); o.mux == nil || o.sig != s {
		var ver byte
		if o.mux != nil {
			ver = (o.mux.ver + 1) & 31 // other tracks than before: players read the new PMT
		}
		o.mux, o.sig = newTSMux(trs), s
		o.mux.ver = ver
		o.held = nil
	}
	if len(o.aEnd) != len(p.slots) || len(o.held) != len(p.slots) {
		o.aEnd, o.apos, o.held = make([]int64, len(p.slots)), make([]int64, len(p.slots)), make([][]muxSample, len(p.slots))
		for k := range o.aEnd {
			o.aEnd[k], o.apos[k] = unset, unset
		}
	}
	p.o = o
	o.video = p.slots[0].kind == "video"
	p.streams = make([]*tsStream, len(p.slots))
	for i, k := range carried {
		p.streams[k] = o.mux.streams[i]
	}
	o.streams = p.streams
	p.h.setTracks(trs, len(chosenIDs(textIDs(hlsText(p.ds.refPeriod())), p.ds.c.Tracks.Subs, false)))
	return nil
}

// place: output position of a lead piece; the source going back, or jumping ahead (timeline hole, reconnect
// after an outage), is rebased so the output keeps going without a jump
func (p *dashPull) place(pc piece) (d int64) {
	o := p.o
	if !o.started {
		o.started, o.off, o.outEnd = true, 0, pc.start
		return 0
	}
	if at := pc.start + o.off; at < o.outEnd-900 || at > o.outEnd+6*90000 {
		d = o.outEnd - pc.start - o.off
		o.off += d
		p.shiftHeld(d)
	}
	return d
}

// placed: place, a hole of a live source closed counted as the output moving ahead (by a reconnection starting past
// where the output stopped, at the live delay, if it is the connection's first piece)
func (p *dashPull) placed(pc piece) {
	if d := p.place(pc); d < 0 && p.ds.isLive() {
		kind := moveHole
		if !p.placedOne {
			kind = moveRestart
		}
		p.h.margin.ahead(kind, -d)
	}
	p.placedOne = true
}

// shiftHeld: the audio held for the next piece follows a rebase so the sound stays with the picture: on a source
// going back it takes the new offset (silence over the gap it leaves), on a jump ahead it is past content: dropped
func (p *dashPull) shiftHeld(d int64) {
	o := p.o
	for k, h := range o.held {
		if len(h) == 0 {
			continue
		}
		if d <= 0 || k >= len(p.streams) || p.streams[k] == nil {
			o.aEnd[k], o.held[k] = h[0].pts, nil
			continue
		}
		for i := range h {
			h[i].pts += d
			h[i].dts += d
		}
		gap, _ := silence(p.streams[k], h[0].pts-d, h[0].pts)
		o.held[k] = append(gap, h...)
		o.aEnd[k] += d
	}
}

func (p *dashPull) video(pc piece, tr *mp4Track, ss []mp4Sample) []muxSample {
	p.place(pc)
	o, st := p.o, p.streams[0]
	if p.slots[0].kind != "video" {
		return p.addAudio(nil, 0, pc, tr, ss)
	}
	start, end := pc.start+o.off, pc.end+o.off
	var batch []muxSample
	if tr.codec != st.tr.codec {
		o.outEnd = end
		return nil
	}
	// the rest of the segment the last piece stopped at a period end (a splice, or the programme under a refused
	// break going on): its key frame went out, so it goes on from where it stopped
	seg := pc.rep.segKey(pc.seg)
	same := seg == o.vSeg
	o.vSeg = seg
	toKey := false
	for k := range ss {
		s := &ss[k]
		dts := pc.rep.sample90(tr, s.dts) + o.off
		pts := pc.rep.sample90(tr, s.dts+int64(s.cto)) + o.off
		if dts >= end {
			break // past the period end
		}
		if pts < start-900 && !same {
			toKey = true // before the period start: not shown, nor what depends on it
			continue
		}
		if o.lastV != unset && dts <= o.lastV {
			if same || pts <= o.lastV || pts < start-900 {
				if !same {
					toKey = toKey || s.key // already sent (overlap): skip, and what depends on it
				}
				continue
			}
			// a new picture of a quality decoding further ahead (more B-frames, lower frame rate: adaptive quality
			// going down): decoded right after the last one, shown at its time, instead of losing its segment
			dts = o.lastV + 1
		}
		if toKey && !s.key {
			continue
		}
		toKey = false
		o.lastV = dts
		data := esData(tr, s)
		if s.key {
			o.lastKey = data
		}
		batch = append(batch, muxSample{st: st, pts: pts, dts: dts, data: data, key: s.key})
	}
	o.outEnd = end
	return batch
}

// audio: the audio pieces of slot k under the lead piece; a hole (missing piece, ad without this language)
// becomes silence so players keep their clock and never wait for sound
func (p *dashPull) audio(ctx context.Context, k int, pc piece, batch []muxSample) []muxSample {
	ds, o := p.ds, p.o
	al := ds.line(p.slots[k])
	// audio published a moment after the video: give it a little time (not when it has been missing for a while)
	for wait := time.Now(); ds.isLive() && len(al) > 0 && al[len(al)-1].end < pc.end-90 && al[len(al)-1].end > pc.start-10*90000 &&
		time.Since(wait) < 1500*time.Millisecond && ctx.Err() == nil; {
		ds.waitUpdate(ctx, 500*time.Millisecond)
		al = ds.line(p.slots[k])
	}
	pos := o.apos[k]
	if pos == unset || pos < pc.start-2*90000 {
		pos = pc.start // fresh start, or the video jumped ahead (timeline hole)
	}
	as := o.held[k]
	for j := nextPiece(al, pos); j < len(al) && al[j].start < pc.end; j = nextPiece(al, pos) {
		ap := al[j]
		pos = ap.end
		actx, cancel := ctx, context.CancelFunc(func() {})
		if !p.deadline.IsZero() {
			actx, cancel = context.WithDeadline(ctx, p.deadline)
		}
		atr, ass, err := ds.samples(actx, ap.rep, ap.seg)
		cancel()
		if err != nil || atr.codec != p.streams[k].tr.codec {
			continue
		}
		if ap.fill {
			if rp := p.realFill(ap, atr, ass); rp.end != ap.end || rp.start != ap.start {
				pos = max(rp.end, ap.start+90) // on from its real end, never back
				ap, al = rp, ds.line(p.slots[k])
			}
		}
		as = p.addAudio(as, k, ap, atr, ass)
	}
	o.apos[k] = pos
	end := pc.end + o.off
	st := p.streams[k]
	from := o.aEnd[k]
	if from == unset {
		from = pc.start + o.off
	}
	if fill, t := silence(st, from, end); len(fill) > 0 {
		as = append(as, fill...)
		ds.st.silenceMs.Add((t - from) / 90)
		o.aEnd[k] = t
	}
	i := sort.Search(len(as), func(i int) bool { return as[i].pts >= end })
	o.held[k] = append([]muxSample(nil), as[i:]...)
	return append(batch, as[:i]...)
}

func (p *dashPull) addAudio(batch []muxSample, k int, ap piece, tr *mp4Track, ss []mp4Sample) []muxSample {
	o, st := p.o, p.streams[k]
	start, end := ap.start+o.off, ap.end+o.off
	for i := range ss {
		s := &ss[i]
		pts := ap.rep.sample90(tr, s.dts) + o.off
		dur := to90k(int64(s.dur), tr.timescale)
		if dur <= 0 {
			dur = 1920
		}
		if pts >= end {
			break // past the period end
		}
		if pts+dur/2 < start {
			continue // before the period start
		}
		if last := o.aEnd[k]; last != unset {
			if pts+dur/2 < last {
				continue // already covered (overlap)
			}
			if pts > last+dur/2 { // a hole of a frame or more (period start, missing piece): silence
				fill, t := silence(st, last, pts)
				batch = append(batch, fill...)
				p.ds.st.silenceMs.Add((t - last) / 90)
			}
		}
		batch = append(batch, muxSample{st: st, pts: pts, dts: pts, data: esData(tr, s), key: true})
		o.aEnd[k] = pts + dur
	}
	if k == 0 {
		o.outEnd = max(o.outEnd, min(end, o.aEnd[k]))
	}
	return batch
}

func (d *dashSession) fetchOnce(ctx context.Context, cl *http.Client, u, rng string) ([]byte, error) {
	return d.fetch(ctx, cl, u, rng, nil)
}
