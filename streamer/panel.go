package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/cookiejar"
	"net/url"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

var panelClient = &http.Client{Timeout: 10 * time.Second}

type Content struct {
	ID        int64    `json:"id"`
	Name      string   `json:"name"`
	Sources   []string `json:"sources"`
	Titles    []string `json:"titles"`    // created channel: name of each item (Now playing)
	Durations []int    `json:"durations"` // created channel: seconds of each item, 0 = unknown
	UserAgent string   `json:"user_agent"`
	Headers   string   `json:"headers"`
	Proxy     string   `json:"proxy"`
	ProxyAlts []string `json:"proxy_alts"` // the other proxies of its group (Proxies > Proxy groups): they take over when its proxy fails
	// per source (same order as Sources): its own proxy and backups; nil = the channel's (Proxy / ProxyAlts)
	SourcePaths []*SrcPath `json:"source_paths,omitempty"`
	Container   string     `json:"container"`
	Enabled     bool       `json:"enabled"`
	AlwaysOn    bool       `json:"always_on"`
	Stopped     bool       `json:"stopped"`
	ServerIDs   []int64    `json:"server_ids"`
	// server tree: pull from the parent server (relay) instead of the source; fallback = sources after the relay
	Relay         string   `json:"relay"`
	RelayPin      string   `json:"relay_pin"` // the parent's certificate when the relay goes over the encrypted link
	RelayFallback bool     `json:"relay_fallback"`
	ArchiveDays   int      `json:"archive_days"`
	DRMKeys       string   `json:"drm_keys"`
	Type          string   `json:"type"` // live | radio | created
	Subtitles     []string `json:"subtitles"`
	Audio         string   `json:"audio"` // movie / episode language version: this language first (vodaudio.go)
	Tracks        trackSel `json:"tracks"`
	// module://ID/path channel: the module's program on this server, one stream per viewer (viewer.go)
	Viewer    string     `json:"viewer"`
	ViewerKey string     `json:"viewer_key"`
	Overlay   overlayCfg `json:"overlay"` // logo on the picture (logo.go)
}

// halted: a 24/7 channel stopped from the panel stays off until Start (a stopped on-demand channel is just idle)
func (c Content) halted() bool { return c.Stopped && c.AlwaysOn }

// a created channel plays its whole item list as one source
const playlistSrc = "playlist:"

// srcList: what this node pulls, in order
func (c Content) srcList() []string {
	own := c.Sources
	if c.Type == "created" {
		own = []string{playlistSrc}
	}
	if c.Relay == "" {
		return own
	}
	if c.RelayFallback {
		return append([]string{c.Relay}, own...)
	}
	return []string{c.Relay}
}

// SrcPath: how one source is fetched: direct (Proxy "") or by a proxy, with the proxies taking over when it fails
type SrcPath struct {
	Proxy string   `json:"proxy"`
	Alts  []string `json:"alts"`
}

// srcCfg: the relay to the parent server never goes through the source proxy nor uses the source headers; a source with
// its own proxy setting (Edit stream > Sources: direct, a proxy or a proxy group) uses it, only while it is the one played
func (c Content) srcCfg(src string) Content {
	if src == c.Relay && c.Relay != "" {
		c.Proxy, c.UserAgent, c.Headers = "", "NexPanel-Relay/"+engineVersion, ""
		if c.RelayPin != "" {
			c.Proxy = linkProxy + c.RelayPin
		}
		return c
	}
	if i := slices.Index(c.Sources, src); i >= 0 && i < len(c.SourcePaths) && c.SourcePaths[i] != nil {
		c.Proxy, c.ProxyAlts = c.SourcePaths[i].Proxy, c.SourcePaths[i].Alts
	}
	c.SourcePaths = nil // resolved: a copy for one source (its Sources may be cut down to it) applies it once
	return c
}

// srcProxies: the proxy of each source (what makes a playing channel restart when it changes)
func (c Content) srcProxies() string {
	var b strings.Builder
	for _, p := range c.SourcePaths {
		if p == nil {
			b.WriteString("-\n")
		} else {
			b.WriteString(p.Proxy + "\n")
		}
	}
	return b.String()
}

func (c Content) srcName(idx int) string {
	if c.Relay == "" {
		return fmt.Sprintf("source %d", idx+1)
	}
	if idx == 0 {
		return "parent server"
	}
	return fmt.Sprintf("source %d", idx)
}

