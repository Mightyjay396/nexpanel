package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/aes"
	"crypto/cipher"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"log"
	"math"
	"net/http"
	"net/url"
	"slices"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

const ringSize = 16 << 20

// viewers are woken every 64 KB or 25 ms, not on every source read (thousands of viewers on one channel)
const (
	wakeBytes = 64 << 10
	wakeEvery = 25 * time.Millisecond
)

// rings are reused from channel to channel (zapping starts and stops on-demand channels all the time)
var ringPool = sync.Pool{New: func() any { b := make([]byte, ringSize); return &b }}

// Hub: one upstream per live stream, shared by every viewer (TS ring + HLS segments)
// created channel: the item playing now (like XUI: 5/30 - Movie, next in 12 min)
type nowPlaying struct {
	index, total int
	title        string
	start        time.Time
	dur          float64
	measured     bool // dur = length really played on the previous loop
}

type Hub struct {
	id         int64
	now        *nowPlaying // under mu
	mu         sync.Mutex  // cfg, source state, counters
	cfg        Content
	rmu        sync.RWMutex // ring: viewers copy in parallel, the source writes alone
	buf        []byte
	w          int64 // total bytes written
	notify     chan struct{}
	unread     int64
	woke       time.Time
	pend       atomic.Bool
	stopped    bool
	seg        *Segmenter
	cancel     context.CancelFunc
	done       chan struct{}
	pinned     atomic.Bool
	viewers    atomic.Int32
	relays     atomic.Int32
	bh         atomic.Pointer[health]     // DASH buffer health (health.go), kept across reconnects
	standby    atomic.Bool                // memory manager (memmgr.go): nobody reads it, small ring and read-ahead
	readAt     atomic.Int64               // last time a ring reader came or went (unix)
	capMs      atomic.Int64               // read-ahead cap set by the memory manager (0: none)
	lat        atomic.Pointer[latProfile] // the DASH pull's delay / prebuffer / read-ahead (latency.go)
	peerRelays atomic.Int32               // the new engine relaying this channel from here (draining engine)
	peerDone   bool                       // the previous engine let this channel go (new engine)
	restartMu  sync.Mutex                 // one restart at a time (a double tap)
	relayStop  context.CancelFunc         // stops the relay from the previous engine (new engine: it plays the source itself now)
	ownSrc     atomic.Bool                // the data comes from this engine's own source (not relayed from the previous engine)
	inheritUp  time.Time                  // the channel was online on the previous engine since then (uptime kept, no "online" event)
	moveGo     chan struct{}              // draining engine: closed when this channel's TS viewers can move to the new engine
	moveOnce   sync.Once
	movable    atomic.Int32 // TS viewers here that can move with their socket
	arc        atomic.Pointer[archiver]
	dash       atomic.Pointer[dashSession]
	dout       *dashOut              // DASH TS output kept across reconnects (pull goroutine only)
	fastAt     time.Time             // last reconnect made at once without counting an attempt (loop goroutine only)
	dinits     map[string]*initEntry // DASH inits kept across reconnects to the same source (pull goroutine only)
	dinitSrc   string
	dsegs      map[string]*segEntry // and the media segments downloaded fine, with when that connection ended
	dsegAt     time.Time
	mpdMiss    string                    // the proxy the last DASH reconnect did not get its manifest by (backup.go; pull goroutine only)
	abrLast    abrCarry                  // adaptive quality where the last connection was (pull goroutine only)
	habr       atomic.Pointer[hlsABR]    // adaptive quality of the HLS source playing (hlsabr.go)
	qrel       atomic.Pointer[qualRelay] // every quality of the HLS source relayed to the apps (qualrelay.go)
	dashPos    atomic.Int64              // DASH: source time (90 kHz) the TS output reached; HLS lists up to there
	margin     marginWatch               // DASH: the margin to live as the last piece left (dashtl.go watchMargin)
	numMu      sync.Mutex
	hlsNums    map[string]*hlsNum // DASH HLS renditions: sequence / discontinuity numbers
	hlsTD      int64              // DASH HLS: the target duration (s) of every rendition, only going up
	dashHeld   []span             // DASH source time held as a frozen picture (refused ad breaks): not listed in HLS
	tracks     atomic.Value
	lastUse    atomic.Int64
	lastData   atomic.Int64
	inAt       atomic.Int64             // unix ms: when media bytes last came from the source (backup.go)
	hlsAt      hlsResume                // where the last HLS pull stopped (the pull's goroutine only)
	dueAt      atomic.Int64             // unix ms: when the next media is due (HLS: a segment after the last one; backup.go)
	hlsTarget  atomic.Int64             // an HLS source's segment duration (s): its data comes a segment at a time
	pace       atomic.Pointer[hlsPacer] // an HLS source read at native speed (hlspace.go)
	playsUntil atomic.Int64             // unix ms: a DASH output goes out a prebuffer ahead, the viewers have picture until then
	bytesIn    atomic.Int64
	started    time.Time
	srcIdx     int
	backupAt   time.Time // since when it plays a backup source (zero on source 1), for the Live streams badge
	tries      int
	lastErr    string
	refused    refusal                // the source refuses the channel (401 / 403) since when, for the scripts that renew its address
	lastHard   bool                   // the last failure was a clear refusal (401, 403, 404, 410, refused, unknown domain)
	lastKind   string                 // refused | gone | unreachable | no_key (see failKind), "" for other failures
	failFrom   time.Time              // first failure since the channel last played
	via        atomic.Pointer[string] // proxy of the source being pulled ("" = direct; outage.go)
	reconns    atomic.Int64           // attempts on the sources that ended in a failure (outage.go)
	kids       map[[16]byte]string    // ClearKey KIDs met in the content -> track ("video", "audio fra")
	fails      atomic.Int64           // failed attempts, for viewers waiting on a fresh one
	failAt     atomic.Int64           // unix ms of the last failed attempt
	kick       chan struct{}          // a viewer arrived on a dead channel: try again now
	bps        float64
	speed      float64 // speedMeter (meter), under mu
	// CPU of the channel (XC VM shows its ffmpeg's): time spent reading the source (DASH: decrypt + remux) and making
	// what viewers get (TS ring, HLS segments, logo), as % of one core over the last 5 s (meter), under mu
	cpuIn, cpuOut   atomic.Int64
	cpuInP, cpuOutP float64
	upSince         time.Time
	prober          *tsProber
	kind            atomic.Value // ts | hls | dash | audio | playlist
	recMu           sync.Mutex
	recs            []*recorder
	logo            atomic.Pointer[logoPipe] // logo on the picture (logo.go)
	tsErr           tsErrs                   // what the MPEG-TS source got wrong (tsread.go, Live streams)
	tsRecent        atomic.Int64             // tsErr over the last 5 minutes (meter)
	rawIn           atomic.Bool              // relayed copy (server tree, previous engine): already carries the logo
}

func (h *Hub) srcKind() string {
	if k, ok := h.kind.Load().(string); ok {
		return k
	}
	return ""
}

var (
	hubsMu   sync.RWMutex
	hubs     = map[int64]*Hub{}
	wakeOnce sync.Once
)

func findHub(id int64) *Hub {
	hubsMu.RLock()
	defer hubsMu.RUnlock()
	return hubs[id]
}

// wakeLoop wakes the viewers of a channel whose last data came in under the 64 KB batch
func wakeLoop() {
	for range time.Tick(wakeEvery) {
		hubsMu.RLock()
		for _, h := range hubs {
			if h.pend.Load() {
				h.flushWake()
			}
		}
		hubsMu.RUnlock()
	}
}

func (h *Hub) flushWake() {
	h.rmu.Lock()
	if h.pend.Swap(false) && !h.stopped {
		h.wakeLocked()
	}
	h.rmu.Unlock()
}

func (h *Hub) wakeLocked() {
	close(h.notify)
	h.notify = make(chan struct{})
	h.unread, h.woke = 0, time.Now()
}

func getHub(id int64, c Content) *Hub { return hubFor(id, c, false) }

// hubFor: direct = play the source here at once, never through the previous engine (new engine, see handlePeerReady)
func hubFor(id int64, c Content, direct bool) *Hub {
	hubsMu.Lock()
	defer hubsMu.Unlock()
	if h, ok := hubs[id]; ok {
		return h
	}
	wakeOnce.Do(func() { go wakeLoop() })
	h := &Hub{id: id, cfg: c, buf: getRing(ringSize), notify: make(chan struct{}), started: time.Now(), kick: make(chan struct{}, 1),
		peerDone: direct, moveGo: make(chan struct{})}
	h.seg = newSegmenter()
	h.prober = newProber()
	if v, ok := peerSeqs.Load(id); ok {
		ps := v.(peerSeq)
		seg := time.Duration(max(1, cfg().HLSSegment)) * time.Second
		h.seg.seed(ps.next+3+int64(time.Since(ps.at)/seg), ps.disc+1)
		if !ps.up.IsZero() && time.Since(ps.at) < time.Minute {
			h.inheritUp = ps.up
		}
	}
	h.seg.onSeg = func(sb *segBuf, t time.Time) {
		h.archiveSeg(sb, t)
		h.recSeg(sb.b, t)
	}
	h.setArchive(c.ArchiveDays)
	h.setOverlay(c.Overlay)
	h.lastUse.Store(time.Now().Unix())
	hubs[id] = h
	h.run()
	return h
}

