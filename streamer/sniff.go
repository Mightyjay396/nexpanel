package main

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"errors"
	"io"
	"io/fs"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

// Watch folders: the real container of a local video file read from its first bytes (not its name), whether it is
// complete (an MP4 without its index, an MKV or AVI shorter than its header says = still downloading or cut) and the
// picture height when the header gives it (MP4 / MKV).

type mediaSniff struct {
	Container string `json:"container,omitempty"`
	State     string `json:"state"` // ok, incomplete, unreadable
	Height    int    `json:"height,omitempty"`
	Error     string `json:"error,omitempty"` // unreadable: "denied" = no read permission for the engine
}

var asfGUID = []byte{0x30, 0x26, 0xB2, 0x75, 0x8E, 0x66, 0xCF, 0x11, 0xA6, 0xD9, 0x00, 0xAA, 0x00, 0x62, 0xCE, 0x6C}

func sniffFile(path string) mediaSniff {
	f, err := os.Open(path)
	if errors.Is(err, fs.ErrPermission) {
		return mediaSniff{State: "unreadable", Error: "denied"}
	}
	if err != nil {
		return mediaSniff{State: "unreadable"}
	}
	defer f.Close()
	st, err := f.Stat()
	if err != nil || st.Size() == 0 {
		return mediaSniff{State: "unreadable"}
	}
	size := st.Size()
	head := make([]byte, 64<<10)
	n, _ := io.ReadFull(f, head)
	head = head[:n]
	switch {
	case n >= 4 && bytes.Equal(head[:4], []byte{0x1A, 0x45, 0xDF, 0xA3}):
		return sniffMKV(head, size)
	case n >= 8 && mp4Top[string(head[4:8])]:
		return sniffMP4(f, size)
	case n >= 12 && string(head[:4]) == "RIFF" && string(head[8:12]) == "AVI ":
		if int64(binary.LittleEndian.Uint32(head[4:8]))+8 > size {
			return mediaSniff{Container: "avi", State: "incomplete"}
		}
		return mediaSniff{Container: "avi", State: "ok"}
	case n >= 4 && string(head[:3]) == "FLV":
		return mediaSniff{Container: "flv", State: "ok"}
	case n >= 16 && bytes.Equal(head[:16], asfGUID):
		return mediaSniff{Container: "wmv", State: "ok"}
	case n >= 4 && head[0] == 0 && head[1] == 0 && head[2] == 1 && head[3] == 0xBA:
		return mediaSniff{Container: "mpg", State: "ok"}
	case tsAt(head, 0, 188) || tsAt(head, 4, 192) || tsAt(head, 0, 204):
		return mediaSniff{Container: "ts", State: "ok"}
	}
	return mediaSniff{State: "unreadable"}
}

func tsAt(b []byte, off, step int) bool {
	if len(b) < off+2*step+1 {
		return false
	}
	return b[off] == 0x47 && b[off+step] == 0x47 && b[off+2*step] == 0x47
}

var mp4Top = map[string]bool{"ftyp": true, "moov": true, "mdat": true, "free": true, "skip": true, "wide": true, "pnot": true}

// sniffMP4 walks the top-level boxes (a few reads, the media data is skipped): no moov, or a box going past the end
// of the file = incomplete
func sniffMP4(f *os.File, size int64) mediaSniff {
	r := mediaSniff{Container: "mov", State: "ok"}
	moov := false
	hdr := make([]byte, 16)
	for off, i := int64(0), 0; off < size && i < 10000; i++ {
		if size-off < 8 {
			r.State = "incomplete"
			return r
		}
		if _, err := f.ReadAt(hdr, off); err != nil && err != io.EOF {
			return mediaSniff{State: "unreadable"}
		}
		bsz, typ, hl := int64(binary.BigEndian.Uint32(hdr)), string(hdr[4:8]), int64(8)
		switch bsz {
		case 0:
			bsz = size - off
		case 1:
			bsz, hl = int64(binary.BigEndian.Uint64(hdr[8:])), 16
		}
		if bsz < hl {
			return mediaSniff{State: "unreadable"}
		}
		if off+bsz > size {
			r.State = "incomplete"
			return r
		}
		switch typ {
		case "ftyp":
			b := make([]byte, 4)
			if _, err := f.ReadAt(b, off+hl); err == nil {
				r.Container = mp4Brand(string(b))
			}
		case "moov":
			moov = true
			r.Height = mp4Height(f, off+hl, off+bsz)
		}
		off += bsz
	}
	if !moov {
		r.State = "incomplete"
	}
	return r
}

func mp4Brand(b string) string {
	switch {
	case b == "qt  ":
		return "mov"
	case b == "M4V " || b == "M4VH" || b == "M4VP":
		return "m4v"
	case len(b) == 4 && (b[:3] == "3gp" || b[:3] == "3g2"):
		return "3gp"
	}
	return "mp4"
}

