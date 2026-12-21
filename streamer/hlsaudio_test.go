package main

import (
	"context"
	"encoding/binary"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"strconv"
	"strings"
	"testing"
	"time"
)

/* ---------- a tiny TS writer for the tests ---------- */

func tPkt(pid uint16, pusi bool, cc byte, payload []byte) []byte {
	p := make([]byte, tsPkt)
	p[0], p[1], p[2], p[3] = 0x47, byte(pid>>8)&0x1f, byte(pid), 0x10|cc&0x0f
	if pusi {
		p[1] |= 0x40
	}
	n := copy(p[4:], payload)
	for k := 4 + n; k < tsPkt; k++ {
		p[k] = 0xff
	}
	return p
}

func tSection(tid byte, ext uint16, body []byte) []byte {
	s := []byte{tid, 0xb0, 0, byte(ext >> 8), byte(ext), 0xc1, 0, 0}
	s = append(s, body...)
	n := len(s) + 4 - 3
	s[1], s[2] = 0xb0|byte(n>>8), byte(n)
	return binary.BigEndian.AppendUint32(s, crc32mpeg(s))
}

func tPAT(pmt uint16) []byte {
	return tPkt(0, true, 0, append([]byte{0}, tSection(0, 1, []byte{0, 1, 0xe0 | byte(pmt>>8), byte(pmt)})...))
}

func tPMT(pmt, pcr uint16, es ...pmtES) []byte {
	b := []byte{0xe0 | byte(pcr>>8), byte(pcr), 0xf0, 0}
	for _, e := range es {
		b = append(b, e.stype, 0xe0|byte(e.pid>>8), byte(e.pid), 0xf0, byte(len(e.info)))
		b = append(b, e.info...)
	}
	return tPkt(pmt, true, 0, append([]byte{0}, tSection(2, 1, b)...))
}

func tTS(t int64, mark byte) []byte {
	return []byte{mark<<4 | byte(t>>29)&0x0e | 1, byte(t >> 22), byte(t>>14) | 1, byte(t >> 7), byte(t<<1) | 1}
}

// a PES with a DTS (video) or a PTS only (audio), in one packet
func tPES(pid uint16, sid byte, t int64, cc byte, dts bool) []byte {
	h := []byte{0, 0, 1, sid, 0, 0, 0x80, 0x80, 5}
	h = append(h, tTS(t, 2)...)
	if dts {
		h[7], h[8] = 0xc0, 10
		h = append(h[:9], append(tTS(t+3003, 3), tTS(t, 1)...)...)
	}
	return tPkt(pid, true, cc, append(h, 0xaa, 0xbb))
}

func videoSeg(pmt, vpid uint16, t0 int64, n int, extra ...pmtES) []byte {
	b := append(tPAT(pmt), tPMT(pmt, vpid, append([]pmtES{{0x1b, vpid, nil}}, extra...)...)...)
	for k := 0; k < n; k++ {
		b = append(b, tPES(vpid, 0xe0, t0+int64(k)*3003, byte(k), true)...)
	}
	return b
}

func audioSeg(pmt, apid uint16, t0 int64, n int) []byte {
	b := append(tPAT(pmt), tPMT(pmt, apid, pmtES{0x0f, apid, []byte{0x0a, 4, 'f', 'r', 'a', 0}})...)
	for k := 0; k < n; k++ {
		b = append(b, tPES(apid, 0xc0, t0+int64(k)*1920, byte(k), false)...)
	}
	return b
}

type tEvent struct {
	pid uint16
	t   int64
}

// the PES starts of a TS stream, in order, and its last PMT's streams
func tScan(b []byte) (ev []tEvent, es []pmtES, pmtSec []byte) {
	pmt := uint16(0xffff)
	for i := 0; i+tsPkt <= len(b); i += tsPkt {
		p := b[i : i+tsPkt]
		switch pid := tsPID(p); {
		case pid == 0:
			if s := psiSection(p); s != nil {
				pmt, _ = patPMT(s)
			}
		case pid == pmt:
			if s := psiSection(p); s != nil {
				_, es, _ = pmtStreams(s)
				pmtSec = append([]byte{}, s...)
			}
		case p[1]&0x40 != 0:
			if t, ok := pesTime(p); ok {
				ev = append(ev, tEvent{pid, t})
			}
		}
	}
	return
}

/* ---------- tests ---------- */

