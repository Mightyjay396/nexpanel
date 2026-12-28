package main

import (
	"fmt"
	"math"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

type segment struct {
	seq  int64
	dur  float64
	disc bool
	buf  *segBuf
}

// segment memory is reused: a segment goes back to the pool once it left the HLS list and nobody still sends,
// archives or records it (one reference each)
type segBuf struct {
	b    []byte
	refs atomic.Int32
}

func (s *segBuf) ref() { s.refs.Add(1) }

func (s *segBuf) unref() {
	if s.refs.Add(-1) == 0 {
		putSegMem(s.b)
	}
}

// size classes 256 KB .. 32 MB
var (
	segPools  [8]sync.Pool
	segReused atomic.Int64
)

func segClass(n int) int {
	c := 0
	for c < len(segPools)-1 && (256<<10)<<c < n {
		c++
	}
	return c
}

func getSegMem(n int) []byte {
	c := segClass(n)
	if (256<<10)<<c < n {
		return make([]byte, 0, n)
	}
	if p, ok := segPools[c].Get().(*[]byte); ok {
		segReused.Add(1)
		return (*p)[:0]
	}
	return make([]byte, 0, (256<<10)<<c)
}

func putSegMem(b []byte) {
	c := segClass(cap(b))
	if cap(b) == (256<<10)<<c {
		b = b[:0]
		segPools[c].Put(&b)
	}
}

// Segmenter cuts the live TS into HLS segments on keyframes (random access indicator), using PTS for durations.
type Segmenter struct {
	mu       sync.Mutex
	pat, pmt []byte
	pmtPID   int
	vidPID   int
	ptsPID   int
	cur      []byte
	curPTS   int64
	lastTS   int64 // the last PTS of ptsPID (-1: none since the last break): a jump from it is a discontinuity
	curWall  time.Time
	segs     []segment
	nextSeq  int64
	discSeq  int64
	disc     bool
	keyOff   int64
	keys     []keyMark
	onSeg    func(seg *segBuf, start time.Time)
	lastLen  int
	hlsAt    atomic.Int64
	ptsAt    atomic.Int64 // 1 + the newest PTS sent (90 kHz), 0: none yet
}

type keyMark struct {
	off int64
	t   time.Time
}

// keyBefore returns the oldest keyframe offset younger than sec seconds and not older than minOff (0 if none)
func (s *Segmenter) keyBefore(sec int, minOff int64) int64 {
	s.mu.Lock()
	defer s.mu.Unlock()
	lim := time.Now().Add(-time.Duration(sec) * time.Second)
	for _, k := range s.keys {
		if k.off >= minOff && !k.t.Before(lim) {
			return k.off
		}
	}
	return 0
}

func newSegmenter() *Segmenter {
	return &Segmenter{pmtPID: -1, vidPID: -1, ptsPID: -1, curPTS: -1, lastTS: -1}
}

func (s *Segmenter) reset() {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.cur != nil {
		putSegMem(s.cur)
	}
	s.cur = nil
	s.curPTS, s.lastTS = -1, -1
	s.pmtPID, s.vidPID, s.ptsPID = -1, -1, -1
	s.pat, s.pmt = nil, nil
	s.keys = nil
	s.disc = len(s.segs) > 0
}

// discontinuity: what follows is on another timeline (the source's EXT-X-DISCONTINUITY): the segment being cut ends
// here and the next one is marked (RFC 8216 4.3.2.3)
func (s *Segmenter) discontinuity() {
	s.mu.Lock()
	defer s.mu.Unlock()
	if len(s.cur) > 0 {
		s.finish(s.curDur(s.lastTS))
	}
	s.disc = len(s.segs) > 0
	s.lastTS = -1
}

// tsJump: from PTS last to pts the clock jumped (an encoder that restarted, another programme's clock): backwards more
// than 2 s (more than B-frames reorder) or ahead more than 10 s (ffmpeg's dts_delta_threshold); the 33-bit wrap is none
func tsJump(pts, last int64) bool {
	d := (pts - last) & (1<<33 - 1)
	if d >= 1<<32 {
		d -= 1 << 33
	}
	return d < -2*90000 || d > 10*90000
}

// seqs / seed: HLS numbering continued across an engine handover (higher numbers, discontinuity)
func (s *Segmenter) seqs() (int64, int64) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.nextSeq, s.discSeq
}

