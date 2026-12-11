# Built-in ClearKey engine (DASH / MPD and HLS fMP4)

NexPanel plays **ClearKey-protected live channels natively**, inside its Go streaming engine (`nexstream`):
the MPD is read, the segments are downloaded, decrypted with the channel's keys and remuxed for the viewers'
apps on the fly. There is **no FFmpeg, no external decrypter, no extra service and no process per channel**:
one hub per channel, shared by every viewer, on the main server and on every load balancer.

Viewers' apps only see a normal unencrypted channel: **MPEG-TS** (`/live/user/pass/ID.ts`) or **HLS**
(`/live/user/pass/ID.m3u8`), like any other channel of the Xtream API.

> ClearKey means **you already have the keys** (`KID:KEY`). NexPanel does not talk to any DRM licence server and
> does not support Widevine, PlayReady or FairPlay licences. Only use content you have the rights to.

```
 provider (MPD + encrypted fMP4)            nexstream (Go, one hub per channel)                 viewers
 ───────────────────────────────            ─────────────────────────────────────               ───────────────────
  manifest.mpd  ─────────────────────▶  MPD parser ─ live edge, refresh 2–10 s
  init.mp4 / segments (cenc, cbcs) ──▶  fetched ONCE per segment (shared cache)
                                         │
                                         ├─ CENC / CBCS decrypt (keys of the channel)
                                         │
                                         ├─ MPEG-TS muxer ─ chosen quality + audio ─────────▶  .ts  (all apps, MAG, Enigma2)
                                         │        └─ timeshift, recordings, load balancers, server tree
                                         │
                                         └─ HLS converter ─ chosen quality, audio, subtitles ▶  .m3u8 (master playlist)
```