func TestHLSAudioURI(t *testing.T) {
	master := `#EXTM3U
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio1",NAME="DVS-FRA_2",DEFAULT=NO,AUTOSELECT=YES,LANGUAGE="FRA",CHARACTERISTICS="public.accessibility.describes-video",URI="06.m3u8"
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio1",NAME="FRA",DEFAULT=YES,AUTOSELECT=YES,LANGUAGE="FRA",URI="05.m3u8"
#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="caption_1",URI="107.m3u8"
#EXT-X-STREAM-INF:BANDWIDTH=4250250,CODECS="avc1.640029,mp4a.40.2",RESOLUTION=1920x1080,AUDIO="audio1",SUBTITLES="subs"
04.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=900000,RESOLUTION=640x360
muxed.m3u8
`
	base := "https://cdn.example/live/master.m3u8"
	if u := hlsAudioURI(master, base, "https://cdn.example/live/04.m3u8"); u != "https://cdn.example/live/05.m3u8" {
		t.Fatalf("audio rendition %q", u)
	}
	if u := hlsAudioURI(master, base, "https://cdn.example/live/muxed.m3u8"); u != "" {
		t.Fatalf("variant with its own sound got %q", u)
	}
	noURI := strings.ReplaceAll(strings.ReplaceAll(master, `,URI="05.m3u8"`, ""), `,URI="06.m3u8"`, "")
	if u := hlsAudioURI(noURI, base, "https://cdn.example/live/04.m3u8"); u != "" {
		t.Fatalf("rendition without URI got %q", u)
	}
}

func TestHLSAudioMerge(t *testing.T) {
	const t0 = int64(1<<33 - 90000)               // 1 s before the 33-bit wrap: the merge must follow it
	for _, apid := range []uint16{0x1e2, 0x1e1} { // the second one collides with the video PID
		a := &sepAudio{known: make(chan struct{}), stop: func() {}}
		a.add(audioSeg(0x100, apid, t0-5*90000, 400)) // from 5 s before the video to ~3.5 s after its end
		out := a.merge(context.Background(), videoSeg(0x100, 0x1e1, t0, 60))
		ev, es, sec := tScan(out)
		if len(es) != 2 || es[1].stype != 0x0f || es[1].pid == 0x1e1 || string(es[1].info) != "\x0a\x04fra\x00" {
			t.Fatalf("pmt streams %+v", es)
		}
		if crc32mpeg(sec) != 0 || sec[5]>>1&0x1f != 1 {
			t.Fatalf("pmt crc/version: crc %x version %d", crc32mpeg(sec), sec[5]>>1&0x1f)
		}
		ap := es[1].pid
		if apid != 0x1e1 && ap != apid {
			t.Fatalf("audio pid changed without collision: %x", ap)
		}
		var nv, na int
		var lastV int64 = -1
		for i, e := range ev {
			switch e.pid {
			case 0x1e1:
				nv++
				lastV = e.t
			case ap:
				na++
				if tsDiff(t0, e.t) > 2*90000 {
					t.Fatalf("stale audio %d s before the video was kept", tsDiff(t0, e.t)/90000)
				}
				next := int64(-1)
				for _, f := range ev[i+1:] {
					if f.pid == 0x1e1 {
						next = f.t
						break
					}
				}
				if next < 0 || tsDiff(e.t, next) > 0 || lastV >= 0 && tsDiff(e.t, lastV) <= 0 {
					t.Fatalf("audio at %d not between the video frames %d and %d", e.t, lastV, next)
				}
			}
		}
		lastVideo := t0 + 59*3003
		want := 0
		for k := 0; k < 400; k++ {
			if at := t0 - 5*90000 + int64(k)*1920; tsDiff(at, lastVideo) <= 0 && tsDiff(t0, at) <= 2*90000 {
				want++
			}
		}
		if nv != 60 || na != want {
			t.Fatalf("video %d (want 60), audio %d (want %d)", nv, na, want)
		}
		if len(a.units) == 0 || tsDiff(a.units[0].t, lastVideo) <= 0 {
			t.Fatalf("the audio after the segment is not kept for the next one")
		}
	}
}

func TestHLSAudioVideoWithSound(t *testing.T) {
	stopped := false
	a := &sepAudio{known: make(chan struct{}), stop: func() { stopped = true }}
	a.add(audioSeg(0x100, 0x1e2, 900000, 50))
	v := videoSeg(0x100, 0x1e1, 900000, 10, pmtES{0x0f, 0x1e3, nil})
	if out := a.merge(context.Background(), v); string(out) != string(v) || !a.off || !stopped {
		t.Fatalf("video with its own sound was changed (off=%v stopped=%v)", a.off, stopped)
	}
}

