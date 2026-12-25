package main

// VOD audio languages: the scan reads the audio tracks of each file (Movies / Series > Audio languages), and a language
// version of a movie / episode plays with its language as the first, default audio track and the only one the apps
// see: the other tracks get an unknown codec and no channels (apps that pick the highest bitrate, like IPTV Smarters,
// cannot start on them; their blocks stay in the file and are skipped). The file's track list is rewritten in place
// (same size: no remux, no copy), so byte ranges, seeking and the start time stay as they are.

import (
	"encoding/binary"
	"encoding/json"
	"hash/crc32"
	"io"
	"net/http"
	"os"
	"strings"
	"sync"
)

type audioTrack struct {
	N     int    `json:"n"`
	Lang  string `json:"lang"`
	Raw   string `json:"raw,omitempty"`
	Name  string `json:"name,omitempty"`
	Codec string `json:"codec,omitempty"`
	Def   bool   `json:"def"`
}

type audioScan struct {
	State  string       `json:"state"` // ok | none (not MKV / MP4) | unreadable
	Tracks []audioTrack `json:"tracks"`
}

var langCodes = map[string]string{
	"fre": "fr", "fra": "fr", "eng": "en", "spa": "es", "ita": "it", "ger": "de", "deu": "de", "por": "pt", "dut": "nl", "nld": "nl",
	"rus": "ru", "ara": "ar", "chi": "zh", "zho": "zh", "jpn": "ja", "kor": "ko", "hin": "hi", "tur": "tr", "pol": "pl", "swe": "sv",
	"nor": "no", "nob": "no", "dan": "da", "fin": "fi", "gre": "el", "ell": "el", "heb": "he", "hun": "hu", "cze": "cs", "ces": "cs",
	"rum": "ro", "ron": "ro", "ukr": "uk", "per": "fa", "fas": "fa", "vie": "vi", "tha": "th", "ind": "id", "may": "ms", "msa": "ms",
	"tam": "ta", "tel": "te", "pan": "pa", "urd": "ur", "ben": "bn", "cat": "ca", "baq": "eu", "eus": "eu", "glg": "gl", "bul": "bg",
	"hrv": "hr", "srp": "sr", "slv": "sl", "slo": "sk", "slk": "sk", "lit": "lt", "lav": "lv", "est": "et", "ice": "is", "isl": "is",
	"alb": "sq", "sqi": "sq", "mac": "mk", "mkd": "mk", "arm": "hy", "hye": "hy", "geo": "ka", "kat": "ka", "fil": "tl", "tgl": "tl",
}

// two letters (ISO 639-1) for the codes files carry: "fre", "fra", "fr-CA" -> "fr"; none / undetermined -> ""
func vodLang(raw string) string {
	l := strings.ToLower(strings.Trim(raw, " \t'\"`")) // 'fra' as some muxers write it
	if i := strings.IndexAny(l, "-_"); i > 0 {
		l = l[:i]
	}
	switch {
	case l == "" || l == "und" || l == "mul" || l == "zxx" || l == "mis":
		return ""
	case len(l) == 2:
		return l
	}
	if c, ok := langCodes[l]; ok {
		return c
	}
	return l
}

// handleAudioTracks reads the audio tracks of the given files of this server
func handleAudioTracks(w http.ResponseWriter, r *http.Request) {
	var req struct {
		Paths []string `json:"paths"`
	}
	json.NewDecoder(io.LimitReader(r.Body, 32<<20)).Decode(&req)
	res := make([]audioScan, len(req.Paths))
	var wg sync.WaitGroup
	sem := make(chan struct{}, 8)
	for i, p := range req.Paths {
		wg.Add(1)
		sem <- struct{}{}
		go func(i int, p string) {
			defer func() { <-sem; wg.Done() }()
			res[i] = scanAudio(strings.TrimPrefix(p, "file://"))
		}(i, p)
	}
	wg.Wait()
	out := make(map[string]audioScan, len(req.Paths))
	for i, p := range req.Paths {
		out[p] = res[i]
	}
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]any{"files": out})
}

