package main

// Panel link: one WebSocket to the panel (instant kills, bans, settings; heartbeats and locally admitted viewers;
// on a load balancer, the local copy: snapshot then deltas). Falls back to the HTTP calls while it is down.

import (
	"context"
	"encoding/json"
	"errors"
	"log"
	"maps"
	"net/http"
	"runtime/debug"
	"slices"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/coder/websocket"
)

var (
	wsUp         atomic.Bool
	wsOut        = make(chan []byte, 4096)
	localOpen    = map[string]map[string]any{} // viewers admitted here, announced to the panel (connMu)
	killedRecent = map[string]time.Time{}      // closed by the admin: not re-admitted locally for a while (connMu)
)

// last answer of the main server (link message or HTTP call)
var panelSeen atomic.Int64

func init() { panelSeen.Store(time.Now().Unix()) }

// how long the main server has not answered: 0 while it answers, counted after 30 s of silence
func mainLost() time.Duration {
	if wsUp.Load() {
		return 0
	}
	if d := time.Since(time.Unix(panelSeen.Load(), 0)); d >= 30*time.Second {
		return d
	}
	return 0
}

// Settings > Load balancing, like XC VM: a load balancer that cannot reach the main server decides new viewers
// on its local copy (local), lets them in without the connection limit (allow) or refuses them (deny); past the
// tolerance (hours, 0 = none) new viewers are refused. Viewers already watching here keep playing.
func offlineRefused(s Settings, cid string) bool {
	lost := mainLost()
	if lost == 0 || !(s.OfflineAdmission == "deny" || (s.PartitionHours > 0 && lost > time.Duration(s.PartitionHours)*time.Hour)) {
		return false
	}
	connMu.Lock()
	_, here := localOpen[cid]
	connMu.Unlock()
	return !here
}

func hbEvery() time.Duration {
	if s := cfg().HeartbeatS; s >= 1 && s <= 10 {
		return time.Duration(s) * time.Second
	}
	return 10 * time.Second
}

func wsSend(v any) bool {
	if !wsUp.Load() {
		return false
	}
	b, _ := json.Marshal(v)
	select {
	case wsOut <- b:
		return true
	default:
		return false
	}
}

func syncLoop() {
	for delay := time.Second; ; {
		u := strings.Replace(panelLinkAddr(), "http", "ws", 1) + "/internal/ws"
		start := time.Now()
		err := syncSession(u)
		wsUp.Store(false)
		log.Printf("panel link down: %v", err)
		if time.Since(start) > time.Minute {
			delay = time.Second
		}
		time.Sleep(delay)
		delay = min(delay*2, 10*time.Second)
	}
}

func syncSession(u string) error {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	c, _, err := websocket.Dial(ctx, u, &websocket.DialOptions{HTTPClient: panelHTTP(http.DefaultClient), HTTPHeader: http.Header{"X-Np-Key": {curKey()}},
		CompressionMode: websocket.CompressionContextTakeover})
	if err != nil {
		return err
	}
	defer c.CloseNow()
	c.SetReadLimit(64 << 20)
	staging = nil
	var since int64
	repMu.RLock()
	if rep != nil {
		since = rep.Seq
	}
	repMu.RUnlock()
	hello, _ := json.Marshal(map[string]any{"t": "hello", "node": nodeID, "replica": isLB, "since": since})
	if err := c.Write(ctx, websocket.MessageText, hello); err != nil {
		return err
	}
	wsUp.Store(true)
	panelSeen.Store(time.Now().Unix())
	log.Printf("panel link up (local copy: %v, since %d)", isLB, since)
	resendOpens()
	go func() {
		t := time.NewTicker(25 * time.Second)
		defer t.Stop()
		for {
			select {
			case b := <-wsOut:
				if c.Write(ctx, websocket.MessageText, b) != nil {
					cancel()
					return
				}
			case <-t.C:
				// the encrypted link was just set up (install / update): the panel link moves to it
				if !strings.HasPrefix(u, "wss:") && lbLink() {
					log.Printf("encrypted link ready: reconnecting the panel link through it")
					cancel()
					return
				}
				pc, pcancel := context.WithTimeout(ctx, 15*time.Second)
				err := c.Ping(pc)
				pcancel()
				if err != nil {
					cancel()
					return
				}
				panelSeen.Store(time.Now().Unix())
			case <-ctx.Done():
				return
			}
		}
	}()
	for {
		_, data, err := c.Read(ctx)
		if err != nil {
			return err
		}
		panelSeen.Store(time.Now().Unix())
		handleMsg(data)
	}
}

