package main

import (
	"context"
	"encoding/binary"
	"fmt"
	"math"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"sync"
	"testing"
	"time"
)

// ---- tiny fMP4 writer (clear H.264 + AAC-LC), enough for the engine's parser ----

func be16(v int) []byte    { return binary.BigEndian.AppendUint16(nil, uint16(v)) }
func be32(v uint32) []byte { return binary.BigEndian.AppendUint32(nil, v) }
func be64(v int64) []byte  { return binary.BigEndian.AppendUint64(nil, uint64(v)) }

func mbox(typ string, parts ...[]byte) []byte {
	n := 8
	for _, p := range parts {
		n += len(p)
	}
	b := append(be32(uint32(n)), typ...)
	for _, p := range parts {
		b = append(b, p...)
	}
	return b
}

func fbox(typ string, v byte, flags uint32, parts ...[]byte) []byte {
	return mbox(typ, append([]byte{v, byte(flags >> 16), byte(flags >> 8), byte(flags)}, cat(parts...)...))
}

func cat(parts ...[]byte) []byte {
	var b []byte
	for _, p := range parts {
		b = append(b, p...)
	}
	return b
}

var (
	testASC = []byte{0x11, 0x90} // AAC-LC 48 kHz stereo
	testSPS = []byte{0x67, 0x64, 0x00, 0x1f, 0xac, 0xd9}
	adSPS   = []byte{0x67, 0x4d, 0x40, 0x1e, 0x9a, 0x66}
	testPPS = []byte{0x68, 0xee, 0x3c, 0x80}
)

func testInit(video bool, ts uint32, sps []byte) []byte {
	var hdlr, entry []byte
	if video {
		hdlr = []byte("vide")
		avcC := mbox("avcC", []byte{1, 0x64, 0, 0x1f, 0xff, 0xe1}, be16(len(sps)), sps, []byte{1}, be16(len(testPPS)), testPPS)
		entry = mbox("avc1", make([]byte, 6), be16(1), make([]byte, 16), be16(1280), be16(720), make([]byte, 50), avcC)
	} else {
		hdlr = []byte("soun")
		dsi := append([]byte{0x05, byte(len(testASC))}, testASC...)
		dcd := append([]byte{0x04, byte(13 + len(dsi)), 0x40, 0x15, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0}, dsi...)
		esd := append([]byte{0x03, byte(3 + len(dcd)), 0, 1, 0}, dcd...)
		entry = mbox("mp4a", make([]byte, 6), be16(1), make([]byte, 8), be16(2), be16(16), make([]byte, 4), be32(48000<<16), fbox("esds", 0, 0, esd))
	}
	stbl := mbox("stbl", fbox("stsd", 0, 0, be32(1), entry))
	mdia := mbox("mdia", fbox("mdhd", 0, 0, make([]byte, 8), be32(ts), be32(0), be16(0x55c4), be16(0)),
		fbox("hdlr", 0, 0, make([]byte, 4), hdlr, make([]byte, 13)), mbox("minf", stbl))
	trak := mbox("trak", fbox("tkhd", 0, 3, make([]byte, 8), be32(1), make([]byte, 64)), mdia)
	moov := mbox("moov", fbox("mvhd", 0, 0, make([]byte, 96)), trak, mbox("mvex", fbox("trex", 0, 0, be32(1), be32(1), make([]byte, 12))))
	return cat(mbox("ftyp", []byte("iso6"), be32(0), []byte("iso6dash")), moov)
}

type tSample struct {
	dur  uint32
	cto  int32
	key  bool
	data []byte
}

func testFrag(dts int64, ss []tSample) []byte {
	var mdat []byte
	var rows []byte
	for _, s := range ss {
		fl := uint32(0x10000)
		if s.key {
			fl = 0x2000000
		}
		rows = cat(rows, be32(s.dur), be32(uint32(len(s.data))), be32(fl), be32(uint32(s.cto)))
		mdat = append(mdat, s.data...)
	}
	traf := func(off int) []byte {
		return mbox("traf", fbox("tfhd", 0, 0x020000, be32(1)), fbox("tfdt", 1, 0, be64(dts)),
			fbox("trun", 0, 0xF01, be32(uint32(len(ss))), be32(uint32(off)), rows))
	}
	moofLen := len(mbox("moof", fbox("mfhd", 0, 0, be32(1)), traf(0)))
	moof := mbox("moof", fbox("mfhd", 0, 0, be32(1)), traf(moofLen+8))
	return cat(mbox("styp", []byte("msdh"), be32(0)), moof, mbox("mdat", mdat))
}

func videoSamples(n int, dur uint32, cto int32) []tSample {
	ss := make([]tSample, n)
	for i := range ss {
		nal := []byte{0x41, 0x9a, byte(i)}
		if i == 0 {
			nal = []byte{0x65, 0x88, 0x84}
		}
		ss[i] = tSample{dur: dur, cto: cto, key: i == 0, data: append(be32(uint32(len(nal))), nal...)}
	}
	return ss
}

var silentStereo = []byte{0x21, 0x00, 0x49, 0x90, 0x02, 0x19, 0x00, 0x23, 0x80}

// audio frames (1024 samples at 48 kHz) whose start falls in [from, to) of the media timeline (ts 48000)
func audioFrag(from, to int64) []byte {
	first := (from + 1023) / 1024
	var ss []tSample
	for n := first; n*1024 < to; n++ {
		ss = append(ss, tSample{dur: 1024, key: true, data: silentStereo})
	}
	return testFrag(first*1024, ss)
}

// ---- an SSAI live source: programme, a 5.5 s ad break (own init, numbering, timescale), programme again ----

