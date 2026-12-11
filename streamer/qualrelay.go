package main

import (
	"context"
	"crypto/sha1"
	"encoding/hex"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"path"
	"strconv"
	"strings"
	"sync"
	"time"
)

// Every quality for apps on an HLS source with several qualities (a NexPanel channel giving this restreamer every
// quality): the apps of Settings > Streaming > Apps that get every quality get the source's master, so each app's
// player picks the quality it needs. Each quality is relayed on the channel's own pull (its client, headers and
// session: still one connection at the source) and downloaded once for every app watching it. The MPEG-TS link and
// the other lines keep the one quality the channel plays.

const (
	relayPLFor   = time.Second      // a quality's playlist is asked from the source at most once a second
	relaySegKeep = time.Minute      // a segment downloaded is kept that long for the other apps
	relayListed  = 2 * time.Minute  // a segment no playlist listed for that long is forgotten
	relayMaxSize = 96 << 20         // segments kept per channel at most
	relayInUse   = 30 * time.Second // a quality asked that recently is in use (stats)
)

var errRelayGone = errors.New("not listed")

type qualRelay struct {
	get  func(string) ([]byte, string, error)
	want string // the channel's quality (Edit > Tracks): no quality above it
	mu   sync.Mutex
	base string
	mst  string
	uris []string // the master's renditions (qualities, sound, subtitles), numbered in their order
	pls  map[int]*relayPL
	segs map[string]*relaySeg
	size int
}

type relayPL struct {
	mu    sync.Mutex
	at    time.Time
	asked time.Time
	src   string
	body  string
	final string
}

type relaySeg struct {
	url  string
	seen time.Time
	g    *relayGet
}

type relayGet struct {
	done chan struct{}
	b    []byte
	err  error
	at   time.Time
}

func (g *relayGet) finished() bool {
	select {
	case <-g.done:
		return true
	default:
		return false
	}
}

// newQualRelay: nil when the master has fewer than 2 video qualities up to the channel's
func newQualRelay(get func(string) ([]byte, string, error), master, base, want string) *qualRelay {
	q := &qualRelay{get: get, want: want, pls: map[int]*relayPL{}, segs: map[string]*relaySeg{}}
	q.set(master, base)
	if strings.Count(q.masterFor("x"), "#EXT-X-STREAM-INF") < 2 {
		return nil
	}
	return q
}

// set: a fresh master (its addresses can carry a new token): the same numbers go on with them
func (q *qualRelay) set(master, base string) {
	var uris []string
	walkMaster(master, func(_ string, u string) string {
		uris = append(uris, resolve(base, u))
		return ""
	})
	q.mu.Lock()
	q.mst, q.base, q.uris = master, base, uris
	q.mu.Unlock()
}

// walkMaster: each line of a master; each address (a tag's URI, a quality's line) through f, numbered in order
func walkMaster(m string, f func(line, uri string) string) []string {
	var out []string
	for _, l := range strings.Split(m, "\n") {
		l = strings.TrimSpace(l)
		switch {
		case l == "":
		case strings.HasPrefix(l, "#"):
			if u := hlsAttr(l, "URI"); u != "" {
				l = strings.Replace(l, `URI="`+u+`"`, `URI="`+f(l, u)+`"`, 1)
			}
			out = append(out, l)
		default:
			out = append(out, f(l, l))
		}
	}
	return out
}

// masterFor: the master for an app's session tok, its qualities up to the channel's (highest first, like the source)
func (q *qualRelay) masterFor(tok string) string {
	q.mu.Lock()
	m, base := q.mst, q.base
	q.mu.Unlock()
	top := 0
	vs := hlsVariants(m, base)
	if u := pickVariant(m, base, q.want); u != "" {
		for _, v := range vs {
			if v.uri == u {
				top = v.bw
			}
		}
	}
	n, skip := 0, false
	var b strings.Builder
	for _, l := range walkMaster(m, func(_ string, _ string) string {
		n++
		return fmt.Sprintf("/hlsd/%s/q%d.m3u8", tok, n-1)
	}) {
		if strings.HasPrefix(l, "#EXT-X-STREAM-INF") {
			bw, _ := strconv.Atoi(strings.TrimSpace(hlsAttr(l, "BANDWIDTH")))
			if skip = top > 0 && bw > top; skip {
				continue
			}
		} else if !strings.HasPrefix(l, "#") && skip {
			skip = false
			continue
		}
		b.WriteString(l + "\n")
	}
	return b.String()
}

func segKey(u string) string {
	s := sha1.Sum([]byte(u))
	return hex.EncodeToString(s[:8])
}

func segExt(u string) string {
	if p, err := url.Parse(u); err == nil {
		if e := path.Ext(p.Path); e != "" && len(e) <= 5 {
			return e
		}
	}
	return ".ts"
}

