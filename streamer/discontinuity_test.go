package main

import (
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

// segFeed: n seconds of tsGen stream into a segmenter (one keyframe per second)
func segFeed(s *Segmenter, g *tsGen, base *int64, n int) {
	for i := 0; i < n; i++ {
		b := g.second(20000)
		s.feed(b, *base)
		*base += int64(len(b))
	}
}

func discCount(pl string) int { return strings.Count(pl, "#EXT-X-DISCONTINUITY\n") }

func discSeqOf(pl string) int {
	var n int
	if i := strings.Index(pl, "#EXT-X-DISCONTINUITY-SEQUENCE:"); i >= 0 {
		fmt.Sscanf(pl[i+len("#EXT-X-DISCONTINUITY-SEQUENCE:"):], "%d", &n)
	}
	return n
}

// a clock that jumps (backwards: an encoder restarted; ahead more than 10 s) ends the segment and marks the next one
func TestSegClockJumpMarked(t *testing.T) {
	testSettings(t, func(st *Settings) { st.HLSSegment, st.HLSList = 2, 30 })
	s, g, base := newSegmenter(), &tsGen{pts: 5_000_000}, int64(0)
	segFeed(s, g, &base, 10)
	if n := discCount(s.playlist("")); n != 0 {
		t.Fatalf("%d discontinuities before any jump", n)
	}
	g.pts = 90000 // the encoder restarted
	segFeed(s, g, &base, 10)
	if n := discCount(s.playlist("")); n != 1 {
		t.Fatalf("%d discontinuities after a jump backwards, want 1:\n%s", n, s.playlist(""))
	}
	g.pts += 60 * 90000 // a minute ahead
	segFeed(s, g, &base, 10)
	pl := s.playlist("")
	if n := discCount(pl); n != 2 {
		t.Fatalf("%d discontinuities after a jump ahead, want 2:\n%s", n, pl)
	}
	for _, l := range strings.Split(pl, "\n") {
		var d float64
		if _, err := fmt.Sscanf(l, "#EXTINF:%f,", &d); err == nil && d > 2.1 {
			t.Fatalf("segment of %.3f s: two timelines in one segment?\n%s", d, pl)
		}
	}
}

// a clock that wraps (33 bits, every 26.5 h) or a segment a few seconds late is no discontinuity
func TestSegClockWrapNotMarked(t *testing.T) {
	testSettings(t, func(st *Settings) { st.HLSSegment, st.HLSList = 2, 30 })
	s, g, base := newSegmenter(), &tsGen{pts: 1<<33 - 5*90000}, int64(0)
	segFeed(s, g, &base, 10) // through the wrap
	g.pts += 6 * 90000       // 6 s lost (a skipped source segment)
	segFeed(s, g, &base, 6)
	if n := discCount(s.playlist("")); n != 0 {
		t.Fatalf("%d discontinuities for a wrap and a 6 s gap:\n%s", n, s.playlist(""))
	}
}

// B-frames: the PTS goes back a few frames, no discontinuity
func TestSegReorderNotMarked(t *testing.T) {
	testSettings(t, func(st *Settings) { st.HLSSegment, st.HLSList = 2, 30 })
	s, g, base := newSegmenter(), &tsGen{}, int64(0)
	pts := int64(900000)
	for f := 0; f < 250; f++ { // 10 s at 25 frames/s: I P B B (display order I B B P)
		var p int64
		switch f % 4 {
		case 0:
			p = pts
		case 1:
			p = pts + 3*3600
		default:
			p = pts + int64(f%4-1)*3600
		}
		b := g.pkt(0x100, true, f%25 == 0, p)
		if f == 0 {
			b = append(append(g.pkt(0, true, false, -1), g.pkt(0x1000, true, false, -1)...), b...)
		}
		s.feed(b, base)
		base += int64(len(b))
		if f%4 == 3 {
			pts += 4 * 3600
		}
	}
	if n := discCount(s.playlist("")); n != 0 || s.count() == 0 {
		t.Fatalf("%d discontinuities, %d segments", n, s.count())
	}
}

// EXT-X-DISCONTINUITY-SEQUENCE counts the discontinuities before the first listed segment, kept segments included
func TestSegDiscontinuitySequence(t *testing.T) {
	testSettings(t, func(st *Settings) { st.HLSSegment, st.HLSList = 2, 3 })
	s, g, base := newSegmenter(), &tsGen{pts: 900000}, int64(0)
	segFeed(s, g, &base, 6)
	s.discontinuity()
	segFeed(s, g, &base, 3)
	pl := s.playlist("")
	if discCount(pl) != 1 || discSeqOf(pl) != 0 {
		t.Fatalf("listed: want the tag and sequence 0:\n%s", pl)
	}
	segFeed(s, g, &base, 8) // the marked segment leaves the list (still kept a while)
	pl = s.playlist("")
	if discCount(pl) != 0 || discSeqOf(pl) != 1 {
		t.Fatalf("gone from the list: want no tag and sequence 1:\n%s", pl)
	}
	segFeed(s, g, &base, 20) // and from memory
	if pl = s.playlist(""); discSeqOf(pl) != 1 {
		t.Fatalf("dropped: want sequence 1:\n%s", pl)
	}
}

// the source's EXT-X-DISCONTINUITY reaches our HLS output (its timestamps here do not even jump)
func TestHLSSourceDiscontinuityPassed(t *testing.T) {
	if testing.Short() {
		t.Skip("real time")
	}
	testSettings(t, func(st *Settings) { st.StallTimeout, st.HLSSegment, st.HLSList = 15, 2, 30 })
	o, srv := newHLSOrigin(t, nil)
	o.discAt = 8
	h := getHub(990611, Content{Sources: []string{srv.URL + "/live.m3u8"}, Enabled: true, AlwaysOn: true})
	defer stopHub(990611, true)
	h.seg.playlist("") // watched in HLS: its segments are kept
	if !o.waitServed(12, 60*time.Second) {
		t.Fatal("never got past the discontinuity")
	}
	time.Sleep(3 * time.Second)
	pl := h.seg.playlist("")
	t.Logf("RESULT output playlist after the source's discontinuity: %d EXT-X-DISCONTINUITY, sequence %d", discCount(pl), discSeqOf(pl))
	if discCount(pl)+discSeqOf(pl) != 1 {
		t.Fatalf("want 1 discontinuity in:\n%s", pl)
	}
}

// MPEG-TS whose packets are 192 bytes (M2TS: a 4-byte timestamp before each) or 204 (16 Reed-Solomon bytes after
// each) plays: the viewers get the 188-byte packets, none lost
func TestTSPacketSizes(t *testing.T) {
	if testing.Short() {
		t.Skip("real time")
	}
	testSettings(t, func(*Settings) {})
	for k, size := range []int{192, 204} {
		t.Run(fmt.Sprint(size), func(t *testing.T) {
			g := &tsGen{}
			src := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				w.Header().Set("Content-Type", "video/mp2t")
				for i := 0; i < 100 && r.Context().Err() == nil; i++ {
					b := g.second(250000)
					var out []byte
					for j := 0; j < len(b); j += 188 {
						switch size {
						case 192:
							out = append(append(out, 0x1C, byte(i), byte(j>>8), byte(j)), b[j:j+188]...) // copy bits + arrival time
						case 204:
							out = append(append(out, b[j:j+188]...), make([]byte, 16)...)
						}
					}
					if _, err := w.Write(out); err != nil {
						return
					}
					w.(http.Flusher).Flush()
					time.Sleep(100 * time.Millisecond)
				}
			}))
			defer src.Close()
			id := int64(990613 + k)
			h := getHub(id, Content{Sources: []string{src.URL}, Enabled: true, AlwaysOn: true})
			defer stopHub(id, true)
			edge := liveEdge(h)
			defer edge.Close()
			resp, _ := edgeFirst(t, edge.URL)
			defer resp.Body.Close()
			if resp.Header.Get("X-Live") != "live" {
				t.Fatalf("not live: %q (status %s)", resp.Header.Get("X-Live"), h.status())
			}
			buf := make([]byte, 0, 1<<20)
			chunk := make([]byte, 64<<10)
			for t0 := time.Now(); time.Since(t0) < 3*time.Second && len(buf) < 600000; {
				n, err := resp.Body.Read(chunk)
				buf = append(buf, chunk[:n]...)
				if err != nil {
					break
				}
			}
			buf = buf[:len(buf)/188*188]
			last := int64(-1)
			breaks, bad := pktNums(buf, &last)
			t.Logf("RESULT %d-byte packets: %d bytes out, %d breaks, aligned %v, %d HLS segments", size, len(buf), breaks, !bad, h.seg.count())
			if bad || breaks > 0 || len(buf) < 188*100 {
				t.Fatalf("%d bytes, %d breaks, bad %v", len(buf), breaks, bad)
			}
		})
	}
}

// the sniffer sees TS of every packet size
func TestSniffTSSizes(t *testing.T) {
	g := &tsGen{}
	b := g.second(20000)
	for _, size := range []int{188, 192, 204} {
		var out []byte
		for j := 0; j < len(b); j += 188 {
			switch size {
			case 188:
				out = append(out, b[j:j+188]...)
			case 192:
				out = append(append(out, 0, 0, 0, 0), b[j:j+188]...)
			case 204:
				out = append(append(out, b[j:j+188]...), make([]byte, 16)...)
			}
		}
		if got := sniffHead(out[:1024]); got != "ts" {
			t.Fatalf("%d: sniffed %q", size, got)
		}
		if st, i := tsStep(out); st != size || i != map[int]int{188: 0, 192: 4, 204: 0}[size] {
			t.Fatalf("%d: tsStep %d at %d", size, st, i)
		}
	}
	if st, _ := tsStep([]byte(strings.Repeat("not a stream ", 500))); st != 0 {
		t.Fatal("text taken for TS")
	}
}
