package main

import (
	"path/filepath"
	"strings"
)

// Local sources only ever open video / audio files outside the system and NexPanel folders: a source set to
// /etc/nexpanel/nexpanel.env, a database dump or a key is never served to a player.
var mediaExt = map[string]bool{
	".mkv": true, ".mp4": true, ".m4v": true, ".mov": true, ".avi": true, ".ts": true, ".m2ts": true, ".mts": true, ".tp": true,
	".trp": true, ".mpg": true, ".mpeg": true, ".mpe": true, ".m2v": true, ".vob": true, ".wmv": true, ".asf": true, ".flv": true,
	".webm": true, ".ogv": true, ".3gp": true, ".divx": true, ".xvid": true, ".rm": true, ".rmvb": true, ".f4v": true, ".iso": true,
	".mp3": true, ".aac": true, ".m4a": true, ".flac": true, ".wav": true, ".ogg": true, ".oga": true, ".opus": true, ".ac3": true,
	".eac3": true, ".dts": true, ".mka": true, ".wma": true, ".m3u8": true, ".strm": false,
}

var deniedDirs = []string{"/etc", "/root", "/proc", "/sys", "/dev", "/boot", "/run", "/var/lib/postgresql", "/var/lib/redis",
	"/var/backups", "/var/lib/nexpanel/backups", "/opt/nexpanel/backups", "/opt/nexpanel/panel", "/opt/nexpanel/engine"}

// mediaFile: the real path of a local source, false when it is not a media file or lies in a protected folder
func mediaFile(src string) (string, bool) {
	p := filepath.Clean(strings.TrimPrefix(src, "file://"))
	if !filepath.IsAbs(p) {
		return "", false
	}
	if r, err := filepath.EvalSymlinks(p); err == nil {
		p = r
	}
	if !mediaExt[strings.ToLower(filepath.Ext(p))] {
		return "", false
	}
	for _, d := range deniedDirs {
		if p == d || strings.HasPrefix(p, d+"/") {
			return "", false
		}
	}
	if strings.Contains(p, "/.ssh/") || strings.Contains(p, "/.gnupg/") {
		return "", false
	}
	return p, true
}
