package main

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"image"
	_ "image/gif"
	_ "image/jpeg"
	_ "image/png"
	"io"
	"os"
	"runtime/debug"
	"slices"
	"sort"
	"time"

	go264 "github.com/oops1/go.264"
)

// Logo on the picture, pure Go (no ffmpeg): a child process of the engine (its own CPU cap and priority, a crash cannot
// reach the engine) reads the channel's TS on stdin, decodes the H.264 video, draws the logo, encodes the picture again
// and writes the TS on stdout; the sound passes as it is. Status lines (JSON) go to stderr.

const logoWorkerArg = "-np-logo-worker"

type logoJob struct {
	Img     []byte `json:"img"`     // PNG / JPEG / GIF
	Pos     string `json:"pos"`     // tl | tr | bl | br
	Size    int    `json:"size"`    // logo height, % of the picture height
	Opacity int    `json:"opacity"` // %
	MaxH    int    `json:"max_h"`   // a taller picture is made smaller to this height (CPU)
	Quality string `json:"quality"` // eco | normal | high
	FPS     int    `json:"fps"`     // most pictures per second, 0 = as the source
	HWEnc   bool   `json:"hw_enc"`  // GPU encoder (NVENC / VA-API), tested by the engine on this server
	HWDec   bool   `json:"hw_dec"`  // GPU decoder (NVDEC), same
}

// logoFatal: the worker stops; permanent = trying again cannot help (format, size)
type logoFatal struct {
	msg       string
	permanent bool
}

func (e *logoFatal) Error() string { return e.msg }

func logoWorkerMain() {
	debug.SetMemoryLimit(768 << 20)
	st := json.NewEncoder(os.Stderr)
	err := func() error {
		var n uint32
		if err := binary.Read(os.Stdin, binary.BigEndian, &n); err != nil || n > 16<<20 {
			return &logoFatal{"no job", true}
		}
		b := make([]byte, n)
		if _, err := io.ReadFull(os.Stdin, b); err != nil {
			return &logoFatal{"no job", true}
		}
		var job logoJob
		if err := json.Unmarshal(b, &job); err != nil {
			return &logoFatal{"bad job", true}
		}
		return runLogo(job, os.Stdin, os.Stdout, func(m map[string]any) { st.Encode(m) })
	}()
	if err != nil {
		var f *logoFatal
		st.Encode(map[string]any{"fatal": err.Error(), "permanent": errors.As(err, &f) && f.permanent})
		os.Exit(2)
	}
}

type logoES struct {
	video    bool
	typ      byte
	lang     string
	st       *tsStream
	buf      []byte
	pts, dts int64
	want     int
	has      bool
	key      bool
	at       time.Time
}

type logoPend struct {
	pts int64
	key bool
	at  time.Time
}

type logoRun struct {
	job    logoJob
	img    image.Image
	out    io.Writer
	status func(map[string]any)

	pmtPID   int
	pmtSig   string
	es       map[int]*logoES
	wrapLast int64
	wrapOK   bool

	dec     frameDecoder
	waitKey bool
	lastIn  int64
	pend    []logoPend
	decErrs int

	enc      *go264.Encoder
	encW     int
	encH     int
	srcW     int
	srcH     int
	sc       *logoScaler
	odur     int64 // output picture step: above r.dur when the frame rate is lowered
	slot     int64 // next picture time kept when lowering the frame rate
	keyNext  bool  // a source keyframe was left out: the next picture kept is one
	dur      int64
	yuv      []byte
	ov       *logoOverlay
	encQ     []logoPend
	lastOut  int64
	started  bool
	mux      *tsMuxer
	vst      *tsStream
	ver      byte
	audio    []muxSample
	frames   int
	outBytes int
	lagMax   time.Duration
	tick     time.Time
	tickPTS  int64
}