type ssaiSrc struct {
	ast     time.Time
	adFrom  float64 // presentation time (s) of the ad break
	adTo    float64
	mu      sync.Mutex
	hits    map[string]int
	late    string // answered 404 the first time (published late)
	slow    string // first answer 2.5 s late
	cut     string // first answer cut in half
	gone    string // always 404
	dead    string // always 401
	down    string // every path starting with it answers 503 (an ad server refusing)
	initOK  bool   // ... except the init segments
	noUnder bool   // the content server has nothing under the ad break either
	splice  bool   // programme numbered ($Number$) with a short segment where the break starts, like a real encoder
	// a frozen tunnel: the programme's requests get no answer from stallFrom until stallTo (presentation time, s)
	stallFrom, stallTo float64
	stallDead          bool // the frozen requests never get an answer (a dead connection), only the new ones after stallTo
	// a tunnel that resets: the programme's requests get their connection closed from resetFrom until resetTo
	resetFrom, resetTo float64
	again              float64 // > 0: the same ad break (the same files) again this long after the first one
	drift              float64 // splice mode: the programme's segments after the splice are this long (s), not 1 s
}

// spliceT: start (s) of programme segment n in splice mode: 1 s segments, the one at the break start 0.4 s long
func (s *ssaiSrc) spliceT(n int64) float64 {
	if a := int64(s.adFrom); n > a && s.drift > 0 {
		return float64(a) + 0.4 + float64(n-a-1)*s.drift
	} else if n > a {
		return float64(n) - 0.6
	}
	return float64(n)
}

// backAt: where the programme comes back after the break in splice mode: where its next segment starts
func (s *ssaiSrc) backAt() float64 {
	n := int64(s.adTo)
	for s.spliceT(n) < s.adTo {
		n++
	}
	for s.spliceT(n-1) >= s.adTo {
		n--
	}
	return s.spliceT(n)
}

// spliceTimeline: the numbered programme segments fully inside [from, to) and published by now
func (s *ssaiSrc) spliceTimeline(from, to float64, ts int64) (string, int64) {
	var t strings.Builder
	first := int64(-1)
	for n := int64(max(0, s.now()-31)); s.spliceT(n+1) <= min(to, s.now()); n++ {
		if s.spliceT(n) < from-0.001 || s.spliceT(n) < s.now()-30 {
			continue
		}
		if first < 0 {
			first = n
		}
		fmt.Fprintf(&t, `<S t="%d" d="%d"/>`, int64(math.Round(s.spliceT(n)*float64(ts))), int64(math.Round((s.spliceT(n+1)-s.spliceT(n))*float64(ts))))
	}
	return t.String(), max(first, 0)
}

func (s *ssaiSrc) hit(p string) int {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.hits[p]++
	return s.hits[p]
}

func (s *ssaiSrc) now() float64 { return time.Since(s.ast).Seconds() }

func (s *ssaiSrc) mpd() string {
	now := s.now()
	var b strings.Builder
	fmt.Fprintf(&b, `<?xml version="1.0"?><MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="dynamic" availabilityStartTime="%s" minimumUpdatePeriod="PT1S" profiles="urn:mpeg:dash:profile:isoff-live:2011">`,
		s.ast.UTC().Format(time.RFC3339))
	timeline := func(from, to float64, ts int64) string {
		var t strings.Builder
		for k := int64(max(from, now-30)); float64(k) < to && float64(k+1) <= now; k++ { // a period lists what starts in it
			if float64(k+1) <= from {
				continue
			}
			fmt.Fprintf(&t, `<S t="%d" d="%d"/>`, k*ts, ts)
		}
		return t.String()
	}
	content := func(id string, start, end float64) {
		if s.splice {
			fmt.Fprintf(&b, `<Period id="%s" start="PT%.3fS">`, id, start)
			vt, vn := s.spliceTimeline(start, end, 30000)
			at, an := s.spliceTimeline(start, end, 48000)
			fmt.Fprintf(&b, `<AdaptationSet contentType="video" mimeType="video/mp4"><SegmentTemplate timescale="30000" presentationTimeOffset="%d" startNumber="%d" initialization="/c/v/init.mp4" media="/n/v/$Number$.m4s"><SegmentTimeline>%s</SegmentTimeline></SegmentTemplate><Representation id="v" bandwidth="3000000" width="1280" height="720" codecs="avc1.64001f"/></AdaptationSet>`, int64(start*30000), vn, vt)
			fmt.Fprintf(&b, `<AdaptationSet contentType="audio" mimeType="audio/mp4" lang="fr"><SegmentTemplate timescale="48000" presentationTimeOffset="%d" startNumber="%d" initialization="/c/a/init.mp4" media="/n/a/$Number$.m4s"><SegmentTimeline>%s</SegmentTimeline></SegmentTemplate><Representation id="a" bandwidth="128000" codecs="mp4a.40.2"/></AdaptationSet>`, int64(start*48000), an, at)
			b.WriteString(`</Period>`)
			return
		}
		fmt.Fprintf(&b, `<Period id="%s" start="PT%.3fS">`, id, start)
		pv, pa := int64(start*30000), int64(start*48000)
		fmt.Fprintf(&b, `<AdaptationSet contentType="video" mimeType="video/mp4"><SegmentTemplate timescale="30000" presentationTimeOffset="%d" initialization="/c/v/init.mp4" media="/c/v/$Time$.m4s"><SegmentTimeline>%s</SegmentTimeline></SegmentTemplate><Representation id="v" bandwidth="3000000" width="1280" height="720" codecs="avc1.64001f"/></AdaptationSet>`, pv, timeline(start, end, 30000))
		fmt.Fprintf(&b, `<AdaptationSet contentType="audio" mimeType="audio/mp4" lang="fr"><SegmentTemplate timescale="48000" presentationTimeOffset="%d" initialization="/c/a/init.mp4" media="/c/a/$Time$.m4s"><SegmentTimeline>%s</SegmentTimeline></SegmentTemplate><Representation id="a" bandwidth="128000" codecs="mp4a.40.2"/></AdaptationSet>`, pa, timeline(start, end, 48000))
		b.WriteString(`</Period>`)
	}
	switch {
	case now < s.adFrom:
		content("c1", 0, 1e9)
	case now < s.adTo:
		content("c1", 0, s.adFrom)
	default:
		content("c1", 0, s.adFrom)
	}
	ad := func(id string, start float64) {
		fmt.Fprintf(&b, `<Period id="%s" start="PT%.3fS">`, id, start)
		b.WriteString(`<AdaptationSet contentType="video" mimeType="video/mp4"><SegmentTemplate timescale="90000" duration="180000" startNumber="1" initialization="/ad/v/init.mp4" media="/ad/v/$Number$.m4s"/><Representation id="av" bandwidth="2000000" width="1280" height="720" codecs="avc1.4d401e"/></AdaptationSet>`)
		b.WriteString(`<AdaptationSet contentType="audio" mimeType="audio/mp4" lang="fr"><SegmentTemplate timescale="48000" duration="96000" startNumber="1" initialization="/ad/a/init.mp4" media="/ad/a/$Number$.m4s"/><Representation id="aa" bandwidth="96000" codecs="mp4a.40.2"/></AdaptationSet>`)
		b.WriteString(`</Period>`)
	}
	if now >= s.adFrom {
		ad("ad1", s.adFrom)
	}
	a2 := s.adTo + s.again
	if now >= s.adTo {
		switch {
		case s.splice:
			content("c2", s.backAt(), 1e9) // the programme comes back where its next segment starts
		case s.again > 0 && now >= a2:
			content("c2", s.adTo, a2)
		default:
			content("c2", s.adTo, 1e9)
		}
	}
	if s.again > 0 && now >= a2 {
		ad("ad2", a2)
		if e2 := a2 + s.adTo - s.adFrom; now >= e2 {
			content("c3", e2, 1e9)
		}
	}
	b.WriteString(`</MPD>`)
	return b.String()
}

