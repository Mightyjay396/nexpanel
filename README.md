# NexPanel

[![Telegram](https://img.shields.io/badge/Telegram-Join%20the%20NexPanel%20group-26A5E4?logo=telegram&logoColor=white)](https://t.me/+Ir1CPMzRmSkwNTVh)
[![Donate](https://img.shields.io/badge/Donate-Support%20NexPanel-F7931A?logo=bitcoin&logoColor=white)](https://nowpayments.io/donation/Nexpanel)
[![Latest release](https://img.shields.io/github/v/release/Mightyjay396/nexpanel?label=latest%20release)](https://github.com/Mightyjay396/nexpanel/releases/latest)

> **NexPanel is free.** If it saves you time or money, please **[support its development with a donation](https://nowpayments.io/donation/Nexpanel)**
> (Bitcoin, USDT and 300+ cryptocurrencies, via NOWPayments). Every donation helps ship new versions faster.

NexPanel is a self-hosted IPTV panel and streaming server: live channels, movies, series, lines, resellers
and load balancers in one web console. It speaks the **Xtream Codes API** (player_api.php, get.php,
xmltv.php), so existing IPTV apps work with it, and it can **import an XC_VM / XUI.one panel** (database or
backup file).

It is written from scratch as a native alternative to XC_VM / XUI:

| Part | Language | Role |
|---|---|---|
| `panel/` | Erlang/OTP (Cowboy) | Control plane: admin & reseller API, Xtream API, authorization, cluster, imports, EPG, backups, updates |
| `streamer/` | Go | Streaming engine: live TS / HLS / DASH, VOD, series, timeshift, recordings, load balancer and proxy-server roles |
| `web/` | React + Vite + Tailwind | Admin and reseller web interface |
| `db/` | PostgreSQL 17 | Single schema file, applied on every install / update (idempotent) |
| | Valkey | Sessions, live connections, caches |

No FFmpeg: the engine reads, checks and remuxes MPEG-TS, HLS, fMP4 and DASH (including ClearKey CENC/CBCS) natively in
Go, and the optional transcode (beta) re-encodes H.264 inside the engine too.

## What sets NexPanel apart

- **Adaptive bitrate (beta)**: on the channels you choose, the HLS link (`.m3u8`) carries every quality of the source
  (never above the channel's own) to the apps you list in Settings > Streaming and to restreamers' NexPanel servers, so
  a player that supports adaptive bitrate switches quality on its own with the viewer's connection. Tested by the
  author on his own player; an app without adaptive bitrate keeps getting one quality. Still one connection to the
  source. On the server side, **adaptive quality** steps a channel down to a lower quality of the source when the
  server's own link is too slow, without cutting, and back up when it is stable again.
- **ClearKey engine built in**: DASH / MPD and HLS fMP4 with CENC / CBCS keys played inside the Go engine, with no
  FFmpeg, no external decrypter and no process per channel (67 ClearKey channels use about 75 % of one CPU core on the
  author's server).
- **No FFmpeg at all**: MPEG-TS, HLS, fMP4 and DASH are read, checked packet by packet and remuxed natively; the
  optional transcode (beta) re-encodes H.264 inside the engine, with a logo on the picture, and gives each channel the
  CPU cores its picture needs.
- **Updates that never drop viewers**: one click updates the main server, then each load balancer one at a time; the
  new engine takes over from the running one while people keep watching.
- **Load balancers that keep working alone**: each keeps a local copy of the lines and catalogue and keeps authorizing
  viewers while the main server is unreachable.
- **Cards over the live picture, without transcoding (beta)**: announcements for the viewers you choose, and each
  reseller's own renewal card (logo, contacts, QR code, days left) for his clients whose subscription ends soon.
- **Security Center**: attacks blocked on every server with two-stage bans, brute-force limits tolerant of real
  customers, an SSH guard and a security checkup.
- **Safe modules**: installed from a `.zip`, a GitHub repository or the module market; each install is checked first
  and the database is copied before its migrations (Go back).
- **Switch from XC_VM / XUI.one in one step**: import over SSH or from a backup `.sql` (channels, movies, series,
  lines, resellers, packages, MAG / Enigma2 devices, EPG...), only the differences on a panel that already has data.
  The Xtream API, M3U, XMLTV, MAG portal and XC VM APIs answer like XC VM, so the apps keep working.

## Built-in ClearKey engine

ClearKey channels (DASH / MPD and HLS fMP4) are played **inside the Go engine itself**: no FFmpeg, no external
decrypter, no extra service, no process per channel. Paste the MPD URL and the `KID:KEY` pairs, and every IPTV
app gets a normal channel in **MPEG-TS** or **HLS**.

- **Decryption**: `cenc` / `cens` (AES-CTR) and `cbcs` / `cbc1` (AES-CBC pattern), subsample encryption,
  per-sample or constant IV, several keys per channel matched by KID (video and audio with different keys).
- **Manifests**: live and VOD MPD, `SegmentTemplate` (`$Number$`, `$Time$`, widths), `SegmentTimeline`,
  `SegmentBase` + `sidx`, nested `BaseURL`, refresh every 2–10 s, start 3 segments behind the live edge.
  HLS sources with fMP4 + ClearKey or AES-128 work too.
- **No re-encoding**: H.264 / H.265 video, AAC / AC-3 / E-AC-3 / MP3 audio passed through untouched, so the
  quality stays the same and the CPU cost stays low.
- **TS output**: the chosen quality + audio tracks in one MPEG-TS stream, for every app, MAG and Enigma2;
  timeshift, recordings, load balancers and the server tree work with ClearKey channels like with any other.
- **HLS output**: a master playlist with the chosen quality, every audio track with its language and role
  (commentary, audio description) and **subtitles** (WebVTT / TTML in fMP4 converted to WebVTT).
- **Adaptive quality (beta)**: per channel, for a server with a slow connection to the source: steps down to a
  lower quality of the source (DASH or HLS) without cutting, and back up when stable, measuring like hls.js, dash.js
  and ExoPlayer.
- **Every quality for apps and restreamers (beta)**: on the channels you choose (per channel or for many at once), the
  apps you list in Settings > Streaming (by a part of their user agent) and restreamers' NexPanel servers get every
  quality of the source in the HLS link (`.m3u8`), never above the channel's own, and each player picks the one its
  connection needs. Still one connection at the source; each segment is downloaded once for all the viewers of that
  quality. Live Streams shows which of these modes each channel has.
- **Efficient**: one hub per channel shared by all viewers; each segment is downloaded and decrypted once even
  when the TS hub and many HLS viewers ask for it together. On the author's server, 67 ClearKey channels online
  use about 75 % of one CPU core in total.
- **Per-channel control**: source test (codecs, resolution, fps, audio tracks, bitrate) before saving, choice of
  quality / audio / subtitles per channel or per category with rules (`fra:*:*`), user agent, headers and source
  proxy per channel, backup sources.
- **Fast failure**: refused MPD or segments (401 / 403 / 404 / 410, expired token), unreachable address or a
  missing key: backups are tried at once, then the "channel unavailable" video in about 0.1 s; the channel comes
  back as soon as the source plays again.
- **Expired tokens and missing keys at a glance**: the dashboard lists the ClearKey channels the provider is
  refusing (401 / 403 token refused, 404 / 410 link gone, no key) with the time they went down; each channel
  shows every KID met in its content with its state (key saved / no key), and a warning when a track has no key.
- **Keys stay private**: only the Administrators group can read them, other staff can only replace them, the
  channel list shows the number of keys and the KIDs (never the keys), and keys are never written to the logs.

ClearKey only: you need the keys; Widevine / PlayReady / FairPlay licences are not supported. Full details:
[docs/clearkey.md](docs/clearkey.md).

> Status: actively developed, used in production by its author on a main server with several load balancers, updated
> with the one-click updater. The one-line installer is tested on fresh Ubuntu 22.04 and 24.04 machines by the
> `install-test` workflow (GitHub Actions). Please report problems in GitHub issues or in the Telegram group.

## Screenshots

Taken on a demo install with test content (addresses replaced by documentation addresses, demo keys).

| | |
|---|---|
| **Channel row** with the DASH renditions, codecs, ClearKey KIDs and a missing-key warning | **Map tab**: quality, audio tracks and subtitles sent to clients |
| [![Live Streams](docs/screenshots/live-streams-dash.png)](docs/screenshots/live-streams-dash.png) | [![Map tab](docs/screenshots/stream-map-tab.png)](docs/screenshots/stream-map-tab.png) |
| **Updates**: new GitHub release, notes, update of the main server then each load balancer | **Dashboard** with the ClearKey channels refused by the provider |
| [![Updates](docs/screenshots/updates.png)](docs/screenshots/updates.png) | [![Dashboard](docs/screenshots/dashboard.png)](docs/screenshots/dashboard.png) |
| **Missing key** warning in Edit > Advanced, with the state of each KID | **Refused by the provider** (expired token, link gone) |
| [![Missing key](docs/screenshots/stream-missing-key.png)](docs/screenshots/stream-missing-key.png) | [![ClearKey alert](docs/screenshots/dashboard-clearkey-alert.png)](docs/screenshots/dashboard-clearkey-alert.png) |

## Install

Ubuntu 22.04 or 24.04, x86_64, as root, on a server where ports 80 and 443 are free:

```bash
curl -fsSL https://raw.githubusercontent.com/Mightyjay396/nexpanel/main/install.sh | sudo bash
```

The installer downloads the ready-made files of the latest release (no compiling on your server), installs
PostgreSQL 17, Valkey, the panel and the streaming engine as systemd services, and prints the panel address
with a random admin password.

A port already used on the server (XC_VM, nginx...) is replaced by the first free one from 25461 / 25463. To choose
the ports yourself:

```bash
curl -fsSL https://raw.githubusercontent.com/Mightyjay396/nexpanel/main/install.sh | sudo bash -s -- --http-port 25461 --https-port 25463
```

Ports can be changed later in **Servers > Edit server**, without disconnecting viewers.
See [docs/installation.md](docs/installation.md) for every option.

**The command fails with an HTTPS error** (`curl: (60) SSL certificate problem`, `certificate is not yet valid`,
`certificate has expired`, `curl: (77)`)? The server's clock or its list of trusted certificates is wrong. Fix both,
then run the install command again:

```bash
sudo apt-get update && sudo apt-get install -y --reinstall ca-certificates curl && sudo timedatectl set-ntp true
date   # must show the right date and time
```

GitHub only answers over HTTPS, so there is no plain HTTP install. When GitHub is blocked from the server, install
from the downloaded files: [Install without access to GitHub](docs/installation.md#install-without-access-to-github).

## Update

When a new release is published here, a notice appears at the top of every page of the panel:
**See what's new and update** opens the **Updates** page (release notes, **Update now**), **Later** hides the notice until tomorrow. The main server is updated
first, then each load balancer and proxy server **one at a time**: the next one starts only when the previous
one is back online with the new version; a failure stops the rollout and leaves the other servers untouched.
**Viewers stay connected during an update**: the server is never rebooted, and a new streaming engine takes over
from the running one without dropping the people who are watching (see [Seamless engine switch](docs/updates.md#seamless-engine-switch)).
Running the installer again also updates. See [docs/updates.md](docs/updates.md).

## Features

**Content**
- Live channels: several sources with backups switched in seconds and only when sure (like XC VM), on-demand or
  always-on, per-channel user agent / headers / source proxy (or one proxy per source), ClearKey keys, quality / audio /
  subtitle mapping, a test of every source (codecs, resolution, fps, tracks, bitrate), RAM and CPU of each channel.
- Live Streams shows the address (DNS) of the source each channel plays, and searching an address lists the channels
  playing it now, then the ones that have it as a backup.
- Inputs: MPEG-TS (188, 192 and 204-byte packets), HLS (TS and fMP4, AES-128, ClearKey, read at the pace it plays like
  XC VM's "read native"), DASH (SegmentTemplate / Timeline / SegmentBase, ClearKey CENC & CBCS, see
  [ClearKey engine](docs/clearkey.md)), Icecast / Shoutcast radios, created channels (movies or series in a loop).
- MPEG-TS sources are checked packet by packet (like ffmpeg): a damaged or torn packet is dropped without moving the
  next ones, and each channel counts what its source gets wrong (lost packets, damaged packets, realignments): a badge
  in Live Streams, and a warning in the channel's log when a source sends many.
- Transcode in Go (beta), per channel: H.264 decoded and encoded again inside the engine (resolution, bitrate, at most
  30 or 25 fps), with an optional logo on the picture from a logo library, and CPU limits so a busy server plays the
  channel as it comes instead of falling behind.
- Movies and series with full TMDb metadata (seasons, episodes, cast, trailer...), subtitles (SRT / VTT to WebVTT), container
  detected from the file or the link, a whole season at once, watch folders (scan a folder, TMDb genre to category mapping,
  Radarr / Sonarr `[tmdbid-N]` / `[tvdbid-N]` names, TVDB for series TMDb does not have, import once).
- Import list: an M3U / M3U8 list (URL, pasted or a file) adds live channels, movies and series, with categories made
  from its groups.
- Logos and posters can be files saved on the server (logo folders), like XC VM and XUI.one.
- Categories (Live TV / Movies / Series tabs), items in several categories, bouquets with a fast editor (follow a whole
  category, bulk add, reorder, move several items, duplicate).
- TV guide: XMLTV sources with queueing, days to keep, time offset, automatic channel matching (call signs of US /
  Canadian stations, East / West feeds, names written differently) with review, per-channel guide and language.
- Timeshift / catch-up and scheduled recordings.

**Business**
- Lines (connections, formats, IP / user-agent lock, forced country, expiry), packages, trials, resellers and unlimited
  sub-resellers with credits and a credit ledger (like XC VM's Credit Logs), member groups with page-by-page admin
  permissions and reseller rights, access codes (secret panel URL).
- Resellers: their own domain in their lines' links (like XC VM's Reseller DNS), bouquets chosen per line, reseller API
  keys with allowed IPs.
- MAG / Ministra portal (the XC VM box pages at /c/ and /stalker_portal/c/, or at a MAG access code, 5 themes) and
  Enigma2; Xtream API, M3U and XMLTV also readable by TV apps running in a WebView (SmartOne IPTV and other HTML5 players).
- Status cards (or videos) for a channel offline, a line disabled, banned, expired or expiring soon, and too many
  connections.
- Announcement Cards (beta): a message turned into a picture, shown a few seconds over the live channel to the viewers
  you choose (lines, resellers' clients, everyone, by channel or category), MPEG-TS and HLS, no transcoding.
- Renewal Cards (beta): each reseller's own card (logo, contacts, QR code, days left in 5 languages) over the channel
  for his clients whose subscription ends soon, with the admin's approval; optional, off by default. See [Cards](docs/cards.md).
- Tickets with top-bar notifications, resale alerts, refunds.
- Live connections, connection history, activity logs, client logs (each refused connection attempt, like XC VM),
  panel errors (passwords and keys masked), blocks (IP / CIDR, country, ASN, user agent), flood protection.

**Infrastructure**
- Load balancers installed from the panel over SSH or with a one-line command (cloud images without root password
  login), each with a local copy of the lines and catalogue (keeps authorizing viewers if the main server is
  unreachable), several domains, per-server SSL (Let's Encrypt, sslip.io or your domain) renewed automatically.
- Proxy servers (XUI style): a VPS in front of the main server or a load balancer, so viewers never see the real server address.
- Source proxies: SOCKS5 / HTTP proxies used only to fetch channel sources, in groups that take over from a failing proxy.
- Ports changeable from the panel without cutting viewers, extra HTTP / HTTPS ports per server.
- PostgreSQL backups 1 to 24 times a day, optionally a copy kept on every other server (same retention, checked by
  checksum), downloaded or uploaded (from this panel before a reinstall, or another NexPanel) and restored from the
  Backups page; one-click updates from GitHub.
- Security Center: attacks blocked on every server (two-stage bans), brute-force limits per type tolerant of real
  customers, SSH brute-force guard on every server, security log and checkup. See [Security Center](docs/security-center.md).
- Server tools (restart services, reboot, update binaries, reinstall), Quick Tools in the top bar (start / restart
  down channels, close connections, clean-ups... on every server) and Mass Edit for channels, movies, series, episodes and lines.
- Reconnection tuning: attempts, delay, retry interval once every source failed, stall timeout, source 1 check interval.
- XC VM compatible APIs: trial API, line API and XAccel-compatible stream API, same addresses and answers.
- Modules like XC VM: install from a `.zip`, a GitHub repository or the module market (updates offered), own tables,
  pages in the menu, settings, own program, scheduled tasks, panel events, safe mode. Each install and update is
  checked first (report, serious risks need a typed confirmation) and the database is copied before its migrations
  (Go back). See [examples/modules](examples/modules/README.md).
- Import from XC_VM / XUI.one over SSH or from a backup `.sql` file (categories, streams, movies, series, bouquets,
  packages, resellers, lines, MAG / Enigma2 devices, EPG sources, proxies, watch folders, TMDB key...). Nothing is started
  by an import. On a panel that already has data: import only the differences, or replace the current content and
  customers (automatic backup first, typed confirmation).

## Documentation

- [Architecture](docs/architecture.md)
- [ClearKey engine (DASH / MPD, HLS fMP4)](docs/clearkey.md)
- [Security Center (attack blocking, security log, checkup)](docs/security-center.md)
- [Installation and ports](docs/installation.md)
- [Updates](docs/updates.md)
- [Load balancers, proxy servers and source proxies](docs/servers-and-proxies.md)
- [XC VM compatible APIs (trial, line, XAccel)](docs/xc-compatible-apis.md)
- [Announcement Cards and Renewal Cards](docs/cards.md)
- [Writing a module](examples/modules/README.md)
- [Development, building and releasing](docs/development.md)
- [Changelog](CHANGELOG.md)

## Security notes

- The panel (Erlang) and the engine control port listen on 127.0.0.1 only; viewers and admins reach everything through the
  engine's public port, which forwards `/api` and the web interface to the panel.
- Secrets live in `/etc/nexpanel/nexpanel.env` (root:nexpanel, 640), generated at install. Passwords are hashed (PBKDF2);
  ClearKey keys, provider and SSH passwords are never returned to non-administrators nor written to logs.
- Load balancers authenticate with their own key **and** their registered IP. The SSH root password of a new load balancer
  is used once; the panel then uses its own SSH key.
- The updater runs as root only through a systemd path unit, only installs a newer official release of the repository
  written in the env file, and verifies the archive checksum.

## Support NexPanel

NexPanel is built and maintained for free. If you use it, a donation keeps the updates coming:

[![Donate with crypto](https://img.shields.io/badge/Donate%20with%20crypto-nowpayments.io%2Fdonation%2FNexpanel-F7931A?style=for-the-badge&logo=bitcoin&logoColor=white)](https://nowpayments.io/donation/Nexpanel)

**https://nowpayments.io/donation/Nexpanel** — Bitcoin, Ethereum, USDT, Litecoin and 300+ other cryptocurrencies.
The **Sponsor** button at the top of this page opens the same donation page.

## Community

Questions, help, news about new releases: join the **[NexPanel Telegram group](https://t.me/+Ir1CPMzRmSkwNTVh)**.
Bugs and feature requests can also be opened as [GitHub issues](https://github.com/Mightyjay396/nexpanel/issues).

## License

[GNU Affero General Public License v3.0](LICENSE). If you run a modified NexPanel for others, you must publish your changes.
