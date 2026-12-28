package main

import (
	"slices"
	"sort"
)

// MPEG-TS muxer for fMP4 samples: codecs are copied as they are (H.264, H.265, MPEG-4 Part 2, AAC, MP3, AC-3, E-AC-3)

type tsStream struct {
	pid      uint16
	typ      byte
	sid      byte
	tr       *mp4Track
	cc       byte
	shift    int64 // the track's edit list offset (90 kHz), taken off all its timestamps
	dtsShift int64 // negative composition offsets: decode times moved back so that PTS >= DTS
}

// pcrDelay: the PCR runs this far behind the video decode time, the room decoders get to have each frame ready
// (0.7 s: ffmpeg's muxdelay, what XC VM sends; players that follow the PCR need it to keep the sound with the picture)
const pcrDelay = 63000

type tsMuxer struct {
	out     []byte
	streams []*tsStream
	pcrPID  uint16
	patCC   byte
	pmtCC   byte
	ver     byte  // PMT version (bumped when the tracks change, e.g. next item of a created channel)
	video   bool  // a video track brings the tables (PAT/PMT) before each keyframe
	psiT    int64 // sound only: time of the last tables, sent every second (like ffmpeg, which sends them every 0.1 s)
	psiOK   bool
}

type muxSample struct {
	st   *tsStream
	pts  int64
	dts  int64
	data []byte
	key  bool
}

func tsSupported(codec string) bool {
	switch codec {
	case "avc", "hevc", "mp4v", "aac", "mp3", "ac3", "eac3":
		return true
	}
	return false
}

func newTSMux(tracks []*mp4Track) *tsMuxer {
	m := &tsMuxer{}
	pid := uint16(0x100)
	for _, tr := range tracks {
		st := &tsStream{pid: pid, tr: tr, shift: to90k(tr.elst, tr.timescale)}
		switch tr.codec {
		case "avc":
			st.typ, st.sid = 0x1B, 0xE0
		case "hevc":
			st.typ, st.sid = 0x24, 0xE0
		case "mp4v": // MPEG-4 Part 2 (XviD / DivX)
			st.typ, st.sid = 0x10, 0xE0
		case "aac":
			st.typ, st.sid = 0x0F, 0xC0
		case "mp3":
			st.typ, st.sid = 0x03, 0xC0
		case "ac3":
			st.typ, st.sid = 0x81, 0xBD
		case "eac3":
			st.typ, st.sid = 0x87, 0xBD
		default:
			continue
		}
		if tr.kind == "vide" && m.pcrPID == 0 {
			m.pcrPID = pid
			m.video = true
		}
		m.streams = append(m.streams, st)
		pid++
	}
	if m.pcrPID == 0 && len(m.streams) > 0 {
		m.pcrPID = m.streams[0].pid
	}
	return m
}

func (m *tsMuxer) stream(tr *mp4Track) *tsStream {
	for _, s := range m.streams {
		if s.tr == tr {
			return s
		}
	}
	return nil
}

var crcTable = func() [256]uint32 {
	var t [256]uint32
	for i := range t {
		c := uint32(i) << 24
		for k := 0; k < 8; k++ {
			if c&0x80000000 != 0 {
				c = c<<1 ^ 0x04C11DB7
			} else {
				c <<= 1
			}
		}
		t[i] = c
	}
	return t
}()

func crc32mpeg(b []byte) uint32 {
	c := uint32(0xFFFFFFFF)
	for _, x := range b {
		c = c<<8 ^ crcTable[byte(c>>24)^x]
	}
	return c
}

func (m *tsMuxer) section(pid uint16, cc *byte, sec []byte) {
	c := crc32mpeg(sec)
	sec = append(sec, byte(c>>24), byte(c>>16), byte(c>>8), byte(c))
	p := make([]byte, 188)
	p[0], p[1], p[2], p[3] = 0x47, 0x40|byte(pid>>8), byte(pid), 0x10|*cc&15
	*cc++
	p[4] = 0
	n := copy(p[5:], sec)
	for i := 5 + n; i < 188; i++ {
		p[i] = 0xFF
	}
	m.out = append(m.out, p...)
}

