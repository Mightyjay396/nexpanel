package main

import (
	"net/http"
	"net/http/httptest"
	"testing"
)

// TV apps in a WebView (SmartOne on Fire TV, Tizen, webOS) read the Xtream API, the M3U and the XMLTV from their own
// origin: without Access-Control-Allow-Origin the WebView drops the 200 ("Playlist returned the error: error")
func TestApiCORS(t *testing.T) {
	panel := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/images/a.png" {
			w.Header().Set("Access-Control-Allow-Origin", "*") // the panel's own, for logos
		}
		w.Write([]byte("{}"))
	})
	h := edge(panel)
	for _, u := range []string{"/player_api.php?username=u&password=p", "/panel_api.php?username=u&password=p",
		"/get.php?username=u&password=p&type=m3u_plus", "/xmltv.php?username=u&password=p", "/playlist/u/p/m3u_plus",
		"/epg/u/p", "/player_api/u/p"} {
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, httptest.NewRequest("GET", u, nil))
		if rec.Code != 200 || rec.Header().Get("Access-Control-Allow-Origin") != "*" {
			t.Fatalf("GET %s: %d, allow origin %q", u, rec.Code, rec.Header().Get("Access-Control-Allow-Origin"))
		}
		req := httptest.NewRequest("OPTIONS", u, nil)
		req.Header.Set("Origin", "file://")
		req.Header.Set("Access-Control-Request-Method", "GET")
		req.Header.Set("Access-Control-Request-Headers", "x-requested-with")
		rec = httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		hd := rec.Header()
		if rec.Code != http.StatusNoContent || hd.Get("Access-Control-Allow-Origin") != "*" || hd.Get("Access-Control-Allow-Methods") == "" ||
			hd.Get("Access-Control-Allow-Headers") != "x-requested-with" || rec.Body.Len() != 0 {
			t.Fatalf("OPTIONS %s: %d %v", u, rec.Code, hd)
		}
	}
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest("GET", "/images/a.png", nil))
	if v := rec.Header().Values("Access-Control-Allow-Origin"); len(v) != 1 {
		t.Fatalf("logo: allow origin %v, want the panel's once", v)
	}
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest("GET", "/api/admin/settings", nil))
	if rec.Header().Get("Access-Control-Allow-Origin") != "" {
		t.Fatal("the panel's own API is not for other sites")
	}
	// a load balancer sends the API on to the main server: the redirect is readable, the preflight answered there
	prevLB, prevBase := isLB, panelBase.Load()
	pb := "http://panel.example"
	isLB = true
	panelBase.Store(&pb)
	defer func() { isLB = prevLB; panelBase.Store(prevBase) }()
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest("GET", "/player_api.php?username=u&password=p", nil))
	t.Logf("LB GET: %d %q", rec.Code, rec.Header().Get("Location"))
	if rec.Header().Get("Access-Control-Allow-Origin") != "*" {
		t.Fatalf("LB GET: %d without allow origin", rec.Code)
	}
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest("OPTIONS", "/get.php?username=u&password=p", nil))
	if rec.Code != http.StatusNoContent || rec.Header().Get("Access-Control-Allow-Origin") != "*" {
		t.Fatalf("LB OPTIONS: %d", rec.Code)
	}
}
