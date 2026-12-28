package main

import (
	"log"
	"math"
	"os"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

// connection registry, reported to the panel (which enforces max connections in Valkey)
type conn struct {
	id      string
	line    int64
	refs    int
	last    time.Time
	grace   time.Duration
	kill    chan struct{}
	killed  bool
	kicked  bool
	moved   bool // served by the other engine since a handover: neither alive nor closed here
	leaving bool // closed for another device of its line: its card first, then closed (replaceConns), not counted
	left    bool // its player left (short grace): the panel was told, coming back it is counted again
	started time.Time
	rs      bool                    // restreamer line
	card    atomic.Pointer[cardJob] // announcement card waiting for this viewer (card.go)
	q       atomic.Int32            // connection quality 1-100 (0 = not measured yet), quality.go
}

var (
	connMu      sync.Mutex
	conns       = map[string]*conn{}
	extraClosed []hbItem // closed viewers of the draining engine, reported here (connMu)
)

func acquire(res *AuthResult, grace time.Duration) *conn {
	connMu.Lock()
	defer connMu.Unlock()
	c, ok := conns[res.ConnID]
	if !ok || c.killed {
		c = &conn{id: res.ConnID, line: res.LineID, kill: make(chan struct{}), grace: grace, started: time.Now()}
		conns[res.ConnID] = c
	}
	c.rs = res.Restreamer
	if grace > c.grace {
		c.grace = grace
	}
	c.refs++
	c.last = time.Now()
	c.left = false
	return c
}

func (c *conn) release() {
	connMu.Lock()
	c.refs--
	c.last = time.Now()
	idle := c.refs <= 0 && c.grace <= promptCloseMax
	connMu.Unlock()
	if idle {
		time.AfterFunc(leftAfter, func() { tellLeft(c) })
	}
}

// promptCloseMax: a viewer whose grace is that short (live MPEG-TS) and whose player left is told to the panel at once
const promptCloseMax = 5 * time.Second

// leftAfter: a player reconnecting right away (seek, retry) is not reported as left
var leftAfter = time.Second

// tellLeft: on a full line, a device changing channel frees its old place before the panel would close another
// device. Coming back within its grace it is counted again (announced like a new one).
func tellLeft(c *conn) {
	if draining.Load() || !wsUp.Load() {
		return
	}
	connMu.Lock()
	if conns[c.id] != c || c.refs > 0 || c.moved || c.killed || c.left {
		connMu.Unlock()
		return
	}
	c.left = true
	delete(localOpen, c.id)
	connMu.Unlock()
	authForget([]string{c.id})
	wsSend(map[string]any{"t": "left", "c": c.id, "l": c.line})
}

func (c *conn) touch() {
	connMu.Lock()
	c.last = time.Now()
	connMu.Unlock()
}

func connKilled(id string) bool {
	connMu.Lock()
	defer connMu.Unlock()
	c, ok := conns[id]
	return ok && c.killed
}

func connCount() int {
	connMu.Lock()
	defer connMu.Unlock()
	return len(conns)
}

type hbItem struct {
	C string `json:"c"`
	L int64  `json:"l"`
	Q int32  `json:"q,omitempty"` // connection quality (Live Connections), when measured
}

func heartbeatLoop() {
	pendingClosed := []hbItem{}
	for {
		// Settings > Load balancing > heartbeat interval (XC VM: telemetry interval)
		time.Sleep(hbEvery())
		now := time.Now()
		alive := []hbItem{}
		kick := time.Duration(cfg().AutoKickHours) * time.Hour
		connMu.Lock()
		pendingClosed = append(pendingClosed, extraClosed...)
		extraClosed = nil
		for id, c := range conns {
			if c.moved {
				if c.refs <= 0 && now.Sub(c.last) > c.grace {
					delete(conns, id)
					delete(localOpen, id)
				}
				continue
			}
			if kick > 0 && !c.killed && !(c.rs && cfg().RsNoKick) && now.Sub(c.started) > kick {
				c.killed, c.kicked = true, true
				close(c.kill)
			}
			if c.refs <= 0 && (c.killed || now.Sub(c.last) > c.grace) {
				delete(conns, id)
				delete(localOpen, id)
				if !c.killed || c.kicked {
					pendingClosed = append(pendingClosed, hbItem{C: id, L: c.line})
				}
				continue
			}
			alive = append(alive, hbItem{C: id, L: c.line, Q: c.q.Load()})
		}
		for id, t := range killedRecent {
			if now.After(t) {
				delete(killedRecent, id)
			}
		}
		connMu.Unlock()
		// replaced engine: keeps its viewers alive, closed ones go through the new engine, no server report
		if draining.Load() {
			sendClosed(pendingClosed)
			pendingClosed = []hbItem{}
			if !wsSend(map[string]any{"t": "hb", "alive": alive, "closed": []hbItem{}}) {
				var resp struct {
					Kill []string `json:"kill"`
				}
				if panelPost("/internal/heartbeat", map[string]any{"alive": alive, "closed": []hbItem{}}, &resp) == nil && len(resp.Kill) > 0 {
					closeConns(resp.Kill)
				}
			}
			continue
		}
		if !isReady() {
			continue
		}
		// over the panel link when it is up (kills come back on it), else the HTTP call
		if wsSend(map[string]any{"t": "hb", "alive": alive, "closed": pendingClosed, "node_stats": nodeStats()}) {
			pendingClosed = []hbItem{}
			continue
		}
		var resp struct {
			Kill []string `json:"kill"`
		}
		if err := panelPost("/internal/heartbeat", map[string]any{"alive": alive, "closed": pendingClosed, "node_stats": nodeStats()}, &resp); err != nil {
			log.Printf("heartbeat: %v", err)
			continue
		}
		pendingClosed = []hbItem{}
		if len(resp.Kill) > 0 {
			closeConns(resp.Kill)
		}
	}
}

// closeConns ends these viewers now (killed by the admin or replaced by the line's newer connection)
func closeConns(ids []string) {
	closeConnsLocal(ids)
	if len(ids) == 0 {
		return
	}
	// the same viewer may be served by the other engine during a handover
	if peerAlive.Load() {
		go peerCall(peerPath, "POST", "/peer/kill", ids, nil, 3*time.Second)
	}
	if p := childSock.Load(); p != nil && draining.Load() {
		go peerCall(*p, "POST", "/peer/kill", ids, nil, 3*time.Second)
	}
}

func closeConnsLocal(ids []string) {
	connMu.Lock()
	for _, id := range ids {
		c, ok := conns[id]
		if ok && c.leaving {
			continue // closes after its card (replaceConns)
		}
		if ok && !c.killed {
			c.killed = true
			close(c.kill)
		}
		delete(localOpen, id)
	}
	connMu.Unlock()
	authForget(ids)
	hlsDropKilled()
}

// engineVersion: the engine's own version, raised only when the engine code changes (an update that does not change
// the engine leaves it running, channels stay on their sources). engineBuild: hash of the engine sources, set by the
// release build (-ldflags "-X main.engineBuild=..."): the panel compares it to know whether an engine must be replaced.
var engineVersion = "1.6.38"
var engineBuild = "dev"

var cpuPrev [2]uint64

// nodeStats: load and per-stream state reported to the panel with each heartbeat
func nodeStats() map[string]any {
	st := map[string]any{"out_mbps": outMbps.Load(), "clients": clientCount(), "cores": runtime.NumCPU(), "version": engineVersion, "build": engineBuild, "ports": portStats()}
	if g := gpuState.Load(); g != nil {
		st["gpu"] = g
	}
	if isLB {
		st["copy"] = copyStats()
		if s := sslGet(); s.Domain != "" {
			st["ssl"] = s
		}
	}
	if b, err := os.ReadFile("/proc/stat"); err == nil {
		f := strings.Fields(strings.SplitN(string(b), "\n", 2)[0])
		var total, idle uint64
		for i, v := range f[1:] {
			n, _ := strconv.ParseUint(v, 10, 64)
			total += n
			if i == 3 || i == 4 {
				idle += n
			}
		}
		if cpuPrev[0] > 0 && total > cpuPrev[0] {
			st["cpu"] = math.Round(1000*(1-float64(idle-cpuPrev[1])/float64(total-cpuPrev[0]))) / 10
		}
		cpuPrev = [2]uint64{total, idle}
	}
	if b, err := os.ReadFile("/proc/meminfo"); err == nil {
		m := map[string]uint64{}
		for _, l := range strings.Split(string(b), "\n") {
			if k, v, ok := strings.Cut(l, ":"); ok {
				n, _ := strconv.ParseUint(strings.Fields(v + " 0")[0], 10, 64)
				m[k] = n * 1024
			}
		}
		st["mem_total"], st["mem_used"] = m["MemTotal"], m["MemTotal"]-m["MemAvailable"]
		st["engine_mem"] = memStats()
	}
	sysExtra(st)
	streams := map[string]any{}
	online := 0
	hc := hlsCounts()
	hubsMu.RLock()
	for id, h := range hubs {
		hs := h.stats(hc[id])
		if hs["status"] == "online" {
			online++
		}
		streams[strconv.FormatInt(id, 10)] = hs
	}
	hubsMu.RUnlock()
	mergePeerStats(st, streams)
	st["streams"] = streams
	st["streams_running"], st["streams_online"] = len(streams), online
	st["archive"] = archiveStats()
	return st
}

func clientCount() int64 {
	if isProxy {
		return proxyActive.Load()
	}
	return int64(connCount())
}
