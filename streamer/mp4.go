package main

import (
	"encoding/binary"
	"errors"
	"fmt"
)

// Minimal ISO-BMFF (fMP4/CMAF) reader: init segment -> tracks, media segment -> samples (with CENC info)

type tencInfo struct {
	scheme  string // cenc | cbcs | cens | cbc1
	kid     [16]byte
	ivSize  int
	constIV []byte
	crypt   int
	skip    int
}

type mp4Track struct {
	id        uint32
	kind      string // vide | soun | text | subt
	timescale uint32
	codec     string // avc hevc aac mp3 ac3 eac3 wvtt stpp + unsupported names
	lang      string
	width     int
	height    int
	nalLen    int
	params    [][]byte // SPS/PPS (avc) or VPS/SPS/PPS (hevc), Annex-B without start codes
	asc       []byte   // AAC AudioSpecificConfig
	raw       bool     // samples already in TS elementary form (Annex-B video, ADTS AAC)
	enc       *tencInfo
	defDur    uint32
	defSize   uint32
	defFlags  uint32
	elst      int64 // edit list offset (track timescale): taken off its output timestamps, like ffmpeg / ExoPlayer
	nodef     bool  // the file says it is not its default track (Matroska FlagDefault 0)
}

type subSample struct {
	clear     uint32
	protected uint32
}

type mp4Sample struct {
	dts   int64 // track timescale
	cto   int32
	dur   uint32
	key   bool
	data  []byte
	iv    []byte
	subs  []subSample
	clear bool // clear lead / unprotected sample group
}

func boxes(b []byte, fn func(typ string, p []byte, off int) error) error {
	off := 0
	for off+8 <= len(b) {
		size := int(binary.BigEndian.Uint32(b[off:]))
		typ := string(b[off+4 : off+8])
		hdr := 8
		switch size {
		case 1:
			if off+16 > len(b) {
				return errors.New("truncated box")
			}
			size = int(binary.BigEndian.Uint64(b[off+8:]))
			hdr = 16
		case 0:
			size = len(b) - off
		}
		if size < hdr || off+size > len(b) {
			return fmt.Errorf("bad box %q", typ)
		}
		if err := fn(typ, b[off+hdr:off+size], off); err != nil {
			return err
		}
		off += size
	}
	return nil
}

func child(b []byte, path ...string) []byte {
	cur := b
	for _, want := range path {
		var found []byte
		boxes(cur, func(t string, p []byte, _ int) error {
			if found == nil && t == want {
				found = p
			}
			return nil
		})
		if found == nil {
			return nil
		}
		cur = found
	}
	return cur
}

func u16(b []byte, i int) int    { return int(binary.BigEndian.Uint16(b[i:])) }
func u32(b []byte, i int) uint32 { return binary.BigEndian.Uint32(b[i:]) }

// parseInit reads the moov box of an init segment
func parseInit(init []byte) (map[uint32]*mp4Track, error) {
	moov := child(init, "moov")
	if moov == nil {
		return nil, errors.New("init segment has no moov")
	}
	tracks := map[uint32]*mp4Track{}
	mvTS := uint32(0)
	if mvhd := child(moov, "mvhd"); len(mvhd) >= 24 {
		mvTS = u32(mvhd, map[bool]int{true: 20, false: 12}[mvhd[0] == 1])
	}
	err := boxes(moov, func(t string, p []byte, _ int) error {
		if t != "trak" {
			return nil
		}
		tr := &mp4Track{}
		if tkhd := child(p, "tkhd"); len(tkhd) >= 24 {
			if tkhd[0] == 1 {
				tr.id = u32(tkhd, 20)
			} else {
				tr.id = u32(tkhd, 12)
			}
		}
		mdia := child(p, "mdia")
		if mdhd := child(mdia, "mdhd"); len(mdhd) >= 24 {
			i := 12
			if mdhd[0] == 1 {
				i = 20
			}
			tr.timescale = u32(mdhd, i)
			li := i + 8
			if mdhd[0] == 1 {
				li = i + 12
			}
			if li+2 <= len(mdhd) {
				l := u16(mdhd, li)
				tr.lang = string([]byte{byte(l>>10&31) + 0x60, byte(l>>5&31) + 0x60, byte(l&31) + 0x60})
				if tr.lang == "und" || l == 0 {
					tr.lang = ""
				}
			}
		}
		if hdlr := child(mdia, "hdlr"); len(hdlr) >= 12 {
			tr.kind = string(hdlr[8:12])
		}
		tr.elst = elstShift(child(p, "edts", "elst"), mvTS, tr.timescale)
		if stsd := child(mdia, "minf", "stbl", "stsd"); len(stsd) > 8 {
			parseStsd(tr, stsd[8:])
		}
		tracks[tr.id] = tr
		return nil
	})
	if err != nil {
		return nil, err
	}
	boxes(child(moov, "mvex"), func(t string, p []byte, _ int) error {
		if t == "trex" && len(p) >= 24 {
			if tr := tracks[u32(p, 4)]; tr != nil {
				tr.defDur, tr.defSize, tr.defFlags = u32(p, 12), u32(p, 16), u32(p, 20)
			}
		}
		return nil
	})
	return tracks, nil
}