// the whole input: master -> video variant without sound + its audio rendition, merged in the channel's output
func TestPullHLSSeparateAudio(t *testing.T) {
	off := false
	testSettings(t, func(s *Settings) { s.HLSNative = &off }) // the merge checked here, all at once
	const t0 = int64(900000)
	mux := http.NewServeMux()
	mux.HandleFunc("/master.m3u8", func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprint(w, "#EXTM3U\n#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"a\",NAME=\"FRA\",DEFAULT=YES,URI=\"a.m3u8\"\n#EXT-X-STREAM-INF:BANDWIDTH=1000000,RESOLUTION=1280x720,AUDIO=\"a\"\nv.m3u8\n")
	})
	media := func(p string) string {
		var b strings.Builder
		b.WriteString("#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXT-X-MEDIA-SEQUENCE:1\n")
		for k := 1; k <= 3; k++ {
			fmt.Fprintf(&b, "#EXTINF:2.0,\n%s%d.ts\n", p, k)
		}
		return b.String()
	}
	mux.HandleFunc("/v.m3u8", func(w http.ResponseWriter, r *http.Request) { fmt.Fprint(w, media("v")) })
	mux.HandleFunc("/a.m3u8", func(w http.ResponseWriter, r *http.Request) { fmt.Fprint(w, media("a")) })
	for k := int64(1); k <= 3; k++ {
		start := t0 + (k-1)*180000
		mux.HandleFunc(fmt.Sprintf("/v%d.ts", k), func(w http.ResponseWriter, r *http.Request) { w.Write(videoSeg(0x100, 0x100+1, start, 60)) })
		mux.HandleFunc(fmt.Sprintf("/a%d.ts", k), func(w http.ResponseWriter, r *http.Request) { w.Write(audioSeg(0x100, 0x101, start, 94)) })
	}
	srv := httptest.NewServer(mux)
	defer srv.Close()
	h := testHub()
	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
	defer cancel()
	got := make(chan struct{}, 1)
	go h.pullHLS(ctx, srv.URL+"/master.m3u8", "", &Content{ID: 1}, func() { got <- struct{}{} })
	select {
	case <-got:
	case <-ctx.Done():
		t.Fatal("no data")
	}
	time.Sleep(300 * time.Millisecond)
	h.rmu.RLock()
	b := append([]byte{}, h.buf[:min(h.w, int64(ringSize))]...)
	h.rmu.RUnlock()
	ev, es, _ := tScan(b)
	na := 0
	for _, e := range ev {
		if len(es) == 2 && e.pid == es[1].pid {
			na++
		}
	}
	if len(es) != 2 || es[1].pid == 0x101 || na < 200 {
		t.Fatalf("output: pmt %+v, %d audio PES", es, na)
	}
}

// NP_TEST_HLS=<master url> [NP_TEST_PROXY=http://user:pass@host:port] NP_TEST_SECS=10 NP_TEST_OUT=/tmp/out.ts go test -run TestPullHLSLive
func TestPullHLSLive(t *testing.T) {
	src := os.Getenv("NP_TEST_HLS")
	if src == "" {
		t.Skip("no NP_TEST_HLS")
	}
	h := testHub()
	secs, _ := strconv.Atoi(os.Getenv("NP_TEST_SECS"))
	ctx, cancel := context.WithTimeout(context.Background(), time.Duration(max(secs, 5))*time.Second)
	defer cancel()
	err := h.pullHLS(ctx, src, "", &Content{ID: 1, Proxy: os.Getenv("NP_TEST_PROXY")}, func() {})
	h.rmu.RLock()
	b := append([]byte{}, h.buf[:min(h.w, int64(ringSize))]...)
	if h.w > int64(ringSize) { // the ring wrapped: oldest bytes first
		k := h.w % int64(ringSize)
		b = append(append([]byte{}, h.buf[k:ringSize]...), h.buf[:k]...)
	}
	h.rmu.RUnlock()
	ev, es, _ := tScan(b)
	t.Logf("end: %v, %d bytes, pmt %+v, %d PES", err, len(b), es, len(ev))
	os.WriteFile(os.Getenv("NP_TEST_OUT"), b, 0644)
}
