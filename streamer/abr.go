package main

import (
	"cmp"
	"context"
	"fmt"
	"log"
	"math"
	"slices"
	"sort"
	"strings"
	"sync"
	"time"
)

// Adaptive quality (channel option, DASH with several video qualities), aligned on the players:
//   - bandwidth estimate: Shaka's (two EWMAs weighted by time, half-lives 2 s / 5 s, the lower one wins, trusted after
//     128 KB; samples under 16 KB ignored), fed by what the channel's video downloads bring in TOGETHER per second
//     while bytes come, measured as they come: a player downloads one segment at a time, the engine several
//     (read-ahead), and each of them only gets its share of the connection (4 at once on 3 Mb/s: 0.75 Mb/s each, not
//     the connection's speed). Like hls.js, dash.js and ExoPlayer, the wait for a server's first byte is not part of
//     the bandwidth: it is measured apart (the time nothing came while a download waited, per segment: one at a time
//     it is the whole wait, several at once it overlaps) and taken off the segment's time (dash.js ThroughputRule,
//     hls.js fetch time = wait + size / bandwidth): a slow proxy answering late no longer looks like a slow link,
//     nor keeps the small segments of a low quality from showing the link can carry more. A pause of the link (nothing
//     coming for 2 s and more while a download runs: a route or a source hanging) is not its speed either (ExoPlayer's
//     estimate is weighted by bytes, a stalled transfer barely moves it): counted apart, it only matters once the
//     buffer is almost empty. Going up needs the estimate held over the last 30 s (a short burst does not take it up)
//   - down only when the connection cannot carry the quality playing (or its downloads fail): a buffer that stays short
//     while the bandwidth is plenty (the source publishes late, a short live window) is not helped by a lower quality
//   - choice: Shaka SimpleAbrManager (a quality stays while its bitrate is at most 0.95 x the estimate, goes up at
//     0.85 x), down to the best one using 0.8 x at most (room to fill the buffer again), the downloads still far in
//     the quality left cancelled (dash.js AbandonRequestsRule); at least 8 s between two changes (switchInterval),
//     2 s for one more step down when the buffer is almost empty; never up to a lower frame rate (hls.js), and down
//     from 60 fps to a quality keeping 60 fps first when the source has one that fits (stepDown)
//   - a reconnect to the same source within 2 minutes starts at the quality and the bandwidth the last one had
//   - buffer rules (ExoPlayer AdaptiveTrackSelection, dash.js BOLA / InsufficientBufferRule): no step down while half
//     the buffer the admin set is ready (Settings > DASH buffer, or the delay profile's, Auto's for this channel:
//     ExoPlayer's maxDurationForQualityDecreaseMs and BOLA's thresholds follow the buffer target), down only while the
//     buffer empties under that; under 8 s, the time to the next decision (a quarter of a buffer under 32 s: hls.js and
//     dash.js go down at once when the next segment would come after the buffer runs dry, a time, not a share of the
//     buffer: a big buffer does not make a few seconds less risky), or when the link paused again and again, what really
//     came, pauses included, decides (one pause is a hang the new tunnel deals with); up only with
//     a full healthy buffer, 30 s after the last change, never to a quality whose downloads failed in the last
//     minute (ExoPlayer excludes a failing track for 60 s)
//   - like every player, what is already downloaded (or downloading) plays as it is: the new quality starts with the
//     first segment not asked yet, on the same session, clock and audio; only the adaptation set of the channel's own
//     quality is used (no codec change), never above that quality
const (
	abrDown   = 0.95
	abrDownTo = 0.8 // going down: a quality using 80% of the bandwidth at most, the rest fills the buffer again
	abrUp     = 0.85
)

var abrInterval, abrUpAfter, abrFailFor = 8 * time.Second, 30 * time.Second, time.Minute

// abrLow: almost empty (one more change at once); abrGap: a pause of the link
var abrLow, abrGap = 8 * time.Second, 2 * time.Second