func stopHub(id int64, kick bool) {
	hubsMu.Lock()
	h, ok := hubs[id]
	delete(hubs, id)
	hubsMu.Unlock()
	if ok {
		h.stop()
		if h.done == nil {
			dropClients(id)
		} else {
			go func() { <-h.done; dropClients(id) }()
		}
	}
}

func (h *Hub) run() {
	ctx, cancel := context.WithCancel(context.Background())
	h.cancel = cancel
	h.done = make(chan struct{})
	go h.loop(ctx, h.done)
}

func (h *Hub) stop() {
	h.rmu.Lock()
	h.stopped = true
	close(h.notify)
	h.notify = make(chan struct{})
	ring := h.buf
	h.buf = nil
	h.rmu.Unlock()
	putRing(ring)
	if h.standby.Swap(false) {
		memStandby.Add(-1)
	}
	h.cancel()
	h.stopArchive()
	if p := h.logo.Swap(nil); p != nil {
		go p.close()
	}
	h.seg.release()
}

// markUp (h.mu held): the channel plays; it keeps the uptime it had on the previous engine (update), true then
func (h *Hub) markUp() bool {
	if !h.inheritUp.IsZero() {
		h.upSince, h.inheritUp = h.inheritUp, time.Time{}
		return true
	}
	h.upSince = time.Now()
	return false
}

func (h *Hub) openMove() {
	if h.moveGo != nil {
		h.moveOnce.Do(func() { close(h.moveGo) })
	}
}

// restart: the channel asks its sources again from the first one, its attempts and failures forgotten, its viewers
// kept (like Stop then Start, without cutting them); own (the admin's Restart): no longer relayed from the previous
// engine after an update, that engine lets the channel go
func (h *Hub) restart() { h.restartWith(false, false) }

func (h *Hub) restartAs(own bool) { h.restartWith(own, false) }

// restartFresh (scheduled restart): the channel starts over like a new one, new connections and cookies to the source
// and its init segments asked again (DASH / ClearKey included); its viewers stay on it
func (h *Hub) restartFresh() { h.restartWith(false, true) }

func (h *Hub) restartWith(own, fresh bool) {
	h.restartMu.Lock()
	defer h.restartMu.Unlock()
	h.cancel()
	<-h.done
	h.rmu.RLock()
	gone := h.stopped
	h.rmu.RUnlock()
	if gone { // stopped meanwhile: not started again
		return
	}
	if fresh {
		dropClients(h.id)
		h.dinits, h.dinitSrc, h.abrLast, h.dsegs = nil, "", abrCarry{}, nil
	}
	h.mu.Lock()
	h.tries, h.srcIdx, h.lastErr, h.lastKind, h.failFrom = 0, 0, "", "", time.Time{}
	if own {
		h.peerDone = true
	}
	h.mu.Unlock()
	h.run()
}

// setCfg returns true when the upstream must be restarted
func (h *Hub) setCfg(c Content) bool {
	h.setArchive(c.ArchiveDays)
	h.setOverlay(c.Overlay)
	h.mu.Lock()
	defer h.mu.Unlock()
	changed := cfgDiffers(c, h.cfg)
	only := c
	only.Tracks.Video, only.Tracks.Adaptive, only.Tracks.RsAll, only.Tracks.AppAll = h.cfg.Tracks.Video, h.cfg.Tracks.Adaptive, h.cfg.Tracks.RsAll, h.cfg.Tracks.AppAll
	live := changed && !cfgDiffers(only, h.cfg) // only the video quality / adaptive quality / restreamer or app qualities changed
	old := h.cfg.Tracks
	h.cfg = c
	if !live {
		return changed
	}
	if c.Tracks.Adaptive != old.Adaptive {
		streamEvent(h.id, "info", "adaptive quality "+map[bool]string{true: "on", false: "off"}[c.Tracks.Adaptive])
	}
	if c.Tracks.RsAll != old.RsAll {
		streamEvent(h.id, "info", "every quality for restreamers "+map[bool]string{true: "on", false: "off"}[c.Tracks.RsAll])
	}
	if c.Tracks.AppAll != old.AppAll {
		streamEvent(h.id, "info", "every quality for apps "+map[bool]string{true: "on", false: "off"}[c.Tracks.AppAll])
		// an HLS source: its master is asked again with every quality, to relay them to the apps
		if c.Tracks.AppAll && h.dash.Load() == nil && h.qrel.Load() == nil {
			return true
		}
	}
	if c.Tracks.Video == old.Video {
		return false
	}
	if ds := h.dash.Load(); ds != nil {
		ds.setVideo(c.Tracks.Video, h.dashPos.Load())
		log.Printf("stream %d: video quality %q -> %q without a restart", h.id, old.Video, c.Tracks.Video)
		streamEvent(h.id, "info", fmt.Sprintf("video quality changed to %s without a restart", firstNonEmpty(c.Tracks.Video, "best")))
		return false
	}
	return true
}

func (h *Hub) write(p []byte) {
	n := int64(len(p))
	h.rmu.Lock()
	if h.stopped {
		h.rmu.Unlock()
		return
	}
	size := int64(len(h.buf)) // per channel (memmgr.go: standby, bitrate)
	if n > size {
		p = p[n-size:]
		n = size
	}
	off := h.w % size
	c := copy(h.buf[off:], p)
	if int64(c) < n {
		copy(h.buf, p[c:])
	}
	h.w += n
	h.unread += n
	if h.unread >= wakeBytes || time.Since(h.woke) >= wakeEvery {
		h.pend.Store(false)
		h.wakeLocked()
	} else {
		h.pend.Store(true)
	}
	h.rmu.Unlock()
	h.bytesIn.Add(n)
	h.lastData.Store(time.Now().Unix())
}

// read copies data at absolute offset off; returns bytes, new offset and a channel to wait on when empty
func (h *Hub) read(off int64, p []byte) (int, int64, <-chan struct{}, bool) {
	h.rmu.RLock()
	defer h.rmu.RUnlock()
	if h.stopped {
		return 0, off, nil, true
	}
	size := int64(len(h.buf))
	if off < h.w-size+188*1000 { // reader too slow: jump near live edge on a packet boundary
		off = h.seg.lastKeyOff()
		if off < h.w-size+188*1000 {
			off = h.w - (h.w % 188) - 188*2000
		}
	}
	avail := h.w - off
	if avail <= 0 {
		return 0, off, h.notify, false
	}
	if int64(len(p)) > avail {
		p = p[:avail]
	}
	start := off % size
	n := copy(p, h.buf[start:])
	if n < len(p) {
		n += copy(p[n:], h.buf)
	}
	return n, off + int64(n), nil, false
}

// startOffset: where a new viewer starts, p seconds of prebuffer before the live edge (at a keyframe)
func (h *Hub) startOffset(p int) int64 {
	h.rmu.RLock()
	defer h.rmu.RUnlock()
	size := int64(len(h.buf))
	if p > 0 {
		if k := h.seg.keyBefore(p, h.w-size+188*2000); k > 0 {
			return k
		}
	}
	if k := h.seg.lastKeyOff(); k > 0 && k > h.w-size {
		return k
	}
	return h.w - (h.w % 188)
}

// wake returns a channel closed on the next write to the ring
func (h *Hub) wake() <-chan struct{} {
	h.rmu.RLock()
	defer h.rmu.RUnlock()
	return h.notify
}

// failed: every source was tried and nothing plays, so a new viewer is answered at once
func (h *Hub) failed() bool { return h.status() == "down" }

