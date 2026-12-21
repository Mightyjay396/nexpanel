package main

import (
	"sync"
	"sync/atomic"
	"time"
)

// HLS sources read at native speed, like XC VM's "read native" for HLS (ffmpeg -re -readrate_catchup 1.5): a segment
// goes to the viewers, restreamers and child servers at the pace it plays, instead of at once then nothing until the
// next one (10 s segments: 7 to 18 s without a byte, a restreamer or a child server drops the channel). About 1.5
// segments are held back so the next one is there before this one has played; what comes late goes out at 1.5x.

const (
	paceCatchup = 1.5
	paceStep    = 0.04 // media seconds per write at least (PCR every 20-100 ms)
	paceLinear  = 0.1  // a segment without PCR: spread over its duration in steps of this
	paceMaxMem  = 96 << 20
)

// paceReserve: how far behind what was downloaded the output plays: a segment, half of one (its playlist is asked
// every half target duration) and 3 s for the download
func paceReserve(target int) float64 {
	return min(max(1.5*float64(max(target, 1))+3, 4), 30)
}

type paceChunk struct {
	b    []byte
	pm   float64 // media time (s) on the pacer's own clock, continuous across the source's jumps
	disc bool    // the source's next timeline starts here
}

type hlsPacer struct {
	out             func(paceChunk)
	reserve, target float64
	burst           float64 // media sent at once when it starts: what it has beyond the reserve
	mu              sync.Mutex
	q               []paceChunk
	more, quit      chan struct{}
	done            chan struct{}
	// pushing side (the pull's goroutine)
	pm     float64
	pcr    int64 // last PCR base (90 kHz) of pcrPID, -1: none
	pcrPID int
	pushed atomic.Int64 // media ms pushed, for the stats
	sent   atomic.Int64 // media ms released
	bytes  atomic.Int64
	// releasing side (its goroutine)
	anchored         bool
	wall0            time.Time
	pm0, free        float64
	lastWall         time.Time
	lastPm           float64
	catchups, misses atomic.Int64
}

func newHLSPacer(out func(paceChunk), target int, burst float64) *hlsPacer {
	p := &hlsPacer{out: out, reserve: paceReserve(target), target: float64(max(target, 1)), burst: burst, pcr: -1, pcrPID: -1,
		more: make(chan struct{}, 1), quit: make(chan struct{}), done: make(chan struct{})}
	go p.run()
	return p
}

// hubPacer: the hub's output, with the segmenter told of the source's discontinuities in their place
func (h *Hub) hubPacer(target int, burst float64) *hlsPacer {
	return newHLSPacer(func(c paceChunk) {
		if c.disc && h.logo.Load() == nil {
			h.seg.discontinuity()
		}
		h.feed(c.b)
	}, target, burst)
}

func pcrOf(pkt []byte) (int64, bool) {
	if pkt[3]&0x20 == 0 || pkt[4] < 7 || pkt[5]&0x10 == 0 {
		return 0, false
	}
	return int64(pkt[6])<<25 | int64(pkt[7])<<17 | int64(pkt[8])<<9 | int64(pkt[9])<<1 | int64(pkt[10])>>7, true
}

