package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"sort"
	"strconv"
	"strings"
	"time"
)

// What the admin lets clients receive: one video quality, the checked audio tracks, the checked subtitles.
// Empty = best quality, first audio track only, every subtitle offered (off at start in the app). Subs ["-"] = no subtitles.
type trackSel struct {
	Video    string   `json:"video"`
	Audio    []string `json:"audio"`
	Subs     []string `json:"subs"`
	Adaptive bool     `json:"adaptive"` // several qualities: lower quality while the source cannot keep up (abr.go, hlsabr.go)
	RsAll    bool     `json:"rs_all"`   // DASH: restreamer lines get every quality in HLS, up to the channel's own (dashhls.go)
	AppAll   bool     `json:"app_all"`  // DASH: lines of the admin's apps (Settings: user agent) get every quality in HLS too
}

func (a trackSel) same(b trackSel) bool {
	return a.Video == b.Video && a.Adaptive == b.Adaptive && a.RsAll == b.RsAll && a.AppAll == b.AppAll && strings.Join(a.Audio, "\n") == strings.Join(b.Audio, "\n") && strings.Join(a.Subs, "\n") == strings.Join(b.Subs, "\n")
}

func codecFam(c string) string {
	c = strings.ToLower(strings.TrimSpace(c))
	switch {
	case strings.HasPrefix(c, "mp4a.6b"), strings.HasPrefix(c, "mp4a.40.34"), c == "mp3":
		return "mp3"
	case strings.HasPrefix(c, "mp4a"), c == "aac":
		return "aac"
	case strings.HasPrefix(c, "ec-3"), c == "eac3":
		return "eac3"
	case strings.HasPrefix(c, "ac-3"), c == "ac3":
		return "ac3"
	case strings.HasPrefix(c, "avc"):
		return "h264"
	case strings.HasPrefix(c, "hvc"), strings.HasPrefix(c, "hev"):
		return "h265"
	}
	return c
}

// stable ids: same language/codec/role twice gets "#2", "#3"...
func uniqIDs(base []string) []string {
	seen := map[string]int{}
	out := make([]string, len(base))
	for i, b := range base {
		seen[b]++
		out[i] = b
		if seen[b] > 1 {
			out[i] = fmt.Sprintf("%s#%d", b, seen[b])
		}
	}
	return out
}

func inList(l []string, s string) bool {
	for _, x := range l {
		if x == s {
			return true
		}
	}
	return false
}

func normLang(l string) string {
	if n := iso639(l); n != "" {
		return n
	}
	return strings.ToLower(strings.TrimSpace(l))
}

// wanted: an id (language codes fr/fra alike), or a rule like "*:aac:" (any language, AAC, main) / "fra:*:*" (French, any codec, any role)
func wanted(want []string, id string) bool {
	if inList(want, id) {
		return true
	}
	have := strings.Split(strings.SplitN(id, "#", 2)[0], ":")
	twin := strings.Contains(id, "#")
	for _, w := range want {
		if strings.Contains(w, "#") || (twin && !strings.Contains(w, "*")) {
			continue
		}
		p := strings.Split(w, ":")
		if len(p) != len(have) {
			continue
		}
		ok := true
		for i := range p {
			same := p[i] == have[i]
			if i == 0 {
				same = normLang(p[i]) == normLang(have[i])
			}
			if p[i] != "*" && !same {
				ok = false
				break
			}
		}
		if ok {
			return true
		}
	}
	return false
}

/* ---------- video quality: id = height ("1080"), or height@kbps when one height has several bitrates ---------- */

type quality struct{ h, bw int }

func qualityIDs(q []quality) []string {
	n := map[int]int{}
	for _, x := range q {
		n[x.h]++
	}
	out := make([]string, len(q))
	for i, x := range q {
		out[i] = strconv.Itoa(x.h)
		if n[x.h] > 1 {
			out[i] += "@" + strconv.Itoa((x.bw+500)/1000)
		}
	}
	return out
}

// pickQuality: the chosen one, else the closest lower height, else the lowest above; empty = best
func pickQuality(q []quality, want string) int {
	if len(q) == 0 {
		return -1
	}
	best := 0
	for i, x := range q {
		if x.h*10000000+x.bw > q[best].h*10000000+q[best].bw {
			best = i
		}
	}
	if want == "" {
		return best
	}
	for i, id := range qualityIDs(q) {
		if id == want {
			return i
		}
	}
	wh, _ := strconv.Atoi(strings.SplitN(want, "@", 2)[0])
	pick := -1
	for i, x := range q {
		if x.h > wh {
			continue
		}
		if pick < 0 || x.h*10000000+x.bw > q[pick].h*10000000+q[pick].bw {
			pick = i
		}
	}
	if pick >= 0 {
		return pick
	}
	for i, x := range q {
		if pick < 0 || x.h < q[pick].h || (x.h == q[pick].h && x.bw > q[pick].bw) {
			pick = i
		}
	}
	return pick
}

