package main

import (
	"bytes"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
)

// aviToTS: an AVI file through the created channel path (demuxer, TS muxer), like playItem without the pacing
func aviToTS(t *testing.T, path string) ([]byte, []*avPacket) {
	t.Helper()
	f, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	st, _ := f.Stat()
	d, err := openDemux(".avi", f, st.Size(), f)
	if err != nil {
		t.Fatal(err)
	}
	defer d.close()
	m := newTSMux(d.tracks())
	m.psi()
	var out bytes.Buffer
	var pks []*avPacket
	for {
		pk, err := d.next()
		if err != nil {
			break
		}
		pks = append(pks, pk)
		s := m.stream(pk.tr)
		m.write([]muxSample{{st: s, pts: pk.pts + 90000, dts: pk.dts + 90000, data: esData(pk.tr, &mp4Sample{data: pk.data, key: pk.key}), key: pk.key}})
		out.Write(m.take())
	}
	return out.Bytes(), pks
}

func ffmpegAVI(t *testing.T, args ...string) string {
	t.Helper()
	if _, err := exec.LookPath("ffmpeg"); err != nil {
		t.Skip("ffmpeg not installed")
	}
	p := filepath.Join(t.TempDir(), "in.avi")
	a := append([]string{"-loglevel", "error", "-f", "lavfi", "-i", "testsrc=size=320x240:rate=25", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=44100",
		"-t", "8"}, args...)
	if out, err := exec.Command("ffmpeg", append(a, "-y", p)...).CombinedOutput(); err != nil {
		t.Skipf("ffmpeg: %v %s", err, out)
	}
	return p
}

// checkTS: ffmpeg decodes the TS without errors; video display times strictly grow; frames and sound length as in the AVI
func checkTS(t *testing.T, ts []byte, pks []*avPacket, wantFrames int, wantSecs float64) {
	t.Helper()
	var vpts []int64
	var aEnd, vEnd int64
	keys := 0
	for _, pk := range pks {
		if pk.pts < pk.dts {
			t.Fatalf("pts %d before dts %d", pk.pts, pk.dts)
		}
		if pk.tr.kind == "vide" {
			vpts = append(vpts, pk.pts)
			vEnd = max(vEnd, pk.pts)
			if pk.key {
				keys++
			}
		} else {
			aEnd = max(aEnd, pk.pts)
		}
	}
	if wantFrames > 0 && (len(vpts) < wantFrames-2 || len(vpts) > wantFrames+2) {
		t.Fatalf("%d video frames, want about %d", len(vpts), wantFrames)
	}
	if keys == 0 {
		t.Fatal("no keyframe")
	}
	sorted := append([]int64(nil), vpts...)
	for i := 1; i < len(sorted); i++ {
		for j := i; j > 0 && sorted[j] < sorted[j-1]; j-- {
			sorted[j], sorted[j-1] = sorted[j-1], sorted[j]
		}
	}
	for i := 1; i < len(sorted); i++ {
		if sorted[i] == sorted[i-1] {
			t.Fatalf("two frames show at %d", sorted[i])
		}
	}
	if wantSecs > 0 {
		if d := float64(vEnd)/90000 - wantSecs; d < -0.3 || d > 0.3 {
			t.Fatalf("video ends at %.2f s, want %.2f", float64(vEnd)/90000, wantSecs)
		}
		if d := float64(aEnd-vEnd) / 90000; d < -0.4 || d > 0.4 {
			t.Fatalf("sound ends %.2f s away from the picture", d)
		}
	}
	p := filepath.Join(t.TempDir(), "out.ts")
	os.WriteFile(p, ts, 0o644)
	out, err := exec.Command("ffmpeg", "-v", "error", "-i", p, "-f", "null", "-").CombinedOutput()
	if err != nil || strings.Contains(string(out), "rror") {
		t.Fatalf("ffmpeg decoding the TS: %v %s", err, out)
	}
	pr, _ := exec.Command("ffprobe", "-v", "error", "-select_streams", "v:0", "-count_frames", "-show_entries", "stream=codec_name,nb_read_frames", "-of", "csv=p=0", p).Output()
	f := strings.Split(strings.SplitN(strings.TrimSpace(string(pr)), "\n", 2)[0], ",")
	if len(f) != 2 || f[0] != "mpeg4" {
		t.Fatalf("ffprobe of the TS: %q", pr)
	}
	if n, _ := strconv.Atoi(f[1]); wantFrames > 0 && (n < wantFrames-3 || n > wantFrames+2) {
		t.Fatalf("ffmpeg decodes %d frames, want about %d", n, wantFrames)
	}
}

