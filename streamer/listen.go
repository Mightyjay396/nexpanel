// Ports chosen in the panel (Edit server, like XC_VM): a new port opens first, then the old listener closes.
// Only the listener closes, never the connections: viewers already watching keep playing.
package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

type portListener struct {
	mu    sync.Mutex
	name  string
	tls   bool
	ready bool // TLS: a certificate is loaded
	want  int
	port  int
	ln    net.Listener
	err   string
	srv   *http.Server
}

var (
	edgeHTTP  = &portListener{name: "edge", ready: true}
	edgeTLS   = &portListener{name: "tls edge", tls: true}
	panelBase atomic.Pointer[string]
	panelMove atomic.Bool
)

// set records the wanted port and opens it when possible (TLS: once a certificate exists); 0 closes the listener
func (p *portListener) set(port int) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.want = port
	return p.apply()
}

func (p *portListener) start() error {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.ready = true
	return p.apply()
}

func (p *portListener) apply() error {
	if p.srv == nil || !p.ready || draining.Load() || p.want == p.port && (p.ln != nil || p.want == 0) {
		return nil
	}
	if p.want <= 0 {
		if p.ln != nil {
			p.ln.Close()
		}
		p.ln, p.port, p.err = nil, 0, ""
		return nil
	}
	ln, err := listenTCP(p.name, ":"+strconv.Itoa(p.want))
	if err != nil {
		p.err = portErr(p.want, err)
		log.Printf("%s: %s", p.name, p.err)
		return errors.New(p.err)
	}
	if !p.tls {
		ln = linkListener(ln)
	}
	old := p.ln
	p.ln, p.port, p.err = ln, p.want, ""
	go func(srv *http.Server, ln net.Listener, tls bool) {
		<-ready // a new engine serves once the previous one hands over
		var err error
		if tls {
			err = srv.ServeTLS(ln, "", "")
		} else {
			err = srv.Serve(ln)
		}
		if err != nil && !errors.Is(err, net.ErrClosed) && !errors.Is(err, http.ErrServerClosed) {
			log.Printf("listener %s: %v", ln.Addr(), err)
		}
	}(p.srv, ln, p.tls)
	if old != nil {
		old.Close()
	}
	log.Printf("%s on :%d", p.name, p.want)
	go savePorts()
	return nil
}

func portErr(port int, err error) string {
	s := err.Error()
	switch {
	case strings.Contains(s, "permission denied"):
		return fmt.Sprintf("port %d could not be opened: ports below 1024 need the CAP_NET_BIND_SERVICE capability (run the installer's update)", port)
	case strings.Contains(s, "address already in use"):
		return fmt.Sprintf("port %d is already used by another program on this server", port)
	}
	return fmt.Sprintf("port %d could not be opened: %v", port, err)
}

func (p *portListener) state() (want, port int, err string) {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.want, p.port, p.err
}

// port kept for the next start: the open one (a port that failed to open is not kept), else the wanted one (TLS before its certificate)
func (p *portListener) saved() int {
	want, port, _ := p.state()
	if port > 0 {
		return port
	}
	return want
}

// ports reported with each heartbeat (the panel sends viewers to the ports really open)
func portStats() map[string]any {
	wh, h, eh := edgeHTTP.state()
	ws, s, es := edgeTLS.state()
	xh, xhe := extraHTTP.open()
	xs, xse := extraTLS.open()
	m := map[string]any{"http": h, "https": s, "want_http": wh, "want_https": ws, "extra_http": xh, "extra_https": xs}
	if e := strings.TrimSpace(strings.Join(append([]string{eh, es}, append(xhe, xse...)...), " ")); e != "" {
		m["error"] = e
	}
	return m
}

// Extra ports (Edit server > Extra HTTP / HTTPS ports, GitHub #15): the same server answers on more ports than its main ones
type portGroup struct {
	mu   sync.Mutex
	base *portListener
	ls   map[int]*portListener
}

var (
	extraHTTP = &portGroup{base: edgeHTTP, ls: map[int]*portListener{}}
	extraTLS  = &portGroup{base: edgeTLS, ls: map[int]*portListener{}}
	applyMu   sync.Mutex
)

