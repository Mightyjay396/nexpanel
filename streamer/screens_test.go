package main

import (
	"strings"
	"testing"
	"time"
)

func screenConn(id, ip string, line int64, ago time.Duration) { screenConnUA(id, ip, "", line, ago) }

func screenConnUA(id, ip, ua string, line int64, ago time.Duration) {
	connMu.Lock()
	conns[id] = &conn{id: id, line: line, kill: make(chan struct{}), started: time.Now().Add(-ago), refs: 1} // playing
	localOpen[id] = map[string]any{"ip": ip, "ua": ua}
	connMu.Unlock()
}

func screenClean(ids ...string) {
	connMu.Lock()
	for _, id := range ids {
		delete(conns, id)
		delete(localOpen, id)
	}
	connMu.Unlock()
}

// a viewer replaced by a newer connection of its line asks the panel again when it comes back (its cached answer is
// forgotten), else both places keep playing on a one-screen line
func TestReplacedViewerAsksAgain(t *testing.T) {
	authMu.Lock()
	authCache["u|p|live|5|198.51.100.1|ts|0"] = authEntry{&AuthResult{ConnID: "scr-old"}, time.Now().Add(20 * time.Second)}
	authCache["u|p|live|5|198.51.100.2|ts|0"] = authEntry{&AuthResult{ConnID: "scr-new"}, time.Now().Add(20 * time.Second)}
	authMu.Unlock()
	closeConnsLocal([]string{"scr-old"})
	authMu.Lock()
	_, old := authCache["u|p|live|5|198.51.100.1|ts|0"]
	_, cur := authCache["u|p|live|5|198.51.100.2|ts|0"]
	delete(authCache, "u|p|live|5|198.51.100.2|ts|0")
	authMu.Unlock()
	if old || !cur {
		t.Fatalf("closed viewer's answer kept %v, other viewer's dropped %v", old, !cur)
	}
}

// One IP per line, like XC VM: the IP of the line's oldest connection is the accepted one
func TestOneIPKeepsOldest(t *testing.T) {
	l := &rLine{ID: 91, Max: 3}
	screenConn("scr-a", "198.51.100.10", 91, 10*time.Minute)
	screenConn("scr-b", "203.0.113.20", 91, time.Minute)
	defer screenClean("scr-a", "scr-b", "scr-c", "scr-d")
	if e := admitLocal(l, "scr-c", "198.51.100.10", "qa", "live", 6, "ts", "QA", true); e != nil {
		t.Fatalf("the oldest connection's IP is refused: %v", e)
	}
	if e := admitLocal(l, "scr-d", "203.0.113.20", "qa", "live", 7, "ts", "QA", true); e == nil || e.msg != "line already in use from another IP" {
		t.Fatalf("another IP than the oldest connection's is let in: %v", e)
	}
}

// one viewer = line + address + app + content (+ the slot of a second TS stream), the same id as the panel's (np_lines:conn_id)
func TestConnIDByDevice(t *testing.T) {
	if got := connID(91, "198.51.100.1", "live", 5, "VLC/3", 0); got != "bcd0cb9d2ac87678b91de0915a3141a54dd2fbc5" {
		t.Fatalf("id differs from the panel's: %s", got)
	}
	if got := connID(91, "198.51.100.1", "live", 5, "VLC/3", 1); got != "ac2cc74f8bdb3f5dbd6aab371a56bef37e8cae27" {
		t.Fatalf("slot id differs from the panel's: %s", got)
	}
	if connID(91, "198.51.100.1", "live", 5, "VLC/3", 0) == connID(91, "198.51.100.1", "live", 5, "Smarters", 0) {
		t.Fatal("two apps at one address share a connection")
	}
}

// a second TS stream of the same device and channel gets the next free slot, freed slots are taken again
func TestTSSlots(t *testing.T) {
	k := "qa-slot"
	a, b := tsSlotTake(k), tsSlotTake(k)
	if a != 0 || b != 1 {
		t.Fatalf("slots %d %d", a, b)
	}
	tsSlotFree(k, a)
	if c := tsSlotTake(k); c != 0 {
		t.Fatalf("freed slot not reused: %d", c)
	}
	tsSlotFree(k, 0)
	tsSlotFree(k, 1)
	if _, ok := tsSlots[k]; ok {
		t.Fatal("slots kept after the last stream")
	}
}

