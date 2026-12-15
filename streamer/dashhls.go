package main

import (
	"context"
	"encoding/hex"
	"fmt"
	"math"
	"net/http"
	"regexp"
	"slices"
	"sort"
	"strconv"
	"strings"
	"sync/atomic"
	"time"
)

// HLS output for DASH channels: the quality, audio tracks and subtitles chosen by the admin (Map tab); the viewer's app switches between those.
// Master -> /hlsd/<token>/<rendition>.m3u8 -> /hlsd/<token>/<rendition>/<num>_<time>.ts|.vtt (converted on request, cached)

func codecName(c string) string {
	switch c {
	case "avc":
		return "H.264"
	case "hevc":
		return "H.265"
	case "aac":
		return "AAC"
	case "ac3":
		return "AC-3"
	case "eac3":
		return "E-AC-3"
	case "mp3":
		return "MP3"
	}
	return strings.ToUpper(c)
}

func (h *Hub) setTracks(trs []*mp4Track, subs int) {
	var parts []string
	for _, t := range trs {
		n := codecName(t.codec)
		if t.kind == "vide" && t.width > 0 {
			n += fmt.Sprintf(" %dx%d", t.width, t.height)
		} else if t.lang != "" {
			n += " " + t.lang
		}
		parts = append(parts, n)
	}
	if subs > 0 {
		parts = append(parts, fmt.Sprintf("%d subtitles in HLS", subs))
	}
	h.tracks.Store(strings.Join(parts, " · "))
}

func supportedVideo(c string) bool {
	c = strings.ToLower(c)
	return c == "" || strings.HasPrefix(c, "avc") || strings.HasPrefix(c, "hvc") || strings.HasPrefix(c, "hev")
}

func supportedAudio(c string) bool {
	c = strings.ToLower(c)
	return c == "" || strings.HasPrefix(c, "mp4a") || strings.HasPrefix(c, "ac-3") || strings.HasPrefix(c, "ec-3") || strings.HasPrefix(c, "mp3")
}

func hlsVideo(reps []*dashRep) []*dashRep {
	var v []*dashRep
	for _, r := range reps {
		if r.kind == "video" && supportedVideo(r.codecs) {
			v = append(v, r)
		}
	}
	return v
}

// one rendition per adaptation set (its best bitrate)
func perSet(reps []*dashRep, kind string, ok func(string) bool) []*dashRep {
	best := map[string]*dashRep{}
	var order []string
	for _, r := range reps {
		if r.kind != kind || !ok(r.codecs) {
			continue
		}
		set := strings.SplitN(r.key, "/", 2)[0]
		if b, seen := best[set]; !seen || r.bw > b.bw {
			if !seen {
				order = append(order, set)
			}
			best[set] = r
		}
	}
	var out []*dashRep
	for _, k := range order {
		out = append(out, best[k])
	}
	return out
}

func hlsAudio(reps []*dashRep) []*dashRep { return perSet(reps, "audio", supportedAudio) }
func hlsText(reps []*dashRep) []*dashRep {
	return perSet(reps, "text", func(c string) bool {
		c = strings.ToLower(c)
		return c == "" || strings.HasPrefix(c, "wvtt") || strings.HasPrefix(c, "stpp") || strings.HasPrefix(c, "ttml")
	})
}

func renditionName(r *dashRep, i int) string {
	n := firstNonEmpty(r.label, r.lang)
	if n == "" {
		n = fmt.Sprintf("Track %d", i+1)
	}
	if r.kind == "audio" && strings.HasPrefix(strings.ToLower(r.codecs), "ec-3") {
		n += " (Dolby)"
	}
	switch r.role {
	case "caption":
		n += " (CC)"
	case "description":
		n += " (AD)"
	case "commentary":
		n += " (commentary)"
	}
	return strings.ReplaceAll(n, `"`, "'")
}

func slotRID(s slot) string { return hex.EncodeToString([]byte(s.key())) }

// slotFor: the HLS rendition named in the URL, if the admin's choice allows it (rs: a restreamer line of a channel
// giving it every quality)
func (d *dashSession) slotFor(rid string, rs bool) (slot, bool) {
	b, err := hex.DecodeString(rid)
	if err != nil {
		return slot{}, false
	}
	l := d.hlsSlots()
	if rs {
		l = append(l, d.rsSlots()...)
	}
	for _, s := range l {
		if s.key() == string(b) {
			return s, true
		}
	}
	if s, ok := d.browserSlot(); ok && s.key() == string(b) {
		return s, true
	}
	return slot{}, false
}

// browserSlot: when no audio track of the output plays in a web browser (E-AC-3 / AC-3 only), the first one of the
// manifest that does: the sound of the panel's preview (apps keep the chosen tracks)
func (d *dashSession) browserSlot() (slot, bool) {
	reps := d.refPeriod()
	for _, s := range d.tsSlots() {
		if r := d.pick(reps, s); s.kind == "audio" && r != nil && browserAudio(r.codecs) {
			return slot{}, false
		}
	}
	for _, id := range audioIDs(hlsAudio(reps)) {
		s := slot{kind: "audio", id: id}
		if r := d.pick(reps, s); r != nil && browserAudio(r.codecs) {
			return s, true
		}
	}
	return slot{}, false
}

