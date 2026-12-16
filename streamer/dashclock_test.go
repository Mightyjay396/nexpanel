package main

import (
	"context"
	"encoding/xml"
	"fmt"
	"math"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

// UTCTiming (DASH-IF): the source clock comes from the time server named in the MPD, else from the time written
// in it; a source 30 s ahead moves the live edge 30 s
func TestDashUTCTiming(t *testing.T) {
	skew := 30 * time.Second
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		now := time.Now().Add(skew).UTC()
		switch r.URL.Path {
		case "/iso":
			fmt.Fprint(w, now.Format("2006-01-02T15:04:05.000Z"))
		case "/head":
			w.Header().Set("Date", now.Format(http.TimeFormat))
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()
	cases := []struct {
		name string
		utc  []mpdUTC
		tol  time.Duration
		ok   bool
	}{
		{"http-iso", []mpdUTC{{"urn:mpeg:dash:utc:http-iso:2014", srv.URL + "/iso"}}, 300 * time.Millisecond, true},
		{"http-xsdate relative", []mpdUTC{{"urn:mpeg:dash:utc:http-xsdate:2014", "/iso"}}, 300 * time.Millisecond, true},
		{"http-head", []mpdUTC{{"urn:mpeg:dash:utc:http-head:2014", srv.URL + "/head"}}, 1500 * time.Millisecond, true},
		{"direct after a dead server", []mpdUTC{{"urn:mpeg:dash:utc:direct:2014", time.Now().Add(skew).UTC().Format(time.RFC3339)},
			{"urn:mpeg:dash:utc:http-iso:2014", srv.URL + "/gone"}}, 1500 * time.Millisecond, true},
		{"unknown scheme", []mpdUTC{{"urn:mpeg:dash:utc:ntp:2014", "pool.ntp.org"}}, 0, false},
	}
	for _, c := range cases {
		d := newDashSession(srv.URL+"/live.mpd", Content{ID: 1})
		off, ok := d.utcOffset(context.Background(), &mpdDoc{UTC: c.utc}, srv.URL+"/live.mpd")
		if ok != c.ok || ok && (off-skew).Abs() > c.tol {
			t.Errorf("%s: offset %v ok %v, want %v", c.name, off, ok, skew)
		}
	}
}

// timeShiftBufferDepth: segments older than the window are not listed (the CDN may have dropped them)
func TestDashTimeShiftDepth(t *testing.T) {
	ast := time.Now().Add(-100 * time.Second).UTC().Truncate(time.Second)
	var tl strings.Builder
	for k := 0; k < 100; k++ {
		fmt.Fprintf(&tl, `<S t="%d" d="1000"/>`, k*1000)
	}
	mpd := fmt.Sprintf(`<MPD type="dynamic" availabilityStartTime="%s" timeShiftBufferDepth="PT20S"><Period id="p" start="PT0S">`+
		`<AdaptationSet contentType="video" mimeType="video/mp4"><SegmentTemplate timescale="1000" initialization="i.mp4" media="$Time$.m4s">`+
		`<SegmentTimeline>%s</SegmentTimeline></SegmentTemplate><Representation id="v" bandwidth="1" codecs="avc1.64001f"/></AdaptationSet></Period></MPD>`,
		ast.Format(time.RFC3339), tl.String())
	var doc mpdDoc
	if err := xml.Unmarshal([]byte(mpd), &doc); err != nil {
		t.Fatal(err)
	}
	reps, err := buildReps(&doc, "http://s/live.mpd", time.Now())
	if err != nil {
		t.Fatal(err)
	}
	if n := len(reps[0].segs); n < 19 || n > 22 {
		t.Fatalf("%d segments listed, want the last ~20 s", n)
	}
}

// the read-ahead holds at most readAhead of segments, whatever the live delay
func TestDashReadAheadBounded(t *testing.T) {
	hold := make(chan struct{})
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { <-hold }))
	defer srv.Close()
	defer close(hold)
	ds := newDashSession(srv.URL+"/live.mpd", Content{ID: 1})
	rep := &dashRep{kind: "video", ts: 90000, mediaTpl: "$Number$.m4s", base: srv.URL + "/", initURL: "i.mp4"}
	var lead []piece
	for k := int64(0); k < 120; k++ {
		lead = append(lead, piece{rep: rep, seg: dashSeg{t: k * 180000, d: 180000, num: k}, start: k * 180000, end: (k + 1) * 180000})
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	ds.ctx = ctx
	p := &dashPull{h: testHub(), ds: ds, slots: []slot{{kind: "video"}}}
	p.h.health().readyMs.Store(int64(readAhead / time.Millisecond)) // a full buffer: not the 2 at a time under half
	p.ahead(lead, 0, p.window(120*time.Second), math.MaxInt64)
	ds.mu.Lock()
	n := 0
	for k := range ds.cache {
		if strings.Contains(k, ".m4s#") {
			n++
		}
	}
	ds.mu.Unlock()
	if want := int(readAhead / (2 * time.Second)); n > want+1 || n < want-1 {
		t.Fatalf("%d segments read ahead, want at most %d (readAhead %v)", n, want, readAhead)
	}
}

// holdAd: refused ad breaks are held, a failing programme is not (it goes to the "unavailable" video)
func TestDashHoldOnlyAds(t *testing.T) {
	inf := math.Inf(1)
	prog := &dashRep{pstart: 0, pend: 600}
	ad := &dashRep{pstart: 600, pend: 630}
	open := &dashRep{pstart: 630, pend: inf}
	l := []piece{{rep: prog, start: 598 * 90000, end: 600 * 90000}, {rep: ad, start: 600 * 90000, end: 602 * 90000},
		{rep: open, start: 630 * 90000, end: 632 * 90000}, {rep: open, start: 900 * 90000, end: 902 * 90000}}
	p := &dashPull{o: &dashOut{}, streams: []*tsStream{{}}}
	dead := fmt.Errorf("%w: %w", errInit, fmt.Errorf("%w: %w", errDead, &statusErr{code: 503}))
	refused := fmt.Errorf("%w: %w", errInit, &statusErr{code: 401})
	for _, c := range []struct {
		name string
		i    int
		err  error
		want bool
	}{
		{"ad break, init 401", 1, refused, true},
		{"ad break, segment 503", 1, &statusErr{code: 503}, true},
		{"new period refused for a while (open ad)", 2, dead, true},
		{"new period refused with 401 (ad at the live edge)", 2, refused, true},
		{"same period 4.5 min in (a programme)", 3, dead, false},
		{"programme", 0, dead, false},
	} {
		if got := p.holdAd(l, c.i, c.err); got != c.want {
			t.Errorf("%s: hold %v, want %v", c.name, got, c.want)
		}
	}
	p.first = true
	if p.holdAd(l, 1, refused) {
		t.Error("nothing played yet: nothing to hold")
	}
}
