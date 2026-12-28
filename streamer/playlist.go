package main

import (
	"bufio"
	"container/heap"
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"math"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"
)

// Created channels: movies / episodes / files played one after the other (and looped) as a live channel.
// TS, MP4 and MKV are demuxed natively and remuxed to MPEG-TS with a continuous timeline; codecs are copied (no re-encoding).

type avPacket struct {
	tr       *mp4Track
	dts, pts int64 // 90 kHz
	data     []byte
	key      bool
}

type demuxer interface {
	tracks() []*mp4Track
	next() (*avPacket, error)
	close()
}

type pacer struct {
	t0 time.Time
	o0 int64
}

var realtime = true

func (p *pacer) wait(ctx context.Context, dts int64) {
	if !realtime {
		return
	}
	ahead := time.Duration(dts-p.o0)*time.Second/90000 - time.Since(p.t0)
	if ahead < -5*time.Second {
		p.t0, p.o0 = time.Now(), dts
		return
	}
	if ahead > 700*time.Millisecond {
		sleepCtx(ctx, ahead-500*time.Millisecond)
	}
}

func (h *Hub) pullPlaylist(ctx context.Context, c *Content, onData func()) error {
	if len(c.Sources) == 0 {
		return errors.New("the created channel has no item")
	}
	var prev *tsMuxer
	var ver byte
	out := int64(90000 * 10)
	pc := &pacer{t0: time.Now(), o0: out}
	first := true
	started := func() {
		if first {
			first = false
			onData()
		}
	}
	learned := map[string]float64{} // length of the items without a known duration, measured on the first loop
	resume := loadPos(h.id)         // after an engine update / restart: on from the item that was playing
	defer func() { h.mu.Lock(); h.now = nil; h.mu.Unlock() }()
	for ctx.Err() == nil {
		items := playItems(c) // folders read again at every loop: new files played, removed ones gone
		if len(items) == 0 {
			return errors.New("no TS, MP4, MKV or AVI file in the created channel's folders on this server")
		}
		from := resume.from(items)
		resume = plPos{}
		played := 0
		for i := from; i < len(items); i++ {
			if ctx.Err() != nil {
				return nil
			}
			it := items[i]
			n := &nowPlaying{index: i + 1, total: len(items), title: it.title, start: time.Now(), dur: learned[it.src], measured: learned[it.src] > 0}
			if it.dur > 0 {
				n.dur = it.dur
			}
			h.mu.Lock()
			h.now = n
			h.mu.Unlock()
			savePos(h.id, plPos{Src: it.src, Index: i, Start: n.start.Unix(), Dur: n.dur})
			end, err := h.playItem(ctx, it.src, c, &prev, &ver, out, pc, started)
			if end > out {
				learned[it.src] = float64(end-out) / 90000
				out, played = end+18000, played+1
			}
			if err != nil && ctx.Err() == nil {
				streamEvent(h.id, "warning", fmt.Sprintf("item %d (%s): %v", i+1, it.title, err))
			}
		}
		if played == 0 && from == 0 {
			return errors.New("no item of the created channel can be played")
		}
	}
	return nil
}

// itemTracks: a created channel set to an audio language (Map: "fr:*:*") sends only the item's tracks in that language,
// the item's first one when it has none; not set, every track
func itemTracks(trs []*mp4Track, want []string) []*mp4Track {
	var v, a, keep []*mp4Track
	for _, t := range trs {
		if t.kind == "soun" {
			a = append(a, t)
		} else {
			v = append(v, t)
		}
	}
	// no language chosen: every track, the file's default one first (the player starts on the first)
	if len(want) == 0 {
		for i, t := range a {
			if !t.nodef {
				if i > 0 && a[0].nodef {
					a = append(append([]*mp4Track{t}, a[:i]...), a[i+1:]...)
				}
				break
			}
		}
		return append(v, a...)
	}
	for i, id := range mp4AudioIDs(a) {
		if wanted(want, id) {
			keep = append(keep, a[i])
		}
	}
	if len(keep) == 0 && len(a) > 0 {
		keep = a[:1]
	}
	return append(v, keep...)
}

func itemTitle(c *Content, i int, src string) string {
	if i < len(c.Titles) && c.Titles[i] != "" {
		return c.Titles[i]
	}
	return filepath.Base(src)
}

// a folder of a created channel (panel: "folder:" + path on this server): its files, sub folders included
const folderSrc = "folder:"

const maxPlayItems = 50000

// files openDemux plays
var playExt = map[string]bool{".ts": true, ".m2ts": true, ".mts": true, ".mp4": true, ".m4v": true, ".mov": true, ".mkv": true, ".webm": true, ".avi": true}

type plItem struct {
	src, title string
	dur        float64 // seconds, 0 = unknown
}

// playItems: the channel's items for this loop, each folder replaced by its files in name order
func playItems(c *Content) []plItem {
	var out []plItem
	for i, src := range c.Sources {
		if dir, ok := strings.CutPrefix(src, folderSrc); ok {
			for _, f := range folderFiles(dir, maxPlayItems-len(out)) {
				out = append(out, plItem{src: f, title: filepath.Base(f)})
			}
			continue
		}
		if len(out) >= maxPlayItems {
			break
		}
		it := plItem{src: src, title: itemTitle(c, i, src)}
		if i < len(c.Durations) && c.Durations[i] > 0 {
			it.dur = float64(c.Durations[i])
		}
		out = append(out, it)
	}
	return out
}