func (s *Segmenter) seed(next, disc int64) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.nextSeq, s.discSeq, s.disc = max(s.nextSeq, next), max(s.discSeq, disc), true
}

func (s *Segmenter) lastKeyOff() int64 {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.keyOff
}

func (s *Segmenter) header() []byte {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append(append([]byte{}, s.pat...), s.pmt...)
}

// lastPTS: the newest PTS sent, -1 before the first one
func (s *Segmenter) lastPTS() int64 { return s.ptsAt.Load() - 1 }

func pesPTS(pkt []byte, afc byte) (int64, bool) {
	i := 4
	if afc&2 != 0 {
		i += 1 + int(pkt[4])
	}
	if afc&1 == 0 || i+14 > len(pkt) {
		return 0, false
	}
	pl := pkt[i:]
	if pl[0] != 0 || pl[1] != 0 || pl[2] != 1 || pl[7]&0x80 == 0 {
		return 0, false
	}
	p := pl[9:14]
	return int64(p[0]>>1&7)<<30 | int64(p[1])<<22 | int64(p[2]>>1)<<15 | int64(p[3])<<7 | int64(p[4]>>1), true
}

func (s *Segmenter) feed(p []byte, base int64) {
	target := float64(cfg().HLSSegment)
	s.mu.Lock()
	defer s.mu.Unlock()
	for i := 0; i+188 <= len(p); i += 188 {
		pkt := p[i : i+188]
		pid := int(pkt[1]&0x1f)<<8 | int(pkt[2])
		pusi := pkt[1]&0x40 != 0
		afc := pkt[3] >> 4 & 3
		rai := afc&2 != 0 && pkt[4] > 0 && pkt[5]&0x40 != 0
		if pid == 0 && pusi {
			s.pat = append(s.pat[:0], pkt...)
			ptr := 5 + int(pkt[4])
			if ptr+12 <= 188 {
				secLen := int(pkt[ptr+1]&0x0f)<<8 | int(pkt[ptr+2])
				for j := ptr + 8; j+4 <= ptr+3+secLen-4 && j+4 <= 188; j += 4 {
					if prog := int(pkt[j])<<8 | int(pkt[j+1]); prog != 0 {
						s.pmtPID = int(pkt[j+2]&0x1f)<<8 | int(pkt[j+3])
						break
					}
				}
			}
		}
		if pid == s.pmtPID && pusi {
			s.pmt = append(s.pmt[:0], pkt...)
		}
		if rai && s.vidPID < 0 && pid != 0 && pid != s.pmtPID {
			s.vidPID = pid
		}
		var pts int64 = -1
		if pusi {
			if v, ok := pesPTS(pkt, afc); ok {
				if s.ptsPID < 0 || (s.vidPID >= 0 && s.ptsPID != s.vidPID && pid == s.vidPID) {
					s.ptsPID = pid
				}
				if pid == s.ptsPID {
					pts = v
					s.ptsAt.Store(v + 1)
				}
			}
		}
		if pts >= 0 {
			// the clock jumped: the segment ends before it and the next is marked a discontinuity, like ffmpeg (which
			// XC VM goes through) makes the jump harmless to the players
			if s.lastTS >= 0 && tsJump(pts, s.lastTS) && len(s.cur) > 0 {
				s.finish(s.curDur(s.lastTS))
				s.disc = true
			}
			s.lastTS = pts
		}
		cut := (rai && pid == s.vidPID) || (s.vidPID < 0 && pid == 0 && pusi)
		if cut {
			if rai {
				s.keyOff = base + int64(i)
				s.keys = append(s.keys, keyMark{s.keyOff, time.Now()})
				if len(s.keys) > 256 {
					s.keys = s.keys[len(s.keys)-256:]
				}
			}
			if len(s.cur) > 0 {
				d := s.curDur(pts)
				if d >= target || len(s.cur) > 24<<20 {
					s.finish(d)
				}
			}
		}
		if len(s.cur) == 0 {
			if s.cur == nil {
				s.cur = getSegMem(s.lastLen + s.lastLen/8)
			}
			s.cur = append(s.cur, s.pat...)
			if pid != s.pmtPID {
				s.cur = append(s.cur, s.pmt...)
			}
			s.curPTS = -1
			s.curWall = time.Now()
		}
		if pts >= 0 && s.curPTS < 0 {
			s.curPTS = pts
		}
		s.cur = append(s.cur, pkt...)
	}
}