Restreamer lines can get every quality in the `.m3u8` on the channels the admin opens to them (beta, see
[Adaptive quality](#adaptive-quality-beta)).

Source files: `streamer/dash.go` (MPD, segments), `streamer/cenc.go` (decryption), `streamer/mp4.go` (fMP4
parser), `streamer/tsmux.go` (MPEG-TS muxer), `streamer/dashhls.go` (HLS output of DASH channels),
`streamer/tracks.go` (quality / audio / subtitle choice).

## What is supported

### Manifests (MPD)

| Feature | Support |
|---|---|
| Live (`type="dynamic"`) and VOD (`type="static"`, played at real speed) | yes |
| `SegmentTemplate` with `$Number$`, `$Time$`, `$RepresentationID$`, `$Bandwidth$`, widths like `$Number%05d$` | yes |
| `SegmentTimeline` (`<S t d r>`, including `r="-1"`) | yes |
| `SegmentTemplate` without timeline (duration based, from `availabilityStartTime`) | yes |
| `SegmentBase` + `sidx` (on-demand profile, byte ranges) | yes |
| `BaseURL` at MPD, Period, AdaptationSet and Representation level | yes |
| Manifest refresh | every `minimumUpdatePeriod`, kept between 2 and 10 s |
| Live start | `dash_live_delay_s` (60 s by default, like XUI) behind the live edge; the viewers get a prebuffer at once, the gap up to the live edge downloads ahead |
| Several periods (SSAI ad breaks) | **every** period is played in order, ads included (like XUI), on one continuous clock |
| `SegmentList` | not supported |

### Encryption

| Feature | Support |
|---|---|
| `cenc` / `cens` (AES-CTR) | yes |
| `cbcs` / `cbc1` (AES-CBC, with crypt / skip pattern) | yes |
| Subsample encryption (`senc` clear / protected ranges) | yes |
| Per-sample IV or constant IV (`tenc`) | yes |
| Several keys (video and audio with different KIDs) | yes, matched by the `default_KID` of each track |
| HLS input with fMP4 segments (`#EXT-X-MAP`) encrypted with ClearKey | yes, same keys and decryption |
| HLS input with AES-128 (whole segment) | yes |
| HLS `SAMPLE-AES` on MPEG-TS segments | not supported |
| Widevine / PlayReady / FairPlay licences | not supported (ClearKey only) |

### Codecs

No re-encoding: video and audio are passed through as they are, so quality is untouched and the CPU cost stays
very low.

- Video: **H.264 (AVC)**, **H.265 (HEVC)**
- Audio: **AAC**, **AC-3 (Dolby Digital)**, **E-AC-3 (Dolby Digital Plus)**, **MP3**
- Subtitles: **WebVTT (`wvtt`)** and **TTML (`stpp`)** in fMP4, converted to **WebVTT** for HLS players

## What viewers get

**MPEG-TS (`.ts`)**: one stream with the chosen video quality (best by default) and the chosen audio tracks
(first one by default). Works in every IPTV app, MAG / Ministra and Enigma2. This TS stream is also what
**timeshift / catch-up**, **recordings**, **load balancers** and the **server tree** use, so all of them work
with ClearKey channels too.

**HLS (`.m3u8`)**: a master playlist with **every video quality** (the player switches by itself), each chosen
audio track as its own `#EXT-X-MEDIA` group with its **language** and role (main, commentary, audio description),
and each chosen subtitle as a WebVTT track (captions marked CC). Each DASH segment is converted on the fly and
kept 60 s, so many viewers on the same channel cost one conversion.

Each DASH segment is **downloaded once**, even when the TS hub and many HLS viewers ask for it at the same time
(single-flight cache, kept for the live delay). Init segments are fetched once per period.

## Live delay and ad breaks (since 1.2.111)

Like XUI's MPD proxy, a live DASH channel plays `dash_live_delay_s` seconds behind the live edge (**Settings >
Source monitoring & reconnection**, 60 s by default, 6 to 120 s). The engine sends the channel to the viewers at
real speed, a prebuffer ahead, and downloads everything between that point and the live edge in the background,
a few segments at a time, in order:

- a segment is downloaded once; a segment at risk of coming too late (it plays soon and the download in progress
  will not make it, or nothing comes) gets a second request on another connection (the first answer wins), when
  **Settings > Source monitoring & reconnection > Duplicate downloads on ClearKey channels** is on (on since 1.2.144).
  A segment read ahead with time to spare, or a download about to end, is never asked twice. Bounded: one duplicate at
  a time per channel, at most half more traffic per channel, 64 at once per server, never queued;
- an init segment gets the same retries and duplicates as a segment, is kept across reconnects of the source, and a
  segment that can no longer wait for it never cancels its download; only a refusal (401 / 403 / 404) twice in a row
  gives it up (an ad break the ad server refuses);
- a lost segment is skipped and the channel goes on; the source reconnects only when nothing came for the stall
  timeout (15 s by default);
- a segment not published yet (404) or a server error is asked again until it is needed, with growing, jittered delays;
- a manifest or init hiccup shorter than the delay never reaches the viewers;
- 30 s of the delay are downloaded in advance (about 1 MB per second of 1080p per channel in RAM, at most 192 MB per
  channel), the rest is margin; a played segment is freed after 15 s, the memory is swept every 5 s even when nothing
  new comes.

The source clock follows the DASH-IF timing model like dash.js, Shaka Player and ExoPlayer: the MPD's `UTCTiming`
(http-xsdate, http-iso, http-head, direct), else the `Date` of the manifest; segments older than
`timeShiftBufferDepth` are not asked for.

**Ad breaks (SSAI, several periods)**: the content → ad → content switches are played on one continuous clock, so
players see no jump back, no picture hole and no sound cut. A small gap between two periods is filled (the last
picture stays, silence for the sound), an overlap is trimmed. If the ad server refuses an ad break (its segments or
init keep failing: 401, 403, 5xx), the programme under it plays instead, like on XC VM: the broadcast stays on the
content server during the break, numbered on, so the engine asks the programme's own segments for that time (same
init, keys and tracks). The refusal is seen in the read-ahead, so this is downloaded ahead too. Only when nothing is
there either does the break go by in real time as a frozen picture with silence (10 minutes at most, then the
channel reconnects); HLS viewers then get an `#EXT-X-DISCONTINUITY` instead of the missing segments.