// folderFiles: the TS / MP4 / MKV files of a folder and its sub folders (links followed), in name order with numbers
// as numbers (Saison 2 before Saison 10, E9 before E10); hidden files and files still being copied are left out
func folderFiles(dir string, limit int) []string {
	var out []string
	if !filepath.IsAbs(dir) {
		return nil
	}
	seen := map[string]bool{}
	var walk func(d string, depth int)
	walk = func(d string, depth int) {
		real, err := filepath.EvalSymlinks(d)
		if err != nil || seen[real] || depth > 16 {
			return
		}
		seen[real] = true
		ents, err := os.ReadDir(d)
		if err != nil {
			return
		}
		sort.Slice(ents, func(i, j int) bool { return natLess(ents[i].Name(), ents[j].Name()) })
		for _, e := range ents {
			if len(out) >= limit {
				return
			}
			if strings.HasPrefix(e.Name(), ".") {
				continue
			}
			p := filepath.Join(d, e.Name())
			st, err := os.Stat(p)
			switch {
			case err != nil:
			case st.IsDir():
				walk(p, depth+1)
			case playExt[strings.ToLower(filepath.Ext(p))] && st.Size() > 0 && time.Since(st.ModTime()) >= fileStable:
				out = append(out, p)
			}
		}
	}
	walk(filepath.Clean(dir), 0)
	return out
}

// natLess: name order, case ignored, numbers compared as numbers
func natLess(a, b string) bool {
	x, y := strings.ToLower(a), strings.ToLower(b)
	digits := func(s string) int {
		n := 0
		for n < len(s) && s[n] >= '0' && s[n] <= '9' {
			n++
		}
		return n
	}
	for x != "" && y != "" {
		if i, j := digits(x), digits(y); i > 0 && j > 0 {
			nx, ny := strings.TrimLeft(x[:i], "0"), strings.TrimLeft(y[:j], "0")
			if len(nx) != len(ny) {
				return len(nx) < len(ny)
			}
			if nx != ny {
				return nx < ny
			}
			x, y = x[i:], y[j:]
			continue
		}
		if x[0] != y[0] {
			return x[0] < y[0]
		}
		x, y = x[1:], y[1:]
	}
	if len(x) != len(y) {
		return len(x) < len(y)
	}
	return a < b
}

func (h *Hub) playItem(ctx context.Context, src string, c *Content, prev **tsMuxer, ver *byte, base int64, pc *pacer, started func()) (int64, error) {
	d, err := openItem(ctx, src, c)
	if err != nil {
		return base, err
	}
	defer d.close()
	// length written in the file (MP4 / MKV): "next in 12 min" from the first loop, until the measured one is known
	if l, ok := d.(interface{ length() float64 }); ok && l.length() > 0 {
		h.mu.Lock()
		n := h.now
		if n != nil && !n.measured {
			n.dur = l.length()
		}
		h.mu.Unlock()
		if n != nil && src != "" {
			savePos(h.id, plPos{Src: src, Index: n.index - 1, Start: n.start.Unix(), Dur: l.length()})
		}
	}
	trs := itemTracks(d.tracks(), c.Tracks.Audio)
	if len(trs) == 0 {
		return base, errors.New("no video/audio track that MPEG-TS can carry")
	}
	m := newTSMux(trs)
	*ver = (*ver + 1) & 31
	m.ver = *ver
	if p := *prev; p != nil {
		m.patCC, m.pmtCC = p.patCC, p.pmtCC
		for i, s := range m.streams {
			if i < len(p.streams) {
				s.cc = p.streams[i].cc
			}
		}
	}
	*prev = m
	// origin = smallest decode time of the first packets (video DTS may start before audio)
	var head []*avPacket
	origin := int64(math.MaxInt64)
	for len(head) < 64 {
		pk, err := d.next()
		if err != nil {
			break
		}
		head = append(head, pk)
		origin = min(origin, pk.dts)
	}
	if len(head) == 0 {
		return base, errors.New("empty file")
	}
	m.psi()
	end := base
	var batch []muxSample
	batchT := base
	flush := func() {
		if len(batch) == 0 {
			return
		}
		m.write(batch)
		out := m.take()
		h.feed(out)
		m.recycle(out)
		started()
		batch = batch[:0]
	}
	push := func(pk *avPacket) {
		st := m.stream(pk.tr)
		if st == nil {
			return
		}
		dts, pts := base+pk.dts-origin, base+pk.pts-origin
		if pts < dts {
			pts = dts
		}
		batch = append(batch, muxSample{st: st, pts: pts, dts: dts, data: esData(pk.tr, &mp4Sample{data: pk.data, key: pk.key}), key: pk.key})
		end = max(end, dts)
		if dts-batchT >= 9000 || len(batch) >= 512 {
			flush()
			batchT = dts
			pc.wait(ctx, dts)
		}
	}
	for _, pk := range head {
		push(pk)
	}
	for ctx.Err() == nil {
		pk, err := d.next()
		if err == io.EOF {
			break
		}
		if err != nil {
			flush()
			if end > base {
				return end + 3600, nil
			}
			return base, err
		}
		push(pk)
	}
	flush()
	return end + 3600, nil
}

/* ---------- opening items ---------- */

type readSeekerAt interface {
	io.Reader
	io.ReaderAt
}

func openItem(ctx context.Context, src string, c *Content) (demuxer, error) {
	ext := strings.ToLower(filepath.Ext(strings.SplitN(src, "?", 2)[0]))
	local := strings.HasPrefix(src, "/") || strings.HasPrefix(src, "file://")
	if local {
		path, ok := mediaFile(src)
		if !ok {
			return nil, errors.New("not a video file, or in a protected folder")
		}
		f, err := os.Open(path)
		if err != nil {
			return nil, errors.New("file not found on this server")
		}
		st, _ := f.Stat()
		d, err := openDemux(ext, f, st.Size(), f)
		if err != nil {
			f.Close()
		}
		return d, err
	}
	ra := &httpRA{ctx: ctx, url: src, c: c, blocks: map[int64][]byte{}}
	if err := ra.init(); err != nil {
		return nil, err
	}
	return openDemux(ext, &raReader{ra: ra}, ra.size, nil)
}