// browserAudio: audio a web browser's MediaSource plays (AAC, MP3, Opus); AC-3 / E-AC-3 / AC-4 mostly not
func browserAudio(codecs string) bool {
	c := strings.ToLower(codecs)
	return c == "" || strings.HasPrefix(c, "mp4a") || strings.HasPrefix(c, "mp3") || strings.HasPrefix(c, "opus")
}

// hdrQualities: a restreamer's NexPanel with adaptive quality on asks a channel's HLS for every quality ("all")
const hdrQualities = "X-NexPanel-Qualities"

// everyQuality: a restreamer line asking for every quality, on a channel giving them (beta); or a line of one of the
// admin's apps (its user agent) on a channel giving apps every quality: the app's player picks the quality (ABR)
func everyQuality(r *http.Request, res *AuthResult, h *Hub) bool {
	return res.Restreamer && h.rsAll() && r.Header.Get(hdrQualities) == "all" || !res.Preview && appQualities(r, h)
}

// appQualities: the request comes from one of the apps of Settings > Streaming (a part of its user agent, one per
// line, any case) on a channel giving apps every quality
func appQualities(r *http.Request, h *Hub) bool {
	if h == nil || !h.appAll() {
		return false
	}
	ua := strings.ToLower(r.UserAgent())
	for _, p := range strings.Split(cfg().ABRApps, "\n") {
		if p = strings.ToLower(strings.TrimSpace(p)); p != "" && strings.Contains(ua, p) {
			return true
		}
	}
	return false
}

// serveDashMaster: the HLS master of a DASH channel; rs: a restreamer line of a channel giving it every quality (each
// one a variant, up to the channel's own, so the restreamer's server adapts the quality to its own connection);
// browser (the panel's preview): only the audio tracks a browser
// plays (the manifest's first one when the output has none: browserSlot), or none (video only), since one AC-3 /
// E-AC-3 codec in CODECS makes hls.js refuse every quality
func serveDashMaster(w http.ResponseWriter, tok string, ds *dashSession, browser, rs bool) {
	reps := ds.refPeriod()
	var vids, auds, subs []*dashRep
	var vs, as, ss []slot
	slots := ds.hlsSlots()
	if all := ds.rsSlots(); rs && len(all) > 1 {
		slots = append(all, slices.DeleteFunc(slots, func(s slot) bool { return s.kind == "video" })...)
	}
	if s, ok := ds.browserSlot(); ok && browser {
		slots = append(slots, s)
	}
	for _, s := range slots {
		r := ds.pick(reps, s)
		if r == nil {
			continue
		}
		switch s.kind {
		case "video":
			vids, vs = append(vids, r), append(vs, s)
		case "audio":
			auds, as = append(auds, r), append(as, s)
		default:
			subs, ss = append(subs, r), append(ss, s)
		}
	}
	if browser {
		var ka []*dashRep
		var ks []slot
		for i, a := range auds {
			if browserAudio(a.codecs) {
				ka, ks = append(ka, a), append(ks, as[i])
			}
		}
		auds, as = ka, ks
	}
	var b strings.Builder
	b.WriteString("#EXTM3U\n#EXT-X-VERSION:4\n#EXT-X-INDEPENDENT-SEGMENTS\n")
	maxA := 0
	var acodecs []string
	seen := map[string]bool{}
	used := map[string]int{}
	name := func(r *dashRep, i int) string { // NAME must be unique in each group
		n := renditionName(r, i)
		k := r.kind + "|" + n
		used[k]++
		if used[k] > 1 {
			n = fmt.Sprintf("%s %d", n, used[k])
		}
		return n
	}
	for i, a := range auds {
		def := "NO"
		if i == 0 {
			def = "YES"
		}
		lang := ""
		if a.lang != "" {
			lang = fmt.Sprintf(`,LANGUAGE="%s"`, a.lang)
		}
		fmt.Fprintf(&b, "#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"aud\",NAME=\"%s\"%s,DEFAULT=%s,AUTOSELECT=YES,URI=\"/hlsd/%s/%s.m3u8\"\n", name(a, i), lang, def, tok, slotRID(as[i]))
		maxA = max(maxA, a.bw)
		if c := a.codecs; c != "" && !seen[c] {
			seen[c] = true
			acodecs = append(acodecs, c)
		}
	}
	for i, s := range subs {
		lang := ""
		if s.lang != "" {
			lang = fmt.Sprintf(`,LANGUAGE="%s"`, s.lang)
		}
		fmt.Fprintf(&b, "#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID=\"sub\",NAME=\"%s\"%s,DEFAULT=NO,AUTOSELECT=NO,FORCED=NO,URI=\"/hlsd/%s/%s.m3u8\"\n", name(s, i), lang, tok, slotRID(ss[i]))
	}
	for i, v := range vids {
		attrs := fmt.Sprintf("BANDWIDTH=%d", v.bw+maxA)
		if v.width > 0 {
			attrs += fmt.Sprintf(",RESOLUTION=%dx%d", v.width, v.height)
		}
		if rs && v.fps > 0 {
			attrs += fmt.Sprintf(",FRAME-RATE=%.3f", v.fps)
		}
		if v.codecs != "" {
			attrs += fmt.Sprintf(`,CODECS="%s"`, strings.Join(append([]string{v.codecs}, acodecs...), ","))
		}
		if len(auds) > 0 {
			attrs += `,AUDIO="aud"`
		}
		if len(subs) > 0 {
			attrs += `,SUBTITLES="sub"`
		}
		fmt.Fprintf(&b, "#EXT-X-STREAM-INF:%s\n/hlsd/%s/%s.m3u8\n", attrs, tok, slotRID(vs[i]))
	}
	if len(vids) == 0 && len(auds) > 0 {
		fmt.Fprintf(&b, "#EXT-X-STREAM-INF:BANDWIDTH=%d\n/hlsd/%s/%s.m3u8\n", auds[0].bw, tok, slotRID(as[0]))
	}
	w.Header().Set("Content-Type", "application/vnd.apple.mpegurl")
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Access-Control-Allow-Origin", "*")
	w.Write([]byte(b.String()))
}

