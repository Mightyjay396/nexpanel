package main

import (
	"io"
	"mime"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

func serveVOD(w http.ResponseWriter, r *http.Request, kind, user, pass, idext string) {
	id, err := strconv.ParseInt(strings.SplitN(idext, ".", 2)[0], 10, 64)
	if err != nil {
		http.NotFound(w, r)
		return
	}
	res, err := authorize(user, pass, kind, id, clientIP(r), r.UserAgent(), "vod", viaOf(r))
	if err != nil {
		authFail(w, r, authWho{user, pass, kind, id}, err, "vod")
		return
	}
	if res.Redirect != "" {
		http.Redirect(w, r, redirectTo(r, res)+r.URL.RequestURI(), http.StatusFound)
		return
	}
	if res.Direct != "" {
		http.Redirect(w, r, res.Direct, http.StatusFound)
		return
	}
	if len(res.Content.Sources) == 0 || res.Content.Sources[0] == "" {
		http.NotFound(w, r)
		return
	}
	c := acquire(res, 30*time.Second)
	defer c.release()
	// stops as soon as the admin closes the connection; a paused player may stay 20 min without reading
	kw := out(w, vodIdle, c.kill)
	src := res.Content.Sources[0]
	ctype := vodMime[strings.ToLower(res.Content.Container)]
	if ctype == "" {
		if ctype = mime.TypeByExtension("." + res.Content.Container); ctype == "" {
			ctype = "video/mp4"
		}
	}
	if strings.HasPrefix(src, "/") || strings.HasPrefix(src, "file://") {
		path, ok := mediaFile(src)
		if !ok {
			http.NotFound(w, r)
			return
		}
		f, err := os.Open(path)
		if err != nil {
			http.NotFound(w, r)
			return
		}
		defer f.Close()
		st, _ := f.Stat()
		w.Header().Set("Content-Type", ctype)
		var rs io.ReadSeeker = f
		// a language version: its language is the first audio track (vodaudio.go)
		if res.Content.Audio != "" {
			if p := audioPatchFor(f, path, st, res.Content.Audio); p != nil {
				rs = &patchedFile{f: f, p: p}
			}
		}
		http.ServeContent(kw, r, filepath.Base(path), st.ModTime(), rs)
		return
	}
	method := "GET"
	if r.Method == http.MethodHead {
		method = "HEAD"
	}
	req, err := newUpstreamReq(method, src, &res.Content)
	if err != nil {
		http.Error(w, "bad source", 502)
		return
	}
	for _, hdr := range []string{"Range", "If-Range"} {
		if v := r.Header.Get(hdr); v != "" {
			req.Header.Set(hdr, v)
		}
	}
	resp, err := client(res.Content.Proxy).Do(req.WithContext(r.Context()))
	if err != nil {
		http.Error(w, "source unavailable", 502)
		return
	}
	defer resp.Body.Close()
	for _, hdr := range []string{"Content-Length", "Content-Range", "Accept-Ranges", "Last-Modified", "ETag"} {
		if v := resp.Header.Get(hdr); v != "" {
			w.Header().Set(hdr, v)
		}
	}
	ct := resp.Header.Get("Content-Type")
	if ct == "" || strings.HasPrefix(ct, "application/octet-stream") || strings.HasPrefix(ct, "text/") {
		ct = ctype
	}
	w.Header().Set("Content-Type", ct)
	if w.Header().Get("Accept-Ranges") == "" {
		w.Header().Set("Accept-Ranges", "bytes")
	}
	w.WriteHeader(resp.StatusCode)
	if method == "HEAD" {
		return
	}
	buf := getBuf(256 << 10)
	defer putBuf(buf)
	io.CopyBuffer(struct{ io.Writer }{kw}, resp.Body, buf)
}