type AuthResult struct {
	ConnID      string    `json:"conn_id"`
	LineID      int64     `json:"line_id"`
	Content     Content   `json:"content"`
	Redirect    string    `json:"redirect"`
	NoCache     bool      `json:"no_cache"`
	Direct      string    `json:"direct"` // direct source: the player goes to the source URL itself
	RedirectTLS string    `json:"redirect_tls"`
	Close       []string  `json:"close"`   // older connections of the line replaced by this one (zapping on a full line)
	Replace     []string  `json:"replace"` // the ones of another device: closed after their card (replaceConns)
	Restreamer  bool      `json:"restreamer,omitempty"`
	Preview     bool      `json:"preview,omitempty"` // the panel's quick preview (a web browser plays it)
	Renew       *renewReq `json:"renew,omitempty"`   // subscription ending soon: the reseller's renewal card (renewal.go)
}

type httpErr struct {
	code int
	msg  string
	// too many connections at the main of a cluster: the load balancer that shows its video or card (signed)
	status, redirect, redirectTLS string
}

func (e *httpErr) Error() string { return e.msg }

func panelPost(path string, body, out any) error {
	b, _ := json.Marshal(body)
	req, _ := http.NewRequest("POST", panelLinkAddr()+path, bytes.NewReader(b))
	req.Header.Set("X-Np-Key", curKey())
	req.Header.Set("Content-Type", "application/json")
	return doPanel(req, out)
}

func panelGet(path string, out any) error {
	req, _ := http.NewRequest("GET", panelLinkAddr()+path, nil)
	req.Header.Set("X-Np-Key", curKey())
	return doPanel(req, out)
}

func panelDown(err error) bool {
	var he *httpErr
	return errors.As(err, &he) && he.code == 503 && he.msg == "panel unavailable"
}

// panelRetry: API and pages proxied to the panel wait while it restarts (connection refused), instead of a 502
type panelRetry struct{ base http.RoundTripper }

func (t panelRetry) RoundTrip(r *http.Request) (*http.Response, error) {
	end := time.Now().Add(12 * time.Second)
	for {
		resp, err := t.base.RoundTrip(r)
		var oe *net.OpError
		if err == nil || !errors.As(err, &oe) || oe.Op != "dial" || (r.Body != nil && r.Body != http.NoBody) || time.Now().After(end) {
			return resp, err
		}
		select {
		case <-r.Context().Done():
			return nil, err
		case <-time.After(300 * time.Millisecond):
		}
	}
}

func doPanel(req *http.Request, out any) error {
	resp, err := panelHTTP(panelClient).Do(req)
	if err != nil {
		return &httpErr{code: 503, msg: "panel unavailable"}
	}
	defer resp.Body.Close()
	if resp.StatusCode < 500 {
		panelSeen.Store(time.Now().Unix())
	}
	data, _ := io.ReadAll(io.LimitReader(resp.Body, 8<<20))
	if resp.StatusCode != 200 {
		var e struct {
			Error       string `json:"error"`
			Status      string `json:"status"`
			Redirect    string `json:"redirect"`
			RedirectTLS string `json:"redirect_tls"`
		}
		json.Unmarshal(data, &e)
		return &httpErr{code: resp.StatusCode, msg: e.Error, status: e.Status, redirect: e.Redirect, redirectTLS: e.RedirectTLS}
	}
	if out != nil {
		return json.Unmarshal(data, out)
	}
	return nil
}

// short-lived cache so HLS playlist reloads and VOD range requests don't hit the panel each time
type authEntry struct {
	res *AuthResult
	exp time.Time
}

var (
	authMu    sync.Mutex
	authCache = map[string]authEntry{}
)

func authorize(user, pass, typ string, id int64, ip, ua, fmtx string, via int64) (*AuthResult, error) {
	return authorizeSlot(user, pass, typ, id, ip, ua, fmtx, via, 0)
}

// slot: a device's second live MPEG-TS stream of the same channel is its own connection (tsSlotTake)
func authorizeSlot(user, pass, typ string, id int64, ip, ua, fmtx string, via int64, slot int) (*AuthResult, error) {
	res, err := authorize1(user, pass, typ, id, ip, ua, fmtx, via, slot)
	if err == nil && res != nil && res.Restreamer {
		noteRestreamer(ip)
	}
	return res, err
}

func authorize1(user, pass, typ string, id int64, ip, ua, fmtx string, via int64, slot int) (*AuthResult, error) {
	// load balancer: decided on the local copy (no round trip to the main server); the panel is asked only for what
	// the copy cannot settle, and while it is unreachable the local answer stands
	// a server behind proxies sends a direct viewer to the panel, which hands out one of its proxies (anti-block: only the
	// viewers of the countries its proxies take, and the lines forced through a proxy)
	if isLB && (via != 0 || (!hiddenFor(ip) && !forcedProxy(user))) {
		res, err, ok := localAuthorize(user, pass, typ, id, ip, ua, fmtx, slot)
		if ok {
			return res, err
		}
		if !wsUp.Load() {
			return askPanelBriefly(user, pass, typ, id, ip, ua, fmtx, via, slot, err)
		}
	}
	return remoteAuthorize(user, pass, typ, id, ip, ua, fmtx, via, slot)
}

