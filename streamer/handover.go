// Seamless engine replacement (updates: systemctl reload = SIGUSR2). The running engine starts the new binary with its
// listening sockets; the new one takes every new viewer. Plain-HTTP TS viewers and server relays move to it with their
// socket (a short pause, no reconnect), HLS sessions keep their token. This engine keeps the rest (HTTPS, movies,
// catch-up) until they leave, NP_DRAIN_MAX seconds at most (1 h), and lets each channel's source go as soon as nobody
// watches it here: the new engine takes the source over, never two connections to the provider.
package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httputil"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

var (
	runDir    = os.Getenv("RUNTIME_DIRECTORY") // systemd RuntimeDirectory=: needed for a seamless update
	drainMax  = time.Duration(envInt("NP_DRAIN_MAX", 3600)) * time.Second
	draining  atomic.Bool  // this engine was replaced and only serves the viewers it still has
	drainEnd  atomic.Int64 // unix time the remaining viewers are closed
	handing   atomic.Bool  // a new engine is starting
	handMu    sync.Mutex
	handNow   = make(chan struct{}) // closed when the TS viewers move to the new engine
	tookOver  = make(chan struct{})
	ready     = closedChan() // closed once this engine serves on its own (a new engine: after the takeover)
	adoptOut  *net.UnixConn
	adoptMu   sync.Mutex
	mySock    string
	myAdopt   string
	childSock atomic.Pointer[string] // the new engine (on the draining one)
	peerPath  string                 // the previous engine while it drains (on the new one)
	peerAlive atomic.Bool
	peerSeqs  sync.Map // channel -> peerSeq: HLS numbering of the previous engine
	inherit   = map[string]*os.File{}
	inheritMu sync.Mutex
	inflight  atomic.Int64 // viewer and API requests in progress (the draining engine exits at 0)
	upgrades  sync.Map     // proxied WebSockets (load balancer links): closed at once on a takeover
	edgeH     atomic.Pointer[http.Handler]
	ctrlLn    net.Listener
	moved     atomic.Int64
	snapCfgs  sync.Map // channel -> Content of the previous engine (new engine)
	moveWait  = 20 * time.Second
)

type peerSeq struct {
	next, disc int64
	at, up     time.Time
}

type connSt struct {
	ID      string         `json:"id"`
	Line    int64          `json:"line"`
	GraceMs int64          `json:"grace_ms"`
	Started int64          `json:"started"`
	Open    map[string]any `json:"open,omitempty"`
	Rs      bool           `json:"rs,omitempty"`
}

type snapChan struct {
	ID      int64   `json:"id"`
	Cfg     Content `json:"cfg"`
	NextSeq int64   `json:"next_seq"`
	DiscSeq int64   `json:"disc_seq"`
	UpSince int64   `json:"up_since,omitempty"` // unix time it plays since, 0 = not playing
}

type snapSess struct {
	Token string `json:"token"`
	Hub   int64  `json:"hub"`
	Conn  connSt `json:"conn"`
}

type snapshot struct {
	PID      int             `json:"pid"`
	Channels []snapChan      `json:"channels"`
	Sessions []snapSess      `json:"sessions"`
	Settings json.RawMessage `json:"settings,omitempty"` // the previous engine's (the panel may restart at the same time)
}

type adoptMsg struct {
	Stream  int64   `json:"stream"`
	Cfg     Content `json:"cfg"`
	Chunked bool    `json:"chunked"`
	Relay   bool    `json:"relay"`
	Conn    *connSt `json:"conn,omitempty"`
}

// tsHand: a TS viewer that can move to the new engine with its socket (nil = stays here)
type tsHand struct {
	c      *conn
	relay  bool
	latest bool // came from the previous engine: start at the latest keyframe
}

func closedChan() chan struct{} {
	c := make(chan struct{})
	close(c)
	return c
}

func isReady() bool {
	select {
	case <-ready:
		return true
	default:
		return false
	}
}

func handoverInit() {
	peerPath = os.Getenv("NP_HANDOVER_PEER")
	if fds := os.Getenv("NP_HANDOVER_FDS"); fds != "" {
		for i, name := range strings.Split(fds, ",") {
			inherit[name] = os.NewFile(uintptr(3+i), name)
		}
	}
	takeKey()
	os.Unsetenv("NP_HANDOVER_PEER")
	os.Unsetenv("NP_HANDOVER_FDS")
	if peerPath != "" {
		ready = make(chan struct{})
		peerAlive.Store(true)
	}
	sig := make(chan os.Signal, 1)
	signal.Notify(sig, syscall.SIGUSR2)
	go func() {
		for range sig {
			go startHandover()
		}
	}()
	if runDir == "" {
		return
	}
	if err := listenPeer(); err != nil {
		log.Printf("handover: %v (updates will restart the engine)", err)
		runDir = ""
		return
	}
	if peerPath == "" {
		writeMarker()
	}
}

