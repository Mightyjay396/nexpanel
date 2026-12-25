package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"math/rand"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
)

func ffAvailable(t *testing.T) {
	if _, err := exec.LookPath("ffmpeg"); err != nil {
		t.Skip("no ffmpeg")
	}
}

// a short file with a video and audio tracks fre (default), eng, ita (or langs)
func ffMake(t *testing.T, ext string, langs ...string) string {
	if len(langs) == 0 {
		langs = []string{"fre", "eng", "ita"}
	}
	p := filepath.Join(t.TempDir(), "v."+ext)
	args := []string{"-v", "error", "-f", "lavfi", "-i", "testsrc=size=160x90:rate=25:duration=2"}
	for i := range langs {
		args = append(args, "-f", "lavfi", "-i", fmt.Sprintf("sine=f=%d:duration=2", 440+220*i))
	}
	args = append(args, "-map", "0")
	for i := range langs {
		args = append(args, "-map", fmt.Sprint(i+1))
	}
	args = append(args, "-c:v", "mpeg4", "-c:a", "aac")
	for i, l := range langs {
		d := "0"
		if i == 0 {
			d = "default"
		}
		args = append(args, fmt.Sprintf("-metadata:s:a:%d", i), "language="+l, fmt.Sprintf("-disposition:a:%d", i), d)
	}
	if out, err := exec.Command("ffmpeg", append(args, p)...).CombinedOutput(); err != nil {
		t.Fatalf("ffmpeg: %v %s", err, out)
	}
	return p
}

// the whole file as served with the patch of language want
func servedCopy(t *testing.T, src, want string) (string, *filePatch) {
	f, _ := os.Open(src)
	defer f.Close()
	st, _ := f.Stat()
	p := audioPatchFor(f, src, st, want)
	var rs io.ReadSeeker = f
	if p != nil {
		rs = &patchedFile{f: f, p: p}
	}
	b, _ := io.ReadAll(rs)
	if int64(len(b)) != st.Size() {
		t.Fatalf("size changed: %d -> %d", st.Size(), len(b))
	}
	out := filepath.Join(t.TempDir(), "served"+filepath.Ext(src))
	os.WriteFile(out, b, 0o644)
	return out, p
}

type ffStream struct {
	Index       int               `json:"index"`
	Codec       string            `json:"codec_name"`
	Tag         string            `json:"codec_tag_string"`
	Channels    int               `json:"channels"`
	Tags        map[string]string `json:"tags"`
	Disposition map[string]int    `json:"disposition"`
}

func ffAudio(t *testing.T, p string) []ffStream {
	out, err := exec.Command("ffprobe", "-v", "error", "-select_streams", "a", "-show_entries", "stream=index,codec_name,codec_tag_string,channels:stream_tags=language:stream_disposition=default", "-of", "json", p).Output()
	if err != nil {
		t.Fatalf("ffprobe: %v", err)
	}
	var r struct{ Streams []ffStream }
	json.Unmarshal(out, &r)
	return r.Streams
}

// the video and the shown audio track decode; every packet of the file (hidden tracks too) still reads
func decodes(t *testing.T, p string) {
	if out, err := exec.Command("ffmpeg", "-v", "error", "-i", p, "-map", "0:v", "-map", "0:a:0", "-f", "null", "-").CombinedOutput(); err != nil || len(bytes.TrimSpace(out)) > 0 {
		t.Fatalf("decode %s: %v %s", p, err, out)
	}
	if out, err := exec.Command("ffprobe", "-v", "error", "-show_entries", "packet=stream_index", "-of", "csv=p=0", p).CombinedOutput(); err != nil || bytes.Count(out, []byte("\n")) < 50 || bytes.Contains(out, []byte("rror")) {
		t.Fatalf("packets %s: %v %.200s", p, err, out)
	}
}