/* ---------- DASH ---------- */

func dashQualities(v []*dashRep) []quality {
	q := make([]quality, len(v))
	for i, r := range v {
		q[i] = quality{r.height, r.bw}
	}
	return q
}

func selVideo(reps []*dashRep, want string) *dashRep {
	v := hlsVideo(reps)
	if i := pickQuality(dashQualities(v), want); i >= 0 {
		return v[i]
	}
	return nil
}

func audioIDs(a []*dashRep) []string {
	b := make([]string, len(a))
	for i, r := range a {
		b[i] = strings.ToLower(firstNonEmpty(r.lang, "und")) + ":" + codecFam(r.codecs) + ":" + r.role
	}
	return uniqIDs(b)
}

func textIDs(t []*dashRep) []string {
	b := make([]string, len(t))
	for i, r := range t {
		b[i] = strings.ToLower(firstNonEmpty(r.lang, "und")) + ":" + r.role
	}
	return uniqIDs(b)
}

func selAudio(reps []*dashRep, want []string) []*dashRep {
	a := hlsAudio(reps)
	if len(a) == 0 {
		return nil
	}
	var out []*dashRep
	for i, id := range audioIDs(a) {
		if wanted(want, id) {
			out = append(out, a[i])
		}
	}
	if len(out) == 0 {
		return a[:1]
	}
	return out
}

func selSubs(reps []*dashRep, want []string) []*dashRep {
	t := hlsText(reps)
	if len(want) == 0 {
		return t
	}
	var out []*dashRep
	for i, id := range textIDs(t) {
		if wanted(want, id) {
			out = append(out, t[i])
		}
	}
	return out
}

// renditions a client may fetch for this channel
func (d *dashSession) allowed(rep *dashRep) bool {
	reps, s := d.snapshot(), d.c.Tracks
	if v := selVideo(reps, s.Video); v != nil && v.key == rep.key {
		return true
	}
	for _, r := range append(selAudio(reps, s.Audio), selSubs(reps, s.Subs)...) {
		if r.key == rep.key {
			return true
		}
	}
	return false
}

/* ---------- HLS sources: variant by quality, muxed fMP4 audio tracks ---------- */

type hlsVariant struct {
	uri    string
	bw     int
	w, h   int
	fps    float64
	codecs string
}

func hlsVariants(pl, base string) []hlsVariant {
	var out []hlsVariant
	lines := strings.Split(pl, "\n")
	for i, l := range lines {
		if !strings.HasPrefix(l, "#EXT-X-STREAM-INF") {
			continue
		}
		v := hlsVariant{codecs: hlsAttr(l, "CODECS")}
		v.bw, _ = strconv.Atoi(strings.TrimSpace(hlsAttr(l, "BANDWIDTH")))
		v.fps, _ = strconv.ParseFloat(strings.TrimSpace(hlsAttr(l, "FRAME-RATE")), 64)
		if w, h, ok := strings.Cut(hlsAttr(l, "RESOLUTION"), "x"); ok {
			v.w, _ = strconv.Atoi(strings.TrimSpace(w))
			v.h, _ = strconv.Atoi(strings.TrimSpace(h))
		}
		for k := i + 1; k < len(lines); k++ {
			if u := strings.TrimSpace(lines[k]); u != "" && !strings.HasPrefix(u, "#") {
				v.uri = resolve(base, u)
				break
			}
		}
		if v.uri != "" {
			out = append(out, v)
		}
	}
	return out
}

func hlsQualities(v []hlsVariant) []quality {
	q := make([]quality, len(v))
	for i, x := range v {
		q[i] = quality{x.h, x.bw}
	}
	return q
}

func pickVariant(pl, base, want string) string {
	v := hlsVariants(pl, base)
	if i := pickQuality(hlsQualities(v), want); i >= 0 {
		return v[i].uri
	}
	return ""
}

func mp4AudioIDs(a []*mp4Track) []string {
	b := make([]string, len(a))
	for i, t := range a {
		b[i] = strings.ToLower(firstNonEmpty(t.lang, "und")) + ":" + codecFam(t.codec) + ":"
	}
	return uniqIDs(b)
}

