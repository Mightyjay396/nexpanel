package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"image"
	"io"
	"net/http"
	"os"
	"os/exec"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

// Transcode in Go (beta), with or without a logo on the picture (logoworker.go does the picture work): one child
// process per channel, shared by all its viewers; the channel's own size / quality / frame rate apply.
// CPU guards: the child runs on at most logo_max_cores cores (0 = automatic: what the picture needs, at most half of the
// server's cores) at a low priority (nice 10); a picture above logo_max_height
// is made smaller to it; when the child falls behind the live picture or the server CPU passes logo_cpu_stop_pct the logo is
// dropped and the channel plays as it comes (never stopped), then tried again later. A relayed copy (server tree,
// update handover) already carries the parent's logo and passes as it is.

type overlayCfg struct {
	URL     string `json:"url"` // logo, none = the picture is only encoded again
	Pos     string `json:"pos"`
	Size    int    `json:"size"`
	Opacity int    `json:"opacity"`
	On      bool   `json:"on"`       // transcode (beta), with or without a logo
	Res     string `json:"res"`      // auto (Settings) | source | 1080 | 720 | 576 | 480 | 360
	Quality string `json:"quality"`  // eco | normal | high
	FPS     int    `json:"fps"`      // most pictures per second, 0 = as the source
	HW      string `json:"hw"`       // auto (GPU when this server has a tested one) | cpu
	LogoID  int64  `json:"logo_id"`  // logo from the panel's library (logo_sha), else URL
	LogoSHA string `json:"logo_sha"` // its SHA-256
}

func (c overlayCfg) active() bool { return c.On || c.URL != "" || c.LogoSHA != "" }

// maxH: the height a taller picture is made smaller to, 0 = never
func (c overlayCfg) maxH() int {
	switch c.Res {
	case "source":
		return 0
	case "", "auto":
		return cfg().logoMaxH()
	}
	if n, _ := strconv.Atoi(c.Res); n >= 144 {
		return n
	}
	return cfg().logoMaxH()
}

// UnmarshalJSON: anything but the expected object means no logo (never a channel config refused for it)
func (o *overlayCfg) UnmarshalJSON(b []byte) error {
	type plain overlayCfg
	var p plain
	if json.Unmarshal(b, &p) != nil {
		p = plain{}
	}
	*o = overlayCfg(p)
	return nil
}

const (
	logoRetry     = 5 * time.Minute
	logoMaxFails  = 3               // falling behind this many times in a row: off until the settings change
	logoLagStop   = 3 * time.Second // the logo picture this far behind the source
	logoQueue     = 512             // TS chunks waiting for the child (about 8 s of a 2 Mbps channel)
	logoImgLimit  = 4 << 20
	logoImgPixels = 4096 * 4096
)

type logoPipe struct {
	h      *Hub
	cfg    overlayCfg
	cancel context.CancelFunc
	done   chan struct{}

	mu    sync.Mutex
	on    bool // the child gets the TS
	warm  bool // started, no picture back yet: the source still goes to the viewers
	in    chan []byte
	ovfl  bool
	state string
	msg   string
	since time.Time
	stat  map[string]any
	pid   int
	cpu   float64 // cores used by the child
	noGPU bool    // the GPU worker failed here: CPU from now on
}

var (
	logoImgMu  sync.Mutex
	logoImgs   = map[string][]byte{}
	hostCPU    atomic.Int64 // server CPU use, % x10
	hostCPUOne sync.Once
)

func (s Settings) logoCores() int {
	if s.LogoMaxCores > 0 {
		return s.LogoMaxCores
	}
	return logoAutoCores()
}

// logoAutoCores: Automatic, half of the server's cores (at least 2): the worker only keeps busy the ones its picture
// needs (an old 2.6 GHz Xeon: about 16 for a 1080p 50 fps channel made 720p, 8 at 25-30 fps), at a low priority
func logoAutoCores() int { return max(2, runtime.NumCPU()/2) }

// logoCoresNote: why a channel falls behind, with what can help
func logoCoresNote() string {
	if n := cfg().LogoMaxCores; n > 0 {
		return fmt.Sprintf("limited to %d cores in Settings > Transcode: raise it, or lower the resolution or the frame rate", n)
	}
	return fmt.Sprintf("it may use up to %d cores here (half of the server): lower the resolution or the frame rate", logoAutoCores())
}

func (s Settings) logoMaxH() int {
	if s.LogoMaxHeight > 0 {
		return s.LogoMaxHeight
	}
	return 576
}

func (s Settings) logoCPUStop() float64 {
	if s.LogoCPUStop > 0 {
		return float64(s.LogoCPUStop)
	}
	return 85
}