// mp4Height: the largest tkhd height of moov's tracks (audio tracks have none)
func mp4Height(f *os.File, start, end int64) int {
	best := 0
	hdr := make([]byte, 8)
	var walk func(s, e int64, depth int)
	walk = func(s, e int64, depth int) {
		for off, i := s, 0; off+8 <= e && i < 2000; i++ {
			if _, err := f.ReadAt(hdr, off); err != nil {
				return
			}
			bsz, typ := int64(binary.BigEndian.Uint32(hdr)), string(hdr[4:8])
			if bsz < 8 || off+bsz > e {
				return
			}
			switch {
			case typ == "trak" && depth == 0:
				walk(off+8, off+bsz, 1)
			case typ == "tkhd" && depth == 1 && bsz >= 92:
				b := make([]byte, min(bsz-8, 96))
				if _, err := f.ReadAt(b, off+8); err == nil {
					at := 80
					if b[0] == 1 {
						at = 92
					}
					if len(b) >= at+4 {
						best = max(best, int(binary.BigEndian.Uint32(b[at:])>>16))
					}
				}
			}
			off += bsz
		}
	}
	walk(start, end, 0)
	return best
}

// EBML: element ids keep their length marker, sizes drop it (all ones = unknown size)
func ebmlID(b []byte, i int) (uint32, int) {
	if i >= len(b) || b[i] == 0 {
		return 0, 0
	}
	l := 1
	for m := byte(0x80); b[i]&m == 0 && l < 4; m >>= 1 {
		l++
	}
	if i+l > len(b) {
		return 0, 0
	}
	var id uint32
	for k := 0; k < l; k++ {
		id = id<<8 | uint32(b[i+k])
	}
	return id, l
}

func ebmlSize(b []byte, i int) (int64, int, bool) {
	if i >= len(b) || b[i] == 0 {
		return 0, 0, false
	}
	l := 1
	m := byte(0x80)
	for ; b[i]&m == 0; m >>= 1 {
		l++
	}
	if i+l > len(b) {
		return 0, 0, false
	}
	v := int64(b[i] & (m - 1))
	ones := v == int64(m-1)
	for k := 1; k < l; k++ {
		v = v<<8 | int64(b[i+k])
		ones = ones && b[i+k] == 0xFF
	}
	return v, l, ones
}

func sniffMKV(b []byte, size int64) mediaSniff {
	r := mediaSniff{Container: "mkv", State: "ok"}
	_, il := ebmlID(b, 0)
	hsz, sl, _ := ebmlSize(b, il)
	body := il + sl
	if sl == 0 || int64(body)+hsz > int64(len(b)) {
		return mediaSniff{State: "unreadable"}
	}
	for i := body; i < body+int(hsz); {
		id, l1 := ebmlID(b, i)
		sz, l2, _ := ebmlSize(b, i+l1)
		if l1 == 0 || l2 == 0 || i+l1+l2+int(sz) > body+int(hsz) {
			break
		}
		if id == 0x4282 && string(b[i+l1+l2:i+l1+l2+int(sz)]) == "webm" {
			r.Container = "webm"
		}
		i += l1 + l2 + int(sz)
	}
	seg := body + int(hsz)
	id, l1 := ebmlID(b, seg)
	sz, l2, unknown := ebmlSize(b, seg+l1)
	if id != 0x18538067 || l2 == 0 {
		return mediaSniff{State: "unreadable"}
	}
	if !unknown && int64(seg+l1+l2)+sz > size {
		r.State = "incomplete"
	}
	r.Height = mkvHeight(b[min(seg+l1+l2, len(b)):])
	return r
}

// mkvHeight: PixelHeight of the first video track when the Tracks element is in the first bytes (it nearly always is)
func mkvHeight(b []byte) int {
	for i := 0; i < len(b); {
		id, l1 := ebmlID(b, i)
		sz, l2, unknown := ebmlSize(b, i+l1)
		if l1 == 0 || l2 == 0 || unknown {
			return 0
		}
		p := i + l1 + l2
		end := p + int(sz)
		switch id {
		case 0x1654AE6B, 0xAE, 0xE0: // Tracks, TrackEntry, Video
			if h := mkvHeight(b[p:min(end, len(b))]); h > 0 {
				return h
			}
		case 0xBA: // PixelHeight
			if end <= len(b) && sz <= 4 {
				h := 0
				for _, c := range b[p:end] {
					h = h<<8 | int(c)
				}
				return h
			}
		case 0x1F43B675: // Cluster: the tracks were before it
			return 0
		}
		i = end
	}
	return 0
}

type sniffKey struct {
	path        string
	size, mtime int64
}

var (
	sniffMu    sync.Mutex
	sniffCache = map[sniffKey]mediaSniff{}
)