// samePictures: the TS shows the same pictures in the same order as ffmpeg reading the AVI itself (display order right)
func samePictures(t *testing.T, avi string, ts []byte, frames int) {
	t.Helper()
	p := filepath.Join(t.TempDir(), "cmp.ts")
	os.WriteFile(p, ts, 0o644)
	hashes := func(f string) []string {
		out, err := exec.Command("ffmpeg", "-v", "error", "-i", f, "-an", "-frames:v", strconv.Itoa(frames), "-f", "framemd5", "-").Output()
		if err != nil {
			t.Fatalf("framemd5 %s: %v", f, err)
		}
		var h []string
		for _, l := range strings.Split(string(out), "\n") {
			if c := strings.Split(l, ","); len(c) == 6 && !strings.HasPrefix(l, "#") {
				h = append(h, strings.TrimSpace(c[5]))
			}
		}
		return h
	}
	a, b := hashes(avi), hashes(p)
	if len(a) == 0 || len(b) < len(a)-1 {
		t.Fatalf("pictures: %d from the AVI, %d from the TS", len(a), len(b))
	}
	for i := 0; i < min(len(a), len(b)); i++ {
		if a[i] != b[i] {
			t.Fatalf("picture %d differs (display order wrong)", i)
		}
	}
}

func TestAVIXvidBFramesMP3(t *testing.T) {
	p := ffmpegAVI(t, "-c:v", "mpeg4", "-vtag", "XVID", "-bf", "2", "-g", "50", "-q:v", "5", "-c:a", "libmp3lame", "-b:a", "128k")
	ts, pks := aviToTS(t, p)
	checkTS(t, ts, pks, 200, 7.96)
	samePictures(t, p, ts, 200)
	var b, i int
	for _, pk := range pks {
		if pk.tr.kind == "vide" && pk.pts > pk.dts+3600 {
			b++ // an I / P frame shown after the B-frames decoded behind it
		}
		if pk.tr.kind == "vide" && pk.key {
			i++
		}
	}
	if b == 0 || i < 4 {
		t.Fatalf("B-frame reorder not seen (%d frames shown later, %d keyframes)", b, i)
	}
}

func TestAVINoBFramesAC3(t *testing.T) {
	p := ffmpegAVI(t, "-c:v", "mpeg4", "-vtag", "DIVX", "-bf", "0", "-g", "25", "-c:a", "ac3", "-b:a", "192k", "-ar", "48000")
	ts, pks := aviToTS(t, p)
	checkTS(t, ts, pks, 200, 7.96)
	for _, pk := range pks {
		if pk.tr.kind == "vide" && pk.pts != pk.dts+3600 {
			t.Fatalf("no B-frames: each frame shows one frame after its decode time (pts %d dts %d)", pk.pts, pk.dts)
		}
	}
}

func TestAVIStartCodesAndVOL(t *testing.T) {
	// VOL of a 640x352 XviD file, 25 fps (resolution 25 -> 5 bits of time increment)
	vol := []byte{0x00, 0x00, 0x01, 0x20, 0x00, 0x84, 0x40, 0xFA, 0x28, 0x50, 0x20, 0xB0, 0x21, 0x1F}
	inc, w, h, ok := mp4vVOL(vol[4:])
	if !ok || inc == 0 {
		t.Fatalf("VOL not read: inc %d %dx%d %v", inc, w, h, ok)
	}
	if got := startCodes(append(append([]byte{1, 2}, vol...), 0, 0, 1, 0xB6, 0x10)); len(got) != 2 || got[0] != 2 {
		t.Fatalf("start codes %v", got)
	}
}