func (h *Hub) status() string {
	// an HLS source sends a segment at a time (up to 10 s apart and more): online between two of them
	// a DASH channel waiting for a late segment, or on a new tunnel: online while its viewers still have what it sent ahead
	now := time.Now()
	if now.Unix()-h.lastData.Load() <= max(10, 2*h.hlsTarget.Load()+2) || now.UnixMilli() <= h.playsUntil.Load()+10000 {
		return "online"
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.lastErr != "" && h.tries >= cfg().ReconnTries*max(1, len(h.cfg.srcList())) {
		return "down"
	}
	return "connecting"
}

func (h *Hub) stats(hls int) map[string]any {
	st := h.status()
	h.mu.Lock()
	defer h.mu.Unlock()
	up := 0.0
	if st == "online" && !h.upSince.IsZero() {
		up = time.Since(h.upSince).Seconds()
	}
	via := "source"
	if h.cfg.Relay != "" && h.srcIdx == 0 {
		via = "parent"
	}
	m := map[string]any{"status": st, "viewers": int(h.viewers.Load()-h.relays.Load()) + hls, "bps": h.bps, "uptime": int(up),
		"source": h.srcIdx + 1, "sources": len(h.cfg.srcList()), "error": redact(h.lastErr), "name": h.cfg.Name, "pinned": h.pinned.Load(),
		"via": via, "relays": int(h.relays.Load()), "recording": h.arc.Load() != nil && !arcPaused.Load(), "tracks": h.tracks.Load(),
		"info": h.prober.get(), "kind": h.srcKind(), "recordings": h.recCount()}
	if h.srcIdx > 0 && !h.backupAt.IsZero() {
		m["backup_s"] = int(time.Since(h.backupAt).Seconds())
	}
	if lp := h.logo.Load(); lp != nil {
		m["logo"] = lp.info()
	}
	mem := map[string]int64{"ring": int64(cap(h.buf)), "hls": h.seg.bytes()}
	if r := h.refused.stat(); r != nil {
		m["refused"] = r
	}
	if a := h.habr.Load(); a != nil {
		if s := a.stats(h.cfg.Tracks.Adaptive); s != nil {
			m["adaptive"] = s
		}
	}
	if q := h.qrel.Load(); q != nil {
		m["app_qualities"] = q.inUse()
		mem["app_relay"] = q.bytes()
	}
	if p := h.pace.Load(); p != nil {
		m["hls_native"] = p.stats()
		mem["hls_native"] = p.bytes.Load()
	}
	if ds := h.dash.Load(); ds != nil {
		m["dash"] = ds.stats()
		if a := ds.abrStats(); a != nil {
			m["adaptive"] = a
		}
		if bhMode() != "off" {
			m["health"] = h.health().stats()
		}
		m["margin_moves_s"] = h.margin.stats()
		mem["dash_cache"], mem["rend"] = ds.cacheBytes.Load(), ds.rendBytes()
	}
	var total int64
	for _, v := range mem {
		total += v
	}
	mem["total"] = total
	r2 := func(v float64) float64 { return math.Round(v*100) / 100 } // a passthrough channel is a few hundredths of a core
	m["cpu"] = map[string]float64{"in": r2(h.cpuInP), "out": r2(h.cpuOutP), "total": r2(h.cpuInP + h.cpuOutP)}
	m["mem"], m["ts_viewers"], m["hls_viewers"] = mem, int(h.viewers.Load()-h.relays.Load()), hls
	m["standby"], m["ahead_cap_s"] = h.standby.Load(), h.capMs.Load()/1000
	if lp := h.lat.Load(); lp != nil {
		m["latency"] = map[string]any{"profile": lp.Name, "delay_s": lp.Delay, "prebuffer_s": lp.Prebuf, "read_ahead_s": lp.Ahead}
	}
	if st != "online" && h.lastErr != "" {
		m["fail_kind"] = h.lastKind
		if !h.failFrom.IsZero() {
			m["failing_since"] = h.failFrom.Unix()
		}
	}
	if d := h.drmLocked(); d != nil {
		m["drm"] = d
	}
	if st == "online" && h.speed > 0 {
		m["speed"] = math.Round(h.speed*100) / 100
	}
	if c := h.tsErr.counts(); c[0]+c[1]+c[2]+c[3] > 0 {
		m["ts_errors"] = map[string]int64{"cc": c[0], "tei": c[1], "damaged": c[2], "resync": c[3], "recent": h.tsRecent.Load()}
	}
	if n := h.now; n != nil && st == "online" {
		m["now"] = map[string]any{"index": n.index, "total": n.total, "title": n.title, "elapsed": int(time.Since(n.start).Seconds()), "duration": int(n.dur)}
	}
	return m
}

// health: the channel's buffer health manager (DASH), made on first use
func (h *Hub) health() *health {
	if x := h.bh.Load(); x != nil {
		return x
	}
	h.bh.CompareAndSwap(nil, newHealth())
	return h.bh.Load()
}

// failKind: why a source clearly failed, shown to the admin (token refused, link gone, address unreachable, missing key)
func failKind(err error) string {
	if err == nil {
		return ""
	}
	if errors.Is(err, errNoKey) {
		return "no_key"
	}
	if errors.Is(err, errEmpty) {
		return "gone"
	}
	switch httpCode(err) {
	case 401, 403:
		return "refused"
	case 404, 410:
		return "gone"
	}
	if hardErr(err) {
		return "unreachable"
	}
	return ""
}

// noteKID remembers a ClearKey KID of the content and its tracks (kept across reconnections, at most 16 KIDs)
func (h *Hub) noteKID(kid [16]byte, track string) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.kids == nil {
		h.kids = map[[16]byte]string{}
	}
	cur, ok := h.kids[kid]
	switch {
	case !ok && len(h.kids) < 16:
		h.kids[kid] = track
	case ok && len(cur) < 120 && !slices.Contains(strings.Split(cur, ", "), track):
		h.kids[kid] = cur + ", " + track // one KID for several tracks
	}
}

// drmLocked: saved keys and, for each KID of the content, whether a key matches (ok, any = key without KID,
// other = the single saved key has another KID, missing); nil for channels without ClearKey. h.mu held.
func (h *Hub) drmLocked() map[string]any {
	ks := parseKeys(h.cfg.DRMKeys)
	n := len(ks.byKid)
	if ks.any != nil {
		n++
	}
	if n == 0 && len(h.kids) == 0 {
		return nil
	}
	list := []map[string]any{}
	missing := 0
	for kid, track := range h.kids {
		st := "ok"
		if _, ok := ks.byKid[kid]; !ok {
			switch {
			case ks.any != nil:
				st = "any"
			case len(ks.byKid) == 1:
				st, missing = "other", missing+1
			default:
				st, missing = "missing", missing+1
			}
		}
		list = append(list, map[string]any{"kid": hex.EncodeToString(kid[:]), "track": track, "key": st})
	}
	sort.Slice(list, func(i, j int) bool { return list[i]["track"].(string) < list[j]["track"].(string) })
	return map[string]any{"keys": n, "kids": list, "missing": missing}
}