func scanAudio(path string) audioScan {
	f, err := os.Open(path)
	if err != nil {
		return audioScan{State: "unreadable"}
	}
	defer f.Close()
	st, err := f.Stat()
	if err != nil || !st.Mode().IsRegular() {
		return audioScan{State: "unreadable"}
	}
	var t []audioTrack
	ok := false
	switch fileKind(f) {
	case "mkv":
		if off, el := mkvTracksElem(f, st.Size()); off >= 0 {
			for _, e := range mkvEntries(el) {
				if e.typ == 2 {
					t = append(t, e.track())
				}
			}
			ok = true
		}
	case "mp4":
		if _, moov := mp4Moov(f, st.Size()); moov != nil {
			for _, k := range mp4Traks(moov) {
				if k.audio {
					t = append(t, k.t)
				}
			}
			ok = true
		}
	default:
		return audioScan{State: "none", Tracks: []audioTrack{}}
	}
	if !ok {
		return audioScan{State: "unreadable", Tracks: []audioTrack{}}
	}
	for i := range t {
		t[i].N = i + 1
	}
	if t == nil {
		t = []audioTrack{}
	}
	return audioScan{State: "ok", Tracks: t}
}

func fileKind(f io.ReaderAt) string {
	b := make([]byte, 12)
	if n, _ := f.ReadAt(b, 0); n < 12 {
		return ""
	}
	switch {
	case binary.BigEndian.Uint32(b) == 0x1A45DFA3:
		return "mkv"
	case string(b[4:8]) == "ftyp":
		return "mp4"
	}
	return ""
}

// ---- Matroska

// the Tracks element (header included) and its offset in the file; -1 when not found
func mkvTracksElem(f io.ReaderAt, size int64) (int64, []byte) {
	// the first 64 KB nearly always hold it (or the SeekHead that points to it): a scan of every file stays light
	if off, el := mkvTracksIn(f, size, 64<<10); off >= 0 || size <= 64<<10 {
		return off, el
	}
	return mkvTracksIn(f, size, 1<<20)
}

func mkvTracksIn(f io.ReaderAt, size, n0 int64) (int64, []byte) {
	head := make([]byte, min(size, n0))
	n, _ := f.ReadAt(head, 0)
	head = head[:n]
	_, il := ebmlID(head, 0)
	hsz, sl, _ := ebmlSize(head, il)
	if il == 0 || sl == 0 {
		return -1, nil
	}
	seg := il + sl + int(hsz)
	id, l1 := ebmlID(head, seg)
	_, l2, _ := ebmlSize(head, seg+l1)
	if id != 0x18538067 || l2 == 0 {
		return -1, nil
	}
	data := int64(seg + l1 + l2)
	at := int64(-1)
	for i := int(data); i < len(head); {
		id, a := ebmlID(head, i)
		sz, b, unknown := ebmlSize(head, i+a)
		if a == 0 || b == 0 || unknown {
			break
		}
		if id == 0x1654AE6B {
			at = int64(i)
			break
		}
		if id == 0x114D9B74 && at < 0 {
			if p := mkvSeek(head[i+a+b:min(i+a+b+int(sz), len(head))], 0x1654AE6B); p >= 0 {
				at = data + p
			}
		}
		if id == 0x1F43B675 {
			break
		}
		i += a + b + int(sz)
	}
	if at < 0 || at >= size {
		return -1, nil
	}
	h := make([]byte, 16)
	n, _ = f.ReadAt(h, at)
	id, a := ebmlID(h[:n], 0)
	sz, b, unknown := ebmlSize(h[:n], a)
	if id != 0x1654AE6B || a == 0 || b == 0 || unknown || sz > 4<<20 || at+int64(a+b)+sz > size {
		return -1, nil
	}
	el := make([]byte, a+b+int(sz))
	if n, _ := f.ReadAt(el, at); n != len(el) {
		return -1, nil
	}
	return at, el
}

// SeekHead: the position (from the segment's data) of element want, -1 if not listed
func mkvSeek(b []byte, want uint32) int64 {
	for i := 0; i < len(b); {
		id, a := ebmlID(b, i)
		sz, l, _ := ebmlSize(b, i+a)
		if a == 0 || l == 0 || i+a+l+int(sz) > len(b) {
			return -1
		}
		if id == 0x4DBB {
			var sid uint32
			pos := int64(-1)
			s := b[i+a+l : i+a+l+int(sz)]
			for j := 0; j < len(s); {
				cid, ca := ebmlID(s, j)
				csz, cl, _ := ebmlSize(s, j+ca)
				if ca == 0 || cl == 0 || j+ca+cl+int(csz) > len(s) {
					break
				}
				v := s[j+ca+cl : j+ca+cl+int(csz)]
				if cid == 0x53AB {
					for _, c := range v {
						sid = sid<<8 | uint32(c)
					}
				} else if cid == 0x53AC {
					pos = 0
					for _, c := range v {
						pos = pos<<8 | int64(c)
					}
				}
				j += ca + cl + int(csz)
			}
			if sid == want && pos >= 0 {
				return pos
			}
		}
		i += a + l + int(sz)
	}
	return -1
}

