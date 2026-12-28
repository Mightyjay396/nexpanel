package main

import (
	"crypto/rand"
	"encoding/hex"
	"errors"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"time"
)

type hlsSess struct {
	token string
	hub   int64
	c     *conn
	qual  hlsQuality
	last  time.Time
	peer  bool // came from the previous engine (its segment numbers are served by it)
	moved bool // taken by the new engine (draining engine)

	cardMu   sync.Mutex
	card     *cardState // announcement card showing (card.go)
	cardSeen int64      // last card this session had
}

var (
	hlsMu    sync.Mutex
	hlsByTok = map[string]*hlsSess{}
	hlsByCid = map[string]*hlsSess{}
)

func serveLive(w http.ResponseWriter, r *http.Request, user, pass, idext string) {
	isHLS := strings.HasSuffix(idext, ".m3u8")
	id, err := strconv.ParseInt(strings.TrimSuffix(strings.TrimSuffix(idext, ".m3u8"), ".ts"), 10, 64)
	if err != nil {
		http.NotFound(w, r)
		return
	}
	fmtx := "ts"
	if isHLS {
		fmtx = "m3u8"
	}
	slot := 0
	if !isHLS {
		k := user + "\x00" + pass + "\x00" + strconv.FormatInt(id, 10) + "\x00" + clientIP(r) + "\x00" + r.UserAgent()
		slot = tsSlotTake(k)
		defer tsSlotFree(k, slot)
	}
	res, err := authorizeSlot(user, pass, "live", id, clientIP(r), r.UserAgent(), fmtx, viaOf(r), slot)
	if err != nil {
		authFail(w, r, authWho{user, pass, "live", id}, err, fmtx)
		return
	}
	if res.Redirect != "" {
		http.Redirect(w, r, redirectTo(r, res)+r.URL.RequestURI(), http.StatusFound)
		return
	}
	if res.Content.Viewer != "" {
		serveViewer(w, r, res, user, isHLS)
		return
	}
	if res.Content.halted() {
		if !offlineClip(w, r, res, fmtx, nil) {
			http.Error(w, "channel stopped", http.StatusServiceUnavailable)
		}
		return
	}
	h := getHub(id, res.Content)
	h.lastUse.Store(time.Now().Unix())
	if isHLS {
		serveHLSPlaylist(w, r, h, res)
		return
	}
	c := acquire(res, 3*time.Second)
	defer c.release()
	renewalCard(c, res)
	h.join()
	defer h.leave()
	w.Header().Set("Content-Type", "video/mp2t")
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Connection", "close")
	if !waitFirst(r, h, c.kill) {
		// the clip ends as soon as the channel plays again: the player reconnects straight to it
		if r.Context().Err() == nil && offlineClip(w, r, res, "ts", h.playable) {
			return
		}
		http.Error(w, "stream unavailable", http.StatusServiceUnavailable)
		return
	}
	w.WriteHeader(200)
	pumpTS(w, r, h, c.kill, &tsHand{c: c})
}

// live MPEG-TS: each stream a player holds open is its own connection, like XC VM (two identical devices at one
// address on one channel are two screens); a device's first stream keeps the plain id, a second one meanwhile slot 1
var (
	tsSlotMu sync.Mutex
	tsSlots  = map[string][]bool{}
)

func tsSlotTake(k string) int {
	tsSlotMu.Lock()
	defer tsSlotMu.Unlock()
	u := tsSlots[k]
	for i, busy := range u {
		if !busy {
			u[i] = true
			return i
		}
	}
	tsSlots[k] = append(u, true)
	return len(u)
}

func tsSlotFree(k string, n int) {
	tsSlotMu.Lock()
	defer tsSlotMu.Unlock()
	u := tsSlots[k]
	if n < len(u) {
		u[n] = false
	}
	for len(u) > 0 && !u[len(u)-1] {
		u = u[:len(u)-1]
	}
	if len(u) == 0 {
		delete(tsSlots, k)
	} else {
		tsSlots[k] = u
	}
}

// offlineClip: the offline clip for a player; a restreamer line (another panel pulling the channel) gets a plain 503
// instead, so it goes to its backup sources at once rather than relaying the clip as if the channel played
func offlineClip(w http.ResponseWriter, r *http.Request, res *AuthResult, fmtx string, back func() bool) bool {
	if res.Restreamer {
		return false
	}
	return serveVideoUntil(w, r, "offline", fmtx, back)
}