func (s *ssaiSrc) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	p := r.URL.Path
	n := s.hit(p)
	if t := s.now(); strings.HasPrefix(p, "/c/") && t >= s.stallFrom && t < s.stallTo {
		wait := time.Duration((s.stallTo - t) * float64(time.Second))
		if s.stallDead {
			wait = time.Hour
		}
		select {
		case <-r.Context().Done():
			return
		case <-time.After(wait):
		}
	}
	if t := s.now(); strings.HasPrefix(p, "/c/") && t >= s.resetFrom && t < s.resetTo {
		if hj, ok := w.(http.Hijacker); ok {
			if c, _, err := hj.Hijack(); err == nil {
				c.Close()
			}
		}
		return
	}
	var body []byte
	var num int64
	switch {
	case p == "/live.mpd":
		w.Write([]byte(s.mpd()))
		return
	case p == s.gone || p == s.late && n == 1:
		http.NotFound(w, r)
		return
	case s.down != "" && strings.HasPrefix(p, s.down) && !(s.initOK && strings.HasSuffix(p, "init.mp4")):
		http.Error(w, "unavailable", http.StatusServiceUnavailable)
		return
	case p == s.dead:
		http.Error(w, "expired", http.StatusUnauthorized)
		return
	case s.noUnder && underAd(s, p):
		http.NotFound(w, r)
		return
	case strings.HasPrefix(p, "/n/"):
		fmt.Sscanf(p[len("/n/v/"):], "%d", &num)
		from, to := s.spliceT(num), s.spliceT(num+1)
		if s.noUnder && from >= s.adFrom-0.01 && from < s.adTo {
			http.NotFound(w, r)
			return
		}
		if strings.HasPrefix(p, "/n/v/") {
			body = testFrag(int64(math.Round(from*30000)), videoSamples(int(math.Round((to-from)*25)), 1200, 1200))
		} else {
			body = audioFrag(int64(math.Round(from*48000)), int64(math.Round(to*48000)))
		}
	case p == "/c/v/init.mp4":
		body = testInit(true, 30000, testSPS)
	case p == "/c/a/init.mp4", p == "/ad/a/init.mp4":
		body = testInit(false, 48000, nil)
	case p == "/ad/v/init.mp4":
		body = testInit(true, 90000, adSPS)
	case strings.HasPrefix(p, "/c/v/"):
		fmt.Sscanf(strings.TrimPrefix(p, "/c/v/"), "%d", &num)
		body = testFrag(num, videoSamples(25, 1200, 1200))
	case strings.HasPrefix(p, "/c/a/"):
		fmt.Sscanf(strings.TrimPrefix(p, "/c/a/"), "%d", &num)
		body = audioFrag(num, num+48000)
	case strings.HasPrefix(p, "/ad/v/"):
		fmt.Sscanf(strings.TrimPrefix(p, "/ad/v/"), "%d", &num)
		body = testFrag((num-1)*180000, videoSamples(50, 3600, 0))
	case strings.HasPrefix(p, "/ad/a/"):
		fmt.Sscanf(strings.TrimPrefix(p, "/ad/a/"), "%d", &num)
		body = audioFrag((num-1)*96000, num*96000)
	default:
		http.NotFound(w, r)
		return
	}
	if p == s.slow && n == 1 {
		time.Sleep(2500 * time.Millisecond)
	}
	if p == s.cut && n == 1 {
		w.Write(body[:len(body)/2])
		w.(http.Flusher).Flush()
		return
	}
	w.Write(body)
}

// underAd: a programme segment of the time of the ad break
func underAd(s *ssaiSrc, p string) bool {
	var t float64
	if !strings.HasPrefix(p, "/c/") || strings.HasSuffix(p, "init.mp4") {
		return false
	}
	if _, err := fmt.Sscanf(p[len("/c/v/"):], "%f", &t); err != nil {
		return false
	}
	if strings.HasPrefix(p, "/c/v/") {
		t /= 30000
	} else {
		t /= 48000
	}
	return t >= s.adFrom-0.01 && t < s.adTo-0.01
}

// ---- reading our TS output back ----

type tsRead struct {
	vDTS, vPTS []int64
	aPTS       []int64 // one per AAC frame
	ccErr      int
	psi        int
}

