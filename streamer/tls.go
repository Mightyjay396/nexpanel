package main

import (
	"crypto/tls"
	"errors"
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

func envOr(k, d string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return d
}

type namedCert struct {
	cert *tls.Certificate
	mod  int64
}

var (
	tlsCert  atomic.Pointer[tls.Certificate]
	tlsMod   atomic.Int64
	tlsOnce  sync.Once
	tlsNamed atomic.Pointer[map[string]namedCert]
	tlsMu    sync.Mutex
)

func tlsConfig(srv *http.Server) {
	srv.TLSConfig = &tls.Config{MinVersion: tls.VersionTLS12, GetCertificate: pickCert}
}

// pickCert: the certificate of the name asked for (a domain with its own certificate), else the server's certificate
func pickCert(h *tls.ClientHelloInfo) (*tls.Certificate, error) {
	m := tlsNamed.Load()
	if m != nil {
		if c, ok := (*m)[strings.TrimSuffix(strings.ToLower(h.ServerName), ".")]; ok {
			return c.cert, nil
		}
	}
	if c := tlsCert.Load(); c != nil {
		return c, nil
	}
	if m != nil {
		for _, c := range *m {
			return c.cert, nil
		}
	}
	return nil, errors.New("no certificate")
}

// loadCert reads the certificates again when their files changed (renewals are picked up without restart)
func loadCert() bool {
	tlsMu.Lock()
	defer tlsMu.Unlock()
	main := loadMain()
	return loadNamed() > 0 || main
}

func loadMain() bool {
	certF, keyF := tlsFiles()
	st, err := os.Stat(certF)
	if err != nil {
		return false
	}
	if st.ModTime().UnixNano() == tlsMod.Load() && tlsCert.Load() != nil {
		return true
	}
	c, err := tls.LoadX509KeyPair(certF, keyF)
	if err != nil {
		log.Printf("tls: %v", err)
		return tlsCert.Load() != nil
	}
	tlsCert.Store(&c)
	tlsMod.Store(st.ModTime().UnixNano())
	return true
}

// loadNamed: the main server's domains with a certificate of their own (Edit server > Domains & IPs),
// <certificate folder>/domains/<domain>/{cert,key}.pem; a domain folder removed stops being served
func loadNamed() int {
	dir := sslFile("domains")
	ents, _ := os.ReadDir(dir)
	old := map[string]namedCert{}
	if m := tlsNamed.Load(); m != nil {
		old = *m
	}
	m := make(map[string]namedCert, len(ents))
	for _, e := range ents {
		n := strings.ToLower(e.Name())
		if !e.IsDir() || !domainRe.MatchString(n) {
			continue
		}
		certF, keyF := filepath.Join(dir, e.Name(), "cert.pem"), filepath.Join(dir, e.Name(), "key.pem")
		st, err := os.Stat(certF)
		if err != nil {
			continue
		}
		if c, ok := old[n]; ok && c.mod == st.ModTime().UnixNano() {
			m[n] = c
			continue
		}
		c, err := tls.LoadX509KeyPair(certF, keyF)
		if err != nil {
			log.Printf("tls %s: %v", n, err)
			if c, ok := old[n]; ok {
				m[n] = c
			}
			continue
		}
		m[n] = namedCert{&c, st.ModTime().UnixNano()}
	}
	tlsNamed.Store(&m)
	return len(m)
}

func sslOff() bool { return slices.Contains(cfg().SSLOff, nodeID) }

func httpURL(r *http.Request) string {
	host := r.Host
	if h, _, err := net.SplitHostPort(host); err == nil {
		host = h
	}
	return "http://" + net.JoinHostPort(strings.Trim(host, "[]"), strconv.Itoa(edgeHTTP.saved())) + r.URL.RequestURI()
}

// startTLS opens the HTTPS port once a certificate exists (checked now, then every 30 s)
func startTLS() {
	if loadCert() {
		edgeTLS.start()
		extraTLS.start()
	}
	tlsOnce.Do(func() {
		go func() {
			for range time.Tick(30 * time.Second) {
				if loadCert() {
					edgeTLS.start()
					extraTLS.start()
				}
			}
		}()
	})
}