func dashSessFor(tok string) (*hlsSess, *Hub, *dashSession) {
	hlsMu.Lock()
	s := hlsByTok[tok]
	if s != nil {
		s.last = time.Now()
	}
	hlsMu.Unlock()
	if s == nil || connKilled(s.c.id) {
		return nil, nil, nil
	}
	s.c.touch()
	h := findHub(s.hub)
	if h == nil {
		return s, nil, nil
	}
	h.lastUse.Store(time.Now().Unix())
	return s, h, h.dash.Load()
}

// /hlsd/<tok>/<rid>.m3u8  and  /hlsd/<tok>/<rid>/<seq>_<start>.ts|.vtt
func serveDashHLS(w http.ResponseWriter, r *http.Request, p []string) {
	s, h, ds := dashSessFor(p[1])
	if q := hubRelay(h); ds == nil && q != nil && strings.HasPrefix(p[2], "q") && appQualities(r, h) {
		q.serve(w, r, s, p)
		return
	}
	toPeer := (s == nil || s.peer) && peerAlive.Load() && !fromPeer(r)
	if ds == nil {
		if toPeer {
			proxyToPeer(w, r)
			return
		}
		http.NotFound(w, r)
		return
	}
	sl, ok := ds.slotFor(strings.TrimSuffix(p[2], ".m3u8"), s.c.rs && h != nil && h.rsAll() || appQualities(r, h))
	if !ok {
		if toPeer {
			proxyToPeer(w, r)
			return
		}
		http.NotFound(w, r)
		return
	}
	if len(p) == 3 {
		serveDashMedia(w, h, sl, ds)
		return
	}
	name := p[3]
	ext := ".ts"
	if strings.HasSuffix(name, ".vtt") {
		ext = ".vtt"
	}
	_, tS, ok := strings.Cut(strings.TrimSuffix(name, ext), "_")
	t, e := strconv.ParseInt(tS, 10, 64)
	l := ds.line(sl)
	i := sort.Search(len(l), func(i int) bool { return l[i].start >= t })
	if !ok || e != nil || i >= len(l) || l[i].start != t {
		if toPeer {
			proxyToPeer(w, r)
			return
		}
		http.NotFound(w, r)
		return
	}
	data, err := ds.rendition(r.Context(), l[i])
	if err != nil && sl.kind == "video" && sl.id != "" && r.Context().Err() == nil {
		// a restreamer's quality the source refuses for this segment: the channel's own picture at that time
		if ml := ds.line(slot{kind: "video"}); len(ml) > 0 {
			if j := sort.Search(len(ml), func(j int) bool { return ml[j].start >= t }); j < len(ml) && ml[j].start == t {
				data, err = ds.rendition(r.Context(), ml[j])
			}
		}
	}
	if err != nil && toPeer {
		proxyToPeer(w, r)
		return
	}
	if err != nil {
		http.Error(w, err.Error(), http.StatusBadGateway)
		return
	}
	if ext == ".vtt" {
		w.Header().Set("Content-Type", "text/vtt; charset=utf-8")
	} else {
		if sl.kind == "video" && s != nil {
			data = s.cardDashSegment(data) // announcement card (card.go): this viewer's copy
		}
		w.Header().Set("Content-Type", "video/mp2t")
	}
	w.Header().Set("Content-Length", strconv.Itoa(len(data)))
	w.Header().Set("Access-Control-Allow-Origin", "*")
	out(w, liveIdle, nil).Write(data)
}

