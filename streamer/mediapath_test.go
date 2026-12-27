package main

import (
	"os"
	"path/filepath"
	"testing"
)

func TestMediaFileGuard(t *testing.T) {
	d := t.TempDir()
	mk := func(n string) string {
		p := filepath.Join(d, n)
		os.WriteFile(p, []byte("x"), 0o644)
		return p
	}
	mov, env := mk("Film (2020).mkv"), mk("nexpanel.env")
	link := filepath.Join(d, "trap.mkv")
	os.Symlink(env, link)
	for _, c := range []struct {
		src string
		ok  bool
	}{
		{mov, true}, {"file://" + mov, true}, {env, false}, {link, false},
		{"/etc/nexpanel/nexpanel.env", false}, {"/etc/passwd.mkv", false}, {"/root/.ssh/id_rsa", false},
		{"/var/lib/nexpanel/backups/nexpanel-1.dump", false}, {"/proc/self/environ", false},
		{"/home/u/.ssh/key.mp4", false}, {"relative/film.mkv", false}, {"/data/media/../../etc/x.mkv", false},
		{"/data/media/Show/S01E01.MP4", true},
	} {
		if _, ok := mediaFile(c.src); ok != c.ok {
			t.Errorf("mediaFile(%q) = %v, want %v", c.src, ok, c.ok)
		}
	}
}

func TestKeyNeverEmpty(t *testing.T) {
	old := key
	key = ""
	keyV.Store("")
	defer func() { key = old }()
	if keyOK("") {
		t.Fatal("an empty key must never be accepted")
	}
}
