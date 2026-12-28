package main

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"regexp"
	"sort"
	"sync"
	"time"
)

// Native stream information (no ffprobe): codecs from the PMT, resolution from the H.264 / H.265 / MPEG-2 headers,
// frame rate from the video PTS, audio format from the first frame headers.

type audioInfo struct {
	Codec    string `json:"codec"`
	Rate     int    `json:"rate,omitempty"`
	Channels int    `json:"channels,omitempty"`
	Lang     string `json:"lang,omitempty"`
}

type streamInfo struct {
	Video  string      `json:"video,omitempty"`
	Width  int         `json:"width,omitempty"`
	Height int         `json:"height,omitempty"`
	FPS    float64     `json:"fps,omitempty"`
	Audio  []audioInfo `json:"audio,omitempty"`
	Subs   int         `json:"subtitles,omitempty"`
}

type esProbe struct {
	typ   byte
	codec string
	lang  string
	video bool
	buf   []byte
	pts   []int64
	ready bool
	audio audioInfo
	w, h  int
	name  string
}

type tsProber struct {
	mu     sync.Mutex
	pmtPID int
	es     map[int]*esProbe
	order  []int
	since  time.Time
	next   time.Time
	info   *streamInfo
}

func newProber() *tsProber { return &tsProber{pmtPID: -1} }