func readTS(b []byte) tsRead {
	var r tsRead
	cc := map[uint16]int{}
	pes := map[uint16][]byte{}
	flush := func(pid uint16) {
		p := pes[pid]
		delete(pes, pid)
		if len(p) < 14 || p[0] != 0 || p[1] != 0 || p[2] != 1 {
			return
		}
		flags, hl := p[7], int(p[8])
		ts := func(i int) int64 {
			return int64(p[i]>>1&7)<<30 | int64(p[i+1])<<22 | int64(p[i+2]>>1)<<15 | int64(p[i+3])<<7 | int64(p[i+4]>>1)
		}
		pts, dts := ts(9), ts(9)
		if flags&0x40 != 0 {
			dts = ts(14)
		}
		data := p[9+hl:]
		if pid == 0x100 {
			r.vPTS, r.vDTS = append(r.vPTS, pts), append(r.vDTS, dts)
			return
		}
		for i, k := 0, int64(0); i+7 <= len(data) && data[i] == 0xFF; k++ {
			r.aPTS = append(r.aPTS, pts+k*1920)
			i += int(data[i+3]&3)<<11 | int(data[i+4])<<3 | int(data[i+5])>>5
		}
	}
	for i := 0; i+188 <= len(b); i += 188 {
		pk := b[i : i+188]
		pid := uint16(pk[1]&0x1f)<<8 | uint16(pk[2])
		afc := pk[3] >> 4 & 3
		if pid == 0 || pid == 0x1000 {
			r.psi++
		}
		if afc&1 == 0 {
			continue
		}
		if last, ok := cc[pid]; ok && int(pk[3]&15) != (last+1)&15 {
			r.ccErr++
		}
		cc[pid] = int(pk[3] & 15)
		if pid != 0x100 && pid != 0x101 {
			continue
		}
		off := 4
		if afc&2 != 0 {
			off += 1 + int(pk[4])
		}
		if pk[1]&0x40 != 0 {
			flush(pid)
		}
		if off < 188 {
			pes[pid] = append(pes[pid], pk[off:]...)
		}
	}
	flush(0x100)
	flush(0x101)
	return r
}

func hubBytes(h *Hub) []byte {
	h.rmu.RLock()
	defer h.rmu.RUnlock()
	return append([]byte{}, h.buf[:min(h.w, int64(ringSize))]...)
}

// a programme -> ad break -> programme stream, with a late segment, a slow one, a cut one and a missing ad audio
// segment, and a reconnect in the middle of the ad: one continuous TS with nothing going back
func TestDashSSAI(t *testing.T) {
	if testing.Short() {
		t.Skip("real time")
	}
	s := &ssaiSrc{ast: time.Now().Truncate(time.Second).Add(-60 * time.Second), adFrom: 63, adTo: 68.5, hits: map[string]int{},
		late: "/c/v/1800000.m4s", slow: "/c/v/1830000.m4s", cut: "/ad/v/2.m4s", gone: "/ad/a/2.m4s"}
	srv := httptest.NewServer(s)
	defer srv.Close()
	h := testHub()
	testSettings(t, func(s *Settings) { s.DashDelay, s.Prebuffer = 4, 2 })
	c := Content{ID: 1, Sources: []string{srv.URL + "/live.mpd"}, Enabled: true}
	sum := map[string]int64{}
	var lists []string // HLS video playlists seen while playing
	vseen, aseen := map[int64]seenSeg{}, map[int64]seenSeg{}
	run := func(until float64) {
		ctx, cancel := context.WithCancel(context.Background())
		done := make(chan error, 1)
		go func() { done <- h.pullDASH(ctx, c.Sources[0], "", &c, func() {}) }()
		for s.now() < until {
			time.Sleep(250 * time.Millisecond)
			if ds := h.dash.Load(); ds != nil {
				rec := httptest.NewRecorder()
				serveDashMedia(rec, h, slot{kind: "video"}, ds)
				lists = append(lists, rec.Body.String())
				if strings.Contains(rec.Body.String(), "#EXTINF") {
					keep(t, "video", vseen, rec.Body.String())
				}
				for _, sl := range ds.hlsSlots() {
					if sl.kind == "audio" {
						rec := httptest.NewRecorder()
						serveDashMedia(rec, h, sl, ds)
						if strings.Contains(rec.Body.String(), "#EXTINF") {
							keep(t, "audio", aseen, rec.Body.String())
						}
					}
				}
			}
		}
		if ds := h.dash.Load(); ds != nil {
			for k, v := range ds.stats() {
				sum[k] += v.(int64)
			}
		}
		cancel()
		if err := <-done; err != nil {
			t.Fatalf("pull: %v", err)
		}
	}
	run(66.3) // reconnect in the ad break
	run(72.5)
	raw := hubBytes(h)
	if f := os.Getenv("NP_TEST_OUT"); f != "" {
		os.WriteFile(f, raw, 0o644)
		os.WriteFile(f+".m3u8", []byte(lists[len(lists)-1]), 0o644)
	}
	out := readTS(raw)
	t.Logf("video frames %d, audio frames %d, cc errors %d, stats %v", len(out.vDTS), len(out.aPTS), out.ccErr, sum)
	if len(out.vDTS) < 300 || len(out.aPTS) < 500 {
		t.Fatalf("too little out: %d video, %d audio frames", len(out.vDTS), len(out.aPTS))
	}
	if out.ccErr != 0 {
		t.Errorf("%d continuity counter errors", out.ccErr)
	}
	sec := func(v int64) float64 { return float64(v) / 90000 }
	first, last := sec(out.vDTS[0]), sec(out.vDTS[len(out.vDTS)-1])
	// paced output: it trails the live edge by the delay minus the prebuffer (4 - 2 s here)
	if first > 58.5 || last < 69 {
		t.Errorf("video covers %.2f -> %.2f s, want ~56 -> 70.5", first, last)
	}
	var adFrames int
	for i := 1; i < len(out.vDTS); i++ {
		d := out.vDTS[i] - out.vDTS[i-1]
		if d <= 0 {
			t.Fatalf("video DTS goes back at %.3f s (%d)", sec(out.vDTS[i]), d)
		}
		if d > 90000*6/10 {
			// only allowed: after the ad, the programme resumes at its next keyframe (MSE append-window behaviour)
			if !(sec(out.vDTS[i-1]) > 68.4 && sec(out.vDTS[i]) < 69.1) {
				t.Errorf("video hole %.3f s at %.3f s", sec(d), sec(out.vDTS[i-1]))
			}
		}
		if v := sec(out.vDTS[i]); v >= 63 && v < 68.5 {
			adFrames++
		}
	}
	t.Logf("video %.2f -> %.2f s, %d frames in the ad break, audio %.2f -> %.2f s", first, last, adFrames, sec(out.aPTS[0]), sec(out.aPTS[len(out.aPTS)-1]))
	if adFrames < 120 {
		t.Errorf("ad break played %d frames, want ~137", adFrames)
	}
	for i := 1; i < len(out.aPTS); i++ {
		d := out.aPTS[i] - out.aPTS[i-1]
		// 1920 ticks per frame; at a period boundary the frame grid moves by less than a frame
		if d < 960 || d > 2880+90 {
			t.Errorf("audio frame step %d ticks at %.3f s (gap or overlap)", d, sec(out.aPTS[i]))
			break
		}
	}
	checkHLS(t, lists)
	// the sound has the video's discontinuities (the ad break, both ends) and dates at the same time
	if n, top := checkAligned(t, "audio", vseen, aseen); n < 10 || top < 2 {
		t.Errorf("audio: %d segments compared, discontinuity numbers up to %d, want 10+ and 2", n, top)
	}
	if sum["retried"] < 2 || sum["hedged"] < 1 || sum["silence_ms"] < 1500 || sum["periods"] < 1 {
		t.Errorf("stats %v: want retries (late + cut segment), a hedge (slow segment), ~2 s of silence (missing ad audio), period switches", sum)
	}
}

