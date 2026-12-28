package main

import (
	"context"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"
)

func TestNatLess(t *testing.T) {
	want := []string{"E1.mkv", "e2.mkv", "E9.mkv", "E10.mkv", "E010b.mkv", "Saison 1", "saison 2", "Saison 10", "Saison 10 bonus", "Z"}
	got := slices.Clone(want)
	slices.Reverse(got)
	slices.SortFunc(got, func(a, b string) int {
		if natLess(a, b) {
			return -1
		}
		if natLess(b, a) {
			return 1
		}
		return 0
	})
	if !slices.Equal(got, want) {
		t.Fatalf("order %q", got)
	}
}

// folder tree with files old enough (not being copied)
func mkTree(t *testing.T, root string, files map[string][]byte) {
	old := time.Now().Add(-time.Hour)
	for p, b := range files {
		f := filepath.Join(root, p)
		os.MkdirAll(filepath.Dir(f), 0o755)
		if err := os.WriteFile(f, b, 0o644); err != nil {
			t.Fatal(err)
		}
		os.Chtimes(f, old, old)
	}
}

func TestFolderFiles(t *testing.T) {
	root := t.TempDir()
	x := []byte("x")
	mkTree(t, root, map[string][]byte{
		"movie.ts": x, "Saison 10/E01.mkv": x, "Saison 2/E10.mkv": x, "Saison 2/E9.mkv": x, "Saison 2/.hidden.mkv": x,
		"Saison 2/notes.txt": x, "Saison 2/empty.mkv": nil, "Saison 1/E1.mp4": x, ".trash/old.mkv": x, "Saison 2/clip.avi": x,
	})
	os.WriteFile(filepath.Join(root, "Saison 2", "copying.mkv"), x, 0o644) // just written: still being copied
	os.Symlink(filepath.Join(root, "Saison 1"), filepath.Join(root, "zz-link"))
	os.Symlink(root, filepath.Join(root, "Saison 1", "loop")) // a link back up: no endless walk
	rel := func(l []string) []string {
		for i := range l {
			l[i] = strings.TrimPrefix(l[i], root+"/")
		}
		return l
	}
	want := []string{"movie.ts", "Saison 1/E1.mp4", "Saison 2/clip.avi", "Saison 2/E9.mkv", "Saison 2/E10.mkv", "Saison 10/E01.mkv"}
	if got := rel(folderFiles(root, 100)); !slices.Equal(got, want) {
		t.Fatalf("files %q, want %q", got, want)
	}
	if got := rel(folderFiles(root, 2)); !slices.Equal(got, want[:2]) {
		t.Fatalf("limit: %q", got)
	}
	if folderFiles("relative/dir", 10) != nil || folderFiles(filepath.Join(root, "none"), 10) != nil {
		t.Fatal("relative or missing folder must give nothing")
	}
}

func TestPlayItems(t *testing.T) {
	a, b := t.TempDir(), t.TempDir()
	mkTree(t, a, map[string][]byte{"S01/E2.mkv": {1}, "S01/E1.mkv": {1}})
	mkTree(t, b, map[string][]byte{"film.mp4": {1}})
	c := &Content{Sources: []string{folderSrc + a, "/vod/one.ts", folderSrc + "/nowhere", folderSrc + b},
		Titles: []string{"A", "One", "", "B"}, Durations: []int{0, 600, 0, 0}}
	var got []string
	for _, it := range playItems(c) {
		got = append(got, it.title)
	}
	if want := []string{"E1.mkv", "E2.mkv", "One", "film.mp4"}; !slices.Equal(got, want) {
		t.Fatalf("items %q, want %q", got, want)
	}
	if it := playItems(c)[2]; it.src != "/vod/one.ts" || it.dur != 600 {
		t.Fatalf("file item %+v", it)
	}
}

func TestPlPosFrom(t *testing.T) {
	items := []plItem{{src: "/a"}, {src: "/b"}, {src: "/c"}}
	now := time.Now().Unix()
	for _, c := range []struct {
		p    plPos
		want int
	}{
		{plPos{}, 0},
		{plPos{Src: "/b", Index: 1, Start: now - 10, Dur: 100}, 1},    // playing: the same item again
		{plPos{Src: "/b", Index: 5, Start: now - 10, Dur: 100}, 1},    // list changed: found by its file
		{plPos{Src: "/b", Index: 1, Start: now - 95, Dur: 100}, 2},    // nearly over: the next one
		{plPos{Src: "/c", Index: 2, Start: now - 95, Dur: 100}, 0},    // the last one nearly over: back to the first
		{plPos{Src: "/b", Index: 1, Start: now - 999, Dur: 0}, 1},     // length unknown: the same item
		{plPos{Src: "/gone", Index: 1, Start: now - 10, Dur: 100}, 0}, // removed from the list
	} {
		if got := c.p.from(items); got != c.want {
			t.Errorf("%+v: from %d, want %d", c.p, got, c.want)
		}
	}
}