// elstShift: the edit list offset as ffmpeg applies it: the start of the first media edit, less the empty edits
// before it (track timescale); none when absurd (over 10 s: a live packager's stamp, not an offset)
func elstShift(el []byte, movieTS, trackTS uint32) int64 {
	if len(el) < 8 || movieTS == 0 || trackTS == 0 {
		return 0
	}
	var empty int64
	for i, o := 0, 8; i < int(u32(el, 4)); i++ {
		var dur, mt int64
		if el[0] == 1 {
			if o+20 > len(el) {
				return 0
			}
			dur, mt = int64(binary.BigEndian.Uint64(el[o:])), int64(binary.BigEndian.Uint64(el[o+8:]))
			o += 20
		} else {
			if o+12 > len(el) {
				return 0
			}
			dur, mt = int64(u32(el, o)), int64(int32(u32(el, o+4)))
			o += 12
		}
		if mt == -1 {
			empty += dur
			continue
		}
		if s := mt - empty*int64(trackTS)/int64(movieTS); s >= -10*int64(trackTS) && s <= 10*int64(trackTS) {
			return s
		}
		return 0
	}
	return 0
}

func parseStsd(tr *mp4Track, b []byte) {
	boxes(b, func(t string, p []byte, _ int) error {
		if tr.codec != "" {
			return nil
		}
		format := t
		var kids []byte
		switch {
		case t == "encv" || t == "avc1" || t == "avc3" || t == "hvc1" || t == "hev1" || t == "av01" || t == "vp09":
			if len(p) < 78 {
				return nil
			}
			tr.width, tr.height = u16(p, 24), u16(p, 26)
			kids = p[78:]
		case t == "enca" || t == "mp4a" || t == "ac-3" || t == "ec-3" || t == "Opus" || t == "fLaC" || t == ".mp3":
			if len(p) < 28 {
				return nil
			}
			n := 28
			switch u16(p, 8) {
			case 1:
				n += 16
			case 2:
				n += 36
			}
			if n > len(p) {
				return nil
			}
			kids = p[n:]
		case t == "wvtt":
			tr.codec = "wvtt"
			return nil
		case t == "stpp":
			tr.codec = "stpp"
			return nil
		default:
			tr.codec = t
			return nil
		}
		if sinf := child(kids, "sinf"); sinf != nil {
			if frma := child(sinf, "frma"); len(frma) >= 4 {
				format = string(frma[:4])
			}
			enc := &tencInfo{scheme: "cenc"}
			if schm := child(sinf, "schm"); len(schm) >= 8 {
				enc.scheme = string(schm[4:8])
			}
			if tenc := child(sinf, "schi", "tenc"); len(tenc) >= 24 {
				if tenc[0] >= 1 {
					enc.crypt, enc.skip = int(tenc[5]>>4), int(tenc[5]&15)
				}
				enc.ivSize = int(tenc[7])
				copy(enc.kid[:], tenc[8:24])
				if enc.ivSize == 0 && len(tenc) > 25 {
					n := int(tenc[24])
					if 25+n <= len(tenc) {
						enc.constIV = append([]byte{}, tenc[25:25+n]...)
					}
				}
			}
			tr.enc = enc
		}
		switch format {
		case "avc1", "avc3":
			tr.codec = "avc"
			parseAvcC(tr, child(kids, "avcC"))
		case "hvc1", "hev1":
			tr.codec = "hevc"
			parseHvcC(tr, child(kids, "hvcC"))
		case "mp4a":
			tr.codec = "aac"
			if es := child(kids, "esds"); len(es) > 4 {
				oti, asc := parseEsds(es[4:])
				switch oti {
				case 0x6B, 0x69:
					tr.codec = "mp3"
				default:
					tr.asc = asc
				}
			}
		case "ac-3":
			tr.codec = "ac3"
		case "ec-3":
			tr.codec = "eac3"
		case ".mp3":
			tr.codec = "mp3"
		default:
			tr.codec = format
		}
		return nil
	})
}

