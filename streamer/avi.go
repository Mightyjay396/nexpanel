package main

import (
	"bufio"
	"encoding/binary"
	"errors"
	"io"
	"strings"
)

// AVI items of created channels (old TV rips): MPEG-4 Part 2 video (XviD, DivX) and MP3 / AC-3 sound, copied into
// MPEG-TS as they are. AVI keeps no display times: they come from the frame types (B-frames show before the frame
// decoded ahead of them); DivX "packed" frames (two frames in one chunk, then an empty one) are split back.

type aviFile struct {
	r        *bufio.Reader
	cl       io.Closer
	trs      []*mp4Track
	vid, aud *mp4Track
	vNum     int
	aNum     int
	vScale   int64 // a video frame lasts vScale / vRate s
	vRate    int64
	vStart   int64 // 90 kHz
	aStart   int64
	secs     float64
	slot     int64 // video chunks read
	extra    int   // packed frames whose empty chunk is still to come
	incBits  int   // bits of vop_time_increment (from the VOL header), 0 = not known yet
	vol      []byte
	gop      []*aviFrame // decode order, waiting for their display times
	fifo     []int64     // decode slots not given to a displayed frame yet (increasing)
	held     *aviFrame   // the last I / P frame: shown when the next one comes
	queue    []*avPacket
	abuf     []byte
	aSamples int64
	aRate    int
	eof      bool
}

type aviFrame struct {
	pk    *avPacket
	slot  int64
	ready bool
}

const aviMaxGOP = 64

func (a *aviFile) tracks() []*mp4Track { return a.trs }
func (a *aviFile) length() float64     { return a.secs }
func (a *aviFile) close() {
	if a.cl != nil {
		a.cl.Close()
	}
}

func le32(b []byte, i int) uint32 { return binary.LittleEndian.Uint32(b[i:]) }

func newAVI(r io.Reader, cl io.Closer) (demuxer, error) {
	a := &aviFile{r: bufio.NewReaderSize(r, 1<<20), cl: cl, vNum: -1, aNum: -1}
	var h [12]byte
	if _, err := io.ReadFull(a.r, h[:]); err != nil || string(h[0:4]) != "RIFF" || string(h[8:12]) != "AVI " {
		return nil, errors.New("not an AVI file")
	}
	stream := 0
	var frames int64
	for {
		id, size, err := a.chunk()
		if err != nil {
			return nil, errors.New("AVI file without media")
		}
		if id != "LIST" {
			if err := a.skip(size); err != nil {
				return nil, err
			}
			continue
		}
		var lt [4]byte
		if _, err := io.ReadFull(a.r, lt[:]); err != nil {
			return nil, err
		}
		if string(lt[:]) == "movi" {
			break
		}
		if string(lt[:]) != "hdrl" || size < 4 || size > 1<<20 {
			if err := a.skip(size - 4); err != nil {
				return nil, err
			}
			continue
		}
		hdrl := make([]byte, size-4)
		if _, err := io.ReadFull(a.r, hdrl); err != nil {
			return nil, err
		}
		if size%2 == 1 {
			a.r.Discard(1)
		}
		riffKids(hdrl, func(id string, p []byte) {
			if id == "avih" && len(p) >= 20 {
				frames = int64(le32(p, 16))
			}
			if id != "LIST" || len(p) < 4 || string(p[:4]) != "strl" {
				return
			}
			var strh, strf []byte
			riffKids(p[4:], func(id string, q []byte) {
				switch id {
				case "strh":
					strh = q
				case "strf":
					strf = q
				}
			})
			a.stream(stream, strh, strf)
			stream++
		})
	}
	if a.vid == nil && a.aud == nil {
		return nil, errors.New("AVI: no video / sound MPEG-TS can carry (MPEG-4 Part 2 video, MP3 or AC-3 sound)")
	}
	if a.vid != nil && frames > 0 && a.vRate > 0 {
		a.secs = float64(frames*a.vScale) / float64(a.vRate)
	}
	return a, nil
}

// riffKids calls f for each sub chunk of b
func riffKids(b []byte, f func(id string, p []byte)) {
	for i := 0; i+8 <= len(b); {
		n := int(le32(b, i+4))
		if n < 0 || i+8+n > len(b) {
			return
		}
		f(string(b[i:i+4]), b[i+8:i+8+n])
		i += 8 + n + n%2
	}
}

