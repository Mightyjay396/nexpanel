package main

import (
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// how the HLS test origin answers one request of a segment
type hlsMode int

const (
	hlsNormal   hlsMode = iota
	hlsHalfHang         // half the segment, then nothing (the connection stays open)
	hlsNoAnswer         // no answer at all
	hlsTrickle          // the whole segment in 20 pieces over hlsOrigin.trickle
)

// hlsOrigin: a live HLS source (2 s segments, 5 listed); plan says how try `try` (1 = first) of segment n is answered
type hlsOrigin struct {
	mu        sync.Mutex
	gen       tsGen
	segs      map[int][]byte
	tries     map[int]int
	asked     map[int]time.Time // the first request of a segment
	done      map[int]time.Time // when a segment was fully sent
	lists     atomic.Int32
	start     time.Time
	plan      func(n, try int) hlsMode
	trickle   time.Duration
	openDelay time.Duration // the first playlist answers that late
	discAt    int           // #EXT-X-DISCONTINUITY before that segment (0: none)
}

func newHLSOrigin(t *testing.T, plan func(n, try int) hlsMode) (*hlsOrigin, *httptest.Server) {
	o := &hlsOrigin{segs: map[int][]byte{}, tries: map[int]int{}, asked: map[int]time.Time{}, done: map[int]time.Time{}, start: time.Now(), plan: plan}
	srv := httptest.NewServer(o)
	t.Cleanup(srv.Close)
	return o, srv
}

func (o *hlsOrigin) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	last := int(time.Since(o.start) / (2 * time.Second))
	if strings.HasSuffix(r.URL.Path, ".m3u8") {
		if o.lists.Add(1) == 1 && o.openDelay > 0 {
			select {
			case <-time.After(o.openDelay):
			case <-r.Context().Done():
				return
			}
		}
		b := fmt.Sprintf("#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:2\n#EXT-X-MEDIA-SEQUENCE:%d\n", max(0, last-4))
		for n := max(0, last-4); n <= last; n++ {
			if o.discAt > 0 && n == o.discAt {
				b += "#EXT-X-DISCONTINUITY\n"
			}
			b += fmt.Sprintf("#EXTINF:2.0,\nseg%d.ts\n", n)
		}
		w.Header().Set("Content-Type", "application/vnd.apple.mpegurl")
		io.WriteString(w, b)
		return
	}
	var n int
	fmt.Sscanf(strings.TrimPrefix(r.URL.Path, "/seg"), "%d", &n)
	o.mu.Lock()
	if o.segs[n] == nil {
		o.segs[n] = append(o.gen.second(150000), o.gen.second(150000)...)
	}
	b := o.segs[n]
	o.tries[n]++
	try := o.tries[n]
	if try == 1 {
		o.asked[n] = time.Now()
	}
	o.mu.Unlock()
	mode := hlsNormal
	if o.plan != nil {
		mode = o.plan(n, try)
	}
	switch mode {
	case hlsNoAnswer:
		<-r.Context().Done()
		return
	case hlsHalfHang:
		w.Header().Set("Content-Length", fmt.Sprint(len(b)))
		w.Write(b[:len(b)/2])
		w.(http.Flusher).Flush()
		<-r.Context().Done()
		return
	case hlsTrickle:
		w.Header().Set("Content-Length", fmt.Sprint(len(b)))
		for k := 0; k < 20; k++ {
			if _, err := w.Write(b[len(b)*k/20 : len(b)*(k+1)/20]); err != nil {
				return
			}
			w.(http.Flusher).Flush()
			select {
			case <-time.After(o.trickle / 20):
			case <-r.Context().Done():
				return
			}
		}
	default:
		w.Write(b)
	}
	o.mu.Lock()
	if _, ok := o.done[n]; !ok {
		o.done[n] = time.Now()
	}
	o.mu.Unlock()
}

// served: when segment n was fully sent, and in how many requests
func (o *hlsOrigin) served(n int) (asked, done time.Time, tries int) {
	o.mu.Lock()
	defer o.mu.Unlock()
	return o.asked[n], o.done[n], o.tries[n]
}

// waitServed: segment n fully sent within `most` of the test start (false otherwise)
func (o *hlsOrigin) waitServed(n int, most time.Duration) bool {
	for time.Since(o.start) < most {
		if _, d, _ := o.served(n); !d.IsZero() {
			return true
		}
		time.Sleep(100 * time.Millisecond)
	}
	return false
}

// brokenSeg: the segment the tests break, about 16 s into the channel
const brokenSeg = 8