// selTracks: the video track + the checked audio tracks (first one when none matches)
func selTracks(m map[uint32]*mp4Track, s trackSel) []*mp4Track {
	all := orderTracks(m)
	var v, a []*mp4Track
	for _, t := range all {
		if t.kind == "vide" {
			v = append(v, t)
		} else {
			a = append(a, t)
		}
	}
	if len(a) == 0 {
		return v
	}
	var keep []*mp4Track
	for i, id := range mp4AudioIDs(a) {
		if wanted(s.Audio, id) {
			keep = append(keep, a[i])
		}
	}
	if len(keep) == 0 {
		keep = a[:1]
	}
	return append(v, keep...)
}

/* ---------- scan (/ctrl/tracks): every quality, audio and subtitle track a source offers ---------- */

type scanTrack struct {
	ID     string `json:"id"`
	Label  string `json:"label"`
	Lang   string `json:"lang,omitempty"`
	Codec  string `json:"codec,omitempty"`
	Width  int    `json:"width,omitempty"`
	Height int    `json:"height,omitempty"`
	Kbps   int    `json:"kbps,omitempty"`
	On     bool   `json:"on"` // what the engine sends with the channel's current choice
}

type scanResult struct {
	OK     bool        `json:"ok"`
	Kind   string      `json:"kind"`
	Video  []scanTrack `json:"video"`
	Audio  []scanTrack `json:"audio"`
	Subs   []scanTrack `json:"subs"`
	Note   string      `json:"note,omitempty"`
	Error  string      `json:"error,omitempty"`
	Source int         `json:"source"`
}

func handleTracks(w http.ResponseWriter, r *http.Request) {
	var c Content
	json.NewDecoder(io.LimitReader(r.Body, 1<<16)).Decode(&c)
	if len(c.Sources) == 0 {
		jsonErr(w, 400, "source missing")
		return
	}
	var out scanResult
	for i, src := range c.Sources {
		ctx, cancel := context.WithTimeout(r.Context(), 25*time.Second)
		out = scanSource(ctx, src, c.srcCfg(src))
		cancel()
		out.Source = i + 1
		if out.OK {
			break
		}
	}
	json.NewEncoder(w).Encode(out)
}

func videoLabel(w, h, bw int, codec string) string {
	s := "Unknown size"
	if h > 0 {
		s = fmt.Sprintf("%dp", h)
		if w > 0 {
			s += fmt.Sprintf(" (%dx%d)", w, h)
		}
	}
	if codec != "" {
		s += " · " + map[string]string{"h264": "H.264", "h265": "H.265"}[codecFam(codec)]
	}
	if bw > 0 {
		s += fmt.Sprintf(" · %.1f Mb/s", float64(bw)/1e6)
	}
	return s
}

func audioName(f string) string {
	return map[string]string{"aac": "AAC", "ac3": "AC-3", "eac3": "E-AC-3 (Dolby)", "mp3": "MP3"}[f]
}

func scanSource(ctx context.Context, src string, c Content) scanResult {
	fail := func(err error) scanResult { return scanResult{Error: redact(err.Error())} }
	req, err := newUpstreamReq("GET", src, &c)
	if err != nil {
		return fail(err)
	}
	req.Header.Set(hdrQualities, "all") // the scan shows every quality a NexPanel channel can give
	resp, err := client(c.Proxy).Do(req.WithContext(ctx))
	if err != nil {
		return fail(shortErr(err))
	}
	body, err := readBody(resp, 16<<20)
	resp.Body.Close()
	if err != nil {
		return fail(err)
	}
	if resp.StatusCode != 200 {
		return fail(fmt.Errorf("HTTP %d", resp.StatusCode))
	}
	final := resp.Request.URL.String()
	switch {
	case strings.Contains(string(body[:min(len(body), 2048)]), "<MPD"):
		return scanDASH(ctx, final, c)
	case strings.HasPrefix(string(body), "#EXTM3U"):
		return scanHLS(ctx, string(body), final, c)
	}
	return scanResult{OK: true, Kind: "ts", Video: []scanTrack{}, Audio: []scanTrack{}, Subs: []scanTrack{}, Note: "This source sends a single program: there is nothing to choose."}
}

