package main

// Local copy of what authorizes viewers on a load balancer (lines, bouquets, this server's channels, VOD), kept in sync
// by the panel link (sync.go) and saved on disk so a restart does not need the main server.

import (
	"crypto/md5"
	"crypto/sha1"
	"crypto/subtle"
	"encoding/gob"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"log"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"
)

type rLine struct {
	ID  int64    `json:"id"`
	U   string   `json:"u"`
	P   string   `json:"p"`
	O   int64    `json:"o"`
	En  bool     `json:"en"`
	Exp int64    `json:"exp"`
	Max int      `json:"max"`
	Bq  []int64  `json:"bq"`
	Fm  []string `json:"fm"`
	LI  string   `json:"li"`
	LU  string   `json:"lu"`
	Rs  bool     `json:"rs"`
	Tr  bool     `json:"tr"`
	Fs  int64    `json:"fs"`
	IL  bool     `json:"il"`
	IA  int64    `json:"ia"`
	FP  bool     `json:"fp"`
	FC  string   `json:"fc"` // Lines > Edit > Forced country (XC VM)
}

type rBouquet struct {
	ID     int64   `json:"id"`
	Live   []int64 `json:"live"`
	Movie  []int64 `json:"movie"`
	Series []int64 `json:"series"`
}

type rVod struct {
	ID  int64    `json:"id"`
	S   int64    `json:"s"`
	N   string   `json:"n"`
	Src string   `json:"src"`
	Ct  string   `json:"ct"`
	En  bool     `json:"en"`
	Sv  int64    `json:"sv"`
	Sub []string `json:"sub"`
	UA  string   `json:"ua"`
	Hd  string   `json:"hd"`
	Px  string   `json:"px"`
	Au  string   `json:"au"`
}

type replica struct {
	Seq      int64
	Lines    map[int64]*rLine
	Bouquets map[int64]*rBouquet
	Streams  map[int64]*Content
	Movies   map[int64]*rVod
	Episodes map[int64]*rVod
	byUser   map[string]int64
	byLower  map[string]int64
}

func newReplica() *replica {
	return &replica{Lines: map[int64]*rLine{}, Bouquets: map[int64]*rBouquet{}, Streams: map[int64]*Content{},
		Movies: map[int64]*rVod{}, Episodes: map[int64]*rVod{}, byUser: map[string]int64{}, byLower: map[string]int64{}}
}

func (r *replica) index(l *rLine) {
	r.byUser[l.U] = l.ID
	k := strings.ToLower(l.U)
	if old, ok := r.byLower[k]; !ok || l.ID < old || r.Lines[old] == nil {
		r.byLower[k] = l.ID
	}
}

func (r *replica) reindex() {
	r.byUser, r.byLower = map[string]int64{}, map[string]int64{}
	for _, l := range r.Lines {
		r.index(l)
	}
}

var (
	repMu    sync.RWMutex
	rep      *replica // nil until a snapshot (or the saved copy) is loaded
	staging  *replica // snapshot being received
	repDirty bool
	bans     = map[string]int64{} // ip -> unix expiry, permBan = until unbanned (repMu)
	banWhy   = map[string]string{}
	fails    = map[string][2]int64{}
	failIDs  = map[string]map[string]bool{} // ip -> different wrong logins in the window (repMu)
)

// next to the archive directory (load balancers: /var/lib/nexlb), else the panel's data directory
func replicaFile() string {
	if d := os.Getenv("NP_ARCHIVE_DIR"); d != "" {
		return filepath.Join(filepath.Dir(filepath.Clean(d)), "replica.gob")
	}
	return "/var/lib/nexpanel/replica.gob"
}

func loadReplica() {
	f, err := os.Open(replicaFile())
	if err != nil {
		return
	}
	defer f.Close()
	r := newReplica()
	if err := gob.NewDecoder(f).Decode(r); err != nil {
		log.Printf("local copy: unreadable (%v), waiting for the panel", err)
		return
	}
	r.reindex()
	repMu.Lock()
	rep = r
	repMu.Unlock()
	log.Printf("local copy loaded: %d lines, %d channels, %d movies, %d episodes (seq %d)", len(r.Lines), len(r.Streams), len(r.Movies), len(r.Episodes), r.Seq)
}

func saveLoop() {
	for range time.Tick(30 * time.Second) {
		repMu.RLock()
		r, dirty := rep, repDirty
		repMu.RUnlock()
		if r == nil || !dirty || draining.Load() {
			continue
		}
		repMu.Lock()
		repDirty = false
		tmp := replicaFile() + ".tmp"
		f, err := os.OpenFile(tmp, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0600)
		if err == nil {
			err = gob.NewEncoder(f).Encode(r)
			f.Close()
		}
		repMu.Unlock()
		if err == nil {
			err = os.Rename(tmp, replicaFile())
		}
		if err != nil {
			log.Printf("local copy: not saved (%v)", err)
		}
	}
}