func remoteAuthorize(user, pass, typ string, id int64, ip, ua, fmtx string, via int64, slot int) (*AuthResult, error) {
	k := strings.Join([]string{user, pass, typ, fmt.Sprint(id), ip, ua, fmtx, fmt.Sprint(via), strconv.Itoa(slot)}, "|")
	authMu.Lock()
	if e, ok := authCache[k]; ok && time.Now().Before(e.exp) {
		authMu.Unlock()
		if !connKilled(e.res.ConnID) {
			return e.res, nil
		}
		authMu.Lock()
		delete(authCache, k)
	}
	authMu.Unlock()
	var res AuthResult
	cc, _ := geo(ip)
	asn, isp := geoISP(ip)
	body := map[string]any{"user": user, "pass": pass, "type": typ, "id": id, "ip": ip, "ua": ua, "fmt": fmtx, "node": nodeID, "cc": cc, "via": via, "asn": asn, "isp": isp, "net": netKind(asn), "slot": slot}
	err := panelPost("/internal/authorize", body, &res)
	// the panel restarts (update): the viewer waits a few seconds instead of an error
	for end := time.Now().Add(12 * time.Second); panelDown(err) && time.Now().Before(end); {
		time.Sleep(300 * time.Millisecond)
		err = panelPost("/internal/authorize", body, &res)
	}
	if err != nil {
		return nil, err
	}
	if len(res.Close) > 0 {
		closeConns(res.Close)
	}
	replaceConns(res.Replace)
	// a viewer sent to another server reconnects through here when that server fails: a short memory, emptied at once
	// when the panel reports a server out of rotation (lb_down), so it is never sent back to a dead load balancer
	ttl := 20 * time.Second
	if res.Redirect != "" {
		ttl = 5 * time.Second
	}
	// a SOCKS5 port takes one viewer: every request gets its own
	if res.NoCache {
		return &res, nil
	}
	authMu.Lock()
	authCache[k] = authEntry{&res, time.Now().Add(ttl)}
	if len(authCache) > 50000 {
		for kk, e := range authCache {
			if time.Now().After(e.exp) {
				delete(authCache, kk)
			}
		}
	}
	authMu.Unlock()
	return &res, nil
}

// closed viewers (replaced by a newer connection of their line, killed): one coming back asks the panel again, even once
// its closed connection is forgotten here, so the line's screens are counted again (else both places keep playing)
func authForget(ids []string) {
	if len(ids) == 0 {
		return
	}
	gone := make(map[string]bool, len(ids))
	for _, id := range ids {
		gone[id] = true
	}
	authMu.Lock()
	defer authMu.Unlock()
	for k, e := range authCache {
		if gone[e.res.ConnID] {
			delete(authCache, k)
		}
	}
}

// a load balancer or proxy left the rotation: forget the viewers sent there
func dropRedirects() {
	authMu.Lock()
	defer authMu.Unlock()
	for k, e := range authCache {
		if e.res.Redirect != "" {
			delete(authCache, k)
		}
	}
}

func authFail(w http.ResponseWriter, r *http.Request, who authWho, err error, fmtx string) {
	clientRefused(r, who, err)
	var he *httpErr
	if k := videoFor(err); k != "" && fmtx != "" {
		if errors.As(err, &he) && he.status != "" && k == "connections" {
			base := he.redirect
			if he.redirectTLS != "" && (r.TLS != nil || r.Header.Get("X-Forwarded-Proto") == "https") {
				base = he.redirectTLS
			}
			http.Redirect(w, r, base+"/nexstatus/"+he.status+"."+fmtx, http.StatusFound)
			return
		}
		if serveVideo(w, r, k, fmtx) {
			return
		}
	}
	if errors.As(err, &he) {
		http.Error(w, he.msg, he.code)
		return
	}
	http.Error(w, "error", 500)
}

var errNoStream = errors.New("stream not found")

func streamCfg(id int64) (Content, error) {
	var c Content
	if err := panelGet(fmt.Sprintf("/internal/stream/%d", id), &c); err != nil {
		return c, err
	}
	if c.ID == 0 {
		return c, errNoStream
	}
	return c, nil
}

func streamEvent(id int64, level, msg string) {
	go panelPost("/internal/stream_event", map[string]any{"id": id, "level": level, "message": msg}, nil)
}