func runLogo(job logoJob, in io.Reader, out io.Writer, status func(map[string]any)) error {
	var img image.Image
	if len(job.Img) > 0 {
		var err error
		if img, _, err = image.Decode(bytes.NewReader(job.Img)); err != nil {
			return &logoFatal{"logo image unreadable: " + err.Error(), true}
		}
	}
	r := &logoRun{job: job, img: img, out: out, status: status, pmtPID: -1, waitKey: true, lastOut: -1 << 62, tick: time.Now()}
	buf := make([]byte, 188*256)
	var pend []byte
	for {
		n, err := in.Read(buf)
		if n > 0 {
			pend = append(pend, buf[:n]...)
			for len(pend) >= 188 && pend[0] != 0x47 {
				i := indexSync(pend)
				if i < 0 {
					pend = pend[:0]
					break
				}
				pend = pend[i:]
			}
			full := len(pend) / 188 * 188
			for i := 0; i < full; i += 188 {
				if err := r.packet(pend[i : i+188]); err != nil {
					return err
				}
			}
			pend = append(pend[:0], pend[full:]...)
			r.report()
		}
		if err != nil {
			if err == io.EOF {
				return r.finish()
			}
			return err
		}
	}
}

// report: once a second, pictures per second of the picture's own time (the source arrives in bursts) and how much
// later than the source the logo picture leaves
func (r *logoRun) report() {
	if d := time.Since(r.tick); d >= time.Second {
		fps, kbps := 0.0, 0.0
		if span := float64(r.lastOut-r.tickPTS) / 90000; r.started && r.tickPTS != 0 && span > 0 {
			fps, kbps = float64(r.frames)/span, float64(r.outBytes)*8/span/1000
		}
		m := map[string]any{"fps": fps, "w": r.encW, "h": r.encH, "lag_ms": r.lagMax.Milliseconds(), "kbps": kbps, "errors": r.decErrs}
		if r.enc != nil {
			m["enc"] = r.enc.Backend()
		}
		if r.dec != nil {
			m["dec"] = r.dec.name()
		}
		r.status(m)
		r.frames, r.outBytes, r.lagMax, r.tick = 0, 0, 0, time.Now()
		if r.started {
			r.tickPTS = r.lastOut
		}
	}
}

func readTS33(b []byte) int64 {
	return int64(b[0]>>1&7)<<30 | int64(b[1])<<22 | int64(b[2]>>1)<<15 | int64(b[3])<<7 | int64(b[4]>>1)
}

// unwrap: 33-bit timestamps made continuous (all tracks against the same last value, they stay seconds apart)
func (r *logoRun) unwrap(t int64) int64 {
	const w = int64(1) << 33
	if !r.wrapOK {
		r.wrapOK, r.wrapLast = true, t
		return t
	}
	v := r.wrapLast - r.wrapLast%w + t
	if r.wrapLast < 0 {
		v = r.wrapLast - (r.wrapLast%w + w) + t
	}
	switch {
	case v-r.wrapLast > w/2:
		v -= w
	case r.wrapLast-v > w/2:
		v += w
	}
	r.wrapLast = v
	return v
}

func (r *logoRun) packet(pkt []byte) error {
	pid := int(pkt[1]&0x1f)<<8 | int(pkt[2])
	pusi := pkt[1]&0x40 != 0
	afc := pkt[3] >> 4 & 3
	i, rai := 4, false
	if afc&2 != 0 {
		if pkt[4] > 0 {
			rai = pkt[5]&0x40 != 0
		}
		i += 1 + int(pkt[4])
	}
	if afc&1 == 0 || i >= 188 {
		return nil
	}
	pl := pkt[i:]
	if pid == 0 {
		if pusi {
			r.pat(pl)
		}
		return nil
	}
	if pid == r.pmtPID {
		if pusi {
			return r.pmt(pl)
		}
		return nil
	}
	e := r.es[pid]
	if e == nil {
		return nil
	}
	if pusi {
		if err := r.flushES(e); err != nil {
			return err
		}
		if len(pl) < 14 || pl[0] != 0 || pl[1] != 0 || pl[2] != 1 || pl[7]&0x80 == 0 {
			return nil
		}
		hl := 9 + int(pl[8])
		if hl > len(pl) {
			return nil
		}
		pts := r.unwrap(readTS33(pl[9:]))
		dts := pts
		if pl[7]&0x40 != 0 && len(pl) >= 19 {
			dts = r.unwrap(readTS33(pl[14:]))
		}
		e.want = 0
		if n := int(pl[4])<<8 | int(pl[5]); n > 0 {
			e.want = n - 3 - int(pl[8])
		}
		if e.st != nil {
			e.st.sid = pl[3]
		}
		e.buf = append(e.buf[:0], pl[hl:]...)
		e.pts, e.dts, e.has, e.key, e.at = pts, dts, true, rai, time.Now()
	} else if e.has {
		e.buf = append(e.buf, pl...)
		if len(e.buf) > 8<<20 {
			e.has = false
		}
	}
	if e.has && e.want > 0 && len(e.buf) >= e.want {
		e.buf = e.buf[:e.want]
		return r.flushES(e)
	}
	return nil
}

