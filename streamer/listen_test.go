package main

import (
	"bufio"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"slices"
	"strings"
	"testing"
	"time"
)

func freePort(t *testing.T) int {
	ln, err := net.Listen("tcp", ":0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	return ln.Addr().(*net.TCPAddr).Port
}

// a port change keeps the viewers already connected, new viewers use the new port, a busy port keeps the old one
func TestPortChangeKeepsViewers(t *testing.T) {
	t.Setenv("NP_ARCHIVE_DIR", t.TempDir()+"/archive")
	stream := make(chan struct{})
	p := &portListener{name: "test", ready: true, srv: newEdgeServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/live" {
			w.Write([]byte("first\n"))
			w.(http.Flusher).Flush()
			<-stream
			w.Write([]byte("second\n"))
			return
		}
		w.Write([]byte("ok"))
	}))}
	a, b := freePort(t), freePort(t)
	if err := p.set(a); err != nil {
		t.Fatal(err)
	}
	resp, err := http.Get(fmt.Sprintf("http://127.0.0.1:%d/live", a))
	if err != nil {
		t.Fatal(err)
	}
	rd := bufio.NewReader(resp.Body)
	if l, _ := rd.ReadString('\n'); l != "first\n" {
		t.Fatalf("first line %q", l)
	}
	if err := p.set(b); err != nil {
		t.Fatal(err)
	}
	// our server no longer answers there (the freed port may be taken meanwhile by another test's listener)
	if r, err := (&http.Client{Timeout: time.Second}).Get(fmt.Sprintf("http://127.0.0.1:%d/", a)); err == nil {
		body, _ := io.ReadAll(r.Body)
		r.Body.Close()
		if string(body) == "ok" {
			t.Fatal("old port still accepts new connections")
		}
	}
	r2, err := http.Get(fmt.Sprintf("http://127.0.0.1:%d/", b))
	if err != nil {
		t.Fatal(err)
	}
	body, _ := io.ReadAll(r2.Body)
	r2.Body.Close()
	if string(body) != "ok" {
		t.Fatalf("new port answered %q", body)
	}
	close(stream)
	if l, _ := rd.ReadString('\n'); l != "second\n" {
		t.Fatalf("viewer on the old port was cut: %q", l)
	}
	resp.Body.Close()

	busy, _ := net.Listen("tcp", ":0")
	defer busy.Close()
	bp := busy.Addr().(*net.TCPAddr).Port
	if err := p.set(bp); err == nil || !strings.Contains(err.Error(), "already used") {
		t.Fatalf("busy port: %v", err)
	}
	if _, port, e := p.state(); port != b || e == "" {
		t.Fatalf("after a failed change: port %d err %q", port, e)
	}
	if c, err := net.DialTimeout("tcp", fmt.Sprintf("127.0.0.1:%d", b), time.Second); err != nil {
		t.Fatal("previous port closed after a failed change")
	} else {
		c.Close()
	}
	p.set(0)
	if _, port, _ := p.state(); port != 0 {
		t.Fatal("port 0 must close the listener")
	}
}

func TestACMEFromWebroot(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("NP_ACME_WEBROOT", dir)
	if err := writeAtomic(dir+"/.well-known/acme-challenge/tok_1-A", []byte("answer"), 0o644); err != nil {
		t.Fatal(err)
	}
	for path, want := range map[string]int{acmePrefix + "tok_1-A": 200, acmePrefix + "..%2fx": 404, acmePrefix + "nope": 404} {
		w := httptest.NewRecorder()
		serveACME(w, httptest.NewRequest("GET", "http://x"+path, nil))
		if w.Code != want {
			t.Fatalf("%s: %d, want %d", path, w.Code, want)
		}
	}
	acmeTokens.Store(acmePrefix+"mem", "m")
	w := httptest.NewRecorder()
	serveACME(w, httptest.NewRequest("GET", "http://x"+acmePrefix+"mem", nil))
	if w.Body.String() != "m" {
		t.Fatalf("in-memory token: %q", w.Body.String())
	}
}

