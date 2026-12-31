package main

import (
	"bytes"
	"net"
	"strings"
	"testing"
)

func TestSegSeedContinuesNumbering(t *testing.T) {
	s := newSegmenter()
	s.seed(120, 4)
	next, disc := s.seqs()
	if next != 120 || disc != 4 || !s.disc {
		t.Fatalf("seed: next %d disc %d flag %v", next, disc, s.disc)
	}
	s.seed(10, 1) // never goes back
	if n, d := s.seqs(); n != 120 || d != 4 {
		t.Fatalf("seed went back: %d %d", n, d)
	}
}

func TestRawRespChunkedFraming(t *testing.T) {
	a, b := net.Pipe()
	w := &rawResp{c: a, chunked: true}
	go func() { w.Write([]byte("hello")); w.end() }()
	var got bytes.Buffer
	buf := make([]byte, 64)
	for {
		n, err := b.Read(buf)
		got.Write(buf[:n])
		if err != nil {
			break
		}
	}
	if s := got.String(); s != "5\r\nhello\r\n0\r\n\r\n" {
		t.Fatalf("framing %q", s)
	}
}

func TestListenTCPTakesInherited(t *testing.T) {
	ln, _ := net.Listen("tcp", "127.0.0.1:0")
	f, _ := ln.(*net.TCPListener).File()
	addr := ln.Addr().String()
	ln.Close()
	inherit["edge@"+addr] = f
	l2, err := listenTCP("edge", addr)
	if err != nil || !strings.HasSuffix(l2.Addr().String(), addr[strings.LastIndex(addr, ":"):]) {
		t.Fatalf("inherited listener: %v", err)
	}
	l2.Close()
}

func TestKeyHandedToNewEngine(t *testing.T) {
	defer keyV.Store("")
	keyV.Store("pushedkey1234567890abcdef")
	f := keyPipe()
	if f == nil {
		t.Fatal("no key pipe")
	}
	inherit["key"] = f
	keyV.Store("")
	takeKey()
	if curKey() != "pushedkey1234567890abcdef" || inherit["key"] != nil {
		t.Fatalf("key not handed over: %q", curKey())
	}
}