func logoSection(pl []byte) []byte {
	if len(pl) < 1+int(pl[0])+3 {
		return nil
	}
	sec := pl[1+int(pl[0]):]
	n := int(sec[1]&0x0f)<<8 | int(sec[2])
	if 3+n > len(sec) || n < 9 {
		return nil
	}
	return sec[:3+n-4]
}

func (r *logoRun) pat(pl []byte) {
	sec := logoSection(pl)
	if sec == nil || sec[0] != 0 {
		return
	}
	for j := 8; j+4 <= len(sec); j += 4 {
		if prog := int(sec[j])<<8 | int(sec[j+1]); prog != 0 {
			r.pmtPID = int(sec[j+2]&0x1f)<<8 | int(sec[j+3])
			return
		}
	}
}

// pmt: the tracks; the output (video 0x100, sound 0x101...) is made again when they change
func (r *logoRun) pmt(pl []byte) error {
	sec := logoSection(pl)
	if sec == nil || sec[0] != 2 || len(sec) < 12 {
		return nil
	}
	pil := int(sec[10]&0x0f)<<8 | int(sec[11])
	es := map[int]*logoES{}
	var order []int
	vid := false
	for j := 12 + pil; j+5 <= len(sec); {
		typ := sec[j]
		pid := int(sec[j+1]&0x1f)<<8 | int(sec[j+2])
		il := int(sec[j+3]&0x0f)<<8 | int(sec[j+4])
		e := &logoES{typ: typ}
		for d := j + 5; d+2 <= j+5+il && d+2 <= len(sec); d += 2 + int(sec[d+1]) {
			tag, dl := sec[d], int(sec[d+1])
			switch {
			case tag == 0x0A && dl >= 3 && d+5 <= len(sec):
				e.lang = string(sec[d+2 : d+5])
			case tag == 0x6A && typ == 6:
				e.typ = 0x81
			case tag == 0x7A && typ == 6:
				e.typ = 0x87
			}
		}
		switch e.typ {
		case 0x1B:
			if !vid {
				e.video, vid = true, true
				es[pid] = e
				order = append(order, pid)
			}
		case 0x24, 0x01, 0x02:
			if !vid {
				return &logoFatal{"only H.264 video can carry a logo", true}
			}
		case 0x0F, 0x11, 0x03, 0x04, 0x81, 0x87:
			es[pid] = e
			order = append(order, pid)
		}
		j += 5 + il
	}
	if !vid {
		return &logoFatal{"no H.264 video track", true}
	}
	sig := fmt.Sprint(order, func() (s []string) {
		for _, p := range order {
			s = append(s, fmt.Sprintf("%x%s", es[p].typ, es[p].lang))
		}
		return
	}())
	if sig == r.pmtSig {
		return nil
	}
	if err := r.finish(); err != nil {
		return err
	}
	r.pmtSig, r.es = sig, es
	r.ver++
	m := &tsMuxer{pcrPID: 0x100, video: true, ver: r.ver & 31}
	r.vst = &tsStream{pid: 0x100, typ: 0x1B, sid: 0xE0, tr: &mp4Track{kind: "vide", codec: "avc", raw: true}}
	m.streams = append(m.streams, r.vst)
	pid := uint16(0x101)
	for _, p := range order {
		e := es[p]
		if e.video {
			continue
		}
		sid := byte(0xC0)
		if e.typ == 0x81 || e.typ == 0x87 {
			sid = 0xBD
		}
		e.st = &tsStream{pid: pid, typ: e.typ, sid: sid, tr: &mp4Track{kind: "soun", raw: true, lang: e.lang}}
		m.streams = append(m.streams, e.st)
		pid++
	}
	r.mux, r.audio, r.started = m, nil, false
	r.resetVideo()
	return nil
}