func (m *tsMuxer) psi() {
	pat := []byte{0x00, 0xB0, 13, 0x00, 0x01, 0xC1, 0x00, 0x00, 0x00, 0x01, 0xF0, 0x00}
	m.section(0, &m.patCC, pat)
	var es []byte
	for _, s := range m.streams {
		var d []byte
		if s.tr.lang != "" && s.tr.kind == "soun" {
			d = append(d, 0x0A, 4, s.tr.lang[0], s.tr.lang[1], s.tr.lang[2], 0)
		}
		es = append(es, s.typ, 0xE0|byte(s.pid>>8), byte(s.pid), 0xF0|byte(len(d)>>8), byte(len(d)))
		es = append(es, d...)
	}
	l := 9 + len(es) + 4
	pmt := []byte{0x02, 0xB0 | byte(l>>8), byte(l), 0x00, 0x01, 0xC1 | m.ver<<1&0x3E, 0x00, 0x00, 0xE0 | byte(m.pcrPID>>8), byte(m.pcrPID), 0xF0, 0x00}
	m.section(0x1000, &m.pmtCC, append(pmt, es...))
}

func putTS(b []byte, marker byte, t int64) {
	t &= 0x1FFFFFFFF
	b[0] = marker<<4 | byte(t>>29)&0x0E | 1
	b[1] = byte(t >> 22)
	b[2] = byte(t>>14) | 1
	b[3] = byte(t >> 7)
	b[4] = byte(t<<1) | 1
}

func (m *tsMuxer) pes(st *tsStream, pts, dts int64, data []byte, key bool) {
	hlen := 5
	flags := byte(0x80)
	if dts != pts {
		hlen, flags = 10, 0xC0
	}
	var hb [19]byte
	h := hb[:9+hlen]
	h[2], h[3] = 1, st.sid
	if n := 3 + hlen + len(data); n <= 0xFFFF && st.tr.kind != "vide" {
		h[4], h[5] = byte(n>>8), byte(n)
	}
	h[6], h[7], h[8] = 0x84, flags, byte(hlen)
	if hlen == 10 {
		putTS(h[9:], 3, pts)
		putTS(h[14:], 1, dts)
	} else {
		putTS(h[9:], 2, pts)
	}
	total := len(h) + len(data)
	m.out = slices.Grow(m.out, (total/184+2)*188)
	var afb [184]byte
	first := true
	for off := 0; off < total; {
		af := afb[:0]
		if first && (st.pid == m.pcrPID || key) {
			fl := byte(0)
			if key {
				fl |= 0x40
			}
			af = append(af, 0, fl)
			if st.pid == m.pcrPID {
				af[1] |= 0x10
				b := (dts - pcrDelay) & 0x1FFFFFFFF
				af = append(af, byte(b>>25), byte(b>>17), byte(b>>9), byte(b>>1), byte(b&1)<<7|0x7E, 0)
			}
		}
		room := 184 - len(af)
		n := min(room, total-off)
		if n < room {
			if len(af) == 0 {
				if room-n == 1 {
					af = append(af, 0)
				} else {
					af = append(af, 0, 0)
				}
			}
			for len(af)+n < 184 {
				af = append(af, 0xFF)
			}
		}
		b1 := byte(st.pid >> 8)
		if first {
			b1 |= 0x40
		}
		afc := byte(0x10)
		if len(af) > 0 {
			afc = 0x30
			af[0] = byte(len(af) - 1)
		}
		m.out = append(m.out, 0x47, b1, byte(st.pid), afc|st.cc&15)
		st.cc++
		m.out = append(m.out, af...)
		if off < len(h) {
			k := min(len(h)-off, n)
			m.out = append(m.out, h[off:off+k]...)
			m.out = append(m.out, data[:n-k]...)
		} else {
			m.out = append(m.out, data[off-len(h):off-len(h)+n]...)
		}
		off += n
		first = false
	}
}

