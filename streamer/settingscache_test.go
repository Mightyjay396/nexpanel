package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
	"time"
)

// builtInLike: the engine's own defaults (panel.go set) for the DASH delay, what an engine starting with the panel
// unreachable had for its channels
func builtInLike(s *Settings) {
	s.LatencyProfile, s.DashBuffer, s.DashDelay, s.AheadS, s.Prebuffer, s.StallTimeout = "", 30, 30, 30, 10, 15
}

// cleanStart: a new engine (no settings received yet, none kept in memory), its data directory in tmp
func cleanStart(t *testing.T) {
	t.Setenv("NP_ARCHIVE_DIR", filepath.Join(t.TempDir(), "archive"))
	testSettings(t, builtInLike)
	fromPanel.Store(false)
	lastSet.Store(nil)
	t.Cleanup(func() { fromPanel.Store(false); lastSet.Store(nil) })
}

// panelAt: the panel answers /internal/settings with body (nil: the panel is down)
func panelAt(t *testing.T, body []byte) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/internal/settings" {
			w.Write(body)
			return
		}
		w.Write([]byte("{}"))
	}))
	if body == nil {
		srv.Close() // connection refused, like a panel restarting
	}
	old := panelURL
	panelURL = srv.URL
	t.Cleanup(func() { panelURL = old; srv.Close() })
}

func TestSettingsKeptForAStartWithoutPanel(t *testing.T) {
	cleanStart(t)
	panelAt(t, []byte(`{"dash_buffer_s":60,"client_prebuffer_s":10,"stall_timeout_s":15}`))
	startSettings()
	if d := latencyFor(1).Delay; d != 60 {
		t.Fatalf("panel up: delay %d s, want 60", d)
	}
	st, err := os.Stat(settingsFile())
	if err != nil || st.Mode().Perm() != 0o600 {
		t.Fatalf("settings not kept on disk 0600: %v %v", err, st)
	}
	// the engine restarts with the panel down (an update restarting both): the kept settings, not the defaults
	testSettings(t, builtInLike)
	fromPanel.Store(false)
	lastSet.Store(nil)
	panelAt(t, nil)
	startSettings()
	if d := latencyFor(1).Delay; d != 60 {
		t.Fatalf("panel down, settings kept: delay %d s, want 60", d)
	}
	// once the panel answers, its settings win
	panelAt(t, []byte(`{"dash_buffer_s":45,"client_prebuffer_s":10}`))
	loadSettings()
	if d := latencyFor(1).Delay; d != 45 {
		t.Fatalf("panel back: delay %d s, want 45", d)
	}
}

func TestSettingsNothingKeptStaysOnDefaults(t *testing.T) {
	cleanStart(t)
	panelAt(t, nil)
	startSettings()
	if d := latencyFor(1).Delay; d != 30 {
		t.Fatalf("a first start without panel nor copy: delay %d s, want the built-in 30", d)
	}
}

// a load balancer whose main server moved to another port in the panel: the settings at start are asked at the saved
// address (ports.json), not the installation's one that refuses (every LB engine start used to fall on the defaults)
func TestSettingsAskedAtSavedPanelAddress(t *testing.T) {
	cleanStart(t)
	panelAt(t, nil) // the installation's address: refused
	now := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Write([]byte(`{"dash_buffer_s":60,"client_prebuffer_s":10}`))
	}))
	defer now.Close()
	b, _ := json.Marshal(savedPorts{Panel: now.URL})
	os.MkdirAll(filepath.Dir(portsFile()), 0o750)
	os.WriteFile(portsFile(), b, 0o600)
	oldNode, oldBase := nodeID, panelBase.Load()
	nodeID = 2
	defer func() { nodeID = oldNode; panelBase.Store(oldBase) }()
	useSavedPanel()
	startSettings()
	if !fromPanel.Load() || latencyFor(1).Delay != 60 {
		t.Fatalf("settings not read from the saved main address: from panel %v, delay %d s", fromPanel.Load(), latencyFor(1).Delay)
	}
}

// the handover: the new engine gets the previous one's settings before any channel starts, unless the panel's came first
func TestHandoverCarriesSettings(t *testing.T) {
	cleanStart(t)
	panelSettings(Settings{DashBuffer: 60, Prebuffer: 10, StallTimeout: 15})
	b, _ := json.Marshal(buildSnapshot())
	var snap snapshot
	if err := json.Unmarshal(b, &snap); err != nil || len(snap.Settings) == 0 {
		t.Fatalf("no settings in the snapshot: %v", err)
	}
	// the new engine: the panel restarts too (no settings yet), the copy on disk is not there either
	testSettings(t, builtInLike)
	fromPanel.Store(false)
	lastSet.Store(nil)
	os.Remove(settingsFile())
	if !keptSettings(snap.Settings, "previous engine's settings") || latencyFor(1).Delay != 60 {
		t.Fatalf("previous engine's settings not taken: delay %d s", latencyFor(1).Delay)
	}
	// the panel's settings, once there, are not replaced by a snapshot
	panelSettings(Settings{DashBuffer: 45, Prebuffer: 10})
	if keptSettings(snap.Settings, "previous engine's settings") || latencyFor(1).Delay != 45 {
		t.Fatalf("a snapshot replaced the panel's settings: delay %d s", latencyFor(1).Delay)
	}
}

// what happened on LB10 at the 13:22 update: the engine starts while the panel restarts; its DASH channel must play at
// the 60 s delay of the settings (margin to live ~50 s with a 10 s prebuffer), not the built-in 30 s
func TestDashStartsOnKeptSettings(t *testing.T) {
	if testing.Short() {
		t.Skip("real time")
	}
	cleanStart(t)
	panelSettings(Settings{DashBuffer: 60, Prebuffer: 10, StallTimeout: 15})
	testSettings(t, builtInLike)
	fromPanel.Store(false)
	lastSet.Store(nil)
	panelAt(t, nil)
	startSettings()
	o := newCencOrigin(t, 1500)
	h := perfChannel(t, o, 9811)
	waitPlaying(t, h, 20*time.Second)
	time.Sleep(3 * time.Second)
	lp := h.lat.Load()
	listed := float64(h.health().listedMs.Load()) / 1000
	t.Logf("delay %d s, margin to live %.1f s", lp.Delay, listed)
	if lp.Delay != 60 || listed < 40 {
		t.Fatalf("channel started on delay %d s, margin %.1f s: want 60 s, ~50 s", lp.Delay, listed)
	}
}