// after a reconnect the panel learns again the viewers admitted here (it may have lost them while unreachable)
func resendOpens() {
	connMu.Lock()
	var l []map[string]any
	for id, o := range localOpen {
		if c, ok := conns[id]; !ok || !c.killed {
			l = append(l, o)
		}
	}
	connMu.Unlock()
	for _, o := range l {
		wsSend(o)
	}
}

func handleMsg(data []byte) {
	var m syncMsg
	if json.Unmarshal(data, &m) != nil {
		return
	}
	now := time.Now()
	switch m.T {
	case "settings":
		var s Settings
		if json.Unmarshal(m.V, &s) == nil {
			panelSettings(s)
		}
	case "lb_down":
		dropRedirects()
	case "blocks":
		setBlocks(m.V)
	case "proxies":
		setProxies(m.V)
	case "bans":
		var bl []struct {
			IP     string `json:"ip"`
			TTL    int64  `json:"ttl"`
			Reason string `json:"reason"`
		}
		json.Unmarshal(m.V, &bl)
		repMu.Lock()
		bans, banWhy = map[string]int64{}, map[string]string{}
		for _, b := range bl {
			bans[b.IP], banWhy[b.IP] = banUntil(now.Unix(), b.TTL, 1), b.Reason
		}
		repMu.Unlock()
	case "ban":
		// ttl -1: permanent; a temporary ban never shortens a permanent one
		repMu.Lock()
		if bans[m.IP] < permBan {
			bans[m.IP] = banUntil(now.Unix(), m.TTL, 60)
		}
		if m.Why != "" {
			banWhy[m.IP] = m.Why
		}
		repMu.Unlock()
	case "unban":
		repMu.Lock()
		delete(bans, m.IP)
		delete(fails, m.IP)
		delete(failIDs, m.IP)
		delete(banWhy, m.IP)
		repMu.Unlock()
		wafForget(m.IP)
	case "kill":
		var ids []string
		json.Unmarshal(m.IDs, &ids)
		if m.TTL > 0 {
			connMu.Lock()
			for _, id := range ids {
				killedRecent[id] = now.Add(time.Duration(m.TTL) * time.Second)
			}
			connMu.Unlock()
		}
		if m.Why == "replaced" {
			replaceConns(ids)
		} else {
			closeConns(ids)
		}
	case "snap":
		staging = newReplica()
		staging.Seq = m.Seq
	case "snap_end":
		if staging != nil {
			staging.reindex()
			repMu.Lock()
			old := rep
			rep, repDirty = staging, true
			repMu.Unlock()
			cfgCheckLater(copyChanged(old, staging))
			log.Printf("local copy received: %d lines, %d channels, %d movies, %d episodes (seq %d)", len(staging.Lines), len(staging.Streams), len(staging.Movies), len(staging.Episodes), staging.Seq)
			staging = nil
			copyState.Lock()
			copyState.ok, copyState.diff = true, ""
			copyState.Unlock()
			go debug.FreeOSMemory()
		}
	case "rows", "del", "reset":
		if staging != nil {
			applyMsg(staging, m, false)
			return
		}
		repMu.Lock()
		var revoke []int64
		live := rep != nil
		if live {
			revoke = applyMsg(rep, m, true)
			repDirty = true
		}
		repMu.Unlock()
		closeLines(revoke)
		if live && m.K == "streams" {
			cfgCheckLater(msgIDs(m))
		}
	case "check":
		checkCopy(m.D)
	case "seq":
		repMu.Lock()
		if rep != nil {
			rep.Seq, repDirty = m.Seq, true
		}
		repMu.Unlock()
	}
}