// write muxes samples (any order) sorted by decode time, each audio frame in its own PES next to the picture of its
// time (as XC VM's ckts and joy4 do: grouped frames reached players up to 0.35 s after their picture)
func (m *tsMuxer) write(ss []muxSample) {
	sort.SliceStable(ss, func(i, j int) bool { return ss[i].dts < ss[j].dts })
	for _, s := range ss {
		pts, dts := s.pts-s.st.shift, s.dts-s.st.shift
		if s.st.tr.kind == "vide" {
			if pts < dts-s.st.dtsShift {
				s.st.dtsShift = dts - pts // a negative composition offset: the picture keeps its time, decoding starts earlier
			}
			if s.key {
				m.psi()
			}
			m.pes(s.st, pts, dts-s.st.dtsShift, s.data, s.key)
			continue
		}
		if !m.video && (!m.psiOK || pts-m.psiT >= 90000 || pts < m.psiT) {
			m.psi()
			m.psiT, m.psiOK = pts, true
		}
		m.pes(s.st, pts, pts, s.data, false)
	}
}

func (m *tsMuxer) take() []byte {
	b := m.out
	m.out = nil
	return b
}

// recycle gives back a buffer from take() once its bytes have been copied (hub feed); kept up to 8 MB
func (m *tsMuxer) recycle(b []byte) {
	if cap(b) <= 8<<20 {
		m.out = b[:0]
	}
}

func to90k(t int64, ts uint32) int64 {
	if ts == 0 {
		return t
	}
	s := int64(ts)
	return t/s*90000 + t%s*90000/s
}

// esData converts one sample to its elementary stream form (Annex-B video with parameter sets on keyframes, ADTS for AAC)
func esData(tr *mp4Track, s *mp4Sample) []byte {
	if tr.raw {
		return s.data
	}
	switch tr.codec {
	case "avc", "hevc":
		return annexB(tr, s.data, s.key)
	case "aac":
		return append(adtsHeader(tr.asc, len(s.data)), s.data...)
	}
	return s.data
}

func annexB(tr *mp4Track, b []byte, key bool) []byte {
	out := make([]byte, 0, len(b)+256)
	hevc := tr.codec == "hevc"
	if hevc {
		out = append(out, 0, 0, 0, 1, 0x46, 0x01, 0x50)
	} else {
		out = append(out, 0, 0, 0, 1, 0x09, 0xF0)
	}
	nl := tr.nalLen
	if nl == 0 {
		nl = 4
	}
	var nals [][]byte
	hasPS := false
	for i := 0; i+nl <= len(b); {
		n := 0
		for k := 0; k < nl; k++ {
			n = n<<8 | int(b[i+k])
		}
		i += nl
		if n <= 0 || i+n > len(b) {
			break
		}
		nal := b[i : i+n]
		i += n
		var t int
		if hevc {
			t = int(nal[0]>>1) & 0x3f
			if t == 35 {
				continue
			}
			hasPS = hasPS || t == 33
		} else {
			t = int(nal[0]) & 0x1f
			if t == 9 {
				continue
			}
			hasPS = hasPS || t == 7
		}
		nals = append(nals, nal)
	}
	if key && !hasPS {
		for _, p := range tr.params {
			out = append(out, 0, 0, 0, 1)
			out = append(out, p...)
		}
	}
	for _, nal := range nals {
		out = append(out, 0, 0, 1)
		out = append(out, nal...)
	}
	return out
}

func adtsHeader(asc []byte, n int) []byte {
	aot, fi, ch := 2, 3, 2
	if len(asc) >= 2 {
		aot = int(asc[0] >> 3)
		fi = int(asc[0]&7)<<1 | int(asc[1]>>7)
		ch = int(asc[1]>>3) & 15
	}
	if aot == 5 || aot == 29 || aot > 4 || aot == 0 {
		aot = 2
	}
	if fi > 12 {
		fi = 3
	}
	if ch == 0 || ch > 7 {
		ch = 2
	}
	l := n + 7
	return []byte{0xFF, 0xF1, byte((aot-1)<<6 | fi<<2 | ch>>2), byte((ch&3)<<6 | l>>11), byte(l >> 3), byte((l&7)<<5 | 0x1F), 0xFC}
}
