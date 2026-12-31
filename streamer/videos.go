package main

import (
	"embed"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

// status videos shown instead of a channel, like XUI: offline channel, banned line, expired line, expiring soon, too many
// connections; each one can be the admin's card instead (conncard.go)

//go:embed videos/*.ts
var defVideos embed.FS

var videoKinds = []string{"offline", "banned", "expired", "expiring", "connections"}

type clip struct {
	ver  int64
	data []byte
	dur  time.Duration
}

var (
	clipMu   sync.RWMutex
	custom   = map[string]*clip{}
	defaults = map[string]*clip{}
	clipSync sync.Mutex
)

func init() {
	for _, k := range videoKinds {
		b, _ := defVideos.ReadFile("videos/" + k + ".ts")
		defaults[k] = &clip{data: b, dur: tsDuration(b)}
	}
}

// the clip for a situation, nil when the admin turned that video off
func statusVideo(kind string) *clip {
	s := cfg()
	if on, ok := s.Videos[kind]; ok && !on {
		return nil
	}
	clipMu.RLock()
	defer clipMu.RUnlock()
	if c := custom[kind]; c != nil && c.ver == s.VideoVer[kind] && s.VideoVer[kind] > 0 {
		return c
	}
	return defaults[kind]
}

// which video answers a refused request
func videoFor(err error) string {
	var he *httpErr
	if !errors.As(err, &he) {
		return ""
	}
	switch he.msg {
	case "line disabled":
		return "banned"
	case "line expired":
		return "expired"
	case "line expiring soon":
		return "expiring"
	case "max connections reached", "line already in use from another IP":
		return "connections"
	}
	return ""
}

// serveVideo plays a status clip: an HLS playlist, a looping TS stream, or the file once (movies)
func serveVideo(w http.ResponseWriter, r *http.Request, kind, fmtx string) bool {
	return serveVideoUntil(w, r, kind, fmtx, nil)
}

// serveVideoUntil: the looping TS clip stops once back() is true (checked every half second)
func serveVideoUntil(w http.ResponseWriter, r *http.Request, kind, fmtx string, back func() bool) bool {
	c, seg := statusClip(kind)
	if c == nil {
		return false
	}
	return serveClip(w, r, kind, c, seg, fmtx, back)
}

// statusClip: what a status shows, the admin's card or the video (nil when he turned it off), and its HLS segment
func statusClip(kind string) (*clip, string) {
	v := statusVideo(kind)
	if v == nil {
		return nil, ""
	}
	if c, key := statusCard(kind); c != nil {
		return c, "/nexvideo/" + kind + ".ts?c=" + key
	}
	return v, "/nexvideo/" + kind + ".ts"
}

// serveClip plays c (HLS: its segment at seg, a looping TS stream, or once for movies)
func serveClip(w http.ResponseWriter, r *http.Request, kind string, c *clip, seg, fmtx string, back func() bool) bool {
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set(npStatusHeader, kind)
	if fmtx == "m3u8" {
		d := max(1, int(c.dur.Seconds()+0.5))
		seq := time.Now().Unix() / int64(d)
		w.Header().Set("Content-Type", "application/vnd.apple.mpegurl")
		fmt.Fprintf(w, "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:%d\n#EXT-X-MEDIA-SEQUENCE:%d\n", d, seq)
		for i := 0; i < 3; i++ {
			fmt.Fprintf(w, "#EXT-X-DISCONTINUITY\n#EXTINF:%d.0,\n%s\n", d, seg)
		}
		return true
	}
	w.Header().Set("Content-Type", "video/mp2t")
	ow := out(w, liveIdle, nil)
	if fmtx == "vod" {
		ow.Write(c.data)
		return true
	}
	w.Header().Set("Connection", "close")
	w.WriteHeader(200)
	tick := time.NewTicker(500 * time.Millisecond)
	defer tick.Stop()
	loops := 60 // up to ~10 minutes, then the player reconnects
	if kind == "expiring" {
		loops = 1 // played once: the player reconnects to the channel
	}
	for i := 0; i < loops; i++ {
		if _, err := ow.Write(c.data); err != nil {
			return true
		}
		ow.Flush()
		end := time.After(c.dur - 300*time.Millisecond)
		for wait := true; wait; {
			select {
			case <-r.Context().Done():
				return true
			case <-end:
				wait = false
			case <-tick.C:
				if back != nil && back() {
					return true
				}
			}
		}
	}
	return true
}

func serveVideoFile(w http.ResponseWriter, r *http.Request, name string) {
	c := statusVideo(strings.TrimSuffix(name, ".ts"))
	if r.URL.Query().Get("c") != "" && c != nil {
		if k, _ := statusCard(strings.TrimSuffix(name, ".ts")); k != nil {
			c = k
		}
	}
	if c == nil || !strings.HasSuffix(name, ".ts") {
		http.NotFound(w, nil)
		return
	}
	w.Header().Set("Content-Type", "video/mp2t")
	w.Header().Set("Cache-Control", "max-age=60")
	w.Header().Set(npStatusHeader, strings.TrimSuffix(name, ".ts"))
	w.Write(c.data)
}

// npStatusHeader marks a status clip (offline, expired...): another NexPanel pulling this channel as its source
// sees the channel is not playing and goes to its backup sources instead of relaying the clip
const npStatusHeader = "X-Np-Status"

var errNpStatus = errors.New("the source shows a status clip")

func npStatus(resp *http.Response) error {
	if k := resp.Header.Get(npStatusHeader); k != "" {
		return fmt.Errorf("%w (%s)", errNpStatus, k)
	}
	return nil
}

// syncClips fetches the admin's own videos once per version, kept on disk next to the replica
func syncClips(ver map[string]int64) {
	clipSync.Lock()
	defer clipSync.Unlock()
	dir := filepath.Join(filepath.Dir(replicaFile()), "videos")
	os.MkdirAll(dir, 0750)
	for _, k := range videoKinds {
		v := ver[k]
		clipMu.RLock()
		have := custom[k] != nil && custom[k].ver == v
		clipMu.RUnlock()
		if v <= 0 || have {
			continue
		}
		p := filepath.Join(dir, fmt.Sprintf("%s-%d.ts", k, v))
		b, err := os.ReadFile(p)
		if err != nil {
			if b, err = fetchClip(k); err != nil {
				log.Printf("status video %s: %v", k, err)
				continue
			}
			old, _ := filepath.Glob(filepath.Join(dir, k+"-*.ts"))
			for _, o := range old {
				os.Remove(o)
			}
			os.WriteFile(p, b, 0640)
		}
		clipMu.Lock()
		custom[k] = &clip{ver: v, data: b, dur: tsDuration(b)}
		clipMu.Unlock()
	}
}

var clipClient = &http.Client{Timeout: 10 * time.Minute}

func fetchClip(kind string) ([]byte, error) {
	req, _ := http.NewRequest("GET", panelLinkAddr()+"/internal/video/"+kind, nil)
	req.Header.Set("X-Np-Key", curKey())
	resp, err := panelHTTP(clipClient).Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return nil, fmt.Errorf("panel answered %d", resp.StatusCode)
	}
	b, err := io.ReadAll(io.LimitReader(resp.Body, 64<<20))
	if err == nil && len(b) < 188 {
		err = errors.New("empty file")
	}
	return b, err
}

// tsDuration reads the first and last PCR of an MPEG-TS file
func tsDuration(b []byte) time.Duration {
	first, last := int64(-1), int64(-1)
	for i := 0; i+188 <= len(b); i += 188 {
		p := b[i : i+188]
		if p[0] != 0x47 || p[3]&0x20 == 0 || p[4] < 7 || p[5]&0x10 == 0 {
			continue
		}
		pcr := int64(p[6])<<25 | int64(p[7])<<17 | int64(p[8])<<9 | int64(p[9])<<1 | int64(p[10])>>7
		if first < 0 {
			first = pcr
		}
		last = pcr
	}
	if first < 0 || last <= first {
		return 10 * time.Second
	}
	return max(2*time.Second, time.Duration(last-first)*time.Second/90000)
}