// stream: one strl of the header (strh + strf); the first MPEG-4 video and the first MP3 / AC-3 sound are kept
func (a *aviFile) stream(n int, strh, strf []byte) {
	if len(strh) < 36 {
		return
	}
	scale, rate, start := int64(le32(strh, 20)), int64(le32(strh, 24)), int64(le32(strh, 28))
	switch string(strh[0:4]) {
	case "vids":
		if a.vid != nil || len(strf) < 40 || scale <= 0 || rate <= 0 {
			return
		}
		fcc := strings.ToUpper(string(strf[16:20]))
		switch fcc {
		case "XVID", "DIVX", "DX50", "FMP4", "MP4V", "M4S2", "3IV2":
		default:
			fcc = strings.ToUpper(string(strh[4:8]))
			if fcc != "XVID" && fcc != "DIVX" && fcc != "DX50" && fcc != "FMP4" {
				return
			}
		}
		a.vid = &mp4Track{id: uint32(n + 1), kind: "vide", codec: "mp4v", timescale: 90000, raw: true,
			width: int(int32(le32(strf, 4))), height: absInt(int(int32(le32(strf, 8))))}
		a.vNum, a.vScale, a.vRate = n, scale, rate
		a.vStart = start * scale * 90000 / rate
		if len(strf) > 40 {
			a.volFrom(strf[40:])
		}
		a.trs = append([]*mp4Track{a.vid}, a.trs...)
	case "auds":
		if a.aud != nil || len(strf) < 16 {
			return
		}
		codec := map[uint16]string{0x55: "mp3", 0x50: "mp3", 0x2000: "ac3"}[binary.LittleEndian.Uint16(strf)]
		if codec == "" {
			return
		}
		a.aud = &mp4Track{id: uint32(n + 1), kind: "soun", codec: codec, timescale: 90000, raw: true}
		a.aNum = n
		if rate > 0 && scale > 0 {
			a.aStart = start * scale * 90000 / rate
		}
		a.trs = append(a.trs, a.aud)
	}
}

func absInt(x int) int {
	if x < 0 {
		return -x
	}
	return x
}

func (a *aviFile) chunk() (string, int64, error) {
	var h [8]byte
	if _, err := io.ReadFull(a.r, h[:]); err != nil {
		return "", 0, err
	}
	return string(h[0:4]), int64(le32(h[:], 4)), nil
}

func (a *aviFile) skip(n int64) error {
	n += n % 2
	for n > 0 {
		k, err := a.r.Discard(int(min(n, 1<<30)))
		if err != nil {
			return err
		}
		n -= int64(k)
	}
	return nil
}

func (a *aviFile) next() (*avPacket, error) {
	for len(a.queue) == 0 {
		if a.eof {
			if a.held != nil {
				a.show(a.held)
				a.held = nil
				a.release()
				continue
			}
			if len(a.gop) > 0 {
				a.flushGOP()
				continue
			}
			return nil, io.EOF
		}
		if err := a.read(); err != nil {
			a.eof = true
		}
	}
	pk := a.queue[0]
	a.queue = a.queue[1:]
	return pk, nil
}

// read: the next chunk of the movi list(s); OpenDML files go on in RIFF AVIX parts
func (a *aviFile) read() error {
	id, size, err := a.chunk()
	if err != nil {
		return err
	}
	switch {
	case id == "RIFF" || id == "LIST":
		var t [4]byte
		if _, err := io.ReadFull(a.r, t[:]); err != nil {
			return err
		}
		if s := string(t[:]); s == "movi" || s == "rec " || s == "AVIX" {
			return nil
		}
		return a.skip(size - 4)
	case size > 64<<20:
		return errors.New("AVI chunk too big")
	}
	n, typ := aviStream(id)
	if n < 0 || (n != a.vNum && n != a.aNum) || (typ != "dc" && typ != "db" && typ != "wb") {
		return a.skip(size)
	}
	b := make([]byte, size)
	if _, err := io.ReadFull(a.r, b); err != nil {
		return err
	}
	if size%2 == 1 {
		a.r.Discard(1)
	}
	if n == a.vNum {
		a.video(b)
	} else {
		a.audio(b)
	}
	return nil
}

func aviStream(id string) (int, string) {
	if len(id) != 4 || id[0] < '0' || id[0] > '9' || id[1] < '0' || id[1] > '9' {
		return -1, ""
	}
	return int(id[0]-'0')*10 + int(id[1]-'0'), id[2:]
}

/* ---------- video: MPEG-4 Part 2 ---------- */

// startCodes: offsets of the 00 00 01 xx start codes of b
func startCodes(b []byte) []int {
	var out []int
	for i := 0; i+3 < len(b); i++ {
		if b[i] == 0 && b[i+1] == 0 && b[i+2] == 1 {
			out = append(out, i)
			i += 2
		}
	}
	return out
}