// hlsNum: media sequence and discontinuity numbers of one rendition, kept by the hub so they keep counting up
// across manifest refreshes, ad breaks and reconnects
type hlsNum struct {
	last    int64 // start of the last numbered piece
	lastEnd int64
	seq     int64
	disc    int64
	init    string
	started bool
	at      map[int64]hlsMark
	tl      []discMark // the reference rendition: from when each discontinuity number counts
	pdtSet  bool       // the reference rendition: pdtW0 (unix ms) is the date of source time pdtS0 (90 kHz)
	pdtS0   int64
	pdtW0   int64
}

type discMark struct{ at, disc int64 }

type hlsMark struct {
	seq, disc int64
	tag       bool // EXT-X-DISCONTINUITY before it (other init segment: ad break / programme, or a jump in time)
	ok        bool
}

type span struct{ from, to int64 }

// markHeld: [from, to) of the source went out as a frozen picture (an ad break the ad server refused)
func (h *Hub) markHeld(from, to int64) {
	h.numMu.Lock()
	defer h.numMu.Unlock()
	if n := len(h.dashHeld); n > 0 && h.dashHeld[n-1].to >= from-90 {
		h.dashHeld[n-1].to = max(h.dashHeld[n-1].to, to)
		return
	}
	h.dashHeld = append(h.dashHeld, span{from, to})
	if len(h.dashHeld) > 64 {
		h.dashHeld = h.dashHeld[len(h.dashHeld)-64:]
	}
}

// notHeld: the pieces HLS viewers can get (a held ad break has no segments: players see a discontinuity)
func (h *Hub) notHeld(l []piece) []piece {
	h.numMu.Lock()
	defer h.numMu.Unlock()
	if len(h.dashHeld) == 0 {
		return l
	}
	out := make([]piece, 0, len(l))
	for _, pc := range l {
		held := false
		for _, s := range h.dashHeld {
			if min(pc.end, s.to)-max(pc.start, s.from) > (pc.end-pc.start)/2 {
				held = true
				break
			}
		}
		if !held {
			out = append(out, pc)
		}
	}
	return out
}

// numOf: the numbers of rendition key (numMu held)
func (h *Hub) numOf(key string) *hlsNum {
	if h.hlsNums == nil {
		h.hlsNums = map[string]*hlsNum{}
	}
	n := h.hlsNums[key]
	if n == nil {
		n = &hlsNum{last: unset, at: map[int64]hlsMark{}}
		h.hlsNums[key] = n
	}
	return n
}

// wentBack: the source timeline went back (other source): numbers go on from there, on a new date
func (n *hlsNum) wentBack(l []piece) {
	if len(l) > 0 && n.last != unset && l[len(l)-1].start < n.last-60*90000 {
		n.last, n.at, n.tl, n.pdtSet = unset, map[int64]hlsMark{}, nil, false
	}
}

// purge: what players stopped asking for more than 20 min ago
func (n *hlsNum) purge() {
	if len(n.at) <= 4000 {
		return
	}
	cut := n.last - 20*60*90000
	for t := range n.at {
		if t < cut {
			delete(n.at, t)
		}
	}
	if k := sort.Search(len(n.tl), func(i int) bool { return n.tl[i].at > cut }); k > 1 {
		n.tl = n.tl[k-1:] // the number counting at cut stays
	}
}

// discAt: the reference's discontinuity number at source time t (tl not empty)
func (n *hlsNum) discAt(t int64) int64 {
	k := sort.Search(len(n.tl), func(i int) bool { return n.tl[i].at > t }) - 1
	return n.tl[max(k, 0)].disc
}

func (h *Hub) number(key string, l []piece) []hlsMark {
	h.numMu.Lock()
	defer h.numMu.Unlock()
	n := h.numOf(key)
	n.wentBack(l)
	out := make([]hlsMark, len(l))
	for i, pc := range l {
		if m, ok := n.at[pc.start]; ok {
			out[i] = m
			continue
		}
		if n.last != unset && pc.start <= n.last {
			continue // older than what players already saw: never listed, numbers must not move
		}
		init := pc.rep.initKey()
		var m hlsMark
		switch {
		case !n.started:
			n.seq, n.started = pc.start/90000, true
		case n.last == unset:
			n.seq, n.disc, m.tag = n.seq+1, n.disc+1, true
		default:
			n.seq++
			if init != n.init || pc.start > n.lastEnd+6*90000 || pc.start < n.lastEnd-900 {
				n.disc, m.tag = n.disc+1, true
			}
		}
		m.seq, m.disc, m.ok = n.seq, n.disc, true
		n.at[pc.start], n.last, n.lastEnd, n.init = m, pc.start, pc.end, init
		if k := len(n.tl); k == 0 || n.tl[k-1].disc != m.disc {
			n.tl = append(n.tl, discMark{pc.start, m.disc})
		}
		out[i] = m
	}
	n.purge()
	return out
}