// the HLS playlists of the video rendition: a segment keeps its number, numbers follow each other, the ad break is
// announced by a discontinuity at both ends
func checkHLS(t *testing.T, lists []string) {
	seqOf := map[string]int64{}
	discAt := map[string]bool{}
	for _, l := range lists {
		var seq, next int64 = -1, -1
		tag := false
		for _, ln := range strings.Split(l, "\n") {
			switch {
			case strings.HasPrefix(ln, "#EXT-X-MEDIA-SEQUENCE:"):
				fmt.Sscanf(ln, "#EXT-X-MEDIA-SEQUENCE:%d", &seq)
				next = seq
			case ln == "#EXT-X-DISCONTINUITY":
				tag = true
			case strings.HasSuffix(ln, ".ts"):
				var n, st int64
				fmt.Sscanf(ln[strings.LastIndex(ln, "/")+1:], "%d_%d.ts", &n, &st)
				if n != next {
					t.Fatalf("segment %s numbered %d, want %d:\n%s", ln, n, next, l)
				}
				if old, ok := seqOf[ln]; ok && old != n {
					t.Fatalf("segment %s renumbered %d -> %d", ln, old, n)
				}
				seqOf[ln] = n
				if tag {
					discAt[fmt.Sprintf("%.1f", float64(st)/90000)] = true
				}
				tag = false
				next++
			}
		}
	}
	if !discAt["63.0"] || !discAt["68.5"] {
		t.Errorf("discontinuities at %v, want 63.0 (ad) and 68.5 (programme)", discAt)
	}
}

// the output never jumps: a source going back or far ahead (timeline hole, other source) is rebased; a short
// hole is kept (players hold the picture, the sound goes on with silence)
func TestDashPlace(t *testing.T) {
	p := &dashPull{o: &dashOut{lastV: unset}}
	at := func(start, end float64) int64 {
		pc := piece{start: int64(start * 90000), end: int64(end * 90000)}
		p.place(pc)
		p.o.outEnd = pc.end + p.o.off
		return pc.start + p.o.off
	}
	steps := []struct {
		from, to, want float64
	}{{100, 102, 100}, {102, 104, 102}, {107, 109, 107}, {300, 302, 109}, {50, 52, 111}, {52, 54, 113}}
	for _, s := range steps {
		if got := float64(at(s.from, s.to)) / 90000; got != s.want {
			t.Fatalf("piece %.0f s placed at %.2f s, want %.0f s", s.from, got, s.want)
		}
	}
}

// audio held for the next piece follows a rebase: a source going back 0.6 s keeps the sound with the picture (the
// held audio moves by 0.6 s behind a silence), a jump ahead drops it (past content)
func TestDashPlaceHeldAudio(t *testing.T) {
	sec := func(t int64) float64 { return float64(t) / 90000 }
	st := &tsStream{tr: &mp4Track{codec: "aac", asc: []byte{0x11, 0x90}, timescale: 48000}}
	p := &dashPull{o: &dashOut{lastV: unset, held: make([][]muxSample, 1), aEnd: []int64{unset}}, streams: []*tsStream{st}}
	p.place(piece{start: 100 * 90000, end: 102 * 90000})
	p.o.outEnd = 102 * 90000
	var held []muxSample
	for t := int64(102 * 90000); t < 102*90000+45000; t += 1920 {
		held = append(held, muxSample{st: st, pts: t, dts: t, data: []byte{1}, key: true})
	}
	p.o.held[0], p.o.aEnd[0] = held, held[len(held)-1].pts+1920
	first := held[0].pts
	p.place(piece{start: 1014 * 9000, end: 1034 * 9000}) // the source goes back 0.6 s
	if p.o.off != 54000 {
		t.Fatalf("offset %d, want 0.6 s", p.o.off)
	}
	h := p.o.held[0]
	k := 0
	for k < len(h) && len(h[k].data) != 1 {
		k++
	}
	if k == 0 || k == len(h) || h[0].pts != first || abs(float64(h[k].pts-(first+54000))) > 1920 {
		t.Fatalf("held audio: %d silent frames from %.3f, then the held sound at %.3f s, want silence from %.3f then %.3f", k, sec(h[0].pts), sec(h[k].pts), sec(first), sec(first+54000))
	}
	if p.o.aEnd[0] != held[len(held)-1].pts+1920 { // the held frames moved in place
		t.Fatalf("aEnd %.3f", sec(p.o.aEnd[0]))
	}
	p.o.outEnd = 104 * 90000
	p.place(piece{start: 300 * 90000, end: 302 * 90000}) // jump ahead
	if len(p.o.held[0]) != 0 || p.o.aEnd[0] != first {
		t.Fatalf("after a jump ahead: %d held frames, aEnd %.3f, want none and %.3f", len(p.o.held[0]), sec(p.o.aEnd[0]), sec(first))
	}
}