func descLen(b []byte, i int) (int, int) {
	n := 0
	for k := 0; k < 4 && i < len(b); k++ {
		c := b[i]
		i++
		n = n<<7 | int(c&0x7f)
		if c&0x80 == 0 {
			break
		}
	}
	return n, i
}

func parseEsds(b []byte) (byte, []byte) {
	i := 0
	for i < len(b) {
		tag := b[i]
		n, j := descLen(b, i+1)
		switch tag {
		case 0x03:
			if j+3 > len(b) {
				return 0, nil
			}
			fl := b[j+2]
			j += 3
			if fl&0x80 != 0 {
				j += 2
			}
			if fl&0x40 != 0 && j < len(b) {
				j += 1 + int(b[j])
			}
			if fl&0x20 != 0 {
				j += 2
			}
			i = j
			continue
		case 0x04:
			if j+13 > len(b) {
				return 0, nil
			}
			oti := b[j]
			k := j + 13
			if k < len(b) && b[k] == 0x05 {
				l, s := descLen(b, k+1)
				if s+l <= len(b) {
					return oti, b[s : s+l]
				}
			}
			return oti, nil
		}
		i = j + n
	}
	return 0, nil
}

var pssUUID = []byte{0xA2, 0x39, 0x4F, 0x52, 0x5A, 0x95, 0x4F, 0x14, 0xA2, 0x44, 0x6C, 0x42, 0x7C, 0x64, 0x8D, 0xF4}

// parseFragment returns the samples of every track found in a media segment (one or more moof+mdat)
func parseFragment(seg []byte, tracks map[uint32]*mp4Track) (map[uint32][]mp4Sample, error) {
	out := map[uint32][]mp4Sample{}
	err := boxes(seg, func(t string, moof []byte, moofOff int) error {
		if t != "moof" {
			return nil
		}
		return boxes(moof, func(t string, traf []byte, _ int) error {
			if t != "traf" {
				return nil
			}
			return parseTraf(seg, moofOff, traf, tracks, out)
		})
	})
	return out, err
}