// follow: the numbers of a rendition other than the reference (audio, subtitles): its own segment numbers (they never
// move) with the reference's discontinuity number at the same time (the segment's middle), a discontinuity where it
// changes. A segment the reference has not numbered yet waits for it, unless the reference's next segment of the
// manifest (rf) starts after it: the reference can still have a discontinuity before it, and numbers never move.
func (h *Hub) follow(key, ref string, l, rf []piece) []hlsMark {
	h.numMu.Lock()
	defer h.numMu.Unlock()
	r, n := h.numOf(ref), h.numOf(key)
	n.wentBack(l)
	next := int64(unset)
	if k := sort.Search(len(rf), func(i int) bool { return rf[i].start > r.last }); r.last != unset && k < len(rf) {
		next = rf[k].start
	}
	out := make([]hlsMark, len(l))
	for i, pc := range l {
		if m, ok := n.at[pc.start]; ok {
			out[i] = m
			continue
		}
		if n.last != unset && pc.start <= n.last {
			continue
		}
		mid := pc.start + (pc.end-pc.start)/2
		if len(r.tl) == 0 || mid >= r.lastEnd && (next == unset || mid >= next) {
			break
		}
		d := max(r.discAt(mid), n.disc)
		var m hlsMark
		if !n.started {
			n.seq, n.started = pc.start/90000, true
		} else {
			n.seq++
			m.tag = d > n.disc
		}
		m.seq, m.disc, m.ok = n.seq, d, true
		n.disc = d
		n.at[pc.start], n.last, n.lastEnd = m, pc.start, pc.end
		out[i] = m
	}
	n.purge()
	return out
}

// hlsRef: the rendition whose discontinuities every rendition takes: the main video, else (radio) the first sound
func (d *dashSession) hlsRef() slot {
	if l := d.tsSlots(); len(l) > 0 {
		return l[0]
	}
	return slot{kind: "video"}
}

// hlsMarks: the numbers of rendition s. Every rendition takes the reference's discontinuities, so matching content
// has the same discontinuity number everywhere (RFC 8216 6.2.4): players keeping one timestamp adjuster per number
// (ExoPlayer) keep the sound with the picture
func (d *dashSession) hlsMarks(h *Hub, s, ref slot, l []piece, listed func(slot) []piece) []hlsMark {
	switch {
	case s.kind == "video" && s.id != "":
		return d.rsMarks(h, l, listed(slot{kind: "video"}))
	case s == ref:
		return h.number(s.key(), l)
	}
	h.number(ref.key(), listed(ref))
	return h.follow(s.key(), ref.key(), l, h.notHeld(d.line(ref)))
}

// pdtBase: the date of the reference's timeline, set when first listed (pos: the source time the output reached, now);
// every rendition dates its segments from it (EXT-X-PROGRAM-DATE-TIME: the same date for the same time everywhere)
func (h *Hub) pdtBase(ref string, pos int64) (int64, int64) {
	h.numMu.Lock()
	defer h.numMu.Unlock()
	r := h.numOf(ref)
	if !r.pdtSet {
		r.pdtS0, r.pdtW0, r.pdtSet = pos, time.Now().UnixMilli(), true
	}
	return r.pdtS0, r.pdtW0
}

// targetDur: the channel's target duration, the same in every rendition (Apple 8.2) and never going down (RFC 8216
// 6.2.2), from the longest segment of the lines, rounded to the nearest second (4.3.3.1)
func (h *Hub) targetDur(ls ...[]piece) int64 {
	td := int64(1)
	for _, l := range ls {
		for _, pc := range l {
			td = max(td, int64(math.Round(float64(pc.end-pc.start)/90000)))
		}
	}
	h.numMu.Lock()
	defer h.numMu.Unlock()
	h.hlsTD = max(h.hlsTD, td)
	return h.hlsTD
}

