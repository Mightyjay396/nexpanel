package main

import (
	"fmt"
	"math"
	"math/rand"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

// one HLS segment of one rendition as a player reads it
type seenSeg struct {
	seq, disc  int64
	pdt        time.Time
	start, dur int64
}

// readMedia: the segments of a media playlist, each with its discontinuity number (sequence + tags before it)
func readMedia(t *testing.T, pl string) []seenSeg {
	t.Helper()
	var out []seenSeg
	var mseq, dseq int64 = -1, -1
	var pdt time.Time
	var dur float64
	for _, ln := range strings.Split(pl, "\n") {
		switch {
		case strings.HasPrefix(ln, "#EXTINF:"):
			fmt.Sscanf(ln, "#EXTINF:%f,", &dur)
		case strings.HasPrefix(ln, "#EXT-X-MEDIA-SEQUENCE:"):
			fmt.Sscanf(ln, "#EXT-X-MEDIA-SEQUENCE:%d", &mseq)
		case strings.HasPrefix(ln, "#EXT-X-DISCONTINUITY-SEQUENCE:"):
			fmt.Sscanf(ln, "#EXT-X-DISCONTINUITY-SEQUENCE:%d", &dseq)
		case ln == "#EXT-X-DISCONTINUITY":
			dseq++
		case strings.HasPrefix(ln, "#EXT-X-PROGRAM-DATE-TIME:"):
			var err error
			if pdt, err = time.Parse("2006-01-02T15:04:05.000Z", strings.TrimPrefix(ln, "#EXT-X-PROGRAM-DATE-TIME:")); err != nil {
				t.Fatalf("date %q: %v", ln, err)
			}
		case ln != "" && !strings.HasPrefix(ln, "#"):
			var n, st int64
			name := ln[strings.LastIndex(ln, "/")+1:]
			fmt.Sscanf(name, "%d_%d", &n, &st)
			if mseq < 0 || dseq < 0 || pdt.IsZero() {
				t.Fatalf("segment %s without media sequence, discontinuity sequence or date:\n%s", name, pl)
			}
			if n != mseq+int64(len(out)) {
				t.Fatalf("segment %s numbered %d, its place says %d:\n%s", name, n, mseq+int64(len(out)), pl)
			}
			out = append(out, seenSeg{n, dseq, pdt, st, int64(dur*90000 + 0.5)})
			pdt = time.Time{}
		}
	}
	return out
}

// keep: the segments of a playlist into seen (a segment seen again must not have moved)
func keep(t *testing.T, name string, seen map[int64]seenSeg, pl string) {
	t.Helper()
	var last *seenSeg
	for _, g := range readMedia(t, pl) {
		if old, ok := seen[g.start]; ok && (old.seq != g.seq || old.disc != g.disc || !old.pdt.Equal(g.pdt)) {
			t.Fatalf("%s segment at %d moved: %+v -> %+v", name, g.start, old, g)
		}
		if last != nil && g.disc < last.disc {
			t.Fatalf("%s discontinuity number went down: %+v -> %+v", name, *last, g)
		}
		seen[g.start] = g
		last = &g
	}
}

// checkAligned: each segment of a rendition has the discontinuity number and the date of the video at its middle;
// how many were compared, the highest number
func checkAligned(t *testing.T, name string, video, other map[int64]seenSeg) (int, int64) {
	t.Helper()
	n, top := 0, int64(0)
	for _, g := range other {
		mid := g.start + g.dur/2
		var v seenSeg
		ok := false
		for _, x := range video {
			if x.start <= mid && mid < x.start+x.dur {
				v, ok = x, true
				break
			}
		}
		if !ok {
			continue
		}
		n++
		top = max(top, g.disc)
		if g.disc != v.disc {
			t.Errorf("%s segment at %.3f s: discontinuity %d, the video's at that time %d", name, float64(g.start)/90000, g.disc, v.disc)
		}
		if d := g.pdt.Sub(v.pdt) - time.Duration(g.start-v.start)*time.Second/90000; d > time.Millisecond || d < -time.Millisecond {
			t.Errorf("%s segment at %.3f s: date %v, the video's gives %v", name, float64(g.start)/90000, g.pdt, v.pdt.Add(time.Duration(g.start-v.start)*time.Second/90000))
		}
	}
	return n, top
}

// pieces of one rendition: every dur ticks from `from` to `to`, minus [holeFrom, holeTo)
func mkLine(r *dashRep, from, to, dur, holeFrom, holeTo int64) []piece {
	var l []piece
	for s := from; s+dur <= to; s += dur {
		if s+dur > holeFrom && s < holeTo {
			continue
		}
		l = append(l, piece{rep: r, start: s, end: s + dur})
	}
	return l
}

func window(l []piece, from, to int64) []piece {
	var out []piece
	for _, pc := range l {
		if pc.start >= from && pc.start < to {
			out = append(out, pc)
		}
	}
	return out
}

// the ADDIK case: the main video changes quality twice (other init: a discontinuity in the video only, before),
// the sound has 2.016 s segments against 2.002 s, a 7 s hole of its own, subtitles of 6 s, then the source restarts on
// an earlier timeline. Players read the renditions in any order, one may be asked for late: for the same time every
// rendition announces the same discontinuity number and the same date, and numbers never move.
func TestHLSRenditionsAligned(t *testing.T) {
	const s = 90000
	rep := func(init string) *dashRep { return &dashRep{initURL: init, mediaTpl: "x", base: "http://s/"} }
	va, vb, aa, tx, vc, ac := rep("v1080"), rep("v720"), rep("a"), rep("t"), rep("v-backup"), rep("a-backup")
	vd, ad, td := int64(180180), int64(181440), int64(6*s)
	t0 := int64(1797345600) * s
	video := mkLine(va, t0, t0+300*s, vd, 0, 0)
	for i := range video {
		if st := video[i].start; st >= t0+100*s && st < t0+160*s {
			video[i].rep = vb // the channel's video quality changed, then went back
		}
	}
	audio := mkLine(aa, t0+1234, t0+300*s, ad, t0+200*s, t0+207*s)
	text := mkLine(tx, t0, t0+300*s, td, 0, 0)
	b0 := t0 - 3600*s // the backup source: an earlier timeline
	bvideo, baudio, btext := mkLine(vc, b0, b0+120*s, vd, 0, 0), mkLine(ac, b0+900, b0+120*s, ad, 0, 0), mkLine(tx, b0, b0+120*s, td, 0, 0)

	h := &Hub{}
	ds := &dashSession{lines: map[string][]piece{}, live: true}
	sv, sa, st := slot{kind: "video"}, slot{kind: "audio", id: "fr:ac3:"}, slot{kind: "text", id: "fr"}
	seen := map[string]map[int64]seenSeg{}
	rnd := rand.New(rand.NewSource(7))
	read := func(sl slot) {
		rec := httptest.NewRecorder()
		serveDashMedia(rec, h, sl, ds)
		if seen[sl.key()] == nil {
			seen[sl.key()] = map[int64]seenSeg{}
		}
		keep(t, sl.key(), seen[sl.key()], rec.Body.String())
	}
	play := func(v, a, x []piece, from, to, videoFrom, textFrom int64) {
		for lim := from; lim <= to; lim += s {
			// the manifest: the last 60 s and 6 s ahead of what the output reached (lim)
			ds.mu.Lock()
			ds.lines[sv.key()], ds.lines[sa.key()], ds.lines[st.key()] = window(v, lim-60*s, lim+6*s), window(a, lim-60*s, lim+6*s), window(x, lim-60*s, lim+6*s)
			ds.gen++
			ds.linesGen = ds.gen
			ds.mu.Unlock()
			h.dashPos.Store(lim)
			order := []slot{sv, sa, st}
			rnd.Shuffle(len(order), func(i, j int) { order[i], order[j] = order[j], order[i] })
			for _, sl := range order {
				if sl == sv && lim < videoFrom {
					continue // at first an app reads only the sound (the video's numbers are made for it)
				}
				if sl == st && lim < textFrom {
					continue // the subtitles are asked for late
				}
				read(sl)
			}
		}
	}
	play(video, audio, text, t0+20*s, t0+290*s, t0+40*s, t0+150*s)
	play(bvideo, baudio, btext, b0+20*s, b0+110*s, b0, b0)

	vs := seen[sv.key()]
	maxDisc := int64(0)
	for _, sl := range []slot{sa, st} {
		n, top := checkAligned(t, sl.key(), vs, seen[sl.key()])
		if n < 20 {
			t.Fatalf("%s: only %d segments compared", sl.key(), n)
		}
		maxDisc = max(maxDisc, top)
	}
	// the quality change, back, the restart (the sound's own hole is not one: the video goes on)
	if maxDisc != 3 {
		t.Errorf("discontinuity numbers up to %d, want 3", maxDisc)
	}
	t.Logf("RESULT %d video, %d audio, %d subtitle segments seen; discontinuity numbers up to %d, the same in every rendition at the same time", len(vs), len(seen[sa.key()]), len(seen[st.key()]), maxDisc)
}

// a radio (no video): the sound is the reference, a second sound follows it
func TestHLSRadioReference(t *testing.T) {
	const s = 90000
	h := &Hub{}
	a, b := &dashRep{initURL: "a"}, &dashRep{initURL: "b"}
	t0 := int64(1000) * s
	main := mkLine(a, t0, t0+100*s, 181440, t0+40*s, t0+48*s) // a hole: a discontinuity
	other := mkLine(b, t0, t0+100*s, 180000, 0, 0)
	h.number("audio:fr", main)
	f := h.follow("audio:en", "audio:fr", other, main)
	var resume int64 // the main sound's first segment after its hole
	for _, pc := range main {
		if pc.start >= t0+40*s && resume == 0 {
			resume = pc.start
		}
	}
	for i, pc := range other {
		if !f[i].ok {
			if pc.start < t0+95*s {
				t.Fatalf("segment at %d s not numbered", (pc.start-t0)/s)
			}
			continue
		}
		mid := pc.start + (pc.end-pc.start)/2
		want := int64(0)
		if mid >= resume {
			want = 1
		}
		if f[i].disc != want {
			t.Fatalf("second sound at %.1f s: discontinuity %d, want %d", float64(pc.start-t0)/s, f[i].disc, want)
		}
	}
}

// readTD: the target duration of a media playlist, its listed duration (s) and its longest segment
func readTD(t *testing.T, pl string) (int64, float64, float64) {
	t.Helper()
	var td int64 = -1
	var win, top float64
	for _, ln := range strings.Split(pl, "\n") {
		var d float64
		switch {
		case strings.HasPrefix(ln, "#EXT-X-TARGETDURATION:"):
			fmt.Sscanf(ln, "#EXT-X-TARGETDURATION:%d", &td)
		case strings.HasPrefix(ln, "#EXTINF:"):
			fmt.Sscanf(ln, "#EXTINF:%f,", &d)
			win, top = win+d, max(top, d)
		}
	}
	if td < 1 {
		t.Fatalf("no target duration:\n%s", pl)
	}
	return td, win, top
}

// the ADDIK case: 2.002 s pictures, 2.016 s sound, then one 4.004 s picture (3.808 s sound) at an ad break. Every
// rendition announces the same target duration, it never goes down, each segment rounded to the nearest second fits
// it, and a playlist always holds one target duration more than the 3 players stay behind the end
func TestHLSTargetDuration(t *testing.T) {
	const s = 90000
	rv, ra := &dashRep{initURL: "v", mediaTpl: "x", base: "http://s/"}, &dashRep{initURL: "a", mediaTpl: "x", base: "http://s/"}
	t0 := int64(1797345600) * s
	long := func(r *dashRep, d, ld int64) []piece {
		l := mkLine(r, t0, t0+60*s, d, 0, 0)
		e := l[len(l)-1].end
		l = append(l, piece{rep: r, start: e, end: e + ld})
		return append(l, mkLine(r, e+ld, t0+200*s, d, 0, 0)...)
	}
	video, audio := long(rv, 180180, 360360), long(ra, 181440, 342720)
	h := &Hub{}
	ds := &dashSession{lines: map[string][]piece{}, live: true}
	sv, sa := slot{kind: "video"}, slot{kind: "audio", id: "fr:ac3:"}
	last := map[string]int64{}
	before, after := 0, 0
	for lim := t0 + 20*s; lim <= t0+190*s; lim += s {
		ds.mu.Lock()
		ds.lines[sv.key()], ds.lines[sa.key()] = window(video, lim-60*s, lim+6*s), window(audio, lim-60*s, lim+6*s)
		ds.gen++
		ds.linesGen = ds.gen
		ds.mu.Unlock()
		h.dashPos.Store(lim)
		round := map[string]int64{}
		for _, sl := range []slot{sa, sv} { // the sound first: it alone has no 4 s segment of its own yet sometimes
			rec := httptest.NewRecorder()
			serveDashMedia(rec, h, sl, ds)
			td, win, top := readTD(t, rec.Body.String())
			if td < last[sl.key()] {
				t.Fatalf("%s at %d s: target duration %d after %d", sl.key(), (lim-t0)/s, td, last[sl.key()])
			}
			if float64(td) < math.Round(top) || float64(td)+0.5 < top {
				t.Fatalf("%s at %d s: a %.3f s segment over target duration %d", sl.key(), (lim-t0)/s, top, td)
			}
			if win < float64(4*td)-0.001 {
				t.Fatalf("%s at %d s: %.3f s listed, target duration %d:\n%s", sl.key(), (lim-t0)/s, win, td, rec.Body.String())
			}
			last[sl.key()], round[sl.key()] = td, td
		}
		if round[sv.key()] != round[sa.key()] {
			t.Fatalf("at %d s: video target duration %d, sound %d", (lim-t0)/s, round[sv.key()], round[sa.key()])
		}
		switch td := round[sv.key()]; {
		case lim < t0+60*s && td != 2:
			t.Fatalf("at %d s (2 s segments only): target duration %d, want 2", (lim-t0)/s, td)
		case lim < t0+60*s:
			before++
		case lim > t0+130*s && td != 4:
			t.Fatalf("at %d s (the 4 s segment gone): target duration %d, want it kept at 4", (lim-t0)/s, td)
		case lim > t0+130*s:
			after++
		}
	}
	t.Logf("RESULT target duration 2 in %d refreshes, 4 from the 4.004 s segment on (%d refreshes after it left the playlist), the same in video and sound, never down", before, after)
}

// adaptive quality on the server (Telus) and every quality for the apps: when the server goes down to 720p, the
// apps' 1080p plays the server's 720p (capLocked: never above what the server downloads), so its picture changes
// there; every quality and the sound then take the discontinuity at the same time (Apple 8.13 and 8.15), the 480p too
func TestHLSAppQualityCapped(t *testing.T) {
	const s = 90000
	t0 := int64(1797345600) * s
	segs := func(d int64) []dashSeg {
		var l []dashSeg
		for x := t0; x < t0+120*s; x += d {
			l = append(l, dashSeg{t: x, d: d})
		}
		return l
	}
	vid := func(id string, bw, w, ht int) *dashRep {
		return &dashRep{key: "0/" + id, kind: "video", id: id, codecs: "avc1.64002A", bw: bw, width: w, height: ht, ts: 90000,
			initURL: id + "/init.mp4", mediaTpl: id + "/$Time$.m4s", base: "http://s/", segs: segs(180180), pend: math.Inf(1)}
	}
	v1080, v720, v480 := vid("h", 5720000, 1920, 1080), vid("m", 4060000, 1280, 720), vid("l", 2460000, 854, 480)
	aud := &dashRep{key: "1/a", kind: "audio", id: "a", codecs: "ac-3", lang: "fr", ts: 90000, initURL: "a/init.mp4",
		mediaTpl: "a/$Time$.m4s", base: "http://s/", segs: segs(181440), pend: math.Inf(1)}
	ds := &dashSession{lines: map[string][]piece{}, live: true,
		periods: []dashPeriod{{start: 0, end: math.Inf(1), reps: []*dashRep{v1080, v720, v480, aud}}}}
	down, up := t0+40*s, t0+80*s
	ds.steps = []qStep{{"720", down}, {"1080", up}} // the server's own adaptive quality
	ts := ds.tsSlots()
	if len(ts) != 2 || ts[1].kind != "audio" {
		t.Fatalf("TS slots %v", ts)
	}
	q := map[string]slot{}
	for _, sl := range ds.rsSlots() {
		q[sl.id] = sl
	}
	if len(q) != 3 {
		t.Fatalf("app qualities %v", q)
	}
	h, ref := &Hub{}, ds.hlsRef()
	at := func(l []piece, m []hlsMark, x int64) (piece, hlsMark) {
		for i, pc := range l {
			if pc.start <= x && x < pc.end {
				return pc, m[i]
			}
		}
		t.Fatalf("nothing at %d s", (x-t0)/s)
		return piece{}, hlsMark{}
	}
	for _, c := range []struct {
		sl      slot
		changes bool // its picture changes when the server goes down
	}{{q["1080"], true}, {q["720"], false}, {q["480"], false}, {ts[1], false}} {
		l := ds.line(c.sl)
		m := ds.hlsMarks(h, c.sl, ref, l, ds.line)
		b, mb := at(l, m, down-3*s)
		a, ma := at(l, m, down+3*s)
		r, mr := at(l, m, up+3*s)
		if got := b.rep.initKey() != a.rep.initKey(); got != c.changes {
			t.Fatalf("%s: picture changes at the switch %v, want %v (%s -> %s)", c.sl.key(), got, c.changes, b.rep.initKey(), a.rep.initKey())
		}
		if ma.disc != mb.disc+1 || mr.disc != mb.disc+2 {
			t.Fatalf("%s: discontinuity numbers %d / %d / %d around the switches, want +1 each", c.sl.key(), mb.disc, ma.disc, mr.disc)
		}
		t.Logf("RESULT %s: %s before, %s while the server plays 720p (discontinuity %d -> %d), %s after (%d)", c.sl.key(), b.rep.initKey(), a.rep.initKey(), mb.disc, ma.disc, r.rep.initKey(), mr.disc)
	}
}