type vaEl struct {
	id         uint32
	start, end int // whole element in its parent's payload
	data       int // where its payload starts
}

func ebmlChildren(b []byte) []vaEl {
	var out []vaEl
	for i := 0; i < len(b); {
		id, a := ebmlID(b, i)
		sz, l, unknown := ebmlSize(b, i+a)
		if a == 0 || l == 0 || unknown || i+a+l+int(sz) > len(b) {
			return out
		}
		out = append(out, vaEl{id, i, i + a + l + int(sz), i + a + l})
		i += a + l + int(sz)
	}
	return out
}

type mkvEntry struct {
	raw               []byte
	typ               int
	lang, name, codec string
	langSet           bool
	def               bool
	defAt, defLen     int // FlagDefault value in raw, -1 = not written (default on)
	kids              []vaEl
	hdr               int // header length of the TrackEntry
}

func (e mkvEntry) track() audioTrack {
	return audioTrack{Lang: vodLang(e.lang), Raw: e.lang, Name: e.name, Codec: strings.ToLower(strings.TrimPrefix(e.codec, "A_")), Def: e.def}
}

func uintOf(b []byte) uint64 {
	var v uint64
	for _, c := range b {
		v = v<<8 | uint64(c)
	}
	return v
}

// the TrackEntry children of a Tracks element (header included), in order
func mkvEntries(el []byte) []mkvEntry {
	_, a := ebmlID(el, 0)
	_, l, _ := ebmlSize(el, a)
	var out []mkvEntry
	for _, c := range ebmlChildren(el[a+l:]) {
		if c.id == 0xAE {
			out = append(out, parseEntry(el[a+l+c.start:a+l+c.end], c.data-c.start))
		}
	}
	return out
}

func parseEntry(raw []byte, hdr int) mkvEntry {
	e := mkvEntry{raw: raw, hdr: hdr, def: true, defAt: -1, lang: "eng"}
	e.kids = ebmlChildren(raw[hdr:])
	for _, k := range e.kids {
		v := raw[hdr+k.data : hdr+k.end]
		switch k.id {
		case 0x83:
			e.typ = int(uintOf(v))
		case 0x88:
			e.def = uintOf(v) != 0
			e.defAt, e.defLen = hdr+k.data, len(v)
		case 0x22B59C:
			if !e.langSet {
				e.lang = strings.TrimRight(string(v), "\x00")
			}
		case 0x22B59D: // BCP 47 wins over the old language code
			e.lang, e.langSet = strings.TrimRight(string(v), "\x00"), true
		case 0x536E:
			e.name = strings.TrimRight(string(v), "\x00")
		case 0x86:
			e.codec = strings.TrimRight(string(v), "\x00")
		}
	}
	return e
}

// vint of exactly n bytes, nil if v does not fit
func vintN(v int64, n int) []byte {
	if n < 1 || n > 8 || v >= int64(1)<<(7*n)-1 {
		return nil
	}
	b := make([]byte, n)
	for i := n - 1; i >= 0; i-- {
		b[i] = byte(v)
		v >>= 8
	}
	b[0] |= byte(0x80 >> (n - 1))
	return b
}

// an element of exactly t bytes: FlagDefault = v (t from 3 to 10), or a Void (t >= 2)
func flagElem(v byte, t int) []byte {
	if t < 3 || t > 10 {
		return nil
	}
	b := append([]byte{0x88}, vintN(int64(t-2), 1)...)
	b = append(b, make([]byte, t-2)...)
	b[t-1] = v
	return b
}

func voidElem(t int) []byte {
	for n := 1; n <= 8; n++ {
		if s := vintN(int64(t-1-n), n); s != nil && t-1-n >= 0 {
			return append(append([]byte{0xEC}, s...), make([]byte, t-1-n)...)
		}
	}
	return nil
}