// setOverlay starts, changes or stops the logo of a channel (config from the panel)
func (h *Hub) setOverlay(c overlayCfg) {
	c.URL = strings.TrimSpace(c.URL)
	old := h.logo.Load()
	if old != nil && old.cfg == c {
		return
	}
	if !c.active() {
		if old != nil && h.logo.CompareAndSwap(old, nil) {
			old.close()
		}
		return
	}
	p := &logoPipe{h: h, cfg: c, state: "starting", since: time.Now()}
	ctx, cancel := context.WithCancel(context.Background())
	p.cancel, p.done = cancel, make(chan struct{})
	if !h.logo.CompareAndSwap(old, p) {
		cancel()
		return
	}
	if old != nil {
		old.close()
	}
	hostCPUOne.Do(func() { go hostCPULoop() })
	go p.run(ctx)
}

func (p *logoPipe) close() {
	p.mu.Lock()
	p.on, p.warm = false, false
	p.mu.Unlock()
	p.cancel()
	<-p.done
}

// take: the TS goes to the child (true) or straight to the viewers (false)
func (p *logoPipe) take(b []byte) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	if !p.on {
		return false
	}
	select {
	case p.in <- append([]byte(nil), b...):
	default:
		// the child cannot keep up: the viewers get the source from now on
		p.on, p.warm, p.ovfl = false, false, true
		return false
	}
	return !p.warm
}

// out: TS from the child, for the viewers (dropped once the logo is off or the channel is relayed)
func (p *logoPipe) out(b []byte) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if !p.on || p.h.rawIn.Load() {
		return
	}
	if p.warm {
		p.warm = false
		p.state, p.msg, p.since = "on", "", time.Now()
	}
	p.h.feedOut(b)
}

func (p *logoPipe) set(state, msg string) {
	p.mu.Lock()
	p.state, p.msg, p.since = state, msg, time.Now()
	p.mu.Unlock()
}

func (p *logoPipe) info() map[string]any {
	p.mu.Lock()
	defer p.mu.Unlock()
	m := map[string]any{"state": p.state, "since": p.since.Unix(), "cores": float64(int(p.cpu*100)) / 100}
	if p.msg != "" {
		m["message"] = p.msg
	}
	for k, v := range p.stat {
		m[k] = v
	}
	return m
}

func (p *logoPipe) run(ctx context.Context) {
	defer close(p.done)
	fails := 0
	for ctx.Err() == nil {
		var img []byte
		if p.cfg.LogoSHA != "" || p.cfg.URL != "" {
			var err error
			if p.cfg.LogoSHA != "" {
				img, err = logoLib(ctx, p.cfg.LogoSHA)
			} else {
				img, err = logoImage(ctx, p.cfg.URL)
			}
			if err != nil {
				p.set("error", err.Error())
				streamEvent(p.h.id, "warning", "transcode: "+err.Error())
				sleepCtx(ctx, time.Minute)
				continue
			}
		}
		if c := float64(hostCPU.Load()) / 10; c >= cfg().logoCPUStop() {
			p.set("paused", fmt.Sprintf("server CPU %.0f%%", c))
			sleepCtx(ctx, time.Minute)
			continue
		}
		t0 := time.Now()
		why, permanent, gpu := p.child(ctx, img)
		if ctx.Err() != nil {
			return
		}
		if gpu && !permanent && time.Since(t0) < 30*time.Minute {
			// the GPU worker failed: this channel goes on with the CPU one
			p.mu.Lock()
			p.noGPU = true
			p.mu.Unlock()
			streamEvent(p.h.id, "warning", "transcode: GPU worker stopped ("+why+"), the CPU takes over")
			continue
		}
		if time.Since(t0) > 30*time.Minute {
			fails = 0
		}
		if !permanent {
			fails++
			permanent = fails >= logoMaxFails
		}
		if permanent {
			p.set("off", why)
			streamEvent(p.h.id, "warning", "transcode off: "+why)
			<-ctx.Done()
			return
		}
		p.set("paused", why+fmt.Sprintf(" (trying again in %d min)", int(logoRetry.Minutes())))
		streamEvent(p.h.id, "warning", "transcode paused: "+why)
		sleepCtx(ctx, logoRetry)
	}
}

