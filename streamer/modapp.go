// Apps (Android TV, phones...) reach the app API of a module (module.json "app": true) at /module_api/ID/path with the
// line's username and password, like player_api.php (?username=&password= or HTTP Basic). The main server sends them to a
// load balancer; the load balancer checks the line from its copy, keeps a few seconds what the program marks
// "Cache-Control: public, max-age=N" (the same answer for every viewer) or "private, max-age=N" (per line), and asks the
// main server for the rest over the encrypted link. The program gets /app/path with x-np-viewer (never the password).
package main

import (
	"bytes"
	"context"
	"crypto/subtle"
	"encoding/base64"
	"encoding/json"
	"io"
	"net/http"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"
)

var (
	modIDRe   = regexp.MustCompile(`^[a-z][a-z0-9_]{1,39}$`)
	appClient = &http.Client{Timeout: 10 * time.Second}
	appMu     sync.Mutex
	appCache  = map[string]*appResp{}
	appFlight = map[string]*appCall{}
	appLBs    = map[string]appLB{}
	appRate   = map[string]*appBucket{}
)

const (
	appMaxBody  = 64 << 10
	appMaxResp  = 2 << 20
	appMaxTTL   = 60 * time.Second
	appStale    = 2 * time.Minute // a cached answer still given while the main server cannot be reached
	appMaxItems = 4096
)

type appResp struct {
	code       int
	ct, cc     string
	body       []byte
	public     bool
	exp, stale time.Time
}

type appCall struct {
	done chan struct{}
	res  *appResp
}

type appLB struct {
	redirect, tls string
	exp           time.Time
}

type appBucket struct {
	tokens float64
	at     time.Time
}

type appViewer struct {
	LineID int64  `json:"line_id"`
	IP     string `json:"ip"`
	CC     string `json:"country"`
	Server int64  `json:"server_id"`
}

func serveModuleApp(w http.ResponseWriter, r *http.Request, p []string) {
	if len(p) < 2 || !modIDRe.MatchString(p[1]) {
		appErr(w, 404, "not found")
		return
	}
	switch r.Method {
	case http.MethodGet, http.MethodHead, http.MethodPost, http.MethodPut, http.MethodDelete:
	default:
		appErr(w, 405, "method not allowed")
		return
	}
	ip := clientIP(r)
	if !appAllow(ip) {
		appErr(w, 429, "too many requests")
		return
	}
	if !isLB {
		if lb := appLBFor(viewerCC(ip)); lb.redirect != "" {
			http.Redirect(w, r, redirectTo(r, &AuthResult{Redirect: lb.redirect, RedirectTLS: lb.tls})+r.URL.RequestURI(), http.StatusTemporaryRedirect)
			return
		}
	}
	q := r.URL.Query()
	user, pass := q.Get("username"), q.Get("password")
	if u, pw, ok := r.BasicAuth(); ok && user == "" {
		user, pass = u, pw
	}
	q.Del("username")
	q.Del("password")
	if user == "" || pass == "" {
		appErr(w, 401, "username and password required")
		return
	}
	if isBanned(ip) {
		appErr(w, 403, "ip blocked")
		return
	}
	v := appViewer{IP: ip, CC: viewerCC(ip), Server: nodeID}
	var login string
	switch id, code, msg := appLine(user, pass, ip); code {
	case 200:
		v.LineID = id
	case 0:
		login = b64json(map[string]string{"u": user, "p": pass})
	default:
		appErr(w, code, msg)
		return
	}
	var body []byte
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		b, err := io.ReadAll(io.LimitReader(r.Body, appMaxBody+1))
		if err != nil || len(b) > appMaxBody {
			appErr(w, 413, "too big")
			return
		}
		body = b
	}
	path := "/" + strings.Join(p[2:], "/")
	rawq := q.Encode()
	fetch := func() *appResp {
		return appForward(r.Context(), r.Method, p[1], path, rawq, body, r.Header.Get("Content-Type"), b64json(v), login)
	}
	// a line checked by the panel (no copy here) is never answered from another viewer's request
	if (r.Method != http.MethodGet && r.Method != http.MethodHead) || login != "" {
		appWrite(w, r, fetch())
		return
	}
	pub := p[1] + path + "?" + rawq
	own := pub + "\x00" + strconv.FormatInt(v.LineID, 10)
	if c := appCached(pub, own, v.LineID != 0); c != nil {
		appWrite(w, r, c)
		return
	}
	appWrite(w, r, appShared(pub, own, v.LineID != 0, fetch))
}