func serveDashMedia(w http.ResponseWriter, h *Hub, s slot, ds *dashSession) {
	listed := func(s slot) []piece {
		l := ds.line(s)
		if ds.isLive() {
			// like the TS output: the delay behind the live edge, only what is downloaded already
			lim := h.dashPos.Load()
			l = h.notHeld(l[:sort.Search(len(l), func(i int) bool { return l[i].end > lim+90 })])
		}
		return l
	}
	l := listed(s)
	ref := ds.hlsRef()
	marks := ds.hlsMarks(h, s, ref, l, listed)
	rsq := s.kind == "video" && s.id != ""
	var list []int
	for i := range l {
		if marks[i].ok {
			list = append(list, i)
		}
	}
	if rsq && ds.isLive() {
		ds.rsTouch(h, s)
		// the newest segments only once converted (converted ahead): the restreamer's downloads measure its own
		// connection, not this server waiting for the source
		for n := 0; n < 2 && len(list) > 0 && !ds.rendDone(l[list[len(list)-1]]); n++ {
			list = list[:len(list)-1]
		}
	}
	live := ds.isLive()
	td := h.targetDur(l, listed(ref))
	if n := max(cfg().HLSList, 6); live && len(list) > n {
		// players stay 3 target durations behind the end (RFC 8216 6.3.3): one more is listed before that
		k, sum := len(list)-n, int64(0)
		for _, i := range list[k:] {
			sum += l[i].end - l[i].start
		}
		for ; k > 0 && sum < 4*td*90000; k-- {
			sum += l[list[k-1]].end - l[list[k-1]].start
		}
		list = list[k:]
	}
	maxd, win := 1.0, 0.0
	for _, i := range list {
		maxd = math.Max(maxd, float64(l[i].end-l[i].start)/90000)
		win += float64(l[i].end-l[i].start) / 90000
	}
	// segments stay while listed, plus what a player may still ask after reading this playlist (keepPlayed)
	ds.hlsWin.Store(int64((win + 2*maxd + 5) * 1000))
	ds.hlsAt.Store(time.Now().UnixMilli())
	ext := ".ts"
	if s.kind == "text" {
		ext = ".vtt"
	}
	rid := slotRID(s)
	var b strings.Builder
	fmt.Fprintf(&b, "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:%d\n", td)
	var s0, w0 int64
	if len(list) > 0 {
		m := marks[list[0]]
		fmt.Fprintf(&b, "#EXT-X-MEDIA-SEQUENCE:%d\n#EXT-X-DISCONTINUITY-SEQUENCE:%d\n", m.seq, m.disc)
		if live {
			s0, w0 = h.pdtBase(ref.key(), h.dashPos.Load())
		}
	}
	if !live {
		b.WriteString("#EXT-X-PLAYLIST-TYPE:VOD\n")
	}
	for k, i := range list {
		if k > 0 && marks[i].tag {
			b.WriteString("#EXT-X-DISCONTINUITY\n")
		}
		if live { // the same date for the same time in every rendition (players line the renditions up on it)
			fmt.Fprintf(&b, "#EXT-X-PROGRAM-DATE-TIME:%s\n", time.UnixMilli(w0+(l[i].start-s0)/90).UTC().Format("2006-01-02T15:04:05.000Z"))
		}
		fmt.Fprintf(&b, "#EXTINF:%.3f,\n%s/%d_%d%s\n", float64(l[i].end-l[i].start)/90000, rid, marks[i].seq, l[i].start, ext)
	}
	if !live {
		b.WriteString("#EXT-X-ENDLIST\n")
	}
	w.Header().Set("Content-Type", "application/vnd.apple.mpegurl")
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Access-Control-Allow-Origin", "*")
	w.Write([]byte(b.String()))
}

// rendEntry: one HLS segment of one rendition, converted once and shared by every viewer of the server; the first
// request converts it (on the channel's context: a viewer leaving never cancels it for the others), the others wait
type rendEntry struct {
	data []byte
	err  error
	done chan struct{}
	at   time.Time // made (or failed) at
	refs atomic.Int32
}

// rendFailTTL: a failed conversion answers its error that long, so pollers do not all ask the source again at once
const rendFailTTL = time.Second

// rendBytes: RAM of this channel's converted HLS segments
func (d *dashSession) rendBytes() int64 { return d.rendN.Load() }

// rsMarks: the numbers of a restreamer's quality: the channel's own video numbers at the same times, so every quality
// is numbered alike (HLS players switch quality on the segment number)
func (d *dashSession) rsMarks(h *Hub, l, main []piece) []hlsMark {
	mm := h.number(slot{kind: "video"}.key(), main)
	at := make(map[int64]hlsMark, len(main))
	for i, pc := range main {
		at[pc.start] = mm[i]
	}
	out := make([]hlsMark, len(l))
	for i, pc := range l {
		out[i] = at[pc.start]
	}
	return out
}

// rsTouch: a restreamer plays quality s: its newest segments are converted ahead while it does (30 s)
func (d *dashSession) rsTouch(h *Hub, s slot) {
	d.mu.Lock()
	if d.rsSeen == nil {
		d.rsSeen = map[string]rsUse{}
	}
	d.rsSeen[s.key()] = rsUse{s, time.Now()}
	run := !d.rsRun
	d.rsRun = true
	d.mu.Unlock()
	if run {
		go d.rsAhead(h)
	}
}

// rsAhead: the last 3 listable segments of each quality restreamers play, converted before they ask
func (d *dashSession) rsAhead(h *Hub) {
	t := time.NewTicker(500 * time.Millisecond)
	defer t.Stop()
	for {
		select {
		case <-d.ctx.Done():
			d.mu.Lock()
			d.rsRun = false
			d.mu.Unlock()
			return
		case <-t.C:
		}
		var ss []slot
		d.mu.Lock()
		for k, u := range d.rsSeen {
			if time.Since(u.at) > 30*time.Second {
				delete(d.rsSeen, k)
			} else {
				ss = append(ss, u.s)
			}
		}
		if len(ss) == 0 {
			d.rsRun = false
			d.mu.Unlock()
			return
		}
		d.mu.Unlock()
		lim := h.dashPos.Load()
		for _, s := range ss {
			l := d.line(s)
			n := sort.Search(len(l), func(i int) bool { return l[i].end > lim+90 })
			for i := max(0, n-3); i < n; i++ {
				if !d.rendStarted(l[i]) {
					go d.rendition(d.ctx, l[i])
				}
			}
		}
	}
}