// settings from the panel
type Settings struct {
	IdleTimeout    int    `json:"idle_timeout_s"`
	LogoMaxCores   int    `json:"logo_max_cores"`    // transcode: cores per channel, 0 = automatic (half of the server's)
	LogoMaxHeight  int    `json:"logo_max_height"`   // and the height it makes a taller picture (576)
	LogoCPUStop    int    `json:"logo_cpu_stop_pct"` // server CPU at which logos stop (85)
	ReconnDelay    int    `json:"reconnect_delay_s"`
	ReconnTries    int    `json:"reconnect_attempts"`
	StallTimeout   int    `json:"stall_timeout_s"`
	DefaultUA      string `json:"default_user_agent"`
	DashBuffer     int    `json:"dash_buffer_s"` // DASH live (Custom profile): downloaded ahead, and played as far behind the live edge
	DashDelay      int    `json:"-"`             // the delay of the profile (latency.go)
	HLSSegment     int    `json:"hls_segment_s"`
	HLSList        int    `json:"hls_list_size"`
	OnDemandWait   int    `json:"on_demand_wait_s"`
	Prebuffer      int    `json:"client_prebuffer_s"`
	PriorityBackup bool   `json:"priority_backup"`
	AutoKickHours  int    `json:"user_auto_kick_hours"`
	Cloudflare     bool   `json:"cloudflare"`
	// Settings > Integrations > Reverse proxies (like Nginx set_real_ip_from / real_ip_header, recursive)
	TrustedProxies string `json:"trusted_proxies"`
	RealIPHeader   string `json:"real_ip_header"` // "auto": X-Forwarded-For, else X-Real-IP, CF-Connecting-IP, True-Client-IP
	trustNets      []*net.IPNet
	FloodLimit     int    `json:"flood_limit"`
	FloodSeconds   int    `json:"flood_seconds"`
	FloodExclude   string `json:"flood_ips_exclude"`
	Timezone       string `json:"timezone"`
	ArchiveStopPct int    `json:"archive_stop_disk_pct"`
	// reconnection: retry interval once every source failed (0 = reconnect_delay_s), instant reconnect after a drop, source 1 check interval
	DownRetry     int   `json:"down_retry_s"`
	FastReconnect *bool `json:"fast_reconnect"`
	PrimaryCheck  int   `json:"primary_check_s"`
	BackupStay    *bool `json:"backup_stay_watched"` // source 1 back: switch only once nobody watches (nil = on)
	HLSNative     *bool `json:"hls_read_native"`     // HLS sources read at the pace they play, like XC VM (nil = on, hlspace.go)
	// ClearKey channels: a slow segment is asked a second time on another connection (off by default: twice the bandwidth)
	HedgeClearKey *bool             `json:"dash_hedge_clearkey"`
	ProxySwitch   bool              `json:"dash_proxy_switch"`   // pathhealth.go: late segments / failing proxies may go by the other proxies of the group
	ProxyFailover bool              `json:"dash_proxy_failover"` // pathhealth.go: only a proxy that fails (cannot reach the source) gives way to its group
	ProxyNames    map[string]string `json:"proxy_names"`         // outage.go: the proxies' names, by the first 16 hex of the sha256 of their address
	// DASH buffer health manager: observe (default) | on | off
	BufferHealth string `json:"dash_buffer_health"`
	// memory manager (memmgr.go): RAM of the channels at most (0 = no limit, measured only)
	MemLimitMB int `json:"stream_mem_limit_mb"`
	// latency.go: "" (dash_buffer_s / client_prebuffer_s as set), stability, balanced, low, auto
	LatencyProfile string `json:"latency_profile"`
	AheadS         int    `json:"-"`            // read-ahead of the profile (0: readAhead)
	Adaptive       bool   `json:"mem_adaptive"` // memmgr.go: standby of unwatched channels, rings sized to the bitrate
	// local authorization on load balancers
	CaseSensitive    bool `json:"case_sensitive_line"`
	NoEmptyUA        bool `json:"disallow_empty_user_agents"`
	DisableTS        bool `json:"disable_ts"`
	DisableHLS       bool `json:"disable_hls"`
	No2ndIP          bool `json:"disallow_2nd_ip_con"`
	AuthFloodLimit   int  `json:"auth_flood_limit"`
	AuthFloodSeconds int  `json:"auth_flood_seconds"`
	BanMinutes       int  `json:"ban_minutes"`
	// security center: attack blocking on every public request; trusted = our servers + never-block lists (panel-made)
	WafEnabled     bool   `json:"waf_enabled"`
	WafMode        string `json:"waf_mode"`
	WafBanMinutes  int    `json:"waf_ban_minutes"`
	WafSQLi        bool   `json:"waf_sqli"`
	WafXSS         bool   `json:"waf_xss"`
	WafTraversal   bool   `json:"waf_traversal"`
	WafCmd         bool   `json:"waf_cmd"`
	WafScanners    bool   `json:"waf_scanners"`
	WafProbes      bool   `json:"waf_probes"`
	Waf404Limit    int    `json:"waf_404_limit"`
	WafDeniedLimit int    `json:"waf_denied_limit"`
	WafPermAttacks int    `json:"waf_perm_attacks"` // new attacks while blocked before a permanent ban (0 = never)
	WafPermLogins  int    `json:"waf_perm_logins"`  // new logins within 30 s while blocked after a brute force (0 = never)
	WafSSH         bool   `json:"waf_ssh"`          // SSH brute force (the nexguard service reads the SSH logins)
	SSHBfUsers     int    `json:"ssh_bf_users"`     // different usernames within the window
	SSHBfFails     int    `json:"ssh_bf_fails"`     // failed logins within the window
	SSHBfFast      int    `json:"ssh_bf_fast"`      // failed logins within 15 s
	SSHBfWindow    int    `json:"ssh_bf_window"`    // seconds
	SSHPermTries   int    `json:"ssh_perm_tries"`   // new SSH connections within 30 s while blocked before a permanent ban
	WafTrusted     string `json:"waf_trusted"`
	WafSoft        string `json:"waf_soft"` // IPs an admin signed in from: checked and logged, never blocked
	// status videos: which are on, and the version of the admin's own clips
	Videos   map[string]bool    `json:"status_videos"`
	Cards    map[string]cardDef `json:"status_cards"` // the admin's card instead of the video, per status
	Brand    string             `json:"service_name"`
	VideoVer map[string]int64   `json:"status_video_ver"`
	// restreamer lines: several IPs, no anti-flood, no auto-kick, their own prebuffer
	RsMultiIP      bool             `json:"restreamer_multi_ip"`
	RsNoFlood      bool             `json:"restreamer_no_flood"`
	RsNoKick       bool             `json:"restreamer_no_kick"`
	RsOwnPrebuf    bool             `json:"restreamer_own_prebuffer"`
	RsPrebuffer    int              `json:"restreamer_prebuffer_s"`
	RsTS           bool             `json:"disable_ts_allow_restream"`
	ExpDays        int              `json:"expiring_video_days"`
	RenewVer       map[string]int64 `json:"renewal_card_ver"` // resellers with a renewal card on -> its version
	MaxVod         int              `json:"max_vod_conns"`
	ClientLogsDays int              `json:"keep_client_logs_days"` // Logs > Client logs kept that long, 0: none
	ABRApps        string           `json:"abr_apps"`              // apps (part of the user agent, one per line) getting every quality
	RsHLS          bool             `json:"disable_hls_allow_restream"`
	// one IP per line by subnet / only up to N connections, ISP lock switch, allowed countries, hosting / VPN networks blocked
	SubnetMatch  bool   `json:"ip_subnet_match"`
	No2ndMax     int    `json:"disallow_2nd_ip_max"`
	IspLock      *bool  `json:"enable_isp_lock"`
	AllowCC      string `json:"allow_countries"`
	CountryFirst bool   `json:"county_override_1st"` // XC VM "Override country with first connection"
	BlockHosting bool   `json:"block_streaming_servers"`
	BlockVPN     bool   `json:"block_proxies"`
	// servers whose SSL is turned off in Servers > Domain & SSL
	SSLOff []int64 `json:"ssl_off_nodes"`
	// certificates of the servers with an encrypted link (server id -> SHA-256), for the relays between them
	LinkPins map[string]string `json:"link_pins"`
	// Settings > Load balancing, like XC VM: heartbeat interval, viewers admitted while the main server is unreachable
	HeartbeatS       int    `json:"lb_heartbeat_s"`
	OfflineAdmission string `json:"lb_offline_admission"`
	PartitionHours   int    `json:"lb_partition_tolerance_h"`
}