// HLS numbers of a rendition survive refreshes and a source whose timeline goes back (backup source)
func TestHLSNumbers(t *testing.T) {
	h := &Hub{}
	a := &dashRep{initURL: "a", mediaTpl: "x", base: "http://s/"}
	b := &dashRep{initURL: "b", mediaTpl: "x", base: "http://s/"}
	mk := func(r *dashRep, from, n int) []piece {
		var l []piece
		for i := 0; i < n; i++ {
			s := int64(from+2*i) * 90000
			l = append(l, piece{rep: r, start: s, end: s + 180000})
		}
		return l
	}
	m1 := h.number("v", mk(a, 1000, 5))
	m2 := h.number("v", append(mk(a, 1004, 3), mk(b, 1010, 2)...))
	if m1[2].seq != m2[0].seq || m2[2].seq != m1[4].seq || m2[3].seq != m1[4].seq+1 || !m2[3].tag || m2[3].disc != 1 {
		t.Fatalf("numbers moved: %+v / %+v", m1, m2)
	}
	m3 := h.number("v", mk(a, 100, 3)) // other source, earlier timeline
	if m3[0].seq != m2[4].seq+1 || !m3[0].tag || m3[0].disc != 2 || m3[2].seq != m3[0].seq+2 {
		t.Fatalf("after the timeline went back: %+v (last %+v)", m3, m2[4])
	}
}

// starting in an ad break whose video init is refused (ad tokens expired, 401): the engine starts in the programme
// just before it (the delay is kept), then holds the break (frozen picture + silence) instead of giving up
func TestDashStartDeadAd(t *testing.T) {
	if testing.Short() {
		t.Skip("real time")
	}
	s := &ssaiSrc{ast: time.Now().Truncate(time.Second).Add(-76 * time.Second), adFrom: 66, adTo: 73, hits: map[string]int{}, dead: "/ad/v/init.mp4"}
	srv := httptest.NewServer(s)
	defer srv.Close()
	h := testHub()
	testSettings(t, func(s *Settings) { s.DashDelay, s.Prebuffer = 4, 2 })
	c := Content{ID: 1, Sources: []string{srv.URL + "/live.mpd"}, Enabled: true}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- h.pullDASH(ctx, c.Sources[0], "", &c, func() {}) }()
	time.Sleep(12 * time.Second)
	cancel()
	if err := <-done; err != nil {
		t.Fatalf("pull: %v", err)
	}
	out := readTS(hubBytes(h))
	if len(out.vDTS) < 50 {
		t.Fatalf("%d video frames, want the programme after the ad", len(out.vDTS))
	}
	if first := float64(out.vDTS[0]) / 90000; first < 63.9 || first > 65.1 {
		t.Errorf("starts at %.2f s, want the programme just before the ad break (64 s)", first)
	}
	for i := 1; i < len(out.vDTS); i++ {
		if d := out.vDTS[i] - out.vDTS[i-1]; d <= 0 || d > 90000*11/10 {
			t.Fatalf("video step %.3f s at %.3f s (the refused break must be held)", float64(d)/90000, float64(out.vDTS[i-1])/90000)
		}
	}
	after := 0
	for _, v := range out.vDTS {
		if v >= 73*90000 {
			after++
		}
	}
	if after < 25 {
		t.Errorf("%d frames of the programme after the break", after)
	}
}

// an ad break the ad server refuses (503 on everything) while playing: like XC VM, the programme under it (the
// broadcast, still on the content server) plays instead, with no stall, no jump, the delay kept
func TestDashDeadAdMid(t *testing.T) { deadAd(t, 14, 3, true, true, false) }

// the same at the live edge (the refused ad is the newest, still open period, as on Citytv)
func TestDashDeadAdEdge(t *testing.T) { deadAd(t, 4, 2, false, true, false) }

// nothing under the refused break either: it goes by in real time as a frozen picture with silence
func TestDashDeadAdNoProgramme(t *testing.T) { deadAd(t, 14, 3, false, false, false) }

// the programme under the break is numbered and its encoder cut a short segment at the splice (as on FX): each
// segment plays at its real time, no frame refused, no sound lost
func TestDashDeadAdSplice(t *testing.T) { deadAd(t, 14, 3, false, true, true) }

// the break starts and ends inside a programme segment (it runs over the splice): its rest plays on from its
// key frame already sent, no picture hole at either end
func TestDashDeadAdStraddle(t *testing.T) { deadAdAt(t, 14, 3, false, true, false, 0.5) }

// initOK: the ad's init answers, only its segments are refused (known dead from the read-ahead: no wait at all);
// under: the content server has the programme under the break
func deadAd(t *testing.T, delay, prebuf int, initOK, under, splice bool) {
	deadAdAt(t, delay, prebuf, initOK, under, splice, 0)
}

