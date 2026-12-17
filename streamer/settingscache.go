package main

import (
	"bytes"
	"encoding/json"
	"log"
	"os"
	"path/filepath"
	"sync/atomic"
)

// The settings a channel starts with are kept for its whole pull (latency.go), so an engine never starts its channels
// on the built-in defaults while the panel restarts with it (an update): the previous engine hands its settings over,
// and the last ones received are kept on disk (0600) for a start with the panel unreachable
var (
	lastSet   atomic.Pointer[[]byte] // the last settings applied, as JSON
	fromPanel atomic.Bool            // the panel's settings came since this engine started
)

// settingsFile: next to the local copy (load balancers: /var/lib/nexlb), else the panel's data directory
func settingsFile() string { return filepath.Join(filepath.Dir(replicaFile()), "settings.json") }

// panelSettings: settings from the panel, applied and kept
func panelSettings(s Settings) {
	fromPanel.Store(true)
	applySettings(s)
	b, err := json.Marshal(s)
	if err != nil {
		return
	}
	if p := lastSet.Load(); p != nil && bytes.Equal(*p, b) {
		return
	}
	lastSet.Store(&b)
	if isProxy {
		return // no channels there
	}
	if err := writeAtomic(settingsFile(), b, 0o600); err != nil {
		log.Printf("settings: not kept on disk (%v)", err)
	}
}

// keptSettings applies settings that did not come from the panel (the previous engine's, the copy on disk), unless
// the panel's came first; src says which in the log
func keptSettings(b []byte, src string) bool {
	var s Settings
	if len(b) == 0 || fromPanel.Load() || json.Unmarshal(b, &s) != nil {
		return false
	}
	applySettings(s)
	lastSet.Store(&b)
	log.Printf("settings: the panel does not answer yet, the %s are used until it does", src)
	return true
}

// startSettings: the panel's settings, else the last ones kept on disk
func startSettings() {
	loadSettings()
	if fromPanel.Load() {
		return
	}
	if b, err := os.ReadFile(settingsFile()); err == nil && keptSettings(b, "last settings kept here") {
		return
	}
	log.Printf("settings: the panel does not answer and none are kept here: built-in defaults until it answers")
}