// a former XC VM load balancer keeps XC's certbot folder: once this engine owns port 80 it answers itself
func TestACMERootXCLeftover(t *testing.T) {
	old := xcWebroot
	defer func() { xcWebroot = old }()
	xcWebroot = t.TempDir()
	if err := os.MkdirAll(xcWebroot+"/.well-known/acme-challenge", 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("NP_ACME_WEBROOT", "")
	if r := challengeRoot(80); r != "" {
		t.Fatalf("engine on port 80 must answer itself, got %q", r)
	}
	if r := challengeRoot(0); r != xcWebroot {
		t.Fatalf("XC VM still on port 80: want its folder, got %q", r)
	}
	t.Setenv("NP_ACME_WEBROOT", "/var/lib/x")
	if r := challengeRoot(80); r != "/var/lib/x" {
		t.Fatalf("main server: want NP_ACME_WEBROOT, got %q", r)
	}
}

// GitHub #15: extra ports answer like the main one, a dropped one closes, a port can move from the extras to the main
func TestExtraPorts(t *testing.T) {
	t.Setenv("NP_ARCHIVE_DIR", t.TempDir()+"/archive")
	srv := newEdgeServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { w.Write([]byte("ok")) }))
	base := &portListener{name: "edge", ready: true, srv: srv}
	g := &portGroup{base: base, ls: map[int]*portListener{}}
	get := func(p int) string {
		c := &http.Client{Timeout: time.Second, Transport: &http.Transport{DisableKeepAlives: true}}
		r, err := c.Get(fmt.Sprintf("http://127.0.0.1:%d/", p))
		if err != nil {
			return ""
		}
		defer r.Body.Close()
		b, _ := io.ReadAll(r.Body)
		return string(b)
	}
	m, a, b := freePort(t), freePort(t), freePort(t)
	base.set(m)
	g.add([]int{a, b})
	if get(m) != "ok" || get(a) != "ok" || get(b) != "ok" {
		t.Fatal("main and extra ports must all answer")
	}
	if open, errs := g.open(); len(open) != 2 || len(errs) != 0 {
		t.Fatalf("open %v errs %v", open, errs)
	}
	busy, _ := net.Listen("tcp", ":0")
	defer busy.Close()
	bp := busy.Addr().(*net.TCPAddr).Port
	g.add([]int{bp})
	if _, errs := g.open(); len(errs) != 1 || !strings.Contains(errs[0], "already used") {
		t.Fatalf("busy extra port must report its error: %v", errs)
	}
	// b becomes the main port, m leaves: same order as applyPorts
	g.drop([]int{a})
	base.set(b)
	if get(b) != "ok" || get(a) != "ok" {
		t.Fatal("moved port must answer")
	}
	if get(m) == "ok" {
		t.Fatal("old main port still answers")
	}
	if s := g.saved(); len(s) != 1 || s[0] != a {
		t.Fatalf("saved extras %v", s)
	}
	g.drop(nil)
	if get(a) == "ok" {
		t.Fatal("dropped extra port still answers")
	}
	base.set(0)
}

// the extra ports are handed over to the next engine with the main ones (same names listenTCP looks for)
func TestExtraPortsHandedOver(t *testing.T) {
	// not t.TempDir: a goroutine of an earlier test may still write archive files there (cleanup "directory not empty")
	d, _ := os.MkdirTemp("", "np-handover")
	t.Cleanup(func() { os.RemoveAll(d) })
	t.Setenv("NP_ARCHIVE_DIR", d+"/archive")
	p := freePort(t)
	edgeHTTP.mu.Lock()
	old := edgeHTTP.srv
	edgeHTTP.srv = newEdgeServer(http.NotFoundHandler())
	edgeHTTP.mu.Unlock()
	defer func() { edgeHTTP.mu.Lock(); edgeHTTP.srv = old; edgeHTTP.mu.Unlock() }()
	extraHTTP.add([]int{p})
	defer extraHTTP.drop(nil)
	files, names := listenerFiles()
	for _, f := range files {
		f.Close()
	}
	if !slices.Contains(names, fmt.Sprintf("edge@:%d", p)) {
		t.Fatalf("extra port not handed over: %v", names)
	}
}