// deadAdAt: the same with the break shifted by off seconds (off the programme's segment boundaries)
func deadAdAt(t *testing.T, delay, prebuf int, initOK, under, splice bool, off float64) {
	if testing.Short() {
		t.Skip("real time")
	}
	s := &ssaiSrc{ast: time.Now().Truncate(time.Second).Add(-60 * time.Second), adFrom: 63 + off, adTo: 71 + off, hits: map[string]int{}, down: "/ad/", initOK: initOK, noUnder: !under, splice: splice}
	srv := httptest.NewServer(s)
	defer srv.Close()
	h := testHub()
	testSettings(t, func(s *Settings) { s.DashDelay, s.Prebuffer, s.StallTimeout = delay, prebuf, 6 })
	c := Content{ID: 1, Sources: []string{srv.URL + "/live.mpd"}, Enabled: true}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- h.pullDASH(ctx, c.Sources[0], "", &c, func() {}) }()
	maxAhead := 0.0
	for s.now() < 88 {
		select {
		case err := <-done:
			t.Fatalf("pull ended: %v", err)
		case <-time.After(250 * time.Millisecond):
		}
		if pos := h.dashPos.Load(); pos > 0 {
			maxAhead = max(maxAhead, float64(pos)/90000-(s.now()-float64(delay)))
		}
	}
	t.Logf("max lead over real time %.2f s (prebuffer %d s)", maxAhead, prebuf)
	if maxAhead > float64(prebuf)+2.5 { // prebuffer + one 2 s piece
		t.Errorf("the output ran %.1f s ahead of real time (a held break must go at its pace)", maxAhead-float64(prebuf))
	}
	stats := h.dash.Load().stats()
	cancel()
	<-done
	out := readTS(hubBytes(h))
	sec := func(v int64) float64 { return float64(v) / 90000 }
	if len(out.vDTS) < 25*20 {
		t.Fatalf("%d video frames, want ~25 s worth", len(out.vDTS))
	}
	for i := 1; i < len(out.vDTS); i++ {
		if d := out.vDTS[i] - out.vDTS[i-1]; d <= 0 || d > 90000*11/10 {
			t.Fatalf("video step %.3f s at %.3f s", sec(d), sec(out.vDTS[i-1]))
		}
	}
	for i := 1; i < len(out.aPTS); i++ {
		if d := out.aPTS[i] - out.aPTS[i-1]; d < 960 || d > 2880+90 {
			var near []string
			for j := max(0, i-4); j < min(len(out.aPTS), i+3); j++ {
				near = append(near, fmt.Sprintf("%.4f", sec(out.aPTS[j])))
			}
			var vnear []string
			for _, v := range out.vDTS {
				if sec(v) > sec(out.aPTS[i])-1.2 && sec(v) < sec(out.aPTS[i])+0.3 {
					vnear = append(vnear, fmt.Sprintf("%.3f", sec(v)))
				}
			}
			t.Fatalf("audio step %d ticks at %.3f s: audio %v video %v", d, sec(out.aPTS[i]), near, vnear)
		}
	}
	if gap := math.Abs(sec(out.vDTS[len(out.vDTS)-1]) - sec(out.aPTS[len(out.aPTS)-1])); gap > 1.5 {
		t.Errorf("audio and video end %.2f s apart", gap)
	}
	if stats["skipped"].(int64) != 0 {
		t.Errorf("nothing may be skipped: %v", stats)
	}
	inAd := 0
	for _, v := range out.vDTS {
		if sec(v) >= s.adFrom+0.5 && sec(v) < s.adTo-0.5 {
			inAd++
		}
	}
	if under {
		for i := 1; i < len(out.vDTS); i++ { // the programme all along: one frame after the other
			if d := out.vDTS[i] - out.vDTS[i-1]; d > 3600*2 {
				t.Errorf("video hole %.3f s at %.3f s under the break", sec(d), sec(out.vDTS[i-1]))
				break
			}
		}
		if stats["filled"].(int64) == 0 || stats["held"].(int64) != 0 || inAd < 25*int(s.adTo-s.adFrom-1)*9/10 {
			t.Errorf("want the programme under the break (%d frames in it): %v", inAd, stats)
		}
	} else if stats["held"].(int64) == 0 || inAd > 2*int(s.adTo-s.adFrom) {
		t.Errorf("want the break held as a frozen picture (%d frames in it): %v", inAd, stats)
	}
	after := 0
	for _, v := range out.vDTS {
		if sec(v) >= 71.5 {
			after++
		}
	}
	if after < 25 {
		t.Errorf("%d frames of the programme after the ad", after)
	}
	t.Logf("video %.2f -> %.2f s (%d frames), audio -> %.2f s, stats %v", sec(out.vDTS[0]), sec(out.vDTS[len(out.vDTS)-1]), len(out.vDTS), sec(out.aPTS[len(out.aPTS)-1]), stats)
}

// testSettings: changes the engine settings for one test, under their lock (downloads read them meanwhile)
func testSettings(t *testing.T, f func(*Settings)) {
	setMu.Lock()
	old := set
	f(&set)
	setMu.Unlock()
	t.Cleanup(func() {
		setMu.Lock()
		set = old
		setMu.Unlock()
	})
}