func (h *Hub) loop(ctx context.Context, done chan struct{}) {
	defer close(done)
	go h.meter(ctx)
	go h.outageWatch(ctx)
	wasOnline := false
	var quick time.Duration // this attempt is a reconnect: it has that long to bring media (backup.go)
	quickN := 0             // a DASH channel without backup: its reconnects in a row that brought nothing
	for ctx.Err() == nil {
		if h.peerFirst() {
			if peerRelease(h.id) {
				rctx, stop := context.WithCancel(ctx)
				h.mu.Lock()
				h.relayStop = stop
				h.mu.Unlock()
				h.rawIn.Store(true)
				h.pullPeer(rctx)
				h.rawIn.Store(false)
				stop()
				if ctx.Err() != nil {
					return
				}
				sleepCtx(ctx, 200*time.Millisecond)
				continue
			}
			h.mu.Lock()
			h.peerDone = true
			h.mu.Unlock()
			sleepCtx(ctx, 500*time.Millisecond) // the provider sees the previous connection closed first
		}
		var upAt time.Time
		h.mu.Lock()
		c := h.cfg
		list := c.srcList()
		if h.srcIdx >= len(list) {
			h.srcIdx = 0
		}
		idx := h.srcIdx
		if idx == 0 {
			h.backupAt = time.Time{}
		} else if h.backupAt.IsZero() {
			h.backupAt = time.Now()
		}
		h.mu.Unlock()
		if len(list) == 0 {
			h.fail("no source configured")
			sleepCtx(ctx, 10*time.Second)
			continue
		}
		src := list[idx]
		sc := c.srcCfg(src)
		via := sc.Proxy
		h.via.Store(&via)
		h.rawIn.Store(c.Relay != "" && src == c.Relay)
		h.seg.reset()
		pctx, cut := context.WithCancelCause(ctx)
		pcancel := func() { cut(nil) }
		var why atomic.Pointer[string] // stallWatch ended it: why
		go h.stallWatch(pctx, cut, quick, len(list) == 1, &why)
		wasQuick := quick > 0
		quick = 0
		var back atomic.Bool
		if idx > 0 && (cfg().PriorityBackup || c.Relay != "") {
			go h.probePrimary(pctx, c, pcancel, &back)
		}
		if c.Relay != "" && src == c.Relay {
			bc := sc
			go h.relayBeacon(pctx, src, &bc)
		}
		err := h.pull(pctx, src, &sc, func() {
			upAt = time.Now()
			h.ownSrc.Store(true)
			h.mu.Lock()
			if len(list) == 1 {
				h.tries = 0 // no backup to go to: a source that plays again starts afresh
			}
			h.lastErr = ""
			kept := h.markUp()
			h.lastKind, h.failFrom = "", time.Time{}
			h.mu.Unlock()
			if !wasOnline {
				wasOnline = true
				if !kept {
					streamEvent(h.id, "info", fmt.Sprintf("online (%s)", c.srcName(idx)))
				}
			}
		})
		pcancel()
		if ctx.Err() != nil {
			return
		}
		wasOnline = false
		if back.Load() {
			h.mu.Lock()
			h.srcIdx, h.tries = 0, 0
			h.mu.Unlock()
			streamEvent(h.id, "info", fmt.Sprintf("%s is back, switching to it", c.srcName(0)))
			continue
		}
		msg := "source ended"
		if err != nil {
			msg = err.Error()
		}
		hard := err != nil && hardErr(err)
		if w := why.Load(); w != nil {
			msg, hard = *w, false
		}
		h.reconns.Add(1)
		h.mu.Lock()
		h.lastHard, h.lastKind = hard, failKind(err)
		if h.failFrom.IsZero() {
			h.failFrom = time.Now()
		}
		h.mu.Unlock()
		h.fail(fmt.Sprintf("%s: %s", c.srcName(idx), msg))
		if !upAt.IsZero() && time.Since(upAt) >= time.Minute {
			h.mu.Lock()
			h.tries = 0 // it played a while: its attempts start afresh
			h.mu.Unlock()
		}
		if len(list) > 1 {
			// backup sources (backup.go): a source that played and stalled or dropped is asked again at once, the viewers
			// keep their connection; not once it refused, fell again within a minute, or is that reconnect (nothing
			// within reconnectWait): those give way to the next source at once
			if !wasQuick && !upAt.IsZero() && !hard && cfg().fastReconnect() && time.Since(h.fastAt) > time.Minute {
				h.fastAt = time.Now()
				quick = reconnectWait
				streamEvent(h.id, "warning", fmt.Sprintf("%s: %s (played %s), reconnecting", c.srcName(idx), msg, time.Since(upAt).Round(time.Second)))
				continue
			}
		} else if h.kind.Load() == "dash" && !hard && cfg().fastReconnect() && (wasQuick || !upAt.IsZero()) && time.Since(time.UnixMilli(h.inAt.Load())) < dashQuickFor {
			// a DASH channel without backup that stalled or dropped: asked again at once, then every 0.5 s while nothing
			// comes, each attempt with 3 to 5 s to bring media (not a minute waiting on a segment), for dashQuickFor
			// since the source last gave something: a source back is playing again within seconds
			if wasQuick {
				quickN++
				sleepCtx(ctx, 500*time.Millisecond)
			} else {
				quickN = 0
				streamEvent(h.id, "warning", fmt.Sprintf("%s: %s, reconnecting", c.srcName(idx), msg))
			}
			quick = min(reconnectWait+time.Duration(quickN)*time.Second, 5*time.Second)
			if quickN%10 == 9 {
				quick = 10 * time.Second // now and then a longer one: a source slow to answer still gets in
			}
			continue
		} else if !upAt.IsZero() && time.Since(upAt) > 5*time.Second && cfg().fastReconnect() {
			// it played for a while and dropped (provider closes, network blip): reconnect at once, viewers keep their connection
			h.fastAt = time.Now()
			streamEvent(h.id, "warning", fmt.Sprintf("%s dropped after %s (%s), reconnecting", c.srcName(idx), time.Since(upAt).Round(time.Second), msg))
			sleepCtx(ctx, 200*time.Millisecond)
			continue
		}
		s := cfg()
		rt := max(1, s.ReconnTries)
		if len(list) > 1 {
			rt = 1 // backup sources: a failed source gives way at once (it was asked again above when it had played)
		}
		h.mu.Lock()
		h.tries++
		if hard {
			// a clear refusal counts as every attempt on this source: next source at once, "down" once all refused
			h.tries = (h.tries + rt - 1) / rt * rt
		}
		firstRound := h.tries <= rt*len(list)
		switch {
		case h.tries%rt == 0 && len(list) > 1:
			h.srcIdx = (idx + 1) % len(list)
			if hard && firstRound {
				streamEvent(h.id, "warning", fmt.Sprintf("switching to %s (%s answered %s)", c.srcName(h.srcIdx), c.srcName(idx), msg))
			} else if !hard && firstRound {
				streamEvent(h.id, "warning", fmt.Sprintf("switching to %s (%s: %s)", c.srcName(h.srcIdx), c.srcName(idx), msg))
			}
		case h.tries == 1 || hard && h.tries == rt:
			streamEvent(h.id, "error", fmt.Sprintf("%s failed: %s", c.srcName(idx), msg))
		}
		if h.tries == rt*len(list) {
			// once, not at every new round (a dead channel logged its switches every 10 s: 30 000 alerts a day)
			streamEvent(h.id, "error", fmt.Sprintf("every source failed (last: %s): trying again less and less often, a viewer arriving tries at once", msg))
		}
		delay := time.Duration(s.ReconnDelay) * time.Second
		switch {
		case firstRound:
		case s.DownRetry > 0:
			delay = time.Duration(s.DownRetry) * time.Second // every source failed: the admin's pace for a down channel
		case h.kind.Load() == "dash":
			delay = retryAfter(h.tries - rt*len(list)) // go2rtc's pace; a viewer arriving still makes a new attempt at once
		default:
			// every source failed: asked again less and less often (up to 2 min) instead of every few seconds for
			// ever, like the open source restreamers; a viewer arriving still makes a new attempt at once
			delay = min(2*time.Minute, max(delay, time.Second)<<min(h.tries/(rt*len(list)), 7))
		}
		if s.DownRetry <= 0 && time.Since(time.UnixMilli(h.inAt.Load())) < dashQuickFor {
			delay = min(delay, retryMax) // it played a moment ago: like XC VM, never more than 8 s between attempts
		}
		switch {
		case h.tries < rt*len(list) && (hard || len(list) > 1):
			delay = 0 // a backup source has not been tried yet
		case h.tries <= 2 && time.Now().Unix()-h.lastData.Load() < 20 && s.fastReconnect():
			// the channel was playing a moment ago (viewers are waiting on it): ask again within 0.5 s / 1 s
			delay = min(delay, time.Duration(500<<(h.tries-1))*time.Millisecond)
		}
		h.mu.Unlock()
		h.nap(ctx, delay)
	}
}

// retryAfter: go2rtc's pace for a source that keeps failing, by attempt after the first round: 1 s five times, 5 s
// five times, 10 s ten times, then every minute
func retryAfter(n int) time.Duration {
	switch {
	case n < 5:
		return time.Second
	case n < 10:
		return 5 * time.Second
	case n < 20:
		return 10 * time.Second
	}
	return time.Minute
}

// nap waits before the next attempt; a viewer arriving on the dead channel cuts it short. A DASH channel keeps its
// viewers on its last picture meanwhile (bridge)
func (h *Hub) nap(ctx context.Context, d time.Duration) {
	if d <= 0 {
		return
	}
	defer h.bridge(ctx)()
	t := time.NewTimer(d)
	defer t.Stop()
	select {
	case <-ctx.Done():
	case <-t.C:
	case <-h.kick:
	}
}

// recheck: the channel is dead, a viewer arrives: one fresh attempt at once (at most one per second), true when it plays again
func (h *Hub) recheck(ctx context.Context) bool {
	if time.Now().UnixMilli()-h.failAt.Load() < 1000 {
		return !h.failed()
	}
	n := h.fails.Load()
	select {
	case h.kick <- struct{}{}:
	default:
	}
	t := time.NewTimer(3 * time.Second)
	defer t.Stop()
	for h.failed() && h.fails.Load() == n {
		select {
		case <-ctx.Done():
			return false
		case <-t.C:
			return false
		case <-h.wake():
		case <-time.After(100 * time.Millisecond):
		}
	}
	return !h.failed()
}

// playable: data flows again and a new viewer would get a clean picture at once
func (h *Hub) playable() bool {
	if time.Now().Unix()-h.lastData.Load() > 2 {
		return false
	}
	h.mu.Lock()
	up := h.upSince
	h.mu.Unlock()
	return h.seg.lastKeyOff() > 0 || time.Since(up) > 3*time.Second
}

// hardDown: dead because the sources clearly refuse (not a timeout)
func (h *Hub) hardDown() bool {
	if !h.failed() {
		return false
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.lastHard
}

// probePrimary checks source 1 every minute while a backup source is playing. With "stay on the backup while viewers
// watch" (on by default), a source 1 that works again is used only once nobody watches (no switch under the viewers)
func (h *Hub) probePrimary(ctx context.Context, c Content, cancel context.CancelFunc, back *atomic.Bool) {
	every := time.Duration(max(10, cfg().PrimaryCheck)) * time.Second
	t := time.NewTicker(min(every, 5*time.Second))
	defer t.Stop()
	next, told := time.Now().Add(every), false
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
		stay := c.Relay == "" && cfg().backupStay()
		if told {
			if stay && h.watched() {
				continue // source 1 known back: waiting for the last viewer, without asking the provider
			}
		} else if time.Now().Before(next) {
			continue
		}
		next = time.Now().Add(every)
		first := c.srcList()[0]
		fc := c.srcCfg(first)
		if !sourceAlive(ctx, first, &fc) {
			told = false
			continue
		}
		if stay && h.watched() {
			if !told {
				told = true
				streamEvent(h.id, "info", fmt.Sprintf("%s works again, staying on the backup while viewers watch", c.srcName(0)))
			}
			continue
		}
		back.Store(true)
		cancel()
		return
	}
}

// watched: someone plays the channel here (MPEG-TS, HLS), or on a server relaying it (relay.go: what it tells)
func (h *Hub) watched() bool {
	return h.viewers.Load()-h.relays.Load() > 0 || hlsWatching(h.id) || h.relayWatched()
}

func sourceAlive(ctx context.Context, src string, c *Content) bool {
	rctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	req, err := newUpstreamReq("GET", src, c)
	if err != nil {
		return false
	}
	resp, err := chanClient(c.Proxy, c.ID).Do(req.WithContext(rctx))
	if err != nil {
		return false
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 || npStatus(resp) != nil {
		return false
	}
	b, _ := io.ReadAll(io.LimitReader(resp.Body, 256<<10))
	if _, i := tsStep(b); i >= 0 {
		return true
	}
	t := string(b)
	return strings.Contains(t, "#EXTINF") || strings.Contains(t, "#EXT-X-STREAM-INF")
}

func (h *Hub) isDASHSource() bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	l := h.cfg.srcList()
	return h.srcIdx < len(l) && isDASH(l[h.srcIdx])
}