type syncMsg struct {
	T    string          `json:"t"`
	K    string          `json:"k"`
	Rows json.RawMessage `json:"rows"`
	IDs  json.RawMessage `json:"ids"`
	Seq  int64           `json:"seq"`
	V    json.RawMessage `json:"v"`
	D    json.RawMessage `json:"d"`
	IP   string          `json:"ip"`
	TTL  int64           `json:"ttl"`
	Why  string          `json:"why"` // ban: its reason; kill: "replaced" (by another device of the line: its card first)
}

// applyRows: upsert rows of one kind; returns lines whose viewers must stop (password changed, disabled, expired)
func applyRows(r *replica, k string, raw json.RawMessage, live bool) []int64 {
	var revoke []int64
	switch k {
	case "lines":
		var ls []*rLine
		json.Unmarshal(raw, &ls)
		now := time.Now().Unix()
		for _, l := range ls {
			if old := r.Lines[l.ID]; live && old != nil && (old.P != l.P || old.U != l.U || !l.En || (l.Exp > 0 && l.Exp <= now)) {
				revoke = append(revoke, l.ID)
			}
			if old := r.Lines[l.ID]; old != nil && old.U != l.U {
				delete(r.byUser, old.U)
			}
			r.Lines[l.ID] = l
			r.index(l)
		}
	case "bouquets":
		var bs []*rBouquet
		json.Unmarshal(raw, &bs)
		for _, b := range bs {
			slices.Sort(b.Live)
			slices.Sort(b.Movie)
			slices.Sort(b.Series)
			r.Bouquets[b.ID] = b
		}
	case "streams":
		var cs []*Content
		json.Unmarshal(raw, &cs)
		for _, c := range cs {
			r.Streams[c.ID] = c
		}
	case "movies", "episodes":
		var vs []*rVod
		json.Unmarshal(raw, &vs)
		m := r.Movies
		if k == "episodes" {
			m = r.Episodes
		}
		for _, v := range vs {
			m[v.ID] = v
		}
	}
	return revoke
}

func applyDel(r *replica, k string, ids []int64) []int64 {
	var revoke []int64
	for _, id := range ids {
		switch k {
		case "lines":
			if l := r.Lines[id]; l != nil {
				delete(r.byUser, l.U)
				delete(r.Lines, id)
				revoke = append(revoke, id)
			}
		case "bouquets":
			delete(r.Bouquets, id)
		case "streams":
			delete(r.Streams, id)
		case "movies":
			delete(r.Movies, id)
		case "episodes":
			delete(r.Episodes, id)
		}
	}
	if k == "lines" && len(revoke) > 0 {
		r.reindex()
	}
	return revoke
}

func inBouquets(r *replica, bq []int64, kind string, id int64) bool {
	for _, b := range bq {
		if x := r.Bouquets[b]; x != nil {
			l := x.Live
			if kind == "movie" {
				l = x.Movie
			} else if kind == "series" {
				l = x.Series
			}
			if _, ok := slices.BinarySearch(l, id); ok {
				return true
			}
		}
	}
	return false
}

func ipIn(ip, list string) bool {
	p := net.ParseIP(ip)
	for _, e := range strings.FieldsFunc(list, func(c rune) bool { return c == ',' || c == ' ' || c == '\n' || c == ';' }) {
		if e == ip {
			return true
		}
		if _, n, err := net.ParseCIDR(e); err == nil && p != nil && n.Contains(p) {
			return true
		}
	}
	return false
}

func isBanned(ip string) bool {
	repMu.RLock()
	defer repMu.RUnlock()
	return bans[ip] > time.Now().Unix()
}

// failed login while the panel is unreachable: the same flood rule as the panel, applied here
// panel unreachable: the panel's rule -- different wrong logins count, the same one repeated by an app only beyond 10x the limit
func localAuthFail(ip, login string) {
	s := cfg()
	if s.AuthFloodLimit <= 0 || ipIn(ip, s.FloodExclude) {
		return
	}
	now := time.Now().Unix()
	h := wafHash(login)
	repMu.Lock()
	f := fails[ip]
	if f[1] < now {
		f = [2]int64{0, now + int64(max(10, s.AuthFloodSeconds))}
		delete(failIDs, ip)
	}
	f[0]++
	fails[ip] = f
	m := failIDs[ip]
	if m == nil {
		m = map[string]bool{}
		failIDs[ip] = m
	}
	if len(m) < 1024 {
		m[h] = true
	}
	ban := len(m) >= s.AuthFloodLimit || f[0] >= 10*int64(s.AuthFloodLimit)
	if ban {
		bans[ip] = now + 60*int64(max(1, s.BanMinutes))
		delete(fails, ip)
		delete(failIDs, ip)
	}
	repMu.Unlock()
	if ban {
		wsSend(map[string]any{"t": "ban", "ip": ip})
	}
}

