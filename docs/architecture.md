# Architecture

```
            viewers / IPTV apps / admins (browser)
                          │  HTTP :80 / HTTPS :443 (changeable)
                          ▼
 ┌────────────────────── main server ───────────────────────┐
 │  nexstream (Go)  ── edge: live, VOD, HLS, DASH, timeshift │
 │      │  /api, web UI, Xtream API forwarded                │
 │      ▼                                                    │
 │  nexpanel (Erlang/OTP, 127.0.0.1:25500)                   │
 │      │                       │                            │
 │  PostgreSQL 17 (local)    Valkey (127.0.0.1:6390)         │
 └──────────────────────────────────────────────────────────┘
          ▲ WebSocket /internal/ws (key + registered IP)
          │
 ┌── load balancer ──┐     ┌── proxy server ──┐
 │ nexstream (lb)    │ ◄── │ nexstream (proxy)│ ◄── viewers of a protected server
 │ local copy        │     │ relay only       │
 └───────────────────┘     └──────────────────┘
```

## Panel (`panel/`, Erlang/OTP)

- `nexpanel_app` / `nexpanel_sup`: Cowboy routes and supervised workers (DB pool, Valkey, stats, EPG queue, watch
  folders, backups, sync feed, resale alerts, updates).
- `np_api`, `np_admin`, `np_reseller`, `np_crud`, `np_perm`: JSON API for admins (member-group permissions checked
  on every call) and resellers.
- `np_xtream`, `np_mag`, `np_enigma2`: player_api.php / get.php / xmltv.php, MAG portal, Enigma2.
- `np_lines`, `np_live`, `np_internal`, `np_ws`, `np_sync`, `np_cluster`: viewer authorization, connection limits,
  engine API, WebSocket link to every engine, change feed to the load balancers' local copies, server installs over SSH.
- `np_epg`, `np_epgmatch`, `np_tmdb`, `np_watch`, `np_providers`, `np_import`, `np_backup`, `np_dbbackup`,
  `np_recordings`, `np_tickets`, `np_blocks`, `np_resale`, `np_update`: feature modules.

## Streaming engine (`streamer/`, Go)

- One binary, three roles (`NP_ROLE`): main server engine, load balancer (`lb`), proxy server (`proxy`).
- `hub.go`, `live.go`, `seg.go`, `out.go`: one upstream pull per channel shared by every viewer (ring buffer), TS and
  HLS output, on-demand start / stop.
- `dash.go`, `dashhls.go`, `mp4.go`, `cenc.go`, `tsmux.go`: native DASH / fMP4 / ClearKey to TS and HLS.
- `hlsaudio.go`: HLS sources whose sound is a separate audio playlist, merged into the video by timestamp.
- `hlspace.go`: HLS sources read at the pace they play (about a segment and a half held back, a late segment made up
  at 1.5x), so viewers, restreamers and child servers get a steady stream instead of a segment at once then nothing.
- `vod.go`, `timeshift.go`, `archive.go`, `record.go`, `playlist.go`, `audio.go`: VOD with range requests, catch-up,
  recordings, created channels, radios.
- `sync.go`, `replica.go`: panel link, local copy and local authorization on load balancers.
- `listen.go`, `tls.go`, `acme.go`: listeners that change port live, TLS with hot-reloaded certificates, ACME.
- `proxy.go`: proxy-server relay (never fetches channel sources).
- `panel.go`: upstream HTTP clients, including SOCKS5 / HTTP source proxies per channel.

## Data

`db/schema.sql` is the whole schema, written to be applied again on every install and update (`CREATE ... IF NOT
EXISTS`, `ADD COLUMN IF NOT EXISTS`, `ON CONFLICT DO NOTHING`). Sessions, live connections, node statistics and caches
live in Valkey (or in unlogged PostgreSQL tables when Redis is turned off in Settings).

## Files on a server

| Path | What |
|---|---|
| `/opt/nexpanel/panel` | Erlang release (with its runtime) |
| `/opt/nexpanel/bin/nexstream`, `valkey-server` | engine and Valkey |
| `/opt/nexpanel/web` | web interface |
| `/opt/nexpanel/VERSION` | installed version |
| `/etc/nexpanel/nexpanel.env` | ports, database / Valkey passwords, internal key, update repository |
| `/var/lib/nexpanel` | SSH key of the panel, backups, recordings, update requests |
| `/var/lib/nexpanel-update` | updater status and log (root) |
| systemd | `nexpanel-panel`, `nexpanel-stream`, `nexpanel-valkey`, `nexpanel-cert.timer`, `nexpanel-update.path` |
| load balancer | `/opt/nexlb/bin/nexstream`, `/etc/nexlb.env`, service `nexlb-stream` |