// child runs one worker until it ends: why it stopped, whether trying again can help, whether it was the GPU worker
func (p *logoPipe) child(ctx context.Context, img []byte) (string, bool, bool) {
	self, err := os.Executable()
	if err != nil {
		return "engine path unknown", true, false
	}
	hwEnc, hwDec := gpuFor(p.cfg.HW)
	p.mu.Lock()
	if p.noGPU {
		hwEnc, hwDec = false, false
	}
	p.mu.Unlock()
	gpu := hwEnc || hwDec
	if gpu {
		self = gpuBin()
	}
	cctx, stop := context.WithCancel(ctx)
	defer stop()
	args := []string{self, logoWorkerArg}
	if n, err := exec.LookPath("nice"); err == nil {
		args = append([]string{n, "-n", "10"}, args...)
	}
	cmd := exec.CommandContext(cctx, args[0], args[1:]...)
	cmd.Env = append(os.Environ(), "GOMAXPROCS="+strconv.Itoa(cfg().logoCores()))
	cmd.SysProcAttr = &syscall.SysProcAttr{Pdeathsig: syscall.SIGKILL}
	stdin, _ := cmd.StdinPipe()
	stdout, _ := cmd.StdoutPipe()
	stderr, _ := cmd.StderrPipe()
	if err := cmd.Start(); err != nil {
		return "cannot start: " + err.Error(), !gpu, gpu
	}
	job, _ := json.Marshal(logoJob{Img: img, Pos: p.cfg.Pos, Size: p.cfg.Size, Opacity: p.cfg.Opacity, MaxH: p.cfg.maxH(),
		Quality: p.cfg.Quality, FPS: p.cfg.FPS, HWEnc: hwEnc, HWDec: hwDec})
	hdr := binary.BigEndian.AppendUint32(nil, uint32(len(job)))
	in := make(chan []byte, logoQueue)
	p.mu.Lock()
	p.in, p.on, p.warm, p.ovfl, p.pid, p.stat = in, true, true, false, cmd.Process.Pid, nil
	p.state, p.msg, p.since = "starting", "", time.Now()
	p.mu.Unlock()
	defer func() {
		p.mu.Lock()
		p.on, p.warm, p.pid = false, false, 0
		p.mu.Unlock()
	}()

	var wg sync.WaitGroup
	wg.Add(3)
	go func() { // to the child
		defer wg.Done()
		defer stdin.Close()
		if _, err := stdin.Write(append(hdr, job...)); err != nil {
			return
		}
		for {
			select {
			case b := <-in:
				if _, err := stdin.Write(b); err != nil {
					stop()
					return
				}
			case <-cctx.Done():
				return
			}
		}
	}()
	go func() { // back from the child, whole packets
		defer wg.Done()
		buf := make([]byte, 188*512)
		var pend []byte
		for {
			n, err := stdout.Read(buf)
			if n > 0 {
				pend = append(pend, buf[:n]...)
				if full := len(pend) / 188 * 188; full > 0 {
					p.out(pend[:full])
					pend = append(pend[:0], pend[full:]...)
				}
			}
			if err != nil {
				stop()
				return
			}
		}
	}()
	var fatal string
	var permanent bool
	var lagging atomic.Int32
	go func() { // status lines
		defer wg.Done()
		sc := bufio.NewScanner(stderr)
		sc.Buffer(make([]byte, 64<<10), 64<<10)
		for sc.Scan() {
			var m map[string]any
			if json.Unmarshal(sc.Bytes(), &m) != nil {
				continue
			}
			if f, ok := m["fatal"].(string); ok {
				fatal, permanent = f, m["permanent"] == true
				continue
			}
			if l, _ := m["lag_ms"].(float64); time.Duration(l)*time.Millisecond > logoLagStop {
				lagging.Add(1)
			} else {
				lagging.Store(0)
			}
			p.mu.Lock()
			p.stat = map[string]any{"fps": float64(int(asF(m["fps"])*10)) / 10, "width": m["w"], "height": m["h"],
				"lag_ms": m["lag_ms"], "kbps": int(asF(m["kbps"])), "enc": m["enc"], "dec": m["dec"]}
			p.mu.Unlock()
		}
	}()

	why := ""
	t := time.NewTicker(2 * time.Second)
	defer t.Stop()
	var lastCPU float64
	lastAt := time.Now()
watch:
	for {
		select {
		case <-cctx.Done():
			break watch
		case <-t.C:
			if c, ok := procCPU(cmd.Process.Pid); ok {
				now := time.Now()
				if lastCPU > 0 {
					p.mu.Lock()
					p.cpu = (c - lastCPU) / now.Sub(lastAt).Seconds()
					p.mu.Unlock()
				}
				lastCPU, lastAt = c, now
			}
			p.mu.Lock()
			ovfl := p.ovfl
			p.mu.Unlock()
			switch {
			case ovfl:
				why = "the server cannot encode this channel fast enough (" + logoCoresNote() + ")"
			case lagging.Load() >= 2:
				why = "the transcoded picture fell behind the live picture (" + logoCoresNote() + ")"
			case float64(hostCPU.Load())/10 >= cfg().logoCPUStop():
				why = fmt.Sprintf("server CPU above %.0f%%", cfg().logoCPUStop())
			}
			if why != "" {
				break watch
			}
		}
	}
	p.mu.Lock()
	p.on, p.warm = false, false
	p.mu.Unlock()
	stop()
	cmd.Wait()
	wg.Wait()
	switch {
	case ctx.Err() != nil:
		return "", false, gpu
	case fatal != "":
		return fatal, permanent, gpu
	case why != "":
		return why, false, gpu
	}
	return "the logo worker stopped", false, gpu
}