func rendKey(pc piece) string { return pc.rep.segKey(pc.seg) + "|" + strconv.FormatInt(pc.end, 10) }

// rendStarted: pc is converted or being converted (a failure counts once rendFailTTL is over)
func (d *dashSession) rendStarted(pc piece) bool {
	d.mu.Lock()
	defer d.mu.Unlock()
	e := d.rend[rendKey(pc)]
	if e == nil {
		return false
	}
	select {
	case <-e.done:
		return e.err == nil || time.Since(e.at) <= rendFailTTL
	default:
		return true
	}
}

// rendDone: pc's conversion is over (made or failed: a failed one is answered with the channel's own picture)
func (d *dashSession) rendDone(pc piece) bool {
	d.mu.Lock()
	defer d.mu.Unlock()
	e := d.rend[rendKey(pc)]
	if e == nil {
		return false
	}
	select {
	case <-e.done:
		return true
	default:
		return false
	}
}

// rendition converts one DASH segment to a single-track TS (video or audio) or a WebVTT file, once
func (d *dashSession) rendition(ctx context.Context, pc piece) ([]byte, error) {
	k := rendKey(pc)
	d.mu.Lock()
	e := d.rend[k]
	if e != nil {
		select {
		case <-e.done:
			if e.err != nil && time.Since(e.at) > rendFailTTL {
				delete(d.rend, k) // failed a while ago: try again
				e = nil
			}
		default:
		}
	}
	if e == nil {
		e = &rendEntry{done: make(chan struct{}), at: time.Now()}
		d.rend[k] = e
		e.refs.Add(1)
		d.mu.Unlock()
		wConversions.Add(1)
		data, err := d.convert(pc)
		d.mu.Lock()
		e.data, e.err, e.at = data, err, time.Now()
		if d.rend[k] == e && err == nil {
			d.rendN.Add(int64(len(data)))
		}
		d.mu.Unlock()
		close(e.done)
		e.refs.Add(-1)
		return data, err
	}
	e.refs.Add(1)
	d.mu.Unlock()
	defer e.refs.Add(-1)
	wRendHits.Add(1)
	select {
	case <-e.done:
		return e.data, e.err
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

// sweepRendLocked (d.mu held): renditions go once no HLS playlist can list them any more (keep), failed ones after
// rendFailTTL; one being converted or sent is kept
func (d *dashSession) sweepRendLocked(now time.Time, keep time.Duration) {
	hls := now.UnixMilli()-d.hlsAt.Load() < 30000
	for k, e := range d.rend {
		select {
		case <-e.done:
		default:
			continue
		}
		if e.refs.Load() > 0 {
			continue
		}
		if e.err != nil && now.Sub(e.at) > rendFailTTL || e.err == nil && (!hls || now.Sub(e.at) > keep) {
			delete(d.rend, k)
			d.rendN.Add(-int64(len(e.data)))
		}
	}
}

// keepPlayed: how long a played segment stays: usedKeep, or while HLS playlists may still list it and players ask it
func (d *dashSession) keepPlayed(now time.Time) time.Duration {
	if now.UnixMilli()-d.hlsAt.Load() < 30000 {
		return max(usedKeep, time.Duration(d.hlsWin.Load())*time.Millisecond)
	}
	return usedKeep
}

// hlsDecodeAhead: how long before it shows the key frame of a converted video segment is decoded (200 ms: more
// than the decode delay of the B-frames of any usual quality)
const hlsDecodeAhead = 18000

// convert: one piece as a single-track TS, or WebVTT (on the channel's context, not the viewer's)
func (d *dashSession) convert(pc piece) ([]byte, error) {
	tr, ss, err := d.samples(d.ctx, pc.rep, pc.seg)
	if err != nil {
		return nil, err
	}
	if pc.rep.kind == "text" {
		return buildVTT(tr, ss, pc.start, float64(pc.seg.t)/float64(max(pc.rep.ts, 1))), nil
	}
	if !tsSupported(tr.codec) {
		return nil, fmt.Errorf("codec %s cannot be carried in MPEG-TS", tr.codec)
	}
	m := newTSMux([]*mp4Track{tr})
	m.psi()
	st := m.streams[0]
	var b []muxSample
	toKey := false
	early := int64(0) // video: every quality decodes its key frame hlsDecodeAhead before it shows (one quality to
	// another, a restreamer's decode times keep going up whatever their B-frames or frame rate)
	for i := range ss {
		if tr.kind == "vide" && ss[i].key {
			if d := pc.rep.sample90(tr, ss[i].dts+int64(ss[i].cto)) - pc.rep.sample90(tr, ss[i].dts); d >= 0 && d <= hlsDecodeAhead {
				early = hlsDecodeAhead - d
			}
			break
		}
	}
	for i := range ss {
		s := &ss[i]
		dts, pts := pc.rep.sample90(tr, s.dts)-early, pc.rep.sample90(tr, s.dts+int64(s.cto))
		if dts >= pc.end {
			break // past the period end
		}
		if pts < pc.start-900 || toKey && !s.key {
			toKey = tr.kind == "vide" // before the period start: not shown, nor what depends on it
			continue
		}
		toKey = false
		b = append(b, muxSample{st: st, pts: pts, dts: dts, data: esData(tr, s), key: s.key})
	}
	m.write(b)
	return m.take(), nil
}

func vttTime(sec float64) string {
	if sec < 0 {
		sec = 0
	}
	ms := int64(math.Round(sec * 1000))
	return fmt.Sprintf("%02d:%02d:%02d.%03d", ms/3600000, ms/60000%60, ms/1000%60, ms%1000)
}

var (
	ttmlP    = regexp.MustCompile(`(?s)<(?:tt:)?p\b([^>]*)>(.*?)</(?:tt:)?p>`)
	ttmlAttr = regexp.MustCompile(`\b(begin|end)="([^"]+)"`)
	ttmlBr   = regexp.MustCompile(`<(?:tt:)?br\s*/?>`)
	ttmlTag  = regexp.MustCompile(`<[^>]+>`)
	ttmlTick = regexp.MustCompile(`tickRate="(\d+)"`)
)

func ttmlTime(v string, tick float64) (float64, bool) {
	v = strings.TrimSpace(v)
	switch {
	case strings.HasSuffix(v, "ms"):
		f, err := strconv.ParseFloat(strings.TrimSuffix(v, "ms"), 64)
		return f / 1000, err == nil
	case strings.HasSuffix(v, "t"):
		f, err := strconv.ParseFloat(strings.TrimSuffix(v, "t"), 64)
		return f / tick, err == nil
	case strings.HasSuffix(v, "s"):
		f, err := strconv.ParseFloat(strings.TrimSuffix(v, "s"), 64)
		return f, err == nil
	}
	parts := strings.Split(v, ":")
	if len(parts) < 3 {
		return 0, false
	}
	hh, _ := strconv.ParseFloat(parts[0], 64)
	mm, _ := strconv.ParseFloat(parts[1], 64)
	ss, _ := strconv.ParseFloat(parts[2], 64)
	t := hh*3600 + mm*60 + ss
	if len(parts) == 4 {
		ff, _ := strconv.ParseFloat(parts[3], 64)
		t += ff / 25
	}
	return t, true
}

// buildVTT: WebVTT for one segment, cue times relative to the segment start; X-TIMESTAMP-MAP aligns it with the TS video
func buildVTT(tr *mp4Track, ss []mp4Sample, start90 int64, segStart float64) []byte {
	var b strings.Builder
	fmt.Fprintf(&b, "WEBVTT\nX-TIMESTAMP-MAP=MPEGTS:%d,LOCAL:00:00:00.000\n\n", start90&0x1FFFFFFFF)
	if len(ss) == 0 {
		return []byte(b.String())
	}
	ts := float64(tr.timescale)
	for _, s := range ss {
		st, en := float64(s.dts)/ts-segStart, float64(s.dts+int64(s.dur))/ts-segStart
		switch tr.codec {
		case "wvtt":
			boxes(s.data, func(t string, p []byte, _ int) error {
				if t != "vttc" {
					return nil
				}
				text, sett := string(child(p, "payl")), string(child(p, "sttg"))
				if strings.TrimSpace(text) != "" {
					fmt.Fprintf(&b, "%s --> %s %s\n%s\n\n", vttTime(st), vttTime(en), sett, text)
				}
				return nil
			})
		case "stpp":
			doc := string(s.data)
			tick := 10000000.0
			if m := ttmlTick.FindStringSubmatch(doc); m != nil {
				tick, _ = strconv.ParseFloat(m[1], 64)
			}
			for _, m := range ttmlP.FindAllStringSubmatch(doc, -1) {
				var bt, et float64
				okB, okE := false, false
				for _, a := range ttmlAttr.FindAllStringSubmatch(m[1], -1) {
					if a[1] == "begin" {
						bt, okB = ttmlTime(a[2], tick)
					} else {
						et, okE = ttmlTime(a[2], tick)
					}
				}
				if !okB || !okE {
					continue
				}
				text := strings.TrimSpace(ttmlTag.ReplaceAllString(ttmlBr.ReplaceAllString(m[2], "\n"), ""))
				if text == "" {
					continue
				}
				// TTML times are on the media timeline (or relative to the sample when small)
				if bt < segStart-1 {
					bt, et = bt+float64(s.dts)/ts, et+float64(s.dts)/ts
				}
				fmt.Fprintf(&b, "%s --> %s\n%s\n\n", vttTime(bt-segStart), vttTime(et-segStart), text)
			}
		}
	}
	return []byte(b.String())
}