func parseTraf(seg []byte, moofOff int, traf []byte, tracks map[uint32]*mp4Track, out map[uint32][]mp4Sample) error {
	tfhd := child(traf, "tfhd")
	if len(tfhd) < 8 {
		return nil
	}
	fl := u32(tfhd, 0) & 0xffffff
	tr := tracks[u32(tfhd, 4)]
	if tr == nil {
		return nil
	}
	base := int64(moofOff)
	dDur, dSize, dFlags := tr.defDur, tr.defSize, tr.defFlags
	i := 8
	if fl&0x1 != 0 {
		base = int64(binary.BigEndian.Uint64(tfhd[i:]))
		i += 8
	}
	if fl&0x2 != 0 {
		i += 4
	}
	if fl&0x8 != 0 {
		dDur = u32(tfhd, i)
		i += 4
	}
	if fl&0x10 != 0 {
		dSize = u32(tfhd, i)
		i += 4
	}
	if fl&0x20 != 0 {
		dFlags = u32(tfhd, i)
	}
	var dts int64
	if tfdt := child(traf, "tfdt"); len(tfdt) >= 8 {
		if tfdt[0] == 1 && len(tfdt) >= 12 {
			dts = int64(binary.BigEndian.Uint64(tfdt[4:]))
		} else {
			dts = int64(u32(tfdt, 4))
		}
	}
	var samples []mp4Sample
	err := boxes(traf, func(t string, p []byte, _ int) error {
		if t != "trun" || len(p) < 8 {
			return nil
		}
		rf := u32(p, 0) & 0xffffff
		n := int(u32(p, 4))
		j := 8
		off := base
		if rf&0x1 != 0 {
			off = base + int64(int32(u32(p, j)))
			j += 4
		}
		first, hasFirst := uint32(0), rf&0x4 != 0
		if hasFirst {
			first = u32(p, j)
			j += 4
		}
		for k := 0; k < n; k++ {
			s := mp4Sample{dur: dDur}
			size, flags := dSize, dFlags
			if rf&0x100 != 0 {
				s.dur = u32(p, j)
				j += 4
			}
			if rf&0x200 != 0 {
				size = u32(p, j)
				j += 4
			}
			if rf&0x400 != 0 {
				flags = u32(p, j)
				j += 4
			}
			if k == 0 && hasFirst {
				flags = first
			}
			if rf&0x800 != 0 {
				s.cto = int32(u32(p, j)) // signed in version 1; a version 0 one past 2^31 is a negative offset written unsigned (as XC VM reads it)
				j += 4
			}
			if j > len(p) || off < 0 || off+int64(size) > int64(len(seg)) {
				return errors.New("bad trun")
			}
			s.key = flags&0x10000 == 0
			s.dts = dts
			s.data = seg[off : off+int64(size)]
			off += int64(size)
			dts += int64(s.dur)
			samples = append(samples, s)
		}
		return nil
	})
	if err != nil {
		return err
	}
	if tr.enc != nil {
		senc := child(traf, "senc")
		if senc == nil {
			boxes(traf, func(t string, p []byte, _ int) error {
				if t == "uuid" && len(p) > 16 && string(p[:16]) == string(pssUUID) {
					senc = p[16:]
				}
				return nil
			})
		}
		parseSenc(senc, tr.enc.ivSize, samples)
		clear := senc == nil && len(tr.enc.constIV) == 0
		if sg := child(traf, "sgpd"); len(sg) >= 12 && string(sg[4:8]) == "seig" {
			i := 8
			if sg[0] == 1 {
				i += 4
			}
			if i+4+3 <= len(sg) && sg[i+4+2] == 0 {
				clear = true
			}
		}
		if clear {
			for k := range samples {
				samples[k].clear = true
			}
		}
	}
	if tr.kind == "soun" {
		for k := range samples {
			samples[k].key = true
		}
	}
	out[tr.id] = append(out[tr.id], samples...)
	return nil
}

func parseSenc(b []byte, ivSize int, samples []mp4Sample) {
	if len(b) < 8 {
		return
	}
	fl := u32(b, 0) & 0xffffff
	n := int(u32(b, 4))
	i := 8
	for k := 0; k < n && k < len(samples); k++ {
		if i+ivSize > len(b) {
			return
		}
		samples[k].iv = b[i : i+ivSize]
		i += ivSize
		if fl&0x2 != 0 {
			if i+2 > len(b) {
				return
			}
			c := u16(b, i)
			i += 2
			for s := 0; s < c && i+6 <= len(b); s++ {
				samples[k].subs = append(samples[k].subs, subSample{uint32(u16(b, i)), u32(b, i+2)})
				i += 6
			}
		}
	}
}

// parseAvcC / parseHvcC read the NAL length size and parameter sets of an avcC / hvcC record (MP4 and Matroska)
func parseAvcC(tr *mp4Track, c []byte) {
	if len(c) < 7 {
		return
	}
	tr.nalLen = int(c[4]&3) + 1
	i, n := 6, int(c[5]&31)
	for pass := 0; pass < 2; pass++ {
		for k := 0; k < n && i+2 <= len(c); k++ {
			l := u16(c, i)
			if i+2+l > len(c) {
				return
			}
			tr.params = append(tr.params, c[i+2:i+2+l])
			i += 2 + l
		}
		if pass == 0 {
			if i >= len(c) {
				return
			}
			n = int(c[i])
			i++
		}
	}
}

func parseHvcC(tr *mp4Track, c []byte) {
	if len(c) < 23 {
		return
	}
	tr.nalLen = int(c[21]&3) + 1
	i, arrays := 23, int(c[22])
	for a := 0; a < arrays && i+3 <= len(c); a++ {
		n := u16(c, i+1)
		i += 3
		for k := 0; k < n && i+2 <= len(c); k++ {
			l := u16(c, i)
			if i+2+l > len(c) {
				return
			}
			tr.params = append(tr.params, c[i+2:i+2+l])
			i += 2 + l
		}
	}
}