// the version shows its language only: the other audio tracks have no codec and no channels (no app can pick them)
func shownOnly(t *testing.T, a []ffStream, lang string, n int) {
	if len(a) != n || vodLang(a[0].Tags["language"]) != vodLang(lang) || a[0].Codec != "aac" || a[0].Channels != 1 {
		t.Fatalf("first audio %+v", a)
	}
	for _, s := range a[1:] {
		if s.Codec == "aac" || s.Channels != 0 {
			t.Fatalf("not hidden %+v", a)
		}
	}
}

func sameFile(t *testing.T, a, b string) bool {
	x, _ := os.ReadFile(a)
	y, _ := os.ReadFile(b)
	return bytes.Equal(x, y)
}

// tracks with no language: the version of the panel's untagged language (here fr) keeps them, the others are hidden
func TestVodAudioUntagged(t *testing.T) {
	ffAvailable(t)
	for _, ext := range []string{"mkv", "mp4"} {
		src := ffMake(t, ext, "und", "eng", "hin")
		out, p := servedCopy(t, src, "fr")
		if p == nil {
			t.Fatalf("%s: no patch", ext)
		}
		n := map[string]int{"mkv": 3, "mp4": 1}[ext]
		shownOnly(t, ffAudio(t, out), "", n)
		out, _ = servedCopy(t, src, "en")
		shownOnly(t, ffAudio(t, out), "eng", n)
		decodes(t, out)
	}
}

func TestVodAudioScanAndPatch(t *testing.T) {
	ffAvailable(t)
	for _, ext := range []string{"mkv", "mp4"} {
		src := ffMake(t, ext)
		sc := scanAudio(src)
		if sc.State != "ok" || len(sc.Tracks) != 3 || sc.Tracks[0].Lang != "fr" || sc.Tracks[1].Lang != "en" || sc.Tracks[2].Lang != "it" || !sc.Tracks[0].Def {
			t.Fatalf("%s scan: %+v", ext, sc)
		}
		for _, want := range []string{"en", "it", "fr"} {
			out, p := servedCopy(t, src, want)
			if p == nil {
				t.Fatalf("%s %s: no patch", ext, want)
			}
			a := ffAudio(t, out)
			shownOnly(t, a, map[string]string{"en": "eng", "it": "ita", "fr": "fre"}[want], map[string]int{"mkv": 3, "mp4": 1}[ext])
			if ext == "mkv" && (a[0].Disposition["default"] != 1 || a[1].Disposition["default"] != 0 || a[2].Disposition["default"] != 0) || a[0].Disposition["default"] != 1 {
				t.Fatalf("%s %s: defaults %+v", ext, want, a)
			}
			decodes(t, out)
			if again, _ := servedCopy(t, out, want); !sameFile(t, again, out) {
				t.Fatalf("%s %s: second patch changes the file", ext, want)
			}
		}
		if _, p := servedCopy(t, src, "de"); p != nil {
			t.Fatalf("%s: no German track, patch", ext)
		}
	}
}

// ---- synthetic Matroska: default flags not written (on), like mkvmerge

func ebEl(id []byte, body ...[]byte) []byte {
	b := bytes.Join(body, nil)
	return append(append(append([]byte(nil), id...), vintN(int64(len(b)), 2)...), b...)
}

func ebU(id []byte, v byte) []byte { return append(append([]byte(nil), id...), 0x81, v) }

func synthMKV(extra func(n int) []byte, after []byte, crc bool) []byte {
	ent := func(n int, typ byte, lang string) []byte {
		return ebEl([]byte{0xAE}, ebU([]byte{0xD7}, byte(n)), ebU([]byte{0x83}, typ), ebEl([]byte{0x86}, []byte("A_AAC")),
			ebEl([]byte{0x22, 0xB5, 0x9C}, []byte(lang)), extra(n))
	}
	kids := [][]byte{ent(1, 1, "und"), ent(2, 2, "fre"), ent(3, 2, "eng")}
	if crc {
		kids = append([][]byte{{0xBF, 0x84, 0, 0, 0, 0}}, kids...)
	}
	tracks := ebEl([]byte{0x16, 0x54, 0xAE, 0x6B}, kids...)
	if crc {
		finishTracks(0, nil, 0, tracks[6:], nil) // computes the CRC of the payload in place
	}
	head := ebEl([]byte{0x1A, 0x45, 0xDF, 0xA3}, ebEl([]byte{0x42, 0x82}, []byte("matroska")))
	seg := append([]byte{0x18, 0x53, 0x80, 0x67, 0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF}, append(tracks, after...)...)
	return append(append(head, seg...), ebEl([]byte{0x1F, 0x43, 0xB6, 0x75}, ebU([]byte{0xE7}, 0))...)
}