func (r *logoRun) flushES(e *logoES) error {
	if !e.has {
		return nil
	}
	e.has = false
	if len(e.buf) == 0 {
		return nil
	}
	if e.video {
		return r.video(e.buf, e.pts, e.key || hasIDR(e.buf), e.at)
	}
	if e.st != nil {
		r.audio = append(r.audio, muxSample{st: e.st, pts: e.pts, dts: e.pts, data: slices.Clone(e.buf)})
		if len(r.audio) > 2000 {
			r.audio = r.audio[len(r.audio)-2000:]
		}
	}
	return nil
}

// hasIDR: an IDR slice in the Annex-B access unit (start codes scanned, nothing unescaped)
func hasIDR(au []byte) bool {
	for i := 0; i+3 < len(au); i++ {
		if au[i] == 0 && au[i+1] == 0 && au[i+2] == 1 {
			if au[i+3]&0x1f == 5 {
				return true
			}
			i += 2
		}
	}
	return false
}

func (r *logoRun) resetVideo() {
	if r.dec != nil {
		r.dec.close()
	}
	r.dec = newFrameDecoder(r.job.HWDec)
	r.pend, r.waitKey, r.decErrs, r.dur, r.lastIn, r.slot = r.pend[:0], true, 0, 0, 0, 0
}

func (r *logoRun) video(au []byte, pts int64, key bool, at time.Time) error {
	if r.lastIn != 0 && (pts < r.lastIn-90000 || pts > r.lastIn+10*90000) {
		// the source jumped (reconnect, other program): start again at its next keyframe
		if err := r.flushEnc(); err != nil {
			return err
		}
		r.resetVideo()
	}
	if r.waitKey && !key {
		return nil
	}
	r.waitKey, r.lastIn = false, pts
	r.pend = append(r.pend, logoPend{pts, key, at})
	pics, errs := r.dec.decode(au)
	for i, p := range pics {
		if err := r.picture(p); err != nil {
			for _, q := range pics[i+1:] {
				q.release()
			}
			return err
		}
	}
	r.decErrs += errs
	if len(pics) > 0 {
		r.decErrs = 0
	} else if r.decErrs > 250 {
		return &logoFatal{"the video cannot be decoded", false}
	}
	if len(r.pend) > 16 {
		r.sortPend()
		r.pend = append(r.pend[:0], r.pend[len(r.pend)-16:]...)
	}
	return nil
}

func (r *logoRun) sortPend() {
	sort.Slice(r.pend, func(i, j int) bool { return r.pend[i].pts < r.pend[j].pts })
}

// frameDur: the smallest step between the pictures waiting (90 kHz), 25 fps when unknown
func (r *logoRun) frameDur() int64 {
	if r.dur > 0 {
		return r.dur
	}
	r.sortPend()
	d := int64(0)
	for i := 1; i < len(r.pend); i++ {
		if s := r.pend[i].pts - r.pend[i-1].pts; s >= 900 && s <= 9000 && (d == 0 || s < d) {
			d = s
		}
	}
	if d == 0 {
		return 3600
	}
	return d
}