func (p *tsProber) get() *streamInfo {
	if p == nil {
		return nil
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.info
}

func (p *tsProber) feed(b []byte) {
	if p == nil {
		return
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	now := time.Now()
	if now.Before(p.next) {
		return
	}
	if p.since.IsZero() {
		p.since = now
	}
	for i := 0; i+188 <= len(b); i += 188 {
		p.packet(b[i : i+188])
	}
	if p.es != nil && (p.complete() || now.Sub(p.since) > 12*time.Second) {
		p.info = p.result()
		p.next = now.Add(60 * time.Second)
		p.since, p.es, p.order, p.pmtPID = time.Time{}, nil, nil, -1
	}
}

func (p *tsProber) packet(pkt []byte) {
	if pkt[0] != 0x47 {
		return
	}
	pid := int(pkt[1]&0x1f)<<8 | int(pkt[2])
	pusi := pkt[1]&0x40 != 0
	afc := pkt[3] >> 4 & 3
	i := 4
	if afc&2 != 0 {
		i += 1 + int(pkt[4])
	}
	if afc&1 == 0 || i >= 188 {
		return
	}
	pl := pkt[i:]
	switch {
	case pid == 0 && pusi && p.pmtPID < 0:
		if len(pl) > 1+int(pl[0]) {
			sec := pl[1+int(pl[0]):]
			if len(sec) >= 12 && sec[0] == 0 {
				n := int(sec[1]&0x0f)<<8 | int(sec[2])
				for j := 8; j+4 <= 3+n-4 && j+4 <= len(sec); j += 4 {
					if prog := int(sec[j])<<8 | int(sec[j+1]); prog != 0 {
						p.pmtPID = int(sec[j+2]&0x1f)<<8 | int(sec[j+3])
						break
					}
				}
			}
		}
	case pid == p.pmtPID && pusi && p.es == nil:
		p.parsePMT(pl)
	default:
		if e := p.es[pid]; e != nil && !e.ready {
			p.esPacket(e, pkt, afc, pl, pusi)
		}
	}
}

func (p *tsProber) parsePMT(pl []byte) {
	if len(pl) < 1+int(pl[0])+12 {
		return
	}
	sec := pl[1+int(pl[0]):]
	if sec[0] != 2 {
		return
	}
	n := int(sec[1]&0x0f)<<8 | int(sec[2])
	end := min(3+n-4, len(sec))
	pil := int(sec[10]&0x0f)<<8 | int(sec[11])
	j := 12 + pil
	p.es = map[int]*esProbe{}
	for j+5 <= end {
		typ := sec[j]
		pid := int(sec[j+1]&0x1f)<<8 | int(sec[j+2])
		il := int(sec[j+3]&0x0f)<<8 | int(sec[j+4])
		e := &esProbe{typ: typ}
		for d := j + 5; d+2 <= j+5+il && d+2 <= end; d += 2 + int(sec[d+1]) {
			tag, dl := sec[d], int(sec[d+1])
			switch {
			case tag == 0x0A && dl >= 3 && d+5 <= end:
				e.lang = string(sec[d+2 : d+5])
			case tag == 0x6A && typ == 6:
				e.codec = "ac3"
			case tag == 0x7A && typ == 6:
				e.codec = "eac3"
			case tag == 0x59 && typ == 6:
				e.codec = "dvbsub"
			case tag == 0x56 && typ == 6:
				e.codec = "teletext"
			}
		}
		switch typ {
		case 0x1B:
			e.codec, e.video = "h264", true
		case 0x24:
			e.codec, e.video = "hevc", true
		case 0x01, 0x02:
			e.codec, e.video = "mpeg2", true
		case 0x10:
			e.codec, e.video = "mpeg4", true
		case 0x0F:
			e.codec = "aac"
		case 0x11:
			e.codec = "aac-latm"
		case 0x03, 0x04:
			e.codec = "mpa"
		case 0x81:
			e.codec = "ac3"
		case 0x87:
			e.codec = "eac3"
		}
		if e.codec != "" {
			p.es[pid] = e
			p.order = append(p.order, pid)
		}
		j += 5 + il
	}
}

func (p *tsProber) esPacket(e *esProbe, pkt []byte, afc byte, pl []byte, pusi bool) {
	if e.codec == "dvbsub" || e.codec == "teletext" {
		e.ready = true
		return
	}
	if pusi {
		if v, ok := pesPTS(pkt, afc); ok && e.video && len(e.pts) < 64 {
			e.pts = append(e.pts, v)
		}
		if len(pl) < 9 || pl[0] != 0 || pl[1] != 0 || pl[2] != 1 {
			return
		}
		start := 9 + int(pl[8])
		if start > len(pl) {
			return
		}
		if !e.video {
			e.audio = audioHeader(e.codec, pl[start:])
			e.audio.Lang = e.lang
			e.ready = true
			return
		}
		if e.name == "" {
			e.buf = append(e.buf[:0], pl[start:]...)
		}
	} else if e.video && e.name == "" && len(e.buf) > 0 && len(e.buf) < 256<<10 {
		e.buf = append(e.buf, pl...)
	}
	if e.video && e.name == "" && len(e.buf) > 0 {
		e.name, e.w, e.h = videoHeader(e.codec, e.buf)
		if e.name != "" {
			e.buf = nil
		}
	}
	if e.video && e.name != "" && len(e.pts) >= 50 {
		e.ready = true
	}
}

func (p *tsProber) complete() bool {
	for _, e := range p.es {
		if !e.ready {
			return false
		}
	}
	return len(p.es) > 0
}

func (p *tsProber) result() *streamInfo {
	r := &streamInfo{}
	for _, pid := range p.order {
		e := p.es[pid]
		switch {
		case e.video && r.Video == "":
			r.Video, r.Width, r.Height = e.name, e.w, e.h
			if r.Video == "" {
				r.Video = codecLabel(e.codec)
			}
			r.FPS = ptsFPS(e.pts)
		case e.codec == "dvbsub" || e.codec == "teletext":
			r.Subs++
		case !e.video:
			a := e.audio
			if a.Codec == "" {
				a = audioInfo{Codec: codecLabel(e.codec), Lang: e.lang}
			}
			r.Audio = append(r.Audio, a)
		}
	}
	return r
}

func codecLabel(c string) string {
	switch c {
	case "h264":
		return "H.264"
	case "hevc":
		return "HEVC"
	case "mpeg2":
		return "MPEG-2"
	case "aac", "aac-latm":
		return "AAC"
	case "mpa":
		return "MP3"
	case "ac3":
		return "AC-3"
	case "eac3":
		return "E-AC-3"
	}
	return c
}

// frame rate from the median step between sorted PTS (one PES per picture; sorting undoes B-frame reordering)
func ptsFPS(pts []int64) float64 {
	if len(pts) < 10 {
		return 0
	}
	s := append([]int64{}, pts...)
	sort.Slice(s, func(i, j int) bool { return s[i] < s[j] })
	var d []int64
	for i := 1; i < len(s); i++ {
		if v := s[i] - s[i-1]; v > 0 && v < 90000 {
			d = append(d, v)
		}
	}
	if len(d) < 5 {
		return 0
	}
	sort.Slice(d, func(i, j int) bool { return d[i] < d[j] })
	step := d[len(d)/2]
	if step <= 0 {
		return 0
	}
	f := 90000 / float64(step)
	for _, std := range []float64{23.976, 24, 25, 29.97, 30, 48, 50, 59.94, 60} {
		if f > std*0.985 && f < std*1.015 {
			return std
		}
	}
	return float64(int(f*100)) / 100
}

/* ---------- video headers ---------- */

type bitReader struct {
	b   []byte
	pos int
}

func (r *bitReader) u(n int) uint64 {
	var v uint64
	for k := 0; k < n; k++ {
		v <<= 1
		if r.pos/8 < len(r.b) {
			v |= uint64(r.b[r.pos/8]>>(7-r.pos%8)) & 1
		}
		r.pos++
	}
	return v
}

func (r *bitReader) ue() uint64 {
	z := 0
	for r.u(1) == 0 && z < 32 {
		z++
	}
	return 1<<z - 1 + r.u(z)
}

func (r *bitReader) se() int64 {
	v := r.ue()
	if v&1 == 1 {
		return int64(v+1) / 2
	}
	return -int64(v / 2)
}

func unescape(b []byte) []byte {
	out := make([]byte, 0, len(b))
	zeros := 0
	for _, c := range b {
		if zeros >= 2 && c == 3 {
			zeros = 0
			continue
		}
		out = append(out, c)
		if c == 0 {
			zeros++
		} else {
			zeros = 0
		}
	}
	return out
}

// nalUnits splits an Annex-B buffer
func nalUnits(b []byte) [][]byte {
	var out [][]byte
	start := -1
	for i := 0; i+3 <= len(b); i++ {
		if b[i] == 0 && b[i+1] == 0 && b[i+2] == 1 {
			if start >= 0 {
				end := i
				if end > start && b[end-1] == 0 {
					end--
				}
				out = append(out, b[start:end])
			}
			start = i + 3
			i += 2
		}
	}
	if start >= 0 && start < len(b) {
		out = append(out, b[start:])
	}
	return out
}

func videoHeader(codec string, b []byte) (string, int, int) {
	if codec == "mpeg4" {
		sc := startCodes(b)
		for k, i := range sc {
			if c := b[i+3]; c >= 0x20 && c <= 0x2F {
				end := len(b)
				if k+1 < len(sc) {
					end = sc[k+1]
				}
				if _, w, h, ok := mp4vVOL(b[i+4 : end]); ok {
					return "MPEG-4 Part 2", w, h
				}
			}
		}
		return "", 0, 0
	}
	if codec == "mpeg2" {
		for i := 0; i+8 <= len(b); i++ {
			if b[i] == 0 && b[i+1] == 0 && b[i+2] == 1 && b[i+3] == 0xB3 {
				w := int(b[i+4])<<4 | int(b[i+5]>>4)
				h := int(b[i+5]&15)<<8 | int(b[i+6])
				return "MPEG-2", w, h
			}
		}
		return "", 0, 0
	}
	for _, nal := range nalUnits(b) {
		if len(nal) < 4 {
			continue
		}
		if codec == "h264" && nal[0]&0x1f == 7 {
			return h264SPS(nal)
		}
		if codec == "hevc" && (nal[0]>>1)&0x3f == 33 {
			return hevcSPS(nal)
		}
	}
	return "", 0, 0
}

func h264SPS(nal []byte) (string, int, int) {
	r := &bitReader{b: unescape(nal[1:])}
	prof := int(r.u(8))
	r.u(8)
	level := int(r.u(8))
	r.ue()
	chroma := uint64(1)
	switch prof {
	case 100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135:
		chroma = r.ue()
		if chroma == 3 {
			r.u(1)
		}
		r.ue()
		r.ue()
		r.u(1)
		if r.u(1) == 1 {
			n := 8
			if chroma == 3 {
				n = 12
			}
			for i := 0; i < n; i++ {
				if r.u(1) == 1 {
					size := 16
					if i >= 6 {
						size = 64
					}
					last, next := int64(8), int64(8)
					for j := 0; j < size; j++ {
						if next != 0 {
							next = (last + r.se() + 256) % 256
						}
						if next != 0 {
							last = next
						}
					}
				}
			}
		}
	}
	r.ue()
	switch r.ue() {
	case 0:
		r.ue()
	case 1:
		r.u(1)
		r.se()
		r.se()
		for n := r.ue(); n > 0 && n < 256; n-- {
			r.se()
		}
	}
	r.ue()
	r.u(1)
	wmb := int(r.ue()) + 1
	hmu := int(r.ue()) + 1
	fmo := int(r.u(1))
	if fmo == 0 {
		r.u(1)
	}
	r.u(1)
	w, h := wmb*16, (2-fmo)*hmu*16
	if r.u(1) == 1 {
		l, rr, t, bt := int(r.ue()), int(r.ue()), int(r.ue()), int(r.ue())
		cx, cy := 1, 2-fmo
		if chroma == 1 {
			cx, cy = 2, 2*(2-fmo)
		} else if chroma == 2 {
			cx = 2
		}
		w -= (l + rr) * cx
		h -= (t + bt) * cy
	}
	name := map[int]string{66: "Baseline", 77: "Main", 88: "Extended", 100: "High", 110: "High 10", 122: "High 4:2:2", 244: "High 4:4:4"}[prof]
	label := "H.264"
	if name != "" {
		label += " " + name
	}
	return fmt.Sprintf("%s %d.%d", label, level/10, level%10), w, h
}

func hevcSPS(nal []byte) (string, int, int) {
	r := &bitReader{b: unescape(nal[2:])}
	r.u(4)
	msl := int(r.u(3))
	r.u(1)
	r.u(2)
	r.u(1)
	prof := int(r.u(5))
	r.u(32)
	r.u(48)
	level := int(r.u(8))
	var pp, lp [8]bool
	for i := 0; i < msl; i++ {
		pp[i], lp[i] = r.u(1) == 1, r.u(1) == 1
	}
	if msl > 0 {
		for i := msl; i < 8; i++ {
			r.u(2)
		}
	}
	for i := 0; i < msl; i++ {
		if pp[i] {
			r.u(88)
		}
		if lp[i] {
			r.u(8)
		}
	}
	r.ue()
	chroma := r.ue()
	if chroma == 3 {
		r.u(1)
	}
	w, h := int(r.ue()), int(r.ue())
	if r.u(1) == 1 {
		l, rr, t, bt := int(r.ue()), int(r.ue()), int(r.ue()), int(r.ue())
		sw, sh := 1, 1
		if chroma == 1 {
			sw, sh = 2, 2
		} else if chroma == 2 {
			sw = 2
		}
		w -= sw * (l + rr)
		h -= sh * (t + bt)
	}
	name := map[int]string{1: "Main", 2: "Main 10", 3: "Main Still", 4: "RExt"}[prof]
	label := "HEVC"
	if name != "" {
		label += " " + name
	}
	return fmt.Sprintf("%s %.1f", label, float64(level)/30), w, h
}

/* ---------- audio headers ---------- */

var aacRates = []int{96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350}

func audioHeader(codec string, b []byte) audioInfo {
	a := audioInfo{Codec: codecLabel(codec)}
	switch {
	case len(b) >= 7 && b[0] == 0xFF && b[1]&0xF6 == 0xF0:
		prof := int(b[2] >> 6)
		if fi := int(b[2]>>2) & 15; fi < len(aacRates) {
			a.Rate = aacRates[fi]
		}
		a.Channels = int(b[2]&1)<<2 | int(b[3]>>6)
		a.Codec = []string{"AAC Main", "AAC LC", "AAC SSR", "AAC LTP"}[prof]
	case len(b) >= 8 && b[0] == 0x0B && b[1] == 0x77:
		bsid := int(b[5] >> 3)
		if bsid > 10 {
			a.Codec = "E-AC-3"
			r := &bitReader{b: b[2:]}
			r.u(2 + 3 + 11)
			fscod := int(r.u(2))
			if fscod == 3 {
				a.Rate = []int{24000, 22050, 16000, 0}[r.u(2)]
			} else {
				r.u(2)
				a.Rate = []int{48000, 44100, 32000}[fscod]
			}
			acmod, lfe := int(r.u(3)), int(r.u(1))
			a.Channels = []int{2, 1, 2, 3, 3, 4, 4, 5}[acmod] + lfe
		} else {
			a.Codec = "AC-3"
			if fscod := int(b[4] >> 6); fscod < 3 {
				a.Rate = []int{48000, 44100, 32000}[fscod]
			}
			r := &bitReader{b: b[6:]}
			acmod := int(r.u(3))
			if acmod&1 == 1 && acmod != 1 {
				r.u(2)
			}
			if acmod&4 != 0 {
				r.u(2)
			}
			if acmod == 2 {
				r.u(2)
			}
			a.Channels = []int{2, 1, 2, 3, 3, 4, 4, 5}[acmod] + int(r.u(1))
		}
	case len(b) >= 4 && b[0] == 0xFF && b[1]&0xE0 == 0xE0:
		ver, layer := int(b[1]>>3)&3, int(b[1]>>1)&3
		a.Codec = map[int]string{1: "MP3", 2: "MP2", 3: "MP1"}[layer]
		if si := int(b[2]>>2) & 3; si < 3 {
			base := []int{44100, 48000, 32000}[si]
			switch ver {
			case 2:
				base /= 2
			case 0:
				base /= 4
			}
			a.Rate = base
		}
		a.Channels = 2
		if b[3]>>6 == 3 {
			a.Channels = 1
		}
	}
	return a
}

/* ---------- probe tool (/ctrl/probe) ---------- */

// handleProbe pulls a source for a few seconds through the normal engine path (proxy, headers, DASH/ClearKey) and reports what it carries.
// With several sources (a saved channel), they are tried in order like the live engine does.
func handleProbe(w http.ResponseWriter, r *http.Request) {
	var req struct {
		Content
		Source  string `json:"source"`
		Seconds int    `json:"seconds"`
	}
	json.NewDecoder(io.LimitReader(r.Body, 1<<16)).Decode(&req)
	srcs := req.Sources
	if req.Source != "" {
		srcs = []string{req.Source}
	}
	if len(srcs) == 0 {
		jsonErr(w, 400, "source missing")
		return
	}
	secs := min(max(req.Seconds, 4), 20)
	deadline := time.Now().Add(30 * time.Second)
	var out map[string]any
	for i, src := range srcs {
		if time.Now().After(deadline) {
			break
		}
		out = probeOne(src, req.Content.srcCfg(src), secs)
		out["source"] = i + 1
		out["sources"] = len(srcs)
		if out["ok"] == true {
			break
		}
	}
	json.NewEncoder(w).Encode(out)
}

func probeOne(src string, c Content, secs int) map[string]any {
	c.Sources, c.Relay = []string{src}, ""
	if c.Type == "created" {
		c.Type = ""
	}
	h := &Hub{id: -1, cfg: c, buf: make([]byte, ringSize), notify: make(chan struct{}), seg: newSegmenter(), prober: newProber(), started: time.Now()}
	ctx, cancel := context.WithTimeout(context.Background(), time.Duration(secs)*time.Second)
	defer cancel()
	t0 := time.Now()
	var first time.Time
	errc := make(chan error, 1)
	go func() {
		errc <- h.pull(ctx, src, &c, func() { first = time.Now() })
	}()
	var perr error
	tick := time.NewTicker(250 * time.Millisecond)
	defer tick.Stop()
loop:
	for {
		select {
		case perr = <-errc:
			break loop
		case <-ctx.Done():
			break loop
		case <-tick.C:
			if h.prober.get() != nil && !first.IsZero() && time.Since(first) > 3*time.Second {
				break loop
			}
		}
	}
	cancel()
	out := map[string]any{"ok": !first.IsZero(), "kind": h.srcKind()}
	h.mu.Lock()
	if d := h.drmLocked(); d != nil {
		out["drm"] = d
	}
	h.mu.Unlock()
	if !first.IsZero() {
		out["ttfb_ms"] = first.Sub(t0).Milliseconds()
		if el := time.Since(first).Seconds(); el > 0.5 {
			out["bitrate_kbps"] = int(float64(h.bytesIn.Load()) * 8 / el / 1000)
		}
		h.prober.mu.Lock()
		if h.prober.info == nil && h.prober.es != nil {
			h.prober.info = h.prober.result()
		}
		h.prober.mu.Unlock()
		out["info"] = h.prober.get()
	} else {
		msg := "no data"
		if perr != nil {
			msg = redact(perr.Error())
		}
		out["error"] = msg
	}
	return out
}

// errors never show source / proxy addresses (they may hold credentials or private servers)
var (
	urlRe  = regexp.MustCompile(`[a-zA-Z][a-zA-Z0-9+.-]*://[^\s"']+`)
	hostRe = regexp.MustCompile(`(dial tcp|lookup|proxyconnect tcp:? ?(dial tcp)?) [^\s:]+(:\d+)?`)
)

func redact(m string) string {
	return hostRe.ReplaceAllString(urlRe.ReplaceAllString(m, "[address]"), "$1 [address]")
}