var (
	setMu sync.RWMutex
	set   = Settings{IdleTimeout: 60, ReconnDelay: 3, ReconnTries: 3, StallTimeout: 15, DefaultUA: "VLC/3.0.21 LibVLC/3.0.21", DashBuffer: 30, DashDelay: 30, AheadS: 30, HLSSegment: 4,
		HLSList: 6, OnDemandWait: 20, Prebuffer: 10, PriorityBackup: true, FloodSeconds: 2, ArchiveStopPct: 90, PrimaryCheck: 60, CaseSensitive: true, AuthFloodLimit: 10, AuthFloodSeconds: 60, BanMinutes: 15}
)

func loadSettings() {
	var s Settings
	if err := panelGet("/internal/settings", &s); err == nil {
		panelSettings(s)
	}
}

func applySettings(s Settings) {
	{
		setMu.Lock()
		set.CaseSensitive, set.NoEmptyUA, set.DisableTS, set.DisableHLS, set.No2ndIP = s.CaseSensitive, s.NoEmptyUA, s.DisableTS, s.DisableHLS, s.No2ndIP
		set.AuthFloodLimit, set.AuthFloodSeconds, set.BanMinutes = max(0, s.AuthFloodLimit), max(10, s.AuthFloodSeconds), max(1, s.BanMinutes)
		if s.IdleTimeout > 0 {
			set.IdleTimeout = s.IdleTimeout
		}
		if s.ReconnDelay > 0 {
			set.ReconnDelay = s.ReconnDelay
		}
		if s.ReconnTries > 0 {
			set.ReconnTries = s.ReconnTries
		}
		if s.StallTimeout > 0 {
			set.StallTimeout = s.StallTimeout
		}
		if s.DefaultUA != "" {
			set.DefaultUA = s.DefaultUA
		}
		if s.DashBuffer > 0 {
			set.DashBuffer = min(max(s.DashBuffer, 6), 120)
		}
		if s.HLSSegment > 0 {
			set.HLSSegment = s.HLSSegment
		}
		if s.HLSList >= 3 {
			set.HLSList = min(s.HLSList, 30)
		}
		if s.OnDemandWait > 0 {
			set.OnDemandWait = s.OnDemandWait
		}
		set.Prebuffer = max(0, s.Prebuffer)
		set.LatencyProfile = s.LatencyProfile
		applyProfile(&set)
		set.PriorityBackup = s.PriorityBackup
		set.AutoKickHours = max(0, s.AutoKickHours)
		set.Cloudflare = s.Cloudflare
		set.TrustedProxies, set.RealIPHeader, set.trustNets = s.TrustedProxies, s.RealIPHeader, trustList(s.TrustedProxies)
		set.FloodLimit = max(0, s.FloodLimit)
		set.FloodSeconds = max(1, s.FloodSeconds)
		set.FloodExclude = s.FloodExclude
		set.WafEnabled, set.WafMode, set.WafBanMinutes, set.WafTrusted = s.WafEnabled, s.WafMode, max(1, s.WafBanMinutes), s.WafTrusted
		set.WafSoft = s.WafSoft
		set.WafSQLi, set.WafXSS, set.WafTraversal, set.WafCmd, set.WafScanners, set.WafProbes = s.WafSQLi, s.WafXSS, s.WafTraversal, s.WafCmd, s.WafScanners, s.WafProbes
		set.Waf404Limit, set.WafDeniedLimit = max(0, s.Waf404Limit), max(0, s.WafDeniedLimit)
		set.WafPermAttacks, set.WafPermLogins = max(0, s.WafPermAttacks), max(0, s.WafPermLogins)
		set.WafSSH, set.SSHBfUsers, set.SSHBfFails, set.SSHBfFast = s.WafSSH, max(0, s.SSHBfUsers), max(0, s.SSHBfFails), max(0, s.SSHBfFast)
		set.SSHBfWindow, set.SSHPermTries = max(60, s.SSHBfWindow), max(0, s.SSHPermTries)
		set.Timezone = s.Timezone
		set.Videos = s.Videos
		set.Cards, set.Brand = s.Cards, s.Brand
		if fmt.Sprint(set.VideoVer) != fmt.Sprint(s.VideoVer) {
			set.VideoVer = s.VideoVer
			go syncClips(s.VideoVer)
		}
		if s.ArchiveStopPct > 0 {
			set.ArchiveStopPct = min(s.ArchiveStopPct, 99)
		}
		set.RsMultiIP, set.RsNoFlood, set.RsNoKick, set.RsOwnPrebuf = s.RsMultiIP, s.RsNoFlood, s.RsNoKick, s.RsOwnPrebuf
		set.RsPrebuffer = max(0, s.RsPrebuffer)
		set.RsTS, set.RsHLS = s.RsTS, s.RsHLS
		set.ExpDays, set.MaxVod, set.RenewVer = s.ExpDays, s.MaxVod, s.RenewVer
		set.ClientLogsDays = max(0, s.ClientLogsDays)
		set.ABRApps = s.ABRApps
		set.SubnetMatch, set.No2ndMax, set.IspLock = s.SubnetMatch, max(0, s.No2ndMax), s.IspLock
		set.AllowCC, set.BlockHosting, set.BlockVPN = s.AllowCC, s.BlockHosting, s.BlockVPN
		set.CountryFirst = s.CountryFirst
		set.DownRetry = max(0, s.DownRetry)
		set.FastReconnect, set.HedgeClearKey, set.ProxySwitch, set.ProxyFailover = s.FastReconnect, s.HedgeClearKey, s.ProxySwitch, s.ProxyFailover
		set.BackupStay = s.BackupStay
		set.HLSNative = s.HLSNative
		set.BufferHealth = s.BufferHealth
		set.MemLimitMB, set.Adaptive = max(0, s.MemLimitMB), s.Adaptive
		set.SSLOff, set.LinkPins = s.SSLOff, s.LinkPins
		set.HeartbeatS, set.OfflineAdmission, set.PartitionHours = s.HeartbeatS, s.OfflineAdmission, max(0, s.PartitionHours)
		set.PrimaryCheck = 60
		if s.PrimaryCheck > 0 {
			set.PrimaryCheck = max(10, s.PrimaryCheck)
		}
		setMu.Unlock()
	}
	renewWake()
}