// a created channel with folders: played in name order, a file added to a folder plays from the next loop, and after a
// restart (new engine) the channel goes on with the item that was playing, or the next one when it was nearly over
func TestCreatedFolderLoopAndResume(t *testing.T) {
	t.Setenv("NP_ARCHIVE_DIR", filepath.Join(t.TempDir(), "archive"))
	posMu.Lock()
	posAll = nil
	posMu.Unlock()
	t.Cleanup(func() { posMu.Lock(); posAll = nil; posMu.Unlock() })
	rt := realtime
	realtime = true
	t.Cleanup(func() { realtime = rt })
	clip, err := os.ReadFile(lacedMKV(t, 48000, 8, 1, 1.5))
	if err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	mkTree(t, dir, map[string][]byte{"Saison 1/E2.mkv": clip, "Saison 1/E1.mkv": clip, "Saison 2/E1.mkv": clip})
	single := filepath.Join(t.TempDir(), "single.mkv")
	mkTree(t, filepath.Dir(single), map[string][]byte{"single.mkv": clip})
	c := Content{ID: 1, Type: "created", Sources: []string{folderSrc + dir, single}, Titles: []string{"Series", "Single"}}

	type seen struct {
		index, total int
		title        string
	}
	run := func(stop func([]seen) bool) []seen {
		h := testHub()
		ctx, cancel := context.WithCancel(context.Background())
		var wg sync.WaitGroup
		wg.Add(1)
		go func() { defer wg.Done(); h.pullPlaylist(ctx, &c, func() {}) }()
		var log []seen
		for end := time.Now().Add(40 * time.Second); time.Now().Before(end); time.Sleep(10 * time.Millisecond) {
			h.mu.Lock()
			n := h.now
			h.mu.Unlock()
			if n == nil {
				continue
			}
			s := seen{n.index, n.total, n.title}
			if len(log) == 0 || log[len(log)-1] != s {
				log = append(log, s)
				if stop(log) {
					break
				}
			}
		}
		cancel()
		wg.Wait()
		return log
	}
	added := false
	log := run(func(l []seen) bool {
		if !added && len(l) == 2 { // during the first loop: a new episode in Saison 1
			mkTree(t, dir, map[string][]byte{"Saison 1/E3.mkv": clip})
			added = true
		}
		return len(l) == 4+3 // loop 1 (4 items) + the first 3 of loop 2
	})
	want := []seen{{1, 4, "E1.mkv"}, {2, 4, "E2.mkv"}, {3, 4, "E1.mkv"}, {4, 4, "Single"}, {1, 5, "E1.mkv"}, {2, 5, "E2.mkv"}, {3, 5, "E3.mkv"}}
	if !slices.Equal(log, want) {
		t.Fatalf("played %v\nwant   %v", log, want)
	}
	if p := loadPos(1); p.Src != filepath.Join(dir, "Saison 1", "E3.mkv") || p.Index != 2 || p.Dur < 1 {
		t.Fatalf("saved position %+v", p)
	}
	// new engine (the file is read again): the same item, from its start
	posMu.Lock()
	posAll = nil
	posMu.Unlock()
	if log := run(func(l []seen) bool { return true }); log[0] != (seen{3, 5, "E3.mkv"}) {
		t.Fatalf("after a restart: %v, want 3/5 E3.mkv", log[0])
	}
	// the item was nearly over: the next one
	savePos(1, plPos{Src: filepath.Join(dir, "Saison 1", "E3.mkv"), Index: 2, Start: time.Now().Unix() - 60, Dur: 1.5})
	posMu.Lock()
	posAll = nil
	posMu.Unlock()
	if log := run(func(l []seen) bool { return true }); log[0] != (seen{4, 5, "E1.mkv"}) {
		t.Fatalf("after a restart near the end: %v, want 4/5 Saison 2/E1.mkv", log[0])
	}
	if _, err := os.Stat(posFile()); err != nil {
		t.Fatalf("positions file: %v", err)
	}
}
