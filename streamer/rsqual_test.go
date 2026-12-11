package main

import (
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"regexp"
	"strings"
	"sync"
	"testing"
	"time"
)

// rsServer: the HLS output of channel h as the engine serves it: /rs.m3u8 to a restreamer line, /nr.m3u8 to another
// line, /hlsd/... the renditions; limit (optional) slows what it sends of the segments (the restreamer's connection)
func rsServer(t *testing.T, h *Hub, limit *linkLimit) *httptest.Server {
	tok := map[string]*hlsSess{
		"rstok": {token: "rstok", hub: h.id, c: &conn{id: "rs-test", rs: true}},
		"nrtok": {token: "nrtok", hub: h.id, c: &conn{id: "nr-test"}},
	}
	hlsMu.Lock()
	for k, s := range tok {
		s.last = time.Now()
		hlsByTok[k] = s
	}
	hlsMu.Unlock()
	t.Cleanup(func() {
		hlsMu.Lock()
		for k := range tok {
			delete(hlsByTok, k)
		}
		hlsMu.Unlock()
	})
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/rs.m3u8", "/nr.m3u8":
			ds := h.dash.Load()
			if ds == nil {
				http.Error(w, "not yet", 503)
				return
			}
			rs := r.URL.Path == "/rs.m3u8"
			serveDashMaster(w, map[bool]string{true: "rstok", false: "nrtok"}[rs], ds, false, everyQuality(r, &AuthResult{Restreamer: rs}, h))
			return
		}
		p := strings.Split(strings.TrimPrefix(r.URL.Path, "/"), "/")
		if len(p) < 3 || p[0] != "hlsd" {
			http.NotFound(w, r)
			return
		}
		if limit == nil || !strings.HasSuffix(r.URL.Path, ".ts") {
			serveDashHLS(w, r, p)
			return
		}
		rec := httptest.NewRecorder()
		serveDashHLS(rec, r, p)
		time.Sleep(20 * time.Millisecond)
		for k, v := range rec.Header() {
			w.Header()[k] = v
		}
		w.WriteHeader(rec.Code)
		limit.write(w, rec.Body.Bytes())
	}))
	t.Cleanup(srv.Close)
	return srv
}