// marker read by the installer: this engine (its MainPID) can hand over
func writeMarker() {
	if runDir != "" {
		writeAtomic(filepath.Join(runDir, "handover.pid"), []byte(strconv.Itoa(os.Getpid())), 0o644)
	}
}

func sdNotify(state string) {
	a := os.Getenv("NOTIFY_SOCKET")
	if a == "" {
		return
	}
	if a[0] == '@' {
		a = "\x00" + a[1:]
	}
	c, err := net.DialUnix("unixgram", nil, &net.UnixAddr{Name: a, Net: "unixgram"})
	if err != nil {
		log.Printf("handover: systemd notify: %v", err)
		return
	}
	defer c.Close()
	c.Write([]byte(state))
}

func takeInherited(name string) *os.File {
	inheritMu.Lock()
	defer inheritMu.Unlock()
	f := inherit[name]
	delete(inherit, name)
	return f
}

// keyPipe: the internal key for the new engine through a pipe it inherits (never its environment): an engine without the
// key in its environment gets it from the panel's core, the new one needs it to talk to this one before it serves
func keyPipe() *os.File {
	k := curKey()
	if k == "" {
		return nil
	}
	r, w, err := os.Pipe()
	if err != nil {
		return nil
	}
	w.Write([]byte(k))
	w.Close()
	return r
}

// takeKey: the new engine reads the key handed over by the previous one
func takeKey() {
	f := takeInherited("key")
	if f == nil {
		return
	}
	b, _ := io.ReadAll(io.LimitReader(f, 1024))
	f.Close()
	setKey(strings.TrimSpace(string(b)))
}

// listenTCP opens addr, or takes the socket handed over by the previous engine
func listenTCP(name, addr string) (net.Listener, error) {
	if f := takeInherited(name + "@" + addr); f != nil {
		ln, err := net.FileListener(f)
		f.Close()
		if err == nil {
			return ln, nil
		}
		log.Printf("handover: socket %s: %v", name, err)
	}
	return net.Listen("tcp", addr)
}

/* ---------- peer sockets (RUNTIME_DIRECTORY, owner only) ---------- */

func listenPeer() error {
	mySock = filepath.Join(runDir, fmt.Sprintf("peer-%d.sock", os.Getpid()))
	myAdopt = filepath.Join(runDir, fmt.Sprintf("adopt-%d.sock", os.Getpid()))
	os.Remove(mySock)
	os.Remove(myAdopt)
	ln, err := net.Listen("unix", mySock)
	if err != nil {
		return err
	}
	al, err := net.ListenUnix("unixpacket", &net.UnixAddr{Name: myAdopt, Net: "unixpacket"})
	if err != nil {
		ln.Close()
		return err
	}
	os.Chmod(mySock, 0o600)
	os.Chmod(myAdopt, 0o600)
	mux := http.NewServeMux()
	mux.HandleFunc("/peer/takeover", handleTakeover)
	mux.HandleFunc("/peer/serving", handleServing)
	mux.HandleFunc("/peer/release/", handleRelease)
	mux.HandleFunc("/peer/ready/", handlePeerReady)
	mux.HandleFunc("/peer/relay/", handlePeerRelay)
	mux.HandleFunc("/peer/stats", handlePeerStats)
	mux.HandleFunc("/peer/kill", handlePeerKill)
	mux.HandleFunc("/peer/closed", handlePeerClosed)
	mux.HandleFunc("/peer/control", func(w http.ResponseWriter, r *http.Request) { handleControl(w, r) })
	mux.HandleFunc("/peer/finish", func(w http.ResponseWriter, r *http.Request) { drainEnd.Store(0); w.Write([]byte(`{"ok":true}`)) })
	// viewer requests the new engine forwards (HLS of sessions still played from here)
	mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		if h := edgeH.Load(); h != nil {
			(*h).ServeHTTP(w, r)
			return
		}
		http.Error(w, "starting", http.StatusServiceUnavailable)
	})
	srv := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !keyOK(r.Header.Get("X-Np-Key")) {
			http.Error(w, "forbidden", http.StatusForbidden)
			return
		}
		r.Header.Del("X-Np-Key")
		mux.ServeHTTP(w, r)
	}), ReadHeaderTimeout: 15 * time.Second}
	go srv.Serve(ln)
	go acceptAdopt(al)
	return nil
}

var (
	peerTrMu sync.Mutex
	peerTrs  = map[string]*http.Transport{}
)

func peerTransport(sock string) *http.Transport {
	peerTrMu.Lock()
	defer peerTrMu.Unlock()
	if t, ok := peerTrs[sock]; ok {
		return t
	}
	t := &http.Transport{
		DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
			return (&net.Dialer{}).DialContext(ctx, "unix", sock)
		},
		MaxIdleConnsPerHost: 64, IdleConnTimeout: 30 * time.Second, DisableCompression: true,
	}
	peerTrs[sock] = t
	return t
}