// real files (old TV rips: XviD with B-frames, DivX packed B-frames): AVI_SAMPLES=/tmp/avis
func TestAVISamples(t *testing.T) {
	dir := os.Getenv("AVI_SAMPLES")
	if dir == "" {
		t.Skip("AVI_SAMPLES not set")
	}
	files, _ := filepath.Glob(filepath.Join(dir, "*.avi"))
	for _, f := range files {
		t.Run(filepath.Base(f), func(t *testing.T) {
			ts, pks := aviToTS(t, f)
			var nv int
			var vEnd, aEnd int64
			for _, pk := range pks {
				if pk.tr.kind == "vide" {
					nv++
					vEnd = max(vEnd, pk.pts)
				} else {
					aEnd = max(aEnd, pk.pts)
				}
			}
			out, _ := exec.Command("ffprobe", "-v", "error", "-select_streams", "v:0", "-count_packets", "-show_entries", "stream=nb_read_packets", "-of", "csv=p=0", f).Output()
			t.Logf("%d video frames (ffprobe: %s packets), video ends %.2f s, sound ends %.2f s, TS %d MB", nv, strings.TrimSpace(string(out)), float64(vEnd)/90000, float64(aEnd)/90000, len(ts)>>20)
			checkTS(t, ts, pks, 0, 0)
			samePictures(t, f, ts, 600)
			if d := float64(aEnd-vEnd) / 90000; d < -1 || d > 1 {
				t.Fatalf("sound and picture end %.2f s apart", d)
			}
			os.WriteFile(f+".ts", ts, 0o644)
		})
	}
}

// a created channel set to French sends only the French sound of each item (Matroska codes fre / fr-CA too)
func TestItemTracksLanguage(t *testing.T) {
	v := &mp4Track{kind: "vide", codec: "avc"}
	fr := &mp4Track{kind: "soun", codec: "aac", lang: iso639("fr-CA")}
	fre := &mp4Track{kind: "soun", codec: "ac3", lang: "fre"}
	en := &mp4Track{kind: "soun", codec: "eac3", lang: "eng"}
	names := func(l []*mp4Track) string {
		var s []string
		for _, x := range l {
			s = append(s, x.kind+":"+x.lang)
		}
		return strings.Join(s, ",")
	}
	cases := []struct {
		in   []*mp4Track
		want []string
		out  string
	}{
		{[]*mp4Track{v, en, fr}, []string{"fr:*:*"}, "vide:,soun:fra"},
		{[]*mp4Track{v, en, fre}, []string{"fr:*:*"}, "vide:,soun:fre"},
		{[]*mp4Track{v, fr, en}, []string{"en:*:*"}, "vide:,soun:eng"},
		{[]*mp4Track{v, en}, []string{"fr:*:*"}, "vide:,soun:eng"},
		{[]*mp4Track{v, en, fr}, nil, "vide:,soun:eng,soun:fra"},
	}
	for i, c := range cases {
		if got := names(itemTracks(c.in, c.want)); got != c.out {
			t.Fatalf("case %d: %s, want %s", i, got, c.out)
		}
	}
	if iso639("fre") != "fra" || iso639("ger") != "deu" || iso639("fra") != "fra" {
		t.Fatal("bibliographic language codes")
	}
}

// no language chosen: every track, the file's default one first (Matroska FlagDefault)
func TestItemTracksDefault(t *testing.T) {
	v := &mp4Track{kind: "vide", codec: "avc"}
	en := &mp4Track{kind: "soun", codec: "ac3", lang: "eng", nodef: true}
	fr := &mp4Track{kind: "soun", codec: "aac", lang: "fre"}
	de := &mp4Track{kind: "soun", codec: "aac", lang: "ger", nodef: true}
	got := itemTracks([]*mp4Track{v, en, fr, de}, nil)
	if len(got) != 4 || got[0] != v || got[1] != fr || got[2] != en || got[3] != de {
		t.Fatalf("default track first: %v", got)
	}
	all := []*mp4Track{v, {kind: "soun", lang: "eng"}, {kind: "soun", lang: "fre"}}
	if got := itemTracks(all, nil); len(got) != 3 || got[1].lang != "eng" {
		t.Fatal("no flag: file order kept")
	}
}