func scanDASH(ctx context.Context, u string, c Content) scanResult {
	ds := newDashSession(u, c)
	if err := ds.refresh(ctx); err != nil {
		return scanResult{Error: redact(err.Error())}
	}
	reps := ds.snapshot()
	out := scanResult{OK: true, Kind: "dash", Video: []scanTrack{}, Audio: []scanTrack{}, Subs: []scanTrack{}}
	v := hlsVideo(reps)
	sort.SliceStable(v, func(i, j int) bool { return v[i].height*10000000+v[i].bw > v[j].height*10000000+v[j].bw })
	for i, id := range qualityIDs(dashQualities(v)) {
		r := v[i]
		out.Video = append(out.Video, scanTrack{ID: id, Label: videoLabel(r.width, r.height, r.bw, r.codecs), Codec: codecFam(r.codecs), Width: r.width, Height: r.height, Kbps: r.bw / 1000})
	}
	a := hlsAudio(reps)
	sa, ss := selAudio(reps, c.Tracks.Audio), selSubs(reps, c.Tracks.Subs)
	has := func(l []*dashRep, r *dashRep) bool {
		for _, x := range l {
			if x == r {
				return true
			}
		}
		return false
	}
	for i, id := range audioIDs(a) {
		r := a[i]
		out.Audio = append(out.Audio, scanTrack{ID: id, Label: renditionName(r, i), Lang: r.lang, Codec: audioName(codecFam(r.codecs)), Kbps: r.bw / 1000, On: has(sa, r)})
	}
	t := hlsText(reps)
	for i, id := range textIDs(t) {
		out.Subs = append(out.Subs, scanTrack{ID: id, Label: renditionName(t[i], i), Lang: t[i].lang, On: has(ss, t[i])})
	}
	if sv := selVideo(reps, c.Tracks.Video); sv != nil {
		for i := range out.Video {
			out.Video[i].On = v[i] == sv
		}
	}
	return out
}

func scanHLS(ctx context.Context, pl, base string, c Content) scanResult {
	out := scanResult{OK: true, Kind: "hls", Video: []scanTrack{}, Audio: []scanTrack{}, Subs: []scanTrack{}}
	media := base
	if strings.Contains(pl, "#EXT-X-STREAM-INF") {
		v := hlsVariants(pl, base)
		sort.SliceStable(v, func(i, j int) bool { return v[i].h*10000000+v[i].bw > v[j].h*10000000+v[j].bw })
		media = pickVariant(pl, base, c.Tracks.Video)
		for i, id := range qualityIDs(hlsQualities(v)) {
			out.Video = append(out.Video, scanTrack{ID: id, Label: videoLabel(v[i].w, v[i].h, v[i].bw, strings.SplitN(v[i].codecs, ",", 2)[0]), Width: v[i].w, Height: v[i].h, Kbps: v[i].bw / 1000, On: v[i].uri == media})
		}
		if media == "" {
			return scanResult{Error: "empty master playlist"}
		}
		b, err := fetchSmall(ctx, media, c)
		if err != nil {
			return scanResult{Error: redact(err.Error())}
		}
		pl = string(b)
	}
	_, segs, _ := parseMedia(pl, media)
	if len(segs) == 0 || segs[0].mapURI == "" {
		out.Note = "Audio tracks can be chosen for DASH and fMP4 HLS sources; this source uses MPEG-TS segments, all its audio is kept."
		return out
	}
	ib, err := fetchSmall(ctx, segs[0].mapURI, c)
	if err != nil {
		return scanResult{Error: redact(err.Error())}
	}
	tracks, err := parseInit(ib)
	if err != nil {
		return scanResult{Error: err.Error()}
	}
	var a []*mp4Track
	for _, t := range orderTracks(tracks) {
		if t.kind == "soun" {
			a = append(a, t)
		}
	}
	keep := map[*mp4Track]bool{}
	for _, t := range selTracks(tracks, c.Tracks) {
		keep[t] = true
	}
	for i, id := range mp4AudioIDs(a) {
		out.Audio = append(out.Audio, scanTrack{ID: id, Label: firstNonEmpty(a[i].lang, fmt.Sprintf("Track %d", i+1)), Lang: a[i].lang, Codec: audioName(codecFam(a[i].codec)), On: keep[a[i]]})
	}
	return out
}

func fetchSmall(ctx context.Context, u string, c Content) ([]byte, error) {
	req, err := newUpstreamReq("GET", u, &c)
	if err != nil {
		return nil, err
	}
	resp, err := client(c.Proxy).Do(req.WithContext(ctx))
	if err != nil {
		return nil, shortErr(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return nil, fmt.Errorf("HTTP %d", resp.StatusCode)
	}
	if b, err := readBody(resp, 8<<20); err == nil {
		return b, nil
	}
	return nil, errors.New("read failed")
}