func peerCall(sock, method, path string, in, out any, timeout time.Duration) error {
	if sock == "" {
		return errors.New("no peer engine")
	}
	var body *bytes.Reader
	if in != nil {
		b, _ := json.Marshal(in)
		body = bytes.NewReader(b)
	} else {
		body = bytes.NewReader(nil)
	}
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	req, _ := http.NewRequestWithContext(ctx, method, "http://peer"+path, body)
	req.Header.Set("X-Np-Key", curKey())
	req.Header.Set("X-Np-Peer", "1")
	resp, err := peerTransport(sock).RoundTrip(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return fmt.Errorf("peer engine answered %d", resp.StatusCode)
	}
	if out != nil {
		return json.NewDecoder(resp.Body).Decode(out)
	}
	return nil
}

// proxyToPeer: a request the previous engine still serves (an HLS segment numbered by it, a session not moved)
func proxyToPeer(w http.ResponseWriter, r *http.Request) {
	rp := &httputil.ReverseProxy{
		Director: func(q *http.Request) {
			q.URL.Scheme, q.URL.Host = "http", "peer"
			q.Header.Set("X-Np-Key", curKey())
			q.Header.Set("X-Np-Peer", "1")
		},
		Transport:    peerTransport(peerPath),
		ErrorHandler: func(w http.ResponseWriter, _ *http.Request, _ error) { http.NotFound(w, r) },
	}
	rp.ServeHTTP(w, r)
}

func fromPeer(r *http.Request) bool { return r.Header.Get("X-Np-Peer") == "1" }

/* ---------- the running engine: SIGUSR2 ---------- */

func binPath() string {
	if filepath.IsAbs(os.Args[0]) {
		return os.Args[0]
	}
	p, _ := os.Executable()
	return strings.TrimSuffix(p, " (deleted)")
}

func envWithout(keys ...string) []string {
	var out []string
	for _, e := range os.Environ() {
		k, _, _ := strings.Cut(e, "=")
		skip := false
		for _, x := range keys {
			skip = skip || k == x
		}
		if !skip {
			out = append(out, e)
		}
	}
	return out
}

// listenerFiles: copies of the listening sockets, named like listenTCP expects them
func listenerFiles() ([]*os.File, []string) {
	var files []*os.File
	var names []string
	add := func(name string, ln net.Listener) {
		if w, ok := ln.(*linkLn); ok {
			ln = w.Listener
		}
		if tl, ok := ln.(*net.TCPListener); ok {
			if f, err := tl.File(); err == nil {
				files, names = append(files, f), append(names, name)
			}
		}
	}
	for _, p := range allListeners() {
		p.mu.Lock()
		if p.ln != nil {
			add(p.name+"@:"+strconv.Itoa(p.port), p.ln)
		}
		p.mu.Unlock()
	}
	if ctrlLn != nil {
		add("ctrl@"+os.Getenv("NP_CTRL_ADDR"), ctrlLn)
	}
	return files, names
}

func startHandover() {
	if runDir == "" {
		log.Printf("handover: not available (the service has no RuntimeDirectory): run the installer's update")
		return
	}
	if draining.Load() {
		return
	}
	if peerAlive.Load() {
		// updated again within the hour: the engine before the previous one closes its last viewers first
		log.Printf("handover: the previous engine still serves viewers: closing it first")
		peerCall(peerPath, "POST", "/peer/finish", nil, nil, 5*time.Second)
		for i := 0; i < 100 && peerAlive.Load(); i++ {
			time.Sleep(100 * time.Millisecond)
		}
	}
	if !handing.CompareAndSwap(false, true) {
		return
	}
	files, names := listenerFiles()
	if f := keyPipe(); f != nil {
		files, names = append(files, f), append(names, "key")
	}
	cmd := exec.Command(binPath())
	cmd.Env = append(envWithout("NP_HANDOVER_PEER", "NP_HANDOVER_FDS"), "NP_HANDOVER_PEER="+mySock, "NP_HANDOVER_FDS="+strings.Join(names, ","))
	cmd.ExtraFiles = files
	cmd.Stdout, cmd.Stderr = os.Stdout, os.Stderr
	err := cmd.Start()
	for _, f := range files {
		f.Close()
	}
	if err != nil {
		log.Printf("handover: the new engine could not start (%v): this engine keeps serving", err)
		handing.Store(false)
		return
	}
	log.Printf("handover: new engine started (pid %d), waiting for it to take over", cmd.Process.Pid)
	exited := make(chan error, 1)
	go func() { exited <- cmd.Wait() }()
	select {
	case <-tookOver:
	case err := <-exited:
		handMu.Lock()
		if !draining.Load() {
			log.Printf("handover: the new engine stopped before taking over (%v): this engine keeps serving", err)
			handing.Store(false)
		}
		handMu.Unlock()
	case <-time.After(90 * time.Second):
		handMu.Lock()
		if !draining.Load() {
			log.Printf("handover: the new engine did not take over within 90 s: stopped, this engine keeps serving")
			cmd.Process.Kill()
			handing.Store(false)
		}
		handMu.Unlock()
	}
}