func (s Settings) fastReconnect() bool { return s.FastReconnect == nil || *s.FastReconnect }
func (s Settings) backupStay() bool    { return s.BackupStay == nil || *s.BackupStay }
func (s Settings) hlsNative() bool     { return s.HLSNative == nil || *s.HLSNative }

// on unless Settings turns it off (1.2.145: a duplicate only for a segment at risk, by another proxy of its group, half the bytes at most)
func (s Settings) hedgeClearKey() bool { return s.HedgeClearKey == nil || *s.HedgeClearKey }

func (s Settings) ispLock() bool { return s.IspLock == nil || *s.IspLock }

// one IP per line at a time, for this line (restreamers may be exempt, and lines above N connections)
func (s Settings) no2nd(l *rLine) bool {
	return s.No2ndIP && !(l.Rs && s.RsMultiIP) && (s.No2ndMax <= 0 || l.Max <= s.No2ndMax)
}

// Settings > Security > Allowed countries (empty = all); unknown country = allowed
func (s Settings) ccAllowed(cc string) bool {
	if cc == "" || strings.TrimSpace(s.AllowCC) == "" {
		return true
	}
	for _, x := range strings.FieldsFunc(s.AllowCC, func(r rune) bool { return r == ',' || r == ' ' || r == ';' || r == '\n' }) {
		if strings.EqualFold(x, cc) {
			return true
		}
	}
	return false
}