// one-screen line, two devices at one address: the newest plays, the other is closed (no card set: at once); the same
// device changing channel closes its old channel
func TestNewestDeviceWins(t *testing.T) {
	l := &rLine{ID: 92, Max: 1}
	screenConnUA("rep-a", "198.51.100.30", "TV", 92, time.Minute)
	defer screenClean("rep-a", "rep-b", "rep-c")
	if e := admitLocal(l, "rep-b", "198.51.100.30", "Phone", "live", 6, "ts", "QA", false); e != nil {
		t.Fatalf("the new device is refused: %v", e)
	}
	if !connKilled("rep-a") {
		t.Fatal("the old device keeps playing on a one-screen line")
	}
	screenConnUA("rep-b", "198.51.100.30", "Phone", 92, 0) // playing
	defer func(w time.Duration) { zapWait = w }(zapWait)
	zapWait = 300 * time.Millisecond
	if e := admitLocal(l, "rep-c", "198.51.100.30", "Phone", "live", 7, "ts", "QA", false); e != nil {
		t.Fatalf("channel change refused: %v", e)
	}
	time.Sleep(600 * time.Millisecond) // the player kept its old channel open: closed after zapWait
	if !connKilled("rep-b") {
		t.Fatal("channel change: the old channel kept")
	}
}

// a line of 3 at one address with one app on each device (TVs, VLC): the device changing channel opens the new one
// before closing the old one; the 2 others keep playing. Its old one never closing: the oldest goes after zapWait
func TestZapSameAppKeepsOthers(t *testing.T) {
	defer func(w time.Duration) { zapWait = w }(zapWait)
	zapWait = 400 * time.Millisecond
	l := &rLine{ID: 95, Max: 3}
	ua := "VLC/3.0.21 LibVLC/3.0.21"
	screenConnUA("zap-a", "198.51.100.50", ua, 95, 3*time.Minute)
	screenConnUA("zap-b", "198.51.100.50", ua, 95, 2*time.Minute)
	screenConnUA("zap-c", "198.51.100.50", ua, 95, time.Minute)
	defer screenClean("zap-a", "zap-b", "zap-c", "zap-d", "zap-e")
	if e := admitLocal(l, "zap-d", "198.51.100.50", ua, "live", 8, "ts", "QA", false); e != nil {
		t.Fatalf("channel change refused: %v", e)
	}
	if connKilled("zap-a") || connKilled("zap-b") || connKilled("zap-c") {
		t.Fatal("a device closed at once")
	}
	time.Sleep(100 * time.Millisecond)
	connMu.Lock()
	conns["zap-c"].refs, conns["zap-c"].grace = 0, 3*time.Second // its player closes the old channel
	connMu.Unlock()
	time.Sleep(700 * time.Millisecond)
	if connKilled("zap-a") || connKilled("zap-b") {
		t.Fatal("another device closed for a channel change")
	}
	screenConnUA("zap-d", "198.51.100.50", ua, 95, 0)
	connMu.Lock()
	delete(conns, "zap-c")
	delete(localOpen, "zap-c")
	connMu.Unlock()
	if e := admitLocal(l, "zap-e", "198.51.100.50", ua, "live", 9, "ts", "QA", false); e != nil {
		t.Fatalf("4th device refused: %v", e)
	}
	time.Sleep(700 * time.Millisecond)
	if !connKilled("zap-a") || connKilled("zap-b") || connKilled("zap-d") {
		t.Fatalf("a 4th device of the same app: the oldest must go (a %v b %v d %v)", connKilled("zap-a"), connKilled("zap-b"), connKilled("zap-d"))
	}
}