// waitFirst returns as soon as a keyframe is buffered (the player shows a clean picture at once); a dead channel answers at once
func waitFirst(r *http.Request, h *Hub, kill <-chan struct{}) bool {
	if h.failed() && !h.recheck(r.Context()) {
		return false
	}
	deadline := time.After(time.Duration(cfg().OnDemandWait) * time.Second)
	var first time.Time
	for {
		if h.failed() {
			return false
		}
		if h.lastData.Load() != 0 {
			if first.IsZero() {
				first = time.Now()
			}
			if h.seg.lastKeyOff() > 0 || time.Since(first) > 3*time.Second { // radio / no keyframe: start anyway
				return true
			}
		}
		select {
		case <-r.Context().Done():
			return false
		case <-kill:
			return false
		case <-deadline:
			return h.lastData.Load() != 0
		case <-h.wake():
		case <-time.After(100 * time.Millisecond): // source failures are not writes
		}
	}
}

// waitHLS waits until ready() or the channel is dead; true when ready
func waitHLS(r *http.Request, h *Hub, deadline time.Time, ready func() bool) bool {
	for !ready() {
		if h.failed() || time.Now().After(deadline) {
			return false
		}
		select {
		case <-r.Context().Done():
			return false
		case <-h.wake():
		case <-time.After(100 * time.Millisecond):
		}
	}
	return true
}

// pumpTS sends the shared live TS from the start offset until the client leaves or is killed
// t: the viewer can move to a new engine with its socket on a handover (nil: never)
func pumpTS(rw http.ResponseWriter, r *http.Request, h *Hub, kill <-chan struct{}, t *tsHand) {
	w := out(rw, liveIdle, kill)
	if hd := h.seg.header(); len(hd) > 0 {
		w.Write(hd)
	}
	p := cfg().Prebuffer
	if t != nil && t.c != nil && t.c.rs && cfg().RsOwnPrebuf {
		p = cfg().RsPrebuffer
	}
	off := h.startOffset(p)
	if k := h.seg.lastKeyOff(); t != nil && t.latest && k > 0 {
		off = k
	}
	var hand <-chan struct{}
	if t != nil && r.TLS == nil {
		hand = h.moveGo // closed on a handover once the new engine plays this channel
		h.movable.Add(1)
		defer h.movable.Add(-1)
	}
	buf := getBuf(188 * 700)
	defer putBuf(buf)
	// server tree and restreamer lines: while the channel plays here, a null packet each second without data (an HLS
	// source with long segments writes nothing between two): a child server counts its stall time only once this server
	// no longer has the channel either, another panel or proxy pulling the line does not drop it as dead
	var keep func() error
	if t != nil && (t.relay || t.c != nil && t.c.rs) {
		keep = func() error {
			if h.status() != "online" {
				return nil
			}
			if _, err := w.Write(tsNull); err != nil {
				return err
			}
			return w.rc.Flush() // 188 bytes would wait in the connection's buffer
		}
	}
	var card *cardState
	var cardSeen int64
	var qual *tsQuality
	if t != nil && t.c != nil && !t.relay {
		qual = newTSQuality(h, r)
	}
	for {
		select {
		case <-hand:
			if handTS(rw, r, h, t) {
				return
			}
			hand = nil
		default:
		}
		n, noff, wait, stopped := h.read(off, buf)
		if stopped {
			return
		}
		if n == 0 {
			if err := h.waitData(r.Context(), wait, kill, hand, keep); err != nil && err != errHandover {
				return
			}
			continue
		}
		off = noff
		data := buf[:n]
		// a card is taken with the channel's bytes (an on-demand channel starting: once it plays)
		if t != nil && !t.relay {
			if j := t.c.cardFor(&cardSeen); j != nil {
				if card = card.next(h, j); card != nil && j.lead > 0 {
					card.ready(2 * time.Second) // a renewal card not made ahead: its picture before the prebuffer goes
				}
			}
		}
		if card != nil {
			if data = card.filter(data); card.idle() {
				card = nil
			}
		}
		if _, err := w.Write(data); err != nil {
			return
		}
		if qual != nil {
			qual.sent(h, t.c, n)
		}
		select {
		case <-kill:
			return
		default:
		}
	}
}

func newToken() string {
	b := make([]byte, 16)
	rand.Read(b)
	return hex.EncodeToString(b)
}