func deny(code int, msg string) *httpErr { return &httpErr{code: code, msg: msg} }

// localAuthorize: decided=true when the local copy settles it (allowed, or refused for a reason the copy cannot have wrong);
// otherwise err is the local answer to use only if the panel cannot be asked.
func localAuthorize(user, pass, typ string, id int64, ip, ua, fmtx string, slot int) (res *AuthResult, err error, decided bool) {
	if isBanned(ip) {
		return nil, deny(403, "ip blocked"), true
	}
	s := cfg()
	repMu.RLock()
	r := rep
	if r == nil {
		repMu.RUnlock()
		return nil, deny(503, "panel unavailable"), false
	}
	lid := r.byUser[user]
	if !s.CaseSensitive {
		lid = r.byLower[strings.ToLower(user)]
	}
	l := r.Lines[lid]
	var c *Content
	var soft *httpErr
	cc := viewerCC(ip)
	switch {
	case l == nil || subtle.ConstantTimeCompare([]byte(l.P), []byte(pass)) != 1:
		soft = deny(401, "invalid credentials")
	case ua == "" && s.NoEmptyUA:
		repMu.RUnlock()
		return nil, deny(403, "empty user agent"), true
	case typ == "live" && ((fmtx == "ts" && s.DisableTS && !(l != nil && l.Rs && s.RsTS)) || (fmtx == "m3u8" && s.DisableHLS && !(l != nil && l.Rs && s.RsHLS))):
		repMu.RUnlock()
		return nil, deny(403, "output format disabled"), true
	case !l.En:
		soft = deny(403, "line disabled")
	case l.Exp > 0 && l.Exp <= time.Now().Unix():
		soft = deny(403, "line expired")
	case l.LI != "" && !ipAllowed(ip, l.LI):
		soft = deny(403, "ip locked")
	case l.LU != "" && l.LU != ua:
		soft = deny(403, "user agent locked")
	case typ == "live" && len(l.Fm) > 0 && !slices.Contains(l.Fm, fmtx):
		soft = deny(403, "output format not allowed")
	case l.FC != "" && l.FC != "ALL" && cc != "" && !strings.EqualFold(cc, l.FC):
		soft = deny(403, "country locked")
	case l.FC == "" && !s.ccAllowed(cc) && !l.Rs:
		soft = deny(403, "country not allowed") // a line with a forced country does not follow the allowed countries (XC VM)
	case !l.Rs && s.netBlocked(netOf(ip)) != "":
		soft = deny(403, s.netBlocked(netOf(ip)))
	case s.ispLock() && l.IL && (l.IA == 0 || ispOther(ip, l.IA)):
		soft = deny(403, "isp locked") // first connection (the panel records the network) or another network
	case s.CountryFirst && l.FC == "" && l.Max == 1 && cc != "" && wsUp.Load():
		soft = deny(403, "country locked") // first connection: the panel records its country
	case typ == "live" && l.Fs != 0 && l.Fs != nodeID:
		soft = deny(409, "line plays from another server") // the panel sends the viewer there
	default:
		c, soft = localContent(r, l, typ, id)
	}
	var name string
	if c != nil {
		name = c.Name
	}
	repMu.RUnlock()
	if soft != nil {
		if soft.code == 401 && !wsUp.Load() {
			localAuthFail(ip, user+"\x00"+pass)
		}
		return nil, soft, false
	}
	if fmtx == "sub" {
		return &AuthResult{LineID: l.ID, Content: *c}, nil, true
	}
	rn, clip := expiringNow(l, typ, fmtx, &s)
	if clip {
		return nil, deny(403, "line expiring soon"), true
	}
	cid := connID(l.ID, ip, typ, id, ua, slot)
	if offlineRefused(s, cid) {
		return nil, deny(503, "main server unreachable"), true
	}
	lim := l
	if s.OfflineAdmission == "allow" && mainLost() > 0 {
		cp := *l
		cp.Max = 1 << 20
		lim = &cp
	}
	if e := admitLocal(lim, cid, ip, ua, typ, id, fmtx, name, s.no2nd(l)); e != nil {
		return nil, e, true
	}
	return &AuthResult{ConnID: cid, LineID: l.ID, Content: *c, Restreamer: l.Rs, Renew: rn}, nil, true
}