// step 1: the new engine is ready to serve; it gets the channels and HLS sessions (nothing changes here yet)
func handleTakeover(w http.ResponseWriter, r *http.Request) {
	handMu.Lock()
	defer handMu.Unlock()
	if !handing.Load() || draining.Load() {
		http.Error(w, "no handover in progress", http.StatusConflict)
		return
	}
	json.NewEncoder(w).Encode(buildSnapshot())
}

// step 2: the new engine serves on the shared sockets: stop accepting, move the viewers, drain
func handleServing(w http.ResponseWriter, r *http.Request) {
	var req struct {
		PID   int      `json:"pid"`
		Peer  string   `json:"peer"`
		Adopt string   `json:"adopt"`
		Moved []string `json:"moved"`
	}
	json.NewDecoder(r.Body).Decode(&req)
	handMu.Lock()
	if !handing.Load() || draining.Load() {
		handMu.Unlock()
		http.Error(w, "no handover in progress", http.StatusConflict)
		return
	}
	draining.Store(true)
	drainEnd.Store(time.Now().Add(drainMax).Unix())
	childSock.Store(&req.Peer)
	close(tookOver)
	handMu.Unlock()
	stopListening()
	stopBackground()
	markSessionsMoved(req.Moved)
	if c, err := net.DialUnix("unixpacket", nil, &net.UnixAddr{Name: req.Adopt, Net: "unixpacket"}); err == nil {
		adoptMu.Lock()
		adoptOut = c
		adoptMu.Unlock()
	} else {
		log.Printf("handover: viewer sockets cannot move (%v): they stay here", err)
	}
	close(handNow)
	w.Write([]byte(`{"ok":true}`))
	log.Printf("handover: pid %d serves now; this engine keeps its remaining viewers %s at most", req.PID, drainMax)
	go readyLoop()
	go drainLoop()
}

func buildSnapshot() snapshot {
	s := snapshot{PID: os.Getpid()}
	if b := lastSet.Load(); b != nil {
		s.Settings = *b
	}
	hubsMu.RLock()
	for id, h := range hubs {
		h.mu.Lock()
		c := h.cfg
		h.mu.Unlock()
		next, disc := h.seg.seqs()
		sc := snapChan{ID: id, Cfg: c, NextSeq: next, DiscSeq: disc}
		if h.status() == "online" {
			h.mu.Lock()
			if !h.upSince.IsZero() {
				sc.UpSince = h.upSince.Unix()
			}
			h.mu.Unlock()
		}
		s.Channels = append(s.Channels, sc)
	}
	hubsMu.RUnlock()
	hlsMu.Lock()
	for tok, x := range hlsByTok {
		if x.c.killed || time.Since(x.last) > 2*time.Minute {
			continue
		}
		s.Sessions = append(s.Sessions, snapSess{Token: tok, Hub: x.hub, Conn: connState(x.c)})
	}
	hlsMu.Unlock()
	return s
}

func connState(c *conn) connSt {
	connMu.Lock()
	defer connMu.Unlock()
	st := connSt{ID: c.id, Line: c.line, GraceMs: c.grace.Milliseconds(), Started: c.started.Unix(), Rs: c.rs}
	if o := localOpen[c.id]; o != nil {
		st.Open = o
	}
	return st
}

// sessions the new engine took: not counted nor reported here any more
func markSessionsMoved(toks []string) {
	hlsMu.Lock()
	var cs []*conn
	for _, t := range toks {
		if x := hlsByTok[t]; x != nil {
			x.moved = true
			cs = append(cs, x.c)
		}
	}
	hlsMu.Unlock()
	connMu.Lock()
	for _, c := range cs {
		c.moved = true
	}
	connMu.Unlock()
}

func stopListening() {
	for _, p := range allListeners() {
		p.mu.Lock()
		if p.ln != nil {
			p.ln.Close()
			p.ln = nil
		}
		if p.srv != nil {
			p.srv.SetKeepAlivesEnabled(false)
		}
		p.mu.Unlock()
	}
	if ctrlLn != nil {
		ctrlLn.Close()
	}
	upgrades.Range(func(k, v any) bool {
		v.(context.CancelFunc)()
		return true
	})
}

// the new engine records and keeps the 24/7 channels from now on
func stopBackground() {
	hubsMu.RLock()
	for _, h := range hubs {
		h.stopArchive()
	}
	hubsMu.RUnlock()
	recMu.Lock()
	rs := make([]*recorder, 0, len(running))
	for _, r := range running {
		rs = append(rs, r)
	}
	recMu.Unlock()
	for _, r := range rs {
		if h := r.h; h != nil {
			h.recMu.Lock()
			for i, x := range h.recs {
				if x == r {
					h.recs = append(h.recs[:i], h.recs[i+1:]...)
					break
				}
			}
			h.recMu.Unlock()
		}
		r.mu.Lock()
		if r.f != nil {
			r.f.Close()
			r.f = nil
		}
		r.mu.Unlock()
	}
}