// an ad server serving the same ad file in each break (the same addresses, numbered from 1): the second break plays
// from what the first one downloaded. Before, a file played went 15 s later even though the next break listed it:
// the buffer fell at once to that break (every few minutes on such channels) and the files were downloaded again
func TestDashAdServedTwice(t *testing.T) {
	if testing.Short() {
		t.Skip("real time")
	}
	s := &ssaiSrc{ast: time.Now().Truncate(time.Second).Add(-40 * time.Second), adFrom: 44, adTo: 48, again: 18, hits: map[string]int{}}
	srv := httptest.NewServer(s)
	defer srv.Close()
	events := panelEvents(t)
	testSettings(t, func(s *Settings) { s.DashDelay, s.Prebuffer = 24, 2 })
	h := testHub()
	h.id = 9894
	c := Content{ID: 9894, Sources: []string{srv.URL + "/live.mpd"}, Enabled: true}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- h.pullDASH(ctx, c.Sources[0], "", &c, func() {}) }()
	var played2 bool
	for end := time.Now().Add(80 * time.Second); time.Now().Before(end) && !played2; time.Sleep(250 * time.Millisecond) {
		played2 = float64(h.dashPos.Load())/90000 > s.adTo+s.again+3
	}
	rb := h.margin.moves[moveRebuffer].Load()
	cancel()
	if err := <-done; err != nil {
		t.Fatalf("pull: %v", err)
	}
	s.mu.Lock()
	v1, a1 := s.hits["/ad/v/1.m4s"], s.hits["/ad/a/1.m4s"]
	s.mu.Unlock()
	var fell []string
	for _, e := range events() {
		if strings.Contains(e, "faster than it plays") {
			fell = append(fell, e)
		}
	}
	t.Logf("second break played %v, ad file 1 downloaded %d (video) %d (audio) times, output ran dry %.1f s, fell %v", played2, v1, a1, float64(rb)/90000, fell)
	if !played2 {
		t.Fatal("the output did not reach the second break")
	}
	if v1 != 1 || a1 != 1 || len(fell) > 0 || rb > 0 {
		t.Fatal("the second break lost what the first one downloaded")
	}
}

// a refused ad break longer than the programme the manifest still lists around it (the break as it plays, a 30 s
// window): the programme under it was looked for in the representation listing the most time, the ad itself, so the
// break was held as a frozen picture until the programme came back instead of playing the programme under it
func TestDashDeadAdLong(t *testing.T) {
	if testing.Short() {
		t.Skip("real time")
	}
	s := &ssaiSrc{ast: time.Now().Truncate(time.Second).Add(-60 * time.Second), adFrom: 63, adTo: 79, hits: map[string]int{}, down: "/ad/", initOK: true}
	srv := httptest.NewServer(s)
	defer srv.Close()
	events := panelEvents(t)
	testSettings(t, func(s *Settings) { s.DashDelay, s.Prebuffer = 26, 4 })
	h := testHub()
	h.id = 9895
	c := Content{ID: 9895, Sources: []string{srv.URL + "/live.mpd"}, Enabled: true}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- h.pullDASH(ctx, c.Sources[0], "", &c, func() {}) }()
	for s.now() < 112 && float64(h.dashPos.Load())/90000 < s.adTo+2 {
		time.Sleep(250 * time.Millisecond)
	}
	st := h.dash.Load().stats()
	cancel()
	<-done
	var held []string
	for _, e := range events() {
		if strings.Contains(e, "ad break unavailable") || strings.Contains(e, "faster than it plays") {
			held = append(held, e)
		}
	}
	t.Logf("output at %.1f s (break %.0f-%.0f s), stats filled %v held %v, events %v", float64(h.dashPos.Load())/90000, s.adFrom, s.adTo, st["filled"], st["held"], held)
	if st["filled"].(int64) == 0 || st["held"].(int64) != 0 || len(held) > 0 {
		t.Fatal("want the programme under the break, not a frozen picture")
	}
}

// the programme under a refused break on shorter segments than its usual ones (cut at the splice, 1.93 s ones): their
// real time, learned when each played, made the break list more segments, not downloaded yet, so the buffer fell at
// once down to the end of the break while they came (seen a few times an hour on such channels: 47 s ready to
// 3-30 s). They go on their real time as soon as they are downloaded, and the one after the break's last is asked
func TestDashDeadAdSpliceLong(t *testing.T) {
	if testing.Short() {
		t.Skip("real time")
	}
	s := &ssaiSrc{ast: time.Now().Truncate(time.Second).Add(-60 * time.Second), adFrom: 63, adTo: 79, hits: map[string]int{}, down: "/ad/", initOK: true, splice: true, drift: 0.9}
	var mu sync.Mutex
	asked := map[string]bool{}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		// the segments the break lists once its real time is known come slowly, like from a busy CDN
		if p := r.URL.Path; p == "/n/v/80.m4s" || p == "/n/v/81.m4s" {
			mu.Lock()
			first := !asked[p]
			asked[p] = true
			mu.Unlock()
			if first {
				time.Sleep(2 * time.Second)
			}
		}
		s.ServeHTTP(w, r)
	}))
	defer srv.Close()
	events := panelEvents(t)
	testSettings(t, func(s *Settings) { s.DashDelay, s.Prebuffer = 26, 4 })
	h := testHub()
	h.id = 9896
	c := Content{ID: 9896, Sources: []string{srv.URL + "/live.mpd"}, Enabled: true}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- h.pullDASH(ctx, c.Sources[0], "", &c, func() {}) }()
	back := s.backAt()
	for s.now() < 115 && float64(h.dashPos.Load())/90000 < back+2 {
		time.Sleep(250 * time.Millisecond)
	}
	st := h.dash.Load().stats()
	rb := h.margin.moves[moveRebuffer].Load() + h.margin.moves[moveHole].Load()
	cancel()
	<-done
	var bad []string
	for _, e := range events() {
		if strings.Contains(e, "ad break unavailable") || strings.Contains(e, "faster than it plays") {
			bad = append(bad, e)
		}
	}
	s.mu.Lock()
	h80, h81 := s.hits["/n/v/80.m4s"], s.hits["/n/v/81.m4s"]
	s.mu.Unlock()
	t.Logf("output at %.1f s (break %.0f-%.1f s), filled %v held %v, output dry %.1f s, segments 80/81 asked %d/%d, events %v",
		float64(h.dashPos.Load())/90000, s.adFrom, back, st["filled"], st["held"], float64(rb)/90000, h80, h81, bad)
	if float64(h.dashPos.Load())/90000 < back || st["filled"].(int64) == 0 || st["held"].(int64) != 0 || len(bad) > 0 || rb > 0 {
		t.Fatal("want the programme under the break with its buffer whole")
	}
}