type raReader struct {
	ra  *httpRA
	off int64
}

func (r *raReader) Read(p []byte) (int, error) {
	n, err := r.ra.ReadAt(p, r.off)
	r.off += int64(n)
	return n, err
}
func (r *raReader) ReadAt(p []byte, off int64) (int, error) { return r.ra.ReadAt(p, off) }

func openDemux(ext string, r readSeekerAt, size int64, cl io.Closer) (demuxer, error) {
	var hdr [12]byte
	r.ReadAt(hdr[:], 0)
	switch {
	case hdr[0] == 0x1A && hdr[1] == 0x45 && hdr[2] == 0xDF && hdr[3] == 0xA3, ext == ".mkv" || ext == ".webm":
		return newMKV(io.NewSectionReader(r, 0, size), cl)
	case string(hdr[4:8]) == "ftyp", ext == ".mp4" || ext == ".m4v" || ext == ".mov":
		return newMP4File(r, size, cl)
	case hdr[0] == 0x47, ext == ".ts" || ext == ".m2ts" || ext == ".mts":
		return newTSFile(io.NewSectionReader(r, 0, size), cl)
	case string(hdr[0:4]) == "RIFF" && string(hdr[8:12]) == "AVI ", ext == ".avi":
		return newAVI(io.NewSectionReader(r, 0, size), cl)
	}
	return nil, errors.New("unsupported file type (use TS, MP4, MKV or AVI)")
}

// httpRA reads a remote file with Range requests and a small block cache
type httpRA struct {
	ctx    context.Context
	url    string
	c      *Content
	size   int64
	mu     sync.Mutex
	blocks map[int64][]byte
	order  []int64
}

const raBlock = 1 << 20