func (h *Hub) fail(msg string) {
	h.mu.Lock()
	h.lastErr = msg
	h.mu.Unlock()
	h.failAt.Store(time.Now().UnixMilli())
	h.fails.Add(1)
}

func (h *Hub) meter(ctx context.Context) {
	t := time.NewTicker(5 * time.Second)
	defer t.Stop()
	var sp speedMeter
	var rm rateMeter
	var lastIn, lastOut int64
	last := time.Now()
	var errHist [61][4]int64 // tsErr counts every 5 s over the last 5 minutes
	errN, warnAt := 0, time.Time{}
	for {
		select {
		case <-ctx.Done():
			return
		case now := <-t.C:
			cur, pts := h.bytesIn.Load(), h.seg.lastPTS()
			online := h.status() == "online"
			h.mu.Lock()
			h.bps = rm.tick(now, cur, pts)
			h.speed = sp.tick(now, pts, online, h.upSince)
			in, out := h.cpuIn.Load(), h.cpuOut.Load()
			if ds := h.dash.Load(); ds != nil {
				in += ds.cpu.Load()
			}
			if wall := float64(now.Sub(last)); wall > 0 {
				h.cpuInP, h.cpuOutP = max(0, float64(in-lastIn))/wall*100, max(0, float64(out-lastOut))/wall*100
			}
			lastIn, lastOut, last = in, out, now
			h.mu.Unlock()
			c := h.tsErr.counts()
			errHist[errN%61] = c
			errN++
			old, min1 := [4]int64{}, [4]int64{} // the first 5 minutes / minute: since the channel started
			if errN > 61 {
				old = errHist[errN%61]
			}
			if errN > 13 {
				min1 = errHist[(errN-13)%61]
			}
			var d5, d1 [4]int64
			for i := range c {
				d5[i], d1[i] = c[i]-old[i], c[i]-min1[i]
			}
			h.tsRecent.Store(d5[0] + d5[1] + d5[2] + d5[3])
			if d1[0]+d1[1]+d1[2]+d1[3] >= 20 && now.Sub(warnAt) > 30*time.Minute {
				warnAt = now
				streamEvent(h.id, "warning", "the source sends damaged MPEG-TS: "+tsErrText(d1)+" in the last minute (picture or sound artefacts possible)")
			}
		}
	}
}

// tsErrText: "12 lost packets, 1 realignment" (tsErrs counts: cc, tei, damaged, resync)
func tsErrText(c [4]int64) string {
	var parts []string
	for i, w := range []string{"lost packet", "packet marked damaged by the source", "bad packet dropped", "realignment"} {
		if c[i] > 0 {
			if c[i] > 1 {
				w = strings.Replace(w, "packet", "packets", 1)
				if i == 3 {
					w = "realignments"
				}
			}
			parts = append(parts, fmt.Sprintf("%d %s", c[i], w))
		}
	}
	return strings.Join(parts, ", ")
}

// rateMeter: the bitrate over the media time received (bytes / seconds of picture), so a source sending its 6-10 s
// HLS segments at once shows its bitrate and not 0 between two segments (then twice it); wall time without timestamps
type rateMeter struct {
	at         time.Time
	bytes, pts int64
	bps        float64
}

// rateIdle: nothing received that long: 0
const rateIdle = 20 * time.Second

func (m *rateMeter) tick(now time.Time, bytes, pts int64) float64 {
	if m.at.IsZero() {
		*m = rateMeter{at: now, bytes: bytes, pts: pts}
		return 0
	}
	db, dt := bytes-m.bytes, now.Sub(m.at)
	dm := time.Duration(-1)
	if pts >= 0 && m.pts >= 0 {
		dm = time.Duration((pts-m.pts)&(1<<33-1)) * time.Second / 90000
	}
	switch {
	case db <= 0 && dt < rateIdle, db > 0 && dm >= 0 && dm < time.Second && dt < rateIdle:
		return m.bps // between two segments, or bytes whose picture time is still to come: measured with the next ones
	case db <= 0:
		m.bps = 0
	case dm >= time.Second && dm <= 6*dt+time.Second:
		m.bps = float64(db) * 8 / dm.Seconds()
	default: // no timestamps, or a jump (another source's clock)
		m.bps = float64(db) * 8 / dt.Seconds()
	}
	m.at, m.bytes, m.pts = now, bytes, pts
	return m.bps
}

// speedMeter: the speed XC VM shows (ffmpeg's): media time sent since the source connected / real time since then;
// 1.00x = real time, below = the source does not keep up, above = it sends faster than real time. Measured from
// speedSkip after the connection (the HLS segments or the buffer a source sends at once at the start would show a
// catch-up for a long time), kept through a pause of the data (one HLS segment late), shown from 10 s of measure.
// A timestamp jump (new source clock, a created channel's next file: backwards, or more than 30x real time) is left
// out of both
type speedMeter struct {
	since       time.Time // the connection measured (Hub.upSince)
	at          time.Time
	pts         int64
	media, wall time.Duration
}

const speedSkip = 10 * time.Second

func (m *speedMeter) tick(now time.Time, pts int64, online bool, since time.Time) float64 {
	if pts < 0 || since != m.since || m.at.IsZero() || now.Sub(since) < speedSkip {
		*m = speedMeter{since: since, at: now, pts: pts}
		return 0
	}
	dt := now.Sub(m.at)
	if dm := time.Duration((pts-m.pts)&(1<<33-1)) * time.Second / 90000; dm <= 30*dt+time.Second {
		m.media, m.wall = m.media+dm, m.wall+dt
	}
	m.at, m.pts = now, pts
	if !online || m.wall < 10*time.Second {
		return 0
	}
	return m.media.Seconds() / m.wall.Seconds()
}

func sleepCtx(ctx context.Context, d time.Duration) {
	select {
	case <-ctx.Done():
	case <-time.After(d):
	}
}