func applyMsg(r *replica, m syncMsg, live bool) []int64 {
	switch m.T {
	case "rows":
		return applyRows(r, m.K, m.Rows, live)
	case "del":
		var ids []int64
		json.Unmarshal(m.IDs, &ids)
		return applyDel(r, m.K, ids)
	case "reset":
		if m.K == "streams" {
			r.Streams = map[int64]*Content{}
		}
	}
	return nil
}

// stop the viewers of lines that are no longer valid (password changed, disabled, expired, deleted)
func closeLines(lines []int64) {
	if len(lines) == 0 {
		return
	}
	var ids []string
	connMu.Lock()
	for id, c := range conns {
		for _, l := range lines {
			if c.line == l {
				ids = append(ids, id)
			}
		}
	}
	connMu.Unlock()
	closeConns(ids)
}

// admitLocal: count the viewer here (newest wins, like XC_VM) and announce it; the panel settles the other servers
func admitLocal(l *rLine, cid, ip, ua, typ string, id int64, fmtx, name string, no2nd bool) *httpErr {
	connMu.Lock()
	if exp, ok := killedRecent[cid]; ok && time.Now().Before(exp) {
		connMu.Unlock()
		return deny(403, "connection closed by admin")
	}
	if _, ok := localOpen[cid]; ok {
		if c, ok2 := conns[cid]; !ok2 || !c.killed {
			connMu.Unlock()
			return nil
		}
	}
	var same []*conn
	var first *conn
	for _, c := range conns {
		if c.line != l.ID || c.killed || c.leaving || c.id == cid {
			continue
		}
		if localOpen[c.id] != nil && (first == nil || c.started.Before(first.started)) {
			first = c
		}
		same = append(same, c)
	}
	// like XC VM: the line's oldest connection keeps its IP, another IP is refused
	if no2nd && first != nil && !sameIP(anyStr(localOpen[first.id]["ip"]), ip, cfg().SubnetMatch) {
		connMu.Unlock()
		return deny(403, "line already in use from another IP")
	}
	if lim := cfg().MaxVod; lim > 0 && (typ == "movie" || typ == "series") {
		n := 0
		for _, c := range same {
			if o := localOpen[c.id]; o != nil && (o["type"] == "movie" || o["type"] == "series") {
				n++
			}
		}
		if n >= lim {
			connMu.Unlock()
			return deny(429, "too many movies at the same time")
		}
	}
	if l.Max <= 0 {
		connMu.Unlock()
		return deny(429, "max connections reached")
	}
	// full: the viewers already gone (their player left, short grace) are freed first and the panel is told with this
	// one. Then, with the panel reachable, it decides (it sees every server); without it: the same device first, then
	// the same address, then the oldest. A device of the same address and app (several TVs with one app, VLC) that
	// opens its new channel before closing the old one gets zapWait for it: else another device would be closed
	var victims, replaced, gone []string
	settle := false
	if len(same) >= l.Max {
		var active []*conn
		for _, c := range same {
			if idleConn(c) {
				gone = append(gone, c.id)
			} else {
				active = append(active, c)
			}
		}
		switch {
		case len(active) < l.Max || wsUp.Load():
		case hasDevice(active, ip, ua):
			settle = true
		default:
			victims, replaced = pickVictims(active, l, ip, ua, len(active)-l.Max+1)
		}
	}
	cc, _ := geo(ip)
	asn, isp := geoISP(ip)
	// started: when the viewer connected, kept when it moves to a new engine (update) or the panel is told again
	o := map[string]any{"t": "open", "c": cid, "l": l.ID, "type": typ, "id": id, "name": name, "ip": ip, "ua": ua, "fmt": fmtx, "cc": cc, "asn": asn, "isp": isp, "net": netKind(asn),
		"started": time.Now().Unix()}
	localOpen[cid] = o
	connMu.Unlock()
	closeConns(append(victims, gone...))
	replaceConns(replaced)
	if settle {
		go settleLater(l, cid, ip, ua)
	}
	if len(gone) > 0 {
		o2 := maps.Clone(o)
		o2["gone"] = gone
		o = o2
	}
	wsSend(o)
	return nil
}