func (a *httpRA) fetch(b int64) ([]byte, error) {
	req, err := newUpstreamReq("GET", a.url, a.c)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Range", fmt.Sprintf("bytes=%d-%d", b*raBlock, (b+1)*raBlock-1))
	resp, err := chanClient(a.c.Proxy, a.c.ID).Do(req.WithContext(a.ctx))
	if err != nil {
		return nil, shortErr(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != 206 && !(resp.StatusCode == 200 && b == 0) {
		return nil, fmt.Errorf("HTTP %d", resp.StatusCode)
	}
	if a.size == 0 {
		var x, y int64
		if _, err := fmt.Sscanf(resp.Header.Get("Content-Range"), "bytes %d-%d/%d", &x, &y, &a.size); err != nil {
			a.size = resp.ContentLength
		}
	}
	return io.ReadAll(io.LimitReader(resp.Body, raBlock))
}

func (a *httpRA) init() error {
	b, err := a.fetch(0)
	if err != nil {
		return err
	}
	if a.size <= 0 {
		return errors.New("the server does not allow partial downloads")
	}
	a.blocks[0], a.order = b, []int64{0}
	return nil
}

func (a *httpRA) ReadAt(p []byte, off int64) (int, error) {
	n := 0
	for n < len(p) {
		pos := off + int64(n)
		if pos >= a.size {
			return n, io.EOF
		}
		bi := pos / raBlock
		a.mu.Lock()
		blk, ok := a.blocks[bi]
		a.mu.Unlock()
		if !ok {
			var err error
			if blk, err = a.fetch(bi); err != nil {
				return n, err
			}
			a.mu.Lock()
			a.blocks[bi] = blk
			a.order = append(a.order, bi)
			if len(a.order) > 24 {
				delete(a.blocks, a.order[0])
				a.order = a.order[1:]
			}
			a.mu.Unlock()
		}
		i := int(pos - bi*raBlock)
		if i >= len(blk) {
			return n, io.ErrUnexpectedEOF
		}
		n += copy(p[n:], blk[i:])
	}
	return n, nil
}

/* ---------- MPEG-TS files ---------- */

type tsFile struct {
	r      *bufio.Reader
	cl     io.Closer
	pmtPID int
	trs    []*mp4Track
	pid    map[int]*tsES
	queue  []*avPacket
	eof    bool
}

type tsES struct {
	tr      *mp4Track
	buf     []byte
	last    int64
	wrap    int64
	started bool
}

func newTSFile(r io.Reader, cl io.Closer) (demuxer, error) {
	t := &tsFile{r: bufio.NewReaderSize(r, 256<<10), cl: cl, pmtPID: -1}
	for i := 0; t.pid == nil; i++ {
		if i > 40000 {
			return nil, errors.New("no PMT found in TS file")
		}
		pkt, err := t.packet()
		if err != nil {
			return nil, errors.New("no PMT found in TS file")
		}
		t.handle(pkt)
	}
	return t, nil
}

func (t *tsFile) tracks() []*mp4Track { return t.trs }
func (t *tsFile) close() {
	if t.cl != nil {
		t.cl.Close()
	}
}

func (t *tsFile) packet() ([]byte, error) {
	pkt := make([]byte, 188)
	for {
		if _, err := io.ReadFull(t.r, pkt[:1]); err != nil {
			return nil, err
		}
		if pkt[0] == 0x47 {
			break
		}
	}
	_, err := io.ReadFull(t.r, pkt[1:])
	return pkt, err
}

func (t *tsFile) next() (*avPacket, error) {
	for len(t.queue) == 0 {
		if t.eof {
			return nil, io.EOF
		}
		pkt, err := t.packet()
		if err != nil {
			t.eof = true
			for _, e := range t.pid {
				t.emit(e)
			}
			continue
		}
		t.handle(pkt)
	}
	pk := t.queue[0]
	t.queue = t.queue[1:]
	return pk, nil
}

func (t *tsFile) handle(pkt []byte) {
	pid := int(pkt[1]&0x1f)<<8 | int(pkt[2])
	pusi := pkt[1]&0x40 != 0
	afc := pkt[3] >> 4 & 3
	i := 4
	if afc&2 != 0 {
		i += 1 + int(pkt[4])
	}
	if afc&1 == 0 || i >= 188 {
		return
	}
	pl := pkt[i:]
	if pid == 0 && pusi && t.pmtPID < 0 && len(pl) > 1+int(pl[0])+12 {
		sec := pl[1+int(pl[0]):]
		n := int(sec[1]&0x0f)<<8 | int(sec[2])
		for j := 8; j+4 <= 3+n-4 && j+4 <= len(sec); j += 4 {
			if prog := int(sec[j])<<8 | int(sec[j+1]); prog != 0 {
				t.pmtPID = int(sec[j+2]&0x1f)<<8 | int(sec[j+3])
				break
			}
		}
		return
	}
	if pid == t.pmtPID && pusi && t.pid == nil {
		pr := newProber()
		pr.parsePMT(pl)
		t.pid = map[int]*tsES{}
		var vids, auds []*mp4Track
		for _, p := range pr.order {
			e := pr.es[p]
			codec := map[string]string{"h264": "avc", "hevc": "hevc", "aac": "aac", "mpa": "mp3", "ac3": "ac3", "eac3": "eac3"}[e.codec]
			if codec == "" {
				continue
			}
			tr := &mp4Track{codec: codec, kind: "soun", lang: e.lang, raw: true}
			if e.video {
				if len(vids) > 0 {
					continue
				}
				tr.kind = "vide"
				vids = append(vids, tr)
			} else {
				auds = append(auds, tr)
			}
			t.pid[p] = &tsES{tr: tr}
		}
		t.trs = append(vids, auds...)
		return
	}
	e := t.pid[pid]
	if e == nil {
		return
	}
	if pusi {
		t.emit(e)
		e.started = true
	}
	if e.started {
		e.buf = append(e.buf, pl...)
	}
}

func (t *tsFile) emit(e *tsES) {
	b := e.buf
	e.buf = nil
	if len(b) < 14 || b[0] != 0 || b[1] != 0 || b[2] != 1 {
		return
	}
	hl := 9 + int(b[8])
	if hl > len(b) || b[7]&0x80 == 0 {
		return
	}
	rd := func(p []byte) int64 {
		return int64(p[0]>>1&7)<<30 | int64(p[1])<<22 | int64(p[2]>>1)<<15 | int64(p[3])<<7 | int64(p[4]>>1)
	}
	pts := rd(b[9:])
	dts := pts
	if b[7]&0x40 != 0 && len(b) >= 19 {
		dts = rd(b[14:])
	}
	// unwrap the 33-bit clock
	if e.last != 0 && dts+e.wrap < e.last-(1<<32) {
		e.wrap += 1 << 33
	}
	dts += e.wrap
	pts += e.wrap
	if pts < dts-(1<<32) {
		pts += 1 << 33
	}
	e.last = dts
	data := append([]byte{}, b[hl:]...)
	key := e.tr.kind != "vide"
	if !key {
		for _, nal := range nalUnits(data) {
			if len(nal) == 0 {
				continue
			}
			if e.tr.codec == "avc" && nal[0]&0x1f == 5 || e.tr.codec == "hevc" && (nal[0]>>1)&0x3f >= 16 && (nal[0]>>1)&0x3f <= 21 {
				key = true
				break
			}
		}
	}
	t.queue = append(t.queue, &avPacket{tr: e.tr, dts: dts, pts: pts, data: data, key: key})
}

/* ---------- progressive MP4 ---------- */

type mp4Table struct {
	tr    *mp4Track
	off   []int64
	size  []uint32
	dts   []int64
	cto   []int32
	key   []bool
	shift int64
	i     int
}

type mp4File struct {
	secs float64
	r    io.ReaderAt
	cl   io.Closer
	tab  []*mp4Table
	trs  []*mp4Track
}

func newMP4File(r io.ReaderAt, size int64, cl io.Closer) (demuxer, error) {
	var moov []byte
	for off := int64(0); off+8 <= size; {
		var h [16]byte
		if _, err := r.ReadAt(h[:8], off); err != nil {
			break
		}
		bs, hl := int64(binary.BigEndian.Uint32(h[:4])), int64(8)
		if bs == 1 {
			r.ReadAt(h[8:16], off+8)
			bs, hl = int64(binary.BigEndian.Uint64(h[8:16])), 16
		} else if bs == 0 {
			bs = size - off
		}
		if bs < hl {
			break
		}
		if string(h[4:8]) == "moov" {
			if bs > 128<<20 {
				return nil, errors.New("moov too large")
			}
			moov = make([]byte, bs)
			if _, err := r.ReadAt(moov, off); err != nil {
				return nil, errors.New("cannot read moov")
			}
			break
		}
		off += bs
	}
	if moov == nil {
		return nil, errors.New("not a playable MP4 (no moov)")
	}
	tracks, err := parseInit(moov)
	if err != nil {
		return nil, err
	}
	for _, tr := range tracks {
		tr.elst = 0 // its tables apply the edit list themselves
	}
	f := &mp4File{r: r, cl: cl}
	if mv := child(moov, "moov", "mvhd"); len(mv) >= 32 {
		if mv[0] == 1 {
			if ts := u32(mv, 20); ts > 0 {
				f.secs = float64(binary.BigEndian.Uint64(mv[24:])) / float64(ts)
			}
		} else if ts := u32(mv, 12); ts > 0 && u32(mv, 16) != 0xFFFFFFFF {
			f.secs = float64(u32(mv, 16)) / float64(ts)
		}
	}
	boxes(child(moov, "moov"), func(t string, p []byte, _ int) error {
		if t != "trak" {
			return nil
		}
		var id uint32
		if tkhd := child(p, "tkhd"); len(tkhd) >= 24 {
			if tkhd[0] == 1 {
				id = u32(tkhd, 20)
			} else {
				id = u32(tkhd, 12)
			}
		}
		tr := tracks[id]
		if tr == nil || tr.enc != nil || !tsSupported(tr.codec) || (tr.kind != "vide" && tr.kind != "soun") {
			return nil
		}
		if tr.kind == "vide" {
			for _, x := range f.tab {
				if x.tr.kind == "vide" {
					return nil
				}
			}
		}
		if tb := mp4Tables(tr, child(p, "mdia", "minf", "stbl"), child(p, "edts", "elst")); tb != nil {
			f.tab = append(f.tab, tb)
		}
		return nil
	})
	sort.SliceStable(f.tab, func(i, j int) bool { return f.tab[i].tr.kind == "vide" && f.tab[j].tr.kind != "vide" })
	for _, t := range f.tab {
		f.trs = append(f.trs, t.tr)
	}
	return f, nil
}

func mp4Tables(tr *mp4Track, stbl, elst []byte) *mp4Table {
	stsz, stco, co64, stsc, stts := child(stbl, "stsz"), child(stbl, "stco"), child(stbl, "co64"), child(stbl, "stsc"), child(stbl, "stts")
	if len(stsz) < 12 || len(stsc) < 8 || len(stts) < 8 || (len(stco) < 8 && len(co64) < 8) {
		return nil
	}
	t := &mp4Table{tr: tr}
	n := int(u32(stsz, 8))
	if n == 0 || n > 5_000_000 {
		return nil
	}
	fixed := u32(stsz, 4)
	t.size = make([]uint32, n)
	for i := range t.size {
		if fixed != 0 {
			t.size[i] = fixed
		} else if 12+4*i+4 <= len(stsz) {
			t.size[i] = u32(stsz, 12+4*i)
		}
	}
	var chunks []int64
	if len(stco) >= 8 {
		for i := 0; i < int(u32(stco, 4)) && 8+4*i+4 <= len(stco); i++ {
			chunks = append(chunks, int64(u32(stco, 8+4*i)))
		}
	} else {
		for i := 0; i < int(u32(co64, 4)) && 8+8*i+8 <= len(co64); i++ {
			chunks = append(chunks, int64(binary.BigEndian.Uint64(co64[8+8*i:])))
		}
	}
	type sc struct{ first, per int }
	var scs []sc
	for i := 0; i < int(u32(stsc, 4)) && 8+12*i+12 <= len(stsc); i++ {
		scs = append(scs, sc{int(u32(stsc, 8+12*i)), int(u32(stsc, 12+12*i))})
	}
	t.off = make([]int64, 0, n)
	for ci := range chunks {
		per := 0
		for _, s := range scs {
			if s.first <= ci+1 {
				per = s.per
			}
		}
		o := chunks[ci]
		for k := 0; k < per && len(t.off) < n; k++ {
			t.off = append(t.off, o)
			o += int64(t.size[len(t.off)-1])
		}
	}
	n = min(n, len(t.off))
	t.dts = make([]int64, 0, n)
	var d int64
	for i := 0; i < int(u32(stts, 4)) && 8+8*i+8 <= len(stts) && len(t.dts) < n; i++ {
		cnt, delta := int(u32(stts, 8+8*i)), int64(u32(stts, 12+8*i))
		for k := 0; k < cnt && len(t.dts) < n; k++ {
			t.dts = append(t.dts, d)
			d += delta
		}
	}
	n = min(n, len(t.dts))
	t.cto = make([]int32, n)
	if ctts := child(stbl, "ctts"); len(ctts) >= 8 {
		j := 0
		for i := 0; i < int(u32(ctts, 4)) && 8+8*i+8 <= len(ctts); i++ {
			cnt, v := int(u32(ctts, 8+8*i)), int32(u32(ctts, 12+8*i))
			for k := 0; k < cnt && j < n; k++ {
				t.cto[j] = v
				j++
			}
		}
	}
	t.key = make([]bool, n)
	if stss := child(stbl, "stss"); len(stss) >= 8 {
		for i := 0; i < int(u32(stss, 4)) && 8+4*i+4 <= len(stss); i++ {
			if k := int(u32(stss, 8+4*i)) - 1; k >= 0 && k < n {
				t.key[k] = true
			}
		}
	} else {
		for i := range t.key {
			t.key[i] = true
		}
	}
	if len(elst) >= 8 && u32(elst, 4) > 0 {
		if elst[0] == 1 && len(elst) >= 28 {
			t.shift = int64(binary.BigEndian.Uint64(elst[16:]))
		} else if len(elst) >= 20 {
			t.shift = int64(int32(u32(elst, 12)))
		}
		if t.shift < 0 {
			t.shift = 0
		}
	}
	t.off, t.size = t.off[:n], t.size[:n]
	return t
}

func (f *mp4File) tracks() []*mp4Track { return f.trs }
func (f *mp4File) length() float64     { return f.secs }
func (m *mkvFile) length() float64     { return m.secs }

func (f *mp4File) close() {
	if f.cl != nil {
		f.cl.Close()
	}
}

func (f *mp4File) next() (*avPacket, error) {
	var best *mp4Table
	var bt int64
	for _, t := range f.tab {
		if t.i >= len(t.dts) {
			continue
		}
		if d := to90k(t.dts[t.i]-t.shift, t.tr.timescale); best == nil || d < bt {
			best, bt = t, d
		}
	}
	if best == nil {
		return nil, io.EOF
	}
	i := best.i
	best.i++
	data := make([]byte, best.size[i])
	if _, err := f.r.ReadAt(data, best.off[i]); err != nil && err != io.EOF {
		return nil, err
	}
	ts := best.tr.timescale
	return &avPacket{tr: best.tr, dts: to90k(best.dts[i]-best.shift, ts), pts: to90k(best.dts[i]+int64(best.cto[i])-best.shift, ts), data: data, key: best.key[i]}, nil
}

/* ---------- Matroska / WebM ---------- */

type mkvTrack struct {
	tr    *mp4Track
	strip []byte
	durNS int64
}

type mkvFile struct {
	secs    float64
	r       *bufio.Reader
	cl      io.Closer
	scale   int64
	tracks_ map[uint64]*mkvTrack
	trs     []*mp4Track
	cluster int64
	queue   []*avPacket
	vq      []*avPacket // video packets waiting for their DTS
	vheap   ptsHeap
	vdelay  int64
	eof     bool
}

type ptsHeap []int64

func (h ptsHeap) Len() int           { return len(h) }
func (h ptsHeap) Less(i, j int) bool { return h[i] < h[j] }
func (h ptsHeap) Swap(i, j int)      { h[i], h[j] = h[j], h[i] }
func (h *ptsHeap) Push(x any)        { *h = append(*h, x.(int64)) }
func (h *ptsHeap) Pop() any          { o := *h; x := o[len(o)-1]; *h = o[:len(o)-1]; return x }

func (m *mkvFile) readVint(keepMarker bool) (uint64, int, error) {
	b, err := m.r.ReadByte()
	if err != nil {
		return 0, 0, err
	}
	l := 1
	for mask := byte(0x80); l <= 8 && b&mask == 0; mask >>= 1 {
		l++
	}
	if l > 8 {
		return 0, 1, errors.New("bad EBML")
	}
	v := uint64(b)
	if !keepMarker {
		v &= uint64(0xFF >> l)
	}
	unknown := v == uint64(0xFF>>l)
	for i := 1; i < l; i++ {
		c, err := m.r.ReadByte()
		if err != nil {
			return 0, i, err
		}
		v = v<<8 | uint64(c)
		if c != 0xFF {
			unknown = false
		}
	}
	if !keepMarker && unknown {
		return math.MaxUint64, l, nil
	}
	return v, l, nil
}

func (m *mkvFile) element() (id, size uint64, err error) {
	if id, _, err = m.readVint(true); err != nil {
		return
	}
	size, _, err = m.readVint(false)
	return
}

func (m *mkvFile) bytes(n uint64) ([]byte, error) {
	if n > 64<<20 {
		return nil, errors.New("element too large")
	}
	b := make([]byte, n)
	_, err := io.ReadFull(m.r, b)
	return b, err
}

func ebmlUint(b []byte) uint64 {
	var v uint64
	for _, c := range b {
		v = v<<8 | uint64(c)
	}
	return v
}

func ebmlFloat(b []byte) float64 {
	switch len(b) {
	case 4:
		return float64(math.Float32frombits(binary.BigEndian.Uint32(b)))
	case 8:
		return math.Float64frombits(binary.BigEndian.Uint64(b))
	}
	return 0
}

// sub-elements of an in-memory master element
func ebmlKids(b []byte, fn func(id uint64, p []byte)) {
	for i := 0; i < len(b); {
		rd := func(keep bool) (uint64, bool) {
			if i >= len(b) {
				return 0, false
			}
			l := 1
			for mask := byte(0x80); l <= 8 && b[i]&mask == 0; mask >>= 1 {
				l++
			}
			if l > 8 || i+l > len(b) {
				return 0, false
			}
			v := uint64(b[i])
			if !keep {
				v &= uint64(0xFF >> l)
			}
			for k := 1; k < l; k++ {
				v = v<<8 | uint64(b[i+k])
			}
			i += l
			return v, true
		}
		id, ok := rd(true)
		if !ok {
			return
		}
		size, ok := rd(false)
		if !ok || size > uint64(len(b)-i) {
			return
		}
		fn(id, b[i:i+int(size)])
		i += int(size)
	}
}

func newMKV(r io.Reader, cl io.Closer) (demuxer, error) {
	m := &mkvFile{r: bufio.NewReaderSize(r, 512<<10), cl: cl, scale: 1000000, tracks_: map[uint64]*mkvTrack{}}
	// EBML header
	id, size, err := m.element()
	if err != nil || id != 0x1A45DFA3 {
		return nil, errors.New("not a Matroska file")
	}
	m.r.Discard(int(size))
	if id, _, err = m.element(); err != nil || id != 0x18538067 {
		return nil, errors.New("no Matroska segment")
	}
	for len(m.trs) == 0 {
		id, size, err := m.element()
		if err != nil {
			return nil, errors.New("no tracks in Matroska file")
		}
		switch id {
		case 0x1549A966: // Info
			b, err := m.bytes(size)
			if err != nil {
				return nil, err
			}
			var dur float64
			ebmlKids(b, func(id uint64, p []byte) {
				if id == 0x2AD7B1 {
					if v := int64(ebmlUint(p)); v > 0 {
						m.scale = v
					}
				}
				if id == 0x4489 {
					dur = ebmlFloat(p)
				}
			})
			m.secs = dur * float64(m.scale) / 1e9
		case 0x1654AE6B: // Tracks
			b, err := m.bytes(size)
			if err != nil {
				return nil, err
			}
			m.parseTracks(b)
			if len(m.trs) == 0 {
				return nil, errors.New("no video/audio track that MPEG-TS can carry")
			}
		case 0x1F43B675:
			return nil, errors.New("Matroska tracks come after the media")
		default:
			if size == math.MaxUint64 {
				return nil, errors.New("bad Matroska layout")
			}
			m.r.Discard(int(size))
		}
	}
	return m, nil
}

func (m *mkvFile) parseTracks(b []byte) {
	var vids, auds []*mp4Track
	ebmlKids(b, func(id uint64, te []byte) {
		if id != 0xAE {
			return
		}
		var num, typ uint64
		var codecID, lang string
		var priv, strip []byte
		var durNS int64
		var rate float64
		var ch int
		bad, nodef := false, false
		lang = "und"
		bcp := ""
		ebmlKids(te, func(id uint64, p []byte) {
			switch id {
			case 0xD7:
				num = ebmlUint(p)
			case 0x83:
				typ = ebmlUint(p)
			case 0x86:
				codecID = string(p)
			case 0x63A2:
				priv = p
			case 0x22B59C:
				lang = string(p)
			case 0x88: // FlagDefault
				nodef = ebmlUint(p) == 0
			case 0x22B59D: // LanguageBCP47 (fr-CA), over the old 3-letter one
				if l := iso639(string(p)); l != "" {
					bcp = l
				}
			case 0x23E383:
				durNS = int64(ebmlUint(p))
			case 0xE1:
				ebmlKids(p, func(id uint64, q []byte) {
					if id == 0xB5 {
						rate = ebmlFloat(q)
					} else if id == 0x9F {
						ch = int(ebmlUint(q))
					}
				})
			case 0x6D80:
				ebmlKids(p, func(id uint64, ce []byte) {
					ebmlKids(ce, func(id uint64, x []byte) {
						if id == 0x5034 {
							ebmlKids(x, func(id uint64, y []byte) {
								algo := uint64(0)
								ebmlKids(x, func(id uint64, z []byte) {
									if id == 0x4254 {
										algo = ebmlUint(z)
									} else if id == 0x4255 {
										strip = z
									}
								})
								if algo != 3 {
									bad = true
								}
							})
						} else if id == 0x5035 {
							bad = true
						}
					})
				})
			}
		})
		if bad {
			return
		}
		tr := &mp4Track{id: uint32(num), lang: lang, timescale: 90000, nodef: nodef}
		switch {
		case codecID == "V_MPEG4/ISO/AVC":
			tr.codec, tr.kind = "avc", "vide"
			parseAvcC(tr, priv)
		case codecID == "V_MPEGH/ISO/HEVC":
			tr.codec, tr.kind = "hevc", "vide"
			parseHvcC(tr, priv)
		case strings.HasPrefix(codecID, "A_AAC"):
			tr.codec, tr.kind, tr.asc = "aac", "soun", priv
			if len(priv) < 2 {
				tr.asc = aacASC(codecID, rate, ch)
			}
		case codecID == "A_AC3":
			tr.codec, tr.kind = "ac3", "soun"
		case codecID == "A_EAC3":
			tr.codec, tr.kind = "eac3", "soun"
		case codecID == "A_MPEG/L3" || codecID == "A_MPEG/L2":
			tr.codec, tr.kind = "mp3", "soun"
		default:
			return
		}
		if tr.kind == "vide" && (typ != 1 || len(vids) > 0) || tr.kind == "soun" && typ != 2 {
			return
		}
		if bcp != "" {
			tr.lang = bcp
		}
		if len(tr.lang) != 3 {
			tr.lang = ""
		}
		m.tracks_[num] = &mkvTrack{tr: tr, strip: strip, durNS: durNS}
		if tr.kind == "vide" {
			vids = append(vids, tr)
			if durNS > 0 {
				m.vdelay = 3 * durNS * 9 / 100000
			}
		} else {
			auds = append(auds, tr)
		}
	})
	m.trs = append(vids, auds...)
	if m.vdelay == 0 {
		m.vdelay = 3 * 3600
	}
}

func aacASC(codecID string, rate float64, ch int) []byte {
	aot := 2
	if strings.Contains(codecID, "MAIN") {
		aot = 1
	}
	fi := 3
	for i, r := range aacRates {
		if int(rate) == r {
			fi = i
		}
	}
	if ch <= 0 || ch > 7 {
		ch = 2
	}
	return []byte{byte(aot<<3 | fi>>1), byte((fi&1)<<7 | ch<<3)}
}

func (m *mkvFile) tracks() []*mp4Track { return m.trs }
func (m *mkvFile) close() {
	if m.cl != nil {
		m.cl.Close()
	}
}

func (m *mkvFile) next() (*avPacket, error) {
	for len(m.queue) == 0 {
		if m.eof {
			// drain video waiting for DTS
			if len(m.vq) == 0 {
				return nil, io.EOF
			}
			m.popVideo()
			continue
		}
		if err := m.readElement(); err != nil {
			m.eof = true
		}
	}
	pk := m.queue[0]
	m.queue = m.queue[1:]
	return pk, nil
}

func (m *mkvFile) readElement() error {
	id, size, err := m.element()
	if err != nil {
		return err
	}
	switch id {
	case 0x1F43B675, 0xA0: // Cluster, BlockGroup: descend
		return nil
	case 0xE7:
		b, err := m.bytes(size)
		if err != nil {
			return err
		}
		m.cluster = int64(ebmlUint(b))
	case 0xA3, 0xA1:
		b, err := m.bytes(size)
		if err != nil {
			return err
		}
		m.block(b, id == 0xA3)
	default:
		if size == math.MaxUint64 {
			return errors.New("unknown size")
		}
		if _, err := m.r.Discard(int(size)); err != nil {
			return err
		}
	}
	return nil
}

func (m *mkvFile) block(b []byte, simple bool) {
	if len(b) < 4 {
		return
	}
	l := 1
	for mask := byte(0x80); l <= 8 && b[0]&mask == 0; mask >>= 1 {
		l++
	}
	if l > 4 || len(b) < l+3 {
		return
	}
	num := uint64(b[0] & byte(0xFF>>l))
	for i := 1; i < l; i++ {
		num = num<<8 | uint64(b[i])
	}
	t := m.tracks_[num]
	if t == nil {
		return
	}
	rel := int64(int16(binary.BigEndian.Uint16(b[l:])))
	flags := b[l+2]
	body := b[l+3:]
	key := t.tr.kind != "vide" || flags&0x80 != 0
	pts := (m.cluster + rel) * m.scale * 9 / 100000
	frames := [][]byte{body}
	if lace := flags >> 1 & 3; lace != 0 && len(body) > 0 {
		frames = mkvLaces(body, lace)
	}
	var done int64 // samples of the laced audio frames before this one
	for i, f := range frames {
		if len(t.strip) > 0 {
			f = append(append([]byte{}, t.strip...), f...)
		}
		k := key
		if t.tr.kind == "vide" && len(t.strip) == 0 {
			k = lpKey(t.tr, f)
		}
		fpts := pts
		if t.tr.kind == "soun" && len(frames) > 1 {
			// laced audio: the block time is the first frame's, each next one is a frame duration later (strict
			// players stutter on frames sharing one PTS)
			if n, rate := audioFrameSamples(t.tr, f); n > 0 && rate > 0 {
				fpts = pts + done*90000/int64(rate)
				done += int64(n)
			} else if t.durNS > 0 {
				fpts = pts + int64(i)*t.durNS*9/100000
			}
		}
		pk := &avPacket{tr: t.tr, pts: fpts, dts: fpts, data: f, key: k}
		if t.tr.kind == "vide" {
			m.vq = append(m.vq, pk)
			heap.Push(&m.vheap, pts)
			if len(m.vq) > 12 {
				m.popVideo()
			}
		} else {
			m.queue = append(m.queue, pk)
		}
	}
}

// audioFrameSamples: samples and rate of one audio frame (0, 0: unknown)
func audioFrameSamples(tr *mp4Track, f []byte) (int, int) {
	switch tr.codec {
	case "aac":
		if len(tr.asc) >= 2 {
			if fi := int(tr.asc[0]&7)<<1 | int(tr.asc[1]>>7); fi < len(aacRates) {
				return 1024, aacRates[fi]
			} else if fi == 15 && len(tr.asc) >= 5 {
				return 1024, int(tr.asc[1]&0x7F)<<17 | int(tr.asc[2])<<9 | int(tr.asc[3])<<1 | int(tr.asc[4]>>7)
			}
		}
	case "mp3":
		if _, n, rate := mpaFrame(f); n > 0 {
			return n, rate
		}
	case "ac3", "eac3":
		if len(f) < 6 || f[0] != 0x0B || f[1] != 0x77 {
			return 0, 0
		}
		rates := [3]int{48000, 44100, 32000}
		if fs := f[4] >> 6; tr.codec == "ac3" || f[5]>>3 <= 10 { // AC-3 (bsid <= 10): 6 blocks of 256
			if fs < 3 {
				return 1536, rates[fs]
			}
		} else if fs == 3 { // E-AC-3 half rates: 6 blocks
			return 1536, [3]int{24000, 22050, 16000}[min(f[4]>>4&3, 2)]
		} else {
			return 256 * [4]int{1, 2, 3, 6}[f[4]>>4&3], rates[fs]
		}
	}
	return 0, 0
}

// DTS of the oldest waiting video frame = smallest waiting PTS minus a small fixed delay (B-frames)
func (m *mkvFile) popVideo() {
	pk := m.vq[0]
	m.vq = m.vq[1:]
	pk.dts = heap.Pop(&m.vheap).(int64) - m.vdelay
	m.queue = append(m.queue, pk)
}

func mkvLaces(b []byte, lace byte) [][]byte {
	n := int(b[0]) + 1
	b = b[1:]
	sizes := make([]int, n)
	switch lace {
	case 1: // Xiph
		for i := 0; i < n-1; i++ {
			for len(b) > 0 {
				v := int(b[0])
				b = b[1:]
				sizes[i] += v
				if v != 255 {
					break
				}
			}
		}
	case 3: // EBML
		vint := func(signed bool) (int64, bool) {
			if len(b) == 0 {
				return 0, false
			}
			l := 1
			for mask := byte(0x80); l <= 8 && b[0]&mask == 0; mask >>= 1 {
				l++
			}
			if l > 8 || len(b) < l {
				return 0, false
			}
			v := int64(b[0] & byte(0xFF>>l))
			for i := 1; i < l; i++ {
				v = v<<8 | int64(b[i])
			}
			b = b[l:]
			if signed {
				v -= int64(1)<<(7*l-1) - 1
			}
			return v, true
		}
		v, ok := vint(false)
		if !ok {
			return nil
		}
		sizes[0] = int(v)
		for i := 1; i < n-1; i++ {
			d, ok := vint(true)
			if !ok {
				return nil
			}
			sizes[i] = sizes[i-1] + int(d)
		}
	case 2: // fixed
		for i := range sizes {
			sizes[i] = len(b) / n
		}
	}
	if lace != 2 {
		used := 0
		for i := 0; i < n-1; i++ {
			used += sizes[i]
		}
		sizes[n-1] = len(b) - used
	}
	var out [][]byte
	for _, s := range sizes {
		if s < 0 || s > len(b) {
			return out
		}
		out = append(out, b[:s])
		b = b[s:]
	}
	return out
}

// lpKey: does a length-prefixed access unit hold an IDR / IRAP picture?
func lpKey(tr *mp4Track, b []byte) bool {
	nl := tr.nalLen
	if nl == 0 {
		nl = 4
	}
	for i := 0; i+nl < len(b); {
		n := 0
		for k := 0; k < nl; k++ {
			n = n<<8 | int(b[i+k])
		}
		i += nl
		if n <= 0 || i+n > len(b) {
			return false
		}
		t := b[i]
		if tr.codec == "avc" && t&0x1f == 5 {
			return true
		}
		if ht := (t >> 1) & 0x3f; tr.codec == "hevc" && ht >= 16 && ht <= 21 {
			return true
		}
		i += n
	}
	return false
}