HLS viewers get the same delay: the playlists list what the TS output reached, with `#EXT-X-DISCONTINUITY` at
each period change and numbers that keep counting up across ad breaks and reconnections.

## Adding a ClearKey channel

1. **Live Streams > Add stream**, tab **Sources**: paste the MPD URL (one source per line, backups below;
   `.mpd` and HLS fMP4 sources can be mixed with normal TS / HLS backups).
2. Tab **Advanced**, field **ClearKey keys**: one `KID:KEY` per line, both in hexadecimal (32 characters each):

   ```
   0123456789abcdef0123456789abcdef:00112233445566778899aabbccddeeff
   fedcba9876543210fedcba9876543210:ffeeddccbbaa99887766554433221100
   ```

   Dashes in the KID are accepted (`01234567-89ab-cdef-...`). A single key written without `KID:` is used for
   every track. The panel refuses a badly written key when you save.
3. Optional, same tab: **user agent**, **headers** (for example `Referer`, `Origin`, cookies asked by the
   provider) and a **source proxy** (SOCKS5 / HTTP) used only to fetch this channel.
4. **Source test** (tab Sources) reads the source for a few seconds through the same engine (proxy, headers,
   keys) and shows the codecs, resolution, frame rate, every audio track and the bitrate, before you save.
5. Tab **Map**: pick the **video quality** clients receive (best available, or a fixed one like 1080p / 720p),
   the **audio tracks** and the **subtitles**. **Map a category** applies rules to many channels at once, for
   example `fra:*:*` (every French track) or `*:aac:` (AAC tracks, main role).

The channel list then shows, when you open a channel row: status, source in use, every DASH rendition, video
codec / profile / resolution / fps, every audio track, subtitles and the number of ClearKey keys.

## When the source fails

Clear errors make the channel switch or show the **"channel unavailable"** video in about **0.1 second**
(since 1.2.83):

- MPD refused (401, 403, 404, 410), connection refused or unknown domain;
- init segment refused, or media segments refused up to the live edge before anything played (typical expired
  CDN token while the MPD still answers); an older period that is gone from the CDN (an old ad break) is not
  enough: the next one is tried;
- **no ClearKey for the content** (its KID is not in the channel keys).

Backup sources are tried first, at once. While the channel is down it is tried again every
`reconnect_delay_s` (3 s by default) and immediately when a viewer opens it; the "unavailable" video stops as
soon as the channel plays again so the player reconnects straight to it. Timeouts and 5xx errors keep the
normal retries, and a single lost segment during playback is skipped instead of cutting the viewers.

## Scheduled restart (since 1.2.105)