// content this server serves itself; anything else (other server, not synced yet) is asked to the panel
func localContent(r *replica, l *rLine, typ string, id int64) (*Content, *httpErr) {
	switch typ {
	case "live", "timeshift":
		c := r.Streams[id]
		if c == nil || !inBouquets(r, l.Bq, "live", id) || !c.Enabled || (typ == "timeshift" && c.ArchiveDays <= 0) {
			return nil, deny(404, "content not available")
		}
		return c, nil
	case "movie", "series":
		v, kind, bid := r.Movies[id], "movie", id
		if typ == "series" {
			v, kind = r.Episodes[id], "series"
			if v != nil {
				bid = v.S
			}
		}
		if v == nil || !inBouquets(r, l.Bq, kind, bid) || !v.En || (v.Sv != 0 && v.Sv != nodeID) {
			return nil, deny(404, "content not available")
		}
		return &Content{ID: v.ID, Name: v.N, Sources: []string{v.Src}, UserAgent: v.UA, Headers: v.Hd, Proxy: v.Px, Container: v.Ct, Enabled: true, Subtitles: v.Sub, Audio: v.Au}, nil
	}
	return nil, deny(404, "content not available")
}

// Lines > Lock to IP: one or more IPs or ranges (CIDR)
func ipAllowed(ip, list string) bool {
	a, err := netip.ParseAddr(ip)
	for _, x := range strings.FieldsFunc(list, func(r rune) bool { return r == ',' || r == '\n' || r == ' ' || r == ';' || r == '\r' }) {
		if x == ip {
			return true
		}
		if p, e := netip.ParsePrefix(x); e == nil && err == nil && p.Contains(a.Unmap()) {
			return true
		}
	}
	return false
}

// a line with Force proxy (anti-block): the panel hands out a proxy
func forcedProxy(user string) bool {
	s := cfg()
	repMu.RLock()
	defer repMu.RUnlock()
	if rep == nil {
		return false
	}
	lid := rep.byUser[user]
	if !s.CaseSensitive {
		lid = rep.byLower[strings.ToLower(user)]
	}
	l := rep.Lines[lid]
	return l != nil && l.FP
}

func viewerCC(ip string) string {
	cc, _ := geo(ip)
	return cc
}

func netOf(ip string) string {
	asn, _ := geoISP(ip)
	return netKind(asn)
}

// same viewer address; with "Match IP by subnet", any address of the same /24 (IPv4) or /64 (IPv6)
func sameIP(a, b string, subnet bool) bool {
	if a == b {
		return true
	}
	if !subnet {
		return false
	}
	x, e1 := netip.ParseAddr(a)
	y, e2 := netip.ParseAddr(b)
	if e1 != nil || e2 != nil {
		return false
	}
	x, y = x.Unmap(), y.Unmap()
	bits := 64
	if x.Is4() {
		bits = 24
	}
	if x.Is4() != y.Is4() {
		return false
	}
	p, err := x.Prefix(bits)
	return err == nil && p.Contains(y)
}

func ispOther(ip string, want int64) bool {
	asn, _ := geoISP(ip)
	return asn != 0 && int64(asn) != want
}

// Status videos > Subscription expiring soon, once a day per line: the reseller's renewal card over the channel
// (TS and HLS, renewal.go), else the server's clip (MPEG-TS)
var (
	expMu    sync.Mutex
	expShown = map[int64]time.Time{}
)

func expiringNow(l *rLine, typ, fmtx string, s *Settings) (*renewReq, bool) {
	now := time.Now()
	left := l.Exp - now.Unix()
	if typ != "live" || s.ExpDays <= 0 || l.Rs || l.Tr || left <= 0 || left >= int64(s.ExpDays)*86400 || statusVideo("expiring") == nil {
		return nil, false
	}
	var rn *renewReq
	if v := s.RenewVer[strconv.FormatInt(l.O, 10)]; v > 0 && (fmtx == "ts" || fmtx == "m3u8") { // O 0: the admin's own card
		rn = &renewReq{Owner: l.O, Days: int((left + 86399) / 86400), Ver: v}
	} else if fmtx != "ts" {
		return nil, false
	}
	if rn != nil { // the card: once a day once seen (renewalCard, renewMark)
		return rn, false
	}
	expMu.Lock()
	defer expMu.Unlock()
	if t, ok := expShown[l.ID]; ok && now.Sub(t) < 24*time.Hour {
		return nil, false
	}
	if len(expShown) > 100000 {
		clear(expShown)
	}
	expShown[l.ID] = now
	return nil, true
}