// zapWait: how long a device changing channel on a full line has to close its old one (see admitLocal, np_lines)
var zapWait = 2500 * time.Millisecond

// idleConn (connMu held): its player left and it only waits a short grace (live MPEG-TS): nobody watches it
func idleConn(c *conn) bool { return c.refs <= 0 && c.grace <= promptCloseMax }

// hasDevice (connMu held): one of these viewers is the same device (address and app)
func hasDevice(cs []*conn, ip, ua string) bool {
	for _, c := range cs {
		if o := localOpen[c.id]; o != nil && anyStr(o["ip"]) == ip && anyStr(o["ua"]) == ua {
			return true
		}
	}
	return false
}

// pickVictims (connMu held): the n to close for a new viewer: the same device first, then the same address, then the
// oldest (as the panel); another device closed sees the card on its picture first (replaceConns), restreamers excepted
func pickVictims(cs []*conn, l *rLine, ip, ua string, n int) (victims, replaced []string) {
	rank := func(c *conn) int {
		o := localOpen[c.id]
		switch {
		case o != nil && anyStr(o["ip"]) == ip && anyStr(o["ua"]) == ua:
			return 0
		case o != nil && anyStr(o["ip"]) == ip:
			return 1
		}
		return 2
	}
	cs = slices.Clone(cs)
	sort.Slice(cs, func(i, j int) bool {
		if ri, rj := rank(cs[i]), rank(cs[j]); ri != rj {
			return ri < rj
		}
		return cs[i].started.Before(cs[j].started)
	})
	for _, c := range cs[:min(n, len(cs))] {
		if !l.Rs && rank(c) != 0 {
			replaced = append(replaced, c.id)
		} else {
			victims = append(victims, c.id)
		}
	}
	return
}

// settleLater (panel unreachable): the line stays full zapWait after a device of the same address and app opened
// a channel: its old one did not close, the usual order applies
func settleLater(l *rLine, cid, ip, ua string) {
	deadline := time.Now().Add(zapWait)
	for {
		time.Sleep(100 * time.Millisecond)
		connMu.Lock()
		if c, ok := conns[cid]; ok && c.killed || localOpen[cid] == nil {
			connMu.Unlock()
			return // the new viewer is gone itself
		}
		var active []*conn
		for _, c := range conns {
			if c.line == l.ID && c.id != cid && !c.killed && !c.leaving && !c.moved && !idleConn(c) {
				active = append(active, c)
			}
		}
		if len(active) < l.Max {
			connMu.Unlock()
			return
		}
		if time.Now().Before(deadline) {
			connMu.Unlock()
			continue
		}
		victims, replaced := pickVictims(active, l, ip, ua, len(active)-l.Max+1)
		connMu.Unlock()
		closeConns(victims)
		replaceConns(replaced)
		return
	}
}

// a channel edited while this server could not be told (the panel sends its reload once: a server reconnecting
// misses it) still applies: 15 s after its local copy changed, a running channel whose copy differs from what it
// plays is reloaded from the panel, like a reload without "Restart on edit" (restarts only if its source changed)
var cfgDue = struct {
	sync.Mutex
	at  map[int64]time.Time
	run bool
}{at: map[int64]time.Time{}}

var cfgCheckDelay = 15 * time.Second