// a segment that stops in the middle (half sent, then nothing): cut after hlsIdle, asked again, the channel goes on
// from it (nothing skipped); before: 30 s on the last picture
func TestHLSSegmentStopsMidway(t *testing.T) {
	if testing.Short() {
		t.Skip("real time")
	}
	testSettings(t, func(st *Settings) { st.StallTimeout, st.ReconnTries, st.ReconnDelay = 15, 3, 3 })
	o, srv := newHLSOrigin(t, func(n, try int) hlsMode {
		if n == brokenSeg && try == 1 {
			return hlsHalfHang
		}
		return hlsNormal
	})
	getHub(990601, Content{Sources: []string{srv.URL + "/live.m3u8"}, Enabled: true, AlwaysOn: true})
	defer stopHub(990601, true)
	if !o.waitServed(brokenSeg+1, 70*time.Second) {
		t.Fatal("the channel did not get past the segment")
	}
	asked, done, tries := o.served(brokenSeg)
	next, _, _ := o.served(brokenSeg + 1)
	t.Logf("RESULT segment that stops midway: complete %.1f s after it was asked, %d requests", done.Sub(asked).Seconds(), tries)
	if done.IsZero() || tries != 2 || done.Sub(asked) > 11*time.Second || done.Sub(asked) < hlsIdle {
		t.Fatalf("complete after %v in %d requests, want about %v in 2", done.Sub(asked), tries, hlsIdle)
	}
	if next.Before(done) {
		t.Fatal("the next segment was asked before the cut one came: it was skipped")
	}
}

// a segment that gets no answer at all: asked again after hlsFirstByte (before: the 20 s of the connection's answer timeout)
func TestHLSSegmentNoAnswer(t *testing.T) {
	if testing.Short() {
		t.Skip("real time")
	}
	testSettings(t, func(st *Settings) { st.StallTimeout, st.ReconnTries, st.ReconnDelay = 15, 3, 3 })
	o, srv := newHLSOrigin(t, func(n, try int) hlsMode {
		if n == brokenSeg && try == 1 {
			return hlsNoAnswer
		}
		return hlsNormal
	})
	getHub(990602, Content{Sources: []string{srv.URL + "/live.m3u8"}, Enabled: true, AlwaysOn: true})
	defer stopHub(990602, true)
	if !o.waitServed(brokenSeg+1, 70*time.Second) {
		t.Fatal("the channel did not get past the segment")
	}
	asked, done, tries := o.served(brokenSeg)
	t.Logf("RESULT segment with no answer: complete %.1f s after it was asked, %d requests", done.Sub(asked).Seconds(), tries)
	if done.IsZero() || tries != 2 || done.Sub(asked) > 12*time.Second || done.Sub(asked) < hlsFirstByte {
		t.Fatalf("complete after %v in %d requests, want about %v in 2", done.Sub(asked), tries, hlsFirstByte)
	}
}

// a slow segment that keeps bringing bytes (14 s for a 2 s segment) is never cut
func TestHLSSlowSegmentNotCut(t *testing.T) {
	if testing.Short() {
		t.Skip("real time")
	}
	testSettings(t, func(st *Settings) { st.StallTimeout, st.ReconnTries, st.ReconnDelay = 30, 3, 3 })
	o, srv := newHLSOrigin(t, func(n, try int) hlsMode {
		if n == brokenSeg {
			return hlsTrickle
		}
		return hlsNormal
	})
	o.trickle = 14 * time.Second
	getHub(990603, Content{Sources: []string{srv.URL + "/live.m3u8"}, Enabled: true, AlwaysOn: true})
	defer stopHub(990603, true)
	if !o.waitServed(brokenSeg, 70*time.Second) {
		t.Fatal("the slow segment never came")
	}
	if !o.waitServed(int(time.Since(o.start)/(2*time.Second))+1, 70*time.Second) { // the ones after it (the late ones are gone)
		t.Fatal("the channel did not go on after the slow segment")
	}
	asked, done, tries := o.served(brokenSeg)
	t.Logf("RESULT slow segment: complete %.1f s after it was asked, %d requests", done.Sub(asked).Seconds(), tries)
	if tries != 1 || done.Sub(asked) < 13*time.Second {
		t.Fatalf("cut: %d requests, complete after %v", tries, done.Sub(asked))
	}
}

// opening keeps the usual timeouts: a source whose first playlist takes 14 s (a channel started on demand) still opens,
// without being asked twice
func TestHLSOpenSlowKept(t *testing.T) {
	if testing.Short() {
		t.Skip("real time")
	}
	testSettings(t, func(st *Settings) { st.StallTimeout, st.ReconnTries, st.ReconnDelay = 15, 3, 3 })
	o, srv := newHLSOrigin(t, nil)
	o.openDelay = 14 * time.Second
	h := getHub(990604, Content{Sources: []string{srv.URL + "/live.m3u8"}, Enabled: true, AlwaysOn: true})
	defer stopHub(990604, true)
	for t0 := time.Now(); h.status() != "online"; time.Sleep(200 * time.Millisecond) {
		if time.Since(t0) > 25*time.Second {
			t.Fatalf("not online 25 s in (%d playlist requests)", o.lists.Load())
		}
	}
	t.Logf("RESULT online %.1f s in", time.Since(o.start).Seconds())
	if time.Since(o.start) < 14*time.Second {
		t.Fatal("online before the playlist came?")
	}
}

