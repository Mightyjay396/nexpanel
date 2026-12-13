package main

import (
	"encoding/base64"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

func appTestPanel(t *testing.T, hits *atomic.Int64, seen *sync.Map) *httptest.Server {
	return httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/internal/module_app_lb" {
			w.Write([]byte(`{}`))
			return
		}
		n := hits.Add(1)
		seen.Store(r.URL.Path, r)
		v, _ := base64.RawURLEncoding.DecodeString(r.Header.Get("X-Np-Viewer"))
		time.Sleep(150 * time.Millisecond)
		switch {
		case strings.HasSuffix(r.URL.Path, "/items"):
			w.Header().Set("Cache-Control", "public, max-age=5")
		case strings.HasSuffix(r.URL.Path, "/short"):
			w.Header().Set("Cache-Control", "public, max-age=1")
		case strings.HasSuffix(r.URL.Path, "/mine"):
			w.Header().Set("Cache-Control", "private, max-age=5")
		}
		b, _ := io.ReadAll(r.Body)
		json.NewEncoder(w).Encode(map[string]any{"n": n, "viewer": string(v), "q": r.URL.RawQuery, "body": string(b), "login": r.Header.Get("X-Np-Login")})
	}))
}

func appSetup(t *testing.T, lb bool, panelURL string) {
	prevLB, prevBase := isLB, panelBase.Load()
	isLB = lb
	panelBase.Store(&panelURL)
	repMu.Lock()
	prevRep := rep
	r := newReplica()
	r.Lines[7] = &rLine{ID: 7, U: "u1", P: "p1", En: true}
	r.Lines[8] = &rLine{ID: 8, U: "old", P: "p2", En: true, Exp: time.Now().Add(-time.Hour).Unix()}
	r.Lines[9] = &rLine{ID: 9, U: "u9", P: "p9", En: true}
	r.reindex()
	rep = r
	repMu.Unlock()
	appMu.Lock()
	appCache, appLBs, appRate = map[string]*appResp{}, map[string]appLB{}, map[string]*appBucket{}
	appMu.Unlock()
	t.Cleanup(func() {
		isLB = prevLB
		panelBase.Store(prevBase)
		repMu.Lock()
		rep = prevRep
		repMu.Unlock()
	})
}

func appGet(h http.Handler, method, url, body string) (int, map[string]any, http.Header) {
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(method, url, strings.NewReader(body)))
	var m map[string]any
	json.Unmarshal(rec.Body.Bytes(), &m)
	return rec.Code, m, rec.Header()
}