type ewma struct{ alpha, est, total float64 }

func newEwma(halfLife float64) ewma { return ewma{alpha: math.Exp(math.Log(0.5) / halfLife)} }

func (e *ewma) add(w, v float64) {
	a := math.Pow(e.alpha, w)
	e.est = v*(1-a) + a*e.est
	e.total += w
}

func (e *ewma) get() float64 { return e.est / (1 - math.Pow(e.alpha, e.total)) }

type bwEst struct {
	mu         sync.Mutex
	fast, slow ewma
	bytes      int64
	clock      func() time.Time // tests
	active     int              // video downloads in progress (waiting for their first byte or receiving)
	flowing    int              // those receiving
	at         time.Time        // when the time below was counted up to
	busy       time.Duration    // time bytes came (flowing > 0) not measured yet
	stall      time.Duration    // time a flowing download got nothing for abrGap and more, not measured yet
	quiet      time.Duration    // of busy, the time since the last byte (a pause once it reaches abrGap)
	paused     bool             // in a pause now
	pauses     []time.Time      // when the pauses of the last 30 s began
	lastByte   time.Time
	idle       time.Duration // time nothing came while a download waited, since the last segment ended
	wait       ewma          // that time per segment (seconds), half-life 4 segments
	waits      int           // segments measured
	pend       int64         // bytes not measured yet
	hist       []bwPoint     // the estimate with the pauses, its lowest of each second (10 minutes kept)
	last       []bwSample    // the measures of the last 3 s
}

type bwPoint struct {
	at time.Time
	v  float64
}

type bwSample struct {
	at          time.Time
	n           int64
	took, stall time.Duration
}

func (b *bwEst) now() time.Time {
	if b.clock != nil {
		return b.clock()
	}
	return time.Now()
}

// tickLocked: counts the time since the last event as bytes coming, or as waiting with nothing coming
func (b *bwEst) tickLocked() {
	now := b.now()
	if !b.at.IsZero() {
		switch d := now.Sub(b.at); {
		case b.flowing > 0 && now.Sub(b.lastByte) >= abrGap: // nothing came for abrGap: all of it a pause, not speed
			b.stall += d + b.quiet
			b.busy -= b.quiet
			b.quiet = 0
			b.pauseLocked(now)
		case b.flowing > 0:
			b.busy += d
			b.quiet += d
		case b.active > 0: // waiting longer than abrGap: the route or the source hung, a pause, not its answer
			b.stall += max(0, b.idle+d-abrGap) - max(0, b.idle-abrGap)
			if b.idle += d; b.idle > abrGap {
				b.pauseLocked(now)
			}
		}
	}
	b.at = now
}

// begin / first / end: one video request of the channel: sent, its first byte came, ended (flowed: bytes came)
func (b *bwEst) begin() {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.tickLocked()
	b.active++
}

func (b *bwEst) first() {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.tickLocked()
	b.flowing++
	b.lastByte, b.quiet, b.paused = b.at, 0, false
}

// add: n bytes of a video download came (counted as they come: a download cut or beaten by a duplicate used the
// connection too). Measured every 64 KB / 250 ms while downloads run, not only when one ends: several at once on a
// slow connection each take long, the estimate must not wait for them
func (b *bwEst) add(n int) {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.tickLocked()
	b.lastByte, b.quiet, b.paused = b.at, 0, false
	b.pend += int64(n)
	if b.flowing > 0 && b.pend >= 64000 {
		b.measureLocked(250 * time.Millisecond)
	}
}

// end measures what the download brought even when it came in a burst (a small segment on a fast link): its time is
// taken as 50 ms at least (hls.js minDelayMs), else a full buffer of small segments never shows the link came back
func (b *bwEst) end(flowed bool) {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.measureLocked(0)
	b.active--
	if !flowed {
		return
	}
	b.flowing--
	if b.waits == 0 {
		b.wait = newEwma(4)
	}
	b.wait.add(1, min(b.idle, abrGap).Seconds())
	b.waits++
	b.idle = 0
}