// hangProxy: a forward proxy that, once hang is set, answers nothing (the connection stays open)
func hangProxy(t *testing.T, hang *atomic.Bool, hits *atomic.Int32) string {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits.Add(1)
		if hang.Load() {
			<-r.Context().Done()
			return
		}
		out, _ := http.NewRequestWithContext(r.Context(), r.Method, r.URL.String(), nil)
		resp, err := http.DefaultTransport.RoundTrip(out)
		if err != nil {
			w.WriteHeader(502)
			return
		}
		defer resp.Body.Close()
		w.WriteHeader(resp.StatusCode)
		io.Copy(w, resp.Body)
	}))
	t.Cleanup(srv.Close)
	return srv.URL
}

// gaps: the longest wait between two segments fully sent (in time, the lost ones skipped), segments from..to, and
// how many of them were never sent (lost: gone from the playlist meanwhile)
func (o *hlsOrigin) gaps(from, to int) (time.Duration, int) {
	o.mu.Lock()
	defer o.mu.Unlock()
	var most time.Duration
	var prev time.Time
	lost := 0
	for n := from; n <= to; n++ {
		d := o.done[n]
		if d.IsZero() {
			lost++
			continue
		}
		if !prev.IsZero() && d.Sub(prev) > most {
			most = d.Sub(prev)
		}
		prev = d
	}
	return most, lost
}

// the channel's proxy stops answering (no error to fail over on): the request is cut after hlsFirstByte and asked again
// by another proxy of its group, which the channel keeps (no 10 s per segment after that); the hung proxy counts a failure
func TestHLSProxyHangs(t *testing.T) {
	if testing.Short() {
		t.Skip("real time")
	}
	testSettings(t, func(st *Settings) { st.StallTimeout, st.ReconnTries, st.ReconnDelay = 30, 3, 3 })
	setSwitch(t, false)
	setFailover(t, true)
	o, srv := newHLSOrigin(t, nil)
	var hang atomic.Bool
	var hitsA, hitsB atomic.Int32
	a := hangProxy(t, &hang, &hitsA)
	b := fwdProxy(t, 0, &hitsB)
	getHub(990605, Content{Sources: []string{srv.URL + "/live.m3u8"}, Enabled: true, AlwaysOn: true, Proxy: a, ProxyAlts: []string{b}})
	defer stopHub(990605, true)
	if !o.waitServed(5, 30*time.Second) {
		t.Fatal("never played")
	}
	if hitsB.Load() != 0 {
		t.Fatalf("the other proxy asked %d times while the channel's own worked", hitsB.Load())
	}
	hang.Store(true)
	atHang := hitsA.Load()
	if !o.waitServed(16, 60*time.Second) {
		t.Fatalf("stuck after the proxy hung (other proxy asked %d times)", hitsB.Load())
	}
	gap, lost := o.gaps(5, 16)
	t.Logf("RESULT proxy hung: longest wait between two segments %.1f s, %d lost (the test playlist lists 10 s), %d requests to the hung proxy after, %d by the other",
		gap.Seconds(), lost, hitsA.Load()-atHang, hitsB.Load())
	if gap > 13*time.Second || lost > 1 || hitsB.Load() == 0 || hitsA.Load()-atHang > 2 {
		t.Fatalf("wait %v, hung proxy asked %d more times, other %d", gap, hitsA.Load()-atHang, hitsB.Load())
	}
	if pathOf(a).bad == 0 && !pathOf(a).excluded() {
		t.Fatal("the hung proxy counted no failure")
	}
}

// the channel's proxy refuses connections (it is down): asked again at once by another of its group
func TestHLSProxyDown(t *testing.T) {
	if testing.Short() {
		t.Skip("real time")
	}
	testSettings(t, func(st *Settings) { st.StallTimeout, st.ReconnTries, st.ReconnDelay = 30, 3, 3 })
	setSwitch(t, false)
	setFailover(t, true)
	o, srv := newHLSOrigin(t, nil)
	var hitsA, hitsB atomic.Int32
	pa := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hitsA.Add(1)
		out, _ := http.NewRequestWithContext(r.Context(), r.Method, r.URL.String(), nil)
		resp, err := http.DefaultTransport.RoundTrip(out)
		if err != nil {
			w.WriteHeader(502)
			return
		}
		defer resp.Body.Close()
		w.WriteHeader(resp.StatusCode)
		io.Copy(w, resp.Body)
	}))
	b := fwdProxy(t, 0, &hitsB)
	getHub(990606, Content{Sources: []string{srv.URL + "/live.m3u8"}, Enabled: true, AlwaysOn: true, Proxy: pa.URL, ProxyAlts: []string{b}})
	defer stopHub(990606, true)
	if !o.waitServed(5, 30*time.Second) {
		t.Fatal("never played")
	}
	pa.Close() // refused from now on
	if !o.waitServed(12, 50*time.Second) {
		t.Fatalf("stuck after the proxy went down (other proxy asked %d times)", hitsB.Load())
	}
	gap, lost := o.gaps(5, 12)
	t.Logf("RESULT proxy down: longest wait between two segments %.1f s, %d lost, %d by the other proxy", gap.Seconds(), lost, hitsB.Load())
	if gap > 5*time.Second || lost > 0 || hitsB.Load() == 0 {
		t.Fatalf("wait %v, other proxy asked %d", gap, hitsB.Load())
	}
}