// a child written with its default value: dropping it frees its bytes (FlagEnabled 1, FlagLacing 1, CodecDecodeAll 1,
// FlagForced 0, MinCache 0, MaxBlockAdditionID 0) or a Void
func droppable(raw []byte, hdr int, k vaEl) bool {
	v := raw[hdr+k.data : hdr+k.end]
	switch k.id {
	case 0xEC:
		return true
	case 0xB9, 0x9C, 0xAA:
		return uintOf(v) == 1
	case 0x55AA, 0x6DE7, 0x55EE:
		return uintOf(v) == 0
	}
	return false
}

// entry with its FlagDefault set to on; a missing flag that must be off is written in the room of a child at its
// default value; grow = the bytes it still needs (the flag, 3 bytes) when there is no such child
func (e mkvEntry) withDefault(on bool) (out []byte, grow int) {
	out = append([]byte(nil), e.raw...)
	v := byte(0)
	if on {
		v = 1
	}
	if e.defAt >= 0 {
		for i := 0; i < e.defLen; i++ {
			out[e.defAt+i] = 0
		}
		out[e.defAt+e.defLen-1] = v
		return out, 0
	}
	if on {
		return out, 0
	}
	for _, k := range e.kids {
		if t := k.end - k.start; t >= 3 && t <= 10 && droppable(e.raw, e.hdr, k) {
			copy(out[e.hdr+k.start:], flagElem(0, t))
			return out, 0
		}
	}
	body := append(append([]byte(nil), e.raw[e.hdr:]...), 0x88, 0x81, 0x00)
	id := e.raw[:e.hdr-sizeLen(e.raw, e.hdr)]
	s := vintN(int64(len(body)), sizeLen(e.raw, e.hdr))
	if s == nil {
		return out, 0
	}
	return append(append(append([]byte(nil), id...), s...), body...), 3
}

// a track the version does not show, written over out (the entry, same offsets): an unknown codec (players skip the
// track, or cannot pick it) and no channels (ffmpeg's best stream needs channels)
func (e mkvEntry) hide(out []byte) {
	for _, k := range e.kids {
		p, q := e.hdr+k.data, e.hdr+k.end
		switch k.id {
		case 0x86:
			if q-p >= 3 {
				copy(out[p:q], "A_"+strings.Repeat("X", q-p-2))
			}
		case 0xE1:
			for _, a := range ebmlChildren(e.raw[p:q]) {
				if a.id == 0x9F {
					for i := p + a.data; i < p+a.end; i++ {
						out[i] = 0
					}
				}
			}
		}
	}
}

// the language a version keeps: its own, or the tracks with no language when no track has it (the panel counts them
// as its untagged language)
func keptLang(langs []string, want string) string {
	for _, l := range langs {
		if l == want {
			return want
		}
	}
	return ""
}

func sizeLen(raw []byte, hdr int) int {
	_, a := ebmlID(raw, 0)
	return hdr - a
}

type filePatch struct {
	off  int64
	data []byte
}