// measureLocked: what came over the time bytes came since the last measure, once there is enough of both
func (b *bwEst) measureLocked(least time.Duration) {
	b.tickLocked()
	if b.pend < 16000 || b.busy < least {
		return
	}
	b.addStallLocked(b.pend, b.busy, b.stall)
	b.pend, b.busy, b.stall, b.quiet = 0, 0, 0, 0
}

// waitPerSeg: the time a segment waits with nothing coming (its server's answer, the ones running at once
// overlapping), known after 3 segments
func (b *bwEst) waitPerSeg() time.Duration {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.waits < 3 {
		return 0
	}
	return time.Duration(b.wait.get() * float64(time.Second))
}

// usable: what a quality may use of bandwidth est with segments of seg: the wait for each one taken off its time
// (dash.js: bitrate x (segment - latency) / segment; hls.js: fetch = wait + size / bandwidth)
func (b *bwEst) usable(est float64, seg time.Duration) float64 {
	if seg <= 0 {
		return est
	}
	return est * max(0, 1-b.waitPerSeg().Seconds()/seg.Seconds())
}

// sampleWait: one download alone (the next one asked after it): n bytes in took after a first byte after wait
func (b *bwEst) sampleWait(n int, wait, took time.Duration) {
	b.sample(n, took)
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.waits == 0 {
		b.wait = newEwma(4)
	}
	b.wait.add(1, wait.Seconds())
	b.waits++
}

// seed: the estimate starts at v (bit/s), as measured for 2 s, and at wait per segment
func (b *bwEst) seed(v float64, wait time.Duration) {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.addLocked(int64(v/4), 2*time.Second)
	b.bytes = max(b.bytes, 128000)
	if wait > 0 {
		b.wait = newEwma(4)
		for b.waits = 0; b.waits < 3; b.waits++ {
			b.wait.add(1, wait.Seconds())
		}
	}
}

// sample: n bytes in took (one download alone)
func (b *bwEst) sample(n int, took time.Duration) {
	if n < 16000 || took <= 0 {
		return
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	b.addLocked(int64(n), took)
}

func (b *bwEst) addLocked(n int64, took time.Duration) { b.addStallLocked(n, took, 0) }

func (b *bwEst) addStallLocked(n int64, took, stall time.Duration) {
	if b.fast.alpha == 0 {
		b.fast, b.slow = newEwma(2), newEwma(5)
	}
	// weighted by its time, half a second at least: on a fast connection each download takes little, the estimate
	// must still follow within a few of them; 50 ms at least for the speed (hls.js minDelayMs): bytes a proxy held
	// and sent in one go do not make a link of hundreds of Mb/s
	w, v := max(took.Seconds(), 0.5), float64(n)*8/max(took, 50*time.Millisecond).Seconds()
	b.fast.add(w, v)
	b.slow.add(w, v)
	b.bytes += n
	now := b.now()
	b.last = append(b.last, bwSample{now, n, took, stall})
	for len(b.last) > 0 && now.Sub(b.last[0].at) > 3*time.Second {
		b.last = b.last[1:]
	}
	e := b.rateLocked(true) // going up relies on what came, the link's pauses included
	if k := len(b.hist); k > 0 && now.Sub(b.hist[k-1].at) < time.Second {
		b.hist[k-1].v = min(b.hist[k-1].v, e)
		return
	}
	for len(b.hist) > 0 && now.Sub(b.hist[0].at) > 10*time.Minute {
		b.hist = b.hist[1:]
	}
	b.hist = append(b.hist, bwPoint{now, e})
}

// estimate in bit/s (false until 128 KB were measured)
func (b *bwEst) estimate() (float64, bool) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.bytes < 128000 {
		return 0, false
	}
	return b.estimateLocked(), true
}