// handTS moves a TS viewer to the new engine with its socket; false = keep sending from here
func handTS(rw http.ResponseWriter, r *http.Request, h *Hub, t *tsHand) bool {
	if t == nil || r.TLS != nil {
		return false
	}
	adoptMu.Lock()
	out := adoptOut
	adoptMu.Unlock()
	if out == nil {
		return false
	}
	rc := http.NewResponseController(rw)
	if rc.Flush() != nil {
		return false
	}
	nc, _, err := rc.Hijack()
	if err != nil {
		return false
	}
	defer nc.Close()
	tc, ok := nc.(*net.TCPConn)
	if !ok {
		return true
	}
	f, err := tc.File()
	if err != nil {
		return true
	}
	defer f.Close()
	h.mu.Lock()
	m := adoptMsg{Stream: h.id, Cfg: h.cfg, Chunked: r.ProtoAtLeast(1, 1), Relay: t.relay}
	h.mu.Unlock()
	if t.c != nil {
		st := connState(t.c)
		m.Conn = &st
	}
	b, _ := json.Marshal(m)
	adoptMu.Lock()
	_, _, err = out.WriteMsgUnix(b, syscall.UnixRights(int(f.Fd())), nil)
	adoptMu.Unlock()
	if err != nil {
		log.Printf("handover: viewer of stream %d not moved: %v", h.id, err)
		return true
	}
	if t.c != nil {
		connMu.Lock()
		t.c.moved = true
		connMu.Unlock()
	}
	moved.Add(1)
	return true
}

// readyLoop (draining engine): the TS viewers of a channel move once the new engine plays it from its own source, so
// they get no pause; at once when none of them can move, when the new engine cannot play it, or after moveWait
func readyLoop() {
	start := time.Now()
	for {
		hubsMu.RLock()
		hs := make([]*Hub, 0, len(hubs))
		for _, h := range hubs {
			hs = append(hs, h)
		}
		hubsMu.RUnlock()
		waiting := 0
		for _, h := range hs {
			if h.moveGo == nil {
				continue
			}
			select {
			case <-h.moveGo:
				continue
			default:
			}
			if h.movable.Load() <= 0 || time.Since(start) > moveWait || childPlays(h.id) {
				h.openMove()
				continue
			}
			waiting++
		}
		if waiting == 0 && time.Since(start) > 3*time.Second {
			return
		}
		time.Sleep(200 * time.Millisecond)
	}
}

// childPlays: the new engine plays the channel from its own source, or cannot (then the viewers move at once)
func childPlays(id int64) bool {
	p := childSock.Load()
	if p == nil {
		return true
	}
	var out struct {
		Ready  bool `json:"ready"`
		Failed bool `json:"failed"`
	}
	if peerCall(*p, "GET", fmt.Sprintf("/peer/ready/%d", id), nil, &out, 3*time.Second) != nil {
		return true
	}
	return out.Ready || out.Failed
}

// handlePeerReady (new engine): the previous engine asks whether this engine plays channel id from its own source.
// The first ask starts it here while the previous engine still serves its viewers (no relay from there).
func handlePeerReady(w http.ResponseWriter, r *http.Request) {
	id, _ := strconv.ParseInt(strings.TrimPrefix(r.URL.Path, "/peer/ready/"), 10, 64)
	h := findHub(id)
	if h == nil {
		v, ok := snapCfgs.Load(id)
		if !ok {
			w.Write([]byte(`{"failed":true}`))
			return
		}
		h = hubFor(id, v.(Content), true)
	}
	h.lastUse.Store(time.Now().Unix())
	h.mu.Lock()
	h.peerDone = true
	stop := h.relayStop
	h.mu.Unlock()
	if stop != nil && !h.ownSrc.Load() {
		stop()
	}
	fresh := h.ownSrc.Load() && time.Now().Unix()-h.lastData.Load() <= 3
	ready := fresh && (h.seg.lastKeyOff() > 0 || h.srcKind() == "audio")
	failed := !ready && h.fails.Load() > 0
	if failed && h.viewers.Load() == 0 {
		// refused while the previous engine holds it (one connection per account): the viewers move first, then this
		// engine takes the source the usual way (after the previous engine let it go)
		stopHub(id, false)
	}
	json.NewEncoder(w).Encode(map[string]bool{"ready": ready, "failed": failed})
}

// realViewers: who still needs this channel here (the new engine's relay does not count)
func realViewers(h *Hub, hls map[int64]int) int {
	return int(h.viewers.Load()-h.peerRelays.Load()) + hls[h.id]
}

// hlsDraining: HLS sessions still played here: not moved and active within 10 s, moved and still asking for
// segments numbered here within 6 s
func hlsDraining() map[int64]int {
	hlsMu.Lock()
	defer hlsMu.Unlock()
	m := map[int64]int{}
	for _, s := range hlsByTok {
		lim := 10 * time.Second
		if s.moved {
			lim = 6 * time.Second
		}
		if time.Since(s.last) < lim {
			m[s.hub]++
		}
	}
	return m
}