// Settings > Security > Block hosting servers / VPNs (restreamer lines are not affected)
func (s Settings) netBlocked(kind string) string {
	switch {
	case kind == "hosting" && s.BlockHosting:
		return "connections from servers are not allowed"
	case kind == "vpn" && s.BlockVPN:
		return "VPN and proxy connections are not allowed"
	}
	return ""
}

func cfg() Settings {
	setMu.RLock()
	defer setMu.RUnlock()
	return set
}

// settings come with the panel's pushes; read again every 30 s without the websocket, and every 10 min anyway
// (the pinned certificates of new encrypted links become due with time, not with a change)
func settingsLoop() {
	n := 0
	for range time.Tick(30 * time.Second) {
		if n++; !wsUp.Load() || n%20 == 0 {
			loadSettings()
		}
	}
}

// upstream HTTP clients: one transport per proxy for one-off requests, one per proxy and channel for what a channel pulls
var (
	trMu sync.Mutex
	trs  = map[string]*http.Client{}
	jars = map[string]*cookiejar.Jar{} // a channel's cookies: kept when its tunnel is renewed, dropped when it stops
)

func client(proxy string) *http.Client { return chanClient(proxy, 0) }

func trKey(proxy string, id int64) string {
	if id == 0 || strings.HasPrefix(proxy, linkProxy) {
		return proxy // the links between our servers stay shared
	}
	return proxy + "\x00" + strconv.FormatInt(id, 10)
}