// drop closes the extra ports no longer wanted (only the listeners: viewers on them keep playing)
func (g *portGroup) drop(ports []int) {
	g.mu.Lock()
	defer g.mu.Unlock()
	for p, l := range g.ls {
		if !slices.Contains(ports, p) {
			l.set(0)
			delete(g.ls, p)
		}
	}
}

// add opens the wanted extra ports, on the main port's server (an HTTPS one once a certificate is loaded); a port that
// failed to open is tried again
func (g *portGroup) add(ports []int) {
	g.mu.Lock()
	defer g.mu.Unlock()
	for _, p := range ports {
		if p <= 0 || p > 65535 {
			continue
		}
		l := g.ls[p]
		if l == nil {
			g.base.mu.Lock()
			l = &portListener{name: g.base.name, tls: g.base.tls, ready: g.base.ready, srv: g.base.srv}
			g.base.mu.Unlock()
			g.ls[p] = l
		}
		l.set(p)
	}
}

func (g *portGroup) start() {
	g.mu.Lock()
	defer g.mu.Unlock()
	for _, l := range g.ls {
		l.start()
	}
}

// open: the extra ports really open, sorted, and the errors of the others
func (g *portGroup) open() ([]int, []string) {
	g.mu.Lock()
	defer g.mu.Unlock()
	out, errs := []int{}, []string{}
	for _, l := range g.ls {
		if _, port, e := l.state(); port > 0 {
			out = append(out, port)
		} else if e != "" {
			errs = append(errs, e)
		}
	}
	slices.Sort(out)
	slices.Sort(errs)
	return out, errs
}

// saved: the extra ports kept for the next start
func (g *portGroup) saved() []int {
	g.mu.Lock()
	defer g.mu.Unlock()
	out := []int{}
	for p := range g.ls {
		out = append(out, p)
	}
	slices.Sort(out)
	return out
}

// every listener (main and extra ports): handed over to the next engine, closed by a drain
func allListeners() []*portListener {
	out := []*portListener{edgeHTTP, edgeTLS}
	for _, g := range []*portGroup{extraHTTP, extraTLS} {
		g.mu.Lock()
		for _, l := range g.ls {
			out = append(out, l)
		}
		g.mu.Unlock()
	}
	return out
}

type savedPorts struct {
	HTTP       int    `json:"http"`
	HTTPS      int    `json:"https"`
	ExtraHTTP  []int  `json:"extra_http,omitempty"`
	ExtraHTTPS []int  `json:"extra_https,omitempty"`
	Panel      string `json:"panel,omitempty"`
}

func portsFile() string { return filepath.Join(filepath.Dir(replicaFile()), "ports.json") }

var saveMu sync.Mutex

func savePorts() {
	saveMu.Lock()
	defer saveMu.Unlock()
	s := savedPorts{HTTP: edgeHTTP.saved(), HTTPS: edgeTLS.saved(), ExtraHTTP: extraHTTP.saved(), ExtraHTTPS: extraTLS.saved()}
	if nodeID != 1 {
		s.Panel = panelAddr()
	}
	if b, err := json.Marshal(s); err == nil {
		_ = writeAtomic(portsFile(), b, 0o600)
	}
}

// boot ports: the last ones chosen in the panel, else the installation's
func bootPorts() savedPorts {
	s := savedPorts{HTTP: envInt("NP_EDGE_PORT", 0), HTTPS: envInt("NP_TLS_PORT", 0)}
	if s.HTTPS == 0 && isLB {
		s.HTTPS, _ = strconv.Atoi(sslGet().Port)
	}
	if b, err := os.ReadFile(portsFile()); err == nil {
		var f savedPorts
		if json.Unmarshal(b, &f) == nil {
			if f.HTTP > 0 {
				s.HTTP = f.HTTP
			}
			if f.HTTPS > 0 {
				s.HTTPS = f.HTTPS
			}
			s.ExtraHTTP, s.ExtraHTTPS = f.ExtraHTTP, f.ExtraHTTPS
			s.Panel = f.Panel
		}
	}
	return s
}

// useSavedPanel: the main server's address last chosen in the panel, before the first request to it (the settings at
// start went to the installation's address, refused once the main's port was moved)
func useSavedPanel() {
	if b := bootPorts(); b.Panel != "" && nodeID != 1 {
		panelBase.Store(&b.Panel)
	}
}