// the Tracks element (and the Void after it, when it lends room) rewritten so that language want is the first audio
// track and the only default one; nil when the file is already like that or has no track in that language
func mkvAudioPatch(f io.ReaderAt, size int64, want string) *filePatch {
	off, el := mkvTracksElem(f, size)
	if off < 0 {
		return nil
	}
	_, a := ebmlID(el, 0)
	_, l, _ := ebmlSize(el, a)
	pay := el[a+l:]
	kids := ebmlChildren(pay)
	var audio []int
	var langs []string
	ents := map[int]mkvEntry{}
	for i, c := range kids {
		if c.id != 0xAE {
			continue
		}
		e := parseEntry(pay[c.start:c.end], c.data-c.start)
		ents[i] = e
		if e.typ == 2 {
			audio = append(audio, i)
			langs = append(langs, vodLang(e.lang))
		}
	}
	match := keptLang(langs, want)
	chosen, hide := -1, false
	for j, i := range audio {
		if langs[j] != match {
			hide = true
		} else if chosen < 0 {
			chosen = i
		}
	}
	if chosen < 0 || len(audio) < 2 {
		return nil
	}
	if chosen == audio[0] && !hide {
		only := true
		for _, i := range audio[1:] {
			only = only && !ents[i].def
		}
		if only {
			return nil
		}
	}
	order := append([]int{chosen}, slicesWithout(audio, chosen)...)
	newEnt := map[int][]byte{}
	grow := 0
	for _, i := range audio {
		b, g := ents[i].withDefault(i == chosen)
		if vodLang(ents[i].lang) != match {
			ents[i].hide(b)
		}
		newEnt[i], grow = b, grow+g
	}
	assemble := func(voidAt int) []byte {
		var out []byte
		ai := 0
		for i, c := range kids {
			switch {
			case c.id == 0xAE && ents[i].typ == 2:
				out = append(out, newEnt[order[ai]]...)
				ai++
			case i == voidAt:
				out = append(out, voidElem(c.end-c.start-grow)...)
			default:
				out = append(out, pay[c.start:c.end]...)
			}
		}
		return out
	}
	if grow == 0 {
		return finishTracks(off, el[:a], l, assemble(-1), nil)
	}
	for i, c := range kids { // a Void inside Tracks lends the room
		if c.id == 0xEC && c.end-c.start-grow >= 2 {
			return finishTracks(off, el[:a], l, assemble(i), nil)
		}
	}
	h := make([]byte, 16)
	n, _ := f.ReadAt(h, off+int64(len(el)))
	vid, va := ebmlID(h[:n], 0)
	vsz, vl, unknown := ebmlSize(h[:n], va)
	if vid == 0xEC && va > 0 && vl > 0 && !unknown && int(vsz)+va+vl-grow >= 2 { // the Void after Tracks
		return finishTracks(off, el[:a], l, assemble(-1), voidElem(int(vsz)+va+vl-grow))
	}
	if nt := finishTracks(off, el[:a], l, assemble(-1), nil); nt != nil { // a Void before (ffmpeg: after the SeekHead)
		if p := mkvShiftPatch(f, off, el, nt.data, grow); p != nil {
			return p
		}
	}
	// no room: a missing flag stays missing (on), the order still changes
	for _, i := range audio {
		if _, g := ents[i].withDefault(i == chosen); g > 0 {
			newEnt[i] = append([]byte(nil), ents[i].raw...)
			if vodLang(ents[i].lang) != match {
				ents[i].hide(newEnt[i])
			}
		}
	}
	grow = 0
	return finishTracks(off, el[:a], l, assemble(-1), nil)
}

// the elements from a Void before Tracks up to Tracks move back over it, Tracks takes the room it needs and the rest of
// the Void follows it; the SeekHead points to their new places. One patch: SeekHead to the end of Tracks.
func mkvShiftPatch(f io.ReaderAt, off int64, el, nt []byte, grow int) *filePatch {
	end := off + int64(len(el))
	if end > 8<<20 {
		return nil
	}
	blk := make([]byte, end)
	if n, _ := f.ReadAt(blk, 0); int64(n) != end {
		return nil
	}
	_, il := ebmlID(blk, 0)
	hsz, sl, _ := ebmlSize(blk, il)
	sg := il + sl + int(hsz)
	_, l1 := ebmlID(blk, sg)
	_, l2, _ := ebmlSize(blk, sg+l1)
	if l1 == 0 || l2 == 0 {
		return nil
	}
	seg := sg + l1 + l2
	sh, vs, ve := -1, -1, -1
	var shEl vaEl
	for i := seg; i < int(off); {
		id, a := ebmlID(blk, i)
		sz, l, unk := ebmlSize(blk, i+a)
		if a == 0 || l == 0 || unk || i+a+l+int(sz) > int(off) {
			return nil
		}
		e := i + a + l + int(sz)
		switch {
		case id == 0x114D9B74 && sh < 0:
			sh, shEl = i, vaEl{id, i, e, i + a + l}
		case id == 0xEC && sh >= 0 && vs < 0 && e-i-grow >= 2:
			vs, ve = i, e
		}
		i = e
	}
	if sh < 0 || vs < 0 {
		return nil
	}
	vt := ve - vs
	out := append([]byte(nil), blk[sh:vs]...)
	pay := out[shEl.data-sh : shEl.end-sh]
	for _, s := range ebmlChildren(pay) {
		if s.id != 0x4DBB {
			continue
		}
		for _, c := range ebmlChildren(pay[s.data:s.end]) {
			if c.id != 0x53AC {
				continue
			}
			v := pay[s.data+c.data : s.data+c.end]
			if p := int64(uintOf(v)); p >= int64(ve-seg) && p <= off-int64(seg) {
				p -= int64(vt)
				for k := len(v) - 1; k >= 0; k-- {
					v[k] = byte(p)
					p >>= 8
				}
			}
		}
	}
	if len(pay) > 6 && pay[0] == 0xBF && pay[1] == 0x84 {
		binary.LittleEndian.PutUint32(pay[2:6], crc32.ChecksumIEEE(pay[6:]))
	}
	out = append(append(append(out, blk[ve:off]...), nt...), voidElem(vt-grow)...)
	if int64(len(out)) != end-int64(sh) {
		return nil
	}
	return &filePatch{int64(sh), out}
}