// the same request from many viewers at once (a game starts): one asks the main server, the others wait for its answer
// when it is the same for everyone; a private answer is never given to another viewer
func appShared(pub, own string, lined bool, fetch func() *appResp) *appResp {
	appMu.Lock()
	if c := appFlight[pub]; c != nil {
		appMu.Unlock()
		<-c.done
		if c.res.public {
			return c.res
		}
		return appStore(pub, own, lined, fetch())
	}
	c := &appCall{done: make(chan struct{})}
	appFlight[pub] = c
	appMu.Unlock()
	c.res = appStore(pub, own, lined, fetch())
	appMu.Lock()
	delete(appFlight, pub)
	appMu.Unlock()
	close(c.done)
	return c.res
}

func appCached(pub, own string, lined bool) *appResp {
	appMu.Lock()
	defer appMu.Unlock()
	now := time.Now()
	if c := appCache[pub]; c != nil && now.Before(c.exp) {
		return c
	}
	if c := appCache[own]; lined && c != nil && now.Before(c.exp) {
		return c
	}
	return nil
}

// keeps an answer the program allows to keep; the main server unreachable: the last answer, if not too old
func appStore(pub, own string, lined bool, res *appResp) *appResp {
	appMu.Lock()
	defer appMu.Unlock()
	now := time.Now()
	if res.code >= 500 {
		if c := appCache[pub]; c != nil && now.Before(c.stale) {
			return c
		}
		if c := appCache[own]; lined && c != nil && now.Before(c.stale) {
			return c
		}
		return res
	}
	ttl, public := appTTL(res.cc)
	if res.code != 200 || ttl <= 0 || (!public && !lined) {
		return res
	}
	res.public, res.exp, res.stale = public, now.Add(ttl), now.Add(ttl+appStale)
	if len(appCache) >= appMaxItems {
		for k, c := range appCache {
			if now.After(c.stale) {
				delete(appCache, k)
			}
		}
		if len(appCache) >= appMaxItems {
			appCache = map[string]*appResp{}
		}
	}
	if public {
		appCache[pub] = res
	} else {
		appCache[own] = res
	}
	return res
}

func appTTL(cc string) (time.Duration, bool) {
	var ttl time.Duration
	public := false
	for _, d := range strings.Split(strings.ToLower(cc), ",") {
		d = strings.TrimSpace(d)
		switch {
		case d == "no-store" || d == "no-cache":
			return 0, false
		case d == "public":
			public = true
		case strings.HasPrefix(d, "max-age="):
			n, _ := strconv.Atoi(strings.TrimPrefix(d, "max-age="))
			ttl = min(time.Duration(n)*time.Second, appMaxTTL)
		}
	}
	return ttl, public
}

func appForward(ctx context.Context, method, id, path, rawq string, body []byte, ct, viewer, login string) *appResp {
	u := panelLinkAddr() + "/internal/module_app/" + id + path
	if rawq != "" {
		u += "?" + rawq
	}
	if method == http.MethodHead {
		method = http.MethodGet
	}
	req, err := http.NewRequestWithContext(ctx, method, u, bytes.NewReader(body))
	if err != nil {
		return appFail(400, "bad request")
	}
	req.Header.Set("X-Np-Key", curKey())
	req.Header.Set("X-Np-Viewer", viewer)
	if login != "" {
		req.Header.Set("X-Np-Login", login)
	}
	if ct != "" {
		req.Header.Set("Content-Type", ct)
	}
	resp, err := panelHTTP(appClient).Do(req)
	if err != nil {
		return appFail(503, "server unavailable")
	}
	defer resp.Body.Close()
	data, _ := io.ReadAll(io.LimitReader(resp.Body, appMaxResp))
	return &appResp{code: resp.StatusCode, ct: resp.Header.Get("Content-Type"), cc: resp.Header.Get("Cache-Control"), body: data}
}