func asF(v any) float64 {
	f, _ := v.(float64)
	return f
}

// logoLib: a logo of the panel's library, by its SHA-256 (from the main server, checked)
func logoLib(ctx context.Context, sha string) ([]byte, error) {
	if len(sha) != 64 || strings.Trim(sha, "0123456789abcdef") != "" {
		return nil, errors.New("bad logo reference")
	}
	b, err := fetchLogo(ctx, "lib:"+sha, panelLinkAddr()+"/api/logo_lib/"+sha, panelHTTP(panelClient))
	if err == nil && fmt.Sprintf("%x", sha256.Sum256(b)) != sha {
		logoImgMu.Lock()
		delete(logoImgs, "lib:"+sha)
		logoImgMu.Unlock()
		return nil, errors.New("the logo from the panel's library arrived damaged")
	}
	return b, err
}

// logoImage: the logo file (kept in memory per address), checked before it reaches a child
func logoImage(ctx context.Context, url string) ([]byte, error) {
	if !strings.HasPrefix(url, "http://") && !strings.HasPrefix(url, "https://") {
		return nil, errors.New("the logo address must start with http:// or https://")
	}
	return fetchLogo(ctx, url, url, client(""))
}

func fetchLogo(ctx context.Context, key, url string, c *http.Client) ([]byte, error) {
	logoImgMu.Lock()
	b, ok := logoImgs[key]
	logoImgMu.Unlock()
	if ok {
		return b, nil
	}
	rctx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(rctx, "GET", url, nil)
	if err != nil {
		return nil, errors.New("bad logo address")
	}
	req.Header.Set("User-Agent", "NexPanel")
	resp, err := c.Do(req)
	if err != nil {
		return nil, fmt.Errorf("logo unreachable (%s)", shortErr(err))
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return nil, fmt.Errorf("logo unreachable (HTTP %d)", resp.StatusCode)
	}
	b, err = io.ReadAll(io.LimitReader(resp.Body, logoImgLimit+1))
	if err != nil || len(b) > logoImgLimit {
		return nil, errors.New("logo file too big (4 MB max)")
	}
	ic, _, err := image.DecodeConfig(bytes.NewReader(b))
	if err != nil || ic.Width*ic.Height > logoImgPixels || ic.Width == 0 || ic.Height == 0 {
		return nil, errors.New("the logo must be a PNG, JPEG or GIF image")
	}
	logoImgMu.Lock()
	if len(logoImgs) > 64 {
		clear(logoImgs)
	}
	logoImgs[key] = b
	logoImgMu.Unlock()
	return b, nil
}

// procCPU: CPU seconds used by a process (user + system)
func procCPU(pid int) (float64, bool) {
	b, err := os.ReadFile(fmt.Sprintf("/proc/%d/stat", pid))
	if err != nil {
		return 0, false
	}
	i := bytes.LastIndexByte(b, ')')
	if i < 0 {
		return 0, false
	}
	f := strings.Fields(string(b[i+1:]))
	if len(f) < 13 {
		return 0, false
	}
	u, _ := strconv.ParseFloat(f[11], 64)
	s, _ := strconv.ParseFloat(f[12], 64)
	return (u + s) / 100, true
}

// hostCPULoop: the whole server's CPU use every 2 s (/proc/stat)
func hostCPULoop() {
	read := func() (idle, total uint64) {
		b, err := os.ReadFile("/proc/stat")
		if err != nil {
			return
		}
		line, _, _ := bytes.Cut(b, []byte("\n"))
		for i, f := range strings.Fields(string(line))[1:] {
			v, _ := strconv.ParseUint(f, 10, 64)
			total += v
			if i == 3 || i == 4 {
				idle += v
			}
		}
		return
	}
	i0, t0 := read()
	for range time.Tick(2 * time.Second) {
		i1, t1 := read()
		if t1 > t0 {
			hostCPU.Store(int64(1000 - (i1-i0)*1000/(t1-t0)))
		}
		i0, t0 = i1, t1
	}
}