// mp4vVOL reads a video_object_layer header (after its start code): bits of vop_time_increment, width, height
func mp4vVOL(b []byte) (inc, w, h int, ok bool) {
	r := &bitReader{b: b}
	get := func(n int) int { return int(r.u(n)) }
	get(1) // random_accessible_vol
	get(8) // video_object_type_indication
	verid := 1
	if get(1) == 1 {
		verid = get(4)
		get(3)
	}
	if get(4) == 15 { // extended pixel aspect
		get(16)
	}
	if get(1) == 1 { // vol_control_parameters
		get(3)
		if get(1) == 1 { // vbv_parameters
			get(15 + 1 + 15 + 1 + 15 + 1 + 3 + 11 + 1 + 15 + 1)
		}
	}
	shape := get(2)
	if shape == 3 && verid != 1 {
		get(4)
	}
	get(1)
	res := get(16)
	if res == 0 || get(1) != 1 {
		return 0, 0, 0, false
	}
	for inc = 1; (1 << inc) < res; inc++ {
	}
	if get(1) == 1 { // fixed_vop_rate
		get(inc)
	}
	if shape == 0 {
		get(1)
		w = get(13)
		get(1)
		h = get(13)
	}
	return inc, w, h, r.pos <= len(b)*8
}

// volFrom keeps the VOS / VO / VOL headers of b (sent again before each keyframe that lacks them)
func (a *aviFile) volFrom(b []byte) {
	sc := startCodes(b)
	from, to := -1, len(b)
	for k, i := range sc {
		c := b[i+3]
		if c == 0xB6 || c == 0xB3 {
			to = i
			break
		}
		if from < 0 && (c == 0xB0 || c <= 0x2F) {
			from = i
		}
		if c >= 0x20 && c <= 0x2F {
			end := len(b)
			if k+1 < len(sc) {
				end = sc[k+1]
			}
			if inc, w, h, ok := mp4vVOL(b[i+4 : end]); ok {
				a.incBits = inc
				if w > 0 && h > 0 {
					a.vid.width, a.vid.height = w, h
				}
			}
		}
	}
	if from >= 0 && to > from {
		a.vol = append([]byte(nil), b[from:to]...)
	}
}

// vopInfo: coding type (0 I, 1 P, 2 B, 3 S) and whether the frame carries a picture (an empty N-VOP does not)
func (a *aviFile) vopInfo(b []byte) (int, bool) {
	if len(b) < 5 {
		return 1, false
	}
	r := &bitReader{b: b[4:]}
	t := int(r.u(2))
	if a.incBits == 0 {
		return t, len(b) > 8
	}
	for r.u(1) == 1 { // modulo_time_base
		if r.pos > len(r.b)*8 {
			return t, false
		}
	}
	r.u(1)
	r.u(a.incBits)
	r.u(1)
	coded := r.u(1)
	return t, r.pos <= len(r.b)*8 && coded == 1
}

func (a *aviFile) video(b []byte) {
	slot := a.slot
	a.slot++
	sc := startCodes(b)
	var vops []int
	for _, i := range sc {
		if b[i+3] == 0xB6 {
			vops = append(vops, i)
		}
	}
	if len(vops) == 0 {
		return
	}
	if vops[0] > 0 {
		a.volFrom(b[:vops[0]])
	}
	coded := 0
	for k, i := range vops {
		start, end := i, len(b)
		if k == 0 {
			start = 0
		}
		if k+1 < len(vops) {
			end = vops[k+1]
		}
		t, ok := a.vopInfo(b[i:end])
		if !ok {
			if k == 0 && len(vops) == 1 && a.extra > 0 {
				a.extra-- // the empty chunk after a packed one: its time went to the frame packed before it
				a.slot--
			}
			continue
		}
		s := slot + int64(coded)
		if coded > 0 {
			a.extra++
		}
		coded++
		data := b[start:end]
		key := t == 0
		if key && len(a.vol) > 0 && !hasVOL(data) {
			data = append(append([]byte(nil), a.vol...), data...)
		}
		a.frame(&aviFrame{pk: &avPacket{tr: a.vid, data: data, key: key}, slot: s}, t == 2)
	}
	if coded > 1 {
		a.slot += int64(coded - 1)
	}
}

func hasVOL(b []byte) bool {
	for _, i := range startCodes(b) {
		if c := b[i+3]; c >= 0x20 && c <= 0x2F {
			return true
		}
		if b[i+3] == 0xB6 {
			return false
		}
	}
	return false
}