// pull reads one source until it fails; onData is called once when data flows
func (h *Hub) pull(ctx context.Context, src string, c *Content, onData func()) error {
	if src == playlistSrc {
		h.kind.Store("playlist")
		return h.pullPlaylist(ctx, c, onData)
	}
	if isDASH(src) {
		h.kind.Store("dash")
		return h.pullDASH(ctx, src, "", c, onData)
	}
	if strings.Contains(strings.ToLower(src), ".m3u8") {
		h.kind.Store("hls")
		return h.pullHLS(ctx, src, "", c, onData)
	}
	rctx, cancel := context.WithCancel(ctx)
	defer cancel()
	req, err := newUpstreamReq("GET", src, c)
	if err != nil {
		return err
	}
	resp, err := chanClient(c.Proxy, c.ID).Do(req.WithContext(rctx))
	if err != nil {
		if strings.Contains(err.Error(), "malformed HTTP") {
			// old Shoutcast servers answer "ICY 200 OK"
			h.kind.Store("audio")
			return h.pullICY(rctx, cancel, src, c, onData)
		}
		return shortErr(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		e := newStatusErr(resp)
		h.refused.note(e)
		return e
	}
	if err := npStatus(resp); err != nil {
		return err
	}
	// the parent server's source sends a segment at a time: this channel is online between two of them, as there
	if s, _ := strconv.ParseInt(resp.Header.Get(relaySegHdr), 10, 64); s > 0 && h.rawIn.Load() {
		h.hlsTarget.Store(min(s, 60))
		defer h.hlsTarget.Store(0)
	}
	br := bufio.NewReaderSize(resp.Body, 64<<10)
	if peek, _ := br.Peek(7); string(peek) == "#EXTM3U" {
		h.kind.Store("hls")
		// like DASH below: the playlist is read where the script redirected, the script again once refused
		return h.pullHLS(ctx, src, resp.Request.URL.String(), c, onData)
	}
	if peek, _ := br.Peek(512); strings.Contains(string(peek), "<MPD") {
		h.kind.Store("dash")
		// the source stays the script (meg.php?id_stream=57): the manifest is asked where it redirected while that
		// works, then the script again for a fresh address (its token expires); not the redirected address for ever
		return h.pullDASH(ctx, src, resp.Request.URL.String(), c, onData)
	}
	if peek, _ := br.Peek(8 * 204); tsFound(peek) {
		// MPEG-TS whatever its packet size (a 192-byte M2TS packet starts with its timestamp, not its sync byte)
	} else if codec := audioCodec(resp.Header.Get("Content-Type"), br); codec != "" {
		h.kind.Store("audio")
		return h.pullAudio(rctx, cancel, br, codec, onData)
	}
	h.refused.clear()
	h.kind.Store("ts")
	return h.copyTS(rctx, cancel, br, onData)
}

// copyTS: the source's packets (tsReader: 188, 192 M2TS or 204 bytes, every sync byte checked) to ring + segmenter,
// cancels on stall
func (h *Hub) copyTS(ctx context.Context, cancel context.CancelFunc, r io.Reader, onData func()) error {
	stall := time.Duration(cfg().StallTimeout) * time.Second
	timer := time.AfterFunc(stall, cancel)
	defer timer.Stop()
	buf := make([]byte, 188*512)
	tr := newTSReader(&h.tsErr)
	first := true
	emit := func(p []byte) {
		if h.rawIn.Load() {
			p = dropNull(p) // the parent's keepalive: it already reset the stall timer
		}
		if len(p) > 0 {
			h.feed(p)
			if first {
				first = false
				onData()
			}
		}
	}
	for {
		n, err := r.Read(buf)
		if n > 0 {
			timer.Reset(stall)
			h.inAt.Store(time.Now().UnixMilli()) // the parent's keepalive too: it handles its own source
			tr.push(buf[:n], emit)
		}
		if err != nil {
			if ctx.Err() != nil && errors.Is(ctx.Err(), context.Canceled) {
				return errors.New("no data (stalled)")
			}
			if err == io.EOF {
				if first {
					return errEmpty
				}
				return nil
			}
			return shortErr(err)
		}
	}
}

// an XC provider answers a channel it no longer has (or an account it refuses) with an empty page: a refusal, not a
// stream that ended
var errEmpty = errors.New("answered without any video (channel offline at the provider)")

// feed: the source's packets, through the logo worker when the channel has a logo
func (h *Hub) feed(p []byte) {
	if lp := h.logo.Load(); lp != nil && !h.rawIn.Load() && lp.take(p) {
		return
	}
	h.feedOut(p)
}

// feedOut writes packets for the viewers: segmenter records keyframe offsets relative to the ring
func (h *Hub) feedOut(p []byte) {
	t0 := time.Now()
	defer func() { h.cpuOut.Add(int64(time.Since(t0))) }()
	h.rmu.RLock()
	base := h.w
	h.rmu.RUnlock()
	h.prober.feed(p)
	h.seg.feed(p, base)
	h.write(p)
}

func indexSync(b []byte) int { return indexSyncStep(b, 188) }

func indexSyncStep(b []byte, step int) int {
	for i := 0; i+2*step < len(b); i++ {
		if b[i] == 0x47 && b[i+step] == 0x47 && b[i+2*step] == 0x47 {
			return i
		}
	}
	return -1
}

// tsFound: b holds MPEG-TS packets of a known size (tsStep)
func tsFound(b []byte) bool { _, i := tsStep(b); return i >= 0 }

// tsStep: the packet size of an MPEG-TS stream and where its first packet's sync byte is (8 in a row: 188, else 192
// = M2TS whose 4-byte timestamp comes before each packet, else 204 = 16 bytes of Reed-Solomon after it), -1 not yet
func tsStep(b []byte) (int, int) {
	for _, st := range [...]int{188, 192, 204} {
		for i := 0; i+7*st < len(b); i++ {
			run := 0
			for run < 8 && b[i+run*st] == 0x47 {
				run++
			}
			if run == 8 {
				return st, i
			}
		}
	}
	return 0, -1
}

// shortE: a short message for the panel that keeps the original error (refused, unknown domain...)
type shortE struct {
	msg string
	err error
}

func (e *shortE) Error() string { return e.msg }
func (e *shortE) Unwrap() error { return e.err }

func shortErr(err error) error {
	s := err.Error()
	if i := strings.LastIndex(s, ": "); i > 0 && (len(s) > 120 || strings.Contains(s[:i], "://")) {
		s = s[i+2:]
	}
	return &shortE{s, err}
}

// HLS input: follow the media playlist, append each new segment to the TS stream.
// TS or fMP4 segments (EXT-X-MAP), clear or AES-128; fMP4 ClearKey (cenc/cbcs) uses the channel keys.
// src: the source's address (a script, a master); at: where it redirected. A variant or redirected playlist that
// refuses (its token expired) is found again from src, like the DASH manifest.
func (h *Hub) pullHLS(ctx context.Context, src, at string, c *Content, onData func()) error {
	defer h.hlsTarget.Store(0)
	hp := &hlsPaths{id: h.id, own: c.Proxy, alts: c.ProxyAlts}
	var fast atomic.Bool // opened: hlsFirstByte / hlsIdle apply (hlspath.go)
	// getW: u's body; watch (optional) sees the bytes as they come (read, total -1 unknown, elapsed, since the first
	// byte) and can give up; wait: when the first byte came after the request
	var wait time.Duration
	getW := func(u string, watch func(int, int64, time.Duration, time.Duration) bool) ([]byte, string, error) {
		req, err := newUpstreamReq("GET", u, c)
		if err != nil {
			return nil, "", err
		}
		if c.Tracks.Adaptive || c.Tracks.AppAll {
			req.Header.Set(hdrQualities, "all") // a NexPanel channel opened to restreamers gives every quality
		}
		p := hp.pick()
		ps := pathOf(p)
		ps.inflight.Add(1)
		defer ps.inflight.Add(-1)
		rctx, cancel := context.WithTimeout(ctx, 30*time.Second)
		defer cancel()
		var silent, flowed atomic.Bool
		var quiet *time.Timer
		if fast.Load() {
			quiet = time.AfterFunc(hlsFirstByte, func() { silent.Store(true); cancel() })
			defer quiet.Stop()
		}
		t0 := time.Now()
		b, final, err := func() ([]byte, string, error) {
			resp, err := chanClient(p, c.ID).Do(req.WithContext(rctx))
			if err != nil {
				return nil, "", shortErr(err)
			}
			defer resp.Body.Close()
			if quiet != nil {
				resp.Body = idleBody{resp.Body, quiet, hlsIdle, &flowed}
			}
			if resp.StatusCode != 200 {
				e := newStatusErr(resp)
				h.refused.note(e)
				return nil, "", e
			}
			if err := npStatus(resp); err != nil {
				return nil, "", err
			}
			if watch == nil {
				b, err := readBody(resp, 64<<20)
				return b, resp.Request.URL.String(), err
			}
			var b []byte
			if resp.ContentLength > 0 && resp.ContentLength <= 64<<20 {
				b = make([]byte, 0, resp.ContentLength)
			}
			buf := make([]byte, 32<<10)
			var t1 time.Time
			for {
				n, err := resp.Body.Read(buf)
				if n > 0 {
					h.inAt.Store(time.Now().UnixMilli()) // a segment's bytes (only segments are read with watch)
				}
				if n > 0 && t1.IsZero() {
					t1 = time.Now()
					wait = t1.Sub(t0)
				}
				b = append(b, buf[:n]...)
				if err == io.EOF {
					return b, resp.Request.URL.String(), nil
				}
				if err != nil {
					return nil, "", shortErr(err)
				}
				if len(b) > 64<<20 {
					return nil, "", errors.New("segment over 64 MB")
				}
				if !t1.IsZero() && !watch(len(b), resp.ContentLength, time.Since(t0), time.Since(t1)) {
					return nil, "", errAbandon
				}
			}
		}()
		cut := err != nil && silent.Load() && ctx.Err() == nil
		if cut { // asked again (getRetry), by another proxy of its group when there is one
			if flowed.Load() {
				err = fmt.Errorf("nothing for %d s", int(hlsIdle/time.Second))
			} else {
				err = fmt.Errorf("no answer for %d s", int(hlsFirstByte/time.Second))
			}
		}
		hp.result(p, err, time.Since(t0), cut)
		return b, final, err
	}
	get := func(u string) ([]byte, string, error) { return getW(u, nil) }
	// pickTop: in a master, the variant of the channel's quality and its separate sound
	pickTop := func(pl []byte, final string) (string, string, error) {
		v := pickVariant(string(pl), final, c.Tracks.Video)
		if v == "" {
			return "", "", errors.New("empty master playlist")
		}
		return v, hlsAudioURI(string(pl), final, v), nil
	}
	var abr *hlsABR     // adaptive quality (hlsabr.go): a master with several qualities
	var qrel *qualRelay // every quality for apps (qualrelay.go)
	var master, masterAt string
	// pick: the variant played (the one adaptive quality plays, at its address in this master)
	pick := func(pl []byte, final string) (string, string, error) {
		v, _, err := pickTop(pl, final)
		if err != nil {
			return "", "", err
		}
		master, masterAt = string(pl), final
		if qrel != nil {
			qrel.set(master, final)
		}
		if abr != nil {
			v = abr.reload(master, final, v)
		}
		return v, hlsAudioURI(master, final, v), nil
	}
	// open: the media playlist of u, the address it is refreshed at and the separate sound
	open := func(u string) (pl []byte, final, media, au string, err error) {
		if pl, final, err = getRetry(ctx, get, u); err != nil {
			return
		}
		media = u
		if at != "" {
			media = final // a script: asked where it redirected until refused
		}
		if strings.Contains(string(pl), "#EXT-X-STREAM-INF") {
			if media, au, err = pick(pl, final); err == nil {
				pl, final, err = getRetry(ctx, get, media)
			}
		}
		return
	}
	u := src
	if at != "" {
		u = at
	}
	pl, final, media, au, err := open(u)
	if err != nil && u != src && ctx.Err() == nil {
		pl, final, media, au, err = open(src)
	}
	if err != nil {
		return err
	}
	fast.Store(true)
	if master != "" {
		if abr = newHLSABR(h, master, masterAt, media); abr != nil {
			h.habr.Store(abr)
			defer h.habr.Store(nil)
			defer func() { h.abrLast = abr.carry(src) }()
			abr.resume(h.abrLast, src)
			if u := abr.uri(); u != media { // a reconnect within 2 minutes: the quality it had
				if npl, nfinal, err := getRetry(ctx, get, u); err == nil {
					pl, final, media, au = npl, nfinal, u, hlsAudioURI(master, masterAt, u)
				}
			}
		}
	}
	if abr == nil && c.Tracks.Adaptive {
		streamEvent(h.id, "info", "adaptive quality: this source has a single video quality, it plays normally")
	}
	var aud *sepAudio
	if au != "" {
		// sound in a separate rendition: followed beside the video and merged into it; refused, its address
		// comes again from the master
		aud = newSepAudio(ctx, get, au, func() string {
			pl, final, err := getRetry(ctx, get, src)
			if err != nil || !strings.Contains(string(pl), "#EXT-X-STREAM-INF") {
				return ""
			}
			_, au, _ := pickTop(pl, final)
			return au
		})
		defer aud.stop()
	}
	keys := map[string][]byte{}
	type hlsInit struct {
		raw    []byte
		tracks map[uint32]*mp4Track
	}
	inits := map[string]*hlsInit{}
	var cur *hlsInit // the init the muxer is made for
	ks := parseKeys(c.DRMKeys)
	var mux *tsMuxer
	var lastSeq int64 = -1
	if r := h.hlsAt; r.src == src && time.Since(r.at) < time.Minute {
		lastSeq = r.seq // a reconnect: on after the last segment played (a playlist that stopped moving brings nothing new)
	}
	defer func() { h.hlsAt = hlsResume{src, lastSeq, time.Now()} }()
	lastNew := time.Now()
	first := true
	refused := 0
	stall := time.Duration(cfg().StallTimeout) * time.Second
	pendDisc := false  // a discontinuity of the source not passed on yet (its segment lost)
	var pace *hlsPacer // native speed (hlspace.go), made with the first playlist; what it holds goes out when the pull ends
	defer func() {
		if pace != nil {
			pace.close()
			h.pace.Store(nil)
		}
	}()
	// switchTo: adaptive quality's quality j, from the next segment number of its playlist on
	switchTo := func(j, pending int) bool {
		u := abr.vars[j].uri
		npl, nfinal, err := getRetry(ctx, get, u)
		if err != nil {
			return false
		}
		// the next number: listed, or soon (that playlist a little behind), or past (this pull far behind: it goes on
		// from that playlist's oldest); far from what it lists, the qualities are numbered differently
		nseq, nsegs, _ := parseMedia(string(npl), nfinal)
		if want := lastSeq + 1; want > nseq+int64(len(nsegs))+3 || want < nseq-int64(3*max(len(nsegs), 1)) {
			abr.misaligned(j)
			return false
		}
		abr.switched(j, pending)
		pl, final, media = npl, nfinal, u
		if au := hlsAudioURI(master, masterAt, u); aud != nil && au != "" {
			aud.setURI(au)
		}
		return true
	}
	for ctx.Err() == nil {
		body := string(pl)
		seq, segs, target := parseMedia(body, final)
		h.hlsTarget.Store(int64(target))
		if lastSeq >= 0 && len(segs) > 0 && (seq+int64(len(segs)) < lastSeq-int64(len(segs)) || first && seq > lastSeq+1) {
			lastSeq = -1 // the provider restarted its numbering, or a reconnect far behind: carry on from its live edge
		}
		if lastSeq < 0 && len(segs) > 3 {
			// from the live edge: 3 segments like the players; read at native speed, enough more for the prebuffer to go
			// out at once on top of the reserve held back (like ffmpeg, which starts further back with -re)
			k := 3
			if pace == nil && cfg().hlsNative() {
				want, got := paceReserve(target)+float64(max(cfg().Prebuffer, cfg().RsPrebuffer)), 0.0
				for k = 0; k < len(segs) && (k < 3 || got < want); k++ {
					d := segs[len(segs)-1-k].dur
					if d <= 0 {
						d = float64(target)
					}
					got += d
				}
			}
			seq += int64(len(segs) - k)
			segs = segs[len(segs)-k:]
		}
		if pace == nil && cfg().hlsNative() {
			// what this first playlist brings beyond the reserve goes out at once (a quick start); a short playlist
			// still gives the viewers' prebuffer, keeping a segment and 1 s back
			total := 0.0
			for i, s := range segs {
				if seq+int64(i) > lastSeq {
					d := s.dur
					if d <= 0 {
						d = float64(target)
					}
					total += d
				}
			}
			st := cfg()
			burst := max(total-paceReserve(target), min(float64(max(st.Prebuffer, st.RsPrebuffer)), total-float64(target)-1), 0)
			pace = h.hubPacer(target, burst)
			h.pace.Store(pace)
		}
		switched := false
		for i, s := range segs {
			n := seq + int64(i)
			if n <= lastSeq {
				continue
			}
			pending := len(segs) - 1 - i
			pendDisc = pendDisc || s.disc
			sdur := time.Duration(float64(target) * float64(time.Second))
			if s.dur > 0 {
				sdur = time.Duration(s.dur * float64(time.Second))
			}
			t0 := time.Now()
			wait = 0
			down := -1 // adaptive quality gave this download up for that quality
			fetch := func(u string) ([]byte, string, error) {
				return getW(u, func(int, int64, time.Duration, time.Duration) bool { return true })
			}
			if abr != nil && !first {
				fetch = func(u string) ([]byte, string, error) {
					return getW(u, func(n int, total int64, el, flow time.Duration) bool {
						down = abr.abandon(n, total, el, flow, sdur)
						return down < 0
					})
				}
			}
			data, _, err := getRetry(ctx, fetch, s.uri)
			took, raw := time.Since(t0), len(data)
			if errors.Is(err, errAbandon) {
				lastSeq = n - 1 // the same segment in the lower quality
				if switchTo(down, pending) {
					switched = true
					break
				}
				err = fmt.Errorf("segment: %w", err) // that quality's playlist failed: skipped like a lost one
			}
			if err != nil {
				if ctx.Err() != nil {
					return ctx.Err()
				}
				// a lost segment is skipped (short jump for the viewers) instead of reconnecting the whole channel;
				// if nothing comes for the stall time the source is declared failed below
				lastSeq = n
				if hardErr(err) {
					refused++
				}
				// nothing played yet and two segments are refused (403, 404...): down at once
				if first && refused >= 2 || time.Since(lastNew) > stall+time.Duration(target)*time.Second {
					return fmt.Errorf("segment: %w", err)
				}
				if abr != nil && !first {
					if j := abr.next(0, wait, took, sdur, pending, true); j >= 0 && switchTo(j, pending) {
						switched = true
						break
					}
				}
				continue
			}
			h.refused.clear()
			switch s.method {
			case "", "NONE":
			case "AES-128":
				key, ok := keys[s.keyURI]
				if !ok {
					if key, _, err = getRetry(ctx, get, s.keyURI); err != nil || len(key) != 16 {
						return fmt.Errorf("AES-128 key: %w", err)
					}
					if len(keys) >= 32 {
						clear(keys) // a key address with a rotating token: only the recent ones kept
					}
					keys[s.keyURI] = key
				}
				if data, err = aes128(data, key, s.iv, n); err != nil {
					return err
				}
			default:
				if s.mapURI == "" {
					return fmt.Errorf("HLS %s encryption is not supported", s.method)
				}
			}
			if s.mapURI != "" {
				if aud != nil {
					aud.stop() // fMP4 video: its sound is not merged here
					aud = nil
				}
				in, ok := inits[s.mapURI]
				if !ok {
					ib, _, err := getRetry(ctx, get, s.mapURI)
					if err != nil {
						return fmt.Errorf("init segment: %w", err)
					}
					if cur != nil && bytes.Equal(ib, cur.raw) {
						in = cur // the same init at a new address (its token changed): the muxer goes on
					} else {
						tracks, err := parseInit(ib)
						if err != nil {
							return err
						}
						for _, t := range tracks {
							if t.enc != nil {
								h.noteKID(t.enc.kid, trackLabel(t.kind, t.lang))
							}
						}
						in = &hlsInit{ib, tracks}
					}
					if len(inits) >= 16 {
						clear(inits)
					}
					inits[s.mapURI] = in
				}
				if in != cur {
					cur, mux = in, nil // another init (an ad break, and back): a muxer for its tracks
				}
				tracks := in.tracks
				all, err := parseFragment(data, tracks)
				if err != nil {
					return err
				}
				if mux == nil {
					mux = newTSMux(selTracks(tracks, c.Tracks))
					if len(mux.streams) == 0 {
						return errors.New("no playable track in fMP4 segments")
					}
					h.setTracks(selTracks(tracks, c.Tracks), 0)
				}
				var batch []muxSample
				for id, ss := range all {
					tr := tracks[id]
					if mux.stream(tr) == nil {
						continue
					}
					if err := decryptInPlace(tr, ks, ss); err != nil { // its own download: decrypted in place
						return err
					}
					batch = appendSamples(batch, mux, &dashRep{ts: tr.timescale}, tr, ss)
				}
				mux.write(batch)
				data = mux.take()
			} else {
				data = alignTS(data)
				if aud != nil {
					// the sound stopped and no fresh address brought it back: down like the video would be
					if aud.silentFor() > stall+time.Duration(target)*time.Second {
						return errors.New("separate audio: no new segments (stalled)")
					}
					data = aud.merge(ctx, data)
				}
			}
			if len(data) == 0 {
				return errors.New("segment is not MPEG-TS or fMP4")
			}
			// plain MPEG-TS qualities (a NexPanel channel giving this restreamer every quality): relayed to the apps
			if qrel == nil && master != "" && c.Tracks.AppAll && s.mapURI == "" && (s.method == "" || s.method == "NONE") {
				if qrel = newQualRelay(get, master, masterAt, c.Tracks.Video); qrel != nil {
					h.qrel.Store(qrel)
					defer h.qrel.Store(nil)
				}
			}
			// the source's next timeline: a new output segment, marked (a new pull is marked already); with a logo the
			// encoder's timestamps decide (the segmenter sees a jump)
			disc := pendDisc && !first
			pendDisc = false
			if pace != nil {
				pace.push(data, sdur, disc)
			} else {
				if disc && h.logo.Load() == nil {
					h.seg.discontinuity()
				}
				h.feed(data)
			}
			lastSeq, lastNew = n, time.Now()
			h.dueAt.Store(lastNew.Add(sdur).UnixMilli()) // the next segment comes about a segment later
			if first {
				first = false
				onData()
			}
			if abr != nil {
				if j := abr.next(raw, wait, took, sdur, pending, false); j >= 0 && switchTo(j, pending) {
					switched = true
					break
				}
			}
		}
		if switched {
			continue // the other quality's playlist, at once
		}
		if strings.Contains(body, "#EXT-X-ENDLIST") {
			return errors.New("playlist ended")
		}
		if time.Since(lastNew) > stall+time.Duration(target)*time.Second {
			return errors.New("no new segments (stalled)")
		}
		// every half target duration, changed or not (RFC 8216 6.3.4 waits a whole one after a change, like the players
		// that hold 3 segments: a restreamer that plays near the live edge would wait up to 1.5 of them for a segment)
		sleepCtx(ctx, time.Duration(max(1, target/2))*time.Second)
		// a playlist that fails to refresh is asked again; the previous one keeps the position meanwhile
		npl, nfinal, err := getRetry(ctx, get, media)
		if err != nil && hardErr(err) && media != src && ctx.Err() == nil {
			// refused (its token expired): the source again for a fresh address
			var nmedia, nau string
			if npl, nfinal, nmedia, nau, err = open(src); err == nil {
				media = nmedia
				if aud != nil && nau != "" {
					aud.setURI(nau)
				}
			}
		}
		if err != nil {
			if ctx.Err() != nil || time.Since(lastNew) > stall+time.Duration(target)*time.Second {
				return fmt.Errorf("playlist: %w", err)
			}
			continue
		}
		pl, final = npl, nfinal
	}
	return nil
}

func orderTracks(m map[uint32]*mp4Track) []*mp4Track {
	var v, a []*mp4Track
	for _, t := range m {
		if !tsSupported(t.codec) {
			continue
		}
		if t.kind == "vide" {
			v = append(v, t)
		} else if t.kind == "soun" {
			a = append(a, t)
		}
	}
	sort.Slice(a, func(i, j int) bool { return a[i].id < a[j].id })
	return append(v, a...)
}

func aes128(b, key, iv []byte, seq int64) ([]byte, error) {
	if len(b) == 0 || len(b)%16 != 0 {
		return nil, errors.New("AES-128 segment has a bad size")
	}
	if len(iv) != 16 {
		iv = make([]byte, 16)
		binary.BigEndian.PutUint64(iv[8:], uint64(seq))
	}
	blk, err := aes.NewCipher(key)
	if err != nil {
		return nil, err
	}
	out := make([]byte, len(b))
	cipher.NewCBCDecrypter(blk, iv).CryptBlocks(out, b)
	if p := int(out[len(out)-1]); p > 0 && p <= 16 {
		out = out[:len(out)-p]
	}
	return out, nil
}

func alignTS(b []byte) []byte {
	if len(b) >= 188 && b[0] == 0x47 {
		return b[:len(b)/188*188]
	}
	i := indexSync(b)
	if i < 0 {
		return nil
	}
	b = b[i:]
	return b[:len(b)/188*188]
}

func resolve(base, ref string) string {
	b, err := url.Parse(base)
	if err != nil {
		return ref
	}
	r, err := url.Parse(strings.TrimSpace(ref))
	if err != nil {
		return ref
	}
	return b.ResolveReference(r).String()
}

type hlsSeg struct {
	uri, method, keyURI, mapURI string
	iv                          []byte
	dur                         float64 // #EXTINF (s)
	disc                        bool    // #EXT-X-DISCONTINUITY before it: another timeline from it on
}

func hlsAttr(l, k string) string {
	i := strings.Index(l, k+"=")
	if i < 0 {
		return ""
	}
	v := l[i+len(k)+1:]
	if strings.HasPrefix(v, "\"") {
		if j := strings.Index(v[1:], "\""); j >= 0 {
			return v[1 : j+1]
		}
		return v[1:]
	}
	if j := strings.Index(v, ","); j >= 0 {
		return v[:j]
	}
	return v
}

func parseMedia(pl, base string) (int64, []hlsSeg, int) {
	var seq int64
	target := 6
	var segs []hlsSeg
	var method, keyURI, mapURI string
	var iv []byte
	var dur float64
	disc := false
	for _, l := range strings.Split(pl, "\n") {
		l = strings.TrimSpace(l)
		switch {
		case l == "#EXT-X-DISCONTINUITY":
			disc = true
		case strings.HasPrefix(l, "#EXTINF:"):
			d, _, _ := strings.Cut(strings.TrimPrefix(l, "#EXTINF:"), ",")
			dur, _ = strconv.ParseFloat(strings.TrimSpace(d), 64)
		case strings.HasPrefix(l, "#EXT-X-MEDIA-SEQUENCE:"):
			seq, _ = strconv.ParseInt(strings.TrimPrefix(l, "#EXT-X-MEDIA-SEQUENCE:"), 10, 64)
		case strings.HasPrefix(l, "#EXT-X-TARGETDURATION:"):
			target, _ = strconv.Atoi(strings.TrimPrefix(l, "#EXT-X-TARGETDURATION:"))
		case strings.HasPrefix(l, "#EXT-X-KEY:"):
			method, keyURI, iv = hlsAttr(l, "METHOD"), "", nil
			if u := hlsAttr(l, "URI"); u != "" {
				keyURI = resolve(base, u)
			}
			if v := hlsAttr(l, "IV"); len(v) > 2 {
				iv, _ = hex.DecodeString(strings.TrimPrefix(strings.TrimPrefix(v, "0x"), "0X"))
			}
		case strings.HasPrefix(l, "#EXT-X-MAP:"):
			mapURI = resolve(base, hlsAttr(l, "URI"))
		case l != "" && !strings.HasPrefix(l, "#"):
			segs = append(segs, hlsSeg{resolve(base, l), method, keyURI, mapURI, iv, dur, disc})
			dur, disc = 0, false
		}
	}
	if target <= 0 {
		target = 6
	}
	return seq, segs, target
}

// a viewer left: the on-demand grace counts from now
func (h *Hub) leave() {
	h.lastUse.Store(time.Now().Unix())
	h.readAt.Store(time.Now().Unix())
	h.viewers.Add(-1)
}

// janitor: an on-demand channel closes idle_timeout_s after its last viewer (or after an admin's Start nobody watched),
// checked every second like XC VM's on-demand instant off; 24/7 channels and recordings keep running
func hubJanitor() {
	for range time.Tick(time.Second) {
		if draining.Load() {
			continue
		}
		idle := int64(cfg().IdleTimeout)
		now := time.Now().Unix()
		hubsMu.RLock()
		var stop []int64
		for id, h := range hubs {
			if h.viewers.Load() > 0 || h.cfg.AlwaysOn || h.recCount() > 0 {
				h.lastUse.Store(now)
				continue
			}
			if now-h.lastUse.Load() > idle {
				stop = append(stop, id)
			}
		}
		hubsMu.RUnlock()
		for _, id := range stop {
			stopHub(id, false)
		}
		memGovern(time.Now())
	}
}

var (
	errStopped  = errors.New("stream stopped")
	errHandover = errors.New("moving to the new engine")
)

// waitData blocks until data is available at off or the hub stops; while the source reconnects the viewer waits
// (up to 60 s), it is only let go when every source failed
func (h *Hub) waitData(ctx context.Context, ch <-chan struct{}, kill <-chan struct{}, hand <-chan struct{}, keep func() error) error {
	t := time.NewTimer(time.Duration(cfg().StallTimeout+15) * time.Second)
	defer t.Stop()
	limit := time.Now().Add(60 * time.Second)
	var tick <-chan time.Time
	if keep != nil {
		k := time.NewTicker(time.Second)
		defer k.Stop()
		tick = k.C
	}
	for {
		select {
		case <-tick:
			if err := keep(); err != nil {
				return err
			}
		case <-ch:
			return nil
		case <-ctx.Done():
			return ctx.Err()
		case <-kill:
			return errStopped
		case <-hand:
			return errHandover
		case <-t.C:
			if h.failed() || time.Now().After(limit) {
				return errors.New("timeout")
			}
			t.Reset(5 * time.Second)
		}
	}
}

var _ = http.StatusOK