func (r *logoRun) picture(p *frame) error {
	defer p.release()
	if p.chroma != 1 || p.depth != 8 {
		return &logoFatal{fmt.Sprintf("unsupported picture format (%d-bit, chroma %d)", p.depth, p.chroma), true}
	}
	x0, y0, w, h := p.X0, p.Y0, p.W, p.H
	if len(r.pend) == 0 {
		return nil
	}
	r.sortPend()
	in := r.pend[0]
	r.pend = r.pend[1:]
	if r.enc == nil || w != r.srcW || h != r.srcH {
		if err := r.openEnc(w, h); err != nil {
			return err
		}
	}
	if r.odur > r.dur {
		// lower frame rate: a picture is kept once its time reaches the next slot
		if r.slot != 0 && in.pts < r.slot-r.dur/2 && in.pts > r.slot-2*r.odur {
			r.keyNext = r.keyNext || in.key
			return nil
		}
		if r.slot == 0 || in.pts >= r.slot+r.odur || in.pts <= r.slot-2*r.odur {
			r.slot = in.pts // first picture, or the source jumped
		}
		r.slot += r.odur
		in.key, r.keyNext = in.key || r.keyNext, false
	}
	if r.sc != nil {
		r.yuv = r.yuv[:r.encW*r.encH*3/2]
		r.sc.scale(r.yuv, p, x0, y0)
	} else {
		y := r.yuv[:0]
		for j := 0; j < h; j++ {
			o := (y0+j)*p.StrideY + x0
			y = append(y, p.Y[o:o+w]...)
		}
		for _, pl := range [][]uint8{p.Cb, p.Cr} {
			for j := 0; j < h/2; j++ {
				o := (y0/2+j)*p.StrideC + x0/2
				y = append(y, pl[o:o+w/2]...)
			}
		}
		r.yuv = y
	}
	r.ov.draw(r.yuv, r.encW, r.encH)
	if in.key {
		r.enc.ForceKeyFrame()
	}
	r.encQ = append(r.encQ, in)
	b, err := r.enc.Encode(r.yuv)
	if err != nil {
		return &logoFatal{"encoder: " + err.Error(), false}
	}
	return r.encoded(b)
}

func (r *logoRun) openEnc(sw, sh int) error {
	if err := r.flushEnc(); err != nil {
		return err
	}
	r.dur = r.frameDur()
	r.odur, r.slot = r.dur, 0
	if r.job.FPS > 0 && int64(90000/r.job.FPS) > r.dur*11/10 {
		r.odur = int64(90000 / r.job.FPS)
	}
	w, h := sw, sh
	r.srcW, r.srcH, r.sc = sw, sh, nil
	if r.job.MaxH >= 64 && sh > r.job.MaxH {
		h = r.job.MaxH &^ 1
		w = (sw*h/sh + 1) &^ 1
		r.sc = newLogoScaler(sw, sh, w, h)
	}
	maxKbps := 5000
	switch {
	case h <= 360:
		maxKbps = 1500
	case h <= 480:
		maxKbps = 2500
	case h <= 576:
		maxKbps = 3000
	case h <= 720:
		maxKbps = 4000
	}
	crf := 26.0
	switch r.job.Quality {
	case "eco":
		crf, maxKbps = 30, maxKbps*2/3
	case "high":
		crf, maxKbps = 22, maxKbps*3/2
	}
	var enc *go264.Encoder
	if r.job.HWEnc {
		// GPU: the encoder keeps its own rate control, at a bitrate for the size and quality
		if e, err := go264.NewEncoder(go264.EncoderConfig{Width: w, Height: h, FPSNum: 90000, FPSDen: int(r.odur), GOPSize: int(4 * 90000 / r.odur),
			BitrateKbps: hwKbps(h, r.job.Quality)}); err == nil {
			if enc = e; e.Backend() == "cpu" {
				e.Close()
				enc = nil
			}
		}
	}
	if enc == nil {
		var err error
		enc, err = go264.NewEncoder(go264.EncoderConfig{Width: w, Height: h, FPSNum: 90000, FPSDen: int(r.odur), GOPSize: int(4 * 90000 / r.odur),
			// Slices -1: about 2 per core, encoded side by side (1 slice: an HD picture stayed below real time whatever the cores)
			RateFactor: crf, VBVMaxrateKbps: maxKbps, VBVBufferKbits: maxKbps, Slices: -1, ForceSoftware: true,
			MotionSearch: go264.MotionSearchZero, ModeDecision: go264.ModeDecisionFast})
		if err != nil {
			return &logoFatal{"encoder: " + err.Error(), true}
		}
	}
	r.enc, r.encW, r.encH = enc, w, h
	r.yuv = make([]byte, 0, w*h*3/2)
	r.ov = nil
	if r.img != nil {
		r.ov = newLogoOverlay(r.img, w, h, r.job)
	}
	return nil
}