// a load balancer: the line checked on its copy, public answers kept and shared, private ones per line, writes sent on
func TestModuleAppOnLB(t *testing.T) {
	var hits atomic.Int64
	var seen sync.Map
	srv := appTestPanel(t, &hits, &seen)
	defer srv.Close()
	appSetup(t, true, srv.URL)
	h := edge(http.NotFoundHandler())

	if c, _, _ := appGet(h, "GET", "/module_api/demo/items?username=u1&password=bad", ""); c != 401 || hits.Load() != 0 {
		t.Fatalf("wrong password: %d, panel asked %d", c, hits.Load())
	}
	if c, _, _ := appGet(h, "GET", "/module_api/demo/items?username=old&password=p2", ""); c != 403 {
		t.Fatalf("expired line: %d", c)
	}
	c, m, hd := appGet(h, "GET", "/module_api/demo/items?username=u1&password=p1&channel_id=5", "")
	if c != 200 || hd.Get("Cache-Control") != "public, max-age=5" || m["q"] != "channel_id=5" || !strings.Contains(m["viewer"].(string), `"line_id":7`) ||
		strings.Contains(m["viewer"].(string), "p1") {
		t.Fatalf("first: %d %v %v", c, m, hd)
	}
	if r, _ := seen.Load("/internal/module_app/demo/items"); r == nil || r.(*http.Request).Header.Get("X-Np-Login") != "" {
		t.Fatalf("checked here: no login sent on")
	}
	// another viewer, same question: the kept answer
	if c, m, _ := appGet(h, "GET", "/module_api/demo/items?channel_id=5&username=u9&password=p9", ""); c != 200 || m["n"].(float64) != 1 || hits.Load() != 1 {
		t.Fatalf("kept: %d %v hits %d", c, m, hits.Load())
	}
	// 40 viewers at once: one question to the main server
	var wg sync.WaitGroup
	before := hits.Load()
	for i := 0; i < 40; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if c, _, _ := appGet(h, "GET", "/module_api/demo/items?channel_id=6&username=u1&password=p1", ""); c != 200 {
				t.Errorf("burst: %d", c)
			}
		}()
	}
	wg.Wait()
	if n := hits.Load() - before; n != 1 {
		t.Fatalf("burst asked the main server %d times", n)
	}
	// private: kept for that line only
	_, a, _ := appGet(h, "GET", "/module_api/demo/mine?username=u1&password=p1", "")
	_, b, _ := appGet(h, "GET", "/module_api/demo/mine?username=u9&password=p9", "")
	_, a2, _ := appGet(h, "GET", "/module_api/demo/mine?username=u1&password=p1", "")
	if a["n"] == b["n"] || a["n"] != a2["n"] || !strings.Contains(b["viewer"].(string), `"line_id":9`) {
		t.Fatalf("private: %v %v %v", a, b, a2)
	}
	// no cache header: asked each time
	_, x, _ := appGet(h, "GET", "/module_api/demo/state?username=u1&password=p1", "")
	_, y, _ := appGet(h, "GET", "/module_api/demo/state?username=u1&password=p1", "")
	if x["n"] == y["n"] {
		t.Fatalf("no-store kept")
	}
	if c, m, _ := appGet(h, "POST", "/module_api/demo/items/3/save?username=u1&password=p1", `{"value":"a"}`); c != 200 || m["body"] != `{"value":"a"}` {
		t.Fatalf("post: %d %v", c, m)
	}
	// the main server unreachable: the last answer is still given for a while
	appGet(h, "GET", "/module_api/demo/short?username=u1&password=p1", "")
	srv.Close()
	time.Sleep(1100 * time.Millisecond)
	if c, m, _ := appGet(h, "GET", "/module_api/demo/short?username=u1&password=p1", ""); c != 200 || m["n"] == nil {
		t.Fatalf("stale: %d %v", c, m)
	}
	if c, _, _ := appGet(h, "GET", "/module_api/demo/other?username=u1&password=p1", ""); c != 503 {
		t.Fatalf("down: %d", c)
	}
	if c, _, _ := appGet(h, "GET", "/module_api/Bad..id/x?username=u1&password=p1", ""); c != 404 {
		t.Fatalf("bad id: %d", c)
	}
}

// the main server: sent to a load balancer when one is online, else asks the panel with the login (never kept)
func TestModuleAppOnMain(t *testing.T) {
	var hits atomic.Int64
	var seen sync.Map
	srv := appTestPanel(t, &hits, &seen)
	defer srv.Close()
	appSetup(t, false, srv.URL)
	h := edge(http.NotFoundHandler())
	c, m, _ := appGet(h, "GET", "/module_api/demo/items?username=u1&password=p1", "")
	login, _ := base64.RawURLEncoding.DecodeString(str(m["login"]))
	if c != 200 || !strings.Contains(string(login), `"p":"p1"`) || strings.Contains(m["viewer"].(string), "line_id\":7") {
		t.Fatalf("main: %d %v", c, m)
	}
	appGet(h, "GET", "/module_api/demo/items?username=u1&password=p1", "")
	if hits.Load() != 2 {
		t.Fatalf("an answer checked by the panel was kept: %d", hits.Load())
	}

	lbSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Write([]byte(`{"redirect":"http://lb1.example:8080","redirect_tls":"https://lb1.example"}`))
	}))
	defer lbSrv.Close()
	appSetup(t, false, lbSrv.URL)
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest("POST", "/module_api/demo/profile?username=u1&password=p1", strings.NewReader(`{}`)))
	if rec.Code != http.StatusTemporaryRedirect || rec.Header().Get("Location") != "http://lb1.example:8080/module_api/demo/profile?username=u1&password=p1" {
		t.Fatalf("redirect: %d %q", rec.Code, rec.Header().Get("Location"))
	}
}

func str(v any) string {
	s, _ := v.(string)
	return s
}