func cfgCheckLater(ids []int64) {
	if len(ids) == 0 {
		return
	}
	due := time.Now().Add(cfgCheckDelay)
	cfgDue.Lock()
	defer cfgDue.Unlock()
	for _, id := range ids {
		if findHub(id) != nil {
			cfgDue.at[id] = due
		}
	}
	if !cfgDue.run && len(cfgDue.at) > 0 {
		cfgDue.run = true
		go cfgCheckLoop()
	}
}

func cfgCheckLoop() {
	for {
		time.Sleep(time.Second)
		now := time.Now()
		var ids []int64
		cfgDue.Lock()
		for id, at := range cfgDue.at {
			if !now.Before(at) {
				ids = append(ids, id)
				delete(cfgDue.at, id)
			}
		}
		if len(ids) == 0 && len(cfgDue.at) == 0 {
			cfgDue.run = false
			cfgDue.Unlock()
			return
		}
		cfgDue.Unlock()
		var retry []int64
		for _, id := range ids {
			if !cfgCheck(id) {
				retry = append(retry, id)
			}
		}
		cfgCheckLater(retry)
	}
}

// cfgCheck: false when the panel did not answer (asked again later)
func cfgCheck(id int64) bool {
	h := findHub(id)
	if h == nil {
		return true
	}
	repMu.RLock()
	var rc *Content
	if rep != nil {
		rc = rep.Streams[id]
	}
	repMu.RUnlock()
	h.mu.Lock()
	cur := h.cfg
	h.mu.Unlock()
	if rc != nil && rc.Enabled && onNode(*rc) && !rc.halted() && !cfgDiffers(*rc, cur) {
		return true // what it plays is the copy: the reload came, or nothing that matters changed
	}
	c, err := streamCfg(id)
	if err != nil && !errors.Is(err, errNoStream) {
		return false
	}
	if err != nil || !c.Enabled || !onNode(c) || c.halted() {
		stopHub(id, true)
		log.Printf("stream %d: changed while this server could not be told: stopped", id)
		return true
	}
	if h.setCfg(c) {
		h.restart()
		log.Printf("stream %d: changed while this server could not be told: restarted with its new settings", id)
		streamEvent(id, "info", "settings changed while this server could not be reached: restarted with them")
	}
	return true
}

// cfgDiffers: what makes a playing channel restart (Hub.setCfg) differs between two configs
func cfgDiffers(a, b Content) bool {
	return strings.Join(a.Sources, "\n") != strings.Join(b.Sources, "\n") || a.Proxy != b.Proxy || a.UserAgent != b.UserAgent ||
		a.Headers != b.Headers || a.Relay != b.Relay || a.RelayFallback != b.RelayFallback || a.Type != b.Type ||
		a.DRMKeys != b.DRMKeys || !a.Tracks.same(b.Tracks) || a.srcProxies() != b.srcProxies()
}

// copyChanged: channels whose copy differs between two local copies (a new full copy after a reconnect)
func copyChanged(old, cur *replica) []int64 {
	var ids []int64
	for id, c := range cur.Streams {
		var o *Content
		if old != nil {
			o = old.Streams[id]
		}
		if o == nil || o.Enabled != c.Enabled || o.Stopped != c.Stopped || !slices.Equal(o.ServerIDs, c.ServerIDs) || cfgDiffers(*o, *c) {
			ids = append(ids, id)
		}
	}
	if old != nil {
		for id := range old.Streams {
			if cur.Streams[id] == nil {
				ids = append(ids, id)
			}
		}
	}
	return ids
}

func msgIDs(m syncMsg) []int64 {
	var ids []int64
	switch m.T {
	case "rows":
		var rs []struct {
			ID int64 `json:"id"`
		}
		json.Unmarshal(m.Rows, &rs)
		for _, r := range rs {
			ids = append(ids, r.ID)
		}
	case "del":
		json.Unmarshal(m.IDs, &ids)
	}
	return ids
}