func (s *Segmenter) curDur(pts int64) float64 {
	if pts >= 0 && s.curPTS >= 0 {
		d := float64((pts-s.curPTS)&0x1FFFFFFFF) / 90000
		if d > 0 && d < 60 {
			return d
		}
	}
	return time.Since(s.curWall).Seconds()
}

func (s *Segmenter) finish(d float64) {
	sb := &segBuf{b: s.cur}
	sb.refs.Store(1)
	s.segs = append(s.segs, segment{seq: s.nextSeq, dur: d, disc: s.disc, buf: sb})
	if s.onSeg != nil {
		s.onSeg(sb, s.curWall)
	}
	s.disc = false
	s.nextSeq++
	s.lastLen = len(s.cur)
	s.cur = nil
	keep := max(8, cfg().HLSList+3)
	if time.Now().Unix()-s.hlsAt.Load() > 600 {
		keep = 3 // nobody watches this channel in HLS: just enough for an instant first playlist
	}
	for len(s.segs) > keep {
		if s.segs[0].disc {
			s.discSeq++
		}
		s.segs[0].buf.unref()
		s.segs[0] = segment{}
		s.segs = s.segs[1:]
	}
}

// release gives the segments back when the channel stops
func (s *Segmenter) release() {
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, g := range s.segs {
		g.buf.unref()
	}
	s.segs = nil
}

// bytes: RAM of the HLS segments kept (and the one being cut)
func (s *Segmenter) bytes() int64 {
	s.mu.Lock()
	defer s.mu.Unlock()
	n := int64(cap(s.cur))
	for _, g := range s.segs {
		n += int64(cap(g.buf.b))
	}
	return n
}

func (s *Segmenter) count() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return len(s.segs)
}

// get returns the segment with a reference the caller gives back with unref
func (s *Segmenter) get(seq int64) *segBuf {
	b, _ := s.getDur(seq)
	return b
}

// getDur: get, and the segment's length in seconds
func (s *Segmenter) getDur(seq int64) (*segBuf, float64) {
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, g := range s.segs {
		if g.seq == seq {
			g.buf.ref()
			return g.buf, g.dur
		}
	}
	return nil, 0
}

func (s *Segmenter) playlist(prefix string) string {
	s.hlsAt.Store(time.Now().Unix())
	s.mu.Lock()
	defer s.mu.Unlock()
	segs := s.segs
	if n := cfg().HLSList; len(segs) > n {
		segs = segs[len(segs)-n:]
	}
	maxd := 1.0
	for _, g := range segs {
		maxd = math.Max(maxd, g.dur)
	}
	var b strings.Builder
	b.WriteString("#EXTM3U\n#EXT-X-VERSION:3\n")
	fmt.Fprintf(&b, "#EXT-X-TARGETDURATION:%d\n", int(math.Ceil(maxd)))
	if len(segs) > 0 {
		fmt.Fprintf(&b, "#EXT-X-MEDIA-SEQUENCE:%d\n", segs[0].seq)
	}
	// the discontinuities before the first listed segment (RFC 8216 4.3.3.3): the ones gone, and the kept ones not listed
	dseq := s.discSeq
	for _, g := range s.segs[:len(s.segs)-len(segs)] {
		if g.disc {
			dseq++
		}
	}
	fmt.Fprintf(&b, "#EXT-X-DISCONTINUITY-SEQUENCE:%d\n", dseq)
	for _, g := range segs {
		if g.disc {
			b.WriteString("#EXT-X-DISCONTINUITY\n")
		}
		fmt.Fprintf(&b, "#EXTINF:%.3f,\n%s%d.ts\n", g.dur, prefix, g.seq)
	}
	return b.String()
}
