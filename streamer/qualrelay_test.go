package main

import (
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

const relayMaster = `#EXTM3U
#EXT-X-VERSION:4
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="en",LANGUAGE="en",DEFAULT=YES,AUTOSELECT=YES,URI="/hlsd/TOK/a0.m3u8"
#EXT-X-STREAM-INF:BANDWIDTH=4100000,RESOLUTION=1280x720,AUDIO="aud"
/hlsd/TOK/v720.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=1600000,RESOLUTION=960x540,AUDIO="aud"
/hlsd/TOK/v540.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=500000,RESOLUTION=640x360,AUDIO="aud"
/hlsd/TOK/v360.m3u8
`

// the app's master: every quality up to the channel's, at this server, numbered alike when the source's token changes;
// a segment asked by several apps is downloaded once
func TestQualRelay(t *testing.T) {
	var calls atomic.Int32
	src := func(tok string) string { return strings.ReplaceAll(relayMaster, "TOK", tok) }
	get := func(u string) ([]byte, string, error) {
		calls.Add(1)
		if strings.HasSuffix(u, ".m3u8") {
			return []byte("#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXT-X-MEDIA-SEQUENCE:7\n#EXTINF:4,\n" + strings.TrimSuffix(u, ".m3u8") + "/7_0.ts\n#EXTINF:4,\nseg/8_360000.ts\n"), u, nil
		}
		return []byte{0x47, 1, 2, 3}, u, nil
	}
	if newQualRelay(get, "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1\n/one.m3u8\n", "http://up/x", "") != nil {
		t.Fatal("a single quality: nothing to relay")
	}
	q := newQualRelay(get, src("t1"), "http://up:81/live/a/b/1.m3u8", "")
	if q == nil {
		t.Fatal("no relay for 3 qualities")
	}
	m := q.masterFor("apptok")
	if strings.Count(m, "#EXT-X-STREAM-INF") != 3 || !strings.Contains(m, `URI="/hlsd/apptok/q0.m3u8"`) || !strings.Contains(m, "\n/hlsd/apptok/q1.m3u8\n") || strings.Contains(m, "up:81") {
		t.Fatalf("app master:\n%s", m)
	}
	if c := newQualRelay(get, src("t1"), "http://up:81/x", "540").masterFor("z"); strings.Count(c, "#EXT-X-STREAM-INF") != 2 || strings.Contains(c, "1280x720") || !strings.Contains(c, "/hlsd/z/q2.m3u8") {
		t.Fatalf("channel at 540p: no quality above it\n%s", c)
	}
	pl, err := q.media(3, "apptok") // the 360p one
	if err != nil || !strings.Contains(pl, "#EXT-X-MEDIA-SEQUENCE:7") || strings.Count(pl, "/hlsd/apptok/q3/") != 2 || strings.Contains(pl, "up:81") {
		t.Fatalf("360p playlist (%v):\n%s", err, pl)
	}
	key := strings.TrimSuffix(strings.TrimPrefix(strings.Split(strings.TrimSpace(pl), "\n")[4], "/hlsd/apptok/q3/"), ".ts")
	if _, err := q.media(3, "other"); err != nil || calls.Load() != 1 {
		t.Fatalf("the playlist is asked once a second at most: %d calls", calls.Load())
	}
	for i := 0; i < 5; i++ {
		if b, err := q.segment(t.Context(), key); err != nil || b[0] != 0x47 {
			t.Fatalf("segment: %v", err)
		}
	}
	if calls.Load() != 2 {
		t.Fatalf("a segment asked 5 times was downloaded %d times", calls.Load()-1)
	}
	if _, err := q.segment(t.Context(), "nosuchkey"); err != errRelayGone {
		t.Fatalf("a key never listed: %v", err)
	}
	if _, err := q.media(9, "apptok"); err != errRelayGone {
		t.Fatalf("no such quality: %v", err)
	}
	q.set(src("t2"), "http://up:81/live/a/b/1.m3u8")
	q.media(3, "apptok")
	q.mu.Lock()
	u := q.pls[3].src
	q.mu.Unlock()
	if u != "http://up:81/hlsd/t2/v360.m3u8" {
		t.Fatalf("after a new master, quality 3 is %s", u)
	}
	if q.inUse() != 1 || q.bytes() != 4 {
		t.Fatalf("in use %d, kept %d B", q.inUse(), q.bytes())
	}
	q.mu.Lock()
	q.prune(time.Now().Add(3 * time.Minute))
	n, size := len(q.segs), q.size
	q.mu.Unlock()
	if n != 0 || size != 0 {
		t.Fatalf("old segments kept: %d (%d B)", n, size)
	}
}

// a restreamer (B) of a NexPanel channel (A) giving it every quality, with Every quality for apps on: its apps get
// every quality and each picks one; its other lines keep one quality; A sees one session
func TestRestreamerAppQualities(t *testing.T) {
	if testing.Short() {
		t.Skip("real time")
	}
	testSettings(t, func(s *Settings) { s.ABRApps = "DuckTV/" })
	o := newCencOrigin(t, 4000)
	lo, _ := cencFixture(t, 400)
	mid, _ := cencFixture(t, 1500)
	o.ladder = []*ladderRep{{"l", 400, 640, 360, lo}, {"m", 1500, 960, 540, mid}, {"h", 4000, 1280, 720, o.v}}
	a := perfChannel(t, o, 9871)
	a.mu.Lock()
	a.cfg.Tracks.RsAll = true
	a.mu.Unlock()
	waitPlaying(t, a, 30*time.Second)
	srv := rsServer(t, a, nil)
	b := getHub(9872, Content{ID: 9872, Sources: []string{srv.URL + "/rs.m3u8"}, Enabled: true, Tracks: trackSel{AppAll: true}})
	t.Cleanup(func() { stopHub(9872, true) })
	var q *qualRelay
	for end := time.Now().Add(40 * time.Second); q == nil && time.Now().Before(end); time.Sleep(200 * time.Millisecond) {
		q = b.qrel.Load()
	}
	if q == nil {
		t.Fatalf("B relays no quality (%s)", b.lastErr)
	}
	bs := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		p := strings.Split(strings.TrimPrefix(r.URL.Path, "/"), "/")
		if p[0] == "hlsd" && (len(p) == 3 || len(p) == 4) {
			serveDashHLS(w, r, p)
			return
		}
		serveHLSPlaylist(w, r, b, &AuthResult{ConnID: "b-" + r.URL.Query().Get("c"), LineID: 1})
	}))
	t.Cleanup(bs.Close)
	const app = "DuckTV/1.0 (Android)"
	m, _ := getUA(t, bs.URL+"/live.m3u8?c=app", app)
	if strings.Count(m, "#EXT-X-STREAM-INF") != 3 || !strings.Contains(m, `TYPE=AUDIO`) || !strings.Contains(m, "RESOLUTION=640x360") {
		t.Fatalf("B's app master:\n%s", m)
	}
	om, _ := getUA(t, bs.URL+"/live.m3u8?c=other", "TiviMate/5")
	if strings.Contains(om, "#EXT-X-STREAM-INF") || !strings.Contains(om, "#EXTINF") {
		t.Fatalf("B's other line: one quality expected\n%s", om)
	}
	var vars []string
	for _, l := range strings.Split(m, "\n") {
		if strings.HasPrefix(l, "/hlsd/") {
			vars = append(vars, l)
		}
	}
	if _, c := getUA(t, bs.URL+vars[2], "TiviMate/5"); c != 404 {
		t.Fatalf("another app asking B's 360p quality: %d", c)
	}
	seg := func(v string) []byte {
		for end := time.Now().Add(20 * time.Second); time.Now().Before(end); time.Sleep(500 * time.Millisecond) {
			pl, _ := getUA(t, bs.URL+v, app)
			var last string
			for _, l := range strings.Split(pl, "\n") {
				if strings.HasPrefix(l, "/hlsd/") {
					last = l
				}
			}
			if last != "" {
				if b, c := getUA(t, bs.URL+last, app); c == 200 && len(b) > 0 {
					return []byte(b)
				}
			}
		}
		return nil
	}
	hi, low := seg(vars[0]), seg(vars[2])
	if hi == nil || low == nil || hi[0] != 0x47 || low[0] != 0x47 || len(low)*3 > len(hi) {
		t.Fatalf("B's app segments: 720p %d B, 360p %d B", len(hi), len(low))
	}
	if n := q.inUse(); n < 2 {
		t.Fatalf("qualities in use: %d", n)
	}
	if time.Since(time.Unix(b.lastData.Load(), 0)) > 10*time.Second {
		t.Fatal("B's own channel stopped")
	}
	st := b.stats(1)
	if fmt.Sprint(st["app_qualities"]) == "0" {
		t.Fatalf("stats: %v", st["app_qualities"])
	}
}