// chanClient: the upstream client of channel id, on its own connections like a player or one ffmpeg per channel: a
// slow or lossy connection holds only its channel (shared, HTTP/2 put every channel of a proxy on one TCP connection:
// one lost packet stalled them all). id 0: the client shared by one-off requests
func chanClient(proxy string, id int64) *http.Client {
	k := trKey(proxy, id)
	trMu.Lock()
	defer trMu.Unlock()
	if c, ok := trs[k]; ok {
		return c
	}
	if pin, ok := strings.CutPrefix(proxy, linkProxy); ok {
		c := &http.Client{Transport: linkTransport(pin)}
		trs[k] = c
		return c
	}
	// dead links are found in seconds (TCP keepalive, HTTP/2 pings) instead of waiting for a read timeout
	tr := &http.Transport{
		DialContext:           (&net.Dialer{Timeout: 10 * time.Second, KeepAlive: 15 * time.Second, Control: guardDial}).DialContext,
		ForceAttemptHTTP2:     true,
		MaxIdleConns:          1024,
		MaxIdleConnsPerHost:   64,
		IdleConnTimeout:       90 * time.Second,
		ResponseHeaderTimeout: 20 * time.Second,
		TLSHandshakeTimeout:   10 * time.Second,
		ExpectContinueTimeout: time.Second,
		DisableCompression:    true,
		// a connection with nothing received for 5 s is pinged, closed without an answer 5 s later (Chromium: 10 s)
		HTTP2: &http.HTTP2Config{SendPingTimeout: 5 * time.Second, PingTimeout: 5 * time.Second, WriteByteTimeout: 10 * time.Second},
	}
	if proxy != "" {
		if u, err := url.Parse(proxy); err == nil {
			tr.Proxy = http.ProxyURL(u)
		}
	}
	c := &http.Client{Transport: tr}
	if id != 0 {
		// the provider's session cookies (Set-Cookie with the playlist, a CDN token...) sent back like players do
		if jars[k] == nil {
			jars[k], _ = cookiejar.New(nil)
		}
		c.Jar = jars[k]
	}
	trs[k] = c
	return c
}

// dropClients: the channel stopped: its connections close
func dropClients(id int64) {
	suf := trKey("", id)
	var old []*http.Client
	trMu.Lock()
	for k, c := range trs {
		if strings.HasSuffix(k, suf) {
			old = append(old, c)
			delete(trs, k)
			delete(renewedAt, k)
		}
	}
	for k := range jars {
		if strings.HasSuffix(k, suf) {
			delete(jars, k)
		}
	}
	trMu.Unlock()
	for _, c := range old {
		c.CloseIdleConnections()
	}
}

// tunnelRenew: at most one new tunnel per channel and path that often
const tunnelRenew = 45 * time.Second

var renewedAt = map[string]time.Time{} // under trMu

// renewTunnel: new requests by this proxy (or direct) take fresh connections from now on, while those in flight finish
// on the old ones (make before break: nothing cut); the old connections close once idle
func renewTunnel(proxy string, id int64) bool {
	if strings.HasPrefix(proxy, linkProxy) {
		return false
	}
	k := trKey(proxy, id)
	trMu.Lock()
	old, ok := trs[k]
	if !ok || time.Since(renewedAt[k]) < tunnelRenew {
		trMu.Unlock()
		return false
	}
	delete(trs, k)
	renewedAt[k] = time.Now()
	trMu.Unlock()
	go func() {
		for range 3 {
			time.Sleep(time.Minute)
			old.CloseIdleConnections()
		}
	}()
	return true
}

func newUpstreamReq(method, u string, c *Content) (*http.Request, error) {
	req, err := http.NewRequest(method, u, nil)
	if err != nil {
		return nil, err
	}
	ua := c.UserAgent
	if ua == "" {
		ua = cfg().DefaultUA
	}
	req.Header.Set("User-Agent", ua)
	for _, l := range strings.Split(c.Headers, "\n") {
		if k, v, ok := strings.Cut(l, ":"); ok && strings.TrimSpace(k) != "" {
			req.Header.Set(strings.TrimSpace(k), strings.TrimSpace(v))
		}
	}
	return req, nil
}

var panelDownUntil atomic.Int64

// link down: the panel may still answer over HTTP (just added line, content of another server); wait 3 s at most,
// and after a failure use the local answer for 15 s without asking
func askPanelBriefly(user, pass, typ string, id int64, ip, ua, fmtx string, via int64, slot int, local error) (*AuthResult, error) {
	if time.Now().Unix() < panelDownUntil.Load() {
		return nil, local
	}
	type out struct {
		r *AuthResult
		e error
	}
	ch := make(chan out, 1)
	go func() {
		r, e := remoteAuthorize(user, pass, typ, id, ip, ua, fmtx, via, slot)
		ch <- out{r, e}
	}()
	select {
	case o := <-ch:
		var he *httpErr
		if o.e != nil && (!errors.As(o.e, &he) || he.code == 503) {
			panelDownUntil.Store(time.Now().Unix() + 15)
			return nil, local
		}
		return o.r, o.e
	case <-time.After(3 * time.Second):
		panelDownUntil.Store(time.Now().Unix() + 15)
		return nil, local
	}
}

// redirectTo: same protocol as the viewer (HTTPS only when the target server has a certificate)
func redirectTo(r *http.Request, res *AuthResult) string {
	if res.RedirectTLS != "" && (r.TLS != nil || r.Header.Get("X-Forwarded-Proto") == "https") {
		return res.RedirectTLS
	}
	return res.Redirect
}