func (r *logoRun) flushEnc() error {
	if r.enc == nil {
		return nil
	}
	b, err := r.enc.Flush()
	if err == nil {
		err = r.encoded(b)
	}
	r.enc.Close()
	r.enc, r.encQ = nil, r.encQ[:0]
	return err
}

func (r *logoRun) encoded(b []byte) error {
	if len(b) == 0 || len(r.encQ) == 0 {
		return nil
	}
	in := r.encQ[0]
	r.encQ = r.encQ[1:]
	pts := in.pts
	if pts <= r.lastOut {
		pts = r.lastOut + r.odur
	}
	r.lastOut = pts
	ss := []muxSample{{st: r.vst, pts: pts, dts: pts, data: b, key: hasIDR(b)}}
	if !r.started {
		// sound from before the first picture would come as a burst ahead of it
		r.started = true
		r.audio = slices.DeleteFunc(r.audio, func(a muxSample) bool { return a.pts < pts-27000 })
	}
	rest := r.audio[:0]
	for _, a := range r.audio {
		if a.pts <= pts+27000 {
			ss = append(ss, a)
		} else {
			rest = append(rest, a)
		}
	}
	r.audio = rest
	r.mux.write(ss)
	out := r.mux.take()
	_, err := r.out.Write(out)
	r.mux.recycle(out)
	r.frames++
	r.outBytes += len(b)
	r.lagMax = max(r.lagMax, time.Since(in.at))
	return err
}

func (r *logoRun) finish() error {
	for _, e := range r.es {
		if err := r.flushES(e); err != nil {
			return err
		}
	}
	if r.dec != nil {
		pics := r.dec.flush()
		for i, p := range pics {
			if err := r.picture(p); err != nil {
				for _, q := range pics[i+1:] {
					q.release()
				}
				return err
			}
		}
		r.dec.close()
	}
	return r.flushEnc()
}

// logoOverlay: the logo scaled for one picture size, in the picture's YUV with its alpha
type logoOverlay struct {
	x, y, lw, lh int
	ly, la       []byte
	lu, lv, ca   []byte
}