// getMaster: the master as a restreamer's NexPanel asks it, with adaptive quality on (every) or off
func getMaster(t *testing.T, u string, every bool) string {
	t.Helper()
	req, _ := http.NewRequest("GET", u, nil)
	if every {
		req.Header.Set(hdrQualities, "all")
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	b, _ := io.ReadAll(resp.Body)
	return string(b)
}

func getText(t *testing.T, u string) (string, int) {
	t.Helper()
	resp, err := http.Get(u)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	b, _ := io.ReadAll(resp.Body)
	return string(b), resp.StatusCode
}

var segRe = regexp.MustCompile(`(?m)^(\S+)/(\d+)_(\d+)\.ts$`)

// every quality for restreamers: a restreamer line's master lists the channel's ladder (each its own variant, with its
// frame rate), numbered alike, converted ahead; other lines keep one quality and cannot ask the others; a quality above
// what the channel plays (its adaptive quality lowered it) plays the channel's quality
func TestRestreamerQualities(t *testing.T) {
	if testing.Short() {
		t.Skip("real time")
	}
	o := newCencOrigin(t, 4000)
	lo, _ := cencFixture(t, 400)
	mid, _ := cencFixture(t, 1500)
	o.ladder = []*ladderRep{{"l", 400, 640, 360, lo}, {"m", 1500, 960, 540, mid}, {"h", 4000, 1280, 720, o.v}}
	h := perfChannel(t, o, 9851)
	ds := waitPlaying(t, h, 30*time.Second)
	srv := rsServer(t, h, nil)

	m := getMaster(t, srv.URL+"/rs.m3u8", true)
	if n := strings.Count(m, "#EXT-X-STREAM-INF"); n != 1 {
		t.Fatalf("option off: the restreamer gets %d qualities\n%s", n, m)
	}
	h.mu.Lock()
	h.cfg.Tracks.RsAll = true
	h.mu.Unlock()
	if m := getMaster(t, srv.URL+"/rs.m3u8", false); strings.Count(m, "#EXT-X-STREAM-INF") != 1 {
		t.Fatalf("a restreamer not asking (adaptive off, other software) gets every quality:\n%s", m)
	}
	m = getMaster(t, srv.URL+"/rs.m3u8", true)
	for _, want := range []string{"RESOLUTION=1280x720", "RESOLUTION=960x540", "RESOLUTION=640x360", "FRAME-RATE=25.000", `AUDIO="aud"`} {
		if !strings.Contains(m, want) {
			t.Fatalf("restreamer master without %s:\n%s", want, m)
		}
	}
	if n := strings.Count(m, "#EXT-X-STREAM-INF"); n != 3 || strings.Index(m, "1280x720") > strings.Index(m, "640x360") {
		t.Fatalf("restreamer master: %d qualities (highest first expected)\n%s", n, m)
	}
	nm := getMaster(t, srv.URL+"/nr.m3u8", true)
	if n := strings.Count(nm, "#EXT-X-STREAM-INF"); n != 1 || strings.Contains(nm, "FRAME-RATE") {
		t.Fatalf("other line: %d qualities\n%s", n, nm)
	}
	var vars []string // highest first (the audio rendition's address is inside its EXT-X-MEDIA line)
	for _, l := range strings.Split(m, "\n") {
		if strings.HasPrefix(l, "/hlsd/") {
			vars = append(vars, l)
		}
	}
	if len(vars) != 3 {
		t.Fatalf("variants: %v", vars)
	}
	// every quality numbered like the channel's own video
	var main string
	for _, l := range strings.Split(nm, "\n") {
		if strings.HasPrefix(l, "/hlsd/") {
			main = l
		}
	}
	at := func(pl string) map[string]string {
		out := map[string]string{}
		for _, s := range segRe.FindAllStringSubmatch(pl, -1) {
			out[s[2]] = s[3]
		}
		return out
	}
	var lists [3]string
	deadline := time.Now().Add(20 * time.Second)
	for {
		ok := true
		for i, v := range vars {
			lists[i], _ = getText(t, srv.URL+v)
			if len(at(lists[i])) < 3 {
				ok = false
			}
		}
		if ok || time.Now().After(deadline) {
			break
		}
		time.Sleep(500 * time.Millisecond)
	}
	mp, _ := getText(t, srv.URL+main)
	ref := at(mp)
	for i, pl := range lists {
		got := at(pl)
		if len(got) < 3 {
			t.Fatalf("quality %d lists %d segments after 20 s:\n%s", i, len(got), pl)
		}
		for seq, start := range got {
			if r, ok := ref[seq]; ok && r != start {
				t.Fatalf("quality %d: segment %s starts at %s, the channel's own at %s", i, seq, start, r)
			}
		}
	}
	// segments: TS, the 360p one smaller than the 720p one; converted ahead (ready before being asked)
	seg := func(pl string) (string, string) {
		s := segRe.FindAllStringSubmatch(pl, -1)
		last := s[len(s)-1]
		return last[0], last[1]
	}
	u720, _ := seg(lists[0])
	u360, rid360 := seg(lists[2])
	b720, c720 := getText(t, srv.URL+"/hlsd/rstok/"+u720)
	b360, c360 := getText(t, srv.URL+"/hlsd/rstok/"+u360)
	if c720 != 200 || c360 != 200 || b720[0] != 0x47 || b360[0] != 0x47 || len(b360)*3 > len(b720) {
		t.Fatalf("segments: 720p %d (%d B), 360p %d (%d B)", c720, len(b720), c360, len(b360))
	}
	ds.mu.Lock()
	seen := len(ds.rsSeen)
	ds.mu.Unlock()
	if seen != 3 {
		t.Fatalf("qualities converted ahead: %d, want 3", seen)
	}
	// another line cannot ask a restreamer quality
	if _, c := getText(t, srv.URL+"/hlsd/nrtok/"+rid360+".m3u8"); c != 404 {
		t.Fatalf("other line asking the 360p quality: %d", c)
	}
	// the channel goes down to 360p (adaptive quality): the 720p quality plays 360p from then on
	reps := ds.refPeriod()
	ids := qualityIDs(dashQualities(hlsVideo(reps)))
	var q360, q720 string
	for i, r := range hlsVideo(reps) {
		switch r.height {
		case 360:
			q360 = ids[i]
		case 720:
			q720 = ids[i]
		}
	}
	from := h.dashPos.Load() + 4*90000
	ds.stepTo(q360, from)
	var after, capped int
	for _, pc := range ds.line(slot{kind: "video", id: q720}) {
		if pc.start >= from {
			after++
			if pc.rep.height == 360 {
				capped++
			}
		} else if pc.rep.height != 720 {
			t.Fatalf("before the step the 720p quality plays %dp", pc.rep.height)
		}
	}
	if after == 0 || capped != after {
		t.Fatalf("after the step: %d of %d segments of the 720p quality in 360p", capped, after)
	}
	for _, pc := range ds.line(slot{kind: "video", id: q360}) {
		if pc.rep.height != 360 {
			t.Fatalf("the 360p quality plays %dp", pc.rep.height)
		}
	}
	t.Logf("master:\n%s", m)
}

// HLS adaptive quality's rules on what an HLS pull measures
func TestHLSABRRules(t *testing.T) {
	h := &Hub{id: 1}
	h.cfg.Tracks.Adaptive = true
	master := "#EXTM3U\n" +
		"#EXT-X-STREAM-INF:BANDWIDTH=4000000,RESOLUTION=1280x720,CODECS=\"avc1.64001f,mp4a.40.2\",FRAME-RATE=50\nhi.m3u8\n" +
		"#EXT-X-STREAM-INF:BANDWIDTH=1500000,RESOLUTION=960x540,CODECS=\"avc1.64001f,mp4a.40.2\",FRAME-RATE=50\nmid.m3u8\n" +
		"#EXT-X-STREAM-INF:BANDWIDTH=400000,RESOLUTION=640x360,CODECS=\"avc1.64001f,mp4a.40.2\",FRAME-RATE=50\nlo.m3u8\n" +
		"#EXT-X-STREAM-INF:BANDWIDTH=9000000,RESOLUTION=1920x1080,CODECS=\"hvc1.1.6.L120,mp4a.40.2\"\nhevc.m3u8\n"
	if newHLSABR(h, "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000\nv.m3u8\n", "http://x/m.m3u8", "http://x/v.m3u8") != nil {
		t.Fatal("one quality: nothing to adapt")
	}
	ui, uu := abrInterval, abrUpAfter
	abrInterval, abrUpAfter = 0, 0
	t.Cleanup(func() { abrInterval, abrUpAfter = ui, uu })
	a := newHLSABR(h, master, "http://x/m.m3u8", "http://x/hi.m3u8")
	if a == nil || len(a.l) != 3 || a.uri() != "http://x/hi.m3u8" || qLabel(a.l[0]) != "360p50" {
		t.Fatalf("ladder: %+v", a)
	}
	sec := time.Second
	// at the live edge, fast: stays
	for i := 0; i < 3; i++ {
		if j := a.next(1000000, 0, 400*time.Millisecond, 2*sec, 0, false); j >= 0 {
			t.Fatalf("fast: goes to %d", j)
		}
	}
	// the source publishes late (behind by 2, downloads fast): the connection is not the cause, stays
	if j := a.next(1000000, 0, 200*time.Millisecond, 2*sec, 2, false); j >= 0 {
		t.Fatalf("late source: goes to %d", j)
	}
	// a download that would take far longer than its segment lasts is given up for the quality the connection carries
	if j := a.abandon(125000, 1000000, sec, sec, 2*sec); j != 0 {
		t.Fatalf("1 MB at 1 Mb/s: abandon for %d", j)
	}
	if j := a.abandon(900000, 1000000, sec, sec, 2*sec); j != -1 {
		t.Fatalf("almost done: abandon for %d", j)
	}
	if j := a.abandon(60000, -1, sec, sec, 2*sec); j != 0 {
		t.Fatalf("no length, 0.5 Mb/s: abandon for %d", j)
	}
	// 1 Mb/s: 1 MB segments take 8 s for 2 s: down to the best one using 80 % of it at most (360p)
	b := newHLSABR(h, master, "http://x/m.m3u8", "http://x/hi.m3u8")
	now := time.Now()
	b.bw.clock = func() time.Time { return now }
	b.next(1000000, 0, 8*sec, 2*sec, 1, false)
	j := b.next(1000000, 0, 8*sec, 2*sec, 3, false)
	if j != 0 {
		t.Fatalf("1 Mb/s: goes to %d", j)
	}
	b.switched(j, 3)
	// back on a fast link, at the live edge: up again
	for i := 0; i < 6; i++ {
		now = now.Add(2 * sec)
		b.next(100000, 0, 20*time.Millisecond, 2*sec, 0, false)
	}
	if j := b.next(100000, 0, 20*time.Millisecond, 2*sec, 0, false); j != 2 {
		t.Fatalf("fast again: goes to %d", j)
	}
	// the option off: back to the top quality
	h.cfg.Tracks.Adaptive = false
	if j := b.next(100000, 0, 20*time.Millisecond, 2*sec, 0, false); j != 2 {
		t.Fatalf("option off: goes to %d", j)
	}
	// a reconnect within 2 minutes starts on the quality it had
	h.cfg.Tracks.Adaptive = true
	c := abrCarry{q: "400000", bw: 1e6, at: time.Now(), src: "s"}
	r := newHLSABR(h, master, "http://x/m.m3u8", "http://x/hi.m3u8")
	r.resume(c, "s")
	if r.uri() != "http://x/lo.m3u8" {
		t.Fatalf("resumed on %s", r.uri())
	}
	r2 := newHLSABR(h, master, "http://x/m.m3u8", "http://x/hi.m3u8")
	r2.resume(c, "other")
	if r2.uri() != "http://x/hi.m3u8" {
		t.Fatalf("another source resumed on %s", r2.uri())
	}
}

// a restreamer's NexPanel (B) restreams channel A's HLS with every quality: on a slow connection to A it goes down
// to the quality it carries, then up again, in the same connection (no reconnect), the picture going on
func TestRestreamerAdapts(t *testing.T) {
	if testing.Short() {
		t.Skip("real time")
	}
	testSettings(t, func(s *Settings) { s.StallTimeout = 20 })
	ui, uu := abrInterval, abrUpAfter
	abrInterval, abrUpAfter = 3*time.Second, 20*time.Second
	t.Cleanup(func() { abrInterval, abrUpAfter = ui, uu })
	o := newCencOrigin(t, 4000)
	lo, _ := cencFixture(t, 400)
	mid, _ := cencFixture(t, 1500)
	o.ladder = []*ladderRep{{"l", 400, 640, 360, lo}, {"m", 1500, 960, 540, mid}, {"h", 4000, 1280, 720, o.v}}
	a := perfChannel(t, o, 9852)
	a.mu.Lock()
	a.cfg.Tracks.RsAll = true
	a.mu.Unlock()
	waitPlaying(t, a, 30*time.Second)
	var link linkLimit
	link.kbps.Store(20000)
	srv := rsServer(t, a, &link)
	b := getHub(9853, Content{ID: 9853, Sources: []string{srv.URL + "/rs.m3u8"}, Enabled: true, Tracks: trackSel{Adaptive: true}})
	t.Cleanup(func() { stopHub(9853, true) })
	var abr *hlsABR
	for end := time.Now().Add(40 * time.Second); abr == nil && time.Now().Before(end); time.Sleep(200 * time.Millisecond) {
		abr = b.habr.Load()
	}
	if abr == nil {
		t.Fatalf("B: no adaptive quality on A's restreamer HLS (%s)", b.lastErr)
	}
	playing := func() string {
		s := abr.stats(true)
		return fmt.Sprint(s["playing"])
	}
	var gap time.Duration
	watch := func(d time.Duration, done func() bool) bool {
		for end := time.Now().Add(d); time.Now().Before(end); time.Sleep(200 * time.Millisecond) {
			if b.habr.Load() != abr {
				t.Fatalf("B reconnected (%s)", b.lastErr)
			}
			if g := time.Since(time.Unix(b.lastData.Load(), 0)); b.lastData.Load() > 0 {
				gap = max(gap, g)
			}
			if done != nil && done() {
				return true
			}
		}
		return false
	}
	watch(15*time.Second, nil)
	if p := playing(); p != "720p25" {
		t.Fatalf("B at 20 Mb/s: %s", p)
	}
	link.kbps.Store(1000)
	if !watch(60*time.Second, func() bool { return playing() == "360p25" }) {
		t.Fatalf("B at 1 Mb/s: %s %v", playing(), abr.stats(true))
	}
	t.Logf("1 Mb/s: %v", abr.stats(true))
	link.kbps.Store(20000)
	if !watch(90*time.Second, func() bool { return playing() == "720p25" }) {
		t.Fatalf("B back at 20 Mb/s: %s %v", playing(), abr.stats(true))
	}
	t.Logf("switches %d, longest gap %v, stats %v", abr.switches.Load(), gap, abr.stats(true))
	if gap > 6*time.Second {
		t.Fatalf("B's picture stopped for %v", gap)
	}
}

// the restreamer turns it on per channel: B's channel without adaptive quality asks one quality and plays it; a
// backup source with a single quality plays normally on a channel with adaptive quality on
func TestRestreamerOptIn(t *testing.T) {
	if testing.Short() {
		t.Skip("real time")
	}
	o := newCencOrigin(t, 4000)
	lo, _ := cencFixture(t, 400)
	o.ladder = []*ladderRep{{"l", 400, 640, 360, lo}, {"h", 4000, 1280, 720, o.v}}
	a := perfChannel(t, o, 9854)
	a.mu.Lock()
	a.cfg.Tracks.RsAll = true
	a.mu.Unlock()
	waitPlaying(t, a, 30*time.Second)
	srv := rsServer(t, a, nil)
	playing := func(h *Hub, src int) {
		t.Helper()
		for end := time.Now().Add(40 * time.Second); time.Now().Before(end); time.Sleep(200 * time.Millisecond) {
			h.mu.Lock()
			idx := h.srcIdx
			h.mu.Unlock()
			if h.lastData.Load() > 0 && time.Now().Unix()-h.lastData.Load() <= 3 && idx == src {
				return
			}
		}
		t.Fatalf("channel %d: not playing source %d (%s)", h.id, src+1, h.lastErr)
	}
	off := getHub(9855, Content{ID: 9855, Sources: []string{srv.URL + "/rs.m3u8"}, Enabled: true})
	t.Cleanup(func() { stopHub(9855, true) })
	playing(off, 0)
	if off.habr.Load() != nil {
		t.Fatal("adaptive quality off: B asked every quality")
	}
	bk := getHub(9856, Content{ID: 9856, Sources: []string{srv.URL + "/gone.m3u8", srv.URL + "/nr.m3u8"}, Enabled: true, Tracks: trackSel{Adaptive: true}})
	t.Cleanup(func() { stopHub(9856, true) })
	playing(bk, 1)
	if bk.habr.Load() != nil {
		t.Fatal("single quality backup: adaptive quality running")
	}
	time.Sleep(6 * time.Second)
	playing(bk, 1)
}

// ringTap: everything hub h writes from now on, read like a viewer (stop() returns it)
func ringTap(h *Hub) (stop func() []byte) {
	var mu sync.Mutex
	var all []byte
	done := make(chan struct{})
	h.rmu.RLock()
	off := h.w
	h.rmu.RUnlock()
	go func() {
		for {
			select {
			case <-done:
				return
			case <-time.After(200 * time.Millisecond):
			}
			h.rmu.RLock()
			mu.Lock()
			off = max(off, h.w-int64(ringSize)+188*1024)
			for off < h.w {
				i := off % int64(ringSize)
				k := min(h.w-off, int64(ringSize)-i)
				all = append(all, h.buf[i:i+k]...)
				off += k
			}
			mu.Unlock()
			h.rmu.RUnlock()
		}
	}()
	return func() []byte {
		close(done)
		mu.Lock()
		defer mu.Unlock()
		return all
	}
}

// B switching between A's restreamer qualities of other frame rates and decode delays: B's picture goes on without
// a hole and its decode times keep going up (A gives every quality the same decode delay)
func TestRestreamerSwitchDelay(t *testing.T) {
	if testing.Short() {
		t.Skip("real time")
	}
	testSettings(t, func(s *Settings) { s.StallTimeout = 20 })
	ui, uu := abrInterval, abrUpAfter
	abrInterval, abrUpAfter = 3*time.Second, 20*time.Second
	t.Cleanup(func() { abrInterval, abrUpAfter = ui, uu })
	hi := delayFixture(t, "d50bf1", "1280x720", 50, "bframes=1:b-pyramid=none", 3000)
	lo := delayFixture(t, "d25bf3", "640x360", 25, "bframes=3:b-pyramid=normal", 500)
	o := newCencOrigin(t, 3000)
	o.ladder = []*ladderRep{{"l", 500, 640, 360, lo}, {"h", 3000, 1280, 720, hi}}
	a := perfChannel(t, o, 9862)
	a.mu.Lock()
	a.cfg.Tracks.RsAll = true
	a.mu.Unlock()
	waitPlaying(t, a, 30*time.Second)
	var link linkLimit
	link.kbps.Store(20000)
	srv := rsServer(t, a, &link)
	b := getHub(9863, Content{ID: 9863, Sources: []string{srv.URL + "/rs.m3u8"}, Enabled: true, Tracks: trackSel{Adaptive: true}})
	t.Cleanup(func() { stopHub(9863, true) })
	b.join()
	defer b.leave()
	var abr *hlsABR
	for end := time.Now().Add(40 * time.Second); abr == nil && time.Now().Before(end); time.Sleep(200 * time.Millisecond) {
		abr = b.habr.Load()
	}
	if abr == nil {
		t.Fatalf("B: no adaptive quality (%s)", b.lastErr)
	}
	playing := func() string { return fmt.Sprint(abr.stats(true)["playing"]) }
	until := func(d time.Duration, prefix string) {
		for end := time.Now().Add(d); time.Now().Before(end); time.Sleep(200 * time.Millisecond) {
			if strings.HasPrefix(playing(), prefix) {
				return
			}
		}
		t.Fatalf("B never played %s (playing %s)", prefix, playing())
	}
	until(30*time.Second, "720p")
	stop := ringTap(b)
	time.Sleep(6 * time.Second)
	link.kbps.Store(1000)
	until(40*time.Second, "360p")
	time.Sleep(6 * time.Second)
	link.kbps.Store(20000)
	until(60*time.Second, "720p")
	time.Sleep(10 * time.Second)
	v, _ := tsFrames(stop())
	switches, lastSPS := 0, ""
	for i := 1; i < len(v); i++ {
		if v[i].dts <= v[i-1].dts {
			t.Errorf("B: decode time goes back %.1f ms at frame %d", float64(v[i].dts-v[i-1].dts)/90, i)
		}
		changed := v[i].sps != "" && lastSPS != "" && v[i].sps != lastSPS
		if v[i].sps != "" {
			lastSPS = v[i].sps
		}
		if !changed || i < 30 {
			continue
		}
		var oldEnd, newStart int64 = 0, 1 << 62
		for _, f := range v[max(0, i-30):i] {
			oldEnd = max(oldEnd, f.pts)
		}
		for _, f := range v[i:min(len(v), i+30)] {
			newStart = min(newStart, f.pts)
		}
		gap := newStart - oldEnd - (v[i-1].dts - v[i-2].dts)
		t.Logf("B switch at frame %d: picture gap %.1f ms", i, float64(gap)/90)
		if gap > 90*25 || gap < -90*25 {
			t.Errorf("B switch at frame %d: the picture jumps %.1f ms", i, float64(gap)/90)
		}
		switches++
	}
	if switches < 2 {
		t.Fatalf("B: %d quality changes in its output (%d frames), want 2", switches, len(v))
	}
}

// getUA: a GET with the app's user agent
func getUA(t *testing.T, u, ua string) (string, int) {
	t.Helper()
	req, _ := http.NewRequest("GET", u, nil)
	req.Header.Set("User-Agent", ua)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	b, _ := io.ReadAll(resp.Body)
	return string(b), resp.StatusCode
}

// every quality for apps: on a channel with the option on, a line whose user agent has one of Settings' apps (any case)
// gets the channel's ladder and can play each quality; another app, the option off or no app set keep one quality
func TestAppQualities(t *testing.T) {
	if testing.Short() {
		t.Skip("real time")
	}
	testSettings(t, func(s *Settings) { s.ABRApps = "  \nDuckTV/\n" })
	o := newCencOrigin(t, 4000)
	lo, _ := cencFixture(t, 400)
	mid, _ := cencFixture(t, 1500)
	o.ladder = []*ladderRep{{"l", 400, 640, 360, lo}, {"m", 1500, 960, 540, mid}, {"h", 4000, 1280, 720, o.v}}
	h := perfChannel(t, o, 9861)
	waitPlaying(t, h, 30*time.Second)
	srv := rsServer(t, h, nil)
	const app, other = "DuckTV/1.0 (Android; TV)", "TiviMate/5.1.6 (Android)"
	n := func(ua string) int {
		m, _ := getUA(t, srv.URL+"/nr.m3u8", ua)
		return strings.Count(m, "#EXT-X-STREAM-INF")
	}
	if c := n(app); c != 1 {
		t.Fatalf("option off: the app gets %d qualities", c)
	}
	h.mu.Lock()
	h.cfg.Tracks.AppAll = true
	h.mu.Unlock()
	if c := n(app); c != 3 {
		t.Fatalf("option on: the app gets %d qualities, want 3", c)
	}
	if c := n("ducktv/2.0 (android; mobile)"); c != 3 {
		t.Fatalf("the app in lower case gets %d qualities", c)
	}
	if c := n(other); c != 1 {
		t.Fatalf("another app gets %d qualities", c)
	}
	m, _ := getUA(t, srv.URL+"/nr.m3u8", app)
	var vars []string
	for _, l := range strings.Split(m, "\n") {
		if strings.HasPrefix(l, "/hlsd/") {
			vars = append(vars, l)
		}
	}
	low := vars[len(vars)-1] // highest first: the 360p one
	if _, c := getUA(t, srv.URL+low, other); c != 404 {
		t.Fatalf("another app asking the 360p quality: %d", c)
	}
	var pl string
	deadline := time.Now().Add(20 * time.Second)
	for {
		pl, _ = getUA(t, srv.URL+low, app)
		if len(segRe.FindAllStringSubmatch(pl, -1)) >= 2 || time.Now().After(deadline) {
			break
		}
		time.Sleep(500 * time.Millisecond)
	}
	s := segRe.FindAllStringSubmatch(pl, -1)
	if len(s) < 2 {
		t.Fatalf("360p playlist after 20 s:\n%s", pl)
	}
	b, c := getUA(t, srv.URL+"/hlsd/nrtok/"+s[len(s)-1][0], app)
	if c != 200 || len(b) == 0 || b[0] != 0x47 {
		t.Fatalf("360p segment for the app: %d (%d B)", c, len(b))
	}
	testSettings(t, func(s *Settings) { s.ABRApps = "" })
	if c := n(app); c != 1 {
		t.Fatalf("no app set: the app gets %d qualities", c)
	}
}

// an app viewer playing a lower quality changes nothing for the others: the channel keeps its own quality (adaptive
// quality on, no switch), another app viewer keeps getting the top quality, other apps keep the top quality alone
func TestAppLowDoesNotLowerOthers(t *testing.T) {
	if testing.Short() {
		t.Skip("real time")
	}
	testSettings(t, func(s *Settings) { s.ABRApps = "DuckTV/" })
	o := newCencOrigin(t, 4000)
	lo, _ := cencFixture(t, 400)
	o.ladder = []*ladderRep{{"l", 400, 640, 360, lo}, {"h", 4000, 1280, 720, o.v}}
	h := getHub(9862, Content{ID: 9862, Sources: []string{o.url()}, Enabled: true, DRMKeys: cencKID + ":" + cencKey,
		Tracks: trackSel{Adaptive: true, AppAll: true}})
	t.Cleanup(func() { stopHub(9862, true) })
	ds := waitPlaying(t, h, 30*time.Second)
	srv := rsServer(t, h, nil)
	const app = "DuckTV/1.0 (Android)"
	m, _ := getUA(t, srv.URL+"/nr.m3u8", app)
	var vars []string
	for _, l := range strings.Split(m, "\n") {
		if strings.HasPrefix(l, "/hlsd/") {
			vars = append(vars, l)
		}
	}
	if len(vars) != 2 {
		t.Fatalf("app master:\n%s", m)
	}
	hi, low := vars[0], vars[1]
	last := func(v string) []byte {
		pl, _ := getUA(t, srv.URL+v, app)
		s := segRe.FindAllStringSubmatch(pl, -1)
		if len(s) == 0 {
			return nil
		}
		b, c := getUA(t, srv.URL+"/hlsd/nrtok/"+s[len(s)-1][0], app)
		if c != 200 {
			return nil
		}
		return []byte(b)
	}
	var lowN, hiN, lowB, hiB int
	for end := time.Now().Add(25 * time.Second); time.Now().Before(end); time.Sleep(time.Second) {
		if b := last(low); b != nil {
			lowN++
			lowB = len(b)
		}
		if b := last(hi); b != nil {
			hiN++
			hiB = len(b)
		}
	}
	if lowN < 10 || hiN < 10 {
		t.Fatalf("segments: low %d high %d", lowN, hiN)
	}
	if hiB <= lowB*3 {
		t.Fatalf("the top quality viewer got %d B segments, the low one %d B: not the top quality", hiB, lowB)
	}
	st := ds.abrStats()
	if fmt.Sprint(st["playing"]) != "720p25" || fmt.Sprint(st["switches"]) != "0" {
		t.Fatalf("the channel's own quality moved: %v", st)
	}
	om, _ := getUA(t, srv.URL+"/nr.m3u8", "TiviMate/5")
	if strings.Count(om, "#EXT-X-STREAM-INF") != 1 || !strings.Contains(om, "RESOLUTION=1280x720") {
		t.Fatalf("another app's master:\n%s", om)
	}
}