func patchBytes(t *testing.T, b []byte, want string) ([]byte, *filePatch) {
	r := bytes.NewReader(b)
	p := mkvAudioPatch(r, int64(len(b)), want)
	if p == nil {
		return b, nil
	}
	out := append([]byte(nil), b...)
	copy(out[p.off:], p.data)
	return out, p
}

func audioOrder(t *testing.T, b []byte) (langs []string, defs []bool) {
	_, el := mkvTracksElem(bytes.NewReader(b), int64(len(b)))
	for _, e := range mkvEntries(el) {
		if e.typ == 2 {
			langs = append(langs, vodLang(e.lang))
			defs = append(defs, e.def)
		}
	}
	return
}

func TestVodAudioImplicitDefaults(t *testing.T) {
	none := func(int) []byte { return nil }
	enabled := func(int) []byte { return ebU([]byte{0xB9}, 1) }
	cases := []struct {
		name  string
		b     []byte
		defs  []bool
		patch bool
	}{
		{"room in a default-valued child", synthMKV(enabled, nil, false), []bool{true, false}, true},
		{"room in the Void after Tracks", synthMKV(none, voidElem(40), false), []bool{true, false}, true},
		{"with CRC-32", synthMKV(enabled, nil, true), []bool{true, false}, true},
		{"no room: order only", synthMKV(none, nil, false), []bool{true, true}, true},
	}
	for _, c := range cases {
		out, p := patchBytes(t, c.b, "en")
		if (p != nil) != c.patch || len(out) != len(c.b) {
			t.Fatalf("%s: patch %v size %d/%d", c.name, p != nil, len(out), len(c.b))
		}
		l, d := audioOrder(t, out)
		if len(l) != 2 || l[0] != "en" || l[1] != "fr" || d[0] != c.defs[0] || d[1] != c.defs[1] {
			t.Fatalf("%s: %v %v", c.name, l, d)
		}
		if c.name == "with CRC-32" {
			_, el := mkvTracksElem(bytes.NewReader(out), int64(len(out)))
			chk := append([]byte(nil), el...)
			finishTracks(0, nil, 0, chk[6:], nil)
			if !bytes.Equal(chk, el) {
				t.Fatalf("CRC-32 not updated")
			}
		}
		if again, _ := patchBytes(t, out, "en"); !bytes.Equal(again, out) {
			t.Fatalf("%s: second patch changes the file", c.name)
		}
		if _, el := mkvTracksElem(bytes.NewReader(out), int64(len(out))); !bytes.Contains(el, []byte("A_XXX")) {
			t.Fatalf("%s: fr not hidden", c.name)
		}
	}
}

func TestPatchedFileRanges(t *testing.T) {
	ffAvailable(t)
	src := ffMake(t, "mkv")
	full, _ := servedCopy(t, src, "en")
	want, _ := os.ReadFile(full)
	f, _ := os.Open(src)
	defer f.Close()
	st, _ := f.Stat()
	r := &patchedFile{f: f, p: audioPatchFor(f, src, st, "en")}
	for i := 0; i < 300; i++ {
		o := rand.Int63n(int64(len(want)))
		n := 1 + rand.Intn(4096)
		r.Seek(o, io.SeekStart)
		b := make([]byte, n)
		k, _ := io.ReadFull(r, b)
		if !bytes.Equal(b[:k], want[o:o+int64(k)]) {
			t.Fatalf("range %d+%d differs", o, n)
		}
	}
}