func newLogoOverlay(img image.Image, w, h int, job logoJob) *logoOverlay {
	size := job.Size
	if size <= 0 {
		size = 10
	}
	size = min(max(size, 3), 30)
	op := job.Opacity
	if op <= 0 || op > 100 {
		op = 85
	}
	b := img.Bounds()
	if b.Dx() <= 0 || b.Dy() <= 0 {
		return nil
	}
	lh := max(h*size/100, 8)
	lw := lh * b.Dx() / b.Dy()
	if lw > w*30/100 {
		lw = w * 30 / 100
		lh = lw * b.Dy() / b.Dx()
	}
	lw, lh = max(lw&^1, 2), max(lh&^1, 2)
	mx, my := max(w*3/100, 8)&^1, max(h*4/100, 8)&^1
	o := &logoOverlay{lw: lw, lh: lh, x: w - lw - mx, y: my}
	switch job.Pos {
	case "tl":
		o.x = mx
	case "bl":
		o.x, o.y = mx, h-lh-my
	case "br":
		o.y = h - lh - my
	}
	o.x, o.y = max(o.x, 0)&^1, max(o.y, 0)&^1
	// box filter of the source over each logo pixel, premultiplied 0..255
	rgba := make([]uint32, lw*lh*4)
	for j := 0; j < lh; j++ {
		sy0, sy1 := b.Min.Y+j*b.Dy()/lh, b.Min.Y+(j+1)*b.Dy()/lh
		sy1 = max(sy1, sy0+1)
		for i := 0; i < lw; i++ {
			sx0, sx1 := b.Min.X+i*b.Dx()/lw, b.Min.X+(i+1)*b.Dx()/lw
			sx1 = max(sx1, sx0+1)
			var sr, sg, sb, sa, n uint32
			for sy := sy0; sy < sy1; sy++ {
				for sx := sx0; sx < sx1; sx++ {
					cr, cg, cb, ca := img.At(sx, sy).RGBA()
					sr, sg, sb, sa, n = sr+cr>>8, sg+cg>>8, sb+cb>>8, sa+ca>>8, n+1
				}
			}
			k := (j*lw + i) * 4
			rgba[k], rgba[k+1], rgba[k+2], rgba[k+3] = sr/n, sg/n, sb/n, sa/n
		}
	}
	hd := h >= 720
	yuv := func(r, g, b, a uint32) (byte, byte, byte) {
		if a == 0 {
			return 16, 128, 128
		}
		fr, fg, fb := int(r*255/a), int(g*255/a), int(b*255/a)
		if hd {
			return byte(16 + (47*fr+157*fg+16*fb+128)>>8), byte(128 + (-26*fr-87*fg+112*fb+128)>>8), byte(128 + (112*fr-102*fg-10*fb+128)>>8)
		}
		return byte(16 + (66*fr+129*fg+25*fb+128)>>8), byte(128 + (-38*fr-74*fg+112*fb+128)>>8), byte(128 + (112*fr-94*fg-18*fb+128)>>8)
	}
	o.ly, o.la = make([]byte, lw*lh), make([]byte, lw*lh)
	for k := 0; k < lw*lh; k++ {
		yv, _, _ := yuv(rgba[k*4], rgba[k*4+1], rgba[k*4+2], rgba[k*4+3])
		o.ly[k], o.la[k] = yv, byte(rgba[k*4+3]*uint32(op)/100)
	}
	cw, ch := lw/2, lh/2
	o.lu, o.lv, o.ca = make([]byte, cw*ch), make([]byte, cw*ch), make([]byte, cw*ch)
	for j := 0; j < ch; j++ {
		for i := 0; i < cw; i++ {
			var sr, sg, sb, sa uint32
			for _, k := range [4]int{(2*j*lw + 2*i) * 4, (2*j*lw + 2*i + 1) * 4, ((2*j+1)*lw + 2*i) * 4, ((2*j+1)*lw + 2*i + 1) * 4} {
				sr, sg, sb, sa = sr+rgba[k], sg+rgba[k+1], sb+rgba[k+2], sa+rgba[k+3]
			}
			_, u, v := yuv(sr/4, sg/4, sb/4, sa/4)
			c := j*cw + i
			o.lu[c], o.lv[c], o.ca[c] = u, v, byte(sa/4*uint32(op)/100)
		}
	}
	return o
}

func blendRow(dst, src, alpha []byte) {
	for i, a := range alpha {
		if a != 0 {
			dst[i] = byte((uint32(dst[i])*(255-uint32(a)) + uint32(src[i])*uint32(a) + 127) / 255)
		}
	}
}

// draw: the logo onto an I420 picture of the size it was made for
func (o *logoOverlay) draw(yuv []byte, w, h int) {
	if o == nil || o.x+o.lw > w || o.y+o.lh > h {
		return
	}
	for j := 0; j < o.lh; j++ {
		d := (o.y+j)*w + o.x
		blendRow(yuv[d:d+o.lw], o.ly[j*o.lw:(j+1)*o.lw], o.la[j*o.lw:(j+1)*o.lw])
	}
	cw, ch, pw := o.lw/2, o.lh/2, w/2
	for k, src := range [][]byte{o.lu, o.lv} {
		base := w*h + k*(w/2)*(h/2)
		for j := 0; j < ch; j++ {
			d := base + (o.y/2+j)*pw + o.x/2
			blendRow(yuv[d:d+cw], src[j*cw:(j+1)*cw], o.ca[j*cw:(j+1)*cw])
		}
	}
}