Like XUI, each channel can restart on chosen days at a chosen time: channel > **Advanced** > **Auto restart**
(days, or Every day, and the time as HH:MM, 24 h, in the panel's time zone set in Settings). At that minute every
server running the channel restarts it, a few channels per second, and viewers stay connected while the source
reconnects; a channel that is not running is left off. **Mass Edit** sets or removes the schedule on many channels.
No channel has one by default; an import from XUI brings each channel's XUI schedule. Restarts appear in the
Activity log.

## Expired tokens and missing keys (since 1.2.84)

- **Dashboard**: the card *ClearKey channels refused by the provider* lists every ClearKey channel that is down
  because its source refuses it, with the reason and the time it went down:
  - *token refused · 401 / 403*: usually the token in the source address has expired: update the source;
  - *link not found · 404 / 410*: the link expired or was removed;
  - *no key for its content*: none of the saved keys matches the KID of the content.

  Channels that still play from a backup source are not listed. A click opens the channel.
- **Channel row** (Live Streams) and **Edit > Advanced > ClearKey keys**: every KID met in the content, with its
  track (video, audio + language, subtitles) and its state: *key saved*, *no key: this track cannot play*,
  *not in the keys: the only saved key is tried* or *key without KID used*. A warning shows when a track has no key,
  so a channel that plays video but no audio (audio KID missing) is easy to spot.
- **Source test**: the test shows the same KID list for the keys typed in the form, before saving.

## Keys stay private

- Keys are stored in the panel database and sent only to the streaming engines of your own servers (main and
  load balancers) over their authenticated control link; a load balancer keeps them in its local copy of the
  catalogue so its channels keep playing if the main server is unreachable.
- Only the **Administrators** group can read them in the panel; other staff can replace them but not read
  them. The channel list only shows the **number** of keys and the KIDs met in the content (a KID is not a
  secret: it is written in the MPD and in the init segment).
- An empty field on edit keeps the saved keys; **Remove the saved keys** deletes them.
- Keys are never written to the activity log or to the engine logs, and error messages hide source addresses.

## Numbers from the author's production server

On the author's main server, with **67 ClearKey channels online at the same time**, the engine uses about
**75 % of one CPU core and 7.5 GB RAM** in total (1.2.77: shorter segment cache, upstream bodies read once,
MPEG-TS muxer without per-packet allocations; the build before used about 975 % CPU and 12.7 GB, mostly garbage
collection). No FFmpeg process anywhere. Your numbers depend on bitrates, renditions and viewers.

## Adaptive quality (beta)

Per channel, off by default (Live stream › Map), for DASH sources and HLS sources with several qualities.

- **Adaptive quality**: for a server with a slow connection to the source. When segments arrive too slowly and the
  buffer runs low, the channel steps down to a lower quality of the source without restarting it, and goes back up
  after 30 stable seconds. Like hls.js, dash.js and ExoPlayer, the wait for the server's first byte is measured
  apart from the bandwidth: a proxy answering late does not keep a channel on a low quality its link can exceed. It
  steps down only once less than half of the DASH buffer (Settings, or the live delay profile's) is ready and the
  connection cannot keep up: a short cut of the link that the buffer covers changes nothing. Every viewer of the
  channel gets the same picture; it never goes above the quality chosen in Map.
- **Every quality for restreamers**: on a DASH channel the admin opens, restreamer lines get every quality of the
  source in the channel's HLS link (`.m3u8`), never above the quality chosen in Map, nor above what the channel
  plays when its adaptive quality has lowered it. Other lines keep one quality.
- **On the restreamer's NexPanel**, the restreamer turns on Adaptive quality per channel: its NexPanel then asks
  for every quality and switches to the one its own connection carries. A channel without it gets one quality, and
  a backup source with a single quality plays normally.
- **The restreamer's apps pick their own quality (1.6.8+, beta)**: on the restreamer's NexPanel, "Every quality
  for apps" on that channel (its source being your channel's HLS link) gives the apps of its own Settings > Streaming
  > Apps that get every quality every quality of the channel: one of its viewers can play 720p while another plays
  480p. Its server relays each quality on its single connection to your channel and downloads each segment once for
  all its apps; its MPEG-TS and other viewers keep the quality its channel plays. The same works on any HLS source
  with several MPEG-TS qualities.
- **Every quality for apps (beta)**: for your own player app with adaptive bitrate (ExoPlayer, AVPlayer, hls.js...).
  In Settings > Streaming > Apps that get every quality, write a part of the app's user agent (one per line, any
  case, e.g. `MyApp/`). On the DASH channels with "Every quality for apps" on (Edit > Map, or Map for many
  channels), a line watching from that app gets every quality of the source in the HLS link (`.m3u8`), up to the
  quality chosen in Map: the app's player picks the quality its connection carries and switches without a gap
  (every quality is numbered alike). Still one connection per line. Each quality is downloaded and converted once
  per channel, only while a viewer plays it, and served to every viewer of it. Other apps and the MPEG-TS link keep
  one quality; another app asking for a quality it was not given gets 404. Load balancers do the same for their
  viewers.