func serveHLSPlaylist(w http.ResponseWriter, r *http.Request, h *Hub, res *AuthResult) {
	c := acquire(res, 30*time.Second)
	c.release()
	renewalCard(c, res)
	hlsMu.Lock()
	s, ok := hlsByCid[res.ConnID]
	if !ok || s.c != c {
		s = &hlsSess{token: newToken(), hub: h.id, c: c}
		hlsByCid[res.ConnID] = s
		hlsByTok[s.token] = s
	}
	s.hub = h.id
	s.last = time.Now()
	hlsMu.Unlock()
	deadline := time.Now().Add(time.Duration(cfg().OnDemandWait+cfg().HLSSegment) * time.Second)
	if h.failed() {
		h.recheck(r.Context())
	}
	// DASH channels: multi-quality HLS with every audio track and subtitles, converted segment by segment
	if h.isDASHSource() {
		// the manifest alone is not enough (ClearKey channels: segments or keys can still be refused)
		waitHLS(r, h, deadline, func() bool { return h.dash.Load() != nil && time.Now().Unix()-h.lastData.Load() <= 10 })
	}
	if ds := h.dash.Load(); ds != nil && len(ds.snapshot()) > 0 && !h.failed() {
		serveDashMaster(w, s.token, ds, res.Preview, everyQuality(r, res, h))
		return
	}
	// like XC_VM: the playlist is answered as soon as the first segment exists
	if !waitHLS(r, h, deadline, func() bool { return h.seg.count() > 0 }) && r.Context().Err() != nil {
		return
	}
	if h.seg.count() == 0 {
		if offlineClip(w, r, res, "m3u8", nil) {
			return
		}
		http.Error(w, "stream unavailable", http.StatusServiceUnavailable)
		return
	}
	w.Header().Set("Content-Type", "application/vnd.apple.mpegurl")
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Access-Control-Allow-Origin", "*")
	// an app of Settings > Streaming on a channel relaying every quality of its HLS source (qualrelay.go)
	if q := h.qrel.Load(); q != nil && !res.Preview && appQualities(r, h) {
		w.Write([]byte(q.masterFor(s.token)))
		return
	}
	w.Write([]byte(h.seg.playlist("/hls/" + s.token + "/")))
}

func serveSegment(w http.ResponseWriter, r *http.Request, token, file string) {
	seq, err := strconv.ParseInt(strings.TrimSuffix(file, ".ts"), 10, 64)
	hlsMu.Lock()
	s := hlsByTok[token]
	if s != nil {
		s.last = time.Now()
	}
	hlsMu.Unlock()
	if s == nil || err != nil {
		if s == nil && err == nil && peerAlive.Load() && !fromPeer(r) {
			proxyToPeer(w, r)
			return
		}
		http.NotFound(w, r)
		return
	}
	if connKilled(s.c.id) {
		http.Error(w, "connection closed", http.StatusForbidden)
		return
	}
	s.c.touch()
	h := findHub(s.hub)
	if h == nil {
		http.NotFound(w, r)
		return
	}
	h.lastUse.Store(time.Now().Unix())
	sb, dur := h.seg.getDur(seq)
	if sb == nil {
		if s.peer && peerAlive.Load() && !fromPeer(r) {
			proxyToPeer(w, r)
			return
		}
		http.NotFound(w, r)
		return
	}
	defer sb.unref()
	data := s.cardSegment(h, sb.b)
	w.Header().Set("Content-Type", "video/mp2t")
	w.Header().Set("Content-Length", strconv.Itoa(len(data)))
	w.Header().Set("Access-Control-Allow-Origin", "*")
	if _, err := out(w, liveIdle, s.c.kill).Write(data); err == nil {
		s.qual.fetched(s.c, dur)
	}
}

// hlsCounts: HLS viewers per channel, in one pass (stats of every channel every few seconds)
func hlsCounts() map[int64]int {
	hlsMu.Lock()
	defer hlsMu.Unlock()
	m := map[int64]int{}
	for _, s := range hlsByTok {
		if !s.moved && time.Since(s.last) < 30*time.Second {
			m[s.hub]++
		}
	}
	return m
}

func hlsWatching(id int64) bool {
	hlsMu.Lock()
	defer hlsMu.Unlock()
	for _, s := range hlsByTok {
		if s.hub == id && !s.moved && time.Since(s.last) < 30*time.Second {
			return true
		}
	}
	return false
}

func hlsDropKilled() {
	hlsMu.Lock()
	defer hlsMu.Unlock()
	for t, s := range hlsByTok {
		if s.c.killed || time.Since(s.last) > 2*time.Minute {
			delete(hlsByTok, t)
			if hlsByCid[s.c.id] == s {
				delete(hlsByCid, s.c.id)
			}
		}
	}
}

func init() {
	go func() {
		for range time.Tick(30 * time.Second) {
			hlsDropKilled()
		}
	}()
}

var errKilled = errors.New("connection closed by admin")