// the line, from this server's copy (load balancers): 200 + its id, 401/403 refused, 0 = no copy (the panel checks it)
func appLine(user, pass, ip string) (int64, int, string) {
	s := cfg()
	repMu.RLock()
	r := rep
	if r == nil || !isLB {
		repMu.RUnlock()
		return 0, 0, ""
	}
	lid := r.byUser[user]
	if !s.CaseSensitive {
		lid = r.byLower[strings.ToLower(user)]
	}
	l := r.Lines[lid]
	ok := l != nil && subtle.ConstantTimeCompare([]byte(l.P), []byte(pass)) == 1
	var en bool
	var exp int64
	if l != nil {
		en, exp = l.En, l.Exp
	}
	repMu.RUnlock()
	switch {
	case !ok:
		localAuthFail(ip, user+"\x00"+pass)
		return 0, 401, "invalid credentials"
	case !en:
		return 0, 403, "line disabled"
	case exp > 0 && exp <= time.Now().Unix():
		return 0, 403, "line expired"
	}
	return lid, 200, ""
}

// the main server with load balancers online: the apps are sent to one of them (the panel picks it, like a viewer's)
func appLBFor(cc string) appLB {
	appMu.Lock()
	if lb, ok := appLBs[cc]; ok && time.Now().Before(lb.exp) {
		appMu.Unlock()
		return lb
	}
	appMu.Unlock()
	var v struct {
		Redirect    string `json:"redirect"`
		RedirectTLS string `json:"redirect_tls"`
	}
	ttl := 15 * time.Second
	if err := panelGet("/internal/module_app_lb?cc="+url.QueryEscape(cc), &v); err != nil {
		ttl = 3 * time.Second
	}
	lb := appLB{redirect: strings.TrimRight(v.Redirect, "/"), tls: strings.TrimRight(v.RedirectTLS, "/"), exp: time.Now().Add(ttl)}
	appMu.Lock()
	if len(appLBs) > 512 {
		appLBs = map[string]appLB{}
	}
	appLBs[cc] = lb
	appMu.Unlock()
	return lb
}

// 30 requests a second per address (90 at once): an app polls every few seconds, a flood is cut here
func appAllow(ip string) bool {
	appMu.Lock()
	defer appMu.Unlock()
	now := time.Now()
	b := appRate[ip]
	if b == nil {
		if len(appRate) > 100000 {
			appRate = map[string]*appBucket{}
		}
		b = &appBucket{tokens: 90, at: now}
		appRate[ip] = b
	}
	b.tokens = min(90, b.tokens+now.Sub(b.at).Seconds()*30)
	b.at = now
	if b.tokens < 1 {
		return false
	}
	b.tokens--
	return true
}

func appWrite(w http.ResponseWriter, r *http.Request, res *appResp) {
	h := w.Header()
	h.Set("Content-Type", res.ct)
	if res.ct == "" {
		h.Set("Content-Type", "application/json")
	}
	h.Set("Cache-Control", "no-store")
	if res.cc != "" {
		h.Set("Cache-Control", res.cc)
	}
	h.Set("X-Content-Type-Options", "nosniff")
	w.WriteHeader(res.code)
	if r.Method != http.MethodHead {
		w.Write(res.body)
	}
}

func appFail(code int, msg string) *appResp {
	b, _ := json.Marshal(map[string]string{"error": msg})
	return &appResp{code: code, ct: "application/json", body: b}
}

func appErr(w http.ResponseWriter, code int, msg string) {
	res := appFail(code, msg)
	h := w.Header()
	h.Set("Content-Type", res.ct)
	h.Set("Cache-Control", "no-store")
	w.WriteHeader(code)
	w.Write(res.body)
}

func b64json(v any) string {
	b, _ := json.Marshal(v)
	return base64.RawURLEncoding.EncodeToString(b)
}