// a viewer whose player already left (short grace) is freed first: no other device is closed for the new one
func TestGoneViewerFreedFirst(t *testing.T) {
	l := &rLine{ID: 96, Max: 2}
	screenConnUA("gone-a", "198.51.100.60", "TV", 96, 2*time.Minute)
	screenConnUA("gone-b", "203.0.113.60", "Phone", 96, time.Minute)
	defer screenClean("gone-a", "gone-b", "gone-c")
	connMu.Lock()
	conns["gone-b"].refs, conns["gone-b"].grace = 0, 3*time.Second
	connMu.Unlock()
	if e := admitLocal(l, "gone-c", "192.0.2.60", "Box", "live", 9, "ts", "QA", false); e != nil {
		t.Fatalf("refused: %v", e)
	}
	if connKilled("gone-a") || !connKilled("gone-b") {
		t.Fatalf("the playing device closed or the gone one kept (a %v b %v)", connKilled("gone-a"), connKilled("gone-b"))
	}
}

// a viewer replaced by another device: its picture turns into the card first (not counted any more, a plain kill
// waits for it), then it is closed; one whose card cannot show (no picture here) goes after connCardHold
func TestReplacedViewerGetsCardFirst(t *testing.T) {
	setMu.Lock()
	old := set.Cards
	set.Cards = map[string]cardDef{"connections": {On: true, Title: "In use", Body: "Already playing on another device", Style: "night"}}
	setMu.Unlock()
	defer func() {
		setMu.Lock()
		set.Cards = old
		setMu.Unlock()
	}()
	screenConnUA("card-a", "198.51.100.40", "TV", 93, time.Minute)
	defer screenClean("card-a", "card-b")
	if e := admitLocal(&rLine{ID: 93, Max: 1}, "card-b", "198.51.100.40", "Phone", "live", 6, "ts", "QA", false); e != nil {
		t.Fatalf("the new device is refused: %v", e)
	}
	connMu.Lock()
	c := conns["card-a"]
	leaving, j := c.leaving, c.card.Load()
	connMu.Unlock()
	if !leaving || j == nil || connKilled("card-a") {
		t.Fatalf("no card first: leaving %v card %v", leaving, j != nil)
	}
	closeConns([]string{"card-a"}) // the heartbeat's kill: waits for the card
	if connKilled("card-a") {
		t.Fatal("closed before its card")
	}
	if c2 := connCardJob(); c2 == nil || c2.cache != j.cache || c2.id == j.id {
		t.Fatal("the card's pictures are not shared, or two viewers share one card")
	}
	time.Sleep(11 * time.Second)
	if !connKilled("card-a") {
		t.Fatal("never closed")
	}
}

// a live MPEG-TS player that left is told to the panel at once (its place frees), coming back it is counted again
func TestPlayerLeftTold(t *testing.T) {
	defer func(w time.Duration) { leftAfter = w }(leftAfter)
	leftAfter = 50 * time.Millisecond
	wsUp.Store(true)
	defer wsUp.Store(false)
	for len(wsOut) > 0 {
		<-wsOut
	}
	res := &AuthResult{ConnID: "left-a", LineID: 9301}
	c := acquire(res, 3*time.Second)
	connMu.Lock()
	localOpen["left-a"] = map[string]any{"ip": "1.1.1.1", "ua": "VLC"}
	connMu.Unlock()
	defer func() { connMu.Lock(); delete(conns, "left-a"); delete(localOpen, "left-a"); connMu.Unlock() }()
	c.release()
	time.Sleep(250 * time.Millisecond)
	connMu.Lock()
	left, open := c.left, localOpen["left-a"] != nil
	connMu.Unlock()
	if !left || open {
		t.Fatalf("left %v, still open %v", left, open)
	}
	found := false
	for len(wsOut) > 0 {
		if b := <-wsOut; strings.Contains(string(b), `"t":"left"`) && strings.Contains(string(b), "left-a") {
			found = true
		}
	}
	if !found {
		t.Fatal("the panel was not told")
	}
	if acquire(res, 3*time.Second) != c || c.left {
		t.Fatal("coming back within its grace: the same viewer, counted again")
	}
	c.release()
	// reconnecting at once (seek, retry): not told
	for len(wsOut) > 0 {
		<-wsOut
	}
	acquire(res, 3*time.Second)
	time.Sleep(250 * time.Millisecond)
	if len(wsOut) > 0 {
		t.Fatal("a player back at once is not reported as left")
	}
}