// one viewer = line + address + app + content, like XC VM (two devices at one address are two screens); a device's
// second live MPEG-TS stream of the same channel has its slot (as np_lines:conn_id)
func connID(lid int64, ip, typ string, id int64, ua string, slot int) string {
	k := fmt.Sprintf("%d|%s|%s|%d|%s", lid, ip, typ, id, ua)
	if slot > 0 {
		k += "|" + strconv.Itoa(slot)
	}
	h := sha1.Sum([]byte(k))
	return hex.EncodeToString(h[:])
}

// fingerprint: same canonical text and sum of 60-bit md5 prefixes as np_sync:check/2
func fpAdd(acc *[2]int64, canon string) {
	h := md5.Sum([]byte(canon))
	v, _ := strconv.ParseUint(hex.EncodeToString(h[:])[:15], 16, 64)
	acc[0]++
	acc[1] = int64((uint64(acc[1]) + v) & (1<<60 - 1))
}

func ints(l []int64, sorted bool) string {
	if sorted {
		l = slices.Sorted(slices.Values(l))
	}
	p := make([]string, len(l))
	for i, v := range l {
		p[i] = strconv.FormatInt(v, 10)
	}
	return strings.Join(p, ",")
}

func b2i(b bool) int {
	if b {
		return 1
	}
	return 0
}

func (r *replica) digest() map[string][2]int64 {
	d := map[string][2]int64{}
	var a [2]int64
	for _, l := range r.Lines {
		fpAdd(&a, fmt.Sprintf("%d|%s|%s|%d|%d|%d|%s|%s|%s", l.ID, l.U, l.P, b2i(l.En), l.Exp, l.Max, ints(l.Bq, false), l.LI, l.LU))
	}
	d["lines"], a = a, [2]int64{}
	for _, b := range r.Bouquets {
		fpAdd(&a, fmt.Sprintf("%d|%s|%s|%s", b.ID, ints(b.Live, true), ints(b.Movie, true), ints(b.Series, true)))
	}
	d["bouquets"], a = a, [2]int64{}
	for _, v := range r.Movies {
		fpAdd(&a, fmt.Sprintf("%d|%d|%d|%s", v.ID, b2i(v.En), v.Sv, v.Src))
	}
	d["movies"], a = a, [2]int64{}
	for _, v := range r.Episodes {
		fpAdd(&a, fmt.Sprintf("%d|%d|%d|%s", v.ID, b2i(v.En), v.Sv, v.Src))
	}
	d["episodes"], a = a, [2]int64{}
	for _, c := range r.Streams {
		fpAdd(&a, fmt.Sprintf("%d|%d", c.ID, b2i(c.Enabled)))
	}
	d["streams"] = a
	return d
}

var copyState struct {
	sync.Mutex
	checked time.Time
	ok      bool
	diff    string
}

// compare with the panel's fingerprint; on any difference ask for a full copy
func checkCopy(raw json.RawMessage) {
	var want map[string][2]int64
	if json.Unmarshal(raw, &want) != nil {
		return
	}
	repMu.RLock()
	var got map[string][2]int64
	if rep != nil {
		got = rep.digest()
	}
	repMu.RUnlock()
	var diff []string
	for k, w := range want {
		if got[k] != w {
			diff = append(diff, fmt.Sprintf("%s %d/%d", k, got[k][0], w[0]))
		}
	}
	slices.Sort(diff)
	copyState.Lock()
	copyState.checked, copyState.ok, copyState.diff = time.Now(), len(diff) == 0, strings.Join(diff, ", ")
	copyState.Unlock()
	if len(diff) > 0 {
		log.Printf("local copy differs from the panel (%s): full copy requested", strings.Join(diff, ", "))
		wsSend(map[string]any{"t": "resync"})
	}
}

// shown on the Servers page
func copyStats() map[string]any {
	repMu.RLock()
	defer repMu.RUnlock()
	if rep == nil {
		return map[string]any{"ready": false, "link": wsUp.Load()}
	}
	copyState.Lock()
	defer copyState.Unlock()
	m := map[string]any{"ready": true, "link": wsUp.Load(), "lines": len(rep.Lines), "channels": len(rep.Streams), "vod": len(rep.Movies) + len(rep.Episodes), "ok": copyState.ok}
	if !copyState.checked.IsZero() {
		m["checked"] = copyState.checked.Unix()
	}
	if copyState.diff != "" {
		m["diff"] = copyState.diff
	}
	return m
}