func (a *aviFile) slotTime(s int64) int64 { return a.vStart + s*a.vScale*90000/a.vRate }

// frame: decode time = its slot; display time = the next free slot when it shows (B at once, I / P when the next
// I / P comes), one frame later so that it never comes before the decode time
func (a *aviFile) frame(f *aviFrame, isB bool) {
	f.pk.dts = a.slotTime(f.slot)
	a.gop = append(a.gop, f)
	a.fifo = append(a.fifo, f.slot)
	if isB {
		a.show(f)
	} else {
		if a.held != nil {
			a.show(a.held)
		}
		a.held = f
	}
	a.release()
	if len(a.gop) > aviMaxGOP {
		a.flushGOP()
	}
}

func (a *aviFile) show(f *aviFrame) {
	if len(a.fifo) == 0 {
		f.pk.pts = f.pk.dts
	} else {
		f.pk.pts = a.slotTime(a.fifo[0] + 1)
		a.fifo = a.fifo[1:]
	}
	f.ready = true
}

// release: the frames whose display time is known, in decode order
func (a *aviFile) release() {
	for len(a.gop) > 0 && a.gop[0].ready {
		a.queue = append(a.queue, a.gop[0].pk)
		a.gop = a.gop[1:]
	}
}

// flushGOP: a stream that never sends the next I / P frame: what waits goes out with its decode time
func (a *aviFile) flushGOP() {
	for _, f := range a.gop {
		if !f.ready {
			f.pk.pts = f.pk.dts + a.slotTime(1) - a.slotTime(0)
		}
		a.queue = append(a.queue, f.pk)
		if f == a.held {
			a.held = nil
		}
	}
	a.gop, a.fifo = a.gop[:0], a.fifo[:0]
}

/* ---------- sound: cut into its frames, timed by the samples before them ---------- */

func (a *aviFile) audio(b []byte) {
	a.abuf = append(a.abuf, b...)
	i := 0
	for i+7 <= len(a.abuf) {
		size, samples, rate := audioFrame(a.aud.codec, a.abuf[i:])
		if size == 0 {
			i++ // not on a frame start: look for the next one
			continue
		}
		if i+size > len(a.abuf) {
			break
		}
		if a.aRate == 0 {
			a.aRate = rate
		}
		t := a.aStart + a.aSamples*90000/int64(a.aRate)
		a.queue = append(a.queue, &avPacket{tr: a.aud, dts: t, pts: t, data: append([]byte(nil), a.abuf[i:i+size]...), key: true})
		a.aSamples += int64(samples) * int64(a.aRate) / int64(max(rate, 1))
		i += size
	}
	a.abuf = append(a.abuf[:0], a.abuf[i:]...)
	if len(a.abuf) > 1<<20 {
		a.abuf = a.abuf[:0]
	}
}

var ac3Words = [3][38]int{
	{64, 64, 80, 80, 96, 96, 112, 112, 128, 128, 160, 160, 192, 192, 224, 224, 256, 256, 320, 320, 384, 384, 448, 448, 512, 512, 640, 640, 768, 768, 896, 896, 1024, 1024, 1152, 1152, 1280, 1280},
	{69, 70, 87, 88, 104, 105, 121, 122, 139, 140, 174, 175, 208, 209, 243, 244, 278, 279, 348, 349, 417, 418, 487, 488, 557, 558, 696, 697, 835, 836, 975, 976, 1114, 1115, 1253, 1254, 1393, 1394},
	{96, 96, 120, 120, 144, 144, 168, 168, 192, 192, 240, 240, 288, 288, 336, 336, 384, 384, 480, 480, 576, 576, 672, 672, 768, 768, 960, 960, 1152, 1152, 1344, 1344, 1536, 1536, 1728, 1728, 1920, 1920},
}

// audioFrame: size, samples and rate of the MP3 / AC-3 frame at the start of b (0 = not a frame start)
func audioFrame(codec string, b []byte) (int, int, int) {
	if codec == "ac3" {
		if len(b) < 6 || b[0] != 0x0B || b[1] != 0x77 {
			return 0, 0, 0
		}
		fs, code := int(b[4]>>6), int(b[4]&0x3F)
		if fs > 2 || code > 37 || b[5]>>3 > 10 {
			return 0, 0, 0
		}
		return ac3Words[fs][code] * 2, 1536, [3]int{48000, 44100, 32000}[fs]
	}
	return mpaFrame(b)
}