// the new engine asks for a channel: given at once when nobody watches it here, else after 3 s it relays it from here
func handleRelease(w http.ResponseWriter, r *http.Request) {
	id, _ := strconv.ParseInt(strings.TrimPrefix(r.URL.Path, "/peer/release/"), 10, 64)
	for end := time.Now().Add(3 * time.Second); ; time.Sleep(100 * time.Millisecond) {
		h := findHub(id)
		if h == nil {
			break
		}
		if realViewers(h, hlsDraining()) <= 0 {
			stopHub(id, false)
			break
		}
		if time.Now().After(end) {
			w.Write([]byte(`{"busy":true}`))
			return
		}
	}
	w.Write([]byte(`{"busy":false}`))
}

func handlePeerRelay(w http.ResponseWriter, r *http.Request) {
	id, _ := strconv.ParseInt(strings.TrimPrefix(r.URL.Path, "/peer/relay/"), 10, 64)
	h := findHub(id)
	if h == nil {
		http.NotFound(w, r)
		return
	}
	h.join()
	h.peerRelays.Add(1)
	defer func() { h.leave(); h.peerRelays.Add(-1) }()
	w.Header().Set("Content-Type", "video/mp2t")
	if !waitFirst(r, h, nil) {
		http.Error(w, "stream unavailable", http.StatusServiceUnavailable)
		return
	}
	w.WriteHeader(200)
	pumpTS(w, r, h, nil, nil)
}

func handlePeerStats(w http.ResponseWriter, r *http.Request) {
	streams := map[string]any{}
	hc := hlsCounts()
	hubsMu.RLock()
	for id, h := range hubs {
		streams[strconv.FormatInt(id, 10)] = h.stats(hc[id])
	}
	hubsMu.RUnlock()
	n := 0
	connMu.Lock()
	for _, c := range conns {
		if !c.moved && !c.killed {
			n++
		}
	}
	connMu.Unlock()
	json.NewEncoder(w).Encode(map[string]any{"pid": os.Getpid(), "clients": n, "out_mbps": outMbps.Load(), "streams": streams,
		"until": drainEnd.Load(), "version": engineVersion})
}

func handlePeerKill(w http.ResponseWriter, r *http.Request) {
	var ids []string
	json.NewDecoder(r.Body).Decode(&ids)
	closeConnsLocal(ids)
	w.Write([]byte(`{"ok":true}`))
}

// closed viewers of the draining engine: reported by the new one unless it serves the same connection now
func handlePeerClosed(w http.ResponseWriter, r *http.Request) {
	var items []hbItem
	json.NewDecoder(r.Body).Decode(&items)
	connMu.Lock()
	for _, it := range items {
		if _, ok := conns[it.C]; !ok {
			extraClosed = append(extraClosed, it)
		}
	}
	connMu.Unlock()
	w.Write([]byte(`{"ok":true}`))
}

// drainLoop: channels nobody watches here go to the new engine; exit once everybody left, or at the drain limit
func drainLoop() {
	quiet := 0
	for range time.Tick(time.Second) {
		if time.Now().Unix() >= drainEnd.Load() {
			finishDrain()
		}
		hc := hlsDraining()
		var idle []int64
		hubsMu.RLock()
		for id, h := range hubs {
			if realViewers(h, hc) <= 0 {
				idle = append(idle, id)
			}
		}
		left := len(hubs) - len(idle)
		hubsMu.RUnlock()
		for _, id := range idle {
			stopHub(id, false)
		}
		if left > 0 || inflight.Load() > 0 {
			quiet = 0
			continue
		}
		if quiet++; quiet >= 3 {
			log.Printf("handover: every viewer left (%d moved with their socket), this engine stops", moved.Load())
			exitDrained()
		}
	}
}

func finishDrain() {
	n := 0
	connMu.Lock()
	for _, c := range conns {
		if !c.killed && !c.moved {
			c.killed, c.kicked = true, true
			close(c.kill)
			n++
		}
	}
	connMu.Unlock()
	log.Printf("handover: drain time over, closing the %d remaining viewers (their players reconnect to the new engine)", n)
	hlsDropKilled()
	for _, p := range allListeners() {
		if p.srv != nil {
			p.srv.Close()
		}
	}
	time.Sleep(time.Second)
	exitDrained()
}

func exitDrained() {
	var closed []hbItem
	connMu.Lock()
	for id, c := range conns {
		if !c.moved && (!c.killed || c.kicked) {
			closed = append(closed, hbItem{C: id, L: c.line})
		}
	}
	connMu.Unlock()
	sendClosed(closed)
	os.Remove(mySock)
	os.Remove(myAdopt)
	os.Exit(0)
}

// sendClosed: through the new engine (it keeps a connection it serves now), else to the panel
func sendClosed(items []hbItem) {
	if len(items) == 0 {
		return
	}
	if p := childSock.Load(); p != nil && peerCall(*p, "POST", "/peer/closed", items, nil, 3*time.Second) == nil {
		return
	}
	panelPost("/internal/heartbeat", map[string]any{"alive": []hbItem{}, "closed": items}, nil)
}