func initEdge(h http.Handler) {
	edgeHTTP.srv, edgeTLS.srv = newEdgeServer(h), newEdgeServer(h)
	edgeHTTP.srv.ConnContext = func(ctx context.Context, c net.Conn) context.Context { return linkConnCtx(viewerConnCtx(ctx, c), c) }
	edgeHTTP.srv.ErrorLog = log.New(quietLog{}, "", log.LstdFlags)
	tlsConfig(edgeTLS.srv)
}

// serveEdge opens the ports and blocks; a saved HTTP port that cannot open falls back to the installation's
func serveEdge() {
	b := bootPorts()
	edgeTLS.set(b.HTTPS)
	if err := edgeHTTP.set(b.HTTP); err != nil {
		env := envInt("NP_EDGE_PORT", 0)
		if env == 0 || env == b.HTTP || edgeHTTP.set(env) != nil {
			log.Fatal(err)
		}
	}
	extraHTTP.add(b.ExtraHTTP)
	if !isProxy {
		extraTLS.add(b.ExtraHTTPS)
	}
	if peerPath != "" {
		go takeover()
	}
	select {}
}

func newEdgeServer(h http.Handler) *http.Server {
	return &http.Server{Handler: h, ReadHeaderTimeout: 15 * time.Second, IdleTimeout: 120 * time.Second, ConnContext: viewerConnCtx}
}

// applyPorts: ports pushed by the panel (Edit server); the extra ports that go are closed first and the new ones opened
// last, so a port can move between the main and the extra ones
func applyPorts(h, s int, xh, xs []int) {
	applyMu.Lock()
	defer applyMu.Unlock()
	if isProxy {
		xh, xs = nil, nil
	}
	extraHTTP.drop(xh)
	extraTLS.drop(xs)
	if h > 0 {
		edgeHTTP.set(h)
	}
	if !isProxy && s >= 0 {
		edgeTLS.set(s)
	}
	extraHTTP.add(xh)
	extraTLS.add(xs)
	go savePorts()
}

// Let's Encrypt HTTP-01 answers when this engine owns port 80: tokens of the engine's own request (load balancer),
// else files written by the certificate tool into NP_ACME_WEBROOT (main server)
const acmePrefix = "/.well-known/acme-challenge/"

var acmeTokens sync.Map

func serveACME(w http.ResponseWriter, r *http.Request) {
	if v, ok := acmeTokens.Load(r.URL.Path); ok {
		w.Write([]byte(v.(string)))
		return
	}
	tok := strings.TrimPrefix(r.URL.Path, acmePrefix)
	root := os.Getenv("NP_ACME_WEBROOT")
	if root != "" && tok != "" && strings.Trim(tok, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_") == "" {
		if b, err := os.ReadFile(filepath.Join(root, ".well-known", "acme-challenge", tok)); err == nil {
			w.Write(b)
			return
		}
	}
	http.NotFound(w, r)
}

// panel address of a load balancer / proxy (the main server's port can change in the panel)
func panelAddr() string {
	if p := panelBase.Load(); p != nil {
		return *p
	}
	return panelURL
}

// a new main server address is used once it answers (a port that failed to open on the main never cuts the link)
func movePanel(u string) {
	if nodeID == 1 || u == "" || u == panelAddr() || !panelMove.CompareAndSwap(false, true) {
		return
	}
	go func() {
		defer panelMove.Store(false)
		c := panelHTTP(&http.Client{Timeout: 5 * time.Second})
		probe := u
		if lbLink() {
			probe = strings.Replace(u, "http://", "https://", 1)
		}
		for i := 0; i < 36; i++ {
			req, _ := http.NewRequest("GET", probe+"/internal/settings", nil)
			req.Header.Set("X-Np-Key", curKey())
			if resp, err := c.Do(req); err == nil {
				resp.Body.Close()
				if resp.StatusCode == 200 {
					panelBase.Store(&u)
					log.Printf("main server address now %s", u)
					savePorts()
					return
				}
			}
			time.Sleep(5 * time.Second)
		}
		log.Printf("main server address %s does not answer, keeping %s", u, panelAddr())
	}()
}