func slicesWithout(l []int, x int) []int {
	var out []int
	for _, v := range l {
		if v != x {
			out = append(out, v)
		}
	}
	return out
}

// header + payload (CRC-32 updated) + the smaller Void; the whole must take the bytes it replaces
func finishTracks(off int64, id []byte, sl int, pay []byte, tail []byte) *filePatch {
	if len(pay) > 6 && pay[0] == 0xBF && pay[1] == 0x84 {
		binary.LittleEndian.PutUint32(pay[2:6], crc32.ChecksumIEEE(pay[6:]))
	}
	s := vintN(int64(len(pay)), sl)
	if s == nil {
		return nil
	}
	out := append(append(append([]byte(nil), id...), s...), pay...)
	return &filePatch{off, append(out, tail...)}
}

// ---- MP4 (moov at the start or at the end: the trak boxes are put in another order, the moov keeps its size)

func mp4Moov(f io.ReaderAt, size int64) (int64, []byte) {
	h := make([]byte, 16)
	for at := int64(0); at+8 <= size; {
		if n, _ := f.ReadAt(h, at); n < 8 {
			return -1, nil
		}
		sz := int64(binary.BigEndian.Uint32(h))
		hl := int64(8)
		if sz == 1 {
			sz, hl = int64(binary.BigEndian.Uint64(h[8:])), 16
		} else if sz == 0 {
			sz = size - at
		}
		if sz < hl {
			return -1, nil
		}
		if string(h[4:8]) == "moov" {
			if sz > 64<<20 {
				return -1, nil
			}
			b := make([]byte, sz)
			if n, _ := f.ReadAt(b, at); int64(n) != sz {
				return -1, nil
			}
			return at, b
		}
		at += sz
	}
	return -1, nil
}

type vaBox struct {
	typ        string
	start, end int
}

func vaBoxes(b []byte, from int) []vaBox {
	var out []vaBox
	for i := from; i+8 <= len(b); {
		sz := int(binary.BigEndian.Uint32(b[i:]))
		if sz < 8 || i+sz > len(b) {
			return out
		}
		out = append(out, vaBox{string(b[i+4 : i+8]), i, i + sz})
		i += sz
	}
	return out
}

func vaChild(b []byte, bx vaBox, path ...string) (vaBox, bool) {
	for _, p := range path {
		found := false
		for _, c := range vaBoxes(b[:bx.end], bx.start+8) {
			if c.typ == p {
				bx, found = c, true
				break
			}
		}
		if !found {
			return bx, false
		}
	}
	return bx, true
}

type mp4Trak struct {
	box   vaBox
	audio bool
	t     audioTrack
}

func mp4Traks(moov []byte) []mp4Trak {
	var out []mp4Trak
	for _, c := range vaBoxes(moov, 8) {
		if c.typ != "trak" {
			continue
		}
		k := mp4Trak{box: c}
		if h, ok := vaChild(moov, c, "mdia", "hdlr"); ok && h.end-h.start >= 20 {
			k.audio = string(moov[h.start+16:h.start+20]) == "soun"
		}
		if m, ok := vaChild(moov, c, "mdia", "mdhd"); ok {
			p := m.start + 8 + 4 + 16
			if moov[m.start+8] == 1 {
				p = m.start + 8 + 4 + 28
			}
			if p+2 <= m.end {
				v := binary.BigEndian.Uint16(moov[p:])
				k.t.Raw = string([]byte{byte(v>>10&31) + 0x60, byte(v>>5&31) + 0x60, byte(v&31) + 0x60})
			}
		}
		if e, ok := vaChild(moov, c, "mdia", "elng"); ok && e.end-e.start > 12 {
			k.t.Raw = strings.TrimRight(string(moov[e.start+12:e.end]), "\x00")
		}
		if t, ok := vaChild(moov, c, "tkhd"); ok && t.end-t.start >= 12 {
			k.t.Def = moov[t.start+11]&1 != 0
		}
		if s, ok := vaChild(moov, c, "mdia", "minf", "stbl", "stsd"); ok && s.end-s.start >= 24 {
			k.t.Codec = strings.TrimSpace(string(moov[s.start+20 : s.start+24]))
		}
		k.t.Lang = vodLang(k.t.Raw)
		out = append(out, k)
	}
	return out
}