// handleSniff reads the headers of the given files of this server (watch folders); results are kept while a file is unchanged
func handleSniff(w http.ResponseWriter, r *http.Request) {
	var req struct {
		Paths []string `json:"paths"`
	}
	json.NewDecoder(io.LimitReader(r.Body, 32<<20)).Decode(&req)
	res := make([]mediaSniff, len(req.Paths))
	var wg sync.WaitGroup
	sem := make(chan struct{}, 8) // several disks / a RAID answer faster to parallel reads
	for i, p := range req.Paths {
		wg.Add(1)
		sem <- struct{}{}
		go func(i int, p string) {
			defer func() { <-sem; wg.Done() }()
			if strings.HasPrefix(p, "http://") || strings.HasPrefix(p, "https://") {
				res[i] = sniffURL(p)
			} else {
				res[i] = sniffCached(p)
			}
		}(i, p)
	}
	wg.Wait()
	out := make(map[string]mediaSniff, len(req.Paths))
	for i, p := range req.Paths {
		out[p] = res[i]
	}
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]any{"files": out})
}

func sniffCached(p string) mediaSniff {
	st, err := os.Stat(p)
	if err != nil || !st.Mode().IsRegular() {
		return mediaSniff{State: "unreadable"}
	}
	k := sniffKey{p, st.Size(), st.ModTime().UnixNano()}
	sniffMu.Lock()
	s, ok := sniffCache[k]
	sniffMu.Unlock()
	if ok {
		return s
	}
	s = sniffFile(p)
	if s.Error == "denied" { // a chmod does not change the date: read it again next time
		return s
	}
	sniffMu.Lock()
	if len(sniffCache) > 500000 {
		clear(sniffCache)
	}
	sniffCache[k] = s
	sniffMu.Unlock()
	return s
}

var vodMime = map[string]string{"mp4": "video/mp4", "m4v": "video/x-m4v", "mov": "video/quicktime", "mkv": "video/x-matroska", "webm": "video/webm",
	"avi": "video/x-msvideo", "ts": "video/mp2t", "mpg": "video/mpeg", "mpeg": "video/mpeg", "flv": "video/x-flv", "wmv": "video/x-ms-wmv", "3gp": "video/3gpp"}

var sniffHTTP = &http.Client{Timeout: 12 * time.Second}

// a link (movie / episode added by hand or from an M3U list): its container from its first 64 KB (Range request)
func sniffURL(u string) mediaSniff {
	req, err := http.NewRequest("GET", u, nil)
	if err != nil {
		return mediaSniff{State: "unreadable"}
	}
	req.Header.Set("Range", "bytes=0-65535")
	req.Header.Set("User-Agent", "Mozilla/5.0 (NexPanel)")
	resp, err := sniffHTTP.Do(req)
	if err != nil {
		return mediaSniff{State: "unreadable"}
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK && resp.StatusCode != http.StatusPartialContent {
		return mediaSniff{State: "unreadable"}
	}
	head, _ := io.ReadAll(io.LimitReader(resp.Body, 64<<10))
	if c := sniffHead(head); c != "" {
		return mediaSniff{Container: c, State: "ok"}
	}
	return mediaSniff{State: "unreadable"}
}

// container of the first bytes only (no completeness check)
func sniffHead(head []byte) string {
	n := len(head)
	switch {
	case n >= 4 && bytes.Equal(head[:4], []byte{0x1A, 0x45, 0xDF, 0xA3}):
		return sniffMKV(head, 1<<62).Container
	case n >= 12 && string(head[4:8]) == "ftyp":
		return mp4Brand(string(head[8:12]))
	case n >= 8 && mp4Top[string(head[4:8])]:
		return "mov"
	case n >= 12 && string(head[:4]) == "RIFF" && string(head[8:12]) == "AVI ":
		return "avi"
	case n >= 4 && string(head[:3]) == "FLV":
		return "flv"
	case n >= 16 && bytes.Equal(head[:16], asfGUID):
		return "wmv"
	case n >= 4 && head[0] == 0 && head[1] == 0 && head[2] == 1 && head[3] == 0xBA:
		return "mpg"
	case tsAt(head, 0, 188) || tsAt(head, 4, 192) || tsAt(head, 0, 204):
		return "ts"
	}
	return ""
}

// "<series folder>/.titles.json" {"S02E05": "Title"}: episode titles TVDB does not have (XC VM TvdbFallback)
func handleTitles(w http.ResponseWriter, r *http.Request) {
	var req struct {
		Dir string `json:"dir"`
	}
	json.NewDecoder(io.LimitReader(r.Body, 64<<10)).Decode(&req)
	out := map[string]string{}
	if req.Dir != "" && filepath.IsAbs(req.Dir) {
		if f, err := os.Open(filepath.Join(filepath.Clean(req.Dir), ".titles.json")); err == nil {
			json.NewDecoder(io.LimitReader(f, 1<<20)).Decode(&out)
			f.Close()
		}
	}
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]any{"titles": out})
}