/* ---------- the new engine ---------- */

// takeover: once the listening sockets are ready (not served yet), take the channels and sessions, serve, then tell
// the previous engine to stop accepting and move its viewers
func takeover() {
	var snap snapshot
	if err := peerCall(peerPath, "POST", "/peer/takeover", nil, &snap, 30*time.Second); err != nil {
		log.Printf("handover: the previous engine did not hand over (%v): exiting, it keeps serving", err)
		os.Exit(1)
	}
	keptSettings(snap.Settings, "previous engine's settings") // before any channel starts here
	cfgs := map[int64]Content{}
	for _, c := range snap.Channels {
		ps := peerSeq{next: c.NextSeq, disc: c.DiscSeq, at: time.Now()}
		if c.UpSince > 0 {
			ps.up = time.Unix(c.UpSince, 0)
		}
		peerSeqs.Store(c.ID, ps)
		snapCfgs.Store(c.ID, c.Cfg)
		cfgs[c.ID] = c.Cfg
	}
	var toks []string
	for _, s := range snap.Sessions {
		cfg, ok := cfgs[s.Hub]
		if !ok {
			continue
		}
		c := adoptConn(s.Conn, false)
		getHub(s.Hub, cfg).lastUse.Store(time.Now().Unix())
		hlsMu.Lock()
		x := &hlsSess{token: s.Token, hub: s.Hub, c: c, last: time.Now(), peer: true}
		hlsByTok[s.Token] = x
		if _, ok := hlsByCid[c.id]; !ok {
			hlsByCid[c.id] = x
		}
		hlsMu.Unlock()
		toks = append(toks, s.Token)
	}
	close(ready)
	err := peerCall(peerPath, "POST", "/peer/serving", map[string]any{"pid": os.Getpid(), "peer": mySock, "adopt": myAdopt, "moved": toks}, nil, 30*time.Second)
	if err != nil {
		log.Printf("handover: the previous engine did not confirm (%v)", err)
	}
	writeMarker()
	sdNotify(fmt.Sprintf("MAINPID=%d\nREADY=1", os.Getpid()))
	log.Printf("handover: took over from pid %d (%d channels, %d HLS sessions)", snap.PID, len(snap.Channels), len(toks))
	go watchPeer()
	time.AfterFunc(30*time.Second, func() {
		inheritMu.Lock()
		for n, f := range inherit {
			f.Close()
			delete(inherit, n)
		}
		inheritMu.Unlock()
	})
}

func watchPeer() {
	for peerAlive.Load() {
		time.Sleep(3 * time.Second)
		if _, err := os.Stat(peerPath); err != nil {
			peerAlive.Store(false)
			log.Printf("handover: the previous engine has stopped")
		}
	}
}

// peerStats: what the draining engine still serves, merged into this engine's report
func peerStats() map[string]any {
	if !peerAlive.Load() {
		return nil
	}
	var st map[string]any
	if peerCall(peerPath, "GET", "/peer/stats", nil, &st, 2*time.Second) != nil {
		return nil
	}
	return st
}

func mergePeerStats(st map[string]any, streams map[string]any) {
	p := peerStats()
	if p == nil {
		return
	}
	n, _ := p["clients"].(float64)
	if c, ok := st["clients"].(int64); ok {
		st["clients"] = c + int64(n)
	}
	if a, ok := st["out_mbps"].(float64); ok {
		b, _ := p["out_mbps"].(float64)
		st["out_mbps"] = a + b
	}
	if ps, ok := p["streams"].(map[string]any); ok {
		for id, s := range ps {
			if _, ok := streams[id]; !ok {
				streams[id] = s
			}
		}
	}
	st["previous_engine"] = map[string]any{"clients": int64(n), "until": p["until"], "version": p["version"]}
}

func adoptConn(s connSt, hold bool) *conn {
	connMu.Lock()
	defer connMu.Unlock()
	c, ok := conns[s.ID]
	if !ok || c.killed {
		c = &conn{id: s.ID, line: s.Line, kill: make(chan struct{}), grace: time.Duration(s.GraceMs) * time.Millisecond, started: time.Unix(s.Started, 0), rs: s.Rs}
		conns[s.ID] = c
	}
	if hold {
		c.refs++
	}
	c.last = time.Now()
	if s.Open != nil {
		if _, ok := localOpen[s.ID]; !ok {
			// an engine before 1.2.173 did not tell the start in the open: the viewer keeps its duration anyway
			if _, ok := s.Open["started"]; !ok && s.Started > 0 {
				s.Open["started"] = s.Started
			}
			localOpen[s.ID] = s.Open
		}
	}
	return c
}

func acceptAdopt(ln *net.UnixListener) {
	for {
		c, err := ln.AcceptUnix()
		if err != nil {
			return
		}
		go readAdopt(c)
	}
}

