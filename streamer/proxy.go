// Proxy servers (like XUI / XC_VM): a small VPS in front of the main server or load balancers. Viewers of a server with
// "enable proxy", or of an anti-block region (Proxies > Regions), are sent to a proxy; the proxy forwards /<segment>/<path> to
// the server the segment names. An HTTP(S) relay of a region (Nginx, CDN) forwards /np-r/<token>/<path> to its server as is:
// the token, signed by the panel, gives the viewer's address.
package main

import (
	"bytes"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httputil"
	"net/url"
	"os"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

var (
	isProxy     = os.Getenv("NP_ROLE") == "proxy"
	proxyMu     sync.RWMutex
	proxyByIP   = map[string]proxyNode{}
	hideSelf    atomic.Bool
	hideCC      = map[string]bool{} // anti-block regions turned on: their viewers are handed out by the panel
	ccOf        = viewerCC
	routes      = map[string]*upstream{}
	routesByLB  = map[int64]*upstream{}
	proxyExit   string // SOCKS5 / HTTP proxy this VPS proxy reaches the servers through ("" = straight)
	proxyActive atomic.Int64
)

type proxyNode struct {
	ID      int64
	Parents []int64
	FP      string // its link certificate: requests from it must come over TLS with it
}

type upstream struct {
	base   string
	plain  string // http:// address of the server when reached over the encrypted link
	prefix string
	rp     *httputil.ReverseProxy
}

// proxies message from the panel: every proxy (trusted for the viewer IP header), whether this server hides behind
// its proxies, and on a proxy its routes to the parents
func setProxies(raw json.RawMessage) {
	var v struct {
		List []struct {
			ID      int64   `json:"id"`
			IP      string  `json:"ip"`
			Parents []int64 `json:"parents"`
			FP      string  `json:"fp"`
		} `json:"list"`
		Hide   bool     `json:"hide"`
		HideCC []string `json:"hide_cc"`
		Routes []struct {
			Seg string `json:"seg"`
			URL string `json:"url"`
			ID  int64  `json:"id"`
			Pin string `json:"pin"`
		} `json:"routes"`
		GwPub string   `json:"gw_pub"`
		Fw    []string `json:"fw"`
		Ports *struct {
			HTTP       int   `json:"http"`
			HTTPS      int   `json:"https"`
			ExtraHTTP  []int `json:"extra_http"`
			ExtraHTTPS []int `json:"extra_https"`
		} `json:"ports"`
		Panel string   `json:"panel"`
		Exit  string   `json:"exit"`
		Hubs  []hubDef `json:"hubs"`
	}
	if json.Unmarshal(raw, &v) != nil {
		return
	}
	if v.Ports != nil {
		go applyPorts(v.Ports.HTTP, v.Ports.HTTPS, v.Ports.ExtraHTTP, v.Ports.ExtraHTTPS)
		go applyEdgeFirewall(v.Fw, append([]int{v.Ports.HTTP, v.Ports.HTTPS}, append(v.Ports.ExtraHTTP, v.Ports.ExtraHTTPS...)...))
	}
	setGatewayKey(v.GwPub)
	movePanel(v.Panel)
	setHubs(v.Hubs)
	m := map[string]proxyNode{}
	for _, p := range v.List {
		m[p.IP] = proxyNode{p.ID, p.Parents, p.FP}
	}
	proxyMu.Lock()
	defer proxyMu.Unlock()
	proxyByIP = m
	hideSelf.Store(v.Hide)
	hideCC = map[string]bool{}
	for _, c := range v.HideCC {
		hideCC[strings.ToUpper(c)] = true
	}
	if !isProxy {
		return
	}
	next := map[string]*upstream{}
	byLB := map[int64]*upstream{}
	same := v.Exit == proxyExit
	proxyExit = v.Exit
	tr := exitTransport(v.Exit)
	for _, r := range v.Routes {
		base, rtr, plain := r.URL, tr, ""
		// over the encrypted link (TLS 1.3, both certificates pinned) once both sides have one
		if r.Pin != "" && linkState().cert != nil && strings.HasPrefix(base, "http://") {
			plain, base = base, "https://"+strings.TrimPrefix(base, "http://")
			rtr = linkTransport(r.Pin)
			if v.Exit != "" {
				rtr = rtr.Clone()
				rtr.Proxy = exitTransport(v.Exit).Proxy
			}
		}
		if u, ok := routes[r.Seg]; ok && u.base == base && same {
			next[r.Seg] = u
		} else if u, err := newUpstream(r.Seg, base, rtr); err == nil {
			u.plain = plain
			next[r.Seg] = u
		}
		if u := next[r.Seg]; u != nil && r.ID > 0 {
			byLB[r.ID] = u
		}
	}
	routes, routesByLB = next, byLB
	log.Printf("proxy routes: %d server(s)%s", len(next), map[bool]string{true: ", through the exit proxy", false: ""}[v.Exit != ""])
}

// the panel hands this viewer out (enable proxy: everyone; an anti-block region turned on: its countries); the others
// are served here from the local copy
func hiddenFor(ip string) bool {
	if hideSelf.Load() {
		return true
	}
	proxyMu.RLock()
	n := len(hideCC)
	proxyMu.RUnlock()
	if n == 0 {
		return false
	}
	cc := strings.ToUpper(ccOf(ip))
	proxyMu.RLock()
	defer proxyMu.RUnlock()
	return hideCC[cc]
}

type relayKey struct{}

type relayHit struct {
	ip string
	id int64
}

// <base64url(expiry|relay id|viewer ip)>.<hmac>, signed with this server's key
func relayToken(tok string, now time.Time) (relayHit, bool) {
	p, mac, ok := strings.Cut(tok, ".")
	if !ok {
		return relayHit{}, false
	}
	m := hmac.New(sha256.New, []byte(curKey()))
	m.Write([]byte("np relay:" + p))
	if !hmac.Equal([]byte(mac), []byte(hex.EncodeToString(m.Sum(nil))[:32])) {
		return relayHit{}, false
	}
	raw, err := base64.RawURLEncoding.DecodeString(p)
	if err != nil {
		return relayHit{}, false
	}
	f := strings.SplitN(string(raw), "|", 3)
	if len(f) != 3 {
		return relayHit{}, false
	}
	exp, e1 := strconv.ParseInt(f[0], 10, 64)
	id, e2 := strconv.ParseInt(f[1], 10, 64)
	if e1 != nil || e2 != nil || id <= 0 || exp < now.Unix() || net.ParseIP(f[2]) == nil {
		return relayHit{}, false
	}
	return relayHit{f[2], id}, true
}

// a relay is told to the panel as -id (a proxy as its id)
func viaOf(r *http.Request) int64 {
	if h, ok := r.Context().Value(relayKey{}).(relayHit); ok {
		return -h.id
	}
	return gatewayOf(r)
}

var proxyTransport = &http.Transport{
	DialContext:           (&net.Dialer{Timeout: 5 * time.Second, KeepAlive: 30 * time.Second}).DialContext,
	MaxIdleConns:          4096,
	MaxIdleConnsPerHost:   2048,
	IdleConnTimeout:       90 * time.Second,
	ResponseHeaderTimeout: 60 * time.Second,
	DisableCompression:    true,
	ReadBufferSize:        64 << 10,
	WriteBufferSize:       16 << 10,
}

// the servers reached through a SOCKS5 / HTTP proxy (socks5:// or http:// URL); a bad one: straight
func exitTransport(exit string) *http.Transport {
	if exit == "" {
		return proxyTransport
	}
	u, err := url.Parse(exit)
	if err != nil || (u.Scheme != "socks5" && u.Scheme != "socks5h" && u.Scheme != "http" && u.Scheme != "https") {
		log.Printf("exit proxy ignored: not a socks5:// or http:// address")
		return proxyTransport
	}
	tr := proxyTransport.Clone()
	tr.Proxy = http.ProxyURL(u)
	return tr
}

func newUpstream(seg, base string, tr *http.Transport) (*upstream, error) {
	u, err := url.Parse(base)
	if err != nil {
		return nil, err
	}
	up := &upstream{base: strings.TrimRight(base, "/"), prefix: "/" + seg}
	up.rp = &httputil.ReverseProxy{
		Rewrite: func(pr *httputil.ProxyRequest) {
			pr.SetURL(u)
			pr.Out.Header.Set("X-Np-Viewer", clientIP(pr.In))
			pr.Out.Header.Del("X-Np-Key")
		},
		FlushInterval:  -1,
		Transport:      tr,
		BufferPool:     proxyBufs{},
		ModifyResponse: up.fixResponse,
		ErrorHandler: func(w http.ResponseWriter, r *http.Request, err error) {
			if r.Context().Err() == nil {
				http.Error(w, "server unavailable", http.StatusBadGateway)
			}
		},
	}
	return up, nil
}

// keep the viewer on the proxy: redirects and playlist entries that point to the parent get the route prefix
func (up *upstream) fixResponse(res *http.Response) error {
	pre := up.prefixFor(res.Request)
	if loc := res.Header.Get("Location"); loc != "" {
		res.Header.Set("Location", up.refP(loc, pre))
	}
	for _, h := range []string{"Server", "X-Np-Node", "X-Np-Server"} {
		res.Header.Del(h)
	}
	ct := strings.ToLower(res.Header.Get("Content-Type"))
	dash := strings.Contains(ct, "dash+xml") || strings.HasSuffix(res.Request.URL.Path, ".mpd")
	if !dash && !strings.Contains(ct, "mpegurl") && !strings.HasSuffix(res.Request.URL.Path, ".m3u8") {
		return nil
	}
	b, err := io.ReadAll(io.LimitReader(res.Body, 16<<20))
	res.Body.Close()
	if err != nil {
		return err
	}
	if dash {
		b = up.mpd(b, pre)
	} else {
		b = (&upstream{base: up.base, plain: up.plain, prefix: pre}).playlist(b)
	}
	res.Body = io.NopCloser(bytes.NewReader(b))
	res.ContentLength = int64(len(b))
	res.Header.Set("Content-Length", strconv.Itoa(len(b)))
	return nil
}

func (up *upstream) ref(u string) string { return up.refP(u, up.prefix) }

func (up *upstream) refP(u, prefix string) string {
	switch {
	case strings.HasPrefix(u, "//"):
		return u
	case strings.HasPrefix(u, "/"):
		return prefix + u
	case strings.HasPrefix(u, up.base+"/"):
		return prefix + strings.TrimPrefix(u, up.base)
	case up.plain != "" && strings.HasPrefix(u, up.plain+"/"):
		return prefix + strings.TrimPrefix(u, up.plain)
	case strings.HasPrefix(u, "http://") || strings.HasPrefix(u, "https://"):
		if o := otherRoute(u); o != "" {
			return o
		}
	}
	return u
}

var uriAttr = regexp.MustCompile(`URI="([^"]*)"`)

func (up *upstream) playlist(b []byte) []byte {
	lines := strings.Split(string(b), "\n")
	for i, l := range lines {
		t := strings.TrimRight(l, "\r")
		switch {
		case t == "":
		case strings.HasPrefix(t, "#"):
			if strings.Contains(t, `URI="`) {
				lines[i] = uriAttr.ReplaceAllStringFunc(l, func(m string) string { return `URI="` + up.ref(m[5:len(m)-1]) + `"` })
			}
		default:
			lines[i] = up.ref(t) + l[len(t):]
		}
	}
	return []byte(strings.Join(lines, "\n"))
}

type proxyBufs struct{}

var proxyBufPool = sync.Pool{New: func() any { return make([]byte, 64<<10) }}

func (proxyBufs) Get() []byte  { return proxyBufPool.Get().([]byte) }
func (proxyBufs) Put(b []byte) { proxyBufPool.Put(b) } //nolint:staticcheck

// counts the bytes sent and drops a viewer that stops reading
type proxyWriter struct {
	http.ResponseWriter
	rc *http.ResponseController
}

func (w *proxyWriter) Write(b []byte) (int, error) {
	w.rc.SetWriteDeadline(time.Now().Add(30 * time.Second))
	n, err := w.ResponseWriter.Write(b)
	bytesOut.Add(int64(n))
	return n, err
}

func (w *proxyWriter) FlushError() error           { return w.rc.Flush() }
func (w *proxyWriter) Unwrap() http.ResponseWriter { return w.ResponseWriter }

func serveProxy(w http.ResponseWriter, r *http.Request) {
	seg, rest, _ := strings.Cut(strings.TrimPrefix(r.URL.Path, "/"), "/")
	var up *upstream
	pre := ""
	if seg == "t" {
		tok, r2, _ := strings.Cut(rest, "/")
		if t, ok := gatewayToken(tok, time.Now()); ok {
			proxyMu.RLock()
			up = routesByLB[t.lb]
			proxyMu.RUnlock()
			pre, rest = "/t/"+tok, r2
		} else {
			http.Error(w, "link expired: open the channel again", http.StatusForbidden)
			return
		}
	} else {
		proxyMu.RLock()
		up = routes[seg]
		proxyMu.RUnlock()
	}
	if up == nil || rest == "" {
		http.NotFound(w, r)
		return
	}
	ip := clientIP(r)
	if wafStop(w, r, ip) {
		return
	}
	if isBanned(ip) || blocked(r) {
		http.Error(w, "forbidden", http.StatusForbidden)
		return
	}
	if !floodOK(ip) {
		http.Error(w, "too many requests", http.StatusTooManyRequests)
		return
	}
	proxyActive.Add(1)
	defer proxyActive.Add(-1)
	r.URL.Path, r.URL.RawPath = "/"+rest, ""
	if pre != "" {
		r = withPrefix(r, pre)
	}
	up.rp.ServeHTTP(&proxyWriter{ResponseWriter: w, rc: http.NewResponseController(w)}, r)
}

// proxy role: no channels, no local copy; only the link to the panel (routes, bans, heartbeats) and the forwarding
func runProxy() {
	outMbps.Store(0.0)
	loadSettings()
	go settingsLoop()
	go syncLoop()
	go heartbeatLoop()
	go rateLoop()
	go cfLoop()
	go floodJanitor()
	go secFlusher()
	edgeHTTP.name = "proxy"
	initEdge(http.HandlerFunc(serveProxy))
	serveEdge()
}
