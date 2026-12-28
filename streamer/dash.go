package main

import (
	"context"
	"encoding/binary"
	"encoding/xml"
	"errors"
	"fmt"
	"hash/fnv"
	"io"
	"math"
	"net/http"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

// ---- MPD model ----

type mpdS struct {
	T *int64 `xml:"t,attr"`
	D int64  `xml:"d,attr"`
	R int    `xml:"r,attr"`
}

type mpdTmpl struct {
	Media          string `xml:"media,attr"`
	Initialization string `xml:"initialization,attr"`
	Timescale      string `xml:"timescale,attr"`
	StartNumber    string `xml:"startNumber,attr"`
	Duration       string `xml:"duration,attr"`
	PTO            string `xml:"presentationTimeOffset,attr"`
	Timeline       *struct {
		S []mpdS `xml:"S"`
	} `xml:"SegmentTimeline"`
}

type mpdSegBase struct {
	IndexRange string `xml:"indexRange,attr"`
	Timescale  string `xml:"timescale,attr"`
	PTO        string `xml:"presentationTimeOffset,attr"`
	Init       *struct {
		Range string `xml:"range,attr"`
	} `xml:"Initialization"`
}

type mpdRep struct {
	ID        string      `xml:"id,attr"`
	SegBase   *mpdSegBase `xml:"SegmentBase"`
	Bandwidth int         `xml:"bandwidth,attr"`
	Width     int         `xml:"width,attr"`
	Height    int         `xml:"height,attr"`
	Codecs    string      `xml:"codecs,attr"`
	MimeType  string      `xml:"mimeType,attr"`
	FrameRate string      `xml:"frameRate,attr"`
	BaseURL   []string    `xml:"BaseURL"`
	Tmpl      *mpdTmpl    `xml:"SegmentTemplate"`
}

type mpdAS struct {
	ID          string   `xml:"id,attr"`
	ContentType string   `xml:"contentType,attr"`
	MimeType    string   `xml:"mimeType,attr"`
	Lang        string   `xml:"lang,attr"`
	Codecs      string   `xml:"codecs,attr"`
	Label       string   `xml:"label,attr"`
	BaseURL     []string `xml:"BaseURL"`
	Tmpl        *mpdTmpl `xml:"SegmentTemplate"`
	Reps        []mpdRep `xml:"Representation"`
	Roles       []struct {
		Value string `xml:"value,attr"`
	} `xml:"Role"`
	Labels    []string  `xml:"Label"`
	FrameRate string    `xml:"frameRate,attr"`
	Props     []mpdProp `xml:"EssentialProperty"`
}

type mpdProp struct {
	Scheme string `xml:"schemeIdUri,attr"`
}

// trickPlay: an adaptation set for fast forward / thumbnails (DASH-IF trick mode, or under 5 frames/s), which players
// never play as the picture
func trickPlay(as *mpdAS, rp *mpdRep) bool {
	for _, p := range as.Props {
		if strings.Contains(strings.ToLower(p.Scheme), "trickmode") {
			return true
		}
	}
	f := parseFPS(firstNonEmpty(rp.FrameRate, as.FrameRate))
	return f > 0 && f < 5
}

// parseFPS: "25", "30000/1001", "1/2" -> frames per second (0 when unknown)
func parseFPS(s string) float64 {
	n, d, ok := strings.Cut(strings.TrimSpace(s), "/")
	a, err := strconv.ParseFloat(n, 64)
	if err != nil || a <= 0 {
		return 0
	}
	if !ok {
		return a
	}
	b, err := strconv.ParseFloat(d, 64)
	if err != nil || b <= 0 {
		return 0
	}
	return a / b
}

type mpdPeriod struct {
	ID       string   `xml:"id,attr"`
	Start    string   `xml:"start,attr"`
	Duration string   `xml:"duration,attr"`
	BaseURL  []string `xml:"BaseURL"`
	Tmpl     *mpdTmpl `xml:"SegmentTemplate"`
	AS       []mpdAS  `xml:"AdaptationSet"`
}

type mpdDoc struct {
	Type      string      `xml:"type,attr"`
	AST       string      `xml:"availabilityStartTime,attr"`
	MinUpdate string      `xml:"minimumUpdatePeriod,attr"`
	Delay     string      `xml:"suggestedPresentationDelay,attr"`
	TSBD      string      `xml:"timeShiftBufferDepth,attr"`
	UTC       []mpdUTC    `xml:"UTCTiming"`
	Duration  string      `xml:"mediaPresentationDuration,attr"`
	BaseURL   []string    `xml:"BaseURL"`
	Location  []string    `xml:"Location"`
	Periods   []mpdPeriod `xml:"Period"`
}

// mpdUTC: the source's reference clock (DASH-IF: a live MPD should carry one)
type mpdUTC struct {
	Scheme string `xml:"schemeIdUri,attr"`
	Value  string `xml:"value,attr"`
}

var isoDur = regexp.MustCompile(`^P(?:(\d+(?:\.\d+)?)Y)?(?:(\d+(?:\.\d+)?)M)?(?:(\d+(?:\.\d+)?)D)?(?:T(?:(\d+(?:\.\d+)?)H)?(?:(\d+(?:\.\d+)?)M)?(?:(\d+(?:\.\d+)?)S)?)?$`)

// parseDur: xs:duration in seconds; years and months as dash.js counts them (365 and 30 days), e.g. P0Y0M0DT0H0M2.000S
func parseDur(s string) float64 {
	m := isoDur.FindStringSubmatch(strings.TrimSpace(s))
	if m == nil {
		return 0
	}
	f := func(i int) float64 { v, _ := strconv.ParseFloat(m[i], 64); return v }
	return f(1)*365*86400 + f(2)*30*86400 + f(3)*86400 + f(4)*3600 + f(5)*60 + f(6)
}

// ---- resolved representation + its segments ----

type dashSeg struct {
	t   int64 // rep timescale
	d   int64
	num int64
	rng string // byte range (SegmentBase / sidx)
}

func asRole(as *mpdAS) string {
	for _, r := range as.Roles {
		if r.Value != "" && r.Value != "main" {
			return r.Value
		}
	}
	return ""
}

type dashRep struct {
	key      string // "<as index>/<rep id>"
	kind     string // video | audio | text
	id       string
	bw       int
	width    int
	height   int
	codecs   string
	fps      float64
	lang     string
	label    string
	role     string
	ts       uint32
	pto      int64
	pstart   float64 // period start (s)
	pend     float64 // period end (s): next period start, +Inf for an open live period
	initURL  string
	mediaTpl string
	base     string
	segs     []dashSeg
	idxRange string // SegmentBase: sidx byte range, init byte range
	initRng  string
}

func atoiDef(s string, d int64) int64 {
	if v, err := strconv.ParseInt(strings.TrimSpace(s), 10, 64); err == nil {
		return v
	}
	return d
}

func mergeTmpl(ts ...*mpdTmpl) mpdTmpl {
	var r mpdTmpl
	for _, t := range ts {
		if t == nil {
			continue
		}
		if t.Media != "" {
			r.Media = t.Media
		}
		if t.Initialization != "" {
			r.Initialization = t.Initialization
		}
		if t.Timescale != "" {
			r.Timescale = t.Timescale
		}
		if t.StartNumber != "" {
			r.StartNumber = t.StartNumber
		}
		if t.Duration != "" {
			r.Duration = t.Duration
		}
		if t.PTO != "" {
			r.PTO = t.PTO
		}
		if t.Timeline != nil {
			r.Timeline = t.Timeline
		}
	}
	return r
}

func joinBase(base string, list []string) string {
	if len(list) > 0 && strings.TrimSpace(list[0]) != "" {
		return resolve(base, strings.TrimSpace(list[0]))
	}
	return base
}

var tplVar = regexp.MustCompile(`\$(RepresentationID|Number|Time|Bandwidth)(%0(\d+)d)?\$`)

func fillTpl(t string, r *dashRep, s dashSeg) string {
	out := tplVar.ReplaceAllStringFunc(t, func(v string) string {
		m := tplVar.FindStringSubmatch(v)
		var val string
		switch m[1] {
		case "RepresentationID":
			return r.id
		case "Number":
			val = strconv.FormatInt(s.num, 10)
		case "Time":
			val = strconv.FormatInt(s.t, 10)
		case "Bandwidth":
			val = strconv.Itoa(r.bw)
		}
		if m[3] != "" {
			w, _ := strconv.Atoi(m[3])
			for len(val) < w {
				val = "0" + val
			}
		}
		return val
	})
	return strings.ReplaceAll(out, "$$", "$")
}

func (r *dashRep) segURL(s dashSeg) string {
	if r.mediaTpl == "" {
		return r.base
	}
	return resolve(r.base, fillTpl(r.mediaTpl, r, s))
}

func (r *dashRep) initU() string {
	if r.mediaTpl == "" {
		return r.base
	}
	return resolve(r.base, fillTpl(r.initURL, r, dashSeg{}))
}

// segKey / initKey: what identifies a file of the source in the caches: the same path on another CDN edge is the same file
func (r *dashRep) segKey(s dashSeg) string { return srcKey(r.segURL(s)) + "#" + s.rng }
func (r *dashRep) initKey() string         { return srcKey(r.initU()) }

// srcKey: a URL without its scheme and host
func srcKey(u string) string {
	if i := strings.Index(u, "://"); i >= 0 {
		if j := strings.IndexByte(u[i+3:], '/'); j >= 0 {
			return u[i+3+j:]
		}
	}
	return u
}

// seconds on the presentation timeline
func (r *dashRep) sec(t int64) float64 { return r.pstart + float64(t-r.pto)/float64(r.ts) }

func asKind(as *mpdAS, rep *mpdRep) string {
	s := strings.ToLower(as.ContentType + " " + as.MimeType + " " + rep.MimeType)
	switch {
	case strings.Contains(s, "video"):
		return "video"
	case strings.Contains(s, "audio"):
		return "audio"
	case strings.Contains(s, "text") || strings.Contains(s, "application/mp4") || strings.Contains(s, "ttml") || strings.Contains(s, "vtt"):
		return "text"
	}
	c := strings.ToLower(rep.Codecs + as.Codecs)
	switch {
	case strings.HasPrefix(c, "avc") || strings.HasPrefix(c, "hvc") || strings.HasPrefix(c, "hev"):
		return "video"
	case strings.HasPrefix(c, "mp4a") || strings.HasPrefix(c, "ac-3") || strings.HasPrefix(c, "ec-3"):
		return "audio"
	case strings.HasPrefix(c, "wvtt") || strings.HasPrefix(c, "stpp"):
		return "text"
	}
	return ""
}

// dashPeriod: one Period of the MPD (a programme or an SSAI ad break) with its own representations
type dashPeriod struct {
	id         string
	start, end float64 // seconds on the presentation timeline; end = next period start (+Inf: open live period)
	reps       []*dashRep
}

// buildReps resolves the last period of the MPD (track lists of the panel)
func buildReps(doc *mpdDoc, mpdURL string, now time.Time) ([]*dashRep, error) {
	ps, err := buildPeriods(doc, mpdURL, now)
	if err != nil {
		return nil, err
	}
	return ps[len(ps)-1].reps, nil
}

// buildPeriods resolves every period: an SSAI live stream alternates programme and ad periods, each with its own
// representations, timescale, offset, init segment and numbering
func buildPeriods(doc *mpdDoc, mpdURL string, now time.Time) ([]dashPeriod, error) {
	if len(doc.Periods) == 0 {
		return nil, errors.New("MPD has no period")
	}
	ast, _ := parseXSDate(doc.AST) // without a zone: UTC, as dash.js reads it
	live := doc.Type == "dynamic"
	total := parseDur(doc.Duration)
	starts := make([]float64, len(doc.Periods))
	for i, p := range doc.Periods {
		switch {
		case strings.TrimSpace(p.Start) != "":
			starts[i] = parseDur(p.Start)
		case i > 0 && strings.TrimSpace(doc.Periods[i-1].Duration) != "":
			starts[i] = starts[i-1] + parseDur(doc.Periods[i-1].Duration)
		case i > 0:
			starts[i] = starts[i-1]
		}
	}
	out := make([]dashPeriod, 0, len(doc.Periods))
	for i := range doc.Periods {
		p := &doc.Periods[i]
		end := math.Inf(1)
		switch {
		case i+1 < len(doc.Periods) && starts[i+1] > starts[i]:
			end = starts[i+1]
		case strings.TrimSpace(p.Duration) != "":
			end = starts[i] + parseDur(p.Duration)
		case !live && total > 0:
			end = total
		}
		base := joinBase(joinBase(mpdURL, doc.BaseURL), p.BaseURL)
		out = append(out, dashPeriod{id: p.ID, start: starts[i], end: end, reps: periodReps(p, base, starts[i], end, ast, now, live, total)})
	}
	if tsbd := parseDur(doc.TSBD); live && tsbd > 0 && !ast.IsZero() {
		// DASH-IF: a live segment is there for timeShiftBufferDepth after its end, older ones may be gone
		from := now.Sub(ast).Seconds() - tsbd
		for _, p := range out {
			for _, r := range p.reps {
				k := 0
				for k < len(r.segs) && r.sec(r.segs[k].t+r.segs[k].d) < from {
					k++
				}
				r.segs = r.segs[k:]
			}
		}
	}
	return out, nil
}

func periodReps(p *mpdPeriod, base string, pstart, pend float64, ast, now time.Time, live bool, total float64) []*dashRep {
	closed := !math.IsInf(pend, 1)
	var reps []*dashRep
	plain := false // trick play sets are left out when the period has another video
	for ai := range p.AS {
		for ri := range p.AS[ai].Reps {
			plain = plain || asKind(&p.AS[ai], &p.AS[ai].Reps[ri]) == "video" && !trickPlay(&p.AS[ai], &p.AS[ai].Reps[ri])
		}
	}
	for ai := range p.AS {
		as := &p.AS[ai]
		ab := joinBase(base, as.BaseURL)
		for ri := range as.Reps {
			rp := &as.Reps[ri]
			kind := asKind(as, rp)
			if kind == "" || kind == "video" && plain && trickPlay(as, rp) {
				continue
			}
			t := mergeTmpl(p.Tmpl, as.Tmpl, rp.Tmpl)
			if t.Media == "" && rp.SegBase != nil && rp.SegBase.IndexRange != "" {
				r := &dashRep{key: fmt.Sprintf("%d/%s", ai, rp.ID), kind: kind, id: rp.ID, bw: rp.Bandwidth, width: rp.Width, height: rp.Height,
					codecs: firstNonEmpty(rp.Codecs, as.Codecs), lang: as.Lang, label: firstNonEmpty(as.Label, strings.Join(as.Labels, " ")), role: asRole(as),
					ts: uint32(atoiDef(rp.SegBase.Timescale, 1)), pto: atoiDef(rp.SegBase.PTO, 0), pstart: pstart, pend: pend, base: joinBase(ab, rp.BaseURL),
					idxRange: rp.SegBase.IndexRange}
				if rp.SegBase.Init != nil {
					r.initRng = rp.SegBase.Init.Range
				}
				reps = append(reps, r)
				continue
			}
			if t.Media == "" {
				continue
			}
			r := &dashRep{key: fmt.Sprintf("%d/%s", ai, rp.ID), kind: kind, id: rp.ID, bw: rp.Bandwidth, width: rp.Width, height: rp.Height,
				codecs: firstNonEmpty(rp.Codecs, as.Codecs), lang: as.Lang, label: firstNonEmpty(as.Label, strings.Join(as.Labels, " ")), role: asRole(as),
				ts: uint32(atoiDef(t.Timescale, 1)), pto: atoiDef(t.PTO, 0), pstart: pstart, pend: pend, initURL: t.Initialization, mediaTpl: t.Media,
				base: joinBase(ab, rp.BaseURL), fps: parseFPS(firstNonEmpty(rp.FrameRate, as.FrameRate))}
			if r.ts == 0 {
				r.ts = 1
			}
			start := atoiDef(t.StartNumber, 1)
			// media time reached by the live edge, or by the period end
			nowT := r.pto + int64((now.Sub(ast).Seconds()-pstart)*float64(r.ts))
			if !live {
				nowT = r.pto + int64((total-pstart)*float64(r.ts))
			}
			if closed {
				nowT = min(nowT, r.pto+int64(math.Ceil((pend-pstart)*float64(r.ts))))
			}
			switch {
			case t.Timeline != nil:
				var cur int64
				num := start
				for i, s := range t.Timeline.S {
					if s.T != nil {
						cur = *s.T
					}
					rep := s.R
					if rep < 0 {
						end := nowT
						if i+1 < len(t.Timeline.S) && t.Timeline.S[i+1].T != nil {
							end = *t.Timeline.S[i+1].T
						}
						if s.D > 0 {
							rep = int((end-cur)/s.D) - 1
						}
					}
					for k := 0; k <= rep && s.D > 0; k++ {
						r.segs = append(r.segs, dashSeg{t: cur, d: s.D, num: num})
						cur += s.D
						num++
					}
				}
			default:
				d := atoiDef(t.Duration, 0)
				if d <= 0 {
					continue
				}
				segDur := float64(d) / float64(r.ts)
				var first, last int64
				switch {
				case live && (!closed || now.Sub(ast).Seconds() < pend):
					// available once complete
					el := now.Sub(ast).Seconds() - pstart
					if closed {
						el = math.Min(el, pend-pstart)
					}
					last = start + int64(math.Floor(el/segDur)) - 1
					first = max(start, last-int64(math.Max(30, 60/segDur)))
				case closed:
					// past period: every segment up to its end (the last one may be cut by the period end)
					last = start + int64(math.Ceil((pend-pstart)/segDur-1e-6)) - 1
					first = max(start, last-int64(math.Max(30, 60/segDur)))
				default:
					first, last = start, start+int64(math.Ceil((total-pstart)/segDur))-1
				}
				for n := first; n <= last; n++ {
					r.segs = append(r.segs, dashSeg{t: r.pto + (n-start)*d, d: d, num: n})
				}
			}
			reps = append(reps, r)
		}
	}
	return reps
}

func firstNonEmpty(a ...string) string {
	for _, s := range a {
		if strings.TrimSpace(s) != "" {
			return strings.TrimSpace(s)
		}
	}
	return ""
}

// ---- session: MPD state + init/segment cache, shared by the TS pull and the HLS output ----

type dashSession struct {
	mu         sync.Mutex
	cpu        atomic.Int64    // ns spent decrypting / parsing its segments (the channel's CPU, Hub.meter)
	srcRefused *refusal        // the channel's (Hub.refused)
	srcIn      *atomic.Int64   // the channel's (Hub.inAt): when media bytes last came
	pin        string          // the path this session goes by (a proxy of the group), set before it starts (backup.go)
	ctx        context.Context // the pull: downloads started ahead or by HLS viewers stop with it
	url        string
	c          Content
	vq         atomic.Pointer[string] // video quality changed while playing (setVideo)
	keys       *keySet
	doc        *mpdDoc
	reps       []*dashRep   // last period
	periods    []dashPeriod // every period, in order
	fetched    time.Time
	live       bool
	clockOff   time.Duration // source clock minus local clock (UTCTiming of the MPD, else HTTP Date of the manifest)
	docSum     uint64        // hash of the manifest body d.doc was parsed from
	utcAt      time.Time     // UTCTiming last read (refresh goroutine only)
	utcOff     time.Duration
	utcOK      bool
	mpdAt      string        // where the source redirected the manifest: asked there at the next refreshes (refresh goroutine only)
	gen        int           // one per manifest refresh
	upd        chan struct{} // closed at each refresh
	lines      map[string][]piece
	linesGen   int
	edge       float64 // last media time listed (s) and when it last moved
	edgeAt     time.Time
	inits      map[string]*initEntry
	cache      map[string]*segEntry
	sidx       map[string][]dashSeg
	onKID      func(kid [16]byte, track string)
	played     atomic.Bool          // a segment played: refused / missing segments are asked again (late CDN edge, token turn)
	slots      chan struct{}        // downloads in flight for this channel
	uslots     chan struct{}        // 2 more for segments a player waits for (and those the buffer health manager rushes)
	parting    map[string]*segEntry // what was downloaded fine when the session ended (sweeper), for the next connection
	segDone    chan struct{}        // a media download ended (cap 1)
	// duplicate downloads (dashtl.go hedged): bytes saved up for them, one in flight
	hedgeMu    sync.Mutex
	hedgeBytes int64
	hedging    atomic.Bool
	lat        latRing         // how long this channel's segments take: its own "slow" threshold
	alts       func() []string // the other proxies of its group (pathhealth.go), as the panel sends them now
	altRefused atomic.Bool     // the source refused another exit: own proxy only
	cacheBytes atomic.Int64    // RAM of the segments kept (sweepLocked)
	// HLS renditions (dashhls.go): one conversion per segment, shared by every viewer; kept while HLS playlists list them
	rend     map[string]*rendEntry
	rendN    atomic.Int64         // their RAM
	hlsAt    atomic.Int64         // last media playlist served (unix ms)
	capMs    atomic.Int64         // read-ahead cap of the memory manager (memmgr.go), 0: none
	failed   map[string]time.Time // segments whose last download failed (buffer health), under mu
	delayS   atomic.Int32         // the pull's delay (latency.go)
	hlsWin   atomic.Int64         // what it lists + what players may still ask (ms)
	st       dashStats
	refused  map[float64]time.Time        // ad breaks (period start) the ad server refuses: the programme under them plays
	fillReal map[string]map[int64]dashSeg // programme segments under those breaks, on their real time (by init, number)
	refusals int                          // ad breaks refused so far, under mu (buffer health tells what changed)
	refits   int                          // programme under a break moved to its real time so far, under mu
	// adaptive quality (abr.go)
	steps       []qStep // d.mu
	vqPrev      string  // d.mu: the video quality before the last setVideo, played up to vqFrom (90 kHz)
	vqFrom      int64
	bw          bwEst
	vfail       map[string]time.Time // d.mu: video qualities whose download failed lately (rep key)
	abrOn       atomic.Bool
	abrSwitches atomic.Int64
	abrPlay     atomic.Value
	// every quality for restreamers (dashhls.go): the qualities they played lately (d.mu), converted ahead
	rsSeen map[string]rsUse
	rsRun  bool
}

type rsUse struct {
	s  slot
	at time.Time
}

// dashStats: how hard the source made us work (shown in the channel stats)
type dashStats struct {
	retried, hedged, skipped, held, filled, silenceMs, periods, evicted atomic.Int64
	rebuffered, renewed                                                 atomic.Int64 // output ran dry and went on where it stopped / new tunnels opened
	segOK, segFailed, bytesIn                                           atomic.Int64 // downloads of media segments (instrumentation)
	reqFailed                                                           atomic.Int64 // failed requests of media segments (each try)
	lastFail                                                            atomic.Pointer[reqFail]
}

// reqFail: the last failed request of a segment: by which proxy, why (outage.go)
type reqFail struct{ via, err string }

type initEntry struct {
	tracks map[uint32]*mp4Track
	err    error
	done   chan struct{}
	at     time.Time
	fails  int // refused so many times in a row
}

type segEntry struct {
	data  []byte // raw media segment
	err   error
	done  chan struct{}
	at    time.Time
	used  time.Time // last handed to the TS pull or a viewer
	again time.Time // asked again to play later (the same file in the next ad break): kept as if new
	// when it must play (downloaded ahead: later), closed when a player waits for it
	need     atomic.Int64
	urgent   chan struct{}
	wakeOnce sync.Once
	rushC    chan struct{} // closed by the buffer health manager: the reserved download places, its play time unchanged
	rushOnce sync.Once
	// still being asked again: failures so far, since when, and the last error
	fails     atomic.Int32
	failSince atomic.Int64
	rep       atomic.Pointer[dashRep] // a video segment's quality (adaptive quality: bandwidth estimate, failures)
	got       atomic.Int64            // bytes received so far
	stop      context.CancelFunc      // cancels its download
	dropped   atomic.Bool             // let go by adaptive quality going down (not a failure)
	lastErr   atomic.Value
	src       atomic.Pointer[string] // its address in the newest manifest: asked there at the next try
	// its samples, parsed and decrypted once in data itself, shared read-only by the TS pull and the HLS renditions
	decMu  sync.Mutex
	decTr  *mp4Track
	decSS  []mp4Sample
	decErr error
}

// decode: the segment's samples; the first reader parses and decrypts them in place (one AES pass for the whole
// server), the others get the same samples. Without the key nothing is written: asked again once it is known.
func (e *segEntry) decode(tracks map[uint32]*mp4Track, ks *keySet) (*mp4Track, []mp4Sample, error) {
	e.decMu.Lock()
	defer e.decMu.Unlock()
	if e.decSS != nil || e.decErr != nil {
		return e.decTr, e.decSS, e.decErr
	}
	all, err := parseFragment(e.data, tracks)
	if err != nil {
		e.decErr = err
		return nil, nil, err
	}
	for id, ss := range all {
		tr := tracks[id]
		if err := decryptInPlace(tr, ks, ss); err != nil {
			return nil, nil, err
		}
		e.decTr, e.decSS = tr, ss
		return tr, ss, nil
	}
	e.decErr = errors.New("empty segment")
	return nil, nil, e.decErr
}

// wake: a player waits for this segment now
func (e *segEntry) wake() {
	e.wakeOnce.Do(func() {
		if now := time.Now().UnixNano(); e.need.Load() > now {
			e.need.Store(now)
		}
		close(e.urgent)
	})
}

func (e *segEntry) rush() {
	if e.rushC != nil {
		e.rushOnce.Do(func() { close(e.rushC) })
	}
}

func (e *segEntry) needAt() time.Time {
	if e == nil {
		return time.Now()
	}
	return time.Unix(0, e.need.Load())
}

// hedgeAt: the earliest moment a duplicate may leave: `slow` after the first request, and for a segment downloaded ahead
// only once its play time is 2 x slow away (one that has time to spare is never asked twice)
func (e *segEntry) hedgeAt(t0 time.Time, slow time.Duration) time.Time {
	at := t0.Add(slow)
	if g := e.needAt().Add(-2 * slow); e != nil && g.After(at) {
		at = g
	}
	return at
}

// errDead: the source has refused this segment for a while (read ahead since well before its time): not waited for
var errDead = errors.New("refused for a while")

func (e *segEntry) fail(err error) {
	if e.fails.Add(1) == 1 {
		e.failSince.Store(time.Now().UnixNano())
	}
	e.lastErr.Store(errVal{err}) // one concrete type: atomic.Value refuses mixed types
}

type errVal struct{ error }

func (e *segEntry) dead() error {
	if e.fails.Load() < 3 || time.Since(time.Unix(0, e.failSince.Load())) < 10*time.Second {
		return nil
	}
	v, _ := e.lastErr.Load().(errVal)
	if httpCode(v.error) == 0 && !hardErr(v.error) {
		return nil // network trouble (timeouts, resets), not a refusal: still asked again and waited for like any download
	}
	return fmt.Errorf("%w: %w", errDead, v.error)
}

func newDashSession(u string, c Content) *dashSession {
	return &dashSession{ctx: context.Background(), url: u, c: c, keys: parseKeys(c.DRMKeys), srcRefused: &refusal{}, srcIn: &atomic.Int64{}, upd: make(chan struct{}), lines: map[string][]piece{}, slots: make(chan struct{}, 8), uslots: make(chan struct{}, 2), segDone: make(chan struct{}, 1), hedgeBytes: hedgeStart,
		inits: map[string]*initEntry{}, cache: map[string]*segEntry{}, sidx: map[string][]dashSeg{}, rend: map[string]*rendEntry{}}
}

func (d *dashSession) get(ctx context.Context, u string, limit int64) ([]byte, string, error) {
	return d.getRange(ctx, u, "", limit)
}

func (d *dashSession) getRange(ctx context.Context, u, rng string, limit int64) ([]byte, string, error) {
	req, err := newUpstreamReq("GET", u, &d.c)
	if err != nil {
		return nil, "", err
	}
	if rng != "" {
		req.Header.Set("Range", "bytes="+rng)
	}
	rctx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	p := d.primaryPath()
	resp, err := chanClient(p, d.c.ID).Do(req.WithContext(rctx))
	if err != nil {
		d.pathResult(p, err, 0)
		return nil, "", shortErr(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 && resp.StatusCode != 206 {
		se := newStatusErr(resp)
		d.pathResult(p, se, 0)
		return nil, "", se
	}
	b, err := readBody(resp, limit)
	return b, resp.Request.URL.String(), err
}

// SegmentBase (on-demand profile): segments = sidx references, fetched by byte range
func (d *dashSession) loadSidx(ctx context.Context, r *dashRep) {
	k := srcKey(r.base) + "#" + r.idxRange
	d.mu.Lock()
	segs, ok := d.sidx[k]
	d.mu.Unlock()
	if !ok {
		b, _, err := d.getRange(ctx, r.base, r.idxRange, 4<<20)
		if err != nil {
			return
		}
		start := atoiDef(strings.SplitN(r.idxRange, "-", 2)[0], 0)
		boxes(b, func(t string, p []byte, off int) error {
			if t != "sidx" || len(p) < 28 {
				return nil
			}
			i := 12
			ts := int64(u32(p, 8))
			var ept, first int64
			if p[0] == 0 {
				ept, first = int64(u32(p, i)), int64(u32(p, i+4))
				i += 8
			} else {
				ept, first = int64(binary.BigEndian.Uint64(p[i:])), int64(binary.BigEndian.Uint64(p[i+8:]))
				i += 16
			}
			n := u16(p, i+2)
			i += 4
			pos := start + int64(off) + int64(len(p)) + 8 + first
			if len(p)+8 > 0xFFFFFFFF {
				pos += 8
			}
			t0 := ept
			for k := 0; k < n && i+12 <= len(p); k++ {
				size := int64(u32(p, i) & 0x7fffffff)
				dur := int64(u32(p, i+4))
				segs = append(segs, dashSeg{t: t0, d: dur, num: int64(k + 1), rng: fmt.Sprintf("%d-%d", pos, pos+size-1)})
				pos += size
				t0 += dur
				i += 12
			}
			if ts > 0 {
				r.ts = uint32(ts)
			}
			return nil
		})
		d.mu.Lock()
		d.sidx[k] = segs
		d.mu.Unlock()
	}
	r.segs = segs
}

func (d *dashSession) refresh(ctx context.Context) error {
	b, final, date, err := d.fetchManifest(ctx)
	if err != nil {
		d.srcRefused.note(err)
		return fmt.Errorf("manifest: %w", err)
	}
	// an unchanged manifest is not parsed again (big SSAI manifests: XML is most of the refresh cost); its
	// segment lists are still rebuilt for the time now ($Number$ templates follow the clock)
	sum := fnv.New64a()
	sum.Write(b)
	h := sum.Sum64()
	d.mu.Lock()
	doc, same := d.doc, d.docSum == h && d.doc != nil
	d.mu.Unlock()
	if !same {
		doc = &mpdDoc{}
		if err := xml.Unmarshal(b, doc); err != nil {
			return fmt.Errorf("manifest: %v", err)
		}
	}
	off := d.clockOffset(date)
	if u, ok := d.utcOffset(ctx, doc, final); ok {
		off = u
	}
	ps, err := buildPeriods(doc, final, time.Now().Add(off))
	if err != nil {
		return err
	}
	// the MPD names its next address (Location, like dash.js / Shaka / ExoPlayer): refreshed there, at the source's
	// address again once refused (fetchManifest)
	if len(doc.Location) > 0 {
		if loc := strings.TrimSpace(doc.Location[0]); loc != "" {
			d.mpdAt = resolve(final, loc)
		}
	}
	edge := 0.0
	for _, p := range ps {
		for _, r := range p.reps {
			if r.idxRange != "" {
				d.loadSidx(ctx, r)
			}
			if n := len(r.segs); n > 0 && r.kind != "text" {
				edge = math.Max(edge, math.Min(r.sec(r.segs[n-1].t+r.segs[n-1].d), p.end))
			}
		}
	}
	d.mu.Lock()
	d.doc, d.docSum, d.periods, d.reps, d.fetched, d.live, d.clockOff = doc, h, ps, ps[len(ps)-1].reps, time.Now(), doc.Type == "dynamic", off
	d.gen++
	if edge > d.edge+0.001 || edge < d.edge-120 || d.edgeAt.IsZero() {
		d.edge, d.edgeAt = edge, time.Now()
	}
	close(d.upd)
	d.upd = make(chan struct{})
	d.mu.Unlock()
	return nil
}

// fetchManifest also reads the source clock (Date), like players do when the MPD has no UTCTiming. After a redirect
// the next refreshes ask the redirected address (DASH-IF IOP 3.2.15.3, like ExoPlayer and Shaka): a load
// balancer sending each request to another CDN edge would change every segment URL; it fails -> the source's address
func (d *dashSession) fetchManifest(ctx context.Context) ([]byte, string, string, error) {
	var date string
	down := ""
	get := func(u string) ([]byte, string, error) {
		req, err := newUpstreamReq("GET", u, &d.c)
		if err != nil {
			return nil, "", err
		}
		rctx, cancel := context.WithTimeout(ctx, 20*time.Second)
		defer cancel()
		p := d.primaryPath()
		if p == down {
			if alt, ok := bestPath(d.pathsOf(), p); ok {
				p = alt // its proxy failed a moment ago: the next try by another of its group
			}
		}
		resp, err := chanClient(p, d.c.ID).Do(req.WithContext(rctx))
		if err != nil {
			if proxyDown(err) {
				down = p
			}
			d.pathResult(p, err, 0)
			return nil, "", shortErr(err)
		}
		defer resp.Body.Close()
		if resp.StatusCode != 200 {
			se := newStatusErr(resp)
			d.pathResult(p, se, 0)
			return nil, "", se
		}
		date = resp.Header.Get("Date")
		b, err := readBody(resp, 16<<20)
		return b, resp.Request.URL.String(), err
	}
	if d.mpdAt != "" {
		if b, final, err := get(d.mpdAt); err == nil {
			d.mpdAt = final
			return b, final, date, nil
		}
		d.mpdAt = ""
	}
	b, final, err := getRetry(ctx, get, d.url)
	if err == nil && final != d.url {
		d.mpdAt = final
	}
	return b, final, date, err
}

// utcOffset: the source clock from the MPD's UTCTiming, like dash.js / Shaka / ExoPlayer, read again every
// 10 min: http-xsdate / http-iso (GET -> a time), http-head (HEAD -> Date), direct (the time in the MPD)
func (d *dashSession) utcOffset(ctx context.Context, doc *mpdDoc, base string) (time.Duration, bool) {
	if len(doc.UTC) == 0 {
		return 0, false
	}
	if !d.utcAt.IsZero() && time.Since(d.utcAt) < 10*time.Minute {
		return d.utcOff, d.utcOK
	}
	d.utcAt = time.Now()
	for pass := 0; pass < 2; pass++ { // a time server first, the time written in the MPD only without one
		for _, u := range doc.UTC {
			sch := strings.TrimSpace(u.Scheme)
			direct := strings.HasPrefix(sch, "urn:mpeg:dash:utc:direct:")
			if direct != (pass == 1) {
				continue
			}
			for _, v := range strings.Fields(u.Value) {
				t0 := time.Now()
				var t time.Time
				var err error
				switch {
				case direct:
					t, err = parseXSDate(u.Value)
				case strings.HasPrefix(sch, "urn:mpeg:dash:utc:http-xsdate:"), strings.HasPrefix(sch, "urn:mpeg:dash:utc:http-iso:"):
					t, err = d.utcGet(ctx, "GET", resolveRef(base, v))
				case strings.HasPrefix(sch, "urn:mpeg:dash:utc:http-head:"):
					t, err = d.utcGet(ctx, "HEAD", resolveRef(base, v))
				default:
					err = errors.New("scheme not supported")
				}
				if err != nil {
					if direct {
						break
					}
					continue
				}
				off := t.Sub(t0.Add(time.Since(t0) / 2))
				if off.Abs() < 200*time.Millisecond {
					off = 0
				}
				d.utcOff, d.utcOK = off.Round(10*time.Millisecond), true
				return d.utcOff, true
			}
		}
	}
	d.utcOK = false
	return 0, false
}

func (d *dashSession) utcGet(ctx context.Context, method, u string) (time.Time, error) {
	req, err := newUpstreamReq(method, u, &d.c)
	if err != nil {
		return time.Time{}, err
	}
	rctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	resp, err := chanClient(d.primaryPath(), d.c.ID).Do(req.WithContext(rctx))
	if err != nil {
		return time.Time{}, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return time.Time{}, newStatusErr(resp)
	}
	if method == "HEAD" {
		return http.ParseTime(resp.Header.Get("Date"))
	}
	b, err := readBody(resp, 1<<10)
	if err != nil {
		return time.Time{}, err
	}
	return parseXSDate(string(b))
}

// parseXSDate: xs:dateTime / ISO 8601 as time servers write it (with or without zone, fraction, quotes)
func parseXSDate(s string) (time.Time, error) {
	s = strings.Trim(strings.TrimSpace(s), `"`)
	for _, f := range []string{time.RFC3339Nano, "2006-01-02T15:04:05.999999999", "2006-01-02T15:04:05.999999999Z0700"} {
		if t, err := time.Parse(f, s); err == nil {
			return t, nil
		}
	}
	return http.ParseTime(s)
}

func resolveRef(base, ref string) string {
	b, err := url.Parse(base)
	if err != nil {
		return ref
	}
	r, err := url.Parse(ref)
	if err != nil {
		return ref
	}
	return b.ResolveReference(r).String()
}

// clockOffset: source clock - local clock, ignored under 1.5 s (Date has a 1 s resolution)
func (d *dashSession) clockOffset(date string) time.Duration {
	t, err := http.ParseTime(date)
	if err != nil {
		return d.clockOff
	}
	off := t.Add(500 * time.Millisecond).Sub(time.Now())
	if off.Abs() < 1500*time.Millisecond {
		return 0
	}
	if (off - d.clockOff).Abs() < time.Second {
		return d.clockOff
	}
	return off.Round(100 * time.Millisecond)
}

func (d *dashSession) updateEvery() time.Duration {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.doc == nil {
		return 2 * time.Second
	}
	u := math.Min(math.Max(parseDur(d.doc.MinUpdate), 2), 10)
	dl := float64(dashDelay())
	if x := d.delayS.Load(); x > 0 {
		dl = float64(x)
	}
	if d.live && dl >= 20 {
		u = math.Max(u, math.Min(6, dl/6)) // 60 s behind the live edge: what is needed is listed long before, a refresh every 6 s is plenty
	}
	return time.Duration(u * float64(time.Second))
}

func (d *dashSession) snapshot() []*dashRep {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.reps
}

func (d *dashSession) rep(key string) *dashRep {
	for _, r := range d.snapshot() {
		if r.key == key {
			return r
		}
	}
	return nil
}

// initTracks: the init segment of r, downloaded once (kept across reconnects of the source) on the session's context. A caller
// whose segment is due stops waiting, never the download: like dash.js / Shaka an init gets the retries and the duplicate of a
// segment, and only a refusal of the source (401 / 403 / 404 ...) twice in a row makes it dead (an ad break the ad server refuses)
func (d *dashSession) initTracks(ctx context.Context, r *dashRep) (map[uint32]*mp4Track, error) {
	u := r.initKey()
	d.mu.Lock()
	e, ok := d.inits[u]
	if ok && e.err != nil && time.Since(e.at) > initRetry {
		ok = false // failed a moment ago: asked again now
	}
	if !ok {
		budget := initBudget
		ne := &initEntry{done: make(chan struct{})}
		if e != nil && e.err != nil {
			ne.fails = e.fails
			if e.fails > 0 {
				budget = 2 * time.Second // already refused: asked again briefly
			}
		}
		e = ne
		if len(d.inits) > 256 {
			for k, v := range d.inits {
				if !v.at.IsZero() && time.Since(v.at) > 10*time.Minute {
					delete(d.inits, k)
				}
			}
		}
		d.inits[u] = e
		go d.loadInit(e, r, budget)
	}
	d.mu.Unlock()
	select {
	case <-e.done:
		return e.tracks, e.err
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

const (
	initBudget = 20 * time.Second // like a segment's longest budget, asked again meanwhile
	initRetry  = 3 * time.Second
)

func (d *dashSession) loadInit(e *initEntry, r *dashRep, budget time.Duration) {
	b, err := d.load(d.ctx, r.initU(), r.initRng, nil, budget, 3*time.Second)
	var tracks map[uint32]*mp4Track
	if err == nil {
		tracks, err = parseInit(b)
	}
	for _, t := range tracks {
		if t.enc != nil && d.onKID != nil {
			d.onKID(t.enc.kid, trackLabel(r.kind, r.lang))
		}
	}
	if err == nil && r.kind != "text" {
		for _, t := range tracks {
			if t.lang == "" {
				t.lang = iso639(r.lang)
			}
		}
	}
	fails := e.fails
	switch {
	case err == nil:
		fails = 0
	case d.ctx.Err() != nil:
	case hardErr(err) || errors.Is(err, errDead):
		if fails++; fails >= 2 && !errors.Is(err, errDead) {
			err = fmt.Errorf("%w: %w", errDead, err) // refused again: not waited for any more
		}
	default:
		fails = 0 // slow or broken network: never dead, asked again in full
	}
	d.mu.Lock()
	e.tracks, e.err, e.at, e.fails = tracks, err, time.Now(), fails
	d.mu.Unlock()
	close(e.done)
}

// goodInits: the inits downloaded fine, kept for the next connection to the same source
func (d *dashSession) goodInits() map[string]*initEntry {
	d.mu.Lock()
	defer d.mu.Unlock()
	m := map[string]*initEntry{}
	for k, e := range d.inits {
		select {
		case <-e.done:
			if e.err == nil {
				m[k] = e
			}
		default:
		}
	}
	return m
}

// goodSegs: the media segments downloaded fine, kept for the next connection to the same source (a player keeps its
// buffer through a network error); the next session's sweeper ages them like its own
func (d *dashSession) goodSegs() map[string]*segEntry {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.parting != nil {
		return d.parting
	}
	return d.keptLocked()
}

func (d *dashSession) keptLocked() map[string]*segEntry {
	m := map[string]*segEntry{}
	for k, e := range d.cache {
		select {
		case <-e.done:
			if e.err == nil && len(e.data) > 0 {
				m[k] = e
			}
		default:
		}
	}
	return m
}

// segment: one media segment, downloaded once for the TS pull, the read-ahead and the HLS viewers
func (d *dashSession) segment(ctx context.Context, r *dashRep, s dashSeg) ([]byte, error) {
	budget, slow := segTimes(float64(s.d) / float64(max(r.ts, 1)))
	return d.load(ctx, r.segURL(s), s.rng, r, budget, slow)
}

// samples returns the decrypted samples of one segment with their track (shared: read-only for the caller)
func (d *dashSession) samples(ctx context.Context, r *dashRep, s dashSeg) (*mp4Track, []mp4Sample, error) {
	tracks, err := d.initTracks(ctx, r)
	if err != nil {
		return nil, nil, fmt.Errorf("%w: %w", errInit, err)
	}
	budget, slow := segTimes(float64(s.d) / float64(max(r.ts, 1)))
	e, err := d.entry(ctx, r.segURL(s), s.rng, r, budget, slow)
	if err != nil {
		return nil, nil, err
	}
	t0 := time.Now()
	defer func() { d.cpu.Add(int64(time.Since(t0))) }()
	return e.decode(tracks, d.keys)
}

func iso639(l string) string {
	l = strings.ToLower(strings.TrimSpace(l))
	if i := strings.IndexAny(l, "-_"); i > 0 {
		l = l[:i]
	}
	if len(l) == 3 {
		// bibliographic codes (fre, ger: Matroska files) as the terminology ones
		if t, ok := map[string]string{"fre": "fra", "ger": "deu", "dut": "nld", "chi": "zho", "cze": "ces", "gre": "ell", "per": "fas", "rum": "ron", "slo": "slk", "alb": "sqi", "arm": "hye", "baq": "eus", "geo": "kat", "ice": "isl", "mac": "mkd", "may": "msa", "bur": "mya", "tib": "bod", "wel": "cym"}[l]; ok {
			return t
		}
		return l
	}
	m := map[string]string{"fr": "fra", "en": "eng", "es": "spa", "de": "deu", "it": "ita", "pt": "por", "ar": "ara", "nl": "nld", "ru": "rus",
		"tr": "tur", "pl": "pol", "zh": "zho", "ja": "jpn", "ko": "kor", "hi": "hin", "el": "ell", "sv": "swe", "da": "dan", "no": "nor", "fi": "fin",
		"ro": "ron", "hu": "hun", "cs": "ces", "he": "heb", "fa": "fas", "uk": "ukr", "vi": "vie", "th": "tha", "id": "ind"}
	return m[l]
}

// ---- what the TS output carries: the admin's quality + audio tracks (default: best video, first audio) ----

func pickTS(reps []*dashRep, s trackSel) []*dashRep {
	var out []*dashRep
	if v := selVideo(reps, s.Video); v != nil {
		out = append(out, v)
	}
	return append(out, selAudio(reps, s.Audio)...)
}

func firstBytes(a, b []byte) []byte {
	if len(a) > 0 {
		return a
	}
	return b
}

func findRep(reps []*dashRep, key string) *dashRep {
	for _, r := range reps {
		if r.key == key {
			return r
		}
	}
	return nil
}

func appendSamples(b []muxSample, m *tsMuxer, r *dashRep, tr *mp4Track, ss []mp4Sample) []muxSample {
	st := m.stream(tr)
	if st == nil {
		return b
	}
	off := int64(math.Round(r.pstart*90000)) - to90k(r.pto, r.ts)
	for i := range ss {
		s := &ss[i]
		dts := to90k(s.dts, tr.timescale) + off
		pts := to90k(s.dts+int64(s.cto), tr.timescale) + off
		b = append(b, muxSample{st: st, pts: pts, dts: dts, data: esData(tr, s), key: s.key})
	}
	return b
}

func isDASH(src string) bool {
	u := strings.ToLower(src)
	if i := strings.IndexAny(u, "?#"); i >= 0 {
		u = u[:i]
	}
	return strings.HasSuffix(u, ".mpd") || strings.Contains(u, "/manifest(format=mpd") || strings.Contains(u, "format=mpd")
}

var _ = http.StatusOK

// readBody reads at most limit bytes, allocating once when the server sends Content-Length
func readBody(resp *http.Response, limit int64) ([]byte, error) {
	if n := resp.ContentLength; n >= 0 && n <= limit {
		b := make([]byte, n)
		_, err := io.ReadFull(resp.Body, b)
		return b, err
	}
	return io.ReadAll(io.LimitReader(resp.Body, limit))
}