func mp4AudioPatch(f io.ReaderAt, size int64, want string) *filePatch {
	off, moov := mp4Moov(f, size)
	if moov == nil {
		return nil
	}
	traks := mp4Traks(moov)
	var audio []int
	var langs []string
	for i, k := range traks {
		if k.audio {
			audio = append(audio, i)
			langs = append(langs, k.t.Lang)
		}
	}
	match := keptLang(langs, want)
	chosen, hide := -1, false
	for j, i := range audio {
		if langs[j] != match {
			hide = true
		} else if chosen < 0 {
			chosen = i
		}
	}
	if chosen < 0 || len(audio) < 2 || (chosen == audio[0] && !hide) {
		return nil
	}
	order := append([]int{chosen}, slicesWithout(audio, chosen)...)
	// the trak boxes take the room of the first audio trak to the last one, in the new order
	first, last := traks[audio[0]].box.start, traks[audio[len(audio)-1]].box.end
	var mid []byte
	ai := 0
	for _, k := range traks {
		if k.box.start < first || k.box.end > last {
			continue
		}
		if k.audio {
			t := traks[order[ai]]
			mid = append(mid, mp4Shown(moov, t.box, order[ai] == chosen, t.t.Lang == match)...)
			ai++
		} else {
			mid = append(mid, moov[k.box.start:k.box.end]...)
		}
	}
	if len(mid) != last-first {
		return nil
	}
	return &filePatch{off + int64(first), mid}
}

// the trak, enabled only when it is the version's track; one the version does not show is no longer a sound track
// (unknown handler and sample entry, no channels: players skip it)
func mp4Shown(moov []byte, c vaBox, on, shown bool) []byte {
	out := append([]byte(nil), moov[c.start:c.end]...)
	if h, ok := vaChild(moov, c, "mdia", "hdlr"); ok && !shown && h.end-h.start >= 20 {
		copy(out[h.start-c.start+16:], "nxhd")
	}
	if t, ok := vaChild(moov, c, "tkhd"); ok && t.end-t.start >= 12 {
		out[t.start-c.start+11] &^= 1
		if on {
			out[t.start-c.start+11] |= 1
		}
	}
	if s, ok := vaChild(moov, c, "mdia", "minf", "stbl", "stsd"); ok && !shown && s.end-s.start >= 42 {
		p := s.start - c.start
		copy(out[p+20:p+24], "nxau")
		out[p+40], out[p+41] = 0, 0
	}
	return out
}

// ---- serving a language version

type audioKey struct {
	path, lang  string
	size, mtime int64
}

var (
	audioMu    sync.Mutex
	audioCache = map[audioKey]*filePatch{}
)

func audioPatchFor(f *os.File, path string, st os.FileInfo, lang string) *filePatch {
	k := audioKey{path, lang, st.Size(), st.ModTime().UnixNano()}
	audioMu.Lock()
	p, ok := audioCache[k]
	audioMu.Unlock()
	if ok {
		return p
	}
	switch fileKind(f) {
	case "mkv":
		p = mkvAudioPatch(f, st.Size(), lang)
	case "mp4":
		p = mp4AudioPatch(f, st.Size(), lang)
	}
	audioMu.Lock()
	if len(audioCache) > 20000 {
		audioCache = map[audioKey]*filePatch{}
	}
	audioCache[k] = p
	audioMu.Unlock()
	return p
}

// the file with the patch laid over its bytes
type patchedFile struct {
	f   *os.File
	pos int64
	p   *filePatch
}

func (r *patchedFile) Read(b []byte) (int, error) {
	n, err := r.f.Read(b)
	if n > 0 {
		s, e := r.pos, r.pos+int64(n)
		ps, pe := r.p.off, r.p.off+int64(len(r.p.data))
		if s < pe && e > ps {
			lo, hi := max(s, ps), min(e, pe)
			copy(b[lo-s:hi-s], r.p.data[lo-ps:hi-ps])
		}
		r.pos = e
	}
	return n, err
}

func (r *patchedFile) Seek(o int64, wh int) (int64, error) {
	p, err := r.f.Seek(o, wh)
	if err == nil {
		r.pos = p
	}
	return p, err
}