// push cuts a segment (whole TS packets) into timed pieces: at its PCR, else spread over its duration
func (p *hlsPacer) push(b []byte, dur time.Duration, disc bool) {
	if len(b) < 188 {
		return
	}
	pid, other := -1, -1
	for i := 0; i+188 <= len(b); i += 188 {
		if _, ok := pcrOf(b[i : i+188]); ok {
			q := int(b[i+1]&0x1f)<<8 | int(b[i+2])
			if q == p.pcrPID {
				pid = q
				break
			}
			if other < 0 {
				other = q
			}
		}
	}
	if pid < 0 && other >= 0 { // another programme clock: followed from here, without a jump
		pid, p.pcrPID, p.pcr = other, other, -1
	}
	var cs []paceChunk
	if pid < 0 {
		n := max(1, int(dur.Seconds()/paceLinear))
		step := (len(b)/188 + n - 1) / n * 188
		d := dur.Seconds() / float64(n)
		for i := 0; i < len(b); i += step {
			cs = append(cs, paceChunk{b: b[i:min(i+step, len(b))], pm: p.pm})
			p.pm += d
		}
	} else {
		start, at := 0, p.pm
		for i := 0; i+188 <= len(b); i += 188 {
			pkt := b[i : i+188]
			if int(pkt[1]&0x1f)<<8|int(pkt[2]) != pid {
				continue
			}
			v, ok := pcrOf(pkt)
			if !ok {
				continue
			}
			if p.pcr >= 0 {
				d := (v - p.pcr) & (1<<33 - 1)
				if d >= 1<<32 {
					d -= 1 << 33
				}
				if s := float64(d) / 90000; s >= 0 && s <= 2 {
					p.pm += s
				} else {
					p.pm += paceStep // the source's clock jumped: on without a pause or a rush
				}
			}
			p.pcr = v
			if p.pm-at >= paceStep-1e-6 && i > start {
				cs = append(cs, paceChunk{b: b[start:i], pm: at})
				start, at = i, p.pm
			}
		}
		cs = append(cs, paceChunk{b: b[start:], pm: at})
	}
	cs[0].disc = disc
	p.mu.Lock()
	p.q = append(p.q, cs...)
	p.mu.Unlock()
	p.pushed.Store(int64(p.pm * 1000))
	p.bytes.Add(int64(len(b)))
	select {
	case p.more <- struct{}{}:
	default:
	}
}

// when: the time chunk c goes out (now: at once)
func (p *hlsPacer) when(c paceChunk, now time.Time) time.Time {
	if !p.anchored {
		p.anchored, p.wall0, p.pm0, p.lastWall, p.lastPm = true, now, c.pm+p.burst, now, c.pm
		p.free = p.pm0
	}
	if c.pm < p.free || p.bytes.Load() > paceMaxMem {
		return now
	}
	ahead := float64(p.pushed.Load())/1000 - c.pm
	due := p.wall0.Add(secs(c.pm - p.pm0))
	switch {
	case now.Sub(due) > secs(p.reserve+p.target):
		// the source lost more than the reserve and a segment: on time from here
		p.wall0, p.pm0, due = now, c.pm, now
		p.misses.Add(1)
	case ahead > p.reserve+2*p.target && due.After(now):
		// held too far behind (the source sent a backlog): catches up at 1.5x
		p.wall0, p.pm0, due = now, c.pm, now
		p.catchups.Add(1)
	}
	at := p.lastWall.Add(secs((c.pm - p.lastPm) / paceCatchup)) // never faster than 1.5x
	if due.After(at) {
		at = due
	}
	return at
}

func secs(s float64) time.Duration { return time.Duration(s * float64(time.Second)) }

func (p *hlsPacer) run() {
	defer close(p.done)
	var t *time.Timer
	for {
		p.mu.Lock()
		if len(p.q) == 0 {
			p.mu.Unlock()
			select {
			case <-p.more:
				continue
			case <-p.quit:
				return
			}
		}
		c := p.q[0]
		p.mu.Unlock()
		now := time.Now()
		at := p.when(c, now)
		if d := at.Sub(now); d > 2*time.Millisecond {
			if t == nil {
				t = time.NewTimer(d)
			} else {
				t.Reset(d)
			}
			select {
			case <-t.C:
			case <-p.quit:
				t.Stop()
				return
			}
		}
		p.release(c, time.Now()) // what came late is limited to 1.5x from when it goes out
	}
}

func (p *hlsPacer) release(c paceChunk, at time.Time) {
	p.mu.Lock()
	p.q[0] = paceChunk{}
	p.q = p.q[1:]
	p.mu.Unlock()
	p.lastWall, p.lastPm = at, c.pm
	p.sent.Store(int64(c.pm * 1000))
	p.bytes.Add(-int64(len(c.b)))
	p.out(c)
}

// close: what is held goes out at once (the pull ended: the viewers keep it while the channel reconnects)
func (p *hlsPacer) close() {
	close(p.quit)
	<-p.done
	now := time.Now()
	for {
		p.mu.Lock()
		if len(p.q) == 0 {
			p.mu.Unlock()
			return
		}
		c := p.q[0]
		p.mu.Unlock()
		p.release(c, now)
	}
}

func (p *hlsPacer) stats() map[string]any {
	return map[string]any{"reserve_s": p.reserve, "ahead_s": float64(p.pushed.Load()-p.sent.Load()) / 1000,
		"catchups": p.catchups.Load(), "late": p.misses.Load()}
}