func (b *bwEst) pauseLocked(now time.Time) {
	if b.paused {
		return
	}
	b.paused = true
	b.pauses = append(b.pauses, now)
	for len(b.pauses) > 0 && now.Sub(b.pauses[0]) > 30*time.Second {
		b.pauses = b.pauses[1:]
	}
}

// pausedOften: the link paused twice and more over the last `over`: once is a route or a source hanging (a new
// tunnel, a duplicate download deal with it), again and again it is what the link really gives
func (b *bwEst) pausedOften(over time.Duration) bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.tickLocked()
	n, from := 0, b.now().Add(-over)
	for _, t := range b.pauses {
		if !t.Before(from) {
			n++
		}
	}
	return n >= 2
}

// goodput: the estimate, or what the last 3 s brought counting the link's pauses when lower (the buffer almost empty:
// what really comes decides, dash.js InsufficientBufferRule)
func (b *bwEst) goodput() (float64, bool) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.bytes < 128000 {
		return 0, false
	}
	return b.rateLocked(true), true
}

// estimateLocked: the lower EWMA, or what the last 3 s brought when lower (half a second and 64 KB measured at
// least): a connection slowing down at once shows in seconds, not after the averages forget the fast time before
func (b *bwEst) estimateLocked() float64 { return b.rateLocked(false) }

func (b *bwEst) rateLocked(pauses bool) float64 {
	e := min(b.fast.get(), b.slow.get())
	var n int64
	var took time.Duration
	from := b.now().Add(-3 * time.Second)
	for _, s := range b.last {
		if !s.at.Before(from) {
			n, took = n+s.n, took+s.took
			if pauses {
				took += s.stall
			}
		}
	}
	if n >= 64000 && took >= 500*time.Millisecond {
		e = min(e, float64(n)*8/took.Seconds())
	}
	return e
}