// media: quality i's playlist for session tok, its segments (and keys, inits) at this server
func (q *qualRelay) media(i int, tok string) (string, error) {
	q.mu.Lock()
	if i < 0 || i >= len(q.uris) {
		q.mu.Unlock()
		return "", errRelayGone
	}
	u := q.uris[i]
	pl := q.pls[i]
	if pl == nil {
		pl = &relayPL{}
		q.pls[i] = pl
	}
	q.mu.Unlock()
	pl.mu.Lock()
	pl.asked = time.Now()
	if time.Since(pl.at) >= relayPLFor || pl.src != u {
		b, final, err := q.get(u)
		if err != nil {
			pl.mu.Unlock()
			return "", err
		}
		pl.body, pl.final, pl.src, pl.at = string(b), final, u, time.Now()
	}
	body, final := pl.body, pl.final
	pl.mu.Unlock()
	now := time.Now()
	q.mu.Lock()
	defer q.mu.Unlock()
	addr := func(ref string) string {
		abs := resolve(final, ref)
		k := segKey(abs)
		if s := q.segs[k]; s != nil {
			s.seen = now
		} else {
			q.segs[k] = &relaySeg{url: abs, seen: now}
		}
		return fmt.Sprintf("/hlsd/%s/q%d/%s%s", tok, i, k, segExt(abs))
	}
	var b strings.Builder
	for _, l := range strings.Split(body, "\n") {
		l = strings.TrimSpace(l)
		switch {
		case l == "":
			continue
		case strings.HasPrefix(l, "#"):
			if u := hlsAttr(l, "URI"); u != "" {
				l = strings.Replace(l, `URI="`+u+`"`, `URI="`+addr(u)+`"`, 1)
			}
		default:
			l = addr(l)
		}
		b.WriteString(l + "\n")
	}
	q.prune(now)
	return b.String(), nil
}

// segment: downloaded once for every app asking it (the first one downloads, the others wait for it)
func (q *qualRelay) segment(ctx context.Context, key string) ([]byte, error) {
	q.mu.Lock()
	s := q.segs[key]
	if s == nil {
		q.mu.Unlock()
		return nil, errRelayGone
	}
	g := s.g
	fetch := g == nil || g.finished() && g.err != nil
	if fetch {
		g = &relayGet{done: make(chan struct{})}
		s.g = g
	}
	q.mu.Unlock()
	if fetch {
		g.b, _, g.err = q.get(s.url)
		g.at = time.Now()
		close(g.done)
		q.mu.Lock()
		if q.segs[key] == s {
			q.size += len(g.b)
		}
		q.prune(time.Now())
		q.mu.Unlock()
	} else {
		select {
		case <-g.done:
		case <-ctx.Done():
			return nil, ctx.Err()
		}
	}
	return g.b, g.err
}

// prune (q.mu held): the segments no longer listed, the ones kept long enough, the oldest over the size limit
func (q *qualRelay) prune(now time.Time) {
	drop := func(k string, s *relaySeg) {
		if s.g != nil && s.g.finished() {
			q.size -= len(s.g.b)
		}
		delete(q.segs, k)
	}
	for k, s := range q.segs {
		if now.Sub(s.seen) > relayListed || s.g != nil && s.g.finished() && now.Sub(s.g.at) > relaySegKeep {
			drop(k, s)
		}
	}
	for q.size > relayMaxSize {
		var ok string
		var old time.Time
		for k, s := range q.segs {
			if s.g != nil && s.g.finished() && len(s.g.b) > 0 && (ok == "" || s.g.at.Before(old)) {
				ok, old = k, s.g.at
			}
		}
		if ok == "" {
			return
		}
		drop(ok, q.segs[ok])
	}
}

// inUse: the qualities (and sound, subtitles) apps asked lately; bytes: the segments kept
func (q *qualRelay) inUse() int {
	q.mu.Lock()
	pls := make([]*relayPL, 0, len(q.pls))
	for _, pl := range q.pls {
		pls = append(pls, pl)
	}
	q.mu.Unlock()
	n := 0
	for _, pl := range pls {
		pl.mu.Lock()
		if time.Since(pl.asked) < relayInUse {
			n++
		}
		pl.mu.Unlock()
	}
	return n
}

func (q *qualRelay) bytes() int64 {
	q.mu.Lock()
	defer q.mu.Unlock()
	return int64(q.size)
}

// serve: /hlsd/<tok>/q<i>.m3u8 and /hlsd/<tok>/q<i>/<key>.<ext> of an app's session
func (q *qualRelay) serve(w http.ResponseWriter, r *http.Request, s *hlsSess, p []string) {
	rid := strings.TrimSuffix(p[2], ".m3u8")
	i, err := strconv.Atoi(strings.TrimPrefix(rid, "q"))
	if !strings.HasPrefix(rid, "q") || err != nil {
		http.NotFound(w, r)
		return
	}
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Access-Control-Allow-Origin", "*")
	if len(p) == 3 {
		b, err := q.media(i, s.token)
		if errors.Is(err, errRelayGone) {
			http.NotFound(w, r)
			return
		}
		if err != nil {
			http.Error(w, "quality unavailable", http.StatusBadGateway)
			return
		}
		w.Header().Set("Content-Type", "application/vnd.apple.mpegurl")
		w.Write([]byte(b))
		return
	}
	ext := path.Ext(p[3])
	b, err := q.segment(r.Context(), strings.TrimSuffix(p[3], ext))
	if errors.Is(err, errRelayGone) {
		http.NotFound(w, r)
		return
	}
	if err != nil {
		http.Error(w, "segment unavailable", http.StatusBadGateway)
		return
	}
	ct := map[string]string{".ts": "video/mp2t", ".vtt": "text/vtt", ".aac": "audio/aac", ".m4s": "video/iso.segment", ".mp4": "video/mp4"}[ext]
	w.Header().Set("Content-Type", firstNonEmpty(ct, "application/octet-stream"))
	w.Header().Set("Content-Length", strconv.Itoa(len(b)))
	out(w, liveIdle, s.c.kill).Write(b)
}

func hubRelay(h *Hub) *qualRelay {
	if h == nil {
		return nil
	}
	return h.qrel.Load()
}