func readAdopt(c *net.UnixConn) {
	defer c.Close()
	buf := make([]byte, 1<<20)
	oob := make([]byte, syscall.CmsgSpace(4*4))
	for {
		n, oobn, _, _, err := c.ReadMsgUnix(buf, oob)
		if err != nil {
			return
		}
		var fds []int
		if msgs, err := syscall.ParseSocketControlMessage(oob[:oobn]); err == nil {
			for _, m := range msgs {
				if f, err := syscall.ParseUnixRights(&m); err == nil {
					fds = append(fds, f...)
				}
			}
		}
		var m adoptMsg
		if len(fds) != 1 || json.Unmarshal(buf[:n], &m) != nil {
			for _, fd := range fds {
				syscall.Close(fd)
			}
			continue
		}
		f := os.NewFile(uintptr(fds[0]), "viewer")
		nc, err := net.FileConn(f)
		f.Close()
		if err != nil {
			continue
		}
		go adoptTS(m, nc)
	}
}

// adoptTS: a TS viewer of the previous engine, on its own socket: same channel, from the latest keyframe
func adoptTS(m adoptMsg, nc net.Conn) {
	rw := &rawResp{c: nc, chunked: m.Chunked}
	defer rw.end()
	var kill <-chan struct{}
	var c *conn
	if m.Conn != nil {
		c = adoptConn(*m.Conn, true)
		defer c.release()
		kill = c.kill
	}
	h := getHub(m.Stream, m.Cfg)
	h.lastUse.Store(time.Now().Unix())
	select { // waiting before a new attempt: a viewer is here now
	case h.kick <- struct{}{}:
	default:
	}
	h.join()
	defer h.leave()
	if m.Relay {
		h.relays.Add(1)
		defer h.relays.Add(-1)
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go func() {
		b := make([]byte, 512)
		for {
			if _, err := nc.Read(b); err != nil {
				cancel()
				return
			}
		}
	}()
	r := (&http.Request{ProtoMajor: 1, ProtoMinor: 1, Header: http.Header{}}).WithContext(ctx)
	if !m.Chunked {
		r.ProtoMinor = 0
	}
	if !waitFirst(r, h, kill) {
		return
	}
	pumpTS(rw, r, h, kill, &tsHand{c: c, relay: m.Relay, latest: true})
}

// rawResp: the HTTP response of a viewer that came with its socket (headers were sent by the previous engine)
type rawResp struct {
	c       net.Conn
	chunked bool
	hdr     http.Header
	done    bool
}

func (w *rawResp) Header() http.Header {
	if w.hdr == nil {
		w.hdr = http.Header{}
	}
	return w.hdr
}

func (w *rawResp) WriteHeader(int) {}

func (w *rawResp) Write(p []byte) (int, error) {
	if !w.chunked || len(p) == 0 {
		return w.c.Write(p)
	}
	bufs := net.Buffers{[]byte(strconv.FormatInt(int64(len(p)), 16) + "\r\n"), p, []byte("\r\n")}
	if _, err := bufs.WriteTo(w.c); err != nil {
		return 0, err
	}
	return len(p), nil
}

func (w *rawResp) SetWriteDeadline(t time.Time) error { return w.c.SetWriteDeadline(t) }
func (w *rawResp) Flush()                             {}

func (w *rawResp) Hijack() (net.Conn, *bufio.ReadWriter, error) {
	w.done = true
	return w.c, nil, nil
}

func (w *rawResp) end() {
	if w.done {
		return
	}
	if w.chunked {
		w.c.SetWriteDeadline(time.Now().Add(time.Second))
		w.c.Write([]byte("0\r\n\r\n"))
	}
	w.c.Close()
}

// peerFirst: the previous engine may still hold this channel's source (network source, not DASH)
func (h *Hub) peerFirst() bool {
	if !peerAlive.Load() {
		return false
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	l := h.cfg.srcList()
	return !h.peerDone && h.cfg.Relay == "" && h.cfg.Type != "created" && len(l) > 0 && !isDASH(l[0])
}

// peerRelease: true while the previous engine still has viewers on it (then relay it from there)
func peerRelease(id int64) bool {
	var out struct {
		Busy bool `json:"busy"`
	}
	if peerCall(peerPath, "POST", fmt.Sprintf("/peer/release/%d", id), nil, &out, 6*time.Second) != nil {
		return false
	}
	return out.Busy
}

func (h *Hub) pullPeer(ctx context.Context) {
	rctx, cancel := context.WithCancel(ctx)
	defer cancel()
	req, _ := http.NewRequestWithContext(rctx, "GET", fmt.Sprintf("http://peer/peer/relay/%d", h.id), nil)
	req.Header.Set("X-Np-Key", curKey())
	resp, err := peerTransport(peerPath).RoundTrip(req)
	if err != nil {
		return
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return
	}
	h.kind.Store("ts")
	h.seg.reset()
	h.ownSrc.Store(false)
	h.copyTS(rctx, cancel, resp.Body, func() {
		h.mu.Lock()
		h.tries, h.lastErr = 0, ""
		h.markUp()
		h.lastKind, h.failFrom = "", time.Time{}
		h.mu.Unlock()
	})
}