// upEstimate: what going up relies on, the lowest the estimate (pauses included) was over the last `over` (held,
// not a burst)
func (b *bwEst) upEstimate(over time.Duration) (float64, bool) {
	e, ok := b.estimate()
	if !ok {
		return 0, false
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	from := b.now().Add(-over)
	for _, p := range b.hist {
		if !p.at.Before(from) {
			e = min(e, p.v)
		}
	}
	return e, true
}

// qStep: from that time on (90 kHz) the video plays in quality q ("" = the channel's own quality)
type qStep struct {
	q    string
	from int64
}

// ladderOf: the qualities of top's adaptation set up to top, lowest first
func ladderOf(reps []*dashRep, top *dashRep) []*dashRep {
	set, _, _ := strings.Cut(top.key, "/")
	var l []*dashRep
	for _, r := range hlsVideo(reps) {
		if s, _, _ := strings.Cut(r.key, "/"); s == set && r.bw <= top.bw {
			l = append(l, r)
		}
	}
	slices.SortStableFunc(l, func(a, b *dashRep) int { return cmp.Compare(a.bw, b.bw) })
	return l
}

// ladderLocked (d.mu held): the ladder without the qualities whose picture cannot be decrypted (players drop the
// variants without a usable key); their init is asked once, in the background
func (d *dashSession) ladderLocked(reps []*dashRep, top *dashRep) []*dashRep {
	l := ladderOf(reps, top)
	if d.keys.empty() {
		return l
	}
	return slices.DeleteFunc(l, func(r *dashRep) bool { return r != top && !d.usableLocked(r) })
}

func (d *dashSession) usableLocked(r *dashRep) bool {
	e, ok := d.inits[r.initKey()]
	if !ok {
		go func() {
			ctx, cancel := context.WithCancel(d.ctx)
			cancel() // starts the download only
			d.initTracks(ctx, r)
		}()
		return false
	}
	select {
	case <-e.done:
	default:
		return false
	}
	if e.err != nil {
		return false
	}
	for _, tr := range e.tracks {
		if tr.enc != nil && d.keys.key(tr.enc.kid) == nil {
			return false
		}
	}
	return true
}

// failedLately: a download of this quality failed within abrUpAfter (ExoPlayer excludes a failing track for 60 s)
func (d *dashSession) failedLately(r *dashRep) bool {
	d.mu.Lock()
	defer d.mu.Unlock()
	return time.Since(d.vfail[r.key]) < abrFailFor
}

func (d *dashSession) hasSteps() bool {
	d.mu.Lock()
	defer d.mu.Unlock()
	return len(d.steps) > 0
}

func levelIn(l []*dashRep, q string) int {
	if q == "" {
		return len(l) - 1
	}
	return max(pickQuality(dashQualities(l), q), 0)
}

func levelID(l []*dashRep, k int) string { return qualityIDs(dashQualities(l))[k] }

// levelAtLocked (d.mu held): the quality asked for the media at t
func (d *dashSession) levelAtLocked(t int64) string {
	q := ""
	for _, s := range d.steps {
		if s.from > t {
			break
		}
		q = s.q
	}
	return q
}

// segAt: the segment of r starting at t (90 kHz, within half a millisecond)
func (r *dashRep) segAt(t int64) (dashSeg, bool) {
	i := sort.Search(len(r.segs), func(i int) bool { return r.at90(r.segs[i].t) >= t-45 })
	if i < len(r.segs) && r.at90(r.segs[i].t) <= t+45 {
		return r.segs[i], true
	}
	return dashSeg{}, false
}

// mixLocked (d.mu held): the representation and segment of ladder l to play at the time of sg (top's), after the
// quality steps
func (d *dashSession) mixLocked(l []*dashRep, top *dashRep, sg dashSeg) (*dashRep, dashSeg) {
	t := top.at90(sg.t)
	q := d.levelAtLocked(t)
	if q == "" {
		return top, sg
	}
	if r := l[levelIn(l, q)]; r != top {
		if s, ok := r.segAt(t); ok {
			return r, s
		}
	}
	return top, sg
}

// capLocked (d.mu held): what a restreamer's quality r plays at sg: never above what the channel plays then (its own
// quality, lowered by adaptive quality), the channel's quality taking its place meanwhile
func (d *dashSession) capLocked(lad []*dashRep, top, r *dashRep, sg dashSeg) (*dashRep, dashSeg) {
	t := r.at90(sg.t)
	c := top
	if q := d.levelAtLocked(t); q != "" && len(lad) > 0 {
		c = lad[levelIn(lad, q)]
	}
	if c == r || c.bw >= r.bw {
		return r, sg
	}
	if cs, ok := c.segAt(t); ok {
		return c, cs
	}
	return r, sg
}

// stepTo: quality q from `from` on; a later step already planned gives way
func (d *dashSession) stepTo(q string, from int64) {
	d.mu.Lock()
	for len(d.steps) > 0 && d.steps[len(d.steps)-1].from >= from {
		d.steps = d.steps[:len(d.steps)-1]
	}
	d.steps = append(d.steps, qStep{q, from})
	clear(d.lines)
	d.mu.Unlock()
}

// abandon: going down, the video downloads from `from` on (the new quality's place) are cancelled: on a slow
// connection they would keep its bandwidth from the new quality. The ones half there before it play as they are
// (firstNotReady)
func (d *dashSession) abandon(lead []piece, from int64) {
	d.mu.Lock()
	defer d.mu.Unlock()
	for _, pc := range lead {
		if pc.start < from || pc.rep == nil {
			continue
		}
		e, ok := d.cache[pc.rep.segKey(pc.seg)]
		if !ok || e.rep.Load() == nil || e.stop == nil {
			continue
		}
		select {
		case <-e.done:
			continue
		default:
		}
		e.dropped.Store(true)
		e.stop()
	}
}

// halfThereLocked (d.mu held): a video download in progress already has half its segment
func (d *dashSession) halfThereLocked(pc piece) bool {
	e, ok := d.cache[pc.rep.segKey(pc.seg)]
	size := int64(pc.rep.bw) / 8 * (pc.end - pc.start) / 90000
	return ok && size > 0 && e.got.Load()*2 >= size
}

// abrCarry: what a reconnect to the same source starts from: the quality steps and the bandwidth measured
type abrCarry struct {
	q     string
	steps []qStep // a DASH source's steps as they were (media times): what was downloaded keeps its quality
	bw    float64
	wait  time.Duration // per segment
	at    time.Time
	src   string // an HLS source's (hlsabr.go)
}

func (d *dashSession) carry() abrCarry {
	e, ok := d.bw.estimate()
	if !ok {
		e = 0
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	if e <= 0 && len(d.steps) == 0 {
		return abrCarry{}
	}
	return abrCarry{steps: slices.Clone(d.steps), bw: e, wait: d.bw.waitPerSeg(), at: time.Now()}
}

// resume: within 2 minutes the new connection goes on with the steps of the last one, its measure going on from the
// last one: the segments carried over play in the quality they were downloaded in (like a player's buffer), the lower
// quality only from where it was asked (not back on the top quality the connection could not carry). Before, the last
// quality applied from the start: what was carried in the higher one was asked again in the lower one (21 s ready -> 2 s)
func (d *dashSession) resume(c abrCarry) {
	if c.at.IsZero() || c.src != "" || time.Since(c.at) > 2*time.Minute {
		return
	}
	if c.bw > 0 {
		d.bw.seed(c.bw, c.wait)
	}
	if len(c.steps) > 0 {
		d.mu.Lock()
		d.steps = slices.Clone(c.steps)
		clear(d.lines)
		d.mu.Unlock()
	}
}

// resumeFrom (a reconnect, at its first piece i): the quality the last connection asked last starts at the first
// segment not carried over, like a player's switch: the one it was downloading in the higher quality before the step
// (its half lost with the connection) is not asked again in it on a link that could not carry it
func (d *dashSession) resumeFrom(lead []piece, i int) bool {
	d.mu.Lock()
	defer d.mu.Unlock()
	n := len(d.steps)
	if n == 0 || i >= len(lead) {
		return false
	}
	last := d.steps[n-1]
	f := d.firstNotReadyLocked(lead, i, true)
	if f >= last.from {
		return false
	}
	for len(d.steps) > 0 && d.steps[len(d.steps)-1].from >= f {
		d.steps = d.steps[:len(d.steps)-1]
	}
	d.steps = append(d.steps, qStep{last.q, f})
	clear(d.lines)
	return true
}

// firstNotReady: start of the first lead segment from i on not downloaded (nor downloading; with abandon, nor half
// there): where a new quality starts
func (d *dashSession) firstNotReady(lead []piece, i int, abandon bool) int64 {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.firstNotReadyLocked(lead, i, abandon)
}

func (d *dashSession) firstNotReadyLocked(lead []piece, i int, abandon bool) int64 {
	if i >= len(lead) {
		return lead[len(lead)-1].end
	}
	for n := i; n < len(lead); n++ {
		if st, _, _ := d.readyLocked(lead[n]); st == segPending || st == segFailed || abandon && st == segInflight && !d.halfThereLocked(lead[n]) {
			return lead[n].start
		}
	}
	return lead[len(lead)-1].end
}

// abrNow (d.mu not held): the ladder of the period at pc (qualities it can decrypt), the level of new downloads, the
// level playing at pc, how many qualities the source has
func (d *dashSession) abrNow(pc piece) ([]*dashRep, int, int, int) {
	d.mu.Lock()
	defer d.mu.Unlock()
	for _, p := range d.periods {
		if p.start != pc.rep.pstart {
			continue
		}
		top := selVideo(p.reps, d.video())
		if top == nil {
			return nil, 0, 0, 0
		}
		l := d.ladderLocked(p.reps, top)
		next := ""
		if n := len(d.steps); n > 0 {
			next = d.steps[n-1].q
		}
		play := slices.Index(l, pc.rep)
		if play < 0 {
			play = levelIn(l, d.levelAtLocked(pc.start))
		}
		// the steps behind the playhead are history
		for len(d.steps) > 1 && d.steps[1].from <= pc.start {
			d.steps = d.steps[1:]
		}
		if len(d.steps) == 1 && d.steps[0].q == "" && d.steps[0].from <= pc.start {
			d.steps = nil // back on the channel's own quality for good
		}
		return l, levelIn(l, next), play, len(ladderOf(p.reps, top))
	}
	return nil, 0, 0, 0
}

func qLabel(r *dashRep) string {
	s := fmt.Sprintf("%dp", r.height)
	if r.fps > 0 {
		s += fmt.Sprintf("%.0f", r.fps)
	}
	return s
}

// adapt runs as each lead piece leaves (after the buffer health measure)
func (p *dashPull) adapt(lead []piece, pc piece, st bhState, win time.Duration) {
	ds := p.ds
	i := nextPiece(lead, pc.start)
	if i >= len(lead) || p.o == nil || p.o.paceWall.IsZero() {
		return
	}
	on := p.h.adaptiveOn()
	if !on && !ds.hasSteps() {
		ds.abrOn.Store(false)
		return
	}
	l, k, play, all := ds.abrNow(lead[i])
	ds.abrOn.Store(on && all > 1)
	if len(l) > 0 {
		ds.abrPlay.Store(qLabel(l[min(play, len(l)-1)]))
	}
	if !on {
		if k != len(l)-1 && len(l) > 0 { // the option was turned off: back to the channel's own quality
			ds.stepTo("", ds.firstNotReady(lead, i, false))
		}
		return
	}
	if len(l) < 2 {
		if all < 2 && !p.abrOne {
			p.abrOne = true
			streamEvent(p.h.id, "info", "adaptive quality: this source has a single video quality, it plays normally")
		}
		return // or the other qualities' keys are not known (yet)
	}
	now := time.Now()
	if p.abrAt.IsZero() {
		p.abrAt = now
	}
	since := now.Sub(p.abrAt)
	if since < abrInterval && (!p.abrFell || since < 2*time.Second) {
		return
	}
	hl := p.h.health()
	ready := time.Duration(hl.readyMs.Load()) * time.Millisecond
	full := min(win, time.Duration(hl.listedMs.Load())*time.Millisecond)
	hold := full / 2 // the quality keeps while half the admin's buffer (or what the source lists, if less) is ready
	low := min(abrLow, hold/2)
	if full <= 0 || since < abrInterval && ready >= low {
		return // right after going down, only a buffer almost empty goes down again at once
	}
	sd := time.Duration(pc.end-pc.start) * time.Second / 90000
	est, known := ds.bw.estimate()
	if ready < low || ready < hold && ds.bw.pausedOften(15*time.Second) {
		est, known = ds.bw.goodput()
	}
	measured := est
	est = ds.bw.usable(est, sd) // what is left once each segment waited for its server
	want := k
	switch {
	case k > 0 && ready < hold && (st == bhWarning || st == bhCritical || hl.tauX100.Load() < 90) &&
		(!known || float64(l[k].bw) > abrDown*est || ds.failedLately(l[k])):
		want = stepDown(l, k, est, known) // the buffer empties and the connection (or this quality) is the cause
	// up with a full buffer (GOOD too: slow downloads only, a late server's wait is in the estimate already)
	case k < len(l)-1 && st <= bhGood && ready >= full-2*sd && now.Sub(p.abrAt) >= abrUpAfter:
		upEst, _ := ds.bw.upEstimate(abrUpAfter)
		if j := stepUp(l, k, ds.bw.usable(upEst, sd), known, ds.failedLately); j > k {
			want = j
			measured = upEst
		}
	}
	if want == k {
		return
	}
	q := ""
	if want < len(l)-1 {
		q = levelID(l, want)
	}
	// down: what is downloading in the quality that cannot keep up is not waited for (dash.js AbandonRequestsRule)
	from := ds.firstNotReady(lead, i, want < k)
	if want < k {
		ds.abandon(lead, from)
	}
	ds.stepTo(q, from)
	p.abrAt, p.abrFell = now, want < k
	ds.abrSwitches.Add(1)
	m := fmt.Sprintf("adaptive quality: %s -> %s (buffer %.0f s of %.0f s", qLabel(l[k]), qLabel(l[want]), ready.Seconds(), full.Seconds())
	if known {
		m += fmt.Sprintf(", %.1f Mb/s measured", measured/1e6)
	}
	if w := ds.bw.waitPerSeg(); w >= 100*time.Millisecond {
		m += fmt.Sprintf(", %.1f s waiting for each segment", w.Seconds())
	}
	m += ")"
	log.Printf("stream %d: %s", p.h.id, m)
	streamEvent(p.h.id, "info", m)
}

// highFPS: 48 frames/s or more (50, 59.94, 60)
func highFPS(r *dashRep) bool { return r.fps >= 48 }

// lowerFPS: r's frame rate is clearly under cur's (both known)
func lowerFPS(cur, r *dashRep) bool { return cur.fps > 0 && r.fps > 0 && r.fps < cur.fps*0.9 }

// stepDown: the quality to go down to from l[k]: the best one under it the measured bandwidth carries with room to
// fill the buffer again (one step at least, the lowest when none does). From a high frame rate, a quality keeping it
// comes first when one fits and keeps 2/3 of the height of the other choice (1080p60 -> 720p60 or 540p60 before
// 720p30, never 360p60 before 720p30)
func stepDown(l []*dashRep, k int, est float64, known bool) int {
	fits := func(j int) bool { return !known || float64(l[j].bw) <= abrDownTo*est }
	best, keep := 0, -1
	for j := k - 1; j >= 0; j-- {
		if fits(j) {
			best = j
			break
		}
	}
	for j := k - 1; j >= 0 && highFPS(l[k]); j-- {
		if fits(j) && (highFPS(l[j]) || l[j].fps == 0) {
			keep = j
			break
		}
	}
	if keep >= 0 && keep != best && 3*l[keep].height >= 2*l[best].height {
		return keep
	}
	return best
}

// stepUp: the quality to go up to from l[k] (-1: none): the best one above it the measured bandwidth carries (one
// step without a measure), never one whose downloads failed lately (ExoPlayer track exclusion) nor one of a lower
// frame rate (hls.js findBestLevel)
func stepUp(l []*dashRep, k int, est float64, known bool, failed func(*dashRep) bool) int {
	up := -1
	for j := k + 1; j < len(l); j++ {
		if lowerFPS(l[k], l[j]) || failed(l[j]) {
			continue
		}
		if known && abrUp*est < float64(l[j].bw) {
			break // the ones above cost more still
		}
		up = j
		if !known {
			break
		}
	}
	return up
}

// rsAll: every quality for restreamers (the channel's option)
func (h *Hub) rsAll() bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.cfg.Tracks.RsAll
}

// appAll: every quality for apps (the channel's option)
func (h *Hub) appAll() bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.cfg.Tracks.AppAll
}

func (h *Hub) adaptiveOn() bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.cfg.Tracks.Adaptive
}

func (d *dashSession) abrStats() map[string]any {
	if !d.abrOn.Load() {
		return nil
	}
	m := map[string]any{"switches": d.abrSwitches.Load(), "playing": d.abrPlay.Load()}
	if e, ok := d.bw.estimate(); ok {
		m["estimate_kbps"] = int64(e / 1000)
	}
	m["wait_ms"] = d.bw.waitPerSeg().Milliseconds()
	return m
}
